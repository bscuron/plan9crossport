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
    };
    changes: std.ArrayList(Change) = .empty,
    emitted: usize = 0,
    failure: ?struct { path: Str, err: anyerror } = null,

    pub fn record(t: *Trace, a: std.mem.Allocator, expanded: usize, origin: Origin, offset: usize, directive: ?usize) !void {
        try t.changes.append(a, .{ .expanded = expanded, .origin = origin, .offset = offset, .directive = directive });
    }

    pub fn emit(t: *Trace, out: *std.Io.Writer, through: usize) !void {
        while (t.emitted < t.changes.items.len) : (t.emitted += 1) {
            const event = t.changes.items[t.emitted];
            if (event.expanded > through) break;
            if (event.directive) |line| try out.print(".lf {d} {s}\n", .{ line, event.origin.file });
        }
    }

    pub fn locate(t: Trace, position: *usize) ?Origin {
        var i = t.changes.items.len;
        while (i != 0) {
            i -= 1;
            const event = t.changes.items[i];
            if (event.expanded > position.*) continue;
            position.* = @min(event.origin.input.len, event.offset + position.* - event.expanded);
            return event.origin;
        }
        return null;
    }
};
