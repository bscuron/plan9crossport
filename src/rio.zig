// Local X11 window management after David Hogan's 9wm and Russ Cox's rio.
// See LICENSE.rio. Keep clients directly under the root, using their own
// borders so they survive a lost manager connection without reparenting.
const std = @import("std");
const Drag = @import("riodrag.zig");
const Frame = @import("rioborder.zig");
const Menu = @import("riomenu.zig").Menu;
const Action = @import("riomenu.zig").Action;
const Point = @import("draw.zig").Point;
const X = @import("xclient.zig");
const Window = @import("xwindow.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub const version = "rio version 1.0, Copyright (c) 1994-1996 David Hogan, (c) 2004 Russ Cox";
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Protocols = struct { delete: bool = false, take: bool = false, lose: bool = false };
const class_limit = @import("riomenu.zig").label_limit;
const ClassLabel = [class_limit + 1]u8;
const Client = struct {
    id: u32,
    desktop: u8,
    border: u16,
    hints: Drag.Hints = .{},
    outer: ?X.Rect = null,
    activation: u64 = 0,
    hold: bool = false,
    protocols: Protocols = .{},
    transient_for: u32 = 0,
    // CWWidth and CWHeight still unset after a canceled menu sweep.
    unset_size: u16 = 0,
    // C rio keeps a separate frame. Track the difference between
    // c->x,y and our native client origin across configure and remap.
    frame_border: bool = false,
    client_offset: i32 = 0,
    origin: Point,
    retained_cursor: ?Point = null,
    embedded: bool = false,
    unmaps: usize = 0,
    // A client remapped from WithdrawnState can be visible on a
    // different desktop until the next switch_to.
    state: enum { mapped, hidden, off_desktop, withdrawn } = .mapped,
    // Query.property reads at most 100 32-bit words. Keep the label for
    // unhidec diagnostics even if DestroyNotify has invalidated the ID.
    desktop_label: ?[401]u8 = null,
    class_label: ClassLabel,
    fn framePoint(c: *const Client, p: Point) Point {
        // borderorient measures from the parent. A remapped child
        // sits one pixel closer to that origin until its next resize.
        if (c.outer == null) return p;
        const shift = c.client_offset - @as(i32, @intFromBool(c.frame_border));
        return .{ .x = p.x + shift, .y = p.y + shift };
    }
    fn returnToRoot(c: *const Client, w: *Window) !void {
        const xy = (@as(u32, @bitCast(c.origin.x)) & 0xffff) | (@as(u32, @bitCast(c.origin.y)) << 16);
        try w.request(7, 0, &.{ c.id, w.root, xy }, "");
    }
    fn classLabel(class: ?Str) ClassLabel {
        var result: ClassLabel = @splat(0);
        // XGetClassHint supplies the instance at manage time. Later
        // WM_CLASS changes do not rename the hidden entry.
        const instance = std.mem.sliceTo(std.mem.sliceTo(class orelse "no label", 0), ':');
        @memcpy(result[0..instance.len], instance);
        return result;
    }
    fn notHidden(c: *const Client) void {
        const label: Str = if (c.desktop_label) |*saved| saved else &c.class_label;
        std.debug.print("rio: unhidec: not hidden: {s}(0x{x})\n", .{ std.mem.sliceTo(label, 0), c.id });
    }
};
const Atoms = struct {
    exit: u32,
    restart: u32,
    active: u32,
    state: u32,
    net_state: u32,
    change: u32,
    number: u32,
    current: u32,
    protocols: u32,
    delete: u32,
    take: u32,
    lose: u32,
    running: u32,
    hold: u32,
    fn init(q: X.Query) !Atoms {
        return .{
            .exit = try q.intern("9WM_EXIT"),
            .restart = try q.intern("9WM_RESTART"),
            .active = try q.intern("_NET_ACTIVE_WINDOW"),
            .state = try q.intern("WM_STATE"),
            .net_state = try q.intern("_NET_WM_STATE"),
            .change = try q.intern("WM_CHANGE_STATE"),
            .number = try q.intern("_NET_NUMBER_OF_DESKTOPS"),
            .current = try q.intern("_NET_CURRENT_DESKTOP"),
            .protocols = try q.intern("WM_PROTOCOLS"),
            .delete = try q.intern("WM_DELETE_WINDOW"),
            .take = try q.intern("WM_TAKE_FOCUS"),
            .lose = try q.intern("_9WM_LOSE_FOCUS"),
            .running = try q.intern("_9WM_RUNNING"),
            .hold = try q.intern("_9WM_HOLD_MODE"),
        };
    }
};
const Result = enum { exit, restart };
const History = @import("riohidden.zig").History(u32);
// The X server has a single keyboard focus across all of its roots.
const Focus = struct {
    owner: ?*Manager = null,
    sequence: u64 = 0,
    currents: [12]u32 = @splat(0),
    timestamp: u32 = 0,
    // client.c keeps a single list across roots. Store the oldest
    // entry first and reserve zero for rio's own unmapped windows.
    order: std.ArrayList(u32) = .empty,

    fn remove(f: *Focus, id: u32) bool {
        const i = std.mem.indexOfScalar(u32, f.order.items, id) orelse return false;
        _ = f.order.orderedRemove(i);
        return true;
    }
    fn top(f: *Focus, id: u32) void {
        if (f.remove(id)) f.order.appendAssumeCapacity(id);
    }
};
// manage.c shares nwin and isNew across all screens. New may launch
// a client on another root, where the actual sweep must take place.
const Placement = struct {
    cascade: i32 = 0,
    awaiting_class: bool = false,
};
const Registration = struct { desktop: u8, border: ?u16 = null };
const Manager = struct {
    placement_state: *Placement,
    history: *History,
    keyboard: *Focus,
    screens: []Screen,
    a: Alloc,
    w: *Window,
    q: X.Query,
    atoms: Atoms,
    clients: std.ArrayList(Client) = .empty,
    // getclient records the desktop at creation, before the first map.
    // A ConfigureRequest in between may also change the saved border.
    registered: std.AutoHashMapUnmanaged(u32, Registration) = .empty,
    // A reparent of a mapped window generates UnmapNotify followed
    // by ReparentNotify and possibly an automatic MapRequest.
    transfer: ?struct { id: u32, sequence: u16, remap: bool = false } = null,
    focused: u32 = 0,
    desktop: u8 = 0,
    count: u8,
    grey: bool,
    scrolling: bool,
    debug: bool = false,
    menu: Menu,
    term: ?Str,
    env: *const std.process.Environ.Map,
    screen: u8,
    pending: ?Action = null,
    target: u32 = 0,
    drag: ?Drag = null,
    chord_end: ?Point = null,
    frame: Frame = .{},
    terminal_hints: Drag.Hints = .{},
    terminal_iconic: bool = false,
    terminal_protocols: Protocols = .{},
    terminal_label: ClassLabel = undefined,
    menu_labels: std.heap.ArenaAllocator = undefined,
    restarting: bool = false,
    tabcode: u8 = 0,
    fn stringProperty(m: *Manager, id: u32, atom: u32) !?Str {
        // manage.c:getprop asks for 100 XA_STRING words for titles.
        // XGetClassHint reads 1024 words on the reference system so a
        // long instance can still be followed by a terminal class.
        const words: u32 = if (atom == 67) class_limit / 4 else 100;
        const r = try m.q.ask(20, &.{ id, atom, 31, 0, words }, "");
        const len = X.word(&r.msg, 16);
        if (r.msg[1] != 8 or X.word(&r.msg, 8) != 31 or len > r.data.len) return null;
        return r.data[0..len];
    }
    fn titleFor(m: *Manager, c: *const Client) !?Str {
        var label = try m.stringProperty(c.id, 37) orelse "";
        if (label.len == 0) label = try m.stringProperty(c.id, 39) orelse "";
        if (label.len == 0) return null;
        return std.mem.sliceTo(std.mem.sliceTo(label, 0), ':');
    }
    fn rememberLabel(m: *Manager, c: *Client) !void {
        const title = m.titleFor(c) catch |err| switch (err) {
            error.WindowGone => return,
            else => return err,
        };
        // The immutable instance already lives on the client. Only
        // mutable icon names and titles need a separate snapshot.
        if (title) |label| {
            c.desktop_label = @splat(0);
            @memcpy(c.desktop_label.?[0..label.len], label);
        } else c.desktop_label = null;
    }
    fn popup(m: *Manager, button: u8, p: Point) !void {
        m.menu.start(button, m.count);
        if (button == 3) {
            // An Expose can arrive after the query arena has reset.
            _ = m.menu_labels.reset(.retain_capacity);
            for (m.history.items()) |id| {
                for (m.screens) |*screen| {
                    const owner = &screen.manager;
                    if (owner.find(id)) |i| {
                        const client = &owner.clients.items[i];
                        const title = m.titleFor(client) catch break;
                        const label = title orelse std.mem.sliceTo(&client.class_label, 0);
                        m.menu.add(try m.menu_labels.allocator().dupe(u8, label), .restore, id);
                        break;
                    }
                }
            }
        }
        try m.menu.open(p.x, p.y);
    }
    fn terminal(m: *Manager) !void {
        const io = m.w.io;
        const a = m.q.a;
        var vars = try m.env.clone(a);
        defer vars.deinit();
        if (m.w.screen_count > 1) {
            const base = std.mem.sliceTo(m.env.get("DISPLAY").?, '.');
            try vars.put("DISPLAY", try std.fmt.allocPrint(a, "{s}.{d}", .{ base, m.screen }));
        }
        if (m.term) |command| {
            _ = try std.process.spawn(io, .{ .environ_map = &vars, .argv = &.{ "/bin/sh", "-c", command } });
        } else {
            const path = try std.fs.path.join(a, &.{ try std.process.executableDirPathAlloc(io, a), "9term" });
            _ = std.process.spawn(io, .{ .environ_map = &vars, .argv = &.{ path, if (m.scrolling) "-ws" else "-w" } }) catch try std.process.spawn(io, .{ .environ_map = &vars, .argv = &.{ "xterm", "-ut" } });
        }
        m.placement_state.awaiting_class = true;
    }
    fn getProtocols(m: *Manager, id: u32) !Protocols {
        // manage.c:getproto snapshots up to 20 XA_ATOM entries. A
        // property of another type is not a list of client protocols.
        const reply = try m.q.ask(20, &.{ id, m.atoms.protocols, 4, 0, 20 }, "");
        if (reply.msg[1] != 32 or X.word(&reply.msg, 8) != 4) return .{};
        var supported: Protocols = .{};
        var protocols = reply.data;
        while (protocols.len >= 4) : (protocols = protocols[4..]) {
            const atom = X.word(protocols, 0);
            if (atom == m.atoms.delete) supported.delete = true;
            if (atom == m.atoms.take) supported.take = true;
            if (atom == m.atoms.lose) supported.lose = true;
        }
        return supported;
    }
    fn sendProtocol(m: *Manager, id: u32, atom: u32, timestamp: u32, mask: u32) !void {
        try m.w.request(25, 0, &.{ id, mask, 33 | (32 << 8), id, m.atoms.protocols, atom, timestamp, 0, 0, 0 }, "");
    }
    // sendconfig reports the logical client origin and requested border.
    fn sendConfig(m: *Manager, id: u32, r: X.Rect, frame: i32) !void {
        const c = &m.clients.items[m.find(id) orelse return];
        const delta = frame - c.client_offset;
        const xy = (@as(u32, @bitCast(r.x + delta)) & 0xffff) | (@as(u32, @bitCast(r.y + delta)) << 16);
        const size = @as(u32, @intCast(r.width)) | (@as(u32, @intCast(r.height)) << 16);
        try m.w.request(25, 0, &.{ id, 1 << 17, 22, id, id, 0, xy, size, c.border, 0 }, "");
    }
    fn focusProtocol(m: *Manager, id: u32, active: bool) !void {
        const i = m.findAny(id) orelse return;
        const protocols = m.clients.items[i].protocols;
        if (!(if (active) protocols.take else protocols.lose)) return;
        if (m.keyboard.timestamp == 0) {
            // Like timestamp() in main.c, ask the server for the time when
            // there is no input event. Keep the main event queue untouched.
            const w = m.q.w;
            try w.request(2, 0, &.{ w.id, 1 << 11, 1 << 22 }, "");
            try w.request(18, 0, &.{ w.id, m.atoms.running, m.atoms.running, 8, 0 }, "");
            try w.output.interface.flush();
            var event_msg: X.Message = undefined;
            // MappingNotify can arrive even on a query connection.
            while (true) {
                try w.input.interface.readSliceAll(&event_msg);
                if (event_msg[0] == 0) return error.BadReply;
                if (event_msg[0] == 28 and X.word(&event_msg, 4) == w.id and
                    X.word(&event_msg, 8) == m.atoms.running) break;
            }
            m.keyboard.timestamp = X.word(&event_msg, 12);
        }
        // sendcmessage uses KeyPressMask | ExposureMask for focus only.
        try m.sendProtocol(id, if (active) m.atoms.take else m.atoms.lose, m.keyboard.timestamp, 0x8001);
    }
    fn closeClient(m: *Manager, c: Client, force: bool, timestamp: u32) !void {
        if (force or !c.protocols.delete) return m.killClient(c.id);
        // grab.c:ungrab sets curtime from the selecting ButtonRelease.
        try m.sendProtocol(c.id, m.atoms.delete, timestamp, 0);
    }
    fn killClient(m: *Manager, id: u32) !void {
        // XKillClient closes the connection that owns this managed
        // window. DestroyWindow alone leaves the application running.
        try m.w.request(113, 0, &.{id}, "");
    }
    fn grabPointer(m: *Manager, cursor: u32) !void {
        // selectwin, sweep, drag and pull all confine the pointer to
        // the initiating screen until the last button is released.
        try m.w.request(26, 0, &.{ m.w.root, 0x0101200c, m.w.root, cursor, 0 }, "");
    }
    fn cancel(m: *Manager) !void {
        try m.w.request(27, 0, &.{0}, "");
        m.pending = null;
        m.chord_end = null;
        if (m.drag) |*drag| try drag.erase(m.w);
        m.drag = null;
        m.target = 0;
    }
    fn release(m: *Manager, button: u8, p: Point, child: u32, state: u16, timestamp: u32) !void {
        const shift = state & 1 != 0;
        if (m.menu.n != 0) {
            // ButtonRelease reports the state before removing this button.
            const item = try m.menu.release(button, p.x, p.y, @popCount(state & 0x1f00) > 1) orelse return;
            switch (item.action) {
                .new => m.terminal() catch |err| std.debug.print("rio: {s}\n", .{@errorName(err)}),
                .version => {},
                .desktop => try m.changeDesktop(@intCast(item.id)),
                .restore => {
                    for (m.screens) |*screen| {
                        const owner = &screen.manager;
                        if (owner.find(item.id)) |i| {
                            if (owner.clients.items[i].state == .hidden) try owner.activate(i);
                            break;
                        }
                    }
                },
                else => {
                    m.pending = item.action;
                    m.target = 0;
                    try m.grabPointer(m.w.id + 12);
                },
            }
            return;
        }
        const action = m.pending orelse return;
        const id = m.target;
        const endpoint = m.chord_end;
        if (endpoint != null) {
            if (@popCount(state & 0x1f00) > 1) return;
            // sweepdrag rejects another button only for an initialized
            // client. A terminal already being swept keeps its last size.
            if (action != .new or m.drag == null) {
                if (action == .new) try m.killClient(id);
                return m.cancel();
            }
        }
        const drag = m.drag orelse {
            // selectwin commits a pick only on release in the same client.
            if (button != 3 or id == 0 or id != child) return m.cancel();
            const i = m.find(id) orelse return m.cancel();
            if (action == .reshape) {
                // grab.c:sweep clears dx and dy before waiting for a
                // button. Cancellation leaves the native window intact
                // but sweepdrag sees zero dimensions on the next Move.
                m.clients.items[i].unset_size = 4 | 8;
                try m.w.request(30, 0, &.{ m.w.id + 13, 0, 0x200c }, "");
                return;
            }
            try m.cancel();
            if (action == .delete) try m.closeClient(m.clients.items[i], shift, timestamp);
            if (action == .hide) try m.hide(i);
            return;
        };
        try m.cancel();
        if (endpoint == null and button != drag.button) {
            if (action == .new) try m.killClient(id);
            return;
        }
        // A menu sweep includes both frame edges even if the client
        // had previously requested a borderless full-screen rectangle.
        var r = drag.rect(endpoint orelse p);
        const unchanged = if (drag.original) |original| std.meta.eql(original, r) else false;
        r.width -= 2 * drag.border;
        r.height -= 2 * drag.border;
        const invalid = r.width < 4 or r.height < 4 or r.width > 65535 or r.height > 65535 or
            r.width < drag.hints.min.x or r.height < drag.hints.min.y;
        if (action == .new) {
            if (invalid) return m.killClient(id);
            try m.manage(id, false, r);
        } else if (!invalid) {
            const i = m.find(id) orelse return;
            // Resizes already generate ConfigureNotify on the client in
            // rio. Moving the frame alone needs an explicit notification.
            const same_size = if (drag.original) |original|
                original.width == r.width + 2 * drag.border and original.height == r.height + 2 * drag.border
            else blk: {
                const g = try m.q.dimensions(id);
                break :blk r.width == X.half(&g, 16) and r.height == X.half(&g, 18);
            };
            // A queued UnmapNotify can withdraw the client before the
            // server reports this configure. Keep the completed gesture.
            const c = &m.clients.items[i];
            c.unset_size = 0;
            c.origin = .{ .x = r.x + drag.border, .y = r.y + drag.border };
            // A resize returns a remapped child from BORDER-1 to BORDER.
            // A move alone leaves it in its original place in the frame.
            if (!same_size) c.client_offset = @intFromBool(c.frame_border);
            const borderless_move = same_size and c.outer == null;
            if (borderless_move) {
                // Move and same-size Reshape put the parent at the
                // outline origin without moving its borderless child.
                c.client_offset = @as(i32, @intFromBool(c.frame_border)) - drag.border;
                r.x += drag.border;
                r.y += drag.border;
            }
            r.x += c.client_offset;
            r.y += c.client_offset;
            if (!same_size and c.outer == null) {
                // Restore the native border in the same ConfigureWindow.
                try m.w.request(12, 0, &.{ id, 31, @bitCast(r.x), @bitCast(r.y), @intCast(r.width), @intCast(r.height), @intCast(drag.border) }, "");
            } else if (!unchanged or borderless_move) try r.configure(m.w, id);
            // The passive grab on an inactive frame keeps its cursor
            // when the resized frame moves back under the pointer.
            if (drag.original != null and !same_size and id != m.focused) c.retained_cursor = p;
            try m.focus(id, .raise);
            if (same_size) try m.sendConfig(id, r, if (borderless_move) 0 else drag.border);
        }
    }
    fn startDrag(m: *Manager, drag: Drag, c: *const Client) !void {
        m.drag = drag;
        const r = &m.drag.?.original.?;
        // sweepdrag uses BORDER even when a screen-sized client
        // requested a borderless frame. Let X clip the four strips.
        const frame: i32 = m.frame.thickness;
        const extra = frame - drag.border;
        m.drag.?.border = frame;
        r.x -= c.client_offset + extra;
        r.y -= c.client_offset + extra;
        r.width = if (c.unset_size & 4 != 0) 2 * frame else r.width + 2 * extra;
        r.height = if (c.unset_size & 8 != 0) 2 * frame else r.height + 2 * extra;
        m.drag.?.hints = c.hints;
        try m.drag.?.motion(m.w, drag.from);
        m.target = c.id;
    }
    fn press(m: *Manager, button: u8, target: u32, child: u32, p: Point, modifiers: u16) !void {
        if (m.menu.n != 0 or m.chord_end != null) return;
        if (m.pending) |action| {
            if (button != 3 or m.drag != null) {
                // ungrab in grab.c drains every button before returning.
                // Remove the outline now and ignore motion while waiting.
                m.chord_end = p;
                if (m.drag) |*drag| try drag.erase(m.w);
                return;
            }
            if (action == .new or (action == .reshape and m.target != 0)) {
                try m.w.request(30, 0, &.{ m.w.id + 14, 0, 0x200c }, "");
                m.drag = .{ .from = p, .button = button, .border = m.frame.thickness };
                if (action == .new) {
                    m.drag.?.hints = m.terminal_hints;
                } else {
                    const i = m.find(m.target) orelse return m.cancel();
                    m.drag.?.hints = m.clients.items[i].hints;
                }
                // A minimum size can produce an outline before the
                // first motion, even for a sweep with no displacement.
                return m.drag.?.motion(m.w, p);
            }
            const i = m.find(if (target == m.w.root) child else target) orelse {
                // A missed selectwin pick still drains the pressed buttons
                // before returning to client requests in the event loop.
                m.chord_end = p;
                return;
            };
            const id = m.clients.items[i].id;
            switch (action) {
                .move => {
                    try m.w.request(30, 0, &.{ m.w.id + 14, 0, 0x200c }, "");
                    try m.startDrag(Drag.begin(button, p, try m.q.dimensions(id)), &m.clients.items[i]);
                },
                .reshape, .hide, .delete => m.target = id,
                else => try m.cancel(),
            }
        } else if (m.find(target)) |i| {
            // A synchronous passive grab lets the manager consume a border
            // gesture or replay the original press inside the application.
            const g = m.q.dimensions(target) catch |err| {
                try m.w.request(35, 2, &.{0}, "");
                return err;
            };
            var drag = Drag.begin(button, m.clients.items[i].framePoint(p), g);
            const cursor = drag.cursor(m.w);
            drag.from = p;
            if (drag.onBorder(target != m.focused)) {
                if (button > 3) return m.w.request(35, 0, &.{0}, "");
                try m.startDrag(drag, &m.clients.items[i]);
                m.pending = if (button == 3) .move else .reshape;
                // Replace the synchronous passive client grab with an
                // asynchronous root grab for the whole gesture. Motion must
                // continue when the pointer crosses another client or strip.
                try m.grabPointer(cursor);
                try m.w.request(35, 0, &.{0}, "");
            } else {
                if (target != m.focused) {
                    // The first click on an inactive client belongs to rio.
                    // Release the synchronous grab without replaying it.
                    try m.w.request(35, 0, &.{0}, "");
                    if (button > 3) return;
                    if (button == 3) {
                        // menu.c translates from inside the parent frame.
                        // CWBorderWidth adds one pixel outside that origin.
                        const c = &m.clients.items[i];
                        var inset: i32 = @intFromBool(c.frame_border);
                        // A borderless parent starts at the client origin
                        // until Move positions it at the outline origin.
                        if (c.outer == null and c.client_offset >= 0) inset += m.frame.thickness;
                        return m.popup(3, .{ .x = p.x - inset, .y = p.y - inset });
                    }
                    return m.activate(i);
                }
                try m.w.request(35, 2, &.{0}, "");
            }
        } else if (target == m.w.root) {
            if (button == 4 or button == 5) {
                if (button == 4 and m.desktop > 0) try m.changeDesktop(m.desktop - 1);
                if (button == 5 and m.desktop + 1 < m.count) try m.changeDesktop(m.desktop + 1);
            } else if (button == 2 and modifiers & 5 == 5) {
                // Shift-Control and button 2 display rio's version.
                m.menu.start(2, 0);
                m.menu.add(version, .version, 0);
                try m.menu.open(p.x, p.y);
            } else if (button == 3 or (button == 2 and m.count > 1)) {
                try m.popup(button, p);
            }
        }
    }
    fn find(m: *Manager, id: u32) ?usize {
        const i = m.findAny(id) orelse return null;
        return if (m.clients.items[i].state == .withdrawn) null else i;
    }
    fn findAny(m: *Manager, id: u32) ?usize {
        for (m.clients.items, 0..) |c, i| if (c.id == id) return i;
        return null;
    }
    fn property(m: *Manager, atom: u32, ty: u32, value: u32) !void {
        try m.w.request(18, 0, &.{ m.w.root, atom, ty, 32, 1, value }, "");
    }
    // The Xlib hint readers ask for a particular property type and
    // consume 32-bit items. Ignore differently typed properties even
    // when their first few bytes look like a window or hint flags.
    fn hint(m: *Manager, id: u32, atom: u32, ty: u32, words: u32) !Str {
        const reply = try m.q.ask(20, &.{ id, atom, ty, 0, words }, "");
        if (reply.msg[1] != 32 or X.word(&reply.msg, 8) != ty) return "";
        return reply.data;
    }
    fn holdMode(m: *Manager, id: u32) !bool {
        // manage.c:getiprop reads one XA_INTEGER from _9WM_HOLD_MODE.
        const value = try m.hint(id, m.atoms.hold, 19, 1);
        return value.len == 4 and X.word(value, 0) != 0;
    }
    fn select(m: *Manager, id: u32, active: bool) !void {
        const index = m.find(id) orelse return;
        const color: u32 = if (m.clients.items[index].hold)
            (if (active) @as(u32, 0x000099) else 0x005dbb)
        else
            (if (active) @as(u32, 0x55aaaa) else 0x9eeeee);
        try m.w.request(2, 0, &.{ id, 8, color }, "");
    }
    fn top(m: *Manager, i: usize) void {
        const client = m.clients.orderedRemove(i);
        m.keyboard.top(client.id);
        m.clients.appendAssumeCapacity(client);
    }
    // client.c active() changes focus history. Only an explicit top()
    // changes the order used by shuffle, even if the frame already rose.
    fn focus(m: *Manager, id: u32, mode: enum { raise, raised, initial, restore }) !void {
        if (m.keyboard.owner) |old| {
            if (old != m) {
                try old.focusProtocol(old.focused, false);
                try old.select(old.focused, false);
                old.focused = 0;
                try old.property(old.atoms.active, 33, 0);
            }
        }
        m.keyboard.owner = if (id != 0) m else null;
        const changed = m.focused != id;
        if (changed) {
            if (m.focused != 0) {
                try m.focusProtocol(m.focused, false);
                try m.select(m.focused, false);
            }
            m.focused = id;
            if (id != 0) {
                try m.select(id, true);
                if (m.findAny(id)) |i| {
                    m.keyboard.sequence += 1;
                    m.clients.items[i].activation = m.keyboard.sequence;
                }
            }
            try m.property(m.atoms.active, 33, id);
        }
        if (mode == .raise or mode == .raised) {
            if (m.findAny(id)) |i| m.top(i);
        }
        if ((mode == .raise or mode == .initial) and id != 0) try m.w.request(12, 0, &.{ id, 64, 0 }, "");
        // active() returns immediately for the current client. A prior
        // raise of an unmapped frame may have left X focus elsewhere.
        if (!changed and id != 0) return;
        try m.w.request(42, 1, &.{ if (id == 0) m.w.id + 32 else id, 0 }, "");
        if (changed and id != 0) try m.focusProtocol(id, true);
    }
    fn shuffle(m: *Manager, reverse: bool) !void {
        // Shift-Alt-Tab rotates rio's client list. The original lowers
        // the child within its frame, leaving the frame itself in place.
        const order = &m.keyboard.order;
        if (order.items.len < 2) return;
        if (reverse) {
            const id = order.pop().?;
            order.insertAssumeCapacity(0, id);
            return;
        }
        // Forward shuffle stops before the last link, even when that
        // link is a mapped client found by scanwins at startup.
        for (order.items[1..]) |id| {
            if (id == 0) continue;
            for (m.screens) |*screen| {
                const peer = &screen.manager;
                const i = peer.find(id) orelse continue;
                if (peer.clients.items[i].state == .mapped) return peer.focus(id, .raise);
                break;
            }
        }
    }
    // A desktop switch supplies its saved current (0 if none).
    // Other focus losses follow the current revert chain.
    fn fallback(m: *Manager, saved: ?u32) !void {
        const switching = saved != null;
        // Like client.c nofocus, skip clients that never held the focus.
        var previous: u32 = 0;
        var latest: u64 = 0;
        var next: u64 = 0;
        var owner = m;
        for (m.screens) |*screen| {
            for (screen.manager.clients.items) |*c| {
                if (c.state != .mapped) continue;
                const activation = c.activation;
                if (saved) |id| {
                    // switch_to_c can revert to an already visible
                    // window before switch_to resets current. A saved
                    // desktop client takes precedence when present.
                    if (c.id != id) c.activation = 0;
                    if (id != 0 and id != c.id) continue;
                }
                if (activation <= latest) {
                    next = @max(next, activation);
                    continue;
                }
                next = latest;
                owner = &screen.manager;
                previous = c.id;
                latest = activation;
            }
        }
        // switch_to only changes X input focus when a window leaves
        // the screen or the incoming desktop restores its saved client.
        if (switching and previous == 0) {
            if (m.keyboard.owner) |current| {
                if (current.find(current.focused)) |i| {
                    if (current.clients.items[i].state == .mapped) return;
                }
            }
        }
        // On hide, active() removes the new current from the revert
        // chain, then skips non-normal clients up to the next normal
        // one. Remapping a skipped dialog must not restore that link.
        // Withdrawal calls nofocus while the old current is still normal.
        const hiding = if (m.findAny(m.focused)) |i| m.clients.items[i].state == .hidden else false;
        if (!switching and (previous == 0 or hiding)) {
            for (m.screens) |*screen| {
                for (screen.manager.clients.items) |*c| {
                    if (c.desktop == m.desktop and c.state != .mapped and c.activation > next) c.activation = 0;
                }
            }
        }
        // nofocus deactivates current before calling active, which
        // deactivates it again when there is a client to revert to.
        if ((!switching or saved == 0) and previous != 0) {
            if (m.keyboard.owner) |current| {
                if (current.focused != previous) try current.focusProtocol(current.focused, false);
            }
        }
        try owner.focus(previous, .restore);
        if (saved == 0 and previous != 0 and m.keyboard.currents[m.desktop] != previous) {
            // The X focus survives, but this is not a saved current.
            owner.clients.items[owner.find(previous).?].activation = 0;
        }
    }
    fn setState(m: *Manager, id: u32, value: u32) !void {
        const state = m.atoms.state;
        try m.w.request(18, 0, &.{ id, state, state, 32, 2, value, 0 }, "");
        // main.c interns WM_STATE and then overwrites its atom with
        // _NET_WM_STATE. Preserve any actual EWMH ATOM list on the window.
        const net = m.atoms.net_state;
        const prop = m.q.ask(20, &.{ id, net, net, 0, 0 }, "") catch |err| switch (err) {
            error.WindowGone => return,
            else => return err,
        };
        const ty = X.word(&prop.msg, 8);
        if (ty == 0 or ty == net) try m.w.request(18, 0, &.{ id, net, net, 32, 2, value, 0 }, "");
    }
    fn show(m: *Manager, c: *Client, visible: bool) !void {
        try m.setState(c.id, if (visible) 1 else 3);
        if (!visible and m.frame.client == c.id) try m.frame.hide(m.w);
        if (visible) {
            c.state = .mapped;
        } else {
            if (c.state != .hidden) {
                c.state = .off_desktop;
                try m.rememberLabel(c);
            }
            c.unmaps += 1;
        }
        try m.w.request(if (visible) 8 else 10, 0, &.{c.id}, "");
    }
    fn changeDesktop(m: *Manager, desktop: u8) !void {
        if (desktop >= m.count or desktop == m.desktop) return;
        // menu.c saves the current client even if it withdraws while
        // another desktop is visible. Only destruction drops the entry.
        m.keyboard.currents[m.desktop] = if (m.keyboard.owner) |owner| owner.focused else 0;
        const current = m.keyboard.currents[desktop];
        var saved: u32 = 0;
        var withdrawn: ?*Manager = null;
        // Update every root before choosing the one client to reactivate.
        for (m.screens) |*screen| {
            const peer = &screen.manager;
            for (peer.clients.items) |*c| {
                switch (c.state) {
                    .hidden, .withdrawn => {
                        if (c.state == .withdrawn and c.id == current) withdrawn = peer;
                        // switch_to saves only the current client.
                        // An inactive owner remapped after a round trip
                        // must not regain its old place in the chain.
                        if (c.desktop == peer.desktop) c.activation = 0;
                        continue;
                    },
                    .mapped => if (c.desktop == desktop) continue,
                    .off_desktop => {
                        if (c.desktop != desktop) continue;
                        if (c.activation != 0) saved = c.id;
                    },
                }
                // switch_to saves one current client on the old desktop.
                // Other entries leave the revert chain when unmapped.
                if (c.state == .mapped and c.id != peer.focused) c.activation = 0;
                try peer.show(c, c.desktop == desktop);
            }
            peer.desktop = desktop;
            try peer.property(peer.atoms.current, 6, desktop);
        }
        m.menu.last[0] = desktop;
        try m.fallback(saved);
        // switch_to restores the logical current without calling
        // active() on a withdrawn client. Its later map does not get
        // WM_TAKE_FOCUS, but switching away still sends a loss.
        if (withdrawn) |peer| {
            m.keyboard.owner = peer;
            peer.focused = current;
        }
    }
    fn hide(m: *Manager, i: usize) !void {
        const c = &m.clients.items[i];
        if (c.state != .mapped) return;
        if (!m.history.push(c.id)) return;
        c.state = .hidden;
        try m.show(c, false);
        if (c.id == m.focused) {
            // hide sets IconicState before nofocus, so active skips
            // this client. Withdrawal changes state after nofocus.
            c.activation = 0;
            try m.fallback(null);
        }
    }
    fn activate(m: *Manager, i: usize) !void {
        const c = &m.clients.items[i];
        if (c.state != .mapped) {
            c.desktop = m.desktop;
            m.history.remove(c.id);
            try m.show(c, true);
        }
        try m.focus(c.id, .raise);
    }
    fn register(m: *Manager, id: u32) !void {
        if (m.findAny(id) != null) return;
        const entry = try m.registered.getOrPut(m.a, id);
        if (entry.found_existing) return;
        entry.value_ptr.* = .{ .desktop = m.desktop };
        // getclient reserves a shuffle position before the first map.
        try m.keyboard.order.append(m.a, id);
    }
    fn transientOwner(m: *Manager, id: u32) !u32 {
        const value = try m.hint(id, 68, 33, 1); // WM_TRANSIENT_FOR, WINDOW
        return if (value.len >= 4) X.word(value, 0) else 0;
    }
    fn ownerCurrent(m: *Manager, parent: u32) bool {
        // current is global in rio, including across X screens.
        const owner = m.keyboard.owner orelse return false;
        return parent != 0 and parent == owner.focused;
    }
    fn manage(m: *Manager, id: u32, already: bool, placement: ?X.Rect) !void {
        if (m.find(id)) |i| {
            // MapRequest on an iconic client uses unhidec. Only explicit
            // hides are on its list. EWMH activation still moves clients.
            const c = &m.clients.items[i];
            if (c.state == .off_desktop) return c.notHidden();
            if (c.state == .hidden) return m.activate(i);

            // A second MapRequest may already be queued when the first
            // maps the client. NormalState raises it without taking
            // focus unless it is a transient of the current client.
            try m.show(c, true);
            if (m.ownerCurrent(c.transient_for)) return m.focus(id, .raise);
            m.top(i);
            try m.w.request(12, 0, &.{ id, 64, 0 }, "");
            return;
        }
        const attr = try m.q.attributes(id);
        if (attr[27] != 0 or X.half(&attr, 12) != 1) return;
        // scanwins only manages viewable clients. Even an existing
        // IconicState waits for the application's first MapRequest.
        if (already and attr[26] != 2) return m.register(id);
        const prior = if (m.findAny(id)) |i| m.clients.orderedRemove(i) else null;
        const net = m.atoms.net_state;
        const legacy = try m.q.ask(20, &.{ id, net, net, 0, 2 }, "");
        const state = if (legacy.msg[1] == 32 and legacy.data.len >= 4) legacy.data else try m.q.property(id, m.atoms.state);
        // manage.c decides whether to hide before it waits for the New
        // sweep. Later WM_HINTS changes do not affect initial visibility.
        const iconic = blk: {
            if (placement != null) break :blk m.terminal_iconic;
            if (prior != null) break :blk false;
            if (state.len >= 4) break :blk X.word(state, 0) == 3;
            // XGetWMHints accepts the eight-word pre-ICCCM layout too.
            const hints = try m.hint(id, 35, 35, 9); // WM_HINTS
            break :blk hints.len >= 8 * 4 and X.word(hints, 8) == 3;
        };
        // manage.c reads WM_PROTOCOLS before New starts the sweep.
        // Neither placement nor a later remap refreshes the snapshot.
        const protocols = if (prior) |c|
            c.protocols
        else if (placement != null)
            m.terminal_protocols
        else
            try m.getProtocols(id);
        // event.c uses the last processed WM_TRANSIENT_FOR on remap.
        // Querying now could read a change queued after MapRequest.
        const parent = if (prior) |c| c.transient_for else try m.transientOwner(id);
        const normal = try m.hint(id, 40, 41, 18); // WM_NORMAL_HINTS, WM_SIZE_HINTS
        const hint_flags = Drag.Hints.normalFlags(normal);
        const flags = if (hint_flags != 0) hint_flags else 8;
        const fixed = flags & (2 | 8) != 0 or (flags & (16 | 32) == (16 | 32) and X.word(normal, 20) == X.word(normal, 28) and X.word(normal, 24) == X.word(normal, 32));
        // manage.c only places unpositioned clients. A fixed-size
        // transient receives focus if its owner was already current.
        // A completed New sweep already committed to placement before
        // any queued changes to WM_NORMAL_HINTS or WM_TRANSIENT_FOR.
        const place = placement != null or (prior == null and !already and !(fixed and (flags & 1 != 0 or (iconic and flags & 4 != 0) or parent != 0)));
        const class = if (prior == null and placement == null) try m.stringProperty(id, 67) else null;
        // New starts the command first. Only the next terminal-class
        // window waits for a sweep. Other programs map normally.
        var resize = if (prior) |c|
            c.hints.updated(normal)
        else if (placement != null)
            m.terminal_hints.updated(normal)
        else
            Drag.Hints.parse(normal);
        if (class != null and !already and m.placement_state.awaiting_class) {
            // XGetClassHint succeeds even for an empty XA_STRING.
            // In that case New is consumed without starting a sweep.
            m.placement_state.awaiting_class = false;
            if (std.mem.cutScalar(u8, class.?, 0)) |pair| {
                const name = std.mem.sliceTo(pair[1], 0);
                resize.terminal = std.mem.find(u8, name, "term") != null or std.mem.find(u8, name, "Term") != null or (eq(name, "Plan9") and eq(pair[0], "9term"));
                // USPosition can skip the sweep without changing the
                // terminal's minimum size or later resize behavior.
                if (resize.terminal and flags & (16 | 256) == 0) resize.min = .{ .x = 100, .y = 50 };
                if (resize.terminal and place and m.pending == null) {
                    m.terminal_hints = resize;
                    m.terminal_iconic = iconic;
                    m.terminal_protocols = protocols;
                    m.terminal_label = Client.classLabel(class);
                    m.pending = .new;
                    m.target = id;
                    try m.grabPointer(m.w.id + 13);
                    return;
                }
            }
        }
        const g = try m.q.dimensions(id);
        const border = X.half(&g, 20);
        // manage.c always creates a frame with BORDER on first map.
        // Only ConfigureRequest suppresses it for screen-sized windows.
        // A withdrawn client reuses its old frame on remap.
        const thickness: u32 = if (prior != null and prior.?.outer == null) 0 else m.frame.thickness;
        const frame: i32 = @intCast(thickness);
        var x = X.signed(&g, 12);
        var y = X.signed(&g, 14);
        // event.c remaps withdrawn clients at BORDER-1 inside the frame.
        var offset: i32 = 0;
        if (prior) |c| {
            offset = @as(i32, m.frame.thickness) - 1 - frame + @as(i32, @intFromBool(c.frame_border));
            x = c.origin.x + offset;
            y = c.origin.y + offset;
        }
        if (place and x == 0 and y == 0 and placement == null) {
            x = 20 * m.placement_state.cascade + frame;
            y = x;
            m.placement_state.cascade = @mod(m.placement_state.cascade + 1, 10);
        }
        try m.w.request(12, 0, &.{ id, 19, @bitCast(x - frame), @bitCast(y - frame), thickness }, "");
        var outer = X.Rect{ .x = x - frame, .y = y - frame, .width = @as(i32, X.half(&g, 16)) + 2 * frame, .height = @as(i32, X.half(&g, 18)) + 2 * frame };
        if (placement) |rect| {
            outer = .{ .x = rect.x, .y = rect.y, .width = rect.width + 2 * frame, .height = rect.height + 2 * frame };
            try rect.configure(m.w, id);
        }
        // The X server remaps save-set members if the manager dies, even
        // on SIGKILL where process cleanup cannot run.
        try m.w.request(6, 0, &.{id}, "");
        // PropertyChangeMask tracks 9term entering or leaving hold mode.
        // Enter and pointer motion reveal a crossing onto the native border.
        try m.w.request(2, 0, &.{ id, 1 << 11, (1 << 22) | (1 << 21) | 0x50 }, "");
        for (1..6) |button| try m.w.request(28, 0, &.{ id, 0x0100200c, 0, 0, 0x80000000 | @as(u32, @intCast(button)) }, "");
        if (prior == null) try m.register(id);
        const initial = if (m.registered.fetchRemove(id)) |saved| saved.value else Registration{ .desktop = m.desktop };
        try m.clients.append(m.a, .{
            .id = id,
            .desktop = if (prior) |c| c.desktop else initial.desktop,
            .activation = if (prior) |c| c.activation else 0,
            .border = if (prior) |c| c.border else initial.border orelse border,
            .hints = resize,
            .outer = if (thickness != 0) outer else null,
            // Only a terminal started via New inherits hold at startup.
            .hold = if (prior) |c| c.hold else resize.terminal and try m.holdMode(id),
            .protocols = protocols,
            .transient_for = parent,
            .client_offset = offset,
            .origin = .{ .x = x - offset, .y = y - offset },
            .frame_border = if (prior) |c| c.frame_border else false,
            .class_label = if (prior) |c| c.class_label else if (placement != null) m.terminal_label else Client.classLabel(class),
        });
        if (prior != null) m.keyboard.top(id);
        if (iconic and m.history.push(id)) {
            const hidden = &m.clients.items[m.clients.items.len - 1];
            hidden.state = .hidden;
            if (attr[26] == 2) try m.show(hidden, false) else try m.setState(id, 3);
        } else {
            try m.show(&m.clients.items[m.clients.items.len - 1], true);
            if ((prior == null and (m.frame.thickness == 3 or place)) or m.ownerCurrent(parent)) {
                // manage creates a frame above its siblings, but only
                // a later MapRequest calls top() on the client list.
                try m.focus(id, .initial);
            } else if (prior == null) {
                try m.focusProtocol(id, false);
            } else {
                // MapRaised in mapreq does not activate ordinary remaps.
                try m.w.request(12, 0, &.{ id, 64, 0 }, "");
            }
        }
        if (prior == null and resize.terminal) {
            const rect = placement orelse X.Rect{ .x = x - frame, .y = y - frame, .width = X.half(&g, 16), .height = X.half(&g, 18) };
            try m.sendConfig(id, rect, frame);
        }
    }
    fn forget(m: *Manager, id: u32, unmap: bool) !void {
        if (!unmap) {
            _ = m.registered.remove(id);
            _ = m.keyboard.remove(id);
            for (&m.keyboard.currents) |*saved| {
                if (saved.* == id) saved.* = 0;
            }
        }
        if (m.target == id and m.pending == .new) return m.cancel();
        const i = m.findAny(id) orelse return;
        if (unmap and m.clients.items[i].state == .withdrawn) return;
        if (unmap and m.clients.items[i].unmaps > 0) {
            m.clients.items[i].unmaps -= 1;
            return;
        }
        if (m.frame.client == id) try m.frame.hide(m.w);
        if (m.target == id) try m.cancel();
        m.history.remove(id);
        const client = &m.clients.items[i];
        switch (client.state) {
            .hidden => client.desktop = m.desktop,
            .off_desktop => client.notHidden(),
            else => {},
        }
        if (unmap) {
            // WithdrawnState keeps the original protocol list until
            // DestroyNotify. A later MapRequest reuses the client.
            const c = &m.clients.items[i];
            c.state = .withdrawn;
            try m.w.request(6, 1, &.{id}, "");
            // The reference continues to observe properties while withdrawn.
            try m.w.request(2, 0, &.{ id, 1 << 11, 1 << 22 }, "");
            try m.w.request(29, 0, &.{ id, 0x8000 }, "");
            // Reparenting to the root leaves a borderless client at
            // the logical origin. The old frame retains that position.
            if (c.embedded) {
                try c.returnToRoot(m.w);
                c.embedded = false;
            }
            try m.w.request(12, 0, &.{ id, 19 | 64, @bitCast(c.origin.x), @bitCast(c.origin.y), 0, 0 }, "");
            try m.setState(id, 0);
        } else _ = m.clients.orderedRemove(i);
        if (m.focused == id) try m.fallback(null);
    }
    fn configure(m: *Manager, msg: Str) !void {
        const id = X.word(msg, 8);
        var mask = X.half(msg, 26) & 127;
        var x = X.signed(msg, 16);
        var y = X.signed(msg, 18);
        // event.c drops CWSibling and only raises for Above.
        const raise = mask & 64 != 0 and msg[1] == 0;
        var border: u16 = 0;
        const g = try m.q.dimensions(id);
        const width = if (mask & 4 != 0) X.half(msg, 20) else X.half(&g, 16);
        const height = if (mask & 8 != 0) X.half(msg, 22) else X.half(&g, 18);
        const frame: u16 = if (width >= m.w.root_width and height >= m.w.root_height) 0 else m.frame.thickness;
        if (m.findAny(id)) |i| {
            const c = &m.clients.items[i];
            c.unset_size &= ~mask;
            c.border = frame;
            // CWBorderWidth sets a one-pixel border on the frame, even
            // for a request of zero. Subsequent requests retain it.
            if (mask & 16 != 0) c.frame_border = true;
            if (c.state == .withdrawn) {
                if (mask & 1 != 0) c.origin.x = x;
                if (mask & 2 != 0) c.origin.y = y;
                // The unmapped child is now on the root, but still
                // receives the frame-relative ConfigureWindow request.
                x = c.border;
                y = c.border;
            } else {
                const delta = @as(i32, X.half(&g, 20)) - c.client_offset;
                if (mask & 1 == 0) x = X.signed(&g, 12) + delta;
                if (mask & 2 == 0) y = X.signed(&g, 14) + delta;
                c.client_offset = @intFromBool(c.frame_border);
                border = c.border;
                x += c.client_offset - border;
                y += c.client_offset - border;
            }
            mask |= 3;
        } else {
            try m.register(id);
            m.registered.getPtr(id).?.border = frame;
            // configurereq calls top() for Above before checking for
            // a frame. An unmapped client changes order without focus.
            if (raise) m.keyboard.top(id);
        }
        mask = (mask & 15) | 16;
        if (raise and m.find(id) != null) mask |= 64;
        const values = [_]u32{ @bitCast(x), @bitCast(y), X.half(msg, 20), X.half(msg, 22), border, X.word(msg, 12), msg[1] };
        var req: [9]u32 = undefined;
        req[0] = id;
        req[1] = mask;
        var n: usize = 2;
        for (values, 0..) |v, i| if (mask & (@as(u16, 1) << @intCast(i)) != 0) {
            req[n] = v;
            n += 1;
        };
        try m.w.request(12, 0, req[0..n], "");
        // A withdrawn client still has a frame in configurereq. Above
        // makes it current even though X will reject the focus request.
        if (raise and m.findAny(id) != null) try m.focus(id, .raised);
    }
    fn cleanup(m: *Manager) !void {
        try m.cancel();
        var pending = m.registered.iterator();
        while (pending.next()) |entry| {
            if (entry.value_ptr.border) |border| try m.w.request(12, 0, &.{ entry.key_ptr.*, 16, border }, "");
        }
        // cleanup in main.c reparents iconic clients first, then normal
        // clients. Both groups end up above withdrawn windows.
        for ([_]bool{ false, true }) |mapped| {
            for (m.clients.items) |c| {
                if ((c.state == .mapped) != mapped) continue;
                if (c.state == .withdrawn) {
                    try m.w.request(12, 0, &.{ c.id, 16, c.border }, "");
                    continue;
                }
                const keep_hidden = m.restarting and c.state == .hidden;
                if (!keep_hidden and c.state != .mapped) try m.w.request(8, 0, &.{c.id}, "");
                if (c.embedded) {
                    try c.returnToRoot(m.w);
                    try m.w.request(12, 0, &.{ c.id, 16, c.border }, "");
                } else if (m.q.dimensions(c.id) catch null) |g| {
                    // Return the native border to the client's original outer
                    // origin. The next manager adopts that same origin.
                    const dx = @as(i32, X.half(&g, 20)) - c.client_offset;
                    try m.w.request(12, 0, &.{ c.id, 19 | 64, @bitCast(X.signed(&g, 12) + dx), @bitCast(X.signed(&g, 14) + dx), c.border, 0 }, "");
                }
                // On restart the reference leaves hidden clients in
                // the save set. X maps them on disconnect so scanwins
                // can adopt them again with their saved IconicState.
                if (!keep_hidden) {
                    try m.w.request(19, 0, &.{ c.id, m.atoms.state }, "");
                    try m.w.request(6, 1, &.{c.id}, "");
                }
            }
        }
        try m.w.request(2, 0, &.{ m.w.root, 1 << 14, 0 }, "");
        for ([_]u32{ m.atoms.active, m.atoms.number, m.atoms.current }) |atom| try m.w.request(19, 0, &.{ m.w.root, atom }, "");
        try m.w.request(42, 1, &.{ 1, 0 }, "");
        try m.w.request(43, 0, &.{}, "");
        try m.w.output.interface.flush();
        while (true) {
            const reply = try m.w.input.interface.take(32);
            if (reply[0] == 1) break;
        }
    }
    fn reparent(m: *Manager, id: u32, parent: u32) !void {
        if (parent == m.w.root) {
            if (m.transfer) |*transfer| transfer.remap = true;
            if (m.findAny(id)) |i| m.clients.items[i].embedded = false;
            return m.register(id);
        }
        if (m.findAny(id)) |i| {
            const c = &m.clients.items[i];
            // An implicit unmap makes withdraw() put the window back
            // at its saved root origin. An already withdrawn client
            // may leave the root and register anew on its return.
            if (m.transfer != null) return c.returnToRoot(m.w);
            if (c.state != .withdrawn) {
                c.embedded = true;
                return m.w.request(12, 0, &.{ id, 16, 0 }, "");
            }
        }
        try m.forget(id, false);
    }
    // enter() and focusin() promote the owner of a child that took
    // the pointer or keyboard via NotifyNonlinearVirtual.
    fn focusOwner(m: *Manager, window: u32) !void {
        if (window == m.focused) return;
        const i = m.find(window) orelse return;
        if (m.clients.items[i].state == .mapped) try m.focus(window, .raise);
    }
    fn event(m: *Manager, msg: Str) !?Result {
        m.keyboard.timestamp = switch (msg[0] & 127) {
            2, 4, 5, 7 => X.word(msg, 4),
            else => 0,
        };
        const id = X.word(msg, 8);
        if (m.transfer) |transfer| {
            // FocusOut may intervene before the server reports the
            // change of parent. Ignore unrelated or synthetic events.
            const related = switch (msg[0]) {
                10 => true,
                20, 21 => id == transfer.id,
                else => false,
            };
            if (!related or X.half(msg, 2) != transfer.sequence) m.transfer = null;
        }
        if (m.debug) std.debug.print("rio: screen {d} event {d} window 0x{x}\n", .{ m.screen, msg[0] & 127, id });
        switch (msg[0] & 127) {
            0 => if (msg[1] == 8 and msg[10] == 42) {
                std.debug.print("rio: X_SetInputFocus(0x{x}): BadMatch (invalid parameter attributes)\n", .{X.word(msg, 4)});
            },
            1 => if (msg[1] != 0) {
                if (m.menu.n != 0) {
                    try m.menu.close();
                    return null;
                }
                const deferred_client = if (m.pending == .new) m.target else 0;
                try m.cancel();
                if (deferred_client != 0) try m.manage(deferred_client, false, null);
            },
            2 => if (m.tabcode != 0 and msg[1] == m.tabcode and X.half(msg, 28) & 8 != 0)
                try m.shuffle(X.half(msg, 28) & 1 != 0),
            4, 5, 6, 7 => {
                // menuhit receives coordinates relative to the menu.
                // X reports (0,0) there when the pointer crosses screens.
                const p: Point = if (m.menu.n != 0 and id != m.w.root and msg[30] == 0 and msg[0] & 127 != 7)
                    .{ .x = m.menu.x + 2, .y = m.menu.y + 2 }
                else
                    .{ .x = X.signed(msg, 20), .y = X.signed(msg, 22) };
                // Original devdraw forwards unused terminal buttons to the
                // root via XSendEvent with CurrentTime. The original press
                // was already dispatched to this active client.
                if (msg[0] == (128 | 4) and msg[1] == 3 and X.word(msg, 4) == 0 and X.word(msg, 12) == m.w.root and m.pending == null) {
                    if (m.find(m.focused)) |i| {
                        const r = m.clients.items[i].outer orelse return null;
                        if (p.x >= r.x and p.x < r.x + r.width and p.y >= r.y and p.y < r.y + r.height) return null;
                    }
                }
                switch (msg[0] & 127) {
                    4 => try m.press(msg[1], m.frame.owner(m.w, X.word(msg, 12)), m.frame.owner(m.w, X.word(msg, 16)), p, X.half(msg, 28)),
                    5 => try m.release(msg[1], p, m.frame.owner(m.w, X.word(msg, 16)), X.half(msg, 28), X.word(msg, 4)),
                    else => {
                        const target = X.word(msg, 12);
                        if (msg[0] & 127 == 7 and msg[30] == 1 and msg[1] == 4) // EnterNotify, NotifyGrab
                            try m.focusOwner(target);
                        if (m.menu.n != 0) {
                            try m.menu.motion(p.x, p.y);
                        } else if (m.drag) |*drag| {
                            if (m.chord_end == null) try drag.motion(m.w, p);
                        } else if (m.pending == null and msg[0] & 127 == 6) {
                            // event.c sets the cursor on motion. Simply
                            // entering an active frame after a drag or a
                            // canceled menu leaves the arrow in place.
                            if (m.find(m.frame.owner(m.w, target))) |i| {
                                const c = &m.clients.items[i];
                                if (c.outer) |r| try m.frame.motion(m.w, target, r, p, c.framePoint(p));
                            }
                        }
                    },
                }
            },
            8 => try m.frame.leave(m.w, X.word(msg, 12)),
            9 => if (msg[1] == 4) try m.focusOwner(X.word(msg, 4)), // FocusIn
            12 => if (X.word(msg, 4) == m.w.id and X.half(msg, 16) == 0) try m.menu.expose(),
            16 => if (msg[22] == 0 and X.word(msg, 4) == m.w.root) try m.register(id),
            17 => try m.forget(id, false),
            18 => {
                if (m.find(id)) |i| {
                    const c = &m.clients.items[i];
                    if (msg[0] == 18 and c.state == .mapped and c.unmaps == 0)
                        m.transfer = .{ .id = id, .sequence = X.half(msg, 2) };
                }
                try m.forget(id, true);
            },
            20 => {
                if (m.transfer != null and m.transfer.?.remap) {
                    // A direct transfer to the root leaves the client
                    // visible in WithdrawnState with no border to restore.
                    if (m.findAny(id)) |i| m.clients.items[i].border = 0;
                    try m.w.request(8, 0, &.{id}, "");
                } else try m.manage(id, false, null);
                m.transfer = null;
            },
            21 => if (msg[20] == 0 and X.word(msg, 4) == m.w.root) try m.reparent(id, X.word(msg, 12)),
            22 => if (m.find(id)) |i| {
                const b: i32 = X.half(msg, 24);
                const c = &m.clients.items[i];
                const previous = c.outer;
                const delta = b - c.client_offset;
                c.origin = .{ .x = X.signed(msg, 16) + delta, .y = X.signed(msg, 18) + delta };
                c.outer = if (b == m.frame.thickness) .{ .x = X.signed(msg, 16), .y = X.signed(msg, 18), .width = X.half(msg, 20) + 2 * b, .height = X.half(msg, 22) + 2 * b } else null;
                // Raising the resized client may report its new
                // rectangle again without changing the frame.
                if (m.frame.client == id and !std.meta.eql(previous, c.outer)) try m.frame.hide(m.w);
                if (c.retained_cursor) |p| {
                    c.retained_cursor = null;
                    if (c.outer) |r| try m.frame.motion(m.w, id, r, p, c.framePoint(p));
                }
            },
            23 => try m.configure(msg),
            27 => std.debug.print("It must be the warlock Krill!\n", .{}),
            29, 30, 31 => {
                const kind = switch (msg[0] & 127) {
                    29 => "SelectionClear",
                    30 => "SelectionRequest",
                    else => "SelectionNotify",
                };
                std.debug.print("rio: {s} (this should not happen)\n", .{kind});
            },
            28 => if (id == 68) {
                const window = X.word(msg, 4);
                if (m.findAny(window)) |i| {
                    m.clients.items[i].transient_for = try m.transientOwner(window);
                }
            } else if (id == 40) {
                const window = X.word(msg, 4);
                if (m.find(window)) |i| {
                    const c = &m.clients.items[i];
                    c.hints = c.hints.updated(try m.hint(window, 40, 41, 18));
                }
            } else if (id == 37 or id == 39) {
                if (m.find(X.word(msg, 4))) |i| {
                    const c = &m.clients.items[i];
                    if (c.state == .off_desktop) try m.rememberLabel(c);
                }
            } else if (id == m.atoms.hold) {
                const window = X.word(msg, 4);
                if (m.findAny(window)) |i| {
                    m.clients.items[i].hold = try m.holdMode(window);
                    // An inactive frame keeps its color until focus changes.
                    if (window == m.focused) try m.select(window, true);
                }
            },
            33 => {
                const window = X.word(msg, 4);
                const value = X.word(msg, 12);
                if (id == m.atoms.exit) return .exit;
                if (id == m.atoms.restart) return .restart;
                if (id == m.atoms.current and value < m.count) try m.changeDesktop(@intCast(value));
                if (id == m.atoms.change and (msg[1] != 32 or value != 3 or (m.findAny(window) == null and !m.registered.contains(window)))) {
                    std.debug.print("rio: WM_CHANGE_STATE: format {d} data {d} w 0x{x}\n", .{ msg[1], @as(i32, @bitCast(value)), window });
                    return null;
                }
                if (m.find(window)) |i| {
                    if (id == m.atoms.active) {
                        // Explicit EWMH activation can reclaim X focus
                        // even when rio already considers this client current.
                        const current = m.focused == window;
                        try m.activate(i);
                        if (current) try m.w.request(42, 1, &.{ window, 0 }, "");
                    }
                    if (id == m.atoms.change and value == 3) try m.hide(i);
                }
            },
            else => {},
        }
        return null;
    }
    fn start(m: *Manager, conn: *const Window) !void {
        const w = m.w;
        m.menu_labels = .init(m.a);
        errdefer m.menu_labels.deinit();
        errdefer m.clients.deinit(m.a);
        errdefer m.registered.deinit(m.a);
        // Only one client can select SubstructureRedirect on a root.
        try w.request(2, 0, &.{ w.root, 1 << 11, 0x18200c }, "");
        (X.Query{ .w = w, .a = m.a }).sync() catch return error.ManagerAlreadyRunning;
        errdefer m.cleanup() catch {};
        if (m.grey) {
            // Tile the root with one staggered black dot per four pixels.
            const tile = w.id + 6;
            const gc = w.id + 7;
            try w.request(53, 24, &.{ tile, w.root, 4 | (2 << 16) }, "");
            try w.request(55, 0, &.{ gc, tile, 4, 0xffffff }, "");
            try w.request(70, 0, &.{ tile, gc, 0, 4 | (2 << 16) }, "");
            try w.request(56, 0, &.{ gc, 4, 0 }, "");
            try w.request(64, 0, &.{ tile, gc, 0, 2 | (1 << 16) }, "");
            try w.request(2, 0, &.{ w.root, 1, tile }, "");
            try w.request(60, 0, &.{gc}, "");
            try w.request(54, 0, &.{tile}, "");
        } else if (w.root == conn.root) {
            // main.c invokes xsetroot on DISPLAY, leaving other roots alone.
            try w.request(2, 0, &.{ w.root, 2, 0x4d4d4d }, "");
        }
        if (m.grey or w.root == conn.root) try w.request(61, 0, &.{ w.root, 0, 0 }, "");
        // A mapped InputOnly focus sink keeps typing out of other clients
        // while no window is active (PointerRoot would send it under the mouse).
        try w.request(1, 0, &.{ w.id + 32, w.root, 0xffffffff, 0x10001, 2 << 16, 0, 1 << 9, 1 }, "");
        try w.request(8, 0, &.{w.id + 32}, "");
        if (m.screen == 0) try m.focus(0, .restore);
        const first = w.min_keycode;
        const count: u32 = @as(u32, w.max_keycode) - first + 1;
        const map = try m.q.ask(101, &.{first | (count << 8)}, "");
        const step = @as(usize, map.msg[1]) * 4;
        if (step > 0 and map.data.len >= count * step) for (0..count) |offset| {
            if (X.word(map.data, offset * step) != 0xff09) continue;
            m.tabcode = first + @as(u8, @intCast(offset));
            for ([_]u32{ 8, 9 }) |mask|
                try w.request(33, 0, &.{ w.root, mask | (@as(u32, m.tabcode) << 16) | (1 << 24), 1 }, "");
            break;
        };
        try Drag.init(w, m.frame.thickness == 3);
        try Frame.init(w);
        if (m.screen == 0) try w.request(22, 0, &.{ w.id, m.atoms.running, 0 }, "");
        try m.property(m.atoms.number, 6, m.count);
        try m.property(m.atoms.current, 6, 0);
        var ids = try m.q.children(w.root);
        while (ids.len >= 4) : (ids = ids[4..]) {
            const id = X.word(ids, 0);
            // Our private X connections each have an unmapped drawable.
            // These aren't application clients in scanwins.
            if (id == conn.id or id == w.id or id == m.q.w.id) continue;
            m.manage(id, true, null) catch |err| if (err != error.WindowGone) return err;
        }
        // scanwins includes this root's unmapped sweep window.
        try m.keyboard.order.append(m.a, 0);
    }
};

// Each root has an event connection and a query connection. A synchronous
// query must never drain events queued for a different screen.
const Screen = struct {
    events: Window,
    queries: Window,
    manager: Manager,
    fn close(screen: *Screen) void {
        screen.manager.cleanup() catch {};
        screen.manager.menu_labels.deinit();
        screen.manager.clients.deinit(screen.manager.a);
        screen.manager.registered.deinit(screen.manager.a);
        screen.events.close();
        screen.queries.close();
    }
};
var stop_requested = std.atomic.Value(bool).init(false);
fn requestStop(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .monotonic);
}

fn pointerGrabbed(screens: []const Screen) bool {
    for (screens) |*screen| {
        if (screen.manager.menu.n != 0 or screen.manager.pending != null) return true;
    }
    return false;
}

fn dispatch(screens: []Screen, arena: *std.heap.ArenaAllocator) !Result {
    // In C, menuhit, selectwin and sweepdrag wait for pointer events
    // on one display connection. Defer property changes alongside client
    // requests and keyboard events, even on screens without the grab.
    const Deferred = struct { manager: *Manager, msg: X.Message };
    const a = screens[0].manager.a;
    var queue: std.ArrayList(Deferred) = .empty;
    defer queue.deinit(a);
    var head: usize = 0;
    var fds: [255]std.posix.pollfd = undefined;
    while (true) {
        if (stop_requested.load(.monotonic)) return .exit;
        _ = arena.reset(.retain_capacity);
        var status: i32 = 0;
        while (true) {
            const child = std.posix.system.waitpid(-1, &status, std.posix.W.NOHANG);
            if (std.posix.errno(child) != .SUCCESS or child == 0) break;
        }
        var buffered = false;
        for (screens, 0..) |*screen, i| {
            const w = &screen.events;
            try w.output.interface.flush();
            buffered = buffered or w.input.interface.bufferedLen() != 0;
            fds[i] = .{ .fd = w.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 };
        }
        // A deferred MapRequest can itself start a new terminal sweep.
        if (head < queue.items.len and !pointerGrabbed(screens)) {
            const next = queue.items[head];
            head += 1;
            if (head == queue.items.len) {
                queue.clearRetainingCapacity();
                head = 0;
            }
            if (next.manager.event(&next.msg) catch |err| switch (err) {
                error.WindowGone => continue,
                else => return err,
            }) |result| return result;
            continue;
        }
        _ = try std.posix.poll(fds[0..screens.len], if (buffered) 0 else 100);
        for (screens, 0..) |*screen, i| {
            const w = &screen.events;
            if (fds[i].revents == 0 and w.input.interface.bufferedLen() == 0) continue;
            var msg: X.Message = undefined;
            try w.input.interface.readSliceAll(&msg);
            switch (msg[0] & 127) {
                2, 9, 16, 17, 18, 20, 21, 23, 28, 33 => if (pointerGrabbed(screens)) {
                    try queue.append(a, .{ .manager = &screen.manager, .msg = msg });
                    continue;
                },
                else => {},
            }
            if (screen.manager.event(&msg) catch |err| switch (err) {
                error.WindowGone => continue,
                else => return err,
            }) |result| return result;
            if (head < queue.items.len and !pointerGrabbed(screens)) break;
        }
    }
}

pub fn run(io: std.Io, a: Alloc, env: *const std.process.Environ.Map, self: Str, argv: []const [:0]const u8, direct: bool) !u8 {
    return runManager(io, a, env, self, argv, direct) catch |err| {
        switch (err) {
            error.Usage => std.debug.print("usage: rio [-grey] [-font fname] [-s] [-term prog] [-version] [-virtuals num] [exit|restart]\n", .{}),
            error.ManagerAlreadyRunning => std.debug.print("rio: it looks like there's already a window manager running;  rio not started\n", .{}),
            error.BadFont => std.debug.print("rio: warning: can't find a font\n", .{}),
            else => return err,
        }
        return 1;
    };
}

fn runManager(io: std.Io, a: Alloc, env: *const std.process.Environ.Map, self: Str, argv: []const [:0]const u8, direct: bool) anyerror!u8 {
    const args = if (direct) argv else argv[1..];
    var count: u8 = 1;
    var grey = false;
    var scrolling = false;
    var term: ?Str = null;
    var font: ?Str = null;
    var action: ?Result = null;
    var live_resize = false;
    var debug = false;
    var nostalgia = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (action) |cmd| {
            if (eq(arg, @tagName(cmd))) continue;
            return error.Usage;
        }
        if (eq(arg, "-help") or eq(arg, "--help")) {
            std.debug.print("usage: rio [-s] [-grey] [-debug] [-nostalgia] [-font file] [-term command] [-virtuals count] [exit | restart]\n", .{});
            if (@import("builtin").os.tag == .windows) std.debug.print("rio manages regular windows on this desktop, including already open applications.\n" ++
                "Right-click the gray desktop for the window menu. For New, drag with the right button.\n" ++
                "On a border, drag with left or middle to resize, right to move.\n" ++
                "Add -live to resize windows during border drags.\n" ++
                "Run 'rio restart' to refresh management without retiling windows.\n" ++
                "Run 'rio exit' or press Q with the desktop focused to restore windows and quit.\n", .{});
            return 0;
        }
        if (eq(arg, "-version")) {
            std.debug.print(version ++ "\n", .{});
            return 0;
        } else if (eq(arg, "-term") or eq(arg, "-font")) {
            i += 1;
            if (i == args.len) return error.Usage;
            if (eq(arg, "-font")) font = args[i] else term = args[i];
        } else if (eq(arg, "-virtuals")) {
            i += 1;
            if (i >= args.len) return error.Usage;
            const value = std.fmt.parseInt(i32, args[i], 10) catch 0;
            if (value < 0 or value > 12) {
                std.debug.print("rio: wrong number of virtual displays, defaulting to 4\n", .{});
                count = 4;
            } else count = @intCast(@max(1, value));
        } else if (eq(arg, "-nostalgia")) {
            nostalgia = true;
        } else if (eq(arg, "-debug")) {
            debug = true;
        } else if (eq(arg, "-live") and @import("builtin").os.tag == .windows) {
            live_resize = true;
        } else if (eq(arg, "-grey")) grey = true else if (eq(arg, "-s")) scrolling = true else if (eq(arg, "exit") or eq(arg, "restart")) {
            action = if (eq(arg, "exit")) .exit else .restart;
        } else return error.Usage;
    }
    if (@import("builtin").os.tag == .windows) return @import("winrio.zig").run(io, a, env, term, font, grey, scrolling, live_resize, nostalgia, debug, count, if (action) |cmd| if (cmd == .exit) @as(usize, 7) else 8 else null);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var conn: Window = undefined;
    conn.openHidden(io, a, env) catch |err| {
        if (err == error.OutOfMemory) return err;
        const reason = switch (err) {
            error.FileNotFound, error.ConnectionRefused, error.Overflow => "Connection refused",
            error.NoDisplay, error.NotLocal, error.InvalidCharacter => switch (@import("builtin").os.tag) {
                .openbsd, .netbsd, .freebsd, .macos => "Undefined error: 0",
                else => "Success",
            },
            else => @errorName(err),
        };
        std.debug.print("rio: can't open display: {s}\n\n", .{reason});
        return 1;
    };
    var connected = true;
    defer if (connected) conn.close();
    const q = X.Query{ .w = &conn, .a = arena.allocator() };
    const atoms = try Atoms.init(q);
    if (action) |cmd| {
        try conn.request(25, 0, &.{ conn.root, 0x100001, 33 | (32 << 8), conn.root, if (cmd == .exit) atoms.exit else atoms.restart, 0, 0, 0, 0, 0 }, "");
        try q.sync();
        return 0;
    }
    const screens = try a.alloc(Screen, conn.screen_count);
    defer a.free(screens);
    stop_requested.store(false, .monotonic);
    const signals = [_]std.posix.SIG{ .TERM, .INT, .HUP };
    var old: [signals.len]std.posix.Sigaction = undefined;
    for (signals, &old) |sig, *saved| {
        std.posix.sigaction(sig, null, saved);
        if (saved.handler.handler == @as(@TypeOf(saved.handler.handler), @ptrFromInt(1))) continue;
        std.posix.sigaction(sig, &.{ .handler = .{ .handler = requestStop }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    }
    defer for (signals, &old) |sig, *saved| std.posix.sigaction(sig, saved, null);
    {
        var history: History = .{};
        // b2menu and b3menu each remember one row across all X screens.
        var last_rows = [2]usize{ 0, 0 };
        var keyboard: Focus = .{};
        defer keyboard.order.deinit(a);
        var placement_state: Placement = .{};
        var started: usize = 0;
        defer for (screens[0..started]) |*screen| screen.close();
        for (screens, 0..) |*screen, index| {
            const n: u8 = @intCast(index);
            try screen.events.openScreen(io, a, env, n);
            errdefer screen.events.close();
            try screen.queries.openScreen(io, a, env, n);
            errdefer screen.queries.close();
            screen.manager = .{ .placement_state = &placement_state, .history = &history, .keyboard = &keyboard, .screens = screens, .a = a, .w = &screen.events, .q = .{ .w = &screen.queries, .a = arena.allocator() }, .atoms = atoms, .count = count, .grey = grey, .scrolling = scrolling, .term = term, .env = env, .screen = n, .menu = try Menu.init(&screen.events, arena.allocator(), &font, &last_rows) };
            screen.manager.debug = debug;
            if (nostalgia) screen.manager.frame.thickness = 3;
            try screen.manager.start(&conn);
            started += 1;
        }
        // CreateNotify registers the menu windows after all scans.
        try keyboard.order.appendNTimes(a, 0, screens.len);
        if (try dispatch(screens, &arena) == .exit) {
            if (!stop_requested.load(.monotonic)) return 0;
            std.debug.print("rio: exiting on signal\n", .{});
            return 1;
        }
        for (screens) |*screen| screen.manager.restarting = true;
    }
    // Release every selection and root event mask before the new
    // instance claims them. Preserve both "rio" and "9 rio" invocation.
    conn.close();
    connected = false;
    const restart = try a.alloc(Str, argv.len + 1);
    defer a.free(restart);
    restart[0] = self;
    for (argv, 1..) |arg, index| restart[index] = arg;
    std.debug.print("*** rio restarting ***\n", .{});
    return std.process.replace(io, .{ .argv = restart, .environ_map = env });
}

test {
    _ = @import("riomonitors.zig");
}
