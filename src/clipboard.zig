// Shared graphical clipboard. A headless devdraw instance keeps its own text.
const std = @import("std");
const os = @import("builtin").os.tag;
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Window = @import("window.zig").Window;
const Env = std.process.Environ.Map;
const X = @import("snarfer.zig");
const Clipboard = @This();
const Str = []const u8;
const Display = struct { io: Io, env: *const Env, window: *Window };
display: ?Display = null,
owner: ?*X.Owner = null,
devdraw: bool = false,
data: std.ArrayList(u8) = .empty,

pub fn attach(c: *Clipboard, io: Io, env: *const Env, window: *Window) void {
    c.display = .{ .io = io, .env = env, .window = window };
}
pub fn deinit(c: *Clipboard, a: Alloc) void {
    if (c.owner) |owner| owner.stop();
    c.data.deinit(a);
}
pub fn write(c: *Clipboard, a: Alloc, text: Str) !void {
    if (c.display) |d| {
        if (os == .windows) return @import("winclip.zig").write(a, d.window.hwnd, text);
        if (os == .macos and d.window.* == .cocoa) {
            const board = try @import("cocoa.zig").Pasteboard.init(false);
            defer board.deinit();
            return board.write(text);
        }
        const next = try X.Owner.start(d.io, a, d.env, text, c.devdraw);
        if (c.owner) |owner| owner.stop();
        c.owner = next;
        return;
    }
    c.data.clearRetainingCapacity();
    try c.data.appendSlice(a, text);
}
pub fn read(c: *Clipboard, a: Alloc) !Str {
    if (c.display) |d| {
        if (os == .windows) try @import("winclip.zig").snarf(a, &c.data) else if (os == .macos and d.window.* == .cocoa) {
            const board = try @import("cocoa.zig").Pasteboard.init(false);
            defer board.deinit();
            try board.read(a, &c.data);
        } else return X.read(d.io, a, d.env, &c.data, c.devdraw, c.owner);
    }
    return c.data.items;
}
