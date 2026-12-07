/// WASM plugin view of `utils`.
///
/// Plugins only need the pure, host-independent plugin API. Using a dedicated
/// root (rather than the full `mod.zig`) keeps host-only code out of the WASM
/// compilation graph entirely:
///
///   * `downloader.zig` — blocking `std.http.Client` I/O plus TLS and file
///     writes; only the host downloads plugins/layouts,
///   * `kdl.zig`        — parses config/layout files on the host,
///   * `sessions.zig`   — uses libc `stat`/`dirent`/sockets via `sessions_c`.
///
/// As a result the WASM plugins need neither the `kdl` build module nor
/// the `sessions_c` translate-c module. The host (server/client/main) keeps
/// using the full `mod.zig`.
pub const plugin_api = @import("plugin_api/mod.zig");
