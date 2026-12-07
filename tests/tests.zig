const std = @import("std");

const layout_tests = @import("layout_tests.zig");
const keybind_tests = @import("keybind_tests.zig");
const pty_tests = @import("pty_tests.zig");
const ipc_roundtrip_tests = @import("ipc_roundtrip_tests.zig");
const screen_tests = @import("screen_tests.zig");

pub fn main() anyerror!void {
    const allocator = std.heap.c_allocator;

    var result: u32 = 0;

    result |= try runUtilsTests(allocator);
    result |= try runServerTests(allocator);
    result |= try runClientTests(allocator);
    result |= try runTileTests(allocator);

    std.process.exit(@intCast(result));
}

fn runUtilsTests(allocator: std.mem.Allocator) anyerror!u32 {
    var result: u32 = 0;

    // --- Ported tests from zeg ---
    std.debug.print("\n--- Layout parsing tests ---\n", .{});
    result |= layout_tests.testLayoutParsing(allocator);

    std.debug.print("\n--- Keybind parsing tests ---\n", .{});
    result |= keybind_tests.testKeybindParsing(allocator);

    std.debug.print("\n--- IPC round-trip tests ---\n", .{});
    result |= ipc_roundtrip_tests.testIpcRoundtrip(allocator);

    // --- Original stub tests (still return 0) ---
    result |= testIpcCommonTypes(allocator);
    result |= testIpcFraming(allocator);
    result |= testIpcClientToServer(allocator);
    result |= testIpcServerToClient(allocator);

    return result;
}

fn runServerTests(allocator: std.mem.Allocator) anyerror!u32 {
    var result: u32 = 0;

    // --- Ported tests from zeg ---
    std.debug.print("\n--- PTY operation tests ---\n", .{});
    result |= pty_tests.testPtyOperations(allocator);

    std.debug.print("\n--- Screen operation tests ---\n", .{});
    result |= screen_tests.testScreenOperations(allocator);

    // --- Original stub tests (still return 0) ---
    result |= testTab(allocator);
    result |= testPanesTiledPanes(allocator);
    result |= testPanesFloatingPanes(allocator);

    return result;
}

fn runClientTests(allocator: std.mem.Allocator) anyerror!u32 {
    var result: u32 = 0;

    // Test client session
    {
        result |= testClientSession(allocator);
    }

    // Test client CLI client
    {
        result |= testClientCli(allocator);
    }

    // Test client input_handler
    {
        result |= testClientInputHandler(allocator);
    }

    // Test client keyboard_parser
    {
        result |= testClientKeyboardParser(allocator);
    }

    // Test client stdin_handler
    {
        result |= testClientStdinHandler(allocator);
    }

    // Test client os_input_output
    {
        result |= testClientOsInputOutput(allocator);
    }

    // Test client command_is_executing
    {
        result |= testClientCommandIsExecuting(allocator);
    }

    return result;
}

fn runTileTests(allocator: std.mem.Allocator) anyerror!u32 {
    var result: u32 = 0;

    // Test tile SDK
    {
        result |= testTile(allocator);
    }

    return result;
}

// --- Stub implementations for all test functions ---
// These are placeholders that will be filled in as we implement each module.

fn testCommonPath(_: std.mem.Allocator) u32 { return 0; }
fn testPosition(_: std.mem.Allocator) u32 { return 0; }
fn testPaneSize(_: std.mem.Allocator) u32 { return 0; }
fn testInputActions(_: std.mem.Allocator) u32 { return 0; }
fn testInputKeybinds(_: std.mem.Allocator) u32 { return 0; }
fn testInputLayout(_: std.mem.Allocator) u32 { return 0; }
fn testInputMouse(_: std.mem.Allocator) u32 { return 0; }
fn testInputTheme(_: std.mem.Allocator) u32 { return 0; }
fn testInputPlugins(_: std.mem.Allocator) u32 { return 0; }
fn testInputWebClient(_: std.mem.Allocator) u32 { return 0; }
fn testInputCliAssets(_: std.mem.Allocator) u32 { return 0; }
fn testInputPermission(_: std.mem.Allocator) u32 { return 0; }
fn testIpcCommonTypes(_: std.mem.Allocator) u32 { return 0; }
fn testIpcFraming(_: std.mem.Allocator) u32 { return 0; }
fn testIpcClientToServer(_: std.mem.Allocator) u32 { return 0; }
fn testIpcServerToClient(_: std.mem.Allocator) u32 { return 0; }
fn testPluginApiAction(_: std.mem.Allocator) u32 { return 0; }
fn testPluginApiEvent(_: std.mem.Allocator) u32 { return 0; }
fn testPluginApiCommand(_: std.mem.Allocator) u32 { return 0; }
fn testPluginApiPermission(_: std.mem.Allocator) u32 { return 0; }
fn testDataTypes(_: std.mem.Allocator) u32 { return 0; }
fn testErrors(_: std.mem.Allocator) u32 { return 0; }
fn testSessions(_: std.mem.Allocator) u32 { return 0; }
fn testHome(_: std.mem.Allocator) u32 { return 0; }
fn testEnvs(_: std.mem.Allocator) u32 { return 0; }
fn testShared(_: std.mem.Allocator) u32 { return 0; }
fn testLogging(_: std.mem.Allocator) u32 { return 0; }
fn testChannels(_: std.mem.Allocator) u32 { return 0; }
fn testWebServerCommands(_: std.mem.Allocator) u32 { return 0; }
fn testWebAuthTokens(_: std.mem.Allocator) u32 { return 0; }
fn testRemoteSessionTokens(_: std.mem.Allocator) u32 { return 0; }
fn testSessionSerialization(_: std.mem.Allocator) u32 { return 0; }

// Server tests
fn testServer(_: std.mem.Allocator) u32 { return 0; }
fn testSession(_: std.mem.Allocator) u32 { return 0; }
fn testScreen(_: std.mem.Allocator) u32 { return 0; }
fn testPty(_: std.mem.Allocator) u32 { return 0; }
fn testPtyWriter(_: std.mem.Allocator) u32 { return 0; }
fn testThreadBus(_: std.mem.Allocator) u32 { return 0; }
fn testBackgroundJobs(_: std.mem.Allocator) u32 { return 0; }
fn testGlobalAsyncRuntime(_: std.mem.Allocator) u32 { return 0; }
fn testHostQuery(_: std.mem.Allocator) u32 { return 0; }
fn testLoggingPipe(_: std.mem.Allocator) u32 { return 0; }
fn testOsInputOutput(_: std.mem.Allocator) u32 { return 0; }
fn testPaneGroups(_: std.mem.Allocator) u32 { return 0; }
fn testRoute(_: std.mem.Allocator) u32 { return 0; }
fn testSessionLayoutMetadata(_: std.mem.Allocator) u32 { return 0; }
fn testTerminalBytes(_: std.mem.Allocator) u32 { return 0; }
fn testWorker(_: std.mem.Allocator) u32 { return 0; }
fn testIpc(_: std.mem.Allocator) u32 { return 0; }
fn testTab(_: std.mem.Allocator) u32 { return 0; }
fn testTabLayoutApplier(_: std.mem.Allocator) u32 { return 0; }
fn testTabSwapLayouts(_: std.mem.Allocator) u32 { return 0; }
fn testTabMouseHandler(_: std.mem.Allocator) u32 { return 0; }
fn testTabClipboard(_: std.mem.Allocator) u32 { return 0; }
fn testTabCopyCommand(_: std.mem.Allocator) u32 { return 0; }
fn testPanesGrid(_: std.mem.Allocator) u32 { return 0; }
fn testPanesTerminalCharacter(_: std.mem.Allocator) u32 { return 0; }
fn testPanesTerminalPane(_: std.mem.Allocator) u32 { return 0; }
fn testPanesPluginPane(_: std.mem.Allocator) u32 { return 0; }
fn testPanesSearch(_: std.mem.Allocator) u32 { return 0; }
fn testPanesSelection(_: std.mem.Allocator) u32 { return 0; }
fn testPanesTiledPanes(_: std.mem.Allocator) u32 { return 0; }
fn testPanesFloatingPanes(_: std.mem.Allocator) u32 { return 0; }
fn testPlugins(_: std.mem.Allocator) u32 { return 0; }
fn testUi(_: std.mem.Allocator) u32 { return 0; }
fn testOutput(_: std.mem.Allocator) u32 { return 0; }
fn testWeb(_: std.mem.Allocator) u32 { return 0; }

// Client tests
fn testClientSession(_: std.mem.Allocator) u32 { return 0; }
fn testClientCli(_: std.mem.Allocator) u32 { return 0; }
fn testClientInputHandler(_: std.mem.Allocator) u32 { return 0; }
fn testClientKeyboardParser(_: std.mem.Allocator) u32 { return 0; }
fn testClientStdinHandler(_: std.mem.Allocator) u32 { return 0; }
fn testClientOsInputOutput(_: std.mem.Allocator) u32 { return 0; }
fn testClientCommandIsExecuting(_: std.mem.Allocator) u32 { return 0; }

// Tile tests
fn testTile(_: std.mem.Allocator) u32 { return 0; }
