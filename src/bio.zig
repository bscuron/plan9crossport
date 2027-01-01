// Plan 9 libbio operations over caller-owned readers and files.
const std = @import("std");
pub const buffer_size = 8192;

const Io = std.Io;
pub const Whence = enum { start, current, end };

fn target(file: Io.File, io: Io, pos: u64, delta: i64, base: Whence) !u64 {
    const origin: u64 = switch (base) {
        .start => 0,
        .current => pos,
        .end => (try file.stat(io)).size,
    };
    const dest = @as(i128, origin) + delta;
    if (dest < 0 or dest > std.math.maxInt(i64)) return error.InvalidOffset;
    return @intCast(dest);
}

/// File-backed Binit and Bopen. The reader and its buffer must stay at the
/// same address from initialization until term.
pub const Input = struct {
    file_reader: Io.File.Reader,
    buffer: [buffer_size]u8,
    bio: Biobuf,
    owned: bool,

    pub fn init(self: *Input, io: Io, file: Io.File) void {
        self.file_reader = file.readerStreaming(io, &self.buffer);
        self.bio = .{ .reader = &self.file_reader.interface };
        self.owned = false;
    }

    pub fn open(self: *Input, io: Io, dir: Io.Dir, path: []const u8) !void {
        self.init(io, try dir.openFile(io, path, .{}));
        self.owned = true;
    }

    pub fn offset(self: *const Input) u64 {
        return self.file_reader.logicalPos();
    }

    pub fn seek(self: *Input, delta: i64, base: Whence) !u64 {
        const r = &self.file_reader;
        const pos = try target(r.file, r.io, self.offset(), delta, base);
        const start = r.pos - r.interface.end;
        // Bseek can reposition in the current buffer even on a pipe.
        if (base != .end and pos >= start and pos <= r.pos) {
            r.interface.seek = @intCast(pos - start);
        } else {
            try r.io.vtable.fileSeekTo(r.io.userdata, r.file, pos);
            r.interface.seek = 0;
            r.interface.end = 0;
            r.pos = pos;
        }
        self.bio.rune_size = 0;
        return pos;
    }

    pub fn term(self: *Input) void {
        if (self.owned) self.file_reader.file.close(self.file_reader.io);
        self.* = undefined;
    }
};

pub const Biobuf = struct {
    reader: *std.Io.Reader,
    line_len: usize = 0,
    rune_size: usize = 0,

    pub fn read(b: *Biobuf, dest: []u8) !usize {
        return b.reader.readSliceShort(dest);
    }

    pub fn buffered(b: *const Biobuf) usize {
        return b.reader.bufferedLen();
    }

    pub fn flush(b: *Biobuf) void {
        b.reader.tossBuffered();
        b.rune_size = 0;
    }

    pub fn getc(b: *Biobuf) !?u8 {
        return b.reader.takeByte() catch |err| switch (err) {
            error.EndOfStream => null,
            else => return err,
        };
    }

    /// Rewind within the bytes retained by the underlying reader.
    pub fn ungetc(b: *Biobuf) !void {
        if (b.reader.seek == 0) return error.NoHistory;
        b.reader.seek -= 1;
    }

    /// Like Bgetrune, wait for fullrune even for a malformed lead byte.
    /// An incomplete final sequence is consumed without yielding a rune.
    pub fn getrune(b: *Biobuf) !?u21 {
        const utf = @import("utf.zig");
        const r = b.reader;
        b.rune_size = 0;
        const lead = r.peekByte() catch |err| if (err == error.EndOfStream) return null else return err;
        const n = utf.required(lead);
        while (r.bufferedLen() < n) {
            if (r.bufferedLen() == r.buffer.len) {
                if (r.vtable.rebase != std.Io.Reader.ending.vtable.rebase) return error.BufferTooSmall;
                r.toss(r.bufferedLen());
                return null;
            }
            r.fillMore() catch |err| switch (err) {
                error.EndOfStream => {
                    r.toss(r.bufferedLen());
                    return null;
                },
                else => return err,
            };
        }
        const rune = utf.decode(r.buffered()).?;
        b.rune_size = rune.width;
        r.toss(rune.width);
        return rune.value;
    }

    pub fn ungetrune(b: *Biobuf) !void {
        if (b.reader.seek < b.rune_size) return error.NoHistory;
        b.reader.seek -= b.rune_size;
        b.rune_size = 0;
    }

    /// Bgetd only succeeds if the number is followed by a terminator.
    /// Leave that byte for the next read, as Bgetd does with Bungetc.
    pub fn getd(b: *Biobuf) !?f64 {
        const n = try @import("charstod.zig").read(b.reader);
        if (b.reader.bufferedLen() == 0) return null;
        return n;
    }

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

/// Use open for an owned file or initialize io and file to borrow one. Like Bwrite,
/// writing exactly one buffer does not flush until a further byte arrives.
pub const Writer = struct {
    io: std.Io,
    file: std.Io.File,
    buffer: [buffer_size]u8 = undefined,
    used: usize = 0,
    committed: u64 = 0,
    active: bool = true,
    owned: bool = false,

    pub fn open(io: Io, dir: Io.Dir, path: []const u8) !Writer {
        return .{ .io = io, .file = try dir.createFile(io, path, .{}), .owned = true };
    }

    pub fn term(w: *Writer) !void {
        defer {
            if (w.owned) w.file.close(w.io);
            w.* = undefined;
        }
        try w.flush();
    }

    pub fn seek(w: *Writer, delta: i64, base: Whence) !u64 {
        try w.flush();
        const pos = try target(w.file, w.io, w.committed, delta, base);
        try w.io.vtable.fileSeekTo(w.io.userdata, w.file, pos);
        w.committed = pos;
        return pos;
    }

    pub fn buffered(w: *const Writer) usize {
        return if (w.active) w.used else 0;
    }

    pub fn offset(w: *const Writer) ?u64 {
        return if (w.active) w.committed + w.used else null;
    }

    pub fn flush(w: *Writer) !void {
        if (!w.active) return error.Inactive;
        if (w.used == 0) return;
        errdefer w.active = false;
        const n = try w.file.writeStreaming(w.io, &.{}, &.{w.buffer[0..w.used]}, 1);
        if (n != w.used) return error.ShortWrite;
        w.committed += n;
        w.used = 0;
    }

    pub fn write(w: *Writer, data: []const u8) !void {
        if (!w.active) return error.Inactive;
        var remaining = data;
        while (remaining.len > 0) {
            if (w.used == w.buffer.len) try w.flush();
            const n = @min(w.buffer.len - w.used, remaining.len);
            @memmove(w.buffer[w.used..][0..n], remaining[0..n]);
            w.used += n;
            remaining = remaining[n..];
        }
    }

    /// Bprint and Bvprint take a typed argument slice in place of C varargs.
    pub fn print(w: *Writer, format: []const u8, args: []const @import("format.zig").Arg) !usize {
        if (!w.active) return error.Inactive;
        const start = w.offset().?;
        var adapter = FormatWriter{ .bio = w, .out = .{ .vtable = &.{ .drain = FormatWriter.drain }, .buffer = &w.buffer, .end = w.used } };
        defer w.used = adapter.out.end;
        try @import("format.zig").fmtprint(&adapter.out, format, args);
        return @intCast(w.committed + adapter.out.end - start);
    }
    pub const vprint = print;

    const FormatWriter = struct {
        bio: *Writer,
        out: Io.Writer,

        fn drain(out: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const adapter: *FormatWriter = @fieldParentPtr("out", out);
            const w = adapter.bio;
            var written: usize = 0;
            for (data, 0..) |chunk, i| {
                const times = if (i == data.len - 1) splat else 1;
                for (0..times) |_| {
                    var n = @min(chunk.len, out.buffer.len - out.end);
                    // A formatted rune is emitted as one unit. Bwrite, by
                    // contrast, may split a multibyte sequence at the edge.
                    while (n > 0 and n < chunk.len and chunk[n] & 0xc0 == 0x80) n -= 1;
                    if (n == 0 and out.end == 0) n = @min(chunk.len, out.buffer.len);
                    @memcpy(out.buffer[out.end..][0..n], chunk[0..n]);
                    out.end += n;
                    written += n;
                    if (n < chunk.len) {
                        w.used = out.end;
                        w.flush() catch return error.WriteFailed;
                        out.end = 0;
                        return written;
                    }
                }
            }
            return written;
        }
    };

    pub fn putc(w: *Writer, c: u8) !void {
        try w.write(&.{c});
    }

    pub fn putrune(w: *Writer, rune: u32) !usize {
        const utf = @import("utf.zig");
        var buf: [utf.UTFmax]u8 = undefined;
        const n = utf.runetochar(&buf, rune);
        try w.write(buf[0..n]);
        return n;
    }
};

test "Bgetd pushes back a terminator and rejects a number ending at EOF" {
    var r = std.Io.Reader.fixed(" -2.5e1:42");
    var b = Biobuf{ .reader = &r };
    try std.testing.expectEqual(-25.0, (try b.getd()).?);
    try std.testing.expectEqual(':', try r.takeByte());
    try std.testing.expect(try b.getd() == null);
}

test "Bwrite flush boundary and Bputrune across buffers" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "bytes", .{ .read = true });
    defer file.close(t.io);
    var w = Writer{ .io = t.io, .file = file };
    const full: [buffer_size]u8 = @splat('x');
    try w.write(&full);
    try t.expectEqual(buffer_size, w.buffered());
    try t.expectEqual(0, (try file.stat(t.io)).size);
    try w.putc('!');
    try t.expectEqual(1, w.buffered());
    try w.write(full[2..]);
    try t.expectEqual(4, try w.putrune('🐈'));
    try t.expectEqual(3, w.buffered());
    try t.expectEqual(2 * buffer_size + 3, w.offset().?);
    try t.expectEqual(2 * buffer_size, (try file.stat(t.io)).size);
    try w.flush();
    try t.expectEqual(0, w.buffered());
    var data: [2 * buffer_size + 3]u8 = undefined;
    try t.expectEqual(data.len, try file.readPositionalAll(t.io, &data, 0));
    try t.expectEqualStrings(&full ++ "!" ++ full[2..] ++ "🐈", &data);
}

test "Bgetrune handles lookahead, pushback and incomplete input" {
    const t = std.testing;
    var r = std.Io.Reader.fixed("A界\x80B\xf0\x90");
    var b = Biobuf{ .reader = &r };
    try t.expectEqual('A', (try b.getc()).?);
    try b.ungetc();
    try t.expectEqual('A', (try b.getrune()).?);
    try t.expectEqual('界', (try b.getrune()).?);
    try b.ungetrune();
    try t.expectEqual('界', (try b.getrune()).?);
    try t.expectEqual(0xfffd, (try b.getrune()).?);
    try t.expectEqual('B', (try b.getc()).?);
    try t.expect(try b.getrune() == null);
    try t.expect(try b.getc() == null);
    r = std.Io.Reader.fixed("\xf0");
    try t.expect(try b.getrune() == null);
    try t.expectEqual(0, r.bufferedLen());
}

test "file-backed Bio seeks, owns open files and borrows initialized files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        var w = try Writer.open(t.io, tmp.dir, "file");
        try w.write("abcdef\n");
        try t.expectEqual(2, try w.seek(-5, .current));
        try w.write("CD");
        try t.expectEqual(7, try w.seek(0, .end));
        try w.write("tail");
        try w.term();
    }
    var input: Input = undefined;
    try input.open(t.io, tmp.dir, "file");
    defer input.term();
    try t.expectEqualStrings("abCDef\n", (try input.bio.rdline('\n')).?);
    try t.expectEqual(7, input.offset());
    try t.expectEqual(2, try input.seek(-5, .current));
    try t.expectEqual('C', (try input.bio.getc()).?);
    try t.expectEqual(0, try input.seek(0, .start));
    try t.expectError(error.InvalidOffset, input.seek(-1, .current));
    try t.expectEqual(7, try input.seek(-4, .end));
    var bytes: [8]u8 = undefined;
    try t.expectEqual(4, try input.bio.read(&bytes));
    try t.expectEqualStrings("tail", bytes[0..4]);
    try t.expectEqual(0, input.bio.buffered());
    try t.expectEqual(0, try input.seek(0, .start));
    try t.expectEqual('a', (try input.bio.getc()).?);
    input.bio.flush();
    try t.expectEqual(11, input.offset());
    const file = try tmp.dir.openFile(t.io, "file", .{});
    defer file.close(t.io);
    var borrowed: Input = undefined;
    borrowed.init(t.io, file);
    borrowed.term();
    try t.expectEqual(11, (try file.stat(t.io)).size);
}

test "Bprint returns formatted bytes and flushes before an incomplete rune" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "output", .{ .read = true });
    defer file.close(t.io);
    var w = Writer{ .io = t.io, .file = file };
    const fill: [buffer_size - 1]u8 = @splat('x');
    try w.write(&fill);
    try t.expectEqual(7, try w.print("%s:%04d", &.{ .{ .str = "λ" }, .{ .int = 42 } }));
    try t.expectEqual(7, w.buffered());
    try t.expectEqual(fill.len, (try file.stat(t.io)).size);
    const large: [2 * buffer_size]u8 = @splat('z');
    try t.expectEqual(large.len, try w.vprint("%s", &.{.{ .str = &large }}));
    try t.expectEqual(7, w.buffered());
    try w.flush();
    var check: [7]u8 = undefined;
    try t.expectEqual(7, try file.readPositionalAll(t.io, &check, fill.len));
    try t.expectEqualStrings("λ:0042", &check);
}
