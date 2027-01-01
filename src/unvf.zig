// upas/vf/unvf.c decodes a single attachment for validateattachment.
const std = @import("std");
const bio = @import("bio.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Encoding = enum { plain, base64, quoted };

fn hex(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

// The C caller runs decquoted on one physical line at a time. Even a
// soft break gets a final LF unless the last decoded byte is itself LF.
fn quoted(out: *Io.Writer, line: []u8) !void {
    var text = std.mem.trimEnd(u8, line, " \t\r\n");
    const soft = std.mem.endsWith(u8, text, "=");
    if (soft) text = text[0 .. text.len - 1];
    var n: usize = 0;
    while (text.len != 0) {
        const ch = text[0];
        if (ch == '=') {
            const high = if (text.len > 1) hex(text[1]) else 0;
            const low = if (text.len > 2) hex(text[2]) else 0;
            line[n] = (high << 4) | low;
            n += 1;
            text = text[@min(text.len, 3)..];
        } else {
            if (ch == '\t' or std.ascii.isPrint(ch)) {
                line[n] = ch;
                n += 1;
            }
            text = text[1..];
        }
    }
    try out.writeAll(line[0..n]);
    if (!soft or n == 0 or line[n - 1] != '\n') try out.writeByte('\n');
}

fn decode(input: *bio.Biobuf, a: Alloc, out: *Io.Writer) !void {
    const prefix = "Content-Transfer-Encoding: ";
    var encoding: Encoding = .plain;
    while (try input.rdstr(a, '\n', true)) |raw| {
        defer a.free(raw);
        const header = std.mem.sliceTo(raw, 0);
        if (header.len == 0) break;
        if (!std.ascii.startsWithIgnoreCase(header, prefix)) continue;
        const value = header[prefix.len..];
        encoding = if (std.mem.eql(u8, value, "base64")) .base64 else if (std.mem.eql(u8, value, "quoted-printable")) .quoted else .plain;
    }
    while (try input.rdstr(a, '\n', false)) |raw| {
        defer a.free(raw);
        const line = std.mem.sliceTo(raw, 0);
        if (encoding != .plain and std.mem.startsWith(u8, line, "--")) break;
        switch (encoding) {
            .plain => try out.writeAll(line),
            .base64 => try out.writeAll(line[0..@import("encoding.zig").dec64(line, line)]),
            .quoted => try quoted(out, line),
        }
    }
}

pub fn run(io: Io, a: Alloc, out: *Io.Writer) !u8 {
    var input: bio.Input = undefined;
    input.init(io, .stdin());
    defer input.term();
    try decode(&input.bio, a, out);
    return 0;
}

test "unvf treats headers and boundaries differently for plain and encoded parts" {
    const t = std.testing;
    const transfer = "Content-Transfer-Encoding: ";
    for ([_]struct { []const u8, []const u8 }{
        .{ "Subject: no body\n", "" },
        .{ "\nplain\x00hidden\n--end\nlast", "plain--end\nlast" },
        .{ transfer ++ "base64\n" ++ transfer ++ "BASE64\n\nQQ==\n--x\n", "QQ==\n--x\n" },
        .{ "content-transfer-encoding: base64\n\nAAEC\nZg\n--x\nQQ==", "\x00\x01\x02f" },
        .{ transfer ++ "quoted-printable\n\nA=3D= \r\nB=0a=\n=0A\n=F", "A=\nB\n\n\n\xf0\n" },
    }) |case| {
        var input = Io.Reader.fixed(case[0]);
        var b = bio.Biobuf{ .reader = &input };
        var out = Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try decode(&b, t.allocator, &out.writer);
        try t.expectEqualStrings(case[1], out.written());
    }
}
