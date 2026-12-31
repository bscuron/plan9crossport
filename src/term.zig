// Editable line input and scrolling transcript for the 9term window.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Font = @import("font.zig").Font;
const Window = @import("window.zig").Window;
const windows = @import("builtin").os.tag == .windows;
const pty = @import("pty.zig");
const utf = @import("utf.zig");
const Runes = std.ArrayList(u21);
const Size = @import("imageview.zig").Size;
const Env = std.process.Environ.Map;
const Args = []const [:0]const u8;
const left = 17;
const pad = 4;
const Text = struct {
    a: Alloc,
    output: Runes = .empty,
    input: Runes = .empty,
    cursor: usize = 0,
    anchor: usize = 0,
    end: usize = 0,
    hold: bool = false,
    scroll: usize = 0,
    escape: enum { none, esc, csi, osc, osc_end } = .none,
    cr: bool = false,
    osc: std.ArrayList(u8) = .empty,
    title: std.ArrayList(u8) = .empty,
    relabel: bool = false,
    incomplete: [4]u8 = undefined,
    used: usize = 0,
    fn deinit(t: *Text) void {
        t.input.deinit(t.a);
        t.osc.deinit(t.a);
        t.title.deinit(t.a);
        t.output.deinit(t.a);
    }
    fn len(t: *Text) usize {
        return t.input.items.len + t.output.items.len;
    }
    fn rune(t: *Text, i: usize) u21 {
        return if (i < t.output.items.len) t.output.items[i] else t.input.items[i - t.output.items.len];
    }
    fn label(t: *Text) !void {
        const msg = t.osc.items;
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
        return c >= 128 or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
    }
    fn doubleClick(t: *Text, at: usize) void {
        t.anchor = at;
        t.end = at;
        const before = if (at == 0) '\n' else t.rune(at - 1);
        const after = if (at == t.len()) '\n' else t.rune(at);
        const opening = "({[<\n'\"\x60";
        const right = ")}]>\n'\"\x60";
        for (opening, right) |l, r| {
            if (l == before) {
                var depth: usize = 1;
                for (at..t.len()) |i| {
                    const c = t.rune(i);
                    if (c == r) depth -= 1 else if (c == l) depth += 1;
                    if (depth == 0) {
                        t.end = i + @as(usize, @intFromBool(c == '\n'));
                        return;
                    }
                }
                if (l == '\n') t.end = t.len();
                return;
            }
            if (r == after) {
                var depth: usize = 1;
                var i = at;
                while (i != 0) {
                    i -= 1;
                    const c = t.rune(i);
                    if (c == l) depth -= 1 else if (c == r) depth += 1;
                    if (depth == 0) {
                        t.anchor = i + 1;
                        break;
                    }
                }
                if (r == '\n') {
                    if (depth != 0) t.anchor = 0;
                    if (t.end < t.len()) t.end += 1;
                }
                return;
            }
        }
        while (t.end < t.len() and word(t.rune(t.end))) t.end += 1;
        while (t.anchor > 0 and word(t.rune(t.anchor - 1))) t.anchor -= 1;
    }
    fn complete(t: *Text, io: Io, base: Io.Dir) !void {
        if (t.cursor < t.input.items.len and t.input.items[t.cursor] > ' ') return;
        var first = t.cursor;
        while (first > 0 and t.input.items[first - 1] > ' ') first -= 1;
        const s = try t.encode(t.output.items.len + first, t.output.items.len + t.cursor);
        defer t.a.free(s);
        const slash = std.mem.lastIndexOfAny(u8, s, if (windows) "/\\" else "/");
        const start = if (slash) |i| i + 1 else 0;
        const path = s[0..start];
        const root = if (std.fs.path.isAbsolute(path)) "" else t.directory();
        const dir = try std.fs.path.join(t.a, &.{ root, path });
        defer t.a.free(dir);
        var result = try @import("complete.zig").complete(t.a, io, base, dir, s[start..]) orelse return;
        defer result.deinit();
        if (result.advance) {
            var bytes = result.string orelse return;
            while (utf.decode(bytes)) |r| {
                try t.insert(r.value);
                bytes = bytes[r.width..];
            }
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
            try t.output.insertSlice(t.a, here, runes.items);
        }
        t.anchor = 0;
        t.end = 0;
    }
    fn receive(t: *Text, data: Str) !void {
        for (data) |byte| {
            switch (t.escape) {
                .esc => {
                    if (byte == ']') t.osc.clearRetainingCapacity();
                    t.escape = switch (byte) {
                        '[' => .csi,
                        ']' => .osc,
                        else => .none,
                    };
                    continue;
                },
                .csi => {
                    if (byte >= 0x40 and byte <= 0x7e) t.escape = .none;
                    continue;
                },
                .osc => {
                    if (byte == 7) {
                        try t.label();
                        t.escape = .none;
                    } else if (byte == 27) t.escape = .osc_end else if (t.osc.items.len <= 4096) try t.osc.append(t.a, byte);
                    continue;
                },
                .osc_end => {
                    if (byte == 92) try t.label();
                    t.escape = if (byte == '\\') .none else .osc;
                    continue;
                },
                .none => {},
            }
            if (byte == 27) {
                t.escape = .esc;
                continue;
            }
            if (t.cr and byte != '\n') {
                while (t.output.items.len != 0 and t.output.items[t.output.items.len - 1] != '\n') _ = t.output.pop();
            }
            t.cr = false;
            if (byte == '\r') {
                t.cr = true;
                continue;
            }
            if (byte == 8) {
                if (t.output.items.len != 0 and t.output.items[t.output.items.len - 1] != '\n') _ = t.output.pop();
                continue;
            }
            if (byte < 32 and byte != '\t' and byte != '\n') continue;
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
        if (t.output.items.len > 1024 * 1024) {
            const keep = 768 * 1024;
            const cut = t.output.items.len - keep;
            std.mem.copyForwards(u21, t.output.items[0..keep], t.output.items[cut..]);
            t.output.items.len = keep;
            t.anchor -|= cut;
            t.end -|= cut;
        }
        t.anchor = @min(t.anchor, t.len());
        t.end = @min(t.end, t.len());
    }
    fn erase(t: *Text, start: usize, stop: usize) void {
        const chars = t.input.items;
        std.mem.copyForwards(u21, chars[start..][0 .. chars.len - stop], chars[stop..]);
        t.input.items.len -= stop - start;
        t.cursor = start;
    }
    fn deselect(t: *Text) void {
        if (t.anchor != t.end and @min(t.anchor, t.end) >= t.output.items.len) {
            t.erase(@min(t.anchor, t.end) - t.output.items.len, @max(t.anchor, t.end) - t.output.items.len);
        }
        t.anchor = 0;
        t.end = 0;
    }
    fn insert(t: *Text, ch: u21) !void {
        try t.input.insert(t.a, t.cursor, ch);
        t.cursor += 1;
    }
    fn encode(t: *Text, begin: usize, stop: usize) ![]u8 {
        var bytes = Io.Writer.Allocating.init(t.a);
        defer bytes.deinit();
        for (begin..stop) |i| try utf.write(&bytes.writer, t.rune(i));
        return bytes.toOwnedSlice();
    }
    fn commit(t: *Text, session: anytype) !void {
        const bytes = try t.encode(t.output.items.len, t.len());
        defer t.a.free(bytes);
        try session.send(bytes);
        t.input.clearRetainingCapacity();
        t.cursor = 0;
    }
    fn key(t: *Text, session: anytype, k: u32, cooked: bool, rows: usize) !void {
        if (!cooked) {
            const seq: ?Str = switch (k) {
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
            return session.send(buf[0..n]);
        }
        switch (k) {
            0xf00d => {
                t.scroll = std.math.maxInt(usize);
                return;
            },
            0xf018 => {
                t.scroll = 0;
                return;
            },
            0xf00e, 0xf00f => {
                t.scroll +|= @max(1, rows * (if (k == 0xf00e) @as(usize, 1) else 2) / 3);
                return;
            },
            0x80, 0xf013 => {
                t.scroll -|= @max(1, rows * (if (k == 0x80) @as(usize, 1) else 2) / 3);
                return;
            },
            0xf011 => {
                t.cursor -|= 1;
                return;
            },
            0xf012 => {
                t.cursor = @min(t.input.items.len, t.cursor + 1);
                return;
            },
            27 => {
                t.hold = !t.hold;
                if (!t.hold and std.mem.findScalar(u21, t.input.items, '\n') != null) try t.commit(session);
                return;
            },
            127, 3 => {
                t.input.clearRetainingCapacity();
                t.cursor = 0;
                t.hold = false;
                t.anchor = 0;
                t.end = 0;
                return session.send("\x03");
            },
            else => {},
        }
        t.scroll = 0;
        t.deselect();
        switch (k) {
            4 => {
                try t.commit(session);
                try session.send("\x04");
            },
            8 => if (t.cursor > 0) t.erase(t.cursor - 1, t.cursor),
            21, 23 => {
                var start = t.cursor;
                if (k == 23) while (start > 0 and t.input.items[start - 1] != '\n' and !word(t.input.items[start - 1])) {
                    start -= 1;
                };
                while (start > 0 and t.input.items[start - 1] != '\n' and (k == 21 or word(t.input.items[start - 1]))) start -= 1;
                t.erase(start, t.cursor);
            },
            10 => {
                try t.insert('\n');
                if (!t.hold) try t.commit(session);
            },
            9, 32...126, 129...0x10ffff => try t.insert(@intCast(k)),
            else => {},
        }
    }
};
const Grid = struct {
    a: Alloc,
    rows: usize,
    cols: usize,
    tab: usize,
    cw: i32,
    lh: i32,
    lines: std.ArrayList(usize) = .empty,
    first: usize = 0,
    fn layout(g: *Grid, t: *Text) !void {
        g.lines.clearRetainingCapacity();
        try g.lines.append(g.a, 0);
        var x: usize = 0;
        for (0..t.len()) |i| {
            const c = t.rune(i);
            x += if (c == '\t') g.tab - x % g.tab else 1;
            if (c == '\n' or x >= g.cols) {
                try g.lines.append(g.a, i + 1);
                x = 0;
            }
        }
        const max = g.lines.items.len -| g.rows;
        t.scroll = @min(t.scroll, max);
        g.first = max - t.scroll;
    }
    fn hit(g: *Grid, t: *Text, p: d.Point) usize {
        const y = g.first + @as(usize, @intCast(@divTrunc(@max(0, p.y - pad), g.lh)));
        if (y >= g.lines.items.len) return t.len();
        var i = g.lines.items[y];
        const end = if (y + 1 < g.lines.items.len) g.lines.items[y + 1] else t.len();
        var x: i32 = left;
        var col: usize = 0;
        while (i < end) : (i += 1) {
            const c = t.rune(i);
            if (c == '\n') break;
            const step = if (c == '\t') g.tab - col % g.tab else 1;
            col += step;
            const w = g.cw * @as(i32, @intCast(step));
            if (p.x < x + @divTrunc(w, 2)) break;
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
    fn render(g: *Grid, t: *Text, font: *Font, im: mem.Image) !void {
        try g.layout(t);
        im.fill(0xffffeaff);
        const h: usize = @intCast(im.r.max.y);
        const lines = g.lines.items;
        box(im, d.Rect(2, 0, 12, im.r.max.y), 0x99994c);
        box(im, d.Rect(2, @intCast(g.first * h / lines.len), 12, @intCast(@min(h, (g.first + g.rows) * h / lines.len + 1))), 0xffffff);
        const top = @min(t.anchor, t.end);
        const bottom = @max(t.anchor, t.end);
        const cursor = t.output.items.len + t.cursor;
        for (g.first..@min(lines.len, g.first + g.rows)) |row| {
            const y = pad + @as(i32, @intCast(row - g.first)) * g.lh;
            const end = if (row + 1 < lines.len) lines[row + 1] else t.len();
            var col: usize = 0;
            var x: i32 = left;
            for (lines[row]..end) |i| {
                const c = t.rune(i);
                const step = if (c == '\t') g.tab - col % g.tab else 1;
                col += step;
                const w = g.cw * @as(i32, @intCast(step));
                if (i >= top and i < bottom) box(im, d.Rect(x, y, x + w, y + g.lh), 0xeeee9e);
                if (i == cursor and top == bottom) box(im, d.Rect(x - 1, y, x + 1, y + g.lh), if (t.hold) 0x0000ff else 0);
                if (c != '\n' and c != '\t') if (try font.glyph(c)) |glyph| glyph.render(im, d.Pt(x, y), im.r, if (t.hold) 0x0000ffff else 0x000000ff);
                x += w;
            }
            if (row + 1 == lines.len and end == cursor and top == bottom) box(im, d.Rect(x - 1, y, x + 1, y + g.lh), if (t.hold) 0x0000ff else 0);
        }
    }
};
fn loadFont(io: Io, a: Alloc, env: *const Env, self: Str) !Font {
    if (env.get("font")) |path| if (path.len > 0) return Font.open(io, a, path);
    const bin = std.fs.path.dirname(self) orelse ".";
    const font = if (env.get("PLAN9")) |root| try std.fs.path.join(a, &.{ root, "font/pelm/unicode.9.font" }) else try std.fs.path.join(a, &.{ bin, "../font/pelm/unicode.9.font" });
    defer a.free(font);
    return Font.open(io, a, font);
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
    return post.listen(io, a, env.get("USER") orelse "none", env, name);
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
fn snapshot(clients: *Io.Group, stream: Io.net.Stream, io: Io, t: *Text, g: *Grid) !void {
    errdefer stream.close(io);
    // Copy before sending so the editor can continue while the reader drains.
    const begin = g.lines.items[g.first];
    const stop = if (g.first + g.rows < g.lines.items.len) g.lines.items[g.first + g.rows] else t.len();
    const data = try t.encode(begin, stop);
    errdefer t.a.free(data);
    try clients.concurrent(io, sendSnapshot, .{ io, t.a, stream, data });
}
pub fn run(io: Io, a: Alloc, environment: *const Env, self: Str, args: Args) !u8 {
    if (!pty.supported) return error.DisplayUnavailable;
    var env = try environment.clone(a);
    defer env.deinit();
    var size = Size{ .w = 740, .h = 440 };
    var cooked = false;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const flags = args[i][1..];
        i += 1;
        if (std.mem.eql(u8, flags, "-")) break;
        for (flags, 0..) |c, j| switch (c) {
            'a', 's', 'w' => {},
            'c' => cooked = true,
            'f', 'W' => {
                const v: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                    if (i == args.len) return error.Usage;
                    i += 1;
                    break :blk args[i - 1];
                };
                if (c == 'f') try env.put("font", v) else size = try Size.parse(v);
                break;
            },
            else => return error.Usage,
        };
    }
    var font = try loadFont(io, a, &env, self);
    defer font.deinit();
    const cw = @max(1, try font.runeWidth('0'));
    if (size.w < left + pad + cw or size.h < font.height + 2 * pad) return error.SmallWindow;
    const cols: u16 = @intCast(@divTrunc(@as(i32, size.w) - left - pad, cw));
    var rows: u16 = @intCast(@divTrunc(@as(i32, size.h) - 2 * pad, font.height));
    const tab = std.fmt.parseInt(u16, env.get("tabstop") orelse env.get("TABSTOP") orelse "4", 10) catch 4;
    var grid = Grid{ .a = a, .cols = cols, .rows = rows, .tab = if (tab == 0) 4 else tab, .cw = cw, .lh = font.height };
    defer grid.lines.deinit(a);
    var text = Text{ .a = a };
    defer text.deinit();
    var screen = try mem.Image.init(a, d.Rect(0, 0, size.w, size.h), d.XRGB32);
    defer screen.deinit();
    var win: Window = undefined;
    try win.openResizable(io, a, &env, "9term", size.w, size.h);
    defer win.close();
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
    var session = try pty.Session.start(io, a, &env, self, "9term", args[i..], .{ .cols = cols, .rows = rows, .width = size.w, .height = size.h });
    defer session.deinit();
    var buttons: u32 = 0;
    var previous_click: ?usize = null;
    var click_time: u32 = 0;
    var dirty = true;
    while (true) {
        if (dirty) {
            try grid.render(&text, &font, screen);
            try win.present(screen);
            dirty = false;
        }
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
            _ = try std.posix.poll(&fds, if (buffered) 0 else -1);
            keyboard = buffered or fds[0].revents != 0;
            output = fds[1].revents != 0;
            capture = fds[2].revents != 0;
        }
        if (output) {
            var buf: [8192]u8 = undefined;
            const n = try session.read(&buf);
            if (n == 0) return 0;
            try text.receive(buf[0..n]);
            if (text.relabel) {
                try win.label(text.title.items);
                text.relabel = false;
            }
            dirty = true;
        }
        if (windows) {
            var waiting: [1]Io.net.Stream = undefined;
            if (try requests.get(io, &waiting, 0) != 0) {
                if (dirty) grid.layout(&text) catch |err| {
                    waiting[0].close(io);
                    return err;
                };
                try snapshot(&clients, waiting[0], io, &text, &grid);
            }
        } else if (capture) {
            if (dirty) try grid.layout(&text);
            try snapshot(&clients, try service.?.listener.accept(io), io, &text, &grid);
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
                    try session.resize(.{ .rows = rows, .cols = columns, .width = size.w, .height = size.h });
                    dirty = true;
                }
            },
            .close => return 0,
            .expose => try win.present(screen),
            .key => |k| {
                const editing = cooked or session.cooked();
                if (editing and (k == 6 or k == 0xf014)) {
                    text.complete(io, .cwd()) catch {};
                } else try text.key(&session, k, editing, rows);
                dirty = true;
            },
            .mouse => |m| {
                const pressed = m.buttons & ~buttons;
                buttons = m.buttons;
                if (buttons == 0) continue;
                const pos = d.Pt(m.x, m.y);
                if (pressed & 8 != 0) text.scroll +|= 3 else if (pressed & 16 != 0) text.scroll -|= 3 else if (m.x < left) {
                    const y: usize = @intCast(std.math.clamp(m.y, 0, size.h));
                    const n = rows * y / size.h;
                    if (buttons & 1 != 0) text.scroll +|= n else if (buttons & 4 != 0) text.scroll -|= n else if (buttons & 2 != 0) text.scroll = grid.lines.items.len * (size.h - y) / size.h;
                } else if (buttons & 1 != 0) {
                    text.end = grid.hit(&text, pos);
                    if (pressed & 1 != 0) {
                        text.anchor = text.end;
                        if (previous_click == text.end and m.time -% click_time < 500) {
                            text.doubleClick(text.end);
                            previous_click = null;
                        } else previous_click = text.end;
                        click_time = m.time;
                    }
                    text.cursor = text.end -| text.output.items.len;
                } else if (pressed & 2 != 0 and text.anchor != text.end) {
                    const selected = try text.encode(@min(text.anchor, text.end), @max(text.anchor, text.end));
                    defer a.free(selected);
                    try session.send(selected);
                    if (!std.mem.endsWith(u8, selected, "\n")) try session.send("\n");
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
    try std.testing.expectEqualStrings("€!\nab", bytes);
    var writer = Io.Writer.Allocating.init(a);
    defer writer.deinit();
    const Fake = struct {
        out: *Io.Writer,
        fn send(f: @This(), s: Str) !void {
            try f.out.writeAll(s);
        }
    };
    const fake = Fake{ .out = &writer.writer };
    for ([_]u32{ 27, 'a', 'c', 0xf011, 'b', 0xf012, ' ', 'd', 23, 10 }) |k| try t.key(fake, k, true, 20);
    try std.testing.expectEqual(0, writer.written().len);
    try t.key(fake, 27, true, 20);
    try t.key(fake, 0xf011, false, 20);
    try std.testing.expectEqualStrings("abc \n\x1b[D", writer.written());
}

test "queued 9term snapshots accept independently of the window pump" {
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
    var grid = Grid{ .a = a, .rows = 2, .cols = 80, .tab = 8, .cw = 8, .lh = 12 };
    defer grid.lines.deinit(a);
    try grid.layout(&text);
    try snapshot(&group, try requests.getOne(io), io, &text, &grid);
    var bytes: [32]u8 = undefined;
    var r = reader.reader(io, &bytes);
    try t.expectEqualStrings("next\nlast", try r.interface.take(9));
}
test "9term OSC directories and hold, completion and nested double clicks" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(t.io, "work", .default_dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "work/hello", .data = "" });
    var text = Text{ .a = t.allocator };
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
    try text.insert('h');
    try text.complete(t.io, tmp.dir);
    const input = try text.encode(text.output.items.len, text.len());
    defer t.allocator.free(input);
    try t.expectEqualStrings("hello ", input);
}
