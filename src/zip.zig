const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const flate = @import("flate.zig");
const DosTime = @import("calendar.zig").DosTime;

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
                'D' => {},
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

const Member = struct {
    name: Str,
    offset: u32,
    date: DosTime,
    dir: bool,
    readonly: bool,
    crc: u32 = 0,
    size: u32 = 0,
    compressed: u32 = 0,

    fn info(m: Member, w: *Io.Writer) !void {
        try w.writeInt(u32, m.crc, .little);
        try w.writeInt(u32, m.compressed, .little);
        try w.writeInt(u32, m.size, .little);
    }
    fn header(m: Member, w: *Io.Writer, central: bool, stream: bool) !void {
        if (m.name.len > 65535) return error.NameTooLong;
        if (central) {
            try w.writeAll(&std.zip.central_file_header_sig);
            try w.writeInt(u16, 20, .little);
        } else try w.writeAll(&std.zip.local_file_header_sig);
        try w.writeInt(u16, 20, .little);
        try w.writeInt(u16, if (stream and !central and !m.dir) 8 else 0, .little);
        try w.writeInt(u16, if (m.dir) 0 else 8, .little);
        try w.writeInt(u16, m.date.time, .little);
        try w.writeInt(u16, m.date.date, .little);
        try m.info(w);
        try w.writeInt(u16, @intCast(m.name.len), .little);
        try w.writeInt(u16, 0, .little);
        if (central) {
            try w.splatByteAll(0, 6);
            const attr: u32 = if (m.dir) 0x30 else 0x20;
            try w.writeInt(u32, attr + @intFromBool(m.readonly), .little);
            try w.writeInt(u32, m.offset, .little);
        }
        try w.writeAll(m.name);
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
    archive_inode: ?Io.File.INode = null,
    ancestors: [128]Io.File.INode = undefined,

    fn compress(a: *Archive, file: Io.File, m: *Member) !void {
        var inbuf: [8192]u8 = undefined;
        var input = file.readerStreaming(a.io, &inbuf);
        var outbuf: [8192]u8 = undefined;
        var counter = a.out.hashed(Count{}, &outbuf);
        const stats = try flate.deflate(a.alloc, &input.interface, &counter.writer, a.options.level);
        try counter.writer.flush();
        m.crc = stats.crc;
        m.size = std.math.cast(u32, stats.size) orelse return error.ZipTooLarge;
        m.compressed = std.math.cast(u32, counter.hasher.total) orelse return error.ZipTooLarge;
        a.offset += m.compressed;
        if (a.file) |f| {
            try a.out.flush();
            var patch: [12]u8 = undefined;
            var w = Io.Writer.fixed(&patch);
            try m.info(&w);
            try f.writePositionalAll(a.io, &patch, @as(u64, m.offset) + 14);
        } else {
            try m.info(a.out);
            a.offset += 12;
        }
    }

    fn add(a: *Archive, path: Str, depth: usize) !void {
        const cwd = Io.Dir.cwd();
        const stat = try cwd.statFile(a.io, path, .{});
        if (a.archive_inode == stat.inode) return;
        const dir = stat.kind == .directory;
        const root = dir and std.mem.eql(u8, path, ".");
        const name = if (root) "" else if (dir) try std.fmt.allocPrint(a.alloc, "{s}/", .{path}) else path;
        if (!root) {
            if (a.members.items.len >= 65535) return error.TooManyEntries;
            var member: Member = .{
                .name = name,
                .offset = std.math.cast(u32, a.offset) orelse return error.ZipTooLarge,
                .dir = dir,
                .readonly = if (@import("builtin").os.tag == .windows) false else stat.permissions.toMode() & 0o700 == 0,
                .date = DosTime.pack(a.io, a.options.zone, stat.mtime.toSeconds()),
            };
            if (a.options.verbose != 0) std.debug.print("adding {s}\n", .{name});
            try member.header(a.out, false, a.file == null);
            a.offset += 30 + name.len;
            if (!dir) {
                const file = try cwd.openFile(a.io, path, .{});
                defer file.close(a.io);
                try a.compress(file, &member);
            }
            try a.members.append(a.alloc, member);
        }
        if (dir) {
            if (depth >= a.ancestors.len or std.mem.findScalar(Io.File.INode, a.ancestors[0..depth], stat.inode) != null) return error.DirectoryCycle;
            a.ancestors[depth] = stat.inode;
            const folder = try cwd.openDir(a.io, path, .{ .iterate = true });
            defer folder.close(a.io);
            var it = folder.iterate();
            while (try it.next(a.io)) |entry| {
                const child = try std.mem.concat(a.alloc, u8, &.{ name, entry.name });
                try a.add(child, depth + 1);
            }
        }
    }

    fn finish(a: *Archive) !void {
        const start = a.offset;
        for (a.members.items) |m| {
            try m.header(a.out, true, false);
            a.offset += 46 + m.name.len;
        }
        if (a.offset > std.math.maxInt(u32)) return error.ZipTooLarge;
        const count: u16 = @intCast(a.members.items.len);
        try a.out.writeStruct(std.zip.EndRecord{
            .signature = std.zip.end_record_sig,
            .disk_number = 0,
            .central_directory_disk_number = 0,
            .record_count_disk = count,
            .record_count_total = count,
            .central_directory_size = @intCast(a.offset - start),
            .central_directory_offset = @intCast(start),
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
    const file = if (opts.archive) |path| try cwd.createFile(io, path, .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o664) }) else null;
    defer if (file) |f| f.close(io);
    var buf: [8192]u8 = undefined;
    var fw: Io.File.Writer = undefined;
    if (file) |f| fw = f.writerStreaming(io, &buf);
    var a: Archive = .{ .io = io, .alloc = arena.allocator(), .options = opts, .out = if (file != null) &fw.interface else out, .file = file };
    if (file) |f| a.archive_inode = (try f.stat(io)).inode;
    for (opts.files) |path| try a.add(path, 0);
    try a.finish();
    return 0;
}

fn want(name: Str, filters: Args) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| if (std.mem.startsWith(u8, name, filter) and (filter.len == name.len or name[filter.len] == '/')) return true;
    return false;
}

fn list(io: Io, opts: Options, out: *Io.Writer, name: Str, size: u64, time: DosTime) !void {
    if (opts.verbose == 0) return out.print("{s}\n", .{name});
    try out.print("{s:<32} {d:>10} ", .{ name, size });
    var buf: [32]u8 = undefined;
    const seconds = try std.fmt.bufPrintSentinel(&buf, "{d}", .{time.seconds(io, opts.zone)}, 0);
    _ = try @import("calendar.zig").date(io, opts.zone, &.{seconds}, out);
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

fn readMember(io: Io, alloc: Allocator, in: *Io.Reader, out: *Io.Writer, opts: Options, central: ?std.zip.Iterator.Entry) !bool {
    const signature = try in.peek(4);
    if (std.mem.eql(u8, signature, &std.zip.central_file_header_sig) or std.mem.eql(u8, signature, &std.zip.end_record_sig)) return false;
    if (!std.mem.eql(u8, signature, &std.zip.local_file_header_sig)) return error.BadHeader;
    const h = try in.takeStruct(std.zip.LocalFileHeader, .little);
    if (h.flags.encrypted) return error.UnsupportedZip;
    const name = try alloc.alloc(u8, h.filename_len);
    defer alloc.free(name);
    try in.readSliceAll(name);
    if (opts.lower) _ = std.ascii.lowerString(name, name);
    try in.discardAll(h.extra_len);
    const wanted = want(name, opts.files);
    const is_dir = std.mem.endsWith(u8, name, "/");
    const time: DosTime = .{ .time = h.last_modification_time, .date = h.last_modification_date };
    if (!opts.table and opts.verbose != 0 and wanted) std.debug.print("extracting {s}\n", .{name});
    var dest: ?@import("archive.zig").Destination = null;
    defer if (dest) |*d| d.close(io);
    var writer: Io.File.Writer = undefined;
    var buf: [8192]u8 = undefined;
    var target: ?*Io.Writer = null;
    if (wanted and !opts.table) {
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
    const size = if (central) |c| c.uncompressed_size else h.uncompressed_size;
    const stats = switch (h.compression_method) {
        .store => try stored(in, target, size),
        .deflate => try flate.inflate(alloc, in, target),
        else => return error.UnsupportedCompression,
    };
    var crc = if (central) |c| c.crc32 else h.crc32;
    var expected = size;
    if (@as(u16, @bitCast(h.flags)) & 8 != 0) {
        crc = try in.takeInt(u32, .little);
        if (crc == 0x08074b50) crc = try in.takeInt(u32, .little);
        _ = try in.takeInt(u32, .little);
        expected = try in.takeInt(u32, .little);
    }
    if (stats.size != expected or stats.crc != crc) return error.BadChecksum;
    if (central) |c| if (stats.size != c.uncompressed_size or stats.crc != c.crc32) return error.BadChecksum;
    if (dest) |*d| {
        if (target) |w| try w.flush();
        try d.finish(io, if (opts.times) time.seconds(io, opts.zone) else null, false);
    }
    if (wanted and opts.table) try list(io, opts, out, name, stats.size, time);
    return true;
}

pub fn unzip(io: Io, alloc: Allocator, zone: ?Str, argv: Args, out: *Io.Writer) !u8 {
    var opts = parse(argv, true) catch {
        std.debug.print("usage: unzip [-tsv] [-f zipfile] [file ...]\n", .{});
        return 1;
    };
    opts.zone = zone;
    const file = if (opts.archive) |path| try Io.Dir.cwd().openFile(io, path, .{}) else Io.File.stdin();
    defer if (opts.archive != null) file.close(io);
    var buf: [8192]u8 = undefined;
    if (opts.stream) {
        var source = file.readerStreaming(io, &buf);
        while (try readMember(io, alloc, &source.interface, out, opts, null)) {}
    } else {
        var source = file.reader(io, &buf);
        var entries = std.zip.Iterator.init(&source) catch {
            std.debug.print("unzip: can't seek to contents of {s}; try adding -s\n", .{opts.archive orelse "<stdin>"});
            return 1;
        };
        while (try entries.next()) |entry| {
            const name = try alloc.alloc(u8, entry.filename_len);
            defer alloc.free(name);
            try source.seekTo(entry.header_zip_offset + @sizeOf(std.zip.CentralDirectoryFileHeader));
            try source.interface.readSliceAll(name);
            if (opts.lower) _ = std.ascii.lowerString(name, name);
            if (!want(name, opts.files)) continue;
            if (opts.table) {
                try list(io, opts, out, name, entry.uncompressed_size, .{ .time = entry.last_modification_time, .date = entry.last_modification_date });
            } else {
                try source.seekTo(entry.file_offset);
                if (!try readMember(io, alloc, &source.interface, out, opts, entry)) return error.BadHeader;
            }
        }
    }
    return 0;
}

test "zip member selection requires a full path component" {
    try std.testing.expect(want("src/abc", &.{"src"}));
    try std.testing.expect(!want("src2/abc", &.{"src"}));
}
