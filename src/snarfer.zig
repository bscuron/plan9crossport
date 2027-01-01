// Retain X11 CLIPBOARD text when its producer exits. Use an unmapped
// drawable and the core selection protocol, without linking against Xlib.
const std = @import("std");
const Window = @import("xwindow.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const primary = 1;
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
    devdraw_env: ?*const std.process.Environ.Map = null,
    read_limit: usize,
    fn init(a: Alloc, w: *Window) !Clipboard {
        return .{ .a = a, .w = w, .read_limit = w.limit - 24, .selection = try intern(w, "CLIPBOARD"), .utf8 = try intern(w, "UTF8_STRING"), .targets = try intern(w, "TARGETS"), .text = try intern(w, "TEXT"), .compound = try intern(w, "COMPOUND_TEXT"), .property = try intern(w, "_PLAN9_SNARF") };
    }
    // Some terminals request the MIME target with different capitalization.
    // Query on a separate connection so other requests remain queued.
    fn plainText(c: *Clipboard, target: u32) !bool {
        const env = c.devdraw_env orelse return false;
        var aux: Window = undefined;
        try aux.openHidden(c.w.io, c.a, env);
        defer aux.close();
        const x = @import("xclient.zig");
        const query = x.Query{ .w = &aux, .a = c.a };
        const reply = query.ask(17, &.{target}, "") catch |err| switch (err) {
            error.WindowGone => return false,
            else => return err,
        };
        defer c.a.free(reply.data);
        const len = x.half(&reply.msg, 8);
        return len <= reply.data.len and std.ascii.eqlIgnoreCase(reply.data[0..len], "text/plain;charset=UTF-8");
    }
    fn send(c: *Clipboard, msg: Str) !void {
        const requestor = word(msg, 12);
        const target = word(msg, 20);
        const requested = word(msg, 24);
        var property = if (requested == none) target else requested;
        const w = c.w;
        const selection = word(msg, 16);
        if (selection != c.selection and !(c.devdraw_env != null and selection == primary)) {
            property = none;
        } else if (target == c.targets) {
            if (c.devdraw_env != null) {
                try w.request(18, 0, &.{ requestor, property, atom, 32, 4, c.utf8, string, c.text, c.compound }, "");
            } else try w.request(18, 0, &.{ requestor, property, atom, 32, 5, c.targets, string, c.utf8, c.text, c.compound }, "");
        } else if (target == string or target == c.utf8 or target == c.text or target == c.compound or try c.plainText(target)) {
            // Xlib sends an empty property if even BIG-REQUESTS cannot
            // fit the text. Preserve the original value for local reads.
            const data = c.values.items;
            const fits = data.len <= w.limit - 24 or 7 + (data.len + 3) / 4 <= w.big_words;
            const bytes = if (fits) data else "";
            try w.request(18, 0, &.{ requestor, property, target, 8, @intCast(bytes.len) }, bytes);
        } else property = none;
        // SendEvent(event mask None) routes SelectionNotify to the requestor.
        try w.request(25, 0, &.{ requestor, 0, 31, word(msg, 4), requestor, word(msg, 16), target, property, 0, 0 }, "");
        try w.output.interface.flush();
    }
    fn readProperty(c: *Clipboard, msg: Str, devdraw: bool) !bool {
        const w = c.w;
        const bytes = @as(usize, word(msg, 4)) * 4;
        const n = word(msg, 16);
        const kind = word(msg, 8);
        const valid = if (devdraw) n != 0 and (kind == string or kind == c.utf8) else kind == string or kind == c.utf8 or kind == c.text;
        if (!valid or n > c.read_limit or n > bytes or bytes - n > 3 or word(msg, 12) != 0 or msg[1] != 8) {
            try w.input.interface.discardAll(bytes);
            return false;
        }
        try c.values.resize(c.a, n);
        try w.input.interface.readSliceAll(c.values.items);
        try w.input.interface.discardAll(bytes - n);
        return true;
    }
    // _xgetsnarffrom polls property #1 because legacy owners can omit
    // SelectionNotify. Allow 10 ms for the first bytes and up to 100 ms
    // for a growing property to settle. This reader owns no selections.
    fn fetchDevdraw(c: *Clipboard, target: u32) !bool {
        const w = c.w;
        const property = 1;
        try w.request(18, 0, &.{ w.id, property, target, 8, 0 }, "");
        try w.request(24, 0, &.{ w.id, c.selection, target, property, 0 }, "");
        try w.output.interface.flush();
        const query = @import("xclient.zig").Query{ .w = w, .a = c.a };
        var length: u32 = 0;
        for (0..10) |_| {
            try Io.sleep(w.io, .fromMilliseconds(10), .awake);
            const reply = try query.ask(20, &.{ w.id, property, 0, 0, 0 }, "");
            defer c.a.free(reply.data);
            const n = word(&reply.msg, 12);
            if (n == 0 or n > c.read_limit) return false;
            if (n == length) break;
            length = n;
        }
        try w.request(20, 0, &.{ w.id, property, 0, 0, (length + 3) / 4 }, "");
        try w.output.interface.flush();
        while (true) {
            const msg = try receive(w);
            if (msg[0] == 1) return c.readProperty(&msg, true);
        }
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
                    try w.request(20, 1, &.{ w.id, c.property, 0, 0, @intCast((c.read_limit + 3) / 4) }, "");
                    try w.output.interface.flush();
                    pending = true;
                },
                1 => {
                    if (!pending) return error.UnexpectedReply;
                    return c.readProperty(&msg, false);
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
    pub fn start(io: Io, a: Alloc, env: *const std.process.Environ.Map, data: Str, devdraw: bool) !*Owner {
        const self = try a.create(Owner);
        errdefer a.destroy(self);
        self.* = .{ .w = undefined, .clip = undefined };
        try self.w.openHidden(io, a, env);
        errdefer self.w.close();
        if (data.len > self.w.limit - 24) {
            if (!devdraw) return error.LargeClipboard;
            try self.w.enableBigRequests(a);
        }
        self.clip = try Clipboard.init(a, &self.w);
        try self.clip.values.appendSlice(a, data);
        errdefer self.clip.values.deinit(a);
        if (devdraw) {
            self.clip.devdraw_env = env;
            try self.w.request(22, 0, &.{ self.w.id, primary, 0 }, "");
        }
        try self.w.request(22, 0, &.{ self.w.id, self.clip.selection, 0 }, "");
        try self.w.request(23, 0, &.{self.clip.selection}, "");
        try self.w.output.interface.flush();
        const reply = try receive(&self.w);
        if (reply[0] != 1 or word(&reply, 8) != self.w.id) return error.NoSelection;
        try self.task.concurrent(io, serve, .{self});
        return self;
    }
    fn serve(self: *Owner) Io.Cancelable!void {
        // A clipboard manager can take CLIPBOARD while we still own PRIMARY.
        var owns_primary = self.clip.devdraw_env != null;
        var owns_clipboard = true;
        while (true) {
            const msg = receive(&self.w) catch return;
            switch (msg[0] & 127) {
                17 => return,
                29 => {
                    const selection = word(&msg, 12);
                    if (selection == primary) owns_primary = false;
                    if (selection == self.clip.selection) owns_clipboard = false;
                    if (!owns_primary and !owns_clipboard) return;
                },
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
pub fn read(io: Io, a: Alloc, env: *const std.process.Environ.Map, out: *std.ArrayList(u8), devdraw: bool, owner: ?*Owner) !Str {
    var w: Window = undefined;
    try w.openHidden(io, a, env);
    defer w.close();
    var clip = try Clipboard.init(a, &w);
    defer clip.values.deinit(a);
    if (devdraw) {
        // GetProperty replies are independent of the core request limit.
        // Bound them by devdraw's 32 MiB frame including the string header.
        clip.read_limit = 32 * 1024 * 1024 - 10;
        for ([_]u32{ primary, clip.selection }) |selection| {
            try w.request(23, 0, &.{selection}, ""); // GetSelectionOwner
            try w.output.interface.flush();
            const reply = try receive(&w);
            if (reply[0] != 1) return error.UnexpectedReply;
            const id = word(&reply, 8);
            if (id == none) continue;
            if (owner) |local| if (id == local.w.id) return local.clip.values.items;
            clip.selection = selection;
            if (!try clip.fetchDevdraw(clip.utf8)) _ = try clip.fetchDevdraw(string);
            break;
        }
    } else if (!try clip.fetch(clip.utf8)) _ = try clip.fetch(string);
    std.mem.swap(std.ArrayList(u8), out, &clip.values);
    return out.items;
}
