// System-wide aliases under $PLAN9/mail/lib. Preserve the spelling of an
// alias target while matching input names and local hostnames without case.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Str = []const u8;
const String = @import("string.zig").String;
const InputStack = @import("string.zig").InputStack;

fn unescape(a: Alloc, name: Str) !Str {
    return unescapeSpecial(try std.ascii.allocLowerString(a, name));
}

pub fn unescapeSpecial(bytes: []u8) Str {
    var i: usize = 0;
    var n: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (i + 4 <= bytes.len and std.mem.startsWith(u8, bytes[i..], "%%")) {
            // hex2uint returns -512 for an invalid digit. Its low byte
            // is zero when unescapespecial stores the result in a char.
            const hi = std.fmt.charToDigit(bytes[i + 2], 16) catch 0;
            const lo = std.fmt.charToDigit(bytes[i + 3], 16) catch 0;
            bytes[n] = (hi << 4) | lo;
            i += 3;
        } else bytes[n] = bytes[i];
        if (bytes[n] == 0) break;
        n += 1;
    }
    return bytes[0..n];
}

const Files = struct {
    io: Io,
    a: Alloc,
    dir: Io.Dir,
    listing: String,
    alias: String,
    debug: bool = false,
    previous: Str = "",
    out: *Io.Writer,

    fn open(f: *Files, path: Str) !?InputStack {
        return InputStack.init(f.a, f.io, f.dir, path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => null,
        };
    }

    fn read(f: *Files, path: Str) !void {
        if (try f.open(path)) |input| {
            var stack = input;
            defer stack.deinit();
            while (try stack.next(&f.listing) != null) try f.listing.append(" ");
        }
        if (f.debug) try f.out.print("files are {s}\n", .{f.listing.text()});
    }

    fn compare(f: *Files, left: Str, right: Str) !bool {
        if (f.debug) try f.out.print("comparing {s} to {s}\n", .{ left, right });
        return std.ascii.eqlIgnoreCase(left, right);
    }

    fn lookup(f: *Files, path: Str, names: []const Str) !bool {
        if (f.debug) try f.out.print("lookup({s}, {s}, {s}, {s})\n", .{ names[0], if (names.len > 1) names[1] else "", path, f.previous });
        try f.alias.reset();
        var stack = try f.open(path) orelse return false;
        defer stack.deinit();
        var line = try String.init(f.a, 128);
        defer line.deinit();
        while (true) {
            try line.restart();
            const raw = try stack.next(&line) orelse break;
            if (f.debug) try f.out.print("line is {s}\n", .{raw});
            try line.restart();
            const key = line.parse() orelse continue;
            if (try f.compare(key, "#include")) continue;
            if (!try f.compare(key, names[0])) continue;
            while (line.parse()) |target| {
                // Only convert user@host to host!user for loop detection.
                const pair = std.mem.cutScalar(u8, target, '@');
                const bang = if (pair) |v| try std.mem.concat(f.a, u8, &.{ v[1], "!", v[0] }) else target;
                defer if (pair != null) f.a.free(bang);
                for (names) |local| {
                    if (try f.compare(bang, local)) {
                        try f.alias.append("local!");
                        try f.alias.append(names[0]);
                        break;
                    }
                } else try f.alias.append(target);
                try f.alias.append("\n");
            }
            return true;
        }
        return false;
    }

    fn translate(f: *Files, names: []const Str, from: bool) !void {
        const name = names[0];
        if (std.mem.findScalar(u8, name, '!') == null) {
            if (f.debug) try f.out.print("translate({s}, {s}, {s})\n", .{ name, f.listing.text(), f.previous });
            try f.listing.restart();
            while (f.listing.parse()) |path| {
                const found = try f.lookup(path, names);
                f.previous = f.alias.text();
                if (!found) continue;
                if (f.previous.len == 0) break;
                if (!from) return f.out.writeAll(f.previous);
                const first = std.mem.sliceTo(f.previous, '\n');
                f.previous = std.mem.sliceTo(first, '!');
                if (f.previous.len < first.len) return f.out.writeAll(f.previous);
                if (std.mem.cutScalar(u8, first, '@')) |v| return f.out.writeAll(v[1]);
                return f.out.writeAll(first);
            }
        }
        if (!from) try f.out.print("local!{s}\n", .{name});
    }
};

const builtin = @import("builtin");
const windows = builtin.os.tag == .windows;

// Both POSIX and Winsock start hostent with the canonical name and a
// null-terminated alias vector. Copy both before the resolver reuses them.
const HostNames = extern struct {
    name: ?[*:0]const u8,
    aliases: ?[*:null]const ?[*:0]const u8,

    fn copy(h: *const HostNames, a: Alloc) ![]const Str {
        var names: std.ArrayList(Str) = .empty;
        if (h.name) |s| try names.append(a, try a.dupe(u8, std.mem.span(s)));
        if (h.aliases) |aliases| {
            for (std.mem.span(aliases)) |s| try names.append(a, try a.dupe(u8, std.mem.span(s.?)));
        }
        return names.items;
    }
};
const Resolver = if (windows) struct {
    extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn gethostname([*]u8, i32) callconv(.winapi) i32;
    extern "ws2_32" fn gethostbyname([*:0]const u8) callconv(.winapi) ?*const HostNames;
} else struct {
    extern "c" fn gethostbyname([*:0]const u8) ?*const HostNames;
};

// libc-free Unix builds can still recover canonical names and aliases
// from the matching IPv4 hosts entry.
fn hostsEntry(a: Alloc, data: Str, query: Str) ![]const Str {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, std.mem.sliceTo(line, '#'), " \t\r");
        const ip = fields.next() orelse continue;
        _ = Io.net.Ip4Address.parse(ip, 0) catch continue;
        const start = fields;
        while (fields.next()) |host| {
            if (!std.ascii.eqlIgnoreCase(host, query)) continue;
            fields = start;
            var names: std.ArrayList(Str) = .empty;
            while (fields.next()) |item| try names.append(a, item);
            return names.items;
        }
    }
    return &.{};
}

fn resolve(io: Io, a: Alloc, query: [:0]const u8) ![]const Str {
    if (windows or builtin.link_libc) {
        if (Resolver.gethostbyname(query.ptr)) |h| return h.copy(a);
        return &.{};
    }
    const data = Io.Dir.cwd().readFileAlloc(io, "/etc/hosts", a, .unlimited) catch return &.{};
    return hostsEntry(a, data, query);
}

fn localNames(io: Io, a: Alloc, env: *const Env, comptime lookup: anytype) ![]const Str {
    var startup: [512]u8 align(8) = undefined;
    const ready = !windows or Resolver.WSAStartup(0x202, &startup) == 0;
    defer if (windows and ready) {
        _ = Resolver.WSACleanup();
    };
    var buf: [256]u8 = @splat(0);
    var host: Str = env.get("sysname") orelse "";
    if (host.len == 0 and ready) {
        if (windows) {
            if (Resolver.gethostname(&buf, buf.len) == 0) host = std.mem.sliceTo(&buf, 0);
        } else {
            var system: [std.posix.HOST_NAME_MAX]u8 = undefined;
            host = try a.dupe(u8, std.posix.gethostname(&system) catch "");
        }
    }
    if (ready and host.len != 0) {
        // alt_sysname_read uses a 128-byte buffer, including the NUL.
        const query = try a.dupeSentinel(u8, host[0..@min(host.len, 127)], 0);
        const names = try lookup(io, a, query);
        if (names.len != 0) return names;
    }
    // Preserve the local fallback when the host has no resolver entry.
    var names: std.ArrayList(Str) = .empty;
    if (host.len != 0) try names.append(a, try a.dupe(u8, host));
    for ([_]Str{ "HOSTNAME", "COMPUTERNAME" }) |key| {
        const value = env.get(key) orelse continue;
        if (value.len != 0 and !std.ascii.eqlIgnoreCase(value, host)) try names.append(a, value);
    }
    return names.items;
}

pub fn run(io: Io, gpa: Alloc, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    return runWithResolver(io, gpa, env, argv, out, resolve);
}

fn runWithResolver(io: Io, gpa: Alloc, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer, comptime lookup: anytype) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    const dir = try Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ root, "mail", "lib" }), .{});
    defer dir.close(io);
    var listing = try String.init(gpa, 128);
    defer listing.deinit();
    var alias = try String.init(gpa, 128);
    defer alias.deinit();
    var files = Files{ .a = gpa, .io = io, .dir = dir, .out = out, .listing = listing, .alias = alias };
    var args = argv;
    var path: Str = "namefiles";
    var from = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'f' => from = true,
            'd' => files.debug = true,
            'n' => {
                if (next < arg.len) {
                    path = arg[next..];
                } else {
                    if (args.len == 0) return error.Usage;
                    path = args[0];
                    args = args[1..];
                }
                break;
            },
            else => {},
        };
    }
    const hosts = try localNames(io, a, env, lookup);
    try files.read(if (from) "fromfiles" else path);
    const names = try a.alloc(Str, hosts.len + 1);
    for (args) |arg| {
        names[0] = try unescape(a, arg);
        for (hosts, names[1..]) |host, *full| full.* = try std.mem.concat(a, u8, &.{ host, "!", names[0] });
        try files.translate(names, from);
    }
    return 0;
}

test "aliasmail escaped input" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("name!user", try unescape(arena.allocator(), "Name%%21USER"));
    try std.testing.expectEqualStrings("name", try unescape(arena.allocator(), "Name%%00USER"));
}

fn fixtureHosts(_: Io, a: Alloc, query: [:0]const u8) ![]const Str {
    return hostsEntry(a, "192.0.2.3 mail.example.invalid here mailhost alias3 alias4 # comment\n", query);
}

test "aliasmail follows libString includes, quoting, continuations and first match" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "mail/lib");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/lib/alternate", .data = "#include\tlisting\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/lib/listing", .data = "absent 'names one'\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/lib/fromfiles", .data = "\"names one\"\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/lib/names one", .data = "#include\tmore\nSelf fallback\nempty fallback\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "mail/lib/more", .data = "  # ignored\n'space name' \"First Last\" \\\nnext@Example # literal\nSelf SELF@Here\nempty\nsender a@Domain second\nlist list@mail.example.invalid ALIAS4!list list@elsewhere\n" });
    const root = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(root);
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("PLAN9", root);
    try env.put("sysname", "here");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try t.expectEqual(0, try runWithResolver(t.io, t.allocator, &env, &.{ "-nalternate", "--", "SPACE%%20NAME", "Self", "empty", "X%%21Y", "list" }, &out.writer, fixtureHosts));
    try t.expectEqualStrings("First Last\nnext@Example\n#\nliteral\nlocal!self\nlocal!empty\nlocal!x!y\nlocal!list\nlocal!list\nlist@elsewhere\n", out.written());
    out.clearRetainingCapacity();
    try t.expectEqual(0, try runWithResolver(t.io, t.allocator, &env, &.{ "-fnabsent", "Self", "sender" }, &out.writer, fixtureHosts));
    try t.expectEqualStrings("localDomain", out.written());
}

test "aliasmail copies the canonical name followed by every resolver alias" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var first: [4:0]u8 = "here".*;
    const aliases = [_:null]?[*:0]const u8{ &first, "other" };
    const result = HostNames{ .name = "mail.example.invalid", .aliases = &aliases };
    const names = try result.copy(arena.allocator());
    first[0] = 'X';
    try t.expectEqual(3, names.len);
    try t.expectEqualStrings("mail.example.invalid", names[0]);
    try t.expectEqualStrings("here", names[1]);
    try t.expectEqualStrings("other", names[2]);
}
