// PDF functions shared by shadings and spot-color tint transforms.
const std = @import("std");
const pdf = @import("document.zig");
const Str = []const u8;
const get = pdf.get;
const eq = pdf.eq;
pub const Color = [4]f64;

pub fn numbers(list: Str, dst: []f64) !void {
    var it = pdf.Lexer.array(list);
    for (dst) |*value| value.* = try pdf.num(it.next() orelse return error.InvalidShading);
    if (it.next() != null) return error.InvalidShading;
}

// Type 0 sample grids store the first input dimension contiguously.
// Consecutive components are packed most significant bit first, without
// alignment between samples (including 12-bit channels).
const Samples = struct {
    data: Str,
    size: [4]usize,
    bits: u8,
    max: f64,
    encode: [8]f64,
    decode: [8]f64,

    fn parse(p: anytype, source: Str, f: *const Function) !Samples {
        const obj = p.doc.objects.get(pdf.ref(source) orelse return error.MissingStream) orelse return error.MissingStream;
        const dict = obj.value;
        const order = p.doc.resolve(get(dict, "/Order"));
        if (order.len != 0 and !eq(order, "1")) return error.UnsupportedShadingFunction;
        var sizes = pdf.Lexer.array(p.doc.resolve(get(dict, "/Size")));
        var size: [4]usize = @splat(1);
        var count: usize = 1;
        var grid: [8]f64 = @splat(0);
        for (size[0..f.inputs], 0..) |*n, i| {
            n.* = try std.fmt.parseInt(usize, sizes.next() orelse return error.InvalidShading, 10);
            if (n.* == 0 or n.* > (1 << 24) / count) return error.InvalidShading;
            count *= n.*;
            grid[i * 2 + 1] = @floatFromInt(n.* - 1);
        }
        if (sizes.next() != null) return error.InvalidShading;
        const bits = try std.fmt.parseInt(u8, p.doc.resolve(get(dict, "/BitsPerSample")), 10);
        switch (bits) {
            1, 2, 4, 8, 12, 16, 24, 32 => {},
            else => return error.InvalidSampleDepth,
        }
        const data = try obj.contents(p.a);
        if (data.len < (count * f.count * bits + 7) / 8) return error.TruncatedSamples;
        var samples = Samples{
            .data = data,
            .size = size,
            .bits = bits,
            .max = @floatFromInt((@as(u64, 1) << @intCast(bits)) - 1),
            .encode = grid,
            .decode = f.limits,
        };
        const encode = p.doc.resolve(get(dict, "/Encode"));
        const decode = p.doc.resolve(get(dict, "/Decode"));
        if (encode.len != 0) try numbers(encode, samples.encode[0 .. f.inputs * 2]);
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
    fn eval(s: *const Samples, domain: []const f64, input: []const f64, result: []f64) void {
        // Build the at most sixteen corners of the cell enclosing the
        // input point, carrying their interpolation weights per axis.
        var offsets: [16]usize = undefined;
        var weights: [16]f64 = undefined;
        offsets[0] = 0;
        weights[0] = 1;
        var corners: usize = 1;
        var stride = result.len;
        for (input, 0..) |x, axis| {
            const i = 2 * axis;
            const t = (x - domain[i]) / (domain[i + 1] - domain[i]);
            const last = s.size[axis] - 1;
            const pos = std.math.clamp(s.encode[i] + t * (s.encode[i + 1] - s.encode[i]), 0, @as(f64, @floatFromInt(last)));
            const lo: usize = @intFromFloat(pos);
            const mix = pos - @floor(pos);
            for (0..corners) |k| {
                offsets[k] += lo * stride;
                if (mix == 0) continue;
                offsets[k + corners] = offsets[k] + stride;
                weights[k + corners] = mix * weights[k];
                weights[k] *= 1 - mix;
            }
            if (mix != 0) corners *= 2;
            stride *= s.size[axis];
        }
        for (result, 0..) |*dest, k| {
            var sum: f64 = 0;
            for (0..corners) |i| sum += weights[i] * s.value(offsets[i] + k);
            dest.* = s.decode[k * 2] + sum * (s.decode[k * 2 + 1] - s.decode[k * 2]);
        }
    }
};

pub const Function = struct {
    count: usize,
    inputs: usize,
    domain: [8]f64 = .{ 0, 1, 0, 1, 0, 1, 0, 1 },
    limits: [8]f64 = .{ 0, 1, 0, 1, 0, 1, 0, 1 },
    kind: union(enum) {
        samples: Samples,
        calculator: @import("calculator.zig"),
        power: struct { from: Color, to: Color, exponent: f64 },
        stitch: []const Part,
    },
    const Part = struct {
        end: f64,
        encode: [2]f64,
        child: *Function,
    };
    pub fn parse(p: anytype, reference: Str, n: usize, depth: usize) anyerror!*Function {
        return parseMulti(p, reference, 1, n, depth);
    }
    pub fn parseMulti(p: anytype, reference: Str, inputs: usize, n: usize, depth: usize) anyerror!*Function {
        if (inputs < 1 or inputs > 4 or n < 1 or n > 4) return error.UnsupportedColorSpace;
        if (depth >= 8 or p.remaining.* == 0) return error.ShadingTooComplex;
        p.remaining.* -= 1;
        const doc = p.doc;
        const dict = doc.resolve(reference);
        const f = try p.a.create(Function);
        f.* = .{ .count = n, .inputs = inputs, .kind = undefined };
        const domain = doc.resolve(get(dict, "/Domain"));
        if (domain.len != 0) try numbers(domain, f.domain[0 .. inputs * 2]);
        for (0..inputs) |i| if (f.domain[2 * i] >= f.domain[2 * i + 1]) return error.InvalidShading;
        const limits = doc.resolve(get(dict, "/Range"));
        if (limits.len != 0) try numbers(limits, f.limits[0 .. n * 2]);
        for (0..n) |i| if (f.limits[2 * i] > f.limits[2 * i + 1]) return error.InvalidShading;
        const kind = get(dict, "/FunctionType");
        if (inputs != 1 and !eq(kind, "0") and !eq(kind, "4")) return error.UnsupportedShadingFunction;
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
        } else if (eq(kind, "4")) {
            if (limits.len == 0 or domain.len == 0) return error.InvalidShading;
            const obj = doc.objects.get(pdf.ref(reference) orelse return error.MissingStream) orelse return error.MissingStream;
            f.kind = .{ .calculator = try @import("calculator.zig").parse(p.a, try obj.contents(p.a)) };
        } else return error.UnsupportedShadingFunction;
        return f;
    }

    pub fn eval(f: *const Function, input: f64) !Color {
        return f.evalMulti(&.{input});
    }

    pub fn evalMulti(f: *const Function, input: []const f64) anyerror!Color {
        if (input.len != f.inputs) return error.InvalidShading;
        var args: Color = @splat(0);
        for (input, 0..) |v, i| {
            if (!std.math.isFinite(v)) return error.InvalidShading;
            args[i] = std.math.clamp(v, f.domain[2 * i], f.domain[2 * i + 1]);
        }
        const x = args[0];
        var result: Color = @splat(0);
        switch (f.kind) {
            .calculator => |calculator| try calculator.evalMulti(args[0..f.inputs], result[0..f.count]),
            .samples => |*samples| samples.eval(&f.domain, args[0..f.inputs], result[0..f.count]),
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
