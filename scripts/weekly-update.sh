#!/usr/bin/env bash
#
# Weekly update helper for MCPickup.
#
# 1. Fetches the Hytale shared source repository.
# 2. Builds the server from those sources and compiles the mod against the
#    resulting jar to verify API compatibility.
# 3. On the dev branch: bumps the mod version (1.1.0 -> 1.1.1), builds the
#    release jar and commits the version bump.
# 4. Archives the validated main build on old/<mod-version>-<hytale-version>
#    (created from main when missing).
# 5. With --push: pushes that archive branch, then dev.
#
# Usage:
#   scripts/weekly-update.sh [--push]
#
# Environment overrides:
#   HYTALE_SOURCE_DIR         shared source checkout (default: /var/home/Nesios/Documents/GitHub/hytale-shared-source)
#   HYTALE_SOURCE_BRANCH      branch to build (default: release)
#   HYTALE_SOURCE_NO_FETCH=1  skip git fetch (use the checkout as-is)
#   JAVA_HOME                 JDK 25 installation (auto-detected if unset)

set -euo pipefail

MOD_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE_DIR="${HYTALE_SOURCE_DIR:-/var/home/Nesios/Documents/GitHub/hytale-shared-source}"
SOURCE_BRANCH="${HYTALE_SOURCE_BRANCH:-release}"
PUSH=0

for arg in "$@"; do
    case "$arg" in
        --push) PUSH=1 ;;
        -h|--help)
            sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

info() { printf '==> %s\n' "$*"; }
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Java 25
# ---------------------------------------------------------------------------
java_major() {
    "$1/bin/java" -version 2>&1 | sed -n 's/.*version "\([0-9][0-9]*\).*/\1/p' | head -n 1
}

find_java() {
    local candidate
    for candidate in \
        "${JAVA_HOME:-}" \
        "$HOME/.sdkman/candidates/java/25.0.5.0+8-tem" \
        "$HOME"/.sdkman/candidates/java/25* \
        "$HOME/.sdkman/candidates/java/current" \
        /usr/lib/jvm/*25* \
        /usr/lib/jvm/*-25-*; do
        [ -n "$candidate" ] || continue
        if [ -x "$candidate/bin/java" ] && [ "$(java_major "$candidate")" = "25" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

JAVA_HOME="$(find_java)" || fail "JDK 25 not found. Set JAVA_HOME to a JDK 25 installation."
export JAVA_HOME
export PATH="$JAVA_HOME/bin:$PATH"
info "Using Java: $("$JAVA_HOME/bin/java" -version 2>&1 | head -n 1)"

# ---------------------------------------------------------------------------
# Repository state: work on dev, keep main as the validated release
# ---------------------------------------------------------------------------
cd "$MOD_DIR"
[ -d .git ] || fail "$MOD_DIR is not a git repository."
[ -z "$(git status --porcelain)" ] || fail "Mod repository has uncommitted changes; commit or stash them first."
git show-ref --verify --quiet refs/heads/main || fail "Branch 'main' not found."

# Capture the validated main release before touching dev (used for the archive branch).
main_prop() {
    git show "main:gradle.properties" | sed -n "s/^$1[[:space:]]*=[[:space:]]*//p" | head -n 1
}
MAIN_VERSION="$(main_prop version)"
MAIN_HYTALE_VERSION="$(main_prop hytale_version)"
[ -n "$MAIN_VERSION" ] && [ -n "$MAIN_HYTALE_VERSION" ] || fail "Could not read version/hytale_version from main:gradle.properties."
ARCHIVE_BRANCH="old/${MAIN_VERSION}-${MAIN_HYTALE_VERSION}"

if git show-ref --verify --quiet refs/heads/dev; then
    git checkout --quiet dev
    if git merge-base --is-ancestor dev main; then
        # dev was merged into main since the last run: pick up main's state.
        git merge --ff-only --quiet main
    fi
else
    git checkout --quiet -b dev main
fi
info "Branch: $(git branch --show-current) ($(git rev-parse --short HEAD))"

LOG_DIR="$MOD_DIR/logs/weekly-update"
mkdir -p "$LOG_DIR"

# ---------------------------------------------------------------------------
# Fetch shared source
# ---------------------------------------------------------------------------
[ -d "$SOURCE_DIR/.git" ] || fail "Shared source repository not found at $SOURCE_DIR"
[ -z "$(git -C "$SOURCE_DIR" status --porcelain)" ] || fail "Shared source checkout at $SOURCE_DIR has uncommitted changes; clean it first."

if [ "${HYTALE_SOURCE_NO_FETCH:-0}" = "1" ]; then
    info "Skipping fetch (HYTALE_SOURCE_NO_FETCH=1)."
else
    info "Updating shared source ($SOURCE_BRANCH)..."
    if ! git -C "$SOURCE_DIR" fetch --prune --tags origin; then
        fail "Failed to fetch shared source from origin in $SOURCE_DIR."
    fi
fi
git -C "$SOURCE_DIR" checkout --quiet "$SOURCE_BRANCH"
if ! git -C "$SOURCE_DIR" merge --ff-only "origin/$SOURCE_BRANCH" >/dev/null; then
    fail "Could not fast-forward $SOURCE_BRANCH to origin/$SOURCE_BRANCH in $SOURCE_DIR."
fi

SOURCE_COMMIT="$(git -C "$SOURCE_DIR" rev-parse --short HEAD)"
SOURCE_DATE="$(git -C "$SOURCE_DIR" log -1 --format=%cs)"
SOURCE_SUBJECT="$(git -C "$SOURCE_DIR" log -1 --format=%s)"
info "Shared source: $SOURCE_COMMIT ($SOURCE_DATE) $SOURCE_SUBJECT"

# ---------------------------------------------------------------------------
# Build the server from the updated shared source
# ---------------------------------------------------------------------------
info "Building the Hytale server from source (this may take a few minutes)..."
SERVER_LOG="$LOG_DIR/shared-source-server.log"

if ! (cd "$SOURCE_DIR/HytaleServer" && ./mvnw -B \
        -DskipTests -DskipITs -Dmaven.javadoc.skip=true -Dlicense.skip=true \
        package) >"$SERVER_LOG" 2>&1; then
    tail -n 40 "$SERVER_LOG" >&2
    fail "Shared source server build failed. Full log: $SERVER_LOG"
fi

SERVER_JAR="$(find "$SOURCE_DIR/HytaleServer/Server/target" -maxdepth 1 \
    -name 'Server-*.jar' ! -name 'original-*' -printf '%T@ %p\n' 2>/dev/null \
    | sort -nr | head -n 1 | cut -d' ' -f2-)"
[ -n "$SERVER_JAR" ] && [ -f "$SERVER_JAR" ] || fail "Could not find the server jar built from shared source."
info "Server jar: $SERVER_JAR"

# ---------------------------------------------------------------------------
# Compatibility check
# ---------------------------------------------------------------------------
COMPAT_LOG="$LOG_DIR/compatibility-check.log"

info "Checking mod compatibility against the built server..."
if ! ./gradlew clean compileJava -PhytaleServerJar="$SERVER_JAR" --no-daemon --console=plain \
        >"$COMPAT_LOG" 2>&1; then
    tail -n 40 "$COMPAT_LOG" >&2
    fail "Compatibility check failed: the mod does not compile against shared source $SOURCE_COMMIT. No version bump was made. Full log: $COMPAT_LOG"
fi
info "Mod is compatible with shared source $SOURCE_COMMIT."

# ---------------------------------------------------------------------------
# Version bump + release build on dev
# ---------------------------------------------------------------------------
PROPS="$MOD_DIR/gradle.properties"
MANIFEST="$MOD_DIR/src/main/resources/manifest.json"
OLD_VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*//p' "$PROPS" | head -n 1)"
[[ "$OLD_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || fail "Unexpected version '$OLD_VERSION' in $PROPS"
NEW_VERSION="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}.$((BASH_REMATCH[3] + 1))"

info "Bumping version on dev: $OLD_VERSION -> $NEW_VERSION"
PROPS_BAK="$(mktemp)"
MANIFEST_BAK="$(mktemp)"
cp "$PROPS" "$PROPS_BAK"
cp "$MANIFEST" "$MANIFEST_BAK"
sed -i "s/^version[[:space:]]*=.*/version = $NEW_VERSION/" "$PROPS"

BUILD_LOG="$LOG_DIR/release-build.log"
if ! ./gradlew clean build -PhytaleServerJar="$SERVER_JAR" --no-daemon --console=plain \
        >"$BUILD_LOG" 2>&1; then
    tail -n 40 "$BUILD_LOG" >&2
    cp "$PROPS_BAK" "$PROPS"
    cp "$MANIFEST_BAK" "$MANIFEST"
    rm -f "$PROPS_BAK" "$MANIFEST_BAK"
    fail "Release build failed; version rolled back to $OLD_VERSION. Full log: $BUILD_LOG"
fi
rm -f "$PROPS_BAK" "$MANIFEST_BAK"

JAR="$MOD_DIR/build/libs/MCPickup-$NEW_VERSION.jar"
[ -f "$JAR" ] || fail "Build finished but $JAR was not produced."
info "Release build: $JAR"

git add gradle.properties src/main/resources/manifest.json
if ! git diff --cached --quiet; then
    git commit --quiet -m "Release MCPickup $NEW_VERSION"
    info "Committed on dev: Release MCPickup $NEW_VERSION"
else
    info "No changes to commit on dev."
fi

# ---------------------------------------------------------------------------
# Archive the validated main build on old/<mod-version>-<hytale-version>
# ---------------------------------------------------------------------------
if git show-ref --verify --quiet "refs/heads/$ARCHIVE_BRANCH"; then
    info "Archive branch $ARCHIVE_BRANCH already exists."
else
    git branch "$ARCHIVE_BRANCH" main
    info "Created archive branch $ARCHIVE_BRANCH from main."
fi

# ---------------------------------------------------------------------------
# Push
# ---------------------------------------------------------------------------
if [ "$PUSH" -eq 1 ]; then
    info "Pushing $ARCHIVE_BRANCH and dev..."
    git push -u origin "$ARCHIVE_BRANCH" || fail "Failed to push $ARCHIVE_BRANCH."
    git push -u origin dev || fail "Failed to push dev."
    info "Pushed $ARCHIVE_BRANCH and dev."
else
    info "Not pushing. To publish: git push -u origin $ARCHIVE_BRANCH && git push -u origin dev"
fi

printf '\nDone.\n  Mod version   : %s (dev)\n  Archive branch: %s (from main)\n  Source        : %s (%s)\n  Server jar    : %s\n  Mod jar       : %s (not committed; attach it to the GitHub release)\n' \
    "$NEW_VERSION" "$ARCHIVE_BRANCH" "$SOURCE_COMMIT" "$SOURCE_DATE" "$SERVER_JAR" "$JAR"
