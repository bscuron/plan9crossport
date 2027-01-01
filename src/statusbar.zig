const std = @import("std");
const Io = std.Io;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Font = @import("font.zig").Font;
const Window = @import("window.zig").Window;
const Size = @import("imageview.zig").Size;
const Str = []const u8;

const Progress = struct {
    n: i64 = 0,
    total: i64 = 0,

    fn parse(p: *Progress, line: []u8) bool {
        var fields: [2]Str = undefined;
        if (@import("fields.zig").tokenize(std.mem.sliceTo(line, 0), &fields) != 2) return false;
        p.n = @import("strtol.zig").atol(fields[0]);
        p.total = @import("strtol.zig").atol(fields[1]);
        return p.valid();
    }
    fn valid(p: Progress) bool {
        return p.n >= 0 and p.n <= p.total and p.total > 0;
    }
    fn scale(p: Progress, width: i32) i32 {
        return @truncate(@divTrunc(p.n *% width, p.total));
    }
};

const Text = struct {
    last: [67]u8 = undefined,
    len: usize = 0,

    fn update(t: *Text, p: Progress, out: *Io.Writer) !void {
        var buf: [67]u8 = undefined;
        buf[0] = '|';
        // The closing delimiter overwrites the last of 60 columns in statusbar.c.
        const filled: usize = @intCast(std.math.clamp(p.scale(60), 0, 59));
        @memset(buf[1..][0..filled], '#');
        @memset(buf[1 + filled .. 60], '-');
        var digits: [4]u8 = undefined;
        const percent = try std.fmt.bufPrint(&digits, "{d}", .{p.scale(100)});
        _ = try std.fmt.bufPrint(buf[60..], "| {s:>3}% ", .{percent});
        const same = std.mem.indexOfDiff(u8, t.last[0..t.len], &buf) orelse return;
        try out.splatByteAll(8, t.len - same);
        try out.writeAll(buf[same..]);
        try out.flush();
        t.last = buf;
        t.len = buf.len;
    }
};

const light = mem.composite(0xaaffaaff, 0xffffffff, 0x3f, .SoverD);
const dark = 0x448844ff;

fn fill(im: mem.Image, rect: d.Rectangle, rgba: u32) void {
    var r = rect;
    if (!d.rectclip(&r, im.r)) return;
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) im.put(d.Pt(x, y), rgba >> 8);
    }
}

fn label(im: mem.Image, font: *Font, x: i32, s: Str) !void {
    var at = d.Pt(x, 4);
    var rest = s;
    while (@import("utf.zig").decode(rest)) |r| {
        rest = rest[r.width..];
        const glyph = try font.glyph(r.value) orelse continue;
        glyph.render(im, at, im.r, 0xff);
        at.x += glyph.advance;
    }
}

const Display = struct {
    win: Window,
    im: mem.Image,
    font: Font,
    title: Str,
    bar: d.Rectangle = undefined,
    last: i32 = 0,
    percent: i32 = -1,

    fn reset(v: *Display, p: Progress) !void {
        v.im.fill(light);
        try label(v.im, &v.font, 4, v.title);
        v.bar = d.insetrect(v.im.r, 4);
        v.bar.min.y = 8 + v.font.height;
        fill(v.im, d.insetrect(v.bar, -2), dark);
        fill(v.im, v.bar, light);
        v.last = 0;
        v.percent = -1;
        if (p.valid()) try v.update(p) else try v.win.present(v.im);
    }
    fn update(v: *Display, p: Progress) !void {
        const width = d.Dx(v.bar);
        const pos = p.scale(width);
        const percent = p.scale(100);
        if (percent == v.percent and pos == v.last) return;
        if (percent != v.percent) {
            var buf: [16]u8 = undefined;
            const s = try std.fmt.bufPrint(&buf, "{d}%", .{percent});
            const x = width - 30;
            fill(v.im, d.Rect(x, 4, x + try v.font.stringWidth(s), 4 + v.font.height), light);
            try label(v.im, &v.font, x, s);
            v.percent = percent;
        }
        fill(v.im, d.Rect(v.bar.min.x + v.last, v.bar.min.y, v.bar.min.x + pos, v.bar.max.y), dark);
        v.last = pos;
        try v.win.present(v.im);
    }

    fn event(v: *Display, p: Progress, nokill: bool) !bool {
        switch (try v.win.event()) {
            .close => return false,
            .expose => try v.win.present(v.im),
            .key => |k| if (!nokill and (k == 127 or k == 3 or k == 'q')) return false,
            .ignored => if (v.win.takeResize()) |s| {
                const next = try mem.Image.init(v.im.a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                v.im.deinit();
                v.im = next;
                try v.reset(p);
            },
            else => {},
        }
        return true;
    }
};

fn usage() u8 {
    std.debug.print("usage: statusbar [-kt] [-W winsize] 'title'\n", .{});
    return 1;
}

pub fn run(io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, name: Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var text = false;
    var nokill = false;
    var size: Str = "300x40@100,100";
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flags, "--")) break;
        for (flags[1..], 2..) |c, i| switch (c) {
            't' => text = true,
            'k' => nokill = true,
            'W' => {
                if (i < flags.len) size = flags[i..] else {
                    if (args.len == 0) return usage();
                    size = args[0];
                    args = args[1..];
                }
                break;
            },
            else => return usage(),
        };
    }
    if (args.len != 1) return usage();
    var p = Progress{};
    var v: Display = .{ .title = args[0], .win = undefined, .im = undefined, .font = undefined };
    var t = Text{};
    var dims: Size = undefined;
    if (!text) {
        dims = try @import("window.zig").openSized(&v.win, io, a, env, name, "bar", size) orelse {
            std.debug.print("{s}: initdraw: muxrpc: unexpected eof\n", .{name});
            return 1;
        };
    }
    defer if (!text) v.win.close();
    if (!text) v.im = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer if (!text) v.im.deinit();
    if (!text) v.font = try Font.open(io, a, "*default*");
    defer if (!text) v.font.deinit();
    if (!text) try v.reset(p);
    // Keep servicing window events during updateproc's initial one-second delay.
    const start = Io.Timestamp.now(io, .awake).toMilliseconds();
    if (text) try Io.sleep(io, .fromSeconds(1), .awake) else while (true) {
        const elapsed = Io.Timestamp.now(io, .awake).toMilliseconds() - start;
        if (elapsed >= 1000 or !try v.win.waitEvent(@intCast(1000 - elapsed))) break;
        if (!try v.event(p, nokill)) return 1;
    }
    var buf: [8192]u8 = undefined;
    var used: usize = 0;
    while (used < buf.len) {
        if (!text and try v.win.ready(false)) {
            if (!try v.event(p, nokill)) return 1;
            continue;
        }
        const n = Io.File.stdin().readStreaming(io, &.{buf[used..]}) catch break;
        if (n == 0) break;
        used += n;
        var first: usize = 0;
        while (std.mem.findScalarPos(u8, buf[0..used], first, '\n')) |end| {
            if (p.parse(buf[first..end])) {
                if (text) try t.update(p, out) else try v.update(p);
            }
            first = end + 1;
        }
        used -= first;
        std.mem.copyForwards(u8, buf[0..used], buf[first..][0..used]);
    }
    // libthread maps the nonempty "success" status to exit code 1.
    return 1;
}

test "statusbar writes only the changed suffix and skips invalid ratios" {
    var progress = Progress{};
    var state = Text{};
    var output = Io.Writer.Allocating.init(std.testing.allocator);
    defer output.deinit();
    var invalid = "5 4".*;
    try std.testing.expect(!progress.parse(&invalid));
    var half = "'010' 0x10 extra".*;
    try std.testing.expect(progress.parse(&half));
    try state.update(progress, &output.writer);
    try state.update(progress, &output.writer);
    try std.testing.expectEqualStrings("|" ++ "##############################" ++ "-----------------------------" ++ "|  50% ", output.written());
    progress.n = 16;
    try state.update(progress, &output.writer);
    for (output.written()[67..103]) |byte| try std.testing.expectEqual(8, byte);
    try std.testing.expectEqualStrings("#############################" ++ "| 100% ", output.written()[103..]);
}
