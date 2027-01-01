// The acme.dump format from src/cmd/acme/rows.c uses 12-byte fields
// followed by variable-length lines and unframed, rune-counted bodies.
const std = @import("std");
const Str = []const u8;
const dump = @This();
pub const max_columns = 10;

cwd: Str,
fonts: [2]Str,
columns: usize = 0,
starts: [max_columns]f64 = @splat(0),
remaining: Str,
crlf: bool = false,
headers: [max_columns + 1]?Str = @splat(null),

pub const Program = struct { dir: Str, command: Str };
pub const Record = struct {
    program: ?Program = null,
    column: usize,
    id: usize,
    window_id: usize,
    start: usize,
    end: usize,
    percent: f64,
    font: Str,
    tag: Str,
    body: ?Str,
    clone: bool,
};

fn rawLine(data: *Str) !Str {
    const end = std.mem.findScalar(u8, data.*, '\n') orelse return error.TruncatedDump;
    const s = data.*[0..end];
    data.* = data.*[end + 1 ..];
    return s;
}
fn line(data: *Str) !Str {
    return std.mem.trimEnd(u8, try rawLine(data), "\r");
}
fn position(s: Str) !f64 {
    const f = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " ")) catch return error.InvalidDump;
    if (!std.math.isFinite(f) or f < 0 or f >= 100) return error.InvalidDump;
    return f;
}
fn field(s: Str, n: usize) !usize {
    return std.fmt.parseInt(usize, std.mem.trim(u8, s[n * 12 ..][0..12], " "), 10) catch error.InvalidDump;
}
pub fn parse(data: Str) !dump {
    var rest = data;
    const cwd = try line(&rest);
    const main = try line(&rest);
    const alternate = try line(&rest);
    const columns = try line(&rest);
    var state = dump{ .cwd = cwd, .fonts = .{ main, alternate }, .remaining = rest, .crlf = data[cwd.len] == '\r' };
    var fields = std.mem.tokenizeScalar(u8, columns, ' ');
    while (fields.next()) |s| {
        if (state.columns == state.starts.len) return error.TooManyColumns;
        const f = try position(s);
        if (state.columns != 0 and f <= state.starts[state.columns - 1]) return error.InvalidDump;
        state.starts[state.columns] = f;
        state.columns += 1;
    }
    if (state.columns == 0) return error.InvalidDump;
    return state;
}
pub fn next(state: *dump) !?Record {
    while (state.remaining.len != 0) {
        const head = try line(&state.remaining);
        if (head.len == 0) return error.InvalidDump;
        switch (head[0]) {
            'w' => {
                if (head.len < 2 or head[1] != ' ') return error.InvalidDump;
                state.headers[0] = head[2..];
                continue;
            },
            'c' => {
                if (head.len < 13 or head[12] != ' ') return error.InvalidDump;
                const col = try field(head[1..], 0);
                if (col >= state.columns) return error.InvalidDump;
                state.headers[1 + col] = head[13..];
                continue;
            },
            'e' => {
                if (head.len < 61) return error.InvalidDump;
                _ = try line(&state.remaining); // ctl is ignored for programs
                // A trailing CR in a ctl dump argument is data unless
                // the dump itself uses CRLF line endings.
                const dir = if (state.crlf) try line(&state.remaining) else try rawLine(&state.remaining);
                const command = if (state.crlf) try line(&state.remaining) else try rawLine(&state.remaining);
                if (command.len == 0 or std.mem.findScalar(u8, command, 0) != null or std.mem.findScalar(u8, dir, 0) != null) return error.InvalidDump;
                return .{ .column = try field(head[1..], 0), .id = 0, .window_id = 0, .start = 0, .end = 0, .percent = 0, .font = "", .tag = "", .body = null, .clone = false, .program = .{ .dir = dir, .command = command } };
            },
            'x', 'F', 'f' => {},
            else => return error.InvalidDump,
        }
        const header = head[1..];
        const saved = head[0] == 'F';
        const width: usize = if (saved) 72 else 60;
        if (header.len < width) return error.InvalidDump;
        const column = try field(header, 0);
        if (column >= state.columns) return error.InvalidDump;
        const ctl = try line(&state.remaining);
        if (ctl.len < 60) return error.InvalidDump;
        var body: ?Str = null;
        if (saved) {
            const count = try field(header, 5);
            var end: usize = 0;
            for (0..count) |_| {
                const rune = @import("utf.zig").decode(state.remaining[end..]) orelse return error.TruncatedDump;
                end += rune.width;
            }
            body = state.remaining[0..end];
            state.remaining = state.remaining[end..];
        }
        return .{ .column = column, .id = try field(header, 1), .window_id = try field(ctl, 0), .start = try field(header, 2), .end = try field(header, 3), .percent = try position(header[48..60]), .font = header[width..], .tag = ctl[60..], .body = body, .clone = head[0] == 'x' };
    }
    return null;
}

test "Acme dump parser preserves execution records and rejects truncated rune counts" {
    const t = std.testing;
    const header = "/tmp\nmain\nalternate\n  0.0000000  50.0000000\n";
    var f = try parse(header ++ "w New\nc          0 Del\n" ++
        "e          0           0           0           0   0.0000000 \nctl\ndir\ncommand\n" ++
        "F          1           0           0           2   0.0000000           3 \n" ++
        "          1           4           3           0           1  Del | \nαβ");
    const program = (try f.next()).?.program.?;
    try t.expectEqualStrings("dir", program.dir);
    try t.expectEqualStrings("command", program.command);
    try t.expectError(error.TruncatedDump, f.next());
    try t.expectError(error.InvalidDump, parse("/tmp\nf\ng\nnan\n"));
}

test "Acme dump accepts CRLF program records" {
    var state = try parse("/tmp\r\nmain\r\nalternate\r\n  0.0000000\r\n" ++
        "e          0           0           0           0   0.0000000 \r\nctl\r\ndir\r\ncommand\r\n");
    const program = (try state.next()).?.program.?;
    try std.testing.expectEqualStrings("dir", program.dir);
    try std.testing.expectEqualStrings("command", program.command);
}
