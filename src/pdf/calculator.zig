// PDF Type 4 functions have a fixed set of numeric, stack, and conditional
// operations. Compile branches once. There are no names, loops, procedures
// on the operand stack, file operations, or access to the host environment.
const std = @import("std");
const Str = []const u8;
const Calculator = @This();
const invalid = error.InvalidCalculator;
const Op = enum {
    abs,
    add,
    atan,
    ceiling,
    cos,
    cvi,
    cvr,
    div,
    exp,
    floor,
    idiv,
    ln,
    log,
    mod,
    mul,
    neg,
    round,
    sin,
    sqrt,
    sub,
    truncate,
    @"and",
    bitshift,
    eq,
    ge,
    gt,
    le,
    lt,
    ne,
    not,
    @"or",
    xor,
    copy,
    dup,
    exch,
    index,
    pop,
    roll,
};
const Value = union(enum) {
    int: i32,
    real: f64,
    boolean: bool,

    fn number(v: Value) !f64 {
        return switch (v) {
            .int => |x| @floatFromInt(x),
            .real => |x| x,
            .boolean => invalid,
        };
    }
    fn integer(v: Value) !i32 {
        return if (v == .int) v.int else invalid;
    }
    fn index(v: Value) !usize {
        const n = try v.integer();
        return if (n >= 0) @intCast(n) else invalid;
    }
    fn numeric(x: f64, prefer_int: bool) !Value {
        if (!std.math.isFinite(x)) return invalid;
        if (prefer_int and x >= -2147483648 and x <= 2147483647) return .{ .int = @intFromFloat(x) };
        return .{ .real = x };
    }
};

const Instruction = union(enum) {
    op: Op,
    literal: Value,
    branch: struct { yes: []const Instruction, no: []const Instruction },
};
const Parser = struct {
    a: std.mem.Allocator,
    rest: Str,
    remaining: usize = 256,

    fn token(p: *Parser) !Str {
        while (true) {
            p.rest = std.mem.trimStart(u8, p.rest, &std.ascii.whitespace);
            if (p.rest.len == 0) return invalid;
            if (p.rest[0] != '%') break;
            const end = std.mem.findAny(u8, p.rest, "\r\n") orelse return invalid;
            p.rest = p.rest[end..];
        }
        if (p.remaining == 0) return invalid;
        p.remaining -= 1;
        const end = std.mem.findAny(u8, p.rest, " \t\r\n\x0c{}%") orelse p.rest.len;
        const t = p.rest[0..@max(1, end)];
        p.rest = p.rest[t.len..];
        return t;
    }
    fn body(p: *Parser, depth: u8) anyerror![]const Instruction {
        if (depth > 16) return invalid;
        var list: std.ArrayList(Instruction) = .empty;
        while (true) {
            const t = try p.token();
            if (t[0] == '}') break;
            if (t[0] == '{') {
                const yes = try p.body(depth + 1);
                const next = try p.token();
                const no: []const Instruction = if (next[0] == '{') blk: {
                    const other = try p.body(depth + 1);
                    if (!std.mem.eql(u8, try p.token(), "ifelse")) return invalid;
                    break :blk other;
                } else if (std.mem.eql(u8, next, "if")) &.{} else return invalid;
                try list.append(p.a, .{ .branch = .{ .yes = yes, .no = no } });
            } else if (std.meta.stringToEnum(Op, t)) |op| {
                try list.append(p.a, .{ .op = op });
            } else {
                const val: Value = if (std.mem.eql(u8, t, "true")) .{ .boolean = true } else if (std.mem.eql(u8, t, "false")) .{ .boolean = false } else if (std.fmt.parseInt(i32, t, 10)) |n| .{ .int = n } else |_| try Value.numeric(std.fmt.parseFloat(f64, t) catch return invalid, false);
                try list.append(p.a, .{ .literal = val });
            }
        }
        return list.items;
    }
};

const Stack = struct {
    values: [100]Value = undefined,
    len: usize = 0,

    fn push(s: *Stack, v: Value) !void {
        if (s.len == s.values.len) return invalid;
        s.values[s.len] = v;
        s.len += 1;
    }
    fn pop(s: *Stack) !Value {
        if (s.len == 0) return invalid;
        s.len -= 1;
        return s.values[s.len];
    }
    fn run(s: *Stack, code: []const Instruction) anyerror!void {
        for (code) |instruction| switch (instruction) {
            .literal => |v| try s.push(v),
            .branch => |branch| {
                const cond = try s.pop();
                if (cond != .boolean) return invalid;
                try s.run(if (cond.boolean) branch.yes else branch.no);
            },
            .op => |op| try s.execute(op),
        };
    }
    fn execute(s: *Stack, op: Op) !void {
        const b = try s.pop();
        switch (op) {
            .pop => {},
            .dup => {
                try s.push(b);
                try s.push(b);
            },
            .exch => {
                const a = try s.pop();
                try s.push(b);
                try s.push(a);
            },
            .index => {
                const i = try b.index();
                if (i >= s.len) return invalid;
                try s.push(s.values[s.len - i - 1]);
            },
            .copy => {
                const n = try b.index();
                if (n > s.len or n > s.values.len - s.len) return invalid;
                @memcpy(s.values[s.len..][0..n], s.values[s.len - n .. s.len]);
                s.len += n;
            },
            .roll => {
                const count = try (try s.pop()).index();
                if (count > s.len) return invalid;
                if (count > 0) {
                    const shift = @mod(try b.integer(), @as(i32, @intCast(count)));
                    if (shift != 0) std.mem.rotate(Value, s.values[s.len - count .. s.len], count - @as(usize, @intCast(shift)));
                }
            },
            .not => try s.push(if (b == .boolean) .{ .boolean = !b.boolean } else .{ .int = ~try b.integer() }),
            .@"and", .@"or", .xor => {
                const a = try s.pop();
                if (a == .boolean and b == .boolean) {
                    try s.push(.{ .boolean = switch (op) {
                        .@"and" => a.boolean and b.boolean,
                        .@"or" => a.boolean or b.boolean,
                        else => a.boolean != b.boolean,
                    } });
                } else {
                    const x = try a.integer();
                    const y = try b.integer();
                    try s.push(.{ .int = switch (op) {
                        .@"and" => x & y,
                        .@"or" => x | y,
                        else => x ^ y,
                    } });
                }
            },
            .bitshift => {
                const x: u32 = @bitCast(try (try s.pop()).integer());
                const n = try b.integer();
                const amount: u5 = @truncate(@abs(n));
                const result = if (@abs(n) >= 32) 0 else if (n < 0) x >> amount else x << amount;
                try s.push(.{ .int = @bitCast(result) });
            },
            .eq, .ne => {
                const a = try s.pop();
                const same = if (a == .boolean or b == .boolean) a == .boolean and b == .boolean and a.boolean == b.boolean else try a.number() == try b.number();
                try s.push(.{ .boolean = same == (op == .eq) });
            },
            .gt, .ge, .lt, .le => {
                const x = try (try s.pop()).number();
                const y = try b.number();
                try s.push(.{ .boolean = switch (op) {
                    .gt => x > y,
                    .ge => x >= y,
                    .lt => x < y,
                    else => x <= y,
                } });
            },
            .idiv, .mod => {
                const x: i64 = try (try s.pop()).integer();
                const y: i64 = try b.integer();
                if (y == 0) return invalid;
                try s.push(.{ .int = std.math.cast(i32, if (op == .mod) @rem(x, y) else @divTrunc(x, y)) orelse return invalid });
            },
            .add, .sub, .mul, .div, .exp, .atan => {
                const a = try s.pop();
                const x = try a.number();
                const y = try b.number();
                const result = switch (op) {
                    .add => x + y,
                    .sub => x - y,
                    .mul => x * y,
                    .div => if (y != 0) x / y else return invalid,
                    .exp => std.math.pow(f64, x, y),
                    .atan => @mod(std.math.atan2(x, y) * (180.0 / std.math.pi), 360),
                    else => unreachable,
                };
                try s.push(try Value.numeric(result, a == .int and b == .int and (op == .add or op == .sub or op == .mul)));
            },
            .abs, .ceiling, .cos, .cvi, .cvr, .floor, .ln, .log, .neg, .round, .sin, .sqrt, .truncate => {
                const x = try b.number();
                const result = switch (op) {
                    .abs => @abs(x),
                    .ceiling => @ceil(x),
                    .cos => @cos(x * (std.math.pi / 180.0)),
                    .cvi, .truncate => @trunc(x),
                    .cvr => x,
                    .floor => @floor(x),
                    .ln => @log(x),
                    .log => @log10(x),
                    .neg => -x,
                    .round => @floor(x + 0.5),
                    .sin => @sin(x * (std.math.pi / 180.0)),
                    .sqrt => @sqrt(x),
                    else => unreachable,
                };
                const keep = switch (op) {
                    .cvi => true,
                    .abs, .ceiling, .floor, .neg, .round, .truncate => b == .int,
                    else => false,
                };
                const value = try Value.numeric(result, keep);
                if (op == .cvi and value != .int) return invalid;
                try s.push(value);
            },
        }
    }
};

code: []const Instruction,

pub fn parse(a: std.mem.Allocator, bytes: Str) !Calculator {
    var p = Parser{ .a = a, .rest = bytes };
    if ((try p.token())[0] != '{') return invalid;
    const code = try p.body(0);
    if (std.mem.trim(u8, p.rest, &std.ascii.whitespace).len != 0) return invalid;
    return .{ .code = code };
}

pub fn eval(c: Calculator, x: f64, out: []f64) !void {
    try c.evalMulti(&.{x}, out);
}

pub fn evalMulti(c: Calculator, inputs: []const f64, out: []f64) !void {
    var s = Stack{};
    for (inputs) |x| try s.push(.{ .real = x });
    try s.run(c.code);
    if (s.len != out.len) return invalid;
    for (out, s.values[0..s.len]) |*v, item| v.* = try item.number();
}

test "bounded numeric calculator handles nested branches and operand order" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try parse(a, "{dup .5 gt {dup mul}{dup 0 gt{2 mul}if}ifelse 1 2 3 1 roll}");
    var result: [3]f64 = undefined;
    try c.eval(0.25, &result);
    try t.expectEqualSlices(f64, &.{ 2, 0.5, 1 }, &result);
    try c.eval(0.75, &result);
    try t.expectEqualSlices(f64, &.{ 2, 0.5625, 1 }, &result);
    try t.expectError(invalid, parse(a, "{unknown}"));
    try t.expectError(invalid, (try parse(a, "{100 copy}")).eval(1, &result));
    try t.expectError(invalid, (try parse(a, "{0 div}")).eval(1, &result));
}
