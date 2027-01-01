// AppKit via the system Objective-C runtime. Resolve framework symbols at
// runtime so the Zig cross build does not need an Apple SDK or SDK stubs.
const Cocoa = @This();
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Z = [*:0]const u8;
const Image = @import("memdraw.zig").Image;
const Id = usize;
const Point = extern struct { x: f64, y: f64 };
const Size = extern struct { width: f64, height: f64 };
const Rect = extern struct { origin: Point, size: Size };
pub const Mouse = struct { x: i32, y: i32, buttons: u32, time: u32, primary: u32 = 1, shift: bool = false, abort_compose: bool = false };
pub const Event = union(enum) { key: u32, mouse: Mouse, expose, close, ignored };

// Each objc_msgSend call must use its actual non-variadic prototype. On
// arm64 the variadic convention puts the extra arguments on the stack.
const Objc = struct {
    class: *const fn (Z) callconv(.c) Id,
    selector: *const fn (Z) callconv(.c) Id,
    send: *const anyopaque,
    send_rect: *const anyopaque,
    mode: Id,
    warp_cursor: ?Warp,
    const Warp = *const fn (Point) callconv(.c) i32;
    fn load() !Objc {
        var lib = try std.DynLib.open("/usr/lib/libobjc.A.dylib");
        var foundation = try std.DynLib.open("/System/Library/Frameworks/Foundation.framework/Foundation");
        _ = try std.DynLib.open("/System/Library/Frameworks/AppKit.framework/AppKit");
        return .{
            .warp_cursor = if (std.DynLib.open("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")) |cg| blk: {
                var graphics = cg;
                break :blk graphics.lookup(Warp, "CGWarpMouseCursorPosition");
            } else |_| null,
            .class = lib.lookup(@FieldType(Objc, "class"), "objc_getClass") orelse return error.NoRuntime,
            .selector = lib.lookup(@FieldType(Objc, "selector"), "sel_registerName") orelse return error.NoRuntime,
            .send = lib.lookup(*const anyopaque, "objc_msgSend") orelse return error.NoRuntime,
            .send_rect = lib.lookup(*const anyopaque, if (@import("builtin").cpu.arch == .x86_64) "objc_msgSend_stret" else "objc_msgSend") orelse return error.NoRuntime,
            .mode = (foundation.lookup(*const Id, "NSDefaultRunLoopMode") orelse return error.NoRunLoop).*,
        };
    }
    fn msg(o: Objc, comptime R: type, obj: Id, name: Z, args: anytype) R {
        const F = switch (args.len) {
            0 => fn (Id, Id) callconv(.c) R,
            1 => fn (Id, Id, @TypeOf(args[0])) callconv(.c) R,
            2 => fn (Id, Id, @TypeOf(args[0]), @TypeOf(args[1])) callconv(.c) R,
            3 => fn (Id, Id, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2])) callconv(.c) R,
            4 => fn (Id, Id, @TypeOf(args[0]), @TypeOf(args[1]), @TypeOf(args[2]), @TypeOf(args[3])) callconv(.c) R,
            else => @compileError("unsupported Objective-C arity"),
        };
        // Intel returns NSRect indirectly via objc_msgSend_stret.
        const call: *const F = @ptrCast(@alignCast(if (R == Rect) o.send_rect else o.send));
        return @call(.auto, call, .{ obj, o.selector(name) } ++ args);
    }
    fn alloc(o: Objc, name: Z) Id {
        return o.msg(Id, o.class(name), "alloc", .{});
    }
    fn pool(o: Objc) Id {
        return o.msg(Id, o.class("NSAutoreleasePool"), "new", .{});
    }
    fn drain(o: Objc, p: Id) void {
        o.msg(void, p, "drain", .{});
    }
    fn release(o: Objc, obj: Id) void {
        o.msg(void, obj, "release", .{});
    }
    fn string(o: Objc, s: Str) Id {
        return o.msg(Id, o.alloc("NSString"), "initWithBytes:length:encoding:", .{ s.ptr, s.len, @as(usize, 4) });
    }
};
var runtime: ?Objc = null;
const nil: Id = 0;
o: Objc,
app: Id,
window: Id,
view: Id,
rep: Id,
custom_cursor: Id = nil,
width: u16,
height: u16,
buttons: u32 = 0,
primary: u32 = 1,
shift: bool = false,
queue: [128]Event = undefined,
head: usize = 0,
count: usize = 0,
closed: bool = false,
resizable: bool = false,
editor_keys: bool = false,
editor_flags: usize = 0,
pending_size: ?@import("xwindow.zig").Size = null,

button_map: [3]u32 = .{ 1, 2, 4 },
tap: Tap = .{},

pub fn mapButtons(w: *Cocoa, setting: Str) void {
    for (&w.button_map, 0..) |*mask, i| {
        if (i >= setting.len) break;
        mask.* = switch (setting[i]) {
            '0' => 0,
            '1'...'9' => @as(u32, 1) << @intCast(setting[i] - '1'),
            else => @as(u32, 1) << @intCast(i),
        };
    }
}
fn mappedButtons(w: *const Cocoa) u32 {
    var result: u32 = 0;
    for (w.button_map, 0..) |mask, i| if (w.buttons & (@as(u32, 1) << @intCast(i)) != 0) {
        result |= mask;
    };
    return result;
}

const Tap = struct {
    fingers: usize = 0,
    start: u32 = 0,
    fn finish(t: *Tap, time: u32) []const u8 {
        defer t.fingers = 0;
        if (time -% t.start >= 250) return &.{};
        return switch (t.fingers) {
            3 => &.{ 2, 0 },
            4 => &.{ 2, 1, 0 },
            else => &.{},
        };
    }
    // AppKit synchronously dispatches touches to the view in sendEvent:.
    // Avoid retaining an address into a movable Zig window between events.
    threadlocal var target: ?*Cocoa = null;
    fn receive(view: Id, selector: Id, ev: Id) callconv(.c) void {
        const w = target orelse return;
        if (w.view != view) return;
        const o = w.o;
        const begin = selector == o.selector("touchesBeganWithEvent:");
        if (!begin and selector != o.selector("touchesEndedWithEvent:")) {
            w.tap.fingers = 0;
            return;
        }
        const touching: usize = 1 | 2 | 4; // began, moved, stationary
        const touches = o.msg(Id, ev, "touchesMatchingPhase:inView:", .{ touching, nil });
        const count = o.msg(usize, touches, "count", .{});
        const stamp = o.msg(f64, ev, "timestamp", .{});
        const time: u32 = @truncate(@as(u64, @intFromFloat(stamp * 1000)));
        if (begin) {
            w.tap = .{ .fingers = count, .start = time };
            return;
        }
        if (count != 0) return;
        const pt = o.msg(Point, w.window, "mouseLocationOutsideOfEventStream", .{});
        for (w.tap.finish(time)) |buttons| w.push(.{ .mouse = .{
            .x = @intFromFloat(@floor(pt.x)),
            .y = @as(i32, w.height) - 1 - @as(i32, @intFromFloat(@floor(pt.y))),
            .buttons = buttons,
            .time = time,
        } });
    }
    fn viewClass(o: Objc) !Id {
        const name = "Plan9ZigTouchView";
        const existing = o.class(name);
        if (existing != nil) return existing;
        var lib = try std.DynLib.open("/usr/lib/libobjc.A.dylib");
        const new = lib.lookup(*const fn (Id, Z, usize) callconv(.c) Id, "objc_allocateClassPair") orelse return error.NoRuntime;
        const add = lib.lookup(*const fn (Id, Id, @TypeOf(&receive), Z) callconv(.c) u8, "class_addMethod") orelse return error.NoRuntime;
        const register = lib.lookup(*const fn (Id) callconv(.c) void, "objc_registerClassPair") orelse return error.NoRuntime;
        const cls = new(o.class("NSImageView"), name, 0);
        if (cls == nil) return error.NoView;
        for ([_]Z{ "touchesBeganWithEvent:", "touchesMovedWithEvent:", "touchesEndedWithEvent:", "touchesCancelledWithEvent:" }) |name_of_method| {
            if (add(cls, o.selector(name_of_method), &receive, "v@:@") == 0) return error.NoView;
        }
        register(cls);
        return cls;
    }
};

fn bitmap(o: Objc, width: u16, height: u16, alpha: bool) !Id {
    const channels: isize = if (alpha) 4 else 3;
    const rgb = o.string("NSDeviceRGBColorSpace");
    defer o.release(rgb);
    const ctor: *const fn (Id, Id, Id, isize, isize, isize, isize, u8, u8, Id, isize, isize) callconv(.c) Id = @ptrCast(@alignCast(o.send));
    const rep = ctor(o.alloc("NSBitmapImageRep"), o.selector("initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:hasAlpha:isPlanar:colorSpaceName:bytesPerRow:bitsPerPixel:"), nil, width, height, 8, channels, @intFromBool(alpha), 0, rgb, @as(isize, width) * channels, channels * 8);
    if (rep == nil) return error.NoBitmap;
    return rep;
}
fn checkSize(w: *Cocoa) void {
    if (!w.resizable) return;
    const size = w.o.msg(Rect, w.view, "bounds", .{}).size;
    if (!(size.width >= 1 and size.width <= 8192 and size.height >= 1 and size.height <= 8192)) return;
    const width: u16 = @intFromFloat(size.width);
    const height: u16 = @intFromFloat(size.height);
    if (width == w.width and height == w.height) {
        w.pending_size = null;
        return;
    }
    if (w.pending_size == null) w.push(.ignored);
    w.pending_size = .{ .w = width, .h = height };
}
pub fn takeResize(w: *Cocoa) ?@import("xwindow.zig").Size {
    const size = w.pending_size orelse return null;
    w.pending_size = null;
    const pool = w.o.pool();
    defer w.o.drain(pool);
    const rep = bitmap(w.o, size.w, size.h, false) catch return null;
    w.o.release(w.rep);
    w.rep = rep;
    w.width = size.w;
    w.height = size.h;
    return size;
}
pub fn open(w: *Cocoa, title: Str, width: u16, height: u16) !void {
    return w.create(title, width, height, false);
}
pub fn create(w: *Cocoa, title: Str, width: u16, height: u16, resizable: bool) !void {
    return w.createAt(title, width, height, resizable, null);
}

// mac-screen.m accepts a top-left frame in points. Compute the bottom
// before clamping the frame to the visible area, just as attach does.
fn positionedFrame(p: @import("draw.zig").Point, size: Size, screen_height: f64, visible: Size) Rect {
    return .{
        .origin = .{ .x = @floatFromInt(p.x), .y = screen_height - (@as(f64, @floatFromInt(p.y)) + size.height) },
        .size = .{ .width = @min(size.width, visible.width), .height = @min(size.height, visible.height) },
    };
}

pub fn createAt(w: *Cocoa, title: Str, requested_width: u16, requested_height: u16, resizable: bool, origin: ?@import("draw.zig").Point) !void {
    if (runtime == null) runtime = try Objc.load();
    const o = runtime.?;
    const pool = o.pool();
    defer o.drain(pool);
    if (o.msg(u8, o.class("NSThread"), "isMainThread", .{}) == 0) return error.RequiresMainThread;
    const app = o.msg(Id, o.class("NSApplication"), "sharedApplication", .{});
    if (app == 0) return error.NoApplication;
    _ = o.msg(u8, app, "setActivationPolicy:", .{@as(isize, 0)});
    if (o.msg(u8, app, "isRunning", .{}) == 0) o.msg(void, app, "finishLaunching", .{});
    const style: usize = if (resizable) 15 else 7;
    var rect = Rect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(requested_width), .height = @floatFromInt(requested_height) } };
    if (origin) |p| {
        const screen = o.msg(Id, o.class("NSScreen"), "mainScreen", .{});
        if (screen == nil) return error.NoDisplay;
        const frame = positionedFrame(p, rect.size, o.msg(Rect, screen, "frame", .{}).size.height, o.msg(Rect, screen, "visibleFrame", .{}).size);
        rect = o.msg(Rect, o.class("NSWindow"), "contentRectForFrameRect:styleMask:", .{ frame, style });
        if (rect.size.width < 1 or rect.size.height < 1) return error.InvalidSize;
    }
    const width: u16 = @intFromFloat(rect.size.width);
    const height: u16 = @intFromFloat(rect.size.height);
    const window = o.msg(Id, o.alloc("NSWindow"), "initWithContentRect:styleMask:backing:defer:", .{ rect, style, @as(usize, 2), @as(u8, 0) });
    if (window == nil) return error.NoWindow;
    o.msg(void, window, "setReleasedWhenClosed:", .{@as(u8, 0)});
    errdefer o.release(window);
    rect.origin = .{ .x = 0, .y = 0 };
    const view = o.msg(Id, o.msg(Id, try Tap.viewClass(o), "alloc", .{}), "initWithFrame:", .{rect});
    if (view == nil) return error.NoView;
    defer o.release(view);
    o.msg(void, view, "setAllowedTouchTypes:", .{@as(usize, 3)});
    o.msg(void, window, "setContentView:", .{view});
    o.msg(void, window, "setAcceptsMouseMovedEvents:", .{@as(u8, 1)});
    const rep = try bitmap(o, width, height, false);
    errdefer o.release(rep);
    w.* = .{ .o = o, .app = app, .window = window, .view = view, .rep = rep, .width = width, .height = height, .resizable = resizable };
    try w.label(title);
    if (origin == null) o.msg(void, window, "center", .{});
    o.msg(void, window, "makeKeyAndOrderFront:", .{nil});
    o.msg(void, app, "activateIgnoringOtherApps:", .{@as(u8, 1)});
    w.push(.expose);
}
pub fn foreground(w: *Cocoa) !void {
    const pool = w.o.pool();
    defer w.o.drain(pool);
    w.o.msg(void, w.window, "makeKeyAndOrderFront:", .{nil});
    w.o.msg(void, w.app, "activateIgnoringOtherApps:", .{@as(u8, 1)});
}
pub fn close(w: *Cocoa) void {
    const pool = w.o.pool();
    defer w.o.drain(pool);
    w.o.msg(void, w.window, "close", .{});
    w.o.release(w.custom_cursor);
    w.o.release(w.rep);
    w.o.release(w.window);
}
const Cursor = @import("cursor.zig").Cursor2;

fn rgbaCursor(dst: [*]u8, stride: usize, c: Cursor) void {
    for (0..32) |y| for (0..32) |x| {
        const mask = @as(u8, 128) >> @intCast(x % 8);
        const byte = y * 4 + x / 8;
        const black = c.set[byte] & mask != 0;
        const white = c.clr[byte] & mask != 0;
        const pixel = dst[y * stride + 4 * x ..][0..4];
        @memset(pixel[0..3], if (white and !black) 255 else 0);
        pixel[3] = if (black or white) 255 else 0;
    };
}
pub fn warp(w: *Cocoa, p: @import("draw.zig").Point) void {
    if (p.x < 0 or p.y < 0 or p.x >= w.width or p.y >= w.height) return;
    w.warpPointer(p) catch {};
}
pub fn warpPointer(w: *Cocoa, p: @import("draw.zig").Point) !void {
    const move = w.o.warp_cursor orelse return;
    const pool = w.o.pool();
    defer w.o.drain(pool);
    const screens = w.o.msg(Id, w.o.class("NSScreen"), "screens", .{});
    const main = w.o.msg(Id, screens, "firstObject", .{});
    if (main == nil) return;
    // AppKit's origin is the bottom left of the menu-bar screen.
    // CoreGraphics uses the top left of that screen, including on Retina.
    const height = w.o.msg(Rect, main, "frame", .{}).size.height;
    const point = Point{ .x = @floatFromInt(p.x), .y = @as(f64, @floatFromInt(w.height)) - @as(f64, @floatFromInt(p.y)) };
    const absolute = w.o.msg(Point, w.window, "convertPointToScreen:", .{point});
    _ = move(.{ .x = absolute.x, .y = height - absolute.y });
}
pub fn setCursor(w: *Cocoa, shape: ?Cursor) !void {
    const o = w.o;
    const pool = o.pool();
    defer o.drain(pool);
    var next: Id = nil;
    if (shape) |c| {
        const rep = try bitmap(o, 32, 32, true);
        defer o.release(rep);
        const data = o.msg(?[*]u8, rep, "bitmapData", .{}) orelse return error.NoBitmap;
        const stride = o.msg(usize, rep, "bytesPerRow", .{});
        if (stride < 128) return error.NoBitmap;
        rgbaCursor(data, stride, c);
        const image = o.msg(Id, o.alloc("NSImage"), "initWithSize:", .{Size{ .width = 32, .height = 32 }});
        if (image == nil) return error.NoImage;
        defer o.release(image);
        o.msg(void, image, "addRepresentation:", .{rep});
        const hot = Point{ .x = @floatFromInt(std.math.clamp(0 -| c.offset.x, 0, 31)), .y = @floatFromInt(std.math.clamp(0 -| c.offset.y, 0, 31)) };
        next = o.msg(Id, o.alloc("NSCursor"), "initWithImage:hotSpot:", .{ image, hot });
        if (next == nil) return error.NoCursor;
    }
    const rect = Rect{ .origin = .{ .x = 0, .y = 0 }, .size = .{ .width = @floatFromInt(w.width), .height = @floatFromInt(w.height) } };
    o.msg(void, w.view, "discardCursorRects", .{});
    if (next != nil) o.msg(void, w.view, "addCursorRect:cursor:", .{ rect, next });
    o.msg(void, if (next != nil) next else o.msg(Id, o.class("NSCursor"), "arrowCursor", .{}), "set", .{});
    o.release(w.custom_cursor);
    w.custom_cursor = next;
}

test "cursor bitmap keeps transparent, black and white pixels separate" {
    var pixels: [32 * 132]u8 = undefined;
    var c: Cursor = std.mem.zeroes(Cursor);
    c.clr[4] = 0x60;
    c.set[4] = 0x20;
    rgbaCursor(&pixels, 132, c);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 255 }, pixels[132..144]);
}
pub fn label(w: *Cocoa, text: Str) !void {
    const pool = w.o.pool();
    defer w.o.drain(pool);
    const title = w.o.string(text);
    if (title == nil) return error.InvalidLabel;
    defer w.o.release(title);
    w.o.msg(void, w.window, "setTitle:", .{title});
}
fn rgb24(dst: []u8, src: Str) void {
    for (0..src.len / 4) |i| {
        dst[i * 3] = src[i * 4 + 2];
        dst[i * 3 + 1] = src[i * 4 + 1];
        dst[i * 3 + 2] = src[i * 4];
    }
}
pub fn present(w: *Cocoa, im: Image) !void {
    if (im.chan != @import("draw.zig").XRGB32 or im.stride != @as(usize, w.width) * 4 or im.data.len != im.stride * w.height) return error.WrongFrame;
    const o = w.o;
    const pool = o.pool();
    defer o.drain(pool);
    const data = o.msg(?[*]u8, w.rep, "bitmapData", .{}) orelse return error.NoBitmap;
    const row = o.msg(usize, w.rep, "bytesPerRow", .{});
    const rgb_width = @as(usize, w.width) * 3;
    if (row < rgb_width) return error.WrongFrame;
    for (0..w.height) |i| rgb24(data[row * i ..][0..rgb_width], im.data[im.stride * i ..][0..im.stride]);
    const size = Size{ .width = @floatFromInt(w.width), .height = @floatFromInt(w.height) };
    const image = o.msg(Id, o.alloc("NSImage"), "initWithSize:", .{size});
    if (image == nil) return error.NoImage;
    defer o.release(image);
    o.msg(void, image, "addRepresentation:", .{w.rep});
    o.msg(void, w.view, "setImage:", .{image});
    o.msg(void, w.view, "display", .{});
}
fn push(w: *Cocoa, e: Event) void {
    if (w.count == w.queue.len) return;
    w.queue[(w.head + w.count) % w.queue.len] = e;
    w.count += 1;
}
fn key(r: u32) u32 {
    return switch (r) {
        13 => 10,
        127 => 8,
        0xf700 => 0xf00e,
        0xf701 => 0x80,
        0xf702 => 0xf011,
        0xf703 => 0xf012,
        0xf704...0xf70f => r - 0xf704 + 0xf001,
        0xf727 => 0xf014,
        0xf728 => 127,
        0xf729 => 0xf00d,
        0xf72b => 0xf018,
        0xf72c => 0xf00f,
        0xf72d => 0xf013,
        else => r,
    };
}
fn keys(w: *Cocoa, text: Str, command: bool, shift: bool) void {
    var rest = text;
    while (@import("utf.zig").decode(rest)) |r| {
        if (command) {
            if (r.value == 'q' or r.value == 'w') w.closed = true;
            if (w.editor_keys and (r.value == 'z' or r.value == 'Z')) {
                const undo_key: u32 = if (shift or r.value == 'Z') 'Z' else 'z';
                w.push(.{ .key = @import("keyboard.zig").Kcmd + undo_key });
            }
            if (w.resizable and (r.value == 'c' or r.value == 'v' or r.value == 'x')) w.push(.{ .key = 0xf100 + @as(u32, r.value) });
            return;
        }
        w.push(.{ .key = key(r.value) });
        rest = rest[r.width..];
    }
}
fn mouse(w: *Cocoa, kind: usize, pt: Point, time: u32, delta: f64) bool {
    const x: i32 = @intFromFloat(@floor(pt.x));
    const y = @as(i32, w.height) - 1 - @as(i32, @intFromFloat(@floor(pt.y)));
    if (w.buttons == 0 and (x < 0 or y < 0 or x >= w.width or y >= w.height)) return false;
    switch (kind) {
        1 => w.buttons |= 1,
        2 => w.buttons &= ~@as(u32, 1),
        3 => w.buttons |= 4,
        4 => w.buttons &= ~@as(u32, 4),
        25 => w.buttons |= 2,
        26 => w.buttons &= ~@as(u32, 2),
        22 => if (delta != 0) {
            const wheel: u32 = if (delta > 0) 8 else 16;
            w.push(.{ .mouse = .{ .x = x, .y = y, .time = time, .buttons = w.mappedButtons() | wheel } });
        },
        else => {},
    }
    var m = Mouse{ .x = x, .y = y, .time = time, .buttons = w.mappedButtons(), .primary = w.primary, .shift = w.shift };
    if (w.editor_keys) {
        // mac-screen.m getmouse remaps only a solitary left button.
        if (m.buttons == 1) {
            m.buttons = w.primary;
            m.abort_compose = w.primary == 2;
        }
        m.primary = 1;
    }
    w.push(.{ .mouse = m });
    return true;
}
const shift_flag = 1 << 17;
const control_flag = 1 << 18;
const option_flag = 1 << 19;
const command_flag = 1 << 20;

fn editorFlags(w: *Cocoa, flags: usize, pressed: usize, pt: Point, time: u32) void {
    const added = flags & ~w.editor_flags;
    w.editor_flags = flags;
    // NSEvent numbers the right button before the middle button.
    w.buttons = @intCast((pressed & 1) | ((pressed & 4) >> 1) | ((pressed & 2) << 1));
    const physical = w.mappedButtons();
    if (physical == 0) {
        if (added & option_flag != 0) w.push(.{ .key = @import("keyboard.zig").Kalt });
        return;
    }
    // flagsChanged adds only a newly pressed modifier to this event.
    // Releases still send the current physical buttons, even on a chord.
    const extra: u32 = if (added & command_flag != 0) 4 else if (added & option_flag != 0) 2 else if (added & control_flag != 0) 1 else 0;
    w.push(.{ .mouse = .{
        .x = @intFromFloat(@floor(pt.x)),
        .y = @as(i32, w.height) - 1 - @as(i32, @intFromFloat(@floor(pt.y))),
        .time = time,
        .buttons = physical | extra,
        .shift = flags & shift_flag != 0,
    } });
}

fn dispatch(w: *Cocoa, e: Id) void {
    const o = w.o;
    const kind = o.msg(usize, e, "type", .{});
    if (o.msg(Id, e, "window", .{}) == w.window) switch (kind) {
        12 => if (w.editor_keys) { // NSEventTypeFlagsChanged
            const flags = o.msg(usize, e, "modifierFlags", .{});
            const pressed = o.msg(usize, o.class("NSEvent"), "pressedMouseButtons", .{});
            const point = o.msg(Point, w.window, "mouseLocationOutsideOfEventStream", .{});
            const stamp = o.msg(f64, e, "timestamp", .{});
            w.editorFlags(flags, pressed, point, @truncate(@as(u64, @intFromFloat(stamp * 1000))));
        },
        10 => {
            const chars = o.msg(Id, e, "characters", .{});
            const text = o.msg(?[*:0]const u8, chars, "UTF8String", .{}) orelse return;
            const flags = o.msg(usize, e, "modifierFlags", .{});
            w.keys(std.mem.span(text), flags & (1 << 20) != 0, flags & (1 << 17) != 0);
            return;
        },
        1...7, 22, 25...27 => {
            // OtherMouse includes physical side buttons. Plan 9 uses
            // their bit positions for wheel events, so discard them.
            if (kind >= 25 and o.msg(isize, e, "buttonNumber", .{}) != 2) return;
            const flags = o.msg(usize, e, "modifierFlags", .{});
            w.shift = flags & (1 << 17) != 0;
            if (kind == 1 or w.editor_keys) {
                w.primary = if (flags & option_flag != 0) 2 else if (flags & command_flag != 0) 4 else 1;
            }
            const point = o.msg(Point, e, "locationInWindow", .{});
            const stamp = o.msg(f64, e, "timestamp", .{});
            const time: u32 = @truncate(@as(u64, @intFromFloat(stamp * 1000)));
            if (w.mouse(kind, point, time, if (kind == 22) o.msg(f64, e, "scrollingDeltaY", .{}) else 0)) return;
        },
        else => {},
    };
    const previous_target = Tap.target;
    Tap.target = w;
    defer Tap.target = previous_target;
    o.msg(void, w.app, "sendEvent:", .{e});
}
pub fn waitEvent(w: *Cocoa, ms: i32) !bool {
    if (w.closed or w.count != 0) return true;
    const o = w.o;
    const pool = o.pool();
    defer o.drain(pool);
    const date = o.class("NSDate");
    const deadline = if (ms < 0) o.msg(Id, date, "distantFuture", .{}) else o.msg(Id, date, "dateWithTimeIntervalSinceNow:", .{@as(f64, @floatFromInt(ms)) / 1000});
    while (!w.closed and w.count == 0) {
        const e = o.msg(Id, w.app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(usize, std.math.maxInt(usize)), deadline, o.mode, @as(u8, 1) });
        if (e == nil) {
            if (o.msg(u8, w.window, "isVisible", .{}) == 0 and o.msg(u8, w.window, "isMiniaturized", .{}) == 0) w.closed = true;
            break;
        }
        w.dispatch(e);
        w.checkSize();
        o.msg(void, w.app, "updateWindows", .{});
        if (o.msg(u8, w.window, "isVisible", .{}) == 0 and o.msg(u8, w.window, "isMiniaturized", .{}) == 0) w.closed = true;
    }
    return w.closed or w.count != 0;
}
pub fn ready(w: *Cocoa, buffered: bool) !bool {
    var fds = [_]std.posix.pollfd{.{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 }};
    while (true) {
        if (try w.waitEvent(0)) return true;
        if (buffered or try std.posix.poll(&fds, 0) != 0) return false;
        if (try w.waitEvent(10)) return true;
    }
}
pub fn event(w: *Cocoa) !Event {
    while (!try w.waitEvent(-1)) {}
    if (w.closed) return .close;
    const e = w.queue[w.head];
    w.count -= 1;
    w.head = (w.head + 1) % w.queue.len;
    return e;
}
test "Cocoa mousebuttonmap and stationary three and four finger taps" {
    const t = std.testing;
    var w = Cocoa{ .o = undefined, .window = 0, .app = 0, .view = 0, .rep = 0, .width = 120, .height = 48 };
    for ([_]Str{ "123", "321", "002", "1a1" }, [_][8]u32{
        .{ 0, 1, 2, 3, 4, 5, 6, 7 }, .{ 0, 4, 2, 6, 1, 5, 3, 7 }, .{ 0, 0, 0, 0, 2, 2, 2, 2 }, .{ 0, 1, 2, 3, 1, 1, 3, 3 },
    }) |map, expected| {
        w.mapButtons(map);
        for (expected, 0..) |want, i| {
            w.buttons = @intCast(i);
            try t.expectEqual(want, w.mappedButtons());
        }
    }
    var tap = Tap{ .fingers = 3, .start = 1 };
    try t.expectEqualSlices(u8, &.{ 2, 0 }, tap.finish(250));
    try t.expectEqual(0, tap.finish(250).len);
    tap.fingers = 4;
    try t.expectEqualSlices(u8, &.{ 2, 1, 0 }, tap.finish(250));
    tap.fingers = 3;
    try t.expectEqual(0, tap.finish(251).len);
}

test "Cocoa top-down RGB, Unicode, function keys, buttons and scrolling" {
    const t = std.testing;
    var bytes: [6]u8 = undefined;
    rgb24(&bytes, &.{ 0, 0, 255, 0, 255, 0, 0, 0 });
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 0, 255 }, &bytes);
    var w = Cocoa{ .o = undefined, .window = 0, .app = 0, .view = 0, .rep = 0, .width = 120, .height = 48 };
    w.keys("λ\r\u{f702}", false, false);
    try t.expectEqual('λ', w.queue[0].key);
    try t.expectEqual(10, w.queue[1].key);
    try t.expectEqual(0xf011, w.queue[2].key);
    try t.expect(!w.mouse(1, .{ .x = 4, .y = 52 }, 1, 0));
    try t.expect(w.mouse(25, .{ .x = 4, .y = 40 }, 1, 0));
    try t.expectEqual(Mouse{ .x = 4, .y = 7, .time = 1, .buttons = 2 }, w.queue[3].mouse);
    try t.expect(w.mouse(26, .{ .x = 4, .y = 40 }, 2, 0));
    try t.expect(w.mouse(22, .{ .x = 5, .y = 40 }, 3, -1));
    try t.expectEqual(16, w.queue[5].mouse.buttons);
    try t.expectEqual(0, w.queue[6].mouse.buttons);
    w.editor_keys = true;
    w.keys("z", true, false);
    w.keys("z", true, true);
    try t.expectEqual(0xf17a, w.queue[7].key);
    try t.expectEqual(0xf15a, w.queue[8].key);
}

pub fn verifyPixels(w: *Cocoa, x: usize, y: usize, expected: *const [3]u8) !void {
    const data = w.o.msg(?[*]u8, w.rep, "bitmapData", .{}) orelse return error.NoBitmap;
    const row = w.o.msg(usize, w.rep, "bytesPerRow", .{});
    try std.testing.expectEqualSlices(u8, expected, data[row * y + x * 3 ..][0..3]);
}
pub fn requestResize(w: *Cocoa, width: u16, height: u16) !void {
    const pool = w.o.pool();
    defer w.o.drain(pool);
    w.o.msg(void, w.window, "setContentSize:", .{Size{ .width = @floatFromInt(width), .height = @floatFromInt(height) }});
    w.checkSize();
}
pub fn verifyFrame(w: *Cocoa, expected: @import("draw.zig").Rectangle) !void {
    const pool = w.o.pool();
    defer w.o.drain(pool);
    const screen = w.o.msg(Id, w.o.class("NSScreen"), "mainScreen", .{});
    const height = w.o.msg(Rect, screen, "frame", .{}).size.height;
    const frame = w.o.msg(Rect, w.window, "frame", .{});
    const left: i32 = @intFromFloat(frame.origin.x);
    const top: i32 = @intFromFloat(height - frame.origin.y - frame.size.height);
    const draw = @import("draw.zig");
    try std.testing.expectEqual(expected.min, draw.Pt(left, top));
    try std.testing.expectEqual(@as(f64, @floatFromInt(draw.Dx(expected))), frame.size.width);
    try std.testing.expectEqual(@as(f64, @floatFromInt(draw.Dy(expected))), frame.size.height);
}
pub fn verifyResize(w: *Cocoa, width: u16, height: u16) !void {
    try w.requestResize(width, height);
    const actual = w.takeResize() orelse return error.NoResize;
    try std.testing.expectEqual(width, actual.w);
    try std.testing.expectEqual(height, actual.h);
}
pub fn requestClose(w: *Cocoa) void {
    const pool = w.o.pool();
    defer w.o.drain(pool);
    w.o.msg(void, w.window, "performClose:", .{nil});
}

// Finder and Launch Services deliver the initial set of files and URLs to
// the application delegate as part of launching a document-based application.
const Documents = struct {
    a: std.mem.Allocator,
    paths: std.ArrayList([:0]const u8) = .empty,
    failure: ?anyerror = null,
    var active: ?*Documents = null;
    fn receive(_: Id, _: Id, _: Id, urls: Id) callconv(.c) void {
        const d = active orelse return;
        d.append(urls) catch |err| {
            d.failure = err;
        };
    }
    fn append(d: *Documents, urls: Id) !void {
        const o = runtime.?;
        const count = o.msg(usize, urls, "count", .{});
        for (0..count) |i| {
            const url = o.msg(Id, urls, "objectAtIndex:", .{i});
            const file = o.msg(u8, url, "isFileURL", .{}) != 0;
            const value = o.msg(Id, url, if (file) "path" else "absoluteString", .{});
            const buf = o.msg(?[*:0]const u8, value, "UTF8String", .{}) orelse continue;
            var path: Str = std.mem.span(buf);
            if (!file) {
                if (!std.ascii.startsWithIgnoreCase(path, "plumb:")) continue;
                path = path[6..];
            }
            if (path.len != 0) try d.paths.append(d.a, try d.a.dupeSentinel(u8, path, 0));
        }
    }
    fn delegateClass(o: Objc) !Id {
        const name = "Plan9ZigDocuments";
        const existing = o.class(name);
        if (existing != nil) return existing;
        var lib = try std.DynLib.open("/usr/lib/libobjc.A.dylib");
        const new = lib.lookup(*const fn (Id, Z, usize) callconv(.c) Id, "objc_allocateClassPair") orelse return error.NoRuntime;
        const add = lib.lookup(*const fn (Id, Id, @TypeOf(&receive), Z) callconv(.c) u8, "class_addMethod") orelse return error.NoRuntime;
        const register = lib.lookup(*const fn (Id) callconv(.c) void, "objc_registerClassPair") orelse return error.NoRuntime;
        const cls = new(o.class("NSObject"), name, 0);
        if (cls == nil or add(cls, o.selector("application:openURLs:"), &receive, "v@:@@") == 0) return error.NoDelegate;
        register(cls);
        return cls;
    }
};
pub fn documents(a: std.mem.Allocator) ![]const [:0]const u8 {
    if (runtime == null) runtime = try Objc.load();
    const o = runtime.?;
    const pool = o.pool();
    defer o.drain(pool);
    var context = Documents{ .a = a };
    Documents.active = &context;
    defer Documents.active = null;
    const app = o.msg(Id, o.class("NSApplication"), "sharedApplication", .{});
    const delegate = o.msg(Id, try Documents.delegateClass(o), "new", .{});
    if (delegate == nil) return error.NoDelegate;
    defer o.release(delegate);
    o.msg(void, app, "setDelegate:", .{delegate});
    defer o.msg(void, app, "setDelegate:", .{nil});
    o.msg(void, app, "finishLaunching", .{});
    const deadline = o.msg(Id, o.class("NSDate"), "dateWithTimeIntervalSinceNow:", .{@as(f64, 3)});
    while (context.paths.items.len == 0 and context.failure == null) {
        const e = o.msg(Id, app, "nextEventMatchingMask:untilDate:inMode:dequeue:", .{ @as(usize, std.math.maxInt(usize)), deadline, o.mode, @as(u8, 1) });
        if (e == nil) break;
        o.msg(void, app, "sendEvent:", .{e});
    }
    if (context.failure) |err| return err;
    return context.paths.items;
}

/// Plain UTF-8 text for devdraw's snarf requests and XQuartz integration.
/// Tests use a private pasteboard and leave the user's clipboard alone.
pub const Pasteboard = struct {
    o: Objc,
    board: Id,
    private: bool,
    pub fn init(private: bool) !Pasteboard {
        if (runtime == null) runtime = try Objc.load();
        const o = runtime.?;
        const pool = o.pool();
        defer o.drain(pool);
        const board = o.msg(Id, o.class("NSPasteboard"), if (private) "pasteboardWithUniqueName" else "generalPasteboard", .{});
        if (board == nil) return error.NoPasteboard;
        return .{ .o = o, .board = o.msg(Id, board, "retain", .{}), .private = private };
    }
    pub fn deinit(p: Pasteboard) void {
        const pool = p.o.pool();
        defer p.o.drain(pool);
        if (p.private) p.o.msg(void, p.board, "releaseGlobally", .{});
        p.o.release(p.board);
    }
    pub fn read(p: Pasteboard, a: std.mem.Allocator, bytes: *std.ArrayList(u8)) !void {
        const o = p.o;
        const pool = o.pool();
        defer o.drain(pool);
        const ty = o.string("public.utf8-plain-text");
        defer o.release(ty);
        const value = o.msg(Id, p.board, "stringForType:", .{ty});
        bytes.clearRetainingCapacity();
        if (value == nil) return;
        const n = o.msg(usize, value, "lengthOfBytesUsingEncoding:", .{@as(usize, 4)});
        if (n > 16 * 1024 * 1024) return error.TextTooLarge;
        const text = o.msg(?[*]const u8, value, "UTF8String", .{}) orelse return error.InvalidText;
        try bytes.appendSlice(a, text[0..n]);
    }
    pub fn write(p: Pasteboard, bytes: Str) !void {
        const o = p.o;
        const pool = o.pool();
        defer o.drain(pool);
        const ty = o.string("public.utf8-plain-text");
        defer o.release(ty);
        const value = o.string(bytes);
        if (value == nil) return error.InvalidText;
        defer o.release(value);
        _ = o.msg(isize, p.board, "clearContents", .{});
        if (o.msg(u8, p.board, "setString:forType:", .{ value, ty }) == 0) return error.PasteboardWrite;
    }
};

test "Acme Cocoa flagsChanged chords use only newly pressed modifiers and reveal held buttons" {
    const t = std.testing;
    var w = Cocoa{ .o = undefined, .window = 0, .app = 0, .view = 0, .rep = 0, .width = 120, .height = 48, .editor_keys = true };
    const p = Point{ .x = 12, .y = 31 };
    w.editorFlags(option_flag, 0, p, 1);
    try t.expectEqual(@import("keyboard.zig").Kalt, w.queue[0].key);
    w.editorFlags(option_flag, 0, p, 2);
    w.editorFlags(0, 0, p, 3);
    try t.expectEqual(1, w.count);
    const Packet = struct { raw: usize, flags: usize, expected: u32 };
    const packets = [_]Packet{
        .{ .raw = 3, .flags = option_flag, .expected = 7 },
        .{ .raw = 3, .flags = 0, .expected = 5 },
        .{ .raw = 5, .flags = command_flag, .expected = 7 },
        .{ .raw = 5, .flags = 0, .expected = 3 },
        .{ .raw = 2, .flags = control_flag, .expected = 5 },
        .{ .raw = 2, .flags = control_flag | shift_flag, .expected = 128 },
        .{ .raw = 2, .flags = 0, .expected = 4 },
        .{ .raw = 1, .flags = control_flag | option_flag | command_flag, .expected = 5 },
        .{ .raw = 1, .flags = control_flag | option_flag, .expected = 1 },
        .{ .raw = 1, .flags = 0, .expected = 1 },
    };
    for (packets, 1..) |packet, i| {
        w.editorFlags(packet.flags, packet.raw, p, @intCast(i + 3));
        try t.expectEqual(i + 1, w.count);
        const m = w.queue[i].mouse;
        try t.expectEqual(packet.expected, if (m.shift) m.buttons << 5 else m.buttons);
        try t.expectEqual(12, m.x);
        try t.expectEqual(16, m.y);
    }
    w.mapButtons("132");
    w.editorFlags(command_flag, 2, p, 15);
    try t.expectEqual(6, w.queue[11].mouse.buttons);
}

test "Acme Cocoa Option-click aborts compose only on solitary button one" {
    const t = std.testing;
    var w = Cocoa{ .o = undefined, .window = 0, .app = 0, .view = 0, .rep = 0, .width = 120, .height = 48, .editor_keys = true };
    const p = Point{ .x = 12, .y = 31 };
    w.editorFlags(option_flag, 0, p, 1);
    w.primary = 2;
    try t.expect(w.mouse(1, p, 2, 0));
    try t.expectEqual(2, w.queue[1].mouse.buttons);
    try t.expect(w.queue[1].mouse.abort_compose);
    try t.expect(w.mouse(3, p, 3, 0));
    try t.expectEqual(5, w.queue[2].mouse.buttons);
    try t.expect(!w.queue[2].mouse.abort_compose);
}

test "positioned frame uses screen height before clamping to the visible area" {
    const visible = Size{ .width = 1280, .height = 750 };
    const p = @import("draw.zig").Pt(20, 30);
    const frame = positionedFrame(p, .{ .width = 320, .height = 240 }, 800, visible);
    try std.testing.expectEqual(Point{ .x = 20, .y = 530 }, frame.origin);
    try std.testing.expectEqual(Size{ .width = 320, .height = 240 }, frame.size);
    const large = positionedFrame(p, .{ .width = 1300, .height = 780 }, 800, visible);
    try std.testing.expectEqual(Point{ .x = 20, .y = -10 }, large.origin);
    try std.testing.expectEqual(visible, large.size);
}
