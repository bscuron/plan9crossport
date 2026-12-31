const std = @import("std");
const Io = std.Io;
const reason = @import("metadata.zig").errorText;
const Str = []const u8;
const Args = []const [:0]const u8;
const Conversion = enum { none, ascii, ebcdic, ibm, block, unblock };
const Options = struct {
    input: ?Str = null,
    output: ?Str = null,
    ibs: usize = 512,
    obs: usize = 512,
    cbs: usize = 0,
    files: u64 = 1,
    skip: u64 = 0,
    iseek: u64 = 0,
    oseek: u64 = 0,
    count: u64 = 0,
    trunc: bool = true,
    quiet: bool = false,
    conv: Conversion = .none,
    lower: bool = false,
    upper: bool = false,
    swab: bool = false,
    sync: bool = false,
    noerror: bool = false,

    fn conversions(opts: *Options, value: Str) !void {
        var rest = value;
        while (rest.len != 0) {
            if (rest[0] == ',') {
                rest = rest[1..];
                continue;
            }
            inline for (.{ "ebcdic", "ibm", "ascii", "block", "unblock", "lcase", "ucase", "swab", "noerror", "sync" }, 0..) |key, i| {
                if (std.mem.startsWith(u8, rest, key)) {
                    switch (i) {
                        0...4 => opts.conv = @field(Conversion, key),
                        5 => opts.lower = true,
                        6 => opts.upper = true,
                        else => @field(opts, key) = true,
                    }
                    rest = rest[key.len..];
                    break;
                }
            } else return error.InvalidConversion;
        }
    }
};

fn number(value: Str) u64 {
    var parts = std.mem.splitScalar(u8, value, 'x');
    var product: u64 = 1;
    while (parts.next()) |part| {
        var n: u64 = 0;
        var end: usize = 0;
        while (end < part.len and std.ascii.isDigit(part[end])) : (end += 1) n = n *| 10 +| (part[end] - '0');
        for (part[end..]) |c| switch (c) {
            'k' => n *|= 1024,
            'b' => n *|= 512,
            else => {},
        };
        product *|= n;
    }
    return product;
}

fn options(args: Args) ?Options {
    var opts: Options = .{};
    var bs: usize = 0;
    const Key = enum { ibs, obs, cbs, bs, @"if", of, trunc, quiet, skip, seek, oseek, iseek, count, files, conv };
    var i: usize = 0;
    while (i < args.len) : (i += 2) {
        const arg = args[i];
        if (i + 1 == args.len) {
            std.debug.print("dd: arg {s} needs a value\n", .{arg});
            return null;
        }
        const value = args[i + 1];
        const key = (if (arg.len > 0 and arg[0] == '-') std.meta.stringToEnum(Key, arg[1..]) else null) orelse {
            std.debug.print("dd: bad arg: {s}\n", .{arg});
            return null;
        };
        switch (key) {
            .@"if" => opts.input = value,
            .of => opts.output = value,
            .conv => opts.conversions(value) catch {
                std.debug.print("dd: bad conv {s}\n", .{value});
                return null;
            },
            else => {
                const n = number(value);
                const max: u64 = switch (key) {
                    .skip, .seek, .oseek, .iseek, .count => std.math.maxInt(i64),
                    else => std.math.maxInt(i32),
                };
                if (n > max) {
                    std.debug.print("dd: argument {d} out of range\n", .{n});
                    return null;
                }
                switch (key) {
                    .ibs => opts.ibs = @intCast(n),
                    .obs => opts.obs = @intCast(n),
                    .cbs => opts.cbs = @intCast(n),
                    .bs => bs = @intCast(n),
                    .trunc => opts.trunc = n != 0,
                    .quiet => opts.quiet = n != 0,
                    .skip => opts.skip = n,
                    .seek, .oseek => opts.oseek = n,
                    .iseek => opts.iseek = n,
                    .count => opts.count = n,
                    .files => opts.files = n,
                    else => unreachable,
                }
            },
        }
    }
    if (bs != 0) {
        opts.ibs = bs;
        opts.obs = bs;
    }
    if (opts.ibs == 0 or opts.obs == 0) {
        std.debug.print("dd: counts: cannot be zero\n", .{});
        return null;
    }
    return opts;
}

const Copier = struct {
    io: Io,
    file: Io.File,
    diagnostics: *Io.Writer,
    opts: Options,
    buf: []u8,
    used: usize = 0,
    column: usize = 0,
    spaces: usize = 0,
    in_full: u64 = 0,
    in_partial: u64 = 0,
    out_full: u64 = 0,
    out_partial: u64 = 0,
    truncated: u64 = 0,

    fn stats(c: Copier) void {
        if (c.opts.quiet) return;
        c.diagnostics.print("{d}+{d} records in\n{d}+{d} records out\n", .{ c.in_full, c.in_partial, c.out_full, c.out_partial }) catch {};
        if (c.truncated != 0) c.diagnostics.print("{d} truncated records\n", .{c.truncated}) catch {};
    }

    fn write(c: *Copier, bytes: Str) !void {
        if (bytes.len == 0) return;
        c.file.writeStreamingAll(c.io, bytes) catch |err| {
            c.diagnostics.print("write: {s}\n", .{reason(err)}) catch {};
            return error.WriteFailed;
        };
        if (bytes.len == c.opts.obs) c.out_full += 1 else c.out_partial += 1;
    }

    fn put(c: *Copier, b: u8) !void {
        c.buf[c.used] = b;
        c.used += 1;
        if (c.used == c.buf.len) {
            try c.write(c.buf);
            c.used = 0;
        }
    }

    fn convert(c: *Copier, byte: u8) !void {
        const opts = c.opts;
        var b = if (opts.conv == .ascii) etoa[byte] else byte;
        if (opts.upper) b = std.ascii.toUpper(b);
        if (opts.lower) b = std.ascii.toLower(b);
        const table: ?*const [256]u8 = switch (opts.conv) {
            .ibm => &atoibm,
            .ebcdic => &atoe,
            else => null,
        };
        if (table) |t| b = t[b];
        if (opts.cbs == 0 or opts.conv == .none) return c.put(b);
        if (opts.conv == .ascii or opts.conv == .unblock) {
            if (b == ' ') {
                c.spaces += 1;
            } else {
                while (c.spaces != 0) : (c.spaces -= 1) try c.put(' ');
                try c.put(b);
            }
            c.column += 1;
            if (c.column == opts.cbs) {
                try c.put('\n');
                c.column = 0;
                c.spaces = 0;
            }
        } else if (byte == '\n') {
            const space = if (table) |t| t[' '] else ' ';
            while (c.column < opts.cbs) : (c.column += 1) try c.put(space);
            c.column = 0;
        } else {
            if (c.column == opts.cbs) c.truncated += 1;
            if (c.column < opts.cbs) try c.put(b);
            c.column +|= 1;
        }
    }
};

fn seek(io: Io, file: Io.File, size: usize, records: u64) void {
    if (records == 0) return;
    const offset = std.math.cast(i64, records *| size) orelse return;
    io.vtable.fileSeekBy(io.userdata, file, offset) catch {};
}

pub fn run(io: Io, alloc: std.mem.Allocator, args: Args, _: *Io.Writer) !u8 {
    const opts = options(args) orelse return 1;
    const cwd = Io.Dir.cwd();
    const input = if (opts.input) |path| cwd.openFile(io, path, .{}) catch |err| {
        std.debug.print("dd: open {s}: {s}\n", .{ path, reason(err) });
        return 1;
    } else Io.File.stdin();
    defer if (opts.input != null) input.close(io);
    const output = if (opts.output) |path| (if (opts.trunc)
        cwd.createFile(io, path, .{ .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o664) })
    else
        cwd.openFile(io, path, .{ .mode = .write_only })) catch |err| {
        std.debug.print("dd: create {s}: {s}\n", .{ path, reason(err) });
        return 1;
    } else Io.File.stdout();
    defer if (opts.output != null) output.close(io);
    var stderr = Io.File.stderr().writerStreaming(io, &.{});
    return copy(io, alloc, opts, input, output, &stderr.interface) catch |err| switch (err) {
        error.WriteFailed => 1,
        else => return err,
    };
}

fn copy(io: Io, alloc: std.mem.Allocator, opts: Options, input: Io.File, output: Io.File, diagnostics: *Io.Writer) !u8 {
    const fast = opts.ibs == opts.obs and opts.conv == .none and !opts.upper and !opts.lower;
    const ibuf = try alloc.alloc(u8, opts.ibs);
    defer alloc.free(ibuf);
    const obuf = try alloc.alloc(u8, if (fast) 0 else opts.obs);
    defer alloc.free(obuf);
    var copier: Copier = .{ .io = io, .file = output, .diagnostics = diagnostics, .opts = opts, .buf = obuf };
    defer copier.stats();
    seek(io, output, opts.obs, opts.oseek);
    seek(io, input, opts.ibs, opts.iseek);
    var skip = opts.skip;
    while (skip != 0) : (skip -= 1) _ = input.readStreaming(io, &.{ibuf}) catch break;
    var files = opts.files;
    while (true) {
        if (opts.sync or opts.noerror) @memset(ibuf, 0);
        var recovered = false;
        var n = if (opts.count != 0 and copier.in_full + copier.in_partial == opts.count) 0 else input.readStreaming(io, &.{ibuf}) catch |err| blk: {
            if (err == error.EndOfStream) break :blk 0;
            diagnostics.print("read: {s}\n", .{reason(err)}) catch {};
            if (opts.noerror and err == error.InputOutput) {
                if (io.vtable.fileSeekBy(io.userdata, input, @intCast(opts.ibs))) |_| {
                    // The pre-cleared buffer may hold a partially read record.
                    // Charge the record to -count and let sync pad it below.
                    copier.stats();
                    recovered = true;
                    break :blk std.mem.trimEnd(u8, ibuf, "\x00").len;
                } else |_| {}
            }
            try copier.write(obuf[0..copier.used]);
            return 1;
        };
        if (n == 0 and !recovered) {
            if (files <= 1) break;
            files -= 1;
        }
        if (n == opts.ibs) copier.in_full += 1 else {
            copier.in_partial += 1;
            if (opts.sync) n = opts.ibs;
        }
        // Plan 9 swabs only whole four-byte groups.
        if (opts.swab) {
            var i: usize = 0;
            while (i < n - n % 4) : (i += 2) std.mem.swap(u8, &ibuf[i], &ibuf[i + 1]);
        }
        if (fast) try copier.write(ibuf[0..n]) else for (ibuf[0..n]) |b| try copier.convert(b);
    }
    try copier.write(obuf[0..copier.used]);
    return 0;
}

test "dd block multipliers" {
    try std.testing.expectEqual(3072, number("2x3b"));
    try std.testing.expectEqual(4096, number("4k"));
}

test "dd skips one failed input block, charges count and syncs partial bytes" {
    const Fixture = struct {
        reads: usize = 0,
        skipped: i64 = 0,
        bytes: [8]u8 = undefined,
        len: usize = 0,

        fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            switch (op) {
                .file_read_streaming => |request| {
                    self.reads += 1;
                    if (self.reads == 1) {
                        request.data[0][0] = 'x';
                        return .{ .file_read_streaming = error.InputOutput };
                    }
                    if (self.reads > 2) return .{ .file_read_streaming = error.EndOfStream };
                    @memcpy(request.data[0], "test");
                    return .{ .file_read_streaming = 4 };
                },
                .file_write_streaming => |request| {
                    const data = request.data[0];
                    @memcpy(self.bytes[self.len..][0..data.len], data);
                    self.len += data.len;
                    return .{ .file_write_streaming = data.len };
                },
                else => unreachable,
            }
        }

        fn skipBlock(userdata: ?*anyopaque, _: Io.File, n: i64) Io.File.SeekError!void {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            self.skipped += n;
        }
    };
    var vtable = Io.failing.vtable.*;
    vtable.operate = Fixture.operate;
    vtable.fileSeekBy = Fixture.skipBlock;
    for ([_]bool{ true, false }) |sync| {
        var fixture: Fixture = .{};
        const io = Io{ .userdata = &fixture, .vtable = &vtable };
        const opts: Options = .{ .ibs = 4, .obs = 4, .count = 2, .noerror = true, .sync = sync };
        var text: [128]u8 = undefined;
        var diag = Io.Writer.fixed(&text);
        try std.testing.expectEqual(0, try copy(io, std.testing.allocator, opts, .stdin(), .stdout(), &diag));
        const before = "read: Input/output error\n0+0 records in\n0+0 records out\n1+1 records in\n";
        try std.testing.expectEqualStrings(if (sync) before ++ "2+0 records out\n" else before ++ "1+1 records out\n", diag.buffered());
        try std.testing.expectEqual(2, fixture.reads);
        try std.testing.expectEqual(4, fixture.skipped);
        try std.testing.expectEqualStrings(if (sync) "x\x00\x00\x00test" else "xtest", fixture.bytes[0..fixture.len]);
    }
}

// Conversion tables from plan9port src/cmd/dd.c.
const etoa = [256]u8{
    0x0,  0x1,  0x2,  0x3,  0x9c, 0x9,  0x86, 0x7f, 0x97, 0x8d, 0x8e, 0xb,  0xc,  0xd,  0xe,  0xf,
    0x10, 0x11, 0x12, 0x13, 0x9d, 0x85, 0x8,  0x87, 0x18, 0x19, 0x92, 0x8f, 0x1c, 0x1d, 0x1e, 0x1f,
    0x80, 0x81, 0x82, 0x83, 0x84, 0xa,  0x17, 0x1b, 0x88, 0x89, 0x8a, 0x8b, 0x8c, 0x5,  0x6,  0x7,
    0x90, 0x91, 0x16, 0x93, 0x94, 0x95, 0x96, 0x4,  0x98, 0x99, 0x9a, 0x9b, 0x14, 0x15, 0x9e, 0x1a,
    0x20, 0xa0, 0xa1, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0x5b, 0x2e, 0x3c, 0x28, 0x2b, 0x21,
    0x26, 0xa9, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf, 0xb0, 0xb1, 0x5d, 0x24, 0x2a, 0x29, 0x3b, 0x5e,
    0x2d, 0x2f, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0x7c, 0x2c, 0x25, 0x5f, 0x3e, 0x3f,
    0xba, 0xbb, 0xbc, 0xbd, 0xbe, 0xbf, 0xc0, 0xc1, 0xc2, 0x60, 0x3a, 0x23, 0x40, 0x27, 0x3d, 0x22,
    0xc3, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9,
    0xca, 0x6a, 0x6b, 0x6c, 0x6d, 0x6e, 0x6f, 0x70, 0x71, 0x72, 0xcb, 0xcc, 0xcd, 0xce, 0xcf, 0xd0,
    0xd1, 0x7e, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7,
    0xd8, 0xd9, 0xda, 0xdb, 0xdc, 0xdd, 0xde, 0xdf, 0xe0, 0xe1, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7,
    0x7b, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0xe8, 0xe9, 0xea, 0xeb, 0xec, 0xed,
    0x7d, 0x4a, 0x4b, 0x4c, 0x4d, 0x4e, 0x4f, 0x50, 0x51, 0x52, 0xee, 0xef, 0xf0, 0xf1, 0xf2, 0xf3,
    0x5c, 0x9f, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5a, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9,
    0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0xfa, 0xfb, 0xfc, 0xfd, 0xfe, 0xff,
};
const atoe = [256]u8{
    0x0,  0x1,  0x2,  0x3,  0x37, 0x2d, 0x2e, 0x2f, 0x16, 0x5,  0x25, 0xb,  0xc,  0xd,  0xe,  0xf,
    0x10, 0x11, 0x12, 0x13, 0x3c, 0x3d, 0x32, 0x26, 0x18, 0x19, 0x3f, 0x27, 0x1c, 0x1d, 0x1e, 0x1f,
    0x40, 0x4f, 0x7f, 0x7b, 0x5b, 0x6c, 0x50, 0x7d, 0x4d, 0x5d, 0x5c, 0x4e, 0x6b, 0x60, 0x4b, 0x61,
    0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0x7a, 0x5e, 0x4c, 0x7e, 0x6e, 0x6f,
    0x7c, 0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xd1, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6,
    0xd7, 0xd8, 0xd9, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0x4a, 0xe0, 0x5a, 0x5f, 0x6d,
    0x79, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96,
    0x97, 0x98, 0x99, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xc0, 0x6a, 0xd0, 0xa1, 0x7,
    0x20, 0x21, 0x22, 0x23, 0x24, 0x15, 0x6,  0x17, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x9,  0xa,  0x1b,
    0x30, 0x31, 0x1a, 0x33, 0x34, 0x35, 0x36, 0x8,  0x38, 0x39, 0x3a, 0x3b, 0x4,  0x14, 0x3e, 0xe1,
    0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57,
    0x58, 0x59, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75,
    0x76, 0x77, 0x78, 0x80, 0x8a, 0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0x90, 0x9a, 0x9b, 0x9c, 0x9d, 0x9e,
    0x9f, 0xa0, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7,
    0xb8, 0xb9, 0xba, 0xbb, 0xbc, 0xbd, 0xbe, 0xbf, 0xca, 0xcb, 0xcc, 0xcd, 0xce, 0xcf, 0xda, 0xdb,
    0xdc, 0xdd, 0xde, 0xdf, 0xea, 0xeb, 0xec, 0xed, 0xee, 0xef, 0xfa, 0xfb, 0xfc, 0xfd, 0xfe, 0xff,
};
const atoibm = [256]u8{
    0x0,  0x1,  0x2,  0x3,  0x37, 0x2d, 0x2e, 0x2f, 0x16, 0x5,  0x25, 0xb,  0xc,  0xd,  0xe,  0xf,
    0x10, 0x11, 0x12, 0x13, 0x3c, 0x3d, 0x32, 0x26, 0x18, 0x19, 0x3f, 0x27, 0x1c, 0x1d, 0x1e, 0x1f,
    0x40, 0x5a, 0x7f, 0x7b, 0x5b, 0x6c, 0x50, 0x7d, 0x4d, 0x5d, 0x5c, 0x4e, 0x6b, 0x60, 0x4b, 0x61,
    0xf0, 0xf1, 0xf2, 0xf3, 0xf4, 0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0x7a, 0x5e, 0x4c, 0x7e, 0x6e, 0x6f,
    0x7c, 0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9, 0xd1, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6,
    0xd7, 0xd8, 0xd9, 0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xad, 0xe0, 0xbd, 0x5f, 0x6d,
    0x79, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x91, 0x92, 0x93, 0x94, 0x95, 0x96,
    0x97, 0x98, 0x99, 0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xc0, 0x4f, 0xd0, 0xa1, 0x7,
    0x20, 0x21, 0x22, 0x23, 0x24, 0x15, 0x6,  0x17, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x9,  0xa,  0x1b,
    0x30, 0x31, 0x1a, 0x33, 0x34, 0x35, 0x36, 0x8,  0x38, 0x39, 0x3a, 0x3b, 0x4,  0x14, 0x3e, 0xe1,
    0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, 0x49, 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57,
    0x58, 0x59, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75,
    0x76, 0x77, 0x78, 0x80, 0x8a, 0x8b, 0x8c, 0x8d, 0x8e, 0x8f, 0x90, 0x9a, 0x9b, 0x9c, 0x9d, 0x9e,
    0x9f, 0xa0, 0xaa, 0xab, 0xac, 0xad, 0xae, 0xaf, 0xb0, 0xb1, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6, 0xb7,
    0xb8, 0xb9, 0xba, 0xbb, 0xbc, 0xbd, 0xbe, 0xbf, 0xca, 0xcb, 0xcc, 0xcd, 0xce, 0xcf, 0xda, 0xdb,
    0xdc, 0xdd, 0xde, 0xdf, 0xea, 0xeb, 0xec, 0xed, 0xee, 0xef, 0xfa, 0xfb, 0xfc, 0xfd, 0xfe, 0xff,
};
