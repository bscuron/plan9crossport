// Decode Gouraud and bicubic patch meshes one row or patch at
// a time. Each Gouraud vertex or patch begins on a byte boundary, even for packed samples.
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
const XY = @import("../plot/canvas.zig").XY;
fn point(m: *Mesh) !XY {
    return .{ .x = try m.number(0, m.coordinate_bits), .y = try m.number(2, m.coordinate_bits) };
}
fn readColor(m: *Mesh) !Color {
    var samples: Color = @splat(0);
    for (samples[0..m.components], 0..) |*c, i| c.* = try m.number(4 + 2 * i, m.component_bits);
    return samples;
}
fn project(p: anytype, q: XY) !Vertex {
    const u = q.x;
    const v = q.y;
    const pt = p.state.ctm.point(u, v).mul(real(p.raster.dpi) / 72);
    if (!std.math.isFinite(pt.x) or !std.math.isFinite(pt.y) or @abs(pt.x) > 1e15 or @abs(pt.y) > 1e15) return error.InvalidMatrix;
    return .{ .u = u, .v = v, .x = pt.x, .y = pt.y };
}
fn vertex(m: *Mesh, p: anytype) !Vertex {
    const flag = if (m.flag_bits > 0) try m.read(m.flag_bits) else 0;
    var result = try project(p, try m.point());
    result.flag = flag;
    result.color = try m.readColor();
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

const Patch = struct {
    points: [16]XY = undefined,
    corners: [4]Color = undefined,
    // The stream traces four cubic edges clockwise, followed by the
    // four interior points of a tensor patch, also clockwise.
    const grid = [4][4]usize{ .{ 0, 1, 2, 3 }, .{ 11, 12, 13, 4 }, .{ 10, 15, 14, 5 }, .{ 9, 8, 7, 6 } };
    fn mix(a: XY, b: XY, t: f64) XY {
        return a.mul(1 - t).add(b.mul(t));
    }
    fn coons(self: *Patch) void {
        // Elevate the linear blends of opposing edges to cubics.
        const q = &self.points;
        for (1..3) |j| {
            const v = real(j) / 3;
            const left = mix(q[0], q[9], v);
            const right = mix(q[3], q[6], v);
            for (1..3) |i| {
                const u = real(i) / 3;
                const vertical = mix(q[grid[0][i]], q[grid[3][i]], v);
                const horizontal = mix(q[grid[j][0]], q[grid[j][3]], u);
                q[grid[j][i]] = vertical.add(horizontal).sub(mix(left, right, u));
            }
        }
    }
    fn cubic(q: [4]XY, t: f64) XY {
        const s = 1 - t;
        return q[0].mul(s * s * s).add(q[1].mul(3 * s * s * t)).add(q[2].mul(3 * s * t * t)).add(q[3].mul(t * t * t));
    }
    fn rasterize(self: *const Patch, m: *Mesh, p: anytype, gradient: anytype, budget: *usize) !void {
        var span: f64 = 0;
        const origin = try project(p, self.points[0]);
        for (self.points[1..]) |pt| {
            const v = try project(p, pt);
            span = @max(span, @abs(v.x - origin.x), @abs(v.y - origin.y));
        }
        const steps: usize = @intFromFloat(std.math.clamp(@ceil(2 * @sqrt(span)), 4, 64));
        if (steps * steps > budget.*) return error.ShadingTooComplex;
        budget.* -= steps * steps;
        var rows: [2][65]Vertex = undefined;
        const c = self.corners;
        for (0..steps + 1) |j| {
            const v = real(j) / real(steps);
            var controls: [4]XY = undefined;
            for (&controls, 0..) |*pt, i| {
                var column: [4]XY = undefined;
                for (&column, grid) |*entry, indices| entry.* = self.points[indices[i]];
                pt.* = cubic(column, v);
            }
            const prev = &rows[1 - j % 2];
            const row = &rows[j % 2];
            for (0..steps + 1) |i| {
                const u = real(i) / real(steps);
                row[i] = try project(p, cubic(controls, u));
                for (0..m.components) |k| {
                    const top = (1 - u) * c[0][k] + u * c[1][k];
                    const bottom = (1 - u) * c[3][k] + u * c[2][k];
                    row[i].color[k] = (1 - v) * top + v * bottom;
                }
                if (i > 0 and j > 0) {
                    try m.triangle(p, gradient, prev[i - 1], prev[i], row[i - 1]);
                    try m.triangle(p, gradient, prev[i], row[i], row[i - 1]);
                }
            }
        }
    }
};
fn patches(m: *Mesh, p: anytype, gradient: anytype, tensor: bool) !void {
    var prev: ?Patch = null;
    var budget: usize = 1 << 20;
    while (m.pos / 8 < m.data.len) {
        const flag = try m.read(m.flag_bits);
        var patch = Patch{};
        if (flag != 0) {
            if (flag > 3 or prev == null) return error.InvalidMesh;
            for (0..4) |i| patch.points[i] = prev.?.points[(3 * flag + i) % 12];
            patch.corners[0] = prev.?.corners[flag];
            patch.corners[1] = prev.?.corners[(flag + 1) % 4];
        }
        const start: usize = if (flag == 0) 0 else 4;
        const count: usize = if (tensor) 16 else 12;
        for (patch.points[start..count]) |*pt| pt.* = try m.point();
        for (patch.corners[start / 2 ..]) |*c| c.* = try m.readColor();
        m.pos = (m.pos + 7) & ~@as(usize, 7);
        if (!tensor) patch.coons();
        try patch.rasterize(m, p, gradient, &budget);
        prev = patch;
    }
}

pub fn paint(p: anytype, gradient: anytype, reference: Str, kind: u8) !void {
    const grid = kind == 5;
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
    try functions.numbers(p.doc.resolve(pdf.get(dict, "/Decode")), m.decode[0 .. 4 + m.components * 2]);
    if (kind >= 6) return m.patches(p, gradient, kind == 7);
    const stride = (m.flag_bits + @as(usize, m.coordinate_bits) * 2 + m.components * m.component_bits + 7) / 8;
    if (m.data.len % stride != 0 or m.data.len / stride > 1 << 20) return error.InvalidMesh;
    if (grid) return m.lattice(p, gradient, try std.fmt.parseInt(usize, p.doc.resolve(pdf.get(dict, "/VerticesPerRow")), 10));
    return m.freeform(p, gradient);
}

test "Coons conversion elevates curved boundaries into tensor control points" {
    var patch = Patch{};
    for (Patch.grid, 0..) |row, j| {
        for (row, 0..) |index, i| patch.points[index] = .{ .x = real(i), .y = real(j) };
    }
    patch.points[1].y -= 1.5;
    patch.points[5].x += 3;
    patch.coons();
    try std.testing.expectApproxEqAbs(0.0, patch.points[12].y, 1e-8);
    try std.testing.expectApproxEqAbs(1.5, patch.points[15].y, 1e-8);
    try std.testing.expectApproxEqAbs(4.0, patch.points[14].x, 1e-8);
    try std.testing.expectApproxEqAbs(2.0, patch.points[15].x, 1e-8);
}
