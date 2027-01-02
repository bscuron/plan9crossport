const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const regexp = @import("regexp.zig");
const awkio = @import("awkio.zig");
const syntax = @import("awkparse.zig");
const Node = syntax.Node;
const eq = syntax.eq;
const oneOf = syntax.oneOf;
const Format = @import("floatfmt.zig").Format;
const awkfloat = @import("awkfloat.zig");
const Str = []const u8;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;

fn integer(n: f64) i64 {
    if (!std.math.isFinite(n)) return 0;
    if (n >= 0x1p63) return std.math.maxInt(i64);
    if (n < -0x1p63) return std.math.minInt(i64);
    return @intFromFloat(n);
}

fn natural(n: f64) usize {
    return @intCast(@max(0, integer(n)));
}

// run.c ipow rounds x * half before multiplying by half again for an
// odd exponent. Reassociating those operations changes printed digits.
fn integerPower(x: f64, n: u32) f64 {
    if (n == 0) return 1;
    const half = integerPower(x, n / 2);
    return if (n % 2 == 0) half * half else x * half * half;
}

fn power(x: f64, y: f64) f64 {
    if (y >= 0 and y == @trunc(y)) {
        // The pinned C build converts exponents to signed int before
        // ipow, where nonpositive results return the identity.
        if (y >= 0x1p31) return 1;
        return integerPower(x, @intFromFloat(y));
    }
    const result = std.math.pow(f64, x, y);
    if (std.math.isNan(result) and x < 0 and std.math.isFinite(y)) return -std.math.nan(f64);
    return result;
}

const Value = struct {
    text: ?Str = null,
    numeric: bool = true,
    number: f64 = 0,

    fn num(n: f64) Value {
        return .{ .number = n };
    }
    fn count(n: usize) Value {
        return num(@floatFromInt(n));
    }
    fn boolean(b: bool) Value {
        return num(if (b) 1 else 0);
    }
    fn string(s: Str) Value {
        var v = input(s);
        v.numeric = false;
        return v;
    }
    fn input(s: Str) Value {
        // atof consumes a numeric prefix. is_number additionally checks
        // that strtod consumed all but trailing spaces, tabs and newlines.
        const body = std.mem.trimStart(u8, s, &std.ascii.whitespace);
        const neg = body.len != 0 and body[0] == '-';
        const unsigned = if (neg or (body.len != 0 and body[0] == '+')) body[1..] else body;
        if (std.ascii.startsWithIgnoreCase(unsigned, "nan")) {
            return .{ .text = s, .number = std.math.nan(f64), .numeric = std.mem.trimStart(u8, unsigned[3..], " \t\n").len == 0 };
        }
        if (std.ascii.startsWithIgnoreCase(unsigned, "inf")) {
            const value = std.math.inf(f64);
            const tail = if (std.ascii.startsWithIgnoreCase(unsigned, "infinity")) unsigned[8..] else unsigned[3..];
            return .{ .text = s, .number = if (neg) -value else value, .numeric = neg and std.mem.trimStart(u8, tail, " \t\n").len == 0 };
        }
        const token = @import("atof.zig").prefix(body, true);
        const number = std.fmt.parseFloat(f64, token) catch return .{ .text = s, .numeric = false };
        var numeric = std.math.isFinite(number) and std.mem.trimStart(u8, body[token.len..], " \t\n").len == 0;
        if (numeric and @abs(number) < std.math.floatMin(f64)) {
            // Distinguish zero from underflow of a nonzero significand.
            const hex = std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, token, "+-"), "0x");
            const end = std.mem.findAny(u8, token, if (hex) "pP" else "eE") orelse token.len;
            numeric = std.mem.findAny(u8, token[0..end], "123456789abcdefABCDEF") == null;
        }
        return .{ .text = s, .numeric = numeric, .number = number };
    }
    fn truth(v: Value) bool {
        return if (v.numeric) v.number != 0 else v.text.?.len != 0;
    }
    fn str(v: Value, a: Allocator) !Str {
        if (v.text) |s| return s;
        const integral = v.number == @trunc(v.number);
        if (integral and @abs(v.number) <= 0x1p53) return std.fmt.allocPrint(a, "{d}", .{v.number});
        var buf: [600]u8 = undefined;
        const digits = try awkfloat.render(.{ .precision = if (integral) 30 else 6 }, &buf, @abs(v.number));
        return std.fmt.allocPrint(a, "{s}{s}", .{ if (std.math.signbit(v.number)) "-" else "", digits });
    }
};

const Table = std.StringHashMapUnmanaged(Value);
// for (k in a) exposes tran.c's bucket order, including the reversal
// of chains each time the table grows. Only awk arrays need this order.
const Array = struct {
    const Cell = struct { key: Str, value: Value, next: ?*Cell };
    buckets: []?*Cell = &.{},
    count: usize = 0,

    fn hash(key: Str, size: usize) usize {
        var code: u32 = 0;
        for (key) |c| {
            const byte: i8 = @bitCast(c);
            code = code *% 31 +% @as(u32, @bitCast(@as(i32, byte)));
        }
        return code % size;
    }

    fn grow(t: *Array, a: Allocator) !void {
        const buckets = try a.alloc(?*Cell, if (t.buckets.len == 0) 50 else t.buckets.len * 4);
        @memset(buckets, null);
        for (t.buckets) |head| {
            var item = head;
            while (item) |cell| {
                item = cell.next;
                const i = hash(cell.key, buckets.len);
                cell.next = buckets[i];
                buckets[i] = cell;
            }
        }
        a.free(t.buckets);
        t.buckets = buckets;
    }

    fn link(t: *Array, key: Str) *?*Cell {
        var ptr = &t.buckets[hash(key, t.buckets.len)];
        while (ptr.*) |cell| {
            if (eq(key, cell.key)) break;
            ptr = &cell.next;
        }
        return ptr;
    }

    fn getPtr(t: *Array, key: Str) ?*Value {
        if (t.count == 0) return null;
        const cell = t.link(key).* orelse return null;
        return &cell.value;
    }

    fn set(t: *Array, a: Allocator, key: Str, v: Value) !void {
        var stored = v;
        if (v.text) |s| stored.text = try a.dupe(u8, s);
        errdefer if (stored.text) |s| a.free(s);
        if (t.getPtr(key)) |old| {
            if (old.text) |s| a.free(s);
            old.* = stored;
            return;
        }
        if (t.count == 2 * t.buckets.len) try t.grow(a);
        const i = hash(key, t.buckets.len);
        const cell = try a.create(Cell);
        errdefer a.destroy(cell);
        cell.* = .{ .key = try a.dupe(u8, key), .value = stored, .next = t.buckets[i] };
        t.buckets[i] = cell;
        t.count += 1;
    }

    fn unlink(t: *Array, a: Allocator, ptr: *?*Cell) void {
        const cell = ptr.* orelse return;
        ptr.* = cell.next;
        if (cell.value.text) |s| a.free(s);
        a.free(cell.key);
        a.destroy(cell);
        t.count -= 1;
    }
    fn clear(t: *Array, a: Allocator) void {
        for (t.buckets) |*head| while (head.* != null) t.unlink(a, head);
        a.free(t.buckets);
        t.* = .{};
    }
};

const Variables = struct {
    // Array parameters name the caller's storage. Storing the owner and key
    // keeps references valid when a nested call grows the caller's table.
    const Alias = struct { owner: *Variables, name: Str };
    variables: Table = .empty,
    aliases: std.StringHashMapUnmanaged(Alias) = .empty,
    arrays: std.StringHashMapUnmanaged(Array) = .empty,

    fn deinit(v: *Variables, a: Allocator) void {
        v.aliases.deinit(a);
        clear(a, &v.variables);
        var it = v.arrays.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            entry.value_ptr.clear(a);
        }
        v.arrays.deinit(a);
    }

    fn clear(a: Allocator, t: *Table) void {
        var it = t.iterator();
        while (it.next()) |entry| {
            a.free(entry.key_ptr.*);
            if (entry.value_ptr.text) |s| a.free(s);
        }
        t.deinit(a);
        t.* = .empty;
    }

    fn set(a: Allocator, t: *Table, key: Str, value: Value) !void {
        var stored = value;
        if (value.text) |s| stored.text = try a.dupe(u8, s);
        errdefer if (stored.text) |s| a.free(s);
        if (t.getPtr(key)) |old| {
            if (old.text) |s| a.free(s);
            old.* = stored;
        } else {
            const copy = try a.dupe(u8, key);
            errdefer a.free(copy);
            try t.put(a, copy, stored);
        }
    }

    fn arrayLength(v: *Variables, name: Str) ?usize {
        if (v.aliases.get(name)) |alias| return alias.owner.arrayLength(alias.name);
        const table = v.arrays.getPtr(name) orelse return null;
        return table.count;
    }

    fn array(v: *Variables, a: Allocator, name: Str) !*Array {
        if (v.aliases.get(name)) |alias| return alias.owner.array(a, alias.name);
        if (v.arrays.getPtr(name)) |arr| return arr;
        const key = try a.dupe(u8, name);
        errdefer a.free(key);
        try v.arrays.put(a, key, .{});
        return v.arrays.getPtr(name).?;
    }
};

const Flow = enum { normal, stop, skip, nextfile, leave, again, returned };
const Engine = struct {
    io: Io,
    gpa: Allocator,
    scratch: Allocator,
    out: *Io.Writer,
    program: syntax.Program,
    streams: awkio.Streams,
    safe: bool = false,
    embedded: ?Embedded = null,
    last_line: usize = 1,
    arg_index: usize = 1,
    input_started: bool = false,
    input: ?Io.File.Reader = null,
    stdin: bool = false,
    stdin_reader: ?Io.File.Reader = null,
    stdin_buf: [8192]u8 = undefined,
    input_buf: [8192]u8 = undefined,
    // readrec retains FS for later resplitting of $0. Before any input
    // has been read, even in BEGIN, the saved separator is a space.
    input_fs: [100]u8 = [_]u8{' '} ++ @as([99]u8, @splat(0)),
    globals: Variables = .{},
    literals: Table = .empty,
    locals: ?*Variables = null,
    fields: std.ArrayList(Value) = .empty,
    record_dirty: bool = false,
    returned: Value = .{ .text = "" },
    depth: usize = 0,
    status: u8 = 0,
    seed: u64 = 1,
    patterns: [16]?Pattern = @splat(null),
    evict: usize = 0,
    const Pattern = struct {
        source: Str,
        matcher: regexp.Matcher,

        fn deinit(p: *Pattern, a: Allocator) void {
            a.free(p.source);
            p.matcher.deinit();
        }
    };

    // A pattern can come from the current record, so retain an owned copy.
    // Acquire the matcher after evaluating arguments that can evict entries.
    fn compiled(e: *Engine, pat: Str) !*regexp.Matcher {
        for (&e.patterns) |*slot| {
            if (slot.*) |*p| {
                if (eq(p.source, pat)) return &p.matcher;
            } else break;
        }
        const source = try e.gpa.dupe(u8, pat);
        errdefer e.gpa.free(source);
        const translated = syntax.regexSource(e.scratch, pat) catch |err| switch (err) {
            error.PatternTooLong => return e.runtimeErrorAt(e.last_line, "regular expression too big", .{}),
            else => return err,
        };
        var message: Str = undefined;
        const matcher = regexp.Matcher.initDiagnostic(e.gpa, translated, .{ .libregexp = true }, &message) catch |err| {
            if (err == error.OutOfMemory) return err;
            return e.runtimeErrorAt(e.last_line, "{s}", .{message});
        };
        const slot = &e.patterns[e.evict];
        e.evict = (e.evict + 1) % e.patterns.len;
        if (slot.*) |*p| p.deinit(e.gpa);
        slot.* = .{ .source = source, .matcher = matcher };
        return &slot.*.?.matcher;
    }

    fn scope(e: *Engine, name: Str) *Variables {
        if (e.locals) |v| if (v.variables.contains(name)) return v;
        return &e.globals;
    }
    fn get(e: *Engine, name: Str) Value {
        return e.scope(name).variables.get(name) orelse .{ .text = "" };
    }
    fn setting(e: *Engine, name: Str) !Str {
        return e.get(name).str(e.scratch);
    }
    fn set(e: *Engine, name: Str, value: Value) !void {
        try Variables.set(e.gpa, &e.scope(name).variables, name, value);
    }
    fn array(e: *Engine, name: Str) !*Array {
        return e.scope(name).array(e.gpa, name);
    }
    fn copy(e: *Engine, value: Value) !Value {
        var result = value;
        if (value.text) |s| result.text = try e.scratch.dupe(u8, s);
        return result;
    }
    fn field(e: *Engine, n: usize) !Value {
        if (n == 0 and e.record_dirty) try e.rebuild();
        return if (n < e.fields.items.len) e.fields.items[n] else .{ .text = "" };
    }
    fn record(e: *Engine) !Str {
        return (try e.field(0)).text orelse "";
    }
    fn fieldString(e: *Engine, n: usize) anyerror!Str {
        if (n == 0) return e.record();
        if (n >= e.fields.items.len) return "";
        const cell = &e.fields.items[n];
        if (cell.text == null) cell.text = try e.convert(cell.*);
        return cell.text.?;
    }
    fn key(e: *Engine, args: []const *Node) !Str {
        var w = Io.Writer.Allocating.init(e.scratch);
        for (args, 0..) |arg, i| {
            if (i > 0) try w.writer.writeAll(try e.setting("SUBSEP"));
            try w.writer.writeAll(try e.string(arg));
        }
        return w.written();
    }
    fn runtimeError(e: *Engine, node: *Node, comptime fmt: Str, args: anytype) error{RuntimeError} {
        return e.runtimeErrorAt(node.line, fmt, args);
    }
    fn runtimeErrorAt(e: *Engine, line: usize, comptime fmt: Str, args: anytype) error{RuntimeError} {
        e.diagnostic(line, fmt, args);
        return error.RuntimeError;
    }
    fn diagnostic(e: *Engine, line: usize, comptime fmt: Str, args: anytype) void {
        std.debug.print("awk: " ++ fmt ++ "\n", args);
        const nr = e.get("NR").number;
        if (nr > 0) {
            const file = e.get("FILENAME").text orelse "";
            if (eq(file, "-")) {
                std.debug.print(" input record number {d}\n", .{integer(nr)});
            } else std.debug.print(" input record {s}:{d}\n", .{ file, integer(e.get("FNR").number) });
        }
        std.debug.print(" source line {d}\n", .{line});
    }

    fn fieldNumber(e: *Engine, node: *Node) anyerror!usize {
        const ref = try e.operand(node.x.?);
        const value = integer(try e.numberOf(ref));
        if (value == 0 and ref != .literal) {
            const text = try e.textOf(ref);
            if (!Value.input(text).numeric) {
                const name = switch (ref) {
                    .name => |name| name,
                    .array => |entry| entry.key,
                    .field => |index| try std.fmt.allocPrint(e.scratch, "{d}", .{index}),
                    else => if (node.x.?.kind == .string) try std.mem.concat(e.scratch, u8, &.{ text, " " }) else "(null)",
                };
                return e.runtimeError(node, "illegal field $({s}), name \"{s}\"", .{ text, name });
            }
        }
        if (value < 0) return e.runtimeError(node, "trying to access field {d}", .{value});
        return @intCast(value);
    }

    // execute() can return a live cell or a temporary. Preserve the
    // resolved subscript across side effects, without retaining pointers
    // into tables or field buffers that a later expression may resize.
    const Operand = union(enum) {
        name: Str,
        field: usize,
        array: struct { name: Str, key: Str },
        literal: Str,
        temporary: Value,
    };

    fn assign(e: *Engine, node: *Node, v: Value) anyerror!void {
        try e.store(try e.operand(node), v);
    }

    fn store(e: *Engine, target: Operand, v: Value) !void {
        switch (target) {
            .name => |name| {
                // Changing NF alone neither discards the existing fields nor
                // invalidates $0. A later field edit uses the current NF.
                if (e.scope(name).arrayLength(name) != null) return e.runtimeErrorAt(e.last_line, "can't assign to {s}; it's an array name.", .{name});
                if (eq(name, "NF") and natural(v.number) > 10000000) return error.FieldTooLarge;
                try e.set(name, v);
            },
            .field => |n| {
                if (n == 0) return e.splitRecord(try e.convert(v));
                if (n > 10000000) return error.FieldTooLarge;
                while (e.fields.items.len <= n) try e.fields.append(e.scratch, .{ .text = "" });
                e.fields.items[n] = v;
                if (n > natural(e.get("NF").number)) try e.set("NF", Value.count(n));
                e.record_dirty = true;
            },
            .array => |entry| try (try e.array(entry.name)).set(e.gpa, entry.key, v),
            else => return error.NotAssignable,
        }
    }
    fn rebuild(e: *Engine) !void {
        // recbld uses OFS and CONVFMT at the first read after an edit.
        const count = natural(e.get("NF").number);
        const separator = try e.setting("OFS");
        var w = Io.Writer.Allocating.init(e.scratch);
        for (0..count) |i| {
            if (i != 0) try w.writer.writeAll(separator);
            try w.writer.writeAll(try e.fieldString(i + 1));
        }
        e.fields.items[0] = Value.string(w.written());
        e.record_dirty = false;
    }
    const SplitMode = enum { record, string, regex };
    fn split(e: *Engine, s: Str, sep: Str, mode: SplitMode) ![]const Value {
        const a = e.scratch;
        const explicit_regex = mode == .regex;
        var parts: std.ArrayList(Value) = .empty;
        if (!explicit_regex and s.len == 0) return parts.items;
        if (!explicit_regex and eq(sep, " ")) {
            var it = std.mem.tokenizeAny(u8, s, " \t\n");
            while (it.next()) |part| try parts.append(a, Value.input(part));
        } else if (!explicit_regex and sep.len == 0) {
            var rest = s;
            while (utf.decode(rest)) |r| {
                try parts.append(a, Value.input(rest[0..r.width]));
                rest = rest[r.width..];
            }
        } else if (!explicit_regex and sep.len == 1) {
            // A single-byte separator also splits embedded newlines.
            var it = std.mem.splitAny(u8, s, &.{ sep[0], '\n' });
            while (it.next()) |part| try parts.append(a, Value.input(part));
        } else {
            const re = try e.compiled(sep);
            var start: usize = 0;
            while (start < s.len) {
                // refldbld restarts the regexp on each record suffix.
                // split() advances within the original string, so ^ only
                // matches its beginning (or a position after a newline).
                const base = if (mode == .record) start else 0;
                const span = (try re.find(s[base..], start - base)) orelse break;
                if (span.start == span.end) break;
                try parts.append(a, Value.input(s[start .. base + span.start]));
                start = base + span.end;
            }
            try parts.append(a, Value.input(s[start..]));
        }
        return parts.items;
    }
    fn splitRecord(e: *Engine, s: Str) !void {
        e.record_dirty = false;
        e.fields = .empty;
        try e.fields.append(e.scratch, Value.input(s));
        try e.fields.appendSlice(e.scratch, try e.split(s, std.mem.sliceTo(&e.input_fs, 0), .record));
        try e.set("NF", Value.count(e.fields.items.len - 1));
    }

    // getsval stores its first conversion in the cell. Later CONVFMT
    // changes apply only to values that have not yet acquired a string.
    // The caller still needs a scratch copy across expression side effects.
    fn cellString(e: *Engine, cell: *Value) !Str {
        if (cell.text) |text| return e.scratch.dupe(u8, text);
        const text = try e.convert(cell.*);
        cell.text = try e.gpa.dupe(u8, text);
        return text;
    }

    fn arrayCell(e: *Engine, name: Str, k: Str) !*Value {
        const t = try e.array(name);
        if (t.getPtr(k)) |v| return v;
        try t.set(e.gpa, k, .{ .text = "" });
        return t.getPtr(k).?;
    }

    fn string(e: *Engine, n: *Node) anyerror!Str {
        e.last_line = n.line;
        return e.textOf(try e.operand(n));
    }

    fn textOf(e: *Engine, ref: Operand) !Str {
        switch (ref) {
            .name => |name| {
                if (e.scope(name).arrayLength(name) != null) return e.runtimeErrorAt(e.last_line, "can't read value of {s}; it's an array name.", .{name});
                const cell = e.scope(name).variables.getPtr(name) orelse return "";
                return e.cellString(cell);
            },
            .field => |index| return e.fieldString(index),
            .array => |entry| return e.cellString(try e.arrayCell(entry.name, entry.key)),
            .literal => |text| {
                // The original symbol table interns literals by spelling.
                if (e.literals.getPtr(text)) |cell| return e.cellString(cell);
                const v = Value.num(try std.fmt.parseFloat(f64, text));
                if (v.number == @trunc(v.number)) return v.str(e.scratch);
                try Variables.set(e.gpa, &e.literals, text, v);
                return e.cellString(e.literals.getPtr(text).?);
            },
            .temporary => |v| return e.convert(v),
        }
    }

    fn valueOf(e: *Engine, ref: Operand) !Value {
        return switch (ref) {
            .literal => |text| if (e.literals.get(text)) |v| e.copy(v) else Value.num(try std.fmt.parseFloat(f64, text)),
            .name => |name| if (e.scope(name).arrayLength(name) != null) e.runtimeErrorAt(e.last_line, "can't read value of {s}; it's an array name.", .{name}) else e.copy(e.get(name)),
            .array => |entry| e.copy((try e.arrayCell(entry.name, entry.key)).*),
            .field => |index| e.field(index),
            .temporary => |v| v,
        };
    }

    // getfval caches the numeric attribute on mutable cells only. Their
    // original spelling remains available for printing and concatenation.
    fn numberOf(e: *Engine, ref: Operand) anyerror!f64 {
        const cell: *Value = switch (ref) {
            .name => |name| blk: {
                const owner = e.scope(name);
                if (owner.arrayLength(name) != null) return e.runtimeErrorAt(e.last_line, "can't read value of {s}; it's an array name.", .{name});
                break :blk owner.variables.getPtr(name) orelse return 0;
            },
            .field => |index| blk: {
                if (index == 0 and e.record_dirty) try e.rebuild();
                if (index >= e.fields.items.len) return 0;
                break :blk &e.fields.items[index];
            },
            .array => |entry| try e.arrayCell(entry.name, entry.key),
            .literal, .temporary => return (try e.valueOf(ref)).number,
        };
        if (!cell.numeric) cell.numeric = Value.input(cell.text.?).numeric;
        return cell.number;
    }

    fn number(e: *Engine, n: *Node) anyerror!f64 {
        return e.numberOf(try e.operand(n));
    }

    fn operand(e: *Engine, n: *Node) anyerror!Operand {
        const op = n.text;
        switch (n.kind) {
            .name => return .{ .name = op },
            .field => return .{ .field = try e.fieldNumber(n) },
            .array => {
                const k = try e.key(n.args);
                _ = try e.arrayCell(op, k);
                return .{ .array = .{ .name = op, .key = k } };
            },
            .number => return .{ .literal = op },
            .conditional => return e.operand(if ((try e.eval(n.x.?)).truth()) n.y.? else n.z.?),
            .unary, .postfix => if (eq(op, "++") or eq(op, "--")) {
                const target = try e.operand(n.x.?);
                const old = try e.numberOf(target);
                try e.store(target, Value.num(old + @as(f64, if (eq(op, "++")) 1 else -1)));
                return if (n.kind == .postfix) .{ .temporary = Value.num(old) } else target;
            },
            .binary => if (oneOf(op, &.{ "=", "+=", "-=", "*=", "/=", "%=", "^=" })) {
                // assign() executes the right side first, but reads its
                // value only after evaluating the left subscript.
                const rhs = try e.operand(n.y.?);
                const target = try e.operand(n.x.?);
                const result = if (eq(op, "=")) try e.valueOf(rhs) else try e.arithmetic(n, try e.numberOf(target), try e.numberOf(rhs));
                try e.store(target, result);
                return target;
            },
            else => {},
        }
        return .{ .temporary = try e.evaluate(n) };
    }
    fn pattern(e: *Engine, n: *Node) anyerror!Str {
        return if (n.kind == .regex) n.text else e.string(n);
    }
    fn match(e: *Engine, s: Str, pat: Str) !bool {
        if (pat.len == 0) return true;
        const re = try e.compiled(pat);
        return re.matches(s);
    }
    fn eval(e: *Engine, n: *Node) anyerror!Value {
        return e.valueOf(try e.operand(n));
    }

    fn evaluate(e: *Engine, n: *Node) anyerror!Value {
        const a = e.scratch;
        const op = n.text;
        switch (n.kind) {
            .string => return Value.string(op),
            .regex => return Value.boolean(try e.match(try e.record(), op)),
            .getline => {
                try e.out.flush();
                const row = if (n.y) |source| blk: {
                    const pipe = eq(n.text, "|");
                    if (pipe and e.safe) return error.UnsafeCommand;
                    const path = try e.string(source);
                    const reader = e.streams.reader(pipe, path, e.stdinReader()) catch |err| switch (err) {
                        error.EmptyFilename => return e.runtimeError(source, "null file name in print or getline", .{}),
                        error.TooManyStreams => return e.runtimeError(source, "{s} makes too many open files", .{path}),
                        error.OutOfMemory, error.Canceled => return err,
                        else => return Value.num(-1),
                    };
                    break :blk try e.readRecord(reader);
                } else try e.nextRecord();
                const record_bytes = row orelse {
                    if (n.y == null) {
                        if (n.x) |target| try e.assign(target, Value.string("")) else try e.splitRecord("");
                    }
                    return Value.num(0);
                };
                defer e.gpa.free(record_bytes);
                const text = try e.scratch.dupe(u8, record_bytes);
                if (n.x) |target| try e.assign(target, Value.string(text)) else try e.splitRecord(text);
                return Value.num(1);
            },
            .call => return e.call(n),
            .unary => {
                if (eq(op, "!")) return Value.boolean(!(try e.eval(n.x.?)).truth());
                return Value.num(-try e.number(n.x.?));
            },
            .binary => {},
            else => return error.InvalidExpression,
        }
        if (eq(op, "concat") or oneOf(op, &.{ "==", "!=", "<", ">", "<=", ">=" })) {
            const left = try e.operand(n.x.?);
            const right = try e.operand(n.y.?);
            if (eq(op, "concat")) return Value.string(try std.mem.concat(a, u8, &.{ try e.textOf(left), try e.textOf(right) }));
            const x = try e.valueOf(left);
            const y = try e.valueOf(right);
            const order: std.math.Order = if (x.numeric and y.numeric) blk: {
                // relop() compares the difference with zero, so an
                // unordered difference falls through to equality.
                const diff = x.number - y.number;
                break :blk if (diff < 0) .lt else if (diff > 0) .gt else .eq;
            } else std.mem.order(u8, try e.textOf(left), try e.textOf(right));
            return Value.boolean(switch (op[0]) {
                '=' => order == .eq,
                '!' => order != .eq,
                '>' => order == .gt or (op.len == 2 and order == .eq),
                else => order == .lt or (op.len == 2 and order == .eq),
            });
        }
        if (eq(op, "in")) {
            _ = try e.array(n.y.?.text);
            const k = if (n.args.len != 0) try e.key(n.args) else try e.string(n.x.?);
            return Value.boolean((try e.array(n.y.?.text)).getPtr(k) != null);
        }
        if (eq(op, "~") or eq(op, "!~")) return Value.boolean((try e.match(try e.string(n.x.?), try e.pattern(n.y.?))) != eq(op, "!~"));
        if (eq(op, "&&")) return Value.boolean((try e.eval(n.x.?)).truth() and (try e.eval(n.y.?)).truth());
        if (eq(op, "||")) return Value.boolean((try e.eval(n.x.?)).truth() or (try e.eval(n.y.?)).truth());
        const x = try e.number(n.x.?);
        return e.arithmetic(n, x, try e.number(n.y.?));
    }

    fn arithmetic(e: *Engine, n: *Node, x: f64, y: f64) !Value {
        const op = n.text;
        if (y == 0) {
            if (eq(op, "/=")) return e.runtimeError(n, "division by zero in /=", .{});
            if (eq(op, "%=")) return e.runtimeError(n, "division by zero in %=", .{});
            if (eq(op, "/")) return e.runtimeError(n, "division by zero", .{});
            if (eq(op, "%")) return e.runtimeError(n, "division by zero in mod", .{});
        }
        return Value.num(switch (op[0]) {
            '+' => x + y,
            '-' => x - y,
            '*' => x * y,
            '/' => x / y,
            // Both arith() and assign() truncate the rounded quotient.
            '%' => x - y * @trunc(x / y),
            '^' => power(x, y),
            else => return error.InvalidOperator,
        });
    }

    fn recordBuiltin(e: *Engine, name: Str, args: []const *Node) anyerror!Value {
        // In awk's grammar both a bare builtin and empty parentheses
        // supply the current record. fflush and srand also test for $0.
        const ref = if (args.len == 0) Operand{ .field = 0 } else try e.operand(args[0]);
        if (eq(name, "tolower")) return Value.string(try std.ascii.allocLowerString(e.scratch, try e.textOf(ref)));
        if (eq(name, "toupper")) return Value.string(try std.ascii.allocUpperString(e.scratch, try e.textOf(ref)));
        if (eq(name, "utf")) {
            const code = integer(try e.numberOf(ref));
            if (code <= 0 or code > utf.max) return Value.string("");
            var buf: [4]u8 = undefined;
            const n = utf.runetochar(&buf, @intCast(code));
            return Value.string(try e.scratch.dupe(u8, buf[0..n]));
        }
        const result = try e.numericBuiltin(name, args, ref);
        const used: usize = if (eq(name, "atan2")) 2 else 1;
        if (args.len > used) {
            try e.out.flush();
            e.diagnostic(e.last_line, "warning: function has too many arguments", .{});
            for (args[used..]) |arg| _ = try e.eval(arg);
        }
        return result;
    }

    fn numericBuiltin(e: *Engine, name: Str, args: []const *Node, ref: Operand) anyerror!Value {
        const record_arg = ref == .field and ref.field == 0;
        if (eq(name, "length")) {
            if (ref == .name) {
                if (e.scope(ref.name).arrayLength(ref.name)) |count| return Value.count(count);
            }
            return Value.count((try e.textOf(ref)).len);
        }
        if (eq(name, "atan2")) {
            if (args.len < 2) {
                try e.out.flush();
                e.diagnostic(e.last_line, "atan2 requires two arguments; returning 1.0", .{});
                return Value.num(1);
            }
            const y = try e.operand(args[1]);
            return Value.num(std.math.atan2(try e.numberOf(ref), try e.numberOf(y)));
        }
        if (eq(name, "rand")) {
            e.seed = e.seed *% 6364136223846793005 +% 1;
            return Value.num(@as(f64, @floatFromInt(e.seed >> 11)) / 0x1p53);
        }
        if (eq(name, "srand")) {
            const seed = if (record_arg) @as(f64, @floatFromInt(Io.Timestamp.now(e.io, .real).toSeconds())) else try e.numberOf(ref);
            e.seed = @as(u64, @bitCast(integer(seed))) & 0xffffffff;
            return Value.num(seed);
        }
        if (eq(name, "fflush")) {
            const path = if (record_arg) "" else try e.textOf(ref);
            if (path.len == 0 or eq(path, "/dev/stdout")) {
                try e.out.flush();
            } else if (!oneOf(path, &.{ "/dev/stdin", "/dev/stderr" }) and !e.streams.isOpen(path)) {
                return Value.num(-1);
            }
            return Value.num(0);
        }
        const x = try e.numberOf(ref);
        if (eq(name, "int")) return Value.num(@trunc(x));
        if (eq(name, "sqrt")) return Value.num(@sqrt(x));
        if (eq(name, "cos")) return Value.num(@cos(x));
        if (eq(name, "sin")) return Value.num(@sin(x));
        if (eq(name, "log")) return Value.num(@log(x));
        if (eq(name, "exp")) return Value.num(@exp(x));
        unreachable;
    }

    fn userCall(e: *Engine, node: *Node, f: syntax.Function) anyerror!Value {
        const name = node.text;
        const args = node.args;
        if (args.len > f.parameters.len) {
            try e.out.flush();
            e.diagnostic(node.line, "function {s} called with {d} args, uses only {d}", .{ name, args.len, f.parameters.len });
        }
        // run.c counts both actual and formal arguments against NARGS.
        const total = args.len + f.parameters.len;
        if (total > 50) return e.runtimeError(node, "function {s} has {d} arguments, limit 50", .{ name, total });
        if (e.depth >= 64) return error.Recursion;
        e.depth += 1;
        defer e.depth -= 1;
        var local = Variables{};
        defer local.deinit(e.gpa);
        for (0..@max(args.len, f.parameters.len)) |i| {
            const param = if (i < f.parameters.len) f.parameters[i].text else null;
            var value = Value{ .text = "" };
            if (i < args.len) {
                const arg = args[i];
                if (arg.kind == .name and e.program.functions.contains(arg.text))
                    return e.runtimeError(arg, "can't use function {s} as argument in {s}", .{ arg.text, name });
                if (arg.kind == .name and e.scope(arg.text).arrayLength(arg.text) != null) {
                    const owner = e.scope(arg.text);
                    if (param) |formal| try local.aliases.put(e.gpa, formal, owner.aliases.get(arg.text) orelse .{ .owner = owner, .name = arg.text });
                } else value = try e.eval(arg);
            }
            if (param) |formal| try Variables.set(e.gpa, &local.variables, formal, value);
        }
        const flow = body: {
            const old = e.locals;
            e.locals = &local;
            defer e.locals = old;
            break :body try e.exec(f.body);
        };
        if (flow == .stop) return error.FunctionExit;
        // Only pre-existing arrays are shared. A scalar converted to an
        // array replaces the caller's cell on normal return, in argument
        // order. Moving the table preserves its hash chains.
        const supplied = @min(args.len, f.parameters.len);
        for (args[0..supplied], f.parameters[0..supplied]) |arg, param| {
            if (arg.kind != .name) continue;
            const source = local.arrays.getPtr(param.text) orelse continue;
            const dest = try e.array(arg.text);
            dest.clear(e.gpa);
            dest.* = source.*;
            source.* = .{};
        }
        return if (flow == .returned) e.returned else .{ .text = "" };
    }

    fn call(e: *Engine, node: *Node) anyerror!Value {
        const name = node.text;
        const args = node.args;
        const a = e.scratch;
        if (e.program.functions.get(name)) |f| return e.userCall(node, f);
        if (!syntax.builtin(name)) return e.runtimeError(node, "calling undefined function {s}", .{name});
        if (syntax.recordBuiltin(name)) return e.recordBuiltin(name, args);
        if (eq(name, "sprintf")) return Value.string(std.mem.sliceTo(try e.format(args), 0));
        if (args.len == 0) return error.MissingArgument;
        if (eq(name, "sub") or eq(name, "gsub")) return e.substitute(args, eq(name, "gsub"));
        if (eq(name, "substr")) {
            if (args.len < 2) return error.MissingArgument;
            const text = try e.operand(args[0]);
            const offset = try e.operand(args[1]);
            const limit = if (args.len > 2) try e.operand(args[2]) else null;
            const s = try e.textOf(text);
            if (s.len == 0) return Value.string("");
            const start = @min(s.len, natural(try e.numberOf(offset)) -| 1);
            const len = if (limit) |v| @min(s.len - start, natural(try e.numberOf(v))) else s.len - start;
            return Value.string(s[start..][0..len]);
        }
        const s = try e.string(args[0]);
        if (eq(name, "close")) {
            e.streams.close(s);
            return Value.num(1);
        }
        if (eq(name, "system")) {
            if (e.safe) return error.UnsafeCommand;
            try e.out.flush();
            return Value.count(try awkio.system(e.io, s));
        }
        if (args.len < 2) return error.MissingArgument;
        if (eq(name, "split")) {
            const sep = if (args.len > 2) try e.pattern(args[2]) else try e.setting("FS");
            const parts = try e.split(s, sep, if (args.len > 2 and args[2].kind == .regex) .regex else .string);
            const t = try e.array(args[1].text);
            t.clear(e.gpa);
            for (parts, 1..) |part, i| try t.set(e.gpa, try std.fmt.allocPrint(a, "{d}", .{i}), part);
            return Value.count(parts.len);
        }
        if (eq(name, "match")) {
            const re = try e.compiled(try e.pattern(args[1]));
            if (try re.find(s, 0)) |span| {
                const pos = Value.count(1 + span.start);
                try e.set("RSTART", pos);
                try e.set("RLENGTH", Value.count(span.end - span.start));
                return pos;
            }
            try e.set("RSTART", Value.num(0));
            // countposn counts zero characters when pmatch sets patlen to -1.
            try e.set("RLENGTH", Value.num(0));
            return Value.num(0);
        }
        if (eq(name, "index")) {
            const needle = try e.string(args[1]);
            if (s.len == 0) return Value.num(0);
            const pos = std.mem.find(u8, s, needle) orelse return Value.num(0);
            return Value.count(1 + pos);
        }
        return error.UnknownFunction;
    }
    fn substitute(e: *Engine, args: []const *Node, global: bool) !Value {
        if (args.len < 2) return error.MissingArgument;
        const target = if (args.len > 2) try e.operand(args[2]) else Operand{ .field = 0 };
        const s = try e.textOf(target);
        const pat = try e.pattern(args[0]);
        const replacement = try e.string(args[1]);
        const re = try e.compiled(pat);
        var result = Io.Writer.Allocating.init(e.scratch);
        var count: usize = 0;
        var at: usize = 0;
        var start: usize = 0;
        while (try re.find(s, start)) |span| {
            if (count > 0 and span.end == at) {
                if (at == s.len) break;
                start += 1;
                continue;
            }
            try result.writer.writeAll(s[at..span.start]);
            try replace(&result.writer, s[span.start..span.end], replacement);
            count += 1;
            at = span.end;
            start = at;
            if (!global or at == s.len) break;
            if (span.start == span.end) start += 1;
        }
        if (count > 0) {
            try result.writer.writeAll(s[at..]);
            try e.store(target, Value.string(result.written()));
        }
        return Value.count(count);
    }
    fn convert(e: *Engine, v: Value) !Str {
        if (v.text != null or v.number == @trunc(v.number)) return v.str(e.scratch);
        const fmt = e.get("CONVFMT").text orelse "%.6g";
        if (eq(fmt, "%.6g")) return v.str(e.scratch);
        const f = try Format.parseAwk(fmt);
        var w = Io.Writer.Allocating.init(e.scratch);
        try Format.literal(&w.writer, f.before);
        if (f.verb != 0) try floatField(&w.writer, f, v.number);
        try Format.literal(&w.writer, f.after);
        return w.written();
    }
    fn fieldText(out: *Io.Writer, f: Format, prefix: Str, digits: Str, zeros: usize) !void {
        try fieldParts(out, f, prefix, zeros, digits, 0, "");
    }
    fn fieldParts(out: *Io.Writer, f: Format, prefix: Str, zeros: usize, digits: Str, trailing: usize, exponent: Str) !void {
        const padding = f.width -| (prefix.len + zeros + digits.len + trailing + exponent.len);
        if (!f.left and !f.zero) try out.splatByteAll(' ', padding);
        try out.writeAll(prefix);
        try out.splatByteAll('0', zeros + if (f.zero and !f.left) padding else 0);
        try out.writeAll(digits);
        try out.splatByteAll('0', trailing);
        try out.writeAll(exponent);
        if (f.left) try out.splatByteAll(' ', padding);
    }
    fn sign(f: Format, negative: bool) Str {
        if (negative) return "-";
        return switch (f.sign orelse 0) {
            '+' => "+",
            ' ' => " ",
            else => "",
        };
    }
    fn floatField(out: *Io.Writer, f: Format, num: f64) !void {
        // Higher precisions add only zeroes. Stream those before the
        // exponent without allocating a second precision-sized buffer.
        var limited = f;
        limited.precision = @min(f.precision, awkfloat.max_precision);
        var buf: [awkfloat.max_precision + 320]u8 = undefined;
        const digits = try awkfloat.render(limited, &buf, @abs(num));
        const prefix = sign(f, std.math.signbit(num));
        if (f.precision == limited.precision or !std.math.isFinite(num) or
            (std.ascii.toLower(f.verb) == 'g' and !f.alternate))
            return fieldText(out, f, prefix, digits, 0);
        const end = std.mem.findAny(u8, digits, "eE") orelse digits.len;
        try fieldParts(out, f, prefix, 0, digits[0..end], f.precision - limited.precision, digits[end..]);
    }
    fn formatNumber(e: *Engine, fmt: Str, i: *usize, args: []const *Node, j: *usize) anyerror!i32 {
        if (i.* < fmt.len and fmt[i.*] == '*') {
            if (j.* >= args.len) return e.runtimeErrorAt(e.last_line, "not enough args in printf({s})", .{fmt});
            i.* += 1;
            const n = integer(try e.number(args[j.*]));
            j.* += 1;
            return std.math.cast(i31, n) orelse error.InvalidFormat;
        }
        const start = i.*;
        while (i.* < fmt.len and std.ascii.isDigit(fmt[i.*])) i.* += 1;
        if (i.* == start) return 0;
        return std.fmt.parseInt(i31, fmt[start..i.*], 10) catch return error.InvalidFormat;
    }
    fn format(e: *Engine, args: []const *Node) !Str {
        if (args.len == 0) return error.MissingArgument;
        const fmt = try e.string(args[0]);
        var w = Io.Writer.Allocating.init(e.scratch);
        const out = &w.writer;
        var i: usize = 0;
        var j: usize = 1;
        while (i < fmt.len) {
            const next = std.mem.findScalarPos(u8, fmt, i, '%') orelse fmt.len;
            try out.writeAll(fmt[i..next]);
            if (next == fmt.len) break;
            i = next + 1;
            if (i < fmt.len and fmt[i] == '%') {
                try out.writeByte('%');
                i += 1;
                continue;
            }
            var f = Format{};
            while (i < fmt.len) : (i += 1) switch (fmt[i]) {
                '+' => f.sign = '+',
                ' ' => if (f.sign == null) {
                    f.sign = ' ';
                },
                '0' => f.zero = true,
                '-' => f.left = true,
                '#' => f.alternate = true,
                else => break,
            };
            const width_pos = i;
            const width = try e.formatNumber(fmt, &i, args, &j);
            if (width < 0) f.left = true;
            f.width = @abs(width);
            var explicit = false;
            var prec: i32 = 0;
            if (i < fmt.len and fmt[i] == '.') {
                i += 1;
                prec = try e.formatNumber(fmt, &i, args, &j);
                if (prec >= 0) {
                    explicit = true;
                    f.precision = @intCast(prec);
                }
            }
            var long = false;
            while (i < fmt.len and std.mem.findScalar(u8, "hlL", fmt[i]) != null) : (i += 1) long = fmt[i] == 'l';
            if (i >= fmt.len) return error.InvalidFormat;
            f.verb = fmt[i];
            i += 1;
            if (std.mem.findScalar(u8, "scdiouxXfgGeE", f.verb) == null) {
                // format() substitutes star arguments before issuing the
                // warning, then copies the conversion and argument as text.
                var item = Io.Writer.Allocating.init(e.scratch);
                for (fmt[next..i], next..) |c, position| {
                    if (c == '*') {
                        try item.writer.print("{d}", .{if (position == width_pos) width else prec});
                    } else try item.writer.writeByte(c);
                }
                try e.out.flush();
                e.diagnostic(e.last_line, "weird printf conversion {s}", .{item.written()});
                try out.writeAll(item.written());
            }
            if (j >= args.len) return e.runtimeErrorAt(e.last_line, "not enough args in printf({s})", .{fmt});
            const arg = args[j];
            j += 1;
            if (f.verb == 's') {
                const value = try e.string(arg);
                try fieldText(out, f, "", if (explicit) value[0..@min(value.len, f.precision)] else value, 0);
                continue;
            }
            const v = if (std.mem.findScalar(u8, "diouxXfgGeE", f.verb) != null) Value.num(try e.number(arg)) else try e.eval(arg);
            switch (f.verb) {
                'c' => {
                    // The reference passes a single byte to C printf, even
                    // for the first byte of a multibyte string.
                    const byte: u8 = if (v.numeric) @truncate(@as(u64, @bitCast(integer(v.number)))) else if (v.text.?.len == 0) 0 else v.text.?[0];
                    if (v.numeric and v.number == 0) {
                        try out.writeByte(0);
                    } else if (byte == 0) {
                        // C sprintf produced a NUL and strlen advances only
                        // past the left padding, if any.
                        if (!f.left) try out.splatByteAll(if (f.zero) '0' else ' ', f.width -| 1);
                    } else try fieldText(out, f, "", &.{byte}, 0);
                },
                'd', 'i', 'o', 'u', 'x', 'X' => {
                    const signed = f.verb == 'd' or f.verb == 'i';
                    const n = integer(v.number);
                    const magnitude: u64 = if (signed) @abs(n) else if (long) @bitCast(n) else @as(u32, @truncate(@as(u64, @bitCast(n))));
                    var buf: [32]u8 = undefined;
                    const digits: Str = if (explicit and f.precision == 0 and magnitude == 0) "" else switch (f.verb) {
                        'o' => try std.fmt.bufPrint(&buf, "{o}", .{magnitude}),
                        'x' => try std.fmt.bufPrint(&buf, "{x}", .{magnitude}),
                        'X' => try std.fmt.bufPrint(&buf, "{X}", .{magnitude}),
                        else => try std.fmt.bufPrint(&buf, "{d}", .{magnitude}),
                    };
                    if (explicit) f.zero = false;
                    const zeros = if (explicit) f.precision -| digits.len else 0;
                    var prefix: Str = if (signed) sign(f, n < 0) else "";
                    if (f.alternate) {
                        if (f.verb == 'o' and zeros == 0 and (digits.len == 0 or digits[0] != '0')) prefix = "0";
                        if (f.verb == 'x' and magnitude != 0) prefix = "0x";
                        if (f.verb == 'X' and magnitude != 0) prefix = "0X";
                    }
                    try fieldText(out, f, prefix, digits, zeros);
                },
                'f', 'g', 'G', 'e', 'E' => try floatField(out, f, v.number),
                else => try out.writeAll(try e.convert(v)),
            }
        }
        for (args[j..]) |n| _ = try e.eval(n);
        return w.written();
    }
    fn print(e: *Engine, out: *Io.Writer, args: []const *Node) !void {
        if (args.len == 0) try out.writeAll(try e.record());
        for (args, 0..) |arg, i| {
            if (i != 0) try out.writeAll(try e.setting("OFS"));
            try out.writeAll(try e.string(arg));
        }
        try out.writeAll(try e.setting("ORS"));
    }

    fn printStatement(e: *Engine, n: *Node) anyerror!void {
        if (n.y != null and e.safe) return error.UnsafeCommand;
        // awkprintf formats all arguments before redirect(), whereas
        // printstat opens the destination before evaluating the first.
        const formatted = if (eq(n.text, "printf")) try e.format(n.args) else null;
        const path = n.y orelse {
            if (formatted) |data| return e.out.writeAll(data);
            return e.print(e.out, n.args);
        };
        const name = try e.string(path);
        const op = n.x.?.text;
        try e.out.flush();
        var buffer: [4096]u8 = undefined;
        var writer: Io.File.Writer = undefined;
        const out = if (!eq(op, "|") and eq(name, "/dev/stdout")) e.out else blk: {
            const file = e.streams.output(op, name) catch |err| switch (err) {
                error.EmptyFilename => return e.runtimeError(path, "null file name in print or getline", .{}),
                error.TooManyStreams => return e.runtimeError(path, "{s} makes too many open files", .{name}),
                error.OutOfMemory, error.Canceled => return err,
                else => return e.runtimeError(path, "can't open file {s}", .{name}),
            };
            writer = file.writerStreaming(e.io, &buffer);
            break :blk &writer.interface;
        };
        const result = if (formatted) |data| out.writeAll(data) else e.print(out, n.args);
        // Preserve the prefix if a later argument exits or fails.
        out.flush() catch return e.runtimeError(path, "write error on {s}", .{name});
        result catch |err| {
            if (err == error.WriteFailed) return e.runtimeError(path, "write error on {s}", .{name});
            return err;
        };
    }

    fn exec(e: *Engine, n: *Node) anyerror!Flow {
        e.last_line = n.line;
        switch (n.kind) {
            .block => {
                for (n.args) |stmt| {
                    const flow = try e.exec(stmt);
                    if (flow != .normal) return flow;
                }
            },
            .branch => {
                if ((try e.eval(n.x.?)).truth()) return e.exec(n.y.?);
                if (n.z) |other| return e.exec(other);
            },
            .loop, .iterate => {
                if (n.x) |init| _ = try e.eval(init);
                var first = n.kind == .iterate;
                while (first or n.y == null or (try e.eval(n.y.?)).truth()) {
                    first = false;
                    const flow = try e.exec(n.body.?);
                    if (flow == .leave) break;
                    if (flow != .normal and flow != .again) return flow;
                    if (n.z) |step| _ = try e.eval(step);
                }
            },
            .each => {
                const name = n.y.?.text;
                if (e.scope(name).arrayLength(name) == null) return .normal;
                const target = try e.operand(n.x.?);
                var i: usize = 0;
                while (true) : (i += 1) {
                    const table = try e.array(name);
                    if (i >= table.buckets.len) break;
                    var item = table.buckets[i];
                    while (item) |cell| {
                        try e.store(target, Value.string(cell.key));
                        // instat saves only the immediate successor. Keep
                        // its key rather than a pointer that deletion can
                        // invalidate, then follow the live chain again.
                        const next = if (cell.next) |link| try e.scratch.dupe(u8, link.key) else null;
                        const flow = try e.exec(n.body.?);
                        if (flow == .leave) return .normal;
                        if (flow != .normal and flow != .again) return flow;
                        const k = next orelse break;
                        const current = try e.array(name);
                        if (current.count == 0) break;
                        item = current.link(k).*;
                    }
                }
            },
            .stmt => {
                const s = n.text;
                if (eq(s, "next")) return .skip;
                if (eq(s, "nextfile")) return .nextfile;
                if (eq(s, "break")) return .leave;
                if (eq(s, "continue")) return .again;
                if (eq(s, "return")) {
                    e.returned = if (n.args.len > 0) try e.eval(n.args[0]) else .{ .text = "" };
                    return .returned;
                }
                if (eq(s, "exit")) {
                    if (n.args.len > 0) e.status = @truncate(@as(u64, @bitCast(integer(try e.number(n.args[0])))));
                    return .stop;
                }
                if (eq(s, "print") or eq(s, "printf")) try e.printStatement(n);
                if (eq(s, "delete")) {
                    if (n.args.len != 1) return error.Syntax;
                    const target = n.args[0];
                    // A scalar formal parameter need not be an array yet.
                    // awkdelete skips the subscript expression in that case.
                    if (e.scope(target.text).arrayLength(target.text) == null) return .normal;
                    if (target.kind == .array) {
                        const k = try e.key(target.args);
                        const table = try e.array(target.text);
                        if (table.count != 0) table.unlink(e.gpa, table.link(k));
                    } else (try e.array(target.text)).clear(e.gpa);
                }
            },
            else => _ = try e.eval(n),
        }
        return .normal;
    }

    fn phase(e: *Engine, which: @FieldType(syntax.Rule, "phase")) !Flow {
        // exit in a called function unwinds the entire expression.
        const flow = e.runRules(which) catch |err| if (err == error.FunctionExit) return .stop else return err;
        if (which != .record and (flow == .skip or flow == .nextfile))
            return e.runtimeErrorAt(e.last_line, "illegal break, continue, next or nextfile from {s}", .{if (which == .begin) "BEGIN" else "END"});
        return flow;
    }

    fn runRules(e: *Engine, which: @FieldType(syntax.Rule, "phase")) !Flow {
        for (e.program.rules.items) |*rule| {
            if (rule.phase != which) continue;
            if (rule.pattern) |pat| {
                if (!rule.active and !(try e.eval(pat)).truth()) continue;
                if (rule.last) |last| rule.active = !(try e.eval(last)).truth();
            }
            if (rule.action) |action| {
                const flow = try e.exec(action);
                if (flow != .normal) return flow;
            } else try e.print(e.out, &.{});
        }
        return .normal;
    }

    fn readRecord(e: *Engine, r: *Io.Reader) !?[]u8 {
        const fs = try e.setting("FS");
        if (fs.len >= e.input_fs.len) return e.runtimeErrorAt(e.last_line, "field separator {s}... is too long", .{fs[0..10]});
        @memcpy(e.input_fs[0..fs.len], fs);
        e.input_fs[fs.len] = 0;
        const rs = try e.setting("RS");
        const delim = if (rs.len == 0) '\n' else rs[0];
        var record_buf = Io.Writer.Allocating.init(e.gpa);
        defer record_buf.deinit();
        if (rs.len == 0) {
            while ((r.peekByte() catch |err| if (err == error.EndOfStream) return null else return err) == '\n') r.toss(1);
        }
        while (true) {
            const before = record_buf.written().len;
            const n = try r.streamDelimiterEnding(&record_buf.writer, delim);
            if (r.bufferedLen() == 0) {
                if (n == 0 and before == 0) return null;
                break;
            }
            r.toss(1);
            if (rs.len != 0) break;
            const c = r.peekByte() catch |err| if (err == error.EndOfStream) break else return err;
            if (c == '\n') break;
            try record_buf.writer.writeByte('\n');
        }
        // Read through RS before exposing the NUL-terminated C string.
        record_buf.writer.end = std.mem.sliceTo(record_buf.written(), 0).len;
        return try record_buf.toOwnedSlice();
    }
    fn finishInput(e: *Engine) void {
        if (e.input) |r| r.file.close(e.io);
        e.input = null;
        e.stdin = false;
        e.arg_index += 1;
    }

    fn stdinReader(e: *Engine) *Io.Reader {
        if (e.embedded) |embedded| if (embedded.input) |reader| return reader;
        // nextfile can leave buffered bytes for a later "-" argument.
        if (e.stdin_reader == null) e.stdin_reader = Io.File.stdin().readerStreaming(e.io, &e.stdin_buf);
        return &e.stdin_reader.?.interface;
    }

    fn nextRecord(e: *Engine) !?[]u8 {
        while (true) {
            // argno points to the open file until EOF or nextfile. The
            // program may change ARGC or replace ARGV entries mid-stream.
            if (!e.stdin and e.arg_index >= natural(e.get("ARGC").number)) {
                if (e.input_started) return null;
                // initgetrec defaults to stdin only when every argument
                // was an assignment. It leaves FILENAME and FNR alone.
                e.input_started = true;
                e.stdin = true;
            }
            if (!e.stdin and e.input == null) {
                const index = try std.fmt.allocPrint(e.scratch, "{d}", .{e.arg_index});
                const arg = try e.arrayCell("ARGV", index);
                const path = try e.cellString(arg);
                if (try e.option(path)) {
                    // setclvar replaces '=' with NUL in the argument.
                    try (try e.array("ARGV")).set(e.gpa, index, Value.string(path[0..std.mem.findScalar(u8, path, '=').?]));
                    e.arg_index += 1;
                    continue;
                }
                if (!e.input_started or path.len != 0) try e.set("FILENAME", Value.string(path));
                e.input_started = true;
                if (path.len == 0) {
                    e.arg_index += 1;
                    continue;
                }
                e.stdin = eq(path, "-");
                if (!e.stdin) {
                    const file = Io.Dir.cwd().openFile(e.io, path, .{}) catch |err| {
                        if (err == error.Canceled) return err;
                        return e.runtimeErrorAt(e.last_line, "can't open file {s}", .{path});
                    };
                    e.input = file.readerStreaming(e.io, &e.input_buf);
                }
                try e.set("FNR", Value.num(0));
            }
            const reader = if (e.input) |*file| &file.interface else e.stdinReader();
            if (try e.readRecord(reader)) |bytes| {
                errdefer e.gpa.free(bytes);
                try e.set("NR", Value.num(e.get("NR").number + 1));
                try e.set("FNR", Value.num(e.get("FNR").number + 1));
                return bytes;
            }
            e.finishInput();
        }
    }
    fn option(e: *Engine, s: Str) !bool {
        const split_at = syntax.assignment(s) orelse return false;
        try e.set(s[0..split_at], Value.input(try syntax.argument(e.scratch, s[split_at + 1 ..])));
        return true;
    }
};

fn replace(out: *Io.Writer, matched: Str, replacement: Str) !void {
    var r = replacement;
    while (r.len > 0) {
        if (std.mem.startsWith(u8, r, "\\\\\\&")) {
            try out.writeAll("\\&");
            r = r[4..];
        } else if (std.mem.startsWith(u8, r, "\\\\")) {
            try out.writeAll(if (r.len > 2 and r[2] == '&') "\\" else "\\\\");
            r = r[2..];
        } else if (std.mem.startsWith(u8, r, "\\&")) {
            try out.writeByte('&');
            r = r[2..];
        } else {
            if (r[0] == '&') try out.writeAll(matched) else try out.writeByte(r[0]);
            r = r[1..];
        }
    }
}

fn takeArg(args: *Args) ?Str {
    if (args.len == 0) return null;
    const value = args.*[0];
    args.* = args.*[1..];
    return value;
}

pub fn run(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    return runProgram(io, gpa, env, argv, out, null);
}

// Bundled awk programs can supply a pipeline reader and direct diagnostics
// to the existing stderr without invoking an external shell.
pub const Embedded = struct { input: ?*Io.Reader = null };

fn patternEof(v: syntax.Violation, line: usize, context: bool) void {
    const action = v.open[0] != 0;
    const label = if (v.function.len > 0) " in function " else "";
    std.debug.print("awk: syntax error at line {d}{s}{s}\n", .{ line, label, v.function });
    if (context) std.debug.print(" context is\n\t >>>  <<< \n", .{});
    if (action) std.debug.print("awk: illegal statement at line {d}{s}{s}\n", .{ line, label, v.function });
    for (v.open, "}])") |count, c| {
        if (count == 1) std.debug.print("\tmissing {c}\n", .{c});
        if (count > 1) std.debug.print("\t{d} missing {c}'s\n", .{ count, c });
    }
    if (!action) std.debug.print("awk: bailing out at line {d}\n", .{line});
}

// After a malformed header the parser drains the remaining source in
// bracecheck. A duplicate parameter or symbol conflict first goes back
// through the grammar, which reports the token after eprint's line.
fn headerRecovery(v: syntax.Violation, source: Str, starts: []const usize, files: []const Str) void {
    const after = source[source.len - v.remaining ..];
    const label = if (v.function.len > 0) " in function " else "";
    if (v.header != .invalid) {
        const nl = std.mem.findScalar(u8, after, '\n');
        var pos = if (nl) |i| source.len - after.len + i + 1 else source.len;
        while (pos < source.len and (source[pos] == ' ' or source[pos] == '\t')) pos += 1;
        if (pos < source.len and source[pos] == '#')
            pos = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const eof = pos == source.len;
        var i = starts.len -| 1;
        while (i > 0 and starts[i] > pos) i -= 1;
        const start = if (starts.len > 0) starts[i] else 0;
        const line = 1 + std.mem.countScalar(u8, source[start..pos], '\n') + @as(usize, @intFromBool(!eof and source[pos] == '\n'));
        std.debug.print("awk: syntax error at ", .{});
        if (files.len > 0 and !eof) std.debug.print("{s}:", .{files[i]}) else std.debug.print("line ", .{});
        std.debug.print("{d}{s}{s}\n", .{ line, label, v.function });
    }
    for (v.open, "{[(", "}])") |open, left, right| {
        const count = open + std.mem.countScalar(u8, after, left);
        const closed = std.mem.countScalar(u8, after, right);
        if (count == closed) continue;
        const desc: Str = if (count > closed) "missing" else "extra";
        const n = @max(count, closed) - @min(count, closed);
        if (n == 1) std.debug.print("\t{s} {c}\n", .{ desc, right }) else std.debug.print("\t{d} {s} {c}'s\n", .{ n, desc, right });
    }
    const last = if (starts.len > 0) starts[starts.len - 1] else 0;
    const line = 1 + std.mem.countScalar(u8, source[last..], '\n');
    std.debug.print("awk: bailing out at line {d}{s}{s}\n", .{ line, label, v.function });
}

pub fn runProgram(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer, embedded: ?Embedded) !u8 {
    var permanent = std.heap.ArenaAllocator.init(gpa);
    defer permanent.deinit();
    const a = permanent.allocator();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var e = Engine{ .embedded = embedded, .io = io, .gpa = gpa, .scratch = arena.allocator(), .out = out, .program = .{}, .streams = .{ .io = io, .a = gpa } };
    defer e.streams.deinit();
    defer for (&e.patterns) |*slot| {
        if (slot.*) |*p| p.deinit(gpa);
    };
    defer e.finishInput();
    defer e.globals.deinit(gpa);
    defer Variables.clear(gpa, &e.literals);
    for ([_]Str{ "FS", "OFS", "RS", "ORS", "SUBSEP", "OFMT", "CONVFMT" }, [_]Str{ " ", " ", "\n", "\n", "\x1c", "%.6g", "%.6g" }) |name, s| try e.set(name, Value.string(s));
    for ([_]Str{ "NR", "FNR", "NF", "RSTART", "RLENGTH" }) |name| try e.set(name, Value.num(0));
    if (argv.len == 0) {
        std.debug.print("Usage: awk [-F fieldsep] [-mf n] [-mr n] [-v var=value] [-f programfile | 'program'] [file ...]\n", .{});
        return 1;
    }
    var args = argv;
    var files: std.ArrayList(Str) = .empty;
    var separator: ?Str = null;
    var debug = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        switch (arg[1]) {
            's' => if (eq(arg, "-safe")) {
                e.safe = true;
            },
            'V', 'd' => {
                try out.writeAll("awk version 19990602\n");
                if (arg[1] == 'V') return 0;
                debug = true;
            },
            'F' => {
                const value = if (arg.len > 2) arg[2..] else takeArg(&args) orelse "";
                if (value.len != 0) separator = value;
                if (separator == null) std.debug.print("awk: field separator FS is empty\n\n", .{});
            },
            'v' => {
                if (arg.len == 2) if (takeArg(&args)) |value| {
                    _ = try e.option(value);
                };
            },
            'f' => {
                const path = takeArg(&args) orelse {
                    std.debug.print("awk: no program filename\n\n", .{});
                    return 2;
                };
                try files.append(a, path);
            },
            'm' => {
                // Record and field buffers grow dynamically. Consume the
                // historical size argument only when it isn't attached.
                if (arg.len < 3 or (arg[2] != 'r' and arg[2] != 'f')) {
                    std.debug.print("awk: unknown option {s}\n\n\n", .{arg});
                    return 2;
                }
                if (arg.len == 3) _ = takeArg(&args);
            },
            else => std.debug.print("awk: unknown option {s} ignored\n\n", .{arg}),
        }
    }
    // The original installs -F after processing all -v assignments.
    if (separator) |fs| try e.set("FS", Value.string(if (eq(fs, "t")) "\t" else try syntax.argument(a, fs)));
    var code = Io.Writer.Allocating.init(a);
    var starts: std.ArrayList(usize) = .empty;
    if (files.items.len == 0) {
        const program = takeArg(&args) orelse {
            if (debug) return 0;
            std.debug.print("awk: no program given\n\n", .{});
            return 2;
        };
        try code.writer.writeAll(program);
    } else {
        // pgetc switches files at EOF without inserting a newline.
        var line: usize = 1;
        for (files.items) |path| {
            try starts.append(a, code.written().len);
            const stdin = eq(path, "-");
            const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
                if (err == error.IsDir) continue;
                const text = code.written();
                const tail = text[0 .. text.len - @intFromBool(std.mem.endsWith(u8, text, "\n"))];
                const first = if (std.mem.findScalarLast(u8, tail, '\n')) |i| i + 1 else 0;
                const context = text[first..];
                const mark = std.mem.findLastAny(u8, context, " \t\n") orelse 0;
                std.debug.print("awk: can't open file {s}\n source {s}:{d}\n context is\n\t{s} >>> {s} <<< \n", .{ path, path, line, context[0..mark], context[mark..] });
                return 2;
            };
            defer if (!stdin) file.close(io);
            var reader = file.readerStreaming(io, &e.input_buf);
            const start = code.written().len;
            _ = reader.interface.streamRemaining(&code.writer) catch |err| switch (err) {
                error.ReadFailed => 0, // Like getc, a failed read ends this source.
                error.WriteFailed => return error.OutOfMemory,
            };
            line = 1 + std.mem.countScalar(u8, code.written()[start..], '\n');
        }
    }
    var violation: syntax.Violation = .{ .safe = e.safe };
    const source = code.written();
    // Before the first action, the reference reports the program's end.
    e.last_line = 1 + std.mem.countScalar(u8, source, '\n');
    e.program = syntax.parseChecked(a, source, &violation) catch |err| {
        const syntax_error = err == error.IllegalJump or err == error.CallSyntax;
        if (!syntax_error and err != error.UnsafeCommand and err != error.InvalidPattern and err != error.PatternNewline and err != error.PatternEof) return err;
        const offset = source.len - violation.remaining;
        const before = source[0..offset];
        const after = source[offset..];
        if (err != error.UnsafeCommand) {
            const newline = err == error.PatternNewline;
            const file = starts.items.len != 0;
            var index = starts.items.len -| 1;
            while (index > 0 and starts.items[index] >= offset) index -= 1;
            const start = if (file) starts.items[index] else 0;
            const lineno = 1 + std.mem.countScalar(u8, before[start..], '\n');
            if (err == error.PatternEof) {
                patternEof(violation, lineno, true);
                return 2;
            }
            if (syntax_error) {
                std.debug.print("awk: {s} at ", .{violation.operation});
            } else if (newline) {
                std.debug.print("awk: newline in regular expression {s}... at ", .{violation.operation});
            } else std.debug.print("awk: {s}\n source ", .{violation.operation});
            if (file and violation.eof == .none) {
                std.debug.print("{s}:", .{files.items[index]});
            } else std.debug.print("line ", .{});
            std.debug.print("{d}", .{lineno});
            if ((newline or syntax_error) and violation.header != .conflict and violation.function.len != 0) std.debug.print(" in function {s}", .{violation.function});
            // EOF removes the active -f name. A lookahead after the
            // synthetic slash leaves just a NUL in the context buffer.
            if (violation.eof == .lookahead) {
                std.debug.print("\n context is\n\t >>>  <<< \n", .{});
                if (violation.header != null) headerRecovery(violation, source, starts.items, files.items);
                return 2;
            }
            // lex.c wraps ebuf every 300 bytes. eprint only reads the
            // rest of the line when the buffer has already wrapped.
            const consumed = if (violation.eof == .slash) try std.mem.concat(a, u8, &.{ before, "/" }) else before;
            const window = consumed[(consumed.len - 1) / 300 * 300 ..];
            const tail = window[0 .. window.len - @intFromBool(window[window.len - 1] == '\n')];
            const context = if (std.mem.findScalarLast(u8, tail, '\n')) |i| window[i + 1 ..] else window;
            const mark = std.mem.findLastAny(u8, context, " \t\n") orelse 0;
            const suffix = if (offset > 300 or violation.read_suffix) after[0 .. std.mem.findScalar(u8, after, '\n') orelse after.len] else "";
            std.debug.print("\n context is\n\t{s} >>> {s} <<< {s}\n", .{ context[0..mark], context[mark..], suffix });
            if (violation.header != null) {
                headerRecovery(violation, source, starts.items, files.items);
                return 2;
            }
            // eprint consumes the rest of the line after a pushed-back
            // byte. Losing the closing brace causes two parser errors.
            const lost_brace = err == error.IllegalJump and violation.open[0] != 0 and std.mem.countScalar(u8, suffix, '}') >= violation.open[0];
            const followup: []const Str = if (lost_brace) &.{ "syntax error", "illegal statement" } else if (violation.followup) |msg| &.{msg} else &.{};
            for (followup) |message| {
                std.debug.print("awk: {s} at ", .{message});
                if (file and (!lost_brace or suffix.len < after.len)) std.debug.print("{s}:", .{files.items[index]}) else std.debug.print("line ", .{});
                std.debug.print("{d}", .{lineno + @as(usize, @intFromBool(lost_brace and suffix.len < after.len))});
                if (violation.function.len != 0) std.debug.print(" in function {s}", .{violation.function});
                std.debug.print("\n", .{});
            }
            if (newline and !std.mem.allEqual(usize, &violation.open, 0) and std.mem.trim(u8, after, " \t\r\n").len == 0)
                patternEof(violation, lineno + std.mem.countScalar(u8, after, '\n'), false);
            return 2;
        }
        const line = std.mem.countScalar(u8, before, '\n') + 1;
        const first = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
        const end = std.mem.findScalar(u8, after, '\n') orelse after.len;
        const context = source[first .. offset + end];
        const mark = std.mem.findLastAny(u8, context, " \t") orelse 0;
        std.debug.print("awk: {s} is unsafe at line {d}\n context is\n\t{s} >>> {s} <<< \n", .{ violation.operation, line, context[0..mark], context[mark..] });
        return 2;
    };
    var array_names = e.program.arrays.keyIterator();
    while (array_names.next()) |name| _ = try e.array(name.*);
    if (!e.safe) {
        const environ = try e.array("ENVIRON");
        for (env.keys(), env.values()) |key, val| try environ.set(gpa, key, Value.input(val));
    }
    try e.set("ARGC", Value.count(args.len + 1));
    const arguments = try e.array("ARGV");
    try arguments.set(gpa, "0", Value.string("awk"));
    for (args, 1..) |s, i| try arguments.set(gpa, try std.fmt.allocPrint(a, "{d}", .{i}), Value.input(s));
    return process(&e, &arena) catch |err| if (err == error.RuntimeError) 2 else err;
}

fn process(e: *Engine, arena: *std.heap.ArenaAllocator) !u8 {
    var needs_input = false;
    for (e.program.rules.items) |rule| if (rule.phase != .begin) {
        needs_input = true;
    };
    if (try e.phase(.begin) != .stop and needs_input) {
        while (try e.nextRecord()) |bytes| {
            defer e.gpa.free(bytes);
            _ = arena.reset(.retain_capacity);
            try e.splitRecord(try e.scratch.dupe(u8, bytes));
            const flow = try e.phase(.record);
            if (flow == .stop) break;
            if (flow == .nextfile) e.finishInput();
        } else try e.splitRecord("");
    }
    _ = try e.phase(.end);
    return e.status;
}

test "awk arrays, function calls, printf and control flow" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const script = "function square(x) {return x*x} BEGIN { for (i=1;i<=3;i++) a[i]=square(i); printf \"%d: %.2f\\n\", i, a[3]/2; print substr(\"日本語\",4,3) }";
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, &.{ .array_hash_map = .empty, .allocator = std.testing.allocator }, &.{script}, &out));
    try std.testing.expectEqualStrings("4: 4.50\n本\n", out.buffered());
}

test "awk moves promoted arrays on return and unwinds function exits" {
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const script =
        \\function add(x){x[1]=1;print length(c)}
        \\function wrap(y){add(y)}
        \\function stop(x){x[2]=2;exit 7}
        \\BEGIN{wrap(c);print length(c);stop(c);print "after"}
        \\END{print length(c)}
    ;
    try std.testing.expectEqual(7, try run(std.testing.io, std.testing.allocator, &.{ .array_hash_map = .empty, .allocator = std.testing.allocator }, &.{script}, &out));
    try std.testing.expectEqualStrings("0\n1\n2\n", out.buffered());
}

test "awk keeps a numeric cell's first string until reassignment" {
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const script = "BEGIN { x=1/3; CONVFMT=\"%.1f\"; print x; CONVFMT=\"%.3f\"; print x,x+0; x+=0; print x }";
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, &.{ .array_hash_map = .empty, .allocator = std.testing.allocator }, &.{script}, &out));
    try std.testing.expectEqualStrings("0.3\n0.3 0.333\n0.333\n", out.buffered());
}

test "awk rebuilds a dirty record only on first read" {
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const script = "BEGIN { $0=\"a b c\"; NF=2; print $0; $1=1/3; OFS=\":\"; CONVFMT=\"%.2f\"; print $0; OFS=\"-\"; print $0,$3 }";
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, &.{ .array_hash_map = .empty, .allocator = std.testing.allocator }, &.{script}, &out));
    try std.testing.expectEqualStrings("a b c\n0.33:b\n0.33:b-c\n", out.buffered());
}

test "awk array collisions, growth and deletion during iteration" {
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const script =
        \\BEGIN {
        \\    a["a"]=0; a["/"]=1; a["a"]=2
        \\    for(k in a) print k,a[k]
        \\    for(i=0;i<402;i++) a[i]=i
        \\    for(k in a) delete a[k]
        \\    print length(a)
        \\}
    ;
    try std.testing.expectEqual(0, try run(std.testing.io, std.testing.allocator, &.{ .array_hash_map = .empty, .allocator = std.testing.allocator }, &.{script}, &out));
    try std.testing.expectEqualStrings("/ 1\na 2\n0\n", out.buffered());
}
