const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const utf = @import("utf.zig");

const Entry = struct { word: Str, width: usize };

const Columns = struct {
    a: Alloc,
    out: *Io.Writer,
    width: usize = 80,
    colon: bool = false,
    words: std.ArrayList(Entry) = .empty,

    fn flush(c: *Columns) !void {
        const items = c.words.items;
        if (items.len == 0) return;
        var stride: usize = 1;
        for (items) |item| stride = @max(stride, item.width + 1);
        const count = @max(c.width / stride, 1);
        const rows = (items.len + count - 1) / count;
        for (0..rows) |i| {
            var j = i;
            while (j < items.len) : (j += rows) {
                try c.out.writeAll(items[j].word);
                if (j + rows < items.len) try c.out.splatByteAll(' ', stride - items[j].width);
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
                    } else try c.words.append(c.a, .{ .word = text, .width = width });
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
fn terminalWidth(io: Io) usize {
    const windows = @import("builtin").os.tag == .windows;
    const tty = Io.Dir.cwd().openFile(io, if (windows) "CONOUT$" else "/dev/tty", .{ .mode = if (windows) .read_write else .write_only }) catch null;
    defer if (tty) |file| file.close(io);
    const file = tty orelse Io.File.stdout();
    if (windows) {
        var info = std.os.windows.CONSOLE.USER_IO.GET_SCREEN_BUFFER_INFO;
        const status = info.operate(io, file) catch return 80;
        return if (status == .SUCCESS and info.Data.dwWindowSize.X > 0) @intCast(info.Data.dwWindowSize.X) else 80;
    }
    var size = std.mem.zeroes(std.posix.winsize);
    const result = io.operate(.{ .device_io_control = .{ .file = file, .code = std.posix.T.IOCGWINSZ, .arg = &size } }) catch return 80;
    return if (result.device_io_control >= 0) size.col else 80;
}

pub fn run(io: Io, alloc: Alloc, env: *const std.process.Environ.Map, list: bool, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var c = Columns{ .a = a, .out = out };
    if (list) {
        if (env.get("winid") == null) c.width = terminalWidth(io);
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
        if (!explicit and env.get("winid") == null) c.width = terminalWidth(io);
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
