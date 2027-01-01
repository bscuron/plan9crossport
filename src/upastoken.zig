// upas/filterkit/token.c
const std = @import("std");
const calendar = @import("calendar.zig");
const Io = std.Io;
const Str = []const u8;
const Hmac = std.crypto.auth.hmac.HmacSha1;

fn token(key: Str, local: calendar.Tm) [5]u8 {
    // The zone and trailing newline are part of the lib9 ctime string.
    var buf: [30]u8 = undefined;
    const date = calendar.asctime(&buf, local);
    @memset(buf[11..19], ':');
    var digest: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&digest, date, key);
    var encoded: [std.base64.standard.Encoder.calcSize(digest.len)]u8 = undefined;
    return std.base64.standard.Encoder.encode(&encoded, &digest)[0..5].*;
}

fn matches(io: Io, zone: ?Str, key: Str, now: i64, data: Str) bool {
    const text = std.mem.sliceTo(data, 0);
    // Subtract elapsed days before localizing each timestamp, as in C.
    for (0..14) |i| {
        const stamp = now - @as(i64, @intCast(i)) * 86400;
        const expected = token(key, calendar.localtime(io, zone, stamp));
        if (std.mem.indexOf(u8, text, &expected) != null) return true;
    }
    return false;
}

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    _ = a;
    var rest = args;
    while (rest.len != 0 and rest[0].len > 1 and rest[0][0] == '-') {
        const flag = rest[0];
        rest = rest[1..];
        if (std.mem.eql(u8, flag, "--")) break;
    }
    if (rest.len == 0 or rest.len > 2) {
        std.debug.print("usage: {s} key [token]\n", .{name});
        return 1;
    }
    const key = rest[0];
    // libsec hmac_sha1 rejects longer keys without writing a digest.
    if (key.len > 64) return 1;
    const zone = env.get("timezone");
    if (rest.len == 1) {
        const now = Io.Timestamp.now(io, .real).toSeconds();
        try out.writeAll(&token(key, calendar.localtime(io, zone, now)));
        return 0;
    }

    const file = Io.Dir.cwd().openFile(io, rest[1], .{}) catch return 1;
    defer file.close(io);
    var buf: [1023]u8 = undefined;
    const n = file.readStreaming(io, &.{&buf}) catch return 1;
    const now = Io.Timestamp.now(io, .real).toSeconds();
    return if (matches(io, zone, key, now, buf[0..n])) 0 else 1;
}

test "upas token preserves lib9 date formatting and the fourteen day window" {
    const t = std.testing;
    const now = 1704067200;
    const key = "local-demo";
    // Fixed C mktoken vectors for 2024-01-01 GMT and the preceding days.
    try t.expectEqualStrings("d+DMj", &token(key, calendar.gmtime(now)));
    try t.expectEqualStrings("d+DMj", &token(key, calendar.gmtime(now + 86399)));
    try t.expectEqualStrings("QrB6u", &token(key, calendar.gmtime(now - 13 * 86400)));
    try t.expectEqualStrings("v/0UC", &token(key, calendar.gmtime(now - 14 * 86400)));
    const zone = "nonexistent-token-test-zone";
    try t.expect(matches(t.io, zone, key, now, "header: QrB6u\n"));
    try t.expect(!matches(t.io, zone, key, now, "header: v/0UC\n"));
    try t.expect(!matches(t.io, zone, key, now, "other\x00d+DMj"));
    try t.expect(!matches(t.io, zone, "other-demo", now, "d+DMj"));
}

test "upas token checks one file prefix and emits no verification output" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const env = std.process.Environ.Map.init(t.allocator);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try t.expectEqual(0, try run(t.io, t.allocator, &env, "token", &.{ "--", "-local-demo" }, &output.writer));
    try t.expectEqual(5, output.written().len);
    var message: [1024]u8 = @splat(' ');
    @memcpy(message[1018..1023], output.written());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "message", .data = &message });
    const path = try std.fmt.allocPrintSentinel(t.allocator, "{s}/{s}/message", .{ t.TmpDir.parent_dir_path, &tmp.sub_path }, 0);
    defer t.allocator.free(path);
    const args: []const [:0]const u8 = &.{ "-ignored", "--", "-local-demo", path };
    try t.expectEqual(0, try run(t.io, t.allocator, &env, "token", args, &output.writer));
    message[1018] = ' ';
    @memcpy(message[1019..1024], output.written());
    try tmp.dir.writeFile(t.io, .{ .sub_path = "message", .data = &message });
    try t.expectEqual(1, try run(t.io, t.allocator, &env, "token", args, &output.writer));
    const long_key: [65:0]u8 = @splat('a');
    try t.expectEqual(1, try run(t.io, t.allocator, &env, "token", &.{&long_key}, &output.writer));
    try t.expectEqual(5, output.written().len);
}
