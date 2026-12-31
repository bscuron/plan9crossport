const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Command = @import("command.zig").Command;

fn first(s: Str) Str {
    return s[0..if (@import("utf.zig").decode(s)) |r| r.width else 0];
}

fn usage(out: *Io.Writer, path: Str, flags: Str, operands: Str) !void {
    const name = if (std.mem.cutScalarLast(u8, path, '/')) |parts| parts[1] else path;
    try out.print("usage: {s}", .{name});
    var grouped = false;
    var it = std.mem.splitScalar(u8, flags, ',');
    while (it.next()) |spec| {
        if (spec.len == 0) continue;
        const key = first(spec);
        if (key.len == spec.len) {
            if (!grouped) try out.writeAll(" [-");
            grouped = true;
            try out.writeAll(key);
        } else {
            if (grouped) try out.writeByte(']');
            grouped = false;
            try out.print(" [-{s} {s}]", .{ key, std.mem.trimStart(u8, spec[key.len..], " ") });
        }
    }
    if (grouped) try out.writeByte(']');
    try out.print(" {s}\n", .{operands});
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

fn parse(out: *Io.Writer, flags: Str, argv: Args) !bool {
    var it = std.mem.splitScalar(u8, flags, ',');
    while (it.next()) |spec| try out.print("flag{s}=()\n", .{first(spec)});
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        var rest: Str = args[0][1..];
        args = args[1..];
        if (std.mem.eql(u8, rest, "-")) break;
        while (rest.len != 0) {
            const key = first(rest);
            rest = rest[key.len..];
            it.reset();
            const params = while (it.next()) |spec| {
                if (std.mem.eql(u8, first(spec), key)) break spec[key.len..];
            } else return false;
            try out.print("flag{s}=", .{key});
            if (params.len == 0) {
                try out.writeAll("1\n");
                continue;
            }
            try out.writeByte('(');
            var names = std.mem.tokenizeScalar(u8, params, ' ');
            while (true) {
                if (rest.len != 0) {
                    try quote(out, rest);
                    rest = "";
                } else {
                    if (args.len == 0) return false;
                    try quote(out, args[0]);
                    args = args[1..];
                }
                _ = names.next();
                if (names.peek() == null) break;
                try out.writeByte(' ');
            }
            try out.writeAll(")\n");
        }
    }
    try out.writeAll("*=(");
    for (args, 0..) |arg, i| {
        if (i != 0) try out.writeByte(' ');
        try quote(out, arg);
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
    // Only emit assignments after validating the entire invocation.
    var code = Io.Writer.Allocating.init(alloc);
    defer code.deinit();
    if (try parse(&code.writer, flags.?, args)) {
        try out.writeAll(code.written());
    } else std.debug.print("status=usage\n", .{});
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
