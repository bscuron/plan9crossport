const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const utf = @import("utf.zig");
const line_size = 1023;
const atoi = @import("strtol.zig").atoi;
const Field = struct { side: usize, number: i32 };

// join.c decrements the field numbers after parsing. Treat nonpositive
// numbers as missing fields instead of indexing before the field array.
fn fieldIndex(n: i32) usize {
    return if (n > 0) @intCast(n - 1) else std.math.maxInt(usize);
}

const Options = struct {
    key: [2]usize = .{ 0, 0 },
    extra: [2]bool = .{ false, false },
    separator: ?Str = null,
    empty: Str = "",
    list: [200]?Field = undefined,
    count: usize = 0,

    fn append(o: *Options, value: Str, compact: bool) !usize {
        if (value.len == 0) return error.InvalidFields;
        if (value[0] == '0') {
            o.list[o.count] = null;
            o.count += 1;
            return 1;
        }
        if (value.len < 2 or value[1] != '.' or (value[0] != '1' and value[0] != '2')) return error.InvalidFields;
        // Only the comma/attached syntax checks the first character.
        if (compact and (value.len < 3 or !std.ascii.isDigit(value[2]))) return error.InvalidFields;
        o.list[o.count] = .{ .side = value[0] - '1', .number = atoi(value[2..]) };
        o.count += 1;
        // oparse reads the full index with atoi but advances by one digit.
        return 3;
    }

    fn incomplete(flag: u8) error{Incomplete} {
        std.debug.print("join: incomplete option -{c}\n", .{flag});
        return error.Incomplete;
    }

    fn parse(args: *Args) !Options {
        var o = Options{};
        while (args.len > 0 and args.*[0].len > 1 and args.*[0][0] == '-') {
            const arg = args.*[0];
            args.* = args.*[1..];
            switch (arg[1]) {
                '-' => break,
                'o' => {
                    o.count = 0;
                    if (arg.len == 2 and (args.len == 0 or std.mem.findScalar(u8, args.*[0], ',') == null)) {
                        while (args.len > 0 and o.count < o.list.len) {
                            _ = o.append(args.*[0], false) catch break;
                            args.* = args.*[1..];
                        }
                        continue;
                    }
                },
                'j' => {
                    if (args.len == 0) continue;
                    const field = fieldIndex(atoi(args.*[0]));
                    args.* = args.*[1..];
                    if (arg.len > 2 and (arg[2] == '1' or arg[2] == '2')) {
                        o.key[arg[2] - '1'] = field;
                    } else o.key = @splat(field);
                    continue;
                },
                'a', '1', '2', 't', 'e' => {},
                // join.1 documents -v, but join.c skips it along with
                // other unknown options and consumes no following argument.
                else => continue,
            }
            const value: Str = if (arg.len > 2) arg[2..] else blk: {
                if (args.len == 0 or std.mem.startsWith(u8, args.*[0], "-")) return incomplete(arg[1]);
                const s = args.*[0];
                args.* = args.*[1..];
                break :blk s;
            };
            switch (arg[1]) {
                'a' => {
                    if (value.len == 0 or (value[0] != '1' and value[0] != '2')) return incomplete('a');
                    o.extra[value[0] - '1'] = true;
                },
                '1', '2' => o.key[arg[1] - '1'] = fieldIndex(atoi(value)),
                't' => o.separator = value,
                'e' => o.empty = value,
                'o' => {
                    var rest = value;
                    while (rest.len > 0 and o.count < o.list.len) {
                        rest = rest[try o.append(rest, true)..];
                        if (std.mem.startsWith(u8, rest, ",")) rest = rest[1..];
                    }
                },
                else => unreachable,
            }
        }
        for (o.list[0..o.count]) |item| {
            if (item) |field| if (field.number > 100) return error.FieldTooBig;
        }
        if (args.len != 2) return error.Usage;
        return o;
    }
};

// strtorune converts each malformed byte to Runeerror, even at the
// end of a chunk. The encoded keys must compare equal after conversion.
fn writeRunes(out: *Io.Writer, bytes: Str) !void {
    var rest = bytes;
    while (utf.decode(rest)) |r| {
        try utf.write(out, r.value);
        rest = rest[r.width..];
    }
}

const Input = struct {
    decoded: [line_size * 3]u8 = undefined,
    reader: Io.File.Reader,
    start: u64 = 0,
    fields: [99]Str = undefined,
    count: usize = 0,
    join_field: usize,
    truncated: bool = false,

    fn init(io: Io, file: Io.File, buffer: []u8, key_index: usize, seekable: bool) Input {
        var reader = file.readerStreaming(io, buffer);
        if (seekable) reader.seek_err = null; // readerStreaming assumes unseekable.
        return .{ .reader = reader, .join_field = key_index };
    }

    fn advance(in: *Input, o: *const Options) !void {
        try in.readFrom(&in.reader, o);
    }

    fn readFrom(in: *Input, source: *Io.File.Reader, o: *const Options) !void {
        in.start = source.logicalPos();
        in.count = 0;
        const reader = &source.interface;
        const line = reader.takeDelimiterInclusive('\n') catch |err| switch (err) {
            // fgets treats a read error (including a directory) as EOF.
            error.EndOfStream, error.ReadFailed => if (reader.bufferedLen() == 0) return else reader.take(reader.bufferedLen()) catch unreachable,
            error.StreamTooLong => reader.take(reader.bufferedLen()) catch unreachable,
        };
        const text = std.mem.sliceTo(line, 0);
        if (!std.mem.endsWith(u8, text, "\n")) in.truncated = true;
        var rest: Str = std.mem.trimEnd(u8, text, "\n");
        // Shared stdin can refill the same buffer for the other operand.
        if (source != &in.reader or !std.unicode.utf8ValidateSlice(rest)) {
            var writer = Io.Writer.fixed(&in.decoded);
            try writeRunes(&writer, rest);
            rest = writer.buffered();
        }
        // Split on the first rune but retain the entire original string
        // for printing. An empty -t argument denotes the NUL rune.
        var buf: [utf.UTFmax]u8 = undefined;
        const sep = if (utf.decode(o.separator orelse " ")) |r| buf[0..utf.runetochar(&buf, r.value)] else "\x00";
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
                const index = fieldIndex(field.number);
                const value = if (skip != field.side and index < in.count) in.fields[index] else "";
                if (value.len == 0) try writeRunes(out, o.empty) else try out.writeAll(value);
            } else try out.writeAll(key);
        }
    }
    try out.writeByte('\n');
}

fn reposition(reader: *Io.File.Reader, position: u64) !void {
    // Keep offsets relative to the inherited descriptor position and
    // account for bytes read ahead before changing the shared cursor.
    reader.interface.tossBuffered();
    const current: i64 = @intCast(reader.logicalPos());
    const target: i64 = @intCast(position);
    try reader.seekBy(target - current);
}

// With two dash operands seek2 uses one FILE for both sides. In particular,
// bot2 may point before the current right record after a left-side read.
fn joinShared(inputs: *[2]Input, source: *Io.File.Reader, o: *const Options, out: *Io.Writer) !void {
    const a = &inputs[0];
    const b = &inputs[1];
    var bottom = source.logicalPos();
    try a.readFrom(source, o);
    try b.readFrom(source, o);
    while ((a.count != 0 and b.count != 0) or
        ((o.extra[0] or o.extra[1]) and (a.count != 0 or b.count != 0)))
    {
        if (a.count == 0 or (b.count != 0 and std.mem.lessThan(u8, b.key(), a.key()))) {
            if (o.extra[1]) try emit(out, o, inputs, 0);
            bottom = source.logicalPos();
            try b.readFrom(source, o);
        } else if (b.count == 0 or std.mem.lessThan(u8, a.key(), b.key())) {
            if (o.extra[0]) try emit(out, o, inputs, 1);
            try a.readFrom(source, o);
        } else {
            var top: u64 = undefined;
            while (true) {
                try emit(out, o, inputs, null);
                top = source.logicalPos();
                try b.readFrom(source, o);
                if (b.count == 0 or !std.mem.eql(u8, a.key(), b.key())) break;
            }
            try reposition(source, bottom);
            try b.readFrom(source, o);
            try a.readFrom(source, o);
            while (a.count != 0 and b.count != 0 and std.mem.eql(u8, a.key(), b.key())) {
                try emit(out, o, inputs, null);
                try b.readFrom(source, o);
            }
            // A second reset to bottom would repeat the identical pair
            // forever because both get2 and get1 share the cursor.
            if (b.count == 0 or (a.count != 0 and std.mem.lessThan(u8, a.key(), b.key()))) return;
            try reposition(source, top);
            bottom = top;
            try b.readFrom(source, o);
        }
    }
}

fn join(inputs: *[2]Input, inner: usize, o: *const Options, out: *Io.Writer) !void {
    const a = &inputs[1 - inner];
    const b = &inputs[inner];
    try a.advance(o);
    try b.advance(o);
    while ((a.count != 0 and b.count != 0) or
        ((o.extra[0] or o.extra[1]) and (a.count != 0 or b.count != 0)))
    {
        const ordering = if (a.count == 0) std.math.Order.gt else if (b.count == 0) std.math.Order.lt else std.mem.order(u8, a.key(), b.key());
        if (ordering != .eq) {
            const side = if (ordering == .lt) 1 - inner else inner;
            if (o.extra[side]) try emit(out, o, inputs, 1 - side);
            try inputs[side].advance(o);
            continue;
        }
        // Replay just the matching run on the seekable input for duplicate keys.
        const start = b.start;
        var key_buf: [line_size * 3]u8 = undefined;
        const key = key_buf[0..a.key().len];
        @memcpy(key, a.key());
        while (true) {
            while (b.count != 0 and std.mem.eql(u8, key, b.key())) {
                try emit(out, o, inputs, null);
                try b.advance(o);
            }
            try a.advance(o);
            // seek1/seek2 advance the outer file past keys below
            // the run being replayed, including a split-off blank line
            // after a record exactly fills the input buffer.
            while (a.count != 0 and std.mem.lessThan(u8, a.key(), key)) try a.advance(o);
            if (a.count == 0 or !std.mem.eql(u8, key, a.key())) break;
            try reposition(&b.reader, start);
            try b.advance(o);
        }
    }
}

pub fn run(io: Io, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    const options = Options.parse(&args) catch |err| {
        switch (err) {
            error.InvalidFields => std.debug.print("join: invalid -o list\n", .{}),
            error.FieldTooBig => std.debug.print("join: field number too big in -o\n", .{}),
            error.Incomplete => {},
            else => std.debug.print("join: usage: join [-1 x -2 y] [-o list] file1 file2\n", .{}),
        }
        return 1;
    };
    var buffers: [2][line_size]u8 = undefined;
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
        // join.c chooses the second file if ftell succeeds, then
        // falls back to the first. Devices can also be seekable.
        const seekable = if (@import("builtin").os.tag == .windows)
            if (file.stat(io)) |s| s.kind == .file or s.kind == .directory else |_| false
        else if (io.vtable.fileSeekBy(io.userdata, file, 0)) |_| true else |_| false;
        if (seekable) inner = i;
        inputs[i] = Input.init(io, file, &buffers[i], options.key[i], seekable);
    }
    if (inner == null) {
        std.debug.print("join: neither file is randomly accessible\n", .{});
        return 1;
    }
    if (opened[0] == null and opened[1] == null) {
        var source = inputs[0].reader;
        try joinShared(&inputs, &source, &options, out);
    } else try join(&inputs, inner.?, &options, out);
    if (inputs[0].truncated or inputs[1].truncated) {
        std.debug.print("join: some input line was truncated\n", .{});
        return 1;
    }
    return 0;
}

test "join replays duplicate keys relative to the inherited stream offset" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try tmp.dir.createFile(io, "one", .{ .read = true });
    defer first.close(io);
    const second = try tmp.dir.createFile(io, "two", .{ .read = true });
    defer second.close(io);
    try first.writeStreamingAll(io, "B one\nB two\n");
    try second.writeStreamingAll(io, "B skip\nB x\nB y\nC z\n");
    try io.vtable.fileSeekTo(io.userdata, first, 0);
    try io.vtable.fileSeekTo(io.userdata, second, "B skip\n".len);
    var buffers: [2][line_size]u8 = undefined;
    var inputs = [2]Input{
        Input.init(io, first, &buffers[0], 0, true),
        Input.init(io, second, &buffers[1], 0, true),
    };
    var result: [128]u8 = undefined;
    var out = Io.Writer.fixed(&result);
    try join(&inputs, 1, &.{}, &out);
    try std.testing.expectEqualStrings("B one x\nB one y\nB two x\nB two y\n", out.buffered());
}
