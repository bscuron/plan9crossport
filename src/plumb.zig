const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Attribute = struct { name: Str, value: Str };
// Field slices borrow the input. Use an arena for the list and decoded values.
pub const Message = struct {
    src: Str = "",
    dst: Str = "",
    wdir: Str = "",
    kind: Str = "text",
    attrs: std.ArrayList(Attribute) = .empty,
    data: Str = "",

    pub fn lookup(m: Message, key: Str) ?Str {
        for (m.attrs.items) |attr| if (std.mem.eql(u8, attr.name, key)) return attr.value;
        return null;
    }
    pub fn addAttrs(m: *Message, a: Allocator, input: Str) !void {
        var rest = input;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t");
            const n = std.mem.findAny(u8, rest, " \t\n=") orelse break;
            if (rest[n] != '=') break;
            const key = rest[0..n];
            rest = rest[n + 1 ..];
            var val: std.ArrayList(u8) = .empty;
            var quoted = false;
            while (rest.len > 0 and rest[0] != '\n') {
                const ch = rest[0];
                rest = rest[1..];
                if (ch == '\'') {
                    if (quoted and rest.len > 0 and rest[0] == '\'') rest = rest[1..] else {
                        quoted = !quoted;
                        continue;
                    }
                } else if (!quoted and (ch == ' ' or ch == '\t')) break;
                try val.append(a, ch);
            }
            try m.attrs.append(a, .{ .name = key, .value = val.items });
        }
    }
    pub fn pack(m: Message, w: *Io.Writer) !void {
        try w.print("{s}\n{s}\n{s}\n{s}\n", .{ m.src, m.dst, m.wdir, m.kind });
        try m.packAttrs(w);
        try w.print("\n{d}\n{s}", .{ m.data.len, m.data });
    }
    pub fn packAttrs(m: Message, w: *Io.Writer) !void {
        for (m.attrs.items, 0..) |attr, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s}=", .{attr.name});
            if (std.mem.findAny(u8, attr.value, " '=\t") == null) {
                try w.writeAll(attr.value);
                continue;
            }
            try w.writeByte('\'');
            for (attr.value) |ch| {
                try w.writeByte(ch);
                if (ch == '\'') try w.writeByte(ch);
            }
            try w.writeByte('\'');
        }
    }
    pub fn unpack(a: Allocator, input: *Str) !Message {
        var fields: [6]Str = undefined;
        var rest = input.*;
        for (&fields) |*f| {
            const n = std.mem.findScalar(u8, rest, '\n') orelse return error.Incomplete;
            f.* = rest[0..n];
            rest = rest[n + 1 ..];
        }
        const len = try std.fmt.parseInt(usize, fields[5], 10);
        if (len > rest.len) return error.Incomplete;
        var m = Message{ .src = fields[0], .dst = fields[1], .wdir = fields[2], .kind = fields[3], .data = rest[0..len] };
        try m.addAttrs(a, fields[4]);
        input.* = rest[len..];
        return m;
    }
};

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
