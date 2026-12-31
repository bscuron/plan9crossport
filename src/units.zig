const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Writer = Io.Writer;
const Format = @import("floatfmt.zig").Format;
const utf = @import("utf.zig");
const database = @embedFile("data/units");
// Dimension zero records whether a quantity came from a named unit.
// It participates in addition checks but is never printed.
const Dimensions = [15]i8;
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

    fn product(a: Unit, b: Unit, divide: bool, p: *Parser) !Unit {
        var result: Unit = .{};
        for (&result.dim, a.dim, b.dim) |*d, x, y| d.* = if (divide) x -% y else x +% y;
        if (a.value == 0 or (!divide and b.value == 0)) {
            result.value = 0;
        } else if (b.value == 0) {
            try p.issue(error.DivZero);
        } else {
            const log_a = @log(@abs(a.value));
            const log_b = @log(@abs(b.value));
            const size = if (divide) log_a - log_b else log_a + log_b;
            if (size > 695) {
                try p.issue(if (divide) error.OverflowDivide else error.OverflowMultiply);
            } else if (size < -695) {
                try p.issue(if (divide) error.UnderflowDivide else error.UnderflowMultiply);
                result.value = 0;
            } else result.value = if (divide) a.value / b.value else a.value * b.value;
        }
        return result;
    }

    fn power(a: Unit, exponent: Unit, p: *Parser) !Unit {
        if (!std.mem.allEqual(i8, exponent.dim[1..], 0)) {
            try p.issue(error.DimensionedExponent);
            return a;
        }
        if (!std.math.isFinite(exponent.value) or @abs(exponent.value) > 2147483647) {
            try p.issue(error.BadExponent);
            return a;
        }
        if (@trunc(exponent.value) != exponent.value) try p.issue(error.BadExponent);
        var n: u32 = @intFromFloat(@abs(exponent.value));
        const divide = exponent.value < 0;
        var result: Unit = .{};
        if (n <= 65536) {
            while (n > 0) : (n -= 1) result = try result.product(a, divide, p);
            return result;
        }

        // A huge exponent must not force billions of multiplications.
        // Each overflow resets the product to one, starting an identical
        // cycle. Underflow leaves it zero for all remaining steps.
        const power_dim: i8 = @bitCast(@as(u8, @truncate(n)));
        for (&result.dim, a.dim) |*d, x| d.* = x *% (if (divide) -%power_dim else power_dim);
        if (a.value == 0) {
            if (divide) while (n > 0) : (n -= 1) try p.issue(error.DivZero);
            result.value = 0;
            return result;
        }
        const step = @log(@abs(a.value)) * (if (divide) @as(f64, -1) else 1);
        const total = step * @as(f64, @floatFromInt(n));
        if (total < -695) {
            try p.issue(if (divide) error.UnderflowDivide else error.UnderflowMultiply);
            result.value = 0;
            return result;
        }
        if (total > 695) {
            const cycle: u32 = @as(u32, @intFromFloat(695 / step)) + 1;
            while (n >= cycle) : (n -= cycle) {
                try p.issue(if (divide) error.OverflowDivide else error.OverflowMultiply);
            }
        }
        const remaining: f64 = @floatFromInt(n);
        result.value = std.math.pow(f64, a.value, if (divide) -remaining else remaining);
        return result;
    }

    fn baseName(unit: Unit, db: *const Database) Str {
        var name: Str = "";
        for (unit.dim[1..], db.names[1..]) |d, n| {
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
            for (unit.dim[1..], db.names[1..]) |d, name| {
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
    aliases: std.heap.ArenaAllocator,
    units: std.StringHashMapUnmanaged(Unit) = .empty,
    names: [15]Str = @splat(""),
    count: usize = 1,
    last_name: Str = "",

    fn lookup(db: *Database, name: Str, p: *Parser) !?Unit {
        if (db.units.get(name)) |u| return if (u.dim[0] != 0) u else null;

        // lookup in units.y interns even undefined names. Only the first
        // lookup strips prefixes and plurals from the lexer's last symbol.
        const a = db.aliases.allocator();
        const slot = try db.units.getOrPut(a, try a.dupe(u8, name));
        slot.value_ptr.* = .{ .value = 0 };
        var key = name;
        var factor: Unit = .{};
        while (key.len != 0) {
            for (prefixes) |prefix| {
                if (std.mem.startsWith(u8, key, prefix[0])) {
                    key = key[prefix[0].len..];
                    factor = try factor.product(.{ .value = prefix[1] }, false, p);
                    break;
                }
            } else {
                // A one-rune name followed by s (for example ms) is not
                // a plural, regardless of its encoded byte length.
                if (key[key.len - 1] != 's' or prefixRunes(key, 2).len == key.len) break;
                key = key[0 .. key.len - 1];
            }
            p.last_name = key;
            if (factor.value == 0) break;
            if (db.units.get(key)) |u| {
                if (u.dim[0] == 0) break;
                const unit = try u.product(factor, false, p);
                slot.value_ptr.* = unit;
                return unit;
            }
        }
        return null;
    }

    fn load(db: *Database, source: Str, verbose: bool, out: *Writer) !void {
        var lines = std.mem.splitScalar(u8, source, '\n');
        var n: usize = 0;
        var errors: usize = 0;
        while (lines.next()) |raw| {
            if (lines.index == null) break; // EOF before a newline
            const line = prefixRunes(raw, max_line);
            n += 1;
            if (line.len == 0 or line[0] == '/') continue;
            var parser = Parser.init(db, line, n, out, &errors, db.last_name);
            defer db.last_name = parser.last_name;
            const name = if (parser.rest.len == 0 or std.ascii.isDigit(parser.rest[0])) "" else parser.name();
            if (name.len != 0) _ = try db.lookup(name, &parser);
            parser.space();
            if (name.len == 0 or parser.rest.len == 0) {
                try parser.issue(error.Syntax);
                continue;
            }
            const fundamental = std.mem.eql(u8, std.mem.trimEnd(u8, parser.rest, " \t"), "#");
            var unit: Unit = .{};
            if (fundamental) {
                if (db.count == db.names.len) {
                    try parser.issue(error.TooManyDimensions);
                    db.count -= 1;
                }
                db.names[db.count] = name;
                unit.dim[db.count] = 1;
                db.count += 1;
            } else {
                unit = parser.parse() catch |err| {
                    try parser.issue(err);
                    continue;
                };
            }
            unit.dim[0] = 1;
            const previous = try db.units.fetchPut(db.aliases.allocator(), name, unit);
            if (previous != null and previous.?.value.dim[0] != 0) {
                try parser.diagnostic(error.Redefinition, name);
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
    db: *Database,
    rest: Str,
    last_name: Str,
    line: Str,
    n: usize,
    out: *Writer,
    errors: *usize,

    fn init(db: *Database, line: Str, n: usize, out: *Writer, errors: *usize, last_name: Str) Parser {
        return .{ .db = db, .rest = std.mem.trimStart(u8, line, " \t"), .line = line, .n = n, .out = out, .errors = errors, .last_name = last_name };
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
        if (p.rest.len == start.len) return "";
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
                if (try p.db.lookup(key, p)) |unit| break :blk unit;
                try p.diagnostic(error.Undefined, key);
                break :blk Unit{};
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
                } }, p);
                continue;
            }
            const rhs = try p.expression(level + 1, depth + 1);
            switch (r.value) {
                '+', '-' => {
                    for (lhs.dim, rhs.dim) |x, y| {
                        if (x != y) try p.issue(if (r.value == '+') error.InvalidAdd else error.InvalidSub);
                    }
                    lhs.value += if (r.value == '+') rhs.value else -rhs.value;
                },
                '^' => lhs = try lhs.power(rhs, p),
                '/', '÷', '|' => lhs = try lhs.product(rhs, true, p),
                else => lhs = try lhs.product(rhs, false, p),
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

    fn issue(p: *Parser, err: anyerror) !void {
        try p.diagnostic(err, p.last_name);
    }

    fn diagnostic(p: *Parser, err: anyerror, name_: Str) !void {
        if (err == error.OutOfMemory or err == error.WriteFailed or err == error.TooManyErrors) return err;
        const out = p.out;
        try out.print("{d}: {s}\n\t", .{ p.n, p.line });
        switch (err) {
            error.Redefinition => try out.print("redefinition of {s}\n", .{name_}),
            error.TooManyDimensions => try out.writeAll("too many dimensions\n"),
            error.Undefined => try out.print("undefined {s}\n", .{name_}),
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
        p.errors.* += 1;
        if (p.errors.* > 5) {
            try out.writeAll("too many errors\n");
            return error.TooManyErrors;
        }
    }
};

fn interact(db: *Database, in: *Io.Reader, out: *Writer) !void {
    var n: usize = 0;
    var have: Unit = .{};
    var name: [4 * max_name]u8 = undefined;
    var last = db.last_name;
    while (true) {
        try out.writeAll(if (n % 2 == 0) "you have: " else "you want: ");
        try out.flush();
        var buf: [4 * max_line]u8 = undefined;
        const line = try inputLine(in, &buf) orelse break;
        var errors: usize = 0;
        var parser = Parser.init(db, line, n, out, &errors, last);
        defer {
            std.mem.copyForwards(u8, &name, parser.last_name);
            last = name[0..parser.last_name.len];
        }
        const unit = parser.parse() catch |err| {
            try parser.issue(err);
            continue;
        };
        if (errors != 0) continue;
        if (n % 2 == 0) have = unit else if (have.temperature(unit, db)) |converted| {
            try out.writeAll("\tis ");
            try converted.print(db, out);
        } else {
            for ([_]bool{ false, true }) |reverse| {
                const a = if (reverse) unit else have;
                const b = if (reverse) have else unit;
                const ratio = try a.product(b, true, &parser);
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
    var db: Database = .{ .aliases = std.heap.ArenaAllocator.init(gpa) };
    defer db.aliases.deinit();
    db.load(source, verbose, out) catch |err| if (err == error.TooManyErrors) return 1 else return err;
    var buf: [8192]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    interact(&db, &input.interface, out) catch |err| if (err == error.TooManyErrors) return 1 else return err;
    return 0;
}

test "units database, prefix expansion, dimension arithmetic and temperatures" {
    const gpa = std.testing.allocator;
    var db: Database = .{ .aliases = std.heap.ArenaAllocator.init(gpa) };
    defer db.aliases.deinit();
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    try db.load(database, false, &out.writer);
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
    var db: Database = .{ .aliases = std.heap.ArenaAllocator.init(gpa) };
    defer db.aliases.deinit();
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    const name = std.mem.asBytes(&full)[0 .. 2 * max_name];
    const source = name.* ++ "extra #\nlast #".*;
    try db.load(&source, false, &out.writer);
    try std.testing.expect(db.units.contains(name));
    try std.testing.expect(!db.units.contains("last"));
}

test "units diagnoses dimensions, retains the prompt and caps repeated errors" {
    const gpa = std.testing.allocator;
    var db: Database = .{ .aliases = std.heap.ArenaAllocator.init(gpa) };
    defer db.aliases.deinit();
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    try db.load("m #\ns #\n", false, &out.writer);
    var in = Io.Reader.fixed("m+s\nm\n0 s\n?\n");
    try interact(&db, &in, &out.writer);
    try std.testing.expectEqualStrings("you have: 0: m+s\n\tadd must be like units\n0: m+s\n\tadd must be like units\n" ++
        "you have: you want: 1: 0 s\n\tdivision by zero\n\t* 1 m / s\n\t/ 0 s / m\n" ++
        "you have: 2: ?\n\tsyntax error, last name: s\nyou have: \n", out.written());
    var many = Io.Reader.fixed("bad bad bad bad bad bad\n");
    try std.testing.expectError(error.TooManyErrors, interact(&db, &many, &out.writer));
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "too many errors\n"));
}

test "units caches resolved prefixes and repeats overflow diagnostics for powers" {
    const gpa = std.testing.allocator;
    var db: Database = .{ .aliases = std.heap.ArenaAllocator.init(gpa) };
    defer db.aliases.deinit();
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    try db.load("m #\nbig 1e295 m\nsmall 1e-295 m\n", false, &out.writer);
    var in = Io.Reader.fixed("yottabig\nyottabig\nm\nyoctosmall\nyoctosmall\nm\n");
    try interact(&db, &in, &out.writer);
    try std.testing.expectEqualStrings("you have: 0: yottabig\n\toverflow in multiply\n" ++
        "you have: you want: \t* 1\n\t/ 1\n" ++
        "you have: 2: yoctosmall\n\tunderflow in multiply\n" ++
        "you have: you want: \t* 0\n3: m\n\tdivision by zero\n\t/ 1\nyou have: \n", out.written());
    var huge = Io.Reader.fixed("m^100000\nm\n0.99^(0-100000)\n2^1000000000\n");
    try std.testing.expectError(error.TooManyErrors, interact(&db, &huge, &out.writer));
    try std.testing.expect(std.mem.find(u8, out.written(), "\t* 1 / m^97\n\t/ 1 m^97\n") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "overflow in divide\n") != null);
    try std.testing.expectEqual(6, std.mem.count(u8, out.written(), "2: 2^1000000000\n\toverflow in multiply\n"));
}

test "units resolves aliases on definition and remembers lookups including failed names" {
    const gpa = std.testing.allocator;
    var db: Database = .{ .aliases = std.heap.ArenaAllocator.init(gpa) };
    defer db.aliases.deinit();
    var out = Writer.Allocating.init(gpa);
    defer out.deinit();
    try db.load("m #\nkilom 2 m\nΩ #\n", true, &out.writer);
    var in = Io.Reader.fixed("millim +\nmillim +\nΩs\nkilom\nm\n");
    try interact(&db, &in, &out.writer);
    try std.testing.expectEqualStrings("m\t#\n2: kilom 2 m\n\tredefinition of kilom\nΩ\t#\n" ++
        "you have: 0: millim +\n\tsyntax error, last name: m\n" ++
        "you have: 0: millim +\n\tsyntax error, last name: millim\n" ++
        "you have: 0: Ωs\n\tundefined Ωs\nyou have: you want: \t* 2\n\t/ 0.5\nyou have: \n", out.written());
}
