const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Field = struct { side: usize, index: usize };

const Options = struct {
    key: [2]usize = .{ 0, 0 },
    extra: [2]bool = .{ false, false },
    only_extra: bool = false,
    separator: ?Str = null,
    empty: Str = "",
    list: [200]?Field = undefined,
    count: usize = 0,

    fn append(o: *Options, value: Str) !void {
        if (o.count == o.list.len) return error.InvalidFields;
        o.list[o.count] = if (std.mem.eql(u8, value, "0")) null else if (value.len >= 3 and value[1] == '.') .{
            .side = try side(value[0..1]),
            .index = try index(value[2..]),
        } else return error.InvalidFields;
        o.count += 1;
    }

    fn side(s: Str) !usize {
        if (s.len != 1 or (s[0] != '1' and s[0] != '2')) return error.Usage;
        return s[0] - '1';
    }

    fn index(s: Str) !usize {
        const n = std.fmt.parseInt(usize, s, 10) catch return error.InvalidFields;
        if (n == 0 or n > 100) return error.InvalidFields;
        return n - 1;
    }

    fn parse(args: *Args) !Options {
        var o = Options{};
        while (args.len > 0 and args.*[0].len > 1 and args.*[0][0] == '-') {
            const arg = args.*[0];
            args.* = args.*[1..];
            if (std.mem.eql(u8, arg, "--")) break;
            if (arg[1] == 'o' and arg.len == 2 and args.len > 0 and std.mem.findScalar(u8, args.*[0], ',') == null) {
                o.count = 0;
                while (args.len > 2) {
                    try o.append(args.*[0]);
                    args.* = args.*[1..];
                }
                continue;
            }
            const value = if (arg.len > 2 and arg[1] != 'j') arg[2..] else blk: {
                if (args.len == 0) return error.Usage;
                const s = args.*[0];
                args.* = args.*[1..];
                break :blk s;
            };
            switch (arg[1]) {
                'a', 'v' => {
                    o.extra[try side(value)] = true;
                    if (arg[1] == 'v') o.only_extra = true;
                },
                '1', '2' => o.key[arg[1] - '1'] = try index(value),
                'j' => {
                    if (arg.len == 2) o.key = @splat(try index(value)) else o.key[try side(arg[2..])] = try index(value);
                },
                't' => {
                    if (value.len == 0) return error.Usage;
                    o.separator = value;
                },
                'e' => o.empty = value,
                'o' => {
                    o.count = 0;
                    var it = std.mem.splitScalar(u8, value, ',');
                    while (it.next()) |v| try o.append(v);
                },
                else => return error.Usage,
            }
        }
        if (args.len != 2) return error.Usage;
        return o;
    }
};

const Input = struct {
    reader: Io.File.Reader,
    start: u64 = 0,
    fields: [99]Str = undefined,
    count: usize = 0,
    join_field: usize,
    truncated: bool = false,

    fn advance(in: *Input, o: *const Options) !void {
        in.start = in.reader.logicalPos();
        in.count = 0;
        const reader = &in.reader.interface;
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => if (reader.bufferedLen() == 0) return else reader.take(reader.bufferedLen()) catch unreachable,
            error.StreamTooLong => reader.take(reader.bufferedLen()) catch unreachable,
            else => return err,
        };
        if (line[line.len - 1] != '\n') in.truncated = true;
        var rest: Str = std.mem.sliceTo(std.mem.trimEnd(u8, line, "\n"), 0);
        const sep = if (o.separator) |s| s[0..@import("utf.zig").decode(s).?.width] else " ";
        const spaces = if (o.separator == null) " \t" else " ";
        while (in.count < in.fields.len) {
            if (sep[0] == ' ') rest = std.mem.trimStart(u8, rest, spaces);
            const end = (if (o.separator == null) std.mem.findAny(u8, rest, " \t") else std.mem.find(u8, rest, sep)) orelse rest.len;
            in.fields[in.count] = rest[0..end];
            in.count += 1;
            if (end == rest.len) return;
            rest = rest[end + sep.len ..];
        }
        in.truncated = true;
    }

    fn key(in: *const Input) Str {
        return if (in.join_field < in.count) in.fields[in.join_field] else "";
    }
};

fn emit(out: *Io.Writer, o: *const Options, inputs: *const [2]Input, skip: ?usize) !void {
    const separator = o.separator orelse " ";
    const key = if (skip == 0) inputs[1].key() else inputs[0].key();
    if (o.count == 0) {
        try out.writeAll(key);
        for (inputs, 0..) |*in, side| {
            if (skip == side) continue;
            for (in.fields[0..in.count], 0..) |field, i| {
                if (i == in.join_field) continue;
                try out.writeAll(separator);
                try out.writeAll(field);
            }
        }
    } else {
        for (o.list[0..o.count], 0..) |item, i| {
            if (i != 0) try out.writeAll(separator);
            if (item) |field| {
                const in = &inputs[field.side];
                const value = if (skip != field.side and field.index < in.count) in.fields[field.index] else "";
                try out.writeAll(if (value.len == 0) o.empty else value);
            } else try out.writeAll(key);
        }
    }
    try out.writeByte('\n');
}

fn join(inputs: *[2]Input, inner: usize, o: *const Options, out: *Io.Writer) !void {
    const a = &inputs[1 - inner];
    const b = &inputs[inner];
    try a.advance(o);
    try b.advance(o);
    while (a.count != 0 or b.count != 0) {
        const ordering = if (a.count == 0) std.math.Order.gt else if (b.count == 0) std.math.Order.lt else std.mem.order(u8, a.key(), b.key());
        if (ordering != .eq) {
            const side = if (ordering == .lt) 1 - inner else inner;
            if (o.extra[side]) try emit(out, o, inputs, 1 - side);
            try inputs[side].advance(o);
            continue;
        }
        // Replay just the matching run on the seekable input for duplicate keys.
        const start = b.start;
        var key_buf: [1024]u8 = undefined;
        const key = key_buf[0..a.key().len];
        @memcpy(key, a.key());
        while (true) {
            while (b.count != 0 and std.mem.eql(u8, key, b.key())) {
                if (!o.only_extra) try emit(out, o, inputs, null);
                try b.advance(o);
            }
            try a.advance(o);
            if (a.count == 0 or !std.mem.eql(u8, key, a.key())) break;
            try b.reader.seekTo(start);
            try b.advance(o);
        }
    }
}

pub fn run(io: Io, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    const options = Options.parse(&args) catch |err| {
        if (err == error.InvalidFields) std.debug.print("join: invalid -o list\n", .{}) else std.debug.print("join: usage: join [-1 x -2 y] [-o list] file1 file2\n", .{});
        return 1;
    };
    var buffers: [2][1023]u8 = undefined;
    var inputs: [2]Input = undefined;
    var opened: [2]?Io.File = .{ null, null };
    defer for (opened) |file| {
        if (file) |f| f.close(io);
    };
    var inner: ?usize = null;
    for (args, 0..) |arg, i| {
        if (!std.mem.eql(u8, arg, "-")) {
            opened[i] = Io.Dir.cwd().openFile(io, arg, .{}) catch {
                std.debug.print("join: can't open {s}\n", .{arg});
                return 1;
            };
        }
        const file = opened[i] orelse Io.File.stdin();
        const regular = if (file.stat(io)) |s| s.kind == .file else |_| false;
        if (regular) inner = i;
        inputs[i] = .{
            .reader = if (regular) file.reader(io, &buffers[i]) else file.readerStreaming(io, &buffers[i]),
            .join_field = options.key[i],
        };
    }
    if (inner == null) {
        std.debug.print("join: neither file is randomly accessible\n", .{});
        return 1;
    }
    try join(&inputs, inner.?, &options, out);
    if (inputs[0].truncated or inputs[1].truncated) {
        std.debug.print("join: some input line was truncated\n", .{});
        return 1;
    }
    return 0;
}
