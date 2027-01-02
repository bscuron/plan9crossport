// Plan 9 fmt conversions over a typed argument list.
const std = @import("std");
const builtin = @import("builtin");
const utf = @import("utf.zig");
const ninep = @import("ninep.zig");
const quote = @import("quote.zig");
const floatfmt = @import("floatfmt.zig");
const Writer = std.Io.Writer;
const Str = []const u8;

pub const fmtstrtod = @import("numeric.zig").fmtstrtod;
pub const fmtcharstod = @import("charstod.zig").fmtcharstod;

pub const Arg = union(enum) {
    int: i64,
    uint: u64,
    float: f64,
    count: Count,
    message: *const ninep.Message,
    dir: *const ninep.Stat,
    point: @import("draw.zig").Point,
    rectangle: @import("draw.zig").Rectangle,
    attrs: []const @import("auth.zig").Attr,
    score: ?*const @import("venti.zig").Score,
    vtfcall: ?*const @import("venti.zig").VtFcall,
    str: ?Str,
    runes: ?[]const u32,

    fn bits(a: Arg) !u64 {
        return switch (a) {
            .int => |i| @bitCast(i),
            .uint => |u| u,
            else => error.InvalidArgument,
        };
    }
};

/// Explicit, typed destinations for lib9's %n family.
pub const Count = union(enum) {
    byte: *i8,
    short: *i16,
    int: *c_int,
    long: *c_long,
    vlong: *i64,

    fn store(self: Count, s: Spec, n: usize) !void {
        const expected: std.meta.Tag(Count) = if (s.long >= 2) .vlong else if (s.long == 1) .long else if (s.short >= 2) .byte else if (s.short == 1) .short else .int;
        if (std.meta.activeTag(self) != expected) return error.InvalidArgument;
        switch (self) {
            inline else => |ptr| ptr.* = @truncate(@as(i64, @bitCast(@as(u64, n)))),
        }
    }
};

pub fn next(args: *[]const Arg) !Arg {
    if (args.len == 0) return error.MissingArgument;
    defer args.* = args.*[1..];
    return args.*[0];
}

pub const Locale = struct {
    decimal: Str = ".",
    thousands: Str = ",",
    grouping: Str = "\x03",
};

const Grouping = struct {
    sizes: Str,
    separator: Str,
    digits: usize = 0,
    excess: usize = 0,

    // Group sizes run from right to left. The last size repeats unless
    // a zero or CHAR_MAX disables further grouping.
    fn insert(g: *Grouping, buf: []u8, pos: *usize) !void {
        if (g.sizes.len == 0) return;
        const size = g.sizes[0];
        if (size == 0 or size == 127 or size == 255) return;
        g.digits += 1;
        if (g.digits <= size) return;
        if (g.sizes.len > 1) g.sizes = g.sizes[1..];
        g.digits = 1;
        if (g.separator.len >= pos.*) return error.SeparatorTooLong;
        pos.* -= g.separator.len;
        @memcpy(buf[pos.*..][0..g.separator.len], g.separator);
        g.excess += g.separator.len - utf.utflen(g.separator);
    }
};

pub const FmtWidth: c_ulong = 1;
pub const FmtLeft = FmtWidth << 1;
pub const FmtPrec = FmtLeft << 1;
pub const FmtSharp = FmtPrec << 1;
pub const FmtSpace = FmtSharp << 1;
pub const FmtSign = FmtSpace << 1;
pub const FmtApost = FmtSign << 1;
pub const FmtZero = FmtApost << 1;
pub const FmtUnsigned = FmtZero << 1;
pub const FmtShort = FmtUnsigned << 1;
pub const FmtLong = FmtShort << 1;
pub const FmtVLong = FmtLong << 1;
pub const FmtComma = FmtVLong << 1;
pub const FmtByte = FmtComma << 1;
pub const FmtLDouble = FmtByte << 1;
pub const FmtFlag = FmtLDouble << 1;

/// Mutable state for one lib9 conversion. Handlers can consume arguments,
/// emit text and return a positive result to continue reading flags.
pub const Fmt = struct {
    pub const Handler = *const fn (*Fmt) anyerror!c_int;
    out: *Writer,
    args: *[]const Arg,
    registry: ?*const Registry,
    r: u21 = 0,
    width: usize = 0,
    prec: usize = 0,
    flags: c_ulong = 0,

    pub fn nextArg(f: *Fmt) !Arg {
        return next(f.args);
    }

    pub fn fmtrune(f: *Fmt, rune: u32) !void {
        try utf.fmtrune(f.out, rune);
    }

    pub fn fmtstrcpy(f: *Fmt, value: ?Str) !void {
        try f.spec().field.fmtstrcpy(f.out, value);
    }

    pub fn fmtrunestrcpy(f: *Fmt, value: ?[]const u32) !void {
        try f.spec().field.fmtrunestrcpy(f.out, value);
    }

    pub fn nfmt(f: *const Fmt) usize {
        return outputCount(f.out);
    }

    pub fn runes(f: *const Fmt) bool {
        return RuneWriter.fromWriter(f.out) != null;
    }

    pub fn spec(f: *const Fmt) Spec {
        return .{
            .rune = f.r,
            .verb = if (f.r < 128) @intCast(f.r) else 0,
            .field = .{
                .left = f.flags & FmtLeft != 0,
                .width = if (f.flags & FmtWidth != 0) f.width else 0,
                .precision = if (f.flags & FmtPrec != 0) f.prec else null,
            },
            .zero = f.flags & FmtZero != 0,
            .sharp = f.flags & FmtSharp != 0,
            .unsigned = f.flags & FmtUnsigned != 0,
            .comma = f.flags & FmtComma != 0,
            .apost = f.flags & FmtApost != 0,
            .sign = if (f.flags & FmtSign != 0) '+' else if (f.flags & FmtSpace != 0) ' ' else null,
            .short = if (f.flags & FmtByte != 0) 2 else @intFromBool(f.flags & FmtShort != 0),
            .long = if (f.flags & FmtVLong != 0) 2 else @intFromBool(f.flags & FmtLong != 0),
            .doquote = if (f.registry) |reg| reg.doquote else null,
        };
    }

    /// Nested fmtprint uses the same conversions and locale but fresh
    /// arguments. As in lib9 it clears the outer width, precision and flags.
    pub fn fmtprint(f: *Fmt, format: Str, args: []const Arg) anyerror!void {
        f.flags = 0;
        f.width = 0;
        f.prec = 0;
        try render(f.out, format, args, f.registry);
    }

    pub const fmtvprint = Fmt.fmtprint;

    fn parse(f: *Fmt, comptime T: type, fmt: *[]const T) !?Spec {
        while (fmt.len > 0) {
            if (T == u8 and fmt.*[0] >= 128) {
                const r = utf.decode(fmt.*).?;
                fmt.* = fmt.*[r.width..];
                f.r = r.value;
            } else {
                f.r = std.math.cast(u21, fmt.*[0]) orelse utf.Runeerror;
                fmt.* = fmt.*[1..];
            }

            // The numeric fields, dot and star are handled before fmtinstall.
            switch (f.r) {
                '.' => f.flags |= FmtWidth | FmtPrec,
                '0'...'9', '*' => {
                    if (f.r == '0' and f.flags & FmtWidth == 0) {
                        f.flags |= FmtZero;
                        continue;
                    }
                    var value: usize = 0;
                    if (f.r == '*') {
                        const n: i32 = @bitCast(@as(u32, @truncate(try (try next(f.args)).bits())));
                        if (n < 0 and f.flags & FmtPrec != 0) {
                            f.flags &= ~FmtPrec;
                            f.prec = 0;
                            continue;
                        }
                        if (n < 0) f.flags |= FmtLeft;
                        value = @abs(n);
                    } else {
                        value = f.r - '0';
                        while (fmt.len > 0 and fmt.*[0] >= '0' and fmt.*[0] <= '9') {
                            value = try std.math.mul(usize, value, 10);
                            value = try std.math.add(usize, value, fmt.*[0] - '0');
                            fmt.* = fmt.*[1..];
                        }
                    }
                    if (f.flags & FmtWidth != 0) {
                        f.flags |= FmtPrec;
                        f.prec = value;
                    } else {
                        f.flags |= FmtWidth;
                        f.width = value;
                    }
                },
                else => {
                    if (f.registry) |reg| {
                        if (reg.find(f.r)) |entry| {
                            if (entry.handler) |handler| {
                                const status = try handler(f);
                                if (status < 0) return error.InvalidFormat;
                                if (status > 0) continue;
                            } else if (entry.convert) |convert| {
                                try convert(f.out, f.spec(), f.args);
                            } else try badVerb(f.out, f.spec());
                            return null;
                        }
                    }
                    f.flags |= switch (f.r) {
                        '-' => FmtLeft,
                        '+' => FmtSign,
                        ' ' => FmtSpace,
                        'u' => FmtUnsigned,
                        '#' => FmtSharp,
                        ',' => FmtComma,
                        '\'' => FmtApost,
                        'h' => if (f.flags & FmtShort != 0) FmtByte else FmtShort,
                        'l' => if (f.flags & FmtLong != 0) FmtVLong else FmtLong,
                        else => return f.spec(),
                    };
                },
            }
        }
        return error.InvalidFormat;
    }
};

pub const Spec = struct {
    field: utf.StringFormat = .{},
    verb: u8 = 0,
    rune: u21 = 0,
    zero: bool = false,
    sharp: bool = false,
    unsigned: bool = false,
    comma: bool = false,
    apost: bool = false,
    sign: ?u8 = null,
    long: u2 = 0,
    short: u2 = 0,
    doquote: ?quote.Predicate = null,

    fn quoteFormat(s: Spec, out: *Writer) quote.Format {
        const runes = RuneWriter.fromWriter(out);
        const capacity = if (runes) |rw|
            if (rw.discard) std.math.maxInt(usize) else rw.remaining()
        else if (out.vtable.drain == boundedDrain)
            out.buffer.len - out.end
        else
            std.math.maxInt(usize);
        return .{ .extra = s.doquote, .field = s.field, .sharp = s.sharp, .runes = runes != null, .capacity = capacity };
    }

    fn integer(s: Spec, w: *Writer, a: Arg, locale: Locale) !void {
        const raw = try a.bits();
        const size: u7 = if (s.verb == 'p') @bitSizeOf(usize) else if (s.long >= 2) 64 else if (s.long == 1) @bitSizeOf(c_long) else if (s.short >= 2) 8 else if (s.short == 1) 16 else 32;
        const shift: u6 = @intCast(64 - size);
        const signed = @as(i64, @bitCast(raw << shift)) >> shift;
        const uns = s.unsigned or s.verb == 'p';
        var v = if (uns) (raw << shift) >> shift else @abs(signed);
        const sign: ?u8 = if (!uns and signed < 0) '-' else s.sign;
        const base: u8 = switch (s.verb) {
            'x', 'X', 'p' => 16,
            'o' => 8,
            'b' => 2,
            else => 10,
        };
        const digits = if (s.verb == 'X') "0123456789ABCDEF" else "0123456789abcdef";
        const hex = s.sharp and base == 16 and v != 0;
        const oct = s.sharp and base == 8;
        var buf: [140]u8 = undefined;
        var pos: usize = buf.len;
        var group = Grouping{
            .sizes = if (!s.apost) "" else if (base == 10) locale.grouping else "\x04",
            .separator = if (base == 16 or base == 2) ":" else locale.thousands,
        };
        if (v == 0 and (s.field.precision != 0 or oct)) {
            pos -= 1;
            buf[pos] = '0';
            group.digits = 1;
        }
        while (v != 0) : (v /= base) {
            if (pos < 2) return error.SeparatorTooLong;
            if (s.comma and (buf.len - pos - group.excess) % 4 == 3) {
                pos -= 1;
                buf[pos] = ',';
            }
            try group.insert(&buf, &pos);
            pos -= 1;
            buf[pos] = digits[@intCast(v % base)];
        }
        const zero = s.zero and !s.field.left and s.field.precision == null;
        const prefix: Str = if (hex) (if (s.verb == 'X') "0X" else "0x") else if (oct and buf[pos] != '0' and (s.field.precision orelse 0) <= buf.len - pos - group.excess) "0" else "";
        const extra = prefix.len + @as(usize, @intFromBool(sign != null));
        const want = if (zero) s.field.width -| extra else s.field.precision orelse 0;
        while (buf.len - pos - group.excess < want and pos > 4) {
            try group.insert(&buf, &pos);
            pos -= 1;
            buf[pos] = '0';
        }
        const pad = if (zero) 0 else s.field.width -| (extra + buf.len - pos - group.excess);
        if (!s.field.left) try w.splatByteAll(' ', pad);
        if (sign) |c| try w.writeByte(c);
        try w.writeAll(prefix);
        try w.writeAll(buf[pos..]);
        if (s.field.left) try w.splatByteAll(' ', pad);
    }
};

extern "c" fn strerror(code: c_int) [*:0]const u8;

/// Some commands need the initial %r text even after doing unrelated I/O.
pub fn zeroError() Str {
    if (builtin.link_libc) return std.mem.span(strerror(0));
    return if (builtin.os.tag == .linux) "Success" else "No error";
}

fn hostError(comptime reading: bool) Str {
    if (!builtin.link_libc) return zeroError();
    const code = std.c._errno().*;
    // rerrstr special-cases EINTR, but __errfmt calls strerror directly.
    if (reading and code == @backingInt(std.c.E.INTR)) return "interrupted";
    return std.mem.span(strerror(code));
}

/// Conversions are installed on a caller-owned registry so independent
/// commands can give a verb different meanings. The original fmt table
/// reserves 27 out of 128 slots for the built-in verbs and flags.
pub const Registry = struct {
    pub const Conversion = *const fn (*Writer, Spec, *[]const Arg) anyerror!void;
    const Entry = struct { rune: u21, convert: ?Conversion = null, handler: ?Fmt.Handler = null };
    stateful: bool = false,
    entries: [128 - 27]Entry = undefined,
    len: usize = 0,
    system_error: ?Str = null,
    saved_error: [128]u8 = undefined,
    saved_len: ?usize = null,
    doquote: ?quote.Predicate = null,
    locale: Locale = .{},

    /// An explicit host error replaces a saved Plan 9 error. Passing
    /// null resumes reading the current thread's errno where available.
    pub fn systemError(reg: *Registry, text: ?Str) void {
        reg.system_error = text;
        reg.saved_len = null;
    }

    fn errorText(reg: *const Registry) ?Str {
        if (reg.saved_len) |n| return reg.saved_error[0..n];
        return reg.system_error;
    }

    pub fn rerrstr(reg: *const Registry, dest: []u8) usize {
        return utf.strecpy(dest, reg.errorText() orelse hostError(true));
    }

    /// limit bounds only the returned message. The replacement can use
    /// the entire input slice, up to the first NUL or ERRMAX - 1.
    pub fn errstr(reg: *Registry, buf: []u8, limit: usize) usize {
        var tmp: [128]u8 = undefined;
        const n = utf.strecpy(&tmp, buf);
        const previous = reg.rerrstr(buf[0..@min(limit, buf.len)]);
        @memcpy(reg.saved_error[0..n], tmp[0..n]);
        reg.saved_len = n;
        return previous;
    }

    pub fn werrstr(reg: *Registry, format: Str, args: []const Arg) !void {
        // Render before replacing the previous message, which %r may use.
        var tmp: [128]u8 = undefined;
        const n = try bounded(&tmp, format, args, reg);
        reg.saved_len = utf.strecpy(&reg.saved_error, tmp[0..n]);
    }

    pub fn fmtlocaleinit(reg: *Registry, decimal: ?Str, thousands: ?Str, grouping: ?Str) void {
        const dot = std.mem.sliceTo(decimal orelse ".", 0);
        reg.locale = .{
            .decimal = if (dot.len == 0) "." else dot,
            .thousands = std.mem.sliceTo(thousands orelse ",", 0),
            .grouping = std.mem.sliceTo(grouping orelse "\x03", 0),
        };
    }

    pub fn fmtinstall(reg: *Registry, rune: u21, convert: ?Conversion) !void {
        return reg.install(.{ .rune = rune, .convert = convert });
    }

    pub fn installHandler(reg: *Registry, rune: u21, handler: ?Fmt.Handler) !void {
        try reg.install(.{ .rune = rune, .handler = handler });
        reg.stateful = true;
    }

    fn install(reg: *Registry, entry: Entry) !void {
        if (entry.rune == 0 or entry.rune >= 65536) return error.InvalidVerb;
        if (reg.len == reg.entries.len) return error.TableFull;
        reg.entries[reg.len] = entry;
        reg.len += 1;
    }

    /// Restore the quote handlers after local overrides.
    pub fn quotefmtinstall(reg: *Registry) !void {
        try reg.fmtinstall('q', quotestrfmt);
        try reg.fmtinstall('Q', quoterunestrfmt);
    }

    fn find(reg: *const Registry, rune: u21) ?Entry {
        var i = reg.len;
        while (i != 0) {
            i -= 1;
            if (reg.entries[i].rune == rune) return reg.entries[i];
        }
        return null;
    }

    pub fn print(reg: *const Registry, out: *Writer, format: Str, args: []const Arg) !void {
        try render(out, format, args, reg);
    }

    pub fn dofmt(reg: *const Registry, out: *Writer, format: Str, args: []const Arg) !usize {
        return renderTyped(u8, out, format, args, reg, true);
    }

    pub fn dorfmt(reg: *const Registry, out: *Writer, format: []const u32, args: []const Arg) !usize {
        return renderTyped(u32, out, format, args, reg, true);
    }

    pub fn printBounded(reg: *const Registry, buf: []u8, format: Str, args: []const Arg) !usize {
        return bounded(buf, format, args, reg);
    }

    pub fn printRunes(reg: *const Registry, buf: []u32, format: Str, args: []const Arg) !usize {
        return runesBounded(buf, format, args, reg);
    }
};

fn badVerb(out: *Writer, s: Spec) !void {
    // __badfmt forces precision to the byte length of the marker.
    const pad = s.field.width -| (2 + @as(usize, utf.runelen(s.rune)));
    if (!s.field.left) try out.splatByteAll(' ', pad);
    try out.writeByte('%');
    try utf.write(out, s.rune);
    try out.writeByte('%');
    if (s.field.left) try out.splatByteAll(' ', pad);
}

pub fn fmtprint(out: *Writer, format: Str, values: []const Arg) !void {
    return render(out, format, values, null);
}

/// Arbitrary streams, including Bprint, count from the start of this
/// invocation. Keep the count across any number of downstream flushes.
const Counter = struct {
    dest: *Writer,
    count: usize = 0,
    out: Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn drain(w: *Writer, data: []const Str, splat: usize) Writer.Error!usize {
        const c: *Counter = @fieldParentPtr("out", w);
        const n = try c.dest.writeSplat(data, splat);
        c.count += n;
        return n;
    }
};

fn outputCount(out: *Writer) usize {
    if (RuneWriter.fromWriter(out)) |rw| return rw.committed + rw.list.items.len;
    const drain = out.vtable.drain;
    if (drain == Counter.drain) return @as(*Counter, @fieldParentPtr("out", out)).count;
    if (drain == FileFormat.drain) return @as(*FileFormat, @fieldParentPtr("out", out)).committed + out.end;
    if (drain == StringFormat.drain) {
        const f: *StringFormat = @fieldParentPtr("writer", out);
        return f.committed + out.end;
    }
    return out.end;
}

/// The lib9 entry point accepts a mutable Fmt and a continuation status.
/// Registry.fmtinstall retains the simpler single-conversion callback API.
pub const fmtinstall = Registry.installHandler;
pub const fmtlocaleinit = Registry.fmtlocaleinit;
pub const quotefmtinstall = Registry.quotefmtinstall;

pub fn quotestrfmt(out: *Writer, s: Spec, args: *[]const Arg) !void {
    const a = try next(args);
    if (a != .str) return error.InvalidArgument;
    try s.quoteFormat(out).quotestrfmt(out, a.str);
}

pub fn quoterunestrfmt(out: *Writer, s: Spec, args: *[]const Arg) !void {
    const a = try next(args);
    if (a != .runes) return error.InvalidArgument;
    try s.quoteFormat(out).quoterunestrfmt(out, a.runes);
}

/// Install with Registry.fmtinstall for H (hex), < (base32) or [ (base64).
pub fn encodefmt(out: *Writer, s: Spec, args: *[]const Arg) !void {
    const a = try next(args);
    if (a != .str) return error.InvalidArgument;
    try @import("encoding.zig").encodefmt(std.heap.page_allocator, out, s.field, s.verb, s.long != 0, a.str);
}

/// Count only this call's output, in bytes or runes according to the
/// destination. %n still observes the formatter's cumulative count.
pub fn dofmt(out: *Writer, format: Str, args: []const Arg) !usize {
    return renderTyped(u8, out, format, args, null, true);
}

/// Read the format itself as a NUL-terminated sequence of runes.
pub fn dorfmt(out: *Writer, format: []const u32, args: []const Arg) !usize {
    return renderTyped(u32, out, format, args, null, true);
}

fn render(dest: *Writer, format: Str, values: []const Arg, reg: ?*const Registry) !void {
    _ = try renderTyped(u8, dest, format, values, reg, false);
}

fn literal(comptime T: type, out: *Writer, text: []const T) !void {
    if (T == u8) return out.writeAll(text);
    for (text) |r| try fmtrune(out, r);
}

fn renderTyped(comptime T: type, dest: *Writer, format: []const T, values: []const Arg, reg: ?*const Registry, comptime report: bool) !usize {
    const runes = RuneWriter.fromWriter(dest);
    var counter: Counter = .{ .dest = dest };
    var out = dest;
    const drain = dest.vtable.drain;
    if (runes == null and drain != boundedDrain and drain != Counter.drain and drain != FileFormat.drain and drain != StringFormat.drain) {
        if (report or (reg != null and reg.?.stateful)) {
            out = &counter.out;
        } else {
            for (values) |value| if (value == .count) {
                out = &counter.out;
                break;
            };
        }
    }
    const start = if (report) outputCount(out) else 0;
    const locale: Locale = if (reg) |r| r.locale else .{};
    var args = values;
    var fmt = std.mem.sliceTo(format, 0);
    while (std.mem.cutScalar(T, fmt, '%')) |parts| {
        try literal(T, out, parts[0]);
        fmt = parts[1];
        var state: Fmt = .{ .out = out, .args = &args, .registry = reg };
        const s = try state.parse(T, &fmt) orelse continue;
        switch (s.verb) {
            'd', 'x', 'X', 'b', 'o', 'p' => try s.integer(out, try next(&args), locale),
            'r' => {
                const reason = if (reg) |registry| registry.errorText() else null;
                try s.field.fmtstrcpy(out, reason orelse hostError(false));
            },
            'n' => {
                const a = try next(&args);
                if (a != .count) return error.InvalidArgument;
                try a.count.store(s, outputCount(out));
            },
            'M' => {
                const mode: u32 = @truncate(try (try next(&args)).bits());
                try s.field.fmtstrcpy(out, &ninep.dirmodefmt(mode));
            },
            'F' => {
                const a = try next(&args);
                if (a != .message) return error.InvalidArgument;
                var buf: [512]u8 = undefined;
                try s.field.fmtstrcpy(out, ninep.fcallfmt(&buf, a.message));
            },
            'D' => {
                const a = try next(&args);
                if (a != .dir) return error.InvalidArgument;
                var buf: [160]u8 = undefined;
                try s.field.fmtstrcpy(out, ninep.dirfmt(&buf, a.dir.*));
            },
            'q' => try quotestrfmt(out, s, &args),
            'Q' => try quoterunestrfmt(out, s, &args),
            's' => {
                const a = try next(&args);
                if (a != .str) return error.InvalidArgument;
                try s.field.fmtstrcpy(out, a.str);
            },
            'S' => {
                const a = try next(&args);
                if (a != .runes) return error.InvalidArgument;
                try s.field.fmtrunestrcpy(out, a.runes);
            },
            'c', 'C', '%' => {
                const value: u32 = if (s.verb == '%') '%' else @truncate(try (try next(&args)).bits());
                const emit = s.verb != 'C' or s.field.precision != 0;
                const pad = s.field.width -| @as(usize, @intFromBool(emit));
                if (!s.field.left) try out.splatByteAll(' ', pad);
                if (emit) {
                    if (s.verb == 'C') {
                        try fmtrune(out, value);
                    } else {
                        const c: u8 = @truncate(value);
                        if (c < 128) try out.writeByte(c) else try utf.writeFmtString(out, &.{c});
                    }
                }
                if (s.field.left) try out.splatByteAll(' ', pad);
            },
            'f', 'e', 'E', 'g', 'G' => {
                const a = try next(&args);
                if (a != .float) return error.InvalidArgument;
                const f = floatfmt.Format{ .verb = s.verb, .precision = s.field.precision orelse 6, .width = s.field.width, .alternate = s.sharp, .zero = s.zero, .sign = s.sign, .left = s.field.left };
                try f.writeNumber(out, a.float, locale.decimal, false);
            },
            else => try badVerb(out, s),
        }
    }
    try literal(T, out, fmt);
    return if (report) outputCount(out) - start else 0;
}

test "lib9 mixed formatting" {
    var buf: [128]u8 = undefined;
    var w = Writer.fixed(&buf);
    try fmtprint(&w, "%#08ux %,d %C %q %.*s %%", &.{ .{ .uint = 255 }, .{ .int = -12345 }, .{ .int = 'λ' }, .{ .str = "a b" }, .{ .int = 1 }, .{ .str = "λx" } });
    try std.testing.expectEqualStrings("0x0000ff -12,345 λ 'a b' λ %", w.buffered());
}

/// Called when formatted text exceeds the remaining output space.
/// Leave a partial final rune for the next buffer, without touching
/// any bytes past the last complete rune in the current one.
pub fn fillRunes(w: *Writer, data: []const Str, splat: usize) usize {
    const start = w.end;
    for (data, 0..) |chunk, i| {
        if (chunk.len == 0) continue;
        for (0..if (i + 1 == data.len) splat else 1) |_| {
            var n = @min(chunk.len, w.buffer.len - w.end);
            if (n < chunk.len) {
                var lead = n;
                while (lead > 0 and n - lead < utf.UTFmax and chunk[lead] & 0xc0 == 0x80) lead -= 1;
                if (!utf.fullrune(chunk[lead..n])) n = lead;
            }
            @memcpy(w.buffer[w.end..][0..n], chunk[0..n]);
            w.end += n;
            if (n < chunk.len) return w.end - start;
        }
    }
    return w.end - start;
}

fn boundedDrain(w: *Writer, data: []const Str, splat: usize) Writer.Error!usize {
    _ = fillRunes(w, data, splat);
    return error.WriteFailed;
}

/// Bounded output keeps a complete UTF-8 prefix and reserves one byte for NUL.
/// Like lib9, return the count actually stored, not the unbounded length.
pub fn snprint(buf: []u8, format: Str, args: []const Arg) !usize {
    return bounded(buf, format, args, null);
}

fn bounded(buf: []u8, format: Str, args: []const Arg, reg: ?*const Registry) !usize {
    if (buf.len == 0) return error.ShortBuffer;
    var w = Writer{ .buffer = buf[0 .. buf.len - 1], .vtable = &.{ .drain = boundedDrain } };
    render(&w, format, args, reg) catch |err| switch (err) {
        // vsnprint and runevsnprint return the stored prefix even when
        // dofmt stopped at an incomplete final conversion.
        error.WriteFailed, error.InvalidFormat => {},
        else => return err,
    };
    buf[w.end] = 0;
    return w.end;
}
pub const vsnprint = snprint;

/// A slice supplies the actual output capacity for the legacy sprint API.
pub const sprint = snprint;

pub fn seprint(buf: []u8, format: Str, args: []const Arg) !?[*]u8 {
    if (buf.len == 0) return null;
    return buf.ptr + try snprint(buf, format, args);
}
pub const vseprint = seprint;

pub fn smprint(a: std.mem.Allocator, format: Str, args: []const Arg) ![:0]u8 {
    var w = Writer.Allocating.init(a);
    defer w.deinit();
    try fmtprint(&w.writer, format, args);
    return w.toOwnedSliceSentinel(0);
}
pub const vsmprint = smprint;

test "bounded and allocated formats include 9P modes and tags" {
    const t = std.testing;
    const msg = ninep.Message{ .kind = .Rclunk, .tag = 42 };
    const text = try smprint(t.allocator, "%M %F", &.{ .{ .uint = 0x800001ff }, .{ .message = &msg } });
    defer t.allocator.free(text);
    try t.expectEqualStrings("d-rwxrwxrwx Rclunk tag 42", text);
    var buf: [5]u8 = undefined;
    const end = (try seprint(&buf, "a%s", &.{.{ .str = "🐈" }})).?;
    try t.expectEqual(1, @intFromPtr(end) - @intFromPtr(&buf));
    try t.expectEqualStrings("a", std.mem.sliceTo(&buf, 0));
    try t.expectEqual(null, try seprint(buf[0..0], "", &.{}));
}

pub const RuneWriter = utf.RuneWriter;
pub const fmtrune = utf.fmtrune;
pub const fmtstrcpy = utf.StringFormat.fmtstrcpy;
pub const fmtrunestrcpy = utf.StringFormat.fmtrunestrcpy;

/// lib9 uses a static 32-rune scratch buffer. Caller storage keeps
/// simultaneous null formatters independent.
pub fn fmtnullinit(storage: *[32]u32) RuneWriter {
    return .{ .list = .initBuffer(storage), .discard = true };
}

pub const fmtvprint = fmtprint;

/// fmtstrflush rewinds the string but keeps Fmt.nfmt for later %n.
pub const StringFormat = struct {
    allocator: std.mem.Allocator,
    writer: Writer,
    committed: usize = 0,

    pub fn deinit(f: *StringFormat) void {
        f.allocator.free(f.writer.buffer);
    }

    fn drain(w: *Writer, data: []const Str, splat: usize) Writer.Error!usize {
        const f: *StringFormat = @fieldParentPtr("writer", w);
        var storage = Writer.Allocating.initOwnedSlice(f.allocator, w.buffer);
        storage.writer.end = w.end;
        defer {
            w.buffer = storage.writer.buffer;
            w.end = storage.writer.end;
        }
        return storage.writer.writeSplat(data, splat);
    }
};

pub fn fmtstrinit(a: std.mem.Allocator) !StringFormat {
    return .{ .allocator = a, .writer = .{
        .buffer = try a.alloc(u8, 32),
        .vtable = &.{ .drain = StringFormat.drain, .flush = Writer.noopFlush },
    } };
}

/// The terminated result borrows the formatter's storage until the next write.
pub fn fmtstrflush(f: *StringFormat) ![:0]u8 {
    const n = f.writer.end;
    f.writer.writeByte(0) catch return error.OutOfMemory;
    f.committed += n;
    f.writer.end = 0;
    return f.writer.buffer[0..n :0];
}

pub fn runefmtstrinit(a: std.mem.Allocator) !RuneWriter {
    return .{ .allocator = a, .list = try .initCapacity(a, 32) };
}

/// Like fmtstrflush, rewind the destination without freeing its storage.
pub fn runefmtstrflush(f: *RuneWriter) ![:0]u32 {
    const a = f.allocator orelse return error.InvalidArgument;
    try f.list.append(a, 0);
    const result = f.list.items[0 .. f.list.items.len - 1 :0];
    f.committed += result.len;
    f.list.items.len = 0;
    return result;
}

pub fn runesnprint(buf: []u32, format: Str, args: []const Arg) !usize {
    return runesBounded(buf, format, args, null);
}

fn runesBounded(buf: []u32, format: Str, args: []const Arg, reg: ?*const Registry) !usize {
    if (buf.len == 0) return error.ShortBuffer;
    var rw = RuneWriter{ .list = .initBuffer(buf[0 .. buf.len - 1]) };
    render(&rw.out, format, args, reg) catch |err| switch (err) {
        // vsnprint and runevsnprint return the stored prefix even when
        // dofmt stopped at an incomplete final conversion.
        error.WriteFailed, error.InvalidFormat => {},
        else => return err,
    };
    const n = rw.list.items.len;
    buf[n] = 0;
    return n;
}
pub const runevsnprint = runesnprint;

/// lib9's runesprint always calls runevsnprint with a length of 256.
pub fn runesprint(buf: []u32, format: Str, args: []const Arg) !usize {
    return runesnprint(buf[0..@min(buf.len, 256)], format, args);
}

pub fn runeseprint(buf: []u32, format: Str, args: []const Arg) !?[*]u32 {
    if (buf.len == 0) return null;
    return buf.ptr + try runesnprint(buf, format, args);
}
pub const runevseprint = runeseprint;

pub fn runesmprint(a: std.mem.Allocator, format: Str, args: []const Arg) ![:0]u32 {
    var rw = RuneWriter{ .list = .empty, .allocator = a };
    defer rw.list.deinit(a);
    render(&rw.out, format, args, null) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => return err,
    };
    return rw.list.toOwnedSliceSentinel(a, 0);
}
pub const runevsmprint = runesmprint;

test "rune printers use rune widths and preserve embedded zero" {
    const t = std.testing;
    const text = try runesmprint(t.allocator, "λ%5q%C%d", &.{ .{ .str = "α b" }, .{ .uint = 0 }, .{ .int = 42 } });
    defer t.allocator.free(text);
    try t.expectEqualSlices(u32, &.{ 'λ', '\'', 'α', ' ', 'b', '\'', 0, '4', '2' }, text);
    var buf: [3]u32 = undefined;
    const end = (try runeseprint(&buf, "α🐈c", &.{})).?;
    try t.expect(end == buf[2..].ptr);
    try t.expectEqualSlices(u32, &.{ 'α', '🐈', 0 }, &buf);
}

test "local verb registration, precedence and null replacement" {
    const t = std.testing;
    const Custom = struct {
        fn label(out: *Writer, s: Spec, args: *[]const Arg) !void {
            const a = try next(args);
            if (a != .str) return error.InvalidArgument;
            try s.field.fmtstrcpy(out, a.str);
        }
    };
    var reg = Registry{ .system_error = "missing", .doquote = quote.needsrcquote };
    try reg.fmtinstall('λ', Custom.label);
    try reg.fmtinstall('d', Custom.label);
    var buf: [80]u8 = undefined;
    var out = Writer.fixed(&buf);
    try reg.print(&out, "%4λ %d %.4r %q", &.{ .{ .str = "α" }, .{ .str = "x" }, .{ .str = "a*" } });
    try t.expectEqualStrings("   α x miss 'a*'", out.buffered());
    try reg.fmtinstall('d', null);
    var runes: [10]u32 = undefined;
    const n = try reg.printRunes(&runes, "%d%λ", &.{.{ .str = "γ" }});
    try t.expectEqualSlices(u32, &.{ '%', 'd', '%', 'γ' }, runes[0..n]);
    try t.expectError(error.InvalidVerb, reg.fmtinstall(0, null));
    try t.expectError(error.InvalidVerb, reg.fmtinstall(65536, null));
    while (reg.len < reg.entries.len) try reg.fmtinstall('x', null);
    try t.expectError(error.TableFull, reg.fmtinstall('x', null));
}

/// Buffered fmt output borrows both the file and its storage. Each successful
/// flush contributes to the cumulative count returned by fmtfdflush.
pub const FileFormat = struct {
    io: std.Io,
    file: std.Io.File,
    out: Writer,
    committed: usize = 0,

    fn flush(out: *Writer) Writer.Error!void {
        if (out.end == 0) return;
        const f: *FileFormat = @fieldParentPtr("out", out);
        // Inherited Windows handles can be overlapped even when marked
        // blocking. The byte backend waits for that operation to finish.
        const n = (if (builtin.os.tag == .windows)
            @import("byteio.zig").write(f.io, f.file, out.buffered())
        else
            f.file.writeStreaming(f.io, &.{}, &.{out.buffered()}, 1)) catch return error.WriteFailed;
        if (n != out.end) return error.WriteFailed;
        f.committed += n;
        out.end = 0;
    }

    fn drain(out: *Writer, data: []const Str, splat: usize) Writer.Error!usize {
        const n = fillRunes(out, data, splat);
        // Even an empty buffer cannot hold the next rune.
        if (out.end == 0) return error.WriteFailed;
        try flush(out);
        return n;
    }
};

pub fn fmtfdinit(io: std.Io, file: std.Io.File, buffer: []u8) FileFormat {
    return .{ .io = io, .file = file, .out = .{
        .buffer = buffer,
        .vtable = &.{ .drain = FileFormat.drain, .flush = FileFormat.flush },
    } };
}

pub fn fmtfdflush(f: *FileFormat) !usize {
    try f.out.flush();
    return f.committed;
}

pub fn fprint(io: std.Io, file: std.Io.File, format: Str, args: []const Arg) !usize {
    var buf: [256]u8 = undefined;
    var f = fmtfdinit(io, file, &buf);
    try fmtprint(&f.out, format, args);
    return fmtfdflush(&f);
}
pub const vfprint = fprint;

pub fn print(io: std.Io, format: Str, args: []const Arg) !usize {
    return fprint(io, .stdout(), format, args);
}

test "fmtfdflush counts bytes across flushes and rejects oversized runes" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(t.io, "out", .{});
    defer file.close(t.io);
    var buf: [2]u8 = undefined;
    var f = fmtfdinit(t.io, file, &buf);
    try fmtprint(&f.out, "λ", &.{});
    try t.expectEqual(2, try fmtfdflush(&f));
    try t.expectEqual(2, try fmtfdflush(&f));
    var count: c_int = -1;
    try fmtprint(&f.out, "abc%n", &.{.{ .count = .{ .int = &count } }});
    try t.expectEqual(5, count);
    try t.expectEqual(5, try fmtfdflush(&f));
    try t.expectError(error.WriteFailed, fmtprint(&f.out, "🐈", &.{}));
    try t.expectEqual(5, try file.length(t.io));
    var bytes: [6]u8 = undefined;
    try t.expectEqualStrings("λabc", try tmp.dir.readFile(t.io, "out", &bytes));
}

test "locale separators cannot overrun the integer scratch buffer" {
    var reg = Registry{};
    const sep: [140]u8 = @splat('x');
    reg.fmtlocaleinit(null, &sep, "\x01");
    var buf: [256]u8 = undefined;
    var out = Writer.fixed(&buf);
    try std.testing.expectError(error.SeparatorTooLong, reg.print(&out, "%'d", &.{.{ .int = 12 }}));
}

test "saved errors stay local to the formatter and reset on system errors" {
    const t = std.testing;
    var reg = Registry{ .system_error = "interrupted" };
    try reg.werrstr("read: %r", &.{});
    var copy = reg;
    try copy.werrstr("file: %r", &.{});
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings("file: read: interrupted", buf[0..copy.rerrstr(&buf)]);
    try t.expectEqualStrings("read: interrupted", buf[0..reg.rerrstr(&buf)]);
    reg.systemError("file not found");
    try t.expectEqualStrings("file not found", buf[0..reg.rerrstr(&buf)]);
}

test "count persists across string flushes and rejects mismatched output types" {
    const t = std.testing;
    var bytes = try fmtstrinit(t.allocator);
    defer bytes.deinit();
    var runes = try runefmtstrinit(t.allocator);
    defer runes.deinit();
    var count: c_int = -1;
    const args = [_]Arg{.{ .count = .{ .int = &count } }};
    for (1..4) |i| {
        try fmtprint(&bytes.writer, "λ%n", &args);
        try t.expectEqual(@as(c_int, @intCast(i * 2)), count);
        try t.expectEqualStrings("λ", bytes.writer.buffered());
        try t.expectEqualStrings("λ", try fmtstrflush(&bytes));
        try fmtprint(&runes.out, "λ%n", &args);
        try t.expectEqual(@as(c_int, @intCast(i)), count);
        try t.expectEqualSlices(u32, &.{'λ'}, try runefmtstrflush(&runes));
    }
    try t.expectError(error.InvalidArgument, fmtprint(&bytes.writer, "%hn", &args));
    try t.expectError(error.InvalidArgument, fmtprint(&bytes.writer, "%n", &.{.{ .int = 1 }}));
}

test "dorfmt consumes runes directly and reports the current call's destination units" {
    // Captured with fmt/dorfmt.c linked to the reference archive.
    const t = std.testing;
    var bytes = try fmtstrinit(t.allocator);
    defer bytes.deinit();
    var runes = try runefmtstrinit(t.allocator);
    defer runes.deinit();
    const pattern = [_]u32{ 'λ', '%', '0', '3', 'd', '%', 'n', '%', 's', '%', '%', 0, '!' };
    var count: c_int = -1;
    const args = [_]Arg{ .{ .int = 2 }, .{ .count = .{ .int = &count } }, .{ .str = "猫" } };
    try t.expectEqual(3, try dofmt(&bytes.writer, "abc", &.{}));
    try t.expectEqual(9, try dorfmt(&bytes.writer, &pattern, &args));
    try t.expectEqual(8, count);
    try t.expectEqualStrings("abcλ002猫%", try fmtstrflush(&bytes));
    try t.expectEqual(3, try dofmt(&runes.out, "abc", &.{}));
    try t.expectEqual(6, try dorfmt(&runes.out, &pattern, &args));
    try t.expectEqual(7, count);
    try t.expectEqualSlices(u32, &.{ 'a', 'b', 'c', 'λ', '0', '0', '2', '猫', '%' }, try runefmtstrflush(&runes));

    // Rune literals bypass UTF-8 conversion when writing a rune buffer.
    try t.expectEqual(1, try dorfmt(&runes.out, &.{0x110000}, &.{}));
    try t.expectEqualSlices(u32, &.{0x110000}, try runefmtstrflush(&runes));
    try t.expectError(error.InvalidFormat, dorfmt(&bytes.writer, &.{'%'}, &.{}));
}

test "registered rune verbs and dynamic fields share byte and rune dispatch" {
    const t = std.testing;
    const Custom = struct {
        fn convert(out: *Writer, s: Spec, args: *[]const Arg) !void {
            try s.field.fmtstrcpy(out, (try next(args)).str);
        }
    };
    var reg: Registry = .{};
    try reg.fmtinstall('λ', Custom.convert);
    var buf: [64]u8 = undefined;
    var out = Writer.fixed(&buf);
    const args = [_]Arg{ .{ .int = 4 }, .{ .str = "αβγ" } };
    try t.expectEqual(6, try reg.dofmt(&out, "%*.2λ", &args));
    try t.expectEqual(6, try reg.dorfmt(&out, &.{ '%', '*', '.', '2', 'λ' }, &args));
    try t.expectEqualStrings("  αβ  αβ", out.buffered());
}

test "quoted conversion registration restores both verbs and passes the registry predicate" {
    const t = std.testing;
    var reg: Registry = .{ .doquote = quote.needsrcquote };
    var buf: [48]u8 = undefined;
    try reg.fmtinstall('q', null);
    try reg.fmtinstall('Q', null);
    try t.expectEqualStrings("%q%%Q%", buf[0..try reg.printBounded(&buf, "%q%Q", &.{})]);
    try quotefmtinstall(&reg);
    try reg.fmtinstall('Ω', quotestrfmt);
    try reg.fmtinstall('Σ', quoterunestrfmt);
    const args = [_]Arg{ .{ .str = "a*" }, .{ .runes = &.{ 'b', '[' } } };
    // The quoted %Q path copies the first byte of each source rune.
    const expected = if (builtin.cpu.arch.endian() == .little) "'a*':'b['" else "'a*':'\x00\x00'";
    for ([_]Str{ "%q:%Q", "%Ω:%Σ" }) |pattern| {
        const n = try reg.printBounded(&buf, pattern, &args);
        try t.expectEqualStrings(expected, buf[0..n]);
        var runes: [16]u32 = undefined;
        const nr = try reg.printRunes(&runes, pattern, &args);
        try t.expectEqual(expected.len, nr);
        for (expected, runes[0..nr]) |byte, rune| try t.expectEqual(byte, rune);
    }
    try t.expectError(error.InvalidArgument, reg.printBounded(&buf, "%Q", args[0..1]));
    try t.expectError(error.InvalidArgument, reg.printBounded(&buf, "%q", args[1..]));
}

test "formatter string copy helpers preserve raw runes in rune outputs" {
    const t = std.testing;
    var rw = try runefmtstrinit(t.allocator);
    defer rw.deinit();
    try fmtstrcpy(.{ .precision = 1 }, &rw.out, "λx");
    try fmtrunestrcpy(.{ .width = 4, .precision = 2, .left = true }, &rw.out, &.{ 0xffffffff, 0x110000, 'x' });
    try t.expectEqualSlices(u32, &.{ 'λ', 0xffffffff, 0x110000, ' ', ' ' }, try runefmtstrflush(&rw));
}

test "extended floating precision streams zeros before the suffix and respects rune width" {
    const t = std.testing;
    var reg: Registry = .{};
    reg.fmtlocaleinit("·", null, null);
    var buf: [512]u8 = undefined;
    const args = [_]Arg{.{ .float = -12.5 }};
    const n = try reg.printBounded(&buf, "%0400.350E", &args);
    try t.expectEqual(401, n);
    try t.expectEqual('-', buf[0]);
    try t.expect(std.mem.endsWith(u8, buf[0..n], "000E+01"));
    try t.expectEqualStrings("1·25", buf[44..49]);
    var runes: [405]u32 = undefined;
    const nr = try reg.printRunes(&runes, "%0400.350E", &args);
    try t.expectEqual(400, nr);
    try t.expectEqualSlices(u32, &.{ '1', '·', '2', '5' }, runes[44..48]);
    try t.expectEqualSlices(u32, &.{ 'E', '+', '0', '1' }, runes[396..400]);
    const truncated = try snprint(&buf, "%.1000000f", &args);
    try t.expectEqual(buf.len - 1, truncated);
    try t.expect(std.mem.startsWith(u8, &buf, "-12.5"));
    try t.expect(std.mem.allEqual(u8, buf[5..truncated], '0'));
}

test "stateful flag conversions consume arguments and continue into builtins or handlers" {
    const t = std.testing;
    const Callbacks = struct {
        fn base(f: *Fmt) !c_int {
            f.flags |= FmtUnsigned | FmtSharp | FmtFlag | FmtWidth | FmtZero;
            f.width = @intCast((try f.nextArg()).uint);
            return 1;
        }
        fn display(f: *Fmt) !c_int {
            try t.expect(f.flags & FmtFlag != 0);
            try t.expectEqual(4, f.width);
            try t.expectEqual(if (f.runes()) @as(usize, 1) else 2, f.nfmt());
            try f.fmtstrcpy((try f.nextArg()).str);
            return 0;
        }
        fn flags(f: *Fmt) !c_int {
            try t.expectEqual(FmtWidth | FmtPrec | FmtSign | FmtSpace | FmtLeft | FmtApost | FmtShort | FmtByte | FmtLong | FmtVLong | FmtUnsigned | FmtZero | FmtComma | FmtSharp, f.flags);
            try t.expectEqual(8, f.width);
            try t.expectEqual(2, f.prec);
            try f.fmtrunestrcpy(&.{ 'x', 'y', 'z' });
            return 0;
        }
    };
    var reg: Registry = .{};
    try fmtinstall(&reg, '!', Callbacks.base);
    try fmtinstall(&reg, 'w', Callbacks.display);
    try fmtinstall(&reg, 'v', Callbacks.flags);
    var buf: [64]u8 = undefined;
    const args = [_]Arg{ .{ .uint = 4 }, .{ .str = "ok" }, .{ .uint = 8 }, .{ .int = 42 } };
    const pattern = "λ%!w/%!x";
    try t.expectEqualStrings("λ  ok/0x00002a", buf[0..try reg.printBounded(&buf, pattern, &args)]);
    var runes: [12]u32 = undefined;
    const m = try reg.printRunes(&runes, "λ%!w", args[0..2]);
    try t.expectEqualSlices(u32, &.{ 'λ', ' ', ' ', 'o', 'k' }, runes[0..m]);
    try t.expectEqualStrings("xy      ", buf[0..try reg.printBounded(&buf, "%#-+ ',08.2hhlluv", &.{})]);
}

test "library conversions use typed arguments and nested registry settings" {
    const draw = @import("draw.zig");
    const auth = @import("auth.zig");
    const venti = @import("venti.zig");
    var reg = Registry{ .doquote = quote.needsrcquote };
    try reg.installHandler('P', draw.Pfmt);
    try reg.installHandler('R', draw.Rfmt);
    try reg.installHandler('A', auth.attrConversion);
    try reg.installHandler('V', venti.vtscorefmt);

    var buf: [200]u8 = undefined;
    const n = try reg.printBounded(&buf, "%1.1R <%12A> %V/%V", &.{
        .{ .rectangle = draw.Rect(-7, 11, 42, -9) },
        .{ .attrs = &.{.{ .kind = .default, .name = "x", .val = "a*" }} },
        .{ .score = &@as(venti.Score, @splat(0x0f)) },
        .{ .score = null },
    });
    try std.testing.expectEqualStrings("[-7 11] [42 -9] <     x:='a*'> " ++ "0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f0f" ++ "/*", buf[0..n]);
    for ([_]Str{ "%P", "%R", "%A", "%V" }) |pattern|
        try std.testing.expectError(error.InvalidArgument, reg.printBounded(&buf, pattern, &.{.{ .int = 42 }}));
}
