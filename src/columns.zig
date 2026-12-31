const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const utf = @import("utf.zig");

const Font = @import("font.zig").Font;
const Env = std.process.Environ.Map;
const Entry = struct { word: Str, width: usize };

const Columns = struct {
    a: Alloc,
    out: *Io.Writer,
    width: usize = 80,
    colon: bool = false,
    words: std.ArrayList(Entry) = .empty,

    font: ?Font = null,
    minimum: usize = 1,
    tab: usize = 1,

    fn setFont(c: *Columns, io: Io, env: *const Env, path: Str, pixels: usize, tab: ?usize) !void {
        var face = try Font.openAt(io, c.a, env.get("PLAN9") orelse ".", path);
        errdefer face.deinit();
        const minimum: usize = @intCast(try face.runeWidth('0'));
        if (minimum == 0) return error.BadFont;
        const stops = std.fmt.parseInt(u16, env.get("tabstop") orelse "4", 10) catch 4;
        c.font = face;
        c.width = pixels;
        c.minimum = minimum;
        c.tab = tab orelse @max(1, stops) * minimum;
    }

    fn measure(c: *Columns, io: Io, env: *const Env) !void {
        if (env.get("winid")) |id| {
            const win = try std.fmt.parseInt(u32, id, 10);
            if (win == 0) return;
            const user = env.get("USER") orelse env.get("USERNAME") orelse "none";
            const ns = try @import("namespace.zig").getns(io, c.a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
            var session: @import("client.zig").Session = undefined;
            try session.connect(io, try std.fmt.allocPrint(c.a, "unix!{s}/acme", .{ns}), user, "", false);
            defer session.close(io);
            const client = &session.client;
            try client.walk(try std.fmt.allocPrint(c.a, "{d}/ctl", .{win}));
            try client.open(0);
            var fields = std.mem.tokenizeAny(u8, try client.read(0), " \t\n");
            for (0..5) |_| _ = fields.next() orelse return;
            const width = try std.fmt.parseInt(u32, fields.next() orelse return, 10);
            var rest = std.mem.trimStart(u8, fields.rest(), " \t\n");
            // Acme quotes font names containing spaces with Plan 9 %q.
            const path = if (std.mem.startsWith(u8, rest, "'")) blk: {
                var name: std.ArrayList(u8) = .empty;
                while (true) {
                    const parts = std.mem.cutScalar(u8, rest[1..], '\'') orelse return;
                    try name.appendSlice(c.a, parts[0]);
                    rest = parts[1];
                    if (!std.mem.startsWith(u8, rest, "'")) break;
                    try name.append(c.a, '\'');
                }
                break :blk name.items;
            } else blk: {
                const name = fields.next() orelse return;
                rest = fields.rest();
                break :blk name;
            };
            var tail = std.mem.tokenizeAny(u8, rest, " \t\n");
            const tab = if (tail.next()) |v| try std.fmt.parseInt(u32, v, 10) else 0;
            if (tab == 0) return;
            return c.setFont(io, env, path, width, tab);
        }
        const size = terminalSize(io);
        c.width = size.cols;
        if (size.pixels == 0 or !std.mem.eql(u8, env.get("termprog") orelse "", "9term")) return;
        const font = env.get("font") orelse return;
        if (size.hidpi) {
            if (std.mem.cutScalar(u8, font, ',')) |names| {
                if (c.setFont(io, env, names[1], size.pixels, null)) |_| return else |_| {}
            }
        }
        try c.setFont(io, env, font, if (size.hidpi) size.pixels / 2 else size.pixels, null);
    }

    fn flush(c: *Columns) !void {
        const items = c.words.items;
        if (items.len == 0) return;
        var stride: usize = 1;
        for (items) |item| stride = @max(stride, item.width + c.minimum);
        stride = std.mem.alignForwardAnyAlign(usize, stride, c.tab);
        const count = @max(c.width / stride, 1);
        const rows = (items.len + count - 1) / count;
        for (0..rows) |i| {
            var j = i;
            while (j < items.len) : (j += rows) {
                try c.out.writeAll(items[j].word);
                if (j + rows < items.len) {
                    const padding = stride - items[j].width;
                    if (c.font != null) try c.out.splatByteAll('\t', (padding + c.tab - 1) / c.tab) else try c.out.splatByteAll(' ', padding);
                }
            }
            try c.out.writeByte('\n');
        }
        c.words.clearRetainingCapacity();
    }

    fn add(c: *Columns, reader: *Io.Reader) !void {
        var line = Io.Writer.Allocating.init(c.a);
        var width: usize = 0;
        while (try utf.read(reader)) |r| {
            switch (r.value) {
                '\n' => {
                    const text = line.written();
                    if (c.colon and std.mem.endsWith(u8, text, ":")) {
                        if (c.words.items.len != 0) {
                            try c.flush();
                            try c.out.writeByte('\n');
                        }
                        try c.out.print("{s}\n", .{text});
                    } else try c.words.append(c.a, .{ .word = text, .width = if (c.font) |*face| @intCast(try face.stringWidth(text)) else width });
                    line = Io.Writer.Allocating.init(c.a);
                    width = 0;
                },
                '\t' => {
                    const n = 4 - width % 4;
                    try line.writer.splatByteAll(' ', n);
                    width += n;
                },
                else => {
                    try utf.write(&line.writer, r.value);
                    width += 1;
                },
            }
        }
    }
};

// As in mc, consult the controlling terminal first even for redirected
// output. This also keeps the ls | mc wrapper on the same column grid.
const Size = struct { cols: usize = 80, pixels: usize = 0, hidpi: bool = false };
fn terminalSize(io: Io) Size {
    const windows = @import("builtin").os.tag == .windows;
    const tty = Io.Dir.cwd().openFile(io, if (windows) "CONOUT$" else "/dev/tty", .{ .mode = if (windows) .read_write else .write_only }) catch null;
    defer if (tty) |file| file.close(io);
    const file = tty orelse Io.File.stdout();
    if (windows) {
        var info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
        const status = info.operate(io, file) catch return .{};
        return .{ .cols = if (status == .SUCCESS and info.Data.dwWindowSize.X > 0) @intCast(info.Data.dwWindowSize.X) else 80 };
    }
    var size = std.mem.zeroes(std.posix.winsize);
    const result = io.operate(.{ .device_io_control = .{ .file = file, .code = std.posix.T.IOCGWINSZ, .arg = &size } }) catch return .{};
    if (result.device_io_control < 0) return .{};
    return .{ .cols = size.col, .pixels = size.xpixel, .hidpi = size.ypixel & 1 != 0 };
}

pub fn run(io: Io, alloc: Alloc, env: *const std.process.Environ.Map, list: bool, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Columns{ .a = a, .out = out };
    defer if (c.font) |*face| face.deinit();
    if (list) {
        c.measure(io, env) catch {};
        const args = try a.alloc([:0]const u8, argv.len + 1);
        args[0] = "-p";
        @memcpy(args[1..], argv);
        var text = Io.Writer.Allocating.init(a);
        _ = try @import("ls.zig").run(io, alloc, env.get("timezone"), args, &text.writer);
        var r = Io.Reader.fixed(text.written());
        try c.add(&r);
    } else {
        var args = argv;
        var explicit = false;
        while (args.len != 0 and args[0][0] == '-') : (args = args[1..]) {
            switch (args[0][1]) {
                0 => c.colon = true,
                't' => {},
                else => {
                    explicit = true;
                    c.width = @import("filesystem.zig").number(args[0][1..], 10);
                    if (c.width < 2) c.width = 80;
                },
            }
        }
        if (!explicit) c.measure(io, env) catch {};
        for (0..@max(1, args.len)) |i| {
            const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[i], .{}) catch |err| {
                std.debug.print("mc: can't open {s} ({s})\n", .{ args[i], @import("metadata.zig").errorText(err) });
                continue;
            };
            defer if (args.len > 0) file.close(io);
            var buf: [8192]u8 = undefined;
            var r = file.readerStreaming(io, &buf);
            try c.add(&r.interface);
        }
    }
    try c.flush();
    return 0;
}

test "column width counts runes, fills down and ignores incomplete lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = Columns{ .a = arena.allocator(), .out = &out, .width = 4 };
    var input = Io.Reader.fixed("a\nb\n日\nd\nx");
    try c.add(&input);
    try c.flush();
    try std.testing.expectEqualStrings("a 日\nb d\n", out.buffered());
}

pub fn arrange(a: Alloc, data: Str, out: *Io.Writer) !void {
    var c = Columns{ .a = a, .out = out };
    var r = Io.Reader.fixed(data);
    try c.add(&r);
    try c.flush();
}
