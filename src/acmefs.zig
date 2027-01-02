// Acme's 9P window files. Keep byte offsets internally and expose rune
// positions through addr, ctl and event, as in acme(4).
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const p = @import("ninep.zig");
const lib = @import("lib9p.zig");
const fdpass = @import("openfd.zig");
const Msg = p.Message;
const Range = @import("regexp.zig").Span;
const zero = Range{ .start = 0, .end = 0 };
const Buffer = std.ArrayList(u8);
const buffer_runes = (32 * 1024 + 24) / @sizeOf(u32); // dat.h RBUFSIZE
// Low path byte from Acme's Qdir...QWxdata table. Window directories
// use Qdir, and a window's editout has its own slot between data and errors.
const Kind = enum(u8) {
    root,
    acme,
    cons,
    consctl,
    draw,
    editout,
    index,
    label,
    log,
    new,
    addr,
    body,
    ctl,
    data,
    errors = 15,
    event,
    rdsel,
    wrsel,
    tag,
    xdata,
    dir,
};
const roots = [_]Kind{ .acme, .cons, .consctl, .draw, .editout, .index, .label, .log, .new };
const files = [_]Kind{ .addr, .body, .ctl, .data, .editout, .errors, .event, .rdsel, .wrsel, .tag, .xdata };
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn runes(bytes: Str) usize {
    var text = bytes;
    var n: usize = 0;
    while (@import("utf.zig").decode(text)) |r| {
        text = text[r.width..];
        n += 1;
    }
    return n;
}
fn failure(s: Str) Msg {
    return .{ .kind = .Rerror, .ename = s };
}
fn slice(data: Str, offset: u64, max: usize) Str {
    const start = @min(offset, data.len);
    return data[start..][0..@min(data.len - start, max)];
}
const Node = struct {
    id: u32 = 0,
    kind: Kind = .root,
    fn directory(n: Node) bool {
        return n.kind == .root or n.kind == .new or n.kind == .dir or n.kind == .acme or n.kind == .draw;
    }
    fn qid(n: Node) p.Qid {
        const path: u8 = switch (n.kind) {
            .dir => 0,
            .editout => if (n.id == 0) 5 else 14,
            else => @backingInt(n.kind),
        };
        return .{ .kind = @intCast(n.mode() >> 24), .path = (@as(u64, n.id) << 8) | path };
    }
    fn mode(n: Node) u32 {
        if (n.kind == .draw) return 0x80000000;
        if (n.directory()) return 0x80000140;
        return switch (n.kind) {
            .index, .log, .rdsel => 0o400,
            .errors, .wrsel, .editout => 0o200,
            .consctl => 0,
            .body, .tag => 0x40000000 | 0o600,
            else => 0o600,
        };
    }
    fn stat(n: Node, h: *Host) p.Stat {
        const now: u32 = @intCast(Io.Timestamp.now(h.io, .real).toSeconds());
        return .{ .name = switch (n.kind) {
            .root, .dir => ".",
            else => @tagName(n.kind),
        }, .qid = n.qid(), .uid = h.user, .gid = h.user, .muid = h.user, .atime = now, .mtime = now, .mode = n.mode() };
    }
};
const Stamp = @import("metadata.zig").Stamp;

// A file replaced or touched without changing its contents does not
// require confirmation. Keep a digest with the metadata across renames.
const DiskState = struct {
    stamp: Stamp,
    contents: ?struct { size: u64, digest: [32]u8 },

    fn init(stamp: Stamp, bytes: Str) DiskState {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return .{ .stamp = stamp, .contents = .{ .size = bytes.len, .digest = digest } };
    }

    fn sameContents(state: DiskState, h: *Host, name: Str, now: Stamp) bool {
        const original = state.contents orelse return false;
        if (now.size != original.size) return false;
        const bytes = Io.Dir.cwd().readFileAlloc(h.io, name, h.a, .limited64(now.size +| 1)) catch return false;
        defer h.a.free(bytes);
        return std.mem.eql(u8, &original.digest, &DiskState.init(now, bytes).contents.?.digest);
    }
};

const Dump = @import("acmedump.zig");
// A document owns the bytes, on-disk identity and history. A Zerox
// window has its own tag, selections, viewport, font and event readers.
const Document = struct {
    current: ?*Window = null,

    views: std.ArrayList(*Window) = .empty,
    body: Buffer = .empty,
    changes: std.ArrayList(Window.Change) = .empty,
    revision: usize = 0,
    // filemark advances the sequence even before the first delta.
    pending_mark: enum { none, deferred, unsaved, saved } = .none,
    saved_revision: ?usize = 0,
    dirty: bool = false,
    stamp: ?DiskState = null,
    generation: u64 = 0,

    fn indexed(d: *Document) ?*Window {
        if (d.current) |w| if (!w.deleted) return w;
        for (d.views.items) |view| if (!view.deleted) return view;
        return null;
    }

    fn create(a: Alloc, w: *Window) !*Document {
        const d = try a.create(Document);
        errdefer a.destroy(d);
        d.* = .{};
        try d.views.append(a, w);
        return d;
    }
    // File.mod controls Putall and the modified square. Window.dirty
    // independently controls winclean and the fifth field of ctl.
    fn setDirty(d: *Document, dirty: bool) void {
        d.dirty = dirty;
        for (d.views.items) |view| view.dirty = dirty;
    }
    fn saveRevision(d: *Document) void {
        if (d.pending_mark == .none) {
            d.saved_revision = d.revision;
        } else {
            // Put saved the empty sequence, not the previous delta.
            d.pending_mark = .saved;
            d.saved_revision = null;
        }
        for (d.views.items) |view| view.put_revision = d.saved_revision;
    }
    fn resetViews(d: *Document) void {
        for (d.views.items) |view| {
            view.setAddress(zero);
            view.dot = zero;
            view.origin = 0;
            view.last_input = 0;
            view.search_limit = null;
            view.join_next = false;
        }
    }
};

const Window = struct {
    doc: *Document,
    dirty: bool = false,
    name_len: usize = 0,
    typing_name: ?u64 = null,
    includes: std.ArrayList(Str) = .empty,
    fixed: bool = false,
    custom: ?*CustomFont = null,
    frame_width: ?i32 = null,
    frame_end: usize = 0,
    reveal_output: bool = false,
    indent: ?bool = null,
    tabstop: ?u31 = null,
    id: u32,
    number: Str,
    tag: Buffer = .empty,
    tag_dot: Range = zero,
    tag_origin: usize = 0,
    tag_last_input: usize = 0,
    tag_height: i32 = 0,
    last_slot: ?draw.Rectangle = null,
    keep_tag_height: bool = false,
    tag_expanded: bool = true,
    file_menu: bool = true,
    menu_origin: u8 = 'K',
    menu_state: ?u4 = 0,
    keep_typing_menu: bool = false,
    // Acme's putseq belongs to the window. Zerox starts at sequence
    // zero even when another view has already saved a later revision.
    put_revision: ?usize = 0,
    edit_serial: u64 = 0,
    edit_output: ?Buffer = null,
    edit_busy: bool = false,
    events: Buffer = .empty,
    show_pending: bool = false,
    // A reply can return the click range or the expansion (libacme).
    // Keep local gestures separate from data supplied by the 9P writer.
    delegated: std.ArrayList(Delegated) = .empty,
    addr: Range = zero,
    addr_runes: ?Range = null,
    // Acme keeps the forward search endpoint as an absolute rune number.
    search_limit: ?usize = null,
    addr_open: usize = 0,
    data_open: usize = 0,
    dot: Range = zero,
    last_input: usize = 0,
    isdir: bool = false,
    dir_names: ?Str = null,
    dir_layout: ?struct { width: i32, tab: i32, font: *Font } = null,
    column: usize = 0,
    weight: i32 = 1000,
    zoom: enum { normal, full } = .normal,
    dump_command: ?Str = null,
    dump_dir: ?Str = null,
    dump_id: ?usize = null,
    dump_top: f64 = 0,
    deleted: bool = false,
    readers: usize = 0,
    rdsel_open: bool = false,
    ctl_owner: ?*Session = null,
    origin: usize = 0,
    scroll_counts: ?struct { generation: u64, len: usize, origin: usize, first: usize, total: usize } = null,
    nomark: bool = false,
    join_next: bool = false,

    const CustomFont = struct { face: Font, name: Str, tab: i32 };
    const Delegated = struct {
        op: u8,
        original: Range,
        expanded: Range,
        command: Range,
        argument: ?View.Argument,
        generation: u64,
        tag_version: u64,
        unread: usize,
    };
    const Change = struct {
        at: usize,
        continued: bool = false,
        modified: bool,
        edit_group: u64 = 0,
        rename: bool = false,
        name_stamp: ?DiskState = null,
        before: Str,
        after: Buffer,
        fn free(c: Change, a: Alloc) void {
            a.free(c.before);
            a.free(c.after.allocatedSlice());
        }
    };
    fn resetHistory(w: *Window, a: Alloc) void {
        for (w.doc.changes.items) |change| change.free(a);
        w.doc.changes.clearRetainingCapacity();
        w.doc.revision = 0;
        w.doc.pending_mark = .none;
        w.join_next = false;
        w.doc.saved_revision = if (w.doc.dirty) null else 0;
        // Get resets the file sequence, not each window's putseq.
        // A discarded nonzero revision can no longer be reached.
        for (w.doc.views.items) |view| {
            if (view.put_revision != 0 or w.doc.dirty) view.put_revision = null;
        }
    }
    fn replace(w: *Window, h: *Host, where: Range, data: Str) !void {
        w.join_next = false;
        return w.replaceFrom(h, where, data, h.event_origin);
    }
    // texttype cuts a selection at the first key's filemark and inserts
    // cached text at the last mark. Split the replacement once another
    // key marks the file, including Escape before it commits the cache.
    fn markTyping(w: *Window, a: Alloc) !void {
        const d = w.doc;
        if (d.revision == 0 or d.revision != d.changes.items.len or d.saved_revision == d.revision) return;
        const i = d.revision - 1;
        // Completing a newly typed prefix commits it and caches the
        // suffix under one mark. A later key gives the suffix a new mark.
        d.changes.items[i].continued = false;
        if (d.changes.items[i].before.len == 0 or d.changes.items[i].after.items.len == 0) return;
        try d.changes.ensureUnusedCapacity(a, 1);
        const cut = &d.changes.items[i];
        d.changes.appendAssumeCapacity(.{ .at = cut.at, .before = "", .after = cut.after, .modified = true });
        cut.after = .empty;
        d.revision += 1;
    }
    // After ctl clean the marks are gone, but the next mark still
    // covers the uncommitted prefix in the typing cache.
    fn recordPendingRun(w: *Window, h: *Host, start: usize, end: usize) !void {
        if (w.doc.changes.items.len != 0) return;
        try w.doc.changes.ensureUnusedCapacity(h.a, 1);
        w.recordChange(h, start, "", try h.a.dupe(u8, w.doc.body.items[start..end]), false, w.doc.dirty);
    }
    // Coalesce the current keyboard run in history, while publishing
    // each insertion or erase separately to 9P event readers and Zerox.
    fn typedReplace(w: *Window, h: *Host, where: Range, data: Str, extend: bool) !void {
        const d = w.doc;
        // texttype publishes the changed menu before the first typed
        // rune. Both records are visible to event readers in that order.
        if (data.len != 0 and where.start == where.end) {
            for (d.views.items) |view| {
                if (view.deleted or view.readers == 0) continue;
                view.menu_origin = 'K';
                try view.updateMenu(h, true);
            }
        }
        if (extend and d.revision != 0 and d.revision == d.changes.items.len and d.saved_revision != d.revision) {
            const c = &d.changes.items[d.revision - 1];
            if (!c.rename and c.after.items.len != 0 and c.at + c.after.items.len == where.end and
                (c.at <= where.start or data.len == 0))
            {
                // texttype first erases the cached suffix, then records
                // only the deletion that reached previously committed text.
                const start = @max(c.at, where.start);
                const retained = start - c.at;
                try c.after.ensureTotalCapacity(h.a, retained + data.len);
                try w.editFrom(h, .{ .start = start, .end = where.end }, data, 'K');
                c.after.shrinkRetainingCapacity(retained);
                c.after.appendSliceAssumeCapacity(data);
                if (c.after.items.len == 0 and c.before.len == 0) {
                    const removed = d.changes.pop().?;
                    removed.free(h.a);
                    d.revision -= 1;
                    d.dirty = removed.modified;
                    for (d.views.items) |view| view.dirty = view.put_revision != d.revision;
                }
                if (start > where.start) try w.replace(h, .{ .start = where.start, .end = start }, "");
                return;
            }
        }
        try w.replace(h, where, data);
    }
    fn replaceFrom(w: *Window, h: *Host, where: Range, data: Str, source: u8) !void {
        return w.replacePair(h, where, data, source, source, false);
    }
    fn replacePair(w: *Window, h: *Host, where: Range, data: Str, remove: u8, insert: u8, unmarked: bool) !void {
        if (where.start == where.end and data.len == 0) return;
        const old = try h.a.dupe(u8, w.doc.body.items[where.start..where.end]);
        errdefer h.a.free(old);
        const new = try h.a.dupe(u8, data);
        errdefer h.a.free(new);
        try w.doc.changes.ensureUnusedCapacity(h.a, 1);
        const was_modified = w.doc.dirty;
        const append = where.start == w.doc.body.items.len;
        try w.editPair(h, where, new, remove, insert, false);
        if (!unmarked) return w.recordChange(h, where.start, old, new, false, was_modified);

        // With nomark, fileinsert and filedelete add a delta to the
        // existing sequence even across Put. An append leaves the old
        // Redo offsets valid. Other edits can invalidate byte positions.
        if (!append) w.discardRedo(h.a);
        const d = w.doc;
        d.changes.insertAssumeCapacity(d.revision, .{
            .at = where.start,
            .before = old,
            .after = .fromOwnedSlice(new),
            .modified = was_modified,
            .continued = true,
            .edit_group = d.changes.items[d.revision - 1].edit_group,
        });
        // Move saved indices with their sequence, including any
        // saved version in the retained Redo records.
        if (d.saved_revision) |*n| n.* += @intFromBool(n.* >= d.revision);
        for (d.views.items) |view| {
            if (view.put_revision) |*n| n.* += @intFromBool(n.* >= d.revision);
        }
        d.revision += 1;
    }
    fn changeName(w: *Window, h: *Host, name: Str) !void {
        if (eq(name, w.tag.items[0..w.name_len])) return;
        const old = try h.a.dupe(u8, w.tag.items[0..w.name_len]);
        errdefer h.a.free(old);
        const new = try h.a.dupe(u8, name);
        errdefer h.a.free(new);
        try w.doc.changes.ensureUnusedCapacity(h.a, 1);
        const stamp = w.doc.stamp;
        try w.renameFrom(h.a, new, h);
        w.join_next = false;
        w.recordChange(h, 0, old, new, true, w.doc.dirty);
        w.doc.changes.items[w.doc.revision - 1].name_stamp = stamp;
    }
    fn discardRedo(w: *Window, a: Alloc) void {
        if (w.doc.saved_revision) |n| if (n > w.doc.revision) {
            w.doc.saved_revision = null;
            for (w.doc.views.items) |view| {
                if (view.put_revision == n) view.put_revision = null;
            }
        };
        while (w.doc.changes.items.len > w.doc.revision) w.doc.changes.pop().?.free(a);
    }
    fn markWithoutTag(w: *Window, h: *Host) !void {
        for (w.doc.views.items) |view| if (!view.deleted) try view.checkMenu(h);
        w.discardRedo(h.a);
        h.sequence_started = true;
        w.doc.pending_mark = .deferred;
    }
    fn recordChange(w: *Window, h: *Host, at: usize, old: Str, new: []u8, is_name: bool, was_modified: bool) void {
        h.sequence_started = true;
        w.discardRedo(h.a);
        w.doc.pending_mark = .none;
        const continued = w.join_next and w.doc.revision > 0 and w.doc.saved_revision != w.doc.revision;
        w.join_next = false;
        w.doc.changes.appendAssumeCapacity(.{ .at = at, .before = old, .after = Buffer.fromOwnedSlice(new), .continued = continued, .rename = is_name, .modified = was_modified });
        w.doc.revision += 1;
    }
    fn historyGroup(w: *Window, redo: bool) u64 {
        const doc = w.doc;
        if (if (redo) doc.revision == doc.changes.items.len else doc.revision == 0) return 0;
        return doc.changes.items[if (redo) doc.revision else doc.revision - 1].edit_group;
    }
    fn history(w: *Window, h: *Host, redo: bool) !void {
        if (!redo and w.doc.pending_mark != .none) {
            // fileundo stops at the prior sequence without consuming it.
            w.doc.pending_mark = .none;
            for (w.doc.views.items) |view| view.dirty = view.put_revision != w.doc.revision;
            return;
        }
        const group = w.historyGroup(redo);
        try w.historyOne(h, redo);
        if (group == 0) return;
        // As in exec.c, only follow documents whose next Undo (or Redo)
        // belongs to the same Edit. A later independent edit takes priority.
        for (h.windows.items) |peer| {
            if (peer.deleted or peer.doc == w.doc or peer.historyGroup(redo) != group) continue;
            try peer.historyOne(h, redo);
        }
    }
    // winundo copies the other windows' selections from their frames.
    // The frame starts with textsetselect's visible portion of each dot.
    fn clipHistoryPeers(w: *Window, h: *Host) !void {
        const v = h.editor orelse return;
        for (w.doc.views.items) |peer| {
            if (peer == w or peer.deleted or peer.column >= v.visible()) continue;
            var frame = try v.bodyFrame(peer, v.bodyArea(peer.column, peer));
            defer frame.deinit();
            const end = advance(w.doc.body.items, peer.origin, frame.count());
            peer.dot.start = std.math.clamp(peer.dot.start, peer.origin, end);
            peer.dot.end = std.math.clamp(peer.dot.end, peer.origin, end);
        }
    }
    fn historyOne(w: *Window, h: *Host, redo: bool) !void {
        w.join_next = false;
        if (if (redo) w.doc.revision == w.doc.changes.items.len else w.doc.revision == 0) return;
        try w.clipHistoryPeers(h);
        while (if (redo) w.doc.revision < w.doc.changes.items.len else w.doc.revision != 0) {
            const index = if (redo) w.doc.revision else w.doc.revision - 1;
            const c = w.doc.changes.items[index];
            const was_modified = w.doc.dirty;
            const from = if (redo) c.before else c.after.items;
            const to = if (redo) c.after.items else c.before;
            if (c.rename) {
                const previous_stamp = w.doc.stamp;
                try w.renameFrom(h.a, to, h);
                w.doc.stamp = c.name_stamp;
                w.doc.changes.items[index].name_stamp = previous_stamp;
            } else {
                try w.editPair(h, .{ .start = c.at, .end = c.at + from.len }, to, h.event_origin, h.event_origin, true);
                w.dot = .{ .start = c.at, .end = c.at + to.len };
            }
            w.doc.revision = if (redo) w.doc.revision + 1 else w.doc.revision - 1;
            // fileundo restores File.mod. winundo independently
            // compares each view's putseq with the restored sequence.
            w.doc.changes.items[index].modified = was_modified;
            w.doc.dirty = c.modified;
            for (w.doc.views.items) |view| view.dirty = view.put_revision != w.doc.revision;
            if (if (redo) w.doc.revision == w.doc.changes.items.len or !w.doc.changes.items[w.doc.revision].continued else !c.continued) break;
        }
        try w.clipHistoryPeers(h);
    }
    fn clearFont(w: *Window, a: Alloc) void {
        if (w.custom) |custom| {
            custom.face.deinit();
            a.destroy(custom);
            w.custom = null;
        }
    }
    fn fontName(w: *Window, h: *Host) Str {
        return if (w.custom) |custom| custom.name else h.fonts[@intFromBool(w.fixed)];
    }
    fn tabWidth(w: *Window, h: *Host) i32 {
        const base = if (w.custom) |custom| custom.tab else h.tabs[@intFromBool(w.fixed)];
        const width = w.tabstop orelse if (w.isdir) @min(3, if (h.tabstop == 0) @as(u16, 4) else h.tabstop) else return base;
        return @max(1, @divTrunc(base, @as(i32, if (h.tabstop == 0) 4 else h.tabstop))) *| @as(i32, width);
    }
    fn setFont(w: *Window, h: *Host, request: Str) !void {
        if (request.len == 0 or std.mem.indexOfAny(u8, request, "\x00\r\n") != null) return error.BadFont;
        const fix = std.mem.startsWith(u8, request, "fix ");
        const variable = std.mem.startsWith(u8, request, "var ");
        const font_path = if (fix or variable) request[4..] else if (eq(request, "fix") or eq(request, "var")) h.defaultFont(eq(request, "fix")) else request;
        try w.setFontPath(h, font_path, !variable);
        w.fontRedraw(h);
    }
    // fontx calls winresize even when reselecting the current face.
    // textfill commits pending input but leaves the Escape anchor intact.
    fn fontRedraw(w: *Window, h: *Host) void {
        w.keep_tag_height = false;
        if (h.editor) |view| view.commitTyping(w, h.event_origin);
    }
    fn setFontPath(w: *Window, h: *Host, font_path: Str, fixed: bool) !void {
        if (font_path.len == 0 or std.mem.indexOfAny(u8, font_path, "\x00\r\n") != null) return error.BadFont;
        if (eq(font_path, h.fonts[0]) or eq(font_path, h.fonts[1])) {
            w.fixed = eq(font_path, h.fonts[1]);
            w.clearFont(h.a);
            return;
        }
        if (eq(font_path, w.fontName(h))) return;
        // Resolve and measure before changing the current face. Keep a
        // stable address for the font arena and its lazily loaded subfonts.
        const custom = try h.a.create(CustomFont);
        errdefer h.a.destroy(custom);
        custom.face = try Font.openDpiAt(h.io, h.a, h.root, font_path, h.high_dpi);
        errdefer custom.face.deinit();
        if (custom.face.height > 290) return error.FontTooLarge;
        custom.tab = try h.measureTab(&custom.face);
        custom.name = try custom.face.arena.allocator().dupe(u8, font_path);
        w.clearFont(h.a);
        w.custom = custom;
        w.fixed = fixed;
    }
    fn fontCommand(w: *Window, h: *Host, args: Str, chord: ?Str) !void {
        // Explicit "fix file" and "var file" forms also change the
        // defaults for later commands and windows. Existing faces stay put.
        var flag: ?bool = null;
        var file: ?Str = null;
        var fields = std.mem.tokenizeAny(u8, args, " \t\r\n");
        while (fields.next()) |item| {
            if (eq(item, "fix") or eq(item, "var")) flag = eq(item, "fix") else file = item;
        }
        // fontx tokenizes the inline command, then takes the whole
        // chord as a single flag or file name, including any spaces.
        if (chord) |item| {
            if (eq(item, "fix") or eq(item, "var")) flag = eq(item, "fix") else file = item;
        }
        const fix = flag orelse (file != null or eq(w.fontName(h), h.defaultFont(false)));
        const request = file orelse h.defaultFont(fix);
        const saved = if (flag != null and file != null) try h.a.dupe(u8, request) else null;
        w.setFontPath(h, request, fix) catch |err| {
            if (saved) |name| h.a.free(name);
            var buf: [256]u8 = undefined;
            try h.warn("can't open font file {s}: {s}\n", .{ request, Host.reason(@errorName(err), &buf) });
            return;
        };
        w.fontRedraw(h);
        if (saved) |name| {
            const i = @intFromBool(fix);
            if (h.body_defaults[i]) |old| h.a.free(old);
            h.body_defaults[i] = name;
        }
    }
    fn clearDump(w: *Window, a: Alloc) void {
        if (w.dump_command) |text| a.free(text);
        if (w.dump_dir) |dir| a.free(dir);
        w.dump_command = null;
        w.dump_dir = null;
    }
    fn detach(w: *Window, a: Alloc) void {
        const doc = w.doc;
        if (doc.current == w) doc.current = null;
        const index = std.mem.findScalar(*Window, doc.views.items, w).?;
        _ = doc.views.swapRemove(index);
        if (doc.views.items.len != 0) return;
        w.resetHistory(a);
        doc.changes.deinit(a);
        doc.body.deinit(a);
        doc.views.deinit(a);
        a.destroy(doc);
    }
    fn otherView(w: *Window) bool {
        for (w.doc.views.items) |peer| if (peer != w and !peer.deleted) return true;
        return false;
    }
    fn share(w: *Window, a: Alloc, source: *Window) !void {
        try source.doc.views.ensureUnusedCapacity(a, 1);
        w.detach(a);
        w.doc = source.doc;
        w.dirty = source.dirty;
        w.doc.views.appendAssumeCapacity(w);
        w.doc.current = w;
    }
    fn copyIncludes(w: *Window, a: Alloc, source: *Window) !void {
        try w.includes.ensureUnusedCapacity(a, source.includes.items.len);
        for (source.includes.items) |dir| w.includes.appendAssumeCapacity(try a.dupe(u8, dir));
    }
    fn addInclude(w: *Window, h: *Host, dir: Str) !void {
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        const name = w.tag.items[0..w.name_len];
        const parent = if (w.isdir) name else std.fs.path.dirname(name) orelse cwd;
        for ([_]Str{ cwd, parent }, 0..) |base, i| {
            const full = try std.fs.path.resolve(h.a, &.{ cwd, base, dir });
            const info = Io.Dir.cwd().statFile(h.io, full, .{}) catch |err| {
                h.a.free(full);
                if (i == 0 and err == error.FileNotFound and !std.fs.path.isAbsolute(dir)) continue;
                return err;
            };
            errdefer h.a.free(full);
            if (info.kind != .directory) return error.NotDir;
            // winaddincl retains the spelling of a path found in Acme's cwd.
            try w.includes.ensureUnusedCapacity(h.a, 1);
            if (i == 0) {
                w.includes.appendAssumeCapacity(try h.a.dupe(u8, dir));
                h.a.free(full);
            } else w.includes.appendAssumeCapacity(full);
            return;
        }
    }
    fn deinit(w: *Window, a: Alloc) void {
        if (w.dir_names) |names| a.free(names);
        for (w.includes.items) |dir| a.free(dir);
        w.endFilter(a);
        w.includes.deinit(a);
        w.clearDump(a);
        w.clearFont(a);
        w.detach(a);
        w.tag.deinit(a);
        w.events.deinit(a);
        w.delegated.deinit(a);
        a.free(w.number);
        a.destroy(w);
    }
    fn beginFilter(w: *Window) !void {
        if (w.edit_output != null) return error.FilterInProgress;
        w.edit_serial +%= 1;
        w.edit_output = .empty;
        w.edit_busy = false;
    }
    fn endFilter(w: *Window, a: Alloc) void {
        if (w.edit_output) |*buf| buf.deinit(a);
        w.edit_output = null;
        w.edit_busy = false;
    }

    fn tagPosition(pos: usize, lo: usize, hi: usize, len: usize) usize {
        // textdelete collapses positions through hi onto lo. textinsert
        // shifts only those strictly beyond the insertion point.
        if (pos <= lo) return pos;
        return if (pos <= hi) lo else pos - hi + lo + len;
    }
    fn moveTagPositions(w: *Window, lo: usize, hi: usize, len: usize) void {
        for ([_]*usize{ &w.tag_origin, &w.tag_last_input }) |pos| {
            pos.* = tagPosition(pos.*, lo, hi, len);
        }
    }
    fn rewriteTag(w: *Window, h: ?*Host, lo: usize, hi: usize, len: usize, menu: bool) void {
        w.moveTagPositions(lo, hi, len);
        // winsettag1 explicitly preserves a selection starting just
        // after the bar, even if textdelete moved it to the common prefix.
        const suffix = menu and w.tag_dot.start >= hi;
        for ([_]*usize{ &w.tag_dot.start, &w.tag_dot.end }) |pos| {
            pos.* = if (suffix) pos.* - hi + lo + len else tagPosition(pos.*, lo, hi, len);
        }
        const v = (h orelse return).editor orelse return;
        if (v.focus != w.id or !v.tagging or v.header != null or v.prompt != .none) return;
        for ([_]*usize{ &v.cursor, &v.tag_anchor }) |pos| {
            pos.* = if (suffix and pos.* >= hi) pos.* - hi + lo + len else tagPosition(pos.*, lo, hi, len);
        }
    }
    fn rename(w: *Window, a: Alloc, name: Str) !void {
        return w.renameFrom(a, name, null);
    }
    fn renameFrom(w: *Window, a: Alloc, name: Str, h: ?*Host) !void {
        if (std.mem.indexOfAny(u8, name, "\x00\r\n") != null) return error.BadName;
        const changed = !eq(w.tag.items[0..w.name_len], name);
        if (w.tag.items.len == 0) try w.tag.appendSlice(a, View.file_text);
        if (!changed) return;
        for (w.doc.views.items) |view| {
            if (view.deleted) continue;
            try view.tag.ensureTotalCapacity(a, view.tag.items.len - view.name_len + name.len);
            if (h != null and view.readers != 0) try view.events.ensureUnusedCapacity(a, 194 + @min(1024, name.len));
        }
        for (w.doc.views.items) |view| {
            if (view.deleted) continue;
            if (h) |host| {
                try view.tagEvents(host, 0, view.name_len, name, host.event_origin);
                view.menu_origin = host.event_origin;
            }
            view.tag.replaceRangeAssumeCapacity(0, view.name_len, name);
            view.rewriteTag(h, 0, view.name_len, name.len, false);
            view.name_len = name.len;
        }
        w.doc.stamp = null;
        w.doc.generation +%= 1;
    }
    // Drawing and 9P reads should not publish a deferred filemark.
    fn checkMenu(w: *Window, h: *Host) !void {
        // textcommit after clean does not itself call winsettag.
        if (w.keep_typing_menu and w.doc.dirty and w.doc.revision == 0 and w.doc.pending_mark == .none) return;
        if (w.doc.pending_mark != .deferred) try w.syncMenu(h);
    }
    // Match winsettag1. Invalidate the generated words when a keyboard
    // edit touches them. Keep the user's command suffix after the bar.
    fn syncMenu(w: *Window, h: *Host) !void {
        w.keep_typing_menu = false;
        if (w.doc.pending_mark == .deferred) w.doc.pending_mark = .unsaved;
        const cached = if (h.editor) |v| v.hasTyping(w) else false;
        return w.updateMenu(h, cached);
    }
    fn updateMenu(w: *Window, h: *Host, cached: bool) !void {
        const a = h.a;
        const menu_enabled = w.file_menu and !w.isdir and !std.mem.endsWith(u8, w.tag.items[0..w.name_len], "+Errors");
        const undo = menu_enabled and (cached or w.doc.revision > 0);
        const redo = menu_enabled and w.doc.revision < w.doc.changes.items.len;
        const changed = switch (w.doc.pending_mark) {
            .none => w.put_revision != w.doc.revision,
            .deferred, .unsaved => true,
            .saved => w.put_revision != null,
        };
        const put = menu_enabled and w.name_len > 0 and (cached or changed);
        const state: u4 = @as(u4, @intFromBool(undo)) | (@as(u4, @intFromBool(redo)) << 1) |
            (@as(u4, @intFromBool(put)) << 2) | (@as(u4, @intFromBool(w.isdir)) << 3);
        if (w.menu_state == state) return;
        var buf: [64]u8 = undefined;
        const missing_bar = std.mem.findScalar(u8, w.tag.items[w.name_len..], '|') == null;
        const menu = try std.fmt.bufPrint(&buf, " Del Snarf{s}{s}{s}{s} |{s}", .{
            if (undo) @as(Str, " Undo") else "",
            if (redo) @as(Str, " Redo") else "",
            if (put) @as(Str, " Put") else "",
            if (w.isdir) @as(Str, " Get") else "",
            if (missing_bar and w.doc.revision == 0) @as(Str, " Look ") else "",
        });
        const old = w.bar();
        // winsettag1 rewrites only the changed tail up to and including
        // the bar. Never send the unchanged suffix as a second insertion.
        const previous_menu = w.tag.items[w.name_len..old];
        const common = std.mem.indexOfDiff(u8, previous_menu, menu) orelse menu.len;
        try w.tag.ensureTotalCapacity(a, w.tag.items.len - previous_menu.len + menu.len);
        try w.tagEvents(h, w.name_len + common, old, menu[common..], w.menu_origin);
        w.tag.replaceRangeAssumeCapacity(w.name_len, old - w.name_len, menu);
        if (common != menu.len or old != w.name_len + menu.len) {
            w.rewriteTag(h, w.name_len + common, old, menu.len - common, !missing_bar);
            w.keep_tag_height = false;
        }
        w.menu_state = state;
    }
    fn bar(w: *Window) usize {
        const commands = w.tag.items[w.name_len..];
        return if (std.mem.findScalar(u8, commands, '|')) |i| w.name_len + i + 1 else w.tag.items.len;
    }
    fn path(w: *Window) !Str {
        if (w.name_len == 0 or w.isdir) return error.NoFile;
        return w.tag.items[0..w.name_len];
    }
    fn thumb(w: *Window, visible: usize, pixels: usize) Range {
        const text = w.doc.body.items;
        if (text.len == 0 or pixels <= 2) return .{ .start = 0, .end = pixels };
        // Count the changed prefix only when scrolling. Rescanning a
        // multi-megabyte body on each mouse-motion event stalls painting.
        if (w.scroll_counts == null or w.scroll_counts.?.generation != w.doc.generation or w.scroll_counts.?.len != text.len) {
            w.scroll_counts = .{ .generation = w.doc.generation, .len = text.len, .origin = 0, .first = 0, .total = runes(text) };
        }
        const counts = &w.scroll_counts.?;
        if (w.origin > counts.origin) {
            counts.first += runes(text[counts.origin..w.origin]);
        } else if (w.origin < counts.origin) {
            counts.first -= runes(text[w.origin..counts.origin]);
        }
        counts.origin = w.origin;
        const shift: u6 = if (counts.total > 1024 * 1024) 10 else 0;
        const first = @as(u64, counts.first) >> shift;
        const last = @as(u64, @min(counts.total, counts.first + visible)) >> shift;
        const total = @as(u64, counts.total) >> shift;
        const lo: usize = @intCast(pixels * first / total);
        const hi: usize = @intCast(pixels - pixels * (total - last) / total);
        return .{ .start = @min(lo, pixels - 2), .end = @min(pixels, @max(lo + 2, hi)) };
    }
    fn getDirectory(w: *Window, h: *Host) !void {
        if (h.selfMount(w.tag.items[0..w.name_len])) return error.SelfMount;
        var dir = try Io.Dir.cwd().openDir(h.io, w.tag.items[0..w.name_len], .{ .iterate = true });
        defer dir.close(h.io);
        var arena = std.heap.ArenaAllocator.init(h.a);
        defer arena.deinit();
        const a = arena.allocator();
        var names: std.ArrayList(Str) = .empty;
        var it = dir.iterate();
        while (try it.next(h.io)) |entry| {
            const suffix: Str = if (entry.kind == .directory) "/" else "";
            try names.append(a, try std.mem.concat(a, u8, &.{ entry.name, suffix, "\n" }));
        }
        std.mem.sort(Str, names.items, {}, struct {
            fn less(_: void, l: Str, r: Str) bool {
                return std.mem.lessThan(u8, l, r);
            }
        }.less);
        var listing: Buffer = .empty;
        errdefer listing.deinit(h.a);
        for (names.items) |name| try listing.appendSlice(h.a, name);
        const original = try h.a.dupe(u8, listing.items);
        if (w.dir_names) |previous_names| h.a.free(previous_names);
        w.dir_names = original;
        w.dir_layout = null;
        w.doc.setDirty(false);
        w.resetHistory(h.a);
        w.doc.body.deinit(h.a);
        w.doc.generation +%= 1;
        w.doc.body = listing;
        w.doc.stamp = null;
        w.doc.resetViews();
    }
    fn columnate(w: *Window, h: *Host, font: *Font, width: i32) !void {
        const names = w.dir_names orelse return;
        if (!w.isdir or w.doc.dirty or w.doc.changes.items.len != 0) return;
        const tab = @max(1, w.tabWidth(h));
        if (w.dir_layout) |last| {
            if (last.width == width and last.tab == tab and last.font == font) return;
        }
        // Keep the sorted snapshot from Get. Resizing rearranges the
        // displayed entries without reading the directory again.
        const mint = @max(1, try font.runeWidth('0'));
        const Entry = struct { name: Str, width: i32 };
        var entries: std.ArrayList(Entry) = .empty;
        defer entries.deinit(h.a);
        var iter = std.mem.tokenizeScalar(u8, names, '\n');
        var widest: i32 = 1;
        while (iter.next()) |name| {
            const pixels = try font.stringWidth(name);
            try entries.append(h.a, .{ .name = name, .width = pixels });
            var aligned = pixels;
            const rem = @mod(aligned, tab);
            if (rem == 0 or tab - rem < mint) aligned += mint;
            if (@mod(aligned, tab) != 0) aligned += tab - @mod(aligned, tab);
            widest = @max(widest, aligned);
        }
        const columns: usize = @intCast(@max(1, @divTrunc(width, widest)));
        const rows = (entries.items.len + columns - 1) / columns;
        var out: Buffer = .empty;
        errdefer out.deinit(h.a);
        for (0..rows) |row| {
            var j = row;
            while (j < entries.items.len) : (j += rows) {
                const entry = entries.items[j];
                try out.appendSlice(h.a, entry.name);
                if (j + rows >= entries.items.len) break;
                var x = entry.width;
                if (tab - @mod(x, tab) < mint) {
                    try out.append(h.a, '\t');
                    x += mint;
                }
                while (true) {
                    try out.append(h.a, '\t');
                    x += tab - @mod(x, tab);
                    if (x >= widest) break;
                }
            }
            try out.append(h.a, '\n');
        }
        w.doc.body.deinit(h.a);
        w.doc.body = out;
        w.doc.generation +%= 1;
        w.doc.resetViews();
        w.dir_layout = .{ .width = width, .tab = tab, .font = font };
    }
    fn scratch(w: *Window) bool {
        const name = w.tag.items[0..w.name_len];
        return (eq(std.fs.path.basename(name), "guide") and std.fs.path.dirname(name) != null) or std.mem.endsWith(u8, name, "+Errors");
    }
    fn modified(w: *Window) bool {
        return w.doc.dirty and !w.isdir and !w.scratch();
    }
    // Acme warns once per edit in +Errors. Acknowledging a warning does
    // not save the file or extinguish the modified square and Put command.
    fn canDiscard(w: *Window, h: *Host) !bool {
        if (!w.dirty or w.isdir or w.scratch()) return true;
        if (w.name_len == 0 and runes(w.doc.body.items) < 100) return true;
        const name = if (w.name_len == 0) "unnamed file" else w.tag.items[0..w.name_len];
        const message = try std.fmt.allocPrint(h.a, "{s} modified\n", .{name});
        defer h.a.free(message);
        try h.output(0, message);
        w.dirty = false;
        return false;
    }
    // Keep per-view positions by line and rune. A selection's second
    // endpoint is measured from its first, as in Acme's nlcounttopos.
    fn remap(old: Str, text: Str, from: usize) usize {
        var pos = from;
        var tail = old;
        while (std.mem.findScalar(u8, tail, '\n')) |end| {
            const next = std.mem.findScalar(u8, text[pos..], '\n') orelse return text.len;
            pos += next + 1;
            tail = tail[end + 1 ..];
        }
        const end = pos + (std.mem.findScalar(u8, text[pos..], '\n') orelse text.len - pos);
        return advance(text[0..end], pos, runes(tail));
    }

    fn getFile(w: *Window, h: *Host) !void {
        if (w.isdir) return w.getDirectory(h);
        return w.getPath(h, try w.path());
    }

    // Command arguments have been resolved to absolute paths. A relative
    // tag for the same file must still get the usual Put confirmation.
    fn sameFileName(w: *Window, h: *Host, name: Str) !bool {
        const tag = w.tag.items[0..w.name_len];
        if (eq(name, tag)) return true;
        if (tag.len == 0 or !std.fs.path.isAbsolute(name)) return false;
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        const full = try std.fs.path.resolve(h.a, &.{ cwd, tag });
        defer h.a.free(full);
        if (@import("builtin").os.tag == .windows) return std.os.windows.eqlIgnoreCaseWtf8(name, full);
        return eq(name, full);
    }

    fn failedGet(w: *Window, h: *Host, name: Str, err: anyerror) !void {
        if (!w.isdir and err == error.FileNotFound) {
            // Get resets the shared text even for a missing file.
            // Retain the previous bytes as one recoverable change.
            const same = try w.sameFileName(h, name);
            const had_text = w.doc.body.items.len != 0;
            try w.replace(h, .{ .start = 0, .end = w.doc.body.items.len }, "");
            // Undo recovers a missing file as unsaved text.
            if (same and had_text) w.doc.changes.items[w.doc.revision - 1].modified = true;
            // The deletion already reset dot and origin. Like a
            // successful Get, leave each 9P address at its rune offset.
            for (w.doc.views.items) |peer| {
                if (peer.deleted) continue;
                peer.tag_dot = .{ .start = peer.tag.items.len, .end = peer.tag.items.len };
            }
            w.doc.setDirty(!same);
            if (same) {
                w.doc.stamp = null;
                w.doc.saveRevision();
            }
            h.logWindow(w, "get");
        }
        try h.fileWarning(false, name, err);
    }

    fn getPath(w: *Window, h: *Host, name: Str) !void {
        if (w.doc.body.items.len != 0 and !try w.canDiscard(h)) return error.Dirty;
        const same = try w.sameFileName(h, name);
        const file = readText(h, name) catch |err| {
            if (err == error.IsDir and w.otherView()) return error.SharedDirectory;
            return err;
        };
        const contents = file.text;
        w.doc.setDirty(!same);
        w.resetHistory(h.a);
        const old = w.doc.body.items;
        for (w.doc.views.items) |peer| {
            // Closed views stay allocated for outstanding fids. Their
            // positions no longer follow edits to the shared document.
            if (peer.deleted) continue;
            if (same) {
                const start = remap(old[0..peer.dot.start], contents, 0);
                const end = remap(old[peer.dot.start..peer.dot.end], contents, start);
                peer.dot = .{ .start = start, .end = end };
                peer.origin = remap(old[0..peer.origin], contents, 0);
            } else {
                peer.dot = zero;
                peer.origin = 0;
            }
            // The 9P address and limit belong to the window. Unlike
            // dot and origin, they stay at their absolute rune offsets.
            peer.preserveAddress(0);
            peer.last_input = 0;
            peer.join_next = false;
            peer.tag_dot = .{ .start = peer.tag.items.len, .end = peer.tag.items.len };
        }
        if (same) w.doc.stamp = file.state;
        w.doc.body.deinit(h.a);
        w.doc.generation +%= 1;
        w.doc.body = .fromOwnedSlice(contents);
        // Preserve line endings and byte offsets for the 9P interface.
    }

    const FileText = struct { text: []u8, state: DiskState, converted: bool = false };
    fn readText(h: *Host, name: Str) !FileText {
        if (h.selfMount(name)) return error.SelfMount;
        const info = try Io.Dir.cwd().statFile(h.io, name, .{});
        if (info.kind == .directory) return error.IsDir;
        const before = Stamp{ .inode = info.inode, .mtime = info.mtime.nanoseconds, .size = info.size };
        const raw = try Io.Dir.cwd().readFileAlloc(h.io, name, h.a, .unlimited);
        errdefer h.a.free(raw);
        if (!std.meta.eql(before, Stamp.get(h.io, name) orelse return error.FileChanged)) return error.FileChanged;
        const state = DiskState.init(before, raw);
        const nul = std.mem.findScalar(u8, raw, 0) != null;
        if (!nul and std.unicode.utf8ValidateSlice(raw)) return .{ .text = raw, .state = state };
        var out: Buffer = .empty;
        defer out.deinit(h.a);
        var rest: Str = raw;
        while (@import("utf.zig").decode(rest)) |r| {
            if (r.value != 0) {
                if ((r.value == 0xfffd and r.width == 1) or (r.value >= 0xd800 and r.value <= 0xdfff))
                    try out.appendSlice(h.a, "\u{fffd}")
                else
                    try out.appendSlice(h.a, rest[0..r.width]);
            }
            rest = rest[r.width..];
        }
        if (nul) try h.warn("{s}: NUL bytes elided\n", .{name});
        const text = try out.toOwnedSlice(h.a);
        h.a.free(raw);
        return .{ .text = text, .state = state, .converted = true };
    }

    fn putFile(w: *Window, h: *Host) !void {
        return w.saveFile(h, try w.path(), false);
    }
    fn trimSpaces(w: *Window, h: *Host) !void {
        // Delete backwards to keep earlier offsets valid. One Undo restores
        // all the whitespace removed by this Put, including at EOF.
        var pos = w.doc.body.items.len;
        var first = true;
        while (true) {
            const body = w.doc.body.items;
            const end = if (pos < body.len and pos > 0 and body[pos - 1] == '\r') pos - 1 else pos;
            const start = std.mem.trimEnd(u8, body[0..end], " \t").len;
            if (start < end) {
                w.join_next = !first;
                defer w.join_next = false;
                try w.replaceFrom(h, .{ .start = start, .end = end }, "", h.event_origin);
                first = false;
            }
            pos = std.mem.findScalarLast(u8, w.doc.body.items[0..start], '\n') orelse break;
        }
    }
    fn checkPut(w: *Window, h: *Host, name: Str, now: Stamp) !void {
        const prev = w.doc.stamp;
        if (prev) |old| {
            if (std.meta.eql(old.stamp, now) or old.sameContents(h, name, now)) return;
        }
        // A refusal acknowledges this version only. Keep the contents of
        // the last read or save in case the original file is restored.
        const contents = if (prev) |old| old.contents else null;
        w.doc.stamp = .{ .stamp = now, .contents = contents };
        if (contents == null) {
            try h.warn("{s} not written; file already exists\n", .{name});
            return error.PathAlreadyExists;
        }
        try h.warn("{s} modified since last read\n", .{name});
        return error.FileChanged;
    }
    fn saveFile(w: *Window, h: *Host, name: Str, automatic: bool) !void {
        if (h.selfMount(name)) return error.SelfMount;
        const same = try w.sameFileName(h, name);
        const disk = Stamp.get(h.io, name);
        if (disk == null and automatic) {
            try h.warn("no auto-Put of {s}: No such file or directory\n", .{name});
            return;
        }
        if (h.editor) |v| v.commitTyping(w, h.event_origin);
        if (w.indent orelse h.autoindent) try w.trimSpaces(h);
        defer h.logWindow(w, "put");
        if (same) if (disk) |now| try w.checkPut(h, name, now);
        const saved = try Stamp.save(h.io, name, disk, w.doc.body.items);
        if (same) {
            w.doc.stamp = .init(saved, w.doc.body.items);
            w.doc.setDirty(false);
            w.doc.saveRevision();
        }
    }
    fn ctl(w: *Window, h: *Host, out: *Io.Writer, verbose: bool) !void {
        try w.checkMenu(h);
        try out.print("{d:>11} {d:>11} {d:>11} {d:>11} {d:>11} ", .{ w.id, runes(w.tag.items), runes(w.doc.body.items), @intFromBool(w.isdir), @intFromBool(w.dirty) });
        if (!verbose) return;
        const width: u32 = @intCast(@max(0, w.frame_width orelse @as(i32, @intCast(h.size.w))));
        try out.print("{d:>11} ", .{width});
        const font = w.fontName(h);
        // Plan 9 %q quotes whitespace and doubles embedded apostrophes.
        for (font) |c| {
            if (c <= ' ' or c == '\'') {
                try @import("flags.zig").quote(out, font);
                break;
            }
        } else if (font.len == 0) try out.writeAll("''") else try out.writeAll(font);
        try out.print(" {d:>11} {d:>11} {d:>11} ", .{ @as(u32, @intCast(w.tabWidth(h))), @intFromBool(w.doc.pending_mark != .none or w.doc.revision != 0), @intFromBool(w.doc.revision < w.doc.changes.items.len) });
    }
    // xfidctlwrite's settag calls winsettag for every view of the file.
    fn syncControlMenus(w: *Window, h: *Host) !void {
        for (w.doc.views.items) |view| {
            if (view.deleted) continue;
            view.menu_origin = 'F';
            try view.syncMenu(h);
        }
    }
    fn control(w: *Window, h: *Host, bytes: Str) !void {
        const prior = h.event_origin;
        h.event_origin = 'F';
        defer h.event_origin = prior;
        var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (eq(line, "show")) {
                // xfidctlwrite shows the current dot before processing
                // further commands, which may move dot again.
                if (h.editor) |v| {
                    if (w.column < v.ncol) {
                        try v.showWindow(w);
                        w.show_pending = false;
                        continue;
                    }
                }
                w.show_pending = true;
                continue;
            }
            if (eq(line, "get")) {
                try w.getFile(h);
                h.logWindow(w, "get");
            } else if (eq(line, "put")) {
                try w.putFile(h);
            } else if (eq(line, "clean") or eq(line, "dirty")) {
                w.dirty = eq(line, "dirty");
                w.doc.dirty = w.dirty;
                if (!w.doc.dirty) {
                    w.resetHistory(h.a);
                    // QWctl clean clears eq0, leaving ncache intact.
                    if (h.editor) |v| if (v.typed) |*t| {
                        if (!t.tag and t.id == w.id) t.anchor = t.caret;
                    };
                }
                try w.syncControlMenus(h);
            } else if (eq(line, "cleartag")) {
                const end = w.bar();
                try w.tagEvents(h, end, w.tag.items.len, "", 'F');
                w.rewriteTag(h, end, w.tag.items.len, 0, false);
                w.tag.shrinkRetainingCapacity(end);
                w.keep_tag_height = true;
                if (w.doc.pending_mark == .deferred) try w.syncMenu(h);
            } else if (eq(line, "menu") or eq(line, "nomenu")) {
                w.file_menu = eq(line, "menu");
                w.menu_origin = 'F';
                w.menu_state = null;
                try w.syncMenu(h);
            } else if (std.mem.startsWith(u8, line, "font ")) {
                try w.setFont(h, line[5..]);
            } else if (std.mem.startsWith(u8, line, "dump ") or std.mem.startsWith(u8, line, "dumpdir ")) {
                const directory = line[4] == 'd';
                const text = line[if (directory) @as(usize, 8) else 5..];
                if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null) return error.BadControl;
                const field = if (directory) &w.dump_dir else &w.dump_command;
                // xfidctlwrite converts the complete argument to runes
                // and back, preserving carriage returns within the line.
                var out = Io.Writer.Allocating.init(h.a);
                defer out.deinit();
                var rest = text;
                while (@import("utf.zig").decode(rest)) |r| {
                    try @import("utf.zig").write(&out.writer, r.value);
                    rest = rest[r.width..];
                }
                const copy = try out.toOwnedSlice();
                if (field.*) |old| h.a.free(old);
                field.* = copy;
            } else if (eq(line, "dot=addr")) {
                const anchor = if (h.editor) |v| v.commitForWrite(w) else null;
                w.dot = w.address();
                if (anchor) |q| h.editor.?.restoreAnchor(w, q);
                try w.syncControlMenus(h);
            } else if (eq(line, "limit=addr")) {
                if (h.editor) |v| v.commitTyping(w, 'F');
                w.search_limit = runes(w.doc.body.items[0..w.address().end]);
            } else if (eq(line, "addr=dot")) {
                w.setAddress(w.dot);
            } else if (eq(line, "delete") or eq(line, "del")) {
                if (eq(line, "del") and !w.otherView() and !try w.canDiscard(h)) return error.Dirty;
                h.logWindow(w, "del");
                w.deleted = true;
                w.clearDump(h.a);
                w.clearFont(h.a);
                if (!w.otherView()) {
                    w.resetHistory(h.a);
                    w.doc.body.clearAndFree(h.a);
                }
                w.endFilter(h.a);
                w.tag.clearAndFree(h.a);
                w.events.clearAndFree(h.a);
                w.delegated.clearAndFree(h.a);
                h.ready.broadcast(h.io);
                return;
            } else if (eq(line, "nomark")) {
                w.nomark = true;
            } else if (eq(line, "mark")) {
                h.sequence_started = true;
                w.discardRedo(h.a);
                if (h.editor != null and h.editor.?.hasTyping(w)) {
                    // fileinsert will record the pending keyboard run
                    // under this mark when textcommit flushes the cache.
                    const typed = h.editor.?.typed.?;
                    try w.markTyping(h.a);
                    try w.recordPendingRun(h, typed.cache_start, typed.caret);
                    w.doc.pending_mark = .none;
                } else w.doc.pending_mark = .unsaved;
                try w.syncControlMenus(h);
            } else if (std.mem.startsWith(u8, line, "name ")) {
                // xfidctlwrite marks before winsetname compares names.
                // An unchanged name clears Redo but skips winsettag.
                if (eq(w.tag.items[0..w.name_len], line[5..])) try w.markWithoutTag(h) else try w.changeName(h, line[5..]);
            } else return error.BadControl;
        }
    }
    fn notify(w: *Window, h: *Host, source: u8, op: u8, start: usize, end: usize, data: Str) !void {
        try w.record(h, source, op, start, end, 0, data);
    }
    fn record(w: *Window, h: *Host, source: u8, op: u8, start: usize, end: usize, flags: u8, data: Str) !void {
        if (w.readers == 0) return;
        const text = if (runes(data) > 256) "" else data;
        var head: [96]u8 = undefined;
        try w.events.appendSlice(h.a, try std.fmt.bufPrint(&head, "{c}{c}{d} {d} {d} {d} ", .{ source, op, start, end, flags, runes(text) }));
        try w.events.appendSlice(h.a, text);
        try w.events.append(h.a, '\n');
        h.ready.broadcast(h.io);
    }
    fn tagEvents(w: *Window, h: *Host, lo: usize, hi: usize, insert: Str, source: u8) !void {
        if (w.readers == 0 or (lo == hi and insert.len == 0)) return;
        try w.events.ensureUnusedCapacity(h.a, 194 + @min(1024, insert.len));
        const q0 = runes(w.tag.items[0..lo]);
        if (hi != lo) try w.notify(h, source, 'd', q0, q0 + runes(w.tag.items[lo..hi]), "");
        if (insert.len != 0) try w.notify(h, source, 'i', q0, q0 + runes(insert), insert);
    }
    fn replaceTagSelection(w: *Window, h: *Host, lo: usize, hi: usize, insert: Str) !usize {
        const menu_edit = lo < w.bar() and (hi > w.name_len or lo > w.name_len);
        try w.changeTag(h, lo, hi, insert, h.event_origin);
        if (menu_edit) w.menu_state = null;
        const caret = lo + insert.len;
        const suffix = !menu_edit and lo >= w.bar();
        w.tag_dot = .{ .start = caret, .end = caret };
        try w.syncMenu(h);
        return if (suffix) w.tag_dot.end else caret;
    }
    fn changeTag(w: *Window, h: *Host, lo: usize, hi: usize, insert: Str, source: u8) !void {
        if (lo == hi and insert.len == 0) return;
        const queued = w.events.items.len;
        errdefer w.events.shrinkRetainingCapacity(queued);
        try w.tagEvents(h, lo, hi, insert, source);
        w.menu_origin = source;
        // Keyboard edits may include the name and the generated menu. Keep
        // the filename boundary independent of spaces in native paths.
        const editing_name = (source == 'K' or source == 'M') and (lo < w.name_len or (lo == hi and lo == w.name_len));
        const updated_len = if (editing_name) w.name_len - (@min(w.name_len, hi) - lo) + insert.len else w.name_len;
        // Group keystrokes in a single inline rename. A save, another
        // view's edit or a new click starts a separate undo record.
        const join = editing_name and w.typing_name == w.doc.generation and
            w.doc.revision != 0 and w.doc.revision == w.doc.changes.items.len and
            w.doc.saved_revision != w.doc.revision and w.doc.changes.items[w.doc.revision - 1].rename;
        const old = if (editing_name and !join) try h.a.dupe(u8, w.tag.items[0..w.name_len]) else null;
        errdefer if (old) |bytes| h.a.free(bytes);
        const replacement = if (editing_name) try h.a.alloc(u8, updated_len) else null;
        errdefer if (replacement) |bytes| h.a.free(bytes);
        if (editing_name) {
            if (!join) try w.doc.changes.ensureUnusedCapacity(h.a, 1);
            for (w.doc.views.items) |view| if (view != w and !view.deleted)
                try view.tag.ensureTotalCapacity(h.a, view.tag.items.len - view.name_len + updated_len);
        }
        try w.tag.replaceRange(h.a, lo, hi - lo, insert);
        w.moveTagPositions(lo, hi, insert.len);
        // xfid appends to the existing frame. A local edit or actual
        // resize recalculates the number of visible lines.
        w.keep_tag_height = source == 'E';
        if (editing_name) {
            w.name_len = updated_len;
            const name = w.tag.items[0..w.name_len];
            for (w.doc.views.items) |view| if (view != w and !view.deleted) {
                view.tag.replaceRangeAssumeCapacity(0, view.name_len, name);
                view.rewriteTag(h, 0, view.name_len, w.name_len, false);
                view.name_len = w.name_len;
            };
            @memcpy(replacement.?, name);
            if (join) {
                const change = &w.doc.changes.items[w.doc.revision - 1];
                change.after.deinit(h.a);
                change.after = .fromOwnedSlice(replacement.?);
            } else {
                w.join_next = false;
                w.recordChange(h, 0, old.?, replacement.?, true, w.doc.dirty);
                w.doc.changes.items[w.doc.revision - 1].name_stamp = w.doc.stamp;
            }
            w.doc.stamp = null;
            w.doc.generation +%= 1;
            w.typing_name = w.doc.generation;
            w.doc.setDirty(true);
        } else w.typing_name = null;
        if (lo != hi) w.tag_dot = zero;
    }
    fn edit(w: *Window, h: *Host, where: Range, text: Str, source: u8) !void {
        if (where.start == where.end and text.len == 0) return;
        // nomark suppresses the automatic filemark. Writes share the
        // current sequence, or make no delta at all when it is zero.
        const unmarked = w.nomark and w.doc.pending_mark == .none;
        if (unmarked and w.doc.revision == 0) {
            const append = where.start == w.doc.body.items.len;
            try w.editFrom(h, where, text, source);
            // An unrecorded replacement can invalidate the byte offsets
            // of earlier undone changes. Appends preserve those offsets.
            if (!append) w.discardRedo(h.a);
            return;
        }
        w.join_next = false;
        try w.replacePair(h, where, text, source, source, unmarked);
    }
    fn editFrom(w: *Window, h: *Host, where: Range, text: Str, source: u8) !void {
        return w.editPair(h, where, text, source, source, false);
    }
    fn editPair(w: *Window, h: *Host, where: Range, text: Str, remove: u8, insert: u8, replay: bool) !void {
        // Reserve every destination before publishing any notifications.
        const doc = w.doc;
        try doc.body.ensureTotalCapacity(h.a, doc.body.items.len - (where.end - where.start) + text.len);
        for (doc.views.items) |view| if (!view.deleted and view.readers != 0) try view.events.ensureUnusedCapacity(h.a, 194 + @min(1024, text.len));
        for (doc.views.items) |view| {
            if (view.deleted or view.readers == 0) continue;
            const q0 = runes(doc.body.items[0..where.start]);
            if (where.start != where.end) try view.notify(h, remove, 'D', q0, q0 + runes(doc.body.items[where.start..where.end]), "");
            if (text.len != 0) try view.notify(h, insert, 'I', q0, q0 + runes(text), text);
        }
        for (doc.views.items) |view| view.preserveAddress(where.start);
        doc.body.replaceRangeAssumeCapacity(where.start, where.end - where.start, text);
        doc.generation +%= 1;
        for (doc.views.items) |view| {
            if (view.deleted) continue;
            if (view != w) view.join_next = false;
            view.menu_origin = if (text.len != 0) insert else remove;
            view.dirty = true;
            // winundo restores peer selections from the frame, where
            // frinsert advances endpoints exactly at the insertion.
            view.rebase(where, text, view == w or replay);
        }
        doc.dirty = true;
    }
    // The 9P address is a fixed pair of rune numbers, unlike the live
    // selection. Keep byte offsets for sequential data reads. Save rune
    // coordinates once before the first overlapping edit and remap lazily
    // on the next 9P access, clamping past the new end of the buffer.
    fn preserveAddress(w: *Window, from: usize) void {
        if (w.deleted or w.addr_runes != null or from >= w.addr.end) return;
        const body = w.doc.body.items;
        const q0 = runes(body[0..w.addr.start]);
        w.addr_runes = .{ .start = q0, .end = q0 + runes(body[w.addr.start..w.addr.end]) };
        w.addr = zero;
    }
    fn address(w: *Window) Range {
        if (w.addr_runes) |saved| {
            const body = w.doc.body.items;
            const start = advance(body, 0, saved.start);
            w.setAddress(.{ .start = start, .end = advance(body, start, saved.end - saved.start) });
        }
        return w.addr;
    }
    // Unlike reading addr, data access must not silently clamp a
    // stale address after an edit shortened the file. Reads only
    // require a valid start, while a replacement needs both ends.
    fn dataAddress(w: *Window, writing: bool) !Range {
        if (w.addr_runes) |saved| {
            const required = if (writing) saved.end else saved.start;
            if (required > runes(w.doc.body.items)) return error.Address;
        }
        return w.address();
    }
    fn setAddress(w: *Window, where: Range) void {
        w.addr = where;
        w.addr_runes = null;
    }
    fn rebase(w: *Window, where: Range, text: Str, advance_endpoints: bool) void {
        // textdelete collapses endpoints in the removed range to its
        // start. textinsert leaves them there in other Zerox views.
        // QWdata advances only the writing view past the insertion.
        for ([_]*usize{ &w.dot.start, &w.dot.end }) |pos| {
            if (pos.* < where.start) continue;
            const offset = pos.* -| where.end;
            pos.* = where.start + offset;
            if (advance_endpoints or offset != 0) pos.* += text.len;
        }
        // Edits wholly above a scrolled window keep its first visible
        // rune in place. A deletion spanning the origin exposes its start.
        if (w.origin > where.start) {
            w.origin = if (w.origin > where.end) where.start + text.len + (w.origin - where.end) else where.start;
        }
        if (w.last_input > where.start) w.last_input = where.start + text.len + (w.last_input -| where.end);
    }
    // xfideventwrite reads each coordinate with strtoul, then stores
    // it as a uint. The second number can start with a sign or a tab.
    fn eventPosition(input: *Str) !usize {
        var rest = std.mem.trimStart(u8, input.*, std.ascii.whitespace[0..]);
        const negative = rest.len != 0 and rest[0] == '-';
        if (negative or (rest.len != 0 and rest[0] == '+')) rest = rest[1..];
        var n: usize = 0;
        while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
        if (n == 0) return error.BadEvent;
        const pos = std.fmt.parseInt(u64, rest[0..n], 10) catch return error.BadEvent;
        input.* = rest[n..];
        return @as(u32, @truncate(if (negative) 0 -% pos else pos));
    }
    fn reply(w: *Window, h: *Host, bytes: Str) !void {
        // The service thread only parses replies. Run commands and update
        // the active window on the UI thread, without emitting a second event.
        var rest = bytes;
        const saved = h.replies.items.len;
        errdefer h.replies.shrinkRetainingCapacity(saved);
        while (rest.len != 0) {
            if (rest.len < 2 or std.mem.findScalar(u8, "xXlLrR", rest[1]) == null) return error.BadEvent;
            const origin = rest[0];
            const op = rest[1];
            rest = rest[2..];
            const q0 = try eventPosition(&rest);
            const q1 = try eventPosition(&rest);
            rest = std.mem.trimStart(u8, rest, " ");
            if (rest.len == 0 or rest[0] != '\n') return error.BadEvent;
            rest = rest[1..];
            const text = if (std.ascii.isLower(op)) w.tag.items else w.doc.body.items;
            if (q0 > q1 or q1 > runes(text)) return error.BadEvent;
            if (h.replies.items.len >= 256) return error.TooManyEvents;
            try h.replies.append(h.a, .{ .id = w.id, .origin = origin, .op = op, .q0 = q0, .q1 = q1 });
        }
        // Validate every record before consuming any pending gestures.
        for (h.replies.items[saved..]) |*event| {
            if (event.origin != 'M') continue;
            const r = Range{ .start = event.q0, .end = event.q1 };
            for (w.delegated.items, 0..) |click, i| {
                if (click.unread != 0) break;
                if (event.op != click.op) continue;
                if (!std.meta.eql(click.original, r) and !std.meta.eql(click.expanded, r)) continue;
                event.delegated = w.delegated.orderedRemove(i);
                break;
            }
        }
    }
    fn write(w: *Window, h: *Host, kind: Kind, bytes: Str) !void {
        h.changed = true;
        const anchor = switch (kind) {
            .body, .data => if (h.editor) |v| v.commitForWrite(w) else null,
            else => null,
        };
        switch (kind) {
            .ctl => try w.control(h, bytes),
            .addr => {
                if (h.editor) |v| v.commitTyping(w, 'F');
                const body = w.doc.body.items;
                const limit: ?Range = if (w.search_limit) |q| .{ .start = 0, .end = advance(body, 0, q) } else null;
                w.setAddress(try @import("sam.zig").resolveAddrWrite(h.a, body, w.address(), bytes, limit));
            },
            .tag => {
                const end = w.tag.items.len;
                try w.changeTag(h, end, end, bytes, 'E');
                // An append leaves the tag's insertion point and eq0
                // before the new suffix. Keep the active typing anchor.
                if (h.editor) |v| if (v.typed) |*t| {
                    if (t.tag and t.id == w.id and t.len == end and
                        t.generation == std.hash.Wyhash.hash(0, w.tag.items[0..end]))
                    {
                        t.generation = std.hash.Wyhash.hash(0, w.tag.items);
                        t.len = w.tag.items.len;
                    }
                };
                if (bytes.len != 0 and w.doc.pending_mark == .deferred) try w.syncMenu(h);
            },
            .body => {
                const end = w.doc.body.items.len;
                const ins = try Insertion.init(h.a, w.doc.body.items, end, bytes);
                defer ins.deinit(h.a);
                const follow = h.editor != null and (w.reveal_output or (w.origin <= end and end <= w.frame_end));
                try w.edit(h, .{ .start = ins.at, .end = end }, ins.text, 'E');
                // textinsert leaves endpoints at the insertion point
                // in place. Only the visible writer follows new output.
                if (h.editor != null) for (w.doc.views.items) |view| {
                    if (view.deleted) continue;
                    view.dot.start = @min(view.dot.start, ins.at);
                    view.dot.end = @min(view.dot.end, ins.at);
                };
                if (follow and bytes.len != 0) {
                    w.dot = .{ .start = w.doc.body.items.len, .end = w.doc.body.items.len };
                    w.reveal_output = true;
                }
            },
            .data => {
                const current = try w.dataAddress(true);
                if (bytes.len == 0 and current.start == current.end) {
                    // QWdata calls filemark before inserting even zero runes.
                    // This cancels Redo without adding a body change.
                    if (!w.nomark) try w.markWithoutTag(h);
                    try w.syncControlMenus(h);
                } else try w.edit(h, current, bytes, 'F');
                const after = current.start + bytes.len;
                w.setAddress(.{ .start = after, .end = after });
                if (h.editor) |v| {
                    if (w.column < v.visible() and w.origin <= current.start) {
                        // The write is committed even if layout fails.
                        v.revealAt(w, w.column, .{ .start = current.start, .end = after }) catch |err| {
                            v.warning = @errorName(err);
                        };
                    }
                }
            },
            .event => try w.reply(h, bytes),
            else => return error.PermissionDenied,
        }
        if (anchor) |q| h.editor.?.restoreAnchor(w, q);
    }
};

// textbsinsert works in runes. Leading backspaces can reach into
// earlier writes. Tags and addressed data writes are literal.
const Insertion = struct {
    at: usize,
    text: Str,
    storage: ?[]u8 = null,

    fn init(a: Alloc, body: Str, pos: usize, bytes: Str) !Insertion {
        if (std.mem.findScalar(u8, bytes, 8) == null) return .{ .at = pos, .text = bytes };
        const buf = try a.alloc(u8, bytes.len);
        var at = pos;
        var n: usize = 0;
        for (bytes) |ch| {
            if (ch == 8) {
                if (n != 0) n = previous(buf[0..n], n) else at = previous(body, at);
            } else {
                buf[n] = ch;
                n += 1;
            }
        }
        return .{ .at = at, .text = buf[0..n], .storage = buf };
    }
    fn deinit(ins: Insertion, a: Alloc) void {
        if (ins.storage) |buf| a.free(buf);
    }
};

const Header = struct {
    text: ?Buffer = null,
    dot: Range = zero,
    origin: usize = 0,

    fn initial(len: usize) Header {
        return .{ .dot = .{ .start = len, .end = len } };
    }
    fn contents(header: *const Header, index: usize) Str {
        return if (header.text) |t| t.items else if (index == 0) View.row_text else View.col_text;
    }
    fn dumpLine(header: *const Header, index: usize) Str {
        const text = header.contents(index);
        return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    }
    fn init(header: *Header, a: Alloc, text: Str) !void {
        const bytes = try a.dupe(u8, text);
        for (bytes) |*c| if (c.* == 0xff) {
            c.* = ' ';
        };
        if (header.text) |*t| t.deinit(a);
        header.* = initial(bytes.len);
        header.text = .fromOwnedSlice(bytes);
    }
};

const default_fonts = [2]Str{ "#9/font/lucsans/euro.8.font", "#9/font/lucm/unicode.9.font" };

const Host = struct {
    mountpoint: ?Str = null,
    native_user: ?Str = null,
    debug_threads: bool = false,
    log_file: ?Io.File = null,

    edit_pattern: Buffer = .empty,
    // Scoped to a single UI dispatch under mutex. Asynchronous file
    // operations pass explicit origins when they acquire the same lock.
    event_origin: u8 = 'K',
    edit_serial: u64 = 0,
    // Acme's global seq starts at zero and survives Undo, Get and clean.
    sequence_started: bool = false,
    // The first tag spans the row. The remaining entries follow the columns.
    headers: [Dump.max_columns + 1]Header = [_]Header{Header.initial(View.row_text.len)} ++ @as([Dump.max_columns]Header, @splat(Header.initial(View.col_text.len))),
    io: Io,
    a: Alloc,
    user: Str,
    fonts: [2]Str = default_fonts,
    body_defaults: [2]?Str = .{ null, null },
    root: Str = "src",
    tabstop: u16 = 4,
    tabs: [2]i32 = .{ 28, 36 },
    changed: bool = false,
    commands: Io.Group = .init,
    descriptors: Io.Group = .init,
    active_commands: usize = 0,
    running: ?*Command = null,
    command_env: ?*const std.process.Environ.Map = null,
    command_bin: Str = "",
    error_window: ?u32 = null,
    visible_columns: usize = 1,
    // The graphical server and the UI share the same layout lock.
    // Offscreen services have no display or pointer.
    editor: ?*View = null,
    autoindent: bool = false,
    reverse_scroll: bool = false,
    click_focus: bool = false,
    wheel_setting: ?Str = null,
    columns: ?usize = null,
    dump_starts: ?[Dump.max_columns]f64 = null,
    // Borrow record strings only until the caller releases the dump.
    programs: std.ArrayList(Dump.Program) = .empty,
    explicit_size: bool = false,
    high_dpi: bool = false,
    size: @import("imageview.zig").Size = .{ .w = 800, .h = 600 },
    // IDs and open 9P fids index windows. Reordering the panes must leave
    // those identities alone, including the slots for deleted windows.
    windows: std.ArrayList(*Window) = .empty,
    order: std.ArrayList(*Window) = .empty,
    // One column is laid out at a time under the host lock. Reserve all
    // three work arrays together before publishing a new window.
    layout: std.MultiArrayList(struct { window: *Window, weight: i32, measured: i32 }) = .empty,
    replies: std.ArrayList(struct { id: u32, origin: u8, op: u8, q0: usize, q1: usize, delegated: ?Window.Delegated = null }) = .empty,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    // The log is a broadcast stream. Each open starts at the current end.
    // Retain unread records until every interested fid has read or closed.
    log_entries: std.ArrayList(struct { text: Str, remaining: usize }) = .empty,
    log_end: u64 = 0,
    log_readers: usize = 0,
    editout_busy: bool = false,
    collection_serial: u64 = 0,
    collection: ?struct {
        op: u8,
        source: u32,
        generation: u64,
        bytes: Buffer = .empty,
        done: bool = false,
    } = null,
    fn beginCollection(h: *Host, w: *Window, op: u8) !void {
        if (h.collection != null or h.editout_busy) return error.FilterInProgress;
        h.collection_serial +%= 1;
        h.collection = .{ .op = op, .source = w.id, .generation = w.doc.generation };
    }
    fn clearCollection(h: *Host) void {
        if (h.collection) |*c| c.bytes.deinit(h.a);
        h.collection = null;
    }
    fn collect(h: *Host, text: Str) !void {
        const b = &h.collection.?.bytes;
        if (text.len > 4 * 1024 * 1024 - b.items.len) return error.TooLarge;
        try b.appendSlice(h.a, text);
    }
    fn defaultFont(h: *Host, fixed: bool) Str {
        const index = @intFromBool(fixed);
        return h.body_defaults[index] orelse h.fonts[index];
    }
    fn startupFont(h: *Host, index: usize, installed: Str, recover: bool) !Font {
        const spec = h.fonts[index];
        if (!recover or !eq(spec, default_fonts[index]))
            return Font.openDpiAt(h.io, h.a, h.root, spec, h.high_dpi);

        // Like 9term, try the local installation if PLAN9 is stale. Reading
        // the descriptor alone does not verify its lazy Latin subfont.
        for ([_]Str{ h.root, installed }, 0..) |root, i| {
            if (i == 1 and eq(root, h.root)) break;
            var face = Font.openDpiAt(h.io, h.a, root, spec, h.high_dpi) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            errdefer face.deinit();
            const width = face.runeWidth('0') catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => 0,
            };
            if (width > 0) return face;
            face.deinit();
        }
        h.fonts[index] = "*default*";
        return Font.openDpiAt(h.io, h.a, installed, h.fonts[index], h.high_dpi);
    }

    fn measureTab(h: *Host, face: *Font) !i32 {
        return @max(1, try face.runeWidth('0')) *| @as(i32, if (h.tabstop == 0) 4 else h.tabstop);
    }
    fn clearLog(h: *Host) void {
        for (h.log_entries.items) |entry| h.a.free(entry.text);
        h.log_entries.deinit(h.a);
        h.log_entries = .empty;
    }
    fn logIndex(h: *Host, at: u64) usize {
        return h.log_entries.items.len - @as(usize, @intCast(h.log_end - at));
    }
    fn logWindow(h: *Host, w: *Window, op: Str) void {
        if (h.log_readers == 0) return;
        const list = &h.log_entries;
        if (list.items.len == list.capacity) {
            var used: usize = 0;
            for (list.items) |entry| {
                if (entry.remaining != 0) break;
                h.a.free(entry.text);
                used += 1;
            }
            if (used != 0) list.replaceRangeAssumeCapacity(0, used, &.{});
            list.ensureUnusedCapacity(h.a, 1) catch return;
        }
        const entry = std.fmt.allocPrint(h.a, "{d} {s} {s}\n", .{ w.id, op, w.tag.items[0..w.name_len] }) catch return;
        list.appendAssumeCapacity(.{ .text = entry, .remaining = h.log_readers });
        h.log_end += 1;
        h.ready.broadcast(h.io);
    }
    fn deinit(h: *Host) void {
        h.mutex.lockUncancelable(h.io);
        var next = h.running;
        while (next) |job| : (next = job.next) job.control.stop(h.io);
        h.mutex.unlock(h.io);
        h.descriptors.cancel(h.io);
        h.edit_pattern.deinit(h.a);
        h.programs.deinit(h.a);
        h.commands.cancel(h.io);
        for (h.body_defaults) |path| if (path) |name| h.a.free(name);
        h.clearCollection();
        h.clearLog();
        for (&h.headers) |*header| if (header.text) |*t| t.deinit(h.a);
        for (h.windows.items) |w| w.deinit(h.a);
        h.windows.deinit(h.a);
        h.order.deinit(h.a);
        h.layout.deinit(h.a);
        h.replies.deinit(h.a);
    }
    fn get(h: *Host, id: u32) ?*Window {
        if (id == 0 or id > h.windows.items.len) return null;
        const w = h.windows.items[id - 1];
        return if (w.deleted) null else w;
    }
    fn create(h: *Host, name: Str) !*Window {
        const w = try h.allocateWindow(name);
        h.logWindow(w, "new");
        return w;
    }
    fn allocateWindow(h: *Host, name: Str) !*Window {
        const id: u32 = @intCast(h.windows.items.len + 1);
        const number = try std.fmt.allocPrint(h.a, "{d}", .{id});
        const w = h.a.create(Window) catch |err| {
            h.a.free(number);
            return err;
        };
        const doc = Document.create(h.a, w) catch |err| {
            h.a.destroy(w);
            h.a.free(number);
            return err;
        };
        w.* = .{ .id = id, .number = number, .doc = doc };
        errdefer w.deinit(h.a);
        try w.rename(h.a, name);
        // Only opening a directory establishes a listing. winsetname
        // changes a label, even for names such as Mail/mbox/.
        w.isdir = std.mem.endsWith(u8, name, "/");
        if (h.body_defaults[0] != null) w.setFont(h, "var") catch |err| {
            if (err == error.OutOfMemory) return err;
        };
        const end = w.tag.items.len;
        w.tag_dot = .{ .start = end, .end = end };
        try h.order.ensureUnusedCapacity(h.a, 1);
        try h.layout.resize(h.a, h.windows.items.len + 1);
        try h.windows.append(h.a, w);
        h.order.appendAssumeCapacity(w);
        h.changed = true;
        return w;
    }
    fn zerox(h: *Host, source: *Window) !*Window {
        if (source.isdir) return error.IsDir;
        const w = try h.allocateWindow(source.tag.items[0..source.name_len]);
        errdefer {
            _ = h.windows.pop();
            _ = h.order.pop();
            w.deinit(h.a);
        }
        try w.tag.replaceRange(h.a, w.name_len, w.tag.items.len - w.name_len, source.tag.items[source.name_len..]);
        w.tag_dot = source.tag_dot;
        w.isdir = source.isdir;
        w.file_menu = source.file_menu;
        w.menu_state = source.menu_state;
        if (source.custom) |custom| try w.setFontPath(h, custom.name, source.fixed) else w.clearFont(h.a);
        w.fixed = source.fixed;
        w.indent = source.indent;
        // A Zerox inherits the face, but starts with the global tab width.
        w.column = source.column;
        w.dot = source.dot;
        w.origin = source.origin;
        try w.copyIncludes(h.a, source);
        try w.share(h.a, source);
        h.logWindow(w, "zerox");
        return w;
    }
    fn restorePrograms(h: *Host, programs: []const Dump.Program) !void {
        const env = h.command_env orelse return;
        for (programs) |program| {
            const dir = if (program.dir.len != 0) program.dir else env.get("HOME") orelse env.get("home") orelse env.get("USERPROFILE") orelse ".";
            Command.launchRanges(h, null, program.command, null, null, null, .window, &.{}, dir) catch |err| {
                try h.warn("Load: {s}: {s}\n", .{ program.command, @errorName(err) });
            };
        }
    }
    fn loadInitial(h: *Host, bytes: Str) !void {
        var staged = Host{ .a = h.a, .io = h.io, .user = h.user, .root = h.root, .fonts = h.fonts };
        defer staged.deinit();
        try staged.load(bytes);
        inline for (.{ "columns", "dump_starts", "programs", "headers", "windows", "order", "layout", "fonts" }) |name| {
            std.mem.swap(@TypeOf(@field(h, name)), &@field(h, name), &@field(staged, name));
        }
    }
    fn load(h: *Host, bytes: Str) !void {
        var state = try Dump.parse(bytes);
        // rows.c abandons Load when chdir fails, even if all names are
        // absolute. Check before staging windows or scheduling programs.
        if (state.cwd.len == 0 or std.mem.findScalar(u8, state.cwd, 0) != null) return error.InvalidDump;
        var base = Io.Dir.cwd().openDir(h.io, state.cwd, .{}) catch return error.BadDumpDirectory;
        base.close(h.io);
        h.columns = state.columns;
        h.dump_starts = state.starts;
        for (state.fonts, 0..) |name, i| if (name.len != 0) {
            h.fonts[i] = name;
        };
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        while (try state.next()) |record| {
            if (record.program) |program| {
                try h.programs.append(h.a, program);
                continue;
            }
            const mark = std.mem.find(u8, record.tag, " Del ") orelse std.mem.findScalar(u8, record.tag, ' ') orelse record.tag.len;
            const raw = record.tag[0..mark];
            const path = if (raw.len == 0 or std.fs.path.isAbsolute(raw) or raw[0] == '+') null else try std.fs.path.resolve(h.a, &.{ cwd, state.cwd, raw });
            defer if (path) |s| h.a.free(s);
            const name = if (path != null and std.mem.endsWith(u8, raw, "/")) try std.mem.concat(h.a, u8, &.{ path.?, "/" }) else null;
            defer if (name) |s| h.a.free(s);
            const w = try h.create(name orelse path orelse raw);
            // An F header contains a column ordinal. Zerox records instead
            // refer to the source window ID from the following ctl line.
            w.dump_id = record.window_id;
            w.column = record.column;
            w.dump_top = record.percent;
            if (record.font.len != 0) w.setFontPath(h, record.font, true) catch |err| {
                if (err == error.OutOfMemory) return err;
                w.fixed = true;
            };
            if (mark < record.tag.len) {
                w.tag.shrinkRetainingCapacity(w.name_len);
                w.tag_dot = zero;
                for (record.tag[mark..]) |c| try w.tag.append(h.a, if (c == 0xff) '\n' else c);
            }
            if (record.body) |body| {
                try w.doc.body.appendSlice(h.a, body);
                // Dirty bodies in the original format have no saved stamp.
                // Preserve the snapshot without authorizing a blind overwrite.
                w.doc.setDirty(true);
                w.doc.saved_revision = null;
                w.put_revision = null;
            } else if (record.clone) {
                for (h.windows.items[0 .. h.windows.items.len - 1]) |source| {
                    if (source.dump_id != record.id) continue;
                    if (source.isdir or !eq(w.tag.items[0..w.name_len], source.tag.items[0..source.name_len])) return error.InvalidDump;
                    try w.share(h.a, source);
                    break;
                } else return error.InvalidDump;
            } else if (w.name_len != 0 and w.tag.items[0] != '+') {
                if (!w.isdir) {
                    const info = Io.Dir.cwd().statFile(h.io, try w.path(), .{}) catch |err| switch (err) {
                        error.FileNotFound => continue,
                        else => return err,
                    };
                    if (info.kind != .file) return error.NotRegularFile;
                }
                w.getFile(h) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => return err,
                };
            }
            if (record.start <= record.end and record.end <= runes(w.doc.body.items)) {
                w.dot = .{ .start = advance(w.doc.body.items, 0, record.start), .end = advance(w.doc.body.items, 0, record.end) };
                w.origin = View.backLines(w.doc.body.items, w.dot.start, 2);
            }
        }
        for (state.headers, 0..) |text, i| if (text) |value| try h.headers[i].init(h.a, value);
    }
    fn reason(code: Str, storage: *[256]u8) Str {
        if (eq(code, "FileNotFound")) return "No such file or directory";
        if (eq(code, "AccessDenied") or eq(code, "PermissionDenied")) return "Permission denied";
        if (eq(code, "PathAlreadyExists")) return "file already exists";
        if (eq(code, "IsDir")) return "Is a directory";
        if (eq(code, "NotDir")) return "Not a directory";
        if (eq(code, "NoFile") or eq(code, "BadName")) return "no file name";
        if (eq(code, "InvalidDump") or eq(code, "TruncatedDump")) return "bad dump file";
        if (eq(code, "BadFont")) return "bad font";
        if (eq(code, "FileChanged")) return "modified since last read";
        if (eq(code, "Address")) return "address out of range";
        if (eq(code, "Order")) return "addresses out of order";
        if (eq(code, "NoPattern")) return "no previous regular expression";
        if (eq(code, "Search")) return "no match for regexp";
        if (eq(code, "SelectionChanged")) return "selection changed";
        if (eq(code, "NoSpaceLeft")) return "No space left on device";
        if (eq(code, "Busy")) return "file is busy";
        if (std.mem.findScalar(u8, code, ' ') != null) return code;
        var n: usize = 0;
        for (code, 0..) |letter, index| {
            if (n + 2 > storage.len) break;
            if (index > 0 and std.ascii.isUpper(letter) and std.ascii.isLower(code[index - 1])) {
                storage[n] = ' ';
                n += 1;
            }
            storage[n] = std.ascii.toLower(letter);
            n += 1;
        }
        return storage[0..n];
    }
    fn loadWarning(h: *Host, path: Str, state: ?Str, err: anyerror) !void {
        var buf: [256]u8 = undefined;
        switch (err) {
            error.BadDumpDirectory => try h.warn("can't chdir {s}\n", .{(try Dump.parse(state.?)).cwd}),
            error.TruncatedDump, error.InvalidDump, error.TooManyColumns => try h.warn("bad load file {s}\n", .{path}),
            else => try h.warn("can't open load file {s}: {s}\n", .{ path, reason(@errorName(err), &buf) }),
        }
    }
    fn fileWarning(h: *Host, saving: bool, name: Str, err: anyerror) !void {
        if (err == error.Dirty or (saving and (err == error.FileChanged or err == error.PathAlreadyExists))) return;
        if (name.len == 0) return h.output(0, "no file name\n");
        if (err == error.SharedDirectory) return h.warn("{s} is a directory; can't read with multiple windows on it\n", .{name});
        var buf: [256]u8 = undefined;
        const operation: Str = if (!saving) "open" else if (Stamp.get(h.io, name) == null) "create file" else "write file";
        try h.warn("can't {s} {s}: {s}\n", .{ operation, name, reason(@errorName(err), &buf) });
    }
    fn warn(h: *Host, comptime format: Str, args: anytype) !void {
        const message = try std.fmt.allocPrint(h.a, format, args);
        defer h.a.free(message);
        try h.output(0, message);
    }
    const OutputKind = enum { warning, console, errors };
    fn output(h: *Host, source: u32, bytes: Str) !void {
        return h.writeOutput(source, bytes, .warning);
    }
    fn writeOutput(h: *Host, source: u32, bytes: Str, kind: OutputKind) !void {
        const owner = h.get(source);
        const dir = if (owner) |w| blk: {
            const name = w.tag.items[0..w.name_len];
            break :blk if (w.isdir) name else std.fs.path.dirname(name) orelse "";
        } else "";
        try h.appendOutput(source, dir, bytes, kind);
    }
    fn outputIn(h: *Host, source: u32, dir: Str, bytes: Str) !void {
        return h.appendOutput(source, dir, bytes, .console);
    }
    fn appendOutput(h: *Host, source: u32, dir: Str, bytes: Str, kind: OutputKind) !void {
        if (bytes.len == 0) return;
        const name = try std.fs.path.join(h.a, &.{ if (eq(dir, ".")) "" else dir, "+Errors" });
        defer h.a.free(name);
        const w = blk: {
            for (h.windows.items) |out| {
                if (!out.deleted and eq(out.tag.items[0..out.name_len], name)) break :blk out;
            }
            const out = try h.create(name);
            out.column = h.visible_columns -| 1;
            out.file_menu = false;
            // errorwin1 uses coladd at the bottom of the last column,
            // independent of the current selection.
            if (h.editor) |v| v.placeFile(out, out.column, null);
            break :blk out;
        };
        h.error_window = w.id;
        if (h.get(source)) |owner| if (owner != w) {
            for (owner.includes.items) |inc| {
                for (w.includes.items) |known| {
                    if (eq(known, inc)) break;
                } else {
                    try w.includes.ensureUnusedCapacity(h.a, 1);
                    w.includes.appendAssumeCapacity(try h.a.dupe(u8, inc));
                }
            }
        };
        const pos = w.doc.body.items.len;
        const ins = try Insertion.init(h.a, w.doc.body.items, pos, bytes);
        defer ins.deinit(h.a);
        const where = Range{ .start = ins.at, .end = pos };
        if (kind == .warning) {
            // flushwarnings selects the new warning. Direct writes to
            // cons and errors instead place an empty selection at EOF.
            try w.editFrom(h, where, ins.text, 'F');
            w.resetHistory(h.a);
            w.doc.setDirty(false);
            w.doc.saveRevision();
            w.dot = .{ .start = ins.at, .end = w.doc.body.items.len };
            w.reveal_output = true;
        } else {
            const follow = kind == .console or w.reveal_output or (w.origin <= pos and pos <= w.frame_end);
            try w.edit(h, where, ins.text, 'F');
            if (follow) {
                w.dot = .{ .start = w.doc.body.items.len, .end = w.doc.body.items.len };
                w.reveal_output = true;
            }
        }
        h.changed = true;
    }
    fn selfMount(h: *const Host, path: Str) bool {
        const root = h.mountpoint orelse return false;
        if (!std.mem.startsWith(u8, path, root)) return false;
        return path.len == root.len or (root.len > 0 and std.fs.path.isSep(root[root.len - 1])) or std.fs.path.isSep(path[root.len]);
    }
    fn trace(h: *Host, message: Str) void {
        const file = h.log_file orelse return;
        file.writeStreamingAll(h.io, message) catch {};
    }

    fn session(h: *Host, in: *Io.Reader, out: *post.SessionWriter) !void {
        h.trace("acme: client worker started\n");
        defer h.trace("acme: client worker stopped\n");
        var s = Session{ .h = h };
        defer {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            s.reset();
            s.reply.deinit(h.a);
        }
        try s.serve(in, out);
    }
};
const Fid = struct {
    node: Node = .{},
    mode: ?u8 = null,
    dir: lib.DirReader = .{},
    log_at: u64 = 0,
    log_offset: usize = 0,
    snapshot: ?Str = null,
    locked: bool = false,
    partial: [3]u8 = undefined,
    pending: usize = 0,
    output: Range = zero,
    output_runes: ?Range = null,
    generation: u64 = 0,
    marked: bool = false,

    fn openSelection(f: *Fid, h: *Host, w: *Window) !void {
        if (f.node.kind == .rdsel) {
            f.snapshot = try h.a.dupe(u8, w.doc.body.items[w.dot.start..w.dot.end]);
            w.rdsel_open = true;
            return;
        }
        w.join_next = false;
        f.marked = w.dot.start != w.dot.end;
        // xfidopen marks before cut, even when there is nothing to cut.
        // The first complete output rune will supply the undo record.
        if (f.marked) try w.replaceFrom(h, w.dot, "", 'F') else try w.markWithoutTag(h);
        f.output = w.dot;
        f.generation = w.doc.generation;
        h.changed = true;
    }
    // QWwrsel uses textinsert's ordinary selection rules in the
    // writing view too. Only clunk selects the finished output.
    fn keepSelection(w: *Window, at: usize, len: usize) void {
        if (w.dot.start == at + len) w.dot.start = at;
        if (w.dot.end == at + len) w.dot.end = at;
    }
    fn editSelection(f: *Fid, h: *Host, w: *Window, where: Range, bytes: Str) !void {
        // A 9P wrsel follows the window's current mark policy. Internal
        // filters use a private Fid without opening the window file.
        if (f.mode != null) return w.edit(h, where, bytes, 'F');
        w.join_next = f.marked;
        defer w.join_next = false;
        try w.replaceFrom(h, where, bytes, 'F');
    }
    fn writeSelection(f: *Fid, h: *Host, w: *Window, input: Str) !void {
        // A cursor move doesn't redirect an open wrsel. An intervening
        // edit invalidates the byte offset and must not be overwritten.
        if (w.doc.generation != f.generation) return error.SelectionChanged;
        const ins = try Insertion.init(h.a, w.doc.body.items, f.output.end, input);
        defer ins.deinit(h.a);
        const bytes = ins.text;
        if (ins.at == f.output.end and bytes.len == 0) return;
        if (ins.at < f.output.end or f.output_runes != null) {
            // textbsinsert moves the insertion point back, but xfidwrite
            // advances wrselrange only by the surviving input runes.
            // Keep the unclamped range for later frames and clamp its
            // byte offsets to the current file, as on write and clunk.
            const body = w.doc.body.items;
            var q = f.output_runes orelse Range{
                .start = runes(body[0..f.output.start]),
                .end = runes(body[0..f.output.end]),
            };
            q.end += runes(bytes);
            try f.editSelection(h, w, .{ .start = ins.at, .end = f.output.end }, bytes);
            keepSelection(w, ins.at, bytes.len);
            f.output_runes = q;
            const start = advance(w.doc.body.items, 0, q.start);
            f.output = .{ .start = start, .end = advance(w.doc.body.items, start, q.end - q.start) };
            f.generation = w.doc.generation;
            f.marked = true;
            h.changed = true;
            return;
        }
        const at = Range{ .start = f.output.end, .end = f.output.end };
        // Keep each 9P write as a delta in the same sequence. Redo
        // selects only the final insertion. Internal pipe chunks can
        // still share a single record.
        if (f.mode == null and f.marked and w.doc.revision != 0 and w.doc.saved_revision != w.doc.revision) {
            const replacement = &w.doc.changes.items[w.doc.revision - 1].after;
            try replacement.ensureUnusedCapacity(h.a, bytes.len);
            try w.editFrom(h, at, bytes, 'F');
            replacement.appendSliceAssumeCapacity(bytes);
        } else {
            try f.editSelection(h, w, at, bytes);
            f.marked = true;
        }
        keepSelection(w, ins.at, bytes.len);
        f.generation = w.doc.generation;
        f.output.end += bytes.len;
        h.changed = true;
    }
};
const Listing = struct {
    h: *Host,
    node: Node,
    fn generate(l: Listing, i: usize) ?p.Stat {
        if (l.node.kind == .dir) return if (i < files.len) (Node{ .kind = files[i], .id = l.node.id }).stat(l.h) else null;
        if (l.node.kind != .root) return null;
        if (i < roots.len) return (Node{ .kind = roots[i] }).stat(l.h);
        var index: usize = roots.len;
        for (l.h.windows.items) |w| {
            if (w.deleted) continue;
            if (index == i) {
                // fsysread synthesizes numeric directory entries. A direct
                // stat after walking to that directory describes ".".
                var entry = (Node{ .kind = .dir, .id = w.id }).stat(l.h);
                entry.name = w.number;
                entry.mode = 0x80000000 | 0o700;
                return entry;
            }
            index += 1;
        }
        return null;
    }
};

const Session = struct {
    h: *Host,
    fids: std.AutoHashMapUnmanaged(u32, Fid) = .empty,
    limit: u32 = lib.max_frame,
    buf: [lib.max_frame]u8 = undefined,
    reply: Buffer = .empty,
    pending: std.ArrayList(Pending) = .empty,
    send_lock: Io.Mutex = .init,

    // Only log and event reads are deferred. Keep request metadata, never
    // slices into the receive buffer or pointers into a growable fid map.
    const Pending = struct {
        fid: u32,
        tag: u16,
        count: u32,
        offset: u64,

        fn request(r: Pending) Msg {
            return .{ .kind = .Tread, .fid = r.fid, .tag = r.tag, .count = r.count, .offset = r.offset };
        }
    };
    fn blocked(s: *Session, t: *const Msg) bool {
        if (t.kind != .Tread or t.count == 0) return false;
        const f = s.fids.getPtr(t.fid) orelse return false;
        if (f.mode == null or f.mode == 1) return false;
        return switch (f.node.kind) {
            .log => f.log_at == s.h.log_end,
            .event => if (s.h.get(f.node.id)) |w| w.events.items.len == 0 else false,
            else => false,
        };
    }
    fn deferRead(s: *Session, t: *const Msg) bool {
        if (t.kind != .Tread or t.count == 0) return false;
        // A new read must not consume bytes that just woke an older reader.
        for (s.pending.items) |r| if (r.fid == t.fid) return true;
        return s.blocked(t);
    }
    fn readyRead(s: *Session) ?usize {
        for (s.pending.items, 0..) |r, i| if (!s.blocked(&r.request())) return i;
        return null;
    }
    fn encodeReply(s: *Session, t: *const Msg, storage: []u8) !Str {
        var r = try s.dispatch(t, s.h.io);
        r.tag = t.tag;
        return r.encode(storage[0..s.limit]) catch {
            r = failure("too large");
            r.tag = t.tag;
            return try r.encode(storage[0..s.limit]);
        };
    }
    fn deliver(s: *Session, out: *Io.Writer) anyerror!void {
        const h = s.h;
        var output: [lib.max_frame]u8 = undefined;
        while (true) {
            {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                while (s.readyRead() == null) try h.ready.wait(h.io, &h.mutex);
            }
            // Reserve the wire before taking a read off the list. A flush
            // either removes it first or sends Rflush after the reply.
            try s.send_lock.lock(h.io);
            defer s.send_lock.unlock(h.io);
            const frame = blk: {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                const i = s.readyRead() orelse continue;
                const r = s.pending.orderedRemove(i);
                break :blk try s.encodeReply(&r.request(), &output);
            };
            try lib.send(out, frame);
        }
    }
    // Once the reply is sent the client may reuse its fid or disconnect.
    // A private session keeps the open state until the descriptor closes.
    fn openDescriptor(s: *Session, t: *const Msg, end: *?Io.net.Stream) !Msg {
        if (t.mode & ~@as(u8, 0x13) != 0) return failure("bad openfd mode");
        const h = s.h;
        const ends = fdpass.pair(h.io) catch return failure("cannot create socket pair");
        var transferred = false;
        defer if (!transferred) {
            for (ends) |stream| stream.close(h.io);
        };
        var request = t.*;
        request.kind = .Topen;
        var reply = try s.dispatch(&request, h.io);
        if (reply.kind != .Ropen) return reply;
        const f = s.fids.fetchRemove(t.fid).?.value;
        h.descriptors.concurrent(h.io, descriptor, .{ h, f, ends[0] }) catch {
            s.drop(f);
            return failure("cannot start openfd");
        };
        transferred = true;
        end.* = ends[1];
        reply.kind = .Ropenfd;
        // The receiving process fills unixfd from SCM_RIGHTS.
        return reply;
    }
    fn descriptor(h: *Host, fid: Fid, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(h.io);
        var s = Session{ .h = h };
        h.mutex.lockUncancelable(h.io);
        s.fids.put(h.a, 1, fid) catch {
            s.drop(fid);
            h.mutex.unlock(h.io);
            return;
        };
        h.mutex.unlock(h.io);
        defer {
            h.mutex.lockUncancelable(h.io);
            defer h.mutex.unlock(h.io);
            s.reset();
            s.reply.deinit(h.a);
        }
        const mode = fid.mode.?;
        if (mode == 0 and fid.node.kind != .event and fid.node.kind != .log)
            return s.copyFromFid(stream) catch {};
        // For a blocking event/log read, monitor the other direction so
        // that closing the peer cancels the pending read and drops the fid.
        var reader = if (mode != 1) h.io.concurrent(copyFromFid, .{ &s, stream }) catch return else null;
        defer if (reader) |*task| task.cancel(h.io) catch {};
        var offset: u64 = 0;
        var buf: [1024]u8 = undefined;
        while (true) {
            var buffers = [_][]u8{&buf};
            const n = stream.read(h.io, &buffers) catch return;
            if (n == 0 or mode == 0) return;
            try h.mutex.lock(h.io);
            defer h.mutex.unlock(h.io);
            const r = s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = buf[0..n], .offset = offset }, h.io) catch return;
            if (r.kind != .Rwrite) return;
            offset += n;
        }
    }
    fn copyFromFid(s: *Session, stream: Io.net.Stream) !void {
        const h = s.h;
        defer stream.shutdown(h.io, .send) catch {};
        var offset: u64 = 0;
        var buffer: [lib.max_frame]u8 = undefined;
        var out = stream.writer(h.io, &.{});
        while (true) {
            const n = blk: {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                const r = try s.dispatch(&.{ .kind = .Tread, .fid = 1, .offset = offset, .count = lib.max_frame - 24 }, h.io);
                if (r.kind != .Rread or r.data.len == 0) return;
                @memcpy(buffer[0..r.data.len], r.data);
                break :blk r.data.len;
            };
            try out.interface.writeAll(buffer[0..n]);
            offset += n;
        }
    }
    fn serve(s: *Session, in: *Io.Reader, stream: *post.SessionWriter) !void {
        const out = post.output(stream);
        const h = s.h;
        var input: [lib.max_frame]u8 = undefined;
        var output: [lib.max_frame]u8 = undefined;
        var worker: ?Io.Future(anyerror!void) = null;
        defer s.pending.deinit(h.a);
        defer if (worker) |*task| task.cancel(h.io) catch {};
        while (try lib.receive(in, input[0..s.limit])) |t| {
            var descriptor_end: ?Io.net.Stream = null;
            defer if (descriptor_end) |end| end.close(h.io);
            const frame = blk: {
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                if (s.deferRead(&t)) {
                    if (worker == null) worker = try h.io.concurrent(deliver, .{ s, out });
                    try s.pending.append(h.a, .{ .fid = t.fid, .tag = t.tag, .offset = t.offset, .count = t.count });
                    continue;
                }
                switch (t.kind) {
                    .Tversion => s.pending.clearRetainingCapacity(),
                    .Tflush, .Tclunk, .Tremove => {
                        var i = s.pending.items.len;
                        while (i > 0) {
                            i -= 1;
                            const r = s.pending.items[i];
                            if (if (t.kind == .Tflush) r.tag == t.oldtag else r.fid == t.fid) _ = s.pending.orderedRemove(i);
                        }
                    },
                    else => {},
                }
                if (fdpass.supported and t.kind == .Topenfd) {
                    var reply = try s.openDescriptor(&t, &descriptor_end);
                    reply.tag = t.tag;
                    break :blk try reply.encode(output[0..s.limit]);
                }
                break :blk try s.encodeReply(&t, &output);
            };
            try s.send_lock.lock(h.io);
            defer s.send_lock.unlock(h.io);
            try lib.send(out, frame);
            if (fdpass.supported) if (descriptor_end) |end| try fdpass.send(stream, end);
        }
    }
    fn release(s: *Session, w: *Window) void {
        w.ctl_owner = null;
        s.h.ready.broadcast(s.h.io);
    }
    // Fixed ctl verbs can be concatenated. Only arguments require an
    // explicit newline, and embedded spaces belong to the argument.
    fn nextControl(rest: *Str) !Str {
        const data = rest.*;
        const line = blk: {
            for ([_]Str{ "lock", "unlock", "clean", "dirty", "show", "delete", "del", "get", "put", "dot=addr", "addr=dot", "limit=addr", "nomark", "mark", "nomenu", "menu", "cleartag" }) |verb| {
                if (std.mem.startsWith(u8, data, verb)) break :blk verb;
            }
            for ([_]Str{ "name ", "font ", "dump ", "dumpdir " }) |prefix| {
                if (!std.mem.startsWith(u8, data, prefix)) continue;
                const end = std.mem.findScalar(u8, data, '\n') orelse return error.BadControl;
                const arg = data[prefix.len..end];
                if (arg.len == 0) return error.BadControl;
                if (std.mem.findScalar(u8, arg, 0) != null) {
                    if (eq(prefix, "name ")) return error.NullName;
                    if (eq(prefix, "font ")) return error.NullFont;
                    if (eq(prefix, "dump ")) return error.NullDump;
                    return error.NullDumpDir;
                }
                if (eq(prefix, "name ")) for (arg) |c| {
                    if (c < ' ') return error.BadFileChar;
                };
                break :blk data[0..end];
            }
            return error.BadControl;
        };
        rest.* = std.mem.trimStart(u8, data[line.len..], "\n");
        return line;
    }
    const Converted = struct { text: Str, tail: Str = "" };

    // cvttorunes replaces malformed bytes with Runeerror and drops NULs.
    // fullrunewrite waits for fullrune even on a malformed leading byte.
    fn convertText(valid: *Io.Writer.Allocating, bytes: Str, mode: enum { complete, stream }) !Converted {
        if (std.unicode.utf8ValidateSlice(bytes) and std.mem.findScalar(u8, bytes, 0) == null) return .{ .text = bytes };
        const utf = @import("utf.zig");
        var rest = bytes;
        while (rest.len != 0 and (mode == .complete or utf.fullrune(rest))) {
            const r = utf.decode(rest).?;
            if (r.value != 0) try utf.write(&valid.writer, r.value);
            rest = rest[r.width..];
        }
        return .{ .text = valid.written(), .tail = rest };
    }
    fn control(s: *Session, f: *Fid, w: *Window, bytes: Str) !void {
        const h = s.h;
        var rest = bytes;
        while (rest.len != 0) {
            // Validate argument boundaries and NULs before converting
            // names and font paths, as xfidctlwrite does for each line.
            const raw = try nextControl(&rest);
            var valid = Io.Writer.Allocating.init(h.a);
            defer valid.deinit();
            const line = if (std.mem.startsWith(u8, raw, "name ") or std.mem.startsWith(u8, raw, "font "))
                (try convertText(&valid, raw, .complete)).text
            else
                raw;
            if (eq(line, "lock")) {
                // The shared server processes one request per connection at
                // a time. Only another connection can release a busy lock.
                if (w.ctl_owner == s) return error.AlreadyLocked;
                while (w.ctl_owner != null and !w.deleted) try h.ready.wait(h.io, &h.mutex);
                if (w.deleted) return error.Deleted;
                w.ctl_owner = s;
                f.locked = true;
            } else if (eq(line, "unlock")) {
                if (!f.locked) return error.NotLocked;
                s.release(w);
                f.locked = false;
            } else {
                h.changed = true;
                if (eq(line, "put") or eq(line, "get")) {
                    const saving = eq(line, "put");
                    if (saving and w.isdir) continue;
                    w.control(h, line) catch |err| {
                        const name = w.tag.items[0..w.name_len];
                        if (saving) {
                            try h.fileWarning(true, name, err);
                        } else {
                            const prior = h.event_origin;
                            h.event_origin = 'F';
                            defer h.event_origin = prior;
                            try w.failedGet(h, name, err);
                        }
                    };
                } else if (std.mem.startsWith(u8, line, "font ")) {
                    try w.fontCommand(h, line[5..], null);
                } else {
                    // Unlike the local Del command, ctl del checks even
                    // when the document has another live view.
                    if (eq(line, "del") and w.otherView() and !try w.canDiscard(h)) return error.Dirty;
                    if (h.editor != null and (eq(line, "del") or eq(line, "delete"))) {
                        try h.editor.?.closeFile(w, line);
                    } else try w.control(h, line);
                }
                if (w.deleted) return;
            }
        }
    }
    fn drop(s: *Session, f: Fid) void {
        if (f.node.kind == .editout and f.mode != null) {
            if (f.node.id == 0) {
                s.h.editout_busy = false;
                s.h.changed = true;
            } else if (s.h.get(f.node.id)) |w| {
                if (f.generation == w.edit_serial) w.edit_busy = false;
            }
        }
        if (f.node.kind == .addr and f.mode != null) s.h.windows.items[f.node.id - 1].addr_open -= 1;
        if ((f.node.kind == .data or f.node.kind == .xdata) and f.mode != null) {
            const w = s.h.windows.items[f.node.id - 1];
            w.data_open -= 1;
            w.nomark = false;
            w.join_next = false;
        }
        if (f.locked) s.release(s.h.windows.items[f.node.id - 1]);
        if (f.node.kind == .log and f.mode != null) {
            for (s.h.log_entries.items[s.h.logIndex(f.log_at)..]) |*entry| entry.remaining -= 1;
            s.h.log_readers -= 1;
            if (s.h.log_readers == 0) s.h.clearLog();
        }
        if (f.snapshot) |snapshot| {
            s.h.windows.items[f.node.id - 1].rdsel_open = false;
            s.h.a.free(snapshot);
        }
        if (f.node.kind == .wrsel and f.mode != null) {
            const w = s.h.get(f.node.id) orelse return;
            w.nomark = false;
            if (w.doc.generation == f.generation) {
                w.dot = f.output;
                // xfidclose calls textshow even for offscreen output.
                w.show_pending = true;
                s.h.changed = true;
            }
        }
        if (f.node.kind == .event and f.mode != null) {
            const w = s.h.windows.items[f.node.id - 1];
            w.readers -= 1;
            if (w.readers == 0) {
                if (!w.deleted and !w.isdir) {
                    w.file_menu = true;
                    w.menu_state = null;
                    s.h.changed = true;
                }
                w.events.clearRetainingCapacity();
                w.delegated.clearRetainingCapacity();
                w.clearDump(s.h.a);
            }
        }
    }
    fn reset(s: *Session) void {
        var it = s.fids.valueIterator();
        while (it.next()) |f| s.drop(f.*);
        s.fids.deinit(s.h.a);
        s.fids = .empty;
    }
    fn step(s: *Session, n: Node, name: Str) !?Node {
        if (!n.directory()) return null;
        if (eq(name, "..")) return .{};
        if (n.kind == .draw) return null;
        // /acme is an empty directory when listed, but accepts root walks.
        if (n.kind == .root or n.kind == .acme) {
            for (roots) |kind| {
                if (!eq(name, @tagName(kind))) continue;
                if (kind != .new) return .{ .kind = kind };
                const w = try s.h.create("");
                if (s.h.editor) |v| {
                    const column = v.newFileColumn(null);
                    v.placeFile(w, column, null);
                    w.frame_width = draw.Dx(v.bodyArea(column, w));
                }
                return .{ .kind = .dir, .id = w.id };
            }
            const id = std.fmt.parseInt(u32, name, 10) catch return null;
            if (s.h.get(id) == null) return null;
            return .{ .kind = .dir, .id = id };
        }
        for (files) |kind| if (eq(name, @tagName(kind))) return .{ .kind = kind, .id = n.id };
        return null;
    }
    fn walk(s: *Session, t: *const Msg, from: Fid) !Msg {
        if (from.mode != null) return failure("walk of open file");
        if (t.newfid != t.fid and s.fids.contains(t.newfid)) return failure("duplicate fid");
        var result = Msg{ .kind = .Rwalk };
        var n = from.node;
        for (t.names[0..t.nwalk]) |name| {
            n = try s.step(n, name) orelse return if (result.nwalk == 0) failure("file does not exist") else result;
            result.qids[result.nwalk] = n.qid();
            result.nwalk += 1;
        }
        try s.fids.put(s.h.a, t.newfid, .{ .node = n });
        return result;
    }
    fn read(s: *Session, f: *Fid, t: *const Msg) !Str {
        const buf = s.buf[0..@min(t.count, s.limit - 11)];
        const h = s.h;
        const n = f.node;
        // Even a zero-count QWdata read collapses addr to its start.
        if (buf.len == 0 and n.kind != .data and n.kind != .xdata) return "";
        if (n.directory()) return f.dir.read(t.offset, buf, Listing{ .h = h, .node = n }, Listing.generate);
        if (n.kind == .cons or n.kind == .label) return "";
        if (n.kind == .log) {
            while (f.log_at == h.log_end) try h.ready.wait(h.io, &h.mutex);
            const entry = &h.log_entries.items[h.logIndex(f.log_at)];
            const bytes = slice(entry.text, f.log_offset, buf.len);
            f.log_offset += bytes.len;
            if (f.log_offset == entry.text.len) {
                entry.remaining -= 1;
                f.log_offset = 0;
                f.log_at += 1;
            }
            return bytes;
        }
        if (n.kind == .index) {
            var text = Io.Writer.Allocating.init(h.a);
            defer text.deinit();
            for (0..h.visible_columns) |column| {
                for (h.order.items) |win| {
                    if (win.deleted or win.column != column or win.doc.indexed() != win) continue;
                    try win.ctl(h, &text.writer, false);
                    // xfidindexread copies at most RBUFSIZE runes from the tag.
                    // The control header above still reports its full length.
                    const line = std.mem.sliceTo(win.tag.items, '\n');
                    const end = if (line.len > buffer_runes) advance(line, 0, buffer_runes) else line.len;
                    try text.writer.print("{s}\n", .{line[0..end]});
                }
            }
            s.reply.clearRetainingCapacity();
            try s.reply.appendSlice(h.a, slice(text.written(), t.offset, buf.len));
            return s.reply.items;
        }
        const w = h.get(n.id) orelse return error.Deleted;
        if (n.kind == .body or n.kind == .addr) {
            if (h.editor) |v| v.commitTyping(w, 'F');
        }
        const body = w.doc.body.items;
        var out = Io.Writer.fixed(&s.buf);
        switch (n.kind) {
            .tag => {
                try w.checkMenu(h);
                return slice(w.tag.items, t.offset, buf.len);
            },
            .body => return slice(body, t.offset, buf.len),
            .ctl => try w.ctl(h, &out, true),
            .addr => {
                const range = w.address();
                try out.print("{d:>11} {d:>11} ", .{ runes(body[0..range.start]), runes(body[0..range.end]) });
            },
            .data, .xdata => {
                const range = try w.dataAddress(false);
                // xfidread passes the old file length to xfidruneread
                // before it commits typing. The port already has those
                // runes in the body, possibly in the middle of the file.
                var file_end = body.len;
                if (h.editor) |v| {
                    if (v.hasTyping(w)) {
                        const typed = v.typed.?;
                        for (0..runes(body[typed.cache_start..typed.caret])) |_| file_end = previous(body, file_end);
                        if (range.start > file_end) return error.Address;
                    }
                    v.commitTyping(w, 'F');
                }
                const end = if (n.kind == .data) file_end else range.end;
                const text = body[range.start..end];
                var len = @min(buf.len, text.len);
                while (len != 0 and len < text.len and (text[len] & 0xc0) == 0x80) len -= 1;
                w.addr.start += len;
                if (n.kind == .data) w.addr.end = w.addr.start;
                return text[0..len];
            },
            .rdsel => return slice(f.snapshot.?, t.offset, buf.len),
            .event => {
                while (w.events.items.len == 0 and !w.deleted) try h.ready.wait(h.io, &h.mutex);
                if (w.deleted) return error.Deleted;
                const len = @min(w.events.items.len, buf.len);
                @memcpy(buf[0..len], w.events.items[0..len]);
                w.events.replaceRangeAssumeCapacity(0, len, &.{});
                for (w.delegated.items) |*click| click.unread -|= len;
                return buf[0..len];
            },
            else => return error.PermissionDenied,
        }
        return slice(out.buffered(), t.offset, buf.len);
    }
    fn writeText(s: *Session, f: *Fid, data: Str) !void {
        const n = f.node;
        const h = s.h;
        // xfidwrite uses fullrunewrite for streams but cvttorunes for
        // QWdata. Each addressed replacement consumes its whole message,
        // including incomplete UTF-8, even if no runes survive NUL removal.
        const bytes = if (f.pending == 0) data else blk: {
            if (f.pending + data.len > s.buf.len) return error.TooLarge;
            @memcpy(s.buf[0..f.pending], f.partial[0..f.pending]);
            @memcpy(s.buf[f.pending..][0..data.len], data);
            break :blk s.buf[0 .. f.pending + data.len];
        };
        var valid = Io.Writer.Allocating.init(h.a);
        defer valid.deinit();
        const converted = try convertText(&valid, bytes, if (n.kind == .data) .complete else .stream);
        const text = converted.text;
        if (n.kind == .editout and n.id == 0) {
            try h.collect(text);
        } else if (n.kind == .cons or n.kind == .errors) {
            try h.writeOutput(n.id, text, if (n.kind == .cons) .console else .errors);
        } else {
            const w = h.get(n.id) orelse return error.Deleted;
            if (n.kind == .editout) {
                const buffer = &w.edit_output.?;
                if (text.len > 4 * 1024 * 1024 - buffer.items.len) return error.TooLarge;
                try buffer.appendSlice(h.a, text);
            } else if (n.kind == .wrsel) {
                try f.writeSelection(h, w, text);
            } else if (n.kind == .data or text.len != 0 or bytes.len == 0) {
                try w.write(h, n.kind, text);
            }
        }
        f.pending = converted.tail.len;
        @memcpy(f.partial[0..f.pending], converted.tail);
    }
    fn dispatch(s: *Session, t: *const Msg, _: Io) !Msg {
        const h = s.h;
        switch (t.kind) {
            .Tversion => {
                s.reset();
                if (t.msize < 256 or !std.mem.startsWith(u8, t.version, "9P2000")) return failure("unknown version");
                s.limit = @min(t.msize, lib.max_frame);
                return .{ .kind = .Rversion, .msize = s.limit, .version = "9P2000" };
            },
            .Tattach => {
                if (!eq(t.uname, h.user) and !(h.native_user != null and eq(t.uname, h.native_user.?))) return failure("permission denied");
                if (s.fids.contains(t.fid)) return failure("duplicate fid");
                try s.fids.put(h.a, t.fid, .{});
                return .{ .kind = .Rattach, .qid = (Node{}).qid() };
            },
            .Tauth => return failure("authentication not required"),
            .Tflush => return .{ .kind = .Rflush },
            else => {},
        }
        const f = s.fids.getPtr(t.fid) orelse return failure("unknown fid");
        const n = f.node;
        if (t.kind == .Tclunk or t.kind == .Tremove) {
            s.drop(f.*);
            _ = s.fids.remove(t.fid);
            return if (t.kind == .Tclunk) .{ .kind = .Rclunk } else failure("permission denied");
        }
        if (n.id != 0 and h.get(n.id) == null) return failure("deleted window");
        switch (t.kind) {
            .Twalk => return s.walk(t, f.*),
            .Tstat => return .{ .kind = .Rstat, .stat = try n.stat(h).encode(&s.buf) },
            .Topen => {
                const mode = t.mode & 3;
                const access: u32 = switch (mode) {
                    0 => 0o400,
                    1 => 0o200,
                    2 => 0o600,
                    else => return failure("permission denied"),
                };
                if (f.mode != null or n.mode() & access != access) return failure("permission denied");
                if (n.kind == .editout) {
                    if (n.id == 0) {
                        if (h.editout_busy) return failure("file in use");
                        if (h.collection) |c| if (c.done) return failure("permission denied");
                        f.generation = h.collection_serial;
                        h.editout_busy = true;
                    } else {
                        const w = h.get(n.id).?;
                        if (w.edit_output == null) return failure("permission denied");
                        if (w.edit_busy) return failure("file in use");
                        w.edit_busy = true;
                        f.generation = w.edit_serial;
                    }
                }
                if (n.kind == .log) {
                    f.log_at = h.log_end;
                    h.log_readers += 1;
                }
                if (n.kind == .rdsel and h.get(n.id).?.rdsel_open) return failure("already in use");
                if (n.kind == .rdsel or n.kind == .wrsel) {
                    const w = h.get(n.id).?;
                    try f.openSelection(h, w);
                    if (n.kind == .wrsel) w.nomark = true;
                }
                if (n.kind == .addr) {
                    const w = h.get(n.id).?;
                    if (w.addr_open == 0) {
                        w.search_limit = null;
                        w.setAddress(zero);
                    }
                    w.addr_open += 1;
                }
                if (n.kind == .data or n.kind == .xdata) h.get(n.id).?.data_open += 1;
                if (n.kind == .event) {
                    const w = h.get(n.id).?;
                    if (w.readers == 0 and !w.isdir) {
                        w.file_menu = false;
                        w.menu_origin = 'E';
                        w.menu_state = null;
                        h.changed = true;
                    }
                    w.readers += 1;
                    errdefer w.readers -= 1;
                    try w.syncMenu(h);
                }
                f.mode = mode;
                return .{ .kind = .Ropen, .qid = n.qid(), .iounit = s.limit - 24 };
            },
            .Tread => {
                if (f.mode == null or f.mode == 1) return failure("permission denied");
                return .{ .kind = .Rread, .data = s.read(f, t) catch |err| return failure(switch (err) {
                    error.Deleted => "deleted window",
                    error.Address => "address out of range",
                    else => "read failed",
                }) };
            },
            .Twrite => {
                if (f.mode != 1 and f.mode != 2) return failure("permission denied");
                switch (n.kind) {
                    .label => {},
                    .editout => {
                        if (n.id == 0) {
                            if (h.collection == null or h.collection_serial != f.generation) return failure("permission denied");
                        } else {
                            const w = h.get(n.id) orelse return failure("permission denied");
                            if (w.edit_output == null or w.edit_serial != f.generation) return failure("permission denied");
                        }
                        s.writeText(f, t.data) catch |err| return failure(@errorName(err));
                    },
                    // QWxdata is mode 0600 but has no xfidwrite case.
                    .xdata => return failure(std.fmt.comptimePrint("unknown qid {d} in write", .{@backingInt(Kind.xdata)})),
                    .body, .tag, .wrsel, .errors, .cons, .data => s.writeText(f, t.data) catch |err| return failure(if (err == error.Address) "address out of range" else @errorName(err)),
                    else => {
                        const w = h.get(n.id) orelse return failure("deleted window");
                        (if (n.kind == .ctl) s.control(f, w, t.data) else w.write(h, n.kind, t.data)) catch |err| return failure(switch (err) {
                            error.BadEvent => "bad event syntax",
                            error.BadControl => "ill-formed control message",
                            error.NullName => "nulls in file name",
                            error.NullDump => "nulls in dump string",
                            error.NullDumpDir => "nulls in dump directory string",
                            error.NullFont => "nulls in font string",
                            error.BadFileChar => "bad character in file name",
                            error.Dirty => "file dirty",
                            error.Deleted => "deleted window",
                            error.AlreadyLocked => "window already locked",
                            error.NotLocked => "window not locked",
                            error.Address, error.Search => "address out of range",
                            error.BadAddress => "bad address syntax",
                            else => @errorName(err),
                        });
                    },
                }
                return .{ .kind = .Rwrite, .count = @intCast(t.data.len) };
            },
            else => return failure("permission denied"),
        }
    }
};
// Each command owns a snapshot of the source window and environment.
// No file buffer or mutable GUI state is borrowed by the child process.
const Command = struct {
    const Filter = @import("sam.zig").AcmeNested.Filter;
    arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    host: *Host,
    id: u32,
    env: std.process.Environ.Map = undefined,
    bin: Str = "",
    dir: Str = "",
    output_dir: Str = "",
    local: bool = false,
    label: Str = "",
    tag_name: Str = "",
    next: ?*Command = null,
    control: @import("editorpipe.zig").Control = .{},
    text: Str = "",
    input: ?Str = null,
    replace: bool = false,
    is_filter: bool = false,
    stream_selection: bool = false,
    selection: ?Fid = null,
    redirected: bool = false,
    collecting: bool = false,
    generation: u64 = 0,
    where: Range = zero,
    ranges: []const Filter = &.{},
    original: Str = "",
    fn free(job: *Command) void {
        job.arena.deinit();
        std.heap.page_allocator.destroy(job);
    }
    fn start(h: *Host, owner: ?*Window, script: Str, address: ?Range, list: ?u8) !void {
        return startArg(h, owner, script, address, list, null);
    }
    fn startArg(h: *Host, owner: ?*Window, script: Str, address: ?Range, list: ?u8, chord_address: ?Str) !void {
        return launch(h, owner, script, address, list, chord_address, .window);
    }
    const Context = enum { window, local, header };
    fn launch(h: *Host, owner: ?*Window, script: Str, address: ?Range, list: ?u8, chord_address: ?Str, context: Context) !void {
        return launchRanges(h, owner, script, address, list, chord_address, context, &.{}, null);
    }
    fn launchRanges(h: *Host, owner: ?*Window, script: Str, address: ?Range, list: ?u8, chord_address: ?Str, context: Context, ranges: []const Filter, directory: ?Str) !void {
        const job = try prepare(h, owner, script, address, list, chord_address, context, ranges, directory);
        errdefer job.discard();
        try h.commands.concurrent(h.io, worker, .{job});
    }
    fn discard(job: *Command) void {
        const h = job.host;
        if (job.is_filter) {
            if (h.get(job.id)) |w| w.endFilter(h.a);
        }
        if (job.collecting) h.clearCollection();
        job.unlink();
        job.free();
    }
    fn prepare(h: *Host, owner: ?*Window, script: Str, address: ?Range, list: ?u8, chord_address: ?Str, context: Context, ranges: []const Filter, directory: ?Str) !*Command {
        // A row or column tag can be the only text on the desktop.
        // Run it from the process directory without inventing a file ID.
        if (owner == null and (address != null or list != null)) return error.NoWindow;
        const where = address orelse if (owner) |w| w.dot else zero;
        if (script.len == 0 or std.mem.findScalar(u8, script, 0) != null) return error.InvalidCommand;
        const parent = h.command_env orelse return error.NoCommandEnvironment;
        const job = try std.heap.page_allocator.create(Command);
        job.* = .{ .host = h, .local = context == .local, .id = if (owner) |w| w.id else 0 };
        errdefer job.free();
        const a = job.arena.allocator();
        job.env = try parent.clone(a);
        for ([_]Str{ "acmeaddr", "winid", "samfile", "%" }) |key| _ = job.env.swapRemove(key);
        if (chord_address) |value| try job.env.put("acmeaddr", value);
        // exec.c exports the numeric sentinel when no window is active.
        if (context == .header and owner == null) try job.env.put("winid", "0");
        const cwd = try std.process.currentPathAlloc(h.io, a);
        job.dir = if (directory) |dir| try std.fs.path.resolve(a, &.{ cwd, dir }) else cwd;
        if (owner) |w| {
            const name = w.tag.items[0..w.name_len];
            if (!job.local) try job.env.put("winid", w.number);
            if (context == .window) {
                try job.env.put("samfile", name);
                try job.env.put("%", name);
            }
            if (context != .header) job.dir = try std.fs.path.resolve(a, &.{ cwd, if (w.isdir) name else std.fs.path.dirname(name) orelse cwd });
            if (context == .window and (w.isdir or std.fs.path.dirname(name) != null)) job.output_dir = job.dir;
            job.generation = w.doc.generation;
        }
        const mode = script[0];
        const pipe = mode == '|' or mode == '<' or mode == '>';
        const command = if (pipe) std.mem.trimStart(u8, script[1..], " \t") else script;
        if (command.len == 0) return error.InvalidCommand;
        job.where = where;
        if (ranges.len > 0) {
            const copies = try a.alloc(Filter, ranges.len);
            for (ranges, copies, 0..) |item, *copy, i| {
                if (item.command.len == 0 and item.op != 'r' and item.op != 'w' and item.op != 'c') return error.InvalidCommand;
                if (std.mem.findScalar(u8, item.command, 0) != null) return error.InvalidCommand;
                const text = if (i != 0 and eq(copies[i - 1].command, item.command)) copies[i - 1].command else try a.dupe(u8, item.command);
                copy.* = .{ .op = item.op, .where = item.where, .command = text };
            }
            job.ranges = copies;
            job.original = try a.dupe(u8, owner.?.doc.body.items);
            var first = true;
            for (ranges) |item| {
                if (item.op == '>' or item.op == 'w') continue;
                if (first) job.where.start = item.where.start;
                job.where.end = item.where.end;
                first = false;
            }
            job.replace = !first;
            // A backwards edit can shift later addresses across the
            // original end of the selection. Replay on the full snapshot.
            if (@import("sam.zig").AcmeNested.unordered(ranges))
                job.where = .{ .start = 0, .end = job.original.len };
        } else {
            job.replace = !job.local and owner != null and (mode == '|' or mode == '<');
        }
        if (ranges.len == 0 and !job.local and (mode == '|' or mode == '>')) job.input = if (owner) |w| try a.dupe(u8, w.doc.body.items[where.start..where.end]) else "";
        const label = if (ranges.len != 0) command else script;
        const first = label[0 .. std.mem.findAny(u8, label, " \t\r\n") orelse label.len];
        job.label = try a.dupe(u8, std.fs.path.basename(first));
        job.text = try a.dupe(u8, command);
        job.bin = try a.dupe(u8, h.command_bin);
        job.is_filter = job.replace and address != null;
        // Edit filters have their own addressed editout transaction.
        job.stream_selection = job.replace and !job.is_filter and list == null;
        if (job.is_filter) try owner.?.beginFilter();
        errdefer if (job.is_filter) owner.?.endFilter(h.a);
        job.collecting = list != null;
        if (list) |op| try h.beginCollection(owner.?, op);
        errdefer if (job.collecting) h.clearCollection();
        job.tag_name = try std.mem.concat(a, u8, &.{ job.label, " " });
        const row = &h.headers[0];
        if (row.text == null) try row.init(h.a, row.contents(0));
        try row.text.?.insertSlice(h.a, 0, job.tag_name);
        row.dot = zero;
        row.origin = 0;
        job.next = h.running;
        h.running = job;
        h.active_commands += 1;
        h.changed = true;
        return job;
    }
    fn unlink(job: *Command) void {
        const h = job.host;
        var link = &h.running;
        while (link.*) |current| {
            if (current == job) {
                link.* = current.next;
                break;
            }
            link = &current.next;
        }
        h.active_commands -= 1;
        const row = &h.headers[0];
        if (row.text) |*tag| {
            if (std.mem.find(u8, tag.items, job.tag_name)) |at| {
                tag.replaceRange(h.a, at, job.tag_name.len, "") catch unreachable;
                row.dot = zero;
                row.origin = 0;
            }
        }
        h.changed = true;
    }
    fn kill(h: *Host, arguments: Str) !void {
        var names = std.mem.tokenizeAny(u8, arguments, " \t\n");
        while (names.next()) |name| {
            var found = false;
            var item = h.running;
            while (item) |job| : (item = job.next) {
                if (!eq(job.label, name)) continue;
                job.control.stop(h.io);
                found = true;
            }
            if (!found) try h.warn("Kill: no process {s}\n", .{name});
        }
    }
    const Result = @import("editorpipe.zig").Result;
    fn emit(ctx: *anyopaque, bytes: Str) anyerror!void {
        const job: *Command = @ptrCast(@alignCast(ctx));
        const h = job.host;
        try h.mutex.lock(h.io);
        defer h.mutex.unlock(h.io);
        try h.outputIn(job.id, job.output_dir, bytes);
    }
    fn streamSelection(ctx: *anyopaque, bytes: Str) anyerror!void {
        const job: *Command = @ptrCast(@alignCast(ctx));
        const h = job.host;
        try h.mutex.lock(h.io);
        defer h.mutex.unlock(h.io);
        if (!job.redirected) {
            if (h.get(job.id)) |w| {
                if (job.selection == null and w.doc.generation == job.generation and std.meta.eql(w.dot, job.where)) {
                    var f = Fid{ .node = .{ .id = job.id, .kind = .wrsel } };
                    try f.openSelection(h, w);
                    job.selection = f;
                }
                if (job.selection) |*f| {
                    if (w.doc.generation == f.generation) {
                        // Reuse 9P UTF-8 carry, backspace processing and the
                        // single undo record across arbitrary pipe chunks.
                        var session = Session{ .h = h };
                        var rest = bytes;
                        while (rest.len != 0) {
                            const n = @min(rest.len, session.buf.len - f.partial.len);
                            try session.writeText(f, rest[0..n]);
                            rest = rest[n..];
                        }
                        return;
                    }
                }
            }
            job.redirected = true;
            try h.outputIn(job.id, job.output_dir, "acme: buffer changed, filter output follows\n");
            if (job.selection) |*f| if (f.pending != 0) try h.outputIn(job.id, job.output_dir, f.partial[0..f.pending]);
        }
        if (bytes.len != 0) try h.outputIn(job.id, job.output_dir, bytes);
    }
    fn capture(job: *Command) !Result {
        if (job.ranges.len == 0) return job.captureOne(job.replace);
        const h = job.host;
        const a = job.arena.allocator();
        var log = @import("sam.zig").AcmeLog.init(a, job.original, job.where.start, job.ranges);
        var diagnostics = Io.Writer.Allocating.init(a);
        for (job.ranges) |item| {
            const r = item.where;
            if (item.op == 'c') {
                try log.replace(r, "", item.command);
                continue;
            }
            if (item.op == 'r' or item.op == 'w') {
                // Execute at this point in the command stream, so a later
                // filter can consume a write and a read sees shell effects.
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                const w = h.get(job.id) orelse return error.NoWindow;
                if (job.control.stopped or w.doc.generation != job.generation) return error.SelectionChanged;
                const arg = std.mem.trim(u8, item.command, " \t");
                const path = if (arg.len == 0) try w.path() else try std.fs.path.resolve(a, &.{ job.dir, arg });
                if (item.op == 'w') {
                    try View.writeEdit(h, w, r, path);
                    continue;
                }
                const info = try Io.Dir.cwd().statFile(h.io, path, .{});
                if (info.kind != .file) return error.NotRegularFile;
                const file = try Window.readText(h, path);
                defer h.a.free(file.text);
                try log.replace(r, "", file.text);
                continue;
            }
            job.text = item.command;
            job.input = if (item.op == '<') null else job.original[r.start..r.end];
            const result = try job.captureOne(item.op != '>');
            try diagnostics.writer.writeAll(result.diagnostics);
            if (!result.success) return .{ .diagnostics = diagnostics.written(), .status = result.status };
            if (item.op == '>') continue;
            if (job.replace) {
                // A child may write to editout as well as stdout.
                try h.mutex.lock(h.io);
                defer h.mutex.unlock(h.io);
                const w = h.get(job.id) orelse return error.NoWindow;
                if (w.doc.generation != job.generation) return error.SelectionChanged;
                try log.replace(r, if (w.edit_output) |buf| buf.items else "", result.out);
                if (w.edit_output) |*buf| buf.clearRetainingCapacity();
            }
        }
        return .{ .out = if (job.replace) try log.finish(job.where.end) else "", .diagnostics = diagnostics.written(), .success = true };
    }
    fn captureOne(job: *Command, replace: bool) !Result {
        const shell = job.env.get("acmeshell") orelse "";
        return @import("editorpipe.zig").capture(job.host.io, job.arena.allocator(), .{
            .runner = job.bin,
            .dir = job.dir,
            .env = &job.env,
            .command = job.text,
            .input = job.input,
            .stream = if (job.stream_selection)
                .{ .context = job, .emit = emit, .selection = streamSelection }
            else if (replace or job.collecting)
                null
            else
                .{ .context = job, .emit = emit },
            .shell = if (shell.len == 0) null else shell,
            .label = job.label,
            .acme_status = true,
            .discard_stdout = job.local,
            .control = &job.control,
        });
    }
    fn publish(job: *Command, captured: Result) !void {
        try job.publishOutput(captured);
        try job.host.appendOutput(job.id, job.output_dir, captured.status, .warning);
    }
    fn publishOutput(job: *Command, captured: Result) !void {
        const h = job.host;
        const w = h.get(job.id);
        if (job.stream_selection) {
            if (job.selection) |f| {
                if (w != null and w.?.doc.generation == f.generation) {
                    w.?.dot = f.output;
                    h.changed = true;
                }
            }
            return h.outputIn(job.id, job.output_dir, captured.diagnostics);
        }
        if (job.collecting) {
            errdefer h.clearCollection();
            if (!captured.success or w == null) {
                h.clearCollection();
                return h.outputIn(job.id, job.output_dir, captured.diagnostics);
            }
            try h.collect(captured.out);
            h.collection.?.done = true;
            return h.outputIn(job.id, job.output_dir, captured.diagnostics);
        }
        var result = captured;
        if (job.is_filter and w != null) {
            defer w.?.endFilter(h.a);
            const insertion = w.?.edit_output.?.items;
            if (insertion.len != 0) result.out = try std.mem.concat(job.arena.allocator(), u8, &.{ insertion, captured.out });
        }
        if (job.replace and result.success and w != null and w.?.doc.generation == job.generation) {
            if (@import("sam.zig").AcmeNested.unordered(job.ranges)) {
                const delta = View.changedSpan(job.original, result.out);
                job.where = delta.where;
                result.out = delta.bytes;
            }
            const selected = std.meta.eql(w.?.dot, job.where);
            // wrsel truncates on open and writes the output through
            // the file server. Preserve both origins in one undo step.
            w.?.join_next = false;
            try w.?.replacePair(h, job.where, result.out, 'E', 'F', false);
            if (selected) w.?.dot = .{ .start = job.where.start, .end = job.where.start + result.out.len };
            return h.outputIn(job.id, job.output_dir, result.diagnostics);
        }
        const warning: Str = if (job.replace and result.success) "acme: buffer changed, filter output follows\n" else "";
        const data = try std.mem.concat(job.arena.allocator(), u8, &.{ warning, result.out, result.diagnostics });
        try h.outputIn(job.id, job.output_dir, data);
    }
    // X and Y run the filter once per matching document. Keep the
    // processes ordered, without holding the editor mutex while they run.
    const BatchItem = struct { job: *Command, result: Result = .{} };
    fn launchBatch(h: *Host, windows: []const *Window, documents: []const @import("sam.zig").AcmeFile) !void {
        var batch: std.ArrayList(BatchItem) = .empty;
        errdefer {
            for (batch.items) |item| item.job.discard();
            batch.deinit(h.a);
        }
        try batch.ensureTotalCapacity(h.a, windows.len);
        for (windows, documents) |win, file| {
            const n = file.nested;
            if (n.op == 0) continue;
            const cmd = try std.fmt.allocPrint(h.a, "{c} {s}", .{ n.op, n.arg });
            defer h.a.free(cmd);
            const ranges = n.ranges.items;
            const job = try prepare(h, win, cmd, ranges[0].where, null, null, .window, ranges, null);
            batch.appendAssumeCapacity(.{ .job = job });
        }
        try h.commands.concurrent(h.io, batchWorker, .{ h, batch });
    }
    fn batchWorker(h: *Host, jobs: std.ArrayList(BatchItem)) Io.Cancelable!void {
        var batch = jobs;
        var complete = true;
        var buf: [256]u8 = undefined;
        for (batch.items) |*item| {
            item.result = item.job.capture() catch |err| .{
                .status = std.fmt.bufPrint(&buf, "acme: {s}\n", .{@errorName(err)}) catch "acme: command failed\n",
            };
            if (!item.result.success) {
                complete = false;
                break;
            }
        }
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        defer {
            for (batch.items) |item| item.job.discard();
            batch.deinit(h.a);
        }
        // Check every source before committing any changes.
        for (batch.items) |item| {
            const job = item.job;
            const w = h.get(job.id);
            if (job.control.stopped or w == null or w.?.doc.generation != job.generation) {
                complete = false;
                h.outputIn(job.id, job.output_dir, if (job.control.stopped) "Edit: command stopped\n" else "Edit: buffer changed\n") catch {};
                break;
            }
        }
        h.edit_serial += 1;
        for (batch.items) |item| {
            const job = item.job;
            var result = item.result;
            if (!complete) result.success = false;
            const w = h.get(job.id);
            const before = if (w) |win| win.doc.revision else 0;
            job.publish(result) catch |err| {
                std.debug.print("acme: {s}\n", .{@errorName(err)});
                continue;
            };
            if (complete and job.replace and w.?.doc.revision > before)
                w.?.doc.changes.items[w.?.doc.revision - 1].edit_group = h.edit_serial;
        }
    }

    fn worker(job: *Command) Io.Cancelable!void {
        defer job.free();
        const h = job.host;
        var buf: [256]u8 = undefined;
        const outcome = job.capture();
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        defer job.unlink();
        const result = outcome catch |err| if (err == error.Canceled) return error.Canceled else Result{ .status = std.fmt.bufPrint(&buf, "acme: {s}\n", .{@errorName(err)}) catch "acme: command failed\n" };
        const final = if (job.control.stopped) Result{ .status = std.fmt.bufPrint(&buf, "{s}: exit signal: kill\n", .{job.label}) catch "exit signal: kill\n" } else result;
        job.publish(final) catch |err| std.debug.print("acme: {s}\n", .{@errorName(err)});
    }
};

pub fn run(io: Io, a: Alloc, user: Str, env: *const std.process.Environ.Map, args: []const [:0]const u8) !u8 {
    var h = Host{ .io = io, .a = a, .user = user, .wheel_setting = env.get("mousescrollsize") };
    const cwd = try std.process.currentPathAlloc(io, a);
    defer a.free(cwd);
    defer h.deinit();
    h.native_user = try @import("ls.zig").localUser(io, a);
    defer if (h.native_user) |account| a.free(account);
    var load_file: ?Str = null;
    var explicit_font = [2]bool{ false, false };
    var rest = args;
    while (rest.len > 0 and rest[0].len > 1 and rest[0][0] == '-') {
        const arg = rest[0];
        rest = rest[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, next| switch (flag) {
            'a' => h.autoindent = true,
            'b' => h.click_focus = true,
            'D' => h.debug_threads = true,
            'r' => h.reverse_scroll = true,
            'c', 'W', 'f', 'F', 'l', 'm' => {
                const value = try @import("services.zig").value(arg[next..], &rest);
                switch (flag) {
                    'f', 'F' => {
                        const index = @intFromBool(flag == 'F');
                        h.fonts[index] = value;
                        explicit_font[index] = true;
                    },
                    'l' => load_file = value,
                    'm' => {
                        if (value.len == 0) return error.Usage;
                        h.mountpoint = value;
                    },
                    'W' => {
                        h.size = @import("imageview.zig").Size.parse(value) catch return error.Usage;
                        h.explicit_size = true;
                    },
                    'c' => {
                        const count = std.fmt.parseInt(usize, value, 10) catch return error.Usage;
                        if (count == 0) return error.Usage;
                        h.columns = count;
                    },
                    else => unreachable,
                }
                break;
            },
            else => return error.Usage,
        };
    }
    const mountpoint = if (h.mountpoint) |dir| try std.fs.path.resolve(a, &.{ cwd, dir }) else null;
    defer if (mountpoint) |dir| a.free(dir);
    h.mountpoint = mountpoint;
    var load_failure: ?anyerror = null;
    const state = if (load_file) |file| Io.Dir.cwd().readFileAlloc(io, file, a, .unlimited) catch |err| blk: {
        if (err == error.OutOfMemory) return err;
        load_failure = err;
        break :blk null;
    } else null;
    defer if (state) |data| a.free(data);
    const bin = try std.process.executableDirPathAlloc(io, a);
    defer a.free(bin);
    const runner = try std.fs.path.join(a, &.{ bin, if (@import("builtin").os.tag == .windows) "9.exe" else "9" });
    defer a.free(runner);
    h.command_bin = runner;
    h.command_env = env;
    const installed = std.fs.path.dirname(bin) orelse ".";
    h.root = env.get("PLAN9") orelse installed;
    const tabs = @import("strtol.zig").number(env.get("tabstop") orelse "4", false).value;
    h.tabstop = if (tabs == 0 or tabs > std.math.maxInt(u16)) 4 else @intCast(tabs);
    const display = env.get("PLAN9_DISPLAY") orelse "";
    const graphical = (@import("builtin").os.tag == .windows and display.len == 0) or @import("window.zig").enabled(env);
    const desktop = if (graphical and !h.explicit_size) try @import("window.zig").desktop(io, a, env) else @import("window.zig").Desktop{ .size = h.size };
    h.size = desktop.size;
    h.high_dpi = desktop.high();
    if (state) |data| {
        h.loadInitial(data) catch |err| {
            if (err == error.OutOfMemory) return err;
            load_failure = err;
        };
        if (load_failure == null) rest = &.{};
    }
    const windows = @import("builtin").os.tag == .windows;
    var main_font = try h.startupFont(0, installed, windows and !explicit_font[0]);
    defer main_font.deinit();
    var alt_font = try h.startupFont(1, installed, windows and !explicit_font[1]);
    defer alt_font.deinit();
    for ([2]*Font{ &main_font, &alt_font }, 0..) |face, i| h.tabs[i] = try h.measureTab(face);
    for (rest) |arg| {
        const path = try std.fs.path.resolve(a, &.{ cwd, arg });
        defer a.free(path);
        if (h.selfMount(path)) {
            _ = try h.create(path);
            try h.warn("will not open self mount point {s}\n", .{path});
            continue;
        }
        const info = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                _ = try h.create(path);
                continue;
            },
            else => return err,
        };
        if (info.kind == .directory) {
            const name = try std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, path, "/")});
            defer a.free(name);
            const dir = try h.create(name);
            if (graphical) try dir.getFile(&h);
        } else {
            const w = try h.create(path);
            try w.getFile(&h);
        }
    }
    // Explorer launches acme.exe without a shell or a display variable.
    // An explicit offscreen selection still runs the 9P service alone.
    if (graphical) {
        const start_directory = h.windows.items.len == 0;
        if (start_directory) {
            const name = try std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, cwd, "/")});
            defer a.free(name);
            const dir = try h.create(name);
            dir.getFile(&h) catch |err| {
                // Explorer can start Acme in a non-enumerable directory.
                std.debug.print("acme: directory: {s}\n", .{@errorName(err)});
                try dir.rename(a, "");
            };
        }
        if (load_failure) |err| try h.loadWarning(load_file.?, state, err);
        try interactive(&h, env, &main_font, &alt_font, start_directory, desktop);
        return @intFromBool(hung_up.load(.monotonic));
    }
    if (load_failure) |err| try h.loadWarning(load_file.?, state, err);
    var listener = try post.listen(io, a, user, env, "acme");
    defer listener.deinit(io);
    try service(&listener, &h);
    return 0;
}
test "selection replacement maps UTF-8 byte offsets to rune addresses" {
    var h = Host{ .a = std.testing.allocator, .io = std.testing.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("test");
    try w.write(&h, .body, "λabcd\n");
    try w.write(&h, .addr, "#1,#4");
    try w.write(&h, .ctl, "dot=addr");
    try std.testing.expectEqualStrings("abc", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.write(&h, .data, "Ω");
    try std.testing.expectEqualStrings("λΩd\n", w.doc.body.items);
    try std.testing.expectEqual(2, runes(w.doc.body.items[0..w.addr.start]));
}

const XWindow = @import("window.zig").Window;
const Frame = @import("frame.zig").Frame;
const draw = @import("draw.zig");
const Image = @import("memdraw.zig").Image;
const Font = @import("font.zig").Font;
const post = @import("post9p.zig");

fn advance(text: Str, from: usize, count: usize) usize {
    var i = from;
    for (0..count) |_| {
        const r = @import("utf.zig").decode(text[i..]) orelse break;
        i += r.width;
    }
    return i;
}
fn previous(text: Str, pos: usize) usize {
    var i = pos -| 1;
    while (i != 0 and (text[i] & 0xc0) == 0x80) i -= 1;
    return i;
}

const Plumbing = @import("acmeplumb.zig");
const View = struct {
    literal_key: bool = false,
    plumbing: ?*Plumbing = null,
    untitled: u32 = 0,
    host: *Host,
    font: *Font,
    alternate: *Font,
    top: i32,
    divider: i32 = 2,
    tick_scale: i32 = 1,
    text_gutter: i32 = gutter,
    scroll_width: i32 = 12,
    target: Image,
    warp: ?draw.Point = null,
    pointer: ?draw.Point = null,
    saved_pointer: ?struct { id: u32, point: draw.Point } = null,
    warp_del: ?u32 = null,
    compose: @import("compose.zig") = .{},
    typed: ?struct { id: u32, generation: u64, tag: bool, header: ?usize, anchor: usize, caret: usize, len: usize, cache_start: usize } = null,
    focus: u32 = 1,
    scroll_hold: ?ScrollHold = null,
    selection_scroll: ?struct { id: u32, in_tag: bool, header: ?usize, generation: u64, lines: i32, due: i64 } = null,
    anchor: ?usize = null,
    sweep: ?Sweep = null,
    sweep_press: ?XWindow.Mouse = null,
    header_sweep: ?struct { index: usize, id: u32, anchor: usize, point: usize, lookup: bool, stamp: u64, argument: ?Argument = null } = null,
    // openfile and successful searches set seltext to the body without changing
    // argtext, the previous selection used by B2-B1 chords.
    lookup_owner: ?u32 = null,
    // exec.c Snarf redirects argtext without changing seltext. Resolve
    // its live selection only when button 1 joins an Execute sweep.
    snarf_source: ?union(enum) { body: u32, tag: u32, header: usize, closed } = null,
    selection_owner: ?u32 = null,
    selection_tag: bool = false,
    selection_header: ?usize = null,
    pointer_window: ?u32 = null,
    click_time: ?u32 = null,
    double_drag: ?struct { point: draw.Point, at: usize } = null,
    last_click: ?struct { id: u32, time: u32, tag: bool, header: ?usize, retry_at: ?usize = null } = null,
    chord: bool = false,
    chord_op: u32 = 0,
    chord_change: ?struct { id: u32, generation: u64, mark_only: bool } = null,
    buttons: u32 = 0,
    primary_map: ?u32 = null,
    shift: bool = false,
    empty_press: bool = false,
    selection_buttons: u32 = 1,
    clip: @import("clipboard.zig") = .{},

    // Remember the active file in each column, even when a resize hides it.
    columns: [Dump.max_columns]u32 = @splat(0),
    widths: [Dump.max_columns]i32 = @splat(1000),
    drag: ?struct { band: Band, id: u32, column: usize, start: draw.Point, button: u32 } = null,
    ncol: usize = 1,
    selected: usize = 0,
    // activecol follows typing and button 1, independent of which file
    // is currently executing a command.
    client_column: ?usize = null,
    warning: Str = "",
    edit_reported: bool = false,
    closing: bool = false,
    prompt: Prompt = .none,
    entry: Buffer = .empty,
    cursor: usize = 0,
    tagging: bool = false,
    executing_tag: bool = false,
    header: ?usize = null,
    tag_anchor: usize = 0,

    const Argument = struct {
        id: u32,
        dot: Range,
        generation: u64,

        tag: bool,
        header: ?usize,

        fn capture(v: *View) ?Argument {
            if (v.snarf_source) |src| return switch (src) {
                .body => |id| captureWindow(v, id, false),
                .tag => |id| captureWindow(v, id, true),
                .header => |i| captureHeader(v, i),
                .closed => null,
            };
            if (v.selection_header) |i| return captureHeader(v, i);
            // textselect2 supplies argtext only after an argument
            // selection. The executing window is not a default argument.
            return captureWindow(v, v.selection_owner orelse return null, v.selection_tag);
        }
        fn captureHeader(v: *View, i: usize) Argument {
            const state = &v.host.headers[i];
            return .{ .id = 0, .dot = state.dot, .generation = std.hash.Wyhash.hash(0, state.contents(i)), .tag = true, .header = i };
        }
        fn captureWindow(v: *View, id: u32, in_tag: bool) ?Argument {
            const w = v.host.get(id) orelse return null;
            return .{ .id = w.id, .dot = if (in_tag) w.tag_dot else w.dot, .generation = Sweep.version(w, in_tag), .tag = in_tag, .header = null };
        }
        const Value = struct {
            text: Str,
            location: Str,
            path: ?Str = null,
            source: ?*Window = null,

            fn deinit(value: Value, a: Alloc) void {
                a.free(value.location);
                if (value.path) |path| a.free(path);
            }
        };
        fn resolve(arg: Argument, v: *View) !Value {
            const h = v.host;
            var owner: ?*Window = null;
            var name: Str = "";
            const text = if (arg.header) |i| blk: {
                const state = &h.headers[i];
                const content = state.contents(i);
                if (std.hash.Wyhash.hash(0, content) != arg.generation or !std.meta.eql(state.dot, arg.dot)) return error.SelectionChanged;
                break :blk content;
            } else blk: {
                const w = h.get(arg.id) orelse return error.SelectionChanged;
                if (Sweep.version(w, arg.tag) != arg.generation or !std.meta.eql(arg.dot, if (arg.tag) w.tag_dot else w.dot)) return error.SelectionChanged;
                owner = w;
                if (!arg.tag) name = w.tag.items[0..w.name_len];
                break :blk if (arg.tag) w.tag.items else w.doc.body.items;
            };
            // getarg uses the full source range for $acmeaddr. The
            // argument itself omits the address of a resolved file.
            const point = arg.dot.start == arg.dot.end;
            var r = trimUrl(text, if (point) lookupRange(text, arg.dot.start, true) else arg.dot);
            const token = text[r.start..r.end];
            const include = isInclude(text, r, point);
            // getarg uses expandfile just like B3. Validate explicit
            // selections before resolving paths, but keep the complete
            // source range for the argument text and address.
            const candidate = if (point or isUrl(token)) token else selectedFilename(token, r.end < text.len) orelse "";
            const end = addressSeparator(candidate) orelse candidate.len;
            const path = try v.resolvedPath(owner, candidate[0..end], include);
            errdefer if (path) |resolved| h.a.free(resolved);
            if (point and path == null and (include or end != 0 or token.len == 0)) r = lookupRange(text, arg.dot.start, false);
            const value = if (point) lookupSource(text[r.start..r.end]) else text[r.start..r.end];
            const q0 = runes(text[0..r.start]);
            const q1 = q0 + runes(value);
            const location = if (name.len == 0) "" else if (q0 == q1) try std.fmt.allocPrint(h.a, "{s}:#{d}", .{ name, q0 }) else try std.fmt.allocPrint(h.a, "{s}:#{d},#{d}", .{ name, q0, q1 });
            return .{ .text = value, .location = location, .path = path, .source = owner };
        }
    };
    const Sweep = struct {
        id: u32,
        in_tag: bool,
        lookup: bool,
        reverse: bool,
        anchor: usize,
        point: usize,
        stamp: u64,
        argument: ?Argument = null,

        fn version(w: *Window, in_tag: bool) u64 {
            return if (in_tag) std.hash.Wyhash.hash(0, w.tag.items) else w.doc.generation;
        }
        // mousethread tests B2 before B3 when both are down on entry.
        // textselect2 then cancels only if B3 survives the first change.
        fn isLookup(buttons: u32) bool {
            return buttons & 6 == 4;
        }
        fn start(w: *Window, in_tag: bool, pos: usize, buttons: u32, shift: bool) Sweep {
            return .{ .id = w.id, .in_tag = in_tag, .lookup = isLookup(buttons), .reverse = shift, .anchor = pos, .point = pos, .stamp = version(w, in_tag) };
        }
        fn range(s: Sweep) Range {
            return .{ .start = @min(s.anchor, s.point), .end = @max(s.anchor, s.point) };
        }
        fn op(s: Sweep) u8 {
            const code: u8 = if (!s.lookup) 'X' else if (s.reverse) 'R' else 'L';
            return if (s.in_tag) std.ascii.toLower(code) else code;
        }
        fn highlight(s: Sweep, w: *Window, in_tag: bool) ?@import("frame.zig").Sweep {
            if (w.id != s.id or in_tag != s.in_tag or s.stamp != version(w, in_tag)) return null;
            const text = if (in_tag) w.tag.items else w.doc.body.items;
            const base = if (in_tag) w.tag_origin else w.origin;
            const r = s.range();
            return .{
                .start = runes(text[base..@max(base, r.start)]),
                .end = runes(text[base..@max(base, r.end)]),
                .color = if (s.lookup) 0x006600ff else 0xaa0000ff,
            };
        }
    };
    const Prompt = enum { none, open, put, name, look, edit, run, dump };
    const row_text = "Newcol Kill Putall Dump Exit ";
    const col_text = "New Cut Paste Snarf Sort Zerox Delcol ";
    const menu = " Del Snarf |";
    const file_text = menu ++ " Look ";
    const gutter = 16;
    fn dividerBefore(v: *const View, has_next: bool) i32 {
        return if (has_next) v.divider else 0;
    }
    const Band = enum { row, column, file };

    // Painting and input routing must not create a 9P window. In
    // particular the final Del or Delcol can leave only the row tag.
    fn activeWindow(v: *View) ?*Window {
        if (v.host.get(v.focus)) |w| {
            v.selected = w.column;
            v.columns[v.selected] = w.id;
            return w;
        }
        for (v.host.windows.items) |w| if (!w.deleted) {
            v.activate(w.id);
            return w;
        };
        return null;
    }
    fn current(v: *View) !*Window {
        return v.activeWindow() orelse v.newWindow();
    }
    fn newWindow(v: *View) !*Window {
        const w = try v.host.create("");
        w.column = v.selected;
        v.activate(w.id);
        return w;
    }
    fn activate(v: *View, id: u32) void {
        const w = v.host.get(id) orelse return;
        v.ncol = @max(v.ncol, w.column + 1);
        v.host.visible_columns = v.ncol;
        v.selected = w.column;
        v.prompt = .none;
        v.tagging = false;
        v.header = null;
        v.focus = id;
        if (v.host.get(v.columns[v.selected])) |old| {
            if (old != w and old.column == v.selected) old.zoom = .normal;
        }
        v.columns[v.selected] = id;
        v.anchor = null;
    }
    fn cycle(v: *View) void {
        const order = v.host.order.items;
        const start = if (v.host.get(v.focus)) |current_window| (std.mem.findScalar(*Window, order, current_window) orelse return) + 1 else 0;
        for (0..order.len) |i| {
            const w = order[(start + i) % order.len];
            if (!w.deleted) {
                v.activate(w.id);
                return;
            }
        }
    }
    fn split(v: *View) !void {
        const before = v.ncol;
        v.addColumn();
        if (v.ncol != before) _ = try v.newWindow();
    }
    fn addColumn(v: *View) void {
        v.saved_pointer = null;
        if (v.ncol >= v.columns.len or (v.ncol > 0 and draw.Dx(v.pane(v.ncol - 1)) < 100)) {
            return;
        }
        if (v.ncol > 0) {
            // rowadd takes 40 percent of the last column, leaving every
            // previous divider in place. Freeze widths before the split.
            var widths = v.widths;
            const last = v.ncol - 1;
            for (0..last) |i| widths[i] = v.pane(i + 1).min.x - v.pane(i).min.x - v.columnBase();
            const span = draw.Dx(v.pane(last));
            const left = std.math.clamp(@divTrunc(3 * span, 5) - v.divider, 50, span - 50) + v.divider;
            widths[last] = left - v.columnBase();
            widths[v.ncol] = span - left - v.columnBase();
            v.widths = widths;
        }
        v.selected = v.ncol;
        v.ncol += 1;
        v.host.visible_columns = v.ncol;
    }
    fn percent(pos: i32, total: i32) f64 {
        return 100 * @as(f64, @floatFromInt(pos)) / @as(f64, @floatFromInt(@max(1, total)));
    }
    fn dumpBody(v: *View, w: *Window) bool {
        if (w.isdir) return false;
        if (w.doc.dirty or w.doc.stamp == null or v.hasTyping(w)) return true;
        // The first serialized view may have been marked clean through
        // ctl while another view still has unacknowledged modifications.
        for (w.doc.views.items) |peer| if (!peer.deleted and peer.dirty) return true;
        // An old stamp does not mean Load can still reopen this file.
        const name = w.tag.items[0..w.name_len];
        if (v.host.selfMount(name)) return true;
        const info = Io.Dir.cwd().statFile(v.host.io, name, .{}) catch return true;
        return info.kind != .file;
    }
    fn writeDump(v: *View, out: *Io.Writer) !void {
        const h = v.host;
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        try out.print("{s}\n{s}\n{s}\n", .{ cwd, h.defaultFont(false), h.defaultFont(true) });
        const width = draw.Dx(v.target.r);
        const height = draw.Dy(v.target.r) - v.headerHeight(0);
        for (0..v.ncol) |i| {
            const x = v.pane(i).min.x;
            try out.print("{d:>11.7}{c}", .{ percent(x, width), if (i + 1 == v.ncol) @as(u8, '\n') else ' ' });
        }
        try out.print("w {s}\n", .{h.headers[0].dumpLine(0)});
        for (0..v.ncol) |i| try out.print("c{d:>11} {s}\n", .{ i, h.headers[i + 1].dumpLine(i + 1) });
        var seen = std.AutoHashMapUnmanaged(*Document, u32).empty;
        defer seen.deinit(h.a);
        for (0..v.ncol) |i| {
            var ordinal: usize = 0;
            windows: for (h.order.items) |w| {
                if (w.deleted or w.column != i) continue;
                defer ordinal += 1;
                // rows.c omits Zerox views of external programs. Their
                // owner alone can supply the command to recreate them.
                if (w.readers != 0 and w.dump_command == null) continue;
                for (w.doc.views.items) |peer| {
                    if (peer != w and !peer.deleted and peer.readers != 0) continue :windows;
                }
                // The dump string selects the e record even when the
                // client did not open event. dumpdir alone does not.
                const source = seen.get(w.doc);
                const external = source == null and w.dump_command != null;
                if (source == null and !external) try seen.put(h.a, w.doc, w.id);
                const stored = source == null and !external and v.dumpBody(w);
                const kind: u8 = if (external) 'e' else if (source != null) 'x' else if (stored) 'F' else 'f';
                const position = if (i < v.visible() and v.columnAt(i) == i) percent(v.slot(i, w).min.y - v.headerHeight(0), height) else 0;
                const body = w.doc.body.items;
                try out.print("{c}{d:>11} {d:>11} {d:>11} {d:>11} {d:>11.7} ", .{ kind, i, if (stored) ordinal else if (external) 0 else source orelse w.id, if (external) 0 else runes(body[0..w.dot.start]), if (external) 0 else runes(body[0..w.dot.end]), @min(99.9999999, @max(0, position)) });
                if (stored) try out.print("{d:>11} ", .{runes(body)});
                if (!eq(w.fontName(h), h.defaultFont(false))) try out.writeAll(w.fontName(h));
                try out.writeByte('\n');
                try w.ctl(h, out, false);
                for (w.tag.items) |c| try out.writeByte(if (c == '\n') 0xff else c);
                try out.writeByte('\n');
                if (stored) try out.writeAll(body);
                if (external) try out.print("{s}\n{s}\n", .{ w.dump_dir orelse "", w.dump_command.? });
            }
        }
    }
    fn saveDump(v: *View, path: Str) !void {
        if (v.ncol == 0) return;
        if (path.len == 0) return error.BadName;
        const io = v.host.io;
        var dest = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
        defer dest.deinit(io);
        var buf: [8192]u8 = undefined;
        var writer = dest.file.writerStreaming(io, &buf);
        try v.writeDump(&writer.interface);
        try writer.interface.flush();
        try dest.file.sync(io);
        try dest.replace(io);
    }
    fn loadDump(v: *View, path: Str) !void {
        const h = v.host;
        const data = try Io.Dir.cwd().readFileAlloc(h.io, path, h.a, .unlimited);
        defer h.a.free(data);
        // Stage all records first, including linked Zerox views. An invalid
        // file cannot leave a half-restored row or reuse live 9P identifiers.
        var staged = Host{ .io = h.io, .a = h.a, .user = h.user, .root = h.root, .fonts = h.fonts };
        defer staged.deinit();
        staged.load(data) catch |err| {
            if (err == error.BadDumpDirectory) return h.loadWarning(path, data, err);
            return err;
        };
        var layout = View{ .host = &staged, .target = v.target, .font = v.font, .alternate = v.alternate, .top = v.top };
        layout.initialLayout(false);
        const count = staged.windows.items.len;
        try h.windows.ensureUnusedCapacity(h.a, count);
        try h.order.ensureUnusedCapacity(h.a, count);
        try h.layout.resize(h.a, h.windows.items.len + count);
        for (staged.windows.items, 0..) |w, i| {
            const id = std.math.cast(u32, h.windows.items.len + i + 1) orelse return error.TooManyWindows;
            const number = try std.fmt.allocPrint(h.a, "{d}", .{id});
            h.a.free(w.number);
            w.id = id;
            w.number = number;
        }
        if (layout.ncol >= v.ncol) {
            v.ncol = layout.ncol;
            v.widths = layout.widths;
            h.visible_columns = v.ncol;
        }
        for (&staged.headers, 0..) |*header_entry, i| if (header_entry.text != null) {
            if (h.headers[i].text) |*old| old.deinit(h.a);
            h.headers[i] = header_entry.*;
            header_entry.text = null;
        };
        for (staged.windows.items) |w| {
            h.windows.appendAssumeCapacity(w);
            h.order.appendAssumeCapacity(w);
            h.logWindow(w, "new");
            v.columns[w.column] = w.id;
        }
        staged.windows.clearRetainingCapacity();
        try h.restorePrograms(staged.programs.items);
        if (count != 0) v.activate(h.windows.items[h.windows.items.len - count].id);
        h.changed = true;
    }

    fn defaultDump(v: *View) ![]u8 {
        const h = v.host;
        const home = if (h.command_env) |env| env.get("HOME") orelse env.get("home") orelse env.get("USERPROFILE") else null;
        if (home == null or home.?.len == 0) return error.MissingHome;
        return std.fs.path.join(h.a, &.{ home.?, "acme.dump" });
    }
    fn dumpCommand(v: *View, saving: bool, file: Str) !void {
        const h = v.host;
        // The argument can point into a tag replaced during Load.
        const path = if (file.len != 0) try h.a.dupe(u8, file) else v.defaultDump() catch |err| switch (err) {
            error.MissingHome => return h.output(0, "can't find $HOME\n"),
            else => return err,
        };
        defer h.a.free(path);
        (if (saving) v.saveDump(path) else v.loadDump(path)) catch |err| {
            var buf: [256]u8 = undefined;
            const reason = Host.reason(@errorName(err), &buf);
            try h.warn("can't {s} {s}: {s}\n", .{ if (saving) @as(Str, "create dump file") else "open load file", path, reason });
        };
    }

    fn initialLayout(v: *View, start_directory: bool) void {
        defer v.host.visible_columns = v.ncol;
        const windows = v.host.windows.items;
        const count = v.host.columns orelse @max(2, (windows.len + 7) / 8);
        v.ncol = 1;
        while (v.ncol < @min(count, v.columns.len) and draw.Dx(v.pane(v.ncol - 1)) >= 100) v.addColumn();
        if (v.host.dump_starts) |starts| {
            v.ncol = count;
            const width: f64 = @floatFromInt(draw.Dx(v.target.r));
            for (0..v.ncol) |i| {
                const stop = if (i + 1 < v.ncol) starts[i + 1] else 100;
                v.widths[i] = @intFromFloat(@max(1, 10 * ((stop - starts[i]) * width / 100 - v.columnBase())));
            }
        }
        // coladd splits the previous last body for each command-line file.
        // Keep pending files outside the live stacks until their turn.
        for (windows) |w| {
            if (w.dump_id == null) w.column = v.ncol;
        }
        for (windows, 0..) |w, i| {
            if (w.dump_id != null) {
                var stop: f64 = 100;
                for (windows[i + 1 ..]) |other| if (other.column == w.column) {
                    stop = other.dump_top;
                    break;
                };
                const height: f64 = @floatFromInt(draw.Dy(v.target.r) - v.headerHeight(0));
                if (stop > w.dump_top) w.weight = @intFromFloat(@max(0, @round(10 * ((stop - w.dump_top) * height / 100 - @as(f64, @floatFromInt(v.headerHeight(0)))))));
            } else {
                const to = if (start_directory or w.scratch()) v.ncol - 1 else @min(i / 8, v.ncol - 1);
                v.placeFile(w, to, null);
            }
            if (v.columns[w.column] == 0) v.columns[w.column] = w.id;
        }
        if (windows.len != 0) v.activate(windows[0].id);
    }
    fn visible(v: *const View) usize {
        return v.ncol;
    }
    // Divide the space left after the minimum tag and text sizes
    // proportionally. Keep those proportions when the desktop resizes.
    // Only rowadd imposes a 50-pixel split limit. rowresize can make
    // columns much narrower. Reserve the gutter and divider where possible
    // while keeping a positive weight even for a minimum-width split.
    fn columnBase(v: *const View) i32 {
        return @min(v.text_gutter + v.divider, @max(0, 49 - v.divider));
    }
    fn boundary(weights: []const i32, index: usize, span: i32, minimum: i32) i32 {
        if (index == 0) return 0;
        if (index >= weights.len) return span;
        var before: i64 = 0;
        var total: i64 = 0;
        for (weights, 0..) |weight, j| {
            if (j < index) before += weight;
            total += weight;
        }
        const free = span - minimum * @as(i32, @intCast(weights.len));
        return minimum * @as(i32, @intCast(index)) + @as(i32, @intCast(@divTrunc(free * before, total)));
    }
    fn headerHeight(v: *const View, index: usize) i32 {
        _ = index;
        return v.font.height + v.divider;
    }
    fn bodyTop(v: *const View, i: usize) i32 {
        return v.headerHeight(0) + v.headerHeight(1 + v.columnAt(i));
    }
    fn pane(v: *const View, i: usize) draw.Rectangle {
        const widths = v.widths[0..v.visible()];
        const width = draw.Dx(v.target.r);
        const minimum = @min(v.columnBase(), @divTrunc(width, @as(i32, @intCast(@max(1, widths.len)))));
        return draw.Rect(boundary(widths, i, width, minimum), v.headerHeight(0), boundary(widths, i + 1, width, minimum) - v.dividerBefore(i + 1 < widths.len), v.target.r.max.y);
    }
    fn resize(v: *View, next: Image) void {
        // rowresize rebuilds the frames. textfill commits the cached
        // insertion before loading the same selection at the new width.
        if (v.typed) |typed| if (v.host.get(typed.id)) |w| v.commitTyping(w, 'M');
        v.saved_pointer = null;
        const width = draw.Dx(next.r);
        const height = draw.Dy(next.r);
        const old_width = draw.Dx(v.target.r);
        const old_height = draw.Dy(v.target.r);
        // rowresize scales the right edge of each old column, then
        // inserts the border. Keep the final edge at the desktop edge.
        var widths = v.widths;
        const minimum = v.columnBase() + 1;
        if (width != old_width and width >= minimum * @as(i32, @intCast(v.ncol)) and old_width > 0) {
            var left: i32 = 0;
            for (0..v.ncol) |i| {
                const remaining: i32 = @intCast(v.ncol - 1 - i);
                const scaled: i32 = @intCast(@divTrunc(@as(i64, v.pane(i).max.x) * width, old_width));
                const right = if (remaining == 0) width else std.math.clamp(scaled + v.divider, left + minimum, width - minimum * remaining);
                widths[i] = right - left - v.columnBase();
                left = right;
            }
        }
        // colresize scales the portion below each tag. Non-final bodies
        // end on complete text lines. The last pane retains all slack.
        for (0..v.ncol) |i| {
            const s = v.stack(i);
            if (s.len < 2) continue;
            const min_height = v.headerHeight(0);
            const reserved = min_height * @as(i32, @intCast(s.len + 1));
            const old_free = old_height - reserved;
            const new_free = height - reserved;
            if (old_free <= 0 or new_free < 2 * min_height) continue;
            const weights = v.host.layout.items(.measured);
            var left = height - v.bodyTop(i) - min_height * @as(i32, @intCast(s.len));
            for (s.windows[0 .. s.len - 1], 0..) |member, j| {
                const old = draw.Dy(v.slot(i, member));
                const extra: i32 = @intCast(@divTrunc(@as(i64, @max(0, old - min_height)) * new_free, old_free));
                const tag_height = v.fileHeight(member);
                const line = v.bodyFont(member).height;
                const rows = @divTrunc(@max(0, min_height + extra - v.divider - tag_height), line);
                const used = if (rows == 0) 0 else rows * line + tag_height + v.divider - min_height;
                weights[j] = @min(used, left) * 10;
                left -= @min(used, left);
            }
            weights[s.len - 1] = (left + v.divider) * 10;
            for (s.windows[0..s.len], 0..) |member, j| member.weight = weights[j];
        }
        v.widths = widths;
        v.target.deinit();
        v.target = next;
    }
    fn hitColumn(v: *const View, x: i32) usize {
        for (1..v.visible()) |i| if (x < v.pane(i).min.x) return i - 1;
        return v.visible() - 1;
    }
    const Stack = struct {
        windows: []*Window,
        len: usize = 0,
        active: usize = 0,
    };
    fn columnAt(v: *const View, i: usize) usize {
        _ = v;
        return i;
    }
    fn stack(v: *View, i: usize) Stack {
        var s = Stack{ .windows = v.host.layout.items(.window) };
        const col = v.columnAt(i);
        if (v.host.get(v.columns[col])) |active| {
            if (active.column == col and active.zoom == .full) {
                s.windows[0] = active;
                s.len = 1;
                return s;
            }
        }
        // Fit a tag per window and leave room for one body line in the column.
        const capacity = @min(s.windows.len, @as(usize, @intCast(@max(1, @divTrunc(v.target.r.max.y - v.bodyTop(i) - v.top, v.headerHeight(0))))));
        for (v.host.order.items) |w| {
            if (w.deleted or w.column != col) continue;
            if (s.len < capacity) {
                if (w.id == v.columns[col]) s.active = s.len;
                s.windows[s.len] = w;
                s.len += 1;
            } else if (w.id == v.columns[col]) {
                s.active = s.len - 1;
                s.windows[s.active] = w;
            }
        }
        return s;
    }
    fn slot(v: *View, i: usize, w: *Window) draw.Rectangle {
        const s = v.stack(i);
        var r = v.pane(i);
        const y = v.bodyTop(i);
        // Account for the inter-window border uniformly. The last
        // tag ends at the screen edge, with no border following it.
        const height = @max(0, r.max.y - y) + v.divider;
        var index: usize = 0;
        const weights = v.host.layout.items(.weight);
        for (s.windows[0..s.len], 0..) |member, j| {
            if (member == w) index = j;
            weights[j] = member.weight;
        }
        if (s.len > 1) {
            // Keep complete tags visible. If a share cannot fit even one
            // line, return those pixels to the active pane. A zero weight
            // records a deliberately packed tag across focus changes.
            const spare = height - v.headerHeight(0) * @as(i32, @intCast(s.len));
            var total: i64 = 0;
            for (weights[0..s.len]) |weight| total += weight;
            if (total == 0) {
                weights[s.active] = 1;
            } else {
                var reclaimed: i32 = 0;
                for (s.windows[0..s.len], 0..) |member, j| {
                    if (@as(i64, weights[j]) * spare < total * (v.bodyFont(member).height + 1)) {
                        reclaimed += weights[j];
                        weights[j] = 0;
                    }
                }
                weights[s.active] += reclaimed;
            }
        }
        r.min.y = @min(r.max.y, y + boundary(weights[0..s.len], index, height, v.headerHeight(0)));
        if (index + 1 < s.len) r.max.y = y + boundary(weights[0..s.len], index + 1, height, v.headerHeight(0)) - v.divider;
        return r;
    }
    fn fileHeight(v: *View, w: *Window) i32 {
        return @max(v.top, w.tag_height);
    }
    fn area(v: *View, i: usize, band: Band, w: ?*Window) draw.Rectangle {
        var r = switch (band) {
            .row => v.target.r,
            .column => v.pane(i),
            .file => v.slot(i, w.?),
        };
        r.max.y = r.min.y + switch (band) {
            .row => v.headerHeight(0) - v.divider,
            .column => v.headerHeight(1 + v.columnAt(i)) - v.divider,
            .file => v.fileHeight(w.?) - 1,
        };
        return r;
    }
    fn fill(v: *View, rect: draw.Rectangle, color: u32) void {
        var r = rect;
        if (!draw.rectclip(&r, v.target.r)) return;
        v.target.fillRows(r, color);
    }
    fn headerTag(v: *View, index: usize, w: ?*Window, f: *Frame, hit: ?draw.Point) !void {
        const tagstate = &v.host.headers[index];
        const text = tagstate.contents(index);
        const active = v.tagging and v.header == index;
        if (active) v.clampTag(text);
        // Keep a mouse selection on the page reached by frselect. Only
        // a keyboard caret should shift the single-line frame sideways.
        const follow = active and v.buttons == 0 and tagstate.dot.start == tagstate.dot.end;
        if (follow and v.cursor < tagstate.origin) tagstate.origin = 0;
        try f.insert(0, text[tagstate.origin..]);
        const visible_end = advance(text, tagstate.origin, f.count());
        if (follow and (v.cursor > visible_end or (v.cursor == visible_end and f.end.x >= f.r.max.x))) {
            // Row and column tags stay on one line. Scroll the text to the caret.
            var at = v.cursor;
            var room = draw.Dx(f.r) - 4;
            while (at > 0) {
                const before = previous(text, at);
                room -= try v.font.stringWidth(text[before..at]);
                if (room < 0) break;
                at = before;
            }
            tagstate.origin = at;
            _ = try f.delete(0, f.count());
            try f.insert(0, text[at..]);
        }
        const visible_text = text[tagstate.origin..];
        if (hit) |point| {
            if (v.header_sweep == null and !(active and v.buttons == v.selection_buttons)) {
                // rowwhich includes the gap after the scrollbar. The
                // frame maps a press there to its first visible rune.
                var hit_rect = f.r;
                hit_rect.min.x = (if (index == 0) v.target.r.min.x else v.pane(index - 1).min.x) + v.scroll_width;
                if (!draw.ptinrect(point, hit_rect)) return;
            }
            const at = tagstate.origin + advance(visible_text, 0, selectionPoint(f, point));
            if (v.buttons & 1 != 0) {
                if (active) {
                    v.selectionEdge(null, f, point, true);
                } else {
                    v.selection_buttons = v.buttons;
                    v.tag_anchor = at;
                }
                v.cursor = at;
                v.tagging = true;
                v.header = index;
                v.lookup_owner = null;
                v.selection_header = index;
                v.selectTag(0, index, text, at, &tagstate.dot);
                return;
            }
            if (v.buttons & 6 != 0) {
                if (v.header_sweep) |*sweep| {
                    sweep.point = at;
                } else {
                    v.header_sweep = .{ .index = index, .id = if (w) |owner| owner.id else 0, .anchor = at, .point = at, .lookup = Sweep.isLookup(v.buttons), .stamp = std.hash.Wyhash.hash(0, text) };
                }
                return;
            }
        }
        var overlay: ?@import("frame.zig").Sweep = null;
        if (v.header_sweep) |sweep| {
            if (v.sweep_press != null and sweep.index == index and sweep.stamp == std.hash.Wyhash.hash(0, text)) {
                const lo = @min(sweep.anchor, sweep.point) -| tagstate.origin;
                const hi = @max(sweep.anchor, sweep.point) -| tagstate.origin;
                overlay = .{ .start = runes(visible_text[0..lo]), .end = runes(visible_text[0..hi]), .color = if (sweep.lookup) 0x006600ff else 0xaa0000ff };
            }
        }
        if (tagstate.dot.start != tagstate.dot.end) {
            const begin = runes(visible_text[0..tagstate.dot.start -| tagstate.origin]);
            const end = runes(visible_text[0..tagstate.dot.end -| tagstate.origin]);
            f.select(begin, end);
        } else {
            const cursor = if (active) v.cursor else tagstate.dot.start;
            const pos = runes(visible_text[0..cursor -| tagstate.origin]);
            f.select(pos, pos);
        }
        try f.redraw(v.target, .{ .back = 0xeaffffff, .high = 0x9eeeeeFF, .tick_margin = true, .tick_scale = v.tick_scale, .sweep = overlay }, overlay == null and tagstate.dot.start >= tagstate.origin);
    }
    fn tag(v: *View, i: usize, band: Band, owner: ?*Window, hit: ?draw.Point) !void {
        var rect = v.area(i, band, owner);
        const left = rect.min.x;
        if (hit == null and band != .file) {
            v.fill(rect, 0xeaffff);
            if (band != .row) {
                const square = draw.Rect(left, rect.min.y, left + v.scroll_width, rect.max.y);
                v.fill(square, 0x8888cc);
            }
        } else if (hit == null) {
            // Lay out the entire command bar first. Leave one line of text
            // available where possible and never grow a collapsed pane.
            const w = owner.?;
            const slot_rect = v.slot(i, w);
            if (w.last_slot == null or !draw.eqrect(slot_rect, w.last_slot.?)) w.keep_tag_height = false;
            if (w.tag_expanded or v.warp_del == w.id) {
                rect.max.y = @max(rect.min.y + v.font.height, slot_rect.max.y - v.bodyFont(w).height - 1);
            } else if (!w.keep_tag_height) rect.max.y = rect.min.y + v.font.height;
        }
        rect.min.x = @min(rect.max.x, rect.min.x + v.text_gutter);
        var f = try Frame.init(v.host.a, v.font, rect);
        defer f.deinit();
        f.maxtab = v.host.tabs[0];
        if (band == .row and v.prompt != .none) {
            const label = switch (v.prompt) {
                .dump => "Dump ",
                .run => "Run ",
                .edit => "Edit ",
                .look => "Look ",
                .open => "Open ",
                .put => "Put ",
                .name => "Name ",
                .none => unreachable,
            };
            try f.insert(0, label);
            var start = v.cursor;
            var room = draw.Dx(rect) - try v.font.stringWidth(label) - 4;
            while (start != 0) {
                const before = previous(v.entry.items, start);
                room -= try v.font.stringWidth(v.entry.items[before..start]);
                if (room < 0) break;
                start = before;
            }
            const pos = f.count() + runes(v.entry.items[start..v.cursor]);
            try f.insert(f.count(), v.entry.items[start..]);
            f.select(pos, pos);
            try f.redraw(v.target, .{ .back = 0xeaffffff }, true);
            return;
        }
        if (band != .file) return v.headerTag(if (band == .row) 0 else 1 + v.columnAt(i), owner, &f, hit);
        const w = owner.?;
        const commands = w.tag.items;
        const visible_tag = commands[w.tag_origin..];
        try f.insert(0, visible_tag);
        if (hit == null) {
            const extra: usize = @intFromBool(std.mem.endsWith(u8, commands, "\n"));
            const rows = @max(1, @min(f.maxlines, f.nlines + extra));
            const slot_rect = v.slot(i, w);
            var height = if (w.keep_tag_height) w.tag_height else @as(i32, @intCast(rows)) * v.font.height + 1;
            const del_pos = if (v.warp_del == w.id and w.tag_origin == 0) runes(commands[0..w.name_len]) + 2 else f.count();
            // wintaglines temporarily shows just enough rows to expose
            // Del after the preceding window closes. Keep this geometry
            // until the next tag edit or resize, without changing Tagup.
            if (v.warp_del == w.id and !w.tag_expanded) {
                height = v.font.height + 1;
                if (del_pos < f.count()) height += f.pointOfChar(del_pos).y - rect.min.y;
                w.keep_tag_height = true;
            }
            rect.max.y = rect.min.y + height - 1;
            // winresize keeps the pointer in the same Text when a tag
            // gains or loses rows. Explicit look and drag targets win.
            // coladd targets the first body row before winsetname.
            // A long name can already have wrapped by the first paint.
            if (w.last_slot == null and v.warp != null and draw.eqpt(v.warp.?, v.newPointer(slot_rect.min))) {
                v.warp.?.y = rect.max.y + 3;
            }
            if (v.pointer) |pt| {
                if (v.warp == null and height != w.tag_height and w.last_slot != null and
                    draw.ptinrect(pt, w.last_slot.?) and draw.ptinrect(pt, slot_rect))
                {
                    const old_edge = w.last_slot.?.min.y + w.tag_height - 1;
                    if (pt.y < old_edge and pt.y >= rect.max.y) {
                        v.warp = draw.Pt(pt.x, rect.max.y - 3);
                    } else if (pt.y >= old_edge and pt.y < rect.max.y) {
                        v.warp = draw.Pt(pt.x, rect.max.y + 3);
                    }
                }
            }
            w.last_slot = slot_rect;
            w.tag_height = height;
            try f.setRects(rect);
            // movetodel uses the new tag geometry after the upper pane closes.
            if (v.warp_del == w.id) {
                v.warp_del = null;
                if (del_pos < f.count()) {
                    const point = f.pointOfChar(del_pos);
                    v.warp = draw.Pt(point.x + 4, point.y + v.font.height - 4);
                }
            }
            v.fill(draw.Rect(left, rect.min.y, rect.min.x, rect.max.y), 0xeaffff);
            const line = @as(i32, @intFromBool(rect.max.y < slot_rect.max.y));
            v.fill(draw.Rect(left, rect.max.y, rect.max.x, rect.max.y + line), 0x8888cc);
            // windrawbutton clips the fixed-size button image when only
            // the tag fits. Keep the inset anchored to the original image.
            const square = draw.Rect(left, rect.min.y, left + v.scroll_width, rect.min.y + v.font.height + 1);
            var visible_button = square;
            visible_button.max.y = @min(square.max.y, slot_rect.max.y);
            v.fill(visible_button, 0x8888cc);
            v.fill(draw.insetrect(square, v.divider), if (w.modified()) 0x000099 else 0xeaffff);
        }
        if (hit) |point| {
            if (v.sweep == null and !(v.tagging and v.buttons == v.selection_buttons) and !draw.ptinrect(point, rect)) {
                // The gap beside the tag square still belongs to the tag.
                if (point.x < left + v.scroll_width or point.x >= rect.min.x or point.y < rect.min.y or point.y >= rect.max.y) return;
            }
            const offset = selectionPoint(&f, point);
            const at = advance(commands, w.tag_origin, offset);
            if (v.buttons & 1 != 0) {
                v.cursor = at;
                if (v.tagging) v.selectionEdge(w, &f, point, true);
                if (!v.tagging) {
                    v.selection_buttons = v.buttons;
                    w.typing_name = null;
                    v.tag_anchor = at;
                }
                v.tagging = true;
                v.clampTag(commands);
                v.lookup_owner = null;
                v.selection_owner = w.id;
                v.selection_tag = true;
                v.selection_header = null;
                v.selectTag(w.id, null, commands, at, &w.tag_dot);
                return;
            }
            if (v.sweep) |*sweep| {
                sweep.point = at;
                return;
            }
            // Past the last glyph frcharofpt returns the tag's end.
            // B2 and B3 can expand backwards to the final word there.
            v.sweep = Sweep.start(w, true, at, v.buttons, v.shift);
            return;
        }
        const active = v.header == null and v.tagging and w.id == v.focus;
        if (active) v.clampTag(commands);
        const selection = w.tag_dot;
        const q0 = if (active and selection.start == selection.end) v.cursor else selection.start;
        const q1 = if (selection.start == selection.end) q0 else selection.end;
        const start = runes(visible_tag[0..@min(visible_tag.len, q0 -| w.tag_origin)]);
        const end = runes(visible_tag[0..@min(visible_tag.len, q1 -| w.tag_origin)]);
        f.select(start, end);
        const sweeping = if (v.sweep_press != null and v.sweep != null) v.sweep.?.highlight(w, true) else null;
        try f.redraw(v.target, .{ .back = 0xeaffffff, .high = 0x9eeeeeFF, .tick_margin = true, .tick_scale = v.tick_scale, .sweep = sweeping }, sweeping == null and q0 >= w.tag_origin and start <= f.count());
    }
    fn sortColumn(v: *View) !void {
        var list: std.ArrayList(*Window) = .empty;
        defer list.deinit(v.host.a);
        const order = v.host.order.items;
        for (order) |w| if (!w.deleted and w.column == v.selected) try list.append(v.host.a, w);
        v.saved_pointer = null;
        const members = v.stack(v.selected);
        if (members.len > 1) v.measureStack(v.selected, members);
        std.mem.sort(*Window, list.items, {}, struct {
            fn less(_: void, a: *Window, b: *Window) bool {
                return std.mem.lessThan(u8, a.tag.items[0..a.name_len], b.tag.items[0..b.name_len]);
            }
        }.less);
        var i: usize = 0;
        for (order) |*entry_ptr| {
            if (entry_ptr.*.deleted or entry_ptr.*.column != v.selected) continue;
            entry_ptr.* = list.items[i];
            i += 1;
        }
        // colsort moves each pane with its old height. Only the bottom
        // pane can retain a partial line after the reorder.
        if (members.len > 1 and members.len == list.items.len) {
            const last = list.items[list.items.len - 1];
            for (list.items[0 .. list.items.len - 1]) |w| {
                v.trimSlack(w, last);
            }
        }
    }
    fn execRune(text: Str) bool {
        const rune = (@import("utf.zig").decode(text) orelse return false).value;
        if (rune >= 128) return rune > 0xa0;
        const c: u8 = @intCast(rune);
        return word(c) or std.mem.findScalar(u8, ".-+/@<|>", c) != null;
    }
    fn executionRange(text: Str, selection: Range, where: Range) Range {
        if (where.start != where.end) return where;
        if (selection.start < selection.end and selection.start <= where.start and where.start <= selection.end) return selection;
        var r = where;
        while (r.start != 0) {
            const prev = previous(text, r.start);
            if (!execRune(text[prev..])) break;
            r.start = prev;
        }
        while (r.end < text.len and execRune(text[r.end..])) r.end = advance(text, r.end, 1);
        return r;
    }
    fn commandWord(text: Str) Str {
        const line = std.mem.trimStart(u8, text, " \t\r\n");
        return line[0 .. std.mem.findAny(u8, line, " \t\r\n") orelse line.len];
    }
    // Only local B2 gestures enter this path. Copy the selection before
    // executing it, since Edit may change its own command text.
    fn submitLocal(v: *View, w: *Window, prompt: Prompt, text: Str) !void {
        try v.requestEntry(prompt, text);
        defer v.prompt = .none;
        v.submitInteractive(w);
    }
    fn submitInteractive(v: *View, w: *Window) void {
        v.warning = "";
        v.edit_reported = false;
        v.submitEntry(w) catch |err| {
            if (v.edit_reported) return;
            v.warning = if (v.prompt == .edit) switch (err) {
                error.PatternExpected => "Edit: no address",
                error.NoPattern => "Edit: no regular expression defined",
                error.Search => "Edit: no match for regexp",
                error.Substitution => "Edit: no substitution",
                error.NoAddress => "Edit: command takes no address",
                error.Address => "Edit: address out of range",
                error.Order => "Edit: addresses out of order",
                error.BadAddress => "Edit: bad address syntax",
                error.DifferentFiles => "Edit: addresses in different files",
                else => @errorName(err),
            } else @errorName(err);
        };
    }
    fn builtin(_: *const View, text: Str) bool {
        var commands = std.mem.tokenizeScalar(u8, row_text ++ " " ++ col_text ++ file_text ++ " Delete ID Incl Indent Tab Send Font Edit Put Get Undo Redo Load Local", ' ');
        while (commands.next()) |cmd| if (eq(cmd, text) and !eq(cmd, "|")) return true;
        return false;
    }
    fn selectedCommand(v: *View, owner: ?*Window, selected: Str) !void {
        return v.selectedWithArgument(owner, selected, null);
    }
    fn selectedWithArgument(v: *View, owner: ?*Window, selected: Str, argument: ?Argument.Value) !void {
        const chord: ?Str = if (argument) |src| src.text else null;
        const line = std.mem.trimStart(u8, selected, " \t\r\n");
        if (line.len == 0) return;
        const cmd = commandWord(line);
        const text = std.mem.trimEnd(u8, line, " \t\r\n");
        // exec.c passes the complete argument to look and editcmd,
        // including spaces and newlines swept up with the command.
        const input = if (eq(cmd, "Look") or eq(cmd, "Edit")) line else text;
        const inline_arg = std.mem.trimStart(u8, input[cmd.len..], " \t\r\n");
        // exec.c passes the B2-B1 argument separately. Each builtin decides
        // which source takes precedence, even when both were supplied.
        const arg = if (inline_arg.len != 0 and (eq(cmd, "Look") or eq(cmd, "Dump") or eq(cmd, "Load")))
            inline_arg
        else
            chord orelse inline_arg;
        if (eq(cmd, "Indent")) {
            const value = if (chord != null and arg.len > 0) arg else commandWord(inline_arg);
            return v.indentCommand(owner, value);
        }
        if (eq(cmd, "Dump") or eq(cmd, "Load")) return v.dumpCommand(eq(cmd, "Dump"), arg);
        if (eq(cmd, "Local")) {
            if (arg.len != 0) try Command.launch(v.host, owner, arg, null, null, null, .local);
            return;
        }
        if (eq(cmd, "Kill")) {
            if (chord) |names| try Command.kill(v.host, names);
            return Command.kill(v.host, inline_arg);
        }
        if (eq(cmd, "Newcol")) return v.split();
        if (eq(cmd, "New")) {
            if (arg.len == 0 and inline_arg.len == 0) {
                try v.addBuffer();
                return;
            }
            const h = v.host;
            const cwd = try std.process.currentPathAlloc(h.io, h.a);
            defer h.a.free(cwd);
            const name = if (owner) |w| w.tag.items[0..w.name_len] else "";
            const dir = if (owner != null and owner.?.isdir) name else std.fs.path.dirname(name) orelse cwd;
            const column = v.selected;
            // look.c opens chorded names first. Publish warnings after
            // opening the whole batch so +Errors follows the new windows.
            var warnings = Io.Writer.Allocating.init(h.a);
            defer warnings.deinit();
            for ([_]Str{ chord orelse "", inline_arg }) |names| {
                var paths = std.mem.tokenizeAny(u8, names, " \t\r\n");
                while (paths.next()) |file| {
                    const path = try std.fs.path.resolve(h.a, &.{ cwd, dir, file });
                    defer h.a.free(path);
                    const missing = v.openPathFrom(path, owner, column, true) catch |err| {
                        var buf: [256]u8 = undefined;
                        try warnings.writer.print("can't open {s}: {s}\n", .{ path, Host.reason(@errorName(err), &buf) });
                        continue;
                    };
                    if (missing) try warnings.writer.print("can't open {s}: No such file or directory\n", .{path});
                }
            }
            if (warnings.written().len != 0) try h.output(0, warnings.written());
            return;
        }
        const w = owner orelse {
            if (eq(cmd, "Exit")) {
                try v.requestExit();
            } else if (!v.builtin(cmd)) {
                Command.start(v.host, null, text, null, null) catch |err| {
                    v.warning = @errorName(err);
                };
            }
            return;
        };
        if (eq(cmd, "Tab")) return v.tabCommand(w, if (arg.len > 0) arg else inline_arg);
        if (arg.len == 0 and chord != null and (eq(cmd, "Get") or eq(cmd, "Put") or eq(cmd, "Look"))) return;
        if (eq(cmd, "Font")) return w.fontCommand(v.host, inline_arg, chord);
        if (arg.len == 0 and v.builtin(cmd)) return v.execute(w, cmd);
        if (eq(cmd, "Get") or eq(cmd, "Put")) {
            const h = v.host;
            if (w.isdir) return;
            // getname takes expanded paths as-is. Only bare Put names
            // are promoted relative to the argument's source directory.
            const base = if (argument) |src| (if (eq(cmd, "Put") and std.fs.path.dirname(arg) == null) src.source else null) else w;
            const name = try v.editPath(base, h.a, arg);
            defer h.a.free(name);
            if (eq(cmd, "Get")) {
                w.getPath(h, name) catch |err| {
                    try w.failedGet(h, name, err);
                    return;
                };
                h.logWindow(w, "get");
            } else w.saveFile(h, name, false) catch |err| {
                try h.fileWarning(true, name, err);
            };
            return;
        }
        if (eq(cmd, "Incl")) {
            if (chord) |dir| try v.includeDirectory(w, dir);
            var paths = std.mem.tokenizeAny(u8, inline_arg, " \t\r\n");
            while (paths.next()) |dir| try v.includeDirectory(w, dir);
            return;
        }
        if (eq(cmd, "Edit")) return v.submitLocal(w, .edit, arg);
        if (eq(cmd, "Look")) return v.lookCommand(w, arg);
        if (v.builtin(cmd)) return v.execute(w, cmd);
        return v.submitLocal(w, .run, text);
    }
    fn indentCommand(v: *View, owner: ?*Window, value: Str) !void {
        const on = eq(value, "ON");
        if (on or eq(value, "OFF") or eq(value, "OF")) {
            v.host.autoindent = on;
            for (v.host.windows.items) |view| view.indent = null;
            try v.host.warn("Indent {s}\n", .{if (on) "ON" else "OFF"});
        } else if (owner) |w| {
            if (runes(value) >= 2) w.indent = eq(value, "on");
        }
    }
    fn tabCommand(v: *View, w: *Window, value: Str) !void {
        const n = if (value.len > 0 and std.ascii.isDigit(value[0])) @import("strtol.zig").atoi(value) else 0;
        if (n > 0) w.tabstop = @intCast(n) else return v.execute(w, "Tab");
    }
    fn includeDirectory(v: *View, w: *Window, dir: Str) !void {
        const h = v.host;
        w.addInclude(h, dir) catch |err| {
            const name = try v.editPath(w, h.a, dir);
            defer h.a.free(name);
            var buf: [256]u8 = undefined;
            try h.warn("{s}: {s}\n", .{ name, Host.reason(@errorName(err), &buf) });
        };
    }
    fn commandMark(v: *View) bool {
        // execute increments seq only for a selected Body. Setting dot
        // through ctl does not set seltext. Until the first sequence,
        // fileinsert still publishes edits but records no Undo deltas.
        const selected = v.lookup_owner orelse if (!v.selection_tag and v.selection_header == null) v.selection_owner else null;
        if (selected) |id| {
            if (v.host.get(id) != null) v.host.sequence_started = true;
        }
        return v.host.sequence_started;
    }
    const ClipboardAction = enum { snarf, cut, paste };
    fn bodyClipboard(v: *View, w: *Window, op: ClipboardAction, command: bool) !void {
        const where = w.dot;
        const marked = !command or op == .snarf or v.commandMark();
        if (op == .paste) {
            const data = v.clip.read(v.host.a) catch |err| {
                std.debug.print("acme: Paste: {s}\n", .{@errorName(err)});
                return;
            };
            if (data.len == 0) return;
            try v.paste(w, where, data, marked);
            w.dot.start = where.start;
            // paste changes dot, not seltext or argtext. A B1 chord
            // updates those separately in mouseChord.
        } else {
            if (where.start == where.end) return;
            v.clip.write(v.host.a, w.doc.body.items[where.start..where.end]) catch |err| {
                std.debug.print("acme: Snarf: {s}\n", .{@errorName(err)});
                return;
            };
            if (op == .snarf) v.snarf_source = .{ .body = w.id };
            if (op == .cut) {
                if (marked) try w.replace(v.host, where, "") else try w.editFrom(v.host, where, "", v.host.event_origin);
            }
        }
        try v.reveal(w);
    }
    fn windowCut(v: *View, w: *Window, cut: bool) !void {
        // exec.c cut uses seltext when the command is in that Text.
        // Otherwise prefer a body selection, then the executing window's
        // tag. The keyboard focus is independent of both selections.
        const same_window = if (v.lookup_owner) |id| id == w.id else v.selection_header == null and v.selection_owner == w.id;
        const same_text = same_window and v.executing_tag == (v.lookup_owner == null and v.selection_tag);
        const use_tag = if (same_text) v.executing_tag else w.dot.start == w.dot.end;
        if (!use_tag) return v.bodyClipboard(w, if (cut) .cut else .snarf, true);
        const dot = w.tag_dot;
        if (dot.start == dot.end) return;
        try v.clip.write(v.host.a, w.tag.items[dot.start..dot.end]);
        if (!cut) {
            v.snarf_source = .{ .tag = w.id };
            return;
        }
        _ = v.commandMark();
        _ = try w.replaceTagSelection(v.host, dot.start, dot.end, "");
    }
    fn sendSelection(v: *View, w: *Window) !void {
        // Acme Send pastes into the same window at EOF.
        const a = v.host.a;
        const body = w.doc.body.items;
        if (w.dot.start != w.dot.end) {
            try v.clip.write(a, body[w.dot.start..w.dot.end]);
            v.snarf_source = .{ .body = w.id };
        }
        const text = try v.clip.read(a);
        const marked = v.commandMark();
        try v.paste(w, .{ .start = body.len, .end = body.len }, text, marked);
        // sendx inserts the newline separately under paste's file mark.
        // Event clients distinguish it from a newline in the snarf buffer.
        if (!std.mem.endsWith(u8, w.doc.body.items, "\n")) {
            const at = w.doc.body.items.len;
            try v.pasteBlock(w, .{ .start = at, .end = at }, "\n", marked, text.len != 0);
        }
        const end = w.doc.body.items.len;
        w.dot = .{ .start = end, .end = end };
        w.last_input = end;
        try v.reveal(w);
    }
    fn execute(v: *View, w: *Window, cmd: Str) anyerror!void {
        v.warning = "";
        if (eq(cmd, "Incl")) {
            if (w.includes.items.len == 0) return;
            const paths = try std.mem.join(v.host.a, " ", w.includes.items);
            defer v.host.a.free(paths);
            return v.host.warn("{s} \n", .{paths});
        }
        if (eq(cmd, "Tab") or eq(cmd, "ID")) {
            const a = v.host.a;
            const msg = if (eq(cmd, "ID")) try std.fmt.allocPrint(a, "/mnt/acme/{d}/\n", .{w.id}) else try std.fmt.allocPrint(a, "{s}: Tab {d}\n", .{ w.tag.items[0..w.name_len], w.tabstop orelse v.host.tabstop });
            defer a.free(msg);
            return v.host.output(0, msg);
        }
        if (eq(cmd, "Indent")) return;
        if (eq(cmd, "Send")) return v.sendSelection(w) catch |err| {
            v.warning = @errorName(err);
        };
        if (eq(cmd, "Dump") or eq(cmd, "Load")) return v.dumpCommand(eq(cmd, "Dump"), "");
        if (eq(cmd, "Edit")) {
            _ = try v.beginEdit("");
            return;
        }
        if (eq(cmd, "Look")) return v.lookCommand(w, w.doc.body.items[w.dot.start..w.dot.end]);
        if (eq(cmd, "Newcol")) return v.split();
        if (eq(cmd, "Putall")) {
            // Warnings can add a window. Visit each document just once,
            // so a second view cannot confirm a refused Put in this pass.
            var seen: std.AutoHashMapUnmanaged(*Document, void) = .empty;
            defer seen.deinit(v.host.a);
            for (0..v.host.windows.items.len) |i| {
                const other = v.host.windows.items[i];
                if (other.deleted or other.name_len == 0 or other.readers != 0 or other.isdir or other.scratch()) continue;
                if (!other.doc.dirty and !v.hasTyping(other)) continue;
                if ((try seen.getOrPut(v.host.a, other.doc)).found_existing) continue;
                other.saveFile(v.host, try other.path(), true) catch |err| {
                    try v.host.fileWarning(true, other.tag.items[0..other.name_len], err);
                };
            }
            return;
        }
        if (eq(cmd, "Exit")) return v.requestExit();
        if (eq(cmd, "Sort")) return v.sortColumn();
        if (eq(cmd, "Zerox")) {
            if (w.isdir) return v.host.warn("{s} is a directory; Zerox illegal\n", .{w.tag.items[0..w.name_len]});
            const copy = v.host.zerox(w) catch |err| {
                v.warning = @errorName(err);
                return;
            };
            v.placeFile(copy, copy.column, null);
            return;
        }
        if (eq(cmd, "New")) {
            try v.addBuffer();
            return;
        }
        if (eq(cmd, "Cut") or eq(cmd, "Snarf")) return v.windowCut(w, eq(cmd, "Cut"));
        if (eq(cmd, "Paste")) return v.bodyClipboard(w, .paste, true);
        if (eq(cmd, "Undo")) return v.key(26);
        if (eq(cmd, "Redo")) return v.key(25);
        if (eq(cmd, "Put")) {
            if (w.isdir) return;
            return w.putFile(v.host) catch |err| try v.host.fileWarning(true, w.tag.items[0..w.name_len], err);
        }
        if (eq(cmd, "Get")) return w.control(v.host, "get") catch |err| {
            try w.failedGet(v.host, w.tag.items[0..w.name_len], err);
        };
        if (eq(cmd, "Font")) return w.fontCommand(v.host, "", null);
        if (eq(cmd, "Del") or eq(cmd, "Delete")) {
            v.closeFile(w, if (w.readers != 0 or eq(cmd, "Delete")) "delete" else "del") catch |err| {
                if (err != error.Dirty) v.warning = @errorName(err);
            };
            return;
        }
        if (eq(cmd, "Delcol")) return v.deleteColumn(w.column);
    }

    fn closeFile(v: *View, w: *Window, command: Str) !void {
        const column = w.column;
        const s = v.stack(column);
        const index = std.mem.findScalar(*Window, s.windows[0..s.len], w);
        if (index != null) v.measureStack(column, s);
        try w.control(v.host, command);
        if (index) |j| v.giveSpace(w, s, j);
        const saved = v.saved_pointer;
        v.saved_pointer = null;
        if (saved != null and saved.?.id == w.id) {
            v.warp = saved.?.point;
        } else if (index) |j| {
            if (j + 1 < s.len) v.warp_del = s.windows[j + 1].id;
        }
        if (v.columns[column] == w.id) v.columns[column] = 0;
        if (v.focus == w.id) v.focusAfterDelete(column);
    }

    fn focusAfterDelete(v: *View, column: usize) void {
        v.focus = 0;
        v.selected = column;
        v.tagging = false;
        v.header = null;
        v.anchor = null;
        if (v.host.get(v.columns[column])) |other| return v.activate(other.id);
        for (v.host.order.items) |other| if (!other.deleted and other.column == column) return v.activate(other.id);
        for (v.host.order.items) |other| if (!other.deleted) return v.activate(other.id);
    }

    fn requestExit(v: *View) !void {
        // Exit can also come from a row tag or the window manager when
        // an empty column has focus. Check every window in either case.
        var clean = true;
        for (0..v.host.windows.items.len) |i| {
            const w = v.host.windows.items[i];
            if (!w.deleted and !try w.canDiscard(v.host)) clean = false;
        }
        v.closing = clean;
    }

    fn deleteColumn(v: *View, column: usize) !void {
        v.saved_pointer = null;
        if (column >= v.ncol) return;
        const h = v.host;
        // A warning may append +Errors and reallocate the window list.
        // Finish both checks before removing any member of the column.
        var clean = true;
        for (0..h.windows.items.len) |i| {
            const w = h.windows.items[i];
            if (!w.deleted and w.column == column and !try w.canDiscard(h)) clean = false;
        }
        if (!clean) return;
        for (h.windows.items) |w| {
            if (w.deleted or w.column != column) continue;
            if (w.readers + w.addr_open + w.data_open == 0) continue;
            const msg = try std.fmt.allocPrint(h.a, "can't delete column; {s} is running an external command\n", .{w.tag.items[0..w.name_len]});
            defer h.a.free(msg);
            return h.output(0, msg);
        }
        for (h.windows.items) |w| {
            if (w.deleted) continue;
            if (w.column == column) try w.control(h, "delete") else if (w.column > column) w.column -= 1;
        }
        const end = v.ncol - 1;
        std.mem.copyForwards(u32, v.columns[column..end], v.columns[column + 1 .. v.ncol]);
        // rows.c rowclose widens only the next column, or the previous
        // one when removing the last. Include the freed divider, and
        // freeze pixel widths before changing the number of columns.
        if (end != 0 and draw.Dx(v.target.r) >= (v.columnBase() + 1) * @as(i32, @intCast(v.ncol))) {
            var widths = v.widths;
            var left: i32 = 0;
            for (0..v.ncol) |i| {
                const right = if (i == end) v.target.r.max.x else v.pane(i + 1).min.x;
                widths[i] = right - left - v.columnBase();
                left = right;
            }
            const neighbor = if (column == end) column - 1 else column + 1;
            widths[neighbor] += widths[column] + v.columnBase();
            v.widths = widths;
        }
        std.mem.copyForwards(i32, v.widths[column..end], v.widths[column + 1 .. v.ncol]);
        const headers = &h.headers;
        if (headers[column + 1].text) |*t| t.deinit(h.a);
        std.mem.copyForwards(Header, headers[column + 1 .. v.ncol], headers[column + 2 .. v.ncol + 1]);
        headers[v.ncol] = Header.initial(col_text.len);
        // textclose clears argtext for a deleted tag. Don't expose the
        // previous body selection or the tag that slides into its slot.
        if (v.selection_header) |i| {
            if (i == column + 1) {
                v.selection_header = null;
                v.selection_owner = null;
                v.selection_tag = false;
            } else if (i > column + 1) v.selection_header = i - 1;
        }
        if (v.snarf_source) |src| {
            if (src == .header and src.header >= column + 1) {
                v.snarf_source = if (src.header == column + 1) .closed else .{ .header = src.header - 1 };
            }
        }
        v.columns[end] = 0;
        v.widths[end] = 1000;
        v.ncol = end;
        if (v.client_column) |i| v.client_column = if (i == column) null else if (i > column) i - 1 else i;
        v.host.visible_columns = v.ncol;
        v.focusAfterDelete(@min(column, v.ncol -| 1));
    }
    fn bodyArea(v: *View, i: usize, w: *Window) draw.Rectangle {
        var rect = v.slot(i, w);
        rect.min.y = @min(rect.max.y, rect.min.y + v.fileHeight(w));
        if (draw.Dy(rect) < v.bodyFont(w).height) rect.min.y = rect.max.y;
        rect.min.x = @min(rect.max.x, rect.min.x + v.text_gutter);
        return rect;
    }
    fn bodyFont(v: *View, w: *Window) *Font {
        return if (w.custom) |custom| &custom.face else if (w.fixed) v.alternate else v.font;
    }
    fn bodyFrame(v: *View, w: *Window, rect: draw.Rectangle) !Frame {
        var f = try Frame.init(v.host.a, v.bodyFont(w), rect);
        f.maxtab = w.tabWidth(v.host);
        errdefer f.deinit();
        const text = w.doc.body.items;
        w.origin = @min(w.origin, text.len);
        const rest = text[w.origin..];
        // Even with wrapping, no more than maxlines complete lines can fit.
        const chunk = rest[0..@min(rest.len, 65536)];
        var limit: usize = 0;
        for (0..f.maxlines) |_| {
            const newline = std.mem.findScalar(u8, chunk[limit..], '\n') orelse {
                limit = chunk.len;
                break;
            };
            limit += newline + 1;
        }
        const visible_text = chunk[0..limit];
        try f.insert(0, visible_text);
        f.select(runes(visible_text[0..@min(visible_text.len, w.dot.start -| w.origin)]), runes(visible_text[0..@min(visible_text.len, w.dot.end -| w.origin)]));
        return f;
    }
    fn paneWindow(v: *View, i: usize, y: i32) ?*Window {
        const s = v.stack(i);
        if (s.len == 0) return null;
        if (y >= v.bodyTop(i)) for (s.windows[0..s.len]) |w| {
            if (y < v.slot(i, w).max.y) return w;
        };
        return s.windows[s.active];
    }
    // rowwhich and colwhich exclude borders between panes and partial
    // body rows. The scrollbar remains live over the bottom fringe.
    fn fileAt(v: *View, i: usize, point: draw.Point) ?*Window {
        if (point.y < v.bodyTop(i)) return null;
        const w = v.paneWindow(i, point.y) orelse return null;
        const r = v.slot(i, w);
        if (!draw.ptinrect(point, r)) return null;
        if (point.x >= r.min.x + v.scroll_width and point.y >= r.min.y + v.fileHeight(w) - 1) {
            const body = v.bodyArea(i, w);
            if (point.y >= body.max.y - @mod(draw.Dy(body), v.bodyFont(w).height)) return null;
        }
        return w;
    }
    fn showWarning(v: *View) !void {
        const code = v.warning;
        v.warning = "";
        if (code.len == 0 or eq(code, "Dirty") or eq(code, "NotFound")) return;
        var buf: [256]u8 = undefined;
        try v.host.warn("{s}\n", .{Host.reason(code, &buf)});
    }
    fn paint(v: *View) !void {
        if (v.ncol == 0) {
            if (v.host.error_window) |id| if (v.host.get(id) != null) v.activate(id);
        }
        const active = v.activeWindow();
        v.target.fill(if (v.ncol == 0) 0xffffffff else 0x000000ff);
        try v.tag(0, .row, active, null);
        for (0..v.visible()) |i| {
            const s = v.stack(i);
            try v.tag(i, .column, if (s.len > 0) s.windows[s.active] else active, null);
            if (s.len == 0) {
                var r = v.pane(i);
                r.min.y = v.bodyTop(i);
                v.fill(r, 0xffffff);
            }
            for (s.windows[0..s.len]) |w| {
                if (!(v.tagging and v.header == null and v.focus == w.id)) try w.checkMenu(v.host);
                try v.tag(i, .file, w, null);
                var r = v.slot(i, w);
                const body = v.bodyArea(i, w);
                w.frame_width = draw.Dx(body);
                if (w.isdir) try w.columnate(v.host, v.bodyFont(w), draw.Dx(body));
                if (draw.Dy(body) == 0) continue;
                if (w.reveal_output) {
                    try v.revealIn(w, i);
                    w.reveal_output = false;
                }
                r.min.y = body.min.y;
                v.fill(r, 0xffffea);
                var f = try v.bodyFrame(w, body);
                defer f.deinit();
                const end = advance(w.doc.body.items, w.origin, f.count());
                w.frame_end = end;
                const sweeping = if (v.sweep_press != null and v.sweep != null) v.sweep.?.highlight(w, false) else null;
                try f.redraw(v.target, .{ .back = 0xffffeaff, .high = 0xeeee9eff, .tick_margin = true, .tick_scale = v.tick_scale, .sweep = sweeping }, sweeping == null and w.dot.start >= w.origin and w.dot.start <= end);
                const top: usize = @intCast(r.min.y);
                const scale: usize = @intCast(draw.Dy(r));
                const thumb = w.thumb(f.count(), scale);
                const y0 = top + thumb.start;
                const y1 = top + thumb.end;
                r.max.x = @min(r.max.x, r.min.x + v.scroll_width);
                v.fill(r, 0x99994c);
                v.fill(draw.Rect(r.min.x, @intCast(y0), r.max.x - 1, @intCast(y1)), 0xffffea);
            }
        }
    }
    // Positions are UTF-8 byte offsets. Treat a CRLF pair as a single
    // line break even when traversing backwards from a blank line.
    fn lineEdge(text: Str, pos: usize, end: bool) usize {
        if (!end) return if (std.mem.findScalarLast(u8, text[0..pos], '\n')) |i| i + 1 else 0;
        const stop = pos + (std.mem.findScalar(u8, text[pos..], '\n') orelse return text.len);
        return if (stop > pos and text[stop - 1] == '\r') stop - 1 else stop;
    }
    // texttype never erases backwards into text above the frame.
    fn visibleEraseStart(text: Str, pos: usize, k: u32, origin: usize) usize {
        const from = if (k == 8) previous(text, pos) else eraseStart(text, pos, k);
        return @max(@min(origin, pos), from);
    }
    fn eraseStart(text: Str, pos: usize, k: u32) usize {
        if (pos == 0 or text[pos - 1] == '\n') return cursorLeft(text, pos);
        if (k == 21) return lineEdge(text, pos, false);
        // Ctrl-W skips punctuation, then consumes one alphanumeric run.
        var at = pos;
        var found = false;
        while (at > 0 and text[at - 1] != '\n') {
            const prev = cursorLeft(text, at);
            const r = @import("utf.zig").decode(text[prev..]).?.value;
            if (wordRune(r)) found = true else if (found) break;
            at = prev;
        }
        return at;
    }
    // Kleft and Kright move one rune beyond the selection. At the
    // buffer boundary texttype leaves the entire selection unchanged.
    fn arrowPosition(text: Str, selection: Range, right: bool) ?usize {
        if (right) return if (selection.end == text.len) null else advance(text, selection.end, 1);
        return if (selection.start == 0) null else previous(text, selection.start);
    }
    fn requestEntry(v: *View, prompt: Prompt, name: Str) !void {
        v.entry.clearRetainingCapacity();
        try v.entry.appendSlice(v.host.a, name);
        v.cursor = name.len;
        v.tagging = false;
        v.header = null;
        v.prompt = prompt;
    }
    fn openPath(v: *View, path: Str) !void {
        _ = try v.openPathFrom(path, v.host.get(v.focus), v.selected, false);
    }
    fn existingPath(v: *View, path: Str) ?*Window {
        return v.namedWindow(path, false);
    }
    fn namedWindow(v: *View, name: Str, exact: bool) ?*Window {
        // lookfile checks window names in column order and then follows
        // curtext. Edit b (alltofile) only considers curtext itself.
        const path = if (!exact and name.len > 1 and name[name.len - 1] == '/') name[0 .. name.len - 1] else name;
        var found: ?*Window = null;
        for (v.host.order.items) |other| {
            if (other.deleted or (found != null and found.?.column <= other.column)) continue;
            if (exact and (other.isdir or other.scratch() or other.doc.indexed() != other)) continue;
            const tagged = other.tag.items[0..other.name_len];
            const existing = if (!exact and tagged.len > 1 and tagged[tagged.len - 1] == '/') tagged[0 .. tagged.len - 1] else tagged;
            if (eq(existing, path) or (!exact and @import("builtin").os.tag == .windows and std.ascii.eqlIgnoreCase(existing, path))) found = other;
        }
        return if (found) |win| win.doc.indexed() else null;
    }
    fn lookupDirectory(w: *Window) ?Str {
        const name = w.tag.items[0..w.name_len];
        return if (std.mem.endsWith(u8, name, "/")) name else std.fs.path.dirname(name);
    }
    // dirname cleans paths relative to the tag first. Only openfile
    // prefixes the working directory, after lookfile and access.
    fn relativeLookup(v: *View, w: ?*Window, file: Str) !?Str {
        const dir = if (w) |owner| lookupDirectory(owner) orelse "" else "";
        if (file.len == 0 or std.fs.path.isAbsolute(dir) or std.fs.path.isAbsolute(file)) return null;
        const a = v.host.a;
        const buf = if (dir.len == 0) try a.dupe(u8, file) else try std.mem.concat(a, u8, &.{ dir, "/", file });
        defer a.free(buf);
        if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, buf, '\\', '/');
        return try a.dupe(u8, @import("path.zig").cleanname(buf));
    }
    // True only for a newly created buffer whose file does not exist.
    fn openPathFrom(v: *View, path: Str, source: ?*Window, column: ?usize, allow_missing: bool) !bool {
        const h = v.host;
        if (v.existingPath(path)) |other| {
            v.activate(other.id);
            return false;
        }
        if (h.selfMount(path)) return error.FileNotFound;
        if (oversizedComponent(path)) return error.NameTooLong;
        const info: ?Io.File.Stat = Io.Dir.cwd().statFile(h.io, path, .{}) catch |err| if (allow_missing and err == error.FileNotFound) null else return err;
        if (info) |s| if (s.kind != .directory and s.kind != .file) return error.NotRegularFile;
        const name = if (info != null and info.?.kind == .directory) try std.mem.concat(h.a, u8, &.{ std.mem.trimEnd(u8, path, "/"), "/" }) else null;
        defer if (name) |n| h.a.free(n);
        const opened = try h.create(name orelse path);
        errdefer {
            _ = h.windows.pop();
            _ = h.order.pop();
            opened.deinit(h.a);
        }
        if (info != null) try opened.getFile(h);
        if (source) |owner| {
            try opened.copyIncludes(h.a, owner);
            opened.indent = owner.indent;
            opened.tabstop = owner.tabstop;
        }
        v.placeFile(opened, v.newFileColumn(column), source);
        return info == null;
    }
    fn lookupRune(text: Str, file: bool) bool {
        const rune = (@import("utf.zig").decode(text) orelse return false).value;
        if (rune >= 128) return rune > 0xa0;
        const c: u8 = @intCast(rune);
        return word(c) or (file and std.mem.findScalar(u8, ".-+/:@\\", c) != null);
    }
    fn isUrl(text: Str) bool {
        return std.mem.startsWith(u8, text, "http://") or std.mem.startsWith(u8, text, "https://");
    }
    fn trimUrl(text: Str, r: Range) Range {
        // expandfile removes a single end-of-sentence period, including
        // from explicit selections. Keep the source coordinates in bytes.
        if (isUrl(text[r.start..r.end]) and text[r.end - 1] == '.') return .{ .start = r.start, .end = r.end - 1 };
        return r;
    }
    fn lookupRange(text: Str, at: usize, file: bool) Range {
        var lo = at;
        var hi = at;
        // expandfile accepts address and regexp syntax to the left of
        // the click, then validates the filename before the first colon.
        const extra = "^*?#,;[]()$";
        while (lo != 0) {
            const prev = previous(text, lo);
            if (!lookupRune(text[prev..], file) and !(file and std.mem.findScalar(u8, extra, text[prev]) != null)) break;
            lo = prev;
        }
        while (hi < text.len and lookupRune(text[hi..], file)) hi = advance(text, hi, 1);
        if (!file) return .{ .start = lo, .end = hi };
        const token = text[lo..hi];
        const url = isUrl(token);
        const colon = std.mem.findScalar(u8, token, ':') orelse token.len;
        if (!url and std.mem.findAny(u8, token[0..colon], extra) != null)
            return .{ .start = at, .end = at };

        // Skip the URL scheme or a native drive prefix. For a URL, C
        // takes the next colon or the nearest one behind the click.
        const drive = token.len >= 3 and std.ascii.isAlphabetic(token[0]) and token[1] == ':' and
            (token[2] == '/' or token[2] == '\\');
        const start = if (url) lo + colon + 1 else if (drive) lo + 3 else lo;
        var separator = std.mem.findScalarPos(u8, text[0..hi], if (url) @max(start, at) else start, ':');
        if (url and separator == null and at > start) {
            if (std.mem.findScalarLast(u8, text[start..at], ':')) |i| separator = start + i;
        }
        if (separator) |sep| {
            hi = sep;
            if (sep + 1 < text.len and std.mem.findScalar(u8, address_chars, text[sep + 1]) != null) {
                hi += 1;
                while (hi < text.len and std.mem.findScalar(u8, address_chars, text[hi]) != null) {
                    const c = text[hi];
                    hi += 1;
                    if (!url and (c == '/' or c == '?')) {
                        while (hi < text.len and text[hi] > ' ') {
                            const ch = text[hi];
                            hi += 1;
                            if (ch == '/' or (c == '?' and ch == '?')) break;
                            if (ch == '\\' and hi < text.len) hi += 1;
                        }
                    }
                }
            }
        }
        return .{ .start = lo, .end = hi };
    }
    const address_chars = "0123456789#.,;$+-/?";
    // expandfile records q1 at the first non-address character. The
    // address parser can read past it (e.g. file:/pattern/) for opening
    // the file and for the expanded name sent to an event reader.
    fn lookupSource(needle: Str) Str {
        const colon = addressSeparator(needle) orelse return needle;
        var end = colon + 1;
        while (end < needle.len and std.mem.findScalar(u8, address_chars, needle[end]) != null) end += 1;
        return needle[0..end];
    }
    // addr.c scans the address without evaluating it before look3 sends
    // a filename. Dot and dollar only start a component of a range.
    fn lookupAddress(expr: Str) Str {
        var start: usize = 0;
        var i: usize = 0;
        while (i < expr.len) : (i += 1) {
            switch (expr[i]) {
                '0'...'9', '+', '-' => {},
                ',', ';' => start = i + 1,
                '.', '$' => if (i != start) return expr[0..i],
                '#' => {
                    if (i + 1 == expr.len) return expr[0..i];
                    if (!std.ascii.isDigit(expr[i + 1])) return expr[0 .. i + 1];
                },
                '/', '?' => {
                    i += 1;
                    while (i < expr.len) : (i += 1) {
                        if (expr[i] == '\n') return expr[0..i];
                        if (expr[i] == '/') break;
                        if (expr[i] == '\\' and i + 1 < expr.len) i += 1;
                    }
                },
                else => return expr[0..i],
            }
        }
        return expr;
    }
    fn isInclude(text: Str, r: Range, point: bool) bool {
        if (r.start == 0 or text[r.start - 1] != '<') return false;
        // expandfile tests the closing bracket at q1, before parsing
        // the rest of a regexp address beyond the clicked range.
        const end = if (point) r.start + lookupSource(text[r.start..r.end]).len else r.end;
        return end < text.len and text[end] == '>';
    }
    // expandfile validates selected names too. Spaces are permitted
    // and a final colon before more text introduces an empty address.
    fn selectedFilename(raw: Str, more: bool) ?Str {
        const sep = addressSeparator(raw);
        const empty_addr = sep == null and more and raw.len > 1 and raw[raw.len - 1] == ':';
        const candidate = if (empty_addr) raw[0 .. raw.len - 1] else raw;
        const name = candidate[0 .. sep orelse candidate.len];
        var i: usize = 0;
        while (i < name.len) : (i = advance(name, i, 1)) {
            if (name[i] == ' ') continue;
            if (!lookupRune(name[i..], true)) return null;
        }
        return candidate;
    }
    fn canLookFile(v: *View, w: *Window, candidate: Str, include: bool) !bool {
        if (candidate.len == 0) return false;
        const file = candidate[0 .. addressSeparator(candidate) orelse candidate.len];
        if (file.len == 0) return !include;
        const path = try v.resolvedPath(w, file, include) orelse return false;
        v.host.a.free(path);
        return true;
    }
    // A selection can fit in a path but exceed NAME_MAX in one component.
    // Linux stat treats that errno as a bug. Windows counts UTF-16 code
    // units and can report a filesystem-specific error for long names.
    fn oversizedComponent(path: Str) bool {
        switch (@import("builtin").os.tag) {
            .linux => {
                var parts = std.mem.tokenizeScalar(u8, path, '/');
                while (parts.next()) |part| if (part.len > Io.Dir.max_name_bytes) return true;
            },
            .windows => {
                var parts = std.mem.tokenizeAny(u8, path, "/\\");
                while (parts.next()) |part| {
                    if (part.len <= std.os.windows.NAME_MAX) continue;
                    const units = std.unicode.calcWtf16LeLen(part) catch return true;
                    if (units > std.os.windows.NAME_MAX) return true;
                }
            },
            else => {},
        }
        return false;
    }
    fn lookupExists(v: *View, path: Str) !bool {
        if (v.existingPath(path) != null) return true;
        if (v.host.selfMount(path)) return false;
        if (oversizedComponent(path)) return false;
        _ = Io.Dir.cwd().statFile(v.host.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.NameTooLong => return false,
            else => return err,
        };
        return true;
    }
    fn addressSeparator(raw: Str) ?usize {
        if (isUrl(raw)) return null;
        // Do not interpret the drive prefix of C:\file or C:/file as
        // an address. A second colon can still introduce a sam address.
        const drive = raw.len >= 3 and std.ascii.isAlphabetic(raw[0]) and raw[1] == ':' and (raw[2] == '\\' or raw[2] == '/');
        const start: usize = if (drive) 3 else 0;
        const i = start + (std.mem.findScalar(u8, raw[start..], ':') orelse return null);
        if (i + 1 == raw.len or std.mem.findScalar(u8, address_chars, raw[i + 1]) == null) return null;
        return i;
    }
    const ReferenceMode = enum { prompt, lookup, literal };
    fn openReference(v: *View, raw: Str, base: Str, mode: ReferenceMode) !void {
        const h = v.host;
        const separator = if (mode == .literal) null else addressSeparator(raw);
        // Only the Open prompt tries a literal POSIX name before an
        // address. B3 has already expanded the filename in expandfile.
        if (separator == null or (mode == .prompt and @import("builtin").os.tag != .windows)) {
            const path = try std.fs.path.resolve(h.a, &.{ base, raw });
            defer h.a.free(path);
            if (v.openPath(path)) |_| return else |err| {
                if (separator == null or (err != error.FileNotFound and err != error.NotDir)) return err;
            }
        }
        const sep = separator.?;
        if (sep != 0) {
            const path = try std.fs.path.resolve(h.a, &.{ base, raw[0..sep] });
            defer h.a.free(path);
            try v.openPath(path);
        }
        const expr = lookupAddress(raw[sep + 1 ..]);
        if (expr.len != 0) try v.applyAddress(expr);
    }
    // expandfile keeps reverse only on an address without a file.
    // addr.c starts the first number or regexp going backwards.
    fn reverseAddress(a: Alloc, expr: Str) !?Str {
        if (expr.len == 0) return null;
        const number = if (expr[0] == '#') expr[1..] else expr;
        if (expr[0] != '/' and (number.len == 0 or !std.ascii.isDigit(number[0]))) return null;
        return try std.mem.concat(a, u8, &.{ ":-", expr });
    }
    fn applyAddress(v: *View, expression: Str) !void {
        const h = v.host;
        const target = try v.current();
        // Acme accepts ?pattern/ for backward addresses. sam uses matching
        // delimiters, so normalize only the terminal slash in that case.
        const backward = if (expression.len > 1 and expression[0] == '?' and expression[expression.len - 1] == '/') try h.a.dupe(u8, expression) else null;
        defer if (backward) |bytes| h.a.free(bytes);
        if (backward) |bytes| bytes[bytes.len - 1] = '?';
        target.dot = try @import("sam.zig").resolveLookAddress(h.a, target.doc.body.items, target.dot, backward orelse expression);
        try v.reveal(target);
    }
    fn replay(v: *View) !void {
        const prior = v.host.event_origin;
        defer v.host.event_origin = prior;
        const replies = &v.host.replies;
        defer replies.clearRetainingCapacity();
        for (replies.items) |event| {
            v.host.event_origin = event.origin;
            const w = v.host.get(event.id) orelse continue;
            const text = if (std.ascii.isLower(event.op)) w.tag.items else w.doc.body.items;
            if (event.q1 > runes(text)) continue;
            v.activate(w.id);
            if (event.delegated) |click| {
                if (w.doc.generation != click.generation or Sweep.version(w, true) != click.tag_version or click.command.end > text.len) continue;
                const needle = text[click.command.start..click.command.end];
                const prior_tag = v.executing_tag;
                v.executing_tag = std.ascii.isLower(click.op);
                defer v.executing_tag = prior_tag;
                if (click.argument) |argument| {
                    const src = argument.resolve(v) catch |err| switch (err) {
                        error.SelectionChanged => continue,
                        else => return err,
                    };
                    defer src.deinit(v.host.a);
                    try v.executeArgument(w, needle, src);
                } else if (std.mem.findScalar(u8, needle, 0) == null) try v.selectedCommand(w, needle);
                continue;
            }
            try v.action(w, event.op, .{ .start = advance(text, 0, event.q0), .end = advance(text, 0, event.q1) }, true);
        }
    }
    fn includePath(v: *View, w: *Window, needle: Str) !?Str {
        if (std.fs.path.isAbsolute(needle) or std.mem.startsWith(u8, needle, "./")) return null;
        const h = v.host;
        const windows = @import("builtin").os.tag == .windows;
        const dirs = w.includes.items;
        var i = dirs.len;
        while (i != 0) {
            i -= 1;
            if (try v.includeCandidate(dirs[i], needle)) |path| return path;
        }
        if (windows) {
            const plan9 = try std.fs.path.join(h.a, &.{ h.root, "include" });
            defer h.a.free(plan9);
            if (try v.includeCandidate(plan9, needle)) |path| return path;
        }
        if (windows) return null;
        for ([_]Str{ "/sys/include", "/usr/local/plan9/include", "/usr/local/include", "/usr/include" }) |dir| {
            if (try v.includeCandidate(dir, needle)) |path| return path;
        }
        if (h.command_env) |env| {
            if (env.get("objtype")) |objtype| {
                const dir = try std.fs.path.join(h.a, &.{ "/", objtype, "include" });
                defer h.a.free(dir);
                return v.includeCandidate(dir, needle);
            }
        }
        return null;
    }
    fn includeCandidate(v: *View, dir: Str, needle: Str) !?Str {
        const a = v.host.a;
        const base = if (std.fs.path.isAbsolute(dir)) null else try std.process.currentPathAlloc(v.host.io, a);
        defer if (base) |cwd| a.free(cwd);
        const path = if (base) |cwd| try std.fs.path.resolve(a, &.{ cwd, dir, needle }) else try std.fs.path.resolve(a, &.{ dir, needle });
        errdefer a.free(path);
        if (try v.lookupExists(path)) return path;
        a.free(path);
        return null;
    }
    // Expanded events keep the source coordinates but carry the full
    // filename as seen by the remote client, followed by any address.
    fn eventFilename(v: *View, w: *Window, needle: Str, literal: bool, include: bool) !?Str {
        const end = if (literal) needle.len else addressSeparator(needle) orelse needle.len;
        const path = try v.resolvedPath(w, needle[0..end], include) orelse return null;
        if (end == needle.len) return path;
        const expr = lookupAddress(needle[end + 1 ..]);
        if (expr.len == 0) return path;
        defer v.host.a.free(path);
        return try std.mem.concat(v.host.a, u8, &.{ path, ":", expr });
    }
    fn resolvedPath(v: *View, w: ?*Window, name: Str, include: bool) !?Str {
        const a = v.host.a;
        if (name.len == 0) return null;
        if (isUrl(name)) return try a.dupe(u8, name);
        if (std.mem.findAny(u8, name, "\x00\n\r") != null) return null;
        if (include) {
            if (w) |owner| if (try v.includePath(owner, name)) |path| return path;
            // includename falls back to the spelling between the brackets,
            // relative to Acme's working directory, not the source file.
            if (try v.lookupExists(name)) return try a.dupe(u8, name);
            return null;
        }
        if (try v.relativeLookup(w, name)) |relative| {
            errdefer a.free(relative);
            if (try v.lookupExists(relative)) return relative;
            a.free(relative);
            // A relative source directory is part of the client label.
            // An absolute, unsaved window in cwd cannot satisfy it.
            // Keep cwd-based lookup for untitled and bare-name buffers.
            if (w == null or lookupDirectory(w.?) != null) return null;
        }
        const path = try v.editPath(w, a, name);
        errdefer a.free(path);
        if (try v.lookupExists(path)) return path;
        a.free(path);
        return null;
    }
    fn look(v: *View, w: *Window, pos: usize) !void {
        try v.action(w, 'L', .{ .start = pos, .end = pos }, false);
    }
    fn action(v: *View, w: *Window, op: u8, where: Range, external: bool) !void {
        return v.actionWithArg(w, op, where, external, null);
    }
    fn executeArgument(v: *View, w: ?*Window, needle: Str, src: Argument.Value) !void {
        return v.commandArgument(w, needle, src, .window);
    }
    fn commandArgument(v: *View, w: ?*Window, needle: Str, src: Argument.Value, context: Command.Context) !void {
        const cmd = commandWord(needle);
        // runproc checks for a command before appending the chorded
        // argument. A blank sweep must never execute the argument alone.
        if (cmd.len == 0) return;
        const argtext = if (eq(cmd, "Look") or eq(cmd, "Kill")) src.text else src.path orelse src.text;
        if (std.mem.findScalar(u8, needle, 0) != null or std.mem.findScalar(u8, argtext, 0) != null) return error.InvalidCommand;
        for ([_]Str{ "Tab", "Indent", "Look", "Edit", "Font", "New", "Kill", "Incl", "Dump", "Load", "Put", "Get" }) |name| {
            if (eq(cmd, name)) return v.selectedWithArgument(w, needle, .{ .text = argtext, .location = src.location, .source = src.source });
        }
        var line = Io.Writer.Allocating.init(v.host.a);
        defer line.deinit();
        try line.writer.print("{s} ", .{needle});
        if (eq(cmd, "Local")) {
            try @import("flags.zig").quote(&line.writer, argtext);
            const command = std.mem.trimStart(u8, line.written(), " \t\r\n");
            const script = std.mem.trimStart(u8, command["Local".len..], " \t\r\n");
            if (script.len != 0) try Command.launch(v.host, w, script, null, null, if (src.location.len == 0) null else src.location, .local);
            return;
        }
        if (v.builtin(cmd)) {
            try line.writer.writeAll(argtext);
            return v.selectedCommand(w, line.written());
        }
        try @import("flags.zig").quote(&line.writer, argtext);
        try v.requestEntry(.run, line.written());
        defer v.prompt = .none;
        Command.launch(v.host, w, v.entry.items, null, null, if (src.location.len == 0) null else src.location, context) catch |err| {
            v.warning = @errorName(err);
        };
    }
    fn plumbDirectory(v: *View, w: ?*Window) !Str {
        // look3 sends dirname as written, except that "." and an empty
        // dirname become Acme's working directory.
        const h = v.host;
        if (try v.relativeLookup(w, ".")) |relative| {
            if (!eq(relative, ".")) return relative;
            h.a.free(relative);
            return v.editPath(null, h.a, ".");
        }
        return v.editPath(w, h.a, ".");
    }
    fn sendLook(v: *View, w: ?*Window, text: Str, r: Range) bool {
        const plumbing = v.plumbing orelse return false;
        if (!plumbing.ready.load(.acquire)) return false;
        const h = v.host;
        const dir = v.plumbDirectory(w) catch return false;
        defer h.a.free(dir);
        return plumbing.send(dir, text, r.start, r.end) catch false;
    }
    fn receiveLook(v: *View, msg: Plumbing.Message) !bool {
        if (!eq(msg.kind, "text")) return false;
        const requested = msg.lookup("action") orelse "showfile";
        const show = eq(requested, "showdata");
        if (!show and !eq(requested, "showfile")) return false;
        if (std.mem.findScalar(u8, msg.data, 0) != null or !std.unicode.utf8ValidateSlice(msg.data)) return false;
        var buf: [32]u8 = undefined;
        const name = if (show) msg.lookup("filename") orelse blk: {
            v.untitled +%= 1;
            break :blk try std.fmt.bufPrint(&buf, "Untitled-{d}", .{v.untitled});
        } else msg.data;
        if (name.len == 0 or name.len >= 32 * 1024 + 24 or std.mem.findAny(u8, name, "\x00\r\n") != null or
            std.mem.findAny(u8, msg.wdir, "\x00\r\n") != null or !std.unicode.utf8ValidateSlice(name) or !std.unicode.utf8ValidateSlice(msg.wdir)) return false;
        const h = v.host;
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        const path = try std.fs.path.resolve(h.a, &.{ cwd, msg.wdir, name });
        defer h.a.free(path);
        if (show) {
            const w = try h.create(path);
            try w.doc.body.appendSlice(h.a, msg.data);
            v.placeFile(w, v.newFileColumn(null), null);
        } else {
            _ = try v.openPathFrom(path, null, null, true);
            if (msg.lookup("addr")) |addr| if (addr.len != 0) try v.applyAddress(addr);
            try v.placeLook(true);
        }
        return true;
    }
    fn receivePlumb(v: *View, plumbing: *Plumbing) !bool {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const msg = try plumbing.next(arena.allocator()) orelse return false;
        return v.receiveLook(msg);
    }
    fn actionWithArg(v: *View, w: *Window, op: u8, where: Range, external: bool, argument: ?Argument) !void {
        v.dispatchAction(w, op, where, external, argument) catch |err| {
            if (op == 'x' or op == 'X') return err;
            return v.failedLook(err);
        };
    }
    // look.c openfile keeps the target's dot visible on a bad address
    // but suppresses the pointer jump. xfideventwrite then reads the
    // next record, even if multiple lookups failed in the same write.
    fn failedLook(v: *View, err: anyerror) !void {
        switch (err) {
            error.Address, error.Order, error.NoPattern, error.Search => {
                var buf: [256]u8 = undefined;
                try v.placeLook(false);
                try v.host.warn("{s}\n", .{Host.reason(@errorName(err), &buf)});
            },
            else => return err,
        }
    }
    fn dispatchAction(v: *View, w: *Window, op: u8, where: Range, external: bool, argument: ?Argument) !void {
        const in_tag = std.ascii.isLower(op);
        const reverse = op == 'r' or op == 'R';
        const lookup = reverse or op == 'l' or op == 'L';
        const text = if (in_tag) w.tag.items else w.doc.body.items;
        const selection = if (in_tag) w.tag_dot else w.dot;
        var lo = where.start;
        var hi = where.end;
        var literal_word = false;
        const selected_click = lo == hi and selection.start < selection.end and selection.start <= lo and lo <= selection.end;
        // Event readers receive first refusal. Never forward synthetic
        // look requests over the 9P event interface to a command-capable
        // plumber. Genuine mouse gestures may fall back to local search.
        if (lookup and !external and w.readers == 0 and v.sendLook(w, text, if (selected_click) selection else where)) return;
        if (!lookup) {
            const r = executionRange(text, selection, where);
            lo = r.start;
            hi = r.end;
        } else if (selected_click) {
            lo = selection.start;
            hi = selection.end;
        }
        var directory_entry = false;
        if (lookup and lo == hi) {
            const candidate = lookupRange(text, lo, true);
            const include = isInclude(text, candidate, true);
            literal_word = !try v.canLookFile(w, text[candidate.start..candidate.end], include);
            if (!literal_word) {
                lo = candidate.start;
                hi = candidate.end;
            }
        }
        if (lookup and w.isdir and !in_tag and (literal_word or selected_click or where.start != where.end)) {
            // Prefer expandfile's match under the pointer. A full cell
            // with spaces remains available as a fallback or selection.
            var cell = Range{ .start = lo, .end = hi };
            if (lo == hi) {
                while (cell.start > 0 and text[cell.start - 1] != '\n' and text[cell.start - 1] != '\t') cell.start -= 1;
                while (cell.end < text.len and text[cell.end] != '\n' and text[cell.end] != '\t') cell.end += 1;
            }
            const entry = text[cell.start..cell.end];
            if (addressSeparator(entry) == null) {
                if (try v.resolvedPath(w, entry, false)) |path| {
                    v.host.a.free(path);
                    directory_entry = true;
                    literal_word = false;
                    lo = cell.start;
                    hi = cell.end;
                }
            }
        }
        if (literal_word) {
            const r = lookupRange(text, lo, false);
            lo = r.start;
            hi = r.end;
        }
        if (hi == lo) return;
        if (lookup and !directory_entry) hi = trimUrl(text, .{ .start = lo, .end = hi }).end;
        const raw = text[lo..hi];
        var needle: Str = raw;
        const bracketed = lookup and !directory_entry and isInclude(text, .{ .start = lo, .end = hi }, where.start == where.end and !selected_click);
        if (lookup and !directory_entry and (selected_click or where.start != where.end) and !isUrl(raw)) {
            if (selectedFilename(raw, hi < text.len)) |candidate| {
                if (candidate.len != raw.len or addressSeparator(candidate) != null)
                    literal_word = !try v.canLookFile(w, candidate, bracketed);
                if (!literal_word) needle = candidate;
            } else literal_word = true;
        }
        const source = if (argument) |arg| try arg.resolve(v) else null;
        defer if (source) |src| src.deinit(v.host.a);
        const argtext = if (source) |src| src.path orelse src.text else "";
        if (!external and w.readers != 0) {
            // execute checks the UTF-8 byte length before publishing
            // any record. The individual event headers still count runes.
            if (argtext.len > 256) return v.host.warn("argument string too long\n", .{});
            // Publish a chord as one group. A partial event would leave the
            // client waiting for a missing expansion, argument or location.
            const queued = w.events.items.len;
            errdefer w.events.shrinkRetainingCapacity(queued);
            const filename = if (lookup and !literal_word) try v.eventFilename(w, needle, directory_entry, bracketed) else null;
            defer if (filename) |name| v.host.a.free(name);
            var flags: u8 = if (source != null) 8 else 0;
            if (lookup) {
                if (filename != null) flags |= 5 else if (!literal_word and addressSeparator(needle) == 0) flags |= 1;
            } else {
                if (v.builtin(commandWord(needle))) flags |= 1;
            }
            const expanded = lo != where.start or hi != where.end;
            const start = runes(text[0..where.start]);
            const input = text[where.start..where.end];
            try w.record(v.host, 'M', op, start, start + runes(input), flags | if (expanded) @as(u8, 2) else 0, input);
            if (expanded) {
                const q0 = runes(text[0..lo]);
                const source_text = if (lookup and where.start == where.end and !selected_click and !directory_entry) lookupSource(needle) else raw;
                try w.record(v.host, 'M', op, q0, q0 + runes(source_text), if (lookup) flags else 0, filename orelse source_text);
            }
            if (source) |src| {
                const location = src.location;
                try w.record(v.host, 'M', op, 0, 0, 0, argtext);
                try w.record(v.host, 'M', op, 0, 0, 0, location);
            }
            if (!lookup) {
                const q0 = runes(text[0..lo]);
                // Bound pending history just as for the reply queue.
                if (w.delegated.items.len == 256) _ = w.delegated.orderedRemove(0);
                try w.delegated.append(v.host.a, .{
                    .op = op,
                    .original = .{ .start = start, .end = start + runes(input) },
                    .expanded = .{ .start = q0, .end = q0 + runes(needle) },
                    .command = .{ .start = lo, .end = hi },
                    .argument = argument,
                    .generation = w.doc.generation,
                    .tag_version = Sweep.version(w, true),
                    .unread = w.events.items.len,
                });
            }
            return;
        }
        if (!lookup) {
            const prior_tag = v.executing_tag;
            v.executing_tag = in_tag;
            defer v.executing_tag = prior_tag;
            if (!external) if (source) |src| return v.executeArgument(w, needle, src);
            if (external) {
                // xfideventwrite passes inline arguments to builtins. Keep
                // these replies out of the file and process dispatchers.
                const line = std.mem.trimStart(u8, needle, " \t\r\n");
                const cmd = commandWord(line);
                const arg = std.mem.trimStart(u8, line[cmd.len..], " \t\r\n");
                // exec.c looks up the first word. These handlers ignore
                // any argument, including the rest of a swept line.
                if (eq(cmd, "Undo") or eq(cmd, "Redo") or eq(cmd, "ID")) return v.execute(w, cmd);
                if (eq(cmd, "Indent")) return v.indentCommand(w, commandWord(arg));
                if (eq(cmd, "Tab")) return v.tabCommand(w, arg);
                if (eq(cmd, "Look")) return if (arg.len == 0) v.execute(w, "Look") else v.lookCommand(w, arg);
                if (eq(cmd, "Edit")) {
                    if (!try v.beginEdit(arg)) return;
                    return v.evaluateEdit(w, std.mem.trimEnd(u8, arg, " \t\r\n"), false);
                }
                if (!v.builtin(needle) or eq(needle, "Load") or eq(needle, "Dump") or eq(needle, "Run") or eq(needle, "Send")) return;
                return v.execute(w, needle);
            }
            if (std.mem.findScalar(u8, needle, 0) != null) return;
            return v.selectedCommand(w, needle);
        }
        // A click inside a selected tag expression leaves the pointer
        // there so repeated clicks can step through the body matches.
        const jump = !(in_tag and selected_click);
        if (isUrl(needle) and !directory_entry) return v.openUrl(w, w.column, needle, jump);
        if (bracketed and !literal_word) {
            const sep = addressSeparator(needle);
            if (try v.includePath(w, needle[0 .. sep orelse needle.len])) |path| {
                defer v.host.a.free(path);
                try v.openPath(path);
                return v.placeReference(needle, sep, jump);
            }
        }
        if (!bracketed and !literal_word) {
            const sep = if (directory_entry) null else addressSeparator(needle);
            if (try v.relativeLookup(w, needle[0 .. sep orelse needle.len])) |relative| {
                defer v.host.a.free(relative);
                if (v.existingPath(relative)) |other| {
                    v.activate(other.id);
                    return v.placeReference(needle, sep, jump);
                }
            }
        }
        const h = v.host;
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        const directory = lookupDirectory(w) orelse cwd;
        const dir = try std.fs.path.resolve(h.a, &.{ cwd, directory });
        defer h.a.free(dir);
        if (!literal_word) {
            if (reverse and needle[0] == ':') {
                if (try reverseAddress(h.a, needle[1..])) |address| {
                    defer h.a.free(address);
                    try v.openReference(address, dir, .lookup);
                    return v.placeLook(jump);
                }
            }
            if (v.openReference(needle, if (bracketed) cwd else dir, if (directory_entry) .literal else .lookup)) |_| return v.placeLook(jump) else |err| {
                // A selection too long for a file name may still be searchable.
                if (err != error.FileNotFound and err != error.NotDir and err != error.NameTooLong) return err;
            }
        }
        if (try v.searchTooLong(w, needle)) {
            // look3 collapses the body selection before calling search.
            if (!in_tag) {
                const at = if (reverse) lo else hi;
                w.dot = .{ .start = at, .end = at };
            }
            return;
        }
        {
            const old_origin = w.origin;
            if (reverse) {
                const body = w.doc.body.items;
                const stop = if (in_tag) w.dot.start else lo;
                const pos = std.mem.findLast(u8, body[0..stop], needle) orelse std.mem.findLast(u8, body, needle) orelse return;
                w.dot = .{ .start = pos, .end = pos + needle.len };
            } else search(w, needle, if (in_tag) w.dot.end else hi) catch |err| switch (err) {
                // A miss ends look3 without aborting later event replies.
                error.NotFound => return,
                else => return err,
            };
            // Keep an already visible match at its current screen location.
            w.origin = old_origin;
        }
        v.lookup_owner = w.id;
        try v.showLook(jump, v.bodyFont(w).height);
    }
    fn openUrl(v: *View, source: ?*Window, column: ?usize, url: Str, jump: bool) !void {
        // Without an event reader or accepting plumber, openfile creates
        // a named, empty window. A URL has no local file to load.
        const h = v.host;
        const name = try v.editPath(null, h.a, url);
        // Keep Acme's slash-separated URL label even on Windows.
        if (@import("builtin").os.tag == .windows) std.mem.replaceScalar(u8, name, '\\', '/');
        defer h.a.free(name);
        if (v.existingPath(url) orelse v.existingPath(name)) |other| {
            v.activate(other.id);
            return v.placeLook(jump);
        }
        const opened = try h.create(name);
        if (source) |owner| {
            try opened.copyIncludes(h.a, owner);
            opened.indent = owner.indent;
            opened.tabstop = owner.tabstop;
        }
        v.placeFile(opened, v.newFileColumn(column), source);
        try v.placeLook(jump);
        try h.warn("can't open <nil>: Bad address\n", .{});
    }
    fn placeReference(v: *View, needle: Str, sep: ?usize, jump: bool) !void {
        if (sep) |at| {
            const expr = lookupAddress(needle[at + 1 ..]);
            if (expr.len != 0) try v.applyAddress(expr);
        }
        try v.placeLook(jump);
    }
    fn placeLook(v: *View, jump: bool) !void {
        v.lookup_owner = (try v.current()).id;
        // openfile offsets the pointer by the default font height.
        // A local search in look3 uses the matching frame's font.
        try v.showLook(jump, v.font.height);
    }
    fn showLook(v: *View, jump: bool, pointer_height: i32) !void {
        const target = try v.current();
        try v.reveal(target);
        if (!jump) return;
        const body = v.bodyArea(@min(v.selected, v.visible() - 1), target);
        if (draw.Dx(body) <= 0 or draw.Dy(body) <= 0) return;
        var f = try v.bodyFrame(target, body);
        defer f.deinit();
        const point = f.pointOfChar(f.p0);
        if (!draw.ptinrect(point, body)) return;
        v.warp = draw.Pt(@min(body.max.x - 1, point.x + 4), @min(body.max.y - 1, point.y + @max(0, pointer_height - 4)));
    }
    // edit.c and look.c both reserve space for two copies in RBUFSIZE.
    const max_argument_runes = buffer_runes / 2;
    fn beginEdit(v: *View, script: Str) !bool {
        // exec.c increments seq before editcmd checks the script length.
        v.host.sequence_started = true;
        if (script.len == 0) return false;
        if (script.len <= max_argument_runes or runes(script) <= max_argument_runes) return true;
        try v.host.warn("string too long\n", .{});
        return false;
    }
    fn searchTooLong(v: *View, w: *Window, needle: Str) !bool {
        // A pattern longer than the body is a silent miss before this check.
        if (needle.len <= max_argument_runes) return false;
        const n = runes(needle);
        if (n <= max_argument_runes or n > runes(w.doc.body.items)) return false;
        try v.host.warn("string too long\n", .{});
        return true;
    }
    fn lookCommand(v: *View, w: *Window, needle: Str) !void {
        if (needle.len == 0 or try v.searchTooLong(w, needle)) return;
        const old = w.origin;
        search(w, needle, w.dot.end) catch return;
        v.lookup_owner = w.id;
        w.origin = old;
        try v.reveal(w);
    }
    fn search(w: *Window, needle: Str, start: usize) !void {
        if (needle.len == 0) return error.EmptySearch;
        const text = w.doc.body.items;
        const match = if (std.mem.find(u8, text[start..], needle)) |at| start + at else std.mem.find(u8, text, needle) orelse return error.NotFound;
        w.dot = .{ .start = match, .end = match + needle.len };
        w.origin = backLines(text, match, 1);
    }
    fn editStatus(v: *View, w: *Window, source: *Window) !void {
        const h = v.host;
        const msg = try std.fmt.allocPrint(h.a, "{c}+{c} {s}\n", .{
            if (w.modified()) @as(u8, '\'') else ' ',
            if (w.doc == source.doc) @as(u8, '.') else ' ',
            w.tag.items[0..w.name_len],
        });
        defer h.a.free(msg);
        try h.output(0, msg);
    }
    fn editPath(v: *View, owner: ?*Window, a: Alloc, file: Str) ![]u8 {
        return v.editPathAt(if (owner) |w| w.tag.items[0..w.name_len] else "", a, file);
    }
    fn editPathAt(v: *View, name: Str, a: Alloc, file: Str) ![]u8 {
        const cwd = try std.process.currentPathAlloc(v.host.io, a);
        defer a.free(cwd);
        const dir = if (std.mem.endsWith(u8, name, "/")) name else std.fs.path.dirname(name) orelse cwd;
        return std.fs.path.resolve(a, &.{ cwd, dir, file });
    }
    fn editFileCommand(v: *View, w: *Window, script: Str) !bool {
        const h = v.host;
        const line = std.mem.trim(u8, script, " \t");
        if (line.len == 0) return false;
        const arg = std.mem.trimStart(u8, line[1..], " \t");
        switch (line[0]) {
            'u' => {
                const redo = std.mem.startsWith(u8, arg, "-");
                const digits = if (redo) arg[1..] else arg;
                var n = if (digits.len == 0) @as(usize, 1) else try std.fmt.parseInt(usize, digits, 10);
                while (n != 0) : (n -= 1) {
                    const revision = w.doc.revision;
                    try w.history(h, redo);
                    if (revision == w.doc.revision) break;
                }
                w.origin = backLines(w.doc.body.items, w.dot.start, 1);
                return true;
            },
            'b' => {
                if (line.len > 1 and !std.ascii.isWhitespace(line[1])) return error.Command;
                w.doc.current = w;
                const other = v.namedWindow(arg, true) orelse {
                    try h.warn("Edit: no such file\"{s}\"\n", .{arg});
                    v.edit_reported = true;
                    return error.FileNotFound;
                };
                try v.editStatus(other, w);
                v.activate(other.id);
                return true;
            },
            else => return false,
        }
    }
    fn editCommand(v: *View, w: *Window, script: Str) !void {
        if (try v.editFileCommand(w, script)) return;
        try v.evaluateEdit(w, script, true);
    }
    fn rememberEditPattern(h: *Host, pattern: Str) !void {
        if (!eq(h.edit_pattern.items, pattern)) {
            try h.edit_pattern.ensureTotalCapacity(h.a, pattern.len);
            h.edit_pattern.clearRetainingCapacity();
            h.edit_pattern.appendSliceAssumeCapacity(pattern);
        }
    }
    fn evaluateEdit(v: *View, w: *Window, script: Str, local: bool) !void {
        const h = v.host;
        var arena = std.heap.ArenaAllocator.init(h.a);
        defer arena.deinit();
        const sam = @import("sam.zig");
        const a = arena.allocator();
        var windows: std.ArrayList(*Window) = .empty;
        // cmdexec makes the calling text current for its file. Other
        // documents contribute only their current view to allmatchfile
        // and alllooper, including its independent Zerox selection.
        if (script.len != 0) w.doc.current = w;
        try windows.append(a, w);
        if (std.mem.findAny(u8, script, "XYf\"") != null) {
            for (h.windows.items) |other| {
                if (other.deleted or other.isdir or other.scratch()) continue;
                if (other.doc == w.doc or other.doc.indexed() != other) continue;
                try windows.append(a, other);
            }
        }
        const buffers = try a.alloc(sam.AcmeFile, windows.items.len);
        for (windows.items, buffers) |win, *f| {
            f.* = .{ .name = win.tag.items[0..win.name_len], .text = win.doc.body.items, .dot = win.dot, .dirty = win.modified(), .views = 0 };
            for (win.doc.views.items) |view| if (!view.deleted) {
                f.views += 1;
            };
        }
        var pattern: Str = h.edit_pattern.items;
        var output = Io.Writer.Allocating.init(a);
        const evaluated = sam.editAcme(h.io, a, h.a, buffers, script, &pattern, local, &output);
        try rememberEditPattern(h, pattern);
        const result = output.written();
        evaluated catch |err| {
            // Print and position reports are independent of the edit log.
            try h.output(0, result);
            switch (err) {
                error.AcmeMarkAddress => return h.output(0, "Edit: can't handle '\n"),
                error.AcmeMarkCommand => return h.output(0, "Edit: unknown command k\n"),
                error.AcmePosition => return h.output(0, "Edit: newline expected\n"),
                else => return err,
            }
        };
        // Collect the operands per file. Addresses in each file refer to
        // its original contents, even when an earlier read changes length.
        var first: ?usize = null;
        var count: usize = 0;
        var shell = false;
        for (buffers, 0..) |f, i| {
            if (f.nested.op == 0) continue;
            if (first) |prev| {
                if ((buffers[prev].nested.op == 'e') != (f.nested.op == 'e')) return error.MixedCommands;
            } else first = i;
            shell = shell or f.nested.hasShell();
            count += 1;
        }
        if (first) |i| {
            const nested = buffers[i].nested;
            if (nested.op == 'e') return v.reloadEdit(a, windows.items, buffers, result);
            if (shell) {
                try h.output(0, result);
                if (count > 1) return Command.launchBatch(h, windows.items, buffers);
                const cmd = try std.fmt.allocPrint(a, "{c} {s}", .{ nested.op, nested.arg });
                const ranges = nested.ranges.items;
                return Command.launchRanges(h, windows.items[i], cmd, ranges[0].where, null, null, .window, ranges, null);
            }
            for (windows.items, buffers) |win, *f| {
                const ops = f.nested.ranges.items;
                if (ops.len == 0) continue;
                if (count == 1 and ops.len == 1) {
                    const op = ops[0];
                    const staged = if (eq(win.tag.items[0..win.name_len], f.name)) null else f.name;
                    try v.editFileNamed(win, op.where, try std.fmt.allocPrint(a, "{c} {s}", .{ op.op, op.command }), staged, result[0..op.output_end]);
                    return h.output(0, result);
                }
                var log = sam.AcmeLog.init(a, f.text, 0, ops);
                var contents: ?[]u8 = null;
                defer if (contents) |data| h.a.free(data);
                var previous_path: Str = "";
                var replaced = false;
                for (ops) |op| {
                    const name = std.mem.trim(u8, op.command, " \t");
                    const r = op.where;
                    if (op.op == 'w') {
                        // Writes see the original document. A later read
                        // must see the just-written contents on disk.
                        try v.editFileIO(win, r, try std.mem.concat(a, u8, &.{ "w ", name }));
                        // An unnamed document adopts the first write's path.
                        f.name = win.tag.items[0..win.name_len];
                        if (contents) |data| h.a.free(data);
                        contents = null;
                        continue;
                    }
                    replaced = true;
                    // A loop can use one file thousands of times.
                    if (op.op == 'r' and (contents == null or !eq(name, previous_path))) {
                        // Resolve each read against this file's staged tag.
                        // No tag or text changes until every input succeeds.
                        const path = if (name.len == 0) f.name else try v.editPathAt(f.name, a, name);
                        if (name.len != 0) try warnDuplicate(h, win, path);
                        const file = try v.readEdit(path, result[0..op.output_end]);
                        if (contents) |data| h.a.free(data);
                        contents = file.text;
                        previous_path = name;
                    }
                    try log.replace(r, "", if (op.op == 'c') op.command else contents.?);
                }
                if (!replaced) continue;
                f.text = try log.finish(f.text.len);
                f.dot = log.dot;
            }
        }
        h.edit_serial += 1;
        for (windows.items, buffers) |win, f| {
            const before = win.doc.revision;
            if (!eq(win.tag.items[0..win.name_len], f.name)) {
                try win.changeName(h, f.name);
                win.doc.setDirty(true);
            }
            if (!eq(win.doc.body.items, f.text) or !std.meta.eql(win.dot, f.dot)) try applyEdit(h, win, f);
            // One Edit may change a document's name and body together.
            for (win.doc.changes.items[before..win.doc.revision], 0..) |*change, i| {
                change.continued = i != 0;
                if (windows.items.len > 1) change.edit_group = h.edit_serial;
            }
        }
        try h.output(0, result);
    }
    // Limit undo and event records to the changed span. Never split a
    // UTF-8 rune at either end, even if two runes share a byte prefix.
    fn changedSpan(old: Str, new: Str) struct { where: Range, bytes: Str } {
        var lo = std.mem.indexOfDiff(u8, old, new) orelse return .{ .where = zero, .bytes = "" };
        while (lo > 0 and lo < old.len and old[lo] & 0xc0 == 0x80) lo -= 1;
        var tail: usize = 0;
        while (tail < @min(old.len, new.len) - lo and old[old.len - 1 - tail] == new[new.len - 1 - tail]) tail += 1;
        while (tail > 0 and old[old.len - tail] & 0xc0 == 0x80) tail -= 1;
        return .{ .where = .{ .start = lo, .end = old.len - tail }, .bytes = new[lo .. new.len - tail] };
    }
    // textdelete collapses points in the replaced range to its start.
    // textinsert moves only points strictly beyond the insertion point.
    fn adjustEditSelections(w: *Window, where: Range, n: usize) void {
        for (w.doc.views.items) |peer| {
            if (peer.deleted) continue;
            if (peer.dot.start == where.start + n) peer.dot.start = where.start;
            if (peer.dot.end == where.start + n) peer.dot.end = where.start;
        }
    }
    fn applyEdit(h: *Host, w: *Window, result: @import("sam.zig").AcmeFile) !void {
        const old = w.doc.body.items;
        if (!eq(old, result.text)) {
            const delta = changedSpan(old, result.text);
            try w.replace(h, delta.where, delta.bytes);
            adjustEditSelections(w, delta.where, delta.bytes.len);
        }
        w.dot = result.dot;
        w.origin = backLines(w.doc.body.items, w.dot.start, 1);
    }
    fn editFiles(v: *View, w: *Window, op: u8, list: Str) !void {
        const h = v.host;
        if (list.len == 0) {
            if (op == 'B') {
                try h.output(0, "Edit: no file name given\n");
                v.edit_reported = true;
                return error.NoName;
            }
            return v.execute(w, "Del");
        }
        // D can remove its source window before processing the next name.
        const dir = try v.editPath(w, h.a, ".");
        defer h.a.free(dir);
        var names = std.mem.tokenizeAny(u8, list, " \r\n\t");
        var item = names.next();
        if (item == null and op == 'B') {
            v.selected = w.column;
            try v.addBuffer();
            return;
        }
        while (true) {
            const path = try std.fs.path.resolve(h.a, &.{ dir, item orelse "" });
            defer h.a.free(path);
            if (op == 'B') {
                _ = try v.openPathFrom(path, w, w.column, true);
                const opened = v.activeWindow() orelse return error.NoFile;
                v.lookup_owner = null;
                v.selection_owner = opened.id;
                v.selection_tag = false;
                v.selection_header = null;
                try v.reveal(opened);
            } else {
                const wanted: Str = if (item == null) "" else path;
                const other = v.existingPath(wanted) orelse return error.FileNotFound;
                try other.control(h, if (other.readers != 0) "delete" else "del");
            }
            item = names.next();
            if (item == null) break;
        }
        _ = v.activeWindow();
    }
    fn finishCollection(v: *View) !void {
        const h = v.host;
        const c = h.collection orelse return;
        // Upstream waits for the editout writer even after the process exits.
        if (!c.done or h.editout_busy) return;
        defer h.clearCollection();
        const w = h.get(c.source) orelse return;
        if (w.doc.generation != c.generation) return error.SelectionChanged;
        try v.editFiles(w, c.op, c.bytes.items);
    }
    fn reloadEdit(v: *View, arena: Alloc, windows: []const *Window, buffers: []const @import("sam.zig").AcmeFile, reports: Str) !void {
        const h = v.host;
        const Input = struct { win: *Window, path: Str, file: Window.FileText };
        var inputs: std.ArrayList(Input) = .empty;
        try inputs.ensureTotalCapacity(arena, windows.len);
        defer for (inputs.items) |input| h.a.free(input.file.text);
        var clean = true;
        for (windows, buffers) |win, f| {
            if (f.nested.op == 'e' and !try win.canDiscard(h)) clean = false;
        }
        if (!clean) return;
        for (windows, buffers) |win, f| {
            if (f.nested.op != 'e') continue;
            const arg = f.nested.arg;
            const path = if (arg.len == 0) try arena.dupe(u8, f.name) else try v.editPath(win, arena, arg);
            if (arg.len != 0) try warnDuplicate(h, win, path);
            const op = f.nested.ranges.items[0];
            inputs.appendAssumeCapacity(.{ .win = win, .path = path, .file = try v.readEdit(path, reports[0..op.output_end]) });
        }
        h.edit_serial += 1;
        for (inputs.items) |input| {
            const win = input.win;
            const before = win.doc.revision;
            try v.applyFile(win, .{ .start = 0, .end = win.doc.body.items.len }, 'e', input.path, input.file);
            for (win.doc.changes.items[before..win.doc.revision]) |*change| change.edit_group = h.edit_serial;
        }
        try h.output(0, reports);
    }
    fn writeEdit(h: *Host, w: *Window, where: Range, path: Str) !void {
        if (h.selfMount(path)) return error.SelfMount;
        const body = w.doc.body.items;
        if (where.start > where.end or where.end > body.len) return error.Address;
        const whole = where.start == 0 and where.end == body.len;
        // ecmd.c calls putfile directly. Even a whole-file Edit w must
        // write the addressed bytes without Put's autoindent trimming.
        const bytes = body[where.start..where.end];
        const expected = Stamp.get(h.io, path);
        if (w.name_len == 0) {
            // cmdname adopts the first path before checking for an
            // existing file. A second w can confirm that exact version.
            try w.changeName(h, path);
            w.doc.setDirty(true);
        }
        const same = try w.sameFileName(h, path);
        if (same) if (expected) |now| try w.checkPut(h, path, now);
        const stamp = try Stamp.save(h.io, path, expected, bytes);
        if (same) {
            w.doc.stamp = .init(stamp, bytes);
            w.doc.setDirty(!whole);
            // putfile advances putseq even for a partial write.
            w.doc.saveRevision();
            h.logWindow(w, "put");
        }
    }
    fn editFileIO(v: *View, w: *Window, where: Range, cmd: Str) !void {
        return v.editFileNamed(w, where, cmd, null, "");
    }
    fn editFileNamed(v: *View, w: *Window, where: Range, cmd: Str, staged: ?Str, prior: Str) !void {
        const h = v.host;
        const edit_name = staged orelse w.tag.items[0..w.name_len];
        const op = cmd[0];
        if (cmd.len > 1 and !std.ascii.isWhitespace(cmd[1])) return error.Blank;
        const arg = std.mem.trim(u8, cmd[1..], " \t");
        if (op == 'e' and !try w.canDiscard(h)) return;
        if (arg.len == 0 and edit_name.len == 0) {
            try h.output(0, prior);
            try h.output(0, if (op == 'w') "Edit: no name specified for 'w' command\n" else "Edit: no file name given\n");
            v.edit_reported = true;
            return error.NoFile;
        }
        const path = if (arg.len == 0)
            try h.a.dupe(u8, staged orelse try w.path())
        else
            try v.editPathAt(edit_name, h.a, arg);
        defer h.a.free(path);
        if (arg.len != 0) try warnDuplicate(h, w, path);
        if (op == 'w') return writeEdit(h, w, where, path) catch |err| {
            try h.fileWarning(true, path, err);
            v.edit_reported = true;
            return err;
        };
        // Read before changing the name or text. A failed read must leave
        // both the original buffer and its on-disk stamp intact.
        const file = try v.readEdit(path, prior);
        defer h.a.free(file.text);
        const before = w.doc.revision;
        if (staged) |name| {
            try w.changeName(h, name);
            w.doc.setDirty(true);
        }
        try v.applyFile(w, where, op, path, file);
        if (staged != null) for (w.doc.changes.items[before..w.doc.revision], 0..) |*change, i| {
            change.continued = i != 0;
        };
    }
    fn readEdit(v: *View, path: Str, prior: Str) !Window.FileText {
        const h = v.host;
        if (path.len == 0) {
            try h.output(0, prior);
            try h.output(0, "Edit: no file name given\n");
            v.edit_reported = true;
            return error.NoFile;
        }
        return readEditFile(h, path) catch |err| {
            try h.output(0, prior);
            var buf: [256]u8 = undefined;
            if (err == error.IsDir)
                try h.warn("Edit: {s} is a directory\n", .{path})
            else
                try h.warn("Edit: can't open {s}: {s}\n", .{ path, Host.reason(@errorName(err), &buf) });
            v.edit_reported = true;
            return err;
        };
    }
    fn readEditFile(h: *Host, path: Str) !Window.FileText {
        if (h.selfMount(path)) return error.SelfMount;
        const info = try Io.Dir.cwd().statFile(h.io, path, .{});
        if (info.kind == .directory) return error.IsDir;
        if (info.kind != .file) return error.NotRegularFile;
        return Window.readText(h, path);
    }
    fn warnDuplicate(h: *Host, w: *Window, path: Str) !void {
        for (0..h.windows.items.len) |i| {
            const other = h.windows.items[i];
            if (other.deleted or other.doc == w.doc or !try other.sameFileName(h, path)) continue;
            try h.warn("warning: duplicate file name \"{s}\"\n", .{path});
            break;
        }
    }
    fn applyFile(v: *View, w: *Window, where: Range, op: u8, path: Str, file: Window.FileText) !void {
        const h = v.host;
        const same = try w.sameFileName(h, path);
        const whole = where.start == 0 and where.end == w.doc.body.items.len;
        const contents = file.text;
        const n = contents.len;
        const rename = !same and (op == 'e' or w.name_len == 0);
        if (rename) try w.changeName(h, path);
        w.join_next = rename;
        defer w.join_next = false;
        // e_cmd logs deletion followed by insertion at the old range
        // end. elogapply runs those operations backwards. Points inside
        // the deleted range land at its start, including in Zerox views.
        const select = w.dot.start == where.end and w.dot.end == where.end;
        try w.replaceFrom(h, where, contents, 'K');
        adjustEditSelections(w, where, n);
        if (select) w.dot.end = where.start + n;
        w.origin = backLines(w.doc.body.items, w.dot.start, 1);
        if (whole and (same or rename)) {
            w.doc.stamp = file.state;
            w.doc.setDirty(file.converted);
            // Both e and a whole-file r set editclean without recording
            // a Put at the new undo sequence (edit.c allupdate).
            h.logWindow(w, "get");
        }
    }
    fn submitEntry(v: *View, w: *Window) !void {
        const h = v.host;
        if (v.prompt == .dump) return v.saveDump(v.entry.items);
        if (v.prompt == .run) return Command.start(h, w, v.entry.items, null, null);
        if (v.prompt == .look) return search(w, v.entry.items, w.dot.end);
        if (v.prompt == .edit) {
            if (!try v.beginEdit(v.entry.items)) return;
            var target = w;
            // Count the entire selection before removing the Windows
            // line ending. A sweep to the right margin can include just
            // the CR. Keep whitespace inside the command intact.
            const selected = std.mem.trimEnd(u8, v.entry.items, "\r\n");
            var script = std.mem.trimStart(u8, selected, " \t");
            // b changes curtext for the remaining lines of this Edit.
            // Consume only leading selections before resolving addresses.
            while (eq(commandWord(script), "b")) {
                const end = std.mem.findScalar(u8, script, '\n') orelse break;
                _ = try v.editFileCommand(target, std.mem.trimEnd(u8, script[0..end], "\r"));
                target = v.activeWindow() orelse return error.NoFile;
                script = std.mem.trimStart(u8, script[end + 1 ..], " \t");
                if (script.len == 0) return;
                v.prompt = .edit;
            }
            if (script.len != 0 and (script[0] == 'B' or script[0] == 'D') and (script.len == 1 or std.ascii.isWhitespace(script[1]) or script[1] == '<')) {
                const arg = std.mem.trimStart(u8, script[1..], " \t");
                if (arg.len != 0 and arg[0] == '<') return Command.start(h, target, arg, null, script[0]);
                return v.editFiles(target, script[0], if (script[0] == 'B') script[1..] else arg);
            }
            // Local B2 selections and submitted GUI prompts can launch
            // filters. Event replies and the in-memory evaluator cannot.
            var arena = std.heap.ArenaAllocator.init(h.a);
            defer arena.deinit();
            var pattern: Str = h.edit_pattern.items;
            const parsed = @import("sam.zig").editorIO(arena.allocator(), h.a, target.doc.body.items, target.dot, script, &pattern);
            try rememberEditPattern(h, pattern);
            if (try parsed) |filter| {
                switch (filter.command[0]) {
                    'e', 'r', 'w' => return v.editFileIO(target, filter.where, filter.command),
                    else => return Command.start(h, target, filter.command, filter.where, null),
                }
            }
            return v.editCommand(target, script);
        }
        if (v.entry.items.len == 0) return error.BadName;
        const cwd = try std.process.currentPathAlloc(h.io, h.a);
        defer h.a.free(cwd);
        if (v.prompt == .open) return v.openReference(v.entry.items, cwd, .prompt);
        const path = try std.fs.path.resolve(h.a, &.{ cwd, v.entry.items });
        defer h.a.free(path);
        switch (v.prompt) {
            .none, .look, .edit, .open, .run, .dump => unreachable,
            .name => try w.changeName(h, path),
            .put => {
                if (w.name_len != 0) return error.FileChanged;
                try w.rename(h.a, path);
                errdefer w.rename(h.a, "") catch unreachable;
                try w.putFile(h);
            },
        }
    }
    fn clampTag(v: *View, suffix: Str) void {
        // A 9P client can change the tag between keystrokes.
        v.tag_anchor = @min(suffix.len, v.tag_anchor);
        while (v.tag_anchor != 0 and v.tag_anchor < suffix.len and suffix[v.tag_anchor] & 0xc0 == 0x80) v.tag_anchor -= 1;
        v.cursor = @min(suffix.len, v.cursor);
        while (v.cursor != 0 and v.cursor < suffix.len and suffix[v.cursor] & 0xc0 == 0x80) v.cursor -= 1;
    }
    fn changeEntry(v: *View, w: ?*Window, lo: usize, hi: usize, insert: Str) !void {
        const h = v.host;
        if (v.header) |index| {
            const header = &h.headers[index];
            if (header.text == null) try header.init(h.a, header.contents(index));
            try header.text.?.replaceRange(h.a, lo, hi - lo, insert);
            header.origin = 0;
            header.dot = zero;
        } else if (v.tagging) {
            const file = w.?;
            v.cursor = try file.replaceTagSelection(h, lo, hi, insert);
            v.clampTag(file.tag.items);
            return;
        } else try v.entry.replaceRange(h.a, lo, hi - lo, insert);
        v.cursor = lo + insert.len;
    }
    // Acme completes the last path component at the caret. Resolve relative
    // paths in the window's directory, including when editing its file tag.
    fn completePath(v: *View, w: ?*Window, text: Str, where: Range, entry: bool) !void {
        if (where.end < text.len and text[where.end] > ' ') return v.applyCompletion(w, where, entry, "");
        const h = v.host;
        var start = where.start;
        while (start > 0 and text[start - 1] > ' ') start -= 1;
        const token = text[start..where.start];
        const slash = std.mem.lastIndexOfAny(u8, token, if (@import("builtin").os.tag == .windows) "/\\" else "/");
        const component = if (slash) |i| i + 1 else 0;
        const prefix = token[component..];
        const directory = if (component == 0) "." else token[0..component];
        const dir = if (entry and v.header != null) try h.a.dupe(u8, directory) else try v.editPath(w.?, h.a, directory);
        defer h.a.free(dir);
        var result = (@import("complete.zig").complete(h.a, h.io, .cwd(), dir, prefix) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            var buf: [256]u8 = undefined;
            try v.applyCompletion(w, where, entry, "");
            return h.warn("error attempting completion: {s}\n", .{Host.reason(@errorName(err), &buf)});
        }) orelse {
            try v.applyCompletion(w, where, entry, "");
            // libcomplete returns nil without setting an error after
            // a successful but empty directory read. Acme prints %r.
            const reason = switch (@import("builtin").os.tag) {
                .openbsd, .netbsd, .freebsd, .macos => "Undefined error: 0",
                else => "Success",
            };
            return h.warn("error attempting completion: {s}\n", .{reason});
        };
        defer result.deinit();
        if (!result.advance) {
            var message = Io.Writer.Allocating.init(h.a);
            defer message.deinit();
            const sep: Str = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
            try message.writer.print("{s}{s}{s}*{s}\n", .{ dir, sep, prefix, if (result.nmatch == 0) ": no matches in:" else "" });
            for (result.filename) |item| try message.writer.print(" {s}\n", .{item});
            try v.applyCompletion(w, where, entry, "");
            return h.output(0, message.written());
        }
        const suffix = result.string orelse "";
        if (!std.unicode.utf8ValidateSlice(suffix) or std.mem.findAny(u8, suffix, "\r\n") != null) return error.InvalidFilename;
        return v.applyCompletion(w, where, entry, suffix);
    }
    // texttype cuts an active selection before calling textcomplete.
    // Apply both operations as one change so a single Undo restores it.
    fn applyCompletion(v: *View, w: ?*Window, where: Range, entry: bool, suffix: Str) !void {
        if (where.start == where.end and suffix.len == 0) return;
        if (entry) return v.changeEntry(w, where.start, where.end, suffix);
        try w.?.replace(v.host, where, suffix);
        try v.reveal(w.?);
    }
    fn snarfTyping(v: *View, k: u32, text: Str, selection: Range) bool {
        if (selection.start != selection.end) switch (k) {
            6, 8, 9, 10, 21, 23, 27, 32...126, 0xa0...0xefff, 0xf014, 0x10000...0x10ffff => {
                v.clip.write(v.host.a, text[selection.start..selection.end]) catch |err| {
                    v.warning = @errorName(err);
                    return false;
                };
            },
            else => {},
        };
        return true;
    }
    // File tags use their own frame and insertion point. Unlike bodies,
    // textshow does not move a tag to the start or end of its file.
    fn tagFrame(v: *View, area_rect: draw.Rectangle, text: Str) !Frame {
        var rect = area_rect;
        rect.min.x = @min(rect.max.x, rect.min.x + v.text_gutter);
        var f = try Frame.init(v.host.a, v.font, rect);
        errdefer f.deinit();
        f.maxtab = v.host.tabs[0];
        try f.insert(0, text);
        return f;
    }
    fn scrollTag(v: *View, w: *Window, k: u32) !void {
        var f = try v.tagFrame(v.area(w.column, .file, w), w.tag.items[w.tag_origin..]);
        defer f.deinit();
        const rect = f.r;
        const text = w.tag.items;
        const org = w.tag_origin;
        const lines = 2 * f.maxlines / 3;
        switch (k) {
            0xf00f => w.tag_origin = backLines(text, org, lines),
            0xf013 => {
                const y = rect.min.y + @as(i32, @intCast(lines)) * v.font.height;
                w.tag_origin = advance(text, org, f.charOfPoint(draw.Pt(rect.min.x, y)));
            },
            0xf00d => if (w.tag_last_input < org) {
                w.tag_origin = backLines(text, w.tag_last_input, 1);
            },
            0xf018 => {
                if (w.tag_last_input > advance(text, org, f.count()))
                    w.tag_origin = backLines(text, w.tag_last_input, 1);
            },
            else => unreachable,
        }
    }
    fn editEntry(v: *View, w: ?*Window, k: u32) !void {
        const dot = if (v.header) |index| &v.host.headers[index].dot else &w.?.tag_dot;
        const text = if (v.header) |index| v.host.headers[index].contents(index) else if (v.tagging) w.?.tag.items else v.entry.items;
        var selection: Range = zero;
        // Text objects keep separate selections when typing focus moves.
        const editing_tag = v.tagging;
        const origin = if (editing_tag and v.header == null) w.?.tag_origin else 0;
        defer if (editing_tag and dot.start == dot.end) {
            dot.* = .{ .start = v.cursor, .end = v.cursor };
        };
        if (v.tagging) {
            v.clampTag(text);
            selection = dot.*;
            if (k == 0xf00d or k == 0xf018 or k == 0xf00f or k == 0xf013) {
                if (w) |file| try v.scrollTag(file, k);
                return;
            }
            if (w != null and (k == 0xf100 + 'z' or k == 0xf100 + 'Z')) {
                return v.undoKey(w.?, k == 0xf100 + 'Z');
            }
            if (v.literal_key) {
                if (!v.snarfTyping(' ', text, selection)) return;
                if (selection.start == selection.end) selection = .{ .start = v.cursor, .end = v.cursor };
                return v.changeEntry(w, selection.start, selection.end, &.{@intCast(k)});
            }
            if (k == 2) {
                dot.* = .{ .start = 0, .end = text.len };
                v.cursor = text.len;
                return;
            }
            if (selection.start != selection.end) {
                if (!v.snarfTyping(k, text, selection)) return;
                switch (k) {
                    3, 24, 0xf100 + 'c', 0xf100 + 'x' => {
                        v.clip.write(v.host.a, text[selection.start..selection.end]) catch return;
                        if (k == 3 or k == 0xf100 + 'c') {
                            v.snarf_source = if (v.header) |i| .{ .header = i } else .{ .tag = w.?.id };
                            return;
                        }
                        return v.changeEntry(w, selection.start, selection.end, "");
                    },
                    27, 127 => return v.changeEntry(w, selection.start, selection.end, ""),
                    8, 21, 23 => return v.changeEntry(w, visibleEraseStart(text, selection.start, k, origin), selection.end, ""),
                    0xf011, 0xf012 => {
                        v.cursor = arrowPosition(text, selection, k == 0xf012) orelse return;
                        dot.* = zero;
                        return;
                    },
                    else => {},
                }
            }
            if (k == 27) return;
        }
        var buf: [4]u8 = undefined;
        var writer = Io.Writer.fixed(&buf);
        var indented: ?[]u8 = null;
        defer if (indented) |data| v.host.a.free(data);
        const insert: Str = switch (k) {
            6, 0xf014 => {
                const where = if (selection.start != selection.end) selection else Range{ .start = v.cursor, .end = v.cursor };
                v.completePath(w, text, where, true) catch |err| {
                    v.warning = @errorName(err);
                };
                return;
            },
            27 => {
                v.prompt = .none;
                return;
            },
            9 => if (editing_tag) "\t" else return,
            10, 13 => blk: {
                if (editing_tag) {
                    if (w) |file| {
                        file.tag_expanded = true;
                        if (file.indent orelse v.host.autoindent) {
                            const at = if (selection.start != selection.end) selection.start else v.cursor;
                            indented = try v.indentedBreak(text[0..at]);
                            break :blk indented.?;
                        }
                    }
                    break :blk "\n";
                }
                v.submitInteractive(w orelse return);
                if (v.warning.len != 0) std.debug.print("acme: {s}: {s}\n", .{ @tagName(v.prompt), v.warning });
                v.prompt = .none;
                return;
            },
            1, 5 => {
                const at = if (selection.start != selection.end) selection.start else v.cursor;
                v.cursor = lineEdge(text, at, k == 5);
                if (editing_tag) dot.* = zero;
                return;
            },
            8, 21, 23 => {
                const lo = visibleEraseStart(text, v.cursor, k, origin);
                if (lo == v.cursor) return;
                return v.changeEntry(w, lo, v.cursor, "");
            },
            0xf00e, 0x80 => {
                if (editing_tag and v.header == null) {
                    w.?.tag_expanded = k == 0x80;
                }
                return;
            },
            0xf011 => {
                v.cursor = previous(text, v.cursor);
                return;
            },
            0xf012 => {
                v.cursor = advance(text, v.cursor, 1);
                return;
            },
            0xf00d => {
                v.cursor = 0;
                return;
            },
            0xf018 => {
                v.cursor = text.len;
                return;
            },
            127 => return v.changeEntry(w, v.cursor, advance(text, v.cursor, 1), ""),
            22, 0xf100 + 'v' => v.clip.read(v.host.a) catch return,
            32...126, 0xa0...0xefff, 0x10000...0x10ffff => blk: {
                try @import("utf.zig").write(&writer, @intCast(k));
                break :blk writer.buffered();
            },
            else => return,
        };
        const lo = if (selection.start != selection.end) selection.start else v.cursor;
        const hi = if (selection.start != selection.end) selection.end else v.cursor;
        // Keep command prompts single-line and avoid introducing a newline
        // into a native filename. A row or column tag never contains
        // the active file's name, even when a mouse chord supplies w.
        if (std.mem.findScalar(u8, insert, 0) != null) return;
        if (!editing_tag or (v.header == null and lo < w.?.name_len)) {
            if (std.mem.indexOfAny(u8, insert, "\r\n") != null) return;
        }
        const paste_tag = editing_tag and (k == 22 or k == 0xf100 + 'v');
        if (paste_tag and insert.len == 0) return;
        const suffix = paste_tag and v.header == null and lo >= w.?.bar();
        try v.changeEntry(w, lo, hi, insert);
        // winsettag1 shifts both endpoints when Undo/Redo changes the
        // menu before the bar. changeEntry already relocated the caret.
        if (paste_tag) dot.* = .{ .start = if (suffix) v.cursor -| insert.len else lo, .end = v.cursor };
    }
    fn cursorLeft(text: Str, pos: usize) usize {
        return if (pos >= 2 and eq(text[pos - 2 .. pos], "\r\n")) pos - 2 else previous(text, pos);
    }
    fn cursorRight(text: Str, pos: usize) usize {
        return if (std.mem.startsWith(u8, text[pos..], "\r\n")) pos + 2 else advance(text, pos, 1);
    }
    fn indentedBreak(v: *View, before: Str) ![]u8 {
        const start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
        var end = start;
        while (end < before.len and (before[end] == ' ' or before[end] == '\t')) end += 1;
        return std.mem.concat(v.host.a, u8, &.{ "\n", before[start..end] });
    }
    fn insertBreak(v: *View, w: *Window, where: Range, extend: bool) !void {
        if (!(w.indent orelse v.host.autoindent)) return w.typedReplace(v.host, where, "\n", extend);
        const data = try v.indentedBreak(w.doc.body.items[0..where.start]);
        defer v.host.a.free(data);
        try w.typedReplace(v.host, where, data, extend);
    }
    fn pasteBlock(v: *View, w: *Window, where: Range, data: Str, marked: bool, continuation: bool) !void {
        const h = v.host;
        if (!marked) return w.editFrom(h, where, data, h.event_origin);
        w.join_next = continuation;
        defer w.join_next = false;
        try w.replaceFrom(h, where, data, h.event_origin);
    }
    fn paste(v: *View, w: *Window, where: Range, data: Str, marked: bool) !void {
        // exec.c paste publishes one textinsert per RBUFSIZE runes.
        // Keep all chunks in the same Undo sequence.
        var start: usize = 0;
        while (start < data.len) {
            const end = if (data.len - start <= buffer_runes) data.len else advance(data, start, buffer_runes);
            const at = where.start + start;
            try v.pasteBlock(w, if (start == 0) where else .{ .start = at, .end = at }, data[start..end], marked, start != 0);
            start = end;
        }
    }
    // Acme's textbacknl bounds a long physical line at 128 runes.
    fn backLines(text: Str, from: usize, count: usize) usize {
        var at = from;
        // A zero-line request still seeks the current physical line.
        const n = if (count == 0 and from > 0 and text[from - 1] != '\n') 1 else count;
        for (0..n) |_| {
            if (at == 0) break;
            at = cursorLeft(text, at);
            for (1..128) |_| {
                if (at == 0 or text[at - 1] == '\n') break;
                at = cursorLeft(text, at);
            }
        }
        return at;
    }
    // textsetorigin with exact == FALSE seeks the next physical line
    // from an estimated origin, stopping after at most 256 runes.
    fn approximateOrigin(text: Str, pos: usize) usize {
        if (pos == 0 or text[pos - 1] == '\n') return pos;
        var at = pos;
        for (0..256) |_| {
            if (at == text.len) break;
            at = advance(text, at, 1);
            if (text[at - 1] == '\n') break;
        }
        return at;
    }
    // acme/scrl.c debounces the first press for 200 ms, then waits
    // another 80 ms between steps. Keep servicing 9P and input meanwhile.
    const ScrollHold = struct {
        id: u32,
        button: u32,
        y: i32,
        debounce: i64,
        due: i64,
    };
    fn pinScroll(v: *View, w: *Window, m: XWindow.Mouse) i32 {
        const rect = v.bodyArea(@min(w.column, v.visible() - 1), w);
        if (draw.Dy(rect) <= 2) return m.y;
        const center = rect.min.x - v.text_gutter + @divTrunc(v.scroll_width, 2);
        const y = std.math.clamp(m.y, rect.min.y + 1, rect.max.y - 1);
        // A batch may already contain a newer event at the center.
        v.warp = if (m.x != center or m.y != y) draw.Pt(center, y) else null;
        return y;
    }
    fn moveScroll(v: *View, m: XWindow.Mouse, now: i64) !void {
        const hold = &v.scroll_hold.?;
        const w = v.host.get(hold.id);
        if (m.buttons & hold.button == 0 or w == null) {
            v.scroll_hold = null;
            v.chord = m.buttons != 0;
            return;
        }
        const y = v.pinScroll(w.?, m);
        // Absorb motion generated by moving the pointer into the bar.
        if (y == hold.y) return;
        hold.y = y;
        if (hold.button != 2) {
            // scrsleep wakes on input after the first 200 ms debounce.
            if (now < hold.debounce) return;
            hold.due = now + 80;
        }
        _ = try v.scrollStep();
    }
    fn selectionPoint(f: *const Frame, point: draw.Point) usize {
        // _frgrid truncates toward zero. Within one row above the top
        // the x coordinate still picks a character on the first line.
        var pt = point;
        if (pt.y < f.r.min.y and pt.y > f.r.min.y - f.font.height) pt.y = f.r.min.y;
        return f.charOfPoint(pt);
    }
    // libframe scrolls immediately when a selection crosses the edge
    // and calls framescroll(0) to pace each subsequent step at 100 ms.
    fn selectionEdge(v: *View, w: ?*Window, f: *const Frame, m: draw.Point, in_tag: bool) void {
        const pt = draw.Pt(m.x, std.math.clamp(m.y, v.target.r.min.y, v.target.r.max.y - 1));
        const lines = f.scrollLines(pt);
        if (lines == 0 or v.buttons != v.selection_buttons or v.chord) {
            v.selection_scroll = null;
            return;
        }
        // scrsleep(100) wakes on mouse input as well as timeout. Each
        // motion past the edge triggers another step, even on the same side.
        const version = if (w) |file| Sweep.version(file, in_tag) else std.hash.Wyhash.hash(0, v.host.headers[v.header.?].contents(v.header.?));
        v.selection_scroll = .{ .id = if (w) |file| file.id else 0, .in_tag = in_tag, .header = v.header, .generation = version, .lines = lines, .due = 0 };
    }
    fn scrollTagSelection(v: *View, rect: draw.Rectangle, text: Str, origin: *usize, dot: *Range, point: draw.Point, lines: i32) !bool {
        const before = origin.*;
        if (lines < 0) {
            origin.* = backLines(text, before, @abs(lines));
        } else {
            var f = try v.tagFrame(rect, text[before..]);
            defer f.deinit();
            if (advance(text, before, f.count()) == text.len) return false;
            const y = f.r.min.y + @min(lines, @as(i32, @intCast(f.maxlines))) * v.font.height;
            origin.* = advance(text, before, f.charOfPoint(draw.Pt(f.r.min.x, y)));
        }
        if (origin.* == before) return false;
        var f = try v.tagFrame(rect, text[origin.*..]);
        defer f.deinit();
        v.cursor = advance(text, origin.*, selectionPoint(&f, point));
        dot.* = .{ .start = @min(v.tag_anchor, v.cursor), .end = @max(v.tag_anchor, v.cursor) };
        return true;
    }
    fn repeatSelection(v: *View, now: i64) !bool {
        var held = v.selection_scroll.?;
        if (now < held.due) return false;
        v.selection_scroll = null;
        const point = v.pointer orelse return false;
        if (v.tagging != held.in_tag or v.header != held.header or v.buttons != v.selection_buttons or v.chord) return false;
        if (held.header) |index| {
            if (index > v.ncol) return false;
            const state = &v.host.headers[index];
            const text = state.contents(index);
            if (std.hash.Wyhash.hash(0, text) != held.generation) return false;
            const rect = if (index == 0) v.area(0, .row, null) else v.area(index - 1, .column, null);
            if (!try v.scrollTagSelection(rect, text, &state.origin, &state.dot, point, held.lines)) return false;
        } else {
            const w = v.host.get(held.id) orelse return false;
            if (v.focus != held.id or Sweep.version(w, held.in_tag) != held.generation) return false;
            if (held.in_tag) {
                if (!try v.scrollTagSelection(v.area(w.column, .file, w), w.tag.items, &w.tag_origin, &w.tag_dot, point, held.lines)) return false;
                w.keep_tag_height = w.tag_height != 0;
            } else {
                const anchor = v.anchor orelse return false;
                const text = w.doc.body.items;
                // Check the moving endpoint when reversing a drag anchored at EOF.
                const endpoint = if (anchor == w.dot.end) w.dot.start else w.dot.end;
                if (held.lines > 0 and endpoint == text.len) return false;
                const before = w.origin;
                if (held.lines > 0) try v.scroll(w, true, @abs(held.lines)) else w.origin = backLines(text, before, @abs(held.lines));
                if (w.origin == before) return false;
                var f = try v.bodyFrame(w, v.bodyArea(@min(w.column, v.visible() - 1), w));
                defer f.deinit();
                const pos = advance(text, w.origin, selectionPoint(&f, point));
                w.dot = .{ .start = @min(anchor, pos), .end = @max(anchor, pos) };
            }
        }
        held.due = now + 100;
        v.selection_scroll = held;
        return true;
    }
    fn scrollWait(v: *View, now: i64) i32 {
        if (v.selection_scroll) |held| return @intCast(std.math.clamp(held.due - now, 0, 40));
        const hold = v.scroll_hold orelse return 40;
        if (hold.button == 2) return 40;
        return @intCast(std.math.clamp(hold.due - now, 0, 40));
    }
    fn repeatScroll(v: *View, now: i64) !bool {
        if (v.selection_scroll != null) return v.repeatSelection(now);
        const hold = v.scroll_hold orelse return false;
        if (hold.button == 2 or now < hold.due) return false;
        v.scroll_hold.?.due = now + 80;
        return v.scrollStep();
    }
    fn scrollStep(v: *View) !bool {
        const hold = v.scroll_hold.?;
        const w = v.host.get(hold.id) orelse {
            v.scroll_hold = null;
            return false;
        };
        const rect = v.bodyArea(@min(w.column, v.visible() - 1), w);
        const height = draw.Dy(rect) - 2;
        if (height <= 0) return false;
        const y = std.math.clamp(hold.y - rect.min.y - 1, 0, height);
        const before = w.origin;
        const text = w.doc.body.items;
        if (hold.button == 2) {
            // Absolute positioning is proportional to runes, not UTF-8 bytes.
            const n = runes(text) * @as(usize, @intCast(y)) / @as(usize, @intCast(height));
            var pos = advance(text, 0, n);
            if (pos >= w.dot.end) pos = backLines(text, pos, 2);
            w.origin = approximateOrigin(text, pos);
        } else {
            const down = hold.button == 4;
            const lines: usize = @intCast(@divTrunc(y + @as(i32, @intFromBool(down)), v.bodyFont(w).height));
            if (down) try v.scroll(w, true, lines) else w.origin = backLines(text, w.origin, lines);
        }
        return before != w.origin;
    }
    fn wheel(v: *View, m: XWindow.Mouse, down: bool) !void {
        // Wheel input belongs to the text under the pointer. It neither
        // redirects keyboard input nor creates a window in an empty column.
        if (v.ncol == 0) return;
        const col = v.hitColumn(m.x);
        const w = v.fileAt(col, draw.Pt(m.x, m.y)) orelse return;
        const rect = v.bodyArea(col, w);
        if (m.y < v.slot(col, w).min.y + v.fileHeight(w) - 1) {
            if (w.tag_expanded != down) w.keep_tag_height = false;
            w.tag_expanded = down;
            return;
        }
        // Only the scrollbar itself consumes the wheel. The four
        // pixels between it and the text belong to the body.
        if (m.x < v.pane(col).min.x + v.scroll_width) return;
        const lines = @divTrunc(draw.Dy(rect), v.bodyFont(w).height);
        if (lines <= 0) return;
        const amount = draw.mousescrollsize(v.host.wheel_setting, lines);
        if (down) return v.scroll(w, true, @intCast(@max(1, amount)));
        // textbacknl seeks the current line on zero and skips its loop
        // for negative counts. Only wheel-down enforces a minimum of one.
        if (amount >= 0) w.origin = backLines(w.doc.body.items, w.origin, @intCast(amount));
    }
    fn scroll(v: *View, w: *Window, down: bool, amount: ?usize) !void {
        const rect = v.bodyArea(@min(w.column, v.visible() - 1), w);
        const height = v.bodyFont(w).height;
        const rows: usize = @intCast(@divTrunc(draw.Dy(rect), height));
        const lines = @min(rows, amount orelse (rows * 2 / 3));
        if (!down) {
            w.origin = backLines(w.doc.body.items, w.origin, lines);
            return;
        }
        if (lines == 0) return;
        var frame = try v.bodyFrame(w, rect);
        defer frame.deinit();
        const y = rect.min.y + @as(i32, @intCast(lines)) * height;
        const n = frame.charOfPoint(draw.Pt(rect.min.x, y));
        w.origin = advance(w.doc.body.items, w.origin, n);
    }
    fn keyboardInput(v: *View, k: u32) !void {
        const keyboard = @import("keyboard.zig");
        if (v.buttons & 7 != 0 and (k == keyboard.Kctl or k == keyboard.Kalt)) {
            const button: u32 = if (k == keyboard.Kctl) 2 else 4;
            if (v.buttons & 1 != 0 and (v.anchor != null or v.tagging)) return v.mouseChord(v.buttons | button);
            // An opposite modifier cancels an in-progress execute or lookup.
            const point = v.pointer orelse return;
            const m = XWindow.Mouse{ .x = point.x, .y = point.y, .buttons = v.buttons | button, .time = 0 };
            if (v.sweep != null) try v.sweepMouse(m);
            if (v.header_sweep != null) try v.headerSweepMouse(m);
            return;
        }
        for (v.compose.feed(k)) |r| try v.typeKey(r);
    }
    // rowtype chooses a Text at key time. Pointer motion changes neither
    // the selection nor the keyboard insertion point within that Text.
    fn typeKey(v: *View, k: u32) !void {
        // Physical control characters are text in Acme. Commands and
        // mouse chords call key directly and keep their semantic actions.
        if (v.prompt == .none) {
            v.literal_key = switch (k) {
                2...4, 7, 11...20, 22, 24...26, 28...31, 127 => true,
                else => false,
            };
        }
        defer v.literal_key = false;
        const typing = k != 0x80 and k != 0xf011 and k != 0xf012;
        if (v.prompt != .none or v.host.click_focus) {
            if (typing and v.prompt == .none and v.header != 0) {
                v.client_column = if (v.header) |i| i - 1 else v.selected;
            }
            return v.key(k);
        }
        const point = v.pointer orelse return v.key(k);
        if (!draw.ptinrect(point, v.target.r)) return;
        if (point.y < v.headerHeight(0)) {
            if (point.y >= v.headerHeight(0) - v.divider) return;
            v.focusHeader(0);
        } else {
            if (v.ncol == 0) return;
            const i = v.hitColumn(point.x);
            const pane_rect = v.pane(i);
            if (point.x >= pane_rect.max.x) return;
            if (point.y < v.bodyTop(i)) {
                if (point.y >= v.bodyTop(i) - v.divider) return;
                v.focusHeader(1 + v.columnAt(i));
            } else {
                const w = v.fileAt(i, point) orelse return;
                const r = v.slot(i, w);
                const tag_hit = point.y < r.min.y + v.fileHeight(w) - 1;
                if (tag_hit and point.x < r.min.x + v.scroll_width) return;
                if (v.focus != w.id) v.activate(w.id);
                if (tag_hit and (!v.tagging or v.header != null)) {
                    v.cursor = w.tag_dot.end;
                    v.tag_anchor = w.tag_dot.start;
                }
                v.tagging = tag_hit;
                v.header = null;
            }
            if (typing) v.client_column = v.columnAt(i);
        }
        return v.key(k);
    }
    fn focusHeader(v: *View, index: usize) void {
        if (v.tagging and v.header == index) return;
        v.typed = null;
        v.tagging = true;
        v.header = index;
        const dot = v.host.headers[index].dot;
        v.cursor = dot.end;
        v.tag_anchor = dot.start;
    }
    fn key(v: *View, k: u32) !void {
        v.sweep = null;
        v.header_sweep = null;
        // texttype ignores Return in the row and column headers, even
        // with a selection. Neither header needs an open file window.
        const header = v.tagging and v.header != null;
        if (header and k == 10) return;
        const owner: ?*Window = if (header) null else v.activeWindow() orelse {
            if (!v.literal_key and k == 14) try v.addBuffer();
            return;
        };
        v.warning = "";
        // keyboardthread sets File.curtext after rowtype. Mouse
        // chords and menu commands reuse key bindings without changing
        // which Zerox view lookfile will find.
        if (v.host.event_origin == 'K') {
            if (owner) |w| w.doc.current = w;
        }
        const id = if (owner) |w| w.id else 0;
        // Track the beginning of contiguous keyboard input (Acme's eq0).
        // A 9P edit or a changed selection invalidates the saved byte offsets.
        const last = v.typed;
        v.typed = null;
        if (v.prompt != .none) return v.editEntry(owner, k);
        const dot = if (v.header) |i| &v.host.headers[i].dot else if (v.tagging) &owner.?.tag_dot else &owner.?.dot;
        const text = v.typingText(owner);
        const generation = if (v.tagging) std.hash.Wyhash.hash(0, text) else owner.?.doc.generation;
        var start = if (v.tagging and dot.start == dot.end) v.cursor else dot.start;
        const caret = start;
        const keycode = if (v.literal_key) @as(u32, 32) else k;
        const completing = keycode == 6 or keycode == 0xf014;
        const windows = v.host.windows.items.len;
        const edits_text = completing or switch (keycode) {
            8, 9, 10, 21, 23, 32...126, 0xa0...0xefff, 0x10000...0x10ffff => true,
            else => false,
        };
        var cache_start = start;
        var anchored = false;
        if (last) |t| {
            if (id == t.id and generation == t.generation and v.tagging == t.tag and v.header == t.header and
                text.len == t.len and dot.start == dot.end and start == t.caret and
                (t.anchor == text.len or text[t.anchor] & 0xc0 != 0x80))
            {
                if (!v.tagging and t.cache_start < dot.start) switch (keycode) {
                    27, 0xf100 + 'x', 0xf100 + 'v' => try owner.?.markTyping(v.host.a),
                    else => if (edits_text) try owner.?.markTyping(v.host.a),
                };
                if (k == 27) {
                    dot.* = .{ .start = @min(t.anchor, caret), .end = @max(t.anchor, caret) };
                    // Escape selects the typed run in its own Text.
                    // Only a mouse selection sets seltext and argtext.
                    if (!v.tagging) {
                        const w = owner.?;
                        w.last_input = w.dot.start;
                        try v.reveal(w);
                    } else if (owner) |w| w.tag_last_input = dot.start;
                    return;
                }
                // A 9P read commits ncache without resetting eq0.
                // Escape can still select the run, but Undo starts anew.
                anchored = true;
                start = t.anchor;
                cache_start = t.cache_start;
            }
        }
        // eq0 is a rune position, even when moving left past it
        // and then inserting text of a different UTF-8 width.
        const anchor_rune = if (edits_text and start > caret) runes(text[0..start]) else null;
        // texttype commits when its last inspected rune is a newline.
        // With autoindent it inspects the preceding line, so even an
        // unindented nonempty line continues the same Undo group.
        const commit_break = keycode == 10 and (v.tagging or !(owner.?.indent orelse v.host.autoindent) or
            caret == 0 or text[caret - 1] == '\n');
        const origin = if (owner) |w| w.origin else 0;
        if (v.tagging) {
            // rowtype remeasures the file tag after every key, including
            // Down on an already expanded tag just extended through 9P.
            if (owner) |w| w.keep_tag_height = false;
            try v.editEntry(owner, k);
        } else {
            const w = owner.?;
            // texttype shows an offscreen insertion point before editing.
            // Otherwise the edit itself rebases the origin onto the caret
            // and loses the preceding lines of context.
            if (edits_text and dot.start < w.origin) try v.reveal(w);
            const pending = cache_start < dot.start;
            if (pending and edits_text) try w.recordPendingRun(v.host, cache_start, dot.start);
            try v.bodyKey(w, k, pending);
            if (w.doc.generation != generation) {
                w.last_input = w.dot.end;
                if (completing and pending and dot.start > caret and w.doc.revision > 1 and
                    w.doc.saved_revision != w.doc.revision - 1)
                    w.doc.changes.items[w.doc.revision - 1].continued = true;
            }
        }
        // texttype records iq1 for Escape and the keyboard clipboard
        // commands even if they changed only the selection. Home and End
        // return to this position independently in each Text.
        if (keycode == 27 or keycode == 0xf100 + 'x' or keycode == 0xf100 + 'v') {
            if (owner) |w| {
                const pos = if (keycode == 0xf100 + 'v') dot.end else dot.start;
                if (v.tagging) w.tag_last_input = pos else w.last_input = pos;
            }
        }
        if (!edits_text) {
            if (!anchored) return;
            switch (keycode) {
                // Scrolling only fills (and commits) when the origin
                // changes. Cursor motion, Home and End call typecommit.
                0xf00e, 0x80, 0xf00f, 0xf013 => if (!v.tagging and origin != owner.?.origin) {
                    cache_start = dot.start;
                },
                1, 5, 0xf011, 0xf012, 0xf00d, 0xf018 => cache_start = dot.start,
                else => return,
            }
        } else if (completing) {
            // textcomplete commits the prefix without resetting eq0.
            // Opening +Errors moves the pointer out of this Text, but
            // appending another list to an existing window does not.
            if (windows != v.host.windows.items.len) return;
            cache_start = caret;
        } else if (commit_break) {
            cache_start = dot.start;
        }
        const updated = v.typingText(owner);
        const version = if (v.tagging) std.hash.Wyhash.hash(0, updated) else owner.?.doc.generation;
        if (v.tagging and version != generation) {
            if (owner) |w| w.tag_last_input = dot.end;
        }
        if (dot.start != dot.end or dot.start > updated.len) return;
        if (anchor_rune != null and version != generation)
            start = advance(updated, 0, anchor_rune.?);
        if (start > updated.len or (!anchored and start >= dot.start)) return;
        v.typed = .{ .id = id, .generation = version, .tag = v.tagging, .header = v.header, .anchor = start, .caret = dot.start, .len = updated.len, .cache_start = @min(cache_start, dot.start) };
    }
    // The text itself is live. Retain Acme's distinction between an
    // uncommitted keyboard run and its selection/history after a 9P read.
    fn hasTyping(v: *View, w: *Window) bool {
        const typed = v.typed orelse return false;
        if (typed.tag or typed.cache_start == typed.caret or typed.generation != w.doc.generation) return false;
        const owner = v.host.get(typed.id) orelse return false;
        return owner.doc == w.doc;
    }
    fn commitTyping(v: *View, w: *Window, origin: u8) void {
        if (!v.hasTyping(w)) return;
        v.typed.?.cache_start = v.typed.?.caret;
        // clean may have reset File.mod and Window.dirty while the
        // insertion was still in Text.cache.
        w.doc.dirty = true;
        w.dirty = true;
        for (w.doc.views.items) |view| {
            view.menu_origin = origin;
            view.keep_typing_menu = origin == 'F' and w.doc.revision == 0;
        }
    }
    // xfid commits cached typing, but textinsert and textdelete leave
    // eq0 at its absolute rune number even when they move the caret.
    fn commitForWrite(v: *View, w: *Window) ?usize {
        v.commitTyping(w, 'F');
        const t = v.typed orelse return null;
        if (t.tag or t.generation != w.doc.generation) return null;
        const owner = v.host.get(t.id) orelse return null;
        if (owner.doc != w.doc or owner.dot.end != t.caret or owner.dot.start != t.caret) return null;
        return runes(w.doc.body.items[0..t.anchor]);
    }
    fn restoreAnchor(v: *View, w: *Window, q: usize) void {
        if (v.typed == null) return;
        const t = &v.typed.?;
        const owner = v.host.get(t.id) orelse return;
        t.generation = w.doc.generation;
        t.len = w.doc.body.items.len;
        t.anchor = advance(w.doc.body.items, 0, q);
        t.caret = owner.dot.end;
        t.cache_start = t.caret;
    }
    // mousethread commits on leaving a Text even when the pointer
    // comes back before the next key and no button is pressed.
    fn leaveTyping(v: *View, next: draw.Point) void {
        const typed = v.typed orelse return;
        const old = v.pointer orelse return;
        if (typed.header) |index| {
            if (index > v.visible()) {
                v.typed = null;
                return;
            }
            const rect = if (index == 0) v.area(0, .row, null) else v.area(index - 1, .column, null);
            if (draw.ptinrect(old, rect) and !draw.ptinrect(next, rect)) v.typed = null;
            return;
        }
        const owner = v.host.get(typed.id) orelse return;
        if (owner.column >= v.ncol) return;
        var rect = v.slot(owner.column, owner);
        const body = @min(rect.max.y, rect.min.y + v.fileHeight(owner));
        if (typed.tag) rect.max.y = body else rect.min.y = body;
        if (draw.ptinrect(old, rect) and !draw.ptinrect(next, rect)) {
            v.commitTyping(owner, 'M');
            v.typed = null;
        }
    }
    fn typingText(v: *View, w: ?*Window) Str {
        return if (v.header) |i| v.host.headers[i].contents(i) else if (v.tagging) w.?.tag.items else w.?.doc.body.items;
    }
    fn undoKey(v: *View, w: *Window, redo: bool) !void {
        // exec.c undo stops before winundo when there is no sequence.
        // Otherwise winundo shows the body selection and refreshes the
        // menu even when the command key was typed in the file tag.
        if (redo) {
            if (w.doc.revision == w.doc.changes.items.len) return;
        } else if (w.doc.revision == 0 and w.doc.pending_mark == .none) return;
        try w.history(v.host, redo);
        try v.reveal(w);
        try w.syncMenu(v.host);
        if (v.tagging) v.cursor = w.tag_dot.end;
    }
    fn bodyKey(v: *View, w: *Window, k: u32, extend: bool) !void {
        const text = w.doc.body.items;
        var where = w.dot;
        if (v.literal_key) {
            if (!v.snarfTyping(' ', text, where)) return;
            try w.typedReplace(v.host, where, &.{@intCast(k)}, extend);
            return v.reveal(w);
        }
        if (!v.snarfTyping(k, text, where)) return;
        var buf: [4]u8 = undefined;
        var writer = Io.Writer.fixed(&buf);
        switch (k) {
            2 => {
                w.dot = .{ .start = 0, .end = text.len };
                v.lookup_owner = null;
                v.selection_owner = w.id;
                v.selection_tag = false;
                v.selection_header = null;
            },
            3, 0xf100 + 'c' => return v.bodyClipboard(w, .snarf, false),
            24, 0xf100 + 'x' => return v.bodyClipboard(w, .cut, false),
            22, 0xf100 + 'v' => return v.bodyClipboard(w, .paste, false),
            25, 26, 0xf100 + 'z', 0xf100 + 'Z' => return v.undoKey(w, k == 25 or k == 0xf100 + 'Z'),
            18 => return v.requestEntry(.run, ""),
            7 => return v.requestEntry(.edit, ""),
            6, 0xf014 => {
                v.completePath(w, text, where, false) catch |err| {
                    v.warning = @errorName(err);
                };
                return;
            },
            12 => return v.requestEntry(.look, ""),
            15 => return v.requestEntry(.open, ""),
            19 => {
                if (w.name_len == 0) return v.requestEntry(.put, "");
                w.putFile(v.host) catch |err| {
                    try v.host.fileWarning(true, w.tag.items[0..w.name_len], err);
                };
                return;
            },
            14 => {
                try v.addBuffer();
                return;
            },
            16 => {
                v.cycle();
                return;
            },
            0xf00f, 0xf013 => return v.scroll(w, k == 0xf013, null),
            0xf00e, 0x80 => {
                const rect = v.bodyArea(@min(w.column, v.visible() - 1), w);
                const lines: usize = @intCast(@divTrunc(draw.Dy(rect), v.bodyFont(w).height));
                return v.scroll(w, k == 0x80, lines / 3);
            },
            0xf00d, 0xf018 => {
                // Home and End scroll via the last typing position without
                // displacing a selection that may be outside the frame.
                const at = @min(w.last_input, text.len);
                const home = k == 0xf00d;
                var frame = try v.bodyFrame(w, v.bodyArea(@min(v.selected, v.visible() - 1), w));
                defer frame.deinit();
                if (if (home) at < w.origin else at > advance(text, w.origin, frame.count())) {
                    w.origin = backLines(text, at, 1);
                    return;
                }
                const pos = if (home) 0 else text.len;
                defer w.dot = where;
                w.dot = .{ .start = pos, .end = pos };
                return v.reveal(w);
            },
            0xf011, 0xf012, 1, 5 => {
                const pos = switch (k) {
                    1, 5 => lineEdge(text, where.start, k == 5),
                    0xf011, 0xf012 => arrowPosition(text, where, k == 0xf012) orelse return,
                    else => unreachable,
                };
                w.dot = .{ .start = pos, .end = pos };
            },
            27 => {
                if (where.start == where.end) return;
                try w.replace(v.host, where, "");
            },
            10 => try v.insertBreak(w, where, extend),
            8, 127, 21, 23, 9, 32...126, 0xa0...0xefff, 0x10000...0x10ffff => {
                if (k == 127) {
                    if (where.start == where.end) where.end = cursorRight(text, where.end);
                } else if (k == 8 or k == 21 or k == 23) {
                    where.start = visibleEraseStart(text, where.start, k, w.origin);
                } else try @import("utf.zig").write(&writer, @intCast(k));
                try w.typedReplace(v.host, where, writer.buffered(), extend);
            },
            else => return,
        }
        try v.reveal(w);
    }
    fn showWindow(v: *View, w: *Window) !void {
        const visible_stack = v.stack(w.column);
        if (std.mem.findScalar(*Window, visible_stack.windows[0..visible_stack.len], w) == null or draw.Dy(v.bodyArea(w.column, w)) < v.bodyFont(w).height) {
            if (v.host.get(v.columns[w.column])) |other| other.zoom = .normal;
            v.columns[w.column] = w.id;
            v.growFile(w.column, w, 1);
        }
        try v.reveal(w);
    }
    fn showRequested(v: *View) !bool {
        var shown = false;
        for (v.host.windows.items) |w| {
            if (!w.show_pending) continue;
            w.show_pending = false;
            if (w.deleted or w.column >= v.ncol) continue;
            try v.showWindow(w);
            shown = true;
        }
        return shown;
    }
    fn reveal(v: *View, w: *Window) !void {
        if (v.ncol == 0) return;
        const i = @min(w.column, v.visible() - 1);
        if (w.id == v.focus and draw.Dy(v.bodyArea(i, w)) < v.bodyFont(w).height)
            v.growFile(i, w, 1);
        try v.revealIn(w, i);
    }
    fn revealIn(v: *View, w: *Window, i: usize) !void {
        try v.revealAt(w, i, null);
    }
    fn revealAt(v: *View, w: *Window, i: usize, insertion: ?Range) !void {
        var frame = try v.bodyFrame(w, v.bodyArea(i, w));
        defer frame.deinit();
        const end = advance(w.doc.body.items, w.origin, frame.count());
        // QWdata calls textshow with doselect false when the start of
        // the insertion is visible. Keep dot independent of the target.
        const target = if (insertion) |r| blk: {
            if (r.start < w.origin or r.start > end) return;
            break :blk r.end;
        } else w.dot.start;
        // textshow counts visible runes. A caret exactly at the right
        // edge is still visible at EOF, unless a trailing newline fills
        // the last row and the caret needs another one.
        const at_eof = target == end and end == w.doc.body.items.len;
        const needs_row = at_eof and end != 0 and w.doc.body.items[end - 1] == '\n' and frame.nlines == frame.maxlines;
        if (target < w.origin or target > end or (target == end and (!at_eof or needs_row))) {
            // textshow gives a program reading events more context above
            // the match. Avoid scrolling back when following a forward jump.
            const lines = if (w.readers != 0) 3 * frame.maxlines / 4 else frame.maxlines / 4;
            const origin = backLines(w.doc.body.items, target, lines);
            if (target <= w.origin or origin > w.origin) w.origin = origin;
            // For wrapped lines textshow advances one rune and then
            // rounds forward until the target is within the frame.
            while (w.origin < target) {
                var trial = try v.bodyFrame(w, frame.entire);
                defer trial.deinit();
                const text = w.doc.body.items;
                if (target <= advance(text, w.origin, trial.count())) break;
                w.origin = approximateOrigin(text, advance(text, w.origin, 1));
            }
        }
    }
    // X11 devdraw always uses the small member of the cursor pair.
    // The native cursor interface accepts a 32x32 mask, so pad the
    // other pixels with transparent bits without scaling the hotspot.
    const x_box_cursor: @import("cursor.zig").Cursor2 = blk: {
        var shape: @import("cursor.zig").Cursor2 = .{ .offset = draw.Pt(-7, -7), .clr = @splat(0), .set = @splat(0) };
        for (0..16) |y| {
            const edge = @min(y, 15 - y);
            std.mem.writeInt(u16, shape.clr[4 * y ..][0..2], if (edge < 5) 0xffff else 0xf81f, .big);
            std.mem.writeInt(u16, shape.set[4 * y ..][0..2], if (edge < 1) 0 else if (edge < 4) 0x7ffe else 0x700e, .big);
        }
        break :blk shape;
    };
    // The Plan 9 box cursor has a clear centre, a black six-pixel frame
    // and a two-pixel white outline. Both drag gestures use the same shape.
    const box_cursor: @import("cursor.zig").Cursor2 = blk: {
        var shape: @import("cursor.zig").Cursor2 = .{ .offset = draw.Pt(-15, -15), .clr = undefined, .set = undefined };
        for (0..32) |y| {
            const edge = @min(y, 31 - y);
            std.mem.writeInt(u32, shape.clr[4 * y ..][0..4], if (edge < 10) 0xffffffff else 0xffc003ff, .big);
            std.mem.writeInt(u32, shape.set[4 * y ..][0..4], if (edge < 2) 0 else if (edge < 8) 0x3ffffffc else 0x3f0000fc, .big);
        }
        break :blk shape;
    };
    fn beginDrag(v: *View, i: usize, m: XWindow.Mouse) bool {
        const pane_rect = v.pane(i);
        if (m.x < pane_rect.min.x or m.x >= pane_rect.min.x + v.scroll_width or m.y < pane_rect.min.y) return false;
        const file = if (m.y < v.bodyTop(i)) null else blk: {
            const w = v.paneWindow(i, m.y) orelse return false;
            const top = v.slot(i, w).min.y;
            if (m.y < top or m.y >= top + v.fileHeight(w) - 1) return false;
            break :blk w;
        };
        // mousethread dispatches a tag square only for a single button.
        // Recheck the target on movement or release of the extra buttons.
        if (m.buttons != 1 and m.buttons != 2 and m.buttons != 4) {
            v.empty_press = true;
            return true;
        }
        v.drag = .{
            .band = if (file != null) .file else .column,
            .id = if (file) |w| w.id else 0,
            .column = i,
            .button = m.buttons,
            .start = draw.Pt(m.x, m.y),
        };
        v.client_column = v.columnAt(i);
        v.saved_pointer = null;
        return true;
    }
    fn dragColumn(v: *View, from: usize, x: i32) void {
        const n = v.visible();
        const shuffle = (from > 0 and x < v.pane(from - 1).min.x) or (from + 1 < n and x > v.pane(from).max.x);
        if (!shuffle and from == 0) return;
        var starts: [Dump.max_columns + 1]i32 = undefined;
        var order: [Dump.max_columns]usize = undefined;
        for (0..n) |j| {
            starts[j] = v.pane(j).min.x;
            order[j] = v.columnAt(j);
        }
        starts[n] = v.target.r.max.x;
        var target = from;
        if (shuffle) {
            // Closing a column extends its successor leftwards, or the
            // preceding column if this was last. Split the drop target
            // just after the column containing the release point.
            const original = starts[from];
            const removed = if (from + 1 == n) from else from + 1;
            std.mem.copyForwards(i32, starts[removed..n], starts[removed + 1 .. n + 1]);
            // rowdragcol retries rowadd at the old left edge, then at
            // the default split of the last remaining column. Resolve
            // against the remaining rectangles, excluding their borders.
            const split_x = for ([_]i32{ x, original, -1 }) |at| {
                const last = starts[n - 2];
                const pos = if (at < 0) last + @divTrunc(3 * (starts[n - 1] - last), 5) else at;
                target = 1;
                while (target < n - 1 and pos >= starts[target] - v.divider) target += 1;
                const lo = starts[target - 1] + 50 + v.divider;
                const hi = starts[target] - v.dividerBefore(target < n - 1) - 50 + v.divider;
                if (lo > hi) continue;
                // Acme's min(x-Border, ...) takes unsigned arguments.
                break if (pos < v.divider) hi else std.math.clamp(pos, lo, hi);
            } else return;
            std.mem.copyBackwards(i32, starts[target + 1 .. n + 1], starts[target..n]);
            starts[target] = split_x;
            const moved = order[from];
            if (from < target) std.mem.copyForwards(usize, order[from..target], order[from + 1 .. target + 1]) else std.mem.copyBackwards(usize, order[target + 1 .. from + 1], order[target..from]);
            order[target] = moved;
            // Carry the editable column tag, active window and every pane
            // with the column. Preserve window IDs and open 9P fids.
            const columns = v.columns;
            const headers = v.host.headers;
            var mapping: [Dump.max_columns]usize = undefined;
            for (&mapping, 0..) |*mapped, i| mapped.* = i;
            for (order[0..n], 0..) |old, j| {
                const new = v.columnAt(j);
                mapping[old] = new;
                v.columns[new] = columns[old];
                v.host.headers[new + 1] = headers[old + 1];
            }
            for (v.host.windows.items) |w| if (!w.deleted) {
                w.column = mapping[w.column];
            };
            v.selected = mapping[v.selected];
            if (v.selection_header) |i| {
                if (i != 0) v.selection_header = mapping[i - 1] + 1;
            }
            if (v.snarf_source) |*src| {
                if (src.* == .header and src.header != 0) src.header = mapping[src.header - 1] + 1;
            }
            if (v.client_column) |i| v.client_column = mapping[i];
        } else {
            // rowdragcol places the divider at the pointer, leaving
            // 80 pixels of text and a scrollbar on either side.
            const lo = starts[from - 1] + 80 + v.scroll_width;
            const hi = v.pane(from).max.x - 80 - v.scroll_width;
            // rowdragcol applies the right limit last even when the two
            // minima overlap. Keep a positive layout weight on the left.
            const split_x = @min(@max(x, lo), hi) + v.divider;
            if (split_x - starts[from - 1] <= v.columnBase()) return;
            starts[from] = split_x;
        }
        for (0..n) |j| v.widths[j] = starts[j + 1] - starts[j] - v.columnBase();
        v.warp = draw.Pt(starts[target] + @divTrunc(v.scroll_width, 2), v.headerHeight(0) + @divTrunc(v.font.height, 2));
    }
    fn warpFile(v: *View, i: usize, w: *Window) void {
        const origin = v.slot(i, w).min;
        v.warp = draw.Pt(origin.x + @divTrunc(v.scroll_width, 2), origin.y + @divTrunc(v.font.height, 2));
    }
    // Freeze the current pixel heights before changing one divider. A
    // window's weight measures the space beyond one tag line.
    fn measureStack(v: *View, i: usize, s: Stack) void {
        const weights = v.host.layout.items(.measured);
        for (s.windows[0..s.len], 0..) |member, j| {
            const r = v.slot(i, member);
            weights[j] = @max(0, (draw.Dy(r) + v.divider - v.headerHeight(0)) * 10);
        }
        for (s.windows[0..s.len], 0..) |member, j| member.weight = weights[j];
    }
    fn divideFiles(v: *View, upper: *Window, lower: *Window, start: i32, end: i32, y: i32) void {
        const minimum = v.headerHeight(0);
        const body = start + v.fileHeight(upper);
        const line = v.bodyFont(upper).height;
        var divider = y;
        if (divider > body) divider -= @mod(divider - body, line);
        const boundary_y = std.math.clamp(divider + v.divider, start + minimum, @max(start + minimum, end - minimum));
        upper.weight = @max(0, (boundary_y - start - minimum) * 10);
        lower.weight = @max(0, (end + v.dividerBefore(end == v.target.r.max.y) - boundary_y - minimum) * 10);
    }
    fn giveSpace(v: *View, w: *Window, s: Stack, index: usize) void {
        // Closing a window gives its height to the next one, or the
        // previous one at the bottom of a column.
        if (s.len > 1) {
            const neighbour = s.windows[if (index + 1 < s.len) index + 1 else index - 1];
            neighbour.weight += w.weight + 10 * v.headerHeight(0);
            if (v.columns[w.column] == w.id) v.columns[w.column] = neighbour.id;
        } else v.columns[w.column] = 0;
    }
    fn moveFile(v: *View, from: usize, to: usize, w: *Window, s: Stack, y: i32) void {
        v.measureStack(from, s);
        v.giveSpace(w, s, s.active);
        v.insertFile(w, to, y, null);
        // acme.c records activecol after coldragwin returns.
        v.client_column = w.column;
        v.warpFile(to, w);
    }
    // util.c makenewwindow uses activecol, seltext, the originating
    // Text, then the rightmost column. Bare New uses coladd directly.
    fn newFileColumn(v: *View, source: ?usize) usize {
        const selected: ?usize = blk: {
            if (v.lookup_owner == null) {
                if (v.selection_header) |i| break :blk if (i == 0) null else i - 1;
            }
            const w = v.host.get(v.lookup_owner orelse v.selection_owner orelse break :blk null) orelse break :blk null;
            break :blk w.column;
        };
        const col = @min(v.client_column orelse selected orelse source orelse v.ncol, v.ncol -| 1);
        v.client_column = col;
        return col;
    }
    fn addBuffer(v: *View) !void {
        const w = try v.host.create("");
        v.placeFile(w, v.selected, null);
    }
    fn placeFile(v: *View, w: *Window, column: usize, source: ?*Window) void {
        v.ncol = @max(v.ncol, column + 1);
        v.insertFile(w, column, null, source);
        v.saved_pointer = null;
        if (v.pointer) |pt| {
            if (draw.ptinrect(pt, v.target.r)) v.saved_pointer = .{ .id = w.id, .point = pt };
        }
        if (v.buttons == 0) v.warp = v.newPointer(v.slot(column, w).min);
    }
    fn newPointer(v: *View, origin: draw.Point) draw.Point {
        return draw.Pt(origin.x + v.scroll_width + 3, origin.y + v.font.height + 3);
    }
    fn usedLines(v: *View, member: *Window, body: draw.Rectangle) i32 {
        var f = v.bodyFrame(member, body) catch return @divTrunc(draw.Dy(body), v.bodyFont(member).height);
        defer f.deinit();
        return @intCast(f.nlines);
    }
    fn insertFile(v: *View, w: *Window, to: usize, drop: ?i32, source: ?*Window) void {
        w.column = v.ncol; // omit it from the destination stack until the divider
        const dest = v.columnAt(to);
        if (v.host.get(v.columns[dest])) |old| old.zoom = .normal;
        const members = v.stack(to);
        if (members.len > 0) {
            var landing = members.windows[members.len - 1];
            var y = drop orelse -1;
            // makenewwindow prefers a large blank area. Otherwise split
            // the source window if it is close in size to the largest.
            if (source) |src| {
                var largest = landing;
                var blank_y: i32 = 0;
                var capacity: i32 = 0;
                var spare: i32 = 0;
                for (members.windows[0..members.len]) |member| {
                    const rect = v.bodyArea(to, member);
                    const rows = @divTrunc(draw.Dy(rect), v.bodyFont(member).height);
                    const used = v.usedLines(member, rect);
                    const free = rows - used;
                    if (rows >= capacity) {
                        largest = member;
                        capacity = rows;
                    }
                    if (free >= spare) {
                        // makenewwindow counts body lines, then measures
                        // their height with the default display font.
                        blank_y = rect.min.y + used * v.font.height;
                        spare = free;
                    }
                }
                if (spare > 15 or (spare > 3 and spare > @divTrunc(capacity - 1, 2))) {
                    y = blank_y;
                } else {
                    if (src.column == dest and draw.Dy(v.slot(to, src)) > @divTrunc(2 * draw.Dy(v.slot(to, largest)), 3)) largest = src;
                    const rect = v.slot(to, largest);
                    y = rect.min.y + @divTrunc(draw.Dy(rect), 2);
                }
            }
            // coladd resolves the resulting pixel coordinate in the column.
            if (y >= v.bodyTop(to)) {
                for (members.windows[0..members.len]) |member| {
                    if (y < v.slot(to, member).max.y) {
                        landing = member;
                        break;
                    }
                }
            }
            // coladd chooses its drop point before growing a short
            // landing pane. Retain the point as the pane moves upward.
            const line = v.bodyFont(landing).height;
            if (y < v.bodyTop(to)) {
                const old_body = v.bodyArea(to, landing);
                y = old_body.min.y + @divTrunc(@divTrunc(draw.Dy(old_body), line) * line, 2);
            }
            for (0..10) |_| {
                const old = draw.Dy(v.bodyArea(to, landing));
                if (@divTrunc(old, line) > 3) break;
                v.growFile(to, landing, 1);
                if (draw.Dy(v.bodyArea(to, landing)) <= old) break;
            }
            const r = v.slot(to, landing);
            const body = v.bodyArea(to, landing);
            var divider = @min(y, r.max.y - v.fileHeight(landing) - line - v.divider);
            // coladd gives unused lines below the landing text to the
            // new window even when moving an existing window by hand.
            const lines = v.usedLines(landing, body);
            const text_end = if (lines == 0) r.min.y + v.fileHeight(landing) - 1 else body.min.y + lines * line;
            divider = @min(divider, text_end);
            v.measureStack(to, members);
            v.divideFiles(landing, w, r.min.y, r.max.y + v.dividerBefore(landing != members.windows[members.len - 1]), divider);
            // Only presentation order changes. File IDs, 9P references
            // and the underlying document remain stable.
            const order = v.host.order.items;
            const a = std.mem.findScalar(*Window, order, w).?;
            const b = std.mem.findScalar(*Window, order, landing).?;
            if (a < b) {
                std.mem.copyForwards(*Window, order[a..b], order[a + 1 .. b + 1]);
                order[b] = w;
            } else {
                std.mem.copyBackwards(*Window, order[b + 2 .. a + 1], order[b + 1 .. a]);
                order[b + 1] = w;
            }
        } else w.weight = 1000;
        w.column = dest;
        v.activate(w.id);
        if (draw.Dy(v.bodyArea(to, w)) < v.bodyFont(w).height) v.growFile(to, w, 1);
    }
    fn trimSlack(v: *View, donor: *Window, recipient: *Window) void {
        const line = v.bodyFont(donor).height * 10;
        const rows = @divTrunc(donor.weight - 10, line);
        const fitted = if (rows > 0) rows * line + 10 else 0;
        recipient.weight += donor.weight - fitted;
        donor.weight = fitted;
    }
    fn growFile(v: *View, i: usize, w: *Window, button: u32) void {
        w.zoom = .normal;
        const s = v.stack(i);
        if (button == 4) {
            // A full-column window stays first when the others reappear.
            const order = v.host.order.items;
            const first = std.mem.findScalar(*Window, order, s.windows[0]).?;
            const here = std.mem.findScalar(*Window, order, w).?;
            if (here != first) std.mem.swap(*Window, &order[first], &order[here]);
            w.zoom = .full;
            return;
        }
        if (button == 2) {
            for (s.windows[0..s.len]) |member| member.weight = if (member == w) 1000 else 0;
            return;
        }
        // colgrow takes lines from the nearest lower window, then the
        // nearest upper one, working outwards until the request is met.
        if (s.len <= 1) return;
        const height = v.bodyFont(w).height;
        const body = v.bodyArea(i, w);
        const lines = @divTrunc(draw.Dy(body), height);
        const occupied = if (lines >= 10) lines else v.usedLines(w, body);
        var want: i32 = if (lines == 0) 2 else @max(1, @min(occupied, 5), @divTrunc(lines, 2));
        const index = std.mem.findScalar(*Window, s.windows[0..s.len], w) orelse return;
        v.measureStack(i, s);
        for (s.windows[0..s.len]) |member| if (member != w) v.trimSlack(member, w);
        for (1..s.len) |distance| {
            for ([_]usize{ index + distance, index -% distance }) |j| {
                if (want == 0) return;
                if (j >= s.len) continue;
                const donor = s.windows[j];
                const unit = 10 * v.bodyFont(donor).height;
                const available = @divTrunc(donor.weight - 10, unit);
                if (available == 0) continue;
                const take = @min(want, @max(1, @divTrunc(available, 2)));
                // colgrow can take the final line. Return the unused
                // fraction of a line to the growing pane as well.
                const left = if (take == available) 0 else (available - take) * unit + 10;
                w.weight += donor.weight - left;
                donor.weight = left;
                want -= take;
            }
        }
    }
    fn dragTag(v: *View, m: XWindow.Mouse) void {
        const drag = v.drag orelse return;
        // As in coldragwin and rowdragcol, keep geometry and focus unchanged
        // while held. Any other button cancels the entire gesture.
        if (m.buttons == drag.button) return;
        v.drag = null;
        if (m.buttons != 0) {
            v.chord = true;
            return;
        }
        const i = drag.column;
        if (i >= v.visible()) return;
        const click = @abs(m.x - drag.start.x) < 5 and @abs(m.y - drag.start.y) < 5;
        if (drag.band == .column) {
            if (!click) v.dragColumn(i, m.x);
            return;
        }
        const w = v.host.get(drag.id) orelse return;
        if (w.column != v.columnAt(i)) return;
        v.activate(w.id);
        if (click) {
            v.growFile(i, w, drag.button);
            v.warpFile(i, w);
            return;
        }
        w.zoom = .normal;
        const s = v.stack(i);
        if (s.len == 0 or s.windows[s.active] != w) return;
        // coldragwin projects a short right flick one window width from
        // the press. rowwhichcol excludes dividers for both kinds of drop.
        var drop = draw.Pt(m.x, m.y);
        if (draw.ptinrect(drop, v.pane(i)) and @abs(m.y - drag.start.y) < 10 and m.x > drag.start.x + 30)
            drop.x = drag.start.x + draw.Dx(v.slot(i, w));
        const dest = v.hitColumn(drop.x);
        const to = if (draw.ptinrect(drop, v.pane(dest))) dest else i;
        if (to != i or (s.active > 0 and m.y < v.slot(i, s.windows[s.active - 1]).min.y) or
            (s.active + 1 < s.len and m.y > v.slot(i, w).max.y))
            return v.moveFile(i, to, w, s, m.y);
        if (s.active == 0) return;
        const above = s.windows[s.active - 1];
        const start = v.slot(i, above).min.y;
        const end = v.slot(i, w).max.y + v.dividerBefore(s.active + 1 < s.len);
        v.measureStack(i, s);
        v.divideFiles(above, w, start, end, m.y);
        v.warpFile(i, w);
    }
    fn word(c: u8) bool {
        return c >= 128 or std.ascii.isAlphanumeric(c) or c == '_';
    }
    // textselect records the end of an empty selection, not button-down.
    // Dragging a range or using a chord cannot start a double-click.
    fn finishClick(v: *View, time: u32) void {
        const previous_click = v.last_click;
        v.last_click = null;
        if (v.chord or v.double_drag != null or (v.anchor == null and !v.tagging)) return;
        const id = if (v.header != null) 0 else v.selection_owner orelse return;
        const w = if (v.header == null) v.host.get(id) orelse return else null;
        const dot = if (v.header) |index| &v.host.headers[index].dot else if (v.tagging) &w.?.tag_dot else &w.?.dot;
        if (dot.start != dot.end) return;
        // After frselect collapses a drag, textselect retries the double
        // click at release only at the start of its original expansion.
        if (previous_click) |c| {
            if (c.retry_at == dot.start and c.id == id and c.tag == v.tagging and c.header == v.header and time -% c.time < 500) {
                const text = if (v.header) |i| v.host.headers[i].contents(i) else if (v.tagging) w.?.tag.items else w.?.doc.body.items;
                dot.* = doubleClick(text, dot.start);
                if (v.tagging) {
                    v.tag_anchor = dot.start;
                    v.cursor = dot.end;
                }
                return;
            }
        }
        v.last_click = .{ .id = id, .time = time, .tag = v.tagging, .header = v.header };
    }
    fn secondClick(v: *View, id: u32, is_tag: bool, header: ?usize, pos: usize, dot: Range) bool {
        const time = v.click_time orelse return false;
        const c = v.last_click orelse return false;
        if (c.id != id or c.tag != is_tag or c.header != header or time -% c.time >= 500) return false;
        // textselect compares the next press with the current dot,
        // which may have moved since the first click due to typing.
        if (dot.start != pos or dot.end != pos) return false;
        if (v.pointer) |pt| v.double_drag = .{ .point = pt, .at = pos };
        return true;
    }
    fn selectTag(v: *View, id: u32, header: ?usize, text: Str, at: usize, dot: *Range) void {
        v.snarf_source = null;
        if (v.secondClick(id, true, header, at, dot.*)) {
            dot.* = doubleClick(text, at);
            v.tag_anchor = dot.start;
            v.cursor = dot.end;
        } else dot.* = .{ .start = @min(v.tag_anchor, v.cursor), .end = @max(v.tag_anchor, v.cursor) };
    }
    // Acme counts opening and closing tags by depth, without comparing names.
    fn htmlKind(markup: Str) i32 {
        if (markup.len < 2) return 0;
        if (markup[1] == '/') return -1;
        return switch (markup[markup.len - 2]) {
            '/', '!' => 0,
            else => 1,
        };
    }
    fn htmlSelection(text: Str, at: usize) ?Range {
        var depth: i32 = 0;
        if (at > 0 and text[at - 1] == '>') {
            var i = std.mem.findScalarLast(u8, text[0..at], '<') orelse return null;
            if (htmlKind(text[i..at]) == 1) {
                depth = 1;
                i = at;
                while (std.mem.findScalarPos(u8, text, i, '<')) |open| {
                    const end = (std.mem.findScalarPos(u8, text, open, '>') orelse break) + 1;
                    const kind = htmlKind(text[open..end]);
                    depth += kind;
                    if (depth == 0) return .{ .start = at, .end = open };
                    i = if (kind == 0) open + 1 else end;
                }
            }
        }
        if (std.mem.startsWith(u8, text[at..], "</") and std.mem.findScalar(u8, text[at..], '>') != null) {
            depth = 1;
            var i = at;
            while (std.mem.findScalarLast(u8, text[0..i], '>')) |close| {
                i = std.mem.findScalarLast(u8, text[0..close], '<') orelse break;
                const kind = htmlKind(text[i .. close + 1]);
                depth -= kind;
                if (kind == 0) i = close;
                if (depth == 0) return .{ .start = close + 1, .end = at };
            }
        }
        return null;
    }
    // textclickmatch leaves the selection empty if an adjacent delimiter
    // has no mate. Only newlines also match the edge of the buffer.
    fn clickMatch(text: Str, at: usize, first: u21, mate: u21, forward: bool) Range {
        var depth: usize = 1;
        var i = at;
        while (if (forward) i < text.len else i > 0) {
            const pos = if (forward) i else previous(text, i);
            const r = @import("utf.zig").decode(text[pos..]).?;
            if (r.value == mate) depth -= 1 else if (r.value == first) depth += 1;
            if (depth == 0) break;
            i = if (forward) pos + r.width else pos;
        }
        if (first == '\n') return .{
            .start = @min(at, i),
            .end = cursorRight(text, @max(at, i)),
        };
        if (depth != 0) return .{ .start = at, .end = at };
        return .{ .start = @min(i, at), .end = @max(i, at) };
    }
    fn wordRune(r: u21) bool {
        // Acme util.c treats all runes above the C1 controls and NBSP
        // as potential word characters, including Unicode punctuation.
        return r > 0xa0 or (r < 0x7f and word(@intCast(r)));
    }
    fn doubleClick(text: Str, at: usize) Range {
        if (htmlSelection(text, at)) |r| return r;
        const decode = @import("utf.zig").decode;
        const before: u21 = if (at > 0) decode(text[previous(text, at)..]).?.value else '\n';
        const after: u21 = if (at == text.len or std.mem.startsWith(u8, text[at..], "\r\n")) '\n' else decode(text[at..]).?.value;
        // textdoubleclick checks each group to the left first, then
        // to the right, before moving to the next group.
        const Group = struct { left: []const u21, right: []const u21 };
        const quotes = &[_]u21{ '\'', '"', '`' };
        const groups = [_]Group{
            .{ .left = &.{ '{', '[', '(', '<', '«' }, .right = &.{ '}', ']', ')', '>', '»' } },
            .{ .left = &.{'\n'}, .right = &.{'\n'} },
            .{ .left = quotes, .right = quotes },
        };
        for (groups) |g| {
            if (std.mem.findScalar(u21, g.left, before)) |index| return clickMatch(text, at, before, g.right[index], true);
            if (std.mem.findScalar(u21, g.right, after)) |index| return clickMatch(text, at, after, g.left[index], false);
        }
        var lo = at;
        var hi = at;
        while (lo > 0) {
            const pos = previous(text, lo);
            if (!wordRune(decode(text[pos..]).?.value)) break;
            lo = pos;
        }
        while (hi < text.len) {
            const r = decode(text[hi..]).?;
            if (!wordRune(r.value)) break;
            hi += r.width;
        }
        return .{ .start = lo, .end = hi };
    }
    // A row or column tag is not the file that happens to be visible
    // beneath it. Only selection commands use the last selected text.
    fn headerCommand(v: *View, index: usize, needle: Str, argument: ?Argument) !void {
        if (index != 0) v.selected = index - 1;
        const command = commandWord(needle);
        const header = if (v.lookup_owner == null) v.selection_header else null;
        const selected = if (v.lookup_owner orelse v.selection_owner) |id| v.host.get(id) else null;
        if (eq(command, "Delcol")) {
            if (index != 0) try v.deleteColumn(index - 1);
            return;
        }
        if (eq(command, "Sort")) {
            if (index != 0) try v.sortColumn();
            return;
        }
        if (eq(command, "Cut") or eq(command, "Snarf") or eq(command, "Paste")) {
            if (header) |i| {
                if (i > v.ncol) return;
                v.focusHeader(i);
            } else if (selected) |w| {
                v.activate(w.id);
                if (v.lookup_owner == null and v.selection_tag) {
                    v.tagging = true;
                    v.cursor = w.tag_dot.end;
                    v.tag_anchor = w.tag_dot.start;
                }
            } else return;
            const keycode: u32 = if (eq(command, "Snarf")) 3 else if (eq(command, "Cut")) 24 else 22;
            return v.key(keycode);
        }
        if (eq(command, "Zerox")) {
            if (header == null) if (selected) |w| try v.execute(w, command);
            return;
        }
        // These commands require an executing window in exec.c.
        for ([_]Str{ "Del", "Delete", "Get", "Put", "Font", "ID", "Incl", "Look", "Send", "Tab", "Undo", "Redo" }) |name| if (eq(command, name)) return;
        const owner = if (eq(command, "New") or eq(command, "Local") or eq(command, "Indent")) null else if (eq(command, "Edit")) selected else v.host.get(v.focus);
        if (argument) |arg| {
            const src = try arg.resolve(v);
            defer src.deinit(v.host.a);
            return v.commandArgument(owner, needle, src, .header);
        }
        if (!v.builtin(command)) {
            if (owner != null) try v.requestEntry(.run, needle);
            defer v.prompt = .none;
            Command.launch(v.host, owner, needle, null, null, null, .header) catch |err| {
                v.warning = @errorName(err);
            };
            return;
        }
        return v.selectedCommand(owner, needle);
    }
    // Acme xselect fixes the endpoint on the first button change.
    // textselect23 then drains the remaining buttons before dispatch.
    fn finishSweep(v: *View, sweep: anytype, m: XWindow.Mouse) bool {
        const press = v.sweep_press orelse return true;
        if (m.buttons == press.buttons) return true;
        v.sweep_press = null;
        if (sweep.lookup) {
            if (m.buttons != 0) return false;
        } else if (m.buttons & 4 != 0) return false;
        // Even a character boundary crossing is a click under these
        // thresholds. Use the release point only for this test.
        if (m.time -% press.time < 2 and @abs(m.x -| press.x) < 4 and @abs(m.y -| press.y) < 4)
            sweep.point = sweep.anchor;
        if (m.buttons & 1 != 0) sweep.argument = Argument.capture(v);
        return true;
    }
    fn headerLook(v: *View, index: usize, text: Str, selection: Range, where: Range) !void {
        const selected = where.start == where.end and selection.start < selection.end and selection.start <= where.start and where.start <= selection.end;
        const r = if (selected) selection else where;
        if (v.sendLook(null, text, r)) return;
        const expanded = if (r.start == r.end) lookupRange(text, r.start, true) else r;
        const range = trimUrl(text, expanded);
        const raw = text[range.start..range.end];
        const column: ?usize = if (index == 0) null else index - 1;
        if (isUrl(raw)) return v.openUrl(null, column, raw, true);
        const needle = if (r.start == r.end) raw else selectedFilename(raw, range.end < text.len) orelse return;

        // Row and column tags have no owning window. A bare address or
        // failed filename lookup cannot search or move the focused body.
        const sep = addressSeparator(needle);
        const file = needle[0 .. sep orelse needle.len];
        if (file.len == 0) return;
        const name = try v.resolvedPath(null, file, false) orelse return;
        defer v.host.a.free(name);
        if (v.existingPath(name)) |other| {
            v.activate(other.id);
        } else {
            const path = try v.editPath(null, v.host.a, name);
            defer v.host.a.free(path);
            _ = try v.openPathFrom(path, null, column, false);
        }
        v.placeReference(needle, sep, true) catch |err| return v.failedLook(err);
    }
    fn headerSweepMouse(v: *View, m: XWindow.Mouse) !void {
        const pending = &v.header_sweep.?;
        const w = v.host.get(pending.id);
        const state = &v.host.headers[pending.index];
        const text = state.contents(pending.index);
        if ((pending.id != 0 and w == null) or pending.index > v.ncol or pending.stamp != std.hash.Wyhash.hash(0, text) or !v.finishSweep(pending, m)) {
            v.header_sweep = null;
            v.chord = m.buttons != 0;
            return;
        }
        const s = pending.*;
        if (m.buttons == 0) {
            v.header_sweep = null;
            const where = Range{ .start = @min(s.anchor, s.point), .end = @max(s.anchor, s.point) };
            if (s.lookup) {
                v.headerLook(s.index, text, state.dot, where) catch |err| {
                    v.warning = @errorName(err);
                };
                return;
            }
            const range = executionRange(text, state.dot, where);
            const line = std.mem.trimStart(u8, text[range.start..range.end], " \t\r\n");
            if (line.len == 0) return;
            const needle = if (eq(commandWord(line), "Edit")) line else std.mem.trimEnd(u8, line, " \t\r\n");
            return v.headerCommand(s.index, needle, s.argument);
        }
        if (v.sweep_press == null) return;
        const band: Band = if (s.index == 0) .row else .column;
        const i = if (s.index == 0) 0 else @min(s.index - 1, v.visible() - 1);
        // xselect keeps the original frame and passes it the actual
        // drag position, even after the pointer leaves the tag.
        return v.tag(i, band, w, draw.Pt(m.x, m.y));
    }
    fn sweepMouse(v: *View, m: XWindow.Mouse) !void {
        const pending = &v.sweep.?;
        const w = v.host.get(pending.id) orelse {
            v.sweep = null;
            v.chord = m.buttons != 0;
            return;
        };
        if (v.focus != pending.id or Sweep.version(w, pending.in_tag) != pending.stamp or !v.finishSweep(pending, m)) {
            v.sweep = null;
            v.chord = m.buttons != 0;
            return;
        }
        const s = pending.*;
        if (m.buttons == 0) {
            v.sweep = null;
            v.actionWithArg(w, s.op(), s.range(), false, s.argument) catch |err| {
                v.warning = @errorName(err);
            };
            return;
        }
        if (v.sweep_press == null) return;
        const i = @min(v.selected, v.visible() - 1);
        if (s.in_tag) return v.tag(i, .file, w, draw.Pt(m.x, m.y));
        var f = try v.bodyFrame(w, v.bodyArea(i, w));
        defer f.deinit();
        v.sweep.?.point = advance(w.doc.body.items, w.origin, selectionPoint(&f, draw.Pt(m.x, m.y)));
    }
    fn mouseChord(v: *View, buttons: u32) !void {
        // textselect gives button 2 priority when both are down.
        // Modifier taps are mouse operations for the event file too.
        const button: u32 = if (buttons & 2 != 0) 2 else 4;
        const prior = v.host.event_origin;
        v.host.event_origin = 'M';
        defer v.host.event_origin = prior;
        v.saved_pointer = null;
        const w = v.activeWindow();
        v.chord = true;
        v.last_click = null;
        if (v.chord_op == button) return;
        if (!v.tagging and v.chord_op != 0) {
            // Only undo the immediately preceding operation in this chord.
            // A concurrent file-server write must never become its target.
            const owner = w orelse return;
            if (v.chord_change) |change| {
                if (change.id != owner.id or change.generation != owner.doc.generation) return;
                if (change.mark_only and owner.doc.pending_mark == .none) return;
                try owner.history(v.host, false);
                try v.reveal(owner);
            }
            v.chord_op = 0;
            v.chord_change = null;
            return;
        }
        v.chord_op = button;
        if (v.tagging) {
            const dot = if (v.header) |index| &v.host.headers[index].dot else &(w orelse return).tag_dot;
            if (button == 2) {
                if (dot.start != dot.end) try v.editEntry(w, 24);
            } else try v.editEntry(w, 22);
            return;
        }
        const owner = w orelse return;
        const before = owner.doc.generation;
        const start = owner.dot.start;
        try v.key(if (button == 2) 24 else 22);
        if (before == owner.doc.generation) {
            // textselect calls filemark before cut or paste, even with
            // an empty selection or snarf buffer. Undo consumes this
            // mark before it can undo the preceding edit.
            owner.discardRedo(v.host.a);
            v.host.sequence_started = true;
            owner.doc.pending_mark = .unsaved;
            for (owner.doc.views.items) |view| view.menu_origin = 'M';
        }
        v.chord_change = .{ .id = owner.id, .generation = owner.doc.generation, .mark_only = before == owner.doc.generation };
        if (button == 4) {
            owner.dot.start = start;
            v.lookup_owner = null;
            v.selection_owner = owner.id;
            v.selection_tag = false;
            v.selection_header = null;
        }
    }
    fn mouse(v: *View, event: XWindow.Mouse) !void {
        if (@import("builtin").os.tag == .macos and event.abort_compose) v.compose = .{};
        const prior = v.host.event_origin;
        v.host.event_origin = 'M';
        defer v.host.event_origin = prior;
        // Losing Win32 capture must not commit a drag or run a partial
        // command, and a held scrollbar must stop even without a release.
        if (@import("builtin").os.tag == .windows and event.cancelled) {
            v.drag = null;
            v.sweep = null;
            v.header_sweep = null;
            v.scroll_hold = null;
            v.selection_scroll = null;
            v.warp = null;
            v.anchor = null;
            v.buttons = 0;
            v.empty_press = false;
            v.selection_buttons = 1;
            v.double_drag = null;
            v.last_click = null;
            v.primary_map = null;
            v.chord = false;
            v.chord_op = 0;
            v.chord_change = null;
            return;
        }
        // Windows can coalesce the last WM_MOUSEMOVE into WM_MBUTTONDOWN.
        // Finish an otherwise empty drag at that point before cutting. Keep
        // a double-click or an established selection intact, and never
        // extend the sweep again once a chord has started.
        if (v.buttons == 1 and event.buttons == 3 and !event.shift and !v.chord and
            v.anchor != null and !v.tagging and v.double_drag == null)
        {
            if (v.pointer) |pt| if (pt.x != event.x or pt.y != event.y) {
                if (v.activeWindow()) |w| if (w.dot.start == w.dot.end and w.dot.start == v.anchor.?) {
                    var move = event;
                    move.buttons = 1;
                    try v.mouse(move);
                };
            };
        }
        v.leaveTyping(draw.Pt(event.x, event.y));
        v.pointer = draw.Pt(event.x, event.y);
        if (v.host.log_readers != 0 and (v.buttons == 0 or v.empty_press)) {
            const entered = blk: {
                if (v.ncol == 0 or !draw.ptinrect(v.pointer.?, v.target.r)) break :blk null;
                const col = v.hitColumn(event.x);
                break :blk v.fileAt(col, v.pointer.?);
            };
            if (entered) |w| {
                if (v.pointer_window != w.id) v.host.logWindow(w, "focus");
            }
            v.pointer_window = if (entered) |w| w.id else null;
        }
        var m = event;
        // Map button 1 once on press. A modifier pressed during the
        // gesture adds a chord instead of changing the drag into Execute.
        if (m.buttons & 1 != 0) {
            if (v.primary_map == null) v.primary_map = m.primary;
            m.buttons = (m.buttons & ~@as(u32, 1)) | v.primary_map.?;
        } else v.primary_map = null;
        // devdraw shifts the button bits. Only a shifted button 3
        // has an Acme action (reverse lookup).
        if (m.shift) m.buttons &= ~@as(u32, 3);
        // A button held over empty space can start a gesture on entering
        // a Text. A release while still over empty space does nothing.
        const buttons_changed = m.buttons != v.buttons;
        const entering = v.empty_press or v.buttons == 0;
        const pressed = if (v.empty_press) m.buttons else m.buttons & ~v.buttons;
        v.empty_press = false;
        v.click_time = if (pressed & 1 != 0) m.time else null;
        if (pressed != 0) {
            if (v.typed) |typed| if (v.host.get(typed.id)) |owner| v.commitTyping(owner, 'M');
            v.typed = null;
        }
        // frselect tracks the complete mask present when B1 enters a Text.
        // Only a later change ends selection and starts processing chords.
        if (buttons_changed and v.buttons == v.selection_buttons and !entering) {
            if (m.buttons == 0 or v.selection_buttons != 1) v.finishClick(m.time);
            if (v.selection_buttons != 1 and m.buttons != 0) v.chord = true;
            v.selection_buttons = 1;
        }
        v.buttons = m.buttons;
        if (v.double_drag) |start| {
            // textselect waits for 3 pixels of motion. Then frselect
            // starts at the original click within the selected word.
            if (!buttons_changed and m.buttons == v.selection_buttons) {
                if (@abs(m.x - start.point.x) < 3 and @abs(m.y - start.point.y) < 3) return;
                // The threshold event wakes textselect. It restores the
                // press coordinates before frselect reads its first move.
                m.x = start.point.x;
                m.y = start.point.y;
                if (v.last_click) |*c| c.retry_at = if (v.tagging) v.tag_anchor else v.anchor;
                if (v.tagging) v.tag_anchor = start.at else v.anchor = start.at;
            }
            v.double_drag = null;
        }
        if (buttons_changed or m.buttons != v.selection_buttons) v.selection_scroll = null;
        v.shift = m.shift;
        if (v.scroll_hold != null) return v.moveScroll(m, Io.Timestamp.now(v.host.io, .awake).toMilliseconds());
        if (v.drag != null) return v.dragTag(m);
        if (v.header_sweep != null) return v.headerSweepMouse(m);
        if (v.sweep != null) return v.sweepMouse(m);
        if (m.buttons == 0) {
            v.chord_op = 0;
            v.chord_change = null;
        } else if (!entering and m.buttons != v.selection_buttons and m.buttons & 1 != 0 and m.buttons & 6 != 0 and (v.anchor != null or v.tagging)) {
            // Releasing one button can reveal another held chord. Motion
            // without a button change must not restart a reversed chord.
            if (!buttons_changed) return;
            return v.mouseChord(m.buttons);
        } else if (v.chord) {
            // textselect owns the selection until every button is up.
            // Undo clears chord_op, but a held B2 or B3 can still be
            // joined by B1 again to edit the restored range.
            return;
        }
        if (pressed & 24 != 0) {
            // A wheel changes the button mask, ending frselect. Ignore
            // subsequent motion until release, while still allowing chords.
            if (m.buttons & 1 != 0) {
                // Releasing B1 first bypasses finishClick. Cancel the
                // pending double-click here for either release order.
                v.last_click = null;
                v.chord = true;
                return;
            }
            return v.wheel(m, pressed & 8 == 0);
        }
        if (pressed != 0) {
            v.prompt = .none;
            v.tagging = false;
            v.header = null;
        }
        // frselect keeps the original tag but uses the actual pointer
        // position, including rows above and below its frame.
        if (v.tagging and m.buttons & 1 != 0) {
            const owner = v.activeWindow();
            if (v.header) |index| {
                const band: Band = if (index == 0) .row else .column;
                const col = if (index == 0) 0 else @min(index - 1, v.visible() - 1);
                return v.tag(col, band, owner, draw.Pt(m.x, m.y));
            }
            const col = @min(v.selected, v.visible() - 1);
            return v.tag(col, .file, owner, draw.Pt(m.x, m.y));
        }
        if (m.buttons & 1 == 0) v.anchor = null;
        if (m.buttons == 0) v.chord = false;
        // Independent execute/look sweeps leave textselect's click pending.
        // A chord with button 1 cancels it in mouseChord.
        if (pressed & ~@as(u32, 7) != 0) v.last_click = null;
        if (pressed & 6 != 0 and m.buttons & 1 == 0) v.sweep_press = m;
        if (m.y < v.headerHeight(0) and v.anchor == null) {
            if (pressed & 7 != 0) {
                // The row has a scroll rectangle but no drag operation.
                if (m.x < v.target.r.min.x + v.scroll_width or m.y >= v.headerHeight(0) - v.divider) {
                    v.empty_press = true;
                    return;
                }
                try v.tag(0, .row, v.activeWindow(), draw.Pt(m.x, m.y));
            }
            return;
        }
        if (v.ncol == 0) return;
        const i = v.hitColumn(m.x);
        // A press on a border can enter a Text later. A drag that
        // already started in a Text still belongs to the original frame.
        if (pressed != 0 and (!draw.ptinrect(draw.Pt(m.x, m.y), v.pane(i)) or
            (m.y >= v.bodyTop(i) - v.divider and m.y < v.bodyTop(i))))
        {
            v.empty_press = true;
            return;
        }
        if (pressed != 0 and v.beginDrag(i, m)) return;
        if (pressed != 0 and m.y >= v.headerHeight(0)) {
            const hit = if (m.y < v.bodyTop(i)) v.paneWindow(i, m.y) else v.fileAt(i, draw.Pt(m.x, m.y));
            if (hit) |pane_window| {
                // Selecting a collapsed window restores its previous height.
                // Keep this click relative to the tag that was hit.
                const old_top = v.slot(i, pane_window).min.y;
                if (pressed & 1 != 0 and m.x >= v.pane(i).min.x + v.scroll_width) v.client_column = v.columnAt(i);
                v.activate(pane_window.id);
                if (m.y >= old_top and m.y < old_top + v.fileHeight(pane_window)) {
                    m.y += v.slot(i, pane_window).min.y - old_top;
                }
            } else {
                if (m.y < v.bodyTop(i) and m.x >= v.pane(i).min.x + v.scroll_width) {
                    const owner = v.activeWindow();
                    v.selected = v.columnAt(i);
                    if (pressed & 1 != 0) v.client_column = v.selected;
                    return v.tag(i, .column, owner, draw.Pt(m.x, m.y));
                }
                if (m.y >= v.bodyTop(i) and pressed & 7 != 0) {
                    v.empty_press = true;
                }
                return;
            }
        }
        const w = v.activeWindow() orelse return;
        const text = w.doc.body.items;
        // The divider below the tag maps to the first body row. It
        // belongs to neither the tag square nor the scrollbar.
        const body_top = v.slot(i, w).min.y + v.fileHeight(w);
        if (m.y < body_top - 1 and v.anchor == null) {
            const band: Band = if (m.y < v.headerHeight(0)) .row else if (m.y < v.bodyTop(i)) .column else .file;
            if (pressed & 7 != 0) {
                try v.tag(i, band, w, draw.Pt(m.x, m.y));
            }
            return;
        }
        if (m.x < v.pane(i).min.x + v.scroll_width and m.y >= body_top and pressed != 0) {
            // Acme dispatches only a single button inside the scrollbar.
            // A simultaneous press can become a scroll when one is lifted.
            if (m.buttons != 1 and m.buttons != 2 and m.buttons != 4) {
                v.empty_press = true;
                return;
            }
            const now = Io.Timestamp.now(v.host.io, .awake).toMilliseconds();
            const button = if (v.host.reverse_scroll and m.buttons != 2) m.buttons ^ 5 else m.buttons;
            v.scroll_hold = .{ .id = w.id, .button = button, .y = v.pinScroll(w, m), .debounce = now + 200, .due = now + 280 };
            _ = try v.scrollStep();
            // With -r, textscroll tests the swapped button for repeats.
            // Drain the original button until release after the first step.
            if (button != m.buttons) {
                v.scroll_hold = null;
                v.chord = true;
            }
            return;
        }
        if (m.buttons & 1 != 0 or pressed & 6 != 0) {
            var f = try v.bodyFrame(w, v.bodyArea(@min(v.selected, v.visible() - 1), w));
            defer f.deinit();
            const pos = advance(text, w.origin, selectionPoint(&f, draw.Pt(m.x, m.y)));
            if (pressed & 6 != 0 and m.buttons & 1 == 0) {
                v.warning = "";
                v.sweep = Sweep.start(w, false, pos, pressed, m.shift);
                return;
            }
            if (pressed & 1 != 0) {
                v.selection_buttons = m.buttons;
                v.snarf_source = null;
                v.lookup_owner = null;
                v.selection_owner = w.id;
                v.selection_tag = false;
                v.selection_header = null;
                if (v.secondClick(w.id, false, null, pos, w.dot)) {
                    w.dot = doubleClick(text, pos);
                    v.anchor = w.dot.start;
                    return;
                }
            }
            if (v.anchor != null) v.selectionEdge(w, &f, draw.Pt(m.x, m.y), false);
            const anchor = @min(text.len, v.anchor orelse pos);
            v.anchor = anchor;
            w.dot = .{ .start = @min(anchor, pos), .end = @max(anchor, pos) };
        }
    }
};
// Keep the 9P server responsive while the optional mount helper runs.
// mount9p takes a connected descriptor. 9pfuse accepts the service address.
fn mountWorker(h: *Host, path: Str, target: Str) Io.Cancelable!void {
    mountService(h, path, target) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        std.debug.print("acme: mount {s}: {s}\n", .{ target, @errorName(err) });
    };
}
fn mountService(h: *Host, path: Str, target: Str) !void {
    if (@import("builtin").os.tag == .windows) return error.UnsupportedMount;
    const io = h.io;
    const endpoint = try Io.net.UnixAddress.init(path);
    const stream = try endpoint.connect(io);
    defer stream.close(io);
    const input: Io.File = .{ .handle = stream.socket.handle, .flags = .{ .nonblocking = false } };
    var child = std.process.spawn(io, .{
        .argv = &.{ "mount9p", "-", target },
        .environ_map = h.command_env,
        .stdin = .{ .file = input },
    }) catch |err| switch (err) {
        error.FileNotFound => blk: {
            const addr = try std.fmt.allocPrint(std.heap.page_allocator, "unix!{s}", .{path});
            defer std.heap.page_allocator.free(addr);
            break :blk try std.process.spawn(io, .{ .argv = &.{ "9pfuse", addr, target }, .environ_map = h.command_env, .stdin = .ignore });
        },
        else => return err,
    };
    defer child.kill(io);
    switch (try child.wait(io)) {
        .exited => |status| if (status != 0) return error.MountFailed,
        else => return error.MountFailed,
    }
}
fn service(s: *post.Service, h: *Host) !void {
    // libthread's -D writes a thread log. Keep this worker log in the
    // private namespace and leave the application's stderr intact.
    if (h.debug_threads) {
        var buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = try std.fmt.bufPrint(&buf, "{s}.tlog", .{s.path});
        h.log_file = Io.Dir.cwd().createFile(h.io, path, .{ .exclusive = true }) catch |err| blk: {
            std.debug.print("acme: {s}: {s}\n", .{ path, @errorName(err) });
            break :blk null;
        };
    }
    defer if (h.log_file) |f| f.close(h.io);
    h.trace("acme: 9P service started\n");
    defer h.trace("acme: 9P service stopped\n");
    var group: Io.Group = .init;
    defer group.cancel(h.io);
    if (h.mountpoint) |target| try group.concurrent(h.io, mountWorker, .{ h, s.path, target });
    try s.run(h.io, h, Host.session);
}
fn interactive(h: *Host, env: *const std.process.Environ.Map, font: *Font, alternate: *Font, start_directory: bool, desktop: @import("window.zig").Desktop) !void {
    const io = h.io;
    const a = h.a;
    if (font.height > 290 or alternate.height > 290) return error.FontTooLarge;
    var x: XWindow = undefined;
    try x.openResizable(io, a, env, "acme", h.size.w, h.size.h);
    if (@import("builtin").os.tag == .windows) x.notify_capture_loss = true;
    defer x.close();
    try x.enableEditorKeys();
    var view = View{ .host = h, .font = font, .alternate = alternate, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, h.size.w, h.size.h), draw.XRGB32) };
    defer view.target.deinit();
    defer view.entry.deinit(a);
    view.divider = desktop.scale(2);
    view.tick_scale = desktop.scale(1);
    view.scroll_width = desktop.scale(12);
    view.text_gutter = view.scroll_width + desktop.scale(4);
    view.clip.attach(io, env, &x);
    defer view.clip.deinit(a);
    view.initialLayout(start_directory);
    h.editor = &view;
    defer {
        // Commands may still complete and write to +Errors after the
        // service stops. Detach the view before releasing its images.
        h.mutex.lockUncancelable(io);
        h.editor = null;
        h.mutex.unlock(io);
    }
    var isolated: ?std.process.Environ.Map = null;
    defer if (isolated) |*local| {
        h.command_env = env;
        local.deinit();
    };
    var listener = post.listen(io, a, h.user, env, "acme") catch |err| blk: {
        if (@import("builtin").os.tag != .windows or err == error.OutOfMemory or err == error.Canceled) return err;
        // A second desktop must never send win to the first editor.
        // Keep its child commands isolated even if posting also fails here.
        isolated = try env.clone(a);
        const private = try std.fmt.allocPrint(a, "plan9.acme.{d}", .{std.os.windows.GetCurrentProcessId()});
        defer a.free(private);
        try isolated.?.put("NAMESPACE", private);
        h.command_env = &isolated.?;
        break :blk post.listen(io, a, h.user, &isolated.?, "acme") catch |post_err| {
            std.debug.print("acme: 9P service unavailable: {s}\n", .{@errorName(post_err)});
            return editLoop(h, &view, &x);
        };
    };
    defer listener.deinit(io);
    var worker = try io.concurrent(service, .{ &listener, h });
    defer worker.cancel(io) catch {};
    const ns = std.fs.path.dirname(listener.path) orelse ".";
    const addr = try std.fmt.allocPrint(a, "unix!{s}/plumb", .{ns});
    defer a.free(addr);
    var slot: [1]Str = undefined;
    var plumbing = Plumbing{ .io = io, .address = addr, .user = h.user, .queue = .init(&slot) };
    var subscription = io.concurrent(Plumbing.run, .{&plumbing}) catch return editLoop(h, &view, &x);
    defer plumbing.stop(&subscription);
    view.plumbing = &plumbing;
    return editLoop(h, &view, &x);
}
// Request recovery from the event loop. No allocation, locking or file
// operations are safe in a signal handler.
var hung_up = std.atomic.Value(bool).init(false);
fn requestRecovery(_: std.posix.SIG) callconv(.c) void {
    hung_up.store(true, .monotonic);
}
const can_hangup = @import("builtin").os.tag != .windows;
fn editLoop(h: *Host, view: *View, x: *XWindow) !void {
    const io = h.io;
    var repaint = true;
    var pending: usize = 0;
    var box = false;
    // Wait for the window service to be listening before starting win.
    if (h.programs.items.len != 0) {
        try h.mutex.lock(io);
        defer h.mutex.unlock(io);
        try h.restorePrograms(h.programs.items);
        h.programs.clearRetainingCapacity();
    }
    hung_up.store(false, .monotonic);
    var old: if (can_hangup) std.posix.Sigaction else void = undefined;
    if (can_hangup) {
        std.posix.sigaction(.HUP, null, &old);
        if (old.handler.handler != @as(@TypeOf(old.handler.handler), @ptrFromInt(1))) {
            std.posix.sigaction(.HUP, &.{ .handler = .{ .handler = requestRecovery }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
        }
    }
    defer if (can_hangup) std.posix.sigaction(.HUP, &old, null);
    const using_x11 = switch (@import("builtin").os.tag) {
        .windows => false,
        .macos => x.* == .x11,
        else => true,
    };
    // rio Delete can close the X connection without sending DestroyNotify.
    // Losing devdraw is a hangup in plan9port, including during a repaint.
    while (!hung_up.load(.monotonic)) {
        var warp: ?draw.Point = null;
        const timeout = if (repaint) 0 else view.scrollWait(Io.Timestamp.now(io, .awake).toMilliseconds());
        const event: XWindow.Event = if (try x.waitEvent(timeout)) x.event() catch |err| {
            if (using_x11 and (err == error.EndOfStream or err == error.ReadFailed)) break;
            return err;
        } else .ignored;
        {
            try h.mutex.lock(io);
            defer h.mutex.unlock(io);
            view.finishCollection() catch |err| {
                view.warning = @errorName(err);
            };
            if (try view.showRequested()) repaint = true;
            if (view.plumbing) |plumbing| {
                if (view.receivePlumb(plumbing) catch |err| blk: {
                    view.warning = @errorName(err);
                    break :blk true;
                }) {
                    try x.foreground();
                    repaint = true;
                }
            }
            switch (event) {
                .key => |k| {
                    try view.keyboardInput(k);
                    repaint = true;
                },
                .mouse => |m| {
                    try view.mouse(m);
                    if (view.drag == null) repaint = true;
                },
                .close => {
                    if (using_x11) break;
                    // WM_CLOSE leaves the HWND intact until we destroy it.
                    // Consume the request once so the warning can be read
                    // and the buffer saved before a second close.
                    if (@import("builtin").os.tag != .windows) return;
                    x.closing = false;
                    view.prompt = .none;
                    try view.requestExit();
                    repaint = true;
                },
                .expose => repaint = true,
                .ignored => if (x.takeResize()) |size| {
                    const resized = try Image.init(h.a, draw.Rect(0, 0, size.w, size.h), draw.XRGB32);
                    view.resize(resized);
                    repaint = true;
                },
            }
            if (h.replies.items.len != 0) view.replay() catch |err| {
                view.warning = @errorName(err);
            };
            if (box != (view.drag != null)) {
                box = view.drag != null;
                const x11 = if (h.command_env) |env| eq(env.get("PLAN9_DISPLAY") orelse "", "x11") else false;
                try x.setCursor(if (!box) null else if (x11) View.x_box_cursor else View.box_cursor);
            }
            if (view.closing) return;
            try view.showWarning();
            if ((view.scroll_hold != null or view.selection_scroll != null) and try view.repeatScroll(Io.Timestamp.now(io, .awake).toMilliseconds())) repaint = true;
            if (h.changed) repaint = true;
            h.changed = false;
            // A burst of typing or mouse motion needs only one redraw.
            // Limit batches to keep the display responsive during drags.
            if (repaint and pending < 16 and try x.waitEvent(0)) {
                pending += 1;
                continue;
            }
            pending = 0;
            if (repaint) try view.paint();
            warp = view.warp;
            view.warp = null;
            if (warp) |pt| view.pointer = pt;
        }
        if (repaint) x.present(view.target) catch |err| {
            if (using_x11 and err == error.WriteFailed) break;
            return err;
        };
        if (warp) |pt| x.warp(pt);
        repaint = false;
    }
    hung_up.store(true, .monotonic);
    try h.mutex.lock(io);
    defer h.mutex.unlock(io);
    // The UI is gone, so report recovery errors to stderr via the caller.
    const path = try view.defaultDump();
    defer h.a.free(path);
    try view.saveDump(path);
}

test "keyboard changes report rune ranges and update the 9P selection" {
    const a = std.testing.allocator;
    var h = Host{ .a = a, .io = std.testing.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("test");
    w.readers = 1;
    try w.editFrom(&h, zero, "λabc", 'K');
    try w.editFrom(&h, .{ .start = 2, .end = 4 }, "Ω", 'K');
    try std.testing.expectEqualStrings("λΩc", w.doc.body.items);
    try std.testing.expectEqualStrings("KI0 4 0 4 λabc\nKD1 3 0 0 \nKI1 2 0 1 Ω\n", w.events.items);
    try std.testing.expectEqual(2, previous(w.doc.body.items, 4));
    try std.testing.expectEqual(4, advance(w.doc.body.items, 0, 2));
}

test "Acme Unicode movement, forward delete, clip and branching undo" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("scratch");
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var view = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer view.target.deinit();
    defer view.entry.deinit(a);
    defer view.clip.deinit(a);
    try w.replace(&h, zero, "ab\nλ🚀\nZ");
    try view.key(0xf011);
    try view.key(0xf011);
    try view.key(0xf011);
    try t.expectEqual(5, w.dot.start);
    try view.key(127);
    try t.expectEqualStrings("ab\nλ\nZ", w.doc.body.items);
    try view.key(26);
    try t.expectEqualStrings("ab\nλ🚀\nZ", w.doc.body.items);
    try view.key(25);
    try view.key(2);
    try view.key(24);
    try t.expectEqual(0, w.doc.body.items.len);
    try view.key(22);
    try t.expectEqualStrings("ab\nλ\nZ", w.doc.body.items);
    try view.key(26);
    try view.key('x');
    try view.key(25);
    try t.expectEqualStrings("x", w.doc.body.items);
    try view.key(26);
    try view.key(26);
    try view.key(26);
    try view.key(26);
    try t.expect(!w.doc.dirty);
}

test "Acme row and column tags, dirty square, resized split and focus" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    try v.key('A');
    try v.paint();
    try t.expectEqual(0x000099, v.target.pixel(draw.Pt(5, 2 * v.top + 5)));
    try v.mouse(.{ .buttons = 2, .x = 20, .y = 4, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = 20, .y = 4, .time = 2 });
    try t.expectEqual(2, v.ncol);
    try t.expectEqual(1, v.stack(1).len);
    try v.mouse(.{ .buttons = 2, .x = 500, .y = v.top + 2, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = 500, .y = v.top + 2, .time = 4 });
    try v.key('B');
    try v.paint();
    try t.expectEqual(0, v.target.pixel(draw.Pt(478, 100)));
    try t.expectEqual(0, v.target.pixel(draw.Pt(479, 100)));
    try t.expectEqualStrings("B", (try v.current()).doc.body.items);
    try v.mouse(.{ .buttons = 1, .x = 30, .y = 3 * v.top + 2, .time = 3 });
    try t.expectEqual(w.id, v.focus);
    const narrow = try Image.init(a, draw.Rect(0, 0, 175, 80), draw.XRGB32);
    v.target.deinit();
    v.target = narrow;
    try v.paint();
    try t.expectEqual(2, v.visible());
    try t.expectEqual(2, v.ncol);
    try w.rename(a, "file");
    try v.execute(w, "Exit");
    try t.expect(!v.closing and v.warning.len == 0);
    try t.expectEqualStrings("file modified\n", h.get(h.error_window.?).?.doc.body.items);
    try v.key('!');
    try v.execute(w, "Exit");
    try t.expect(!v.closing);
    try v.execute(w, "Exit");
    try t.expect(v.closing);
}

test "Acme path entry edits Unicode, cancels, protects existing files and focuses unsaved windows" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "tmp ψ.txt";
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "initial" });
    const path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, file });
    defer a.free(path);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 180, 120), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    try v.key('A');
    try v.key(19);
    try v.key('ψ');
    try v.key(0xf011);
    try v.key('λ');
    try t.expectEqualStrings("λψ", v.entry.items);
    try v.key(127);
    try t.expectEqualStrings("λ", v.entry.items);
    try v.key(27);
    try t.expectEqualStrings("A", w.doc.body.items);
    try v.key(19);
    try v.clip.write(a, path);
    try v.key(22);
    try v.paint();
    try v.key(10);
    try t.expect(v.warning.len > 0);
    try t.expect(w.doc.dirty and w.name_len == 0);
    try v.key(15);
    try v.key(22);
    try v.key(10);
    const opened = try v.current();
    try t.expectEqualStrings("initial", opened.doc.body.items);
    try v.key('!');
    v.activate(w.id);
    try v.key(15);
    try v.key(22);
    try v.key(10);
    try t.expectEqual(opened.id, v.focus);
    try t.expectEqualStrings("!initial", opened.doc.body.items);
}

test "Acme button three opens a directory entry, refreshes Get and wraps literal searches" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = "a θ.txt";
    try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "greeting_ψ\n\ngreeting_ψ" });
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    defer a.free(path);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 400, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    try v.openPath(path);
    const dir = try v.current();
    try t.expectEqualStrings(file ++ "\n", dir.doc.body.items);
    try tmp.dir.createDir(t.io, "folder", .default_dir);
    try v.execute(dir, "Get");
    try t.expectEqualStrings(file ++ "\nfolder/\n", dir.doc.body.items);
    try v.mouse(.{ .buttons = 4, .x = 20, .y = 3 * v.top + 3, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = 20, .y = 3 * v.top + 3, .time = 1 });
    const opened = try v.current();
    try t.expectEqualStrings("greeting_ψ\n\ngreeting_ψ", opened.doc.body.items);
    try v.look(opened, 1);
    try t.expectEqual("greeting_ψ\n\n".len, opened.dot.start);
    const body = v.bodyArea(0, opened);
    try t.expectEqual(draw.Pt(body.min.x + 4, body.min.y + font.height * 3 - 4), v.warp.?);
    v.warp = null;
    try v.look(opened, opened.dot.start);
    try t.expectEqual(0, opened.dot.start);
    try t.expectEqual(draw.Pt(body.min.x + 4, body.min.y + font.height - 4), v.warp.?);
    v.warp = null;
    try v.action(opened, 'R', zero, false);
    try t.expectEqual(draw.Pt(body.min.x + 4, body.min.y + font.height * 3 - 4), v.warp.?);
    try opened.tag.appendSlice(a, " greeting_ψ");
    opened.tag_dot = .{ .start = opened.tag.items.len - "greeting_ψ".len, .end = opened.tag.items.len };
    v.warp = null;
    try v.action(opened, 'l', .{ .start = opened.tag_dot.start, .end = opened.tag_dot.start }, false);
    try t.expectEqual(0, opened.dot.start);
    try t.expect(v.warp == null);
    try v.openPath(path);
    try t.expectEqual(dir.id, v.focus);
    try v.look(dir, file.len + 1);
    try t.expect((try v.current()).isdir);
    try t.expect((try v.current()).doc.body.items.len == 0);
}

test "Acme waits for a held border press to enter text before starting selection" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    try w.doc.body.appendSlice(a, "first\nsecond\nthird\n");
    const next = try v.newWindow();
    try v.split();
    const focus = v.focus;
    const border = v.pane(0).max.x;
    const gap = v.slot(0, next).min.y - 1;
    for ([_]draw.Point{ draw.Pt(30, 15), draw.Pt(3, 32), draw.Pt(30, gap), draw.Pt(border, 53) }) |pt| {
        for ([_]u32{ 1, 2, 4 }) |button| {
            try v.mouse(.{ .buttons = button, .x = pt.x, .y = pt.y, .time = 1 });
            try t.expect(v.empty_press and v.anchor == null and v.sweep == null and v.drag == null);
            try v.mouse(.{ .buttons = 0, .x = pt.x, .y = pt.y, .time = 2 });
            try t.expectEqual(focus, v.focus);
        }
        try v.wheel(.{ .buttons = 16, .x = pt.x, .y = pt.y, .time = 3 }, true);
        try t.expectEqual(0, w.origin);
    }
    try v.mouse(.{ .buttons = 1, .x = border, .y = 53, .time = 10 });
    try v.mouse(.{ .buttons = 1, .x = 17, .y = 68, .time = 11 });
    for ([_]u32{ 1, 3, 1, 0 }, 0..) |buttons, i|
        try v.mouse(.{ .buttons = buttons, .x = 98, .y = 68, .time = @intCast(12 + i) });
    try t.expectEqualStrings("second", try v.clip.read(a));
    try t.expectEqualStrings("first\n\nthird\n", w.doc.body.items);
}

test "Acme B2 and B3 sweep from the divider and enter from the partial bottom row" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.replace(&h, zero, "αone\nβtwo\nγthree\n");
    try v.paint();
    const body = v.bodyArea(0, w);
    const y = body.min.y + font.height + 2;
    const x = body.min.x + try font.stringWidth("βt");
    w.readers = 1;
    for ([_]u32{ 2, 4 }, [_]Str{ "MX", "ML" }) |b, op| {
        for ([_]i32{ 3, v.scroll_width, body.min.x }) |start| {
            try v.mouse(.{ .x = start, .y = body.min.y - 1, .buttons = b, .time = 1 });
            try v.mouse(.{ .x = x, .y = y, .buttons = b, .time = 20 });
            try v.mouse(.{ .x = x, .y = y, .buttons = 0, .time = 40 });
            try t.expectEqualStrings(op, w.events.items[0..2]);
            try t.expectEqualStrings("0 7 0 7 αone\nβt\n", w.events.items[2..]);
            w.events.clearRetainingCapacity();
        }
        try v.mouse(.{ .x = v.scroll_width, .y = body.max.y - 1, .buttons = b, .time = 60 });
        try t.expect(v.empty_press and v.sweep == null);
        try v.mouse(.{ .x = x, .y = y, .buttons = b, .time = 80 });
        try v.mouse(.{ .x = 3, .y = y, .buttons = b, .time = 100 });
        try v.mouse(.{ .x = 3, .y = y, .buttons = 0, .time = 120 });
        try t.expectEqualStrings(op, w.events.items[0..2]);
        try t.expectEqualStrings("5 7 0 2 βt\n", w.events.items[2..]);
        w.events.clearRetainingCapacity();
    }

    // xselect stays in the visible frame even if a sweep is held
    // beyond the scrollbar for several primary-selection scroll ticks.
    const line = "αβ\n";
    w.doc.body.clearRetainingCapacity();
    for (0..100) |_| try w.doc.body.appendSlice(a, line);
    const origin = 10 * line.len;
    w.origin = origin;
    const rows: usize = @intCast(@divTrunc(draw.Dy(body), font.height));
    for ([_]u32{ 2, 4 }) |button| {
        for ([_]i32{ body.min.y - 1, body.max.y + 1 }, [_]usize{ origin, origin + rows * line.len }) |edge, endpoint| {
            try v.mouse(.{ .x = body.min.x, .y = y, .buttons = button, .time = 200 });
            try v.mouse(.{ .x = 4, .y = edge, .buttons = button, .time = 230 });
            try t.expect(!try v.repeatScroll(670));
            try t.expectEqual(origin, w.origin);
            try t.expectEqual(endpoint, v.sweep.?.point);
            try v.mouse(.{ .x = 4, .y = edge, .buttons = 0, .time = 680 });
        }
    }
}

test "Acme directory B3 prefers a matching filename under the pointer inside a spaced entry" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "alpha", "alpha beta", "beta" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = name });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 420, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(path);
    try v.openPath(path);
    const dir = try v.current();
    try t.expectEqualStrings("alpha\nalpha beta\nbeta\n", dir.doc.body.items);
    for ([_]usize{ 7, 13, 7 }, [_]Str{ "alpha", "beta", "alpha beta" }, [_]usize{ 6, 12, 6 }, 0..) |at, name, start, i| {
        v.activate(dir.id);
        dir.dot = if (i == 2) .{ .start = 6, .end = 16 } else zero;
        dir.readers = 1;
        dir.events.clearRetainingCapacity();
        try v.look(dir, at);
        var events = Io.Reader.fixed(dir.events.items);
        const e = (try @import("acme.zig").Event.read(&events)).?;
        const full = try std.fs.path.join(a, &.{ path, name });
        defer a.free(full);
        try t.expectEqual(start, e.expanded.q0);
        try t.expectEqual(start + name.len, e.expanded.q1);
        try t.expectEqualStrings(full, e.expanded.text.bytes());
        dir.readers = 0;
        try v.look(dir, at);
        try t.expectEqualStrings(name, (try v.current()).doc.body.items);
    }
}

test "Acme directory B3 recognizes addresses even when a literal colon name exists" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "alpha", "alpha:2", "beta:2" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "first\nsecond\n" });
    try tmp.dir.createDir(t.io, "more", .default_dir);
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(path);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 420, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    try v.openPath(path);
    const dir = try v.current();
    try t.expectEqualStrings("alpha\nalpha:2\nbeta:2\nmore/\n", dir.doc.body.items);
    dir.readers = 1;
    try v.look(dir, 15);
    try t.expectEqualStrings("ML15 15 2 0 \nML14 18 0 4 beta\n", dir.events.items);
    dir.events.clearRetainingCapacity();
    try v.look(dir, 25);
    var events = Io.Reader.fixed(dir.events.items);
    const e = (try @import("acme.zig").Event.read(&events)).?;
    try t.expectEqual(26, e.expanded.q1);
    try t.expect(std.mem.endsWith(u8, e.expanded.text.bytes(), "/more"));
    dir.readers = 0;
    for ([_]Range{ zero, .{ .start = 6, .end = 13 } }) |selection| {
        v.activate(dir.id);
        dir.dot = selection;
        try v.look(dir, 7);
        const file = try v.current();
        try t.expect(std.mem.endsWith(u8, try file.path(), "/alpha"));
        try t.expectEqualStrings("second\n", file.doc.body.items[file.dot.start..file.dot.end]);
    }
    try v.openReference("alpha:2", path, .prompt);
    try t.expect(std.mem.endsWith(u8, try (try v.current()).path(), "/alpha:2"));
}

test "Acme directory B3 falls back to a word after the listed file disappears" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old.txt", .data = "file" });
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(path);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 420, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    try v.openPath(path);
    const dir = try v.current();
    dir.readers = 1;
    try v.look(dir, 1);
    try t.expect(std.mem.startsWith(u8, dir.events.items, "ML1 1 7 0 \nML0 7 5 "));
    dir.events.clearRetainingCapacity();
    try tmp.dir.deleteFile(t.io, "old.txt");
    try v.look(dir, 1);
    try t.expectEqualStrings("ML1 1 2 0 \nML0 3 0 3 old\n", dir.events.items);
    dir.readers = 0;
    try v.look(dir, 1);
    try t.expectEqual(dir.id, v.focus);
    try t.expectEqualStrings("old", dir.doc.body.items[dir.dot.start..dir.dot.end]);
}

test "Acme directory columns use the font width, preserve spaces and reflow the same snapshot" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    h.tabs[0] = try h.measureTab(&font);
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 420, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "000", "abc", "def", "ghi", "jkl", "mno", "pqr", "stu", "vwx", "y z", ".hidden", "a.o" }) |name|
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = name });
    try tmp.dir.createDir(t.io, "bbb", .default_dir);
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(path);
    try v.openPath(path);
    const dir = try v.current();
    try v.paint();
    try t.expectEqual(27, dir.tabWidth(&h));
    try t.expectEqualStrings(".hidden\t\tbbb/\t\tmno\t\ty z\n000\t\tdef\t\t\tpqr\na.o\t\t\tghi\t\t\tstu\nabc\t\t\tjkl\t\t\tvwx\n", dir.doc.body.items);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "new", .data = "later" });
    try v.split();
    try v.paint();
    try t.expectEqualStrings(".hidden\t\tjkl\n000\t\tmno\na.o\t\t\tpqr\nabc\t\t\tstu\nbbb/\t\tvwx\ndef\t\t\ty z\nghi\n", dir.doc.body.items);
    v.activate(dir.id);
    try v.look(dir, std.mem.find(u8, dir.doc.body.items, "y z").?);
    try t.expectEqualStrings("y z", (try v.current()).doc.body.items);
}
test "Stacked Acme file panes keep focus and selection through resizing and deletion" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const first = try v.newWindow();
    try v.key('a');
    try v.key(14);
    const second = try v.current();
    try v.key('b');
    try v.paint();
    const top = v.bodyArea(0, first);
    const bottom = v.bodyArea(0, second);
    try t.expectEqual(2, v.stack(0).len);
    try t.expectEqual(top.max.y + 2 + v.top, bottom.min.y);
    for (0..2) |dy| {
        const offset: i32 = @intCast(dy);
        try t.expectEqual(0, v.target.pixel(draw.Pt(790, top.max.y + offset)));
        try t.expectEqual(0, v.target.pixel(draw.Pt(790, font.height + offset)));
        try t.expectEqual(0, v.target.pixel(draw.Pt(790, 2 * font.height + 2 + offset)));
    }
    try t.expectEqual(0x8888cc, v.target.pixel(draw.Pt(790, top.min.y - 1)));
    try t.expectEqual(0x8888cc, v.target.pixel(draw.Pt(5, top.min.y - 1)));
    try v.mouse(.{ .buttons = 1, .x = 18, .y = top.min.y + 1, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = 18, .y = top.min.y + 1, .time = 2 });
    try v.key('!');
    try t.expectEqualStrings("!a", first.doc.body.items);
    try t.expectEqualStrings("b", second.doc.body.items);
    try v.mouse(.{ .buttons = 1, .x = 18, .y = bottom.min.y + 1, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = 18, .y = bottom.min.y + 1, .time = 4 });
    try t.expectEqual(second.id, v.focus);
    try v.split();
    const third = try v.current();
    try t.expectEqual(1, third.column);
    try v.execute(third, "Delcol");
    try t.expect(third.deleted);
    try t.expectEqual(2, v.stack(0).len);
    v.activate(second.id);
    const small = try Image.init(a, draw.Rect(0, 0, 200, 65), draw.XRGB32);
    v.target.deinit();
    v.target = small;
    try v.paint();
    try t.expectEqual(1, v.stack(0).len);
    try t.expectEqual(second, v.stack(0).windows[0]);
    v.cycle();
    try t.expectEqual(first, v.stack(0).windows[0]);
}

test "Acme new files use activecol then seltext after deleting a column" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    var session = Session{ .h = &h };
    defer session.reset();
    const first = try v.newWindow();
    try v.split();
    try v.split();
    v.selection_owner = first.id;
    v.client_column = 1;
    try v.deleteColumn(1);
    const node = (try session.step(.{}, "new")).?;
    try t.expectEqual(0, h.get(node.id).?.column);

    v.selection_header = 2;
    _ = try v.openPathFrom("src/utf.zig", null, 1, false);
    try t.expectEqual(0, (try v.current()).column);
    v.client_column = null;
    try t.expectEqual(1, v.newFileColumn(0));
    v.client_column = null;
    v.selection_header = 0;
    try t.expectEqual(0, v.newFileColumn(0));
    v.client_column = null;
    try t.expectEqual(1, v.newFileColumn(null));
}

test "Acme tag drags resize neighboring panes and move a file across columns" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    _ = try v.newWindow();
    try v.split();
    const upper = try v.current();
    const lower = try v.newWindow();
    try v.key('b');
    try v.mouse(.{ .buttons = 1, .x = 485, .y = v.top + 4, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = 525, .y = v.top + 4, .time = 2 });
    try t.expectEqual(480, v.pane(1).min.x);
    try t.expect(v.drag != null);
    try v.mouse(.{ .buttons = 0, .x = 525, .y = v.top + 4, .time = 3 });
    try t.expectEqual(527, v.pane(1).min.x);
    try t.expectEqual(draw.Pt(533, v.top + 1 + @divTrunc(font.height, 2)), v.warp.?);
    const y = v.slot(1, lower).min.y + 4;
    try v.mouse(.{ .buttons = 1, .x = 531, .y = y, .time = 4 });
    try v.mouse(.{ .buttons = 1, .x = 531, .y = y - 80, .time = 5 });
    try t.expectEqual(y - 4, v.slot(1, lower).min.y);
    try v.mouse(.{ .buttons = 0, .x = 531, .y = y - 80, .time = 5 });
    const changed = v.slot(1, lower).min.y;
    try t.expectEqual(y - 78 - @mod(y - 80 - v.bodyArea(1, upper).min.y, font.height), changed);
    try t.expectEqual(draw.Pt(533, changed + @divTrunc(font.height, 2)), v.warp.?);
    try t.expectEqual(v.slot(1, upper).max.y + 2, changed);
    try v.mouse(.{ .buttons = 1, .x = 531, .y = changed + 4, .time = 6 });
    try v.mouse(.{ .buttons = 0, .x = 100, .y = 250, .time = 7 });
    try t.expectEqual(0, lower.column);
    try t.expectEqual(2, v.stack(0).len);
    try t.expectEqual(1, v.stack(1).len);
    try v.key('c');
    try t.expectEqualStrings("bc", lower.doc.body.items);
    h.editor = &v;
    var session = Session{ .h = &h };
    defer session.reset();
    const node = (try session.step(.{}, "new")).?;
    try t.expectEqual(0, h.get(node.id).?.column);
    try v.paint();
}

test "Acme physical controls insert bytes and menu commands still undo" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test", .autoindent = false };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 400, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    try w.doc.body.appendSlice(a, "abc\r\n");
    try v.typeKey(3);
    try v.typeKey(127);
    try v.typeKey(10);
    try t.expectEqualStrings("\x03\x7f\nabc\r\n", w.doc.body.items);
    try v.execute(w, "Undo");
    try t.expectEqualStrings("abc\r\n", w.doc.body.items);
    w.dot = .{ .start = 0, .end = 2 };
    for ([_]u32{ 3, 24, 22, 26, 25, 19, 14, 15, 18, 13, 10 }) |k| try v.keyboardInput(k);
    try t.expectEqualStrings("\x03\x18\x16\x1a\x19\x13\x0e\x0f\x12\r\nc\r\n", w.doc.body.items);
    try t.expectEqualStrings("ab", try v.clip.read(a));
    try v.key(22);
    try t.expectEqualStrings("ab", w.doc.body.items[w.dot.start..w.dot.end]);
    v.tagging = true;
    v.cursor = w.tag.items.len;
    for ([_]u32{ 24, 13, 10 }) |k| try v.keyboardInput(k);
    try t.expect(std.mem.endsWith(u8, w.tag.items, "\x18\r\n"));
}

test "Acme autoindent groups nonempty lines and copies file tag indentation" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test", .autoindent = true };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 400, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create("one");
    defer v.clip.deinit(a);
    for ("\t xy\nz") |k| try v.typeKey(k);
    try t.expectEqualStrings("\t xy\n\t z", w.doc.body.items);
    try v.key(26);
    try t.expectEqualStrings("", w.doc.body.items);
    try v.key(25);
    try t.expectEqualStrings("\t xy\n\t z", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    for ("xy\nz") |k| try v.typeKey(k);
    try v.key(26);
    try t.expectEqualStrings("", w.doc.body.items);
    for ("\nz") |k| try v.typeKey(k);
    try v.key(26);
    try t.expectEqualStrings("\n", w.doc.body.items);
    w.indent = false;
    for ("xy\nz") |k| try v.typeKey(k);
    try v.key(26);
    try t.expectEqualStrings("\nxy\n", w.doc.body.items);
    w.indent = null;
    v.tagging = true;
    v.cursor = w.tag.items.len;
    for ("\n   one\nsecond") |k| try v.typeKey(k);
    try t.expect(std.mem.endsWith(u8, w.tag.items, "\n   one\n   second"));
}

test "Acme preserves carriage returns and inserts LF in a CRLF file" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test", .autoindent = true };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 400, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    w.file_menu = false; // Opening event disables generated file commands.
    w.readers = 1;
    try w.replace(&h, zero, "a\r\n  β");
    try v.key(10);
    try t.expectEqualStrings("a\r\n  β\n  ", w.doc.body.items);
    try t.expectEqualStrings("KI0 6 0 6 a\r\n  β\nKI6 9 0 3 \n  \n", w.events.items);
    try v.execute(w, "Undo");
    w.dot = .{ .start = 3, .end = 3 };
    try v.typeKey(0xf011);
    try t.expectEqual(2, w.dot.start);
    try v.typeKey(0xf012);
    try t.expectEqual(3, w.dot.start);
    try v.typeKey(8);
    try t.expectEqualStrings("a\r  β", w.doc.body.items);
    try v.paste(w, w.dot, "\n1\r\n2\n", true);
    try t.expectEqualStrings("a\r\n1\r\n2\n  β", w.doc.body.items);
}

test "Acme 9P event writes require complete records and decimal rune positions" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    try w.write(&h, .body, "abcλdef\n");
    var s = Session{ .h = &h };
    defer s.reset();
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .event, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io);
    for ([_]Str{ "ML0 0", "\n", "ML0 0\n\n", "ML0 0_0\n", "ML0 9\n", "ML0 0 1\n", "ML2 1\n" }) |data| {
        const reply = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = data }, h.io);
        try t.expectEqualStrings("bad event syntax", reply.ename);
    }
    try t.expectEqual(0, h.replies.items.len);
    const valid = "KL 0\t8 \nML0+0\n";
    const written = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = valid }, h.io);
    try t.expectEqual(valid.len, written.count);
    try t.expectEqual(2, h.replies.items.len);
    try t.expectEqual('K', h.replies.items[0].origin);
    try t.expectEqual(8, h.replies.items[0].q1);
}

test "Acme mouse events expand Unicode commands and replay client replies only once" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.write(&h, .body, "λμ Font λμ");
    try w.write(&h, .tag, "Send ");
    w.readers = 1;
    try v.mouse(.{ .buttons = 4, .x = 17, .y = v.top * 3 + 2, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = 17, .y = v.top * 3 + 2, .time = 2 });
    try t.expectEqualStrings("ML0 0 2 0 \nML0 2 0 2 λμ\n", w.events.items);
    const font_x = View.gutter + try font.stringWidth("λμ ") + 1;
    try v.mouse(.{ .buttons = 2, .x = font_x, .y = v.top * 3 + 2, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = font_x, .y = v.top * 3 + 2, .time = 4 });
    const tag_x = View.gutter + try font.stringWidth(View.file_text) + 1;
    try v.mouse(.{ .buttons = 2, .x = tag_x, .y = v.top * 2 + 2, .time = 5 });
    try v.mouse(.{ .buttons = 0, .x = tag_x, .y = v.top * 2 + 2, .time = 5 });
    try t.expect(!w.fixed);
    const Event = @import("acme.zig").Event;
    var r = Io.Reader.fixed(w.events.items);
    const lookup = (try Event.read(&r)).?;
    const command = (try Event.read(&r)).?;
    const custom = (try Event.read(&r)).?;
    try t.expectEqual(3, command.original.flag);
    try t.expectEqualStrings("Font", command.expanded.text.bytes());
    try t.expectEqualStrings("Send", custom.expanded.text.bytes());
    try t.expectEqual('x', custom.original.op);
    w.events.clearRetainingCapacity();
    var buf: [96]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try lookup.reply(&out);
    try command.reply(&out);
    try w.write(&h, .event, out.buffered());
    try t.expectError(error.BadEvent, w.write(&h, .event, "MX3 7\nMX0 500\n"));
    try v.replay();
    try t.expect(w.fixed);
    try t.expectEqualStrings("λμ", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqual("λμ Font ".len, w.dot.start);
    try t.expectEqual(0, w.events.items.len);
    try t.expectEqual(0, h.replies.items.len);
}

test "Acme cuts a held B1 drag even when B2 delivers the first motion" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    const text = "abcdeλ\n";
    try w.replace(&h, zero, text);
    const y = v.bodyArea(0, w).min.y + 1;
    const start = View.gutter + 1;
    const end = start + try font.stringWidth("abcde");
    for ([_]bool{ false, true }, 0..) |motion, i| {
        const time: u32 = @intCast(1000 * i);
        try v.mouse(.{ .buttons = 1, .x = start, .y = y, .time = time });
        if (motion) try v.mouse(.{ .buttons = 1, .x = end, .y = y, .time = time + 1 });
        try v.mouse(.{ .buttons = 3, .x = end, .y = y, .time = time + 2 });
        try t.expectEqualStrings("λ\n", w.doc.body.items);
        try t.expectEqualStrings("abcde", try v.clip.read(a));
        for ([_]u32{ 1, 5, 1, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = end, .y = y, .time = time + 3 });
        try t.expectEqualStrings(text, w.doc.body.items);
        try t.expectEqualStrings("abcde", text[w.dot.start..w.dot.end]);
    }
    // A new B1 press inside a prior selection starts a fresh sweep.
    for ([_]u32{ 1, 3, 1, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = start + 12, .y = y, .time = 2000 });
    try t.expectEqualStrings(text, w.doc.body.items);
}

test "Acme empty body chords mark Undo and discard Redo without an edit" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.rename(a, "one");
    try w.replace(&h, zero, "word");
    const y = v.bodyArea(0, w).min.y + 1;
    for ([_]u32{ 1, 3, 1, 0 }, 0..) |buttons, i|
        try v.mouse(.{ .buttons = buttons, .x = View.gutter, .y = y, .time = @intCast(i) });
    try w.history(&h, false);
    try t.expectEqualStrings("word", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);
    try t.expect(w.doc.changes.items.len > 0);

    for ([_]u32{ 1, 3, 1, 0 }, 0..) |buttons, i|
        try v.mouse(.{ .buttons = buttons, .x = View.gutter, .y = y, .time = @intCast(1000 + i) });
    try w.checkMenu(&h);
    try t.expectEqualStrings("one Del Snarf Put | Look ", w.tag.items);
    try w.history(&h, true);
    try t.expectEqualStrings("", w.doc.body.items);

    try w.replace(&h, zero, "word");
    try v.clip.write(a, "");
    for ([_]u32{ 1, 1, 5, 1, 3, 1, 0 }, 0..) |buttons, i|
        try v.mouse(.{ .buttons = buttons, .x = if (i == 0) View.gutter else 200, .y = y, .time = @intCast(2000 + i) });
    try t.expectEqualStrings("word", w.doc.body.items);
    try t.expectEqual(Range{ .start = 0, .end = 4 }, w.dot);
    try w.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);

    // An independent Undo can consume a mark without changing generation.
    try w.replace(&h, zero, "word");
    for ([_]u32{ 1, 3, 1 }, 0..) |buttons, i|
        try v.mouse(.{ .buttons = buttons, .x = View.gutter, .y = y, .time = @intCast(3000 + i) });
    try w.history(&h, false);
    try v.mouse(.{ .buttons = 5, .x = View.gutter, .y = y, .time = 3003 });
    try t.expectEqualStrings("word", w.doc.body.items);
}

test "Acme chord changes follow the held buttons, including releases and modifier taps" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "word");
    w.doc.saved_revision = w.doc.revision;
    w.doc.dirty = false;
    const y = v.bodyArea(0, w).min.y + 1;
    try v.mouse(.{ .buttons = 1, .x = View.gutter, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = 200, .y = y, .time = 2 });
    try v.mouse(.{ .buttons = 3, .x = 200, .y = y, .time = 3 });
    try t.expectEqualStrings("", w.doc.body.items);
    // In textselect the middle button wins while all three are down.
    try v.mouse(.{ .buttons = 7, .x = 200, .y = y, .time = 4 });
    try t.expectEqualStrings("", w.doc.body.items);
    try v.mouse(.{ .buttons = 5, .x = 200, .y = y, .time = 5 });
    try t.expectEqualStrings("word", w.doc.body.items);
    try t.expect(!w.modified());
    try t.expectEqual(Range{ .start = 0, .end = 4 }, w.dot);
    // Motion at the same mask must not initiate another edit after undo.
    try v.mouse(.{ .buttons = 5, .x = 190, .y = y, .time = 6 });
    try t.expect(!w.modified());
    try v.mouse(.{ .buttons = 3, .x = 190, .y = y, .time = 7 });
    try v.keyboardInput(@import("keyboard.zig").Kalt);
    try t.expectEqualStrings("", w.doc.body.items);
    try v.mouse(.{ .buttons = 0, .x = 190, .y = y, .time = 8 });
    try t.expect(v.sweep == null);
    try t.expectEqual(0, h.active_commands);

    // Undo Paste with B2, then lift B1 and B3. B2 is still down, so
    // pressing B1 again cuts the restored selection in the same gesture.
    try w.replace(&h, zero, "bravo");
    try v.mouse(.{ .buttons = 1, .x = View.gutter, .y = y, .time = 1000 });
    try v.mouse(.{ .buttons = 1, .x = 200, .y = y, .time = 1001 });
    try v.mouse(.{ .buttons = 5, .x = 200, .y = y, .time = 1002 });
    try t.expectEqualStrings("word", w.doc.body.items);
    for ([_]u32{ 7, 6, 2 }, 0..) |buttons, j|
        try v.mouse(.{ .buttons = buttons, .x = 200, .y = y, .time = @intCast(1003 + j) });
    try t.expectEqualStrings("bravo", w.doc.body.items);
    try t.expectEqual(Range{ .start = 0, .end = 5 }, w.dot);
    for ([_]u32{ 3, 2, 0 }, 0..) |buttons, j|
        try v.mouse(.{ .buttons = buttons, .x = 200, .y = y, .time = @intCast(1006 + j) });
    try t.expectEqualStrings("", w.doc.body.items);
    try t.expectEqualStrings("bravo", try v.clip.read(a));
    try t.expect(v.sweep == null and v.anchor == null and !v.chord);
}

test "Acme double-click rechecks a collapsed drag at the expansion start on release" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "(alpha [beta])");
    const rect = v.bodyArea(0, w);
    for ([_]Str{ "(", "(a", "(" }, [_]u32{ 499, 499, 500 }, 0..) |prefix, delay, i| {
        const x = rect.min.x + try font.stringWidth(prefix) + 1;
        const y = rect.min.y + 2;
        const base: u32 = @intCast(1000 * i);
        for ([_]u32{ 1, 0, 1 }, 0..) |buttons, j|
            try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = base + @as(u32, @intCast(j)) * 25 });
        try v.mouse(.{ .buttons = 1, .x = x + 5, .y = y, .time = base + 75 });
        try t.expectEqual(w.dot.start, w.dot.end);
        try v.mouse(.{ .buttons = 0, .x = x + 5, .y = y, .time = base + 25 + delay });
        try t.expectEqualStrings(if (i == 0) "alpha [beta]" else "", w.doc.body.items[w.dot.start..w.dot.end]);
    }
}

test "Acme double-click checks the insertion point after intervening typing" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "(alpha [beta])");
    const rect = v.bodyArea(0, w);
    const x = rect.min.x + try font.stringWidth("(") + 1;
    const y = rect.min.y + 2;
    for ([_]u32{ 1, 0 }, 0..) |buttons, j|
        try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = @intCast(j * 25) });
    try v.keyboardInput('k');
    const after = rect.min.x + try font.stringWidth("(k") + 1;
    for ([_]u32{ 1, 0 }, 0..) |buttons, j|
        try v.mouse(.{ .buttons = buttons, .x = after, .y = y, .time = @intCast(150 + j * 25) });
    try t.expectEqualStrings("kalpha", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme double-click selects body delimiters across independent execute and look events" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "(alpha [beta])\n{square}\n");
    w.readers = 1;
    const rect = v.bodyArea(0, w);
    for ([_]u32{ 4, 2 }, [_]Str{ "(", "{" }, [_]Str{ "alpha [beta]", "square" }, 0..) |button, opener, expected, i| {
        const x = rect.min.x + try font.stringWidth(opener) + 1;
        const y = rect.min.y + @as(i32, @intCast(i)) * font.height + 2;
        for ([_]u32{ 1, 0, button, 0, 1, 0 }, 0..) |buttons, j|
            try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = @intCast(i * 1000 + j * 25) });
        try t.expectEqualStrings(expected, w.doc.body.items[w.dot.start..w.dot.end]);
    }
}

test "Acme tag drags into other rows reach the original frame boundaries" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    const content = "left λabc right";
    try w.replace(&h, zero, content);
    try w.write(&h, .tag, content);
    try w.syncMenu(&h);
    for (0..2) |i| try h.headers[i].init(a, content);
    for ([_]View.Band{ .row, .column, .file }, 0..) |band, i| {
        const rect = v.area(0, band, w);
        const text = if (i == 2) w.tag.items else h.headers[i].contents(i);
        const dot = if (i == 2) &w.tag_dot else &h.headers[i].dot;
        const pos = std.mem.find(u8, text, "λabc").?;
        const x = rect.min.x + v.text_gutter + try font.stringWidth(text[0..pos]) + 1;
        const y = rect.min.y + 2;
        const time: u32 = @intCast(i * 1000);
        for ([_]u32{ 1, 0, 1 }, 0..) |buttons, j|
            try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = time + @as(u32, @intCast(j)) });
        try t.expectEqualStrings("λabc", text[dot.start..dot.end]);
        try v.mouse(.{ .buttons = 1, .x = x + 5, .y = y, .time = time + 3 });
        try v.mouse(.{ .buttons = 1, .x = x, .y = v.bodyArea(0, w).min.y + 10, .time = time + 4 });
        try t.expectEqual(Range{ .start = pos, .end = text.len }, dot.*);
        if (i != 0) {
            try v.mouse(.{ .buttons = 1, .x = x, .y = 0, .time = time + 5 });
            try t.expectEqual(Range{ .start = 0, .end = pos }, dot.*);
        }
        // A wheel tick ends frselect, even when B1 remains down.
        const selected = dot.*;
        try v.mouse(.{ .buttons = 17, .x = x, .y = y, .time = time + 6 });
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time + 7 });
        try v.mouse(.{ .buttons = 1, .x = x + 10, .y = y, .time = time + 8 });
        try t.expectEqual(selected, dot.*);
        try v.mouse(.{ .buttons = 0, .x = x, .y = 0, .time = time + 9 });
    }
}

test "Acme double-click starts at release and a drag is not a first click in any text" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    const content = "left λabc right";
    try w.replace(&h, zero, content);
    try w.write(&h, .tag, content);
    try w.syncMenu(&h);
    for (0..2) |i| try h.headers[i].init(a, content);
    for ([_]?View.Band{ .row, .column, .file, null }, 0..) |band, i| {
        const rect = if (band) |b| v.area(0, b, w) else v.bodyArea(0, w);
        const dot = if (i == 3) &w.dot else if (i == 2) &w.tag_dot else &h.headers[i].dot;
        const text = if (i == 3) w.doc.body.items else if (i == 2) w.tag.items else h.headers[i].contents(i);
        const start = std.mem.find(u8, text, "λabc").?;
        const pos = start + "λa".len;
        const left = if (i == 3) rect.min.x else rect.min.x + v.text_gutter;
        const x = left + try font.stringWidth(text[0..pos]) + 1;
        const y = rect.min.y + 2;
        const time: u32 = @intCast(4000 * i);
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time });
        try t.expectEqual(Range{ .start = pos, .end = pos }, dot.*);
        try v.mouse(.{ .buttons = 1, .x = x + 80, .y = y, .time = time + 1 });
        try v.mouse(.{ .buttons = 0, .x = x + 80, .y = y, .time = time + 2 });
        try t.expect(dot.end > pos);
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time + 3 });
        try t.expectEqual(Range{ .start = pos, .end = pos }, dot.*);
        try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = time + 1000 });
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time + 1499 });
        try v.mouse(.{ .buttons = 1, .x = x + 2, .y = y, .time = time + 1500 });
        try t.expectEqualStrings("λabc", text[dot.start..dot.end]);
        try v.mouse(.{ .buttons = 3, .x = x + 30, .y = y, .time = time + 1510 });
        try t.expectEqualStrings("λabc", try v.clip.read(a));
        try t.expectEqual(Range{ .start = start, .end = start }, dot.*);
        try v.mouse(.{ .buttons = 5, .x = x, .y = y, .time = time + 1520 });
        const after = if (i == 3) w.doc.body.items else if (i == 2) w.tag.items else h.headers[i].contents(i);
        try t.expectEqualStrings("λabc", after[dot.start..dot.end]);
        try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = time + 1530 });
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time + 1600 });
        try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = time + 1601 });
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time + 2101 });
        try t.expectEqual(Range{ .start = pos, .end = pos }, dot.*);
        try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = time + 2102 });
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = time + 2103 });
        try t.expectEqualStrings("λabc", after[dot.start..dot.end]);
        try v.mouse(.{ .buttons = 1, .x = x + 30, .y = y, .time = time + 2104 });
        try t.expectEqual(Range{ .start = pos, .end = pos }, dot.*);
        try v.mouse(.{ .buttons = 1, .x = x + 60, .y = y, .time = time + 2105 });
        try t.expect(dot.start == pos and dot.end > pos);
        try v.mouse(.{ .buttons = 0, .x = x + 60, .y = y, .time = time + 2106 });

        // A wheel tick interrupts the second click. Releasing B1
        // before the wheel must also discard the earlier click.
        for ([_]u32{ 16, 1 }, [_]u32{ 2200, 2800 }) |held, offset| {
            for ([_]u32{ 1, 0, 1, 17, held, 0, 1, 0 }, 0..) |buttons, j| {
                const px = if (j < 2) x + 30 else x;
                try v.mouse(.{ .buttons = buttons, .x = px, .y = y, .time = time + offset + @as(u32, @intCast(j)) });
            }
            try t.expectEqual(Range{ .start = pos, .end = pos }, dot.*);
        }
    }
}

test "Acme waits for a usable button over tag squares and the row gutter" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "Tab more");
    h.log_readers = 1;
    w.readers = 1;
    const y = v.bodyArea(0, w).min.y + 4;
    const x = v.text_gutter + 1;
    for ([_]u32{ 1, 2, 4 }) |button| {
        try v.mouse(.{ .x = 3, .y = 4, .buttons = button, .time = 1 });
        try t.expect(v.empty_press and v.header_sweep == null and !v.tagging);
        try v.mouse(.{ .x = x, .y = y, .buttons = button, .time = 2 });
        try v.mouse(.{ .x = x + 27, .y = y, .buttons = button, .time = 3 });
        if (button == 1) {
            try t.expectEqual(Range{ .start = 0, .end = 3 }, w.dot);
        } else {
            try t.expectEqual(button == 4, v.sweep.?.lookup);
            try t.expectEqual(Range{ .start = 0, .end = 3 }, v.sweep.?.range());
        }
        try v.mouse(.{ .x = x + 27, .y = y, .buttons = 0, .time = 5 });
    }
    try t.expectEqualStrings("MX0 3 1 3 Tab\nML0 3 0 3 Tab\n", w.events.items);
    try t.expectEqual(3, h.log_entries.items.len);
    for (h.log_entries.items) |entry| try t.expectEqualStrings("1 focus \n", entry.text);
    for ([_]View.Band{ .column, .file }) |band| {
        const top = v.area(0, band, w).min.y + 4;
        for ([_]u32{ 1, 2, 4 }) |button| {
            try v.mouse(.{ .x = 3, .y = top, .buttons = 7, .time = 10 });
            try t.expect(v.empty_press and v.drag == null);
            try v.mouse(.{ .x = 3, .y = top, .buttons = button, .time = 11 });
            try t.expectEqual(band, v.drag.?.band);
            try t.expectEqual(button, v.drag.?.button);
            try v.mouse(.{ .x = 3, .y = top, .buttons = 7, .time = 12 });
            try v.mouse(.{ .x = 3, .y = top, .buttons = 0, .time = 13 });
        }
    }
}

test "Acme row and column tag selections and sweeps start in the gap beside the button" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    v.addColumn();
    for ([_]usize{ 0, 1, 2 }) |index| {
        const left = if (index == 0) v.target.r.min.x else v.pane(index - 1).min.x;
        const x = left + v.scroll_width;
        const y = if (index == 0) 4 else v.headerHeight(0) + 4;
        const end = left + v.text_gutter + try font.stringWidth("New") + 1;
        for ([_]u32{ 1, 1, 3, 1, 0 }, 0..) |buttons, i|
            try v.mouse(.{ .buttons = buttons, .x = if (i == 0) x else end, .y = y, .time = @intCast(i) });
        try t.expectEqualStrings("New", try v.clip.read(a));
        try t.expectEqualStrings(if (index == 0) View.row_text[3..] else View.col_text[3..], h.headers[index].contents(index));
        for ([_]u32{ 2, 4 }) |button| {
            try v.mouse(.{ .buttons = button, .x = x + 1, .y = y, .time = 20 });
            try t.expectEqual(index, v.header_sweep.?.index);
            try t.expectEqual(0, v.header_sweep.?.anchor);
            try v.mouse(.{ .buttons = 6, .x = x, .y = y, .time = 30 });
            try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 40 });
        }
        try v.mouse(.{ .buttons = 1, .x = x - 1, .y = y, .time = 50 });
        try t.expectEqual(index != 0, v.drag != null);
        try t.expect(!v.tagging);
        try v.mouse(.{ .buttons = 0, .x = x - 1, .y = y, .time = 60 });
    }
    try t.expectEqual(0, h.windows.items.len);
}

test "Acme multiline paste and cut reversal in headers ignore the active filename" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "untouched");
    const revision = w.doc.revision;
    try w.rename(a, "long-active-file-name");
    const pasted = "alpha\nsecond longer";
    for ([_]View.Band{ .row, .column }, 0..) |band, i| {
        const rect = v.area(0, band, w);
        const x = rect.min.x + v.text_gutter + 1;
        const end = x + try font.stringWidth("Ne");
        const y = rect.min.y + 2;
        const time: u32 = @intCast(i * 1000);
        try v.clip.write(a, pasted);
        for ([_]u32{ 1, 1, 5, 1 }, 0..) |buttons, j|
            try v.mouse(.{ .buttons = buttons, .x = if (j == 0) x else end, .y = y, .time = time + @as(u32, @intCast(j)) });
        const header = &h.headers[i];
        try t.expectEqualStrings(pasted, header.contents(i)[header.dot.start..header.dot.end]);
        try v.mouse(.{ .buttons = 3, .x = end, .y = y, .time = time + 4 });
        try v.mouse(.{ .buttons = 0, .x = end, .y = y, .time = time + 5 });
        try t.expectEqualStrings(pasted, try v.clip.read(a));
        try t.expectEqualStrings(if (i == 0) View.row_text[2..] else View.col_text[2..], header.contents(i));
        try t.expectEqualStrings("untouched", w.doc.body.items);
        try t.expectEqual(revision, w.doc.revision);
    }
}

test "Acme row, column and file tag chords cut and paste locally without body undo" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "untouched");
    const revision = w.doc.revision;
    for ([_]View.Band{ .row, .column, .file }, 0..) |band, i| {
        const rect = v.area(0, band, w);
        const x = rect.max.x - 5;
        const y = rect.min.y + 2;
        const original = try a.dupe(u8, if (i == 2) w.tag.items[w.bar()..] else h.headers[i].contents(i));
        defer a.free(original);
        try v.clip.write(a, "λabc");
        for ([_]u32{ 1, 5, 1 }, 0..) |buttons, j| try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = @intCast(1000 * i + j) });
        try v.clip.write(a, "replacement");
        try v.mouse(.{ .buttons = 5, .x = x, .y = y, .time = @intCast(1000 * i + 3) });
        const after = if (i == 2) w.tag.items else h.headers[i].contents(i);
        const dot = if (i == 2) w.tag_dot else h.headers[i].dot;
        try t.expectEqualStrings("λabc", after[dot.start..dot.end]);
        for ([_]u32{ 1, 3, 1, 0 }, 0..) |buttons, j| try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = @intCast(1000 * i + 4 + j) });
        try t.expectEqualStrings("λabc", try v.clip.read(a));
        try t.expectEqualStrings(original, if (i == 2) w.tag.items[w.bar()..] else h.headers[i].contents(i));
        try t.expectEqualStrings("untouched", w.doc.body.items);
        try t.expectEqual(revision, w.doc.revision);
    }
}

test "Acme double-click selection and button chords use the active buffer and detached clipboard" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    const text = "x λabc (x(y)z)\r\nsecond\n";
    try w.replace(&h, zero, text);
    w.readers = 1;
    const nested = View.doubleClick(text, "x λabc (".len);
    try t.expectEqualStrings("x(y)z", text[nested.start..nested.end]);
    const line = View.doubleClick(text, "x λabc (x(y)z)".len);
    try t.expectEqualStrings("x λabc (x(y)z)\r\n", text[line.start..line.end]);
    const x = View.gutter + try font.stringWidth("x λa") + 1;
    const y = v.bodyArea(0, w).min.y + 1;
    for ([_]u32{ 1, 0, 1 }, 0..) |button, i| try v.mouse(.{ .buttons = button, .x = x, .y = y, .time = @intCast(i) });
    try v.mouse(.{ .buttons = 1, .x = x + 2, .y = y, .time = 3 });
    try t.expectEqualStrings("λabc", text[w.dot.start..w.dot.end]);
    try v.mouse(.{ .buttons = 1, .x = x - 3, .y = y, .time = 4 });
    try t.expectEqual(Range{ .start = "x λa".len, .end = "x λa".len }, w.dot);
    try v.mouse(.{ .buttons = 1, .x = View.gutter + 1, .y = y, .time = 5 });
    try v.mouse(.{ .buttons = 0, .x = View.gutter + 1, .y = y, .time = 6 });
    try t.expectEqualStrings("x λa", text[w.dot.start..w.dot.end]);
    for ([_]u32{ 1, 0, 1, 1, 3, 1, 0 }, 0..) |buttons, i| try v.mouse(.{ .buttons = buttons, .x = x, .y = y, .time = @intCast(10 * i) });
    try t.expectEqualStrings("x  (x(y)z)\r\nsecond\n", w.doc.body.items);
    try t.expectEqualStrings("λabc", try v.clip.read(a));
    const insert = View.gutter + try font.stringWidth("x ") + 1;
    for ([_]u32{ 1, 5, 1, 0 }, 0..) |buttons, i| try v.mouse(.{ .buttons = buttons, .x = insert, .y = y, .time = @intCast(100 + 10 * i) });
    try t.expectEqualStrings(text, w.doc.body.items);
    try t.expectEqualStrings("λabc", text[w.dot.start..w.dot.end]);
    try t.expectEqualStrings("MD2 6 0 0 \nMI2 6 0 4 λabc\n", w.events.items);
    const rev = w.doc.revision;
    for ([_]u32{ 1, 5, 1, 5, 1, 3, 1, 0 }, 0..) |buttons, i| try v.mouse(.{ .buttons = buttons, .x = insert, .y = y, .time = @intCast(1100 + 10 * i) });
    try t.expectEqualStrings(text, w.doc.body.items);
    try t.expectEqual(rev, w.doc.revision);
    try t.expectEqual(rev + 1, w.doc.changes.items.len);
    for ([_]u32{ 1, 5, 1, 5, 1, 0 }, 0..) |buttons, i| try v.mouse(.{ .buttons = buttons, .x = 18, .y = 3, .time = @intCast(2100 + 10 * i) });
    try t.expectEqualStrings("λabc" ++ View.row_text, h.headers[0].contents(0));
    // An empty snarf buffer must not erase the selected text.
    try v.clip.write(a, "");
    try v.mouse(.{ .buttons = 1, .x = View.gutter, .y = 3, .time = 3000 });
    const end = View.gutter + try font.stringWidth("λabc") + 1;
    try v.mouse(.{ .buttons = 1, .x = end, .y = 3, .time = 3001 });
    try t.expect(h.headers[0].dot.start != h.headers[0].dot.end);
    try v.mouse(.{ .buttons = 5, .x = end, .y = 3, .time = 3002 });
    try t.expectEqualStrings("λabc" ++ View.row_text, h.headers[0].contents(0));
}

test "Acme starts with two columns and a directory at right, then New opens one file at left" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const dir = try h.create("/tmp/");
    v.initialLayout(true);
    try v.paint();
    try t.expectEqual(2, v.ncol);
    try t.expectEqual(480, v.pane(1).min.x);
    try t.expectEqual(0xffffff, v.target.pixel(draw.Pt(315, 210)));
    try t.expectEqual(1, dir.column);
    try t.expectEqual(0, v.stack(0).len);
    try v.mouse(.{ .buttons = 2, .x = 20, .y = v.top + 2, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = 20, .y = v.top + 2, .time = 1 });
    try t.expectEqual(1, v.stack(0).len);
    try t.expectEqual(0, (try v.current()).column);
    try t.expectEqual(1, v.stack(1).len);
    for (0..7) |_| _ = try h.create("");
    h.columns = 3;
    v.columns = @splat(0);
    v.initialLayout(false);
    try t.expectEqual(3, v.ncol);
    try t.expectEqual(480, v.pane(1).min.x);
    try t.expectEqual(672, v.pane(2).min.x);
    try t.expectEqual(8, v.stack(0).len);
    try t.expectEqual(1, v.stack(1).len);
}

test "Acme Page Down stays on a single body row" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 480, 3 * (font.height + 1) + 2 + font.height), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "start\n");
    try w.doc.body.appendNTimes(a, 'W', 5000);
    try v.key(0xf013);
    try t.expectEqual(0, w.origin);
    w.origin = 106;
    try v.key(0xf00f);
    try t.expectEqual(6, w.origin);
}

test "Acme End keeps an exact-width final line visible unless a newline needs another row" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 790, 170), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..7) |_| try w.doc.body.appendSlice(a, "hello\n");
    try w.doc.body.appendNTimes(a, 'a', 86);
    w.dot = .{ .start = 1, .end = 3 };
    try v.typeKey(0xf018);
    try t.expectEqual(0, w.origin);
    try t.expectEqual(Range{ .start = 1, .end = 3 }, w.dot);

    // A newline right at the edge is visible too. Only the insertion
    // point after that newline lies outside the frame.
    const last = w.doc.body.items.len;
    try w.doc.body.append(a, '\n');
    w.dot = .{ .start = last, .end = last + 1 };
    try v.reveal(w);
    try t.expectEqual(0, w.origin);
    try v.typeKey(0xf018);
    try t.expectEqual("hello\n".len * 6, w.origin);
    try t.expectEqual(Range{ .start = last, .end = last + 1 }, w.dot);
}

test "Acme pages preserve selection and Home and End scroll long UTF-8 lines in a narrow pane" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 130, 3 * (font.height + 1) + 2 + font.height * 6), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..1000) |_| try w.doc.body.appendSlice(a, "x\r\n");
    w.dot = .{ .start = 3, .end = 4 };
    try v.key(0x80);
    try t.expectEqual(6, w.origin);
    try v.key(0xf00e);
    try t.expectEqual(0, w.origin);
    try t.expectEqual(3, w.dot.start);
    try v.key(0xf013);
    try t.expectEqual(12, w.origin);
    try t.expectEqual(3, w.dot.start);
    try v.key(0xf00f);
    try t.expectEqual(0, w.origin);
    h.reverse_scroll = true;
    try v.mouse(.{ .buttons = 1, .x = 5, .y = v.bodyArea(0, w).min.y + font.height * 2, .time = 1 });
    try t.expectEqual(6, w.origin);
    for (0..50000) |_| try w.doc.body.appendSlice(a, "λ");
    try v.key(0xf018);
    try t.expectEqual(Range{ .start = 3, .end = 4 }, w.dot);
    try t.expect(w.origin > 3000 and w.origin % 2 == 0);
    var frame = try v.bodyFrame(w, v.bodyArea(0, w));
    defer frame.deinit();
    try t.expectEqual(w.doc.body.items.len, advance(w.doc.body.items, w.origin, frame.count()));
    w.last_input = 1200;
    try v.key(0xf00d);
    try t.expectEqual(1197, w.origin);
    try v.key(0xf00d);
    try t.expectEqual(0, w.origin);
    try t.expectEqual(Range{ .start = 3, .end = 4 }, w.dot);
}

test "Acme Edit substitutions use whole rune delimiters and diagnose trailing flags" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("doc");
    try w.doc.body.appendSlice(h.a, "αλα αλα\n");
    try v.editCommand(w, ",sλ(α)\\λαλ\\1\\λβλg");
    try t.expectEqualStrings("αλβ αλβ\n", w.doc.body.items);
    try v.editCommand(w, ",s2 🌟λ🌟!🌟");
    try t.expectEqualStrings("αλβ α!β\n", w.doc.body.items);
    try v.editCommand(w, ",s/β/x/g λ");
    try t.expectEqualStrings("Edit: newline expected (saw λ)\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqualStrings("αλβ α!β\n", w.doc.body.items);
    try v.editCommand(w, "X§doc§ ,xλβλ{c🌟B🌟\n}");
    try t.expectEqualStrings("αλB α!B\n", w.doc.body.items);
}

test "Acme Edit gives the first queued capture priority with escaped delimiters" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "αλβ ααλβ");
    try v.editCommand(w, ",sλ(α*)(α*)\\λ(β)λ\\1:\\2:\\3\\λ\\&λg");
    try t.expectEqualStrings("α::βλ& αα::βλ&", w.doc.body.items);
    try w.history(&h, false);
    try v.editCommand(w, ",s//\\2-\\1-\\3/g");
    try t.expectEqualStrings("-α-β -αα-β", w.doc.body.items);
}

test "Acme Edit regexp survives failed matches and addressed filters" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "αλβλ");
    try t.expectError(error.NoPattern, v.editCommand(w, "//p"));
    try t.expectError(error.Search, v.editCommand(w, "/missing/p"));
    try t.expectEqualStrings("missing", h.edit_pattern.items);
    try t.expectError(error.Substitution, v.editCommand(w, "#0,#1s/λ/x/"));
    var arena = std.heap.ArenaAllocator.init(h.a);
    defer arena.deinit();
    var pattern: Str = h.edit_pattern.items;
    const parse = @import("sam.zig").editorIO;
    const filter = (try parse(arena.allocator(), h.a, w.doc.body.items, zero, "??|cat", &pattern)).?;
    try t.expectEqual(6, filter.where.start);
    const forward = (try parse(arena.allocator(), h.a, w.doc.body.items, filter.where, "//w file", &pattern)).?;
    try t.expectEqual(2, forward.where.start);
    try v.editCommand(w, ",s2 //X/");
    try t.expectEqualStrings("αλβX", w.doc.body.items);
}

test "Acme Edit remembers parsed substitutions after skipped commands and execution errors" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "αβγ\n");
    try v.editCommand(w, ",g/absent/s/α/X/");
    try t.expectEqualStrings("α", h.edit_pattern.items);
    try v.editCommand(w, ",s//A/");
    try t.expectError(error.Search, v.editCommand(w, "/missing/s/β/X/"));
    try t.expectEqualStrings("β", h.edit_pattern.items);
    try v.editCommand(w, ",s//B/");
    try t.expectError(error.Substitution, v.editCommand(w, ",{s/no/X/\ns/γ/Y/\n}\n,s/unparsed/X/"));
    try t.expectEqualStrings("γ", h.edit_pattern.items);
    try v.editCommand(w, ",sXwrongXbadX");
    try v.editCommand(w, ",s//C/");
    try t.expectEqualStrings("ABC\n", w.doc.body.items);
    try t.expectEqualStrings("γ", h.edit_pattern.items);
    try v.editCommand(w, ",{s/C/failed/gZ\ns/unparsed/X/\n}");
    try t.expectEqualStrings("C", h.edit_pattern.items);
    try v.editCommand(w, ",s//✓/");
    try t.expectEqualStrings("AB✓\n", w.doc.body.items);
}

test "Acme Edit regexp expansion limits each capture in runes" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    var body: [8198 * 2 + 1]u8 = undefined;
    for (0..8198) |i| @memcpy(body[i * 2 ..][0..2], "λ");
    body[body.len - 1] = 'a';
    try w.doc.body.appendSlice(h.a, &body);
    try v.editCommand(w, ",s/(.+)/\\1X/");
    try v.editCommand(w, ",s/.+/&X/");
    try t.expectEqualStrings(&body, w.doc.body.items);
    try t.expectEqualStrings("Edit: replacement string too long\nEdit: right hand side too long in substitution\n", h.get(h.error_window.?).?.doc.body.items);
    try v.editCommand(w, ",s/(λ+)a/\\1X/");
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "Edit: internal error: replacement string too large(8199)\n"));
    try t.expectEqualStrings(&body, w.doc.body.items);
    try v.editCommand(w, ",s/(λ+)a/\\1/");
    try t.expectEqualStrings(body[0 .. body.len - 1], w.doc.body.items);
    try v.editCommand(w, ",s/.+/\\&\\0\\");
    try t.expectEqualStrings("&0\\", w.doc.body.items);
}

test "Acme Edit multiline commands share original addresses and a single log" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    const original = "abc\nλογ\nthree\n";
    try w.doc.body.appendSlice(h.a, original);
    try v.editCommand(w, "1s/b/a\n1p\n2s/λ/L\\nX/\n3p");
    try t.expectEqualStrings("aac\nL\nXογ\nthree\n", w.doc.body.items);
    try t.expectEqualStrings("abc\nthree\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqualStrings("three\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.history(&h, false);
    try t.expectEqualStrings(original, w.doc.body.items);
    try t.expectError(error.Substitution, v.editCommand(w, "1s/a/x/\n1s/x/y/"));
    try t.expectEqualStrings(original, w.doc.body.items);
    try v.editCommand(w, "1d\n2{p\ns/λ/Λ/\n}\n3p");
    try t.expectEqualStrings("Λογ\nthree\n", w.doc.body.items);
    try t.expectEqualStrings("three\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.history(&h, false);
    // elogreplace combines adjacent short replacements before mapping dot.
    try v.editCommand(w, ",{1s/a/Ω/\n2s/λ/Z/\n}");
    try t.expectEqualStrings("Ωbc\nZογ\n", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme Edit g and v require the newline inside the addressed range for dollar" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("source");
    const text = "αβ\nsecond\n";
    try w.doc.body.appendSlice(h.a, text);
    try v.editCommand(w, "2\n#1,#2g/β$/d\n1v/β$/d");
    try t.expectEqualStrings(text, w.doc.body.items);
    try t.expectEqualStrings("second\n", text[w.dot.start..w.dot.end]);
    try v.editCommand(w, "#1,#2v/β$/p");
    try t.expectEqualStrings("β", text[w.dot.start..w.dot.end]);
    try v.editCommand(w, "1g/β$/p");
    try t.expectEqualStrings("αβ\n", text[w.dot.start..w.dot.end]);
    try v.editCommand(w, "#1,#2g/^β/d\n#2g/$/i/X/");
    try t.expectEqualStrings(text, w.doc.body.items);
    try t.expectEqualStrings("βαβ\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectError(error.Substitution, v.editCommand(w, "#1,#2s/β$/X/"));
    try v.editCommand(w, "1s/β$/X/");
    try t.expectEqualStrings("αX\nsecond\n", w.doc.body.items);
}

test "Acme Edit empty matches advance by rune and y omits empty boundary gaps" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "α🌟β");
    try v.editCommand(w, ",x/z*/=#\n,y/z*/=#");
    const log = h.get(h.error_window.?).?;
    const positions = "#0\n#1\n#2\n#3\n" ++ "#0,#1\n#1,#2\n#2,#3\n";
    try t.expectEqualStrings(positions, log.doc.body.items);
    try v.editCommand(w, ",y/β*/=#\n,y/β/=#");
    try t.expectEqualStrings(positions ++ "#0,#1\n#1,#2\n" ++ "#0,#2\n#3\n", log.doc.body.items);
    try v.editCommand(w, "#1,#1y/z*/i/X/\n#1,#2y/z*/c/!/");
    try t.expectEqualStrings("α!β", w.doc.body.items);
}

test "Acme Edit skipped conditions preserve dot and groups reset dot per member" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "first\nsecond\nthird\n");
    try v.editCommand(w, "2\n1g/z/d\n1v/first/d\n1x/z/d\n.p");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("second\n", log.doc.body.items);
    try v.editCommand(w, "3{1p\n.p\n}\n1a/X/\n.p");
    try t.expectEqualStrings("second\nfirst\nthird\n", log.doc.body.items);
    try t.expectEqualStrings("X", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme Edit nested groups discard closing addresses and keep the last printed selection" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "α\nβ\nγ\n");
    try v.editCommand(w, "1{2{p\n3p\n99 }\n.p\n2{p\n1;3}\n$}\n.p");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("β\nγ\nα\nβ\nβ\n", log.doc.body.items);
    try t.expectEqualStrings("β\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectError(error.BadAddress, v.editCommand(w, "1{d\n,,}"));
    try t.expectEqualStrings("α\nβ\nγ\n", w.doc.body.items);
}

test "Acme Edit closing addresses remember patterns without searching or changing dot" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "first\nα/β\n");
    try t.expectError(error.NoPattern, v.editCommand(w, "1{d\n//}"));
    try t.expectEqualStrings("first\nα/β\n", w.doc.body.items);
    try v.editCommand(w, "1{p\n\"missing\";?never?}");
    try t.expectEqualStrings("never", h.edit_pattern.items);
    try t.expectEqualStrings("first\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.editCommand(w, ",{1g/no/{p\n/α\\/β/}\n//p\n??}");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("first\nα/β", log.doc.body.items);
    try t.expectEqualStrings("α/β", h.edit_pattern.items);
    try v.editCommand(w, ",g/none/{d\n/unseen/}");
    try t.expectEqualStrings("unseen", h.edit_pattern.items);
    try t.expectEqualStrings("first\nα/β\n", w.doc.body.items);
}

test "Acme Edit groups accept inline members and discard queued writes on a syntax error" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer t.allocator.free(path);
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create(path);
    try w.doc.body.appendSlice(h.a, "one\ntwo\n");
    try v.editCommand(w, ",{1c/α/\n2{c/β/\n}\n}");
    try t.expectEqualStrings("αβ", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("one\ntwo\n", w.doc.body.items);
    const dot = w.dot;
    try v.editCommand(w, ",{1d\n2w never\nz\n}");
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "never", .{}));
    try t.expectEqualStrings("one\ntwo\n", w.doc.body.items);
    try t.expectEqual(dot, w.dot);
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("Edit: unknown command z\n", log.doc.body.items);
    for ([_]Str{ "n", "q", "!ignored", "}", "1pfoo", "1cXbadX" }) |cmd| try v.editCommand(w, cmd);
    try t.expectEqualStrings("Edit: unknown command z\nEdit: unknown command n\nEdit: unknown command q\nEdit: unknown command !\nEdit: right brace with no left brace\nEdit: newline expected (saw f)\nEdit: bad delimiter X\n\n", log.doc.body.items);
    try t.expectEqual(0, w.doc.revision);
}

test "Acme Edit reverse searches retain a final backslash across wrap and reuse" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("");
    const body = "λ\\ α λ\\ β λ";
    try w.doc.body.appendSlice(h.a, body);
    try v.editCommand(w, "#0?λ\\");
    try t.expectEqualStrings("λ\\", body[w.dot.start..w.dot.end]);
    try t.expectEqual("λ\\ α ".len, w.dot.start);
    try t.expectEqualStrings("λ\\", h.edit_pattern.items);
    try v.editCommand(w, "??");
    try t.expectEqualStrings("λ\\", body[w.dot.start..w.dot.end]);
    try t.expectEqual(0, w.dot.start);
    try v.editCommand(w, "$//");
    try t.expectEqualStrings("λ\\", body[w.dot.start..w.dot.end]);
    try t.expectEqual(0, w.dot.start);
    try t.expectError(error.Search, v.editCommand(w, "#0?β\\"));
}

test "Acme Edit backward relative regexp addresses require a newline before dollar" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("one");
    const body = "αβ\nlast";
    try w.doc.body.appendSlice(h.a, body);
    for ([_]Str{ "$-/.+$/", "$+?.+$?", "#0-/.+$/", "#0-?.+$?" }) |cmd| {
        try v.editCommand(w, cmd);
        try t.expectEqualStrings("αβ", body[w.dot.start..w.dot.end]);
    }
    try t.expectError(error.Search, v.editCommand(w, "$- /last$/d"));
    try t.expectEqualStrings(body, w.doc.body.items);
    // Standalone sam's reverse search accepts EOF as well as newline.
    var arena = std.heap.ArenaAllocator.init(h.a);
    defer arena.deinit();
    const result = try @import("sam.zig").editBuffer(arena.allocator(), h.a, body, zero, "$-/.+$/p");
    try t.expectEqualStrings("last", result.output);
}

test "Acme Edit bare newline expands rune addresses and advances from line zero" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("source");
    const text = "αβ\n🌟x\nlast";
    try w.doc.body.appendSlice(h.a, text);
    try v.editCommand(w, "0\n");
    try t.expectEqual(zero, w.dot);
    try v.editCommand(w, "\n");
    try t.expectEqualStrings("αβ\n", text[w.dot.start..w.dot.end]);
    try v.editCommand(w, "\n");
    try t.expectEqualStrings("🌟x\n", text[w.dot.start..w.dot.end]);
    try v.editCommand(w, "#1,#4\n\n");
    try t.expectEqualStrings("αβ\n🌟x\n", text[w.dot.start..w.dot.end]);
    try v.editCommand(w, "  \t\n");
    try t.expectEqualStrings("last", text[w.dot.start..w.dot.end]);
    try t.expectError(error.Address, v.editCommand(w, "\n"));
    try t.expect(h.error_window == null);
    try v.editCommand(w, "#4-0p\n#4+0p\n1{p\n\n}");
    try t.expectEqualStrings("🌟x\nαβ\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqualStrings("αβ\n", text[w.dot.start..w.dot.end]);
    try t.expectEqual(0, w.doc.revision);
}

test "Acme Edit compound ranges associate to the right and semicolons reset dot" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("source");
    const body = "α\nβ\nγ\nδ\n";
    try w.doc.body.appendSlice(h.a, body);
    try v.editCommand(w, "1\n1,2,+1p\n1,2;+1p\n3,1,4p");
    try t.expectEqualStrings("α\nβ\nα\nβ\nγ\nγ\nδ\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectError(error.Order, v.editCommand(w, "1,4,2d"));
    try t.expectError(error.BadAddress, v.editCommand(w, "1,;3d"));
    const other = try h.create("other");
    try other.doc.body.appendSlice(h.a, body);
    try t.expectError(error.DifferentFiles, v.editCommand(w, "1,\"other\"2d"));
    try t.expectEqualStrings(body, w.doc.body.items);
    try v.editCommand(w, "\"other\"2;+1;+1d");
    try t.expectEqualStrings("α\n", other.doc.body.items);
    try t.expectEqualStrings(body, w.doc.body.items);
}

test "Acme Edit move checks the entire destination and copy uses its end" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("one");
    const body = "αβγ\nend\n";
    try w.doc.body.appendSlice(h.a, body);
    w.dot = .{ .start = 7, .end = 10 };
    try v.editCommand(w, "1m1");
    try t.expectEqual(0, w.doc.revision);
    try t.expectEqualStrings("end", w.doc.body.items[w.dot.start..w.dot.end]);
    for ([_]Str{ "#1,#2m1", "1m#2", "1t", "1t1,2", "1m1$" }) |cmd| try v.editCommand(w, cmd);
    try t.expectEqualStrings("Edit: move overlaps itself\nEdit: move overlaps itself\nEdit: bad address\nEdit: newline expected (saw ,)\nEdit: bad address syntax\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqualStrings(body, w.doc.body.items);
    try v.editCommand(w, "#1,#2t1");
    try t.expectEqualStrings("αβγ\nβend\n", w.doc.body.items);
    try t.expectEqualStrings("βend", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.history(&h, false);
    try v.editCommand(w, "2m0");
    try t.expectEqualStrings("end\nαβγ\n", w.doc.body.items);
    try w.history(&h, false);
    try v.editCommand(w, "1m2");
    try t.expectEqualStrings("end\nαβγ\n", w.doc.body.items);
}

test "Acme Edit cross-file move accepts numerically overlapping rune addresses" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const one = try h.create("source");
    const two = try h.create("target");
    try one.doc.body.appendSlice(h.a, "λxy\nlast\n");
    try two.doc.body.appendSlice(h.a, "Ω!\n");
    two.dot = .{ .start = 2, .end = 2 };
    try v.editCommand(one, "1m\"target\"#1");
    try t.expectEqualStrings("last\n", one.doc.body.items);
    try t.expectEqualStrings("Ωλxy\n!\n", two.doc.body.items);
    try t.expectEqualStrings("λxy\n", two.doc.body.items[two.dot.start..two.dot.end]);
    try one.history(&h, false);
    try t.expectEqualStrings("λxy\nlast\n", one.doc.body.items);
    try t.expectEqualStrings("Ω!\n", two.doc.body.items);
}

test "Acme Edit replacements following a read coalesce by rune gap and expanded size" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "prefix", .data = "p" });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "doc" });
    defer t.allocator.free(path);
    const copies: [512][2]u8 = @splat("\\1".*);
    const repeated: [8192][2]u8 = @splat("λ".*);
    const text = std.mem.asBytes(&repeated);
    const large = "#1,#17s/(λ+)/" ++ std.mem.asBytes(&copies) ++ "/\n#17,#18c/";
    for ([_]struct { body: Str, edits: Str, expected: Str, start: usize }{
        .{ .body = "qx" ++ text[0..30] ++ "y", .edits = "#1,#2c/α/\n#17,#18c/β/", .expected = "pqα" ++ text[0..30] ++ "β", .start = 2 },
        .{ .body = "qx" ++ text[0..32] ++ "y", .edits = "#1,#2c/α/\n#18,#19c/β/", .expected = "pqα" ++ text[0..32] ++ "β", .start = 2 + 17 * "λ".len },
        .{ .body = "q" ++ text[0..32] ++ "y", .edits = large ++ "βββββ/", .expected = "pq" ++ text ++ "βββββ", .start = 2 },
        .{ .body = "q" ++ text[0..32] ++ "y", .edits = large ++ "ββββββ/", .expected = "pq" ++ text ++ "ββββββ", .start = 2 + 8192 * "λ".len },
    }) |case| {
        var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
        defer h.deinit();
        var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
        const w = try h.create(path);
        try w.doc.body.appendSlice(h.a, case.body);
        const cmd = try std.mem.concat(h.a, u8, &.{ ",{#0r prefix\n", case.edits, "\n}" });
        defer h.a.free(cmd);
        try v.editCommand(w, cmd);
        try t.expectEqualStrings(case.expected, w.doc.body.items);
        try t.expectEqual(Range{ .start = case.start, .end = case.expected.len }, w.dot);
        try w.history(&h, false);
        try t.expectEqualStrings(case.body, w.doc.body.items);
    }
}

test "Acme Edit merges nearby replacements before overlapping edits and rolls back failed groups" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const a = try h.create("one");
    const b = try h.create("two");
    for ([_]*Window{ a, b }) |w| try w.doc.body.appendSlice(h.a, "aλcdef");
    try v.editCommand(a, ",{#0,#1c/X/\n#3,#4c/Y/\n#1i/Z/\n}");
    try t.expectEqualStrings("XλcYdef", a.doc.body.items);
    try t.expect(h.error_window == null);
    const revision = a.doc.revision;
    try t.expectError(error.Substitution, v.editCommand(a, ",{#0,#3c/A/\n#1,#2c/B/\ns/missing/C/\n}"));
    try t.expectEqualStrings("XλcYdef", a.doc.body.items);
    try t.expectEqual(revision, a.doc.revision);
    try t.expect(h.error_window == null);
    try a.history(&h, false);
    try t.expectEqualStrings("aλcdef", a.doc.body.items);
    try v.editCommand(a, ",{#0,#1d\n#1,#3d\n#0i/Z/\n}");
    try t.expectEqualStrings("cdef", a.doc.body.items);
    try t.expect(h.error_window == null);
    try a.history(&h, false);
    try v.editCommand(a, "X/one|two/{#0,#3c/Q/\n#1,#2d\n}");
    try t.expectEqualStrings("warning: changes out of sequence\n", h.get(h.error_window.?).?.doc.body.items);
    for ([_]*Window{ a, b }) |w| try t.expectEqualStrings("Qef", w.doc.body.items);
    try b.history(&h, false);
    for ([_]*Window{ a, b }) |w| try t.expectEqualStrings("aλcdef", w.doc.body.items);
}

test "Acme Edit out of order cross-window transfers track the destination selection" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const source = try h.create("source");
    const target = try h.create("target");
    try source.doc.body.appendSlice(h.a, "αβ");
    try target.doc.body.appendSlice(h.a, "abcd");
    target.dot = .{ .start = 1, .end = 2 };
    try v.editCommand(source, ",{#0,#1t\"target\"#4\n#1,#2m\"target\"#0\n}");
    try t.expectEqualStrings("warning: changes out of sequence\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqualStrings("α", source.doc.body.items);
    try t.expectEqualStrings("βabcαd", target.doc.body.items);
    try t.expectEqualStrings("b", target.doc.body.items[target.dot.start..target.dot.end]);
    try target.history(&h, false);
    try t.expectEqualStrings("αβ", source.doc.body.items);
    try t.expectEqualStrings("abcd", target.doc.body.items);
    // Deleting the destination first constrains the insertion to zero,
    // but its requested address was #4, so the empty dot stays empty.
    try v.editCommand(source, ",{#0,#1t\"target\"#4\n\"target\"1d\n}");
    try t.expectEqualStrings("α", target.doc.body.items);
    try t.expectEqual(zero, target.dot);
}

test "Acme Edit file loops bind grouped substitutions once across windows" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const a = try h.create("one");
    const b = try h.create("two");
    for ([_]*Window{ a, b }) |w| try w.doc.body.appendSlice(h.a, "one\ntwo\n");
    try v.editCommand(a, "X/one|two/1g//2s/two/Ω/");
    for ([_]*Window{ a, b }) |w| try t.expectEqualStrings("one\nΩ\n", w.doc.body.items);
    try a.history(&h, false);
    try v.editCommand(a, "X/one|two/{1s//α/\n2s/two/β/\n}");
    for ([_]*Window{ a, b }) |w| try t.expectEqualStrings("α\nβ\n", w.doc.body.items);
    try t.expectEqualStrings("two", h.edit_pattern.items);
    try v.editCommand(a, "Y/skip/{1g/missing/s/α/X/\n1s//λ/\n}");
    for ([_]*Window{ a, b }) |w| try t.expectEqualStrings("λ\nβ\n", w.doc.body.items);
    try v.editCommand(a, "X/missing/ ,s/unseen/z/");
    try t.expectEqualStrings("unseen", h.edit_pattern.items);
}

test "Acme Edit X and Y validate filters and reject nested file loops" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const one = try h.create("one");
    const two = try h.create("two");
    try one.doc.body.appendSlice(h.a, "first\n");
    try two.doc.body.appendSlice(h.a, "second\n");
    for ([_]Str{ "Y", "X1one1 ,d", "Y ZtwoZ ,d", "X/[/ ,d", "X/one/{,d\nY/two/ ,d\n}", "Y /two/ X ,d" }) |cmd|
        try v.editCommand(one, cmd);
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("Edit: no address\nEdit: bad delimiter 1\n\nEdit: bad delimiter Z\n\nEdit: bad regexp in file match\nEdit: can't nest Y command\nEdit: can't nest X command\n", log.doc.body.items);
    try t.expectEqualStrings("first\n", one.doc.body.items);
    try t.expectEqualStrings("second\n", two.doc.body.items);
    try v.editCommand(one, "Y /one/ ,s/s/S/");
    try t.expectEqualStrings("Second\n", two.doc.body.items);
}

test "Acme Edit conditional and loop commands use implicit print and file status" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("one");
    try w.doc.body.appendSlice(h.a, "abc\ndef\n");
    try v.editCommand(w, "1g/a/\n2v/a/\n,x/[ae]/\n1y/b/");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("abc\ndef\naeac\n", log.doc.body.items);
    try v.editCommand(w, ",x/[ad]/{p\np\n}");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "aadd"));
    const other = try h.create("two");
    try other.write(&h, .body, "changed");
    _ = try h.create("");
    const at = log.doc.body.items.len;
    try v.editCommand(w, "X");
    try t.expectEqualStrings(" +. one\n'+  two\n", log.doc.body.items[at..]);
    try v.editCommand(w, "X/^['][+]/");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "'+  two\n'+  two\n"));
}

test "Acme Edit preserves print and equals output when a later command fails" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("file");
    const body = "αλ\nsecond\n";
    try w.doc.body.appendSlice(h.a, body);
    try v.editCommand(w, "1p\n1=#\n1d\n2{p\nz\n}");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("αλ\nfile:#0,#3\nEdit: unknown command z\n", log.doc.body.items);
    try v.editCommand(w, "2=+\n1p\n=bad");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "file:2+#0,3+#0\nαλ\nEdit: newline expected\n"));
    try t.expectError(error.Substitution, v.editCommand(w, "1d\n2{p\ns/missing/text/\n}"));
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "Edit: newline expected\nsecond\n"));
    try v.editCommand(w, "1=#\n2pλ");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "second\nfile:#0,#3\nEdit: newline expected (saw λ)\n"));
    try t.expectEqualStrings(body, w.doc.body.items);
    try t.expectEqual(0, w.doc.revision);
}

test "Acme Edit = reports line and rune positions across newline boundaries" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("file");
    try w.doc.body.appendSlice(h.a, "αβ\nλ🦊x\n");
    w.dot = .{ .start = 2, .end = 4 };
    const dot = w.dot;
    try v.editCommand(w, "=+\n1=\n1=+\n#1,#5=+\n#1,#5=#\n$=\n$=+");
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("file:1+#1\nfile:1\nfile:1+#0,2+#0\nfile:1+#1,2+#2\nfile:#1,#5\nfile:3\nfile:3+#0\n", messages.doc.body.items);
    try t.expectEqual(dot, w.dot);
    try v.editCommand(w, "#4 - #1,#4 + #1=#");
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "file:#3,#5\n"));
    try v.editCommand(w, "#3;+#2=+");
    try t.expectEqual(Range{ .start = 5, .end = 5 }, w.dot);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "file:2+#0\n"));
    try v.editCommand(w, ",x =+");
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "file:1+#0,2+#0\nfile:2+#0,3+#0\n"));
    const empty = try h.create("");
    const offset = messages.doc.body.items.len;
    try v.editCommand(empty, "=\n=#\n=+");
    try t.expectEqualStrings("1\n#0\n1+#0\n", messages.doc.body.items[offset..]);
    for ([_]Str{ "= #", "=++", "=# ", "=?", "=foo" }) |invalid| {
        const before = messages.doc.body.items.len;
        try v.editCommand(w, invalid);
        try t.expectEqualStrings("Edit: newline expected\n", messages.doc.body.items[before..]);
    }
}

test "Acme Edit selects, prints addresses, reuses patterns and groups changes across files" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.rename(a, "file");
    try w.doc.body.appendSlice(a, "one\ntwo\none\n");
    try v.editCommand(w, "2");
    try t.expectEqualStrings("two\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqual(1, h.windows.items.len);
    try v.editCommand(w, "1,2=");
    try v.editCommand(w, "2=#");
    try v.editCommand(w, ",x/one/p");
    try v.editCommand(w, ",x//p");
    try t.expectEqualStrings("file:1,2\nfile:#4,#8\noneoneoneone", h.windows.items[1].doc.body.items);
    const other = try v.newWindow();
    try other.rename(a, "second");
    try other.doc.body.appendSlice(a, "two\n");
    try v.editCommand(w, "X/file|second/ ,s/o/O/g");
    try t.expectEqualStrings("One\ntwO\nOne\n", w.doc.body.items);
    try t.expectEqualStrings("twO\n", other.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("one\ntwo\none\n", w.doc.body.items);
    try t.expectEqualStrings("two\n", other.doc.body.items);
    try other.history(&h, true);
    try t.expectEqualStrings("One\ntwO\nOne\n", w.doc.body.items);
    try t.expectEqualStrings("twO\n", other.doc.body.items);
    try v.editCommand(w, "\"second\"1c\nhello\nworld\n.");
    try t.expectEqualStrings("hello\nworld\n", other.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("hello\nworld\n", other.doc.body.items);
    try w.history(&h, true);
    try v.editCommand(w, ",{\n1c/hi/\n3c/end/\n}");
    try t.expectEqualStrings("hitwO\nend", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("One\ntwO\nOne\n", w.doc.body.items);
    try v.editCommand(w, "1k");
    try v.editCommand(w, "'p");
    try v.editCommand(w, ",{\n3c/END/\n1c/HI/\n}");
    try t.expectEqualStrings("HItwO\nOnEND", w.doc.body.items);
    try t.expectEqualStrings("HI", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expect(std.mem.endsWith(u8, h.windows.items[1].doc.body.items, "Edit: unknown command k\nEdit: can't handle '\nwarning: changes out of sequence\n"));
}

test "Acme Look wraps and Edit applies sam substitutions as one undoable change" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "αλΩ\nλΩ\n");
    try v.execute(w, "Look");
    try t.expectEqual(.none, v.prompt);
    try v.selectedCommand(w, "Look λ");
    try t.expectEqual(2, w.dot.start);
    w.dot = zero;
    try v.key(12);
    try v.key('λ');
    try v.key(10);
    try t.expectEqual(2, w.dot.start);
    try v.execute(w, "Look");
    try t.expectEqual(7, w.dot.start);
    try v.execute(w, "Look");
    try t.expectEqual(2, w.dot.start);
    try v.execute(w, "Edit");
    try t.expectEqual(.none, v.prompt);
    try v.selectedCommand(w, "Edit ,s/λ/μ/g");
    try t.expectEqualStrings("αμΩ\nμΩ\n", w.doc.body.items);
    try t.expectEqual(1, w.doc.revision);
    try t.expectEqual(2, w.doc.changes.items[0].at);
    try v.key(26);
    try t.expectEqualStrings("αλΩ\nλΩ\n", w.doc.body.items);
    try t.expect(!w.doc.dirty);
    try t.expectError(error.Substitution, v.editCommand(w, ",s/absent/q/"));
    try t.expectEqualStrings("αλΩ\nλΩ\n", w.doc.body.items);
    try v.editCommand(w, "2p");
    try t.expectEqualStrings("λΩ\n", h.windows.items[1].doc.body.items);
}

test "Acme column Cut follows a successful tag search while the argument stays in the tag" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "alpha bravo gamma\n");
    try w.write(&h, .tag, " bravo");
    const start = w.tag.items.len - "bravo".len;
    w.tag_dot = .{ .start = start, .end = w.tag.items.len };
    v.selection_owner = w.id;
    v.selection_tag = true;
    try v.lookCommand(w, "absent");
    try t.expect(v.lookup_owner == null);
    for ([_]u8{ 'l', 'r' }) |op| {
        v.lookup_owner = null;
        try v.action(w, op, .{ .start = start, .end = start }, false);
        try t.expectEqual(w.id, v.lookup_owner.?);
        try t.expectEqual(Range{ .start = 6, .end = 11 }, w.dot);
        try t.expect(v.warp == null);
    }
    v.lookup_owner = null;
    try v.lookCommand(w, "bravo");
    try v.headerCommand(1, "Cut", null);
    try t.expectEqualStrings("alpha  gamma\n", w.doc.body.items);
    try t.expectEqualStrings("bravo", try v.clip.read(a));
    const arg = View.Argument.capture(&v).?;
    try t.expect(arg.tag);
    try t.expectEqualStrings("bravo", w.tag.items[arg.dot.start..arg.dot.end]);
}

test "Acme column Cut follows B3 file navigation while the tag remains the chord argument" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const dest = try h.create("two");
    try dest.replace(&h, zero, "target\nnext\n");
    const source = try v.newWindow();
    try source.replace(&h, zero, "two:1\n");
    try source.write(&h, .tag, "\nlabel");
    const start = source.tag.items.len - "label".len;
    source.tag_dot = .{ .start = start, .end = source.tag.items.len };
    v.selection_owner = source.id;
    v.selection_tag = true;
    try v.look(source, 1);
    try t.expectEqual(dest.id, v.focus);
    try v.headerCommand(1, "Cut", null);
    try t.expectEqualStrings("next\n", dest.doc.body.items);
    try t.expectEqualStrings("target\n", try v.clip.read(a));
    const arg = View.Argument.capture(&v).?;
    try t.expectEqual(source.id, arg.id);
    try t.expect(arg.tag);
    try t.expectEqualStrings("label", source.tag.items[arg.dot.start..arg.dot.end]);
}

test "Acme source references distinguish Windows volumes and select sam addresses in unsaved buffers" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    try t.expect(View.addressSeparator("C:/folder/file") == null);
    try t.expectEqual("D:\\my docs\\file".len, View.addressSeparator("D:\\my docs\\file:5").?);
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const source = try std.fs.path.join(a, &.{ cwd, "source.zig" });
    defer a.free(source);
    const target = try h.create(source);
    try target.replace(&h, zero, "αβ\nγδ\n");
    const log = try v.newWindow();
    try log.replace(&h, zero, "source.zig:2");
    try v.look(log, 2);
    try t.expectEqual(target.id, v.focus);
    try t.expectEqualStrings("γδ\n", target.doc.body.items[target.dot.start..target.dot.end]);
    try v.openReference(":#1,#2", cwd, .lookup);
    try t.expectEqualStrings("β", target.doc.body.items[target.dot.start..target.dot.end]);
    try v.openReference("source.zig:/δ/", cwd, .lookup);
    try t.expectEqualStrings("δ", target.doc.body.items[target.dot.start..target.dot.end]);
    try t.expect(target.doc.dirty);
    try v.openReference(":1oops", cwd, .lookup);
    try t.expectEqualStrings("αβ\n", target.doc.body.items[target.dot.start..target.dot.end]);
    const before = target.dot;
    var buf: [256]u8 = undefined;
    for ([_]Str{ ":99", ":2,0", "://", ":/missing/" }, [_]Str{ "address out of range", "addresses out of order", "no previous regular expression", "no match for regexp" }) |addr, message| {
        if (v.openReference(addr, cwd, .lookup)) |_| return error.ExpectedInvalidAddress else |err| {
            try t.expectEqualStrings(message, Host.reason(@errorName(err), &buf));
            try t.expectEqual(before, target.dot);
        }
    }
}

test "Acme 9P show uses the dot at its position in a ctl write after a frame edit" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    const w = try v.newWindow();
    const lines: [180][10]u8 = @splat("012345678\n".*);
    try w.write(&h, .body, std.mem.asBytes(&lines));
    try w.write(&h, .addr, "0");
    try w.write(&h, .data, "λ\n");
    var frame = try v.bodyFrame(w, v.bodyArea(0, w));
    defer frame.deinit();
    const end = advance(w.doc.body.items, 0, frame.count());
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .id = w.id, .kind = .ctl }, .mode = 1 };
    w.setAddress(.{ .start = end - 1, .end = end + 1 });
    try s.control(&ctl, w, "dot=addr\nshow");
    try t.expectEqual(0, w.origin);
    w.setAddress(.{ .start = end, .end = end + 2 });
    try s.control(&ctl, w, "dot=addr");
    try t.expectEqual(0, w.origin);
    try w.write(&h, .addr, "#0,#1");
    try s.control(&ctl, w, "show\ndot=addr");
    try t.expect(!try v.showRequested());
    try t.expect(w.origin > 0 and w.origin < end);
    try t.expectEqualStrings("λ", w.doc.body.items[w.dot.start..w.dot.end]);
    try s.control(&ctl, w, "dot=addr\nshow");
    try t.expectEqual(0, w.origin);
}

test "Acme 9P show reveals the address without taking typing focus" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 250, 4 * (font.height + 1) + 4), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const first = try v.newWindow();
    const other = try h.create("sheet");
    for (0..100) |_| try other.doc.body.appendSlice(a, "αβγ\n");
    try other.write(&h, .addr, "99");
    try other.write(&h, .ctl, "dot=addr\nshow\n");
    try t.expectEqual(first.id, v.focus);
    try t.expect(try v.showRequested());
    try t.expectEqual(first.id, v.focus);
    try t.expectEqual(other, v.stack(0).windows[0]);
    try t.expectEqualStrings("αβγ\n", other.doc.body.items[other.dot.start..other.dot.end]);
    try t.expect(other.origin != 0);
    var frame = try v.bodyFrame(other, v.bodyArea(0, other));
    defer frame.deinit();
    try t.expect(frame.p0 != frame.p1);
    try t.expectEqual(other.dot.start, advance(other.doc.body.items, other.origin, frame.p0));
    try t.expect(!try v.showRequested());
    try other.write(&h, .ctl, "show\ndelete\n");
    try t.expect(!try v.showRequested());
    try t.expectEqual(first, try v.current());
}

test "Acme 9P Look replies preserve dot on failed addresses and finish the batch" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, ":99\n:2,0\n:/zz[ab]/\n:5\ntarget\n");
    const before = Range{ .start = 5, .end = 6 };
    w.dot = before;
    v.warp = null;
    try w.write(&h, .event, "ML0 3\n");
    try v.replay();
    try t.expectEqual(before, w.dot);
    try t.expectEqual(w.id, v.lookup_owner.?);
    try t.expect(v.warp == null);
    try w.write(&h, .event, "ML4 8\nML9 18\nML19 21\n");
    try v.replay();
    try t.expectEqualStrings("target\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqualStrings("address out of range\naddresses out of order\nno match for regexp\n", h.get(h.error_window.?).?.doc.body.items);
}

test "Acme 9P Execute replies use the first word for Undo, Redo and ID" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    const lines = "  Undo \n   Redo extra\n   ID test\nEdit $a/X/\n";
    try w.doc.body.appendSlice(a, lines);
    try w.write(&h, .event, "MX33 44\n");
    try v.replay();
    try t.expectEqualStrings(lines ++ "X", w.doc.body.items);
    try w.write(&h, .event, "MX0 8\n");
    try v.replay();
    try t.expectEqualStrings(lines, w.doc.body.items);
    try w.write(&h, .event, "MX8 22\nMX22 33\n");
    try v.replay();
    try t.expectEqualStrings(lines ++ "X", w.doc.body.items);
    try t.expectEqualStrings("/mnt/acme/1/\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqual(0, h.active_commands);
}

test "Acme 9P Execute replies handle inline Look and Tab in the body and tag" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.write(&h, .body, "Look bravo\nTab 7\nTab\nalpha bravo λκ\n");
    try w.write(&h, .tag, " Look λκ");
    w.readers = 1;
    try w.write(&h, .event, "MX0 10\n");
    try v.replay();
    try t.expectEqualStrings("bravo", w.doc.body.items[w.dot.start..w.dot.end]);
    const end = runes(w.tag.items);
    var buf: [80]u8 = undefined;
    const events = try std.fmt.bufPrint(&buf, "Mx{d} {d}\nMX11 16\nMX17 20\n", .{ end - 7, end });
    try w.write(&h, .event, events);
    try v.replay();
    try t.expectEqualStrings("λκ", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqual(7, w.tabstop.?);
    try t.expectEqualStrings(": Tab 7\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqual(0, w.events.items.len);
    try t.expectEqual(0, h.active_commands);
}

test "Acme 9P Indent replies distinguish per-window and global settings" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const other = try v.newWindow();
    other.indent = false;
    const w = try v.newWindow();
    try w.write(&h, .body, "Indent ON\nIndent OF\n");
    const arg = "Indent on extra";
    try w.write(&h, .tag, " λ " ++ arg);
    const end = runes(w.tag.items);
    var buf: [64]u8 = undefined;
    try w.write(&h, .event, try std.fmt.bufPrint(&buf, "Mx{d} {d}\n", .{ end - arg.len, end }));
    try v.replay();
    try t.expect(w.indent.? and !other.indent.? and !h.autoindent);
    try t.expect(h.error_window == null);
    try w.write(&h, .event, "MX0 9\n");
    try v.replay();
    try t.expect(w.indent == null and other.indent == null and h.autoindent);
    try w.write(&h, .event, "MX10 19\n");
    try v.replay();
    try t.expect(!h.autoindent);
    try t.expectEqualStrings("Indent ON\nIndent OFF\n", h.get(h.error_window.?).?.doc.body.items);
}

test "Acme B2 submits local commands and never executes unsolicited external 9P event replies" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "echo hello");
    w.dot = .{ .start = 0, .end = w.doc.body.items.len };
    try w.write(&h, .event, "MX0 10\n");
    try v.replay();
    try t.expectEqual(.none, v.prompt);
    try v.action(w, 'X', zero, false);
    try t.expectEqual(.none, v.prompt);
    try t.expectEqualStrings("NoCommandEnvironment", v.warning);
    try t.expectEqualStrings("echo hello", v.entry.items);
    try v.key(27);
    try t.expectEqual(0, h.active_commands);
    try h.output(w.id, "hello\n");
    const output = h.get(h.error_window.?).?;
    try h.output(w.id, "again\n");
    try t.expectEqualStrings("hello\nagain\n", output.doc.body.items);
    try t.expect(!output.doc.dirty);
    try output.replace(&h, zero, "manual ");
    try h.output(w.id, "third\n");
    try t.expectEqual(output.id, h.error_window.?);
    try t.expectEqualStrings("manual hello\nagain\nthird\n", output.doc.body.items);
}

test "Acme selection pipes log one undo step and avoid overwriting concurrent edits" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    try w.doc.body.appendSlice(a, "first λ last");
    w.dot = .{ .start = 6, .end = 8 };
    var job = Command{ .host = &h, .id = w.id, .where = w.dot, .generation = w.doc.generation, .replace = true };
    defer job.arena.deinit();
    w.readers = 1;
    try job.publish(.{ .out = "middle", .success = true });
    try t.expectEqualStrings("ED6 7 0 0 \nFI6 12 0 6 middle\n", w.events.items);
    try t.expectEqualStrings("first middle last", w.doc.body.items);
    try t.expectEqualStrings("middle", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqual(1, w.doc.revision);
    try w.history(&h, false);
    try t.expectEqualStrings("first λ last", w.doc.body.items);
    job.generation = w.doc.generation;
    try w.replace(&h, zero, "!");
    try job.publish(.{ .out = "delayed", .success = true });
    try t.expectEqualStrings("!first λ last", w.doc.body.items);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "delayed"));
    job.generation = w.doc.generation;
    try job.publish(.{ .out = "bad", .diagnostics = "failed" });
    try t.expectEqualStrings("!first λ last", w.doc.body.items);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "badfailed"));
}

test "Acme dump round-trip restores dirty Unicode text, custom tags, fonts and column sizes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const name = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "session" });
    defer a.free(name);
    const file = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "name with space" });
    defer a.free(file);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "name with space", .data = "saved" });
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32) };
    defer v.target.deinit();
    const original = try v.newWindow();
    try original.replace(&h, zero, "λΨ\r\nαβ");
    original.dot = .{ .start = 2, .end = 4 };
    try original.control(&h, "font /mnt/font/Fixed/24/font");
    try t.expectEqualStrings("/mnt/font/Fixed/24/font", original.fontName(&h));
    try t.expectError(error.FileNotFound, original.control(&h, "font does-not-exist.font"));
    try t.expectEqualStrings("/mnt/font/Fixed/24/font", original.fontName(&h));
    try original.write(&h, .tag, "Other\nLines");
    try v.split();
    const second = try v.current();
    try second.rename(a, file);
    try second.getFile(&h);
    const client = try h.create("+Client");
    client.readers = 1;
    try client.control(&h, "dumpdir /sample path\ndump app\ndump app λ");
    try t.expectError(error.BadControl, client.control(&h, "dump \x00"));
    client.column = 1;
    v.widths[0] = 520 - v.columnBase();
    v.widths[1] = 280 - v.columnBase();
    try h.headers[0].init(a, "Newcol Exit λ");
    try h.headers[2].init(a, "New Δ");
    try v.saveDump(name);
    try v.saveDump(name);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "name with space", .data = "updated" });
    const state = try tmp.dir.readFileAlloc(t.io, "session", a, .limited(8192));
    defer a.free(state);
    try t.expect(std.mem.endsWith(u8, state, "\n/sample path\napp λ\n"));
    var session = Session{ .h = &h };
    session.drop(.{ .node = .{ .kind = .event, .id = client.id }, .mode = 2 });
    try t.expect(client.dump_command == null and client.dump_dir == null);
    var restored = Host{ .io = t.io, .a = a, .user = "test" };
    defer restored.deinit();
    try restored.load(state);
    try t.expectEqualStrings("Newcol Exit λ", restored.headers[0].contents(0));
    try t.expectEqualStrings("New Δ", restored.headers[2].contents(2));
    v.host = &restored;
    v.columns = @splat(0);
    v.initialLayout(false);
    try t.expectEqual(2, restored.windows.items.len);
    try t.expectEqual(2, v.ncol);
    try t.expectEqual(520, v.pane(1).min.x);
    const loaded = restored.get(1).?;
    try t.expectEqualStrings(original.doc.body.items, loaded.doc.body.items);
    try t.expectEqualStrings(original.tag.items, loaded.tag.items);
    try t.expectEqual(original.dot, loaded.dot);
    try t.expect(loaded.fixed and loaded.doc.dirty);
    try t.expectEqualStrings(original.fontName(&h), loaded.fontName(&restored));
    try t.expectEqual(original.tabWidth(&h), loaded.tabWidth(&restored));
    try t.expect(v.bodyFont(loaded) != v.alternate);
    try v.execute(loaded, "Font");
    try t.expectEqual(v.font, v.bodyFont(loaded));
    try t.expectEqualStrings("updated", restored.get(2).?.doc.body.items);
    try t.expectEqualStrings(file, try restored.get(2).?.path());
}

test "Acme rdsel snapshots, multi-frame wrsel and empty filter output" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    try w.edit(&h, zero, "xyλz", 'F');
    w.dot = .{ .start = 1, .end = 4 };
    var s = Session{ .h = &h };
    defer s.reset();
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .rdsel, .id = w.id } });
    try s.fids.put(h.a, 2, .{ .node = .{ .kind = .wrsel, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 0 }, h.io);
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 1 }, h.io);
    try t.expectEqualStrings("xz", w.doc.body.items);
    _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 2, .data = "α" }, h.io);
    w.dot = zero;
    _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 2, .data = "β" }, h.io);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 2 }, h.io);
    try t.expectEqualStrings("xαβz", w.doc.body.items);
    try t.expectEqualStrings("αβ", w.doc.body.items[w.dot.start..w.dot.end]);
    const old = try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 100 }, h.io);
    try t.expectEqualStrings("yλ", old.data);
    var second = Session{ .h = &h };
    defer second.reset();
    try second.fids.put(h.a, 1, .{ .node = .{ .kind = .rdsel, .id = w.id } });
    const open = Msg{ .kind = .Topen, .fid = 1, .mode = 0 };
    try t.expectEqualStrings("already in use", (try second.dispatch(&open, h.io)).ename);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expectEqual(.Ropen, (try second.dispatch(&open, h.io)).kind);
    try w.history(&h, false);
    try t.expectEqualStrings("xyλz", w.doc.body.items);
    try w.history(&h, true);
    try t.expectEqualStrings("xαβz", w.doc.body.items);
    w.dot = .{ .start = 1, .end = 5 };
    try s.fids.put(h.a, 2, .{ .node = .{ .kind = .wrsel, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 1 }, h.io);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 2 }, h.io);
    try t.expectEqualStrings("xz", w.doc.body.items);
}

test "Acme wrsel observes clean, mark and data clunk between writes and ends nomark" {
    const t = std.testing;
    for ([_]struct { ctl: ?Str, first: Str, second: Str }{
        .{ .ctl = "clean", .first = "aXYZc", .second = "aXYZc" },
        .{ .ctl = "mark", .first = "aXc", .second = "abc" },
        .{ .ctl = "nomark", .first = "abc", .second = "abc" },
        .{ .ctl = null, .first = "aXYc", .second = "aXc" },
    }) |case| {
        var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
        defer h.deinit();
        const w = try h.create("one");
        try w.write(&h, .body, "abc");
        try w.control(&h, "clean");
        w.dot = .{ .start = 1, .end = 2 };
        var s = Session{ .h = &h };
        defer s.reset();
        try s.fids.put(h.a, 1, .{ .node = .{ .kind = .wrsel, .id = w.id } });
        try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io)).kind);
        try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "X" }, h.io)).kind);
        if (case.ctl) |ctl| {
            try w.control(&h, ctl);
        } else {
            try s.fids.put(h.a, 2, .{ .node = .{ .kind = .data, .id = w.id } });
            _ = try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 2 }, h.io);
            _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 2 }, h.io);
        }
        for ([_]Str{ "Y", "Z" }) |part| {
            try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = part }, h.io)).kind);
        }
        _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
        try w.write(&h, .body, "!");
        for ([_]Str{ "aXYZc", case.first, case.second }) |expected| {
            try w.history(&h, false);
            try t.expectEqualStrings(expected, w.doc.body.items);
        }
    }
}

test "Acme Zerox Undo and Redo restore peer carets and select the last wrsel write" {
    const t = std.testing;
    for ([_]bool{ false, true }) |mark| {
        var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
        defer h.deinit();
        const w = try h.create("one");
        try w.write(&h, .body, "abcλdef");
        try w.control(&h, "clean");
        w.dot = .{ .start = 1, .end = 5 };
        const peer = try h.zerox(w);
        var s = Session{ .h = &h };
        defer s.reset();
        try s.fids.put(h.a, 1, .{ .node = .{ .kind = .wrsel, .id = peer.id } });
        try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io)).kind);
        for ([_]Str{ "Ω", "abc", "z" }, 0..) |part, i| {
            if (i == 1) try w.control(&h, if (mark) "mark" else "nomark");
            try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = part }, h.io)).kind);
        }
        _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
        try w.history(&h, false);
        if (mark) {
            try t.expectEqualStrings("aΩdef", w.doc.body.items);
            try t.expectEqual(Range{ .start = 1, .end = 3 }, peer.dot);
            try w.history(&h, false);
        }
        try t.expectEqualStrings("abcλdef", w.doc.body.items);
        try t.expectEqual(Range{ .start = 1, .end = 5 }, w.dot);
        try t.expectEqual(Range{ .start = 5, .end = 5 }, peer.dot);
        try w.history(&h, true);
        if (mark) try w.history(&h, true);
        try t.expectEqualStrings("aΩabczdef", w.doc.body.items);
        try t.expectEqualStrings("z", w.doc.body.items[w.dot.start..w.dot.end]);
        try t.expectEqual(Range{ .start = 7, .end = 7 }, peer.dot);
    }
}

test "Acme 9P data follows a visible insertion past the frame without selecting it" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    const w = try v.newWindow();
    const lines: [180][10]u8 = @splat("012345678\n".*);
    try w.write(&h, .body, std.mem.asBytes(&lines));
    try w.write(&h, .addr, "#600,#604");
    try w.control(&h, "dot=addr");
    try v.reveal(w);
    const origin = runes(w.doc.body.items[0..w.origin]);
    var s = Session{ .h = &h };
    defer s.reset();
    var f = Fid{ .node = .{ .kind = .xdata, .id = w.id } };
    for ([_]Str{ "#10,#14", "#1400,#1404", "#650,#654" }) |address| {
        try w.write(&h, .addr, address);
        try t.expectEqualStrings("0123", try s.read(&f, &.{ .kind = .Tread, .count = 32 }));
        try t.expectEqual(origin, runes(w.doc.body.items[0..w.origin]));
        try w.write(&h, .addr, address);
        const output: [50][11]u8 = @splat("Ω01234567\n".*);
        const visible = eq(address, "#650,#654");
        try w.write(&h, .data, if (visible) std.mem.asBytes(&output) else "Ω12x");
        try t.expectEqualStrings("0123", w.doc.body.items[w.dot.start..w.dot.end]);
        if (visible) {
            try t.expect(w.origin > w.dot.end and w.origin <= w.address().end);
            var frame = try v.bodyFrame(w, v.bodyArea(0, w));
            defer frame.deinit();
            try t.expect(w.address().end < advance(w.doc.body.items, w.origin, frame.count()));
        } else try t.expectEqual(origin, runes(w.doc.body.items[0..w.origin]));
    }
}

test "Acme Zerox history clips offscreen endpoints and preserves the scrolled origin" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    const w = try v.newWindow();
    const lines: [150][10]u8 = @splat("012345678\n".*);
    try w.write(&h, .body, "abcλdef\n");
    try w.write(&h, .body, std.mem.asBytes(&lines));
    const peer = try h.zerox(w);
    v.placeFile(peer, 0, null);
    peer.dot = .{ .start = 600, .end = 610 };
    try w.write(&h, .addr, "#1,#4");
    try w.write(&h, .data, "Ωxyz");
    try t.expectEqual(Range{ .start = 601, .end = 611 }, peer.dot);
    var frame = try v.bodyFrame(peer, v.bodyArea(0, peer));
    defer frame.deinit();
    const end = advance(w.doc.body.items, 0, frame.count());
    try t.expect(end > 10 and end < 600);
    peer.dot.start = 10;
    try w.history(&h, false);
    try t.expectEqual(Range{ .start = 9, .end = end - 1 }, peer.dot);
    try w.history(&h, true);
    try t.expectEqual(Range{ .start = 10, .end = end }, peer.dot);
    peer.dot = .{ .start = 601, .end = 611 };
    var s = Session{ .h = &h };
    defer s.reset();
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .wrsel, .id = peer.id } });
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io)).kind);
    try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "Ωxyz" }, h.io)).kind);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expect(try v.showRequested());
    const scrolled = peer.origin;
    try t.expect(scrolled > 10 and scrolled <= peer.dot.start);
    peer.dot = .{ .start = 1, .end = 3 };
    try w.history(&h, false);
    try t.expectEqual(Range{ .start = scrolled, .end = scrolled }, peer.dot);
    try w.history(&h, false);
    try t.expectEqual(scrolled - 1, peer.origin);
    try t.expectEqual(Range{ .start = scrolled - 1, .end = scrolled - 1 }, peer.dot);
    try w.history(&h, true);
    try t.expectEqual(scrolled, peer.origin);
    try t.expectEqual(Range{ .start = scrolled, .end = scrolled }, peer.dot);
}

test "Acme empty wrsel clears Redo before the first complete output rune" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("one");
    try w.write(&h, .body, "!");
    try w.history(&h, false);
    var s = Session{ .h = &h };
    defer s.reset();
    const open = Msg{ .kind = .Topen, .fid = 1, .mode = 1 };
    const node = Node{ .kind = .wrsel, .id = w.id };
    try s.fids.put(h.a, 1, .{ .node = node });
    try t.expectEqual(.Ropen, (try s.dispatch(&open, h.io)).kind);
    try t.expectEqual(0, w.doc.changes.items.len);
    for ([_]Str{ "", "\x00", "\xf0", "\x9f", "" }) |part| {
        try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = part }, h.io)).kind);
    }
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try w.checkMenu(&h);
    try t.expectEqualStrings("one Del Snarf Redo | Look ", w.tag.items);
    try w.control(&h, "dot=addr");
    try t.expectEqualStrings("one Del Snarf Put | Look ", w.tag.items);
    try w.history(&h, true);
    try t.expectEqualStrings("", w.doc.body.items);

    try s.fids.put(h.a, 1, .{ .node = node });
    try t.expectEqual(.Ropen, (try s.dispatch(&open, h.io)).kind);
    for ([_]Str{ "\xf0", "\x9f", "", "\xa6", "\x8a", "\xce", "\xbb", "" }) |part| {
        try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = part }, h.io)).kind);
    }
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expectEqualStrings("🦊λ", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);
}

test "Acme wrsel selects on clunk while Zerox rdsel snapshots survive shared edits" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    try w.write(&h, .body, "abcλdef");
    w.dot = .{ .start = 1, .end = 5 };
    const peer = try h.zerox(w);
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]*Window{ w, peer }, 1..) |view, i| {
        const fid: u32 = @intCast(i);
        try s.fids.put(h.a, fid, .{ .node = .{ .kind = .rdsel, .id = view.id } });
        try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = fid, .mode = 0 }, h.io)).kind);
    }
    try s.fids.put(h.a, 3, .{ .node = .{ .kind = .wrsel, .id = w.id } });
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 3, .mode = 1 }, h.io)).kind);
    try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 3, .data = "Ω" }, h.io)).kind);
    try t.expectEqual(Range{ .start = 1, .end = 1 }, w.dot);
    try t.expectEqual(w.dot, peer.dot);
    try w.write(&h, .addr, "#0,#2");
    try w.control(&h, "dot=addr");
    try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 3, .data = "abc" }, h.io)).kind);
    try t.expectEqualStrings("aΩ", w.doc.body.items[w.dot.start..w.dot.end]);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 3 }, h.io);
    try t.expectEqualStrings("Ωabc", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqual(Range{ .start = 1, .end = 1 }, peer.dot);
    for ([_]u32{ 1, 2 }) |fid| {
        const old = try s.dispatch(&.{ .kind = .Tread, .fid = fid, .count = 100 }, h.io);
        try t.expectEqualStrings("bcλ", old.data);
    }
}

test "Acme wrsel leading backspaces retain the original rune range across writes" {
    const t = std.testing;
    for ([_]struct { addr: Str = "#3,#5", frames: []const Str, body: Str, selected: Str }{
        .{ .frames = &.{"\x08Z"}, .body = "abZΩfg", .selected = "Ω" },
        .{ .frames = &.{"\x08\x08λ"}, .body = "aλΩfg", .selected = "f" },
        .{ .frames = &.{"Z\x08X"}, .body = "abλXΩfg", .selected = "X" },
        .{ .frames = &.{ "αβ", "\x08Z", "Y" }, .body = "abλαZΩYfg", .selected = "αZΩY" },
        .{ .addr = "#6,#8", .frames = &.{ "\x08\x08", "XYZ" }, .body = "abλcXYZ", .selected = "Z" },
    }) |case| {
        var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
        defer h.deinit();
        const w = try h.create("");
        const original = "abλcdΩfg";
        try w.write(&h, .body, original);
        try w.write(&h, .addr, case.addr);
        try w.control(&h, "dot=addr");
        var s = Session{ .h = &h };
        defer s.reset();
        try s.fids.put(h.a, 1, .{ .node = .{ .kind = .wrsel, .id = w.id } });
        _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io);
        for (case.frames) |data| {
            const reply = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = data }, h.io);
            try t.expectEqual(.Rwrite, reply.kind);
        }
        _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
        try t.expectEqualStrings(case.body, w.doc.body.items);
        try t.expectEqualStrings(case.selected, w.doc.body.items[w.dot.start..w.dot.end]);
        try w.history(&h, false);
        try t.expectEqualStrings(original, w.doc.body.items);
        try w.history(&h, true);
        try t.expectEqualStrings(case.body, w.doc.body.items);
    }
}

test "Acme log readers track separate offsets and start with new events" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var s = Session{ .h = &h };
    defer s.reset();
    const first = try h.create("one");
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .log } });
    try s.fids.put(h.a, 2, .{ .node = .{ .kind = .log } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 0 }, h.io);
    const second = try h.create("λ");
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 0 }, h.io);
    try first.control(&h, "del");
    try t.expectEqualStrings("2 ne", (try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 4 }, h.io)).data);
    try t.expectEqualStrings("1 del one\n", (try s.dispatch(&.{ .kind = .Tread, .fid = 2, .count = 99 }, h.io)).data);
    try t.expectEqualStrings("w λ\n", (try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 99 }, h.io)).data);
    try t.expectEqualStrings("1 del one\n", (try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 99 }, h.io)).data);
    for (0..300) |_| h.logWindow(second, "focus");
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 2 }, h.io);
    for (0..300) |_| try t.expectEqualStrings("2 focus λ\n", (try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 99 }, h.io)).data);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expectEqual(0, h.log_entries.items.len);
}

test "Acme 9P nomark keeps the saved sequence and preserves Redo on append" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create(path);
    try w.write(&h, .body, "a");
    try w.control(&h, "put\nnomark");
    try w.write(&h, .body, "b");
    try w.write(&h, .body, "c");
    try w.syncMenu(&h);
    try t.expect(w.dirty and std.mem.find(u8, w.tag.items, "Snarf Undo |") != null);
    try w.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);
    try w.history(&h, true);
    try t.expectEqualStrings("abc", w.doc.body.items);
    try t.expect(!w.dirty and w.modified());
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("a", try tmp.dir.readFile(t.io, "file", &buf));

    try w.control(&h, "mark");
    try w.write(&h, .body, "λ");
    try w.control(&h, "put");
    try w.history(&h, false);
    try w.write(&h, .body, "Ω");
    try t.expectEqualStrings("abcΩ", w.doc.body.items);
    try w.history(&h, true);
    try t.expectEqualStrings("abcλΩ", w.doc.body.items);
    try t.expect(!w.dirty);
    try w.history(&h, false);
    try w.control(&h, "mark");
    try w.write(&h, .body, "x");
    try w.history(&h, true);
    try t.expectEqualStrings("abcΩx", w.doc.body.items);
    try t.expect(w.dirty);
}

test "Acme 9P explicit marks group disjoint writes under nomark" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    try w.write(&h, .body, "ab");
    try w.write(&h, .ctl, "nomark\nmark");
    try w.write(&h, .body, "λ");
    try w.write(&h, .addr, "#0,#1");
    try w.write(&h, .data, "Ω");
    try w.write(&h, .ctl, "mark");
    try w.write(&h, .body, "Z");
    try w.write(&h, .body, "!");
    try t.expectEqualStrings("ΩbλZ!", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("Ωbλ", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("ab", w.doc.body.items);
    try w.history(&h, false);
    try t.expect(!w.doc.dirty);
    try w.history(&h, true);
    try w.history(&h, true);
    try t.expectEqualStrings("Ωbλ", w.doc.body.items);
    try w.control(&h, "clean");
    try t.expectEqual(0, w.doc.changes.items.len);
    try w.control(&h, "nomark\nmark");
    for (0..1025) |_| try w.write(&h, .body, "x");
    try w.history(&h, false);
    try t.expectEqualStrings("Ωbλ", w.doc.body.items);
    try t.expect(!w.doc.dirty);
}

test "Acme 9P mark clears redo and nomark reuses the file sequence" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    try w.write(&h, .body, "a");
    try w.control(&h, "nomark");
    try w.write(&h, .body, "b");
    try w.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);
    try w.control(&h, "mark");
    try w.history(&h, true);
    try t.expectEqualStrings("", w.doc.body.items);
    try t.expect(!w.dirty and w.nomark);
    try t.expect(std.mem.find(u8, w.tag.items, "Snarf Put |") != null);
    try w.history(&h, false);
    try w.syncMenu(&h);
    try t.expect(std.mem.find(u8, w.tag.items, "Snarf |") != null);

    try w.control(&h, "mark");
    w.doc.saveRevision();
    try w.syncMenu(&h);
    try t.expect(std.mem.find(u8, w.tag.items, "Snarf |") != null);
    try w.history(&h, false);
    try w.syncMenu(&h);
    try t.expect(w.dirty and std.mem.find(u8, w.tag.items, "Snarf Put |") != null);

    try w.control(&h, "dirty\nclean");
    try w.write(&h, .body, "a");
    try w.write(&h, .body, "b");
    try w.history(&h, false);
    try t.expectEqualStrings("ab", w.doc.body.items);
    try t.expect(w.dirty and w.doc.changes.items.len == 0);
}

test "Acme ctl normalizes malformed names before updating Zerox tags and undo history" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("before");
    const peer = try h.zerox(w);
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .id = w.id, .kind = .ctl }, .mode = 1 };
    try s.control(&ctl, w, "name λ\xff\xce\ndirty");
    try t.expectError(error.NullName, s.control(&ctl, w, "name x\x00\xff\n"));
    for ([_]*Window{ w, peer }) |view|
        try t.expectEqualStrings("λ��", view.tag.items[0..view.name_len]);
    try w.history(&h, false);
    try t.expectEqualStrings("before", peer.tag.items[0..peer.name_len]);
    try w.history(&h, true);
    try t.expectEqualStrings("λ��", peer.tag.items[0..peer.name_len]);
}

test "Acme ctl writes require complete string arguments and dirty does not add Put" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .id = w.id, .kind = .ctl }, .mode = 1 };
    for ([_]Str{ "\nshow", "name x", "font x", "dumpdir x", "dump x", "name \n" }) |invalid|
        try t.expectError(error.BadControl, s.control(&ctl, w, invalid));
    try t.expectError(error.BadFileChar, s.control(&ctl, w, "name a\tb\n"));
    try t.expectError(error.NullName, s.control(&ctl, w, "name a\x00b\n"));
    try t.expectError(error.NullFont, s.control(&ctl, w, "font a\x00b\n"));
    try t.expectError(error.NullDump, s.control(&ctl, w, "dump a\x00b\n"));
    try t.expectError(error.NullDumpDir, s.control(&ctl, w, "dumpdir a\x00b\n"));
    try s.control(&ctl, w, "cleanshow\n\ndirty");
    try t.expect(w.show_pending and w.doc.dirty);
    h.fonts[0] = "/Ben's fonts/path";
    w.frame_width = 690;
    var buf: [512]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try w.ctl(&h, &out, true);
    try t.expect(std.mem.find(u8, out.buffered(), "        690 '/Ben''s fonts/path' ") != null);
    try t.expect(std.mem.find(u8, w.tag.items, " Put") == null);
    const peer = try h.zerox(w);
    try t.expectError(error.Dirty, s.control(&ctl, w, "del"));
    try t.expect(!w.deleted and !peer.deleted);
    try s.fids.put(h.a, 1, .{ .node = .{ .id = w.id, .kind = .body }, .mode = 0 });
    try s.control(&ctl, w, "delete");
    const reply = try s.dispatch(&.{ .kind = .Tread, .fid = 1, .count = 8 }, h.io);
    try t.expectEqualStrings("deleted window", reply.ename);
    try t.expect(!peer.deleted);
}

test "Acme ctl locks belong to an open fid and release on clunk or disconnect" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    var s = Session{ .h = &h };
    defer s.reset();
    var other = Session{ .h = &h };
    defer other.reset();
    const ctl = Fid{ .node = .{ .id = w.id, .kind = .ctl }, .mode = 1 };
    try s.fids.put(h.a, 1, ctl);
    try s.fids.put(h.a, 2, ctl);
    try other.fids.put(h.a, 1, ctl);
    _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "lock\nname changed\n" }, h.io);
    try t.expectEqualStrings("changed", try w.path());
    try t.expectEqual(&s, w.ctl_owner.?);
    try t.expectError(error.NotLocked, other.control(other.fids.getPtr(1).?, w, "unlock"));
    try t.expectError(error.AlreadyLocked, s.control(s.fids.getPtr(2).?, w, "lock"));
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expect(w.ctl_owner == null);
    try other.control(other.fids.getPtr(1).?, w, "lock\nunlock\nlock");
    try t.expectEqual(&other, w.ctl_owner.?);
    other.reset();
    try t.expect(w.ctl_owner == null);
}

test "Acme 9P numeric addresses follow addr.c across rune and EOF boundaries" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    const text = "a\nλb\n終x";
    try w.write(&h, .body, text);
    for ([_]struct { Str, usize, usize }{
        .{ "4", 10, 10 },
        .{ "#0-#2", 6, 6 },
        .{ "#3+0", 6, 6 },
        .{ "#3-0", 2, 2 },
        .{ "$-0", 6, 10 },
        .{ "1#3", 4, 4 },
        .{ "1;2;+", 0, 10 },
    }) |case| {
        const expr, const start, const end = case;
        try w.write(&h, .addr, expr);
        try t.expectEqual(Range{ .start = start, .end = end }, w.addr);
        try t.expectEqual(w.addr, try @import("sam.zig").resolveLookAddress(h.a, text, zero, expr));
    }
    try t.expectError(error.Address, w.write(&h, .addr, "#0-#8"));
    try t.expectError(error.BadAddress, w.write(&h, .addr, "#"));
    try t.expectEqual(Range{ .start = 0, .end = 10 }, w.addr);
}

test "Acme limit=addr bounds forward searches until the final address clunk" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    try w.write(&h, .body, "λaλaλ");
    var s = Session{ .h = &h };
    defer s.reset();
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .addr, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 2 }, h.io);
    try w.write(&h, .addr, "#1,#4");
    try w.control(&h, "limit=addr");
    try s.fids.put(h.a, 2, .{ .node = .{ .kind = .addr, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 2 }, h.io);
    try t.expectEqual(Range{ .start = 2, .end = 6 }, w.addr);
    try w.write(&h, .addr, "0");
    try w.write(&h, .addr, "/λ/");
    try t.expectEqual(Range{ .start = 0, .end = 2 }, w.addr);
    try w.write(&h, .addr, "/λ/");
    try t.expectEqual(Range{ .start = 3, .end = 5 }, w.addr);
    try t.expectError(error.Search, w.write(&h, .addr, "/λ/"));
    for ([_]Str{ "$", "0" }) |at| {
        try w.write(&h, .addr, at);
        try w.write(&h, .addr, "?λ?");
        try t.expectEqual(Range{ .start = 6, .end = 8 }, w.addr);
    }
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 2 }, h.io);
    try w.write(&h, .addr, "0");
    try w.write(&h, .data, "ab");
    try w.write(&h, .addr, "#3");
    try t.expectError(error.Search, w.write(&h, .addr, "/λ/"));
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .addr, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 2 }, h.io);
    try t.expectEqual(zero, w.addr);
    try w.write(&h, .addr, "#4");
    try w.write(&h, .addr, "/λ/");
    try t.expectEqual(Range{ .start = 5, .end = 7 }, w.addr);
}

test "Acme file tag accepts live Unicode edits, events and middle-clicks without changing body" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try h.create("λ");
    const y = 2 * v.top + 3;
    const x = View.gutter + try font.stringWidth(w.tag.items) + 1;
    try v.mouse(.{ .buttons = 1, .x = x + 20, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = x + 20, .y = y, .time = 2 });
    try t.expect(v.tagging);
    w.readers = 1;
    try v.key('ψ');
    try v.paint();
    try v.key(8);
    try t.expect(std.mem.startsWith(u8, w.events.items, "Ki"));
    try t.expect(std.mem.find(u8, w.events.items, "\nKd") != null);
    w.readers = 0;
    for ("Font") |c| try v.key(c);
    try t.expectEqualStrings("λ" ++ View.file_text ++ "Font", w.tag.items);
    try v.mouse(.{ .buttons = 2, .x = x, .y = y, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 3 });
    try t.expect(!v.tagging and w.fixed and !w.doc.dirty);
    try t.expectEqualStrings("", w.doc.body.items);
}

test "Acme tag lookups use tag coordinates and can be returned by a 9P client" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create("");
    const x = View.gutter + try font.stringWidth(w.tag.items) + 1;
    w.readers = 1;
    try w.write(&h, .body, "a λκ");
    try w.write(&h, .tag, "λκ");
    try v.mouse(.{ .buttons = 4, .x = x, .y = 2 * v.top + 3, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = 2 * v.top + 3, .time = 1 });
    var r = Io.Reader.fixed(w.events.items);
    const Event = @import("acme.zig").Event;
    const body = (try Event.read(&r)).?;
    try t.expectEqual('E', body.original.origin);
    try t.expectEqual('I', body.original.op);
    const tag = (try Event.read(&r)).?;
    try t.expectEqual('E', tag.original.origin);
    try t.expectEqual('i', tag.original.op);
    const look = (try Event.read(&r)).?;
    try t.expectEqual('l', look.original.op);
    try t.expectEqualStrings("λκ", look.expanded.text.bytes());
    var buffer: [64]u8 = undefined;
    var reply = Io.Writer.fixed(&buffer);
    try look.reply(&reply);
    try w.write(&h, .event, reply.buffered());
    try v.replay();
    try t.expectEqualStrings("λκ", w.doc.body.items[w.dot.start..w.dot.end]);

    // xfideventwrite processes every lookup in the same write. A tag
    // search that misses leaves the following body lookup intact.
    const start = runes(w.tag.items) + 1;
    try w.write(&h, .tag, " absent");
    w.events.clearRetainingCapacity();
    for ([_]u8{ 'l', 'r' }, [_]Str{ "ML0 1", "ML2 4" }, [_]Str{ "a", "λκ" }) |op, body_event, expected| {
        const group = try std.fmt.bufPrint(&buffer, "M{c}{d} {d}\n{s}\n", .{ op, start, start + 6, body_event });
        try w.write(&h, .event, group);
        try v.replay();
        try t.expectEqualStrings(expected, w.doc.body.items[w.dot.start..w.dot.end]);
        try t.expectEqual(0, w.events.items.len);
    }
}

test "Acme streams wait for fullrune before replacing malformed trailing bytes" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    var s = Session{ .h = &h };
    defer s.reset();
    var body = Fid{ .node = .{ .kind = .body, .id = w.id } };
    var tag = Fid{ .node = .{ .kind = .tag, .id = w.id } };
    try s.writeText(&body, "λ\xe2X");
    try s.writeText(&tag, "A\x80");
    try t.expectEqualStrings("λ", w.doc.body.items);
    try t.expectEqualStrings(View.file_text ++ "A", w.tag.items);
    try s.writeText(&body, "Y\xff12");
    try t.expectEqualStrings("λ�XY", w.doc.body.items);
    try t.expectEqual(3, body.pending);
    try s.writeText(&tag, "B");
    try t.expectEqualStrings(View.file_text ++ "A�B", w.tag.items);
    try s.writeText(&body, "3");
    try t.expectEqualStrings("λ�XY�123", w.doc.body.items);
    try t.expectEqual(0, body.pending);
}

test "Acme streams UTF-8 across frames without exposing partial runes in events" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    var s = Session{ .h = &h };
    defer s.reset();
    w.readers = 1;
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .body, .id = w.id }, .mode = 1 });
    try s.fids.put(h.a, 2, .{ .node = .{ .kind = .tag, .id = w.id }, .mode = 1 });
    for ("🚀"[0..3]) |byte| {
        _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = &.{byte} }, h.io);
        try t.expectEqualStrings("", w.doc.body.items);
    }
    _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 2, .data = "λ"[0..1] }, h.io);
    _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "🚀"[3..] }, h.io);
    try t.expectEqualStrings("🚀", w.doc.body.items);
    try t.expectEqualStrings("EI0 1 0 1 🚀\n", w.events.items);
    _ = try s.dispatch(&.{ .kind = .Twrite, .fid = 2, .data = "λ"[1..] }, h.io);
    try t.expectEqualStrings(View.file_text ++ "λ", w.tag.items);
}

test "Acme dragging across the file tag selects a command without executing on release" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try h.create("λ");
    const x = View.gutter + try font.stringWidth(w.tag.items) + 1;
    const y = 2 * v.top + 3;
    try w.write(&h, .tag, "echo λ");
    try v.mouse(.{ .buttons = 1, .x = x + 140, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = 2 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 3 });
    try v.paint();
    try t.expectEqualStrings("echo λ", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try t.expectEqual(.none, v.prompt);
    try v.mouse(.{ .buttons = 2, .x = x, .y = y, .time = 4 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 4 });
    try t.expectEqual(.none, v.prompt);
    try t.expectEqualStrings("NoCommandEnvironment", v.warning);
    try t.expectEqualStrings("echo λ", v.entry.items);
    try v.key(27);
    try t.expectEqual(0, h.active_commands);
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 5 });
    try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = 6 });
    try v.mouse(.{ .buttons = 1, .x = x + 100, .y = y, .time = 7 });
    try v.mouse(.{ .buttons = 0, .x = x + 100, .y = y, .time = 8 });
    try v.key('ψ');
    try t.expectEqualStrings("λ" ++ View.file_text ++ "ψ", w.tag.items);
}

test "Acme Look keeps the current Zerox across mouse chords in another column" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const left = try h.create("one");
    try left.doc.body.appendSlice(a, "alpha\none:3\ntarget\n");
    v.activate(left.id);
    v.addColumn();
    const right = try h.zerox(left);
    right.column = 1;
    v.activate(right.id);
    try v.paint();
    const body = v.bodyArea(0, left);
    const y = body.min.y + 2;
    for ([_]u32{ 1, 1, 3, 1, 5, 1, 0 }, 0..) |buttons, i|
        try v.mouse(.{ .buttons = buttons, .x = if (i == 0) body.min.x else body.min.x + 100, .y = y, .time = @intCast(i) });
    try v.look(left, 7);
    try t.expectEqual(right.id, v.focus);
    const text = left.doc.body.items;
    try t.expectEqualStrings("alpha", text[left.dot.start..left.dot.end]);
    try t.expectEqualStrings("target\n", text[right.dot.start..right.dot.end]);

    v.activate(left.id);
    try v.key(0xf012);
    try v.look(left, 7);
    try t.expectEqual(left.id, v.focus);
    try t.expectEqualStrings("target\n", text[left.dot.start..left.dot.end]);
}

test "Acme column commands operate on selected text across columns without running file-only actions" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const left = try v.newWindow();
    try left.doc.body.appendSlice(a, "echo\n");
    left.dot = .{ .start = 0, .end = 4 };
    v.selection_owner = left.id;
    try v.split();
    const right = try v.current();
    try right.doc.body.appendSlice(a, "right");
    right.dot = .{ .start = 0, .end = 5 };
    try v.headerCommand(2, "Tab 7", null);
    try v.headerCommand(2, "Delete", null);
    try t.expect(right.tabstop == null and !right.deleted);
    try v.headerCommand(2, "Cut", null);
    try t.expectEqualStrings("\n", left.doc.body.items);
    try t.expectEqualStrings("right", right.doc.body.items);
    try v.headerCommand(2, "Paste", null);
    try t.expectEqualStrings("echo\n", left.doc.body.items);
    try v.headerCommand(2, "Zerox", null);
    const copy = try v.current();
    try t.expect(copy.doc == left.doc and copy.column == left.column);
}

test "Acme row and column tag editing preserves body and runs on B2 release" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try v.mouse(.{ .buttons = 1, .x = View.gutter + 2, .y = 2, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = View.gutter + 2, .y = 2, .time = 2 });
    try t.expectEqual(0, v.header.?);
    try v.key(2);
    for ([_]u32{ 'λ', ' ', 'N', 'e', 'w', 'c', 'o', 'l' }) |k| try v.key(k);
    try v.paint();
    try t.expectEqualStrings("λ Newcol", h.headers[0].contents(0));
    const x = View.gutter + try font.stringWidth("λ ") + 2;
    try v.mouse(.{ .buttons = 2, .x = x, .y = 2, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = 2, .time = 4 });
    try t.expectEqual(2, v.ncol);
    const cx = v.pane(1).min.x + View.gutter + 2;
    try v.mouse(.{ .buttons = 1, .x = cx, .y = v.top + 2, .time = 5 });
    try v.mouse(.{ .buttons = 0, .x = cx, .y = v.top + 2, .time = 6 });
    try t.expectEqual(2, v.header.?);
    try v.key(2);
    for ("echo pending") |c| try v.key(c);
    try v.key(2);
    try v.paint();
    try v.mouse(.{ .buttons = 2, .x = cx, .y = v.top + 2, .time = 7 });
    try v.mouse(.{ .buttons = 0, .x = cx, .y = v.top + 2, .time = 7 });
    try t.expectEqual(.none, v.prompt);
    try t.expectEqualStrings("NoCommandEnvironment", v.warning);
    try t.expectEqualStrings("echo pending", v.entry.items);
    try t.expectEqual(0, h.active_commands);
    try v.key(27);
    try t.expectEqualStrings("", w.doc.body.items);
    try t.expect(!w.doc.dirty);
    try t.expectEqualStrings(View.col_text, h.headers[1].contents(1));
    try v.deleteColumn(1);
    try t.expectEqual(1, v.ncol);
    try t.expectEqualStrings(View.col_text, h.headers[2].contents(2));
}

test "Acme Sort changes one column and its dump without remapping window IDs" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .ncol = 2 };
    defer v.target.deinit();
    const last = try h.create("λ");
    const other = try h.create("another");
    other.column = 1;
    const first = try h.create("a");
    const deleted = try h.create("deleted");
    deleted.deleted = true;
    const middle = try h.create("z");
    v.activate(middle.id);
    try v.execute(middle, "Sort");
    try v.paint();
    const stack = v.stack(0);
    try t.expectEqualSlices(*Window, &.{ first, middle, last }, stack.windows[0..stack.len]);
    try t.expectEqual(middle, stack.windows[stack.active]);
    try t.expectEqual(last, h.get(1).?);
    try t.expectEqual(other, h.order.items[1]);
    try t.expectEqual(first, h.get(3).?);
    try t.expect(h.get(4) == null);
    v.cycle();
    try t.expectEqual(last.id, v.focus);
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try v.writeDump(&buf.writer);
    var dump = try Dump.parse(buf.written());
    for ([_]*Window{ first, middle, last, other }) |expected| {
        const record = (try dump.next()).?;
        try t.expectEqualStrings(expected.tag.items, record.tag);
    }
    try t.expect(try dump.next() == null);
}

test "Acme Zerox keeps views independent while sharing edits, history and cleanliness" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    const original = try h.create("+source");
    try original.write(&h, .body, "αβ\nsecond\n");
    try original.control(&h, "clean");
    original.dot = .{ .start = 5, .end = 11 };
    const copy = try h.zerox(original);
    try t.expectEqual(original.dot, copy.dot);
    copy.dot = .{ .start = 0, .end = 2 };
    original.addr = original.dot;
    original.readers = 1;
    try copy.replace(&h, copy.dot, "xyz");
    try t.expectEqualStrings("xyzβ\nsecond\n", original.doc.body.items);
    try t.expectEqualStrings("second", original.doc.body.items[original.dot.start..original.dot.end]);
    // The shared selection follows the old text. The address stays
    // fixed at rune numbers 3 and 9 in the newly edited body.
    try t.expectEqual(Range{ .start = 3, .end = 10 }, original.address());
    try t.expectEqualStrings("KD0 1 0 0 \nKI0 3 0 3 xyz\n", original.events.items);
    try t.expect(original.doc.dirty);
    try original.history(&h, false);
    try t.expectEqualStrings("αβ\nsecond\n", copy.doc.body.items);
    try t.expect(!copy.doc.dirty);
    try copy.history(&h, true);
    try copy.write(&h, .tag, "Custom");
    try original.rename(a, "+other");
    try t.expectEqualStrings("+other", try copy.path());
    try t.expect(std.mem.endsWith(u8, copy.tag.items, "Custom"));
    try t.expect(!std.mem.endsWith(u8, original.tag.items, "Custom"));
    try original.control(&h, "del");
    try t.expectError(error.Dirty, copy.control(&h, "del"));
    try t.expectEqualStrings("xyzβ\nsecond\n", copy.doc.body.items);
    try copy.history(&h, false);
    try copy.control(&h, "del");
    const dir = try h.create("dir/");
    try t.expectError(error.IsDir, h.zerox(dir));
}

test "Acme ctl dump records a program without an open event file" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32) };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.write(&h, .body, "keep");
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .id = w.id, .kind = .ctl }, .mode = 1 };
    try s.control(&ctl, w, "dumpdir /tmp/λ one\n");
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try v.writeDump(&buf.writer);
    var state = try Dump.parse(buf.written());
    try t.expectEqualStrings("keep", (try state.next()).?.body.?);

    try s.control(&ctl, w, "dump app\ndump echo Ω\n");
    buf.clearRetainingCapacity();
    try v.writeDump(&buf.writer);
    state = try Dump.parse(buf.written());
    const program = (try state.next()).?.program.?;
    try t.expectEqualStrings("/tmp/λ one", program.dir);
    try t.expectEqualStrings("echo Ω", program.command);
    try t.expect(try state.next() == null);

    try s.control(&ctl, w, "dumpdir /tmp/one\r\ndump echo \xff\r\n");
    buf.clearRetainingCapacity();
    try v.writeDump(&buf.writer);
    try t.expect(std.mem.endsWith(u8, buf.written(), "\n/tmp/one\r\necho �\r\n"));
    state = try Dump.parse(buf.written());
    const updated = (try state.next()).?.program.?;
    try t.expectEqualStrings("/tmp/one\r", updated.dir);
    try t.expectEqualStrings("echo �\r", updated.command);
}

test "Acme Dump retains missing files and dirty Zerox peers while excluding external views" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(root);
    const file = try std.fs.path.join(a, &.{ root, "file" });
    defer a.free(file);
    const session = try std.fs.path.join(a, &.{ root, "session" });
    defer a.free(session);
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32) };
    defer v.target.deinit();
    try h.headers[0].init(a, "Dump Exit\nsecond line");
    try h.headers[1].init(a, "New\nsecond line");
    const client = try h.create("+client");
    try client.write(&h, .body, "external");
    const owner = try h.zerox(client);
    owner.readers = 1;
    try owner.control(&h, "dump restart");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "abcλ" });
    const first = try h.create(file);
    try first.getFile(&h);
    const peer = try h.zerox(first);
    try peer.write(&h, .body, "!");
    try first.control(&h, "clean");
    try t.expect(!first.doc.dirty and peer.dirty);
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try v.writeDump(&buf.writer);
    var state = try Dump.parse(buf.written());
    try t.expectEqualStrings("restart", (try state.next()).?.program.?.command);
    const stored = (try state.next()).?;
    try t.expectEqual(2, stored.id);
    try t.expectEqualStrings("abcλ!", stored.body.?);
    const link = (try state.next()).?;
    try t.expect(link.clone and link.id == stored.window_id);
    try t.expect(try state.next() == null);

    try t.expectError(error.Dirty, peer.getFile(&h));
    try peer.getFile(&h);
    try tmp.dir.deleteFile(t.io, "file");
    first.dot = .{ .start = 0, .end = 2 };
    peer.dot = .{ .start = 3, .end = 5 };
    try v.saveDump(session);
    // Closing the last column must not replace a usable session.
    v.ncol = 0;
    try v.saveDump(session);
    const data = try tmp.dir.readFileAlloc(t.io, "session", a, .unlimited);
    defer a.free(data);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "recreated" });
    var restored = Host{ .io = t.io, .a = a, .user = "test" };
    defer restored.deinit();
    try restored.load(data);
    try t.expectEqualStrings("Dump Exit", restored.headers[0].contents(0));
    try t.expectEqualStrings("New", restored.headers[1].contents(1));
    const left = restored.get(1).?;
    const right = restored.get(2).?;
    try t.expect(left.doc == right.doc and left.dirty and right.dirty);
    try t.expectEqualStrings("abcλ", left.doc.body.items);
    try t.expectEqual(first.dot, left.dot);
    try t.expectEqual(peer.dot, right.dot);
    try t.expectError(error.PathAlreadyExists, right.putFile(&restored));
    var bytes: [64]u8 = undefined;
    try t.expectEqualStrings("recreated", try tmp.dir.readFile(t.io, "file", &bytes));
}

test "Acme restores a Zerox as a second view of a single unsaved document" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32) };
    defer v.target.deinit();
    const w = try h.create("+name");
    try w.replace(&h, zero, "αβγ");
    w.dot = .{ .start = 0, .end = 2 };
    try v.execute(w, "Zerox");
    const peer = try v.current();
    peer.dot = .{ .start = 2, .end = 6 };
    try peer.write(&h, .tag, "Other");
    try v.paint();
    var buf = Io.Writer.Allocating.init(a);
    defer buf.deinit();
    try v.writeDump(&buf.writer);
    try t.expectEqual(1, std.mem.count(u8, buf.written(), "αβγ"));
    var restored = Host{ .io = t.io, .a = a, .user = "test" };
    defer restored.deinit();
    try restored.load(buf.written());
    const first = restored.get(1).?;
    const second = restored.get(2).?;
    try t.expectEqual(first.doc, second.doc);
    try t.expectEqual(w.dot, first.dot);
    try t.expectEqual(peer.dot, second.dot);
    try t.expectEqualStrings(peer.tag.items, second.tag.items);
    try second.replace(&restored, second.dot, "new");
    try t.expectEqualStrings("αnew", first.doc.body.items);
}

test "Acme Snarf redirects the next chord to the live source selection without changing seltext" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.rename(a, "lines");
    try w.doc.body.appendSlice(a, "Snarf Tab\nalpha beta\n");
    try w.write(&h, .tag, " TOKEN");
    const start = w.tag.items.len - 5;
    w.tag_dot = .{ .start = start, .end = start + 5 };
    v.selection_owner = w.id;
    v.selection_tag = true;
    w.dot = .{ .start = 10, .end = 15 };
    try w.write(&h, .event, "MX0 5\n");
    try v.replay();
    try t.expect(v.selection_tag);
    const first = View.Argument.capture(&v).?;
    const value = try first.resolve(&v);
    defer value.deinit(a);
    try t.expectEqualStrings("alpha", value.text);
    try t.expectEqualStrings("lines:#10,#15", value.location);
    try w.write(&h, .addr, "#16,#20");
    try w.control(&h, "dot=addr");
    try t.expectError(error.SelectionChanged, first.resolve(&v));
    const other = try v.newWindow();
    try other.doc.body.appendSlice(a, "Tab");
    other.readers = 1;
    try v.actionWithArg(other, 'X', .{ .start = 0, .end = 3 }, false, View.Argument.capture(&v));
    try t.expectEqualStrings("MX0 3 9 3 Tab\nMX0 0 0 4 beta\nMX0 0 0 13 lines:#16,#20\n", other.events.items);
    v.tag_anchor = start;
    v.selectTag(w.id, null, w.tag.items, start + 5, &w.tag_dot);
    try t.expect(View.Argument.capture(&v).?.tag);
}

test "Acme 9P Cut and Snarf distinguish the executing tag from the body" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "Snarf Paste Cut\nbody\n");
    try w.write(&h, .tag, " TOKEN Cut Snarf");
    const token = std.mem.find(u8, w.tag.items, "TOKEN").?;
    w.tag_dot = .{ .start = token, .end = token + 5 };
    v.selection_owner = w.id;
    v.selection_tag = true;
    try w.write(&h, .event, "MX0 5\n");
    try v.replay();
    try t.expectEqualStrings("TOKEN", try v.clip.read(a));
    w.dot = .{ .start = 16, .end = 20 };
    try w.write(&h, .event, "MX0 5\n");
    try v.replay();
    try t.expectEqualStrings("body", try v.clip.read(a));
    var buf: [80]u8 = undefined;
    const at = runes(w.tag.items[0 .. token + 6]);
    try w.write(&h, .event, try std.fmt.bufPrint(&buf, "Mx{d} {d}\n", .{ at, at + 3 }));
    try v.replay();
    try t.expectEqualStrings("TOKEN", try v.clip.read(a));
    try t.expectEqualStrings("body", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expect(std.mem.endsWith(u8, w.tag.items, "  Cut Snarf"));
    try t.expectEqual(Range{ .start = token, .end = token }, w.tag_dot);
    try w.write(&h, .event, "MX12 15\n");
    try v.replay();
    try t.expectEqualStrings("Snarf Paste Cut\n\n", w.doc.body.items);
}

test "Acme 9P Cut and Paste start recording Undo only after a body selection or edit mark" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    const prefix = "Snarf Paste Undo Redo Cut\n";
    try w.doc.body.appendSlice(a, prefix ++ "λx abc\n");
    try w.write(&h, .addr, "#26,#28");
    try w.control(&h, "dot=addr");
    try w.write(&h, .event, "MX0 5\n");
    try v.replay();
    try w.write(&h, .addr, "#29,#32");
    try w.control(&h, "dot=addr");
    try w.write(&h, .event, "MX6 11\nMX12 16\n");
    try v.replay();
    try t.expectEqualStrings(prefix ++ "λx λx\n", w.doc.body.items);
    try t.expectEqualStrings("λx", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.write(&h, .event, "MX22 25\nMX12 16\n");
    try v.replay();
    try t.expectEqualStrings(prefix ++ "λx \n", w.doc.body.items);
    try t.expectEqual(0, w.doc.revision);
    v.selection_owner = w.id;
    try w.write(&h, .event, "MX6 11\nMX12 16\n");
    try v.replay();
    try t.expectEqualStrings(prefix ++ "λx \n", w.doc.body.items);
    try t.expect(!w.dirty);
    try w.write(&h, .event, "MX17 21\n");
    try v.replay();
    try t.expectEqualStrings(prefix ++ "λx λx\n", w.doc.body.items);
}

test "Acme Send before any body selection publishes changes without creating Undo marks" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "Send Undo Redo\nλx\n");
    h.event_origin = 'M';
    w.readers = 1;
    for (0..2) |i| {
        try w.write(&h, .addr, "#15,#17");
        try w.control(&h, "dot=addr");
        try v.execute(w, "Send");
        try t.expect(w.dirty);
        try w.history(&h, false);
        try t.expectEqual("Send Undo Redo\nλx\n".len + (i + 1) * "λx\n".len, w.doc.body.items.len);
        try t.expectEqual(0, w.doc.revision);
    }
    try t.expectEqualStrings("MI18 20 0 2 λx\nMI20 21 0 1 \n\nMI21 23 0 2 λx\nMI23 24 0 1 \n\n", w.events.items);
    // Even an empty Edit starts the global sequence without a mouse click.
    try w.write(&h, .tag, " Edit");
    const end = runes(w.tag.items);
    var buf: [64]u8 = undefined;
    try w.write(&h, .event, try std.fmt.bufPrint(&buf, "Mx{d} {d}\n", .{ end - 4, end }));
    try v.replay();
    try v.execute(w, "Send");
    try w.history(&h, false);
    try t.expectEqualStrings("Send Undo Redo\nλx\nλx\nλx\n", w.doc.body.items);
    try t.expect(!w.dirty);
    try w.history(&h, true);
    try t.expectEqualStrings("Send Undo Redo\nλx\nλx\nλx\nλx\n", w.doc.body.items);
}

test "Acme Send publishes paste blocks and an added newline under one Undo mark" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    v.selection_owner = w.id;
    const pairs: [8200][2]u8 = @splat("λ".*);
    const text = std.mem.asBytes(&pairs);
    try w.doc.body.appendSlice(a, "Send Undo Redo\n" ++ text ++ "\n");
    const initial = w.doc.body.items.len;
    h.event_origin = 'M';
    w.readers = 1;
    w.dot = .{ .start = 15, .end = 15 + text.len };
    try v.execute(w, "Send");
    try t.expectEqualStrings("MI8216 16414 0 0 \nMI16414 16416 0 2 λλ\nMI16416 16417 0 1 \n\n", w.events.items);
    try t.expectEqualStrings(text ++ "\n", w.doc.body.items[initial..]);
    try t.expectEqual(w.doc.body.items.len, w.last_input);
    try t.expectEqual(Range{ .start = w.last_input, .end = w.last_input }, w.dot);
    try w.history(&h, false);
    try t.expectEqual(initial, w.doc.body.items.len);
    w.events.clearRetainingCapacity();
    w.dot = .{ .start = initial - "λλ\n".len, .end = initial };
    try v.execute(w, "Send");
    try t.expectEqualStrings("MI8216 8219 0 3 λλ\n\n", w.events.items);
}

test "Acme Tab, Indent, ID and Send act on the selected document and view" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "  λ");
    try v.selectedCommand(w, "Indent on");
    try v.key(10);
    try t.expectEqualStrings("  λ\n  ", w.doc.body.items);
    try v.selectedCommand(w, "Tab 8");
    const copy = try h.zerox(w);
    try v.selectedCommand(w, "Tab 3");
    try t.expectEqual(21, w.tabWidth(&h));
    try t.expectEqual(h.tabs[0], copy.tabWidth(&h));
    try v.selectedCommand(w, "Indent OFF");
    try t.expect(copy.indent == null and w.indent == null and !h.autoindent);
    w.dot = .{ .start = 2, .end = 4 };
    try v.execute(w, "Send");
    try t.expectEqualStrings("  λ\n  λ\n", w.doc.body.items);
    try t.expectEqualStrings("λ", try v.clip.read(a));
    try w.history(&h, false);
    try t.expectEqualStrings("  λ\n  ", w.doc.body.items);
    try v.execute(w, "ID");
    try v.execute(w, "Tab");
    try t.expectEqualStrings("Indent OFF\n/mnt/acme/1/\n: Tab 3\n", h.get(h.error_window.?).?.doc.body.items);
    try v.selectedCommand(w, "Edit ,s/λ/x/");
    try t.expectEqual(.none, v.prompt);
    try t.expectEqualStrings("  x\n  ", w.doc.body.items);
    try t.expectEqual(0, h.active_commands);
}

test "Acme builtin arguments follow exec.c precedence" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "one two three");
    w.dot = zero;
    try v.executeArgument(w, "Look two", .{ .text = "one", .location = "" });
    try t.expectEqualStrings("two", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.executeArgument(w, "Look two ", .{ .text = "one", .location = "" });
    try t.expectEqualStrings("two ", w.doc.body.items[w.dot.start..w.dot.end]);
    const sweep = "Look two  \n";
    try w.replace(&h, zero, sweep);
    w.dot = zero;
    try v.action(w, 'X', .{ .start = 0, .end = sweep.len }, false);
    try t.expectEqualStrings("two  \n", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.executeArgument(w, "Tab 3", .{ .text = "6", .location = "" });
    try t.expectEqual(6, w.tabstop.?);
    for ([_]Str{ "Tab 6extra", "Tab 010", "Tab 5 junk", "Tab 0x7" }, [_]u31{ 6, 8, 5, 7 }) |cmd, n| {
        try v.selectedCommand(w, cmd);
        try t.expectEqual(n, w.tabstop.?);
    }
    try v.selectedCommand(w, "Tab +7");
    try t.expectEqualStrings(": Tab 7\n", h.get(h.error_window.?).?.doc.body.items);
    try v.selectedCommand(w, "Indent on extra");
    try t.expect(w.indent.?);
    try v.headerCommand(0, "Indent off", null);
    try t.expect(w.indent.?);
    try v.headerCommand(0, "Indent ON extra", null);
    try t.expect(w.indent == null and h.autoindent);
    try v.executeArgument(w, "Indent on", .{ .text = "off", .location = "" });
    try t.expect(!w.indent.?);
    try v.executeArgument(w, "Incl ..", .{ .text = ".", .location = "" });
    try v.selectedCommand(w, "Incl");
    try t.expectEqualStrings(": Tab 7\nIndent ON\n. .. \n", h.get(h.error_window.?).?.doc.body.items);
}

test "Acme Incl resolves angle-bracket names most recent first and inherits search paths" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path, "source.c" });
    defer a.free(path);
    try tmp.dir.createDir(t.io, "include-a", .default_dir);
    try tmp.dir.createDir(t.io, "include-b", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "include-a/abc.h", .data = "first" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "include-b/abc.h", .data = "second" });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    const w = try h.create(path);
    try w.write(&h, .body, "#include <abc.h>\n");
    try v.selectedCommand(w, "Incl include-a include-b");
    try v.look(w, 11);
    const header = try v.current();
    try t.expectEqualStrings("second", header.doc.body.items);
    try t.expectEqual(2, header.includes.items.len);
    // An include lookup resolves the filename before applying its
    // address. Clicks stop at the regexp delimiter, explicit selections
    // extend to the closing bracket.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "abc.h", .data = "local" });
    const lines = "<abc.h:1.>\n<abc.h:/c/>\n<:2>\n";
    try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, lines);
    w.dot = zero;
    v.activate(w.id);
    try v.look(w, 3);
    try t.expectEqual(header.id, v.focus);
    try t.expectEqualStrings("second", header.doc.body.items[header.dot.start..header.dot.end]);
    const pos = std.mem.find(u8, lines, "abc.h:/").?;
    v.activate(w.id);
    try v.look(w, pos + 1);
    try t.expectEqualStrings("local", (try v.current()).doc.body.items);
    v.activate(w.id);
    w.dot = .{ .start = pos, .end = pos + "abc.h:/c/".len };
    try v.look(w, pos + 1);
    try t.expectEqual(header.id, v.focus);
    try t.expectEqualStrings("c", header.doc.body.items[header.dot.start..header.dot.end]);
    v.activate(w.id);
    try v.look(w, std.mem.find(u8, lines, ":2").? + 1);
    try t.expectEqual(w.id, v.focus);
    try t.expectEqualStrings("2", lines[w.dot.start..w.dot.end]);
    const copy = try h.zerox(header);
    try t.expectEqual(2, copy.includes.items.len);
    try t.expectEqualStrings(w.includes.items[1], copy.includes.items[1]);
    if (@import("builtin").os.tag != .windows) {
        var env = std.process.Environ.Map.init(a);
        defer env.deinit();
        try env.put("objtype", "test-arch");
        h.command_env = &env;
        h.root = "/test-plan9";
        const name = "acme-object-header.h";
        const system = "/usr/include/" ++ name;
        const arch = "/test-arch/include/" ++ name;
        const plan9 = "/test-plan9/include/" ++ name;
        _ = try h.create(plan9);
        _ = try h.create(arch);
        for ([_]Str{ arch, system }, 0..) |expected, i| {
            if (i == 1) _ = try h.create(system);
            const resolved = (try v.includePath(w, name)).?;
            defer a.free(resolved);
            try t.expectEqualStrings(expected, resolved);
        }
    }
}

test "Acme New opens multiple names relative to the original file and waits for Put" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const base = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path, "src" });
    defer a.free(base);
    try tmp.dir.createDir(t.io, "sub", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/one", .data = "first\n" });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .top = font.height + 1, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32) };
    defer v.target.deinit();
    const w = try h.create(base);
    try v.executeArgument(w, "New λ", .{ .text = "sub/one", .location = "" });
    try t.expectEqualStrings("first\n", h.get(2).?.doc.body.items);
    const fresh = try v.current();
    try t.expectEqual(3, fresh.id);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "λ", .{}));
    try fresh.replace(&h, zero, "second");
    try v.selectedCommand(w, "New λ");
    try t.expectEqual(fresh, try v.current());
    try t.expectEqual(4, h.windows.items.len);
    try t.expectEqual(4, h.error_window.?);
    try t.expect(std.mem.endsWith(u8, h.get(4).?.doc.body.items, "λ: No such file or directory\n"));
    try v.execute(fresh, "Put");
    var data: [32]u8 = undefined;
    try t.expectEqualStrings("second", try tmp.dir.readFile(t.io, "λ", &data));
}

test "Acme square clicks grow, pack to tags and fill one column" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const first = try v.newWindow();
    const middle = try v.newWindow();
    const last = try v.newWindow();
    const height = draw.Dy(v.slot(0, middle));
    const above = v.slot(0, first);
    for ([_]u32{ 1, 2, 4, 1 }, [_]*Window{ middle, middle, last, last }, 0..) |button, window, index| {
        const y = v.slot(0, window).min.y + 4;
        try v.mouse(.{ .buttons = button, .x = 4, .y = y, .time = 1 });
        try v.mouse(.{ .buttons = 0, .x = 5, .y = y + 1, .time = 2 });
        try v.paint();
        try t.expectEqual(window.id, v.focus);
        switch (index) {
            0 => {
                try t.expect(draw.Dy(v.slot(0, middle)) > height);
                // Repacking the untouched upper pane drops only the
                // fraction of a row left from equal initial shares.
                const rows = @divTrunc(draw.Dy(above) - v.top, font.height);
                try t.expectEqual(above.min.y, v.slot(0, first).min.y);
                try t.expectEqual(rows * font.height, draw.Dy(v.bodyArea(0, first)));
            },
            1 => {
                try t.expectEqual(v.font.height, draw.Dy(v.slot(0, first)));
                try t.expectEqual(v.font.height, draw.Dy(v.slot(0, last)));
            },
            2 => {
                try t.expectEqual(1, v.stack(0).len);
                try t.expectEqual(600 - v.bodyTop(0), draw.Dy(v.slot(0, last)));
            },
            else => try t.expectEqualSlices(*Window, &.{ last, middle, first }, v.stack(0).windows[0..3]),
        }
    }
}

test "Acme resize and font redraw commit typing but preserve the caret and Escape anchor" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var fixed = try Font.openAt(t.io, a, "src", h.fonts[1]);
    defer fixed.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &fixed, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    defer h.editor = null;
    const w = try h.create("one");
    try w.doc.body.appendNTimes(a, 'W', 600);
    w.dot = .{ .start = 101, .end = 101 };
    try v.typeKey('λ');
    try v.typeKey('y');
    try v.paint();
    try t.expect(v.hasTyping(w));
    const caret = w.dot;
    v.resize(try Image.init(a, draw.Rect(0, 0, 400, 320), draw.XRGB32));
    try v.paint();
    try t.expectEqual(caret, w.dot);
    try t.expect(!v.hasTyping(w));
    try v.typeKey('z');
    try v.typeKey(27);
    try t.expectEqualStrings("λyz", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    try t.expectEqualStrings("λyW", w.doc.body.items[101..105]);
    try t.expectEqual(caret, w.dot);

    var session = Session{ .h = &h };
    defer session.reset();
    var ctl = Fid{ .node = .{ .kind = .ctl, .id = w.id } };
    for ([_]Str{ "font fix\n", "font fix\n", "font var\n" }) |cmd| {
        try v.typeKey('i');
        const before = w.dot;
        try session.control(&ctl, w, cmd);
        try v.paint();
        try t.expectEqual(before, w.dot);
        try t.expect(!v.hasTyping(w));
        try v.typeKey('k');
        try v.typeKey(27);
        try t.expectEqualStrings("ik", w.doc.body.items[w.dot.start..w.dot.end]);
        try v.key(26);
        try t.expectEqual(before, w.dot);
    }
    try v.paint();
    try w.write(&h, .tag, " first\nsecond\nthird");
    try v.paint();
    try t.expectEqual(v.top, w.tag_height);
    try session.control(&ctl, w, "font fix\n");
    try v.paint();
    try t.expectEqual(3 * font.height + 1, w.tag_height);
    const dot = w.dot;
    const y = v.area(0, .file, w).min.y + font.height + 2;
    for ([_]u32{ 1, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = 370, .y = y, .time = 1 });
    try v.typeKey('X');
    try t.expect(std.mem.endsWith(u8, w.tag.items, "secondX\nthird"));
    try t.expectEqual(dot, w.dot);
}

test "Acme resizing scales narrow column edges independently of the split limit" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    v.ncol = 1;
    v.addColumn();
    v.dragColumn(1, 799);
    for ([_]i32{ 420, 320, 800 }, [_]i32{ 373, 284, 707 }) |width, x| {
        v.resize(try Image.init(a, draw.Rect(0, 0, width, 600), draw.XRGB32));
        try t.expectEqual(x, v.pane(1).min.x);
        try v.paint();
    }
    v.ncol = 1;
    for (0..3) |_| v.addColumn();
    for ([_]i32{ 500, 420, 800 }, [_][3]i32{
        .{ 300, 420, 468 },
        .{ 252, 353, 393 },
        .{ 478, 670, 746 },
    }) |width, starts| {
        v.resize(try Image.init(a, draw.Rect(0, 0, width, 600), draw.XRGB32));
        for (starts, 1..) |x, i| try t.expectEqual(x, v.pane(i).min.x);
        try v.paint();
    }
}

test "Acme resizing preserves complete rows and redistributes slack into the last pane" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const original = try h.create("one");
    for (0..100) |_| try original.doc.body.appendSlice(a, "line\n");
    v.initialLayout(false);
    try v.execute(original, "Zerox");
    const first = try v.current();
    try v.execute(original, "Zerox");
    const second = try v.current();
    for ([_]i32{ 1024, 700, 800 }, [_]i32{ 712, 360, 600 }, [_]i32{ 613, 419, 478 }, [_]i32{ 367, 187, 292 }, [_]i32{ 520, 250, 385 }) |w, height, x, y1, y2| {
        v.resize(try Image.init(a, draw.Rect(0, 0, w, height), draw.XRGB32));
        try t.expectEqual(x, v.pane(1).min.x);
        try t.expectEqual(y1, v.slot(0, first).min.y);
        try t.expectEqual(y2, v.slot(0, second).min.y);
        try t.expectEqual(height, v.slot(0, second).max.y);
        try t.expectEqual(0, @mod(draw.Dy(v.bodyArea(0, first)), font.height));
    }
}

test "Acme New, Zerox and opening a file split just one pane" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const original = try v.newWindow();
    for (0..50) |_| try original.doc.body.appendSlice(a, "a\n");
    try v.paint();
    try v.execute(original, "Zerox");
    const first = try v.current();
    try t.expectEqual(322, v.slot(0, first).min.y);
    try v.execute(original, "Zerox");
    const second = try v.current();
    try t.expectEqual(460, v.slot(0, second).min.y);
    _ = try v.openPathFrom("src/acmefs.zig", original, 0, false);
    try t.expectEqual(172, v.slot(0, try v.current()).min.y);
    try t.expectEqual(322, v.slot(0, first).min.y);
    try t.expectEqual(460, v.slot(0, second).min.y);
    try v.addBuffer();
    const empty = try v.current();
    try t.expectEqual(538, v.slot(0, empty).min.y);
    try v.addBuffer();
    try t.expectEqual(528, v.slot(0, try v.current()).min.y);
    try t.expectEqual(0, draw.Dy(v.bodyArea(0, empty)));
    try t.expectEqual(310, v.slot(0, first).min.y);
}

test "Acme keeps all twenty file tags visible when the column has room" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test", .columns = 1 };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    for (0..20) |_| _ = try h.create("file");
    v.initialLayout(false);
    try v.paint();
    try t.expectEqual(20, v.stack(0).len);
    var bottom: i32 = 0;
    for (h.order.items) |w| {
        const rect = v.slot(0, w);
        try t.expect(rect.min.y >= bottom);
        try t.expectEqual(0x8888cc, v.target.pixel(draw.Pt(1, rect.min.y)));
        try t.expectEqual(w, v.paneWindow(0, rect.min.y + 3));
        bottom = rect.min.y + font.height + 2;
    }
}

test "Acme crowded columns can grow a tag by taking the final line from a neighbour" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    const top = font.height + 1;
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 8 * top + 6), draw.XRGB32), .top = top };
    defer v.target.deinit();
    const panes = [_]*Window{ try v.newWindow(), try v.newWindow(), try v.newWindow(), try v.newWindow() };
    try v.paint();
    try t.expectEqual(4, v.stack(0).len);
    // Upstream colgrow: pack the first pane, click the second twice.
    // The first click leaves one line above, the second only its tag.
    for ([_]u32{ 2, 1, 1 }, [_]usize{ 0, 1, 1 }, [_]usize{ 1, 2, 1 }) |button, index, expected| {
        const y = v.slot(0, panes[index]).min.y + 5;
        for ([_]u32{ button, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = 5, .y = y, .time = 1 });
        try v.paint();
        var bodies: usize = 0;
        for (panes) |file| {
            const size = draw.Dy(v.bodyArea(0, file));
            if (size > 0) {
                try t.expect(size >= font.height);
                bodies += 1;
            }
        }
        try t.expectEqual(expected, bodies);
        try t.expect(draw.Dy(v.bodyArea(0, panes[index])) >= font.height);
    }
    try t.expectEqual(0, draw.Dy(v.bodyArea(0, panes[0])));
    try t.expectEqual(panes[1].id, v.focus);
    try panes[0].write(&h, .ctl, "show");
    try t.expect(try v.showRequested());
    try t.expect(draw.Dy(v.bodyArea(0, panes[0])) >= font.height);
}

test "Acme event text is included up to 256 runes" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    w.readers = 1;
    var bytes: [514]u8 = undefined;
    for (0..257) |i| @memcpy(bytes[i * 2 ..][0..2], "λ");
    try w.notify(&h, 'K', 'I', 0, 256, bytes[0..512]);
    try w.notify(&h, 'K', 'I', 0, 257, &bytes);
    var input = Io.Reader.fixed(w.events.items);
    const Event = @import("acme.zig").Event;
    try t.expectEqualStrings(bytes[0..512], (try Event.read(&input)).?.original.text.bytes());
    try t.expectEqualStrings("", (try Event.read(&input)).?.original.text.bytes());
    try t.expect(try Event.read(&input) == null);
}

test "Acme short sweeps crossing a character boundary collapse only below the click threshold" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.write(&h, .body, "word");
    w.readers = 1;
    const y = v.bodyArea(0, w).min.y + 2;
    const x = View.gutter + try font.stringWidth("w");
    for ([_]u32{ 2, 4 }) |button| {
        for ([_]u32{ 1, 2, 1 }, [_]i32{ 1, 1, 4 }) |dt, dx| {
            w.events.clearRetainingCapacity();
            try v.mouse(.{ .buttons = button, .x = x - 1, .y = y, .time = 100 });
            try v.mouse(.{ .buttons = button, .x = x, .y = y, .time = 101 });
            try v.mouse(.{ .buttons = 0, .x = x - 1 + dx, .y = y, .time = 100 + dt });
            var input = Io.Reader.fixed(w.events.items);
            const event = (try @import("acme.zig").Event.read(&input)).?;
            try t.expectEqualStrings(if (dt < 2 and dx < 4) "word" else "w", event.target().text.bytes());
        }
    }
}

test "Acme row and column drags scroll through hidden commands without a file" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 160, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    for ([_]Str{ View.row_text, View.col_text }, 0..) |commands, index| {
        const y: i32 = if (index == 0) 0 else v.headerHeight(0);
        const state = &h.headers[index];
        try v.mouse(.{ .buttons = 1, .x = 17, .y = y + 5, .time = 1 });
        try v.mouse(.{ .buttons = 1, .x = 17, .y = y + 16, .time = 2 });
        try t.expect(try v.repeatScroll(10));
        try t.expectEqual(16, state.origin);
        try v.paint();
        try t.expectEqual(16, state.origin);
        if (index == 1) try t.expect(try v.repeatScroll(110));
        try t.expect(!try v.repeatScroll(210));
        try t.expectEqual(Range{ .start = 0, .end = commands.len }, state.dot);
        for ([_]u32{ 3, 1, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = 17, .y = y + 16, .time = 3 });
        try t.expectEqualStrings(commands, try v.clip.read(a));
        try t.expectEqualStrings("", state.contents(index));
    }
    try t.expectEqual(0, h.windows.items.len);
}

test "Acme file tag drags scroll collapsed commands before a cut chord" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    const prefix = w.tag.items.len;
    try v.paint();
    try w.write(&h, .tag, "first\nsecond\nλast");
    w.tag_expanded = false;
    try v.paint();
    const x = v.text_gutter + try font.stringWidth(w.tag.items[0..prefix]) + 1;
    const rect = v.area(0, .file, w);
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y + 2, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.max.y + 2, .time = 2 });
    try t.expect(try v.repeatScroll(10));
    try t.expectEqualStrings("second\nλast", w.tag.items[w.tag_origin..]);
    try t.expect(!try v.repeatScroll(109));
    try t.expect(try v.repeatScroll(110));
    try t.expectEqualStrings("first\nsecond\nλast", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try v.mouse(.{ .buttons = 1, .x = v.text_gutter, .y = rect.min.y - 1, .time = 3 });
    try t.expect(try v.repeatScroll(111));
    try t.expectEqualStrings("first\n", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.max.y + 2, .time = 4 });
    try t.expect(try v.repeatScroll(112));
    for ([_]u32{ 3, 1, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = x, .y = rect.max.y + 2, .time = 5 });
    try t.expectEqualStrings("first\nsecond\nλast", try v.clip.read(a));
    try t.expectEqual(prefix, w.tag.items.len);
    try t.expect(v.selection_scroll == null);
    try t.expectEqualStrings("", w.doc.body.items);

    try w.write(&h, .tag, "alpha\nbeta\ngamma");
    try v.paint();
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y + 2, .time = 1000 });
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.max.y + 2, .time = 1001 });
    try t.expect(v.selection_scroll != null);
    try w.control(&h, "cleartag");
    try t.expect(!try v.repeatScroll(1002));
    try t.expect(v.selection_scroll == null);
}

test "Acme selection scroll wakes on motion over either end of the scrollbar" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    const line = "abλd\n";
    for (0..100) |_| try w.doc.body.appendSlice(a, line);
    const rect = v.bodyArea(0, w);
    const x = rect.min.x + try font.stringWidth("ab") + 1;
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y + 2, .time = 1 });
    const anchor = w.dot.start;
    for ([_]i32{ rect.max.y + 1, rect.min.y - 1 }, 0..) |y, direction| {
        for (0..3) |i| {
            const time: u32 = @intCast(10 + direction * 30 + i * 10);
            try v.mouse(.{ .buttons = 1, .x = @intCast(4 + i), .y = y, .time = time });
            try t.expect(try v.repeatScroll(time));
            try t.expectEqual((if (direction == 0) i + 1 else 2 - i) * line.len, w.origin);
            try t.expect(!try v.repeatScroll(time + 9));
            try t.expect(w.dot.start == anchor or w.dot.end == anchor);
        }
    }
    try v.mouse(.{ .buttons = 0, .x = 6, .y = rect.min.y - 1, .time = 80 });
    try t.expect(v.selection_scroll == null);
}

test "Acme upward drag follows the pointer column within one row above the frame" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    const line = "abλd\n";
    for (0..100) |_| try w.doc.body.appendSlice(a, line);
    w.origin = 5 * line.len;
    const rect = v.bodyArea(0, w);
    const x = rect.min.x + try font.stringWidth("ab") + 1;
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y + 2, .time = 1 });
    const anchor = w.dot.start;
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y - 1, .time = 2 });
    try t.expect(try v.repeatScroll(100));
    try t.expectEqual(4 * line.len, w.origin);
    try t.expectEqual(Range{ .start = w.origin + 2, .end = anchor }, w.dot);
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y - font.height, .time = 3 });
    try t.expect(try v.repeatScroll(200));
    try t.expectEqual(2 * line.len, w.origin);
    try t.expectEqual(Range{ .start = w.origin, .end = anchor }, w.dot);
    try v.mouse(.{ .buttons = 0, .x = x, .y = rect.min.y, .time = 4 });
    try t.expect(v.selection_scroll == null);

    // The anchor remains at EOF even after the final line scrolls off
    // the bottom. Reversing direction must follow the moving endpoint.
    w.origin = w.doc.body.items.len - line.len;
    try v.mouse(.{ .buttons = 1, .x = x, .y = rect.min.y + font.height + 2, .time = 1000 });
    try t.expectEqual(w.doc.body.items.len, w.dot.end);
    try v.mouse(.{ .buttons = 1, .x = x, .y = 0, .time = 1001 });
    for (0..10) |i| try t.expect(try v.repeatScroll(1000 + @as(i64, @intCast(i)) * 100));
    const before = w.origin;
    try v.mouse(.{ .buttons = 1, .x = x, .y = 305, .time = 2000 });
    try t.expect(try v.repeatScroll(2000));
    try t.expect(w.origin > before);
    try t.expectEqual(w.doc.body.items.len, w.dot.end);
    try v.mouse(.{ .buttons = 0, .x = x, .y = 305, .time = 2001 });
}

test "middle button sweeps command text and cancels on a right chord or a concurrent edit" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.write(&h, .body, "echo λ");
    try w.write(&h, .tag, "Tab 7");
    const x = View.gutter + 1;
    const y = 3 * v.top + 2;
    for (0..3) |index| {
        try v.mouse(.{ .buttons = 2, .x = x, .y = y, .time = 1 });
        try v.mouse(.{ .buttons = 2, .x = 200, .y = y, .time = 2 });
        try v.paint();
        try t.expectEqual(.none, v.prompt);
        if (index == 0) try v.mouse(.{ .buttons = 6, .x = 200, .y = y, .time = 3 });
        if (index == 2) try w.write(&h, .body, "!");
        try v.mouse(.{ .buttons = 0, .x = 200, .y = y, .time = 4 });
        if (index == 1) {
            try t.expectEqual(.none, v.prompt);
            try t.expectEqualStrings("NoCommandEnvironment", v.warning);
            try t.expectEqualStrings("echo λ", v.entry.items);
            try v.key(27);
        }
        try t.expectEqual(.none, v.prompt);
        try t.expectEqual(0, h.active_commands);
    }
    const tx = x + try font.stringWidth(w.tag.items[0 .. w.tag.items.len - "Tab 7".len]);
    try v.mouse(.{ .buttons = 2, .x = tx, .y = y - v.top, .time = 5 });
    try v.mouse(.{ .buttons = 2, .x = 700, .y = y - v.top, .time = 6 });
    try v.paint();
    try v.mouse(.{ .buttons = 0, .x = 700, .y = y - v.top, .time = 7 });
    try t.expectEqual(7, w.tabstop);
    try w.write(&h, .tag, " word");
    w.readers = 1;
    for ([_]u32{ 2, 4 }, [_]Str{ "Mx", "Ml" }) |button, event| {
        w.events.clearRetainingCapacity();
        try v.mouse(.{ .buttons = button, .x = 725, .y = y - v.top, .time = 8 });
        try v.mouse(.{ .buttons = 0, .x = 725, .y = y - v.top, .time = 9 });
        try t.expect(std.mem.startsWith(u8, w.events.items, event));
        try t.expect(std.mem.endsWith(u8, w.events.items, " 0 4 word\n"));
    }
}

test "Acme selects with B1 and other buttons already held on entry" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "Tab more");
    try w.rename(a, "Tab");
    w.readers = 1;
    v.addColumn();
    const border = v.pane(0).max.x;
    const x = v.text_gutter + 1;
    for ([_]i32{ 54, 38, 22, 5 }, [_]*Range{ &w.dot, &w.tag_dot, &h.headers[1].dot, &h.headers[0].dot }) |y, dot| {
        for ([_]u32{ 3, 5, 7 }) |mask| {
            for ([_]u32{ 1, mask & 6 }) |remaining| {
                try v.mouse(.{ .x = border, .y = 54, .buttons = 1, .time = 1 });
                try v.mouse(.{ .x = border, .y = 54, .buttons = mask, .time = 2 });
                try v.mouse(.{ .x = x, .y = y, .buttons = mask, .time = 10 });
                try t.expect(v.sweep == null and v.header_sweep == null);
                try v.mouse(.{ .x = x + 27, .y = y, .buttons = mask, .time = 20 });
                for ([_]u32{ remaining, remaining, 0 }, 0..) |buttons, i| {
                    try v.mouse(.{ .x = x + 45, .y = y, .buttons = buttons, .time = @intCast(30 + i) });
                    try t.expectEqual(Range{ .start = 0, .end = 3 }, dot.*);
                }
                try t.expectEqual(0, w.events.items.len);
            }
        }
    }
    // A change to B1+B2 after selecting with all three buttons cuts.
    for ([_]u32{ 7, 7, 3, 0 }, 0..) |buttons, i|
        try v.mouse(.{ .x = if (i == 0) x else x + 27, .y = 54, .buttons = buttons, .time = @intCast(1000 + i) });
    try t.expectEqualStrings(" more", w.doc.body.items);
    try t.expectEqualStrings("Tab", try v.clip.read(a));
}

test "Acme gives Execute priority when B2 and B3 enter text together from a border" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "Tab\n");
    try w.rename(a, "Tab");
    w.readers = 1;
    v.addColumn();
    const border = v.pane(0).max.x;
    const x = v.text_gutter + 1;
    for ([_]i32{ 54, 38, 22, 5 }, 0..) |y, i| {
        for ([_]u32{ 4, 2 }) |remaining| {
            const before = h.windows.items.len;
            for ([_]u32{ 2, 6 }) |buttons| try v.mouse(.{ .x = border, .y = 54, .buttons = buttons, .time = 1 });
            try t.expect(v.empty_press);
            try v.mouse(.{ .x = x, .y = y, .buttons = 6, .time = 10 });
            if (i < 2) try t.expect(!v.sweep.?.lookup) else try t.expect(!v.header_sweep.?.lookup);
            try v.mouse(.{ .x = x + 27, .y = y, .buttons = 6, .time = 20 });
            try v.mouse(.{ .x = x + 27, .y = y, .buttons = remaining, .time = 30 });
            try t.expectEqual(0, w.events.items.len);
            try t.expectEqual(before, h.windows.items.len);
            try v.mouse(.{ .x = x + 27, .y = y, .buttons = 0, .time = 40 });
            if (remaining == 4 or i >= 2) {
                try t.expectEqual(0, w.events.items.len);
            } else {
                try t.expectEqualStrings(if (i == 0) "MX0 3 1 3 Tab\n" else "Mx0 3 1 3 Tab\n", w.events.items);
                w.events.clearRetainingCapacity();
            }
            const created = i >= 2 and remaining == 2;
            try t.expectEqual(before + @as(usize, @intFromBool(created)), h.windows.items.len);
        }
    }
}

test "Acme cross-tag sweeps use the first chord and omit arguments until a B1 selection" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.rename(a, "one");
    try w.doc.body.appendSlice(a, "word\nline\n");
    try v.paint();
    const tag = v.area(0, .file, w);
    const x = tag.min.x + v.text_gutter;
    const body = tag.max.y + font.height + 2;
    w.readers = 1;
    for ([_]u32{ 2, 2, 2, 4, 4, 4, 2, 2 }, [_]u32{ 3, 3, 6, 5, 6, 5, 6, 3 }, 0..) |first, chord, i| {
        if (i == 7) {
            for ([_]u32{ 1, 0 }) |button| try v.mouse(.{ .x = x, .y = body - font.height, .buttons = button, .time = 1 });
        }
        try v.mouse(.{ .x = x, .y = tag.min.y + 1, .buttons = first, .time = 10 });
        try v.mouse(.{ .x = x + 80, .y = body, .buttons = first, .time = 20 });
        try v.mouse(.{ .x = x + 80, .y = body, .buttons = chord, .time = 30 });
        if (i >= 1 and i <= 4) try v.mouse(.{ .x = x, .y = 2, .buttons = 7, .time = 40 });
        try v.mouse(.{ .x = x, .y = 2, .buttons = chord ^ first, .time = 50 });
        try t.expectEqual(0, w.events.items.len);
        try v.mouse(.{ .x = x, .y = 2, .buttons = 0, .time = 60 });
        if (first == 4 or chord == 6) {
            try t.expectEqual(0, w.events.items.len);
        } else {
            var input = Io.Reader.fixed(w.events.items);
            const e = (try @import("acme.zig").Event.read(&input)).?;
            try t.expectEqualStrings(w.tag.items, e.target().text.bytes());
            try t.expectEqual(if (i == 7) @as(u8, 8) else 0, e.original.flag);
            if (i == 7) try t.expectEqualStrings("word", e.arg.bytes());
            w.events.clearRetainingCapacity();
        }
    }
}

test "Acme chord arguments allow 256 bytes and reject longer strings without partial events" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.rename(a, "lines");
    try w.doc.body.appendSlice(a, "Look\n");
    for (0..128) |_| try w.doc.body.appendSlice(a, "λ");
    try w.doc.body.append(a, 'a');
    w.readers = 1;
    v.selection_owner = w.id;
    const click = Range{ .start = 1, .end = 1 };
    w.dot = .{ .start = 5, .end = 5 + 256 };
    try v.actionWithArg(w, 'X', click, false, View.Argument.capture(&v));
    var input = Io.Reader.fixed(w.events.items);
    const event = (try @import("acme.zig").Event.read(&input)).?;
    try t.expectEqual(11, event.original.flag);
    try t.expectEqualStrings("Look", event.target().text.bytes());
    try t.expectEqualStrings(w.doc.body.items[5..261], event.arg.bytes());
    try t.expectEqualStrings("lines:#5,#133", event.loc.bytes());
    try t.expectEqual(0, input.bufferedLen());
    w.events.clearRetainingCapacity();
    w.dot.end += 1;
    try v.actionWithArg(w, 'X', click, false, View.Argument.capture(&v));
    try t.expectEqual(0, w.events.items.len);
    try t.expectEqual(1, w.delegated.items.len);
    try t.expectEqualStrings("argument string too long\n", h.get(h.error_window.?).?.doc.body.items);
}

test "middle-left Acme chord supplies a selection from another file and its rune address" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const src = try v.newWindow();
    try src.rename(a, "dir/ψ");
    try src.write(&h, .body, "λ's");
    try v.key(2);
    const dst = try v.newWindow();
    try dst.write(&h, .tag, "echo ");
    const x = View.gutter + try font.stringWidth(View.file_text) + 1;
    const y = v.slot(0, dst).min.y + 2;
    for (0..3) |index| {
        dst.readers = if (index == 0) 0 else 1;
        try v.mouse(.{ .buttons = 2, .x = x, .y = y, .time = 1 });
        try v.mouse(.{ .buttons = 3, .x = x, .y = y, .time = 2 });
        // textselect23 records the first button change, then drains
        // the remaining buttons without turning 2-1 into cancellation.
        if (index == 1) try v.mouse(.{ .buttons = 7, .x = x, .y = y, .time = 3 });
        if (index == 2) try src.write(&h, .body, "!");
        try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = 3 });
        try t.expectEqual(0, dst.events.items.len);
        try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 4 });
        if (index == 0) {
            try t.expectEqual(.none, v.prompt);
            try t.expectEqualStrings("NoCommandEnvironment", v.warning);
            try t.expectEqualStrings("echo 'λ''s'", v.entry.items);
            try t.expectEqual(0, h.active_commands);
            try v.key(27);
        } else if (index == 1) {
            var input = Io.Reader.fixed(dst.events.items);
            const event = (try @import("acme.zig").Event.read(&input)).?;
            try t.expectEqual(10, event.original.flag);
            try t.expectEqualStrings("echo", event.target().text.bytes());
            try t.expectEqualStrings("λ's", event.arg.bytes());
            try t.expectEqualStrings("dir/ψ:#0,#3", event.loc.bytes());
            try t.expectEqual(0, input.bufferedLen());
            dst.events.clearRetainingCapacity();
        } else {
            try t.expectEqualStrings("SelectionChanged", v.warning);
            try t.expectEqual(0, dst.events.items.len);
        }
    }
}

test "Acme right button sweeps a phrase, cancels on a chord and sends direct ML ranges" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    const phrase = "λ and ψ";
    try w.write(&h, .body, phrase ++ "\n" ++ phrase);
    const y = v.bodyArea(0, w).min.y + 2;
    for (0..3) |i| {
        if (i != 0) w.readers = 1;
        try v.mouse(.{ .buttons = 4, .x = 200, .y = y, .time = 1 });
        try v.mouse(.{ .buttons = 4, .x = 17, .y = y, .time = 2 });
        try v.paint();
        try t.expectEqual(0x006600, v.target.pixel(draw.Pt(17, y - 2)));
        if (i == 1) try v.mouse(.{ .buttons = 5, .x = 17, .y = y, .time = 3 });
        try v.mouse(.{ .buttons = 0, .x = 17, .y = y, .time = 4 });
        try t.expectEqual(phrase.len + 1, w.dot.start);
        try t.expectEqualStrings(phrase, w.doc.body.items[w.dot.start..w.dot.end]);
        try t.expectEqualStrings(if (i == 2) "ML0 7 0 7 " ++ phrase ++ "\n" else "", w.events.items);
    }
}

test "Acme Look checks each Windows filename component in UTF-16 units" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const pairs: [127][4]u8 = @splat("𐐷".*);
    const full = std.mem.asBytes(&pairs) ++ "λ";
    try std.testing.expect(!View.oversizedComponent("C:\\dir\\" ++ full ++ "/" ++ full));
    try std.testing.expect(View.oversizedComponent("C:/dir/" ++ full ++ "λ\\child"));
}

test "Acme Edit applies a selected CRLF command to the addressed Unicode line" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    defer v.entry.deinit(a);
    const script = "Edit 2s/a/A/\r\n";
    try w.doc.body.appendSlice(a, script ++ "λalpha\r\n");
    try v.selectedCommand(w, script);
    try t.expectEqualStrings(script ++ "λAlpha\r\n", w.doc.body.items);
}

test "Acme Edit counts the complete script in runes before processing commands" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    defer v.entry.deinit(a);
    const pairs: [4096][2]u8 = @splat("λ".*);
    const text = std.mem.asBytes(&pairs);
    const too_long = "Edit $a/" ++ text ++ "/";
    const limit = "Edit $a/" ++ text[2..] ++ "/";
    try w.doc.body.appendSlice(a, too_long ++ "\n" ++ limit);
    const initial = w.doc.body.items.len;
    try w.write(&h, .event, "MX0 4105\nMX4106 8210\n");
    try v.replay();
    try t.expectEqualStrings(text[2..], w.doc.body.items[initial..]);
    const padding: [4094]u8 = @splat(' ');
    try v.selectedCommand(w, "Edit $a/ok/" ++ padding);
    try t.expectEqualStrings(text[2..], w.doc.body.items[initial..]);
    try t.expectEqualStrings("string too long\nstring too long\n", h.get(h.error_window.?).?.doc.body.items);
}

test "Acme Look falls back from long names and counts the search limit in runes" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..2) |_| {
        for (0..2050) |_| try w.doc.body.appendSlice(a, "λ ");
        try w.doc.body.append(a, '\n');
    }
    const n = 2050 * "λ ".len;
    try v.action(w, 'L', .{ .start = 0, .end = n - 1 }, true);
    try t.expectEqual(Range{ .start = n + 1, .end = 2 * n }, w.dot);
    try t.expect(h.error_window == null);
    for ([_]u8{ 'L', 'R' }, [_]usize{ n, 0 }) |op, at| {
        try v.action(w, op, .{ .start = 0, .end = n }, true);
        try t.expectEqual(Range{ .start = at, .end = at }, w.dot);
    }
    try v.lookCommand(w, w.doc.body.items[0..n]);
    try t.expectEqual(zero, w.dot);
    try t.expectEqualStrings("string too long\nstring too long\nstring too long\n", h.get(h.error_window.?).?.doc.body.items);
}

test "Acme reverse Look starts bare numeric addresses at dot" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.rename(a, "lines");
    const body = "a\nb\nc\nd\nλ\nf\n:2 :#2,#9 :+1 :-1 :2,5 lines:2 :#2,$ :$ :0";
    try w.doc.body.appendSlice(a, body);
    for ([_]struct { u8, Str, Str }{
        .{ 'L', ":2", "b\n" },
        .{ 'R', ":2", "c\n" },
        .{ 'R', ":2,5", "c\nd\nλ\n" },
        .{ 'R', ":#2,#9", "d\nλ" },
        .{ 'R', ":+1", "f\n" },
        .{ 'R', ":-1", "d\n" },
        .{ 'R', "lines:2", "b\n" },
        .{ 'R', ":#2,$", ":0" },
    }) |case| {
        const op, const expr, const expected = case;
        w.dot = if (eq(expr, ":#2,$")) zero else .{ .start = 8, .end = 10 };
        const at = std.mem.find(u8, body, expr).?;
        const q0 = runes(body[0..at]);
        var buf: [64]u8 = undefined;
        try w.reply(&h, try std.fmt.bufPrint(&buf, "M{c}{d} {d}\n", .{ op, q0, q0 + runes(expr) }));
        try v.replay();
        try t.expectEqualStrings(expected, body[w.dot.start..w.dot.end]);
    }
    w.dot = .{ .start = 10, .end = 10 };
    try v.action(w, 'R', .{ .start = body.len - 2, .end = body.len }, true);
    try t.expectEqual(Range{ .start = 8, .end = 8 }, w.dot);
}

test "Shift plus right button finds previous Unicode text and replays MR and Mr events" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    const term = "λψ";
    const text = term ++ " one " ++ term ++ " two " ++ term;
    try w.write(&h, .body, text);
    try w.write(&h, .tag, term);
    const x = View.gutter + 1;
    const y = 3 * v.top + 2;
    try v.mouse(.{ .buttons = 4, .shift = true, .x = x, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 2 });
    try t.expectEqual(text.len - term.len, w.dot.start);
    w.readers = 1;
    for ([_]u8{ 'r', 'R' }, 0..) |op, i| {
        const tx = x + try font.stringWidth(if (i == 0) View.file_text else term ++ " one ");
        const ty = if (i == 0) y - v.top else y;
        try v.mouse(.{ .buttons = 4, .shift = true, .x = tx, .y = ty, .time = 3 });
        try v.mouse(.{ .buttons = 0, .x = tx, .y = ty, .time = 4 });
        var input = Io.Reader.fixed(w.events.items);
        const event = (try @import("acme.zig").Event.read(&input)).?;
        try t.expectEqual(op, event.original.op);
        try t.expectEqualStrings(term, event.target().text.bytes());
        var buf: [64]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try event.reply(&out);
        try w.reply(&h, out.buffered());
        w.events.clearRetainingCapacity();
        try v.replay();
        try t.expectEqual(if (i == 0) @as(usize, (term ++ " one ").len) else 0, w.dot.start);
        try t.expectEqual(0, w.events.items.len);
    }
}

test "Acme QIDs and editout permissions match the idle file service" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var s = Session{ .h = &h };
    defer s.reset();
    const w = try h.create("");
    const dir = Node{ .kind = .dir, .id = w.id };
    try t.expectEqual(0x100, dir.qid().path);
    try t.expectEqualStrings(".", dir.stat(&h).name);
    try t.expectEqual(0x80000000 | 0o500, dir.stat(&h).mode);
    const windows = Listing{ .h = &h, .node = .{} };
    const one = windows.generate(roots.len).?;
    try t.expectEqualStrings("1", one.name);
    try t.expectEqual(0x80000000 | 0o700, one.mode);
    h.native_user = "local";
    for ([_]Str{ "test", "local", "unrelated" }, 10..) |user, fid| {
        const attach = try s.dispatch(&.{ .kind = .Tattach, .fid = @intCast(fid), .uname = user }, h.io);
        if (eq(user, "unrelated")) {
            try t.expectEqualStrings("permission denied", attach.ename);
            try t.expect(!s.fids.contains(@intCast(fid)));
        } else try t.expectEqual(.Rattach, attach.kind);
    }
    for ([_]Kind{ .body, .tag }, [_]u64{ 0x10b, 0x113 }) |kind, path| {
        const stat = (Node{ .kind = kind, .id = w.id }).stat(&h);
        try t.expectEqual(path, stat.qid.path);
        try t.expectEqual(0x40, stat.qid.kind);
        try t.expectEqual(0x40000000 | 0o600, stat.mode);
        try t.expectEqualStrings(h.user, stat.muid);
    }
    const root = (try s.step(.{}, "editout")).?;
    const local = (try s.step(dir, "editout")).?;
    try t.expectEqual(5, root.qid().path);
    try t.expectEqual(0x10e, local.qid().path);
    try s.fids.put(h.a, 1, .{ .node = root });
    try s.fids.put(h.a, 2, .{ .node = root });
    try s.fids.put(h.a, 3, .{ .node = local });
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io)).kind);
    try t.expectEqual(.Rerror, (try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 1 }, h.io)).kind);
    try t.expectEqual(.Rerror, (try s.dispatch(&.{ .kind = .Topen, .fid = 3, .mode = 1 }, h.io)).kind);
    try t.expectEqual(.Rerror, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "inactive" }, h.io)).kind);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 1 }, h.io)).kind);
    s.reset();
    try t.expect(!h.editout_busy);
}

test "Acme row and column tags start at the end and scroll within one line" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try v.paint();
    const top = v.headerHeight(0);
    for ([_]usize{ 0, 1 }) |index| {
        const header = &h.headers[index];
        const initial = header.contents(index).len;
        try t.expectEqual(initial, header.dot.start);
        try t.expectEqual(initial, header.dot.end);
        const y = if (index == 0) 4 else top + 4;
        for ([_]u32{ 1, 0 }) |button| try v.mouse(.{ .buttons = button, .x = 500, .y = y, .time = 1 });
        for (0..140) |_| try v.key('x');
        try v.paint();
        try t.expectEqual(initial + 140, header.contents(index).len);
        try t.expect(header.origin > 0);
        try t.expectEqual(2 * top, v.slot(0, w).min.y);
        try v.key(1);
        try v.paint();
        try t.expectEqual(0, header.origin);
    }
    try t.expect(!w.doc.dirty);
}

test "Acme tag Undo and Redo show the body edit and refresh the menu without losing tag focus" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 480, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    h.editor = &v;
    try w.rename(a, "one");
    for (0..100) |_| try w.doc.body.appendSlice(a, "line\n");
    const end = w.doc.body.items.len;
    try w.replace(&h, .{ .start = end, .end = end }, "λ");
    try v.paint();
    try t.expectEqualStrings("one Del Snarf Undo Put | Look ", w.tag.items);
    w.origin = 0;
    v.tagging = true;
    v.cursor = w.tag.items.len;
    w.tag_dot = .{ .start = v.cursor, .end = v.cursor };
    try v.typeKey(0xf100 + 'z');
    try v.paint();
    try t.expect(v.tagging and w.origin > 0 and w.frame_end >= end);
    try t.expectEqualStrings("one Del Snarf Redo | Look ", w.tag.items);
    try t.expectEqual(w.tag.items.len, v.cursor);
    w.origin = 0;
    try v.typeKey(0xf100 + 'Z');
    try v.paint();
    try t.expect(v.tagging and w.origin > 0 and w.frame_end >= w.dot.end);
    try t.expectEqualStrings("λ", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqualStrings("one Del Snarf Undo Put | Look ", w.tag.items);
    try t.expectEqual(w.tag.items.len, v.cursor);

    // A second Redo has no sequence and must not scroll to dot.
    w.origin = 0;
    v.tagging = false;
    try v.typeKey(0xf100 + 'Z');
    try t.expectEqual(0, w.origin);
}

test "Acme tag End follows keyboard paste, cut and Escape without moving dot" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 480, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    const end = w.tag.items.len;
    v.tagging = true;
    v.cursor = end;
    try v.clip.write(a, "first\nsecond\nλast");
    try v.typeKey(0xf100 + 'v');
    const pasted = w.tag_dot;
    try t.expectEqualStrings("first\nsecond\nλast", w.tag.items[pasted.start..pasted.end]);
    try v.typeKey(0xf00e);
    try v.paint();
    try v.typeKey(0xf018);
    try t.expectEqualStrings("λast", w.tag.items[w.tag_origin..]);
    try t.expectEqual(pasted, w.tag_dot);

    w.tag_origin = 0;
    w.tag_last_input = 0;
    w.tag_dot = .{ .start = end + "first\nsecond".len, .end = pasted.end };
    v.cursor = w.tag_dot.end;
    try v.typeKey(0xf100 + 'x');
    try v.typeKey(0xf018);
    try t.expectEqualStrings("second", w.tag.items[w.tag_origin..]);
    try t.expectEqualStrings("\nλast", try v.clip.read(a));

    w.tag_origin = 0;
    w.tag_last_input = 0;
    try v.typeKey(27);
    try v.typeKey(0xf018);
    try t.expectEqualStrings("second", w.tag.items[w.tag_origin..]);
    try t.expectEqual(0, w.last_input);
}

test "Acme file tag paging keeps selections and maps clicks to the visible lines" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 480, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try v.paint();
    try w.write(&h, .tag, "A\nB\nC\nD\nE\nF");
    try v.paint();
    try t.expectEqual(v.top, w.tag_height);
    v.tagging = true;
    v.cursor = w.tag.items.len;
    try v.key(0x80);
    try v.paint();
    try t.expectEqual(6 * font.height + 1, w.tag_height);
    const y = v.area(0, .file, w).min.y + 3;
    const x = v.area(0, .file, w).max.x - 5;
    const end = w.tag_dot;
    try v.key(0xf013);
    try v.paint();
    try t.expectEqualStrings("E\nF", w.tag.items[w.tag_origin..]);
    try t.expectEqual(end, w.tag_dot);
    for ([_]u32{ 1, 0 }) |b| try v.mouse(.{ .buttons = b, .x = v.text_gutter, .y = y, .time = 1 });
    try t.expectEqual(w.tag_origin, w.tag_dot.start);
    for ([_]u32{ 8, 23, 21 }) |k| try v.typeKey(k);
    try t.expect(std.mem.endsWith(u8, w.tag.items, "D\nE\nF"));
    for ([_]u32{ 1, 0 }) |b| try v.mouse(.{ .buttons = b, .x = x, .y = y, .time = 1 });
    try v.typeKey('λ');
    try v.paint();
    try t.expectEqualStrings("Eλ\nF", w.tag.items[w.tag_origin..]);
    try v.key(0xf00f);
    try v.paint();
    try t.expectEqualStrings("D\nEλ\nF", w.tag.items[w.tag_origin..]);
    try v.key(0xf013);
    try v.paint();
    try t.expectEqualStrings("F", w.tag.items[w.tag_origin..]);
    try v.key(0xf00d);
    try v.paint();
    try t.expectEqualStrings("Eλ\nF", w.tag.items[w.tag_origin..]);
    try v.key(0xf00f);
    try v.paint();
    try v.key(0xf00e);
    try v.paint();
    try v.key(0xf018);
    try t.expectEqualStrings("Eλ\nF", w.tag.items[w.tag_origin..]);
    try t.expectEqual(0, w.origin);
    try t.expectEqual(zero, w.dot);
    try w.write(&h, .ctl, "cleartag\n");
    try t.expect(w.tag_origin <= w.tag.items.len);
    try v.paint();
}

test "Acme file tags wrap commands and selections above an independently editable body" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 480, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    const space = try font.stringWidth(" ");
    const width = 480 - View.gutter - try font.stringWidth(View.file_text);
    const n: usize = @intCast(@divTrunc(width, space));
    const blank: [480]u8 = @splat(32);
    try w.tag.appendSlice(a, blank[0..n]);
    try w.tag.appendSlice(a, " Font λ");
    try v.paint();
    try t.expectEqual(3 * v.top + 2 + font.height, v.bodyArea(0, w).min.y);
    const x = View.gutter + space + 1;
    const y = 2 * v.top + font.height + 2;
    try v.mouse(.{ .buttons = 2, .x = x, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 2 });
    try t.expect(w.fixed);
    try v.mouse(.{ .buttons = 1, .x = View.gutter + try font.stringWidth(View.file_text), .y = y - font.height, .time = 3 });
    try v.mouse(.{ .buttons = 1, .x = 475, .y = y, .time = 4 });
    try v.mouse(.{ .buttons = 0, .x = 475, .y = y, .time = 5 });
    try v.key(8);
    try v.paint();
    try t.expectEqualStrings(View.file_text[0 .. View.file_text.len - 1], w.tag.items);
    try t.expectEqual(3 * v.top + 2, v.bodyArea(0, w).min.y);
    try t.expect(!w.doc.dirty);
}

test "addressed Acme filters scope editout to one window and one command" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var s = Session{ .h = &h };
    defer s.reset();
    const w = try h.create("");
    try w.doc.body.appendSlice(h.a, "one\nλ\ntail");
    var arena = std.heap.ArenaAllocator.init(h.a);
    defer arena.deinit();
    const parse = @import("sam.zig").editorIO;
    var pattern: Str = "";
    const filter = (try parse(arena.allocator(), h.a, w.doc.body.items, zero, "2 |cat", &pattern)).?;
    try t.expectEqualStrings("λ\n", w.doc.body.items[filter.where.start..filter.where.end]);
    try t.expectEqualStrings("|cat", filter.command);
    try t.expectEqual(null, try parse(arena.allocator(), h.a, w.doc.body.items, zero, ",s/o/|/", &pattern));
    try t.expectEqual(null, try parse(arena.allocator(), h.a, w.doc.body.items, zero, ",x/o/|cat", &pattern));
    try w.beginFilter();
    try t.expectError(error.FilterInProgress, w.beginFilter());
    const other = try h.create("");
    for (1..4) |fid| try s.fids.put(h.a, @intCast(fid), .{ .node = .{ .kind = .editout, .id = if (fid == 3) other.id else w.id } });
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io)).kind);
    for ([_]u32{ 2, 3 }) |fid| try t.expectEqual(.Rerror, (try s.dispatch(&.{ .kind = .Topen, .fid = fid, .mode = 1 }, h.io)).kind);
    for ([_]Str{ "\xce", "\xb4" }) |part| try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = part }, h.io)).kind);
    try t.expectEqualStrings("one\nλ\ntail", w.doc.body.items);
    var job = Command{ .host = &h, .id = w.id, .where = filter.where, .generation = w.doc.generation, .replace = true, .is_filter = true };
    defer job.arena.deinit();
    try job.publish(.{ .out = "!\n", .success = true });
    try t.expectEqualStrings("one\nδ!\ntail", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("one\nλ\ntail", w.doc.body.items);
    try w.beginFilter();
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 2, .mode = 1 }, h.io)).kind);
    try t.expectEqual(.Rerror, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "late" }, h.io)).kind);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try t.expect(w.edit_busy);
    try t.expectEqual(0, w.edit_output.?.items.len);
}

test "Acme displays tag and body carets at the same time through focus changes" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try v.newWindow();
    try v.key(' ');
    const y = 2 * v.top;
    const bx = View.gutter + try font.stringWidth(" ");
    try v.paint();
    const tx = View.gutter + try font.stringWidth(w.tag.items);
    try t.expectEqual(0, v.target.pixel(draw.Pt(tx, y + 5)));
    try t.expectEqual(0, v.target.pixel(draw.Pt(bx, y + v.top + 5)));
    try v.mouse(.{ .buttons = 1, .x = tx + 5, .y = y + 4, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = tx + 5, .y = y + 4, .time = 2 });
    try v.key(' ');
    try v.paint();
    const tx2 = View.gutter + try font.stringWidth(w.tag.items);
    try t.expectEqual(0, v.target.pixel(draw.Pt(tx2, y + 5)));
    try t.expectEqual(0, v.target.pixel(draw.Pt(bx, y + v.top + 5)));
    try v.mouse(.{ .buttons = 0, .x = bx, .y = v.bodyArea(0, w).min.y + 4, .time = 3 });
    try v.typeKey(27);
    try v.paint();
    try t.expectEqual(0, v.target.pixel(draw.Pt(tx2, y + 5)));
    try t.expectEqual(0, v.target.pixel(draw.Pt(bx, y + v.top + 5)));
}

test "Acme edits the full path and generated file menu directly with independent body selection" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try h.create("my λ file");
    try w.doc.body.appendSlice(a, "body");
    w.dot = .{ .start = 1, .end = 3 };
    const copy = try h.zerox(w);
    try v.paint();
    const y = 2 * v.top + 2;
    const x = View.gutter + try font.stringWidth("my λ file D") + 1;
    try v.mouse(.{ .buttons = 1, .x = x, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = y, .time = 2 });
    try v.key('x');
    try t.expectEqualStrings("my λ file Del Snarf | Look ", w.tag.items);
    try t.expect(!w.doc.dirty);
    try v.mouse(.{ .buttons = 1, .x = View.gutter, .y = y, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = View.gutter, .y = y, .time = 4 });
    try v.key('δ');
    try t.expectEqual(.none, v.prompt);
    try t.expectEqualStrings("δmy λ file", try copy.path());
    try t.expectEqualStrings("δmy λ file", try w.path());
    try t.expectEqualStrings("od", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expect(w.doc.dirty);
    try v.key('β');
    try v.key(27);
    try t.expectEqualStrings("δβ", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try v.mouse(.{ .buttons = 0, .x = 50, .y = y + v.top, .time = 5 });
    try v.typeKey(0xf100 + 'z');
    try t.expectEqualStrings("my λ file", try copy.path());
    try t.expect(!w.doc.dirty);
    try v.key(25);
    try t.expectEqualStrings("δβmy λ file", try w.path());
    try t.expectEqualStrings("od", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme shows Undo Redo Put and dirty square independently of one-shot warnings" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try h.create("δ");
    try v.paint();
    try t.expectEqualStrings("δ Del Snarf | Look ", w.tag.items);
    const square = draw.Pt(5, 2 * v.top + 5);
    try t.expectEqual(0xeaffff, v.target.pixel(square));
    try v.key('a');
    try v.paint();
    try t.expectEqualStrings("δ Del Snarf Undo Put | Look ", w.tag.items);
    try t.expectEqual(0x000099, v.target.pixel(square));
    try v.execute(w, "Del");
    try v.paint();
    try t.expectEqualStrings("", v.warning);
    try t.expectEqualStrings("δ modified\n", h.get(h.error_window.?).?.doc.body.items);
    try t.expectEqual(0x000099, v.target.pixel(square));
    try v.key(26);
    try v.paint();
    try t.expectEqualStrings("δ Del Snarf Redo | Look ", w.tag.items);
    try t.expectEqual(0xeaffff, v.target.pixel(square));
    try v.key(25);
    try v.execute(w, "Del");
    try t.expect(!w.deleted);
    try v.execute(w, "Del");
    try t.expect(w.deleted);
    const scratch = try h.create("x/guide");
    try scratch.write(&h, .body, "free");
    try t.expect(!scratch.modified() and try scratch.canDiscard(&h));
}

test "Acme renames preserve disk identity on undo and invalidate older selection streams" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "first", .data = "before" });
    const name = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "first" });
    defer a.free(name);
    const w = try h.create(name);
    try w.getFile(&h);
    try w.changeTag(&h, 0, 0, "", 'K');
    try t.expect(!w.doc.dirty and w.doc.revision == 0);
    try w.changeTag(&h, 0, 0, "x", 'K');
    try w.history(&h, false);
    try t.expectEqualStrings(name, try w.path());
    try w.putFile(&h);
    var f = Fid{ .node = .{ .kind = .wrsel, .id = w.id } };
    try f.openSelection(&h, w);
    try f.writeSelection(&h, w, "new");
    try w.control(&h, "name other");
    try t.expectError(error.SelectionChanged, f.writeSelection(&h, w, "later"));
    try w.history(&h, false);
    try t.expectEqualStrings(name, try w.path());
    try t.expectEqualStrings("newbefore", w.doc.body.items);
}

test "Acme root editout collects UTF-8 names until command and 9P writer finish" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var s = Session{ .h = &h };
    defer s.reset();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "λ", .data = "hello" });
    const name = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    const w = try h.create(name);
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    try h.beginCollection(w, 'B');
    try t.expectError(error.FilterInProgress, h.beginCollection(w, 'D'));
    try s.fids.put(a, 1, .{ .node = .{ .kind = .editout } });
    try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 1 }, h.io)).kind);
    for ([_]Str{ "\xce", "\xbb\n" }) |bytes| try t.expectEqual(.Rwrite, (try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = bytes }, h.io)).kind);
    var job = Command{ .host = &h, .id = w.id, .collecting = true };
    defer job.arena.deinit();
    try job.publish(.{ .out = "new", .success = true });
    try v.finishCollection();
    try t.expectEqual(1, h.windows.items.len);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try v.finishCollection();
    try t.expect(h.collection == null);
    try t.expectEqual(3, h.windows.items.len);
    try t.expectEqualStrings("hello", h.get(2).?.doc.body.items);
    try t.expectEqualStrings("new", std.fs.path.basename(try h.get(3).?.path()));
    try h.beginCollection(w, 'D');
    try job.publish(.{ .out = "λ new", .success = false });
    try v.finishCollection();
    try t.expect(h.get(2) != null and h.get(3) != null);
    try h.beginCollection(w, 'D');
    try job.publish(.{ .out = "λ new", .success = true });
    try v.finishCollection();
    try t.expect(h.get(2) == null and h.get(3) == null);
    try t.expectEqual(w, try v.current());
}

test "Acme Edit b and B select the current Zerox view and keep the source directory" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const name = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    try tmp.dir.createDir(t.io, "sub", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/file", .data = "first" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other", .data = "second" });
    const source = try h.create(name);
    try v.submitLocal(source, .edit, "B sub/file other");
    const file = h.get(2).?;
    try t.expectEqualStrings("second", (try v.current()).doc.body.items);
    const peer = try h.zerox(file);
    peer.dot = .{ .start = 1, .end = 4 };
    const command = try std.mem.concat(a, u8, &.{ "b ", try file.path() });
    defer a.free(command);
    try v.submitLocal(source, .edit, command);
    try t.expectEqual(peer, try v.current());
    try v.submitLocal(source, .edit, "B sub/file");
    try t.expectEqual(peer.id, v.selection_owner.?);
    try t.expectEqual(peer, try v.current());
    try t.expectEqual(Range{ .start = 1, .end = 4 }, peer.dot);
    try v.submitLocal(source, .edit, "b sub/file");
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "Edit: no such file\"sub/file\"\n"));
    const sequence = try std.mem.concat(a, u8, &.{ command, "\ne ../other" });
    defer a.free(sequence);
    try v.submitLocal(source, .edit, sequence);
    try t.expectEqualStrings("second", peer.doc.body.items);
    try t.expectEqualStrings("", source.doc.body.items);
    try peer.history(&h, false);
    try t.expectEqualStrings("first", peer.doc.body.items);
    try peer.control(&h, "del");
    try v.submitLocal(source, .edit, command);
    try t.expectEqual(file, try v.current());
}

test "Acme Edit e adjusts each selection and only selects inserted text at the old end" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "first" });
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    const w = try h.create(path);
    try w.getFile(&h);
    const peer = try h.zerox(w);
    w.dot = .{ .start = 1, .end = 3 };
    peer.dot = .{ .start = 5, .end = 5 };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "λ" });
    try v.submitLocal(w, .edit, "e");
    try t.expectEqual(zero, w.dot);
    try t.expectEqual(zero, peer.dot);
    peer.dot = .{ .start = 2, .end = 2 };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "other" });
    try v.submitLocal(peer, .edit, "e");
    try t.expectEqual(Range{ .start = 0, .end = 5 }, peer.dot);
    try t.expectEqual(zero, w.dot);
    try w.history(&h, false);
    try t.expectEqualStrings("λ", peer.doc.body.items);
}

test "Acme Edit grouped f stages relative names with text and undoes both across views" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("sub/old");
    const peer = try h.zerox(w);
    try w.doc.body.appendSlice(h.a, "abc\n");
    try v.editCommand(w, ",{f nested/tmp\nf new\n1=#\ns/a/λ/\n}");
    try t.expectEqualStrings("sub/nested/new", try peer.path());
    try t.expectEqualStrings("λbc\n", w.doc.body.items);
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("'+. sub/nested/tmp\n'+. sub/nested/new\nsub/nested/new:#0,#4\n", log.doc.body.items);
    try peer.history(&h, false);
    try t.expectEqualStrings("sub/old", try w.path());
    try t.expectEqualStrings("abc\n", w.doc.body.items);
    try t.expect(!w.doc.dirty);
    try w.history(&h, true);
    try t.expectEqualStrings("sub/nested/new", try w.path());
    try t.expectEqualStrings("λbc\n", w.doc.body.items);
    try v.editCommand(w, "{f ignored\nf invalid name\n}");
    try t.expectEqualStrings("sub/nested/new", try w.path());
}

test "Acme Edit grouped f resolves reads at the new tag and blocks pending writes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "sub", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old", .data = "old\nbody\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "wrong\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/input", .data = "λ\n" });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "old" });
    defer t.allocator.free(path);
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create(path);
    try w.getFile(&h);
    try v.editCommand(w, "{f sub/new\n1r input\n}");
    try t.expectEqualStrings("new", std.fs.path.basename(try w.path()));
    try t.expectEqualStrings("λ\nbody\n", w.doc.body.items);
    try t.expect(w.doc.dirty);
    try w.history(&h, false);
    try t.expectEqualStrings(path, try w.path());
    try t.expectEqualStrings("old\nbody\n", w.doc.body.items);
    try v.editCommand(w, ",{f sub/input\nr\n}");
    try t.expectEqualStrings("λ\n", w.doc.body.items);
    try t.expect(!w.doc.dirty);
    try w.history(&h, false);
    try t.expectError(error.FileNotFound, v.editCommand(w, ",{f sub/missing\nr\n}"));
    try t.expectEqualStrings(path, try w.path());
    try t.expectEqualStrings("old\nbody\n", w.doc.body.items);
    try t.expectError(error.MixedCommands, v.editCommand(w, "{1r input\nf sub/new\n}"));
    try v.editCommand(w, ",{f sub/new\nx r input\n}");
    try t.expectEqualStrings("λ\nλ\n", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings(path, try w.path());
    try t.expectEqualStrings("old\nbody\n", w.doc.body.items);
    for ([_]Str{ "{f sub/new\nw\n}", "{f sub/new\nw input\n}" }) |script| {
        try v.editCommand(w, script);
        try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "Edit: can't write file with pending modifications\n"));
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "sub/new", .{}));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("λ\n", try tmp.dir.readFile(t.io, "sub/input", &buf));
    try t.expectEqualStrings("old\nbody\n", try tmp.dir.readFile(t.io, "old", &buf));
}

test "Acme Edit failed grouped reads retain prior reports and roll back tag and text" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "old", .data = "first\nlast\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "input", .data = "new\n" });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "old" });
    defer t.allocator.free(path);
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(h.a);
    const w = try h.create(path);
    try w.getFile(&h);
    const stamp = w.doc.stamp;
    try v.submitLocal(w, .edit, "{f renamed\n1p\n1r input\n2r missing\n2p\n}");
    const log = h.get(h.error_window.?).?;
    try t.expect(std.mem.find(u8, log.doc.body.items, "renamed\nfirst\nEdit: can't open ") != null);
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "missing: No such file or directory\n"));
    try t.expectEqualStrings("", v.warning);
    try t.expectError(error.IsDir, v.editCommand(w, "{1=#\n1r .\n2p\n}"));
    try t.expect(std.mem.find(u8, log.doc.body.items, "old:#0,#6\nEdit: ") != null);
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, " is a directory\n"));
    const end = log.doc.body.items.len;
    try t.expectError(error.FileNotFound, v.editCommand(w, "{1p\ne missing\n2p\n}"));
    try t.expect(std.mem.startsWith(u8, log.doc.body.items[end..], "first\nEdit: can't open "));
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "missing: No such file or directory\n"));
    try t.expectEqualStrings(path, try w.path());
    try t.expectEqualStrings("first\nlast\n", w.doc.body.items);
    try t.expectEqual(stamp, w.doc.stamp);
    try t.expectEqual(0, w.doc.revision);
    try t.expect(!w.doc.dirty);
}

test "Acme Edit current-file regexp uses each document's current Zerox selection" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    var windows: [2]*Window = undefined;
    inline for (.{ "source", "target" }, .{ "a\nb\n", "c\nδ\n" }, 0..) |name, body, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = body });
        const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, name });
        defer t.allocator.free(path);
        const w = try h.create(path);
        try w.getFile(&h);
        w.dot = .{ .start = 0, .end = 2 };
        const peer = try h.zerox(w);
        peer.dot = .{ .start = 2, .end = body.len };
        windows[i] = w;
    }
    const source = windows[0];
    const target = windows[1];
    const peer = target.doc.indexed().?;
    try v.editCommand(source, "X/^.[+]\\./p\nY/^.[+]\\./p\n\"target$\"p");
    try t.expectEqual(source, source.doc.indexed().?);
    try t.expectEqual(peer, target.doc.indexed().?);
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("a\nδ\nδ\n", log.doc.body.items);
    try v.editCommand(source, "Y/^.[+]\\./s/./Z/");
    try t.expectEqualStrings("c\nZ\n", target.doc.body.items);
    try t.expectEqualStrings("c\n", target.doc.body.items[target.dot.start..target.dot.end]);
    try t.expectEqualStrings("a\nb\n", source.doc.body.items);
    try target.history(&h, false);
    try v.editCommand(target, "1");
    try v.editCommand(source, "Y/^.[+]\\./p");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "δ\nc\n"));
}

test "Acme Edit local quoted right endpoints use the document menu across lines" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const body = "α\nsecond\nthird\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source", .data = body });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer t.allocator.free(path);
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(h.a);
    const w = try h.create(path);
    try w.getFile(&h);
    try v.submitLocal(w, .edit, "2");
    try v.submitLocal(w, .edit, "1,\"source$\"+1p");
    try t.expectEqualStrings("", v.warning);
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings(body, log.doc.body.items);
    try v.submitLocal(w, .edit, "1;\"source$\"+1p\n2;\"source$\"+1=#\n.p");
    try t.expectEqualStrings("", v.warning);
    try t.expect(std.mem.startsWith(u8, log.doc.body.items[body.len..], "α\nsecond\n"));
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "source:#2,#15\nsecond\n"));
    try t.expectEqualStrings("second\n", body[w.dot.start..w.dot.end]);
    _ = try h.create("other");
    try v.submitLocal(w, .edit, "1;\"other$\"0d");
    try t.expectEqualStrings("Edit: addresses in different files", v.warning);
    try t.expectEqualStrings(body, w.doc.body.items);
    try t.expectEqual(0, w.doc.revision);
}

test "Acme Edit quoted group addresses supply rune ranges to each calling window" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    var windows: [3]*Window = undefined;
    inline for (.{ "first", "second", "template" }, .{ "abc!\n", "🌟λβ?\n", "Ω\nz\nlong\n" }, 0..) |name, body, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = body });
        const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, name });
        defer t.allocator.free(path);
        windows[i] = try h.create(path);
        try windows[i].getFile(&h);
    }
    const first = windows[0];
    const second = windows[1];
    const template = windows[2];
    try v.editCommand(first, "\"template$\"2p");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("z\n", log.doc.body.items);
    const old = template.dot;
    try v.editCommand(first, "X/first$|second$/ \"template$\"2{p\n.p\n}");
    try t.expectEqualStrings("z\nc!c!β?β?", log.doc.body.items);
    try t.expectEqualStrings("c!", first.doc.body.items[first.dot.start..first.dot.end]);
    try t.expectEqualStrings("β?", second.doc.body.items[second.dot.start..second.dot.end]);
    try t.expectEqual(old, template.dot);
    try v.editCommand(first, "\"template$\"3{p\n}");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "Edit: dot extends past end of buffer during { command\n"));
    for (windows) |win| try t.expectEqual(0, win.doc.revision);
}

test "Acme Edit quoted addresses keep the initiating file current across grouped changes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    var windows: [2]*Window = undefined;
    inline for (.{ "first", "second" }, .{ "a\n", "b\n" }, 0..) |name, body, i| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = body });
        const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, name });
        defer t.allocator.free(path);
        windows[i] = try h.create(path);
        try windows[i].getFile(&h);
    }
    const first = windows[0];
    const second = windows[1];
    try v.editCommand(first, "{\"second$\"1g/b/s/b/B/\n\"^.[+]\\.\"1s/a/A/\n}\n\"second$\"1p\nf renamed\n\"renamed$\"1p");
    try t.expectEqualStrings("renamed", std.fs.path.basename(try first.path()));
    try t.expectEqualStrings("second", std.fs.path.basename(try second.path()));
    try t.expectEqualStrings("A\n", first.doc.body.items);
    try t.expectEqualStrings("B\n", second.doc.body.items);
    const log = h.get(h.error_window.?).?;
    try t.expect(std.mem.startsWith(u8, log.doc.body.items, "b\n'+. "));
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "renamed\na\n"));
    try second.history(&h, false);
    try t.expectEqualStrings("first", std.fs.path.basename(try first.path()));
    try t.expectEqualStrings("a\n", first.doc.body.items);
    try t.expectEqualStrings("b\n", second.doc.body.items);
    const start = log.doc.body.items.len;
    try v.editCommand(first, "{1d\n\"first$|second$\"1d\n}");
    try v.editCommand(first, "\"absent$\"1p");
    try t.expectEqualStrings("Edit: too many files match \"first$|second$\"\nEdit: no file matches \"absent$\"\n", log.doc.body.items[start..]);
    try t.expectEqualStrings("a\n", first.doc.body.items);
    try t.expectEqualStrings("b\n", second.doc.body.items);
}

test "Acme Edit filename loop stages repeated reads in each new directory before commit" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    var windows: [2]*Window = undefined;
    inline for (.{ "one", "two" }, 0..) |dir, i| {
        try tmp.dir.createDir(t.io, dir, .default_dir);
        try tmp.dir.createDir(t.io, dir ++ "/sub", .default_dir);
        try tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/sub/new", .data = dir ++ " first\n" });
        const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, dir, "original" });
        defer t.allocator.free(path);
        windows[i] = try h.create(path);
        try windows[i].doc.body.appendSlice(h.a, "a\nb\n");
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one/sub/next", .data = "α\n" });
    const script = "X/original$/{f sub/new\n1r\n2r next\n}";
    try t.expectError(error.FileNotFound, v.editCommand(windows[0], script));
    for (windows) |win| {
        try t.expectEqualStrings("original", std.fs.path.basename(try win.path()));
        try t.expectEqualStrings("a\nb\n", win.doc.body.items);
        try t.expectEqual(0, win.doc.revision);
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two/sub/next", .data = "β\n" });
    try v.editCommand(windows[0], script);
    try t.expectEqualStrings("one first\nα\n", windows[0].doc.body.items);
    try t.expectEqualStrings("two first\nβ\n", windows[1].doc.body.items);
    for (windows) |win| try t.expectEqualStrings("new", std.fs.path.basename(try win.path()));
    try windows[1].history(&h, false);
    for (windows) |win| {
        try t.expectEqualStrings("original", std.fs.path.basename(try win.path()));
        try t.expectEqualStrings("a\nb\n", win.doc.body.items);
    }
}

test "Acme Edit filename loop resolves each tag and groups undo across files" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const a = try h.create("one/file");
    const b = try h.create("two/file");
    try v.editCommand(a, "X/file/ f changed");
    try t.expectEqualStrings("one/changed", try a.path());
    try t.expectEqualStrings("two/changed", try b.path());
    try t.expectEqualStrings("'+. one/changed\n'+  two/changed\n", h.get(h.error_window.?).?.doc.body.items);
    try b.history(&h, false);
    try t.expectEqualStrings("one/file", try a.path());
    try t.expectEqualStrings("two/file", try b.path());
}

test "Acme Edit f preserves relative names and separates blank names from bare status" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("sub/original");
    try v.editCommand(w, "f\n");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings(" +. sub/original\n", log.doc.body.items);
    try v.editCommand(w, "f new\\ λ");
    try v.editCommand(w, "f 'two words'");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "Edit: newline expected (saw λ)\nEdit: newline expected (saw w)\n"));
    try t.expectEqualStrings("sub/original", try w.path());
    try t.expectEqual(0, w.doc.revision);
    const duplicate = try h.create("sub/renamed");
    _ = try h.zerox(duplicate);
    const offset = log.doc.body.items.len;
    try v.editCommand(w, "f./renamed\t \n");
    try t.expectEqualStrings("sub/renamed", try w.path());
    try t.expectEqualStrings("warning: duplicate file name \"sub/renamed\"\nwarning: duplicate file name \"sub/renamed\"\n'+. sub/renamed\n", log.doc.body.items[offset..]);
    try v.editCommand(w, "f\t ");
    try t.expectError(error.NoFile, w.path());
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, "'+. \n"));
    try w.history(&h, false);
    try t.expectEqualStrings("sub/renamed", try w.path());
    try w.history(&h, false);
    try t.expectEqualStrings("sub/original", try w.path());
    try t.expect(!w.doc.dirty);
}

test "Edit b f and counted u use Acme files, status marks and persistent history" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const first = try h.create("first");
    const other = try h.create("other λ");
    try v.editCommand(first, "b other λ");
    try t.expectEqual(other, try v.current());
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings(" +  other λ\n", log.doc.body.items);
    try t.expectError(error.FileNotFound, v.editCommand(first, "b +Errors"));
    try v.editCommand(other, "f");
    try t.expect(std.mem.endsWith(u8, log.doc.body.items, " +. other λ\n"));
    try v.editCommand(other, "a/abc/");
    try v.editCommand(other, "f renamed");
    try t.expectEqualStrings("renamed", std.fs.path.basename(try other.path()));
    try t.expect(std.mem.find(u8, log.doc.body.items, "'+. ") != null);
    try v.editCommand(other, "u2");
    try t.expectEqualStrings("other λ", try other.path());
    try t.expectEqualStrings("", other.doc.body.items);
    try t.expect(!other.doc.dirty);
    try v.editCommand(other, "u-2");
    try t.expectEqualStrings("renamed", std.fs.path.basename(try other.path()));
    try t.expectEqualStrings("abc", other.doc.body.items);
}

test "Acme Edit writes exact rune ranges and confirms overwrites through relative tags" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const text = "λψ  \nend\t";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = text });
    var h = Host{ .a = a, .io = t.io, .user = "test", .autoindent = true };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    const w = try h.create(path);
    try w.getFile(&h);
    try v.submitLocal(w, .edit, "w");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings(text, try tmp.dir.readFile(t.io, "file", &buf));
    try t.expectEqualStrings(text, w.doc.body.items);
    try v.submitLocal(w, .edit, "#99w part");
    try t.expectEqualStrings("Edit: address out of range", v.warning);
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "part", .{}));
    try v.submitLocal(w, .edit, ",r ./file");
    try t.expect(!w.doc.dirty);
    try w.syncMenu(&h);
    try t.expect(std.mem.find(u8, w.tag.items, " Undo Put") != null);
    try v.submitLocal(w, .edit, "#1,#2w part");
    try t.expectEqualStrings("ψ", try tmp.dir.readFile(t.io, "part", &buf));
    try v.submitLocal(w, .edit, "$w empty");
    try t.expectEqualStrings("", try tmp.dir.readFile(t.io, "empty", &buf));
    w.dot = .{ .start = 2, .end = 2 };
    try v.submitLocal(w, .edit, "#1r part");
    try t.expectEqualStrings("λψψ  \nend\t", w.doc.body.items);
    try t.expectEqual(Range{ .start = 2, .end = 4 }, w.dot);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "external" });
    try v.submitLocal(w, .edit, "#0,#2w ./file");
    try t.expectEqualStrings("external", try tmp.dir.readFile(t.io, "file", &buf));
    try t.expectEqualStrings("", v.warning);
    try v.submitLocal(w, .edit, "#0,#2w file");
    try t.expectEqualStrings("λψ", try tmp.dir.readFile(t.io, "file", &buf));
    try t.expect(w.doc.dirty);
    try w.syncMenu(&h);
    try t.expect(std.mem.find(u8, w.tag.items, " Put") == null);
}

test "Acme Edit reports file names and protects the first write of an unnamed window" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "original" });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    const w = try h.create("");
    try w.write(&h, .body, "local");
    try v.submitLocal(w, .edit, "w");
    try v.submitLocal(w, .edit, "r");
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("Edit: no name specified for 'w' command\nEdit: no file name given\n", messages.doc.body.items);
    _ = try h.create(path);
    const cmd = try std.mem.concat(a, u8, &.{ "w ", path });
    defer a.free(cmd);
    try v.submitLocal(w, .edit, cmd);
    try t.expect(std.mem.find(u8, messages.doc.body.items, "warning: duplicate file name") != null);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "not written; file already exists\n"));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("original", try tmp.dir.readFile(t.io, "file", &buf));
    try v.submitLocal(w, .edit, "w");
    try t.expectEqualStrings("local", try tmp.dir.readFile(t.io, "file", &buf));
    try v.submitLocal(w, .edit, "r missing");
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "missing: No such file or directory\n"));
    try v.submitLocal(w, .edit, "r .");
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, " is a directory\n"));
    try t.expectEqualStrings("local", w.doc.body.items);
}

test "Acme Edit e r w resolve local addresses and check file identity before saving" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source", .data = "first\nsecond\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other", .data = "λ\r\n" });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    const w = try h.create(path);
    try w.getFile(&h);
    try v.requestEntry(.edit, "2r other");
    try v.submitEntry(w);
    try t.expectEqualStrings("first\nλ\r\n", w.doc.body.items);
    try t.expect(w.doc.dirty);
    try v.requestEntry(.edit, "2w exported");
    try v.submitEntry(w);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("λ\r\n", try tmp.dir.readFile(t.io, "exported", &buf));
    try t.expect(w.doc.dirty);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "exported", .data = "old contents" });
    try v.submitEntry(w);
    try t.expectEqualStrings("λ\r\n", try tmp.dir.readFile(t.io, "exported", &buf));
    try t.expect(w.doc.dirty);
    try v.requestEntry(.edit, "w");
    try v.submitEntry(w);
    try t.expect(!w.doc.dirty);
    try t.expectEqualStrings("first\nλ\r\n", try tmp.dir.readFile(t.io, "source", &buf));
    try v.requestEntry(.edit, "e missing");
    try t.expectError(error.FileNotFound, v.submitEntry(w));
    try t.expectEqualStrings(path, try w.path());
    try v.requestEntry(.edit, "e other");
    try v.submitEntry(w);
    try t.expectEqualStrings("λ\r\n", w.doc.body.items);
    try t.expect(!w.doc.dirty);
    try w.syncMenu(&h);
    try t.expect(std.mem.find(u8, w.tag.items, "Undo Put") != null);
    try v.editCommand(w, "u");
    try t.expectEqualStrings(path, try w.path());
    try t.expectEqualStrings("first\nλ\r\n", w.doc.body.items);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source", .data = "external change" });
    try v.requestEntry(.edit, "w");
    try t.expectError(error.FileChanged, v.submitEntry(w));
}

test "Acme wheels use the hovered pane height without moving typing focus" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    const top = font.height + 1;
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 3 * top + 2 + 6 * font.height), draw.XRGB32), .top = top };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..60) |_| try w.doc.body.appendSlice(a, "λ\n");
    w.dot = .{ .start = 3, .end = 5 };
    try v.split();
    const focus = v.focus;
    try v.paint();
    const y = 3 * top + 4;
    for ([_]?Str{ null, "4", "50%", "50%" }, [_]u32{ 16, 16, 16, 8 }, [_]usize{ 1, 5, 8, 5 }) |setting, button, expected| {
        h.wheel_setting = setting;
        try v.mouse(.{ .x = 22, .y = y, .buttons = button, .time = 1 });
        try v.mouse(.{ .x = 22, .y = y, .buttons = 0, .time = 2 });
        try t.expectEqual(expected * 3, w.origin);
        try t.expectEqual(focus, v.focus);
        try t.expectEqualStrings("λ", w.doc.body.items[w.dot.start..w.dot.end]);
    }
    w.origin = 17;
    h.wheel_setting = "-2";
    try v.wheel(.{ .x = 22, .y = y, .buttons = 8, .time = 2 }, false);
    try t.expectEqual(17, w.origin);
    h.wheel_setting = "1%";
    try v.wheel(.{ .x = 22, .y = y, .buttons = 8, .time = 2 }, false);
    try t.expectEqual(15, w.origin);
    try v.wheel(.{ .x = 22, .y = y, .buttons = 16, .time = 2 }, true);
    try t.expectEqual(18, w.origin);
    h.wheel_setting = "0x1line";
    try v.wheel(.{ .x = 22, .y = y, .buttons = 8, .time = 2 }, false);
    try t.expectEqual(15, w.origin);
    try v.mouse(.{ .x = 5, .y = y, .buttons = 16, .time = 3 });
    try v.mouse(.{ .x = 5, .y = y, .buttons = 0, .time = 4 });
    try t.expectEqual(15, w.origin);
    for (0..15) |_| try w.tag.appendSlice(a, " Look");
    try v.paint();
    try t.expect(w.tag_height > top);
    for ([_]u32{ 8, 16 }) |button| {
        try v.mouse(.{ .x = 22, .y = 2 * top + 3, .buttons = button, .time = 5 });
        try v.mouse(.{ .x = 22, .y = 2 * top + 3, .buttons = 0, .time = 6 });
        try v.paint();
        try t.expectEqual(button == 16, w.tag_height > top);
        try t.expectEqual(focus, v.focus);
    }
}

test "Acme scroll thumb follows visible runes in mixed-width text" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("body");
    try w.doc.body.appendSlice(a, "    first one      two      \nA\r\nA\n");
    for (0..33) |_| try w.doc.body.appendSlice(a, "λλλλ\n");
    for (0..36) |_| try w.doc.body.appendSlice(a, "aaaa\n");
    try t.expectEqual(Range{ .start = 0, .end = 289 }, w.thumb(199, 550));
    w.origin = w.doc.body.items.len - 180;
    try t.expectEqual(Range{ .start = 288, .end = 550 }, w.thumb(180, 550));
    w.origin = 0;
    try t.expectEqual(Range{ .start = 0, .end = 289 }, w.thumb(199, 550));
    try w.edit(&h, .{ .start = 0, .end = 2 }, "λ", 'F');
    try t.expectEqual(Range{ .start = 0, .end = 290 }, w.thumb(199, 550));
}

test "Acme scrollbar clamps warps, wakes on motion, and uses the swapped repeat button" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 500, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..50) |_| try w.doc.body.appendSlice(a, "123456789\n");
    const rect = v.bodyArea(0, w);
    const top = rect.min.y + 1;
    const y = top + 2 * font.height;
    w.origin = 87;
    try v.mouse(.{ .buttons = 1, .x = 3, .y = rect.min.y, .time = 1 });
    try t.expectEqual(80, w.origin);
    try t.expectEqual(draw.Pt(6, top), v.warp.?);
    try v.mouse(.{ .buttons = 0, .x = 6, .y = top, .time = 2 });
    try v.mouse(.{ .buttons = 4, .x = 3, .y = y, .time = 3 });
    try t.expectEqual(100, w.origin);
    const wake = v.scroll_hold.?.debounce;
    try v.moveScroll(.{ .buttons = 4, .x = 5, .y = y + font.height, .time = 4 }, wake - 1);
    try t.expectEqual(100, w.origin);
    try v.moveScroll(.{ .buttons = 4, .x = 30, .y = y, .time = 5 }, wake);
    try t.expectEqual(120, w.origin);
    try t.expectEqual(draw.Pt(6, y), v.warp.?);
    try v.moveScroll(.{ .buttons = 4, .x = 6, .y = y, .time = 6 }, wake + 1);
    try t.expect(v.warp == null);
    try t.expectEqual(120, w.origin);
    try v.mouse(.{ .buttons = 0, .x = 6, .y = y, .time = 7 });

    h.reverse_scroll = true;
    try v.mouse(.{ .buttons = 1, .x = 3, .y = y, .time = 8 });
    try t.expectEqual(140, w.origin);
    try t.expect(!try v.repeatScroll(wake + 1000));
    try v.mouse(.{ .buttons = 0, .x = 6, .y = y, .time = 9 });
    try v.mouse(.{ .buttons = 5, .x = 3, .y = y, .time = 10 });
    try t.expect(v.scroll_hold == null and v.sweep == null);
    try v.mouse(.{ .buttons = 4, .x = 3, .y = y, .time = 11 });
    try t.expectEqual(120, w.origin);
    try v.mouse(.{ .buttons = 0, .x = 6, .y = y, .time = 12 });
    try v.mouse(.{ .buttons = 2, .x = 3, .y = y, .time = 13 });
    try v.mouse(.{ .buttons = 2, .x = 300, .y = rect.max.y + 20, .time = 14 });
    try t.expectEqual(draw.Pt(6, rect.max.y - 1), v.warp.?);
    try t.expectEqual(480, w.origin);
    try v.mouse(.{ .buttons = 0, .x = 6, .y = rect.max.y - 1, .time = 15 });
    try t.expectEqual(zero, w.dot);
}

test "scrollbar repeats after debounce without mouse motion and stops on button release" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 400, 3 * (font.height + 1) + 10 * font.height + 4), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..50) |_| try w.doc.body.appendSlice(a, "λ\n");
    for (0..50) |_| try w.doc.body.appendSlice(a, "x\n");
    const y = v.bodyArea(0, w).min.y + 1;
    const point = y + 2 * font.height;
    try v.mouse(.{ .buttons = 4, .x = 4, .y = point, .time = 0 });
    try t.expectEqual(6, w.origin);
    const due = v.scroll_hold.?.due;
    try t.expect(!try v.repeatScroll(due - 1));
    try t.expect(try v.repeatScroll(due));
    try t.expect(!try v.repeatScroll(due + 79));
    try t.expect(try v.repeatScroll(due + 80));
    try t.expectEqual(18, w.origin);
    try v.mouse(.{ .buttons = 0, .x = 5, .y = point, .time = 5 });
    try t.expect(!try v.repeatScroll(due + 160));
    try v.mouse(.{ .buttons = 1, .x = 4, .y = point, .time = 6 });
    try t.expect(try v.repeatScroll(v.scroll_hold.?.due));
    try t.expectEqual(6, w.origin);
    try v.mouse(.{ .buttons = 0, .x = 4, .y = point, .time = 7 });
    try v.mouse(.{ .buttons = 2, .x = 4, .y = y + 5 * font.height, .time = 8 });
    try t.expectEqual(144, w.origin);
    try t.expect(!try v.repeatScroll(v.scroll_hold.?.due));
    try v.mouse(.{ .buttons = 2, .x = 30, .y = y + 8 * font.height, .time = 9 });
    try t.expectEqual(206, w.origin);
    try v.mouse(.{ .buttons = 0, .x = 30, .y = y, .time = 10 });
    try t.expectEqual(zero, w.dot);
    w.origin = 0;
    for ([_]i32{ 11, 12, 15, 16 }, [_]usize{ 0, 3, 6, 9 }) |x, expected| {
        try v.mouse(.{ .buttons = 16, .x = x, .y = point, .time = 11 });
        try v.mouse(.{ .buttons = 0, .x = x, .y = point, .time = 12 });
        try t.expectEqual(expected, w.origin);
    }
}

test "Acme cancels tag drags on extra buttons without changing focus or opening empty panes" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const first = try v.newWindow();
    const second = try v.newWindow();
    v.ncol = 2;
    for ([_]u32{ 1, 2, 4 }) |button| {
        for ([_]i32{ 405, 5 }, [_]i32{ v.top + 5, 2 * v.top + 5 }) |x, y| {
            try v.mouse(.{ .buttons = button, .x = x, .y = y, .time = 1 });
            try t.expect(v.drag != null);
            try v.mouse(.{ .buttons = button, .x = 550, .y = y, .time = 2 });
            try v.mouse(.{ .buttons = button | 3, .x = 550, .y = y, .time = 3 });
            try t.expect(v.drag == null);
            try v.mouse(.{ .buttons = 0, .x = 550, .y = y, .time = 4 });
            try t.expectEqual(400, v.pane(1).min.x);
            try t.expectEqual(0, first.column);
            try t.expectEqual(second.id, v.focus);
            try t.expectEqual(2, h.windows.items.len);
        }
    }
}

test "Acme Delcol acknowledges only the dirty Zerox views it would close" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test", .visible_columns = 2 };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 1000, 400), draw.XRGB32), .top = font.height + 1, .ncol = 2 };
    defer v.target.deinit();
    const w = try h.create("file");
    try w.write(&h, .body, "Delete");
    const peer = try h.zerox(w);
    peer.column = 1;
    w.readers = 1;
    try v.deleteColumn(0);
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("file modified\n", messages.doc.body.items);
    try t.expect(!w.dirty and peer.dirty and w.doc.dirty);
    try v.deleteColumn(0);
    try t.expect(!w.deleted and !peer.deleted);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "file is running an external command\n"));
    try w.reply(&h, "MX0 6\n");
    w.readers = 0;
    try v.deleteColumn(0);
    try t.expectEqual(1, v.ncol);
    try t.expectEqual(0, peer.column);
    try t.expectEqual(1000, draw.Dx(v.pane(0)));
    try v.replay();
    try t.expect(w.deleted and !peer.deleted);
    try t.expectEqualStrings("Delete", peer.doc.body.items);
    try t.expectError(error.Dirty, peer.control(&h, "del"));
    try t.expect(peer.doc.dirty);
    try peer.control(&h, "del");
    try t.expect(peer.deleted);
}

test "Acme ctl and row Exit check dirty windows independently of focus" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16, .focus = 0 };
    const w = try h.create("file");
    const peer = try h.zerox(w);
    try w.write(&h, .body, "edited");
    try w.control(&h, "clean");
    try t.expect(!w.dirty and peer.dirty and !w.doc.dirty);
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .id = peer.id, .kind = .ctl }, .mode = 1 };
    peer.readers = 1;
    try t.expectError(error.Dirty, s.control(&ctl, peer, "del"));
    try t.expect(!peer.deleted and !peer.dirty);
    try w.write(&h, .body, "!");
    const messages = h.get(h.error_window.?).?;
    const before = messages.doc.body.items.len;
    try v.headerCommand(0, "Exit", null);
    try t.expect(!v.closing);
    try t.expectEqualStrings("file modified\nfile modified\n", messages.doc.body.items[before..]);
    try v.headerCommand(0, "Exit", null);
    try t.expect(v.closing);
}

test "Acme Delcol warns all dirty files, refuses clients, and disposes only the target column" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    const first = try h.create("first");
    const second = try h.create("second");
    const keep = try h.create("keep");
    keep.column = 1;
    try first.write(&h, .body, "one");
    try second.write(&h, .body, "two");
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 1000, 400), draw.XRGB32), .top = font.height + 1, .ncol = 2 };
    defer v.target.deinit();
    v.activate(keep.id);
    try v.execute(first, "Delcol");
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("first modified\nsecond modified\n", messages.doc.body.items);
    try t.expect(!first.deleted and !second.deleted and !keep.deleted);
    try first.write(&h, .body, "!");
    try v.execute(first, "Delcol");
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "first modified\n"));
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]Kind{ .addr, .data, .xdata, .event }) |kind| {
        try s.fids.put(a, 1, .{ .node = .{ .kind = kind, .id = second.id } });
        const opened = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 0 }, h.io);
        try t.expectEqual(.Ropen, opened.kind);
        const at = messages.doc.body.items.len;
        try v.execute(first, "Delcol");
        try t.expectEqualStrings("can't delete column; second is running an external command\n", messages.doc.body.items[at..]);
        try t.expect(!first.deleted and !second.deleted and !keep.deleted);
        _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    }
    try v.execute(first, "Delcol");
    try t.expect(first.deleted and second.deleted and !messages.deleted);
    try t.expectEqual(0, messages.column);
    try t.expectEqual(0, first.doc.body.items.len);
    try t.expectEqual(0, second.doc.body.items.len);
    try t.expect(!keep.deleted);
    try t.expectEqual(0, keep.column);
    try t.expectEqual(keep.id, v.focus);
    try t.expectEqual(1, v.ncol);
}

test "Acme chord argument follows its column tag until Delcol closes it" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 2400, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    v.addColumn();
    v.addColumn();
    v.selection_owner = w.id;
    v.selection_header = 2;
    try h.headers[2].init(a, "New Cut Paste");
    h.headers[2].dot = .{ .start = 4, .end = 7 };

    v.dragColumn(1, 2200);
    for ([_]usize{ 3, 2 }) |i| {
        const arg = View.Argument.capture(&v).?;
        try t.expectEqual(i, arg.header.?);
        const value = try arg.resolve(&v);
        defer value.deinit(a);
        try t.expectEqualStrings("Cut", value.text);
        try v.deleteColumn(1);
    }
    try t.expect(View.Argument.capture(&v) == null);
}

test "Acme column drops retry narrow targets and respect divider hit boundaries" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create("lines");
    const Drop = struct { from: usize, x: i32, starts: [3]i32, destination: usize };
    for ([_]Drop{
        .{ .from = 0, .x = 799, .starts = .{ 622, 672, 748 }, .destination = 1 },
        .{ .from = 1, .x = 799, .starts = .{ 480, 532, 748 }, .destination = 2 },
        .{ .from = 3, .x = 478, .starts = .{ 480, 532, 672 }, .destination = 2 },
        .{ .from = 3, .x = 477, .starts = .{ 430, 480, 672 }, .destination = 1 },
        .{ .from = 3, .x = 1, .starts = .{ 430, 480, 672 }, .destination = 1 },
        .{ .from = 3, .x = 2, .starts = .{ 52, 480, 672 }, .destination = 1 },
    }) |drop| {
        v.ncol = 1;
        for (0..3) |_| v.addColumn();
        w.column = drop.from;
        v.dragColumn(drop.from, drop.x);
        for (drop.starts, 1..) |x, i| try t.expectEqual(x, v.pane(i).min.x);
        try t.expectEqual(drop.destination, w.column);
        try t.expectEqual(w, h.get(w.id).?);
    }
}

test "Acme narrow column drags apply the right edge limit last" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    for (0..3) |_| v.addColumn();
    try t.expectEqual(748, v.pane(3).min.x);
    // acme -c4 -W 800x300 leaves 128 pixels for the last pair.
    for ([_]i32{ 690, 795, 672 }) |x| {
        v.warp = null;
        try v.mouse(.{ .buttons = 1, .x = v.pane(3).min.x + 6, .y = 22, .time = 1 });
        try v.mouse(.{ .buttons = 0, .x = x, .y = 22, .time = 2 });
        try t.expectEqual(672, v.pane(2).min.x);
        try t.expectEqual(708, v.pane(2).max.x);
        try t.expectEqual(710, v.pane(3).min.x);
        try t.expectEqual(draw.Pt(716, 24), v.warp.?);
    }

    // Keep the previous split when the left pane would lose its gutter.
    v.ncol = 1;
    v.resize(try Image.init(a, draw.Rect(0, 0, 640, 300), draw.XRGB32));
    for (0..3) |_| v.addColumn();
    v.warp = null;
    v.dragColumn(3, 572);
    try t.expectEqual(592, v.pane(3).min.x);
    try t.expect(v.warp == null);
}

test "Acme column splits and edge drags account for Border after clamping" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 640, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    v.ncol = 1;
    for (0..3) |_| v.addColumn();
    try t.expectEqual(592, v.pane(3).min.x);
    try t.expectEqual(48, draw.Dx(v.pane(3)));
    v.addColumn();
    try t.expectEqual(4, v.ncol);

    v.resize(try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32));
    for ([_]usize{ 2, 3, 3 }, [_]usize{ 1, 2, 0 }, [_]i32{ 799, 5, 799 }, [_]i32{ 710, 52, 672 }, [_]i32{ 710, 480, 752 }) |count, from, x, second, last| {
        v.ncol = 1;
        while (v.ncol < count) v.addColumn();
        v.dragColumn(from, x);
        try t.expectEqual(second, v.pane(1).min.x);
        try t.expectEqual(last, v.pane(count - 1).min.x);
    }
}

test "Acme Delcol leaves unrelated divider positions unchanged" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 2400, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    for ([_]i32{ 2016, 1440, 1440 }, 0..) |divider, column| {
        v.ncol = 1;
        v.addColumn();
        v.addColumn();
        try t.expectEqual(1440, v.pane(1).min.x);
        try t.expectEqual(2016, v.pane(2).min.x);
        try v.headerCommand(column + 1, "Delcol", null);
        try t.expectEqual(2, v.ncol);
        try t.expectEqual(divider, v.pane(1).min.x);
        try t.expectEqual(divider - v.divider, v.pane(0).max.x);
    }
}

test "Acme B2 Delcol in an empty column leaves neighboring files and their tags intact" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    const keep = try h.create("keep");
    keep.column = 1;
    try h.headers[2].init(a, "New custom tag");
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 1000, 400), draw.XRGB32), .top = font.height + 1, .ncol = 2 };
    defer v.target.deinit();
    v.activate(keep.id);
    try v.paint();
    const x = View.gutter + try font.stringWidth("New Cut Paste Snarf Sort Zerox D");
    try v.mouse(.{ .buttons = 2, .x = x, .y = v.top + 2, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = x, .y = v.top + 2, .time = 2 });
    try t.expectEqual(1, v.ncol);
    try t.expectEqualStrings("New custom tag", h.headers[1].contents(1));
    try t.expectEqual(0, keep.column);
    try t.expect(!keep.deleted);
    try t.expectEqual(keep.id, v.focus);
    const discard = try v.newWindow();
    try discard.rename(a, "discard");
    try discard.write(&h, .body, "modified");
    try v.selectedCommand(discard, "Delete");
    try t.expect(discard.deleted and !keep.deleted and h.error_window == null);
    try t.expectEqual(keep.id, v.focus);
}

test "Acme column drops carry headers, hidden panes and focus without renumbering files" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 900, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const first = try v.newWindow();
    const extra = try v.newWindow();
    try v.split();
    const second = try v.current();
    try v.split();
    const third = try v.current();
    try h.headers[1].init(a, "first");
    try h.headers[3].init(a, "third");
    const y = v.top + 3;
    try v.mouse(.{ .buttons = 4, .x = 4, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 0, .x = 810, .y = y, .time = 2 });
    try t.expectEqual(810, v.pane(2).min.x);
    try t.expectEqual(2, first.column);
    try t.expectEqual(2, extra.column);
    try t.expectEqual(0, second.column);
    try t.expectEqual(1, third.column);
    try t.expectEqualStrings("first", h.headers[3].contents(3));
    try t.expectEqualStrings("third", h.headers[2].contents(2));
    try t.expectEqual(1, v.selected);
    try t.expectEqual(first, h.get(1).?);
    try v.mouse(.{ .buttons = 2, .x = 815, .y = y, .time = 3 });
    try v.mouse(.{ .buttons = 0, .x = 230, .y = y, .time = 4 });
    try t.expectEqual(230, v.pane(1).min.x);
    try t.expectEqual(1, first.column);
    try t.expectEqual(2, third.column);
    try t.expectEqual(2, v.selected);
    try v.paint();
}

test "Acme Del reveals the wrapped Del in the next collapsed tag" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 440, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const upper = try v.newWindow();
    const lower = try v.newWindow();
    try lower.rename(a, &@as([87]u8, @splat('a')));
    try v.paint();
    try t.expectEqual(3 * font.height + 1, lower.tag_height);
    try v.wheel(.{ .x = 42, .y = v.slot(0, lower).min.y + 4, .buttons = 8, .time = 1 }, false);
    try v.paint();
    try t.expectEqual(v.top, lower.tag_height);
    try v.execute(upper, "Del");
    try v.paint();
    try t.expect(!lower.tag_expanded);
    try t.expectEqual(2 * font.height + 1, lower.tag_height);
    try t.expectEqual(draw.Pt(398, 60), v.warp.?);
    v.warp = null;
    try v.paint();
    try t.expectEqual(2 * font.height + 1, lower.tag_height);
    try t.expect(v.warp == null);
    try v.wheel(.{ .x = 42, .y = 40, .buttons = 16, .time = 2 }, true);
    try v.paint();
    try t.expectEqual(3 * font.height + 1, lower.tag_height);
}

test "Acme Look uses the default font for blank space placement and file jumps" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var fixed = try Font.open(t.io, a, "src/font/fixed/unicode.10x20.font");
    defer fixed.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &fixed, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const src = try v.newWindow();
    try src.doc.body.appendSlice(a, "Font\nnext\n3\n4\n");
    src.fixed = true;
    // Acme -c1 -W 800x600 with a 15px default and 20px fixed body.
    const dest = try h.create("next");
    try dest.doc.body.appendSlice(a, "lines\n");
    v.placeFile(dest, 0, src);
    try v.placeLook(true);
    try t.expectEqual(112, v.slot(0, dest).min.y);
    try t.expectEqual(draw.Pt(20, 139), v.warp.?);
    v.activate(src.id);
    try v.placeLook(true);
    try t.expectEqual(draw.Pt(20, 61), v.warp.?);
}

test "Acme cross-column drops stop at the last line of the landing pane" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const landing = try v.newWindow();
    v.addColumn();
    for ([_]usize{ 0, 3, 60 }, [_]i32{ 51, 97, 442 }) |lines, expected| {
        landing.doc.body.clearRetainingCapacity();
        for (0..lines) |_| try landing.doc.body.appendSlice(a, "a\n");
        v.selected = 1;
        const moved = try v.newWindow();
        try v.mouse(.{ .buttons = 1, .x = 484, .y = 40, .time = 1 });
        try v.mouse(.{ .buttons = 0, .x = 185, .y = 450, .time = 2 });
        try t.expectEqual(0, moved.column);
        try t.expectEqual(expected, v.slot(0, moved).min.y);
        if (lines == 0) {
            try v.paint();
            try t.expectEqual(0xeaffff, v.target.pixel(draw.Pt(4, 47)));
            try t.expectEqual(0x8888cc, v.target.pixel(draw.Pt(4, 48)));
            try t.expectEqual(0, v.target.pixel(draw.Pt(4, 49)));
        }
        try v.execute(moved, "Del");
    }
}

test "Acme window drops and right flicks skip both pixels of the column border" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", "*default*");
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    v.addColumn();
    // Original Acme -c2 -W 800x300. The first column stops at x=478,
    // and the second starts at x=480. A flick adds 478 to the press x.
    for ([_]struct { i32, i32, i32, usize, ?i32 }{
        .{ 5, 478, 38, 0, null },
        .{ 5, 479, 38, 0, null },
        .{ 0, 60, 38, 0, null },
        .{ 1, 60, 38, 0, null },
        .{ 2, 60, 38, 1, 486 },
        .{ 484, 479, 80, 1, null },
        .{ 484, 478, 80, 1, null },
        .{ 484, 477, 80, 0, 6 },
    }) |case| {
        const start, const end, const y, const column, const warp = case;
        v.warp = null;
        try v.mouse(.{ .buttons = 1, .x = start, .y = 38, .time = 1 });
        try t.expect(v.drag != null);
        try v.mouse(.{ .buttons = 0, .x = end, .y = y, .time = 2 });
        try t.expectEqual(column, w.column);
        try t.expectEqual(warp, if (v.warp) |pt| pt.x else null);
        try t.expectEqual(@as(i32, if (column == 0) 462 else 304), draw.Dx(v.bodyArea(column, w)));
    }
}

test "Acme window drops split the landing pane, reorder within a column and flick right" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 800), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const one = try v.newWindow();
    const two = try v.newWindow();
    const three = try v.newWindow();
    // A filled landing pane allows a drop at the pointer.
    for (0..30) |_| try three.doc.body.appendSlice(a, "a\n");
    try v.split();
    const right = try v.current();
    const far = try v.newWindow();
    const original = v.slot(0, three);
    const first = v.slot(0, one).min.y + 5;
    try v.mouse(.{ .buttons = 1, .x = 5, .y = first, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = 10, .y = 670, .time = 2 });
    try t.expectEqual(original, v.slot(0, three));
    try v.mouse(.{ .buttons = 0, .x = 10, .y = 670, .time = 3 });
    try t.expectEqualSlices(*Window, &.{ two, three, one }, v.stack(0).windows[0..3]);
    try t.expect(@abs(v.slot(0, one).min.y - 670) <= font.height);
    try t.expectEqual(one, h.get(one.id).?);
    try v.mouse(.{ .buttons = 2, .x = 5, .y = v.slot(0, one).min.y + 5, .time = 4 });
    try v.mouse(.{ .buttons = 0, .x = 12, .y = 200, .time = 5 });
    try t.expectEqualSlices(*Window, &.{ two, one, three }, v.stack(0).windows[0..3]);
    const start = v.slot(0, one).min.y + 5;
    try v.mouse(.{ .buttons = 4, .x = 5, .y = start, .time = 6 });
    try v.mouse(.{ .buttons = 0, .x = 60, .y = start + 1, .time = 7 });
    try t.expectEqualSlices(*Window, &.{ two, three }, v.stack(0).windows[0..2]);
    try t.expectEqualSlices(*Window, &.{ right, one, far }, v.stack(1).windows[0..3]);
    try t.expectEqual(one.id, v.focus);
    try t.expectEqual(three.id, v.columns[0]);
    try t.expectEqual(draw.Pt(486, v.slot(1, one).min.y + @divTrunc(font.height, 2)), v.warp.?);
    try v.paint();
}

test "Acme Ctrl-A E W U edit UTF-8 lines in the body and tags" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "a\r\nβ zip_π!?\r\nnext");
    w.dot = .{ .start = 6, .end = 7 };
    try v.key(1);
    try t.expectEqual(3, w.dot.start);
    try v.key(5);
    try t.expectEqual("a\r\nβ zip_π!?".len, w.dot.start);
    try v.key(23);
    try t.expectEqualStrings("a\r\nβ \r\nnext", w.doc.body.items);
    try v.key(21);
    try t.expectEqualStrings("a\r\n\r\nnext", w.doc.body.items);
    try v.key(23);
    try t.expectEqualStrings("a\r\nnext", w.doc.body.items);
    try v.key(7);
    try t.expectEqual(.edit, v.prompt);
    try v.key(27);
    try v.key(12);
    try t.expectEqual(.look, v.prompt);
    try v.key(27);
    v.tagging = true;
    v.cursor = w.tag.items.len;
    for (" foo") |c| try v.key(c);
    try v.key(1);
    try t.expectEqual(0, v.cursor);
    try v.key(5);
    try t.expectEqual(w.tag.items.len, v.cursor);
    try v.key(23);
    try t.expect(std.mem.endsWith(u8, w.tag.items, " "));
    try v.key(0xf00e);
    try t.expect(!w.tag_expanded);
    try v.key(0x80);
    try t.expect(w.tag_expanded);
}

test "Acme completion keeps the Escape anchor and groups freshly typed prefixes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.process.currentPathAlloc(t.io, a);
    defer a.free(path);
    const name = try std.fs.path.join(a, &.{ path, t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    try tmp.dir.createDir(t.io, "work", .default_dir);
    for ([_]Str{ "work/alpha βeta", "work/café", "work/cafè" }) |file| try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try h.create(name);
    for ("work/al") |ch| try v.typeKey(ch);
    try v.typeKey(6);
    try t.expectEqualStrings("work/alpha βeta ", w.doc.body.items);
    try v.key(26);
    try t.expectEqualStrings("", w.doc.body.items);
    try v.key(25);
    try t.expectEqualStrings("pha βeta ", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    for ("work/al") |ch| try v.typeKey(ch);
    try v.typeKey(0xf014);
    try v.typeKey('z');
    try v.key(26);
    try t.expectEqualStrings("work/al", w.doc.body.items);
    try v.key(25);
    try t.expectEqualStrings("pha βeta z", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    try v.key(26);
    for ("work/c") |ch| try v.typeKey(ch);
    try v.typeKey(6);
    try v.typeKey(27);
    try t.expectEqualStrings("work/caf", w.doc.body.items[w.dot.start..w.dot.end]);
    for (0..2) |i| {
        try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, "");
        for ("work/caf") |ch| try v.typeKey(ch);
        try v.typeKey(0xf014);
        try v.typeKey(27);
        try t.expectEqualStrings(if (i == 0) "" else "work/caf", w.doc.body.items[w.dot.start..w.dot.end]);
    }
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "caf*\n cafè\n café\n"));
    try w.syncMenu(&h);
    v.tagging = true;
    v.cursor = w.tag.items.len;
    for (" work/al") |ch| try v.typeKey(ch);
    try v.typeKey(6);
    try v.typeKey(27);
    try t.expectEqualStrings(" work/alpha βeta ", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
}

test "Acme Ctrl-F and Insert complete body and tag paths relative to the window" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.process.currentPathAlloc(t.io, a);
    defer a.free(path);
    const name = try std.fs.path.join(a, &.{ path, t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    try tmp.dir.createDir(t.io, "work", .default_dir);
    for ([_]Str{ "work/café", "work/cat", "work/dog" }) |file| try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    const w = try h.create(name);
    try w.replace(&h, zero, "open wo");
    try v.key(6);
    try t.expectEqualStrings("open work/", w.doc.body.items);
    try v.key('c');
    try v.key(0xf014);
    try t.expectEqualStrings("open work/ca", w.doc.body.items);
    try v.key(6);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "ca*\n café\n cat\n"));
    try v.key('f');
    try v.key(6);
    try t.expectEqualStrings("open work/café ", w.doc.body.items);
    try v.key(26);
    try t.expectEqualStrings("open work/ca", w.doc.body.items);
    v.tagging = true;
    v.cursor = w.tag.items.len;
    for (" work/do") |ch| try v.key(ch);
    try v.key(0xf014);
    try t.expect(std.mem.endsWith(u8, w.tag.items, " work/dog "));
    v.tagging = false;
    try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, "work/cabad");
    w.dot = .{ .start = 7, .end = 10 };
    try v.key(6);
    try t.expectEqualStrings("work/ca", w.doc.body.items);
    try t.expectEqualStrings("bad", try v.clip.read(a));
    try t.expectEqualStrings("+Errors", try h.get(h.error_window.?).?.path());
    try v.key(26);
    try t.expectEqualStrings("work/cabad", w.doc.body.items);
    try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, "absent/name");
    try v.key(0xf014);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "error attempting completion: No such file or directory\n"));
    try tmp.dir.createDir(t.io, "empty", .default_dir);
    try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, "empty/");
    try v.key(6);
    const warning = h.get(h.error_window.?).?.doc.body.items;
    try t.expect(std.mem.endsWith(u8, warning, "error attempting completion: Undefined error: 0\n") or
        std.mem.endsWith(u8, warning, "error attempting completion: Success\n"));
}

test "Acme wrapped End follows the 256-rune origin scan" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 350, 400), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "start\n");
    try w.doc.body.appendNTimes(a, 'W', 5000);
    try v.key(0xf018);
    try t.expectEqual(4623, w.origin);
    try t.expectEqual(zero, w.dot);
}

test "Acme Escape spans scrolling, newlines and reversed Unicode selections" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 350, 400), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "preλ\n");
    for (0..200) |_| try w.doc.body.appendSlice(a, "ab\n");
    w.dot = .{ .start = "preλ".len, .end = "preλ".len };
    try v.typeKey('x');
    try v.typeKey(0xf00e);
    try t.expect(v.hasTyping(w));
    try v.typeKey(0x80);
    try t.expect(w.origin > w.dot.end);
    try t.expect(!v.hasTyping(w));
    try v.typeKey('y');
    try t.expectEqual(0, w.origin);
    try v.typeKey(10);
    try v.typeKey(0xf018);
    try v.typeKey(27);
    try t.expectEqualStrings("xy\n", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.typeKey('β');
    try v.typeKey(0xf011);
    try v.typeKey(0xf011);
    try v.typeKey(27);
    try t.expectEqualStrings("λ", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme Escape keeps its anchor across navigation until an external edit" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.replace(&h, zero, "pre");
    try v.key('ω');
    try v.key('β');
    try v.key(8);
    try v.key('x');
    try v.key(27);
    try t.expectEqualStrings("ωx", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key('z');
    try t.expectEqualStrings("prez", w.doc.body.items);
    try v.key(0xf011);
    try v.key(0xf012);
    try v.key(27);
    try t.expectEqualStrings("z", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(0xf011);
    try v.key('k');
    try w.replace(&h, .{ .start = 4, .end = 5 }, "l");
    try v.key(27);
    try t.expectEqual(w.dot.start, w.dot.end);
}

test "Acme final Del and Delcol leave no replacement files and row Newcol creates one unnamed window" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try v.execute(w, "Del");
    try v.paint();
    try t.expectEqual(1, v.ncol);
    try t.expectEqual(0, v.stack(0).len);
    try t.expect(v.activeWindow() == null);
    try t.expectEqual(1, h.windows.items.len);
    const x = View.gutter + try font.stringWidth("New Cut Paste Snarf Sort Zerox D");
    for ([_]u32{ 2, 0 }) |button| try v.mouse(.{ .buttons = button, .x = x, .y = v.top + 2, .time = 1 });
    try v.paint();
    try t.expectEqual(0, v.ncol);
    try t.expectEqual(0xffffff, v.target.pixel(draw.Pt(25, v.top + 20)));
    for ([_]u32{ 1, 0, 8, 0, 2, 0 }) |button| try v.mouse(.{ .buttons = button, .x = 20, .y = 100, .time = 2 });
    try v.key('x');
    try t.expectEqual(1, h.windows.items.len);
    for ([_]u32{ 2, 0 }) |button| try v.mouse(.{ .buttons = button, .x = 18, .y = 2, .time = 3 });
    try v.paint();
    try t.expectEqual(1, v.ncol);
    try t.expectEqual(1, v.stack(0).len);
    try t.expectEqual(0, (try v.current()).name_len);
    try t.expectEqual(2, h.windows.items.len);
    try t.expectEqual(2, v.focus);
    try v.deleteColumn(0);
    const next = try h.create("9P file");
    try v.paint();
    try t.expectEqual(next.id, v.focus);
    try t.expectEqual(1, v.ncol);
}

test "Acme B2 and B3 apply different word boundaries to URLs and delimiters" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("one");
    const cases = [_]struct { Str, usize, u8, Str, u8 }{
        .{ "https://example.invalid/a-b.", 3, 'L', "https://example.invalid/a-b", 5 },
        .{ "<https://example.invalid/a>", 3, 'L', "https://example.invalid/a", 5 },
        .{ "(https://example.invalid/a)", 3, 'L', "https", 0 },
        .{ "(./src/acmefs.zig)", 8, 'L', "acmefs", 0 },
        .{ "<./src/acmefs.zig>", 8, 'L', "./src/acmefs.zig", 5 },
        .{ "http://ab.invalid:8080/path", 5, 'L', "http://ab.invalid:8080/", 5 },
        .{ "http://ab.invalid/p?q=z", 5, 'L', "http://ab.invalid/p", 5 },
        .{ "https://example.invalid/a..", 6, 'R', "https://example.invalid/a.", 5 },
        .{ "http://two.invalid/a.", 1, 'X', "http", 0 },
        .{ "abc|λ/foo:bar", 3, 'X', "abc|λ/foo", 0 },
        .{ "<./two>", 2, 'X', "<./two>", 0 },
        .{ "(./two)", 2, 'X', "./two", 0 },
        .{ "x\u{a0}two", 3, 'X', "two", 0 },
    };
    for (cases) |case| {
        const line, const pos, const op, const expected, const flags = case;
        w.readers = 0;
        const text = try std.mem.concat(a, u8, &.{ "λ ", line });
        defer a.free(text);
        try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, text);
        w.dot = .{ .start = 0, .end = "λ".len };
        w.events.clearRetainingCapacity();
        w.readers = 1;
        const at = advance(text, 0, pos + 2);
        try v.action(w, op, .{ .start = at, .end = at }, false);
        var input = Io.Reader.fixed(w.events.items);
        const e = (try @import("acme.zig").Event.read(&input)).?;
        try t.expectEqualStrings(expected, e.expanded.text.bytes());
        try t.expectEqual(flags | 2, e.original.flag);
        try t.expectEqual(flags, e.expanded.flag);
        const start = std.mem.find(u8, text, expected).?;
        try t.expectEqual(runes(text[0..start]), e.expanded.q0);
        try t.expectEqual(runes(text[0..start]) + runes(expected), e.expanded.q1);
    }
}

test "Acme plumber receives the cleaned source directory for B3 messages" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const header_dir = try v.plumbDirectory(null);
    defer a.free(header_dir);
    try t.expectEqualStrings(cwd, header_dir);
    const w = try h.create("one");
    for ([_]Str{ "one", "src/../one", "proj/../src/one", "../src/", "a/b/c" }, [_]Str{ cwd, cwd, "src", "../src", "a/b" }) |label, expected| {
        try w.rename(a, label);
        const dir = try v.plumbDirectory(w);
        defer a.free(dir);
        try t.expectEqualStrings(expected, dir);
    }
}

test "Acme expands selected URL arguments and reuses unplumbed URL windows" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    const url = "https://example.invalid/x?q=foo";
    try w.replace(&h, zero, url ++ ".");
    w.dot = .{ .start = 0, .end = url.len + 1 };
    v.selection_owner = w.id;
    const arg = try View.Argument.capture(&v).?.resolve(&v);
    defer arg.deinit(a);
    try t.expectEqualStrings(url, arg.text);
    try t.expectEqualStrings(url, arg.path.?);
    try v.look(w, w.dot.end);
    const opened = try v.current();
    try t.expect(opened.id != w.id);
    try t.expectEqualStrings("", opened.doc.body.items);
    try t.expectEqualStrings("can't open <nil>: Bad address\n", h.get(h.error_window.?).?.doc.body.items);
    v.activate(w.id);
    try v.look(w, 1);
    try t.expectEqual(opened.id, v.focus);
    try t.expectEqual(3, h.windows.items.len);
}

test "Acme B2 expands execution characters, respects selection endpoints and recognizes builtin arguments" {
    const t = std.testing;
    const command = "echo foo:|λ/ab_cd-1+@.x!tail";
    const point = Range{ .start = 10, .end = 10 };
    const word_range = View.executionRange(command, zero, point);
    try t.expectEqualStrings("|λ/ab_cd-1+@.x", command[word_range.start..word_range.end]);
    const selected = Range{ .start = 0, .end = 8 };
    try t.expectEqual(selected, View.executionRange(command, selected, .{ .start = 8, .end = 8 }));
}

test "Acme follows plan9port button modifiers and external command lookup" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    for (0..80) |_| try w.doc.body.appendSlice(a, "Edit\n");
    v.initialLayout(false);
    const y = v.bodyArea(0, w).min.y + 2;
    // A sweep in empty space does nothing. Entering text with B2
    // already down begins a sweep that executes only on release.
    for ([_]u32{ 1, 2, 4 }) |button| {
        try v.mouse(.{ .x = 600, .y = y, .buttons = button, .time = 1 });
        try v.mouse(.{ .x = 580, .y = y, .buttons = 0, .time = 2 });
        try t.expectEqual(1, h.windows.items.len);
    }
    try v.mouse(.{ .x = 600, .y = y, .buttons = 2, .time = 3 });
    try v.mouse(.{ .x = 22, .y = y, .buttons = 2, .time = 4 });
    try t.expect(v.sweep != null);
    try v.mouse(.{ .x = 22, .y = y, .buttons = 0, .time = 5 });
    try t.expect(v.sweep == null);
    try t.expectEqual(.none, v.prompt);
    {
        for ([_]Str{ "Open", "Run", "Name", "Next" }) |cmd| try t.expectEqual(false, v.builtin(cmd));
        w.dot = zero;
        for ([_]u32{ 1, 1, 0 }, [_]i32{ 0, 1, 1 }) |buttons, line| {
            try v.mouse(.{ .x = 16, .y = y + line * font.height, .buttons = buttons, .time = 1010, .shift = true });
        }
        try t.expectEqual(@as(usize, 0), w.dot.end);
        for ([_]u32{ 2, 0 }) |buttons| try v.mouse(.{ .x = 22, .y = y + 2 * font.height, .buttons = buttons, .time = 1200, .shift = true });
        try t.expectEqual(false, v.prompt == .edit);
        v.prompt = .none;
        for ([_]u32{ 1, 1, 17, 1, 1, 0 }, [_]i32{ 0, 2, 2, 2, 4, 4 }) |buttons, line| {
            try v.mouse(.{ .x = 16, .y = y + line * font.height, .buttons = buttons, .time = 2100 });
        }
        try t.expectEqual(@as(usize, 10), w.dot.end);
        try t.expectEqual(@as(usize, 0), w.origin);
    }
    for ([_]u32{ 1, 0 }) |buttons| try v.mouse(.{ .x = 600, .y = y, .buttons = buttons, .time = 3000 });
    try t.expectEqual(1, h.windows.items.len);
    try t.expect(v.builtin(View.commandWord(" \tEdit 1s/x/y/")));
}

test "Acme row and column B3 expand files but never search the focused body" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    w.indent = true;
    try w.replace(&h, zero, "a headerword here\n");
    w.dot = zero;
    for ([_]Str{ "headerword", ":1" }, 0..) |text, i| {
        try h.headers[i].init(a, text);
        for ([_]u32{ 4, 0 }) |buttons| try v.mouse(.{ .buttons = buttons, .x = 22, .y = 2 + @as(i32, @intCast(i)) * v.top, .time = 1 });
        try t.expectEqual(zero, w.dot);
        try t.expectEqualStrings("", v.warning);
    }
    v.addColumn();
    v.activate(w.id);
    try v.headerLook(0, "<./src/utf.zig:1>", zero, .{ .start = 4, .end = 4 });
    const file = try v.current();
    try t.expect(file != w and file.indent == null);
    try t.expectEqual(1, file.column);
    try t.expectEqual(0, file.dot.start);
    try t.expectEqual(std.mem.findScalar(u8, file.doc.body.items, '\n').? + 1, file.dot.end);
    v.activate(w.id);
    const name = "src/utf.zig";
    const end = Range{ .start = name.len, .end = name.len };
    try v.headerLook(1, name ++ "suffix", .{ .start = 0, .end = name.len }, end);
    try t.expectEqual(file.id, v.focus);
    try v.headerLook(0, "http://example.invalid/x.", zero, zero);
    const url = try v.current();
    try t.expect(std.mem.endsWith(u8, url.tag.items[0..url.name_len], "example.invalid/x"));
}

test "Acme ownerless row commands highlight on sweep, cancel on B3, and fire only on B2 release" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    try h.headers[0].init(a, "echo row");
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 400), draw.XRGB32), .top = font.height + 1, .ncol = 0 };
    defer v.target.deinit();
    try v.paint();
    for ([_]bool{ true, false }) |cancel| {
        try v.mouse(.{ .buttons = 2, .x = 17, .y = 2, .time = 1 });
        try v.mouse(.{ .buttons = 2, .x = 180, .y = 2, .time = 2 });
        try v.paint();
        try t.expectEqual(0xaa0000, v.target.pixel(draw.Pt(18, 0)));
        try t.expectEqualStrings("", v.warning);
        if (cancel) {
            try v.mouse(.{ .buttons = 6, .x = 180, .y = 2, .time = 3 });
        } else {
            // A 2-1 chord ends the sweep even when there is no argument.
            try v.mouse(.{ .buttons = 3, .x = 180, .y = 2, .time = 3 });
            try v.paint();
            try t.expect(v.target.pixel(draw.Pt(18, 0)) != 0xaa0000);
            try v.mouse(.{ .buttons = 2, .x = 17, .y = 2, .time = 4 });
            try t.expectEqual("echo row".len, v.header_sweep.?.point);
            try v.mouse(.{ .buttons = 6, .x = 17, .y = 2, .time = 5 });
        }
        try v.mouse(.{ .buttons = 0, .x = 180, .y = 2, .time = 6 });
        try t.expectEqualStrings(if (cancel) "" else "NoCommandEnvironment", v.warning);
        try t.expectEqual(0, h.windows.items.len);
    }
}

test "Acme keyboard distinguishes tag buttons, dividers and the partial bottom row" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "hello\n");
    const Key = struct { x: i32, y: i32, code: u32 };
    for ([_]Key{
        .{ .x = 13, .y = 38, .code = 'a' },
        .{ .x = 3, .y = 38, .code = 'b' },
        .{ .x = 270, .y = 49, .code = 'c' },
        .{ .x = 250, .y = 299, .code = 'd' },
        .{ .x = 3, .y = 299, .code = 'e' },
        .{ .x = 240, .y = 75, .code = 'f' },
    }) |k| {
        v.pointer = draw.Pt(k.x, k.y);
        try v.typeKey(k.code);
    }
    try t.expect(std.mem.endsWith(u8, w.tag.items, " Look a"));
    try t.expectEqualStrings("cefhello\n", w.doc.body.items);
    for (0..2) |index| {
        const y: i32 = if (index == 0) 0 else v.headerHeight(0);
        v.pointer = draw.Pt(3, y + 4);
        try v.typeKey('g');
        v.pointer = draw.Pt(80, y + font.height);
        try v.typeKey('h');
        try t.expect(std.mem.endsWith(u8, h.headers[index].contents(index), "g"));
    }
}

test "Acme keyboard follows the pointer across text objects unless -b is set" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    v.ncol = 2;
    const first = try v.newWindow();
    v.selected = 1;
    const second = try v.newWindow();
    const y = 3 * v.top + 4;
    try v.mouse(.{ .buttons = 0, .x = 200, .y = y, .time = 0 });
    try v.typeKey('a');
    try t.expectEqualStrings("a", first.doc.body.items);
    try v.mouse(.{ .buttons = 0, .x = 450, .y = y - v.top, .time = 1 });
    try v.typeKey('t');
    try t.expect(std.mem.endsWith(u8, second.tag.items, "t"));
    try v.mouse(.{ .buttons = 0, .x = 450, .y = y, .time = 2 });
    try v.typeKey('b');
    try t.expectEqualStrings("b", second.doc.body.items);
    h.click_focus = true;
    try v.mouse(.{ .buttons = 0, .x = 200, .y = y, .time = 3 });
    try v.typeKey('c');
    try t.expectEqualStrings("bc", second.doc.body.items);
    h.click_focus = false;
    try v.mouse(.{ .buttons = 0, .x = 5, .y = y - v.top, .time = 4 });
    try v.typeKey('x');
    try t.expectEqualStrings("bc", second.doc.body.items);
    try v.mouse(.{ .buttons = 0, .x = 200, .y = 5, .time = 5 });
    try v.typeKey('r');
    try t.expect(std.mem.endsWith(u8, h.headers[0].contents(0), "r"));
}

test "Acme Undo groups typed runs and Redo selects the restored UTF-8 text" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.clip.deinit(a);
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    w.readers = 1;
    for ("abcd\nxy") |ch| try v.key(ch);
    try v.key(8);
    try v.key('β');
    try t.expectEqual(2, w.doc.revision);
    try t.expect(std.mem.find(u8, w.events.items, "KD6 7") != null);
    try v.key(26);
    try t.expectEqualStrings("abcd\n", w.doc.body.items);
    try v.key(25);
    try t.expectEqualStrings("xβ", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key('k');
    try v.key(26);
    try t.expectEqualStrings("xβ", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    try v.key(26);
    try t.expect(!w.doc.dirty);
    try v.key('x');
    try v.key(8);
    try t.expect(!w.doc.dirty);
    w.readers = 0;
    for (0..1025) |_| try w.replace(&h, zero, "x");
    for (0..1025) |_| try w.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);
}

test "Acme 9P writes preserve absolute rune anchors and commit typing independently" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    defer v.clip.deinit(a);
    for ([_]struct { addr: ?Str = null, control: ?Str = null, data: ?Str = null, selection: Str, undo: ?Str = null }{
        .{ .addr = "#1", .selection = "xyz", .undo = "rowxy" },
        .{ .control = "limit=addr", .selection = "xyz", .undo = "rowxy" },
        .{ .control = "addr=dot", .selection = "xyz", .undo = "row" },
        .{ .control = "clean", .selection = "z", .undo = "row" },
        .{ .addr = "#1", .control = "dot=addr", .selection = "o" },
        .{ .addr = "#1", .data = "ξ", .selection = "wxyz" },
        .{ .addr = "#1,#3", .data = "ξ", .selection = "yz" },
    }) |case| {
        const w = try v.newWindow();
        try w.replace(&h, zero, "row");
        try v.key('x');
        try v.key('y');
        if (case.addr) |addr| try w.write(&h, .addr, addr);
        if (case.control) |ctl| try w.control(&h, ctl);
        if (case.data) |data| try w.write(&h, .data, data);
        try v.key('z');
        try v.key(27);
        try t.expectEqualStrings(case.selection, w.doc.body.items[w.dot.start..w.dot.end]);
        if (case.undo) |undo| {
            try v.key(26);
            try t.expectEqualStrings(undo, w.doc.body.items);
        }
    }

    const w = try v.newWindow();
    try w.replace(&h, zero, "row");
    try v.key('x');
    try v.key('y');
    try w.write(&h, .addr, "#0,#2");
    try w.control(&h, "dot=addr");
    try v.key(27);
    try t.expectEqualStrings("wxy", w.doc.body.items);
    try t.expectEqual(zero, w.dot);
}

test "Acme typing separates committed history from the Escape selection" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    const w = try v.newWindow();
    var s = Session{ .h = &h };
    defer s.reset();
    var fid = Fid{ .node = .{ .kind = .body, .id = w.id } };
    const body = XWindow.Mouse{ .buttons = 0, .x = 40, .y = v.bodyArea(0, w).min.y + 5, .time = 1 };
    try v.mouse(body);
    try v.typeKey('a');
    try v.typeKey('β');
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 256 });
    try v.typeKey('x');
    try v.typeKey(8);
    try t.expect(!v.hasTyping(w));
    try v.typeKey('z');
    try v.typeKey(27);
    try t.expectEqualStrings("aβz", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.typeKey(0xf011);
    try t.expectEqualStrings("aβz", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.typeKey(0xf012);
    try t.expectEqualStrings("aβz", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    try t.expectEqualStrings("aβ", w.doc.body.items);

    try v.typeKey('i');
    try v.mouse(.{ .buttons = 0, .x = 55, .y = body.y, .time = 2 });
    try v.typeKey('j');
    try v.mouse(.{ .buttons = 0, .x = 40, .y = v.slot(0, w).min.y + 3, .time = 3 });
    try v.mouse(body);
    try v.typeKey('k');
    try v.key(26);
    try t.expectEqualStrings("aβij", w.doc.body.items);
    try v.key(26);
    try t.expectEqualStrings("aβ", w.doc.body.items);
}

test "Acme Ctrl-W stops at nonbreaking spaces and discards erased pending input" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.replace(&h, zero, "abc\u{a0}def");
    try v.typeKey('λ');
    try v.typeKey(23);
    try t.expectEqualStrings("abc\u{a0}", w.doc.body.items);
    try v.key(26);
    try t.expectEqualStrings("abc\u{a0}def", w.doc.body.items);
    try t.expectEqualStrings("def", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqual("a\u{90}".len, View.eraseStart("a\u{90}x", "a\u{90}x".len, 23));
    try t.expectEqual(1, View.arrowPosition("aλb", .{ .start = 3, .end = 4 }, false).?);
}

test "Put confirms only the last observed disk version, accepts touches and recreates a removed file" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "disk" });
    const w = try h.create(path);
    try w.write(&h, .body, "local");
    try t.expectError(error.PathAlreadyExists, w.putFile(&h));
    try w.putFile(&h);
    w.doc.stamp.?.stamp.mtime -= 1;
    try w.write(&h, .body, "!");
    try w.putFile(&h);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "external" });
    try t.expectError(error.FileChanged, w.putFile(&h));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "external again" });
    try t.expectError(error.FileChanged, w.putFile(&h));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("external again", try tmp.dir.readFile(t.io, "file", &buf));
    try w.putFile(&h);
    try t.expectEqualStrings("local!", try tmp.dir.readFile(t.io, "file", &buf));
    try tmp.dir.deleteFile(t.io, "file");
    try w.putFile(&h);
    try t.expectEqualStrings("local!", try tmp.dir.readFile(t.io, "file", &buf));
}

test "Put remembers unread files and the original contents across warnings" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const w = try h.create(path);
    try w.write(&h, .body, "local");
    h.log_readers = 1;
    for ([_]Str{ "one", "another" }) |bytes| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = bytes });
        try t.expectError(error.PathAlreadyExists, w.putFile(&h));
        try t.expect(std.mem.startsWith(u8, h.log_entries.items[h.log_entries.items.len - 1].text, "1 put "));
    }
    try w.putFile(&h);
    try w.write(&h, .body, "!");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "changed" });
    try t.expectError(error.FileChanged, w.putFile(&h));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "local" });
    try w.putFile(&h);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("local!", try tmp.dir.readFile(t.io, "file", &buf));

    const part = Range{ .start = 0, .end = 2 };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "external" });
    try t.expectError(error.FileChanged, View.writeEdit(&h, w, part, path));
    try t.expectEqualStrings("external", try tmp.dir.readFile(t.io, "file", &buf));
    try View.writeEdit(&h, w, part, path);
    try t.expectEqualStrings("lo", try tmp.dir.readFile(t.io, "file", &buf));
}

test "Putall commits pending typing even before the dirty flag is set" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const w = try h.create(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "disk" });
    try w.getFile(&h);
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    defer h.editor = null;
    w.dot = .{ .start = 4, .end = 4 };
    try v.typeKey('!');
    try t.expect(v.hasTyping(w));
    w.doc.dirty = false;
    try v.execute(w, "Putall");
    try t.expect(!v.hasTyping(w));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("disk!", try tmp.dir.readFile(t.io, "file", &buf));
    try v.typeKey('β');
    try v.key(26);
    try t.expectEqualStrings("disk!", w.doc.body.items);
    try t.expect(!w.modified());
    try v.key(26);
    try t.expectEqualStrings("disk", w.doc.body.items);
    try t.expect(!w.modified() and w.dirty);
}

test "Putall uses the shared modified flag restored by Undo across Zerox views" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    for ([_]bool{ false, true }) |saved| {
        var h = Host{ .a = a, .io = t.io, .user = "test" };
        defer h.deinit();
        var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "disk" });
        const w = try h.create(path);
        try w.getFile(&h);
        const peer = try h.zerox(w);
        try w.write(&h, .body, "a");
        if (saved) {
            try peer.control(&h, "put");
        } else {
            try w.control(&h, "clean");
            try peer.control(&h, "dirty");
            try peer.write(&h, .body, "b");
        }
        try w.history(&h, false);
        try t.expectEqual(saved, w.dirty);
        try t.expectEqual(saved, peer.dirty);
        try t.expectEqual(!saved, w.modified());
        try v.execute(peer, "Putall");
        var buf: [64]u8 = undefined;
        try t.expectEqualStrings("diska", try tmp.dir.readFile(t.io, "file", &buf));
        try t.expectEqualStrings(if (saved) "disk" else "diska", w.doc.body.items);
        try peer.history(&h, true);
        try t.expectEqual(!saved, peer.modified());
    }
}

test "Putall skips absent, guide and event-client files and cannot acknowledge its own warning" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    for ([_]Str{ "guide", "client", "file", "changed", "missing" }) |file| {
        const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, file });
        defer a.free(path);
        const w = try h.create(path);
        if (!eq(file, "missing")) {
            try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "disk" });
            try w.getFile(&h);
        }
        if (eq(file, "client")) w.readers = 1;
        try w.write(&h, .body, "!");
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "changed", .data = "external" });
    _ = try h.zerox(h.get(4).?);
    try v.execute(h.get(1).?, "Putall");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("disk!", try tmp.dir.readFile(t.io, "file", &buf));
    try t.expectEqualStrings("disk", try tmp.dir.readFile(t.io, "guide", &buf));
    try t.expectEqualStrings("disk", try tmp.dir.readFile(t.io, "client", &buf));
    try t.expectEqualStrings("external", try tmp.dir.readFile(t.io, "changed", &buf));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "missing", .{}));
}

test "Acme overtyping a chord paste separates the cut on the second key" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    try v.clip.write(a, "xyz");
    try v.mouseChord(5);
    try t.expectEqualStrings("xyz", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key('α');
    try v.key('β');
    try v.key(26);
    try t.expectEqualStrings("", w.doc.body.items);
    try t.expectEqual(zero, w.dot);
    try v.key(26);
    try t.expectEqualStrings("xyz", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(25);
    try t.expectEqualStrings("", w.doc.body.items);
    try v.key(25);
    try t.expectEqualStrings("αβ", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key('z');
    try v.key(26);
    try t.expectEqualStrings("αβ", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key('z');
    try v.key(27);
    try t.expectEqualStrings("z", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(26);
    try t.expectEqualStrings("", w.doc.body.items);
    try v.key(26);
    try t.expectEqualStrings("αβ", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme keyboard paste and Escape preserve the mouse target while Copy changes the chord argument" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 2400, 600), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    const source = try v.newWindow();
    try source.doc.body.appendSlice(a, "mouse");
    source.dot = .{ .start = 0, .end = 5 };
    v.selection_owner = source.id;
    const other = try v.newWindow();
    try v.clip.write(a, "pasted");
    try v.typeKey(0xf100 + 'v');
    try t.expectEqualStrings("pasted", other.doc.body.items[other.dot.start..other.dot.end]);
    try t.expectEqual(source.id, View.Argument.capture(&v).?.id);
    try v.typeKey('λ');
    try v.typeKey(27);
    try t.expectEqualStrings("λ", other.doc.body.items[other.dot.start..other.dot.end]);
    try t.expectEqual(source.id, View.Argument.capture(&v).?.id);
    try v.typeKey(0xf100 + 'c');
    try t.expectEqual(other.id, View.Argument.capture(&v).?.id);

    v.addColumn();
    v.addColumn();
    try h.headers[2].init(a, "New Paste");
    h.headers[2].dot = .{ .start = 4, .end = 9 };
    v.focusHeader(2);
    try v.typeKey(0xf100 + 'c');
    try t.expectEqualStrings("Paste", try v.clip.read(a));
    v.dragColumn(1, 2200);
    try t.expectEqual(3, View.Argument.capture(&v).?.header.?);
    try v.deleteColumn(1);
    try t.expectEqual(2, View.Argument.capture(&v).?.header.?);
    try v.deleteColumn(1);
    try t.expect(View.Argument.capture(&v) == null);
    try v.headerCommand(0, "Snarf", null);
    try t.expectEqualStrings("mouse", try v.clip.read(a));
}

test "Acme overtyping snarfs, Paste selects, Backspace and Escape cut" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    try w.replace(&h, zero, "aβword");
    w.dot = .{ .start = 3, .end = 7 };
    try v.key('z');
    try t.expectEqualStrings("word", try v.clip.read(a));
    try v.key(22);
    try t.expectEqualStrings("aβzword", w.doc.body.items);
    try t.expectEqualStrings("word", w.doc.body.items[w.dot.start..w.dot.end]);
    try v.key(8);
    try t.expectEqualStrings("aβ", w.doc.body.items);
    try t.expectEqualStrings("word", try v.clip.read(a));
    try v.key('ψ');
    try v.key(27);
    try v.key(27);
    try t.expectEqualStrings("aβ", w.doc.body.items);
    try t.expectEqualStrings("ψ", try v.clip.read(a));
}

test "Acme X filters run in sequence and undo across all matching files" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const x = try h.create("first");
    const y = try h.create("second");
    try x.doc.body.appendSlice(a, "one\nend");
    try y.doc.body.appendSlice(a, "two\nend");
    try v.editCommand(x, ",{\n1|tr a-z A-Z\n2|tr e E\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("ONE\nEnd", x.doc.body.items);
    try x.history(&h, false);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try v.editCommand(x, ",{\n1>cat\n1|tr a-z A-Z\n1>cat\n2<echo other\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("ONE\nother\n", x.doc.body.items);
    try t.expectEqualStrings("one\none\n", h.get(h.error_window.?).?.doc.body.items);
    try x.history(&h, false);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try v.editCommand(x, "X/first|second/ 1|printf '%s' $winid");
    try h.commands.await(t.io);
    try t.expectEqualStrings("1end", x.doc.body.items);
    try t.expectEqualStrings("2end", y.doc.body.items);
    try x.history(&h, false);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try t.expectEqualStrings("two\nend", y.doc.body.items);
    try v.editCommand(x, "X/first|second/ 1|echo changed; test $winid = 1");
    try h.commands.await(t.io);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try t.expectEqualStrings("two\nend", y.doc.body.items);
    try t.expect(x.edit_output == null and y.edit_output == null and h.running == null);
}

test "Acme X reads each document's relative file before applying any changes" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    try tmp.dir.createDir(t.io, "sub", .default_dir);
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "first" });
    defer a.free(path);
    const second = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "sub", "second" });
    defer a.free(second);
    const x = try h.create(path);
    const y = try h.create(second);
    try x.doc.body.appendSlice(a, "one\nend");
    try y.doc.body.appendSlice(a, "two\nend");
    const script = "X/first|second/ 1r source";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "source", .data = "abc\n" });
    try t.expectError(error.FileNotFound, v.editCommand(x, script));
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sub/source", .data = "λ\n" });
    try v.editCommand(x, script);
    try t.expectEqualStrings("abc\nend", x.doc.body.items);
    try t.expectEqualStrings("λ\nend", y.doc.body.items);
    try y.history(&h, false);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try t.expectEqualStrings("two\nend", y.doc.body.items);
    try v.editCommand(x, "X/first|second/ 1w exported");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("one\n", try tmp.dir.readFile(t.io, "exported", &buf));
    try t.expectEqualStrings("two\n", try tmp.dir.readFile(t.io, "sub/exported", &buf));
    try v.editCommand(x, ",{\n2w bottom\n1w top\n}");
    try t.expectEqualStrings("one\n", try tmp.dir.readFile(t.io, "top", &buf));
    try t.expectEqualStrings("end", try tmp.dir.readFile(t.io, "bottom", &buf));
    try t.expectError(error.FileNotFound, v.editCommand(x, ",{\n1r source\n2r absent\n}"));
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try v.editCommand(x, ",{\n1r source\n2r sub/source\n}");
    try t.expectEqualStrings("abc\nλ\n", x.doc.body.items);
    try x.history(&h, false);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try v.editCommand(x, ",{\n1r source\n1w original\n2r original\n}");
    try t.expectEqualStrings("abc\none\n", x.doc.body.items);
    try x.history(&h, false);
    try t.expectEqualStrings("one\nend", x.doc.body.items);
    try v.editCommand(x, "X/first|second/ e source");
    try t.expectEqualStrings("abc\n", x.doc.body.items);
    try t.expectEqualStrings("λ\n", y.doc.body.items);
    try x.history(&h, false);
    try t.expectEqualStrings(path, try x.path());
    try t.expectEqualStrings(second, try y.path());
    try t.expectEqualStrings("two\nend", y.doc.body.items);
    try y.history(&h, true);
    try t.expectEqualStrings("abc\n", x.doc.body.items);
    const unnamed = try h.create("");
    try unnamed.doc.body.appendSlice(a, "first\nlast\n");
    const save = try std.fmt.allocPrint(a, "{{1w {s}\n2r\n}}", .{path});
    defer a.free(save);
    try v.editCommand(unnamed, save);
    try t.expectEqualStrings("first\nfirst\n", unnamed.doc.body.items);
    try t.expectEqualStrings("first", std.fs.path.basename(try unnamed.path()));
}

test "Acme chorded Get and Put use the argument directory and protect the relative tag" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const root = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(root);
    const tag = try std.fs.path.join(a, &.{ root, "file" });
    defer a.free(tag);
    const source_tag = try std.fs.path.join(a, &.{ root, "src", "notes" });
    defer a.free(source_tag);
    try tmp.dir.createDir(t.io, "src", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "disk" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "copy", .data = "untouched" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/input", .data = "source" });
    const w = try h.create(tag);
    try w.getFile(&h);
    const source = try h.create(source_tag);
    try source.write(&h, .body, "input:1 copy");
    source.dot = .{ .start = 0, .end = 7 };
    v.selection_owner = source.id;
    const input = try View.Argument.capture(&v).?.resolve(&v);
    defer input.deinit(a);
    try v.executeArgument(w, "Get copy", input);
    try t.expectEqualStrings("source", w.doc.body.items);
    source.dot = .{ .start = 8, .end = 12 };
    const copy = try View.Argument.capture(&v).?.resolve(&v);
    defer copy.deinit(a);
    try v.executeArgument(w, "Put file", copy);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("source", try tmp.dir.readFile(t.io, "src/copy", &buf));
    try t.expectEqualStrings("untouched", try tmp.dir.readFile(t.io, "copy", &buf));
    try t.expect(w.doc.dirty);
    try v.executeArgument(w, "Put copy", .{ .text = "", .location = "", .source = source });
    try t.expectEqualStrings("untouched", try tmp.dir.readFile(t.io, "copy", &buf));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "src/notes", .{}));

    // A selected unresolved path containing a slash is used as-is.
    const raw = try std.fs.path.join(a, &.{ root, "unresolved" });
    defer a.free(raw);
    try v.executeArgument(w, "Put copy", .{ .text = raw, .location = "", .source = source });
    try t.expectEqualStrings("source", try tmp.dir.readFile(t.io, "unresolved", &buf));

    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "external" });
    try v.selectedCommand(w, "Put ./file");
    try t.expectEqualStrings("external", try tmp.dir.readFile(t.io, "file", &buf));
    try t.expect(w.doc.dirty);
    try v.selectedCommand(w, "Put file");
    try t.expectEqualStrings("source", try tmp.dir.readFile(t.io, "file", &buf));
    try t.expect(!w.doc.dirty);
    try v.selectedCommand(w, "Get file");
    try t.expect(!w.doc.dirty);
}

test "Acme ctl get resets shared history but preserves each Zerox Put sequence" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    for ([_]bool{ true, false }) |save_first| {
        var h = Host{ .a = a, .io = t.io, .user = "test" };
        defer h.deinit();
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "abcλ\nrow\n" });
        const w = try h.create(path);
        try w.getFile(&h);
        try w.write(&h, .body, "a");
        if (save_first) try w.control(&h, "put");
        const peer = try h.zerox(w);
        if (!save_first) try w.control(&h, "put");
        try w.write(&h, .addr, "#1,#4");
        try w.control(&h, "dot=addr");
        try peer.write(&h, .addr, "#6,#8");
        try peer.control(&h, "dot=addr");
        const fresh = "abcλdef\nworld\n";
        try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = fresh });
        try peer.control(&h, "get");
        try w.history(&h, false);
        try t.expectEqualStrings(fresh, w.doc.body.items);
        try t.expectEqualStrings("bcλ", fresh[w.dot.start..w.dot.end]);
        try t.expectEqualStrings("or", fresh[peer.dot.start..peer.dot.end]);
        for ([_]*Window{ w, peer }) |view| {
            try view.syncMenu(&h);
            try t.expect(!view.dirty and !view.modified());
            try t.expectEqual(view == w or !save_first, std.mem.find(u8, view.tag.items, " Put |") != null);
        }
        try peer.write(&h, .body, "t");
        try w.history(&h, false);
        try t.expectEqualStrings(fresh, w.doc.body.items);
        try t.expect(!w.modified() and w.dirty);
        try t.expectEqual(!save_first, peer.dirty);
        try w.control(&h, "put");
        try t.expect(!w.dirty and !peer.dirty);
    }
}

test "Acme Get ignores closed Zerox views and resets shared Undo and Redo" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "initial text" });
    const w = try h.create(path);
    try w.getFile(&h);
    const peer = try h.zerox(w);
    const closed = try h.zerox(w);
    closed.dot = .{ .start = 10, .end = 12 };
    closed.origin = 9;
    try closed.control(&h, "del");
    try w.replace(&h, .{ .start = 0, .end = 12 }, "aλb");
    try w.write(&h, .body, "!");
    try peer.history(&h, false);
    try t.expectEqualStrings("aλb", w.doc.body.items);
    try t.expectError(error.Dirty, peer.getFile(&h));
    try t.expectEqual(1, w.doc.revision);
    try t.expectEqual(2, w.doc.changes.items.len);
    try w.write(&h, .addr, "#1,#2");
    try peer.write(&h, .addr, "#2,#3");
    try peer.control(&h, "limit=addr");
    for ([_]*Window{ w, peer }) |win| {
        try win.syncMenu(&h);
        win.tag_dot = zero;
    }
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "λx🦊" });
    try peer.getFile(&h);
    try t.expectEqual(Range{ .start = 2, .end = 3 }, w.address());
    try t.expectEqual(Range{ .start = 3, .end = 7 }, peer.address());
    try t.expectEqual(3, peer.search_limit.?);
    for ([_]*Window{ w, peer }) |win| {
        try win.syncMenu(&h);
        try t.expectEqual(Range{ .start = win.tag.items.len, .end = win.tag.items.len }, win.tag_dot);
        try t.expect(!win.dirty and !win.modified());
        try win.history(&h, false);
        try win.history(&h, true);
        try t.expectEqualStrings("λx🦊", win.doc.body.items);
    }
    try w.write(&h, .body, "!");
    try peer.history(&h, false);
    try t.expectEqualStrings("λx🦊", w.doc.body.items);
    try t.expect(!w.dirty and !peer.dirty);
}

test "Acme Get refuses directories with multiple windows before resetting history" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const w = try h.create(path);
    try w.write(&h, .body, "edited");
    const peer = try h.zerox(w);
    try tmp.dir.createDir(t.io, "file", .default_dir);
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    try v.execute(w, "Get");
    try v.execute(w, "Get");
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, " is a directory; can't read with multiple windows on it\n"));
    try t.expectEqualStrings("edited", peer.doc.body.items);
    try peer.history(&h, false);
    try t.expectEqualStrings("", w.doc.body.items);
}

test "Acme ctl get of a missing file keeps the 9P address and allows recovery" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const text = "αβγ\nrow\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = text });
    const w = try h.create(path);
    try w.getFile(&h);
    const peer = try h.zerox(w);
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .id = w.id, .kind = .ctl }, .mode = 1 };
    try w.write(&h, .addr, "#1,#3");
    try s.control(&ctl, w, "dot=addr\ndirty");
    try tmp.dir.deleteFile(t.io, "file");
    try s.control(&ctl, w, "get");
    try t.expectEqualStrings(text, w.doc.body.items);
    try t.expectEqualStrings("βγ", w.doc.body.items[w.dot.start..w.dot.end]);

    w.readers = 1;
    try s.control(&ctl, w, "get");
    try t.expectEqualStrings("", peer.doc.body.items);
    try t.expectEqual(zero, w.dot);
    try t.expect(!w.dirty and !peer.dirty and !w.doc.dirty);
    try t.expect(std.mem.startsWith(u8, w.events.items, "FD0 8 0 0 \n"));
    try t.expectError(error.Address, w.dataAddress(false));
    try t.expect(std.mem.find(u8, h.get(h.error_window.?).?.doc.body.items, "can't open") != null);
    try w.history(&h, false);
    try t.expectEqualStrings(text, peer.doc.body.items);
    try t.expect(w.dirty);
}

test "Acme Get repositions each view and named Get and Put preserve the original file identity" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "abc\nλxx\nend" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "other", .data = "alternate" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "copy", .data = "existing copy" });
    const w = try h.create(path);
    try w.getFile(&h);
    const peer = try h.zerox(w);
    w.dot = .{ .start = 6, .end = 8 };
    w.origin = 4;
    peer.dot = .{ .start = 9, .end = 12 };
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "longer\nzxx\nhi" });
    try w.getFile(&h);
    try t.expectEqual(7, w.origin);
    try t.expectEqualStrings("xx", w.doc.body.items[w.dot.start..w.dot.end]);
    try t.expectEqualStrings("hi", w.doc.body.items[peer.dot.start..peer.dot.end]);
    const saved = w.doc.stamp;
    try v.selectedCommand(w, "Get other");
    try t.expect(w.doc.dirty and std.meta.eql(saved, w.doc.stamp));
    try t.expectEqualStrings("alternate", peer.doc.body.items);
    try t.expectEqual(zero, w.dot);
    try v.selectedCommand(w, "Put copy");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("alternate", try tmp.dir.readFile(t.io, "copy", &buf));
    try t.expectEqualStrings(path, try w.path());
    try t.expect(w.doc.dirty and std.meta.eql(saved, w.doc.stamp));
    try w.putFile(&h);
    try t.expectEqualStrings("alternate", try tmp.dir.readFile(t.io, "file", &buf));
    try v.selectedCommand(w, "Get missing");
    try t.expectEqualStrings("", peer.doc.body.items);
    try t.expect(w.doc.dirty);
    try w.history(&h, false);
    try t.expectEqualStrings("alternate", peer.doc.body.items);
    try t.expect(!w.doc.dirty);
    try tmp.dir.deleteFile(t.io, "file");
    try v.execute(w, "Get");
    try t.expectEqualStrings("", peer.doc.body.items);
    try t.expect(!w.doc.dirty);
    try w.history(&h, false);
    try t.expectEqualStrings("alternate", peer.doc.body.items);
    try t.expect(w.doc.dirty);
}

test "Acme Get elides NUL, replaces malformed UTF-8, and compares the original disk bytes until Put" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const bytes = "A\x00B\xffC\n";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = bytes });
    const w = try h.create(path);
    try w.getFile(&h);
    try t.expect(!w.doc.dirty);
    try t.expectEqualStrings("AB�C\n", w.doc.body.items);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, ": NUL bytes elided\n"));
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings(bytes, try tmp.dir.readFile(t.io, "file", &buf));
    w.doc.stamp.?.stamp.mtime -= 1;
    try w.putFile(&h);
    try t.expectEqualStrings("AB�C\n", try tmp.dir.readFile(t.io, "file", &buf));
}

test "Acme ctl put across Zerox identifies trim events and shares the retry" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test", .autoindent = true };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const original = "aλ  \nxx\t\nend  ";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = original });
    const w = try h.create(path);
    try w.getFile(&h);
    const peer = try h.zerox(w);
    w.readers = 1;
    peer.readers = 1;
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = "external\n" });
    var s = Session{ .h = &h };
    defer s.reset();
    var ctl = Fid{ .node = .{ .kind = .ctl, .id = peer.id }, .mode = 1 };
    try s.control(&ctl, peer, "put");
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings("external\n", try tmp.dir.readFile(t.io, "file", &buf));
    try t.expect(w.dirty and peer.dirty);
    try t.expectEqualStrings("aλ\nxx\nend", w.doc.body.items);
    ctl.node.id = w.id;
    try s.control(&ctl, w, "put");
    try t.expectEqualStrings("aλ\nxx\nend", try tmp.dir.readFile(t.io, "file", &buf));
    for ([_]*Window{ w, peer }) |view| {
        try t.expect(!view.dirty);
        try t.expectEqualStrings("FD12 14 0 0 \nFD7 8 0 0 \nFD2 4 0 0 \n", view.events.items);
    }
    try peer.history(&h, false);
    try t.expectEqualStrings(original, w.doc.body.items);
    try t.expect(w.dirty and peer.dirty);
}

test "Acme autoindent Put trims spaces and tabs as one undo group and keeps line endings" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .a = a, .io = t.io, .user = "test", .autoindent = true };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "file" });
    defer a.free(path);
    const original = " spaces   \nxx\t\t\n \r\nend  ";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "file", .data = original });
    const w = try h.create(path);
    try w.getFile(&h);
    try w.putFile(&h);
    try t.expectEqualStrings(" spaces\nxx\n\r\nend", w.doc.body.items);
    try t.expect(!w.doc.dirty);
    try w.history(&h, false);
    try t.expectEqualStrings(original, w.doc.body.items);
    try t.expect(!w.modified() and w.dirty);
    w.indent = false;
    try w.putFile(&h);
    var buf: [64]u8 = undefined;
    try t.expectEqualStrings(original, try tmp.dir.readFile(t.io, "file", &buf));
}

test "Acme directory +Errors is shared by command output and the source window, independent of console warnings" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test", .visible_columns = 3 };
    defer h.deinit();
    const path = try std.fs.path.join(a, &.{ "folder", "file" });
    defer a.free(path);
    const log = try std.fs.path.join(a, &.{ "folder", "+Errors" });
    defer a.free(log);
    const owner = try h.create(path);
    try owner.addInclude(&h, ".");
    try h.output(owner.id, "window error\n");
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings(log, try messages.path());
    try t.expectEqual(2, messages.column);
    try t.expect(!messages.file_menu);
    try t.expectEqual(1, messages.includes.items.len);
    try h.output(0, "warning\n");
    const console = h.get(h.error_window.?).?;
    try t.expectEqualStrings("+Errors", try console.path());
    var job = Command{ .host = &h, .id = owner.id, .output_dir = "folder" };
    defer job.arena.deinit();
    try owner.control(&h, "name elsewhere");
    try job.publish(.{ .out = "command\n", .success = true });
    try t.expectEqualStrings("window error\ncommand\n", messages.doc.body.items);
    try t.expectEqualStrings("warning\n", console.doc.body.items);
}

test "Acme 2-1 expands an empty body dot and passes tag selections without an address" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.rename(a, "file");
    try w.write(&h, .body, "λ word def");
    w.dot = .{ .start = 4, .end = 4 };
    v.selection_owner = w.id;
    const body = try View.Argument.capture(&v).?.resolve(&v);
    defer body.deinit(a);
    try t.expectEqualStrings("word", body.text);
    try t.expectEqualStrings("file:#2,#6", body.location);
    v.selection_tag = true;
    w.tag_dot = .{ .start = 1, .end = 4 };
    const tag = View.Argument.capture(&v).?;
    const value = try tag.resolve(&v);
    defer value.deinit(a);
    try t.expectEqualStrings("ile", value.text);
    try t.expectEqualStrings("", value.location);
    w.tag_dot = zero;
    try t.expectError(error.SelectionChanged, tag.resolve(&v));
}

test "Acme 2-1 header arguments keep relative paths without a body address" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("one");
    try w.doc.body.appendSlice(a, "echo\n");
    w.readers = 1;
    for (0..2) |i| {
        try h.headers[i].init(a, "./src/utf.zig:2");
        h.headers[i].dot = .{ .start = 3, .end = 3 };
        v.selection_header = i;
        try v.actionWithArg(w, 'X', .{ .start = 1, .end = 1 }, false, View.Argument.capture(&v));
        try t.expectEqualStrings("MX1 1 10 0 \nMX0 4 0 4 echo\nMX0 0 0 11 src/utf.zig\nMX0 0 0 0 \n", w.events.items);
        w.events.clearRetainingCapacity();
    }
}

test "Acme external header commands export winid zero without an active window" {
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("winid", "inherited");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    const job = try Command.prepare(&h, null, "echo", null, null, null, .header, &.{}, null);
    defer job.discard();
    try t.expectEqualStrings("0", job.env.get("winid").?);
    try t.expect(job.env.get("samfile") == null);
}

test "Acme 2-1 passes resolved filenames with addresses in the original rune range" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 500), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create("one");
    try w.doc.body.appendSlice(a, "Undo\n./two:10\n./missing.txt\n");
    const path = try v.editPath(w, a, "two");
    defer a.free(path);
    _ = try h.create(path);
    v.selection_owner = w.id;
    w.readers = 1;
    for ([_]Range{ .{ .start = 8, .end = 8 }, .{ .start = 5, .end = 13 } }) |r| {
        w.dot = r;
        try v.actionWithArg(w, 'X', .{ .start = 1, .end = 1 }, false, View.Argument.capture(&v));
        const expected = try std.fmt.allocPrint(a, "MX0 0 0 {d} {s}\nMX0 0 0 10 one:#5,#13\n", .{ runes(path), path });
        defer a.free(expected);
        try t.expect(std.mem.endsWith(u8, w.events.items, expected));
        w.events.clearRetainingCapacity();
    }
    w.dot = .{ .start = 17, .end = 17 };
    const missing = try View.Argument.capture(&v).?.resolve(&v);
    defer missing.deinit(a);
    try t.expect(missing.path == null);
    try t.expectEqualStrings("missing", missing.text);
    try t.expectEqualStrings("one:#16,#23", missing.location);
}

test "Acme direct filters retain failed output, split UTF-8 and undo the whole replacement" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    const w = try h.create("file");
    try w.doc.body.appendSlice(a, "initial");
    w.dot = .{ .start = 0, .end = 4 };
    try Command.start(&h, w, "|printf first; printf second; exit 4", null, null);
    try h.commands.await(t.io);
    try t.expectEqualStrings("firstsecondial", w.doc.body.items);
    try t.expectEqualStrings("firstsecond", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.history(&h, false);
    try t.expectEqualStrings("initial", w.doc.body.items);
    var job = Command{ .host = &h, .id = w.id, .where = w.dot, .generation = w.doc.generation };
    try Command.streamSelection(&job, "");
    try t.expectEqualStrings("ial", w.doc.body.items);
    try Command.streamSelection(&job, "a\xce");
    try t.expectEqualStrings("aial", w.doc.body.items);
    try Command.streamSelection(&job, "\xb2");
    try t.expectEqualStrings("aβial", w.doc.body.items);
    try w.replace(&h, zero, "edited ");
    try Command.streamSelection(&job, "late");
    try t.expectEqualStrings("edited aβial", w.doc.body.items);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "late"));
}

test "Acme honors acmeshell, merges stderr with stdout, and reports command exit status" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    try env.put("acmeaddr", "inherited");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    const owner = try h.create("file");
    try Command.start(&h, owner, "echo one; echo two >&2; echo three; echo ${acmeaddr-none}; exit 4", null, null);
    try h.commands.await(t.io);
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("one\ntwo\nthree\nnone\necho: exit 4\n", messages.doc.body.items);
    try t.expectEqualStrings("echo: exit 4\n", messages.doc.body.items[messages.dot.start..messages.dot.end]);
    try t.expect(!messages.doc.dirty);
    try Command.startArg(&h, owner, "echo \"$acmeaddr\"", null, null, "other:#1,#2");
    try h.commands.await(t.io);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "other:#1,#2\n"));
    try t.expect(messages.doc.dirty);
    try t.expectEqual(messages.dot.start, messages.dot.end);

    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    try owner.doc.body.appendSlice(a, "echo first\necho second\n");
    try v.action(owner, 'X', .{ .start = 0, .end = owner.doc.body.items.len }, false);
    try h.commands.await(t.io);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "first\nsecond\n"));
    try v.executeArgument(owner, "echo", .{ .text = "argument one\nargument two", .location = "other:#2,#27" });
    try h.commands.await(t.io);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, "argument one\nargument two\n"));
    try v.executeArgument(owner, "Tab", .{ .text = "6", .location = "" });
    try t.expectEqual(6, owner.tabstop.?);
}
test "Acme 9P appends preserve tag typing and offscreen body selections" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    h.editor = &v;
    const w = try v.newWindow();
    v.tagging = true;
    v.cursor = w.tag.items.len;
    try v.typeKey('x');
    try v.typeKey('y');
    try w.write(&h, .tag, "Ωtail");
    try v.typeKey('z');
    try v.typeKey(27);
    try t.expectEqualStrings("xyz", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try v.typeKey('q');
    try t.expect(std.mem.endsWith(u8, w.tag.items, "qΩtail"));

    try w.replace(&h, zero, "first\nabcλ");
    w.frame_end = "first\n".len;
    w.dot = .{ .start = w.frame_end, .end = w.doc.body.items.len };
    try w.write(&h, .body, "tail");
    try t.expectEqualStrings("abcλ", w.doc.body.items[w.dot.start..w.dot.end]);

    w.frame_end = w.doc.body.items.len;
    w.dot.end = w.frame_end;
    const peer = try h.zerox(w);
    peer.dot = w.dot;
    try w.write(&h, .body, "more");
    try t.expectEqual(w.doc.body.items.len, w.dot.start);
    try t.expectEqual(w.dot.start, w.dot.end);
    try t.expectEqualStrings("abcλtail", peer.doc.body.items[peer.dot.start..peer.dot.end]);
}

test "Acme Escape keeps tag anchors across navigation and word deletion" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    // Row and column tags also work with no file window.
    for (0..2) |i| {
        v.focusHeader(i);
        for ([_]u32{ 'a', 'β', 'c', 0xf011, 27 }) |k| try v.typeKey(k);
        const dot = h.headers[i].dot;
        try t.expectEqualStrings("aβ", h.headers[i].contents(i)[dot.start..dot.end]);
        try v.typeKey(10);
        try t.expectEqual(dot, h.headers[i].dot);
        try v.typeKey('X');
        try t.expect(std.mem.endsWith(u8, h.headers[i].contents(i), "Xc"));
    }
    const w = try v.newWindow();
    v.tagging = true;
    v.cursor = w.tag.items.len;
    for ("xyz\nnext") |k| try v.typeKey(k);
    try v.typeKey(1);
    try v.typeKey(27);
    try t.expectEqualStrings("xyz\n", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try v.typeKey('X');
    try t.expect(std.mem.endsWith(u8, w.tag.items, "Xnext"));
    try v.typeKey(5);
    for (" p_q-zip!?") |k| try v.typeKey(k);
    try v.typeKey(23);
    try v.typeKey(0x80);
    try v.typeKey(27);
    try t.expectEqualStrings("Xnext p_q-", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try t.expect(!w.modified());
}

test "Acme file and header tags accept tabs but only file tags insert newlines" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    v.tagging = true;
    v.cursor = w.tag.items.len;
    w.tag_expanded = false;
    for ("file\tcmd\nabc") |c| try v.key(c);
    try t.expect(w.tag_expanded);
    try t.expect(std.mem.endsWith(u8, w.tag.items, "file\tcmd\nabc"));
    try v.key(23);
    try v.key(21);
    try t.expect(std.mem.endsWith(u8, w.tag.items, "file\tcmd"));
    try v.clip.write(a, "word abc\nsecon");
    try v.key(22);
    try t.expectEqualStrings("word abc\nsecon", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try v.key(0xf00d);
    try v.key(0xf018);
    try t.expectEqualStrings("word abc\nsecon", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    v.focusHeader(0);
    try v.key(10);
    try v.key(9);
    try v.key('λ');
    try t.expectEqualStrings(View.row_text ++ "\tλ", h.headers[0].contents(0));
    try t.expectEqualStrings("", w.doc.body.items);
}

test "Acme Kill targets its own live commands by basename and removes their row labels" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    {
        try h.mutex.lock(t.io);
        defer h.mutex.unlock(t.io);
        try Command.start(&h, null, "/bin/sleep 2", null, null);
        try t.expect(std.mem.startsWith(u8, h.headers[0].contents(0), "sleep Newcol"));
        try v.selectedCommand(null, "Kill sleep missing");
    }
    try h.commands.await(t.io);
    try t.expectEqualStrings(View.row_text, h.headers[0].contents(0));
    try t.expect(h.running == null and h.active_commands == 0);
    const errors = h.get(h.error_window.?).?;
    try t.expectEqualStrings("Kill: no process missing\nsleep: exit signal: kill\n", errors.doc.body.items);
}

test "Acme delegates B2 once per completed 9P event, accepting either click or expansion and rejecting stale text" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var s = Session{ .h = &h };
    defer s.reset();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "echo replay");
    w.dot = .{ .start = 0, .end = 11 };
    w.readers = 1;
    var fid = Fid{ .node = .{ .kind = .event, .id = w.id } };
    const click = Range{ .start = 2, .end = 2 };
    try v.action(w, 'X', click, false);
    try v.action(w, 'X', click, false);
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 2 });
    try w.write(&h, .event, "MX2 2\n");
    try v.replay();
    try t.expectEqual(0, v.entry.items.len);
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 1024 });
    try w.write(&h, .event, "KX2 2\n");
    try v.replay();
    try t.expectEqual(0, v.entry.items.len);
    for ([_]Str{ "MX2 2\n", "MX0 11\n" }) |line| {
        try w.write(&h, .event, line);
        try v.replay();
        try t.expectEqualStrings("echo replay", v.entry.items);
        v.entry.clearRetainingCapacity();
    }
    try w.write(&h, .event, "MX2 2\n");
    try v.replay();
    try t.expectEqual(0, v.entry.items.len);
    try v.action(w, 'X', click, false);
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 1024 });
    try w.write(&h, .event, "MX2 2\n");
    try w.replace(&h, w.dot, "echo stale!");
    try v.replay();
    try t.expectEqual(0, v.entry.items.len);
}

test "Acme B2 preserves whitespace events but skips blank commands with a chorded argument" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var session = Session{ .h = &h };
    defer session.reset();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    defer v.entry.deinit(a);
    const w = try h.create("one");
    try w.doc.body.appendSlice(a, "   \t\narg\n");
    w.readers = 1;
    const point = Range{ .start = 1, .end = 1 };
    w.dot = point;
    try v.action(w, 'X', point, false);
    try t.expectEqual(0, w.events.items.len);

    var fid = Fid{ .node = .{ .kind = .event, .id = w.id } };
    const blank = Range{ .start = 0, .end = 5 };
    w.dot = blank;
    try v.action(w, 'X', point, false);
    try t.expectEqualStrings("MX1 1 2 0 \nMX0 5 0 5    \t\n\n", w.events.items);
    _ = try session.read(&fid, &.{ .kind = .Tread, .count = 1024 });
    try w.write(&h, .event, "MX1 1\n");
    try v.replay();
    try t.expectEqualStrings("", v.warning);

    w.dot = .{ .start = 6, .end = 6 };
    v.selection_owner = w.id;
    const argument = View.Argument.capture(&v);
    try v.actionWithArg(w, 'X', blank, false, argument);
    try t.expectEqualStrings("MX0 5 8 5    \t\n\nMX0 0 0 3 arg\nMX0 0 0 9 one:#5,#8\n", w.events.items);
    _ = try session.read(&fid, &.{ .kind = .Tread, .count = 1024 });
    try w.write(&h, .event, "MX0 5\n");
    try v.replay();
    w.readers = 0;
    try v.actionWithArg(w, 'X', blank, false, argument);
    try t.expectEqualStrings("", v.warning);
    try t.expectEqualStrings("", v.entry.items);
    try t.expectEqual(0, h.active_commands);
}

test "Acme delegated Send and argument chords reuse the completed local gesture" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var s = Session{ .h = &h };
    defer s.reset();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    defer v.clip.deinit(a);
    const argument = try h.create("other");
    try argument.doc.body.appendSlice(a, "arg");
    argument.dot = .{ .start = 0, .end = 3 };
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "echo Send");
    w.dot = .{ .start = 0, .end = 4 };
    w.readers = 1;
    var fid = Fid{ .node = .{ .kind = .event, .id = w.id } };
    v.selection_owner = argument.id;
    const arg = View.Argument.capture(&v);
    try v.actionWithArg(w, 'X', w.dot, false, arg);
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 1024 });
    try w.write(&h, .event, "MX0 4\n");
    try v.replay();
    try t.expect(std.mem.startsWith(u8, v.entry.items, "echo "));
    try t.expect(std.mem.find(u8, v.entry.items, "arg") != null);
    try v.action(w, 'X', .{ .start = 5, .end = 9 }, false);
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 1024 });
    try w.write(&h, .event, "MX5 9\n");
    try v.replay();
    try t.expectEqualStrings("echo Sendecho\n", w.doc.body.items);
}

test "Acme double-click word boundaries and delimiter precedence match textdoubleclick" {
    // Text, click, selection start and end in rune offsets, as in text.c.
    const cases = [_]struct { Str, usize, usize, usize }{
        .{ "a_b—c!d", 3, 0, 5 },
        .{ "a!+b", 2, 2, 2 },
        .{ "α\u{a0}β", 1, 0, 1 },
        .{ "α\u{a0}β", 2, 2, 3 },
        .{ "A\u{82}B", 1, 0, 1 },
        .{ "(word", 1, 1, 1 },
        .{ "word)", 4, 4, 4 },
        .{ "«abc", 1, 1, 1 },
        .{ "\"λ", 1, 1, 1 },
        .{ "([)z]", 2, 2, 4 },
        .{ "x\"'ab\"", 2, 2, 5 },
        .{ "<>α λ</>", 2, 2, 5 },
        .{ "<>α λ</>", 5, 2, 5 },
        .{ "<a>z<</x/>tail", 3, 3, 5 },
        .{ "z\nq\n", 1, 0, 2 },
        .{ "z\nq\n", 4, 4, 4 },
    };
    for (cases) |case| {
        const text, const click, const start, const end = case;
        const got = View.doubleClick(text, advance(text, 0, click));
        try std.testing.expectEqual(advance(text, 0, start), got.start);
        try std.testing.expectEqual(advance(text, 0, end), got.end);
    }
}

test "Acme selects nested markup and guillemets in either direction" {
    for ([_]Str{ "<a>hey <b>yo</b><br/></a>", "«abc «xyz» def»" }, [_]Str{ "hey <b>yo</b><br/>", "abc «xyz» def" }) |text, content| {
        const i = std.mem.find(u8, text, content).?;
        for ([_]usize{ i, i + content.len }) |at| {
            const r = View.doubleClick(text, at);
            try std.testing.expectEqualStrings(content, text[r.start..r.end]);
        }
    }
}

test "Acme releasing Ctrl over a held paste button restores the paste" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    const y = v.bodyArea(0, w).min.y + 4;
    var buttons = @import("editorbuttons.zig").Buttons(XWindow.Mouse){};
    try v.clip.write(a, "abc");
    try v.mouse(buttons.track(.{ .buttons = 1, .x = View.gutter, .y = y, .time = 1 }));
    try v.mouse(buttons.track(.{ .buttons = 5, .x = View.gutter, .y = y, .time = 2 }));
    try t.expectEqualStrings("abc", w.doc.body.items);
    try v.mouse(buttons.modifier(2, true).?);
    try t.expectEqualStrings("", w.doc.body.items);
    try v.mouse(buttons.modifier(2, false).?);
    try t.expectEqualStrings("abc", w.doc.body.items);
    try t.expect(v.sweep == null);
    try v.mouse(buttons.track(.{ .buttons = 0, .x = View.gutter, .y = y, .time = 3 }));
}

test "Acme modifier taps chord during a held selection and never start Execute" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    defer v.clip.deinit(a);
    const keyboard = @import("keyboard.zig");
    const y = v.bodyArea(0, w).min.y + 4;
    try w.replace(&h, zero, "abc");
    try v.mouse(.{ .buttons = 1, .x = View.gutter, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = 200, .y = y, .time = 2 });
    w.readers = 1;
    try v.keyboardInput(keyboard.Kctl);
    try t.expectEqualStrings("MD0 3 0 0 \n", w.events.items);
    try t.expectEqualStrings("abc", try v.clip.read(a));
    try t.expectEqualStrings("", w.doc.body.items);
    try v.mouse(.{ .buttons = 1, .primary = 2, .x = 202, .y = y, .time = 3 });
    try t.expect(v.sweep == null);
    try v.mouse(.{ .buttons = 0, .x = 202, .y = y, .time = 4 });
    try v.mouse(.{ .buttons = 1, .x = View.gutter, .y = y, .time = 1000 });
    try v.keyboardInput(keyboard.Kalt);
    try v.mouse(.{ .buttons = 0, .x = View.gutter, .y = y, .time = 1001 });
    try t.expectEqualStrings("abc", w.doc.body.items);
    try t.expect(!v.compose.active);
    try v.mouse(.{ .buttons = 1, .primary = 2, .x = View.gutter, .y = y, .time = 2000 });
    try v.mouse(.{ .buttons = 1, .x = 100, .y = y, .time = 2001 });
    try t.expect(v.sweep != null);
    try v.keyboardInput(keyboard.Kalt);
    try t.expect(v.sweep == null);
    try v.mouse(.{ .buttons = 0, .x = 100, .y = y, .time = 2002 });
    try t.expectEqual(0, h.active_commands);
}

test "Acme Dump and Load use HOME or an explicit name and append complete sessions without replacing live clients" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const home = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(home);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("HOME", home);
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 800, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.replace(&h, zero, "saved λ");
    try v.selectedCommand(null, "Dump");
    _ = try tmp.dir.statFile(t.io, "acme.dump", .{});
    try w.replace(&h, zero, "new ");
    try v.selectedCommand(null, "Load");
    try t.expectEqualStrings("new saved λ", h.get(1).?.doc.body.items);
    try t.expectEqualStrings("saved λ", h.get(2).?.doc.body.items);
    try t.expectEqualStrings("2", h.get(2).?.number);
    const file = try std.fs.path.join(a, &.{ home, "more" });
    defer a.free(file);
    const command = try std.mem.concat(a, u8, &.{ "Dump ", file });
    defer a.free(command);
    try v.selectedCommand(w, command);
    try v.loadDump(file);
    try t.expectEqual(4, h.windows.items.len);
    try v.paint();
    const data = try tmp.dir.readFileAlloc(t.io, "more", a, .unlimited);
    defer a.free(data);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "more", .data = data[0 .. data.len - 2] });
    try t.expectError(error.TruncatedDump, v.loadDump(file));
    try t.expectEqual(4, h.windows.items.len);
}

test "Acme file and command warnings identify the file in +Errors and leave the row prompt free" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try v.newWindow();
    try v.execute(w, "Put");
    try v.execute(w, "Get");
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("no file name\nno file name\n", messages.doc.body.items);
    try t.expectEqual(.none, v.prompt);
    const cwd = try std.process.currentPathAlloc(t.io, a);
    defer a.free(cwd);
    const path = try std.fs.path.join(a, &.{ cwd, t.TmpDir.parent_dir_path, &tmp.sub_path, "missing" });
    defer a.free(path);
    try w.rename(a, path);
    try v.execute(w, "Get");
    try v.selectedCommand(w, "Tab invalid");
    v.warning = "SelectionChanged";
    try v.showWarning();
    const expected = try std.fmt.allocPrint(a, "can't open {s}: No such file or directory\n{s}: Tab 4\nselection changed\n", .{ path, path });
    defer a.free(expected);
    try t.expect(std.mem.endsWith(u8, messages.doc.body.items, expected));
    try t.expectEqualStrings("", v.warning);
}

test "Acme Font takes a chorded name as one path and preserves its inline flag" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("current");
    try v.executeArgument(w, "Font var ignored", .{ .text = "face", .path = "/mnt/font/Fixed/15/font", .location = "" });
    try t.expectEqualStrings("/mnt/font/Fixed/15/font", h.defaultFont(false));
    try v.executeArgument(w, "Font fix", .{ .text = "var missing face", .location = "" });
    try t.expect(std.mem.startsWith(u8, h.get(h.error_window.?).?.doc.body.items, "can't open font file var missing face: "));
    try t.expectEqualStrings(h.fonts[1], h.defaultFont(true));
}

test "Acme Font changes the selected face and future body defaults while Zerox resets Tab" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const old = try h.create("old");
    const w = try h.create("current");
    try v.selectedCommand(w, "Tab 7");
    try v.selectedCommand(w, "Font var /mnt/font/Fixed/15/font");
    const next = try h.create("new");
    const peer = try h.zerox(w);
    try t.expectEqualStrings(h.fonts[0], old.fontName(&h));
    try t.expectEqualStrings("/mnt/font/Fixed/15/font", next.fontName(&h));
    try t.expectEqualStrings(w.fontName(&h), peer.fontName(&h));
    try t.expectEqual(7, w.tabstop.?);
    try t.expect(peer.tabstop == null and next.tabstop == null);
    try v.execute(w, "Font");
    try t.expectEqualStrings(h.fonts[1], w.fontName(&h));
    try v.execute(w, "Font");
    try t.expectEqualStrings(peer.fontName(&h), w.fontName(&h));
    try v.selectedCommand(w, "Font missing.font");
    try t.expectEqualStrings(peer.fontName(&h), w.fontName(&h));
    try t.expect(std.mem.startsWith(u8, h.get(h.error_window.?).?.doc.body.items, "can't open font file missing.font: "));
}

test "Acme Local uses the file directory, drops window variables and stdout, and retains stderr" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    try env.put("winid", "inherited");
    try env.put("samfile", "inherited");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try v.newWindow();
    try w.rename(a, "src/file");
    try v.selectedCommand(w, "Local test -f acmefs.zig && echo ${winid-none} ${samfile-none} >&2; echo hidden");
    try h.commands.await(t.io);
    const messages = h.get(h.error_window.?).?;
    try t.expectEqualStrings("+Errors", try messages.path());
    try t.expectEqualStrings("none none\n", messages.doc.body.items);
}

test "Acme initial load accepts ten columns and discards malformed partial rows" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const data = ".\n\n\n0 10 20 30 40 50 60 70 80 90\nc          9 New Delcol\n";
    const program = "e          0           0           0           0   0.0000000 \nctl\ndir\ncommand\n";
    try t.expectError(error.BadDumpDirectory, h.loadInitial("missing-acme-session-directory/" ++ data ++ program));
    try t.expectError(error.InvalidDump, h.loadInitial(data ++ program ++ "broken\n"));
    try t.expectEqual(0, h.programs.items.len);
    try t.expect(h.columns == null);
    try h.loadInitial(data);
    try t.expectEqual(10, h.columns.?);
    try t.expectEqualStrings("New Delcol", h.headers[10].contents(10));
}

test "Acme directory and +Errors tags omit file commands, and Zerox of a directory warns" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const w = try h.create("folder/");
    try v.execute(w, "Zerox");
    const log = h.get(h.error_window.?).?;
    try t.expectEqualStrings("folder/ is a directory; Zerox illegal\n", log.doc.body.items);
    for ([_]*Window{ w, log }) |win| {
        try win.replace(&h, zero, "edit");
        try win.syncMenu(&h);
        for ([_]Str{ "Undo", "Redo", "Put" }) |name| try t.expect(std.mem.find(u8, win.tag.items, name) == null);
    }
}
test "Acme button three expands a file or address and otherwise searches the plain word" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.process.currentPathAlloc(t.io, a);
    defer a.free(path);
    const name = try std.fs.path.join(a, &.{ path, t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create(name);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "foo.c", .data = "line1\nline2\nline3\nline4\n" });
    const body = "buf->len, buf\nfoo.c,\nfoo.c:2:5: diagnostic\nfoo.c:/line[34]/\nfoo.c:?line[12]/";
    try w.replace(&h, zero, body);
    try v.look(w, 1);
    try t.expectEqualStrings("buf", body[w.dot.start..w.dot.end]);
    try t.expectEqual(10, w.dot.start);
    for ([_]Str{ "foo.c,", "foo.c:2:", "foo.c:/", "foo.c:?" }, [_]Str{ "", "line2\n", "line3", "line2" }) |token, expected| {
        v.activate(w.id);
        try v.look(w, std.mem.find(u8, body, token).? + 1);
        const target = try v.current();
        try t.expect(std.mem.endsWith(u8, try target.path(), "foo.c"));
        try t.expectEqualStrings(expected, target.doc.body.items[target.dot.start..target.dot.end]);
    }
    v.activate(w.id);
    try w.replace(&h, .{ .start = 0, .end = body.len }, ":/abc[23]/\nabc2\nabc3\nhere\nabc2\n");
    w.dot = .{ .start = 21, .end = 21 };
    try v.action(w, 'R', zero, false);
    try t.expectEqualStrings("abc3", w.doc.body.items[w.dot.start..w.dot.end]);
}

test "Acme reveals distant searches a quarter of the frame from the top" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try v.newWindow();
    try w.doc.body.appendSlice(a, "word abc\n");
    for (0..99) |_| try w.doc.body.appendSlice(a, "other line\n");
    const target = w.doc.body.items.len;
    try w.doc.body.appendSlice(a, "word here\n");
    for (0..99) |_| try w.doc.body.appendSlice(a, "more line\n");
    try v.look(w, 1);
    try t.expectEqual(target, w.dot.start);
    const body = v.bodyArea(0, w);
    const rows: usize = @intCast(@divTrunc(draw.Dy(body), font.height));
    try t.expectEqual(target - "other line\n".len * (rows / 4), w.origin);
    w.readers = 1;
    w.origin = 0;
    try v.reveal(w);
    try t.expectEqual(target - "other line\n".len * (3 * rows / 4), w.origin);
}

test "Acme event menu follows the last reader, data clunk ends nomark and backspaces erase runes" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    try w.write(&h, .body, "aλ");
    try w.write(&h, .body, "\x08βx\x08");
    try t.expectEqualStrings("aβ", w.doc.body.items);
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]u32{ 1, 2, 3 }) |fid| {
        try s.fids.put(h.a, fid, .{ .node = .{ .kind = if (fid == 3) .data else .event, .id = w.id } });
        _ = try s.dispatch(&.{ .kind = .Topen, .fid = fid, .mode = 2 }, h.io);
    }
    for ([_]u32{ 1, 2 }) |fid| {
        try w.syncMenu(&h);
        try t.expect(std.mem.find(u8, w.tag.items, "Undo") == null);
        _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = fid }, h.io);
    }
    try w.syncMenu(&h);
    try t.expect(std.mem.find(u8, w.tag.items, "Undo Put") != null);
    try w.control(&h, "nomark");
    try w.write(&h, .addr, "#0");
    try w.write(&h, .data, "z");
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 3 }, h.io);
    try w.write(&h, .body, "end");
    try w.history(&h, false);
    try t.expectEqualStrings("zaβ", w.doc.body.items);
}

test "Acme name changes collapse the old name selection but move a Zerox command selection" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("oldλ");
    const clone = try h.zerox(w);
    w.tag_dot = .{ .start = 1, .end = w.name_len };
    clone.tag_dot = .{ .start = w.name_len + 1, .end = w.name_len + 4 };
    try w.control(&h, "name longer-ψ");
    try t.expectEqual(zero, w.tag_dot);
    try t.expectEqualStrings("Del", clone.tag.items[clone.tag_dot.start..clone.tag_dot.end]);
}

test "Acme menu changes and cleartag keep selections in the unchanged tag text" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    h.editor = &v;
    const w = try h.create("αfile");
    v.activate(w.id);
    v.tagging = true;
    w.tag_dot = .{ .start = "α".len, .end = w.name_len };
    v.tag_anchor = w.tag_dot.start;
    v.cursor = w.tag_dot.end;
    try w.control(&h, "mark");
    try t.expectEqualStrings("file", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try w.control(&h, "cleartag");
    try t.expectEqualStrings("file", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try w.write(&h, .tag, "βeta");
    w.tag_dot = .{ .start = w.bar(), .end = w.tag.items.len };
    v.tag_anchor = w.tag_dot.end;
    v.cursor = w.tag_dot.start;
    try w.control(&h, "nomenu");
    try t.expectEqualStrings("βeta", w.tag.items[w.tag_dot.start..w.tag_dot.end]);
    try t.expectEqual(w.bar(), v.cursor);
    try t.expectEqual(w.tag.items.len, v.tag_anchor);
    try w.control(&h, "cleartag");
    try t.expectEqual(w.bar(), w.tag_dot.start);
    try t.expectEqual(w.bar(), w.tag_dot.end);
    try v.key('x');
    try t.expectEqualStrings("αfile Del Snarf |x", w.tag.items);
}

test "Acme rebuilds deleted menu words while preserving the custom tag suffix" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    defer v.entry.deinit(a);
    const w = try h.create("file");
    v.tagging = true;
    v.cursor = w.tag.items.len;
    try v.key(23);
    try v.key(23);
    try t.expectEqualStrings("file Del Snarf | Look ", w.tag.items);
    try w.replace(&h, zero, "z");
    try w.syncMenu(&h);
    v.cursor = w.tag.items.len;
    try v.key(23);
    try v.key(23);
    try t.expectEqualStrings("file Del Snarf Undo Put |", w.tag.items);
    try w.write(&h, .tag, " custom");
    try w.control(&h, "nomenu");
    v.cursor = w.name_len + 4;
    try v.key(8);
    try t.expectEqualStrings("file Del Snarf | custom", w.tag.items);
}

test "Acme index truncates long tags by rune while retaining the full control count" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
    defer h.deinit();
    const w = try h.create("file");
    const letters: [8208][2]u8 = @splat("λ".*);
    try w.write(&h, .tag, std.mem.sliceAsBytes(&letters));
    try w.write(&h, .tag, "\nmore");
    const tag = w.tag.items;
    var s = Session{ .h = &h };
    defer s.reply.deinit(h.a);
    var fid = Fid{ .node = .{ .kind = .index } };
    var result: Buffer = .empty;
    defer result.deinit(h.a);
    while (true) {
        const bytes = try s.read(&fid, &.{ .kind = .Tread, .offset = result.items.len, .count = 4095 });
        if (bytes.len == 0) break;
        try result.appendSlice(h.a, bytes);
    }
    const header = std.mem.trim(u8, result.items[12..24], " ");
    try t.expectEqual(runes(tag), try std.fmt.parseInt(usize, header, 10));
    const line = result.items[60 .. result.items.len - 1];
    try t.expectEqual(8198, runes(line));
    try t.expectEqualStrings(tag[0..line.len], line);
    try t.expectEqual('\n', result.items[result.items.len - 1]);
}

test "Acme index follows column order and a single current view, with one log entry for Zerox" {
    const t = std.testing;
    var h = Host{ .a = t.allocator, .io = t.io, .user = "test", .visible_columns = 2, .log_readers = 1 };
    defer h.deinit();
    const right = try h.create("right");
    right.column = 1;
    try right.write(&h, .tag, "abc\nsecond line");
    const left = try h.create("left");
    const clone = try h.zerox(right);
    try t.expectEqual(3, h.log_end);
    try t.expectEqualStrings("3 zerox right\n", h.log_entries.items[2].text);
    var s = Session{ .h = &h };
    defer s.reply.deinit(h.a);
    var fid = Fid{ .node = .{ .kind = .index } };
    const text = try s.read(&fid, &.{ .kind = .Tread, .count = 8000 });
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    try t.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, lines.next().?, " "), "2 "));
    const line = lines.next().?;
    try t.expect(std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "3 "));
    try t.expect(std.mem.endsWith(u8, line, "abc"));
    try t.expect(lines.next() == null);
    right.doc.current = right;
    try t.expectEqual(right, right.doc.indexed().?);
    right.deleted = true;
    try t.expectEqual(clone, right.doc.indexed().?);
    try t.expectEqual(left, left.doc.indexed().?);
}

test "Acme B3 reuses nested 9P labels before resolving relative names against cwd" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const source = try v.newWindow();
    const target = try v.newWindow();
    try source.control(&h, "name proj/one\n");
    try target.control(&h, "name proj/sub/box/\n");
    try t.expect(!target.isdir);
    try t.expectEqual(target, v.existingPath("proj/sub/box").?);
    try t.expect(v.namedWindow("proj/sub/box", true) == null);
    try source.replace(&h, zero, "sub/box\nsub/box/\nsub/box:1\n");
    try target.replace(&h, zero, "msg\nbody\n");
    source.readers = 1;
    for ([_]usize{ 2, 10, 19 }, [_]Str{ "proj/sub/box", "proj/sub/box", "proj/sub/box:1" }) |at, expected| {
        source.events.clearRetainingCapacity();
        try v.look(source, at);
        var events = Io.Reader.fixed(source.events.items);
        const e = (try @import("acme.zig").Event.read(&events)).?;
        try t.expectEqual(5, e.expanded.flag);
        try t.expectEqualStrings(expected, e.expanded.text.bytes());
    }
    source.readers = 0;
    v.activate(source.id);
    try v.look(source, 19);
    try t.expectEqual(target.id, v.focus);
    try t.expectEqualStrings("msg\n", target.doc.body.items[target.dot.start..target.dot.end]);
    try t.expectEqual(2, h.windows.items.len);
}

test "Acme B3 cleans parent components before making relative file references absolute" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    try w.control(&h, "name src/nested/one\n");
    const lines = "../utf.zig:2\n.././extra/../utf.zig\n../../src//utf.zig\n..\n../..\n../../..\n";
    try w.replace(&h, zero, lines);
    w.readers = 1;
    for ([_]usize{ 2, 15, 37, 56, 59, 65 }, [_]Str{ "src/utf.zig:2", "src/utf.zig", "src/utf.zig", "src", ".", ".." }) |at, expected| {
        w.events.clearRetainingCapacity();
        try v.look(w, at);
        var events = Io.Reader.fixed(w.events.items);
        const e = (try @import("acme.zig").Event.read(&events)).?;
        try t.expectEqual(5, e.expanded.flag);
        try t.expectEqualStrings(expected, e.expanded.text.bytes());
    }
    w.readers = 0;
    try v.look(w, 2);
    const target = try v.current();
    const absolute = try v.editPath(null, a, "src/utf.zig");
    defer a.free(absolute);
    try t.expectEqualStrings(absolute, try target.path());
    try t.expectEqual(std.mem.findScalar(u8, target.doc.body.items, '\n').? + 1, target.dot.start);
}

test "Acme missing addressed relative labels search locally despite absolute unsaved windows" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const relative = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "one" });
    defer a.free(relative);
    const absolute = try v.editPath(null, a, relative);
    defer a.free(absolute);
    const source = try h.create(absolute);
    const missing = try v.editPath(source, a, "missing.txt");
    defer a.free(missing);
    const other = try h.create(missing);
    const item = "missing.txt:2";
    const text = item ++ "\nmissing again\n" ++ item ++ "\n";
    try source.replace(&h, zero, text);
    try other.replace(&h, zero, "msg\nbody\n");
    v.activate(source.id);
    try v.look(source, 2);
    try t.expectEqual(other.id, v.focus);
    try t.expectEqualStrings("body\n", other.doc.body.items[other.dot.start..other.dot.end]);

    v.activate(source.id);
    try source.rename(a, relative);
    source.readers = 1;
    try v.look(source, 2);
    try t.expectEqualStrings("ML2 2 2 0 \nML0 7 0 7 missing\n", source.events.items);
    source.readers = 0;
    try v.look(source, 2);
    try t.expectEqual(source.id, v.focus);
    try t.expectEqual(item.len + 1, source.dot.start);
    try t.expectEqualStrings("missing", text[source.dot.start..source.dot.end]);

    source.dot = .{ .start = 0, .end = item.len };
    try v.look(source, 2);
    try t.expectEqual(source.id, v.focus);
    try t.expectEqual(text.len - item.len - 1, source.dot.start);
    try t.expectEqualStrings(item, text[source.dot.start..source.dot.end]);
}

test "Acme lookup validates selected filenames and keeps event coordinates" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.process.currentPathAlloc(t.io, a);
    defer a.free(path);
    const name = try std.fs.path.join(a, &.{ path, t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create(name);
    for ([_]Str{ "hello!", "foo", "foo x" }) |file|
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "one\ntwo\n" });
    try w.replace(&h, zero, "hello! hello!\nfoo:2 foo:2\nfoo x foo x\n");
    v.activate(w.id);
    w.readers = 1;
    try v.action(w, 'L', .{ .start = 0, .end = 6 }, false);
    try v.action(w, 'L', .{ .start = 14, .end = 19 }, false);
    try v.action(w, 'L', .{ .start = 14, .end = 18 }, false);
    try v.action(w, 'L', .{ .start = 26, .end = 31 }, false);
    try t.expectEqualStrings("ML0 6 0 6 hello!\nML14 19 5 5 foo:2\nML14 18 5 4 foo:\nML26 31 5 5 foo x\n", w.events.items);
    try w.write(&h, .event, "ML0 6\n");
    try v.replay();
    try t.expectEqual(Range{ .start = 7, .end = 13 }, w.dot);
    try t.expectEqual(1, h.windows.items.len);

    v.selection_owner = w.id;
    for ([_]Range{
        .{ .start = 0, .end = 6 },
        .{ .start = 14, .end = 19 },
        .{ .start = 14, .end = 18 },
        .{ .start = 26, .end = 31 },
    }, [_]?Str{ null, "foo", "foo", "foo x" }) |where, file| {
        w.dot = where;
        const arg = try View.Argument.capture(&v).?.resolve(&v);
        defer arg.deinit(a);
        try t.expectEqualStrings(w.doc.body.items[where.start..where.end], arg.text);
        const location = try std.fmt.allocPrint(a, "{s}:#{d},#{d}", .{ name, where.start, where.end });
        defer a.free(location);
        try t.expectEqualStrings(location, arg.location);
        if (file) |part| {
            const full = try std.fs.path.join(a, &.{ std.fs.path.dirname(name).?, part });
            defer a.free(full);
            try t.expectEqualStrings(full, arg.path.?);
        } else try t.expect(arg.path == null);
    }
}

test "Acme lookup events carry absolute filenames, addresses and source rune coordinates" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.process.currentPathAlloc(t.io, a);
    defer a.free(path);
    const name = try std.fs.path.join(a, &.{ path, t.TmpDir.parent_dir_path, &tmp.sub_path, "source" });
    defer a.free(name);
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try h.create(name);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "foo.c", .data = "line1\nline2\nline3\nline4\n" });
    try w.replace(&h, zero, "λ foo.c:2:5: warning\n:2");
    v.selection_owner = w.id;
    w.readers = 1;
    try v.look(w, 4);
    const full = try std.fs.path.join(a, &.{ std.fs.path.dirname(name).?, "foo.c:2" });
    defer a.free(full);
    var input = Io.Reader.fixed(w.events.items);
    const event = (try @import("acme.zig").Event.read(&input)).?;
    try t.expectEqual(7, event.original.flag);
    try t.expectEqual(5, event.expanded.flag);
    try t.expectEqual(2, event.expanded.q0);
    try t.expectEqual(9, event.expanded.q1);
    try t.expectEqualStrings(full, event.expanded.text.bytes());
    try t.expectEqual(1, h.windows.items.len);
    w.events.clearRetainingCapacity();
    try v.look(w, w.doc.body.items.len - 2);
    var addr = Io.Reader.fixed(w.events.items);
    const target = (try @import("acme.zig").Event.read(&addr)).?;
    try t.expectEqual(3, target.original.flag);
    try t.expectEqual(1, target.expanded.flag);
    try t.expectEqualStrings(":2", target.expanded.text.bytes());
    // Source coordinates follow isaddrc, while the filename carries
    // only the prefix consumed by address(). Verified with C 9P events.
    for ([_]Str{ "1..", "2$", "..", "1,.$", "1,$.", ".+2.", "#2.", "1#", "1#.", "1,.+2.", "1,", "1;", "1,2." }, [_]Str{ "1", "2", ".", "1,.", "1,$", ".+2", "#2", "1", "1#", "1,.+2", "1,", "1;", "1,2" }) |raw, parsed| {
        const token = try std.mem.concat(a, u8, &.{ "foo.c:", raw });
        defer a.free(token);
        w.readers = 0;
        try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, token);
        w.dot = zero;
        w.readers = 1;
        w.events.clearRetainingCapacity();
        try v.look(w, 1);
        var events = Io.Reader.fixed(w.events.items);
        const e = (try @import("acme.zig").Event.read(&events)).?;
        try t.expectEqual(token.len, e.expanded.q1);
        const expected = try std.mem.concat(a, u8, &.{ full[0 .. full.len - 1], parsed });
        defer a.free(expected);
        try t.expectEqualStrings(expected, e.expanded.text.bytes());
    }
    try t.expectEqualStrings("/fi\\/le/", View.lookupAddress("/fi\\/le/."));
    try t.expectEqualStrings("?f.*/", View.lookupAddress("?f.*/."));
    for ([_]Str{ "./dir/../foo.c:/line[34]/", "./foo.c:?line[12]/", ":/file/" }, [_]Str{ "./dir/../foo.c:/", "./foo.c:?", ":/" }) |token, prefix| {
        w.readers = 0;
        try w.replace(&h, .{ .start = 0, .end = w.doc.body.items.len }, token);
        w.dot = zero;
        w.readers = 1;
        w.events.clearRetainingCapacity();
        try v.look(w, 1);
        var events = Io.Reader.fixed(w.events.items);
        const e = (try @import("acme.zig").Event.read(&events)).?;
        try t.expectEqual(prefix.len, e.expanded.q1);
        const arg = try View.Argument.capture(&v).?.resolve(&v);
        defer arg.deinit(a);
        try t.expectEqualStrings(prefix, arg.text);
        const location = try std.fmt.allocPrint(a, "{s}:#0,#{d}", .{ name, prefix.len });
        defer a.free(location);
        try t.expectEqualStrings(location, arg.location);
        if (token[0] == ':') {
            try t.expectEqualStrings(prefix, e.expanded.text.bytes());
        } else {
            const expected = try std.fs.path.join(a, &.{ std.fs.path.dirname(name).?, token[std.mem.find(u8, token, "foo.c").?..] });
            defer a.free(expected);
            try t.expectEqualStrings(expected, e.expanded.text.bytes());
        }
    }
}

test "Acme ctl repeating the current name discards Redo without refreshing the tag" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("fileλ");
    try w.write(&h, .body, "a");
    try w.history(&h, false);
    try w.write(&h, .ctl, "name fileλ\n");
    try w.history(&h, true);
    try t.expectEqualStrings("", w.doc.body.items);
    try t.expect(!w.dirty);
    var buf: [512]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try w.ctl(&h, &out, true);
    try t.expect(std.mem.endsWith(u8, out.buffered(), "          1           0 "));
    var s = Session{ .h = &h };
    defer s.reset();
    var tag = Fid{ .node = .{ .kind = .tag, .id = w.id } };
    const read = Msg{ .kind = .Tread, .count = 256 };
    try t.expectEqualStrings("fileλ Del Snarf Redo | Look ", try s.read(&tag, &read));
    try w.control(&h, "menu");
    try t.expectEqualStrings("fileλ Del Snarf Put | Look ", try s.read(&tag, &read));
    try w.history(&h, false);
    try t.expectEqualStrings("fileλ Del Snarf | Look ", try s.read(&tag, &read));
}

test "Acme ctl dot=addr publishes deferred Put across Zerox views" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("one");
    const peer = try h.zerox(w);
    try peer.write(&h, .tag, "Local");
    try peer.control(&h, "name one\naddr=dot\nlimit=addr\n");
    try t.expectEqualStrings("one Del Snarf | Look ", w.tag.items);
    try t.expectEqualStrings("one Del Snarf | Look Local", peer.tag.items);
    try peer.control(&h, "dot=addr");
    try t.expectEqualStrings("one Del Snarf Put | Look ", w.tag.items);
    try t.expectEqualStrings("one Del Snarf Put | Look Local", peer.tag.items);
}

test "Acme ctl name and tag edits preserve directory status across Zerox and Redo" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("one");
    const peer = try h.zerox(w);
    try peer.write(&h, .tag, "Ωtail");
    try w.control(&h, "name Mail/mbox/\n");
    try peer.history(&h, false);
    try t.expectEqualStrings("one", try w.path());
    try w.history(&h, true);
    const copy = try h.zerox(peer);
    for ([_]*Window{ w, peer, copy }) |view| {
        try t.expectEqualStrings("Mail/mbox/", try view.path());
        try view.syncMenu(&h);
        try t.expect(std.mem.startsWith(u8, view.tag.items, "Mail/mbox/ Del Snarf Undo Put |"));
    }
    try t.expect(std.mem.endsWith(u8, peer.tag.items, "Ωtail"));
    try w.control(&h, "name x\n");
    try w.changeTag(&h, 1, 1, "/", 'K');
    try t.expectEqualStrings("x/", try w.path());
    try t.expectEqualStrings("x/", try peer.path());
    const directory = try h.create("src/");
    try directory.control(&h, "name listing\n");
    try t.expect(directory.isdir);
    try t.expectError(error.IsDir, h.zerox(directory));
}

test "Acme ctl publishes changed tag ranges using rune offsets and file-server origin" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("λ");
    try w.control(&h, "nomenu");
    w.readers = 1;
    try w.control(&h, "name renamed\ncleartag\nmenu\nnomenu\n");
    try t.expectEqualStrings("Fd0 1 0 0 \nFi0 7 0 7 renamed\nFd19 25 0 0 \n" ++
        "Fd18 19 0 0 \nFi18 28 0 10 Undo Put |\nFd18 28 0 0 \nFi18 19 0 1 |\n", w.events.items);
    try t.expectEqualStrings("renamed Del Snarf |", w.tag.items);
    try t.expectEqual(@as(u8, 'K'), h.event_origin);
}

test "Acme ctl clean and mark order determines history for pending keyboard input" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]struct { commands: Str, dirty: bool, undo: bool }{
        .{ .commands = "clean\ndirty\nshow\nmark", .dirty = true, .undo = true },
        .{ .commands = "mark\ndirty\nshow", .dirty = true, .undo = true },
        .{ .commands = "mark\nshow\nclean", .dirty = false, .undo = false },
        .{ .commands = "clean\nshow\nmark", .dirty = false, .undo = true },
        .{ .commands = "dirty\nclean\nshow", .dirty = false, .undo = false },
    }) |case| {
        const w = try v.newWindow();
        try w.rename(a, "one");
        try w.doc.body.appendSlice(a, "abc");
        w.dot = .{ .start = 3, .end = 3 };
        try v.key('x');
        try v.key('λ');
        var ctl = Fid{ .node = .{ .kind = .ctl, .id = w.id }, .mode = 1 };
        try s.control(&ctl, w, case.commands);
        try t.expectEqual(case.dirty, w.dirty);
        var addr = Fid{ .node = .{ .kind = .addr, .id = w.id } };
        _ = try s.read(&addr, &.{ .kind = .Tread, .count = 24 });
        try t.expect(w.dirty and w.doc.dirty);
        try w.checkMenu(&h);
        try t.expect(std.mem.find(u8, w.tag.items, "Undo Put") != null);
        try w.history(&h, false);
        try t.expectEqualStrings(if (case.undo) "abc" else "abcxλ", w.doc.body.items);
        try w.history(&h, true);
        try t.expectEqualStrings("abcxλ", w.doc.body.items);
    }
}

test "Acme clean preserves the pending typing menu until a click or a body read" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .io = t.io, .a = a, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    const w = try h.create("file");
    w.readers = 1;
    try v.key('x');
    try t.expectEqualStrings("Kd15 16 0 0 \nKi15 25 0 10 Undo Put |\nKI0 1 0 1 x\n", w.events.items);
    w.events.clearRetainingCapacity();
    try w.control(&h, "clean");
    try v.paint();
    try t.expectEqual(0, w.events.items.len);
    try v.mouse(.{ .x = 26, .y = v.bodyArea(0, w).min.y + 2, .buttons = 1, .time = 120 });
    try v.paint();
    try t.expectEqualStrings("Md15 25 0 0 \nMi15 16 0 1 |\n", w.events.items);
    try v.mouse(.{ .x = 26, .y = v.bodyArea(0, w).min.y + 2, .buttons = 0, .time = 120 });
    try v.key('y');
    var s = Session{ .h = &h };
    defer s.reset();
    var fid = Fid{ .node = .{ .kind = .body, .id = w.id } };
    _ = try s.read(&fid, &.{ .kind = .Tread, .count = 256 });
    w.events.clearRetainingCapacity();
    try w.control(&h, "clean");
    try t.expectEqualStrings("Fd15 25 0 0 \nFi15 16 0 1 |\n", w.events.items);
}

test "Acme 9P empty data insertion marks the file unless nomark is active" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("one");
    try w.write(&h, .body, "!");
    try w.history(&h, false);
    var s = Session{ .h = &h };
    defer s.reset();
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .data, .id = w.id } });
    const open = Msg{ .kind = .Topen, .fid = 1, .mode = 2 };
    _ = try s.dispatch(&open, h.io);
    try w.control(&h, "nomark");
    const empty = Msg{ .kind = .Twrite, .fid = 1, .data = "" };
    try t.expectEqual(.Rwrite, (try s.dispatch(&empty, h.io)).kind);
    try t.expectEqualStrings("one Del Snarf Redo | Look ", w.tag.items);
    try t.expectEqual(1, w.doc.changes.items.len);
    _ = try s.dispatch(&.{ .kind = .Tclunk, .fid = 1 }, h.io);
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .data, .id = w.id } });
    _ = try s.dispatch(&open, h.io);
    try t.expectEqual(.Rwrite, (try s.dispatch(&empty, h.io)).kind);
    try t.expectEqualStrings("one Del Snarf Put | Look ", w.tag.items);
    try t.expectEqual(0, w.doc.changes.items.len);
    try t.expectEqual(.unsaved, w.doc.pending_mark);
    try w.history(&h, true);
    try t.expectEqualStrings("", w.doc.body.items);
}

test "Acme 9P data writes decode each replacement independently and delete on NUL" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    var s = Session{ .h = &h };
    defer s.reset();
    try s.fids.put(h.a, 1, .{ .node = .{ .kind = .data, .id = w.id } });
    _ = try s.dispatch(&.{ .kind = .Topen, .fid = 1, .mode = 2 }, h.io);
    try w.write(&h, .body, "abcde");
    try w.write(&h, .addr, "#1,#3");
    for ([_]struct { Str, Str, usize }{
        .{ "λ"[0..1], "a�de", 2 },
        .{ "λ"[1..], "a��de", 3 },
        .{ "λ", "a��λde", 4 },
        .{ "\x00", "a�λde", 1 },
        .{ "", "aλde", 1 },
    }) |case| {
        const data, const result, const after = case;
        if (after == 1) try w.write(&h, .addr, "#1,#2");
        const reply = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = data }, h.io);
        try t.expectEqual(.Rwrite, reply.kind);
        try t.expectEqual(data.len, reply.count);
        try t.expectEqualStrings(result, w.doc.body.items);
        try t.expectEqual(after, runes(result[0..w.addr.start]));
        try t.expectEqual(w.addr.start, w.addr.end);
    }
}

test "Acme 9P data and xdata advance only by complete runes on short reads" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    try w.write(&h, .body, "λa🦊βz");
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]Kind{ .data, .xdata }) |kind| {
        var fid = Fid{ .node = .{ .kind = kind, .id = w.id } };
        try w.write(&h, .addr, "#0,#3");
        for ([_]u32{ 0, 1, 4, 3, 4, 3 }, [_]Str{ "", "", "λa", "", "🦊", if (kind == .data) "βz" else "" }) |size, expected| {
            const before = w.address().start;
            try t.expectEqualStrings(expected, try s.read(&fid, &.{ .kind = .Tread, .count = size, .offset = 333 }));
            const at = before + expected.len;
            try t.expectEqual(Range{ .start = at, .end = if (kind == .data) at else 7 }, w.address());
        }
    }
}

test "Acme 9P data reads retain the precommit rune count for the first read" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 600, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    h.editor = &v;
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]bool{ false, true }) |at_end| {
        const w = try v.newWindow();
        try w.replace(&h, zero, "λa🦊βz");
        if (!at_end) w.dot = zero;
        for ("abc") |ch| try v.key(ch);
        var fid = Fid{ .node = .{ .kind = .data, .id = w.id } };
        const request = Msg{ .kind = .Tread, .count = 48 };
        try t.expectEqualStrings(if (at_end) "λa🦊βz" else "abcλa", try s.read(&fid, &request));
        try t.expectEqualStrings(if (at_end) "abc" else "🦊βz", try s.read(&fid, &request));
    }
}

test "Acme 9P xdata rejects writes and stale data addresses survive errors" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    var s = Session{ .h = &h };
    defer s.reset();
    for ([_]Kind{ .data, .xdata }, 1..) |kind, i| {
        const fid: u32 = @intCast(i);
        try s.fids.put(h.a, fid, .{ .node = .{ .kind = kind, .id = w.id } });
        try t.expectEqual(.Ropen, (try s.dispatch(&.{ .kind = .Topen, .fid = fid, .mode = 2 }, h.io)).kind);
    }
    try w.write(&h, .body, "abcλdef\n");
    try w.write(&h, .addr, "#2,#5");
    const rejected = try s.dispatch(&.{ .kind = .Twrite, .fid = 2, .data = "XYZ" }, h.io);
    try t.expectEqualStrings("unknown qid 20 in write", rejected.ename);
    try t.expectEqualStrings("abcλdef\n", w.doc.body.items);
    try t.expectEqualStrings("cλd", (try s.dispatch(&.{ .kind = .Tread, .fid = 2, .count = 16 }, h.io)).data);

    try w.write(&h, .addr, "#6,#7");
    try w.write(&h, .body, "\x08\x08\x08\x08");
    for ([_]u32{ 1, 2 }) |fid| {
        const read = try s.dispatch(&.{ .kind = .Tread, .fid = fid, .count = 16 }, h.io);
        try t.expectEqualStrings("address out of range", read.ename);
    }
    const write = try s.dispatch(&.{ .kind = .Twrite, .fid = 1, .data = "!" }, h.io);
    try t.expectEqualStrings("address out of range", write.ename);
    try t.expectEqualStrings("abcλ", w.doc.body.items);
    try w.write(&h, .body, "def");
    try t.expectEqualStrings("f", (try s.dispatch(&.{ .kind = .Tread, .fid = 2, .count = 16 }, h.io)).data);
}

test "Acme Zerox addr=dot follows each view across data writes" {
    const t = std.testing;
    for ([_]struct { edit: Str, writer: Str, peer: Str }{
        .{ .edit = "#1", .writer = "bc", .peer = "Ωbc" },
        .{ .edit = "#3", .writer = "bcΩ", .peer = "bc" },
        .{ .edit = "#2", .writer = "bΩc", .peer = "bΩc" },
        .{ .edit = "#0,#2", .writer = "c", .peer = "Ωc" },
        .{ .edit = "#2,#4", .writer = "bΩ", .peer = "b" },
        .{ .edit = "#1,#3", .writer = "", .peer = "" },
    }) |case| {
        var h = Host{ .a = t.allocator, .io = t.io, .user = "test" };
        defer h.deinit();
        const w = try h.create("file");
        try w.write(&h, .body, "abcλdef");
        const peer = try h.zerox(w);
        const views = [_]*Window{ w, peer };
        for (views) |view| {
            try view.write(&h, .addr, "#1,#3");
            try view.control(&h, "dot=addr");
        }
        try w.write(&h, .addr, case.edit);
        try w.write(&h, .data, "Ω");
        var s = Session{ .h = &h };
        defer s.reset();
        for (views, [_]Str{ case.writer, case.peer }) |view, expected| {
            try t.expectEqualStrings(expected, view.doc.body.items[view.dot.start..view.dot.end]);
            try view.control(&h, "addr=dot");
            if (expected.len == 0) try t.expectEqual(@as(usize, if (view == w) 3 else 1), view.address().start);
            var fid = Fid{ .node = .{ .kind = .xdata, .id = view.id } };
            try t.expectEqualStrings(expected, try s.read(&fid, &.{ .kind = .Tread, .count = 256 }));
        }
    }
}

test "Acme address stays at rune numbers across body edits and advances on data writes" {
    const t = std.testing;
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test" };
    defer h.deinit();
    const w = try h.create("");
    try w.write(&h, .body, "word abc\n");
    try w.write(&h, .addr, "#6,#9");
    try w.replace(&h, zero, "λ");
    try w.replace(&h, zero, "xy");
    try w.control(&h, "dot=addr");
    try t.expectEqualStrings("d a", w.doc.body.items[w.dot.start..w.dot.end]);
    try w.write(&h, .data, "Ω");
    try t.expectEqual(Range{ .start = 9, .end = 9 }, w.address());
    try w.write(&h, .addr, "$");
    const old_end = w.address();
    try w.write(&h, .body, "z");
    try t.expectEqual(old_end, w.address());
    try w.replace(&h, .{ .start = 0, .end = 4 }, "");
    try t.expectEqual(w.doc.body.items.len, w.address().end);
}

test "Acme primary selection scrolls beyond complete rows until release or reversal" {
    const t = std.testing;
    const a = t.allocator;
    var h = Host{ .a = a, .io = t.io, .user = "test" };
    defer h.deinit();
    var font = try Font.openAt(t.io, a, "src", h.fonts[0]);
    defer font.deinit();
    var v = View{ .host = &h, .font = &font, .alternate = &font, .target = try Image.init(a, draw.Rect(0, 0, 400, 300), draw.XRGB32), .top = font.height + 1 };
    defer v.target.deinit();
    const w = try v.newWindow();
    for (0..100) |_| try w.doc.body.appendSlice(a, "λ\n");
    const rect = v.bodyArea(0, w);
    const y = rect.min.y + font.height;
    try v.mouse(.{ .buttons = 1, .x = 16, .y = y, .time = 1 });
    try v.mouse(.{ .buttons = 1, .x = 16, .y = 305, .time = 2 });
    const start = w.dot;
    try t.expect(try v.repeatScroll(100));
    try t.expectEqual(start.start, w.dot.start);
    try t.expectEqual(start.end + 3, w.dot.end);
    try t.expect(!try v.repeatScroll(199));
    try t.expect(try v.repeatScroll(200));
    try t.expectEqual(@as(usize, 6), w.origin);
    try v.mouse(.{ .buttons = 1, .x = 16, .y = rect.min.y - font.height, .time = 3 });
    try t.expect(try v.repeatScroll(210));
    try t.expectEqual(@as(usize, 0), w.origin);
    try t.expectEqual(Range{ .start = 0, .end = 3 }, w.dot);
    try v.mouse(.{ .buttons = 0, .x = 16, .y = 0, .time = 4 });
    try t.expect(v.selection_scroll == null);
    try t.expect(!try v.repeatScroll(400));
}

test "Acme mixed file and shell groups share original addresses and a single undo" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "first" });
    defer a.free(path);
    const w = try h.create(path);
    try w.doc.body.appendSlice(a, "one\ntwo\nthree\n");
    try v.editCommand(w, ",{\n1w saved\n1<cat saved saved\n1>tr a-z A-Z > source\n2r source\n3|tr e E\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("one\none\nONE\nthrEE\n", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings("one\ntwo\nthree\n", w.doc.body.items);
    try w.history(&h, true);
    try t.expectEqualStrings("one\none\nONE\nthrEE\n", w.doc.body.items);
    try w.history(&h, false);
    try v.editCommand(w, ",{\n1>cat > exported\n2r exported\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("one\none\nthree\n", w.doc.body.items);
    try w.history(&h, false);
    try v.editCommand(w, ",{\n1|tr a-z A-Z\n2r missing\n3w never\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("one\ntwo\nthree\n", w.doc.body.items);
    try t.expect(w.edit_output == null and h.running == null);
    var buf: [32]u8 = undefined;
    try t.expectError(error.FileNotFound, tmp.dir.readFile(t.io, "never", &buf));
    try v.editCommand(w, ",{\n2r saved\n1|tr a-z A-Z\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("ONE\none\nthree\n", w.doc.body.items);
    try t.expectEqualStrings("one\ntwo", w.doc.changes.items[w.doc.revision - 1].before);
    try t.expect(std.mem.endsWith(u8, h.get(h.error_window.?).?.doc.body.items, "warning: changes out of sequence\n"));
    try w.history(&h, false);
    try t.expectEqualStrings("one\ntwo\nthree\n", w.doc.body.items);
}

test "Acme groups stage substitutions, deletions and insertions around external edits" {
    const t = std.testing;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("acmeshell", "/bin/sh");
    var h = Host{ .io = t.io, .a = a, .user = "test", .command_env = &env };
    defer h.deinit();
    var v = View{ .host = &h, .font = undefined, .alternate = undefined, .target = undefined, .top = 16 };
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "first" });
    defer a.free(path);
    const w = try h.create(path);
    const body = "one\ntwo\nthree\n";
    try w.doc.body.appendSlice(a, body);
    try v.editCommand(w, ",{\n1s/o/Ω/\n1w original\n2r original\n3d\n}");
    try t.expectEqualStrings("Ωne\none\n", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings(body, w.doc.body.items);
    try v.editCommand(w, ",{\n2d\n1w copy\n1r original\n}");
    var buf: [16]u8 = undefined;
    try t.expectEqualStrings("one\n", try tmp.dir.readFile(t.io, "copy", &buf));
    try t.expectEqualStrings("one\nthree\n", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings(body, w.doc.body.items);
    // The substitution runs first during reverse playback. Its extra
    // UTF-8 bytes must not move the read into the middle of a rune.
    try v.editCommand(w, ",{\n2r original\n1s/o/🚀/\n}");
    try t.expectEqualStrings("🚀ne\none\nthree\n", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings(body, w.doc.body.items);
    if (@import("builtin").os.tag == .windows) return;
    try v.editCommand(w, ",{\n1i/λ/\n2|tr a-z A-Z\n3d\n}");
    try h.commands.await(t.io);
    try t.expectEqualStrings("λone\nTWO\n", w.doc.body.items);
    try w.history(&h, false);
    try t.expectEqualStrings(body, w.doc.body.items);
}

test "Acme startup recovers default fonts from a stale PLAN9 but respects explicit fonts" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "font/lucsans");
    try tmp.dir.createDirPath(t.io, "font/lucm");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "font/lucsans/euro.8.font", .data = "bad descriptor\r\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "font/lucm/unicode.9.font", .data = "15 13\r\n0 255 missing.9\r\n" });
    const root = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(root);
    var h = Host{ .io = t.io, .a = t.allocator, .user = "test", .root = root };
    defer h.deinit();
    try t.expectError(error.BadFont, h.startupFont(0, "src", false));
    for (0..2) |i| {
        var face = try h.startupFont(i, "src", true);
        defer face.deinit();
        try t.expect(try face.runeWidth('0') > 0);
        try t.expectEqualStrings(default_fonts[i], h.fonts[i]);
    }
    h.high_dpi = true;
    for (0..2) |i| {
        var face = try h.startupFont(i, root, true);
        defer face.deinit();
        try t.expectEqualStrings("*default*", h.fonts[i]);
        try t.expectEqual(18, try face.runeWidth('0'));
    }
}
