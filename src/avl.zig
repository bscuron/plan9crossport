// Intrusive AVL tree. Embed Node in the caller's record and recover the
// containing record with @fieldParentPtr. Nodes and active walks stay put.
const std = @import("std");
pub const Node = struct {
    parent: ?*Node = null,
    child: [2]?*Node = .{ null, null },
    height: u8 = 1,
    /// libavl balance factor, right height minus left height.
    bal: i32 = 0,

    fn link(n: *Node, side: u1, subtree: ?*Node) void {
        n.child[side] = subtree;
        if (subtree) |sub| sub.parent = n;
    }
    fn depth(n: ?*Node) u8 {
        return if (n) |node| node.height else 0;
    }
    fn update(n: *Node) void {
        const left = depth(n.child[0]);
        const right = depth(n.child[1]);
        n.height = 1 + @max(left, right);
        n.bal = @as(i32, right) - left;
    }
    fn extreme(n: *Node, side: u1) *Node {
        var current = n;
        while (current.child[side]) |child| current = child;
        return current;
    }
    fn neighbor(n: *Node, side: u1) ?*Node {
        if (n.child[side]) |child| return child.extreme(~side);
        var current = n;
        while (current.parent) |parent| : (current = parent) {
            if (parent.child[side] != current) return parent;
        }
        return null;
    }
};

pub const Compare = *const fn (*const Node, *const Node) std.math.Order;

pub const Tree = struct {
    root: ?*Node = null,
    compare: Compare,
    walks: ?*Walk = null,

    pub fn lookup(t: *const Tree, key: *const Node) ?*Node {
        return t.search(key, .eq);
    }
    /// For an absent key, .lt selects its predecessor and .gt its successor.
    pub fn search(t: *const Tree, key: *const Node, near: std.math.Order) ?*Node {
        var current = t.root;
        var candidate: ?*Node = null;
        while (current) |n| {
            const order = t.compare(key, n);
            if (order == .eq) return n;
            if (near != .eq and near != order) candidate = n;
            current = n.child[@intFromBool(order == .gt)];
        }
        return candidate;
    }
    fn replace(t: *Tree, n: *Node, replacement: ?*Node) void {
        if (n.parent) |parent| {
            parent.link(@intFromBool(parent.child[1] == n), replacement);
        } else {
            t.root = replacement;
            if (replacement) |r| r.parent = null;
        }
    }
    fn rotate(t: *Tree, n: *Node, side: u1) *Node {
        const pivot = n.child[side].?;
        t.replace(n, pivot);
        n.link(side, pivot.child[~side]);
        pivot.link(~side, n);
        n.update();
        pivot.update();
        return pivot;
    }
    fn balance(t: *Tree, start: ?*Node) void {
        var current = start;
        while (current) |n| {
            n.update();
            const heavy: u1 = @intFromBool(Node.depth(n.child[1]) > Node.depth(n.child[0]));
            if (Node.depth(n.child[heavy]) > 1 + Node.depth(n.child[~heavy])) {
                const child = n.child[heavy].?;
                if (Node.depth(child.child[~heavy]) > Node.depth(child.child[heavy])) _ = t.rotate(child, ~heavy);
                current = t.rotate(n, heavy).parent;
            } else current = n.parent;
        }
    }

    /// Return the displaced node when the key was already present.
    pub fn insert(t: *Tree, new: *Node) ?*Node {
        var current = t.root;
        var parent: ?*Node = null;
        var side: u1 = 0;
        while (current) |n| {
            const order = t.compare(new, n);
            if (order == .eq) {
                if (new == n) return n;
                new.* = n.*;
                t.replace(n, new);
                for (new.child) |slot| if (slot) |child| {
                    child.parent = new;
                };
                var cursor = t.walks;
                while (cursor) |w| : (cursor = w.next_walk) if (w.node == n) {
                    w.node = new;
                };
                n.* = .{};
                return n;
            }
            parent = n;
            side = @intFromBool(order == .gt);
            current = n.child[side];
        }
        new.* = .{};
        if (parent) |par| par.link(side, new) else t.root = new;
        t.balance(parent);
        return null;
    }

    pub fn remove(t: *Tree, key: *const Node) ?*Node {
        const n = t.lookup(key) orelse return null;
        var cursor = t.walks;
        while (cursor) |w| : (cursor = w.next_walk) {
            if (w.node != n) continue;
            w.node = n.neighbor(0);
            w.moved = true;
            if (w.node == null) w.started = false;
        }
        var start = n.parent;
        if (n.child[0] != null and n.child[1] != null) {
            const successor = n.child[1].?.extreme(0);
            if (successor.parent != n) {
                start = successor.parent;
                t.replace(successor, successor.child[1]);
                successor.link(1, n.child[1]);
            } else start = successor;
            t.replace(n, successor);
            successor.link(0, n.child[0]);
        } else t.replace(n, n.child[0] orelse n.child[1]);
        n.* = .{};
        t.balance(start);
        return n;
    }

    /// Register a caller-owned cursor. Always pair with Walk.end().
    pub fn walk(t: *Tree, w: *Walk) void {
        w.* = .{ .tree = t, .next_walk = t.walks };
        t.walks = w;
    }
};

pub const Walk = struct {
    tree: *Tree,
    next_walk: ?*Walk,
    node: ?*Node = null,
    started: bool = false,
    moved: bool = false,
    pub fn end(w: *Walk) void {
        var link = &w.tree.walks;
        while (link.*) |item| {
            if (item == w) {
                link.* = w.next_walk;
                w.* = undefined;
                return;
            }
            link = &item.next_walk;
        }
        unreachable;
    }
    pub fn next(w: *Walk) ?*Node {
        return w.step(1);
    }
    pub fn prev(w: *Walk) ?*Node {
        return w.step(0);
    }
    fn step(w: *Walk, side: u1) ?*Node {
        if (!w.started) {
            w.node = if (w.tree.root) |root| root.extreme(~side) else null;
            w.started = true;
        } else if (w.moved and side == 0) {
            // Only avlprev consumes walkdel's marker. Even if avlnext
            // intervened, the first reverse step returns the current node.
            w.moved = false;
        } else if (w.node) |n| {
            w.node = n.neighbor(side);
        }
        return w.node;
    }
};

// Named libavl entry points. Nodes remain caller-owned. Use Tree.walk
// for a stack cursor or pair avlwalk and endwalk with the same allocator.
pub const Avl = Node;
pub const Avltree = Tree;
pub const Avlwalk = Walk;
pub const avlnext = Walk.next;
pub const avlprev = Walk.prev;
pub const lookupavl = Tree.lookup;

/// Destroy the tree with a.destroy(tree) after ending its walks.
pub fn mkavltree(a: std.mem.Allocator, compare: Compare) !*Tree {
    const tree = try a.create(Tree);
    tree.* = .{ .compare = compare };
    return tree;
}

pub fn insertavl(tree: *Tree, new: *Node, old: *?*Node) void {
    old.* = tree.insert(new);
}

pub fn deleteavl(tree: *Tree, key: *const Node, old: *?*Node) void {
    old.* = tree.remove(key);
}

pub fn searchavl(tree: *const Tree, key: *const Node, neighbor: i32) ?*Node {
    return tree.search(key, std.math.order(neighbor, 0));
}

pub fn avlwalk(a: std.mem.Allocator, tree: *Tree) !*Walk {
    const w = try a.create(Walk);
    tree.walk(w);
    return w;
}

pub fn endwalk(a: std.mem.Allocator, w: *Walk) void {
    w.end();
    a.destroy(w);
}

const Item = struct {
    key: usize,
    node: Node = .{},
    fn value(n: *const Node) usize {
        const item: *const Item = @fieldParentPtr("node", n);
        return item.key;
    }
    fn compare(a: *const Node, b: *const Node) std.math.Order {
        return std.math.order(value(a), value(b));
    }
};
fn verify(slot: ?*Node, parent: ?*Node, lo: usize, hi: usize) !u8 {
    const node = slot orelse return 0;
    const key = Item.value(node);
    try std.testing.expect(node.parent == parent and lo <= key and key < hi);
    const l = try verify(node.child[0], node, lo, key);
    const r = try verify(node.child[1], node, key + 1, hi);
    try std.testing.expect(l <= r + 1 and r <= l + 1);
    try std.testing.expectEqual(1 + @max(l, r), node.height);
    try std.testing.expectEqual(@as(i32, r) - l, node.bal);
    return node.height;
}
test "rebalancing, replacement, neighbor lookup and deletion while walking" {
    const t = std.testing;
    var tree = Tree{ .compare = Item.compare };
    var items: [127]Item = undefined;
    for (&items, 0..) |*item, i| {
        item.* = .{ .key = 2 * i };
        try t.expect(tree.insert(&item.node) == null);
        _ = try verify(tree.root, null, 0, 254);
    }
    const probe = Item{ .key = 51 };
    try t.expect(tree.lookup(&probe.node) == null);
    try t.expectEqual(50, Item.value(tree.search(&probe.node, .lt).?));
    try t.expectEqual(52, Item.value(tree.search(&probe.node, .gt).?));
    var a: Walk = undefined;
    var b: Walk = undefined;
    tree.walk(&a);
    defer a.end();
    tree.walk(&b);
    defer b.end();
    try t.expectEqual(0, Item.value(a.next().?));
    try t.expectEqual(252, Item.value(b.prev().?));
    var replacement = Item{ .key = 0 };
    try t.expect(tree.insert(&replacement.node) == &items[0].node);
    try t.expect(a.node == &replacement.node);
    try t.expect(tree.remove(&items[0].node) == &replacement.node);
    try t.expectEqual(2, Item.value(a.next().?));
    _ = tree.remove(&items[126].node);
    try t.expectEqual(250, Item.value(b.prev().?));
    for (0..125) |i| {
        const item = &items[1 + (i * 37) % 125];
        try t.expect(tree.remove(&item.node) == &item.node);
        _ = try verify(tree.root, null, 0, 254);
    }
    try t.expect(tree.root == null);
}

test "libavl deletion restarts at either end and only prev consumes the moved marker" {
    const t = std.testing;
    const tree = try mkavltree(t.allocator, Item.compare);
    defer t.allocator.destroy(tree);
    var items = [_]Item{ .{ .key = 1 }, .{ .key = 3 }, .{ .key = 5 } };
    var old: ?*Avl = undefined;
    for (&items) |*item| {
        insertavl(tree, &item.node, &old);
        try t.expect(old == null);
    }
    const probe = Item{ .key = 4 };
    try t.expect(lookupavl(tree, &probe.node) == null);
    try t.expect(searchavl(tree, &probe.node, -1) == &items[1].node);
    try t.expect(searchavl(tree, &probe.node, 1) == &items[2].node);
    const forward = try avlwalk(t.allocator, tree);
    defer endwalk(t.allocator, forward);
    const reverse = try avlwalk(t.allocator, tree);
    defer endwalk(t.allocator, reverse);
    try t.expect(avlnext(forward) == &items[0].node);
    try t.expect(avlnext(reverse) == &items[0].node);
    deleteavl(tree, &items[0].node, &old);
    try t.expect(old == &items[0].node);
    try t.expect(avlnext(forward) == &items[1].node);
    try t.expect(avlprev(forward) == &items[1].node);
    try t.expect(avlprev(reverse) == &items[2].node);
    try t.expect(avlprev(reverse) == &items[2].node);
    try t.expect(avlprev(reverse) == &items[1].node);
    deleteavl(tree, &items[0].node, &old);
    try t.expect(old == null);
}

test "allocation failure leaves the walk list intact" {
    const t = std.testing;
    try t.expectError(error.OutOfMemory, mkavltree(t.failing_allocator, Item.compare));
    var tree = Tree{ .compare = Item.compare };
    const a = try avlwalk(t.allocator, &tree);
    const b = try avlwalk(t.allocator, &tree);
    endwalk(t.allocator, a);
    defer endwalk(t.allocator, b);
    try t.expectError(error.OutOfMemory, avlwalk(t.failing_allocator, &tree));
    try t.expect(tree.walks == b and b.next_walk == null);
    try t.expect(avlnext(b) == null);
}
