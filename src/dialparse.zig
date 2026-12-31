// Plan 9 addresses shared by dial and listen1. See lib9/_p9dialparse.c.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
pub const Address = union(enum) { unix: Str, tcp: Io.net.IpAddress, udp: Io.net.IpAddress };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn service(network: Str, name: Str) ?u16 {
    // lib9 tries numeric ports for tcp but only named services for net.
    if (!eq(network, "net")) {
        const port = @import("strtol.zig").number(name, true);
        if (port.rest.len == 0) return @truncate(port.value);
    }
    if (eq(network, "udp")) {
        if (eq(name, "dns") or eq(name, "domain")) return 53;
        if (eq(name, "ntp")) return 123;
        return null;
    }
    const ports = std.StaticStringMap(u16).initComptime(.{
        .{ "9fs", 564 },        .{ "whoami", 565 },    .{ "guard", 566 },     .{ "ticket", 567 },
        .{ "exportfs", 17007 }, .{ "rexexec", 17009 }, .{ "ncpu", 17010 },    .{ "cpu", 17013 },
        .{ "venti", 17034 },    .{ "wiki", 17035 },    .{ "secstore", 5356 }, .{ "dns", 53 },
        .{ "http", 80 },        .{ "https", 443 },     .{ "ssh", 22 },        .{ "smtp", 25 },
        .{ "domain", 53 },      .{ "whois", 43 },      .{ "gopher", 70 },     .{ "finger", 79 },
        .{ "imap", 143 },       .{ "imaps", 993 },
    });
    return ports.get(name);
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
    const port = service(net, parts[1]) orelse return error.UnknownService;
    ip.setPort(port);
    if (eq(net, "udp") or (eq(net, "net") and eq(parts[1], "dns"))) return .{ .udp = ip };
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
    try t.expectEqual(@as(?u16, 564), service("net", "9fs"));
    try t.expectEqual(@as(?u16, null), service("net", "564"));
    try t.expectEqual(@as(?u16, 80), service("tcp", "0120"));
    try t.expectEqual(@as(?u16, 80), service("tcp", "0x50"));
    try t.expectError(error.EmptyHost, parse(t.io, "tcp!!80"));
    try t.expectError(error.EmptyPort, parse(t.io, "tcp!localhost!"));
    try t.expectError(error.Malformed, parse(t.io, "tcp!80"));
}
