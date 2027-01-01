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
    return (try desktop(io, a, env)).size;
}

pub const Desktop = struct {
    size: Size,
    dpi: i32 = 133,

    pub fn scale(d: Desktop, n: i32) i32 {
        return if (d.dpi <= 133) n else @divTrunc(n * d.dpi + 66, 133);
    }
    pub fn high(d: Desktop) bool {
        return d.dpi >= 133 * 3 / 2;
    }
};

fn resourceDpi(resources: []const u8) ?i32 {
    var lines = std.mem.tokenizeScalar(u8, resources, '\n');
    while (lines.next()) |line| {
        const pair = std.mem.cutScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, pair[0], " \t");
        if (!std.mem.eql(u8, key, "Xft.dpi") and !std.mem.eql(u8, key, "Xft*dpi")) continue;
        return @import("strtol.zig").atoi(pair[1]);
    }
    return null;
}

fn xDpi(screen: *@import("xwindow.zig"), io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) !?i32 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const q = @import("xclient.zig").Query{ .w = screen, .a = alloc };
    // GetProperty lengths are in units of four bytes. Read the whole
    // resource database up to the X client reply limit.
    const local = try q.intern("SCREEN_RESOURCES");
    for ([_]u32{ local, 23 }) |atom| {
        const reply = try q.ask(20, &.{ screen.root, atom, 0, 0, 65536 }, "");
        if (resourceDpi(reply.data)) |dpi| return dpi;
        if (atom == 23 and reply.msg[1] != 0) return null;
    }
    const home = env.get("HOME") orelse return null;
    const path = try std.fs.path.join(alloc, &.{ home, ".Xdefaults" });
    return resourceDpi(try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(262144)));
}

pub fn desktop(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) !Desktop {
    if (win) {
        const api = struct {
            extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
        };
        const width = api.GetSystemMetrics(0);
        const height = api.GetSystemMetrics(1);
        if (width <= 0 or height <= 0) return error.NoDisplay;
        return .{ .size = screenFraction(@intCast(width), @intCast(height)) };
    }
    if (mac and !std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "x11")) return .{ .size = .{ .w = 800, .h = 600 } };
    const defaults = try xDefaults(io, a, env);
    const dpi = defaults.dpi orelse 133;
    return .{ .size = defaults.size, .dpi = if (dpi > 0 and dpi <= 2048) dpi else 133 };
}

// Keep an absent resource distinct from a configured value. libdraw
// applications and the devdraw protocol use different fallback DPIs.
pub fn xDefaults(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map) !struct { size: Size, dpi: ?i32 } {
    var screen: @import("xwindow.zig") = undefined;
    try screen.openHidden(io, a, env);
    defer screen.close();
    return .{ .size = screenFraction(screen.root_width, screen.root_height), .dpi = xDpi(&screen, io, a, env) catch null };
}

test "devdraw startup size limits wide and tall desktops" {
    const expect = std.testing.expectEqual;
    try expect(Size{ .w = 900, .h = 600 }, screenFraction(1280, 800));
    try expect(Size{ .w = 600, .h = 900 }, screenFraction(800, 1280));
    try expect(Size{ .w = 768, .h = 576 }, screenFraction(1024, 768));
}
