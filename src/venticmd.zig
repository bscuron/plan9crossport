const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const Command = @import("command.zig").Command;
const vt = @import("venti.zig");
const quote = @import("flags.zig").quote;
const max = 65535;

const Options = struct {
    host: ?Str = null,
    kind: ?u8 = null,
    truncate: bool = false,
    skip: bool = false,
    verbose: bool = false,
    debug: bool = false,
};

fn options(cmd: Command, args: *Args) !Options {
    var o = Options{};
    while (args.len > 0 and args.*[0].len > 1 and args.*[0][0] == '-') {
        const arg = args.*[0];
        args.* = args.*[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            'v', 'V' => {
                if (cmd != .@"venti/readfile" and cmd != .@"venti/writefile") return error.Usage;
                if (flag == 'v') o.verbose = true else o.debug = true;
            },
            'z' => if (cmd == .@"venti/write") {
                o.truncate = true;
            } else return error.Usage,
            'x' => if (cmd == .@"venti/sync") {
                o.skip = true;
            } else return error.Usage,
            'h', 't' => {
                const value = try @import("services.zig").value(arg[end..], args);
                if (flag == 'h') o.host = value else {
                    if (cmd != .@"venti/read" and cmd != .@"venti/write") return error.Usage;
                    o.kind = std.fmt.parseInt(u8, value, 10) catch return error.Usage;
                    if (o.kind.? > vt.root_type) return error.InvalidType;
                }
                break;
            },
            else => return error.Usage,
        };
    }
    const valid = switch (cmd) {
        .@"venti/readfile", .@"venti/read" => args.len == 1,
        .@"venti/mkroot" => args.len == 5,
        .@"venti/root" => args.len > 0,
        else => args.len == 0,
    };
    if (!valid) return error.Usage;
    return o;
}

fn printRoot(out: *Io.Writer, link: vt.Score, r: vt.Root) !void {
    try out.print("{x}: ", .{&link});
    try quote(out, r.name);
    try out.writeByte(' ');
    try quote(out, r.kind);
    try out.print(" {x} {d} {x}\n", .{ &r.link, r.blocksize, &r.prev });
}

fn execute(io: Io, a: Alloc, cmd: Command, args: Args, out: *Io.Writer, c: *vt.Client, o: Options) !void {
    switch (cmd) {
        .@"venti/read" => {
            const link = (try vt.vtparsescore(args[0])).link;
            const buf = try a.alloc(u8, max);
            defer a.free(buf);
            if (o.kind) |kind| return out.writeAll(try c.read(link, kind, buf));
            for (0..vt.root_type + 1) |index| {
                const kind: u8 = @intCast(index);
                const data = c.read(link, kind, buf) catch |err| if (err == error.Remote) continue else return err;
                std.debug.print("venti/read{s}{s} {x} {d}\n", .{ if (o.host != null) " -h" else "", o.host orelse "", &link, kind });
                return out.writeAll(data);
            }
            return error.Remote;
        },
        .@"venti/write" => {
            const buf = try a.alloc(u8, max + 1);
            defer a.free(buf);
            var rb: [4096]u8 = undefined;
            var input = Io.File.stdin().readerStreaming(io, &rb);
            const n = try input.interface.readSliceShort(buf);
            if (n > max) return error.InputTooBig;
            const kind = o.kind orelse vt.data_type;
            const bytes = if (o.truncate) vt.truncate(kind, buf[0..n]) else buf[0..n];
            const link = try c.write(kind, bytes);
            try out.print("{x}\n", .{&link});
        },
        .@"venti/writefile" => {
            var rb: [8192]u8 = undefined;
            var input = Io.File.stdin().readerStreaming(io, &rb);
            const entry = try vt.writeFile(a, c, &input.interface, vt.data_type, 8192, 8192);
            const root = vt.Root{ .name = "data", .kind = "file", .link = try c.write(vt.dir_type, &try entry.pack()), .blocksize = 8192, .prev = @splat(0) };
            const link = try c.write(vt.root_type, &try root.pack());
            try out.print("file:{x}\n", .{&link});
        },
        .@"venti/readfile" => {
            const parsed = try vt.vtparsescore(args[0]);
            if (!std.mem.eql(u8, parsed.prefix orelse "", "file")) return error.InvalidScore;
            const link = parsed.link;
            var root_buf: [vt.Root.size]u8 = undefined;
            const root = try vt.Root.unpack(try c.read(link, vt.root_type, &root_buf));
            if (!std.mem.eql(u8, root.kind, "file")) return error.InvalidRootType;
            if (o.verbose) {
                var err_buf: [1024]u8 = undefined;
                var stderr = Io.File.stderr().writerStreaming(io, &err_buf);
                try printRoot(&stderr.interface, link, root);
                try stderr.interface.flush();
            }
            var entry_buf: [vt.Entry.encoded_size]u8 = undefined;
            const entry = try vt.Entry.unpack(try c.read(root.link, vt.dir_type, &entry_buf));
            if (entry.kind >= vt.dir_type) return error.InvalidEntry;
            var file = try vt.File.open(a, c, entry, @min(root.blocksize, 16 * 1024 * 1024));
            defer file.close(a);
            try file.copy(out);
        },
        .@"venti/sync" => if (!o.skip) try c.sync(),
        .@"venti/mkroot" => {
            const root = vt.Root{ .name = args[0], .kind = args[1], .link = (try vt.vtparsescore(args[2])).link, .blocksize = try std.fmt.parseInt(u32, args[3], 10), .prev = (try vt.vtparsescore(args[4])).link };
            const link = try c.write(vt.root_type, &try root.pack());
            try c.sync();
            try out.print("{x}\n", .{&link});
        },
        .@"venti/root" => {
            var buf: [vt.Root.size]u8 = undefined;
            for (args) |arg| {
                const parsed = vt.vtparsescore(arg) catch {
                    std.debug.print("cannot parse score '{s}'\n", .{arg});
                    continue;
                };
                const link = parsed.link;
                const bytes = c.read(link, vt.root_type, &buf) catch |err| {
                    if (err != error.Remote) return err;
                    std.debug.print("could not read block {x}: {s}\n", .{ &link, c.reason[0..c.reason_len] });
                    continue;
                };
                const root = vt.Root.unpack(bytes) catch |err| {
                    std.debug.print("unpacking block {x}: {s}\n", .{ &link, @errorName(err) });
                    continue;
                };
                try printRoot(out, link, root);
            }
        },
        else => unreachable,
    }
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, cmd: Command, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    const o = try options(cmd, &args);
    const host = o.host orelse env.get("venti") orelse return error.NoVentiAddress;
    var session: vt.Session = undefined;
    try session.connect(io, host);
    defer session.close(io);
    session.client.debug = o.debug;
    execute(io, a, cmd, args, out, &session.client, o) catch |err| {
        if (err != error.Remote) return err;
        std.debug.print("{s}: {s}\n", .{ @tagName(cmd), session.client.reason[0..session.client.reason_len] });
        return 1;
    };
    return 0;
}
