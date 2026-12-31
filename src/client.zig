const std = @import("std");
const p = @import("ninep.zig");
const Io = std.Io;
const Str = []const u8;
const Msg = p.Message;
const Args = []const [:0]const u8;
const Operation = enum { read, write, create, rm, stat, ls, rdwr, con, readfd, writefd };
const capacity = 8192 + 24;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn dial(io: Io, address: Str) !Io.net.Stream {
    return dialService(io, address, "9fs");
}
pub fn dialService(io: Io, address: Str, default: Str) !Io.net.Stream {
    if (std.mem.startsWith(u8, address, "unix!")) {
        const endpoint = try Io.net.UnixAddress.init(address[5..]);
        return endpoint.connect(io);
    }
    var fields = std.mem.splitScalar(u8, address, '!');
    const first = fields.next().?;
    const host = if (eq(first, "tcp")) fields.next() orelse return error.InvalidAddress else first;
    const service = fields.next() orelse default;
    if (fields.next() != null) return error.InvalidAddress;
    const port: u16 = if (eq(service, "9fs")) 564 else if (eq(service, "exportfs")) 17007 else if (eq(service, "venti")) 17034 else try std.fmt.parseInt(u16, service, 10);
    const addr = Io.net.IpAddress.parse(host, port) catch {
        const dns = try Io.net.HostName.init(host);
        return dns.connect(io, port, .{ .mode = .stream });
    };
    return addr.connect(io, .{ .mode = .stream });
}

// Single outstanding request. The result borrows frame until the next call.
pub const Client = struct {
    reader: *Io.Reader,
    writer: *Io.Writer,
    frame: [capacity]u8 = undefined,
    limit: u32 = capacity,
    unit: u32 = 4096,
    tag: u16 = 0,
    fid: u32 = 2,
    debug: bool = false,
    quiet: bool = false,
    remote_error: Str = "", // Rerror text, valid until the next request.

    fn nextTag(c: *Client, pending: ?u16) u16 {
        while (true) {
            const tag = c.tag;
            c.tag = if (tag == p.notag - 1) 0 else tag + 1;
            if (tag != pending) return tag;
        }
    }
    fn send(c: *Client, request: Msg, pending: ?u16) !u16 {
        var t = request;
        t.tag = if (t.kind == .Tversion) p.notag else c.nextTag(pending);
        if (c.debug) std.debug.print("9p -> {s} {d}\n", .{ @tagName(t.kind), t.tag });
        try c.writer.writeAll(try t.encode(c.frame[0..c.limit]));
        try c.writer.flush();
        return t.tag;
    }
    /// Forward a request preserving an Rerror for a downstream 9P client.
    pub fn exchange(c: *Client, request: Msg) !Msg {
        const tag = try c.send(request, null);
        const r = try receive(c.reader, c.frame[0..c.limit]);
        if (c.debug) std.debug.print("9p <- {s} {d}\n", .{ @tagName(r.kind), r.tag });
        if (r.tag != tag) return error.InvalidTag;
        if (r.kind != .Rerror and @as(u16, @backingInt(r.kind)) != @as(u16, @backingInt(request.kind)) + 1) return error.UnexpectedReply;
        return r;
    }
    pub fn call(c: *Client, request: Msg) !Msg {
        const r = try c.exchange(request);
        if (r.kind == .Rerror) {
            c.remote_error = r.ename;
            if (!c.quiet) std.debug.print("9p: {s}\n", .{r.ename});
            return error.Remote;
        }
        return r;
    }
    pub fn mount(c: *Client, user: Str, aname: Str) !void {
        const r = try c.call(.{ .kind = .Tversion, .msize = capacity, .version = "9P2000" });
        if (!eq(r.version, "9P2000") or r.msize <= 24 or r.msize > capacity) return error.BadVersion;
        c.limit = r.msize;
        c.unit = @min(4096, c.limit - 24);
        _ = try c.call(.{ .kind = .Tattach, .fid = 1, .uname = user, .aname = aname });
    }
    pub fn walk(c: *Client, path: Str) !void {
        var it = std.mem.tokenizeScalar(u8, path, '/');
        var t = Msg{ .kind = .Twalk, .fid = 1, .newfid = c.fid };
        while (it.next()) |part| {
            if (eq(part, ".")) continue;
            if (t.nwalk == p.max_walk) {
                if ((try c.call(t)).nwalk != t.nwalk) return error.PartialWalk;
                t.fid = c.fid;
                t.nwalk = 0;
            }
            t.names[t.nwalk] = part;
            t.nwalk += 1;
        }
        if ((try c.call(t)).nwalk != t.nwalk) return error.PartialWalk;
    }
    pub fn open(c: *Client, mode: u8) !void {
        const r = try c.call(.{ .kind = .Topen, .fid = c.fid, .mode = mode });
        if (r.iounit != 0) c.unit = @min(c.unit, r.iounit);
    }
    pub fn read(c: *Client, offset: u64) !Str {
        const r = try c.call(.{ .kind = .Tread, .fid = c.fid, .offset = offset, .count = c.unit });
        if (r.data.len > c.unit) return error.InvalidLength;
        return r.data;
    }
    pub fn write(c: *Client, offset: u64, bytes: Str) !void {
        var at = offset;
        try c.writeAt(&at, bytes);
    }
    fn writeAt(c: *Client, offset: *u64, bytes: Str) !void {
        var rest = bytes;
        while (true) {
            const data = rest[0..@min(rest.len, c.unit)];
            const r = try c.call(.{ .kind = .Twrite, .fid = c.fid, .offset = offset.*, .data = data });
            if (r.count > data.len) return error.InvalidLength;
            offset.* += r.count;
            if (r.count != data.len) return error.ShortWrite;
            rest = rest[data.len..];
            if (rest.len == 0) break;
        }
    }
    fn stat(c: *Client) !p.Stat {
        const r = try c.call(.{ .kind = .Tstat, .fid = c.fid });
        return p.Stat.decode(r.stat);
    }
};

fn printStat(out: *Io.Writer, d: p.Stat) !void {
    try out.print("'{s}' '{s}' '{s}' '{s}' q ({x:0>16} {d} ", .{ d.name, d.uid, d.gid, d.muid, d.qid.path, d.qid.version });
    for ("dalA", [_]u8{ 128, 64, 32, 8 }) |ch, flag| if (d.qid.kind & flag != 0) try out.writeByte(ch);
    try out.print(") m 0{o} at {d} mt {d} l {d} t {d} d {d}\n", .{ d.mode, d.atime, d.mtime, d.length, d.kind, d.dev });
}
fn printName(out: *Io.Writer, name: Str) !void {
    const quoted = for (name) |ch| {
        if (ch <= ' ' or ch == '\'') break true;
    } else name.len == 0;
    if (quoted) try out.writeByte('\'');
    for (name) |ch| {
        if (ch == '\'') try out.writeByte(ch);
        try out.writeByte(ch);
    }
    if (quoted) try out.writeByte('\'');
    try out.writeByte('\n');
}
const Options = struct {
    operation: Operation,
    address: Str,
    aname: Str = "",
    debug: bool = false,
    lines: bool = false,
    preserve_cr: bool = false,
    directory: bool = false,
    long: bool = false,
    now: i64 = 0,
    zone: ?Str = null,
    mark_directories: bool = false,
    sort: bool = true,
    time: bool = false,
};
fn before(time: bool, a: p.Stat, b: p.Stat) bool {
    if (time) return a.mtime < b.mtime;
    return std.mem.order(u8, a.name, b.name) == .lt;
}
const calendar = @import("calendar.zig");

fn modeString(mode: u32) [11]u8 {
    var result = "-----------".*;
    for ("daADSP", [_]u32{ 0x80000000, 0x40000000, 0x08000000, 0x00800000, 0x00100000, 0x00200000 }) |ch, mask| {
        if (mode & mask != 0) {
            result[0] = ch;
            break;
        }
    }
    if (mode & 0x20000000 != 0) result[1] = 'l' else if (mode & 0x02000000 != 0) result[1] = 'L';
    for ("rwxrwxrwx", 0..) |ch, i| {
        if (mode & (@as(u32, 0o400) >> @intCast(i)) != 0) result[2 + i] = ch;
    }
    return result;
}

fn digits(n: u64) usize {
    return if (n == 0) 1 else std.math.log10_int(n) + 1;
}

fn listEntries(io: Io, entries: []const p.Stat, opts: Options, out: *Io.Writer) !void {
    var uid: usize = 0;
    var gid: usize = 0;
    var length: usize = 0;
    if (opts.long) for (entries) |d| {
        uid = @max(uid, d.uid.len);
        gid = @max(gid, d.gid.len);
        length = @max(length, digits(d.length));
    };
    for (entries) |d| {
        if (opts.long) {
            // 9p ls reports mounted entries as type M, device zero.
            try out.print("{s} M 0 {s}", .{ modeString(d.mode), d.uid });
            try out.splatByteAll(' ', uid + 1 - d.uid.len);
            try out.writeAll(d.gid);
            try out.splatByteAll(' ', gid + 1 - d.gid.len + length - digits(d.length));
            const civil = if (@import("builtin").os.tag == .windows and opts.zone == null)
                calendar.Civil.localTime(io, null, d.mtime)
            else
                calendar.Civil.fromSeconds(d.mtime, calendar.Zone.lookup(opts.zone orelse "", d.mtime));
            try out.print("{d} {s} {d:>2} ", .{ d.length, calendar.months[civil.month - 1][0..3], civil.day });
            if (opts.now - d.mtime < 180 * 86400) {
                try out.print("{d:0>2}:{d:0>2} ", .{ civil.time.getHoursIntoDay(), civil.time.getMinutesIntoHour() });
            } else try out.print("{d:>5} ", .{@as(u32, @intCast(civil.year))});
        }
        if (opts.mark_directories) {
            try out.print("{s}{s}\n", .{ d.name, if (d.mode & 0x80000000 != 0) "/" else "" });
        } else try printName(out, d.name);
    }
}

fn list(io: Io, c: *Client, a: std.mem.Allocator, opts: Options, out: *Io.Writer) !void {
    const info = try c.stat();
    if (opts.directory or info.mode & 0x80000000 == 0) return listEntries(io, &.{info}, opts, out);
    try c.open(0);
    var entries: std.ArrayList(p.Stat) = .empty;
    var offset: u64 = 0;
    while (true) {
        const data = try c.read(offset);
        if (data.len == 0) break;
        offset += data.len;
        var rest = try a.dupe(u8, data);
        while (rest.len > 0) {
            if (rest.len < 2) return error.InvalidLength;
            const len = 2 + @as(usize, std.mem.readInt(u16, rest[0..2], .little));
            if (len > rest.len) return error.InvalidLength;
            try entries.append(a, try p.Stat.decode(rest[0..len]));
            rest = rest[len..];
        }
    }
    if (opts.sort) std.mem.sort(p.Stat, entries.items, opts.time, before);
    try listEntries(io, entries.items, opts, out);
}
// 9p con keeps a read in flight while writing to the same fid. A single
// event loop serializes sends and advances the shared offset on each reply.
fn console(io: Io, c: *Client, preserve_cr: bool, out: *Io.Writer) !void {
    try c.open(2);
    var input: [4096]u8 = undefined;
    var response: [capacity]u8 = undefined;
    const Result = union(enum) { local: anyerror!usize, remote: anyerror!Msg };
    var results: [2]Result = undefined;
    var tasks = Io.Select(Result).init(io, &results);
    defer tasks.cancelDiscard();
    var offset: u64 = 0;
    var read_tag = try c.send(.{ .kind = .Tread, .fid = c.fid, .offset = offset, .count = c.unit }, null);
    var write_tag: ?u16 = null;
    var pending: usize = 0;
    try tasks.concurrent(.local, consoleInput, .{ io, input[0..c.unit] });
    try tasks.concurrent(.remote, receive, .{ c.reader, response[0..c.limit] });
    while (true) switch (try tasks.await()) {
        .local => |result| {
            pending = try result;
            if (pending == 0 or input[0] == 0x12) return;
            write_tag = try c.send(.{ .kind = .Twrite, .fid = c.fid, .offset = offset, .data = input[0..pending] }, read_tag);
        },
        .remote => |result| {
            const r = result catch |err| if (err == error.EndOfStream) return else return err;
            if (c.debug) std.debug.print("9p <- {s} {d}\n", .{ @tagName(r.kind), r.tag });
            if (r.tag == read_tag) {
                if (r.kind == .Rerror) return;
                if (r.kind != .Rread) return error.UnexpectedReply;
                if (r.data.len == 0) return;
                if (r.data.len > c.unit) return error.InvalidLength;
                offset += r.data.len;
                if (preserve_cr) {
                    try out.writeAll(r.data);
                } else {
                    var lines = std.mem.splitScalar(u8, r.data, '\r');
                    while (lines.next()) |chunk| try out.writeAll(chunk);
                }
                try out.flush();
                read_tag = try c.send(.{ .kind = .Tread, .fid = c.fid, .offset = offset, .count = c.unit }, write_tag);
            } else if (r.tag == write_tag) {
                switch (r.kind) {
                    .Rerror => std.debug.print("write: {s}\n", .{r.ename}),
                    .Rwrite => {
                        if (r.count > pending) return error.InvalidLength;
                        if (r.count != pending) std.debug.print("write: short write\n", .{});
                        offset += r.count;
                    },
                    else => return error.UnexpectedReply,
                }
                write_tag = null;
                try tasks.concurrent(.local, consoleInput, .{ io, input[0..c.unit] });
            } else return error.InvalidTag;
            try tasks.concurrent(.remote, receive, .{ c.reader, response[0..c.limit] });
        },
    };
}

fn consoleInput(io: Io, buf: []u8) anyerror!usize {
    return Io.File.stdin().readStreaming(io, &.{buf}) catch |err| if (err == error.EndOfStream) 0 else err;
}

fn receive(reader: *Io.Reader, frame: []u8) anyerror!Msg {
    try reader.readSliceAll(frame[0..4]);
    const size = std.mem.readInt(u32, frame[0..4], .little);
    if (size < 7 or size > frame.len) return error.InvalidLength;
    try reader.readSliceAll(frame[4..size]);
    return Msg.decode(frame[0..size]);
}

fn transfer(io: Io, a: std.mem.Allocator, c: *Client, opts: Options, out: *Io.Writer) !void {
    try c.open(switch (opts.operation) {
        .read => 0,
        .write => 17,
        .rdwr => 2,
        else => unreachable,
    });
    try streamData(io, a, c, opts, out);
}
fn streamData(io: Io, a: std.mem.Allocator, c: *Client, opts: Options, out: *Io.Writer) !void {
    var offset: u64 = 0;
    var buf: [4096]u8 = undefined;
    if (opts.operation == .read) {
        while (true) {
            const data = try c.read(offset);
            if (data.len == 0) return;
            try out.writeAll(data);
            try out.flush();
            offset += data.len;
        }
    }
    if (opts.lines or opts.operation == .rdwr) {
        var input = Io.File.stdin().readerStreaming(io, &buf);
        var record = Io.Writer.Allocating.init(a);
        defer record.deinit();
        const quiet = c.quiet;
        c.quiet = true;
        defer c.quiet = quiet;
        var wrote = false;
        while (true) {
            if (opts.operation == .rdwr) {
                offset = 0;
                if (c.read(0)) |data| {
                    try out.print("{s}\n", .{data});
                    try out.flush();
                    offset = data.len;
                } else |err| switch (err) {
                    error.Remote => std.debug.print("read: {s}\n", .{c.remote_error}),
                    else => return err,
                }
            }
            const line = try nextLine(&input.interface, &record, opts.lines) orelse break;
            wrote = true;
            c.writeAt(&offset, line) catch |err| switch (err) {
                error.Remote => std.debug.print("write: {s}\n", .{c.remote_error}),
                error.ShortWrite => std.debug.print("write: short write\n", .{}),
                else => return err,
            };
        }
        if (opts.operation == .rdwr or wrote) return;
    } else while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&buf}) catch |err| if (err == error.EndOfStream) break else return err;
        try c.write(offset, buf[0..n]);
        offset += n;
    }
    if (offset == 0) try c.write(0, "");
}
/// A mounted connection. Keep its address stable until close.
pub const Session = struct {
    stream: Io.net.Stream,
    rb: [capacity]u8,
    wb: [capacity]u8,
    input: Io.net.Stream.Reader,
    output: Io.net.Stream.Writer,
    client: Client,

    pub fn connect(s: *Session, io: Io, address: Str, user: Str, aname: Str, debug: bool) !void {
        s.stream = try dial(io, address);
        errdefer s.stream.close(io);
        s.input = s.stream.reader(io, &s.rb);
        s.output = s.stream.writer(io, &s.wb);
        s.client = .{ .reader = &s.input.interface, .writer = &s.output.interface, .debug = debug };
        try s.client.mount(user, aname);
    }
    pub fn close(s: *Session, io: Io) void {
        s.stream.close(io);
    }
};
fn transferDescriptor(io: Io, session: *Session, read: bool, out: *Io.Writer) !void {
    const fdpass = @import("openfd.zig");
    if (!fdpass.supported) return error.Unsupported;
    // Read exactly the Ropenfd frame. Buffered read-ahead would swallow
    // the following control byte and discard its SCM_RIGHTS descriptor.
    session.input = session.stream.reader(io, &.{});
    const c = &session.client;
    _ = try c.call(.{ .kind = .Topenfd, .fid = c.fid, .mode = if (read) 0 else 17 });
    const file = try fdpass.receive(io, session.stream);
    defer file.close(io);
    const source = if (read) file else Io.File.stdin();
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = source.readStreaming(io, &.{&buf}) catch |err| if (err == error.EndOfStream) return else return err;
        if (read) {
            try out.writeAll(buf[0..n]);
            try out.flush();
        } else try file.writeStreamingAll(io, buf[0..n]);
    }
}

fn execute(io: Io, a: std.mem.Allocator, user: Str, opts: Options, path: Str, out: *Io.Writer) !void {
    if ((opts.operation == .readfd or opts.operation == .writefd) and !std.mem.startsWith(u8, opts.address, "unix!")) return error.Unsupported;
    var session: Session = undefined;
    try session.connect(io, opts.address, user, opts.aname, opts.debug);
    defer session.close(io);
    const c = &session.client;
    if (opts.operation == .create) {
        const parts = std.mem.cutScalarLast(u8, path, '/') orelse .{ "", path };
        try c.walk(parts[0]);
        _ = try c.call(.{ .kind = .Tcreate, .fid = 2, .name = parts[1], .perm = 0o666 });
    } else {
        try c.walk(path);
        switch (opts.operation) {
            .rm => {
                _ = try c.call(.{ .kind = .Tremove, .fid = 2 });
                return;
            },
            .readfd, .writefd => return transferDescriptor(io, &session, opts.operation == .readfd, out),
            .con => return console(io, c, opts.preserve_cr, out),
            .ls => try list(io, c, a, opts, out),
            .stat => try printStat(out, try c.stat()),
            .read, .write, .rdwr => try transfer(io, a, c, opts, out),
            .create => unreachable,
        }
    }
    _ = try c.call(.{ .kind = .Tclunk, .fid = 2 });
}
pub fn run(io: Io, a: std.mem.Allocator, user: Str, namespace: ?Str, display: ?Str, argv: Args, out: *Io.Writer) !u8 {
    return runWithZone(io, a, user, namespace, display, null, argv, out);
}
pub fn runWithZone(io: Io, a: std.mem.Allocator, user: Str, namespace: ?Str, display: ?Str, timezone: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var opts = Options{ .operation = .ls, .address = "" };
    var args = argv;
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        const flag = args[0];
        args = args[1..];
        if (eq(flag, "-n")) continue;
        if (eq(flag, "-D")) {
            opts.debug = true;
            continue;
        }
        if (args.len == 0) return error.Usage;
        if (eq(flag, "-a")) opts.address = args[0] else if (eq(flag, "-A")) opts.aname = args[0] else return error.Usage;
        args = args[1..];
    }
    if (args.len == 0) return error.Usage;
    opts.operation = std.meta.stringToEnum(Operation, args[0]) orelse return error.Usage;
    args = args[1..];
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        if (eq(args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |flag| {
            if (opts.operation == .write and flag == 'l') {
                opts.lines = true;
            } else if (opts.operation == .con and flag == 'r') {
                opts.preserve_cr = true;
            } else if (opts.operation == .ls) switch (flag) {
                'd' => opts.directory = true,
                'l' => opts.long = true,
                'n' => opts.sort = false,
                't' => opts.time = true,
                else => return error.Usage,
            } else return error.Usage;
        }
        args = args[1..];
    }
    if (args.len == 0 and opts.operation == .ls) args = &.{"."};
    if (args.len == 0 or (args.len != 1 and opts.operation != .ls and opts.operation != .rm and opts.operation != .create)) return error.Usage;
    var zone: ?[]u8 = null;
    defer if (zone) |bytes| a.free(bytes);
    if (opts.long) {
        opts.now = Io.Timestamp.now(io, .real).toSeconds();
        if (@import("builtin").os.tag != .windows or timezone != null) {
            zone = Io.Dir.cwd().readFileAlloc(io, timezone orelse "/etc/localtime", a, .limited(65536)) catch null;
            opts.zone = zone orelse "";
        }
    }
    var status: u8 = 0;
    for (args) |path| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var options = opts;
        var remote: Str = path;
        if (opts.address.len == 0) {
            const ns = try @import("namespace.zig").getns(io, arena.allocator(), user, namespace, display);
            const parts = std.mem.cutScalar(u8, path, '/') orelse .{ path, "" };
            const endpoint = try std.fs.path.join(arena.allocator(), &.{ ns, parts[0] });
            options.address = try std.fmt.allocPrint(arena.allocator(), "unix!{s}", .{endpoint});
            remote = parts[1];
        }
        execute(io, arena.allocator(), user, options, remote, out) catch |err| {
            if (err != error.Remote) std.debug.print("9p: {s}: {s}\n", .{ path, @errorName(err) });
            status = 1;
        };
    }
    return status;
}

fn nextLine(reader: *Io.Reader, record: *Io.Writer.Allocating, keep_newline: bool) !?Str {
    record.clearRetainingCapacity();
    const len = try reader.streamDelimiterEnding(&record.writer, '\n');
    if (reader.seek != reader.end) {
        reader.toss(1);
        if (keep_newline) try record.writer.writeByte('\n');
    } else if (len == 0) return null;
    // Brdstr consumes the full line. The line-oriented commands then
    // send strlen(line) bytes, even when that is a zero-length write.
    return std.mem.sliceTo(record.written(), 0);
}

test "line mode preserves empty lines and unterminated input" {
    var input = Io.Reader.fixed("\nabc\nlast");
    var result = Io.Writer.Allocating.init(std.testing.allocator);
    defer result.deinit();
    try std.testing.expectEqualStrings("\n", (try nextLine(&input, &result, true)).?);
    try std.testing.expectEqualStrings("abc", (try nextLine(&input, &result, false)).?);
    try std.testing.expectEqualStrings("last", (try nextLine(&input, &result, true)).?);
    try std.testing.expect((try nextLine(&input, &result, true)) == null);
}

fn serveTestPeer(io: Io, stream: Io.net.Stream) !void {
    defer stream.close(io);
    var rb: [capacity]u8 = undefined;
    var wb: [capacity]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    try @import("ramfs.zig").serve(io, std.testing.allocator, "tester", &reader.interface, &writer.interface, false);
}

test "9P client and ramfs interoperate over a loopback stream" {
    const io = std.testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const stream = try listener.socket.address.connect(io, .{ .mode = .stream });
    var live = true;
    defer if (live) stream.close(io);
    const peer = try listener.accept(io);
    var server = io.concurrent(serveTestPeer, .{ io, peer }) catch |err| {
        peer.close(io);
        return err;
    };
    defer {
        stream.close(io);
        live = false;
        server.await(io) catch |err| std.debug.panic("server failed: {s}", .{@errorName(err)});
    }
    var rb: [capacity]u8 = undefined;
    var wb: [capacity]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    var c = Client{ .reader = &reader.interface, .writer = &writer.interface };
    try c.mount("tester", "");
    try c.walk("file");
    try c.open(2);
    const payload: [5000]u8 = @splat(120);
    try c.write(0, &payload);
    try std.testing.expectEqual(5000, (try c.stat()).length);
    try std.testing.expectEqualStrings(payload[0..4096], try c.read(0));
    try std.testing.expectEqualStrings(payload[4096..], try c.read(4096));
    _ = try c.call(.{ .kind = .Tclunk, .fid = 2 });
}

// Keep the parent fid for Tcreate. Only an explicit missing leaf permits
// creation. A failed parent walk, denied access or broken connection does not.
fn netWalk(c: *Client, path: Str) !bool {
    if (path.len == 0 or path[path.len - 1] == '/') {
        try c.walk(path);
        return true;
    }
    const parts = std.mem.cutScalarLast(u8, path, '/') orelse .{ "", path };
    try c.walk(parts[0]);
    var walk = Msg{ .kind = .Twalk, .fid = c.fid, .newfid = c.fid + 1, .nwalk = 1 };
    walk.names[0] = parts[1];
    const reply = try c.exchange(walk);
    if (reply.kind == .Rerror) {
        if (eq(reply.ename, "file does not exist") or eq(reply.ename, "not found") or eq(reply.ename, "no such file or directory")) return false;
        return error.Remote;
    }
    if (reply.nwalk != 1) return error.PartialWalk;
    c.fid += 1;
    return true;
}

fn netOpenWrite(c: *Client, path: Str) !void {
    if (try netWalk(c, path)) {
        if ((try c.stat()).mode & 0x80000000 != 0) return error.IsDir;
        return c.open(17);
    }
    const leaf = if (std.mem.cutScalarLast(u8, path, '/')) |parts| parts[1] else path;
    if (eq(leaf, ".") or eq(leaf, "..")) return error.BadName;
    const reply = try c.call(.{ .kind = .Tcreate, .fid = c.fid, .name = leaf, .mode = 1, .perm = 0o666 });
    if (reply.iounit != 0) c.unit = @min(c.unit, reply.iounit);
}

/// Fetch an Acme buffer from a named service, using the walked fid for
/// both the type check and the read. Return true for a directory.
pub fn fetchBuffer(io: Io, a: std.mem.Allocator, user: Str, address: Str, path: Str, out: *Io.Writer) !bool {
    var s: Session = undefined;
    try s.connect(io, address, user, "", false);
    defer s.close(io);
    const c = &s.client;
    if (!try netWalk(c, path)) return error.MissingLeaf;
    const directory = (try c.stat()).mode & 0x80000000 != 0;
    if (directory) {
        var names = Io.Writer.Allocating.init(a);
        defer names.deinit();
        try list(io, c, a, .{ .address = address, .operation = .ls, .mark_directories = true }, &names.writer);
        try @import("columns.zig").arrange(a, names.written(), out);
    } else try transfer(io, a, c, .{ .address = address, .operation = .read }, out);
    _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
    return directory;
}

pub fn putBuffer(io: Io, user: Str, address: Str, path: Str, bytes: Str) !void {
    var s: Session = undefined;
    try s.connect(io, address, user, "", false);
    defer s.close(io);
    const c = &s.client;
    try netOpenWrite(c, path);
    if (bytes.len != 0) try c.write(0, bytes);
    _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
}

/// Netfiles helpers for services already posted in the local 9P namespace.
pub fn netfile(io: Io, alloc: std.mem.Allocator, user: Str, env: *const std.process.Environ.Map, cmd: @import("command.zig").Command, argv: Args, out: *Io.Writer) !u8 {
    const directory = cmd == .netfileget and argv.len != 0 and eq(argv[0], "-d");
    const args = argv[@intFromBool(directory)..];
    if (args.len != 2) {
        std.debug.print("usage: {s}{s} system path\n", .{ @tagName(cmd), if (cmd == .netfileget) " [-d]" else "" });
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    if (args[0].len == 0 or eq(args[0], ".") or eq(args[0], "..") or std.mem.findAny(u8, args[0], "/\\") != null) return error.InvalidService;
    const path = try std.fs.path.join(a, &.{ ns, args[0] });
    const address = try std.fmt.allocPrint(a, "unix!{s}", .{path});
    const opts = Options{ .address = address, .operation = if (directory) .ls else if (cmd == .netfileput) .write else .read, .mark_directories = directory };
    if (cmd == .netfilestat) {
        var session: Session = undefined;
        try session.connect(io, address, user, "", false);
        defer session.close(io);
        const c = &session.client;
        c.quiet = true;
        c.walk(args[1]) catch |err| switch (err) {
            error.Remote, error.PartialWalk => {
                try out.writeAll("nonexistent\n");
                return 0;
            },
            else => return err,
        };
        const stat = try c.stat();
        try out.writeAll(if (stat.mode & 0x80000000 != 0) "directory\n" else "file\n");
        _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
    } else if (cmd == .netfileput) {
        var session: Session = undefined;
        try session.connect(io, address, user, "", false);
        defer session.close(io);
        const c = &session.client;
        try netOpenWrite(c, args[1]);
        try streamData(io, a, c, opts, out);
        _ = try c.call(.{ .kind = .Tclunk, .fid = c.fid });
    } else execute(io, a, user, opts, args[1], out) catch |err| {
        if (err != error.Remote) std.debug.print("{s}: {s}\n", .{ @tagName(cmd), @errorName(err) });
        return 1;
    };
    return 0;
}

test "9p ls long mode bits, column widths, quoting and exact six-month cutoff" {
    const t = std.testing;
    const entries = [_]p.Stat{
        .{ .mode = 0xa00001ed, .uid = "a", .gid = "team", .length = 5, .mtime = 0, .name = "a b" },
        .{ .mode = 0x42000180, .uid = "bee", .gid = "g", .length = 109, .mtime = 3660, .name = "ali's" },
    };
    var buf = Io.Writer.Allocating.init(t.allocator);
    defer buf.deinit();
    try listEntries(t.io, &entries, .{ .operation = .ls, .address = "", .long = true, .now = 180 * 86400, .zone = "" }, &buf.writer);
    try t.expectEqualStrings("dlrwxr-xr-x M 0 a   team   5 Jan  1  1970 'a b'\naLrw------- M 0 bee g    109 Jan  1 01:01 'ali''s'\n", buf.written());
}

test "console skips a pending tag across wraparound" {
    var client = Client{ .reader = undefined, .writer = undefined, .tag = p.notag - 1 };
    try std.testing.expectEqual(p.notag - 1, client.nextTag(0));
    try std.testing.expectEqual(1, client.nextTag(0));
    try std.testing.expectEqual(2, client.nextTag(null));
}

test "9p write -l and rdwr consume complete records past embedded NULs" {
    const t = std.testing;
    var input = Io.Reader.fixed("ab\x00cd\n\x00xyz\nend");
    var result = Io.Writer.Allocating.init(t.allocator);
    defer result.deinit();
    try t.expectEqualStrings("ab", (try nextLine(&input, &result, true)).?);
    try t.expectEqualStrings("", (try nextLine(&input, &result, false)).?);
    try t.expectEqualStrings("end", (try nextLine(&input, &result, true)).?);
    try t.expect((try nextLine(&input, &result, true)) == null);
}
