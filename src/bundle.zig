const std = @import("std");
const Io = std.Io;
const Str = []const u8;

fn word(out: *Io.Writer, s: Str) !void {
    const wrap = s.len == 0 or for (s) |b| {
        if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "_./+-", b) == null) break true;
    } else false;
    if (wrap) try out.writeByte('\'');
    for (s) |b| if (b == '\'') try out.writeAll("'\\''") else try out.writeByte(b);
    if (wrap) try out.writeByte('\'');
}
pub fn run(io: Io, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    try out.writeAll("# To unbundle, run this file\n");
    for (args) |name| {
        if (std.mem.indexOfAny(u8, name, "\r\n") != null) return error.InvalidFileName;
        try out.writeAll("echo ");
        try word(out, name);
        try out.writeAll("\nsed 's/.//' >");
        try word(out, name);
        try out.writeAll(" <<'//GO.SYSIN DD ");
        for (name) |b| if (b == '\'') try out.writeAll("'\\''") else try out.writeByte(b);
        try out.writeAll("'\n");
        if (Io.Dir.cwd().openFile(io, name, .{})) |file| {
            defer file.close(io);
            var buf: [8192]u8 = undefined;
            var r = file.readerStreaming(io, &buf);
            var bol = true;
            while (true) {
                const ch = r.interface.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
                if (bol) try out.writeByte('-');
                try out.writeByte(ch);
                bol = ch == '\n';
            }
        } else |err| std.debug.print("sed: {s}: {s}\n", .{ name, @import("metadata.zig").errorText(err) });
        try out.print("//GO.SYSIN DD {s}\n", .{name});
    }
    return 0;
}
