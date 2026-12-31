// Memory-backed windows, ordered from rear to front.
const std = @import("std");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const R = draw.Rectangle;
const P = draw.Point;
const Alloc = std.mem.Allocator;

pub const Layer = struct {
    image: Image,
    screenr: R,
    clear: bool = false,
    pub fn delta(l: *const Layer) P {
        return draw.subpt(l.screenr.min, l.image.r.min);
    }
};
pub const Screen = struct {
    a: Alloc,
    image: Image,
    background: Image,
    layers: std.ArrayList(*Layer) = .empty,
    /// The screen borrows its output image and saves its initial contents.
    pub fn init(a: Alloc, image: Image) !Screen {
        const background = try Image.init(a, image.r, image.chan);
        @memcpy(background.data, image.data);
        return .{ .a = a, .image = image, .background = background };
    }
    pub fn deinit(s: *Screen) void {
        for (s.layers.items) |l| {
            l.image.deinit();
            s.a.destroy(l);
        }
        s.layers.deinit(s.a);
        s.background.deinit();
        s.* = undefined;
    }
    pub fn create(s: *Screen, r: R, color: u32) !*Layer {
        const l = try s.a.create(Layer);
        errdefer s.a.destroy(l);
        l.* = .{ .image = try Image.init(s.a, r, s.image.chan), .screenr = r };
        errdefer l.image.deinit();
        l.image.fill(color);
        try s.layers.append(s.a, l);
        s.expose(r);
        return l;
    }
    fn index(s: *const Screen, layer: *Layer) ?usize {
        return std.mem.indexOfScalar(*Layer, s.layers.items, layer);
    }
    pub fn delete(s: *Screen, layer: *Layer) void {
        const i = s.index(layer) orelse return;
        const r = layer.screenr;
        _ = s.layers.orderedRemove(i);
        layer.image.deinit();
        s.a.destroy(layer);
        s.expose(r);
    }
    fn restack(s: *Screen, l: *Layer, front: bool) void {
        const i = s.index(l) orelse return;
        _ = s.layers.orderedRemove(i);
        if (front) s.layers.appendAssumeCapacity(l) else s.layers.insertAssumeCapacity(0, l);
    }
    pub fn toFront(s: *Screen, l: *Layer) void {
        s.restack(l, true);
        s.expose(l.screenr);
    }
    pub fn toRear(s: *Screen, l: *Layer) void {
        s.restack(l, false);
        s.expose(l.screenr);
    }
    pub fn origin(s: *Screen, l: *Layer, logical: P, physical: P) !bool {
        if (s.index(l) == null) return error.UnknownLayer;
        const old = l.screenr;
        if (draw.eqpt(old.min, physical) and draw.eqpt(l.image.r.min, logical)) return false;
        const size = draw.subpt(old.max, old.min);
        if (!draw.eqpt(l.image.r.min, logical)) {
            const moved = try Image.init(s.a, draw.Rpt(logical, draw.addpt(logical, size)), l.image.chan);
            // Changing the logical origin can change sub-byte row alignment.
            copy(moved, moved.r, l.image, l.image.r.min);
            l.image.deinit();
            l.image = moved;
        }
        s.restack(l, true);
        l.screenr = draw.Rpt(physical, draw.addpt(physical, size));
        s.expose(old);
        s.expose(l.screenr);
        return true;
    }
    pub fn at(s: *const Screen, p: P) ?*Layer {
        if (!draw.ptinrect(p, s.image.clipr) or !draw.ptinrect(p, s.image.r)) return null;
        var i = s.layers.items.len;
        while (i != 0) {
            i -= 1;
            const layer = s.layers.items[i];
            if (draw.ptinrect(p, layer.screenr)) return layer;
        }
        return null;
    }
    pub fn expose(s: *Screen, area: R) void {
        var dirty = area;
        const visible = draw.rectclip(&dirty, s.image.r) and draw.rectclip(&dirty, s.image.clipr);
        if (visible) copy(s.image, dirty, s.background, dirty.min);
        for (s.layers.items, 0..) |l, i| {
            l.clear = draw.rectinrect(l.screenr, s.image.r) and draw.rectinrect(l.screenr, s.image.clipr);
            for (s.layers.items[i + 1 ..]) |above| {
                if (draw.rectXrect(l.screenr, above.screenr)) {
                    l.clear = false;
                    break;
                }
            }
            var r = dirty;
            if (visible and draw.rectclip(&r, l.screenr)) copy(s.image, r, l.image, draw.subpt(r.min, l.delta()));
        }
    }
    pub fn update(s: *Screen, l: *Layer, area: R) void {
        var r = area;
        if (draw.rectclip(&r, l.image.r)) s.expose(draw.rectaddpt(r, l.delta()));
    }
};
fn copy(dst: Image, r: R, src: Image, origin: P) void {
    // Full client windows are normally XRGB32. Copy whole scanlines
    // without unpacking the same four channels at each exposure.
    if (dst.depth >= 8 and dst.chan == src.chan) {
        const pixel: usize = dst.depth / 8;
        const width: usize = @as(usize, @intCast(draw.Dx(r))) * pixel;
        var dest = @as(usize, @intCast(r.min.y - dst.r.min.y)) * dst.stride + @as(usize, @intCast(r.min.x - dst.r.min.x)) * pixel;
        var from = @as(usize, @intCast(origin.y - src.r.min.y)) * src.stride + @as(usize, @intCast(origin.x - src.r.min.x)) * pixel;
        for (0..@intCast(draw.Dy(r))) |_| {
            @memcpy(dst.data[dest..][0..width], src.data[from..][0..width]);
            dest += dst.stride;
            from += src.stride;
        }
        return;
    }
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) {
            const p = draw.Pt(x, y);
            dst.put(p, src.pixel(draw.addpt(origin, draw.subpt(p, r.min))));
        }
    }
}
test "covered updates survive stacking, moving and deletion" {
    const a = std.testing.allocator;
    var image = try Image.init(a, draw.Rect(0, 0, 8, 8), draw.GREY8);
    defer image.deinit();
    var screen = try Screen.init(a, image);
    defer screen.deinit();
    const lower = try screen.create(draw.Rect(1, 1, 6, 6), 0x888888ff);
    const upper = try screen.create(draw.Rect(2, 2, 7, 7), 0xffffffff);
    const p = draw.Pt(3, 3);
    try std.testing.expect(!lower.clear and upper.clear);
    lower.image.put(p, 73);
    screen.update(lower, lower.image.r);
    try std.testing.expectEqual(255, image.pixel(p));
    screen.toRear(upper);
    try std.testing.expectEqual(73, image.pixel(p));
    try std.testing.expectEqual(lower, screen.at(p).?);
    screen.toFront(upper);
    try std.testing.expect(try screen.origin(upper, draw.Pt(-2, 0), draw.Pt(5, 4)));
    try std.testing.expectEqual(73, image.pixel(p));
    try std.testing.expect(!upper.clear);
    screen.delete(lower);
    try std.testing.expectEqual(0, image.pixel(p));
    try std.testing.expectEqual(255, image.pixel(draw.Pt(7, 7)));
}
