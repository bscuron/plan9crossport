const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const utf = @import("utf.zig");
const metadata = @import("metadata.zig");
const Args = []const [:0]const u8;
const windows = @import("builtin").os.tag == .windows;
const Mode = if (windows) u32 else std.posix.termios;
const Win = struct {
    extern "kernel32" fn GetConsoleMode(std.os.windows.HANDLE, *u32) callconv(.winapi) i32;
    extern "kernel32" fn SetConsoleMode(std.os.windows.HANDLE, u32) callconv(.winapi) i32;
};
fn silence(file: Io.File) !Mode {
    if (windows) {
        var mode: u32 = 0;
        if (Win.GetConsoleMode(file.handle, &mode) == 0 or Win.SetConsoleMode(file.handle, mode & ~@as(u32, 6)) == 0) return error.NotConsole;
        return mode;
    }
    const saved = try std.posix.tcgetattr(file.handle);
    var mode = saved;
    mode.lflag.ECHO = false;
    mode.lflag.ICANON = false;
    try std.posix.tcsetattr(file.handle, .NOW, mode);
    return saved;
}
fn restore(file: Io.File, saved: Mode) void {
    if (windows) {
        _ = Win.SetConsoleMode(file.handle, saved);
    } else std.posix.tcsetattr(file.handle, .NOW, saved) catch {};
}
fn usage() u8 {
    std.debug.print("usage: readcons [-s] [-d default] prompt\n", .{});
    return 1;
}
pub fn readcons(io: Io, a: Alloc, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var quiet = false;
    var default: ?Str = null;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const flags = args[0];
        args = args[1..];
        if (std.mem.eql(u8, flags, "--")) break;
        for (flags[1..], 2..) |flag, i| switch (flag) {
            's' => quiet = true,
            'd' => {
                if (flags.len > i) default = flags[i..] else {
                    if (args.len == 0) return usage();
                    default = args[0];
                    args = args[1..];
                }
                break;
            },
            else => return usage(),
        };
    }
    if (args.len != 1) return usage();
    const answer = try readPrompt(io, a, args[0], default, quiet) orelse return 1;
    defer {
        std.crypto.secureZero(u8, answer);
        a.free(answer);
    }
    try out.print("{f}\n", .{utf.fmtString(answer)});
    return 0;
}

/// Read from the controlling terminal, independently of stdin and stdout.
/// A cancelled or unavailable prompt returns null. The caller owns the raw
/// bytes and should erase a secret answer before freeing it.
pub fn readPrompt(io: Io, a: Alloc, prompt: Str, default: ?Str, secret: bool) !?[]u8 {
    return promptChecked(io, a, prompt, default, secret) catch |err| switch (err) {
        error.OutOfMemory, error.ReadFailed, error.WriteFailed => return err,
        else => return null,
    };
}

/// Keep terminal setup errors for callers that report lib9's %r.
pub fn promptChecked(io: Io, a: Alloc, prompt: Str, default: ?Str, secret: bool) !?[]u8 {
    const cwd = Io.Dir.cwd();
    const input = try cwd.openFile(io, if (windows) "CONIN$" else "/dev/tty", .{ .mode = if (windows) .read_only else .read_write });
    defer input.close(io);
    const terminal = if (windows) try cwd.openFile(io, "CONOUT$", .{ .mode = .write_only }) else input;
    defer if (windows) terminal.close(io);
    const saved = if (secret) try silence(input) else null;
    defer if (saved) |mode| {
        restore(input, mode);
        terminal.writeStreamingAll(io, "\n") catch {};
    };
    var buf: [1]u8 = undefined;
    var r = input.readerStreaming(io, &buf);
    var w = terminal.writerStreaming(io, &.{});
    return readLine(a, &r.interface, &w.interface, prompt, default);
}

fn showPrompt(out: *Io.Writer, prompt: Str, default: ?Str) !void {
    try utf.writeFmtString(out, prompt);
    if (default) |value| try out.print("[{f}]", .{utf.fmtString(value)});
    try out.writeAll(": ");
    try out.flush();
}

fn readLine(a: Alloc, in: *Io.Reader, out: *Io.Writer, prompt: Str, default: ?Str) !?[]u8 {
    try showPrompt(out, prompt, default);
    var text: std.ArrayList(u8) = .empty;
    defer {
        std.crypto.secureZero(u8, text.allocatedSlice());
        text.deinit(a);
    }
    while (true) {
        const c = in.takeByte() catch |err| if (err == error.EndOfStream) break else return err;
        switch (c) {
            0x7f => return null,
            4, '\n', '\r' => break,
            // lib9 appends at strlen(s), overwriting any embedded NUL.
            0 => {},
            8 => _ = text.pop(),
            0x15 => {
                text.clearRetainingCapacity();
                try out.writeByte('\n');
                try showPrompt(out, prompt, default);
            },
            else => {
                if (text.capacity == text.items.len) {
                    var larger = try std.ArrayList(u8).initCapacity(a, @max(64, text.capacity * 2));
                    larger.appendSliceAssumeCapacity(text.items);
                    std.crypto.secureZero(u8, text.allocatedSlice());
                    text.deinit(a);
                    text = larger;
                }
                text.appendAssumeCapacity(c);
            },
        }
    }
    const answer = if (text.items.len == 0) std.mem.sliceTo(default orelse "", 0) else text.items;
    return try a.dupe(u8, answer);
}

test "readcons preserves bytes, handles editing and emits the lib9 prompt" {
    const t = std.testing;
    const long: [256]u8 = @splat('a');
    const Case = struct { input: Str, default: ?Str = null, answer: ?Str, output: Str = "prompt: " };
    for ([_]Case{
        .{ .input = "", .answer = "" },
        .{ .input = "\x00\n", .default = "foo\x00bar", .answer = "foo", .output = "prompt[foo]: " },
        .{ .input = "a\x00b\r", .answer = "ab" },
        .{ .input = "é\x08\n", .answer = "\xc3" },
        .{ .input = "\x08\xff\n", .answer = "\xff" },
        .{ .input = "old\x15new\x04", .default = "foo", .answer = "new", .output = "prompt[foo]: \nprompt[foo]: " },
        .{ .input = "x\x7f", .answer = null },
        .{ .input = &long ++ "\n", .answer = &long },
    }) |case| {
        var r = Io.Reader.fixed(case.input);
        var w = Io.Writer.Allocating.init(t.allocator);
        defer w.deinit();
        const answer = try readLine(t.allocator, &r, &w.writer, "prompt", case.default);
        defer if (answer) |value| t.allocator.free(value);
        try t.expectEqualStrings(case.output, w.written());
        if (case.answer) |value| try t.expectEqualStrings(value, answer.?) else try t.expect(answer == null);
    }
}

fn openFailure(io: Io, name: Str, path: Str, err: anyerror) void {
    std.debug.print("{f}: can't open {f}: {s}\n", .{
        utf.fmtString(name), utf.fmtString(path), metadata.errorText(metadata.pathError(io, path, err)),
    });
}

fn openLog(io: Io, name: Str, path: Str) ?Io.File {
    const file = Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch |err| {
        openFailure(io, name, path, err);
        return null;
    };
    // auxclog also accepts unseekable logs such as pipes.
    if (file.length(io)) |end| io.vtable.fileSeekTo(io.userdata, file, end) catch {} else |_| {}
    return file;
}

pub fn clog(io: Io, zone: ?Str, name: Str, args: Args) !u8 {
    if (args.len != 2) {
        std.debug.print("usage: {f} console logfile \n", .{utf.fmtString(name)});
        return 1;
    }
    const stdin = std.mem.eql(u8, args[0], "-");
    const input = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(io, args[0], .{}) catch |err| {
        openFailure(io, name, args[0], err);
        return 1;
    };
    defer if (!stdin) input.close(io);
    var log = openLog(io, name, args[1]);
    defer if (log) |file| file.close(io);
    var r: @import("bio.zig").Input = undefined;
    r.init(io, input);
    defer r.term();
    while (true) {
        const line = (r.bio.rdline('\n') catch break) orelse {
            if (r.bio.line_len == 0) break;
            r.bio.flush();
            continue;
        };
        var stamp: [128]u8 = undefined;
        var d = Io.Writer.fixed(&stamp);
        try @import("calendar.zig").writeDate(io, zone, Io.Timestamp.now(io, .real).toSeconds(), &d);
        // lib9 %s may expand each malformed byte to a three-byte Runeerror.
        var bytes: [r.buffer.len * 3 + 22]u8 = undefined;
        const msg = try std.fmt.bufPrint(&bytes, "{s}: {f}\n", .{ stamp[0..19], utf.fmtString(line[0 .. line.len - 1]) });
        // An initial open failure behaves like a failed write. Reopen
        // once per complete record and ignore failure of the retry.
        if (log) |file| {
            if (file.writeStreamingAll(io, msg)) |_| continue else |_| file.close(io);
        }
        log = openLog(io, name, args[1]);
        if (log) |file| file.writeStreamingAll(io, msg) catch {};
    }
    return 0;
}
