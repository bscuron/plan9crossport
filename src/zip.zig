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
