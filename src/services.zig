const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;
const client = @import("client.zig");
const post = @import("post9p.zig");
const Bridge = @import("proxy.zig").Bridge;
const capacity = @import("lib9p.zig").max_frame;

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn handshake(in: *Io.Reader, out: *Io.Writer, tree: Str) !void {
    if (tree.len == 0) return error.EmptyTree;
    try out.writeAll(tree);
    try out.flush();
    var ack: [2]u8 = undefined;
    try in.readSliceAll(&ack);
    if (!eq(&ack, "OK")) return error.BadRemoteTree;
    try out.writeAll("impo nofilter clear\n");
    try out.flush();
}

const Remote = struct {
    addr: Str,
    service: Str,
    tree: ?Str = null,
    debug: bool = false,
    noauth: bool = false,

    fn share(r: Remote, io: Io, a: Alloc, user: Str, env: *const Env) !u8 {
        const stream = try client.dialService(io, r.addr, if (r.tree != null) "exportfs" else "9fs");
        defer stream.close(io);
        var rb: [capacity]u8 = undefined;
        var wb: [capacity]u8 = undefined;
        var reader = stream.reader(io, &rb);
        var writer = stream.writer(io, &wb);
        if (r.tree) |tree| try handshake(&reader.interface, &writer.interface, tree);
        var b = Bridge{ .io = io, .a = a, .verbose = r.debug, .noauth = r.noauth, .upstream = .{ .reader = &reader.interface, .writer = &writer.interface, .debug = r.debug } };
        try b.negotiate(null);
        try post.serve(io, a, user, env, r.service, &b, Bridge.session);
        return 0;
    }
};

fn value(rest: Str, args: *Args) !Str {
    if (rest.len != 0) return rest;
    if (args.len == 0) return error.Usage;
    const v = args.*[0];
    args.* = args.*[1..];
    return v;
}

pub fn import9(io: Io, a: Alloc, user: Str, env: *const Env, argv: Args) !u8 {
    var args = argv;
    var debug = false;
    var auth = true;
    var name: ?Str = null;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'A' => auth = false,
            'd' => debug = true,
            's', 'E', 'e' => {
                const v = try value(arg[end..], &args);
                if (flag == 's') name = v else if (!eq(v, "clear") and !(flag == 'e' and v.len == 0)) return error.EncryptionUnsupported;
                break;
            },
            'k' => return error.AuthenticationUnsupported,
            'p' => return error.FilterUnsupported,
            else => return error.Usage,
        };
    }
    if (args.len < 2 or args.len > 3) return error.Usage;
    if (auth) return error.AuthenticationUnsupported;
    if (args.len == 3) return error.MountUnsupported;
    const addr = args[0];
    const generated = if (name == null) try a.dupe(u8, addr) else null;
    defer if (generated) |s| a.free(s);
    if (generated) |s| std.mem.replaceScalar(u8, s, '!', ':');
    const r = Remote{ .addr = addr, .service = name orelse generated.?, .tree = args[1], .debug = debug };
    return r.share(io, a, user, env);
}

test "exportfs clear tree handshake requires OK before sending protocol" {
    const t = std.testing;
    var buf: [128]u8 = undefined;
    var in = Io.Reader.fixed("NO");
    var out = Io.Writer.fixed(&buf);
    try t.expectError(error.BadRemoteTree, handshake(&in, &out, "/data"));
    try t.expectEqualStrings("/data", out.buffered());
    in = .fixed("OK");
    out = .fixed(&buf);
    try handshake(&in, &out, "/data");
    try t.expectEqualStrings("/dataimpo nofilter clear\n", out.buffered());
}
