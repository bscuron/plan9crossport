const std = @import("std");
const ip = @import("ip.zig");
const os = @import("builtin").os.tag;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Address = ip.Address;

pub const Iplifc = struct {
    next: ?*Iplifc = null,
    ip: Address,
    mask: Address,
    net: Address,
    preflt: u32 = 0,
    validlt: u32 = 0,
};

pub const Ipifc = struct {
    next: ?*Ipifc = null,
    lifc: ?*Iplifc = null,
    index: u32,
    dev: [63:0]u8 = @splat(0),
    ether: [6]u8 = @splat(0),
    mtu: u32 = 0,
    rp: struct { linkmtu: u32 = 0 } = .{},

    fn add(ifc: *Ipifc, a: Alloc, address: Address, mask: Address) !*Iplifc {
        var tail = &ifc.lifc;
        while (tail.*) |node| tail = &node.next;
        const node = try a.create(Iplifc);
        node.* = .{ .ip = address, .mask = mask, .net = ip.maskip(address, mask) };
        tail.* = node;
        return node;
    }
};

const List = struct {
    a: Alloc,
    index: i32,
    head: ?*Ipifc = null,

    fn interface(list: *List, index: u32, name: Str) !?*Ipifc {
        if (list.index >= 0 and index != list.index) return null;
        var tail = &list.head;
        while (tail.*) |node| : (tail = &node.next) {
            if (node.index == index) return node;
        }
        const node = try list.a.create(Ipifc);
        node.* = .{ .index = index };
        const len = @min(name.len, node.dev.len);
        @memcpy(node.dev[0..len], name[0..len]);
        tail.* = node;
        return node;
    }
};

pub fn freeipifc(a: Alloc, head: ?*Ipifc) void {
    var link = head;
    while (link) |node| {
        link = node.next;
        var address = node.lifc;
        while (address) |item| {
            address = item.next;
            a.destroy(item);
        }
        a.destroy(node);
    }
}

/// Like libip, release the previous snapshot before reading a replacement.
/// Native system APIs ignore the Plan 9 network mount path.
pub fn readipifc(a: Alloc, network: ?Str, old: ?*Ipifc, index: i32) !?*Ipifc {
    _ = network;
    freeipifc(a, old);
    var list = List{ .a = a, .index = index };
    errdefer freeipifc(a, list.head);
    switch (os) {
        .linux, .openbsd, .freebsd, .netbsd, .dragonfly, .macos => try unixInterfaces(&list),
        .windows => try windowsInterfaces(&list),
        else => return error.NotImplemented,
    }
    return list.head;
}

fn firstIp(head: ?*Ipifc) !Address {
    var link = head;
    while (link) |ifc| : (link = ifc.next) {
        var local = ifc.lifc;
        while (local) |addr| : (local = addr.next) {
            if (ip.isv4(addr.ip) and addr.ip[12] == 127) continue;
            if (!std.mem.eql(u8, &addr.ip, &ip.IPnoaddr)) return addr.ip;
        }
    }
    return error.NoIpAddress;
}

pub fn myipaddr(a: Alloc, network: ?Str) !Address {
    const head = try readipifc(a, network, null, -1);
    defer freeipifc(a, head);
    return firstIp(head);
}

fn firstEther(head: ?*Ipifc, dev: ?Str) ![6]u8 {
    var link = head;
    while (link) |ifc| : (link = ifc.next) {
        if (dev) |name| if (!std.mem.eql(u8, std.mem.sliceTo(&ifc.dev, 0), name)) continue;
        if (!std.mem.allEqual(u8, &ifc.ether, 0)) return ifc.ether;
    }
    return error.NoEthernetDevices;
}

pub fn myetheraddr(a: Alloc, dev: ?Str) ![6]u8 {
    const head = try readipifc(a, null, null, -1);
    defer freeipifc(a, head);
    return firstEther(head, dev);
}

const Ifaddrs = extern struct {
    next: ?*Ifaddrs,
    name: ?[*:0]const u8,
    flags: u32,
    addr: ?*const std.c.sockaddr,
    mask: ?*const std.c.sockaddr,
    dst: ?*const std.c.sockaddr,
    data: ?[*]const u8,
};
extern "c" fn getifaddrs(*?*Ifaddrs) c_int;
extern "c" fn freeifaddrs(*Ifaddrs) void;

fn socketAddress(sa: *const std.c.sockaddr, v4: bool) Address {
    const bytes: [*]const u8 = @ptrCast(sa);
    return if (v4) ip.v4tov6(bytes[4..8].*) else bytes[8..24].*;
}

fn linuxMtu(dev: Str) u32 {
    const linux = std.os.linux;
    const fd = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(fd) != .SUCCESS) return 0;
    defer _ = linux.close(@intCast(fd));
    var req = std.mem.zeroes(linux.ifreq);
    const n = @min(req.ifrn.name.len - 1, dev.len);
    @memcpy(req.ifrn.name[0..n], dev[0..n]);
    if (linux.ioctl(@intCast(fd), linux.SIOCGIFMTU, @intFromPtr(&req)) != 0) return 0;
    return @intCast(@max(0, req.ifru.mtu));
}

fn unixInterfaces(list: *List) !void {
    var head: ?*Ifaddrs = null;
    if (getifaddrs(&head) != 0) return error.InterfaceReadFailed;
    defer if (head) |start| freeifaddrs(start);
    var it = head;
    while (it) |item| : (it = item.next) {
        const name = item.name orelse continue;
        const sa = item.addr orelse continue;
        const index = std.c.if_nametoindex(name);
        if (index <= 0) continue;
        const ifc = try list.interface(@intCast(index), std.mem.span(name)) orelse continue;
        const bytes: [*]const u8 = @ptrCast(sa);
        if (os == .linux) {
            if (sa.family == std.os.linux.AF.PACKET) {
                // sockaddr_ll contains hardware type, length and address.
                if (std.mem.readInt(u16, bytes[8..10], @import("builtin").cpu.arch.endian()) == 1 and bytes[11] == 6)
                    ifc.ether = bytes[12..18].*;
                ifc.mtu = linuxMtu(std.mem.span(name));
                ifc.rp.linkmtu = ifc.mtu;
                continue;
            }
        } else if (sa.family == 18) { // AF_LINK
            // sockaddr_dl stores the device name before the MAC.
            const start: usize = 8 + @as(usize, bytes[5]);
            if (bytes[4] == 6 and bytes[6] == 6 and start + 6 <= bytes[0])
                ifc.ether = bytes[start..][0..6].*;
            if (item.data) |data| {
                const off = switch (os) {
                    .openbsd => 4,
                    .macos, .freebsd => 8,
                    else => continue,
                };
                ifc.rp.linkmtu = std.mem.readInt(u32, data[off..][0..4], @import("builtin").cpu.arch.endian());
            }
            continue;
        }
        const v4 = sa.family == std.c.AF.INET;
        if (!v4 and sa.family != std.c.AF.INET6) continue;
        // BSD.c reports only IPv4 addresses. OpenBSD and NetBSD originally
        // had no backend, so expose both address families there.
        if (!v4 and (os == .macos or os == .freebsd or os == .dragonfly)) continue;
        var mask = if (item.mask) |m| socketAddress(m, v4) else ip.IPnoaddr;
        if (v4) @memset(mask[0..12], 255);
        if (os == .linux) {
            // Linux.c uses ifa_prefixlen/8 and copies whole bytes only.
            for (&mask) |*b| if (b.* != 255) {
                b.* = 0;
            };
        }
        _ = try ifc.add(list.a, socketAddress(sa, v4), mask);
    }
}

const Unicast = extern struct {
    length: u32,
    flags: u32,
    next: ?*Unicast,
    socket: extern struct { address: ?*std.c.sockaddr, len: i32 },
    origins: [3]u32,
    valid: u32,
    preferred: u32,
    lease: u32,
    prefix: u8,
};
const Adapter = extern struct {
    length: u32,
    index: u32,
    next: ?*Adapter,
    name: [*:0]const u8,
    unicast: ?*Unicast,
    unused: [6]?*anyopaque,
    physical: [8]u8,
    physical_len: u32,
    flags: u32,
    mtu: u32,
    kind: u32,
    status: u32,
    v6index: u32,
};
extern "iphlpapi" fn GetAdaptersAddresses(u32, u32, ?*anyopaque, ?*Adapter, *u32) callconv(.winapi) u32;

fn windowsInterfaces(list: *List) !void {
    var size: u32 = 15000;
    for (0..3) |_| {
        const bytes = try list.a.alignedAlloc(u8, .@"8", size);
        defer list.a.free(bytes);
        var it: ?*Adapter = @ptrCast(bytes.ptr);
        switch (GetAdaptersAddresses(0, 0x0e, null, it, &size)) {
            111 => continue, // ERROR_BUFFER_OVERFLOW
            232 => return, // ERROR_NO_DATA
            0 => {},
            else => return error.InterfaceReadFailed,
        }
        while (it) |ad| : (it = ad.next) {
            const idx = if (ad.index != 0) ad.index else ad.v6index;
            const ifc = try list.interface(idx, std.mem.span(ad.name)) orelse continue;
            ifc.mtu = ad.mtu;
            ifc.rp.linkmtu = ad.mtu;
            if (ad.physical_len == 6) ifc.ether = ad.physical[0..6].*;
            var local = ad.unicast;
            while (local) |addr| : (local = addr.next) {
                const sa = addr.socket.address orelse continue;
                const v4 = sa.family == std.c.AF.INET;
                if (!v4 and sa.family != std.c.AF.INET6) continue;
                const prefix = @min(addr.prefix, if (v4) @as(u8, 32) else 128);
                const mask = ip.mask(if (v4) prefix + 96 else prefix);
                const item = try ifc.add(list.a, socketAddress(sa, v4), mask);
                item.preflt = addr.preferred;
                item.validlt = addr.valid;
            }
        }
        return;
    }
    return error.InterfaceReadFailed;
}

test "interface selection skips mapped loopback, zero IP and absent Ethernet" {
    const t = std.testing;
    var list = List{ .a = t.allocator, .index = -1 };
    defer freeipifc(t.allocator, list.head);
    const lo = (try list.interface(1, "lo")).?;
    _ = try lo.add(t.allocator, ip.v4tov6(.{ 127, 1, 2, 3 }), ip.mask(104));
    _ = try lo.add(t.allocator, ip.IPnoaddr, ip.mask(128));
    try t.expectError(error.NoIpAddress, firstIp(list.head));
    const eth = (try list.interface(2, "eth0")).?;
    eth.ether = .{ 2, 0, 0, 1, 2, 3 };
    const addr = try eth.add(t.allocator, ip.v4tov6(.{ 192, 0, 2, 7 }), ip.mask(120));
    try t.expectEqual(ip.v4tov6(.{ 192, 0, 2, 0 }), addr.net);
    try t.expectEqual(addr.ip, try firstIp(list.head));
    try t.expectEqual(eth.ether, try firstEther(list.head, null));
    try t.expectEqual(eth.ether, try firstEther(list.head, "eth0"));
    try t.expectError(error.NoEthernetDevices, firstEther(list.head, "lo"));
    list.index = 2;
    try t.expect(try list.interface(1, "lo") == null);
    try t.expect(try list.interface(2, "eth0") == eth);
}

test "local interface snapshots replace lists and filter by index" {
    const t = std.testing;
    if (os != .windows and !@import("builtin").link_libc) return error.SkipZigTest;
    var owned = try readipifc(t.allocator, null, null, -1);
    defer freeipifc(t.allocator, owned);
    const all = owned orelse return error.SkipZigTest;
    const index = all.index;
    var it: ?*Ipifc = all;
    while (it) |ifc| : (it = ifc.next) {
        var addr = ifc.lifc;
        while (addr) |local| : (addr = local.next)
            try t.expectEqual(ip.maskip(local.ip, local.mask), local.net);
    }
    owned = null;
    owned = try readipifc(t.allocator, "/net", all, @intCast(index));
    const one = owned orelse return error.SkipZigTest;
    try t.expect(one.next == null);
    try t.expectEqual(index, one.index);
}
