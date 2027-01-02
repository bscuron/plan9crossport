// Archive member timestamps for mk. See LICENSE.mk.
const std = @import("std");
const ar = @import("ar.zig");
const Io = std.Io;
const Str = []const u8;

pub const Member = struct {
    path: Str,
    name: Str,

    pub fn parse(target: Str) ?Member {
        const pair = std.mem.cutScalar(u8, target, '(') orelse return null;
        return .{ .path = pair[0], .name = std.mem.sliceTo(pair[1], ')') };
    }

    pub fn scan(member: Member, io: Io, touch: bool) !i64 {
        const dir = Io.Dir.cwd();
        const file = dir.openFile(io, member.path, .{ .mode = if (touch) .read_write else .read_only }) catch |err| {
            if (!touch or err != error.FileNotFound) return err;
            const created = try dir.createFile(io, member.path, .{ .exclusive = true });
            defer created.close(io);
            try created.writePositionalAll(io, ar.ARMAG, 0);
            return 0;
        };
        defer file.close(io);
        var magic: [ar.SARMAG]u8 = undefined;
        if (try file.readPositionalAll(io, &magic, 0) != magic.len or !std.mem.eql(u8, &magic, ar.ARMAG))
            return error.InvalidArchive;
        const end = (try file.stat(io)).size;
        var pos: u64 = magic.len;
        var strings: u64 = 0;
        var length: u64 = 0;
        var stamp: i64 = 0;
        while (pos < end) {
            var h: ar.Header = undefined;
            if (try file.readPositionalAll(io, std.mem.asBytes(&h), pos) != ar.SAR_HDR) break;
            const size = h.length() catch break;
            const body = pos + ar.SAR_HDR;
            if (size > end - body) break;
            pos = body + size + (size & 1);
            const raw = std.mem.trimEnd(u8, &h.name, " ");
            // atouch compares the literal fixed-width name, even for GNU archives.
            if (touch) {
                if (!std.mem.eql(u8, raw, member.name)) continue;
                @memset(&h.date, ' ');
                _ = try std.fmt.bufPrint(&h.date, "{d}", .{Io.Timestamp.now(io, .real).toSeconds()});
                try file.writePositionalAll(io, &h.date, body - ar.SAR_HDR + ar.SARNAME);
                return 0;
            }
            var buf: [1024]u8 = undefined;
            var name = raw;
            if (std.mem.startsWith(u8, raw, "#1/")) {
                const n = std.fmt.parseInt(usize, raw[3..], 10) catch continue;
                if (n >= buf.len or n > size) continue;
                if (try file.readPositionalAll(io, buf[0..n], body) != n) break;
                name = std.mem.sliceTo(buf[0..n], 0);
            } else if (std.mem.eql(u8, raw, "//")) {
                // Keep only the location of the GNU string table.
                if (std.mem.trim(u8, std.mem.asBytes(&h)[ar.SARNAME..@offsetOf(ar.Header, "size")], " ").len != 0) continue;
                strings = body;
                length = size;
                continue;
            } else if (strings != 0 and raw.len > 1 and raw[0] == '/') {
                const offset = std.fmt.parseInt(u64, raw[1..], 10) catch continue;
                if (offset >= length) continue;
                const n = try file.readPositionalAll(io, buf[0..@min(buf.len, length - offset)], strings + offset);
                name = std.mem.sliceTo(std.mem.sliceTo(buf[0..n], 0), '/');
                if (name.len == buf.len) continue;
            } else if (std.mem.endsWith(u8, raw, "/")) name = raw[0 .. raw.len - 1];
            if (std.mem.eql(u8, name, member.name)) {
                stamp = @import("strtol.zig").atol(&h.date);
                if (stamp == 0) stamp = 1;
            }
        }
        return stamp;
    }
};
