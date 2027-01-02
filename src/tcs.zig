const std = @import("std");
const Io = std.Io;
const metadata = @import("metadata.zig");
const block_size = 10000;
const utf = @import("utf.zig");
const data = @import("tcsdata.zig");
const Charset = data.Charset;
const Str = []const u8;
const Allocator = std.mem.Allocator;
const native = @import("builtin").cpu.arch.endian();

fn charset(name: Str) ?Charset {
    for (data.sets) |cs| if (std.ascii.eqlIgnoreCase(name, cs.name)) return cs;
    return null;
}

fn lookup(table: Str, index: usize) ?u21 {
    if (index >= table.len / 2) return null;
    const c = std.mem.readInt(u16, table[2 * index ..][0..2], .little);
    if (c == 65535 and table.ptr != data.tabnextstep.ptr) return null;
    return c;
}

pub fn htmlEntity(name: Str) ?u21 {
    if (name.len == 0) return null;
    if (name[0] == '#') {
        const hex = name.len >= 2 and std.ascii.toLower(name[1]) == 'x';
        return std.fmt.parseInt(u21, if (hex) name[2..] else name[1..], if (hex) 16 else 10) catch null;
    }
    for (data.entities) |entry| {
        const key = entry[0];
        if (std.mem.eql(u8, name, key[@intFromBool(key[0] == '_')..])) return entry[1];
    }
    return null;
}

fn tamil(table: []const u21, r: u21, reverse: bool) ?u21 {
    const i: usize = @intFromBool(reverse);
    for (0..table.len / 2) |j| if (table[2 * j + i] == r) return table[2 * j + 1 - i];
    return null;
}

// tcs utf.c predates the Unicode limit. Its "utf" codec accepts
// shortest-form sequences up to six bytes, whereas "utf1" uses lib9.
fn extendedUtf(s: Str, n: usize) ?u32 {
    if (s.len < n) return null;
    var value: u32 = s[0] & @as(u8, if (n == 4) 7 else 3);
    for (s[1..n]) |b| {
        if (b & 0xc0 != 0x80) return null;
        value = (value << 6) | (b & 63);
    }
    const min: u32 = switch (n) {
        4 => 0x10000,
        5 => 0x200000,
        else => 0x4000000,
    };
    return if (value >= min) value else null;
}

const Converter = struct {
    out: *Io.Writer,
    from: Charset,
    to: Charset,
    reverse: std.AutoHashMapUnmanaged(u21, usize) = .empty,
    silent: bool = false,
    clean: bool = false,
    bytes_in: usize = 0,
    bytes_out: usize = 0,
    runes: usize = 0,
    errors: usize = 0,
    shifted: bool = false,
    bom: bool = false,
    tune: struct {
        state: enum { idle, consonant, k, o, long_e, short_e, sha, sha_ra } = .idle,
        rune: u21 = 0,
    } = .{},
    multibyte: struct {
        state: enum { idle, escape, dollar, paren, pair } = .idle,
        offset: usize = 0,
        lead: u8 = 0,
        roman: bool = false,
        shifted: bool = false,
    } = .{},

    fn prepare(c: *Converter, a: Allocator) !void {
        for (0..c.to.map.len / 2) |i| if (lookup(c.to.map, i)) |r| try c.reverse.put(a, r, i);
    }
    fn bytes(c: *Converter, s: Str) !void {
        try c.out.writeAll(s);
        if (c.to.kind != .html) c.bytes_out += s.len;
    }
    fn encoded(c: *Converter, r: u21) !void {
        var buf: [4]u8 = undefined;
        const n = try std.unicode.wtf8Encode(if (r > 0x10ffff) 0xfffd else r, &buf);
        try c.bytes(buf[0..n]);
    }
    fn flushTune(c: *Converter) !void {
        if (c.tune.state != .idle and c.tune.rune != 0) try c.encoded(c.tune.rune);
        c.tune.state = .idle;
    }

    fn tuneOut(c: *Converter, r: u21) !void {
        const t = &c.tune;
        // Keep the syllable until a following vowel, virama or consonant
        // rules out a longer spelling. A mismatch starts a new syllable.
        while (true) {
            const valid = t.rune != 0 and t.rune != 0xfffd;
            switch (t.state) {
                .idle => {
                    if (tamil(&data.t3, r, false)) |base| {
                        t.rune = base;
                        t.state = .consonant;
                    } else if (r == 0x0b92) {
                        t.rune = 0xe20a;
                        t.state = .o;
                    } else try c.encoded(tamil(&data.t1, r, false) orelse r);
                    return;
                },
                .consonant => {
                    if (std.mem.findScalar(u21, &data.t2, r)) |i| {
                        if (valid) t.rune = t.rune - 1 + @as(u21, @intCast(i));
                        if (r == 0x0bc6) {
                            t.state = .short_e;
                        } else if (r == 0x0bc7) {
                            t.state = .long_e;
                        } else if (t.rune == 0xe210) {
                            t.state = .k;
                        } else if (t.rune == 0xe340) {
                            t.state = .sha;
                        } else try c.flushTune();
                        return;
                    }
                    if (valid and (r == 0xb2 or r == 0xb3 or r == 0x2074)) {
                        if (!c.silent) std.debug.print("tcs: character <U+{X:0>4}, U+{X:0>4}> not in output cs\n", .{ t.rune, r });
                        c.errors += 1;
                        // Suppress a following vowel sign with its base.
                        t.rune = if (c.clean) 0 else 0xfffd;
                        return;
                    }
                },
                .k => if (r == 0x0bb7) {
                    t.rune = 0xe381;
                    t.state = .consonant;
                    return;
                },
                .o => if (r == 0x0bd7) {
                    t.rune = 0xe20c;
                    return c.flushTune();
                },
                .short_e, .long_e => if (r == 0x0bbe or (t.state == .short_e and r == 0x0bd7)) {
                    if (valid) t.rune += if (r == 0x0bbe) @as(u21, 3) else 5;
                    return c.flushTune();
                },
                .sha => if (r == 0x0bb0) {
                    t.state = .sha_ra;
                    return;
                },
                .sha_ra => {
                    if (r == 0x0bc0) {
                        t.rune = 0xe38d;
                        return c.flushTune();
                    }
                    // The ra can still take another vowel sign.
                    try c.flushTune();
                    t.rune = 0xe2c1;
                    t.state = .consonant;
                    continue;
                },
            }
            try c.flushTune();
        }
    }

    fn tuneInput(c: *Converter, reader: *Io.Reader) !void {
        var buf: [block_size]u21 = undefined;
        var n: usize = 0;
        while (try utf.read(reader)) |decoded| {
            c.bytes_in += decoded.width;
            // A combined character expands to at most four runes.
            if (n >= block_size - 3) {
                try c.writeBom();
                for (buf[0..n]) |r| try c.emit(r);
                n = 0;
            }
            const r = decoded.value;
            if (r >= 0xe210 and r <= 0xe38c and r % 16 < data.t2.len) {
                if (r >= 0xe380) {
                    buf[n..][0..3].* = .{ 0x0b95, 0x0bcd, 0x0bb7 };
                    n += 3;
                } else {
                    buf[n] = tamil(&data.t3, r - r % 16 + 1, true) orelse 0xfffd;
                    n += 1;
                }
                if (r % 16 == 1) continue;
                buf[n] = data.t2[r % 16];
            } else if (r == 0xe38d) {
                buf[n..][0..4].* = .{ 0x0bb6, 0x0bcd, 0x0bb0, 0x0bc0 };
                n += 4;
                continue;
            } else if (r >= 0xe3d0 and r <= 0xe3d7 and r != 0xe3d3) {
                const alt = [_]u21{ 0xba3, 0xbb1, 0xba9, 0, 0xba3, 0xbb2, 0xbb3, 0xba9 };
                buf[n] = alt[r - 0xe3d0];
                n += 1;
                buf[n] = if (r < 0xe3d3) 0xbbe else 0xbc8;
            } else if (tamil(&data.t1, r, true)) |v| {
                buf[n] = v;
            } else if (r >= 0xe200 and r <= 0xe3ff) {
                if (!c.silent) std.debug.print("tcs: rune 0x{x} not in output cs\n", .{r});
                c.errors += 1;
                if (c.clean) continue;
                buf[n] = 0xfffd;
            } else buf[n] = r;
            n += 1;
        }
        try c.writeBom();
        for (buf[0..n]) |r| try c.emit(r);
        try c.flushTune();
    }
    fn emit(c: *Converter, value: u32) !void {
        if (c.to.kind != .html) c.runes += 1;
        if (c.to.kind == .utf and value > utf.max) {
            const n: usize = if (value < 0x200000) 4 else if (value < 0x4000000) 5 else 6;
            var buf: [6]u8 = undefined;
            var v = value;
            var i = n;
            while (i > 1) {
                i -= 1;
                buf[i] = 0x80 | @as(u8, @intCast(v & 63));
                v >>= 6;
            }
            buf[0] = @as(u8, if (n == 4) 0xf0 else if (n == 5) 0xf8 else 0xfc) | @as(u8, @intCast(v));
            return c.bytes(buf[0..n]);
        }
        const r: u21 = if (value > utf.max) 0xfffd else @intCast(value);
        switch (c.to.kind) {
            .utf, .utf1 => return c.encoded(r),
            .tune => return c.tuneOut(r),
            .html => {
                if (r < 128) return c.encoded(r);
                var buf: [40]u8 = undefined;
                for (data.entities) |entry| {
                    if (r == entry[1] and entry[0][0] != '_') return c.bytes(try std.fmt.bufPrint(&buf, "&{s};", .{entry[0]}));
                }
                return c.bytes(try std.fmt.bufPrint(&buf, "&#{d};", .{value}));
            },
            .unicode, .be, .le => {
                var buf: [2]u8 = undefined;
                const order = if (c.to.kind == .unicode) native else if (c.to.kind == .be) std.builtin.Endian.big else .little;
                std.mem.writeInt(u16, &buf, @truncate(value), order);
                return c.bytes(&buf);
            },
            else => {},
        }
        if (c.to.kind != .table and r < 128) {
            if (c.shifted) {
                try c.bytes("\x1b(B");
                c.shifted = false;
            }
            return c.encoded(r);
        }
        const n = c.reverse.get(r) orelse {
            if (!c.silent) std.debug.print("tcs: rune 0x{x} not in output cs\n", .{r});
            c.errors += 1;
            if (!c.clean) try c.bytes(if (c.to.kind == .table) "\xfd" else "?");
            return;
        };
        const row = n / 100;
        const cell = n % 100;
        switch (c.to.kind) {
            .table => try c.bytes(&.{@intCast(n)}),
            .big5 => try c.bytes(&.{ @intCast(161 + n / 157), @intCast(if (n % 157 < 63) 64 + n % 157 else 98 + n % 157) }),
            .kr => try c.bytes(&.{ @intCast(161 + n / 94), @intCast(161 + n % 94) }),
            .gb, .ujis => try c.bytes(&.{ @intCast(160 + row), @intCast(160 + cell) }),
            .iso => {
                if (!c.shifted) try c.bytes("\x1b$B");
                c.shifted = true;
                try c.bytes(&.{ @intCast(32 + row), @intCast(32 + cell) });
            },
            .sjis => {
                const lead = (row - 1) / 2 + 129;
                const tail = if (row % 2 == 0) cell + 158 else if (cell >= 64) cell + 64 else cell + 63;
                try c.bytes(&.{ @intCast(if (lead >= 160) lead + 64 else lead), @intCast(tail) });
            },
            else => unreachable,
        }
    }

    fn pairIn(c: *Converter, b: ?u8, offset: usize, path: Str) ?u21 {
        const m = &c.multibyte;
        const kind = c.from.kind;
        if (m.state == .idle) {
            const first = b orelse return null;
            if (kind == .kr) {
                if (first < 128) return if (first == '\\') 0x20a9 else first;
            } else if (first < 0xa1) {
                return if (kind == .big5 and first == 26) '\n' else first;
            }
            m.lead = first;
            m.state = .pair;
            return null;
        }
        m.state = .idle;
        const high = m.lead;
        const low: i32 = if (b) |v| v else -1;
        switch (kind) {
            .big5 => {
                // conv_big5.c checks the glyph before checking the font.
                // A dangling lead has a synthetic -1 glyph.
                const col: ?usize = switch (low) {
                    0x40...0x7e => @intCast(low - 0x40),
                    0xa1...0xfe => @intCast(low - 0xa1 + 63),
                    else => null,
                };
                if (col == null) {
                    if (!c.silent) std.debug.print("tcs: bad big5 glyph (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ high, low, offset, utf.fmtString(path) });
                } else if (high > 0xfe) {
                    if (!c.silent) std.debug.print("tcs: bad big5 font {d} (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ high - 0xa1, high, low, offset, utf.fmtString(path) });
                } else {
                    const index = @as(usize, high - 0xa1) * 157 + col.?;
                    if (lookup(c.from.map, index)) |r| return r;
                    if (!c.silent) std.debug.print("tcs: unknown big5 {d} (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ index, high, low, offset, utf.fmtString(path) });
                }
            },
            .gb => {
                if (low < 0xa1) {
                    if (!c.silent) std.debug.print("tcs: bad gb glyph {d} (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ low - 0xa0, high, low, offset, utf.fmtString(path) });
                } else {
                    const index = @as(usize, high - 0xa0) * 100 + @as(usize, @intCast(low - 0xa0));
                    if (lookup(c.from.map, index)) |r| return r;
                    if (!c.silent) std.debug.print("tcs: unknown gb {d} (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ index, high, low, offset, utf.fmtString(path) });
                }
            },
            .kr => {
                // KSC uses the first cell in the row on a truncated pair.
                // This warning alone does not increment the error count.
                if (b == null and !c.silent) std.debug.print("tcs: unexpected EOF in {f}\n", .{utf.fmtString(path)});
                const trail = b orelse 0xa1;
                const index = (@as(i32, high & 0x7f) - 33) * 94 + (trail & 0x7f) - 33;
                if (index >= 0) {
                    if (lookup(c.from.map, @intCast(index))) |r| return r;
                }
                if (!c.silent) std.debug.print("tcs: unknown ksc5601 {d} (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ index, high, trail, offset, utf.fmtString(path) });
            },
            else => unreachable,
        }
        c.errors += 1;
        return if (c.clean) null else 0xfffd;
    }

    fn usesMultibyte(c: *const Converter) bool {
        return switch (c.from.kind) {
            .jis, .sjis, .iso, .ujis, .big5, .gb, .kr => true,
            else => false,
        };
    }

    fn multibyteBlock(c: *Converter, input: Str, path: Str, eof: bool) !usize {
        // East Asian readers track file-local offsets without updating
        // the verbose byte total. JIS shifts also persist across files.
        const kind = c.from.kind;
        const j = &c.multibyte;
        var runes: [block_size]u21 = undefined;
        var count: usize = 0;
        for (0..input.len + @as(usize, @intFromBool(eof))) |i| {
            if (count >= block_size - 3 or (i == input.len and count > 0)) {
                try c.writeBom();
                for (runes[0..count]) |r| try c.emit(r);
                count = 0;
            }
            const offset = j.offset + i;
            const at_end = i == input.len;
            if (kind == .big5 or kind == .gb or kind == .kr) {
                runes[count] = c.pairIn(if (at_end) null else input[i], offset, path) orelse continue;
                count += 1;
                continue;
            }
            var b: u8 = if (at_end) 0 else input[i];
            // A failed escape or invalid pair can leave the current
            // byte for the idle state to process again.
            while (true) {
                switch (j.state) {
                    .escape, .dollar, .paren => {
                        const saved = j.state;
                        j.state = .idle;
                        if (saved == .escape and (b == '$' or b == '(')) {
                            j.state = if (b == '$') .dollar else .paren;
                            break;
                        }
                        if (saved == .dollar and (b == '@' or b == 'B')) {
                            j.shifted = true;
                            break;
                        }
                        if (saved == .paren and (b == 'B' or b == 'J' or b == 'H')) {
                            j.roman = b == 'J';
                            j.shifted = false;
                            break;
                        }
                        runes[count] = 27;
                        count += 1;
                        if (saved != .escape) {
                            runes[count] = if (saved == .dollar) '$' else '(';
                            count += 1;
                        }
                        continue;
                    },
                    .idle => {
                        if (at_end) break;
                        if (kind != .ujis and b == 27) {
                            j.state = .escape;
                            break;
                        }
                        if (!j.shifted and b < 128) {
                            runes[count] = if (j.roman and b == '\\') 0xa5 else if (j.roman and b == '~') 0xaf else b;
                        } else if (kind == .jis and b < 0x21) {
                            if (!c.silent) std.debug.print("tcs: non-JIS character {x:0>2} in {f} near byte {d}\n", .{ b, utf.fmtString(path), offset });
                            runes[count] = b;
                        } else if (kind == .ujis and (b == 0x8e or b == 0x8f)) {
                            if (!c.silent) std.debug.print("tcs: unknown codeset {d} near byte {d} in {f}\n", .{ b - 0x8c, offset, utf.fmtString(path) });
                            c.errors += 1;
                            if (c.clean) break;
                            runes[count] = 0xfffd;
                        } else {
                            j.lead = b;
                            j.state = .pair;
                            break;
                        }
                    },
                    .pair => {
                        j.state = .idle;
                        const high = j.lead;
                        if (at_end) {
                            if (!c.silent) std.debug.print("tcs: unexpected EOF in {f}\n", .{utf.fmtString(path)});
                            b = 0x21 | (high & 0x80);
                        }
                        if (kind == .iso and (high ^ b) & 0x80 != 0) {
                            runes[count] = high;
                            count += 1;
                            continue;
                        }
                        const shift = (kind == .jis or kind == .sjis) and
                            ((high >= 0x81 and high <= 0x9f) or (high >= 0xe0 and high <= 0xef)) and
                            b >= 0x40 and b != 0x7f and b <= 0xfc;
                        if (kind == .sjis and !shift) {
                            if (!c.silent) std.debug.print("tcs: illegal byte pair (0x{x},0x{x}) near byte {d} in {f}\n", .{ high, b, offset, utf.fmtString(path) });
                            c.errors += 1;
                            if (!c.clean) {
                                runes[count] = 0xfffd;
                                count += 1;
                            }
                            if (at_end) {
                                // ms reconsiders even the synthetic trail byte.
                                j.lead = b;
                                j.state = .pair;
                                break;
                            }
                            continue;
                        }
                        const index: i32 = if (shift) blk: {
                            const row = (@as(i32, high) - @as(i32, if (high >= 0xe0) 193 else 129)) * 2 + 1 + @as(i32, @intFromBool(b >= 159));
                            const col = if (b >= 159) b - 158 else if (b >= 128) b - 64 else b - 63;
                            break :blk row * 100 + col;
                        } else @as(i32, high & 127) * 100 + (b & 127) - 3232;
                        const mapped = if (index < 0) null else lookup(c.from.map, @intCast(index));
                        runes[count] = mapped orelse blk: {
                            if (!c.silent) std.debug.print("tcs: unknown kuten208 {d} (from 0x{x},0x{x}) near byte {d} in {f}\n", .{ index, high, b, offset, utf.fmtString(path) });
                            c.errors += 1;
                            if (c.clean) break;
                            break :blk 0xfffd;
                        };
                    },
                }
                count += 1;
                break;
            }
        }
        j.offset = if (eof) 0 else j.offset + input.len;
        if (count > 0) try c.writeBom();
        for (runes[0..count]) |r| try c.emit(r);
        return input.len;
    }

    fn usesBlocks(c: *const Converter) bool {
        return c.usesMultibyte() or c.from.kind == .table or c.from.kind == .utf or c.from.kind == .utf1;
    }
    fn writeBom(c: *Converter) !void {
        if (c.to.kind == .unicode and !c.bom) {
            try c.bytes(if (native == .little) "\xff\xfe" else "\xfe\xff");
            c.bom = true;
        }
    }

    // Each input block is decoded before the output converter is called.
    // This also orders input diagnostics before output diagnostics.
    fn block(c: *Converter, input: Str, path: Str, eof: bool) !usize {
        if (c.usesMultibyte()) return c.multibyteBlock(input, path, eof);
        var runes: [block_size]u32 = undefined;
        var count: usize = 0;
        var pos: usize = 0;
        while (pos < input.len) {
            const s = input[pos..];
            const b = s[0];
            var width: usize = 1;
            const value: ?u32 = blk: {
                if (c.from.kind == .table) {
                    const mapped = lookup(c.from.map, b) orelse break :blk null;
                    break :blk mapped;
                }
                if (s.len < utf.required(b) and (!eof or c.from.kind == .utf1)) break;
                if (b >= 0xf4 and c.from.kind == .utf) {
                    const n: usize = if (b < 0xf8) 4 else if (b < 0xfc) 5 else 6;
                    const v = extendedUtf(s, n) orelse break :blk null;
                    width = n;
                    break :blk v;
                }
                const rune = utf.decode(s).?;
                width = rune.width;
                if (width == 1 and b >= 128) break :blk null;
                break :blk rune.value;
            };
            if (value == null) {
                if (!c.silent) {
                    if (c.from.kind == .table)
                        std.debug.print("tcs: bad char 0x{x} near byte {d} in {f}\n", .{ b, c.bytes_in + pos, utf.fmtString(path) })
                    else
                        std.debug.print("tcs: bad UTF sequence near byte {d} in input\n", .{c.bytes_in + pos});
                }
                if (!c.clean or c.from.kind == .table) c.errors += 1;
            }
            pos += width;
            if (value == null and c.clean) continue;
            runes[count] = value orelse 0xfffd;
            count += 1;
        }
        c.bytes_in += pos;
        try c.writeBom();
        for (runes[0..count]) |r| try c.emit(r);
        return pos;
    }

    fn convert(c: *Converter, bytes_in: Str, path: Str) !void {
        if (c.from.kind == .tune) {
            var reader = Io.Reader.fixed(bytes_in);
            return c.tuneInput(&reader);
        }
        var s = bytes_in;
        if (c.usesBlocks()) {
            while (true) {
                const n = @min(s.len, block_size);
                const consumed = try c.block(s[0..n], path, n == s.len);
                if (n == s.len) break;
                s = s[consumed..];
            }
            return c.flushTune();
        }
        var endian = if (c.from.kind == .unicode) native else if (c.from.kind == .be) std.builtin.Endian.big else .little;
        if (c.from.kind == .unicode) {
            if (s.len < 2) return;
            if (std.mem.startsWith(u8, s, "\xfe\xff")) {
                endian = .big;
                s = s[2..];
            } else if (std.mem.startsWith(u8, s, "\xff\xfe")) {
                endian = .little;
                s = s[2..];
            }
        }
        if (c.from.kind != .unicode or s.len != 0) try c.writeBom();
        while (s.len != 0) {
            const b = s[0];
            var n: usize = 1;
            const r: ?u21 = switch (c.from.kind) {
                .unicode, .be, .le => blk: {
                    if (s.len < 2) break :blk null;
                    n = 2;
                    break :blk std.mem.readInt(u16, s[0..2], endian);
                },
                .html => blk: {
                    if (b == '&') {
                        if (std.mem.findScalar(u8, s[1..@min(s.len, 40)], ';')) |end| {
                            if (htmlEntity(s[1 .. 1 + end])) |v| {
                                n = end + 2;
                                break :blk v;
                            }
                        }
                    }
                    if (s.len < utf.required(b)) break;
                    const v = utf.decode(s).?;
                    n = v.width;
                    break :blk v.value;
                },
                else => unreachable,
            };
            if (r) |v| {
                try c.emit(v);
            } else {
                if (!c.silent) std.debug.print("tcs: odd byte count in {s}\n", .{path});
                c.errors += 1;
                if (!c.clean) try c.emit(0xfffd);
            }
            s = s[n..];
        }
        if (c.from.kind != .html) c.bytes_in += bytes_in.len - s.len;
        try c.flushTune();
    }
};

fn listCharsets(verbose: bool) void {
    std.debug.print("{s}", .{if (verbose) "character sets:\n" else "cs:"});
    for (data.sets) |cs| {
        std.debug.print("{c}{s}{s}", .{ if (verbose) @as(u8, '\t') else @as(u8, ' '), cs.name, if (cs.kind == .jis) "(from)" else "" });
        if (verbose) std.debug.print("\t{s}\n", .{cs.description});
    }
    if (!verbose) std.debug.print("\n", .{});
}

fn usage() u8 {
    std.debug.print("Usage: tcs [-slv] [-f cs] [-t cs] [file ...]\n", .{});
    listCharsets(true);
    return 1;
}

fn unknown(name: Str) u8 {
    std.debug.print("tcs: charset `{f}' unknown\n", .{utf.fmtString(name)});
    return 1;
}

pub fn run(io: Io, alloc: Allocator, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var silent = false;
    var clean = false;
    var verbose = false;
    var args = argv;
    var list = false;
    var from: Str = "utf";
    var to: Str = "utf";
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |flag, i| switch (flag) {
            's' => silent = true,
            'c' => clean = true,
            'v' => verbose = true,
            'l' => list = true,
            'f', 't' => {
                const name = if (i < arg.len) arg[i..] else blk: {
                    if (args.len == 0) return usage();
                    const n = args[0];
                    args = args[1..];
                    break :blk n;
                };
                if (flag == 'f') from = name else to = name;
                break;
            },
            else => return usage(),
        };
    }
    if (list) {
        listCharsets(verbose);
        return 0;
    }
    var c = Converter{
        .out = out,
        .from = charset(from) orelse return unknown(from),
        .to = charset(to) orelse return unknown(to),
        .clean = clean,
        .silent = silent and !verbose,
    };
    if (c.to.kind == .jis) return unknown(to);
    defer c.reverse.deinit(alloc);
    try c.prepare(alloc);
    var buf: [block_size]u8 = undefined;
    for (0..@max(1, args.len)) |i| {
        const path: Str = if (args.len == 0) "stdin" else args[i];
        const file = if (args.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            std.debug.print("tcs: {f}: {s}\n", .{ utf.fmtString(path), metadata.errorText(metadata.pathError(io, path, err)) });
            return 1;
        };
        defer if (args.len != 0) file.close(io);
        if (c.usesBlocks()) {
            var held: usize = 0;
            while (true) {
                const n = file.readStreaming(io, &.{buf[held..]}) catch |err| blk: {
                    if (err == error.EndOfStream) break :blk 0;
                    if (c.from.kind == .table) {
                        std.debug.print("tcs: input read: {s}\n", .{metadata.errorText(err)});
                        return 1;
                    }
                    break;
                };
                const total = held + n;
                const consumed = try c.block(buf[0..total], path, n == 0);
                try out.flush();
                if (n == 0) break;
                held = total - consumed;
                @memmove(buf[0..held], buf[consumed..total]);
            }
            try c.writeBom();
            try c.flushTune();
        } else {
            var reader = file.readerStreaming(io, &buf);
            if (c.from.kind == .tune) {
                c.tuneInput(&reader.interface) catch |err| {
                    if (err == error.ReadFailed) continue;
                    return err;
                };
                continue;
            }
            const bytes = reader.interface.allocRemaining(alloc, .unlimited) catch |err| {
                if (err == error.ReadFailed) continue;
                return err;
            };
            defer alloc.free(bytes);
            try c.convert(bytes, path);
        }
    }
    if (verbose) std.debug.print("tcs: {d} input bytes, {d} runes, {d} output bytes ({d} errors)\n", .{ c.bytes_in, c.runes, c.bytes_out, c.errors });
    return @intFromBool(c.errors != 0 and !c.silent);
}

test "tcs converts legacy code pages, Japanese and HTML entities" {
    const cases = [_]struct { Str, Str, Str, Str }{
        .{ "windows-1252", "utf", "\x80\xe9", "€é" },
        .{ "utf", "ms-kanji", "こんにちは", "\x82\xb1\x82\xf1\x82\xc9\x82\xbf\x82\xcd" },
        .{ "html", "utf", "&amp; &#x41; &eacute;", "& A é" },
        .{ "utf", "unicode-be", "日", "\x65\xe5" },
        .{ "utf", "big5", "中", "\xa4\xa4" },
        .{ "utf", "utf", "\xf8\x88\x80\x80\x80", "\xf8\x88\x80\x80\x80" },
        .{ "utf", "utf1", "\xfc\x84\x80\x80\x80\x80", "�" },
        .{ "utf", "tune", "க்ஷொ ஶ்ரீ ஔ", "\u{e38a} \u{e38d} \u{e20c}" },
        .{ "tune", "utf", "\u{e38a} \u{e38d} \u{e20c}", "க்ஷொ ஶ்ரீ ஔ" },
        .{ "unicode", "unicode", "\xfe\xff", "" },
        .{ "utf1", "utf", "A\xe2\x82", "A" },
    };
    for (cases) |case| {
        var buf: [128]u8 = undefined;
        var w = Io.Writer.fixed(&buf);
        var c = Converter{ .out = &w, .from = charset(case[0]).?, .to = charset(case[1]).? };
        defer c.reverse.deinit(std.testing.allocator);
        try c.prepare(std.testing.allocator);
        try c.convert(case[2], "stdin");
        try std.testing.expectEqualStrings(case[3], w.buffered());
    }
}

/// Decode a named charset from a MIME part inside the message arena.
pub fn toUtf(a: Allocator, name: Str, data_in: Str) !Str {
    const cs = charset(name) orelse return data_in;
    var out = Io.Writer.Allocating.init(a);
    // MIME consumers expect lib9 UTF, even for extended FSS-UTF input.
    var c = Converter{ .out = &out.writer, .from = cs, .to = charset("utf1").?, .silent = true };
    defer c.reverse.deinit(a);
    try c.prepare(a);
    try c.convert(data_in, "");
    return out.written();
}

test "tcs retains split UTF and handles unmappable supplementary runes" {
    var buf: [16]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var c = Converter{ .out = &w, .from = charset("utf").?, .to = charset("ascii").?, .silent = true };
    defer c.reverse.deinit(std.testing.allocator);
    try c.prepare(std.testing.allocator);
    try std.testing.expectEqual(1, try c.block("A\xf0\x9f", "stdin", false));
    try std.testing.expectEqual(6, try c.block("🐈B\xe2", "stdin", true));
    try std.testing.expectEqualStrings("A\xfdB\xfd", w.buffered());
    try std.testing.expectEqual(7, c.bytes_in);
    try std.testing.expectEqual(4, c.runes);
    try std.testing.expectEqual(3, c.errors);
}

test "tcs safely rejects out-of-table GB and KSC input pairs" {
    for ([_]struct { Str, Str }{ .{ "gb2312", "\xff\xff" }, .{ "euc-k", "\x80\x00" } }) |case| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const output = try toUtf(arena.allocator(), case[0], case[1]);
        try std.testing.expectEqualStrings("�", output);
    }
}
