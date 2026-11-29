// A program that links libc, so that building it for the Windows host (x86_64-windows-gnu) makes Zig build the mingw-w64 CRT,
// libmingw32.lib among it, the sub-compilation that failed in smoke test 75.
const std = @import("std");

pub fn main() void {
    _ = std.c.printf("hello\n");
}
