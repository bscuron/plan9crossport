const std = @import("std");
const Io = std.Io;
const proto = @import("proto.zig");
const date = @import("calendar.zig").isoDate;
const Entry = proto.Entry;
const Archive = @import("isodump.zig").Archive;
const Disk = @import("diskfs.zig").Disk;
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
    retained: bool = false,

    fn less(_: void, a: Node, b: Node) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

// Rock Ridge SUSP entries. Long records live in continuation areas
// addressed by the CE entry of the corresponding directory record.
fn rockData(buf: []u8, n: *Node, special: ?u8) !Str {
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
            var rest = if (flag == 0) part else part[0..0];
            var new_field = first or at - last + 3 > 255;
            while (true) {
                // Each SL field has a five-byte header, plus two bytes per
                // component. Bit zero continues either a component or field.
                if (at + 7 + @min(248, rest.len) > buf.len) return error.NameTooLong;
                if (new_field) {
                    @memcpy(buf[at..][0..2], "SL");
                    buf[at + 3] = 1;
                    buf[at + 4] = 1;
                    last = at;
                    at += 5;
                }
                // Some readers concatenate SL fields literally. Split inside
                // components where possible so separators remain unambiguous.
                const room = 255 - (at - last + 2);
                var count = @min(room, rest.len);
                if (count > 1 and count == rest.len and room - count < 3 and parts.peek() != null) count -= 1;
                buf[at] = if (count < rest.len) 1 else flag;
                buf[at + 1] = @intCast(count);
                @memcpy(buf[at + 2 ..][0..count], rest[0..count]);
                at += 2 + count;
                buf[last + 2] = @intCast(at - last);
                first = false;
                rest = rest[count..];
                if (rest.len == 0) break;
                new_field = true;
            }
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

// SUSP continuation pointers cannot split a field. Reserve space for
// the next CE entry in every sector except the last.
const Continuation = struct {
    data: Str,
    rest: Str,

    fn first(rr: Str) Continuation {
        if (rr.len <= 2048) return .{ .data = rr, .rest = "" };
        var end: usize = 0;
        while (end + rr[end + 2] <= 2048 - 28) {
            std.debug.assert(rr[end + 2] >= 4);
            end += rr[end + 2];
        }
        return .{ .data = rr[0..end], .rest = rr[end..] };
    }

    fn pointer(buf: []u8, lba: u32, rr: Str) void {
        const part = first(rr);
        @memcpy(buf[0..4], "CE\x1c\x01");
        both(u32, buf[4..], lba);
        both(u32, buf[12..], 0);
        both(u32, buf[20..], @intCast(part.data.len + @as(usize, if (part.rest.len == 0) 0 else 28)));
    }

    fn count(rr: Str) !u32 {
        var remaining = rr;
        var n: u32 = 0;
        while (remaining.len != 0) {
            n += 1;
            if (n > 8) return error.NameTooLong;
            remaining = first(remaining).rest;
        }
        return n;
    }

    fn write(out: *Io.Writer, start: u32, rr: Str) !void {
        var remaining = rr;
        var lba = start;
        while (remaining.len != 0) {
            const part = first(remaining);
            try out.writeAll(part.data);
            var padding = 2048 - part.data.len;
            remaining = part.rest;
            if (remaining.len != 0) {
                var ce: [28]u8 = undefined;
                lba += 1;
                pointer(&ce, lba, remaining);
                try out.writeAll(&ce);
                padding -= ce.len;
            }
            try out.splatByteAll(0, padding);
        }
    }
};

const Options = struct {
    plan9: bool = false,
    joliet: bool = false,
    rock: bool = false,
    conform: bool = false,
    colon: bool = false,
    boot: ?Str = null,
    archive: ?*Archive = null,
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
            if (options.archive == null) tree.mapping = names.records.items;
        }
        try tree.dirs.append(alloc, &tree.root);
        var i: usize = 0;
        while (i < tree.dirs.items.len) : (i += 1) {
            if (i >= 65535) return error.TooManyDirectories;
            const d = tree.dirs.items[i];
            d.id = @intCast(i + 1);
            tree.table_len += @intCast(8 + d.name.len + d.name.len % 2);
            if (options.archive) |ar| {
                if (ar.prev.get(d.source)) |roots| {
                    const x = roots[@intFromBool(joliet)];
                    d.lba = x.lba;
                    d.len = x.len;
                    d.retained = true;
                }
                if (d.retained) {
                    const children = try ar.children(.{ .lba = d.lba, .len = d.len }, joliet);
                    d.children = try alloc.alloc(Node, children.len);
                    for (d.children, children) |*child, item| {
                        child.* = .{ .source = top, .parent = d, .name = item.name, .lba = item.extent.lba, .len = item.extent.len, .retained = true };
                        try tree.dirs.append(alloc, child);
                    }
                    continue;
                }
            }
            d.children = try alloc.alloc(Node, d.source.children.items.len);
            for (d.children, d.source.children.items, 0..) |*node, entry, index| {
                const is_map = options.archive != null and options.archive.?.mapping == entry;
                const bad = !is_map and (joliet or options.conform) and !legal(entry.name, joliet);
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
        var buf: [8 * 2048]u8 = undefined;
        for (tree.dirs.items) |dir| for (dir.children) |*node| {
            if (dir.retained) continue;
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
                Continuation.pointer(buf[end..], n.continuation, n.rr);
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

    const Group = enum { all, snapshot, catalog };
    fn include(tree: *Tree, d: *Node, group: Group) bool {
        if (d.retained) return false;
        const catalog = d == &tree.root or d.parent == &tree.root;
        return group == .all or (group == .catalog) == catalog;
    }
    fn layout(tree: *Tree, pos: *u32, group: Group) !void {
        for (0..tree.dirs.items.len) |i| {
            const d = tree.ordered(i);
            if (!tree.include(d, group)) continue;
            d.lba = pos.*;
            d.len = try tree.directory(d, null);
            pos.* += sectors(d.len);
            for (d.children) |*n| if (n.continuation != 0) {
                n.continuation = pos.*;
                pos.* += try Continuation.count(n.rr);
            };
        }
        if (group == .snapshot) return;
        pos.* += sectors(tree.mapping.len);
        tree.table_lba = pos.*;
        pos.* += 2 * sectors(tree.table_len);
    }

    fn write(tree: *Tree, out: *Io.Writer, group: Group) !void {
        for (0..tree.dirs.items.len) |i| {
            const d = tree.ordered(i);
            if (!tree.include(d, group)) continue;
            _ = try tree.directory(d, out);
            for (d.children) |n| if (n.continuation != 0) {
                try Continuation.write(out, n.continuation, n.rr);
            };
        }
        if (group == .snapshot) return;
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

    fn descriptor(tree: *Tree, out: *Io.Writer, volume: ?Str, count: u32, old: ?Disk) !void {
        var h: Sector = @splat(0);
        h[0] = if (tree.joliet) 2 else 1;
        @memcpy(h[1..7], "CD001\x01");
        tree.text(h[8..40], tree.system);
        tree.text(h[40..72], volume orelse "9CD");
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
        if (old) |d| {
            // Retain system and volume identifiers, publisher, and creation
            // time. The modification time and directory locations change.
            const base: u64 = if (tree.joliet) 17 * 2048 else 16 * 2048;
            try d.read(base + 8, h[8..if (volume == null) @as(usize, 72) else 40]);
            try d.read(base + 190, h[190..830]);
        }
        try out.writeAll(&h);
    }
};

fn build(io: Io, alloc: Allocator, top: *Entry, path: Str, volume: ?Str, options: Options) !void {
    const joliet = options.joliet;
    const rock = options.rock;
    var names = Names{ .a = alloc };
    if (options.archive) |ar| try ar.read(&names, joliet);
    try names.assign(top, options);
    if (options.archive) |ar| {
        if (names.records.items.len != 0) {
            const map = try alloc.create(Entry);
            map.* = .{ .source = "", .name = "_conform.map", .uid = "sys", .gid = "sys", .size = names.records.items.len, .mtime = ar.now, .mode = 0o444 };
            ar.mapping = map;
            try top.children.append(alloc, map);
        }
    }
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
    const early = views[0].overflow and options.archive == null;
    if (early) for (views) |*tree| try tree.layout(&next, .all);
    if (options.archive) |ar| next = ar.marker + 1;
    for (views, 0..) |*tree, i| {
        for (tree.dirs.items) |dir| for (dir.children) |*node| {
            if (node.source.directory()) continue;
            if (rock and node.source.link != null) node.len = 0;
            if (options.archive) |ar| if (ar.mapping == node.source) continue;
            if (i == 0) {
                if (options.archive) |ar| if (try ar.reuse(io, node.source.source, node.len, next)) |old| {
                    node.lba = old;
                    node.retained = true;
                    try locations.put(alloc, node.source, old);
                    continue;
                };
                node.lba = next;
                try locations.put(alloc, node.source, next);
                next = try std.math.add(u32, next, sectors(node.len));
            } else node.lba = locations.get(node.source).?;
        };
    }
    if (options.archive) |ar| {
        for (views, 0..) |*tree, i| {
            try tree.layout(&next, .snapshot);
            for (tree.dirs.items) |dir| if (dir.source == ar.day) {
                ar.roots[i] = .{ .lba = dir.lba, .len = dir.len };
                break;
            };
        }
        ar.map_lba = next;
        next += sectors(names.records.items.len - ar.previous);
        ar.next = next;
        next += 1;
        const map_lba = if (ar.previous == 0) ar.map_lba else next;
        if (ar.previous != 0) next += sectors(names.records.items.len);
        for (views) |*tree| {
            for (tree.root.children) |*node| if (ar.mapping == node.source) {
                node.lba = map_lba;
            };
            try tree.layout(&next, .catalog);
        }
        if (ar.limit > 0 and @as(u64, next) * 2048 > ar.limit) return error.ImageTooLarge;
    } else if (!early) for (views) |*tree| try tree.layout(&next, .all);
    const old = if (options.archive) |ar| ar.old else null;
    const permissions = if (old) |d| (try d.source.file.stat(io)).permissions else Io.File.Permissions.default_file;
    var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = old != null, .permissions = permissions });
    defer dest.deinit(io);
    var buf: [8192]u8 = undefined;
    var writer = dest.file.writerStreaming(io, &buf);
    const out = &writer.interface;
    if (old) |d| try Archive.copy(d, out, 0, 16) else try out.splatByteAll(0, 16 * 2048);
    try views[0].descriptor(out, volume, next, old);
    if (options.boot != null) {
        var boot: Sector = @splat(0);
        @memcpy(boot[1..30], "CD001\x01EL TORITO SPECIFICATION");
        std.mem.writeInt(u32, boot[71..75], catalog, .little);
        try out.writeAll(&boot);
    }
    if (joliet) try views[1].descriptor(out, volume, next, old);
    try out.writeAll("\xffCD001\x01");
    try out.splatByteAll(0, 2048 - 7);
    if (options.boot) |path_in_image| try bootCatalog(out, &views[0].root, path_in_image);
    if (options.archive) |ar| try ar.header(out, joliet, names.records.items.len);
    if (early) for (views) |*tree| try tree.write(out, .all);
    for (views[0].dirs.items) |dir| for (dir.children) |*node| {
        if (node.source.directory()) continue;
        if (rock and node.source.link != null) continue;
        if (options.archive) |ar| if (ar.mapping == node.source or node.retained) continue;
        const f = try Io.Dir.cwd().openFile(io, node.source.source, .{});
        defer f.close(io);
        var reader = f.readerStreaming(io, &.{});
        try reader.interface.streamExact64(out, node.len);
        try out.splatByteAll(0, (2048 - node.len % 2048) % 2048);
    };
    if (options.archive) |ar| {
        for (views) |*tree| try tree.write(out, .snapshot);
        try ar.trailer(out, names.records.items);
        for (views) |*tree| try tree.write(out, .catalog);
    } else if (!early) for (views) |*tree| try tree.write(out, .all);
    try out.flush();
    // The temporary output may be write-only on Windows. After a
    // successful flush, the writer position is the emitted image length.
    if (writer.logicalPos() != @as(u64, next) * 2048) return error.BadImageSize;
    if (options.archive != null) try dest.file.sync(io);
    if (old != null) try dest.replace(io) else try dest.link(io);
}

pub fn run(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, mk: bool, argv: Args) !u8 {
    var args = argv;
    var create = mk;
    var options: Options = .{};
    var now: u32 = 0;
    var limit: u64 = 0;
    var root: Str = "./";
    var prototype: ?Str = null;
    var label: ?Str = null;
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
            'p', 's', 'v', 'b', 'n', 'm' => {
                var value: Str = arg[i..];
                if (value.len == 0) {
                    if (args.len == 0) return error.Usage;
                    value = args[0];
                    args = args[1..];
                }
                switch (flag) {
                    'p' => prototype = value,
                    'n' => now = try std.fmt.parseInt(u32, value, 10),
                    'm' => limit = try std.fmt.parseInt(u64, value, 0),
                    'b' => options.boot = value,
                    's' => root = value,
                    else => label = value,
                }
                break;
            },
            else => return error.Usage,
        };
    }
    if ((create and (limit != 0 or now != 0)) or (!create and options.boot != null)) return error.Usage;
    if (args.len != 1) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const spec = if (prototype) |path| try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 26)) else "+\n";
    const top = try proto.rdproto(io, a, env, root, spec);
    if (options.plan9) options.rock = false;
    if (create) {
        try build(io, a, top, args[0], label, options);
    } else {
        if (now == 0) now = @intCast(Io.Timestamp.now(io, .real).toSeconds());
        var ar = try Archive.init(io, a, args[0], top, &options, now, env.get("timezone"), limit);
        defer ar.deinit();
        options.archive = &ar;
        try build(io, a, ar.root, args[0], label, options);
    }
    return 0;
}

test "ISO numbers contain both byte orders" {
    var buf: [8]u8 = undefined;
    both(u32, &buf, 0x01020304);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1, 1, 2, 3, 4 }, &buf);
}

test "Rock Ridge splits a long link across SL fields and chained CE sectors" {
    const t = std.testing;
    var target: [255 + 201 * 19]u8 = @splat('y');
    @memset(target[0..255], 'x');
    for (0..19) |i| target[255 + 201 * i] = '/';
    var source: Entry = .{ .name = "link", .source = "", .mode = 0o777, .size = 0, .mtime = 0, .uid = "", .gid = "", .link = &target };
    var node: Node = .{ .source = &source, .name = source.name, .parent = undefined };
    node.parent = &node;
    var buf: [8192]u8 = undefined;
    const rr = try rockData(&buf, &node, null);
    try t.expectEqual(3, try Continuation.count(rr));
    var sectors_buf: [3 * 2048]u8 = undefined;
    var out = Io.Writer.fixed(&sectors_buf);
    var first: [28]u8 = undefined;
    Continuation.pointer(&first, 42, rr);
    try Continuation.write(&out, 42, rr);
    try t.expectEqual(sectors_buf.len, out.buffered().len);
    var ce: Str = &first;
    var link: [target.len]u8 = undefined;
    var result = Io.Writer.fixed(&link);
    var component = false;
    var more = true;
    for (0..3) |index| {
        try t.expectEqualStrings("CE\x1c\x01", ce[0..4]);
        try t.expectEqual(42 + index, std.mem.readInt(u32, ce[4..8], .little));
        try t.expectEqual(42 + index, std.mem.readInt(u32, ce[8..12], .big));
        const len = std.mem.readInt(u32, ce[20..24], .little);
        try t.expectEqual(len, std.mem.readInt(u32, ce[24..28], .big));
        try t.expect(len <= 2048);
        var fields: Str = sectors_buf[index * 2048 ..][0..len];
        ce = "";
        while (fields.len >= 4) {
            const field = fields[0..fields[2]];
            fields = fields[field.len..];
            if (std.mem.eql(u8, field[0..2], "CE")) {
                try t.expectEqual(0, fields.len);
                ce = field;
            } else if (std.mem.eql(u8, field[0..2], "SL")) {
                try t.expect(more);
                more = field[4] == 1;
                var parts = field[5..];
                while (parts.len > 0) {
                    if (!component and result.buffered().len > 0) try result.writeByte('/');
                    component = parts[0] == 1;
                    try result.writeAll(parts[2..][0..parts[1]]);
                    parts = parts[2..][parts[1]..];
                }
                // libarchive joins adjacent SL fields without an extra slash.
                if (more) try t.expect(component);
            }
        }
    }
    try t.expect(!component and !more and ce.len == 0);
    try t.expectEqualStrings(&target, result.buffered());
}
