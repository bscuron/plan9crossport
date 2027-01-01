// Local X11 core protocol. Keep the framebuffer in Plan 9 x8r8g8b8 format
// and send whole rows in PutImage requests bounded by the server's limit.
const std = @import("std");
const Io = std.Io;
const keyboard = @import("keyboard.zig");
const Image = @import("memdraw.zig").Image;
const Str = []const u8;
const Window = @This();
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;

io: Io,
stream: Io.net.Stream,
rb: [8192]u8,
wb: [8192]u8,
input: Io.net.Stream.Reader,
output: Io.net.Stream.Writer,
id: u32,
root: u32,
bitmap_msb: bool,
screen_count: u8,
root_width: u16,
root_height: u16,
hold_atom: u32,
locale_atom: u32,
limit: usize,
big_words: u32,
min_keycode: u8 = 8,
max_keycode: u8 = 255,
keys: [256][6]u32,
level3: u16,
num_lock: u16,
editor_keys: bool,
devdraw: ?DevdrawMouse,
editor_buttons: @import("editorbuttons.zig").Buttons(Mouse),
alt_down: bool,
focus_lost: bool,
width: u16,
height: u16,
pending_size: ?Size,
fullscreen: bool,
restore: struct { x: i32 = 0, y: i32 = 0, width: u16, height: u16 },
pub const Size = struct { w: u16, h: u16 };

/// A client can opt into resize by consuming the pending geometry before
/// allocating the next framebuffer. Fixed-size viewers retain their old stride.
pub fn takeResize(w: *Window) ?Size {
    const size = w.pending_size orelse return null;
    w.pending_size = null;
    w.width = size.w;
    w.height = size.h;
    return size;
}
fn u16le(s: Str) u16 {
    return std.mem.readInt(u16, s[0..2], .little);
}
fn u32le(s: Str) u32 {
    return std.mem.readInt(u32, s[0..4], .little);
}
fn pad(n: usize) usize {
    return (4 - n % 4) % 4;
}
fn field(r: *Io.Reader) !Str {
    return r.take(try r.takeInt(u16, .big));
}
fn authorization(io: Io, a: Alloc, env: *const Env, display: Str) !Str {
    const path = env.get("XAUTHORITY") orelse try std.fs.path.join(a, &.{ env.get("HOME") orelse return "", ".Xauthority" });
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch return "";
    defer @memset(bytes, 0);
    var r = Io.Reader.fixed(bytes);
    while (r.bufferedLen() > 0) {
        const family = try r.takeInt(u16, .big);
        _ = try field(&r);
        const number = try field(&r);
        const method = try field(&r);
        const value = try field(&r);
        if ((family == 256 or family == 65535) and std.mem.eql(u8, number, display) and std.mem.eql(u8, method, "MIT-MAGIC-COOKIE-1") and value.len == 16) return a.dupe(u8, value);
    }
    return "";
}
pub fn open(w: *Window, io: Io, gpa: Alloc, env: *const Env, title: Str, width: u16, height: u16) !void {
    return w.create(io, gpa, env, title, width, height, true, null, null);
}
pub const openResizable = open;
pub const Placement = struct {
    x: i32 = 0,
    y: i32 = 0,
    mode: enum { automatic, geometry, explicit } = .automatic,
};
pub fn openDevdraw(w: *Window, io: Io, gpa: Alloc, env: *const Env, title: Str, width: u16, height: u16, placement: Placement) !void {
    return w.create(io, gpa, env, title, width, height, true, null, placement);
}
pub fn openHidden(w: *Window, io: Io, gpa: Alloc, env: *const Env) !void {
    return w.create(io, gpa, env, "", 1, 1, false, null, null);
}
pub fn openScreen(w: *Window, io: Io, gpa: Alloc, env: *const Env, screen: u8) !void {
    return w.create(io, gpa, env, "", 1, 1, false, screen, null);
}
fn create(w: *Window, io: Io, gpa: Alloc, env: *const Env, title: Str, width: u16, height: u16, visible: bool, requested: ?u8, placement: ?Placement) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const display = env.get("DISPLAY") orelse return error.NoDisplay;
    if (!std.mem.startsWith(u8, display, ":")) return error.NotLocal;
    const number = std.mem.sliceTo(display[1..], '.');
    const n = try std.fmt.parseInt(u16, number, 10);
    const addr = try Io.net.UnixAddress.init(try std.fmt.allocPrint(a, "/tmp/.X11-unix/X{d}", .{n}));
    w.io = io;
    w.editor_keys = false;
    w.editor_buttons = .{};
    w.devdraw = null;
    w.alt_down = false;
    w.stream = try addr.connect(io);
    errdefer w.close();
    w.input = w.stream.reader(io, &w.rb);
    w.output = w.stream.writer(io, &w.wb);
    w.fullscreen = false;
    w.restore = .{ .width = width, .height = height };
    w.width = width;
    w.height = height;
    w.pending_size = null;
    const r = &w.input.interface;
    const out = &w.output.interface;
    {
        const auth = try authorization(io, a, env, number);
        defer if (auth.len != 0) {
            @memset(@constCast(auth), 0);
        };
        const name: Str = if (auth.len == 0) "" else "MIT-MAGIC-COOKIE-1";
        try out.writeAll(&.{ 'l', 0, 11, 0, 0, 0, @intCast(name.len), 0, @intCast(auth.len), 0, 0, 0 });
        try out.writeAll(name);
        try out.splatByteAll(0, pad(name.len));
        try out.writeAll(auth);
        try out.flush();
        @memset(&w.wb, 0);
    }
    const header = try r.take(8);
    if (header[0] != 1) return error.DisplayRejected;
    const setup = try a.alloc(u8, @as(usize, u16le(header[6..])) * 4);
    try r.readSliceAll(setup);
    if (setup.len < 32 or setup[20] == 0 or setup[22] != 0) return error.UnsupportedDisplay;
    const vendor: usize = u16le(setup[16..]);
    const formats = 32 + vendor + pad(vendor);
    const root_at = formats + @as(usize, setup[21]) * 8;
    if (root_at + 40 > setup.len) return error.InvalidDisplay;
    w.screen_count = setup[20];
    const screen = requested orelse if (display.len > number.len + 1)
        std.fmt.parseInt(u8, display[number.len + 2 ..], 10) catch return error.InvalidDisplay
    else
        0;
    if (screen >= setup[20]) return error.NoScreen;
    var root = setup[root_at..];
    for (0..screen) |_| {
        var len: usize = 40;
        for (0..root[39]) |_| {
            if (len + 8 > root.len) return error.InvalidDisplay;
            len += 8 + @as(usize, u16le(root[len + 2 ..])) * 24;
        }
        if (len + 40 > root.len) return error.InvalidDisplay;
        root = root[len..];
    }
    w.bitmap_msb = setup[23] == 1;
    w.min_keycode = setup[26];
    w.max_keycode = setup[27];
    if (w.min_keycode == 0 or w.min_keycode > w.max_keycode) return error.InvalidKeyboard;
    w.root = u32le(root);
    w.root_width = u16le(root[20..]);
    w.root_height = u16le(root[22..]);
    if (root[38] != 24) return error.UnsupportedDepth;
    var i = formats;
    while (i < root_at) : (i += 8) {
        if (setup[i] == 24 and setup[i + 1] == 32) break;
    } else return error.UnsupportedFormat;
    w.id = u32le(setup[4..]);
    w.limit = @as(usize, u16le(setup[18..])) * 4;
    w.big_words = 0;
    if (w.limit < 24 + @as(usize, width) * 4) return error.TooWide;
    if (!visible) {
        // Selection ownership needs a drawable but no mapped window,
        // keyboard translation table or graphics context.
        try w.request(1, 0, &.{ w.id, u32le(root), 0, 0x10001, 1 << 16, 0, 0 }, "");
        try out.flush();
        return;
    }
    const first = setup[26];
    const last = setup[27];
    if (first == 0 or first > last) return error.InvalidKeyboard;
    @memset(&w.keys, @splat(0));
    try out.writeAll(&.{ 101, 0, 2, 0, first, last - first + 1, 0, 0 });
    try out.flush();
    const mapping = try r.take(32);
    const per = mapping[1];
    if (mapping[0] != 1 or per == 0 or u32le(mapping[4..]) != @as(usize, per) * (last - first + 1)) return error.InvalidKeyboard;
    for (w.keys[first .. @as(usize, last) + 1]) |*pair| {
        for (0..per) |j| {
            const sym = try r.takeInt(u32, .little);
            if (j < pair.len) pair[j] = sym;
        }
    }
    // Modifier assignments vary between X servers and keyboard layouts.
    // Resolve Num Lock and the level-three selector before mapping the window.
    try w.request(119, 0, &.{}, "");
    try out.flush();
    const modifiers = try r.take(32);
    const slots = modifiers[1];
    if (modifiers[0] != 1 or u32le(modifiers[4..]) != 2 * @as(u32, slots)) return error.InvalidKeyboard;
    w.level3 = 0;
    w.num_lock = 0;
    for (0..8) |index| {
        const mask = @as(u16, 1) << @intCast(index);
        for (try r.take(slots)) |code| switch (w.keys[code][0]) {
            0xfe03, 0xff7e => w.level3 |= mask,
            0xff7f => w.num_lock |= mask,
            else => {},
        };
    }
    // Resolve property atoms before selecting events, while a synchronous
    // reply cannot consume pending mouse or keyboard input.
    const query = @import("xclient.zig").Query{ .w = w, .a = a };
    w.hold_atom = if (std.mem.eql(u8, title, "9term")) try query.intern("_9WM_HOLD_MODE") else 0;
    w.locale_atom = if (placement != null) try query.intern("WM_LOCALE_NAME") else 0;
    const protocols = if (placement != null) .{
        .property = try query.intern("WM_PROTOCOLS"),
        .take = try query.intern("WM_TAKE_FOCUS"),
        .lose = try query.intern("_9WM_LOSE_FOCUS"),
    } else null;
    // Copy the root visual, select key, button, motion, expose and structure events.
    const position = if (placement) |p| (@as(u32, @bitCast(p.x)) & 0xffff) | (@as(u32, @bitCast(p.y)) << 16) else 0;
    try w.request(1, 0, &.{ w.id, u32le(root), position, @as(u32, width) | (@as(u32, height) << 16), 1 << 16, 0, 1 << 11, 0x2804d }, "");
    try w.request(55, 0, &.{ w.id + 1, w.id, 0 }, "");
    // devdraw uses the initial label as argv[0] and both parts of
    // WM_CLASS. Later title changes leave these properties untouched.
    const name = if (placement != null) title else std.mem.sliceTo(title[0..@min(title.len, 1024)], 0);
    const class = try std.mem.concat(a, u8, &.{ name, "\x00", name, "\x00" });
    try w.stringProperty(34, class[0 .. name.len + 1]);
    try w.stringProperty(67, class);
    try w.label(title);
    if (placement) |p| {
        // xattach only sets USPosition for a complete geometry resource.
        var hints: [18]u32 = @splat(0);
        hints[0] = 1 << 5; // PMaxSize
        if (p.mode == .automatic) {
            hints[0] |= 1 << 3; // PSize
        } else {
            hints[0] |= 2; // USSize
            hints[3] = width;
            hints[4] = height;
            if (p.mode == .geometry) {
                hints[0] |= 1; // USPosition
                hints[1] = @bitCast(p.x);
                hints[2] = @bitCast(p.y);
            }
        }
        hints[7] = w.root_width;
        hints[8] = w.root_height;
        try w.request(18, 0, &([_]u32{ w.id, 40, 41, 32, hints.len } ++ hints), "");
    }
    if (protocols) |atoms| {
        // WM_HINTS: InputHint | StateHint, accepts input, NormalState.
        try w.request(18, 0, &.{ w.id, 35, 35, 32, 9, 3, 1, 1, 0, 0, 0, 0, 0, 0 }, "");
        try w.request(18, 0, &.{ w.id, atoms.property, 4, 32, 2, atoms.take, atoms.lose }, "");
    }
    try w.request(8, 0, &.{w.id}, "");
    try out.flush();
}
pub fn enableDevdrawKeys(w: *Window) !void {
    try w.enableEditorKeys();
    w.devdraw = .{};
    try w.setCursor(null);
}
pub fn enableEditorKeys(w: *Window) !void {
    // Include KeyRelease for an Alt tap, and FocusChange to disarm Alt
    // when a window manager intercepts an Alt-Tab sequence.
    try w.request(2, 0, &.{ w.id, 1 << 11, 0x2804d | 2 | 1 << 21 }, "");
    try w.output.interface.flush();
    w.editor_keys = true;
}
pub fn close(w: *Window) void {
    w.stream.close(w.io);
}
// Negotiate before claiming a selection, while this connection has no
// queued events. The extension length includes its extra 32-bit word.
pub fn enableBigRequests(w: *Window, a: Alloc) !void {
    const q = @import("xclient.zig").Query{ .w = w, .a = a };
    const name = "BIG-REQUESTS";
    const ext = try q.ask(98, &.{name.len}, name);
    defer a.free(ext.data);
    if (ext.msg[8] == 0) return;
    const enabled = try q.ask(ext.msg[9], &.{}, "");
    defer a.free(enabled.data);
    w.big_words = u32le(enabled.msg[8..]);
}
pub fn request(w: *Window, op: u8, aux: u8, words: []const u32, data: Str) !void {
    const out = &w.output.interface;
    const len = 1 + words.len + (data.len + 3) / 4;
    const extended = len > w.limit / 4;
    if (extended and len + 1 > w.big_words) return error.LargeRequest;
    try out.writeAll(&.{ op, aux });
    try out.writeInt(u16, if (extended) 0 else @intCast(len), .little);
    if (extended) try out.writeInt(u32, @intCast(len + 1), .little);
    for (words) |word| try out.writeInt(u32, word, .little);
    try out.writeAll(data);
    try out.splatByteAll(0, pad(data.len));
}
pub fn warp(w: *Window, p: @import("draw.zig").Point) void {
    if (p.x < 0 or p.y < 0 or p.x >= w.width or p.y >= w.height) return;
    w.warpPointer(p) catch {};
}
// Tmoveto allows points outside the window. XWarpPointer encodes the
// destination as two signed 16-bit coordinates relative to the window.
pub fn warpPointer(w: *Window, p: @import("draw.zig").Point) !void {
    try w.request(41, 0, &.{ 0, w.id, 0, 0, packedPoint(p) }, "");
    try w.output.interface.flush();
}
fn packedPoint(p: @import("draw.zig").Point) u32 {
    const x: u32 = @bitCast(p.x);
    const y: u32 = @bitCast(p.y);
    return (x & 0xffff) | (y << 16);
}
// Return a press to the window manager, as 9term does for rio's button-3 menu.
pub fn bounceMouse(w: *Window, a: Alloc, env: *const Env, p: @import("draw.zig").Point, buttons: u32) !void {
    // Keep synchronous TranslateCoordinates off the event stream, where it
    // could consume queued input or a pending fullscreen geometry reply.
    var aux: Window = undefined;
    try aux.openHidden(w.io, a, env);
    defer aux.close();
    const query = @import("xclient.zig").Query{ .w = &aux, .a = a };
    const reply = try query.ask(40, &.{ w.id, w.root, packedPoint(p) }, "");
    defer a.free(reply.data);
    const xy = u32le(reply.msg[12..]);
    const button: u32 = if (buttons & 1 != 0) 1 else if (buttons & 2 != 0) 2 else if (buttons & 4 != 0) 3 else 0;
    // UngrabPointer must be sent on the owning connection. Tbouncemouse
    // carries no timestamp, so use CurrentTime.
    try w.request(27, 0, &.{0}, "");
    try w.request(25, 1, &.{
        w.root,            4, // SendEvent, propagate ButtonPressMask
        4 | (button << 8), 0,
        w.root,            w.root,
        0,                 xy,
        xy,                1 << 16,
    }, "");
    try w.output.interface.flush();
}
pub fn setCursor(w: *Window, requested: ?@import("cursor.zig").Cursor2) !void {
    const side: u32 = if (w.devdraw != null) 16 else 32;
    const size = side | (side << 16);
    const shape = if (requested == null and w.devdraw != null) @import("cursor.zig").bigarrow else requested;
    const source = w.id + 2;
    const mask = w.id + 3;
    const gc = w.id + 4;
    const cursor_id = w.id + 5;
    if (shape) |c| {
        // Depth-one ZPixmap rows occupy exactly four bytes at either width.
        try w.request(53, 1, &.{ source, w.id, size }, "");
        try w.request(53, 1, &.{ mask, w.id, size }, "");
        try w.request(55, 0, &.{ gc, source, 0 }, "");
        var bits: [128]u8 = undefined;
        var coverage: [128]u8 = undefined;
        for (c.set, c.clr, 0..) |set, clear, i| {
            bits[i] = if (w.bitmap_msb) set else @bitReverse(set);
            coverage[i] = if (w.bitmap_msb) set | clear else @bitReverse(set | clear);
        }
        try w.request(72, 2, &.{ source, gc, size, 0, 1 << 8 }, bits[0 .. side * 4]);
        try w.request(72, 2, &.{ mask, gc, size, 0, 1 << 8 }, coverage[0 .. side * 4]);
        const max: i32 = @intCast(side - 1);
        const x: u32 = @intCast(std.math.clamp(0 -| c.offset.x, 0, max));
        const y: u32 = @intCast(std.math.clamp(0 -| c.offset.y, 0, max));
        try w.request(93, 0, &.{ cursor_id, source, mask, 0, 0xffff0000, 0xffffffff, x | (y << 16) }, "");
        try w.request(60, 0, &.{gc}, "");
        try w.request(54, 0, &.{source}, "");
        try w.request(54, 0, &.{mask}, "");
    }
    try w.request(2, 0, &.{ w.id, 1 << 14, if (shape != null) cursor_id else 0 }, "");
    // The window holds its own reference until the next cursor change.
    if (shape != null) try w.request(95, 0, &.{cursor_id}, "");
    try w.output.interface.flush();
}
fn validSize(w: *Window, width: u16, height: u16) bool {
    return width > 0 and height > 0 and width <= 8192 and height <= 8192 and @as(usize, width) * 4 + 24 <= w.limit;
}
pub fn requestResize(w: *Window, width: u16, height: u16) !void {
    if (@as(usize, width) * 4 + 24 > w.limit) return error.BadSize;
    try w.configure(0, 0, width, height);
}
fn configure(w: *Window, x: i32, y: i32, width: u16, height: u16) !void {
    try w.request(12, 0, &.{ w.id, 15, @bitCast(x), @bitCast(y), width, height }, ""); // ConfigureWindow
    try w.output.interface.flush();
}
pub fn foreground(w: *Window) !void {
    try w.request(8, 0, &.{w.id}, ""); // MapWindow
    try w.request(12, 0, &.{ w.id, 1 << 6, 0 }, ""); // ConfigureWindow, StackMode Above
    try w.request(42, 1, &.{ w.id, 0 }, ""); // SetInputFocus, RevertToPointerRoot
    try w.output.interface.flush();
}
pub fn setHold(w: *Window, enabled: bool) !void {
    if (w.hold_atom == 0) return;
    try w.request(18, 0, &.{ w.id, w.hold_atom, 19, 32, 1, @intFromBool(enabled) }, "");
    try w.output.interface.flush();
}
// XChangeProperty has a 24-byte header. Replace the old value even
// for an empty string and append any remaining chunks in wire order.
fn stringProperty(w: *Window, atom: u32, data: Str) !void {
    var offset: usize = 0;
    while (true) {
        const len = @min(w.limit - 24, data.len - offset);
        try w.request(18, if (offset == 0) 0 else 2, &.{ w.id, atom, 31, 8, @intCast(len) }, data[offset..][0..len]);
        offset += len;
        if (offset == data.len) return;
    }
}
pub fn label(w: *Window, title: Str) !void {
    const text = if (w.locale_atom != 0) title else title[0..@min(title.len, 1024)];
    // WM_NAME and WM_ICON_NAME change together in rpc_setlabel.
    try w.stringProperty(39, text);
    try w.stringProperty(37, text);
    if (w.locale_atom != 0) {
        // XSetWMProperties refreshes both fields on rpc_setlabel as well
        // as xattach. devdraw leaves the C runtime in its initial locale.
        var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        if (std.posix.gethostname(&buf)) |host| {
            try w.request(18, 0, &.{ w.id, 36, 31, 8, @intCast(host.len) }, host);
        } else |_| {}
        try w.request(18, 0, &.{ w.id, w.locale_atom, 31, 8, 1 }, "C");
    }
    try w.output.interface.flush();
}
pub fn present(w: *Window, im: Image) !void {
    // After a devdraw resize the old backing store remains visible until
    // the first flush. PutImage clips it to the new drawable bounds.
    const width: u32 = if (w.devdraw != null) @intCast(im.r.max.x) else w.width;
    const height: usize = if (w.devdraw != null) @intCast(im.r.max.y) else w.height;
    if (im.depth != 32 or im.stride != width * 4 or im.r.max.y != height or im.stride > w.limit - 24) return error.WrongFrame;
    var y: usize = 0;
    while (y < height) {
        const rows = @min((w.limit - 24) / im.stride, height - y);
        try w.request(72, 2, &.{ w.id, w.id + 1, width | (@as(u32, @intCast(rows)) << 16), @as(u32, @intCast(y)) << 16, 24 << 8 }, im.data[y * im.stride .. (y + rows) * im.stride]);
        y += rows;
    }
    try w.output.interface.flush();
}

pub const Mouse = struct { x: i32, y: i32, buttons: u32, time: u32, primary: u32 = 1, shift: bool = false };
pub const Event = union(enum) { key: u32, mouse: Mouse, expose, close, ignored };
fn key(sym: u32, ctrl: bool) ?u32 {
    return switch (sym) {
        // devdraw drops NoSymbol after applying the control mask.
        0x20...0x7e => if (!ctrl) sym else if (sym & 31 == 0) null else sym & 31,
        0xa0...0xff => sym,
        0x1000100...0x110ffff => sym - 0x1000000,
        0xffaa...0xffab, 0xffad...0xffb9 => sym & 0x7f,
        0xff80 => ' ',
        0xff08 => 8,
        0xff09 => 9,
        0xff0d, 0xff8d => 10,
        0xff1b => 27,
        0xffff => keyboard.Kdel,
        0xff50, 0xff95 => keyboard.Khome,
        0xff51, 0xff96 => keyboard.Kleft,
        0xff52, 0xff97 => keyboard.Kup,
        0xff53, 0xff98 => keyboard.Kright,
        0xff54, 0xff99 => keyboard.Kdown,
        0xff55, 0xff9a => keyboard.Kpgup,
        0xff56, 0xff9b => keyboard.Kpgdown,
        0xff57, 0xff9c => keyboard.Kend,
        0xff63, 0xff9e => keyboard.Kins,
        0xffbe...0xffc9 => sym - 0xffbe + keyboard.KF + 1,
        else => @import("xkeysym.zig").unicode(sym),
    };
}
// Unlike direct editor windows, x11-screen.c applies Control after
// translating the keysym, including navigation keys and non-ASCII runes.
fn devdrawKey(sym: u32, ctrl: bool) ?u32 {
    const rune: u32 = switch (sym) {
        0xffbe...0xffc9 => return null, // F11 is handled by the window.
        0xff0a => '\r', // XK_Linefeed
        // _p9keysym2ucs maps these dead keys to spacing characters.
        0xfe50 => '`',
        0xfe51 => '\'',
        0xfe52 => '^',
        0xfe53 => '~',
        0xfe57 => '"',
        else => key(sym, false) orelse return null,
    };
    const translated = if (rune == 0xad) @as(u32, '-') else rune; // XK_hyphen
    const result = if (ctrl) translated & 0x9f else translated;
    return if (result == 0) null else result;
}
fn symbol(map: [6]u32, shift: bool, caps_lock: bool, num_lock: bool, level3: bool) u32 {
    // XKB core mappings duplicate the base pair for a second group
    // before the third and fourth levels of the first group.
    const base: usize = if (!level3) 0 else if (map[4] != 0) 4 else if (map[2] != 0) 2 else 0;
    const lo = map[base];
    const hi = map[base + 1];
    const caps = caps_lock and lo >= 'a' and lo <= 'z';
    const numeric = num_lock and hi >= 0xff80 and hi <= 0xffbd;
    return if ((shift != (caps or numeric)) and hi != 0) hi else lo;
}
pub fn ready(w: *Window, stdin_ready: bool) !bool {
    if (w.input.interface.bufferedLen() != 0) return true;
    var fds = [_]std.posix.pollfd{
        .{ .fd = w.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = 0, .events = std.posix.POLL.IN, .revents = 0 },
    };
    _ = try std.posix.poll(&fds, if (stdin_ready) 0 else -1);
    return fds[0].revents != 0;
}
pub fn waitEvent(w: *Window, ms: i32) !bool {
    if (w.input.interface.bufferedLen() != 0) return true;
    var fds = [_]std.posix.pollfd{.{ .fd = w.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
    return try std.posix.poll(&fds, ms) != 0;
}
// x11-screen.c remembers logical buttons across motion and release.
// Direct Acme uses the physical button mask and handles primary itself.
const DevdrawMouse = struct {
    primary: u32 = 1,
    shift: bool = false,

    fn report(d: DevdrawMouse, m: Mouse) Event {
        var result = m;
        if (d.shift) result.buttons <<= 5;
        return .{ .mouse = result };
    }

    fn track(d: *DevdrawMouse, w: *Window, m: Mouse, op: u8, detail: u8) Event {
        const held = &w.editor_buttons;
        var logical = m;
        logical.buttons = held.last.buttons;
        if (op != 6 and detail > 0 and detail <= 32) {
            if (op == 4 and detail == 1)
                d.primary = if (held.keys & 2 != 0) 2 else if (held.keys & 4 != 0) 4 else 1;
            const bit = if (detail == 1) d.primary else @as(u32, 1) << @intCast(detail - 1);
            if (op == 4) logical.buttons |= bit else logical.buttons &= ~bit;
        }
        held.last = logical;
        logical.buttons |= held.extra;
        return d.report(logical);
    }
};
fn modifierEvent(w: *Window, m: Mouse) Event {
    return if (w.devdraw) |d| d.report(m) else .{ .mouse = m };
}

pub fn lostFocus(w: *Window) bool {
    return w.focus_lost;
}
pub fn event(w: *Window) !Event {
    const msg = try w.input.interface.take(32);
    const op = msg[0] & 127;
    w.focus_lost = op == 10;
    const state = u16le(msg[28..]);
    switch (op) {
        // A window manager may defer mapping. In that case the focus
        // request can report BadMatch while the view is still hidden.
        0 => if (msg[1] != 8 or msg[10] != 42) return error.XRequestFailed,
        // TranslateCoordinates is the only reply requested in the devdraw
        // event loop. Read it asynchronously to preserve queued input.
        1 => if (w.devdraw != null and msg[1] != 0) {
            w.restore.x = @as(i16, @bitCast(u16le(msg[12..])));
            w.restore.y = @as(i16, @bitCast(u16le(msg[14..])));
        },
        2, 3 => {
            const sym = symbol(w.keys[msg[1]], state & 1 != 0, state & 2 != 0, state & w.num_lock != 0, state & w.level3 != 0);
            if (w.editor_keys) {
                const held = w.editor_buttons.held();
                switch (sym) {
                    0xffe7...0xffea, 0xff20 => {
                        const tap = w.alt_down and op == 3;
                        w.alt_down = op == 2 and !held;
                        if (w.editor_buttons.modifier(4, op == 2)) |m| return w.modifierEvent(m);
                        if (tap) return .{ .key = keyboard.Kalt };
                        return .ignored;
                    },
                    0xffe3, 0xffe4 => {
                        if (w.editor_buttons.modifier(2, op == 2)) |m| return w.modifierEvent(m);
                        return .ignored;
                    },
                    0xffe1, 0xffe2 => {
                        if (op == 2) w.alt_down = false;
                        if (w.devdraw) |*d| {
                            d.shift = op == 2;
                            // Recompute the extra buttons without changing Ctrl or Alt.
                            if (w.editor_buttons.modifier(0, op == 2)) |m| return d.report(m);
                        }
                        return .ignored;
                    },
                    else => if (op == 2) {
                        w.alt_down = false;
                    },
                }
            }
            if (op == 3) return .ignored;
            if (w.devdraw != null and sym == 0xffc8) { // XK_F11
                if (w.fullscreen) {
                    const r = w.restore;
                    try w.configure(r.x, r.y, r.width, r.height);
                } else {
                    if (!w.validSize(w.root_width, w.root_height)) return .ignored;
                    try w.requestResize(w.root_width, w.root_height);
                }
                w.fullscreen = !w.fullscreen;
                return .ignored;
            }
            const ctrl = state & 4 != 0;
            const rune = if (w.devdraw != null) devdrawKey(sym, ctrl) else key(sym, ctrl);
            return .{ .key = rune orelse return .ignored };
        },
        10 => {
            w.alt_down = false;
            w.editor_buttons = .{};
            if (w.devdraw != null) w.devdraw = .{};
        },
        4, 5, 6 => {
            if (op == 4) w.alt_down = false;
            var buttons: u32 = (state >> 8) & 31;
            if (op != 6 and msg[1] >= 1 and msg[1] <= 5) {
                const bit = @as(u32, 1) << @intCast(msg[1] - 1);
                if (op == 4) buttons |= bit else buttons &= ~bit;
            }
            const m = Mouse{ .x = @as(i16, @bitCast(u16le(msg[24..]))), .y = @as(i16, @bitCast(u16le(msg[26..]))), .buttons = buttons, .time = u32le(msg[4..]), .shift = state & 1 != 0, .primary = if (state & 4 != 0) 2 else if (state & 8 != 0) 4 else 1 };
            if (w.devdraw) |*d| return d.track(w, m, op, msg[1]);
            return .{ .mouse = if (w.editor_keys) w.editor_buttons.track(m) else m };
        },
        // x11-screen.c copies the whole backing store on FocusIn,
        // MapNotify and every Expose. Direct viewers batch exposures.
        9, 19 => if (w.devdraw != null) return .expose,
        12 => if (w.devdraw != null or u16le(msg[16..]) == 0) return .expose,
        17 => return .close,
        22 => {
            const width = u16le(msg[20..]);
            const height = u16le(msg[22..]);
            if (w.validSize(width, height)) {
                if (w.devdraw != null and !w.fullscreen) {
                    // A window manager can reparent the window. Save its
                    // root coordinates even for a move without a resize.
                    w.restore.width = width;
                    w.restore.height = height;
                    try w.request(40, 0, &.{ w.id, w.root, 0 }, "");
                    try w.output.interface.flush();
                }
                w.pending_size = if (width != w.width or height != w.height) .{ .w = width, .h = height } else null;
            }
        },
        else => {},
    }
    return .ignored;
}
test "X11 key translation" {
    try std.testing.expectEqual(@as(?u32, 3), key('c', true));
    try std.testing.expectEqual(@as(?u32, 0xf011), key(0xff51, false));
    try std.testing.expectEqual(@as(?u32, 'λ'), key(0x10003bb, false));
}

test "X11 drops control NoSymbol and distinguishes Ctrl-M from Return" {
    const t = std.testing;
    try t.expectEqual(@as(?u32, null), key(' ', true));
    try t.expectEqual(@as(?u32, null), key('@', true));
    try t.expectEqual(@as(?u32, 13), key('m', true));
    try t.expectEqual(@as(?u32, 10), key(0xff0d, false));
}

test "legacy X11 Cyrillic, Greek, AltGr and Num Lock keypad keys" {
    const t = std.testing;
    try t.expectEqual(@as(?u32, 'й'), key(0x06ca, false));
    try t.expectEqual(@as(?u32, 'λ'), key(0x07eb, false));
    try t.expectEqual(@as(u32, '@'), symbol(.{ 'q', 'Q', 'q', 'Q', '@', 0x07d9 }, false, false, false, true));
    const keypad = [6]u32{ 0xff9c, 0xffb1, 0xff9c, 0xffb1, 0, 0 };
    try t.expectEqual(@as(?u32, '1'), key(symbol(keypad, false, false, true, false), false));
    try t.expectEqual(@as(?u32, keyboard.Kend), key(symbol(keypad, true, false, true, false), false));
}

test "Acme X11 modifier release reveals held secondary buttons" {
    const t = std.testing;
    var w: Window = undefined;
    w.num_lock = 0;
    w.level3 = 0;
    w.editor_keys = true;
    w.editor_buttons = .{};
    w.devdraw = null;
    w.alt_down = false;
    w.keys[37] = .{ 0xffe3, 0, 0, 0, 0, 0 };
    w.keys[64] = .{ 0xffe9, 0, 0, 0, 0, 0 };
    const Input = struct { op: u8, detail: u8, state: u16, mask: u32 };
    const packets = [_]Input{
        .{ .op = 4, .detail = 1, .state = 0, .mask = 1 },
        .{ .op = 4, .detail = 3, .state = 0x100, .mask = 5 },
        .{ .op = 2, .detail = 37, .state = 0x500, .mask = 7 },
        .{ .op = 6, .detail = 0, .state = 0x504, .mask = 7 },
        .{ .op = 3, .detail = 37, .state = 0x504, .mask = 5 },
        .{ .op = 5, .detail = 3, .state = 0x100, .mask = 1 },
        .{ .op = 2, .detail = 64, .state = 0x100, .mask = 5 },
        .{ .op = 2, .detail = 37, .state = 0x108, .mask = 7 },
        .{ .op = 3, .detail = 37, .state = 0x10c, .mask = 5 },
        .{ .op = 5, .detail = 1, .state = 0x108, .mask = 4 },
        .{ .op = 3, .detail = 64, .state = 8, .mask = 0 },
    };
    for (packets) |packet| {
        var msg: [32]u8 = @splat(0);
        msg[0] = packet.op;
        msg[1] = packet.detail;
        msg[24] = 31;
        msg[26] = 47;
        std.mem.writeInt(u16, msg[28..30], packet.state, .little);
        w.input.interface = .fixed(&msg);
        const ev = try w.event();
        try t.expect(ev == .mouse);
        try t.expectEqual(packet.mask, ev.mouse.buttons);
        try t.expectEqual(31, ev.mouse.x);
        try t.expectEqual(47, ev.mouse.y);
    }
}

test "direct editor windows still deliver F11" {
    var w: Window = undefined;
    w.num_lock = 0;
    w.level3 = 0;
    w.editor_keys = true;
    w.editor_buttons = .{};
    w.devdraw = null;
    w.keys[95] = .{ 0xffc8, 0, 0, 0, 0, 0 };
    var msg: [32]u8 = @splat(0);
    msg[0] = 2;
    msg[1] = 95;
    w.input.interface = .fixed(&msg);
    const ev = try w.event();
    try std.testing.expectEqual(@as(u32, 0xf00b), ev.key);
}

test "devdraw translates keysyms before applying Control, direct editors retain their mappings" {
    const t = std.testing;
    for (0xffbe..0xffca) |sym| {
        try t.expectEqual(@as(?u32, null), devdrawKey(@intCast(sym), false));
        try t.expectEqual(@as(?u32, @intCast(keyboard.KF + sym - 0xffbe + 1)), key(@intCast(sym), false));
    }
    try t.expectEqual(@as(?u32, null), devdrawKey(' ', true));
    try t.expectEqual(@as(?u32, 0x11), devdrawKey(0xff51, true));
    try t.expectEqual(@as(?u32, keyboard.Kleft), key(0xff51, true));
    try t.expectEqual(@as(?u32, 0x89), devdrawKey(0xe9, true));
    try t.expectEqual(@as(?u32, 0xe9), key(0xe9, true));
}
