// Serve Plan 9 font descriptors and generated 32-rune subfonts.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;
const Args = []const [:0]const u8;
const draw = @import("draw.zig");
const mem = @import("memdraw.zig");
const font = @import("font.zig");
const lib = @import("lib9p.zig");
const p = @import("ninep.zig");
const strtol = @import("strtol.zig");
const Msg = p.Message;
const sizes = [_]u8{ 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 22, 24, 28 };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Face = struct {
    name: Str,
    source: font.Font = undefined,
    disk: ?struct { a: Alloc, io: Io, path: Str, index: usize = 0 } = null,
    blocks: []const u21 = &.{},
    fn load(f: *Face) !void {
        const d = f.disk orelse return;
        const source = try font.Font.openIndex(d.io, d.a, d.path, d.index);
        f.* = try init(d.a, f.name, source);
    }
    fn less(_: void, l: Face, r: Face) bool {
        return std.mem.lessThan(u8, l.name, r.name);
    }
    fn init(a: Alloc, name: Str, source: font.Font) !Face {
        var map = std.StaticBitSet(0x110000 / 32).empty;
        for (source.ranges) |range| {
            if (range.low > 0x10ffff) continue;
            map.setRangeValue(.{ .start = range.low / 32, .end = @as(usize, @min(range.high, 0x10ffff)) / 32 + 1 }, true);
        }
        const blocks = try a.alloc(u21, map.count());
        var iter = map.iterator(.{});
        for (blocks) |*b| b.* = @intCast(iter.next().? * 32);
        return .{ .name = name, .source = source, .blocks = blocks };
    }
    fn lineHeight(f: *Face, size: i32) i32 {
        if (f.source.outline) |t| return t.metricsAt(size).height;
        return size;
    }
    fn ascent(f: *Face, size: i32) i32 {
        if (f.source.outline) |t| return t.metricsAt(size).ascent;
        return scale(f.source.ascent, size, f.source.height);
    }
    fn descriptor(f: *Face, w: *Io.Writer, size: i32) !void {
        try w.print("{d:>11} {d:>11}\n", .{ unsigned(f.lineHeight(size)), unsigned(f.ascent(size)) });
        for (f.blocks) |lo| try w.print("0x{x:0>6} 0x{x:0>6} x{x:0>6}.bit\n", .{ lo, lo + 31, lo });
    }
    fn subfont(f: *Face, a: Alloc, w: *Io.Writer, size: i32, aa: bool, lo: u21) !void {
        if (f.source.outline) |t| {
            const sf = try t.pointBlock(a, lo, size, aa);
            defer a.free(sf.table);
            var image = sf.bits;
            defer image.deinit();
            return pack(w, image, image.r.max.y, sf.ascent, sf.table);
        }
        const height = f.source.height;
        var glyphs: [32]?font.Glyph = undefined;
        var table: [33 * 6]u8 = @splat(0);
        var x: i32 = 0;
        for (&glyphs, 0..) |*g, i| {
            const ch = table[i * 6 ..];
            std.mem.writeInt(u16, ch[0..2], @intCast(x), .little);
            g.* = try f.source.glyphExact(lo + @as(u21, @intCast(i)));
            const glyph = g.* orelse continue;
            const top = scale(glyph.baseline + glyph.rect.min.y, size, height);
            const bottom = scale(glyph.baseline + glyph.rect.max.y, size, height);
            ch[2] = @intCast(std.math.clamp(top, 0, size));
            ch[3] = @intCast(std.math.clamp(bottom, 0, size));
            ch[4] = @bitCast(std.math.lossyCast(i8, scale(glyph.bearing, size, height)));
            ch[5] = std.math.lossyCast(u8, @max(1, scale(glyph.advance, size, height)));
            const width = glyph.rect.max.x - glyph.rect.min.x;
            if (width != 0) x += @max(1, scale(width, size, height));
            if (x > 65535) return error.BadSubfont;
        }
        std.mem.writeInt(u16, table[192..194], @intCast(x), .little);
        var bits = try mem.Image.init(a, draw.Rect(0, 0, @max(1, x), size), if (aa) draw.GREY8 else draw.GREY1);
        defer bits.deinit();
        for (glyphs, 0..) |maybe, i| {
            const g = maybe orelse continue;
            const ch = table[i * 6 ..];
            const start: i32 = std.mem.readInt(u16, ch[0..2], .little);
            const end: i32 = std.mem.readInt(u16, ch[6..8], .little);
            const top = scale(g.baseline + g.rect.min.y, size, height);
            const bottom = scale(g.baseline + g.rect.max.y, size, height);
            var y: i32 = ch[2];
            while (y < ch[3]) : (y += 1) {
                var px = start;
                while (px < end) : (px += 1) {
                    const steps: i32 = if (aa) 4 else 1;
                    var sum: u32 = 0;
                    for (0..@intCast(steps)) |sy| for (0..@intCast(steps)) |sx| {
                        const u = sample(px - start, end - start, g.rect.max.x - g.rect.min.x, @intCast(sx), steps);
                        const v = sample(y - top, bottom - top, g.rect.max.y - g.rect.min.y, @intCast(sy), steps);
                        sum += g.image.rgba(draw.addpt(g.rect.min, draw.Pt(u, v))) >> 24;
                    };
                    bits.put(draw.Pt(px, y), if (aa) (sum + 8) / 16 else @intFromBool(sum >= 128));
                }
            }
        }
        try pack(w, bits, size, f.ascent(size), &table);
    }
    fn pack(w: *Io.Writer, bits: mem.Image, size: i32, baseline: i32, table: Str) !void {
        const aa = bits.depth == 8;
        try w.print("{s:>11} {d:>11} {d:>11} {d:>11} {d:>11} ", .{ if (aa) @as(Str, "k8") else "k1", 0, 0, unsigned(bits.r.max.x), unsigned(size) });
        try w.writeAll(bits.data);
        try w.print("{d:>11} {d:>11} {d:>11} ", .{ 32, unsigned(size), unsigned(baseline) });
        try w.writeAll(table);
    }
};
fn unsigned(n: i32) u32 {
    return @intCast(n);
}
fn scale(value: i32, size: i32, height: i32) i32 {
    return @divFloor(value * size + @divTrunc(height, 2), height);
}
fn sample(i: i32, n: i32, source: i32, offset: i32, steps: i32) i32 {
    return @intCast(@divTrunc(((@as(i64, i) * steps + offset) * 2 + 1) * source, 2 * n * steps));
}
const Kind = enum(u4) { root, face, size, descriptor, subfont };
const Path = struct {
    kind: Kind = .root,
    face: u16 = 0,
    size: u8 = 0,
    aa: bool = false,
    block: u35 = 0,

    fn firstRune(path: Path) u32 {
        // QRANGE uses only the low 24 bits of the field.
        return @as(u32, @truncate(path.block & 0xffffff)) * 32;
    }
    fn isDir(path: Path) bool {
        return @backingInt(path.kind) < 3;
    }
    fn qid(path: Path) p.Qid {
        return .{ .kind = if (path.isDir()) 128 else 0, .path = @as(u64, @backingInt(path.kind)) | (@as(u64, path.face) << 4) | (@as(u64, path.size) << 20) | (@as(u64, @intFromBool(path.aa)) << 28) | (@as(u64, path.block) << 29) };
    }
    fn stat(path: Path, faces: []Face, buf: *[16]u8) p.Stat {
        const name: Str = switch (path.kind) {
            .root => "/",
            .face => faces[path.face].name,
            .size => std.fmt.bufPrint(buf, "{d}{s}", .{ path.size, if (path.aa) @as(Str, "a") else "" }) catch unreachable,
            .descriptor => "font",
            .subfont => std.fmt.bufPrint(buf, "x{x:0>6}.bit", .{path.firstRune()}) catch unreachable,
        };
        return .{ .qid = path.qid(), .name = name, .uid = "font", .gid = "font", .mode = if (path.isDir()) 0x80000000 | 0o555 else 0o444, .length = if (path.kind == .descriptor) 24 + 30 * faces[path.face].blocks.len else 0 };
    }
    fn walk1(faces: []Face, path: *Path, name: Str) !?Str {
        // xwalk1 only treats ".." specially. The local -p interface
        // also accepts "." to print the listing of a directory.
        if (eq(name, ".")) return "file not found";
        path.* = path.walk(faces, name) catch return "file not found";
        return null;
    }
    fn walk(path: Path, faces: []Face, name: Str) !Path {
        if (!path.isDir()) return error.NotDir;
        if (eq(name, ".")) return path;
        if (eq(name, "..")) return if (path.kind == .size) .{ .kind = .face, .face = path.face } else .{};
        switch (path.kind) {
            .root => for (faces, 0..) |f, i| {
                if (eq(name, f.name)) return .{ .kind = .face, .face = @intCast(i) };
            },
            .face => {
                const parsed = strtol.signedDecimal(name);
                const n: u32 = @truncate(parsed.value);
                if (n == 0 or (parsed.rest.len != 0 and !eq(parsed.rest, "a"))) return error.FileNotFound;
                try faces[path.face].load();
                // qpath shifts the signed int before widening to vlong.
                // Preserve bits that spill into the antialias and range fields.
                const shifted: i32 = @bitCast(n << 20);
                const high: u64 = @bitCast(@as(i64, shifted));
                return .{
                    .kind = .size,
                    .face = path.face,
                    .size = @truncate(n),
                    .aa = n & 0x100 != 0 or parsed.rest.len != 0,
                    .block = @truncate(high >> 29),
                };
            },
            .size => {
                var dest = path;
                if (eq(name, "font")) {
                    dest.kind = .descriptor;
                    return dest;
                }
                if (name.len < 11 or name[0] != 'x') return error.FileNotFound;
                const parsed = strtol.unsignedHex(name[1..]);
                const width = name.len - 1 - parsed.rest.len;
                if (width < 6 or (width > 6 and name[1] == '0') or !eq(parsed.rest, ".bit")) return error.FileNotFound;
                const lo: u32 = @truncate(parsed.value);
                if (lo >= 0x110000 or lo % 32 != 0) return error.FileNotFound;
                if (std.mem.findScalar(u21, faces[path.face].blocks, @intCast(lo)) == null) return error.FileNotFound;
                return path.subfontPath(lo);
            },
            else => unreachable,
        }
        return error.FileNotFound;
    }
    fn subfontPath(path: Path, lo: u32) Path {
        var dest = path;
        dest.kind = .subfont;
        dest.block +%= lo / 32;
        return dest;
    }
    fn read(path: Path, data: Str, offset: u64, count: u32) Str {
        if (path.kind != .subfont) return lib.readBuf(data, offset, count);
        // xread serves one section per call. Face.pack always emits a
        // five-field image header and a fixed 32-glyph metrics trailer.
        const header = 5 * 12;
        const metrics = data.len - (3 * 12 + 6 * (32 + 1));
        if (offset < header) return lib.readStr(data[0..header], offset, count);
        if (offset < metrics) return lib.readBuf(data[header..metrics], offset - header, count);
        return lib.readBuf(data[metrics..], offset - metrics, count);
    }
    fn write(path: Path, faces: []Face, a: Alloc, w: *Io.Writer) !void {
        switch (path.kind) {
            .descriptor => try faces[path.face].descriptor(w, path.size),
            .subfont => {
                const lo = path.firstRune();
                if (lo >= 0x110000 or path.size == 0) return error.BadSubfont;
                try faces[path.face].subfont(a, w, path.size, path.aa, @intCast(lo));
            },
            else => unreachable, // directory reads use Directory.next
        }
    }
};
const Directory = struct {
    path: Path,
    faces: []Face,
    buf: [16]u8 = undefined,
    fn next(d: *Directory, i: usize) ?p.Stat {
        var child = d.path;
        switch (d.path.kind) {
            .root => {
                if (i >= d.faces.len) return null;
                child.kind = .face;
                child.face = @intCast(i);
            },
            .face => {
                if (i / 2 >= sizes.len) return null;
                child.kind = .size;
                child.size = sizes[i / 2];
                child.aa = i % 2 == 1;
            },
            .size => {
                const blocks = d.faces[child.face].blocks;
                if (i > blocks.len) return null;
                child.kind = if (i == 0) .descriptor else .subfont;
                if (i > 0) child.block +%= blocks[i - 1] / 32;
            },
            else => return null,
        }
        return child.stat(d.faces, &d.buf);
    }
};
const Host = struct {
    io: Io,
    a: Alloc,
    faces: []Face,
    mutex: Io.Mutex = .init,
    debug: bool = false,
    // Like fontsrv's fake Srv, drive xread locally without a transport.
    fn dump(h: *Host, name: Str, marker: bool, out: *Io.Writer, err: *Io.Writer) !u8 {
        var path = Path{};
        var parts = std.mem.tokenizeScalar(u8, name, '/');
        while (parts.next()) |part| {
            if (eq(part, ".")) continue;
            if (try Path.walk1(h.faces, &path, part)) |reason| {
                const end = @intFromPtr(part.ptr) - @intFromPtr(name.ptr) + part.len;
                try err.print("{s}: {s}\n", .{ name[0..end], reason });
                return 1;
            }
        }
        var session_state = Session.init(h);
        defer session_state.reset();
        const ref = (try session_state.fids.alloc(1)).?;
        ref.value.path = path;
        ref.close();
        var read = Msg{ .kind = .Tread, .fid = 1, .count = 4096 };
        while (true) {
            const reply = try session_state.dispatch(&read, null);
            if (reply.kind == .Rerror) {
                try err.print("reading {s}: {s}\n", .{ name, reply.ename });
                return 1;
            }
            if (reply.data.len == 0) return 0;
            if (marker and read.offset == 0) try out.writeByte(1);
            read.offset += reply.data.len;
            if (!path.isDir()) {
                try out.writeAll(reply.data);
                continue;
            }
            var entries = reply.data;
            while (entries.len > 0) {
                const len = 2 + @as(usize, std.mem.readInt(u16, entries[0..2], .little));
                const entry = try p.Stat.decode(entries[0..len]);
                try out.print("{s}{s}\n", .{ entry.name, if (entry.mode & 0x80000000 != 0) @as(Str, "/") else "" });
                entries = entries[len..];
            }
        }
    }

    fn session(h: *Host, in: *Io.Reader, out: *Io.Writer) !void {
        var s = Session.init(h);
        var server = Server.init(h.io, h.a, out);
        defer server.deinit();
        if (h.debug) server.debug_name = "fontsrv";
        try server.serve(in, &s, .{ .dispatch = Session.handle, .end = Session.end });
    }
};
const Fid = struct {
    path: Path = .{},
    state: lib.ReadOnlyFid = .{},
    data: ?[]u8 = null,
    fn destroy(f: *Pool.Fid) void {
        if (f.value.data) |d| f.allocator.free(d);
    }
};
fn failure(s: Str) Msg {
    return .{ .kind = .Rerror, .ename = s };
}
const Pool = lib.FidPool(Fid);
const Server = lib.Responder(Pool.Fid);
const Session = struct {
    h: *Host,
    fids: Pool,
    limit: u32 = lib.max_frame,
    buf: [lib.max_frame]u8 = undefined,
    fn init(h: *Host) Session {
        return .{ .h = h, .fids = .{ .io = h.io, .allocator = h.a, .destroy = Fid.destroy } };
    }
    fn reset(s: *Session) void {
        s.fids.deinit();
    }
    fn end(s: *Session, _: *Server) void {
        s.reset();
    }
    fn handle(s: *Session, server: *Server, req: *Server.Request, t: *const Msg) !?Msg {
        // Faces are shared. Release their lock before writing the response.
        try s.h.mutex.lock(s.h.io);
        defer s.h.mutex.unlock(s.h.io);
        s.limit = server.limit;
        return try s.dispatch(t, req);
    }
    fn dispatch(s: *Session, t: *const Msg, request: ?*Server.Request) !Msg {
        const a = s.h.a;
        const faces = s.h.faces;
        switch (t.kind) {
            .Tauth => return try lib.rejectAuth(&s.fids, request, t, "fontsrv"),
            .Tflush => return .{ .kind = .Rflush },
            .Tattach => return try lib.attachRoot(&s.fids, request, t, (Path{}).qid(), null),
            else => {},
        }
        const ref = s.fids.lookup(t.fid) orelse return failure("unknown fid");
        defer ref.close();
        if (request) |req| req.value.fid = ref.retain();
        const f = &ref.value;
        if (f.state.check(t, f.path.isDir())) |reason| return failure(reason);
        switch (t.kind) {
            .Twalk => {
                if (t.fid == t.newfid and t.nwalk == 0) return .{ .kind = .Rwalk };
                const clone = if (t.newfid == t.fid) null else try s.fids.alloc(t.newfid) orelse return failure("duplicate fid");
                var complete = false;
                defer if (clone) |new| {
                    if (!complete) s.fids.remove(t.newfid).?.close();
                    new.close();
                };
                var path: Path = undefined;
                const r = try lib.walkAndClone(t, f.path, &path, faces, .{ .walk1 = Path.walk1, .qid = Path.qid });
                if (r.kind == .Rerror or r.nwalk != t.nwalk) return r;
                (clone orelse ref).value = .{ .path = path };
                complete = true;
                return r;
            },
            .Tstat => {
                var name: [16]u8 = undefined;
                return .{ .kind = .Rstat, .stat = try f.path.stat(faces, &name).encode(&s.buf) };
            },
            .Topen => {
                return .{ .kind = .Ropen, .qid = f.path.qid() };
            },
            .Tread => {
                const count = lib.ReadOnlyFid.readCount(t.count, s.limit);
                if (f.path.isDir()) {
                    var listing = Directory{ .path = f.path, .faces = faces };
                    return .{ .kind = .Rread, .data = f.state.dir.read(t.offset, s.buf[0..count], &listing, Directory.next) catch return failure("bad offset") };
                }
                if (f.data == null) {
                    var w = Io.Writer.Allocating.init(a);
                    defer w.deinit();
                    f.path.write(faces, a, &w.writer) catch return failure("cannot load font");
                    f.data = try w.toOwnedSlice();
                }
                return .{ .kind = .Rread, .data = f.path.read(f.data.?, t.offset, count) };
            },
            .Tclunk, .Tremove => {
                s.fids.remove(t.fid).?.close();
                return if (t.kind == .Tclunk) .{ .kind = .Rclunk } else failure("remove prohibited");
            },
            else => return failure("permission denied"),
        }
    }
};
fn discover(io: Io, a: Alloc, faces: *std.ArrayList(Face), path: Str, depth: u8) !void {
    const dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory and depth > 0) {
            try discover(io, a, faces, try std.fs.path.join(a, &.{ path, entry.name }), depth - 1);
        }
        if (entry.kind != .file or faces.items.len >= 65536) continue;
        const n = entry.name;
        if (std.ascii.endsWithIgnoreCase(n, ".ttf") or std.ascii.endsWithIgnoreCase(n, ".ttc") or std.ascii.endsWithIgnoreCase(n, ".otf")) {
            const file = try std.fs.path.join(a, &.{ path, n });
            const names = @import("ttf.zig").names(io, a, file) catch continue;
            for (names) |entry_name| {
                if (faces.items.len >= 65536) break;
                for (faces.items) |face| {
                    if (eq(face.name, entry_name.name)) break;
                } else try faces.append(a, .{ .name = entry_name.name, .disk = .{ .a = a, .io = io, .path = file, .index = entry_name.index } });
            }
            continue;
        }
        const suffix: usize = if (std.mem.endsWith(u8, n, ".pcf.gz")) 7 else if (std.mem.endsWith(u8, n, ".pcf")) 4 else continue;
        const name = n[0 .. n.len - suffix];
        if (name.len == 0 or eq(name, ".") or eq(name, "..")) continue;
        for (faces.items) |face| {
            if (eq(face.name, name)) break;
        } else try faces.append(a, .{ .name = try a.dupe(u8, name), .disk = .{ .a = a, .io = io, .path = try std.fs.path.join(a, &.{ path, n }) } });
    }
}
fn catalogue(io: Io, a: Alloc, root: Str, system: bool) ![]Face {
    var faces: std.ArrayList(Face) = .empty;
    for ([_]struct { Str, Str }{
        .{ "Fixed", "fixed/unicode.9x15.font" },        .{ "Fixed-Bold", "fixed/unicode.9x15B.font" },
        .{ "Lucida", "luc/unicode.14.font" },           .{ "Lucida-Bold", "luc/latin1B.14.font" },
        .{ "Lucida-Italic", "luc/latin1I.14.font" },    .{ "Lucida-Mono", "lucm/unicode.9.font" },
        .{ "Lucida-Sans", "lucsans/unicode.13.font" },  .{ "Lucida-Sans-Bold", "lucsans/boldunicode.13.font" },
        .{ "Times-Bold", "times/latin1.bold.10.font" }, .{ "Times-Roman", "times/latin1.7.font" },
    }) |spec| {
        const path = try std.fs.path.join(a, &.{ root, "font", spec[1] });
        var source = font.Font.openLocal(io, a, path) catch continue;
        // A catalogue face cannot recursively request itself from fontsrv.
        source.service = .disabled;
        try faces.append(a, try Face.init(a, spec[0], source));
    }
    if (system) {
        if (@import("builtin").os.tag == .windows) {
            try discover(io, a, &faces, "C:/Windows/Fonts", 0);
        } else {
            for ([_]Str{ "/usr/X11R6/lib/X11/fonts/misc", "/usr/X11R6/lib/X11/fonts/TTF", "/usr/X11R6/lib/X11/fonts/OTF", "/usr/share/fonts/X11/misc", "/usr/share/fonts/misc", "/opt/X11/share/fonts/misc", "/System/Library/Fonts", "/System/Library/Fonts/Supplemental", "/Library/Fonts" }) |dir| try discover(io, a, &faces, dir, 0);
            for ([_]Str{ "/usr/share/fonts/truetype", "/usr/share/fonts/TTF", "/usr/local/share/fonts" }) |dir| try discover(io, a, &faces, dir, 2);
        }
        std.mem.sort(Face, faces.items, {}, Face.less);
    }
    return faces.items;
}
fn usage() u8 {
    std.debug.print("usage: fontsrv [-m mtpt]\nor fontsrv -p path\n", .{});
    return 1;
}

pub fn run(io: Io, gpa: Alloc, user: Str, env: *const Env, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var name: Str = "font";
    var print: u32 = 0;
    var debug = false;
    var fuse_debug = false;
    var mount = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'D' => debug = true,
            'F' => fuse_debug = true,
            's', 'm' => {
                const value = @import("services.zig").value(arg[end..], &args) catch return usage();
                if (flag == 's') name = value else mount = true;
                break;
            },
            'p' => print += 1,
            else => return usage(),
        };
    }
    if (args.len != @as(usize, @intFromBool(print > 0)) or (print > 0 and (debug or fuse_debug))) return usage();
    if (mount and print == 0) return error.MountUnsupported;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    const faces = try catalogue(io, a, root, true);
    var h = Host{ .io = io, .a = gpa, .faces = faces, .debug = debug };
    if (print > 0) {
        var stderr = Io.File.stderr().writerStreaming(io, &.{});
        return h.dump(args[0], print > 1, out, &stderr.interface);
    }
    try @import("post9p.zig").serve(io, gpa, user, env, name, &h, Host.session);
    return 0;
}

test "font catalogue scales bitmap and grayscale blocks with packed metrics" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const faces = try catalogue(t.io, a, "src", false);
    try t.expectEqual(10, faces.len);
    for (faces) |*f| for ([_]bool{ false, true }) |aa| {
        var w = Io.Writer.Allocating.init(a);
        try f.subfont(a, &w.writer, 19, aa, 64);
        const sf = try font.Subfont.load(a, w.written());
        try t.expectEqual(if (aa) @as(u8, 8) else 1, sf.bits.depth);
        try t.expectEqual(33 * 6, sf.table.len);
        try t.expect(sf.table[11] > 0);
        try t.expect(std.mem.max(u8, sf.bits.data) > 0);
    };
}

/// Use the same generated blocks for /mnt/font consumers without spawning
/// another process or requiring a mounted namespace.
pub const Generator = struct {
    faces: []Face,
    path: Path,
    fn resolve(io: Io, a: Alloc, root: Str, path: Str) !Generator {
        const faces = try catalogue(io, a, root, true);
        var dest = Path{};
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| dest = try dest.walk(faces, part);
        return .{ .faces = faces, .path = dest };
    }
    pub fn open(io: Io, a: Alloc, root: Str, path: Str) !*Generator {
        const resolved = try resolve(io, a, root, path);
        if (resolved.path.kind != .descriptor or resolved.path.size == 0) return error.BadFont;
        const g = try a.create(Generator);
        g.* = resolved;
        return g;
    }
    pub fn readSubfont(io: Io, scratch: Alloc, a: Alloc, root: Str, path: Str) anyerror!font.Subfont {
        const g = try resolve(io, scratch, root, path);
        if (g.path.kind != .subfont) return error.BadSubfont;
        var w = Io.Writer.Allocating.init(a);
        try g.path.write(g.faces, scratch, &w.writer);
        return font.Subfont.load(a, w.written());
    }
    pub fn blocks(g: Generator) []const u21 {
        return g.faces[g.path.face].blocks;
    }
    pub fn height(g: Generator) i32 {
        return g.faces[g.path.face].lineHeight(g.path.size);
    }
    pub fn ascent(g: Generator) i32 {
        return g.faces[g.path.face].ascent(g.path.size);
    }
    pub fn block(g: Generator, a: Alloc, lo: u21) anyerror!font.Subfont {
        var w = Io.Writer.Allocating.init(a);
        try g.path.subfontPath(lo).write(g.faces, a, &w.writer);
        return font.Subfont.load(a, w.written());
    }
};
test "resolve installed and dynamic font paths without an external mount" {
    const t = std.testing;
    for ([_]Str{ "*default*", "#9/font/fixed/unicode.9x15.font", "/lib/font/bit/fixed/unicode.9x15.font", "/mnt/font/Fixed/15/font", "/mnt/font/Fixed/30a/font" }) |name| {
        var f = try font.Font.openAt(t.io, t.allocator, "src", name);
        defer f.deinit();
        try t.expectEqual(if (f.height == 30) @as(i32, 54) else 27, try f.stringWidth("Aλé"));
    }
}

test "moving a generated font preserves its allocator across lazy compose glyph loads" {
    const t = std.testing;
    var initial = try font.Font.openAt(t.io, t.allocator, "src", "/mnt/font/Fixed/15/font");
    var moved = initial;
    initial = undefined;
    defer moved.deinit();
    for ([_]u21{ 'a', 'é', '↔', 'λ' }) |ch| try t.expect(try moved.glyph(ch) != null);
}

test "fontsrv limits reads to msize minus IOHDRSZ and checks walks on regular files" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .faces = &.{} };
    var s = Session.init(&h);
    s.limit = 128;
    defer s.reset();
    const initial = (try s.fids.alloc(1)).?;
    defer initial.close();
    initial.value.path = .{ .kind = .descriptor };
    const bytes = try t.allocator.alloc(u8, 120);
    @memset(bytes, 'x');
    initial.value.data = bytes;
    const read = Msg{ .kind = .Tread, .fid = 1, .count = 1000 };
    try t.expectEqual(104, (try s.dispatch(&read, null)).data.len);
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 1 };
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk, null)).kind);
    walk.nwalk = 1;
    walk.names[0] = "..";
    try t.expectEqualStrings("walk in non-directory", (try s.dispatch(&walk, null)).ename);
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1 }, null)).kind);
    try t.expectEqual(104, (try s.dispatch(&read, null)).data.len);
    try t.expectEqualStrings("cannot clone open fid", (try s.dispatch(&walk, null)).ename);
}

test "fontsrv rolls back partial walks and defers cache cleanup until the final fid release" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .faces = &.{} };
    var s = Session.init(&h);
    defer s.reset();
    const attach = Msg{ .kind = .Tattach, .fid = 1 };
    try t.expectEqual(.Rattach, (try s.dispatch(&attach, null)).kind);
    try t.expectEqualStrings("duplicate fid", (try s.dispatch(&attach, null)).ename);
    var walk = Msg{ .kind = .Twalk, .fid = 1, .newfid = 2, .nwalk = 2 };
    walk.names[0] = "..";
    walk.names[1] = "..";
    walk.newfid = 1;
    try t.expectEqualStrings("lib9p: unused documented feature not implemented", (try s.dispatch(&walk, null)).ename);
    walk.newfid = 2;
    walk.nwalk = 1;
    walk.names[0] = ".";
    try t.expectEqualStrings("file not found", (try s.dispatch(&walk, null)).ename);
    walk.nwalk = 2;
    walk.names[0] = "..";
    walk.names[1] = "missing";
    const partial = try s.dispatch(&walk, null);
    try t.expectEqual(.Rwalk, partial.kind);
    try t.expectEqual(1, partial.nwalk);
    walk.nwalk = 0;
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk, null)).kind);
    const pending = s.fids.lookup(2).?;
    defer pending.close();
    pending.value.data = try t.allocator.dupe(u8, "font data");
    try t.expectEqual(.Rclunk, (try s.dispatch(&.{ .kind = .Tclunk, .fid = 2 }, null)).kind);
    try t.expectEqual(.Rwalk, (try s.dispatch(&walk, null)).kind);
    const replacement = s.fids.lookup(2).?;
    defer replacement.close();
    try t.expect(replacement.value.data == null);
    try t.expectEqualStrings("font data", pending.value.data.?);
}

test "fontsrv responder drops session fids on truncated input" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .faces = &.{} };
    var wire: [128]u8 = undefined;
    var len: usize = 0;
    for ([_]Msg{
        .{ .kind = .Tattach, .tag = 1, .fid = 1 },
        .{ .kind = .Topen, .tag = 2, .fid = 1 },
        .{ .kind = .Tflush, .tag = 3, .oldtag = 2 },
        .{ .kind = .Topen, .tag = 2, .fid = 1 },
    }) |msg| len += (try msg.encode(wire[len..])).len;
    wire[len] = 1;
    var input = Io.Reader.fixed(wire[0 .. len + 1]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try t.expectError(error.EndOfStream, h.session(&input, &output.writer));
    var replies = Io.Reader.fixed(output.written());
    for ([_]p.Kind{ .Rattach, .Ropen, .Rflush, .Rerror }) |kind| {
        const msg = (try lib.receive(&replies, &wire)).?;
        try t.expectEqual(kind, msg.kind);
        if (kind == .Rerror) try t.expectEqualStrings("9P protocol botch", msg.ename);
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "fontsrv auth and attach preserve lib9p fid validation order" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .faces = &.{} };
    const cases = [_]struct { Msg, ?Str }{
        .{ .{ .kind = .Tauth, .afid = 1 }, "fontsrv: authentication not required" },
        .{ .{ .kind = .Tattach, .fid = 1, .afid = 77 }, "unknown fid" },
        .{ .{ .kind = .Tattach, .fid = 1 }, null },
        .{ .{ .kind = .Tattach, .fid = 1, .afid = 77 }, "duplicate fid" },
        .{ .{ .kind = .Tauth, .afid = 1 }, "duplicate fid" },
        .{ .{ .kind = .Tattach, .fid = 2, .afid = 1 }, null },
        .{ .{ .kind = .Tattach, .fid = 3, .afid = 3 }, null },
    };
    var wire: [256]u8 = undefined;
    var len: usize = 0;
    for (cases) |case| {
        var msg = case[0];
        msg.tag = 1;
        msg.aname = "x";
        len += (try msg.encode(wire[len..])).len;
    }
    var input = Io.Reader.fixed(wire[0..len]);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try h.session(&input, &output.writer);
    var replies = Io.Reader.fixed(output.written());
    for (cases) |case| {
        const msg = (try lib.receive(&replies, &wire)).?;
        if (case[1]) |reason| {
            try t.expectEqual(.Rerror, msg.kind);
            try t.expectEqualStrings(reason, msg.ename);
        } else try t.expectEqual(.Rattach, msg.kind);
    }
    try t.expectEqual(0, replies.bufferedLen());
}

test "fontsrv xread stops at subfont image header, bitmap and metrics boundaries" {
    const t = std.testing;
    var bits = try mem.Image.init(t.allocator, draw.Rect(0, 0, 8, 4), draw.GREY1);
    defer bits.deinit();
    @memset(bits.data, 0);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try Face.pack(&output.writer, bits, 4, 3, &@as([33 * 6]u8, @splat(0)));
    const data = output.written();
    try t.expectEqual(298, data.len);
    const path = Path{ .kind = .subfont };
    for ([_]usize{ 0, 59, 60, 63, 64, 297, 298, 299 }, [_]usize{ 60, 1, 4, 1, 234, 1, 0, 0 }) |off, n| {
        const got = path.read(data, off, 512);
        try t.expectEqual(n, got.len);
        if (n > 0) try t.expectEqualSlices(u8, data[off..][0..n], got);
    }
}

test "fontsrv fake reads mark only nonempty dumps and report the failing path prefix" {
    const t = std.testing;
    var host = Host{ .io = t.io, .a = t.allocator, .faces = &.{} };
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var errors = Io.Writer.Allocating.init(t.allocator);
    defer errors.deinit();
    try t.expectEqual(0, try host.dump(".", true, &output.writer, &errors.writer));
    try t.expectEqual(0, output.written().len);
    var names: [100][16]u8 = undefined;
    var faces: [100]Face = undefined;
    var expected = Io.Writer.Allocating.init(t.allocator);
    defer expected.deinit();
    try expected.writer.writeByte(1);
    for (&faces, &names, 0..) |*face, *name, i| {
        face.* = .{ .name = try std.fmt.bufPrint(name, "Face{d}", .{i}) };
        try expected.writer.print("Face{d}/\n", .{i});
    }
    host.faces = &faces;
    try t.expectEqual(1, try host.dump("Face0/not-a-size/font", true, &output.writer, &errors.writer));
    try t.expectEqualStrings("Face0/not-a-size: file not found\n", errors.written());
    try t.expectEqual(0, try host.dump(".", true, &output.writer, &errors.writer));
    try t.expectEqual(791, output.written().len);
    try t.expectEqualStrings(expected.written(), output.written());
}

test "fontsrv fake reads concatenate header, bitmap and metrics" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const faces = try catalogue(t.io, arena.allocator(), "src", false);
    var h = Host{ .io = t.io, .a = t.allocator, .faces = faces };
    var expected = Io.Writer.Allocating.init(t.allocator);
    defer expected.deinit();
    try faces[0].subfont(t.allocator, &expected.writer, 31, true, 64);
    try t.expect(expected.written().len > 4096);
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var errors = Io.Writer.Allocating.init(t.allocator);
    defer errors.deinit();
    try t.expectEqual(0, try h.dump("//Fixed/./31a/x000040.bit/.", false, &output.writer, &errors.writer));
    try t.expectEqual(0, errors.written().len);
    try t.expectEqualSlices(u8, expected.written(), output.written());
}

test "fontsrv xwalk1 uses decimal size prefixes and signed qpath packing" {
    const t = std.testing;
    var faces = [_]Face{.{ .name = "Face" }};
    const face = Path{ .kind = .face };
    for ([_]struct { Str, u64, Str }{
        .{ "009", 0x900002, "9" },
        .{ "+009a", 0x10900002, "9a" },
        .{ " 11", 0xb00002, "11" },
        .{ "256", 0x10000002, "0a" },
        .{ "257", 0x10100002, "1a" },
        .{ "276a", 0x11400002, "20a" },
        .{ "513", 0x20100002, "1" },
        .{ "-1", 0xfffffffffff00002, "255a" },
        .{ "-8a", 0xffffffffff800002, "248a" },
        .{ "1000", 0x3e800002, "232a" },
        .{ "65537", 0x100002, "1" },
    }) |case| {
        const path = try face.walk(&faces, case[0]);
        try t.expectEqual(case[1], path.qid().path);
        var buf: [16]u8 = undefined;
        try t.expectEqualStrings(case[2], path.stat(&faces, &buf).name);
    }
    for ([_]Str{ "12_3", "12a ", "0x10", "0", "0a" }) |name|
        try t.expectError(error.FileNotFound, face.walk(&faces, name));
}

test "fontsrv xwalk1 validates subfont spelling after strtoul" {
    const t = std.testing;
    var faces = [_]Face{.{ .name = "Face", .blocks = &.{64} }};
    const size = Path{ .kind = .size, .size = 12 };
    for ([_]Str{ "x000040.bit", "x0x0040.bit", "x+00040.bit", "x +00040.bit", "x 00040.bit" }) |name| {
        const path = try size.walk(&faces, name);
        var buf: [16]u8 = undefined;
        try t.expectEqualStrings("x000040.bit", path.stat(&faces, &buf).name);
    }
    for ([_]Str{ "x000_40.bit", "x0000040.bit", "x000040.BIT", "x00040.bit", "x000041.bit", "x000060.bit" }) |name|
        try t.expectError(error.FileNotFound, size.walk(&faces, name));
}
