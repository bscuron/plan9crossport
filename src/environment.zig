// lib9/getenv.c, getwd.c, get9root.c and sysname.c.
const std = @import("std");
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Str = []const u8;
const utf = @import("utf.zig");

/// Return an independent copy even when the variable has an empty value.
pub fn p9getenv(a: Alloc, env: *const Env, name: Str) !?[:0]u8 {
    const key = std.mem.sliceTo(name, 0);
    if (!Env.validateKeyForFetch(key)) return null;
    const value = env.get(key) orelse return null;
    return try a.dupeSentinel(u8, std.mem.sliceTo(value, 0), 0);
}

/// Update the environment map used by the command and its child processes.
pub fn p9putenv(env: *Env, name: Str, value: Str) !void {
    const key = std.mem.sliceTo(name, 0);
    if (!Env.validateKeyForPut(key) or key[0] == '=') return error.InvalidName;
    try env.put(key, std.mem.sliceTo(value, 0));
}

pub fn p9getwd(io: std.Io, buf: []u8) ![:0]u8 {
    if (buf.len == 0) return error.NameTooLong;
    const n = try std.process.currentPath(io, buf);
    if (n >= buf.len) return error.NameTooLong;
    buf[n] = 0;
    return buf[0..n :0];
}

/// Scope lib9's static results to a command invocation. The caller supplies
/// the distribution's PLAN9_TARGET and owns the cache until deinit.
pub const Cache = struct {
    host: [512]u8 = @splat(0),
    root: ?[:0]u8 = null,

    pub fn deinit(self: *Cache, a: Alloc) void {
        if (self.root) |s| a.free(s);
        self.* = .{};
    }

    pub fn get9root(self: *Cache, a: Alloc, env: *const Env, target: Str) ![:0]const u8 {
        if (self.root == null) self.root = try p9getenv(a, env, "PLAN9") orelse try a.dupeSentinel(u8, std.mem.sliceTo(target, 0), 0);
        return self.root.?;
    }

    pub fn sysname(self: *Cache, env: *const Env) Str {
        if (self.host[0] != 0) return std.mem.sliceTo(&self.host, 0);
        if (env.get("sysname")) |value| {
            if (value.len != 0 and value[0] != 0) {
                const n = utf.utfecpy(&self.host, value);
                return self.host[0..n];
            }
        }
        if (@import("builtin").os.tag == .windows) return self.hostname(env.get("COMPUTERNAME"));
        var buf: [std.posix.HOST_NAME_MAX]u8 = undefined;
        return self.hostname(std.posix.gethostname(&buf) catch null);
    }

    fn hostname(self: *Cache, name: ?Str) Str {
        const short = std.mem.sliceTo(name orelse "gnot", '.');
        const n = utf.strecpy(&self.host, short);
        return self.host[0..n];
    }
};

test "environment values survive replacement and distinguish absent from empty" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    try t.expectEqual(null, try p9getenv(t.allocator, &env, "var"));
    try p9putenv(&env, "var\x00ignored", "first\x00ignored");
    const value = (try p9getenv(t.allocator, &env, "var")).?;
    defer t.allocator.free(value);
    try p9putenv(&env, "var", "");
    try t.expectEqualStrings("first", value);
    const empty = (try p9getenv(t.allocator, &env, "var")).?;
    defer t.allocator.free(empty);
    try t.expectEqualStrings("", empty);
    for ([_]Str{ "", "=key", "a=b" }) |bad| try t.expectError(error.InvalidName, p9putenv(&env, bad, "x"));
}

test "get9root keeps the first result including empty PLAN9" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    var cache: Cache = .{};
    defer cache.deinit(t.allocator);
    try t.expectEqualStrings("/target", try cache.get9root(t.allocator, &env, "/target"));
    try p9putenv(&env, "PLAN9", "");
    try t.expectEqualStrings("/target", try cache.get9root(t.allocator, &env, "/other"));
    cache.deinit(t.allocator);
    try t.expectEqualStrings("", try cache.get9root(t.allocator, &env, "/target"));
    try p9putenv(&env, "PLAN9", "changed");
    try t.expectEqualStrings("", try cache.get9root(t.allocator, &env, "/target"));
}

test "sysname caches overrides, preserves their domains and truncates on rune boundaries" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    var cache: Cache = .{};
    try p9putenv(&env, "sysname", "test.example");
    try t.expectEqualStrings("test.example", cache.sysname(&env));
    var text: [512]u8 = @splat('x');
    @memcpy(text[510..], "λ");
    try p9putenv(&env, "sysname", &text);
    try t.expectEqualStrings("test.example", cache.sysname(&env));
    cache = .{};
    try t.expectEqualStrings(text[0..510], cache.sysname(&env));
    try t.expectEqualStrings("test", cache.hostname("test.example"));
    try t.expectEqualStrings("gnot", cache.hostname(null));
    cache = .{};
    try p9putenv(&env, "sysname", "");
    try t.expect(std.mem.findScalar(u8, cache.sysname(&env), '.') == null);
}

test "getwd includes the terminating byte in its capacity check" {
    const t = std.testing;
    const path = try std.process.currentPathAlloc(t.io, t.allocator);
    defer t.allocator.free(path);
    const buf = try t.allocator.alloc(u8, path.len + 1);
    defer t.allocator.free(buf);
    try t.expectError(error.NameTooLong, p9getwd(t.io, buf[0..0]));
    try t.expectError(error.NameTooLong, p9getwd(t.io, buf[0..path.len]));
    try t.expectEqualStrings(path, try p9getwd(t.io, buf));
    try t.expectEqual(0, buf[path.len]);
}

const accounts = @import("ls.zig");

fn userName(buf: *[64]u8, name: ?Str) [:0]const u8 {
    const n = utf.strecpy(buf, name orelse "none");
    return buf[0..n :0];
}

fn passwdUser(buf: *[64]u8, reader: *std.Io.Reader, uid: u32) [:0]const u8 {
    while (true) {
        const line = reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => break,
        } orelse break;
        if (accounts.accountName(line, uid)) |name| return userName(buf, name);
    }
    return userName(buf, null);
}

/// Resolve the real account independently of USER. lib9/getuser.c uses
/// strecpy, so a multibyte character can be split at byte 63.
pub fn getuser(io: std.Io, buf: *[64]u8) [:0]const u8 {
    if (@import("builtin").os.tag == .windows) {
        const api = struct {
            extern "advapi32" fn GetUserNameW([*]u16, *u32) callconv(.winapi) i32;
        };
        var wide: [257]u16 = undefined;
        var count: u32 = wide.len;
        if (api.GetUserNameW(&wide, &count) == 0 or count == 0) return userName(buf, null);
        var text: [wide.len * 3]u8 = undefined;
        const n = std.unicode.wtf16LeToWtf8(&text, wide[0 .. count - 1]);
        return userName(buf, text[0..n]);
    }
    const uid = accounts.realUid() orelse return userName(buf, null);
    var scratch: [16384]u8 = undefined;
    if (accounts.Names.native) return userName(buf, accounts.Names.systemLookup(&scratch, uid, false));
    const file = std.Io.Dir.openFileAbsolute(io, "/etc/passwd", .{}) catch return userName(buf, null);
    defer file.close(io);
    var reader = file.readerStreaming(io, &scratch);
    return passwdUser(buf, &reader.interface, uid);
}

test "getuser distinguishes missing accounts from numeric names and truncates bytes" {
    const t = std.testing;
    var buf: [64]u8 = undefined;
    const data = "bad:x:unknown:10\n123:x:9:10\nother:x:8:10";
    var reader = std.Io.Reader.fixed(data);
    try t.expectEqualStrings("123", passwdUser(&buf, &reader, 9));
    reader = std.Io.Reader.fixed(data);
    try t.expectEqualStrings("none", passwdUser(&buf, &reader, 123));
    reader = std.Io.Reader.fixed(data);
    try t.expectEqualStrings("other", passwdUser(&buf, &reader, 8));
    var name: [64]u8 = @splat('x');
    @memcpy(name[62..], "λ");
    try t.expectEqualStrings(name[0..63], userName(&buf, &name));
    try t.expectEqual(0, buf[63]);
    const local = getuser(t.io, &buf);
    try t.expect(local.len < buf.len);
    try t.expectEqual(0, buf[local.len]);
}
