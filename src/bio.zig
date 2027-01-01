// Plan 9 libbio line operations over a caller-owned buffered reader.
const std = @import("std");
pub const buffer_size = 8192;

pub const Biobuf = struct {
    reader: *std.Io.Reader,
    line_len: usize = 0,

    /// Brdline includes the delimiter. An incomplete record is left in
    /// the reader for Bread, with its available length in line_len.
    pub fn rdline(b: *Biobuf, delim: u8) !?[]const u8 {
        const r = b.reader;
        const limit = @min(buffer_size, r.buffer.len);
        b.line_len = 0;
        while (true) {
            const data = r.buffered()[0..@min(limit, r.bufferedLen())];
            if (std.mem.findScalarPos(u8, data, b.line_len, delim)) |end| {
                b.line_len = end + 1;
                r.toss(b.line_len);
                return data[0..b.line_len];
            }
            b.line_len = data.len;
            // Stop immediately at capacity even if the pipe remains open.
            if (data.len == limit) return null;
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => return null,
                else => return err,
            };
        }
    }

    /// Brdstr returns an owned, NUL-terminated record, including a final
    /// unterminated record. Embedded zero bytes count towards line_len.
    pub fn rdstr(b: *Biobuf, a: std.mem.Allocator, delim: u8, strip: bool) !?[:0]u8 {
        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(a);
        while (true) {
            if (try b.rdline(delim)) |line| {
                try result.appendSlice(a, line[0 .. line.len - @as(usize, @intFromBool(strip))]);
                break;
            }
            if (b.line_len == 0) {
                if (result.items.len == 0) return null;
                break;
            }
            try result.appendSlice(a, b.reader.buffered()[0..b.line_len]);
            b.reader.toss(b.line_len);
            if (b.line_len < @min(buffer_size, b.reader.buffer.len)) break;
        }
        b.line_len = result.items.len;
        return try result.toOwnedSliceSentinel(a, 0);
    }
};

test "Brdline leaves full buffers and unterminated tails available to Bread" {
    const t = std.testing;
    const full: [buffer_size]u8 = @splat('x');
    var r = std.Io.Reader.fixed("a\n" ++ &full ++ "\nend");
    var b = Biobuf{ .reader = &r };
    try t.expectEqualStrings("a\n", (try b.rdline('\n')).?);
    try t.expectEqual(2, b.line_len);
    try t.expect(try b.rdline('\n') == null);
    try t.expectEqual(buffer_size, b.line_len);
    try t.expectEqualStrings(&full, try r.take(b.line_len));
    try t.expectEqualStrings("\n", (try b.rdline('\n')).?);
    try t.expect(try b.rdline('\n') == null);
    try t.expectEqual(3, b.line_len);
    try t.expectEqualStrings("end", try r.take(b.line_len));
}

test "Brdstr joins refills, strips optional delimiters and counts binary bytes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "abc\x00defg||last" });
    const f = try tmp.dir.openFile(t.io, "input", .{});
    defer f.close(t.io);
    var buf: [4]u8 = undefined;
    var input = f.readerStreaming(t.io, &buf);
    var b = Biobuf{ .reader = &input.interface };
    for ([_][]const u8{ "abc\x00defg|", "", "last" }, 0..) |want, i| {
        const got = (try b.rdstr(t.allocator, '|', i != 0)).?;
        defer t.allocator.free(got);
        try t.expectEqualStrings(want, got);
        try t.expectEqual(want.len, b.line_len);
    }
    try t.expect(try b.rdstr(t.allocator, '|', false) == null);
    try t.expectEqual(0, b.line_len);
}
