const std = @import("std");
const Io = std.Io;
const Str = []const u8;

// Reservoir sampling gives each newline-terminated entry the same chance.
fn choose(io: Io, a: std.mem.Allocator, reader: *Io.Reader, out: *Io.Writer) !void {
    var line = Io.Writer.Allocating.init(a);
    defer line.deinit();
    var choice = Io.Writer.Allocating.init(a);
    defer choice.deinit();
    var count: u64 = 0;
    while (true) {
        line.clearRetainingCapacity();
        _ = try reader.streamDelimiterEnding(&line.writer, '\n');
        if (reader.seek == reader.end) break;
        reader.toss(1);
        count += 1;
        var random: u64 = undefined;
        io.random(std.mem.asBytes(&random));
        if (random % count == 0) std.mem.swap(Io.Writer.Allocating, &line, &choice);
    }
    try out.print("{s}\n", .{std.mem.sliceTo(choice.written(), 0)});
}

pub fn run(io: Io, a: std.mem.Allocator, root: ?Str, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const custom = if (args.len == 0 and root != null) try std.fs.path.join(a, &.{ root.?, "lib", "fortunes" }) else null;
    defer if (custom) |p| a.free(p);
    const path: ?Str = if (args.len > 0) args[0] else custom;
    if (path) |name| {
        const file = Io.Dir.cwd().openFile(io, name, .{}) catch {
            try out.writeAll("Misfortune!\n");
            return 1;
        };
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var input = file.readerStreaming(io, &buf);
        try choose(io, a, &input.interface, out);
    } else {
        var input = Io.Reader.fixed(@embedFile("data/fortunes"));
        try choose(io, a, &input, out);
    }
    return 0;
}

test "fortune excludes incomplete records" {
    var in = Io.Reader.fixed("one\nincomplete");
    var buf: [16]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try choose(std.testing.io, std.testing.allocator, &in, &out);
    try std.testing.expectEqualStrings("one\n", out.buffered());
}
