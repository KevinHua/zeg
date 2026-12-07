const std = @import("std");
const builtin = @import("builtin");

/// Directory name used by `zeg-web-gateway-lib` for this target.
fn gatewayTargetName(b: *std.Build, target: std.Target) []const u8 {
    const arch = @tagName(target.cpu.arch);
    if (target.os.tag == .macos) return b.fmt("{s}-macos", .{arch});
    return b.fmt("{s}-{s}-{s}", .{ arch, @tagName(target.os.tag), @tagName(target.abi) });
}

fn gatewayLibPath(b: *std.Build, target: std.Target, version: []const u8) []const u8 {
    return b.fmt(
        "zeg-web-gateway-lib/vendor/{s}/{s}/libzeg_web_gateway.a",
        .{ version, gatewayTargetName(b, target) },
    );
}

fn fileExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

/// Prefer the archive built by this exact compiler version. If it is absent,
/// fall back to the highest older patch with the same major.minor (e.g.
/// 0.18.1 -> 0.18.0) and print a warning. Never cross a minor version: Zig has
/// no stable ABI, so 0.18.x is not expected to link with a 0.17.x archive.
fn selectGatewayLib(b: *std.Build, target: std.Target) []const u8 {
    const exact = builtin.zig_version_string;
    const exact_path = gatewayLibPath(b, target, exact);
    if (fileExists(b, exact_path)) return exact_path;

    var patch = builtin.zig_version.patch;
    while (patch > 0) {
        patch -= 1;
        const fallback = b.fmt("{d}.{d}.{d}", .{
            builtin.zig_version.major, builtin.zig_version.minor, patch,
        });
        const path = gatewayLibPath(b, target, fallback);
        if (fileExists(b, path)) {
            std.debug.print(
                "warning: no web gateway archive for Zig {s}; " ++
                    "using {s} (same minor version, older patch)\n",
                .{ exact, fallback },
            );
            return path;
        }
    }
    return exact_path;
}

/// The gateway is shipped as a prebuilt archive, stored per compiler version
/// and target. Refuse to build when it is missing or its checksum does not
/// match: a stale/mismatched archive would otherwise produce a binary whose
/// web half silently disagrees with the host (Zig has no stable ABI; compiler
/// version, target and libc must all match).
fn verifyGatewayLib(b: *std.Build, rel_path: []const u8) void {
    const io = b.graph.io;
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, rel_path, b.allocator, .limited(32 * 1024 * 1024)) catch {
        @panic(b.fmt(
            "missing prebuilt web gateway archive '{s}'\n" ++
                "  no artifact for Zig {s}; build it with that compiler\n" ++
                "  (`make -C zeg-web-gateway artifacts ZIG=<path-to-zig>`) and\n" ++
                "  commit it to zeg-web-gateway-lib (see AGENTS.md).",
            .{ rel_path, builtin.zig_version_string },
        ));
    };

    const dir = std.fs.path.dirname(rel_path) orelse ".";
    const sums_path = b.fmt("{s}/SHA256SUMS", .{dir});
    const sums = std.Io.Dir.cwd().readFileAlloc(io, sums_path, b.allocator, .limited(4096)) catch {
        @panic(b.fmt("missing checksum file '{s}' next to the web gateway archive", .{sums_path}));
    };

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const first_line = std.mem.sliceTo(sums, '\n');
    if (first_line.len < hex.len or !std.mem.eql(u8, first_line[0..hex.len], &hex)) {
        @panic(b.fmt(
            "checksum mismatch for '{s}'\n  expected: {s}\n  actual:   {s}\n" ++
                "  rebuild the archive and update vendor/<zig-version>/<target>/SHA256SUMS.",
            .{ rel_path, first_line, &hex },
        ));
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- External dependencies ---
    const zchan_dep = b.dependency("zchan", .{
        .target = target,
        .optimize = optimize,
    });
    const zchan_mod = zchan_dep.module("zchan");

    const wasmz_dep = b.dependency("wasmz", .{
        .target = target,
        .optimize = optimize,
    });
    const wasmz_mod = wasmz_dep.module("wasmz");

    const kdl_dep = b.dependency("kdl", .{
        .target = target,
        .optimize = optimize,
    });
    const kdl_mod = kdl_dep.module("kdl");

    // --- Utility module (shared across all components) ---
    const utils_mod = b.createModule(.{
        .root_source_file = b.path("src/utils/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    utils_mod.addImport("kdl", kdl_mod);

    // Zig 0.17 removed `@cImport`; `sessions.zig` needs libc struct layouts
    // (stat/dirent/sockaddr_un) so translate the headers at build time.
    const sessions_c_native = b.addTranslateC(.{
        .root_source_file = b.path("src/utils/sessions_c.c"),
        .target = target,
        .optimize = optimize,
    });
    utils_mod.addImport("sessions_c", sessions_c_native.createModule());

    // --- Server module ---
    const server_mod = b.createModule(.{
        .root_source_file = b.path("src/server/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    server_mod.addImport("utils", utils_mod);
    server_mod.addImport("zchan", zchan_mod);
    server_mod.addImport("wasmz", wasmz_mod);
    server_mod.addImport("kdl", kdl_mod);
    const wasi_mod = wasmz_dep.module("wasi");
    server_mod.addImport("wasi", wasi_mod);

    // The web gateway (multi-session `zeg web --serve`, the per-session
    // listener and the embedded terminal page) lives in a prebuilt static
    // library. No `src/server/web` source is compiled here; the C ABI glue is
    // in `src/server/web_link.zig` and the host must link libc like the archive does.
    const gateway_lib = selectGatewayLib(b, target.result);
    verifyGatewayLib(b, gateway_lib);
    server_mod.addObjectFile(b.path(gateway_lib));
    server_mod.link_libc = true;

    // --- Client module ---
    const client_mod = b.createModule(.{
        .root_source_file = b.path("src/client/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    client_mod.addImport("utils", utils_mod);

    // --- Tile (plugin SDK) module ---
    const tile_mod = b.createModule(.{
        .root_source_file = b.path("src/tile/mod.zig"),
        .target = target,
        .optimize = optimize,
    });
    tile_mod.addImport("utils", utils_mod);

    // --- Built-in file-tree TUI ---
    const file_tree_mod = b.createModule(.{
        .root_source_file = b.path("src/file_tree.zig"),
        .target = target,
        .optimize = optimize,
    });
    // `file_tree.zig` is also built as a stand-alone test binary, which does
    // not import `utils` (and therefore does not inherit the libc link that
    // the `sessions_c` translate-c module requests). Linux needs libc to be
    // requested explicitly when `std.c.getenv` is used; macOS links
    // libSystem implicitly, which is why this only failed cross builds.
    file_tree_mod.link_libc = true;

    // --- Main executable ---
    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe_mod.addImport("utils", utils_mod);
    exe_mod.addImport("server", server_mod);
    exe_mod.addImport("client", client_mod);
    exe_mod.addImport("file_tree", file_tree_mod);

    // Be explicit about libc instead of relying on the transitive
    // `link_libc` flag of the `sessions_c` translate-c module: the executable
    // calls libc directly (socket, forkpty, getenv, regex, ...) and must keep
    // working if that shim is ever removed.
    exe_mod.link_libc = true;
    const exe = b.addExecutable(.{
        .name = "zeg",
        .root_module = exe_mod,
    });
    b.installArtifact(exe);

    // The built-in web terminal page is embedded into the binary via
    // @embedFile, but also install it as a standalone file so packagers can
    // serve/inspect the exact page without extracting it from the binary.
    const install_web_page = b.addInstallFileWithDir(
        b.path("zeg-web-gateway-lib/share/zeg/web/index.html"),
        .prefix,
        "share/zeg/web/index.html",
    );
    b.getInstallStep().dependOn(&install_web_page.step);
    const web_page_step = b.step("web-page", "Install the built-in web terminal page");
    web_page_step.dependOn(&install_web_page.step);

    // Deployment assets for packagers: frp/nginx examples plus the service
    // definitions for the target OS. Rendering @PLACEHOLDER@ values is done
    // by the install scripts, never at build time (no secrets in zig-out).
    const install_share = struct {
        fn add(b2: *std.Build, src: []const u8, dest: []const u8) void {
            const step = b2.addInstallFileWithDir(b2.path(src), .prefix, dest);
            b2.getInstallStep().dependOn(&step.step);
        }
    }.add;

    install_share(b, "packaging/README.md", "share/zeg/packaging/README.md");
    install_share(b, "packaging/install.sh", "share/zeg/install.sh");
    install_share(b, "packaging/frp/frpc.toml.example", "share/zeg/frp/frpc.toml.example");
    install_share(b, "packaging/frp/frps.toml.example", "share/zeg/frp/frps.toml.example");
    install_share(b, "packaging/nginx/zeg-web.conf.example", "share/zeg/nginx/zeg-web.conf.example");
    install_share(b, "packaging/nginx/certbot-deploy-hook.sh", "share/zeg/nginx/certbot-deploy-hook.sh");

    switch (target.result.os.tag) {
        .macos => {
            install_share(b, "packaging/macos/launchd/io.zeg.web.plist.in", "share/zeg/launchd/io.zeg.web.plist.in");
            install_share(b, "packaging/macos/launchd/io.zeg.frpc.plist.in", "share/zeg/launchd/io.zeg.frpc.plist.in");
            install_share(b, "packaging/macos/launchd/launch-frpc.sh.in", "share/zeg/launchd/launch-frpc.sh.in");
            install_share(b, "packaging/macos/launchd/install-launchd.sh", "share/zeg/launchd/install-launchd.sh");
        },
        .linux => {
            install_share(b, "packaging/linux/systemd/io.zeg.web.service.in", "share/zeg/systemd/io.zeg.web.service.in");
            install_share(b, "packaging/linux/systemd/io.zeg.frpc.service.in", "share/zeg/systemd/io.zeg.frpc.service.in");
            install_share(b, "packaging/linux/systemd/install-systemd.sh", "share/zeg/systemd/install-systemd.sh");
        },
        else => {},
    }

    // --- Tests ---
    const utils_tests = b.addTest(.{
        .root_module = utils_mod,
    });
    const run_utils_tests = b.addRunArtifact(utils_tests);

    const server_tests = b.addTest(.{
        .root_module = server_mod,
    });
    const run_server_tests = b.addRunArtifact(server_tests);

    const client_tests = b.addTest(.{
        .root_module = client_mod,
    });
    const run_client_tests = b.addRunArtifact(client_tests);

    // The Kitty/xterm key parser lives inside the client module, but Zig only
    // collects test blocks from a test target's root file. Give the parser its
    // own normal test root so its tests run with `zig build test`.
    const keyboard_parser_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/client/keyboard_parser.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    keyboard_parser_tests.root_module.addImport("utils", utils_mod);
    const run_keyboard_parser_tests = b.addRunArtifact(keyboard_parser_tests);

    const tile_tests = b.addTest(.{
        .root_module = tile_mod,
    });
    const run_tile_tests = b.addRunArtifact(tile_tests);

    // The CLI entry point also carries tests (argument parsing, bare-session
    // selection); compile it in test mode so they are actually exercised.
    const main_tests = b.addTest(.{
        .root_module = exe_mod,
    });
    const run_main_tests = b.addRunArtifact(main_tests);

    const file_tree_tests = b.addTest(.{
        .root_module = file_tree_mod,
    });
    const run_file_tree_tests = b.addRunArtifact(file_tree_tests);

    const test_step = b.step("test", "Run all tests");
    test_step.dependOn(&run_utils_tests.step);
    test_step.dependOn(&run_server_tests.step);
    test_step.dependOn(&run_client_tests.step);
    test_step.dependOn(&run_keyboard_parser_tests.step);
    test_step.dependOn(&run_tile_tests.step);
    test_step.dependOn(&run_main_tests.step);
    test_step.dependOn(&run_file_tree_tests.step);

    // --- Comprehensive test runner (tests/tests.zig) ---
    const tests_mod = b.createModule(.{
        .root_source_file = b.path("tests/tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    tests_mod.addImport("utils", utils_mod);
    tests_mod.addImport("server", server_mod);

    const tests_exe = b.addExecutable(.{
        .name = "zeg-tests",
        .root_module = tests_mod,
    });

    const run_tests = b.addRunArtifact(tests_exe);
    const test_all_step = b.step("test-all", "Run comprehensive tests via test runner");
    test_all_step.dependOn(&run_tests.step);

    // --- WASM plugin example (optional, requires wasm32-wasi target) ---
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
    });

    const wasm_tile_mod = b.createModule(.{
        .root_source_file = b.path("src/tile/mod.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
    });
    // Plugins use only the pure `utils.plugin_api`; the dedicated wasm root
    // keeps host-only files (HTTP downloader, kdl parsing, libc sessions) out
    // of the WASM graph, so no external modules are needed here.
    const wasm_utils_mod = b.createModule(.{
        .root_source_file = b.path("src/utils/mod_wasm.zig"),
        .target = wasm_target,
        .optimize = .ReleaseSmall,
    });
    wasm_tile_mod.addImport("utils", wasm_utils_mod);

    // Helper to create a WASM plugin executable with proper export flags.
    // Zig 0.17 WASM backend strips `export fn` inside returned struct types
    // (the `exportPlugin` pattern), so we use `--export=` for each required
    // export to force LLD to keep them in the WASM binary.
    const createPlugin = struct {
        fn create(b2: *std.Build, name: []const u8, root_module: *std.Build.Module) *std.Build.Step.Compile {
            root_module.export_symbol_names = &.{ "_plugin_init", "_plugin_update", "_plugin_render" };
            const plugin = b2.addExecutable(.{
                .name = name,
                .root_module = root_module,
            });
            b2.installArtifact(plugin);
            return plugin;
        }
    }.create;

    // --- Default plugins (WASM targets) ---

    const compact_bar_plugin_mod = b.createModule(.{ .root_source_file = b.path("src/default-plugins/compact-bar/main.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    compact_bar_plugin_mod.addImport("tile", wasm_tile_mod);
    compact_bar_plugin_mod.addImport("utils", wasm_utils_mod);
    const compact_bar_plugin = createPlugin(b, "zeg-compact-bar-plugin", compact_bar_plugin_mod);
    const build_compact_bar_plugin = b.step("plugin-compact-bar", "Build the WASM compact bar plugin");
    build_compact_bar_plugin.dependOn(&compact_bar_plugin.step);

    const link_plugin_mod = b.createModule(.{ .root_source_file = b.path("src/default-plugins/link/main.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    link_plugin_mod.addImport("tile", wasm_tile_mod);
    link_plugin_mod.addImport("utils", wasm_utils_mod);
    const link_plugin = createPlugin(b, "zeg-link-plugin", link_plugin_mod);
    const build_link_plugin = b.step("plugin-link", "Build the WASM link plugin");
    build_link_plugin.dependOn(&link_plugin.step);

    const status_bar_plugin_mod = b.createModule(.{ .root_source_file = b.path("src/default-plugins/status-bar/main.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    status_bar_plugin_mod.addImport("tile", wasm_tile_mod);
    status_bar_plugin_mod.addImport("utils", wasm_utils_mod);
    const status_bar_plugin = createPlugin(b, "zeg-status-bar-plugin", status_bar_plugin_mod);
    const build_status_bar_plugin = b.step("plugin-status-bar", "Build the WASM status bar plugin");
    build_status_bar_plugin.dependOn(&status_bar_plugin.step);

    const tab_bar_plugin_mod = b.createModule(.{ .root_source_file = b.path("src/default-plugins/tab-bar/main.zig"), .target = wasm_target, .optimize = .ReleaseSmall });
    tab_bar_plugin_mod.addImport("tile", wasm_tile_mod);
    tab_bar_plugin_mod.addImport("utils", wasm_utils_mod);
    const tab_bar_plugin = createPlugin(b, "zeg-tab-bar-plugin", tab_bar_plugin_mod);
    const build_tab_bar_plugin = b.step("plugin-tab-bar", "Build the WASM tab bar plugin");
    build_tab_bar_plugin.dependOn(&tab_bar_plugin.step);

    // --- Embedded built-in plugins ---
    // The host binary carries the default plugins in its own .rodata so a
    // standalone `zeg` still works without any `.wasm` files next to it:
    //   * `utils/input/plugins.zig` falls back to a `zeg:<tag>` pseudo path
    //     when no plugin file exists in the data dir / next to the exe;
    //   * `server/plugins/mod.zig` resolves such paths against this table.
    // Disk copies keep winning, so users can still override a built-in plugin.
    //
    // The images are produced by this build (LazyPaths into the cache), so they
    // are copied next to a generated wrapper module: `@embedFile` only reads
    // files inside the importing module's package path, which the write-files
    // directory of `addCopyFile`/`add` satisfies.
    {
        const builtin_plugins = [_]struct { tag: []const u8, artifact: *std.Build.Step.Compile }{
            .{ .tag = "compact-bar", .artifact = compact_bar_plugin },
            .{ .tag = "link", .artifact = link_plugin },
            .{ .tag = "status-bar", .artifact = status_bar_plugin },
            .{ .tag = "tab-bar", .artifact = tab_bar_plugin },
        };

        var src: std.ArrayList(u8) = .empty;
        defer src.deinit(b.allocator);
        src.appendSlice(b.allocator,
            \\// Generated by build.zig — built-in plugin WASM images.
            \\// Do not edit; regenerate with `zig build`.
            \\pub const Builtin = struct { tag: []const u8, bytes: []const u8 };
            \\pub const all = [_]Builtin{
            \\
        ) catch @panic("OOM");

        const wf = b.addWriteFiles();
        for (builtin_plugins) |p| {
            const file = b.fmt("zeg-{s}-plugin.wasm", .{p.tag});
            _ = wf.addCopyFile(p.artifact.getEmittedBin(), file);
            src.appendSlice(b.allocator, b.fmt(
                "    .{{ .tag = \"{s}\", .bytes = @embedFile(\"{s}\") }},\n",
                .{ p.tag, file },
            )) catch @panic("OOM");
        }
        src.appendSlice(b.allocator, "};\n") catch @panic("OOM");

        utils_mod.addAnonymousImport("embedded_plugins", .{
            .root_source_file = wf.add("embedded_plugins.zig", src.items),
            .target = target,
            .optimize = optimize,
        });
    }
}
