// In-memory file trees from lib9p/file.c and uid.c.
const std = @import("std");
const Io = std.Io;
const Stat = @import("ninep.zig").Stat;
const Str = []const u8;
const directory = 0x80000000;
const Destroy = *const fn (*File) void;

pub const Tree = struct {
    io: Io,
    allocator: std.mem.Allocator,
    root: *File,
    destroy: ?Destroy,
    mutex: Io.Mutex = .init,
    next: u64 = 0,

    /// Supply the server's user for uid. A missing group defaults to uid.
    pub fn init(io: Io, a: std.mem.Allocator, uid: Str, gid: ?Str, mode: u32, destroy: ?Destroy) !*Tree {
        const tree = try a.create(Tree);
        errdefer a.destroy(tree);
        tree.* = .{ .io = io, .allocator = a, .root = undefined, .destroy = destroy };
        const root = try tree.alloc("/", uid, gid orelse uid, uid, mode | directory);
        root.dir.qid.kind = 0x80;
        root.parent = root;
        tree.root = root;
        return tree;
    }

    fn alloc(tree: *Tree, name: Str, uid: Str, gid: Str, muid: Str, mode: u32) !*File {
        const a = tree.allocator;
        const f = try a.create(File);
        errdefer a.destroy(f);
        const now: u32 = @intCast(Io.Timestamp.now(tree.io, .real).toSeconds());
        f.* = .{ .tree = tree, .dir = .{ .mode = mode, .atime = now, .mtime = now } };
        errdefer for ([_]Str{ f.dir.name, f.dir.uid, f.dir.gid, f.dir.muid }) |text| a.free(text);
        inline for (.{ "name", "uid", "gid", "muid" }, .{ name, uid, gid, muid }) |field, text| {
            @field(f.dir, field) = try a.dupe(u8, text);
        }
        return f;
    }

    /// Close callers' references and directory cursors first. Release the
    /// tree's references in postorder without recursing on directory depth.
    pub fn deinit(tree: *Tree) void {
        var f = tree.root;
        while (true) {
            if (f.children.pop()) |child| {
                if (child) |c| f = c;
                continue;
            }
            const parent = f.parent.?;
            const root = f == tree.root;
            std.debug.assert(f.refs.load(.acquire) == 1);
            f.closefile();
            if (root) break;
            f = parent;
        }
        tree.allocator.destroy(tree);
    }
};

pub const File = struct {
    tree: *Tree,
    parent: ?*File = null,
    dir: Stat,
    aux: ?*anyopaque = null,
    refs: std.atomic.Value(usize) = .init(1),
    // Append new slots and iterate in reverse, like the C linked list.
    children: std.ArrayList(?*File) = .empty,
    nchild: usize = 0,

    pub fn retain(f: *File) *File {
        _ = f.refs.fetchAdd(1, .monotonic);
        return f;
    }
    pub fn closefile(f: *File) void {
        if (f.refs.fetchSub(1, .acq_rel) != 1) return;
        if (f.tree.destroy) |drop| drop(f);
        const a = f.tree.allocator;
        f.children.deinit(a);
        for ([_]Str{ f.dir.name, f.dir.uid, f.dir.gid, f.dir.muid }) |text| a.free(text);
        a.destroy(f);
    }

    pub fn hasperm(f: *const File, uid: Str, perm: u32) bool {
        const d = f.dir;
        var mask = d.mode & 7;
        if (std.mem.eql(u8, uid, d.uid)) mask |= (d.mode >> 6) & 7;
        if (std.mem.eql(u8, uid, d.gid)) mask |= (d.mode >> 3) & 7;
        return mask & perm == perm;
    }

    /// The parent is borrowed. The caller owns one reference to the child.
    pub fn createfile(parent: *File, name: Str, uid: ?Str, mode: u32, aux: ?*anyopaque) !*File {
        const tree = parent.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        if (parent.dir.qid.kind & 0x80 == 0) return error.CreateInNonDirectory;
        if (parent.parent == null) return error.NoParent;
        var hole: ?usize = null;
        for (parent.children.items, 0..) |slot, i| {
            if (slot) |child| {
                if (std.mem.eql(u8, child.dir.name, name)) return error.FileAlreadyExists;
            } else if (hole == null) {
                hole = i;
            }
        }
        if (hole == null) try parent.children.ensureUnusedCapacity(tree.allocator, 1);
        const f = try tree.alloc(name, uid orelse parent.dir.uid, parent.dir.gid, uid orelse "unknown", mode);
        f.dir.qid = .{ .path = tree.next, .kind = @intCast((mode >> 24) & 0xe0) };
        tree.next +%= 1;
        f.parent = parent;
        f.aux = aux;
        if (hole) |i| parent.children.items[i] = f else parent.children.appendAssumeCapacity(f);
        parent.nchild += 1;
        return f.retain();
    }

    /// Like removefile, consume the caller's reference even on failure.
    pub fn removefile(f: *File) !void {
        defer f.closefile();
        const tree = f.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        const parent = f.parent orelse return error.NoParent;
        if (parent == f) return error.CannotRemoveRoot;
        if (f.nchild != 0) return error.HasChildren;
        for (parent.children.items) |*slot| {
            if (slot.* != f) continue;
            slot.* = null;
            parent.nchild -= 1;
            f.parent = null;
            f.closefile(); // The caller's reference keeps f alive until unlock.
            return;
        }
        unreachable;
    }

    /// Consume the starting reference and return a new one on success.
    pub fn walkfile(start: *File, path: Str) ?*File {
        defer start.closefile();
        const tree = start.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        var f = start;
        var rest = path;
        while (true) {
            const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
            const elem = rest[0..end];
            if (std.mem.eql(u8, elem, "..")) {
                f = f.parent orelse return null;
            } else {
                for (f.children.items) |slot| {
                    const child = slot orelse continue;
                    if (std.mem.eql(u8, child.dir.name, elem)) {
                        f = child;
                        break;
                    }
                } else return null;
            }
            if (end + 1 >= rest.len) return f.retain();
            rest = rest[end + 1 ..];
        }
    }

    pub fn opendirfile(f: *File) ?Readdir {
        const tree = f.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        if (f.dir.mode & directory == 0) return null;
        return .{ .dir = f.retain(), .remaining = f.children.items.len };
    }
};

pub const Readdir = struct {
    dir: *File,
    remaining: usize,

    pub fn closedirfile(r: *Readdir) void {
        r.dir.closefile();
        r.* = undefined;
    }
    pub fn readdirfile(r: *Readdir, buf: []u8) !usize {
        const tree = r.dir.tree;
        tree.mutex.lockUncancelable(tree.io);
        defer tree.mutex.unlock(tree.io);
        var pos: usize = 0;
        while (r.remaining > 0 and pos + 2 <= buf.len) : (r.remaining -= 1) {
            const f = r.dir.children.items[r.remaining - 1] orelse continue;
            const n = try f.dir.convD2M(buf[pos..]);
            if (n <= 2) break;
            pos += n;
        }
        return pos;
    }
};
