// This code was taken from 9front repository (https://code.9front.org/hg/plan9front).
// It is subject to license from 9front, below is a reproduction of the license.
//
// Copyright (c) 20XX 9front
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
const std = @import("std");
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Point = d.Point;
const Pt = d.Pt;
const width = 700;
const height = 520;
const panel = height - 20;
const colors = [_]u32{
    0x000000, 0xffffff, 0x68372b, 0x70a4b2, 0x6f3d86, 0x588d43, 0x352879, 0xb8c76f,
    0x6f4f25, 0x433900, 0x9a6759, 0x444444, 0x6c6c6c, 0x9ad284, 0x6c5eb5, 0x959595,
};
fn disc(im: Image, p: Point, r: i32, ink: u32) void {
    var y = -r;
    while (y <= r) : (y += 1) {
        var x = -r;
        while (x <= r) : (x += 1) {
            if (x * x + y * y > r * (r + 1)) continue;
            const q = d.addpt(p, Pt(x, y));
            if (d.ptinrect(q, im.r)) im.put(q, ink);
        }
    }
}
fn line(im: Image, from: Point, to: Point, r: i32, ink: u32) void {
    var p = from;
    const dx: i32 = @intCast(@abs(to.x - p.x));
    const dy: i32 = -@as(i32, @intCast(@abs(to.y - p.y)));
    var err = dx + dy;
    while (true) {
        disc(im, p, r, ink);
        if (d.eqpt(p, to)) break;
        const twice = err * 2;
        if (twice >= dy) {
            err += dy;
            p.x += if (p.x < to.x) @as(i32, 1) else -1;
        }
        if (twice <= dx) {
            err += dx;
            p.y += if (p.y < to.y) @as(i32, 1) else -1;
        }
    }
}
// Queue the first matching pixel of each neighboring span. This keeps a
// large uniform region from consuming a stack frame for every pixel.
fn flood(a: Alloc, im: Image, p: Point, ink: u32) !void {
    const old = im.pixel(p);
    if (ink == old) return;
    var stack: std.ArrayList(Point) = .empty;
    defer stack.deinit(a);
    try stack.append(a, p);
    while (stack.pop()) |seed| {
        if (im.pixel(seed) != old) continue;
        var x = seed.x;
        while (x > im.r.min.x and im.pixel(Pt(x - 1, seed.y)) == old) x -= 1;
        var spans = [_]bool{ false, false };
        while (x < im.r.max.x and im.pixel(Pt(x, seed.y)) == old) : (x += 1) {
            im.put(Pt(x, seed.y), ink);
            for ([_]i32{ -1, 1 }, &spans) |delta, *span| {
                const q = Pt(x, seed.y + delta);
                const connected = d.ptinrect(q, im.r) and im.pixel(q) == old;
                if (connected and !span.*) try stack.append(a, q);
                span.* = connected;
            }
        }
    }
}
const Editor = struct {
    a: Alloc,
    canvas: ?Image = null,
    history: std.ArrayList(?Image) = .empty,
    bytes: usize = 0,
    ink: usize = 0,
    back: usize = 1,
    brush: i32 = 1,
    zoom: i32 = 1,
    origin: Point = Pt(width / 2, panel / 2),
    last: Point = Pt(width / 2, panel / 2),
    buttons: u32 = 0,
    size: Point = Pt(width, height),
    fn panelY(e: *const Editor) i32 {
        return @max(0, e.size.y - 20);
    }
    fn brushStart(e: *const Editor) i32 {
        return @max(@divTrunc(e.size.x, 2), e.size.x - 220);
    }
    fn middle(e: *const Editor) Point {
        return Pt(@divTrunc(e.size.x, 2), @divTrunc(e.panelY(), 2));
    }
    fn resize(e: *Editor, size: Point) void {
        const old = e.middle();
        e.size = size;
        e.origin = d.addpt(e.origin, d.subpt(e.middle(), old));
    }
    fn deinit(e: *Editor) void {
        if (e.canvas) |*im| im.deinit();
        for (e.history.items) |*item| if (item.*) |*im| im.deinit();
        e.history.deinit(e.a);
    }
    fn remember(e: *Editor) !void {
        try e.history.ensureUnusedCapacity(e.a, 1);
        while (e.history.items.len != 0 and (e.history.items.len >= 1024 or e.bytes >= 64 * 1024 * 1024)) {
            var expired = e.history.orderedRemove(0);
            if (expired) |*im| {
                e.bytes -= im.data.len;
                im.deinit();
            }
        }
        if (e.canvas) |im| e.bytes += im.data.len;
        e.history.appendAssumeCapacity(e.canvas);
        e.canvas = null;
    }
    fn undo(e: *Editor) void {
        if (e.history.items.len == 0) return;
        if (e.canvas) |*im| im.deinit();
        e.canvas = e.history.pop().?;
        if (e.canvas) |im| e.bytes -= im.data.len;
    }
    fn expand(e: *Editor, r: d.Rectangle, save: bool) !void {
        var area = r;
        if (e.canvas) |im| {
            d.combinerect(&area, im.r);
            if (!save and d.eqrect(area, im.r)) return;
        }
        if (@as(i64, d.Dx(area)) * d.Dy(area) > 64 * 1024 * 1024) return error.CanvasTooLarge;
        var fresh = try Image.init(e.a, area, if (e.canvas) |im| im.chan else d.XRGB32);
        errdefer fresh.deinit();
        fresh.fill((colors[e.back] << 8) | 255);
        if (e.canvas) |im| try mem.memimagedraw(fresh, im.r, im, im.r.min, null, Pt(0, 0), .S);
        if (save) try e.remember() else if (e.canvas) |*im| im.deinit();
        e.canvas = fresh;
    }
    fn center(e: *Editor) void {
        e.origin = e.middle();
        if (e.canvas) |im| {
            const mid = d.addpt(im.r.min, Pt(@divTrunc(d.Dx(im.r), 2), @divTrunc(d.Dy(im.r), 2)));
            e.origin = d.subpt(e.origin, d.mulpt(mid, e.zoom));
        }
    }
    fn point(e: *const Editor, p: Point) Point {
        const rel = d.subpt(p, e.origin);
        return Pt(@divFloor(rel.x, e.zoom), @divFloor(rel.y, e.zoom));
    }
    fn setZoom(e: *Editor, z: i32) void {
        const p = e.point(e.last);
        e.zoom = std.math.clamp(z, 1, 4096);
        e.origin = d.subpt(e.last, d.mulpt(p, e.zoom));
    }
    fn mouse(e: *Editor, p: Point, buttons: u32) !bool {
        const down = buttons & 7;
        const start = down != e.buttons;
        defer {
            e.last = p;
            e.buttons = down;
        }
        if (down == 0) return false;
        if (p.y >= e.panelY() and p.y < e.size.y and p.x >= 0 and p.x < e.size.x) {
            const split = e.brushStart();
            if (p.x >= split) e.brush = @divTrunc((p.x - split) * 11, e.size.x - split) else {
                const i: usize = @intCast(@divTrunc(p.x * @as(i32, colors.len), split));
                if (down == 1) e.ink = i else if (down == 2) e.back = i;
            }
            return true;
        }
        if (down == 4) {
            if (!start) e.origin = d.addpt(e.origin, d.subpt(p, e.last));
            return !start;
        }
        if (down != 1 and down != 2) return false;
        const target = e.point(p);
        const color = if (down == 1) e.ink else e.back;
        if (e.brush == 10) {
            if (!start) return false;
            if (e.canvas == null or !d.ptinrect(target, e.canvas.?.r)) {
                e.back = color;
                return true;
            }
            try e.expand(e.canvas.?.r, true);
            const im = e.canvas.?;
            try flood(e.a, im, target, mem.encode(im.chan, (colors[color] << 8) | 255));
        } else {
            const from = if (start) target else e.point(e.last);
            if (!start and d.eqpt(target, from)) return false;
            var r = d.insetrect(d.canonrect(d.Rpt(from, target)), -e.brush);
            r.max = d.addpt(r.max, Pt(1, 1));
            try e.expand(r, start);
            const im = e.canvas.?;
            line(im, from, target, e.brush, mem.encode(im.chan, (colors[color] << 8) | 255));
        }
        return true;
    }
    fn present(e: *Editor, screen: Image) void {
        const split: usize = @intCast(e.brushStart());
        const top: usize = @intCast(e.panelY());
        const w: usize = @intCast(e.size.x);
        for (0..@intCast(e.size.y)) |row| for (0..w) |col| {
            const p = Pt(@intCast(col), @intCast(row));
            var value = colors[e.back];
            if (row < top) {
                if (e.canvas) |im| {
                    const q = e.point(p);
                    if (d.ptinrect(q, im.r)) value = im.rgba(q) >> 8;
                }
            } else if (col < split) {
                const index = col * colors.len / split;
                if (index != e.ink or row >= top + 6) value = colors[index];
            } else if ((col - split) * 11 / (w - split) == 10 and (e.brush != 10 or row >= top + 6)) value = colors[e.ink];
            screen.put(p, value);
        };
        for (0..10) |i| {
            const b: i32 = @intCast(i);
            const cx = split + (2 * i + 1) * (w - split) / 22;
            disc(screen, Pt(@intCast(cx), e.panelY() + if (e.brush == b) @as(i32, 13) else 10), @min(b, @as(i32, @intCast((w - split) / 22))), colors[e.ink]);
        }
    }
    fn load(e: *Editor, io: Io, path: Str) !void {
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var input = file.readerStreaming(io, &buf);
        var im = try mem.readmemimage(e.a, &input.interface);
        errdefer im.deinit();
        try e.replace(im);
    }
    fn replace(e: *Editor, im: Image) !void {
        if (d.Dx(im.r) > 65536 or d.Dy(im.r) > 65536 or @abs(im.r.min.x) > 100000 or @abs(im.r.min.y) > 100000) return error.CanvasTooLarge;
        if (e.canvas != null) try e.remember();
        e.canvas = im;
        e.center();
    }
    fn feed(io: Io, file: Io.File, im: Image) !void {
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var stream = file.writerStreaming(io, &buf);
        try mem.writememimage(im, &stream.interface);
        try stream.interface.flush();
    }
    fn pipeline(e: *Editor, io: Io, env: *const std.process.Environ.Map, mode: u8, command: Str) !void {
        const source = mode != '<';
        const sink = mode != '>';
        if (source and e.canvas == null) return error.EmptyCanvas;
        const bin = try std.process.executableDirPathAlloc(io, e.a);
        defer e.a.free(bin);
        const nine = try std.fs.path.join(e.a, &.{ bin, if (@import("builtin").os.tag == .windows) "9.exe" else "9" });
        defer e.a.free(nine);
        var child = try std.process.spawn(io, .{
            .argv = &.{ nine, "rc", "-c", command },
            .environ_map = env,
            .stdin = if (source) .pipe else .ignore,
            .stdout = if (sink) .pipe else .ignore,
        });
        defer child.kill(io);
        // Read and write concurrently. A filter can fill stdout while it
        // is still waiting for input that is larger than the pipe buffer.
        var task = if (source) try io.concurrent(feed, .{ io, child.stdin.?, e.canvas.? }) else null;
        if (task != null) child.stdin = null;
        defer if (task) |*sender| sender.cancel(io) catch {};
        var result: ?Image = null;
        errdefer if (result) |*im| im.deinit();
        if (sink) {
            var buf: [8192]u8 = undefined;
            var input = child.stdout.?.readerStreaming(io, &buf);
            result = try mem.readmemimage(e.a, &input.interface);
            _ = try input.interface.discardRemaining();
        }
        if (task) |*sender| try sender.await(io);
        if (!(try child.wait(io)).success()) return error.FilterFailed;
        if (result) |im| try e.replace(im);
    }
    fn write(e: *Editor, io: Io, path: Str) !void {
        const im = e.canvas orelse return error.EmptyCanvas;
        const file = try Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var output = file.writerStreaming(io, &buf);
        try mem.writememimage(im, &output.interface);
        try output.interface.flush();
    }
};
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    if (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))) return error.Usage;
    var editor = Editor{ .a = a };
    defer editor.deinit();
    var filename: std.ArrayList(u8) = .empty;
    defer filename.deinit(a);
    if (args.len == 1) {
        try editor.load(io, args[0]);
        try filename.appendSlice(a, args[0]);
    }
    var win: @import("window.zig").Window = undefined;
    try win.openResizable(io, a, env, "paint", width, height);
    defer win.close();
    var screen = try Image.init(a, d.Rect(0, 0, width, height), d.XRGB32);
    defer screen.deinit();
    var cmd: std.ArrayList(u8) = .empty;
    defer cmd.deinit(a);
    var dirty = true;
    while (true) {
        if (dirty) {
            editor.present(screen);
            try win.present(screen);
            dirty = false;
        }
        switch (try win.event()) {
            .close => return 0,
            .ignored => if (win.takeResize()) |dims| {
                const next = try Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
                screen.deinit();
                screen = next;
                editor.resize(Pt(dims.w, dims.h));
                dirty = true;
            },
            .expose => try win.present(screen),
            .mouse => |m| if (cmd.items.len == 0) {
                dirty = try editor.mouse(Pt(m.x, m.y), m.buttons);
            },
            .key => |key| {
                if (cmd.items.len > 0) {
                    switch (key) {
                        27 => cmd.clearRetainingCapacity(),
                        8, 127 => {
                            _ = cmd.pop();
                        },
                        10 => {
                            const path = std.mem.trim(u8, cmd.items[1..], " \t");
                            if (path.len != 0) {
                                const op = cmd.items[0];
                                const result = switch (op) {
                                    'r' => editor.load(io, path),
                                    'w' => editor.write(io, path),
                                    else => editor.pipeline(io, env, op, path),
                                };
                                result catch |err| {
                                    try win.label(@errorName(err));
                                    cmd.clearRetainingCapacity();
                                    continue;
                                };
                                if (op == 'r' or op == 'w') {
                                    filename.clearRetainingCapacity();
                                    try filename.appendSlice(a, path);
                                }
                                dirty = true;
                            }
                            cmd.clearRetainingCapacity();
                        },
                        32...126 => if (cmd.items.len < 4096) try cmd.append(a, @intCast(key)),
                        else => {},
                    }
                } else switch (key) {
                    'q', 127 => return 0,
                    '<', '>', '|' => try cmd.appendSlice(a, &.{ @intCast(key), ' ' }),
                    'w', 'r' => {
                        try cmd.appendSlice(a, &.{ @intCast(key), ' ' });
                        try cmd.appendSlice(a, filename.items);
                    },
                    '0'...'9' => editor.brush = @intCast(key - '0'),
                    'f' => editor.brush = 10,
                    'u' => editor.undo(),
                    'c' => if (editor.canvas != null) try editor.remember(),
                    '+' => editor.setZoom(editor.zoom * 2),
                    '-' => editor.setZoom(@divTrunc(editor.zoom, 2)),
                    27 => {
                        editor.zoom = 1;
                        editor.center();
                    },
                    else => continue,
                }
                try win.label(if (cmd.items.len == 0) "paint" else cmd.items);
                dirty = cmd.items.len == 0;
            },
        }
    }
}
test "drag expands in every direction and one undo reverts the entire stroke" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const p = e.origin;
    _ = try e.mouse(p, 1);
    _ = try e.mouse(d.addpt(p, Pt(-8, 3)), 1);
    _ = try e.mouse(p, 0);
    try t.expect(d.eqrect(e.canvas.?.r, d.Rect(-9, -1, 2, 5)));
    try t.expectEqual(0, e.canvas.?.pixel(Pt(-8, 3)));
    _ = try e.mouse(p, 2);
    _ = try e.mouse(p, 0);
    try t.expectEqual(0xffffff, e.canvas.?.pixel(Pt(0, 0)));
    e.undo();
    try t.expectEqual(0, e.canvas.?.pixel(Pt(0, 0)));
    e.undo();
    try t.expect(e.canvas == null);
}
test "flood fill respects barriers and zoom pins the cursor to canvas coordinates" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator, .brush = 10 };
    defer e.deinit();
    try e.expand(d.Rect(-3, -4, 4, 3), false);
    line(e.canvas.?, Pt(0, -4), Pt(0, 2), 0, 0);
    const p = d.addpt(e.origin, Pt(-2, -2));
    _ = try e.mouse(p, 1);
    try t.expectEqual(0, e.canvas.?.pixel(Pt(-3, 2)));
    try t.expectEqual(0xffffff, e.canvas.?.pixel(Pt(3, 2)));
    e.setZoom(8);
    try t.expect(d.eqpt(Pt(-2, -2), e.point(p)));
}

test "odd and narrow window resizes preserve the canvas center and palette bounds" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const anchor = e.point(e.middle());
    for ([_]i32{ 1, 17, 247, 701 }) |w| {
        e.resize(Pt(w, 60));
        try t.expectEqual(anchor, e.point(e.middle()));
        var canvas = try Image.init(t.allocator, d.Rect(0, 0, w, 60), d.XRGB32);
        defer canvas.deinit();
        for (0..@intCast(w)) |x| {
            _ = try e.mouse(Pt(@intCast(x), 45), 1);
            try t.expect(e.brush <= 10 and e.ink < colors.len);
        }
        e.present(canvas);
    }
}
