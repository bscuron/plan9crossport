const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const vt = @import("venti.zig");
const Score = vt.Score;

fn string(in: *Io.Reader) !Str {
    const n = try in.takeInt(u16, .big);
    if (n > 1024) return error.StringTooLong;
    return in.take(n);
}

fn hello(version: vt.Version, body: Str) !void {
    var in = Io.Reader.fixed(body);
    if (!std.mem.eql(u8, try string(&in), if (version == .v02) "02" else "04")) return error.InvalidVersion;
    _ = try string(&in);
    if (try in.takeByte() != 0) return error.UnsupportedEncoding;
    for (0..2) |_| try in.discardAll(try in.takeByte());
    if (in.bufferedLen() != 0) return error.InvalidHello;
}

const Response = struct {
    out: *Io.Writer,
    version: vt.Version,
    tag: u8,
    fn send(r: Response, op: u8, body: Str) !void {
        try vt.putLength(r.out, r.version, 2 + body.len);
        try r.out.writeAll(&.{ op, r.tag });
        try r.out.writeAll(body);
        try r.out.flush();
    }
    fn fail(r: Response, text: Str) !void {
        const n = @min(text.len, 1024);
        try vt.putLength(r.out, r.version, n + 4);
        try r.out.writeAll(&.{ 1, r.tag });
        try r.out.writeInt(u16, @intCast(n), .big);
        try r.out.writeAll(text[0..n]);
        try r.out.flush();
    }
};

/// A synchronous Venti 02/04 service. The store implements read(link, kind,
/// buf) ![]const u8, write(kind, data) !Score and sync() !void. A returned
/// read slice must remain valid until the reply has been sent.
pub fn serve(a: Alloc, in: *Io.Reader, out: *Io.Writer, store: anytype, max_block: u32, verbose: bool) !void {
    const version = try vt.negotiate(in, out);
    var connected = false;
    var packet: std.ArrayList(u8) = .empty;
    defer packet.deinit(a);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(a);
    while (true) {
        _ = in.peekByte() catch |err| if (err == error.EndOfStream) return else return err;
        const n = try vt.getLength(in, version);
        if (n < 2 or n > max_block +| 4096) return error.InvalidPacket;
        const op = try in.takeByte();
        const response = Response{ .out = out, .version = version, .tag = try in.takeByte() };
        if (verbose) std.debug.print("venti: request {d} tag {d}, {d} bytes\n", .{ op, response.tag, n - 2 });
        try packet.resize(a, n - 2);
        const body = packet.items;
        try in.readSliceAll(body);
        if (!connected) {
            if (op != 4 or response.tag != 0) return error.InvalidHello;
            try hello(version, body);
            try response.send(5, "\x00\x09anonymous\x00\x00");
            connected = true;
            continue;
        }
        switch (op) {
            2 => try response.send(3, ""),
            6 => return,
            12 => {
                if (body.len != 24 and body.len != 26) return error.InvalidPacket;
                const link = body[0..20].*;
                const kind = vt.fromDisk(body[20]);
                if (kind == vt.corrupt) {
                    try response.fail("invalid block type");
                    continue;
                }
                const count = if (body.len == 24) std.mem.readInt(u16, body[22..24], .big) else std.mem.readInt(u32, body[22..26], .big);
                const limit = if (version == .v02) @min(max_block, 65533) else max_block;
                try data.resize(a, @min(limit, count));
                const bytes = store.read(link, kind, data.items) catch |err| {
                    try response.fail(switch (@as(anyerror, err)) {
                        error.NotFound => "no such block",
                        error.BlockTooLarge => "read too small",
                        else => @errorName(err),
                    });
                    continue;
                };
                if (bytes.len > data.items.len) {
                    try response.fail("read too large");
                    continue;
                }
                try response.send(13, bytes);
            },
            14 => {
                if (body.len < 4) return error.InvalidPacket;
                const kind = vt.fromDisk(body[0]);
                if (kind == vt.corrupt or body.len - 4 > max_block) {
                    try response.fail("invalid block");
                    continue;
                }
                const link = store.write(kind, body[4..]) catch |err| {
                    try response.fail(if (err == error.ReadOnly) "read-only server" else @errorName(err));
                    continue;
                };
                try response.send(15, &link);
            },
            16 => {
                store.sync() catch |err| {
                    try response.fail(@errorName(err));
                    continue;
                };
                try response.send(17, "");
            },
            else => try response.fail("unsupported request"),
        }
    }
}

const Endpoint = struct {
    io: Io,
    a: Alloc,
    upstream: ?*vt.Client = null,
    lock: Io.Mutex = .init,
    verbose: bool = false,
    fn session(e: *Endpoint, in: *Io.Reader, out: *Io.Writer) !void {
        try serve(e.a, in, out, e, 16 * 1024 * 1024, e.verbose);
    }
    fn read(e: *Endpoint, link: Score, kind: u8, buf: []u8) !Str {
        const c = e.upstream orelse return error.NotFound;
        try e.lock.lock(e.io);
        defer e.lock.unlock(e.io);
        return c.read(link, kind, buf) catch |err| if (err == error.Remote) return error.NotFound else return err;
    }
    fn write(e: *Endpoint, _: u8, buf: Str) !Score {
        if (e.upstream != null) return error.ReadOnly;
        return vt.score(buf);
    }
    fn sync(_: *Endpoint) !void {}
};

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, ro: bool, argv: []const [:0]const u8) !u8 {
    var address: Str = "tcp!*!venti";
    var host = env.get("venti");
    var args = argv;
    var e = Endpoint{ .io = io, .a = a };
    while (args.len > 0) {
        const arg = args[0];
        args = args[1..];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => e.verbose = true,
            'a', 'h' => {
                const v = try @import("services.zig").value(arg[end..], &args);
                if (flag == 'a') address = v else if (ro) {
                    host = v;
                } else return error.Usage;
                break;
            },
            else => return error.Usage,
        };
    }
    var upstream: vt.Session = undefined;
    if (ro) {
        try upstream.connect(io, host orelse return error.NoVentiAddress);
        e.upstream = &upstream.client;
    }
    defer if (ro) upstream.close(io);
    var listener = try @import("post9p.zig").Listener.init(io, a, address);
    defer listener.deinit(io);
    try listener.run(io, &e, Endpoint.session);
    return 0;
}

test "Venti server accepts a 02 client and reports a missing block" {
    const t = std.testing;
    const frames = "venti-02-fixture\n" ++
        "\x00\x14\x04\x00\x00\x0202\x00\x09anonymous\x00\x00\x00" ++
        "\x00\x02\x02\x01" ++
        "\x00\x1a\x0c\x02" ++ "00000000000000000000" ++ "\x0d\x00\x20\x00" ++
        "\x00\x02\x10\x03" ++
        "\x00\x02\x06\x04";
    var in = Io.Reader.fixed(frames);
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var e = Endpoint{ .io = t.io, .a = t.allocator };
    try e.session(&in, &out);
    try t.expectEqualStrings("venti-04:02-libventi\n\x00\x0f\x05\x00\x00\x09anonymous\x00\x00\x00\x02\x03\x01\x00\x11\x01\x02\x00\x0dno such block\x00\x02\x11\x03", out.buffered());
}
