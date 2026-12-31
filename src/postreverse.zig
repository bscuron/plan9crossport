// Group physical sheets before reversing, keeping individual forms in order.
// Global resources are lifted from the selected and unselected logical pages.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const selected = @import("tr2post.zig").selected;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(s: Str, part: Str) bool {
    return std.mem.startsWith(u8, s, part);
}
pub const Options = struct { forms: usize = 1, pages: Str = "", forward: bool = false, ignore_version: bool = false };
fn next(data: Str, pos: *usize) Str {
    const start = pos.*;
    pos.* = if (std.mem.findScalar(u8, data[start..], '\n')) |i| start + i + 1 else data.len;
    return std.mem.trimEnd(u8, data[start..pos.*], "\r\n");
}
fn formsCount(s: Str) !usize {
    const n = try std.fmt.parseInt(usize, std.mem.trim(u8, s, " \t"), 10);
    if (n == 0 or n > 65536) return error.InvalidFormCount;
    return n;
}
pub fn reverse(a: Alloc, data: Str, opt: Options, out: *Io.Writer) !void {
    var pages: std.ArrayList(Str) = .empty;
    defer pages.deinit(a);
    var pos: usize = 0;
    var marker: ?usize = null;
    var version: f64 = 3.3;
    var forms = opt.forms;
    while (pos < data.len) {
        const start = pos;
        const line = next(data, &pos);
        if (starts(line, "%%Version:")) version = std.fmt.parseFloat(f64, std.mem.trim(u8, line["%%Version:".len..], " \t")) catch version;
        if (starts(line, "%%FormsPerPage:")) forms = try formsCount(line["%%FormsPerPage:".len..]);
        if (eq(line, "%%EndProlog") or eq(line, "%%EndSetup")) marker = start;
        if (starts(line, "%%Page:") or eq(line, "%%Trailer")) break;
    }
    const cut = marker orelse return out.writeAll(data);
    try out.writeAll(data[0..cut]);
    pos = cut;
    _ = next(data, &pos);
    const after = pos;
    var prefix = after;
    var page: ?usize = null;
    var ordinal: usize = 0;
    var trailer = data.len;
    while (pos < data.len) {
        const start = pos;
        const line = next(data, &pos);
        if (eq(line, "%%BeginGlobal")) {
            const first = pos;
            while (pos < data.len) {
                const stop = pos;
                if (eq(next(data, &pos), "%%EndGlobal")) {
                    try out.writeAll(data[first..stop]);
                    break;
                }
            }
            continue;
        }
        const begin = starts(line, "%%Page:");
        const end = starts(line, "%%EndPage:");
        const tail = eq(line, "%%Trailer");
        if (begin or end or tail) {
            if (page) |p| {
                ordinal += 1;
                if (selected(opt.pages, ordinal)) try pages.append(a, data[p..if (end) pos else start]);
                page = null;
            }
            if (begin) {
                if (ordinal == 0) prefix = start;
                page = start;
            }
            if (tail) {
                trailer = start;
                break;
            }
        }
    }
    if (page) |p| if (selected(opt.pages, ordinal + 1)) {
        try pages.append(a, data[p..]);
    };
    if (ordinal == 0 and page == null) prefix = trailer;
    try out.writeAll(data[cut..after]);
    try copy(data[after..prefix], out);
    const groups = (pages.items.len + forms - 1) / forms;
    for (0..groups) |i| {
        const start = (if (opt.forward) i else groups - i - 1) * forms;
        for (0..forms) |j| {
            if (start + j < pages.items.len) try copy(pages.items[start + j], out) else if (!opt.forward) {
                try out.writeAll("%%Page: 0 0\n");
                try out.writeAll(if (opt.ignore_version or version > 3.1) "/saveobj save def\nshowpage\nsaveobj restore\n" else "save showpage restore\n");
                try out.writeAll("%%EndPage: 0 0\n");
            }
        }
    }
    try out.writeAll(data[trailer..]);
}
fn copy(data: Str, out: *Io.Writer) !void {
    var pos: usize = 0;
    var global = false;
    while (pos < data.len) {
        const start = pos;
        const line = next(data, &pos);
        if (eq(line, "%%BeginGlobal")) global = true else if (eq(line, "%%EndGlobal")) global = false else if (!global) try out.writeAll(data[start..pos]);
    }
}
pub fn run(io: Io, a: Alloc, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var opt: Options = .{};
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const flags = args[i][1..];
        i += 1;
        if (eq(flags, "-")) break;
        for (flags, 0..) |c, j| switch (c) {
            'r' => opt.forward = true,
            'v' => opt.ignore_version = true,
            'D', 'I' => {},
            'n', 'o', 'T' => {
                const value: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                    if (i == args.len) return error.Usage;
                    i += 1;
                    break :blk args[i - 1];
                };
                if (c == 'n') opt.forms = try formsCount(value);
                if (c == 'o') opt.pages = value;
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len > i + 1) return error.Usage;
    const file = if (i == args.len) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[i], .{});
    defer if (i < args.len) file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    const data = try reader.interface.allocRemaining(a, .unlimited);
    defer a.free(data);
    try reverse(a, data, opt, out);
    return 0;
}
test "reverse whole sheets and move global definitions into the setup" {
    const t = std.testing;
    var output = Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const header = "%!PS\n%%Version: 3.1\n%%EndProlog\n%%BeginSetup\n%%FormsPerPage: 2\n";
    const input = header ++ "%%EndSetup\n%%Page: a 1\na\n%%Page: b 2\n%%BeginGlobal\n/resource def\n%%EndGlobal\nb\n%%Page: c 3\nc\n%%Trailer\n";
    try reverse(t.allocator, input, .{}, &output.writer);
    try t.expectEqualStrings(header ++ "/resource def\n%%EndSetup\n%%Page: c 3\nc\n%%Page: 0 0\nsave showpage restore\n%%EndPage: 0 0\n%%Page: a 1\na\n%%Page: b 2\nb\n%%Trailer\n", output.written());
}
