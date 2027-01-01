// Plan 9 libString. The cursor can be a write position or a parse position.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Storage = struct {
    alloc: Alloc,
    refs: std.atomic.Value(usize) = .init(1),
    bytes: []u8,
    fixed: bool,
};

pub const String = struct {
    storage: *Storage,
    pos: usize = 0,

    pub fn init(a: Alloc, capacity: usize) !String {
        const buffer = try a.alloc(u8, @max(capacity, 128));
        errdefer a.free(buffer);
        @memset(buffer, 0);
        const storage = try a.create(Storage);
        storage.* = .{ .alloc = a, .bytes = buffer, .fixed = false };
        return .{ .storage = storage };
    }
    /// The buffer remains owned by the caller and must outlive every reference.
    pub fn array(a: Alloc, buffer: []u8) !String {
        const storage = try a.create(Storage);
        storage.* = .{ .alloc = a, .bytes = buffer, .fixed = true };
        return .{ .storage = storage };
    }
    pub fn copy(a: Alloc, source: Str) !String {
        const value = std.mem.sliceTo(source, 0);
        var result = try init(a, value.len + 1);
        @memcpy(result.storage.bytes[0..value.len], value);
        result.pos = value.len;
        return result;
    }
    pub fn deinit(s: *String) void {
        const b = s.storage;
        if (b.refs.fetchSub(1, .acq_rel) == 1) {
            if (!b.fixed) b.alloc.free(b.bytes);
            b.alloc.destroy(b);
        }
        s.* = undefined;
    }
    pub fn retain(s: String) String {
        _ = s.storage.refs.fetchAdd(1, .monotonic);
        return s;
    }
    pub fn unique(s: *String) !void {
        const b = s.storage;
        if (b.refs.load(.acquire) == 1) return;
        // s_clone is s_copy(base). It stops at the first NUL and
        // positions the new cursor at the end of that text.
        const other = try copy(b.alloc, s.text());
        s.deinit();
        s.* = other;
    }
    pub fn bytes(s: String) Str {
        return s.storage.bytes[0..s.pos];
    }
    pub fn text(s: String) Str {
        return std.mem.sliceTo(s.storage.bytes, 0);
    }
    pub fn reset(s: *String) !void {
        try s.restart();
        try s.terminate();
    }
    pub fn restart(s: *String) !void {
        try s.unique();
        s.pos = 0;
    }
    pub fn grow(s: *String, incr: usize) !void {
        if (s.storage.fixed) return error.FixedBuffer;
        try s.unique();
        const b = s.storage;
        const old = b.bytes.len;
        b.bytes = try b.alloc.realloc(b.bytes, try std.math.add(usize, old, @max(incr, old / 2)));
        @memset(b.bytes[old..], 0);
    }
    fn reserve(s: *String, count: usize) !void {
        if (s.storage.refs.load(.acquire) != 1) return error.SharedString;
        const space = s.storage.bytes.len - s.pos;
        if (count > space) try s.grow(count - space);
    }
    pub fn terminate(s: *String) !void {
        try s.reserve(1);
        s.storage.bytes[s.pos] = 0;
    }
    pub fn put(s: *String, c: u8) !void {
        try s.reserve(1);
        s.storage.bytes[s.pos] = c;
        s.pos += 1;
    }
    pub fn append(s: *String, source: Str) !void {
        try s.appendBytes(std.mem.sliceTo(source, 0));
    }
    pub fn appendN(s: *String, source: Str, count: usize) !void {
        try s.append(source[0..@min(source.len, count)]);
    }
    pub fn appendBytes(s: *String, source: Str) !void {
        // Preserve the offset if the input aliases this allocation and it grows.
        const offset = @intFromPtr(source.ptr) -% @intFromPtr(s.storage.bytes.ptr);
        const internal = offset < s.storage.bytes.len;
        try s.reserve(source.len + 1);
        const src = if (internal) s.storage.bytes[offset..][0..source.len] else source;
        @memmove(s.storage.bytes[s.pos..][0..src.len], src);
        s.pos += src.len;
        try s.terminate();
    }
    /// s_tolower edits the remaining text in place, including aliases.
    pub fn lower(s: *String) !void {
        for (std.mem.sliceTo(s.storage.bytes[s.pos..], 0)) |*c| c.* = std.ascii.toLower(c.*);
    }
    /// Like s_parse, consume trailing whitespace only. Leading whitespace
    /// therefore produces one empty field.
    pub fn parse(s: *String) ?Str {
        const rest = std.mem.sliceTo(s.storage.bytes[s.pos..], 0);
        if (rest.len == 0) return null;
        const quote = rest[0] == '\'' or rest[0] == '"';
        const start: usize = @intFromBool(quote);
        var end = start;
        while (end < rest.len) : (end += 1) {
            if (if (quote) rest[end] == rest[0] else whitespace(rest[end])) break;
        }
        var next = end + @as(usize, @intFromBool(quote and end < rest.len));
        while (next < rest.len and whitespace(rest[next])) next += 1;
        s.pos += next;
        return rest[start..end];
    }
    /// s_parse appends the next field to an existing destination.
    pub fn parseInto(s: *String, dest: *String) !bool {
        const field = s.parse() orelse return false;
        try dest.append(field);
        return true;
    }

    fn whitespace(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\n';
    }

    pub fn read(s: *String, r: *Io.Reader, count: usize) !usize {
        const start = s.pos;
        while (s.pos - start < count) {
            const take = @min(4096, count - (s.pos - start));
            try s.reserve(take + 1);
            const n = try r.readSliceShort(s.storage.bytes[s.pos..][0..take]);
            s.pos += n;
            if (n < take) break;
        }
        try s.terminate();
        return s.pos - start;
    }
    pub fn readLine(s: *String, r: *Io.Reader) !?Str {
        try s.terminate();
        var bio = @import("bio.zig").Biobuf{ .reader = r };
        const line = try bio.rdline('\n') orelse return null;
        const start = s.pos;
        try s.appendBytes(line);
        return s.bytes()[start..];
    }
    pub fn getLine(s: *String, r: *Io.Reader) !?Str {
        return s.logicalLine(r, .plain);
    }
    fn logicalLine(s: *String, r: *Io.Reader, mode: enum { plain, stack }) !?Str {
        try s.terminate();
        const start = s.pos;
        // s_getline skips physical comments. s_rdinstack interprets directives
        // and comments only after assembling a logical line.
        while (true) {
            const first = r.peekByte() catch |err| if (err == error.EndOfStream) return null else return err;
            if (whitespace(first) or first == '\r') {
                r.toss(1);
            } else if (mode == .plain and first == '#') {
                while (true) {
                    const c = r.takeByte() catch |err| if (err == error.EndOfStream) return null else return err;
                    if (c == '\n') break;
                }
            } else break;
        }
        while (true) {
            const c = r.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
            if (c == '\n') {
                if (mode == .stack and s.pos == start) continue;
                break;
            }
            if (c == '\r' and mode == .stack) continue;
            if (c == '\\') {
                // Bgetc returns -1 at EOF, which s_putc stores as a byte.
                const escaped = r.takeByte() catch |err| if (err == error.EndOfStream) 0xff else return err;
                if (escaped == '\n') continue;
                try s.put(c);
                try s.put(escaped);
            } else try s.put(c);
        }
        try s.terminate();
        return s.bytes()[start..];
    }
};

pub const InputStack = struct {
    const Frame = @import("bio.zig").Input;
    a: Alloc,
    io: Io,
    base: Io.Dir,
    frames: [32]*Frame = undefined,
    depth: usize = 0,

    pub fn init(a: Alloc, io: Io, base: Io.Dir, path: Str) !InputStack {
        var stack = InputStack{ .a = a, .io = io, .base = base };
        try stack.push(path);
        return stack;
    }
    fn push(stack: *InputStack, path: Str) !void {
        if (stack.depth == stack.frames.len) return error.IncludesTooDeep;
        const frame = try stack.a.create(Frame);
        errdefer stack.a.destroy(frame);
        try frame.open(stack.io, stack.base, path);
        stack.frames[stack.depth] = frame;
        stack.depth += 1;
    }
    fn pop(stack: *InputStack) void {
        stack.depth -= 1;
        const frame = stack.frames[stack.depth];
        frame.term();
        stack.a.destroy(frame);
    }
    pub fn deinit(stack: *InputStack) void {
        while (stack.depth != 0) stack.pop();
    }
    pub fn next(stack: *InputStack, dest: *String) !?Str {
        while (stack.depth != 0) {
            const frame = stack.frames[stack.depth - 1];
            const line = try dest.logicalLine(frame.bio.reader, .stack) orelse {
                stack.pop();
                continue;
            };
            if (line.len == 0 or line[0] != '#') return line;
            dest.pos -= line.len;
            if (std.mem.startsWith(u8, line, "#include ") or std.mem.startsWith(u8, line, "#include\t")) {
                const path = std.mem.trimStart(u8, line[8..], " \t");
                stack.push(path) catch |err| switch (err) {
                    error.FileNotFound, error.AccessDenied => {},
                    else => return err,
                };
            }
            try dest.terminate();
        }
        return null;
    }
};

test "sharing, cursor parsing, fixed buffers and binary append" {
    const t = std.testing;
    var s = try String.copy(t.allocator, "A 'two words' \"B C\"");
    defer s.deinit();
    var other = s.retain();
    defer other.deinit();
    try t.expectError(error.SharedString, s.put('x'));
    try other.restart();
    try t.expectEqualStrings("A", other.parse().?);
    try other.lower();
    try t.expectEqualStrings("two words", other.parse().?);
    try t.expectEqualStrings("b c", other.parse().?);
    try t.expect(other.parse() == null);
    try t.expectEqualStrings("A 'two words' \"B C\"", s.text());
    try s.reset();
    try s.appendBytes("a\x00z");
    for (0..7) |_| try s.appendBytes(s.bytes());
    try t.expectEqual(384, s.bytes().len);
    try t.expectEqualStrings("a", s.text());
    var buf: [4]u8 = undefined;
    var fixed = try String.array(t.allocator, &buf);
    defer fixed.deinit();
    try fixed.appendN("abcd", 3);
    try t.expectError(error.FixedBuffer, fixed.append("x"));
    try t.expectEqualStrings("abc", fixed.text());
}
test "nested input restores the outer reader" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "outer", .data = " # comment\r\nfirst\n#include inner\n#include absent\nlast" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "inner", .data = "  in\\\nside\r\n" });
    var stack = try InputStack.init(t.allocator, t.io, tmp.dir, "outer");
    defer stack.deinit();
    var s = try String.init(t.allocator, 0);
    defer s.deinit();
    for ([_]Str{ "first", "inside", "last" }) |expected| try t.expectEqualStrings(expected, (try stack.next(&s)).?);
    try t.expect(try stack.next(&s) == null);
    try t.expectEqualStrings("firstinsidelast", s.text());
}

test "raw reads, newline preservation and logical lines" {
    const t = std.testing;
    var s = try String.init(t.allocator, 0);
    defer s.deinit();
    var input = Io.Reader.fixed("abcd\n # ignored\n\n  two\\\nparts\nend");
    try t.expectEqual(2, try s.read(&input, 2));
    try t.expectEqualStrings("cd\n", (try s.readLine(&input)).?);
    try t.expectEqualStrings("twoparts", (try s.getLine(&input)).?);
    try t.expectEqualStrings("end", (try s.getLine(&input)).?);
    try t.expect(try s.getLine(&input) == null);
    try t.expectEqualStrings("abcd\ntwopartsend", s.bytes());
}

test "physical comments, continuation whitespace and an escaped EOF" {
    const t = std.testing;
    const data = "  #comment\\\n  kept\r\n\\\n  spaces\n\\\n\nnext\ntrailing\\";
    var s = try String.copy(t.allocator, "prefix");
    defer s.deinit();
    var r = Io.Reader.fixed(data);
    for ([_]Str{ "kept\r", "  spaces", "", "next", "trailing\\\xff" }) |want| {
        try t.expectEqualStrings(want, (try s.getLine(&r)).?);
    }
    try t.expect(try s.getLine(&r) == null);
    try t.expectEqualStrings("prefixkept\r  spacesnexttrailing\\\xff", s.bytes());

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "lines", .data = data });
    var stack = try InputStack.init(t.allocator, t.io, tmp.dir, "lines");
    defer stack.deinit();
    try s.reset();
    for ([_]Str{ "  spaces", "next", "trailing\\\xff" }) |want| {
        try t.expectEqualStrings(want, (try stack.next(&s)).?);
    }
    try t.expect(try stack.next(&s) == null);
}

test "plain comments do not need destination space" {
    const t = std.testing;
    var buffer: [3]u8 = undefined;
    var s = try String.array(t.allocator, &buffer);
    defer s.deinit();
    var r = Io.Reader.fixed("# long ignored comment\nok\n# last");
    try t.expectEqualStrings("ok", (try s.getLine(&r)).?);
    try t.expect(try s.getLine(&r) == null);
}

test "s_unique clones text at the terminator and s_tolower changes aliases" {
    const t = std.testing;
    var s = try String.copy(t.allocator, "a HELLO");
    defer s.deinit();
    try s.restart();
    var dest = try String.copy(t.allocator, "prefix:");
    defer dest.deinit();
    try t.expect(try s.parseInto(&dest));
    try t.expectEqualStrings("prefix:a", dest.text());
    var cloned = s.retain();
    defer cloned.deinit();
    try cloned.unique();
    try t.expectEqualStrings("a HELLO", cloned.bytes());
    try t.expectEqualStrings("a ", s.bytes());
    var alias = s.retain();
    defer alias.deinit();
    try alias.lower();
    try t.expectEqualStrings("a hello", s.text());
    try t.expect(try s.parseInto(&dest));
    try t.expect(!try s.parseInto(&dest));
    try t.expectEqualStrings("prefix:ahello", dest.text());

    try s.reset();
    try s.appendBytes("a\x00b");
    var text = s.retain();
    defer text.deinit();
    try text.unique();
    try t.expectEqualStrings("a", text.bytes());
    try t.expectEqualStrings("a\x00b", s.bytes());
}
