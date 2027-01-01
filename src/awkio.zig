// Persistent awk redirections. Each stream stays open until close() or exit.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const eq = @import("awkparse.zig").eq;
const Mode = enum { file_in, file_out, pipe_in, pipe_out };
fn shell(io: Io, cmd: Str, mode: ?Mode) !std.process.Child {
    const win = @import("builtin").os.tag == .windows;
    const argv: []const Str = if (win) &.{ "cmd.exe", "/D", "/S", "/C", cmd } else &.{ "/bin/sh", "-c", cmd };
    return std.process.spawn(io, .{ .argv = argv, .stdin = if (mode == .pipe_out) .pipe else .inherit, .stdout = if (mode == .pipe_in) .pipe else .inherit });
}
pub fn system(io: Io, cmd: Str) !u8 {
    var child = try shell(io, cmd, null);
    return switch (try child.wait(io)) {
        .exited => |status| status,
        else => 1,
    };
}
const Stream = struct {
    name: Str,
    mode: Mode,
    child: ?std.process.Child = null,
    file: Io.File = undefined,
    reader: Io.File.Reader = undefined,
    buf: [8192]u8 = undefined,
    fn close(s: *Stream, io: Io, a: Alloc) void {
        if (s.mode != .file_in or !eq(s.name, "-")) s.file.close(io);
        if (s.child) |*child| {
            child.stdout = null;
            child.stdin = null;
            _ = child.wait(io) catch {};
        }
        a.free(s.name);
        a.destroy(s);
    }
};
pub const Streams = struct {
    a: Alloc,
    io: Io,
    files: std.ArrayList(*Stream) = .empty,
    pub fn deinit(ss: *Streams) void {
        for (ss.files.items) |s| s.close(ss.io, ss.a);
        ss.files.deinit(ss.a);
    }
    // Redirected writes go directly to the file. A named fflush only
    // needs to look up the stream, without creating or reopening it.
    pub fn isOpen(ss: *const Streams, name: Str) bool {
        for (ss.files.items) |s| if (eq(name, s.name)) return true;
        return false;
    }
    pub fn close(ss: *Streams, name: Str) void {
        var i: usize = 0;
        while (i < ss.files.items.len) {
            if (eq(ss.files.items[i].name, name)) {
                const s = ss.files.swapRemove(i);
                s.close(ss.io, ss.a);
            } else i += 1;
        }
    }
    fn open(ss: *Streams, mode: Mode, name: Str, append: bool) !*Stream {
        if (name.len == 0) return error.EmptyFilename;
        for (ss.files.items) |s| if (s.mode == mode and eq(s.name, name)) return s;
        // The pinned awk reserves three of its 20 FOPEN_MAX slots for
        // the standard streams. Reusing an open name consumes no slot.
        if (ss.files.items.len >= 17) return error.TooManyStreams;
        try ss.files.ensureUnusedCapacity(ss.a, 1);
        const s = try ss.a.create(Stream);
        errdefer ss.a.destroy(s);
        s.* = .{ .mode = mode, .name = try ss.a.dupe(u8, name) };
        errdefer ss.a.free(s.name);
        const io = ss.io;
        switch (mode) {
            .file_in => s.file = if (eq(name, "-")) Io.File.stdin() else try Io.Dir.cwd().openFile(io, name, .{}),
            .file_out => {
                s.file = try Io.Dir.cwd().createFile(io, name, .{ .truncate = !append });
                errdefer s.file.close(io);
                if (append) try io.vtable.fileSeekTo(io.userdata, s.file, try s.file.length(io));
            },
            .pipe_out, .pipe_in => {
                s.child = try shell(io, name, mode);
                s.file = if (mode == .pipe_in) s.child.?.stdout.? else s.child.?.stdin.?;
            },
        }
        if (mode == .file_in or mode == .pipe_in) s.reader = s.file.readerStreaming(io, &s.buf);
        ss.files.appendAssumeCapacity(s);
        return s;
    }
    pub fn output(ss: *Streams, op: Str, name: Str) !Io.File {
        if (!eq(op, "|") and eq(name, "/dev/stderr")) return .stderr();
        return (try ss.open(if (eq(op, "|")) .pipe_out else .file_out, name, eq(op, ">>"))).file;
    }
    pub fn reader(ss: *Streams, pipe: bool, name: Str, stdin: *Io.Reader) !*Io.Reader {
        if (!pipe and eq(name, "/dev/stdin")) return stdin;
        const stream = try ss.open(if (pipe) .pipe_in else .file_in, name, false);
        // "-" occupies a separate slot but shares stdin's buffered data.
        if (!pipe and eq(name, "-")) return stdin;
        return &stream.reader.interface;
    }
};
