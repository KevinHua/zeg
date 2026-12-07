/// LayoutApplier — parse KDL layout documents and create tiled pane trees.
///
/// Supported format (zeg KDL layout subset), with **zeg's split
/// semantics**:
///
/// ```kdl
/// layout {
///     pane split_direction="vertical" {     // children side by side (columns)
///         pane command="nvim" name="editor"
///         pane split_direction="horizontal" { // children stacked (rows)
///             pane name="terminal"
///             pane name="shell"
///         }
///     }
/// }
/// ```
///
/// * `split_direction="vertical"`   → children side by side (columns)
/// * `split_direction="horizontal"` → children stacked top/bottom (rows)
/// * omitted                        → stacked rows (zeg's default)
///
/// The document is parsed into a tree first and that tree is installed in one
/// step (`TiledPaneGrid.adoptTree`). Building a nested layout by repeatedly
/// splitting the focused pane cannot express structures such as a 2x2 grid:
/// a split is always relative to one leaf, never to a whole region, so
/// `[[a b] [c d]]` would come out as four columns.
///
/// Multi-child containers are folded into binary splits; each child's share
/// comes from its `size="N%"` (percent only) or from an equal share of the
/// remaining space, and is stored as the BSP split ratio.
const std = @import("std");
const tab_mod = @import("../tab/mod.zig");
const Tab = tab_mod.Tab;
const tiled_panes_mod = @import("../panes/tiled_panes/mod.zig");
const PaneNode = tiled_panes_mod.PaneNode;
const SplitDirection = tiled_panes_mod.SplitDirection;
const TerminalPane = @import("../panes/terminal_pane.zig").TerminalPane;
const Pane = @import("../panes/pane.zig").Pane;
const kdl_parser = @import("kdl");
const Parser = kdl_parser.Parser;

/// Provides the ability to apply a layout to a tab, creating the pane tree.
pub const LayoutApplier = struct {
    tab: *Tab,
    /// Allocator used for the owned strings of this applier (spawn specs).
    allocator: std.mem.Allocator,
    next_pane_id: u32,
    /// Number of terminal panes created by the last `applyLayout` call.
    created_panes: u32 = 0,
    /// Layout panes that the caller must spawn PTYs for. Commands/cwds are
    /// owned by this applier (freed in `deinit`).
    spawn_specs: std.ArrayList(SpawnSpec) = .empty,

    pub const SpawnSpec = struct {
        pane_id: u32,
        command: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        /// Stable layout role (`role="editor"`), passed to the PTY as
        /// `ZEG_PANE_ROLE` and registered in the tab's role map.
        role: ?[]const u8 = null,
    };

    // -----------------------------------------------------------------------
    // Parsed KDL tree
    // -----------------------------------------------------------------------

    /// How a KDL node takes part in the tiled content area.
    const NodeKind = enum {
        /// `pane ...` — leaf, or container when it has children.
        pane,
        /// `layout { ... }` — transparent wrapper.
        layout,
        /// `tabs { ... }` — only the first `tab` is used.
        tabs,
        /// `tab ... { ... }` — transparent wrapper.
        tab,
        /// Bars, floating panes, swap layouts, templates, plugin panes: skipped.
        ignored,
    };

    const LayoutNode = struct {
        kind: NodeKind = .pane,
        /// `pane command="..."` (or a bare positional argument).
        command: ?[]u8 = null,
        /// `pane name="..."` — pane title.
        title: ?[]u8 = null,
        /// `pane cwd="..."`.
        cwd: ?[]u8 = null,
        /// `pane role="editor"` — stable target for file-open requests.
        role: ?[]u8 = null,
        /// `pane close_on_exit=true|false` — close the pane when its command
        /// exits. Default false: the pane is held with an exit notice.
        close_on_exit: bool = false,
        /// `size="40%"` — share of the parent container; null = flexible.
        size_percent: ?f64 = null,
        /// How this node arranges its children (only meaningful with children).
        split_direction: SplitDirection = .vertical,
        children: std.ArrayListUnmanaged(*LayoutNode) = .empty,
    };

    /// Layout sections that are not part of the supported content area.
    fn isIgnoredLayoutNode(name: []const u8) bool {
        const ignored = [_][]const u8{
            "floating_panes",
            "swap_tiled_layout",
            "swap_floating_layout",
            "swap_tiled_layouts",
            "swap_floating_layouts",
            "tab_template",
            "default_tab_template",
            "new_tab_template",
            "pane_template",
            "children",
            "tab-bar",
            "tab_bar",
            "status-bar",
            "status_bar",
        };
        for (ignored) |n| {
            if (std.mem.eql(u8, name, n)) return true;
        }
        return false;
    }

    fn classifyNode(name: []const u8) NodeKind {
        if (std.mem.eql(u8, name, "layout")) return .layout;
        if (std.mem.eql(u8, name, "tabs")) return .tabs;
        if (std.mem.eql(u8, name, "tab")) return .tab;
        if (std.mem.eql(u8, name, "pane")) return .pane;
        if (std.mem.eql(u8, name, "plugin")) return .ignored;
        return if (isIgnoredLayoutNode(name)) .ignored else .pane;
    }

    /// Decode a KDL value into an owned string. zig-kdl's `Property.val`
    /// keeps the surrounding quotes; strip them and unescape common sequences
    /// so `command="hz -c 'x'"` reaches the shell as intended.
    fn unquoteDup(allocator: std.mem.Allocator, raw: []const u8) ?[]u8 {
        const quoted = raw.len >= 2 and raw[0] == '"' and raw[raw.len - 1] == '"';
        const inner = if (quoted) raw[1 .. raw.len - 1] else raw;
        if (std.mem.indexOfScalar(u8, inner, '\\') == null) {
            return allocator.dupe(u8, inner) catch null;
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            if (inner[i] == '\\' and i + 1 < inner.len) {
                i += 1;
                const rep: u8 = switch (inner[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '\\' => '\\',
                    '"' => '"',
                    else => inner[i],
                };
                out.append(allocator, rep) catch {
                    out.deinit(allocator);
                    return null;
                };
            } else {
                out.append(allocator, inner[i]) catch {
                    out.deinit(allocator);
                    return null;
                };
            }
        }
        return out.toOwnedSlice(allocator) catch null;
    }

    /// Quote one argument for the `sh -c` command line used by pane spawns.
    fn quoteShellArg(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(allocator);
        try buf.append(allocator, '\'');
        for (value) |c| {
            if (c == '\'') {
                try buf.appendSlice(allocator, "'\\''");
            } else {
                try buf.append(allocator, c);
            }
        }
        try buf.append(allocator, '\'');
        return buf.toOwnedSlice(allocator);
    }

    /// If `command` is a bare `zeg file-tree ...` / `zeg ft ...` launcher,
    /// return the part starting at the subcommand. Only the bare launcher is
    /// matched: an explicit path (`./zeg`, `/opt/zeg`) is left untouched.
    fn fileTreeCommandTail(command: []const u8) ?[]const u8 {
        const trimmed = std.mem.trimStart(u8, command, " \t");
        if (!std.mem.startsWith(u8, trimmed, "zeg")) return null;
        var rest = trimmed[3..];
        if (rest.len == 0 or (rest[0] != ' ' and rest[0] != '\t')) return null;
        rest = std.mem.trimStart(u8, rest, " \t");
        const aliases = [_][]const u8{ "file-tree", "ft" };
        for (aliases) |alias| {
            if (!std.mem.startsWith(u8, rest, alias)) continue;
            const after = rest[alias.len..];
            if (after.len == 0 or after[0] == ' ' or after[0] == '\t') return rest;
        }
        return null;
    }

    fn hasNoQuitFlag(tail: []const u8) bool {
        var it = std.mem.tokenizeAny(u8, tail, " \t");
        while (it.next()) |token| {
            if (std.mem.eql(u8, token, "--no-quit")) return true;
        }
        return false;
    }

    /// Rewrite a bare `zeg file-tree ...` command to the executable that
    /// launched this session and add `--no-quit` so layout-created explorers
    /// stay for the lifetime of the zeg instance. `./zeg -l ide` works even
    /// when the launch directory is not in PATH, because the explorer command
    /// no longer relies on PATH lookup.
    fn rewriteFileTreeCommand(
        allocator: std.mem.Allocator,
        command: []const u8,
        exe_dir: ?[]const u8,
    ) ?[]u8 {
        const tail = fileTreeCommandTail(command) orelse return null;
        var exe_owned: ?[]u8 = null;
        defer if (exe_owned) |e| allocator.free(e);
        const exe: []const u8 = if (exe_dir) |dir| blk: {
            if (dir.len == 0) break :blk "zeg";
            exe_owned = std.fs.path.join(allocator, &.{ dir, "zeg" }) catch return null;
            break :blk exe_owned.?;
        } else "zeg";
        const quoted = quoteShellArg(allocator, exe) catch return null;
        defer allocator.free(quoted);
        if (hasNoQuitFlag(tail)) {
            return std.fmt.allocPrint(allocator, "{s} {s}", .{ quoted, tail }) catch null;
        }
        // Insert the flag right after the subcommand, before any args or shell
        // operators, so `zeg file-tree --root . && cmd` keeps it on file-tree.
        const sub_end = std.mem.indexOfAny(u8, tail, " \t") orelse tail.len;
        return std.fmt.allocPrint(allocator, "{s} {s} --no-quit{s}", .{
            quoted,
            tail[0..sub_end],
            tail[sub_end..],
        }) catch null;
    }

    /// Resolve a layout pane command for spawning. Bare `zeg file-tree`
    /// commands use the running executable and become persistent; everything
    /// else is copied as-is.
    fn spawnCommandAlloc(self: *LayoutApplier, command: []const u8) ?[]u8 {
        const exe_dir: ?[]const u8 = if (std.c.getenv("ZEG_EXE_PATH")) |dir_ptr|
            std.mem.span(dir_ptr)
        else
            null;
        if (rewriteFileTreeCommand(self.allocator, command, exe_dir)) |rewritten| {
            return rewritten;
        }
        return self.allocator.dupe(u8, command) catch null;
    }

    /// `size="40%"` → 40. Fixed sizes (`size=5`) are accepted but ignored, so
    /// those panes take an equal share of the remaining space.
    fn parseSizePercent(raw: []const u8) ?f64 {
        const trimmed = std.mem.trim(u8, raw, "\"");
        if (trimmed.len < 2 or trimmed[trimmed.len - 1] != '%') return null;
        const percent = std.fmt.parseFloat(f64, trimmed[0 .. trimmed.len - 1]) catch return null;
        if (!(percent > 0)) return null;
        return @min(percent, 100.0);
    }

    /// Boolean pane property (`true/false/1/0/yes/no/on/off`, optionally
    /// quoted). Unknown values keep the default.
    fn parseBool(raw: []const u8) ?bool {
        const value = std.mem.trim(u8, raw, " \t\"");
        if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1") or
            std.ascii.eqlIgnoreCase(value, "yes") or std.ascii.eqlIgnoreCase(value, "on")) return true;
        if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0") or
            std.ascii.eqlIgnoreCase(value, "no") or std.ascii.eqlIgnoreCase(value, "off")) return false;
        return null;
    }

    /// zeg's `split_direction` names the axis being split, not how the
    /// children are arranged: `"vertical"` = a vertical split line = children
    /// side by side, `"horizontal"` = a horizontal split line = children
    /// stacked. Anything unknown keeps the default (stacked rows).
    fn parseSplitDirection(raw: []const u8) SplitDirection {
        const value = std.mem.trim(u8, raw, "\"");
        if (std.ascii.eqlIgnoreCase(value, "vertical")) return .horizontal;
        if (std.ascii.eqlIgnoreCase(value, "horizontal")) return .vertical;
        return .vertical;
    }

    // -----------------------------------------------------------------------
    // Public API
    // -----------------------------------------------------------------------

    pub fn init(tab: *Tab, allocator: std.mem.Allocator, next_pane_id: u32) LayoutApplier {
        return .{
            .tab = tab,
            .allocator = allocator,
            .next_pane_id = next_pane_id,
        };
    }

    pub fn deinit(self: *LayoutApplier) void {
        for (self.spawn_specs.items) |spec| {
            if (spec.command) |c| self.allocator.free(c);
            if (spec.cwd) |c| self.allocator.free(c);
            if (spec.role) |r| self.allocator.free(r);
        }
        self.spawn_specs.deinit(self.allocator);
    }

    /// Apply a KDL layout to the tab, replacing its tiled pane tree.
    ///
    /// Nothing happens when the layout has no usable content panes, so a
    /// `layout {}` (or one containing only bars/plugins) keeps the tab's
    /// existing panes.
    pub fn applyLayout(self: *LayoutApplier, kdl_text: []const u8) !void {
        if (kdl_text.len == 0) return;
        self.created_panes = 0;

        const buffer = try self.allocator.dupeSentinel(u8, kdl_text, 0);
        defer self.allocator.free(buffer);

        var parser = Parser.init(buffer);
        const root = try parseTree(self, &parser);
        defer destroyLayoutNode(self.allocator, root);

        const tree = (try buildContentTree(self, root)) orelse return;
        self.tab.tiled_grid.adoptTree(tree);

        // The layout replaced the tab's panes: rebuild the stable role map.
        self.tab.clearRoles();
        for (self.spawn_specs.items) |spec| {
            if (spec.role) |role| self.tab.setRole(role, spec.pane_id);
        }
    }

    /// Find the spawn spec for a pane created by this applier.
    pub fn specFor(self: *const LayoutApplier, pane_id: u32) ?*const SpawnSpec {
        for (self.spawn_specs.items) |*s| {
            if (s.pane_id == pane_id) return s;
        }
        return null;
    }

    // -----------------------------------------------------------------------
    // KDL event stream → LayoutNode tree
    // -----------------------------------------------------------------------
    //
    // zig-kdl emits, per node: `.node` (header), then `.arg`/`.prop` (same
    // line), then either another `.node` (the next sibling/child) or
    // `.child_block_begin` when the node opens a `{ ... }` block. A node whose
    // header is followed by another `.node` therefore ended as a leaf; only
    // `.child_block_end` closes a block. `pending` tracks the header that has
    // not been classified yet.

    fn newNode(self: *LayoutApplier, kind: NodeKind) !*LayoutNode {
        const node = try self.allocator.create(LayoutNode);
        node.* = .{ .kind = kind };
        return node;
    }

    fn attach(self: *LayoutApplier, parent: *LayoutNode, child: *LayoutNode) !void {
        parent.children.append(self.allocator, child) catch |err| {
            destroyLayoutNode(self.allocator, child);
            return err;
        };
    }

    fn parseTree(self: *LayoutApplier, parser: *Parser) !*LayoutNode {
        const root = try self.newNode(.layout);
        errdefer destroyLayoutNode(self.allocator, root);

        var stack: std.ArrayListUnmanaged(*LayoutNode) = .empty;
        defer stack.deinit(self.allocator);
        try stack.append(self.allocator, root);

        var pending: ?*LayoutNode = null;
        while (true) {
            const event = parser.next() catch |err| {
                if (err == error.EndOfFile) break;
                return err;
            };
            switch (event) {
                .node => |val| {
                    // A still-pending header means the previous node had no
                    // child block: it is a complete leaf/sibling.
                    if (pending) |prev| {
                        pending = null;
                        try self.attach(stack.items[stack.items.len - 1], prev);
                    }
                    const kind = classifyNode(val.val);
                    pending = try self.newNode(kind);
                    // A `tabs` document is not wrapped in a `layout` node: its
                    // children attach to the document root instead.
                    if (kind == .tabs) {
                        try self.attach(root, pending.?);
                        try stack.append(self.allocator, pending.?);
                        pending = null;
                    }
                },
                .arg => |val| {
                    if (pending) |node| {
                        if (node.kind == .pane and node.command == null) {
                            node.command = unquoteDup(self.allocator, val.val);
                        }
                    }
                },
                .prop => |prop| {
                    const node = pending orelse continue;
                    if (node.kind == .ignored) continue;
                    if (std.mem.eql(u8, prop.key, "command")) {
                        if (node.command) |old| self.allocator.free(old);
                        node.command = unquoteDup(self.allocator, prop.val);
                    } else if (std.mem.eql(u8, prop.key, "name")) {
                        if (node.title) |old| self.allocator.free(old);
                        node.title = unquoteDup(self.allocator, prop.val);
                    } else if (std.mem.eql(u8, prop.key, "cwd")) {
                        if (node.cwd) |old| self.allocator.free(old);
                        node.cwd = unquoteDup(self.allocator, prop.val);
                    } else if (std.mem.eql(u8, prop.key, "role")) {
                        if (node.role) |old| self.allocator.free(old);
                        node.role = unquoteDup(self.allocator, prop.val);
                    } else if (std.mem.eql(u8, prop.key, "close_on_exit")) {
                        if (parseBool(prop.val)) |value| node.close_on_exit = value;
                    } else if (std.mem.eql(u8, prop.key, "size")) {
                        node.size_percent = parseSizePercent(prop.val);
                    } else if (std.mem.eql(u8, prop.key, "split_direction")) {
                        node.split_direction = parseSplitDirection(prop.val);
                    }
                },
                .child_block_begin => {
                    if (pending) |node| {
                        // The node becomes the current parent: attach it to the
                        // enclosing container first, then parse its children.
                        try self.attach(stack.items[stack.items.len - 1], node);
                        try stack.append(self.allocator, node);
                        pending = null;
                    }
                },
                .child_block_end => {
                    if (pending) |node| {
                        pending = null;
                        try self.attach(stack.items[stack.items.len - 1], node);
                    }
                    if (stack.items.len > 1) _ = stack.pop();
                },
                .invalid => return error.InvalidLayoutKdl,
                .eof => break,
            }
        }
        if (pending) |node| try self.attach(stack.items[stack.items.len - 1], node);
        return root;
    }

    fn destroyLayoutNode(allocator: std.mem.Allocator, node: *LayoutNode) void {
        for (node.children.items) |child| destroyLayoutNode(allocator, child);
        node.children.deinit(allocator);
        if (node.command) |s| allocator.free(s);
        if (node.title) |s| allocator.free(s);
        if (node.cwd) |s| allocator.free(s);
        if (node.role) |s| allocator.free(s);
        allocator.destroy(node);
    }

    // -----------------------------------------------------------------------
    // LayoutNode tree → BSP pane tree
    // -----------------------------------------------------------------------

    const Item = struct { node: *LayoutNode, weight: f64 };

    /// Build the tiled tree for the document root. Returns null when the
    /// document contains no content panes.
    fn buildContentTree(self: *LayoutApplier, root: *LayoutNode) !?*PaneNode {
        const group = contentGroup(root) orelse return null;
        return try self.buildGroup(group);
    }

    /// The node whose children are the tab's content panes.
    /// `layout { ... }` and `tab name="..." { ... }` are transparent; for a
    /// `tabs { tab; tab }` document only the first tab is used (zeg merges
    /// multi-tab layouts into the new session's first tab).
    fn contentGroup(root: *LayoutNode) ?*LayoutNode {
        if (root.kind == .tabs) {
            for (root.children.items) |child| {
                if (child.kind == .tab) return child;
            }
            return null;
        }
        return root;
    }

    fn buildGroup(self: *LayoutApplier, group: *LayoutNode) !?*PaneNode {
        const items = try self.collectItems(group);
        defer self.allocator.free(items);
        if (items.len == 0) return null;
        return try self.buildItems(items, group.split_direction);
    }

    /// Flatten one container level into its content items, splicing transparent
    /// `layout`/`tab` wrappers and skipping ignored sections. Weights come from
    /// `size="N%"`; panes without a size share the remaining space equally.
    fn collectItems(self: *LayoutApplier, group: *LayoutNode) ![]Item {
        var out: std.ArrayList(Item) = .empty;
        errdefer out.deinit(self.allocator);
        try self.appendChildren(&out, group);

        var explicit: f64 = 0;
        var flexible: usize = 0;
        for (out.items) |item| {
            if (item.node.size_percent) |p| explicit += p else flexible += 1;
        }
        const flex_weight: f64 = if (flexible == 0)
            0
        else
            @max((100.0 - explicit) / @as(f64, @floatFromInt(flexible)), 1.0);
        for (out.items) |*item| {
            item.weight = item.node.size_percent orelse flex_weight;
        }
        return out.toOwnedSlice(self.allocator);
    }

    fn appendChildren(self: *LayoutApplier, out: *std.ArrayList(Item), group: *LayoutNode) !void {
        for (group.children.items) |child| {
            switch (child.kind) {
                // Containers holding nothing but ignored sections (bar panes
                // with a plugin inside, empty wrappers) produce no panes and
                // must not turn into a terminal pane of their own.
                .pane => if (yieldsPanes(child)) try out.append(self.allocator, .{ .node = child, .weight = 0 }),
                .layout, .tab => try self.appendChildren(out, child),
                .tabs => {
                    if (contentGroup(child)) |tab| try self.appendChildren(out, tab);
                },
                .ignored => {},
            }
        }
    }

    /// Fold a container's children into binary splits along `direction`.
    /// Halving (with `ratio` = the left half's share) keeps every child's
    /// share proportional to its weight, at any child count.
    fn buildItems(self: *LayoutApplier, items: []const Item, direction: SplitDirection) anyerror!*PaneNode {
        if (items.len == 1) return (try self.buildNode(items[0].node)) orelse error.EmptyLayout;

        var total: f64 = 0;
        for (items) |item| total += item.weight;
        var split_at: usize = items.len / 2;
        if (split_at == 0) split_at = 1;
        var left_weight: f64 = 0;
        for (items[0..split_at]) |item| left_weight += item.weight;
        const ratio = if (total > 0) std.math.clamp(left_weight / total, 0.01, 0.99) else 0.5;

        const left = try self.buildItems(items[0..split_at], direction);
        errdefer destroyTree(self.tab.allocator, left);
        const right = try self.buildItems(items[split_at..], direction);
        errdefer destroyTree(self.tab.allocator, right);

        const node = try self.tab.allocator.create(PaneNode);
        node.* = PaneNode.init(self.tab.allocator);
        node.direction = direction;
        node.ratio = ratio;
        node.left = left;
        node.right = right;
        return node;
    }

    /// Build one layout node: a container recurses into its children, anything
    /// else becomes a terminal pane. Returns null for containers that only
    /// hold ignored sections.
    fn buildNode(self: *LayoutApplier, node: *LayoutNode) anyerror!?*PaneNode {
        if (node.children.items.len > 0) return try self.buildGroup(node);

        const alloc = self.tab.allocator;
        const pane_ptr = try alloc.create(TerminalPane);
        errdefer alloc.destroy(pane_ptr);

        const pane_id = self.next_pane_id;
        self.next_pane_id += 1;
        pane_ptr.* = try TerminalPane.init(alloc, pane_id, 80, 24);
        errdefer pane_ptr.deinit();

        if (node.title) |title| pane_ptr.setTitle(title);
        if (node.command != null) {
            // Command panes are held by default (close_on_exit=false, like
            // zellij): the exit notice stays visible until the user closes or
            // re-runs it. `close_on_exit=true` restores automatic closing.
            pane_ptr.is_command_pane = true;
            pane_ptr.close_on_exit = node.close_on_exit;
        }
        if (pane_ptr.title.len == 0) {
            if (std.fmt.allocPrint(alloc, "Pane #{d}", .{self.created_panes + 1})) |title| {
                defer alloc.free(title);
                pane_ptr.setTitle(title);
            } else |_| {}
        }

        self.created_panes += 1;
        const cmd = if (node.command) |c| self.spawnCommandAlloc(c) else null;
        const cwd = if (node.cwd) |c| self.allocator.dupe(u8, c) catch null else null;
        const role = if (node.role) |r| self.allocator.dupe(u8, r) catch null else null;
        self.spawn_specs.append(self.allocator, .{
            .pane_id = pane_id,
            .command = cmd,
            .cwd = cwd,
            .role = role,
        }) catch {
            if (cmd) |c| self.allocator.free(c);
            if (cwd) |c| self.allocator.free(c);
            if (role) |r| self.allocator.free(r);
        };

        const leaf = try alloc.create(PaneNode);
        leaf.* = PaneNode.init(alloc);
        leaf.pane = Pane{ .terminal = pane_ptr };
        return leaf;
    }
};

/// Free a partially built tree (nodes allocated by the grid's allocator).
fn destroyTree(allocator: std.mem.Allocator, node: *PaneNode) void {
    node.deinit();
    allocator.destroy(node);
}

/// Whether a layout subtree contributes at least one terminal pane.
fn yieldsPanes(node: *const LayoutApplier.LayoutNode) bool {
    switch (node.kind) {
        .ignored => return false,
        .pane => {
            if (node.children.items.len == 0) return true;
        },
        .layout, .tab, .tabs => {},
    }
    for (node.children.items) |child| {
        if (yieldsPanes(child)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const TiledPaneGrid = tiled_panes_mod.TiledPaneGrid;

const TestRect = struct { x: usize, y: usize, cols: usize, rows: usize };

/// Rendered rect of `pane_id` after `resizeAll` (BSP geometry from ratios).
fn rectOf(tab: *Tab, pane_id: u32) ?TestRect {
    var buf: [tiled_panes_mod.MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
    const count = tab.tiled_grid.collectPaneRects(&buf);
    for (buf[0..count]) |rect| {
        if (rect.pane.id() == pane_id) {
            return .{ .x = rect.x, .y = rect.y, .cols = rect.cols, .rows = rect.rows };
        }
    }
    return null;
}

fn expectRect(tab: *Tab, pane_id: u32, want: TestRect) !void {
    const got = rectOf(tab, pane_id) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(want.x, got.x);
    try std.testing.expectEqual(want.y, got.y);
    try std.testing.expectEqual(want.cols, got.cols);
    try std.testing.expectEqual(want.rows, got.rows);
}

fn applyTestLayout(tab: *Tab, kdl: []const u8) !u32 {
    var applier = LayoutApplier.init(tab, tab.allocator, 100);
    defer applier.deinit();
    try applier.applyLayout(kdl);
    tab.tiled_grid.resizeAll(100, 40);
    return applier.created_panes;
}

test "zeg server tab layout_applier LayoutApplier 创建" {
    _ = LayoutApplier;
}

test "zeg server tab layout_applier empty layout" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    var applier = LayoutApplier.init(&tab, alloc, 100);
    defer applier.deinit();
    try applier.applyLayout("layout {}\n");
    // Nothing to apply: the tab keeps its existing (empty) tree.
    try std.testing.expectEqual(@as(u32, 0), applier.created_panes);
    try std.testing.expect(tab.tiled_grid.root == null);
}

test "zeg server tab layout_applier single pane" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    var applier = LayoutApplier.init(&tab, alloc, 100);
    defer applier.deinit();
    try applier.applyLayout(
        \\layout {
        \\    pane command="htop"
        \\}
    );
    try std.testing.expectEqual(@as(u32, 1), applier.created_panes);
    const pane = tab.getPane(100) orelse return error.TestUnexpectedResult;
    try std.testing.expect(pane.is_command_pane);
    // close_on_exit defaults to false: the command pane is held on exit.
    try std.testing.expect(!pane.close_on_exit);
    tab.tiled_grid.resizeAll(100, 40);
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 100, .rows = 40 });
}

test "zeg server tab layout_applier role 映射" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="vertical" {
        \\        pane name="explorer" role="explorer"
        \\        pane name="editor" role="editor"
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 2), count);
    try std.testing.expectEqual(@as(?u32, 100), tab.paneIdForRole("explorer"));
    try std.testing.expectEqual(@as(?u32, 101), tab.paneIdForRole("editor"));
    try std.testing.expectEqualStrings("editor", tab.roleForPane(101).?);
    try std.testing.expect(tab.paneIdForRole("missing") == null);

    // A new layout replaces the role map.
    _ = try applyTestLayout(&tab,
        \\layout {
        \\    pane name="shell"
        \\}
    );
    try std.testing.expect(tab.paneIdForRole("editor") == null);
}

test "zeg server tab layout_applier newStackedPaneAt 使用 role 目标" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    _ = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="vertical" {
        \\        pane name="explorer" role="explorer"
        \\        pane name="editor" role="editor"
        \\    }
        \\}
    );
    const editor_id = tab.paneIdForRole("editor").?;
    const new_pane = try alloc.create(TerminalPane);
    new_pane.* = try TerminalPane.init(alloc, 200, 80, 40);
    try tab.newStackedPaneAt(editor_id, new_pane);

    try std.testing.expectEqual(@as(usize, 3), tab.totalPaneCount());
    try std.testing.expectEqual(@as(?u32, 200), tab.tiled_grid.focused_pane_id);
    const node = tab.tiled_grid.root.?.findById(editor_id).?;
    try std.testing.expectEqual(@as(usize, 1), node.stack.?.items.len);
    try std.testing.expectEqual(editor_id, node.stack.?.items[0].id());
    try std.testing.expectEqual(@as(?u32, editor_id), tab.paneIdForRole("editor"));
}

test "zeg server tab layout_applier close_on_exit 默认保留、显式关闭" {
    const alloc = std.testing.allocator;

    // Explicit false: hold the command pane after it exits.
    {
        var tab = try Tab.init(alloc, 1, 0, "test");
        defer tab.deinit();
        _ = try applyTestLayout(&tab,
            \\layout {
            \\    pane command="htop" close_on_exit=false
            \\}
        );
        const pane = tab.getPane(100) orelse return error.TestUnexpectedResult;
        try std.testing.expect(pane.is_command_pane);
        try std.testing.expect(!pane.close_on_exit);
    }

    // Explicit true: close the pane when its command exits.
    {
        var tab = try Tab.init(alloc, 1, 0, "test");
        defer tab.deinit();
        _ = try applyTestLayout(&tab,
            \\layout {
            \\    pane command="htop" close_on_exit=true
            \\}
        );
        const pane = tab.getPane(100) orelse return error.TestUnexpectedResult;
        try std.testing.expect(pane.is_command_pane);
        try std.testing.expect(pane.close_on_exit);
    }
}

test "zeg server tab layout_applier split_direction 语义：vertical 左右、horizontal 上下" {
    const alloc = std.testing.allocator;

    // "vertical" = vertical split line → children side by side.
    {
        var tab = try Tab.init(alloc, 1, 0, "test");
        defer tab.deinit();
        const count = try applyTestLayout(&tab,
            \\layout {
            \\    pane split_direction="vertical" {
            \\        pane name="a"
            \\        pane name="b"
            \\    }
            \\}
        );
        try std.testing.expectEqual(@as(u32, 2), count);
        try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 50, .rows = 40 });
        try expectRect(&tab, 101, .{ .x = 50, .y = 0, .cols = 50, .rows = 40 });
    }

    // "horizontal" = horizontal split line → children stacked.
    {
        var tab = try Tab.init(alloc, 1, 0, "test");
        defer tab.deinit();
        _ = try applyTestLayout(&tab,
            \\layout {
            \\    pane split_direction="horizontal" {
            \\        pane name="a"
            \\        pane name="b"
            \\    }
            \\}
        );
        try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 100, .rows = 20 });
        try expectRect(&tab, 101, .{ .x = 0, .y = 20, .cols = 100, .rows = 20 });
    }

    // No split_direction: zeg's default stacks the children.
    {
        var tab = try Tab.init(alloc, 1, 0, "test");
        defer tab.deinit();
        _ = try applyTestLayout(&tab,
            \\layout {
            \\    pane name="a"
            \\    pane name="b"
            \\}
        );
        try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 100, .rows = 20 });
        try expectRect(&tab, 101, .{ .x = 0, .y = 20, .cols = 100, .rows = 20 });
    }
}

test "zeg server tab layout_applier 嵌套容器按区域切分（2x2 网格）" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="horizontal" {
        \\        pane split_direction="vertical" {
        \\            pane name="top-left"
        \\            pane name="top-right"
        \\        }
        \\        pane split_direction="vertical" {
        \\            pane name="bottom-left"
        \\            pane name="bottom-right"
        \\        }
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 4), count);
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 50, .rows = 20 });
    try expectRect(&tab, 101, .{ .x = 50, .y = 0, .cols = 50, .rows = 20 });
    try expectRect(&tab, 102, .{ .x = 0, .y = 20, .cols = 50, .rows = 20 });
    try expectRect(&tab, 103, .{ .x = 50, .y = 20, .cols = 50, .rows = 20 });
}

test "zeg server tab layout_applier 主窗格 + 下方三列（dashboard）" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="horizontal" {
        \\        pane name="main" size="50%"
        \\        pane split_direction="vertical" {
        \\            pane name="left"
        \\            pane name="center"
        \\            pane name="right"
        \\        }
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 4), count);
    // main takes the top half, the three columns share the bottom half.
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 100, .rows = 20 });
    try expectRect(&tab, 101, .{ .x = 0, .y = 20, .cols = 33, .rows = 20 });
    try expectRect(&tab, 102, .{ .x = 33, .y = 20, .cols = 34, .rows = 20 });
    try expectRect(&tab, 103, .{ .x = 67, .y = 20, .cols = 33, .rows = 20 });
}

test "zeg server tab layout_applier 左侧主窗格 + 右侧上下（ide）" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="vertical" {
        \\        pane name="editor" size="60%"
        \\        pane split_direction="horizontal" {
        \\            pane name="terminal"
        \\            pane name="shell"
        \\        }
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 3), count);
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 60, .rows = 40 });
    try expectRect(&tab, 101, .{ .x = 60, .y = 0, .cols = 40, .rows = 20 });
    try expectRect(&tab, 102, .{ .x = 60, .y = 20, .cols = 40, .rows = 20 });
}

test "zeg server tab layout_applier nested layout with no args" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    var applier = LayoutApplier.init(&tab, alloc, 100);
    defer applier.deinit();
    try applier.applyLayout(
        \\layout {
        \\    pane {
        \\        pane command="top"
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 1), applier.created_panes);
    try std.testing.expectEqualStrings("top", applier.spawn_specs.items[0].command.?);
}

test "zeg server tab layout_applier multiple sibling panes" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="vertical" {
        \\        pane name="a"
        \\        pane name="b"
        \\        pane name="c"
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 3), count);
    // Three equal columns, left to right (rounding goes to the earlier split).
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 33, .rows = 40 });
    try expectRect(&tab, 101, .{ .x = 33, .y = 0, .cols = 34, .rows = 40 });
    try expectRect(&tab, 102, .{ .x = 67, .y = 0, .cols = 33, .rows = 40 });
}

test "zeg server tab layout_applier two container siblings" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="horizontal" {
        \\        pane split_direction="vertical" {
        \\            pane name="a"
        \\            pane name="b"
        \\        }
        \\        pane split_direction="vertical" {
        \\            pane name="c"
        \\            pane name="d"
        \\        }
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 4), count);
    try expectRect(&tab, 102, .{ .x = 0, .y = 20, .cols = 50, .rows = 20 });
    try expectRect(&tab, 103, .{ .x = 50, .y = 20, .cols = 50, .rows = 20 });
}

test "zeg server tab layout_applier 插件窗格与模板被跳过（上游 strider 结构）" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    // Mirrors upstream assets/layouts/strider.kdl: bar panes wrap a plugin,
    // the content container holds a 20% plugin pane plus one terminal pane.
    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane size=1 borderless=true {
        \\        plugin location="tab-bar"
        \\    }
        \\    pane split_direction="Vertical" {
        \\        pane size="20%" {
        \\            plugin location="strider"
        \\        }
        \\        pane name="shell"
        \\    }
        \\    pane size=2 borderless=true {
        \\        plugin location="status-bar"
        \\    }
        \\}
    );
    // Only the terminal pane is left; it takes the whole content area.
    try std.testing.expectEqual(@as(u32, 1), count);
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 100, .rows = 40 });
}

test "zeg server tab layout_applier 忽略 tab-bar/status-bar/floating" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    var applier = LayoutApplier.init(&tab, alloc, 100);
    defer applier.deinit();
    try applier.applyLayout(
        \\layout {
        \\    pane size=1 borderless=true {
        \\        plugin location="zeg:tab-bar"
        \\    }
        \\    pane split_direction="vertical" {
        \\        pane command="htop" name="left"
        \\        pane name="right"
        \\    }
        \\    pane size=1 borderless=true {
        \\        plugin location="zeg:status-bar"
        \\    }
        \\    floating_panes {
        \\        pane command="top"
        \\    }
        \\}
    );

    // Only the two content panes are created; bars, floating and other
    // unsupported sections are ignored (chrome is always built-in).
    try std.testing.expectEqual(@as(u32, 2), applier.created_panes);
    try std.testing.expectEqual(@as(usize, 2), applier.spawn_specs.items.len);
    try std.testing.expectEqualStrings("htop", applier.spawn_specs.items[0].command.?);
    try std.testing.expect(applier.spawn_specs.items[1].command == null);
    tab.tiled_grid.resizeAll(100, 40);
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 50, .rows = 40 });
    try expectRect(&tab, 101, .{ .x = 50, .y = 0, .cols = 50, .rows = 40 });
}

test "zeg server tab layout_applier 内置预设几何" {
    const utils = @import("utils");
    const alloc = std.testing.allocator;

    // Rects are in pre-order (= pane id order), on a 100x40 tab.
    const Case = struct { name: []const u8, rects: []const TestRect };
    const cases = [_]Case{
        // One full-area shell.
        .{ .name = "default", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 100, .rows = 40 },
        } },
        // explorer | (editor / terminal+shell)
        .{ .name = "ide", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 20, .rows = 40 },
            .{ .x = 20, .y = 0, .cols = 80, .rows = 26 },
            .{ .x = 20, .y = 26, .cols = 40, .rows = 14 },
            .{ .x = 60, .y = 26, .cols = 40, .rows = 14 },
        } },
        // editor on top (70%), terminal below.
        .{ .name = "ide-bottom", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 100, .rows = 28 },
            .{ .x = 0, .y = 28, .cols = 100, .rows = 12 },
        } },
        // VS Code style: explorer (20%) | editor (70%) / terminal.
        .{ .name = "vscode", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 20, .rows = 40 },
            .{ .x = 20, .y = 0, .cols = 80, .rows = 28 },
            .{ .x = 20, .y = 28, .cols = 80, .rows = 12 },
        } },
        // Three side-by-side columns.
        .{ .name = "columns", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 33, .rows = 40 },
            .{ .x = 33, .y = 0, .cols = 34, .rows = 40 },
            .{ .x = 67, .y = 0, .cols = 33, .rows = 40 },
        } },
        // 2x2 grid: two rows, two columns each.
        .{ .name = "quad", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 50, .rows = 20 },
            .{ .x = 50, .y = 0, .cols = 50, .rows = 20 },
            .{ .x = 0, .y = 20, .cols = 50, .rows = 20 },
            .{ .x = 50, .y = 20, .cols = 50, .rows = 20 },
        } },
        // Editor on top (50%), explorer + two columns below.
        .{ .name = "dashboard", .rects = &.{
            .{ .x = 0, .y = 0, .cols = 100, .rows = 20 },
            .{ .x = 0, .y = 20, .cols = 33, .rows = 20 },
            .{ .x = 33, .y = 20, .cols = 34, .rows = 20 },
            .{ .x = 67, .y = 20, .cols = 33, .rows = 20 },
        } },
    };

    for (cases) |case| {
        const preset = utils.layout_presets.find(case.name).?;
        var tab = try Tab.init(alloc, 1, 0, case.name);
        defer tab.deinit();
        const count = try applyTestLayout(&tab, preset.kdl);
        try std.testing.expectEqual(preset.pane_count, count);

        var rects: [tiled_panes_mod.MAX_PANES_PER_TAB]TiledPaneGrid.PaneRect = undefined;
        const rect_count = tab.tiled_grid.collectPaneRects(&rects);
        try std.testing.expectEqual(case.rects.len, rect_count);
        for (case.rects, 0..) |want, i| {
            try std.testing.expectEqual(want.x, rects[i].x);
            try std.testing.expectEqual(want.y, rects[i].y);
            try std.testing.expectEqual(want.cols, rects[i].cols);
            try std.testing.expectEqual(want.rows, rects[i].rows);
        }
    }
}

test "zeg server tab layout_applier 应用布局替换默认窗格树" {
    const alloc = std.testing.allocator;
    var tab = try Tab.init(alloc, 1, 0, "test");
    defer tab.deinit();

    // Simulate `newTabWithPane`: a single pane as the tab's initial content.
    const initial = try alloc.create(TerminalPane);
    initial.* = try TerminalPane.init(alloc, 1, 80, 40);
    try tab.newPane(initial, null);
    try std.testing.expect(tab.tiled_grid.getPane(1) != null);

    const count = try applyTestLayout(&tab,
        \\layout {
        \\    pane split_direction="vertical" {
        \\        pane name="a"
        \\        pane name="b"
        \\    }
        \\}
    );
    try std.testing.expectEqual(@as(u32, 2), count);
    // The old tree (and the default pane) is gone; the layout tree is in place.
    try std.testing.expect(tab.tiled_grid.getPane(1) == null);
    try std.testing.expect(tab.tiled_grid.getPane(100) != null);
    try std.testing.expect(tab.tiled_grid.getPane(101) != null);
    try expectRect(&tab, 100, .{ .x = 0, .y = 0, .cols = 50, .rows = 40 });
    try expectRect(&tab, 101, .{ .x = 50, .y = 0, .cols = 50, .rows = 40 });
    // Focus goes to the first pane in reading order.
    try std.testing.expectEqual(@as(?u32, 100), tab.tiled_grid.focused_pane_id);
}

test "zeg server tab layout_applier file-tree 命令使用当前 zeg" {
    const alloc = std.testing.allocator;

    // Bare `zeg file-tree` / `zeg ft` is rewritten to the absolute executable,
    // so `./zeg -l ide` does not depend on the launch directory being in PATH.
    const ide = LayoutApplier.rewriteFileTreeCommand(
        alloc,
        "zeg file-tree --root . --target-role editor",
        "/opt/zeg bin",
    ) orelse return error.TestUnexpectedResult;
    defer alloc.free(ide);
    try std.testing.expectEqualStrings(
        "'/opt/zeg bin/zeg' file-tree --no-quit --root . --target-role editor",
        ide,
    );

    const alias = LayoutApplier.rewriteFileTreeCommand(alloc, "zeg ft --root /tmp", "/opt/zeg") orelse
        return error.TestUnexpectedResult;
    defer alloc.free(alias);
    try std.testing.expectEqualStrings("'/opt/zeg/zeg' ft --no-quit --root /tmp", alias);

    // A quote in the executable directory stays shell-safe.
    const quoted = LayoutApplier.rewriteFileTreeCommand(alloc, "zeg file-tree", "/tmp/a'b") orelse
        return error.TestUnexpectedResult;
    defer alloc.free(quoted);
    try std.testing.expectEqualStrings("'/tmp/a'\\''b/zeg' file-tree --no-quit", quoted);
}

test "zeg server tab layout_applier file-tree 持久化标志不重复且无 exe_dir 时保留 PATH" {
    const alloc = std.testing.allocator;

    const already = LayoutApplier.rewriteFileTreeCommand(
        alloc,
        "zeg file-tree --root . --no-quit",
        "/opt/zeg",
    ) orelse return error.TestUnexpectedResult;
    defer alloc.free(already);
    // An explicitly present flag is left where the user wrote it.
    try std.testing.expectEqualStrings(
        "'/opt/zeg/zeg' file-tree --root . --no-quit",
        already,
    );

    const pathless = LayoutApplier.rewriteFileTreeCommand(
        alloc,
        "zeg file-tree --root .",
        null,
    ) orelse return error.TestUnexpectedResult;
    defer alloc.free(pathless);
    try std.testing.expectEqualStrings("'zeg' file-tree --no-quit --root .", pathless);
}

test "zeg server tab layout_applier 非 file-tree 命令保持原样" {
    const alloc = std.testing.allocator;
    const untouched = [_][]const u8{
        "zeg edit src/main.zig",
        "zegger file-tree",
        "./zeg file-tree",
        "/opt/zeg file-tree",
        "vim",
    };
    for (untouched) |cmd| {
        try std.testing.expect(LayoutApplier.fileTreeCommandTail(cmd) == null);
        try std.testing.expect(LayoutApplier.rewriteFileTreeCommand(alloc, cmd, "/opt/zeg") == null);
    }
}
