const std = @import("std");
const win = @import("builtin").os.tag == .windows;

const mac = @import("builtin").os.tag == .macos;
pub const Window = if (mac) @import("macwindow.zig").Window else if (win) @import("win32window.zig") else @import("xwindow.zig");

pub fn enabled(env: *const std.process.Environ.Map) bool {
    if (mac and std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "cocoa")) return true;
    return std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", if (win) "win32" else "x11");
}
