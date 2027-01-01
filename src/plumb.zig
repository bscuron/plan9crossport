const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Attribute = struct { name: Str, value: Str };
const attr_size = 4096;

fn cstr(text: Str) Str {
    return std.mem.sliceTo(text, 0);
}

// Header fields and data borrow the input. Parsed attributes use the arena.
pub const Message = struct {
    src: Str = "",
    dst: Str = "",
    wdir: Str = "",
    kind: Str = "text",
    attrs: std.ArrayList(Attribute) = .empty,
    data: Str = "",

    pub fn lookup(m: Message, key: Str) ?Str {
        for (m.attrs.items) |attr| if (std.mem.eql(u8, cstr(attr.name), cstr(key))) return cstr(attr.value);
        return null;
    }
    /// Append a list in order, retaining duplicates and borrowing its strings.
    pub fn addAttr(m: *Message, a: Allocator, attrs: []const Attribute) !void {
        try m.attrs.appendSlice(a, attrs);
    }
    /// Remove only the first matching attribute. Strings belong to the arena.
    pub fn delAttr(m: *Message, key: Str) bool {
        for (m.attrs.items, 0..) |attr, i| if (std.mem.eql(u8, cstr(attr.name), cstr(key))) {
            _ = m.attrs.orderedRemove(i);
            return true;
        };
        return false;
    }
    pub fn addAttrs(m: *Message, a: Allocator, input: Str) !void {
        var rest = cstr(input);
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t");
            const n = std.mem.findAny(u8, rest, " \t\n=") orelse break;
            if (rest[n] != '=') break;
            const key = rest[0..n];
            rest = rest[n + 1 ..];
            var val: [attr_size]u8 = undefined;
            var len: usize = 0;
            var quoted = false;
            while (rest.len > 0 and rest[0] != '\n' and len < val.len) {
                const ch = rest[0];
                rest = rest[1..];
                if (ch == '\'') {
                    if (quoted and rest.len > 0 and rest[0] == '\'') rest = rest[1..] else {
                        quoted = !quoted;
                        continue;
                    }
                } else if (!quoted and (ch == ' ' or ch == '\t')) break;
                val[len] = ch;
                len += 1;
            }
            try m.attrs.append(a, .{ .name = try a.dupe(u8, key), .value = try a.dupe(u8, val[0..len]) });
        }
    }
    pub fn pack(m: Message, w: *Io.Writer) !void {
        try w.print("{s}\n{s}\n{s}\n{s}\n", .{ cstr(m.src), cstr(m.dst), cstr(m.wdir), cstr(m.kind) });
        try m.packAttrs(w);
        try w.print("\n{d}\n{s}", .{ m.data.len, m.data });
    }
    pub fn packAttrs(m: Message, w: *Io.Writer) !void {
        for (m.attrs.items, 0..) |attr, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s}=", .{cstr(attr.name)});
            const value = cstr(attr.value);
            if (std.mem.findAny(u8, value, " '=\t") == null) {
                try w.writeAll(value);
                continue;
            }
            try w.writeByte('\'');
            // The C quote buffer reserves space for the final quote
            // and terminator. Unquoted strings bypass that buffer.
            var used: usize = 1;
            for (value) |ch| {
                if (used >= attr_size - 2) break;
                used += if (ch == '\'') @as(usize, 2) else 1;
                try w.writeByte(ch);
                if (ch == '\'') try w.writeByte(ch);
            }
            try w.writeByte('\'');
        }
    }
    /// Consume one message from a stream, leaving further frames in input.
    pub fn unpack(a: Allocator, input: *Str) !Message {
        return decode(a, input, null);
    }

    fn decode(a: Allocator, input: *Str, more: ?*usize) !Message {
        if (more) |remaining| remaining.* = 0;
        var fields: [6]Str = undefined;
        var rest = input.*;
        for (&fields) |*f| {
            const n = std.mem.findScalar(u8, rest, '\n') orelse return error.Incomplete;
            f.* = cstr(rest[0..n]);
            rest = rest[n + 1 ..];
        }
        const count = @import("strtol.zig").atoi(fields[5]);
        if (count < 0) return error.InvalidLength;
        const len: usize = @intCast(count);
        if (len > rest.len) {
            if (more) |remaining| remaining.* = len - rest.len;
            return error.Incomplete;
        }
        if (more != null and len != rest.len) return error.InvalidLength;
        var m = Message{ .src = fields[0], .dst = fields[1], .wdir = fields[2], .kind = fields[3], .data = rest[0..len] };
        try m.addAttrs(a, fields[4]);
        input.* = rest[len..];
        return m;
    }
};

pub const plumbpack = Message.pack;
pub const plumbpackattr = Message.packAttrs;
pub const plumbunpackattr = Message.addAttrs;
pub const plumblookup = Message.lookup;
pub const plumbaddattr = Message.addAttr;
pub const plumbdelattr = Message.delAttr;

/// Unlike Message.unpack, these entry points require exactly one frame
/// and return a copy independent of the input. Release it with plumbfree.
pub const OwnedMessage = struct {
    message: Message,
    arena: std.heap.ArenaAllocator,
};

pub fn plumbunpackpartial(a: Allocator, bytes: Str, more: ?*usize) !?OwnedMessage {
    var remaining: usize = 0;
    defer if (more) |p| {
        p.* = remaining;
    };
    var arena = std.heap.ArenaAllocator.init(a);
    var input: Str = arena.allocator().dupeSentinel(u8, bytes, 0) catch |err| {
        arena.deinit();
        return err;
    };
    const msg = Message.decode(arena.allocator(), &input, &remaining) catch |err| {
        arena.deinit();
        if (err == error.Incomplete or err == error.InvalidLength) return null;
        return err;
    };
    return .{ .message = msg, .arena = arena };
}

pub fn plumbunpack(a: Allocator, bytes: Str) !?OwnedMessage {
    return plumbunpackpartial(a, bytes, null);
}

/// Receive one libplumb record. The first read must contain all six
/// header lines and no bytes from another message. As in fid.c, only
/// a short payload calls for further reads, limited to its missing bytes.
pub fn plumbrecv(a: Allocator, reader: *Io.Reader) !?OwnedMessage {
    var frame = try Io.Writer.Allocating.initCapacity(a, 8192);
    defer frame.deinit();
    while (frame.writer.end == 0) {
        _ = reader.stream(&frame.writer, .limited(8192)) catch |err| switch (err) {
            error.EndOfStream => return null,
            else => return err,
        };
    }
    var more: usize = 0;
    const result = try plumbunpackpartial(a, frame.written(), &more);
    if (more == 0) return result;
    reader.streamExact(&frame.writer, more) catch |err| switch (err) {
        error.EndOfStream => return null,
        else => return err,
    };
    return plumbunpack(a, frame.written());
}

pub fn plumbfree(owned: *OwnedMessage) void {
    owned.arena.deinit();
    owned.* = undefined;
}

test "binary message framing, quoted attributes, duplicate keys and short reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "src\nedit\n/tmp\ntext\na='one ''two'' =' a=2 b=\n3\nx\x00y";
    var data: Str = raw[0 .. raw.len - 1];
    try std.testing.expectError(error.Incomplete, Message.unpack(a, &data));
    data = raw ++ "next";
    const m = try Message.unpack(a, &data);
    try std.testing.expectEqualStrings("next", data);
    try std.testing.expectEqualStrings("one 'two' =", m.lookup("a").?);
    var w = Io.Writer.Allocating.init(a);
    try m.pack(&w.writer);
    try std.testing.expectEqualStrings(raw, w.written());
}

test "exact libplumb messages own the input and report missing payload bytes" {
    const t = std.testing;
    const header = "src\nedit\n/tmp\ntext\na=1 a=two\n0x3-bytes\n";
    var more: usize = 99;
    try t.expect(try plumbunpackpartial(t.allocator, "src\n", &more) == null);
    try t.expectEqual(0, more);
    try t.expect(try plumbunpackpartial(t.allocator, header ++ "x", &more) == null);
    try t.expectEqual(2, more);
    try t.expect(try plumbunpackpartial(t.allocator, header ++ "long", &more) == null);
    try t.expectEqual(0, more);

    var frame = (header ++ "x\x00y").*;
    var owned = (try plumbunpack(t.allocator, &frame)).?;
    defer plumbfree(&owned);
    @memset(&frame, 0);
    const m = &owned.message;
    try t.expectEqualStrings("src", m.src);
    try t.expectEqualStrings("x\x00y", m.data);
    try t.expect(plumbdelattr(m, "a"));
    try t.expect(!plumbdelattr(m, "absent"));
    try t.expectEqualStrings("two", plumblookup(m.*, "a").?);
}

test "plumb attributes stop at NUL and parse another name after 4096 decoded bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m = Message{};
    const xs: [4096]u8 = @splat('x');
    try plumbunpackattr(&m, arena.allocator(), "a=" ++ &xs ++ "b=2\x00 c=3");
    try std.testing.expectEqual(4096, m.lookup("a").?.len);
    try std.testing.expectEqualStrings("2", m.lookup("b").?);
    try std.testing.expect(m.lookup("c") == null);
}

test "plumbunpackattr copies keys and values and stops at a malformed name" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var m = Message{};
    var attrs = "alpha='a''b' empty= =zero malformed after=skip".*;
    try plumbunpackattr(&m, arena.allocator(), &attrs);
    @memset(&attrs, '!');
    try t.expectEqualStrings("a'b", m.lookup("alpha").?);
    try t.expectEqualStrings("", m.lookup("empty").?);
    try t.expectEqualStrings("zero", m.lookup("").?);
    try t.expect(m.lookup("after") == null);
    var w = Io.Writer.Allocating.init(arena.allocator());
    try m.packAttrs(&w.writer);
    try t.expectEqualStrings("alpha='a''b' empty= =zero", w.written());
}

test "plumbrecv keeps the first read atomic and completes only the missing payload" {
    const t = std.testing;
    const header = "s\nd\nw\ntext\na='b c'\n";
    const small = header ++ "3\nx\x00z";
    const payload: [8999]u8 = @splat('X');
    const large = header ++ "9000\n" ++ &payload ++ "!";
    for ([_]Str{ "", "s\n", small ++ small, small[0 .. small.len - 1], large[0 .. large.len - 1] }) |input| {
        var r = Io.Reader.fixed(input);
        try t.expect(try plumbrecv(t.allocator, &r) == null);
        try t.expectEqual(0, r.bufferedLen());
    }

    // The same trailing record invalidates a frame one byte short
    // of 8192 but is untouched at the exact read boundary.
    var short = Io.Reader.fixed(header ++ "8167\n" ++ payload[0..8167] ++ small);
    try t.expect(try plumbrecv(t.allocator, &short) == null);
    try t.expectEqualStrings(small[1..], short.buffered());
    var exact = Io.Reader.fixed(header ++ "8168\n" ++ payload[0..8168] ++ small);
    var full = (try plumbrecv(t.allocator, &exact)).?;
    defer plumbfree(&full);
    try t.expectEqual(8168, full.message.data.len);
    try t.expectEqualStrings(small, exact.buffered());

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "records", .data = large ++ small });
    const file = try tmp.dir.openFile(t.io, "records", .{});
    defer file.close(t.io);
    var scratch: [8192]u8 = undefined;
    var r = file.readerStreaming(t.io, &scratch);
    var first = (try plumbrecv(t.allocator, &r.interface)).?;
    defer plumbfree(&first);
    try t.expectEqual(large.len, r.logicalPos());
    var second = (try plumbrecv(t.allocator, &r.interface)).?;
    defer plumbfree(&second);
    try t.expectEqualStrings("x\x00z", second.message.data);
    try t.expectEqualStrings("b c", first.message.lookup("a").?);
    try t.expectEqualStrings(&payload ++ "!", first.message.data);
    try t.expectEqual(0, first.message.data.ptr[first.message.data.len]);
    try t.expect(try plumbrecv(t.allocator, &r.interface) == null);
}

fn usage() u8 {
    std.debug.print("usage: plumb [-p plumbfile] [-a 'attr=value ...'] [-s src] [-d dst] [-t type] [-w wdir] -i | data1\n", .{});
    return 1;
}
pub fn run(io: Io, gpa: Allocator, user: Str, env: *const std.process.Environ.Map, argv: []const [:0]const u8) !u8 {
    return send(io, gpa, user, env, argv, .stdin());
}
fn send(io: Io, gpa: Allocator, user: Str, env: *const std.process.Environ.Map, argv: []const [:0]const u8, source: Io.File) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var m = Message{ .src = "plumb", .wdir = try std.process.currentPathAlloc(io, a) };
    var input = false;
    var debug = false;
    var path: ?Str = null;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, flags, "-")) break;
        for (flags, 0..) |flag, i| {
            if (flag == '9') {
                debug = true;
                continue;
            }
            if (flag == 'i') {
                input = true;
                continue;
            }
            const value: Str = if (i + 1 < flags.len) flags[i + 1 ..] else blk: {
                if (args.len == 0) return usage();
                const arg = args[0];
                args = args[1..];
                break :blk arg;
            };
            switch (flag) {
                'a' => try m.addAttrs(a, value),
                'd' => m.dst = value,
                's' => m.src = value,
                'p' => path = value,
                'k', 't' => m.kind = value,
                'w' => m.wdir = value,
                else => return usage(),
            }
            break;
        }
    }
    if (input != (args.len == 0)) return usage();
    var session: @import("client.zig").Session = undefined;
    const file: ?Io.File = if (path) |p| Io.Dir.cwd().openFile(io, p, .{ .mode = .write_only }) catch |err| {
        std.debug.print("plumb: can't open plumb file: {s}\n", .{if (err == error.FileNotFound) "No such file or directory" else @errorName(err)});
        return 1;
    } else null;
    if (file == null) {
        const ns = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
        const addr = try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns});
        session.connect(io, addr, user, "", debug) catch |err| {
            const why: Str = switch (err) {
                error.Canceled => return error.Canceled,
                error.FileNotFound => "No such file or directory",
                error.ConnectionRefused => "Connection refused",
                else => @errorName(err),
            };
            std.debug.print("plumb: can't open plumb file: dial {s}: connect {s}: {s}\n", .{ addr, addr[5..], why });
            return 1;
        };
    }
    defer if (file) |f| f.close(io) else session.close(io);
    if (file == null) {
        try session.client.walk("send");
        try session.client.open(1);
        session.client.quiet = true;
    }
    if (input) {
        var buf: [8192]u8 = undefined;
        var r = source.readerStreaming(io, &buf);
        m.data = try r.interface.allocRemaining(a, .unlimited);
        if (m.lookup("action") == null) try m.addAttrs(a, "action=showdata");
    }
    // libplumb accepts only the descriptor obtained from plumbopen.
    if (file != null) {
        std.debug.print("plumb: can't send message: fd is not the plumber\n", .{});
        return 1;
    }
    var offset: u64 = 0;
    for (0..@max(1, args.len)) |i| {
        if (!input) m.data = args[i];
        var w = Io.Writer.Allocating.init(gpa);
        defer w.deinit();
        try m.pack(&w.writer);
        const bytes = w.written();
        session.client.write(offset, bytes) catch |err| {
            if (err != error.Remote) return err;
            std.debug.print("plumb: can't send message: {s}\n", .{session.client.remote_error});
            return 1;
        };
        offset += bytes.len;
    }
    _ = try session.client.call(.{ .kind = .Tclunk, .fid = 2 });
    return 0;
}

pub fn macedit(io: Io, gpa: Allocator, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    if (args.len == 0) return 1;
    const path = args[0];
    if (std.mem.indexOfScalar(u8, path, ' ') == null) return run(io, gpa, user, env, &.{ "-d", "edit", "--", path });
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const name = try gpa.dupe(u8, std.fs.path.basename(path));
    defer gpa.free(name);
    std.mem.replaceScalar(u8, name, ' ', '_');
    const attrs = try std.fmt.allocPrintSentinel(gpa, "action=showdata filename=/BadName/{s}", .{name}, 0);
    defer gpa.free(attrs);
    return send(io, gpa, user, env, &.{ "-i", "-d", "edit", "-a", attrs }, file);
}

pub fn vwhois(io: Io, gpa: Allocator, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    const pid = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    var status: u8 = 0;
    for (args) |sender| {
        const attrs = try std.fmt.allocPrintSentinel(gpa, "filetype=vwhois digest={s}.{d} mailtype=new sender={s}", .{ sender, pid, sender }, 0);
        defer gpa.free(attrs);
        status = try run(io, gpa, user, env, &.{ "-d", "seemail", "-a", attrs, "Mail/mbox/XXXvwhois" });
    }
    return status;
}
