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
const utf = @import("utf.zig");
const metadata = @import("metadata.zig");
const Image = mem.Image;
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Point = d.Point;
const Pt = d.Pt;
const width = 900;
const height = 600;
const unload_limit = 8000;
const colors = [_]u32{
    0x000000, 0xffffff, 0x68372b, 0x70a4b2, 0x6f3d86, 0x588d43, 0x352879, 0xb8c76f,
    0x6f4f25, 0x433900, 0x9a6759, 0x444444, 0x6c6c6c, 0x9ad284, 0x6c5eb5, 0x959595,
};
fn box(im: Image, area: d.Rectangle, color: u32) void {
    var r = area;
    if (!d.rectclip(&r, im.r)) return;
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) im.put(Pt(x, y), color);
    }
}
fn paletteTile(a: Alloc, ink: u32) !Image {
    var color = try Image.init(a, d.Rect(0, 0, 1, 1), d.RGB24);
    color.put(d.ZP, ink);
    color.repl = true;
    color.clipr = d.Rect(-0x3fffffff, -0x3fffffff, 0x3fffffff, 0x3fffffff);
    return color;
}
fn stroke(im: Image, from: Point, to: Point, radius: i32, ink: u32) !void {
    var color = try paletteTile(im.a, ink);
    defer color.deinit();
    if (!d.eqpt(from, to)) try mem.memline(im, from, to, 1, 1, radius, color, d.ZP, .SoverD);
    try mem.memellipse(im, to, radius, radius, -1, color, d.ZP, .SoverD);
}
// Resume paint.c's recursive fillscan without putting one call frame on
// the machine stack per scanline. For each adjacent row it checks the
// seed and pixels to its left, then starts again just right of the seed.
const FillScan = struct {
    p: Point,
    x: i32,
    pass: u8 = 0,

    fn next(s: *FillScan, mask: Image) ?Point {
        while (s.pass < 4) {
            const y = s.p.y + @as(i32, if (s.pass < 2) -1 else 1);
            const q = Pt(s.x, y);
            if (d.ptinrect(q, mask.r) and mask.pixel(Pt(s.x, s.p.y)) != 0) {
                s.x += if (s.pass % 2 == 0) @as(i32, -1) else 1;
                return q;
            }
            s.pass += 1;
            s.x = s.p.x + s.pass % 2;
        }
        return null;
    }
};

fn flood(a: Alloc, im: Image, p: Point, ink: u32) !void {
    const r = d.rectsubpt(im.r, im.r.min);
    const seed = d.subpt(p, im.r.min);
    // unloadimage cannot read an RGB24 scanline wider than 8000 bytes.
    if (d.Dx(r) > unload_limit / 3) return;
    var scan = try Image.init(a, d.Rect(0, 0, r.max.x, 1), d.RGB24);
    defer scan.deinit();
    var mask = try Image.init(a, r, d.GREY1);
    defer mask.deinit();
    const pixel = d.Rect(0, 0, 1, 1);
    try mem.memimagedraw(scan, pixel, im, p, null, d.ZP, .SoverD);
    const old = scan.pixel(d.ZP);
    var cached: i32 = -1;
    var stack: std.ArrayList(FillScan) = .empty;
    defer stack.deinit(a);
    var pending: ?Point = seed;
    while (pending) |q| {
        if (mask.pixel(q) == 0) {
            if (cached != q.y) {
                try mem.memimagedraw(scan, scan.r, im, Pt(im.r.min.x, im.r.min.y + q.y), null, d.ZP, .SoverD);
                cached = q.y;
            }
            var x = q.x;
            while (x >= 0 and scan.pixel(Pt(x, 0)) == old) : (x -= 1) mask.put(Pt(x, q.y), 1);
            x = q.x + 1;
            while (x < r.max.x and scan.pixel(Pt(x, 0)) == old) : (x += 1) mask.put(Pt(x, q.y), 1);
            try stack.append(a, .{ .p = q, .x = q.x });
        }
        pending = null;
        while (stack.items.len > 0) {
            pending = stack.items[stack.items.len - 1].next(mask);
            if (pending != null) break;
            _ = stack.pop();
        }
    }
    // The palette is a replicated RGB24 source, including when the
    // destination stores ignored bytes, alpha, or packed grey samples.
    var color = try paletteTile(a, ink);
    defer color.deinit();
    try mem.memimagedraw(im, im.r, color, d.ZP, mask, d.ZP, .SoverD);
}
const Editor = struct {
    a: Alloc,
    canvas: ?Image = null,
    filename: std.ArrayList(u8) = .empty,
    image_error: [256]u8 = undefined,
    image_error_len: usize = 0,
    history: std.ArrayList(?Image) = .empty,
    next_patch: u10 = 0,
    nundo: usize = 0,
    ink: usize = 0,
    back: usize = 1,
    brush: i32 = 1,
    zoom: i32 = 1,
    origin: Point = Pt(width / 2, height / 2),
    last: Point = Pt(width / 2, height / 2),
    drag: u32 = 0,
    segment: ?d.Rectangle = null,
    waiting_release: bool = false,
    size: Point = Pt(width, height),
    // drawpal anchors eleven square brush cells at the lower right.
    // On a narrow window the leftmost cells simply fall outside the clip.
    const cell = 20;
    fn panelY(e: *const Editor) i32 {
        return e.size.y - cell;
    }
    fn brushStart(e: *const Editor) i32 {
        return e.size.x - 11 * cell;
    }
    fn middle(e: *const Editor) Point {
        return Pt(@divTrunc(e.size.x, 2), @divTrunc(e.size.y, 2));
    }
    fn resize(e: *Editor, size: Point) void {
        e.size = size;
        // eresized refreshes the palette and keeps the drawing at spos.
    }
    fn deinit(e: *Editor) void {
        if (e.canvas) |*im| im.deinit();
        for (e.history.items) |*item| if (item.*) |*im| im.deinit();
        e.history.deinit(e.a);
        e.filename.deinit(e.a);
    }
    // Each drag saves only the area of each segment. As in paint.c,
    // restore up to sixteen patches per u, stopping at a stroke marker.
    fn push(e: *Editor, item: ?Image) !void {
        // paint.c counts both stroke boundaries and images in its 1024
        // slots. A large fill must not evict smaller earlier strokes.
        const index = e.next_patch;
        if (index == e.history.items.len) {
            try e.history.append(e.a, item);
        } else {
            if (e.history.items[index]) |*expired| expired.deinit();
            e.history.items[index] = item;
        }
        e.next_patch +%= 1;
        e.nundo = @min(e.nundo + 1, 1024);
    }
    fn remember(e: *Editor) !void {
        // Both clear and Readimage use save(canvas->r, 1). A drawn
        // patch can differ from the source even for the same channel,
        // e.g. writebyte discards the palette field of m8a8.
        if (e.canvas) |*im| {
            try e.save(im.r, true);
            im.deinit();
            e.canvas = null;
        }
    }
    fn save(e: *Editor, r: d.Rectangle, mark: bool) !void {
        const im = e.canvas.?;
        var patch = try Image.init(e.a, r, im.chan);
        errdefer patch.deinit();
        try mem.memimagedraw(patch, r, im, r.min, null, d.ZP, .S);
        if (mark) try e.push(null);
        try e.push(patch);
    }
    fn undo(e: *Editor) !void {
        for (0..16) |_| {
            if (e.nundo == 0) return;
            e.nundo -= 1;
            e.next_patch -%= 1;
            const slot = &e.history.items[e.next_patch];
            var patch = slot.* orelse return;
            slot.* = null;
            if (e.canvas == null or e.canvas.?.chan != patch.chan) {
                if (e.canvas) |*im| im.deinit();
                e.canvas = patch;
            } else {
                defer patch.deinit();
                try e.expand(patch.r);
                // restore draws a patch onto the existing same-channel
                // canvas. Transparent samples leave newer pixels intact.
                try mem.memimagedraw(e.canvas.?, patch.r, patch, patch.r.min, null, d.ZP, .SoverD);
            }
        }
    }
    fn expand(e: *Editor, r: d.Rectangle) !void {
        var area = r;
        if (e.canvas) |im| {
            d.combinerect(&area, im.r);
            if (d.eqrect(area, im.r)) return;
        }
        if (@as(i64, d.Dx(area)) * d.Dy(area) > 64 * 1024 * 1024) return error.CanvasTooLarge;
        var fresh = try Image.init(e.a, area, if (e.canvas) |im| im.chan else d.XRGB32);
        errdefer fresh.deinit();
        // A drag along the edge grows the canvas on every mouse sample.
        // Copy native screen pixels by scanline instead of compositing the
        // entire previous drawing through RGBA for each new column.
        if (fresh.chan == d.XRGB32) {
            const row = fresh.data[0..fresh.stride];
            var x: usize = 0;
            while (x < row.len) : (x += 4) std.mem.writeInt(u32, row[x..][0..4], colors[e.back], .little);
            var offset = fresh.stride;
            while (offset < fresh.data.len) : (offset += fresh.stride) @memcpy(fresh.data[offset..][0..fresh.stride], row);
        } else fresh.fill((colors[e.back] << 8) | 255);
        if (e.canvas) |*im| {
            if (fresh.chan == d.XRGB32) {
                const delta = d.subpt(im.r.min, area.min);
                var dest = @as(usize, @intCast(delta.y)) * fresh.stride + @as(usize, @intCast(delta.x)) * 4;
                var src: usize = 0;
                while (src < im.data.len) : (src += im.stride) {
                    @memcpy(fresh.data[dest..][0..im.stride], im.data[src..][0..im.stride]);
                    dest += fresh.stride;
                }
            } else try mem.memimagedraw(fresh, im.r, im.*, im.r.min, null, Pt(0, 0), .S);
            im.deinit();
        }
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
        if (z < 1 or z > 4096 or z == e.zoom) return;
        const p = e.point(e.last);
        e.zoom = z;
        e.origin = d.subpt(e.last, d.mulpt(p, e.zoom));
    }
    fn cancelDrag(e: *Editor) void {
        e.drag = 0;
        e.waiting_release = false;
        e.segment = null;
    }
    fn mouse(e: *Editor, p: Point, buttons: u32) !bool {
        e.segment = null;
        const down = buttons & 7;
        defer e.last = p;
        // paint.c reads the rest of a stroke or pan before testing the
        // palette again. The button transition ends that inner loop.
        if (e.waiting_release) {
            e.waiting_release = down != 0;
            return false;
        }
        const start = e.drag == 0;
        if (!start and down != e.drag) {
            e.drag = 0;
            return false;
        }
        if (down == 0) return false;
        if (start and p.y >= e.panelY() and p.y < e.size.y and p.x >= 0 and p.x < e.size.x) {
            const split = e.brushStart();
            if (p.x >= split) e.brush = @divTrunc(p.x - split, cell) else {
                const i: usize = @intCast(@divTrunc(p.x * @as(i32, colors.len), split));
                if (down == 1) e.ink = i else if (down == 2) e.back = i;
            }
            return true;
        }
        if (down == 4) {
            e.drag = down;
            if (start or e.canvas == null or d.eqpt(p, e.last)) return false;
            e.origin = d.addpt(e.origin, d.subpt(p, e.last));
            return true;
        }
        if (down != 1 and down != 2) return false;
        const target = e.point(p);
        const color = if (down == 1) e.ink else e.back;
        if (e.brush == 10) {
            if (e.canvas == null or !d.ptinrect(target, e.canvas.?.r)) {
                e.back = color;
                return true;
            }
            e.waiting_release = true;
            try e.save(e.canvas.?.r, true);
            const im = e.canvas.?;
            try flood(e.a, im, target, colors[color]);
        } else {
            e.drag = down;
            const from = if (start) target else e.point(e.last);
            if (!start and d.eqpt(target, from)) return false;
            var r = d.insetrect(d.canonrect(d.Rpt(from, target)), -e.brush);
            r.max = d.addpt(r.max, Pt(1, 1));
            const previous = if (e.canvas) |im| im.r else d.ZR;
            try e.expand(r);
            try e.save(r, start);
            const im = e.canvas.?;
            try stroke(im, from, target, e.brush, colors[color]);
            // With a limited palette, newly allocated background can
            // quantize to a different color outside the stroke rectangle.
            if (im.chan == d.XRGB32 or d.eqrect(previous, im.r)) e.segment = r;
        }
        return true;
    }
    // Both update(nil) and update(&r) draw from a finite canvas. Use
    // libmemdraw's scanline conversions here: a direct read of a channel
    // such as r8 supplies its byte to all three screen components.
    fn presentSegment(e: *const Editor, screen: Image, r: d.Rectangle) !?d.Rectangle {
        if (e.panelY() <= 0) return null;
        var area = d.Rpt(d.addpt(e.origin, d.mulpt(r.min, e.zoom)), d.addpt(e.origin, d.mulpt(r.max, e.zoom)));
        if (!d.rectclip(&area, d.Rect(0, 0, e.size.x, e.panelY()))) return null;
        const first = e.point(area.min);
        const last = e.point(d.subpt(area.max, Pt(1, 1)));
        const extent = d.addpt(d.subpt(last, first), Pt(1, 1));
        const native = d.Rpt(area.min, d.addpt(area.min, extent));
        box(screen, native, colors[e.back]);
        const im = e.canvas.?;
        if (e.zoom == 1) {
            try mem.memimagedraw(screen, native, im, first, null, d.ZP, .SoverD);
            return area;
        }

        // zoomdraw passes the source through an image of its own channel
        // before converting to screen pixels. This matters for indexed
        // alpha images whose palette field is ignored on write.
        var tile = try Image.init(e.a, native, im.chan);
        defer tile.deinit();
        try mem.memimagedraw(tile, native, im, first, null, d.ZP, .SoverD);
        try mem.memimagedraw(screen, native, tile, native.min, null, d.ZP, .SoverD);

        // Expand the converted rectangle in place from the far corner.
        // Mapping both clipped edges retains partial zoom cells.
        var y = area.max.y;
        while (y > area.min.y) {
            y -= 1;
            var x = area.max.x;
            while (x > area.min.x) {
                x -= 1;
                const p = Pt(x, y);
                const q = d.addpt(area.min, d.subpt(e.point(p), first));
                screen.put(p, screen.pixel(q));
            }
        }
        return area;
    }
    fn present(e: *Editor, screen: Image) !void {
        const split: usize = @intCast(@max(0, e.brushStart()));
        const top: usize = @intCast(@max(0, e.panelY()));
        const w: usize = @intCast(e.size.x);
        screen.fill((colors[e.back] << 8) | 255);
        if (e.canvas) |im| _ = try e.presentSegment(screen, im.r);
        for (top..@intCast(e.size.y)) |row| for (0..w) |col| {
            const p = Pt(@intCast(col), @intCast(row));
            var value = colors[e.back];
            if (col < split) {
                const index = ((col + 1) * colors.len - 1) / split;
                if (index != e.ink or p.y >= e.panelY() + cell / 3) value = colors[index];
            } else if (p.x >= e.size.x - cell and (e.brush != 10 or p.y >= e.panelY() + cell / 3)) value = colors[e.ink];
            screen.put(p, value);
        };
        for (0..10) |i| {
            const b: i32 = @intCast(i);
            const cx = e.brushStart() + b * cell + cell / 2;
            const p = Pt(cx, e.panelY() + if (e.brush == b) @as(i32, 13) else cell / 2);
            try stroke(screen, p, p, b, colors[e.ink]);
        }
    }
    fn readImage(e: *Editor, input: *Io.File.Reader) !Image {
        var diagnostic: mem.ReadDiagnostic = .{ .display = true };
        return mem.readWithDiagnostic(e.a, &input.interface, &diagnostic) catch |err| {
            const reason = if (input.err) |failure| metadata.errorText(failure) else diagnostic.message(err);
            e.imageError("readimage", reason);
            return error.ReadImage;
        };
    }
    fn imageError(e: *Editor, operation: Str, reason: Str) void {
        const message = std.fmt.bufPrint(&e.image_error, "{s}: {s}", .{ operation, reason }) catch unreachable;
        e.image_error_len = message.len;
    }
    fn errorText(e: *const Editor, err: anyerror) Str {
        if (err == error.ReadImage or err == error.WriteImage) return e.image_error[0..e.image_error_len];
        return metadata.errorText(err);
    }
    fn load(e: *Editor, io: Io, path: Str) !void {
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| return metadata.pathError(io, path, err);
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var input = file.readerStreaming(io, &buf);
        // paint remembers the opened path even if readimage fails. Only
        // a successfully decoded bitmap changes the canvas or undo stack.
        try e.filename.replaceRange(e.a, 0, e.filename.items.len, path);
        var im = try e.readImage(&input);
        errdefer im.deinit();
        try e.replace(im);
    }
    fn replace(e: *Editor, im: Image) !void {
        if (d.Dx(im.r) > 65536 or d.Dy(im.r) > 65536 or @abs(im.r.min.x) > 100000 or @abs(im.r.min.y) > 100000) return error.CanvasTooLarge;
        if (e.canvas != null) try e.remember();
        e.canvas = im;
        e.center();
    }
    fn writeImage(io: Io, file: Io.File, im: Image) !void {
        // libdraw writeimage uses unloadimage, whose readback buffer
        // requires at least one entire scanline to fit in 8000 bytes.
        if (d.bytesperline(im.r, im.depth) > unload_limit) return error.ImageTooWide;
        var buf: [8192]u8 = undefined;
        var stream = file.writerStreaming(io, &buf);
        mem.writememimage(im, &stream.interface) catch |err| return stream.err orelse err;
        stream.interface.flush() catch |err| return stream.err orelse err;
    }
    fn saveImage(e: *Editor, io: Io, file: Io.File) !void {
        const im = e.canvas orelse return;
        writeImage(io, file, im) catch |err| {
            e.imageError("writeimage", if (err == error.ImageTooWide) "unloadimage: image too wide" else metadata.errorText(err));
            return error.WriteImage;
        };
    }
    fn feed(io: Io, file: Io.File, im: Image) void {
        defer file.close(io);
        // paint's separate writer for | exits without reporting errors.
        // A filter can intentionally ignore its input and send an image.
        writeImage(io, file, im) catch {};
    }
    fn pipeline(e: *Editor, io: Io, env: *const std.process.Environ.Map, mode: u8, command: Str) !void {
        const source = mode != '<';
        const sink = mode != '>';
        if (mode == '|' and e.canvas == null) return;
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
        if (!sink) {
            const file = child.stdin.?;
            child.stdin = null;
            defer file.close(io);
            try e.saveImage(io, file);
        }
        // The duplex filter must send the canvas concurrently with the
        // read: either side may fill a pipe before consuming any input.
        var task = if (mode == '|') try io.concurrent(feed, .{ io, child.stdin.?, e.canvas.? }) else null;
        if (task != null) child.stdin = null;
        defer if (task) |*sender| sender.cancel(io);
        var result: ?Image = null;
        errdefer if (result) |*im| im.deinit();
        if (sink) {
            var buf: [8192]u8 = undefined;
            var input = child.stdout.?.readerStreaming(io, &buf);
            result = try e.readImage(&input);
            // readimage consumes one image, then paint closes the pipe.
            child.stdout.?.close(io);
            child.stdout = null;
        }
        if (task) |*sender| sender.await(io);
        // Reap the shell. paint uses the transfer result regardless of rc status.
        _ = try child.wait(io);
        if (result) |im| try e.replace(im);
    }
    fn write(e: *Editor, io: Io, path: Str) !void {
        const file = Io.Dir.cwd().createFile(io, path, .{
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o660),
        }) catch |err| return metadata.pathError(io, path, err);
        defer file.close(io);
        try e.filename.replaceRange(e.a, 0, e.filename.items.len, path);
        try e.saveImage(io, file);
    }
};
// paint/eenter.c anchors the baseline area above the initial mouse
// position. The outer two pixels may be clipped at a window edge.
const Font = @import("font.zig").Font;
const Entry = struct {
    anchor: Point,
    buf: [1024]u8 = undefined,
    n: usize = 0,
    tick: usize = 0,
    message: ?Str = null,
    down: bool = false,
    const Action = enum { edit, submit, cancel };

    fn start(p: Point, key: u32, filename: Str) Entry {
        var e = Entry{ .anchor = p };
        const c = if (key == 127) 'q' else key;
        if ((c == 'w' or c == 'r') and filename.len != 0) {
            // paint.c uses snprint, which stops at the first rune that
            // will not fit and converts malformed filename bytes via %s.
            e.n = @import("format.zig").snprint(&e.buf, "%C %s", &.{ .{ .uint = c }, .{ .str = filename } }) catch unreachable;
            e.tick = e.n;
        } else if (c > 32 and c < 127) e.insert(@intCast(c));
        return e;
    }
    fn insert(e: *Entry, r: u21) void {
        var bytes: [4]u8 = undefined;
        const l = utf.runetochar(&bytes, r);
        if (e.n + l >= e.buf.len) return;
        std.mem.copyBackwards(u8, e.buf[e.tick + l .. e.n + l], e.buf[e.tick..e.n]);
        @memcpy(e.buf[e.tick..][0..l], bytes[0..l]);
        e.tick += l;
        e.n += l;
    }
    fn left(e: *Entry) void {
        if (e.tick == 0) return;
        e.tick -= 1;
        while (e.tick > 0 and e.buf[e.tick] & 0xc0 == 0x80) e.tick -= 1;
    }
    fn keypress(e: *Entry, k: u32) Action {
        if (e.message != null) return .cancel;
        switch (k) {
            4, 10 => return .submit,
            21, 27 => {
                if (e.n == 0) return .cancel;
                e.n = 0;
                e.tick = 0;
            },
            1, 0xf00d => e.tick = 0,
            5, 0xf018 => e.tick = e.n,
            0xf011 => e.left(),
            0xf012 => if (e.tick < e.n) {
                e.tick += std.unicode.utf8ByteSequenceLength(e.buf[e.tick]) catch unreachable;
            },
            23 => {
                while (e.tick != 0) {
                    e.left();
                    if (e.tick == 0 or std.mem.findScalar(u8, " !\"#$%&'()*+,-./:;<=>?@`[\\]^{|}~", e.buf[e.tick - 1]) != null) break;
                }
                e.n = e.tick;
            },
            8 => {
                const old = e.tick;
                e.left();
                std.mem.copyForwards(u8, e.buf[e.tick..], e.buf[old..e.n]);
                e.n -= old - e.tick;
            },
            else => if (k >= 32 and k != 127 and (k & 0xff00) != 0xf000 and (k & 0xff00) != 0xf800 and k <= 0x10ffff) {
                e.insert(@intCast(k));
            },
        }
        return .edit;
    }
    fn bounds(e: *Entry, font: *Font, screen: d.Rectangle) !d.Rectangle {
        const w = try font.stringWidth(e.message orelse "Cmd ") + try font.stringWidth(e.buf[0..e.n]) + 8;
        const h = font.height + 8;
        const x = @min(screen.max.x - w, @max(screen.min.x, e.anchor.x - 4));
        const y = @min(screen.max.y - h, @max(screen.min.y, e.anchor.y + 4 - h));
        return d.insetrect(d.Rect(x, y, x + w, y + h), -2);
    }
    fn label(im: Image, font: *Font, p: *Point, text: Str, ink: u32) !void {
        // A bad channel string in a readimage error can contain arbitrary bytes.
        var rest = text;
        while (@import("utf.zig").decode(rest)) |r| {
            rest = rest[r.width..];
            const g = try font.glyph(r.value) orelse continue;
            g.render(im, p.*, im.r, ink);
            p.x += g.advance;
        }
    }
    fn draw(e: *Entry, font: *Font, im: Image) !void {
        const r = try e.bounds(font, im.r);
        box(im, r, 0x8888cc);
        box(im, d.insetrect(r, 2), 0xe2e2f2);
        var p = d.addpt(r.min, Pt(6, 6));
        try label(im, font, &p, e.message orelse "Cmd ", 0x8888ccff);
        if (e.message != null) return;
        try label(im, font, &p, e.buf[0..e.tick], 0xff);
        const bottom = p.y + font.height;
        box(im, d.Rect(p.x - 1, p.y, p.x + 2, p.y + 3), 0);
        box(im, d.Rect(p.x, p.y, p.x + 1, bottom), 0);
        box(im, d.Rect(p.x - 1, bottom - 3, p.x + 2, bottom), 0);
        try label(im, font, &p, e.buf[e.tick..e.n], 0xff);
    }
    fn mouse(e: *Entry, font: *Font, screen: d.Rectangle, p: Point, buttons: u32) !Action {
        const r = try e.bounds(font, screen);
        if (!d.ptinrect(p, r)) {
            e.down = false;
            return .edit;
        }
        if (buttons & 7 == 0) return if (e.down) .submit else .edit;
        e.down = true;
        var x = r.min.x + 6 + try font.stringWidth("Cmd");
        if (e.message == null and p.x >= x) {
            e.down = false;
            x += try font.runeWidth(' ');
            e.tick = 0;
            while (utf.decode(e.buf[e.tick..e.n])) |rune| {
                x += try font.runeWidth(rune.value);
                if (x > p.x) break;
                e.tick += rune.width;
            }
        }
        return .edit;
    }
};

fn usage(name: Str) u8 {
    std.debug.print("usage: {s} [ file ]\n", .{name});
    return 1;
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, name: Str, argv: []const [:0]const u8) !u8 {
    var args = argv;
    if (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        if (!std.mem.eql(u8, args[0], "--")) return usage(name);
        args = args[1..];
    }
    if (args.len > 1) return usage(name);
    var editor = Editor{ .a = a };
    defer editor.deinit();
    if (args.len == 1) editor.load(io, args[0]) catch |err| {
        const prefix: Str = if (err == error.ReadImage) "" else "open: ";
        std.debug.print("{s}: {s}{s}\n", .{ name, prefix, editor.errorText(err) });
        return 1;
    };
    var win: @import("window.zig").Window = undefined;
    try win.openResizable(io, a, env, "paint", width, height);
    defer win.close();
    if (@import("builtin").os.tag == .windows) win.notify_capture_loss = true;
    var screen = try Image.init(a, d.Rect(0, 0, width, height), d.XRGB32);
    defer screen.deinit();
    const spec = env.get("font") orelse "*default*";
    var font = Font.open(io, a, spec) catch try Font.open(io, a, "*default*");
    defer font.deinit();
    var entry: ?Entry = null;
    var dirty = true;
    while (true) {
        if (dirty) {
            try editor.present(screen);
            if (entry) |*e| try e.draw(&font, screen);
            try win.present(screen);
            dirty = false;
        }
        const event = try win.event();
        // WM_CAPTURECHANGED has no pointer coordinates. End the grab
        // without moving the zoom anchor or connecting the next press.
        if (@import("builtin").os.tag == .windows and event == .mouse and event.mouse.cancelled) {
            editor.cancelDrag();
            if (entry) |*e| e.down = false;
            continue;
        }
        if (entry) |*e| {
            const action: ?Entry.Action = switch (event) {
                .key => |k| e.keypress(k),
                .mouse => |m| blk: {
                    editor.last = Pt(m.x, m.y);
                    if (m.buttons & 7 == 0 and !e.down) continue;
                    break :blk try e.mouse(&font, screen.r, editor.last, m.buttons);
                },
                else => null,
            };
            if (action) |act| {
                dirty = true;
                if (act == .edit) continue;
                if (act == .submit and e.n > 0) {
                    const text = e.buf[0..e.n];
                    if (std.mem.eql(u8, text, "q")) return 0;
                    const path = std.mem.trimStart(u8, text[1..], " \t");
                    if (path.len != 0) {
                        const result = switch (text[0]) {
                            'r' => editor.load(io, path),
                            'w' => editor.write(io, path),
                            '<', '>', '|' => editor.pipeline(io, env, text[0], path),
                            else => {},
                        };
                        result catch |err| {
                            entry = .{ .anchor = editor.last, .message = editor.errorText(err) };
                            continue;
                        };
                    }
                }
                entry = null;
                continue;
            }
        }
        switch (event) {
            .close => return 0,
            .ignored => if (win.takeResize()) |dims| {
                const next = try Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
                screen.deinit();
                screen = next;
                editor.resize(Pt(dims.w, dims.h));
                dirty = true;
            },
            .expose => try win.present(screen),
            .mouse => |m| {
                dirty = try editor.mouse(Pt(m.x, m.y), m.buttons);
                if (editor.segment) |r| {
                    dirty = false;
                    const area = try editor.presentSegment(screen, r) orelse continue;
                    if (@import("builtin").os.tag == .windows) {
                        try win.presentRows(screen, @intCast(area.min.y), @intCast(d.Dy(area)));
                    } else try win.present(screen);
                }
            },
            .key => |key| {
                if (editor.drag != 0 or editor.waiting_release) {
                    editor.cancelDrag();
                    continue;
                }
                switch (key) {
                    '0'...'9' => editor.brush = @intCast(key - '0'),
                    'f' => editor.brush = 10,
                    'u' => try editor.undo(),
                    'c' => if (editor.canvas != null) try editor.remember(),
                    '+' => editor.setZoom(editor.zoom * 2),
                    '-' => editor.setZoom(@divTrunc(editor.zoom, 2)),
                    27 => {
                        editor.zoom = 1;
                        editor.center();
                    },
                    else => entry = Entry.start(editor.last, key, editor.filename.items),
                }
                dirty = true;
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
    try e.undo();
    try t.expectEqual(0, e.canvas.?.pixel(Pt(0, 0)));
    try e.undo();
    try t.expectEqual(d.Rect(-9, -1, 2, 5), e.canvas.?.r);
    try t.expectEqual(0xffffff, e.canvas.?.pixel(Pt(-8, 3)));
    try t.expectEqual(0xffffff, e.canvas.?.pixel(Pt(0, 0)));
    try t.expectEqual(0, e.nundo);
}
test "flood fill respects barriers and zoom pins the cursor to canvas coordinates" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator, .brush = 10 };
    defer e.deinit();
    try e.expand(d.Rect(-3, -4, 4, 3));
    try stroke(e.canvas.?, Pt(0, -4), Pt(0, 2), 0, 0);
    const p = d.addpt(e.origin, Pt(-2, -2));
    _ = try e.mouse(p, 1);
    try t.expectEqual(0, e.canvas.?.pixel(Pt(-3, 2)));
    try t.expectEqual(0xffffff, e.canvas.?.pixel(Pt(3, 2)));
    e.setZoom(8);
    try t.expect(d.eqpt(Pt(-2, -2), e.point(p)));
}

test "odd and narrow window resizes preserve the canvas origin and palette bounds" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const anchor = e.origin;
    for ([_]i32{ 1, 17, 247, 701 }) |w| {
        e.resize(Pt(w, 60));
        try t.expectEqual(anchor, e.origin);
        var canvas = try Image.init(t.allocator, d.Rect(0, 0, w, 60), d.XRGB32);
        defer canvas.deinit();
        for (0..@intCast(w)) |x| {
            _ = try e.mouse(Pt(@intCast(x), 45), 1);
            try t.expect(e.brush <= 10 and e.ink < colors.len);
        }
        try e.present(canvas);
    }
}

test "Cmd editing keeps UTF-8 boundaries and requires confirmation for q" {
    const t = std.testing;
    var e = Entry.start(Pt(80, 50), 'w', "λ.png");
    try t.expectEqualStrings("w λ.png", e.buf[0..e.n]);
    _ = e.keypress(1);
    for (0..3) |_| _ = e.keypress(0xf012);
    try t.expectEqual(4, e.tick);
    _ = e.keypress(8);
    _ = e.keypress('漢');
    try t.expectEqualStrings("w 漢.png", e.buf[0..e.n]);
    _ = e.keypress(0xf011);
    try t.expectEqual(2, e.tick);
    _ = e.keypress(5);
    _ = e.keypress(23);
    try t.expectEqualStrings("w 漢.", e.buf[0..e.n]);
    try t.expectEqual(.edit, e.keypress(27));
    try t.expectEqual(.cancel, e.keypress(27));
    e = Entry.start(Pt(10, 20), 127, "");
    try t.expectEqualStrings("q", e.buf[0..e.n]);
    try t.expectEqual(.submit, e.keypress(10));
}

test "Cmd fits the window, accepts a mouse caret and submits on the label" {
    const t = std.testing;
    var f = try Font.openAt(t.io, t.allocator, "src", "*default*");
    defer f.deinit();
    var e = Entry.start(Pt(360, 250), '>', "");
    const area = d.Rect(0, 0, 400, 300);
    const r = try e.bounds(&f, area);
    try t.expectEqual(d.Rect(345, 229, 402, 256), r);
    _ = try e.mouse(&f, area, Pt(388, 240), 1);
    try t.expectEqual(0, e.tick);
    try t.expectEqual(.edit, try e.mouse(&f, area, Pt(388, 240), 0));
    _ = try e.mouse(&f, area, Pt(355, 240), 1);
    try t.expectEqual(.submit, try e.mouse(&f, area, Pt(355, 240), 0));
}

test "Paint keeps the last 512 marked snapshots across undo ring wrap" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const r = d.Rect(0, 0, 1, 1);
    try e.expand(r);
    for (0..515) |i| {
        e.canvas.?.put(d.ZP, @intCast(i));
        try e.save(r, true);
    }
    try t.expectEqual(1024, e.nundo);
    for (0..512) |i| {
        try e.undo();
        try t.expectEqual(514 - i, e.canvas.?.pixel(d.ZP));
    }
    try e.undo();
    try t.expectEqual(3, e.canvas.?.pixel(d.ZP));
    try e.save(r, true);
    e.canvas.?.put(d.ZP, 42);
    try e.undo();
    try t.expectEqual(3, e.canvas.?.pixel(d.ZP));
}

test "Paint restores a long drag in sixteen-patch batches" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator, .brush = 0 };
    defer e.deinit();
    for (0..18) |i| _ = try e.mouse(d.addpt(e.origin, Pt(@intCast(i), 0)), 1);
    try e.undo();
    const im = e.canvas.?;
    try t.expectEqual(0, im.pixel(Pt(1, 0)));
    try t.expectEqual(0xffffff, im.pixel(Pt(2, 0)));
    try e.undo();
    try t.expectEqual(0xffffff, im.pixel(Pt(1, 0)));
    try t.expectEqual(0, e.nundo);
}

test "Paint drags keep drawing and panning beneath the palette until release" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const p = Pt(890, e.panelY() - 20);
    const q = Pt(890, e.panelY() + 5);
    _ = try e.mouse(p, 1);
    _ = try e.mouse(q, 1);
    _ = try e.mouse(q, 0);
    try t.expectEqual(1, e.brush);
    try t.expectEqual(0, e.canvas.?.pixel(e.point(q)));
    const before = e.origin;
    _ = try e.mouse(Pt(p.x, q.y - 7), 4);
    _ = try e.mouse(q, 4);
    _ = try e.mouse(q, 0);
    try t.expectEqual(before.y + 7, e.origin.y);
    _ = try e.mouse(q, 1);
    _ = try e.mouse(q, 0);
    try t.expectEqual(10, e.brush);
    _ = try e.mouse(Pt(p.x, p.y + 7), 1);
    _ = try e.mouse(Pt(700, q.y), 1);
    _ = try e.mouse(q, 0);
    try t.expectEqual(10, e.brush);
}

test "incremental drag frames match a full redraw across zoom, edges and palette" {
    const t = std.testing;
    const bounds = d.Rect(0, 0, 121, 91);
    var actual = try Image.init(t.allocator, bounds, d.XRGB32);
    defer actual.deinit();
    var expected = try Image.init(t.allocator, bounds, d.XRGB32);
    defer expected.deinit();
    for ([_]i32{ 1, 2, 8 }) |zoom| {
        var e = Editor{ .a = t.allocator, .origin = Pt(55, 47), .zoom = zoom, .ink = 3, .back = 4 };
        defer e.deinit();
        e.resize(bounds.max);
        try e.present(actual);
        for ([_]Point{ Pt(54, 29), Pt(71, 43), Pt(67, 58), Pt(41, 68), Pt(-8, 87), Pt(-35, 99), Pt(130, -9) }) |p| {
            try t.expect(try e.mouse(p, 1));
            if (try e.presentSegment(actual, e.segment.?)) |r| {
                try t.expect(r.min.y >= 0 and r.max.y <= e.panelY());
            }
            try e.present(expected);
            try t.expectEqualSlices(u8, expected.data, actual.data);
        }
        _ = try e.mouse(e.last, 0);
        try t.expect(e.segment == null);
    }
}

test "sparse drags match paint.c at each zoom and stop before the release sample" {
    const t = std.testing;
    // Reference rows from libmemdraw using paint.c's Enddisc line and
    // endpoint ellipse at the four canvas samples below.
    const rows = [_]u32{
        0x01800000, 0x03e00000, 0x03f80000, 0x00fe0006, 0x003f000f, 0x000fc01f,
        0x0003f03c, 0x0000fcf8, 0x00003ff0, 0x00000fe0, 0x000007f0, 0x00001ffc,
        0x00003ffc, 0x00007ff8, 0x0000ffe0, 0x0003ff00, 0x0003f800, 0x00018000,
    };
    for ([_]i32{ 1, 2, 8 }) |zoom| {
        var e = Editor{ .a = t.allocator, .zoom = zoom, .ink = 3 };
        defer e.deinit();
        for ([_]Point{ Pt(-12, -8), Pt(9, 3), Pt(-4, 7), Pt(11, -5) }) |sample| {
            const p = d.addpt(e.origin, d.mulpt(sample, zoom));
            try t.expect(try e.mouse(p, 1));
            // Moving within one magnified pixel must not create another
            // undo patch or discard the previous segment's endpoint.
            try t.expect(!try e.mouse(d.addpt(p, Pt(zoom - 1, zoom - 1)), 1));
        }
        const release = d.addpt(e.origin, d.mulpt(Pt(20, 12), zoom));
        try t.expect(!try e.mouse(release, 0));
        try t.expectEqual(release, e.last);
        try t.expectEqual(0, e.drag);
        try t.expectEqual(5, e.nundo);
        const im = e.canvas.?;
        try t.expectEqual(d.Rect(-13, -9, 13, 9), im.r);
        for (rows, 0..) |row, i| {
            const y = im.r.min.y + @as(i32, @intCast(i));
            var bits: u32 = 0;
            var x = im.r.min.x;
            while (x < im.r.max.x) : (x += 1) bits = (bits << 1) | @intFromBool(im.pixel(Pt(x, y)) == colors[e.ink]);
            try t.expectEqual(row, bits);
        }
        try e.undo();
        try t.expectEqual(0, e.nundo);
        try t.expectEqual(colors[e.back], im.pixel(Pt(-12, -8)));
    }
}

test "empty canvas panning and zoom limits preserve the next stroke position" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const origin = e.origin;
    _ = try e.mouse(origin, 4);
    _ = try e.mouse(Pt(20, 50), 4);
    _ = try e.mouse(Pt(80, 40), 0);
    try t.expectEqual(origin, e.origin);
    e.setZoom(4096);
    const anchor = e.origin;
    _ = try e.mouse(Pt(99, 88), 0);
    e.setZoom(8192);
    try t.expectEqual(anchor, e.origin);
}

test "zoomed transparent canvas uses the background for full and incremental redraws" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator, .zoom = 4, .origin = Pt(31, 15), .back = 3 };
    defer e.deinit();
    e.resize(Pt(121, 80));
    const r = d.Rect(-1, -1, 2, 2);
    e.canvas = try Image.init(t.allocator, r, d.RGBA32);
    const im = e.canvas.?;
    im.put(d.ZP, 0x40201080);
    var screen = try Image.init(t.allocator, d.Rpt(d.ZP, e.size), d.XRGB32);
    defer screen.deinit();
    for ([_]bool{ false, true }) |partial| {
        screen.fill(0x000000ff);
        if (partial) {
            _ = try e.presentSegment(screen, r);
        } else try e.present(screen);
        try t.expectEqual(colors[e.back], screen.pixel(Pt(30, 14)));
        // libmemdraw SoverD of premultiplied 0x40201080 on 0x70a4b2ff.
        try t.expectEqual(0x787269, screen.pixel(Pt(31, 15)));
        try t.expectEqual(0x787269, screen.pixel(Pt(34, 18)));
        try t.expectEqual(colors[e.back], screen.pixel(Pt(35, 19)));
    }
    try t.expectEqual(0x40201080, im.pixel(d.ZP));
}

test "capture loss ends the grab without moving the cursor or joining a later stroke" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator, .brush = 0, .zoom = 4 };
    defer e.deinit();
    const p = e.origin;
    const q = d.addpt(p, Pt(40, 0));
    _ = try e.mouse(p, 1);
    e.cancelDrag();
    try t.expectEqual(p, e.last);
    try t.expect(e.segment == null);
    _ = try e.mouse(q, 1);
    _ = try e.mouse(p, 0);
    try t.expectEqual(colors[e.back], e.canvas.?.pixel(Pt(5, 0)));
    try t.expectEqual(colors[e.ink], e.canvas.?.pixel(Pt(10, 0)));
    try e.undo();
    try t.expectEqual(colors[e.back], e.canvas.?.pixel(Pt(10, 0)));
    try t.expectEqual(colors[e.ink], e.canvas.?.pixel(d.ZP));
    e.brush = 10;
    _ = try e.mouse(p, 1);
    try t.expect(e.waiting_release);
    e.cancelDrag();
    try t.expect(!e.waiting_release);
}

test "changing the pressed buttons consumes the transition without extending the stroke" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator, .brush = 0 };
    defer e.deinit();
    const p = e.origin;
    const q = d.addpt(p, Pt(12, 5));
    _ = try e.mouse(p, 1);
    // Wheel flags do not end the drag. A chord does, even before all
    // buttons are released, and its position is not a stroke sample.
    _ = try e.mouse(q, 1 | 8);
    const bounds = e.canvas.?.r;
    try t.expect(!try e.mouse(d.addpt(q, Pt(25, 30)), 3));
    try t.expectEqual(bounds, e.canvas.?.r);
    try t.expectEqual(0, e.drag);
    _ = try e.mouse(q, 2);
    _ = try e.mouse(p, 0);
    try t.expectEqual(colors[e.ink], e.canvas.?.pixel(d.ZP));
    try t.expectEqual(colors[e.back], e.canvas.?.pixel(Pt(12, 5)));
    try e.undo();
    try t.expectEqual(colors[e.ink], e.canvas.?.pixel(Pt(12, 5)));
}

test "paint only replaces the canvas on successful reads and remembers the last opened file" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const raw = "         k8           0           0           4           1 ";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "good", .data = raw ++ "abcd" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "bad", .data = "compressed\n" ++ raw ++ "          2           1 " });
    const good = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "good" });
    defer t.allocator.free(good);
    const bad = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "bad" });
    defer t.allocator.free(bad);
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    try e.load(t.io, good);
    try t.expectEqualStrings(good, e.filename.items);
    try t.expectError(error.ReadImage, e.load(t.io, bad));
    try t.expectEqualStrings("readimage: creadimage: bad maxy 2", e.errorText(error.ReadImage));
    try t.expectEqualStrings(bad, e.filename.items);
    try t.expectEqualStrings("abcd", e.canvas.?.data);
    try t.expectEqual(0, e.nundo);
    try tmp.dir.deleteFile(t.io, "good");
    try t.expectError(error.FileNotFound, e.load(t.io, good));
    try t.expectEqualStrings(bad, e.filename.items);
    try t.expectEqualStrings("abcd", e.canvas.?.data);
}

test "paint truncates a save destination before rejecting a scanline larger than unloadimage" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "picture", .data = "old" });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "picture" });
    defer t.allocator.free(path);
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    e.canvas = try Image.init(t.allocator, d.Rect(0, 0, 2667, 1), d.RGB24);
    try t.expectError(error.WriteImage, e.write(t.io, path));
    try t.expectEqualStrings("writeimage: unloadimage: image too wide", e.errorText(error.WriteImage));
    try t.expectEqualStrings(path, e.filename.items);
    try t.expectEqual(0, (try tmp.dir.statFile(t.io, "picture", .{})).size);
    try t.expectEqual(0, e.nundo);
    try t.expectEqual(8001, e.canvas.?.stride);
}

test "paint clips twenty-pixel brush cells at the left and top window edges" {
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    e.resize(Pt(320, 90));
    _ = try e.mouse(Pt(99, 85), 1);
    try t.expectEqual(15, e.ink);
    _ = try e.mouse(Pt(100, 85), 1);
    try t.expectEqual(0, e.brush);
    _ = try e.mouse(Pt(120, 85), 1);
    try t.expectEqual(1, e.brush);
    e.resize(Pt(130, 16));
    _ = try e.mouse(Pt(0, 10), 1);
    try t.expectEqual(4, e.brush);
    try t.expectEqual(15, e.ink);
    _ = try e.mouse(Pt(110, 10), 1);
    try t.expectEqual(10, e.brush);
    var screen = try Image.init(t.allocator, d.Rpt(d.ZP, e.size), d.XRGB32);
    defer screen.deinit();
    try e.present(screen);
    try t.expectEqual(colors[e.back], screen.pixel(Pt(110, 1)));
    try t.expectEqual(colors[e.ink], screen.pixel(Pt(110, 2)));
    try t.expectEqual(colors[e.ink], screen.pixel(Pt(0, 6)));
}

test "flood compares RGB24 on a translated canvas and applies the RGB palette through a mask" {
    const t = std.testing;
    var im = try Image.init(t.allocator, d.Rect(-3, 6, 3, 7), d.XRGB32);
    defer im.deinit();
    var x: i32 = -3;
    while (x < 3) : (x += 1) im.put(Pt(x, 6), (@as(u32, @intCast(x + 3)) << 24) | 0x5a1e32);
    im.put(Pt(1, 6), 0x045a1e33);
    try flood(t.allocator, im, Pt(0, 6), colors[3]);
    for (0..4) |i| try t.expectEqual(colors[3], im.pixel(Pt(@as(i32, @intCast(i)) - 3, 6)));
    try t.expectEqual(0x045a1e33, im.pixel(Pt(1, 6)));
    try t.expectEqual(0x055a1e32, im.pixel(Pt(2, 6)));
}

test "flood limits the RGB24 scanline even for packed destinations" {
    const t = std.testing;
    for ([_]i32{ 2666, 2667 }) |w| {
        var im = try Image.init(t.allocator, d.Rect(4, 6, w + 4, 7), d.GREY2);
        defer im.deinit();
        im.fill(0xffffffff);
        try flood(t.allocator, im, Pt(1300, 6), 0);
        try t.expectEqual(@as(u32, if (w == 2666) 0 else 3), im.pixel(Pt(1300, 6)));
    }
}

test "paint finite canvas scanline conversion matches native and zoomed C display colors" {
    const t = std.testing;
    for ([_]struct { Str, u32, u32, u32 }{
        .{ "r8", 0x40, 0x404040, 0x404040 },
        .{ "a8", 0x80, 0xffffff, 0xffffff },
        .{ "m8a8", 0x21ff, 0x00eeee, 0 },
        .{ "k4a4", 0x48, 0xbbbbbb, 0xbbbbbb },
        .{ "r8g8b8a8", 0x32280a80, 0xb1a789, 0xb1a789 },
        .{ "a8r8g8b8", 0x8032280a, 0xb1a789, 0xb1a789 },
        .{ "r4g4b4a4", 0x1238, 0x8899aa, 0x8899aa },
        .{ "a1r5g5b5", 0xa463, 0x4a1818, 0x4a1818 },
        .{ "k2", 2, 0xaaaaaa, 0xaaaaaa },
        .{ "k4", 1, 0x111111, 0x111111 },
    }) |case| {
        var e = Editor{ .a = t.allocator, .size = Pt(64, 60) };
        defer e.deinit();
        e.canvas = try Image.init(t.allocator, d.Rect(-3, 6, 3, 9), d.strtochan(case[0]));
        const im = e.canvas.?;
        const pt = Pt(0, 7);
        im.put(pt, case[1]);
        e.center();
        e.last = e.middle();
        var screen = try Image.init(t.allocator, d.Rpt(d.ZP, e.size), d.XRGB32);
        defer screen.deinit();
        try e.present(screen);
        try t.expectEqual(case[2], screen.pixel(e.last));
        e.setZoom(4);
        try e.present(screen);
        const corner = d.addpt(e.last, Pt(3, 3));
        try t.expectEqual(case[3], screen.pixel(corner));
        screen.put(corner, 0x123456);
        _ = try e.presentSegment(screen, d.Rpt(pt, d.addpt(pt, Pt(1, 1))));
        try t.expectEqual(case[3], screen.pixel(corner));
        try t.expectEqual(case[1], im.pixel(pt));
    }
}

test "paint restore blends saved alpha over same-channel pixels" {
    // From paint.c restore(16) with canvas and undo[1] populated via
    // loadimage. No bytes from a DNofill allocation enter this fixture.
    const t = std.testing;
    var e = Editor{ .a = t.allocator };
    defer e.deinit();
    const r = d.Rect(-1, 4, 2, 5);
    e.canvas = try Image.init(t.allocator, r, d.RGBA32);
    const im = e.canvas.?;
    im.put(Pt(-1, 4), 0x32280a80);
    im.put(Pt(0, 4), 0);
    im.put(Pt(1, 4), 0x323c46ff);
    try e.save(r, true);
    im.fill(0x504030ff);
    try e.undo();
    try t.expectEqualSlices(u8, "\xff\x22\x48\x5a\xff\x30\x40\x50\xff\x46\x3c\x32", im.data);
    try t.expectEqual(0, e.nundo);
}

test "clearing or replacing a painted canvas restores a drawn undo patch" {
    // paint.c strokedraw, save and restore with opaque source pixels.
    // Black and white initial patch backgrounds gave identical results.
    const t = std.testing;
    const r = d.Rect(-3, 4, 1, 6);
    for ([_]struct { Str, usize, Str }{
        .{ "m8a8", 0, "\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00" },
        .{ "a8m8", 1, "\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff\x00\xff" },
        .{ "a8r8g8b8", 3, "\x15\x1a\x1f\xff\xb2\xa4\x70\xff\xb2\xa4\x70\xff\xb2\xa4\x70\xff\x65\x6a\x6f\xff\x79\x7e\x83\xff\x8d\x92\x97\xff\xa1\xa6\xab\xff" },
        .{ "k8a8", 0, "\xff\x1a\xff\x96\xff\x96\xff\x96\xff\x42\xff\x4c\xff\x56\xff\x60" },
    }) |case| {
        for ([_]bool{ false, true }) |replace| {
            var e = Editor{ .a = t.allocator };
            defer e.deinit();
            e.canvas = try Image.init(t.allocator, r, d.strtochan(case[0]));
            const im = e.canvas.?;
            for (im.data, 0..) |*b, i| b.* = if (i % (im.depth / 8) == case[1]) 255 else @intCast(21 + 5 * i);
            try stroke(im, Pt(-2, 4), Pt(0, 4), 0, colors[3]);
            if (replace) try e.replace(try Image.init(t.allocator, r, d.GREY8)) else try e.remember();
            try e.undo();
            try t.expectEqual(r, e.canvas.?.r);
            try t.expectEqual(d.strtochan(case[0]), e.canvas.?.chan);
            try t.expectEqualSlices(u8, case[2], e.canvas.?.data);
            try t.expectEqual(0, e.nundo);
        }
    }
}

test "Paint Cmd prefill preserves the complete rune prefix of the remembered name" {
    const t = std.testing;
    // snprint(buf, 1024, "%C %s", command, filename) in paint.c.
    for ([_]struct { Str, Str }{
        .{ "ok.λ", "w ok.λ" },
        .{ "hi\x80.bin", "w hi�.bin" },
        .{ "x\xe2\x82", "w x" },
        .{ "file\xed\xa0\x80.txt", "w file\xed\xa0\x80.txt" },
        .{ "o\xffa.png", "w o�a.png" },
    }) |case| {
        var e = Entry.start(d.ZP, 'w', case[0]);
        try t.expectEqualStrings(case[1], e.buf[0..e.n]);
        try t.expectEqual(e.n, e.tick);
    }
    // Plan 9 also accepts a surrogate rune. Clicking just past it
    // and pressing backspace must remove all three bytes together.
    var font = try Font.openAt(t.io, t.allocator, "src", "*default*");
    defer font.deinit();
    var edit = Entry.start(Pt(20, 50), 'r', "a\xed\xa0\x80b");
    const screen = d.Rect(0, 0, 400, 300);
    const bounds = try edit.bounds(&font, screen);
    const x = bounds.min.x + 6 + try font.stringWidth("Cmd r a\xed\xa0\x80");
    _ = try edit.mouse(&font, screen, Pt(x, bounds.min.y + 7), 1);
    try t.expectEqual(6, edit.tick);
    _ = edit.keypress(8);
    try t.expectEqualStrings("r ab", edit.buf[0..edit.n]);

    var name: [1023]u8 = @splat('a');
    @memcpy(name[1019..], "漢x");
    var e = Entry.start(d.ZP, 'r', &name);
    try t.expectEqual(1021, e.n);
    try t.expectEqualStrings(name[0..1019], e.buf[2..e.n]);
    _ = e.keypress('λ');
    _ = e.keypress('x');
    try t.expectEqual(1023, e.n);
    try t.expectEqualStrings("λ", e.buf[1021..e.n]);
}
