// Window system requests are big endian. Their embedded draw commands use
// the little-endian Plan 9 draw device format.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const Image = mem.Image;
const layer = @import("memlayer.zig");
// Client image IDs are 32 bits. An image can outlive its client ID
// through screen or alias references, so park it above the wire ID range.
const StorageId = u64;
const detached_start: StorageId = 1 << 32;

const Stack = struct {
    base: StorageId,
    parent: ?View = null,
    state: layer.Screen,
    fill: StorageId,
    // Screens retain the exact attachments used by A, even when their
    // client IDs are freed and reused before a name is removed.
    base_name: ?Str = null,
    fill_name: ?Str = null,
    stale: bool = false,
    // A and S each add a client attachment. Live windows independently
    // keep the screen available for reattachment after the last F.
    attachments: usize = 1,
    fn deinit(s: *Stack) void {
        s.state.deinit();
    }
};
const View = struct { screen: u32, window: *layer.Layer };
const Rect = draw.Rectangle;
const Point = draw.Point;

fn number(r: *Io.Reader) !u32 {
    return r.takeInt(u32, .little);
}
fn point(r: *Io.Reader) !Point {
    const x = try r.takeInt(i32, .little);
    const y = try r.takeInt(i32, .little);
    if (x < -0x10000000 or x > 0x10000000 or y < -0x10000000 or y > 0x10000000) return error.InvalidPoint;
    return draw.Pt(x, y);
}
fn rectangle(r: *Io.Reader) !Rect {
    const min = try point(r);
    return draw.Rpt(min, try point(r));
}
fn clipRect(r: *Io.Reader) !Rect {
    const a = try r.takeInt(i32, .little);
    const b = try r.takeInt(i32, .little);
    const c = try r.takeInt(i32, .little);
    const d = try r.takeInt(i32, .little);
    return draw.Rect(a, b, c, d);
}
fn imageRect(r: Rect) !void {
    if (draw.Dx(r) <= 0 or draw.Dy(r) <= 0 or @as(i64, draw.Dx(r)) * draw.Dy(r) > 64 * 1024 * 1024) return error.InvalidRectangle;
}
// drawfcall GETSTRING consumes the entire field. Its C string users
// only see the prefix before the first NUL.
fn windowString(r: *Io.Reader) !Str {
    const n = try r.takeInt(u32, .big);
    return std.mem.sliceTo(try r.take(n), 0);
}
fn putString(out: *Io.Writer, s: Str) !void {
    try out.writeInt(u32, @intCast(s.len), .big);
    try out.writeAll(s);
}
fn copyPixels(dst: Image, src: Image, r: Rect) void {
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) {
            const p = draw.Pt(x, y);
            dst.put(p, src.pixel(p));
        }
    }
}
fn coord(r: *Io.Reader, previous: i32) !i32 {
    const low = try r.takeByte();
    if (low & 128 == 0) return previous + @as(i32, @as(i7, @bitCast(@as(u7, @truncate(low)))));
    const high = try r.takeInt(u16, .little);
    return @as(i23, @bitCast((@as(u23, high) << 7) | (low & 127)));
}

// devdraw.c checks each fixed header before resolving IDs. A truncated
// command must not report an unknown image or modify the draw state.
fn drawHeader(cmd: u8) usize {
    return switch (cmd) {
        'b' => 51,
        'A' => 14,
        'c' => 22,
        'd', 'e', 'E', 'L' => 45,
        'i' => 10,
        'l' => 37,
        'o', 'r', 'y', 'Y' => 21,
        'p', 'P' => 31,
        's' => 47,
        'x' => 59,
        else => 1,
    };
}

fn drawError(err: anyerror) Str {
    return switch (err) {
        error.EndOfStream, error.EmptyName => "short draw message",
        error.BadDrawCommand => "bad draw command",
        error.BadArgument => "bad argument in draw message",
        error.BadQuery => "unknown query",
        error.UnknownImage => "unknown id for draw image",
        error.UnknownScreen => "unknown id for draw screen",
        error.ImageExists => "image id in use",
        error.ScreenExists => "screen id in use",
        error.BadChannel => "inconsistent chan",
        error.BadWindow => "image parameters incompatibile with screen",
        error.UnknownRefreshMethod => "unknown refresh method",
        error.UnknownWindow => "images are not windows",
        error.MixedScreens => "images not on same screen",
        error.SharedImage => "can't change repl/clipr of shared image",
        error.NamedImage => "image already has name",
        error.NameInUse => "image name in use",
        error.UnknownName => "no image with that name",
        error.WrongImage => "wrong name for image",
        error.ReadOutside => "readimage outside image",
        error.WriteOutside => "writeimage outside image",
        error.BadWriteImage => "bad writeimage call",
        error.BadReadImage => "bad readimage call",
        error.DisplayFont => "can't use display as font",
        error.WindowFont => "can't use window as font",
        error.BadFontSize => "bad font size (4096 chars max)",
        error.BadFont => "image not a font",
        error.BadCharacter => "character index out of range",
        error.NegativeLineWidth => "negative line width",
        error.NegativePolygonWidth => "negative polygon line width",
        error.NegativeAxis => "invalid ellipse semidiameter",
        error.NegativeThickness => "negative ellipse thickness",
        else => @errorName(err),
    };
}

pub const Device = struct {
    a: Alloc,
    images: std.AutoHashMapUnmanaged(StorageId, Image) = .empty,
    views: std.AutoHashMapUnmanaged(StorageId, View) = .empty,
    next_detached: StorageId = detached_start,
    names: std.StringHashMapUnmanaged(StorageId) = .empty,
    aliases: std.AutoHashMapUnmanaged(u32, Alias) = .empty,
    info_id: ?u32 = 0,
    display: ?Display = null,
    dpi: i32 = 100,
    placement: @import("xwindow.zig").Placement = .{},

    // The host owns a display even when the client has no image zero.
    // J binds the current display to zero, and a resize can leave the
    // client referring to an older display until it sends f0 and J.
    display_id: ?StorageId = null,
    // X11 keeps screenpm across resizes until rpc_flush promotes the
    // new pixmap. Only the visible and latest frames need host references.
    x11: bool = false,
    retained_id: ?StorageId = null,
    display_dirty: bool = false,
    // Each J creates a separate named-image lifetime. An old screen
    // or alias can retain a freed binding to the same framebuffer.
    bindings: std.AutoHashMapUnmanaged(StorageId, StorageId) = .empty,
    flush: bool = false,
    screens: std.AutoHashMapUnmanaged(u32, Stack) = .empty,
    // I, q and r share one reply slot. An empty reply is distinct from
    // having no data available for a read.
    pending: ?[]u8 = null,
    snarf: @import("clipboard.zig") = .{ .devdraw = true },
    op: mem.Op = .SoverD,
    fonts: std.AutoHashMapUnmanaged(u32, Font) = .empty,
    // A null name marks an invalidated attachment. Its ID and reference
    // to the original remain reserved until the client frees it.
    const Alias = struct { owner: StorageId, name: ?Str };
    const Char = struct { rect: Rect = draw.ZR, left: i8 = 0, width: u8 = 0 };
    const Font = struct {
        ascent: u8,
        chars: []Char,
        fn get(f: Font, index: u16) !*Char {
            if (index >= f.chars.len) return error.BadCharacter;
            return &f.chars[index];
        }
    };
    fn removeFont(d: *Device, id: u32) void {
        if (d.fonts.fetchRemove(id)) |entry| d.a.free(entry.value.chars);
    }
    fn initFont(d: *Device, r: *Io.Reader) !void {
        const id = try number(r);
        _ = try d.image(id);
        const n = try number(r);
        if (id == 0) return error.DisplayFont;
        if (d.views.contains(try d.resolve(id))) return error.WindowFont;
        if (n == 0 or n > 4096) return error.BadFontSize;
        const ascent = try r.takeByte();
        const chars = try d.a.alloc(Char, n);
        errdefer d.a.free(chars);
        @memset(chars, .{});
        d.removeFont(id);
        try d.fonts.put(d.a, id, .{ .ascent = ascent, .chars = chars });
    }
    fn loadChar(d: *Device, r: *Io.Reader) !void {
        const id = try number(r);
        const dst = try d.drawable(id);
        defer d.syncScreen(id, .capture);
        const font = d.fonts.get(id) orelse return error.BadFont;
        const src = try d.drawImage(try number(r), .source);
        const ch = try font.get(try r.takeInt(u16, .little));
        const area = try rectangle(r);
        const sp = try point(r);
        const left = try r.takeInt(i8, .little);
        const width = try r.takeByte();
        // memdraw clips descenders outside the cache image. FChar
        // retains the requested metrics, with byte-sized vertical bounds.
        if (draw.Dx(area) < 0 or draw.Dy(area) < 0) return error.BadCharacter;
        try mem.memimagedraw(dst, area, src, sp, null, draw.ZP, .S);
        const metrics = draw.Rect(area.min.x, @mod(area.min.y, 256), area.max.x, @mod(area.max.y, 256));
        ch.* = .{ .rect = metrics, .left = left, .width = width };
    }
    fn text(d: *Device, r: *Io.Reader, background: bool) !void {
        const target = try number(r);
        var dst = try d.drawable(target);
        defer d.syncScreen(target, .capture);
        const source = try number(r);
        const src = try d.drawImage(source, .source);
        const id = try number(r);
        const stencil = try d.drawable(id);
        const font = d.fonts.get(id) orelse return error.BadFont;
        var p = try point(r);
        p.y -= font.ascent;
        // Text requests temporarily replace the logical clip. Each
        // layer's clipping pass must see this rectangle as well.
        const logical = try d.image(target);
        const old_clip = logical.clipr;
        logical.clipr = try clipRect(r);
        defer logical.clipr = old_clip;
        dst.clipr = logical.clipr;
        d.clipWindow(try d.resolve(target), &dst, .target);
        var sp = try point(r);
        const count = try r.takeInt(u16, .little);
        const extra: usize = if (background) 12 else 0;
        if (r.bufferedLen() < extra + 2 * @as(usize, count)) return error.EndOfStream;
        const op = d.op;
        d.op = .SoverD;
        if (background) {
            const background_id = try number(r);
            const bg = try d.drawImage(background_id, .source);
            const bp = try point(r);
            const indexes = try r.peek(@as(usize, count) * 2);
            var width: i32 = 0;
            for (0..count) |i| width += (try font.get(std.mem.readInt(u16, indexes[2 * i ..][0..2], .little))).width;
            const rect = draw.Rpt(p, draw.addpt(p, draw.Pt(width, draw.Dy(stencil.r))));
            var bg_dst = dst;
            var bg_spans: mem.LayerTarget = undefined;
            if (bg.repl) try d.prepareSpans(&bg_spans, &bg_dst, target, background_id);
            try mem.memimagedraw(bg_dst, rect, bg, bp, null, draw.ZP, op);
        }
        var spans: mem.LayerTarget = undefined;
        if (src.repl) try d.prepareSpans(&spans, &dst, target, source);
        for (0..count) |_| {
            const ch = try font.get(try r.takeInt(u16, .little));
            const offset = draw.Pt(ch.left, ch.rect.min.y);
            const start = draw.addpt(p, offset);
            const area = draw.Rpt(start, draw.addpt(start, draw.subpt(ch.rect.max, ch.rect.min)));
            try mem.memimagedraw(dst, area, src, draw.addpt(sp, offset), stencil, ch.rect.min, op);
            p.x += ch.width;
            sp.x += ch.width;
        }
    }
    pub fn deinit(d: *Device) void {
        var fonts = d.fonts.valueIterator();
        while (fonts.next()) |font| d.a.free(font.chars);
        d.fonts.deinit(d.a);
        var it = d.images.valueIterator();
        while (it.next()) |im| im.deinit();
        d.images.deinit(d.a);
        d.bindings.deinit(d.a);
        var stacks = d.screens.valueIterator();
        while (stacks.next()) |s| s.deinit();
        d.screens.deinit(d.a);
        d.views.deinit(d.a);
        d.aliases.deinit(d.a);
        var names = d.names.keyIterator();
        while (names.next()) |name| d.a.free(name.*);
        d.names.deinit(d.a);
        d.discardReply();
        d.snarf.deinit(d.a);
    }
    pub fn initScreen(d: *Device, size: Str) !void {
        return d.initLabeledScreen(size, "");
    }
    fn initLabeledScreen(d: *Device, size: Str, title: Str) !void {
        if (d.display_id != null) return error.AlreadyInitialized;
        if (d.display) |host| d.x11 = std.mem.eql(u8, host.env.get("PLAN9_DISPLAY") orelse "", "x11");
        var width: i32 = 800;
        var height: i32 = 600;
        // xattach skips X resources entirely when winsize is supplied.
        if (size.len != 0) {
            const target = @import("xshove.zig").windowSize(size) catch return error.BadWindowSize;
            if (target.width > 65535 or target.height > 65535) return error.InvalidRectangle;
            width = target.width;
            height = target.height;
            // Only the host window moves. Image zero retains its local origin.
            d.placement = .{ .mode = .explicit, .x = target.x, .y = target.y };
        } else if (@import("builtin").os.tag != .windows) {
            if (d.display) |host| {
                if (d.x11) {
                    const defaults = try @import("window.zig").xDefaults(host.io, d.a, host.env, title);
                    d.placement = defaults.placement;
                    width = defaults.size.w;
                    height = defaults.size.h;
                    d.dpi = defaults.dpi orelse 100;
                }
            }
        }
        try d.installDisplay(draw.Rect(0, 0, width, height));
    }
    fn installDisplay(d: *Device, rect: Rect) !void {
        try imageRect(rect);
        var im = try Image.init(d.a, rect, draw.XRGB32);
        errdefer im.deinit();
        im.fill(0xffffffff);
        try d.images.put(d.a, d.next_detached, im);
        d.display_id = d.next_detached;
        d.next_detached += 1;
    }
    fn displayImage(d: *Device) !Image {
        return (try d.storage(d.display_id orelse return error.UnknownImage)).*;
    }
    fn visibleImage(d: *Device) !Image {
        const id = d.retained_id orelse d.display_id orelse return error.UnknownImage;
        if (d.x11) d.composeDisplay(id);
        return (try d.storage(id)).*;
    }
    fn composeDisplay(d: *Device, id: StorageId) void {
        var stacks = d.screens.valueIterator();
        while (stacks.next()) |stack| {
            const frame = d.bindings.get(stack.base) orelse continue;
            if (frame == id) d.syncStack(stack, .expose);
        }
    }
    fn resize(d: *Device, width: u16, height: u16) !bool {
        const old = (try d.displayImage()).r;
        if (draw.Dx(old) == width and draw.Dy(old) == height) return false;
        const previous = d.display_id.?;
        try d.installDisplay(draw.Rect(0, 0, width, height));
        if (d.x11 and d.retained_id == null) d.retained_id = previous;
        try d.collectImage(previous);
        return true;
    }
    fn staleWindow(d: *Device, id: StorageId) bool {
        const view = d.views.get(id) orelse return false;
        return d.screens.getPtr(view.screen).?.stale;
    }
    fn resolve(d: *Device, id: u32) !StorageId {
        if (d.aliases.get(id)) |alias| {
            if (alias.name == null) return error.UnknownImage;
            return alias.owner;
        }
        if (d.staleWindow(id)) return error.UnknownImage;
        return id;
    }
    fn aliasName(d: *Device, id: u32) ?Str {
        return if (d.aliases.get(id)) |alias| alias.name else null;
    }
    fn staleInput(d: *Device, id: StorageId, name: ?Str, removed: Str) bool {
        return if (name) |key| key.ptr == removed.ptr else d.staleWindow(id);
    }
    fn invalidateName(d: *Device, key: Str) void {
        var aliases = d.aliases.valueIterator();
        while (aliases.next()) |alias| {
            if (alias.name != null and alias.name.?.ptr == key.ptr) alias.name = null;
        }
        // Propagate invalidation to nested screens once, at unname time.
        // A subsequent N with the same spelling cannot revive an old window.
        var changed = true;
        while (changed) {
            changed = false;
            var stacks = d.screens.valueIterator();
            while (stacks.next()) |s| {
                if (s.stale) continue;
                if (d.staleInput(s.base, s.base_name, key) or d.staleInput(s.fill, s.fill_name, key)) {
                    s.base_name = null;
                    s.fill_name = null;
                    s.stale = true;
                    changed = true;
                }
            }
        }
    }
    fn image(d: *Device, id: u32) !*Image {
        return d.storage(try d.resolve(id));
    }
    fn storage(d: *Device, id: StorageId) !*Image {
        if (d.views.get(id)) |v| return &v.window.image;
        return d.images.getPtr(d.bindings.get(id) orelse id) orelse error.UnknownImage;
    }
    fn drawable(d: *Device, id: u32) !Image {
        return d.drawImage(id, .target);
    }
    const ImageUse = enum { target, source, line_source };
    fn drawImage(d: *Device, id: u32, use: ImageUse) !Image {
        d.syncScreen(id, .expose);
        const resolved = try d.resolve(id);
        var im = (try d.storage(resolved)).*;
        d.clipWindow(resolved, &im, use);
        return im;
    }
    // Clear windows draw through the screen image. Translate each parent
    // clip into the window's logical coordinates without changing its own.
    fn clipWindow(d: *Device, id: StorageId, im: *Image, use: ImageUse) void {
        var view = d.views.get(id) orelse return;
        var offset = draw.ZP;
        // libmemlayer refuses layered line sources. Other draws may read
        // an obscured source only when it has a backing store.
        if (use == .line_source) {
            im.clipr = draw.ZR;
            return;
        }
        while (view.window.clear) {
            const stack = d.screens.getPtr(view.screen).?;
            offset = draw.addpt(offset, view.window.delta());
            var clip = view.window.screenr;
            if (!draw.rectclip(&clip, stack.state.image.clipr) or !draw.rectclip(&im.clipr, draw.rectsubpt(clip, offset))) {
                im.clipr = draw.ZR;
                return;
            }
            view = stack.parent orelse return;
        }
        if (use == .source) {
            if (view.window.refresh != null) {
                im.clipr = draw.ZR;
            } else {
                im.layer_source = .{ .context = d, .id = id, .save = saveLayerSource };
            }
        }
    }
    // libmemlayer clips at each layer, wrapping source and mask
    // origins between clips. Keep final coordinates local to the original
    // images since the port draws into their private pixel storage.
    fn clipLayerInputs(d: *Device, target: u32, source: u32, mask: ?Image, area: *Rect, sp: *Point, mp: *Point) !bool {
        var dv = d.views.get(try d.resolve(target));
        var sv = d.views.get(try d.resolve(source));
        var dst = (try d.image(target)).*;
        var src = (try d.image(source)).*;
        var delta = draw.ZP;
        var offset = draw.ZP;
        while (true) {
            const move_dst = dv != null and dv.?.window.clear;
            const move_src = sv != null and sv.?.window.clear and (!move_dst or dv.?.window == sv.?.window);
            // An obscured destination also clips before splitting the draw
            // into visible and saved regions. Backed sources have their
            // own clipping pass in memimagedraw.
            const split = dv != null and !move_dst and sv == null;
            if (!move_dst and !move_src and !split) return true;
            const r = draw.rectaddpt(area.*, delta);
            const clipped = mem.drawclip(dst, r, src, draw.addpt(sp.*, offset), mask, mp.*) orelse return false;
            if (mask) |m| mp.* = draw.drawrepl(m.r, draw.addpt(mp.*, draw.subpt(clipped.dst.min, r.min)));
            area.* = draw.rectsubpt(clipped.dst, delta);
            const origin = if (src.repl) draw.drawrepl(src.r, clipped.src.min) else clipped.src.min;
            sp.* = draw.subpt(origin, offset);
            if (split) return true;
            if (move_dst) {
                const stack = d.screens.getPtr(dv.?.screen).?;
                delta = draw.addpt(delta, dv.?.window.delta());
                dst = stack.state.image;
                dv = stack.parent;
            }
            if (move_src) {
                const stack = d.screens.getPtr(sv.?.screen).?;
                offset = draw.addpt(offset, sv.?.window.delta());
                src = stack.state.image;
                sv = stack.parent;
            }
        }
    }
    fn clipSpan(span: *const mem.LayerTarget, mask: ?Image, area: *Rect, sp: *Point, mp: *Point) !bool {
        const d: *Device = @ptrCast(@alignCast(span.context));
        return d.clipLayerInputs(span.target, span.source, mask, area, sp, mp);
    }
    fn prepareSpans(d: *Device, span: *mem.LayerTarget, dst: *Image, target: u32, source: u32) !void {
        if (!d.views.contains(try d.resolve(target))) return;
        span.* = .{ .context = d, .target = target, .source = source, .clipr = dst.clipr, .clip = clipSpan };
        dst.clipr = (try d.image(target)).clipr;
        dst.layer_target = span;
    }
    fn saveLayerSource(context: *anyopaque, id: StorageId, area: Rect) void {
        const d: *Device = @ptrCast(@alignCast(context));
        d.saveSource(d.views.get(id).?, area, false);
    }
    // Read a composed base from the innermost windows outward. After a
    // direct draw, propagate updated visible pixels in the reverse order.
    const Direction = enum { expose, capture };
    fn syncScreen(d: *Device, id: u32, comptime direction: Direction) void {
        const resolved = d.resolve(id) catch return;
        if (direction == .capture and d.x11) {
            if (id == 0) d.display_dirty = true else if (d.views.get(resolved)) |v| d.windowChanged(v.screen);
        }
        const base = d.bindings.get(resolved) orelse resolved;
        var it = d.screens.valueIterator();
        while (it.next()) |stack| {
            if ((d.bindings.get(stack.base) orelse stack.base) == base) d.syncStack(stack, direction);
        }
        if (direction == .capture) {
            if (d.views.get(resolved)) |v| d.syncPeers(d.screens.getPtr(v.screen).?);
        }
    }
    // Independent screens may use the same base. A change to one stack
    // writes through to the visible pixels of every other stack, leaving
    // their covered window contents alone. A parent can also share a base.
    fn syncPeers(d: *Device, changed: *Stack) void {
        if (d.screens.count() < 2) return;
        var stack = changed;
        while (true) {
            var composed = false;
            var it = d.screens.valueIterator();
            while (it.next()) |other| {
                if (other == stack or other.state.image.data.ptr != stack.state.image.data.ptr) continue;
                if (!composed) d.syncStack(stack, .expose);
                composed = true;
                d.syncStack(other, .capture);
            }
            const parent = stack.parent orelse break;
            stack = d.screens.getPtr(parent.screen).?;
        }
    }
    // devdraw.c calls addflush directly on window creation and movement,
    // even for a screen retaining an older image zero. Ordinary drawing
    // still uses dstflush, which checks the window's backing image.
    fn windowDamage(d: *Device, area: Rect) void {
        if (!d.x11 or d.display_dirty) return;
        const id = d.display_id orelse return;
        d.display_dirty = draw.rectXrect(area, d.images.getPtr(id).?.r);
    }
    fn windowChanged(d: *Device, screen: u32) void {
        if (!d.x11 or d.display_dirty) return;
        var stack = d.screens.getPtr(screen) orelse return;
        while (stack.parent) |parent| stack = d.screens.getPtr(parent.screen) orelse return;
        d.display_dirty = d.bindings.get(stack.base) == d.display_id;
    }
    fn syncStack(d: *Device, stack: *Stack, comptime direction: Direction) void {
        if (direction == .capture) stack.state.capture();
        var it = d.screens.valueIterator();
        while (it.next()) |child| {
            const parent = child.parent orelse continue;
            if (d.screens.getPtr(parent.screen) == stack) d.syncStack(child, direction);
        }
        if (direction == .expose) stack.state.expose(stack.state.image.r);
    }
    fn fillBackground(d: *Device, stack: *Stack, area: Rect, source: Point) !void {
        var tile = (try d.storage(stack.fill)).*;
        d.clipWindow(stack.fill, &tile, .source);
        // A clipped fill leaves the old visible pixels outside its coverage.
        const sample = draw.Rpt(source, draw.addpt(source, draw.subpt(area.max, area.min)));
        if (!draw.rectinrect(sample, tile.clipr) or (!tile.repl and !draw.rectinrect(sample, tile.r))) {
            var visible = area;
            if (draw.rectclip(&visible, stack.state.image.r) and draw.rectclip(&visible, stack.state.image.clipr)) {
                stack.state.expose(visible);
                copyPixels(stack.state.background, stack.state.image, visible);
            }
        }
        try mem.memimagedraw(stack.state.background, area, tile, source, null, draw.ZP, .S);
    }
    fn moveWindow(d: *Device, id: StorageId, v: View, logical: Point, physical: Point) !void {
        const old = v.window.screenr;
        const changed = !draw.eqpt(logical, v.window.image.r.min);
        if (!changed and draw.eqpt(old.min, physical)) return;

        // Reserve all child backgrounds before origin can free the shared
        // storage. An allocation failure must leave every screen usable.
        const Replacement = struct { stack: *Stack, image: Image };
        var replacements: std.ArrayList(Replacement) = .empty;
        defer replacements.deinit(d.a);
        errdefer for (replacements.items) |*item| item.image.deinit();
        var children = d.screens.valueIterator();
        while (children.next()) |s| {
            if (s.base != id) continue;
            d.syncStack(s, .expose);
            if (changed) {
                const size = draw.subpt(old.max, old.min);
                try replacements.ensureUnusedCapacity(d.a, 1);
                const im = try Image.init(d.a, draw.Rpt(logical, draw.addpt(logical, size)), v.window.image.chan);
                replacements.appendAssumeCapacity(.{ .stack = s, .image = im });
            }
        }

        const stack = d.screens.getPtr(v.screen).?;
        // memlorigin deletes a shadow at the old physical origin.
        if (!draw.eqpt(old.min, physical)) try d.fillBackground(stack, old, old.min);
        _ = try stack.state.origin(v.window, logical, physical);
        if (!draw.eqpt(old.min, physical)) {
            d.windowDamage(old);
            d.windowDamage(v.window.screenr);
        }

        for (replacements.items) |item| {
            const s = item.stack;
            s.state.image = v.window.image;
            s.state.background.deinit();
            s.state.background = item.image;
            s.state.updateClear();
            // Child windows retain their own logical coordinates.
            d.syncStack(s, .capture);
        }
        d.syncPeers(stack);
    }
    fn deleteWindow(d: *Device, v: View) !void {
        const stack = d.screens.getPtr(v.screen).?;
        try d.fillBackground(stack, v.window.screenr, v.window.image.r.min);
        stack.state.delete(v.window);
        d.syncPeers(stack);
        d.windowChanged(v.screen);
    }
    fn collectScreen(d: *Device, id: u32) !void {
        const stack = d.screens.getPtr(id) orelse return error.UnknownScreen;
        if (stack.attachments != 0 or stack.state.layers.items.len != 0) return;
        const base = stack.base;
        const fill = stack.fill;
        stack.deinit();
        _ = d.screens.remove(id);
        if (base >= detached_start) try d.collectImage(base);
        // Releasing a nested window can already have freed a tile shared
        // with its parent, so check that the tile still exists.
        if (fill >= detached_start and (d.images.contains(fill) or d.views.contains(fill) or d.bindings.contains(fill))) try d.collectImage(fill);
    }
    fn restack(d: *Device, r: *Io.Reader) !void {
        const front = try r.takeByte() != 0;
        const n = try r.takeInt(u16, .little);
        if (n == 0) return;
        if (r.bufferedLen() < @as(usize, n) * 4) return error.EndOfStream;
        const list = try d.a.alloc(View, n);
        defer d.a.free(list);
        for (list) |*v| {
            const id = try d.resolve(try number(r));
            _ = try d.storage(id);
            v.* = d.views.get(id) orelse return error.UnknownWindow;
            if (v.screen != list[0].screen) return error.MixedScreens;
        }
        const screen = d.screens.getPtr(list[0].screen).?;
        const stack = &screen.state;
        d.windowChanged(list[0].screen);
        var anchor: ?*layer.Layer = null;
        for (list) |v| {
            stack.stackNext(v.window, front, anchor);
            anchor = v.window;
        }
        d.syncPeers(screen);
    }
    fn hasImage(d: *Device, id: u32) bool {
        return d.bindings.contains(id) or d.images.contains(id) or d.views.contains(id) or d.aliases.contains(id);
    }
    fn nameImage(d: *Device, r: *Io.Reader, attach_name: bool) !void {
        const id = try number(r);
        const publish = !attach_name and try r.takeByte() != 0;
        const name = try r.take(try r.takeByte());
        if (name.len == 0) return error.EmptyName;
        if (attach_name) {
            if (d.hasImage(id)) return error.ImageExists;
            const binding = d.names.getEntry(name) orelse return error.UnknownName;
            try d.aliases.put(d.a, id, .{ .owner = binding.value_ptr.*, .name = binding.key_ptr.* });
            d.info_id = id;
            return;
        }
        if (d.aliases.contains(id)) return error.NamedImage;
        _ = try d.storage(id);
        if (publish) {
            if (d.names.contains(name)) return error.NameInUse;
            const key = try d.a.dupe(u8, name);
            errdefer d.a.free(key);
            try d.names.put(d.a, key, id);
        } else {
            if ((d.names.get(name) orelse return error.UnknownName) != id) return error.WrongImage;
            const key = d.names.fetchRemove(name).?.key;
            defer d.a.free(key);
            d.invalidateName(key);
        }
    }
    fn referenced(d: *Device, id: StorageId) bool {
        if (d.display_id == id or d.retained_id == id) return true;
        var frames = d.bindings.valueIterator();
        while (frames.next()) |frame| if (frame.* == id) return true;
        var aliases = d.aliases.valueIterator();
        while (aliases.next()) |alias| if (alias.owner == id) return true;
        var stacks = d.screens.valueIterator();
        while (stacks.next()) |s| {
            if (s.base == id or s.fill == id) return true;
        }
        return false;
    }
    fn collectImage(d: *Device, id: StorageId) anyerror!void {
        if (d.referenced(id)) return;
        var names = d.names.iterator();
        while (names.next()) |entry| {
            if (entry.value_ptr.* != id) continue;
            const name = entry.key_ptr.*;
            d.names.removeByPtr(entry.key_ptr);
            d.a.free(name);
        }
        if (d.bindings.fetchRemove(id)) |binding| return d.collectImage(binding.value);
        if (d.views.get(id)) |v| {
            try d.deleteWindow(v);
            _ = d.views.remove(id);
            try d.collectScreen(v.screen);
        } else {
            var item = d.images.fetchRemove(id) orelse return error.UnknownImage;
            item.value.deinit();
        }
    }
    fn releaseImage(d: *Device, id: u32) !void {
        if (d.aliases.fetchRemove(id)) |entry| {
            if (entry.value.owner >= detached_start) try d.collectImage(entry.value.owner);
            return;
        }
        if (!d.referenced(id)) return d.collectImage(id);

        // The storage remains live. Release the wire ID immediately and
        // give all remaining references the same internal key.
        const next = d.next_detached;
        d.next_detached += 1;
        if (d.bindings.fetchRemove(id)) |binding| {
            d.bindings.putAssumeCapacity(next, binding.value);
        } else if (d.views.fetchRemove(id)) |v| {
            d.views.putAssumeCapacity(next, v.value);
        } else {
            const im = d.images.fetchRemove(id).?.value;
            d.images.putAssumeCapacity(next, im);
        }
        var aliases = d.aliases.valueIterator();
        while (aliases.next()) |alias| {
            if (alias.owner == id) alias.owner = next;
        }
        var owners = d.names.valueIterator();
        while (owners.next()) |owner| {
            if (owner.* == id) owner.* = next;
        }
        var stacks = d.screens.valueIterator();
        while (stacks.next()) |s| {
            if (s.base == id) s.base = next;
            if (s.fill == id) s.fill = next;
        }
    }
    fn discardReply(d: *Device) void {
        if (d.pending) |bytes| d.a.free(bytes);
        d.pending = null;
    }
    fn newReply(d: *Device, size: usize) ![]u8 {
        d.discardReply();
        const bytes = try d.a.alloc(u8, size);
        d.pending = bytes;
        return bytes;
    }
    fn info(d: *Device, id: u32) !void {
        const im = if (id == 0) try d.displayImage() else (try d.image(id)).*;
        var desc: [8]u8 = undefined;
        var raw: [144]u8 = undefined;
        var w = Io.Writer.fixed(&raw);
        try w.print("{d:>11} {d:>11} {s:>11} {d:>11} ", .{ 1, id, draw.chantostr(&desc, im.chan) orelse return error.BadChannel, @intFromBool(im.repl) });
        for ([_]Rect{ im.r, im.clipr }) |r| for ([_]i32{ r.min.x, r.min.y, r.max.x, r.max.y }) |n| {
            var buf: [16]u8 = undefined;
            try w.print("{s:>11} ", .{try std.fmt.bufPrint(&buf, "{d}", .{n})});
        };
        @memcpy(try d.newReply(w.buffered().len), w.buffered());
        d.info_id = null;
    }
    fn saveSource(d: *Device, source: View, area: Rect, raw: bool) void {
        var view = source;
        var read = area;
        if (!draw.rectclip(&read, source.window.image.r)) return;
        while (true) {
            const stack = d.screens.getPtr(view.screen).?;
            read = stack.state.readArea(view.window, read, raw) orelse return;
            view = stack.parent orelse return;
            stack.state.expose(read);
        }
    }
    // memload follows byte-aligned clear windows without applying their
    // clips. An unaligned layer or an obscured refresh window instead
    // draws a temporary image using that layer's clip.
    fn loadClip(d: *Device, id: StorageId) ?Rect {
        var current = id;
        var offset = draw.ZP;
        while (d.views.get(current)) |v| {
            const l = v.window;
            if (!l.byteAligned() or (!l.clear and l.refresh != null)) {
                var target = l.image;
                d.clipWindow(current, &target, .target);
                if (!draw.rectclip(&target.clipr, target.r)) return draw.ZR;
                return draw.rectsubpt(target.clipr, offset);
            }
            if (!l.clear) return null;
            offset = draw.addpt(offset, l.delta());
            current = d.screens.getPtr(v.screen).?.base;
        }
        return null;
    }
    const PackedTransfer = struct { stack: *Stack, backed: ?*layer.Layer = null, image: Image, area: Rect };
    // Aligned clear layers share the screen's edge bytes. Unloads read
    // those whole bytes and compressed loads replace them, including
    // neighboring pixels outside the window.
    fn packedTransfer(d: *Device, id: StorageId, area: Rect) ?PackedTransfer {
        var view = d.views.get(id) orelse return null;
        var physical = area;
        while (view.window.byteAligned()) {
            if (!view.window.clear) {
                // memlhide updates only the requested pixels. Other bits
                // in a boundary byte still come from the saved image.
                if (view.window.refresh != null) return null;
                const saved = view.window.saved orelse return null;
                const stack = d.screens.getPtr(view.screen).?;
                d.syncStack(stack, .expose);
                stack.state.packedEdges(view.window, physical, false);
                return .{ .stack = stack, .backed = view.window, .image = saved, .area = physical };
            }
            const stack = d.screens.getPtr(view.screen).?;
            physical = draw.rectaddpt(physical, view.window.delta());
            if (!draw.rectinrect(physical, stack.state.image.r)) return null;
            view = stack.parent orelse {
                d.syncStack(stack, .expose);
                return .{ .stack = stack, .image = stack.state.image, .area = physical };
            };
        }
        return null;
    }
    fn transfer(d: *Device, r: *Io.Reader, op: u8) !void {
        const id = try number(r);
        const im = try d.drawable(id);
        const area = try rectangle(r);
        try imageRect(area);
        if (!draw.rectinrect(area, im.r)) return if (op == 'r') error.ReadOutside else error.WriteOutside;
        const resolved = try d.resolve(id);
        const transfer_area = if (im.depth < 8) d.packedTransfer(resolved, area) else null;
        const storage_image = if (transfer_area) |t| t.image else im;
        const region = if (transfer_area) |t| t.area else area;
        if (op == 'r') {
            // The client bounds its reply by the logical stride, but
            // memunload returns the physical length after translation.
            const stride = draw.bytesperline(region, im.depth);
            if (stride > draw.bytesperline(area, im.depth)) {
                d.discardReply();
                return error.BadReadImage;
            }
            const n = stride * @as(usize, @intCast(draw.Dy(area)));
            const bytes = try d.newReply(n);
            errdefer d.discardReply();
            if (transfer_area == null or transfer_area.?.backed != null) {
                if (d.views.get(resolved)) |v| d.saveSource(v, area, true);
            }
            _ = try mem.unloadmemimage(storage_image, region, bytes);
        } else {
            const clip = d.loadClip(resolved);
            var temp: ?Image = if (clip != null) try Image.init(d.a, area, im.chan) else null;
            defer if (temp) |*tmp| tmp.deinit();
            const target = temp orelse storage_image;
            const load = if (op == 'y') mem.loadmemimage(target, region, r.buffered()) else mem.cloadmemimage(target, region, r.buffered());
            const consumed = load catch return error.BadWriteImage;
            r.toss(consumed);
            if (transfer_area) |t| {
                if (t.backed) |window| {
                    if (op == 'Y') {
                        t.stack.state.packedEdges(window, region, true);
                        d.syncStack(t.stack, .capture);
                    }
                } else {
                    d.syncStack(t.stack, .capture);
                    d.syncPeers(t.stack);
                    if (d.x11) d.windowChanged(d.views.get(resolved).?.screen);
                    return;
                }
            }
            if (clip != null or transfer_area != null) {
                // A compressed transfer can replace whole saved bytes,
                // but only pixels in the requested area are exposed.
                var dst = im;
                dst.clipr = clip orelse dst.r;
                try mem.memimagedraw(dst, area, target, region.min, null, region.min, .S);
            }
            var view = d.views.get(resolved);
            var loaded = area;
            while (view) |v| {
                const stack = d.screens.getPtr(v.screen).?;
                loaded = stack.state.loaded(v.window, loaded) orelse break;
                view = stack.parent;
            }
            d.syncScreen(id, .capture);
        }
    }
    pub fn write(d: *Device, bytes: Str) !void {
        var r = Io.Reader.fixed(bytes);
        while (r.bufferedLen() != 0) {
            const cmd = try r.takeByte();
            if (r.bufferedLen() < drawHeader(cmd) - 1) return error.EndOfStream;
            switch (cmd) {
                'i' => try d.initFont(&r),
                'l' => try d.loadChar(&r),
                's', 'x' => try d.text(&r, cmd == 'x'),
                'J' => {
                    if (d.hasImage(0)) return error.ImageExists;
                    try d.bindings.put(d.a, 0, d.display_id orelse return error.UnknownImage);
                    d.info_id = 0;
                },
                'N', 'n' => try d.nameImage(&r, cmd == 'n'),
                'v' => {
                    if (d.retained_id) |old| {
                        // A bare v with no pending damage does not call rpc_flush.
                        if (!d.display_dirty) continue;
                        d.retained_id = null;
                        try d.collectImage(old);
                    }
                    if (d.display_id) |id| d.composeDisplay(id);
                    d.display_dirty = false;
                    d.flush = true;
                },
                't' => try d.restack(&r),
                'o' => {
                    const id = try d.resolve(try number(&r));
                    _ = try d.storage(id);
                    const logical = try point(&r);
                    const physical = try point(&r);
                    if (d.views.get(id)) |v| try d.moveWindow(id, v, logical, physical);
                },
                'I' => try d.info(d.info_id orelse return error.UnknownImage),
                'D' => _ = try r.takeByte(),
                'q' => {
                    const count = try r.takeByte();
                    for (try r.take(count)) |key| if (key != 'd') return error.BadQuery;
                    var digits: [11]u8 = undefined;
                    var field: [12]u8 = undefined;
                    const dpi = try std.fmt.bufPrint(&field, "{s:>11} ", .{try std.fmt.bufPrint(&digits, "{d}", .{d.dpi})});
                    const reply = try d.newReply(@as(usize, count) * dpi.len);
                    for (0..count) |i| @memcpy(reply[i * dpi.len ..][0..dpi.len], dpi);
                },
                'A' => {
                    const screen = try number(&r);
                    if (screen == 0) return error.BadArgument;
                    if (d.screens.contains(screen)) return error.ScreenExists;
                    const base_id = try number(&r);
                    const base = try d.resolve(base_id);
                    const output = try d.storage(base);
                    const fill_id = try number(&r);
                    const fill = try d.resolve(fill_id);
                    _ = try d.storage(fill);
                    _ = try r.takeByte();
                    d.syncScreen(base_id, .expose);
                    var stack = try layer.Screen.init(d.a, output.*);
                    errdefer stack.deinit();
                    try d.screens.put(d.a, screen, .{
                        .base = base,
                        .base_name = d.aliasName(base_id),
                        .parent = d.views.get(base),
                        .state = stack,
                        .fill = fill,
                        .fill_name = d.aliasName(fill_id),
                    });
                },
                'S' => {
                    // The screen map is per client. Its owner may attach even
                    // if the screen was not published to other clients.
                    const id = try number(&r);
                    const chan = try number(&r);
                    if (id == 0) return error.BadArgument;
                    const stack = d.screens.getPtr(id) orelse return error.UnknownScreen;
                    if (stack.state.image.chan != chan) return error.BadChannel;
                    stack.attachments = try std.math.add(usize, stack.attachments, 1);
                },
                'F' => {
                    const id = try number(&r);
                    const stack = d.screens.getPtr(id) orelse return error.UnknownScreen;
                    if (stack.attachments == 0) return error.UnknownScreen;
                    stack.attachments -= 1;
                    try d.collectScreen(id);
                },
                'b' => {
                    const id = try number(&r);
                    if (d.hasImage(id)) return error.ImageExists;
                    const screen = try number(&r);
                    const method = try r.takeByte();
                    const chan = try number(&r);
                    const repl = try r.takeByte() != 0;
                    const area = try rectangle(&r);
                    try imageRect(area);
                    const clip = try clipRect(&r);
                    const color = try number(&r);
                    if (screen != 0) {
                        const stack = d.screens.getPtr(screen) orelse return error.UnknownScreen;
                        if (stack.attachments == 0) return error.UnknownScreen;
                        if (chan != stack.state.image.chan or repl) return error.BadWindow;
                        if (method > 2) return error.UnknownRefreshMethod;
                        try d.views.ensureUnusedCapacity(d.a, 1);
                        // Refnone and Refmesg both leave exposed pixels in place.
                        // The devdraw wire protocol has no separate refresh reader.
                        const view = try stack.state.createWithRefresh(area, color, if (method == 0) null else .{});
                        d.windowDamage(view.screenr);
                        view.image.clipr = clip;
                        _ = draw.rectclip(&view.image.clipr, area);
                        d.views.putAssumeCapacity(id, .{ .screen = screen, .window = view });
                        d.syncPeers(stack);
                        continue;
                    }
                    var im = try Image.init(d.a, area, chan);
                    errdefer im.deinit();
                    im.clipr = clip;
                    im.repl = repl;
                    if (color != 0xffffff00) im.fill(color);
                    try d.images.put(d.a, id, im);
                },
                'f' => {
                    const id = try number(&r);
                    try d.releaseImage(id);
                    d.removeFont(id);
                },
                'c' => {
                    const id = try number(&r);
                    if (d.aliases.contains(id)) return error.SharedImage;
                    const im = try d.image(id);
                    const replicate = try r.takeByte() != 0;
                    const clip = try clipRect(&r);
                    // Commit the old visible area before changing the clip.
                    // Newly visible pixels come from the shared base.
                    d.syncScreen(id, .expose);
                    im.clipr = clip;
                    // C sets Frepl on a nonzero byte and never clears it.
                    if (replicate) im.repl = true;
                    var stacks = d.screens.valueIterator();
                    while (stacks.next()) |s| {
                        if (s.state.image.data.ptr != im.data.ptr) continue;
                        s.state.beforeClipChange(clip);
                        s.state.image = im.*;
                        d.syncStack(s, .capture);
                    }
                },
                'O' => {
                    const n = try r.takeByte();
                    if (n > 11) return error.BadOperator;
                    d.op = @fromBackingInt(@intCast(n));
                },
                'L' => {
                    const target = try number(&r);
                    const dst = try d.drawable(target);
                    defer d.syncScreen(target, .capture);
                    const from = try point(&r);
                    const to = try point(&r);
                    const left = try number(&r);
                    const right = try number(&r);
                    const radius = try r.takeInt(i32, .little);
                    if (radius < 0) return error.NegativeLineWidth;
                    const src = try d.drawImage(try number(&r), .line_source);
                    const sp = try point(&r);
                    const op = d.op;
                    d.op = .SoverD;
                    try mem.memline(dst, from, to, left, right, radius, src, sp, op);
                },
                'p', 'P' => {
                    const target = try number(&r);
                    var dst = try d.drawable(target);
                    defer d.syncScreen(target, .capture);
                    const n = @as(usize, try r.takeInt(u16, .little)) + 1;
                    const left = try number(&r);
                    const right = try number(&r);
                    const radius = try r.takeInt(i32, .little);
                    if (cmd == 'p' and radius < 0) return error.NegativePolygonWidth;
                    const source = try number(&r);
                    const src = try d.drawImage(source, if (cmd == 'P') .source else .line_source);
                    const sp = try point(&r);
                    const vertices = try d.a.alloc(Point, n);
                    defer d.a.free(vertices);
                    var last = draw.ZP;
                    for (vertices) |*p| {
                        last = draw.Pt(try coord(&r, last.x), try coord(&r, last.y));
                        p.* = last;
                    }
                    const op = d.op;
                    d.op = .SoverD;
                    if (cmd == 'p') {
                        try mem.mempoly(dst, vertices, left, right, radius, src, sp, op);
                    } else {
                        var spans: mem.LayerTarget = undefined;
                        if (src.repl) try d.prepareSpans(&spans, &dst, target, source);
                        try mem.memfillpoly(dst, vertices, @bitCast(left), src, sp, op);
                    }
                },
                'e', 'E' => {
                    const target = try number(&r);
                    var dst = try d.drawable(target);
                    defer d.syncScreen(target, .capture);
                    const source = try number(&r);
                    const src = try d.drawImage(source, .source);
                    var spans: mem.LayerTarget = undefined;
                    if (src.repl) try d.prepareSpans(&spans, &dst, target, source);
                    const center = try point(&r);
                    const a = try r.takeInt(i32, .little);
                    const b = try r.takeInt(i32, .little);
                    const t = try r.takeInt(i32, .little);
                    if (a < 0 or b < 0) return error.NegativeAxis;
                    if (t < 0) return error.NegativeThickness;
                    const sp = try point(&r);
                    const alpha = try number(&r);
                    const sweep = try r.takeInt(i32, .little);
                    const op = d.op;
                    d.op = .SoverD;
                    if (alpha >> 31 != 0) {
                        const angle: i32 = @bitCast(if (alpha & 0x40000000 == 0) alpha & 0x7fffffff else alpha);
                        try mem.memarc(dst, center, a, b, if (cmd == 'E') -1 else t, src, sp, angle, sweep, op);
                        continue;
                    }
                    try mem.memellipse(dst, center, a, b, if (cmd == 'E') -1 else t, src, sp, op);
                },
                'd' => {
                    const target = try number(&r);
                    const dst = try d.drawable(target);
                    defer d.syncScreen(target, .capture);
                    const source = try number(&r);
                    const src = try d.drawImage(source, .source);
                    const mask_id = try number(&r);
                    const mask = try d.drawable(mask_id);
                    var area = try rectangle(&r);
                    var sp = try point(&r);
                    var mp = try point(&r);
                    const op = d.op;
                    d.op = .SoverD;
                    // libmemlayer ignores window masks, but devdraw has
                    // already consumed the draw operator and flushes dst.
                    if (d.views.contains(try d.resolve(mask_id))) continue;
                    if ((src.repl or mask.repl) and !try d.clipLayerInputs(target, source, mask, &area, &sp, &mp)) continue;
                    try mem.memimagedraw(dst, area, src, sp, mask, mp, op);
                },
                'y', 'Y', 'r' => try d.transfer(&r, cmd),
                else => return error.BadDrawCommand,
            }
        }
    }
    fn request(d: *Device, kind: u8, body: Str, out: *Io.Writer) !void {
        var r = Io.Reader.fixed(body);
        switch (kind) {
            14 => {
                const size = try windowString(&r);
                try d.initLabeledScreen(size, try windowString(&r));
            },
            16 => try putString(out, std.mem.sliceTo(try d.snarf.read(d.a), 0)),
            18 => try d.snarf.write(d.a, try windowString(&r)),
            20 => {
                // srv.c reads into one 64 KiB buffer. draw_dataread only
                // consumes a reply if it fits in full, even on a retry.
                const n = @min(try r.takeInt(u32, .big), 65536);
                const bytes = d.pending orelse return error.NoDrawData;
                if (n < bytes.len) return error.ShortRead;
                try putString(out, bytes);
                d.discardReply();
            },
            22 => {
                const len = try r.takeInt(u32, .big);
                try d.write(try r.take(len));
                try out.writeInt(u32, len, .big);
            },
            6, 28 => if (body.len != @as(usize, if (kind == 6) 73 else 337)) return error.InvalidCursor,
            12, 30 => {},
            else => return error.UnsupportedRequest,
        }
    }
};
const Window = @import("window.zig").Window;
const Env = std.process.Environ.Map;

const Display = struct { io: Io, env: *const Env };

fn Queue(comptime T: type) type {
    return struct {
        // srv.c uses 256 slots and reserves one to distinguish full from empty.
        values: [255]T = undefined,
        start: usize = 0,
        count: usize = 0,
        fn full(q: *const @This()) bool {
            return q.count == q.values.len;
        }
        fn add(q: *@This(), v: T) void {
            std.debug.assert(!q.full());
            q.values[(q.start + q.count) % q.values.len] = v;
            q.count += 1;
        }
        fn pop(q: *@This()) T {
            std.debug.assert(q.count != 0);
            const v = q.values[q.start];
            q.start = (q.start + 1) % q.values.len;
            q.count -= 1;
            return v;
        }
    };
}

const Events = struct {
    mouse: Queue(Window.Mouse) = .{},
    keys: Queue(u32) = .{},
    reads: Queue(u8) = .{},
    keyboard: Queue(struct { tag: u8, kind: u8 }) = .{},
    delivered: Window.Mouse = .{ .x = 0, .y = 0, .buttons = 0, .time = 0 },
    resize_pending: bool = false,
    mouse_stalled: bool = false,
    compose: @import("compose.zig") = .{},
    fn read(e: *Events, tag: u8, kind: u8, out: *Io.Writer) !void {
        const mouse = kind == 2;
        if (if (mouse) e.reads.full() else e.keyboard.full()) {
            const msg: Str = if (mouse) "too many queued mouse reads" else "too many queued keyboard reads";
            try out.writeInt(u32, @intCast(10 + msg.len), .big);
            try out.writeAll(&.{ tag, 1 });
            try putString(out, msg);
            return out.flush();
        }
        if (mouse) {
            e.reads.add(tag);
            e.mouse_stalled = false;
        } else {
            e.keyboard.add(.{ .kind = kind, .tag = tag });
        }
        try e.dispatch(out);
    }
    fn key(e: *Events, rune: u32) void {
        // On wrap, kputc's write index catches its read index. The next
        // reader sees only characters that arrived after that point.
        if (e.keys.full()) {
            e.keys.count = 0;
            return;
        }
        e.keys.add(rune);
    }
    fn track(e: *Events, m: Window.Mouse, bounds: Rect) void {
        if (e.mouse_stalled) return;
        const q = &e.mouse;
        if (q.count != 0 and q.values[(q.start + q.count - 1) % q.values.len].buttons == m.buttons) return;
        var event = m;
        event.x = std.math.clamp(m.x, bounds.min.x, bounds.max.x);
        event.y = std.math.clamp(m.y, bounds.min.y, bounds.max.y);
        if (q.full()) {
            // Keep the event that filled the ring, then wait for a reader.
            q.count = 0;
            e.mouse_stalled = true;
        }
        q.add(event);
    }
    fn resized(e: *Events, bounds: Rect) void {
        e.resize_pending = true;
        e.track(e.delivered, bounds);
    }
    fn dispatch(e: *Events, out: *Io.Writer) !void {
        while (e.mouse.count != 0 and e.reads.count != 0) {
            const m = e.mouse.pop();
            try out.writeInt(u32, 23, .big);
            try out.writeAll(&.{ e.reads.pop(), 3 });
            try out.writeInt(i32, m.x, .big);
            try out.writeInt(i32, m.y, .big);
            try out.writeInt(u32, m.buttons, .big);
            // libdraw/drawfcall.c writes resized at byte 19, overlapping
            // the second timestamp byte. Its decoder reads the same offset.
            const flag: u32 = @intFromBool(e.resize_pending);
            try out.writeInt(u32, (m.time & 0xff00ffff) | (flag << 16), .big);
            try out.writeByte(0);
            e.delivered = m;
            e.resize_pending = false;
        }
        while (e.keys.count != 0 and e.keyboard.count != 0) {
            const req = e.keyboard.pop();
            const k = e.keys.pop();
            try out.writeInt(u32, if (req.kind == 10) 8 else 10, .big);
            try out.writeAll(&.{ req.tag, req.kind + 1 });
            if (req.kind == 10) try out.writeInt(u16, @truncate(k), .big) else try out.writeInt(u32, k, .big);
        }
        try out.flush();
    }
};

fn requestMove(window: ?*Window, body: Str) !void {
    if (body.len < 8) return error.BadMessage;
    const x = std.mem.readInt(i32, body[0..4], .big);
    const y = std.mem.readInt(i32, body[4..8], .big);
    if (window) |w| try w.warpPointer(draw.Pt(x, y));
}
fn requestBounce(a: Alloc, window: ?*Window, display: ?Display, body: Str) !void {
    if (body.len < 12) return error.BadMessage;
    if (@hasDecl(Window, "bounceMouse")) {
        const w = window orelse return;
        const x = std.mem.readInt(i32, body[0..4], .big);
        const y = std.mem.readInt(i32, body[4..8], .big);
        const buttons = std.mem.readInt(u32, body[8..12], .big);
        try w.bounceMouse(a, display.?.env, draw.Pt(x, y), buttons);
    }
}
fn requestResize(device: *Device, window: ?*Window, events: *Events, body: Str) !void {
    var r = Io.Reader.fixed(body);
    const x = try r.takeInt(i32, .big);
    const y = try r.takeInt(i32, .big);
    const width = @as(i64, try r.takeInt(i32, .big)) - x;
    const height = @as(i64, try r.takeInt(i32, .big)) - y;
    if (width <= 0 or width > 8192 or height <= 0 or height > 8192) return error.InvalidRectangle;
    if (window) |w| {
        try w.requestResize(@intCast(width), @intCast(height));
    } else if (try device.resize(@intCast(width), @intCast(height))) {
        events.resized((try device.displayImage()).r);
    }
}

pub fn serve(a: Alloc, in: *Io.Reader, out: *Io.Writer) !void {
    return loop(a, in, out, null);
}
fn loop(a: Alloc, in: *Io.Reader, out: *Io.Writer, display: ?Display) !void {
    var window: Window = undefined;
    var active = false;
    defer if (active) window.close();
    var events: Events = .{};
    var device = Device{ .a = a, .display = display };
    defer device.deinit();
    while (true) {
        if (active and try window.ready(in.bufferedLen() != 0)) {
            switch (try window.event()) {
                .key => |k| for (events.compose.feed(k)) |rune| events.key(rune),
                .mouse => |m| {
                    if (@hasField(Window.Mouse, "abort_compose") and m.abort_compose) events.compose = .{};
                    events.track(m, (try device.displayImage()).r);
                },
                .expose => try window.present(try device.visibleImage()),
                .close => return,
                .ignored => {
                    if (window.lostFocus()) events.compose = .{};
                    if (window.takeResize()) |size| {
                        if (try device.resize(size.w, size.h)) {
                            const frame = try device.displayImage();
                            events.resized(frame.r);
                            try window.present(try device.visibleImage());
                        }
                    }
                },
            }
            try events.dispatch(out);
            continue;
        }
        _ = in.peekByte() catch |err| if (err == error.EndOfStream) return else return err;
        const size = try in.takeInt(u32, .big);
        if (size < 6 or size > 32 * 1024 * 1024) return error.BadMessage;
        const tag = try in.takeByte();
        const kind = try in.takeByte();
        const body = try a.alloc(u8, size - 6);
        defer a.free(body);
        try in.readSliceAll(body);
        if ((active and (kind == 10 or kind == 32)) or (kind == 2 and device.display_id != null)) {
            try events.read(tag, kind, out);
            continue;
        }
        var reply = Io.Writer.Allocating.init(a);
        defer reply.deinit();
        var code = kind +% 1;
        const host = if (active) &window else null;
        const result = switch (kind) {
            4 => requestMove(host, body),
            8 => requestBounce(a, host, display, body),
            24 => if (host) |w| w.foreground() else {},
            26 => requestResize(&device, host, &events, body),
            else => device.request(kind, body, &reply.writer),
        };
        result catch |err| {
            if (err == error.BadWindowSize and display != null and std.mem.eql(u8, display.?.env.get("PLAN9_DISPLAY") orelse "", "x11")) {
                var fields = Io.Reader.fixed(body);
                std.debug.print("devdraw: bad syntax in window size '{s}'\n", .{try windowString(&fields)});
                return err;
            }
            code = 1;
            reply.writer.end = 0;
            try putString(&reply.writer, if (kind == 22) drawError(err) else switch (err) {
                error.NoDrawData => "no draw data",
                error.ShortRead => "short read",
                else => @errorName(err),
            });
        };
        if (code != 1) {
            if (kind == 14 and display != null) {
                var fields = Io.Reader.fixed(body);
                _ = try windowString(&fields);
                const title = try windowString(&fields);
                const r = (try device.displayImage()).r;
                if (@hasDecl(Window, "openDevdraw")) {
                    try window.openDevdraw(display.?.io, a, display.?.env, title, @intCast(r.max.x), @intCast(r.max.y), device.placement);
                } else {
                    try window.openResizable(display.?.io, a, display.?.env, title, @intCast(r.max.x), @intCast(r.max.y));
                }
                active = true;
                try window.enableDevdrawKeys();
                device.snarf.attach(display.?.io, display.?.env, &window);
            }
            if (@hasDecl(Window, "setCursor") and active and (kind == 6 or kind == 28)) {
                const cursor = @import("cursor.zig");
                const shape = if (device.x11) try cursor.decodeX11(body) else try cursor.decode(body);
                window.setCursor(shape) catch |err| {
                    code = 1;
                    try putString(&reply.writer, @errorName(err));
                };
            }
            if (active and kind == 12) {
                var fields = Io.Reader.fixed(body);
                try window.label(try windowString(&fields));
            }
            if (active and device.flush) {
                try window.present(try device.displayImage());
                device.flush = false;
            }
        }
        try out.writeInt(u32, @intCast(6 + reply.written().len), .big);
        try out.writeAll(&.{ tag, code });
        try out.writeAll(reply.written());
        if (kind == 26) try events.dispatch(out);
        try out.flush();
    }
}
pub fn run(io: Io, a: Alloc, env: *const Env, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    for (args) |arg| if (!std.mem.eql(u8, arg, "-D") and !std.mem.eql(u8, arg, "-g") and !std.mem.eql(u8, arg, "-b") and !std.mem.eql(u8, arg, "-f")) {
        std.debug.print("usage: devdraw (don't run directly)\n", .{});
        return 1;
    };
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    const use_display = @import("window.zig").enabled(env);
    loop(a, &input.interface, out, if (use_display) .{ .io = io, .env = env } else null) catch |err| {
        if (err == error.BadWindowSize) return 1;
        return err;
    };
    return 0;
}
test "draw image information, readback, malformed commands and dpi" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    try d.initScreen("32x24");
    try d.write("JIq\x01d");
    try std.testing.expectEqualStrings("        100 ", d.pending.?);
    try std.testing.expectError(error.EndOfStream, d.write("b"));
    var packet: [21]u8 = @splat(0);
    packet[0] = 'r';
    packet[13] = 1;
    packet[17] = 1;
    try d.write(&packet);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, d.pending.?);
}

test "resize mouse reply repeats last read, clamps to new bounds and uses libdraw flag offset" {
    var e: Events = .{};
    var buf: [69]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const r = draw.Rect(0, 0, 100, 80);
    e.track(.{ .x = 80, .y = 70, .buttons = 1, .time = 0xabcdef12 }, r);
    e.reads.add(7);
    try e.dispatch(&out);
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0, 0xef, 0x12, 0 }, buf[18..23]);
    e.resized(draw.Rect(0, 0, 50, 30));
    e.resized(draw.Rect(0, 0, 50, 30));
    e.track(.{ .x = 15, .y = 25, .buttons = 0, .time = 0xabcdef13 }, r);
    e.reads.add(8);
    e.reads.add(9);
    try e.dispatch(&out);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 23, 8, 3, 0, 0, 0, 50, 0, 0, 0, 30, 0, 0, 0, 1, 0xab, 1, 0xef, 0x12, 0 }, buf[23..46]);
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0, 0xef, 0x13, 0 }, buf[64..69]);
    try std.testing.expectEqual(0, e.mouse.count);
}

test "screen attached before resize stays live through replacement and release" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    try d.initScreen("32x24");
    try d.write("J");
    var alloc: [14]u8 = @splat(0);
    alloc[0] = 'A';
    alloc[1] = 1;
    try d.write(&alloc);
    const old = (try d.image(0)).data.ptr;
    try std.testing.expect(try d.resize(36, 30));
    try std.testing.expect(try d.resize(40, 35));
    try std.testing.expect(!try d.resize(40, 35));
    try std.testing.expectEqual(old, (try d.image(0)).data.ptr);
    try std.testing.expectError(error.ImageExists, d.write("J"));
    try d.write("I");
    try std.testing.expectEqualStrings("         40          35 ", d.pending.?[72..96]);
    try d.write("f\x00\x00\x00\x00J");
    try std.testing.expectEqual(draw.Rect(0, 0, 40, 35), (try d.image(0)).r);
    try std.testing.expectEqual(old, d.screens.get(1).?.state.image.data.ptr);
    alloc[1] = 2;
    try d.write(&alloc);
    try d.write("F\x01\x00\x00\x00");
    try std.testing.expectEqual(@as(StorageId, 0), d.screens.get(2).?.base);
    try std.testing.expectEqual(1, d.images.count());
    try std.testing.expectEqual(1, d.bindings.count());
}

test "screens share the last fill after freeing and reusing its image ID" {
    const a = std.testing.allocator;
    var d = Device{ .a = a };
    defer d.deinit();
    try d.initScreen("3x3");
    try d.write("J");
    try d.images.put(a, 1, try Image.init(a, draw.Rect(0, 0, 3, 3), draw.GREY8));
    try d.images.put(a, 2, try Image.init(a, draw.Rect(0, 0, 1, 1), draw.GREY8));
    const tile = try d.image(2);
    tile.repl = true;
    tile.clipr = draw.Rect(0, 0, 3, 3);
    var packet: [14]u8 = @splat(0);
    packet[0] = 'A';
    packet[1] = 1;
    packet[9] = 2;
    try d.write(&packet);
    packet[1] = 2;
    packet[5] = 1;
    try d.write(&packet);
    try std.testing.expectEqual(0xffffff, d.screens.get(1).?.state.background.pixel(draw.ZP));
    tile.put(draw.ZP, 93);
    try d.write("f\x02\x00\x00\x00");
    try d.images.put(a, 2, try Image.init(a, draw.Rect(0, 0, 1, 1), draw.GREY8));
    try d.write("F\x01\x00\x00\x00");
    const stack = d.screens.getPtr(2).?;
    const area = draw.Rect(1, 1, 2, 2);
    try d.fillBackground(stack, area, area.min);
    try std.testing.expectEqual(93, stack.state.background.pixel(area.min));
    try std.testing.expectEqual(0, stack.state.background.pixel(draw.ZP));
}

test "freeing a screen base permits image ID reuse and cascades through detached windows" {
    const a = std.testing.allocator;
    var d = Device{ .a = a };
    defer d.deinit();
    try d.initScreen("2x2");
    const rect = draw.Rect(0, 0, 2, 2);
    try d.images.put(a, 1, try Image.init(a, rect, draw.XRGB32));
    try d.images.put(a, 4, try Image.init(a, rect, draw.XRGB32));
    var packet: [14]u8 = @splat(0);
    packet[9] = 4;
    packet[0] = 'A';
    packet[1] = 1;
    packet[5] = 1;
    try d.write(&packet);
    const outer = try d.screens.getPtr(1).?.state.create(rect, 0xffffffff);
    try d.views.put(a, 2, .{ .screen = 1, .window = outer });
    packet[1] = 2;
    packet[5] = 2;
    try d.write(&packet);
    const inner = try d.screens.getPtr(2).?.state.create(rect, 0x000000ff);
    try d.views.put(a, 3, .{ .screen = 2, .window = inner });
    try d.write("f\x04\x00\x00\x00f\x01\x00\x00\x00f\x02\x00\x00\x00");
    try std.testing.expectError(error.UnknownImage, d.image(1));
    try std.testing.expectError(error.UnknownImage, d.image(2));
    try d.images.put(a, 1, try Image.init(a, rect, draw.GREY8));
    try d.images.put(a, 2, try Image.init(a, rect, draw.GREY8));
    try d.write("F\x01\x00\x00\x00F\x02\x00\x00\x00");
    try std.testing.expectEqual(2, d.screens.count());
    try d.write("f\x03\x00\x00\x00");
    try std.testing.expectEqual(0, d.screens.count());
    try std.testing.expectEqual(draw.GREY8, (try d.image(1)).chan);
    try std.testing.expectEqual(draw.GREY8, (try d.image(2)).chan);
}

test "logical parent moves rebind a child screen across packed row alignments" {
    const a = std.testing.allocator;
    var d = Device{ .a = a };
    defer d.deinit();
    try d.images.put(a, 1, try Image.init(a, draw.Rect(0, 0, 12, 2), draw.GREY1));
    var packet: [14]u8 = @splat(0);
    packet[0] = 'A';
    packet[1] = 1;
    packet[5] = 1;
    packet[9] = 1;
    try d.write(&packet);
    const outer = try d.screens.getPtr(1).?.state.create(draw.Rect(0, 0, 8, 2), 0xffffffff);
    try d.views.put(a, 2, .{ .screen = 1, .window = outer });
    packet[1] = 2;
    packet[5] = 2;
    try d.write(&packet);
    const child = d.screens.getPtr(2).?;
    const inner = try child.state.create(draw.Rect(1, 0, 4, 2), 0x000000ff);
    try d.moveWindow(2, d.views.get(2).?, draw.Pt(1, 0), draw.Pt(2, 0));
    try std.testing.expectEqual(2, child.state.background.stride);
    try std.testing.expectEqual(2, outer.saved.?.stride);
    try std.testing.expectEqual(outer.image.r, outer.saved.?.r);
    try std.testing.expectEqual(outer.image.data.ptr, child.state.image.data.ptr);
    try std.testing.expectEqual(1, inner.image.pixel(draw.Pt(1, 1)));
    inner.image.fill(0xffffffff);
    const base = try d.drawable(1);
    try std.testing.expectEqual(1, base.pixel(draw.Pt(4, 1)));
    try std.testing.expectEqual(0, base.pixel(draw.Pt(5, 1)));
    try std.testing.expectEqual(1, base.pixel(draw.Pt(6, 1)));

    // A second screen sharing this window must also follow the storage
    // replacement, including when the logical shift reduces the stride.
    packet[1] = 3;
    try d.write(&packet);
    try std.testing.expectError(error.ScreenExists, d.write(&packet));
    try d.moveWindow(2, d.views.get(2).?, draw.ZP, draw.ZP);
    try std.testing.expectEqual(1, outer.saved.?.stride);
    try std.testing.expectEqual(outer.image.r, outer.saved.?.r);
    for ([_]u32{ 2, 3 }) |id| {
        const state = d.screens.getPtr(id).?.state;
        try std.testing.expectEqual(1, state.background.stride);
        try std.testing.expectEqual(outer.image.data.ptr, state.image.data.ptr);
    }
    try d.write("F\x03\x00\x00\x00");
    try std.testing.expectEqual(2, d.screens.count());
    _ = try d.drawable(1);
}

test "screen attachments and live windows retain a screen independently" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    try d.initScreen("3x3");
    try d.write("J");
    var create: [14]u8 = @splat(0);
    create[0] = 'A';
    create[1] = 1;
    try d.write(&create);
    var attach: [9]u8 = @splat(0);
    attach[0] = 'S';
    attach[1] = 1;
    std.mem.writeInt(u32, attach[5..], draw.GREY1, .little);
    try std.testing.expectError(error.BadChannel, d.write(&attach));
    std.mem.writeInt(u32, attach[5..], draw.XRGB32, .little);
    try d.write(&attach);
    const release = "F\x01\x00\x00\x00";
    try d.write(release);
    var window: [51]u8 = @splat(0);
    window[0] = 'b';
    window[1] = 2;
    window[5] = 1;
    std.mem.writeInt(u32, window[10..14], draw.XRGB32, .little);
    for ([_]usize{ 23, 27, 39, 43 }) |i| window[i] = 2;
    try d.write(&window);
    try d.write(release);
    try std.testing.expectError(error.UnknownScreen, d.write(release));
    window[1] = 3;
    try std.testing.expectError(error.UnknownScreen, d.write(&window));
    try d.write(&attach);
    try d.write(&window);
    try d.write("f\x02\x00\x00\x00f\x03\x00\x00\x00");
    try std.testing.expectEqual(1, d.screens.count());
    try d.write(release);
    try std.testing.expectError(error.UnknownScreen, d.write(&attach));
}

test "named image metadata, alias invalidation and owner ID reuse" {
    const a = std.testing.allocator;
    var d = Device{ .a = a };
    defer d.deinit();
    try d.initScreen("4x3");
    try d.images.put(a, 1, try Image.init(a, draw.Rect(-5, -3, 11, 7), draw.GREY8));
    const publish = "N\x01\x00\x00\x00\x01\x01x";
    const remove = "N\x01\x00\x00\x00\x00\x01x";
    const attach_x = "n\x02\x00\x00\x00\x01x";
    try std.testing.expectError(error.UnknownName, d.write(attach_x));
    try d.write(publish ++ "N\x01\x00\x00\x00\x01\x01y");
    try std.testing.expectError(error.NameInUse, d.write(publish));
    try d.write(attach_x ++ "I");
    try std.testing.expectEqual(144, d.pending.?.len);
    try std.testing.expectEqualStrings("          1           2          k8           0          -5          -3          11           7 ", d.pending.?[0..96]);
    try std.testing.expectError(error.UnknownImage, d.write("I"));
    try std.testing.expectError(error.EndOfStream, d.write("c\x02\x00\x00\x00"));
    try std.testing.expectError(error.SharedImage, d.write("c\x02\x00\x00\x00" ++ @as([17]u8, @splat(0))));
    try d.write("n\x03\x00\x00\x00\x01y");
    try d.write(remove ++ publish);
    try std.testing.expectError(error.UnknownImage, d.image(2));
    try std.testing.expectError(error.ImageExists, d.write(attach_x));
    const pixels = (try d.image(1)).data.ptr;
    try d.write("f\x01\x00\x00\x00");
    try d.images.put(a, 1, try Image.init(a, draw.Rect(0, 0, 1, 1), draw.GREY1));
    try d.write("n\x04\x00\x00\x00\x01x");
    try std.testing.expectEqual(pixels, (try d.image(4)).data.ptr);
    try d.write("f\x03\x00\x00\x00f\x02\x00\x00\x00");
    try std.testing.expectEqual(pixels, (try d.image(4)).data.ptr);
    try d.write("f\x04\x00\x00\x00");
    try std.testing.expectEqual(0, d.names.count());
    try std.testing.expectError(error.UnknownName, d.write(attach_x));
}

test "a screen retains the particular name used for its fill, not the old wire ID" {
    const a = std.testing.allocator;
    var d = Device{ .a = a };
    defer d.deinit();
    try d.initScreen("2x2");
    try d.write("J");
    const rect = draw.Rect(0, 0, 2, 2);
    try d.images.put(a, 1, try Image.init(a, rect, draw.XRGB32));
    try d.write("N\x01\x00\x00\x00\x01\x01xN\x01\x00\x00\x00\x01\x01y");
    try d.write("n\x02\x00\x00\x00\x01x");
    var packet: [14]u8 = @splat(0);
    packet[0] = 'A';
    packet[1] = 1;
    packet[9] = 2;
    try d.write(&packet);
    const window = try d.screens.getPtr(1).?.state.create(rect, 0xffffffff);
    try d.views.put(a, 3, .{ .screen = 1, .window = window });
    try d.write("f\x02\x00\x00\x00n\x02\x00\x00\x00\x01y");
    try d.write("N\x01\x00\x00\x00\x00\x01y");
    try std.testing.expectError(error.UnknownImage, d.image(2));
    _ = try d.image(3);
    try d.write("N\x01\x00\x00\x00\x00\x01xN\x01\x00\x00\x00\x01\x01x");
    try std.testing.expectError(error.UnknownImage, d.image(3));
    try d.write("f\x03\x00\x00\x00F\x01\x00\x00\x00");
    try std.testing.expectEqual(0, d.screens.count());
}

test "draw replies survive short reads and bad queries then are consumed exactly once" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    try d.initScreen("4x4");
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const full = "\x00\x00\x01\x00";
    const short = "\x00\x00\x00\x0c";
    try d.write("q\x01dJI");
    try std.testing.expectEqual(144, d.pending.?.len);
    try d.write("q\x02dd");
    try std.testing.expectError(error.BadQuery, d.write("q\x02dx"));
    try std.testing.expectError(error.ShortRead, d.request(20, short, &out));
    try d.request(20, full, &out);
    try std.testing.expectEqualStrings("\x00\x00\x00\x18        100         100 ", out.buffered());
    try std.testing.expectError(error.NoDrawData, d.request(20, full, &out));
    out.end = 0;
    try d.write("q\x00");
    try d.request(20, full, &out);
    try std.testing.expectEqualStrings("\x00\x00\x00\x00", out.buffered());
    try std.testing.expectError(error.NoDrawData, d.request(20, full, &out));
}

test "clip command enables replication only after receiving the whole rectangle" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    try d.initScreen("4x4");
    try d.write("J");
    const im = try d.image(0);
    var packet: [22]u8 = @splat(0);
    packet[0] = 'c';
    packet[5] = 1;
    packet[14] = 8;
    packet[18] = 8;
    try std.testing.expectError(error.EndOfStream, d.write(packet[0..21]));
    try std.testing.expect(!im.repl);
    try d.write(&packet);
    packet[5] = 0;
    packet[6] = 2;
    try d.write(&packet);
    try std.testing.expect(im.repl);
    try std.testing.expectEqual(draw.Rect(2, 0, 8, 8), im.clipr);
}

test "mouse overflow retains its triggering button state and stalls until the next read" {
    var events: Events = .{};
    const bounds = draw.Rect(0, 0, 512, 512);
    for (0..260) |i| {
        events.track(.{ .x = @intCast(i), .y = 10, .buttons = @intCast((i + 1) % 2), .time = @intCast(i) }, bounds);
    }
    try std.testing.expect(events.mouse_stalled);
    try std.testing.expectEqual(1, events.mouse.count);
    events.resized(bounds);
    var buf: [46]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try events.read(42, 2, &out);
    try std.testing.expect(!events.mouse_stalled);
    try std.testing.expectEqual(255, events.delivered.x);
    try std.testing.expectEqual(0, events.delivered.buttons);
    try std.testing.expectEqual(1, buf[19]);
    events.track(.{ .x = 280, .y = 10, .buttons = 1, .time = 555 }, bounds);
    try events.read(43, 2, &out);
    try std.testing.expectEqual(280, events.delivered.x);
    try std.testing.expectEqual(0, buf[42]);
}

test "keyboard wrap drops a full ring and preserves legacy and wide reply widths" {
    var events: Events = .{};
    var buf: [18]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    for (0..256) |_| events.key('a');
    try events.read(244, 10, &out);
    try std.testing.expectEqual(0, out.end);
    events.key(0x1f680);
    try events.dispatch(&out);
    for (0..256) |_| events.key('b');
    events.key(0x1f680);
    try events.read(245, 32, &out);
    try std.testing.expectEqualSlices(u8, &.{
        0,    0,    0, 8,  244, 11, 0xf6, 0x80,
        0,    0,    0, 10, 245, 33, 0,    1,
        0xf6, 0x80,
    }, out.buffered());
}

test "devdraw explicit window positions keep local image bounds and reject unsafe dimensions" {
    const t = std.testing;
    var d = Device{ .a = t.allocator };
    defer d.deinit();
    for ([_]Str{ "+30x20", "10,20", "30x20@-5,1", "30x20+5+1", "30X20", "08x30", "1,2 31,22" }) |size| {
        try t.expectError(error.BadWindowSize, d.initScreen(size));
    }
    for ([_]Str{ "5,6,3,10", "70000x1", "1000000x1000000" }) |size| {
        try t.expectError(error.InvalidRectangle, d.initScreen(size));
    }
    try d.initScreen("10 20 60 50");
    try t.expectEqual(10, d.placement.x);
    try t.expectEqual(20, d.placement.y);
    try t.expectEqual(draw.Rect(0, 0, 50, 30), (try d.displayImage()).r);
}

test "drawfcall snarf stops at NUL without changing the next message" {
    var d = Device{ .a = std.testing.allocator };
    defer d.deinit();
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try d.request(18, "\x00\x00\x00\x07one\x00two", &out);
    try d.request(16, "", &out);
    try std.testing.expectEqualStrings("\x00\x00\x00\x03one", out.buffered());
}

test "X11 retains the visible frame across resize and discards intermediate buffers" {
    var d = Device{ .a = std.testing.allocator, .x11 = true };
    defer d.deinit();
    try d.initScreen("32x24");
    try d.write("J");
    const old = (try d.visibleImage()).data.ptr;
    try std.testing.expect(try d.resize(44, 38));
    try std.testing.expect(try d.resize(28, 16));
    try d.write("f\x00\x00\x00\x00Jv");
    try std.testing.expect(!d.flush);
    try std.testing.expectEqual(old, (try d.visibleImage()).data.ptr);
    try std.testing.expectEqual(2, d.images.count());
    // A newly allocated screen window also creates damage.
    var screen: [14]u8 = @splat(0);
    screen[0] = 'A';
    screen[1] = 1;
    try d.write(&screen);
    var alloc: [51]u8 = @splat(0);
    alloc[0] = 'b';
    alloc[1] = 1;
    alloc[5] = 1;
    std.mem.writeInt(u32, alloc[10..14], draw.XRGB32, .little);
    alloc[23] = 4;
    alloc[27] = 4;
    @memcpy(alloc[31..47], alloc[15..31]);
    try d.write(&alloc);
    try d.write("v");
    try std.testing.expect(d.flush);
    try std.testing.expectEqual((try d.displayImage()).data.ptr, (try d.visibleImage()).data.ptr);
    try std.testing.expectEqual(1, d.images.count());
}
