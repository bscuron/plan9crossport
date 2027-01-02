// Pic and grap parse a buffer after expansion. Keep the file transitions until the
// parser reaches them, so an error cannot emit later .lf directives.
const std = @import("std");
const Str = []const u8;
pub const Origin = struct {
    file: Str,
    first: usize,
    input: Str,
    // After an error in an included file grap resumes at the outer copy.
    resume_at: ?usize = null,
};

pub const Thru = struct { text: Str, until: ?Str, history: History, first: usize };
pub const Trace = struct {
    const Change = struct {
        expanded: usize,
        origin: Origin,
        offset: usize,
        directive: ?usize,
        // A macro occupies a span of output but a single point in the
        // caller's input, just after the invocation.
        replacement_end: ?usize = null,
        macro: enum { none, bare, call } = .none,
        thru: ?*const Thru = null,
    };
    history: ?*History = null,
    changes: std.ArrayList(Change) = .empty,
    emitted: usize = 0,
    calls: std.ArrayList(struct { at: usize, name: Str }) = .empty,
    failure: ?struct { path: Str, err: anyerror } = null,

    pub fn record(t: *Trace, a: std.mem.Allocator, expanded: usize, origin: Origin, offset: usize, directive: ?usize) !void {
        try t.changes.append(a, .{ .expanded = expanded, .origin = origin, .offset = offset, .directive = directive });
    }

    pub fn replace(t: *Trace, a: std.mem.Allocator, expanded: usize, origin: Origin, offset: usize) !usize {
        try t.record(a, expanded, origin, offset, null);
        return t.changes.items.len - 1;
    }

    // Reconstruct the lexer's context only on error. Its history includes
    // both the macro call and the text pushed back by the expansion.
    pub fn context(t: Trace, a: std.mem.Allocator, expanded: Str, at: usize) !Str {
        return t.contextFrom(a, expanded, 0, at);
    }

    pub fn contextFrom(t: Trace, a: std.mem.Allocator, expanded: Str, first: usize, at: usize) !Str {
        const start = if (std.mem.findScalarLast(u8, expanded[first..at], '\n')) |i| first + i + 1 else first;
        var out: std.ArrayList(u8) = .empty;
        var cursor = start;
        for (t.calls.items) |call| {
            if (call.at < start) continue;
            if (call.at > at) break;
            try out.appendSlice(a, expanded[cursor..call.at]);
            try out.appendSlice(a, call.name);
            cursor = call.at;
        }
        if (out.items.len == 0) return expanded[start..at];
        try out.appendSlice(a, expanded[cursor..at]);
        return out.items;
    }

    pub fn emit(t: *Trace, out: *std.Io.Writer, through: usize) !void {
        while (t.emitted < t.changes.items.len) : (t.emitted += 1) {
            const event = t.changes.items[t.emitted];
            if (event.expanded > through) break;
            if (event.directive) |line| try out.print(".lf {d} {s}\n", .{ line, event.origin.file });
        }
    }

    // At EOF fgets leaves the diagnostic buffer intact. The scanner read
    // the template delimiter twice, then returned an extra newline between
    // each pair of pushed rows.
    pub fn thruHistory(t: Trace, thru: *const Thru, expanded: Str, consumed: usize) History {
        var history = thru.history;
        var previous = thru.first;
        for (t.changes.items) |event| {
            if (event.expanded >= consumed) break;
            if (event.thru != thru) continue;
            const lines = std.mem.countScalar(u8, event.origin.input[previous..event.offset], '\n');
            for (0..lines) |_| history.add("\n");
            previous = event.offset;
            history.add(expanded[event.expanded..@min(event.replacement_end.?, consumed)]);
        }
        return history;
    }

    // eprint reads one physical line for its context. A thru template can
    // turn that line into many bytes, or no bytes for a blank line.
    pub fn afterRow(t: Trace, thru: *const Thru, consumed: usize, physical_end: usize) usize {
        for (t.changes.items) |event| {
            if (event.expanded < consumed or event.thru != thru) continue;
            if (event.offset >= physical_end) break;
            return event.replacement_end.?;
        }
        return consumed;
    }

    // A discarded physical line can itself contain macro invocations.
    // Count literal bytes only after its final replacement in this file.
    pub fn afterMacro(t: Trace, call: Change, physical_end: usize) usize {
        var last = call;
        for (t.changes.items) |event| {
            if (event.expanded < call.expanded or event.macro == .none) continue;
            if (event.origin.input.ptr != call.origin.input.ptr) continue;
            if (event.offset > physical_end) break;
            last = event;
        }
        return last.replacement_end.? + (physical_end -| last.offset);
    }

    pub fn locate(t: Trace, position: *usize) ?Change {
        var i = t.changes.items.len;
        while (i != 0) {
            i -= 1;
            const event = t.changes.items[i];
            if (event.expanded > position.*) continue;
            position.* = @min(event.origin.input.len, event.offset + (position.* -| (event.replacement_end orelse event.expanded)));
            return event;
        }
        return null;
    }
};

// pic/input.c uses a shared 200-byte diagnostic buffer. The leading
// sentinel reproduces the first-line NUL without reading before the array.
pub const History = struct {
    data: [201]u8 = @splat(0),
    pos: usize = 1,
    pub fn add(h: *History, text: Str) void {
        var rest = text;
        while (rest.len != 0) {
            if (h.pos == h.data.len) h.pos = 1;
            const n = @min(rest.len, h.data.len - h.pos);
            @memcpy(h.data[h.pos..][0..n], rest[0..n]);
            h.pos += n;
            rest = rest[n..];
        }
    }
    pub fn context(h: *const History, rest: ?Str, pushed_newline: bool) void {
        const prefix = h.data[0..h.pos];
        const end = prefix.len - @as(usize, @intFromBool(prefix[prefix.len - 1] == '\n'));
        const start = if (std.mem.findScalarLast(u8, prefix[0..end], '\n')) |i| i + 1 else 0;
        const line = prefix[start..];
        const mark = std.mem.findLastAny(u8, line, " \t\n") orelse 0;
        std.debug.print(" context is\n\t{s} >>> {s} <<< ", .{ line[0..mark], line[mark..] });
        if (pushed_newline) std.debug.print("\n", .{});
        if (rest) |tail| {
            const next = if (tail.len == 0) std.mem.sliceTo(h.data[1..], 0) else tail[0..@min(std.mem.sliceTo(tail, '\n').len + 1, tail.len, 199)];
            std.debug.print("{s}", .{next});
        }
    }
};
