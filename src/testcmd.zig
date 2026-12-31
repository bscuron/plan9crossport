const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
const Error = error{Syntax};

fn syntax(msg: Str, arg: Str) Error {
    std.debug.print("test: {s}{s}\n", .{ msg, arg });
    return error.Syntax;
}

fn integer(s: Str) ?i32 {
    if (s.len == 0) return 0;
    const t = std.mem.trimStart(u8, s, " \t\r\n");
    const neg = std.mem.startsWith(u8, t, "-");
    var digits = if (neg or std.mem.startsWith(u8, t, "+")) t[1..] else t;
    var base: u8 = 10;
    if (digits.len > 1 and digits[0] == '0') {
        base = 8;
        if (digits[1] == 'x' or digits[1] == 'X') {
            base = 16;
            digits = digits[2..];
        }
    }
    if (digits.len == 0) return null;
    var val: i32 = 0;
    for (digits) |d| val = val *% base +% (std.fmt.charToDigit(d, base) catch return null);
    return if (neg) -%val else val;
}

fn duration(text: Str) Error!i64 {
    var rest = text;
    var seconds: u32 = 0;
    while (rest.len > 0) {
        var end: usize = 0;
        while (end < rest.len and std.ascii.isDigit(rest[end])) end += 1;
        const n = @import("filesystem.zig").number(rest[0..end], 0);
        if (end == rest.len) return n;
        const scale: u32 = switch (rest[end]) {
            'y' => 360 * 86400,
            'M' => 30 * 86400,
            'd' => 86400,
            'h' => 3600,
            'm' => 60,
            's' => 1,
            else => return syntax("bad time syntax, ", text),
        };
        seconds +%= n *% scale;
        rest = rest[end + 1 ..];
    }
    return seconds;
}

const Parser = struct {
    io: Io,
    args: Args,

    fn take(p: *Parser) Error!Str {
        if (p.args.len == 0) return syntax("argument expected", "");
        const s = p.args[0];
        p.args = p.args[1..];
        return s;
    }

    fn accept(p: *Parser, token: Str) bool {
        if (p.args.len == 0 or !eq(p.args[0], token)) return false;
        p.args = p.args[1..];
        return true;
    }

    fn expression(p: *Parser, depth: usize) Error!bool {
        if (depth > 128) return syntax("expression too deep", "");
        while (true) {
            const yes = try p.conjunction(depth);
            if (!p.accept("-o") or yes) return yes;
        }
    }

    fn conjunction(p: *Parser, depth: usize) Error!bool {
        while (true) {
            var invert = false;
            while (p.accept("!")) invert = !invert;
            const yes = (try p.atom(depth)) != invert;
            if (!p.accept("-a") or !yes) return yes;
        }
    }

    fn stat(p: *Parser, name: Str) ?Io.File.Stat {
        return Io.Dir.cwd().statFile(p.io, name, .{}) catch null;
    }

    fn atom(p: *Parser, depth: usize) Error!bool {
        const a = try p.take();
        if (eq(a, "(")) {
            const v = try p.expression(depth + 1);
            if (!eq(try p.take(), ")")) return syntax(") expected", "");
            return v;
        }
        if (a.len == 2 and a[0] == '-') switch (a[1]) {
            'n', 'z' => return ((try p.take()).len == 0) == (a[1] == 'z'),
            'c', 'b', 'u', 'g' => return false,
            't' => {
                if (p.args.len != 0 and integer(try p.take()) == null) return syntax("not a valid file descriptor number ", "");
                // Upstream compares the descriptor to Plan 9 /dev/cons.
                return false;
            },
            'e', 'r', 'w', 'x' => {
                Io.Dir.cwd().access(p.io, try p.take(), .{ .read = a[1] == 'r', .write = a[1] == 'w', .execute = a[1] == 'x' }) catch return false;
                return true;
            },
            'f', 'd', 's', 'A', 'L', 'T' => {
                const st = p.stat(try p.take()) orelse return false;
                return switch (a[1]) {
                    'f' => st.kind != .directory,
                    'd' => st.kind == .directory,
                    's' => st.size > 0,
                    else => false,
                };
            },
            else => {},
        };
        if (p.args.len == 0) return a.len != 0;
        const op = try p.take();
        if (eq(op, "=") or eq(op, "!=")) return eq(a, try p.take()) == eq(op, "=");
        if (eq(op, "-older") or eq(op, "-ot") or eq(op, "-nt")) {
            const b = try p.take();
            const left = (p.stat(a) orelse return false).mtime.toSeconds();
            if (eq(op, "-older")) return left + try duration(b) < Io.Timestamp.now(p.io, .real).toSeconds();
            const right = (p.stat(b) orelse return false).mtime.toSeconds();
            return if (eq(op, "-nt")) left > right else left < right;
        }
        const x = integer(a) orelse return syntax("unexpected operator/operand: ", op);
        if (p.args.len == 0) return syntax("unknown operator ", op);
        const y = integer(try p.take()) orelse return syntax("unknown operator ", op);
        if (eq(op, "-eq")) return x == y;
        if (eq(op, "-ne")) return x != y;
        if (eq(op, "-lt")) return x < y;
        if (eq(op, "-le")) return x <= y;
        if (eq(op, "-gt")) return x > y;
        if (eq(op, "-ge")) return x >= y;
        return syntax("unknown operator ", op);
    }
};

pub fn run(io: Io, args: Args) u8 {
    if (args.len == 0) return 1;
    var p = Parser{ .io = io, .args = args };
    return @intFromBool(!(p.expression(0) catch false));
}

test "expression precedence, negation and base zero" {
    try std.testing.expectEqual(0, run(std.testing.io, &.{ "!", "(", "010", "-gt", "0x8", ")", "-a", "-z", "" }));
    try std.testing.expectEqual(1, run(std.testing.io, &.{ "-z", "x", "-o", "-n", "a", "-a", "-z", "b" }));
    try std.testing.expectEqual(90000, try duration("1d1h"));
}
