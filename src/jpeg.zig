// JPEG Huffman sequential and progressive decoding. Store coefficients in
// scan order, then dequantize and transform each completed 8x8 block once.
const std = @import("std");
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const ppm = @import("ppm.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Block = [64]i32;
const zigzag = [_]u8{ 0, 1, 8, 16, 9, 2, 3, 10, 17, 24, 32, 25, 18, 11, 4, 5, 12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6, 7, 14, 21, 28, 35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51, 58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63 };
// Integer Chen-Wang inverse transform with the pinned reader's rounding.
fn transform(b: *Block, comptime step: usize) void {
    const vertical = step == 8;
    const shift = if (vertical) 3 else 0;
    const bias = if (vertical) 4 else 0;
    const outshift = if (vertical) 14 else 8;
    for (0..8) |i| {
        var v: [8]i64 = undefined;
        const base = if (vertical) i else i * 8;
        for (&v, 0..) |*p, j| p.* = b[base + step * j];
        const a = (v[0] << (if (vertical) 8 else 11)) + (if (vertical) @as(i64, 8192) else @as(i64, 128));
        const c = v[4] << (if (vertical) 8 else 11);
        const even = 1108 * (v[2] + v[6]) + bias;
        const e2 = (even - 3784 * v[6]) >> shift;
        const e3 = (even + 1567 * v[2]) >> shift;
        const odd1 = 565 * (v[1] + v[7]) + bias;
        const odd3 = 2408 * (v[5] + v[3]) + bias;
        const o4 = (odd1 + 2276 * v[1]) >> shift;
        const o5 = (odd1 - 3406 * v[7]) >> shift;
        const o6 = (odd3 - 799 * v[5]) >> shift;
        const o7 = (odd3 - 4017 * v[3]) >> shift;
        const lo = [_]i64{ a + c + e3, a - c + e2, a - c - e2, a + c - e3 };
        const hi = [_]i64{ o4 + o6, (181 * (o4 - o6 + o5 - o7) + 128) >> 8, (181 * (o4 - o6 - o5 + o7) + 128) >> 8, o5 + o7 };
        for (0..4) |j| {
            b[base + step * j] = @truncate((lo[j] + hi[j]) >> outshift);
            b[base + step * (7 - j)] = @truncate((lo[j] - hi[j]) >> outshift);
        }
    }
}
fn take(s: *Str, n: usize) !Str {
    if (n > s.len) return error.Truncated;
    defer s.* = s.*[n..];
    return s.*[0..n];
}
fn short(s: Str) usize {
    return std.mem.readInt(u16, s[0..2], .big);
}
fn marker(s: *Str) !u8 {
    if ((try take(s, 1))[0] != 255) return error.BadMarker;
    while (true) {
        const c = (try take(s, 1))[0];
        if (c != 255) return c;
    }
}
const Bits = struct {
    src: *Str,
    n: u4 = 0,
    data: u8 = 0,
    fn bit(r: *Bits) !u1 {
        if (r.n == 0) {
            r.data = (try take(r.src, 1))[0];
            if (r.data == 255 and (try take(r.src, 1))[0] != 0) return error.BadStuffing;
            r.n = 8;
        }
        r.n -= 1;
        defer r.data <<= 1;
        return @truncate(r.data >> 7);
    }
    fn unsigned(r: *Bits, n: u8) !i32 {
        var v: i32 = 0;
        for (0..n) |_| v = v * 2 + try r.bit();
        return v;
    }
    fn signed(r: *Bits, n: u8) !i32 {
        if (n == 0) return 0;
        if (n > 15) return error.BadCoefficient;
        const value = try r.unsigned(n);
        const high = @as(i32, 1) << @intCast(n);
        return if (value < high >> 1) value + 1 - high else value;
    }
};
const Table = struct {
    counts: Str = "",
    symbols: Str = "",
    fn symbol(t: Table, r: *Bits) !u8 {
        var index: usize = 0;
        var code: usize = 0;
        for (t.counts) |count| {
            code = code * 2 + try r.bit();
            if (code < count) return t.symbols[index + code];
            code -= count;
            index += count;
        }
        return error.InvalidHuffmanCode;
    }
};
const Plane = struct {
    id: u8 = 0,
    h: usize = 1,
    v: usize = 1,
    qt: u8 = 0,
    stride: usize = 0,
    blocks: []Block = &.{},
    dc: Table = .{},
    ac: Table = .{},
    prediction: i32 = 0,
    fn sample(p: Plane, x: usize, y: usize) i32 {
        return p.blocks[(y / 8) * p.stride + x / 8][(y % 8) * 8 + x % 8];
    }
};
const Scan = struct {
    start: usize,
    end: usize,
    refine: bool,
    unit: i32,
    eob: i32 = 0,
    // The command-line reader dequantizes progressive scans immediately,
    // applying the table entry at the start of a run for refinement bits.
    // Document viewers dequantize once after all refinements.
    quant: ?*const Block = null,
    fn scale(s: Scan, k: usize) i32 {
        return if (s.quant) |q| s.unit * q[k] else s.unit;
    }
    fn correction(s: Scan, r: *Bits, v: *i32, k: usize) !void {
        if (try r.bit() == 1 and (s.quant != null or v.* & s.unit == 0)) v.* = try std.math.add(i32, v.*, if (v.* < 0) -s.scale(k) else s.scale(k));
    }
    fn decode(s: *Scan, r: *Bits, p: *Plane, b: *Block) !void {
        if (s.start == 0) {
            if (s.refine) {
                if (try r.bit() == 1) b[0] |= s.scale(0);
            } else {
                p.prediction = try std.math.add(i32, p.prediction, try r.signed(try p.dc.symbol(r)));
                b[0] = try std.math.mul(i32, p.prediction, s.scale(0));
            }
        }
        var k = @max(s.start, 1);
        while (k <= s.end and s.eob == 0) {
            const rs = try p.ac.symbol(r);
            const size = rs & 15;
            var skip = rs >> 4;
            if (size == 0 and skip != 15) {
                s.eob = (@as(i32, 1) << @intCast(skip)) + try r.unsigned(skip);
                break;
            }
            if (s.refine and size > 1) return error.BadRefinement;
            const begin = k;
            const new = try r.signed(size);
            while (k <= s.end) : (k += 1) {
                if (s.refine and b[k] != 0) {
                    try s.correction(r, &b[k], k);
                } else if (skip > 0) {
                    skip -= 1;
                } else break;
            }
            if (k > s.end) return error.BadRun;
            b[k] = try std.math.mul(i32, new, s.scale(if (s.refine) begin else k));
            k += 1;
        }
        if (s.eob != 0) {
            if (s.refine) while (k <= s.end) : (k += 1) {
                if (b[k] != 0) try s.correction(r, &b[k], k);
            };
            s.eob -= 1;
        }
    }
};
const Frame = struct {
    w: usize = 0,
    h: usize = 0,
    mh: usize = 1,
    mv: usize = 1,
    planes: [3]Plane = @splat(.{}),
    n: usize = 0,
    dc: [4]Table = @splat(.{}),
    ac: [4]Table = @splat(.{}),
    quant: [4]?Block = @splat(null),
    restart: usize = 0,
    scans: usize = 0,
    progressive: bool = false,
    legacy: bool = false,
    fn deinit(f: *Frame, a: Alloc) void {
        for (f.planes) |p| a.free(p.blocks);
    }
    fn header(f: *Frame, a: Alloc, s: Str) !void {
        if (f.n != 0 or s.len < 6 or s[0] != 8 or (s[5] != 1 and s[5] != 3)) return error.UnsupportedFrame;
        f.h = short(s[1..]);
        f.w = short(s[3..]);
        f.n = s[5];
        if (f.h == 0 or f.w == 0 or s.len != 6 + 3 * f.n) return error.InvalidFrame;
        if (f.w > 64 * 1024 * 1024 / f.h) return error.ImageTooLarge;
        for (f.planes[0..f.n], 0..) |*p, i| {
            const desc = s[6 + i * 3 ..];
            p.id = desc[0];
            p.h = desc[1] >> 4;
            p.v = desc[1] & 15;
            p.qt = desc[2];
            if (p.h == 0 or p.h > 4 or p.v == 0 or p.v > 4 or p.qt > 3) return error.BadSampling;
            f.mh = @max(f.mh, p.h);
            f.mv = @max(f.mv, p.v);
        }
        for (f.planes[0..f.n]) |*p| {
            p.stride = ceil(f.w, 8 * f.mh) * p.h;
            p.blocks = try a.alloc(Block, p.stride * p.v * ceil(f.h, 8 * f.mv));
            @memset(p.blocks, @splat(0));
        }
    }
    fn ceil(n: usize, by: usize) usize {
        return (n + by - 1) / by;
    }
    fn scan(f: *Frame, s: Str, src: *Str) !void {
        if (s.len < 6 or s[0] == 0 or s[0] > f.n or s.len != 4 + 2 * @as(usize, s[0])) return error.InvalidScan;
        var selected: [3]*Plane = undefined;
        const planes = selected[0..s[0]];
        for (planes, 0..) |*item, i| {
            const id = s[1 + i * 2];
            const index = s[2 + i * 2];
            if (index & 0xcc != 0) return error.BadTable;
            for (f.planes[0..f.n]) |*p| {
                if (p.id != id) continue;
                for (planes[0..i]) |prior| if (prior == p) return error.InvalidScan;
                item.* = p;
                p.dc = f.dc[index >> 4];
                p.ac = f.ac[index & 15];
                p.prediction = 0;
                break;
            } else return error.BadComponent;
        }
        const spec = s[s.len - 3 ..];
        const high = spec[2] >> 4;
        const low = spec[2] & 15;
        if (spec[0] > spec[1] or spec[1] > 63 or low > 13 or (high != 0 and high != low + 1)) return error.InvalidScan;
        if ((!f.progressive and (spec[0] != 0 or spec[1] != 63 or spec[2] != 0)) or (f.progressive and (if (spec[0] == 0) spec[1] != 0 else planes.len != 1))) return error.InvalidScan;
        var state = Scan{ .start = spec[0], .end = spec[1], .refine = high != 0, .unit = @as(i32, 1) << @intCast(low) };
        const single = planes.len == 1;
        const across = ceil(f.w * (if (single) planes[0].h else 1), 8 * f.mh);
        const down = ceil(f.h * (if (single) planes[0].v else 1), 8 * f.mv);
        var bits = Bits{ .src = src };
        var rst: u3 = 0;
        for (0..across * down) |mcu| {
            if (f.restart != 0 and mcu > 0 and mcu % f.restart == 0) {
                if (try marker(src) != @as(u8, 0xd0) + rst) return error.MissingRestart;
                rst +%= 1;
                bits.n = 0;
                state.eob = 0;
                for (planes) |p| p.prediction = 0;
            }
            for (planes) |p| {
                if (f.legacy and f.progressive) {
                    if (f.quant[p.qt]) |*q| state.quant = q else return error.MissingQuantization;
                }
                const rows = if (single) 1 else p.v;
                const cols = if (single) 1 else p.h;
                for (0..rows) |y| for (0..cols) |x| {
                    const index = (mcu / across * rows + y) * p.stride + mcu % across * cols + x;
                    try state.decode(&bits, p, &p.blocks[index]);
                };
            }
        }
        f.scans += 1;
    }
    fn decode(f: *Frame, a: Alloc, src: *Str) !void {
        if (try marker(src) != 0xd8) return error.InvalidJPEG;
        while (true) {
            const code = try marker(src);
            if (code == 0xd9) break;
            const len = short(try take(src, 2));
            if (len < 2) return error.BadLength;
            var seg = try take(src, len - 2);
            switch (code) {
                0xc0, 0xc1, 0xc2 => {
                    f.progressive = code == 0xc2;
                    try f.header(a, seg);
                },
                0xdd => {
                    if (seg.len != 2) return error.BadRestart;
                    f.restart = short(seg);
                },
                0xdb => while (seg.len > 0) {
                    const id = (try take(&seg, 1))[0];
                    if (id & 0xec != 0) return error.BadTable;
                    var q: Block = undefined;
                    for (&q) |*v| v.* = if (id < 16) (try take(&seg, 1))[0] else @intCast(short(try take(&seg, 2)));
                    f.quant[id & 3] = q;
                },
                0xc4 => while (seg.len > 0) {
                    const id = (try take(&seg, 1))[0];
                    if (id & 0xec != 0) return error.BadTable;
                    const counts = try take(&seg, 16);
                    var n: usize = 0;
                    for (counts) |c| n += c;
                    if (n > 256) return error.BadTable;
                    const t = Table{ .counts = counts, .symbols = try take(&seg, n) };
                    if (id < 16) f.dc[id] = t else f.ac[id & 3] = t;
                },
                0xda => try f.scan(seg, src),
                0xe0...0xef, 0xfe => {},
                else => return error.UnsupportedJPEG,
            }
        }
        if (f.scans == 0) return error.EmptyImage;
        for (f.planes[0..f.n]) |p| {
            const q = f.quant[p.qt] orelse return error.MissingQuantization;
            for (p.blocks) |*block| {
                var b: Block = undefined;
                for (block, zigzag, q) |coeff, index, mult| b[index] = if (f.legacy and f.progressive) coeff else try std.math.mul(i32, coeff, mult);
                transform(&b, 1);
                transform(&b, 8);
                block.* = b;
            }
        }
    }
};
const Samples = struct {
    first: *const Frame,
    second: ?*const Frame = null,
    direct: bool = false,
    chan: u32,
    pub fn pixel(s: Samples, x: usize, y: usize) ![3]i32 {
        const frame = if (s.second != null and y % 2 == 0) s.second.? else s.first;
        const row = if (s.second == null) y else y / 2;
        var values: [3]i32 = undefined;
        for (frame.planes[0..frame.n], 0..) |p, i| {
            const v = p.sample(x * p.h / frame.mh, row * p.v / frame.mv);
            values[i] = std.math.clamp(v, -32768, 32767) + 128;
            if (!s.direct or frame.n == 1) values[i] = std.math.clamp(values[i], 0, 255);
        }
        if (frame.n == 1) return @splat(values[0]);
        if (!s.direct and s.chan == d.CMAP8) return values;
        const l = values[0] << 11;
        const cb = values[1] - 128;
        const cr = values[2] - 128;
        const r = std.math.clamp((l + 2871 * cr) >> 11, 0, 255);
        const g = std.math.clamp((l - 705 * cb - 1463 * cr) >> 11, 0, 255);
        const b = std.math.clamp((l + 3629 * cb) >> 11, 0, 255);
        if (s.chan == d.GREY8 and !s.direct) return .{ b, g, r };
        return .{ r, g, b };
    }
};
pub const Options = struct { direct: bool = false, fields: bool = false, legacy: bool = false };
pub fn read(a: Alloc, data: Str, opts: ppm.Options, options: Options) !mem.Image {
    var src = data;
    return next(a, &src, opts, options);
}
pub fn next(a: Alloc, src: *Str, opts: ppm.Options, options: Options) !mem.Image {
    const direct = options.direct;
    const fields = options.fields;
    var first: Frame = .{ .legacy = options.legacy };
    defer first.deinit(a);
    try first.decode(a, src);
    var second: Frame = .{ .legacy = options.legacy };
    defer second.deinit(a);
    if (fields) {
        try second.decode(a, src);
        if (first.w != second.w or first.h != second.h or first.n != second.n) return error.FieldMismatch;
    }
    const samples = Samples{ .first = &first, .second = if (fields) &second else null, .direct = direct, .chan = opts.chan };
    var opt = opts;
    opt.ycbcr = !direct and first.n == 3;
    return ppm.convert(a, @intCast(first.w), @intCast(if (fields) first.h * 2 else first.h), first.n == 1, opt, samples);
}
test "JPEG constant DC output and short segments" {
    var b: Block = @splat(0);
    b[0] = 80;
    transform(&b, 1);
    transform(&b, 8);
    try std.testing.expectEqual(@as(Block, @splat(10)), b);
    try std.testing.expectError(error.Truncated, read(std.testing.allocator, "\xff\xd8\xff\xc0\x00\x11", .{}, .{}));
}
test "one gray sample decodes in one sequential or two progressive scans" {
    const t = std.testing;
    const counts = "\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";
    var buf: [256]u8 = undefined;
    for ([_]bool{ false, true }) |progressive| {
        var out = std.Io.Writer.fixed(&buf);
        try out.writeAll("\xff\xd8\xff\xdb\x00\x43\x00");
        try out.splatByteAll(1, 64);
        try out.writeAll(if (progressive) "\xff\xc2" else "\xff\xc0");
        try out.writeAll("\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00");
        try out.writeAll("\xff\xc4\x00\x26\x00" ++ counts ++ "\x00\x10" ++ counts ++ "\x00");
        const start = "\xff\xda\x00\x08\x01\x01\x00";
        if (progressive) try out.writeAll(start ++ "\x00\x00\x00\x7f" ++ start ++ "\x01\x3f\x00\x7f") else try out.writeAll(start ++ "\x00\x3f\x00\x3f");
        try out.writeAll("\xff\xd9");
        var image = try read(t.allocator, out.buffered(), .{ .chan = d.RGB24 }, .{});
        defer image.deinit();
        try t.expectEqual(d.GREY8, image.chan);
        try t.expectEqual(128, image.pixel(d.Pt(0, 0)));
        const pair = try std.mem.concat(t.allocator, u8, &.{ out.buffered(), out.buffered(), out.buffered() });
        defer t.allocator.free(pair);
        var source: Str = pair;
        var frame = try next(t.allocator, &source, .{ .chan = d.GREY8 }, .{ .fields = true });
        defer frame.deinit();
        try t.expectEqual(2, d.Dy(frame.r));
        try t.expectEqualSlices(u8, out.buffered(), source);
        try t.expectError(error.Truncated, next(t.allocator, &source, .{ .chan = d.GREY8 }, .{ .fields = true }));
        for (0..out.buffered().len) |end| {
            if (read(t.allocator, out.buffered()[0..end], .{}, .{})) |unexpected| {
                var im = unexpected;
                im.deinit();
                return error.UnexpectedTruncation;
            } else |_| {}
        }
    }
}
// Boffset in readjpg.c counts bytes across scans, fields and frames,
// including any zero padding skipped between markers.
const Markers = struct {
    offset: u64 = 0,
    found: u8 = 0,
    table: Str = "",

    // readjpg diagnoses table selectors as each segment arrives, before
    // looking for a scan, EOI, or the next field of an interlaced pair.
    fn tables(m: *Markers, code: u8, payload: Str, baseline: bool) !void {
        const huffman = code == 0xc4;
        m.table = if (huffman) "Huffman" else "quantization";
        var remaining = payload;
        while (remaining.len != 0) {
            const id = (try take(&remaining, 1))[0];
            m.found = id;
            if (id >> 4 > 1) return error.TableClass;
            if (id & 15 > 3 or (huffman and baseline and id & 15 > 1)) return error.TableIndex;
            if (huffman) {
                const counts = try take(&remaining, 16);
                var n: usize = 0;
                for (counts) |count| n += count;
                _ = try take(&remaining, n);
            } else {
                _ = try take(&remaining, if (id < 16) 64 else 128);
            }
        }
    }

    fn start(m: *Markers, r: *std.Io.Reader) !void {
        while (true) {
            const c = try r.takeByte();
            m.offset += 1;
            if (c == 0xff) return;
            if (c != 0) {
                m.found = c;
                return error.ExpectedMarker;
            }
            std.debug.print("ReadJPG: skipping zero byte at offset {d}\n", .{m.offset});
        }
    }
};

// Consume a single JPEG codestream without reading the following field.
// APP and comment payloads may contain ff d9. Only interpret markers
// between complete segments and after unstuffing scan markers.
fn copyFrame(r: *std.Io.Reader, w: *std.Io.Writer, markers: *Markers) !bool {
    var initial = true;
    var scan = false;
    var saw_scan = false;
    var first_segment = true;
    var frame_type: u8 = 0;
    var components: u8 = 0;
    while (true) {
        if (scan) markers.offset += try r.streamDelimiter(w, 0xff);
        markers.start(r) catch |err| {
            if (initial and err == error.EndOfStream) return false;
            return err;
        };
        try w.writeByte(0xff);
        var code: u8 = 0xff;
        while (code == 0xff) {
            code = try r.takeByte();
            markers.offset += 1;
            try w.writeByte(code);
        }
        if (initial) {
            if (code != 0xd8) return error.InvalidJPEG;
            initial = false;
            continue;
        }
        if (scan and (code == 0 or (code >= 0xd0 and code <= 0xd7))) continue;
        if (code == 0xd9) return if (saw_scan) true else error.EmptyImage;
        if (code == 0) return error.ZeroMarker;
        const n = try r.takeInt(u16, .big);
        if (n < 2) return error.BadLength;
        try w.writeInt(u16, n, .big);
        const segment = try w.writableSlice(n - 2);
        try r.readSliceAll(segment);
        markers.offset += n;
        switch (code) {
            0xc0, 0xc1, 0xc2 => {
                if (segment.len < 6) return error.Truncated;
                frame_type = code;
                components = segment[5];
                var desc: Str = segment[6..];
                for (0..components) |_| {
                    const sampling = (try take(&desc, 3))[1];
                    if (sampling >> 4 == 0 or sampling & 15 == 0) return error.ZeroSampling;
                }
            },
            0xc4, 0xdb => try markers.tables(code, segment, frame_type == 0xc0),
            0xda => {
                if (frame_type == 0) return error.UnsupportedJPEG;
                if (segment.len == 0) return error.Truncated;
                if (!saw_scan and (segment[0] != components or (components != 1 and components != 3))) {
                    return if (frame_type == 0xc2) error.ProgressiveComponents else error.BaselineComponents;
                }
            },
            0xe0 => {
                if (first_segment and segment.len >= 7 and std.mem.startsWith(u8, segment, "JFIF") and (segment[5] > 1 or segment[6] > 2)) return error.UnsupportedJPEG;
            },
            0xdd, 0xe1...0xef, 0xfe => {},
            else => return error.UnsupportedJPEG,
        }
        first_segment = false;
        scan = code == 0xda;
        saw_scan = saw_scan or scan;
    }
}

pub const Sequence = struct {
    a: Alloc,
    reader: *std.Io.Reader,
    opt: ppm.Options,
    jpeg: Options,
    seen: bool = false,
    markers: Markers = .{},
    second: bool = false,

    pub fn frame(seq: *Sequence) !?mem.Image {
        var bytes = std.Io.Writer.Allocating.init(seq.a);
        defer bytes.deinit();
        seq.second = false;
        if (!(copyFrame(seq.reader, &bytes.writer, &seq.markers) catch |err| return if (err == error.EndOfStream) error.Truncated else err)) {
            if (!seq.seen) return error.Truncated;
            return null;
        }
        if (seq.jpeg.fields) {
            seq.second = true;
            if (!(copyFrame(seq.reader, &bytes.writer, &seq.markers) catch |err| return if (err == error.EndOfStream) error.Truncated else err)) return error.Truncated;
        }
        seq.second = false;
        seq.seen = true;
        return try read(seq.a, bytes.written(), seq.opt, seq.jpeg);
    }
};

test "JPEG sequence respects marker payloads, scan stuffing, restarts and EOF" {
    const t = std.testing;
    const data = "\xff\xd8\xff\xe0\x00\x05\xff\xd9!\xff\xc0\x00\x0b\x08\x00\x01\x00\x01\x01\x01\x11\x00\xff\xda\x00\x03\x01abc\xff\x00\xd9\xff\xd3a\xff\xda\x00\x03\x01x\xff\xd9";
    var r = std.Io.Reader.fixed(data ++ data);
    var storage: [data.len]u8 = undefined;
    var markers: Markers = .{};
    for (0..2) |_| {
        var w = std.Io.Writer.fixed(&storage);
        try t.expect(try copyFrame(&r, &w, &markers));
        try t.expectEqualStrings(data, w.buffered());
    }
    var w = std.Io.Writer.fixed(&storage);
    try t.expect(!try copyFrame(&r, &w, &markers));
    try t.expectEqual(2 * data.len, markers.offset);
}
