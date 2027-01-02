//! Accessibility page content. Aqueous and Speech Dispatcher remain the owners
//! of their respective settings; this file only presents and invokes their APIs.
const std = @import("std");
const gtk = @import("gtk4");
const gio = @import("gio2");
const object = @import("gobject2");
const ui = @import("live_protocol.zig");
const e = @import("../aqueous/entities.zig");
const m = @import("../config/aqueous_model.zig");
const policy = @import("../config/speech_dispatcher.zig");
const Editor = @import("editor.zig").Editor;
const AqueousEditor = @import("aqueous_editor.zig").Editor;
const Text = @import("../services/policy.zig").Text;
const w = @import("libpearl").widgets;
const i18n = @import("i18n");
const a = std.heap.c_allocator;

pub const Control = struct { id: []const u8, widget: *gtk.Widget };
const Connection = struct { object: *object.Object, id: c_ulong };
const Card = struct { outer: *gtk.Box, body: *gtk.Box };
const PendingAction = enum { set, test_speech, reload };
const EditBinding = struct { view: *View, index: usize };
const ButtonBinding = struct { view: *View, action: PendingAction };

pub const View = struct {
    host: *gtk.Box,
    window: *gtk.Window,
    editor: *Editor,
    aqueous_editor: *AqueousEditor,

    /// These two boxes are field bodies for Aqueous ViewFor, not cards. The
    /// page owns the cards around them.
    colorblind_host: *gtk.Box = undefined,
    screen_reader_host: *gtk.Box = undefined,
    /// Null means that Preferences did not provide its OSK host. The visible
    /// preview in that case is deliberately not a second settings backend.
    osk_host: ?*gtk.Box = null,
    osk_preview: ?*gtk.Box = null,

    colorblind_card: *gtk.Box = undefined,
    osk_card: *gtk.Box = undefined,
    screen_reader_card: *gtk.Box = undefined,
    speech_card: *gtk.Box = undefined,

    colorblind_status: *gtk.Label = undefined,
    colorblind_display_hint: *gtk.Label = undefined,
    colorblind_override_hint: *gtk.Label = undefined,
    osk_status: *gtk.Label = undefined,

    screen_reader_status: *gtk.Label = undefined,
    screen_reader_secondary: *gtk.Label = undefined,
    screen_reader_policy_status: *gtk.Label = undefined,
    screen_reader_upgrade: *gtk.Label = undefined,
    screen_reader_lifecycle: *gtk.Label = undefined,
    screen_reader_orca_status: *gtk.Label = undefined,
    screen_reader_orca_preferences: *gtk.Button = undefined,
    /// Probe bindings for the screen-reader presentation and its optional action.
    /// The policy editor is owned by Aqueous and can be found with
    /// screenReaderPolicyWidget().
    screen_reader_controls: [6]Control = undefined,

    speech_status: *gtk.Label = undefined,
    speech_config: *gtk.Label = undefined,
    speech_source: *gtk.Label = undefined,
    speech_install_hint: *gtk.Label = undefined,
    speech_pending: *gtk.Label = undefined,
    speech_error: *gtk.Label = undefined,
    speech_test_status: *gtk.Label = undefined,
    speech_draft_status: *gtk.Label = undefined,

    speech_module: *gtk.DropDown = undefined,
    speech_voice_type: *gtk.DropDown = undefined,
    speech_language: *gtk.DropDown = undefined,
    speech_rate: *gtk.SpinButton = undefined,
    speech_pitch: *gtk.SpinButton = undefined,
    speech_pitch_range: *gtk.SpinButton = undefined,
    speech_volume: *gtk.SpinButton = undefined,
    speech_apply: *gtk.Button = undefined,
    speech_test: *gtk.Button = undefined,
    speech_reload: *gtk.Button = undefined,
    /// Stable IDs for window probe code, in directive order followed by the
    /// three actions.
    speech_controls: [10]Control = undefined,

    edit_bindings: [7]EditBinding = undefined,
    button_bindings: [3]ButtonBinding = undefined,
    connections: [16]Connection = undefined,
    connection_count: usize = 0,

    /// Raw JSON owns all strings borrowed by decoded snapshots. In particular,
    /// a failed or pending refresh cannot invalidate the last good values.
    current_speech_raw: ?[]u8 = null,
    last_good_speech_raw: ?[]u8 = null,
    speech_live_valid: bool = false,
    speech_options_requested: bool = false,
    dirty: [7]bool = @splat(false),
    filling: bool = false,
    destroying: bool = false,
    built: bool = false,
    screen_reader_orca_available: bool = false,
    action_pending: ?PendingAction = null,
    action_live_revision: u64 = 0,
    action_revision: [32]u8 = undefined,
    action_revision_len: usize = 0,
    action_digest: [64]u8 = @splat(0),
    action_test_status_before: ui.SpeechTestStatus = .idle,
    action_test_saw_pending: bool = false,
    action_reload_needed_before: bool = false,
    action_error_before: Text(128) = .{},
    revealed: ?*gtk.Widget = null,

    /// The optional OSK host is mounted immediately and remains owned by
    /// Preferences. The two Aqueous hosts are passed to ViewFor later.
    pub fn create(host: *gtk.Box, window: *gtk.Window, editor: *Editor, aqueous_editor: *AqueousEditor, osk_host: ?*gtk.Box) !*View {
        const self = try a.create(View);
        self.* = .{
            .host = host,
            .window = window,
            .editor = editor,
            .aqueous_editor = aqueous_editor,
        };
        errdefer self.destroy();
        while (host.as(gtk.Widget).getFirstChild()) |child| host.remove(child);
        self.build(osk_host);
        self.built = true;
        self.update();
        return self;
    }

    fn build(self: *View, osk_host: ?*gtk.Box) void {
        const colorblind = self.makeCard(
            i18n.dtr("pearl", "Colorblind filter"),
            i18n.dtr("pearl", "Aqueous display color filtering"),
        );
        self.colorblind_card = colorblind.body;
        self.colorblind_host = w.column(0);
        self.colorblind_host.as(gtk.Widget).addCssClass("settings-section-body");
        colorblind.body.append(self.colorblind_host.as(gtk.Widget));
        self.colorblind_status = self.note(colorblind.body, "");
        self.colorblind_display_hint = self.note(colorblind.body, i18n.dtr("pearl", "The filter changes the display output only; it does not change screenshots, screen recordings, or captured frames."));
        self.colorblind_override_hint = self.note(colorblind.body, i18n.dtr("pearl", "Per-display overrides remain in Displays / Advanced output configuration and are not duplicated here."));

        const osk = self.makeCard(
            i18n.dtr("pearl", "On-screen keyboard"),
            i18n.dtr("pearl", "Pearl shell keyboard preferences"),
        );
        self.osk_card = osk.body;
        self.osk_status = self.note(osk.body, "");
        self.osk_host = osk_host;
        if (osk_host) |host_| {
            // Preferences retains ownership and all existing schema/draft
            // behavior. Detach an old System parent if the caller has not
            // removed it yet; do not clone or rebind these controls here.
            if (host_.as(gtk.Widget).getParent()) |parent| {
                if (object.ext.cast(gtk.Box, parent)) |box| box.remove(host_.as(gtk.Widget));
            }
            osk.body.append(host_.as(gtk.Widget));
            self.osk_status.as(gtk.Widget).setVisible(0);
        } else {
            self.osk_preview = w.column(0);
            const preview = self.osk_preview.?;
            osk.body.append(preview.as(gtk.Widget));
            setLabel(self.osk_status, i18n.dtr("pearl", "On-screen keyboard preferences are unavailable in this preview. Open Settings with a Pearl session to edit them."), false);
            self.osk_status.as(gtk.Widget).setVisible(1);
            self.buildOskPreview();
        }

        const screen_reader = self.makeCard(
            i18n.dtr("pearl", "Screen reader"),
            i18n.dtr("pearl", "Aqueous policy and live Orca owner status"),
        );
        self.screen_reader_card = screen_reader.body;
        self.screen_reader_status = self.note(screen_reader.body, i18n.dtr("pearl", "Screen reader status is loading…"));
        self.screen_reader_secondary = self.note(screen_reader.body, "");
        self.screen_reader_policy_status = self.note(screen_reader.body, "");
        self.screen_reader_host = w.column(0);
        self.screen_reader_host.as(gtk.Widget).addCssClass("settings-section-body");
        screen_reader.body.append(self.screen_reader_host.as(gtk.Widget));
        self.screen_reader_upgrade = self.note(screen_reader.body, i18n.dtr("pearl", "Aqueous policy controls are not loaded yet."));
        self.screen_reader_lifecycle = self.note(screen_reader.body, i18n.dtr("pearl", "Aqueous owns the screen-reader process lifecycle. It uses orca --replace to hand off an existing reader and stops only the process it started. The optional Orca Preferences action only opens Orca's own setup UI and does not change that lifecycle."));
        self.screen_reader_orca_status = self.note(screen_reader.body, "");
        self.screen_reader_orca_status.as(gtk.Widget).setVisible(0);
        const orca_actions = w.actionFlow(1);
        screen_reader.body.append(orca_actions.as(gtk.Widget));
        const orca_title = i18n.dtr("pearl", "Open Orca preferences…");
        self.screen_reader_orca_preferences = w.wrappingButton(orca_title);
        w.name(self.screen_reader_orca_preferences.as(gtk.Widget), orca_title);
        orca_actions.insert(self.screen_reader_orca_preferences.as(gtk.Widget), -1);
        self.screen_reader_orca_preferences.as(gtk.Widget).setVisible(0);
        const orca_signal = gtk.Button.signals.clicked.connect(self.screen_reader_orca_preferences, *View, orcaPreferencesClicked, self, .{});
        self.remember(self.screen_reader_orca_preferences.as(object.Object), orca_signal);
        self.screen_reader_controls = .{
            .{ .id = "screen_reader.status", .widget = self.screen_reader_status.as(gtk.Widget) },
            .{ .id = "screen_reader.secondary", .widget = self.screen_reader_secondary.as(gtk.Widget) },
            .{ .id = "screen_reader.policy", .widget = self.screen_reader_policy_status.as(gtk.Widget) },
            .{ .id = "screen_reader.upgrade", .widget = self.screen_reader_upgrade.as(gtk.Widget) },
            .{ .id = "screen_reader.orca_status", .widget = self.screen_reader_orca_status.as(gtk.Widget) },
            .{ .id = "screen_reader.orca_preferences", .widget = self.screen_reader_orca_preferences.as(gtk.Widget) },
        };

        const speech = self.makeCard(
            i18n.dtr("pearl", "Speech"),
            i18n.dtr("pearl", "Speech Dispatcher defaults used by Orca and other text-to-speech clients"),
        );
        self.speech_card = speech.body;
        self.speech_status = self.note(speech.body, i18n.dtr("pearl", "Speech settings are loading…"));
        self.speech_config = self.note(speech.body, "");
        self.speech_config.setSelectable(1);
        self.speech_source = self.note(speech.body, "");
        self.speech_install_hint = self.note(speech.body, "");
        self.speech_pending = self.note(speech.body, "");
        self.speech_error = self.note(speech.body, "");
        self.speech_test_status = self.note(speech.body, i18n.dtr("pearl", "No speech test has run."));
        self.speech_draft_status = self.note(speech.body, "");

        self.speech_module = self.speechDropdown(speech.body, 0, i18n.dtr("pearl", "Output module"), &policy.fallback_modules);
        self.speech_voice_type = self.speechDropdown(speech.body, 1, i18n.dtr("pearl", "Voice type"), &policy.voice_types);
        self.speech_language = self.speechDropdown(speech.body, 2, i18n.dtr("pearl", "Language"), &policy.fallback_languages);
        self.speech_rate = self.speechNumber(speech.body, 3, i18n.dtr("pearl", "Rate"));
        self.speech_pitch = self.speechNumber(speech.body, 4, i18n.dtr("pearl", "Pitch"));
        self.speech_pitch_range = self.speechNumber(speech.body, 5, i18n.dtr("pearl", "Pitch range"));
        self.speech_volume = self.speechNumber(speech.body, 6, i18n.dtr("pearl", "Volume"));

        const actions = w.actionFlow(3);
        speech.body.append(actions.as(gtk.Widget));
        self.speech_apply = self.speechButton(actions, 0, i18n.dtr("pearl", "Apply"));
        self.speech_apply.as(gtk.Widget).addCssClass("pearl-primary");
        self.speech_test = self.speechButton(actions, 1, i18n.dtr("pearl", "Test speech"));
        self.speech_reload = self.speechButton(actions, 2, i18n.dtr("pearl", "Reload"));
        self.speech_controls = .{
            .{ .id = "speech.module", .widget = self.speech_module.as(gtk.Widget) },
            .{ .id = "speech.voice_type", .widget = self.speech_voice_type.as(gtk.Widget) },
            .{ .id = "speech.language", .widget = self.speech_language.as(gtk.Widget) },
            .{ .id = "speech.rate", .widget = self.speech_rate.as(gtk.Widget) },
            .{ .id = "speech.pitch", .widget = self.speech_pitch.as(gtk.Widget) },
            .{ .id = "speech.pitch_range", .widget = self.speech_pitch_range.as(gtk.Widget) },
            .{ .id = "speech.volume", .widget = self.speech_volume.as(gtk.Widget) },
            .{ .id = "speech.apply", .widget = self.speech_apply.as(gtk.Widget) },
            .{ .id = "speech.test", .widget = self.speech_test.as(gtk.Widget) },
            .{ .id = "speech.reload", .widget = self.speech_reload.as(gtk.Widget) },
        };
        _ = self.note(speech.body, i18n.dtr("pearl", "Edits are applied only to the Speech Dispatcher user configuration. Apply is explicit; Pearl preferences and Aqueous TOML are not written."));
    }

    fn makeCard(self: *View, title: [:0]const u8, summary: [:0]const u8) Card {
        const outer = w.column(8);
        outer.as(gtk.Widget).addCssClass("accessibility-section");
        self.host.append(outer.as(gtk.Widget));
        const heading = w.label(title, "settings-group-heading");
        setHeading(heading, 2);
        outer.append(heading.as(gtk.Widget));
        outer.append(w.label(summary, "pearl-secondary").as(gtk.Widget));
        const body = w.column(12);
        body.as(gtk.Widget).addCssClass("settings-card");
        body.as(gtk.Widget).addCssClass("accessibility-card");
        outer.append(body.as(gtk.Widget));
        return .{ .outer = outer, .body = body };
    }

    fn note(self: *View, host: *gtk.Box, text: [:0]const u8) *gtk.Label {
        _ = self;
        const label = w.label(text, "pearl-secondary");
        host.append(label.as(gtk.Widget));
        return label;
    }

    fn buildOskPreview(self: *View) void {
        const preview = self.osk_preview orelse return;
        preview.append(w.label(i18n.dtr("pearl", "Preview only — no OSK preferences are mounted."), "settings-row-title").as(gtk.Widget));
        const enabled = gtk.Switch.new();
        enabled.as(gtk.Widget).setSensitive(0);
        w.formRow(preview, i18n.dtr("pearl", "Enable onscreen keyboard"), null, enabled.as(gtk.Widget));
        const automatic = gtk.Switch.new();
        automatic.as(gtk.Widget).setSensitive(0);
        w.formRow(preview, i18n.dtr("pearl", "Show automatically when a text field is focused"), null, automatic.as(gtk.Widget));
        const choices = [_:null]?[*:0]const u8{ i18n.dtr("pearl", "Comfortable"), i18n.dtr("pearl", "Compact"), null };
        const size = gtk.DropDown.newFromStrings(@ptrCast(&choices));
        size.as(gtk.Widget).setSensitive(0);
        w.formRow(preview, i18n.dtr("pearl", "Key size"), null, size.as(gtk.Widget));
        const number_row = gtk.Switch.new();
        number_row.as(gtk.Widget).setSensitive(0);
        w.formRow(preview, i18n.dtr("pearl", "Number row"), null, number_row.as(gtk.Widget));
        const follow = gtk.Switch.new();
        follow.as(gtk.Widget).setSensitive(0);
        w.formRow(preview, i18n.dtr("pearl", "Follow the active keyboard layout"), null, follow.as(gtk.Widget));
    }

    fn speechDropdown(self: *View, host: *gtk.Box, index: usize, title: [:0]const u8, options: []const []const u8) *gtk.DropDown {
        const initial = [_:null]?[*:0]const u8{ speechUnsetLabel().ptr, null };
        const dropdown = gtk.DropDown.newFromStrings(@ptrCast(&initial));
        w.formRow(host, title, null, dropdown.as(gtk.Widget));
        self.edit_bindings[index] = .{ .view = self, .index = index };
        const signal = object.Object.signals.notify.connect(dropdown.as(object.Object), *EditBinding, speechDropdownChanged, &self.edit_bindings[index], .{ .detail = "selected" });
        self.remember(dropdown.as(object.Object), signal);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const was_filling = self.filling;
        self.filling = true;
        defer self.filling = was_filling;
        setSpeechDropdownOptions(dropdown, scratch.allocator(), options, null);
        return dropdown;
    }

    fn speechNumber(self: *View, host: *gtk.Box, index: usize, title: [:0]const u8) *gtk.SpinButton {
        const spin = gtk.SpinButton.newWithRange(policy.min_number, policy.max_number, 1);
        spin.setDigits(0);
        w.formRow(host, title, i18n.dtr("pearl", "Speech Dispatcher numeric default"), spin.as(gtk.Widget));
        self.edit_bindings[index] = .{ .view = self, .index = index };
        const signal = gtk.SpinButton.signals.value_changed.connect(spin, *EditBinding, speechNumberChanged, &self.edit_bindings[index], .{});
        self.remember(spin.as(object.Object), signal);
        return spin;
    }

    fn speechButton(self: *View, host: *gtk.FlowBox, index: usize, title: [:0]const u8) *gtk.Button {
        const button = w.wrappingButton(title);
        w.name(button.as(gtk.Widget), title);
        host.insert(button.as(gtk.Widget), -1);
        self.button_bindings[index] = .{ .view = self, .action = @fromBackingInt(@intCast(index)) };
        const signal = gtk.Button.signals.clicked.connect(button, *ButtonBinding, speechButtonClicked, &self.button_bindings[index], .{});
        self.remember(button.as(object.Object), signal);
        return button;
    }

    fn remember(self: *View, instance: *object.Object, signal: c_ulong) void {
        if (signal == 0) return;
        if (self.connection_count >= self.connections.len) {
            object.signalHandlerDisconnect(instance, signal);
            return;
        }
        self.connections[self.connection_count] = .{ .object = instance, .id = signal };
        self.connection_count += 1;
    }

    fn disconnect(self: *View) void {
        for (self.connections[0..self.connection_count]) |connection| object.signalHandlerDisconnect(connection.object, connection.id);
        self.connection_count = 0;
    }

    pub fn destroy(self: *View) void {
        if (self.destroying) return;
        self.destroying = true;
        self.disconnect();
        if (self.built) while (self.host.as(gtk.Widget).getFirstChild()) |child| self.host.remove(child);
        if (self.current_speech_raw) |raw| a.free(raw);
        if (self.last_good_speech_raw) |raw| a.free(raw);
        self.current_speech_raw = null;
        self.last_good_speech_raw = null;
        a.destroy(self);
    }

    /// Reveal a card or one of the stable speech controls. Aqueous field IDs
    /// reveal their corresponding external host; window.zig can additionally
    /// stage the exact Aqueous editor through its own reveal API.
    pub fn reveal(self: *View, id: []const u8) void {
        if (self.destroying) return;
        var target: ?*gtk.Widget = null;
        if (std.mem.eql(u8, id, "screen_reader.orca_preferences")) target = self.screen_reader_orca_preferences.as(gtk.Widget);
        for (self.speech_controls) |binding| if (std.mem.eql(u8, id, binding.id)) {
            target = binding.widget;
            break;
        };
        if (target == null) {
            if (std.mem.eql(u8, id, "speech") or std.mem.startsWith(u8, id, "speech.")) {
                target = self.speech_card.as(gtk.Widget);
            } else if (std.mem.eql(u8, id, "osk") or std.mem.startsWith(u8, id, "osk")) {
                if (self.osk_host) |host| {
                    target = host.as(gtk.Widget);
                } else if (self.osk_preview) |preview| {
                    target = preview.as(gtk.Widget);
                } else target = self.osk_card.as(gtk.Widget);
            } else if (std.mem.eql(u8, id, "screen_reader") or std.mem.eql(u8, id, "screen-reader") or std.mem.startsWith(u8, id, "accessibility.screen_reader")) {
                target = self.screen_reader_card.as(gtk.Widget);
            } else if (std.mem.eql(u8, id, "colorblind") or std.mem.startsWith(u8, id, "accessibility.color")) {
                target = self.colorblind_card.as(gtk.Widget);
            }
        }
        const widget = target orelse return;
        self.revealed = widget;
        if (!focusFirst(widget)) _ = widget.grabFocus();
    }

    /// Return the actual Aqueous policy editor when the helper has populated
    /// the external host. Null is honest for older helpers and loading states.
    pub fn screenReaderPolicyWidget(self: *View) ?*gtk.Widget {
        return firstFocusable(self.screen_reader_host.as(gtk.Widget));
    }

    pub fn update(self: *View) void {
        if (self.destroying) return;
        self.updateHelperHints();
        const bytes = self.editor.live orelse {
            self.showMissingLive();
            return;
        };
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const value = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch {
            self.showMissingLive();
            return;
        };
        if (value != .object) {
            self.showMissingLive();
            return;
        }
        var accessibility: ?ui.ScreenReaderStatus = null;
        var speech: ?ui.SpeechSnapshot = null;
        if (value.object.get("accessibility")) |item| {
            if (item != .null) accessibility = e.read(ui.ScreenReaderStatus, alloc, item) catch null;
        }
        if (value.object.get("speech")) |item| {
            if (item != .null) speech = e.read(ui.SpeechSnapshot, alloc, item) catch null;
        }
        if (accessibility) |status| self.showScreenReader(status) else self.showScreenReader(null);
        if (speech) |snapshot| self.showSpeech(snapshot) else self.showSpeechMissing();
        self.updateSpeechSensitivity();
    }

    fn showMissingLive(self: *View) void {
        self.showScreenReader(null);
        self.showSpeechMissing();
        self.updateSpeechSensitivity();
    }

    fn updateHelperHints(self: *View) void {
        const filter = helperField(self.aqueous_editor, "accessibility.color_filter");
        const strength = helperField(self.aqueous_editor, "accessibility.color_filter_strength");
        if (filter == false or strength == false) {
            const both_missing = filter == false and strength == false;
            setLabel(self.colorblind_status, if (both_missing)
                i18n.dtr("pearl", "This Aqueous helper does not expose colorblind filter controls. Upgrade Aqueous or use Advanced raw configuration.")
            else
                i18n.dtr("pearl", "This Aqueous helper does not expose all colorblind filter fields. The remaining fields stay available; upgrade Aqueous for the complete card."), true);
            self.colorblind_status.as(gtk.Widget).setVisible(1);
        } else if (filter == null or strength == null) {
            setLabel(self.colorblind_status, i18n.dtr("pearl", "Colorblind controls are waiting for the Aqueous helper snapshot."), false);
            self.colorblind_status.as(gtk.Widget).setVisible(1);
        } else self.colorblind_status.as(gtk.Widget).setVisible(0);

        const screen_reader_field = helperField(self.aqueous_editor, "accessibility.screen_reader");
        if (screen_reader_field == false) {
            setLabel(self.screen_reader_upgrade, i18n.dtr("pearl", "The Aqueous helper does not expose accessibility.screen_reader. Upgrade Aqueous to change the policy; the live status above remains read-only."), true);
            self.screen_reader_upgrade.as(gtk.Widget).setVisible(1);
        } else if (screen_reader_field == null) {
            setLabel(self.screen_reader_upgrade, i18n.dtr("pearl", "Aqueous policy controls are not loaded yet."), false);
            self.screen_reader_upgrade.as(gtk.Widget).setVisible(1);
        } else self.screen_reader_upgrade.as(gtk.Widget).setVisible(0);
    }

    fn showScreenReader(self: *View, maybe: ?ui.ScreenReaderStatus) void {
        self.updateOrcaPreferences(maybe);
        const status = maybe orelse {
            setLabel(self.screen_reader_status, i18n.dtr("pearl", "Screen reader status is not available in this settings snapshot."), true);
            setLabel(self.screen_reader_secondary, i18n.dtr("pearl", "Manager, monitoring and owner details were not reported."), false);
            setLabel(self.screen_reader_policy_status, i18n.dtr("pearl", "Policy: not reported"), false);
            self.screen_reader_status.as(gtk.Accessible).updateState(.busy, @as(c_int, 0), @as(c_int, -1));
            return;
        };
        const main = if (status.available and status.label.len > 0)
            status.label
        else switch (status.reason) {
            .older_compositor => i18n.dtr("pearl", "Screen reader status unavailable with this compositor"),
            .unavailable => screenReaderOwnerLabel(.unavailable),
            .none => i18n.dtr("pearl", "Screen reader status is unavailable"),
        };
        setLabel(self.screen_reader_status, main, true);
        self.screen_reader_status.as(gtk.Accessible).updateState(.busy, @as(c_int, @intFromBool(status.state == .starting)), @as(c_int, -1));

        var watcher_buffer: [64]u8 = undefined;
        var pointer_buffer: [64]u8 = undefined;
        const watchers = if (status.watcher_count) |count|
            std.fmt.bufPrint(&watcher_buffer, "Watcher count: {d}", .{count}) catch "Watcher count not reported"
        else
            "Watcher count not reported";
        const pointers = if (status.pointer_requester_count) |count|
            std.fmt.bufPrint(&pointer_buffer, "Pointer requesters: {d}", .{count}) catch "Pointer requesters not reported"
        else
            "Pointer requesters not reported";
        setLabelFmt(self.screen_reader_secondary, "{s} · {s} · {s} · {s} · {s}", .{
            managerLabel(status.manager),
            monitoringLabel(status.monitoring_enabled),
            grabLabel(status.grab_active),
            watchers,
            pointers,
        });
        setLabel(self.screen_reader_policy_status, policyLabel(status.policy), false);
    }

    fn updateOrcaPreferences(self: *View, maybe: ?ui.ScreenReaderStatus) void {
        const session_ready = self.editor.online and self.editor.ready and !self.editor.suspended and !self.editor.state.locked;
        const available = (if (maybe) |status| status.orca_available orelse false else false) and session_ready;
        self.screen_reader_orca_available = available;
        const ready = self.editor.target.page == .accessibility and session_ready and self.editor.live_command == null;
        const pending = self.editor.orca_preferences_state == .pending;
        self.screen_reader_orca_preferences.as(gtk.Widget).setVisible(@intFromBool(available));
        self.screen_reader_orca_preferences.as(gtk.Widget).setSensitive(@intFromBool(available and ready and !pending));
        switch (self.editor.orca_preferences_state) {
            .pending => {
                setLabel(self.screen_reader_orca_status, i18n.dtr("pearl", "Opening Orca preferences…"), true);
                self.screen_reader_orca_status.as(gtk.Widget).setVisible(1);
            },
            .succeeded => {
                setLabel(self.screen_reader_orca_status, i18n.dtr("pearl", "Orca preferences launch requested."), false);
                self.screen_reader_orca_status.as(gtk.Widget).setVisible(1);
            },
            .failed => {
                const code = self.editor.orca_preferences_error.slice();
                if (code.len > 0) {
                    setLabelFmt(self.screen_reader_orca_status, "Orca preferences could not be opened: {s}", .{code});
                } else setLabel(self.screen_reader_orca_status, i18n.dtr("pearl", "Orca preferences could not be opened."), true);
                self.screen_reader_orca_status.as(gtk.Widget).setVisible(1);
            },
            .idle => {
                if (maybe) |status| {
                    if (status.orca_available) |value| {
                        if (value) {
                            self.screen_reader_orca_status.as(gtk.Widget).setVisible(0);
                        } else {
                            setLabel(self.screen_reader_orca_status, i18n.dtr("pearl", "Orca preferences are unavailable."), false);
                            self.screen_reader_orca_status.as(gtk.Widget).setVisible(1);
                        }
                    } else {
                        setLabel(self.screen_reader_orca_status, i18n.dtr("pearl", "Orca preferences availability is not known."), false);
                        self.screen_reader_orca_status.as(gtk.Widget).setVisible(1);
                    }
                } else {
                    setLabel(self.screen_reader_orca_status, i18n.dtr("pearl", "Orca preferences availability is not reported."), false);
                    self.screen_reader_orca_status.as(gtk.Widget).setVisible(1);
                }
            },
        }
    }

    fn showSpeechMissing(self: *View) void {
        self.speech_live_valid = false;
        setLabel(self.speech_status, i18n.dtr("pearl", "Speech settings are unavailable because live settings are not loaded."), true);
        setLabel(self.speech_config, i18n.dtr("pearl", "Config: not reported"), false);
        setLabel(self.speech_source, i18n.dtr("pearl", "Source: not reported"), false);
        self.speech_install_hint.as(gtk.Widget).setVisible(0);
        setLabel(self.speech_pending, "", false);
        self.speech_pending.as(gtk.Widget).setVisible(0);
        self.speech_error.as(gtk.Widget).setVisible(0);
        setLabel(self.speech_test_status, i18n.dtr("pearl", "Speech test status is unavailable until live settings reload."), true);
        self.updateSpeechSensitivity();
    }

    fn showSpeech(self: *View, snapshot: ui.SpeechSnapshot) void {
        self.speech_live_valid = true;
        const pending = self.action_pending;
        const good = snapshot.available and !snapshot.pending and !snapshot.conflict and !snapshot.reload_required and snapshot.error_code == null;
        const matches = self.dirtyAny() and good and self.speechControlsMatch(snapshot);
        if (pending != null and !self.speechActionResponseArrived(snapshot, pending.?, good, matches)) {
            // An old page snapshot is not an action result. Keep the local
            // guard and the edited controls until the backend responds.
            self.showSpeechStatus(snapshot);
            self.updateSpeechSensitivity();
            return;
        }
        const completed = pending;
        self.action_pending = null;
        // An available, revisioned snapshot with no error is a good snapshot,
        // even when it legitimately contains no directive values (an empty
        // config after Reload). Error/pending/conflict snapshots never replace
        // the last good values while edits are retained.
        const retain = snapshot.available and validSpeechIdentity(snapshot) and snapshot.error_code == null and !snapshot.pending and !snapshot.conflict and !snapshot.reload_required and
            (!self.dirtyAny() or matches or completed == .reload and good);
        const current_bytes = std.json.Stringify.valueAlloc(a, snapshot, .{}) catch return;
        const last_bytes = if (retain) std.json.Stringify.valueAlloc(a, snapshot, .{}) catch null else null;
        replaceRaw(&self.current_speech_raw, current_bytes);
        if (last_bytes) |bytes| replaceRaw(&self.last_good_speech_raw, bytes);

        if (good and matches or completed == .reload and good) self.clearDirty();
        if (!self.dirtyAny()) {
            const raw = self.last_good_speech_raw orelse self.current_speech_raw;
            if (raw) |bytes| {
                var scratch = std.heap.ArenaAllocator.init(a);
                defer scratch.deinit();
                if (decodeSpeech(bytes, scratch.allocator()) catch null) |decoded| self.fillSpeechControls(decoded);
            } else self.fillSpeechControls(.{});
        }
        self.showSpeechStatus(snapshot);
        self.updateSpeechSensitivity();
        self.maybeQuerySpeechOptions(snapshot);
    }

    fn maybeQuerySpeechOptions(self: *View, snapshot: ui.SpeechSnapshot) void {
        if (self.destroying or self.speech_options_requested) return;
        if (!snapshot.available or snapshot.pending or snapshot.conflict or snapshot.reload_required or snapshot.error_code != null) return;
        if (self.editor.target.page != .accessibility or !self.editor.online or !self.editor.ready or self.editor.suspended or self.editor.state.locked or self.editor.live_command != null) return;
        if (snapshot.modules.len > 0 and snapshot.languages.len > 0) {
            self.speech_options_requested = true;
            return;
        }
        self.speech_options_requested = true;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const action = ui.SpeechAction{
            .view = "",
            .operation = "",
            .revision = snapshot.revision,
            .digest = snapshot.digest,
            .action = .query_options,
            .updates = &.{},
        };
        const bytes = std.json.Stringify.valueAlloc(alloc, action, .{}) catch {
            self.speech_options_requested = false;
            return;
        };
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch {
            self.speech_options_requested = false;
            return;
        };
        self.editor.liveAction(.@"speech.action", params) catch {
            self.speech_options_requested = false;
        };
    }

    fn speechActionResponseArrived(self: *View, snapshot: ui.SpeechSnapshot, pending: PendingAction, good: bool, matches: bool) bool {
        if (snapshot.pending) return false;
        if (pending == .test_speech and snapshot.@"test".status == .pending) {
            self.action_test_saw_pending = true;
            return false;
        }
        const test_changed = pending == .test_speech and (snapshot.@"test".status != self.action_test_status_before or self.action_test_saw_pending);
        const reload_changed = pending == .reload and self.action_reload_needed_before and !snapshot.conflict and !snapshot.reload_required and snapshot.error_code == null;
        const error_changed = if (snapshot.error_code) |code| !std.mem.eql(u8, code, self.action_error_before.slice()) else false;
        return self.editor.live_revision != self.action_live_revision or self.actionIdentityChanged(snapshot) or error_changed or test_changed or reload_changed or (pending == .set and good and matches);
    }

    fn actionIdentityChanged(self: *View, snapshot: ui.SpeechSnapshot) bool {
        const revision = self.action_revision[0..self.action_revision_len];
        return snapshot.revision.len != revision.len or !std.mem.eql(u8, snapshot.revision, revision) or snapshot.digest.len != 64 or !std.mem.eql(u8, snapshot.digest, self.action_digest[0..]);
    }

    fn showSpeechStatus(self: *View, snapshot: ui.SpeechSnapshot) void {
        if (snapshot.pending) {
            setLabel(self.speech_status, i18n.dtr("pearl", "Speech Dispatcher is busy; controls are temporarily disabled."), true);
        } else if (snapshot.conflict or snapshot.reload_required) {
            setLabel(self.speech_status, i18n.dtr("pearl", "The speech configuration changed elsewhere. Reload to review it before editing."), true);
        } else if (!snapshot.available) {
            setLabel(self.speech_status, if (snapshot.error_message.len > 0) snapshot.error_message else i18n.dtr("pearl", "Speech Dispatcher is unavailable."), true);
        } else {
            setLabel(self.speech_status, i18n.dtr("pearl", "Speech Dispatcher defaults are available."), false);
        }
        setLabelFmt(self.speech_config, "Config: {s}", .{if (snapshot.config_path.len > 0) snapshot.config_path else "not reported"});
        setLabelFmt(self.speech_source, "Source: {s}{s}", .{ speechSourceLabel(snapshot.source), if (snapshot.read_only) " (read-only)" else "" });
        const show_hint = !snapshot.available or (snapshot.install_hint != null and snapshot.install_hint.?.len > 0);
        if (show_hint) {
            const hint = if (snapshot.install_hint) |text| if (text.len > 0) text else i18n.dtr("pearl", "Install speech-dispatcher and spd-say to enable speech settings.") else i18n.dtr("pearl", "Install speech-dispatcher and spd-say to enable speech settings.");
            setLabel(self.speech_install_hint, hint, false);
            self.speech_install_hint.as(gtk.Widget).setVisible(1);
        } else self.speech_install_hint.as(gtk.Widget).setVisible(0);

        const pending_test = snapshot.@"test".status == .pending;
        if (snapshot.pending or pending_test) {
            setLabel(self.speech_pending, if (pending_test) i18n.dtr("pearl", "Speech test in progress…") else i18n.dtr("pearl", "Speech action in progress…"), true);
            self.speech_pending.as(gtk.Widget).setVisible(1);
        } else self.speech_pending.as(gtk.Widget).setVisible(0);
        if (snapshot.error_code != null or snapshot.error_message.len > 0) {
            if (snapshot.error_code) |code| {
                setLabelFmt(self.speech_error, "{s}: {s}", .{ code, if (snapshot.error_message.len > 0) snapshot.error_message else "Speech Dispatcher reported an error." });
            } else setLabel(self.speech_error, snapshot.error_message, true);
            self.speech_error.as(gtk.Widget).setVisible(1);
        } else self.speech_error.as(gtk.Widget).setVisible(0);

        const test_result = snapshot.@"test";
        const test_text = switch (test_result.status) {
            .idle => if (test_result.message.len > 0) test_result.message else i18n.dtr("pearl", "No speech test has run."),
            .pending => i18n.dtr("pearl", "Speech test in progress…"),
            .succeeded => i18n.dtr("pearl", "Speech test completed successfully."),
            .failed => if (test_result.message.len > 0) test_result.message else i18n.dtr("pearl", "Speech test failed."),
        };
        setLabel(self.speech_test_status, test_text, test_result.status != .idle);
        if (test_result.error_code != null and test_result.status == .failed) setLabelFmt(self.speech_test_status, "{s}: {s}", .{ test_result.error_code.?, test_text });
    }

    fn updateSpeechSensitivity(self: *View) void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const state = self.speechState(scratch.allocator());
        for (self.speech_controls[0..7]) |binding| binding.widget.setSensitive(@intFromBool(state.edit));
        self.speech_apply.as(gtk.Widget).setSensitive(@intFromBool(state.edit and self.dirtyAny()));
        self.speech_test.as(gtk.Widget).setSensitive(@intFromBool(state.test_allowed));
        self.speech_reload.as(gtk.Widget).setSensitive(@intFromBool(state.reload));
        self.speech_status.as(gtk.Accessible).updateState(.busy, @as(c_int, @intFromBool(state.snapshot != null and state.snapshot.?.pending or self.action_pending != null)), @as(c_int, -1));
        if (self.dirtyAny()) {
            setLabel(self.speech_draft_status, i18n.dtr("pearl", "Unsaved speech defaults — use Apply to save them."), true);
            self.speech_draft_status.as(gtk.Widget).setVisible(1);
        } else if (state.snapshot != null and state.snapshot.?.error_code != null and self.last_good_speech_raw != null) {
            setLabel(self.speech_draft_status, i18n.dtr("pearl", "Showing the last good speech defaults; review the error before retrying."), false);
            self.speech_draft_status.as(gtk.Widget).setVisible(1);
        } else self.speech_draft_status.as(gtk.Widget).setVisible(0);
        if (self.action_pending != null and (state.snapshot == null or !state.snapshot.?.pending)) {
            setLabel(self.speech_pending, i18n.dtr("pearl", "Speech action in progress…"), true);
            self.speech_pending.as(gtk.Widget).setVisible(1);
        }
    }

    const SpeechState = struct {
        snapshot: ?ui.SpeechSnapshot,
        edit: bool,
        test_allowed: bool,
        reload: bool,
    };

    fn speechState(self: *View, alloc: std.mem.Allocator) SpeechState {
        const ready = self.editor.target.page == .accessibility and self.editor.online and self.editor.ready and !self.editor.suspended and !self.editor.state.locked and self.editor.live_command == null and self.editor.client.capabilities.speech;
        var current: ?ui.SpeechSnapshot = null;
        if (self.speech_live_valid) {
            if (self.current_speech_raw) |raw| {
                current = decodeSpeech(raw, alloc) catch null;
            }
        }
        const snapshot = current orelse return .{ .snapshot = null, .edit = false, .test_allowed = false, .reload = false };
        const idle = self.action_pending == null and !snapshot.pending and snapshot.@"test".status != .pending;
        // A system fallback is read-only as a source, but the service safely
        // materializes a user config when the user applies an edit.
        const edit = ready and idle and snapshot.available and validSpeechIdentity(snapshot) and !snapshot.conflict and !snapshot.reload_required;
        const test_allowed = ready and idle and snapshot.available and !snapshot.conflict and !snapshot.reload_required;
        const reload = ready and idle;
        return .{ .snapshot = current, .edit = edit, .test_allowed = test_allowed, .reload = reload };
    }

    fn dirtyAny(self: *View) bool {
        for (self.dirty) |flag| if (flag) return true;
        return false;
    }

    fn clearDirty(self: *View) void {
        for (&self.dirty) |*flag| flag.* = false;
    }

    fn markSpeechEdit(self: *View, index: usize) void {
        if (self.filling or self.destroying or index >= self.dirty.len) return;
        self.dirty[index] = true;
        self.updateSpeechSensitivity();
    }

    fn speechDropdownChanged(_: *object.Object, _: *object.ParamSpec, binding: *EditBinding) callconv(.c) void {
        binding.view.markSpeechEdit(binding.index);
    }

    fn speechNumberChanged(_: *gtk.SpinButton, binding: *EditBinding) callconv(.c) void {
        binding.view.markSpeechEdit(binding.index);
    }

    fn orcaPreferencesClicked(_: *gtk.Button, self: *View) callconv(.c) void {
        self.openOrcaPreferences();
    }

    fn failOrcaPreferences(self: *View, err: anyerror) void {
        self.editor.orca_preferences_state = .failed;
        self.editor.orca_preferences_error.set(@errorName(err));
        self.editor.needs_snapshot = true;
        self.update();
    }

    pub fn openOrcaPreferences(self: *View) void {
        if (!self.screen_reader_orca_available or self.editor.orca_preferences_state == .pending) {
            self.update();
            return;
        }
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const action = ui.AccessibilityAction{ .view = "", .operation = "", .action = .orca_preferences };
        const bytes = std.json.Stringify.valueAlloc(alloc, action, .{}) catch |err| {
            self.failOrcaPreferences(err);
            return;
        };
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch |err| {
            self.failOrcaPreferences(err);
            return;
        };
        self.editor.liveAction(.@"accessibility.action", params) catch |err| {
            self.failOrcaPreferences(err);
            return;
        };
        self.update();
    }

    fn speechButtonClicked(_: *gtk.Button, binding: *ButtonBinding) callconv(.c) void {
        switch (binding.action) {
            .set => binding.view.applySpeech(),
            .test_speech => binding.view.testSpeech(),
            .reload => binding.view.reloadSpeech(),
        }
    }

    pub fn applySpeech(self: *View) void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        if (!self.speechState(alloc).edit) {
            self.updateSpeechSensitivity();
            return;
        }
        var updates: [7]ui.SpeechUpdate = undefined;
        var count: usize = 0;
        for (self.dirty, 0..) |flag, index| if (flag) {
            const speech_update = self.readSpeechUpdate(alloc, index) catch |err| {
                setLabelFmt(self.speech_error, "Invalid speech value: {s}", .{@errorName(err)});
                self.speech_error.as(gtk.Widget).setVisible(1);
                return;
            };
            _ = speech_update.toPolicy() catch |err| {
                setLabelFmt(self.speech_error, "Invalid speech value: {s}", .{@errorName(err)});
                self.speech_error.as(gtk.Widget).setVisible(1);
                return;
            };
            updates[count] = speech_update;
            count += 1;
        };
        if (count == 0) {
            setLabel(self.speech_draft_status, i18n.dtr("pearl", "No speech changes to apply."), false);
            self.speech_draft_status.as(gtk.Widget).setVisible(1);
            return;
        }
        const raw = self.last_good_speech_raw orelse self.current_speech_raw orelse return;
        const base = decodeSpeech(raw, alloc) catch return;
        self.sendSpeechAction(.{
            .view = "",
            .operation = "",
            .revision = base.revision,
            .digest = base.digest,
            .action = .set,
            .updates = updates[0..count],
        }, .set);
    }

    pub fn testSpeech(self: *View) void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        if (!self.speechState(alloc).test_allowed) {
            self.updateSpeechSensitivity();
            return;
        }
        const raw = self.current_speech_raw orelse return;
        const base = decodeSpeech(raw, alloc) catch return;
        self.sendSpeechAction(.{
            .view = "",
            .operation = "",
            .revision = base.revision,
            .digest = base.digest,
            .action = .@"test",
            .updates = &.{},
        }, .test_speech);
    }

    pub fn reloadSpeech(self: *View) void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        if (!self.speechState(alloc).reload) {
            self.updateSpeechSensitivity();
            return;
        }
        self.speech_options_requested = false;
        const raw = self.current_speech_raw orelse self.last_good_speech_raw orelse return;
        const base = decodeSpeech(raw, alloc) catch return;
        self.sendSpeechAction(.{
            .view = "",
            .operation = "",
            .revision = base.revision,
            .digest = base.digest,
            .action = .reload,
            .updates = &.{},
        }, .reload);
    }

    fn sendSpeechAction(self: *View, action: ui.SpeechAction, pending: PendingAction) void {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        const bytes = std.json.Stringify.valueAlloc(alloc, action, .{}) catch return;
        const params = std.json.parseFromSliceLeaky(std.json.Value, alloc, bytes, .{}) catch return;
        self.action_live_revision = self.editor.live_revision;
        self.action_revision_len = @min(action.revision.len, self.action_revision.len);
        @memcpy(self.action_revision[0..self.action_revision_len], action.revision[0..self.action_revision_len]);
        self.action_digest = @splat(0);
        if (action.digest.len == 64) self.action_digest = action.digest[0..64].*;
        self.action_test_status_before = .idle;
        self.action_test_saw_pending = false;
        self.action_reload_needed_before = false;
        self.action_error_before = .{};
        if (self.current_speech_raw) |raw| {
            if (decodeSpeech(raw, alloc) catch null) |current| {
                self.action_test_status_before = current.@"test".status;
                self.action_reload_needed_before = current.conflict or current.reload_required;
                if (current.error_code) |code| self.action_error_before.set(code);
            }
        }
        self.action_pending = pending;
        self.editor.liveAction(.@"speech.action", params) catch |err| {
            self.action_pending = null;
            setLabelFmt(self.speech_error, "{s}: {s}", .{ @errorName(err), i18n.dtr("pearl", "The speech action could not be sent.") });
            self.speech_error.as(gtk.Widget).setVisible(1);
            self.updateSpeechSensitivity();
            return;
        };
        self.updateSpeechSensitivity();
    }

    fn readSpeechUpdate(self: *View, alloc: std.mem.Allocator, index: usize) !ui.SpeechUpdate {
        if (index >= 7) return error.InvalidDirective;
        const directive: policy.Directive = @fromBackingInt(@intCast(index));
        if (directive.isNumeric()) {
            const spin = self.speechNumberAt(index);
            const number = std.math.cast(i16, spin.getValueAsInt()) orelse return error.NumericOutOfRange;
            return .{ .directive = directive, .value = .{ .number = number } };
        }
        const dropdown = self.speechDropdownAt(index);
        const text = speechDropdownValue(dropdown);
        if (text.len == 0 or std.mem.eql(u8, text, speechUnsetLabel())) return error.InvalidStringValue;
        return .{ .directive = directive, .value = .{ .string = try alloc.dupe(u8, text) } };
    }

    fn speechDropdownAt(self: *View, index: usize) *gtk.DropDown {
        return switch (index) {
            0 => self.speech_module,
            1 => self.speech_voice_type,
            2 => self.speech_language,
            else => unreachable,
        };
    }

    fn speechNumberAt(self: *View, index: usize) *gtk.SpinButton {
        return switch (index) {
            3 => self.speech_rate,
            4 => self.speech_pitch,
            5 => self.speech_pitch_range,
            6 => self.speech_volume,
            else => unreachable,
        };
    }

    fn speechControlsMatch(self: *View, snapshot: ui.SpeechSnapshot) bool {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        for (self.dirty, 0..) |flag, index| if (flag) {
            const actual = self.readSpeechUpdate(alloc, index) catch return false;
            const expected = snapshot.values[index] orelse return false;
            if (!speechValueEql(actual.value, expected)) return false;
        };
        return true;
    }

    fn fillSpeechControls(self: *View, snapshot: ui.SpeechSnapshot) void {
        self.filling = true;
        defer self.filling = false;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const alloc = scratch.allocator();
        for (0..3) |index| {
            const current = if (snapshot.values[index]) |value| value.string else null;
            const options: []const []const u8 = switch (index) {
                0 => if (snapshot.modules.len > 0) snapshot.modules else &policy.fallback_modules,
                1 => &policy.voice_types,
                2 => if (snapshot.languages.len > 0) snapshot.languages else &policy.fallback_languages,
                else => unreachable,
            };
            setSpeechDropdownOptions(self.speechDropdownAt(index), alloc, options, current);
        }
        for (3..7) |index| {
            const spin = self.speechNumberAt(index);
            const number = if (snapshot.values[index]) |value| value.number orelse 0 else 0;
            if (spin.getValueAsInt() != number) spin.setValue(@floatFromInt(number));
        }
    }
};

fn replaceRaw(slot: *?[]u8, bytes: []u8) void {
    if (slot.*) |old| a.free(old);
    slot.* = bytes;
}

fn decodeSpeech(raw: []const u8, alloc: std.mem.Allocator) !ui.SpeechSnapshot {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
    return e.read(ui.SpeechSnapshot, alloc, value);
}

fn validSpeechIdentity(snapshot: ui.SpeechSnapshot) bool {
    return snapshot.revision.len > 0 and snapshot.digest.len == 64;
}

fn speechUnsetLabel() [:0]const u8 {
    return i18n.dtr("pearl", "Not set");
}

pub fn speechDropdownValue(dropdown: *gtk.DropDown) []const u8 {
    const model = dropdown.getModel() orelse return "";
    const index = dropdown.getSelected();
    if (index >= model.getNItems()) return "";
    const strings = object.ext.cast(gtk.StringList, model) orelse return "";
    const value = strings.getString(index) orelse return "";
    return std.mem.span(value);
}

fn setSpeechDropdownOptions(dropdown: *gtk.DropDown, alloc: std.mem.Allocator, options: []const []const u8, current: ?[]const u8) void {
    const max_options = policy.max_option_count + 2;
    var values: [policy.max_option_count + 3:null]?[*:0]const u8 = @splat(null);
    var count: usize = 0;
    const unset = speechUnsetLabel();
    const current_text: ?[]const u8 = if (current) |text| if (text.len > 0) text else null else null;
    if (current_text == null) {
        values[count] = unset.ptr;
        count += 1;
    }
    for (options) |option| {
        if (count >= max_options) break;
        if (option.len == 0 or std.mem.eql(u8, option, unset)) continue;
        var seen = false;
        for (values[0..count]) |existing| if (existing) |ptr| if (std.mem.eql(u8, std.mem.span(ptr), option)) {
            seen = true;
            break;
        };
        if (seen) continue;
        const terminated = alloc.dupeSentinel(u8, option, 0) catch continue;
        values[count] = terminated.ptr;
        count += 1;
    }
    if (current_text) |text| {
        var seen = false;
        for (values[0..count]) |existing| if (existing) |ptr| if (std.mem.eql(u8, std.mem.span(ptr), text)) {
            seen = true;
            break;
        };
        if (!seen and count < max_options) {
            if (alloc.dupeSentinel(u8, text, 0)) |terminated| {
                values[count] = terminated.ptr;
                count += 1;
            } else |_| {}
        }
    }
    var selected: c_uint = 0;
    if (current_text) |text| for (values[0..count], 0..) |existing, i| if (existing) |ptr| if (std.mem.eql(u8, std.mem.span(ptr), text)) {
        selected = @intCast(i);
        break;
    };
    const model = object.ext.cast(gtk.StringList, dropdown.getModel() orelse return) orelse return;
    const old_count = model.as(gio.ListModel).getNItems();
    var same = old_count == count;
    if (same) for (values[0..count], 0..) |existing, i| {
        const old = model.getString(@intCast(i)) orelse {
            same = false;
            break;
        };
        const ptr = existing orelse {
            same = false;
            break;
        };
        if (!std.mem.eql(u8, std.mem.span(ptr), std.mem.span(old))) {
            same = false;
            break;
        }
    };
    if (!same) model.splice(0, old_count, @ptrCast(&values));
    dropdown.setSelected(selected);
}

fn speechValueEql(left: ui.SpeechValue, right: ui.SpeechValue) bool {
    if (left.string != null or right.string != null) {
        if (left.string == null or right.string == null) return false;
        return std.mem.eql(u8, left.string.?, right.string.?);
    }
    if (left.number != null or right.number != null) {
        if (left.number == null or right.number == null) return false;
        return left.number.? == right.number.?;
    }
    return true;
}

fn helperField(editor: *AqueousEditor, id: []const u8) ?bool {
    const snapshot = editor.baseValue();
    if (snapshot != .object or m.get(snapshot, "fields") != .array) return null;
    return m.field(snapshot, id) != null;
}

fn setHeading(label: *gtk.Label, level: c_int) void {
    label.as(object.Object).set("accessible-role", @backingInt(gtk.AccessibleRole.heading), @as(?[*:0]const u8, null));
    label.as(gtk.Accessible).updateProperty(.level, level, @as(c_int, -1));
}

fn setLabel(label: *gtk.Label, text: []const u8, announce: bool) void {
    if (std.mem.eql(u8, std.mem.span(label.getText()), text)) return;
    const terminated = a.dupeSentinel(u8, text, 0) catch return;
    defer a.free(terminated);
    label.setText(terminated);
    if (announce and terminated.len > 0) label.as(gtk.Accessible).announce(terminated, .medium);
}

fn setLabelFmt(label: *gtk.Label, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(a, format, args) catch return;
    defer a.free(text);
    setLabel(label, text, true);
}

fn focusFirst(widget: *gtk.Widget) bool {
    if (widget.getCanFocus() != 0 and widget.isSensitive() != 0) {
        _ = widget.grabFocus();
        return true;
    }
    var child = widget.getFirstChild();
    while (child) |current| {
        if (focusFirst(current)) return true;
        child = current.getNextSibling();
    }
    return false;
}

fn firstFocusable(widget: *gtk.Widget) ?*gtk.Widget {
    if (widget.getCanFocus() != 0 and widget.isSensitive() != 0) return widget;
    var child = widget.getFirstChild();
    while (child) |current| {
        if (firstFocusable(current)) |found| return found;
        child = current.getNextSibling();
    }
    return null;
}

pub fn screenReaderOwnerLabel(state: ui.ScreenReaderOwnerState) []const u8 {
    return switch (state) {
        .running => "Orca running",
        .starting => "Starting Orca",
        .disabled => "Screen reader off / policy disabled",
        .stopped => "Stopped",
        .backoff => "Restarting after a failure",
        .gave_up => "Stopped after repeated failures",
        .unavailable => "Orca unavailable or not installed",
    };
}

fn managerLabel(state: ui.ScreenReaderManagerState) []const u8 {
    return switch (state) {
        .active => "Accessibility manager active",
        .unavailable => "Accessibility manager unavailable",
        .disabled => "Accessibility manager disabled",
        .unknown => "Accessibility manager status not reported",
    };
}

fn monitoringLabel(enabled: ?bool) []const u8 {
    return if (enabled) |value| if (value) "Monitoring enabled" else "Monitoring disabled" else "Monitoring status not reported";
}

fn grabLabel(active: ?bool) []const u8 {
    return if (active) |value| if (value) "Pointer grab active" else "Pointer grab inactive" else "Pointer grab status not reported";
}

fn policyLabel(policy_: ?ui.ScreenReaderPolicy) []const u8 {
    return if (policy_) |value| switch (value) {
        .auto => "Policy: Automatic (follow session accessibility preference)",
        .enabled => "Policy: On",
        .disabled => "Policy: Off",
    } else "Policy: not reported";
}

fn speechSourceLabel(source: ui.SpeechSource) []const u8 {
    return switch (source) {
        .user => "User configuration",
        .system_read_only => "System configuration",
        .missing => "Missing",
    };
}

test "screen reader owner labels cover every safe owner state" {
    const expected = [_][]const u8{
        "Screen reader off / policy disabled",
        "Starting Orca",
        "Orca running",
        "Restarting after a failure",
        "Stopped after repeated failures",
        "Orca unavailable or not installed",
        "Stopped",
    };
    for (std.enums.values(ui.ScreenReaderOwnerState), expected) |state, label| try std.testing.expectEqualStrings(label, screenReaderOwnerLabel(state));
}

test "speech values compare string contents and numeric types without GTK" {
    try std.testing.expect(speechValueEql(.{ .string = "espeak" }, .{ .string = "espeak" }));
    try std.testing.expect(!speechValueEql(.{ .string = "espeak" }, .{ .string = "flite" }));
    try std.testing.expect(!speechValueEql(.{ .string = "1" }, .{ .number = 1 }));
    try std.testing.expect(speechValueEql(.{ .number = -100 }, .{ .number = -100 }));
    try std.testing.expect(!speechValueEql(.{}, .{ .number = 0 }));
}

test "speech snapshot JSON preserves identity and all seven typed values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var snapshot: ui.SpeechSnapshot = .{
        .available = true,
        .source = .user,
        .revision = "123",
        .digest = "0000000000000000000000000000000000000000000000000000000000000000",
    };
    snapshot.values[0] = .{ .string = "espeak" };
    snapshot.values[1] = .{ .string = "mbrola" };
    snapshot.values[2] = .{ .string = "en" };
    snapshot.values[3] = .{ .number = 50 };
    snapshot.values[4] = .{ .number = -20 };
    snapshot.values[5] = .{ .number = 80 };
    snapshot.values[6] = .{ .number = 100 };
    const raw = try std.json.Stringify.valueAlloc(alloc, snapshot, .{});
    const decoded = try decodeSpeech(raw, alloc);
    try std.testing.expectEqualStrings("123", decoded.revision);
    try std.testing.expectEqualStrings(snapshot.digest, decoded.digest);
    try std.testing.expectEqualStrings("espeak", decoded.values[0].?.string.?);
    try std.testing.expectEqualStrings("mbrola", decoded.values[1].?.string.?);
    try std.testing.expectEqualStrings("en", decoded.values[2].?.string.?);
    try std.testing.expectEqual(@as(i16, 50), decoded.values[3].?.number.?);
    try std.testing.expectEqual(@as(i16, -20), decoded.values[4].?.number.?);
    try std.testing.expectEqual(@as(i16, 80), decoded.values[5].?.number.?);
    try std.testing.expectEqual(@as(i16, 100), decoded.values[6].?.number.?);
}

test "speech action JSON retains revision digest and typed updates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const updates = [_]ui.SpeechUpdate{
        .{ .directive = .DefaultModule, .value = .{ .string = "espeak" } },
        .{ .directive = .DefaultRate, .value = .{ .number = 50 } },
    };
    const action = ui.SpeechAction{
        .view = "",
        .operation = "",
        .revision = "123",
        .digest = "0000000000000000000000000000000000000000000000000000000000000000",
        .action = .set,
        .updates = &updates,
    };
    const raw = try std.json.Stringify.valueAlloc(alloc, action, .{});
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, raw, .{});
    const decoded = try e.read(ui.SpeechAction, alloc, value);
    try std.testing.expectEqualStrings("123", decoded.revision);
    try std.testing.expectEqualStrings(action.digest, decoded.digest);
    try std.testing.expectEqual(@as(usize, 2), decoded.updates.len);
    try std.testing.expectEqual(policy.Directive.DefaultModule, decoded.updates[0].directive);
    try std.testing.expectEqualStrings("espeak", decoded.updates[0].value.string.?);
    try std.testing.expectEqual(policy.Directive.DefaultRate, decoded.updates[1].directive);
    try std.testing.expectEqual(@as(i16, 50), decoded.updates[1].value.number.?);
}
