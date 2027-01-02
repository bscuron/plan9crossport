// Native Windows pseudoconsole backend. Resolve ConPTY functions at runtime
// so other commands in the same executable can run on older Windows releases.
const std = @import("std");
const win = std.os.windows;
const Io = std.Io;
const Env = std.process.Environ.Map;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Handle = win.HANDLE;
const Coord = extern struct { x: i16, y: i16 };
const Startup = extern struct { base: win.STARTUPINFOW, attributes: *anyopaque };
const Create = *const fn (Coord, Handle, Handle, u32, *Handle) callconv(.winapi) i32;
const Resize = *const fn (Handle, Coord) callconv(.winapi) i32;
const Close = *const fn (Handle) callconv(.winapi) void;
const api = struct {
    extern "kernel32" fn GetModuleHandleW([*:0]const u16) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn SetHandleInformation(Handle, u32, u32) callconv(.winapi) i32;
    extern "kernel32" fn CreatePipe(*Handle, *Handle, ?*anyopaque, u32) callconv(.winapi) i32;
    extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) i32;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) i32;
    extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, *u32, ?*u32) callconv(.winapi) i32;
    extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
    extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
    extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
};
// Quote for the Windows C runtime. Backslash runs are doubled before a
// literal quote or the closing delimiter, and preserved elsewhere.
fn argument(out: *Io.Writer, s: Str) !void {
    if (s.len > 0 and std.mem.findAny(u8, s, " \t\"") == null) return out.writeAll(s);
    try out.writeByte('"');
    var slashes: usize = 0;
    for (s) |c| {
        if (c == '\\') {
            slashes += 1;
            continue;
        }
        try out.splatByteAll('\\', if (c == '"') 2 * slashes + 1 else slashes);
        try out.writeByte(c);
        slashes = 0;
    }
    try out.splatByteAll('\\', 2 * slashes);
    try out.writeByte('"');
}
fn defaultShell(env: *const Env, wine: bool) Str {
    // Wine imports SHELL from its Unix launcher. Keep explicit Windows
    // choices such as C:\bin\rc.exe and skip an inherited Unix shell.
    if (env.get("SHELL")) |shell| {
        if (shell.len > 0 and !(wine and shell[0] == '/' and !std.mem.startsWith(u8, shell, "//"))) return shell;
    }
    return env.get("COMSPEC") orelse "cmd.exe";
}
fn commandLine(a: Alloc, cmd: []const [:0]const u8, env: *const Env, wine: bool, login: bool) ![:0]u16 {
    var bytes = Io.Writer.Allocating.init(a);
    defer bytes.deinit();
    if (cmd.len == 0) {
        const shell = defaultShell(env, wine);
        try argument(&bytes.writer, shell);
        // COMSPEC has no Unix login mode. Pass the flags only to an
        // explicitly configured shell with a compatible interface.
        if (login and env.get("SHELL") != null and std.mem.eql(u8, env.get("SHELL").?, shell) and
            !std.ascii.eqlIgnoreCase(std.fs.path.stem(std.fs.path.basenameWindows(shell)), "cmd"))
            try bytes.writer.writeAll(" -i -l");
    } else for (cmd, 0..) |arg, i| {
        if (i != 0) try bytes.writer.writeByte(' ');
        try argument(&bytes.writer, arg);
    }
    return std.unicode.wtf8ToWtf16LeAllocZ(a, bytes.written());
}
pub fn interactiveRc(command: []const [:0]const u8) bool {
    return command.len == 3 and std.mem.eql(u8, std.fs.path.basename(command[0]), "9.exe") and
        std.mem.eql(u8, command[1], "rc") and std.mem.eql(u8, command[2], "-i");
}
pub const Session = struct {
    input: Handle,
    output: Handle,
    child: Handle,
    console: ?Handle,
    close: ?Close,
    resize_fn: ?Resize,
    io: Io,
    pub fn start(io: Io, a: Alloc, env: *const Env, _: Str, program: Str, command: []const [:0]const u8, size: @import("pty.zig").Size) !Session {
        return startShell(io, a, env, "", program, command, size, false);
    }
    pub fn startShell(io: Io, a: Alloc, env: *const Env, _: Str, program: Str, command: []const [:0]const u8, size: @import("pty.zig").Size, login: bool) !Session {
        const module = api.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return error.NoKernel;
        const create: ?Create = @ptrCast(api.GetProcAddress(module, "CreatePseudoConsole"));
        const resize_fn: ?Resize = @ptrCast(api.GetProcAddress(module, "ResizePseudoConsole"));
        const close: ?Close = @ptrCast(api.GetProcAddress(module, "ClosePseudoConsole"));
        // Wine may pass a Unix SHELL into a Windows process. This affects
        // shell selection only. Detect ConPTY by its kernel32 exports.
        const ntdll = api.GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("ntdll.dll"));
        const wine = if (ntdll) |dll| api.GetProcAddress(dll, "wine_get_version") != null else false;
        // 9term owns rc's line editing. Give rc explicit streams so it
        // cannot inherit the console handles of the shell that ran rio.
        const pipes = interactiveRc(command) or create == null or resize_fn == null or close == null;
        // Allow conhost to write a complete startup frame before the
        // application gets to its first read.
        const pipe_size = 65536;
        var input: Handle = undefined;
        var reader: Handle = undefined;
        if (api.CreatePipe(&reader, &input, null, pipe_size) == 0) return error.InputPipe;
        defer _ = api.CloseHandle(reader);
        errdefer _ = api.CloseHandle(input);
        var output: Handle = undefined;
        var writer: Handle = undefined;
        if (api.CreatePipe(&output, &writer, null, pipe_size) == 0) return error.OutputPipe;
        defer _ = api.CloseHandle(writer);
        var console: ?Handle = null;
        // On startup failure close the output reader before the console.
        // Older Windows hosts wait synchronously for the final frame.
        errdefer if (console) |h| close.?(h);
        errdefer _ = api.CloseHandle(output);
        var n: usize = 0;
        _ = api.InitializeProcThreadAttributeList(null, 1, 0, &n);
        if (n == 0) return error.AttributeList;
        const attributes = try a.alignedAlloc(u8, .of(usize), n);
        defer a.free(attributes);
        if (api.InitializeProcThreadAttributeList(attributes.ptr, 1, 0, &n) == 0) return error.AttributeList;
        defer api.DeleteProcThreadAttributeList(attributes.ptr);
        var startup = Startup{ .base = std.mem.zeroes(win.STARTUPINFOW), .attributes = attributes.ptr };
        startup.base.cb = @sizeOf(Startup);
        // With redirected parent streams, CreateProcess can duplicate the
        // caller's handles into a ConPTY client even when inheritance is
        // disabled. Explicit null handles let ConPTY supply the streams.
        // See microsoft/terminal#11276.
        startup.base.dwFlags = win.STARTF_FORCEOFFFEEDBACK | win.STARTF_USESTDHANDLES;
        var handles = [_]Handle{ reader, writer };
        if (pipes) {
            for (handles) |h| if (api.SetHandleInformation(h, 1, 1) == 0) return error.PipeInheritance;
            const handle_list = 0x00020002;
            if (api.UpdateProcThreadAttribute(attributes.ptr, 0, handle_list, &handles, @sizeOf(@TypeOf(handles)), null, null) == 0) return error.AttachPipes;
            startup.base.hStdInput = reader;
            startup.base.hStdOutput = writer;
            startup.base.hStdError = writer;
        } else {
            var h: Handle = undefined;
            if (create.?(.{ .x = @intCast(size.cols), .y = @intCast(size.rows) }, reader, writer, 0, &h) < 0) return error.CreatePseudoConsole;
            console = h;
            const pseudo_console = 0x00020016;
            if (api.UpdateProcThreadAttribute(attributes.ptr, 0, pseudo_console, h, @sizeOf(Handle), null, null) == 0) return error.AttachConsole;
        }
        const line = try commandLine(a, command, env, wine, login);
        defer a.free(line);
        var vars = try env.clone(a);
        defer vars.deinit();
        // rc exports both prompt strings separated by SOH. Windows
        // treats prompt and PROMPT as the same variable, so cmd would
        // display rc's list separator and continuation prompt literally.
        const shell = if (command.len == 0) defaultShell(env, wine) else command[0];
        if (std.ascii.eqlIgnoreCase(std.fs.path.stem(std.fs.path.basenameWindows(shell)), "cmd")) {
            if (env.get("PROMPT")) |value| {
                if (std.mem.cutScalar(u8, value, 1)) |pair| {
                    if (std.mem.eql(u8, pair[0], "% ")) {
                        _ = vars.swapRemove("PROMPT");
                    } else try vars.put("PROMPT", pair[0]);
                }
            }
        }
        try vars.put("TERM", "dumb");
        try vars.put("termprog", program);
        try vars.put("TERM_PROGRAM", program);
        const block = try vars.createWindowsBlock(a, .{});
        defer block.deinit(a);
        var process: win.PROCESS.INFORMATION = undefined;
        if (!win.kernel32.CreateProcessW(null, line.ptr, null, null, if (pipes) .TRUE else .FALSE, .{ .create_no_window = pipes, .extended_startupinfo_present = true, .create_unicode_environment = true }, block.slice.ptr, null, &startup.base, &process).toBool()) return error.CreateProcess;
        _ = api.CloseHandle(process.hThread);
        return .{ .io = io, .child = process.hProcess, .input = input, .output = output, .console = console, .close = close, .resize_fn = resize_fn };
    }
    pub fn resize(s: *Session, size: @import("pty.zig").Size) !void {
        const console = s.console orelse return;
        if (s.resize_fn.?(console, .{ .x = @intCast(size.cols), .y = @intCast(size.rows) }) < 0) return error.ResizePseudoConsole;
    }
    pub fn deinit(s: *Session) void {
        _ = api.CloseHandle(s.input);
        _ = api.CloseHandle(s.output);
        if (s.console) |h| s.close.?(h);
        _ = api.CloseHandle(s.child);
    }
    fn write(s: *Session, bytes: Str) !void {
        var remaining = bytes;
        while (remaining.len != 0) {
            var n: u32 = 0;
            if (api.WriteFile(s.input, remaining.ptr, @intCast(@min(4096, remaining.len)), &n, null) == 0 or n == 0) return error.Closed;
            remaining = remaining[n..];
        }
    }
    pub fn send(s: *Session, bytes: Str) !void {
        var iter = std.mem.splitScalar(u8, bytes, '\n');
        try s.write(iter.first());
        while (iter.next()) |part| {
            try s.write(if (s.console == null) "\r\n" else "\r");
            try s.write(part);
        }
    }
    pub fn ready(s: *Session) bool {
        var pending: u32 = 0;
        return api.PeekNamedPipe(s.output, null, 0, null, &pending, null) == 0 or pending > 0 or api.WaitForSingleObject(s.child, 0) == 0;
    }
    pub fn read(s: *Session, buf: []u8) !usize {
        while (true) {
            var count: u32 = 0;
            if (api.PeekNamedPipe(s.output, null, 0, null, &count, null) == 0) return 0;
            if (count != 0) {
                var n: u32 = 0;
                if (api.ReadFile(s.output, buf.ptr, @intCast(@min(buf.len, count)), &n, null) == 0) return 0;
                return n;
            }
            if (api.WaitForSingleObject(s.child, 0) == 0) return 0;
            try Io.sleep(s.io, .fromMilliseconds(10), .awake);
        }
    }
    pub fn cooked(s: *Session) bool {
        return s.console == null;
    }
};
test "Windows process arguments preserve spaces, quotes and trailing slashes" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    for ([_]Str{ "example.exe", "", "a b\\", "a\\\"b", "plain\\" }) |arg| {
        if (out.end > 0) try out.writeByte(' ');
        try argument(&out, arg);
    }
    try std.testing.expectEqualStrings("example.exe \"\" \"a b\\\\\" \"a\\\\\\\"b\" plain\\", out.buffered());
}
fn testEnvironment() !Env {
    const t = std.testing;
    var inherited = try t.environ.createMap(t.allocator);
    defer inherited.deinit();
    var env = Env.init(t.allocator);
    errdefer env.deinit();
    for ([_]Str{ "ComSpec", "Path", "SystemRoot", "TEMP", "TMP", "windir" }) |key| {
        if (inherited.get(key)) |value| try env.put(key, value);
    }
    return env;
}

test "Windows terminal child output and environment" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var env = try testEnvironment();
    defer env.deinit();
    var child = try Session.start(t.io, t.allocator, &env, "", "9term", &.{ "cmd.exe", "/d", "/q", "/c", "echo", "%TERM_PROGRAM%" }, .{ .rows = 25, .cols = 80, .width = 720, .height = 440 });
    defer child.deinit();
    try expectOutput(&child, "9term");
}
test "send a command through Windows terminal input" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const t = std.testing;
    var env = try testEnvironment();
    defer env.deinit();
    var child = try Session.start(t.io, t.allocator, &env, "", "9term", &.{ "cmd.exe", "/d", "/q" }, .{ .rows = 25, .cols = 80, .width = 720, .height = 440 });
    defer child.deinit();
    try child.resize(.{ .rows = 27, .cols = 86, .width = 774, .height = 472 });
    try child.send("echo from-%TERM_PROGRAM%\nexit\n");
    try expectOutput(&child, "from-9term");
}
fn expectOutput(child: *Session, expected: Str) !void {
    const t = std.testing;
    var result = Io.Writer.Allocating.init(t.allocator);
    defer result.deinit();
    // Wait for cmd to finish as well as seeing the reply. ConPTY may
    // deliver the final frame shortly after the child process is signalled.
    const start = api.GetTickCount64();
    var found = false;
    while (api.GetTickCount64() -% start < 10000) {
        var count: u32 = 0;
        const open = api.PeekNamedPipe(child.output, null, 0, null, &count, null) != 0;
        if (open and count != 0) {
            var buf: [4096]u8 = undefined;
            const n = try child.read(&buf);
            if (n == 0) break;
            try result.writer.writeAll(buf[0..n]);
            found = std.mem.find(u8, result.written(), expected) != null;
            continue;
        }
        switch (api.WaitForSingleObject(child.child, 10)) {
            0 => {
                if (found) return;
                if (!open) break;
                try Io.sleep(t.io, .fromMilliseconds(10), .awake);
            },
            258 => continue, // WAIT_TIMEOUT
            else => return error.ChildWaitFailed,
        }
    }
    if (found) return error.ChildDidNotExit;
    return error.NoConsoleOutput;
}

test "Wine skips inherited Unix shells and retains native shell choices" {
    var env = Env.init(std.testing.allocator);
    defer env.deinit();
    try env.put("SHELL", "/usr/local/bin/bash");
    try std.testing.expectEqualStrings("cmd.exe", defaultShell(&env, true));
    try env.put("SHELL", "C:\\bin\\rc.exe");
    try std.testing.expectEqualStrings("C:\\bin\\rc.exe", defaultShell(&env, true));
}

test "interactive rc keeps the 9term pipe workflow" {
    try std.testing.expect(interactiveRc(&.{ "9.exe", "rc", "-i" }));
    try std.testing.expect(!interactiveRc(&.{ "9.exe", "rc", "-c", "echo ok" }));
    try std.testing.expect(!interactiveRc(&.{"cmd.exe"}));
}

test "login flags apply to the configured shell only" {
    const a = std.testing.allocator;
    var env = Env.init(a);
    defer env.deinit();
    try env.put("SHELL", "sh.exe");
    const line = try commandLine(a, &.{}, &env, false, true);
    defer a.free(line);
    try std.testing.expect(std.mem.endsWith(u16, line, std.unicode.utf8ToUtf16LeStringLiteral(" -i -l")));
    const explicit = try commandLine(a, &.{"sh.exe"}, &env, false, true);
    defer a.free(explicit);
    try std.testing.expect(!std.mem.endsWith(u16, explicit, std.unicode.utf8ToUtf16LeStringLiteral(" -i -l")));
}

// libthread transfers descriptors with dup2. Reopening a Windows handle
// would reset its file position and separate stdout from redirected stderr.
pub fn spawnRedirected(a: Alloc, argv: []const Str, files: [3]?Io.File, cwd: ?Str) !std.process.Child {
    const native = struct {
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
        extern "kernel32" fn DuplicateHandle(Handle, Handle, Handle, *Handle, u32, i32, u32) callconv(.winapi) i32;
    };
    var bytes = Io.Writer.Allocating.init(a);
    defer bytes.deinit();
    for (argv, 0..) |arg, i| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
        if (i != 0) try bytes.writer.writeByte(' ');
        try argument(&bytes.writer, arg);
    }
    const line = try std.unicode.wtf8ToWtf16LeAllocZ(a, bytes.written());
    defer a.free(line);
    const path = if (cwd) |dir| try std.unicode.wtf8ToWtf16LeAllocZ(a, dir) else null;
    defer if (path) |dir| a.free(dir);
    var n: usize = 0;
    _ = api.InitializeProcThreadAttributeList(null, 1, 0, &n);
    if (n == 0) return error.AttributeList;
    const attributes = try a.alignedAlloc(u8, .of(usize), n);
    defer a.free(attributes);
    if (api.InitializeProcThreadAttributeList(attributes.ptr, 1, 0, &n) == 0) return error.AttributeList;
    defer api.DeleteProcThreadAttributeList(attributes.ptr);
    var startup = Startup{ .base = std.mem.zeroes(win.STARTUPINFOW), .attributes = attributes.ptr };
    startup.base.cb = @sizeOf(Startup);
    startup.base.dwFlags = win.STARTF_USESTDHANDLES;
    const current = native.GetCurrentProcess();
    var handles: [3]Handle = undefined;
    var count: usize = 0;
    defer for (handles[0..count]) |h| win.CloseHandle(h);
    const slots = .{ &startup.base.hStdInput, &startup.base.hStdOutput, &startup.base.hStdError };
    const inherited = [_]Io.File{ .stdin(), .stdout(), .stderr() };
    inline for (slots, 0..) |slot, i| {
        const source = (files[i] orelse inherited[i]).handle;
        if (native.DuplicateHandle(current, source, current, &handles[count], 0, 1, 2) != 0) {
            slot.* = handles[count];
            count += 1;
        } else if (files[i] != null) return error.InvalidHandle;
    }
    if (api.UpdateProcThreadAttribute(attributes.ptr, 0, 0x00020002, &handles, count * @sizeOf(Handle), null, null) == 0) return error.AttachPipes;
    var process: win.PROCESS.INFORMATION = undefined;
    if (!win.kernel32.CreateProcessW(null, line.ptr, null, null, .TRUE, .{ .extended_startupinfo_present = true }, null, if (path) |dir| dir.ptr else null, &startup.base, &process).toBool()) return error.CreateProcess;
    return .{ .id = process.hProcess, .thread_handle = process.hThread, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
}
