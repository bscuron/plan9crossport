// Windows transport for local 9P services. The logical namespace need
// not exist on disk. Scope each pipe to the process user (not $USER).
const std = @import("std");
const Io = std.Io;
const win = std.os.windows;
const Handle = win.HANDLE;
const Ptr = *anyopaque;
const Overlapped = extern struct {
    internal: usize = 0,
    high: usize = 0,
    offset: u64 = 0,
    event: Handle,
};
extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, Ptr, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn GetLengthSid(Ptr) callconv(.winapi) u32;
extern "advapi32" fn InitializeSecurityDescriptor(Ptr, u32) callconv(.winapi) i32;
extern "advapi32" fn InitializeAcl(Ptr, u32, u32) callconv(.winapi) i32;
extern "advapi32" fn AddAccessAllowedAce(Ptr, u32, u32, Ptr) callconv(.winapi) i32;
extern "advapi32" fn SetSecurityDescriptorDacl(Ptr, i32, Ptr, i32) callconv(.winapi) i32;
extern "advapi32" fn SetSecurityDescriptorOwner(Ptr, Ptr, i32) callconv(.winapi) i32;
extern "advapi32" fn GetSecurityInfo(Handle, u32, u32, *?Ptr, ?Ptr, ?Ptr, ?Ptr, *?Ptr) callconv(.winapi) u32;
extern "advapi32" fn EqualSid(Ptr, Ptr) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(Ptr) callconv(.winapi) ?Ptr;
extern "kernel32" fn CreateNamedPipeW([*:0]const u16, u32, u32, u32, u32, u32, u32, *win.SECURITY_ATTRIBUTES) callconv(.winapi) Handle;
extern "kernel32" fn ConnectNamedPipe(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?Ptr, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn CreateEventW(?Ptr, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn CancelIoEx(Handle, *Overlapped) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *Overlapped, *u32, i32) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;

const overlapped = 0x40000000;
const prefix = "\\\\.\\pipe\\plan9-";
const Name = [prefix.len + 64:0]u16;
const User = struct {
    // TOKEN_USER contains SID_AND_ATTRIBUTES and a SID of at most 68 bytes.
    buf: [128]u8 align(@alignOf(usize)) = undefined,

    fn query(u: *User) !Ptr {
        var token: Handle = undefined;
        if (OpenProcessToken(win.GetCurrentProcess(), 8, &token) == 0) return error.AccessDenied;
        defer win.CloseHandle(token);
        var n: u32 = undefined;
        if (GetTokenInformation(token, 1, &u.buf, u.buf.len, &n) == 0) return error.AccessDenied;
        return @as(*Ptr, @ptrCast(&u.buf)).*;
    }
};

fn pipeName(sid: Ptr, path: []const u8) Name {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(@as([*]const u8, @ptrCast(sid))[0..GetLengthSid(sid)]);
    // Clients use both path.join and "{namespace}/{service}".
    if (path.len > 0 and (path[0] == '/' or path[0] == '\\')) hash.update("/");
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| {
        hash.update("/");
        hash.update(part);
    }
    const hex = std.fmt.bytesToHex(hash.finalResult(), .lower);
    var name: Name = @splat(0);
    @memcpy(name[0..prefix.len], std.unicode.utf8ToUtf16LeStringLiteral(prefix));
    for (hex, prefix.len..) |c, i| name[i] = c;
    return name;
}

fn file(h: Handle) Io.File {
    // Overlapped reads and writes let std.Io cancel blocked 9P clients.
    return .{ .handle = h, .flags = .{ .nonblocking = true } };
}

pub fn connect(io: Io, path: []const u8) !Io.File {
    var user: User = .{};
    const sid = try user.query();
    const name = pipeName(sid, path);
    for (0..200) |_| {
        // SECURITY_SQOS_PRESENT | SECURITY_IDENTIFICATION prevents a
        // squatter from impersonating the caller before ownership is checked.
        const h = CreateFileW(&name, 0xc0000000, 0, null, 3, overlapped | 0x110000, null);
        if (h == win.INVALID_HANDLE_VALUE) switch (@backingInt(win.GetLastError())) {
            2, 3 => return error.FileNotFound,
            231 => {
                // The server is between accepting and posting a new instance.
                try Io.sleep(io, .fromMilliseconds(5), .awake);
                continue;
            },
            else => return error.AccessDenied,
        };
        errdefer win.CloseHandle(h);
        var descriptor: ?Ptr = null;
        var owner: ?Ptr = null;
        if (GetSecurityInfo(h, 6, 1, &owner, null, null, null, &descriptor) != 0) return error.AccessDenied;
        defer if (descriptor) |d| {
            _ = LocalFree(d);
        };
        if (EqualSid(owner orelse return error.AccessDenied, sid) == 0) return error.AccessDenied;
        return file(h);
    }
    return error.PipeBusy;
}

fn create(name: *const Name, sid: Ptr, first: bool) !Handle {
    // An explicit owner and a single user ACE avoid the default named
    // pipe ACL, which also grants read access to Everyone.
    var descriptor: [64]u8 align(@alignOf(usize)) = undefined;
    var acl: [128]u8 align(4) = undefined;
    if (InitializeSecurityDescriptor(&descriptor, 1) == 0 or
        InitializeAcl(&acl, acl.len, 2) == 0 or
        AddAccessAllowedAce(&acl, 2, 0x1f01ff, sid) == 0 or
        SetSecurityDescriptorOwner(&descriptor, sid, 0) == 0 or
        SetSecurityDescriptorDacl(&descriptor, 1, &acl, 0) == 0) return error.AccessDenied;
    var sa = win.SECURITY_ATTRIBUTES{
        .nLength = @sizeOf(win.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = &descriptor,
        .bInheritHandle = .FALSE,
    };
    const exclusive: u32 = if (first) 0x80000 else 0;
    const reject_remote = 8;
    const h = CreateNamedPipeW(name, 3 | overlapped | exclusive, reject_remote, 255, 8216, 8216, 0, &sa);
    if (h == win.INVALID_HANDLE_VALUE) return switch (@backingInt(win.GetLastError())) {
        5, 231 => error.AddressInUse,
        else => error.PipeCreationFailed,
    };
    return h;
}

pub const Server = struct {
    name: Name,
    handle: Handle,
    reservation: Handle,

    pub fn listen(path: []const u8) !Server {
        var user: User = .{};
        const sid = try user.query();
        const name = pipeName(sid, path);
        // Wine can ignore FILE_FLAG_FIRST_PIPE_INSTANCE. Reserve the same
        // per-user name in the session's event namespace until shutdown.
        const key = name[prefix.len - "plan9-".len ..];
        const reservation = CreateEventW(null, 1, 0, key) orelse return error.SystemResources;
        errdefer win.CloseHandle(reservation);
        if (win.GetLastError() == .ALREADY_EXISTS) return error.AddressInUse;
        return .{ .name = name, .handle = try create(&name, sid, true), .reservation = reservation };
    }

    pub fn deinit(s: *Server) void {
        win.CloseHandle(s.handle);
        win.CloseHandle(s.reservation);
    }

    fn wait(s: *Server, io: Io) !bool {
        const event = CreateEventW(null, 1, 0, null) orelse return error.SystemResources;
        defer win.CloseHandle(event);
        var op: Overlapped = .{ .event = event };
        if (ConnectNamedPipe(s.handle, &op) != 0) return true;
        switch (@backingInt(win.GetLastError())) {
            535 => return true, // client connected before ConnectNamedPipe
            232 => return false, // client closed before accept
            997 => {}, // pending
            else => return error.PipeConnectFailed,
        }
        var n: u32 = undefined;
        // Do not release the OVERLAPPED or event before completion.
        errdefer {
            _ = CancelIoEx(s.handle, &op);
            _ = GetOverlappedResult(s.handle, &op, &n, 1);
        }
        while (true) switch (WaitForSingleObject(event, 25)) {
            0 => return GetOverlappedResult(s.handle, &op, &n, 0) != 0,
            258 => try io.checkCancel(),
            else => return error.PipeConnectFailed,
        };
    }

    pub fn accept(s: *Server, io: Io) !Io.File {
        while (true) {
            try io.checkCancel();
            const connected = try s.wait(io);
            const h = s.handle;
            var user: User = .{};
            s.handle = try create(&s.name, try user.query(), false);
            if (connected) return file(h);
            win.CloseHandle(h);
        }
    }
};

extern "kernel32" fn GetHandleInformation(Handle, *u32) callconv(.winapi) i32;

test "default Windows 9P namespace isolates overrides and never inherits pipe handles" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    const ns = try @import("namespace.zig").getns(t.io, t.allocator, "test", null, null);
    defer t.allocator.free(ns);
    const name = try std.fmt.allocPrint(t.allocator, "probe-{d}", .{win.GetCurrentProcessId()});
    defer t.allocator.free(name);
    const path = try std.fs.path.join(t.allocator, &.{ ns, name });
    defer t.allocator.free(path);
    const address = try std.fmt.allocPrint(t.allocator, "{s}/{s}", .{ ns, name });
    defer t.allocator.free(address);
    const isolated = try std.fmt.allocPrint(t.allocator, "another/{s}", .{name});
    defer t.allocator.free(isolated);
    {
        var s = try Server.listen(path);
        defer s.deinit();
        try t.expectError(error.FileNotFound, connect(t.io, isolated));
        const c = try connect(t.io, address);
        defer c.close(t.io);
        const peer = try s.accept(t.io);
        defer peer.close(t.io);
        for ([_]Handle{ s.handle, c.handle, peer.handle }) |handle| {
            var flags: u32 = undefined;
            try t.expect(GetHandleInformation(handle, &flags) != 0);
            try t.expect(flags & 1 == 0);
        }
    }
    try t.expectError(error.FileNotFound, connect(t.io, address));
}
