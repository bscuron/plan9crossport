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

    fn less(_: void, a: Node, b: Node) bool {
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

const Tree = struct {
    root: Node,
    dirs: std.ArrayList(*Node) = .empty,
    table_len: u32 = 0,
    table_lba: u32 = 0,
    joliet: bool,
    plan9: bool,

    fn init(tree: *Tree, alloc: Allocator, top: *Entry, joliet: bool, plan9: bool) !void {
        tree.* = .{ .root = .{ .source = top, .name = "\x00", .parent = &tree.root }, .joliet = joliet, .plan9 = plan9 };
        try tree.dirs.append(alloc, &tree.root);
        var i: usize = 0;
        while (i < tree.dirs.items.len) : (i += 1) {
            if (i >= 65535) return error.TooManyDirectories;
            const d = tree.dirs.items[i];
            d.id = @intCast(i + 1);
            d.children = try alloc.alloc(Node, d.source.children.items.len);
            tree.table_len += @intCast(8 + d.name.len + d.name.len % 2);
            for (d.children, d.source.children.items) |*node, entry| {
                const name = try convert(alloc, entry.name, joliet);
                if (name.len == 0 or name.len > 221) return error.NameTooLong;
                node.* = .{ .source = entry, .parent = d, .name = name, .len = std.math.cast(u32, entry.size) orelse return error.FileTooLarge };
            }
            std.mem.sort(Node, d.children, {}, Node.less);
            for (d.children) |*node| if (node.source.directory()) try tree.dirs.append(alloc, node);
        }
    }

    fn record(tree: *Tree, buf: []u8, n: *Node, special: ?u8) !usize {
        const length = if (special != null) 1 else n.name.len;
        var end: usize = 33 + length + (1 - length % 2);
        const e = n.source;
        if (tree.plan9 and special == null) {
            if (end + 12 + e.uid.len + e.gid.len > 255) return error.NameTooLong;
            buf[end] = 0;
            end += 1;
            for ([_]Str{ e.uid, e.gid }) |value| {
                buf[end] = @intCast(value.len);
                end += 1;
                @memcpy(buf[end..][0..value.len], value);
                end += value.len;
            }
            end += end % 2;
            both(u32, buf[end..], e.mode);
            end += 8;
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

    fn layout(tree: *Tree, pos: *u32) !void {
        var i = tree.dirs.items.len;
        while (i != 0) {
            i -= 1;
            const d = tree.dirs.items[i];
            d.lba = pos.*;
            d.len = try tree.directory(d, null);
            pos.* += sectors(d.len);
        }
        tree.table_lba = pos.*;
        pos.* += 2 * sectors(tree.table_len);
    }

    fn write(tree: *Tree, out: *Io.Writer) !void {
        var i = tree.dirs.items.len;
        while (i != 0) {
            i -= 1;
            _ = try tree.directory(tree.dirs.items[i], out);
        }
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
        tree.text(h[8..40], if (tree.plan9) "PLAN 9 UTF8" else "UTF8");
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

fn build(io: Io, alloc: Allocator, top: *Entry, path: Str, volume: Str, plan9: bool, joliet: bool) !void {
    var trees: [2]Tree = undefined;
    const views = trees[0..@as(usize, if (joliet) 2 else 1)];
    var next: u32 = if (joliet) 19 else 18;
    var locations: std.AutoHashMapUnmanaged(*Entry, u32) = .empty;
    for (views, 0..) |*tree, i| {
        try tree.init(alloc, top, i != 0, i == 0 and plan9);
        for (tree.dirs.items) |dir| for (dir.children) |*node| {
            if (node.source.directory()) continue;
            if (i == 0) {
                node.lba = next;
                try locations.put(alloc, node.source, next);
                next = try std.math.add(u32, next, sectors(node.len));
            } else node.lba = locations.get(node.source).?;
        };
    }
    for (views) |*tree| try tree.layout(&next);
    var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{});
    defer dest.deinit(io);
    var buf: [8192]u8 = undefined;
    var writer = dest.file.writerStreaming(io, &buf);
    const out = &writer.interface;
    try out.splatByteAll(0, 16 * 2048);
    for (views) |*tree| try tree.descriptor(out, volume, next);
    try out.writeAll("\xffCD001\x01");
    try out.splatByteAll(0, 2048 - 7);
    for (views[0].dirs.items) |dir| for (dir.children) |*node| {
        if (node.source.directory()) continue;
        const f = try Io.Dir.cwd().openFile(io, node.source.source, .{});
        defer f.close(io);
        var reader = f.readerStreaming(io, &.{});
        try reader.interface.streamExact64(out, node.len);
        try out.splatByteAll(0, (2048 - node.len % 2048) % 2048);
    };
    for (views) |*tree| try tree.write(out);
    try out.flush();
    try dest.link(io);
}

pub fn run(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, mk: bool, argv: Args) !u8 {
    var args = argv;
    var create = mk;
    var plan9 = false;
    var joliet = false;
    var root: Str = "./";
    var prototype: ?Str = null;
    var label: Str = "9CD";
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, i| switch (flag) {
            'M' => create = true,
            '9' => plan9 = true,
            'j' => joliet = true,
            'D', 'a' => {},
            'p', 's', 'v' => {
                var value: Str = arg[i..];
                if (value.len == 0) {
                    if (args.len == 0) return error.Usage;
                    value = args[0];
                    args = args[1..];
                }
                switch (flag) {
                    'p' => prototype = value,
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
    try build(io, a, top, args[0], label, plan9, joliet);
    return 0;
}

test "ISO numbers contain both byte orders" {
    var buf: [8]u8 = undefined;
    both(u32, &buf, 0x01020304);
    try std.testing.expectEqualSlices(u8, &.{ 4, 3, 2, 1, 1, 2, 3, 4 }, &buf);
}
