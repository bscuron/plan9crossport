// Run a local PTY inside an Acme window. Event reads and output edits need
// independent 9P connections since an event read can block indefinitely.
const std = @import("std");
const acme = @import("acme.zig");
const pty = @import("pty.zig");
const utf = @import("utf.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const rubout = if (@import("builtin").os.tag == .windows) 3 else 127;
const Input = struct {
    a: Alloc,
    chars: std.ArrayList(u21) = .empty,
    start: usize = 0,
    fn edit(in: *Input, event: acme.Event, text: Str, raw: bool, out: *Io.Writer) !void {
        const e = event.original;
        if (e.origin != 'K' and e.origin != 'M') return;
        if (e.op == 'D') {
            const first = @min(in.chars.items.len, e.q0 -| in.start);
            const last = @min(in.chars.items.len, e.q1 -| in.start);
            if (last > first) in.chars.replaceRangeAssumeCapacity(first, last - first, &.{});
            const removed = @min(e.q1, in.start) -| e.q0;
            if (raw and e.q1 >= in.start) try out.splatByteAll(8, removed);
            in.start -|= removed;
            return;
        }
        if (e.op != 'I') return;
        if (e.q0 < in.start) {
            in.start += e.q1 -| e.q0;
            return;
        }
        const index = e.q0 - in.start;
        if (index > in.chars.items.len) return;
        if (e.origin == 'K' and std.mem.findAny(u8, text, "\x03\x7f") != null) {
            // Ctrl-C leaves the typed text in the body but cancels the
            // pending line. A standalone DEL is handled before editing.
            in.start += in.chars.items.len + (if (raw) 0 else e.q1 -| e.q0);
            in.chars.clearRetainingCapacity();
            return out.writeByte(rubout);
        }
        try in.insert(index, text, raw, out);
        // In raw mode the caller removed this insertion from Acme.
        if (raw) in.start -|= e.q1 -| e.q0;
    }
    fn insert(in: *Input, index: usize, text: Str, raw: bool, out: *Io.Writer) !void {
        var bytes = text;
        var pos: usize = index;
        while (utf.decode(bytes)) |r| {
            bytes = bytes[r.width..];
            try in.chars.insert(in.a, pos, r.value);
            pos += 1;
        }
        var n: usize = 0;
        for (in.chars.items, 0..) |r, i| if (r == '\n' or r == 4) {
            n = i + 1;
        };
        if (raw) n = in.chars.items.len;
        if (n == 0) return;
        for (in.chars.items[0..n]) |r| try utf.write(out, r);
        in.start += n;
        in.chars.replaceRangeAssumeCapacity(0, n, &.{});
    }
};
// win labels are directory changes, with an optional /-sysname suffix.
// Keep control characters out of the line-oriented Acme ctl file.
fn labelCommand(buf: []u8, dir: Str, name: Str) ?Str {
    if (std.mem.eql(u8, dir, "*9term-hold+") or !std.unicode.utf8ValidateSlice(dir)) return null;
    for (dir) |c| if (c < ' ') return null;
    if (std.mem.lastIndexOfScalar(u8, dir, '/')) |slash| {
        if (std.mem.startsWith(u8, dir[slash..], "/-")) return std.fmt.bufPrint(buf, "name {s}\n", .{dir}) catch null;
    }
    const sep: Str = if (std.mem.endsWith(u8, dir, "/")) "" else "/";
    return std.fmt.bufPrint(buf, "name {s}{s}-{s}\n", .{ dir, sep, name }) catch null;
}

fn noEchoPrompt(bytes: Str) bool {
    const line = std.mem.trimEnd(u8, bytes, " ");
    return std.mem.endsWith(u8, line, ":") and
        (std.ascii.findIgnoreCase(line, "password") != null or
            std.ascii.findIgnoreCase(line, "passphrase") != null);
}

// Serialize the address/data pair with updates to the rune position where
// program output ends and editable, unsent input begins. A blocking PTY
// write must release this lock so that output can still be drained.
const Console = struct {
    io: Io,
    window: *acme.Window,
    name: Str,
    typing: Input,
    cook: bool = true,
    prompt: bool = false,
    echo: pty.Echo = .{},
    mutex: Io.Mutex = .init,

    fn writeAt(c: *Console, at: usize, bytes: Str) !void {
        var buf: [32]u8 = undefined;
        try c.window.write("addr", try std.fmt.bufPrint(&buf, "#{d}", .{at}));
        try c.window.write("data", bytes);
    }
    fn label(c: *Console, dir: Str) !void {
        var buf: [512]u8 = undefined;
        const command = labelCommand(&buf, dir, c.name) orelse return;
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        try c.window.ctl(command);
    }
    fn display(c: *Console, bytes: Str) !void {
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        c.prompt = noEchoPrompt(bytes);
        try c.writeAt(c.typing.start, bytes);
        c.typing.start += utf.utflen(bytes);
        try c.window.ctl("show\n");
    }
    fn handle(c: *Console, received: acme.Event, echoed: bool, out: *Io.Writer) !void {
        try c.mutex.lock(c.io);
        defer c.mutex.unlock(c.io);
        const in = &c.typing;
        var event = received;
        const e = &event.original;
        if (e.origin == 'E') {
            if (e.op == 'I') in.start += e.q1 -| e.q0;
            if (e.op == 'D') in.start -|= e.q1 -| e.q0;
            return;
        }
        const raw = (!c.cook or c.prompt) and !echoed;
        if (e.op == 'D') return in.edit(event, "", raw, out);
        // win.c handles a standalone DEL anywhere. Other edits before
        // the typing point only shift it. In particular, a newline in
        // the transcript must not turn off nocook or expose raw input.
        const interrupt = e.op == 'I' and e.nr == 1 and std.mem.eql(u8, e.text.bytes(), "\x7f");
        if (e.op == 'I' and e.q0 < in.start and !interrupt)
            return in.edit(event, "", raw, out);
        // A burst of key events may already be queued before Acme
        // processes our deletion of the previous raw character.
        const end = in.start + in.chars.items.len;
        if (raw and e.op == 'I' and e.q0 > end) {
            e.q1 = @intCast(end + (e.q1 -| e.q0));
            e.q0 = @intCast(end);
        }
        const target = if (e.op == 'I') &event.original else event.target();
        var text = Io.Writer.Allocating.init(in.a);
        defer text.deinit();
        if (target.nr == 0 and target.q1 > target.q0) {
            // Acme omits the inline text of long insertions/selections.
            var buf: [48]u8 = undefined;
            try c.window.write("addr", try std.fmt.bufPrint(&buf, "#{d},#{d}", .{ target.q0, target.q1 }));
            try c.window.read("xdata", &text.writer);
        } else try text.writer.writeAll(target.text.bytes());
        if (e.op == 'I') {
            if (interrupt or (raw and e.q0 >= in.start and e.q0 <= in.start + in.chars.items.len)) {
                var buf: [48]u8 = undefined;
                try c.window.write("addr", try std.fmt.bufPrint(&buf, "#{d},#{d}", .{ e.q0, e.q1 }));
                try c.window.write("data", "");
            }
            if (interrupt) return out.writeByte(rubout);
            try in.edit(event, text.written(), raw, out);
            if (std.mem.endsWith(u8, text.written(), "\n")) c.cook = true;
            return;
        }
        if (std.ascii.eqlIgnoreCase(text.written(), "cook")) {
            c.cook = true;
            return;
        }
        if (std.ascii.eqlIgnoreCase(text.written(), "nocook")) {
            c.cook = false;
            return;
        }
        if (event.arg.bytes().len != 0) {
            if (text.written().len != 0) try text.writer.writeByte(' ');
            try text.writer.writeAll(event.arg.bytes());
        }
        if (text.written().len == 0) return;
        if (!std.mem.endsWith(u8, text.written(), "\n")) try text.writer.writeByte('\n');
        // An executed command joins pending input and appears in the
        // transcript before any response from the child.
        try c.writeAt(in.start + in.chars.items.len, text.written());
        try c.window.ctl("dot=addr\nshow\n");
        try in.insert(in.chars.items.len, text.written(), raw, out);
    }
};
// win.c sends Acme its original click, even after consuming expansion
// and argument records. Only commands handled by the PTY use target().
fn acmeReply(event: *const acme.Event, buf: *[32]u8) ?Str {
    const e = event.original;
    switch (e.op) {
        'x', 'X' => {
            const empty_tag = e.op == 'x' and e.nr == 0 and event.expanded.nr == 0;
            if (e.flag & 1 == 0 and !empty_tag) return null;
        },
        'L', 'l', 'R', 'r' => {},
        else => return null,
    }
    return std.fmt.bufPrint(buf, "{c}{c}{d} {d}\n", .{ e.origin, e.op, e.q0, e.q1 }) catch unreachable;
}

fn input(events: *acme.Events, session: *pty.Session, console: *Console, debug: bool) anyerror!void {
    while (try events.next()) |event| {
        const e = event.original;
        if (debug) std.debug.print("win: {c}{c} {d} {d}\n", .{ e.origin, e.op, e.q0, e.q1 });
        if (e.origin != 'K' and e.origin != 'M' and e.origin != 'E') continue;
        switch (e.op) {
            'I', 'D' => {},
            'x', 'X', 'L', 'l', 'R', 'r' => {
                if (e.origin == 'E') continue;
                var buf: [32]u8 = undefined;
                if (acmeReply(&event, &buf)) |reply| {
                    try events.write(reply);
                    continue;
                }
            },
            else => continue,
        }
        var pending = Io.Writer.Allocating.init(console.typing.a);
        defer pending.deinit();
        const echoed = session.cooked();
        try console.handle(event, echoed, &pending.writer);
        const data = pending.written();
        if (data.len == 0) continue;
        if (@import("builtin").os.tag != .windows and echoed and !std.mem.eql(u8, data, "\x7f")) {
            try console.mutex.lock(console.io);
            defer console.mutex.unlock(console.io);
            try console.echo.expect(console.typing.a, data);
        }
        try session.send(data);
    }
}
// Acme win removes the terminal's BS-space-BS feedback. A stand-alone
// carriage return starts a new line at the head of a read, or overwrites
// the current line when its beginning is within the same read.
fn transcript(bytes: []u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    // rcstart.c dropcrnl strips one CR preceding each LF. Then win.c
    // dropcr interprets remaining carriage returns, so CR CR LF yields
    // two newlines.
    while (i < bytes.len) : (i += 1) {
        const byte = bytes[i];
        if (byte == 8) {
            if (std.mem.startsWith(u8, bytes[i..], "\x08 \x08")) i += 2;
            continue;
        }
        if (byte == '\r' and i + 1 < bytes.len and bytes[i + 1] == '\n') continue;
        bytes[n] = byte;
        n += 1;
    }
    const end = n;
    var line: usize = 0;
    i = 0;
    n = 0;
    while (i < end) : (i += 1) {
        const byte = bytes[i];
        if (byte == '\r') {
            while (i + 1 < end and bytes[i + 1] == '\r') i += 1;
            if (line != 0 and (i + 1 == end or bytes[i + 1] != '\n')) {
                n = line;
                continue;
            }
        }
        bytes[n] = if (byte == '\r') '\n' else byte;
        n += 1;
        if (bytes[n - 1] == '\n') line = n;
    }
    return n;
}

// ConPTY sends terminal decoration even for a plain cmd.exe prompt. Acme
// displays a transcript, so consume CSI and OSC controls without rendering
// them. Return null to carry a partial sequence across reads. Leave Plan 9
// directory messages (ESC ] ; dir BEL) for the label handler below.
fn terminalControl(rest: Str) ?usize {
    if (rest.len < 2) return null;
    switch (rest[1]) {
        '[' => {
            for (rest[2..], 2..) |c, i| {
                if (c >= 0x40 and c <= 0x7e) return i + 1;
                if (c < 0x20 or c > 0x3f) return i;
            }
        },
        ']' => {
            if (rest.len > 2 and rest[2] == ';') return 0;
            for (rest[2..], 2..) |c, i| {
                if (c == 7 or (c == '\\' and rest[i - 1] == 27)) return i + 1;
                if (c == '\n' or c == '\r') return i;
            }
        },
        else => return 0,
    }
    return null;
}

test "win consumes split ConPTY decoration and preserves Acme labels" {
    for ([_]Str{ "\x1b[?25l", "\x1b[2J", "\x1b[m", "\x1b]0;cmd.exe\x07", "\x1b]2;title\x1b\\" }) |item| {
        for (1..item.len) |n| try std.testing.expect(terminalControl(item[0..n]) == null);
        try std.testing.expectEqual(item.len, terminalControl(item).?);
    }
    try std.testing.expectEqual(0, terminalControl("\x1b];/tmp\x07").?);
    try std.testing.expectEqual(3, terminalControl("\x1b[Hprompt").?);
}

fn output(console: *Console, session: *pty.Session) anyerror!void {
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const count = try session.read(buf[n..]);
        if (count == 0) return;
        if (@import("builtin").os.tag != .windows) {
            try console.mutex.lock(console.io);
            defer console.mutex.unlock(console.io);
            const data = buf[n..][0..count];
            n += transcript(data[0..console.echo.cancel(data)]);
        } else n += count;
        var end: usize = 0;
        var written: usize = 0;
        while (end < n) {
            if (buf[end] == 27) {
                const prefix = "\x1b];";
                const rest = buf[end..n];
                if (@import("builtin").os.tag == .windows) {
                    // Bound malformed controls so a full buffer can make progress.
                    const skip = terminalControl(rest) orelse if (rest.len == buf.len) rest.len else break;
                    if (skip > 0) {
                        end += skip;
                        continue;
                    }
                }
                if (std.mem.startsWith(u8, prefix, rest)) break;
                if (std.mem.startsWith(u8, rest, prefix)) {
                    const title = rest[prefix.len..];
                    if (std.mem.findScalar(u8, title, 7)) |stop| {
                        try console.label(title[0..stop]);
                        end += prefix.len + stop + 1;
                        continue;
                    }
                    // Carry a split directory message into the next read.
                    if (title.len < 512 and std.mem.findAny(u8, title, "\r\n") == null) break;
                }
            }
            const width = std.unicode.utf8ByteSequenceLength(buf[end]) catch 1;
            if (width > n - end) break;
            const r = utf.decode(buf[end..n]).?;
            if (r.value == 8) {
                if (written > 0) written -= 1;
                while (written > 0 and buf[written] & 0xc0 == 0x80) written -= 1;
            } else if (r.value != 0 and r.value != '\r') {
                std.mem.copyForwards(u8, buf[written..][0..r.width], buf[end..][0..r.width]);
                written += r.width;
            }
            end += r.width;
        }
        if (written > 0) try console.display(buf[0..written]);
        n -= end;
        std.mem.copyForwards(u8, buf[0..n], buf[end..][0..n]);
    }
}
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, self: Str, user: Str, args: Args) !u8 {
    if (!pty.supported) return error.UnsupportedPlatform;
    var debug = false;
    var name: ?Str = null;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const flag = args[i][1..];
        i += 1;
        if (std.mem.eql(u8, flag, "-")) break;
        if (std.mem.eql(u8, flag, "d")) debug = true else if (flag[0] == 'n') {
            if (flag.len > 1) name = flag[1..] else {
                if (i == args.len) return error.Usage;
                name = args[i];
                i += 1;
            }
        } else return error.Usage;
    }
    var system: @import("environment.zig").Cache = .{};
    const label: Str = name orelse if (i < args.len) args[i] else system.sysname(env);
    if (std.mem.findAny(u8, label, "\n\r") != null) return error.BadName;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    const ns = try @import("namespace.zig").getns(io, temp, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    const address = try std.fmt.allocPrint(temp, "unix!{s}/acme", .{ns});
    var window: acme.Window = undefined;
    try window.connect(io, address, user, null);
    defer window.close(io);
    const cwd = try std.process.currentPathAlloc(io, temp);
    try window.ctl(try std.fmt.allocPrint(temp, "name {s}/-{s}\n", .{ cwd, label }));
    try window.write("tag", "Send ");
    var feed: acme.Window = undefined;
    try feed.connect(io, address, user, window.id);
    defer feed.close(io);
    var events = try acme.Events.open(&feed);
    // The record is a single rc command. Preserve argument boundaries and
    // never put a second ctl command into a line-oriented dump request.
    var record = Io.Writer.Allocating.init(temp);
    try record.writer.writeAll("win");
    for (args) |arg| {
        try record.writer.writeByte(' ');
        try @import("flags.zig").quote(&record.writer, arg);
    }
    if (std.mem.findAny(u8, record.written(), "\r\n") == null and std.mem.findAny(u8, cwd, "\r\n") == null) {
        try window.ctl(try std.fmt.allocPrint(temp, "dumpdir {s}/\ndump {s}\n", .{ cwd, record.written() }));
    }
    var vars = try env.clone(temp);
    try vars.put("winid", try std.fmt.allocPrint(temp, "{d}", .{window.id}));
    var session = try pty.Session.start(io, a, &vars, self, "win", args[i..], .{ .rows = 25, .cols = 80, .width = 0, .height = 0 });
    defer session.deinit();
    const Result = union(enum) { in: anyerror!void, out: anyerror!void };
    var results: [2]Result = undefined;
    var console = Console{ .io = io, .window = &window, .name = label, .typing = .{ .a = a } };
    defer console.typing.chars.deinit(a);
    defer console.echo.bytes.deinit(a);
    var tasks = Io.Select(Result).init(io, &results);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.in, input, .{ &events, &session, &console, debug });
    try tasks.concurrent(.out, output, .{ &console, &session });
    switch (try tasks.await()) {
        inline else => |result| try result,
    }
    return 0;
}
test "Acme win returns original click ranges for built-ins, empty tags and looks" {
    const t = std.testing;
    var records = Io.Reader.fixed("Mx28 28 3 0 \nMx28 32 0 4 Send\n" ++
        "Mx33 33 0 0 \nML1 1 2 0 \nML0 3 0 3 run\n" ++
        "MX0 0 2 0 \nMX0 3 0 3 run\n");
    var buf: [32]u8 = undefined;
    for ([_]Str{ "Mx28 28\n", "Mx33 33\n", "ML1 1\n" }) |expected| {
        const event = (try acme.Event.read(&records)).?;
        try t.expectEqualStrings(expected, acmeReply(&event, &buf).?);
    }
    const command = (try acme.Event.read(&records)).?;
    try t.expect(acmeReply(&command, &buf) == null);
    try t.expectEqualStrings("run", command.target().text.bytes());
}

test "Acme win forwards an edited UTF-8 line once and ignores generated output" {
    var events = Io.Reader.fixed("FI0 3 0 3 out\nKI3 4 0 1 a\nKI4 5 0 1 c\nKI4 5 0 1 β\nKD5 6 0 0 \nKI5 6 0 1 \n\n");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var in = Input{ .a = std.testing.allocator };
    defer in.chars.deinit(in.a);
    in.start = 3;
    while (try acme.Event.read(&events)) |event| try in.edit(event, event.original.text.bytes(), false, &out.writer);
    try std.testing.expectEqualStrings("aβ\n", out.written());
}

test "win raw input flushes pending runes without advancing over hidden text" {
    var events = Io.Reader.fixed("KI3 4 0 1 a\nKI4 5 0 1 β\nKI4 5 0 1 c\nKD2 4 0 0 \n");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var in = Input{ .a = std.testing.allocator, .start = 3 };
    defer in.chars.deinit(in.a);
    const first = (try acme.Event.read(&events)).?;
    try in.edit(first, "a", false, &out.writer);
    while (try acme.Event.read(&events)) |event| try in.edit(event, event.original.text.bytes(), true, &out.writer);
    try std.testing.expectEqualStrings("aβc\x08\x08", out.written());
    try std.testing.expectEqual(2, in.start);
    try std.testing.expectEqual(0, in.chars.items.len);
}

test "Acme win appends its own name to directory labels only when needed" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("name work/-host\n", labelCommand(&buf, "work/-host", "test").?);
    try std.testing.expectEqualStrings("name work/-test\n", labelCommand(&buf, "work/", "test").?);
    try std.testing.expectEqualStrings("name /tmp/-test\n", labelCommand(&buf, "/tmp", "test").?);
    try std.testing.expect(labelCommand(&buf, "*9term-hold+", "test") == null);
    try std.testing.expect(labelCommand(&buf, "a\nb", "test") == null);
}

test "win only recognizes a prompt ending in a colon" {
    try std.testing.expect(noEchoPrompt("Password:  "));
    try std.testing.expect(noEchoPrompt("Enter passphrase: "));
    try std.testing.expect(!noEchoPrompt("Password changed\n"));
    try std.testing.expect(!noEchoPrompt("Ready: "));
}

test "win drops CRLF and erase feedback and replaces progress lines" {
    var buf = "old\rnew\nsecond\rreplace\r\nprev\x08!\nabc\x08 \x08D\r\r\n".*;
    const n = transcript(&buf);
    try std.testing.expectEqualStrings("old\nnew\nreplace\nprev!\nabcD\n\n", buf[0..n]);
}
