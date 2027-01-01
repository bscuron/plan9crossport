const std = @import("std");
const Io = std.Io;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Size = @import("imageview.zig").Size;
const Window = @import("window.zig").Window;
const metadata = @import("metadata.zig");

fn usage() u8 {
    std.debug.print("usage: img [-W winsize] [file]\n", .{});
    return 1;
}

// img.c uses S at the image origin, with no zoom or centering.
fn redraw(canvas: mem.Image, im: mem.Image) !void {
    canvas.fill(0xffffffff);
    try mem.memimagedraw(canvas, d.Rect(0, 0, d.Dx(im.r), d.Dy(im.r)), im, im.r.min, null, d.ZP, .S);
}

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: []const u8, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var spec: ?[]const u8 = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const opt = args[0];
        args = args[1..];
        if (std.mem.eql(u8, opt, "--")) break;
        if (opt[1] != 'W') return usage();
        const value = if (opt.len > 2) opt[2..] else blk: {
            if (args.len == 0) return usage();
            defer args = args[1..];
            break :blk args[0];
        };
        spec = value;
    }
    if (args.len > 1) return usage();
    const title = if (args.len == 0) "img" else args[0];
    const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, title, .{}) catch |err| {
        std.debug.print("{s}: open {s}: {s}\n", .{ name, title, metadata.errorText(metadata.pathError(io, title, err)) });
        return 1;
    };
    defer if (args.len != 0) file.close(io);
    // An explicit -W opens the display before reading from the input
    // stream, including when the producer has not sent the header yet.
    var win: Window = undefined;
    var opened = false;
    defer if (opened) win.close();
    var dims: Size = undefined;
    if (spec) |value| {
        dims = try @import("window.zig").openSized(&win, io, a, env, name, title, value) orelse return 1;
        opened = true;
    }
    var buf: [8192]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    var diagnostic: mem.ReadDiagnostic = .{ .display = true };
    var im = mem.readWithDiagnostic(a, &input.interface, &diagnostic) catch |err| {
        const reason = if (input.err) |failure| metadata.errorText(failure) else diagnostic.message(err);
        std.debug.print("{s}: readimage: {s}\n", .{ name, reason });
        return 1;
    };
    defer im.deinit();
    if (!opened) {
        dims = .{
            .w = @intCast(@min(d.Dx(im.r), 8192)),
            .h = @intCast(@min(d.Dy(im.r), 8192)),
        };
        try win.openResizable(io, a, env, title, dims.w, dims.h);
        opened = true;
    }
    var canvas = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer canvas.deinit();
    try redraw(canvas, im);
    try win.present(canvas);
    while (true) switch (try win.event()) {
        .close => return 0,
        .key => |key| if (key == 'q' or key == 127) return 0,
        .expose => try win.present(canvas),
        .ignored => if (win.takeResize()) |s| {
            const next = try mem.Image.init(a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
            canvas.deinit();
            canvas = next;
            try redraw(canvas, im);
            try win.present(canvas);
        },
        else => {},
    };
}

test "img clips at native size and leaves unused space white" {
    const t = std.testing;
    var im = try mem.Image.init(t.allocator, d.Rect(-3, 8, -1, 10), d.XRGB32);
    defer im.deinit();
    im.fill(0x123456ff);
    im.put(im.r.min, 0xff0000);
    var canvas = try mem.Image.init(t.allocator, d.Rect(0, 0, 1, 3), d.XRGB32);
    defer canvas.deinit();
    try redraw(canvas, im);
    try t.expectEqual(@as(u32, 0xff0000ff), canvas.rgba(d.ZP));
    try t.expectEqual(@as(u32, 0x123456ff), canvas.rgba(d.Pt(0, 1)));
    try t.expectEqual(@as(u32, 0xffffffff), canvas.rgba(d.Pt(0, 2)));
}
