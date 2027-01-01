// Streaming I/O for Windows byte utilities. Inherited handles can be
// overlapped even though File.stdin/stdout mark them as blocking.
const std = @import("std");
const Io = std.Io;
const w = std.os.windows;
const nt = w.ntdll;

extern "kernel32" fn GetConsoleMode(w.HANDLE, *u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(w.HANDLE, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(w.HANDLE, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;

pub fn read(io: Io, file: Io.File, buf: []u8) !usize {
    _ = io;
    return transfer(false, file.handle, buf);
}

pub fn write(io: Io, file: Io.File, bytes: []const u8) !usize {
    _ = io;
    return transfer(true, file.handle, bytes);
}

fn transfer(comptime writing: bool, handle: w.HANDLE, bytes: if (writing) []const u8 else []u8) !usize {
    if (bytes.len == 0) return 0;
    const len = std.math.lossyCast(u32, bytes.len);
    const invalid = if (writing) error.NotOpenForWriting else error.NotOpenForReading;
    if (handle == w.INVALID_HANDLE_VALUE) return invalid;

    // Console handles need the Win32 translation layer. Keep redirected
    // files and pipes byte-transparent, including embedded Ctrl-Z and NUL.
    var mode: u32 = undefined;
    if (GetConsoleMode(handle, &mode) != 0) {
        var n: u32 = 0;
        const ok = if (writing) WriteFile(handle, bytes.ptr, len, &n, null) else ReadFile(handle, bytes.ptr, len, &n, null);
        if (ok == 0) return error.InputOutput;
        if (n == 0 and !writing) return error.EndOfStream;
        return n;
    }

    // Wait on this operation alone. Waiting on the file itself can wake
    // for another transfer while the kernel still holds our stack and data.
    var event: w.HANDLE = undefined;
    const access: w.ACCESS_MASK = .{ .SPECIFIC = .{ .bits = 2 }, .STANDARD = .{ .SYNCHRONIZE = true } };
    if (nt.NtCreateEvent(&event, access, null, .Notification, .FALSE) != .SUCCESS) return error.SystemResources;
    defer _ = nt.NtClose(event);

    var iosb: w.IO_STATUS_BLOCK = .{ .u = .{ .Status = .PENDING }, .Information = 0 };
    var status = if (writing)
        nt.NtWriteFile(handle, event, null, null, &iosb, bytes.ptr, len, null, null)
    else
        nt.NtReadFile(handle, event, null, null, &iosb, bytes.ptr, len, null, null);
    if (status == .PENDING) {
        while (nt.NtWaitForSingleObject(event, .FALSE, null) != .SUCCESS) {}
        status = iosb.u.Status;
    }
    switch (status) {
        .SUCCESS => {},
        .BUFFER_OVERFLOW => if (writing or iosb.Information == 0) return error.InputOutput,
        .END_OF_FILE, .PIPE_BROKEN, .PIPE_CLOSING, .PIPE_DISCONNECTED => return if (writing) error.BrokenPipe else error.EndOfStream,
        .INVALID_HANDLE, .OBJECT_TYPE_MISMATCH => return invalid,
        .ACCESS_DENIED => return error.AccessDenied,
        .FILE_IS_A_DIRECTORY => return error.IsDir,
        .FILE_LOCK_CONFLICT => return error.LockViolation,
        .PIPE_EMPTY => return error.WouldBlock,
        .NO_MEMORY, .INSUFFICIENT_RESOURCES, .QUOTA_EXCEEDED => return error.SystemResources,
        .DISK_FULL => return error.NoSpaceLeft,
        else => return error.InputOutput,
    }
    if (iosb.Information > len) return error.InputOutput;
    if (iosb.Information == 0 and !writing) return error.EndOfStream;
    return iosb.Information;
}

test "Windows byte transfers preserve file position, binary data and EOF" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const out = try tmp.dir.createFile(io, "bytes", .{});
    defer out.close(io);
    try t.expectEqual(3, try write(io, out, "a\x00\x1a"));
    try t.expectEqual(2, try write(io, out, "\r\n"));
    const in = try tmp.dir.openFile(io, "bytes", .{});
    defer in.close(io);
    var buf: [8]u8 = undefined;
    try t.expectEqual(2, try read(io, in, buf[0..2]));
    try t.expectEqual(3, try read(io, in, buf[2..]));
    try t.expectEqualStrings("a\x00\x1a\r\n", buf[0..5]);
    try t.expectError(error.EndOfStream, read(io, in, &buf));
    try t.expectError(error.AccessDenied, write(io, in, "x"));
    const invalid: Io.File = .{ .handle = w.INVALID_HANDLE_VALUE, .flags = .{ .nonblocking = false } };
    try t.expectError(error.NotOpenForWriting, write(io, invalid, "x"));
}

test "Windows inherited overlapped pipe transfers complete before returning" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var threaded: Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const handles = try threaded.windowsCreatePipe(.{
        .server = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
        .client = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
        .inbound = true,
        .outbound = true,
    });
    // Match the flags on inherited stdio even with asynchronous handles.
    const input: Io.File = .{ .handle = handles[0], .flags = .{ .nonblocking = false } };
    const output: Io.File = .{ .handle = handles[1], .flags = .{ .nonblocking = false } };
    defer input.close(io);
    const payload: [16384]u8 = @splat(0xc3);
    const Writer = struct {
        fn send(file: Io.File, bytes: []const u8) !usize {
            defer file.close(t.io);
            return write(t.io, file, bytes);
        }
    };
    var task = try io.concurrent(Writer.send, .{ output, &payload });
    var buf: [2048]u8 = undefined;
    var total: usize = 0;
    while (read(io, input, &buf)) |n| {
        try t.expectEqualSlices(u8, payload[0..n], buf[0..n]);
        total += n;
    } else |err| if (err != error.EndOfStream) return err;
    try t.expectEqual(payload.len, try task.await(io));
    try t.expectEqual(payload.len, total);
    try t.expectError(error.BrokenPipe, write(io, input, "x"));
}
