const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Number = @import("decimal.zig").Number;

const Value = union(enum) {
    number: Number,
    text: Str,
    // Array registers participate in s/S/l/L just like scalar registers.
    // In particular, bc passes a private copy to each function invocation.
    array: std.AutoHashMapUnmanaged(u16, Value),

    fn dispose(v: *Value, gpa: Allocator) void {
        switch (v.*) {
            .text => |s| gpa.free(s),
            .number => |*n| n.deinit(),
            .array => |*items| {
                var it = items.valueIterator();
                while (it.next()) |item| item.dispose(gpa);
                items.deinit(gpa);
            },
        }
    }
    fn clone(v: Value, a: Allocator) !Value {
        return switch (v) {
            .text => |s| .{ .text = try a.dupe(u8, s) },
            .number => |n| .{ .number = try n.clone(a) },
            .array => |items| blk: {
                var copy = Value{ .array = .empty };
                errdefer copy.dispose(a);
                try copy.array.ensureTotalCapacity(a, items.count());
                var it = items.iterator();
                while (it.next()) |item| copy.array.putAssumeCapacity(item.key_ptr.*, try item.value_ptr.clone(a));
                break :blk copy;
            },
        };
    }
    fn num(v: Value, a: Allocator) !Number {
        return switch (v) {
            .number => |n| n,
            // dc stores strings and numbers in the same byte blocks.
            // A block containing only base-100 digits also denotes a
            // number, with the last byte holding the decimal scale.
            .text => |text| blk: {
                // X and Z can return a single negative digit, e.g. the
                // missing scale (-1) or length (-2) of an empty block.
                if (text.len == 2 and text[0] >= 128 and text[1] == 0)
                    break :blk try Number.integer(a, @as(i8, @bitCast(text[0])));
                if (!numericBlock(text)) return error.ExpectedNumber;
                var n = try Number.integer(a, 0);
                if (text.len == 0) break :blk n;
                n.scale = text[text.len - 1];
                const radix = try Number.integer(a, 100);
                var i = text.len - 1;
                while (i != 0) {
                    i -= 1;
                    try n.mantissa.mul(&n.mantissa, &radix.mantissa);
                    try n.mantissa.addScalar(&n.mantissa, text[i]);
                }
                break :blk n;
            },
            .array => error.ExpectedNumber,
        };
    }
};

fn numericBlock(text: Str) bool {
    for (text) |b| if (b > 99) return false;
    return true;
}

// P and Y view numbers as little-endian base-100 digits followed by
// the scale. chsign in dc.c uses radix complement with a -1 sign byte.
fn numberBlock(a: Allocator, n: Number) !Str {
    if (n.mantissa.eqlZero()) return a.dupe(u8, &.{@truncate(n.scale)});
    const digits = try n.mantissa.toConst().abs().toStringAlloc(a, 10, .lower);
    const bytes = try a.alloc(u8, (digits.len + 1) / 2 + 2);
    var len: usize = 0;
    var carry: u8 = 0;
    var i = digits.len;
    while (i != 0) {
        const end = i;
        i -|= 2;
        var d: u8 = digits[end - 1] - '0';
        if (end - i == 2) d += (digits[i] - '0') * 10;
        if (!n.mantissa.isPositive()) {
            d = 100 - d - carry;
            carry = @intFromBool(d != 100);
            if (d == 100) d = 0;
            if (d == 99 and i == 0) break;
        }
        bytes[len] = d;
        len += 1;
    }
    if (!n.mantissa.isPositive()) {
        bytes[len] = 0xff;
        len += 1;
    }
    bytes[len] = @truncate(n.scale);
    return bytes[0 .. len + 1];
}

fn valueBlock(a: Allocator, v: Value) !Str {
    return switch (v) {
        .text => |s| s,
        .number => |n| numberBlock(a, n),
        .array => error.ExpectedNumber,
    };
}

// Track persistent value blocks, excluding per-command scratch space.
// Storage sizes describe Zig's limbs, strings and array entries.
const Stats = struct {
    all: usize = 0,
    rel: usize = 0,
    headers: usize = 0,
    bytes: usize = 0,
    longest: usize = 0,
    active: usize = 0,
    maxsize: usize = 0,
    recent: struct { all: usize = 0, rel: usize = 0, copy: usize = 0, more: usize = 0, bytes: usize = 0 } = .{},

    fn account(stats: *Stats, v: Value, adding: bool) void {
        const size = switch (v) {
            .text => |s| s.len,
            .number => |n| std.mem.sliceAsBytes(n.mantissa.limbs).len,
            .array => |items| blk: {
                var it = items.valueIterator();
                while (it.next()) |item| stats.account(item.*, adding);
                break :blk @sizeOf(@TypeOf(items));
            },
        };
        if (adding) {
            stats.all += 1;
            stats.recent.all += 1;
            stats.bytes += size;
            stats.recent.bytes += size;
            stats.longest = @max(stats.longest, size);
            stats.active = @max(stats.active, stats.all - stats.rel);
            stats.maxsize = @max(stats.maxsize, stats.bytes);
        } else {
            stats.rel += 1;
            stats.recent.rel += 1;
            stats.bytes -= size;
        }
    }
};

// dc's readc pops exhausted macro blocks while scanning a token. Only
// the outer command loop stops at the end of the current block.
const Input = struct {
    reader: *Io.Reader,
    parent: ?*const Input = null,
    depth: usize = 0,

    fn source(in: *const Input) *Io.Reader {
        var frame = in;
        while (frame.reader.bufferedLen() == 0) {
            frame = frame.parent orelse break;
        }
        return frame.reader;
    }

    fn takeByte(in: *const Input) !u8 {
        return in.source().takeByte();
    }
};

const Stack = std.ArrayList(Value);
pub const Machine = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    tail_call: ?[]u8 = null,
    gpa: Allocator,
    stdin: *Io.Reader,
    out: *Io.Writer,
    stack: Stack = .empty,
    registers: [256]Stack = @splat(.empty),
    input_base: ?Number = null,
    output_base: i32 = 10,
    scale: usize = 0,
    quit: usize = 0,
    stats: Stats = .{},

    fn dump(m: *Machine, a: Allocator) !void {
        const block = try valueBlock(a, try m.top());
        // The block is reconstructed, so print its stack index and relative
        // cursors instead of exposing addresses of transient storage.
        try m.out.print("stk {x} rd 0 wt {x} beg 0 last {x}\n", .{ m.stack.items.len - 1, block.len, block.len });
        for (block) |byte| try m.out.print("{d} ", .{@as(i8, @bitCast(byte))});
        const s = &m.stats;
        try m.out.print("\nall {d} rel {d} headmor {d}\nnbytes {d}\n", .{ s.all, s.rel, s.headers, s.bytes });
        try m.out.print("longest {d} active {d} maxsize {d}\n", .{ s.longest, s.active, s.maxsize });
        try m.out.print("new all {d} rel {d} copy {d} more {d} lbytes {d}\n", .{ s.recent.all, s.recent.rel, s.recent.copy, s.recent.more, s.recent.bytes });
        s.recent = .{};
    }

    fn release(m: *Machine, v: *Value) void {
        m.stats.account(v.*, false);
        v.dispose(m.gpa);
    }

    fn reserve(m: *Machine, stack: *Stack) !void {
        if (stack.items.len == stack.capacity) {
            try stack.ensureUnusedCapacity(m.gpa, 1);
            m.stats.headers += 1;
            m.stats.recent.more += 1;
        }
    }

    fn clear(m: *Machine, stack: *Stack) void {
        for (stack.items) |*v| m.release(v);
        stack.clearRetainingCapacity();
    }

    pub fn deinit(m: *Machine) void {
        if (m.input_base) |*base| base.deinit();
        m.clear(&m.stack);
        m.stack.deinit(m.gpa);
        for (&m.registers) |*r| {
            m.clear(r);
            r.deinit(m.gpa);
        }
    }

    fn push(m: *Machine, v: Value) !void {
        try m.reserve(&m.stack);
        const copy = try v.clone(m.gpa);
        m.stats.account(copy, true);
        m.stack.appendAssumeCapacity(copy);
    }
    fn duplicate(m: *Machine, v: Value) !void {
        try m.push(v);
        m.stats.recent.copy += 1;
    }
    fn integer(m: *Machine, a: Allocator, n: anytype) !void {
        try m.push(.{ .number = try Number.integer(a, n) });
    }
    fn top(m: *Machine) !Value {
        return m.stack.getLastOrNull() orelse error.Empty;
    }
    fn pop(m: *Machine, a: Allocator) !Value {
        var v = m.stack.pop() orelse return error.Empty;
        defer m.release(&v);
        return v.clone(a);
    }
    fn popInt(m: *Machine, a: Allocator) !Number {
        const n = try (try m.pop(a)).num(a);
        return n.scaleInteger(a);
    }
    fn pair(m: *Machine, a: Allocator) ![2]Number {
        if (m.stack.items.len < 2) return error.Empty;
        const b = try (try m.pop(a)).num(a);
        const left = try (try m.pop(a)).num(a);
        return .{ left, b };
    }

    fn print(m: *Machine, a: Allocator, v: Value) !void {
        switch (v) {
            .text => |s| {
                // dcprint compares signed chars, then uses a separate %c
                // per byte. lib9 drops incomplete runes in each such call.
                for (s) |c| if (c > 99 and c < 128) {
                    for (s) |b| if (b < 128) try m.out.writeByte(b);
                    return m.out.writeByte('\n');
                };
                if (m.output_base == 10) return Number.printDecimalBlock(a, m.out, s);
                if (numericBlock(s)) return (try v.num(a)).print(a, m.out, m.output_base, m.scale);
                try m.out.print("{s}\n", .{s});
            },
            .array => return error.ExpectedNumber,
            .number => |n| try n.print(a, m.out, m.output_base, m.scale),
        }
    }

    fn number(m: *Machine, a: Allocator, in: *const Input, c: u8) !void {
        var s: std.ArrayList(u8) = .empty;
        try s.append(a, c);
        var dot = c == '.';
        while (in.source().peekByte()) |b| {
            if (b == '\\') {
                in.source().toss(1);
                _ = try in.takeByte();
                continue;
            }
            if (b == '.' and !dot) dot = true else if (!(std.ascii.isDigit(b) or (b >= 'A' and b <= 'F'))) break;
            try s.append(a, b);
            in.source().toss(1);
        } else |err| if (err != error.EndOfStream) return err;
        const radix = m.input_base orelse try Number.integer(a, 10);
        try m.push(.{ .number = try Number.parseRadix(a, s.items, radix.mantissa) });
    }

    fn string(m: *Machine, a: Allocator, in: *const Input) !void {
        var depth: usize = 0;
        var s: std.ArrayList(u8) = .empty;
        while (true) {
            const c = try in.takeByte();
            if (c == ']') {
                if (depth == 0) break;
                depth -= 1;
            } else if (c == '[') depth += 1;
            try s.append(a, c);
        }
        try m.push(.{ .text = s.items });
    }

    // Both l and a successful comparison call load in dc.c. The first
    // 23 registers are reserved for bc functions. The fallback macro
    // clears the arguments, returns zero and unwinds one call.
    fn load(m: *Machine, a: Allocator, key: u8) !void {
        if (m.registers[key].getLastOrNull()) |v| return m.duplicate(v);
        if (key > 0o26) return m.integer(a, 0);
        try m.out.print("function {c} undefined\n", .{key + ('a' - 1)});
        try m.push(.{ .text = "c0 1Q" });
    }

    fn register(m: *Machine, a: Allocator, cmd: u8, in: *const Input) !void {
        // Validate operands before consuming the register name. On failure
        // the next input byte remains a command.
        if ((cmd == 's' or cmd == 'S') and m.stack.items.len == 0)
            return m.out.writeAll(if (cmd == 's') "save:args\n" else "save: args\n");
        var slot: u16 = undefined;
        if (cmd == ':' or cmd == ';') {
            const index = try m.popInt(a);
            if (!index.mantissa.isPositive()) return m.out.writeAll("neg index\n");
            slot = index.mantissa.toInt(u11) catch return m.out.writeAll("index too big\n");
        }
        const key = try registerKey(in);
        const r = &m.registers[key];
        switch (cmd) {
            's', 'S' => {
                if (cmd == 's') if (r.pop()) |v| {
                    var old = v;
                    m.release(&old);
                };
                try m.reserve(r);
                r.appendAssumeCapacity(m.stack.pop().?);
            },
            'l' => try m.load(a, key),
            'L' => {
                try m.reserve(&m.stack);
                m.stack.appendAssumeCapacity(r.pop() orelse return m.out.writeAll("L?\n"));
            },
            ':', ';' => {
                if (cmd == ';') {
                    if (r.getLastOrNull()) |v| {
                        if (v == .array) if (v.array.get(slot)) |item| return m.duplicate(item);
                    }
                    return m.integer(a, 0);
                }
                if (try m.top() == .array) return error.ExpectedNumber;
                if (r.items.len == 0) {
                    try m.reserve(r);
                    r.appendAssumeCapacity(.{ .array = .empty });
                    m.stats.account(r.items[0], true);
                }
                const v = &r.items[r.items.len - 1];
                if (v.* != .array) {
                    m.release(v);
                    v.* = .{ .array = .empty };
                    m.stats.account(v.*, true);
                }
                const entry = try v.array.getOrPut(m.gpa, slot);
                if (entry.found_existing) m.release(entry.value_ptr);
                entry.value_ptr.* = m.stack.pop().?;
            },
            else => unreachable,
        }
    }

    fn registerKey(in: *const Input) !u8 {
        const c = try in.takeByte();
        if (c != '<') return c;
        var n: u8 = 0;
        while (true) {
            const d = try in.takeByte();
            if (d == '>') return n;
            // getstk accumulates every byte up to '>'; register callers
            // mask the result to eight bits.
            n = n *% 10 +% d -% '0';
        }
    }

    fn executeTop(m: *Machine, a: Allocator, in: *const Input) !void {
        // x reads the whole block, including a number's scale byte.
        const v = try m.pop(a);
        try m.macro(try valueBlock(a, v), in, true);
    }

    fn macro(m: *Machine, block: Str, caller: *const Input, tail: bool) anyerror!void {
        const depth = caller.depth;
        // A final conditional call is dc's loop instruction. Reuse its frame
        // so a bc while loop can run for more than the maximum nesting depth.
        if (tail and depth != 0 and caller.reader.bufferedLen() == 0) {
            m.tail_call = try m.gpa.dupe(u8, block);
            return;
        }
        if (depth >= 100) return m.out.writeAll("nesting depth\n");
        var source = block;
        var owned: ?[]u8 = null;
        defer if (owned) |s| m.gpa.free(s);
        while (true) {
            var reader = Io.Reader.fixed(source);
            try m.execute(&reader, caller);
            const next = m.tail_call orelse return;
            m.tail_call = null;
            if (owned) |s| m.gpa.free(s);
            source = next;
            owned = next;
        }
    }

    pub fn program(m: *Machine, code: Str) !void {
        var reader = Io.Reader.fixed(code);
        try m.execute(&reader, null);
    }

    // The input file and stdin form one stream, even in the middle of
    // a token. A '?' issued while the file is active reads stdin directly.
    // Once the file ends it must use the joined reader's buffered bytes.
    const FileThenStdin = struct {
        file: ?*Io.Reader,
        stdin: *Io.Reader,
        machine: *Machine,
        interface: Io.Reader,

        fn stream(reader: *Io.Reader, writer: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
            const self: *FileThenStdin = @fieldParentPtr("interface", reader);
            if (self.file) |file| {
                return file.stream(writer, limit) catch |err| {
                    if (err != error.EndOfStream) return err;
                    self.file = null;
                    self.machine.stdin = reader;
                    return self.stdin.stream(writer, limit);
                };
            }
            return self.stdin.stream(writer, limit);
        }
    };

    fn executeFile(m: *Machine, file: *Io.Reader) !void {
        var buf: [8192]u8 = undefined;
        var input = FileThenStdin{
            .file = file,
            .stdin = m.stdin,
            .machine = m,
            .interface = .{ .buffer = &buf, .vtable = &.{ .stream = FileThenStdin.stream }, .seek = 0, .end = 0 },
        };
        defer m.stdin = input.stdin;
        try m.execute(&input.interface, null);
    }

    fn question(m: *Machine, a: Allocator, in: *const Input) !void {
        var line: std.ArrayList(u8) = .empty;
        while (try m.stdin.peekByte() == '!') {
            m.stdin.toss(1);
            try m.command(a, &.{ .reader = m.stdin, .depth = in.depth }, '!');
        }
        try line.append(a, try m.stdin.takeByte());
        while (true) {
            const c = try m.stdin.takeByte();
            if (c == '\n') break;
            try line.append(a, c);
            if (c == '\\') try line.append(a, try m.stdin.takeByte());
        }
        try m.macro(line.items, in, false);
    }

    // X, Z and z keep an explicit units digit even for zero. A later
    // Z or Y can distinguish that block from an ordinary numeric zero.
    fn measure(m: *Machine, a: Allocator, cmd: u8) !void {
        if (cmd == 'z') {
            const depth = m.stack.items.len;
            if (depth < 100) return m.push(.{ .text = &.{ @intCast(depth), 0 } });
            return m.integer(a, depth);
        }
        const block = try valueBlock(a, try m.pop(a));
        if (cmd == 'X') return m.push(.{ .text = &.{ if (block.len == 0) 0xff else block[block.len - 1], 0 } });
        if (block.len == 0) return m.push(.{ .text = &.{ 0xfe, 0 } });

        // Z inspects signed base-100 digits, ignoring the scale byte.
        // With a sign byte, dc.c adjusts for the preceding complement
        // digit, even when that differs from the printed decimal width.
        const digits: []const i8 = @ptrCast(block[0 .. block.len - 1]);
        var n = digits.len * 2;
        if (digits.len != 0) {
            const leading = digits[digits.len - 1];
            if (leading < 0) {
                n -= 2;
                if (digits.len == 1 or digits[digits.len - 2] == 0)
                    n += 1
                else if (digits[digits.len - 2] > 90)
                    n -= 1;
            } else if (leading < 10) n -= 1;
        }
        if (n >= 100) return m.push(.{ .text = &.{ @intCast(n % 100), @truncate(n / 100), 0 } });
        try m.push(.{ .text = &.{ @intCast(n), 0 } });
    }

    // dscale puts the original divisor or dividend back when it is
    // zero, preserving both the scale and any explicit zero digit.
    fn divide(m: *Machine, a: Allocator, op: u8) !void {
        if (m.stack.items.len < 2) return error.Empty;
        const rhs = try (try m.top()).num(a);
        if (rhs.mantissa.eqlZero()) {
            var dividend = m.stack.orderedRemove(m.stack.items.len - 2);
            m.release(&dividend);
            return error.DivZero;
        }
        var divisor = m.stack.pop().?;
        defer m.release(&divisor);
        const lhs = try (try m.top()).num(a);
        if (lhs.mantissa.eqlZero()) return;
        // Keep both operands' limbs alive until the calculation completes.
        const result = try lhs.binary(a, op, rhs, m.scale);
        var dividend = m.stack.pop().?;
        m.release(&dividend);
        try m.push(.{ .number = result });
    }

    fn raise(m: *Machine, a: Allocator) !void {
        const exponent = try m.pop(a);
        // dc removes the scale before looking for the base. On underflow
        // it restores only the remaining bytes of the exponent.
        const fractional = switch (exponent) {
            .number => |n| n.scale != 0,
            .text => |s| s.len == 0 or s[s.len - 1] != 0,
            .array => return error.ExpectedNumber,
        };
        if (fractional) return error.FractionalExponent;
        if (m.stack.items.len == 0) {
            const block = try valueBlock(a, exponent);
            try m.push(.{ .text = block[0 .. block.len - 1] });
            return error.Empty;
        }
        var exp = try exponent.num(a);
        const negative = !exp.mantissa.isPositive();
        exp.mantissa.abs();
        const base = try (try m.pop(a)).num(a);
        const power = try base.binary(a, '^', exp, m.scale);
        // For negative powers dc goes through the ordinary division path,
        // leaving the truncated power on the stack if it became zero.
        if (negative) try m.integer(a, 1);
        try m.push(.{ .number = power });
        if (negative) try m.divide(a, '/');
    }

    // subt negates its first operand before checking for a second.
    fn negateTop(m: *Machine, a: Allocator) !void {
        var n = try (try m.pop(a)).num(a);
        if (!n.mantissa.eqlZero()) n.mantissa.negate();
        try m.push(.{ .number = n });
    }

    fn command(m: *Machine, a: Allocator, in: *const Input, cmd: u8) anyerror!void {
        switch (cmd) {
            ' ', '\n' => {},
            '0'...'9', 'A'...'F', '.', '_' => try m.number(a, in, cmd),
            '/', '%' => try m.divide(a, cmd),
            '^' => try m.raise(a),
            '+', '-', '*' => {
                if (cmd == '-' and m.stack.items.len == 1) {
                    try m.negateTop(a);
                    return error.Empty;
                }
                const pair_ = try m.pair(a);
                const result = try pair_[0].binary(a, cmd, pair_[1], m.scale);
                try m.push(.{ .number = result });
            },
            'v' => {
                const n = try (try m.pop(a)).num(a);
                try m.push(.{ .number = try n.sqrt(a, m.scale) });
            },
            'z', 'X', 'Z' => try m.measure(a, cmd),
            'i' => {
                const radix = try (try m.popInt(a)).clone(m.gpa);
                if (m.input_base) |*base| base.deinit();
                m.input_base = radix;
            },
            'k' => {
                const n = try m.popInt(a);
                const scale = n.mantissa.toInt(u8) catch return m.out.writeAll("scale too big\n");
                if (scale > 99) return m.out.writeAll("scale too big\n");
                m.scale = scale;
            },
            'o' => {
                const n = try m.popInt(a);
                m.output_base = n.mantissa.toInt(i32) catch return m.out.writeAll("invalid base or scale\n");
            },
            'I' => try m.push(.{ .number = m.input_base orelse try Number.integer(a, 10) }),
            'O' => try m.integer(a, m.output_base),
            'K' => try m.integer(a, m.scale),
            'c' => m.clear(&m.stack),
            'd', 'f', 'p' => {
                const v = m.top() catch return m.out.writeAll("empty stack\n");
                if (cmd == 'd') return m.duplicate(v);
                if (cmd == 'p') return m.print(a, v);
                var i = m.stack.items.len;
                while (i > 0) {
                    i -= 1;
                    try m.print(a, m.stack.items[i]);
                }
            },
            'Y' => try m.dump(a),
            'P' => {
                const v = try m.pop(a);
                const block = try valueBlock(a, v);
                try @import("utf.zig").writeFmtString(m.out, block);
            },
            's', 'S', 'l', 'L', ':', ';' => try m.register(a, cmd, in),
            '[' => try m.string(a, in),
            'x' => try m.executeTop(a, in),
            '?' => try m.question(a, in),
            'q' => m.quit = 2,
            'Q' => {
                // Q consumes the first byte of a block of at most two
                // bytes, including the scale byte, without rescaling it.
                const value = try m.pop(a);
                const count: usize = switch (value) {
                    .number => |n| blk: {
                        const first = n.mantissa.toInt(i32) catch return m.out.writeAll("Q?\n");
                        if (first < -1 or first > 99) return m.out.writeAll("Q?\n");
                        if (first < 0) return m.out.writeAll("neg Q\n");
                        break :blk if (first == 0) n.scale else @intCast(first);
                    },
                    .text => |text| blk: {
                        if (text.len > 2) return m.out.writeAll("Q?\n");
                        if (text.len == 0 or text[0] >= 128) return m.out.writeAll("neg Q\n");
                        break :blk text[0];
                    },
                    .array => return m.out.writeAll("Q?\n"),
                };
                m.quit = @min(count, in.depth);
                for (m.quit..count) |_| try m.out.writeAll("readstk?\n");
            },
            '<', '>', '=', '!' => {
                if (cmd == '!' and std.mem.findScalar(u8, "<>=", try in.reader.peekByte()) == null) {
                    const line = try in.reader.takeDelimiter('\n') orelse "";
                    const code = try a.dupeSentinel(u8, line, 0);
                    _ = @import("rc.zig").run(m.io, m.gpa, m.env, &.{ "-c", code }, m.out) catch |err| {
                        std.debug.print("dc: rc: {s}\n", .{@errorName(err)});
                    };
                    return m.out.writeAll("!\n");
                }
                const op = if (cmd == '!') try in.takeByte() else cmd;
                // cond calls subt before reading a key. On underflow it
                // still enters execute with the remaining block, if any.
                if (m.stack.items.len < 2) {
                    if (m.stack.items.len == 1) try m.negateTop(a);
                    try m.out.writeAll("stack empty\n");
                    return m.executeTop(a, in);
                }
                const key = try registerKey(in);
                const pair_ = try m.pair(a);
                const order = try pair_[1].order(a, pair_[0]);
                const pass = switch (op) {
                    '<' => order == .lt,
                    '>' => order == .gt,
                    else => order == .eq,
                };
                if (pass != (cmd == '!')) {
                    try m.load(a, key);
                    try m.executeTop(a, in);
                }
            },
            else => {
                // sgetc reads signed char from macros. Bgetc reads unsigned
                // bytes from files. The command switch ignores -1.
                const code: i16 = if (in.depth == 0) cmd else @as(i8, @bitCast(cmd));
                if (code != -1) try m.out.print("{o} is unimplemented\n", .{code});
            },
        }
    }

    fn execute(m: *Machine, in: *Io.Reader, parent: ?*const Input) !void {
        const depth = if (parent) |caller| caller.depth + 1 else 0;
        const frame = Input{ .reader = in, .parent = parent, .depth = depth };
        while (m.quit == 0) {
            try m.out.flush();
            const cmd = in.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
            var scratch = std.heap.ArenaAllocator.init(m.gpa);
            defer scratch.deinit();
            m.command(scratch.allocator(), &frame, cmd) catch |err| switch (err) {
                error.EndOfStream => break,
                error.Empty => try m.out.writeAll("stack empty\n"),
                error.ExpectedNumber => try m.out.writeAll("expected number\n"),
                error.DivZero => try m.out.writeAll("divide by 0\n"),
                error.SqrtOfNegativeNumber => try m.out.writeAll("sqrt of neg number\n"),
                error.FractionalExponent => try m.out.writeAll("exp not an integer\n"),
                error.ExponentTooBig, error.TargetTooSmall, error.NegativeIntoUnsigned => try m.out.writeAll("exp too big\n"),
                else => return err,
            };
        }
        if (depth != 0 and m.quit != 0) m.quit -= 1;
    }
};

pub fn run(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var buf: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    var m = Machine{ .io = io, .env = env, .gpa = gpa, .stdin = &stdin.interface, .out = out };
    defer m.deinit();
    var files = args;
    while (files.len > 0 and files[0].len > 1 and files[0][0] == '-') {
        const arg = files[0];
        files = files[1..];
        if (std.mem.eql(u8, arg, "--")) break;
    }
    if (files.len != 0) {
        const file = Io.Dir.cwd().openFile(io, files[0], .{}) catch {
            std.debug.print("dc: can't open file {s}\n", .{files[0]});
            return 1;
        };
        defer file.close(io);
        if ((try file.stat(io)).kind == .directory) {
            std.debug.print("dc: file {s} is a directory\n", .{files[0]});
            return 1;
        }
        var file_buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &file_buf);
        try m.executeFile(&reader.interface);
    } else try m.execute(&stdin.interface, null);
    return 0;
}

test "dc registers, factorial macro, precision and conversions" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("[la1+dsa*pla10>y]sy\n0sa1\nlyx\nc 4k 2vp 1 3/p 0k 16o 255p\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("1\n2\n6\n24\n120\n720\n5040\n40320\n362880\n3628800\n1.4142\n.3333\nff\n", out.written());
}

test "dc extended register numbers, tail calls and rc commands" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("0sa[la1+dsa200><128>]s<128>l<128>xlap\n!x=done; whatis x\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("200\nx=done\n!\n", out.written());
}

test "dc signed radices, zero-padded digits and fractional separators" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("_2o 2p 5p _43p 2k 1.25p _16o .0625p 17o 1.45p _1o 4p 10o _2i 10p 11p 10.1p 10.01p\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings(" -1 00\n 01 00 01\n- -1 00 -1 00 -1 01\n 01.-1 -1 \n.-01 -01 \n 01.07 11 \ndddd\n-2\n-1\n-2.5\n-1.75\n", out.written());
}

test "dc raw byte blocks use base-100 digits and a scale byte" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("[AB]Xp[AB]Zp[AB]p[12]1+p[]Xp[]Zp[echo]Zp[echo]Xp[abcd]p _65P12.345P_1234567P0.01P123456789123456789123P\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("66\n2\n.000000000000000000000000000000000000000000000000000000000000000065\n1.00000000000000000000000000000000000000000000000049\n-1\n-2\n6\no\x00\nabcd\n#-\x17\x01\x03!6Lb\x01\x02\x17[N8\"\x0cYC-\x17\x01", out.written());
}

test "dc switches files within tokens and reads continued input from question" {
    const gpa = std.testing.allocator;
    var file = Io.Reader.fixed("?p 1");
    var in = Io.Reader.fixed("12\\\n34\n23p?45\\\n67p\n?89p");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.executeFile(&file);
    try std.testing.expectEqualStrings("1234\n123\n4567\n", out.written());
}

test "dc validates register operands before reading keys and unwinds available macro frames" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("3-fcs3pcS4pc_1;5pc2048:6pc\n100Q2p _1Q3p _2Q4p [2Q2p]x3p [[3Q2p]x4p]x5p\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("stack empty\n-3\nsave:args\n3\nsave: args\n4\nneg index\n5\nindex too big\n6\n" ++
        "Q?\n2\nneg Q\n3\nQ?\n4\nreadstk?\n3\nreadstk?\n5\n", out.written());
}

test "dc scans numbers and register names across nested macro and prompt boundaries" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("[12]x3p [[1]x2]x3p [[1]x]x3p [1.]x34p [4s]xa la p 3sa[[l]x]xap 3sa[[l]xa]xp 3sa[l<9]x7>p\n?12\n34p\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("123\n123\n13\n1.34\n4\n3\n3\n3\n1234\n", out.written());
}

test "dc Y preserves the stack and resets only interval statistics" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("Y _101.00YYpc [é]dYc 7sa 1 0:a 2 0:a lac Lac");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    const output = out.written();
    try std.testing.expect(std.mem.startsWith(u8, output, "stack empty\nstk "));
    try std.testing.expectEqual(2, std.mem.count(u8, output, "\n0 99 98 -1 2 \nall 1 rel 0 "));
    try std.testing.expect(std.mem.indexOf(u8, output, "new all 0 rel 0 copy 0 more 0 lbytes 0\n-101.00\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\n-61 -87 \n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "new all 2 rel 1 copy 1 ") != null);
    try std.testing.expectEqual(m.stats.all, m.stats.rel);
    try std.testing.expectEqual(0, m.stats.bytes);
}

test "dc p and f use signed bytes while P formats a whole string" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("[é]pfP[héllo]pP[\x80\x83d]pP[\x00\x00\x00]p");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("--10-950./\n--10-950./\néhllo\nhéllod\n��d000\n", out.written());
}

test "dc loads undefined functions and executes signed macro bytes" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("4l<1>xf 4 1 1=<22>f c 7 1 1=ap c 3 50xf c _1x é[é]x[\xff]x\xff\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("function a undefined\n0\nfunction v undefined\n0\n0 is unimplemented\n7\n" ++
        "0 is unimplemented\n2\n3\n0 is unimplemented\n303 is unimplemented\n251 is unimplemented\n" ++
        "-75 is unimplemented\n-127 is unimplemented\n377 is unimplemented\n", out.written());
}

test "dc digit counts retain signed block widths and square roots preserve zero scale" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("zZp 0ZZp 0XZp 5k0vXp 0.00vXp _901Zp _999Zp _1000Zp [é]Zp [x]ZZp []ZZp []Z1+p []X1+p\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("1\n1\n1\n0\n2\n4\n4\n4\n1\n1\n1\n-1\n0\n", out.written());
}

test "dc strips exponent scales before underflow and keeps zero division blocks" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("3^fc 1234^fc 0^fc 3.0^fc 3 1.5^fc 4k0.00 3/Xpc 0 3%Xpc 0Z 3/Zpc .01 _3^Xpc 0.0 _2^Xpc 9999999999999999999999999k Kp\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("stack empty\n0\nstack empty\n.000000000034\nstack empty\n0\n" ++
        "exp not an integer\nempty stack\nexp not an integer\n3\n2\n0\n1\n" ++
        "divide by 0\n4\ndivide by 0\n2\nscale too big\n4\n", out.written());
}

test "dc uses arbitrary precision input radices and signed base-100 scale removal" {
    const gpa = std.testing.allocator;
    var in = Io.Reader.fixed("4294967296i Ip 12p 1.2p c Ai _4294967296i Ip 10p 1.2p c Ai " ++
        "999999999999999999999999i Ip 11p c Ai _.01i Ip Ai _.02i Ip Ai _2.900i Ip Ai _2.999i Ip Ai _2.99i Ip Ai " ++
        "999999999999999999999999;3p _999999999999999999999999;4p\n");
    var out = Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    var m = Machine{ .io = std.testing.io, .env = &std.process.Environ.Map.init(gpa), .gpa = gpa, .stdin = &in, .out = &out.writer };
    defer m.deinit();
    try m.execute(&in, null);
    try std.testing.expectEqualStrings("4294967296\n4294967298\n1.0\n-4294967296\n-4294967296\n0.9\n" ++
        "999999999999999999999999\n1000000000000000000000000\n0\n-1\n-2\n-3\n-3\nindex too big\n3\nneg index\n4\n", out.written());
}
