/// KDL parser using zig-kdl (https://codeberg.org/desttinghim/zig-kdl).
///
/// Wraps zig-kdl's streaming parser into a simple owned AST suitable for
/// Zeg's config.kdl and layout files.
///
/// All parsed data is arena-allocated.  Call `KdlNode.deinit()` on each
/// returned node to free everything, or use a sub-allocator and free at once.

const std = @import("std");
const zkdl = @import("kdl");

// ---------------------------------------------------------------------------
// KdlValue
// ---------------------------------------------------------------------------

pub const KdlValue = union(enum) {
    string: []const u8,
    boolean: bool,
    integer: i64,
    float: f64,
};

// ---------------------------------------------------------------------------
// KdlProperty
// ---------------------------------------------------------------------------

pub const KdlProperty = struct {
    name: []const u8,
    value: KdlValue,
};

// ---------------------------------------------------------------------------
// KdlNode
// ---------------------------------------------------------------------------

pub const KdlNode = struct {
    name: []const u8,
    arguments: []const KdlValue,
    properties: []const KdlProperty,
    children: []const KdlNode,

    pub fn deinit(self: *const KdlNode, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.arguments) |arg| {
            if (arg == .string) allocator.free(arg.string);
        }
        allocator.free(self.arguments);
        for (self.properties) |*prop| {
            allocator.free(prop.name);
            if (prop.value == .string) allocator.free(prop.value.string);
        }
        allocator.free(self.properties);
        for (self.children) |*child| child.deinit(allocator);
        allocator.free(self.children);
    }
};

// ---------------------------------------------------------------------------
// Peekable event stream (wraps zig-kdl's streaming parser)
// ---------------------------------------------------------------------------

const Peekable = struct {
    parser: *zkdl.Parser,
    saved: ?zkdl.Parser.Event = null,

    fn peek(self: *Peekable) !?zkdl.Parser.Event {
        if (self.saved) |ev| return ev;
        self.saved = try self.parser.next();
        return self.saved;
    }

    fn next(self: *Peekable) !zkdl.Parser.Event {
        if (self.saved) |ev| {
            self.saved = null;
            return ev;
        }
        return try self.parser.next();
    }
};

// ---------------------------------------------------------------------------
// Internal: value conversion helpers
// ---------------------------------------------------------------------------

/// Convert a zig-kdl Value (raw string + token tag) into our typed KdlValue.
fn valToKdl(a: std.mem.Allocator, v: zkdl.Parser.Value) !KdlValue {
    switch (v.val_tok) {
        .number => {
            // Try integer first, then float
            if (std.fmt.parseInt(i64, v.val, 0)) |n| return KdlValue{ .integer = n } else |_| {}
            if (std.fmt.parseFloat(f64, v.val)) |f| return KdlValue{ .float = f } else |_| {}
            // Fallback: store as string
            return KdlValue{ .string = try a.dupe(u8, v.val) };
        },
        .keyword => {
            // KDL keywords: #true, #false, #null
            if (std.mem.eql(u8, v.val, "#true")) return KdlValue{ .boolean = true };
            if (std.mem.eql(u8, v.val, "#false")) return KdlValue{ .boolean = false };
            // Other keyword — store as string (strip # prefix)
            return KdlValue{ .string = try a.dupe(u8, v.val) };
        },
        .string => {
            // Could be bare word or quoted string
            // Detect "true"/"false" bare words as booleans
            if (std.mem.eql(u8, v.val, "true") and !std.mem.startsWith(u8, v.val, "\"")) {
                return KdlValue{ .boolean = true };
            }
            if (std.mem.eql(u8, v.val, "false") and !std.mem.startsWith(u8, v.val, "\"")) {
                return KdlValue{ .boolean = false };
            }
            // Handle quoted strings (strip quotes, unescape)
            if (v.val.len >= 2 and v.val[0] == '"' and v.val[v.val.len - 1] == '"') {
                const inner = v.val[1 .. v.val.len - 1];
                // Fast path: no escape sequences
                if (std.mem.indexOfScalar(u8, inner, '\\') == null) {
                    return KdlValue{ .string = try a.dupe(u8, inner) };
                }
                // Unescape
                var out = try std.ArrayList(u8).initCapacity(a, inner.len);
                var i: usize = 0;
                while (i < inner.len) : (i += 1) {
                    if (inner[i] == '\\' and i + 1 < inner.len) {
                        i += 1;
                        switch (inner[i]) {
                            'n' => try out.append(a, '\n'),
                            'r' => try out.append(a, '\r'),
                            't' => try out.append(a, '\t'),
                            '"' => try out.append(a, '"'),
                            '\\' => try out.append(a, '\\'),
                            else => try out.append(a, inner[i]),
                        }
                    } else {
                        try out.append(a, inner[i]);
                    }
                }
                return KdlValue{ .string = try out.toOwnedSlice(a) };
            }
            // Bare word
            return KdlValue{ .string = try a.dupe(u8, v.val) };
        },
        .raw => {
            // Raw string (#""#) — strip delimiters
            // Simplification: use the value as-is for our config files
            return KdlValue{ .string = try a.dupe(u8, v.val) };
        },
        else => {
            // Fallback for unexpected token types
            return KdlValue{ .string = try a.dupe(u8, v.val) };
        },
    }
}

// ---------------------------------------------------------------------------
// Internal: tree builder (recursive-descent over peekable event stream)
// ---------------------------------------------------------------------------

/// Parse a single node (after consuming its .node event).
fn parseNode(pp: *Peekable, a: std.mem.Allocator, node_val: zkdl.Parser.Value) !KdlNode {
    const name = try a.dupe(u8, node_val.val);

    var args = std.ArrayList(KdlValue).empty;
    var props = std.ArrayList(KdlProperty).empty;
    var children = std.ArrayList(KdlNode).empty;

    while (true) {
        const ev = try pp.peek() orelse break;
        switch (ev) {
            .arg => |arg_val| {
                _ = try pp.next();
                try args.append(a, try valToKdl(a, arg_val));
            },
            .prop => |prop_val| {
                _ = try pp.next();
                const pname = try a.dupe(u8, prop_val.key);
                const pval = try valToKdlProp(a, prop_val);
                try props.append(a, .{ .name = pname, .value = pval });
            },
            .child_block_begin => {
                _ = try pp.next();
                while (true) {
                    const ev2 = try pp.peek() orelse break;
                    switch (ev2) {
                        .node => |cn_val| {
                            _ = try pp.next();
                            try children.append(a, try parseNode(pp, a, cn_val));
                        },
                        .child_block_end => {
                            _ = try pp.next();
                            break;
                        },
                        .eof => break,
                        else => {
                            _ = try pp.next();
                            continue;
                        },
                    }
                }
            },
            .node => break, // next sibling — leave for caller
            .child_block_end => break, // parent's end — leave for caller
            .eof => break,
            .invalid => {
                _ = try pp.next();
                continue;
            },
        }
    }

    return KdlNode{
        .name = name,
        .arguments = try args.toOwnedSlice(a),
        .properties = try props.toOwnedSlice(a),
        .children = try children.toOwnedSlice(a),
    };
}

/// Convert a zig-kdl Property value into our KdlValue (property values can be
/// quoted strings, bare words, numbers, or keywords).
fn valToKdlProp(a: std.mem.Allocator, p: zkdl.Parser.Property) !KdlValue {
    switch (p.val_tok) {
        .number => {
            if (std.fmt.parseInt(i64, p.val, 0)) |n| return KdlValue{ .integer = n } else |_| {}
            if (std.fmt.parseFloat(f64, p.val)) |f| return KdlValue{ .float = f } else |_| {}
            return KdlValue{ .string = try a.dupe(u8, p.val) };
        },
        .keyword => {
            if (std.mem.eql(u8, p.val, "#true")) return KdlValue{ .boolean = true };
            if (std.mem.eql(u8, p.val, "#false")) return KdlValue{ .boolean = false };
            return KdlValue{ .string = try a.dupe(u8, p.val) };
        },
        .string => {
            if (std.mem.eql(u8, p.val, "true")) return KdlValue{ .boolean = true };
            if (std.mem.eql(u8, p.val, "false")) return KdlValue{ .boolean = false };
            // Strip quotes if present
            if (p.val.len >= 2 and p.val[0] == '"' and p.val[p.val.len - 1] == '"') {
                const inner = p.val[1 .. p.val.len - 1];
                return KdlValue{ .string = try a.dupe(u8, inner) };
            }
            return KdlValue{ .string = try a.dupe(u8, p.val) };
        },
        .raw => return KdlValue{ .string = try a.dupe(u8, p.val) },
        else => return KdlValue{ .string = try a.dupe(u8, p.val) },
    }
}

// ---------------------------------------------------------------------------
// Public API
// ---------------------------------------------------------------------------

/// Parse a KDL document.
/// Returns an owned slice of top-level nodes, all allocated from `allocator`.
/// Free with `KdlNode.deinit()` on each node (and free the slice itself).
pub fn parse(allocator: std.mem.Allocator, input: []const u8) ![]KdlNode {
    // zig-kdl's Parser requires a null-terminated buffer ([:0]const u8).
    const buf = try allocator.allocSentinel(u8, input.len, 0);
    defer allocator.free(buf);
    @memcpy(buf, input);
    const z_input: [:0]const u8 = buf[0..input.len :0];

    var parser = zkdl.Parser.init(z_input);
    var pp = Peekable{ .parser = &parser };

    var nodes = std.ArrayList(KdlNode).empty;
    errdefer {
        for (nodes.items) |*n| {
            allocator.free(n.name);
            for (n.arguments) |arg| if (arg == .string) allocator.free(arg.string);
            allocator.free(n.arguments);
            for (n.properties) |*prop| {
                allocator.free(prop.name);
                if (prop.value == .string) allocator.free(prop.value.string);
            }
            allocator.free(n.properties);
            // Children are freed recursively
            for (n.children) |*child| {
                allocator.free(child.name);
                for (child.arguments) |arg| if (arg == .string) allocator.free(arg.string);
                allocator.free(child.arguments);
                for (child.properties) |*p| {
                    allocator.free(p.name);
                    if (p.value == .string) allocator.free(p.value.string);
                }
                allocator.free(child.properties);
            }
            allocator.free(n.children);
        }
        nodes.deinit(allocator);
    }

    while (true) {
        const ev = try pp.peek() orelse break;
        switch (ev) {
            .node => |n_val| {
                _ = try pp.next();
                try nodes.append(allocator, try parseNode(&pp, allocator, n_val));
            },
            .eof => break,
            else => {
                _ = try pp.next();
                continue;
            },
        }
    }

    return try nodes.toOwnedSlice(allocator);
}

// ===========================================================================
// Tests
// ===========================================================================

test "zeg utils kdl parse empty" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 0), nodes.len);
}

test "zeg utils kdl parse comments only" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "// hello\n// world\n");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 0), nodes.len);
}

test "zeg utils kdl parse node without args" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "quit;");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqualStrings("quit", nodes[0].name);
}

test "zeg utils kdl parse node with string arg" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "SwitchToMode \"tab\";");
    defer {
        for (nodes) |*n| {
            n.deinit(alloc);
        }
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqualStrings("SwitchToMode", nodes[0].name);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].arguments.len);
    try std.testing.expectEqualStrings("tab", nodes[0].arguments[0].string);
}

test "zeg utils kdl parse node with boolean arg" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "simplified_ui true");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expect(nodes[0].arguments[0].boolean);
}

test "zeg utils kdl parse node with integer arg" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "GoToTab 1");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqual(@as(i64, 1), nodes[0].arguments[0].integer);
}

test "zeg utils kdl parse node with property" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "tab-bar location=\"file:tab-bar.wasm\"");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].properties.len);
    try std.testing.expectEqualStrings("location", nodes[0].properties[0].name);
    try std.testing.expectEqualStrings("file:tab-bar.wasm", nodes[0].properties[0].value.string);
}

test "zeg utils kdl parse node with children" {
    const alloc = std.testing.allocator;
    const input =
        \\parent {
        \\    child1 "arg1"
        \\    child2 "arg2"
        \\}
    ;
    const nodes = try parse(alloc, input);
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqualStrings("parent", nodes[0].name);
    try std.testing.expectEqual(@as(usize, 2), nodes[0].children.len);
    try std.testing.expectEqualStrings("child1", nodes[0].children[0].name);
    try std.testing.expectEqualStrings("child2", nodes[0].children[1].name);
}

test "zeg utils kdl parse nested children" {
    const alloc = std.testing.allocator;
    const input =
        \\keybinds {
        \\    normal {
        \\        bind "Ctrl p" { SwitchToMode "tab"; }
        \\    }
        \\}
    ;
    const nodes = try parse(alloc, input);
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqualStrings("keybinds", nodes[0].name);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].children.len);
    try std.testing.expectEqualStrings("normal", nodes[0].children[0].name);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].children[0].children.len);
    try std.testing.expectEqualStrings("bind", nodes[0].children[0].children[0].name);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].children[0].children[0].arguments.len);
    try std.testing.expectEqualStrings("Ctrl p", nodes[0].children[0].children[0].arguments[0].string);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].children[0].children[0].children.len);
    try std.testing.expectEqualStrings("SwitchToMode", nodes[0].children[0].children[0].children[0].name);
}

test "zeg utils kdl parse multiple top-level nodes" {
    const alloc = std.testing.allocator;
    const input = "simplified_ui true\nmouse_mode false\n";
    const nodes = try parse(alloc, input);
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 2), nodes.len);
    try std.testing.expectEqualStrings("simplified_ui", nodes[0].name);
    try std.testing.expect(nodes[0].arguments[0].boolean);
    try std.testing.expectEqualStrings("mouse_mode", nodes[1].name);
    try std.testing.expect(!nodes[1].arguments[0].boolean);
}

test "zeg utils kdl parse 转义引号后兄弟节点不丢失" {
    // Regression test for the vendored tokenizer: an escaped quote at the end
    // of a string (`"`) used to overshoot the scanner by one character, which
    // made every following node disappear (e.g. the `plugins` block after a
    // keybind like `bind "\\""`).
    const alloc = std.testing.allocator;
    const input =
        \\keybinds {
        \\    tmux {
        \\        bind "\"" { NewPane "Down"; }
        \\    }
        \\}
        \\plugins {
        \\    my-alias location="file:/tmp/x.wasm"
        \\}
    ;
    const nodes = try parse(alloc, input);
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 2), nodes.len);
    try std.testing.expectEqualStrings("keybinds", nodes[0].name);
    try std.testing.expectEqualStrings("plugins", nodes[1].name);
    try std.testing.expectEqual(@as(usize, 1), nodes[1].children.len);
    try std.testing.expectEqualStrings("my-alias", nodes[1].children[0].name);
    // The keybinding key must have unescaped to a single quote character.
    const bind = nodes[0].children[0].children[0];
    try std.testing.expectEqualStrings("bind", bind.name);
    try std.testing.expectEqualStrings("\"", bind.arguments[0].string);
}

test "zeg utils kdl parse node with property and children" {
    const alloc = std.testing.allocator;
    const input =
        \\my-plugin location="zeg:my-plugin" {
        \\    cwd "/"
        \\}
    ;
    const nodes = try parse(alloc, input);
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].properties.len);
    try std.testing.expectEqualStrings("location", nodes[0].properties[0].name);
    try std.testing.expectEqual(@as(usize, 1), nodes[0].children.len);
    try std.testing.expectEqualStrings("cwd", nodes[0].children[0].name);
}

test "zeg utils kdl parse node with multiple args" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "bind \"h\" \"Left\" { MoveFocus \"Left\"; }");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqual(@as(usize, 1), nodes.len);
    try std.testing.expectEqual(@as(usize, 2), nodes[0].arguments.len);
    try std.testing.expectEqualStrings("h", nodes[0].arguments[0].string);
    try std.testing.expectEqualStrings("Left", nodes[0].arguments[1].string);
}

test "zeg utils kdl parse escaped string" {
    const alloc = std.testing.allocator;
    const nodes = try parse(alloc, "key \"hello\\nworld\"");
    defer {
        for (nodes) |*n| n.deinit(alloc);
        alloc.free(nodes);
    }
    try std.testing.expectEqualStrings("hello\nworld", nodes[0].arguments[0].string);
}
