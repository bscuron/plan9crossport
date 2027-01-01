const std = @import("std");
const Io = std.Io;
const quote = @import("flags.zig").quote;

fn number(r: *Io.Reader) !u32 {
    var n: u32 = 0;
    while (true) {
        const b = r.takeByte() catch return error.PartialNumber;
        if (b == ' ') return n;
        if (!std.ascii.isDigit(b)) return error.Number;
        n = n *% 10 +% (b - '0');
    }
}
const Text = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    pub fn bytes(t: *const Text) []const u8 {
        return std.mem.sliceTo(t.buf[0..t.len], 0);
    }
};
const Record = struct {
    origin: u8,
    op: u8,
    q0: u32,
    q1: u32,
    flag: u32,
    nr: u32,
    text: Text = .{},
    fn read(r: *Io.Reader, comptime limit: u32) !?Record {
        const origin = r.takeByte() catch |err| if (err == error.EndOfStream) return null else return err;
        var e = Record{ .origin = origin, .op = r.takeByte() catch return error.PartialNumber, .q0 = try number(r), .q1 = try number(r), .flag = try number(r), .nr = try number(r) };
        if (e.nr > limit) return error.TooLong;
        for (0..e.nr) |_| {
            const ch = try r.takeByte();
            const n = @import("utf.zig").required(ch);
            const dest = e.text.buf[e.text.len..][0..n];
            dest[0] = ch;
            try r.readSliceAll(dest[1..]);
            e.text.len += n;
        }
        if ((r.takeByte() catch return error.PartialNewline) != '\n') return error.Newline;
        return e;
    }
};

pub const Event = struct {
    original: Record,
    expanded: Record,
    arg: Text = .{},
    loc: Text = .{},
    pub fn read(r: *Io.Reader) !?Event {
        return readLimit(r, 256);
    }
    // The acmeevent command rejects exactly EVENTSIZE runes. libacme and
    // the editor both accept that length, including 256 four-byte runes.
    fn readLimit(r: *Io.Reader, comptime limit: u32) !?Event {
        const raw = try Record.read(r, limit) orelse return null;
        var e = Event{ .original = raw, .expanded = raw };
        if (raw.flag & 2 != 0) e.expanded = try Record.read(r, limit) orelse return null;
        if (raw.flag & 8 != 0) {
            e.arg = (try Record.read(r, limit) orelse return null).text;
            e.loc = (try Record.read(r, limit) orelse return null).text;
        }
        return e;
    }
    /// As in winreadevent, consume any expansion but only use it for
    /// an empty selection. The command-line formatter shows both ranges.
    pub fn target(e: *const Event) *const Record {
        return if (e.original.q0 == e.original.q1) &e.expanded else &e.original;
    }
    /// The fields returned by winreadevent. Text slices borrow the Event.
    pub const Interpreted = struct {
        origin: u8,
        op: u8,
        q0: u32,
        q1: u32,
        oq0: u32,
        oq1: u32,
        flag: u32,
        nr: u32,
        nb: usize,
        text: Str,
        arg: Str,
        loc: Str,
    };

    pub fn interpret(e: *const Event) Interpreted {
        const b = e.target();
        return .{
            .origin = b.origin,
            .op = b.op,
            .q0 = b.q0,
            .q1 = b.q1,
            .oq0 = e.original.q0,
            .oq1 = e.original.q1,
            .flag = e.original.flag,
            .nr = b.nr,
            .nb = b.text.len,
            .text = b.text.bytes(),
            .arg = e.arg.bytes(),
            .loc = e.loc.bytes(),
        };
    }
    pub fn reply(e: *const Event, w: *Io.Writer) !void {
        const b = e.interpret();
        try w.print("{c}{c}{d} {d} \n", .{ b.origin, b.op, b.q0, b.q1 });
    }
    /// libacme eventfmt prints the interpreted record with plain Plan 9 %q.
    pub fn format(e: *const Event, w: *Io.Writer) Io.Writer.Error!void {
        const b = e.interpret();
        try w.print("{c}{c} {d} {d} {d} {d} ", .{ b.origin, b.op, b.q0, b.q1, b.flag, b.nr });
        (@import("quote.zig").Format{}).quotestrfmt(w, b.text) catch return error.WriteFailed;
    }
    pub fn print(e: *const Event, w: *Io.Writer) !void {
        const a = &e.original;
        const b = &e.expanded;
        try w.print("event {c} {c} {d} {d} {d} {d} {d} {d} ", .{ a.origin, a.op, a.q0, a.q1, b.q0, b.q1, a.flag, b.nr });
        try quote(w, b.text.bytes());
        try w.writeByte(' ');
        try quote(w, e.arg.bytes());
        try w.writeByte(' ');
        try quote(w, e.loc.bytes());
        try w.writeByte('\n');
    }
};
pub fn run(io: Io, w: *Io.Writer) !u8 {
    var buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    while (true) {
        const e = Event.readLimit(&input.interface, 255) catch |err| {
            const reason: []const u8 = switch (err) {
                error.Number, error.PartialNumber => "bad number syntax",
                error.TooLong => "event string too long",
                error.Newline, error.PartialNewline => "expected newline",
                else => "eof",
            };
            std.debug.print("<prog>: {s}\n", .{reason});
            return 1;
        } orelse break;
        try e.print(w);
        try w.flush();
    }
    return 0;
}
test "libacme winreadevent preserves click flags and eventfmt shares reply coordinates" {
    var input = Io.Reader.fixed("MX3 3 10 0 \nMx1 6 1 5 a λ'b\nMA0 2 0 2 λδ\nML0 4 0 4 x:#0\n" ++
        "ML2 3 2 1 λ\nML0 3 5 3 xyλ\nKI0 0 0 0 \nML5 5 2 0 \nML1 4 0 3 #λ*\n");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    while (try Event.read(&input)) |event| {
        const b = event.interpret();
        try out.writer.print("{f}\n{d} {d} {d} <{s}> <{s}>\n", .{ event, b.oq0, b.oq1, b.nb, b.arg, b.loc });
        try event.reply(&out.writer);
    }
    try std.testing.expectEqualStrings("Mx 1 6 10 5 'a λ''b'\n3 3 6 <λδ> <x:#0>\nMx1 6 \n" ++
        "ML 2 3 2 1 λ\n2 3 2 <> <>\nML2 3 \n" ++
        "KI 0 0 0 0 ''\n0 0 0 <> <>\nKI0 0 \n" ++
        "ML 1 4 2 3 #λ*\n5 5 4 <> <>\nML1 4 \n", out.written());
}

test "expanded event reply" {
    var r = Io.Reader.fixed("MX1 1 2 0 \nMX0 2 0 2 λx\n");
    const e = (try Event.read(&r)).?;
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    try e.reply(&w.writer);
    try std.testing.expectEqualStrings("MX0 2 \n", w.written());
}

const Str = []const u8;
const Alloc = std.mem.Allocator;

/// Keep ctl open while accessing other files on the same Acme connection.
/// Session holds internal pointers, so the window must stay at a stable address.
pub const Window = struct {
    session: @import("client.zig").Session,
    id: u32,
    ctl_open: bool = true,
    event_open: bool = false,
    event_generation: usize = 0,
    offsets: [@typeInfo(File).@"enum".field_names.len]?u64 = @splat(null),

    pub const File = enum { addr, body, tag, data, xdata };

    pub const Address = struct { q0: u32, q1: u32 };

    pub fn connect(w: *Window, io: Io, address: Str, user: Str, id: ?u32) !void {
        w.* = .{ .session = undefined, .id = 0 };
        try w.session.connect(io, address, user, "", false);
        errdefer w.close(io);
        const c = &w.session.client;
        var path: [32]u8 = undefined;
        try c.walk(if (id) |n| try std.fmt.bufPrint(&path, "{d}/ctl", .{n}) else "new/ctl");
        try c.open(2);
        w.id = id orelse blk: {
            var fields = std.mem.tokenizeAny(u8, try c.read(0), " \t\n");
            break :blk try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidWindow, 10);
        };
        if (w.id == 0) return error.InvalidWindow;
        c.fid = 3;
    }
    pub fn close(w: *Window, io: Io) void {
        w.event_open = false;
        w.session.close(io);
    }
    /// Like winclosefiles, release all fids without deleting the window
    /// or disconnecting the session. Further operations reopen on demand.
    pub fn closeFiles(w: *Window) void {
        if (w.ctl_open) {
            w.session.client.fid = 2;
            w.clunk();
            w.session.client.fid = 3;
            w.ctl_open = false;
        }
        w.closeFile(.body);
        w.closeFile(.addr);
        w.closeFile(.tag);
        w.closeEvents();
        w.closeFile(.data);
        w.closeFile(.xdata);
    }
    fn closeEvents(w: *Window) void {
        if (!w.event_open) return;
        w.session.client.fid = 4;
        defer w.session.client.fid = 3;
        w.clunk();
        w.event_open = false;
        w.event_generation +%= 1;
    }
    pub fn setName(w: *Window, a: Alloc, name: Str) !void {
        const command = try std.fmt.allocPrint(a, "name {s}\n", .{name});
        defer a.free(command);
        try w.ctl(command);
    }
    pub fn del(w: *Window, sure: bool) !void {
        try w.ctl(if (sure) "delete" else "del");
    }
    pub fn ctl(w: *Window, command: Str) !void {
        const c = &w.session.client;
        c.fid = 2;
        defer c.fid = 3;
        if (!w.ctl_open) {
            try w.openFile("ctl", 2);
            w.ctl_open = true;
        }
        try c.write(0, command);
    }
    fn clunk(w: *Window) void {
        const c = &w.session.client;
        _ = c.call(.{ .kind = .Tclunk, .fid = c.fid }) catch {};
    }
    fn openFile(w: *Window, name: Str, mode: u8) !void {
        var path: [64]u8 = undefined;
        const c = &w.session.client;
        try c.walk(try std.fmt.bufPrint(&path, "{d}/{s}", .{ w.id, name }));
        errdefer w.clunk();
        try c.open(mode);
    }
    // wfid keeps one read/write fid per window file. The server resets
    // addr and limit on first open and buffers unfinished runes by fid.
    // Fids 2, 3 and 4 belong to ctl, transient files and Events.
    fn useFile(w: *Window, file: File) !*u64 {
        const index = @backingInt(file);
        w.session.client.fid = 5 + @as(u32, index);
        if (w.offsets[index] == null) {
            try w.openFile(@tagName(file), 2);
            w.offsets[index] = 0;
        }
        return &w.offsets[index].?;
    }
    pub fn closeFile(w: *Window, file: File) void {
        const index = @backingInt(file);
        if (w.offsets[index] == null) return;
        w.session.client.fid = 5 + @as(u32, index);
        defer w.session.client.fid = 3;
        w.clunk();
        w.offsets[index] = null;
    }
    pub fn closeAddr(w: *Window) void {
        w.closeFile(.addr);
    }
    /// Set the current rune address, relative to the previous one when requested.
    pub fn addr(w: *Window, expression: Str) !void {
        try w.write("addr", expression);
    }
    /// Like winreadaddr, read both endpoints at offset zero without advancing data.
    pub fn readAddr(w: *Window) !Address {
        defer w.session.client.fid = 3;
        _ = try w.useFile(.addr);
        var fields = std.mem.tokenizeAny(u8, try w.session.client.read(0), " \t\n");
        const q0 = fields.next() orelse return error.InvalidAddress;
        const q1 = fields.next() orelse return error.InvalidAddress;
        return .{
            .q0 = std.fmt.parseInt(u32, q0, 10) catch return error.InvalidAddress,
            .q1 = std.fmt.parseInt(u32, q1, 10) catch return error.InvalidAddress,
        };
    }
    /// winread consumes at most one 9P read, advancing by bytes returned.
    pub fn readBytes(w: *Window, file: File, buf: []u8) !usize {
        const c = &w.session.client;
        defer c.fid = 3;
        const offset = try w.useFile(file);
        const count: u32 = @intCast(@min(buf.len, c.limit - 24));
        const r = try c.call(.{ .kind = .Tread, .fid = c.fid, .offset = offset.*, .count = count });
        if (r.data.len > count) return error.InvalidLength;
        @memcpy(buf[0..r.data.len], r.data);
        offset.* += r.data.len;
        return r.data.len;
    }
    /// Seek the file's byte cursor. Acme's rune address is independent.
    pub fn seek(w: *Window, file: File, delta: i64, base: @import("bio.zig").Whence) !u64 {
        const c = &w.session.client;
        defer c.fid = 3;
        const offset = try w.useFile(file);
        const origin: u64 = switch (base) {
            .start => 0,
            .current => offset.*,
            .end => blk: {
                const r = try c.call(.{ .kind = .Tstat, .fid = c.fid });
                break :blk (try @import("ninep.zig").Stat.decode(r.stat)).length;
            },
        };
        const next = @as(i128, origin) + delta;
        if (next < 0 or next > std.math.maxInt(i64)) return error.InvalidOffset;
        offset.* = @intCast(next);
        return offset.*;
    }
    /// Read a complete snapshot from offset zero without changing the byte cursor.
    pub fn read(w: *Window, name: Str, out: *Io.Writer) !void {
        const file = std.meta.stringToEnum(File, name);
        defer w.session.client.fid = 3;
        if (file) |key| {
            _ = try w.useFile(key);
        } else try w.openFile(name, 0);
        defer if (file == null) w.clunk();
        var off: u64 = 0;
        while (true) {
            const data = try w.session.client.read(off);
            if (data.len == 0) return;
            try out.writeAll(data);
            off += data.len;
        }
    }
    pub fn write(w: *Window, name: Str, data: Str) !void {
        if (std.meta.stringToEnum(File, name)) |file| {
            defer w.session.client.fid = 3;
            const offset = try w.useFile(file);
            return w.session.client.writeAt(offset, data);
        }
        try w.openFile(name, 1);
        defer w.clunk();
        try w.session.client.write(0, data);
    }
};

test "libacme closeFiles releases window fids once and reopens ctl and event" {
    const t = std.testing;
    const Msg = @import("ninep.zig").Message;
    const name = "name scratch-λ\n";
    var responses: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rwrite, .count = name.len },
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rclunk },
        .{ .kind = .Rclunk },
        .{ .kind = .Rclunk },
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rclunk },
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rerror, .ename = "file dirty" },
        .{ .kind = .Rwrite, .count = 6 },
    }) |msg| len += (try msg.encode(responses[len..])).len;
    var input = Io.Reader.fixed(responses[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var w = Window{ .id = 7, .session = undefined };
    w.session.client = .{ .reader = &input, .writer = &requests.writer, .fid = 3, .quiet = true };
    w.offsets[@backingInt(Window.File.body)] = 5;
    try w.setName(t.allocator, "scratch-λ");
    var old = try Events.open(&w);
    w.closeFiles();
    w.closeFiles();
    try t.expect(!w.ctl_open and !w.event_open);
    try t.expect(w.offsets[@backingInt(Window.File.body)] == null);
    var current = try Events.open(&w);
    old.close();
    try t.expect(current.active());
    try t.expect(try old.next() == null);
    try t.expectError(error.Closed, old.write("MX0 0 \n"));
    current.close();
    try t.expectError(error.Remote, w.del(false));
    try t.expectEqualStrings("file dirty", w.session.client.remote_error);
    try w.del(true);
    try t.expectEqual(0, input.bufferedLen());
    try t.expect(std.mem.find(u8, requests.written(), name) != null);
    try t.expect(std.mem.endsWith(u8, requests.written(), "delete"));
}

test "libacme sequential reads, seeks and split writes use independent file offsets" {
    const t = std.testing;
    const p = @import("ninep.zig");
    var stat: [128]u8 = undefined;
    var responses: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]p.Message{
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rread, .data = "a" },
        .{ .kind = .Rread, .data = "λ" },
        .{ .kind = .Rread, .data = "λb" },
        .{ .kind = .Rstat, .stat = try (p.Stat{ .name = "body" }).encode(&stat) },
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rread },
        .{ .kind = .Rread, .data = "λb" },
        .{ .kind = .Rwrite, .count = 1 },
        .{ .kind = .Rwrite, .count = 1 },
        .{ .kind = .Rread, .data = "aλbλcμ" },
        .{ .kind = .Rread },
    }) |msg| len += (try msg.encode(responses[len..])).len;
    var input = Io.Reader.fixed(responses[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var w = Window{ .id = 7, .session = undefined };
    w.session.client = .{ .reader = &input, .writer = &requests.writer, .fid = 3 };
    var buf: [32]u8 = undefined;
    try t.expectEqual(1, try w.readBytes(.body, buf[0..1]));
    try t.expectEqual(2, try w.readBytes(.body, buf[0..2]));
    try t.expectEqual(1, try w.seek(.body, -2, .current));
    try t.expectError(error.InvalidOffset, w.seek(.body, -3, .current));
    try t.expectEqual(3, try w.readBytes(.body, &buf));
    try t.expectEqualStrings("λb", buf[0..3]);
    try t.expectEqual(4, try w.seek(.body, 0, .current));
    try t.expectEqual(0, try w.seek(.body, 0, .end));
    try t.expectEqual(0, try w.readBytes(.xdata, buf[0..1]));
    try t.expectEqual(3, try w.readBytes(.xdata, buf[0..3]));
    try w.write("body", "\xce");
    try w.write("body", "\xbc");
    var out = Io.Writer.fixed(&buf);
    try w.read("body", &out);
    try t.expectEqualStrings("aλbλcμ", out.buffered());
    try t.expectEqual(2, try w.seek(.body, 0, .current));
    try t.expectEqual(3, try w.seek(.xdata, 0, .current));
    try t.expectEqual(0, input.bufferedLen());
}

test "libacme retains the address fid across failed searches and explicit reads" {
    const t = std.testing;
    const Msg = @import("ninep.zig").Message;
    var responses: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rwrite, .count = 5 },
        .{ .kind = .Rread, .data = "          1           3 " },
        .{ .kind = .Rwrite, .count = 10 },
        .{ .kind = .Rerror, .ename = "address out of range" },
        .{ .kind = .Rread, .data = "          1           3 " },
        .{ .kind = .Rread },
        .{ .kind = .Rclunk },
        .{ .kind = .Rwalk, .nwalk = 2 },
        .{ .kind = .Ropen },
        .{ .kind = .Rread, .data = "          0           0 " },
    }) |msg| len += (try msg.encode(responses[len..])).len;
    var input = Io.Reader.fixed(responses[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var w = Window{ .id = 7, .session = undefined };
    w.session.client = .{ .reader = &input, .writer = &requests.writer, .fid = 3, .quiet = true };
    try w.write("addr", "#1,#3");
    try t.expectEqual(Window.Address{ .q0 = 1, .q1 = 3 }, try w.readAddr());
    try w.ctl("limit=addr");
    try t.expectError(error.Remote, w.addr("/λ/"));
    try t.expectEqual(3, w.session.client.fid);
    var raw: [24]u8 = undefined;
    var out = Io.Writer.fixed(&raw);
    try w.read("addr", &out);
    try t.expectEqualStrings("          1           3 ", out.buffered());
    w.closeAddr();
    try t.expectEqual(Window.Address{ .q0 = 0, .q1 = 0 }, try w.readAddr());
    try t.expectEqual(0, input.bufferedLen());
}

fn filterListing(a: Alloc, listing: Str, out: *Io.Writer) !void {
    var lines = std.mem.tokenizeScalar(u8, listing, '\n');
    var filtered = Io.Writer.Allocating.init(a);
    while (lines.next()) |raw| {
        const line = if (raw[raw.len - 1] == '*') raw[0 .. raw.len - 1] else raw;
        const word = std.mem.trimStart(u8, line, "'");
        if (std.mem.startsWith(u8, word, ".") or std.mem.startsWith(u8, word, "o.") or std.mem.endsWith(u8, line, ".o")) continue;
        try filtered.writer.print("{s}\n", .{line});
    }
    try @import("columns.zig").arrange(a, filtered.written(), out);
}
pub fn getdir(io: Io, gpa: Alloc, user: Str, env: *const std.process.Environ.Map) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try std.fmt.parseInt(u32, env.get("winid") orelse return error.InvalidWindow, 10);
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    var w: Window = undefined;
    try w.connect(io, try std.fmt.allocPrint(a, "unix!{s}/acme", .{ns}), user, id);
    defer w.close(io);
    var tag = Io.Writer.Allocating.init(a);
    try w.read("tag", &tag.writer);
    var words = std.mem.tokenizeAny(u8, tag.written(), " \t\n");
    const dir = words.next() orelse "";
    if (!std.mem.endsWith(u8, dir, "/")) {
        std.debug.print("window {s} is not a directory\n", .{dir});
        return 1;
    }
    var ls = Io.Writer.Allocating.init(a);
    if (try @import("ls.zig").run(io, a, env.get("timezone"), &.{ "-pF", "--", try a.dupeSentinel(u8, dir, 0) }, &ls.writer) != 0) return 1;
    var body = Io.Writer.Allocating.init(a);
    try filterListing(a, ls.written(), &body.writer);
    try w.write("addr", ",");
    try w.write("data", body.written());
    try w.write("addr", "#0");
    try w.ctl("dot=addr");
    return 0;
}

test "directory window omits hidden and object files and strips executable marks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var result = Io.Writer.Allocating.init(arena.allocator());
    try filterListing(arena.allocator(), ".git/\na.o\no.out\nrun*\nsrc/\n", &result.writer);
    try std.testing.expectEqualStrings("run  src/\n", result.written());
}

/// The event file may return several records together or fragment a record
/// across reads. Keep its fid separate from ctl and transient files.
pub const Events = struct {
    window: *Window,
    generation: usize = 0,
    offset: u64 = 0,
    data: [16384]u8 = undefined,
    len: usize = 0,
    pub fn open(window: *Window) !Events {
        if (window.event_open) return error.AlreadyOpen;
        const c = &window.session.client;
        c.fid = 4;
        defer c.fid = 3;
        try window.openFile("event", 2);
        window.event_open = true;
        return .{ .window = window, .generation = window.event_generation };
    }
    fn active(ev: *const Events) bool {
        return ev.window.event_open and ev.generation == ev.window.event_generation;
    }
    pub fn close(ev: *Events) void {
        if (ev.active()) ev.window.closeEvents();
    }
    fn pop(ev: *Events) !?Event {
        var input = Io.Reader.fixed(ev.data[0..ev.len]);
        const event = (Event.read(&input) catch |err| switch (err) {
            error.PartialNumber, error.PartialNewline, error.EndOfStream => return null,
            else => return err,
        }) orelse return null;
        ev.len = input.bufferedLen();
        std.mem.copyForwards(u8, ev.data[0..ev.len], input.buffered());
        return event;
    }
    pub fn next(ev: *Events) !?Event {
        if (!ev.active()) return null;
        const c = &ev.window.session.client;
        c.fid = 4;
        defer c.fid = 3;
        while (true) {
            if (try ev.pop()) |event| return event;
            const part = try c.read(ev.offset);
            if (part.len == 0) return if (ev.len == 0) null else error.TruncatedEvent;
            if (part.len > ev.data.len - ev.len) return error.TooLong;
            @memcpy(ev.data[ev.len..][0..part.len], part);
            ev.len += part.len;
            ev.offset += part.len;
        }
    }
    /// Reader task for wineventchan. Use io.concurrent with a dedicated
    /// Window connection, since the synchronous 9P client has one active fid.
    /// The queue owns each event by value and closes in place of the nil
    /// sentinel. Parser and transport errors are available to the task owner.
    pub fn pump(ev: *Events, io: Io, channel: *Io.Queue(Event)) !void {
        defer channel.close(io);
        while (ev.next() catch |err| switch (err) {
            error.TruncatedEvent => return,
            else => return err,
        }) |event| {
            channel.putOne(io, event) catch |err| switch (err) {
                error.Closed => return,
                error.Canceled => return err,
            };
        }
    }
    pub fn reply(ev: *Events, event: *const Event) !void {
        var buf: [64]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try event.reply(&out);
        try ev.write(out.buffered());
    }
    pub fn write(ev: *Events, bytes: Str) !void {
        if (!ev.active()) return error.Closed;
        const c = &ev.window.session.client;
        c.fid = 4;
        defer c.fid = 3;
        try c.write(0, bytes);
    }
};

test "libacme event channel delivers complete events and ends on a partial final record" {
    const t = std.testing;
    const io = t.io;
    var responses: [512]u8 = undefined;
    var len: usize = 0;
    for ([_]@import("ninep.zig").Message{
        .{ .kind = .Rread, .data = "MX1 1 2 0 \nMX0 3 0 3 D" },
        .{ .kind = .Rread, .data = "el\nKI0 1 0 1 x\nKI0 1 0 1 " },
        .{ .kind = .Rread },
    }) |msg| len += (try msg.encode(responses[len..])).len;
    var input = Io.Reader.fixed(responses[0..len]);
    var requests = Io.Writer.Allocating.init(t.allocator);
    defer requests.deinit();
    var w = Window{ .id = 7, .session = undefined, .event_open = true };
    w.session.client = .{ .reader = &input, .writer = &requests.writer, .fid = 3 };
    var ev = Events{ .window = &w };
    var channel: Io.Queue(Event) = .init(&.{});
    var reader = try io.concurrent(Events.pump, .{ &ev, io, &channel });
    defer _ = reader.cancel(io) catch {};
    const first = try channel.getOne(io);
    const second = try channel.getOne(io);
    try t.expectError(error.Closed, channel.getOne(io));
    try reader.await(io);
    try t.expectEqualStrings("Del", first.interpret().text);
    try t.expectEqual(2, first.interpret().flag);
    try t.expectEqualStrings("x", second.interpret().text);
    try t.expectEqual(3, w.session.client.fid);
}

test "libacme reassembles split event headers, 256-rune expansions and chorded arguments" {
    const runes = comptime blk: {
        var bytes: [1024]u8 = undefined;
        for (0..256) |i| @memcpy(bytes[i * 4 ..][0..4], "𐐀");
        break :blk bytes;
    };
    const input = "MX1 1 10 0 \nMX0 256 0 256 " ++ runes ++ "\nMA0 2 0 2 λδ\nML0 4 0 4 x:#0\n";
    const trailing = "KI0 1 0 1 x\n";
    var ev = Events{ .window = undefined };
    for (input[0 .. input.len - 1]) |byte| {
        ev.data[ev.len] = byte;
        ev.len += 1;
        try std.testing.expect(try ev.pop() == null);
    }
    @memcpy(ev.data[ev.len..][0 .. 1 + trailing.len], "\n" ++ trailing);
    ev.len += 1 + trailing.len;
    const first = (try ev.pop()).?;
    try std.testing.expectEqualStrings(&runes, first.expanded.text.bytes());
    try std.testing.expectEqualStrings("λδ", first.arg.bytes());
    try std.testing.expectEqualStrings("x:#0", first.loc.bytes());
    try std.testing.expectEqualStrings("x", (try ev.pop()).?.original.text.bytes());
    try std.testing.expectEqual(0, ev.len);

    // Syntax errors at a fragment boundary must not block on another read.
    @memcpy(ev.data[0..3], "MX!");
    ev.len = 3;
    try std.testing.expectError(error.Number, ev.pop());
    var cli = Io.Reader.fixed(input);
    try std.testing.expectError(error.TooLong, Event.readLimit(&cli, 255));
}

test "explicit Acme selections take precedence over expansions and leave the next event intact" {
    var input = Io.Reader.fixed("ML2 3 2 1 λ\nML0 3 0 3 xyλ\nML1 1 2 0 \nML0 3 0 3 xyλ\n");
    const selected = (try Event.read(&input)).?;
    const clicked = (try Event.read(&input)).?;
    try std.testing.expectEqualStrings("λ", selected.target().text.bytes());
    try std.testing.expectEqualStrings("xyλ", clicked.target().text.bytes());
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try selected.reply(&out);
    try clicked.reply(&out);
    try std.testing.expectEqualStrings("ML2 3 \nML0 3 \n", out.buffered());
}
