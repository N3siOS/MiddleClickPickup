package dev.nesios.mcpickup;

import com.hypixel.hytale.server.core.modules.interaction.interaction.config.Interaction;
import com.hypixel.hytale.server.core.plugin.JavaPlugin;
import com.hypixel.hytale.server.core.plugin.JavaPluginInit;
import com.hypixel.hytale.server.core.util.Config;
import dev.nesios.mcpickup.config.PickConfig;
import dev.nesios.mcpickup.interaction.MCPickupPickBlockInteraction;
import dev.nesios.mcpickup.system.PickInteractionSystem;

import javax.annotation.Nonnull;

/**
 * MCPickup - enables pick-block in Adventure mode: middle-click
 * on a block selects the matching item from the player's inventory, like in
 * Creative.
 */
public final class MCPickupPlugin extends JavaPlugin {

    private final Config<PickConfig> pickConfig;

    public MCPickupPlugin(@Nonnull JavaPluginInit init) {
        super(init);
        this.pickConfig = this.withConfig("mcpickup", PickConfig.CODEC);
    }

    @Override
    protected void setup() {
        this.pickConfig.save();

        // Asset packs are parsed during LoadAssetEvent, which is dispatched
        // after every plugin's setup(), so registering the custom interaction
        // type here guarantees the pack's child asset can resolve it.
        Interaction.CODEC.register(MCPickupPickBlockInteraction.INTERACTION_TYPE, MCPickupPickBlockInteraction.class, MCPickupPickBlockInteraction.CODEC);

        // The interaction reads this on every pick, so runtime config changes
        // apply immediately.
        MCPickupPickBlockInteraction.setMergeWithHotbarSupplier(() -> {
            var pickConfig = this.pickConfig.get();
            return pickConfig == null || pickConfig.isMergeWithHotbar();
        });

        this.getEntityStoreRegistry().registerSystem(new PickInteractionSystem(this.pickConfig));
        this.getLogger().atInfo().log("MCPickup: server-side pick-block interaction enabled for Adventure mode.");
    }
}
