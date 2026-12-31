// Plan 9 filesystem prototypes, as consumed by mkfs and mk9660.
// The caller owns the arena used for the resulting tree.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const meta = @import("metadata.zig");
const dir_bit = 0x80000000;

pub const Entry = struct {
    name: Str,
    source: Str,
    uid: Str,
    gid: Str,
    mode: u32,
    size: u64,
    mtime: u32,
    atime: u32 = 0,
    uid_number: u32 = 0,
    gid_number: u32 = 0,
    link: ?Str = null,
    children: std.ArrayList(*Entry) = .empty,

    pub fn directory(e: *const Entry) bool {
        return e.mode & dir_bit != 0;
    }
};

fn mode(text: Str) !?u32 {
    if (text.len == 0 or std.mem.eql(u8, text, "-")) return null;
    var digits = text;
    var bits: u32 = 0;
    for ("dal", [_]u32{ dir_bit, 0x40000000, 0x20000000 }) |c, flag| {
        if (digits.len != 0 and digits[0] == c) {
            bits |= flag;
            digits = digits[1..];
        }
    }
    if (digits.len != 3 or std.mem.findNone(u8, digits, "01234567") != null) return error.InvalidMode;
    return bits | try std.fmt.parseInt(u32, digits, 8);
}

const Attributes = struct {
    uid: Str = "-",
    gid: Str = "-",
    permissions: ?u32 = null,

    fn apply(attrs: Attributes, entry: *Entry, recursive: bool) void {
        if (!std.mem.eql(u8, attrs.uid, "-")) entry.uid = attrs.uid;
        if (!std.mem.eql(u8, attrs.gid, "-")) entry.gid = attrs.gid;
        if (attrs.permissions) |m| {
            if (recursive) entry.mode = (entry.mode & ~@as(u32, 0o666)) | (m & 0o666) else if (m & dir_bit == entry.mode & dir_bit) entry.mode = m;
        }
    }
};

const Builder = struct {
    io: Io,
    alloc: Allocator,
    root: Str,
    env: ?*const std.process.Environ.Map,
    passwd: Str = "",
    groups: Str = "",
    mkfs: bool = false,

    fn field(b: *Builder, text: Str) !Str {
        if (text.len == 0 or text[0] != '$') return text;
        const env = b.env orelse return error.MissingVariable;
        return env.get(text[1..]) orelse error.MissingVariable;
    }

    fn child(b: *Builder, parent: *Entry, name: Str, source: Str, attrs: Attributes, wild: bool) !?*Entry {
        const stat = meta.stat(b.io, .cwd(), source) catch |err| {
            std.debug.print("proto: can't stat file {s}: {s}\n", .{ source, meta.errorText(err) });
            return null;
        };
        const dir = stat.kind == .directory;
        const bits: u32 = if (@import("builtin").os.tag == .windows) (if (dir) @as(u32, 0o755) else 0o644) else stat.permissions.toMode() & 0o777;
        const e = try b.alloc.create(Entry);
        e.* = .{ .name = name, .source = source, .mode = bits | @as(u32, if (dir) dir_bit else 0), .size = stat.size, .mtime = meta.seconds(stat, false), .uid = "sys", .gid = "sys" };
        e.atime = meta.seconds(stat, true);
        if (stat.kind == .sym_link) {
            var target: [Io.Dir.max_path_bytes]u8 = undefined;
            const len = try Io.Dir.cwd().readLink(b.io, source, &target);
            e.link = try b.alloc.dupe(u8, target[0..len]);
        }
        if (meta.owner(source)) |owner| {
            e.uid_number = owner.uid;
            e.gid_number = owner.gid;
            e.uid = try @import("ls.zig").account(b.alloc, b.passwd, owner.uid);
            e.gid = try @import("ls.zig").account(b.alloc, b.groups, owner.gid);
        }
        attrs.apply(e, wild);
        try parent.children.append(b.alloc, e);
        return e;
    }

    fn tree(b: *Builder, parent: *Entry, path: Str, attrs: Attributes, recurse: bool, depth: usize) !void {
        if (depth > 128) return error.TreeTooDeep;
        const dir = try Io.Dir.cwd().openDir(b.io, path, .{ .iterate = true });
        defer dir.close(b.io);
        var it = dir.iterate();
        while (try it.next(b.io)) |file| {
            if (file.kind == .directory and !recurse and !b.mkfs) continue;
            const name = try b.alloc.dupe(u8, file.name);
            const source = try std.fs.path.join(b.alloc, &.{ path, name });
            const entry = try b.child(parent, name, source, attrs, true) orelse continue;
            if (recurse and entry.directory()) try b.tree(entry, source, attrs, true, depth + 1);
        }
    }
};

pub fn rdproto(io: Io, arena: Allocator, env: ?*const std.process.Environ.Map, root: Str, prototype: Str) !*Entry {
    return parse(io, arena, env, root, prototype, false);
}

// disk/mkfs prefixes only absolute source overrides with -s, and includes
// immediate subdirectory entries when expanding a non-recursive wildcard.
pub fn mkfsProto(io: Io, arena: Allocator, env: ?*const std.process.Environ.Map, root: Str, prototype: Str) !*Entry {
    return parse(io, arena, env, root, prototype, true);
}

fn parse(io: Io, arena: Allocator, env: ?*const std.process.Environ.Map, root: Str, prototype: Str, mkfs: bool) !*Entry {
    var b: Builder = .{ .io = io, .alloc = arena, .env = env, .root = root, .mkfs = mkfs };
    if (@import("builtin").os.tag != .windows) {
        b.passwd = Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", arena, .limited(1 << 24)) catch "";
        b.groups = Io.Dir.cwd().readFileAlloc(io, "/etc/group", arena, .limited(1 << 24)) catch "";
    }
    const top = try arena.create(Entry);
    top.* = .{ .name = "", .source = root, .uid = "sys", .gid = "sys", .mode = dir_bit | 0o755, .size = 0, .mtime = @intCast(Io.Timestamp.now(io, .real).toSeconds()) };
    const Level = struct { entry: *Entry, indent: usize, path: Str };
    var stack: [129]Level = undefined;
    stack[0] = .{ .entry = top, .indent = 0, .path = "" };
    var depth: usize = 0;
    var skipped: ?usize = null;
    var lines = std.mem.splitScalar(u8, prototype, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var indent: usize = 0;
        for (raw) |c| switch (c) {
            ' ' => indent += 1,
            '\t' => indent += 8,
            else => break,
        };
        if (skipped) |level| {
            if (indent > level) continue;
            skipped = null;
        }
        while (depth > 0 and stack[depth].indent >= indent) depth -= 1;
        const parent = stack[depth];
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const name = try b.field(tokens.next().?);
        const attrs: Attributes = .{ .permissions = try mode(try b.field(tokens.next() orelse "-")), .uid = try b.field(tokens.next() orelse "-"), .gid = try b.field(tokens.next() orelse "-") };
        const old = tokens.next() orelse "-";
        const wild = name.len == 1 and (name[0] == '+' or name[0] == '*');
        const path = if (wild) parent.path else try std.fs.path.join(arena, &.{ parent.path, name });
        const source = if (std.mem.eql(u8, old, "-")) try std.fs.path.join(arena, &.{ root, path }) else if (mkfs) (if (old.len != 0 and old[0] == '/') try std.fs.path.join(arena, &.{ root, old[1..] }) else old) else if (std.fs.path.isAbsolute(old)) old else try std.fs.path.join(arena, &.{ root, old });
        if (wild) {
            try b.tree(parent.entry, source, attrs, name[0] == '+', depth);
            continue;
        }
        const entry = try b.child(parent.entry, name, source, attrs, false) orelse {
            skipped = indent;
            continue;
        };
        if (!entry.directory()) {
            skipped = indent;
            continue;
        }
        if (depth + 1 == stack.len) return error.TreeTooDeep;
        depth += 1;
        stack[depth] = .{ .entry = entry, .indent = indent, .path = path };
    }
    return top;
}

test "filesystem prototype permission prefixes and renamed paths" {
    const t = std.testing;
    try t.expectEqual(0xe00001ed, (try mode("dal755")).?);
    try t.expectError(error.InvalidMode, mode("7777"));
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const top = try rdproto(t.io, arena.allocator(), null, ".", "# comment\nreadme 440 sys sys README.md\n");
    try t.expectEqual(1, top.children.items.len);
    const e = top.children.items[0];
    try t.expectEqualStrings("readme", e.name);
    try t.expectEqual(0o440, e.mode);
    try t.expectEqualStrings("sys", e.uid);
}
