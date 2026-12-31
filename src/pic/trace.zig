// Grap parses a buffer after expansion. Keep the file transitions until the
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

pub const Trace = struct {
    const Change = struct {
        expanded: usize,
        origin: Origin,
        offset: usize,
        directive: ?usize,
        // A macro occupies a span of output but a single point in the
        // caller's input, just after the invocation.
        replacement_end: ?usize = null,
    };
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
        const start = if (std.mem.findScalarLast(u8, expanded[0..at], '\n')) |i| i + 1 else 0;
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
