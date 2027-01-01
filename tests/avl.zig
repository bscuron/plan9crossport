// Run with sh tests/avl.sh. Only this differential test links the C library.
const std = @import("std");
const avl = @import("avl");
const t = std.testing;

const Link = extern struct {
    parent: ?*Link,
    child: [2]?*Link,
    bal: c_int,
};
const Tree = opaque {};
const Walk = opaque {};
extern fn mkavltree(*const fn (*Link, *Link) callconv(.c) c_int) ?*Tree;
// lib9 also defines main. Supply only the two allocation hooks used
// by libavl so the Zig test runner owns the entry point.
export fn p9malloc(size: usize) ?*anyopaque {
    return std.c.malloc(size);
}
export fn p9free(p: ?*anyopaque) void {
    std.c.free(p);
}
extern fn insertavl(*Tree, *Link, *?*Link) void;
extern fn deleteavl(*Tree, *Link, *?*Link) void;
extern fn lookupavl(*Tree, *Link) ?*Link;
extern fn searchavl(*Tree, *Link, c_int) ?*Link;
extern fn avlwalk(*Tree) ?*Walk;
extern fn avlnext(*Walk) ?*Link;
extern fn avlprev(*Walk) ?*Link;
extern fn endwalk(*Walk) void;

// Two intrusive links in the same record let us compare node identity,
// including when the old and new records have equal keys.
const Item = struct {
    c: Link = undefined,
    z: avl.Avl = .{},
    key: i32,

    fn fromC(p: *Link) *Item {
        return @fieldParentPtr("c", p);
    }
    fn fromZ(p: *const avl.Avl) *const Item {
        return @fieldParentPtr("z", p);
    }
    fn cmpC(a: *Link, b: *Link) callconv(.c) c_int {
        return fromC(a).key - fromC(b).key;
    }
    fn cmpZ(a: *const avl.Avl, b: *const avl.Avl) std.math.Order {
        return std.math.order(fromZ(a).key, fromZ(b).key);
    }
};

fn same(c: ?*Link, z: ?*avl.Avl) !void {
    if (c) |node| {
        try t.expect(z != null and Item.fromC(node) == Item.fromZ(z.?));
    } else try t.expect(z == null);
}

test "rotations, replacement, deletion and exact or neighbor lookup" {
    const c = mkavltree(Item.cmpC).?;
    defer p9free(c);
    const z = try avl.mkavltree(t.allocator, Item.cmpZ);
    defer t.allocator.destroy(z);
    var items: [64][2]Item = undefined;
    for (&items, 0..) |*pair, i| pair.* = @splat(.{ .key = @intCast(i * 2) });
    var rng = std.Random.DefaultPrng.init(9);
    for (0..2048) |_| {
        const op = rng.random().int(u8);
        const item = &items[op & 63][(op >> 6) & 1];
        var old_c: ?*Link = undefined;
        var old_z: ?*avl.Avl = undefined;
        if (op < 128) {
            insertavl(c, &item.c, &old_c);
            avl.insertavl(z, &item.z, &old_z);
        } else {
            deleteavl(c, &item.c, &old_c);
            avl.deleteavl(z, &item.z, &old_z);
        }
        try same(old_c, old_z);
        for (&items) |*pair| {
            const found = lookupavl(c, &pair[0].c);
            const actual = avl.lookupavl(z, &pair[0].z);
            try same(found, actual);
            if (found) |n| {
                try same(n.parent, actual.?.parent);
                for (0..2) |i| try same(n.child[i], actual.?.child[i]);
                try t.expectEqual(n.bal, actual.?.bal);
            }
        }
        var probe = Item{ .key = rng.random().intRangeAtMost(i32, -1, 127) };
        for ([_]i32{ -1, 0, 1 }) |dir|
            try same(searchavl(c, &probe.c, dir), avl.searchavl(z, &probe.z, dir));
    }
}

test "simultaneous walks reverse direction after deletion" {
    const c = mkavltree(Item.cmpC).?;
    defer p9free(c);
    const z = try avl.mkavltree(t.allocator, Item.cmpZ);
    defer t.allocator.destroy(z);
    var items: [10]Item = undefined;
    for (&items, 0..) |*item, key| {
        item.* = .{ .key = @intCast(key) };
        var old_c: ?*Link = undefined;
        var old_z: ?*avl.Avl = undefined;
        insertavl(c, &item.c, &old_c);
        avl.insertavl(z, &item.z, &old_z);
    }
    const forward = avlwalk(c).?;
    defer endwalk(forward);
    const reverse = avlwalk(c).?;
    defer endwalk(reverse);
    const a = try avl.avlwalk(t.allocator, z);
    defer avl.endwalk(t.allocator, a);
    const b = try avl.avlwalk(t.allocator, z);
    defer avl.endwalk(t.allocator, b);
    try same(avlnext(forward), avl.avlnext(a));
    try same(avlnext(reverse), avl.avlnext(b));
    for ([_]usize{ 0, 9, 1, 8, 2 }) |key| {
        var old_c: ?*Link = undefined;
        var old_z: ?*avl.Avl = undefined;
        deleteavl(c, &items[key].c, &old_c);
        avl.deleteavl(z, &items[key].z, &old_z);
        try same(old_c, old_z);
        try same(avlnext(forward), avl.avlnext(a));
        try same(avlprev(reverse), avl.avlprev(b));
        try same(avlprev(forward), avl.avlprev(a));
    }
}
