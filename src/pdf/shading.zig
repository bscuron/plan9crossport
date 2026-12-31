// Function-based, axial and radial PDF shadings. Sample the gradient in user coordinates
// so nonuniform transforms turn a radial gradient into an ellipse.
const std = @import("std");
const pdf = @import("document.zig");
const draw = @import("../draw.zig");
const clip = @import("../scanclip.zig");
const Str = []const u8;
const get = pdf.get;
const eq = pdf.eq;
const functions = @import("function.zig");
const Color = functions.Color;
const Function = functions.Function;
const numbers = functions.numbers;

const Gradient = struct {
    space: @import("colorspace.zig"),
    functions: [4]*Function = undefined,
    separate: bool = false,
    direct: bool = false,
    radial: bool,
    x: f64,
    y: f64,
    dx: f64,
    dy: f64,
    r: f64,
    dr: f64,
    extend: [2]bool = .{ false, false },
    domain: [4]f64 = .{ 0, 1, 0, 1 },
    inverse: ?[6]f64 = null,
    bounds: ?[4]f64 = null,

    fn accept(g: *const Gradient, t: f64) ?f64 {
        if (!std.math.isFinite(t) or g.r + t * g.dr < 0) return null;
        if (t < 0 and !g.extend[0]) return null;
        if (t > 1 and !g.extend[1]) return null;
        return std.math.clamp(t, 0, 1);
    }
    fn parameter(g: *const Gradient, px: f64, py: f64) ?f64 {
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
    fn shade(g: *const Gradient, px: f64, py: f64) !?u32 {
        if (g.bounds) |b| if (px < b[0] or py < b[1] or px > b[2] or py > b[3]) return null;
        var args: [2]f64 = .{ 0, 0 };
        if (g.inverse) |m| {
            args[0] = m[0] * px + m[2] * py + m[4];
            args[1] = m[1] * px + m[3] * py + m[5];
            for (args, 0..) |coordinate, i| {
                if (coordinate < g.domain[i * 2] or coordinate > g.domain[i * 2 + 1]) return null;
            }
        } else {
            const t = g.parameter(px, py) orelse return null;
            args[0] = g.domain[0] + t * (g.domain[1] - g.domain[0]);
        }
        return try g.sample(.{ args[0], args[1], 0, 0 });
    }
    pub fn sample(g: *const Gradient, components: Color) !u32 {
        if (g.direct) return g.space.convert(components);
        const input = components[0..g.functions[0].inputs];
        var c: Color = @splat(0);
        if (g.separate) {
            for (0..g.space.samples) |i| c[i] = (try g.functions[i].evalMulti(input))[0];
        } else c = try g.functions[0].evalMulti(input);
        return try g.space.convert(c);
    }
    fn row(g: *const Gradient, p: anytype, det: f64, span: clip.Span) !void {
        const m = p.state.ctm;
        const scale = 72 / @as(f64, @floatFromInt(p.raster.dpi));
        const v = (@as(f64, @floatFromInt(span.y)) + 0.5) * scale - m.f;
        var x = span.left;
        while (x < span.right) : (x += 1) {
            const u = (@as(f64, @floatFromInt(x)) + 0.5) * scale - m.e;
            const color = try g.shade((u * m.d - v * m.c) / det, (v * m.a - u * m.b) / det) orelse continue;
            p.raster.image.put(draw.Pt(x, span.y), color);
        }
    }
};

pub fn paint(p: anytype, key: Str) !void {
    const doc = p.doc;
    const table = doc.resolve(get(p.resources, "/Shading"));
    return paintReference(p, get(table, key));
}

pub fn paintReference(p: anytype, reference: Str) !void {
    const doc = p.doc;
    const dict = doc.resolve(reference);
    const kind = get(dict, "/ShadingType");
    const radial = eq(kind, "3");
    const mesh = kind.len == 1 and kind[0] >= '4' and kind[0] <= '7';
    const inputs: usize = if (eq(kind, "1")) 2 else 1;
    if (!mesh and inputs == 1 and !radial and !eq(kind, "2")) return error.UnsupportedShading;
    const space = try @import("colorspace.zig").resolve(p, get(dict, "/ColorSpace"));
    if (space.palette != null) return error.UnsupportedColorSpace;
    const n = space.samples;
    var coords: [6]f64 = @splat(0);
    if (!mesh and inputs == 1) try numbers(doc.resolve(get(dict, "/Coords")), coords[0..if (radial) @as(usize, 6) else 4]);
    var g = Gradient{
        .radial = radial,
        .space = space,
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
    if (domain.len != 0) try numbers(domain, g.domain[0 .. 2 * inputs]);
    if (inputs == 2) {
        var matrix: [6]f64 = .{ 1, 0, 0, 1, 0, 0 };
        const values = doc.resolve(get(dict, "/Matrix"));
        if (values.len != 0) try numbers(values, &matrix);
        const a, const b, const c, const d, const e, const f = matrix;
        const determinant = a * d - b * c;
        if (@abs(determinant) < 1e-12) return;
        g.inverse = .{
            d / determinant,               -b / determinant,              -c / determinant, a / determinant,
            (c * f - d * e) / determinant, (b * e - a * f) / determinant,
        };
    }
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
    if (mesh and source.len == 0) {
        g.direct = true;
    } else if (pdf.starts(function, "[")) {
        g.separate = true;
        var l = pdf.Lexer.array(function);
        for (g.functions[0..n]) |*f| f.* = try Function.parseMulti(p, l.value() orelse return error.InvalidShading, inputs, 1, 0);
        if (l.next() != null) return error.InvalidShading;
    } else g.functions[0] = try Function.parseMulti(p, source, inputs, n, 0);
    if (mesh) return @import("mesh.zig").paint(p, &g, reference, kind[0] - '0');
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
