const std = @import("std");
const Io = std.Io;
const proto = @import("proto.zig");
const date = @import("calendar.zig").isoDate;
const Entry = proto.Entry;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Sector = [2048]u8;

fn both(comptime T: type, field: []u8, n: T) void {
    const len = @sizeOf(T);
    std.mem.writeInt(T, field[0..len], n, .little);
    std.mem.writeInt(T, field[len..][0..len], n, .big);
}

fn sectors(n: usize) u32 {
    return @intCast(n / 2048 + @as(usize, @intFromBool(n % 2048 != 0)));
}

fn convert(alloc: Allocator, name: Str, joliet: bool) !Str {
    if (!joliet) return name;
    const words = try std.unicode.utf8ToUtf16LeAlloc(alloc, name);
    const data = std.mem.sliceAsBytes(words);
    for (0..words.len) |i| std.mem.swap(u8, &data[i * 2], &data[i * 2 + 1]);
    return data;
}

const Node = struct {
    source: *Entry,
    parent: *Node,
    children: []Node = &.{},
    lba: u32 = 0,
    len: u32 = 0,
    id: u16 = 0,
    name: Str,
    rr: Str = "",
    alternate: Str = "",
    continuation: u32 = 0,

    fn less(_: void, a: Node, b: Node) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

// Rock Ridge SUSP entries. Long records live in continuation areas
// addressed by the CE entry of the corresponding directory record.
fn rockData(buf: *Sector, n: *Node, special: ?u8) !Str {
    @memset(buf, 0);
    const e = n.source;
    const root = n == n.parent;
    const parent = special == 1;
    var at: usize = 0;
    if (root and special == 0) {
        const prefix = "SP\x07\x01\xbe\xef\x00ER\x1a\x01\x0a\x04\x04\x01RRIP_1991ARRIPRRIP";
        @memcpy(buf[0..prefix.len], prefix);
        at = prefix.len;
    }
    const name: Str = if (special == null) e.name else if (parent) ".." else ".";
    const no_metadata = parent and root;
    const kind: u32 = if (e.directory()) 0o040000 else if (e.link != null) 0o120000 else 0o100000;
    var links: u32 = 1;
    if (e.directory()) {
        links = 2;
        for (n.children) |child| if (child.source.directory()) {
            links += 1;
        };
    }
    @memcpy(buf[at..][0..9], "RR\x05\x01\x89PX\x24\x01");
    if (e.link != null) buf[at + 4] |= 4;
    at += 9;
    if (!no_metadata) {
        both(u32, buf[at..], kind | (e.mode & 0o777));
        both(u32, buf[at + 8 ..], links);
        both(u32, buf[at + 16 ..], e.uid_number);
        both(u32, buf[at + 24 ..], e.gid_number);
    }
    at += 32;
    var pending = name;
    while (pending.len != 0) {
        const count = @min(250, pending.len);
        if (at + 5 + count > buf.len) return error.NameTooLong;
        @memcpy(buf[at..][0..2], "NM");
        buf[at + 2] = @intCast(count + 5);
        buf[at + 3] = 1;
        buf[at + 4] = if (count < pending.len) 1 else if (special == 0) 2 else if (parent) 4 else 0;
        @memcpy(buf[at + 5 ..][0..count], pending[0..count]);
        at += 5 + count;
        pending = pending[count..];
    }
    if (e.link) |target| {
        var parts = std.mem.splitScalar(u8, target, '/');
        var first = true;
        var last: usize = 0;
        while (parts.next()) |part| {
            if (part.len == 0 and !first) continue;
            const flag: u8 = if (part.len == 0) 8 else if (std.mem.eql(u8, part, ".")) 2 else if (std.mem.eql(u8, part, "..")) 4 else 0;
            const count = if (flag == 0) part.len else 0;
            if (count > 248 or at + 7 + count > buf.len) return error.NameTooLong;
            if (first or at - last + 2 + count > 255) {
                @memcpy(buf[at..][0..2], "SL");
                buf[at + 3] = 1;
                buf[at + 4] = 1;
                last = at;
                at += 5;
            }
            buf[at] = flag;
            buf[at + 1] = @intCast(count);
            @memcpy(buf[at + 2 ..][0..count], part[0..count]);
            at += 2 + count;
            buf[last + 2] = @intCast(at - last);
            first = false;
        }
        if (!first) buf[last + 4] = 0;
    }
    if (at + 33 > buf.len) return error.NameTooLong;
    @memcpy(buf[at..][0..5], "TF\x21\x01\x0f");
    if (!no_metadata) {
        const stamp = date(e.mtime);
        @memcpy(buf[at + 12 ..][0..7], &stamp);
        @memcpy(buf[at + 19 ..][0..7], &date(if (root) e.mtime else e.atime));
        if (root) {
            @memcpy(buf[at + 5 ..][0..7], &stamp);
            @memcpy(buf[at + 26 ..][0..7], &stamp);
        }
    }
    at += 33;
    return buf[0 .. at + at % 2];
}

const Options = struct {
    plan9: bool = false,
    joliet: bool = false,
    rock: bool = false,
    conform: bool = false,
    colon: bool = false,
    boot: ?Str = null,
};
fn legal(name: Str, joliet: bool) bool {
    if (std.mem.eql(u8, name, "_conform.map")) return false;
    if (joliet) return (std.unicode.calcUtf16LeLen(name) catch return false) <= 64 and std.mem.indexOfAny(u8, name, "*/:;?\\") == null;
    var parts = std.mem.splitScalar(u8, name, '.');
    for ([_]usize{ 8, 3 }) |limit| {
        const part = parts.next() orelse return true;
        if (part.len > limit or std.mem.findNone(u8, part, "abcdefghijklmnopqrstuvwxyz0123456789_") != null) return false;
    }
    return parts.next() == null;
}
const Names = struct {
    a: Allocator,
    map: std.StringHashMapUnmanaged(Str) = .empty,
    records: std.ArrayList(u8) = .empty,

    fn less(_: void, a: *Entry, b: *Entry) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
    fn assign(names: *Names, dir: *Entry, options: Options) !void {
        if (options.colon) for (dir.children.items) |e| {
            if (std.mem.indexOfScalar(u8, e.name, ':') != null) {
                const copy = try names.a.dupe(u8, e.name);
                std.mem.replaceScalar(u8, copy, ':', ' ');
                e.name = copy;
            }
        };
        std.mem.sort(*Entry, dir.children.items, {}, less);
        for (dir.children.items) |e| {
            if ((options.conform and !legal(e.name, false)) or (options.joliet and !legal(e.name, true))) {
                const result = try names.map.getOrPut(names.a, e.name);
                if (!result.found_existing) {
                    result.value_ptr.* = try std.fmt.allocPrint(names.a, "{c}{d:0>6}", .{ if (e.directory()) @as(u8, 'D') else 'F', names.map.count() - 1 });
                    try names.records.print(names.a, "{s} {s}\n", .{ result.value_ptr.*, e.name });
                }
            }
            if (e.directory()) try names.assign(e, options);
        }
    }
};

fn bootCatalog(out: *Io.Writer, root: *Node, path: Str) !void {
    var buf: Sector = @splat(0);
    buf[0] = 1;
    @memcpy(buf[28..32], "\xaa\x55\x55\xaa");
    var node = root;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |name| {
        if (std.mem.eql(u8, name, ".")) continue;
        node = for (node.children) |*child| {
            if (std.mem.eql(u8, name, child.source.name)) break child;
        } else root;
        if (node == root) break;
    }
    if (node.source.directory()) {
        std.debug.print("warning: did not encounter boot image\n", .{});
    } else {
        buf[32] = 0x88;
        buf[33] = switch (node.len) {
            1440 * 1024 => 2,
            2880 * 1024 => 3,
            else => blk: {
                std.debug.print("warning: boot image is not 1.44MB or 2.88MB; pretending 1.44MB\n", .{});
                break :blk 2;
            },
        };
        buf[38] = 1;
        std.mem.writeInt(u32, buf[40..44], node.lba, .little);
    }
    try out.writeAll(&buf);
}

const Tree = struct {
    root: Node,
    dirs: std.ArrayList(*Node) = .empty,
    table_len: u32 = 0,
    table_lba: u32 = 0,
    joliet: bool,
    plan9: bool,
    rock: bool = false,
    overflow: bool = false,
    system: Str = "UTF8",
    mapping: Str = "",

    fn init(tree: *Tree, alloc: Allocator, top: *Entry, joliet: bool, options: Options, names: *Names) !void {
        const rock = !joliet and options.rock;
        const plan9 = !joliet and options.plan9;
        tree.* = .{ .root = .{ .source = top, .name = "\x00", .parent = &tree.root }, .joliet = joliet, .plan9 = plan9, .rock = rock };
        if (!joliet) {
            tree.system = try std.mem.concat(alloc, u8, &.{ if (plan9) "PLAN 9 " else if (rock) "RRIP " else "", if (options.boot != null) "BOOT " else "", if (options.conform) "ISO9660" else "UTF8" });
            tree.mapping = names.records.items;
        }
        try tree.dirs.append(alloc, &tree.root);
        var i: usize = 0;
        while (i < tree.dirs.items.len) : (i += 1) {
            if (i >= 65535) return error.TooManyDirectories;
            const d = tree.dirs.items[i];
            d.id = @intCast(i + 1);
            d.children = try alloc.alloc(Node, d.source.children.items.len);
            tree.table_len += @intCast(8 + d.name.len + d.name.len % 2);
            for (d.children, d.source.children.items, 0..) |*node, entry, index| {
                const bad = (joliet or options.conform) and !legal(entry.name, joliet);
                const mapped = if (bad) names.map.get(entry.name).? else if (options.conform and !joliet) try std.ascii.allocUpperString(alloc, entry.name) else entry.name;
                const name = if (rock and mapped.len > 192) try std.fmt.allocPrint(alloc, "RR{d:0>6}", .{index}) else try convert(alloc, mapped, joliet);
                if (name.len == 0 or name.len > 221) return error.NameTooLong;
                node.* = .{ .source = entry, .parent = d, .name = name, .alternate = if (bad) entry.name else "", .len = std.math.cast(u32, entry.size) orelse return error.FileTooLarge };
            }
            std.mem.sort(Node, d.children, {}, Node.less);
            for (d.children) |*node| if (node.source.directory()) try tree.dirs.append(alloc, node);
        }
    }

    fn prepareRock(tree: *Tree, alloc: Allocator) !void {
        var buf: Sector = undefined;
        for (tree.dirs.items) |dir| for (dir.children) |*node| {
            node.rr = try alloc.dupe(u8, try rockData(&buf, node, null));
            if (34 + node.name.len - (node.name.len % 2) + node.rr.len > 254) {
                node.continuation = 1;
                tree.overflow = true;
            }
        };
    }

    fn record(tree: *Tree, buf: []u8, n: *Node, special: ?u8) !usize {
        const length = if (special != null) 1 else n.name.len;
        var end: usize = 33 + length + (1 - length % 2);
        const e = n.source;
        if (tree.plan9 and special == null) {
            if (end + 12 + n.alternate.len + e.uid.len + e.gid.len > 255) return error.NameTooLong;
            for ([_]Str{ n.alternate, e.uid, e.gid }) |value| {
                buf[end] = @intCast(value.len);
                end += 1;
                @memcpy(buf[end..][0..value.len], value);
                end += value.len;
            }
            end += end % 2;
            both(u32, buf[end..], e.mode);
            end += 8;
        }
        if (tree.rock and buf.len > 34) {
            if (n.continuation != 0 and special == null) {
                @memcpy(buf[end..][0..4], "CE\x1c\x01");
                both(u32, buf[end + 4 ..], n.continuation);
                both(u32, buf[end + 12 ..], 0);
                both(u32, buf[end + 20 ..], @intCast(n.rr.len));
                end += 28;
            } else {
                var scratch: Sector = undefined;
                const bytes = if (special == null) n.rr else try rockData(&scratch, n, special);
                @memcpy(buf[end..][0..bytes.len], bytes);
                end += bytes.len;
            }
        }
        buf[0] = @intCast(end);
        both(u32, buf[2..], n.lba);
        both(u32, buf[10..], n.len);
        @memcpy(buf[18..25], &date(e.mtime));
        buf[25] = if (e.directory()) 2 else 0;
        both(u16, buf[28..], 1);
        buf[32] = @intCast(length);
        if (special) |c| buf[33] = c else @memcpy(buf[33..][0..length], n.name);
        return end;
    }

    fn directory(tree: *Tree, d: *Node, out: ?*Io.Writer) !u32 {
        var page: Sector = @splat(0);
        var at = try tree.record(&page, d, 0);
        at += try tree.record(page[at..], d.parent, 1);
        var total: u32 = 2048;
        for (d.children) |*child| {
            var buf: [255]u8 = @splat(0);
            const len = try tree.record(&buf, child, null);
            if (at + len > 2048) {
                if (out) |w| try w.writeAll(&page);
                @memset(&page, 0);
                total += 2048;
                at = 0;
            }
            @memcpy(page[at..][0..len], buf[0..len]);
            at += len;
        }
        if (out) |w| try w.writeAll(&page);
        return total;
    }

    fn ordered(tree: *Tree, i: usize) *Node {
        const dirs = tree.dirs.items;
        return dirs[if (tree.overflow) i else dirs.len - 1 - i];
    }

    fn layout(tree: *Tree, pos: *u32) !void {
        for (0..tree.dirs.items.len) |i| {
            const d = tree.ordered(i);
            d.lba = pos.*;
            d.len = try tree.directory(d, null);
            pos.* += sectors(d.len);
            for (d.children) |*n| if (n.continuation != 0) {
                n.continuation = pos.*;
                pos.* += 1;
            };
        }
        pos.* += sectors(tree.mapping.len);
        tree.table_lba = pos.*;
        pos.* += 2 * sectors(tree.table_len);
    }

    fn write(tree: *Tree, out: *Io.Writer) !void {
        for (0..tree.dirs.items.len) |i| {
            const d = tree.ordered(i);
            _ = try tree.directory(d, out);
            for (d.children) |n| if (n.continuation != 0) {
                try out.writeAll(n.rr);
                try out.splatByteAll(0, 2048 - n.rr.len);
            };
        }
        try out.writeAll(tree.mapping);
        try out.splatByteAll(0, (2048 - tree.mapping.len % 2048) % 2048);
        inline for (.{ .little, .big }) |endian| {
            for (tree.dirs.items) |d| {
                try out.writeByte(@intCast(d.name.len));
                try out.writeByte(0);
                try out.writeInt(u32, d.lba, endian);
                try out.writeInt(u16, d.parent.id, endian);
                try out.writeAll(d.name);
                if (d.name.len % 2 != 0) try out.writeByte(0);
            }
            try out.splatByteAll(0, sectors(tree.table_len) * 2048 - tree.table_len);
        }
    }

    fn text(tree: *Tree, dst: []u8, value: Str) void {
        if (tree.joliet) {
            for (0..dst.len / 2) |i| {
                dst[2 * i] = 0;
                dst[2 * i + 1] = if (i < value.len) value[i] else ' ';
            }
        } else {
            @memset(dst, ' ');
            const n = @min(dst.len, value.len);
            _ = std.ascii.upperString(dst[0..n], value[0..n]);
        }
    }

    fn descriptor(tree: *Tree, out: *Io.Writer, volume: Str, count: u32) !void {
        var h: Sector = @splat(0);
        h[0] = if (tree.joliet) 2 else 1;
        @memcpy(h[1..7], "CD001\x01");
        tree.text(h[8..40], tree.system);
        tree.text(h[40..72], volume);
        both(u32, h[80..], count);
        if (tree.joliet) @memcpy(h[88..91], "%/E");
        both(u16, h[120..], 1);
        both(u16, h[124..], 1);
        both(u16, h[128..], 2048);
        both(u32, h[132..], tree.table_len);
        std.mem.writeInt(u32, h[140..144], tree.table_lba, .little);
        std.mem.writeInt(u32, h[148..152], tree.table_lba + sectors(tree.table_len), .big);
        _ = try tree.record(h[156..190], &tree.root, 0);
        tree.text(h[190..318], "9VolumeSet");
        tree.text(h[318..446], "9Publisher");
        tree.text(h[446..574], "dump9660");
        tree.text(h[574..702], "dump9660");
        @memset(h[702..813], ' ');
        const stamp = date(tree.root.source.mtime);
        _ = try std.fmt.bufPrint(h[813..829], "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}00", .{ 1900 + @as(u16, stamp[0]), stamp[1], stamp[2], stamp[3], stamp[4], stamp[5] });
        @memcpy(h[830..847], h[813..830]);
        @memset(h[847..863], '0');
        @memset(h[864..880], '0');
        h[881] = 1;
        try out.writeAll(&h);
    }
};

fn build(io: Io, alloc: Allocator, top: *Entry, path: Str, volume: Str, options: Options) !void {
    const joliet = options.joliet;
    const rock = options.rock;
    var names = Names{ .a = alloc };
    try names.assign(top, options);
    var trees: [2]Tree = undefined;
    const views = trees[0..@as(usize, if (joliet) 2 else 1)];
    var next: u32 = if (joliet) 19 else 18;
    if (options.boot != null) next += 2;
    const catalog = next - 1;
    var locations: std.AutoHashMapUnmanaged(*Entry, u32) = .empty;
    for (views, 0..) |*tree, i| {
        try tree.init(alloc, top, i != 0, options, &names);
        if (tree.rock) try tree.prepareRock(alloc);
    }
    // Streaming readers need continuation areas before the file payload.
    const early = views[0].overflow;
    if (early) for (views) |*tree| try tree.layout(&next);
    for (views, 0..) |*tree, i| {
        for (tree.dirs.items) |dir| for (dir.children) |*node| {
            if (node.source.directory()) continue;
            if (rock and node.source.link != null) node.len = 0;
            if (i == 0) {
                node.lba = next;
                try locations.put(alloc, node.source, next);
                next = try std.math.add(u32, next, sectors(node.len));
            } else node.lba = locations.get(node.source).?;
        };
    }
    if (!early) for (views) |*tree| try tree.layout(&next);
    var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{});
    defer dest.deinit(io);
    var buf: [8192]u8 = undefined;
    var writer = dest.file.writerStreaming(io, &buf);
    const out = &writer.interface;
    try out.splatByteAll(0, 16 * 2048);
    try views[0].descriptor(out, volume, next);
    if (options.boot != null) {
        var boot: Sector = @splat(0);
        @memcpy(boot[1..30], "CD001\x01EL TORITO SPECIFICATION");
        std.mem.writeInt(u32, boot[71..75], catalog, .little);
        try out.writeAll(&boot);
    }
    if (joliet) try views[1].descriptor(out, volume, next);
    try out.writeAll("\xffCD001\x01");
    try out.splatByteAll(0, 2048 - 7);
    if (options.boot) |path_in_image| try bootCatalog(out, &views[0].root, path_in_image);
    if (early) for (views) |*tree| try tree.write(out);
    for (views[0].dirs.items) |dir| for (dir.children) |*node| {
        if (node.source.directory()) continue;
        if (rock and node.source.link != null) continue;
        const f = try Io.Dir.cwd().openFile(io, node.source.source, .{});
        defer f.close(io);
        var reader = f.readerStreaming(io, &.{});
        try reader.interface.streamExact64(out, node.len);
        try out.splatByteAll(0, (2048 - node.len % 2048) % 2048);
    };
    if (!early) for (views) |*tree| try tree.write(out);
    try out.flush();
    try dest.link(io);
}

pub fn run(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, mk: bool, argv: Args) !u8 {
    var args = argv;
    var create = mk;
    var options: Options = .{};
    var root: Str = "./";
    var prototype: ?Str = null;
    var label: Str = "9CD";
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, i| switch (flag) {
            'M' => create = true,
            '9' => options.plan9 = true,
            'r' => options.rock = true,
            'j' => options.joliet = true,
            'D', 'a' => {},
            'c' => options.conform = true,
            ':' => options.colon = true,
            'p', 's', 'v', 'b' => {
                var value: Str = arg[i..];
                if (value.len == 0) {
                    if (args.len == 0) return error.Usage;
                    value = args[0];
                    args = args[1..];
                }
                switch (flag) {
                    'p' => prototype = value,
                    'b' => options.boot = value,
                    's' => root = value,
                    else => label = value,
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if (!create) {
        std.debug.print("dump9660: incremental dumps pending, use -M for a new image\n", .{});
        return 1;
    }
    if (args.len != 1) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = if (prototype) |path| try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 26)) else "+\n";
    const top = try proto.rdproto(io, a, env, root, spec);
    if (options.plan9) options.rock = false;
    try build(io, a, top, args[0], label, options);
    return 0;
}

test "ISO numbers contain both byte orders" {
    var buf: [8]u8 = undefined;
    both(u32, &buf, 0x01020304);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1, 1, 2, 3, 4 }, &buf);
}
