const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Writer = Io.Writer;
const Format = @import("floatfmt.zig").Format;
const utf = @import("utf.zig");
const database = @embedFile("data/units");
const Dimensions = [14]i8;
const Prefix = struct { Str, f64 };
const prefixes = [_]Prefix{
    .{ "yocto", 1e-24 }, .{ "zepto", 1e-21 }, .{ "atto", 1e-18 }, .{ "femto", 1e-15 },
    .{ "pico", 1e-12 },  .{ "nano", 1e-9 },   .{ "micro", 1e-6 },
    .{ "μ", 1e-6 },
    .{ "milli", 1e-3 },  .{ "centi", 1e-2 },  .{ "deci", 1e-1 },  .{ "deka", 1e1 },
    .{ "hecta", 1e2 },   .{ "hecto", 1e2 },   .{ "kilo", 1e3 },   .{ "mega", 1e6 },
    .{ "meg", 1e6 },     .{ "giga", 1e9 },    .{ "tera", 1e12 },  .{ "peta", 1e15 },
    .{ "exa", 1e18 },    .{ "zetta", 1e21 },  .{ "yotta", 1e24 },
};

// The original lexer reads at most 999 runes per line and stores 39
// runes per symbol. Consume the complete token even after truncating it.
const max_line = 999;
const max_name = 39;
fn prefixRunes(text: Str, max: usize) Str {
    var offset: usize = 0;
    for (0..max) |_| {
        const r = utf.decode(text[offset..]) orelse break;
        if (r.value == 0) break;
        offset += r.width;
    }
    return text[0..offset];
}

fn inputLine(in: *Io.Reader, buf: *[4 * max_line]u8) !?Str {
    var len: usize = 0;
    var count: usize = 0;
    while (try utf.read(in)) |r| {
        if (r.value == '\n') return buf[0..len];
        if (r.value == 0) count = max_line;
        if (count < max_line) {
            len += utf.runetochar(buf[len..][0..4], r.value);
            count += 1;
        }
    }
    return null;
}

const Unit = struct {
    value: f64 = 1,
    dim: Dimensions = @splat(0),

    fn product(a: Unit, b: Unit, divide: bool) !Unit {
        var result: Unit = .{};
        for (&result.dim, a.dim, b.dim) |*d, x, y| d.* = if (divide) x -% y else x +% y;
        if (a.value == 0 or (!divide and b.value == 0)) result.value = 0 else {
            if (b.value == 0) return error.DivZero;
            result.value = if (divide) a.value / b.value else a.value * b.value;
            if (@log(@abs(result.value)) > 695) return if (divide) error.OverflowDivide else error.OverflowMultiply;
            if (@log(@abs(result.value)) < -695) return if (divide) error.UnderflowDivide else error.UnderflowMultiply;
        }
        return result;
    }

    fn power(a: Unit, exponent: Unit) !Unit {
        if (!std.mem.allEqual(i8, &exponent.dim, 0)) return error.DimensionedExponent;
        if (@trunc(exponent.value) != exponent.value or @abs(exponent.value) > 2147483647) return error.BadExponent;
        var n: u32 = @intFromFloat(@abs(exponent.value));
        var base = a;
        var result: Unit = .{};
        while (n > 0) : (n >>= 1) {
            if (n & 1 != 0) result = try result.product(base, exponent.value < 0);
            if (n > 1) base = try base.product(base, false);
        }
        return result;
    }

    fn baseName(unit: Unit, db: *const Database) Str {
        var name: Str = "";
        for (unit.dim, db.names) |d, n| {
            if (d == 0) continue;
            if (d != 1 or name.len != 0) return "";
            name = n;
        }
        return name;
    }

    fn temperature(a: Unit, b: Unit, db: *const Database) ?Unit {
        if (b.value != 1) return null;
        const from = a.baseName(db);
        const to = b.baseName(db);
        const value = if (std.mem.eql(u8, from, "°C") and std.mem.eql(u8, to, "°F")) a.value * 9 / 5 + 32 else if (std.mem.eql(u8, from, "°F") and std.mem.eql(u8, to, "°C")) (a.value - 32) * 5 / 9 else return null;
        return .{ .value = value, .dim = b.dim };
    }

    fn print(unit: Unit, db: *const Database, out: *Writer) !void {
        var buf: [600]u8 = undefined;
        try out.writeAll(try (Format{}).render(&buf, unit.value));
        for ([_]bool{ false, true }) |denominator| {
            var first = true;
            for (unit.dim, db.names) |d, name| {
                if (d == 0 or (d < 0) != denominator) continue;
                if (first and denominator) try out.writeAll(" /");
                first = false;
                try out.print(" {s}", .{name});
                switch (@abs(d)) {
                    1 => {},
                    2 => try out.writeAll("²"),
                    3 => try out.writeAll("³"),
                    else => |n| try out.print("^{d}", .{n}),
                }
            }
        }
        try out.writeByte('\n');
    }
};

const Database = struct {
    units: std.StringHashMapUnmanaged(Unit) = .empty,
    names: [14]Str = @splat(""),
    count: usize = 0,

    fn lookup(db: *const Database, name: Str) ?Unit {
        var key = name;
        var factor: f64 = 1;
        outer: while (key.len != 0) {
            if (db.units.get(key)) |u| return .{ .value = u.value * factor, .dim = u.dim };
            for (prefixes) |prefix| {
                if (std.mem.startsWith(u8, key, prefix[0])) {
                    key = key[prefix[0].len..];
                    factor *= prefix[1];
                    continue :outer;
                }
            }
            if (key.len > 2 and key[key.len - 1] == 's') key = key[0 .. key.len - 1] else break;
        }
        return null;
    }

    fn load(db: *Database, gpa: std.mem.Allocator, source: Str, verbose: bool, out: *Writer) !void {
        var lines = std.mem.splitScalar(u8, source, '\n');
        var n: usize = 0;
        while (lines.next()) |raw| {
            if (lines.index == null) break; // EOF before a newline
            const line = prefixRunes(raw, max_line);
            n += 1;
            if (line.len == 0 or line[0] == '/') continue;
            var parser = Parser.init(db, line);
            const name = parser.name();
            if (name.len == 0) return error.InvalidDefinition;
            parser.space();
            const fundamental = std.mem.eql(u8, std.mem.trimEnd(u8, parser.rest, " \t"), "#");
            var unit: Unit = .{};
            if (fundamental) {
                if (db.count == db.names.len) return error.TooManyDimensions;
                db.names[db.count] = name;
                unit.dim[db.count] = 1;
                db.count += 1;
            } else {
                unit = parser.parse() catch |err| {
                    try parser.diagnostic(out, n, line, err);
                    continue;
                };
            }
            const previous = try db.units.fetchPut(gpa, name, unit);
            if (previous != null) {
                try out.print("{d}: {s}\n\tredefinition of {s}\n", .{ n, line, name });
            } else if (verbose) {
                try out.print("{s}\t", .{name});
                if (fundamental) try out.writeAll("#\n") else try unit.print(db, out);
            }
        }
    }
};

fn operator(c: u21) bool {
    return switch (c) {
        0, '+', '-', '*', '/', '[', ']', '(', ')', '^', ':', '?', ' ', '\t', '.', '|', '#', '¹', '²', '³', 0x2071, 0x2072, 0x2073, '×', '÷' => true,
        else => false,
    };
}

const Parser = struct {
    db: *const Database,
    rest: Str,
    last_name: Str = "",

    fn init(db: *const Database, line: Str) Parser {
        return .{ .db = db, .rest = std.mem.trimStart(u8, line, " \t") };
    }

    fn space(p: *Parser) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t");
    }

    fn name(p: *Parser) Str {
        const start = p.rest;
        while (utf.decode(p.rest)) |r| {
            if (operator(r.value)) break;
            p.rest = p.rest[r.width..];
        }
        p.last_name = prefixRunes(start[0 .. start.len - p.rest.len], max_name);
        return p.last_name;
    }

    fn number(p: *Parser) !Unit {
        var input = Io.Reader.fixed(p.rest);
        const value = try @import("charstod.zig").read(&input);
        p.rest = p.rest[input.seek..];
        return .{ .value = value };
    }

    fn expression(p: *Parser, min: u8, depth: usize) anyerror!Unit {
        if (depth > 100) return error.Nesting;
        p.space();
        if (p.rest.len == 0) return error.Syntax;
        var lhs: Unit = switch (p.rest[0]) {
            '(' => blk: {
                p.rest = p.rest[1..];
                const inner = try p.expression(1, depth + 1);
                if (p.rest.len == 0 or p.rest[0] != ')') return error.Syntax;
                p.rest = p.rest[1..];
                break :blk inner;
            },
            '0'...'9', '.' => try p.number(),
            else => blk: {
                const key = p.name();
                if (key.len == 0) return error.Syntax;
                break :blk p.db.lookup(key) orelse return error.Undefined;
            },
        };
        while (true) {
            p.space();
            const r = utf.decode(p.rest) orelse break;
            const level: u8 = switch (r.value) {
                '+', '-' => 1,
                '*', '/', '×', '÷' => 2,
                '^', '¹', '²', '³', 0x2071, 0x2072, 0x2073 => 4,
                '|' => 5,
                '(', '.' => 3,
                else => if (operator(r.value)) break else 3,
            };
            if (level < min) break;
            // Juxtaposition has higher precedence than explicit multiplication.
            if (level != 3) p.rest = p.rest[r.width..];
            if (level == 4 and r.value != '^') {
                lhs = try lhs.power(.{ .value = switch (r.value) {
                    '¹', 0x2071 => 1,
                    '²', 0x2072 => 2,
                    else => 3,
                } });
                continue;
            }
            const rhs = try p.expression(level + 1, depth + 1);
            switch (r.value) {
                '+', '-' => {
                    if (!std.mem.eql(i8, &lhs.dim, &rhs.dim)) return if (r.value == '+') error.InvalidAdd else error.InvalidSub;
                    lhs.value += if (r.value == '+') rhs.value else -rhs.value;
                },
                '^' => lhs = try lhs.power(rhs),
                '/', '÷', '|' => lhs = try lhs.product(rhs, true),
                else => lhs = try lhs.product(rhs, false),
            }
        }
        return lhs;
    }

    fn parse(p: *Parser) !Unit {
        if (p.rest.len == 0) return .{};
        const result = try p.expression(1, 0);
        if (p.rest.len != 0) return error.Syntax;
        return result;
    }

    fn diagnostic(p: *Parser, out: *Writer, n: usize, line: Str, err: anyerror) !void {
        try out.print("{d}: {s}\n\t", .{ n, line });
        switch (err) {
            error.Undefined => try out.print("undefined {s}\n", .{p.last_name}),
            error.InvalidAdd => try out.writeAll("add must be like units\n"),
            error.InvalidSub => try out.writeAll("sub must be like units\n"),
            error.DivZero => try out.writeAll("division by zero\n"),
            error.DimensionedExponent => try out.writeAll("exponent has units\n"),
            error.BadExponent => try out.writeAll("exponent not integral\n"),
            error.OverflowMultiply => try out.writeAll("overflow in multiply\n"),
            error.OverflowDivide => try out.writeAll("overflow in divide\n"),
            error.UnderflowMultiply => try out.writeAll("underflow in multiply\n"),
            error.UnderflowDivide => try out.writeAll("underflow in divide\n"),
            else => try out.print("syntax error, last name: {s}\n", .{p.last_name}),
        }
    }
};

fn interact(db: *const Database, in: *Io.Reader, out: *Writer) !void {
    var n: usize = 0;
    var have: Unit = .{};
    while (true) {
        try out.writeAll(if (n % 2 == 0) "you have: " else "you want: ");
        try out.flush();
        var buf: [4 * max_line]u8 = undefined;
        const line = try inputLine(in, &buf) orelse break;
        var parser = Parser.init(db, line);
        const unit = parser.parse() catch |err| {
            try parser.diagnostic(out, n, line, err);
            continue;
        };
        if (n % 2 == 0) have = unit else if (have.temperature(unit, db)) |converted| {
            try out.writeAll("\tis ");
            try converted.print(db, out);
        } else {
            for ([_]bool{ false, true }) |reverse| {
                const a = if (reverse) unit else have;
                const b = if (reverse) have else unit;
                const ratio = a.product(b, true) catch |err| blk: {
                    try parser.diagnostic(out, n, line, err);
                    break :blk Unit{};
                };
                try out.writeAll(if (reverse) "\t/ " else "\t* ");
                try ratio.print(db, out);
            }
        }
        n += 1;
    }
    try out.writeByte('\n');
}

pub fn run(io: Io, gpa: std.mem.Allocator, root: ?Str, argv: []const [:0]const u8, out: *Writer) !u8 {
    var args = argv;
    var verbose = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const flag = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flag, "--")) break;
        for (flag[1..]) |c| {
            if (c != 'v') {
                try out.writeAll("usage: units [-v] [file]\n");
                return 1;
            }
            verbose = true;
        }
    }
    const custom = if (args.len == 0 and root != null) try std.fs.path.join(gpa, &.{ root.?, "lib", "units" }) else null;
    defer if (custom) |p| gpa.free(p);
    const path: ?Str = if (args.len > 0) args[0] else custom;
    const source: Str = if (path) |name| Io.Dir.cwd().readFileAlloc(io, name, gpa, .unlimited) catch {
        try out.print("cant open: {s}\n", .{name});
        return 1;
    } else database;
    defer if (path != null) gpa.free(source);
    var db: Database = .{};
    defer db.units.deinit(gpa);
    try db.load(gpa, source, verbose, out);
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    try interact(&db, &input.interface, out);
    return 0;
}

test "units database, prefix expansion, dimension arithmetic and temperatures" {
    const gpa = std.testing.allocator;
    var db: Database = .{};
    defer db.units.deinit(gpa);
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    try db.load(gpa, database, false, &out.writer);
    try std.testing.expectEqualStrings("", out.written());
    var in = Io.Reader.fixed("inch\ncm\n3 meters²\ncm²\n32 °F\n°C\n");
    try interact(&db, &in, &out.writer);
    try std.testing.expectEqualStrings("you have: you want: \t* 2.54\n\t/ 0.393701\nyou have: you want: \t* 30000\n\t/ 3.33333e-05\nyou have: you want: \tis 0 °C\nyou have: \n", out.written());
}

test "units bounds rune counts and consumes the full physical line" {
    const full: [max_line][2]u8 = @splat("μ".*);
    const suffix: [10000]u8 = @splat('x');
    const text = std.mem.asBytes(&full).* ++ suffix ++ "\nnext\npartial".*;
    var in = Io.Reader.fixed(&text);
    var buf: [4 * max_line]u8 = undefined;
    try std.testing.expectEqualStrings(std.mem.asBytes(&full), (try inputLine(&in, &buf)).?);
    try std.testing.expectEqualStrings("next", (try inputLine(&in, &buf)).?);
    try std.testing.expect(try inputLine(&in, &buf) == null);
    const gpa = std.testing.allocator;
    var db: Database = .{};
    defer db.units.deinit(gpa);
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    const name = std.mem.asBytes(&full)[0 .. 2 * max_name];
    const source = name.* ++ "extra #\nlast #".*;
    try db.load(gpa, &source, false, &out.writer);
    try std.testing.expect(db.units.contains(name));
    try std.testing.expect(!db.units.contains("last"));
}
