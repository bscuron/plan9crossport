const std = @import("std");
const win = @import("builtin").os.tag == .windows;

pub const Window = if (win) @import("win32window.zig") else @import("xwindow.zig");

pub fn enabled(env: *const std.process.Environ.Map) bool {
    return std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", if (win) "win32" else "x11");
}
