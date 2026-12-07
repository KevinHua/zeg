// C headers translated to Zig at build time for sessions.zig.
//
// Zig 0.17.0 removed the `@cImport` builtin; the equivalent is a build-time
// `translate-c` step producing a module. Keeping the includes in one place
// guarantees `struct stat` / `struct dirent` layouts match the target libc
// exactly (hand-declared layouts are error-prone, e.g. macOS `struct stat`
// is 144 bytes and includes st_birthtimespec).
// translate-c does not predefine the compiler's biggest-alignment macro for
// the wasm32-wasi target, but wasi-libc's sockaddr headers use it.
#ifndef __BIGGEST_ALIGNMENT__
#define __BIGGEST_ALIGNMENT__ 16
#endif

// musl's bits/alltypes.h defines `struct timespec` with anonymous bitfields
// whose width is computed from sizeof(time_t); translate-c cannot translate
// those, so it emits an opaque struct. `struct stat` embeds a timespec by
// value, which then turns opaque too. Predefine the ABI-identical struct for
// musl only: <features.h> defines __GLIBC__ on glibc and nothing on musl.
// tv_sec is `long` on every 64-bit Linux target (and on 32-bit musl >= 1.2,
// where time_t is 32-bit unless _TIME_BITS=64 is requested).
#if defined(__linux__)
#include <features.h>
#endif
#if defined(__linux__) && !defined(__GLIBC__) && !defined(__DEFINED_struct_timespec)
struct timespec { long tv_sec; long tv_nsec; };
#define __DEFINED_struct_timespec
#endif

#include <sys/stat.h>
#include <fcntl.h>
#include <dirent.h>
#include <unistd.h>
#include <time.h>
#include <sys/socket.h>
#include <sys/un.h>
