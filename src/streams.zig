const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Command = @import("command.zig").Command;
const Args = []const [:0]const u8;

const Mode = enum { crc, research, system_v };
const Options = struct {
    mode: Mode = .crc,
    decimal: bool = false,
    hex: bool = false,
    octal: bool = false,
    char: bool = false,
    runes: bool = false,
    append: bool = false,
    ignore: bool = false,
};

const reason = @import("metadata.zig").errorText;

// Threaded catches SIGIO to interrupt worker tasks. The synchronous byte
// commands have no workers and inherit the caller's signal disposition.
pub fn restoreSigio(io: Io) void {
    if (comptime std.posix.Sigaction != void and @hasField(std.posix.SIG, "IO")) {
        if (io.vtable == Io.Threaded.global_single_threaded.io().vtable) {
            const threaded: *Io.Threaded = @ptrCast(@alignCast(io.userdata.?));
            if (threaded.have_signal_handler) std.posix.sigaction(.IO, &threaded.old_sig_io, null);
        }
    }
}

// zerotrunc.c makes a single write per read, so a pipe consumer sees
// each block immediately. It ignores short writes and all I/O errors.
pub fn zerotrunc(io: Io) u8 {
    @import("byteio.zig").restorePipe(io);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = Io.File.stdin().readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        const prefix = std.mem.sliceTo(buf[0..n], 0);
        if (prefix.len != 0) _ = Io.File.stdout().writeStreaming(io, &.{}, &.{prefix}, 1) catch {};
        if (prefix.len != n) break;
    }
    return 0;
}

pub fn run(io: Io, alloc: std.mem.Allocator, cmd: Command, invoked: []const u8, argv: Args) !u8 {
    if (cmd == .freq or cmd == .sum) {
        restoreSigio(io);
        @import("byteio.zig").restorePipe(io);
    }
    var args = argv;
    var opts: Options = .{};
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 1..) |c, i| switch (cmd) {
            .sum => switch (c) {
                'r' => opts.mode = .research,
                '5' => opts.mode = .system_v,
                else => {
                    _ = @import("format.zig").fprint(io, .stderr(), "Usage: %s [-r5] [files]\n", &.{.{ .str = invoked }}) catch {};
                    return 1;
                },
            },
            .freq => switch (c) {
                'd' => opts.decimal = true,
                'x' => opts.hex = true,
                'o' => opts.octal = true,
                'c' => opts.char = true,
                'r' => opts.runes = true,
                else => {
                    // ARGC decodes a rune, then %c emits its low byte.
                    const byte: u8 = @truncate(utf.decode(arg[i..]).?.value);
                    std.debug.print("freq: unknown option {s}\n", .{if (byte < 128) @as([]const u8, &.{byte}) else ""});
                    return 1;
                },
            },
            .tee => switch (c) {
                'i' => opts.ignore = true,
                'a' => opts.append = true,
                'u' => {},
                else => {
                    std.debug.print("usage: tee [-ai] [file ...]\n", .{});
                    return 1;
                },
            },
            else => unreachable,
        };
    }
    if (cmd == .tee) return tee(io, alloc, opts, args);
    if (!opts.decimal and !opts.hex and !opts.octal and !opts.char) {
        opts.decimal = true;
        opts.hex = true;
        opts.octal = true;
        opts.char = true;
    }
    const counts = try alloc.alloc(u64, if (cmd == .sum) 0 else if (opts.runes) utf.max + 1 else 256);
    defer alloc.free(counts);
    var status: u8 = 0;
    var freq_active = true;
    for (0..@max(1, args.len)) |idx| {
        const name = if (args.len == 0) null else args[idx];
        const file = if (name) |n| @import("byteio.zig").openInput(io, n) catch |err| {
            if (cmd == .sum) {
                sumError(io, invoked, n, err, err == error.IsDir);
                status = 1;
            } else if (err != error.IsDir) std.debug.print("cannot open {f}\n", .{utf.fmtString(n)});
            continue;
        } else Io.File.stdin();
        if (cmd == .sum) {
            var buf: [8192]u8 = undefined;
            var sum: Sum = .{};
            const success = while (true) {
                const n = @import("byteio.zig").read(io, file, &buf) catch |err| {
                    if (err == error.EndOfStream) break true;
                    sumError(io, invoked, name orelse "<stdin>", err, true);
                    break false;
                };
                sum.update(opts.mode, buf[0..n]);
            };
            if (name != null) file.close(io);
            if (success) sum.printFile(io, opts.mode, name) else status = 1;
        } else {
            defer if (name != null) file.close(io);
            @memset(counts, 0);
            count(io, file, opts.runes, counts);
            // A failed Bflush leaves bout inactive. Input processing
            // continues, including diagnostics for later missing files.
            if (freq_active) frequencies(io, opts, counts) catch {
                freq_active = false;
            };
        }
    }
    return status;
}

fn sumError(io: Io, invoked: []const u8, name: []const u8, err: anyerror, reading: bool) void {
    _ = @import("format.zig").fprint(io, .stderr(), "%s: %s: %s%s\n", &.{
        .{ .str = invoked },
        .{ .str = name },
        .{ .str = if (reading) "read error: " else "" },
        .{ .str = if (err == error.Interrupted) "interrupted" else reason(err) },
    }) catch {};
}

const Crc = std.hash.crc.Generic(u32, .{
    .polynomial = 0x04c11db7,
    .initial = 0,
    .reflect_input = true,
    .reflect_output = true,
    .xor_output = 0,
});

const Sum = struct {
    len: u64 = 0,
    crc: Crc = .init(),
    rotated: u16 = 0,
    total: u32 = 0,

    fn update(self: *Sum, mode: Mode, data: []const u8) void {
        self.len +%= data.len;
        switch (mode) {
            .crc => self.crc.update(data),
            .research => for (data) |b| {
                self.rotated = std.math.rotr(u16, self.rotated, 1) +% b;
            },
            .system_v => for (data) |b| {
                self.total +%= b;
            },
        }
    }

    fn printFile(self: Sum, io: Io, mode: Mode, name: ?[]const u8) void {
        // sumfile issues separate print calls even after a failed write.
        var buf: [32]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        self.report(mode, &out) catch unreachable;
        _ = @import("byteio.zig").write(io, .stdout(), out.buffered()) catch {};
        if (name) |n| _ = @import("format.zig").print(io, " %s", &.{.{ .str = n }}) catch {};
        _ = @import("byteio.zig").write(io, .stdout(), "\n") catch {};
    }

    fn report(self: Sum, mode: Mode, out: *Io.Writer) !void {
        switch (mode) {
            .crc => {
                // Plan 9 feeds four masked length bytes back through the CRC.
                var trailer: [4]u8 = undefined;
                std.mem.writeInt(u32, &trailer, @as(u32, @truncate(self.len)) ^ 0xcc55cc55, .big);
                var crc = self.crc;
                crc.update(&trailer);
                try out.print("{x:0>8} ", .{crc.final()});
                // The length is accumulated unsigned but printed with %lld.
                if (self.len > std.math.maxInt(i64))
                    try out.print("{d:>6}", .{@as(i64, @bitCast(self.len))})
                else
                    try out.print("{d:>6}", .{self.len});
            },
            .research => try out.print("{d:0>5}{d:>6}", .{ self.rotated, (self.len +% 1023) / 1024 }),
            .system_v => try out.print("{d:0>5}{d:>6}", .{ (self.total +% (self.total >> 16)) & 0xffff, (self.len +% 511) / 512 }),
        }
    }
};

const freq_block = @import("bio.zig").buffer_size;

fn count(io: Io, file: Io.File, runes: bool, counts: []u64) void {
    // Bgetc always refills a full block, even when Bgetrune has kept
    // part of a rune. Shortening a read can lose bytes on packet sockets.
    var buf: [freq_block + utf.UTFmax - 1]u8 = undefined;
    var kept: usize = 0;
    while (true) {
        // A failed fill and an incomplete final rune both end the input.
        const n = @import("byteio.zig").read(io, file, buf[kept..][0..freq_block]) catch break;
        if (n == 0) break;
        var bytes = buf[0 .. kept + n];
        if (!runes) {
            for (bytes) |b| counts[b] +%= 1;
            continue;
        }
        while (utf.fullrune(bytes)) {
            const rune = utf.decode(bytes).?;
            counts[rune.value] +%= 1;
            bytes = bytes[rune.width..];
        }
        kept = bytes.len;
        @memmove(buf[0..kept], bytes);
    }
}

fn frequencies(io: Io, opts: Options, counts: []const u64) !void {
    const byteio = @import("byteio.zig");
    var block: [freq_block]u8 = undefined;
    var used: usize = 0;
    for (counts, 0..) |n, i| {
        if (n == 0) continue;
        // At most 7 decimal, 7 octal, 6 hex and 4 UTF bytes, a 20-digit
        // count, four separators and a newline.
        var line: [64]u8 = undefined;
        var out = Io.Writer.fixed(&line);
        if (opts.decimal) try out.print("{d:>3} ", .{i});
        if (opts.octal) try out.print("{o:0>3} ", .{i});
        if (opts.hex) try out.print("{x:0>2} ", .{i});
        if (opts.char) {
            try utf.write(&out, if (i <= 0x20 or (i >= 0x7f and i < 0xa0)) '-' else @intCast(i));
            try out.writeByte(' ');
        }
        try out.print("{d:>8}\n", .{n});
        var row = out.buffered();
        if (used + row.len > block.len) {
            // Bprint can split numeric fields, but %C flushes before
            // the first byte of a rune that would straddle two blocks.
            var split = block.len - used;
            while (split > 0 and row[split] & 0xc0 == 0x80) split -= 1;
            @memcpy(block[used..][0..split], row[0..split]);
            try byteio.writeAll(io, .stdout(), block[0 .. used + split]);
            used = 0;
            row = row[split..];
        }
        @memcpy(block[used..][0..row.len], row);
        used += row.len;
    }
    try byteio.writeAll(io, .stdout(), block[0..used]);
}

extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const anyopaque, add: i32) callconv(.winapi) i32;

// atnotify installs non-restarting handlers for INT and PIPE. A signal
// interrupting read ends tee, while a failed write leaves other outputs live.
fn teeNote(sig: std.posix.SIG) callconv(.c) void {
    if (sig == .INT or sig == .PIPE) return;
    // notify.c reaches _exit(1) for an unhandled note while signals
    // are masked. Avoid libc exit handlers in signal context.
    if (@import("builtin").link_libc) {
        const libc = struct {
            extern "c" fn _exit(status: c_int) noreturn;
        };
        libc._exit(1);
    }
    std.process.exit(1);
}

fn teeNotify() void {
    if (@import("builtin").os.tag == .windows) {
        _ = SetConsoleCtrlHandler(null, 1);
    } else if (std.posix.Sigaction != void) {
        const posix = std.posix;
        inline for (.{ "INT", "PIPE", "TSTP", "HUP", "QUIT", "ILL", "TRAP", "EMT", "FPE", "BUS", "SYS", "ALRM", "TERM", "XCPU", "XFSZ", "VTALRM", "USR1", "USR2" }) |name| {
            if (@hasField(posix.SIG, name)) {
                const sig = @field(posix.SIG, name);
                var old: posix.Sigaction = undefined;
                posix.sigaction(sig, null, &old);
                if (old.handler.handler == null) posix.sigaction(sig, &.{
                    .handler = .{ .handler = if (sig == .TSTP) @ptrFromInt(1) else teeNote },
                    .mask = posix.sigfillset(),
                    .flags = 0,
                }, null);
            }
        }
    }
}

fn teeOpen(io: Io, path: []const u8, append: bool) !Io.File {
    const cwd = Io.Dir.cwd();
    if (@import("byteio.zig").nullDevice(path)) |device| return cwd.openFile(io, device, .{ .mode = .write_only });
    if (!append) return cwd.createFile(io, path, .{});
    const file = cwd.openFile(io, path, .{ .mode = .write_only }) catch try cwd.createFile(io, path, .{});
    // tee.c seeks once, including for pipes where the seek fails.
    _ = @import("fileio.zig").p9seek(file, 0, .end) catch {};
    return file;
}

fn tee(io: Io, alloc: std.mem.Allocator, opts: Options, args: Args) !u8 {
    const byteio = @import("byteio.zig");
    if (opts.ignore) teeNotify();
    const files = try alloc.alloc(Io.File, args.len);
    defer alloc.free(files);
    var used: usize = 0;
    defer for (files[0..used]) |file| file.close(io);
    for (args) |path| {
        const file = teeOpen(io, path, opts.append) catch |err| {
            // tee.c seeks even after a failed create with -a, so %r
            // reports the last seek failure in that case.
            std.debug.print("tee: cannot open {f}: {s}\n", .{ utf.fmtString(path), if (opts.append) "Bad file descriptor" else reason(err) });
            continue;
        };
        files[used] = file;
        used += 1;
    }
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = byteio.read(io, .stdin(), &buf) catch break;
        if (n == 0) break;
        for (files[0..used]) |file| byteio.writeAll(io, file, buf[0..n]) catch {};
        // stdout is just the final destination in tee.c. Like a failed
        // file write, a failed stdout write must not stop the others.
        byteio.writeAll(io, .stdout(), buf[0..n]) catch {};
    }
    return 0;
}

test "sum modes preserve state across reads" {
    for ([_]Mode{ .crc, .research, .system_v }, [_][]const u8{ "05c435fb      3", "16556     1", "00294     1" }) |mode, expected| {
        var sum: Sum = .{};
        sum.update(mode, "a");
        sum.update(mode, "bc");
        var buf: [32]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try sum.report(mode, &out);
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}

test "sum encodes only the low four length bytes and reports the full size" {
    const sum: Sum = .{ .len = 1 << 32 };
    for ([_]Mode{ .crc, .research, .system_v }, [_][]const u8{ "2aa280dc 4294967296", "000004194304", "000008388608" }) |mode, expected| {
        var buf: [32]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try sum.report(mode, &out);
        try std.testing.expectEqualStrings(expected, out.buffered());
    }
}
