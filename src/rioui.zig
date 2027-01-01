// X11 rio's button menus and New sweep on the Windows work area.
const std = @import("std");
const win = std.os.windows;
const HWND = win.HWND;
const Handle = win.HANDLE;
const HDC = win.HDC;
const Wide = [*:0]const u16;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const menu_class = wide("Plan9RioMenu");
pub const Ui = struct { sweep_new: bool = true, areas: []const Rect, desktop: u8, grey: bool, count: u8, active: ?HWND, hidden: []const HWND };
const Point = extern struct { x: i32, y: i32 };
const monitors = @import("riomonitors.zig");
const Rect = monitors.Rect;
const Class = extern struct {
    style: u32 = 0,
    proc: *const fn (HWND, u32, usize, isize) callconv(.winapi) isize = menuProc,
    extra: i32 = 0,
    window_extra: i32 = 0,
    instance: win.HINSTANCE,
    icon: ?Handle = null,
    cursor: ?Handle = null,
    background: ?Handle = null,
    menu: ?Wide = null,
    name: Wide = menu_class,
};
extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?win.HINSTANCE;
extern "user32" fn RegisterClassW(*const Class) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(u32, Wide, Wide, u32, i32, i32, i32, i32, ?HWND, ?Handle, win.HINSTANCE, ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn DestroyWindow(HWND) callconv(.winapi) i32;
extern "user32" fn DefWindowProcW(HWND, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn GetWindowTextW(HWND, [*]u16, i32) callconv(.winapi) i32;
extern "user32" fn GetClientRect(HWND, *Rect) callconv(.winapi) i32;
extern "user32" fn ClientToScreen(HWND, *Point) callconv(.winapi) i32;
extern "user32" fn GetDC(HWND) callconv(.winapi) ?HDC;
extern "user32" fn ReleaseDC(HWND, HDC) callconv(.winapi) i32;
extern "user32" fn ValidateRect(HWND, ?*const Rect) callconv(.winapi) i32;
extern "user32" fn FillRect(HDC, *const Rect, Handle) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(HWND, ?HWND, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn DrawTextW(HDC, Wide, i32, *Rect, u32) callconv(.winapi) i32;
extern "user32" fn SetCursorPos(i32, i32) callconv(.winapi) i32;
extern "user32" fn GetCapture() callconv(.winapi) ?HWND;
extern "user32" fn SetCapture(HWND) callconv(.winapi) ?HWND;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "user32" fn SendMessageW(HWND, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn CreateCursor(?win.HINSTANCE, i32, i32, i32, i32, *const anyopaque, *const anyopaque) callconv(.winapi) ?Handle;
extern "user32" fn DestroyCursor(Handle) callconv(.winapi) i32;
const shapes = @import("riocursors.zig");
pub const Pointer = enum { target, aim, box, arrow, blit_target, blit_sweep, blit_arrow };
threadlocal var pointers: [std.meta.fieldNames(Pointer).len]?Handle = @splat(null);
// Wine can dispatch WM_SETCURSOR to the client under a grab. Publish
// the shape on rio's own window for cooperating terminals. Cursor handles
// remain local to each process.
const grab_property = wide("_9WM_CURSOR");
extern "user32" fn SetPropW(HWND, Wide, Handle) callconv(.winapi) i32;
extern "user32" fn RemovePropW(HWND, Wide) callconv(.winapi) ?Handle;
extern "user32" fn GetPropW(HWND, Wide) callconv(.winapi) ?Handle;
extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
extern "user32" fn WindowFromPoint(Point) callconv(.winapi) ?HWND;
extern "user32" fn GetClassNameW(HWND, [*]u16, i32) callconv(.winapi) i32;
extern "user32" fn PostMessageW(HWND, u32, usize, isize) callconv(.winapi) i32;

threadlocal var nostalgia = false;

fn style(kind: Pointer) Pointer {
    if (!nostalgia) return kind;
    return switch (kind) {
        .target => .blit_target,
        .aim, .box => .blit_sweep,
        .arrow => .blit_arrow,
        else => kind,
    };
}

pub fn grabPointer(host: HWND, kind: ?Pointer) void {
    if (kind) |shape| {
        _ = SetPropW(host, grab_property, @ptrFromInt(@as(usize, @backingInt(style(shape))) + 1));
        pointer(shape);
    } else if (RemovePropW(host, grab_property) == null) return;
    // Update the cursor even if the pointer stays still during the press.
    var p: Point = undefined;
    if (GetCursorPos(&p) == 0) return;
    const under = WindowFromPoint(p) orelse return;
    var name: [32]u16 = undefined;
    const n = GetClassNameW(under, &name, name.len);
    if (n > 0 and std.mem.eql(u16, name[0..@intCast(n)], wide("Plan9ZigFramebuffer")))
        _ = PostMessageW(under, 0x20, @intFromPtr(under), 1);
}
pub const grab_message = 0x8002;
pub fn mousePoint(x: i32, y: i32) isize {
    const bits: u32 = @as(u16, @truncate(@as(u32, @bitCast(x)))) | (@as(u32, @bitCast(y)) << 16);
    return @bitCast(@as(usize, bits));
}
pub fn forwardButton(host: HWND, id: u32, buttons: usize, x: i32, y: i32) bool {
    if (!clientPointer(host)) return false;
    return PostMessageW(host, grab_message, id | ((buttons & 0xffff) << 16), mousePoint(x, y)) != 0;
}
pub fn clientPointer(host: HWND) bool {
    const id = @intFromPtr(GetPropW(host, grab_property) orelse return false);
    if (id == 0 or id > pointers.len) return false;
    pointer(@fromBackingInt(@intCast(id - 1)));
    return true;
}
fn createPointer(shape: anytype, hot: i32) ?Handle {
    // The Plan 9 cursor rows are packed LSB-first. Pad each to the
    // Windows monochrome cursor width with transparent pixels.
    const stride = if (@TypeOf(shape) == shapes.Blit) 3 else 2;
    var mask: [128]u8 = @splat(255);
    var invert: [128]u8 = @splat(0);
    for (shape.mask, shape.fore, 0..) |cover, black, i| {
        const j = (i / stride) * 4 + i % stride;
        mask[j] = ~@bitReverse(cover);
        invert[j] = @bitReverse(cover & ~black);
    }
    return CreateCursor(null, hot, hot, 32, 32, &mask, &invert);
}

fn getPointer(kind: Pointer) ?Handle {
    const slot = &pointers[@backingInt(kind)];
    if (slot.* == null) slot.* = switch (kind) {
        .target => createPointer(shapes.target, 7),
        .aim => createPointer(shapes.aim, 7),
        .box => createPointer(shapes.box, 7),
        .arrow => createPointer(shapes.arrow, 0),
        .blit_target => createPointer(shapes.blittarget, 8),
        .blit_sweep => createPointer(shapes.blitsweep, 8),
        .blit_arrow => createPointer(shapes.blitarrow, 1),
    };
    return slot.*;
}

pub fn desktopPointer(blit: bool) ?Handle {
    nostalgia = blit;
    return getPointer(style(.arrow)) orelse LoadCursorW(null, @ptrFromInt(32512));
}

pub fn pointer(kind: Pointer) void {
    _ = SetCursor(getPointer(style(kind)) orelse LoadCursorW(null, @ptrFromInt(32515)));
}
pub fn releasePointers() void {
    _ = SetCursor(LoadCursorW(null, @ptrFromInt(32512)));
    for (&pointers) |*slot| {
        if (slot.*) |h| _ = DestroyCursor(h);
        slot.* = null;
    }
}
extern "user32" fn LoadCursorW(?win.HINSTANCE, *const anyopaque) callconv(.winapi) ?Handle;
extern "user32" fn SetCursor(?Handle) callconv(.winapi) ?Handle;
extern "gdi32" fn GetStockObject(i32) callconv(.winapi) Handle;
extern "gdi32" fn SetDCBrushColor(HDC, u32) callconv(.winapi) u32;
extern "gdi32" fn SetTextColor(HDC, u32) callconv(.winapi) u32;
extern "gdi32" fn SetBkMode(HDC, i32) callconv(.winapi) i32;
extern "gdi32" fn SelectObject(HDC, Handle) callconv(.winapi) ?Handle;
const labels = [_]Wide{ wide("New"), wide("Reshape"), wide("Move"), wide("Delete"), wide("Hide") };
const desks = [_]Wide{ wide("One"), wide("Two"), wide("Three"), wide("Four"), wide("Five"), wide("Six"), wide("Seven"), wide("Eight"), wide("Nine"), wide("Ten"), wide("Eleven"), wide("Twelve") };
const ids = [_]usize{ 1, 11, 10, 4, 5 };
threadlocal var row: i32 = 16;
// manage.c reads up to 400 XA_STRING characters. Keep the same
// character count for Win32 titles, including supplementary characters.
const max_label = 400;
const Item = struct { label: [2 * max_label:0]u16 = @splat(0), id: usize };
const State = struct {
    mode: enum { idle, menu, drain, aim, drag } = .idle,
    popup: ?HWND = null,
    command: usize = 1,
    terminal: bool = false,
    button: u32 = 0,
    items: [labels.len + @import("riohidden.zig").capacity]Item = undefined,
    n: usize = 0,
    sel: ?usize = null,
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 8,
    height: i32 = 0,
    clip_top: i32 = 0,
    start: Point = .{ .x = 0, .y = 0 },
    end: Point = .{ .x = 0, .y = 0 },
    fn add(s: *State, label: Wide, id: usize) void {
        if (s.n >= s.items.len) return;
        const item = &s.items[s.n];
        item.* = .{ .id = id };
        var it = std.unicode.Wtf16LeIterator.init(std.mem.span(label));
        for (0..max_label) |_| {
            _ = it.nextCodepoint() orelse break;
        }
        const len = it.i / @sizeOf(u16);
        @memcpy(item.label[0..len], label[0..len]);
        s.width = @max(s.width, labelWidth(label[0..len]) + 8);
        s.n += 1;
    }
    fn hit(s: *State, p: Point) ?usize {
        if (s.clip_top != 0 and p.y < s.y) return null;
        const dy = p.y - s.y - 2 + s.clip_top;
        if (p.x < s.x + 2 or p.x > s.x + s.width - 2 or dy < -3) return null;
        if (s.sel) |i| {
            const top = @as(i32, @intCast(i)) * row;
            if (dy >= top - 3 and dy < top + row + 3) return i;
        }
        const i: usize = @intCast(@divTrunc(@max(0, dy), row));
        return if (i < s.n) i else null;
    }
    fn rectangle(s: *State) Rect {
        return .{ .left = @min(s.start.x, s.end.x), .top = @min(s.start.y, s.end.y), .right = @max(s.start.x, s.end.x), .bottom = @max(s.start.y, s.end.y) };
    }
};
threadlocal var last_desktop: ?usize = null;
threadlocal var last_action: usize = 0;
threadlocal var state: State = .{};
fn fill(dc: HDC, r: Rect, color: u32) void {
    _ = SetDCBrushColor(dc, color);
    _ = FillRect(dc, &r, GetStockObject(18));
}
extern "gdi32" fn CreateDIBPatternBrushPt(*const anyopaque, u32) callconv(.winapi) ?Handle;
extern "gdi32" fn DeleteObject(Handle) callconv(.winapi) i32;

fn paintDesktop(dc: HDC, r: Rect, grey: bool) void {
    if (grey) {
        // BITMAPINFOHEADER and two bottom-up rows of 32-bit RGB pixels.
        const white = 0xffffff;
        const tile = [_]u32{
            40,    4,     2, 1 | (32 << 16), 0, 32,    0,     0,     0, 0,
            white, white, 0, white,          0, white, white, white,
        };
        if (CreateDIBPatternBrushPt(&tile, 0)) |brush| {
            defer _ = DeleteObject(brush);
            if (FillRect(dc, &r, brush) != 0) return;
        }
    }
    fill(dc, r, 0x4d4d4d);
}

extern "gdi32" fn SetPixelV(HDC, i32, i32, u32) callconv(.winapi) i32;
const Font = @import("font.zig").Font;
threadlocal var menu_font: Font = undefined;
pub fn loadMenuFont(io: std.Io, a: std.mem.Allocator, path: ?[]const u8) !void {
    if (path) |p| {
        menu_font = try Font.open(io, a, p);
        if (menu_font.pcf) |pcf| {
            if (pcf.line) |line| {
                menu_font.height = line.height;
                menu_font.ascent = line.ascent;
            }
        }
        row = std.math.clamp(menu_font.height, 1, 255) + 1;
    } else {
        menu_font = try Font.embedded(io, a, @embedFile("font/lucm/latin1.9"));
        row = 16;
    }
}
pub fn releaseMenuFont() void {
    menu_font.deinit();
}
fn labelWidth(label: []const u16) i32 {
    var width: i32 = 0;
    var it = std.unicode.Wtf16LeIterator.init(label);
    while (it.nextCodepoint()) |ch| {
        const glyph = (menu_font.glyphExact(ch) catch null) orelse return @as(i32, @intCast(label.len)) * 9;
        width += glyph.advance;
    }
    return width;
}
fn bitmapLabel(dc: HDC, label: []const u16, top: i32, color: u32) bool {
    var it = std.unicode.Wtf16LeIterator.init(label);
    while (it.nextCodepoint()) |ch| if ((menu_font.glyphExact(ch) catch null) == null) return false;
    const room = state.width - labelWidth(label);
    var x = if (room < 8) room - 4 else @divTrunc(room, 2);
    it = std.unicode.Wtf16LeIterator.init(label);
    while (it.nextCodepoint()) |ch| {
        const g = (menu_font.glyphExact(ch) catch null) orelse return false;
        var y = g.rect.min.y;
        while (y < g.rect.max.y) : (y += 1) {
            const py = 1 + g.baseline + y;
            if (py < 0 or py >= row) continue;
            var col = g.rect.min.x;
            while (col < g.rect.max.x) : (col += 1) {
                const px = x + g.bearing + col - g.rect.min.x;
                if (px >= 2 and px < state.width - 2 and g.image.pixel(.{ .x = col, .y = y }) != 0)
                    _ = SetPixelV(dc, px, top + py, color);
            }
        }
        x += g.advance;
    }
    return true;
}
extern "gdi32" fn CreateCompatibleDC(HDC) callconv(.winapi) ?HDC;
extern "gdi32" fn CreateCompatibleBitmap(HDC, i32, i32) callconv(.winapi) ?Handle;
extern "gdi32" fn DeleteDC(HDC) callconv(.winapi) i32;
extern "gdi32" fn BitBlt(HDC, i32, i32, i32, i32, HDC, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn UpdateWindow(HWND) callconv(.winapi) i32;
const topmost: HWND = @ptrFromInt(std.math.maxInt(usize));
fn paint(menu: HWND) void {
    const dc = GetDC(menu) orelse return;
    defer _ = ReleaseDC(menu, dc);
    // Publish a complete menu, including bitmap glyphs, in one blit.
    const buffer = CreateCompatibleDC(dc) orelse return render(dc);
    defer _ = DeleteDC(buffer);
    const image = CreateCompatibleBitmap(dc, state.width, state.height) orelse return render(dc);
    defer _ = DeleteObject(image);
    const previous = SelectObject(buffer, image) orelse return render(dc);
    defer _ = SelectObject(buffer, previous);
    render(buffer);
    if (BitBlt(dc, 0, 0, state.width, state.height, buffer, 0, 0, 0xcc0020) == 0) render(dc);
}
fn render(dc: HDC) void {
    const old = SelectObject(dc, GetStockObject(17));
    defer if (old) |f| {
        _ = SelectObject(dc, f);
    };
    _ = SetBkMode(dc, 1);
    fill(dc, .{ .left = 0, .top = 0, .right = state.width, .bottom = state.height }, 0x88cc88);
    for (state.items[0..state.n], 0..) |*item, i| {
        const top = 2 + @as(i32, @intCast(i)) * row - state.clip_top;
        if (top + row <= 0) continue;
        var r = Rect{ .left = 2, .top = top, .right = state.width - 2, .bottom = top + row };
        fill(dc, r, if (state.sel == i) 0x448844 else 0xe9ffe9);
        const ink: u32 = if (state.sel == i) 0xe9ffe9 else 0;
        const label = std.mem.sliceTo(&item.label, 0);
        if (bitmapLabel(dc, label, top, ink)) continue;
        _ = SetTextColor(dc, ink);
        const clipped = labelWidth(label) + 8 > state.width;
        _ = DrawTextW(dc, &item.label, -1, &r, if (clipped) 0x826 else 0x825);
    }
}
fn menuProc(hwnd: HWND, msg: u32, w: usize, l: isize) callconv(.winapi) isize {
    if (msg == 15) {
        paint(hwnd);
        _ = ValidateRect(hwnd, null);
        return 0;
    }
    if (msg == 20) return 1;
    return DefWindowProcW(hwnd, msg, w, l);
}
fn open(host: HWND, button: u32, p: Point, ui: Ui, version: bool) void {
    const instance = GetModuleHandleW(null) orelse return;
    _ = RegisterClassW(&.{ .instance = instance });
    var area: Rect = undefined;
    if (GetClientRect(host, &area) == 0) return;
    if (ui.areas.len > 1) {
        const origin = monitors.bounds(ui.areas);
        for (ui.areas) |monitor| {
            const local = monitor.relative(origin);
            if (local.contains(p.x, p.y)) {
                area = local;
                break;
            }
        }
    }
    state = .{ .button = button };
    if (version) {
        state.add(wide(@import("rio.zig").version), 0);
    } else if (button == 0x207) {
        for (desks[0..@min(ui.count, desks.len)], 0..) |name, i| state.add(name, 101 + i);
    } else {
        for (labels, ids) |name, id| state.add(name, id);
        for (ui.hidden, 0..) |h, i| {
            var text: [2 * max_label:0]u16 = @splat(0);
            if (GetWindowTextW(h, &text, text.len + 1) <= 0) _ = GetClassNameW(h, &text, text.len);
            // manage.c chooses a fallback before truncating at a colon.
            const named = text[0] != 0;
            const end = std.mem.sliceTo(std.mem.sliceTo(&text, 0), ':').len;
            text[end] = 0;
            state.add(if (named) &text else wide("no label"), 201 + i);
        }
    }
    if (state.n == 0) return;
    const content_height = @as(i32, @intCast(state.n)) * row;
    // Wine can truncate a popup surface with a large negative origin.
    // Clip the top and left on this monitor. grab.c aligns oversized
    // menus at the bottom right, keeping the oldest hidden rows visible.
    // XMoveResizeWindow positions the content without its outer border.
    // Include the border only in the size of the Win32 drawing surface.
    state.clip_top = @max(0, content_height - (area.bottom - area.top));
    state.height = @min(content_height + 4, area.bottom - area.top);
    state.width = @min(state.width, area.right - area.left);
    state.x = std.math.clamp(p.x - @divTrunc(state.width - 4, 2), area.left, area.right - state.width);
    // Like rio/grab.c, place the last selection under the mouse, even
    // when the screen edge forces the popup away from its usual origin.
    const index = @min(if (button == 0x207) last_desktop orelse @as(usize, ui.desktop) else last_action, state.n - 1);
    const offset = @divTrunc(row, 2) + @as(i32, @intCast(index)) * row - state.clip_top;
    state.y = std.math.clamp(p.y - offset, area.top, @max(area.top, area.bottom - state.height));
    state.sel = index;
    var pos = Point{ .x = state.x, .y = state.y };
    _ = ClientToScreen(host, &pos);
    if (state.hit(p) != index) _ = SetCursorPos(pos.x + @divTrunc(state.width, 2), pos.y + @max(0, offset));
    _ = SetCapture(host);
    state.mode = .menu;
    state.popup = CreateWindowExW(0x08000088, menu_class, wide(""), 0x80000000, pos.x, pos.y, state.width, state.height, null, null, instance, null) orelse {
        cancel(host);
        return;
    };
    _ = SetWindowPos(state.popup.?, topmost, 0, 0, 0, 0, 0x53);
    _ = UpdateWindow(state.popup.?);
}
// Four nonactivating, topmost strips remain visible over native clients.
// Unlike XOR drawing, moving or cancelling never changes client pixels.
threadlocal var edges: [4]?HWND = @splat(null);
const edge_class = wide("Plan9RioOutline");
fn edgeProc(hwnd: HWND, msg: u32, w: usize, l: isize) callconv(.winapi) isize {
    if (msg == 0x84) return -1; // HTTRANSPARENT
    if (msg == 20) return 1;
    if (msg != 15) return DefWindowProcW(hwnd, msg, w, l);
    if (GetDC(hwnd)) |dc| {
        defer _ = ReleaseDC(hwnd, dc);
        var rect: Rect = undefined;
        if (GetClientRect(hwnd, &rect) != 0) fill(dc, rect, 0x0000dd);
    }
    _ = ValidateRect(hwnd, null);
    return 0;
}
pub fn clearOutline() void {
    for (&edges) |*edge| {
        const hwnd = edge.* orelse continue;
        edge.* = null;
        _ = DestroyWindow(hwnd);
    }
}
extern "user32" fn BeginDeferWindowPos(i32) callconv(.winapi) ?Handle;
extern "user32" fn DeferWindowPos(Handle, HWND, HWND, i32, i32, i32, i32, u32) callconv(.winapi) ?Handle;
extern "user32" fn EndDeferWindowPos(Handle) callconv(.winapi) i32;
pub fn preview(_: HWND, x: i32, y: i32, width: i32, height: i32) void {
    if (width <= 2 or height <= 2) return clearOutline();
    const instance = GetModuleHandleW(null) orelse return;
    if (edges[0] == null) _ = RegisterClassW(&.{ .instance = instance, .name = edge_class, .proc = edgeProc });
    const thickness: i32 = if (nostalgia) 3 else 4;
    const dx = @min(width, thickness);
    const dy = @min(height, thickness);
    // Keep normal corners disjoint so Wine cannot copy client pixels
    // over them during reverse sweeps.
    const side = @max(0, height - dy * 2);
    // At three pixels drawbound's full-width strips extend past the
    // opposite edge. Preserve that overlap for sub-border sweeps.
    const boxes = if (width < thickness or height < thickness) [_][4]i32{
        .{ x, y, width, thickness },  .{ x, y + height - thickness, width, thickness },
        .{ x, y, thickness, height }, .{ x + width - thickness, y, thickness, height },
    } else [_][4]i32{
        .{ x, y, width, dy },     .{ x, y + @max(dy, height - dy), width, @min(dy, height - dy) },
        .{ x, y + dy, dx, side }, .{ x + @max(dx, width - dx), y + dy, @min(dx, width - dx), side },
    };
    for (&edges, boxes) |*edge, b| {
        if (edge.* == null) edge.* = CreateWindowExW(0x080000a8, edge_class, wide(""), 0x80000000, b[0], b[1], b[2], b[3], null, null, instance, null) orelse return clearOutline();
    }
    // Commit all four sides together. Ownership by the desktop would
    // lower the outline along with it when another client gains focus.
    var batch = BeginDeferWindowPos(4);
    for (edges, boxes) |edge, b| {
        batch = DeferWindowPos(batch orelse break, edge.?, topmost, b[0], b[1], b[2], b[3], 0x150);
    }
    if (batch == null or EndDeferWindowPos(batch.?) == 0) {
        for (edges, boxes) |edge, b| _ = SetWindowPos(edge.?, topmost, b[0], b[1], b[2], b[3], 0x150);
    }
    for (edges) |edge| _ = UpdateWindow(edge.?);
}
fn outline(host: HWND) void {
    const r = state.rectangle();
    var p = Point{ .x = r.left, .y = r.top };
    _ = ClientToScreen(host, &p);
    // sweepcalc clamps an ordinary client to a nonnegative interior
    // before drawing either border. Terminals can sweep through zero.
    const minimum: i32 = if (state.terminal) 0 else if (nostalgia) 6 else 8;
    const w = r.right - r.left;
    const h = r.bottom - r.top;
    if (state.end.x < state.start.x) p.x -= @max(0, minimum - w);
    if (state.end.y < state.start.y) p.y -= @max(0, minimum - h);
    preview(host, p.x, p.y, @max(minimum, w), @max(minimum, h));
}
pub fn cancel(host: HWND) void {
    grabPointer(host, null);
    clearOutline();
    state.mode = .idle;
    if (state.popup) |menu| {
        _ = DestroyWindow(menu);
        state.popup = null;
    }
    _ = ReleaseCapture();
    pointer(.arrow);
}
fn coord(v: usize) i32 {
    return @as(i16, @bitCast(@as(u16, @truncate(v))));
}
fn pack(rect: Rect) isize {
    if (@sizeOf(usize) < 8) return 0;
    var bits: usize = 0;
    inline for (.{ rect.bottom, rect.right, rect.top, rect.left }) |v| bits = (bits << 16) | @as(u16, @intCast(v));
    return @bitCast(bits);
}
pub fn sweep(host: HWND, command: usize, terminal: bool) void {
    state.terminal = terminal;
    state.mode = .aim;
    state.command = command;
    if (GetCapture() != host) _ = SetCapture(host);
    grabPointer(host, .aim);
}
pub fn message(host: HWND, msg: u32, w: usize, l: isize, ui: Ui) ?isize {
    const bits: usize = @bitCast(l);
    const p = Point{ .x = coord(bits), .y = coord(bits >> 16) };
    if (msg == 20) return 1;
    if (msg == 15) {
        var r: Rect = undefined;
        if (GetClientRect(host, &r) != 0) {
            if (GetDC(host)) |dc| {
                paintDesktop(dc, r, ui.grey);
                _ = ReleaseDC(host, dc);
            }
        }
        _ = ValidateRect(host, null);
        return 1;
    }
    if (state.mode == .idle) {
        if (msg != 0x204 and msg != 0x207) return null;
        const version = msg == 0x207 and w & 0x0c == 0x0c; // MK_SHIFT | MK_CONTROL
        if (msg == 0x207 and ui.count < 2 and !version) return 0;
        open(host, msg, p, ui, version);
        return 0;
    }
    if (msg == 0x215 or msg == 0x1f) {
        cancel(host);
        return 0;
    }
    if (state.mode == .drain) {
        if (msg < 0x200 or msg > 0x20e) return null;
        if ((msg == 0x202 or msg == 0x205 or msg == 0x208 or msg == 0x20c) and w & 0x73 == 0) cancel(host);
        return 0;
    }
    if (state.mode == .menu) {
        if (msg == 0x200) {
            const sel = state.hit(p);
            if (sel != state.sel) {
                state.sel = sel;
                if (state.popup) |menu| paint(menu);
            }
            return 0;
        }
        // Consume secondary buttons and wheel events while grabbed.
        if (msg < 0x201 or msg > 0x20e) return null;
        if (msg != state.button + 1) return 0;
        // grab.c records lasthit before cancelling a chord. Keep the menu
        // mapped and capture held until the last button comes up.
        const sel = state.hit(p);
        const id = if (sel) |index| state.items[index].id else 0;
        if (sel) |index| {
            if (state.button == 0x204) last_action = index else if (id != 0) last_desktop = index;
        }
        if (w & 0x73 != 0) {
            state.mode = .drain;
            return 0;
        }
        cancel(host);
        if (id == 1 and ui.sweep_new) {
            sweep(host, id, true);
        } else if (id != 0) _ = SendMessageW(host, 0x111, id, -1);
        return 0;
    }
    if (msg == 0x20) {
        pointer(if (state.mode == .drag) .box else .aim);
        return 1;
    }
    return sweepMessage(host, msg, p);
}
pub fn draining() bool {
    return state.mode == .drain;
}
pub fn cancelButtons(host: HWND, buttons: usize) void {
    if (buttons & 0x73 == 0) return cancel(host);
    state.mode = .drain;
    clearOutline();
}
pub fn menuOpen() bool {
    return state.mode == .menu or state.mode == .drain;
}
pub fn desktopChanged() void {
    last_desktop = null;
}
pub fn sweeping() bool {
    return state.mode == .aim or state.mode == .drag;
}
pub fn updateSweepMotion(host: HWND, x: i32, y: i32) void {
    if (state.mode == .aim) return pointer(.aim);
    if (state.mode == .drag) updateSweep(host, true, x, y);
}
// Wine may deliver a button transition to an overlapping client even
// though rio still owns capture. Reuse the native sweep state machine.
pub fn updateSweep(host: HWND, pressed: bool, x: i32, y: i32) void {
    if (!sweeping()) return;
    pointer(if (state.mode == .drag) .box else .aim);
    const p = Point{ .x = x, .y = y };
    if (state.mode == .aim and !pressed) return;
    if (state.mode == .drag and pressed and std.meta.eql(state.end, p)) return;
    _ = sweepMessage(host, if (!pressed) 0x205 else if (state.mode == .aim) 0x204 else 0x200, p);
}
// sweepdrag checks the client area after removing both borders. Without
// size hints, manage.c uses a 100 by 50 minimum for terminal windows.
pub fn acceptsSweep(width: i32, height: i32, terminal: bool) bool {
    const inset: i32 = if (nostalgia) 6 else 8;
    const min_width: i32 = if (terminal) 100 else 4;
    const min_height: i32 = if (terminal) 50 else 4;
    return width >= min_width + inset and height >= min_height + inset;
}

fn sweepMessage(host: HWND, msg: u32, p: Point) ?isize {
    if (msg == 0x204 and state.mode == .aim) {
        state.start = p;
        state.end = p;
        state.mode = .drag;
        grabPointer(host, .box);
        outline(host);
        return 0;
    }
    if ((msg == 0x200 or msg == 0x205) and state.mode == .drag) {
        var area: Rect = undefined;
        _ = GetClientRect(host, &area);
        state.end = .{ .x = std.math.clamp(p.x, 0, area.right), .y = std.math.clamp(p.y, 0, area.bottom) };
        if (msg == 0x205) {
            const rect = state.rectangle();
            state.mode = .idle;
            cancel(host);
            if (rect.left >= 0 and rect.top >= 0 and acceptsSweep(rect.right - rect.left, rect.bottom - rect.top, state.command == 1))
                _ = SendMessageW(host, 0x111, state.command, pack(rect));
        } else outline(host);
        return 0;
    }
    return null;
}
