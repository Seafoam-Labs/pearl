test {
    _ = @import("desktop/icons/model.zig");
    _ = @import("desktop/icons/state.zig");
    _ = @import("desktop/icons/layout.zig");
    _ = @import("services/sched_profiles.zig");
    _ = @import("services/sched_editor.zig");
    _ = @import("services/sched_systemd.zig");
    _ = @import("services/autostart_policy.zig");
    _ = @import("services/default_apps.zig");
    _ = @import("services/autostart_session.zig");
    _ = @import("desktop/calculator.zig");
    _ = @import("services/notification_filter_policy.zig");
    _ = @import("desktop/window_switcher.zig");
    _ = @import("desktop/window_menu.zig");
    _ = @import("desktop/pinboard_policy.zig");
    _ = @import("services/audio_feedback.zig");
    _ = @import("services/brightness_feedback.zig");
    _ = @import("services/brightness_model.zig");
    _ = @import("services/brightness_events.zig");
    _ = @import("services/night_light_policy.zig");
    _ = @import("desktop/workspace_policy.zig");
    _ = @import("desktop/task_model.zig");
    _ = @import("settings/bar_model.zig");
    _ = @import("settings/bar_dock_fields.zig");
    _ = @import("libpearl").package_model;
    _ = @import("libpearl").palette_resolver;
    _ = @import("libpearl").style;
    _ = @import("plugins/model.zig");
    _ = @import("plugins/placement.zig");
    _ = @import("plugins/artwork_policy.zig");
    _ = @import("plugins/discovery_policy.zig");
    _ = @import("settings/live_protocol.zig");
    _ = @import("plugins/protocol.zig");
    _ = @import("config/ini.zig");
    _ = @import("config/json_keys.zig");
    _ = @import("pearl-themes").qt;
    _ = @import("settings/distribution.zig");
    _ = @import("settings/editor_protocol.zig");
    _ = @import("settings/transfer.zig");
    _ = @import("config/draft.zig");
    _ = @import("libpearl").appearance;
    _ = @import("settings/activation.zig");
    _ = @import("settings/options.zig");
    _ = @import("settings/protocol.zig");
    _ = @import("settings/search_index.zig");
    _ = @import("settings/system_info.zig");
    _ = @import("config/dms_import.zig");
    _ = @import("desktop/dock_policy.zig");
    _ = @import("services/clipboard_policy.zig");
    _ = @import("lock/conversation.zig");
    _ = @import("services/idle_policy.zig");
    _ = @import("services/power_presentation.zig");
    _ = @import("desktop/text.zig");
    _ = @import("config/power_patch.zig");
    _ = @import("config/sound_patch.zig");
    _ = @import("services/session_environment.zig");
    _ = @import("config/aqueous_model.zig");
    _ = @import("config/aqueous_presentation.zig");
    _ = @import("config/aqueous_draft.zig");
    _ = @import("config/border_theme.zig");
    _ = @import("config/decoration_mode.zig");
    _ = @import("config/aqueous_contract.zig");
    _ = @import("config/aqueous_instance.zig");
    _ = @import("config/aqueous_collections.zig");
    _ = @import("config/aqueous_rule_editor.zig");
    _ = @import("config/aqueous_transactions.zig");
    _ = @import("config/aqueous_display_mutations.zig");
    _ = @import("config/aqueous_display_setup.zig");
    _ = @import("config/preferences.zig");
    _ = @import("config/background_policy.zig");
    _ = @import("config/background_picker.zig");
    _ = @import("config/skwd_wall_protocol.zig");
    _ = @import("config/skwd_wall_still.zig");
    _ = @import("config/bar_dock_presets.zig");
    _ = @import("config/appearance_bundle.zig");
    _ = @import("config/slideshow_policy.zig");
    _ = @import("desktop/bar_opacity.zig");
    _ = @import("desktop/bar_visibility.zig");
    _ = @import("config/merge.zig");
    _ = @import("services/notification_policy.zig");
    _ = @import("services/connectivity_policy.zig");
    _ = @import("services/bluetooth_unit_policy.zig");
    _ = @import("services/network_presentation.zig");
    _ = @import("desktop/policy.zig");
    _ = @import("desktop/resource_model.zig");
    _ = @import("desktop/settings_navigation.zig");
    _ = @import("desktop/calendar_model.zig");
    _ = @import("desktop/emoji_model.zig");
    _ = @import("services/view_ownership.zig");
    _ = @import("ui/surfaces/policy.zig");
    _ = @import("ui/surfaces/osk_policy.zig");
    _ = @import("desktop/osk_layout.zig");
    _ = @import("cli/options.zig");
    _ = @import("cli/protocol.zig");
    _ = @import("cli/report.zig");
    _ = @import("core/tests.zig");
    _ = @import("core/log_events.zig");
    _ = @import("libpearl").safe_text;
    _ = @import("aqueous/tests.zig");
    _ = @import("libpearl").theme;
    _ = @import("ui/i18n.zig");
}

comptime {
    _ = @import("services/policy.zig");
}

test {
    _ = @import("plugins/activity_policy.zig");
    _ = @import("plugins/display_policy.zig");
    _ = @import("plugins/display_feed.zig");
    _ = @import("plugins/process_policy.zig");
    _ = @import("plugins/example_manifest_test.zig");
}

test {
    _ = @import("cli/journal.zig");
}
