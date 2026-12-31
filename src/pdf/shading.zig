// Axial and radial PDF shadings. Sample the gradient in user coordinates
// so nonuniform transforms turn a radial gradient into an ellipse.
const std = @import("std");
const pdf = @import("document.zig");
const draw = @import("../draw.zig");
const clip = @import("../scanclip.zig");
const Str = []const u8;
const get = pdf.get;
const eq = pdf.eq;
const Color = [4]f64;

fn numbers(list: Str, dst: []f64) !void {
    var it = pdf.Lexer.array(list);
    for (dst) |*value| value.* = try pdf.num(it.next() orelse return error.InvalidShading);
    if (it.next() != null) return error.InvalidShading;
}

// Type 0 functions used by axial/radial shadings have one input.
// Consecutive components are packed most significant bit first, without
// alignment between samples (including 12-bit channels).
const Samples = struct {
    data: Str,
    count: usize,
    bits: u8,
    max: f64,
    encode: [2]f64,
    decode: [8]f64,

    fn parse(p: anytype, source: Str, f: *const Function) !Samples {
        const obj = p.doc.objects.get(pdf.ref(source) orelse return error.MissingStream) orelse return error.MissingStream;
        const dict = obj.value;
        const order = p.doc.resolve(get(dict, "/Order"));
        if (order.len != 0 and !eq(order, "1")) return error.UnsupportedShadingFunction;
        var sizes = pdf.Lexer.array(p.doc.resolve(get(dict, "/Size")));
        const count = try std.fmt.parseInt(usize, sizes.next() orelse return error.InvalidShading, 10);
        if (count == 0 or count > 1 << 24 or sizes.next() != null) return error.InvalidShading;
        const bits = try std.fmt.parseInt(u8, p.doc.resolve(get(dict, "/BitsPerSample")), 10);
        switch (bits) {
            1, 2, 4, 8, 12, 16, 24, 32 => {},
            else => return error.InvalidSampleDepth,
        }
        const data = try obj.contents(p.a);
        if (data.len < (count * f.count * bits + 7) / 8) return error.TruncatedSamples;
        var samples = Samples{
            .data = data,
            .count = count,
            .bits = bits,
            .max = @floatFromInt((@as(u64, 1) << @intCast(bits)) - 1),
            .encode = .{ 0, @floatFromInt(count - 1) },
            .decode = f.limits,
        };
        const encode = p.doc.resolve(get(dict, "/Encode"));
        const decode = p.doc.resolve(get(dict, "/Decode"));
        if (encode.len != 0) try numbers(encode, &samples.encode);
        if (decode.len != 0) try numbers(decode, samples.decode[0 .. f.count * 2]);
        return samples;
    }
    fn value(s: *const Samples, index: usize) f64 {
        const start = index * s.bits;
        const end = start + s.bits;
        var packed_value: u64 = 0;
        for (s.data[start / 8 .. (end + 7) / 8]) |b| packed_value = (packed_value << 8) | b;
        const shift: u6 = @intCast((8 - end % 8) % 8);
        const mask = (@as(u64, 1) << @intCast(s.bits)) - 1;
        return @as(f64, @floatFromInt((packed_value >> shift) & mask)) / s.max;
    }
    fn eval(s: *const Samples, t: f64, result: []f64) void {
        const position = std.math.clamp(s.encode[0] + t * (s.encode[1] - s.encode[0]), 0, @as(f64, @floatFromInt(s.count - 1)));
        const i: usize = @intFromFloat(position);
        const j = @min(i + 1, s.count - 1);
        const mix = position - @floor(position);
        for (result, 0..) |*dest, k| {
            const a = s.value(i * result.len + k);
            const b = s.value(j * result.len + k);
            dest.* = s.decode[k * 2] + (a + mix * (b - a)) * (s.decode[k * 2 + 1] - s.decode[k * 2]);
        }
    }
};

const Function = struct {
    count: usize,
    domain: [2]f64 = .{ 0, 1 },
    limits: [8]f64 = .{ 0, 1, 0, 1, 0, 1, 0, 1 },
    kind: union(enum) {
        samples: Samples,
        power: struct { from: Color, to: Color, exponent: f64 },
        stitch: []const Part,
    },
    const Part = struct {
        end: f64,
        encode: [2]f64,
        child: *Function,
    };
    fn parse(p: anytype, reference: Str, n: usize, depth: usize) anyerror!*Function {
        if (depth >= 8 or p.remaining.* == 0) return error.ShadingTooComplex;
        p.remaining.* -= 1;
        const doc = p.doc;
        const dict = doc.resolve(reference);
        const f = try p.a.create(Function);
        f.* = .{ .count = n, .kind = undefined };
        const domain = doc.resolve(get(dict, "/Domain"));
        if (domain.len != 0) try numbers(domain, &f.domain);
        if (f.domain[0] >= f.domain[1]) return error.InvalidShading;
        const limits = doc.resolve(get(dict, "/Range"));
        if (limits.len != 0) try numbers(limits, f.limits[0 .. n * 2]);
        for (0..n) |i| if (f.limits[2 * i] > f.limits[2 * i + 1]) return error.InvalidShading;
        const kind = get(dict, "/FunctionType");
        if (eq(kind, "0")) {
            if (limits.len == 0 or domain.len == 0) return error.InvalidShading;
            f.kind = .{ .samples = try Samples.parse(p, reference, f) };
        } else if (eq(kind, "2")) {
            var from: Color = @splat(0);
            var to: Color = @splat(1);
            const c0 = doc.resolve(get(dict, "/C0"));
            const c1 = doc.resolve(get(dict, "/C1"));
            if (c0.len > 0) try numbers(c0, from[0..n]);
            if (c1.len > 0) try numbers(c1, to[0..n]);
            f.kind = .{ .power = .{ .from = from, .to = to, .exponent = try pdf.num(doc.resolve(get(dict, "/N"))) } };
        } else if (eq(kind, "3")) {
            var functions = pdf.Lexer.array(doc.resolve(get(dict, "/Functions")));
            var bounds = pdf.Lexer.array(doc.resolve(get(dict, "/Bounds")));
            var encode = pdf.Lexer.array(doc.resolve(get(dict, "/Encode")));
            var pieces: std.ArrayList(Part) = .empty;
            var previous = f.domain[0];
            while (functions.value()) |source| {
                const end = if (bounds.next()) |token| try pdf.num(token) else f.domain[1];
                if (end <= previous or end > f.domain[1]) return error.InvalidShading;
                try pieces.append(p.a, .{
                    .end = end,
                    .encode = .{ try pdf.num(encode.next() orelse return error.InvalidShading), try pdf.num(encode.next() orelse return error.InvalidShading) },
                    .child = try parse(p, source, n, depth + 1),
                });
                previous = end;
            }
            if (previous != f.domain[1] or bounds.next() != null or encode.next() != null) return error.InvalidShading;
            f.kind = .{ .stitch = pieces.items };
        } else return error.UnsupportedShadingFunction;
        return f;
    }

    fn eval(f: *const Function, input: f64) !Color {
        const x = std.math.clamp(input, f.domain[0], f.domain[1]);
        var result: Color = @splat(0);
        switch (f.kind) {
            .samples => |*samples| samples.eval((x - f.domain[0]) / (f.domain[1] - f.domain[0]), result[0..f.count]),
            .power => |power| {
                const t = if (power.exponent == 1) x else std.math.pow(f64, x, power.exponent);
                if (!std.math.isFinite(t)) return error.InvalidShading;
                for (0..f.count) |i| result[i] = power.from[i] + t * (power.to[i] - power.from[i]);
            },
            .stitch => |pieces| {
                var lo: usize = 0;
                var hi = pieces.len - 1;
                while (lo < hi) {
                    const mid = lo + (hi - lo) / 2;
                    if (x < pieces[mid].end) hi = mid else lo = mid + 1;
                }
                const piece = pieces[lo];
                const start = if (lo == 0) f.domain[0] else pieces[lo - 1].end;
                const t = (x - start) / (piece.end - start);
                result = try piece.child.eval(piece.encode[0] + t * (piece.encode[1] - piece.encode[0]));
            },
        }
        for (0..f.count) |i| result[i] = std.math.clamp(result[i], f.limits[i * 2], f.limits[i * 2 + 1]);
        return result;
    }
};

const Gradient = struct {
    count: usize,
    functions: [4]*Function = undefined,
    separate: bool = false,
    radial: bool,
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    r: f64,
    dr: f64,
    extend: [2]bool = .{ false, false },
    domain: [2]f64 = .{ 0, 1 },
    bounds: ?[4]f64 = null,

    fn accept(g: *const Gradient, t: f64) ?f64 {
        if (!std.math.isFinite(t) or g.r + t * g.dr < 0) return null;
        if (t < 0 and !g.extend[0]) return null;
        if (t > 1 and !g.extend[1]) return null;
        return std.math.clamp(t, 0, 1);
    }
    fn parameter(g: *const Gradient, px: f64, py: f64) ?f64 {
        if (g.bounds) |b| if (px < b[0] or py < b[1] or px > b[2] or py > b[3]) return null;
        const x = px - g.x;
        const y = py - g.y;
        const dot = x * g.dx + y * g.dy;
        const d2 = g.dx * g.dx + g.dy * g.dy;
        if (!g.radial) return g.accept(dot / d2);
        // Solve |P-C(t)|² = r(t)². Later circles cover earlier ones.
        const a = d2 - g.dr * g.dr;
        const b = dot + g.r * g.dr;
        const c = x * x + y * y - g.r * g.r;
        if (a == 0) return g.accept(c / (2 * b));
        const disc = b * b - a * c;
        if (disc < 0) return null;
        const root = @sqrt(disc);
        const u = (b + root) / a;
        const v = (b - root) / a;
        return g.accept(@max(u, v)) orelse g.accept(@min(u, v));
    }
    fn shade(g: *const Gradient, t: f64) !u32 {
        const input = g.domain[0] + t * (g.domain[1] - g.domain[0]);
        var c: Color = @splat(0);
        if (g.separate) {
            for (0..g.count) |i| c[i] = (try g.functions[i].eval(input))[0];
        } else c = try g.functions[0].eval(input);
        for (c[0..g.count]) |*v| v.* = std.math.clamp(v.*, 0, 1);
        if (g.count == 4) for (c[0..3]) |*v| {
            v.* = @max(0, 1 - c[3] - v.*);
        };
        const gray = if (g.count == 1) c[0] else (299 * c[0] + 587 * c[1] + 114 * c[2]) / 1000;
        return @intFromFloat(@round(gray * 255));
    }
    fn row(g: *const Gradient, p: anytype, det: f64, span: clip.Span) !void {
        const m = p.state.ctm;
        const scale = 72 / @as(f64, @floatFromInt(p.raster.dpi));
        const v = (@as(f64, @floatFromInt(span.y)) + 0.5) * scale - m.f;
        var x = span.left;
        while (x < span.right) : (x += 1) {
            const u = (@as(f64, @floatFromInt(x)) + 0.5) * scale - m.e;
            const t = g.parameter((u * m.d - v * m.c) / det, (v * m.a - u * m.b) / det) orelse continue;
            p.raster.image.put(draw.Pt(x, span.y), try g.shade(t));
        }
    }
};

pub fn paint(p: anytype, key: Str) !void {
    const doc = p.doc;
    const table = doc.resolve(get(p.resources, "/Shading"));
    const dict = doc.resolve(get(table, key));
    const kind = get(dict, "/ShadingType");
    const radial = eq(kind, "3");
    if (!radial and !eq(kind, "2")) return error.UnsupportedShading;
    var space = doc.resolve(get(dict, "/ColorSpace"));
    const spaces = doc.resolve(get(p.resources, "/ColorSpace"));
    if (get(spaces, space).len != 0) space = doc.resolve(get(spaces, space));
    const n: usize = if (eq(space, "/DeviceGray")) 1 else if (eq(space, "/DeviceRGB")) 3 else if (eq(space, "/DeviceCMYK")) 4 else return error.UnsupportedColorSpace;
    var coords: [6]f64 = undefined;
    try numbers(doc.resolve(get(dict, "/Coords")), coords[0..if (radial) @as(usize, 6) else 4]);
    var g = Gradient{
        .radial = radial,
        .count = n,
        .x = coords[0],
        .y = coords[1],
        .dx = coords[if (radial) @as(usize, 3) else 2] - coords[0],
        .dy = coords[if (radial) @as(usize, 4) else 3] - coords[1],
        .r = if (radial) coords[2] else 0,
        .dr = if (radial) coords[5] - coords[2] else 0,
    };
    if (radial and (coords[2] < 0 or coords[5] < 0)) return error.InvalidShading;
    const box = doc.resolve(get(dict, "/BBox"));
    if (box.len != 0) {
        g.bounds = @splat(0);
        try numbers(box, &g.bounds.?);
    }
    const domain = doc.resolve(get(dict, "/Domain"));
    if (domain.len != 0) try numbers(domain, &g.domain);
    const extend = doc.resolve(get(dict, "/Extend"));
    if (extend.len != 0) {
        var l = pdf.Lexer.array(extend);
        for (&g.extend) |*b| {
            const flag = l.next() orelse return error.InvalidShading;
            if (!eq(flag, "true") and !eq(flag, "false")) return error.InvalidShading;
            b.* = eq(flag, "true");
        }
        if (l.next() != null) return error.InvalidShading;
    }
    const source = get(dict, "/Function");
    const function = doc.resolve(source);
    if (pdf.starts(function, "[")) {
        g.separate = true;
        var l = pdf.Lexer.array(function);
        for (g.functions[0..n]) |*f| f.* = try Function.parse(p, l.value() orelse return error.InvalidShading, 1, 0);
        if (l.next() != null) return error.InvalidShading;
    } else g.functions[0] = try Function.parse(p, source, n, 0);
    const m = p.state.ctm;
    const det = m.a * m.d - m.b * m.c;
    if (!std.math.isFinite(det)) return error.InvalidMatrix;
    if (@abs(det) < 1e-12) return;
    if (p.state.clip) |mask| {
        for (mask) |span| try g.row(p, det, span);
    } else {
        const size = p.raster.image.r.max;
        var y: i32 = 0;
        while (y < size.y) : (y += 1) try g.row(p, det, .{ .y = y, .left = 0, .right = size.x });
    }
}
