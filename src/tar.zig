const std = @import("std");
const Io = std.Io;
const gzip = @import("gzip.zig");
const meta = @import("metadata.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Header = [512]u8;
const default_record_size = 20 * @sizeOf(Header);
const NameBuffer = [4096]u8;
const Options = struct {
    verb: u8 = 0,
    record_size: usize = default_record_size,
    archive: ?Str = null,
    files: Args = &.{},
    verbose: bool = false,
    posix: bool = true,
    keep: bool = false,
    times: bool = false,
    zip: bool = false,
    relative: bool = true,
    uid: u32 = 0,
    gid: u32 = 0,
    zone: ?Str = null,
};

fn options(args: Args) !Options {
    if (args.len == 0) return error.Usage;
    var opts: Options = .{};
    var rest = args[1..];
    var keys: Str = args[0];
    while (keys.len != 0) {
        const key = keys[0];
        keys = keys[1..];
        switch (key) {
            'c', 'r', 't', 'x' => opts.verb = key,
            'v' => opts.verbose = true,
            'T' => opts.times = true,
            'm' => opts.times = false,
            'k' => opts.keep = true,
            'p' => opts.posix = true,
            'P' => opts.posix = false,
            'R' => opts.relative = false,
            'z' => opts.zip = true,
            '-' => {},
            'f', 'u', 'g' => {
                var value = keys;
                keys = "";
                if (value.len == 0) {
                    if (rest.len == 0) return error.Usage;
                    value = rest[0];
                    rest = rest[1..];
                }
                if (key == 'f') opts.archive = value else {
                    const id = @import("filesystem.zig").number(value, 0);
                    if (key == 'u') opts.uid = id else opts.gid = id;
                }
            },
            else => return error.Usage,
        }
    }
    if (opts.verb == 0) return error.Usage;
    opts.files = rest;
    return opts;
}

const Codec = enum { plain, gzip, compress, bzip2 };
fn codec(opts: Options) Codec {
    // tar.c only pushes a filter when an archive file was specified.
    const path = opts.archive orelse return .plain;
    if (opts.verb == 'r' or (opts.verb == 'c' and !opts.zip)) return .plain;
    for ([_]Str{ ".tar.gz", ".tgz", ".tar.Z", ".tz", ".tar.bz", ".tbz", ".tar.bz2", ".tbz2" }, 0..) |suffix, i| {
        if (path.len > suffix.len and std.mem.endsWith(u8, path, suffix)) return if (i < 2) .gzip else if (i < 4) .compress else .bzip2;
    }
    return if (opts.zip) .gzip else .plain;
}

// A bounded queue connects the compression filters to tar without spooling
// an entire archive to disk or requiring an external process.
const Pipe = struct {
    io: Io,
    queue: Io.Queue(u8),
    first_write: Io.Event = .unset,
    first_size: usize = 0,
    reader: Io.Reader,
    writer: Io.Writer,
    storage: [65536]u8 = undefined,
    rbuf: [8192]u8 = undefined,
    wbuf: [8192]u8 = undefined,

    fn init(p: *Pipe, io: Io) void {
        p.* = .{ .io = io, .queue = .init(&p.storage), .reader = .{ .vtable = &.{ .stream = stream }, .buffer = &p.rbuf, .seek = 0, .end = 0 }, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &p.wbuf } };
    }
    fn close(p: *Pipe) void {
        p.queue.close(p.io);
    }
    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const p: *Pipe = @fieldParentPtr("reader", r);
        var buf: [8192]u8 = undefined;
        const bytes = limit.slice(&buf);
        if (bytes.len == 0) return 0;
        const n = p.queue.get(p.io, bytes, 1) catch |err| switch (err) {
            error.Closed => return error.EndOfStream,
            error.Canceled => return error.ReadFailed,
        };
        try w.writeAll(buf[0..n]);
        return n;
    }
    fn drain(w: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const p: *Pipe = @fieldParentPtr("writer", w);
        p.queue.putAll(p.io, w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        for (data, 0..) |slice, i| {
            if (slice.len == 0 or (i == data.len - 1 and splat == 0)) continue;
            if (w.buffer.len == 0 and p.first_size == 0) {
                // gunzip writes each inflate window directly to its pipe.
                // The first write determines tar's initial blocking factor.
                p.first_size = @min(slice.len, default_record_size);
                p.first_write.set(p.io);
            }
            p.queue.putAll(p.io, slice) catch return error.WriteFailed;
            return slice.len;
        }
        return 0;
    }
    fn encode(p: *Pipe, kind: Codec, out: *Io.Writer) anyerror!void {
        defer p.close();
        const a = std.heap.page_allocator;
        var status: u8 = 0;
        switch (kind) {
            .gzip => try gzip.compress(a, &p.reader, out, null, @truncate(@as(u64, @bitCast(Io.Timestamp.now(p.io, .real).toSeconds()))), 6),
            .bzip2 => try @import("bzip_encode.zig").encode(a, &p.reader, out, 6),
            .compress => status = try @import("compress.zig").encode(a, &p.reader, out, .{}),
            else => unreachable,
        }
        try out.flush();
        // pushclose propagates compress's nonzero status when the output grew.
        if (status != 0) return error.FilterFailed;
    }
    fn decode(p: *Pipe, kind: Codec, source: *Io.File.Reader) anyerror!void {
        defer p.close();
        const in = &source.interface;
        const a = std.heap.page_allocator;
        switch (kind) {
            .gzip => {
                defer if (p.first_size == 0) p.first_write.set(p.io);
                p.writer.buffer = &.{};
                try gzip.decompressFilter(p.io, a, source, &p.writer);
            },
            .bzip2 => @import("bzip2.zig").decode(a, in, &p.writer) catch |err| {
                if (err == error.WriteFailed) return error.FilterFailed;
                std.debug.print("bunzip2: decompress failed\n", .{});
                // The filter's exit flush also delivers decoded bytes
                // preceding a failed block or stream checksum.
                p.writer.flush() catch {};
                return error.Reported;
            },
            .compress => try @import("compress.zig").decodeFilter(a, in, &p.writer),
            else => unreachable,
        }
        try p.writer.flush();
    }
};

fn checksum(header: *const Header) u32 {
    var sum: u32 = 0;
    for (header, 0..) |b, i| sum += if (i >= 148 and i < 156) ' ' else b;
    return sum;
}

// tar.c uses strtol/strtoul with base eight. Stop at the first
// non-octal byte, including embedded NULs, within the header field.
fn octal(bytes: Str) i64 {
    std.debug.assert(bytes.len <= 12);
    var digits = std.mem.trimStart(u8, bytes, " \t\r\n\x0b\x0c");
    const negative = std.mem.startsWith(u8, digits, "-");
    if (negative or std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    var n: i64 = 0;
    for (digits) |c| {
        if (c < '0' or c > '7') break;
        n = n * 8 + (c - '0');
    }
    return if (negative) -n else n;
}

fn modeBits(h: *const Header) u32 {
    return @truncate(@as(u64, @bitCast(octal(h[100..108]))));
}

// Plan 9 reserves a trailing space in the binary size field and therefore
// stores the low byte one place earlier than GNU tar. Check its mode
// formatting too, since a normal binary size can end in byte 0x20.
fn plan9Size(h: *const Header) ?u64 {
    if (h[124] != 0x80 or h[135] != ' ' or h[106] != ' ' or h[107] != 0) return null;
    if (h[125] != 0 or h[126] != 0) return null;
    const size = std.mem.readInt(u64, h[127..135], .big);
    if (size < 1 << 32) return null;
    return size;
}

fn memberLength(h: *const Header) !u64 {
    if (plan9Size(h)) |size| return size;
    if (h[124] != 0x80) return @intCast(@max(0, octal(h[124..136])));
    if (!std.mem.allEqual(u8, h[125..128], 0)) return error.BadHeader;
    return std.mem.readInt(u64, h[128..136], .big);
}

fn isDirectory(h: *const Header) bool {
    return h[156] == '5' or std.mem.endsWith(u8, std.mem.sliceTo(h[0..100], 0), "/") or
        modeBits(h) & 0o170000 == 0o40000;
}

fn usesSize(h: *const Header) bool {
    return switch (h[156]) {
        '1', '2', 's' => false,
        else => !isDirectory(h),
    };
}

// Parse classic entries that Zig rejects for their type or number spelling.
// Keep checksum validation ahead of all payload reads.
fn classicFile(it: *std.tar.Iterator) !std.tar.Iterator.File {
    const h = &it.header_buffer;
    const kind: std.tar.FileKind = switch (h[156]) {
        '1', '2', 's' => .sym_link,
        '5' => .directory,
        0, '0', '3', '4', '6', '7' => .file,
        else => return error.TarUnsupportedHeader,
    };
    const name = try headerPath(h, it.file_name_buffer);
    return .{ .name = name, .link_name = std.mem.sliceTo(h[157..257], 0), .kind = kind, .size = try memberLength(h), .mode = modeBits(h) };
}

fn headerPath(h: *const Header, buf: []u8) !Str {
    const leaf = std.mem.sliceTo(h[0..100], 0);
    const prefix = std.mem.sliceTo(h[345..500], 0);
    return if (prefix.len != 0 and std.mem.eql(u8, h[257..263], "ustar\x00"))
        try std.fmt.bufPrint(buf, "{s}/{s}", .{ prefix, leaf })
    else
        leaf;
}

// readhdr and skip each call arsize. A selected entry also calls hdrsize
// for its nominal length, even when no data blocks are stored.
fn negativeLength(h: *const Header, wanted: bool) !void {
    if (h[124] != 0xff) return;
    var buf: [256]u8 = undefined;
    const name = try headerPath(h, &buf);
    const checks: usize = if (usesSize(h)) 2 else 0;
    for (0..checks + @as(usize, @intFromBool(wanted))) |_| std.debug.print("tar: {s}: negative length, which is insane\n", .{name});
}

fn nextFile(it: *std.tar.Iterator) !?std.tar.Iterator.File {
    var file = (it.next() catch |err| switch (err) {
        error.TarUnsupportedHeader, error.TarHeader, error.TarHeaderChksum, error.TarNumericValueNegative => blk: {
            const h = &it.header_buffer;
            if (endOfArchive(h)) return null;
            if (checksum(h) != octal(h[148..156])) return badChecksum(h);
            break :blk try classicFile(it);
        },
        else => return err,
    }) orelse return null;
    if (file.name.len == 0) return null;
    const h = &it.header_buffer;
    if (checksum(h) != octal(h[148..156])) return badChecksum(h);
    file.mode = modeBits(h);
    if (plan9Size(h)) |size| {
        file.size = size;
    } else if (h[124] != 0x80 and std.mem.findScalar(u8, h[124..136], '_') != null) {
        // Zig permits digit separators, strtoull stops at them.
        file.size = try memberLength(h);
    }
    if (file.kind == .file and (isDirectory(h) or std.mem.endsWith(u8, file.name, "/"))) file.kind = .directory;
    // The nominal size is still printed for entries that occupy no data blocks.
    it.unread_file_bytes = if (file.kind == .file and h[156] != '6') file.size else 0;
    it.padding = padding(it.unread_file_bytes);
    return file;
}

fn padding(n: u64) usize {
    return @intCast((512 - n % 512) % 512);
}

fn fill(field: []u8, value: Str) void {
    const n = @min(field.len, value.len);
    @memcpy(field[0..n], value[0..n]);
}

fn headerName(header: *Header, path: Str, posix: bool) !void {
    if (path.len <= 100) return fill(header[0..100], path);
    if (!posix or path.len > 256) return error.NameTooLong;
    const index = std.mem.findScalarLast(u8, path[0..@min(156, path.len)], '/') orelse return error.NameUnsplittable;
    if (path.len - index - 1 > 100) return error.NameUnsplittable;
    fill(header[345..500], path[0..index]);
    fill(header[0..100], path[index + 1 ..]);
}

const Archive = struct {
    io: Io,
    alloc: std.mem.Allocator,
    opts: Options,
    out: *Io.Writer,
    bytes: u64 = 0,
    identities: []meta.Identity,
    passwd: Str = "",
    groups: Str = "",

    fn writeHeader(a: *Archive, path: Str, info: Io.File.Stat) !void {
        var header: Header = @splat(0);
        const dir = info.kind == .directory;
        var buf: [257]u8 = undefined;
        const windows = @import("builtin").os.tag == .windows;
        const relative = if (windows) try @import("archive.zig").windowsName(a.alloc, path) else path;
        defer if (windows) a.alloc.free(relative);
        // mkhdr ignores putfullname failure. Retain the empty name and
        // write the remaining metadata and contents after the diagnostic.
        const name = if (dir and relative.len < buf.len) try std.fmt.bufPrint(&buf, "{s}/", .{relative}) else relative;
        headerName(&header, name, a.opts.posix) catch |err| {
            const reason = if (err == error.NameTooLong) "too long for" else "can't be split to fit";
            std.debug.print("tar: name {s} tar header: {s}{s}\n", .{ reason, relative, if (dir) "/" else "" });
        };
        const mode: u32 = if (windows) meta.windowsMode(relative, dir, meta.windowsReadOnly(path)) else info.permissions.toMode() & 0o777;
        _ = try std.fmt.bufPrint(header[100..108], "{o:>6} ", .{mode});
        _ = try std.fmt.bufPrint(header[108..116], "{o:>6} ", .{a.opts.uid});
        _ = try std.fmt.bufPrint(header[116..124], "{o:>6} ", .{a.opts.gid});
        const len = if (dir) 0 else info.size;
        if (len >= 1 << 32) {
            header[124] = 0x80;
            std.mem.writeInt(u64, header[127..135], len, .big);
            header[135] = ' ';
        } else _ = try std.fmt.bufPrint(header[124..136], "{o:>11} ", .{len});
        _ = try std.fmt.bufPrint(header[136..148], "{o:>11} ", .{meta.seconds(info, false)});
        if (dir) header[156] = '5';
        if (a.opts.posix) {
            fill(header[257..265], "ustar\x0000");
            if (meta.owner(path)) |owner| {
                var arena = std.heap.ArenaAllocator.init(a.alloc);
                defer arena.deinit();
                fill(header[265..297], try @import("ls.zig").account(arena.allocator(), a.passwd, owner.uid));
                fill(header[297..329], try @import("ls.zig").account(arena.allocator(), a.groups, owner.gid));
            }
        }
        _ = try std.fmt.bufPrint(header[148..156], "{o:>6}", .{checksum(&header)});
        try a.out.writeAll(&header);
        a.bytes += 512;
    }

    fn add(a: *Archive, path: Str, depth: usize) !void {
        const cwd = Io.Dir.cwd();
        const info = cwd.statFile(a.io, path, .{}) catch |err| {
            std.debug.print("tar: can't open {s}: {s}\n", .{ path, meta.errorText(err) });
            return;
        };
        if (info.kind == .directory) {
            const dir = try cwd.openDir(a.io, path, .{ .iterate = true });
            defer dir.close(a.io);
            try meta.Identity.init(dir.handle, info.inode).enter(a.identities, depth);
            try a.writeHeader(path, info);
            var it = dir.iterate();
            while (try it.next(a.io)) |entry| {
                const name = try std.fmt.allocPrint(a.alloc, "{s}/{s}", .{ path, entry.name });
                defer a.alloc.free(name);
                try a.add(name, depth + 1);
            }
        } else {
            const input = try cwd.openFile(a.io, path, .{});
            defer input.close(a.io);
            try a.writeHeader(path, info);
            var reader = input.readerStreaming(a.io, &.{});
            try reader.interface.streamExact64(a.out, info.size);
            const pad = padding(info.size);
            try a.out.splatByteAll(0, pad);
            a.bytes += info.size + pad;
            if (a.opts.verbose) std.debug.print("{s}\n", .{path});
        }
    }

    fn finish(a: *Archive) !void {
        for (a.opts.files) |path| try a.add(path, 0);
        const len = a.bytes + 1024;
        const record = a.opts.record_size;
        try a.out.splatByteAll(0, @intCast(1024 + (record - len % record) % record));
    }
};

fn endOfArchive(h: *const Header) bool {
    // A long directory can use the prefix for its entire name, with the
    // separating slash supplied by ustar and an empty leaf.
    return h[0] == 0 and (h[345] == 0 or !std.mem.eql(u8, h[257..263], "ustar\x00"));
}

fn report(comptime fmt: Str, args: anytype) error{Reported} {
    std.debug.print("tar: " ++ fmt ++ "\n", args);
    return error.Reported;
}

fn firstRecord(n: usize) !void {
    if (n == 0) return report("error reading archive: {s}", .{switch (@import("builtin").os.tag) {
        .openbsd, .netbsd, .freebsd, .macos => "Undefined error: 0",
        else => "Success",
    }});
    if (n % 512 != 0) return report("archive block size ({d}) error", .{n});
    if (n != default_record_size) std.debug.print("tar: blocking = {d}\n", .{n / 512});
}

fn badChecksum(h: *const Header) error{Reported} {
    return report("bad archive header checksum: name {s}... {d} {d}", .{ std.mem.sliceTo(h[0..64], 0), checksum(h), octal(h[148..156]) });
}

fn appendOffset(io: Io, file: Io.File, end: u64) !u64 {
    var pos: u64 = 0;
    var h: Header = undefined;
    const last_record = end - end % default_record_size;
    // Only a short record after the first gets zero-padded, and only
    // through its own boundary. Never seek past it on a bogus member size.
    const limit = if (last_record != 0 and last_record != end) last_record + default_record_size else end;
    while (pos < limit) {
        if (pos >= last_record and end % 512 != 0) return report("partial block read from archive", .{});
        if (pos >= end) return pos;
        const n = try file.readPositionalAll(io, &h, pos);
        if (n != 512) return error.BadHeader;
        if (endOfArchive(&h)) return pos;
        if (checksum(&h) != octal(h[148..156])) return badChecksum(&h);
        try negativeLength(&h, false);
        const size = if (usesSize(&h)) try memberLength(&h) else 0;
        if (size >= limit - pos - 512) return error.BadHeader;
        pos += 512 + size + padding(size);
    }
    return error.BadHeader;
}

fn openArchive(io: Io, path: Str, verb: u8) !Io.File {
    const cwd = Io.Dir.cwd();
    const file = switch (verb) {
        'c' => cwd.createFile(io, path, .{}),
        'r' => cwd.openFile(io, path, .{ .mode = .read_write }),
        else => cwd.openFile(io, path, .{}),
    };
    return file catch |err| report("can't open archive {s}: {s}", .{ path, meta.errorText(meta.pathError(io, path, err)) });
}

fn create(io: Io, alloc: std.mem.Allocator, options_in: Options, out: *Io.Writer) !void {
    var opts = options_in;
    const file = if (opts.archive) |path| try openArchive(io, path, opts.verb) else null;
    defer if (file) |f| f.close(io);
    var buf: [8192]u8 = undefined;
    var fw: Io.File.Writer = undefined;
    var pos: u64 = 0;
    if (file) |f| {
        if (opts.verb == 'r') {
            const end = (try f.stat(io)).size;
            opts.record_size = @intCast(@min(default_record_size, end));
            try firstRecord(opts.record_size);
            pos = appendOffset(io, f, end) catch |err| switch (err) {
                error.BadHeader => return report("unexpected EOF reading archive", .{}),
                else => return err,
            };
            try io.vtable.fileSeekTo(io.userdata, f, pos);
        }
        fw = f.writerStreaming(io, &buf);
    }
    const target = if (file != null) &fw.interface else out;
    const kind = codec(opts);
    if (kind != .plain) {
        var pipe: Pipe = undefined;
        pipe.init(io);
        var worker = try io.concurrent(Pipe.encode, .{ &pipe, kind, target });
        const result = writeStream(io, alloc, opts, &pipe.writer, pos);
        pipe.close();
        const encoded = worker.await(io);
        try result;
        try encoded;
        return;
    }
    return writeStream(io, alloc, opts, target, pos);
}

fn writeStream(io: Io, alloc: std.mem.Allocator, opts: Options, target: *Io.Writer, pos: u64) !void {
    const cwd = Io.Dir.cwd();
    var ancestors: [128]meta.Identity = undefined;
    var a: Archive = .{ .io = io, .alloc = alloc, .opts = opts, .out = target, .bytes = pos, .identities = &ancestors };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    if (opts.posix and @import("builtin").os.tag != .windows) {
        a.passwd = cwd.readFileAlloc(io, "/etc/passwd", arena.allocator(), .limited(1 << 24)) catch "";
        a.groups = cwd.readFileAlloc(io, "/etc/group", arena.allocator(), .limited(1 << 24)) catch "";
    }
    try a.finish();
    try target.flush();
}

fn matches(path: Str, filters: Args) bool {
    if (filters.len == 0) return true;
    var buf: NameBuffer = undefined;
    if (path.len > buf.len) return false;
    @memcpy(buf[0..path.len], path);
    const name = @import("path.zig").cleanname(buf[0..path.len]);
    for (filters) |f| if (@import("archive.zig").selected(name, f)) return true;
    return false;
}

fn detail(io: Io, out: *Io.Writer, opts: Options, file: std.tar.Iterator.File, mtime: i64, size: i64) !void {
    var mode = "-----------".*;
    var bits = file.mode;
    if (file.kind == .directory) {
        mode[0] = 'd';
        bits |= 0o700;
    }
    for ("rwxrwxrwx", 0..) |c, i| if (bits & (@as(u32, 256) >> @intCast(i)) != 0) {
        mode[2 + i] = c;
    };
    var buf: [30]u8 = undefined;
    const date = @import("calendar.zig").ctime(io, opts.zone, &buf, mtime);
    var size_buf: [20]u8 = undefined;
    const amount = try std.fmt.bufPrint(&size_buf, "{d}", .{size});
    try out.print("{s} {s:>8} {s} {s} ", .{ mode, amount, date[4..16], date[24..28] });
}

fn read(io: Io, opts: Options, out: *Io.Writer) !void {
    const input = if (opts.archive) |path| try openArchive(io, path, opts.verb) else Io.File.stdin();
    defer if (opts.archive != null) input.close(io);
    var buf: [8192]u8 = undefined;
    const kind = codec(opts);
    var fr = input.readerStreaming(io, if (kind == .plain) &.{} else &buf);
    if (kind != .plain) {
        var pipe: Pipe = undefined;
        pipe.init(io);
        var worker = try io.concurrent(Pipe.decode, .{ &pipe, kind, &fr });
        var filtered = opts;
        if (kind == .gzip) {
            pipe.first_write.waitUncancelable(io);
            if (pipe.first_size != 0) filtered.record_size = pipe.first_size;
        } else if (kind == .bzip2) {
            // bunzip2 writes its decompressed output in 8192-byte chunks.
            filtered.record_size = 8192;
        }
        const result = readStream(io, filtered, out, &pipe.reader, false);
        pipe.close();
        const decoded = worker.await(io);
        try result;
        try decoded;
        return;
    }
    const seekable = if (input.stat(io)) |info| info.kind == .file else |_| false;
    try readStream(io, opts, out, &fr.interface, seekable);
}

// Plan 9 reads twenty 512-byte blocks at a time. A short first read on
// a named archive sets the blocking factor. Later short records and short
// records on standard input are zero-padded if they end on a block boundary.
const Records = struct {
    input: *Io.Reader,
    named: bool,
    first: bool = true,
    padded: bool = false,
    failed: bool = false,
    single_read: bool,
    seekable: bool,
    record_size: usize = default_record_size,
    data: [default_record_size]u8 = undefined,
    rest: Str = "",
    offset: u64 = 0,
    next_header: u64 = 0,
    member: Str = "",
    skipping: bool = false,
    reader: Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },

    fn fail(r: *Records, comptime fmt: Str, args: anytype) error{ReadFailed} {
        std.debug.print("tar: " ++ fmt ++ "\n", args);
        r.failed = true;
        return error.ReadFailed;
    }

    fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const r: *Records = @fieldParentPtr("reader", reader);
        if (r.rest.len == 0) {
            if (r.padded) {
                if (r.offset < r.next_header) return r.fail("unexpected EOF on archive extracting {s}", .{r.member});
                return r.fail("unexpected EOF instead of archive header", .{});
            }
            const n = if (r.first and r.single_read) blk: {
                var vec = [_][]u8{&r.data};
                break :blk r.input.readVec(&vec) catch |err| switch (err) {
                    error.EndOfStream => 0,
                    else => return err,
                };
            } else try r.input.readSliceShort(r.data[0..r.record_size]);
            // A seekable skip over a full record only encounters EOF on the
            // subsequent read, even if the skipped record was truncated.
            if (n < r.record_size and r.skipping and r.next_header -| r.offset >= r.record_size)
                return r.fail("unexpected EOF reading archive", .{});
            if (r.first and r.named) {
                if (n == 0 and !r.single_read) return r.fail("error reading archive: Illegal seek", .{});
                firstRecord(n) catch {
                    r.failed = true;
                    return error.ReadFailed;
                };
                r.record_size = n;
                r.rest = r.data[0..n];
            } else {
                if (n == 0) return r.fail("unexpected EOF reading archive", .{});
                if (n % 512 != 0) return r.fail("partial block read from archive", .{});
                r.padded = n != r.record_size;
                @memset(r.data[n..r.record_size], 0);
                r.rest = r.data[0..r.record_size];
            }
            r.first = false;
            r.offset += r.rest.len;
        }
        const bytes = limit.sliceConst(r.rest);
        try writer.writeAll(bytes);
        r.rest = r.rest[bytes.len..];
        return bytes.len;
    }
};

fn readStream(io: Io, opts: Options, out: *Io.Writer, reader: *Io.Reader, seekable: bool) !void {
    var records = Records{ .input = reader, .record_size = opts.record_size, .named = opts.archive != null, .single_read = opts.archive != null and codec(opts) == .plain, .seekable = seekable };
    var buffer: [512]u8 = undefined;
    records.reader.buffer = &buffer;
    readRecords(io, opts, out, &records) catch |err| {
        if (records.failed) return error.Reported;
        return err;
    };
    if (codec(opts) != .plain) _ = try reader.discardRemaining();
}

fn readRecords(io: Io, opts: Options, out: *Io.Writer, records: *Records) !void {
    var names: NameBuffer = undefined;
    var links: NameBuffer = undefined;
    var it = std.tar.Iterator.init(&records.reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    while (try nextFile(&it)) |file| {
        const wanted = matches(file.name, opts.files);
        try negativeLength(&it.header_buffer, wanted);
        records.member = file.name;
        const pos = records.offset - records.rest.len - records.reader.bufferedLen();
        records.next_header = pos +| it.unread_file_bytes +| it.padding;
        records.skipping = records.seekable and (!wanted or opts.verb == 't');
        if (!wanted) continue;
        const mtime = octal(it.header_buffer[136..148]);
        if (opts.verb == 'x') {
            try extract(io, &it, file, mtime, opts);
            continue;
        }
        if (opts.verbose) {
            const signed = octal(it.header_buffer[124..136]);
            try detail(io, out, opts, file, mtime, if (signed < 0) signed else @bitCast(file.size));
        }
        if (opts.relative and std.mem.startsWith(u8, file.name, "/")) try out.writeByte('.');
        if (opts.relative and std.mem.startsWith(u8, file.name, "#")) try out.writeAll("./");
        try out.print("{s}\n", .{file.name});
    }
}

pub fn run(io: Io, alloc: std.mem.Allocator, zone: ?Str, args: Args, out: *Io.Writer) !u8 {
    var opts = options(args) catch {
        std.debug.print("usage: tar {{crtx}}[PRTfgkmpuvz] [archive] file1 file2...\n", .{});
        return 1;
    };
    opts.zone = zone;
    const result = if (opts.verb == 'c' or opts.verb == 'r') create(io, alloc, opts, out) else read(io, opts, out);
    result catch |err| {
        if (err == error.Reported or err == error.FilterFailed) return 1;
        return err;
    };
    return 0;
}

fn extract(io: Io, it: *std.tar.Iterator, file: std.tar.Iterator.File, mtime: i64, opts: Options) !void {
    // Resolve each parent from an open directory without following symlinks.
    // Keep absolute archive names under the chosen extraction directory.
    const raw = std.mem.trim(u8, file.name, "/");
    if (!@import("archive.zig").validPath(raw)) return error.UnsafeArchivePath;
    var bufname: NameBuffer = undefined;
    @memcpy(bufname[0..raw.len], raw);
    const path = @import("path.zig").cleanname(bufname[0..raw.len]);
    if (file.kind == .sym_link or it.header_buffer[156] == '6') {
        std.debug.print("tar: can't make {s} {s}\n", .{ if (file.kind == .sym_link) "(sym)link" else "fifo", path });
        return;
    }
    const directory = file.kind == .directory;
    const perms: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(@intCast((file.mode & 0o777) | @as(u32, if (directory) 0o700 else 0)));
    var dest = try @import("archive.zig").Destination.open(io, path, directory, perms, opts.keep);
    defer dest.close(io);
    if (dest.file) |*f| {
        var buf: [8192]u8 = undefined;
        var writer = f.file.writerStreaming(io, &buf);
        try it.streamRemaining(file, &writer.interface);
        try writer.flush();
        // lib9 dirfwstat treats an all-ones mtime as "leave unchanged".
        try dest.finish(io, if (opts.times and mtime != -1) mtime else null, opts.keep);
    } else if (!dest.created) return;
    if (opts.verbose) std.debug.print("{s}\n", .{path});
}

test "archive paths and prefix selection" {
    try std.testing.expect(!@import("archive.zig").validPath("a/../outside"));
    try std.testing.expect(@import("archive.zig").validPath("./foo/bar"));
    try std.testing.expect(matches("src/a", &.{"src"}));
    try std.testing.expect(matches("./src//a", &.{"src/a"}));
    try std.testing.expect(!matches("./src//a", &.{"./src"}));
    try std.testing.expect(!matches("src2/a", &.{"src"}));
}

test "tar keeps Plan 9 binary sizes separate from GNU sizes and tracks padding" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "header", .{ .read = true });
    defer file.close(t.io);
    var info = try file.stat(t.io);
    info.size = (1 << 32) + 513;
    var h: Header = undefined;
    var output = Io.Writer.fixed(&h);
    var a = Archive{ .io = t.io, .alloc = t.allocator, .opts = .{ .posix = false }, .out = &output, .identities = &.{} };
    try a.writeHeader("large", info);
    try t.expectEqual(0x80, h[124]);
    try t.expectEqual(' ', h[135]);
    try t.expectEqual(info.size, try memberLength(&h));
    var names: [256]u8 = undefined;
    var links: [256]u8 = undefined;
    var input = Io.Reader.fixed(&h);
    var it = std.tar.Iterator.init(&input, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    try t.expectEqual(info.size, (try nextFile(&it)).?.size);
    try t.expectEqual(511, it.padding);
    try t.expectEqual(info.size, it.unread_file_bytes);
    // Appending to an incomplete member must not create a huge hole.
    try file.writePositionalAll(t.io, &h, 0);
    try t.expectError(error.BadHeader, appendOffset(t.io, file, (try file.stat(t.io)).size));
    @memcpy(h[100..108], "0000644\x00");
    const gnu: u64 = (1 << 42) + 32;
    std.mem.writeInt(u64, h[128..136], gnu, .big);
    try t.expectEqual(gnu, try memberLength(&h));
    _ = try std.fmt.bufPrint(h[148..156], "{o:>6}", .{checksum(&h)});
    input = Io.Reader.fixed(&h);
    it = std.tar.Iterator.init(&input, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    try t.expectEqual(gnu, (try nextFile(&it)).?.size);
    try t.expectEqual(480, it.padding);
}

test "tar preserves nominal sizes of special entries without skipping the next header" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "archive", .{ .read = true });
    defer file.close(t.io);
    const kinds = "12s6500347";
    var archive: [512 * (kinds.len + 2)]u8 = @splat(0);
    for (kinds, 0..) |kind, i| {
        const h = archive[i * 512 ..][0..512];
        fill(h[0..100], if (i == 5) "trailing/" else "entry");
        fill(h[100..108], if (i == 6) "0040755" else "0000644");
        fill(h[124..136], if (i < 7) "00000000123" else "00000000000");
        h[156] = kind;
        fill(h[257..263], "ustar");
        fill(h[345..500], "dir");
        _ = try std.fmt.bufPrint(h[148..156], "{o:>6}", .{checksum(h)});
    }
    var names: [256]u8 = undefined;
    var links: [256]u8 = undefined;
    var input = Io.Reader.fixed(&archive);
    var it = std.tar.Iterator.init(&input, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    for (kinds, 0..) |_, i| {
        const entry = (try nextFile(&it)).?;
        try t.expectEqualStrings(if (i == 5) "dir/trailing/" else "dir/entry", entry.name);
        try t.expectEqual(@as(u64, if (i < 7) 0o123 else 0), entry.size);
        try t.expectEqual(if (i < 3) std.tar.FileKind.sym_link else if (i >= 4 and i < 7) std.tar.FileKind.directory else std.tar.FileKind.file, entry.kind);
        try t.expectEqual(0, it.unread_file_bytes);
        try t.expectEqual(0, it.padding);
    }
    try t.expect((try nextFile(&it)) == null);
    try file.writePositionalAll(t.io, &archive, 0);
    try t.expectEqual(512 * kinds.len, try appendOffset(t.io, file, (try file.stat(t.io)).size));
}

test "tar splits at the last slash that fits both ustar fields" {
    const t = std.testing;
    var h: Header = @splat(0);
    const prefix: [155]u8 = @splat('p');
    const leaf: [100]u8 = @splat('x');
    try t.expectError(error.NameUnsplittable, headerName(&h, "x" ++ leaf, true));
    try t.expectError(error.NameTooLong, headerName(&h, &prefix ++ "/x" ++ leaf, true));
    try t.expectError(error.NameTooLong, headerName(&h, "p/" ++ leaf, false));
    try headerName(&h, &prefix ++ "/" ++ leaf, true);
    try t.expectEqualStrings(&prefix, h[345..500]);
    try t.expectEqualStrings(&leaf, h[0..100]);
    h = @splat(0);
    try headerName(&h, &prefix ++ "/", true);
    fill(h[257..263], "ustar");
    try t.expectEqual(0, h[0]);
    try t.expect(!endOfArchive(&h));
}

test "tar pads a short block-aligned record on standard input" {
    const t = std.testing;
    var data: Header = @splat(0);
    fill(&data, "item");
    fill(data[100..108], "0000644");
    fill(data[124..136], "00000000003");
    _ = try std.fmt.bufPrint(data[148..156], "{o:>6}", .{checksum(&data)});
    var in = Io.Reader.fixed(&data);
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try readStream(t.io, .{ .verb = 't' }, &out, &in, false);
    try t.expectEqualStrings("item\n", out.buffered());
}

test "tar honors the first short read from a named stream" {
    const t = std.testing;
    const Source = struct {
        reads: usize = 0,
        input: Io.Reader = .{ .vtable = &.{ .stream = stream }, .buffer = &.{}, .seek = 0, .end = 0 },

        fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("input", reader);
            self.reads += 1;
            if (self.reads > 2) return error.EndOfStream;
            const n = limit.minInt(512);
            try writer.splatByteAll(0, n);
            return n;
        }
    };
    var source: Source = .{};
    var out = Io.Writer.fixed(&.{});
    try readStream(t.io, .{ .verb = 't', .archive = "fifo" }, &out, &source.input, false);
    try t.expectEqual(1, source.reads);
}

test "tar append pads only a short final record after a full one" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "short", .{ .read = true });
    defer file.close(t.io);
    var h: Header = @splat(0);
    fill(&h, "member");
    fill(h[124..136], "00000024000");
    _ = try std.fmt.bufPrint(h[148..156], "{o:>6}", .{checksum(&h)});
    try file.writePositionalAll(t.io, &h, 0);
    try file.setLength(t.io, default_record_size);
    try t.expectError(error.BadHeader, appendOffset(t.io, file, default_record_size));
    try file.setLength(t.io, default_record_size + 512);
    try t.expectEqual(default_record_size + 512, try appendOffset(t.io, file, default_record_size + 512));
}

test "tar reads octal prefixes and never treats a negative size as a large payload" {
    const t = std.testing;
    try t.expectEqual(0o755, octal("\t+755q"));
    try t.expectEqual(0, octal("0o755"));
    try t.expectEqual(0o17, octal("1789"));
    try t.expectEqual(-1, octal("-1\x00abc"));
    try t.expectEqual(0o77777777777, octal("77777777777"));
    var h: Header = @splat(0);
    fill(&h, "member");
    fill(h[100..108], "7_22");
    fill(h[124..136], "-1");
    _ = try std.fmt.bufPrint(h[148..156], "{o}q", .{checksum(&h)});
    var names: NameBuffer = undefined;
    var links: NameBuffer = undefined;
    var input = Io.Reader.fixed(&h);
    var it = std.tar.Iterator.init(&input, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    const entry = (try nextFile(&it)).?;
    try t.expectEqual(7, entry.mode);
    try t.expectEqual(0, it.unread_file_bytes);
    try t.expectEqual(0, it.padding);
}

test "compression filters require a named archive" {
    const t = std.testing;
    try t.expectEqual(Codec.plain, codec(try options(&.{ "cz", "data" })));
    try t.expectEqual(Codec.plain, codec(try options(&.{"tz"})));
    try t.expectEqual(Codec.gzip, codec(try options(&.{ "czf", "output" })));
    try t.expectEqual(Codec.plain, codec(try options(&.{ "cf", "output.tgz" })));
    try t.expectEqual(Codec.gzip, codec(try options(&.{ "tf", "output.tgz" })));
    try t.expectEqual(Codec.bzip2, codec(try options(&.{ "tzf", "output.tbz" })));
    try t.expectEqual(Codec.compress, codec(try options(&.{ "xzf", "output.tar.Z" })));
}
