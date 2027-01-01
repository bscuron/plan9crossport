// Plan 9 libbio operations over caller-owned readers and files.
const std = @import("std");
pub const buffer_size = 8192;
pub const unget_size = 4;

const Io = std.Io;
const fmt = @import("format.zig");
pub const Whence = enum { start, current, end };

fn target(file: Io.File, io: Io, pos: u64, delta: i64, base: Whence) !u64 {
    const origin: u64 = switch (base) {
        .start => 0,
        .current => pos,
        // A borrowed Windows writer can query length without the read
        // attributes permission required for a complete file stat.
        .end => try file.length(io),
    };
    const dest = @as(i128, origin) + delta;
    if (dest < 0 or dest > std.math.maxInt(i64)) return error.InvalidOffset;
    return @intCast(dest);
}

/// File-backed Binit and Bopen. The reader and its buffer must stay at the
/// same address from initialization until term.
pub const Input = struct {
    file_reader: Io.File.Reader,
    buffer: [unget_size + buffer_size]u8,
    bio: Biobuf,
    owned: bool,

    pub fn init(self: *Input, io: Io, file: Io.File) void {
        self.inits(io, file, &self.buffer) catch unreachable;
    }

    /// Binits reserves the first Bungetsize bytes, including when the
    /// supplied area is larger than the default Bsize.
    pub fn inits(self: *Input, io: Io, file: Io.File, storage: []u8) !void {
        if (storage.len <= unget_size) return error.BufferTooSmall;
        const data = storage[unget_size..];
        self.file_reader = file.readerStreaming(io, data);
        self.bio = .{ .reader = &self.file_reader.interface, .storage = storage };
        self.owned = false;
    }

    pub fn open(self: *Input, io: Io, dir: Io.Dir, path: []const u8) !void {
        self.fdopen(io, try dir.openFile(io, path, .{}));
    }

    /// Like Bfdopen, take ownership of an already open file.
    pub fn fdopen(self: *Input, io: Io, file: Io.File) void {
        self.init(io, file);
        self.owned = true;
    }

    pub fn fildes(self: *const Input) Io.File.Handle {
        return self.file_reader.file.handle;
    }

    pub fn offset(self: *const Input) u64 {
        return self.file_reader.logicalPos();
    }

    pub fn seek(self: *Input, delta: i64, base: Whence) !u64 {
        const r = &self.file_reader;
        const pos = try target(r.file, r.io, self.offset(), delta, base);
        const start = r.pos - r.interface.end;
        // Bseek can reposition in the current block even on a pipe.
        // Bytes retained before it for Bungetc are outside that block.
        const history = r.interface.buffer.len - self.bio.capacity();
        if (base != .end and pos >= start + history and pos <= r.pos) {
            r.interface.seek = @intCast(pos - start);
        } else {
            try r.io.vtable.fileSeekTo(r.io.userdata, r.file, pos);
            r.interface.buffer = self.bio.storage.?[unget_size..];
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
    storage: ?[]u8 = null,
    line_len: usize = 0,
    rune_size: usize = 0,

    fn capacity(b: *const Biobuf) usize {
        if (b.storage) |area| return area.len - unget_size;
        return @min(buffer_size, b.reader.buffer.len);
    }

    // Bread and Brdline read into the ordinary data area. Keep any
    // pushed-back bytes until they fit there, then drop the prefix.
    fn prepareBlock(b: *Biobuf) void {
        const area = b.storage orelse return;
        const r = b.reader;
        const data = area[unget_size..];
        if (r.bufferedLen() > data.len) return;
        const n = r.bufferedLen();
        @memmove(data[0..n], r.buffered());
        r.buffer = data;
        r.seek = 0;
        r.end = n;
    }

    pub fn read(b: *Biobuf, dest: []u8) !usize {
        const r = b.reader;
        if (r.buffer.len == 0) return r.readSliceShort(dest);
        // Bread always refills a whole block before copying to the
        // destination. A direct read would change Bbuffered and Bseek.
        var copied: usize = 0;
        while (copied < dest.len) {
            if (r.bufferedLen() == 0) b.prepareBlock();
            const bytes = r.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            const n = @min(dest.len - copied, bytes.len);
            @memmove(dest[copied..][0..n], bytes[0..n]);
            r.toss(n);
            copied += n;
        }
        return copied;
    }

    pub fn buffered(b: *const Biobuf) usize {
        return b.reader.bufferedLen();
    }

    pub fn flush(b: *Biobuf) void {
        b.reader.tossBuffered();
        b.prepareBlock();
        b.rune_size = 0;
    }

    pub fn getc(b: *Biobuf) !?u8 {
        const r = b.reader;
        if (b.storage) |area| {
            if (r.bufferedLen() == 0) {
                // Bgetc retains up to four already-read bytes before
                // the next full block, even on a short final read.
                const keep = @min(unget_size, r.seek);
                const block = area[unget_size - keep ..];
                @memmove(block[0..keep], r.buffer[r.seek - keep .. r.seek]);
                // A File.Reader fills its entire slice when empty.
                // Expose the history only after that read completes.
                r.buffer = area[unget_size..];
                r.seek = 0;
                r.end = 0;
                defer {
                    r.buffer = block;
                    r.seek += keep;
                    r.end += keep;
                }
                r.fill(1) catch |err| switch (err) {
                    error.EndOfStream => return null,
                    else => return err,
                };
            }
        }
        return r.takeByte() catch |err| switch (err) {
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
        if (b.storage != null) {
            // Bgetrune reads through Bgetc and pushes unused lookahead
            // back. This also works with a one-byte Binits data area.
            var bytes: [utf.UTFmax]u8 = undefined;
            bytes[0] = try b.getc() orelse return null;
            const n = utf.required(bytes[0]);
            for (bytes[1..n]) |*byte| byte.* = try b.getc() orelse return null;
            const rune = utf.decode(bytes[0..n]).?;
            r.seek -= n - rune.width;
            b.rune_size = rune.width;
            return rune.value;
        }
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
        // Brdline first scans all unread bytes, including pushback.
        const limit = if (b.storage != null) @max(b.capacity(), r.bufferedLen()) else b.capacity();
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
            b.prepareBlock();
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
            if (b.line_len < b.capacity()) break;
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

// binit.c installs at most 20 writers, in the first available slot.
// A Zig Writer can move, and both its storage and its Io may already
// be gone at process exit. Retain only the file handle and a copy of
// the pending bytes. Use a generation to distinguish reused slots.
const Exit = struct {
    const builtin = @import("builtin");
    const alloc = std.heap.page_allocator;
    const Slot = struct {
        id: usize = 0,
        file: Io.File = undefined,
        pending: std.ArrayList(u8) = .empty,
    };
    var slots: [20]Slot = @splat(.{});
    var serial: usize = 0;
    var lock: std.atomic.Mutex = .unlocked;
    var pid = std.atomic.Value(i32).init(-1);

    fn acquire() void {
        while (!lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn processId() i32 {
        return switch (builtin.os.tag) {
            .windows => 0,
            .linux => std.os.linux.getpid(),
            else => std.c.getpid(),
        };
    }

    fn install(file: Io.File) usize {
        acquire();
        defer lock.unlock();
        if (pid.load(.monotonic) == -1) {
            _ = @import("exits.zig").p9atexit(flushAtExit);
            pid.store(processId(), .release);
        }
        for (&slots) |*slot| {
            if (slot.id != 0) continue;
            serial +%= 1;
            if (serial == 0) serial = 1;
            slot.* = .{ .id = serial, .file = file };
            return serial;
        }
        return 0;
    }

    fn update(id: usize, bytes: ?[]const u8) void {
        if (id == 0) return;
        acquire();
        defer lock.unlock();
        for (&slots) |*slot| {
            if (slot.id != id) continue;
            if (bytes) |data| {
                // Buffered writes only append between flushes.
                const n = slot.pending.items.len;
                if (data.len <= n) {
                    slot.pending.shrinkRetainingCapacity(data.len);
                    return;
                }
                slot.pending.appendSlice(alloc, data[n..]) catch {
                    slot.pending.clearRetainingCapacity();
                };
            } else {
                slot.pending.deinit(alloc);
                slot.* = .{};
            }
            return;
        }
    }
};

/// Flush remaining writers in registration order at process shutdown.
/// Registered with lib9 on the first writer. Standalone programs without
/// libc can defer termination.run() or this function in main.
pub fn flushAtExit() void {
    // lib9 atexit handlers belong to the process that installed them.
    const pid = Exit.pid.load(.acquire);
    if (pid == -1 or pid != Exit.processId()) return;
    Exit.acquire();
    var saved = Exit.slots;
    Exit.slots = @splat(.{});
    Exit.lock.unlock();
    const io = Io.Threaded.global_single_threaded.io();
    for (&saved) |*slot| {
        if (slot.id == 0) continue;
        defer slot.pending.deinit(Exit.alloc);
        if (slot.pending.items.len != 0)
            _ = slot.file.writeStreaming(io, &.{}, &.{slot.pending.items}, 1) catch {};
    }
}

/// Use open or fdopen for an owned file, init or inits to borrow one.
/// Move a writer by value only if the source is no longer used. Like
/// Bwrite, filling the buffer exactly leaves the bytes pending.
pub const Writer = struct {
    io: std.Io,
    file: std.Io.File,
    buffer: [buffer_size]u8 = undefined,
    external: ?[]u8 = null,
    used: usize = 0,
    committed: u64 = 0,
    active: bool = true,
    owned: bool = false,
    formats: ?*const fmt.Registry = null,
    exit_id: ?usize = null,

    /// Borrow the file until term or process exit.
    pub fn init(io: Io, file: Io.File) Writer {
        return .{ .io = io, .file = file, .exit_id = Exit.install(file) };
    }

    pub fn open(io: Io, dir: Io.Dir, path: []const u8) !Writer {
        return fdopen(io, try dir.createFile(io, path, .{}));
    }

    pub fn fdopen(io: Io, file: Io.File) Writer {
        var w = init(io, file);
        w.owned = true;
        return w;
    }

    pub fn fildes(w: *const Writer) Io.File.Handle {
        return w.file.handle;
    }

    /// Borrow both the file and the caller's Binits storage.
    pub fn inits(io: Io, file: Io.File, storage: []u8) !Writer {
        if (storage.len <= unget_size) return error.BufferTooSmall;
        var w = init(io, file);
        w.external = storage[unget_size..];
        return w;
    }

    fn bytes(w: *Writer) []u8 {
        return w.external orelse &w.buffer;
    }

    fn remember(w: *Writer) void {
        if (!w.active or w.used == 0) return;
        // Legacy struct literals first register when they buffer data.
        if (w.exit_id == null) w.exit_id = Exit.install(w.file);
        Exit.update(w.exit_id.?, w.bytes()[0..w.used]);
    }

    pub fn term(w: *Writer) !void {
        if (w.exit_id) |id| Exit.update(id, null);
        w.exit_id = null;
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
        if (w.exit_id) |id| Exit.update(id, "");
        errdefer w.active = false;
        const n = try w.file.writeStreaming(w.io, &.{}, &.{w.bytes()[0..w.used]}, 1);
        if (n != w.used) return error.ShortWrite;
        w.committed += n;
        w.used = 0;
    }

    pub fn write(w: *Writer, data: []const u8) !void {
        if (!w.active) return error.Inactive;
        defer w.remember();
        const buf = w.bytes();
        var remaining = data;
        while (remaining.len > 0) {
            if (w.used == buf.len) try w.flush();
            const n = @min(buf.len - w.used, remaining.len);
            @memmove(buf[w.used..][0..n], remaining[0..n]);
            w.used += n;
            remaining = remaining[n..];
        }
    }

    /// Bprint and Bvprint take a typed argument slice in place of C varargs.
    pub fn print(w: *Writer, format: []const u8, args: []const fmt.Arg) !usize {
        if (!w.active) return error.Inactive;
        const start = w.offset().?;
        var adapter = FormatWriter{ .bio = w, .out = .{ .vtable = &.{ .drain = FormatWriter.drain }, .buffer = w.bytes(), .end = w.used } };
        defer {
            w.used = adapter.out.end;
            w.remember();
        }
        if (w.formats) |reg| try reg.print(&adapter.out, format, args) else try fmt.fmtprint(&adapter.out, format, args);
        return @intCast(w.committed + adapter.out.end - start);
    }
    pub const vprint = print;

    const FormatWriter = struct {
        bio: *Writer,
        out: Io.Writer,

        fn drain(out: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
            const adapter: *FormatWriter = @fieldParentPtr("out", out);
            const w = adapter.bio;
            const written = fmt.fillRunes(out, data, splat);
            if (out.end == 0) return error.WriteFailed; // A single rune cannot fit.
            w.used = out.end;
            w.flush() catch return error.WriteFailed;
            out.end = 0;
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
    var w = Writer.init(t.io, file);
    defer w.term() catch unreachable;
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
    var w = Writer.init(t.io, file);
    defer w.term() catch unreachable;
    const fill: [buffer_size - 1]u8 = @splat('x');
    try w.write(&fill);
    try t.expectEqual(7, try w.print("%s:%04d", &.{ .{ .str = "λ" }, .{ .int = 42 } }));
    try t.expectEqual(7, w.buffered());
    try t.expectEqual(fill.len, (try file.stat(t.io)).size);
    const large: [2 * buffer_size]u8 = @splat('z');
    var count: c_int = -1;
    try t.expectEqual(large.len, try w.vprint("%s%n", &.{ .{ .str = &large }, .{ .count = .{ .int = &count } } }));
    try t.expectEqual(@as(c_int, @intCast(large.len)), count);
    try t.expectEqual(7, w.buffered());
    try w.flush();
    var check: [7]u8 = undefined;
    try t.expectEqual(7, try file.readPositionalAll(t.io, &check, fill.len));
    try t.expectEqualStrings("λ:0042", &check);
}

test "Binits reserves four bytes and Bread refills whole blocks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "bytes", .{ .read = true });
    defer file.close(t.io);
    var area: [12]u8 = @splat(0);
    try t.expectError(error.BufferTooSmall, Writer.inits(t.io, file, area[0..4]));
    var w = try Writer.inits(t.io, file, &area);
    try t.expectEqual(file.handle, w.fildes());
    try w.write("1234567");
    try t.expectEqual(7, try w.print("%s:%04d", &.{ .{ .str = "λ" }, .{ .int = 42 } }));
    try t.expectEqualStrings("λ:0042", area[unget_size..][0..7]);
    try t.expectEqual(7, w.buffered());
    try t.expectEqual(14, w.offset().?);
    try w.write("abcdef\nEND");
    try w.term();
    try t.io.vtable.fileSeekTo(t.io.userdata, file, 0);
    var input: Input = undefined;
    try t.expectError(error.BufferTooSmall, input.inits(t.io, file, area[0..4]));
    try input.inits(t.io, file, &area);
    defer input.term();
    try t.expectEqual(file.handle, input.fildes());
    var block: [10]u8 = undefined;
    try t.expectEqual(10, try input.bio.read(&block));
    try t.expectEqualStrings("1234567λ:", &block);
    try t.expectEqual(6, input.bio.buffered());
    try t.expectEqual(10, input.offset());
    try t.expect(try input.bio.rdline('\n') == null);
    try t.expectEqual(8, input.bio.line_len);
    try t.expectEqual(8, input.bio.buffered());
    try t.expectEqual(10, input.offset());
    const line = (try input.bio.rdstr(t.allocator, '\n', true)).?;
    defer t.allocator.free(line);
    try t.expectEqualStrings("0042abcdef", line);
    try t.expectEqual(3, try input.bio.read(&block));
    try t.expectEqualStrings("END", block[0..3]);
}

test "Bfdopen transfers ownership and Binits can extend Brdline beyond Bsize" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var w = Writer.fdopen(t.io, try tmp.dir.createFile(t.io, "long", .{}));
    const full: [buffer_size]u8 = @splat('a');
    try w.write(&full);
    try w.putc('\n');
    try w.term();
    var input: Input = undefined;
    input.fdopen(t.io, try tmp.dir.openFile(t.io, "long", .{}));
    try t.expect(try input.bio.rdline('\n') == null);
    input.term();
    const file = try tmp.dir.openFile(t.io, "long", .{});
    defer file.close(t.io);
    var area: [unget_size + buffer_size + 1]u8 = undefined;
    try input.inits(t.io, file, &area);
    defer input.term();
    try t.expectEqualStrings(&full ++ "\n", (try input.bio.rdline('\n')).?);
}

test "Bgetc preserves four bytes for Bungetrune across short refills" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "runes", .data = "abc🐈!z" });
    for ([_]usize{ 0, 1, 2, 1, 2 }, 1..) |left, size| {
        const file = try tmp.dir.openFile(t.io, "runes", .{});
        defer file.close(t.io);
        var area: [unget_size + 5]u8 = undefined;
        var input: Input = undefined;
        try input.inits(t.io, file, area[0 .. unget_size + size]);
        defer input.term();
        const b = &input.bio;
        for ("abc") |byte| try t.expectEqual(byte, (try b.getc()).?);
        try t.expectEqual('🐈', (try b.getrune()).?);
        try t.expectEqual(7, input.offset());
        try t.expectEqual(left, b.buffered());
        try b.ungetrune();
        try t.expectEqual(3, input.offset());
        try t.expectEqual(left + 4, b.buffered());
        try t.expectEqual('🐈', (try b.getrune()).?);
        var tail: [3]u8 = undefined;
        try t.expectEqual(2, try b.read(&tail));
        try t.expectEqualStrings("!z", tail[0..2]);
    }
}
