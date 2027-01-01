// Venti tree traversal shared by dump and copy. The destination only sees
// parent blocks once all their descendants have been handled.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const vt = @import("venti.zig");
const Score = vt.Score;
const Key = struct { score: Score, kind: u8 };
const Cmd = @import("command.zig").Command;

fn find(c: *vt.Client, link: Score, buf: []u8) !u8 {
    for (0..17) |i| {
        const kind: u8 = @intCast(i);
        _ = c.read(link, kind, buf) catch |err| if (err == error.Remote) continue else return err;
        return kind;
    }
    return error.BlockNotFound;
}

fn hex(out: *Io.Writer, n: u32) !void {
    if (n == 0) try out.writeByte('0') else try out.print("0x{x}", .{n});
}

const Walk = struct {
    a: Alloc,
    source: *vt.Client,
    dst: ?*vt.Client = null,
    out: *Io.Writer,
    fast: bool = false,
    rewrite: bool = false,
    ignore: bool = false,
    verbose: bool = false,
    memoize: bool = false,
    visited: std.AutoHashMapUnmanaged(Key, Score) = .empty,
    changed: u64 = 0,
    skipped: u64 = 0,
    written: u64 = 0,

    fn indent(w: *Walk, depth: usize) !void {
        try w.out.splatByteAll(' ', @min(4 * depth, 255));
    }

    fn visit(w: *Walk, link: Score, kind: u8, depth: usize) anyerror!Score {
        if (depth > 512) return error.TreeTooDeep;
        const dumping = w.dst == null;
        const key = Key{ .score = link, .kind = kind };
        if (!dumping) {
            if (std.mem.eql(u8, &link, &vt.empty) or std.mem.allEqual(u8, &link, 0)) return link;
            if (w.visited.get(key)) |old| {
                w.skipped += 1;
                return old;
            }
        }
        const buf = try w.a.alloc(u8, 65535);
        defer w.a.free(buf);
        if (w.fast) {
            if (w.dst.?.read(link, kind, buf)) |_| return link else |err| if (err != error.Remote) return err;
        }
        const bytes = w.source.read(link, kind, buf) catch |err| {
            if (err != error.Remote) return err;
            if (dumping) {
                try w.indent(depth);
                try w.out.print("error reading {x}: {s}\n", .{ &link, w.source.reason[0..w.source.reason_len] });
                return link;
            }
            if (w.rewrite) {
                w.changed += 1;
                return vt.empty;
            }
            if (w.ignore) return link;
            return err;
        };
        const n = bytes.len;
        if (dumping) try w.indent(depth);
        switch (kind) {
            vt.root_type => {
                const r = try vt.Root.unpack(bytes);
                if (dumping) try w.out.print("{x} root name={s} type={s} prev={x} bsize={d}\n", .{ &link, r.name, r.kind, &r.prev, r.blocksize });
                const prev = if (dumping) r.prev else try w.visit(r.prev, vt.root_type, depth + 1);
                const child = try w.visit(r.link, vt.dir_type, depth + 1);
                if (w.rewrite) {
                    @memcpy(buf[258..278], &child);
                    @memcpy(buf[280..300], &prev);
                }
            },
            vt.dir_type => {
                if (dumping) try w.out.print("{x} dir n={d}\n", .{ &link, n });
                var pos: usize = 0;
                while (pos < n) : (pos += 40) {
                    var record: [40]u8 = @splat(0);
                    const slice = buf[pos..@min(n, pos + 40)];
                    @memcpy(record[0..slice.len], slice);
                    const e = try vt.Entry.unpack(&record);
                    if (dumping) {
                        try w.indent(depth + 1);
                        try w.out.print("{d}: gen=", .{pos / 40});
                        try hex(w.out, e.gen);
                        try w.out.print(" psize={d} dsize={d} type={d} flags=", .{ e.psize, e.dsize, e.kind });
                        try hex(w.out, e.flags);
                        try w.out.print(" size={d} score={x}\n", .{ e.size, &e.link });
                    } else if (e.flags & vt.Entry.active == 0) continue;
                    const child = try w.visit(e.link, e.kind, depth + @as(usize, if (dumping) 2 else 1));
                    if (w.rewrite and !std.mem.eql(u8, &child, &e.link)) {
                        if (slice.len != 40) return error.TruncatedEntry;
                        @memcpy(slice[20..], &child);
                    }
                }
            },
            vt.data_type => if (dumping) {
                try w.out.print("{x} data n={d}", .{ &link, n });
                for (bytes, 0..) |byte, i| {
                    if (i % 16 == 0) {
                        try w.out.writeByte('\n');
                        try w.indent(depth + 1);
                    }
                    try w.out.print(" {x:0>2}", .{byte});
                }
                try w.out.writeByte('\n');
            },
            else => {
                // Upstream dump labels data pointer depths relative to DirType too.
                if (dumping) try w.out.print("{x} {s}+{d}\n", .{ &link, if (kind >= vt.dir_type) "dir" else "data", @as(i16, kind) - vt.dir_type });
                if (n % 20 != 0) return error.InvalidPointer;
                var pos: usize = 0;
                while (pos < n) : (pos += 20) {
                    const child = try w.visit(buf[pos..][0..20].*, kind - 1, depth + 1);
                    if (w.rewrite) @memcpy(buf[pos..][0..20], &child);
                }
            },
        }
        if (dumping) return link;
        const result = try w.dst.?.write(kind, buf[0..n]);
        w.written += 1;
        if (w.verbose) std.debug.print("copied {x} type {d}\n", .{ &result, kind });
        if (w.memoize) try w.visited.put(w.a, key, result);
        return result;
    }
};

fn readList(io: Io, w: *Walk, args: []const [:0]const u8, buf: []u8) !void {
    var count: u64 = 0;
    for (0..@max(1, args.len)) |i| {
        const f = if (args.len == 0) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[i], .{});
        defer if (args.len != 0) f.close(io);
        var rb: [8192]u8 = undefined;
        var in = f.readerStreaming(io, &rb);
        while (try in.interface.takeDelimiter('\n')) |line| {
            var fields = std.mem.tokenizeAny(u8, line, " \t\r");
            const text = fields.next() orelse return error.BadList;
            const kind = fields.next() orelse return error.BadList;
            if (text.len != 40 or fields.next() != null) return error.BadList;
            _ = try w.source.read(try vt.parse(text), try std.fmt.parseInt(u8, kind, 10), buf);
            count += 1;
            if (count % 1000 == 0) try w.out.print("{d}...", .{count});
        }
    }
}

pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, cmd: Cmd, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    const copy = cmd == .@"venti/copy";
    var source: vt.Session = undefined;
    var dst: vt.Session = undefined;
    var w = Walk{ .a = a, .source = &source.client, .out = out };
    defer w.visited.deinit(a);
    var host = env.get("venti");
    var args = argv;
    var kind: ?u8 = null;
    var debug = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, end| {
            if (copy == (flag == 'h')) return error.Usage;
            switch (flag) {
                'f' => w.fast = true,
                'm' => w.memoize = true,
                'r' => w.rewrite = true,
                'i' => w.ignore = true,
                'v' => w.verbose = true,
                'V' => debug = true,
                'h', 't' => {
                    const value = try @import("services.zig").value(arg[end..], &args);
                    if (flag == 'h') host = value else kind = try std.fmt.parseInt(u8, value, 10);
                    break;
                },
                else => return error.Usage,
            }
        }
    }
    if (copy) {
        if (args.len != 3 or (w.ignore and w.rewrite)) return error.Usage;
        host = args[0];
    } else if (cmd == .@"venti/dump" and args.len != 1) return error.Usage;
    try source.connect(io, host orelse return error.NoVentiAddress);
    defer source.close(io);
    source.client.debug = debug;
    const buf = try a.alloc(u8, 65535);
    defer a.free(buf);
    if (cmd == .@"venti/readlist") {
        try readList(io, &w, args, buf);
        return 0;
    }
    const text = args[args.len - 1];
    const parsed = try vt.vtparsescore(text);
    const link = parsed.link;
    const selected = kind orelse try find(w.source, link, buf);
    if (copy) {
        try dst.connect(io, args[1]);
        dst.client.debug = debug;
        w.dst = &dst.client;
    }
    defer if (copy) dst.close(io);
    const result = try w.visit(link, selected, 0);
    if (copy) try w.dst.?.sync();
    if (w.changed != 0) {
        const prefix = parsed.prefix orelse "<nil>";
        try out.print("{s}:{x} ({d} pointers rewritten)\n", .{ prefix, &result, w.changed });
    }
    if (w.verbose) try out.print("{d} skipped, {d} written\n", .{ w.skipped, w.written });
    return 0;
}
