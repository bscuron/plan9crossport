// Retain X11 CLIPBOARD text when its producer exits. Use an unmapped
// drawable and the core selection protocol, without linking against Xlib.
const std = @import("std");
const Window = @import("xwindow.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const string = 31;
const atom = 4;
const none = 0;
const Message = [32]u8;
fn word(msg: Str, i: usize) u32 {
    return std.mem.readInt(u32, msg[i..][0..4], .little);
}
fn receive(w: *Window) !Message {
    var bytes: Message = undefined;
    try w.input.interface.readSliceAll(&bytes);
    if (bytes[0] == 0) return error.XRequestFailed;
    return bytes;
}
fn intern(w: *Window, name: Str) !u32 {
    try w.request(16, 0, &.{@intCast(name.len)}, name);
    try w.output.interface.flush();
    const msg = try receive(w);
    if (msg[0] != 1 or word(&msg, 4) != 0) return error.BadAtom;
    return word(&msg, 8);
}
const Clipboard = struct {
    a: Alloc,
    w: *Window,
    selection: u32,
    utf8: u32,
    targets: u32,
    text: u32,
    compound: u32,
    property: u32,
    values: std.ArrayList(u8) = .empty,
    private_pasteboard: bool = false,
    fn init(a: Alloc, w: *Window) !Clipboard {
        return .{ .a = a, .w = w, .selection = try intern(w, "CLIPBOARD"), .utf8 = try intern(w, "UTF8_STRING"), .targets = try intern(w, "TARGETS"), .text = try intern(w, "TEXT"), .compound = try intern(w, "COMPOUND_TEXT"), .property = try intern(w, "_PLAN9_SNARF") };
    }
    fn send(c: *Clipboard, msg: Str) !void {
        const requestor = word(msg, 12);
        const target = word(msg, 20);
        const requested = word(msg, 24);
        var property = if (requested == none) target else requested;
        const w = c.w;
        if (word(msg, 16) != c.selection) {
            property = none;
        } else if (target == c.targets) {
            try w.request(18, 0, &.{ requestor, property, atom, 32, 5, c.targets, string, c.utf8, c.text, c.compound }, "");
        } else if (target == string or target == c.utf8 or target == c.text or target == c.compound) {
            const bytes = c.values.items;
            try w.request(18, 0, &.{ requestor, property, target, 8, @intCast(bytes.len) }, bytes);
        } else property = none;
        // SendEvent(event mask None) routes SelectionNotify to the requestor.
        try w.request(25, 0, &.{ requestor, 0, 31, word(msg, 4), requestor, word(msg, 16), target, property, 0, 0 }, "");
        try w.output.interface.flush();
    }
    fn fetch(c: *Clipboard, target: u32) !bool {
        const w = c.w;
        try w.request(24, 0, &.{ w.id, c.selection, target, c.property, 0 }, "");
        try w.output.interface.flush();
        var pending = false;
        while (try w.waitEvent(1000)) {
            const msg = try receive(w);
            switch (msg[0] & 127) {
                30 => try c.send(&msg),
                31 => {
                    if (word(&msg, 12) != c.selection or word(&msg, 16) != target or pending) continue;
                    if (word(&msg, 20) != c.property) return false;
                    try w.request(20, 1, &.{ w.id, c.property, 0, 0, @intCast(w.limit / 4 - 6) }, "");
                    try w.output.interface.flush();
                    pending = true;
                },
                1 => {
                    if (!pending) return error.UnexpectedReply;
                    const bytes = @as(usize, word(&msg, 4)) * 4;
                    const n = word(&msg, 16);
                    const kind = word(&msg, 8);
                    if (bytes > w.limit - 24 or n > bytes or word(&msg, 12) != 0 or msg[1] != 8 or (kind != string and kind != c.utf8 and kind != c.text)) {
                        try w.input.interface.discardAll(bytes);
                        return false;
                    }
                    try c.values.resize(c.a, n);
                    try w.input.interface.readSliceAll(c.values.items);
                    try w.input.interface.discardAll(bytes - n);
                    return true;
                },
                else => {},
            }
        }
        if (pending) return error.XTimeout;
        return false;
    }
    fn take(c: *Clipboard) !void {
        const found = try c.fetch(c.utf8) or try c.fetch(string);
        if (@import("builtin").os.tag == .macos and found) {
            const board = try @import("cocoa.zig").Pasteboard.init(c.private_pasteboard);
            defer board.deinit();
            try board.write(c.values.items);
        }
        try c.w.request(22, 0, &.{ c.w.id, c.selection, 0 }, "");
        try c.w.output.interface.flush();
    }
};
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    if (args.len > 1 or (args.len == 1 and !std.mem.eql(u8, args[0], "-v"))) return error.Usage;
    if (@import("builtin").os.tag == .windows) return @import("winclip.zig").run(io, a, args.len == 1, out);
    var w: Window = undefined;
    try w.openHidden(io, a, env);
    defer w.close();
    var clip = try Clipboard.init(a, &w);
    defer clip.values.deinit(a);
    clip.private_pasteboard = env.get("PLAN9_TEST_PRIVATE_PASTEBOARD") != null;
    try clip.take();
    while (true) {
        const msg = try receive(&w);
        switch (msg[0] & 127) {
            17 => return 0,
            29 => {
                try clip.take();
                if (args.len == 1) {
                    try out.print("snarf{{{s}}}\n", .{clip.values.items});
                    try out.flush();
                }
            },
            30 => try clip.send(&msg),
            else => {},
        }
    }
}
test {
    _ = @import("winclip.zig");
}

// Graphical clients keep their X11 selection alive on a separate connection.
// The worker owns the byte copy until another client replaces the selection
// or the application closes. Reads never steal ownership.
pub const Owner = struct {
    w: Window,
    clip: Clipboard,
    task: Io.Group = .init,
    pub fn start(io: Io, a: Alloc, env: *const std.process.Environ.Map, data: Str) !*Owner {
        const self = try a.create(Owner);
        errdefer a.destroy(self);
        self.* = .{ .w = undefined, .clip = undefined };
        try self.w.openHidden(io, a, env);
        errdefer self.w.close();
        if (data.len > self.w.limit - 24) return error.LargeClipboard;
        self.clip = try Clipboard.init(a, &self.w);
        try self.clip.values.appendSlice(a, data);
        errdefer self.clip.values.deinit(a);
        try self.w.request(22, 0, &.{ self.w.id, self.clip.selection, 0 }, "");
        try self.w.request(23, 0, &.{self.clip.selection}, "");
        try self.w.output.interface.flush();
        const reply = try receive(&self.w);
        if (reply[0] != 1 or word(&reply, 8) != self.w.id) return error.NoSelection;
        try self.task.concurrent(io, serve, .{self});
        return self;
    }
    fn serve(self: *Owner) Io.Cancelable!void {
        while (true) {
            const msg = receive(&self.w) catch return;
            switch (msg[0] & 127) {
                17, 29 => return,
                30 => self.clip.send(&msg) catch return,
                else => {},
            }
        }
    }
    pub fn stop(self: *Owner) void {
        const a = self.clip.a;
        self.task.cancel(self.w.io);
        self.w.close();
        self.clip.values.deinit(a);
        a.destroy(self);
    }
};
pub fn read(io: Io, a: Alloc, env: *const std.process.Environ.Map, out: *std.ArrayList(u8)) !void {
    var w: Window = undefined;
    try w.openHidden(io, a, env);
    defer w.close();
    var clip = try Clipboard.init(a, &w);
    defer clip.values.deinit(a);
    if (!try clip.fetch(clip.utf8)) _ = try clip.fetch(string);
    std.mem.swap(std.ArrayList(u8), out, &clip.values);
}
