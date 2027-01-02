// Editable line input and scrolling transcript for the 9term window.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Font = @import("font.zig").Font;
const Clipboard = @import("clipboard.zig");
const Window = @import("window.zig").Window;
const windows = @import("builtin").os.tag == .windows;
const pty = @import("pty.zig");
const cursors = @import("cursor.zig");

// 9term/data.c whitearrow uses the normal arrow's outline with a
// two-pixel black edge and the hotspot at the upper left.
const hold_arrow: cursors.Cursor2 = blk: {
    const rows = [_]u16{
        0xffff, 0xffff, 0xc006, 0xc01c, 0xc030, 0xc030, 0xc038, 0xc01c,
        0xc00e, 0xc007, 0xce0e, 0xdf1c, 0xd3b8, 0xf1f0, 0xe0e0, 0xc040,
    };
    var shape = cursors.bigarrow;
    shape.offset = d.Pt(0, 0);
    for (&shape.clr, shape.set) |*clear, black| clear.* |= black;
    for (rows, 0..) |row, i| std.mem.writeInt(u16, shape.set[i * 4 ..][0..2], row, .big);
    break :blk shape;
};
const utf = @import("utf.zig");
const Runes = std.ArrayList(u21);
const Size = @import("imageview.zig").Size;
const Env = std.process.Environ.Map;
const Args = []const [:0]const u8;
const left = 17;
fn rioMode(env: *const Env) bool {
    return std.mem.eql(u8, env.get("PLAN9_RIO") orelse "", "1");
}
const History = struct {
    high: usize = 64_000_000,
    low: usize = 400_000,

    // wind.c winsert only discards history preceding both org and qh.
    // Editing earlier text or reading the start can keep us above high.
    fn discard(h: History, total: usize, at: usize, org: usize, qh: usize) usize {
        if (total <= h.high or at < org or at < qh) return 0;
        return @min(h.high - h.low, org, qh);
    }
};

const Text = struct {
    a: Alloc,
    history: History = .{},
    output: Runes = .empty,
    input: Runes = .empty,
    // Like 9term's q0/q1, the caret and selection are absolute rune
    // offsets. Only text from output.len (qh) onwards belongs to the child.
    cursor: usize = 0,
    last_input: usize = 0, // iq1 follows edits, but not the child output after it.
    anchor: usize = 0,
    end: usize = 0,
    hold: bool = false,
    intr: u8 = 3,
    local_echo: bool = false,
    raw_mode: bool = false,
    raw_queue: std.ArrayList(u8) = .empty,
    echo: pty.Echo = .{},
    conpty: bool = windows,
    // Top display row, independent of the last fully populated page.
    top: usize = 0,
    visible_start: usize = 0,
    keep_thumb: bool = false,
    back_lines: ?usize = null,
    origin: ?usize = null,
    dropped: usize = 0,
    show: ?usize = null,
    escape: enum { none, esc, csi, osc, osc_end } = .none,
    cr: bool = false,
    csi_count: ?u16 = 0,
    columns: u16 = 80,
    osc: std.ArrayList(u8) = .empty,
    title: std.ArrayList(u8) = .empty,
    relabel: bool = false,
    incomplete: [4]u8 = undefined,
    used: usize = 0,
    fn deinit(t: *Text) void {
        t.raw_queue.deinit(t.a);
        t.echo.bytes.deinit(t.a);
        t.input.deinit(t.a);
        t.osc.deinit(t.a);
        t.title.deinit(t.a);
        t.output.deinit(t.a);
    }
    fn len(t: *const Text) usize {
        return t.input.items.len + t.output.items.len;
    }
    // Upward motion counts newline-delimited lines, bounded to 128
    // runes each. Downward motion uses visible frame rows instead.
    fn back(t: *Text, at: usize, count: usize) usize {
        var pos = at;
        const n = if (count == 0 and pos > 0 and t.rune(pos - 1) != '\n') 1 else count;
        for (0..n) |_| {
            if (pos == 0) break;
            const limit = pos -| 128;
            pos -= 1;
            while (pos > limit and t.rune(pos - 1) != '\n') pos -= 1;
        }
        return pos;
    }
    fn nextLine(t: *Text, at: usize) usize {
        var pos = at;
        while (pos < @min(t.len(), at + 256)) {
            pos += 1;
            if (t.rune(pos - 1) == '\n') break;
        }
        return pos;
    }
    fn rune(t: *Text, i: usize) u21 {
        return if (i < t.output.items.len) t.output.items[i] else t.input.items[i - t.output.items.len];
    }
    fn label(t: *Text, msg: Str) !void {
        if (msg.len == 0 or msg[0] != ';' or msg.len > 4096) return;
        const title = msg[1..];
        if (std.mem.eql(u8, title, "*9term-hold+")) {
            t.hold = true;
            return;
        }
        if (std.mem.indexOfScalar(u8, title, 0) != null or !std.unicode.utf8ValidateSlice(title)) return;
        t.title.clearRetainingCapacity();
        try t.title.appendSlice(t.a, title);
        t.relabel = true;
    }
    fn directory(t: *Text) Str {
        const title = t.title.items;
        if (title.len == 0) return ".";
        if (std.mem.lastIndexOfScalar(u8, title, '/')) |slash| {
            if (slash + 1 < title.len and title[slash + 1] == '-') return title[0..@max(1, slash)];
        }
        return title;
    }
    fn word(c: u21) bool {
        return c > 0xa0 or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
    }
    fn doubleClick(t: *Text, at: usize) void {
        t.anchor = at;
        t.end = at;
        const before = if (at == 0) '\n' else t.rune(at - 1);
        const after = if (at == t.len()) '\n' else t.rune(at);
        // wdoubleclick checks the opening side of each delimiter class
        // before its closing side. A bracket beats a line break or quote.
        const brackets = [_][2]u21{
            .{ '{', '}' }, .{ '[', ']' }, .{ '(', ')' }, .{ '<', '>' },
            .{ '«', '»' },
            .{ '⁽', '⁾' },
            .{ '〈', '〉' },
            .{ '⟦', '⟧' },
            .{ '⟨', '⟩' },
            .{ '⟪', '⟫' },
            .{ '﹙', '﹚' },
            .{ '﹛', '﹜' },
            .{ '﹝', '﹞' },
            .{ '（', '）' },
            .{ '［', '］' },
            .{ '｛', '｝' },
        };
        for (brackets) |pair| if (before == pair[0]) return t.match(pair[0], pair[1], true);
        for (brackets) |pair| if (after == pair[1]) return t.match(pair[1], pair[0], false);
        if (before == '\n' or after == '\n') return t.match('\n', '\n', before == '\n');
        const quotes = "'\"\x60";
        for (quotes) |q| if (before == q) return t.match(q, q, true);
        for (quotes) |q| if (after == q) return t.match(q, q, false);
        while (t.end < t.len() and word(t.rune(t.end))) t.end += 1;
        while (t.anchor > 0 and word(t.rune(t.anchor - 1))) t.anchor -= 1;
    }
    fn match(t: *Text, start: u21, stop: u21, forward: bool) void {
        var i = t.anchor;
        var depth: usize = 1;
        while (if (forward) i < t.len() else i > 0) {
            if (!forward) i -= 1;
            const c = t.rune(i);
            if (c == stop) depth -= 1 else if (c == start) depth += 1;
            if (depth == 0) break;
            if (forward) i += 1;
        }
        if (depth != 0 and start != '\n') return;
        if (forward) t.end = i else t.anchor = i + @as(usize, @intFromBool(depth == 0));
        if (start == '\n' and t.end < t.len()) t.end += 1;
    }
    fn complete(t: *Text, io: Io, base: Io.Dir) !void {
        if (t.cursor < t.len() and t.rune(t.cursor) > ' ') return;
        var first = t.cursor;
        while (first > 0 and t.rune(first - 1) > ' ') first -= 1;
        const s = try t.encode(first, t.cursor);
        defer t.a.free(s);
        const slash = std.mem.lastIndexOfAny(u8, s, if (windows) "/\\" else "/");
        const start = if (slash) |i| i + 1 else 0;
        const path = s[0..start];
        const root = if (std.fs.path.isAbsolute(path)) "" else t.directory();
        const joined = try std.fs.path.join(t.a, &.{ root, path });
        defer t.a.free(joined);
        // wind.c:namecomplete cleans the directory before lookup, so a
        // cancelled component need not exist. Keep native Windows paths.
        const dir = if (windows) joined else @import("path.zig").cleanname(joined);
        var result = try @import("complete.zig").complete(t.a, io, base, dir, s[start..]) orelse return;
        defer result.deinit();
        if (result.advance) {
            var bytes = result.string orelse return;
            while (utf.decode(bytes)) |r| {
                try t.insert(r.value);
                bytes = bytes[r.width..];
            }
            t.show = t.cursor;
            t.last_input = t.cursor;
        } else {
            var candidates = Io.Writer.Allocating.init(t.a);
            defer candidates.deinit();
            const out = &candidates.writer;
            try out.writeAll(if (result.nmatch == 0) "[no matches in " else "[");
            if (result.filename.len > 32) try out.print("{d} files", .{result.filename.len}) else for (result.filename, 0..) |name, i| {
                if (i != 0) try out.writeByte(' ');
                try out.writeAll(name);
            }
            try out.writeAll("]\n");
            const here = if (std.mem.lastIndexOfScalar(u21, t.output.items, '\n')) |j| j + 1 else 0;
            var runes: Runes = .empty;
            defer runes.deinit(t.a);
            var bytes = candidates.written();
            while (utf.decode(bytes)) |r| {
                try runes.append(t.a, r.value);
                bytes = bytes[r.width..];
            }
            const boundary = t.output.items.len;
            try t.output.insertSlice(t.a, here, runes.items);
            // showcandidates selects the old q0 plus the listing length,
            // even when completing an earlier line above the host prompt.
            t.cursor += runes.items.len;
            if (here < t.last_input) t.last_input += runes.items.len;
            t.adjustViewport(here, here, runes.items.len);
            t.trim(here, boundary);
        }
        t.anchor = 0;
        t.end = 0;
    }
    fn rewindLine(t: *Text, floor: usize) void {
        while (t.output.items.len > floor and t.output.items[t.output.items.len - 1] != '\n') _ = t.output.pop();
    }
    fn selectionStart(t: *const Text) usize {
        return if (t.anchor == t.end) t.cursor else @min(t.anchor, t.end);
    }
    fn carriageWidth(t: *const Text, boundary: usize) usize {
        // wbswidth measures backwards from q0 in the transcript as it
        // stood before this write, stopping at qh for pending input.
        const q0 = t.selectionStart();
        const prefix = if (q0 > boundary) t.input.items[0 .. q0 - boundary] else t.output.items[0..q0];
        const start = if (std.mem.lastIndexOfScalar(u21, prefix, '\n')) |i| i + 1 else 0;
        return prefix.len - start;
    }
    fn receive(t: *Text, data: Str) !void {
        return t.receiveHost(data, null);
    }
    fn receiveHost(t: *Text, data: Str, follow_end: ?usize) !void {
        if (t.conpty or (t.used == 0 and std.mem.findScalar(u8, data, 0) == null and std.unicode.utf8ValidateSlice(data)))
            return t.receiveFrame(data, follow_end);

        // rcoutputproc converts the whole read to runes before label()
        // and WCwrite. NUL disappears, and even invalid lead bytes wait
        // for fullrune before a following control can take effect.
        const joined = try std.mem.concat(t.a, u8, &.{ t.incomplete[0..t.used], data });
        defer t.a.free(joined);
        var frame = Io.Writer.Allocating.init(t.a);
        defer frame.deinit();
        var remaining: Str = joined;
        while (utf.fullrune(remaining)) {
            const r = utf.decode(remaining).?;
            if (r.value != 0) try utf.write(&frame.writer, r.value);
            remaining = remaining[r.width..];
        }
        t.used = 0;
        if (frame.written().len != 0) try t.receiveFrame(frame.written(), follow_end);
        t.used = remaining.len;
        @memcpy(t.incomplete[0..t.used], remaining);
    }
    fn receiveFrame(t: *Text, data: Str, follow_end: ?usize) !void {
        if (data.len != 0) t.keep_thumb = false;
        const boundary = t.output.items.len;
        var inserted_at = boundary;
        // 9term.c label scans backwards within one PTY read, removing
        // only the last message. Incomplete prefixes stay in the text.
        var skip_start = data.len;
        var skip_end = data.len;
        if (!t.conpty) {
            if (std.mem.lastIndexOfScalar(u8, data, 7)) |bell| {
                if (std.mem.lastIndexOf(u8, data[0..bell], "\x1b];")) |start| {
                    try t.label(data[start + 2 .. bell]);
                    skip_start = start;
                    skip_end = bell + 1;
                }
            }
        }
        for (data, 0..) |byte, index| {
            if (index >= skip_start and index < skip_end) continue;
            // ConPTY escape sequences can span multiple reads.
            switch (t.escape) {
                .esc => {
                    if (byte == ']') t.osc.clearRetainingCapacity();
                    if (byte == '[') t.csi_count = 0;
                    t.escape = switch (byte) {
                        '[' => .csi,
                        ']' => .osc,
                        else => .none,
                    };
                    continue;
                },
                .csi => {
                    if (byte >= 0x40 and byte <= 0x7e) {
                        t.escape = .none;
                        // ConPTY can echo spaces as erase-to-end followed
                        // by cursor-forward. Keep that gap in the transcript.
                        if (byte == 'C') if (t.csi_count) |count| {
                            if (t.cr) {
                                t.rewindLine(0);
                                inserted_at = @min(inserted_at, t.output.items.len);
                            }
                            t.cr = false;
                            try t.output.appendNTimes(t.a, ' ', @min(t.columns, @max(1, count)));
                        };
                    } else if (std.ascii.isDigit(byte)) {
                        if (t.csi_count) |v| t.csi_count = v *| 10 +| (byte - '0');
                    } else t.csi_count = null;
                    continue;
                },
                .osc => {
                    if (byte == 7) {
                        try t.label(t.osc.items);
                        t.escape = .none;
                    } else if (byte == 27) t.escape = .osc_end else if (t.osc.items.len <= 4096) try t.osc.append(t.a, byte);
                    continue;
                },
                .osc_end => {
                    if (byte == 92) try t.label(t.osc.items);
                    t.escape = if (byte == '\\') .none else .osc;
                    continue;
                },
                .none => {},
            }
            if (t.conpty and byte == 27) {
                t.escape = .esc;
                continue;
            }
            // Unix wctl coalesces a run of carriage returns before
            // deciding whether the next rune replaces the line.
            if (t.cr and !t.conpty and byte == '\r') continue;
            if (t.cr and byte != '\n') {
                if (t.conpty) {
                    t.rewindLine(0);
                    inserted_at = @min(inserted_at, t.output.items.len);
                } else {
                    t.rewindLine(boundary);
                    if (t.output.items.len == boundary) inserted_at = boundary -| t.carriageWidth(boundary);
                }
            }
            t.cr = false;
            if (byte == '\r') {
                t.cr = true;
                continue;
            }
            if (byte == 8) {
                if (!t.conpty and t.output.items.len == boundary) {
                    inserted_at -|= 1;
                } else if (t.output.items.len != 0 and (!t.conpty or t.output.items[t.output.items.len - 1] != '\n')) {
                    _ = t.output.pop();
                    inserted_at = @min(inserted_at, t.output.items.len);
                }
                continue;
            }
            if (byte == 0 or (t.conpty and byte < 32 and byte != '\t' and byte != '\n')) continue;
            t.incomplete[t.used] = byte;
            t.used += 1;
            while (t.used > 0) {
                const n = std.unicode.utf8ByteSequenceLength(t.incomplete[0]) catch 1;
                if (t.used < n) break;
                const r = utf.decode(t.incomplete[0..t.used]).?;
                try t.output.append(t.a, r.value);
                t.used -= r.width;
                std.mem.copyForwards(u8, t.incomplete[0..t.used], t.incomplete[r.width..][0..t.used]);
            }
        }
        // A final CR ends a Unix console write as a newline. ConPTY
        // may split a cursor movement across reads, so keep its state.
        if (t.cr and !t.conpty) {
            try t.output.append(t.a, '\n');
            t.cr = false;
        }
        // Unix WCwrite first reduces the current write, then deletes
        // initial backspaces from qh and inserts the remaining runes.
        if (!t.conpty and inserted_at < boundary)
            t.output.replaceRangeAssumeCapacity(inserted_at, boundary - inserted_at, &.{});
        for ([_]*usize{ &t.cursor, &t.anchor, &t.end }) |pos| {
            if (pos.* >= boundary) {
                pos.* = t.output.items.len + (pos.* - boundary);
            } else if (!t.conpty and pos.* >= inserted_at) {
                pos.* = t.output.items.len;
            } else pos.* = @min(pos.*, t.output.items.len);
        }
        t.last_input = if (t.last_input > boundary)
            t.output.items.len + (t.last_input - boundary)
        else
            @min(t.last_input, if (t.conpty) t.output.items.len else inserted_at);
        // wind.c checks qh inclusively after any initial backspaces and
        // before inserting the new output. Deleting into the visible page
        // brings qh back into view even if it was initially below it.
        const follow = if (follow_end) |end| boundary >= t.visible_start and inserted_at <= end else false;
        t.adjustViewport(inserted_at, boundary, t.output.items.len - inserted_at);
        if (t.output.items.len > inserted_at) t.trim(inserted_at, inserted_at);
        if (follow) t.show = t.output.items.len;
        t.anchor = @min(t.anchor, t.len());
        t.end = @min(t.end, t.len());
    }
    // wdelete preserves the first visible rune unless the deletion
    // reaches it. In that case the page starts at the cut. A following
    // winsert moves the page only when strictly before its new origin.
    fn adjustViewport(t: *Text, begin: usize, stop: usize, inserted: usize) void {
        if (t.visible_start <= begin) return;
        t.visible_start = if (t.visible_start <= stop)
            begin
        else
            t.visible_start - (stop - begin) + inserted;
        t.origin = t.visible_start;
    }
    fn trim(t: *Text, at: usize, boundary: usize) void {
        const dropped = t.history.discard(t.len(), at, t.visible_start, boundary);
        if (dropped == 0) return;
        t.output.replaceRangeAssumeCapacity(0, dropped, &.{});
        t.dropped += dropped;
        t.visible_start -= dropped;
        if (t.origin) |*pos| pos.* -|= dropped;
        if (t.show) |*pos| pos.* -|= dropped;
        t.last_input -|= dropped;
        t.cursor -|= dropped;
        t.anchor -|= dropped;
        t.end -|= dropped;
    }
    fn erase(t: *Text, begin: usize, stop: usize) void {
        const boundary = t.output.items.len;
        if (stop > boundary) t.input.replaceRangeAssumeCapacity(begin -| boundary, stop - @max(begin, boundary), &.{});
        if (begin < boundary) t.output.replaceRangeAssumeCapacity(begin, @min(stop, boundary) - begin, &.{});
        t.adjustViewport(begin, stop, 0);
        t.last_input -= @min(stop, t.last_input) -| begin;
        t.cursor = begin;
    }
    fn cut(t: *Text) void {
        if (t.anchor == t.end) return;
        t.erase(@min(t.anchor, t.end), @max(t.anchor, t.end));
        t.anchor = 0;
        t.end = 0;
    }
    fn look(t: *Text, g: *Grid) !void {
        const i = @min(t.anchor, t.end);
        const j = @max(t.anchor, t.end);
        // wlook requires room for two copies of the selection before
        // searching. A long suffix can otherwise match an overlapping prefix.
        if (i == j or j - i > t.len() / 2) return;
        const all = try std.mem.concat(t.a, u21, &.{ t.output.items, t.input.items });
        defer t.a.free(all);
        const target = all[i..j];
        const at = std.mem.indexOfPos(u21, all, j, target) orelse std.mem.indexOf(u21, all[0..j], target) orelse return;
        t.anchor = at;
        t.end = at + target.len;
        t.cursor = t.end;
        t.show = at;
        try g.layout(t);
    }
    fn rawInput(t: *Text, session: anytype, data: Str, newline: bool) !void {
        if (t.hold) {
            try t.raw_queue.appendSlice(t.a, data);
            if (newline) try t.raw_queue.append(t.a, '\n');
            return;
        }
        // WCread consumes editable text first, then raw input that never
        // enters the transcript. Send can queue raw bytes during hold.
        if (t.input.items.len != 0) try t.submit(session, t.input.items.len);
        if (t.raw_queue.items.len != 0) {
            try session.send(t.raw_queue.items);
            t.raw_queue.clearRetainingCapacity();
        }
        if (data.len != 0) try session.send(data);
        if (newline) try session.send("\n");
    }
    fn commitLines(t: *Text, session: anytype) !void {
        const last = std.mem.lastIndexOfAny(u21, t.input.items, &.{ 4, '\n' });
        if (t.raw_mode and (last != null or t.raw_queue.items.len != 0)) return t.rawInput(session, "", false);
        if (last) |at| try t.submit(session, at + 1);
    }
    fn submit(t: *Text, session: anytype, n: usize) !void {
        const bytes = try t.encode(t.output.items.len, t.output.items.len + n);
        defer t.a.free(bytes);
        if (!windows and t.local_echo and session.cooked()) try t.echo.expect(t.a, bytes);
        try session.send(bytes);
        // Advance qh in place, even when forced cooked mode is used
        // with a child that disabled echo. Keep partial lines editable.
        if (t.local_echo) {
            try t.output.appendSlice(t.a, t.input.items[0..n]);
            t.input.replaceRangeAssumeCapacity(0, n, &.{});
            return;
        }
        const boundary = t.output.items.len;
        t.input.replaceRangeAssumeCapacity(0, n, &.{});
        t.adjustViewport(boundary, boundary + n, 0);
        for ([_]*usize{ &t.cursor, &t.anchor, &t.end, &t.last_input }) |pos| {
            if (pos.* > boundary) pos.* = @max(boundary, pos.* -| n);
        }
    }
    fn insertSlice(t: *Text, chars: []const u21) !void {
        const boundary = t.output.items.len;
        if (t.cursor < boundary) {
            try t.output.insertSlice(t.a, t.cursor, chars);
        } else try t.input.insertSlice(t.a, t.cursor - boundary, chars);
        t.adjustViewport(t.cursor, t.cursor, chars.len);
        if (t.cursor < t.last_input) t.last_input += chars.len;
        t.cursor += chars.len;
        if (chars.len != 0) t.trim(t.cursor - chars.len, boundary);
    }
    fn insert(t: *Text, ch: u21) !void {
        try t.insertSlice(&.{ch});
    }
    fn encode(t: *Text, begin: usize, stop: usize) ![]u8 {
        var bytes = Io.Writer.Allocating.init(t.a);
        defer bytes.deinit();
        for (begin..stop) |i| try utf.write(&bytes.writer, t.rune(i));
        return bytes.toOwnedSlice();
    }
    fn localKey(t: *const Text, k: u32, cooked: bool) bool {
        if (cooked) return true;
        // ConPTY needs console navigation sequences. On Unix wkeyctl
        // handles navigation, hold and edits before the end locally.
        if (windows) return false;
        if (t.hold or t.cursor != t.len() or t.anchor != t.end) return true;
        return switch (k) {
            1, 5, 27, 0x80, 0xf00d, 0xf00e, 0xf00f, 0xf011, 0xf012, 0xf013, 0xf018 => true,
            else => false,
        };
    }
    fn key(t: *Text, session: anytype, k: u32, local: bool, rows: usize) !void {
        if (k == 0) return;
        if (!local) {
            const seq: ?Str = if (!windows) null else switch (k) {
                0xf011 => "\x1b[D",
                0xf012 => "\x1b[C",
                0xf00e => "\x1b[A",
                0x80 => "\x1b[B",
                10 => "\r",
                else => null,
            };
            if (seq) |s| return session.send(s);
            var buf: [4]u8 = undefined;
            if (k > utf.max) return;
            const n = try std.unicode.utf8Encode(@intCast(k), &buf);
            if (!windows) return t.rawInput(session, buf[0..n], false);
            return session.send(buf[0..n]);
        }
        switch (k) {
            0xf00e, 0xf00f => {
                // wind.c rounds keyboard motion down, even to zero in
                // a short frame. back(0) can still unwrap a partial line.
                t.back_lines = (if (k == 0xf00e) rows else 2 * rows) / 3;
                return;
            },
            0x80, 0xf013 => {
                t.top +|= (if (k == 0x80) rows else 2 * rows) / 3;
                return;
            },
            1, 5, 0xf011, 0xf012 => {
                // Move from q0 (q1 for Right), leaving selected text intact.
                const selected = t.anchor != t.end;
                const q0 = t.selectionStart();
                const q1 = if (selected) @max(t.anchor, t.end) else t.cursor;
                // A blocked motion must not collapse a selection. Ctrl-E
                // always resets the selection, including at a line end.
                if (k == 0xf011 and q0 == 0) return;
                if (k == 0xf012 and q1 == t.len()) return;
                if (k == 1 and (q0 == 0 or q0 == t.output.items.len or t.rune(q0 - 1) == '\n')) return;
                t.cursor = if (k == 0xf012) q1 else q0;
                switch (k) {
                    1 => {
                        const stop = if (t.cursor >= t.output.items.len) t.output.items.len else 0;
                        while (t.cursor > stop and t.rune(t.cursor - 1) != '\n') t.cursor -= 1;
                    },
                    5 => while (t.cursor < t.len() and t.rune(t.cursor) != '\n') {
                        t.cursor += 1;
                    },
                    0xf011 => t.cursor -= 1,
                    0xf012 => t.cursor += 1,
                    else => unreachable,
                }
                t.anchor = 0;
                t.end = 0;
                t.show = t.cursor;
                return;
            },
            27 => {
                t.hold = !t.hold;
                if (!t.hold) try t.commitLines(session);
                return;
            },
            127, 3 => if (k == 127 or t.intr == 3) {
                // Advancing qh abandons the pending input, leaving the
                // text visible. DEL preserves the current selection.
                try t.output.appendSlice(t.a, t.input.items);
                t.input.clearRetainingCapacity();
                if (k == 127) t.hold = false;
                t.show = t.len();
                // wkeyctl remembers q0 even for a forward drag.
                t.last_input = t.selectionStart();
                return session.send(&.{t.intr});
            },
            else => {},
        }
        t.cut();
        const history = t.cursor < t.output.items.len;
        // Erase keys stop at both the host boundary and the first
        // displayed rune, including when a long line wraps offscreen.
        const stop = @max(t.visible_start, if (history) 0 else t.output.items.len);
        // wdelete updates the frame without calling wshow or wscrdraw.
        // Keep the old thumb until a motion, insertion or full redraw.
        const erase_key = k == 8 or k == 21 or k == 23;
        if (erase_key) {
            t.keep_thumb = true;
            if (t.cursor == 0 or t.cursor == t.output.items.len) return;
            // wkeyctl records iq1 even if clipping at org leaves no
            // visible characters to erase.
            if (t.cursor <= stop) {
                t.last_input = t.cursor;
                return;
            }
        }
        defer {
            if (!erase_key) t.show = t.cursor;
            t.last_input = t.cursor;
        }
        switch (k) {
            8 => if (t.cursor > stop) t.erase(t.cursor - 1, t.cursor),
            21, 23 => {
                var start = t.cursor;
                // wbswidth eats exactly one newline at the start of a held line.
                if (start > stop and t.rune(start - 1) == '\n') return t.erase(start - 1, start);
                if (k == 23) while (start > stop and t.rune(start - 1) != '\n' and !word(t.rune(start - 1))) {
                    start -= 1;
                };
                while (start > stop and t.rune(start - 1) != '\n' and (k == 21 or word(t.rune(start - 1)))) start -= 1;
                t.erase(start, t.cursor);
            },
            4, 10 => {
                try t.insert(@intCast(k));
                if (!history and !t.hold) try t.commitLines(session);
            },
            // wkeyctl inserts any remaining character literally, including
            // control bytes that belong to the child's line discipline.
            else => if (k <= utf.max) try t.insert(@intCast(k)),
        }
    }
};
// Like wselect, only a completed point click primes a double-click.
// Preserve the expanded selection through sub-three-pixel mouse jitter.
const Selection = struct {
    released: ?u32 = null,
    start: ?d.Point = null,
    expanded: bool = false,
    clicked: usize = 0,
    outside: ?d.Point = null,
    due: i64 = 0,

    fn track(s: *Selection, g: *const Grid, pos: d.Point) void {
        const bottom = 1 + @as(i32, @intCast(g.rows)) * g.lh;
        if (s.start == null or (pos.y >= 1 and pos.y <= bottom)) {
            s.outside = null;
            return;
        }
        if (s.outside == null) s.due = 0;
        s.outside = pos;
    }
    // frselect scrolls one more row for each font height past the frame,
    // then waits 100 ms. Keep processing PTY output between scrolls.
    fn scroll(s: *Selection, t: *Text, g: *Grid, now: i64) !i32 {
        const pos = s.outside orelse return -1;
        if (s.due > now) return @intCast(s.due - now);
        const bottom = 1 + @as(i32, @intCast(g.rows)) * g.lh;
        const previous = g.lines.items[g.first];
        if (pos.y < 1) {
            const count: usize = @intCast(1 + @divTrunc(1 - pos.y, g.lh));
            try g.setOrigin(t, t.back(previous, count));
        } else if (pos.y > bottom and g.frameEnd(t) < t.len()) {
            // wframescroll uses frcharofpt within the current frame only.
            // A final newline filling its last row already reaches EOF.
            const rows: usize = @intCast(1 + @divTrunc(pos.y - bottom, g.lh));
            g.first += @min(rows, g.rows);
        }
        if (g.lines.items[g.first] == previous) {
            s.outside = null;
            return -1;
        }
        t.top = g.first;
        t.keep_thumb = false;
        s.update(t, g.hit(t, pos), pos, 0, false);
        s.due = now + 100;
        return 0;
    }

    fn update(s: *Selection, t: *Text, at: usize, pos: d.Point, time: u32, press: bool) void {
        if (press) {
            s.start = pos;
            s.clicked = at;
            // wselect compares selectq with the current q0. A key or
            // incoming output may have moved it since the first click.
            s.expanded = t.anchor == t.end and at == t.cursor and
                s.released != null and time -% s.released.? < 500;
            if (s.expanded) {
                t.doubleClick(at);
                // Only a drag starting at the expanded q0 can retry
                // the double-click on release.
                if (t.anchor != at) s.released = null;
            } else {
                s.released = null;
                t.anchor = at;
                t.end = at;
            }
        } else {
            const start = s.start orelse return;
            if (s.expanded and @abs(pos.x - start.x) < 3 and @abs(pos.y - start.y) < 3) return;
            if (s.expanded) {
                // wselect resets the threshold event to the original
                // press before frselect starts reading drag positions.
                s.expanded = false;
                t.anchor = @min(s.clicked, t.len());
                t.end = t.anchor;
            } else t.end = at;
        }
        t.cursor = t.end;
    }
    fn release(s: *Selection, t: *Text, time: u32) void {
        if (s.start == null) return;
        if (s.expanded or t.anchor != t.end) {
            s.released = null;
        } else if (s.released != null and time -% s.released.? < 500) {
            s.released = null;
            t.doubleClick(t.anchor);
            t.cursor = t.end;
        } else s.released = time;
        s.expanded = false;
        s.start = null;
        s.outside = null;
    }
};
// wscroll keeps the gesture until release, including while the
// pointer is outside the track. Never sleep in the PTY event loop.
const Scroll = struct {
    button: u32,
    y: ?i32 = null,
    due: i64 = 0,

    fn bar(height: i32) d.Rectangle {
        return d.Rect(1, 1, 13, height - 1);
    }

    fn thumb(track: d.Rectangle, start: usize, end: usize, total: usize) d.Rectangle {
        var r = track;
        r.max.x -= 1; // wscrdraw paints the rightmost column grey.
        if (total == 0) return r;

        // scrpos scales all three rune positions in 1024-rune units
        // for long transcripts, before rounding to pixel coordinates.
        const shift: u5 = if (total > 1024 * 1024) 10 else 0;
        const n = total >> shift;
        const h: u64 = @intCast(d.Dy(track));
        r.min.y += @intCast(h * (start >> shift) / n);
        r.max.y -= @intCast(h * (n - (end >> shift)) / n);
        if (d.Dy(r) < 2) {
            if (r.min.y + 2 <= track.max.y)
                r.max.y = r.min.y + 2
            else
                r.min.y = @max(track.min.y, r.max.y - 2);
        }
        return r;
    }

    fn move(s: *Scroll, p: d.Point, height: i32, now: i64) bool {
        if (p.x < 2 or p.x >= 12) {
            s.y = null;
            return false;
        }
        const y = std.math.clamp(p.y, 2, @max(2, height - 2));
        const previous = s.y;
        s.y = y;
        if (previous == y) return false;
        if (s.button == 2) return true;
        if (previous == null) {
            s.due = now + 300;
        } else {
            if (@abs(previous.? - y) <= 2 or s.due > now + 100) return false;
            s.due = now + 100;
        }
        return true;
    }
    fn delay(s: Scroll, now: i64) i32 {
        if (s.y == null or s.button == 2) return -1;
        return @intCast(std.math.clamp(s.due - now, 0, 300));
    }
};

fn tabStop(value: Str) u16 {
    var digits = std.mem.trimStart(u8, value, " \t\n\r\x0b\x0c");
    if (std.mem.startsWith(u8, digits, "+")) digits = digits[1..];
    const hex = std.ascii.startsWithIgnoreCase(digits, "0x");
    const base: u8 = if (hex) 16 else if (std.mem.startsWith(u8, digits, "0")) 8 else 10;
    if (hex) digits = digits[2..];
    var width: u16 = 0;
    for (digits) |ch| {
        const digit = std.fmt.charToDigit(ch, base) catch break;
        width = std.math.mul(u16, width, base) catch return 4;
        width = std.math.add(u16, width, digit) catch return 4;
    }
    return if (width == 0) 4 else width;
}

const Grid = struct {
    a: Alloc,
    rows: usize,
    cols: usize,
    tab: usize,
    cw: i32,
    lh: i32,
    lines: std.ArrayList(usize) = .empty,
    first: usize = 0,
    last_thumb: ?d.Rectangle = null,
    fn advance(g: *const Grid, col: usize, ch: u21) usize {
        if (ch != '\t') return 1;
        const step = g.tab - col % g.tab;
        // libframe falls back to one space when the next stop would
        // extend beyond the right edge of the text rectangle.
        return if (col + step <= g.cols) step else 1;
    }
    fn wheel(g: *const Grid, t: *Text, up: bool, setting: ?[]const u8) void {
        const step: usize = @intCast(@max(1, d.mousescrollsize(setting, @intCast(g.rows))));
        if (up) {
            t.back_lines = step;
            return;
        }
        // frcharofpt cannot advance beyond the visible frame.
        t.top +|= @min(step, g.rows);
    }
    fn frameEnd(g: *const Grid, t: *const Text) usize {
        const row = g.first + g.rows;
        return if (row < g.lines.items.len) g.lines.items[row] else t.len();
    }
    fn jump(g: *Grid, t: *Text, home: bool) void {
        const lines = g.lines.items;
        const end = g.frameEnd(t);
        if (if (home) lines[g.first] > t.last_input else end < t.last_input) {
            t.origin = t.back(t.last_input, 1);
        } else {
            t.show = if (home) 0 else t.len();
        }
    }
    fn layout(g: *Grid, t: *Text) !void {
        if (t.origin != null or t.back_lines != null or t.top != g.first or t.show != null) t.keep_thumb = false;
        // wresize keeps the first visible rune, even partway through
        // a wrapped line. Account for scrollback removed since the last frame.
        // Down, PageDown and wheel motion use frcharofpt at the target
        // row. Below a partial last line that returns the end of the text.
        var origin = if (t.top < g.lines.items.len)
            g.lines.items[t.top] -| t.dropped
        else if (t.top != 0) t.len() else 0;
        if (t.origin) |at| {
            origin = at;
            t.origin = null;
            t.top = 0;
        }
        if (t.back_lines) |count| {
            origin = t.back(@min(origin, t.len()), count);
            t.back_lines = null;
            t.top = 0;
        }
        if (t.dropped != 0 and origin == 0) t.top = 0;
        t.dropped = 0;
        try g.reflow(t, origin);
        if (t.show) |q| {
            t.show = null;
            const at = @min(q, t.len());
            if (!g.visible(t, at)) {
                // wshow leaves a fifth of the frame for more output,
                // then advances past wrapped lines until the target fits.
                const start = t.back(at, 4 * g.rows / 5);
                if (!(at > origin and start < origin)) try g.setOrigin(t, start);
                while (g.first + g.rows < g.lines.items.len and at > g.lines.items[g.first + g.rows]) {
                    try g.setOrigin(t, t.nextLine(g.lines.items[g.first] + 1));
                }
            }
        }
        t.top = g.first;
        t.visible_start = g.lines.items[g.first];
    }
    fn setOrigin(g: *Grid, t: *Text, start: usize) !void {
        // Most origins already fall on existing line boundaries.
        while (g.first > 0 and g.lines.items[g.first] > start) g.first -= 1;
        while (g.first + 1 < g.lines.items.len and g.lines.items[g.first] < start) g.first += 1;
        if (g.lines.items[g.first] != start) try g.reflow(t, start);
    }
    fn reflow(g: *Grid, t: *Text, origin: usize) !void {
        g.lines.clearRetainingCapacity();
        try g.lines.append(g.a, 0);
        var x: usize = 0;
        for (0..t.len()) |i| {
            const c = t.rune(i);
            x += g.advance(x, c);
            const wrap = x >= g.cols and i + 1 < t.len() and t.rune(i + 1) != '\n';
            if (c == '\n' or wrap or i + 1 == origin) {
                if (i + 1 == origin) t.top = g.lines.items.len;
                try g.lines.append(g.a, i + 1);
                x = 0;
            }
        }
        g.first = @min(t.top, g.lines.items.len - 1);
    }
    fn visible(g: *const Grid, t: *const Text, at: usize) bool {
        // wshow treats the frame end as visible only at transcript EOF.
        const end = g.frameEnd(t);
        return g.lines.items[g.first] <= at and (at < end or (at == end and end == t.len()));
    }
    fn hit(g: *Grid, t: *Text, p: d.Point) usize {
        const y = g.first + @as(usize, @intCast(@divTrunc(@max(0, p.y - 1), g.lh)));
        if (y >= g.first + g.rows) return g.frameEnd(t);
        if (y >= g.lines.items.len) return t.len();
        var i = g.lines.items[y];
        const end = if (y + 1 < g.lines.items.len) g.lines.items[y + 1] else t.len();
        var x: i32 = left;
        var col: usize = 0;
        while (i < end) : (i += 1) {
            const c = t.rune(i);
            if (c == '\n') break;
            const step = g.advance(col, c);
            col += step;
            const w = g.cw * @as(i32, @intCast(step));
            if (p.x < x + w) break;
            x += w;
        }
        return i;
    }
    fn box(im: mem.Image, area: d.Rectangle, color: u32) void {
        var r = area;
        if (!d.rectclip(&r, im.r)) return;
        var y = r.min.y;
        while (y < r.max.y) : (y += 1) {
            var x = r.min.x;
            while (x < r.max.x) : (x += 1) im.put(d.Pt(x, y), color);
        }
    }
    // Plan 9 positions the white thumb by rune offsets, so a screen of
    // short lines occupies less of the track than a screen of long ones.
    fn scrollbar(g: *Grid, t: *Text, im: mem.Image) void {
        const track = Scroll.bar(im.r.max.y);
        if (d.Dy(track) <= 0) return;
        box(im, track, 0x999999);
        if (t.keep_thumb) if (g.last_thumb) |thumb| return box(im, thumb, 0xffffff);
        g.last_thumb = Scroll.thumb(track, g.lines.items[g.first], g.frameEnd(t), t.len());
        box(im, g.last_thumb.?, 0xffffff);
    }
    fn scrollAt(g: *const Grid, t: *Text, y: i32, height: i32, buttons: u32) void {
        t.keep_thumb = false;
        const span: usize = @intCast(@max(1, height - 4));
        const dy: usize = @intCast(std.math.clamp(y - 2, 0, @max(0, height - 4)));
        const line_height: usize = @intCast(g.lh);
        if (buttons & 1 != 0) {
            t.back_lines = dy / line_height;
        } else if (buttons & 4 != 0) {
            // wscroll uses frcharofpt for button 3. The text frame
            // starts one pixel above the inset track used by button 1.
            t.top +|= @min(g.rows, (dy + 1) / line_height);
        } else if (buttons & 2 != 0) {
            const offset = @min(dy, span -| 2);
            const target = if (t.len() > 1024 * 1024) (((t.len() >> 10) * offset / span) << 10) else t.len() * offset / span;
            t.origin = if (target == 0) 0 else t.nextLine(target);
        }
    }
    fn caret(g: *const Grid, im: mem.Image, x: i32, y: i32) void {
        // The frame's tick keeps its original black bitmap in hold mode.
        const ink: u32 = 0;
        const bottom = y + g.lh;
        box(im, d.Rect(x, y, x + 1, bottom), ink);
        box(im, d.Rect(x - 1, y, x + 2, y + 3), ink);
        box(im, d.Rect(x - 1, bottom - 3, x + 2, bottom), ink);
    }
    fn render(g: *Grid, t: *Text, font: *Font, im: mem.Image) !void {
        try g.layout(t);
        im.fill(0xffffffff);
        const lines = g.lines.items;
        g.scrollbar(t, im);
        const top = @min(t.anchor, t.end);
        const bottom = @max(t.anchor, t.end);
        const cursor = t.cursor;
        for (g.first..@min(lines.len, g.first + g.rows)) |row| {
            const y = 1 + @as(i32, @intCast(row - g.first)) * g.lh;
            const end = if (row + 1 < lines.len) lines[row + 1] else t.len();
            var col: usize = 0;
            var x: i32 = left;
            for (lines[row]..end) |i| {
                const c = t.rune(i);
                const step = g.advance(col, c);
                col += step;
                const w = g.cw * @as(i32, @intCast(step));
                if (i >= top and i < bottom) box(im, d.Rect(x, y, if (c == '\n') im.r.max.x - 1 else x + w, y + g.lh), 0xcccccc);
                if (i == cursor and top == bottom) g.caret(im, x, y);
                if (c != '\n' and c != '\t') if (try font.glyph(c)) |glyph| glyph.render(im, d.Pt(x, y), im.r, if (t.hold) 0x000099ff else 0x000000ff);
                x += w;
            }
            if (row + 1 == lines.len and end == cursor and top == bottom) g.caret(im, x, y);
        }
    }
};
const Action = enum { cut, paste, snarf, plumb, look, send, scroll, cook };
// The 9term menu uses libdraw's menuhit spacing and last-hit placement.
const Menu = struct {
    r: d.Rectangle,
    text: d.Rectangle,
    selected: ?Action,
    row: i32,
    first: i32,
    count: i32,
    const items = 8;
    const bg = 0xeaffea;
    const border = 0x88cc88;
    const high = 0x448844;

    fn labels(cook: bool, scroll: bool) [items]Str {
        return .{ "cut", "paste", "snarf", "plumb", "look", "send", if (scroll) "noscroll" else "scroll", if (cook) "nocook" else "cook" };
    }
    fn open(im: mem.Image, font: *Font, p: d.Point, last: Action, cook: bool, scroll: bool) !Menu {
        const row = font.height + 2;
        const count = std.math.clamp(@divTrunc(d.Dy(im.r) - 10, row), 1, items);
        const first = std.math.clamp(@as(i32, @backingInt(last)) - @divTrunc(count, 2), 0, items - count);
        var width: i32 = 0;
        for (labels(cook, scroll)) |label| width = @max(width, try font.stringWidth(label));
        const gap: i32 = if (count < items) 18 else 0;
        const w = width + gap + 8;
        const h = row * count + 8;
        const x = std.math.clamp(p.x - @divTrunc(w, 2), 0, @max(0, d.Dx(im.r) - w));
        const y = std.math.clamp(p.y - 4 - (@as(i32, @backingInt(last)) - first) * row - @divTrunc(font.height, 2), 0, @max(0, d.Dy(im.r) - h));
        const r = d.Rect(x, y, x + w, y + h);
        var text = d.insetrect(r, 4);
        text.min.x += gap;
        return .{ .r = r, .text = text, .row = row, .first = first, .count = count, .selected = last };
    }
    fn center(m: Menu) d.Point {
        const index = @as(i32, @backingInt(m.selected.?)) - m.first;
        return d.Pt(m.text.min.x + @divTrunc(d.Dx(m.text), 2), m.text.min.y + index * m.row + @divTrunc(m.row, 2));
    }
    fn track(m: Menu) d.Rectangle {
        var r = d.insetrect(m.r, 2);
        r.max.x = r.min.x + 14;
        return r;
    }
    fn select(m: *Menu, p: d.Point) void {
        m.selected = null;
        if (d.ptinrect(p, m.text)) {
            m.selected = @fromBackingInt(@intCast(m.first + @divTrunc(p.y - m.text.min.y, m.row)));
        } else if (m.count < items and d.ptinrect(p, m.track())) {
            const r = m.track();
            m.first = std.math.clamp(@divTrunc((p.y - r.min.y) * items, d.Dy(r)) - @divTrunc(m.count, 2), 0, items - m.count);
        }
    }
    fn draw(m: Menu, font: *Font, im: mem.Image, cook: bool, scroll: bool) !void {
        Grid.box(im, m.r, border);
        Grid.box(im, d.insetrect(m.r, 2), bg);
        if (m.count < items) {
            const r = m.track();
            var thumb = r;
            thumb.min.y += @divTrunc(d.Dy(r) * m.first, items);
            thumb.max.y = r.min.y + @divTrunc(d.Dy(r) * (m.first + m.count), items);
            Grid.box(im, thumb, border);
            Grid.box(im, d.insetrect(thumb, 1), high);
        }
        for (labels(cook, scroll), 0..) |label, i| {
            const index = @as(i32, @intCast(i)) - m.first;
            if (index < 0 or index >= m.count) continue;
            const y = m.text.min.y + index * m.row;
            const selected = m.selected == @as(Action, @fromBackingInt(@intCast(i)));
            if (selected) Grid.box(im, d.Rect(m.text.min.x - 2, y - 2, m.text.max.x + 2, y + m.row + 2), high);
            var x = @divTrunc(m.text.min.x + m.text.max.x - try font.stringWidth(label), 2);
            for (label) |ch| {
                const glyph = try font.glyph(ch) orelse continue;
                glyph.render(im, d.Pt(x, y), m.r, if (selected) 0xeaffeaff else 0xff);
                x += glyph.advance;
            }
        }
    }
};
const Editor = struct {
    // 9term uses libdraw snarf semantics. On X11, prefer PRIMARY and
    // publish each new selection to both PRIMARY and CLIPBOARD.
    clip: Clipboard = .{ .devdraw = true },
    cook: bool = false,
    scroll: bool = false,
    io: Io,
    env: *const Env,
    fn capture(e: *Editor, t: *Text) !void {
        if (t.anchor == t.end) return;
        const bytes = try t.encode(@min(t.anchor, t.end), @max(t.anchor, t.end));
        defer t.a.free(bytes);
        try e.clip.write(t.a, bytes);
    }
    fn complete(e: *Editor, t: *Text, base: Io.Dir) !void {
        // wkeyctl snarfs and cuts the selection before namecomplete
        // examines the word immediately to the left of q0.
        e.capture(t) catch {};
        t.cut();
        try t.complete(e.io, base);
    }
    fn plumbSpace(c: u21) bool {
        return c == ' ' or c == '\t' or c == '\n';
    }
    fn plumb(e: *Editor, t: *Text) !void {
        var i = @min(t.anchor, t.end);
        var j = @max(t.anchor, t.end);
        var attr: [:0]const u8 = "";
        var buf: [32]u8 = undefined;
        if (i == j) {
            i = t.cursor;
            j = t.cursor;
            while (i > 0 and !plumbSpace(t.rune(i - 1))) i -= 1;
            while (j < t.len() and !plumbSpace(t.rune(j))) j += 1;
            attr = try std.fmt.bufPrintSentinel(&buf, "click={d}", .{t.cursor - i}, 0);
        }
        if (j - i > 8192 - 1024) return;
        const bytes = try t.encode(i, j);
        defer t.a.free(bytes);
        const arg = try t.a.dupeSentinel(u8, bytes, 0);
        defer t.a.free(arg);
        const path = try t.a.dupeSentinel(u8, t.directory(), 0);
        defer t.a.free(path);
        _ = try @import("plumb.zig").run(e.io, t.a, e.env.get("USER") orelse "none", e.env, &.{ "-s", "rio", "-w", path, "-a", attr, "--", arg });
    }
    fn action(e: *Editor, act: Action, t: *Text, g: *Grid, session: anytype) !void {
        if (act == .cut or act == .paste) t.keep_thumb = false;
        switch (act) {
            .cut, .snarf => {
                try e.capture(t);
                if (act == .cut) t.cut();
            },
            .look => try t.look(g),
            .plumb => try e.plumb(t),
            .cook => e.cook = !e.cook,
            .scroll => {
                e.scroll = !e.scroll;
                if (e.scroll) t.show = t.len();
            },
            .send, .paste => {
                const send = act == .send;
                if (send) try e.capture(t);
                // riogetsnarf consumes a NUL-terminated string.
                const data = std.mem.sliceTo(try e.clip.read(t.a), 0);
                if (data.len == 0) return;
                const newline = send and data[data.len - 1] != '\n' and data[data.len - 1] != 4;
                if (!send) t.cut();
                // Unix button2menu and wpaste use w->rawing from the
                // last wkeyctl, initially false even for a raw child.
                const raw = if (windows) !e.cook and !session.cooked() else t.raw_mode;
                if (raw and (send or (!t.hold and t.cursor == t.len()))) {
                    if (send) {
                        t.cursor = t.len();
                        t.anchor = 0;
                        t.end = 0;
                    }
                    try t.rawInput(session, data, newline);
                } else {
                    if (send) {
                        t.cursor = t.len();
                        t.anchor = 0;
                        t.end = 0;
                    }
                    var runes: Runes = .empty;
                    defer runes.deinit(t.a);
                    var bytes = data;
                    while (utf.decode(bytes)) |r| {
                        try runes.append(t.a, r.value);
                        bytes = bytes[r.width..];
                    }
                    if (newline) try runes.append(t.a, '\n');
                    try t.insertSlice(runes.items);
                    if (!send) {
                        t.anchor = t.cursor - runes.items.len;
                        t.end = t.cursor;
                    }
                    if (t.cursor < t.output.items.len) return;
                    if (!t.hold) try t.commitLines(session);
                }
                // wpaste keeps the edited selection in place. Only Send
                // explicitly shows the end of the transcript.
                if (send) t.show = t.len();
            },
        }
    }
};
fn loadFont(io: Io, a: Alloc, env: *const Env, self: Str) !Font {
    if (env.get("font")) |path| if (path.len > 0) return Font.open(io, a, path);
    const bin = std.fs.path.dirname(self) orelse ".";
    const installed = std.fs.path.dirname(bin) orelse ".";
    const root = env.get("PLAN9") orelse installed;
    if (installedFont(io, a, root)) |font| return font else |err| {
        if (err == error.OutOfMemory) return err;
    }
    // A moved installation can leave PLAN9 pointing at a stale font tree.
    // Prefer the full local repertoire before falling back to libdraw's
    // built-in face. Explicit -f and $font still report failures above.
    if (!std.mem.eql(u8, root, installed) and std.fs.path.isAbsolute(self)) {
        if (installedFont(io, a, installed)) |font| return font else |err| {
            if (err == error.OutOfMemory) return err;
        }
    }
    return Font.openAt(io, a, installed, "*default*");
}

fn installedFont(io: Io, a: Alloc, root: Str) !Font {
    // libdraw's *default* embeds lucm/latin1.9 at 15 pixels with ascent
    // 13. Keep those metrics and the installed Unicode fallback ranges.
    var font = try Font.openAt(io, a, root, "#9/font/lucm/unicode.9.font");
    errdefer font.deinit();
    font.height = 15;
    font.ascent = 13;
    // Descriptors load subfonts lazily. A missing latin1.9 otherwise
    // yields zero-width glyphs and an unreadable shell prompt.
    if (try font.runeWidth('0') == 0) return error.BadFont;
    return font;
}
fn sendSnapshot(io: Io, a: Alloc, stream: Io.net.Stream, data: []u8) Io.Cancelable!void {
    defer a.free(data);
    defer stream.close(io);
    var buf: [4096]u8 = undefined;
    var out = stream.writer(io, &buf);
    out.interface.writeAll(data) catch return;
    out.interface.flush() catch return;
}
const post = @import("post9p.zig");
const Requests = Io.Queue(Io.net.Stream);
fn listenText(io: Io, a: Alloc, env: *const Env, name: Str) !post.Service {
    if (windows and env.get("NAMESPACE") == null) {
        // Use the user's private profile, never a globally shared temp path.
        const dir = env.get("LOCALAPPDATA") orelse return error.NamespaceNotSet;
        const path = try std.fs.path.join(a, &.{ dir, "Temp", name });
        defer a.free(path);
        return post.listenPath(io, a, path);
    }
    return post.listenSocket(io, a, env.get("USER") orelse "none", env, name);
}
// The Win32 message pump cannot poll a Unix-domain socket alongside the
// pseudoconsole. Keep the accept task independent of the mutable terminal.
fn acceptText(io: Io, listener: *Io.net.Server, requests: *Requests) Io.Cancelable!void {
    while (true) {
        const stream = listener.accept(io) catch |err| switch (err) {
            error.ConnectionAborted => continue,
            error.Canceled => return error.Canceled,
            else => return,
        };
        requests.putOne(io, stream) catch {
            stream.close(io);
            return;
        };
    }
}
fn drainText(io: Io, requests: *Requests) void {
    requests.close(io);
    while (requests.getOneUncancelable(io)) |stream| stream.close(io) else |_| {}
}
fn snapshot(clients: *Io.Group, stream: Io.net.Stream, io: Io, t: *Text) !void {
    errdefer stream.close(io);
    // textproc exposes the whole transcript, including queued input.
    // Copy before sending so editing can continue while the reader drains.
    const data = try t.encode(0, t.len());
    errdefer t.a.free(data);
    try clients.concurrent(io, sendSnapshot, .{ io, t.a, stream, data });
}
// 9term reports the whole display height and subtracts the scrollbar
// and its two borders for the terminal size. The text frame also leaves
// a four-pixel gap before the first glyph.
fn ptySize(size: Size, cw: i32, lh: i32) pty.Size {
    return .{
        .rows = @intCast(@max(1, @divTrunc(@as(i32, size.h), lh))),
        .cols = @intCast(@max(1, @divTrunc(@as(i32, size.w) - 14, cw))),
        .width = size.w,
        .height = size.h,
    };
}

pub fn run(io: Io, a: Alloc, environment: *const Env, self: Str, args: Args) !u8 {
    if (!pty.supported) return error.DisplayUnavailable;
    var env = try environment.clone(a);
    defer env.deinit();
    var requested: ?Size = null;
    var login = false;
    var cooked = false;
    var scroll = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const flags = args[i][1..];
        i += 1;
        if (std.mem.eql(u8, flags, "-")) break;
        for (flags, 0..) |c, j| switch (c) {
            'a' => {},
            'l' => login = true,
            'w' => try env.put("PLAN9_RIO", "1"),
            's' => scroll = true,
            'c' => cooked = true,
            'f', 'W' => {
                const v: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                    if (i == args.len) return error.Usage;
                    i += 1;
                    break :blk args[i - 1];
                };
                if (c == 'f') try env.put("font", v) else requested = try Size.parse(v);
                break;
            },
            else => return error.Usage,
        };
    }
    var font = try loadFont(io, a, &env, self);
    defer font.deinit();
    var size = requested orelse try @import("window.zig").initialSize(io, a, &env);
    const pad = 1;
    const cw = @max(1, try font.runeWidth('0'));
    if (size.w < left + pad + cw or size.h < font.height + 2 * pad) return error.SmallWindow;
    const cols: u16 = @intCast(@divTrunc(@as(i32, size.w) - left - pad, cw));
    var rows: u16 = @intCast(@divTrunc(@as(i32, size.h) - 2 * pad, font.height));
    const tab = tabStop(env.get("tabstop") orelse env.get("TABSTOP") orelse "4");
    var grid = Grid{ .a = a, .cols = cols, .rows = rows, .tab = tab, .cw = cw, .lh = font.height };
    defer grid.lines.deinit(a);
    var text = Text{ .a = a, .columns = cols, .local_echo = !windows };
    defer text.deinit();
    var screen = try mem.Image.init(a, d.Rect(0, 0, size.w, size.h), d.XRGB32);
    defer screen.deinit();
    var win: Window = undefined;
    try win.openResizable(io, a, &env, "9term", size.w, size.h);
    defer win.close();
    if (windows) win.notify_capture_loss = true;
    if (windows and rioMode(&env)) win.rio_pointers = true;
    try win.setCursor(cursors.bigarrow);
    var editor = Editor{ .io = io, .env = &env, .cook = cooked, .scroll = scroll };
    editor.clip.attach(io, &env, &win);
    defer editor.clip.deinit(a);
    var menu: ?Menu = null;
    var last: Action = .cut;
    var namebuf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&namebuf, "9term-text.{d}", .{std.Thread.getCurrentId()});
    var service: ?post.Service = listenText(io, a, &env, name) catch null;
    defer if (service) |*s| s.deinit(io);
    var queue: [4]Io.net.Stream = undefined;
    var requests = Requests.init(&queue);
    defer if (windows) drainText(io, &requests);
    var clients: Io.Group = .init;
    defer clients.cancel(io);
    if (windows) if (service) |*s| {
        try clients.concurrent(io, acceptText, .{ io, &s.listener, &requests });
    };
    try env.put("winid", "");
    if (service) |s| {
        const address = try std.fmt.allocPrint(a, "unix!{s}", .{s.path});
        defer a.free(address);
        try env.put("text9term", address);
    } else try env.put("text9term", "");
    const dimensions = ptySize(size, cw, font.height);
    var session = try pty.Session.startShell(io, a, &env, self, "9term", args[i..], dimensions, login);
    defer session.deinit();
    // An rc connected to ordinary pipes has no console driver to echo
    // completed lines. Keep the typed command in the scrollback ourselves.
    if (windows) text.local_echo = @import("conpty.zig").interactiveRc(args[i..]);
    var buttons: u32 = 0;
    var primary: u32 = 0;
    var chord: enum { none, edit, scroll } = .none;
    var selection: Selection = .{};
    var scrolling: ?Scroll = null;
    var dirty = true;
    var hold_frame = false;
    defer if (@hasDecl(Window, "setHold") and hold_frame) win.setHold(false) catch {};
    while (true) {
        if (dirty) {
            if (hold_frame != text.hold) {
                if (@hasDecl(Window, "setHold")) try win.setHold(text.hold);
                try win.setCursor(if (text.hold) hold_arrow else cursors.bigarrow);
                hold_frame = text.hold;
            }
            try grid.render(&text, &font, screen);
            if (menu) |popup| try popup.draw(&font, screen, editor.cook, editor.scroll);
            try win.present(screen);
            dirty = false;
        }
        const timeout = if (scrolling) |*hold| blk: {
            const now = Io.Timestamp.now(io, .awake).toMilliseconds();
            const delay = hold.delay(now);
            if (delay == 0) {
                grid.scrollAt(&text, hold.y.?, size.h, hold.button);
                hold.due = now + 100;
                dirty = true;
                break :blk 0;
            }
            break :blk delay;
        } else if (selection.outside != null) blk: {
            const delay = try selection.scroll(&text, &grid, Io.Timestamp.now(io, .awake).toMilliseconds());
            if (delay == 0) dirty = true;
            break :blk delay;
        } else -1;
        var keyboard = false;
        var output = false;
        var capture = false;
        if (windows) {
            output = session.ready();
            keyboard = try win.waitEvent(if (output) 0 else 10);
        } else if (@import("builtin").os.tag == .macos) {
            var fds = [_]std.posix.pollfd{
                .{ .fd = session.master.handle, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = if (service) |s| s.listener.socket.handle else -1, .events = std.posix.POLL.IN, .revents = 0 },
            };
            _ = try std.posix.poll(&fds, 0);
            output = fds[0].revents != 0;
            capture = fds[1].revents != 0;
            keyboard = try win.waitEvent(if (output or capture) 0 else 10);
        } else {
            var fds = [_]std.posix.pollfd{
                .{ .fd = win.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = session.master.handle, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = if (service) |s| s.listener.socket.handle else -1, .events = std.posix.POLL.IN, .revents = 0 },
            };
            const buffered = win.input.interface.bufferedLen() > 0;
            _ = try std.posix.poll(&fds, if (buffered) 0 else timeout);
            keyboard = buffered or fds[0].revents != 0;
            output = fds[1].revents != 0;
            capture = fds[2].revents != 0;
        }
        if (output) {
            var buf: [8192]u8 = undefined;
            const count = try session.read(&buf);
            if (count == 0) return 0;
            const n = if (windows) count else text.echo.cancel(buf[0..count]);
            try text.receiveHost(buf[0..n], if (editor.scroll) grid.frameEnd(&text) else null);
            if (text.relabel) {
                try win.label(text.title.items);
                text.relabel = false;
            }
            dirty = true;
        }
        if (windows) {
            var waiting: [1]Io.net.Stream = undefined;
            if (try requests.get(io, &waiting, 0) != 0) {
                try snapshot(&clients, waiting[0], io, &text);
            }
        } else if (capture) {
            try snapshot(&clients, try service.?.listener.accept(io), io, &text);
        }
        if (keyboard) switch (try win.event()) {
            .ignored => {
                if (win.takeResize()) |dims| {
                    const frame = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
                    screen.deinit();
                    screen = frame;
                    size = .{ .w = dims.w, .h = dims.h };
                    rows = @intCast(@max(1, @divTrunc(@as(i32, size.h) - 2 * pad, font.height)));
                    const columns: u16 = @intCast(@max(1, @divTrunc(@as(i32, size.w) - left - pad, cw)));
                    grid.rows = rows;
                    grid.cols = columns;
                    text.keep_thumb = false;
                    text.columns = columns;
                    try session.resize(ptySize(size, cw, font.height));
                    dirty = true;
                }
            },
            .close => return 0,
            .expose => try win.present(screen),
            .key => |k| {
                const cooked_key = editor.cook or session.cooked();
                text.raw_mode = !windows and !cooked_key;
                if (text.raw_mode and k == 127) text.hold = false;
                const editing = text.localKey(k, cooked_key);
                if (!windows and editing and (k == 3 or k == 127)) text.intr = session.interruptChar();
                const shortcut: ?Action = switch (k) {
                    0xf100 + 'c' => .snarf,
                    0xf100 + 'v' => .paste,
                    0xf100 + 'x' => .cut,
                    else => null,
                };
                if (shortcut) |act| {
                    editor.action(act, &text, &grid, &session) catch {};
                    dirty = true;
                    continue;
                }
                if (dirty and editing and (k == 0xf00d or k == 0xf018 or k == 0x80 or k == 0xf013))
                    try grid.layout(&text);
                if (editing and (k == 0xf00d or k == 0xf018)) {
                    grid.jump(&text, k == 0xf00d);
                } else if (editing and (k == 6 or k == 0xf014)) {
                    editor.complete(&text, .cwd()) catch {};
                } else {
                    const replace = switch (k) {
                        0, 1, 5, 27, 127, 0x80, 0xf000...0xf8ff => false,
                        else => k <= utf.max,
                    };
                    if (editing and text.anchor != text.end and replace) {
                        editor.capture(&text) catch {};
                        text.cut();
                    }
                    try text.key(&session, k, editing, rows);
                }
                dirty = true;
            },
            .mouse => |m| {
                // Keep the modifier mapping from the initial press until
                // release, even when the user lets go of Control first.
                if (m.buttons & 1 == 0) primary = 0 else if (primary == 0) primary = m.primary;
                const mapped = (m.buttons & ~@as(u32, 1)) | primary;
                const changed = mapped != buttons;
                const pressed = mapped & ~buttons;
                buttons = mapped;
                // Capture loss cancels the gesture. It is not a release
                // over the last highlighted menu item.
                if (windows and m.cancelled) {
                    menu = null;
                    scrolling = null;
                    selection = .{};
                    chord = .none;
                    dirty = true;
                    continue;
                }
                const pos = d.Pt(m.x, m.y);
                if (chord == .none and d.ptinrect(pos, Scroll.bar(size.h)) and (pressed == 1 or pressed == 2 or pressed == 4) and pressed == buttons) {
                    scrolling = .{ .button = pressed };
                }
                if (scrolling) |*hold| {
                    if (buttons & hold.button == 0) {
                        scrolling = null;
                        chord = if (buttons != 0) .scroll else .none;
                    } else {
                        if (hold.move(pos, size.h, Io.Timestamp.now(io, .awake).toMilliseconds())) {
                            if (dirty) try grid.layout(&text);
                            grid.scrollAt(&text, hold.y.?, size.h, hold.button);
                            dirty = true;
                        }
                        if (hold.y) |y| {
                            if (m.x != 7 or m.y != y) win.warp(d.Pt(7, y));
                        }
                    }
                    continue;
                }
                if (menu) |*popup| {
                    // libdraw menuscan tracks while the opening button is
                    // held, then returns the last highlighted item.
                    if (buttons & 2 != 0) {
                        popup.select(pos);
                    } else {
                        if (popup.selected) |act| {
                            last = act;
                            editor.action(act, &text, &grid, &session) catch |err| std.debug.print("9term: {s}\n", .{@errorName(err)});
                        }
                        menu = null;
                    }
                    dirty = true;
                    continue;
                }
                if (buttons == 0) {
                    if (selection.start != null and selection.released != null) dirty = true;
                    selection.release(&text, m.time);
                    chord = .none;
                    continue;
                }
                // wselect owns the entire drag. Crossing into the margin
                // or scrollbar does not disable the cut and paste chords.
                // On each button change wselect uses the whole mask. Cut
                // takes priority until B2 is released, even if B3 came last.
                // A wheel tick also ends frselect. Keep the selection
                // fixed for further button changes until all are up.
                if (changed and selection.start != null) {
                    chord = .edit;
                    selection = .{};
                }
                if (changed and chord == .edit and buttons & 6 != 0) {
                    editor.action(if (buttons & 2 != 0) .cut else .paste, &text, &grid, &session) catch |err| std.debug.print("9term: {s}\n", .{@errorName(err)});
                    dirty = true;
                }
                if (chord != .none) continue;
                if (pressed & 24 != 0) {
                    if (dirty) try grid.layout(&text);
                    grid.wheel(&text, pressed & 8 != 0, env.get("mousescrollsize"));
                } else if (buttons & 1 != 0) {
                    if (dirty) try grid.layout(&text);
                    const expanding = selection.expanded;
                    selection.update(&text, grid.hit(&text, pos), pos, m.time, pressed & 1 != 0);
                    if (!expanding and !selection.expanded) selection.track(&grid, pos);
                } else if (pressed & 2 != 0) {
                    menu = try Menu.open(screen, &font, pos, last, editor.cook, editor.scroll);
                    win.warp(menu.?.center());
                }
                dirty = true;
            },
        };
    }
}
test "9term split UTF-8, cursor motion, hold, word deletion and raw input" {
    const a = std.testing.allocator;
    var t = Text{ .a = a };
    defer t.deinit();
    try t.receive("x\r\x1b[32m\xe2\x82");
    try t.receive("\xac!\r\nabc\x08");
    const bytes = try t.encode(0, t.len());
    defer a.free(bytes);
    try std.testing.expectEqualStrings(if (windows) "€!\nab" else "\x1b[32m€!\nab", bytes);
    var writer = Io.Writer.Allocating.init(a);
    defer writer.deinit();
    const Fake = struct {
        out: *Io.Writer,
        fn send(f: @This(), s: Str) !void {
            try f.out.writeAll(s);
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    };
    const fake = Fake{ .out = &writer.writer };
    for ([_]u32{ 27, 'a', 'c', 0xf011, 'b', 0xf012, ' ', 'd', 23, 10 }) |k| try t.key(fake, k, true, 20);
    try std.testing.expectEqual(0, writer.written().len);
    try t.key(fake, 27, true, 20);
    try t.key(fake, 0xf011, t.localKey(0xf011, false), 20);
    try std.testing.expectEqualStrings(if (windows) "abc \n\x1b[D" else "abc \n", writer.written());
    if (!windows) {
        try std.testing.expectEqual(t.len() - 1, t.cursor);
        try std.testing.expect(t.localKey('a', false));
        try t.key(fake, 0xf012, t.localKey(0xf012, false), 20);
        try std.testing.expect(!t.localKey('a', false));
        try t.key(fake, 10, t.localKey(10, false), 20);
        try std.testing.expectEqualStrings("abc \n\n", writer.written());
    }
    t.local_echo = true;
    for ("echo ok\n") |ch| try t.key(fake, ch, true, 20);
    try std.testing.expect(std.mem.endsWith(u21, t.output.items, &.{ 'e', 'c', 'h', 'o', ' ', 'o', 'k', '\n' }));
}

test "9term Unix transcript keeps literal controls except title and hold" {
    const a = std.testing.allocator;
    var t = Text{ .a = a, .conpty = false };
    defer t.deinit();
    try t.receive("one\n\x08two\x1b");
    try t.receive("[C\x1b]");
    try t.receive("0;other\x07\x1b];work\x07");
    const encoded = try t.encode(0, t.len());
    defer a.free(encoded);
    try std.testing.expectEqualStrings("onetwo\x1b[C\x1b]0;other\x07", encoded);
    try std.testing.expectEqualStrings("work", t.title.items);
}

test "9term Unix title recognition is confined to the last message in each read" {
    const a = std.testing.allocator;
    var t = Text{ .a = a, .conpty = false };
    defer t.deinit();
    try t.receive("A\x1b];split");
    try t.receive("label\x07B");
    try t.receive("C\x1b];one\x07D\x1b];two\x07E");
    try t.receive("F\x1b];incomplete");
    try t.receive("G");
    const encoded = try t.encode(0, t.len());
    defer a.free(encoded);
    try std.testing.expectEqualStrings("A\x1b];splitlabel\x07BC\x1b];one\x07DEF\x1b];incompleteG", encoded);
    try std.testing.expectEqualStrings("two", t.title.items);
}

test "9term Unix decodes partial runes and drops NUL before terminal controls" {
    const t = std.testing;
    var text = Text{ .a = t.allocator, .conpty = false };
    defer text.deinit();
    try text.receive("a\xff");
    try t.expectEqualSlices(u21, &.{'a'}, text.output.items);
    try text.receive("\x08XY");
    try text.receive("old\r\x00\nZ");
    try text.receive("\xe2\x82");
    try text.receive("\nZ");
    try text.receive("\x1b]\x00;ab\x00c\x07");
    const bytes = try text.encode(0, text.len());
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("aXYold\nZ��\nZ", bytes);
    try t.expectEqualStrings("abc", text.title.items);
}

test "9term Unix carriage returns at and within write boundaries" {
    const a = std.testing.allocator;
    var t = Text{ .a = a, .conpty = false };
    defer t.deinit();
    try t.receive("first\r");
    try t.receive("second\r\r\nthird\rX\r\r");
    const encoded = try t.encode(0, t.len());
    defer a.free(encoded);
    try std.testing.expectEqualStrings("first\nsecond\nX\n", encoded);
}

test "9term Unix carriage returns measure q0 but erase at the host boundary" {
    const t = std.testing;
    const Case = struct { q0: usize, q1: usize, after: usize, result: Str };
    for ([_]Case{
        .{ .q0 = 8, .q1 = 8, .after = 5, .result = "abc\nZhij" },
        .{ .q0 = 10, .q1 = 10, .after = 9, .result = "abc\ndeZhij" },
        .{ .q0 = 6, .q1 = 7, .after = 7, .result = "abc\ndeZhij" },
        .{ .q0 = 2, .q1 = 6, .after = 2, .result = "abc\ndeZhij" },
        .{ .q0 = 4, .q1 = 4, .after = 4, .result = "abc\ndefgZhij" },
        .{ .q0 = 11, .q1 = 11, .after = 9, .result = "abc\ndZhij" },
    }) |case| {
        var text = Text{ .a = t.allocator, .conpty = false };
        defer text.deinit();
        try text.receive("abc\ndefg");
        try text.insertSlice(&.{ 'h', 'i', 'j' });
        text.cursor = case.q0;
        text.anchor = case.q1;
        text.end = case.q0;
        try text.receive("xy\rZ");
        const bytes = try text.encode(0, text.len());
        defer t.allocator.free(bytes);
        try t.expectEqualStrings(case.result, bytes);
        try t.expectEqual(case.after, text.cursor);
        try t.expectEqual(if (case.q0 == case.q1) case.after else 7, text.anchor);
    }
}

test "9term Unix CR replaces the initial backspace count and clamps it to qh" {
    const t = std.testing;
    for ([_]usize{ 4, 11 }, [_]Str{ "abZc\ndefghij", "Zc\ndefghij" }) |cursor, expected| {
        var text = Text{ .a = t.allocator, .conpty = false };
        defer text.deinit();
        try text.receive("ab");
        for ("c\ndefghij") |ch| try text.insert(ch);
        text.cursor = cursor;
        try text.receive("\x08\x08\rZ");
        const bytes = try text.encode(0, text.len());
        defer t.allocator.free(bytes);
        try t.expectEqualStrings(expected, bytes);
    }
}

test "9term ConPTY carriage returns still replace the host line with pending input" {
    const t = std.testing;
    var text = Text{ .a = t.allocator, .conpty = true };
    defer text.deinit();
    try text.receive("abc\ndefg");
    try text.insertSlice(&.{ 'h', 'i', 'j' });
    try text.receive("xy\rZ");
    const bytes = try text.encode(0, text.len());
    defer t.allocator.free(bytes);
    try t.expectEqualStrings("abc\nZhij", bytes);
}

test "9term preserves ConPTY cursor-forward spaces across reads" {
    const a = std.testing.allocator;
    var t = Text{ .a = a, .columns = 12, .conpty = true };
    defer t.deinit();
    try t.receive("echo\x1b[?25l\x1b[K\x1b[1");
    try t.receive("C\x1b[?25hhi\x1b[Cthere\x1b[?3C");
    const encoded = try t.encode(0, t.len());
    defer a.free(encoded);
    try std.testing.expectEqualStrings("echo hi there", encoded);
    try t.receive("\r\x1b[999999999C!");
    try std.testing.expectEqual(13, t.len());
}

test "queued 9term snapshots accept independently of the window pump" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    const a = t.allocator;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var base: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.process.currentPath(io, &base);
    const path = try std.fs.path.join(a, &.{ base[0..len], t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer a.free(path);
    if (path.len > 92) return error.SkipZigTest;
    var env = Env.init(a);
    defer env.deinit();
    try env.put("NAMESPACE", path);
    var server = try listenText(io, a, &env, "view");
    defer server.deinit(io);
    var storage: [4]Io.net.Stream = undefined;
    var requests = Requests.init(&storage);
    defer drainText(io, &requests);
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, acceptText, .{ io, &server.listener, &requests });
    const address = try Io.net.UnixAddress.init(server.path);
    const reader = try address.connect(io);
    defer reader.close(io);
    var text = Text{ .a = a };
    defer text.deinit();
    try text.receive("first\nnext\nlast");
    text.show = text.len();
    var grid = Grid{ .a = a, .rows = 2, .cols = 80, .tab = 8, .cw = 8, .lh = 12 };
    defer grid.lines.deinit(a);
    try grid.layout(&text);
    // A partial final line already counts toward wshow's one line of context.
    try t.expectEqual(2, grid.first);
    try text.insert('!');
    try snapshot(&group, try requests.getOne(io), io, &text);
    var bytes: [32]u8 = undefined;
    var r = reader.reader(io, &bytes);
    try t.expectEqualStrings("first\nnext\nlast!", try r.interface.take(16));
}
test "9term OSC directories and hold, completion and nested double clicks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "work", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "work/hello", .data = "" });
    var text = Text{ .a = t.allocator, .conpty = true };
    defer text.deinit();
    try text.receive("ab {cd {ef} gh}\nabc\n\x1b];wor");
    try text.receive("k/-host\x07\x1b];*9term-hold+\x07");
    try t.expectEqualStrings("work", text.directory());
    try t.expect(text.hold);
    text.doubleClick(4);
    const inside = try text.encode(text.anchor, text.end);
    defer t.allocator.free(inside);
    try t.expectEqualStrings("cd {ef} gh", inside);
    text.doubleClick(17);
    try t.expectEqual(3, text.end - text.anchor);
    var env = Env.init(t.allocator);
    defer env.deinit();
    var editor = Editor{ .io = t.io, .env = &env };
    defer editor.clip.deinit(t.allocator);
    for ("hbad") |c| try text.insert(c);
    text.anchor = text.len();
    text.end = text.len() - 3;
    try editor.complete(&text, tmp.dir);
    try t.expectEqualStrings("bad", try editor.clip.read(t.allocator));
    try t.expectEqual(text.len(), text.show.?);
    const input = try text.encode(text.output.items.len, text.len());
    defer t.allocator.free(input);
    try t.expectEqualStrings("hello ", input);
}
test "9term completion cleans the lookup directory and preserves the typed path" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "work", .default_dir);
    for ([_]Str{ "work/hello", "work/πname" }) |file|
        try tmp.dir.writeFile(t.io, .{ .sub_path = file, .data = "" });

    for ([_]Str{ "missing/../hel", ".//missing/../π" }, [_]Str{ "missing/../hello ", ".//missing/../πname " }) |prefix, expected| {
        var text = Text{ .a = t.allocator };
        defer text.deinit();
        try text.label(";work/-host");
        try text.receive(prefix);
        try text.complete(t.io, tmp.dir);
        const actual = try text.encode(0, text.len());
        defer t.allocator.free(actual);
        try t.expectEqualStrings(expected, actual);
        try t.expectEqual(text.len(), text.cursor);
    }
}

test "9term ambiguous completion at a transcript line ending advances the caret" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]Str{ "ab1", "ab2" }) |name| try tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "" });

    var text = Text{ .a = t.allocator };
    defer text.deinit();
    try text.receive("ab\n012345678901234567890123456789\n% ");
    try text.insert('x');
    text.last_input = text.cursor;
    text.cursor = 2;
    try text.complete(t.io, tmp.dir);
    try t.expectEqual(text.len(), text.last_input);
    try text.insert('z');
    const snapshot_text = try text.encode(0, text.len());
    defer t.allocator.free(snapshot_text);
    try t.expectEqualStrings("ab\n012345678z901234567890123456789\n[ab1 ab2]\n% x", snapshot_text);
    try t.expectEqualSlices(u21, &.{'x'}, text.input.items);
}

test "9term Look leaves long overlapping selections in place" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 2, .cols = 24, .tab = 8, .cw = 8, .lh = 12 };
    defer grid.lines.deinit(t.allocator);
    try text.receive("αbαbαb");
    text.anchor = 2;
    text.end = 6;
    try text.look(&grid);
    try t.expectEqual(2, text.anchor);
    try t.expectEqual(6, text.end);
    text.anchor = 4;
    try text.look(&grid);
    try t.expectEqual(0, text.anchor);
    try t.expectEqual(2, text.end);
    // With space for exactly two copies, wrapping is still allowed.
    try text.receive("αb");
    text.anchor = 8;
    text.end = 4;
    try text.look(&grid);
    try t.expectEqual(0, text.anchor);
    try t.expectEqual(4, text.end);
}

test "9term paste preserves the viewport after Look wraps through held input" {
    const t = std.testing;
    const a = t.allocator;
    var text = Text{ .a = a, .hold = true };
    defer text.deinit();
    var grid = Grid{ .a = a, .rows = 5, .cols = 24, .tab = 8, .cw = 8, .lh = 12 };
    defer grid.lines.deinit(a);
    var env = Env.init(a);
    defer env.deinit();
    var editor = Editor{ .io = t.io, .env = &env };
    defer editor.clip.deinit(a);
    const fake = struct {
        fn send(_: @This(), _: Str) !void {
            unreachable;
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    }{};
    for ("ab\nx\nx\nx\nx\nab\nx") |c| try text.insert(c);
    text.anchor = 0;
    text.end = 2;
    try grid.layout(&text);
    try editor.action(.look, &text, &grid, fake);
    try t.expectEqual(11, text.anchor);
    try t.expectEqual(1, grid.first);
    try editor.action(.look, &text, &grid, fake);
    try t.expectEqual(0, text.anchor);
    try t.expectEqual(0, grid.first);
    try editor.clip.write(a, "new");
    try editor.action(.paste, &text, &grid, fake);
    try grid.layout(&text);
    try t.expectEqual(0, grid.first);
    try t.expectEqual(0, text.anchor);
    try t.expectEqual(3, text.end);
    try t.expectEqualSlices(u21, &.{ 'n', 'e', 'w' }, text.input.items[0..3]);
}

test "terminal selection search, cut, paste, partial line submission and send" {
    const t = std.testing;
    const a = t.allocator;
    var text = Text{ .a = a };
    defer text.deinit();
    var grid = Grid{ .a = a, .rows = 2, .cols = 24, .tab = 8, .cw = 8, .lh = 12 };
    defer grid.lines.deinit(a);
    var env = Env.init(a);
    defer env.deinit();
    var editor = Editor{ .io = t.io, .env = &env };
    defer editor.clip.deinit(a);
    var out = Io.Writer.Allocating.init(a);
    defer out.deinit();
    const Fake = struct {
        out: *Io.Writer,
        fn send(f: @This(), s: Str) !void {
            try f.out.writeAll(s);
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    };
    const fake = Fake{ .out = &out.writer };
    try text.receive("one two one");
    text.anchor = 0;
    text.end = 3;
    try editor.action(.look, &text, &grid, fake);
    try t.expectEqual(8, text.anchor);
    try editor.action(.cut, &text, &grid, fake);
    try t.expectEqual(8, text.output.items.len);
    try editor.action(.paste, &text, &grid, fake);
    try t.expectEqual(8, text.anchor);
    try t.expectEqual(11, text.end);
    try editor.action(.paste, &text, &grid, fake);
    try t.expectEqual(11, text.len());
    text.anchor = text.end;
    try editor.clip.write(a, " two\nthree");
    try editor.action(.paste, &text, &grid, fake);
    try t.expectEqualStrings("one two\n", out.written());
    try t.expectEqual(5, text.input.items.len);
    try t.expectEqual(5, text.end - text.anchor);
    text.anchor = 0;
    text.end = 3;
    try editor.action(.send, &text, &grid, fake);
    try t.expectEqualStrings("one two\nthreeone\n", out.written());
    try t.expectEqual(text.len(), text.show.?);
}

test "9term can start with a missing font tree and respects explicit font errors" {
    const t = std.testing;
    const path = "nonexistent-9term-root-for-test";
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("PLAN9", path);
    var font = try loadFont(t.io, t.allocator, &env, "9term");
    defer font.deinit();
    try t.expectEqual(15, font.height);
    try t.expectEqual(13, font.ascent);
    try t.expectEqual(9, try font.runeWidth('%'));
    try env.put("font", "nonexistent-9term-font-for-test");
    try t.expectError(error.FileNotFound, loadFont(t.io, t.allocator, &env, "9term"));
}

test "default terminal uses Lucida bitmap, white page, I-beam caret and rune scroll bar" {
    const t = std.testing;
    const a = t.allocator;
    var env = Env.init(a);
    defer env.deinit();
    try env.put("PLAN9", "src");
    var font = try loadFont(t.io, a, &env, "9term");
    defer font.deinit();
    try t.expectEqual(15, font.height);
    try t.expectEqual(13, font.ascent);
    const cw = try font.runeWidth('0');
    var grid = Grid{ .a = a, .rows = 2, .cols = 18, .tab = 4, .cw = cw, .lh = font.height };
    defer grid.lines.deinit(a);
    var text = Text{ .a = a };
    defer text.deinit();
    var im = try mem.Image.init(a, d.Rect(0, 0, 210, 32), d.XRGB32);
    defer im.deinit();
    try grid.render(&text, &font, im);
    try t.expectEqual(0xffffff, im.pixel(d.Pt(4, 4)));
    try t.expectEqual(0x999999, im.pixel(d.Pt(12, 4)));
    try t.expectEqual(0, im.pixel(d.Pt(left, 1)));
    try t.expectEqual(0, im.pixel(d.Pt(left + 1, 2)));
    try t.expectEqual(0xffffff, im.pixel(d.Pt(left + 1, 5)));
    try t.expectEqual(0, im.pixel(d.Pt(left - 1, 15)));
    try text.receive("long first line\nx\ny\nz");
    text.show = text.len();
    try grid.render(&text, &font, im);
    try t.expectEqual(0x999999, im.pixel(d.Pt(5, 20)));
    try t.expectEqual(0xffffff, im.pixel(d.Pt(5, 30)));
    grid.scrollAt(&text, 2, 32, 2);
    text.anchor = 0;
    text.end = 1;
    try grid.render(&text, &font, im);
    try t.expectEqual(0, grid.first);
    try t.expectEqual(0xcccccc, im.pixel(d.Pt(left, 1)));
    text.hold = true;
    text.cursor = 1;
    text.anchor = text.end;
    try grid.render(&text, &font, im);
    try t.expectEqual(0, im.pixel(d.Pt(left + cw, 1)));
    var blue: usize = 0;
    for (1..16) |y| {
        for (left..left + 7) |x| {
            if (im.pixel(d.Pt(@intCast(x), @intCast(y))) == 0x000099) blue += 1;
        }
    }
    try t.expect(blue > 0);
}

test "9term wheel down stops at the frame end while wheel up counts lines" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 3, .cols = 10, .tab = 8, .cw = 8, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try text.receive("\n\n\n\n\n\ntail");
    try grid.layout(&text);
    for ([_]usize{ 3, 6, 10, 10 }) |expected| {
        grid.wheel(&text, false, "100");
        try grid.layout(&text);
        try t.expectEqual(expected, text.visible_start);
    }
    grid.wheel(&text, true, "100");
    try grid.layout(&text);
    try t.expectEqual(0, text.visible_start);
    grid.wheel(&text, false, "-2");
    try grid.layout(&text);
    try t.expectEqual(1, text.visible_start);
}

test "9term -s follows a host boundary at the frame end even with pending input" {
    const t = std.testing;
    const Case = struct { host: usize, pending: usize = 0, origin: usize = 0, bytes: Str, expected: usize };
    for ([_]Case{
        .{ .host = 2, .bytes = "\n", .expected = 0 },
        .{ .host = 2, .pending = 1, .bytes = "\n", .expected = 1 },
        .{ .host = 3, .bytes = "\n", .expected = 2 },
        .{ .host = 3, .pending = 1, .bytes = "\n\n", .expected = 3 },
        .{ .host = 4, .bytes = "\n\n", .expected = 0 },
        .{ .host = 4, .bytes = "\x08\n\n", .expected = 3 },
        .{ .host = 2, .pending = 2, .origin = 3, .bytes = "\n\n", .expected = 5 },
    }) |case| {
        var text = Text{ .a = t.allocator, .conpty = false };
        defer text.deinit();
        for (0..case.host) |_| try text.receive("\n");
        for (0..case.pending) |_| try text.insert('\n');
        var grid = Grid{ .a = t.allocator, .rows = 3, .cols = 10, .tab = 8, .cw = 8, .lh = 15 };
        defer grid.lines.deinit(t.allocator);
        text.origin = case.origin;
        try grid.layout(&text);
        try text.receiveHost(case.bytes, grid.frameEnd(&text));
        try grid.layout(&text);
        try t.expectEqual(case.expected, text.visible_start);
    }
}

test "9term only follows visible host output, leaving space after the last row" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 29, .cols = 80, .tab = 8, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    for (0..150) |_| try text.receive("line 0000\n");
    try grid.layout(&text);
    try t.expectEqual(0, grid.first);
    try t.expect(!grid.visible(&text, text.output.items.len));
    text.show = text.output.items.len;
    try grid.layout(&text);
    try t.expectEqual(127, grid.first);
    try t.expect(grid.visible(&text, text.output.items.len));
    grid.scrollAt(&text, 150, 440, 2);
    try grid.layout(&text);
    try t.expectEqual(51, grid.first);
    try t.expect(!grid.visible(&text, text.output.items.len));
    for (0..150) |_| try text.receive("line 0000\n");
    try grid.layout(&text);
    try t.expectEqual(51, grid.first);
    grid.scrollAt(&text, 436, 440, 2);
    try grid.layout(&text);
    try t.expectEqual(299, grid.first);
    try t.expect(grid.visible(&text, text.output.items.len));
}

test "9term cuts preserve the visible rune or pin the viewport to the deletion" {
    const t = std.testing;
    const Case = struct { begin: usize, stop: usize, origin: usize, boundary: usize, page: Str };
    for ([_]Case{
        .{ .begin = 1, .stop = 4, .origin = 3, .boundary = 5, .page = "ghijklmnop" },
        .{ .begin = 2, .stop = 6, .origin = 2, .boundary = 4, .page = "ghijklmnop" },
        .{ .begin = 3, .stop = 10, .origin = 3, .boundary = 3, .page = "klmnop" },
        .{ .begin = 6, .stop = 9, .origin = 6, .boundary = 6, .page = "jklmnop" },
        .{ .begin = 7, .stop = 10, .origin = 6, .boundary = 7, .page = "gklmnop" },
        .{ .begin = 0, .stop = 16, .origin = 0, .boundary = 0, .page = "" },
    }) |case| {
        var text = Text{ .a = t.allocator };
        defer text.deinit();
        try text.receive("abcdefgh");
        for ("ijklmnop") |ch| try text.insert(ch);
        var grid = Grid{ .a = t.allocator, .rows = 2, .cols = 3, .tab = 8, .cw = 8, .lh = 15 };
        defer grid.lines.deinit(t.allocator);
        text.origin = 6;
        try grid.layout(&text);
        text.anchor = case.stop;
        text.end = case.begin;
        text.cut();
        try grid.layout(&text);
        try t.expectEqual(case.begin, text.cursor);
        try t.expectEqual(case.boundary, text.output.items.len);
        try t.expectEqual(case.origin, text.visible_start);
        const page = try text.encode(text.visible_start, text.len());
        defer t.allocator.free(page);
        try t.expectEqualStrings(case.page, page);
        try text.insert('X');
        try grid.layout(&text);
        try t.expectEqual(case.origin + @as(usize, @intFromBool(case.begin < case.origin)), text.visible_start);
    }
}

test "9term history trims only before the visible origin and host boundary" {
    const t = std.testing;
    const limits = History{};
    try t.expectEqual(0, limits.discard(64_000_000, 64_000_000, 64_000_000, 64_000_000));
    try t.expectEqual(63_600_000, limits.discard(64_000_001, 64_000_000, 64_000_000, 64_000_000));
    try t.expectEqual(0, limits.discard(64_000_001, 5, 4, 12));

    // Run winsert's boundary cases with HiWater=16, LoWater=4.
    const reduced = History{ .high = 16, .low = 4 };
    var text = Text{ .a = t.allocator, .history = reduced };
    defer text.deinit();
    try text.receive("abcdefghijkl");
    try text.insertSlice(&.{ 'm', 'n', 'o', 'p' });
    var grid = Grid{ .a = t.allocator, .rows = 2, .cols = 4, .tab = 8, .cw = 8, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    text.origin = 4;
    try grid.layout(&text);
    text.anchor = 2;
    text.end = 14;
    try text.receive("X");
    try grid.layout(&text);
    const data = try text.encode(0, text.len());
    defer t.allocator.free(data);
    try t.expectEqualStrings("efghijklXmnop", data);
    try t.expectEqual(9, text.output.items.len);
    try t.expectEqual(0, text.visible_start);
    try t.expectEqual(0, text.anchor);
    try t.expectEqual(11, text.end);
    try t.expectEqual(13, text.cursor);
    try text.receive("more");
    try t.expectEqual(17, text.len());
}

test "9term history protects a page of pending input and trims on later input" {
    const t = std.testing;
    var text = Text{ .a = t.allocator, .history = .{ .high = 16, .low = 4 } };
    defer text.deinit();
    try text.receive("abcdefghijkl");
    try text.insertSlice(&.{ 'm', 'n', 'o', 'p' });
    text.visible_start = 13;
    try text.receive("X");
    try t.expectEqual(14, text.visible_start);
    try t.expectEqual(17, text.len());
    try text.insert('Y');
    const data = try text.encode(0, text.len());
    defer t.allocator.free(data);
    try t.expectEqualStrings("XmnopY", data);
    try t.expectEqual(2, text.visible_start);
    try t.expectEqual(1, text.output.items.len);
    try t.expectEqual(6, text.cursor);
}

test "9term keeps the first visible rune while wrapping and trimming history" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 2, .cols = 10, .tab = 4, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try text.receive("abcdefgh\nijklmnop\nqrstuvwx");
    try grid.layout(&text);
    text.top = 1;
    grid.cols = 5;
    try grid.layout(&text);
    try t.expectEqual(2, grid.first);
    try t.expectEqual(9, grid.lines.items[grid.first]);
    text.top += 1;
    grid.cols = 10;
    try grid.layout(&text);
    try grid.layout(&text);
    try t.expectEqual(14, grid.lines.items[grid.first]);
    text.output.replaceRangeAssumeCapacity(0, 9, &.{});
    text.dropped = 9;
    try grid.layout(&text);
    try t.expectEqual(5, grid.lines.items[grid.first]);
    try t.expectEqual('n', text.rune(grid.lines.items[grid.first]));
}

test "9term selection tracks whole glyphs and repeats across frame edges" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    for (0..40) |_| try text.receive("abc\n");
    var grid = Grid{ .a = t.allocator, .rows = 4, .cols = 20, .tab = 8, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try grid.layout(&text);
    var selection: Selection = .{};
    const p = d.Pt(left + 8, 16);
    selection.update(&text, grid.hit(&text, p), p, 0, true);
    try t.expectEqual(4, text.anchor);
    selection.track(&grid, d.Pt(50, 77));
    try t.expectEqual(0, try selection.scroll(&text, &grid, 100));
    try t.expectEqual(2, text.top);
    try t.expectEqual(24, text.end);
    try t.expectEqual(50, try selection.scroll(&text, &grid, 150));
    try t.expectEqual(0, try selection.scroll(&text, &grid, 200));
    try t.expectEqual(4, text.top);
    selection.track(&grid, d.Pt(left, 0));
    try t.expectEqual(0, try selection.scroll(&text, &grid, 300));
    try t.expectEqual(3, text.top);
    try t.expectEqual(12, text.end);
    try t.expectEqual(4, text.anchor);
    selection.release(&text, 0);
    try t.expectEqual(-1, try selection.scroll(&text, &grid, 400));
}

test "9term selection drag advances one frame at most and stops on the last newline" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    for (0..9) |_| try text.receive("\n");
    var grid = Grid{ .a = t.allocator, .rows = 3, .cols = 10, .tab = 8, .cw = 8, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try grid.layout(&text);
    var selection: Selection = .{};
    selection.update(&text, 0, d.Pt(left, 1), 0, true);
    selection.track(&grid, d.Pt(left, 46 + 99 * 15));
    for ([_]usize{ 3, 6 }, 0..) |origin, i| {
        try t.expectEqual(0, try selection.scroll(&text, &grid, @intCast(100 * i)));
        try grid.layout(&text);
        try t.expectEqual(origin, text.visible_start);
        try t.expectEqual(origin + 3, text.end);
    }
    try t.expectEqual(-1, try selection.scroll(&text, &grid, 200));
    try t.expectEqual(6, text.top);
    try t.expectEqual(0, text.anchor);
    try t.expectEqual(9, text.end);
}

test "9term scrollbar excludes the window border and scales long transcripts like scrpos" {
    const t = std.testing;
    const track = Scroll.bar(440);
    try t.expect(!d.ptinrect(d.Pt(7, 0), track));
    try t.expect(d.ptinrect(d.Pt(1, 1), track));
    try t.expect(d.ptinrect(d.Pt(12, 438), track));
    try t.expect(!d.ptinrect(d.Pt(7, 439), track));
    try t.expect(!d.ptinrect(d.Pt(13, 300), track));

    const limit = 1024 * 1024;
    try t.expectEqual(d.Rect(1, 1, 12, 439), Scroll.thumb(track, 0, 0, 0));
    try t.expectEqual(d.Rect(1, 2, 12, 9), Scroll.thumb(track, 3000, 18000, limit));
    try t.expectEqual(d.Rect(1, 1, 12, 9), Scroll.thumb(track, 3000, 18000, limit + 1));
    try t.expectEqual(d.Rect(1, 437, 12, 439), Scroll.thumb(track, limit - 1, limit + 1, limit + 1));
    try t.expectEqual(d.Rect(1, 183, 12, 188), Scroll.thumb(track, 500000, 510000, 1200000));
}

test "9term right scrollbar clicks use frame rows and left clicks use the inset track" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    for (0..9) |_| try text.receive("\n");
    var grid = Grid{ .a = t.allocator, .rows = 3, .cols = 10, .tab = 8, .cw = 8, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    for ([_]u32{ 1, 4 }, [_][3]usize{ .{ 3, 3, 2 }, .{ 3, 4, 4 } }) |button, origins| {
        for (origins, 15..) |expected, y| {
            text.origin = 3;
            try grid.layout(&text);
            grid.scrollAt(&text, @intCast(y), 47, button);
            try grid.layout(&text);
            try t.expectEqual(expected, text.visible_start);
        }
    }
}

test "9term held scrollbar waits 300 ms, repeats every 100 ms and pauses off track" {
    const t = std.testing;
    var s = Scroll{ .button = 1 };
    try t.expect(s.move(d.Pt(3, 150), 440, 0));
    try t.expect(!s.move(d.Pt(7, 150), 440, 5));
    try t.expectEqual(100, s.delay(200));
    try t.expect(!s.move(d.Pt(7, 151), 440, 210));
    try t.expectEqual(0, s.delay(300));
    try t.expect(s.move(d.Pt(7, 200), 440, 310));
    try t.expectEqual(100, s.delay(310));
    try t.expect(!s.move(d.Pt(40, 200), 440, 330));
    try t.expectEqual(-1, s.delay(600));
    s = .{ .button = 2 };
    try t.expect(s.move(d.Pt(5, 1), 440, 650));
    try t.expectEqual(2, s.y.?);
    try t.expect(s.move(d.Pt(8, 441), 440, 660));
    try t.expectEqual(438, s.y.?);
    try t.expectEqual(-1, s.delay(1000));
}

test "9term menu remembers an action and scrolls in a short window" {
    const t = std.testing;
    var font = try Font.openAt(t.io, t.allocator, "src", "#9/font/lucm/unicode.9.font");
    defer font.deinit();
    font.height = 15;
    var im = try mem.Image.init(t.allocator, d.Rect(0, 0, 200, 80), d.XRGB32);
    defer im.deinit();
    var menu = try Menu.open(im, &font, d.Pt(120, 40), .snarf, true, true);
    try t.expectEqual(4, menu.count);
    try t.expectEqual(0, menu.first);
    menu.select(menu.center());
    try t.expectEqual(Action.snarf, menu.selected.?);
    const track = menu.track();
    menu.select(d.Pt(track.min.x, track.max.y - 1));
    try t.expectEqual(4, menu.first);
    try t.expect(menu.selected == null);
    menu.select(d.Pt(menu.text.min.x, menu.text.max.y - 1));
    try t.expectEqual(Action.cook, menu.selected.?);
    try menu.draw(&font, im, true, true);
    try t.expectEqual(Menu.high, im.pixel(d.Pt(menu.text.min.x, menu.text.max.y)));
    menu.select(d.Pt(0, 0));
    try t.expect(menu.selected == null);
}

test "9term cooked line navigation and erasure respect held line boundaries" {
    const a = std.testing.allocator;
    var t = Text{ .a = a };
    defer t.deinit();
    var writer = Io.Writer.Allocating.init(a);
    defer writer.deinit();
    const fake = struct {
        out: *Io.Writer,
        fn send(f: @This(), s: Str) !void {
            try f.out.writeAll(s);
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    }{ .out = &writer.writer };
    try t.receive("% ");
    for ([_]u32{ 27, 'a', 'b', 10, 'π', 'z', 1, 'x', 5, '!', 1, 21, 1, '>', 5, 10, 23 }) |k| try t.key(fake, k, true, 20);
    try std.testing.expectEqualSlices(u21, &.{ 'a', 'b', 'x', 'π', 'z', '!' }, t.input.items[1..]);
    try std.testing.expectEqual(0, writer.written().len);
    t.anchor = 0;
    t.end = 1;
    try t.key(fake, 0xf011, true, 20);
    try std.testing.expectEqual(1, t.end);
    t.anchor = t.output.items.len + 2;
    t.end = t.output.items.len;
    try t.key(fake, 1, true, 20);
    try std.testing.expectEqual(t.output.items.len + 2, t.anchor);
    try std.testing.expectEqual(t.output.items.len, t.end);
    t.anchor = t.output.items.len + 4;
    t.end = t.output.items.len + 2;
    try t.key(fake, 0xf012, true, 20);
    try std.testing.expectEqual(t.output.items.len + 5, t.cursor);
    try std.testing.expectEqual(t.anchor, t.end);
    try t.key(fake, 5, true, 20);
    try t.key(fake, 10, true, 20);
    try t.key(fake, 27, true, 20);
    try std.testing.expectEqualStrings(">abxπz!\n", writer.written());
    try t.key(fake, 1, t.localKey(1, false), 20);
    try t.key(fake, 5, t.localKey(5, false), 20);
    try std.testing.expectEqualStrings(if (windows) ">abxπz!\n\x01\x05" else ">abxπz!\n", writer.written());
}

test "9term double-click matches Unicode delimiters in either direction and ignores jitter" {
    const a = std.testing.allocator;
    var t = Text{ .a = a };
    defer t.deinit();
    try t.receive("p «a «b» c»\n⟦abc⟧");
    t.doubleClick(10);
    try std.testing.expectEqual(3, t.anchor);
    try std.testing.expectEqual(10, t.end);
    t.doubleClick(13);
    try std.testing.expectEqual(16, t.end);
    var s: Selection = .{};
    const p = d.Pt(100, 30);
    s.update(&t, 3, p, 10, true);
    s.release(&t, 600);
    s.update(&t, 3, p, 900, true);
    s.update(&t, 3, d.Pt(101, 32), 905, false);
    try std.testing.expectEqual(10, t.end);
    s.release(&t, 920);
    s.update(&t, 3, p, 940, true);
    s.update(&t, 6, d.Pt(130, 30), 950, false);
    s.release(&t, 990);
    s.update(&t, 3, p, 1000, true);
    try std.testing.expectEqual(3, t.end);
}

test "9term local transcript edits and child output preserve the pending command" {
    const a = std.testing.allocator;
    var t = Text{ .a = a };
    defer t.deinit();
    var writer = Io.Writer.Allocating.init(a);
    defer writer.deinit();
    const fake = struct {
        out: *Io.Writer,
        fn send(f: @This(), s: Str) !void {
            try f.out.writeAll(s);
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    }{ .out = &writer.writer };
    var env = Env.init(a);
    defer env.deinit();
    var editor = Editor{ .io = std.testing.io, .env = &env };
    defer editor.clip.deinit(a);
    var grid = Grid{ .a = a, .rows = 10, .cols = 40, .cw = 9, .lh = 15, .tab = 4 };
    defer grid.lines.deinit(a);
    try t.receive("first\n% ");
    for ("echo") |c| try t.key(fake, c, true, 10);
    var selection: Selection = .{};
    selection.update(&t, 3, d.ZP, 0, true);
    for ([_]u32{ 8, 'z', 10 }) |k| try t.key(fake, k, true, 10);
    try t.receive("next\n");
    try std.testing.expectEqual(4, t.cursor);
    try editor.clip.write(a, "paste");
    try editor.action(.paste, &t, &grid, fake);
    const transcript = try t.encode(0, t.len());
    defer a.free(transcript);
    try std.testing.expectEqualStrings("fiz\npastest\n% next\necho", transcript);
    try std.testing.expectEqual(0, writer.written().len);
    selection.update(&t, t.len(), d.ZP, 0, true);
    t.anchor = t.cursor - 2;
    t.end = t.cursor;
    try t.receive("more");
    try std.testing.expectEqual(t.len(), t.end);
    try std.testing.expectEqual(t.len() - 2, t.anchor);
    try t.key(fake, 0xf012, true, 10);
    try std.testing.expectEqual(t.len() - 2, t.anchor);
    try std.testing.expectEqual(t.len(), t.end);
    try t.key(fake, 5, true, 10);
    try t.key(fake, 10, true, 10);
    try std.testing.expectEqualStrings("echo\n", writer.written());
    try t.key(fake, 8, true, 10);
    try std.testing.expectEqual(t.output.items.len, t.cursor);
    try t.key(fake, 0xf011, true, 10);
    try std.testing.expectEqual(t.output.items.len - 1, t.cursor);
}

test "9term DEL interrupts with the configured byte and preserves transcript and selection" {
    const a = std.testing.allocator;
    var t = Text{ .a = a, .intr = 24, .hold = true };
    defer t.deinit();
    var out = Io.Writer.Allocating.init(a);
    defer out.deinit();
    const fake = struct {
        out: *Io.Writer,
        fn send(f: @This(), s: Str) !void {
            try f.out.writeAll(s);
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    }{ .out = &out.writer };
    try t.insert('x');
    t.end = 1;
    try t.key(fake, 127, true, 20);
    try std.testing.expect(!t.hold);
    try std.testing.expectEqual(1, t.end);
    try std.testing.expectEqualSlices(u21, &.{'x'}, t.output.items);
    try std.testing.expectEqual(0, t.input.items.len);
    t.anchor = t.end;
    try t.key(fake, 3, true, 20);
    try std.testing.expectEqualStrings("\x18", out.written());
    try t.key(fake, 10, true, 20);
    try std.testing.expectEqualStrings("\x18\x03\n", out.written());
}

test "9term DEL remembers the start of either selection direction for Home" {
    const t = std.testing;
    const session = struct {
        fn send(_: @This(), bytes: Str) !void {
            try t.expectEqualStrings("\x03", bytes);
        }
        fn cooked(_: @This()) bool {
            return true;
        }
    }{};
    for ([_]bool{ false, true }) |reverse| {
        var text = Text{ .a = t.allocator };
        defer text.deinit();
        try text.receive("one\ntwo\nthree\nfour\n");
        var grid = Grid{ .a = t.allocator, .rows = 2, .cols = 20, .tab = 4, .cw = 9, .lh = 15 };
        defer grid.lines.deinit(t.allocator);
        var selection: Selection = .{};
        selection.update(&text, if (reverse) 12 else 5, d.ZP, 0, true);
        selection.update(&text, if (reverse) 5 else 12, d.ZP, 1, false);
        selection.release(&text, 2);
        try text.key(session, 127, true, grid.rows);
        try grid.layout(&text);
        try t.expectEqual(5, text.last_input);
        try t.expectEqual(7, @max(text.anchor, text.end) - @min(text.anchor, text.end));
        grid.jump(&text, true);
        try grid.layout(&text);
        try t.expectEqual(4, text.visible_start);
    }
}

test "9term clipped erase remembers the frame edge unless at the host boundary" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    try text.receive("one\ntwo\nthree\nfour\n");
    for ([_]u32{ 8, 21, 23 }) |keycode| {
        text.visible_start = 5;
        text.cursor = 5;
        text.last_input = 19;
        try text.key(NavigationSession{}, keycode, true, 2);
        try t.expectEqual(5, text.last_input);
        text.cursor = text.len();
        try text.key(NavigationSession{}, keycode, true, 2);
        try t.expectEqual(5, text.last_input);
        try t.expectEqual(19, text.len());
    }
}

test "9term remembers the input line across incoming output and history edits" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    try text.receive("one\ncmd\n");
    text.last_input = text.len();
    try text.receive("two\nthree\n");
    try t.expectEqual(8, text.last_input);
    text.cursor = 1;
    try text.insert('π');
    try t.expectEqual(9, text.last_input);
    text.erase(0, 5);
    try t.expectEqual(4, text.last_input);
    text.erase(2, 6);
    try t.expectEqual(2, text.last_input);

    text.cursor = text.len();
    try text.insert('x');
    text.last_input = text.cursor;
    try text.receive("more\n");
    try t.expectEqual(text.len(), text.last_input);
}

test "9term counts logical lines upwards and frame rows downwards" {
    const t = std.testing;
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 29, .cols = 80, .tab = 8, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try text.receive(&@as([80]u8, @splat('x')));
    try text.receive("\ny\n");
    try text.receive(&@as([81]u8, @splat('z')));
    try text.receive("\nt\n");
    try grid.layout(&text);
    try t.expectEqualSlices(usize, &.{ 0, 81, 83, 163, 165, 167 }, grid.lines.items);
    for (0..80) |_| {
        try text.receive(&@as([100]u8, @splat('a')));
        try text.receive("\n");
    }
    text.show = text.len();
    for ([_]usize{ 363, 315, 213, 239, 288 }, 0..) |thumb, step| {
        switch (step) {
            1 => text.back_lines = 9,
            2 => text.back_lines = 19,
            3 => text.top += 9,
            4 => text.top += 19,
            else => {},
        }
        try grid.layout(&text);
        try t.expectEqual(thumb, 1 + grid.lines.items[grid.first] * 438 / text.len());
    }
    try text.receive(&@as([512]u8, @splat('b')));
    try t.expectEqual(text.len() - 128, text.back(text.len(), 1));
    try t.expectEqual(text.len() - 256, text.nextLine(text.len() - 512));
}

const NavigationSession = struct {
    fn send(_: @This(), _: Str) !void {
        return error.UnexpectedInput;
    }
    fn cooked(_: @This()) bool {
        return true;
    }
};

test "9term arrow and page keys round down in one and two row frames" {
    const t = std.testing;
    const key = @import("keyboard.zig");
    const session = NavigationSession{};
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    try text.receive("line1\nline2\nline3\nline4\nline5\nline6\n");
    var grid = Grid{ .a = t.allocator, .rows = 2, .cols = 30, .tab = 4, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try grid.layout(&text);
    for ([_]u32{ key.Kdown, key.Kpgdown, key.Kup, key.Kpgup }, [_]usize{ 0, 6, 6, 0 }) |k, expected| {
        try text.key(session, k, true, grid.rows);
        try grid.layout(&text);
        try t.expectEqual(expected, text.visible_start);
    }
    grid.rows = 1;
    text.origin = 6;
    try grid.layout(&text);
    for ([_]u32{ key.Kpgdown, key.Kpgup }) |k| {
        try text.key(session, k, true, grid.rows);
        try grid.layout(&text);
        try t.expectEqual(6, text.visible_start);
    }
}

test "9term Down and PageDown reach the end of a partial last line" {
    const t = std.testing;
    const key = @import("keyboard.zig");
    const session = NavigationSession{};
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    try text.receive("\ntail");
    var grid = Grid{ .a = t.allocator, .rows = 3, .cols = 10, .tab = 4, .cw = 8, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try grid.layout(&text);
    for ([_]u32{ key.Kdown, key.Kdown, key.Kpgup, key.Kpgdown }, [_]usize{ 1, 5, 0, 5 }) |k, expected| {
        try text.key(session, k, true, grid.rows);
        try grid.layout(&text);
        try t.expectEqual(expected, text.visible_start);
    }
}

test "9term erase keys and drag scrolling respect a partial line at the top" {
    const t = std.testing;
    var text = Text{ .a = t.allocator, .hold = true };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 3, .cols = 10, .tab = 4, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    const session = struct {
        fn send(_: @This(), _: Str) !void {
            return error.UnexpectedInput;
        }
        fn cooked(_: @This()) bool {
            return false;
        }
    }{};
    for ("abcdefghijabcdefghijabcdefghijabcdefg") |ch| {
        try text.key(session, ch, true, grid.rows);
        try grid.layout(&text);
    }
    try t.expectEqual(31, text.visible_start);
    for ([_]u32{ 21, 8, 23 }) |keycode| {
        try text.key(session, keycode, true, grid.rows);
        try grid.layout(&text);
        try t.expectEqual(31, text.len());
    }
    var selection: Selection = .{};
    selection.update(&text, 31, d.Pt(left, 6), 100, true);
    selection.track(&grid, d.Pt(left, 0));
    try t.expectEqual(0, try selection.scroll(&text, &grid, 200));
    try t.expectEqual(0, text.top);
}

test "9term tab stops use base zero and contract near the right edge" {
    const t = std.testing;
    try t.expectEqual(8, tabStop("0x8"));
    try t.expectEqual(8, tabStop("010"));
    try t.expectEqual(10, tabStop("  +10px"));
    try t.expectEqual(4, tabStop("0"));
    try t.expectEqual(4, tabStop("-2"));
    var text = Text{ .a = t.allocator };
    defer text.deinit();
    var grid = Grid{ .a = t.allocator, .rows = 6, .cols = 10, .tab = 8, .cw = 9, .lh = 15 };
    defer grid.lines.deinit(t.allocator);
    try text.receive("x\tm\nabcdefgh\tX\n");
    try grid.layout(&text);
    try t.expectEqualSlices(usize, &.{ 0, 4, 15 }, grid.lines.items);
    try t.expectEqual(2, grid.hit(&text, d.Pt(89, 8)));
    try t.expectEqual(13, grid.hit(&text, d.Pt(98, 22)));
}
