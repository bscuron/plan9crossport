// src/cmd/index/make.index, using the bundled awk and sort implementations.
// The awk bodies in index/ retain the original source lines. Diagnostics
// use stderr directly in place of the scripts' shell pipes to cat.
const std = @import("std");
const Io = std.Io;
const Command = @import("command.zig").Command;
const Args = []const [:0]const u8;
const Env = std.process.Environ.Map;

const Pipeline = struct {
    io: Io,
    a: std.mem.Allocator,
    env: *const Env,

    fn stage(p: Pipeline, cmd: Command, args: Args, input: ?*Io.Reader, out: *Io.Writer) !u8 {
        const prefix: Args = switch (cmd) {
            .@"range.sort" => &.{ "-u", "-t\t", "+0", "-1", "+2n", "+1", "-2" },
            .@"final.sort" => &.{ "-t\t", "+0fd", "-1", "+0f", "-1" },
            inline .doclean, .deroman, .@"range.prep", .rotate, .@"range.collapse", .reroman, .@"num.collapse", .@"gen.key", .@"see.prep", .hierarchy, .format => |tag| &.{@embedFile("index/" ++ @tagName(tag) ++ ".awk")},
            else => unreachable,
        };
        const argv = try std.mem.concat(p.a, [:0]const u8, &.{ prefix, args });
        defer p.a.free(argv);
        return switch (cmd) {
            .@"range.sort", .@"final.sort" => @import("sort.zig").run(p.io, p.a, p.env.get("TMPDIR") orelse p.env.get("TEMP") orelse ".", argv, out),
            else => @import("awk.zig").runProgram(p.io, p.a, p.env, argv, out, .{ .input = input }),
        };
    }

    fn save(p: Pipeline, name: []const u8, cmd: Command, args: Args, input: ?*Io.Reader) !void {
        const io = p.io;
        var dest = try Io.Dir.cwd().createFileAtomic(io, name, .{ .replace = true });
        defer dest.deinit(io);
        var buf: [8192]u8 = undefined;
        var writer = dest.file.writerStreaming(io, &buf);
        // The reference shell continues after a stage reports an error.
        _ = try p.stage(cmd, args, input, &writer.interface);
        try writer.interface.flush();
        try dest.replace(io);
    }
};

pub fn run(io: Io, a: std.mem.Allocator, env: *const Env, cmd: Command, args: Args, out: *Io.Writer) !u8 {
    const p = Pipeline{ .io = io, .a = a, .env = env };
    if (cmd != .@"make.index") return p.stage(cmd, args, null, out);

    try p.save("foo1", .doclean, args, null);
    try p.save("foo2", .deroman, &.{"foo1"}, null);
    try p.save("foo3", .@"range.prep", &.{"foo2"}, null);
    try p.save("foo4", .rotate, &.{"foo3"}, null);
    try p.save("foo5", .@"range.sort", &.{"foo4"}, null);
    try p.save("foo6", .@"range.collapse", &.{"foo5"}, null);
    try p.save("foo7", .reroman, &.{"foo6"}, null);
    try p.save("foo8", .@"num.collapse", &.{"foo7"}, null);
    try p.save("foo9", .@"gen.key", &.{"foo8"}, null);
    var see = Io.Writer.Allocating.init(a);
    defer see.deinit();
    _ = try p.stage(.@"see.prep", &.{"see.terms"}, null, &see.writer);
    var pipe = Io.Reader.fixed(see.written());
    try p.save("foo.see", .@"gen.key", &.{}, &pipe);
    try p.save("foo.regular", .@"final.sort", &.{ "foo9", "foo.see" }, null);
    try p.save("foo.hier", .hierarchy, &.{"foo.regular"}, null);
    try p.save("foo.all", .format, &.{"foo.hier"}, null);
    const file = try Io.Dir.cwd().openFile(io, "foo.all", .{});
    defer file.close(io);
    var buf: [8192]u8 = undefined;
    var reader = file.readerStreaming(io, &buf);
    _ = try reader.interface.streamRemaining(out);
    return 0;
}

test "rotated index terms preserve quoted tildes and explicit keys" {
    const t = std.testing;
    const env = Env.init(t.allocator);
    const pipeline = Pipeline{ .io = t.io, .a = t.allocator, .env = &env };
    var reader = Io.Reader.fixed("red~apple tree\ta\t3\n%~ %key tilde\tb\t7\n");
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try t.expectEqual(0, try pipeline.stage(.rotate, &.{}, &reader, &out));
    try t.expectEqualStrings("red apple tree\ta\t3\ntree, red apple\ta\t3\n%~ %key tilde\tb\t7\n", out.buffered());
}
