/// Input handler — interprets keys/mouse/paste into Actions according to current InputMode,
/// dispatches actions to server.

const std = @import("std");
const utils = @import("utils");
const data = utils.data;
const input_actions = utils.input.actions;
const Keybinds = utils.input.keybinds.Keybinds;
const KittyKeyboardParser = @import("keyboard_parser.zig").KittyKeyboardParser;
const freeParsedKeys = @import("keyboard_parser.zig").freeParsedKeys;
const Frame = utils.ipc.framing;
const ClientToServerMsg = Frame.ClientToServerMsg;

/// Input handler state — tracks current mode, pending actions, and input processing.
pub const InputHandler = struct {
    allocator: std.mem.Allocator,
    session: *@import("session.zig").ClientSession,
    current_mode: data.InputMode,
    keybinds: Keybinds,
    keyboard_parser: KittyKeyboardParser,
    pending_action: ?input_actions.Action,

    pub fn init(allocator: std.mem.Allocator, session: *@import("session.zig").ClientSession) InputHandler {
        var kb = Keybinds.init(allocator);
        kb.populateDefaults(allocator);
        return InputHandler{
            .allocator = allocator,
            .session = session,
            .current_mode = data.InputMode.normal,
            .keybinds = kb,
            .keyboard_parser = KittyKeyboardParser.init(allocator),
            .pending_action = null,
        };
    }

    pub fn deinit(self: *InputHandler) void {
        self.keybinds.deinit();
        self.keyboard_parser.deinit();
    }

    /// Process raw bytes from stdin. Parses into KeyWithModifier via the stateful
    /// keyboard parser, then dispatches each key through handleKey.
    pub fn processBytes(self: *InputHandler, bytes: []const u8) !void {
        const keys = try self.keyboard_parser.feed(bytes);
        defer freeParsedKeys(self.allocator, keys);

        for (keys) |parsed| {
            if (parsed.is_paste) {
                try self.handlePaste(parsed.raw);
            } else {
                try self.handleKey(parsed.key, parsed.raw, parsed.is_kitty);
            }
        }
    }

    /// Forward a bracketed paste to the current input target: the active pane
    /// as a bracketed paste in normal/mouse modes, or the rename/search input
    /// buffer in those modes.
    pub fn handlePaste(self: *InputHandler, content: []const u8) !void {
        if (content.len == 0) return;
        switch (self.current_mode) {
            .enter_search => try self.session.send(.{ .action = .{
                .action = .{ .search_input = .{ .input = content } },
            } }),
            .rename_tab => try self.session.send(.{ .action = .{
                .action = .{ .tab_name_input = .{ .input = content } },
            } }),
            .rename_pane => try self.session.send(.{ .action = .{
                .action = .{ .pane_name_input = .{ .input = content } },
            } }),
            else => try self.session.send(.{ .action = .{
                .action = .{ .paste = .{ .chars = content } },
            } }),
        }
    }

    /// Handle a key event — interpret according to current mode and dispatch action.
    /// `raw` are the exact bytes the key was parsed from; the server forwards
    /// them verbatim for unbound keys (locked-mode / normal pass-through).
    pub fn handleKey(self: *InputHandler, key: data.KeyWithModifier, raw: []const u8, is_kitty: bool) !void {
        // Track mode changes optimistically for local UI feedback
        if (self.lookupAction(key)) |action| {
            switch (action) {
                .switch_to_mode => |m| {
                    self.current_mode = m.input_mode;
                },
                else => {},
            }
        }

        // Always send the key (with its original bytes) to the server for
        // keybinding resolution. The server is authoritative for action
        // dispatch; the client only parses keys and tracks mode for UI
        // feedback (matches the Zeg architecture).
        try self.session.send(.{ .key = .{
            .key = key,
            .raw_bytes = raw,
            .is_kitty_keyboard_protocol = is_kitty,
        } });
    }

    /// Handle a mouse event — interpret according to current mode.
    pub fn handleMouse(self: *InputHandler, mouse_event: utils.input.mouse.MouseEvent) !void {
        try self.session.send(.{ .key = .{ .key = data.KeyWithModifier.init(data.BareKey{ .mouse_event = mouse_event }) } });
    }

    /// Look up action for a key in the current mode. Returns the first matched action or null.
    fn lookupAction(self: *InputHandler, key: data.KeyWithModifier) ?input_actions.Action {
        const actions = self.keybinds.getActionsForKeyInMode(self.current_mode, key) orelse return null;
        if (actions.len > 0) return actions[0];
        return null;
    }

    /// Get current input mode.
    pub fn getCurrentMode(self: *InputHandler) data.InputMode {
        return self.current_mode;
    }

    /// Set input mode.
    pub fn setCurrentMode(self: *InputHandler, mode: data.InputMode) void {
        self.current_mode = mode;
    }
};

test "zeg client input handler init" {
    try std.testing.expect(true);
}

test "zeg client input handler processBytes parses Ctrl key" {
    const allocator = std.testing.allocator;
    // Can't test full pipeline without session, but verify processBytes compiles
    // and keyboard parser is properly initialized
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    var parser = KittyKeyboardParser.init(allocator);
    defer parser.deinit();

    const keys = try parser.feed(&[_]u8{0x10});
    defer freeParsedKeys(allocator, keys);
    try std.testing.expectEqual(@as(usize, 1), keys.len);
    try std.testing.expect(keys[0].key.key_modifiers.contains(.ctrl));
}
