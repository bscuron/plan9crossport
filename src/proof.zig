// Troff proof device. Render visible panels or emit compressed Plan 9 sheets.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const Book = @import("proofmap.zig").Book;
const Raster = @import("raster.zig").Raster;
const ditroff = @import("ditroff.zig");
const plot = @import("plot/canvas.zig");
const XY = plot.XY;
const word = ditroff.word;
const number = ditroff.number;
fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Options = struct {
    ppi: ?i32 = null,
    font_dir: ?Str = null,
    map_name: ?Str = null,
    debug: bool = false,
    views: i32 = 1,
    mag: f64 = 10.0 / 11.0,
    offset: XY = .{},
    fn parse(o: *Options, args: []const [:0]const u8) !usize {
        var i: usize = 0;
        while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
            const arg = args[i];
            i += 1;
            if (eq(arg, "--")) break;
            // The pinned X11 proof defines etimer as zero, so accepting
            // -t does not start the legacy file-change exit timer.
            if (eq(arg, "-t")) continue;
            if (eq(arg, "-d")) {
                o.debug = !o.debug;
                continue;
            }
            const value: Str = if (arg.len > 2) arg[2..] else blk: {
                if (i == args.len) return error.Usage;
                i += 1;
                break :blk args[i - 1];
            };
            if (arg[1] == 'M') {
                o.map_name = value;
                continue;
            }
            if (arg[1] == 'F') {
                o.font_dir = value;
                continue;
            }
            const n = try std.fmt.parseFloat(f64, value);
            if (!std.math.isFinite(n)) return error.InvalidArgument;
            switch (arg[1]) {
                'm' => if (n < 0.1 or n > 10) {
                    std.debug.print("ridiculous mag argument ignored\n", .{});
                } else {
                    o.mag = n;
                },
                '/' => o.views = if (n >= 1 and n <= 40) @intFromFloat(n) else 1,
                'x' => o.offset.x += @trunc(std.math.clamp(n * 100, -1e8, 1e8)),
                'y' => o.offset.y += @trunc(std.math.clamp(n * 100, -1e8, 1e8)),
                else => return error.Usage,
            }
        }
        return i;
    }
};
pub const Preview = struct {
    a: Alloc,
    out: *Io.Writer,
    options: Options,
    book: ?*Book = null,
    index: ?*std.ArrayList(i64) = null,
    live: ?*Live = null,
    seen: usize = 0,
    panel: draw.Rectangle = draw.ZR,
    faces: [33]Str = @splat("R"),
    mounted: [33]?[]u8 = @splat(null),
    face: usize = 1,
    size: i64 = 10,
    resolution: i64 = 720,
    pos: XY = .{},
    raster: ?Raster = null,
    sheet: ?mem.Image = null,
    sheet_dpi: ?i32 = null,
    count: i32 = 0,
    columns: i32 = 1,
    pub fn init(a: Alloc, opt: Options, out: *Io.Writer) Preview {
        var d: Preview = .{ .a = a, .options = opt, .out = out, .columns = if (opt.views == 4) 2 else @min(opt.views, 3) };
        for ([_]Str{ "R", "I", "B", "BI", "CW", "H", "HI", "HB", "S1", "S" }, 1..) |face, i| d.faces[i] = face;
        return d;
    }
    pub fn deinit(d: *Preview) void {
        if (d.raster) |*r| r.deinit();
        if (d.sheet) |*s| s.deinit();
        for (d.mounted) |entry| if (entry) |name| d.a.free(name);
    }
    pub fn control(d: *Preview, line: Str) !void {
        var fields = line;
        const command = word(&fields);
        if (command.len == 0) return;
        switch (command[0]) {
            'r' => {
                d.resolution = try number(&fields);
                if (d.resolution <= 0) return error.InvalidResolution;
            },
            'f' => {
                const n = try number(&fields);
                if (n >= 0 and n < d.faces.len and d.index == null) {
                    // Font mounts outlive the current input batch.
                    const i: usize = @intCast(n);
                    const name = word(&fields);
                    if (eq(name, d.faces[i])) return;
                    const owned = try d.a.dupe(u8, name);
                    if (d.mounted[i]) |old| d.a.free(old);
                    d.mounted[i] = owned;
                    d.faces[i] = owned;
                }
            },
            else => {},
        }
    }
    fn flush(d: *Preview) !void {
        if (d.count == 0) return;
        try mem.writememimage(d.sheet.?, d.out);
        @memset(d.sheet.?.data, 255);
        d.count = 0;
    }
    fn commit(d: *Preview) !void {
        if (d.raster) |*r| {
            if (d.live) |live| {
                try mem.memimagedraw(live.screen, d.panel, r.image, draw.ZP, null, draw.ZP, .S);
            } else if (d.options.views == 1) {
                try mem.writememimage(r.image, d.out);
            } else {
                const w = r.image.r.max.x;
                const h = r.image.r.max.y;
                if (d.sheet == null) {
                    const rows = @divTrunc(d.options.views + d.columns - 1, d.columns);
                    if (@as(i64, w) * h * rows * d.columns > 256 * 1024 * 1024) return error.ImageTooLarge;
                    d.sheet_dpi = r.dpi;
                    d.sheet = try mem.Image.init(d.a, draw.Rect(0, 0, w * d.columns, h * rows), draw.GREY8);
                    @memset(d.sheet.?.data, 255);
                }
                const x: usize = @intCast(w * @mod(d.count, d.columns));
                const y: usize = @intCast(h * @divTrunc(d.count, d.columns));
                const sheet = d.sheet.?;
                for (0..@intCast(h)) |row| {
                    const offset = (row + y) * sheet.stride + x;
                    @memcpy(sheet.data[offset..][0..r.image.stride], r.image.data[row * r.image.stride ..][0..r.image.stride]);
                }
                d.count += 1;
                if (d.count == d.options.views) try d.flush();
            }
            r.deinit();
            d.raster = null;
        }
    }
    pub fn startPage(d: *Preview, label: i64) !void {
        if (d.index) |pages| return pages.append(d.a, label);
        try d.commit();
        d.pos.y = 0;
        const divisor = @max(1, @round(real(d.resolution) / (100 * d.options.mag)));
        const dpi: i32 = d.options.ppi orelse d.sheet_dpi orelse @intFromFloat(@max(1, @round(real(d.resolution) / divisor)));
        if (d.live) |live| {
            const i = d.seen;
            d.seen += 1;
            if (i > live.current or live.current - i >= d.options.views) return;
            const slot = d.options.views - 1 - @as(i32, @intCast(live.current - i));
            const w = @max(1, @divTrunc(draw.Dx(live.screen.r), d.columns));
            const rows = @divTrunc(d.options.views + d.columns - 1, d.columns);
            const h = @max(1, @divTrunc(draw.Dy(live.screen.r), rows));
            d.panel = draw.rectaddpt(draw.Rect(0, 0, w, h), draw.Pt(w * @mod(slot, d.columns), h * @divTrunc(slot, d.columns)));
            d.raster = try Raster.init(d.a, w, h, dpi);
        } else d.raster = try Raster.init(d.a, @divTrunc(dpi * 17, 2), dpi * 11, dpi);
    }
    pub fn endPage(d: *Preview) !void {
        try d.commit();
        try d.flush();
    }
    pub fn select(d: *Preview, n: i64) !void {
        if (n < 0 or n >= d.faces.len) return error.InvalidFont;
        d.face = @intCast(n);
    }
    pub fn move(d: *Preview, x: i64) !void {
        d.pos.x += real(x);
    }
    pub fn motion(d: *Preview, op: u8, n: i64) !void {
        switch (op) {
            'v' => d.pos.y += real(n),
            'V' => d.pos.y = real(n),
            else => d.pos.x = real(n),
        }
    }
    pub fn numeric(d: *Preview, n: i64) !void {
        if (n < 0 or n > 0x10ffff) return;
        var buf: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(@intCast(n), &buf) catch return;
        try d.glyph(buf[0..len]);
    }
    pub fn glyph(d: *Preview, code: Str) !void {
        const r = if (d.raster) |*r| r else return;
        const point = d.pos.mul(720 / real(d.resolution)).add(d.options.offset.mul(720 / real(r.dpi)));
        if (@abs(point.x) > 1e8 or @abs(point.y) > 1e8) return;
        if (d.book) |book| {
            const pixel = point.mul(real(r.dpi) / 720);
            if (try book.glyph(r.image, draw.Pt(@intFromFloat(pixel.x), @intFromFloat(pixel.y)), d.faces[d.face], code, d.size, d.options.mag)) return;
        }
        try r.glyph(code, d.faces[d.face], d.size, @intFromFloat(@round(point.x)), @intFromFloat(@round(point.y)));
    }
    fn delta(data: *Str) !XY {
        const x = try number(data);
        return .{ .x = real(x), .y = real(try number(data)) };
    }
    pub fn drawing(d: *Preview, line: Str) !void {
        if (line.len == 0 or d.raster == null) return;
        const r = &d.raster.?;
        const scale = real(r.dpi) / real(d.resolution);
        var canvas = plot.Canvas.paths(r.image, d.options.offset, scale);
        const p = d.pos;
        var fields = line[1..];
        switch (line[0]) {
            'l' => {
                d.pos = p.add(try delta(&fields));
                canvas.line(p, d.pos);
            },
            'a' => {
                const center = p.add(try delta(&fields));
                d.pos = center.add(try delta(&fields));
                canvas.arc(p, d.pos, center, true);
            },
            'c', 'e' => {
                const w = real(try number(&fields));
                const h = if (line[0] == 'c') w else real(try number(&fields));
                const steps: usize = @intFromFloat(std.math.clamp(@ceil((@abs(w) + @abs(h)) * scale), 16, 4096));
                canvas.state.pos = p;
                for (1..steps + 1) |i| {
                    const rad = 2 * std.math.pi * real(i) / real(steps);
                    canvas.vec(.{ .x = p.x + w * (1 - @cos(rad)) / 2, .y = p.y + h * @sin(rad) / 2 });
                }
                d.pos.x += w;
            },
            'q', '~' => {
                var a = p;
                var b = p;
                var first = true;
                while (true) {
                    const last = ditroff.trim(fields).len == 0;
                    if (!last) d.pos = d.pos.add(try delta(&fields));
                    if (line[0] == '~' or (!first and !last)) canvas.parabola(a.midpoint(b), b.midpoint(d.pos), b);
                    if (last) break;
                    first = false;
                    a = b;
                    b = d.pos;
                }
            },
            else => {},
        }
    }
};
pub fn render(a: Alloc, data: Str, ppi: i32, out: *Io.Writer) !void {
    var preview = Preview.init(a, .{ .ppi = ppi }, out);
    defer preview.deinit();
    try ditroff.convert(&preview, data);
}

pub fn run(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var options: Options = .{};
    const i = try options.parse(args);
    var buf: [8192]u8 = undefined;
    const file = if (i == args.len or eq(args[i], "-")) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[i], .{});
    defer if (i != args.len and !eq(args[i], "-")) file.close(io);
    var reader = file.readerStreaming(io, &buf);
    return display(io, gpa, env, options, .{ .stream = &reader.interface }, out);
}
pub fn show(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, data: Str, out: *Io.Writer) !u8 {
    return display(io, gpa, env, .{}, .{ .bytes = data }, out);
}

const Source = union(enum) { bytes: Str, stream: *Io.Reader };

/// Collect a complete record and any subsequent complete lines already
/// available. A short pipe read may split even a single character command.
fn batch(reader: *Io.Reader, out: *Io.Writer) !bool {
    _ = try reader.streamDelimiterEnding(out, '\n');
    const buffered = reader.buffered();
    const end = (std.mem.findScalarLast(u8, buffered, '\n') orelse return false) + 1;
    try out.writeAll(buffered[0..end]);
    reader.toss(end);
    return true;
}
fn sheets(preview: *Preview, reader: *Io.Reader) !void {
    var lines = Io.Writer.Allocating.init(preview.a);
    defer lines.deinit();
    while (true) {
        lines.clearRetainingCapacity();
        const more = try batch(reader, &lines.writer);
        try ditroff.records(preview, lines.written());
        if (!more) break;
        try preview.out.flush();
    }
    try preview.endPage();
}

fn display(io: Io, gpa: Alloc, env: *const std.process.Environ.Map, options: Options, source: Source, out: *Io.Writer) !u8 {
    const bin = try std.process.executableDirPathAlloc(io, gpa);
    defer gpa.free(bin);
    const default = try std.fs.path.join(gpa, &.{ bin, "../font" });
    defer gpa.free(default);
    var book: ?Book = Book.openMap(io, gpa, options.font_dir orelse default, options.map_name orelse "MAP", options.debug) catch |err| if (err == error.FileNotFound and options.font_dir == null and options.map_name == null) null else return err;
    defer if (book) |*b| b.deinit();
    var preview = Preview.init(gpa, options, out);
    if (book) |*b| preview.book = b;
    defer preview.deinit();
    if (@import("window.zig").enabled(env)) {
        try browse(io, gpa, env, &preview, source);
    } else switch (source) {
        .stream => |reader| try sheets(&preview, reader),
        .bytes => |data| try ditroff.convert(&preview, data),
    }
    return 0;
}
test "split pages keep clipped line and text in distinct panels" {
    const t = std.testing;
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var d = Preview.init(t.allocator, .{ .views = 2, .mag = 0.3 }, &output.writer);
    defer d.deinit();
    try ditroff.convert(&d, "x res 720 1 1\np1\nH-240\nV240\nDl 960 0 .\np2\nH720\nV720\ns24\nf3\ncA\n");
    var reader = Io.Reader.fixed(output.written());
    var image = try mem.readmemimage(t.allocator, &reader);
    defer image.deinit();
    try t.expectEqual(draw.Rect(0, 0, 510, 330), image.r);
    try t.expectEqual(@as(u32, 0), image.pixel(draw.Pt(0, 10)));
    try t.expectEqual(@as(u32, 255), image.pixel(draw.Pt(255, 10)));
    try t.expect(std.mem.min(u8, image.data[15 * 510 ..]) < 128);
}

test "proof -F loads the requested font MAP in a ditroff stream" {
    const t = std.testing;
    var opt = Options{};
    try t.expectEqual(6, try opt.parse(&.{ "-F", "src/font", "-M", "MAP", "-d", "-t", "input" }));
    try t.expectEqualStrings("MAP", opt.map_name.?);
    try t.expect(opt.debug);
    var book = try Book.open(t.io, t.allocator, opt.font_dir.?, false);
    defer book.deinit();
    var bytes = Io.Writer.Allocating.init(t.allocator);
    defer bytes.deinit();
    var d = Preview.init(t.allocator, opt, &bytes.writer);
    defer d.deinit();
    d.book = &book;
    try ditroff.convert(&d, "x res 720 1 1\np1\nH720\nV720\ns16\nf1\nCfi\n");
    try t.expect(book.cache.count() > 0);
}

const Menu = @import("viewmenu.zig").Menu;
const items = [_]Str{ "next", "prev", "page n", "again", "bigger", "smaller", "pan", "quit" };
const Live = struct {
    screen: mem.Image,
    labels: []const i64,
    options: Options,
    current: usize = 0,
    blank: bool = false,
    reading: bool = false,
    next_pending: bool = false,
    fn command(l: *Live, raw: Str) !bool {
        var input = std.mem.trim(u8, raw, " \t");
        l.blank = false;
        l.next_pending = false;
        if (l.labels.len == 0) return false;
        if (input.len == 0) {
            if (l.current + 1 == l.labels.len) {
                l.next_pending = l.reading;
                return !l.reading;
            }
            l.current += 1;
            return false;
        }
        const arg = ditroff.trim(input[1..]);
        switch (input[0]) {
            'q' => return true,
            'c' => l.blank = true,
            'd' => l.options.debug = !l.options.debug,
            'm', 'x', 'y', '/' => |op| {
                const n = try std.fmt.parseFloat(f64, arg);
                if (!std.math.isFinite(n)) return error.InvalidArgument;
                switch (op) {
                    'm' => l.options.mag = if (n <= 0.1 or n >= 10) 10.0 / 11.0 else n,
                    '/' => l.options.views = @intFromFloat(std.math.clamp(n, 1, 40)),
                    'x' => l.options.offset.x += @trunc(std.math.clamp(n * 100, -1e8, 1e8)),
                    'y' => l.options.offset.y += @trunc(std.math.clamp(n * 100, -1e8, 1e8)),
                    else => unreachable,
                }
            },
            else => {
                if (input[0] == 'p') input = arg;
                if (input.len == 0) return false;
                if (input[0] == '+' or input[0] == '-') {
                    const steps = if (input.len == 1) 1 else @max(1, try std.fmt.parseInt(usize, input[1..], 10));
                    l.current = if (input[0] == '-') l.current -| steps else @min(l.current +| steps, l.labels.len - 1);
                } else {
                    const page = try std.fmt.parseInt(i64, input, 10);
                    for (l.labels, 0..) |numbered, i| {
                        l.current = i;
                        if (numbered >= page) break;
                    }
                }
            },
        }
        return false;
    }
    fn paint(l: *Live, src: *Preview, data: Str) !void {
        @memset(l.screen.data, 255);
        if (l.blank or l.labels.len == 0) return;
        var preview = Preview.init(src.a, l.options, src.out);
        defer preview.deinit();
        preview.book = src.book;
        if (preview.book) |b| b.debug = l.options.debug;
        preview.live = l;
        if (l.options.debug) std.debug.print("proof: page {d} mag {d} views {d}\n", .{ l.labels[l.current], l.options.mag, l.options.views });
        try ditroff.convert(&preview, data);
    }
};
// Separate the pending record from the data used to repaint the window.
// Only complete lines move into history, including a final unterminated
// line after EOF. Cancelling the worker lets quit interrupt a stalled pipe.
const Feed = struct {
    io: Io,
    lines: Io.Writer.Allocating,
    done: Io.Event = .unset,
    task: ?Io.Future(anyerror!bool) = null,

    fn read(io: Io, reader: *Io.Reader, out: *Io.Writer, done: *Io.Event) anyerror!bool {
        defer done.set(io);
        return batch(reader, out);
    }
    fn start(f: *Feed, reader: *Io.Reader) !void {
        f.done.reset();
        f.lines.clearRetainingCapacity();
        f.task = try f.io.concurrent(read, .{ f.io, reader, &f.lines.writer, &f.done });
    }
    fn deinit(f: *Feed) void {
        if (f.task) |*t| _ = t.cancel(f.io) catch false;
        f.lines.deinit();
    }
};

fn browse(io: Io, a: Alloc, env: *const std.process.Environ.Map, src: *Preview, source: Source) !void {
    var labels: std.ArrayList(i64) = .empty;
    defer labels.deinit(a);
    src.index = &labels;
    defer src.index = null;
    var history = Io.Writer.Allocating.init(a);
    defer history.deinit();
    var feed = Feed{ .io = io, .lines = Io.Writer.Allocating.init(a) };
    defer feed.deinit();
    var data: Str = "";
    switch (source) {
        .bytes => |bytes| {
            data = bytes;
            try ditroff.convert(src, data);
            if (labels.items.len == 0) return;
        },
        .stream => |reader| try feed.start(reader),
    }
    var font = try @import("font.zig").Font.open(io, a, "*default*");
    defer font.deinit();
    var win: @import("window.zig").Window = undefined;
    try win.openResizable(io, a, env, "proof", 770, 740);
    defer win.close();
    var live = Live{ .screen = try mem.Image.init(a, draw.Rect(0, 0, 770, 740), draw.XRGB32), .labels = labels.items, .options = src.options, .reading = feed.task != null };
    defer live.screen.deinit();
    var buf: [96]u8 = undefined;
    var len: usize = 0;
    var buttons: u32 = 0;
    var primary: u32 = 0;
    var menu: ?Menu = null;
    var previous: ?draw.Point = null;
    var pan = false;
    var dirty = true;
    while (true) {
        if (feed.task != null and feed.done.isSet()) {
            const more = try feed.task.?.await(io);
            feed.task = null;
            const lines = feed.lines.written();
            if (lines.len != 0) {
                // Appending to the current page changes its visible ink.
                // Later pages only need indexing until the viewer advances.
                if (live.current + 1 >= labels.items.len) dirty = true;
                try ditroff.records(src, lines);
                try history.writer.writeAll(lines);
                data = history.written();
                live.labels = labels.items;
            }
            live.reading = more;
            if (live.next_pending) {
                if (live.current + 1 < live.labels.len) {
                    live.current += 1;
                    live.next_pending = false;
                    dirty = true;
                } else if (!more) return;
            }
            if (more) try feed.start(source.stream) else if (live.labels.len == 0) return;
        }
        if (dirty) {
            try live.paint(src, data);
            if (menu) |m| try m.draw(live.screen, &font, 0);
            try win.present(live.screen);
            dirty = false;
        }
        if (feed.task != null and !try win.waitEvent(0)) {
            feed.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(12) } }) catch |err| switch (err) {
                error.Timeout => {},
                else => return err,
            };
            continue;
        }
        switch (try win.event()) {
            .close => return,
            .expose => try win.present(live.screen),
            .ignored => if (win.takeResize()) |dims| {
                const next = try mem.Image.init(a, draw.Rect(0, 0, dims.w, dims.h), draw.XRGB32);
                live.screen.deinit();
                live.screen = next;
                menu = null;
                dirty = true;
            },
            .key => |k| {
                switch (k) {
                    'q', 4, 127 => return,
                    27 => {
                        len = 0;
                        pan = false;
                        menu = null;
                        dirty = true;
                    },
                    8 => len -|= 1,
                    10 => {
                        const input = buf[0..len];
                        len = 0;
                        if (live.command(input) catch {
                            try win.label("proof: invalid command");
                            continue;
                        }) return;
                        dirty = true;
                    },
                    0xf011, 0xf00e, 0xf00f => {
                        _ = try live.command("-");
                        dirty = true;
                    },
                    0xf012, 0x80, 0xf013 => {
                        _ = try live.command("+");
                        dirty = true;
                    },
                    else => if (k >= 32 and k < 127 and len < buf.len) {
                        buf[len] = @intCast(k);
                        len += 1;
                    },
                }
                try win.label(if (len == 0) "proof" else buf[0..len]);
            },
            .mouse => |m| {
                const was = buttons;
                if (m.buttons & 1 == 0) primary = 0 else if (primary == 0) primary = m.primary;
                buttons = (m.buttons & ~@as(u32, 1)) | primary;
                const p = draw.Pt(m.x, m.y);
                if (menu) |*popup| {
                    const old = popup.selected;
                    popup.hit(p);
                    if (buttons != 4) {
                        if (buttons == 0) if (popup.selected) |index| switch (index) {
                            0 => if (try live.command("")) return,
                            1 => _ = try live.command("-"),
                            2 => {
                                buf[0] = 'p';
                                len = 1;
                                try win.label("page?");
                            },
                            3 => _ = try live.command("p"),
                            4 => live.options.mag = @min(9.99, live.options.mag * 1.1),
                            5 => live.options.mag = @max(0.11, live.options.mag / 1.1),
                            6 => pan = true,
                            7 => return,
                            else => unreachable,
                        };
                        menu = null;
                        dirty = true;
                    } else dirty = old != popup.selected;
                } else if (buttons & 7 != 0 and (pan or buttons == 1 or previous != null)) {
                    if (previous) |last| {
                        live.options.offset.x += real(p.x - last.x);
                        live.options.offset.y += real(p.y - last.y);
                        live.blank = false;
                        dirty = true;
                    }
                    previous = p;
                    pan = false;
                } else if (buttons == 4 and was == 0) {
                    menu = Menu.open(live.screen, p, 4, 0, 0, &items, &font);
                    dirty = true;
                } else {
                    previous = null;
                    if (buttons & 24 != 0) {
                        _ = try live.command(if (buttons & 8 != 0) "-" else "+");
                        dirty = true;
                    }
                }
            },
        }
    }
}
test "proof live commands honor page numbers, relative jumps and split panels" {
    const t = std.testing;
    var live = Live{ .screen = try mem.Image.init(t.allocator, draw.Rect(0, 0, 100, 60), draw.XRGB32), .labels = &.{ 1, 7, 9 }, .options = .{} };
    defer live.screen.deinit();
    _ = try live.command("p 7");
    try t.expectEqual(1, live.current);
    _ = try live.command("+3");
    try t.expectEqual(2, live.current);
    _ = try live.command("-");
    _ = try live.command("/2");
    _ = try live.command("m .3");
    var out = Io.Writer.fixed(&.{});
    var preview = Preview.init(t.allocator, .{}, &out);
    defer preview.deinit();
    try live.paint(&preview, "x res 720 1 1\np1\nH0\nV240\nDl 480 0\np7\nH0\nV480\nDl 480 0\np9\n");
    try t.expectEqual(0, live.screen.pixel(draw.Pt(5, 10)) & 0xffffff);
    try t.expectEqual(0, live.screen.pixel(draw.Pt(55, 20)) & 0xffffff);
    try t.expectEqual(0xffffff, live.screen.pixel(draw.Pt(55, 10)) & 0xffffff);
}

test "proof streamed sheets preserve a split final command and earlier font mounts" {
    const t = std.testing;
    const source = "x res 720 1 1\nx font 1 BI\np1\ns24\nf1\nH80\nV160\ncA\np2\nH0\nV240\nDl 480 0";
    var expected = Io.Writer.Allocating.init(t.allocator);
    defer expected.deinit();
    try render(t.allocator, source, 72, &expected.writer);
    var actual = Io.Writer.Allocating.init(t.allocator);
    defer actual.deinit();
    var preview = Preview.init(t.allocator, .{ .ppi = 72 }, &actual.writer);
    defer preview.deinit();
    var reader = Io.Reader.fixed(source);
    try sheets(&preview, &reader);
    try t.expectEqualSlices(u8, expected.written(), actual.written());
    var mount = [_]u8{ 'f', 'o', 'n', 't', ' ', '1', ' ', 'B' };
    try preview.control(&mount);
    mount[7] = 'R';
    try t.expectEqualStrings("B", preview.faces[1]);
}
