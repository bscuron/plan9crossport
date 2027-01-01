const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const vt = @import("venti.zig");
const Score = vt.Score;

/// A synchronous Venti 02/04 service. The store implements read(link, kind,
/// buf) ![]const u8, write(kind, data) !Score and sync() !void. A returned
/// read slice must remain valid until the reply has been sent.
pub fn serve(a: Alloc, in: *Io.Reader, out: *Io.Writer, store: anytype, max_block: u32, verbose: bool) !void {
    var conn = vt.vtconn(in, out);
    conn.debug = verbose;
    try vt.vtversion(&conn);
    try vt.vtsrvhello(&conn, a);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(a);
    while (try vt.vtgetreq(&conn, a, max_block +| 4096)) |request| {
        var r = request;
        defer r.deinit();
        switch (r.tx.msgtype) {
            .Tping => r.rx.msgtype = .Rping,
            .Tread => {
                const kind = r.tx.blocktype;
                if (kind == vt.corrupt) {
                    try r.fail("invalid block type");
                    continue;
                }
                const limit = if (conn.version == .v02) @min(max_block, 65533) else max_block;
                try data.resize(a, @min(limit, r.tx.count));
                const bytes = store.read(r.tx.score, kind, data.items) catch |err| {
                    try r.fail(switch (@as(anyerror, err)) {
                        error.NotFound => "no such block",
                        error.BlockTooLarge => "read too small",
                        else => @errorName(err),
                    });
                    continue;
                };
                if (bytes.len > data.items.len) {
                    try r.fail("read too large");
                    continue;
                }
                var payload = try vt.Packet.borrow(a, bytes);
                defer payload.deinit();
                r.rx.msgtype = .Rread;
                r.rx.data = &payload;
                try vt.vtrespond(&r);
                continue;
            },
            .Twrite => {
                const kind = r.tx.blocktype;
                const payload = r.tx.data.?;
                if (kind == vt.corrupt or payload.len > max_block) {
                    try r.fail("invalid block");
                    continue;
                }
                try data.resize(a, payload.len);
                const bytes = try payload.peek(0, data.items);
                r.rx.msgtype = .Rwrite;
                r.rx.score = store.write(kind, bytes) catch |err| {
                    try r.fail(if (err == error.ReadOnly) "read-only server" else @errorName(err));
                    continue;
                };
            },
            .Tsync => {
                store.sync() catch |err| {
                    try r.fail(@errorName(err));
                    continue;
                };
                r.rx.msgtype = .Rsync;
            },
            else => {
                try r.fail("unsupported request");
                continue;
            },
        }
        try vt.vtrespond(&r);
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
