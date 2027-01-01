// Plan 9 addresses shared by dial and listen1. See lib9/_p9dialparse.c.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
pub const Address = union(enum) { unix: Str, tcp: Io.net.IpAddress, udp: Io.net.IpAddress };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Service = struct { port: i32, udp: bool = false };

fn findService(reader: *Io.Reader, network: Str, name: Str) !?Service {
    var fallback: ?Service = null;
    while (true) {
        const line = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => return err,
        } orelse break;
        var fields = std.mem.tokenizeAny(u8, std.mem.sliceTo(line, '#'), " \t\r");
        const primary = fields.next() orelse continue;
        const spec = fields.next() orelse continue;
        if (!eq(primary, name)) {
            while (fields.next()) |alias| {
                if (eq(alias, name)) break;
            } else continue;
        }
        const pair = std.mem.cutScalar(u8, spec, '/') orelse continue;
        const udp = eq(pair[1], "udp");
        if (!udp and !eq(pair[1], "tcp")) continue;
        if (!eq(network, "net") and !eq(network, pair[1])) continue;
        const port = std.fmt.parseInt(u16, pair[0], 10) catch continue;
        const match = Service{ .port = port, .udp = udp };
        // net tries getservbyname for TCP before trying UDP, even if
        // the first line in the database names a UDP service.
        if (!udp or !eq(network, "net")) return match;
        if (fallback == null) fallback = match;
    }
    return fallback;
}

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;

fn servicesFile(io: Io) !Io.File {
    if (@import("builtin").os.tag != .windows) return Io.Dir.openFileAbsolute(io, "/etc/services", .{});
    var wide: [260]u16 = undefined;
    const n = GetSystemDirectoryW(&wide, wide.len);
    if (n == 0 or n >= wide.len) return error.FileNotFound;
    const suffix = "\\drivers\\etc\\services";
    var path: [wide.len * 3 + suffix.len]u8 = undefined;
    const len = std.unicode.wtf16LeToWtf8(&path, wide[0..n]);
    @memcpy(path[len..][0..suffix.len], suffix);
    return Io.Dir.openFileAbsolute(io, path[0 .. len + suffix.len], .{});
}

fn systemService(io: Io, network: Str, name: Str) ?Service {
    const file = servicesFile(io) catch return null;
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    return findService(&r.interface, network, name) catch null;
}

fn service(io: Io, network: Str, name: Str) ?Service {
    const net = eq(network, "net");
    const udp = eq(network, "udp");
    if (net) {
        if (systemService(io, network, name)) |s| return s;
    }
    // Explicit transports give the Plan 9 table precedence over aliases.
    if (eq(name, "dns")) return .{ .port = 53, .udp = net or udp };
    if (!udp) {
        const ports = std.StaticStringMap(u16).initComptime(.{
            .{ "9fs", 564 },        .{ "whoami", 565 },    .{ "guard", 566 },     .{ "ticket", 567 },
            .{ "exportfs", 17007 }, .{ "rexexec", 17009 }, .{ "ncpu", 17010 },    .{ "cpu", 17013 },
            .{ "venti", 17034 },    .{ "wiki", 17035 },    .{ "secstore", 5356 },
        });
        if (ports.get(name)) |port| return .{ .port = port };
    }
    if (net) return null;
    const number = @import("strtol.zig").number(name, true);
    if (number.rest.len == 0) return .{ .port = @bitCast(@as(u32, @truncate(number.value))), .udp = udp };
    return systemService(io, network, name);
}

fn resolve(io: Io, host: Str) !Io.net.IpAddress {
    if (eq(host, "*")) return .{ .ip6 = .unspecified(0) };
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ .ip4 = .loopback(0) };
    if (Io.net.IpAddress.parse(host, 0)) |ip| return ip else |_| {}
    // getaddrinfo accepts numeric IPv6 scope IDs even when the interface
    // does not exist. They are decimal, independently of service syntax.
    if (std.mem.cutScalar(u8, host, '%')) |scoped| {
        var ip = try Io.net.Ip6Address.parse(scoped[0], 0);
        const digits = std.mem.trimStart(u8, scoped[1], " \t\r\n");
        const index = if (std.mem.startsWith(u8, digits, "+")) digits[1..] else digits;
        if (index.len == 0 or std.mem.findNone(u8, index, "0123456789") != null) return error.UnknownHost;
        ip.interface.index = try std.fmt.parseInt(u32, index, 10);
        return .{ .ip6 = ip };
    }
    const name = try Io.net.HostName.init(host);
    var buf: [16]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buf);
    try name.lookup(io, &queue, .{ .port = 0 });
    var first: ?Io.net.IpAddress = null;
    while (queue.getOne(io)) |result| switch (result) {
        .address => |ip| {
            if (ip == .ip4) return ip;
            if (first == null) first = ip;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Closed => return first orelse error.NoAddressReturned,
        else => return err,
    }
}

/// lib9 returns both the parsed signed int and the sockaddr, whose port
/// field is truncated by htons. Unix paths borrow the caller's input.
pub const Parsed = struct { address: Address, port: i32 };

fn local(path: Str) !Parsed {
    const limit: usize = switch (@import("builtin").os.tag) {
        .macos, .freebsd, .openbsd, .netbsd, .dragonfly => 104,
        else => 108,
    };
    if (path.len >= limit) return error.NameTooLong;
    return .{ .address = .{ .unix = path }, .port = 0 };
}

pub fn parse(io: Io, addr: Str) !Address {
    return (try p9dialparse(io, addr)).address;
}

pub fn p9dialparse(io: Io, input: Str) !Parsed {
    const addr = std.mem.sliceTo(input, 0);
    const pair = std.mem.cutScalar(u8, addr, '!') orelse return error.Malformed;
    const net = pair[0];
    const parts = std.mem.cutScalar(u8, pair[1], '!') orelse {
        if (eq(net, "unix") or eq(net, "net")) return local(pair[1]);
        return error.Malformed;
    };
    if (parts[0].len == 0) return error.EmptyHost;
    if (parts[1].len == 0) return error.EmptyPort;
    if (eq(net, "unix")) return local(parts[0]);
    if (!eq(net, "tcp") and !eq(net, "udp") and !eq(net, "net")) return error.BadNetwork;
    var ip = resolve(io, parts[0]) catch return error.UnknownHost;
    const svc = service(io, net, parts[1]) orelse return error.UnknownService;
    ip.setPort(@truncate(@as(u32, @bitCast(svc.port))));
    return .{
        .address = if (svc.udp) .{ .udp = ip } else .{ .tcp = ip },
        .port = svc.port,
    };
}

pub fn report(addr: Str, err: anyerror) void {
    var parts = std.mem.splitScalar(u8, addr, '!');
    const net = parts.next().?;
    const host = parts.next() orelse "";
    const port = parts.rest();
    switch (err) {
        error.UnknownHost => std.debug.print("unknown host {s}\n", .{host}),
        error.UnknownService => std.debug.print("unknown service {s}!*!{s}\n", .{ net, port }),
        error.BadNetwork => std.debug.print("bad network {s}\n", .{addr}),
        else => std.debug.print("{s}\n", .{switch (err) {
            error.ConnectionRefused => "Connection refused",
            error.InvalidDialAddress => "invalid dial address 0.0.0.0 (aka *)",
            error.Malformed => "malformed address",
            error.EmptyHost => "malformed address (empty host)",
            error.EmptyPort => "malformed address (empty port)",
            error.NameTooLong => "unix socket name too long",
            error.AddressInUse => "Address already in use",
            error.AddressUnavailable => "Can't assign requested address",
            else => @import("metadata.zig").errorText(err),
        }}),
    }
}

test "Plan 9 addresses and service numbers" {
    const t = std.testing;
    try t.expectEqual(564, service(t.io, "tcp", "9fs").?.port);
    try t.expectEqual(null, service(t.io, "net", "564"));
    try t.expectEqual(80, service(t.io, "tcp", "0120").?.port);
    try t.expectEqual(80, service(t.io, "tcp", "0x50").?.port);
    try t.expectError(error.EmptyHost, parse(t.io, "tcp!!80"));
    try t.expectError(error.EmptyPort, parse(t.io, "tcp!localhost!"));
    try t.expectError(error.Malformed, parse(t.io, "tcp!80"));
}

test "system services match aliases and prefer TCP for net" {
    const t = std.testing;
    const data = "bad 65536/tcp alias\n" ++
        "other 7/sctp alias\n" ++
        "first 80/udp alias three # hidden\r\n" ++
        "second 90/udp alias\n" ++
        "last\t91/tcp\tone alias# ignored";
    var reader = Io.Reader.fixed(data);
    try t.expectEqual(Service{ .port = 91 }, (try findService(&reader, "net", "alias")).?);
    reader = Io.Reader.fixed(data);
    try t.expectEqual(Service{ .port = 80, .udp = true }, (try findService(&reader, "udp", "alias")).?);
    reader = Io.Reader.fixed(data);
    try t.expectEqual(Service{ .port = 80, .udp = true }, (try findService(&reader, "net", "first")).?);
    reader = Io.Reader.fixed(data);
    try t.expectEqual(null, try findService(&reader, "tcp", "three"));
    reader = Io.Reader.fixed(data);
    try t.expectEqual(null, try findService(&reader, "net", "hidden"));
}

test "p9dialparse returns the signed service before narrowing the socket port" {
    const t = std.testing;
    const negative = try p9dialparse(t.io, "udp!127.0.0.1!-1");
    try t.expectEqual(-1, negative.port);
    try t.expectEqual(65535, negative.address.udp.getPort());
    const wrapped = try p9dialparse(t.io, "tcp!127.0.0.1!65536\x00ignored");
    try t.expectEqual(65536, wrapped.port);
    try t.expectEqual(0, wrapped.address.tcp.getPort());
    const overflow = try p9dialparse(t.io, "tcp!127.0.0.1!2147483648");
    try t.expectEqual(std.math.minInt(i32), overflow.port);
    try t.expectEqual(0, overflow.address.tcp.getPort());
    const file = try p9dialparse(t.io, "unix!socket!discard");
    try t.expectEqual(0, file.port);
    try t.expectEqualStrings("socket", file.address.unix);
}

test "numeric IPv6 scope is decimal and service is base zero" {
    const t = std.testing;
    const parsed = try p9dialparse(t.io, "tcp!::1%012!0x10001");
    try t.expectEqual(65537, parsed.port);
    try t.expectEqual(1, parsed.address.tcp.getPort());
    try t.expectEqual(12, parsed.address.tcp.ip6.interface.index);
    try t.expectEqual(2, (try parse(t.io, "udp!::1%+2!0")).udp.ip6.interface.index);
    for ([_]Str{ "", "0x1", "1_2", "4294967296" }) |scope| {
        var buf: [64]u8 = undefined;
        const addr = try std.fmt.bufPrint(&buf, "tcp!::1%{s}!80", .{scope});
        try t.expectError(error.UnknownHost, parse(t.io, addr));
    }
}
