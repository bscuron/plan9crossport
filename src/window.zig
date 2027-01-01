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

/// Open a resizable libdraw window and return its drawable dimensions.
/// As with devdraw, an explicit winsize overrides X geometry resources.
/// A malformed winsize prints the devdraw diagnostic and returns null.
/// Each caller reports its own initdraw failure.
pub fn openSized(win_handle: *Window, io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str, title: Str, spec: Str) !?Size {
    const x11 = Window == @import("xwindow.zig") or std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "x11");
    var placement: @import("xwindow.zig").Placement = .{};
    var size: Size = if (spec.len != 0) explicit: {
        const target = @import("xshove.zig").windowSize(spec) catch {
            std.debug.print("{s}: bad syntax in window size '{s}'\n", .{ name, spec });
            return null;
        };
        if (target.width < 1 or target.height < 1 or target.width > 8192 or target.height > 8192) return error.InvalidSize;
        placement = .{ .mode = .explicit, .x = target.x, .y = target.y };
        break :explicit .{ .w = @intCast(target.width), .h = @intCast(target.height) };
    } else if (@hasDecl(Window, "openDevdraw") and x11) defaults: {
        const initial = try xDefaults(io, a, env, title);
        placement = initial.placement;
        break :defaults initial.size;
    } else try initialSize(io, a, env);
    // A coordinate separator distinguishes an explicit origin (including
    // 0,0) from a size-only request, which retains automatic placement.
    const origin = @import("draw.zig").Pt(placement.x, placement.y);
    const positioned = std.mem.indexOfAny(u8, spec, ", ") != null;
    if (@hasDecl(Window, "openCocoaFrame") and !x11 and positioned) {
        size = try win_handle.openCocoaFrame(env, title, size.w, size.h, origin);
    } else if (@hasDecl(Window, "openDevdraw")) {
        try win_handle.openDevdraw(io, a, env, title, size.w, size.h, placement);
    } else if (positioned) {
        try win_handle.openResizableAt(a, title, size.w, size.h, origin);
    } else try win_handle.openResizable(io, a, env, title, size.w, size.h);
    return size;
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

const Str = []const u8;
const XDefaults = struct {
    size: Size,
    dpi: ?i32 = null,
    placement: @import("xwindow.zig").Placement = .{},
};

fn resource(dbs: [2]Str, label: Str, key: Str) ?Str {
    var best: ?Str = null;
    var priority: u8 = 0;
    // XrmCombineDatabase keeps screen entries on ties, but a more
    // specific display or file entry still wins over a screen wildcard.
    for ([_]Str{ dbs[1], dbs[0] }) |db| {
        var lines = std.mem.tokenizeScalar(u8, std.mem.sliceTo(db, 0), '\n');
        while (lines.next()) |line| {
            const pair = std.mem.cutScalar(u8, line, ':') orelse continue;
            const name = std.mem.trim(u8, pair[0], " \t");
            if (!std.mem.endsWith(u8, name, key)) continue;
            const prefix = name[0 .. name.len - key.len];
            if (prefix.len == 0) continue;
            const rank: u8 = if (std.mem.eql(u8, prefix, "*")) 1 else if (std.mem.eql(u8, prefix[0 .. prefix.len - 1], label)) switch (prefix[prefix.len - 1]) {
                '.' => 3,
                '*' => 2,
                else => continue,
            } else continue;
            if (rank >= priority) {
                priority = rank;
                best = std.mem.trim(u8, pair[1], " \t\r");
            }
        }
    }
    return best;
}

fn decimal(s: *Str) ?u16 {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s.*[n])) n += 1;
    const value = std.fmt.parseInt(u16, s.*[0..n], 10) catch return null;
    s.* = s.*[n..];
    return value;
}

// xattach uses both dimensions or neither. Negative offsets are
// relative to the screen edge regardless of the window dimensions.
fn geometry(defaults: *XDefaults, spec: Str, screen: Size) void {
    var s = if (std.mem.startsWith(u8, spec, "=")) spec[1..] else spec;
    var result = defaults.*;
    var width: ?u16 = null;
    if (s.len != 0 and std.ascii.isDigit(s[0])) width = decimal(&s) orelse return;
    if (s.len != 0 and (s[0] == 'x' or s[0] == 'X')) {
        s = s[1..];
        const height = decimal(&s) orelse return;
        if (width) |w| {
            if (w == 0 or height == 0) return;
            result.size = .{ .w = w, .h = height };
            result.placement.mode = .geometry;
        }
    }
    for ([_]*i32{ &result.placement.x, &result.placement.y }, [_]u16{ screen.w, screen.h }) |pos, limit| {
        if (s.len == 0) break;
        const negative = s[0] == '-';
        if (!negative and s[0] != '+') return;
        s = s[1..];
        const n = decimal(&s) orelse return;
        pos.* = if (negative) @as(i32, limit) - n else n;
    }
    if (s.len == 0) defaults.* = result;
}

fn xResources(screen: *@import("xwindow.zig"), io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, label: ?Str, defaults: *XDefaults) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    const q = @import("xclient.zig").Query{ .w = screen, .a = alloc };
    // GetProperty lengths are in units of four bytes. Read the whole
    // resource database up to the X client reply limit.
    const local = try q.intern("SCREEN_RESOURCES");
    var dbs = [2]Str{ "", "" };
    for ([_]u32{ local, 23 }, 0..) |atom, i| {
        const reply = try q.ask(20, &.{ screen.root, atom, 0, 0, 65536 }, "");
        var data = reply.data;
        if (atom == 23 and reply.msg[1] == 0) {
            const home = env.get("HOME") orelse break;
            const path = try std.fs.path.join(alloc, &.{ home, ".Xdefaults" });
            data = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(262144)) catch break;
        }
        dbs[i] = data;
    }
    if (resource(dbs, "Xft", "dpi")) |value| defaults.dpi = @import("strtol.zig").atoi(value);
    if (label) |name| {
        if (resource(dbs, name, "geometry")) |value| geometry(defaults, value, .{ .w = screen.root_width, .h = screen.root_height });
    }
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
    const defaults = try xDefaults(io, a, env, null);
    const dpi = defaults.dpi orelse 133;
    return .{ .size = defaults.size, .dpi = if (dpi > 0 and dpi <= 2048) dpi else 133 };
}

// Keep an absent resource distinct from a configured value. libdraw
// applications and the devdraw protocol use different fallback DPIs.
pub fn xDefaults(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, label: ?Str) !XDefaults {
    var screen: @import("xwindow.zig") = undefined;
    try screen.openHidden(io, a, env);
    defer screen.close();
    var defaults = XDefaults{ .size = screenFraction(screen.root_width, screen.root_height) };
    xResources(&screen, io, a, env, label, &defaults) catch {};
    return defaults;
}

test "devdraw startup size limits wide and tall desktops" {
    const expect = std.testing.expectEqual;
    try expect(Size{ .w = 900, .h = 600 }, screenFraction(1280, 800));
    try expect(Size{ .w = 600, .h = 900 }, screenFraction(800, 1280));
    try expect(Size{ .w = 768, .h = 576 }, screenFraction(1024, 768));
}
