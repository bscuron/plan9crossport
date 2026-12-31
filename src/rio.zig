// Local X11 window management after David Hogan's 9wm and Russ Cox's rio.
// See LICENSE.rio. Keep clients directly under the root, using their own
// borders so they survive a lost manager connection without reparenting.
const std = @import("std");
const X = @import("xclient.zig");
const Window = @import("xwindow.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Client = struct {
    id: u32,
    desktop: u8,
    border: u16,
    hidden: bool = false,
    unmaps: usize = 0,
    fn visible(c: Client, desktop: u8) bool {
        return !c.hidden and c.desktop == desktop;
    }
};
const Atoms = struct {
    exit: u32,
    restart: u32,
    active: u32,
    state: u32,
    change: u32,
    number: u32,
    current: u32,
    protocols: u32,
    delete: u32,
    fn init(q: X.Query) !Atoms {
        return .{ .exit = try q.intern("9WM_EXIT"), .restart = try q.intern("9WM_RESTART"), .active = try q.intern("_NET_ACTIVE_WINDOW"), .state = try q.intern("WM_STATE"), .change = try q.intern("WM_CHANGE_STATE"), .number = try q.intern("_NET_NUMBER_OF_DESKTOPS"), .current = try q.intern("_NET_CURRENT_DESKTOP"), .protocols = try q.intern("WM_PROTOCOLS"), .delete = try q.intern("WM_DELETE_WINDOW") };
    }
};
const Result = enum { exit, restart };
const Manager = struct {
    a: Alloc,
    w: *Window,
    q: X.Query,
    atoms: Atoms,
    clients: std.ArrayList(Client) = .empty,
    focused: u32 = 0,
    desktop: u8 = 0,
    count: u8,
    grey: bool,
    fn find(m: *Manager, id: u32) ?usize {
        for (m.clients.items, 0..) |c, i| if (c.id == id) return i;
        return null;
    }
    fn property(m: *Manager, atom: u32, ty: u32, value: u32) !void {
        try m.w.request(18, 0, &.{ m.w.root, atom, ty, 32, 1, value }, "");
    }
    fn select(m: *Manager, id: u32, active: bool) !void {
        try m.w.request(2, 0, &.{ id, 8, if (active) @as(u32, 0x000055) else 0x999999 }, "");
        if (active) try m.w.request(29, 1, &.{ id, 0x8000 }, "") else try m.w.request(28, 0, &.{ id, 0x01000004, 0, 0, 0x80000001 }, "");
    }
    fn focus(m: *Manager, id: u32, raise: bool) !void {
        if (m.focused != id) {
            if (m.focused != 0) try m.select(m.focused, false);
            m.focused = id;
            if (id != 0) try m.select(id, true);
            try m.property(m.atoms.active, 33, id);
        }
        if (raise and id != 0) try m.w.request(12, 0, &.{ id, 64, 0 }, "");
        try m.w.request(42, 1, &.{ if (id == 0) 1 else id, 0 }, "");
    }
    fn fallback(m: *Manager) !void {
        var i = m.clients.items.len;
        while (i > 0) {
            i -= 1;
            const c = m.clients.items[i];
            if (c.visible(m.desktop)) return m.focus(c.id, false);
        }
        try m.focus(0, false);
    }
    fn show(m: *Manager, c: *Client, visible: bool) !void {
        const state = m.atoms.state;
        try m.w.request(18, 0, &.{ c.id, state, state, 32, 2, if (visible) @as(u32, 1) else 3, 0 }, "");
        if (!visible) c.unmaps += 1;
        try m.w.request(if (visible) 8 else 10, 0, &.{c.id}, "");
    }
    fn changeDesktop(m: *Manager, desktop: u8) !void {
        if (desktop >= m.count or desktop == m.desktop) return;
        for (m.clients.items) |*c| if (c.visible(m.desktop) != c.visible(desktop)) try m.show(c, c.visible(desktop));
        m.desktop = desktop;
        try m.property(m.atoms.current, 6, desktop);
        try m.fallback();
    }
    fn hide(m: *Manager, i: usize) !void {
        const c = &m.clients.items[i];
        if (!c.visible(m.desktop)) return;
        c.hidden = true;
        try m.show(c, false);
        if (c.id == m.focused) try m.fallback();
    }
    fn activate(m: *Manager, i: usize) !void {
        const c = &m.clients.items[i];
        if (!c.visible(m.desktop)) {
            c.desktop = m.desktop;
            c.hidden = false;
            try m.show(c, true);
        }
        try m.focus(c.id, true);
    }
    fn manage(m: *Manager, id: u32, already: bool) !void {
        if (m.find(id)) |i| return m.activate(i);
        const attr = try m.q.attributes(id);
        if (attr[27] != 0 or X.half(&attr, 12) != 1 or (already and attr[26] != 2)) return;
        const g = try m.q.dimensions(id);
        const border = X.half(&g, 20);
        const thickness: u32 = if (X.half(&g, 16) >= m.w.root_width and X.half(&g, 18) >= m.w.root_height) 0 else 4;
        const dx = @as(i32, border) - @as(i32, @intCast(thickness));
        try m.w.request(12, 0, &.{ id, 19, @bitCast(X.signed(&g, 12) + dx), @bitCast(X.signed(&g, 14) + dx), thickness }, "");
        try m.clients.append(m.a, .{ .id = id, .desktop = m.desktop, .border = border });
        try m.show(&m.clients.items[m.clients.items.len - 1], true);
        try m.focus(id, !already);
    }
    fn forget(m: *Manager, id: u32, unmap: bool) !void {
        const i = m.find(id) orelse return;
        if (unmap and m.clients.items[i].unmaps > 0) {
            m.clients.items[i].unmaps -= 1;
            return;
        }
        const c = m.clients.orderedRemove(i);
        if (unmap) {
            try m.w.request(29, 1, &.{ id, 0x8000 }, "");
            try m.w.request(12, 0, &.{ id, 16, c.border }, "");
            try m.w.request(19, 0, &.{ id, m.atoms.state }, "");
        }
        if (m.focused == id) {
            m.focused = 0;
            try m.fallback();
        }
    }
    fn configure(m: *Manager, msg: Str) !void {
        const id = X.word(msg, 8);
        var mask = X.half(msg, 26) & 127;
        const g = if (m.find(id)) |i| blk: {
            if (mask & 16 != 0) m.clients.items[i].border = X.half(msg, 24);
            mask &= ~@as(u16, 16);
            break :blk try m.q.dimensions(id);
        } else std.mem.zeroes(X.Message);
        const border: i32 = X.half(&g, 20);
        const values = [_]u32{ @bitCast(X.signed(msg, 16) - border), @bitCast(X.signed(msg, 18) - border), X.half(msg, 20), X.half(msg, 22), X.half(msg, 24), X.word(msg, 12), msg[1] };
        var req: [9]u32 = undefined;
        req[0] = id;
        req[1] = mask;
        var n: usize = 2;
        for (values, 0..) |v, i| if (mask & (@as(u16, 1) << @intCast(i)) != 0) {
            req[n] = v;
            n += 1;
        };
        if (mask != 0) try m.w.request(12, 0, req[0..n], "");
        if (mask & 64 != 0 and msg[1] == 0 and m.find(id) != null) try m.focus(id, false);
    }
    fn cleanup(m: *Manager) !void {
        for (m.clients.items) |c| {
            if (!c.visible(m.desktop)) try m.w.request(8, 0, &.{c.id}, "");
            if (m.q.dimensions(c.id) catch null) |g| {
                const dx = @as(i32, X.half(&g, 20)) - @as(i32, c.border);
                try m.w.request(12, 0, &.{ c.id, 19, @bitCast(X.signed(&g, 12) + dx), @bitCast(X.signed(&g, 14) + dx), c.border }, "");
            }
            try m.w.request(19, 0, &.{ c.id, m.atoms.state }, "");
        }
        for ([_]u32{ m.atoms.active, m.atoms.number, m.atoms.current }) |atom| try m.w.request(19, 0, &.{ m.w.root, atom }, "");
        try m.w.request(42, 1, &.{ 1, 0 }, "");
        try m.w.request(43, 0, &.{}, "");
        try m.w.output.interface.flush();
        while (true) {
            const reply = try m.w.input.interface.take(32);
            if (reply[0] == 1) break;
        }
    }
    fn event(m: *Manager, msg: Str) !?Result {
        const id = X.word(msg, 8);
        switch (msg[0] & 127) {
            4 => {
                const target = X.word(msg, 12);
                if (msg[1] == 1) {
                    if (m.find(target)) |i| try m.activate(i);
                    try m.w.request(35, 2, &.{0}, "");
                } else if (target == m.w.root and (msg[1] == 4 or msg[1] == 5)) {
                    try m.changeDesktop((m.desktop + if (msg[1] == 4) m.count - 1 else @as(u8, 1)) % m.count);
                }
            },
            17, 18 => try m.forget(id, msg[0] & 127 == 18),
            20 => try m.manage(id, false),
            23 => try m.configure(msg),
            33 => {
                const window = X.word(msg, 4);
                const value = X.word(msg, 12);
                if (id == m.atoms.exit) return .exit;
                if (id == m.atoms.restart) return .restart;
                if (id == m.atoms.current and value < m.count) try m.changeDesktop(@intCast(value));
                if (m.find(window)) |i| {
                    if (id == m.atoms.active) try m.activate(i);
                    if (id == m.atoms.change and value == 3) try m.hide(i);
                }
            },
            else => {},
        }
        return null;
    }
    fn loop(m: *Manager, arena: *std.heap.ArenaAllocator) !Result {
        const w = m.w;
        defer m.clients.deinit(m.a);
        // Only one client can select SubstructureRedirect on a root.
        try w.request(2, 0, &.{ w.root, 1 << 11, 0x18200c }, "");
        (X.Query{ .w = w, .a = m.a }).sync() catch return error.ManagerAlreadyRunning;
        defer m.cleanup() catch {};
        if (!m.grey) {
            try w.request(2, 0, &.{ w.root, 2, 0x777777 }, "");
            try w.request(61, 0, &.{ w.root, 0, 0 }, "");
        }
        try m.property(m.atoms.number, 6, m.count);
        try m.property(m.atoms.current, 6, 0);
        var ids = try m.q.children(w.root);
        while (ids.len >= 4) : (ids = ids[4..]) m.manage(X.word(ids, 0), true) catch |err| if (err != error.WindowGone) return err;
        while (true) {
            _ = arena.reset(.retain_capacity);
            try w.output.interface.flush();
            var msg: X.Message = undefined;
            try w.input.interface.readSliceAll(&msg);
            if (m.event(&msg) catch |err| switch (err) {
                error.WindowGone => continue,
                else => return err,
            }) |result| return result;
        }
    }
};
pub fn run(io: std.Io, a: Alloc, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var count: u8 = 1;
    var grey = false;
    var action: ?Result = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eq(arg, "-version")) {
            std.debug.print("rio version 1.0, Copyright (c) 1994-1996 David Hogan, (c) 2004 Russ Cox\n", .{});
            return 0;
        } else if (eq(arg, "-virtuals")) {
            i += 1;
            if (i >= args.len) return error.Usage;
            count = try std.fmt.parseInt(u8, args[i], 10);
            if (count > 12) count = 4;
            count = @max(count, 1);
        } else if (eq(arg, "-grey")) grey = true else if (eq(arg, "-s")) continue else if (eq(arg, "exit") or eq(arg, "restart")) {
            if (action != null) return error.Usage;
            action = if (eq(arg, "exit")) .exit else .restart;
        } else return error.Usage;
    }
    if (@import("builtin").os.tag == .windows) return error.NoDisplay;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var conn: Window = undefined;
    try conn.openHidden(io, a, env);
    defer conn.close();
    const q = X.Query{ .w = &conn, .a = arena.allocator() };
    const atoms = try Atoms.init(q);
    if (action) |cmd| {
        try conn.request(25, 0, &.{ conn.root, 0x100001, 33 | (32 << 8), conn.root, if (cmd == .exit) atoms.exit else atoms.restart, 0, 0, 0, 0, 0 }, "");
        try q.sync();
        return 0;
    }
    while (true) {
        var w: Window = undefined;
        try w.openHidden(io, a, env);
        defer w.close();
        var manager = Manager{ .a = a, .w = &w, .q = q, .atoms = atoms, .count = count, .grey = grey };
        if (try manager.loop(&arena) == .exit) return 0;
    }
}
