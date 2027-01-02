const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Command = @import("command.zig").Command;
const utf = @import("utf.zig");
const format = @import("format.zig");
const byteio = @import("byteio.zig");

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
        if (@import("quote.zig").needsrcquote(c)) break;
    } else if (word.len != 0) return out.writeAll(word);
    try out.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try out.writeByte(c);
        try out.writeByte(c);
    }
    try out.writeByte('\'');
}

// The C parser ignores each fmtprint result. Even a failed write must
// leave later option checks and the status=usage diagnostic active.
fn emit(out: *Io.Writer, fmt: Str, args: []const format.Arg) void {
    const rc = format.Registry{ .doquote = @import("quote.zig").needsrcquote };
    rc.print(out, fmt, args) catch {};
}

fn quoteArg(out: *Io.Writer, i: usize, word: Str) void {
    emit(out, "%s%q", &.{ .{ .str = if (i == 0) "" else " " }, .{ .str = word } });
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

fn parse(out: *Io.Writer, flags: Str, argv: Args) bool {
    var specs: ?Str = flags;
    while (specs) |spec| : (specs = nextSpec(spec)) {
        // Pass one rune so %s needn't scan the remaining specs for NUL.
        const first = if (utf.decode(spec)) |r| spec[0..r.width] else "";
        emit(out, "flag%s=()\n", &.{.{ .str = first }});
    }
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        var rest: Str = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, rest, "-")) break;
        while (utf.decode(rest)) |key| {
            rest = rest[key.width..];
            const count = countArgs(flags, key.value) orelse return false;
            if (count == 0) {
                emit(out, "flag%C=1\n", &.{.{ .uint = key.value }});
                continue;
            }
            emit(out, "flag%C=(", &.{.{ .uint = key.value }});
            for (0..count) |i| {
                if (rest.len == 0) {
                    if (args.len == 0) return false;
                    rest = args[0];
                    args = args[1..];
                }
                quoteArg(out, i, rest);
                rest = "";
            }
            emit(out, ")\n", &.{});
        }
    }
    emit(out, "*=(", &.{});
    for (args, 0..) |arg, i| quoteArg(out, i, arg);
    emit(out, ")\n", &.{});
    emit(out, "status=''\n", &.{});
    return true;
}

pub fn run(io: Io, env: *const std.process.Environ.Map, cmd: Command, args: Args) !u8 {
    const flags = env.get("flagfmt");
    if (cmd == .usage) {
        var buf: [512]u8 = undefined;
        var stderr = Io.File.stderr().writerStreaming(io, &buf);
        try usage(&stderr.interface, env.get("0") orelse if (args.len > 0) args[0] else "unknown-program-name", flags orelse "", env.get("args") orelse "");
        try stderr.interface.flush();
        return 1;
    }
    byteio.restorePipe(io);
    @import("streams.zig").restoreSigio(io);
    const spec = flags orelse {
        _ = byteio.write(io, .stderr(), "$flagfmt not set\n") catch {};
        _ = byteio.write(io, .stdout(), "exit 'missing flagfmt'") catch {};
        return 0;
    };
    // Usage errors abandon the partial block. Earlier 512-byte blocks
    // have already been written without splitting a UTF-8 sequence.
    var buf: [512]u8 = undefined;
    var script = format.fmtfdinit(io, .stdout(), &buf);
    if (parse(&script.out, spec, args)) {
        _ = format.fmtfdflush(&script) catch {};
    } else {
        _ = byteio.write(io, .stderr(), "status=usage\n") catch {};
    }
    return 0;
}

test "rc options group switches and quote values" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try usage(&out, "bin/tool", "a,b,c x y", "file");
    try std.testing.expectEqualStrings("usage: tool [-ab] [-c x y] file\n", out.buffered());
    out.end = 0;
    try std.testing.expect(parse(&out, "a,c x y", &.{ "-acfoo", "a'b", "" }));
    try std.testing.expectEqualStrings("flaga=()\nflagc=()\nflaga=1\nflagc=(foo 'a''b')\n*=('')\nstatus=''\n", out.buffered());
}
