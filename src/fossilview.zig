// Read-only Fossil and VAC block browser. A block is fetched on the first
// expansion of its node. Labels and descriptions own their text, so a single
// scratch block suffices for the entire tree.
const std = @import("std");
const fs = @import("fossil.zig");
const vt = @import("venti.zig");
const vac = @import("vac.zig");
const Disk = @import("diskfs.zig").Disk;
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const d = @import("draw.zig");
const Image = @import("memdraw.zig").Image;
const Font = @import("font.zig").Font;
const window = @import("window.zig");
const Menu = @import("viewmenu.zig").Menu;

const Block = struct {
    entry: fs.Entry,
    roots: usize = 0,
};
const Node = struct {
    text: Str,
    level: usize,
    children: std.ArrayList(*Node) = .empty,
    block: ?Block = null,
    expanded: bool = false,
    origin: d.Point = .{ .x = 0, .y = 0 },

    fn branch(n: *const Node) bool {
        return n.block != null or n.children.items.len != 0;
    }
    fn hit(n: *Node, p: d.Point) ?*Node {
        const delta = d.subpt(p, n.origin);
        if (n.branch() and delta.x >= 0 and delta.x < 11 and delta.y >= 0 and delta.y < 11) return n;
        if (n.expanded) for (n.children.items) |kid| {
            if (kid.hit(p)) |found| return found;
        };
        return null;
    }
};

const Tree = struct {
    arena: Alloc,
    im: ?fs.Image,
    client: ?*vt.Client,
    scratch: []u8,
    inactive: bool,
    nodes: usize = 0,

    fn add(t: *Tree, parent: ?*Node, comptime format: Str, args: anytype) !*Node {
        if (t.nodes >= 100_000) return error.TreeTooLarge;
        t.nodes += 1;
        const n = try t.arena.create(Node);
        const level = if (parent) |p| p.level + 1 else 0;
        if (level > 128) return error.TooDeep;
        n.* = .{ .level = level, .text = try std.fmt.allocPrint(t.arena, format, args) };
        if (parent) |p| try p.children.append(t.arena, n);
        return n;
    }

    fn score(t: *Tree, link: vt.Score) !Str {
        if (fs.local(link)) |addr| return std.fmt.allocPrint(t.arena, "0x{x:0>8}", .{addr});
        return std.fmt.allocPrint(t.arena, "{x}", .{&link});
    }

    fn root(t: *Tree, name: Str, remote: ?vt.Root) !*Node {
        const bs: u32 = @intCast(t.scratch.len);
        var entry = fs.Entry{ .file = .{ .kind = vt.dir_type, .psize = bs, .dsize = bs } };
        if (remote) |r| {
            const n = try t.add(null, "vac version=0x2 name={s} type={s} blocksize={d} score={x} prev={x}", .{ r.name, r.kind, r.blocksize, &r.link, &r.prev });
            const child = try t.add(n, "Block {x}: 'root' fs root", .{&r.link});
            entry.file.link = r.link;
            child.block = .{ .entry = entry, .roots = 3 };
            return n;
        }
        const h = t.im.?.header;
        const s = t.im.?.super;
        const n = try t.add(null, "{s}", .{name});
        const head = try t.add(n, "header version=0x1 (1) blockSize=0x{x} ({d}) super=0x{x} ({d}) label=0x{x} ({d}) data=0x{x} ({d}) end=0x{x} ({d})", .{ bs, bs, h.super, h.super, h.label, h.label, h.data, h.data, h.end, h.end });
        const sup = try t.add(head, "super version=0x1 epoch=[0x{x},0x{x}) qid=0x{x} active=0x{x} next=0x{x} current=0x{x} last={x} name={s}", .{ s.low, s.high, s.qid, s.active, s.next, s.current, &s.last, std.mem.sliceTo(&s.name, 0) });
        const active = try t.add(sup, "Block 0x{x}: 'active' fs root", .{s.active});
        entry.file.link = fs.reference(s.active);
        entry.tag = 1;
        active.block = .{ .entry = entry, .roots = 1 };
        return n;
    }

    fn source(t: *Tree, parent: *Node, e: fs.Entry) !void {
        const f = e.file;
        const depth = f.kind & 7;
        const name = if (depth != 0) try std.fmt.allocPrint(t.arena, "{s}+{d} pointer", .{ if (f.kind & 8 != 0) @as(Str, "BtDir") else "BtData", depth }) else if (f.kind == vt.dir_type) @as(Str, "entry") else "data";
        const n = try t.add(parent, "Block {s}: {s}", .{ try t.score(f.link), name });
        n.block = .{ .entry = e };
    }

    fn entries(t: *Tree, parent: *Node, raw: Str) !void {
        for (0..raw.len / 40) |i| {
            const b = raw[i * 40 ..][0..40];
            if (!t.inactive and b[8] & vt.Entry.active == 0) continue;
            const e = fs.Entry.unpack(b) catch |err| {
                _ = try t.add(parent, "entry {d}: {s}", .{ i, @errorName(err) });
                continue;
            };
            const f = e.file;
            const suffix = if (f.flags & vt.Entry.local != 0) try std.fmt.allocPrint(t.arena, " archive={d} snap={d} tag=0x{x}", .{ e.archive, e.snap, e.tag }) else "";
            const n = try t.add(parent, "Entry gen=0x{x} psize={d} dsize={d} depth={d} flags=0x{x} size={d} score={s}{s}", .{ f.gen, f.psize, f.dsize, f.kind & 7, b[8], f.size, try t.score(f.link), suffix });
            if (f.flags & vt.Entry.active == 0) {
                _ = try t.add(n, "inactive Entry", .{});
                continue;
            }
            try t.source(try t.add(n, "Source", .{}), e);
        }
    }

    fn metadata(t: *Tree, n: *Node, raw: Str) !void {
        const meta = vac.Meta.init(raw) catch return;
        const head = try t.add(n, "MetaBlock {d}/{d} space used, {d} add'l free {d}/{d} table used", .{ meta.buf.len, raw.len, std.mem.readInt(u16, raw[6..8], .big), meta.count, std.mem.readInt(u16, raw[8..10], .big) });
        for (0..meta.count) |i| {
            const dir = meta.get(i) catch |err| {
                _ = try t.add(head, "dirEntry {d}: {s}", .{ i, @errorName(err) });
                continue;
            };
            const child = try t.add(head, "dirEntry elem={s} data=0x{x}/0x{x} meta=0x{x}/0x{x}", .{ dir.name, dir.index, dir.gen, dir.mindex, dir.mgen });
            _ = try t.add(child, "qid=0x{x}\nuid={s} gid={s} mid={s}\nmtime={d} mcount={d} ctime={d} atime={d}\nmode={o}\nqidSpace {d} offset 0x{x} max 0x{x}", .{ dir.qid, dir.uid, dir.gid, dir.mid, dir.mtime, dir.mcount, dir.ctime, dir.atime, dir.mode, @intFromBool(dir.qidmax != null), dir.qidoffset, dir.qidmax orelse 0 });
        }
    }

    fn expand(t: *Tree, n: *Node) !void {
        const block = n.block orelse return;
        n.block = null;
        const e = block.entry;
        const f = e.file;
        const depth = f.kind & 7;
        const size = if (depth == 0) f.dsize else f.psize;
        if (size > t.scratch.len) return error.InvalidBlockSize;
        const buf = t.scratch[0..size];
        if (fs.local(f.link)) |addr| {
            const im = t.im orelse return error.MissingLocalBlock;
            const l = try im.label(addr);
            _ = try t.add(n, "label type={s}+{d} state=0x{x} epoch=0x{x} close=0x{x} tag=0x{x}", .{ if (l.kind & 8 != 0) @as(Str, "BtDir") else "BtData", l.kind & 7, l.state, l.epoch, l.close, l.tag });
            if (l.kind != f.kind or l.tag != e.tag or l.state == 0 or l.state == fs.Label.bad) return error.BadLabel;
            try im.read(addr, buf);
        } else {
            const raw = if (std.mem.eql(u8, &f.link, &vt.empty)) buf[0..0] else try (t.client orelse return error.NoVentiAddress).read(f.link, f.kind, buf);
            vt.extend(f.kind, buf, raw.len);
        }
        if (depth != 0) {
            for (0..size / 20) |i| {
                var child = e;
                child.file.kind -= 1;
                child.file.link = buf[i * 20 ..][0..20].*;
                if (!std.mem.eql(u8, &child.file.link, &vt.empty)) try t.source(n, child);
            }
        } else if (f.kind == vt.dir_type) {
            try t.entries(n, if (block.roots > 0) buf[0..@min(block.roots * 40, buf.len)] else buf);
        } else try t.metadata(n, buf);
    }

    fn dump(t: *Tree, n: *Node, out: *Io.Writer) anyerror!void {
        var lines = std.mem.splitScalar(u8, n.text, '\n');
        while (lines.next()) |line| {
            try out.splatByteAll(' ', n.level * 2);
            try out.print("{s}\n", .{line});
        }
        try t.expand(n);
        for (n.children.items) |child| try t.dump(child, out);
    }
};

fn paint(n: *Node, screen: Image, font: *Font, at: d.Point) anyerror!i32 {
    n.origin = d.Pt(at.x, at.y + @divTrunc(font.height - 11, 2));
    if (n.branch()) for (0..11) |y| {
        for (0..11) |x| {
            if (x != 0 and x != 10 and y != 0 and y != 10 and y != 5 and (x != 5 or n.expanded)) continue;
            const p = d.addpt(n.origin, d.Pt(@intCast(x), @intCast(y)));
            if (d.ptinrect(p, screen.r)) screen.put(p, 0);
        }
    };
    var top = at.y;
    var lines = std.mem.splitScalar(u8, n.text, '\n');
    while (lines.next()) |line| {
        if (top + font.height > 0 and top < screen.r.max.y) {
            var x = at.x + 13;
            var rest = line;
            while (@import("utf.zig").decode(rest)) |rune| {
                if (x >= screen.r.max.x) break;
                rest = rest[rune.width..];
                const g = try font.glyph(rune.value) orelse continue;
                g.render(screen, d.Pt(x, top), screen.r, 0xff);
                x += g.advance;
            }
        }
        top += font.height;
    }
    if (n.expanded) for (n.children.items) |child| {
        top = try paint(child, screen, font, d.Pt(at.x + 18, top));
    };
    return top;
}

fn browse(io: Io, a: Alloc, env: *const std.process.Environ.Map, t: *Tree, root: *Node) !void {
    const folder = try std.process.executableDirPathAlloc(io, a);
    defer a.free(folder);
    const bin = if (std.mem.eql(u8, std.fs.path.basename(folder), "fossil")) std.fs.path.dirname(folder) orelse "." else folder;
    const installation = env.get("PLAN9") orelse std.fs.path.dirname(bin) orelse ".";
    var font = try Font.openAt(io, a, installation, "/lib/font/bit/lucsans/unicode.8.font");
    defer font.deinit();
    var win: window.Window = undefined;
    try win.openResizable(io, a, env, "tree", 900, 640);
    defer win.close();
    var screen = try Image.init(a, d.Rect(0, 0, 900, 640), d.XRGB32);
    defer screen.deinit();
    var offset = d.ZP;
    var start = d.ZP;
    var anchor = d.ZP;
    var primary: u32 = 0;
    var buttons: u32 = 0;
    var menu: ?Menu = null;
    var dirty = true;
    while (true) {
        if (dirty) {
            screen.fill(0xffffffff);
            _ = try paint(root, screen, &font, offset);
            if (menu) |m| try m.draw(screen, &font, 0);
            try win.present(screen);
            dirty = false;
        }
        switch (try win.event()) {
            .close => return,
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |sz| {
                const next = try Image.init(a, d.Rect(0, 0, sz.w, sz.h), d.XRGB32);
                screen.deinit();
                screen = next;
                menu = null;
                dirty = true;
            },
            .key => |key| if (key == 'q' or key == 4 or key == 127) return,
            .mouse => |m| {
                const old = buttons;
                if (m.buttons & 1 == 0) primary = 0 else if (primary == 0) primary = m.primary;
                buttons = (m.buttons & ~@as(u32, 1)) | primary;
                const p = d.Pt(m.x, m.y);
                if (menu) |*popup| {
                    popup.hit(p);
                    if (buttons != 2) {
                        if (buttons == 0 and popup.selected != null) return;
                        menu = null;
                    }
                } else if (old == 0 and buttons == 2) {
                    menu = Menu.open(screen, p, 2, 0, 0, &.{"exit"}, &font);
                } else if (old == 0 and buttons == 1) {
                    start = offset;
                    anchor = p;
                } else if (old == 1) {
                    offset = if (buttons <= 1) d.addpt(start, d.subpt(p, anchor)) else start;
                } else if (old == 4 and buttons == 0) {
                    if (root.hit(p)) |n| {
                        t.expand(n) catch |err| {
                            _ = try t.add(n, "error: {s}", .{@errorName(err)});
                        };
                        n.expanded = !n.expanded;
                    }
                } else if (buttons & 24 != 0) {
                    offset.y += if (buttons & 8 != 0) font.height * 3 else -font.height * 3;
                } else continue;
                dirty = true;
            },
        }
    }
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const inactive = args.len > 0 and std.mem.eql(u8, args[0], "-a");
    if (args.len != 1 + @as(usize, @intFromBool(inactive))) return error.Usage;
    const name = args[args.len - 1];
    if (name.len == 0 or name[0] == '-') return error.Usage;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const alloc = arena.allocator();
    var session: vt.Session = undefined;
    var client: ?*vt.Client = null;
    if (env.get("venti")) |host| {
        if (session.connect(io, host)) |_| {
            client = &session.client;
        } else |err| {
            if (std.mem.startsWith(u8, name, "vac:")) return err;
            std.debug.print("fossil/view: cannot dial venti: {s}\n", .{@errorName(err)});
        }
    }
    defer if (client != null) session.close(io);
    var im: ?fs.Image = null;
    var remote: ?vt.Root = null;
    var buf: [vt.Root.size]u8 = undefined;
    if (std.mem.startsWith(u8, name, "vac:")) {
        const c = client orelse return error.NoVentiAddress;
        remote = try vt.Root.unpack(try c.read(try vt.parse(name), vt.root_type, &buf));
    } else {
        const disk = try Disk.open(io, .cwd(), name);
        errdefer disk.close();
        im = try fs.Image.open(disk);
    }
    defer if (im) |local| local.disk.close();
    const size = if (im) |local| local.header.block_size else remote.?.blocksize;
    if (size > 1024 * 1024) return error.InvalidBlockSize;
    var tree = Tree{ .arena = alloc, .im = im, .client = client, .scratch = try alloc.alloc(u8, size), .inactive = inactive };
    const root = try tree.root(name, remote);
    if (window.enabled(env)) try browse(io, a, env, &tree, root) else try tree.dump(root, out);
    return 0;
}
