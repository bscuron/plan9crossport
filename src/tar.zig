const std = @import("std");
const Io = std.Io;
const flate = std.compress.flate;
const meta = @import("metadata.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Header = [512]u8;
const Options = struct {
    verb: u8 = 0,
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

fn checksum(header: *const Header) u32 {
    var sum: u32 = 0;
    for (header, 0..) |b, i| sum += if (i >= 148 and i < 156) ' ' else b;
    return sum;
}

fn octal(bytes: Str) !u64 {
    return std.fmt.parseInt(u64, std.mem.trim(u8, bytes, " \x00"), 8);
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
    const index = std.mem.findScalarLast(u8, path[0..@min(156, path.len)], '/') orelse return error.NameTooLong;
    if (path.len - index - 1 > 100) return error.NameTooLong;
    fill(header[345..500], path[0..index]);
    fill(header[0..100], path[index + 1 ..]);
}

const Archive = struct {
    io: Io,
    alloc: std.mem.Allocator,
    opts: Options,
    out: *Io.Writer,
    bytes: u64 = 0,
    identities: []Io.File.INode,
    passwd: Str = "",
    groups: Str = "",

    fn writeHeader(a: *Archive, path: Str, info: Io.File.Stat) !void {
        var header: Header = @splat(0);
        const dir = info.kind == .directory;
        var buf: [257]u8 = undefined;
        const name = if (dir) try std.fmt.bufPrint(&buf, "{s}/", .{path}) else path;
        try headerName(&header, name, a.opts.posix);
        const mode: u32 = if (@import("builtin").os.tag == .windows) (if (dir) @as(u32, 0o777) else 0o666) else info.permissions.toMode() & 0o777;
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
            if (depth == a.identities.len or std.mem.findScalar(Io.File.INode, a.identities[0..depth], info.inode) != null) return error.DirectoryCycle;
            a.identities[depth] = info.inode;
            const dir = try cwd.openDir(a.io, path, .{ .iterate = true });
            defer dir.close(a.io);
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
        try a.out.splatByteAll(0, @intCast(1024 + (10240 - len % 10240) % 10240));
    }
};

fn appendOffset(io: Io, file: Io.File) !u64 {
    var pos: u64 = 0;
    var h: Header = undefined;
    while (true) {
        const n = try file.readPositionalAll(io, &h, pos);
        if (n == 0 or (n == 512 and h[0] == 0)) return pos;
        if (n != 512 or checksum(&h) != try octal(h[148..156])) return error.BadHeader;
        const size = try octal(h[124..136]);
        pos += 512 + size + padding(size);
    }
}

fn create(io: Io, alloc: std.mem.Allocator, opts: Options, out: *Io.Writer) !void {
    const cwd = Io.Dir.cwd();
    const file = if (opts.archive) |path| (if (opts.verb == 'c') try cwd.createFile(io, path, .{}) else try cwd.openFile(io, path, .{ .mode = .read_write })) else null;
    defer if (file) |f| f.close(io);
    var buf: [8192]u8 = undefined;
    var fw: Io.File.Writer = undefined;
    var pos: u64 = 0;
    if (file) |f| {
        if (opts.verb == 'r') {
            pos = try appendOffset(io, f);
            try io.vtable.fileSeekTo(io.userdata, f, pos);
        }
        fw = f.writerStreaming(io, &buf);
    }
    const target = if (file != null) &fw.interface else out;
    const zip = opts.zip and opts.verb == 'c';
    const window = try alloc.alloc(u8, if (zip) flate.max_window_len else 0);
    defer alloc.free(window);
    const encoder = if (zip) try alloc.create(flate.Compress) else null;
    defer if (encoder) |enc| alloc.destroy(enc);
    if (encoder) |enc| enc.* = try .init(target, window, .gzip, .default);
    var ancestors: [128]Io.File.INode = undefined;
    var a: Archive = .{ .io = io, .alloc = alloc, .opts = opts, .out = if (encoder) |enc| &enc.writer else target, .bytes = pos, .identities = &ancestors };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    if (opts.posix and @import("builtin").os.tag != .windows) {
        a.passwd = cwd.readFileAlloc(io, "/etc/passwd", arena.allocator(), .limited(1 << 24)) catch "";
        a.groups = cwd.readFileAlloc(io, "/etc/group", arena.allocator(), .limited(1 << 24)) catch "";
    }
    try a.finish();
    if (encoder) |enc| try enc.finish();
    try target.flush();
}

fn matches(path: Str, filters: Args) bool {
    if (filters.len == 0) return true;
    const name = std.mem.trimEnd(u8, path, "/");
    for (filters) |f| if (std.mem.startsWith(u8, name, f) and (name.len == f.len or name[f.len] == '/')) return true;
    return false;
}

fn detail(io: Io, out: *Io.Writer, opts: Options, file: std.tar.Iterator.File, mtime: u32) !void {
    var mode = "-----------".*;
    var bits = file.mode;
    if (file.kind == .directory) {
        mode[0] = 'd';
        bits |= 0o700;
    }
    for ("rwxrwxrwx", 0..) |c, i| if (bits & (@as(u32, 256) >> @intCast(i)) != 0) {
        mode[2 + i] = c;
    };
    var buf: [64]u8 = undefined;
    var date = Io.Writer.fixed(&buf);
    var sec: [16]u8 = undefined;
    const timestamp = try std.fmt.bufPrintSentinel(&sec, "{d}", .{mtime}, 0);
    _ = try @import("calendar.zig").date(io, opts.zone, &.{timestamp}, &date);
    try out.print("{s} {d:>8} {s} {s} ", .{ mode, file.size, buf[4..16], buf[24..28] });
}

fn read(io: Io, alloc: std.mem.Allocator, opts: Options, out: *Io.Writer) !void {
    const input = if (opts.archive) |path| try Io.Dir.cwd().openFile(io, path, .{}) else Io.File.stdin();
    defer if (opts.archive != null) input.close(io);
    var buf: [8192]u8 = undefined;
    var fr = input.readerStreaming(io, &buf);
    const window = try alloc.alloc(u8, if (opts.zip) flate.max_window_len else 0);
    defer alloc.free(window);
    var decoder: flate.Decompress = undefined;
    if (opts.zip) decoder = .init(&fr.interface, .gzip, window);
    var hashbuf: [8192]u8 = undefined;
    var checked = decoder.reader.hashed(flate.Container.Hasher.init(.gzip), &hashbuf);
    const reader = if (opts.zip) &checked.reader else &fr.interface;
    var names: [4096]u8 = undefined;
    var links: [4096]u8 = undefined;
    var it = std.tar.Iterator.init(reader, .{ .file_name_buffer = &names, .link_name_buffer = &links });
    while (try it.next()) |file| {
        if (!matches(file.name, opts.files)) continue;
        const mtime: u32 = @truncate(octal(it.header_buffer[136..148]) catch 0);
        if (opts.verb == 'x') {
            try extract(io, &it, file, mtime, opts);
            continue;
        }
        if (opts.verbose) try detail(io, out, opts, file, mtime);
        if (opts.relative and std.mem.startsWith(u8, file.name, "/")) try out.writeByte('.');
        if (opts.relative and std.mem.startsWith(u8, file.name, "#")) try out.writeAll("./");
        try out.print("{s}\n", .{file.name});
    }
    if (opts.zip) {
        _ = try reader.discardRemaining();
        const trailer = decoder.container_metadata.gzip;
        if (trailer.crc != checked.hasher.gzip.crc.final() or trailer.count != checked.hasher.gzip.count) return error.BadChecksum;
    }
}

pub fn run(io: Io, alloc: std.mem.Allocator, zone: ?Str, args: Args, out: *Io.Writer) !u8 {
    var opts = options(args) catch {
        std.debug.print("usage: tar {{crtx}}[PRTfgkmpuvz] [archive] file1 file2...\n", .{});
        return 1;
    };
    opts.zone = zone;
    if (opts.verb == 'c' or opts.verb == 'r') try create(io, alloc, opts, out) else try read(io, alloc, opts, out);
    return 0;
}

fn validPath(path: Str) bool {
    if (std.mem.findAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return false;
        if (@import("builtin").os.tag == .windows and !std.mem.eql(u8, part, ".") and std.mem.endsWith(u8, part, ".")) return false;
    }
    return true;
}

fn extract(io: Io, it: *std.tar.Iterator, file: std.tar.Iterator.File, mtime: u32, opts: Options) !void {
    // Resolve each parent from an open directory without following symlinks.
    // Keep absolute archive names under the chosen extraction directory.
    if (!validPath(file.name)) return error.UnsafeArchivePath;
    if (file.kind == .sym_link) {
        std.debug.print("tar: can't make (sym)link {s}\n", .{file.name});
        return;
    }
    const path = std.mem.trim(u8, file.name, "/");
    const directory = file.kind == .directory or std.mem.endsWith(u8, file.name, "/");
    const perms: Io.File.Permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(@intCast((file.mode & 0o777) | @as(u32, if (directory) 0o700 else 0)));
    var dir = Io.Dir.cwd();
    var owned = false;
    defer if (owned) dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        const last = parts.peek() == null;
        if (last and !directory) {
            if (opts.keep) {
                if (dir.statFile(io, part, .{ .follow_symlinks = false })) |_| return else |err| if (err != error.FileNotFound) return err;
            }
            var dest = try dir.createFileAtomic(io, part, .{ .permissions = perms, .replace = !opts.keep });
            defer dest.deinit(io);
            var buf: [8192]u8 = undefined;
            var writer = dest.file.writerStreaming(io, &buf);
            try it.streamRemaining(file, &writer.interface);
            try writer.flush();
            if (opts.times) try dest.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = @as(i96, mtime) * std.time.ns_per_s } } });
            if (opts.keep) try dest.link(io) else try dest.replace(io);
        } else {
            dir.createDir(io, part, if (last) perms else .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
            const next = try dir.openDir(io, part, .{ .follow_symlinks = false });
            if (owned) dir.close(io);
            dir = next;
            owned = true;
        }
    }
    if (opts.verbose) std.debug.print("{s}\n", .{path});
}

test "archive paths and prefix selection" {
    try std.testing.expect(!validPath("a/../outside"));
    try std.testing.expect(validPath("./foo/bar"));
    try std.testing.expect(matches("src/a", &.{"src"}));
    try std.testing.expect(!matches("src2/a", &.{"src"}));
}
