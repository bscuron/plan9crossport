// Plan 9 addresses shared by dial and listen1. See lib9/_p9dialparse.c.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
pub const Address = union(enum) { unix: Str, tcp: Io.net.IpAddress, udp: Io.net.IpAddress };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Service = struct { port: u16, udp: bool = false };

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
    if (number.rest.len == 0) return .{ .port = @truncate(number.value), .udp = udp };
    return systemService(io, network, name);
}

fn resolve(io: Io, host: Str) !Io.net.IpAddress {
    if (eq(host, "*")) return .{ .ip6 = .unspecified(0) };
    if (std.ascii.eqlIgnoreCase(host, "localhost")) return .{ .ip4 = .loopback(0) };
    if (Io.net.IpAddress.parse(host, 0)) |ip| return ip else |_| {}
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

fn local(path: Str) !Address {
    const limit: usize = switch (@import("builtin").os.tag) {
        .macos, .freebsd, .openbsd, .netbsd, .dragonfly => 104,
        else => 108,
    };
    if (path.len >= limit) return error.NameTooLong;
    return .{ .unix = path };
}

pub fn parse(io: Io, addr: Str) !Address {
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
    ip.setPort(svc.port);
    if (svc.udp) return .{ .udp = ip };
    return .{ .tcp = ip };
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
