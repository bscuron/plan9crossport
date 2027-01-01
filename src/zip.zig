const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const flate = @import("flate.zig");
const DosTime = @import("calendar.zig").DosTime;

const meta = @import("metadata.zig");
const Identity = meta.Identity;

fn openError(io: Io, path: Str, err: anyerror) error{Reported} {
    std.debug.print("zip: can't open {s}: {s}\n", .{ path, meta.errorText(meta.pathError(io, path, err)) });
    return error.Reported;
}

const Count = struct {
    total: u64 = 0,
    pub fn update(self: *Count, bytes: Str) void {
        self.total += bytes.len;
    }
};

const Options = struct {
    archive: ?Str = null,
    zone: ?Str = null,
    verbose: usize = 0,
    debug: usize = 0,
    level: usize = 6,
    stdout: bool = false,
    table: bool = false,
    stream: bool = false,
    lower: bool = false,
    times: bool = false,
    files: Args = &.{},
};

fn parse(argv: Args, decode: bool) !Options {
    var opts: Options = .{};
    var args = argv;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, i| {
            if (std.mem.findScalar(u8, if (decode) "DcifstTv" else "Dfv123456789", flag) == null) return error.Usage;
            switch (flag) {
                'v' => opts.verbose += 1,
                'D' => opts.debug += 1,
                'f' => {
                    if (i < arg.len) opts.archive = arg[i..] else {
                        if (args.len == 0) return error.Usage;
                        opts.archive = args[0];
                        args = args[1..];
                    }
                    break;
                },
                '1'...'9' => opts.level = flag - '0',
                'c' => opts.stdout = true,
                'i' => opts.lower = true,
                't' => opts.table = true,
                's' => opts.stream = true,
                'T' => opts.times = true,
                else => unreachable,
            }
        }
    }
    opts.files = args;
    if (!decode and args.len == 0) return error.Usage;
    return opts;
}

const max32 = std.math.maxInt(u32);
const max16 = std.math.maxInt(u16);

const Member = struct {
    name: Str,
    offset: u64,
    date: DosTime,
    dir: bool,
    readonly: bool,
    crc: u32 = 0,
    size: u64 = 0,
    compressed: u64 = 0,
    wide: bool = false,

    fn extraLen(m: Member, central: bool) u16 {
        var len: u16 = if (m.wide) 16 else 0;
        if (central and m.offset >= max32) len += 8;
        return if (len == 0) 0 else len + 4;
    }

    fn info(m: Member, w: *Io.Writer) !void {
        try w.writeInt(u32, m.crc, .little);
        try w.writeInt(u32, if (m.wide) max32 else @intCast(m.compressed), .little);
        try w.writeInt(u32, if (m.wide) max32 else @intCast(m.size), .little);
    }
    fn wideSizes(m: Member, w: *Io.Writer) !void {
        try w.writeInt(u64, m.size, .little);
        try w.writeInt(u64, m.compressed, .little);
    }
    fn header(m: Member, w: *Io.Writer, central: bool, stream: bool) !void {
        if (m.name.len > max16) return error.NameTooLong;
        const version: u16 = if (m.wide or m.offset >= max32) 45 else 20;
        if (central) {
            try w.writeAll(&std.zip.central_file_header_sig);
            try w.writeInt(u16, version, .little);
        } else try w.writeAll(&std.zip.local_file_header_sig);
        try w.writeInt(u16, version, .little);
        // zip.c clears ZTrailInfo in the classic central directory.
        const descriptor = stream and !m.dir and (!central or m.wide);
        try w.writeInt(u16, if (descriptor) 8 else 0, .little);
        try w.writeInt(u16, if (m.dir) 0 else 8, .little);
        try w.writeInt(u16, m.date.time, .little);
        try w.writeInt(u16, m.date.date, .little);
        try m.info(w);
        try w.writeInt(u16, @intCast(m.name.len), .little);
        const extra = m.extraLen(central);
        try w.writeInt(u16, extra, .little);
        if (central) {
            try w.splatByteAll(0, 6);
            const attr: u32 = if (m.dir) 0x30 else 0x20;
            try w.writeInt(u32, attr + @intFromBool(m.readonly), .little);
            try w.writeInt(u32, @intCast(@min(m.offset, max32)), .little);
        }
        try w.writeAll(m.name);
        if (extra != 0) {
            try w.writeInt(u16, 1, .little);
            try w.writeInt(u16, extra - 4, .little);
            if (m.wide) try m.wideSizes(w);
            if (central and m.offset >= max32) try w.writeInt(u64, m.offset, .little);
        }
    }
};

const Archive = struct {
    io: Io,
    alloc: Allocator,
    options: Options,
    out: *Io.Writer,
    file: ?Io.File,
    members: std.ArrayList(Member) = .empty,
    offset: u64 = 0,
    archive_id: ?Identity = null,
    ancestors: [128]Identity = undefined,

    fn compress(a: *Archive, file: Io.File, m: *Member) !void {
        var inbuf: [8192]u8 = undefined;
        var input = file.readerStreaming(a.io, &inbuf);
        var outbuf: [8192]u8 = undefined;
        var counter = a.out.hashed(Count{}, &outbuf);
        const stats = try flate.deflateDebug(a.alloc, &input.interface, &counter.writer, a.options.level, a.options.debug);
        try counter.writer.flush();
        m.crc = stats.crc;
        m.size = stats.size;
        m.compressed = counter.hasher.total;
        if (!m.wide and (m.size >= max32 or m.compressed >= max32)) return error.FileChanged;
        a.offset += m.compressed;
        if (a.file) |f| {
            try a.out.flush();
            var patch: [12]u8 = undefined;
            var w = Io.Writer.fixed(&patch);
            try m.info(&w);
            try f.writePositionalAll(a.io, &patch, m.offset + 14);
            if (m.wide) {
                var sizes: [16]u8 = undefined;
                var sw = Io.Writer.fixed(&sizes);
                try m.wideSizes(&sw);
                try f.writePositionalAll(a.io, &sizes, m.offset + 30 + m.name.len + 4);
            }
        } else if (m.wide) {
            // Data descriptors store the compressed length first.
            try a.out.writeInt(u32, m.crc, .little);
            try a.out.writeInt(u64, m.compressed, .little);
            try a.out.writeInt(u64, m.size, .little);
            a.offset += 20;
        } else {
            try m.info(a.out);
            a.offset += 12;
        }
    }

    fn add(a: *Archive, path: Str, depth: usize) !void {
        const windows = @import("builtin").os.tag == .windows;
        const cwd = Io.Dir.cwd();
        const stat = cwd.statFile(a.io, path, .{}) catch |err| return openError(a.io, path, err);
        if (a.archive_id) |archive| if (archive.inode == stat.inode and stat.kind == .file) {
            const probe = cwd.openFile(a.io, path, .{}) catch return;
            defer probe.close(a.io);
            if (std.meta.eql(Identity.init(probe.handle, stat.inode), archive)) return;
        };
        const dir = stat.kind == .directory;
        const relative = if (windows) try @import("archive.zig").windowsName(a.alloc, path) else path;
        const root = dir and std.mem.eql(u8, relative, ".");
        const name = if (root) "" else if (dir) try std.fmt.allocPrint(a.alloc, "{s}/", .{relative}) else relative;
        const file = if (dir) null else cwd.openFile(a.io, path, .{}) catch |err| return openError(a.io, path, err);
        defer if (file) |f| f.close(a.io);
        const folder = if (!dir) null else cwd.openDir(a.io, path, .{ .iterate = true }) catch |err| return openError(a.io, path, err);
        defer if (folder) |d| d.close(a.io);
        if (!root) {
            var member: Member = .{
                .name = name,
                .offset = a.offset,
                // Reserve local ZIP64 fields before deflating. Leave room
                // for expansion on incompressible input and unknown streams.
                .wide = !dir and (stat.kind != .file or stat.size >= max32 - max32 / 16),
                .dir = dir,
                .readonly = if (windows) @import("metadata.zig").windowsReadOnly(path) else stat.permissions.toMode() & 0o700 == 0,
                .date = DosTime.pack(a.io, a.options.zone, stat.mtime.toSeconds()),
            };
            if (a.options.verbose != 0) std.debug.print("adding {s}\n", .{name});
            try member.header(a.out, false, a.file == null);
            a.offset += 30 + name.len + member.extraLen(false);
            if (file) |f| try a.compress(f, &member);
            try a.members.append(a.alloc, member);
        }
        if (folder) |d| {
            try Identity.init(d.handle, stat.inode).enter(&a.ancestors, depth);
            var it = d.iterate();
            while (try it.next(a.io)) |entry| {
                const child = if (windows and !std.mem.eql(u8, path, "."))
                    try std.fs.path.join(a.alloc, &.{ path, entry.name })
                else
                    try std.mem.concat(a.alloc, u8, &.{ name, entry.name });
                try a.add(child, depth + 1);
            }
        }
    }

    fn finish(a: *Archive) !void {
        const start = a.offset;
        const count = a.members.items.len;
        var wide = count >= max16 or start >= max32;
        for (a.members.items) |m| {
            try m.header(a.out, true, a.file == null);
            a.offset += 46 + m.name.len + m.extraLen(true);
            if (m.wide) wide = true;
        }
        const len = a.offset - start;
        if (wide or len >= max32) {
            try a.out.writeStruct(std.zip.EndRecord64{
                .signature = std.zip.end_record64_sig,
                .end_record_size = @sizeOf(std.zip.EndRecord64) - 12,
                .version_made_by = 45,
                .version_needed_to_extract = 45,
                .disk_number = 0,
                .central_directory_disk_number = 0,
                .record_count_disk = count,
                .record_count_total = count,
                .central_directory_size = len,
                .central_directory_offset = start,
            }, .little);
            try a.out.writeStruct(std.zip.EndLocator64{
                .signature = std.zip.end_locator64_sig,
                .zip64_disk_count = 0,
                .record_file_offset = a.offset,
                .total_disk_count = 1,
            }, .little);
        }
        try a.out.writeStruct(std.zip.EndRecord{
            .signature = std.zip.end_record_sig,
            .disk_number = 0,
            .central_directory_disk_number = 0,
            .record_count_disk = @intCast(@min(count, max16)),
            .record_count_total = @intCast(@min(count, max16)),
            .central_directory_size = @intCast(@min(len, max32)),
            .central_directory_offset = @intCast(@min(start, max32)),
            .comment_len = 0,
        }, .little);
        try a.out.flush();
    }
};

pub fn run(io: Io, alloc: Allocator, zone: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var opts = parse(argv, false) catch {
        std.debug.print("usage: zip [-vD] [-1-9] [-f zipfile] file ...\n", .{});
        return 1;
    };
    opts.zone = zone;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const cwd = Io.Dir.cwd();
    // Self-exclusion queries FileAllInformation on the newly created handle.
    // On native Windows GENERIC_WRITE alone lacks FILE_READ_ATTRIBUTES.
    const windows = @import("builtin").os.tag == .windows;
    const file = if (opts.archive) |path| cwd.createFile(io, path, .{
        .read = windows,
        .permissions = if (windows) .default_file else .fromMode(0o664),
    }) catch |err| {
        std.debug.print("zip: can't create {s}: {s}\n\n", .{ path, meta.errorText(meta.pathError(io, path, err)) });
        return 1;
    } else null;
    var complete = false;
    var output_inode: ?Io.File.INode = null;
    defer if (file) |f| {
        f.close(io);
        if (!complete) {
            const path = opts.archive.?;
            // Never unlink devices or symlinks used as archive targets.
            const info = cwd.statFile(io, path, .{ .follow_symlinks = false }) catch null;
            if (info != null and info.?.kind == .file and info.?.inode == output_inode) {
                std.debug.print("zip: removing output file {s}\n", .{path});
                cwd.deleteFile(io, path) catch {};
            }
        }
    };
    var buf: [8192]u8 = undefined;
    var fw: Io.File.Writer = undefined;
    // A Windows positional header patch also moves the synchronous file
    // cursor. Keep the next record offset in the writer for named archives.
    if (file) |f| fw = f.writer(io, &buf);
    var a: Archive = .{ .io = io, .alloc = arena.allocator(), .options = opts, .out = if (file != null) &fw.interface else out, .file = file };
    if (file) |f| {
        output_inode = (try f.stat(io)).inode;
        a.archive_id = Identity.init(f.handle, output_inode.?);
    }
    for (opts.files) |path| a.add(path, 0) catch |err| {
        if (err == error.Reported) return 1;
        return err;
    };
    try a.finish();
    complete = true;
    return 0;
}

fn want(name: Str, filters: Args) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| if (@import("archive.zig").selected(name, filter)) return true;
    return false;
}

fn list(io: Io, opts: Options, out: *Io.Writer, name: Str, size: u64, time: DosTime) !void {
    if (opts.verbose == 0) return out.print("{s}\n", .{name});
    try out.print("{s:<32} {d:>10} ", .{ name, size });
    var buf: [32]u8 = undefined;
    const seconds = try std.fmt.bufPrintSentinel(&buf, "{d}", .{time.seconds(io, opts.zone)}, 0);
    _ = try @import("calendar.zig").date(io, opts.zone, &.{seconds}, out);
}

fn printVersion(out: *Io.Writer, label: Str, packed_version: u16) !void {
    const number = packed_version & 0xff;
    try out.print("\t{s} by os {d} vers {d}.{d}\n", .{ label, packed_version >> 8, number / 10, number % 10 });
}

fn details(out: *Io.Writer, h: anytype, crc: u32, compressed: u64, size: u64) !void {
    try printVersion(out, "extract", h.version_needed_to_extract);
    try out.print("\tflags {x}\n\tmethod {d}\n\tmod time {d}\n\tmod date {d}\n", .{
        @as(u16, @bitCast(h.flags)), @backingInt(h.compression_method), h.last_modification_time, h.last_modification_date,
    });
    try out.print("\tcrc {x}\n\tcompressed size {d}\n\tuncompressed size {d}\n", .{ crc, compressed, size });
}

fn stored(in: *Io.Reader, out: ?*Io.Writer, len: u64) !flate.Stats {
    var buf: [8192]u8 = undefined;
    var crc: std.hash.Crc32 = .init();
    var left = len;
    while (left != 0) {
        const bytes = buf[0..@min(left, buf.len)];
        try in.readSliceAll(bytes);
        crc.update(bytes);
        if (out) |w| try w.writeAll(bytes);
        left -= bytes.len;
    }
    return .{ .size = len, .crc = crc.final() };
}

const Sizes = struct { size: u64, compressed: u64 };

fn localSizes(in: *Io.Reader, h: std.zip.LocalFileHeader) !Sizes {
    var remaining = h.extra_len;
    var sizes = Sizes{ .size = h.uncompressed_size, .compressed = h.compressed_size };
    if (h.uncompressed_size == max32 or h.compressed_size == max32) {
        while (remaining >= 4) {
            const tag = try in.takeInt(u16, .little);
            var len = try in.takeInt(u16, .little);
            remaining -= 4;
            if (len > remaining) return error.BadHeader;
            remaining -= len;
            if (tag == 1) {
                if (h.uncompressed_size == max32) {
                    if (len < 8) return error.BadHeader;
                    sizes.size = try in.takeInt(u64, .little);
                    len -= 8;
                }
                if (h.compressed_size == max32) {
                    if (len < 8) return error.BadHeader;
                    sizes.compressed = try in.takeInt(u64, .little);
                    len -= 8;
                }
                try in.discardAll(len + remaining);
                return sizes;
            }
            try in.discardAll(len);
        }
        return error.BadHeader;
    }
    try in.discardAll(remaining);
    return sizes;
}

const Central = struct {
    header: std.zip.CentralDirectoryFileHeader,
    compressed_size: u64,
    uncompressed_size: u64,
    file_offset: u64,

    fn directory(c: Central) bool {
        return c.header.version_needed_to_extract >> 8 == 0 and c.header.external_file_attributes & 0x10 != 0;
    }
};

const Directory = struct {
    source: *Io.File.Reader,
    offset: u64,
    remaining: u64,

    fn init(source: *Io.File.Reader, opts: Options, out: *Io.Writer) !Directory {
        // findCDir seeks back exactly one fixed end record. Disk and size
        // discrepancies are diagnostics, not limits on the entries read.
        const path = opts.archive orelse "<stdin>";
        const size = source.getSize() catch 0;
        if (size < @sizeOf(std.zip.EndRecord)) return unzipError("can't seek to contents of {s}; try adding -s", .{path});
        const end = size - @sizeOf(std.zip.EndRecord);
        try source.seekTo(end);
        const footer = try source.interface.takeStruct(std.zip.EndRecord, .little);
        if (!std.mem.eql(u8, &footer.signature, &std.zip.end_record_sig))
            return unzipError("bad magic number for contents of {s}", .{path});
        if (footer.comment_len != 0) return error.EndOfStream;

        var offset: u64 = footer.central_directory_offset;
        var length: u64 = footer.central_directory_size;
        var count: u64 = footer.record_count_total;
        if (footer.need_zip64()) {
            const wide = std.zip.Iterator.init(source) catch return unzipError("bad magic number for contents of {s}", .{path});
            offset = wide.cd_zip_offset;
            length = wide.cd_size;
            count = wide.cd_record_count;
        }
        if (opts.verbose > 1) {
            try out.print("table starts at {d} for {d} bytes\n", .{ offset, length });
            if (!footer.need_zip64()) {
                const expected = @as(i128, end) - length;
                if (expected != offset)
                    try out.print("\ttable should start at {d}-{d}={d}\n", .{ end, length, expected });
                if (footer.disk_number != 0 or footer.central_directory_disk_number != 0 or footer.record_count_disk != count)
                    try out.print("\tcurrent disk={d} start disk={d} table entries on this disk={d}\n", .{ footer.disk_number, footer.central_directory_disk_number, footer.record_count_disk });
            }
            if (opts.table) try out.print("{d} items in the archive\n", .{count});
        }
        return .{ .source = source, .offset = offset, .remaining = count };
    }

    fn next(d: *Directory) !?Central {
        if (d.remaining == 0) return null;
        const source = d.source;
        const size = try source.getSize();
        if (d.offset >= size) return error.EndOfStream;
        try source.seekTo(d.offset);
        const sig = try source.interface.peek(4);
        if (std.mem.eql(u8, sig, &std.zip.end_record_sig)) return null;
        if (!std.mem.eql(u8, sig, &std.zip.central_file_header_sig))
            return unzipError("bad magic number {x}", .{std.mem.readInt(u32, sig[0..4], .little)});
        const h = try source.interface.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
        const name_offset = source.logicalPos();
        const tail = @as(u64, h.filename_len) + h.extra_len + h.comment_len;
        if (tail > size - name_offset) return error.EndOfStream;
        var entry = Central{ .header = h, .compressed_size = h.compressed_size, .uncompressed_size = h.uncompressed_size, .file_offset = h.local_file_header_offset };
        if (h.compressed_size == max32 or h.uncompressed_size == max32 or h.local_file_header_offset == max32) {
            // Keep the standard library's ZIP64 extra-field decoding.
            var records = std.zip.Iterator{ .input = source, .cd_record_count = 1, .cd_zip_offset = d.offset, .cd_size = name_offset + tail - d.offset };
            const wide = (try records.next()).?;
            entry.compressed_size = wide.compressed_size;
            entry.uncompressed_size = wide.uncompressed_size;
            entry.file_offset = wide.file_offset;
            try source.seekTo(name_offset);
        }
        d.offset = name_offset + tail;
        d.remaining -= 1;
        return entry;
    }
};

fn unzipError(comptime fmt: Str, args: anytype) error{Reported} {
    std.debug.print("unzip: " ++ fmt ++ "\n", args);
    return error.Reported;
}

fn readMember(io: Io, alloc: Allocator, source: *Io.File.Reader, out: *Io.Writer, opts: Options, central: ?Central) !bool {
    return readLocal(io, alloc, source, out, opts, central) catch |err| switch (err) {
        error.EndOfStream => unzipError("unexpected eof reading file information", .{}),
        else => err,
    };
}

fn readLocal(io: Io, alloc: Allocator, source: *Io.File.Reader, out: *Io.Writer, opts: Options, central: ?Central) !bool {
    const in = &source.interface;
    const offset = source.logicalPos();
    const signature = try in.peek(4);
    if (std.mem.eql(u8, signature, &std.zip.central_file_header_sig)) return false;
    if (!std.mem.eql(u8, signature, &std.zip.local_file_header_sig))
        return unzipError("bad magic number {x} at {d}", .{ std.mem.readInt(u32, signature[0..4], .little), offset });
    const h = try in.takeStruct(std.zip.LocalFileHeader, .little);
    if (h.flags.encrypted) return error.UnsupportedZip;
    const name = try alloc.alloc(u8, h.filename_len);
    defer alloc.free(name);
    try in.readSliceAll(name);
    if (opts.lower) _ = std.ascii.lowerString(name, name);
    const local = try localSizes(in, h);
    const wanted = want(name, opts.files);
    const dos_dir = central != null and central.?.directory();
    const is_dir = dos_dir or std.mem.endsWith(u8, name, "/");
    const time: DosTime = .{ .time = h.last_modification_time, .date = h.last_modification_date };
    if (!opts.table and opts.verbose != 0 and wanted) std.debug.print("extracting {s}\n", .{name});
    var dest: ?@import("archive.zig").Destination = null;
    defer if (dest) |*d| d.close(io);
    var writer: Io.File.Writer = undefined;
    var buf: [8192]u8 = undefined;
    var target: ?*Io.Writer = null;
    if (wanted and !opts.table) {
        if (dos_dir and local.size != 0) std.debug.print("unzip: ignoring directory data for {s}\n", .{name});
        if (opts.stdout) {
            if (!is_dir) target = out;
        } else {
            const mode: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(if (is_dir) 0o775 else 0o664);
            dest = try .open(io, name, is_dir, mode, false);
            if (dest.?.file) |f| {
                writer = f.file.writerStreaming(io, &buf);
                target = &writer.interface;
            }
        }
    }
    errdefer if (dest != null and dest.?.file != null) {
        // Destination.close discards the pending atomic file.
        std.debug.print("unzip: removing output file {s}\n", .{name});
    };
    const start = source.logicalPos();
    const stats = switch (h.compression_method) {
        .store => try stored(in, target, if (central) |c| c.compressed_size else local.compressed),
        .deflate => flate.inflate(alloc, in, target) catch |err| {
            const reason = flate.flateerr(switch (err) {
                error.EndOfStream, error.ReadFailed => flate.FlateInputFail,
                error.WriteFailed => flate.FlateOutputFail,
                error.OutOfMemory => flate.FlateNoMem,
                error.FlateInternal => flate.FlateInternal,
                else => flate.FlateCorrupted,
            });
            if (opts.table) return unzipError("inflate {s} failed: {s}", .{ name, reason });
            return unzipError("inflate failed: {s}", .{reason});
        },
        else => return unzipError("can't handle compression method {d} for {s}", .{ @backingInt(h.compression_method), name }),
    };
    const consumed = source.logicalPos() - start;
    var crc = h.crc32;
    var expected = local.size;
    var compressed = local.compressed;
    const descriptor = @as(u16, @bitCast(h.flags)) & 8 != 0;
    if (descriptor) {
        crc = try in.takeInt(u32, .little);
        if (crc == 0x08074b50) crc = try in.takeInt(u32, .little);
        if (h.uncompressed_size == max32 or h.compressed_size == max32) {
            compressed = try in.takeInt(u64, .little);
            expected = try in.takeInt(u64, .little);
        } else {
            compressed = try in.takeInt(u32, .little);
            expected = try in.takeInt(u32, .little);
        }
    }
    if (wanted and opts.table) {
        try list(io, opts, out, name, expected, time);
        if (opts.verbose > 1) {
            try details(out, h, crc, compressed, expected);
            if (descriptor and (h.crc32 != 0 or h.compressed_size != 0 or h.uncompressed_size != 0)) {
                // sunztable prints the resolved descriptor values again.
                try out.print("\theader crc {x}\n\theader compressed size {d}\n\theader uncompressed size {d}\n", .{ crc, compressed, expected });
            }
        }
    }
    if (stats.crc != crc or (central != null and stats.crc != central.?.header.crc32))
        return unzipError("crc mismatch for {s}", .{name});
    if (stats.size != expected or (central != null and stats.size != central.?.uncompressed_size))
        return unzipError("output size mismatch for {s}", .{name});
    if (consumed != compressed) return unzipError("input size mismatch for {s}", .{name});
    if (dest) |*d| {
        if (target) |w| try w.flush();
        try d.finish(io, if (opts.times) time.seconds(io, opts.zone) else null, false);
    }
    return true;
}

pub fn unzip(io: Io, alloc: Allocator, zone: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var opts = parse(argv, true) catch {
        std.debug.print("usage: unzip [-tsv] [-f zipfile] [file ...]\n", .{});
        return 1;
    };
    opts.zone = zone;
    const file = if (opts.archive) |path| Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
        std.debug.print("unzip: can't open {s}: {s}\n", .{ path, meta.errorText(meta.pathError(io, path, err)) });
        return 1;
    } else Io.File.stdin();
    defer if (opts.archive != null) file.close(io);
    var buf: [8192]u8 = undefined;
    if (opts.stream) {
        var source = file.readerStreaming(io, &buf);
        while (readMember(io, alloc, &source, out, opts, null) catch |err| {
            if (err != error.Reported) return err;
            return 1;
        }) {}
    } else {
        var source = file.reader(io, &buf);
        return extractDirectory(io, alloc, &source, opts, out) catch |err| switch (err) {
            error.Reported => 1,
            error.EndOfStream => blk: {
                std.debug.print("unzip: unexpected eof reading file information\n", .{});
                break :blk 1;
            },
            else => err,
        };
    }
    return 0;
}

fn extractDirectory(io: Io, alloc: Allocator, source: *Io.File.Reader, opts: Options, out: *Io.Writer) !u8 {
    var status: u8 = 0;
    var entries = try Directory.init(source, opts, out);
    while (try entries.next()) |entry| {
        const h = entry.header;
        const name = try alloc.alloc(u8, h.filename_len);
        defer alloc.free(name);
        try source.interface.readSliceAll(name);
        if (opts.lower) _ = std.ascii.lowerString(name, name);
        if (!want(name, opts.files)) continue;
        if (opts.table) {
            try list(io, opts, out, name, entry.uncompressed_size, .{ .time = h.last_modification_time, .date = h.last_modification_date });
            if (opts.verbose > 1) {
                try printVersion(out, "made", h.version_made_by);
                try details(out, h, h.crc32, entry.compressed_size, entry.uncompressed_size);
                try out.print("\tinternal attributes {x}\n\texternal attributes {x}\n\tstarts at {d}\n", .{ h.internal_file_attributes, h.external_file_attributes, entry.file_offset });
            }
        } else {
            try source.seekTo(entry.file_offset);
            const ok = readMember(io, alloc, source, out, opts, entry) catch |err| blk: {
                if (err != error.Reported) return err;
                break :blk false;
            };
            if (!ok) {
                std.debug.print("unzip: skipping {s}\n", .{name});
                status = 1;
            }
        }
    }
    return status;
}

test "zip member selection requires a full path component" {
    try std.testing.expect(want("src/abc", &.{"src"}));
    try std.testing.expect(!want("src2/abc", &.{"src"}));
}

test "ZIP64 member sizes, offsets and directory end records" {
    const t = std.testing;
    var buf: [512]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    const m = Member{
        .name = "x",
        .date = .{ .date = 0, .time = 0 },
        .dir = false,
        .readonly = false,
        .wide = true,
        .offset = max32 + 47,
        .size = max32 + 1,
        .compressed = max32,
    };
    try m.header(&w, false, false);
    var local = Io.Reader.fixed(w.buffered());
    const h = try local.takeStruct(std.zip.LocalFileHeader, .little);
    try t.expectEqual(45, h.version_needed_to_extract);
    try t.expectEqual(max32, h.uncompressed_size);
    try t.expectEqual(20, h.extra_len);
    try local.discardAll(h.filename_len);
    try t.expectEqual(Sizes{ .size = m.size, .compressed = m.compressed }, try localSizes(&local, h));
    try t.expectEqual(0, local.bufferedLen());
    w = Io.Writer.fixed(&buf);
    var a = Archive{ .io = t.io, .alloc = t.allocator, .out = &w, .file = null, .options = .{}, .offset = m.offset + m.compressed + 71 };
    defer a.members.deinit(t.allocator);
    try a.members.append(t.allocator, m);
    const start = a.offset;
    try a.finish();
    var in = Io.Reader.fixed(w.buffered());
    const c = try in.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
    try t.expectEqual(max32, c.local_file_header_offset);
    try t.expectEqual(28, c.extra_len);
    try in.discardAll(c.filename_len);
    try t.expectEqual(1, try in.takeInt(u16, .little));
    try t.expectEqual(24, try in.takeInt(u16, .little));
    try t.expectEqual(m.size, try in.takeInt(u64, .little));
    try t.expectEqual(m.compressed, try in.takeInt(u64, .little));
    try t.expectEqual(m.offset, try in.takeInt(u64, .little));
    const end = try in.takeStruct(std.zip.EndRecord64, .little);
    try t.expectEqual(start, end.central_directory_offset);
    try t.expectEqual(75, end.central_directory_size);
    const locator = try in.takeStruct(std.zip.EndLocator64, .little);
    try t.expectEqual(start + 75, locator.record_file_offset);
    const classic = try in.takeStruct(std.zip.EndRecord, .little);
    try t.expect(classic.need_zip64());
}

test "ZIP64 descriptors and seekable size patches round-trip through stream extraction" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const payload = "ZIP64 data descriptor";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = payload });
    for ([_]bool{ false, true }) |stream| {
        const input = try tmp.dir.openFile(t.io, "input", .{});
        defer input.close(t.io);
        const output = try tmp.dir.createFile(t.io, "output", .{ .read = true });
        defer output.close(t.io);
        var buf: [8192]u8 = undefined;
        var w = if (stream) output.writerStreaming(t.io, &buf) else output.writer(t.io, &buf);
        var m = Member{ .name = "input", .offset = 0, .dir = false, .readonly = false, .wide = true, .date = .{ .time = 0, .date = 0 } };
        var a = Archive{ .io = t.io, .alloc = t.allocator, .options = .{}, .out = &w.interface, .file = if (stream) null else output };
        defer a.members.deinit(t.allocator);
        try m.header(a.out, false, stream);
        a.offset += 30 + m.name.len + m.extraLen(false);
        try a.compress(input, &m);
        try a.members.append(t.allocator, m);
        try a.finish();
        var r = output.reader(t.io, &buf);
        var entries = try std.zip.Iterator.init(&r);
        const e = (try entries.next()).?;
        try t.expectEqual(payload.len, e.uncompressed_size);
        try t.expect((try entries.next()) == null);
        try r.seekTo(0);
        var bytes: [128]u8 = undefined;
        var out = Io.Writer.fixed(&bytes);
        try t.expect(try readMember(t.io, t.allocator, &r, &out, .{ .stdout = true }, null));
        try t.expectEqualStrings(payload, out.buffered());
        try t.expect(!try readMember(t.io, t.allocator, &r, &out, .{ .stdout = true }, null));
        out.end = 0;
        try t.expectEqual(0, try extractDirectory(t.io, t.allocator, &r, .{ .stdout = true }, &out));
        try t.expectEqualStrings(payload, out.buffered());
    }
}

test "ZIP64 entry count uses locator at the 16-bit sentinel" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const output = try tmp.dir.createFile(t.io, "many", .{ .read = true });
    defer output.close(t.io);
    var buf: [8192]u8 = undefined;
    var w = output.writer(t.io, &buf);
    var a = Archive{ .io = t.io, .alloc = t.allocator, .options = .{}, .out = &w.interface, .file = output };
    defer a.members.deinit(t.allocator);
    const dir = Member{ .name = "d/", .offset = 0, .dir = true, .readonly = false, .date = .{ .time = 0, .date = 0 } };
    try dir.header(a.out, false, false);
    a.offset = 32;
    try a.members.resize(t.allocator, max16);
    @memset(a.members.items, dir);
    try a.finish();
    var r = output.reader(t.io, &buf);
    var entries = try std.zip.Iterator.init(&r);
    try t.expectEqual(max16, entries.cd_record_count);
    try t.expectEqual(32, entries.cd_zip_offset);
    try t.expectEqual(0, (try entries.next()).?.file_offset);
    var sink = Io.Writer.fixed(&.{});
    var directory = try Directory.init(&r, .{}, &sink);
    try t.expectEqual(max16, directory.remaining);
    try t.expectEqual(32, directory.offset);
    try t.expect((try directory.next()).?.directory());
}

test "classic streaming ZIP advertises the descriptor only in its local header" {
    const t = std.testing;
    const m = Member{ .name = "A", .offset = 0, .date = .{ .date = 24097, .time = 29971 }, .dir = false, .readonly = false };
    var buf: [512]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try m.header(&out, false, true);
    try m.header(&out, true, true);
    var in = Io.Reader.fixed(out.buffered());
    const local = try in.takeStruct(std.zip.LocalFileHeader, .little);
    try in.discardAll(local.filename_len);
    const central = try in.takeStruct(std.zip.CentralDirectoryFileHeader, .little);
    try t.expectEqual(8, @as(u16, @bitCast(local.flags)));
    try t.expectEqual(0, @as(u16, @bitCast(central.flags)));
    out.end = 0;
    try details(&out, local, 0x352441c2, 5, 3);
    try t.expectEqualStrings("\textract by os 0 vers 2.0\n\tflags 8\n\tmethod 8\n\tmod time 29971\n\tmod date 24097\n\tcrc 352441c2\n\tcompressed size 5\n\tuncompressed size 3\n", out.buffered());
}
