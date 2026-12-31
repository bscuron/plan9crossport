// Preview the numeric picture placement emitted by picture.zig. The embedded
// bytes are only passed through the same restricted page decoder as the host.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const mem = @import("../memdraw.zig");
const proof = @import("../proof.zig");
const word = @import("../ditroff.zig").word;

fn real(value: anytype) f64 {
    return @floatFromInt(value);
}

const Placement = struct {
    llx: f64,
    lly: f64,
    urx: f64,
    ury: f64,
    w: f64,
    o: f64,
    s: f64,
    cx: f64,
    cy: f64,
    sx: f64,
    sy: f64,
    ax: f64,
    ay: f64,
    rot: f64,

    fn parse(bytes: Str) ?Placement {
        const marker = "%ps_include: variables begin";
        const start = std.mem.find(u8, bytes, marker) orelse return null;
        var lines = std.mem.tokenizeAny(u8, bytes[start + marker.len ..], "\r\n");
        var p: Placement = undefined;
        inline for (comptime std.meta.fieldNames(Placement)) |key| {
            var s = lines.next() orelse return null;
            if (!std.mem.eql(u8, word(&s), "/" ++ key)) return null;
            const number = std.fmt.parseFloat(f64, word(&s)) catch return null;
            if (!std.math.isFinite(number) or @abs(number) > 1e8 or !std.mem.eql(u8, word(&s), "def")) return null;
            @field(p, key) = number;
        }
        if (p.urx - p.llx < 1e-6 or p.ury - p.lly < 1e-6 or p.sx < 1e-6 or p.sy < 1e-6) return null;
        return p;
    }
};

pub fn composite(d: *proof.Preview, bytes: Str, depth: u8, render: anytype) !void {
    const p = Placement.parse(bytes) orelse return;
    const marker = "%ps_include: inclusion begin";
    const start = std.mem.find(u8, bytes, marker) orelse return;
    const end = std.mem.findLast(u8, bytes, "%ps_include: inclusion end") orelse return;
    if (start + marker.len >= end) return;
    const picture = bytes[start + marker.len .. end];
    const target = d.raster orelse return;
    const factor = real(target.dpi) / 720;
    const angle = p.rot * std.math.pi / 180;
    const c = @cos(angle);
    const s = @sin(angle);
    const w = p.urx - p.llx;
    const h = p.ury - p.lly;
    const rotated_w = w * @abs(c) + h * @abs(s);
    const rotated_h = h * @abs(c) + w * @abs(s);
    var sx = factor * p.sx / rotated_w;
    var sy = factor * p.sy / rotated_h;
    if (p.s == 0) {
        sx = @min(sx, sy);
        sy = sx;
    }
    const width = sx * rotated_w;
    const height = sy * rotated_h;
    const cx = d.options.offset.x + factor * p.cx + (p.ax - 0.5) * (factor * p.sx - width);
    const cy = d.options.offset.y - factor * p.cy - (p.ay - 0.5) * (factor * p.sy - height);
    const image = target.image;
    const x0 = @max(0, @floor(cx - width / 2));
    const x1 = @min(real(image.r.max.x), @ceil(cx + width / 2));
    const y0 = @max(0, @floor(cy - height / 2));
    const y1 = @min(real(image.r.max.y), @ceil(cy + height / 2));
    if (x0 >= x1 or y0 >= y1) return;

    // The selected page is embedded without its %%Page header. Keep nested
    // previews bounded regardless of the resolution requested by the host.
    const dpi: i32 = @intFromFloat(std.math.clamp(@floor(72 * @min(sx, sy)), 1, 300));
    var result = Io.Writer.Allocating.init(d.a);
    defer result.deinit();
    render(d.a, picture, dpi, &result.writer, depth + 1) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    var reader = Io.Reader.fixed(result.written());
    var src = try mem.readmemimage(d.a, &reader);
    defer src.deinit();
    const src_scale = real(dpi) / 72;
    const border = 0.5 / @min(sx, sy);
    for (@as(usize, @intFromFloat(y0))..@as(usize, @intFromFloat(y1))) |y| {
        for (@as(usize, @intFromFloat(x0))..@as(usize, @intFromFloat(x1))) |x| {
            const dx = (real(x) + 0.5 - cx) / sx;
            const dy = (cy - real(y) - 0.5) / sy;
            const u = dx * c + dy * s;
            const v = dy * c - dx * s;
            const edge = @min(w / 2 - @abs(u), h / 2 - @abs(v));
            if (edge < 0) continue;
            const source_x = (u + (p.llx + p.urx) / 2) * src_scale;
            const source_y = (792 - (v + (p.lly + p.ury) / 2)) * src_scale;
            const pixel = &image.data[y * image.stride + x];
            if (p.w != 0) pixel.* = 255;
            if (p.o != 0 and edge <= border) {
                pixel.* = 0;
            } else if (source_x >= 0 and source_x < real(src.r.max.x) and source_y >= 0 and source_y < real(src.r.max.y)) {
                const at = @as(usize, @intFromFloat(source_y)) * src.stride + @as(usize, @intFromFloat(source_x));
                pixel.* = @min(pixel.*, src.data[at]);
            }
        }
    }
}
