// The current path is independent of the saved graphics state. Transform
// vertices at construction, so changes of matrix within a path are preserved.
const std = @import("std");
const pdf = @import("document.zig");
const plot = @import("../plot/canvas.zig");
const XY = plot.XY;
const eq = pdf.eq;
const num = pdf.num;
const Str = []const u8;
const Alloc = std.mem.Allocator;

fn gray(r: f64, g: f64, b: f64) u32 {
    return @intFromFloat(@round(std.math.clamp(0.299 * r + 0.587 * g + 0.114 * b, 0, 1) * 255));
}
fn color(parts: []const Str) !u32 {
    return switch (parts.len) {
        1 => @intFromFloat(@round(std.math.clamp(try num(parts[0]), 0, 1) * 255)),
        3 => gray(try num(parts[0]), try num(parts[1]), try num(parts[2])),
        4 => blk: {
            const white = 1 - try num(parts[3]);
            break :blk gray(white - try num(parts[0]), white - try num(parts[1]), white - try num(parts[2]));
        },
        else => error.InvalidColor,
    };
}
pub const Path = struct {
    pts: std.ArrayList(XY) = .empty,
    ends: std.ArrayList(usize) = .empty,
    fn first(path: Path) usize {
        return path.ends.getLastOrNull() orelse 0;
    }
    fn close(path: *Path, a: Alloc) !void {
        if (path.pts.items.len > path.first()) try path.pts.append(a, path.pts.items[path.first()]);
    }
    fn end(path: *Path, a: Alloc) !void {
        if (path.pts.items.len > path.first()) try path.ends.append(a, path.pts.items.len);
    }
    fn cubic(path: *Path, a: Alloc, b: XY, c: XY, d: XY) !void {
        const start = path.pts.getLastOrNull() orelse return error.MissingPath;
        for (1..25) |i| {
            const t = @as(f64, @floatFromInt(i)) / 24;
            const u = 1 - t;
            const p = start.mul(u * u * u).add(b.mul(3 * u * u * t)).add(c.mul(3 * u * t * t)).add(d.mul(t * t * t));
            try path.pts.append(a, p);
        }
    }
    pub fn op(path: *Path, p: anytype, key: Str, args: []const Str) !void {
        const a = p.a;
        const s = &p.state;
        const m = s.ctm;
        if (eq(key, "g") or eq(key, "rg") or eq(key, "k")) {
            s.fill = try color(args);
            return;
        }
        if (eq(key, "G") or eq(key, "RG") or eq(key, "K")) {
            s.stroke = try color(args);
            return;
        }
        if (eq(key, "n")) {
            path.pts.clearRetainingCapacity();
            path.ends.clearRetainingCapacity();
            return;
        }
        if (eq(key, "h")) return path.close(a);
        if (eq(key, "m") or eq(key, "l") or eq(key, "re") or eq(key, "c") or eq(key, "v") or eq(key, "y")) {
            if (args.len < 2) return error.MissingPosition;
            const x = try num(args[0]);
            const y = try num(args[1]);
            const start = m.point(x, y);
            if (eq(key, "m") or eq(key, "re")) try path.end(a);
            if (eq(key, "m") or eq(key, "l")) return path.pts.append(a, start);
            if (args.len < 4) return error.MissingPosition;
            const w = try num(args[2]);
            const h = try num(args[3]);
            if (eq(key, "re")) {
                try path.pts.appendSlice(a, &.{ start, m.point(x + w, y), m.point(x + w, y + h), m.point(x, y + h), start });
                return;
            }
            const second = m.point(w, h);
            if (eq(key, "v")) return path.cubic(a, path.pts.getLastOrNull() orelse return error.MissingPath, start, second);
            if (eq(key, "y")) return path.cubic(a, start, second, second);
            if (args.len < 6) return error.MissingPosition;
            return path.cubic(a, start, second, m.point(try num(args[4]), try num(args[5])));
        }
        const stroke = eq(key, "S") or eq(key, "s") or eq(key, "B") or eq(key, "B*") or eq(key, "b") or eq(key, "b*");
        const fill = eq(key, "f") or eq(key, "f*") or eq(key, "F") or eq(key, "B") or eq(key, "b") or eq(key, "B*") or eq(key, "b*");
        if (!stroke and !fill) return;
        if (key[0] == 's' or key[0] == 'b') try path.close(a);
        try path.end(a);
        var canvas = plot.Canvas.paths(p.raster.image, .{}, @as(f64, @floatFromInt(p.raster.dpi)) / 72);
        if (fill and path.pts.items.len > 0) {
            canvas.state.fg = s.fill;
            try canvas.fill(path.pts.items, path.ends.items);
        }
        if (stroke) {
            canvas.state.fg = s.stroke;
            var offset: usize = 0;
            for (path.ends.items) |limit| {
                canvas.state.pos = path.pts.items[offset];
                for (path.pts.items[offset + 1 .. limit]) |pt| canvas.vec(pt);
                offset = limit;
            }
        }
        path.pts.clearRetainingCapacity();
        path.ends.clearRetainingCapacity();
    }
};
