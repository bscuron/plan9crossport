const std = @import("std");
const Io = std.Io;
const regexp = @import("regexp.zig");
const metadata = @import("metadata.zig");
const bio = @import("bio.zig");
const fmtString = @import("utf.zig").fmtString;
const Args = []const [:0]const u8;

fn usage() u8 {
    std.debug.print("usage: split [-n num] [-e exp] [-f stem] [-s suff] [-x] [-i] [file]\n", .{});
    return 1;
}

fn suffix(index: usize) [2]u8 {
    return .{ 'a' + @as(u8, @intCast(index / 26)), 'a' + @as(u8, @intCast(index % 26)) };
}

pub fn run(io: Io, alloc: std.mem.Allocator, argv: Args, _: *Io.Writer) !u8 {
    var args = argv;
    var stem: []const u8 = "x";
    var pattern: ?[]const u8 = null;
    var extension: []const u8 = "";
    var exclude = false;
    var ignore_case = false;
    var lines: u32 = 1000;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, next| {
            switch (flag) {
                'x' => exclude = true,
                'i' => ignore_case = true,
                'n', 'l', 'f', 's', 'e' => {
                    var value: []const u8 = arg[next..];
                    if (value.len == 0) {
                        if (args.len == 0) return usage();
                        value = args[0];
                        args = args[1..];
                    }
                    if (flag == 'f') stem = value;
                    if (flag == 'e') pattern = value;
                    if (flag == 's') extension = value;
                    if (flag == 'n' or flag == 'l') lines = @intCast(@max(1, @import("strtol.zig").atoi(value)));
                    break;
                },
                else => return usage(),
            }
        }
    }
    if (args.len > 1) return usage();
    const input = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[0], .{}) catch |err| {
        std.debug.print("split: can't open {f}: {s}\n", .{ fmtString(args[0]), metadata.errorText(metadata.pathError(io, args[0], err)) });
        return 1;
    };
    defer if (args.len != 0) input.close(io);
    var regex: ?regexp.Regex = null;
    defer if (regex) |*re| re.deinit();
    if (pattern) |pat| {
        const folded = if (ignore_case) try alloc.alloc(u8, pat.len) else null;
        defer if (folded) |buf| alloc.free(buf);
        var message: []const u8 = undefined;
        regex = regexp.compileDiagnostic(alloc, if (folded) |buf| std.ascii.lowerString(buf, pat) else pat, .{}, &message) catch {
            std.debug.print("regerror: {s}\n", .{message});
            return 1;
        };
    }
    var foldbuf: [bio.buffer_size]u8 = undefined;
    var reader: bio.Input = undefined;
    reader.init(io, input);
    defer reader.term();
    var output: ?bio.Writer = null;
    defer if (output) |*writer| writer.term() catch {};
    var index: usize = 0;
    var remaining: u32 = 0;
    while (reader.bio.rdline('\n') catch null) |line| {
        var capture: ?[]const u8 = null;
        var rotate = remaining == 0;
        if (regex) |*re| {
            const text = std.mem.sliceTo(line[0 .. line.len - 1], 0);
            const subject = if (ignore_case) std.ascii.lowerString(&foldbuf, text) else text;
            const match = try re.find(subject, 0);
            rotate = match != null;
            if (match) |m| {
                if (m.groups[1]) |span| capture = subject[span.start..span.end];
            }
        }
        if (rotate) {
            if (capture != null or index < 26 * 26) {
                if (output) |*writer| {
                    writer.term() catch {};
                    output = null;
                }
                const name = if (capture) |name|
                    try std.mem.concat(alloc, u8, &.{ name, extension })
                else
                    try std.fmt.allocPrint(alloc, "{s}{s}", .{ stem, suffix(index) });
                defer alloc.free(name);
                output = bio.Writer.open(io, .cwd(), name) catch |err| {
                    std.debug.print("grep: can't create {f}: {s}\n", .{ fmtString(name), metadata.errorText(metadata.pathError(io, name, err)) });
                    return 1;
                };
                if (capture == null) index += 1;
                if (regex != null and exclude) continue;
            } else if (index == 26 * 26) {
                std.debug.print("split: file {s}zz not split\n", .{stem});
                index += 1;
            }
            remaining = lines;
        }
        if (output) |*writer| writer.write(line) catch {};
        if (regex == null) remaining -= 1;
    }
    // Brdline stops at an incomplete or oversized line. Copy the rest to
    // the last open piece, even when the piece already has its line quota.
    if (regex == null) {
        var buf: [256]u8 = undefined;
        while (true) {
            const n = reader.bio.read(&buf) catch break;
            if (n == 0) break;
            if (output) |*writer| writer.write(buf[0..n]) catch {};
        }
    }
    return 0;
}

test "split rotates two-letter suffixes" {
    try std.testing.expectEqualStrings("aa", &suffix(0));
    try std.testing.expectEqualStrings("az", &suffix(25));
    try std.testing.expectEqualStrings("ba", &suffix(26));
    try std.testing.expectEqualStrings("zz", &suffix(675));
}
