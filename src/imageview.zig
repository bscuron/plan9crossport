// Local X11 viewer shared by native images, page renderers and bitmap filters.
// Retain compressed pages and only keep the current page expanded.
const std = @import("std");
const Window = @import("window.zig").Window;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
pub fn enabled(env: *const Env) bool {
    return @import("window.zig").enabled(env);
}
pub const Size = struct {
    w: u16,
    h: u16,
    pub fn parse(s: Str) !Size {
        var iter = std.mem.tokenizeAny(u8, s, "xX, ");
        var values: [4]i32 = undefined;
        var n: usize = 0;
        while (iter.next()) |item| {
            if (n == 4) return error.InvalidSize;
            values[n] = try std.fmt.parseInt(i16, item, 10);
            n += 1;
        }
        if (n != 2 and n != 4) return error.InvalidSize;
        const w = if (n == 2) values[0] else values[2] - values[0];
        const h = if (n == 2) values[1] else values[3] - values[1];
        if (w < 1 or h < 1 or w > 8192 or h > 8192) return error.InvalidSize;
        return .{ .w = @intCast(w), .h = @intCast(h) };
    }
};
pub const Winsize = struct { name: Str, spec: ?Str = null };

// eresized(0) asks devdraw to resize to each new image. A window
// manager resize (eresized(1)) only repaints the existing image.
fn resizeToImage(win: *Window, bounds: d.Rectangle) !void {
    const width = d.Dx(bounds);
    const height = d.Dy(bounds);
    if (width > 8192 or height > 8192) return;
    try win.requestResize(@intCast(width), @intCast(height));
}

pub const View = struct {
    border: i32 = 0,
    factor: i32 = 8,
    offset: d.Point = d.ZP,
    last: ?d.Point = null,
    pub fn draw(v: View, s: Image, im: Image) void {
        const w = d.Dx(s.r);
        const h = d.Dy(s.r);
        const iw = d.Dx(im.r);
        const ih = d.Dy(im.r);
        for (0..@intCast(h)) |y| {
            const iy = @divFloor((@as(i64, @intCast(y)) - @divTrunc(h, 2) - v.offset.y) * 8, v.factor) + @divTrunc(ih, 2);
            for (0..@intCast(w)) |x| {
                const ix = @divFloor((@as(i64, @intCast(x)) - @divTrunc(w, 2) - v.offset.x) * 8, v.factor) + @divTrunc(iw, 2);
                const dst = d.Pt(@intCast(x), @intCast(y));
                const rgba: u32 = if (ix < 0 or iy < 0 or ix >= iw or iy >= ih) outside: {
                    if (ix >= -v.border and iy >= -v.border and ix < iw + v.border and iy < ih + v.border) break :outside 0x000000ff;
                    break :outside 0xffffffff;
                } else im.rgba(d.addpt(im.r.min, d.Pt(@intCast(ix), @intCast(iy))));
                const color = if (rgba & 255 == 255) rgba else mem.composite(rgba, 0xffffffff, 255, .SoverD);
                s.put(dst, color >> 8);
            }
        }
    }
    fn reset(v: *View, s: Image, im: Image, inset: ?i32) void {
        const margin = inset orelse return v.fit(s, im);
        // The image viewers preserve native scale. YUV alone adds
        // a two-pixel border inside a five-pixel margin.
        v.* = .{
            .offset = d.Pt(margin + @divTrunc(d.Dx(im.r), 2) - @divTrunc(d.Dx(s.r), 2), margin + @divTrunc(d.Dy(im.r), 2) - @divTrunc(d.Dy(s.r), 2)),
            .border = if (margin == 0) 0 else 2,
        };
    }
    pub fn fit(v: *View, s: Image, im: Image) void {
        v.border = 0;
        v.factor = @max(1, @min(8, @min(@divTrunc(d.Dx(s.r) * 8, d.Dx(im.r)), @divTrunc(d.Dy(s.r) * 8, d.Dy(im.r)))));
        v.offset = d.ZP;
    }
};
/// gif.c and jpg.c initialize draw once per operand list. Retain only
/// the window between files, leaving frame storage with each caller.
pub const Session = struct {
    window: Window = undefined,
    dims: ?Size = null,

    pub fn close(session: *Session) void {
        if (session.dims != null) session.window.close();
        session.dims = null;
    }

    pub fn playGif(session: *Session, io: Io, a: Alloc, env: *const Env, data: Str, size: Winsize, delays: []const i32, loops: u16) !bool {
        return playInput(session, io, a, env, "gif", data, size, delays, loops, null, null);
    }

    pub fn follow(session: *Session, io: Io, a: Alloc, env: *const Env, title: Str, size: ?Winsize, source: anytype) !bool {
        return playInput(session, io, a, env, title, "", size, &.{}, 1, source, null);
    }
};

pub fn display(io: Io, a: Alloc, env: *const Env, title: Str, data: Str, size: ?Winsize) !bool {
    return play(io, a, env, title, data, size, &.{}, 1);
}
pub fn play(io: Io, a: Alloc, env: *const Env, title: Str, data: Str, size: ?Winsize, delays: []const i32, loops: u16) !bool {
    var session = Session{};
    defer session.close();
    return playInput(&session, io, a, env, title, data, size, delays, loops, null, null);
}
/// Live sources return a newly owned image or null on clean EOF. Queue at
/// most one decoded frame while handling expose, resize and pause events.
pub fn follow(io: Io, a: Alloc, env: *const Env, title: Str, size: ?Winsize, source: anytype) !bool {
    var session = Session{};
    defer session.close();
    return session.follow(io, a, env, title, size, source);
}
/// Read the next file only when advancing beyond the last visited page.
pub fn browse(io: Io, a: Alloc, env: *const Env, title: Str, size: Winsize, input: anytype) !bool {
    var pages = Io.Writer.Allocating.init(a);
    defer pages.deinit();
    if (!try input.nextPage(&pages.writer)) return false;
    var session = Session{};
    defer session.close();
    return playInput(&session, io, a, env, title, pages.written(), size, &.{}, 1, null, .{ .input = input, .pages = &pages });
}

fn playInput(session: *Session, io: Io, a: Alloc, env: *const Env, title: Str, data: Str, size: ?Winsize, delays: []const i32, loops: u16, source: anytype, files: anytype) !bool {
    const live = @TypeOf(source) != @TypeOf(null);
    if (!live and data.len == 0) return false;
    var src = Io.Reader.fixed(data);
    var im = if (live) try source.frame() orelse return false else try mem.readmemimage(a, &src);
    defer im.deinit();
    const win = &session.window;
    const dims = session.dims orelse if (size) |request|
        try @import("window.zig").openSized(win, io, a, env, request.name, request.name, request.spec orelse "") orelse return error.BadWindowSize
    else default: {
        const natural = Size{ .w = @intCast(std.math.clamp(d.Dx(im.r) +| 14, 96, 960)), .h = @intCast(std.math.clamp(d.Dy(im.r) +| 14, 96, 740)) };
        try win.openResizable(io, a, env, title, natural.w, natural.h);
        break :default natural;
    };
    const inset: ?i32 = if (size == null) null else if (std.mem.eql(u8, title, "yuv")) 7 else 0;
    session.dims = dims;
    const auto_resize = if (size) |request| request.spec == null and inset == 0 else false;
    const first = im.r;
    const gif = delays.len != 0 and std.mem.eql(u8, title, "gif");
    var native_gif = gif;
    if (auto_resize) try resizeToImage(win, first);
    var canvas = try Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer canvas.deinit();
    var view = View{};
    view.reset(canvas, im, inset);
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(a);
    try offsets.append(a, 0);
    var index: usize = 0;
    var repeats: u16 = loops;
    var playing = live or delays.len > 1;
    var loop_done = false;
    var stepping = false;
    var done: Io.Event = .unset;
    var task: ?Io.Future(anyerror!?Image) = null;
    defer if (task) |*pending| {
        if (pending.cancel(io) catch null) |result| {
            var unused = result;
            unused.deinit();
        }
    };
    const Worker = struct {
        fn read(input: @TypeOf(source), context: Io, event: *Io.Event) anyerror!?Image {
            defer event.set(context);
            return input.frame();
        }
    };
    var started = Io.Timestamp.now(io, .awake).toMilliseconds();
    var dirty = true;
    var clear = true;
    while (true) {
        if (dirty) {
            if (native_gif) {
                // gif.c draws with S at the offset from frame zero. Each
                // drawresizewindow replaces the backing store, whereas
                // -W retains pixels outside the new frame until a resize.
                if (clear or auto_resize) canvas.fill(0xffffffff);
                clear = false;
                const offset = d.subpt(im.r.min, first.min);
                const area = d.Rect(offset.x, offset.y, offset.x + d.Dx(first), offset.y + d.Dy(first));
                try mem.memimagedraw(canvas, area, im, im.r.min, null, d.ZP, .S);
            } else view.draw(canvas, im);
            try win.present(canvas);
            dirty = false;
        }
        var direction: i32 = 0;
        if (live and (playing or stepping)) {
            if (task == null) {
                done.reset();
                task = try io.concurrent(Worker.read, .{ source, io, &done });
            }
            if (!try win.waitEvent(0)) {
                if (!done.isSet()) {
                    done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(12) } }) catch |err| switch (err) {
                        error.Timeout => {},
                        else => return err,
                    };
                    continue;
                }
                const frame = task.?.await(io);
                task = null;
                const next = try frame orelse return false;
                const changed = d.Dx(next.r) != d.Dx(im.r) or d.Dy(next.r) != d.Dy(im.r);
                im.deinit();
                im = next;
                // Each incoming field pair invokes eresized(0), even when
                // its dimensions match the previous frame.
                if (auto_resize) try resizeToImage(win, im.r);
                if (changed) view.reset(canvas, im, inset);
                dirty = true;
                stepping = false;
                continue;
            }
        }
        const elapsed = Io.Timestamp.now(io, .awake).toMilliseconds() - started;
        const wait: i32 = if (!live and playing) @intCast(std.math.clamp(delays[index] - elapsed, 0, std.math.maxInt(i32))) else -1;
        if (!live and playing and !try win.waitEvent(wait)) {
            if (index + 1 == delays.len) {
                if (repeats == 1) {
                    playing = false;
                    loop_done = true;
                    continue;
                }
                if (repeats != 0) repeats -= 1;
                index = 0;
                src.seek = 0;
            } else {
                index += 1;
                if (index == offsets.items.len) try offsets.append(a, src.seek);
            }
            const next = try mem.readmemimage(a, &src);
            im.deinit();
            im = next;
            if (auto_resize) try resizeToImage(win, if (gif) first else im.r);
            dirty = true;
            started = Io.Timestamp.now(io, .awake).toMilliseconds();
            continue;
        }
        switch (try win.event()) {
            .ignored => if (win.takeResize()) |s| {
                const next = try Image.init(a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                canvas.deinit();
                canvas = next;
                session.dims = .{ .w = s.w, .h = s.h };
                clear = true;
                native_gif = gif;
                view.reset(canvas, im, inset);
                dirty = true;
                continue;
            },
            .close => return true,
            .expose => try win.present(canvas),
            // gif.c waits for one final key after the loop runs out.
            .key => |key| if (loop_done) return false else switch (key) {
                'q', 127, 4 => return true,
                10 => {
                    if (live or delays.len > 0) return false;
                    direction = 1;
                },
                ' ' => {
                    if (live or delays.len > 1) {
                        playing = !playing;
                        started = Io.Timestamp.now(io, .awake).toMilliseconds();
                    } else if (delays.len == 0) direction = 1;
                },
                'n', 0xf012, 0xf013, 0x80 => if (delays.len != 1) {
                    direction = 1;
                },
                'p', 8, 0xf011, 0xf00f, 0xf00e => direction = -1,
                '+', '=' => {
                    view.factor = @min(512, view.factor * 2);
                    dirty = true;
                },
                '-' => {
                    view.factor = @max(1, @divTrunc(view.factor, 2));
                    dirty = true;
                },
                '1' => {
                    view = .{};
                    dirty = true;
                },
                'f', 27 => {
                    view.fit(canvas, im);
                    dirty = true;
                },
                // The static format viewers use ekbd() to advance on
                // every unbound key. Keep the additional zoom controls.
                else => if (size != null and !live and delays.len == 0) {
                    direction = 1;
                },
            },
            .mouse => |m| {
                const p = d.Pt(m.x, m.y);
                if (m.buttons & 7 != 0) {
                    if (view.last) |prev| {
                        view.offset = d.addpt(view.offset, d.subpt(p, prev));
                        dirty = true;
                    }
                    view.last = p;
                } else view.last = null;
                if (m.buttons & 8 != 0) direction = -1;
                if (m.buttons & 16 != 0) direction = 1;
            },
        }
        // A zoom or pan switches to the shared interactive drawing path.
        if (dirty) native_gif = false;
        if (direction == 0) continue;
        if (live) {
            if (direction > 0) stepping = true;
            continue;
        }
        playing = false;
        if (direction < 0) {
            if (index == 0) continue;
            index -= 1;
        } else {
            if (src.bufferedLen() == 0) {
                if (@TypeOf(files) == @TypeOf(null)) return false;
                const end = src.seek;
                if (!try files.input.nextPage(&files.pages.writer)) return false;
                // The append may have relocated the compressed page buffer.
                src = Io.Reader.fixed(files.pages.written());
                src.seek = end;
            }
            index += 1;
            if (index == offsets.items.len) try offsets.append(a, src.seek);
        }
        src.seek = offsets.items[index];
        const next = try mem.readmemimage(a, &src);
        im.deinit();
        im = next;
        if (auto_resize) try resizeToImage(win, if (gif) first else im.r);
        view.reset(canvas, im, inset);
        dirty = true;
    }
}
test "fit, center and pan account for image origin" {
    const t = std.testing;
    var image = try Image.init(t.allocator, d.Rect(-4, -6, -2, -5), d.RGB24);
    defer image.deinit();
    image.put(image.r.min, 0x00ff00);
    var canvas = try Image.init(t.allocator, d.Rect(0, 0, 4, 3), d.XRGB32);
    defer canvas.deinit();
    var view = View{};
    view.fit(canvas, image);
    view.draw(canvas, image);
    try t.expectEqual(0x00ff00, canvas.pixel(d.Pt(1, 1)));
    view.offset = d.Pt(1, 0);
    view.draw(canvas, image);
    try t.expectEqual(0xffffff, canvas.pixel(d.Pt(1, 1)));
    try t.expectEqual(0x00ff00, canvas.pixel(d.Pt(2, 1)));
    try t.expectEqual(Size{ .w = 300, .h = 200 }, try Size.parse("-10,0,290,200"));
}

test "explicit windows clip at native scale and keep YUV border inside the margin" {
    const t = std.testing;
    var im = try Image.init(t.allocator, d.Rect(0, 0, 32, 24), d.XRGB32);
    defer im.deinit();
    im.fill(0xff0000ff);
    im.put(d.Pt(0, 0), 0x00ff00);
    var canvas = try Image.init(t.allocator, d.Rect(0, 0, 15, 17), d.XRGB32);
    defer canvas.deinit();
    var view = View{};
    view.reset(canvas, im, 0);
    view.draw(canvas, im);
    try t.expectEqual(0x00ff00ff, canvas.rgba(d.Pt(0, 0)));
    try t.expectEqual(0xff0000ff, canvas.rgba(d.Pt(1, 0)));
    view.reset(canvas, im, 7);
    view.draw(canvas, im);
    try t.expectEqual(0xffffffff, canvas.rgba(d.Pt(4, 7)));
    try t.expectEqual(0x000000ff, canvas.rgba(d.Pt(5, 7)));
    try t.expectEqual(0x000000ff, canvas.rgba(d.Pt(6, 7)));
    try t.expectEqual(0x00ff00ff, canvas.rgba(d.Pt(7, 7)));
}
