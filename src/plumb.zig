const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Allocator = std.mem.Allocator;

pub const Attribute = struct { name: Str, value: Str };
// Field slices borrow the input. Use an arena for the list and decoded values.
pub const Message = struct {
    src: Str = "",
    dst: Str = "",
    wdir: Str = "",
    kind: Str = "text",
    attrs: std.ArrayList(Attribute) = .empty,
    data: Str = "",

    pub fn lookup(m: Message, key: Str) ?Str {
        for (m.attrs.items) |attr| if (std.mem.eql(u8, attr.name, key)) return attr.value;
        return null;
    }
    pub fn addAttrs(m: *Message, a: Allocator, input: Str) !void {
        var rest = input;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t");
            const n = std.mem.findAny(u8, rest, " \t\n=") orelse break;
            if (rest[n] != '=') break;
            const key = rest[0..n];
            rest = rest[n + 1 ..];
            var val: std.ArrayList(u8) = .empty;
            var quoted = false;
            while (rest.len > 0 and rest[0] != '\n') {
                const ch = rest[0];
                rest = rest[1..];
                if (ch == '\'') {
                    if (quoted and rest.len > 0 and rest[0] == '\'') rest = rest[1..] else {
                        quoted = !quoted;
                        continue;
                    }
                } else if (!quoted and (ch == ' ' or ch == '\t')) break;
                try val.append(a, ch);
            }
            try m.attrs.append(a, .{ .name = key, .value = val.items });
        }
    }
    pub fn pack(m: Message, w: *Io.Writer) !void {
        try w.print("{s}\n{s}\n{s}\n{s}\n", .{ m.src, m.dst, m.wdir, m.kind });
        for (m.attrs.items, 0..) |attr, i| {
            if (i > 0) try w.writeByte(' ');
            try w.print("{s}=", .{attr.name});
            if (std.mem.findAny(u8, attr.value, " '=\t") == null) {
                try w.writeAll(attr.value);
                continue;
            }
            try w.writeByte('\'');
            for (attr.value) |ch| {
                try w.writeByte(ch);
                if (ch == '\'') try w.writeByte(ch);
            }
            try w.writeByte('\'');
        }
        try w.print("\n{d}\n{s}", .{ m.data.len, m.data });
    }
    pub fn unpack(a: Allocator, input: *Str) !Message {
        var fields: [6]Str = undefined;
        var rest = input.*;
        for (&fields) |*f| {
            const n = std.mem.findScalar(u8, rest, '\n') orelse return error.Incomplete;
            f.* = rest[0..n];
            rest = rest[n + 1 ..];
        }
        const len = try std.fmt.parseInt(usize, fields[5], 10);
        if (len > rest.len) return error.Incomplete;
        var m = Message{ .src = fields[0], .dst = fields[1], .wdir = fields[2], .kind = fields[3], .data = rest[0..len] };
        try m.addAttrs(a, fields[4]);
        input.* = rest[len..];
        return m;
    }
};

test "binary message framing, quoted attributes, duplicate keys and short reads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = "src\nedit\n/tmp\ntext\na='one ''two'' =' a=2 b=\n3\nx\x00y";
    var data: Str = raw[0 .. raw.len - 1];
    try std.testing.expectError(error.Incomplete, Message.unpack(a, &data));
    data = raw ++ "next";
    const m = try Message.unpack(a, &data);
    try std.testing.expectEqualStrings("next", data);
    try std.testing.expectEqualStrings("one 'two' =", m.lookup("a").?);
    var w = Io.Writer.Allocating.init(a);
    try m.pack(&w.writer);
    try std.testing.expectEqualStrings(raw, w.written());
}
