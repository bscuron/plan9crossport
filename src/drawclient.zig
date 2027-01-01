// Tagged wsystype client over the devdraw stdin/stdout transport.
// A reply remains borrowed until the next request on this connection.
const std = @import("std");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Display = @This();

io: Io,
a: Alloc,
child: std.process.Child,
response: std.ArrayList(u8) = .empty,
tag: u8 = 0,
trace: bool = false,
pending: std.EnumSet(Input) = .empty,
ready: [2]Completion = undefined,
ready_count: usize = 0,
image_id: u32 = 0,
screen_id: u32 = 0,
constants: [2]?Image = .{ null, null },
quarter_mask: ?Image = null,
dpi: i32 = 100,
fonts: std.DoublyLinkedList = .{},
subfont_cache: TextFont.LocalFont.SubfontCache,
default_font: ?*TextFont = null,
clicks: ?VisibleClicks = null,
base_image: ?Image = null,
window: ?struct { stack: Screen, image: Image } = null,

pub fn open(io: Io, a: Alloc, argv: []const Str, env: ?*const std.process.Environ.Map, size: Str, title: Str) !Display {
    return openClient(io, a, argv, env, size, title, false);
}

fn openClient(io: Io, a: Alloc, argv: []const Str, env: ?*const std.process.Environ.Map, size: Str, title: Str, trace: bool) !Display {
    var d = Display{ .io = io, .a = a, .trace = trace, .subfont_cache = .{ .a = a, .on_attach = attachSubfont }, .child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .pipe, .stdout = .pipe }) };
    errdefer d.close();
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try putString(&buf.writer, size);
    try putString(&buf.writer, title);
    _ = try d.request(14, buf.written());
    return d;
}

pub const Setup = struct {
    title: Str,
    trace: bool = false,
    size: Str = "",
    font: ?Str = null,
};

/// Initialize image zero and the two replicated constants without
/// creating a window or selecting fonts. The display owns the returned
/// image and preserves its address across getWindow calls.
pub fn initDisplay(d: *Display, io: Io, a: Alloc, argv: []const Str, env: ?*const std.process.Environ.Map, setup: Setup) !*Image {
    d.* = try openClient(io, a, argv, env, setup.size, setup.title, setup.trace);
    errdefer d.close();
    d.base_image = try d.screenImage();
    _ = try d.constant(true);
    _ = try d.constant(false);
    return &d.base_image.?;
}

/// Initialize in place so the window and font retain a stable display
/// address. The caller supplies uninitialized storage and closes it once.
pub fn initDraw(d: *Display, io: Io, a: Alloc, argv: []const Str, env: *const std.process.Environ.Map, setup: Setup) !*Image {
    const base = try d.initDisplay(io, a, argv, env, setup);
    errdefer d.close();
    // geninitdraw registers an independent built-in face before the
    // selected font, even when both names are *default*. Both track DPI.
    const root = env.get("PLAN9");
    _ = if (root) |dir| try d.openFontAt(dir, "*default*") else try d.openFont("*default*");
    // An explicitly provided name (even an empty one) overrides $font.
    const spec = setup.font orelse env.get("font") orelse "*default*";
    d.default_font = if (root) |dir| try d.openFontAt(dir, spec) else try d.openFont(spec);
    const screen = try d.attachWindow(.none, base.*);
    if (std.mem.startsWith(u8, env.get("visibleclicks") orelse "", "1"))
        d.clicks = try VisibleClicks.init(d, screen.chan, d.default_font.?);
    return screen;
}

pub fn close(d: *Display) void {
    d.subfont_cache.clear();
    while (d.fonts.first) |node| {
        const pair: *FontPair = @fieldParentPtr("node", node);
        pair.destroy(true);
    }
    d.response.deinit(d.a);
    d.child.kill(d.io);
    d.* = undefined;
}
fn putString(out: *Io.Writer, s: Str) !void {
    try out.writeInt(u32, std.math.cast(u32, s.len) orelse return error.TooLarge, .big);
    try out.writeAll(s);
}
// One owner drives the connection. Mouse and keyboard reads can each be
// outstanding while it issues draw requests. Reserve their tags so a
// long-running read cannot collide with a wrapped request counter.
pub const Input = enum(u8) {
    mouse = 254,
    key = 253,

    fn kind(input: Input) u8 {
        return switch (input) {
            .mouse => 2,
            .key => 32,
        };
    }
};
pub const Event = union(Input) { mouse: Mouse, key: u32 };
const Completion = struct { input: Input, result: error{ServerError}!Event };

// The client traces the request before the multiplexer assigns its tag.
fn traceMessage(tag: u8, kind: u8, bytes: Str) void {
    const prefix: Str = if (kind & 1 == 0) "<-" else "->";
    const names = [_]Str{
        "unknown",      "Rerror",       "Trdmouse", "Rrdmouse", "Tmoveto",  "Rmoveto",  "Tcursor", "Rcursor",
        "Tbouncemouse", "Rbouncemouse", "Trdkbd",   "Rrdkbd",   "Tlabel",   "Rlabel",   "Tinit",   "Rinit",
        "Trdsnarf",     "Rrdsnarf",     "Twrsnarf", "Rwrsnarf", "Trddraw",  "Rrddraw",  "Twrdraw", "Rwrdraw",
        "Ttop",         "Rtop",         "Tresize",  "Rresize",  "Tcursor2", "Rcursor2", "Tctxt",   "Rctxt",
        "Trdkbd4",      "Rrdkbd4",
    };
    const name = if (kind < names.len) names[kind] else "unknown";
    const header = "{s} tag={d} {s}";
    const fields = .{ prefix, tag, name };
    if (kind == 3) {
        const m = decodeMouse(bytes) catch return;
        return std.debug.print(header ++ " x={d} y={d} buttons={d} msec={d} resized={d}\n", fields ++ .{ m.xy.x, m.xy.y, m.buttons, @as(i32, @bitCast(m.time)), @intFromBool(m.resized) });
    }
    if (bytes.len >= 4) {
        const n = std.mem.readInt(u32, bytes[0..4], .big);
        switch (kind) {
            1 => return std.debug.print(header ++ " error='{s}'\n", fields ++ .{bytes[4..]}),
            4 => if (bytes.len >= 8) return std.debug.print(header ++ " x={d} y={d}\n", fields ++ .{ @as(i32, @bitCast(n)), std.mem.readInt(i32, bytes[4..8], .big) }),
            14 => if (n <= bytes.len - 4) {
                const label_text = payload(bytes[4..][n..]) catch return;
                return std.debug.print(header ++ " label='{s}' winsize='{s}'\n", fields ++ .{ label_text, bytes[4..][0..n] });
            },
            20, 23 => return std.debug.print(header ++ " {d}\n", fields ++ .{n}),
            21, 22 => return std.debug.print(header ++ " {d} {x}\n", fields ++ .{ n, bytes[4..] }),
            33 => if (n <= 0x10ffff) return std.debug.print(header ++ " rune={u}\n", fields ++ .{@as(u21, @intCast(n))}),
            else => {},
        }
    }
    std.debug.print(header ++ "\n", fields);
}

fn send(d: *Display, tag: u8, kind: u8, body: Str) !void {
    if (body.len > 32 * 1024 * 1024 - 6) return error.TooLarge;
    if (d.trace) traceMessage(0, kind, body);
    var header: [6]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], @intCast(6 + body.len), .big);
    header[4] = tag;
    header[5] = kind;
    const input = d.child.stdin.?;
    try input.writeStreamingAll(d.io, &header);
    try input.writeStreamingAll(d.io, body);
}

// Consume exactly one frame. A buffered reader local to this function
// could read ahead into the following reply and lose it on return.
fn receive(d: *Display, waiting: ?u8) !bool {
    var output = d.child.stdout.?.readerStreaming(d.io, &.{});
    var header: [6]u8 = undefined;
    try output.interface.readSliceAll(&header);
    const len = std.mem.readInt(u32, header[0..4], .big);
    if (len < 6 or len > 32 * 1024 * 1024) return error.BadReply;
    try d.response.resize(d.a, len - 6);
    const reply = d.response.items;
    try output.interface.readSliceAll(reply);
    const code = header[5];
    if (d.trace) traceMessage(header[4], code, reply);
    if (waiting) |kind| {
        if (header[4] == d.tag) {
            if (code == 1) return error.ServerError;
            if (code != kind +% 1) return error.BadReply;
            return true;
        }
    }
    const input: Input = switch (header[4]) {
        @backingInt(Input.mouse) => .mouse,
        @backingInt(Input.key) => .key,
        else => return error.BadReply,
    };
    if (!d.pending.contains(input) or d.ready_count == d.ready.len) return error.BadReply;
    if (code != 1 and code != input.kind() + 1) return error.BadReply;
    const result: error{ServerError}!Event = if (code == 1) error.ServerError else switch (input) {
        .mouse => .{ .mouse = try decodeMouse(reply) },
        .key => .{ .key = try decodeKey(reply) },
    };
    d.pending.remove(input);
    d.ready[d.ready_count] = .{ .input = input, .result = result };
    d.ready_count += 1;
    return false;
}

pub fn request(d: *Display, kind: u8, body: Str) !Str {
    d.tag = if (d.tag == 252) 1 else d.tag + 1;
    try d.send(d.tag, kind, body);
    while (!try d.receive(kind)) {}
    return d.response.items;
}

// Idempotent until the reply is consumed, including replies already
// received during another request.
pub fn watch(d: *Display, input: Input) !void {
    if (d.pending.contains(input)) return;
    for (d.ready[0..d.ready_count]) |item| if (item.input == input) return;
    try d.send(@backingInt(input), input.kind(), "");
    d.pending.insert(input);
}

fn waitInput(d: *Display, wanted: ?Input) !Event {
    while (true) {
        for (d.ready[0..d.ready_count], 0..) |item, i| {
            if (wanted != null and wanted.? != item.input) continue;
            d.ready_count -= 1;
            if (i < d.ready_count) d.ready[i] = d.ready[d.ready_count];
            const event = try item.result;
            if (event == .mouse) {
                if (d.clicks) |*clicks| {
                    clicks.xy = event.mouse.xy;
                    clicks.buttons = event.mouse.buttons;
                }
            }
            return event;
        }
        if (d.pending.count() == 0) return error.NoPendingInput;
        _ = try d.receive(null);
    }
}

// Read whichever device replies first, preserving wire order.
pub fn nextEvent(d: *Display) !Event {
    try d.watch(.mouse);
    try d.watch(.key);
    return d.waitInput(null);
}
fn sendData(d: *Display, kind: u8, s: Str) !Str {
    var buf = Io.Writer.Allocating.init(d.a);
    defer buf.deinit();
    try putString(&buf.writer, s);
    return d.request(kind, buf.written());
}
pub fn label(d: *Display, title: Str) !void {
    _ = try d.sendData(12, title);
}
pub fn writeSnarf(d: *Display, text: Str) !void {
    _ = try d.sendData(18, text);
}
fn payload(bytes: Str) !Str {
    if (bytes.len < 4 or std.mem.readInt(u32, bytes[0..4], .big) != bytes.len - 4) return error.BadReply;
    return bytes[4..];
}
pub fn readSnarf(d: *Display) !Str {
    return payload(try d.request(16, ""));
}
pub fn writeDraw(d: *Display, commands: Str) !void {
    const ack = try d.sendData(22, commands);
    if (ack.len != 4 or std.mem.readInt(u32, ack[0..4], .big) != commands.len) return error.ShortWrite;
}
pub fn readDraw(d: *Display, n: u32) !Str {
    var count: [4]u8 = undefined;
    std.mem.writeInt(u32, &count, n, .big);
    const data = try payload(try d.request(20, &count));
    if (data.len > n) return error.BadReply;
    return data;
}
pub fn setDebug(d: *Display, value: u8) !void {
    try d.writeDraw(&.{ 'D', value });
}

pub const default_dpi = 133;
pub fn scaleSize(display: ?*const Display, n: i32) i32 {
    const d = display orelse return n;
    if (d.dpi <= default_dpi) return n;
    return @divTrunc(n *% d.dpi +% (default_dpi / 2), default_dpi);
}

const VisibleClicks = struct {
    labels: Image,
    saved: Image,
    xy: draw.Point = draw.ZP,
    buttons: u32 = 0,

    fn init(d: *Display, chan: u32, font: *TextFont) !VisibleClicks {
        const r = draw.Rect(0, 0, 64, 22);
        const labels = try d.allocImage(r, chan, false, 0xffffffff);
        const black = try d.constant(false);
        for ([_]draw.Rectangle{ r, draw.Rect(0, 0, 22, 22), draw.Rect(42, 0, 64, 22) }) |box|
            try labels.border(box, 1, black, draw.ZP, .SoverD);
        for ([_]Str{ "1", "2", "3" }, 0..) |s, i| {
            const size = try font.measure(.{ .utf8 = s }, 1);
            const p = draw.Pt(10 + 21 * @as(i32, @intCast(i)) - @divTrunc(size.x, 2), 11 - @divTrunc(size.y, 2));
            _ = try font.string(labels, p, r, s, .{ .image = black }, null, .SoverD);
        }
        return .{ .labels = labels, .saved = try d.allocImage(r, chan, false, 0) };
    }

    fn show(c: *const VisibleClicks, screen: Image) !void {
        const r = draw.Rect(c.xy.x -| 32, c.xy.y -| 25, c.xy.x +| 32, c.xy.y -| 3);
        if (!draw.rectXrect(screen.r, r)) return screen.display.writeDraw("v");
        try c.saved.genDraw(c.saved.r, screen, r.min, null, r.min, .S);
        errdefer screen.genDraw(r, c.saved, draw.ZP, null, draw.ZP, .S) catch {};
        for ([_]u32{ 1, 2, 4 }, [_]i32{ 0, 21, 42 }) |button, x| {
            if (c.buttons & button == 0) continue;
            const box = draw.rectaddpt(draw.Rect(x, 0, x + 22, 22), r.min);
            const p = draw.Pt(x, 0);
            try screen.genDraw(box, c.labels, p, null, p, .S);
        }
        // Publish the temporary overlay, then restore the drawing surface
        // without presenting it until the caller's next visible flush.
        try screen.display.writeDraw("v");
        try screen.genDraw(r, c.saved, draw.ZP, null, draw.ZP, .S);
    }
};

// originwindow, freeimage and freescreen can also request a visible
// flush. Insert the overlay before their trailing 'v'.
fn writeVisible(d: *Display, commands: Str) !void {
    std.debug.assert(commands[commands.len - 1] == 'v');
    if (d.clicks) |*clicks| {
        if (clicks.buttons != 0 and d.window != null) {
            if (commands.len > 1) try d.writeDraw(commands[0 .. commands.len - 1]);
            return clicks.show(d.window.?.image);
        }
    }
    try d.writeDraw(commands);
}

pub fn flush(d: *Display) !void {
    try d.writeVisible("v");
}
// libdraw/init.c sets the command buffer size. loadimage reserves
// 64 bytes, while unloadimage has its own smaller readback limit.
const draw_buffer_size = 65500;
const unload_limit = 8000;
// A mem.Image may have row padding. Packed buffers instead preserve
// every byte returned by the server, including pixels outside the edges.
fn transfer(d: *Display, id: u32, r: draw.Rectangle, depth: u8, comptime upload: bool, data: anytype) !usize {
    const memory_image = @TypeOf(data) == mem.Image;
    if (r.min.x > r.max.x or r.min.y > r.max.y) return error.BadRectangle;
    if (r.min.y == r.max.y) return 0;
    const stride = draw.bytesperline(r, depth);
    if (!memory_image) {
        const needed = try std.math.mul(usize, stride, @intCast(@as(i64, r.max.y) - r.min.y));
        if (data.len < needed) return error.EndOfStream;
    }
    const limit: usize = if (upload) draw_buffer_size - 64 else unload_limit;
    if (stride == 0 or stride > limit) return error.InvalidStride;
    const batch = limit / stride;
    var buf = Io.Writer.Allocating.init(d.a);
    defer buf.deinit();
    var y = r.min.y;
    var total: usize = 0;
    while (y < r.max.y) {
        const end: i32 = @intCast(@min(@as(i64, y) + @as(i64, @intCast(batch)), r.max.y));
        const area = draw.Rect(r.min.x, y, r.max.x, end);
        const n = @as(usize, @intCast(end - y)) * stride;
        buf.writer.end = 0;
        try buf.writer.writeByte(if (upload) 'y' else 'r');
        try buf.writer.writeInt(u32, id, .little);
        try writePoint(&buf.writer, area.min);
        try writePoint(&buf.writer, area.max);
        if (upload) {
            if (memory_image) {
                _ = try mem.unloadmemimage(data, area, try buf.writer.writableSlice(n));
            } else try buf.writer.writeAll(data[total..][0..n]);
            total += n;
        }
        try d.writeDraw(buf.written());
        if (!upload) {
            const room = if (memory_image) n else @min(data.len - total, std.math.maxInt(i32));
            const reply = try d.readDraw(@intCast(room));
            if (memory_image) {
                if (reply.len != n) return error.ShortRead;
                _ = try mem.loadmemimage(data, area, reply);
            } else @memcpy(data[total..][0..reply.len], reply);
            total += reply.len;
        }
        y = end;
    }
    return total;
}
pub fn loadImage(d: *Display, id: u32, im: mem.Image) !void {
    _ = try d.transfer(id, im.r, im.depth, true, im);
}
pub fn unloadImage(d: *Display, id: u32, im: mem.Image) !void {
    _ = try d.transfer(id, im.r, im.depth, false, im);
}
// Read one image, leaving any following subfont metrics or images unread.
pub fn readImage(d: *Display, in: *Io.Reader) !Image {
    var diagnostic: mem.ReadDiagnostic = .{ .display = true };
    const header = try mem.readHeader(in, &diagnostic, .auto);
    if (header.compressed) return d.readCompressed(in, header);
    const r = header.r;
    if (r.min.x > r.max.x or r.min.y > r.max.y) return error.BadRectangle;
    // readimage allocates white before reading any pixels. Packed edge
    // bits outside the image are preserved by loadimage.
    const im = try d.allocImage(r, header.chan, false, 0xffffffff);
    errdefer im.free() catch {};
    // The reader reserves 32 bytes, whereas loadimage reserves 64.
    // A row fitting only the first limit is consumed before it fails.
    const stride = draw.bytesperline(r, draw.chantodepth(im.chan));
    const chunk = draw_buffer_size - 32;
    if (stride == 0 or stride > chunk) return error.InvalidStride;
    const batch = chunk / stride;
    const rows: usize = @intCast(@as(i64, r.max.y) - r.min.y);
    const buf = try d.a.alloc(u8, @min(batch, rows) * stride);
    defer d.a.free(buf);
    var y = r.min.y;
    while (y < r.max.y) {
        const count = @min(batch, @as(usize, @intCast(@as(i64, r.max.y) - y)));
        const end = y + @as(i32, @intCast(count));
        const data = buf[0 .. count * stride];
        try in.readSliceAll(data);
        if (header.legacy) for (data) |*p| {
            p.* = ~p.*;
        };
        _ = try im.loadImage(draw.Rect(r.min.x, y, r.max.x, end), data);
        y = end;
    }
    return im;
}

/// Like libdraw's creadimage, start at the channel field after "compressed\n".
pub fn creadImage(d: *Display, in: *Io.Reader) !Image {
    var diagnostic: mem.ReadDiagnostic = .{ .display = true };
    return d.readCompressed(in, try mem.readHeader(in, &diagnostic, .compressed));
}

fn readCompressed(d: *Display, in: *Io.Reader, header: mem.ImageHeader) !Image {
    const r = header.r;
    if (r.min.x > r.max.x or r.min.y > r.max.y) return error.BadRectangle;
    const im = try d.allocImage(r, header.chan, false, 0);
    errdefer im.free() catch {};
    try im.sendBlocks(r, in, header.legacy);
    return im;
}

// Old ldepth files invert literal bytes. Back-references use the already
// inverted dictionary, so leave the two-byte match codes alone.
fn twiddleCompressed(data: []u8) void {
    var i: usize = 0;
    while (i < data.len) {
        const code = data[i];
        if (code < 128) {
            i += 2;
        } else {
            i += 1;
            const end = @min(i + (code - 128) + 1, data.len);
            for (data[i..end]) |*b| b.* = ~b.*;
            i = end;
        }
    }
}

pub const Subfont = struct {
    bits: Image,
    height: i32,
    ascent: i32,
    // The final Fontchar supplies the right edge of the last glyph.
    table: []u8,
    name: ?Str = null,
    shared: ?*TextFont.LocalFont.Shared = null,

    /// Named subfonts may be shifted after an earlier handle was returned.
    pub fn currentAscent(f: Subfont) i32 {
        return if (f.shared) |shared| shared.sub.ascent else f.ascent;
    }

    fn releaseStorage(f: *Subfont) void {
        if (f.name) |name| f.bits.display.a.free(name);
        f.bits.display.a.free(f.table);
        f.bits.free() catch {};
    }

    fn releaseRemote(ptr: *anyopaque) void {
        const f: *Subfont = @ptrCast(@alignCast(ptr));
        f.releaseStorage();
    }

    pub fn deinit(f: *Subfont) void {
        if (f.shared) |shared| shared.release() else f.releaseStorage();
        f.* = undefined;
    }

    /// On success ownership passes to the returned font. As in libdraw,
    /// synthetic fonts are independent of display DPI changes.
    pub fn mkFont(f: Subfont, min: u21) !TextFont {
        const d = f.bits.display;
        const local = try d.a.create(TextFont.LocalFont);
        errdefer d.a.destroy(local);
        // Keep a local face for metrics and local glyph access. Cache misses
        // use the existing server bitmap directly, preserving later edits.
        var pixels = try mem.Image.init(d.a, f.bits.r, f.bits.chan);
        errdefer pixels.deinit();
        try d.unloadImage(f.bits.id, pixels);
        local.* = try TextFont.LocalFont.fromSubfont(d.io, d.a, .{ .bits = pixels, .table = f.table, .height = f.height, .ascent = f.currentAscent() }, min);
        return .{ .display = d, .font = local, .owned = .{ .synthetic = .{ .sub = f, .pixels = pixels } } };
    }

    pub fn count(f: Subfont) usize {
        return f.table.len / 6 - 1;
    }

    // writesubfont emits only the metrics. Call bits.writeImage first
    // when producing a complete subfont file.
    pub fn writeMetrics(f: Subfont, out: *Io.Writer) !void {
        try out.print("{d:>11} ", .{f.count()});
        for ([_]i32{ f.height, f.currentAscent() }) |metric| {
            var buf: [12]u8 = undefined;
            const decimal = std.fmt.bufPrint(&buf, "{d}", .{metric}) catch unreachable;
            try out.print("{s:>11} ", .{decimal});
        }
        try out.writeAll(f.table);
    }

    fn glyphRect(c: Str) draw.Rectangle {
        return draw.Rect(std.mem.readInt(u16, c[0..2], .little), c[2], std.mem.readInt(u16, c[6..8], .little), c[3]);
    }

    // Direct subfont strings use the rune as the index, without a fallback glyph.
    fn nextGlyph(f: Subfont, rest: *Str) ?Str {
        while (rest.len != 0 and rest.*[0] != 0) {
            const rune = @import("utf.zig").decode(rest.*).?;
            rest.* = rest.*[rune.width..];
            if (rune.value < f.count()) return f.table[6 * @as(usize, rune.value) ..];
        }
        return null;
    }

    pub fn stringSize(f: Subfont, s: Str) draw.Point {
        var rest = s;
        var width: i32 = 0;
        while (f.nextGlyph(&rest)) |c| width +%= c[5];
        return draw.Pt(width, f.height);
    }

    pub fn string(f: Subfont, dst: Image, origin: draw.Point, color: Image, s: Str) !draw.Point {
        var rest = s;
        var p = origin;
        while (f.nextGlyph(&rest)) |c| {
            const r = glyphRect(c);
            const left: i8 = @bitCast(c[4]);
            const offset = draw.Pt(p.x +% left -% r.min.x, p.y);
            try dst.genDraw(draw.rectaddpt(r, offset), color, r.min, f.bits, r.min, .SoverD);
            p.x +%= c[5];
        }
        return p;
    }

    pub fn cacheGlyph(f: Subfont, cache: FontCache, slot: u16, index: usize) !void {
        if (index >= f.count()) return error.BadCharacter;
        const c = f.table[6 * index ..];
        const r = glyphRect(c);
        const baseline = try std.math.sub(i32, cache.ascent, f.currentAscent());
        try cache.load(slot, f.bits, r, baseline, @bitCast(c[4]), c[5]);
    }
};

/// The packed table includes the terminal Fontchar. On success its
/// allocation (from d.a) and the image belong to the returned subfont.
pub fn allocSubfont(d: *Display, name: ?Str, height: i32, ascent: i32, table: []u8, bits: Image) !Subfont {
    if (bits.display != d) return error.DifferentDisplays;
    if (table.len < 6 or table.len % 6 != 0 or table.len / 6 > 65537) return error.BadSubfont;
    const m = try @import("font.zig").Subfont.metrics(height, ascent);
    var f = Subfont{ .bits = bits, .height = m.height, .ascent = m.ascent, .table = table };
    if (name) |cache_name| {
        f.name = try d.a.dupe(u8, cache_name);
        errdefer d.a.free(f.name.?);
        // allocsubfont leaves the first copy installed on duplicate names.
        if (d.findSubfont(cache_name) == null) try d.installSubfont(cache_name, &f);
    }
    return f;
}

fn findSubfont(d: *Display, name: Str) ?*TextFont.LocalFont.Shared {
    const last = d.subfont_cache.last orelse return null;
    if (!std.mem.eql(u8, last.path, name)) return null;
    return last;
}

fn scaledSubfontBits(a: Alloc, source: mem.Image, scale: i32) !mem.Image {
    const r = source.r;
    const scaled = draw.Rect(
        try std.math.mul(i32, r.min.x, scale),
        try std.math.mul(i32, r.min.y, scale),
        try std.math.mul(i32, r.max.x, scale),
        try std.math.mul(i32, r.max.y, scale),
    );
    if (draw.bytesperline(scaled, source.depth) > draw_buffer_size - 64) return error.InvalidStride;
    const out = try mem.Image.init(a, scaled, source.chan);
    var y = scaled.min.y;
    while (y < scaled.max.y) : (y += 1) {
        var x = scaled.min.x;
        while (x < scaled.max.x) : (x += 1) {
            out.put(draw.Pt(x, y), source.pixel(draw.Pt(@divFloor(x, scale), @divFloor(y, scale))));
        }
    }
    return out;
}

/// Return an additional reference. A glyph lookup may have cached a local
/// bitmap first, in which case create its display image on first use.
pub fn lookupSubfont(d: *Display, name: Str) !?Subfont {
    const shared = d.findSubfont(name) orelse return null;
    const sub = try d.remoteSubfont(shared);
    shared.refs += 1;
    return sub;
}

/// Like _getsubfont, read a fresh copy even if the name is cached.
/// A duplicate never replaces the original entry.
pub fn getSubfont(d: *Display, name: Str) !Subfont {
    const shared = try TextFont.LocalFont.Shared.open(d.io, d.a, name);
    errdefer shared.release();
    const sub = try d.remoteSubfont(shared);
    if (d.findSubfont(name) == null) d.subfont_cache.install(shared);
    return sub;
}

fn remoteSubfont(d: *Display, shared: *TextFont.LocalFont.Shared) !Subfont {
    if (shared.remote == null) {
        const sub = shared.sub;
        const scale = shared.scale;
        var pixels = if (scale == 1) sub.bits else try scaledSubfontBits(shared.arena.allocator(), sub.bits, scale);
        errdefer if (scale != 1) pixels.deinit();
        const bits = try d.allocImage(pixels.r, pixels.chan, false, 0);
        errdefer bits.free() catch {};
        try d.loadImage(bits.id, pixels);
        const table = try d.a.dupe(u8, sub.table);
        errdefer d.a.free(table);
        // scalesubfont multiplies every Fontchar including the sentinel.
        if (scale != 1) {
            const factor: u16 = @intCast(scale);
            var i: usize = 0;
            while (i < table.len) : (i += 6) {
                const ch = table[i..][0..6];
                const x = std.mem.readInt(u16, ch[0..2], .little);
                std.mem.writeInt(u16, ch[0..2], x *% factor, .little);
                for (ch[2..6]) |*v| v.* *%= @truncate(factor);
            }
        }
        const height: u32 = @bitCast((sub.height orelse draw.Dy(sub.bits.r)) *% scale);
        const stored = try shared.arena.allocator().create(Subfont);
        stored.* = .{
            .bits = bits,
            .height = @as(u8, @truncate(height)),
            .ascent = @as(i8, @truncate(sub.ascent *% scale)),
            .table = table,
            .name = try d.a.dupe(u8, shared.path),
            .shared = shared,
        };
        // The display and all attached font ranges share one writable
        // Fontchar table. Its coordinates already include the scale.
        shared.sub = .{ .bits = pixels, .table = table, .height = stored.height, .ascent = stored.ascent };
        shared.scale = 1;
        shared.remote = .{ .ptr = stored, .release = Subfont.releaseRemote };
    }
    const stored: *Subfont = @ptrCast(@alignCast(shared.remote.?.ptr));
    return stored.*;
}

fn attachSubfont(cache: *TextFont.LocalFont.SubfontCache, shared: *TextFont.LocalFont.Shared, ascent: i32) !void {
    const d: *Display = @fieldParentPtr("subfont_cache", cache);
    // _getsubfont scales the packed Fontchars before loadchar checks for
    // a zero advance or uses the signed bearing to position the glyph.
    if (shared.scale != 1) _ = try d.remoteSubfont(shared);
    if (shared.sub.ascent <= ascent) return;
    if (ascent < 0) return error.BadFont;
    // Raise the shared bitmap on first attachment to a font with lower
    // ascent. Leave the sentinel unchanged.
    const sub = try d.remoteSubfont(shared);
    const delta: u8 = @intCast(sub.ascent - ascent);
    const b = sub.bits;
    const black = try d.constant(false);
    const src = draw.Pt(b.r.min.x, try std.math.add(i32, b.r.min.y, delta));
    const bottom = draw.Rect(b.r.min.x, b.r.max.y -| delta, b.r.max.x, b.r.max.y);
    try b.genDraw(b.r, b, src, null, src, .SoverD);
    try b.genDraw(bottom, black, b.r.min, null, b.r.min, .SoverD);
    try d.unloadImage(b.id, shared.sub.bits);
    for (0..sub.count()) |i| {
        sub.table[6 * i + 2] -|= delta;
        sub.table[6 * i + 3] -|= delta;
    }
    shared.sub.ascent = ascent;
    const stored: *Subfont = @ptrCast(@alignCast(shared.remote.?.ptr));
    stored.ascent = ascent;
}

/// Installation is weak. Replacing a name does not consume its owner's
/// reference, and the final release uninstalls the current entry.
pub fn installSubfont(d: *Display, name: Str, f: *Subfont) !void {
    if (f.bits.display != d) return error.DifferentDisplays;
    const shared = if (f.shared) |existing| blk: {
        existing.path = try existing.arena.allocator().dupe(u8, name);
        break :blk existing;
    } else blk: {
        const entry = try d.a.create(TextFont.LocalFont.Shared);
        errdefer d.a.destroy(entry);
        entry.* = .{ .arena = .init(d.a), .path = "", .scale = 1, .cache = null, .sub = undefined };
        errdefer entry.arena.deinit();
        const a = entry.arena.allocator();
        entry.path = try a.dupe(u8, name);
        const pixels = try mem.Image.init(a, f.bits.r, f.bits.chan);
        try d.unloadImage(f.bits.id, pixels);
        entry.sub = .{ .bits = pixels, .table = f.table, .height = f.height, .ascent = f.ascent };
        const stored = try a.create(Subfont);
        f.shared = entry;
        stored.* = f.*;
        entry.remote = .{ .ptr = stored, .release = Subfont.releaseRemote };
        break :blk entry;
    };
    d.subfont_cache.install(shared);
}

pub const subfontName = TextFont.LocalFont.subfontName;

pub fn uninstallSubfont(d: *Display, f: Subfont) void {
    if (f.shared != null and d.subfont_cache.last == f.shared) d.subfont_cache.clear();
}

// When a caller has already read the bitmap, ownership passes to the
// returned subfont only after its metrics have been read successfully.
pub fn readSubfont(d: *Display, in: *Io.Reader, bitmap: ?Image) !Subfont {
    return d.readNamedSubfont(null, in, bitmap);
}

pub fn readNamedSubfont(d: *Display, name: ?Str, in: *Io.Reader, bitmap: ?Image) !Subfont {
    const bits = bitmap orelse try d.readImage(in);
    if (bits.display != d) return error.DifferentDisplays;
    errdefer if (bitmap == null) bits.free() catch {};
    const header = try @import("font.zig").Subfont.Header.read(in);
    const table = try d.a.alloc(u8, header.table_size);
    errdefer d.a.free(table);
    try in.readSliceAll(table);
    return d.allocSubfont(name, header.height, header.ascent, table, bits);
}

pub fn key(d: *Display) !u32 {
    try d.watch(.key);
    return (try d.waitInput(.key)).key;
}
fn decodeKey(reply: Str) !u32 {
    if (reply.len != 4) return error.BadReply;
    return std.mem.readInt(u32, reply[0..4], .big);
}
pub fn moveTo(d: *Display, p: draw.Point) !void {
    var body: [8]u8 = undefined;
    std.mem.writeInt(i32, body[0..4], p.x, .big);
    std.mem.writeInt(i32, body[4..8], p.y, .big);
    if ((try d.request(4, &body)).len != 0) return error.BadReply;
    if (d.clicks) |*clicks| clicks.xy = p;
    try d.flush();
}
/// Forward a mouse press to the window manager in display coordinates.
pub fn bounceMouse(d: *Display, m: Mouse) !void {
    var body: [12]u8 = undefined;
    std.mem.writeInt(i32, body[0..4], m.xy.x, .big);
    std.mem.writeInt(i32, body[4..8], m.xy.y, .big);
    std.mem.writeInt(u32, body[8..12], m.buttons, .big);
    if ((try d.request(8, &body)).len != 0) return error.BadReply;
}
pub fn top(d: *Display) !void {
    if ((try d.request(24, "")).len != 0) return error.BadReply;
}
pub fn resize(d: *Display, rect: draw.Rectangle) !void {
    var body: [16]u8 = undefined;
    var out = Io.Writer.fixed(&body);
    for ([_]i32{ rect.min.x, rect.min.y, rect.max.x, rect.max.y }) |n| try out.writeInt(i32, n, .big);
    if ((try d.request(26, &body)).len != 0) return error.BadReply;
}
pub const Mouse = struct { xy: draw.Point, buttons: u32, time: u32, resized: bool };
pub fn mouse(d: *Display) !Mouse {
    try d.watch(.mouse);
    return (try d.waitInput(.mouse)).mouse;
}
fn decodeMouse(reply: Str) !Mouse {
    if (reply.len != 17) return error.BadReply;
    // libdraw/drawfcall.c stores resized at wire byte 19. After removing
    // the six-byte header it overlaps the second byte of the timestamp.
    return .{
        .xy = draw.Pt(std.mem.readInt(i32, reply[0..4], .big), std.mem.readInt(i32, reply[4..8], .big)),
        .buttons = std.mem.readInt(u32, reply[8..12], .big),
        .time = std.mem.readInt(u32, reply[12..16], .big),
        .resized = reply[13] != 0,
    };
}

test "libdraw Rrdmouse reads resized inside msec and ignores the last byte" {
    // Pinned convW2M for Pt(-120,340), buttons 4 and msec 0x89abcd12.
    // The encoder leaves the final byte of the prefilled buffer untouched.
    const prefix = "\x00\x00\x00\x17\x03\x03\xff\xff\xff\x88\x00\x00\x01\x54\x00\x00\x00\x04";
    const ordinary = prefix ++ "\x89\x00\xcd\x12\xff";
    const resized = prefix ++ "\x89\x01\xcd\x12\x00";
    const m = try decodeMouse(ordinary[6..]);
    try std.testing.expect(!m.resized);
    try std.testing.expectEqual(draw.Pt(-120, 340), m.xy);
    try std.testing.expectEqual(4, m.buttons);
    try std.testing.expectEqual(0x8900cd12, m.time);
    const event = try decodeMouse(resized[6..]);
    try std.testing.expect(event.resized);
    try std.testing.expectEqual(0x8901cd12, event.time);
    try std.testing.expectError(error.BadReply, decodeMouse(resized[6..22]));
}

const cursor = @import("cursor.zig");
pub fn setCursor(d: *Display, small: ?cursor.Cursor, large: ?cursor.Cursor2) !void {
    _ = try d.request(28, &cursor.encode(small, large));
}

const sweep_cursor = cursor.Cursor{
    .offset = draw.Pt(-7, -7),
    .clr = .{
        0xFF, 0xFF, 0xFF, 0xFF,
        0xFF, 0xFF, 0xE0, 0x07,
        0xE0, 0x07, 0xE0, 0x07,
        0xE3, 0xF7, 0xE3, 0xF7,
        0xE3, 0xE7, 0xE3, 0xF7,
        0xE3, 0xFF, 0xE3, 0x7F,
        0xE0, 0x3F, 0xFF, 0xFF,
        0xFF, 0xFF, 0xFF, 0xFF,
    },
    .set = .{
        0x00, 0x00, 0x7F, 0xFE,
        0x40, 0x02, 0x40, 0x02,
        0x40, 0x02, 0x40, 0x02,
        0x40, 0x02, 0x41, 0xE2,
        0x41, 0xC2, 0x41, 0xE2,
        0x41, 0x72, 0x40, 0x38,
        0x40, 0x1C, 0x40, 0x0E,
        0x7F, 0xE6, 0x00, 0x00,
    },
};

// Save the four disjoint strips separately so drawing inside a sweep
// survives restoration. Each drag owns its own scratch images.
pub const Outline = struct {
    const width = 4;
    dst: Image,
    red: ?Image = null,
    saved: [4]?Image = @splat(null),
    areas: [4]draw.Rectangle = @splat(draw.ZR),

    /// Draw a sweep outline without taking over mouse input. Restore it
    /// before showing the next rectangle. The destination must stay alive.
    pub fn show(o: *Outline, r: draw.Rectangle) !void {
        for (o.areas) |area| if (!draw.eqrect(area, draw.ZR)) return error.OutlineVisible;
        const d = o.dst.display;
        if (o.red == null) o.red = try d.allocImage(draw.Rect(0, 0, 1, 1), o.dst.chan, true, 0xff0000ff);
        const x = @max(r.max.x, r.min.x + 2 * width);
        const y = @max(r.max.y, r.min.y + 2 * width);
        const edges = [_]draw.Rectangle{
            draw.Rect(r.min.x, r.min.y, x, r.min.y + width),
            draw.Rect(r.min.x, y - width, x, y),
            draw.Rect(r.min.x, r.min.y + width, r.min.x + width, y - width),
            draw.Rect(x - width, r.min.y + width, x, y - width),
        };
        for (edges, 0..) |edge, i| {
            var area = edge;
            if (!draw.rectclip(&area, o.dst.r) or !draw.rectclip(&area, o.dst.clipr)) continue;
            if (o.saved[i] == null) {
                const size = if (i < 2) draw.Pt(draw.Dx(o.dst.r), width) else draw.Pt(width, draw.Dy(o.dst.r));
                o.saved[i] = try d.allocImage(draw.Rpt(draw.ZP, size), o.dst.chan, false, 0);
            }
            const local = draw.Rect(0, 0, draw.Dx(area), draw.Dy(area));
            try o.saved[i].?.genDraw(local, o.dst, area.min, null, draw.ZP, .SoverD);
            o.areas[i] = area;
            try o.dst.genDraw(area, o.red, draw.ZP, null, draw.ZP, .SoverD);
        }
        try d.flush();
    }

    pub fn restore(o: *Outline) !void {
        for (&o.areas, 0..) |*r, i| {
            if (draw.eqrect(r.*, draw.ZR)) continue;
            try o.dst.genDraw(r.*, o.saved[i], draw.ZP, null, draw.ZP, .SoverD);
            r.* = draw.ZR;
        }
        try o.dst.display.flush();
    }

    pub fn deinit(o: *Outline) void {
        o.restore() catch {};
        for (o.saved) |entry| if (entry) |im| im.free() catch {};
        if (o.red) |im| im.free() catch {};
    }
};

pub const Menu = @import("drawmenu.zig");

// Remote image handles own one reference on the display. Attachment by
// name creates another handle, even when the pixel storage is shared.
pub const Refresh = enum(u8) { backup, none, message };
pub const Image = struct {
    display: *Display,
    id: u32,
    chan: u32,
    repl: bool,
    r: draw.Rectangle,
    clipr: draw.Rectangle,
    window: bool = false,

    pub fn writeImage(im: Image, out: *Io.Writer) !void {
        const d = im.display;
        const depth = draw.chantodepth(im.chan);
        if (depth == 0) return error.InvalidChannel;
        if (im.r.min.x >= im.r.max.x or im.r.min.y >= im.r.max.y) return error.InvalidRectangle;
        // writeimage compresses the complete server scanlines. Loading
        // them into a zeroed image would mask off the packed edge bits.
        const stride = draw.bytesperline(im.r, depth);
        if (stride > unload_limit) return error.InvalidStride;
        const rows: usize = @intCast(@as(i64, im.r.max.y) - im.r.min.y);
        const data = try d.a.alloc(u8, try std.math.mul(usize, stride, rows));
        defer d.a.free(data);
        if (try im.unloadImage(im.r, data) != data.len) return error.ShortRead;
        try mem.writememimage(.{ .a = d.a, .r = im.r, .clipr = im.r, .chan = im.chan, .depth = depth, .stride = stride, .data = data }, out);
    }

    pub fn nameImage(im: Image, name: Str, publish: bool) !void {
        try im.display.nameRequest(im.id, name, publish);
    }
    pub fn free(im: Image) !void {
        try im.display.release('f', im.id, im.window);
        if (im.id == 0) im.display.base_image = null;
    }
    /// Transfer packed scanlines and return the number of bytes consumed.
    pub fn loadImage(im: Image, r: draw.Rectangle, data: Str) !usize {
        if (!draw.rectinrect(r, im.r)) return error.BadRectangle;
        return im.display.transfer(im.id, r, draw.chantodepth(im.chan), true, data);
    }

    pub fn unloadImage(im: Image, r: draw.Rectangle, data: []u8) !usize {
        if (!draw.rectinrect(r, im.r)) return error.BadRectangle;
        return im.display.transfer(im.id, r, draw.chantodepth(im.chan), false, data);
    }

    // Consume complete compressed scanline blocks, leaving any following
    // image in the caller's buffer. The server decodes each Y payload.
    pub fn cloadImage(im: Image, r: draw.Rectangle, data: Str) !usize {
        if (!draw.rectinrect(r, im.r) or r.min.x > r.max.x or r.min.y > r.max.y) return error.BadRectangle;
        var in = Io.Reader.fixed(data);
        im.sendBlocks(r, &in, false) catch |err| switch (err) {
            error.EndOfStream => return error.InvalidBlock,
            else => return err,
        };
        return in.seek;
    }

    fn sendBlocks(im: Image, r: draw.Rectangle, in: *Io.Reader, legacy: bool) !void {
        const number = @import("strtol.zig").atoi;
        const limit = @max(6000, 2 * draw.bytesperline(r, draw.chantodepth(im.chan)));
        var y = r.min.y;
        var buf = Io.Writer.Allocating.init(im.display.a);
        defer buf.deinit();
        while (y < r.max.y) {
            var block: [24]u8 = undefined;
            try in.readSliceAll(&block);
            const end = number(block[0..12]);
            const count = number(block[12..24]);
            if (end <= y or end > r.max.y or count <= 0 or count > limit) return error.InvalidBlock;
            const n: usize = @intCast(count);
            if (n > draw_buffer_size - 21) return error.TooLarge;
            const w = &buf.writer;
            w.end = 0;
            try w.writeByte('Y');
            try w.writeInt(u32, im.id, .little);
            try writePoint(w, draw.Pt(r.min.x, y));
            try writePoint(w, draw.Pt(r.max.x, end));
            const data = try w.writableSlice(n);
            try in.readSliceAll(data);
            if (legacy) twiddleCompressed(data);
            try im.display.writeDraw(buf.written());
            y = end;
        }
    }

    pub fn replClipr(im: *Image, repl: bool, clipr: draw.Rectangle) !void {
        var buf: [22]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try w.writeByte('c');
        try w.writeInt(u32, im.id, .little);
        try w.writeByte(@intFromBool(repl));
        try writePoint(&w, clipr.min);
        try writePoint(&w, clipr.max);
        try im.display.writeDraw(w.buffered());
        im.repl = repl;
        im.clipr = clipr;
    }

    // Negative widths put the border outside the rectangle. Keep the
    // pattern anchored to the original corner even when drawing outside.
    pub fn border(im: Image, rect: draw.Rectangle, width: i32, src: ?Image, sp: draw.Point, op: mem.Op) !void {
        if (width == std.math.minInt(i32)) return error.TooLarge;
        const r = draw.insetrect(rect, @min(width, 0));
        const n: i32 = @intCast(@abs(width));
        const a = r.min;
        const b = r.max;
        const edges = [_]draw.Rectangle{
            draw.Rect(a.x, a.y, b.x, a.y + n),
            draw.Rect(a.x, b.y - n, b.x, b.y),
            draw.Rect(a.x, a.y + n, a.x + n, b.y - n),
            draw.Rect(b.x - n, a.y + n, b.x, b.y - n),
        };
        for (edges) |edge| {
            const at = draw.addpt(sp, draw.subpt(edge.min, rect.min));
            try im.genDraw(edge, src, at, null, at, op);
        }
    }

    // libdraw/getrect.c tracks the last position reported with the
    // requested button held. A second button cancels the selection.
    pub fn getRect(im: Image, button: u2, current: *Mouse) !draw.Rectangle {
        if (button == 0) return error.BadButton;
        const mask = @as(u32, 1) << (button - 1);
        const d = im.display;
        try d.setCursor(sweep_cursor, null);
        errdefer d.setCursor(null, null) catch {};
        while (current.buttons != 0) current.* = try d.mouse();
        while (current.buttons & 7 == 0) current.* = try d.mouse();
        var selected = draw.ZR;
        if (current.buttons & (7 ^ mask) == 0) {
            const anchor = current.xy;
            var outline = Outline{ .dst = im };
            defer outline.deinit();
            while (true) {
                selected = draw.canonrect(draw.Rpt(anchor, current.xy));
                try outline.show(selected);
                current.* = try d.mouse();
                try outline.restore();
                if (current.buttons != mask) break;
            }
        }
        try d.setCursor(null, null);
        if (current.buttons & (7 ^ mask) != 0) {
            while (current.buttons != 0) current.* = try d.mouse();
            return draw.ZR;
        }
        return selected;
    }

    pub fn origin(im: *Image, logical: draw.Point, physical: draw.Point) !void {
        var buf: [22]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try w.writeByte('o');
        try w.writeInt(u32, im.id, .little);
        try writePoint(&w, logical);
        try writePoint(&w, physical);
        try w.writeByte('v');
        try im.display.writeVisible(w.buffered());
        const delta = draw.subpt(logical, im.r.min);
        im.r = draw.rectaddpt(im.r, delta);
        im.clipr = draw.rectaddpt(im.clipr, delta);
    }
    fn begin(im: Image, w: *Io.Writer, cmd: u8, op: mem.Op) !void {
        // O affects only the next draw command. Keep them in one request.
        if (op != .SoverD) try w.writeAll(&.{ 'O', @backingInt(op) });
        try w.writeByte(cmd);
        try w.writeInt(u32, im.id, .little);
    }

    pub fn genDraw(im: Image, r: draw.Rectangle, src: ?Image, sp: draw.Point, mask: ?Image, mp: draw.Point, op: mem.Op) !void {
        const d = im.display;
        const source = src orelse try d.constant(false);
        const stencil = mask orelse try d.constant(true);
        if (source.display != d or stencil.display != d) return error.DifferentDisplays;
        var buf: [47]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try im.begin(&w, 'd', op);
        try w.writeInt(u32, source.id, .little);
        try w.writeInt(u32, stencil.id, .little);
        for ([_]draw.Point{ r.min, r.max, sp, mp }) |p| try writePoint(&w, p);
        try d.writeDraw(w.buffered());
    }

    pub const Stroke = struct { start: u32 = 0, end: u32 = 0, radius: i32 = 0 };

    fn brush(w: *Io.Writer, style: Stroke, src: Image, sp: draw.Point) !void {
        try w.writeInt(u32, style.start, .little);
        try w.writeInt(u32, style.end, .little);
        try w.writeInt(i32, style.radius, .little);
        try w.writeInt(u32, src.id, .little);
        try writePoint(w, sp);
    }

    pub fn line(im: Image, from: draw.Point, to: draw.Point, style: Stroke, src: Image, sp: draw.Point, op: mem.Op) !void {
        if (src.display != im.display) return error.DifferentDisplays;
        var buf: [47]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try im.begin(&w, 'L', op);
        try writePoint(&w, from);
        try writePoint(&w, to);
        try brush(&w, style, src, sp);
        try im.display.writeDraw(w.buffered());
    }

    pub const Arc = struct { start: i32, sweep: i32 };
    // A null thickness fills the shape. A null arc draws the whole ellipse.
    pub fn ellipse(im: Image, center: draw.Point, axes: draw.Point, thickness: ?u31, arc: ?Arc, src: Image, sp: draw.Point, op: mem.Op) !void {
        if (src.display != im.display) return error.DifferentDisplays;
        var buf: [47]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try im.begin(&w, if (thickness == null) 'E' else 'e', op);
        try w.writeInt(u32, src.id, .little);
        try writePoint(&w, center);
        try writePoint(&w, axes);
        try w.writeInt(u32, thickness orelse 0, .little);
        try writePoint(&w, sp);
        try w.writeInt(u32, if (arc) |a| @as(u32, @bitCast(a.start)) | 0x80000000 else 0, .little);
        try w.writeInt(i32, if (arc) |a| a.sweep else 0, .little);
        try im.display.writeDraw(w.buffered());
    }

    pub const Polygon = union(enum) { stroke: Stroke, fill: i32 };
    pub fn bezier(im: Image, controls: [4]draw.Point, style: Polygon, src: Image, sp: draw.Point, op: mem.Op) !void {
        const pts = try draw.bezierpts(im.display.a, controls);
        defer im.display.a.free(pts);
        try im.poly(pts, style, src, sp, op);
    }

    pub fn bezspline(im: Image, controls: []const draw.Point, style: Polygon, src: Image, sp: draw.Point, op: mem.Op) !void {
        if (controls.len < 3) return;
        const pts = try draw.bezsplinepts(im.display.a, controls);
        defer im.display.a.free(pts);
        // The source tracks the first control, even on a periodic curve.
        const at = draw.addpt(sp, draw.subpt(pts[0], controls[0]));
        try im.poly(pts, style, src, at, op);
    }

    pub fn poly(im: Image, points: []const draw.Point, style: Polygon, src: Image, sp: draw.Point, op: mem.Op) !void {
        if (points.len == 0) return;
        if (src.display != im.display) return error.DifferentDisplays;
        const count = std.math.cast(u16, points.len - 1) orelse return error.TooLarge;
        var buf = Io.Writer.Allocating.init(im.display.a);
        defer buf.deinit();
        const w = &buf.writer;
        try im.begin(w, if (style == .fill) 'P' else 'p', op);
        try w.writeInt(u16, count, .little);
        try brush(w, switch (style) {
            .stroke => |s| s,
            .fill => |wind| .{ .start = @bitCast(wind) },
        }, src, sp);
        var prev = draw.ZP;
        for (points) |p| {
            try coordinate(w, prev.x, p.x);
            try coordinate(w, prev.y, p.y);
            prev = p;
        }
        const prefix: usize = if (op == .SoverD) 0 else 2;
        if (buf.written().len - prefix > draw_buffer_size) return error.TooLarge;
        try im.display.writeDraw(buf.written());
    }

    fn coordinate(w: *Io.Writer, old: i32, new: i32) !void {
        const delta = @as(i64, new) - old;
        if (std.math.cast(i7, delta)) |short| return w.writeByte(@as(u7, @bitCast(short)));
        const bits: u32 = @bitCast(new);
        try w.writeByte(0x80 | @as(u8, @truncate(bits)));
        try w.writeInt(u16, @truncate(bits >> 7), .little);
    }
};

// A cache slot stores the mask and advance of one glyph. The server
// consumes slot numbers, not Unicode code points.
pub const FontCache = struct {
    image: Image,
    ascent: u8,
    cell: u16,
    widths: []u8,

    pub fn deinit(f: *FontCache) void {
        f.image.display.a.free(f.widths);
        f.image.free() catch {};
        f.* = undefined;
    }

    pub fn load(f: FontCache, index: u16, bits: Image, r: draw.Rectangle, baseline: i32, left: i8, width: u8) !void {
        if (bits.display != f.image.display) return error.DifferentDisplays;
        if (index >= f.widths.len or !draw.rectinrect(r, bits.r) or draw.Dx(r) > f.cell or draw.Dx(r) < 0 or draw.Dy(r) < 0) return error.BadCharacter;
        const x = @as(i32, index) * f.cell;
        // Direct cache loads can also have a negative baseline.
        // Clip both edges at zero. Even empty glyphs advance.
        const y0 = try std.math.add(i32, r.min.y, baseline);
        const y1 = try std.math.add(i32, r.max.y, baseline);
        const area = draw.Rect(x, @max(y0, 0), x + draw.Dx(r), @max(y1, 0));
        const sy = if (y0 >= 0) r.min.y else if (y1 <= 0) r.max.y else -baseline;
        var buf: [37]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        try w.writeByte('l');
        try w.writeInt(u32, f.image.id, .little);
        try w.writeInt(u32, bits.id, .little);
        try w.writeInt(u16, index, .little);
        try writePoint(&w, area.min);
        try writePoint(&w, area.max);
        try writePoint(&w, draw.Pt(r.min.x, sy));
        try w.writeByte(@bitCast(left));
        try w.writeByte(width);
        try f.image.display.writeDraw(w.buffered());
        f.widths[index] = width;
    }

    pub const Paint = struct { image: Image, point: draw.Point = draw.ZP };
    pub fn text(f: FontCache, dst: Image, origin: draw.Point, clip: draw.Rectangle, indexes: []const u16, fg: Paint, bg: ?Paint, op: mem.Op) !draw.Point {
        const d = f.image.display;
        if (dst.display != d or fg.image.display != d or (bg != null and bg.?.image.display != d)) return error.DifferentDisplays;
        var p = origin;
        var rest = indexes;
        // string.c batches 100 indices, restarting the foreground source
        // but advancing the background by the width of each batch.
        while (rest.len > 0) {
            const batch = rest[0..@min(100, rest.len)];
            var buf: [2 + 59 + 200]u8 = undefined;
            var w = Io.Writer.fixed(&buf);
            try dst.begin(&w, if (bg == null) 's' else 'x', op);
            try w.writeInt(u32, fg.image.id, .little);
            try w.writeInt(u32, f.image.id, .little);
            try writePoint(&w, draw.Pt(p.x, p.y + f.ascent));
            try writePoint(&w, clip.min);
            try writePoint(&w, clip.max);
            try writePoint(&w, fg.point);
            try w.writeInt(u16, @intCast(batch.len), .little);
            if (bg) |b| {
                try w.writeInt(u32, b.image.id, .little);
                try writePoint(&w, draw.addpt(b.point, draw.subpt(p, origin)));
            }
            for (batch) |index| {
                if (index >= f.widths.len) return error.BadCharacter;
                try w.writeInt(u16, index, .little);
                p.x += f.widths[index];
            }
            try d.writeDraw(w.buffered());
            rest = rest[batch.len..];
        }
        return p;
    }
};

pub fn allocFontCache(d: *Display, count: u16, cell: u16, height: u16, ascent: u8, chan: u32) !FontCache {
    if (count == 0 or count > 4096 or cell == 0 or height == 0) return error.BadFont;
    switch (chan) {
        draw.GREY1, draw.GREY2, draw.GREY4, draw.GREY8 => {},
        else => return error.BadChannel,
    }
    const widths = try d.a.alloc(u8, count);
    errdefer d.a.free(widths);
    @memset(widths, 0);
    const im = try d.allocImage(draw.Rect(0, 0, @as(i32, count) * cell, height), chan, false, 0);
    errdefer im.free() catch {};
    var buf: [10]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte('i');
    try w.writeInt(u32, im.id, .little);
    try w.writeInt(u32, count, .little);
    try w.writeByte(ascent);
    try d.writeDraw(w.buffered());
    return .{ .image = im, .ascent = ascent, .cell = cell, .widths = widths };
}

// libdraw keeps a stable Font pointer and swaps the glyphs, metrics
// and server cache together. Allocate the second cache only on demand.
const FontPair = struct {
    node: std.DoublyLinkedList.Node = .{},
    root: Str,
    spec: Str,
    low: TextFont.LocalFont,
    high: TextFont.LocalFont = undefined,
    active: TextFont = undefined,
    other: ?*TextFont = null,

    fn select(pair: *FontPair, high: bool) void {
        if ((pair.active.font == &pair.high) == high) return;
        const d = pair.active.display;
        if (pair.other == null) {
            const other = d.a.create(TextFont) catch return;
            pair.high = TextFont.LocalFont.openHiDpiAt(d.io, d.a, pair.root, pair.spec) catch {
                // Keep the low DPI face and retry on the next attachment.
                d.a.destroy(other);
                return;
            };
            other.* = .{ .display = d, .font = &pair.high, .pair = pair };
            pair.other = other;
        }
        pair.active.swapFont() catch unreachable;
    }

    fn destroy(pair: *FontPair, closing: bool) void {
        const d = pair.active.display;
        if (d.default_font == &pair.active) d.default_font = null;
        d.fonts.remove(&pair.node);
        pair.active.releaseCache(closing);
        if (pair.other) |other| {
            other.releaseCache(closing);
            d.a.destroy(other);
            pair.high.deinit();
        }
        pair.low.deinit();
        d.a.free(pair.root);
        d.a.free(pair.spec);
        d.a.destroy(pair);
    }
};

/// The display owns this handle until TextFont.deinit or Display.close.
pub fn openFontAt(d: *Display, root: Str, spec: Str) !*TextFont {
    const pair = try d.a.create(FontPair);
    errdefer d.a.destroy(pair);
    const root_copy = try d.a.dupe(u8, root);
    errdefer d.a.free(root_copy);
    const spec_copy = try d.a.dupe(u8, spec);
    errdefer d.a.free(spec_copy);
    pair.* = .{
        .root = root_copy,
        .spec = spec_copy,
        .low = try TextFont.LocalFont.openAt(d.io, d.a, root_copy, spec_copy),
    };
    pair.active = .{ .display = d, .font = &pair.low, .pair = pair };
    d.fonts.append(&pair.node);
    pair.select(d.dpi >= default_dpi * 3 / 2);
    return &pair.active;
}

pub fn openFont(d: *Display, spec: Str) !*TextFont {
    const bin = try std.process.executableDirPathAlloc(d.io, d.a);
    defer d.a.free(bin);
    return d.openFontAt(std.fs.path.dirname(bin) orelse ".", spec);
}

/// Build a caller-owned font without registering it for DPI switches.
/// Both input strings can be discarded after this returns. Deinitialize
/// the font before closing its display.
pub fn buildFont(d: *Display, descriptor: Str, name: Str) !TextFont {
    const local = try d.a.create(TextFont.LocalFont);
    errdefer d.a.destroy(local);
    local.* = try TextFont.LocalFont.buildFont(d.io, d.a, descriptor, name);
    return .{ .display = d, .font = local, .owned = .descriptor };
}

// The display and any borrowed font must outlive this cache. Keep the five-slot
// probe and flush a pending string before reusing one of its glyphs.
pub const TextFont = struct {
    const LocalFont = @import("font.zig").Font;
    const Glyph = @import("font.zig").Glyph;
    const Entry = struct { rune: u21 = 0, age: u16 = 0 };
    const look = 5;
    const Paint = FontCache.Paint;

    display: *Display,
    font: *LocalFont,
    pair: ?*FontPair = null,
    owned: union(enum) {
        none,
        descriptor,
        synthetic: struct { sub: Subfont, pixels: mem.Image },
    } = .none,
    cache: ?FontCache = null,
    entries: [1024 + look]Entry = @splat(.{}),
    capacity: u16 = 64,
    age: u16 = 1,

    /// Select the high-DPI face of an opened font. Borrowed local
    /// fonts have no alternate specification.
    pub fn loadHiDpi(f: *TextFont) void {
        if (f.pair) |pair| pair.select(true);
    }

    /// Exchange two already-loaded DPI faces in place. The public handle
    /// stays registered with the display while the cache follows its face.
    pub fn swapFont(f: *TextFont) error{BadFont}!void {
        const pair = f.pair orelse return error.BadFont;
        if (f != &pair.active) return error.BadFont;
        const other = pair.other orelse return error.BadFont;
        std.mem.swap(TextFont, f, other);
    }

    fn releaseCache(f: *TextFont, closing: bool) void {
        if (f.cache) |*c| {
            // Closing the connection drops all server images at once.
            if (closing) f.display.a.free(c.widths) else c.deinit();
        }
    }

    pub fn deinit(f: *TextFont) void {
        if (f.pair) |pair| return pair.destroy(false);
        f.releaseCache(false);
        if (f.owned != .none) {
            if (f.display.default_font == f) f.display.default_font = null;
            f.font.deinit();
            f.display.a.destroy(f.font);
            if (f.owned == .synthetic) {
                f.owned.synthetic.pixels.deinit();
                f.owned.synthetic.sub.deinit();
            }
        }
        f.* = undefined;
    }

    fn resize(f: *TextFont, capacity: u16, cell: u16, depth: u8) !void {
        const height = std.math.cast(u16, f.font.height) orelse return error.BadFont;
        const ascent = std.math.cast(u8, f.font.ascent) orelse return error.BadFont;
        const chan: u32 = switch (depth) {
            1 => draw.GREY1,
            2 => draw.GREY2,
            4 => draw.GREY4,
            8 => draw.GREY8,
            else => return error.BadFont,
        };
        const new = try f.display.allocFontCache(capacity + look, cell, height, ascent, chan);
        if (f.cache) |*old| old.deinit();
        f.cache = new;
        f.capacity = capacity;
        @memset(&f.entries, .{});
    }

    fn upload(f: *TextFont, slot: u16, g: Glyph, width: u16) !void {
        const left = std.math.cast(i8, g.bearing) orelse return error.BadCharacter;
        const advance = std.math.cast(u8, g.advance) orelse return error.BadCharacter;
        if (f.owned == .synthetic)
            return f.cache.?.load(slot, f.owned.synthetic.sub.bits, g.rect, g.baseline, left, advance);
        // A named display bitmap can be edited after the local copy was
        // made. Newly loaded glyphs must see those edits at display scale.
        if (g.shared) |shared| {
            if (shared.remote != null) {
                const sub = try f.display.remoteSubfont(shared);
                return f.cache.?.load(slot, sub.bits, g.rect, g.baseline, left, advance);
            }
        }
        // Render only the ink into the transfer image. A blank still
        // needs a cache entry so the server advances the pen.
        const y = g.baseline + g.rect.min.y * g.scale;
        const h = draw.Dy(g.rect) * g.scale;
        if (width == 0 or h == 0) {
            const blank = try f.display.constant(false);
            return f.cache.?.load(slot, blank, draw.ZR, 0, left, advance);
        }
        const r = draw.Rect(0, 0, width, h);
        const chan = f.cache.?.image.chan;
        var mask = try mem.Image.init(f.display.a, r, chan);
        defer mask.deinit();
        mask.fill(0x000000ff);
        g.render(mask, draw.Pt(-g.bearing, -y), r, 0xffffffff);
        const bits = try f.display.allocImage(r, chan, false, 0);
        defer bits.free() catch {};
        try f.display.loadImage(bits.id, mask);
        try f.cache.?.load(slot, bits, r, y, left, advance);
    }

    pub fn ageFont(f: *TextFont) void {
        if (f.age == 65535) {
            for (f.entries[0 .. f.capacity + look]) |*e| {
                if (e.age != 0) e.age = (e.age >> 2) + 1;
            }
            f.font.renormalizeSubfonts();
            f.age = 16384;
        }
        f.age += 1;
    }

    pub const Text = union(enum) {
        utf8: Str,
        runes: []const u21,

        fn peek(input: Text) ?@import("utf.zig").Rune {
            return switch (input) {
                .utf8 => |s| @import("utf.zig").decode(s),
                .runes => |r| if (r.len == 0) null else .{ .value = r[0], .width = 1 },
            };
        }

        fn advance(input: *Text, n: usize) void {
            switch (input.*) {
                .utf8 => |*s| s.* = s.*[n..],
                .runes => |*r| r.* = r.*[n..],
            }
        }
    };

    pub const CachedChars = struct { count: usize, width: i32, subfont: ?Str };

    /// Consume a prefix and return its cache slots in indexes. When a
    /// subfont is requested, its name belongs to the font. Load it with
    /// getSubfont and retry the pending rune before releasing that reference.
    pub fn cacheChars(f: *TextFont, input: *Text, indexes: []u16) !CachedChars {
        const batch = try f.cacheBatch(input, indexes, .manual);
        return .{ .count = batch.count, .width = batch.width, .subfont = batch.subfont };
    }

    pub const LoadResult = union(enum) { loaded, missing, retry: ?Str };
    const Purpose = enum { measure, paint, manual };

    /// Load a chosen slot without marking it used. A retry supplies the
    /// required subfont name, or null when pending slots must be flushed.
    pub fn loadChar(f: *TextFont, rune: u21, slot: u16, no_flush: bool) !LoadResult {
        if (slot >= f.capacity + look) return error.BadCharacter;
        return f.loadGlyph(rune, slot, no_flush, .manual);
    }

    fn loadGlyph(f: *TextFont, rune: u21, slot: u16, no_flush: bool, purpose: Purpose) !LoadResult {
        if (f.pair != null or f.owned == .descriptor) {
            f.font.subfont_depth = if (f.display.window) |w| draw.chantodepth(w.image.chan) else 0;
        }
        var pending_name: ?Str = null;
        const found = f.font.cacheLookup(rune, &f.display.subfont_cache, f.age, if (purpose == .manual) &pending_name else null) catch |err| switch (err) {
            error.SubfontNeeded => return .{ .retry = pending_name },
            else => return err,
        };
        if (f.display.subfont_cache.loaded) {
            if (purpose == .paint) f.display.subfont_cache.retainLast();
            if (no_flush and purpose != .manual) return .{ .retry = null };
        }
        const glyph = found orelse return .missing;
        const width = std.math.cast(u16, draw.Dx(glyph.rect) * glyph.scale) orelse return error.BadCharacter;
        const cell = if (f.cache) |cache| cache.cell else 0;
        const depth = if (f.cache) |cache| draw.chantodepth(cache.image.chan) else 0;
        const needed = @min(glyph.image.depth, 8);
        if (cell == 0 or width > cell or needed > depth) {
            if (no_flush) return .{ .retry = null };
            try f.resize(f.capacity, @max(1, cell, width), @max(depth, needed));
        }
        try f.upload(slot, glyph, width);
        f.entries[slot].rune = rune;
        return .loaded;
    }

    const Batch = struct { count: usize, next: ?*TextFont, width: i32, subfont: ?Str = null };

    // cachechars leaves the next rune pending if it would displace
    // a glyph already referenced by this batch.
    fn cacheBatch(f: *TextFont, input: *Text, indexes: []u16, purpose: Purpose) !Batch {
        var n: usize = 0;
        var total: i32 = 0;
        while (n < indexes.len) {
            const rune = input.peek() orelse break;
            if (rune.value == 0) break;
            const start: u16 = @intCast((17 * @as(u32, rune.value)) & (f.capacity - 1));
            var slot = start;
            for (start..start + look) |i| {
                const e = f.entries[i];
                if (e.rune == rune.value and e.age != 0) {
                    slot = @intCast(i);
                    break;
                }
                if (e.age < f.entries[slot].age) slot = @intCast(i);
            }
            const entry = &f.entries[slot];
            if (entry.age == 0 or entry.rune != rune.value) {
                if (entry.age != 0 and f.age - entry.age < 500 and f.capacity < 1024) {
                    if (n != 0) break;
                    const cache = f.cache.?;
                    try f.resize(f.capacity * 2, cache.cell, draw.chantodepth(cache.image.chan));
                    if (purpose == .manual) break;
                    continue;
                }
                if (entry.age == f.age) break;
                const result = f.loadGlyph(rune.value, slot, n != 0, purpose) catch |err| switch (err) {
                    // Flush the valid prefix with its original font, then
                    // retry this rune and the rest of the call in the
                    // default font. Stop if the default itself failed.
                    error.UnreadableSubfont => return .{
                        .count = n,
                        .width = total,
                        .next = if (f.display.default_font == f) null else f.display.default_font,
                    },
                    else => return err,
                };
                switch (result) {
                    .loaded => {},
                    .missing => {
                        input.advance(rune.width);
                        continue;
                    },
                    .retry => |name| return .{ .count = n, .width = total, .next = f, .subfont = name },
                }
            }
            entry.age = f.age;
            total +%= f.cache.?.widths[slot];
            indexes[n] = slot;
            n += 1;
            input.advance(rune.width);
        }
        return .{ .count = n, .width = total, .next = if (n == 0) null else f };
    }

    pub const all = 1 << 24;

    /// libdraw's stringnwidth counts characters, including for UTF-8 input.
    pub fn measure(f: *TextFont, text: Text, limit: usize) !draw.Point {
        var input = text;
        var remaining = limit;
        var width: i32 = 0;
        var indexes: [64]u16 = undefined;
        var current: ?*TextFont = f;
        while (current) |font| {
            if (remaining == 0) break;
            const batch = try font.cacheBatch(&input, indexes[0..@min(remaining, indexes.len)], .measure);
            current = batch.next;
            if (batch.count == 0) continue;
            width +%= batch.width;
            font.ageFont();
            remaining -= batch.count;
        }
        return draw.Pt(width, f.font.height);
    }

    pub fn string(f: *TextFont, dst: Image, origin: draw.Point, clip: draw.Rectangle, s: Str, fg: Paint, bg: ?Paint, op: mem.Op) !draw.Point {
        return f.stringN(dst, origin, clip, .{ .utf8 = s }, all, fg, bg, op);
    }

    pub fn stringN(f: *TextFont, dst: Image, origin: draw.Point, clip: draw.Rectangle, text: Text, limit: usize, fg: Paint, bg: ?Paint, op: mem.Op) !draw.Point {
        var p = origin;
        var input = text;
        var remaining = limit;
        var indexes: [100]u16 = undefined;
        var current: ?*TextFont = f;
        while (current) |font| {
            if (remaining == 0) break;
            const batch = try font.cacheBatch(&input, indexes[0..@min(remaining, indexes.len)], .paint);
            current = batch.next;
            if (batch.count == 0) continue;
            defer font.ageFont();
            remaining -= batch.count;
            var background = bg;
            if (background) |*b| b.point.x += p.x - origin.x;
            p = try font.cache.?.text(dst, p, clip, indexes[0..batch.count], fg, background, op);
        }
        return p;
    }
};

pub const Screen = struct {
    display: *Display,
    id: u32,
    chan: u32,

    pub fn allocWindow(s: Screen, r: draw.Rectangle, refresh: Refresh, color: u32) !Image {
        // _allocwindow requests the display's channel even when the
        // target stack has a different base. The server checks compatibility.
        const chan = if (s.display.window) |w| w.image.chan else s.chan;
        return s.display.allocate(s.id, r, chan, false, refresh, color);
    }
    pub fn free(s: Screen) !void {
        try s.display.release('F', s.id, true);
    }
};

fn writePoint(w: *Io.Writer, p: draw.Point) !void {
    try w.writeInt(i32, p.x, .little);
    try w.writeInt(i32, p.y, .little);
}
fn release(d: *Display, op: u8, id: u32, visible: bool) !void {
    var buf: [6]u8 = undefined;
    buf[0] = op;
    std.mem.writeInt(u32, buf[1..5], id, .little);
    buf[5] = 'v';
    if (visible) try d.writeVisible(&buf) else try d.writeDraw(buf[0..5]);
}
/// Borrow the display-owned black or white pixel. Do not free this handle.
pub fn constant(d: *Display, white: bool) !Image {
    const slot = &d.constants[@intFromBool(white)];
    if (slot.* == null) slot.* = try d.allocImage(draw.Rect(0, 0, 1, 1), draw.GREY1, true, if (white) 0xffffffff else 0x000000ff);
    return slot.*.?;
}
pub fn allocImage(d: *Display, r: draw.Rectangle, chan: u32, repl: bool, color: u32) !Image {
    return d.allocate(0, r, chan, repl, .backup, color);
}
// Pass the target screen channel explicitly, including for public screens.
// Indexed and grayscale displays use one foreground pixel per 2x2 tile.
pub fn allocImageMix(d: *Display, chan: u32, color1: u32, color3: u32) !Image {
    const one = draw.Rect(0, 0, 1, 1);
    const textured = draw.chantodepth(chan) <= 8;
    if (!textured and d.quarter_mask == null)
        d.quarter_mask = try d.allocImage(one, draw.GREY8, true, 0x3f3f3fff);
    const fg = try d.allocImage(one, chan, !textured, color1);
    defer fg.free() catch {};
    const tile = try d.allocImage(if (textured) draw.Rect(0, 0, 2, 2) else one, chan, true, color3);
    errdefer tile.free() catch {};
    try tile.genDraw(one, fg, draw.ZP, if (textured) null else d.quarter_mask, draw.ZP, .SoverD);
    return tile;
}
fn allocate(d: *Display, screen: u32, r: draw.Rectangle, chan: u32, repl: bool, refresh: Refresh, color: u32) !Image {
    if (draw.chantodepth(chan) == 0) return error.BadChannel;
    const clip = if (repl) draw.Rect(-0x3fffffff, -0x3fffffff, 0x3fffffff, 0x3fffffff) else r;
    d.image_id = try std.math.add(u32, d.image_id, 1);
    var buf: [51]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte('b');
    try w.writeInt(u32, d.image_id, .little);
    try w.writeInt(u32, screen, .little);
    try w.writeByte(@backingInt(refresh));
    try w.writeInt(u32, chan, .little);
    try w.writeByte(@intFromBool(repl));
    for ([_]draw.Rectangle{ r, clip }) |area| {
        try writePoint(&w, area.min);
        try writePoint(&w, area.max);
    }
    try w.writeInt(u32, color, .little);
    try d.writeDraw(w.buffered());
    return .{ .display = d, .id = d.image_id, .chan = chan, .r = r, .clipr = clip, .repl = repl, .window = screen != 0 };
}

fn nameRequest(d: *Display, id: u32, name: Str, publish: ?bool) !void {
    if (name.len > 255) return error.NameTooLong;
    var buf: [7 + 255]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try w.writeByte(if (publish != null) 'N' else 'n');
    try w.writeInt(u32, id, .little);
    if (publish) |flag| try w.writeByte(@intFromBool(flag));
    try w.writeByte(@intCast(name.len));
    try w.writeAll(name);
    if (publish == null) try w.writeByte('I');
    try d.writeDraw(w.buffered());
}
pub fn namedImage(d: *Display, name: Str) !Image {
    d.image_id = try std.math.add(u32, d.image_id, 1);
    try d.nameRequest(d.image_id, name, null);
    errdefer d.release('f', d.image_id, false) catch {};
    return d.imageInfo(d.image_id);
}
// The returned image belongs to the display. Its address stays stable
// across resizes. Callers managing their own image zero use screenImage
// directly instead.
pub fn getWindow(d: *Display, refresh: Refresh) !*Image {
    return d.attachWindow(refresh, null);
}

fn attachWindow(d: *Display, refresh: Refresh, initial: ?Image) !*Image {
    const old = d.window;
    d.window = null;
    // As in libdraw, release image zero before J, but keep the old
    // window alive until its replacement screen has been allocated.
    if (initial == null) {
        if (d.base_image) |base| try base.free();
    }
    var release_stack = old != null;
    var release_window = old != null;
    errdefer {
        if (release_stack) old.?.stack.free() catch {};
        if (release_window) old.?.image.free() catch {};
    }
    const base = initial orelse try d.screenImage();
    errdefer base.free() catch {};
    if (old) |w| {
        try w.stack.free();
        release_stack = false;
    }
    const white = try d.constant(true);
    const stack = try d.allocScreen(base, white, false);
    errdefer stack.free() catch {};
    if (old) |w| {
        try w.image.free();
        release_window = false;
    }
    const im = try stack.allocWindow(base.r, refresh, 0xffffffff);
    errdefer im.free() catch {};
    if (old == null) {
        try im.genDraw(im.r, white, draw.ZP, null, draw.ZP, .SoverD);
        try d.flush();
    }
    d.base_image = base;
    d.window = .{ .stack = stack, .image = im };
    if (initial != null) return &d.window.?.image;
    var node = d.fonts.first;
    while (node) |n| : (node = n.next) {
        const pair: *FontPair = @fieldParentPtr("node", n);
        pair.select(d.dpi >= default_dpi * 3 / 2);
    }
    return &d.window.?.image;
}

fn queryDpi(d: *Display) !i32 {
    try d.writeDraw("q\x01d");
    const reply = try d.readDraw(12);
    if (reply.len != 12) return error.BadReply;
    return @import("strtol.zig").atoi(reply);
}

pub fn screenImage(d: *Display) !Image {
    try d.writeDraw("JI");
    errdefer d.release('f', 0, false) catch {};
    const base = try d.imageInfo(0);
    d.dpi = d.queryDpi() catch |err| switch (err) {
        error.ServerError, error.BadReply => 100,
        else => return err,
    };
    return base;
}
fn imageInfo(d: *Display, id: u32) !Image {
    const reply = try d.readDraw(144);
    if (reply.len != 144) return error.BadReply;
    const chan = draw.strtochan(reply[24..36]);
    if (draw.chantodepth(chan) == 0) return error.BadChannel;
    var values: [9]i32 = undefined;
    for (&values, 3..) |*v, i| {
        const field = std.mem.trim(u8, reply[12 * i ..][0..12], " ");
        v.* = std.fmt.parseInt(i32, field, 10) catch return error.BadReply;
    }
    return .{ .display = d, .id = id, .chan = chan, .repl = values[0] != 0, .r = draw.Rect(values[1], values[2], values[3], values[4]), .clipr = draw.Rect(values[5], values[6], values[7], values[8]) };
}

pub fn allocScreen(d: *Display, base: Image, fill: Image, public: bool) !Screen {
    if (base.display != d or fill.display != d) return error.DifferentDisplays;
    var buf: [14]u8 = undefined;
    buf[0] = 'A';
    std.mem.writeInt(u32, buf[5..9], base.id, .little);
    std.mem.writeInt(u32, buf[9..13], fill.id, .little);
    buf[13] = @intFromBool(public);
    // libdraw tries up to 25 screen IDs to avoid existing allocations.
    for (0..25) |_| {
        d.screen_id = try std.math.add(u32, d.screen_id, 1);
        std.mem.writeInt(u32, buf[1..5], d.screen_id, .little);
        d.writeDraw(&buf) catch |err| switch (err) {
            error.ServerError => continue,
            else => return err,
        };
        return .{ .display = d, .id = d.screen_id, .chan = base.chan };
    }
    return error.ServerError;
}
pub fn publicScreen(d: *Display, id: u32, chan: u32) !Screen {
    var buf: [9]u8 = undefined;
    buf[0] = 'S';
    std.mem.writeInt(u32, buf[1..5], id, .little);
    std.mem.writeInt(u32, buf[5..9], chan, .little);
    try d.writeDraw(&buf);
    return .{ .display = d, .id = id, .chan = chan };
}

pub fn stackWindows(d: *Display, windows: []const Image, to_front: bool) !void {
    if (windows.len == 0) return;
    if (windows.len > (draw_buffer_size - 100) / 4) return error.TooLarge;
    const n: u16 = @intCast(windows.len);
    var buf = Io.Writer.Allocating.init(d.a);
    defer buf.deinit();
    try buf.writer.writeByte('t');
    try buf.writer.writeByte(@intFromBool(to_front));
    try buf.writer.writeInt(u16, n, .little);
    for (windows) |im| {
        if (im.display != d) return error.DifferentDisplays;
        try buf.writer.writeInt(u32, im.id, .little);
    }
    try d.writeDraw(buf.written());
}
