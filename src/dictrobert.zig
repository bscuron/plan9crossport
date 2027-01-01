// Robert Électronique, from plan9port src/cmd/dict/robert.c.
const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const metadata = @import("metadata.zig");
const Str = []const u8;

// robertnextoff aligns fromoff (the current address plus one), even
// for an address outside the pointer file. Negative long results fail.
pub fn pointerEnd(pos: usize) ?usize {
    const next = ((pos +% 1) & ~@as(usize, 15)) +% 16;
    return if (next > std.math.maxInt(isize)) null else next;
}

pub fn flexEnd(book: Str, pos: usize) ?usize {
    if (pos >= book.len) return null;
    const end = std.mem.findScalar(u8, book[pos + 1 ..], '$') orelse return null;
    return pos + 2 + end;
}

// Robert and Languages of the World share most of their high-byte map.
fn symbol(c: u8) u21 {
    const control = [_]u21{
        0xe800, 0x263a, 0x263b, 0x2665, 0x2666, 0x2663, 0x2660, 0x2022,
        0x25d8, 0x298,  '\n',   0x2642, 0x2640, 0x266a, 0x266b, 0x203b,
        0x21e8, 0x21e6, 0x2195, 0x203c, 0xb6,   0xa7,   0x2043, 0x21a8,
        0x2191, 0x2193, 0x2192, 0x2190, 0x2319, 0x2194, 0x25b4, 0x25be,
    };
    return switch (c) {
        0...0x1f => control[c],
        0x20...0x7f => c,
        0xb0...0xdf => 0xe800,
        0xe1 => 'ß',
        0xfb => '√',
        0xfc => 'ⁿ',
        0xfd => '²',
        0xfe => '∎',
        0xff => 0xa0,
        else => @import("dictdata.zig").world[c],
    };
}

fn script(r: u21, sup: bool) u21 {
    if (r >= 256) return r;
    if (std.mem.findScalar(u8, "0123456789+-=()", @intCast(r))) |i| {
        const base: u21 = if (sup) 0x2070 else 0x2080;
        return base + @as(u21, @intCast(i));
    }
    if (!sup) return 0;
    return switch (r) {
        'a' => 0xaa,
        'n' => 0x207f,
        'o' => 0xba,
        else => 0,
    };
}

pub fn flex(p: anytype, entry: Str, cmd: u8) !void {
    // Unlike the definition decoder, the verb decoder writes directly
    // to Bio without advancing the wrapped-column counter.
    var line: usize = 1;
    for (entry) |b| {
        if (cmd == 'r') {
            try p.out.writeByte(b);
            continue;
        }
        const r = if (b == '$') '\n' else symbol(b);
        if (r == '\n') line += 1;
        if (cmd == 'h' and line > 2) break;
        if (cmd == 'h' and line < 2) continue;
        if (b == 0xc8 or b == 0xc9 or (b >= 0xcb and b <= 0xcf) or (b >= 0xd1 and b <= 0xd4)) {
            if (p.debug_offset != null) try p.out.print("\\{x:0>2}", .{b});
        } else try utf.write(p.out, r);
    }
    try p.nl(0);
}

pub const Files = struct {
    const Part = enum { defs, etym, cits, phon };
    io: Io,
    alloc: std.mem.Allocator,
    root: Str,
    files: [4]?Io.File = @splat(null),

    pub fn deinit(f: *Files) void {
        for (f.files) |slot| if (slot) |file| file.close(f.io);
    }

    fn open(f: *Files, part: Part) !Io.File {
        const slot = &f.files[@backingInt(part)];
        if (slot.*) |file| return file;
        const name = switch (part) {
            .defs => "defs.rob",
            .etym => "etym.rob",
            .cits => "cits.rob",
            .phon => "_phon",
        };
        const path = try std.fs.path.join(f.alloc, &.{ f.root, "robert", name });
        defer f.alloc.free(path);
        const file = Io.Dir.cwd().openFile(f.io, path, .{}) catch |err| {
            std.debug.print("dict: impossible d'ouvrir {f}: {s}\n", .{ utf.fmtString(path), metadata.errorText(metadata.pathError(f.io, path, err)) });
            return error.MissingRobertFile;
        };
        slot.* = file;
        return file;
    }

    pub fn key(f: *Files, out: *Io.Writer) !void {
        const file = try f.open(.phon);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(f.io, &buf);
        while (reader.interface.takeDelimiterInclusive('\n')) |line| {
            try out.writeAll(line);
        } else |err| switch (err) {
            error.EndOfStream, error.StreamTooLong => {},
            else => return err,
        }
    }

    // Pointer records use big-endian offsets and lengths. Read only
    // the requested ranges, opening auxiliary files on first use.
    fn read(f: *Files, part: Part, fields: *const [6]u8) ![]u8 {
        const file = try f.open(part);
        const offset = std.mem.readInt(u32, fields[0..4], .big);
        const size = std.mem.readInt(u16, fields[4..6], .big);
        const data = try f.alloc.alloc(u8, size);
        errdefer f.alloc.free(data);
        if (try file.readPositionalAll(f.io, data, offset) != size) return error.EndOfStream;
        return data;
    }

    pub fn print(f: *Files, p: anytype, entry: Str, cmd: u8) !void {
        if (entry.len < 16) return;
        const def = try f.read(.defs, entry[6..12]);
        defer f.alloc.free(def);
        if (cmd == 'h') return f.render(p, def, null, true);
        const etym = try f.read(.etym, entry[0..6]);
        defer f.alloc.free(etym);
        if (cmd == 'r') {
            for (def) |b| try p.byte(b);
            return p.nl(0);
        }
        try f.render(p, def, etym, false);
    }

    fn citation(f: *Files, p: anytype, offset: u32, head: bool) anyerror!void {
        const file = try f.open(.cits);
        var buf: [8192]u8 = undefined;
        const n = try file.readPositionalAll(f.io, &buf, offset);
        const end = std.mem.findScalar(u8, buf[0..n], 0xc8) orelse n;
        try f.render(p, buf[0..end], null, head);
    }

    fn render(f: *Files, p: anytype, entry: Str, etym: ?Str, head: bool) anyerror!void {
        var baseline: ?bool = null;
        var first_line = true;
        var quoted = false;
        var text = entry;
        var buf: [32]u8 = undefined;
        while (text.len != 0) {
            const b = text[0];
            text = text[1..];
            switch (b) {
                0xd3, 0xd4 => {
                    baseline = b == 0xd3;
                    continue;
                },
                0xc8 => {
                    // Citation pointers within the definition are little endian.
                    if (text.len < 4) break;
                    const offset = std.mem.readInt(u32, text[0..4], .little);
                    text = text[4..];
                    const rest = std.mem.trimStart(u8, text, " 0123456789.");
                    if (p.debug_offset != null) {
                        try p.put(try std.fmt.bufPrint(&buf, "[{d}]", .{@as(i32, @bitCast(offset))}));
                        try p.put(text[0 .. text.len - rest.len]);
                    }
                    text = rest;
                    quoted = true;
                    try p.nl(2);
                    try f.citation(p, offset, head);
                },
                '\n' => {
                    try p.nl(0);
                    if (head) break;
                    if (first_line) if (etym) |extra| try f.render(p, extra, null, false);
                    first_line = false;
                },
                else => {
                    const r = symbol(b);
                    if (r == 0xe800) {
                        if (p.debug_offset != null) try p.put(try std.fmt.bufPrint(&buf, "\\{x:0>2}", .{b}));
                    } else {
                        if (quoted) try p.byte('\n');
                        quoted = false;
                        try p.rune(if (baseline) |sup| script(r, sup) else r);
                    }
                },
            }
            baseline = null;
        }
        try p.nl(0);
    }
};
