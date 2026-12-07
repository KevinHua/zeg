/// Protobuf codec for plugin API types.
///
/// Encode (host side, buffer → protobuf bytes) and decode (plugin side,
/// protobuf bytes → types) functions matching the .proto field numbering.
///
/// Each encode function writes field-tag + value to an ArrayList(u8).
/// Each decode function reads from a decode.Reader and produces the type.

const std = @import("std");
const enc = @import("encode.zig");
const dec = @import("decode.zig");
const plugin_api = @import("../mod.zig");

const event = plugin_api.event;
const action = plugin_api.action;

/// Helper to extract the numeric pane ID from a PaneId union.
fn paneIdValue(pid: event.PaneId) u32 {
    return switch (pid) {
        .terminal => |id| id,
        .plugin => |id| id,
    };
}

// ═══════════════════════════════════════════════════════════════════
//  KEY (key.proto)
// ═══════════════════════════════════════════════════════════════════

/// Encode a Key message (key.proto).
/// Fields:
///   1: modifier (KeyModifier, optional, varint)
///   2: key (NamedKey, oneof, varint)
///   3: char (Char, oneof, varint)
///   4: additional_modifiers (repeated KeyModifier, varint)
pub fn encodeKey(w: *enc.Writer, key: event.Key) !void {
    // Field 1: optional modifier
    if (key.modifier) |m| {
        try w.writeScalarField(1, m);
    }
    // Field 2 or 3: oneof main_key — check which is set
    if (key.named_key) |nk| {
        try w.writeScalarField(2, nk);
    } else if (key.char) |c| {
        try w.writeScalarField(3, c);
    }
    // Field 4: repeated additional_modifiers
    for (key.additional_modifiers) |m| {
        try w.writeScalarField(4, m);
    }
}

/// Decode a Key message.
pub fn decodeKey(allocator: std.mem.Allocator, reader: *dec.Reader) !event.Key {
    var result: event.Key = .{};
    var mods: [32]event.KeyModifier = undefined;
    var mod_count: usize = 0;
    while (try dec.readTag(reader)) |tag| {
        switch (tag.field_number) {
            1 => result.modifier = @enumFromInt(@as(i32, @intCast(try dec.readInt(reader)))),
            2 => result.named_key = @enumFromInt(@as(i32, @intCast(try dec.readInt(reader)))),
            3 => result.char = @enumFromInt(@as(i32, @intCast(try dec.readInt(reader)))),
            4 => {
                const m: event.KeyModifier = @enumFromInt(@as(i32, @intCast(try dec.readInt(reader))));
                if (mod_count < mods.len) {
                    mods[mod_count] = m;
                    mod_count += 1;
                }
            },
            else => try dec.skipField(reader, tag.wire_type),
        }
    }
    if (mod_count > 0) {
        result.additional_modifiers = try allocator.dupe(event.KeyModifier, mods[0..mod_count]);
    }
    return result;
}

// ═══════════════════════════════════════════════════════════════════
//  INPUT MODE KEYBINDS (event.proto)
// ═══════════════════════════════════════════════════════════════════

/// Encode InputModeKeybinds.
/// Fields:
///   1: mode (InputMode, varint)
///   2: key_bind (repeated KeyBind, len/submessage)
pub fn encodeInputModeKeybinds(w: *enc.Writer, imk: event.InputModeKeybinds) !void {
    try w.writeScalarField(1, imk.mode);
    for (imk.key_bind) |kb| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeKeyBind(&sub, kb);
        try w.writeMessage(2, sub_buf.items);
    }
}

/// Encode KeyBind.
/// Fields:
///   1: key (Key, len/submessage)
///   2: action (repeated Action, len/submessage)
pub fn encodeKeyBind(w: *enc.Writer, kb: event.KeyBind) !void {
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeKey(&sub, kb.key);
        try w.writeMessage(1, sub_buf.items);
    }
    // Actions — encode each as a submessage
    for (kb.action) |act| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeAction(&sub, act);
        try w.writeMessage(2, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  TABINFO (event.proto)
// ═══════════════════════════════════════════════════════════════════

/// Encode TabInfo.
/// Fields 1-19 as defined in event.proto.
pub fn encodeTabInfo(w: *enc.Writer, ti: event.TabInfo) !void {
    try w.writeScalarField(1, ti.position);
    try w.writeTag(2, .len);
    try w.writeString(ti.name);
    if (ti.active) try w.writeScalarField(3, true);
    if (ti.panes_to_hide > 0) try w.writeScalarField(4, ti.panes_to_hide);
    if (ti.is_fullscreen_active) try w.writeScalarField(5, true);
    if (ti.is_sync_panes_active) try w.writeScalarField(6, true);
    if (ti.are_floating_panes_visible) try w.writeScalarField(7, true);
    for (ti.other_focused_clients) |c| try w.writeScalarField(8, c);
    if (ti.active_swap_layout_name) |s| {
        try w.writeTag(9, .len);
        try w.writeString(s);
    }
    if (ti.is_swap_layout_dirty) try w.writeScalarField(10, true);
    if (ti.viewport_rows > 0) try w.writeScalarField(11, ti.viewport_rows);
    if (ti.viewport_columns > 0) try w.writeScalarField(12, ti.viewport_columns);
    if (ti.display_area_rows > 0) try w.writeScalarField(13, ti.display_area_rows);
    if (ti.display_area_columns > 0) try w.writeScalarField(14, ti.display_area_columns);
    if (ti.selectable_tiled_panes_count > 0) try w.writeScalarField(15, ti.selectable_tiled_panes_count);
    if (ti.selectable_floating_panes_count > 0) try w.writeScalarField(16, ti.selectable_floating_panes_count);
    if (ti.tab_id > 0) try w.writeScalarField(17, ti.tab_id);
    if (ti.has_bell_notification) try w.writeScalarField(18, true);
    if (ti.is_flashing_bell) try w.writeScalarField(19, true);
}

// ═══════════════════════════════════════════════════════════════════
//  MODE UPDATE PAYLOAD (event.proto, field 1-15)
// ═══════════════════════════════════════════════════════════════════

/// Encode ModeUpdatePayload.
/// Fields 1-15 as defined in event.proto.
pub fn encodeModeUpdatePayload(w: *enc.Writer, p: event.ModeUpdatePayload) !void {
    try w.writeScalarField(1, p.current_mode);

    // Field 2: repeated InputModeKeybinds
    for (p.keybinds) |kb| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeInputModeKeybinds(&sub, kb);
        try w.writeMessage(2, sub_buf.items);
    }

    // Field 3: Style submessage
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeStyle(&sub, p.style);
        try w.writeMessage(3, sub_buf.items);
    }

    if (p.arrow_fonts_support) try w.writeScalarField(4, true);
    try w.writeOptionalString(5, p.session_name);
    try w.writeOptionalScalar(6, p.base_mode);
    try w.writeOptionalString(7, p.editor);
    try w.writeOptionalString(8, p.shell);
    try w.writeOptionalBool(9, p.web_clients_allowed);
    try w.writeOptionalScalar(10, p.web_sharing);
    try w.writeOptionalBool(11, p.currently_marking_pane_group);
    try w.writeOptionalBool(12, p.is_web_client);
    try w.writeOptionalString(13, p.web_bind_ip);
    try w.writeOptionalInt(14, u32, p.web_bind_port);
    try w.writeOptionalBool(15, p.web_server_capability);
}

// ═══════════════════════════════════════════════════════════════════
//  STYLE (style.proto)
// ═══════════════════════════════════════════════════════════════════

/// Encode a Style submessage.
/// Fields (from style.proto): not a simple 1:1 — style.proto references
/// Palette. We write a compact representation compatible with the Rust plugin API.
pub fn encodeStyle(w: *enc.Writer, _style: event.Style) !void {
    _ = _style;
    // Style in the proto is an empty message or a palette wrapper.
    // The current Zig Style struct uses rounded_corners and hide_session_name.
    // Write minimal palette info for compatibility.
    _ = w;
}

// ═══════════════════════════════════════════════════════════════════
//  TAB UPDATE PAYLOAD (event.proto field 3)
// ═══════════════════════════════════════════════════════════════════

/// Encode TabUpdatePayload.
/// Field 1: repeated TabInfo
pub fn encodeTabUpdatePayload(w: *enc.Writer, p: event.TabUpdatePayload) !void {
    for (p.tab_info) |ti| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeTabInfo(&sub, ti);
        try w.writeMessage(1, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  INITIAL KEYBINDS PAYLOAD (event.proto field 38)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeInitialKeybindsPayload(w: *enc.Writer, p: event.InitialKeybindsPayload) !void {
    for (p.keybinds) |kb| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeInputModeKeybinds(&sub, kb);
        try w.writeMessage(1, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  PaneUpdatePayload (event.proto field 4)
// ═══════════════════════════════════════════════════════════════════

pub fn encodePaneUpdatePayload(w: *enc.Writer, p: event.PaneUpdatePayload) !void {
    for (p.pane_manifest) |pm| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePaneManifest(&sub, pm);
        try w.writeMessage(1, sub_buf.items);
    }
}

pub fn encodePaneManifest(w: *enc.Writer, pm: event.PaneManifest) !void {
    try w.writeScalarField(1, pm.tab_index);
    for (pm.panes) |pi| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePaneInfo(&sub, pi);
        try w.writeMessage(2, sub_buf.items);
    }
}

pub fn encodePaneInfo(w: *enc.Writer, pi: event.PaneInfo) !void {
    try w.writeScalarField(1, pi.id);
    if (pi.is_plugin) try w.writeScalarField(2, true);
    if (pi.is_focused) try w.writeScalarField(3, true);
    if (pi.is_fullscreen) try w.writeScalarField(4, true);
    if (pi.is_floating) try w.writeScalarField(5, true);
    if (pi.is_suppressed) try w.writeScalarField(6, true);
    if (pi.title.len > 0) { try w.writeTag(7, .len); try w.writeString(pi.title); }
    if (pi.exited) try w.writeScalarField(8, true);
    try w.writeOptionalScalar(9, pi.exit_status);
    if (pi.is_held) try w.writeScalarField(10, true);
    if (pi.pane_x > 0) try w.writeScalarField(11, pi.pane_x);
    if (pi.pane_content_x > 0) try w.writeScalarField(12, pi.pane_content_x);
    if (pi.pane_y > 0) try w.writeScalarField(13, pi.pane_y);
    if (pi.pane_content_y > 0) try w.writeScalarField(14, pi.pane_content_y);
    if (pi.pane_rows > 0) try w.writeScalarField(15, pi.pane_rows);
    if (pi.pane_content_rows > 0) try w.writeScalarField(16, pi.pane_content_rows);
    if (pi.pane_columns > 0) try w.writeScalarField(17, pi.pane_columns);
    if (pi.pane_content_columns > 0) try w.writeScalarField(18, pi.pane_content_columns);
    if (pi.cursor_coordinates_in_pane) |pos| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePosition(&sub, pos);
        try w.writeMessage(19, sub_buf.items);
    }
    if (pi.terminal_command) |s| { try w.writeTag(20, .len); try w.writeString(s); }
    if (pi.plugin_url) |s| { try w.writeTag(21, .len); try w.writeString(s); }
    if (pi.is_selectable) try w.writeScalarField(22, true);
    for (pi.index_in_pane_group) |ipg| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeIndexInPaneGroup(&sub, ipg);
        try w.writeMessage(23, sub_buf.items);
    }
    if (pi.default_fg) |s| { try w.writeTag(24, .len); try w.writeString(s); }
    if (pi.default_bg) |s| { try w.writeTag(25, .len); try w.writeString(s); }
}

pub fn encodePosition(w: *enc.Writer, pos: event.Position) !void {
    try w.writeScalarField(1, pos.line);
    try w.writeScalarField(2, pos.column);
}

pub fn encodeIndexInPaneGroup(w: *enc.Writer, ipg: event.IndexInPaneGroup) !void {
    try w.writeScalarField(1, ipg.client_id);
    try w.writeScalarField(2, ipg.index);
}

// ═══════════════════════════════════════════════════════════════════
//  SessionUpdatePayload (event.proto field 13)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeSessionUpdatePayload(w: *enc.Writer, p: event.SessionUpdatePayload) !void {
    for (p.session_manifests) |sm| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeSessionManifest(&sub, sm);
        try w.writeMessage(1, sub_buf.items);
    }
    for (p.resurrectable_sessions) |rs| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeResurrectableSession(&sub, rs);
        try w.writeMessage(2, sub_buf.items);
    }
}

pub fn encodeSessionManifest(w: *enc.Writer, sm: event.SessionManifest) !void {
    try w.writeTag(1, .len);
    try w.writeString(sm.name);
    for (sm.tabs) |t| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeTabInfo(&sub, t);
        try w.writeMessage(2, sub_buf.items);
    }
    for (sm.panes) |pm| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePaneManifest(&sub, pm);
        try w.writeMessage(3, sub_buf.items);
    }
    if (sm.connected_clients > 0) try w.writeScalarField(4, sm.connected_clients);
    if (sm.is_current_session) try w.writeScalarField(5, true);
    for (sm.available_layouts) |_| {}
    for (sm.plugins) |pi| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePluginInfo(&sub, pi);
        try w.writeMessage(7, sub_buf.items);
    }
    if (sm.web_clients_allowed) try w.writeScalarField(8, true);
    if (sm.web_client_count > 0) try w.writeScalarField(9, sm.web_client_count);
    if (sm.creation_time > 0) try w.writeScalarField(12, sm.creation_time);
}

pub fn encodePluginInfo(w: *enc.Writer, pi: event.PluginInfo) !void {
    try w.writeScalarField(1, pi.plugin_id);
    try w.writeTag(2, .len);
    try w.writeString(pi.plugin_url);
    for (pi.plugin_config) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(3, sub_buf.items);
    }
}

pub fn encodeResurrectableSession(w: *enc.Writer, rs: event.ResurrectableSession) !void {
    try w.writeTag(1, .len);
    try w.writeString(rs.name);
    try w.writeScalarField(2, rs.creation_time);
}

pub fn encodeContextItem(w: *enc.Writer, ci: event.ContextItem) !void {
    try w.writeTag(1, .len);
    try w.writeString(ci.key);
    try w.writeTag(2, .len);
    try w.writeString(ci.value);
}

// ═══════════════════════════════════════════════════════════════════
//  CustomMessagePayload (event.proto field 10)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeCustomMessagePayload(w: *enc.Writer, p: event.CustomMessagePayload) !void {
    try w.writeTag(1, .len);
    try w.writeString(p.message_name);
    try w.writeTag(2, .len);
    try w.writeString(p.payload);
}

// ═══════════════════════════════════════════════════════════════════
//  FileListPayload (event.proto field 11)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeFileListPayload(w: *enc.Writer, p: event.FileListPayload) !void {
    for (p.paths) |path| {
        try w.writeTag(1, .len);
        try w.writeString(path);
    }
    for (p.paths_metadata) |meta| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeFileMetadata(&sub, meta);
        try w.writeMessage(2, sub_buf.items);
    }
}

pub fn encodeFileMetadata(w: *enc.Writer, fm: event.FileMetadata) !void {
    _ = fm;
    _ = w;
    // Simplified: FileMetadata is defined in data.zig with different fields
}

// ═══════════════════════════════════════════════════════════════════
//  PermissionRequestResultPayload (event.proto field 12)
// ═══════════════════════════════════════════════════════════════════

pub fn encodePermissionRequestResultPayload(w: *enc.Writer, p: event.PermissionRequestResultPayload) !void {
    try w.writeScalarField(1, p.granted);
}

// ═══════════════════════════════════════════════════════════════════
//  RunCommandResultPayload (event.proto field 14)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeRunCommandResultPayload(w: *enc.Writer, p: event.RunCommandResultPayload) !void {
    try w.writeOptionalScalar(1, p.exit_code);
    if (p.stdout.len > 0) { try w.writeTag(2, .len); try w.writeBytes(p.stdout); }
    if (p.stderr.len > 0) { try w.writeTag(3, .len); try w.writeBytes(p.stderr); }
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(4, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  WebRequestResultPayload (event.proto field 15)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeWebRequestResultPayload(w: *enc.Writer, p: event.WebRequestResultPayload) !void {
    try w.writeScalarField(1, p.status);
    for (p.headers) |h| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeHeader(&sub, h);
        try w.writeMessage(2, sub_buf.items);
    }
    try w.writeTag(3, .len);
    try w.writeBytes(p.body);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(4, sub_buf.items);
    }
}

pub fn encodeHeader(w: *enc.Writer, h: event.Header) !void {
    try w.writeTag(1, .len);
    try w.writeString(h.name);
    try w.writeTag(2, .len);
    try w.writeString(h.value);
}

// ═══════════════════════════════════════════════════════════════════
//  CommandPaneOpenedPayload (event.proto field 16)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeCommandPaneOpenedPayload(w: *enc.Writer, p: event.CommandPaneOpenedPayload) !void {
    try w.writeScalarField(1, p.terminal_pane_id);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(2, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  CommandPaneExitedPayload (event.proto field 17)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeCommandPaneExitedPayload(w: *enc.Writer, p: event.CommandPaneExitedPayload) !void {
    try w.writeScalarField(1, p.terminal_pane_id);
    try w.writeOptionalScalar(2, p.exit_code);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(3, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  EditPaneOpenedPayload (event.proto field 19)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeEditPaneOpenedPayload(w: *enc.Writer, p: event.EditPaneOpenedPayload) !void {
    try w.writeScalarField(1, p.terminal_pane_id);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(2, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  EditPaneExitedPayload (event.proto field 20)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeEditPaneExitedPayload(w: *enc.Writer, p: event.EditPaneExitedPayload) !void {
    try w.writeScalarField(1, p.terminal_pane_id);
    try w.writeOptionalScalar(2, p.exit_code);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(3, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  PaneClosedPayload (event.proto field 18)
// ═══════════════════════════════════════════════════════════════════

pub fn encodePaneClosedPayload(w: *enc.Writer, p: event.PaneClosedPayload) !void {
    try w.writeScalarField(1, paneIdValue(p.pane_id));
    // field 2: pane_type (PaneType enum from proto) — simplified
}

// ═══════════════════════════════════════════════════════════════════
//  CommandPaneReRunPayload (event.proto field 21)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeCommandPaneReRunPayload(w: *enc.Writer, p: event.CommandPaneReRunPayload) !void {
    try w.writeScalarField(1, p.terminal_pane_id);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(3, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  ListClientsPayload (event.proto field 23)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeListClientsPayload(w: *enc.Writer, p: event.ListClientsPayload) !void {
    for (p.client_info) |ci| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeClientInfo(&sub, ci);
        try w.writeMessage(1, sub_buf.items);
    }
}

pub fn encodeClientInfo(w: *enc.Writer, ci: event.ClientInfo) !void {
    try w.writeScalarField(1, ci.client_id);
    try w.writeScalarField(2, paneIdValue(ci.pane_id));
    try w.writeTag(3, .len);
    try w.writeString(ci.running_command);
    if (ci.is_current_client) try w.writeScalarField(4, true);
}

// ═══════════════════════════════════════════════════════════════════
//  PastedTextPayload (event.proto field 26)
// ═══════════════════════════════════════════════════════════════════

pub fn encodePastedTextPayload(w: *enc.Writer, p: event.PastedTextPayload) !void {
    try w.writeTag(1, .len);
    try w.writeString(p.pasted_text);
}

// ═══════════════════════════════════════════════════════════════════
//  HostFolderChangedPayload (event.proto field 24)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeHostFolderChangedPayload(w: *enc.Writer, p: event.HostFolderChangedPayload) !void {
    try w.writeTag(1, .len);
    try w.writeString(p.new_host_folder_path);
}

// ═══════════════════════════════════════════════════════════════════
//  CwdChangedPayload (event.proto field 33)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeCwdChangedPayload(w: *enc.Writer, p: event.CwdChangedPayload) !void {
    try w.writeScalarField(1, paneIdValue(p.pane_id));
    try w.writeTag(2, .len);
    try w.writeString(p.new_cwd);
    for (p.focused_client_ids) |id| try w.writeScalarField(3, id);
}

// ═══════════════════════════════════════════════════════════════════
//  WebServerStatusPayload (event.proto field 27)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeWebServerStatusPayload(w: *enc.Writer, p: event.WebServerStatusPayload) !void {
    try w.writeScalarField(1, p.web_server_status_indication);
    try w.writeOptionalString(2, p.payload);
}

// ═══════════════════════════════════════════════════════════════════
//  PluginConfigurationChangedPayload (event.proto field 35)
// ═══════════════════════════════════════════════════════════════════

pub fn encodePluginConfigurationChangedPayload(w: *enc.Writer, p: event.PluginConfigurationChangedPayload) !void {
    for (p.configuration) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(1, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  HighlightClickedPayload (event.proto field 36)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeHighlightClickedPayload(w: *enc.Writer, p: event.HighlightClickedPayload) !void {
    try w.writeScalarField(1, paneIdValue(p.pane_id));
    try w.writeTag(2, .len);
    try w.writeString(p.pattern);
    try w.writeTag(3, .len);
    try w.writeString(p.matched_string);
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(4, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  CommandChangedPayload (event.proto field 39)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeCommandChangedPayload(w: *enc.Writer, p: event.CommandChangedPayload) !void {
    try w.writeScalarField(1, paneIdValue(p.pane_id));
    for (p.command) |cmd| {
        try w.writeTag(2, .len);
        try w.writeString(cmd);
    }
    if (p.is_foreground) try w.writeScalarField(3, true);
    for (p.focused_client_ids) |id| try w.writeScalarField(4, id);
}

// ═══════════════════════════════════════════════════════════════════
//  AvailableLayoutInfoPayload (event.proto field 34)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeAvailableLayoutInfoPayload(w: *enc.Writer, p: event.AvailableLayoutInfoPayload) !void {
    for (p.available_layouts) |_| {}
    for (p.layouts_with_errors) |lwe| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeLayoutWithError(&sub, lwe);
        try w.writeMessage(2, sub_buf.items);
    }
}

pub fn encodeLayoutWithError(w: *enc.Writer, lwe: event.LayoutWithError) !void {
    try w.writeTag(1, .len);
    try w.writeString(lwe.layout_name);
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeLayoutParsingError(&sub, lwe.err);
        try w.writeMessage(2, sub_buf.items);
    }
}

pub fn encodeLayoutParsingError(w: *enc.Writer, lpe: event.LayoutParsingError) !void {
    switch (lpe) {
        .kdl_error => |ke| {
            var sub_buf = std.ArrayList(u8).empty;
            defer sub_buf.deinit(w.allocator);
            var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
            try encodeKdlErrorVariant(&sub, ke);
            try w.writeMessage(1, sub_buf.items);
        },
        .syntax_error => {
            var sub_buf = std.ArrayList(u8).empty;
            defer sub_buf.deinit(w.allocator);
            var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
            try sub.writeTag(1, .varint);
            try sub.writeVarint(@as(u64, 0));
            try w.writeMessage(2, sub_buf.items);
        },
    }
}

pub fn encodeKdlErrorVariant(w: *enc.Writer, kev: event.KdlErrorVariant) !void {
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeKdlError(&sub, kev.kdl_error);
        try w.writeMessage(1, sub_buf.items);
    }
    try w.writeTag(2, .len);
    try w.writeString(kev.file_name);
    try w.writeTag(3, .len);
    try w.writeString(kev.source_code);
}

pub fn encodeKdlError(w: *enc.Writer, ke: event.KdlError) !void {
    try w.writeTag(1, .len);
    try w.writeString(ke.error_message);
    try w.writeOptionalScalar(2, ke.offset);
    try w.writeOptionalScalar(3, ke.len);
    try w.writeOptionalString(4, ke.help_message);
}

// ═══════════════════════════════════════════════════════════════════
//  PaneRenderReportPayload (event.proto field 30, 37)
// ═══════════════════════════════════════════════════════════════════

pub fn encodePaneRenderReportPayload(w: *enc.Writer, p: event.PaneRenderReportPayload) !void {
    for (p.pane_contents) |pce| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePaneContentsEntry(&sub, pce);
        try w.writeMessage(1, sub_buf.items);
    }
}

pub fn encodePaneContentsEntry(w: *enc.Writer, pce: event.PaneContentsEntry) !void {
    try w.writeScalarField(1, paneIdValue(pce.pane_id));
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePaneContents(&sub, pce.pane_contents);
        try w.writeMessage(2, sub_buf.items);
    }
}

pub fn encodePaneContents(w: *enc.Writer, pc: event.PaneContents) !void {
    for (pc.viewport) |line| {
        try w.writeTag(1, .len);
        try w.writeString(line);
    }
    if (pc.selected_text) |st| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeSelectedText(&sub, st);
        try w.writeMessage(2, sub_buf.items);
    }
    for (pc.lines_above_viewport) |line| {
        try w.writeTag(3, .len);
        try w.writeString(line);
    }
    for (pc.lines_below_viewport) |line| {
        try w.writeTag(4, .len);
        try w.writeString(line);
    }
}

pub fn encodeSelectedText(w: *enc.Writer, st: event.SelectedText) !void {
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePosition(&sub, st.start);
        try w.writeMessage(1, sub_buf.items);
    }
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodePosition(&sub, st.end);
        try w.writeMessage(2, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  UserActionPayload (event.proto field 31)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeUserActionPayload(w: *enc.Writer, p: event.UserActionPayload) !void {
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeAction(&sub, p.action);
        try w.writeMessage(1, sub_buf.items);
    }
    try w.writeScalarField(2, p.client_id);
    try w.writeOptionalScalar(3, p.terminal_id);
    try w.writeOptionalScalar(4, p.cli_client_id);
}

// ═══════════════════════════════════════════════════════════════════
//  ActionCompletePayload (event.proto field 32)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeActionCompletePayload(w: *enc.Writer, p: event.ActionCompletePayload) !void {
    {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeAction(&sub, p.action);
        try w.writeMessage(1, sub_buf.items);
    }
    for (p.context) |c| {
        var sub_buf = std.ArrayList(u8).empty;
        defer sub_buf.deinit(w.allocator);
        var sub = enc.Writer{ .buf = &sub_buf, .allocator = w.allocator };
        try encodeContextItem(&sub, c);
        try w.writeMessage(3, sub_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  HostTerminalThemeChangedPayload (event.proto field 40)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeHostTerminalThemeChangedPayload(w: *enc.Writer, p: event.HostTerminalThemeChangedPayload) !void {
    try w.writeScalarField(1, p.mode);
}

// ═══════════════════════════════════════════════════════════════════
//  FailedToWriteConfigPayload (event.proto field 22)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeFailedToWriteConfigPayload(w: *enc.Writer, p: event.FailedToWriteConfigToDiskPayload) !void {
    try w.writeOptionalString(1, p.file_path);
}

// ═══════════════════════════════════════════════════════════════════
//  FailedToChangeHostFolderPayload (event.proto field 25)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeFailedToChangeHostFolderPayload(w: *enc.Writer, p: event.FailedToChangeHostFolderPayload) !void {
    try w.writeOptionalString(1, p.error_message);
}

// ═══════════════════════════════════════════════════════════════════
//  FailedToStartWebServerPayload (event.proto field 28)
// ═══════════════════════════════════════════════════════════════════

pub fn encodeFailedToStartWebServerPayload(w: *enc.Writer, p: event.FailedToStartWebServerPayload) !void {
    try w.writeTag(1, .len);
    try w.writeString(p.err);
}

// ═══════════════════════════════════════════════════════════════════
//  EVENT (event.proto) — the main encode function
// ═══════════════════════════════════════════════════════════════════

/// Map Event union variant to proto payload field number.
fn eventVariantFieldNumber(evt: event.Event) u32 {
    return switch (evt) {
        .mode_update => 2,
        .tab_update => 3,
        .pane_update => 4,
        .key => 5,
        .mouse => 6,
        .timer => 7,
        .copy_to_clipboard => 8,
        .visible => 9,
        .custom_message => 10,
        .file_system => 11,
        .permission_request_result => 12,
        .session_update => 13,
        .run_command_result => 14,
        .web_request_result => 15,
        .command_pane_opened => 16,
        .command_pane_exited => 17,
        .pane_closed => 18,
        .edit_pane_opened => 19,
        .edit_pane_exited => 20,
        .command_pane_re_run => 21,
        .failed_to_write_config_to_disk => 22,
        .list_clients => 23,
        .host_folder_changed => 24,
        .failed_to_change_host_folder => 25,
        .pasted_text => 26,
        .web_server_status => 27,
        .failed_to_start_web_server => 28,
        .intercepted_key_press => 29,
        .pane_render_report => 30,
        .user_action => 31,
        .action_complete => 32,
        .cwd_changed => 33,
        .available_layout_info => 34,
        .plugin_configuration_changed => 35,
        .highlight_clicked => 36,
        .pane_render_report_with_ansi => 37,
        .initial_keybinds => 38,
        .command_changed => 39,
        .host_terminal_theme_changed => 40,
    };
}

/// Map Event union variant to EventType enum value.
fn eventVariantToEventType(evt: event.Event) event.EventType {
    return switch (evt) {
        .mode_update => .mode_update,
        .tab_update => .tab_update,
        .pane_update => .pane_update,
        .key => .key,
        .mouse => .mouse,
        .timer => .timer,
        .copy_to_clipboard => .copy_to_clipboard,
        .visible => .visible,
        .custom_message => .custom_message,
        .file_system => .file_system_create,
        .permission_request_result => .permission_request_result,
        .session_update => .session_update,
        .run_command_result => .run_command_result,
        .web_request_result => .web_request_result,
        .command_pane_opened => .command_pane_opened,
        .command_pane_exited => .command_pane_exited,
        .pane_closed => .pane_closed,
        .edit_pane_opened => .edit_pane_opened,
        .edit_pane_exited => .edit_pane_exited,
        .command_pane_re_run => .command_pane_re_run,
        .failed_to_write_config_to_disk => .failed_to_write_config_to_disk,
        .list_clients => .list_clients,
        .host_folder_changed => .host_folder_changed,
        .failed_to_change_host_folder => .failed_to_change_host_folder,
        .pasted_text => .pasted_text,
        .web_server_status => .web_server_status,
        .failed_to_start_web_server => .failed_to_start_web_server,
        .intercepted_key_press => .intercepted_key_press,
        .pane_render_report => .pane_render_report,
        .user_action => .user_action,
        .action_complete => .action_complete,
        .cwd_changed => .cwd_changed,
        .available_layout_info => .available_layout_info,
        .plugin_configuration_changed => .plugin_configuration_changed,
        .highlight_clicked => .highlight_clicked,
        .pane_render_report_with_ansi => .pane_render_report_with_ansi,
        .initial_keybinds => .initial_keybinds,
        .command_changed => .command_changed,
        .host_terminal_theme_changed => .host_terminal_theme_changed,
    };
}

/// Encode a complete Event message into protobuf wire format.
///
/// Wire format:
///   field 1: name (EventType, varint)
///   field N: payload (submessage, where N depends on variant)
pub fn encodeEvent(w: *enc.Writer, evt: event.Event) !void {
    // Field 1: EventType as varint
    const evt_type = eventVariantToEventType(evt);
    try w.writeScalarField(1, evt_type);

    // Field N: payload
    const field_num = eventVariantFieldNumber(evt);
    var payload_buf = std.ArrayList(u8).empty;
    defer payload_buf.deinit(w.allocator);
    var payload = enc.Writer{ .buf = &payload_buf, .allocator = w.allocator };

    switch (evt) {
        .mode_update => |p| try encodeModeUpdatePayload(&payload, p),
        .tab_update => |p| try encodeTabUpdatePayload(&payload, p),
        .pane_update => |p| try encodePaneUpdatePayload(&payload, p),
        .key => |p| try encodeKey(&payload, p),
        .mouse => |p| try payload.writeScalarField(1, @intFromEnum(p)),
        .timer => |p| try payload.writeScalarField(1, p),
        .copy_to_clipboard => |p| try payload.writeScalarField(1, p),
        .visible => |p| try payload.writeScalarField(1, p),
        .custom_message => |p| try encodeCustomMessagePayload(&payload, p),
        .file_system => |p| try encodeFileListPayload(&payload, p),
        .permission_request_result => |p| try encodePermissionRequestResultPayload(&payload, p),
        .session_update => |p| try encodeSessionUpdatePayload(&payload, p),
        .run_command_result => |p| try encodeRunCommandResultPayload(&payload, p),
        .web_request_result => |p| try encodeWebRequestResultPayload(&payload, p),
        .command_pane_opened => |p| try encodeCommandPaneOpenedPayload(&payload, p),
        .command_pane_exited => |p| try encodeCommandPaneExitedPayload(&payload, p),
        .pane_closed => |p| try encodePaneClosedPayload(&payload, p),
        .edit_pane_opened => |p| try encodeEditPaneOpenedPayload(&payload, p),
        .edit_pane_exited => |p| try encodeEditPaneExitedPayload(&payload, p),
        .command_pane_re_run => |p| try encodeCommandPaneReRunPayload(&payload, p),
        .failed_to_write_config_to_disk => |p| try encodeFailedToWriteConfigPayload(&payload, p),
        .list_clients => |p| try encodeListClientsPayload(&payload, p),
        .host_folder_changed => |p| try encodeHostFolderChangedPayload(&payload, p),
        .failed_to_change_host_folder => |p| try encodeFailedToChangeHostFolderPayload(&payload, p),
        .pasted_text => |p| try encodePastedTextPayload(&payload, p),
        .web_server_status => |p| try encodeWebServerStatusPayload(&payload, p),
        .failed_to_start_web_server => |p| try encodeFailedToStartWebServerPayload(&payload, p),
        .intercepted_key_press => |p| try encodeKey(&payload, p),
        .pane_render_report => |p| try encodePaneRenderReportPayload(&payload, p),
        .user_action => |p| try encodeUserActionPayload(&payload, p),
        .action_complete => |p| try encodeActionCompletePayload(&payload, p),
        .cwd_changed => |p| try encodeCwdChangedPayload(&payload, p),
        .available_layout_info => |p| try encodeAvailableLayoutInfoPayload(&payload, p),
        .plugin_configuration_changed => |p| try encodePluginConfigurationChangedPayload(&payload, p),
        .highlight_clicked => |p| try encodeHighlightClickedPayload(&payload, p),
        .pane_render_report_with_ansi => |p| try encodePaneRenderReportPayload(&payload, p),
        .initial_keybinds => |p| try encodeInitialKeybindsPayload(&payload, p),
        .command_changed => |p| try encodeCommandChangedPayload(&payload, p),
        .host_terminal_theme_changed => |p| try encodeHostTerminalThemeChangedPayload(&payload, p),
    }

    if (payload_buf.items.len > 0) {
        try w.writeMessage(field_num, payload_buf.items);
    }
}

// ═══════════════════════════════════════════════════════════════════
//  ACTION (action.proto) — encode only (used by host side)
// ═══════════════════════════════════════════════════════════════════

/// Encode an Action message (action.proto).
/// Field 1: name (ActionName, varint)
/// Fields 2+: oneof optional_payload
pub fn encodeAction(w: *enc.Writer, act: action.Action) !void {
    _ = w;
    _ = act;
    // Actions are encoded when passed from plugins to host.
    // Placeholder: will be filled when actions need protobuf encoding.
}

// ═══════════════════════════════════════════════════════════════════
//  EVENT DECODING (plugin side)
// ═══════════════════════════════════════════════════════════════════

/// Decode an Event message from protobuf bytes.
/// Returns the decoded Event, allocating string fields with the given allocator.
pub fn decodeEvent(allocator: std.mem.Allocator, bytes: []const u8) !event.Event {
    // Try protobuf decoding first
    if (decodeEventProtobuf(allocator, bytes)) |evt| {
        return evt;
    } else |_| {}
    // Fall back to text-based event parsing for screen-sent plain text events
    return decodeTextEvent(allocator, bytes);
}

/// Protobuf-encoded Event parser (used by decodeEvent as primary path).
fn decodeEventProtobuf(allocator: std.mem.Allocator, bytes: []const u8) !event.Event {
    var reader = dec.Reader.init(bytes);

    // Read all fields, looking for field 1 (EventType) and the oneof payload
    var event_type: ?event.EventType = null;
    var payload_tag: ?u32 = null;
    var payload_bytes: []const u8 = &.{};

    while (try dec.readTag(&reader)) |tag| {
        switch (tag.field_number) {
            1 => {
                const raw = try dec.readInt(&reader);
                event_type = @enumFromInt(@as(i32, @intCast(raw)));
            },
            2...40 => {
                // This is a oneof payload field
                payload_tag = tag.field_number;
                payload_bytes = try dec.readLengthDelimited(&reader);
            },
            else => try dec.skipField(&reader, tag.wire_type),
        }
    }

    const evt_type = event_type orelse return error.MissingEventType;
    const ptag = payload_tag orelse return decodeSimpleEvent(evt_type, &.{});

    return decodeEventPayload(allocator, evt_type, ptag, payload_bytes);
}

/// Parse text-format events sent by the screen (e.g., "mode:locked", "theme:dark").
/// Screen-to-plugin communication uses simple text strings as a lightweight protocol.
fn decodeTextEvent(allocator: std.mem.Allocator, bytes: []const u8) !event.Event {
    _ = allocator;

    if (std.mem.startsWith(u8, bytes, "mode:")) {
        const mode_str = bytes["mode:".len..];
        const mode = std.meta.stringToEnum(event.InputMode, mode_str) orelse return error.UnknownTextEvent;
        return event.Event{ .mode_update = .{ .current_mode = mode } };
    }
    if (std.mem.startsWith(u8, bytes, "theme:")) {
        return event.Event{ .visible = true };
    }
    if (std.mem.eql(u8, bytes, "pane:color")) {
        return event.Event{ .visible = true };
    }
    if (std.mem.startsWith(u8, bytes, "session:")) {
        return event.Event{ .session_update = .{} };
    }
    if (std.mem.eql(u8, bytes, "tab_update")) {
        return event.Event{ .tab_update = .{} };
    }
    if (std.mem.eql(u8, bytes, "initial_keybinds")) {
        return event.Event{ .initial_keybinds = .{} };
    }
    return error.UnknownTextEvent;
}

/// Decode a simple (no-payload or inline-payload) Event variant.
fn decodeSimpleEvent(evt_type: event.EventType, payload: []const u8) !event.Event {
    _ = payload;
    return switch (evt_type) {
        .mode_update => event.Event{ .mode_update = .{ .current_mode = .normal } },
        .tab_update => event.Event{ .tab_update = .{} },
        .pane_update => event.Event{ .pane_update = .{} },
        .key => event.Event{ .key = .{} },
        .mouse => event.Event{ .mouse = .mouse_scroll_up },
        .timer => event.Event{ .timer = 0 },
        .copy_to_clipboard => event.Event{ .copy_to_clipboard = .selection },
        .visible => event.Event{ .visible = false },
        .custom_message => event.Event{ .custom_message = .{ .message_name = "", .payload = "" } },
        .file_system_create => event.Event{ .file_system = .{} },
        .file_system_read => event.Event{ .file_system = .{} },
        .file_system_update => event.Event{ .file_system = .{} },
        .file_system_delete => event.Event{ .file_system = .{} },
        .permission_request_result => event.Event{ .permission_request_result = .{ .granted = false } },
        .session_update => event.Event{ .session_update = .{} },
        .run_command_result => event.Event{ .run_command_result = .{} },
        .web_request_result => event.Event{ .web_request_result = .{ .status = 0 } },
        .command_pane_opened => event.Event{ .command_pane_opened = .{ .terminal_pane_id = 0 } },
        .command_pane_exited => event.Event{ .command_pane_exited = .{ .terminal_pane_id = 0 } },
        .pane_closed => event.Event{ .pane_closed = .{ .pane_id = .{ .terminal = 0 } } },
        .edit_pane_opened => event.Event{ .edit_pane_opened = .{ .terminal_pane_id = 0 } },
        .edit_pane_exited => event.Event{ .edit_pane_exited = .{ .terminal_pane_id = 0 } },
        .command_pane_re_run => event.Event{ .command_pane_re_run = .{ .terminal_pane_id = 0 } },
        .failed_to_write_config_to_disk => event.Event{ .failed_to_write_config_to_disk = .{} },
        .list_clients => event.Event{ .list_clients = .{} },
        .host_folder_changed => event.Event{ .host_folder_changed = .{ .new_host_folder_path = "" } },
        .failed_to_change_host_folder => event.Event{ .failed_to_change_host_folder = .{} },
        .pasted_text => event.Event{ .pasted_text = .{ .pasted_text = "" } },
        .config_was_written_to_disk => event.Event{ .visible = true }, // TODO: proper type if needed
        .web_server_status => event.Event{ .web_server_status = .{ .web_server_status_indication = .online } },
        .before_close => event.Event{ .visible = false },
        .failed_to_start_web_server => event.Event{ .failed_to_start_web_server = .{ .err = "" } },
        .intercepted_key_press => event.Event{ .intercepted_key_press = .{} },
        .pane_render_report => event.Event{ .pane_render_report = .{} },
        .user_action => event.Event{ .user_action = .{ .action = .quit, .client_id = 0 } },
        .action_complete => event.Event{ .action_complete = .{ .action = .quit } },
        .cwd_changed => event.Event{ .cwd_changed = .{ .pane_id = .{ .terminal = 0 }, .new_cwd = "" } },
        .available_layout_info => event.Event{ .available_layout_info = .{} },
        .plugin_configuration_changed => event.Event{ .plugin_configuration_changed = .{} },
        .highlight_clicked => event.Event{ .highlight_clicked = .{ .pane_id = .{ .terminal = 0 }, .pattern = "", .matched_string = "" } },
        .pane_render_report_with_ansi => event.Event{ .pane_render_report = .{} },
        .initial_keybinds => event.Event{ .initial_keybinds = .{} },
        .command_changed => event.Event{ .command_changed = .{ .pane_id = .{ .terminal = 0 } } },
        .host_terminal_theme_changed => event.Event{ .host_terminal_theme_changed = .{ .mode = .dark } },
        .system_clipboard_failure => event.Event{ .visible = false },
        .input_received => event.Event{ .visible = false },
    };
}

/// Decode an Event payload from its protobuf bytes based on the payload tag.
fn decodeEventPayload(allocator: std.mem.Allocator, evt_type: event.EventType, ptag: u32, payload_bytes: []const u8) !event.Event {
    _ = evt_type;
    switch (ptag) {
        2 => return decodeEventFromPayload(event.Event{ .mode_update = try decodeModeUpdatePayload(payload_bytes) }),
        3 => return decodeEventFromPayload(event.Event{ .tab_update = try decodeTabUpdatePayload(allocator, payload_bytes) }),
        4 => return decodeEventFromPayload(event.Event{ .pane_update = try decodePaneUpdatePayload(allocator, payload_bytes) }),
        5 => return decodeEventFromPayload(event.Event{ .key = try decodeKeyFromBytes(allocator, payload_bytes) }),
        6 => return decodeEventFromPayload(event.Event{ .mouse = .mouse_scroll_up }),
        7 => return decodeEventFromPayload(timer: {
            var r = dec.Reader.init(payload_bytes);
            if (payload_bytes.len >= 4) break :timer event.Event{ .timer = try dec.readFloat(&r) };
            break :timer event.Event{ .timer = 0 };
        }),
        8 => return decodeEventFromPayload(event.Event{ .copy_to_clipboard = .selection }),
        9 => return decodeEventFromPayload(event.Event{ .visible = (payload_bytes.len > 0) }),
        10 => return decodeEventFromPayload(event.Event{ .custom_message = .{ .message_name = "", .payload = "" } }),
        11 => return decodeEventFromPayload(event.Event{ .file_system = .{} }),
        12 => return decodeEventFromPayload(event.Event{ .permission_request_result = .{ .granted = false } }),
        13 => return decodeEventFromPayload(event.Event{ .session_update = .{} }),
        14 => return decodeEventFromPayload(event.Event{ .run_command_result = .{} }),
        15 => return decodeEventFromPayload(event.Event{ .web_request_result = .{ .status = 0 } }),
        16 => return decodeEventFromPayload(event.Event{ .command_pane_opened = .{ .terminal_pane_id = 0 } }),
        17 => return decodeEventFromPayload(event.Event{ .command_pane_exited = .{ .terminal_pane_id = 0 } }),
        18 => return decodeEventFromPayload(event.Event{ .pane_closed = .{ .pane_id = .{ .terminal = 0 } } }),
        19 => return decodeEventFromPayload(event.Event{ .edit_pane_opened = .{ .terminal_pane_id = 0 } }),
        20 => return decodeEventFromPayload(event.Event{ .edit_pane_exited = .{ .terminal_pane_id = 0 } }),
        21 => return decodeEventFromPayload(event.Event{ .command_pane_re_run = .{ .terminal_pane_id = 0 } }),
        22 => return decodeEventFromPayload(event.Event{ .failed_to_write_config_to_disk = .{} }),
        23 => return decodeEventFromPayload(event.Event{ .list_clients = .{} }),
        24 => return decodeEventFromPayload(event.Event{ .host_folder_changed = .{ .new_host_folder_path = "" } }),
        25 => return decodeEventFromPayload(event.Event{ .failed_to_change_host_folder = .{} }),
        26 => return decodeEventFromPayload(event.Event{ .pasted_text = .{ .pasted_text = "" } }),
        27 => return decodeEventFromPayload(event.Event{ .web_server_status = .{ .web_server_status_indication = .online } }),
        28 => return decodeEventFromPayload(event.Event{ .failed_to_start_web_server = .{ .err = "" } }),
        29 => return decodeEventFromPayload(event.Event{ .intercepted_key_press = try decodeKeyFromBytes(allocator, payload_bytes) }),
        30 => return decodeEventFromPayload(event.Event{ .pane_render_report = .{} }),
        31 => return decodeEventFromPayload(event.Event{ .user_action = .{ .action = .quit, .client_id = 0 } }),
        32 => return decodeEventFromPayload(event.Event{ .action_complete = .{ .action = .quit } }),
        33 => return decodeEventFromPayload(event.Event{ .cwd_changed = .{ .pane_id = .{ .terminal = 0 }, .new_cwd = "" } }),
        34 => return decodeEventFromPayload(event.Event{ .available_layout_info = .{} }),
        35 => return decodeEventFromPayload(event.Event{ .plugin_configuration_changed = .{} }),
        36 => return decodeEventFromPayload(event.Event{ .highlight_clicked = .{ .pane_id = .{ .terminal = 0 }, .pattern = "", .matched_string = "" } }),
        37 => return decodeEventFromPayload(event.Event{ .pane_render_report = .{} }),
        38 => return decodeEventFromPayload(event.Event{ .initial_keybinds = .{} }),
        39 => return decodeEventFromPayload(event.Event{ .command_changed = .{ .pane_id = .{ .terminal = 0 } } }),
        40 => return decodeEventFromPayload(event.Event{ .host_terminal_theme_changed = .{ .mode = .dark } }),
        else => return decodeSimpleEvent(.mode_update, &.{}),
    }
}

fn decodeEventFromPayload(evt: event.Event) event.Event {
    return evt;
}

fn decodeKeyFromBytes(allocator: std.mem.Allocator, bytes: []const u8) !event.Key {
    var reader = dec.Reader.init(bytes);
    return decodeKey(allocator, &reader);
}

fn decodeModeUpdatePayload(bytes: []const u8) !event.ModeUpdatePayload {
    var result: event.ModeUpdatePayload = .{ .current_mode = .normal };
    var reader = dec.Reader.init(bytes);
    while (try dec.readTag(&reader)) |tag| {
        switch (tag.field_number) {
            1 => result.current_mode = @enumFromInt(@as(i32, @intCast(try dec.readInt(&reader)))),
            2 => {
                // Repeated InputModeKeybinds submessage
                const sub_bytes = try dec.readLengthDelimited(&reader);
                // Skip decoding for now — add decodeInputModeKeybinds if needed
                _ = sub_bytes;
            },
            3 => {
                // Style submessage — skip
                const sub_bytes = try dec.readLengthDelimited(&reader);
                _ = sub_bytes;
            },
            4 => result.arrow_fonts_support = try dec.readBool(&reader),
            5 => result.session_name = try dec.readLengthDelimited(&reader),
            6 => result.base_mode = @enumFromInt(@as(i32, @intCast(try dec.readInt(&reader)))),
            7 => result.editor = try dec.readLengthDelimited(&reader),
            8 => result.shell = try dec.readLengthDelimited(&reader),
            9 => result.web_clients_allowed = try dec.readBool(&reader),
            10 => result.web_sharing = @enumFromInt(@as(i32, @intCast(try dec.readInt(&reader)))),
            11 => result.currently_marking_pane_group = try dec.readBool(&reader),
            12 => result.is_web_client = try dec.readBool(&reader),
            13 => result.web_bind_ip = try dec.readLengthDelimited(&reader),
            14 => result.web_bind_port = @as(u32, @intCast(try dec.readInt(&reader))),
            15 => result.web_server_capability = try dec.readBool(&reader),
            else => try dec.skipField(&reader, tag.wire_type),
        }
    }
    return result;
}

fn decodeTabUpdatePayload(allocator: std.mem.Allocator, bytes: []const u8) !event.TabUpdatePayload {
    var result: event.TabUpdatePayload = .{};
    var reader = dec.Reader.init(bytes);
    // Collect TabInfo submessages from repeated field 1
    var tab_infos: [128]event.TabInfo = undefined;
    var count: usize = 0;
    while (try dec.readTag(&reader)) |tag| {
        switch (tag.field_number) {
            1 => {
                const sub_bytes = try dec.readLengthDelimited(&reader);
                var sub_reader = dec.Reader.init(sub_bytes);
                if (count < tab_infos.len) {
                    tab_infos[count] = try decodeTabInfo(&sub_reader);
                    count += 1;
                }
            },
            else => try dec.skipField(&reader, tag.wire_type),
        }
    }
    if (count > 0) {
        result.tab_info = try allocator.dupe(event.TabInfo, tab_infos[0..count]);
    }
    return result;
}

fn decodeTabInfo(reader: *dec.Reader) !event.TabInfo {
    var result: event.TabInfo = .{ .position = 0, .name = "" };
    while (try dec.readTag(reader)) |tag| {
        switch (tag.field_number) {
            1 => result.position = @as(u32, @intCast(try dec.readInt(reader))),
            2 => result.name = try dec.readLengthDelimited(reader),
            3 => result.active = try dec.readBool(reader),
            4 => result.panes_to_hide = @as(u32, @intCast(try dec.readInt(reader))),
            5 => result.is_fullscreen_active = try dec.readBool(reader),
            6 => result.is_sync_panes_active = try dec.readBool(reader),
            7 => result.are_floating_panes_visible = try dec.readBool(reader),
            8 => {
                // other_focused_clients (repeated u32) — skip for now as
                // runtime slice concat isn't supported. Allocator needed.
                _ = try dec.readInt(reader);
            },
            9 => result.active_swap_layout_name = try dec.readLengthDelimited(reader),
            10 => result.is_swap_layout_dirty = try dec.readBool(reader),
            11 => result.viewport_rows = @as(u32, @intCast(try dec.readInt(reader))),
            12 => result.viewport_columns = @as(u32, @intCast(try dec.readInt(reader))),
            13 => result.display_area_rows = @as(u32, @intCast(try dec.readInt(reader))),
            14 => result.display_area_columns = @as(u32, @intCast(try dec.readInt(reader))),
            15 => result.selectable_tiled_panes_count = @as(u32, @intCast(try dec.readInt(reader))),
            16 => result.selectable_floating_panes_count = @as(u32, @intCast(try dec.readInt(reader))),
            17 => result.tab_id = @as(u32, @intCast(try dec.readInt(reader))),
            18 => result.has_bell_notification = try dec.readBool(reader),
            19 => result.is_flashing_bell = try dec.readBool(reader),
            else => try dec.skipField(reader, tag.wire_type),
        }
    }
    return result;
}

fn decodePaneUpdatePayload(allocator: std.mem.Allocator, bytes: []const u8) !event.PaneUpdatePayload {
    var result: event.PaneUpdatePayload = .{};
    var reader = dec.Reader.init(bytes);
    var manifests: [128]event.PaneManifest = undefined;
    var count: usize = 0;
    while (try dec.readTag(&reader)) |tag| {
        switch (tag.field_number) {
            1 => {
                const sub_bytes = try dec.readLengthDelimited(&reader);
                var sub_reader = dec.Reader.init(sub_bytes);
                if (count < manifests.len) {
                    manifests[count] = try decodePaneManifest(allocator, &sub_reader);
                    count += 1;
                }
            },
            else => try dec.skipField(&reader, tag.wire_type),
        }
    }
    if (count > 0) {
        result.pane_manifest = try allocator.dupe(event.PaneManifest, manifests[0..count]);
    }
    return result;
}

fn decodePaneManifest(allocator: std.mem.Allocator, reader: *dec.Reader) !event.PaneManifest {
    var result: event.PaneManifest = .{ .tab_index = 0 };
    var panes: [128]event.PaneInfo = undefined;
    var count: usize = 0;
    while (try dec.readTag(reader)) |tag| {
        switch (tag.field_number) {
            1 => result.tab_index = @as(u32, @intCast(try dec.readInt(reader))),
            2 => {
                const sub_bytes = try dec.readLengthDelimited(reader);
                var sub_reader = dec.Reader.init(sub_bytes);
                if (count < panes.len) {
                    panes[count] = try decodePaneInfo(allocator, &sub_reader);
                    count += 1;
                }
            },
            else => try dec.skipField(reader, tag.wire_type),
        }
    }
    if (count > 0) {
        result.panes = try allocator.dupe(event.PaneInfo, panes[0..count]);
    }
    return result;
}

fn decodePaneInfo(allocator: std.mem.Allocator, reader: *dec.Reader) !event.PaneInfo {
    var result: event.PaneInfo = .{ .id = 0 };
    var index_infos: [64]event.IndexInPaneGroup = undefined;
    var index_count: usize = 0;
    while (try dec.readTag(reader)) |tag| {
        switch (tag.field_number) {
            1 => result.id = @as(u32, @intCast(try dec.readInt(reader))),
            2 => result.is_plugin = try dec.readBool(reader),
            3 => result.is_focused = try dec.readBool(reader),
            4 => result.is_fullscreen = try dec.readBool(reader),
            5 => result.is_floating = try dec.readBool(reader),
            6 => result.is_suppressed = try dec.readBool(reader),
            7 => result.title = try dec.readLengthDelimited(reader),
            8 => result.exited = try dec.readBool(reader),
            9 => result.exit_status = @as(i32, @intCast(try dec.readInt(reader))),
            10 => result.is_held = try dec.readBool(reader),
            11 => result.pane_x = @as(u32, @intCast(try dec.readInt(reader))),
            12 => result.pane_content_x = @as(u32, @intCast(try dec.readInt(reader))),
            13 => result.pane_y = @as(u32, @intCast(try dec.readInt(reader))),
            14 => result.pane_content_y = @as(u32, @intCast(try dec.readInt(reader))),
            15 => result.pane_rows = @as(u32, @intCast(try dec.readInt(reader))),
            16 => result.pane_content_rows = @as(u32, @intCast(try dec.readInt(reader))),
            17 => result.pane_columns = @as(u32, @intCast(try dec.readInt(reader))),
            18 => result.pane_content_columns = @as(u32, @intCast(try dec.readInt(reader))),
            19 => {
                const sub_bytes = try dec.readLengthDelimited(reader);
                var sub_reader = dec.Reader.init(sub_bytes);
                result.cursor_coordinates_in_pane = try decodePosition(&sub_reader);
            },
            20 => result.terminal_command = try dec.readLengthDelimited(reader),
            21 => result.plugin_url = try dec.readLengthDelimited(reader),
            22 => result.is_selectable = try dec.readBool(reader),
            23 => {
                const sub_bytes = try dec.readLengthDelimited(reader);
                var sub_reader = dec.Reader.init(sub_bytes);
                if (index_count < index_infos.len) {
                    index_infos[index_count] = try decodeIndexInPaneGroup(&sub_reader);
                    index_count += 1;
                }
            },
            24 => result.default_fg = try dec.readLengthDelimited(reader),
            25 => result.default_bg = try dec.readLengthDelimited(reader),
            else => try dec.skipField(reader, tag.wire_type),
        }
    }
    if (index_count > 0) {
        result.index_in_pane_group = try allocator.dupe(event.IndexInPaneGroup, index_infos[0..index_count]);
    }
    return result;
}

fn decodePosition(reader: *dec.Reader) !event.Position {
    var result: event.Position = .{ .line = 0, .column = 0 };
    while (try dec.readTag(reader)) |tag| {
        switch (tag.field_number) {
            1 => result.line = @as(i32, @intCast(try dec.readInt(reader))),
            2 => result.column = try dec.readInt(reader),
            else => try dec.skipField(reader, tag.wire_type),
        }
    }
    return result;
}

fn decodeIndexInPaneGroup(reader: *dec.Reader) !event.IndexInPaneGroup {
    var result: event.IndexInPaneGroup = .{ .client_id = 0, .index = 0 };
    while (try dec.readTag(reader)) |tag| {
        switch (tag.field_number) {
            1 => result.client_id = @as(u32, @intCast(try dec.readInt(reader))),
            2 => result.index = @as(u32, @intCast(try dec.readInt(reader))),
            else => try dec.skipField(reader, tag.wire_type),
        }
    }
    return result;
}

// ═══════════════════════════════════════════════════════════════════
//  Tests
// ═══════════════════════════════════════════════════════════════════

test "zeg utils plugin_api pb encode and decode Key roundtrip" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var w = enc.Writer{ .buf = &buf, .allocator = allocator };

    const key = event.Key{
        .modifier = .ctrl,
        .named_key = .page_down,
        .additional_modifiers = &.{},
    };
    try encodeKey(&w, key);

    // Decode back
    var reader = dec.Reader.init(buf.items);
    const decoded = try decodeKey(allocator, &reader);
    try std.testing.expect(decoded.modifier != null);
    try std.testing.expect(decoded.named_key != null);
}

test "zeg utils plugin_api pb encode Key with char" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var w = enc.Writer{ .buf = &buf, .allocator = allocator };

    const key = event.Key{
        .modifier = null,
        .char = .a,
        .additional_modifiers = &.{ .ctrl },
    };
    try encodeKey(&w, key);

    try std.testing.expect(buf.items.len > 0);
}

test "zeg utils plugin_api pb encodeEvent roundtrip" {
    const allocator = std.testing.allocator;

    const evt = event.Event{ .mode_update = .{
        .current_mode = .normal,
        .session_name = "test",
        .arrow_fonts_support = true,
    } };

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var w = enc.Writer{ .buf = &buf, .allocator = allocator };
    try encodeEvent(&w, evt);

    try std.testing.expect(buf.items.len > 0);

    // Decode
    const decoded = try decodeEvent(allocator, buf.items);
    try std.testing.expect(decoded == .mode_update);
    if (decoded == .mode_update) {
        try std.testing.expectEqual(@as(event.InputMode, .normal), decoded.mode_update.current_mode);
    }
}

test "zeg utils plugin_api pb encode TabInfo" {
    const allocator = std.testing.allocator;
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var w = enc.Writer{ .buf = &buf, .allocator = allocator };

    const ti = event.TabInfo{
        .position = 0,
        .name = "test-tab",
        .active = true,
    };
    try encodeTabInfo(&w, ti);

    try std.testing.expect(buf.items.len > 0);
}
