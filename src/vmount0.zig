// Mount a read-only NFSv3 export from a known root file handle, without
// relying on a portmapper or a separate mount daemon.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const os = @import("builtin").os.tag;
const Address = Io.net.Ip4Address;

fn usage() u8 {
    std.debug.print("usage: vmount [-v] [-h handle] address mountpoint\n", .{});
    return 1;
}

const Handle = extern struct {
    size: u16 = 0,
    data: [64]u8 = @splat(0),

    fn parse(raw: ?Str) !Handle {
        var result: Handle = .{};
        const hex = raw orelse {
            result.size = 20;
            @memcpy(result.data[0..20], &@import("venti.zig").score("/"));
            return result;
        };
        if (hex.len == 0 or hex.len > 128 or hex.len % 2 != 0) return error.BadHandle;
        result.size = @intCast((std.fmt.hexToBytes(&result.data, hex) catch return error.BadHandle).len);
        return result;
    }
};

const Server = struct {
    tcp: bool,
    addr: Address,

    fn parse(io: Io, text: Str) !Server {
        const tcp = std.mem.startsWith(u8, text, "tcp!");
        const rest = if (tcp or std.mem.startsWith(u8, text, "udp!")) text[4..] else text;
        var parts = std.mem.splitScalar(u8, rest, '!');
        const host = parts.next().?;
        const service = parts.next() orelse "nfs";
        if (parts.next() != null or host.len == 0) return error.BadAddress;
        const port = if (std.mem.eql(u8, service, "nfs")) @as(u16, 2049) else std.fmt.parseInt(u16, service, 10) catch return error.BadPort;
        if (port == 0) return error.BadPort;
        const addr = Address.parse(host, port) catch try resolve(io, host, port);
        return .{ .tcp = tcp, .addr = addr };
    }
    fn resolve(io: Io, host: Str, port: u16) !Address {
        if (std.ascii.eqlIgnoreCase(host, "localhost")) return .loopback(port);
        if (std.mem.indexOfScalar(u8, host, ':') != null) return error.IPv4Required;
        const name = try Io.net.HostName.init(host);
        var buf: [16]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
        try name.lookup(io, &queue, .{ .family = .ip4, .port = port });
        while (queue.getOne(io)) |result| switch (result) {
            .address => |ip| if (ip == .ip4) return ip.ip4,
            .canonical_name => {},
        } else |err| switch (err) {
            error.Closed => return error.NoAddressReturned,
            else => return err,
        }
    }
};

// IPv4 sockaddr_in has a 16-bit family on Linux, and an 8-bit length
// followed by an 8-bit family on the BSDs.
const Sockaddr = extern struct {
    header: [2]u8,
    port: u16,
    bytes: [4]u8,
    zero: [8]u8 = @splat(0),
    fn init(addr: Address, bsd: bool) Sockaddr {
        return .{ .header = if (bsd) .{ 16, 2 } else @bitCast(@as(u16, 2)), .port = std.mem.nativeToBig(u16, addr.port), .bytes = addr.bytes };
    }
};

// linux/nfs_mount.h, version 6.
const Linux = extern struct {
    version: c_int = 6,
    fd: c_int,
    old_root: [32]u8 = @splat(0),
    flags: c_int,
    rsize: c_int = 8192,
    wsize: c_int = 8192,
    timeo: c_int = 120,
    retrans: c_int = 2,
    acregmin: c_int = 60,
    acregmax: c_int = 600,
    acdirmin: c_int = 60,
    acdirmax: c_int = 600,
    addr: Sockaddr,
    hostname: [256]u8 = @splat(0),
    namlen: c_int = 1024,
    bsize: c_uint = 8192,
    root: Handle,
    pseudoflavor: c_int = 0,
    context: [257]u8 = @splat(0),

    fn init(server: Server, handle: Handle, fd: c_int) Linux {
        // SOFT | INTR | NOCTO | NOAC | VER3 | NONLM, optionally TCP.
        var args = Linux{ .addr = Sockaddr.init(server.addr, false), .fd = fd, .root = handle, .flags = if (server.tcp) 0x2f3 else 0x2b3 };
        @memcpy(args.hostname[0..6], "backup");
        return args;
    }
    fn attach(server: Server, handle: Handle, point: [:0]const u8) !void {
        const linux = std.os.linux;
        const fd = linux.socket(linux.AF.INET, linux.SOCK.CLOEXEC | if (server.tcp) @as(u32, linux.SOCK.STREAM) else linux.SOCK.DGRAM, if (server.tcp) 6 else 17);
        if (linux.errno(fd) != .SUCCESS) return error.SocketFailed;
        defer _ = linux.close(@intCast(fd));
        const args = Linux.init(server, handle, @intCast(fd));
        const m = linux.MS;
        const flags = m.RDONLY | m.NOSUID | m.NOEXEC | m.NODEV | m.NOATIME | m.NODIRATIME;
        switch (linux.errno(linux.mount("backup:/", point.ptr, "nfs", flags, @intFromPtr(&args)))) {
            .SUCCESS => {},
            .PERM, .ACCES => return error.PermissionDenied,
            .NOENT => return error.FileNotFound,
            .NODEV => return error.UnsupportedMount,
            else => return error.MountFailed,
        }
    }
};

// OpenBSD sys/mount.h (v4), FreeBSD nfsclient/nfsargs.h (v3) and
// NetBSD nfs/nfsmount.h (v3, ending after hostname).
const Bsd = extern struct {
    version: c_int = if (os == .openbsd) 4 else 3,
    addr: *const Sockaddr,
    addrlen: c_int = 16,
    sotype: c_int,
    proto: c_int,
    fh: *const [64]u8,
    fhsize: c_int,
    flags: c_int = if (os == .openbsd) 0x240 else 0x8240,
    wsize: c_int = 8192,
    rsize: c_int = 8192,
    readdirsize: c_int = 8192,
    timeo: c_int = 200,
    retrans: c_int = 10,
    maxgrouplist: c_int = 16,
    readahead: c_int = 0,
    leaseterm: c_int = 0,
    deadthresh: c_int = 0,
    hostname: [*:0]const u8 = "backup",
    acregmin: c_int = 60,
    acregmax: c_int = 600,
    acdirmin: c_int = 60,
    acdirmax: c_int = 600,

    extern "c" fn mount([*:0]const u8, [*:0]const u8, c_int, *const Bsd) c_int;
    extern "c" fn __mount50([*:0]const u8, [*:0]const u8, c_int, *const Bsd, usize) c_int;

    fn attach(server: Server, handle: *const Handle, point: [:0]const u8) !void {
        const addr = Sockaddr.init(server.addr, true);
        const args = Bsd{ .addr = &addr, .sotype = if (server.tcp) 1 else 2, .proto = if (server.tcp) 6 else 17, .fh = &handle.data, .fhsize = handle.size };
        // RDONLY | NOSUID | NOEXEC | NOATIME, plus NODEV where available.
        const rc = switch (os) {
            .openbsd => mount("nfs", point.ptr, 0x801d, &args),
            .freebsd => mount("nfs", point.ptr, 0x1000000d, &args),
            .netbsd => __mount50("nfs", point.ptr, 0x0400001d, &args, @offsetOf(Bsd, "acregmin")),
            else => unreachable,
        };
        switch (std.posix.errno(rc)) {
            .SUCCESS => {},
            .PERM, .ACCES => return error.PermissionDenied,
            .NOENT => return error.FileNotFound,
            else => return error.MountFailed,
        }
    }
};

pub fn run(io: Io, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var verbose = false;
    var raw: ?Str = null;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v' => verbose = true,
            'h' => {
                raw = @import("services.zig").value(arg[end..], &args) catch return usage();
                break;
            },
            else => return usage(),
        };
    }
    if (args.len != 2 or args[1].len == 0) return usage();
    const handle = try Handle.parse(raw);
    if (os != .linux and os != .openbsd and os != .freebsd and os != .netbsd) return error.UnsupportedMount;
    const server = try Server.parse(io, args[0]);
    if (verbose) {
        const b = server.addr.bytes;
        try out.print("nfs server is net={s} addr={d}.{d}.{d}.{d} port={d}\n", .{ @as(Str, if (server.tcp) "tcp" else "udp"), b[0], b[1], b[2], b[3], server.addr.port });
        try out.flush();
    }
    if (os == .linux) try Linux.attach(server, handle, args[1]) else try Bsd.attach(server, &handle, args[1]);
    return 0;
}

test "vmount0 parses Venti NFS handles and endpoints without mounting" {
    const t = std.testing;
    const h = try Handle.parse(null);
    try t.expectEqualSlices(u8, &(try Handle.parse("42099B4AF021E53FD8FD4E056C2568D7C2E3FFA8")).data, &h.data);
    try t.expectError(error.BadHandle, Handle.parse(""));
    try t.expectError(error.BadHandle, Handle.parse(&@as([130]u8, @splat(48))));
    try t.expectError(error.BadHandle, Handle.parse("abc"));
    try t.expectError(error.BadHandle, Handle.parse("zz"));
    const udp = try Server.parse(t.io, "udp!127.0.0.1!3071");
    try t.expect(!udp.tcp);
    const addr = Sockaddr.init(udp.addr, true);
    try t.expectEqualSlices(u8, &.{ 16, 2, 11, 255, 127, 0, 0, 1 }, std.mem.asBytes(&addr)[0..8]);
    const tcp = try Server.parse(t.io, "tcp!localhost!nfs");
    try t.expect(tcp.tcp and tcp.addr.port == 2049);
    try t.expectError(error.BadPort, Server.parse(t.io, "localhost!0"));
    try t.expectError(error.BadAddress, Server.parse(t.io, "tcp!127.0.0.1!123!4"));
    const data = Linux.init(tcp, try Handle.parse("0001"), 7);
    if (@sizeOf(usize) == 8) {
        try t.expectEqual(112, @sizeOf(Bsd));
        try t.expectEqual(32, @offsetOf(Bsd, "fh"));
        try t.expectEqual(88, @offsetOf(Bsd, "hostname"));
        try t.expectEqual(96, @offsetOf(Bsd, "acregmin"));
    }
    try t.expectEqual(688, @sizeOf(Linux));
    try t.expectEqual(356, @offsetOf(Linux, "root"));
    try t.expectEqual(2, data.root.size);
    try t.expectEqualSlices(u8, &.{ 0, 1 }, data.root.data[0..2]);
}
