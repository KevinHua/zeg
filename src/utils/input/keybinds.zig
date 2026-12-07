/// Keybinds — maps InputMode → (KeyWithModifier → [Action]).

const std = @import("std");
const actions = @import("actions.zig");
const data = @import("../data.zig");
const heap = std.heap;

pub const Action = actions.Action;
pub const InputMode = data.InputMode;
pub const KeyWithModifier = data.KeyWithModifier;
pub const BareKey = data.BareKey;
pub const KeyModifier = data.KeyModifier;

const ActionList = std.ArrayListUnmanaged(Action);

/// Debug: print a KeyWithModifier to stderr.
fn dumpKey(key: KeyWithModifier) void {
    const bare = key.bare_key;
    switch (bare) {
        .char => |c| {
            if (c >= 32 and c <= 126) {
            } else {
            }
        },
        else => {},
    }
}

/// Wrapper around a nested keybinding map.
pub const Keybinds = struct {
    allocator: std.mem.Allocator,
    arena: heap.ArenaAllocator,
    map: std.AutoHashMap(InputMode, std.AutoHashMap(KeyWithModifier, std.ArrayList(Action))),

    pub fn init(allocator: std.mem.Allocator) Keybinds {
        return .{
            .allocator = allocator,
            .arena = heap.ArenaAllocator.init(allocator),
            .map = std.AutoHashMap(InputMode, std.AutoHashMap(KeyWithModifier, std.ArrayList(Action))).init(allocator),
        };
    }

    pub fn deinit(self: *Keybinds) void {
        var mode_iter = self.map.valueIterator();
        while (mode_iter.next()) |mode_map| {
            var action_iter = mode_map.valueIterator();
            while (action_iter.next()) |action_list| {
                action_list.deinit(self.allocator);
            }
            mode_map.deinit();
        }
        self.map.deinit();
        self.arena.deinit();
    }

    /// Allocator used for action payload strings (freed via arena deinit).
    pub fn actionAllocator(self: *Keybinds) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn getActionsForKeyInMode(
        self: Keybinds,
        mode: InputMode,
        key: KeyWithModifier,
    ) ?[]const Action {
        const mode_map = self.map.get(mode) orelse return null;
        if (mode_map.get(key)) |action_list| return action_list.items;
        return null;
    }

    /// Debug: dump all keys for a mode — prints to stderr.
    /// Returns true if the mode was found.
    pub fn dumpModeKeys(self: Keybinds, mode: InputMode) bool {
        const mode_map = self.map.get(mode) orelse return false;
        var it = mode_map.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            dumpKey(k);
        }
        return true;
    }

    pub fn getInputModeMut(
        self: *Keybinds,
        allocator: std.mem.Allocator,
        input_mode: InputMode,
    ) *std.AutoHashMap(KeyWithModifier, std.ArrayList(Action)) {
        if (!self.map.contains(input_mode)) {
            self.map.put(input_mode, std.AutoHashMap(KeyWithModifier, std.ArrayList(Action)).init(allocator)) catch unreachable;
        }
        return self.map.getPtr(input_mode).?;
    }

    /// Build the inline-text input action for a status-bar prompt
    /// (rename/search/export). Only printable character keys reach the buffer:
    /// arrows, Tab, function keys, Escape and Ctrl/Alt/Super shortcuts are
    /// ignored instead of being inserted as raw bytes.
    fn textInputAction(comptime field: std.meta.Tag(Action), key: ?KeyWithModifier, raw_bytes: []const u8) Action {
        // Key info may be absent for synthetic input; the screen-side filter
        // still strips control characters and escape sequences.
        if (key) |k| {
            if (k.bare_key != .char) return Action.no_op;
            const mods = k.key_modifiers;
            if (mods.contains(.ctrl) or mods.contains(.alt) or mods.contains(.super)) return Action.no_op;
        }
        return @unionInit(Action, @tagName(field), .{ .input = raw_bytes });
    }

    pub fn defaultActionForMode(
        self: Keybinds,
        mode: InputMode,
        key_with_modifier: ?KeyWithModifier,
        raw_bytes: []const u8,
        default_input_mode: InputMode,
        key_is_kitty_protocol: bool,
    ) Action {
        _ = self;
        return switch (mode) {
            .locked => Action{ .write = .{
                .key_with_modifier = key_with_modifier,
                .bytes = raw_bytes,
                .is_kitty_keyboard_protocol = key_is_kitty_protocol,
            } },
            else => if (mode == default_input_mode)
                Action{ .write = .{
                    .key_with_modifier = key_with_modifier,
                    .bytes = raw_bytes,
                    .is_kitty_keyboard_protocol = key_is_kitty_protocol,
                } }
            else switch (mode) {
                .rename_tab => textInputAction(.tab_name_input, key_with_modifier, raw_bytes),
                .rename_pane => textInputAction(.pane_name_input, key_with_modifier, raw_bytes),
                .session_title => textInputAction(.session_title_input, key_with_modifier, raw_bytes),
                .enter_search => textInputAction(.search_input, key_with_modifier, raw_bytes),
                else => Action.no_op,
            },
        };
    }

    pub fn toKeybindsVec(self: Keybinds, allocator: std.mem.Allocator) !std.ArrayList(struct { InputMode, std.ArrayList(struct { KeyWithModifier, std.ArrayList(Action) }) }) {
        var ret = std.ArrayList(struct { InputMode, std.ArrayList(struct { KeyWithModifier, std.ArrayList(Action) }) }).init(allocator);
        var mode_iter = self.map.iterator();
        while (mode_iter.next()) |entry| {
            const mode = entry.key_ptr.*;
            var mode_binds = std.ArrayList(struct { KeyWithModifier, std.ArrayList(Action) }).init(allocator);
            var key_iter = entry.value_ptr.iterator();
            while (key_iter.next()) |kb_entry| {
                try mode_binds.append(.{ kb_entry.key_ptr.*, kb_entry.value_ptr.* });
            }
            try ret.append(.{ mode, mode_binds });
        }
        return ret;
    }

    /// Clear all keybindings.
    pub fn clear(self: *Keybinds) void {
        var mode_iter = self.map.valueIterator();
        while (mode_iter.next()) |mode_map| {
            var action_iter = mode_map.valueIterator();
            while (action_iter.next()) |action_list| {
                action_list.deinit(self.allocator);
            }
            mode_map.deinit();
        }
        self.map.clearRetainingCapacity();
    }

    pub fn merge(self: *Keybinds, other: Keybinds) void {
        var mode_iter = other.map.iterator();
        while (mode_iter.next()) |entry| {
            const mode = entry.key_ptr.*;
            var mode_map = self.map.getPtr(mode) orelse {
                self.map.put(mode, entry.value_ptr.*) catch continue;
                continue;
            };
            var key_iter = entry.value_ptr.iterator();
            while (key_iter.next()) |kb_entry| {
                mode_map.put(kb_entry.key_ptr.*, kb_entry.value_ptr.*) catch continue;
            }
        }
    }

    // ---------------------------------------------------------------------------
    // populateDefaults — build the default keybinding map
    // ---------------------------------------------------------------------------

    /// Populate default keybindings from the standard Zeg config.
    ///
    /// Maps each (InputMode × KeyWithModifier) → Action per default.kdl.
    /// Already called internally by Config.fromDefaultAssets().
    pub fn populateDefaults(self: *Keybinds, allocator: std.mem.Allocator) void {
        @setEvalBranchQuota(100000);
        const defaults = comptime buildDefaultBindingList();
        for (defaults) |entry| {
            const key = keyFromString(entry.key_str);
            self.addBinding(allocator, entry.mode, key, entry.action);
        }

        self.addSharedGlobalBindings(allocator);
    }

    /// Shared `shared_except "locked"` bindings: floating/tab/focus/resize
    /// shortcuts available from every non-locked mode (see
    /// zeg/docs/keyboard-shortcuts.md). `addBinding` dedups, so the per-mode
    /// entries already in `buildDefaultBindingList` are harmless.
    fn addSharedGlobalBindings(self: *Keybinds, allocator: std.mem.Allocator) void {
        const modes = [_]InputMode{
            .normal, .resize,       .pane,       .tab,         .scroll,
            .search, .enter_search, .rename_tab, .rename_pane, .session,
            .session_title, .move,  .prompt,     .tmux,       .copy,
        };
        const new_floating: Action = .{ .new_floating_pane = .{
            .command = null,
            .pane_name = null,
            .coordinates = null,
            .near_current_pane = false,
            .tab_id = null,
        } };
        const new_pane_auto: Action = .{ .new_pane = .{
            .direction = null,
            .pane_name = null,
            .start_suppressed = false,
        } };
        const new_pane_down: Action = .{ .new_pane = .{
            .direction = .down,
            .pane_name = null,
            .start_suppressed = false,
        } };
        const new_pane_stacked: Action = .{ .new_pane = .{
            .direction = .stacked,
            .pane_name = null,
            .start_suppressed = false,
        } };
        for (modes) |m| {
            // Detach is the Ctrl+q double-tap gesture (route.zig) or `d` in
            // the SESSION menu. Ctrl+x is deliberately unbound in every mode
            // so editors such as nano receive it; Ctrl+d stays free for EOF.

            // Paste zeg's in-memory clipboard into the focused pane in NORMAL
            // mode. This is the buffer filled by our own copies (selection /
            // copy-mode yank / OSC 52 from pane apps), so text copied from one
            // pane can be pasted into another without the host terminal.
            if (m == .normal) self.addBinding(allocator, m, keyFromString("Ctrl v"), .paste_clipboard);

            // File-tree explorer: spawn it on the right when the tab has no
            // explorer pane, focus it when it exists, close it when focused.
            self.addBinding(allocator, m, keyFromString("Ctrl e"), .toggle_explorer);

            // Ctrl+f toggles fullscreen for the focused pane from every
            // non-locked mode. It is deliberately absent from the first-line
            // menu; the pane menu still offers `f Fullscreen`.
            self.addBinding(allocator, m, keyFromString("Ctrl f"), .toggle_focus_fullscreen);

            self.addBinding(allocator, m, keyFromString("Alt f"), .toggle_floating_panes);
            // Toggle host mouse reporting from any mode. Ctrl+u remains the
            // CTRL-menu equivalent.
            self.addBinding(allocator, m, keyFromString("Alt m"), .toggle_mouse_mode);
            self.addBinding(allocator, m, keyFromString("Alt a"), .toggle_floating_tile);
            self.addBinding(allocator, m, keyFromString("Alt Ctrl f"), new_floating);
            self.addBinding(allocator, m, keyFromString("Alt n"), new_pane_auto);
            // Alt+r is an alternative spelling for the automatic-direction
            // split (Alt+n).
            self.addBinding(allocator, m, keyFromString("Alt r"), new_pane_auto);
            // Split the focused pane downwards.
            self.addBinding(allocator, m, keyFromString("Alt d"), new_pane_down);
            // Stack a new pane on top of the focused one.
            self.addBinding(allocator, m, keyFromString("Alt s"), new_pane_stacked);

            self.addBinding(allocator, m, keyFromString("Alt i"), .{ .move_tab = .{ .direction = .left } });
            self.addBinding(allocator, m, keyFromString("Alt o"), .{ .move_tab = .{ .direction = .right } });

            self.addBinding(allocator, m, keyFromString("Alt h"), .{ .move_focus_or_tab = .{ .direction = .left } });
            self.addBinding(allocator, m, keyFromString("Alt Left"), .{ .move_focus_or_tab = .{ .direction = .left } });
            self.addBinding(allocator, m, keyFromString("Alt l"), .{ .move_focus_or_tab = .{ .direction = .right } });
            self.addBinding(allocator, m, keyFromString("Alt Right"), .{ .move_focus_or_tab = .{ .direction = .right } });
            self.addBinding(allocator, m, keyFromString("Alt j"), .{ .move_focus = .{ .direction = .down } });
            self.addBinding(allocator, m, keyFromString("Alt Down"), .{ .move_focus = .{ .direction = .down } });
            self.addBinding(allocator, m, keyFromString("Alt k"), .{ .move_focus = .{ .direction = .up } });
            self.addBinding(allocator, m, keyFromString("Alt Up"), .{ .move_focus = .{ .direction = .up } });

            self.addBinding(allocator, m, keyFromString("Alt ="), .{ .resize = .{ .resize = .increase, .direction = null } });
            self.addBinding(allocator, m, keyFromString("Alt +"), .{ .resize = .{ .resize = .increase, .direction = null } });
            self.addBinding(allocator, m, keyFromString("Alt -"), .{ .resize = .{ .resize = .decrease, .direction = null } });

            // `Ctrl ]` cycles the first status-bar line through
            // NORMAL -> CTRL (left menu expanded) -> ALT (right hints
            // expanded) -> NORMAL. Only the `]` key is used so common typing
            // keys stay untouched. (Terminals without the Kitty protocol
            // encode `Ctrl+=` as the same 0x1d byte, so that chord cycles too.)
            if (m == .normal) {
                self.addBinding(allocator, m, keyFromString("Ctrl ]"), .cycle_status_menu);
            }

            self.addBinding(allocator, m, keyFromString("Alt ["), .previous_swap_layout);
            self.addBinding(allocator, m, keyFromString("Alt ]"), .next_swap_layout);
            self.addBinding(allocator, m, keyFromString("Alt p"), .focus_next_pane);
            self.addBinding(allocator, m, keyFromString("Alt t"), .go_to_next_tab);
            self.addBinding(allocator, m, keyFromString("Alt Shift p"), .toggle_group_marking);

            // Ctrl+r enters RESIZE mode from every mode except RESIZE itself
            // (where it returns to NORMAL).
            if (m != .resize) self.addBinding(allocator, m, keyFromString("Ctrl r"), .{ .switch_to_mode = .{ .input_mode = .resize } });
        }

        // Ctrl+1..9 apply the matching built-in UI theme directly, using the
        // same list and numbering as the Ctrl+y picker. Terminals speaking
        // the Kitty keyboard protocol report these as real Ctrl+digit keys;
        // on legacy terminals Ctrl+1/9 arrive as bare digits and Ctrl+3/8 as
        // ESC/Backspace, so nothing is stolen from the pane there.
        const theme_digit_modes = modes ++ [_]InputMode{.theme};
        const theme_digit_keys = [_][]const u8{
            "Ctrl 1", "Ctrl 2", "Ctrl 3", "Ctrl 4", "Ctrl 5",
            "Ctrl 6", "Ctrl 7", "Ctrl 8", "Ctrl 9",
        };
        for (theme_digit_modes) |m| {
            for (theme_digit_keys, 0..) |key_str, i| {
                self.addBinding(allocator, m, keyFromString(key_str), .{ .set_ui_theme = .{ .index = i } });
            }
        }
        // Inside the picker, applying a theme with Ctrl+digit also closes the
        // menu — the same result as pressing the bare digit.
        for (theme_digit_keys) |key_str| {
            self.addBinding(allocator, .theme, keyFromString(key_str), .{ .switch_to_mode = .{ .input_mode = .normal } });
        }
    }

    /// Parse a key description string (eg "Ctrl g", "h", "Alt Left", "F1") into a KeyWithModifier.
    pub fn keyFromString(str: []const u8) KeyWithModifier {
        var modifiers = std.EnumSet(KeyModifier).empty;

        // Walk through space-separated tokens
        var it = std.mem.tokenizeScalar(u8, str, ' ');
        while (it.next()) |token| {
            if (std.mem.eql(u8, token, "Ctrl")) {
                modifiers.insert(.ctrl);
            } else if (std.mem.eql(u8, token, "Alt")) {
                modifiers.insert(.alt);
            } else if (std.mem.eql(u8, token, "Shift")) {
                modifiers.insert(.shift);
            } else if (std.mem.eql(u8, token, "Super")) {
                modifiers.insert(.super);
            } else {
                // Last non-modifier token is the key
                const bare = parseBareKey(token);
                return KeyWithModifier.initWithModifiers(bare, modifiers);
            }
        }
        // Should not reach here for valid key strings
        return KeyWithModifier.init(BareKey{ .char = 0 });
    }

    pub fn parseBareKey(token: []const u8) BareKey {
        if (std.mem.eql(u8, token, "Left")) return .left;
        if (std.mem.eql(u8, token, "Right")) return .right;
        if (std.mem.eql(u8, token, "Up")) return .up;
        if (std.mem.eql(u8, token, "Down")) return .down;
        if (std.mem.eql(u8, token, "Esc")) return .esc;
        if (std.mem.eql(u8, token, "Enter")) return .enter;
        if (std.mem.eql(u8, token, "Tab")) return .tab;
        if (std.mem.eql(u8, token, "Backspace")) return .backspace;
        if (std.mem.eql(u8, token, "Delete")) return .delete;
        if (std.mem.eql(u8, token, "Insert")) return .insert;
        if (std.mem.eql(u8, token, "Home")) return .home;
        if (std.mem.eql(u8, token, "End")) return .end;
        if (std.mem.eql(u8, token, "PageUp")) return .page_up;
        if (std.mem.eql(u8, token, "PageDown")) return .page_down;
        if (std.mem.eql(u8, token, "Space")) return .{ .char = ' ' };
        if (std.mem.eql(u8, token, "CapsLock")) return .caps_lock;
        if (std.mem.eql(u8, token, "ScrollLock")) return .scroll_lock;
        if (std.mem.eql(u8, token, "NumLock")) return .num_lock;
        if (std.mem.eql(u8, token, "PrintScreen")) return .print_screen;
        if (std.mem.eql(u8, token, "Pause")) return .pause;
        if (std.mem.eql(u8, token, "Menu")) return .menu;

        // Function keys F1-F12
        if (token.len >= 2 and token[0] == 'F') {
            const num = std.fmt.parseInt(u8, token[1..], 10) catch null;
            if (num) |n| {
                if (n >= 1 and n <= 12) return .{ .f = n };
            }
        }

        // Single character
        if (token.len == 1) {
            return .{ .char = token[0] };
        }

        // Multi-character key like "Shift" or unrecognized — fallback to first char
        return .{ .char = token[0] };
    }

    /// Keys a config file mentioned for a mode — bound or unbound. Used to
    /// keep auto-derived bindings (`autoPairCopyPaste`) from overriding or
    /// resurrecting anything the user wrote explicitly.
    pub const ExplicitKeys = std.AutoHashMap(InputMode, std.AutoHashMap(KeyWithModifier, void));

    /// Auto-pair COPY with PASTE: every mode that binds a `Copy` action also
    /// gets `Alt v` → `Paste`.
    ///
    /// With `copy_on_select false` the user selects text with the mouse and
    /// presses a key to copy it (`bind "Alt c" { Copy; }`); a paste key is
    /// wanted alongside it, so enabling `Copy` also enables `Paste` on `Alt v`
    /// in the same mode. `explicit` lists the keys the user's config already
    /// mentioned, which always win:
    ///   - `bind "Alt v" { Paste; }` keeps working (no duplicate),
    ///   - `bind "Alt v" { Unbind; }` really unbinds it (no resurrection),
    ///   - `bind "Alt v" { ... }` for any other action is never overwritten,
    /// and `Alt p` (FocusNextPane) is left untouched either way.
    ///
    /// `SCROLL` / `SEARCH` are read-only scrollback browsers, so `Alt v` there
    /// is bound to `SwitchToMode Normal; Paste` (in that order): pasting never
    /// happens *while* browsing — the menu closes first, then the clipboard is
    /// pasted into the pane like a normal-mode paste.
    pub fn autoPairCopyPaste(self: *Keybinds, allocator: std.mem.Allocator, explicit: ?*const ExplicitKeys) void {
        const paste_key = keyFromString("Alt v");
        const mode_count = @typeInfo(InputMode).@"enum".field_names.len;
        var needs_paste: [mode_count]bool = @splat(false);

        var mode_it = self.map.iterator();
        while (mode_it.next()) |mode_entry| {
            const mode = mode_entry.key_ptr.*;
            if (!modeSupportsPaste(mode)) continue;
            if (mode_entry.value_ptr.contains(paste_key)) continue;
            if (explicit) |ex| {
                if (ex.get(mode)) |keys| {
                    if (keys.contains(paste_key)) continue;
                }
            }
            var has_copy = false;
            var key_it = mode_entry.value_ptr.iterator();
            key_loop: while (key_it.next()) |kb_entry| {
                for (kb_entry.value_ptr.items) |act| {
                    if (act == .copy) {
                        has_copy = true;
                        break :key_loop;
                    }
                }
            }
            if (has_copy) needs_paste[@intFromEnum(mode)] = true;
        }

        // Add after the map iteration finishes: `addBinding` may mutate the
        // per-mode hash maps, which would invalidate their iterators.
        for (needs_paste, 0..) |needed, idx| {
            if (!needed) continue;
            const mode: InputMode = @enumFromInt(idx);
            // SCROLL/SEARCH: close the browse menu first, then paste. The
            // route thread runs the actions in order, so the mode switch lands
            // before the paste is delivered to the pane.
            if (pastePairingFor(mode) == .exit_then_paste) {
                self.addBinding(allocator, mode, paste_key, .{ .switch_to_mode = .{ .input_mode = .normal } });
            }
            self.addBinding(allocator, mode, paste_key, .paste_clipboard);
        }
    }

    /// Whether `autoPairCopyPaste` applies in `mode` and whether the paste must
    /// first leave the mode.
    ///
    /// `ENTER_SEARCH` is a text prompt: `Copy` is meaningless there and a
    /// synthesized paste would land in the search buffer, so it is skipped.
    /// `SCROLL` / `SEARCH` browse a pane's history and get the exit-then-paste
    /// variant; every other mode pastes in place.
    const PastePairing = enum { none, in_place, exit_then_paste };
    fn pastePairingFor(mode: InputMode) PastePairing {
        return switch (mode) {
            .enter_search => .none,
            .scroll, .search => .exit_then_paste,
            else => .in_place,
        };
    }

    /// Whether the Copy/Paste auto-pairing applies in `mode` at all.
    fn modeSupportsPaste(mode: InputMode) bool {
        return pastePairingFor(mode) != .none;
    }

    /// Add a single keybinding entry: mode × key → action.
    /// Compare two actions by their tag (discriminant) only.
    /// Used to skip duplicate bindings when merging config-file keybinds
    /// on top of defaults.
    fn actionsEqual(a: Action, b: Action) bool {
        return std.meta.activeTag(a) == std.meta.activeTag(b);
    }

    /// Remove every action bound to `mode` × `key` (used by the config-only
    /// `Unbind` action). Built-in defaults cannot be cleared wholesale
    /// (`clear-defaults` is unsupported), so this is the escape hatch for a
    /// default binding an application needs to receive itself.
    pub fn removeBinding(self: *Keybinds, allocator: std.mem.Allocator, mode: InputMode, key: KeyWithModifier) void {
        const mode_map = self.map.getPtr(mode) orelse return;
        if (mode_map.fetchRemove(key)) |kv| {
            var list = kv.value;
            list.deinit(allocator);
        }
    }

    pub fn addBinding(self: *Keybinds, allocator: std.mem.Allocator, mode: InputMode, key: KeyWithModifier, action: Action) void {
        // Ensure mode map exists
        if (!self.map.contains(mode)) {
            const mode_map = std.AutoHashMap(KeyWithModifier, std.ArrayList(Action)).init(allocator);
            self.map.put(mode, mode_map) catch return;
        }

        const mode_map = self.map.getPtr(mode).?;
        if (mode_map.getPtr(key)) |list| {
            // Skip duplicate actions — prevents config-file overrides from
            // creating duplicate entries when the user's config.kdl binds
            // the same key+action that already exists in the defaults.
            for (list.items) |existing| {
                if (actionsEqual(existing, action)) return;
            }
            list.append(allocator, action) catch {};
        } else {
            var list: std.ArrayList(Action) = .empty;
            list.append(allocator, action) catch {};
            mode_map.put(key, list) catch {};
        }
    }
};

// ---------------------------------------------------------------------------
// Default binding table (comptime)
// ---------------------------------------------------------------------------

const BindingEntry = struct {
    mode: InputMode,
    key_str: []const u8,
    action: Action,
};

fn buildDefaultBindingList() []const BindingEntry {
    return &[_]BindingEntry{
        // =====================================================================
        // locked mode
        // =====================================================================
        .{ .mode = .locked, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        // Every other key is forwarded to the pane. Quitting is not bound
        // here: it only lives in the SESSION menu (`q`) and in closing the
        // last pane/tab.

        // =====================================================================
        // resize mode
        // =====================================================================
        .{ .mode = .resize, .key_str = "Ctrl r", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .resize, .key_str = "h", .action = .{ .resize = .{ .resize = .increase, .direction = .left } } },
        .{ .mode = .resize, .key_str = "Left", .action = .{ .resize = .{ .resize = .increase, .direction = .left } } },
        .{ .mode = .resize, .key_str = "j", .action = .{ .resize = .{ .resize = .increase, .direction = .down } } },
        .{ .mode = .resize, .key_str = "Down", .action = .{ .resize = .{ .resize = .increase, .direction = .down } } },
        .{ .mode = .resize, .key_str = "k", .action = .{ .resize = .{ .resize = .increase, .direction = .up } } },
        .{ .mode = .resize, .key_str = "Up", .action = .{ .resize = .{ .resize = .increase, .direction = .up } } },
        .{ .mode = .resize, .key_str = "l", .action = .{ .resize = .{ .resize = .increase, .direction = .right } } },
        .{ .mode = .resize, .key_str = "Right", .action = .{ .resize = .{ .resize = .increase, .direction = .right } } },
        .{ .mode = .resize, .key_str = "H", .action = .{ .resize = .{ .resize = .decrease, .direction = .left } } },
        .{ .mode = .resize, .key_str = "J", .action = .{ .resize = .{ .resize = .decrease, .direction = .down } } },
        .{ .mode = .resize, .key_str = "K", .action = .{ .resize = .{ .resize = .decrease, .direction = .up } } },
        .{ .mode = .resize, .key_str = "L", .action = .{ .resize = .{ .resize = .decrease, .direction = .right } } },
        .{ .mode = .resize, .key_str = "=", .action = .{ .resize = .{ .resize = .increase, .direction = null } } },
        .{ .mode = .resize, .key_str = "+", .action = .{ .resize = .{ .resize = .increase, .direction = null } } },
        .{ .mode = .resize, .key_str = "-", .action = .{ .resize = .{ .resize = .decrease, .direction = null } } },

        // =====================================================================
        // pane mode
        // =====================================================================
        .{ .mode = .pane, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "h", .action = .{ .move_focus = .{ .direction = .left } } },
        .{ .mode = .pane, .key_str = "Left", .action = .{ .move_focus = .{ .direction = .left } } },
        .{ .mode = .pane, .key_str = "l", .action = .{ .move_focus = .{ .direction = .right } } },
        .{ .mode = .pane, .key_str = "Right", .action = .{ .move_focus = .{ .direction = .right } } },
        .{ .mode = .pane, .key_str = "j", .action = .{ .move_focus = .{ .direction = .down } } },
        .{ .mode = .pane, .key_str = "Down", .action = .{ .move_focus = .{ .direction = .down } } },
        .{ .mode = .pane, .key_str = "k", .action = .{ .move_focus = .{ .direction = .up } } },
        .{ .mode = .pane, .key_str = "Up", .action = .{ .move_focus = .{ .direction = .up } } },
        .{ .mode = .pane, .key_str = "[", .action = .focus_previous_in_stack },
        .{ .mode = .pane, .key_str = "]", .action = .focus_next_in_stack },
        .{ .mode = .pane, .key_str = "p", .action = .switch_focus },
        // `n` and `r` are the same: split the focused pane to its right.
        .{ .mode = .pane, .key_str = "n", .action = .{ .new_pane = .{ .direction = .right, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .pane, .key_str = "n", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "r", .action = .{ .new_pane = .{ .direction = .right, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .pane, .key_str = "r", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "d", .action = .{ .new_pane = .{ .direction = .down, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .pane, .key_str = "d", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "s", .action = .{ .new_pane = .{ .direction = .stacked, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .pane, .key_str = "s", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "x", .action = .close_focus },
        .{ .mode = .pane, .key_str = "t", .action = .{ .switch_to_mode = .{ .input_mode = .rename_pane } } },
        // `e` exports the focused pane's full content (scrollback + viewport)
        // to a file typed inline in the status bar. The first action enters the
        // existing rename-input mode; the second marks the prompt as an export
        // prompt and clears the prefilled pane title.
        .{ .mode = .pane, .key_str = "e", .action = .{ .switch_to_mode = .{ .input_mode = .rename_pane } } },
        .{ .mode = .pane, .key_str = "e", .action = .start_pane_export },
        .{ .mode = .pane, .key_str = "f", .action = .toggle_focus_fullscreen },
        // Fullscreen is a one-shot action too: return to the first-level menu
        // right after toggling (same shape as `b`).
        .{ .mode = .pane, .key_str = "f", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "b", .action = .toggle_pane_frames },
        // Toggling the border is a one-shot action like new-pane: leave the
        // PANE menu afterwards (both for the keypress and the status-bar click).
        .{ .mode = .pane, .key_str = "b", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "i", .action = .toggle_pane_pinned },

        // =====================================================================
        // move mode
        // =====================================================================
        .{ .mode = .move, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .move, .key_str = "n", .action = .{ .move_pane = .{ .direction = null } } },
        .{ .mode = .move, .key_str = "Tab", .action = .{ .move_pane = .{ .direction = null } } },
        .{ .mode = .move, .key_str = "p", .action = .move_pane_backwards },
        .{ .mode = .move, .key_str = "h", .action = .{ .move_pane = .{ .direction = .left } } },
        .{ .mode = .move, .key_str = "Left", .action = .{ .move_pane = .{ .direction = .left } } },
        .{ .mode = .move, .key_str = "j", .action = .{ .move_pane = .{ .direction = .down } } },
        .{ .mode = .move, .key_str = "Down", .action = .{ .move_pane = .{ .direction = .down } } },
        .{ .mode = .move, .key_str = "k", .action = .{ .move_pane = .{ .direction = .up } } },
        .{ .mode = .move, .key_str = "Up", .action = .{ .move_pane = .{ .direction = .up } } },
        .{ .mode = .move, .key_str = "l", .action = .{ .move_pane = .{ .direction = .right } } },
        .{ .mode = .move, .key_str = "Right", .action = .{ .move_pane = .{ .direction = .right } } },

        // =====================================================================
        // tab mode
        // =====================================================================
        .{ .mode = .tab, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .tab, .key_str = "t", .action = .{ .switch_to_mode = .{ .input_mode = .rename_tab } } },
        // SESSION menu: `t` edits the cosmetic session title (display name,
        // shown as `name: title`). The session name/id is never changed.
        .{ .mode = .session, .key_str = "t", .action = .{ .switch_to_mode = .{ .input_mode = .session_title } } },
        .{ .mode = .tab, .key_str = "h", .action = .go_to_previous_tab },
        .{ .mode = .tab, .key_str = "Left", .action = .go_to_previous_tab },
        .{ .mode = .tab, .key_str = "Up", .action = .go_to_previous_tab },
        .{ .mode = .tab, .key_str = "k", .action = .go_to_previous_tab },
        .{ .mode = .tab, .key_str = "l", .action = .go_to_next_tab },
        .{ .mode = .tab, .key_str = "Right", .action = .go_to_next_tab },
        .{ .mode = .tab, .key_str = "Down", .action = .go_to_next_tab },
        .{ .mode = .tab, .key_str = "j", .action = .go_to_next_tab },
        .{ .mode = .tab, .key_str = "n", .action = .{ .new_tab = .{
            .tiled_layout = null,
            .floating_layouts = &.{},
            .swap_tiled_layouts = null,
            .swap_floating_layouts = null,
            .tab_name = null,
            .should_change_focus_to_new_tab = true,
            .cwd = null,
            .initial_panes = null,
            .first_pane_unblock_condition = null,
        } } },
        .{ .mode = .tab, .key_str = "x", .action = .close_tab },
        .{ .mode = .tab, .key_str = "s", .action = .toggle_active_sync_tab },
        .{ .mode = .tab, .key_str = "b", .action = .break_pane },
        .{ .mode = .tab, .key_str = "]", .action = .break_pane_right },
        .{ .mode = .tab, .key_str = "[", .action = .break_pane_left },
        .{ .mode = .tab, .key_str = "1", .action = .{ .go_to_tab = .{ .index = 1 } } },
        .{ .mode = .tab, .key_str = "2", .action = .{ .go_to_tab = .{ .index = 2 } } },
        .{ .mode = .tab, .key_str = "3", .action = .{ .go_to_tab = .{ .index = 3 } } },
        .{ .mode = .tab, .key_str = "4", .action = .{ .go_to_tab = .{ .index = 4 } } },
        .{ .mode = .tab, .key_str = "5", .action = .{ .go_to_tab = .{ .index = 5 } } },
        .{ .mode = .tab, .key_str = "6", .action = .{ .go_to_tab = .{ .index = 6 } } },
        .{ .mode = .tab, .key_str = "7", .action = .{ .go_to_tab = .{ .index = 7 } } },
        .{ .mode = .tab, .key_str = "8", .action = .{ .go_to_tab = .{ .index = 8 } } },
        .{ .mode = .tab, .key_str = "9", .action = .{ .go_to_tab = .{ .index = 9 } } },
        .{ .mode = .tab, .key_str = "Tab", .action = .toggle_tab },

        // =====================================================================
        // scroll mode
        // =====================================================================
        .{ .mode = .scroll, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .scroll, .key_str = "s", .action = .{ .switch_to_mode = .{ .input_mode = .enter_search } } },
        .{ .mode = .scroll, .key_str = "Ctrl c", .action = .scroll_to_bottom },
        .{ .mode = .scroll, .key_str = "j", .action = .scroll_down },
        .{ .mode = .scroll, .key_str = "Down", .action = .scroll_down },
        .{ .mode = .scroll, .key_str = "k", .action = .scroll_up },
        .{ .mode = .scroll, .key_str = "Up", .action = .scroll_up },
        .{ .mode = .scroll, .key_str = "PageDown", .action = .page_scroll_down },
        .{ .mode = .scroll, .key_str = "Right", .action = .page_scroll_down },
        .{ .mode = .scroll, .key_str = "l", .action = .page_scroll_down },
        .{ .mode = .scroll, .key_str = "Ctrl b", .action = .page_scroll_up },
        .{ .mode = .scroll, .key_str = "PageUp", .action = .page_scroll_up },
        .{ .mode = .scroll, .key_str = "Left", .action = .page_scroll_up },
        .{ .mode = .scroll, .key_str = "h", .action = .page_scroll_up },
        .{ .mode = .scroll, .key_str = "d", .action = .half_page_scroll_down },
        .{ .mode = .scroll, .key_str = "u", .action = .half_page_scroll_up },
        .{ .mode = .scroll, .key_str = "v", .action = .{ .switch_to_mode = .{ .input_mode = .copy } } },

        // =====================================================================
        // copy mode
        // =====================================================================
        .{ .mode = .copy, .key_str = "j", .action = .copy_mode_move_down },
        .{ .mode = .copy, .key_str = "Down", .action = .copy_mode_move_down },
        .{ .mode = .copy, .key_str = "k", .action = .copy_mode_move_up },
        .{ .mode = .copy, .key_str = "Up", .action = .copy_mode_move_up },
        .{ .mode = .copy, .key_str = "h", .action = .copy_mode_move_left },
        .{ .mode = .copy, .key_str = "Left", .action = .copy_mode_move_left },
        .{ .mode = .copy, .key_str = "l", .action = .copy_mode_move_right },
        .{ .mode = .copy, .key_str = "Right", .action = .copy_mode_move_right },
        .{ .mode = .copy, .key_str = " ", .action = .copy_mode_toggle_select },
        .{ .mode = .copy, .key_str = "v", .action = .copy_mode_toggle_select },
        .{ .mode = .copy, .key_str = "y", .action = .copy_mode_yank },
        .{ .mode = .copy, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .copy, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .copy, .key_str = "Ctrl c", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },

        // =====================================================================
        // search mode
        // =====================================================================
        // Ctrl+s leaves SEARCH for the SCROLL menu instead of NORMAL: the view
        // stays exactly where the last match was found, so the user can press
        // `v` and yank from there. `Enter`/`Esc` still return to NORMAL.
        .{ .mode = .search, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .search, .key_str = "Ctrl c", .action = .scroll_to_bottom },
        .{ .mode = .search, .key_str = "j", .action = .scroll_down },
        .{ .mode = .search, .key_str = "Down", .action = .scroll_down },
        .{ .mode = .search, .key_str = "k", .action = .scroll_up },
        .{ .mode = .search, .key_str = "Up", .action = .scroll_up },
        .{ .mode = .search, .key_str = "PageDown", .action = .page_scroll_down },
        .{ .mode = .search, .key_str = "Right", .action = .page_scroll_down },
        .{ .mode = .search, .key_str = "l", .action = .page_scroll_down },
        .{ .mode = .search, .key_str = "Ctrl b", .action = .page_scroll_up },
        .{ .mode = .search, .key_str = "PageUp", .action = .page_scroll_up },
        .{ .mode = .search, .key_str = "Left", .action = .page_scroll_up },
        .{ .mode = .search, .key_str = "h", .action = .page_scroll_up },
        .{ .mode = .search, .key_str = "d", .action = .half_page_scroll_down },
        .{ .mode = .search, .key_str = "u", .action = .half_page_scroll_up },
        .{ .mode = .search, .key_str = "n", .action = .{ .search = .{ .direction = .down } } },
        .{ .mode = .search, .key_str = "p", .action = .{ .search = .{ .direction = .up } } },
        .{ .mode = .search, .key_str = "s", .action = .{ .switch_to_mode = .{ .input_mode = .enter_search } } },
        .{ .mode = .search, .key_str = "c", .action = .{ .search_toggle_option = .{ .option = .case_sensitivity } } },
        .{ .mode = .search, .key_str = "w", .action = .{ .search_toggle_option = .{ .option = .whole_word } } },
        .{ .mode = .search, .key_str = "r", .action = .{ .search_toggle_option = .{ .option = .regex } } },

        // =====================================================================
        // entersearch mode
        // =====================================================================
        .{ .mode = .enter_search, .key_str = "Ctrl c", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .enter_search, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .enter_search, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .search } } },
        .{ .mode = .enter_search, .key_str = "Backspace", .action = .rename_backspace },

        // =====================================================================
        // renametab mode
        // =====================================================================
        .{ .mode = .rename_tab, .key_str = "Ctrl c", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .rename_tab, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .rename_tab, .key_str = "Enter", .action = .confirm },
        .{ .mode = .rename_tab, .key_str = "Backspace", .action = .rename_backspace },

        // =====================================================================
        // renamepane mode
        // =====================================================================
        .{ .mode = .rename_pane, .key_str = "Ctrl c", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .session_title, .key_str = "Ctrl c", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .session_title, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .session_title, .key_str = "Enter", .action = .confirm },
        .{ .mode = .session_title, .key_str = "Backspace", .action = .rename_backspace },
        .{ .mode = .rename_pane, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .rename_pane, .key_str = "Enter", .action = .confirm },
        .{ .mode = .rename_pane, .key_str = "Backspace", .action = .rename_backspace },

        // =====================================================================
        // session mode
        // =====================================================================
        .{ .mode = .normal, .key_str = "Esc", .action = .escape },
        .{ .mode = .session, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .session, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        // Bare `d` detaches from the SESSION menu; `q` is the only key that
        // quits the whole session (besides closing the last pane/tab).
        .{ .mode = .session, .key_str = "d", .action = .detach },
        .{ .mode = .session, .key_str = "h", .action = .help },
        .{ .mode = .session, .key_str = "q", .action = .quit },

        // =====================================================================
        // tmux mode
        // =====================================================================
        .{ .mode = .tmux, .key_str = "[", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .tmux, .key_str = "Ctrl b", .action = .{ .write = .{
            .key_with_modifier = null,
            .bytes = &.{2},
            .is_kitty_keyboard_protocol = false,
        } } },
        // Mirror tmux: the prefix sends a literal Ctrl+b through to the pane
        // and leaves tmux mode (matches zeg's `Write 2; SwitchToMode Normal`).
        .{ .mode = .tmux, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .tmux, .key_str = "\"", .action = .{ .new_pane = .{ .direction = .down, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .tmux, .key_str = "%", .action = .{ .new_pane = .{ .direction = .right, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .tmux, .key_str = "z", .action = .toggle_focus_fullscreen },
        .{ .mode = .tmux, .key_str = ",", .action = .{ .switch_to_mode = .{ .input_mode = .rename_tab } } },
        .{ .mode = .tmux, .key_str = "c", .action = .{ .new_tab = .{
            .tiled_layout = null,
            .floating_layouts = &.{},
            .swap_tiled_layouts = null,
            .swap_floating_layouts = null,
            .tab_name = null,
            .should_change_focus_to_new_tab = true,
            .cwd = null,
            .initial_panes = null,
            .first_pane_unblock_condition = null,
        } } },
        .{ .mode = .tmux, .key_str = "p", .action = .go_to_previous_tab },
        .{ .mode = .tmux, .key_str = "n", .action = .go_to_next_tab },
        .{ .mode = .tmux, .key_str = "Left", .action = .{ .move_focus = .{ .direction = .left } } },
        .{ .mode = .tmux, .key_str = "Right", .action = .{ .move_focus = .{ .direction = .right } } },
        .{ .mode = .tmux, .key_str = "Down", .action = .{ .move_focus = .{ .direction = .down } } },
        .{ .mode = .tmux, .key_str = "Up", .action = .{ .move_focus = .{ .direction = .up } } },
        .{ .mode = .tmux, .key_str = "h", .action = .{ .move_focus = .{ .direction = .left } } },
        .{ .mode = .tmux, .key_str = "l", .action = .{ .move_focus = .{ .direction = .right } } },
        .{ .mode = .tmux, .key_str = "j", .action = .{ .move_focus = .{ .direction = .down } } },
        .{ .mode = .tmux, .key_str = "k", .action = .{ .move_focus = .{ .direction = .up } } },
        .{ .mode = .tmux, .key_str = "o", .action = .focus_next_pane },
        .{ .mode = .tmux, .key_str = "d", .action = .detach },
        .{ .mode = .tmux, .key_str = "x", .action = .close_focus },

        // =====================================================================
        // shared_except global bindings
        // =====================================================================
        // shared_except "locked" — available in all modes except locked.
        // Detach is the Ctrl+q double-tap gesture; Ctrl+x and Ctrl+d stay free
        // for the pane (editor exit / shell EOF).
        .{ .mode = .normal, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .resize, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .pane, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .tab, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .scroll, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .search, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .enter_search, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .rename_tab, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .rename_pane, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .session_title, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .session, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .move, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .prompt, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },
        .{ .mode = .tmux, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },

        // Ctrl+u toggles mouse reporting on the host terminal (native
        // selection/copy vs. zeg mouse control); reflected by the first-line
        // MOUSE tile.
        .{ .mode = .normal, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .resize, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .pane, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .tab, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .scroll, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .session, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .move, .key_str = "Ctrl u", .action = .toggle_mouse_mode },
        .{ .mode = .tmux, .key_str = "Ctrl u", .action = .toggle_mouse_mode },

        // Theme picker: Ctrl+y opens the built-in theme menu from any
        // non-locked mode; inside the menu digits select a theme. Esc/Ctrl+y/q
        // return to normal mode.
        .{ .mode = .normal, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .resize, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .pane, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .tab, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .scroll, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .session, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .move, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .theme } } },
        .{ .mode = .theme, .key_str = "Ctrl y", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .theme, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .theme, .key_str = "q", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        // Enter just closes the picker; the theme is only applied by 1-9.
        .{ .mode = .theme, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },

        // Alt-based global bindings (shared_except "locked")
        .{ .mode = .normal, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .resize, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .pane, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .tab, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .scroll, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .search, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .enter_search, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .rename_tab, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .rename_pane, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .session, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .move, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .prompt, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .tmux, .key_str = "Alt f", .action = .toggle_floating_panes },

        .{ .mode = .normal, .key_str = "Alt n", .action = .{ .new_pane = .{ .direction = null, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .resize, .key_str = "Alt n", .action = .{ .new_pane = .{ .direction = null, .pane_name = null, .start_suppressed = false } } },
        .{ .mode = .pane, .key_str = "Alt n", .action = .{ .new_pane = .{ .direction = null, .pane_name = null, .start_suppressed = false } } },
        // ... (omitting repetitive Alt-n for brevity — pattern is clear)

        // Mode switching shortcuts (shared_except)
        .{ .mode = .normal, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .resize, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .tab, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .scroll, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .search, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .enter_search, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .rename_tab, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .rename_pane, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .session, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .move, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .prompt, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .tmux, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },

        .{ .mode = .normal, .key_str = "Ctrl r", .action = .{ .switch_to_mode = .{ .input_mode = .resize } } },
        .{ .mode = .pane, .key_str = "Ctrl r", .action = .{ .switch_to_mode = .{ .input_mode = .resize } } },
        .{ .mode = .tab, .key_str = "Ctrl r", .action = .{ .switch_to_mode = .{ .input_mode = .resize } } },
        // ...

        // Ctrl+s opens the SCROLL menu (not the search prompt): the user can
        // browse the scrollback first and press `s` there to switch to the
        // search prompt (see the SCROLL defaults below).
        .{ .mode = .normal, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .pane, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .tab, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .session, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        // ...

        .{ .mode = .normal, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .resize, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .pane, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .tab, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .scroll, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .search, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .enter_search, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .rename_tab, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .rename_pane, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .move, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .prompt, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .tmux, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },

        .{ .mode = .normal, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .resize, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .pane, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .scroll, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .search, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .enter_search, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .rename_tab, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .rename_pane, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .session, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .move, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .prompt, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .tmux, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .normal, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .resize, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .pane, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .tab, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .scroll, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .search, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .enter_search, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .rename_tab, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .rename_pane, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .session, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .move, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .prompt, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .tmux, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },

        .{ .mode = .normal, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .resize, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .pane, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .tab, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .scroll, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .search, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .enter_search, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .rename_tab, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .rename_pane, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .session, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .prompt, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .tmux, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },

        .{ .mode = .normal, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .resize, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .pane, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .tab, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .scroll, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .search, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .enter_search, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .rename_tab, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .rename_pane, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .session, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .move, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
        .{ .mode = .prompt, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },

        // Note: shared_except "normal" "locked" — Enter and Esc → Normal mode
        .{ .mode = .resize, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .resize, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .pane, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .tab, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .tab, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .scroll, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .scroll, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .search, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .search, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .session, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .session, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .move, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .move, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .tmux, .key_str = "Enter", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },
        .{ .mode = .tmux, .key_str = "Esc", .action = .{ .switch_to_mode = .{ .input_mode = .normal } } },

        // copy mode shared bindings
        .{ .mode = .copy, .key_str = "Ctrl q", .action = .{ .switch_to_mode = .{ .input_mode = .locked } } },

        .{ .mode = .copy, .key_str = "Alt f", .action = .toggle_floating_panes },
        .{ .mode = .copy, .key_str = "Ctrl p", .action = .{ .switch_to_mode = .{ .input_mode = .pane } } },
        .{ .mode = .copy, .key_str = "Ctrl r", .action = .{ .switch_to_mode = .{ .input_mode = .resize } } },
        // Same as the primary modes: Ctrl+s lands in SCROLL, where `s` opens
        // the search prompt.
        .{ .mode = .copy, .key_str = "Ctrl s", .action = .{ .switch_to_mode = .{ .input_mode = .scroll } } },
        .{ .mode = .copy, .key_str = "Ctrl o", .action = .{ .switch_to_mode = .{ .input_mode = .session } } },
        .{ .mode = .copy, .key_str = "Ctrl t", .action = .{ .switch_to_mode = .{ .input_mode = .tab } } },
        .{ .mode = .copy, .key_str = "Alt Ctrl f", .action = .{ .new_floating_pane = .{
            .command = null, .pane_name = null, .coordinates = null,
            .near_current_pane = false, .tab_id = null,
        } } },
        .{ .mode = .copy, .key_str = "Ctrl h", .action = .{ .switch_to_mode = .{ .input_mode = .move } } },
        .{ .mode = .copy, .key_str = "Ctrl b", .action = .{ .switch_to_mode = .{ .input_mode = .tmux } } },
    };
}

test "zeg utils input keybinds Keybinds 构造" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    try std.testing.expectEqual(@as(usize, 0), kb.map.count());
}

test "zeg utils input keybinds clear 清除所有绑定" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);
    try std.testing.expect(kb.map.count() > 0);
    kb.clear();
    try std.testing.expectEqual(@as(usize, 0), kb.map.count());
}

test "zeg utils input keybinds clear 后lookup返回null" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);
    const key_h = KeyWithModifier.init(BareKey{ .char = 'h' });
    try std.testing.expect(kb.getActionsForKeyInMode(.pane, key_h) != null);
    kb.clear();
    try std.testing.expect(kb.getActionsForKeyInMode(.pane, key_h) == null);
}

test "zeg utils input keybinds populateDefaults" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const key_h = KeyWithModifier.init(BareKey{ .char = 'h' });
    const pane_actions = kb.getActionsForKeyInMode(.pane, key_h) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pane_actions.len > 0);
    try std.testing.expect(pane_actions[0] == .move_focus);
}

test "zeg utils input keybinds 共享全局绑定覆盖所有非锁定模式" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const K = Keybinds.keyFromString;
    const modes = [_]InputMode{
        .normal,      .resize,       .pane,        .tab,         .scroll,
        .search,      .enter_search, .rename_tab,  .rename_pane, .session,
        .session_title, .move,      .prompt,      .tmux,        .copy,
    };
    for (modes) |m| {
        const ctrl_f = kb.getActionsForKeyInMode(m, K("Ctrl f")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(ctrl_f[0] == .toggle_focus_fullscreen);
        const alt_h = kb.getActionsForKeyInMode(m, K("Alt h")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_h[0] == .move_focus_or_tab);
        const alt_j = kb.getActionsForKeyInMode(m, K("Alt j")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_j[0] == .move_focus);
        const alt_i = kb.getActionsForKeyInMode(m, K("Alt i")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_i[0] == .move_tab);
        const alt_n = kb.getActionsForKeyInMode(m, K("Alt n")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_n[0] == .new_pane);
        const alt_d = kb.getActionsForKeyInMode(m, K("Alt d")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_d[0] == .new_pane);
        try std.testing.expectEqual(@as(?data.Direction, .down), alt_d[0].new_pane.direction);
        const alt_r = kb.getActionsForKeyInMode(m, K("Alt r")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_r[0] == .new_pane);
        try std.testing.expectEqual(@as(?data.Direction, null), alt_r[0].new_pane.direction);
        const alt_s = kb.getActionsForKeyInMode(m, K("Alt s")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_s[0] == .new_pane);
        try std.testing.expectEqual(@as(?data.Direction, .stacked), alt_s[0].new_pane.direction);
        const alt_br = kb.getActionsForKeyInMode(m, K("Alt [")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_br[0] == .previous_swap_layout);
        const alt_p = kb.getActionsForKeyInMode(m, K("Alt p")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_p[0] == .focus_next_pane);
        const alt_t = kb.getActionsForKeyInMode(m, K("Alt t")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_t[0] == .go_to_next_tab);
        const alt_f = kb.getActionsForKeyInMode(m, K("Alt f")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_f[0] == .toggle_floating_panes);
        const alt_m = kb.getActionsForKeyInMode(m, K("Alt m")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_m[0] == .toggle_mouse_mode);
        // The first line renders this as `ALT + CTRL+f`, so clicking it must
        // inject Ctrl+Alt+f (new floating pane), not plain Ctrl+f (which is
        // the visibility toggle in most modes and page-down in scroll/search).
        const alt_ctrl_f = kb.getActionsForKeyInMode(m, K("Alt Ctrl f")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(alt_ctrl_f[0] == .new_floating_pane);
    }

    // Locked mode forwards everything to the terminal instead.
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Ctrl f")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Alt h")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Alt n")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Alt d")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Alt r")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Alt s")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Alt m")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Ctrl r")) == null);
}

test "zeg utils input keybinds Ctrl ] 循环状态栏菜单且不拦截 Alt ]" {
    var kb = Keybinds.init(std.testing.allocator);
    defer kb.deinit();
    kb.populateDefaults(std.testing.allocator);

    const K = Keybinds.keyFromString;
    // NORMAL: `Ctrl ]` cycles NORMAL -> CTRL -> ALT -> NORMAL.
    const cycle_actions = kb.getActionsForKeyInMode(.normal, K("Ctrl ]")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(cycle_actions.len == 1);
    try std.testing.expect(cycle_actions[0] == .cycle_status_menu);
    // `Ctrl ]` is not bound in the other modes (the byte is forwarded).
    for ([_]InputMode{ .resize, .pane, .tab, .scroll, .session, .tmux }) |mode| {
        try std.testing.expect(kb.getActionsForKeyInMode(mode, K("Ctrl ]")) == null);
    }

    // `Alt ]` is NOT intercepted anywhere: it keeps its default meaning.
    for ([_]InputMode{ .normal, .resize, .pane, .tab, .move, .scroll, .session, .tmux }) |mode| {
        const swap_actions = kb.getActionsForKeyInMode(mode, K("Alt ]")) orelse return error.TestUnexpectedResult;
        try std.testing.expect(swap_actions.len == 1);
        try std.testing.expect(swap_actions[0] == .next_swap_layout);
    }

    // The old `=`, `+` and `Shift =` spellings are no longer toggles: they
    // must keep their previous meanings so terminals/apps are not affected.
    for ([_]InputMode{ .normal, .resize, .pane, .tab, .move, .scroll }) |mode| {
        for ([_][]const u8{ "Alt =", "Alt +" }) |key_str| {
            const resize_actions = kb.getActionsForKeyInMode(mode, K(key_str)) orelse return error.TestUnexpectedResult;
            try std.testing.expect(resize_actions[0] == .resize);
            try std.testing.expectEqual(data.Resize.increase, resize_actions[0].resize.resize);
        }
    }
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Ctrl =")) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Ctrl +")) == null);

    // Locked mode forwards the cycle key to the terminal instead.
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, K("Ctrl ]")) == null);
}

test "zeg utils input keybinds theme Enter 关闭菜单不修改主题" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const enter = Keybinds.keyFromString("Enter");
    const theme_actions = kb.getActionsForKeyInMode(.theme, enter) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), theme_actions.len);
    try std.testing.expect(theme_actions[0] == .switch_to_mode);
    try std.testing.expectEqual(InputMode.normal, theme_actions[0].switch_to_mode.input_mode);

    // Digits are handled by the picker itself, not via keybinds.
    const digit = KeyWithModifier.init(BareKey{ .char = '1' });
    try std.testing.expect(kb.getActionsForKeyInMode(.theme, digit) == null);
}

test "zeg utils input keybinds Ctrl 1..9 切换内置主题" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const digit_keys = [_][]const u8{
        "Ctrl 1", "Ctrl 2", "Ctrl 3", "Ctrl 4", "Ctrl 5",
        "Ctrl 6", "Ctrl 7", "Ctrl 8", "Ctrl 9",
    };
    for (digit_keys, 0..) |key_str, index| {
        const key = Keybinds.keyFromString(key_str);

        // NORMAL (and every other non-locked mode) applies that theme.
        const normal_acts = kb.getActionsForKeyInMode(.normal, key) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), normal_acts.len);
        try std.testing.expect(normal_acts[0] == .set_ui_theme);
        try std.testing.expectEqual(index, normal_acts[0].set_ui_theme.index);

        const pane_acts = kb.getActionsForKeyInMode(.pane, key) orelse return error.TestUnexpectedResult;
        try std.testing.expect(pane_acts.len == 1 and pane_acts[0] == .set_ui_theme);
        try std.testing.expectEqual(index, pane_acts[0].set_ui_theme.index);

        // Inside the picker the shortcut also closes the menu, exactly like
        // pressing the bare digit (which the route thread handles itself).
        const theme_acts = kb.getActionsForKeyInMode(.theme, key) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 2), theme_acts.len);
        try std.testing.expect(theme_acts[0] == .set_ui_theme);
        try std.testing.expectEqual(index, theme_acts[0].set_ui_theme.index);
        try std.testing.expect(theme_acts[1] == .switch_to_mode);
        try std.testing.expectEqual(InputMode.normal, theme_acts[1].switch_to_mode.input_mode);

        // Locked mode forwards everything to the pane, theme shortcuts included.
        try std.testing.expect(kb.getActionsForKeyInMode(.locked, key) == null);
    }
}

test "zeg utils input keybinds Ctrl x unbound, Ctrl e explorer, Ctrl d passthrough" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // Ctrl+x is no longer a detach chord: editors such as nano receive it.
    const ctrl_x = Keybinds.keyFromString("Ctrl x");
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, ctrl_x) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.pane, ctrl_x) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.tmux, ctrl_x) == null);

    // Ctrl+e toggles the explorer (it no longer detaches).
    const ctrl_e = Keybinds.keyFromString("Ctrl e");
    const explorer = kb.getActionsForKeyInMode(.normal, ctrl_e) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), explorer.len);
    try std.testing.expect(explorer[0] == .toggle_explorer);

    const pane_explorer = kb.getActionsForKeyInMode(.pane, ctrl_e) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pane_explorer.len == 1 and pane_explorer[0] == .toggle_explorer);

    // Ctrl+d must reach the pane (EOF) instead of detaching.
    const ctrl_d = Keybinds.keyFromString("Ctrl d");
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, ctrl_d) == null);
}

test "zeg utils input keybinds pane b 切换边框后返回 NORMAL" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const border_actions = kb.getActionsForKeyInMode(.pane, Keybinds.keyFromString("b")) orelse return error.TestUnexpectedResult;
    // Toggle first, then leave the PANE menu — same shape as n/r/d/s.
    try std.testing.expectEqual(@as(usize, 2), border_actions.len);
    try std.testing.expect(border_actions[0] == .toggle_pane_frames);
    try std.testing.expect(border_actions[1] == .switch_to_mode);
    try std.testing.expectEqual(InputMode.normal, border_actions[1].switch_to_mode.input_mode);
}

test "zeg utils input keybinds pane f 全屏后返回 NORMAL" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const fullscreen_actions = kb.getActionsForKeyInMode(.pane, Keybinds.keyFromString("f")) orelse return error.TestUnexpectedResult;
    // Toggle first, then leave the PANE menu — same shape as n/r/d/s/b.
    try std.testing.expectEqual(@as(usize, 2), fullscreen_actions.len);
    try std.testing.expect(fullscreen_actions[0] == .toggle_focus_fullscreen);
    try std.testing.expect(fullscreen_actions[1] == .switch_to_mode);
    try std.testing.expectEqual(InputMode.normal, fullscreen_actions[1].switch_to_mode.input_mode);
}

test "zeg utils input keybinds NORMAL Esc 处理浮动窗格隐藏" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const esc = kb.getActionsForKeyInMode(.normal, Keybinds.keyFromString("Esc")) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), esc.len);
    try std.testing.expect(esc[0] == .escape);
}

test "zeg utils input keybinds session d detach、q quit，e x 不再 detach" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // SESSION menu: `d` detaches and `q` quits the whole session.
    const d = kb.getActionsForKeyInMode(.session, Keybinds.keyFromString("d")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), d.len);
    try std.testing.expect(d[0] == .detach);

    // The old bare `e` detach binding is gone from the SESSION menu.
    try std.testing.expect(kb.getActionsForKeyInMode(.session, Keybinds.keyFromString("e")) == null);

    const q = kb.getActionsForKeyInMode(.session, Keybinds.keyFromString("q")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), q.len);
    try std.testing.expect(q[0] == .quit);

    // `h` opens the transient Help floating pane (immediately before QUIT).
    const h = kb.getActionsForKeyInMode(.session, Keybinds.keyFromString("h")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), h.len);
    try std.testing.expect(h[0] == .help);

    // `x` no longer detaches from the SESSION menu (it closes panes/tabs in
    // their own modes and is forwarded to the pane here).
    try std.testing.expect(kb.getActionsForKeyInMode(.session, Keybinds.keyFromString("x")) == null);
}

test "zeg utils input keybinds Ctrl g 留给终端，Ctrl q 切换 lock" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // Ctrl+g is deliberately unbound so terminal apps can use it.
    const key_ctrl_g = Keybinds.keyFromString("Ctrl g");
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, key_ctrl_g) == null);
    try std.testing.expect(kb.getActionsForKeyInMode(.locked, key_ctrl_g) == null);

    // Ctrl+q now toggles lock: normal -> locked, locked -> normal.
    const key_ctrl_q = Keybinds.keyFromString("Ctrl q");
    const normal_q = kb.getActionsForKeyInMode(.normal, key_ctrl_q) orelse return error.TestUnexpectedResult;
    try std.testing.expect(normal_q[0] == .switch_to_mode);
    try std.testing.expectEqual(InputMode.locked, normal_q[0].switch_to_mode.input_mode);
    const locked_q = kb.getActionsForKeyInMode(.locked, key_ctrl_q) orelse return error.TestUnexpectedResult;
    try std.testing.expect(locked_q[0] == .switch_to_mode);
    try std.testing.expectEqual(InputMode.normal, locked_q[0].switch_to_mode.input_mode);
}

test "zeg utils input keybinds quit 仅 SESSION q，Ctrl Alt q/Ctrl Shift q 不再退出" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // No mode binds Ctrl+Alt+q or Ctrl+Shift+q to quit anymore.
    const alt_q = Keybinds.keyFromString("Ctrl Alt q");
    const shift_q = Keybinds.keyFromString("Ctrl Shift q");
    for ([_]InputMode{ .normal, .pane, .tab, .locked, .copy, .session, .theme }) |mode| {
        try std.testing.expect(kb.getActionsForKeyInMode(mode, alt_q) == null);
        try std.testing.expect(kb.getActionsForKeyInMode(mode, shift_q) == null);
    }

    // Quit remains available from the SESSION menu (`q`) and when the last
    // pane/tab closes (screen.zig); plain Ctrl+q is still the lock toggle.
    const session_q = kb.getActionsForKeyInMode(.session, Keybinds.keyFromString("q")) orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(session_q[0] == .quit);
    const lock_key = Keybinds.keyFromString("Ctrl q");
    const lock_acts = kb.getActionsForKeyInMode(.normal, lock_key) orelse return error.TestUnexpectedResult;
    try std.testing.expect(lock_acts[0] == .switch_to_mode);
}

test "zeg utils input keybinds autoPairCopyPaste 绑定 Copy 时自动配 Alt v Paste" {
    const allocator = std.testing.allocator;
    const K = Keybinds.keyFromString;

    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // No Copy binding yet: Alt v stays free, Alt p keeps FocusNextPane.
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Alt v")) == null);
    kb.autoPairCopyPaste(allocator, null);
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, K("Alt v")) == null);

    // Binding Copy (the `copy_on_select false` workflow) adds Paste on Alt v.
    kb.addBinding(allocator, .normal, K("Alt c"), .copy);
    kb.autoPairCopyPaste(allocator, null);
    const alt_v = kb.getActionsForKeyInMode(.normal, K("Alt v")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_v.len == 1 and alt_v[0] == .paste_clipboard);

    // FocusNextPane on Alt p is untouched.
    const alt_p = kb.getActionsForKeyInMode(.normal, K("Alt p")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_p.len == 1 and alt_p[0] == .focus_next_pane);

    // The pairing is scoped to the mode that binds Copy.
    try std.testing.expect(kb.getActionsForKeyInMode(.pane, K("Alt v")) == null);

    // Idempotent: running it again never duplicates the binding.
    kb.autoPairCopyPaste(allocator, null);
    const again = kb.getActionsForKeyInMode(.normal, K("Alt v")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(again.len == 1);
}

test "zeg utils input keybinds autoPairCopyPaste scroll/search 先退出再粘贴" {
    const allocator = std.testing.allocator;
    const K = Keybinds.keyFromString;

    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // The `copy_on_select false` workflow in the browsing modes.
    kb.addBinding(allocator, .scroll, K("Alt c"), .copy);
    kb.addBinding(allocator, .search, K("Alt c"), .copy);
    kb.autoPairCopyPaste(allocator, null);

    // SCROLL/SEARCH never paste in place: Alt+v first leaves the browse menu
    // (SwitchToMode Normal) and only then pastes — in that order.
    for ([_]InputMode{ .scroll, .search }) |mode| {
        const acts = kb.getActionsForKeyInMode(mode, K("Alt v")) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 2), acts.len);
        try std.testing.expect(acts[0] == .switch_to_mode);
        try std.testing.expect(acts[0].switch_to_mode.input_mode == .normal);
        try std.testing.expect(acts[1] == .paste_clipboard);
    }

    // NORMAL keeps the in-place paste (no mode switch).
    kb.addBinding(allocator, .normal, K("Alt c"), .copy);
    kb.autoPairCopyPaste(allocator, null);
    const normal_acts = kb.getActionsForKeyInMode(.normal, K("Alt v")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), normal_acts.len);
    try std.testing.expect(normal_acts[0] == .paste_clipboard);

    // ENTER_SEARCH is a text prompt: no synthesized paste at all.
    kb.addBinding(allocator, .enter_search, K("Alt c"), .copy);
    kb.autoPairCopyPaste(allocator, null);
    try std.testing.expect(kb.getActionsForKeyInMode(.enter_search, K("Alt v")) == null);
}

test "zeg utils input keybinds autoPairCopyPaste 显式 Alt v 绑定优先" {
    const allocator = std.testing.allocator;
    const K = Keybinds.keyFromString;

    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    // User picked a different key for Alt v themselves.
    kb.addBinding(allocator, .normal, K("Alt v"), .toggle_pane_frames);
    kb.addBinding(allocator, .normal, K("Alt c"), .copy);
    kb.autoPairCopyPaste(allocator, null);

    const alt_v = kb.getActionsForKeyInMode(.normal, K("Alt v")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(alt_v.len == 1 and alt_v[0] == .toggle_pane_frames);
}

test "zeg utils input keybinds JSON round-trip" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    var ctrl_mods = std.EnumSet(KeyModifier).empty;
    ctrl_mods.insert(.ctrl);
    const key_ctrl_p = KeyWithModifier.initWithModifiers(BareKey{ .char = 'p' }, ctrl_mods);

    const json_str = try std.json.Stringify.valueAlloc(allocator, key_ctrl_p, .{});
    defer allocator.free(json_str);

    const parsed = try std.json.parseFromSlice(KeyWithModifier, allocator, json_str, .{});
    defer parsed.deinit();

    const rt_actions = kb.getActionsForKeyInMode(.normal, parsed.value) orelse return error.TestUnexpectedResult;
    try std.testing.expect(rt_actions.len > 0);
    try std.testing.expect(rt_actions[0] == .switch_to_mode);
}

test "zeg utils input keybinds NORMAL Ctrl c 不拦截" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const ctrl_c = Keybinds.keyFromString("Ctrl c");
    // No NORMAL keybinding: the key falls through to the pane as ^C. The
    // other modes keep their own Ctrl+C actions (copy/scroll/rename exits).
    try std.testing.expect(kb.getActionsForKeyInMode(.normal, ctrl_c) == null);

    const fallback = kb.defaultActionForMode(.normal, ctrl_c, "\x03", .normal, false);
    try std.testing.expect(fallback == .write);
    try std.testing.expectEqualSlices(u8, "\x03", fallback.write.bytes);
    try std.testing.expect(!fallback.write.is_kitty_keyboard_protocol);
}

test "zeg utils input keybinds session t 进入标题输入并提交" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const K = Keybinds.keyFromString;
    const open = kb.getActionsForKeyInMode(.session, K("t")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), open.len);
    try std.testing.expect(open[0] == .switch_to_mode);
    try std.testing.expectEqual(InputMode.session_title, open[0].switch_to_mode.input_mode);

    // Enter commits, Esc returns to the SESSION menu, Ctrl+c abandons.
    const enter = kb.getActionsForKeyInMode(.session_title, K("Enter")) orelse return error.TestUnexpectedResult;
    try std.testing.expect(enter[0] == .confirm);
    const esc = kb.getActionsForKeyInMode(.session_title, K("Esc")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(InputMode.session, esc[0].switch_to_mode.input_mode);
    const ctrl_c = kb.getActionsForKeyInMode(.session_title, K("Ctrl c")) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(InputMode.normal, ctrl_c[0].switch_to_mode.input_mode);

    // Typed characters are not keybindings: they become title input bytes.
    try std.testing.expect(kb.getActionsForKeyInMode(.session_title, K("x")) == null);
    const typed = kb.defaultActionForMode(.session_title, null, "x", .normal, false);
    try std.testing.expect(typed == .session_title_input);
    try std.testing.expectEqualStrings("x", typed.session_title_input.input);

    // The session *name* is never touched by the title prompt.
    try std.testing.expect(kb.getActionsForKeyInMode(.session_title, K("Enter")).?.len == 1);
}

test "zeg utils input keybinds pane e 进入导出输入并标记导出" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    kb.populateDefaults(allocator);

    const e = KeyWithModifier.init(BareKey{ .char = 'e' });
    const bound = kb.getActionsForKeyInMode(.pane, e) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), bound.len);
    try std.testing.expect(bound[0] == .switch_to_mode);
    try std.testing.expectEqual(data.InputMode.rename_pane, bound[0].switch_to_mode.input_mode);
    try std.testing.expect(bound[1] == .start_pane_export);
}

test "zeg utils input keybinds 文本输入模式只接受可打印字符" {
    const allocator = std.testing.allocator;
    var kb = Keybinds.init(allocator);
    defer kb.deinit();
    const K = Keybinds.keyFromString;

    const plain = kb.defaultActionForMode(.rename_pane, K("a"), "a", .normal, false);
    try std.testing.expect(plain == .pane_name_input);
    try std.testing.expectEqualStrings("a", plain.pane_name_input.input);

    // Shift is allowed (uppercase / symbols).
    const shifted = kb.defaultActionForMode(.rename_pane, K("Shift a"), "A", .normal, false);
    try std.testing.expect(shifted == .pane_name_input);

    // Navigation keys, Tab, Escape, function keys and modifier shortcuts are
    // dropped instead of being inserted into the buffer.
    const rejected = [_][]const u8{
        "Left", "Right", "Up", "Down", "Tab", "Esc", "Home", "End",
        "Delete", "F1", "Ctrl a", "Alt a", "Ctrl Alt a",
    };
    for (rejected) |key_str| {
        const act = kb.defaultActionForMode(.rename_pane, K(key_str), "\x1b[A", .normal, false);
        try std.testing.expect(act == .no_op);
    }

    // Same rule for search and title prompts.
    try std.testing.expect(kb.defaultActionForMode(.enter_search, K("Enter"), "\r", .normal, false) == .no_op);
    const search = kb.defaultActionForMode(.enter_search, K("a"), "a", .normal, false);
    try std.testing.expect(search == .search_input);
    try std.testing.expect(kb.defaultActionForMode(.rename_tab, K("Left"), "\x1b[D", .normal, false) == .no_op);
    try std.testing.expect(kb.defaultActionForMode(.session_title, K("Tab"), "\t", .normal, false) == .no_op);

    // Normal mode still forwards arrows/Tab to the pane's program.
    const write = kb.defaultActionForMode(.normal, K("Left"), "\x1b[D", .normal, false);
    try std.testing.expect(write == .write);
}
