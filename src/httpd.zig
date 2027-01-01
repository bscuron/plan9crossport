// Plan 9 HTTP utilities. Request parsing, chunked body streams, connection
// reuse and HEAD suppression use Zig's HTTP protocol implementation.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const calendar = @import("calendar.zig");
const utf = @import("utf.zig");
const eq = std.ascii.eqlIgnoreCase;
pub const Server = std.http.Server;
pub const Hio = @import("hio.zig");
test {
    _ = Hio;
}
pub const Request = Server.Request;
pub const Header = std.http.Header;
pub const Query = struct { key: Str, value: Str };
pub fn hurlunesc(a: Alloc, s: Str) !Str {
    const bytes = try a.alloc(u8, s.len);
    defer a.free(bytes);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%') {
            if (s.len - i < 3) break;
            bytes[n] = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch break;
            i += 2;
        } else bytes[n] = s[i];
        if (bytes[n] == 0) break;
        n += 1;
    }
    var out = Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    i = 0;
    while (i < n) {
        const r = utf.decode(bytes[i..n]).?;
        if (r.width == 1 and r.value == 0xfffd) try utf.write(&out.writer, bytes[i]) else try utf.write(&out.writer, r.value);
        i += r.width;
    }
    return out.toOwnedSlice();
}
pub fn hurlfmt(out: *Io.Writer, s: Str) !void {
    var rest = s;
    while (utf.decode(rest)) |r| {
        if (r.value == 0) break;
        if (r.value <= 32 or r.value == '%' or r.value >= 128) try out.print("%{x:0>2}", .{r.value}) else try out.writeByte(@intCast(r.value));
        rest = rest[r.width..];
    }
}
pub fn httpunesc(a: Alloc, s: Str) !Str {
    return @import("html.zig").decode(a, s, .utf8);
}
pub fn httpfmt(out: *Io.Writer, s: Str) !void {
    var rest = s;
    while (utf.decode(rest)) |r| {
        if (r.value >= 161 and r.value <= 255) {
            try out.writeAll(entities[r.value - 161]);
        } else switch (r.value) {
            '"' => try out.writeAll("&quot;"),
            '&' => try out.writeAll("&amp;"),
            '<' => try out.writeAll("&lt;"),
            '>' => try out.writeAll("&gt;"),
            else => try utf.write(out, r.value),
        }
        rest = rest[r.width..];
    }
}
/// The original hparsequery prepends pairs to a list, so later keys come first.
pub fn hparsequery(a: Alloc, source: Str) ![]Query {
    const begin = if (std.mem.findScalarLast(u8, source, '?')) |i| i + 1 else 0;
    const text = try a.dupe(u8, source[begin..]);
    defer a.free(text);
    std.mem.replaceScalar(u8, text, '+', ' ');
    var pairs: std.ArrayList(Query) = .empty;
    errdefer {
        for (pairs.items) |q| {
            a.free(q.key);
            a.free(q.value);
        }
        pairs.deinit(a);
    }
    var rest: Str = text;
    while (std.mem.cutScalar(u8, rest, '=')) |kv| {
        const amp = std.mem.findScalar(u8, kv[1], '&') orelse kv[1].len;
        const key = try hurlunesc(a, kv[0]);
        errdefer a.free(key);
        const value = try hurlunesc(a, kv[1][0..amp]);
        errdefer a.free(value);
        try pairs.append(a, .{ .key = key, .value = value });
        if (amp == kv[1].len) break;
        rest = kv[1][amp + 1 ..];
    }
    std.mem.reverse(Query, pairs.items);
    return pairs.toOwnedSlice(a);
}
pub const HContent = struct {
    next: ?*HContent = null,
    generic: Str,
    specific: ?Str = null,
    q: f32 = 1,
    mxb: i32 = 0,

    fn match(rule: HContent, me: HContent, size: u64) ?bool {
        if (!eq(rule.generic, "*") and !eq(rule.generic, me.generic)) return null;
        if (me.specific) |part| {
            const pattern = rule.specific orelse return null;
            if (!eq(pattern, "*") and !eq(pattern, part)) return null;
        }
        // checkcontent.c records q but tests only the byte limit.
        return rule.mxb <= 0 or size <= @as(u32, @intCast(rule.mxb));
    }
};

pub fn hmkcontent(a: Alloc, generic: Str, specific: ?Str, next: ?*HContent) !*HContent {
    const item = try a.create(HContent);
    item.* = .{ .generic = generic, .specific = specific, .next = next };
    return item;
}

pub fn hcheckrules(me: ?HContent, rules: ?*const HContent, size: u64) bool {
    if (rules == null or me == null) return true;
    var it = rules;
    while (it) |rule| : (it = rule.next) {
        if (rule.match(me.?, size)) |ok| return ok;
    }
    return false;
}

// The RFC 822 lexer in parse.c skips nested comments and honors escapes
// in both words and quoted strings. All token bytes fit the HBufSize limit.
const MimeLexer = struct {
    rest: Str,
    buf: [32 * 1024]u8 = undefined,
    used: usize = 0,

    fn peek(l: *MimeLexer) u8 {
        while (true) {
            l.rest = std.mem.trimStart(u8, l.rest, " \t\r\n");
            if (l.rest.len == 0) return 0;
            if (l.rest[0] != '(') return l.rest[0];
            var depth: usize = 1;
            l.rest = l.rest[1..];
            while (l.rest.len > 0 and depth != 0) {
                const c = l.rest[0];
                l.rest = l.rest[1..];
                if (c == '(') depth += 1;
                if (c == ')') depth -= 1;
                if (c == '\\' and l.rest.len != 0) l.rest = l.rest[1..];
            }
        }
    }

    fn take(l: *MimeLexer, c: u8) bool {
        if (l.peek() != c) return false;
        l.rest = l.rest[1..];
        return true;
    }

    fn word(l: *MimeLexer, allow_quote: bool) ?Str {
        const quoted = allow_quote and l.take('"');
        if (!quoted) _ = l.peek();
        const start = l.used;
        while (l.rest.len != 0) {
            const c = l.rest[0];
            if (c < ' ' or (if (quoted) c == '"' else std.mem.findScalar(u8, "\"(){}<>@,;:/[]?= ", c) != null)) break;
            l.rest = l.rest[1..];
            if (c == '\\' and l.rest.len == 0) break;
            if (l.used == l.buf.len) return null;
            l.buf[l.used] = if (c == '\\') l.rest[0] else c;
            if (c == '\\') l.rest = l.rest[1..];
            l.used += 1;
        }
        if (quoted and l.rest.len != 0) l.rest = l.rest[1..];
        if (!quoted and l.used == start) return null;
        return l.buf[start..l.used];
    }
};

fn parameterNumber(value: Str) f32 {
    const s = std.mem.trimStart(u8, value, " \t");
    var end: usize = 0;
    if (end < s.len and (s[end] == '-' or s[end] == '+')) end += 1;
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    if (end < s.len and s[end] == '.') {
        end += 1;
        while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    }
    if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
        var pos = end + 1;
        if (pos < s.len and (s[pos] == '-' or s[pos] == '+')) pos += 1;
        if (pos < s.len and std.ascii.isDigit(s[pos])) {
            while (pos < s.len and std.ascii.isDigit(s[pos])) pos += 1;
            end = pos;
        }
    }
    return std.fmt.parseFloat(f32, s[0..end]) catch 0;
}

// Iterate in wire order. mimeok prepends each entry, so the last matching
// rule wins. A missing slash in a media type discards the accumulated list.
const AcceptParser = struct {
    lex: MimeLexer,
    multipart: bool,
    reset: bool = false,

    fn next(p: *AcceptParser) ?HContent {
        const l = &p.lex;
        l.used = 0;
        while (l.take(',')) {}
        const generic = l.word(false) orelse return null;
        var rule = HContent{ .generic = generic };
        if (l.take('/')) {
            const specific = l.word(false) orelse return null;
            if (!p.multipart and !eq(specific, "*")) return null;
            rule.specific = specific;
        } else if (p.multipart) {
            p.reset = true;
            return null;
        }
        while (l.take(';')) {
            const key = l.word(false) orelse break;
            if (!l.take('=')) break;
            const value = l.word(true) orelse break;
            if (std.mem.eql(u8, key, "q")) rule.q = parameterNumber(value);
            if (std.mem.eql(u8, key, "mxb")) {
                const n = parameterNumber(value);
                rule.mxb = if (n >= -2147483648.0 and n < 2147483648.0) @intFromFloat(n) else 0;
            }
        }
        if (l.peek() != ',') l.rest = "";
        return rule;
    }
};

pub fn hcheckcontent(content: Str, accept: Str, size: u64) bool {
    if (content.len == 0 or accept.len == 0) return true;
    const name = std.mem.trim(u8, std.mem.sliceTo(content, ';'), " \t");
    const me = if (std.mem.cutScalar(u8, name, '/')) |kind|
        HContent{ .generic = kind[0], .specific = kind[1] }
    else
        HContent{ .generic = name };
    var parser = AcceptParser{ .lex = .{ .rest = accept }, .multipart = me.specific != null };
    var any = false;
    var result = false;
    while (parser.next()) |rule| {
        any = true;
        if (rule.match(me, size)) |ok| result = ok;
    }
    return !any or parser.reset or result;
}

fn connectionToken(req: *const Request, name: Str) bool {
    var fields = req.iterateHeaders();
    while (fields.next()) |field| {
        if (!eq(field.name, "Connection")) continue;
        var l = MimeLexer{ .rest = field.value };
        while (true) {
            while (l.take(',')) {}
            const token = l.word(false) orelse break;
            if (eq(token, name)) return true;
            if (!l.take(',')) break;
        }
    }
    return false;
}

/// Owns the four negotiation lists independently of the request buffer.
pub const AcceptHeaders = struct {
    arena: std.heap.ArenaAllocator,
    oktype: ?*HContent = null,
    okchar: ?*HContent = null,
    okencode: ?*HContent = null,
    oklang: ?*HContent = null,

    pub fn init(a: Alloc, req: *const Request) !AcceptHeaders {
        var h = AcceptHeaders{ .arena = .init(a) };
        errdefer h.deinit();
        const alloc = h.arena.allocator();
        var fields = req.iterateHeaders();
        while (fields.next()) |field| {
            const head = if (eq(field.name, "Accept"))
                &h.oktype
            else if (eq(field.name, "Accept-Charset"))
                &h.okchar
            else if (eq(field.name, "Accept-Encoding"))
                &h.okencode
            else if (eq(field.name, "Accept-Language"))
                &h.oklang
            else
                continue;
            if (!http11(req) and connectionToken(req, field.name)) continue;
            var parser = AcceptParser{ .lex = .{ .rest = field.value }, .multipart = head == &h.oktype };
            while (parser.next()) |rule| {
                const generic = try alloc.dupe(u8, rule.generic);
                const specific = if (rule.specific) |s| try alloc.dupe(u8, s) else null;
                const node = try hmkcontent(alloc, generic, specific, head.*);
                node.q = rule.q;
                node.mxb = rule.mxb;
                head.* = node;
            }
            if (parser.reset) head.* = null;
        }
        return h;
    }

    pub fn deinit(h: *AcceptHeaders) void {
        h.arena.deinit();
        h.* = undefined;
    }
};

/// Write only the successful response prefix. The caller supplies additional
/// headers and the final blank line, as in libhttpd/okheaders.c.
pub fn hokheaders(out: *Io.Writer, req: *const Request, stamp: u32) !void {
    try out.writeAll("HTTP/1.1 200 OK\r\nServer: Plan9\r\nDate: ");
    try hdatefmt(out, stamp);
    try out.writeAll("\r\n");
    if (connectionToken(req, "close")) {
        try out.writeAll("Connection: close\r\n");
    } else if (!http11(req)) try out.writeAll("Connection: Keep-Alive\r\n");
}

const weekdays = [_]Str{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
pub fn hdatefmt(out: *Io.Writer, stamp: u32) !void {
    const d = calendar.isoDate(stamp);
    try out.print("{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{ weekdays[(stamp / 86400 + 4) % 7], d[2], calendar.months[d[1] - 1][0..3], @as(u16, d[0]) + 1900, d[3], d[4], d[5] });
}
fn decimal(s: Str) !u32 {
    return std.fmt.parseInt(u32, s, 10);
}
pub fn date(s: Str) !u32 {
    var fields = std.mem.tokenizeAny(u8, s, " \t,-:");
    const wd = fields.next() orelse return error.InvalidDate;
    if (wd.len < 3) return error.InvalidDate;
    for (weekdays) |day| {
        if (eq(day, wd[0..3])) break;
    } else return error.InvalidDate;
    var v: [6]Str = undefined;
    for (&v) |*p| p.* = fields.next() orelse return error.InvalidDate;
    const asctime = std.ascii.isAlphabetic(v[0][0]);
    const month = v[if (asctime) @as(usize, 0) else 1];
    const mon = for (calendar.months, 0..) |name, i| {
        if (eq(name[0..3], month)) break i;
    } else return error.InvalidDate;
    const day = try decimal(v[if (asctime) @as(usize, 1) else 0]);
    var year = try decimal(v[if (asctime) @as(usize, 5) else 2]);
    if (year >= 70 and year < 100) year += 1900;
    const index: usize = if (asctime) 2 else 3;
    const hour = try decimal(v[index]);
    const minute = try decimal(v[index + 1]);
    const second = try decimal(v[index + 2]);
    if (year < 1970 or year > 2106 or day < 1 or hour >= 24 or minute >= 60 or second >= 60) return error.InvalidDate;
    const feb: u32 = if (std.time.epoch.isLeapYear(@intCast(year))) 29 else 28;
    const days = [_]u32{ 31, feb, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (day > days[mon]) return error.InvalidDate;
    var total: u64 = day - 1;
    for (1970..year) |y| total += std.time.epoch.getDaysInYear(@intCast(y));
    for (days[0..mon]) |n| total += n;
    return std.math.cast(u32, total * 86400 + hour * 3600 + minute * 60 + second) orelse error.InvalidDate;
}
pub fn hdate2sec(s: Str) u32 {
    return date(s) catch 0;
}
pub fn header(req: *const Request, name: Str) ?Str {
    var it = req.iterateHeaders();
    while (it.next()) |field| if (eq(name, field.name)) return field.value;
    return null;
}
pub fn http11(req: *const Request) bool {
    return req.head.version == .@"HTTP/1.1";
}
pub fn hmoved(req: *Request, a: Alloc, uri: Str) !void {
    if (std.mem.findAny(u8, uri, "\r\n") != null) return error.InvalidLocation;
    var body = Io.Writer.Allocating.init(a);
    defer body.deinit();
    try body.writer.writeAll("<head><title>Redirection</title></head>\r\n<body><h1>Redirection</h1>\r\nYour selection can be found <a href=\"");
    try httpfmt(&body.writer, uri);
    try body.writer.writeAll("\"> here</a>.<p></body>\r\n");
    try req.respond(body.written(), .{ .status = .moved_permanently, .extra_headers = &.{ .{ .name = "Location", .value = uri }, .{ .name = "Server", .value = "Plan9" }, .{ .name = "Content-Type", .value = "text/html" } } });
}
pub fn hunallowed(req: *Request, allowed: Str) !void {
    if (std.mem.findAny(u8, allowed, "\r\n") != null) return error.InvalidMethod;
    try req.respond("Method Not Allowed\n", .{ .status = .method_not_allowed, .extra_headers = &.{.{ .name = "Allow", .value = allowed }} });
}
test "HTTP dates parse RFC 1123, RFC 850 and asctime" {
    const t = std.testing;
    for ([_]Str{ "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994" }) |s| try t.expectEqual(784111777, hdate2sec(s));
    try t.expectEqual(0, hdate2sec("Sat, 29 Feb 2025 12:00:00 GMT"));
    var buf: [40]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try hdatefmt(&out, 784111777);
    try t.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", out.buffered());
}
test "request query, Latin-1 fallback and HEAD response" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var in = Io.Reader.fixed("HEAD /a?x=one+two&x=caf%E9 HTTP/1.1\r\nHost: local\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    var req = try server.receiveHead();
    try std.testing.expect(http11(&req));
    try std.testing.expectEqualStrings("local", header(&req, "HOST").?);
    const q = try hparsequery(arena.allocator(), req.head.target);
    try std.testing.expectEqualStrings("café", q[0].value);
    try std.testing.expectEqualStrings("one two", q[1].value);
    try std.testing.expect(!hcheckcontent("text/plain", "image/*, text/*; mxb=34", 40));
    try hmoved(&req, arena.allocator(), "/elsewhere");
    try std.testing.expect(std.mem.find(u8, out.buffered(), "Location: /elsewhere") != null);
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "\r\n\r\n"));
}
// Latin-1 spellings from src/libhttpd/escape.h
const entities = [_]Str{ "&#161;", "&#162;", "&#163;", "&#164;", "&#165;", "&#166;", "&#167;", "&#168;", "&#169;", "&#170;", "&#171;", "&#172;", "&#173;", "&#174;", "&#175;", "&#176;", "&#177;", "&#178;", "&#179;", "&#180;", "&#181;", "&#182;", "&#183;", "&#184;", "&#185;", "&#186;", "&#187;", "&#188;", "&#189;", "&#190;", "&#191;", "&Agrave;", "&Aacute;", "&Acirc;", "&Atilde;", "&Auml;", "&Aring;", "&AElig;", "&Ccedil;", "&Egrave;", "&Eacute;", "&Ecirc;", "&Euml;", "&Igrave;", "&Iacute;", "&Icirc;", "&Iuml;", "&ETH;", "&Ntilde;", "&Ograve;", "&Oacute;", "&Ocirc;", "&Otilde;", "&Ouml;", "&215;", "&Oslash;", "&Ugrave;", "&Uacute;", "&Ucirc;", "&Uuml;", "&Yacute;", "&THORN;", "&szlig;", "&agrave;", "&aacute;", "&acirc;", "&atilde;", "&auml;", "&aring;", "&aelig;", "&ccedil;", "&egrave;", "&eacute;", "&ecirc;", "&euml;", "&igrave;", "&iacute;", "&icirc;", "&iuml;", "&eth;", "&ntilde;", "&ograve;", "&oacute;", "&ocirc;", "&otilde;", "&ouml;", "&247;", "&oslash;", "&ugrave;", "&uacute;", "&ucirc;", "&uuml;", "&yacute;", "&thorn;", "&yuml;" };
test "URL formatting, HTML unescape and allowed methods" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try hurlfmt(&out, "/a %");
    try std.testing.expectEqualStrings("/a%20%25", out.buffered());
    try std.testing.expectEqualStrings("<&", try httpunesc(arena.allocator(), "&lt;&amp;"));
    out.end = 0;
    var in = Io.Reader.fixed("POST / HTTP/1.1\r\nHost: local\r\nContent-Length: 0\r\n\r\n");
    var server = Server.init(&in, &out);
    var req = try server.receiveHead();
    try hunallowed(&req, "GET");
    try std.testing.expect(std.mem.find(u8, out.buffered(), "Allow: GET") != null);
}

test "libhttpd mimeok prepends repeated fields and parses comments and quoted limits" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET / HTTP/1.1\r\nHost: local\r\n" ++
        "Accept: text/plain (here); q=.2; mxb=\"4e1\"\r\n" ++
        "Accept: image/gif,,TEXT/*; q=0; mxb=5; MXB=10\r\n" ++
        "Accept-Charset: utf-8;q=0\r\nAccept-Encoding: gzip, br/*;q=.7, x/y, deflate\r\n" ++
        "Accept-Language: en, fr\r\nConnection: close\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    var h = try AcceptHeaders.init(t.allocator, &req);
    defer h.deinit();
    const last = h.oktype.?;
    try t.expectEqualStrings("TEXT", last.generic);
    try t.expectEqualStrings("*", last.specific.?);
    try t.expectEqual(0, last.q);
    try t.expectEqual(5, last.mxb);
    try t.expectEqualStrings("gif", last.next.?.specific.?);
    const first = last.next.?.next.?;
    try t.expectEqual(@as(f32, 0.2), first.q);
    try t.expectEqual(40, first.mxb);
    const me = HContent{ .generic = "text", .specific = "plain" };
    try t.expect(!hcheckrules(me, last, 10));
    try t.expect(hcheckrules(me, last, 5));
    try t.expect(hcheckrules(.{ .generic = "utf-8" }, h.okchar, 10));
    try t.expect(!hcheckrules(.{ .generic = "deflate" }, h.okencode, 10));
    try t.expectEqualStrings("br", h.okencode.?.generic);
    try t.expectEqual(@as(f32, 0.7), h.okencode.?.q);
    try t.expectEqualStrings("gzip", h.okencode.?.next.?.generic);
    try t.expectEqualStrings("fr", h.oklang.?.generic);
    try t.expectEqualStrings("en", h.oklang.?.next.?.generic);
    try hokheaders(&out, &req, 784111777);
    try t.expectEqualStrings("HTTP/1.1 200 OK\r\nServer: Plan9\r\nDate: Sun, 06 Nov 1994 08:49:37 GMT\r\nConnection: close\r\n", out.buffered());
}

test "libhttpd HTTP/1.0 connection exclusions and bare media ranges" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET / HTTP/1.0\r\nAccept: image/gif, *\r\nAccept-Language: en\r\nConnection: Accept-Language\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    var h = try AcceptHeaders.init(t.allocator, &req);
    defer h.deinit();
    try t.expect(h.oktype == null and h.oklang == null);
    try hokheaders(&out, &req, 0);
    try t.expectEqualStrings("HTTP/1.1 200 OK\r\nServer: Plan9\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nConnection: Keep-Alive\r\n", out.buffered());
}

test "libhttpd content matching applies the last matching size limit regardless of q" {
    const t = std.testing;
    try t.expect(!hcheckcontent("text/plain", "text/plain, */*;mxb=\"2.8\";q=0", 10));
    try t.expect(hcheckcontent("text/plain", "text/plain;mxb=1, */*;q=0", 10));
    try t.expect(hcheckcontent("text/plain", "image/gif, *", 10));
    try t.expect(!hcheckcontent("text/plain", "image/gif, text/", 10));
    try t.expect(!hcheckcontent("gzip", "br, deflate", 10));
    try t.expect(hcheckcontent("gzip", "br, GZIP/*", 10));
    try t.expect(!hcheckcontent("text/plain", "text (nested (comment)) / plain ;x=\"a,b\";mxb=3", 4));
    try t.expect(hcheckcontent("text/plain", "text/plain;q=0;mxb=5;mxb=0", 50));
    try t.expect(hcheckcontent("text/plain", "", 50));
    var in = Io.Reader.fixed("GET / HTTP/1.1\r\nHost: local\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    try hokheaders(&out, &req, 0);
    try t.expectEqualStrings("HTTP/1.1 200 OK\r\nServer: Plan9\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\n", out.buffered());
}
