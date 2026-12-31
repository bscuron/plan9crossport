const std = @import("std");
const Io = std.Io;
const quote = @import("flags.zig").quote;

fn number(r: *Io.Reader) !u32 {
    var n: u32 = 0;
    while (true) {
        const b = r.takeByte() catch return error.Number;
        if (b == ' ') return n;
        if (!std.ascii.isDigit(b)) return error.Number;
        n = n *% 10 +% (b - '0');
    }
}
const Text = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,
    pub fn bytes(t: *const Text) []const u8 {
        return std.mem.sliceTo(t.buf[0..t.len], 0);
    }
};
const Record = struct {
    origin: u8,
    op: u8,
    q0: u32,
    q1: u32,
    flag: u32,
    nr: u32,
    text: Text = .{},
    fn read(r: *Io.Reader) !?Record {
        const origin = r.takeByte() catch |err| if (err == error.EndOfStream) return null else return err;
        var e = Record{ .origin = origin, .op = r.takeByte() catch return error.Number, .q0 = try number(r), .q1 = try number(r), .flag = try number(r), .nr = try number(r) };
        if (e.nr >= 256) return error.TooLong;
        for (0..e.nr) |_| {
            const ch = try r.takeByte();
            const n = @import("utf.zig").required(ch);
            const dest = e.text.buf[e.text.len..][0..n];
            dest[0] = ch;
            try r.readSliceAll(dest[1..]);
            e.text.len += n;
        }
        if ((r.takeByte() catch return error.Newline) != '\n') return error.Newline;
        return e;
    }
};

pub const Event = struct {
    original: Record,
    expanded: Record,
    arg: Text = .{},
    loc: Text = .{},
    pub fn read(r: *Io.Reader) !?Event {
        const raw = try Record.read(r) orelse return null;
        var e = Event{ .original = raw, .expanded = raw };
        if (raw.flag & 2 != 0) e.expanded = try Record.read(r) orelse return null;
        if (raw.flag & 8 != 0) {
            e.arg = (try Record.read(r) orelse return null).text;
            e.loc = (try Record.read(r) orelse return null).text;
        }
        return e;
    }
    pub fn reply(e: *const Event, w: *Io.Writer) !void {
        const b = if (e.original.q0 == e.original.q1) e.expanded else e.original;
        try w.print("{c}{c}{d} {d} \n", .{ b.origin, b.op, b.q0, b.q1 });
    }
    pub fn print(e: *const Event, w: *Io.Writer) !void {
        const a = &e.original;
        const b = &e.expanded;
        try w.print("event {c} {c} {d} {d} {d} {d} {d} {d} ", .{ a.origin, a.op, a.q0, a.q1, b.q0, b.q1, a.flag, b.nr });
        try quote(w, b.text.bytes());
        try w.writeByte(' ');
        try quote(w, e.arg.bytes());
        try w.writeByte(' ');
        try quote(w, e.loc.bytes());
        try w.writeByte('\n');
    }
};
pub fn run(io: Io, w: *Io.Writer) !u8 {
    var buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    while (true) {
        const e = Event.read(&input.interface) catch |err| {
            const reason: []const u8 = switch (err) {
                error.Number => "bad number syntax",
                error.TooLong => "event string too long",
                error.Newline => "expected newline",
                else => "eof",
            };
            std.debug.print("<prog>: {s}\n", .{reason});
            return 1;
        } orelse break;
        try e.print(w);
        try w.flush();
    }
    return 0;
}
test "expanded event reply" {
    var r = Io.Reader.fixed("MX1 1 2 0 \nMX0 2 0 2 λx\n");
    const e = (try Event.read(&r)).?;
    var w = Io.Writer.Allocating.init(std.testing.allocator);
    defer w.deinit();
    try e.reply(&w.writer);
    try std.testing.expectEqualStrings("MX0 2 \n", w.written());
}
