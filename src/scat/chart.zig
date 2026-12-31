//! Stereographic sky charts and the field shared by expand and plot.
const std = @import("std");
const records = @import("record.zig");
const Record = records.Record;
const real = records.real;
const canvas = @import("../plot/canvas.zig");
const XY = canvas.XY;
const Canvas = canvas.Canvas;
const Str = []const u8;
const rad = std.math.pi / 180.0;
pub const Field = struct {
    left: f64 = 360,
    right: f64 = 0,
    low: f64 = 90,
    high: f64 = -90,
    pub fn bounds(items: []const Record, extra: f64) Field {
        var f = Field{};
        for (items) |r| {
            f.low = @min(f.low, r.dec);
            f.high = @max(f.high, r.dec);
            f.left = @min(f.left, r.ra);
            f.right = @max(f.right, r.ra);
        }
        if (f.right - f.left > 270) {
            f.left = 360;
            f.right = -360;
            for (items) |r| {
                const ra = if (r.ra > 180) r.ra - 360 else r.ra;
                f.left = @min(f.left, ra);
                f.right = @max(f.right, ra);
            }
        }
        const dx = extra * @floor(1 / @max(0.2, @cos(rad * (f.high + f.low) * 0.5)));
        f.left = @floor((f.left - dx) / 1.25) * 1.25;
        f.right = @ceil((f.right + dx) / 1.25) * 1.25;
        const bottom = f.low - extra;
        f.low = @max(-90, if (bottom <= 0) @ceil(bottom) - 1 else @floor(bottom));
        f.high = @min(90, @ceil(f.high + extra));
        return f;
    }
    pub fn contains(f: Field, r: Record) bool {
        const x = @mod(r.ra - f.left, 360);
        return x <= f.right - f.left and r.dec >= f.low and r.dec <= f.high;
    }
    pub fn print(f: Field, out: *std.Io.Writer) !void {
        try records.angle(out, @mod(f.left, 360), true, true, false);
        try out.writeAll(" to ");
        try records.angle(out, @mod(f.right, 360), true, true, false);
        try out.writeByte('\n');
        try records.angle(out, f.low, false, true, false);
        try out.writeAll(" to ");
        try records.angle(out, f.high, false, true, false);
        try out.writeByte('\n');
    }
};
const Projection = struct {
    ra: f64,
    dec: f64,
    rotation: f64 = 0,
    scale: f64 = 1,
    fn project(p: Projection, ra: f64, dec: f64) XY {
        const lon = (p.ra - ra) * rad;
        const lat = dec * rad;
        const a = @cos(lat) * @cos(lon);
        const s = @sin(p.dec);
        const c = @cos(p.dec);
        const d = 1 + s * @sin(lat) + c * a;
        if (d < 1e-9) return .{ .x = 1e6, .y = 1e6 };
        const x = @cos(lat) * @sin(lon);
        const y = c * @sin(lat) - s * a;
        const co = @cos(p.rotation);
        const si = @sin(p.rotation);
        return (XY{ .x = x * co - y * si, .y = y * co + x * si }).mul(p.scale * 2 / d);
    }
};
fn eql(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn label(c: *Canvas, p: XY, text: Str) !void {
    c.state.pos = p;
    try c.text(text);
}
pub fn render(io: std.Io, gpa: std.mem.Allocator, out: *std.Io.Writer, items: []const Record, options: Str, sidereal: f64, latitude: f64) !void {
    if (items.len == 0) return out.writeAll("empty\n");
    var w: i32 = 512;
    var h: i32 = 512;
    var grid = true;
    var labels: u8 = 1;
    var zenith = false;
    var grey: u32 = 0x707070ff;
    var words = std.mem.tokenizeAny(u8, options, " \t");
    while (words.next()) |word| {
        if (eql(word, "nogrid")) grid = false else if (eql(word, "zenith") or eql(word, "zenithup")) zenith = true else if (eql(word, "notext") or eql(word, "nolabel")) labels = 0 else if (eql(word, "alltext") or eql(word, "alllabel")) labels = 2 else if (eql(word, "nogrey") or eql(word, "nogray")) grey = 0xffffffff else if (eql(word, "dx") or eql(word, "dy")) {
            const n = std.fmt.parseInt(u16, words.next() orelse "", 0) catch 0;
            if (n < 100) return std.debug.print("{s} {d} too small (min 100) in plot\n", .{ word, n });
            if (word[1] == 'x') w = n else h = n;
        } else return std.debug.print("syntax error in plot\n", .{});
    }
    const field = Field.bounds(items, 0);
    if (field.right <= field.left or field.high <= field.low) return std.debug.print("plot too small\n", .{});
    var p = Projection{ .ra = (field.left + field.right) * 0.5, .dec = (field.low + field.high) * 0.5 * rad };
    if (zenith) {
        const up = p.project(sidereal, latitude);
        p.rotation = std.math.atan2(up.x, up.y);
    }
    var maxx: f64 = 1e-6;
    var maxy: f64 = 1e-6;
    for ([_]f64{ field.left, p.ra, field.right }) |x| for ([_]f64{ field.low, field.high }) |y| {
        const corner = p.project(x, y);
        maxx = @max(maxx, @abs(corner.x));
        maxy = @max(maxy, @abs(corner.y));
    };
    p.scale = @min(real(w - 96) / (2 * maxx), real(h - 80) / (2 * maxy));
    var c = try Canvas.init(gpa, w, h);
    defer c.deinit();
    try c.loadUnicode(io);
    c.image.fill(0xff);
    c.state.origin = .{ .x = real(w) / 2 + 8, .y = real(h) / 2 };
    c.state.scale = .{ .x = 1, .y = -1 };
    if (grid) {
        c.state.fg = grey;
        for ([_]bool{ true, false }) |vertical| {
            const lower = if (vertical) field.left else field.low;
            const upper = if (vertical) field.right else field.high;
            const start = if (vertical) field.low else field.left;
            const end = if (vertical) field.high else field.right;
            var stride: f64 = if (vertical) 1.25 else 1;
            while ((upper - lower) / stride > 12) stride *= 2;
            var fixed = lower;
            while (fixed <= upper) : (fixed += stride) {
                for (0..33) |i| {
                    const mobile = start + real(i) * (end - start) / 32;
                    const pt = if (vertical) p.project(fixed, mobile) else p.project(mobile, fixed);
                    if (i == 0) c.state.pos = pt else c.vec(pt);
                }
                var buf: [32]u8 = undefined;
                var writer = std.Io.Writer.fixed(&buf);
                try records.angle(&writer, if (vertical) @mod(fixed, 360) else fixed, vertical, false, false);
                try label(&c, c.state.pos.add(.{ .x = if (vertical) -15 else -51, .y = if (vertical) 10 else 0 }), writer.buffered());
            }
        }
    }
    const colors = [_]u32{ 0xffee44ff, 0xe8e8e8ff, 0x666666ff, 0xcc9999ff, 0xffddddff, 0xff5555ff, 0xffcc88ff, 0xffffccff, 0x66ccffff, 0x6677ffff, 0xccddffff, 0xaadd88ff };
    const initials = "   mvMJSUNPC";
    for ([_]bool{ false, true }) |planets| for (items) |r| {
        if ((r.kind == .planet) != planets) continue;
        const pt = p.project(r.ra, r.dec);
        c.state.fg = 0xffffffff;
        switch (r.kind) {
            .planet => {
                c.state.fg = colors[r.index];
                const size = @max(7, r.semi * rad * p.scale / 3600);
                c.circle(pt, size, r.index != 2);
                if (r.index >= 3) {
                    c.state.fg = 0xff;
                    try label(&c, pt.add(.{ .x = -3 }), initials[r.index..][0..1]);
                }
            },
            .sao => {
                const m = if (r.mag == 32767) records.read(i16, r.data, 18) else r.mag;
                if (m == 32767) continue;
                const radius = @max(0, (105 - records.real(m)) / 10);
                if (radius < 3) c.state.fg = grey;
                c.circle(pt, radius, true);
            },
            .abell => {
                c.state.fg = 0x88ccffff;
                for ([_]XY{ .{ .x = -3, .y = -2 }, .{ .x = 3, .y = -2 }, .{ .y = 2 } }) |offset| c.circle(pt.add(offset), 2, false);
            },
            .ngc => {
                const radius = @max(4, records.real(records.read(i32, r.data, 12)) / 7200000 * rad * p.scale);
                c.state.fg = switch (r.data[21]) {
                    11 => 0x88ccffff,
                    12, 15, 16 => 0x55ff88ff,
                    else => 0xe0e0e0ff,
                };
                if (r.data[21] == 11) {
                    for (0..33) |k| {
                        const a = real(k) * std.math.pi / 16;
                        const q = pt.add(.{ .x = radius * @cos(a), .y = radius * @sin(a) / 2 });
                        if (k == 0) c.state.pos = q else c.vec(q);
                    }
                } else c.circle(pt, radius, false);
                if (r.data[21] == 12 or r.data[21] == 14) {
                    c.line(pt.add(.{ .x = -radius }), pt.add(.{ .x = radius }));
                    c.line(pt.add(.{ .y = -radius }), pt.add(.{ .y = radius }));
                }
            },
            .patch => continue,
        }
        if (!planets and labels != 0 and (r.kind != .sao or labels > 1 or r.mag < 40)) {
            var buf: [40]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buf);
            try r.id(&writer, false);
            c.state.fg = grey;
            try label(&c, pt.add(.{ .x = 8, .y = 6 }), writer.buffered());
        }
    };
    try @import("../memdraw.zig").writememimage(c.image, out);
}
