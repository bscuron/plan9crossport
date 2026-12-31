const std = @import("std");
const win = @import("builtin").os.tag == .windows;

const mac = @import("builtin").os.tag == .macos;
pub const Window = if (mac) @import("macwindow.zig").Window else if (win) @import("win32window.zig") else @import("xwindow.zig");

pub fn enabled(env: *const std.process.Environ.Map) bool {
    if (mac and std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "cocoa")) return true;
    return std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", if (win) "win32" else "x11");
}

// The X11 devdraw default is three quarters of each screen dimension,
// with either dimension limited to one and a half times the other.
const Size = @import("imageview.zig").Size;
pub fn screenFraction(width: u32, height: u32) Size {
    const w = @max(1, width * 3 / 4);
    const h = @max(1, height * 3 / 4);
    return .{ .w = @intCast(@min(8192, w, h * 3 / 2)), .h = @intCast(@min(8192, h, w * 3 / 2)) };
}

pub fn initialSize(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) !Size {
    if (win) {
        const api = struct {
            extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
        };
        const width = api.GetSystemMetrics(0);
        const height = api.GetSystemMetrics(1);
        if (width <= 0 or height <= 0) return error.NoDisplay;
        return screenFraction(@intCast(width), @intCast(height));
    }
    if (mac and !std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "x11")) return .{ .w = 800, .h = 600 };
    var screen: @import("xwindow.zig") = undefined;
    try screen.openHidden(io, a, env);
    defer screen.close();
    return screenFraction(screen.root_width, screen.root_height);
}

test "devdraw startup size limits wide and tall desktops" {
    const expect = std.testing.expectEqual;
    try expect(Size{ .w = 900, .h = 600 }, screenFraction(1280, 800));
    try expect(Size{ .w = 600, .h = 900 }, screenFraction(800, 1280));
    try expect(Size{ .w = 768, .h = 576 }, screenFraction(1024, 768));
}
