// Non-credential request headers from libhttpd/parse.c. All returned
// strings, slices and linked records are owned by the request arena.
const std = @import("std");
const h = @import("httpd.zig");
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Lexer = h.MimeLexer;
const eq = std.ascii.eqlIgnoreCase;

pub const HRange = struct { suffix: bool, start: u64, stop: u64 };
pub const HETag = struct { etag: Str, weak: bool, next: ?*HETag };
pub const HFields = struct { s: Str, params: []const h.Query };

pub const HttpHead = struct {
    closeit: bool = false,
    persist: bool = false,
    expectcont: bool = false,
    expectother: bool = false,
    contlen: u64 = 0,
    transenc: []const HFields = &.{},
    client: ?Str = null,
    host: ?Str = null,
    okencode: ?*h.HContent = null,
    oklang: ?*h.HContent = null,
    oktype: ?*h.HContent = null,
    okchar: ?*h.HContent = null,
    ifmodsince: u32 = 0,
    ifunmodsince: u32 = 0,
    ifrangedate: u32 = 0,
    ifmatch: ?*HETag = null,
    ifnomatch: ?*HETag = null,
    ifrangeetag: ?*HETag = null,
    range: []const HRange = &.{},
    fresh_thresh: i32 = 0,
    fresh_have: i32 = 0,
};

const Name = enum {
    accept,
    @"accept-charset",
    @"accept-encoding",
    @"accept-language",
    connection,
    @"content-length",
    expect,
    fresh,
    host,
    @"if-match",
    @"if-modified-since",
    @"if-none-match",
    @"if-range",
    @"if-unmodified-since",
    range,
    @"transfer-encoding",
    @"user-agent",

    fn from(s: Str) ?Name {
        inline for (@typeInfo(Name).@"enum".field_names) |name| {
            if (eq(s, name)) return @field(Name, name);
        }
        return null;
    }
};

// Preserve whitespace at the start of continued lines as wordnl does.
fn unfold(buf: []u8) Str {
    var n: usize = 0;
    for (buf, 0..) |c, i| {
        if (c == '\r' and i + 1 < buf.len and buf[i + 1] == '\n') continue;
        if (c == '\n' and i + 1 < buf.len and (buf[i + 1] == ' ' or buf[i + 1] == '\t')) continue;
        buf[n] = if (c == '\r') ' ' else c;
        n += 1;
    }
    return buf[0..n];
}

const Fields = struct {
    rest: Str,

    fn next(it: *Fields) ?struct { Name, Str } {
        while (std.mem.cutScalar(u8, it.rest, '\n')) |pair| {
            it.rest = pair[1];
            const field = std.mem.cutScalar(u8, pair[0], ':') orelse continue;
            const name = Name.from(std.mem.trim(u8, field[0], " \t")) orelse continue;
            return .{ name, field[1] };
        }
        return null;
    }
};

fn lexhead(a: Alloc, input: Str) ![]u8 {
    const buf = try a.alloc(u8, input.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < input.len) : (i += 1) {
        if (input[i] == '\\') i += 1;
        if (i == input.len) break;
        buf[n] = input[i];
        n += 1;
    }
    return buf[0..n];
}

fn decimal(s: Str) ?u32 {
    if (s.len == 0) return null;
    var v: u32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        v = v *| 10 +| (c - '0');
    }
    return v;
}

fn ranges(a: Alloc, l: *Lexer, result: *std.ArrayList(HRange)) !void {
    if (!std.mem.eql(u8, l.word(false) orelse return, "bytes") or !l.take('=')) return;
    const start_len = result.items.len;
    // A syntax error discards the entire field, retaining earlier lines.
    while (true) {
        while (l.take(',')) {}
        if (l.peek() == 0) return;
        const word = l.word(false) orelse break;
        const parts = std.mem.cutScalar(u8, word, '-') orelse break;
        const suffix = parts[0].len == 0;
        const first: u64 = if (suffix) 0 else decimal(parts[0]) orelse break;
        const last: u64 = if (parts[1].len == 0) std.math.maxInt(u64) else decimal(parts[1]) orelse break;
        if (last < first) break;
        try result.append(a, .{ .suffix = suffix, .start = first, .stop = last });
        if (l.peek() == 0) return;
        if (!l.take(',')) break;
    }
    result.shrinkRetainingCapacity(start_len);
}

fn etags(a: Alloc, l: *Lexer, head: *?*HETag) !void {
    while (true) {
        while (l.take(',')) {}
        var weak = false;
        if (l.peek() != '"') {
            const prefix = l.word(false) orelse return;
            if (std.mem.eql(u8, prefix, "*")) {
                const e = try a.create(HETag);
                e.* = .{ .etag = "*", .weak = false, .next = head.* };
                head.* = e;
                if (!l.take(',')) return;
                continue;
            }
            if (!std.mem.eql(u8, prefix, "W") or !l.take('/') or l.peek() != '"') return;
            weak = true;
        }
        const tag = l.word(true) orelse return;
        const e = try a.create(HETag);
        e.* = .{ .etag = try a.dupe(u8, tag), .weak = weak, .next = head.* };
        head.* = e;
        if (!l.take(',')) return;
    }
}

fn transfer(a: Alloc, l: *Lexer) ![]const HFields {
    var items: std.ArrayList(HFields) = .empty;
    while (true) {
        while (l.take(',')) {}
        const token = l.word(false) orelse break;
        var params: std.ArrayList(h.Query) = .empty;
        // mimeparams takes consecutive name/value words after ';'.
        if (l.take(';')) {
            while (l.word(false)) |key| {
                const val = l.word(true) orelse break;
                try params.append(a, .{ .key = try a.dupe(u8, key), .value = try a.dupe(u8, val) });
            }
        }
        try items.append(a, .{ .s = try a.dupe(u8, token), .params = params.items });
        if (!l.take(',')) break;
    }
    return items.items;
}

pub fn parse(a: Alloc, raw: []u8, modern: bool) !HttpHead {
    const data = unfold(raw);
    var head = HttpHead{};
    var ignored = std.EnumSet(Name).empty;
    // Collect HTTP/1.0 hop-by-hop exclusions before decoding any fields.
    var fields = Fields{ .rest = data };
    while (fields.next()) |field| {
        if (field[0] != .connection) continue;
        var l = Lexer{ .rest = field[1] };
        while (true) {
            while (l.take(',')) {}
            const token = l.word(false) orelse break;
            if (eq(token, "keep-alive")) {
                head.persist = true;
            } else if (eq(token, "close")) {
                head.closeit = true;
            } else if (!modern) {
                if (Name.from(token)) |name| ignored.insert(name);
            }
            if (!l.take(',')) break;
        }
    }
    var byte_ranges: std.ArrayList(HRange) = .empty;
    fields.rest = data;
    while (fields.next()) |field| {
        const name, const value = field;
        if (ignored.contains(name)) continue;
        var l = Lexer{ .rest = value };
        switch (name) {
            .connection => {},
            .host => {
                const host = std.mem.trimStart(u8, try lexhead(a, value), " \t");
                head.host = try std.ascii.allocLowerString(a, host);
            },
            .@"user-agent" => head.client = try lexhead(a, value),
            .accept => try h.hparseaccept(a, &head.oktype, value, true),
            .@"accept-charset" => try h.hparseaccept(a, &head.okchar, value, false),
            .@"accept-encoding" => try h.hparseaccept(a, &head.okencode, value, false),
            .@"accept-language" => try h.hparseaccept(a, &head.oklang, value, false),
            .@"content-length" => head.contlen = decimal(l.word(false) orelse continue) orelse continue,
            .@"transfer-encoding" => head.transenc = try transfer(a, &l),
            .expect => {
                head.expectcont = true;
                if (!eq(l.word(false) orelse "", "100-continue") or l.peek() != 0) head.expectother = true;
            },
            .fresh => {
                const s = std.mem.trimStart(u8, try lexhead(a, value), " \t");
                if (std.mem.startsWith(u8, s, "pathstat/")) {
                    head.fresh_thresh = atoi(s[9..]);
                } else if (std.mem.startsWith(u8, s, "have/")) {
                    head.fresh_have = atoi(s[5..]);
                }
            },
            .range => try ranges(a, &l, &byte_ranges),
            .@"if-modified-since" => head.ifmodsince = h.hdate2sec(try lexhead(a, value)),
            .@"if-unmodified-since" => head.ifunmodsince = h.hdate2sec(try lexhead(a, value)),
            .@"if-match" => try etags(a, &l, &head.ifmatch),
            .@"if-none-match" => try etags(a, &l, &head.ifnomatch),
            .@"if-range" => {
                const s = std.mem.trimStart(u8, value, " \t");
                if (std.mem.startsWith(u8, s, "\"") or std.mem.startsWith(u8, s, "W/")) {
                    try etags(a, &l, &head.ifrangeetag);
                } else {
                    head.ifrangedate = h.hdate2sec(try lexhead(a, value));
                }
            },
        }
    }
    head.range = byte_ranges.items;
    return head;
}

fn atoi(input: Str) i32 {
    var text = std.mem.trimStart(u8, input, " \t");
    const negative = std.mem.startsWith(u8, text, "-");
    if (negative or std.mem.startsWith(u8, text, "+")) text = text[1..];
    var n: i32 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) break;
        n = n *% 10 +% (c - '0');
    }
    return if (negative) -%n else n;
}
