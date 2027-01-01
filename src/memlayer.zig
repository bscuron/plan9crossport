// Memory-backed windows, ordered from rear to front.
const std = @import("std");
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const R = draw.Rectangle;
const P = draw.Point;
const Alloc = std.mem.Allocator;

/// Redraw only the supplied logical rectangle in layer.image. The screen
/// composites it after the call. The callback must not change the layer list.
pub const Refresh = struct {
    // A null callback leaves the existing screen pixels for the client to redraw.
    call: ?*const fn (*Layer, R, ?*anyopaque) void = null,
    context: ?*anyopaque = null,
};

pub const Layer = struct {
    image: Image,
    screenr: R,
    clear: bool = false,
    // The last saved pixels can differ from the current visible image.
    // Packed images must also retain their logical byte alignment.
    saved: ?Image = null,
    refresh: ?Refresh = null,
    pub fn byteAligned(l: *const Layer) bool {
        return l.delta().x & @as(i32, 7 / l.image.depth) == 0;
    }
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
            if (l.saved) |*saved| saved.deinit();
            l.image.deinit();
            s.a.destroy(l);
        }
        s.layers.deinit(s.a);
        s.background.deinit();
        s.* = undefined;
    }
    pub fn create(s: *Screen, r: R, color: u32) !*Layer {
        return s.createWithRefresh(r, color, null);
    }
    pub fn createWithRefresh(s: *Screen, r: R, color: u32, refresh: ?Refresh) !*Layer {
        const l = try s.a.create(Layer);
        errdefer s.a.destroy(l);
        l.* = .{ .image = try Image.init(s.a, r, s.image.chan), .screenr = r };
        errdefer l.image.deinit();
        if (color == 0xffffff00) { // DNofill
            var visible = r;
            if (draw.rectclip(&visible, s.image.r) and draw.rectclip(&visible, s.image.clipr)) {
                s.expose(visible);
                copy(l.image, visible, s.image, visible.min);
            }
        } else l.image.fill(color);
        l.refresh = refresh;
        try s.layers.ensureUnusedCapacity(s.a, 1);
        if (refresh == null) {
            const saved = try Image.init(s.a, r, s.image.chan);
            @memcpy(saved.data, l.image.data);
            l.saved = saved;
        }
        for (s.layers.items) |below| s.saveArea(below, r);
        s.layers.appendAssumeCapacity(l);
        s.updateClear();
        s.expose(r);
        return l;
    }
    // memlhide only copies pixels inside the screen clip. When a clear
    // window is moved after the clip shrinks, the rest still comes from
    // the previous save, not from the now inaccessible screen pixels.
    fn saveArea(s: *Screen, l: *Layer, area: R) void {
        var r = area;
        if (!draw.rectclip(&r, s.image.r) or !draw.rectclip(&r, s.image.clipr)) return;
        savePixels(l, r);
    }
    fn savePixels(l: *Layer, area: R) void {
        const saved = l.saved orelse return;
        var r = area;
        if (!draw.rectclip(&r, l.screenr)) return;
        const dest = draw.rectaddpt(r, draw.subpt(saved.r.min, l.screenr.min));
        copy(saved, dest, l.image, draw.subpt(r.min, l.delta()));
    }
    // Before capture under a different screen clip, preserve writes in
    // the old hidden areas. Capture will replace only newly visible pixels.
    pub fn beforeClipChange(s: *Screen, clip: R) void {
        if (draw.eqrect(s.image.clipr, clip)) return;
        for (s.layers.items, 0..) |l, i| {
            if (l.clear or l.refresh != null) continue;
            const saved = l.saved orelse continue;
            const r = l.screenr;
            var visible = r;
            if (draw.rectclip(&visible, s.image.r) and draw.rectclip(&visible, s.image.clipr)) {
                savePixels(l, draw.Rect(r.min.x, r.min.y, r.max.x, visible.min.y));
                savePixels(l, draw.Rect(r.min.x, visible.max.y, r.max.x, r.max.y));
                savePixels(l, draw.Rect(r.min.x, visible.min.y, visible.min.x, visible.max.y));
                savePixels(l, draw.Rect(visible.max.x, visible.min.y, r.max.x, visible.max.y));
                for (s.layers.items[i + 1 ..]) |above| savePixels(l, above.screenr);
            } else savePixels(l, r);
            copy(l.image, l.image.r, saved, saved.r.min);
        }
    }
    fn index(s: *const Screen, layer: *Layer) ?usize {
        return std.mem.indexOfScalar(*Layer, s.layers.items, layer);
    }
    /// Returning to saved contents first reconstructs even the hidden pixels.
    pub fn setRefresh(s: *Screen, l: *Layer, refresh: ?Refresh) void {
        if (s.index(l) == null) return;
        if (refresh == null) {
            if (l.refresh) |old| {
                if (old.call) |redraw| redraw(l, l.image.r, old.context);
                s.expose(l.screenr);
            }
        }
        l.refresh = refresh;
    }
    fn refreshVisible(s: *Screen, l: *Layer, area: R, above: []const *Layer) void {
        s.visitVisible(l, area, above, l.refresh orelse return);
    }
    /// Direct writes to the screen affect visible pixels, including the
    /// foreground windows, but never the saved portions hidden behind them.
    pub fn capture(s: *Screen) void {
        s.visitVisible(null, s.image.r, s.layers.items, .{});
        for (s.layers.items, 0..) |l, i| {
            if (l.clear and draw.rectinrect(l.screenr, s.image.r)) {
                copy(l.image, l.image.r, s.image, l.screenr.min);
            } else s.visitVisible(l, l.screenr, s.layers.items[i + 1 ..], .{});
        }
    }
    // Split into horizontal bands at obscuring edges. In each band, skip
    // covered runs and visit the remaining spans once, without allocation.
    fn visitVisible(s: *Screen, layer: ?*Layer, area: R, above: []const *Layer, refresh: Refresh) void {
        var r = area;
        if (layer) |l| {
            if (!draw.rectclip(&r, l.screenr)) return;
        }
        if (!draw.rectclip(&r, s.image.r) or !draw.rectclip(&r, s.image.clipr)) return;
        var y = r.min.y;
        while (y < r.max.y) {
            var bottom = r.max.y;
            for (above) |other| {
                const b = other.screenr;
                if (b.max.x <= r.min.x or b.min.x >= r.max.x or b.max.y <= y) continue;
                bottom = @min(bottom, if (b.min.y > y) b.min.y else b.max.y);
            }
            var x = r.min.x;
            while (x < r.max.x) {
                var right = r.max.x;
                var skip = x;
                for (above) |other| {
                    const b = other.screenr;
                    if (b.min.y > y or b.max.y <= y or b.max.x <= x) continue;
                    if (b.min.x <= x) skip = @max(skip, b.max.x) else right = @min(right, b.min.x);
                }
                if (skip > x) {
                    x = skip;
                    continue;
                }
                const run = draw.Rect(x, y, right, bottom);
                if (layer) |l| {
                    const logical = draw.rectsubpt(run, l.delta());
                    if (refresh.call) |redraw| {
                        redraw(l, logical, refresh.context);
                    } else {
                        copy(l.image, logical, s.image, run.min);
                    }
                } else {
                    copy(s.background, run, s.image, run.min);
                }
                x = right;
            }
            y = bottom;
        }
    }
    /// Explicitly repaint a layer in screen coordinates.
    pub fn exposeLayer(s: *Screen, l: *Layer, area: R) void {
        const i = s.index(l) orelse return;
        s.refreshVisible(l, area, s.layers.items[i + 1 ..]);
        s.expose(area);
    }
    // Writes under a covering window go to the backing store in libmemlayer.
    // Commit those pixels before visible drawing can overwrite them. The
    // screen clip may have changed since the hidden draw.
    fn uncoverLayer(s: *Screen, l: *Layer, area: R, above: []const *Layer) void {
        if (l.refresh == null) savePixels(l, area) else s.refreshVisible(l, area, above);
    }
    fn uncovered(s: *Screen, start: usize, end: usize, area: R) void {
        for (s.layers.items[start..end], start..) |layer, i| {
            s.uncoverLayer(layer, area, s.layers.items[i + 1 ..]);
        }
    }
    // Drawing to a layer can be batched until a flush. Make the current
    // visible pixels available before a no-backup layer is uncovered.
    fn beforeUncover(s: *Screen, area: R) void {
        for (s.layers.items) |l| {
            if (l.refresh != null and l.refresh.?.call == null and draw.rectXrect(l.screenr, area)) {
                s.expose(area);
                break;
            }
        }
    }
    pub fn delete(s: *Screen, layer: *Layer) void {
        const i = s.index(layer) orelse return;
        const r = layer.screenr;
        s.beforeUncover(r);
        _ = s.layers.orderedRemove(i);
        s.updateClear();
        if (layer.saved) |*saved| saved.deinit();
        layer.image.deinit();
        s.a.destroy(layer);
        s.uncovered(0, i, r);
        s.expose(r);
    }
    fn restack(s: *Screen, l: *Layer, front: bool, anchor: ?*Layer) void {
        const i = s.index(l) orelse return;
        var target: usize = if (front) s.layers.items.len - 1 else 0;
        if (anchor) |previous| {
            const j = s.index(previous) orelse return;
            if (front) {
                if (i >= j) return;
                target = j - 1;
            } else {
                if (i <= j) return;
                target = j + 1;
            }
        }
        if (i == target) return;
        s.beforeUncover(l.screenr);
        if (front) {
            for (s.layers.items[i + 1 .. target + 1]) |above| s.saveArea(above, l.screenr);
        } else {
            for (s.layers.items[target..i]) |below| s.saveArea(l, below.screenr);
        }
        if (front) {
            // Only the topmost previously obscuring layer contributes each pixel.
            for (s.layers.items[i + 1 .. target + 1], i + 1..) |other, j| {
                s.uncoverLayer(l, other.screenr, s.layers.items[j + 1 ..]);
            }
        }
        _ = s.layers.orderedRemove(i);
        s.layers.insertAssumeCapacity(target, l);
        if (!front) s.uncovered(target + 1, i + 1, l.screenr);
    }
    // memltofrontn and memltorearn stop at the preceding group member.
    // Moving each layer to the extreme can spuriously uncover refresh windows.
    pub fn stackNext(s: *Screen, l: *Layer, front: bool, anchor: ?*Layer) void {
        s.restack(l, front, anchor);
        s.updateClear();
        s.expose(l.screenr);
    }
    pub fn toFront(s: *Screen, l: *Layer) void {
        s.stackNext(l, true, null);
    }
    pub fn toRear(s: *Screen, l: *Layer) void {
        s.stackNext(l, false, null);
    }
    pub fn origin(s: *Screen, l: *Layer, logical: P, physical: P) !bool {
        if (s.index(l) == null) return error.UnknownLayer;
        const old = l.screenr;
        if (draw.eqpt(old.min, physical) and draw.eqpt(l.image.r.min, logical)) return false;
        const size = draw.subpt(old.max, old.min);
        var replacement: ?Image = if (!draw.eqpt(l.image.r.min, logical))
            try Image.init(s.a, draw.Rpt(logical, draw.addpt(logical, size)), l.image.chan)
        else
            null;
        errdefer if (replacement) |*moved| moved.deinit();
        const saved_replacement = if (replacement != null and l.image.depth < 8 and l.saved != null)
            try Image.init(s.a, replacement.?.r, l.image.chan)
        else
            null;
        s.restack(l, true, null);
        s.updateClear();
        s.beforeUncover(old);
        if (!draw.eqpt(old.min, physical)) {
            s.saveArea(l, old);
            const new = draw.Rpt(physical, draw.addpt(physical, size));
            for (s.layers.items[0 .. s.layers.items.len - 1]) |below| s.saveArea(below, new);
        }
        if (replacement) |*moved| {
            moved.clipr = draw.rectaddpt(l.image.clipr, draw.subpt(logical, l.image.r.min));
            // Changing the logical origin can change sub-byte row alignment.
            copy(moved.*, moved.r, l.image, l.image.r.min);
            l.image.deinit();
            l.image = moved.*;
            if (saved_replacement) |saved| {
                copy(saved, saved.r, l.saved.?, l.saved.?.r.min);
                l.saved.?.deinit();
                l.saved = saved;
            }
        }
        l.screenr = draw.Rpt(physical, draw.addpt(physical, size));
        if (!draw.eqpt(old.min, physical)) {
            if (!draw.rectinrect(old, s.image.clipr) or !draw.rectinrect(old, s.image.r))
                s.refreshVisible(l, l.screenr, &.{});
            s.uncovered(0, s.layers.items.len - 1, old);
        }
        s.updateClear();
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
    // _memlsetclear runs on changes to stacking or geometry. Changing
    // the base clip alone keeps a clear window mapped to the screen.
    pub fn updateClear(s: *Screen) void {
        for (s.layers.items, 0..) |l, i| {
            const inside = draw.rectinrect(l.screenr, s.image.r) and draw.rectinrect(l.screenr, s.image.clipr);
            if (l.clear and !inside and l.refresh == null) {
                if (l.saved) |saved| {
                    s.saveArea(l, l.screenr);
                    copy(l.image, l.image.r, saved, saved.r.min);
                }
            }
            l.clear = inside;
            for (s.layers.items[i + 1 ..]) |above| {
                if (draw.rectXrect(l.screenr, above.screenr)) {
                    l.clear = false;
                    break;
                }
            }
        }
    }
    // Bits sharing the first and last transferred bytes can belong to
    // hidden pixels, where the backing store is authoritative. Keep those
    // bits synchronized without exposing them through a covering window.
    pub fn packedEdges(s: *Screen, l: *Layer, area: R, restore: bool) void {
        const saved = l.saved orelse return;
        const mask: i32 = 7 / l.image.depth;
        const left = @max(l.image.r.min.x, area.min.x & ~mask);
        const right = @min(l.image.r.max.x, (area.max.x +| mask) & ~mask);
        for ([_]R{
            draw.Rect(left, area.min.y, area.min.x, area.max.y),
            draw.Rect(area.max.x, area.min.y, right, area.max.y),
        }) |edge| {
            var x = edge.min.x;
            while (x < edge.max.x) : (x += 1) {
                var y = edge.min.y;
                while (y < edge.max.y) : (y += 1) {
                    const p = draw.Pt(x, y);
                    if (s.at(draw.addpt(p, l.delta())) == l) continue;
                    if (restore) l.image.put(p, saved.pixel(p)) else saved.put(p, l.image.pixel(p));
                }
            }
        }
    }
    // Both memdraw and memunload walk clear layers before memlhide.
    // Only raw pixel transfers require byte alignment.
    pub fn readArea(s: *Screen, l: *Layer, area: R, raw: bool) ?R {
        const physical = draw.rectaddpt(area, l.delta());
        if (l.clear and (!raw or l.byteAligned())) return physical;
        if (!l.clear and l.refresh == null) s.saveArea(l, physical);
        return null;
    }
    // memload on an aligned clear window bypasses drawing clips.
    pub fn loaded(s: *Screen, l: *Layer, area: R) ?R {
        if (!l.byteAligned()) return null;
        if (!l.clear) {
            // Aligned raw and compressed loads write directly to the
            // saved image, even beyond the current screen clip.
            if (l.refresh == null) {
                if (l.saved) |saved| {
                    const dest = draw.rectaddpt(area, draw.subpt(saved.r.min, l.image.r.min));
                    copy(saved, dest, l.image, area.min);
                }
            }
            return null;
        }
        if (!draw.rectinrect(l.screenr, s.image.r)) return null;
        const physical = draw.rectaddpt(area, l.delta());
        copy(s.image, physical, l.image, area.min);
        return physical;
    }
    pub fn expose(s: *Screen, area: R) void {
        var dirty = area;
        const visible = draw.rectclip(&dirty, s.image.r) and draw.rectclip(&dirty, s.image.clipr);
        if (visible) copy(s.image, dirty, s.background, dirty.min);
        for (s.layers.items) |l| {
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

test "refresh callbacks receive disjoint exposed regions in logical coordinates" {
    const Paint = struct {
        pixels: usize = 0,
        fn redraw(layer: *Layer, r: R, context: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            std.debug.assert(draw.rectinrect(r, layer.image.r));
            self.pixels += @intCast(draw.Dx(r) * draw.Dy(r));
            var y = r.min.y;
            while (y < r.max.y) : (y += 1) {
                var x = r.min.x;
                while (x < r.max.x) : (x += 1) layer.image.put(draw.Pt(x, y), 73);
            }
        }
    };
    const a = std.testing.allocator;
    var image = try Image.init(a, draw.Rect(0, 0, 8, 8), draw.GREY8);
    defer image.deinit();
    var screen = try Screen.init(a, image);
    defer screen.deinit();
    const lower = try screen.create(image.r, 0x000000ff);
    _ = try screen.origin(lower, draw.Pt(-10, -20), draw.ZP);
    var paint = Paint{};
    screen.setRefresh(lower, .{ .call = Paint.redraw, .context = &paint });
    const middle = try screen.create(draw.Rect(1, 1, 7, 7), 0xffffffff);
    const upper = try screen.create(draw.Rect(3, 2, 5, 6), 0xffffffff);
    screen.update(lower, lower.image.r);
    try std.testing.expectEqual(0, paint.pixels);
    screen.delete(middle);
    try std.testing.expectEqual(36 - 8, paint.pixels);
    try std.testing.expectEqual(73, image.pixel(draw.Pt(2, 3)));
    try std.testing.expectEqual(255, image.pixel(draw.Pt(4, 3)));
    try std.testing.expectEqual(0, image.pixel(draw.ZP));
    paint.pixels = 0;
    _ = try screen.origin(upper, draw.ZP, draw.Pt(4, 2));
    try std.testing.expectEqual(4, paint.pixels);
    screen.toRear(upper);
    try std.testing.expectEqual(12, paint.pixels);
    screen.toFront(upper);
    _ = try screen.create(draw.Rect(5, 3, 7, 5), 0xffffffff);
    paint.pixels = 0;
    screen.toFront(lower);
    try std.testing.expectEqual(8 + 4 - 2, paint.pixels);
    screen.setRefresh(lower, null);
    try std.testing.expectEqual(74, paint.pixels);
    try std.testing.expectEqual(73, image.pixel(draw.ZP));
    screen.exposeLayer(lower, image.r);
    try std.testing.expectEqual(74, paint.pixels);
}

test "unbacked windows keep exposed pixels until redrawn at their logical origin" {
    const a = std.testing.allocator;
    var image = try Image.init(a, draw.Rect(0, 0, 8, 8), draw.GREY8);
    defer image.deinit();
    var screen = try Screen.init(a, image);
    defer screen.deinit();
    const lower = try screen.create(image.r, 0xffffffff);
    screen.setRefresh(lower, .{});
    _ = try screen.origin(lower, draw.Pt(-3, -4), draw.ZP);
    const upper = try screen.create(draw.Rect(1, 1, 5, 5), 0x000000ff);
    const p = draw.Pt(2, 3);
    upper.image.put(p, 51);
    lower.image.put(draw.Pt(-1, -1), 17);
    screen.delete(upper);
    try std.testing.expectEqual(51, image.pixel(p));
    try std.testing.expectEqual(255, image.pixel(draw.ZP));
    const patch = try screen.create(draw.Rect(-2, 1, 4, 8), 0xffffff00);
    try std.testing.expectEqual(51, patch.image.pixel(p));
    screen.delete(patch);
    lower.image.put(draw.Pt(-1, -1), 73);
    screen.update(lower, lower.image.r);
    try std.testing.expectEqual(73, image.pixel(p));
}

test "capture routes screen writes to visible layers without modifying obscured pixels" {
    const a = std.testing.allocator;
    var im = try Image.init(a, draw.Rect(0, 0, 8, 8), draw.GREY8);
    defer im.deinit();
    var s = try Screen.init(a, im);
    defer s.deinit();
    const rear = try s.create(draw.Rect(1, 1, 7, 7), 0x111111ff);
    const front = try s.create(draw.Rect(3, 3, 8, 8), 0x222222ff);
    _ = try s.origin(front, draw.Pt(-4, -2), draw.Pt(3, 3));
    im.fill(0x666666ff);
    s.capture();
    try std.testing.expectEqual(0x66, front.image.pixel(draw.Pt(-3, -1)));
    try std.testing.expectEqual(0x11, rear.image.pixel(draw.Pt(4, 4)));
    try std.testing.expectEqual(0x66, rear.image.pixel(draw.Pt(2, 4)));
    try std.testing.expectEqual(0, s.background.pixel(draw.Pt(2, 4)));
    try std.testing.expectEqual(0x66, s.background.pixel(draw.Pt(0, 4)));
    s.toRear(front);
    try std.testing.expectEqual(0x11, im.pixel(draw.Pt(4, 4)));
}
