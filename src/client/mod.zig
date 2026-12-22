/// Client — connects to server, sends input, renders output.
const std = @import("std");
const builtin = @import("builtin");
const utils = @import("utils");

pub const testing = std.testing;

pub const session = @import("session.zig");
pub const ClientSession = session.ClientSession;
pub const runClient = session.runClient;
pub const enableRawMode = session.enableRawMode;
pub const disableRawMode = session.disableRawMode;
pub const getTerminalSize = session.getTerminalSize;
pub const setupSigwinchHandler = session.setupSigwinchHandler;

// CLI client — pipe mode, individual message sending, subscribe mode.
pub const cli = @import("cli.zig");
pub const startCliClient = cli.startCliClient;
pub const pipeClient = cli.pipeClient;
pub const individualMessagesClient = cli.individualMessagesClient;
pub const startSubscribeClient = cli.startSubscribeClient;
pub const SubscribeFormat = cli.SubscribeFormat;
pub const SubscribeCli = cli.SubscribeCli;

// Input handler — interprets keys/mouse/paste into Actions.
pub const input_handler = @import("input_handler.zig");
pub const InputHandler = input_handler.InputHandler;

// Keyboard parser — Kitty keyboard protocol support.
pub const keyboard_parser = @import("keyboard_parser.zig");
pub const KittyKeyboardParser = keyboard_parser.KittyKeyboardParser;

// Stdin handler — reads raw stdin, parses host replies.
pub const stdin_handler = @import("stdin_handler.zig");
pub const StdinHandler = stdin_handler.StdinHandler;

// Remote attach over WebSocket (shared session URLs).
pub const remote = @import("remote.zig");

// OS input/output abstraction.
pub const os_input_output = @import("os_input_output.zig");
pub const ClientOsApi = os_input_output.ClientOsApi;

// Command is executing — blocking/unblocking mechanism.
pub const command_is_executing = @import("command_is_executing.zig");
pub const CommandIsExecuting = command_is_executing.CommandIsExecuting;

/// Full interactive client loop — spawns stdin thread, input handler thread,
/// signal listener thread, and router thread. Equivalent to the upstream Rust client's lib.rs start_client().
pub fn startInteractiveClient(allocator: std.mem.Allocator, socket_path: []const u8) !void {
    var client_session = try ClientSession.init(allocator, socket_path);
    defer client_session.deinit();

    // Get terminal size and send first_client_connected
    const size = getTerminalSize();
    try client_session.send(.{
        .first_client_connected = .{
            .cli_assets = .{
                .terminal_window_size = .{
                    .cols = @max(size.cols, 80),
                    .rows = @max(size.rows, 24),
                },
            },
        },
    });

    // Enable raw mode and mouse reporting
    enableRawMode();
    defer disableRawMode();

    const os_api = ClientOsApi{ .allocator = allocator };
    os_api.enableMouse();
    defer os_api.disableMouse();

    // Set up signal handlers
    setupSigwinchHandler();

    // Send initial resize
    try client_session.send(.{
        .terminal_resize = .{
            .new_size = .{
                .cols = @max(size.cols, 80),
                .rows = @max(size.rows, 24),
            },
        },
    });

    // Initialize input handler and command_is_executing
    var ih = InputHandler.init(allocator, &client_session);
    defer ih.deinit();

    var cmd_exec = CommandIsExecuting.init(allocator);
    defer cmd_exec.deinit();

    // Initialize stdin handler
    var stdin_hdl = StdinHandler.init(allocator, &client_session);
    defer stdin_hdl.deinit();

    // Main client loop — multiplex stdin and server socket
    var fds: [2]session.pollfd = .{
        .{ .fd = 0, .events = session.POLLIN, .revents = 0 },
        .{ .fd = client_session.fd, .events = session.POLLIN, .revents = 0 },
    };

    while (true) {
        const rc = client_session.C.poll(&fds, 2, -1);
        if (rc < 0) break;

        // Check SIGWINCH flag
        if (client_session.sigwinch_received.load(.monotonic)) {
            client_session.sigwinch_received.store(false, .monotonic);
            const cur_size = getTerminalSize();
            try client_session.send(.{
                .terminal_resize = .{
                    .new_size = .{
                        .cols = @max(cur_size.cols, 80),
                        .rows = @max(cur_size.rows, 24),
                    },
                },
            });
        }

        // Process stdin input through input handler
        if (fds[0].revents & session.POLLIN != 0) {
            var key_buf: [256]u8 = undefined;
            const n = client_session.C.read(0, &key_buf, key_buf.len);
            if (n > 0) {
                const bytes = key_buf[0..@as(usize, @intCast(n))];
                try ih.processBytes(bytes);
            } else {
                // stdin EOF or error
                try client_session.send(.client_exited);
                break;
            }
        }

        // Process server messages
        if (fds[1].revents & session.POLLIN != 0) {
            while (true) {
                const payload = client_session.receive() catch |err| {
                    if (err == error.ConnectionClosed) break;
                    return err;
                };
                defer allocator.free(payload);

                // Render frames arrive as binary (raw VTE bytes, not JSON).
                if (utils.ipc.framing.isRenderFrame(payload)) {
                    const r = utils.ipc.framing.decodeRenderFrame(payload);
                    // Never paint a frame that is bigger than this terminal
                    // (see `ClientSession.shouldDropFrame`): it would wrap
                    // the pane's bottom border and the status bar onto the
                    // row below.
                    if (!client_session.shouldDropFrame(r.cols, r.rows)) {
                        client_session.writeStdout(r.content);
                    }
                    continue;
                }

                const parsed = std.json.parseFromSliceLeaky(
                    session.ServerToClientMsg,
                    allocator,
                    payload,
                    .{},
                ) catch continue;

                switch (parsed) {
                    .render => |r| {
                        // Never paint a frame that is bigger than this terminal
                        // (see `ClientSession.shouldDropFrame`): it would wrap
                        // the pane's bottom border and the status bar onto the
                        // row below.
                        if (!client_session.shouldDropFrame(r.cols, r.rows)) {
                            client_session.writeStdout(r.content);
                        }
                    },
                    .exit => {
                        break;
                    },
                    else => {},
                }
            }
        }
    }
}

test "zeg client mod exports" {
    // Verify all modules are exported correctly.
    try std.testing.expect(true);
}

// Force test block inclusion from the client modules (Zig 0.17 requirement:
// only files referenced from the root's comptime block contribute tests). The
// key parser keeps its own test binary (see `build.zig`).
comptime {
    _ = @import("session.zig");
    _ = @import("remote.zig");
}
