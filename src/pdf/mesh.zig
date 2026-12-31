// Decode free-form and rectangular Gouraud meshes one row or triangle at
// a time. Each vertex begins on a byte boundary, even for packed samples.
const std = @import("std");
const pdf = @import("document.zig");
const draw = @import("../draw.zig");
const clip = @import("../scanclip.zig");
const functions = @import("function.zig");
const Color = functions.Color;
const Str = []const u8;
const Mesh = @This();

data: Str,
pos: usize = 0,
components: usize,
coordinate_bits: u8,
component_bits: u8,
flag_bits: u8,
decode: [12]f64 = @splat(0),
budget: usize = 256 * 1024 * 1024,

fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn read(m: *Mesh, bits: u8) !u32 {
    const end = m.pos + bits;
    if ((end + 7) / 8 > m.data.len) return error.TruncatedMesh;
    var value: u64 = 0;
    for (m.data[m.pos / 8 .. (end + 7) / 8]) |b| value = (value << 8) | b;
    m.pos = end;
    const mask = (@as(u64, 1) << @intCast(bits)) - 1;
    return @intCast((value >> @intCast((8 - end % 8) % 8)) & mask);
}
fn number(m: *Mesh, i: usize, bits: u8) !f64 {
    const max = (@as(u64, 1) << @intCast(bits)) - 1;
    const ratio = real(try m.read(bits)) / real(max);
    return m.decode[i] + ratio * (m.decode[i + 1] - m.decode[i]);
}

const Vertex = struct {
    u: f64,
    v: f64,
    x: f64,
    y: f64,
    color: Color = @splat(0),
    flag: u32 = 0,
};
fn vertex(m: *Mesh, p: anytype) !Vertex {
    const flag = if (m.flag_bits > 0) try m.read(m.flag_bits) else 0;
    const u = try m.number(0, m.coordinate_bits);
    const v = try m.number(2, m.coordinate_bits);
    const pt = p.state.ctm.point(u, v).mul(real(p.raster.dpi) / 72);
    if (!std.math.isFinite(pt.x) or !std.math.isFinite(pt.y) or @abs(pt.x) > 1e15 or @abs(pt.y) > 1e15) return error.InvalidMatrix;
    var result = Vertex{ .u = u, .v = v, .x = pt.x, .y = pt.y, .flag = flag };
    for (result.color[0..m.components], 0..) |*c, i| c.* = try m.number(4 + 2 * i, m.component_bits);
    m.pos = (m.pos + 7) & ~@as(usize, 7);
    return result;
}
fn bound(x: f64, limit: i32) i32 {
    return @intFromFloat(std.math.clamp(x, 0, real(limit)));
}
fn triangle(m: *Mesh, p: anytype, gradient: anytype, a: Vertex, b: Vertex, c: Vertex) !void {
    const det = (b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y);
    if (@abs(det) < 1e-12) return;
    const im = p.raster.image;
    const size = im.r.max;
    const left = bound(@floor(@min(a.x, b.x, c.x)), size.x);
    const top = bound(@floor(@min(a.y, b.y, c.y)), size.y);
    const right = bound(@ceil(@max(a.x, b.x, c.x)), size.x);
    const bottom = bound(@ceil(@max(a.y, b.y, c.y)), size.y);
    const area = @as(usize, @intCast(right - left)) * @as(usize, @intCast(bottom - top));
    if (area > m.budget) return error.ShadingTooComplex;
    m.budget -= area;
    var y = top;
    while (y < bottom) : (y += 1) {
        const dy = real(y) + 0.5 - a.y;
        var x = left;
        while (x < right) : (x += 1) {
            const dx = real(x) + 0.5 - a.x;
            const wb = (dx * (c.y - a.y) - dy * (c.x - a.x)) / det;
            const wc = (dy * (b.x - a.x) - dx * (b.y - a.y)) / det;
            const wa = 1 - wb - wc;
            if (@min(wa, wb, wc) < -1e-10 or !clip.visible(p.state.clip, x, y)) continue;
            if (gradient.bounds) |box| {
                const u = wa * a.u + wb * b.u + wc * c.u;
                const v = wa * a.v + wb * b.v + wc * c.v;
                if (u < box[0] or u > box[2] or v < box[1] or v > box[3]) continue;
            }
            var color: Color = @splat(0);
            for (0..m.components) |i| color[i] = wa * a.color[i] + wb * b.color[i] + wc * c.color[i];
            // Interpolate the function input, not its (possibly nonlinear) output.
            const ink = try gradient.sample(color);
            im.put(draw.Pt(x, y), ink);
        }
    }
}
fn freeform(m: *Mesh, p: anytype, gradient: anytype) !void {
    var last: ?[3]Vertex = null;
    while (m.pos / 8 < m.data.len) {
        const v = try m.vertex(p);
        const current: [3]Vertex = if (v.flag == 0)
            .{ v, try m.vertex(p), try m.vertex(p) }
        else if (last != null and (v.flag == 1 or v.flag == 2))
            .{ last.?[if (v.flag == 1) @as(usize, 1) else 0], last.?[2], v }
        else
            return error.InvalidMesh;
        try m.triangle(p, gradient, current[0], current[1], current[2]);
        last = current;
    }
}
fn lattice(m: *Mesh, p: anytype, gradient: anytype, columns: usize) !void {
    if (columns < 2 or columns > 65536) return error.InvalidMesh;
    var prev = try p.a.alloc(Vertex, columns);
    var row = try p.a.alloc(Vertex, columns);
    for (prev) |*v| v.* = try m.vertex(p);
    while (m.pos / 8 < m.data.len) {
        for (row) |*v| v.* = try m.vertex(p);
        for (1..columns) |i| {
            try m.triangle(p, gradient, prev[i - 1], prev[i], row[i - 1]);
            try m.triangle(p, gradient, prev[i], row[i], row[i - 1]);
        }
        std.mem.swap([]Vertex, &prev, &row);
    }
}

pub fn paint(p: anytype, gradient: anytype, reference: Str, grid: bool) !void {
    const obj = p.doc.objects.get(pdf.ref(reference) orelse return error.MissingStream) orelse return error.MissingStream;
    const dict = obj.value;
    var m = Mesh{
        .data = try obj.contents(p.a),
        .components = if (gradient.direct) gradient.space.samples else 1,
        .coordinate_bits = try std.fmt.parseInt(u8, p.doc.resolve(pdf.get(dict, "/BitsPerCoordinate")), 10),
        .component_bits = try std.fmt.parseInt(u8, p.doc.resolve(pdf.get(dict, "/BitsPerComponent")), 10),
        .flag_bits = if (grid) 0 else try std.fmt.parseInt(u8, p.doc.resolve(pdf.get(dict, "/BitsPerFlag")), 10),
    };
    switch (m.coordinate_bits) {
        1, 2, 4, 8, 12, 16, 24, 32 => {},
        else => return error.InvalidMesh,
    }
    switch (m.component_bits) {
        1, 2, 4, 8, 12, 16 => {},
        else => return error.InvalidMesh,
    }
    if (!grid and m.flag_bits != 2 and m.flag_bits != 4 and m.flag_bits != 8) return error.InvalidMesh;
    const stride = (m.flag_bits + @as(usize, m.coordinate_bits) * 2 + m.components * m.component_bits + 7) / 8;
    if (m.data.len % stride != 0 or m.data.len / stride > 1 << 20) return error.InvalidMesh;
    try functions.numbers(p.doc.resolve(pdf.get(dict, "/Decode")), m.decode[0 .. 4 + m.components * 2]);
    if (grid) return m.lattice(p, gradient, try std.fmt.parseInt(usize, p.doc.resolve(pdf.get(dict, "/VerticesPerRow")), 10));
    return m.freeform(p, gradient);
}
