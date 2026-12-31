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
const Input = struct {
    a: Alloc,
    chars: std.ArrayList(u21) = .empty,
    start: usize = 0,
    fn edit(in: *Input, event: acme.Event, session: anytype) !void {
        const e = event.original;
        if (e.origin != 'K' and e.origin != 'M') return;
        if (e.op == 'D') {
            const first = @min(in.chars.items.len, e.q0 -| in.start);
            const last = @min(in.chars.items.len, e.q1 -| in.start);
            if (last > first) in.chars.replaceRangeAssumeCapacity(first, last - first, &.{});
            in.start -|= @min(e.q1, in.start) -| e.q0;
            return;
        }
        if (e.op != 'I') return;
        if (in.chars.items.len == 0) in.start = e.q0;
        if (e.q0 < in.start) {
            in.start += e.q1 -| e.q0;
            return;
        }
        const index = e.q0 - in.start;
        if (index > in.chars.items.len) return;
        var bytes = e.text.bytes();
        var pos: usize = index;
        while (utf.decode(bytes)) |r| {
            bytes = bytes[r.width..];
            if (r.value == 127) {
                in.chars.clearRetainingCapacity();
                return session.send("\x03");
            }
            try in.chars.insert(in.a, pos, r.value);
            pos += 1;
        }
        var n: usize = 0;
        for (in.chars.items, 0..) |r, i| if (r == '\n' or r == 4) {
            n = i + 1;
        };
        if (n == 0) return;
        var out = Io.Writer.Allocating.init(in.a);
        defer out.deinit();
        for (in.chars.items[0..n]) |r| try utf.write(&out.writer, r);
        try session.send(out.written());
        in.start += n;
        in.chars.replaceRangeAssumeCapacity(0, n, &.{});
    }
};
fn input(events: *acme.Events, session: *pty.Session, a: Alloc, debug: bool) anyerror!void {
    var in = Input{ .a = a };
    defer in.chars.deinit(a);
    while (try events.next()) |event| {
        const e = event.original;
        if (debug) std.debug.print("win: {c}{c} {d} {d}\n", .{ e.origin, e.op, e.q0, e.q1 });
        if (e.origin != 'K' and e.origin != 'M') continue;
        switch (e.op) {
            'I', 'D' => try in.edit(event, session),
            'x', 'X', 'L', 'l', 'R', 'r' => {
                const command = if (e.q0 == e.q1) event.expanded.text.bytes() else e.text.bytes();
                if (e.flag & 1 != 0 or (e.op != 'x' and e.op != 'X')) {
                    var buf: [128]u8 = undefined;
                    var out = Io.Writer.fixed(&buf);
                    try event.reply(&out);
                    try events.write(out.buffered());
                    continue;
                }
                if (command.len == 0) continue;
                try session.send(command);
                if (event.arg.bytes().len != 0) {
                    try session.send(" ");
                    try session.send(event.arg.bytes());
                }
                if (!std.mem.endsWith(u8, command, "\n")) try session.send("\n");
            },
            else => {},
        }
    }
}
fn output(window: *acme.Window, session: *pty.Session) anyerror!void {
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (true) {
        const count = try session.read(buf[n..]);
        if (count == 0) return;
        n += count;
        var end: usize = 0;
        var written: usize = 0;
        while (end < n) {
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
        if (written > 0) {
            try window.write("body", buf[0..written]);
            try window.ctl("clean\nshow\n");
        }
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
    const label: Str = name orelse if (i < args.len) args[i] else env.get("sysname") orelse "gnot";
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
    var vars = try env.clone(temp);
    try vars.put("winid", try std.fmt.allocPrint(temp, "{d}", .{window.id}));
    var session = try pty.Session.start(io, a, &vars, self, "win", args[i..], .{ .rows = 25, .cols = 80, .width = 0, .height = 0 });
    defer session.deinit();
    const Result = union(enum) { in: anyerror!void, out: anyerror!void };
    var results: [2]Result = undefined;
    var tasks = Io.Select(Result).init(io, &results);
    defer tasks.cancelDiscard();
    try tasks.concurrent(.in, input, .{ &events, &session, a, debug });
    try tasks.concurrent(.out, output, .{ &window, &session });
    switch (try tasks.await()) {
        inline else => |result| try result,
    }
    return 0;
}
test "Acme win forwards an edited UTF-8 line once and ignores generated output" {
    var events = Io.Reader.fixed("FI0 3 0 3 out\nKI3 4 0 1 a\nKI4 5 0 1 c\nKI4 5 0 1 β\nKD5 6 0 0 \nKI5 6 0 1 \n\n");
    const Fake = struct {
        w: *Io.Writer,
        fn send(s: @This(), data: Str) !void {
            try s.w.writeAll(data);
        }
    };
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    var in = Input{ .a = std.testing.allocator };
    defer in.chars.deinit(in.a);
    while (try acme.Event.read(&events)) |event| try in.edit(event, Fake{ .w = &out.writer });
    try std.testing.expectEqualStrings("aβ\n", out.written());
}
