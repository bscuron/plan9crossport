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

pub const Ipv6rp = struct {
    mflag: i32 = 0,
    oflag: i32 = 0,
    maxraint: i32 = 0,
    minraint: i32 = 0,
    linkmtu: u32 = 0,
    reachtime: i32 = 0,
    rxmitra: i32 = 0,
    ttl: i32 = 0,
    routerlt: i32 = 0,
};

pub const Ipifc = struct {
    next: ?*Ipifc = null,
    lifc: ?*Iplifc = null,
    index: u32,
    dev: [63:0]u8 = @splat(0),
    ether: [6]u8 = @splat(0),
    sendra6: u8 = 0,
    recvra6: u8 = 0,
    mtu: u32 = 0,
    pktin: c_ulong = 0,
    pktout: c_ulong = 0,
    errin: c_ulong = 0,
    errout: c_ulong = 0,
    rp: Ipv6rp = .{},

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
        .linux => try linuxInterfaces(&list),
        .openbsd, .freebsd, .netbsd, .dragonfly, .macos => try unixInterfaces(&list),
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

const linux = std.os.linux;
const AddrMsg = extern struct {
    family: u8,
    prefix: u8,
    flags: u8 = 0,
    scope: u8 = 0,
    index: u32,
};

// Both netlink messages and their attributes use native byte order and
// four-byte padding. Lengths include the header but omit the padding.
fn record(comptime H: type, bytes: *Str) !struct { header: H, data: Str } {
    if (bytes.len < @sizeOf(H)) return error.InterfaceReadFailed;
    const h = std.mem.bytesToValue(H, bytes.*[0..@sizeOf(H)]);
    if (h.len < @sizeOf(H) or h.len > bytes.len) return error.InterfaceReadFailed;
    const data = bytes.*[@sizeOf(H)..h.len];
    bytes.* = bytes.*[@min(bytes.len, std.mem.alignForward(usize, h.len, 4))..];
    return .{ .header = h, .data = data };
}

fn linuxLink(list: *List, data: Str) !void {
    if (data.len < @sizeOf(linux.ifinfomsg)) return error.InterfaceReadFailed;
    const link = std.mem.bytesToValue(linux.ifinfomsg, data[0..@sizeOf(linux.ifinfomsg)]);
    if (link.index < 0) return error.InterfaceReadFailed;
    var attrs = data[@sizeOf(linux.ifinfomsg)..];
    var name: Str = "nil";
    var ether: [6]u8 = @splat(0);
    var mtu: u32 = 0;
    while (attrs.len != 0) {
        const attr = try record(linux.rtattr, &attrs);
        switch (attr.header.type.link) {
            .IFNAME => name = std.mem.sliceTo(attr.data, 0),
            .MTU => if (attr.data.len >= 4) {
                mtu = std.mem.bytesToValue(u32, attr.data[0..4]);
            },
            .ADDRESS => if (link.type == 1 and attr.data.len == 6) {
                ether = attr.data[0..6].*;
            },
            else => {},
        }
    }
    const ifc = try list.interface(@intCast(link.index), name) orelse return;
    ifc.mtu = mtu;
    ifc.rp.linkmtu = mtu;
    ifc.ether = ether;
}

fn linuxAddress(list: *List, data: Str) !void {
    if (data.len < @sizeOf(AddrMsg)) return error.InterfaceReadFailed;
    const msg = std.mem.bytesToValue(AddrMsg, data[0..@sizeOf(AddrMsg)]);
    var link = list.head;
    while (link) |node| : (link = node.next) if (node.index == msg.index) break;
    const ifc = link orelse return;
    var attrs = data[@sizeOf(AddrMsg)..];
    var address: ?Str = null;
    var local: ?Str = null;
    var cache: ?Str = null;
    while (attrs.len != 0) {
        const attr = try record(linux.rtattr, &attrs);
        switch (attr.header.type.addr) {
            .ADDRESS => address = attr.data,
            .LOCAL => local = attr.data,
            .CACHEINFO => cache = attr.data,
            else => {},
        }
    }
    const raw = address orelse local orelse {
        _ = try ifc.add(list.a, ip.IPnoaddr, ip.IPnoaddr);
        return;
    };
    const v4 = msg.family == linux.AF.INET;
    if (!v4 and msg.family != linux.AF.INET6) return;
    const size: u8 = if (v4) 4 else 16;
    if (raw.len < size or msg.prefix > size * 8) return error.InterfaceReadFailed;
    const addr = if (v4) ip.v4tov6(raw[0..4].*) else raw[0..16].*;
    // Linux.c copies only whole prefix bytes.
    const mask = ip.mask((16 - size + msg.prefix / 8) * 8);
    const item = try ifc.add(list.a, addr, mask);
    if (cache) |info| {
        if (info.len < 16) return error.InterfaceReadFailed;
        item.preflt = std.mem.bytesToValue(u32, info[0..4]);
        item.validlt = std.mem.bytesToValue(u32, info[4..8]);
    }
}

fn linuxReply(list: *List, buf: Str) !bool {
    var bytes = buf;
    while (bytes.len != 0) {
        const msg = try record(linux.nlmsghdr, &bytes);
        if (msg.header.flags & linux.NLM_F_DUMP_INTR != 0) return error.InterfaceReadFailed;
        switch (msg.header.type) {
            .DONE => return true,
            .RTM_NEWLINK => try linuxLink(list, msg.data),
            .RTM_NEWADDR => try linuxAddress(list, msg.data),
            else => return error.InterfaceReadFailed,
        }
    }
    return false;
}

fn linuxInterfaces(list: *List) !void {
    const sock = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE);
    if (linux.errno(sock) != .SUCCESS) return error.InterfaceReadFailed;
    const fd: i32 = @intCast(sock);
    defer _ = linux.close(fd);
    const kernel = linux.sockaddr.nl{ .pid = 0, .groups = 0 };
    const Request = extern struct { header: linux.nlmsghdr, family: u32 = 0 };
    for ([_]linux.NetlinkMessageType{ .RTM_GETLINK, .RTM_GETADDR }) |kind| {
        const req = Request{ .header = .{
            .len = @sizeOf(Request),
            .type = kind,
            .flags = linux.NLM_F_REQUEST | linux.NLM_F_DUMP,
            .seq = 1,
            .pid = 0,
        } };
        if (linux.sendto(fd, std.mem.asBytes(&req), @sizeOf(Request), 0, @ptrCast(&kernel), @sizeOf(linux.sockaddr.nl)) != @sizeOf(Request))
            return error.InterfaceReadFailed;
        while (true) {
            var buf: [32768]u8 = undefined;
            var from: linux.sockaddr.nl = undefined;
            var len: linux.socklen_t = @sizeOf(linux.sockaddr.nl);
            const n = linux.recvfrom(fd, &buf, buf.len, linux.MSG.TRUNC, @ptrCast(&from), &len);
            if (linux.errno(n) == .INTR) continue;
            if (n == 0 or n > buf.len or len != @sizeOf(linux.sockaddr.nl) or from.pid != 0)
                return error.InterfaceReadFailed;
            if (try linuxReply(list, buf[0..n])) break;
        }
    }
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
        if (sa.family == 18) { // AF_LINK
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
    if (os != .windows and os != .linux and !@import("builtin").link_libc) return error.SkipZigTest;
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

test "Linux netlink dumps preserve address ordering, peer address and cache lifetimes" {
    const t = std.testing;
    var list = List{ .a = t.allocator, .index = 7 };
    defer freeipifc(t.allocator, list.head);

    const Link = extern struct {
        header: linux.nlmsghdr,
        link: linux.ifinfomsg,
        name: linux.rtattr = .{ .len = 7, .type = .{ .link = .IFNAME } },
        value: [4]u8 = .{ 'e', '0', 0, 0 },
        mtu: linux.rtattr = .{ .len = 8, .type = .{ .link = .MTU } },
        size: u32 = 1500,
        mac: linux.rtattr = .{ .len = 10, .type = .{ .link = .ADDRESS } },
        ether: [8]u8 = .{ 2, 0, 0, 1, 2, 3, 0, 0 },
    };
    var first = Link{
        .header = .{ .len = @sizeOf(Link), .type = .RTM_NEWLINK, .flags = 2, .seq = 1, .pid = 0 },
        .link = .{ .family = 0, .type = 1, .index = 1, .flags = 0, .change = 0 },
    };
    try t.expect(!try linuxReply(&list, std.mem.asBytes(&first)));
    try t.expect(list.head == null);
    first.link.index = 7;
    try t.expect(!try linuxReply(&list, std.mem.asBytes(&first)));
    const ifc = list.head.?;
    try t.expectEqualStrings("e0", std.mem.sliceTo(&ifc.dev, 0));
    try t.expectEqual(1500, ifc.mtu);
    try t.expectEqual(Ipv6rp{ .linkmtu = 1500 }, ifc.rp);
    try t.expectEqual(0, ifc.sendra6 | ifc.recvra6);
    try t.expectEqual(0, ifc.pktin | ifc.pktout | ifc.errin | ifc.errout);
    try t.expectEqual(first.ether[0..6].*, ifc.ether);

    const Reply = extern struct {
        header: linux.nlmsghdr,
        msg: AddrMsg = .{ .family = linux.AF.INET, .prefix = 29, .index = 7 },
        peer: linux.rtattr = .{ .len = 8, .type = .{ .addr = .ADDRESS } },
        remote: [4]u8 = .{ 192, 0, 2, 10 },
        local: linux.rtattr = .{ .len = 8, .type = .{ .addr = .LOCAL } },
        own: [4]u8 = .{ 192, 0, 2, 11 },
        cache: linux.rtattr = .{ .len = 20, .type = .{ .addr = .CACHEINFO } },
        info: [4]u32 = .{ 120, 0xffffffff, 1, 2 },
        end: linux.nlmsghdr = .{ .len = 16, .type = .DONE, .flags = 2, .seq = 1, .pid = 0 },
    };
    var reply = Reply{ .header = .{ .len = @offsetOf(Reply, "end"), .type = .RTM_NEWADDR, .flags = 2, .seq = 1, .pid = 0 } };
    try t.expect(try linuxReply(&list, std.mem.asBytes(&reply)));
    const addr = ifc.lifc.?;
    try t.expectEqual(ip.v4tov6(reply.remote), addr.ip);
    try t.expectEqual(ip.mask(120), addr.mask);
    try t.expectEqual(120, addr.preflt);
    try t.expectEqual(0xffffffff, addr.validlt);
    reply.peer.type.addr = .BROADCAST;
    try t.expect(try linuxReply(&list, std.mem.asBytes(&reply)));
    try t.expectEqual(ip.v4tov6(reply.own), addr.next.?.ip);
    // Reuse the same message storage for a 16-byte IPv6 address.
    reply.msg.family = linux.AF.INET6;
    reply.msg.prefix = 65;
    reply.peer.type.addr = .ADDRESS;
    reply.peer.len = 20;
    reply.header.len = 44;
    const v6 = [_]u8{ 0x20, 1, 0x0d, 0xb8, 0, 0, 0, 1, 0x80, 0, 0, 0, 0, 0, 0, 2 };
    var packet = std.mem.asBytes(&reply)[0..44].*;
    @memcpy(packet[28..44], &v6);
    try t.expect(!try linuxReply(&list, &packet));
    const last = addr.next.?.next.?;
    try t.expectEqual(v6, last.ip);
    try t.expectEqual(ip.mask(64), last.mask);
    try t.expectEqual(0, last.validlt);

    reply.peer.len = 0;
    try t.expectError(error.InterfaceReadFailed, linuxReply(&list, std.mem.asBytes(&reply)));
    try t.expectError(error.InterfaceReadFailed, linuxReply(&list, std.mem.asBytes(&reply)[0..23]));
}
