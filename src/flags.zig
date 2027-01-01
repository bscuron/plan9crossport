const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Command = @import("command.zig").Command;
const utf = @import("utf.zig");

fn usage(out: *Io.Writer, path: Str, flags: Str, operands: Str) !void {
    const name = if (std.mem.cutScalarLast(u8, path, '/')) |parts| parts[1] else path;
    try out.print("usage: {f}", .{utf.fmtString(name)});
    var grouped = false;
    var rest = flags;
    // usage.c reads the option rune before looking for a comma.
    while (utf.decode(rest)) |key| {
        rest = rest[key.width..];
        if (rest.len == 0 or rest[0] == ',') {
            if (!grouped) try out.writeAll(" [-");
            grouped = true;
            try utf.write(out, key.value);
            if (rest.len != 0) rest = rest[1..];
        } else {
            if (grouped) try out.writeByte(']');
            grouped = false;
            const params = std.mem.sliceTo(rest, ',');
            try out.writeAll(" [-");
            try utf.write(out, key.value);
            try out.print(" {f}]", .{utf.fmtString(std.mem.trimStart(u8, params, " "))});
            rest = rest[@min(params.len + 1, rest.len)..];
        }
    }
    if (grouped) try out.writeByte(']');
    try out.print(" {f}\n", .{utf.fmtString(operands)});
}

pub fn quote(out: *Io.Writer, word: Str) !void {
    for (word) |c| {
        if (c <= ' ' or c >= 128 or std.mem.findScalar(u8, "`^#*[]=|\\?${}()'<>&;", c) != null) break;
    } else if (word.len != 0) return out.writeAll(word);
    try out.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try out.writeByte(c);
        try out.writeByte(c);
    }
    try out.writeByte('\'');
}

// %q decides whether to quote before dropping incomplete final runes.
// Other rc callers use quote directly to preserve file name bytes.
fn quoteArg(out: *Io.Writer, word: Str) !void {
    if (std.unicode.utf8ValidateSlice(word)) return quote(out, word);
    var input = Io.Reader.fixed(word);
    try out.writeByte('\'');
    while (try utf.read(&input)) |r| {
        if (r.value == '\'') try out.writeByte('\'');
        try utf.write(out, r.value);
    }
    try out.writeByte('\'');
}

fn nextSpec(s: Str) ?Str {
    return if (std.mem.cutScalar(u8, s, ',')) |parts| parts[1] else null;
}

fn countArgs(flags: Str, key: u21) ?usize {
    var specs: ?Str = flags;
    while (specs) |spec| : (specs = nextSpec(spec)) {
        const r = utf.decode(spec) orelse break;
        if (r.value != key) continue;
        const width = utf.runelen(key);
        if (width > spec.len) return null;
        const params = std.mem.sliceTo(spec[width..], ',');
        if (params.len == 0) return 0;
        // countargs counts a trailing run of spaces as another operand.
        var n: usize = 1;
        var space = true;
        for (params) |c| {
            if (c == ' ' and !space) n += 1;
            space = c == ' ';
        }
        return n;
    }
    return null;
}

fn parse(out: *Io.Writer, flags: Str, argv: Args) !bool {
    var specs: ?Str = flags;
    while (specs) |spec| : (specs = nextSpec(spec)) {
        const first = if (utf.decode(spec)) |r| spec[0..r.width] else "";
        try out.print("flag{f}=()\n", .{utf.fmtString(first)});
    }
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        var rest: Str = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, rest, "-")) break;
        while (utf.decode(rest)) |key| {
            rest = rest[key.width..];
            const count = countArgs(flags, key.value) orelse return false;
            try out.writeAll("flag");
            try utf.write(out, key.value);
            if (count == 0) {
                try out.writeAll("=1\n");
                continue;
            }
            try out.writeAll("=(");
            for (0..count) |i| {
                if (rest.len == 0) {
                    if (args.len == 0) return false;
                    rest = args[0];
                    args = args[1..];
                }
                if (i != 0) try out.writeByte(' ');
                try quoteArg(out, rest);
                rest = "";
            }
            try out.writeAll(")\n");
        }
    }
    try out.writeAll("*=(");
    for (args, 0..) |arg, i| {
        if (i != 0) try out.writeByte(' ');
        try quoteArg(out, arg);
    }
    try out.writeAll(")\nstatus=''\n");
    return true;
}

pub fn run(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, cmd: Command, args: Args, out: *Io.Writer) !u8 {
    const flags = env.get("flagfmt");
    if (cmd == .usage) {
        var buf: [512]u8 = undefined;
        var stderr = Io.File.stderr().writerStreaming(io, &buf);
        try usage(&stderr.interface, env.get("0") orelse if (args.len > 0) args[0] else "unknown-program-name", flags orelse "", env.get("args") orelse "");
        try stderr.interface.flush();
        return 1;
    }
    if (flags == null) {
        std.debug.print("$flagfmt not set\n", .{});
        try out.writeAll("exit 'missing flagfmt'");
        return 0;
    }
    var code = Io.Writer.Allocating.init(alloc);
    defer code.deinit();
    if (try parse(&code.writer, flags.?, args)) {
        try out.writeAll(code.written());
    } else {
        // usage() exits without flushing the last 512-byte Fmt buffer.
        // Earlier full buffers have already reached stdout. A rune that
        // straddles a boundary starts the next buffer.
        var bytes = code.written();
        while (bytes.len > 512) {
            var n: usize = 512;
            while (bytes[n] & 0xc0 == 0x80) n -= 1;
            try out.writeAll(bytes[0..n]);
            bytes = bytes[n..];
        }
        try out.flush();
        std.debug.print("status=usage\n", .{});
    }
    return 0;
}

test "rc options group switches and quote values" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try usage(&out, "bin/tool", "a,b,c x y", "file");
    try std.testing.expectEqualStrings("usage: tool [-ab] [-c x y] file\n", out.buffered());
    out.end = 0;
    try std.testing.expect(try parse(&out, "a,c x y", &.{ "-acfoo", "a'b", "" }));
    try std.testing.expectEqualStrings("flaga=()\nflagc=()\nflaga=1\nflagc=(foo 'a''b')\n*=('')\nstatus=''\n", out.buffered());
}
