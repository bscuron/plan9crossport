//! Little-endian catalogue records. Angular storage is milliarcseconds.
const std = @import("std");
const tables = @import("tables.zig");
const Str = []const u8;
const Writer = std.Io.Writer;
pub const Kind = enum { planet, sao, ngc, abell, patch };
pub const greeks = [_]Str{ "", "α", "β", "γ", "δ", "ε", "ζ", "η", "θ", "ι", "κ", "λ", "μ", "ν", "ξ", "ο", "π", "ρ", "σ", "τ", "υ", "φ", "χ", "ψ", "ω" };
const short = [_]Str{ "Gx", "Pl", "OC", "Gb", "Nb", "C+N", "Ast", "Kt", "***", "D*", "*", "?", "-", " ", "PD" };
const long = [_]Str{ "galaxy", "planetary", "opencluster", "globularcluster", "nebula", "nebularcluster", "asterism", "knot", "triple", "double", "single", "uncertain", "nonexistent", "unknown", "platedefect" };
pub fn typeIndex(s: Str) ?u8 {
    for (short, long, 11..) |a, b, n| if (std.ascii.eqlIgnoreCase(a, s) or std.mem.eql(u8, b, s)) return @intCast(n);
    return null;
}
fn ngcType(n: u8) Str {
    return if (n >= 11 and n < 26) short[n - 11] else "?";
}
pub fn read(comptime T: type, data: Str, pos: usize) T {
    return std.mem.readInt(T, data[pos..][0..@sizeOf(T)], .little);
}
pub fn real(n: anytype) f64 {
    return @floatFromInt(n);
}
fn z(s: Str) Str {
    return std.mem.sliceTo(s, 0);
}
pub fn angle(out: *Writer, degrees: f64, hours: bool, precise: bool, radius: bool) !void {
    const total: usize = @intFromFloat(@round(@abs(degrees) / (if (hours) @as(f64, 15) else 1) * (if (precise) @as(f64, 36000) else 600)));
    const h = total / (if (precise) @as(usize, 36000) else 600);
    if (hours) try out.print("{d}h", .{h}) else if (radius) {
        if (h != 0) try out.print("{d}°", .{h});
    } else try out.print("{s}{d}°", .{ if (degrees < 0) "-" else "+", h });
    if (precise) {
        try out.print("{d:0>2}{s}{d:0>2}.{d}{s}", .{ total / 600 % 60, if (hours) "m" else "'", total / 10 % 60, total % 10, if (hours) "s" else "\"" });
    } else try out.print("{d:0>2}.{d}{s}", .{ total / 10 % 60, total % 10, if (hours) "m" else "'" });
}
pub fn parseAngle(input: Str) f64 {
    const hours = std.mem.findScalar(u8, input, 'h') != null;
    var parts = std.mem.tokenizeAny(u8, input, "+-hms°'\"");
    var value: f64 = 0;
    var scale: f64 = if (hours) 15 else 1;
    while (parts.next()) |token| {
        const n = std.fmt.parseFloat(f64, token) catch break;
        if (@abs(n) > 1e6) return 0;
        value += n * scale;
        scale /= 60;
    }
    return if (std.mem.startsWith(u8, input, "-")) -value else value;
}
pub fn patch(ra: f64, dec: f64) ?usize {
    if (!(ra >= 0 and ra < 360 and @abs(dec) < 90)) return null;
    const deg: usize = @intFromFloat(@abs(dec));
    const width: usize = switch (deg) {
        0...59 => 1,
        60...69 => 2,
        70...79 => 3,
        80...84 => 6,
        85, 86 => 12,
        87 => 15,
        88 => 30,
        else => 360,
    };
    const lon: usize = if (deg == 89) 180 else @as(usize, @intFromFloat(ra)) / width * width;
    return lon * 256 + (if (dec <= -1) 89 - deg else 90 + deg);
}
pub fn keyRecord(key: u32) Record {
    const kind: Kind = switch (key & 63) {
        2 => .sao,
        10 => .abell,
        else => .ngc,
    };
    return .{ .kind = kind, .index = if (kind == .ngc) key >> 16 else key >> 8 };
}
fn prose(out: *Writer, desc: Str) !void {
    try out.writeByte('\t');
    var s = desc;
    var space = false;
    while (s.len != 0) {
        if (s[0] == ' ') {
            if (!space) try out.writeByte(' ');
            space = true;
            s = s[1..];
            continue;
        }
        space = false;
        var best: usize = 0;
        var replacement: Str = "";
        for (tables.descriptions) |entry| {
            if (entry[0].len > best and std.mem.startsWith(u8, s, entry[0])) {
                best = entry[0].len;
                replacement = entry[1];
            }
        }
        if (best != 0) {
            try out.writeAll(replacement);
            s = s[best..];
        } else if (s[0] == '*') {
            const n = if (std.mem.startsWith(u8, s, "***")) @as(usize, 3) else if (std.mem.startsWith(u8, s, "**")) @as(usize, 2) else 1;
            s = s[n..];
            if (n == 1 and s.len > 0 and std.ascii.isDigit(s[0])) {
                const end = std.mem.findNone(u8, s, "0123456789.-") orelse s.len;
                try out.print("{s}m star{s}", .{ s[0..end], if (std.mem.findScalar(u8, s[0..end], '-') != null) "s" else "" });
                s = s[end..];
            } else try out.writeAll(switch (n) {
                3 => "triple star",
                2 => "double star",
                else => "star",
            });
        } else {
            try out.writeByte(if (s[0] == ',') ';' else s[0]);
            s = s[1..];
            continue;
        }
        if (s.len > 0 and s[0] == ',') {
            try out.writeByte(';');
            s = s[1..];
        } else {
            try out.writeByte(' ');
            space = true;
        }
    }
    try out.print(" [{s}]\n", .{desc});
}
fn constellation(n: usize) Str {
    return if (n < tables.constel.len) tables.constel[n] else "?";
}
pub const Record = struct {
    kind: Kind,
    index: usize,
    name: Str = "",
    data: Str = "",
    ra: f64 = 0,
    dec: f64 = 0,
    az: f64 = 0,
    alt: f64 = 0,
    semi: f64 = 0,
    phase: f64 = 0,
    mag: i32 = 0,
    pub fn decode(kind: Kind, index: usize, db: Str) !Record {
        const width: usize = switch (kind) {
            .ngc => 76,
            .sao => 36,
            .abell => 32,
            else => unreachable,
        };
        if (index == 0 or index > db.len / width) return error.InvalidRecord;
        const d = db[(index - 1) * width ..][0..width];
        return .{ .kind = kind, .index = index, .data = d, .ra = real(read(i32, d, 0)) / 3600000, .dec = real(read(i32, d, 4)) / 3600000, .mag = read(i16, d, 16) };
    }
    fn coords(r: Record, out: *Writer, precise: bool) !void {
        try angle(out, r.ra, true, precise, false);
        try out.writeByte(' ');
        try angle(out, r.dec, false, precise, false);
    }
    pub fn id(r: Record, out: *Writer, padded: bool) !void {
        const n = if (r.kind == .ngc and r.index > 7840) r.index - 7840 else r.index;
        const prefix: Str = switch (r.kind) {
            .ngc => if (r.index > 7840) "IC" else "NGC",
            .abell => "Abell",
            .sao => "SAO",
            else => "",
        };
        try out.writeAll(prefix);
        if (padded) try out.print("{d:>[1]}", .{ n, if (r.kind == .sao) @as(usize, 6) else 4 }) else try out.print("{d}", .{n});
    }
    pub fn print(r: Record, out: *Writer) !void {
        const d = r.data;
        if (r.kind == .planet) {
            try out.print("{s}\t", .{r.name});
            try r.coords(out, true);
            try out.print(" {d:.2}° {d:.2}° ", .{ r.az, r.alt });
            try angle(out, r.semi / 3600, false, true, true);
            if (r.index < 2) try out.print(" {d}", .{r.phase});
            try out.writeByte('\n');
            return;
        }
        if (r.kind == .patch) {
            const ra = r.index >> 8;
            const lat = r.index & 255;
            if (ra > 360 or lat > 179) return error.InvalidRecord;
            try out.print("{d}h{d}m ", .{ ra / 15, ra % 15 * 4 });
            if (lat < 89) try out.print("-{d}", .{89 - lat}) else try out.print("{d}", .{lat -| 90});
            if (d.len != 0) {
                try out.writeAll("°");
                for (d[0..4]) |n| {
                    if (n == 0) break;
                    try out.print(" {s}", .{constellation(n)});
                }
                var i: usize = 4;
                while (i + 4 <= d.len) : (i += 4) {
                    const key = read(u32, d, i);
                    const child = keyRecord(key);
                    try out.writeByte(' ');
                    try child.id(out, false);
                    if (child.kind == .ngc) try out.print("({s})", .{ngcType(@intCast(key & 63))});
                }
            }
            try out.writeByte('\n');
            return;
        }
        try r.id(out, d.len != 0);
        if (d.len == 0) {
            if (r.name.len != 0) try out.print(" \"{s}\"", .{r.name});
            try out.writeByte('\n');
            return;
        }
        switch (r.kind) {
            .ngc => {
                try out.print(" {s} ", .{ngcType(d[21])});
                if (r.mag == 32767) try out.writeAll("----") else try out.print("{d:.1}{c}", .{ real(r.mag) / 10, d[22] });
                try out.writeByte('\t');
                try r.coords(out, false);
                try out.print("\t{c}{d:.1}'\n", .{ d[20], real(read(i32, d, 12)) / 60000 });
                try prose(out, z(d[24..]));
            },
            .sao => {
                try out.writeAll("  ");
                for ([_]i32{ r.mag, read(i16, d, 18) }, 0..) |v, i| {
                    if (i != 0) try out.writeByte(',');
                    if (v == 32767) try out.writeAll("---") else try out.print("{d:.1}", .{real(v) / 10});
                }
                try out.writeAll("  ");
                try r.coords(out, true);
                try out.print("  {d:.4}s {d:.3}\"  {s} {c} {s} {d} {d}", .{ real(read(i32, d, 8)) / 15000, real(read(i32, d, 12)) / 1000, z(d[20..23]), d[23], z(d[24..26]), read(u32, d, 28), d[26] });
                if (d[32] != 0) {
                    try out.writeAll(" \"");
                    if (d[32] >= 101 and d[32] <= 124) {
                        try out.writeAll(greeks[d[32] - 100]);
                        if (d[33] != 0) try out.print("{d}", .{d[33]});
                    } else try out.print(" {d}", .{d[32]});
                    try out.print(" {s}\"", .{constellation(d[34])});
                }
                try out.writeByte('\n');
            },
            .abell => {
                const distances = [_]Str{ "unknown", "13.3-14.0", "14.1-14.8", "14.9-15.6", "15.7-16.4", "16.5-17.2", "17.3-18.0", ">18.0" };
                const groups = [_]Str{ "30-40", "50-79", "80-129", "130-199", "200-299", ">=300" };
                try out.print("  {d:.1} {d:.2}° {d}Mpc\t", .{ real(r.mag) / 10, real(read(i32, d, 20)) / 3600000, read(u16, d, 26) });
                try r.coords(out, false);
                try out.print("\t{d:.2} {d:.2}\n\tdist grp: {s}  rich grp: {s}  {d} galaxies/°²\n", .{ real(read(i32, d, 8)) / 3600000, real(read(i32, d, 12)) / 3600000, if (d[28] < distances.len) distances[d[28]] else "unknown", if (d[29] < groups.len) groups[d[29]] else "unknown", read(u16, d, 24) });
            },
            else => unreachable,
        }
    }
};
test "catalogue patch widths and binary records" {
    try std.testing.expectEqual(180 * 256 + 179, patch(10, 89).?);
    try std.testing.expectEqual(188 * 256 + 73, patch(parseAngle("12h34m"), -16).?);
    var data: [76]u8 = @splat(0);
    std.mem.writeInt(i32, data[0..4], 54000000, .little);
    std.mem.writeInt(i32, data[4..8], -3600000, .little);
    std.mem.writeInt(i16, data[16..18], 125, .little);
    @memcpy(data[20..23], " \x0bp");
    @memcpy(data[24..27], "vF,");
    const obj = try Record.decode(.ngc, 1, &data);
    var buf: [512]u8 = undefined;
    var out = Writer.fixed(&buf);
    try obj.print(&out);
    try std.testing.expectEqualStrings("NGC   1 Gx 12.5p\t1h00.0m -1°00.0'\t 0.0'\n\tvery faint; [vF,]\n", out.buffered());
    try std.testing.expectError(error.InvalidRecord, Record.decode(.ngc, 2, &data));
}
