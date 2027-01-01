// Direct runsftp fallback from netfilelib.rc.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Str = []const u8;
const windows = @import("builtin").os.tag == .windows;

/// The caller owns the unfiltered transcript. A failed sftp still returns
/// its output, without the DONE line used by netfilelib to detect success.
pub fn run(io: Io, a: Allocator, env: *const Env, system: Str, commands: Str) !Str {
    return batch(io, a, env, "sftp", system, commands);
}

fn batch(io: Io, a: Allocator, env: *const Env, program: Str, system: Str, commands: Str) !Str {
    // Redirect both streams to the same file as >$t.sftp1 >[2=1] does.
    // This preserves write order even when the child outputs a large reply
    // before consuming its next command.
    const tmp = env.get("TMPDIR") orelse env.get("TEMP") orelse if (windows) "." else "/tmp";
    var random: [16]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(a, "netfile-{x}.sftp1", .{random});
    defer a.free(name);
    const path = try std.fs.path.join(a, &.{ tmp, name });
    defer a.free(path);
    const dir = Io.Dir.cwd();
    const output = try dir.createFile(io, path, .{
        .read = true,
        .exclusive = true,
        .permissions = if (windows) .default_file else .fromMode(0o600),
    });
    defer if (windows) dir.deleteFile(io, path) catch {};
    defer output.close(io);
    if (!windows) try dir.deleteFile(io, path);

    var child = try std.process.spawn(io, .{
        .argv = &.{ program, "-b", if (windows) "-" else "/dev/stdin", system },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .{ .file = output },
        .stderr = .{ .file = output },
    });
    defer child.kill(io);
    // As in sed 's/^/-/' | sftp, the status is that of sftp. A child
    // rejecting a connection can close stdin before reading the batch.
    const input = child.stdin.?;
    var buf: [4096]u8 = undefined;
    var writer = input.writerStreaming(io, &buf);
    var rest = commands;
    while (rest.len > 0) {
        const n = if (std.mem.findScalar(u8, rest, '\n')) |i| i + 1 else rest.len;
        writer.interface.writeByte('-') catch break;
        writer.interface.writeAll(rest[0..n]) catch break;
        rest = rest[n..];
    }
    writer.interface.flush() catch {};
    input.close(io);
    child.stdin = null;
    const status = try child.wait(io);
    const suffix: Str = if (status == .exited and status.exited == 0) "DONE\n" else "";
    const size = std.math.cast(usize, (try output.stat(io)).size) orelse return error.FileTooBig;
    const bytes = try a.alloc(u8, try std.math.add(usize, size, suffix.len));
    errdefer a.free(bytes);
    if (try output.readPositionalAll(io, bytes[0..size], 0) != size) return error.EndOfStream;
    @memcpy(bytes[size..], suffix);
    return bytes;
}

test "netfilelib direct sftp prefixes commands and preserves merged output and exit status" {
    if (windows) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(t.io, "sftp", .{ .permissions = .fromMode(0o700) });
        defer f.close(t.io);
        try f.writeStreamingAll(t.io,
            \\#!/bin/sh
            \\[ "$#" = 3 ] && [ "$1" = -b ] && [ "$2" = /dev/stdin ] || exit 5
            \\printf 'Connecting to %s\n' "$3"
            \\while IFS= read -r line; do
            \\  printf 'sftp> %s\n' "$line"
            \\  printf 'error  \r\n' >&2
            \\done
            \\printf 'end\n'
            \\exit "$EXIT"
            \\
        );
    }
    const program = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "sftp" });
    defer t.allocator.free(program);
    var env = Env.init(t.allocator);
    defer env.deinit();
    try env.put("TMPDIR", std.fs.path.dirname(program).?);
    const transcript = "Connecting to dummy system\nsftp> -ls a b\nerror  \r\nsftp> -\nerror  \r\nsftp> -get c\nerror  \r\nend\n";
    for ([_]Str{ "0", "2" }, [_]Str{ transcript ++ "DONE\n", transcript }) |code, expected| {
        try env.put("EXIT", code);
        const result = try batch(t.io, t.allocator, &env, program, "dummy system", "ls a b\n\nget c\n");
        defer t.allocator.free(result);
        try t.expectEqualStrings(expected, result);
    }
}
