const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const os = @import("builtin").os.tag;

const Sample = struct {
    out: *Io.Writer,
    fn value(s: Sample, key: Str, v: u64, scale: u64) !void {
        try s.out.print("{s} ={d} {d}\n", .{ key, v, scale });
    }
    fn count(s: Sample, key: Str, v: anytype, scale: u64) !void {
        try s.out.print("{s} {d} {d}\n", .{ key, v, scale });
    }
    fn cpu(s: Sample, user: anytype, sys: @TypeOf(user), idle: @TypeOf(user), hz: u64) !void {
        try s.count("user", user, hz);
        try s.count("sys", sys, hz);
        try s.count("cpu", user +% sys, hz);
        try s.count("idle", idle, hz);
    }
    fn load(s: Sample, n: f64) !void {
        if (n >= 0 and n < 1e12) try s.value("load", @intFromFloat(n * 1000), 1000);
    }
};
// Linux reads signed vlong values, OpenBSD reports unsigned counters.
fn Net(comptime host: enum { linux, openbsd }) type {
    const bsd = host == .openbsd;
    const T = if (bsd) u64 else i64;
    return struct {
        ip: T = 0,
        op: T = 0,
        ib: T = 0,
        ob: T = 0,
        errors: T = 0,
        fn emit(n: @This(), s: Sample, scale: u64) !void {
            const byte_scale = if (bsd) 1000000 else scale * 1000;
            if (!bsd) {
                try s.count("etherb", n.ib +% n.ob, scale * 1000000);
                try s.count("ether", n.ip +% n.op, scale * 1000);
                try s.count("ethererr", n.errors, scale * 1000);
            }
            try s.count("etherin", n.ip, scale * 1000);
            try s.count("etherout", n.op, scale * 1000);
            try s.count("etherinb", n.ib, byte_scale);
            try s.count("etheroutb", n.ob, byte_scale);
            if (bsd) {
                try s.count("ethererr", n.errors, 1000);
                try s.count("ether", n.ip +% n.op, 1000);
                try s.count("etherb", n.ib +% n.ob, 1000000);
            }
        }
    };
}
extern "c" fn getloadavg(*[3]f64, c_int) c_int;
const Interface = extern struct {
    next: ?*Interface,
    name: ?[*:0]u8,
    flags: u32,
    addr: ?*const [2]u8,
    mask: ?*anyopaque,
    dst: ?*anyopaque,
    data: ?*align(1) const extern struct {
        header: [24]u8,
        ip: u64,
        errors: u64,
        op: u64,
        out_errors: u64,
        collisions: u64,
        ib: u64,
        ob: u64,
    },
};
extern "c" fn getifaddrs(*?*Interface) c_int;
extern "c" fn freeifaddrs(*Interface) void;
extern "c" fn ioctl(c_int, c_ulong, ...) c_int;
fn sysctl(key: [2]c_int, buf: anytype) usize {
    var size: usize = @sizeOf(@TypeOf(buf.*));
    std.posix.sysctl(&key, buf, &size, null, 0) catch return 0;
    return size;
}
fn bsdStats(io: Io, s: Sample) !void {
    if (os == .openbsd) {
        if (Io.Dir.cwd().openFile(io, "/dev/apm", .{})) |fd| {
            defer fd.close(io);
            var power: [32]u8 = undefined;
            if (ioctl(fd.handle, 0x40204103, &power) == 0 and power[2] <= 100) try s.value("battery", power[2], 100);
        } else |_| {}
    }
    var load: [3]f64 = undefined;
    if (getloadavg(&load, 3) > 0) try s.load(load[0]);
    if (os != .openbsd) return;
    var rate: [4]u32 = undefined;
    const hz = if (sysctl(.{ 1, 12 }, &rate) >= 12) rate[2] else 128;
    var times: [8]u64 = undefined;
    if (sysctl(.{ 1, 40 }, &times) >= 48) try s.cpu(times[0] +% times[1], times[2], times[5], hz);
    // OpenBSD uvmexp.h exports a prefix of 32-bit page and event counters.
    // The reference computes page totals in 32-bit arithmetic.
    var vm: [256]u32 = undefined;
    if (sysctl(.{ 2, 4 }, &vm) >= 45 * 4) {
        try s.value("mem", vm[5] *% vm[0], vm[3] *% vm[0]);
        try s.count("context", vm[36], 1000);
        try s.count("syscall", vm[38], 1000);
        try s.count("intr", vm[35] +% vm[34], 1000);
        try s.count("fault", vm[33], 1000);
        try s.count("fork", vm[44], 1000);
        try s.value("swap", vm[27] *% vm[0], vm[26] *% vm[0]);
    }
    var first: ?*Interface = null;
    if (getifaddrs(&first) != 0) return;
    defer if (first) |f| freeifaddrs(f);
    var it = first;
    var net = Net(.openbsd){};
    while (it) |entry| : (it = entry.next) {
        const addr = entry.addr orelse continue;
        if (addr[1] != 18) continue;
        const d = entry.data orelse continue;
        net.ip +%= d.ip;
        net.op +%= d.op;
        net.ib +%= d.ib;
        net.ob +%= d.ob;
        net.errors +%= d.errors;
    }
    try net.emit(s, 1);
}
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn digits(s: *Str) bool {
    const n = std.mem.findNone(u8, s.*, "0123456789") orelse s.len;
    s.* = s.*[n..];
    return n != 0;
}
fn device(name: Str) bool {
    for ([_]Str{ "eth", "wlan", "wlp", "enp" }, 0..) |prefix, i| {
        if (!std.mem.startsWith(u8, name, prefix)) continue;
        var rest = name[prefix.len..];
        if (!digits(&rest)) return false;
        if (i >= 2) {
            if (!std.mem.startsWith(u8, rest, "s")) return false;
            rest = rest[1..];
            if (!digits(&rest)) return false;
        }
        if (i == 3) {
            if (!std.mem.startsWith(u8, rest, "f")) return false;
            rest = rest[1..];
            if (!digits(&rest)) return false;
        }
        return rest.len == 0;
    }
    return false;
}
const numbers = @import("strtol.zig");

fn proc(s: Sample, kind: Str, bytes: Str) !void {
    var net = Net(.linux){};
    var interfaces: u64 = 0;
    var total: i64 = 0;
    var swap: i64 = 0;
    var free: i64 = 0;
    var lines = std.mem.splitScalar(u8, std.mem.sliceTo(bytes, 0), '\n');
    // getfields leaves all remaining input in its last field.
    for (0..100) |index| {
        const line = if (index == 99) lines.rest() else lines.next() orelse break;
        var it = std.mem.tokenizeAny(u8, line, if (eq(kind, "net/dev")) " :\t\r\n" else " \t\r\n");
        const key = it.next() orelse continue;
        if (eq(kind, "capacity")) {
            const battery = numbers.atoi(key);
            if (battery != -1) try s.out.print("battery ={d} 100\n", .{battery});
            return;
        }
        if (eq(kind, "loadavg")) return s.load(@import("atof.zig").atof(key));
        var fields: [16]i64 = undefined;
        var len: usize = 0;
        while (len < fields.len) : (len += 1) fields[len] = numbers.atol(it.next() orelse break);
        if (len == 0) continue;
        const n = fields[0];
        if (eq(kind, "net/wireless")) {
            if (len >= 2 and key[0] == 'w' and key[key.len - 1] == ':' and device(key[0 .. key.len - 1]))
                try s.out.print("802.11 ={d} 100\n", .{fields[1]});
        } else if (eq(kind, "net/dev")) {
            if (len < 15 or !device(key)) continue;
            interfaces += 1;
            net.ib +%= n;
            net.ip +%= fields[1];
            net.ob +%= fields[8];
            net.op +%= fields[9];
            net.errors +%= fields[2] +% fields[10];
        } else if (eq(kind, "meminfo")) {
            if (len < 2) continue;
            if (eq(key, "Mem:") or eq(key, "Swap:")) {
                try s.out.print("{s} ={d} {d}\n", .{ if (eq(key, "Mem:")) "mem" else "swap", @divTrunc(fields[1], 1024), @divTrunc(n, 1024) });
            }
            if (eq(key, "MemTotal:")) total = n;
            if (eq(key, "SwapTotal:")) swap = n;
            if (eq(key, "MemFree:") or eq(key, "Buffers:") or eq(key, "Cached:")) free +%= n;
            if (eq(key, "Cached:") and total >= free) try s.out.print("mem ={d} {d}\n", .{ total -% free, total });
            if (eq(key, "SwapFree:") and swap >= n) try s.out.print("swap ={d} {d}\n", .{ swap -% n, swap });
        } else if (eq(kind, "stat")) {
            if (eq(key, "cpu") and len >= 4) try s.cpu(n, fields[2], fields[3], 100);
            if (eq(key, "intr")) try s.count("intr", n, 1000);
            if (eq(key, "ctxt")) try s.count("context", n, 10000);
            if (eq(key, "processes")) try s.count("fork", n, 1000);
        } else if (eq(kind, "vmstat") and eq(key, "pgfault")) try s.count("fault", n, 100000);
    }
    if (eq(kind, "net/dev")) try net.emit(s, interfaces);
}

pub fn linuxStats(io: Io, root: Io.Dir, out: *Io.Writer) !void {
    var buf: [16383]u8 = undefined;
    const s = Sample{ .out = out };
    for ([_]Str{ "sys/class/power_supply/BAT0/capacity", "proc/loadavg", "proc/meminfo", "proc/net/dev", "proc/stat", "proc/vmstat", "proc/net/wireless" }) |path| {
        const kind = if (std.mem.startsWith(u8, path, "proc/")) path[5..] else "capacity";
        const fd = root.openFile(io, path, .{}) catch {
            // xnet prints zero totals even when /proc/net/dev is absent.
            if (eq(kind, "net/dev")) try proc(s, kind, "");
            continue;
        };
        defer fd.close(io);
        const n = fd.readStreaming(io, &.{&buf}) catch 0;
        try proc(s, kind, buf[0..n]);
    }
}
const MemStatus = extern struct { size: u32 = 64, load: u32 = 0, physical: u64 = 0, available: u64 = 0, commit: u64 = 0, unused: u64 = 0, other: [3]u64 = @splat(0) };
extern "kernel32" fn GlobalMemoryStatusEx(*MemStatus) callconv(.winapi) i32;
extern "kernel32" fn GetSystemTimes(*u64, *u64, *u64) callconv(.winapi) i32;
extern "kernel32" fn GetSystemPowerStatus(*[12]u8) callconv(.winapi) i32;
fn windowsStats(s: Sample) !void {
    var power: [12]u8 = undefined;
    if (GetSystemPowerStatus(&power) != 0 and power[2] <= 100) try s.value("battery", power[2], 100);
    var idle: u64 = 0;
    var kernel: u64 = 0;
    var user: u64 = 0;
    if (GetSystemTimes(&idle, &kernel, &user) != 0) try s.cpu(user, kernel -| idle, idle, 10000000);
    var mem = MemStatus{};
    if (GlobalMemoryStatusEx(&mem) != 0) {
        try s.value("mem", mem.physical -| mem.available, mem.physical);
        try s.value("swap", mem.commit -| mem.unused, mem.commit);
    }
}
pub fn run(io: Io, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    if (args.len > 2 or (args.len != 0 and std.mem.startsWith(u8, args[0], "-"))) {
        std.debug.print("usage: auxstats [system [executable]]\n", .{});
        return 1;
    }
    if (args.len != 0) {
        const command = if (args.len == 2) args[1] else "auxstats";
        while (true) {
            const result = try @import("launcher.zig").execute(io, env, &.{ "ssh", "-nTC", args[0], command });
            if (result == 97) return error.SshFailed;
            std.debug.print("stats: {s} hung up; sleeping 60\n", .{args[0]});
            try Io.sleep(io, .fromSeconds(60), .awake);
            std.debug.print("stats: redialing {s}\n", .{args[0]});
        }
    }
    const sample = Sample{ .out = out };
    const root = if (os == .linux) try Io.Dir.openDirAbsolute(io, "/", .{}) else {};
    defer if (os == .linux) root.close(io);
    while (true) {
        try Io.sleep(io, .fromMilliseconds(900), .awake);
        switch (os) {
            .linux => try linuxStats(io, root, out),
            .windows => try windowsStats(sample),
            .openbsd, .netbsd, .freebsd, .macos, .dragonfly => try bsdStats(io, sample),
            else => return error.UnsupportedHost,
        }
        try out.flush();
    }
}
test "Linux CPU, memory and interface counters" {
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const s = Sample{ .out = &w };
    try proc(s, "meminfo", "MemTotal: 1024 kB\nMemFree: 100 kB\nBuffers: 20 kB\nCached: 40 kB\n");
    try proc(s, "stat", "cpu 12 1 3 100\n");
    try std.testing.expectEqualStrings("mem =864 1024\nuser 12 100\nsys 3 100\ncpu 15 100\nidle 100 100\n", w.buffered());
    try std.testing.expect(device("wlp1s0") and device("enp3s1f0") and !device("lo"));
}

test "Linux collector keeps swap separate and reports wireless quality and network scales" {
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const s = Sample{ .out = &w };
    try proc(s, "capacity", "-1\n");
    try proc(s, "meminfo", "MemTotal: 1024 kB\nSwapTotal: 128 kB\nCached: 100 kB\nSwapFree: 32 kB\n");
    try proc(s, "net/dev", "eth1: 1 2\neth0:123 4 1 0 0 0 0 0 456 7 2 0 0 0 0 0\n");
    try proc(s, "net/wireless", " wlan0: 0000 68. -40.\neth0: 0000 20\nwlp2s0: 0000 32.\n");
    try std.testing.expectEqualStrings("mem =924 1024\nswap =96 128\n" ++
        "etherb 579 1000000\nether 11 1000\nethererr 3 1000\n" ++
        "etherin 4 1000\netherout 7 1000\netherinb 123 1000\netheroutb 456 1000\n" ++
        "802.11 =68 100\n802.11 =32 100\n", w.buffered());
}
