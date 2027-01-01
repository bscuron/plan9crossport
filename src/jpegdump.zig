// src/cmd/jpg/jpegdump.c inspects marker payloads without decoding pixels.
const std = @import("std");
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;

const frames = [_][]const u8{
    "Baseline sequential DCT - Huffman coding",
    "Extended sequential DCT - Huffman coding",
    "Progressive DCT - Huffman coding",
    "Lossless - Huffman coding",
    "4 is otherwise used",
    "Sequential DCT - differential Huffman coding",
    "Progressive DCT - differential Huffman coding",
    "Lossless - differential Huffman coding",
    "8 is reserved",
    "Extended Sequential DCT - arithmetic coding",
    "Progressive DCT - arithmetic coding",
    "Lossless - arithmetic coding",
    "c is otherwise used",
    "Sequential DCT - differential arithmetic coding",
    "Progressive DCT - differential arithmetic coding",
    "Lossless - differential arithmetic coding",
};

fn frame(in: *Reader, out: *Writer, index: u8) !void {
    const precision = try in.takeByte();
    const h = try in.takeInt(u16, .big);
    const w = try in.takeInt(u16, .big);
    const count = try in.takeByte();
    try out.print("SOF{d}:\t{s}\n\t{d} wide, {d} high, {d} deep, {d} components\n", .{ index, frames[index], w, h, precision, count });
    for (0..count) |_| {
        const id = try in.takeByte();
        const sample = try in.takeByte();
        const table = try in.takeByte();
        try out.print("\tcomponent {d}: {d} hsample, {d} vsample, quantization table {d}\n", .{ id, sample >> 4, sample & 15, table });
    }
}

fn app(in: *Reader, out: *Writer, bytes: usize) !void {
    // C flushes six-character chunks on the seventh printable byte.
    // A delimiter and the end of the marker handle spacing differently.
    var buf: [6]u8 = undefined;
    var used: usize = 0;
    var continued = false;
    var first = true;
    for (0..bytes) |_| {
        const ch = try in.takeByte();
        if (!std.ascii.isPrint(ch)) {
            if (continued or used == buf.len) try out.writeAll(buf[0..used]);
            used = 0;
            continued = false;
            continue;
        }
        if (used == buf.len) {
            if (!first and !continued) try out.writeByte(' ');
            try out.writeAll(&buf);
            used = 0;
            continued = true;
            first = false;
        }
        buf[used] = ch;
        used += 1;
    }
    if (continued or used == buf.len) {
        if (!first and !continued) try out.writeByte(' ');
        try out.writeAll(buf[0..used]);
    }
}

fn tables(in: *Reader, out: *Writer, bytes: usize, quant: bool, verbose: bool) !void {
    var left = bytes;
    while (left > 0) {
        const header = try in.takeByte();
        const kind = header >> 4;
        if (quant) {
            try out.print("DQT:\tp = {d}, table = {d}\n", .{ kind, header & 15 });
            var q: [64]u16 = undefined;
            for (&q) |*v| v.* = if (kind == 0) try in.takeByte() else try in.takeInt(u16, .big);
            if (verbose) for (q, 0..) |v, i| try out.print("\t%q[{d:0>2}] = {d}\n", .{ i, v });
            // get1dqt returns these counts in reverse precision order.
            left -|= if (kind == 0) @as(usize, 129) else 65;
        } else {
            try out.print("DHT:\tclass = {d}, table = {d}\n", .{ kind, header & 15 });
            var counts: [16]u8 = undefined;
            try in.readSliceAll(&counts);
            var values: [16][255]u8 = undefined;
            left -|= 17;
            for (counts, &values) |n, *row| {
                try in.readSliceAll(row[0..n]);
                left -|= n;
            }
            if (verbose) {
                for (counts, 1..) |n, i| try out.print("\t%l[{d:0>2}] = {d}\n", .{ i, n });
                for (counts, &values, 1..) |n, *row, i| {
                    for (row[0..n], 1..) |v, j| try out.print("\t%v[{d:0>2},{d:0>2}] = {d}\n", .{ i, j, v });
                }
            }
        }
    }
}

fn marker(in: *Reader) !u8 {
    while (true) {
        const byte = try in.takeByte();
        if (byte != 0xff) return byte;
    }
}

fn scan(in: *Reader, out: *Writer) !u8 {
    const count = try in.takeByte();
    try out.print("SOS:\t{d} components\n", .{count});
    for (0..count) |_| {
        const id = try in.takeByte();
        const table = try in.takeByte();
        try out.print("\tcomponent {d}: {d} DC, {d} AC\n", .{ id, table >> 4, table & 15 });
    }
    try out.print("\tstart spectral {d}\n", .{try in.takeByte()});
    try out.print("\tend spectral {d}\n", .{try in.takeByte()});
    const approx = try in.takeByte();
    try out.print("\tah = {d}, al = {d}\n", .{ approx >> 4, approx & 15 });
    var length: u64 = 0;
    var stuffed: u64 = 0;
    while (true) {
        while (try in.takeByte() != 0xff) length += 1;
        const code = try marker(in);
        if (code == 0) {
            stuffed += 1;
            continue;
        }
        try out.print("sequence length {d} with {d} stuffs\n", .{ length, stuffed });
        if (code < 0xd0 or code > 0xd7) return code;
        try out.print("restart {d}\n", .{code - 0xd0});
        length = 0;
        stuffed = 0;
    }
}

fn dump(in: *Reader, out: *Writer, verbose: bool) !u8 {
    var pending: ?u8 = null;
    while (true) {
        const code = pending orelse blk: {
            const byte = try in.takeByte();
            if (byte != 0xff) {
                try out.flush();
                std.debug.print("expected marker, got {x:>2}\n", .{byte});
                return 1;
            }
            break :blk try marker(in);
        };
        pending = null;
        if (code == 0xd8) {
            try out.writeAll("SOI\n");
            continue;
        }
        if (code == 0xd9) {
            try out.writeAll("EOI\n");
            _ = in.peekByte() catch return 0;
            continue;
        }
        const len = try in.takeInt(u16, .big);
        const bytes = len -| 2;
        switch (code) {
            0xc0...0xc3, 0xc5...0xcb, 0xcd...0xcf => try frame(in, out, code - 0xc0),
            0xc4, 0xdb => try tables(in, out, bytes, code == 0xdb, verbose),
            0xda => pending = try scan(in, out),
            0xe0...0xef => {
                try out.print("APP{d} len={d}\n", .{ code - 0xe0, len });
                try app(in, out, bytes);
            },
            0xfe => {
                try out.print("COM len={d} '", .{len});
                for (0..bytes) |_| try out.writeByte(try in.takeByte());
                try out.writeAll("'\n");
            },
            else => {
                try out.print("{x:0>2} len={d}\n", .{ code, len });
                try in.discardAll(bytes);
            },
        }
    }
}

pub fn run(io: Io, args: []const [:0]const u8, out: *Writer) !u8 {
    var verbose = false;
    for (args) |arg| {
        if (arg.len != 0 and arg[0] == '-') {
            if (arg[1] == 't') verbose = true else std.debug.print("bad option '{c}'\n", .{arg[1]});
            continue;
        }
        const file = Io.Dir.cwd().openFile(io, arg, .{}) catch {
            std.debug.print("can't open {s}\n\n", .{arg});
            return 1;
        };
        defer file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        return dump(&reader.interface, out, verbose) catch |err| switch (err) {
            error.EndOfStream, error.ReadFailed => {
                try out.flush();
                std.debug.print("unexpected EOF\n", .{});
                return 1;
            },
            else => return err,
        };
    }
    std.debug.print("usage: jpegdump [-t] file\n", .{});
    return 1;
}

test "jpegdump counts entropy bytes separately from stuffing and restart markers" {
    var r = Reader.fixed("\xff\xd8\xff\xda\x00\x06\x00\x00\x3f\x00abc\xff\x00\xff\xd4d\xff\xd9\xff\xd8\xff\xd9");
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    try std.testing.expectEqual(0, try dump(&r, &w, false));
    try std.testing.expectEqualStrings("SOI\nSOS:\t0 components\n\tstart spectral 0\n\tend spectral 63\n\tah = 0, al = 0\nsequence length 3 with 1 stuffs\nrestart 4\nsequence length 1 with 0 stuffs\nEOI\nSOI\nEOI\n", w.buffered());
}
