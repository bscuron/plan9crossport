const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;
const proto = @import("proto.zig");
const Destination = @import("archive.zig").Destination;
const is_windows = @import("builtin").os.tag == .windows;
const directory: u32 = 0x80000000;

const Options = struct {
    name: Str = "mkext",
    source: Str = "/",
    dest: ?Str = null,
    archive: bool = false,
    list: bool = false,
    verbose: bool = false,
    debug: bool = false,
    times: bool = false,
    force: bool = false,
    modes: bool = false,
    owners: bool = false,
    passwd: Str = "",
    groups: Str = "",
    block_size: usize = 1016,
    files: Args = &.{},
};

fn parse(extract: bool, argv: Args) !Options {
    var o: Options = .{};
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, j| {
            if (std.mem.findScalar(u8, if (extract) "dhvuT" else "adDvprsxzunU", flag) == null) return error.Usage;
            switch (flag) {
                'v' => o.verbose = true,
                'D' => o.debug = true,
                'h', 'x' => o.list = true,
                'a' => {
                    if (o.archive or o.dest != null) return error.ArchiveConflict;
                    o.archive = true;
                },
                'd' => if (!extract and (o.archive or o.dest != null)) return error.DestinationConflict,
                'r' => o.force = true,
                'p' => o.modes = true,
                'T' => o.times = true,
                'u', 'U' => if (extract or flag == 'U') {
                    o.owners = true;
                    o.times = true;
                    continue;
                },
                else => {},
            }
            if (std.mem.findScalar(u8, "dsznu", flag) == null) continue;
            var value: Str = arg[j..];
            if (value.len == 0) {
                if (args.len == 0) return error.Usage;
                value = args[0];
                args = args[1..];
            }
            switch (flag) {
                'd' => {
                    if (extract and value.len >= 8192) return error.DestinationTooLong;
                    o.dest = value;
                },
                's' => o.source = value,
                'z' => {
                    const size = @import("strtol.zig").atoi(value);
                    if (size <= 8) return error.Usage;
                    o.block_size = @intCast(size - 8);
                },
                else => {},
            }
            break;
        }
    }
    if (!extract and args.len == 0) return error.Usage;
    o.files = args;
    return o;
}

fn quoted(w: *Io.Writer, s: Str) !void {
    if (std.mem.findAny(u8, s, "\t\n\r '") == null and s.len != 0) return w.writeAll(s);
    try w.writeByte('\'');
    for (s) |c| {
        if (c == '\'') try w.writeByte(c);
        try w.writeByte(c);
    }
    try w.writeByte('\'');
}

const Header = struct {
    path: Str,
    mode: u32,
    uid: Str,
    gid: Str,
    mtime: u32,
    size: u64,
    fn write(h: Header, w: *Io.Writer) !void {
        try quoted(w, h.path);
        try w.print(" {o} ", .{h.mode});
        try quoted(w, h.uid);
        try w.writeByte(' ');
        try quoted(w, h.gid);
        try w.print(" {d} {d}\n", .{ h.mtime, h.size });
    }
    fn read(line: []u8) !Header {
        var fields: [6]Str = undefined;
        var i: usize = 0;
        for (&fields) |*field| {
            while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
            if (i == line.len) return error.ShortHeader;
            const start = i;
            var end = i;
            var quote = false;
            while (i < line.len) : (i += 1) {
                const c = line[i];
                if (c == '\'') {
                    if (!quote or i + 1 == line.len or line[i + 1] != '\'') {
                        quote = !quote;
                        continue;
                    }
                    i += 1;
                }
                if (!quote and (c == ' ' or c == '\t')) break;
                line[end] = c;
                end += 1;
            }
            if (quote) return error.ShortHeader;
            field.* = line[start..end];
        }
        return .{ .path = fields[0], .mode = try std.fmt.parseInt(u32, fields[1], 8), .uid = fields[2], .gid = fields[3], .mtime = try std.fmt.parseInt(u32, fields[4], 10), .size = try std.fmt.parseInt(u64, fields[5], 10) };
    }
};

fn selected(name: Str, filters: Args) bool {
    if (filters.len == 0) return true;
    for (filters) |prefix| if (std.mem.startsWith(u8, name, prefix) and (name.len == prefix.len or name[prefix.len] == '/')) return true;
    return false;
}

fn perms(mode: u32) Io.File.Permissions {
    if (is_windows) return if (mode & directory != 0) .default_dir else .default_file;
    return .fromMode(@intCast(mode & 0o777));
}

fn numericId(db: Str, name: Str) ?u32 {
    var lines = std.mem.tokenizeScalar(u8, db, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        if (!std.mem.eql(u8, fields.next().?, name)) continue;
        _ = fields.next();
        return std.fmt.parseInt(u32, fields.next() orelse return null, 10) catch null;
    }
    return std.fmt.parseInt(u32, name, 10) catch null;
}

fn metadata(io: Io, dest: *Destination, o: Options, h: Header) !void {
    if (dest.file == null and !dest.owned) return;
    if (!is_windows) {
        const uid = if (o.owners) numericId(o.passwd, h.uid) else null;
        const gid = if (o.owners) numericId(o.groups, h.gid) else null;
        if (o.owners and (uid == null or gid == null)) std.debug.print("unknown owner for {s}: {s} {s}\n", .{ h.path, h.uid, h.gid });
        if (dest.file) |f| {
            if (uid != null or gid != null) try f.file.setOwner(io, uid, gid);
            try f.file.setPermissions(io, perms(h.mode));
        } else {
            const dir = try dest.dir.openDir(io, ".", .{ .iterate = true });
            defer dir.close(io);
            if (uid != null or gid != null) try dir.setOwner(io, uid, gid);
            try dir.setPermissions(io, perms(h.mode));
        }
    }
    if (dest.file == null and o.times) try dest.setExistingMtime(io, h.mtime);
}

// gettokens retains quotes on the owner and group. C only unquotes
// the path and reads numeric prefixes with strtoul/strtoull. Keep
// permissive listing separate from member validation during extraction.
fn listEntry(a: Allocator, o: Options, line: []u8, out: *Io.Writer) !u64 {
    var fields: [6]Str = undefined;
    if (@import("fields.zig").gettokens(line, &fields, " \t") != fields.len) return error.ShortHeader;
    const path = try @import("quote.zig").unquotestrdup(a, fields[0]);
    defer a.free(path);
    const num = @import("strtol.zig");
    const size = num.unsignedDecimal(fields[5]).value;
    if (!selected(path, o.files)) return size;
    var buf: [2 * 8192]u8 = undefined;
    const display = try std.fmt.bufPrint(&buf, "{s}{s}", .{ o.dest orelse "", path });
    try quoted(out, display);
    try out.print(" {o} ", .{num.unsignedOctal(fields[1]).value});
    try quoted(out, fields[2]);
    try out.writeByte(' ');
    try quoted(out, fields[3]);
    try out.print(" {d} {d}\n", .{ num.unsignedDecimal(fields[4]).value, size });
    return size;
}

fn unpack(io: Io, a: Allocator, root: Io.Dir, o: Options, in: *Io.Reader, out: *Io.Writer) !u8 {
    while (true) {
        // Brdline only yields records terminated by a newline.
        const record = in.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.StreamTooLong => break,
            else => return err,
        };
        const bytes = record[0 .. record.len - 1];
        const raw = if (o.list) std.mem.sliceTo(bytes, 0) else bytes;
        if (std.mem.eql(u8, raw, "end of archive")) {
            std.debug.print("done\n", .{});
            return 0;
        }
        var line: [8192]u8 = undefined;
        if (raw.len > line.len) return error.BadHeader;
        @memcpy(line[0..raw.len], raw);
        const member = line[0..raw.len];
        if (o.list) {
            const size = listEntry(a, o, member, out) catch |err| switch (err) {
                error.ShortHeader => {
                    try mkextNotice(io, o.name, "too few fields in file header", null);
                    continue;
                },
                else => return err,
            };
            try in.discardAll64(size);
            continue;
        }
        const h = Header.read(member) catch |err| switch (err) {
            error.ShortHeader => {
                try mkextNotice(io, o.name, "too few fields in file header", null);
                continue;
            },
            else => return err,
        };
        if (!selected(h.path, o.files)) {
            try in.discardAll64(h.size);
            continue;
        }
        var pathbuf: [2 * 8192]u8 = undefined;
        const display = try std.fmt.bufPrint(&pathbuf, "{s}{s}", .{ o.dest orelse "", h.path });
        const dir = h.mode & directory != 0;
        var dest = try Destination.openAt(io, root, h.path, dir, perms(h.mode), false);
        defer dest.close(io);
        if (dir) {
            if (h.size != 0) return error.BadHeader;
            try metadata(io, &dest, o, h);
            continue;
        }
        if (o.verbose) {
            try out.writeAll("x ");
            try quoted(out, display);
            try out.print(" {d} bytes\n", .{h.size});
        }
        const file = dest.file orelse return error.BadName;
        var buf: [8192]u8 = undefined;
        var writer = file.file.writerStreaming(io, &buf);
        in.streamExact64(&writer.interface, h.size) catch |err| switch (err) {
            error.EndOfStream => {
                // mkext error() exits successfully. Leave the incomplete
                // atomic file unpublished when unwinding.
                try mkextNotice(io, o.name, "premature eof reading ", display);
                return 0;
            },
            else => return err,
        };
        try writer.flush();
        try metadata(io, &dest, o, h);
        try dest.finish(io, if (o.times) h.mtime else null, false);
    }
    std.debug.print("premature end of archive\n", .{});
    return 1;
}

const Builder = struct {
    io: Io,
    a: Allocator,
    root: Io.Dir,
    o: Options,
    out: *Io.Writer,
    err: *Io.Writer,
    buffer: []u8,
    trace: ?*proto.MkfsTrace = null,

    fn emit(b: *Builder, path: Str, e: *proto.Entry) !void {
        const opts = b.o;
        if (opts.list) {
            // Only -a initializes the listing output. -xd still walks
            // the prototype but neither copies nor prints the entries.
            if (!opts.archive) return;
            try quoted(b.out, path);
            try b.out.print("\t{d}\t{d}\n", .{ e.mtime, if (e.directory()) 0 else e.size });
            return;
        }
        if (std.mem.findScalar(u8, path, '\n') != null or std.mem.eql(u8, e.name, ".")) return error.BadName;
        const h = Header{ .path = path, .mode = e.mode, .uid = e.uid, .gid = e.gid, .mtime = e.mtime, .size = e.size };
        var dest: ?Destination = null;
        defer if (dest) |*d| d.close(b.io);
        if (!opts.archive) {
            dest = try Destination.openAt(b.io, b.root, path, e.directory(), perms(e.mode), false);
            if (e.directory() and !dest.?.created and !opts.force and !opts.modes) {
                const info = try dest.?.dir.stat(b.io);
                if (info.mtime.toSeconds() >= e.mtime) return;
            }
            if (!opts.force and !e.directory()) {
                const base = (dest.?.file orelse return error.BadName).dest_sub_path;
                const previous = dest.?.dir.statFile(b.io, base, .{ .follow_symlinks = false }) catch null;
                if (previous) |info| if (info.kind == .file and info.mtime.toSeconds() >= e.mtime) {
                    if (opts.modes) {
                        if (!is_windows) try dest.?.dir.setFilePermissions(b.io, base, perms(e.mode), .{ .follow_symlinks = false });
                        try dest.?.setExistingMtime(b.io, h.mtime);
                    }
                    return;
                };
            }
        }
        if (opts.verbose) {
            try quoted(b.err, path);
            try b.err.writeByte('\n');
        }
        if (opts.archive) try h.write(b.out);
        if (e.directory()) {
            if (dest) |*d| try metadata(b.io, d, opts, h);
            return;
        }
        const file = try Io.Dir.cwd().openFile(b.io, e.source, .{});
        defer file.close(b.io);
        var off: u64 = 0;
        while (off < e.size) {
            const chunk = b.buffer[0..@intCast(@min(b.buffer.len, e.size - off))];
            const n = try file.readPositionalAll(b.io, chunk, off);
            @memset(chunk[n..], 0);
            if (opts.archive) try b.out.writeAll(chunk) else if (!std.mem.allEqual(u8, chunk, 0)) try dest.?.file.?.file.writePositionalAll(b.io, chunk, off);
            off += chunk.len;
        }
        if (dest) |*d| {
            try d.file.?.file.setLength(b.io, e.size);
            try metadata(b.io, d, opts, h);
            try d.finish(b.io, e.mtime, false);
        }
    }
    fn walk(b: *Builder, prefix: Str, parent: *proto.Entry) anyerror!void {
        for (parent.children.items) |e| {
            const name = try std.fmt.allocPrint(b.a, "{s}/{s}", .{ prefix, e.name });
            if (b.trace) |trace| try trace.writeNext(b.err);
            try b.emit(name, e);
            if (e.directory()) try b.walk(name, e);
        }
    }
};

fn mkextNotice(io: Io, name: Str, message: Str, path: ?Str) !void {
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    const w = &stderr.interface;
    try quoted(w, name);
    try w.print(": {s}", .{message});
    if (path) |file| try quoted(w, file);
    try w.writeByte('\n');
}

pub fn run(io: Io, a: Allocator, env: *const Env, name: Str, extract: bool, args: Args, out: *Io.Writer) !u8 {
    var opts = parse(extract, args) catch |err| {
        if (!extract) {
            switch (err) {
                error.ArchiveConflict => std.debug.print("cannot use -a with -d\n", .{}),
                error.DestinationConflict => std.debug.print("cannot use -d with -a\n", .{}),
                else => {},
            }
            std.debug.print("usage: mkfs [-aprvx] [-d root] [-n name] [-s source] [-u users] [-z n] proto ...\n", .{});
            return 1;
        }
        if (err == error.DestinationTooLong) {
            try mkextNotice(io, name, "destination fs name too long\n", null);
            return 0;
        }
        std.debug.print("usage: mkext [-h] [-u] [-v] [-d dest-fs] [file ...]\n", .{});
        return 1;
    };
    opts.name = name;
    if (!extract and !opts.archive and opts.dest == null) {
        std.debug.print("{s}: no kfs: use -a or -d\n", .{name});
        return 1;
    }
    if (!extract) opts.times = true;
    var ids = std.heap.ArenaAllocator.init(a);
    defer ids.deinit();
    if (opts.owners and !opts.list and !opts.archive) {
        if (is_windows) return error.OwnerChangesUnsupported;
        opts.passwd = Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", ids.allocator(), .limited(1 << 24)) catch "";
        opts.groups = Io.Dir.cwd().readFileAlloc(io, "/etc/group", ids.allocator(), .limited(1 << 24)) catch "";
    }
    var root = Io.Dir.cwd();
    const opened = opts.dest != null and !opts.list;
    if (opened) root = try root.createDirPathOpen(io, opts.dest.?, .{});
    defer if (opened) root.close(io);
    if (extract) {
        var buf: [16384]u8 = undefined;
        var reader = Io.File.stdin().readerStreaming(io, &buf);
        return unpack(io, a, root, opts, &reader.interface, out);
    }
    const buf = try a.alloc(u8, opts.block_size);
    defer a.free(buf);
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    var status: u8 = 0;
    for (opts.files) |path| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const alloc = arena.allocator();
        try stderr.interface.writeAll("processing ");
        try quoted(&stderr.interface, path);
        try stderr.interface.writeByte('\n');
        const spec = Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 26)) catch {
            try stderr.interface.writeAll("mkfs: can't open ");
            try quoted(&stderr.interface, path);
            try stderr.interface.writeAll(": skipping\n");
            status = 1;
            continue;
        };
        // Brdline only returns complete prototype records.
        const end = if (std.mem.findScalarLast(u8, spec, '\n')) |i| i + 1 else 0;
        var trace = proto.MkfsTrace{ .file = path, .text = .init(alloc), .debug = opts.debug, .list = opts.list };
        const top = try proto.mkfsProto(io, alloc, env, opts.source, spec[0..end], &trace);
        var b = Builder{ .io = io, .a = alloc, .root = root, .o = opts, .out = out, .err = &stderr.interface, .buffer = buf, .trace = &trace };
        try b.walk("", top);
        try trace.writeNext(&stderr.interface);
    }
    try stderr.interface.writeAll("file system made\n");
    if (opts.archive and status == 0) try out.writeAll("end of archive\n");
    return status;
}

test "mkfs quotes and parses words with blanks and apostrophes" {
    const t = std.testing;
    var buf: [1024]u8 = undefined;
    var writer = Io.Writer.fixed(&buf);
    const h = Header{ .path = "/it's here", .mode = 0o640, .uid = "u", .gid = "staff", .mtime = 3, .size = 0 };
    try h.write(&writer);
    try t.expectEqualStrings("'/it''s here' 640 u staff 3 0\n", writer.buffered());
    const parsed = try Header.read(buf[0 .. writer.end - 1]);
    try t.expectEqualStrings(h.path, parsed.path);
    try t.expectEqual(0o640, parsed.mode);
    try t.expect(!selected("/dir2/a", &.{"/dir"}));
}

test "mkfs restores nested directory times and updates existing files without replacing data" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var in = Io.Reader.fixed("/a/dir 20000000755 u g 1234567890 0\n/a/file 644 u g 1234567891 3\nabcend of archive\n");
    try t.expectEqual(0, try unpack(t.io, t.allocator, tmp.dir, .{ .times = true }, &in, &out));
    try t.expectEqual(1234567890, (try tmp.dir.statFile(t.io, "a/dir", .{})).mtime.toSeconds());

    var scratch: [32]u8 = undefined;
    var builder = Builder{ .io = t.io, .a = t.allocator, .root = tmp.dir, .o = .{ .modes = true }, .out = &out, .err = &out, .buffer = &scratch };
    var entry = proto.Entry{ .name = "file", .source = "unused", .mode = 0o644, .size = 0, .mtime = 1000000000, .uid = "u", .gid = "g" };
    try builder.emit("/a/file", &entry);
    try t.expectEqual(entry.mtime, (try tmp.dir.statFile(t.io, "a/file", .{})).mtime.toSeconds());
    try t.expectEqualStrings("abc", try tmp.dir.readFile(t.io, "a/file", &scratch));
}

test "mkext listing continues after short headers and preserves quoted owner tokens" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var input = Io.Reader.fixed("bad header\n'/a b' 0777x 'user a' 'group b' -1 2 bytes\nxyend of archive\n");
    const opts = try parse(true, &.{ "-hTvdroot", "--" });
    try t.expectEqual(0, try unpack(t.io, t.allocator, tmp.dir, opts, &input, &out.writer));
    try t.expectEqualStrings("'root/a b' 777 '''user a''' '''group b''' 18446744073709551615 2\n", out.written());
    var partial = Io.Reader.fixed("end of archive");
    try t.expectEqual(1, try unpack(t.io, t.allocator, tmp.dir, opts, &partial, &out.writer));
    const too_long: [8192:0]u8 = @splat('x');
    try t.expectError(error.DestinationTooLong, parse(true, &.{ "-d", &too_long }));
}

test "mkext premature eof leaves the previous file intact and traversal is still rejected" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "small test", .data = "older" });
    var input = Io.Reader.fixed("'/small test' 644 sys sys 1 5\nab");
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try t.expectEqual(0, try unpack(t.io, t.allocator, tmp.dir, .{ .verbose = true }, &input, &out));
    try t.expectEqualStrings("x '/small test' 5 bytes\n", out.buffered());
    var contents: [64]u8 = undefined;
    try t.expectEqualStrings("older", try tmp.dir.readFile(t.io, "small test", &contents));
    var traversal = Io.Reader.fixed("bad\n'/../bad path' 644 sys sys 1 0\nend of archive\n");
    try t.expectError(error.UnsafeArchivePath, unpack(t.io, t.allocator, tmp.dir, .{}, &traversal, &out));
}
