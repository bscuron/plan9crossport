// Plan 9 HTTP utilities. Request parsing, chunked body streams, connection
// reuse and HEAD suppression use Zig's HTTP protocol implementation.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const calendar = @import("calendar.zig");
const utf = @import("utf.zig");
const fmt = @import("format.zig");
const eq = std.ascii.eqlIgnoreCase;
pub const Server = std.http.Server;
pub const Hio = @import("hio.zig");
test {
    _ = Hio;
}
pub const Request = Server.Request;
pub const Header = std.http.Header;
pub const Query = struct { key: Str, value: Str, next: ?*Query = null };
pub const HSPairs = Query;
pub fn hurlunesc(a: Alloc, s: Str) !Str {
    const bytes = try a.alloc(u8, s.len);
    defer a.free(bytes);
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%') {
            if (s.len - i < 3) break;
            const hi = std.fmt.charToDigit(s[i + 1], 16) catch break;
            const lo = std.fmt.charToDigit(s[i + 2], 16) catch break;
            bytes[n] = (hi << 4) | lo;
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
    _ = try writeUrl(out, s, 0);
}

// urlfmt.c reserves the final eight bytes for a complete %U escape.
fn writeUrl(out: *Io.Writer, s: Str, offset: usize) !usize {
    var count = offset;
    var rest = s;
    while (utf.decode(rest)) |r| {
        if (count >= 2 * Hio.size - 8 or r.value == 0) break;
        if (r.value <= 32 or r.value == '%' or r.value >= 128) {
            var buf: [8]u8 = undefined;
            const encoded = std.fmt.bufPrint(&buf, "%{x:0>2}", .{r.value}) catch unreachable;
            try out.writeAll(encoded);
            count += encoded.len;
        } else {
            try out.writeByte(@intCast(r.value));
            count += 1;
        }
        rest = rest[r.width..];
    }
    return count;
}

const markup = [_]struct { u21, Str }{
    .{ '"', "&quot;" }, .{ '&', "&amp;" }, .{ '<', "&lt;" }, .{ '>', "&gt;" },
};

/// httpunesc.c uses the case-sensitive libhttpd escape table and accepts
/// numeric escapes with exactly three bytes between '#' and ';'.
pub fn httpunesc(a: Alloc, s: Str) !Str {
    var rest = std.mem.sliceTo(s, 0);
    var out = Io.Writer.Allocating.init(a);
    errdefer out.deinit();
    decode: while (rest.len != 0) {
        var c = rest[0];
        if (c == '&') {
            if (rest.len >= 6 and rest[1] == '#' and rest[5] == ';') {
                const n = @import("strtol.zig").atoi(rest[2..5]);
                c = @truncate(@as(u32, @bitCast(n)));
                if (c == 0) break;
                if (n < 128 or (n >= 161 and n <= 255)) {
                    if (n < 128) try out.writer.writeByte(c) else try utf.write(&out.writer, c);
                    rest = rest[6..];
                    continue;
                }
                // Out-of-table numbers fall through to the byte copy
                // with c already replaced and the suffix still pending.
            } else {
                for (markup) |entry| {
                    if (std.mem.startsWith(u8, rest, entry[1])) {
                        try out.writer.writeByte(@intCast(entry[0]));
                        rest = rest[entry[1].len..];
                        continue :decode;
                    }
                }
                for (entities, 161..) |name, value| {
                    if (std.mem.startsWith(u8, rest, name)) {
                        try utf.write(&out.writer, @intCast(value));
                        rest = rest[name.len..];
                        continue :decode;
                    }
                }
            }
        }
        try out.writer.writeByte(c);
        rest = rest[1..];
    }
    return out.toOwnedSlice();
}

fn httpName(r: u21) ?Str {
    if (r >= 161 and r <= 255) return entities[r - 161];
    for (markup) |entry| if (r == entry[0]) return entry[1];
    return switch (r) {
        'Δ' => "CAP-DELTA",
        'α' => "ALPHA",
        'β' => "BETA",
        'δ' => "DELTA",
        'ε' => "EPSILON",
        'θ' => "THETA",
        'μ' => "MU",
        'π' => "PI",
        'τ' => "TAU",
        'χ' => "CHI",
        '←' => "<-",
        '↑' => "^",
        '→' => "->",
        '↓' => "v",
        '≠' => "!=",
        '≤' => "<=",
        else => null,
    };
}

/// Plan 9 %H converts unmapped runes to a single byte before fmtstrcpy.
/// Use a Unicode-preserving escaper for untrusted HTML.
pub fn httpfmt(out: *Io.Writer, s: Str) !void {
    var buf: [Hio.size * 2]u8 = undefined;
    try utf.writeFmtString(out, encodeHtml(&buf, s));
}

fn encodeHtml(buf: *[Hio.size * 2]u8, s: Str) Str {
    var n: usize = 0;
    var rest = s;
    while (utf.decode(rest)) |r| {
        if (r.value == 0 or n >= buf.len - 8) break;
        if (httpName(r.value)) |name| {
            @memcpy(buf[n..][0..name.len], name);
            n += name.len;
        } else {
            buf[n] = @truncate(r.value);
            n += 1;
        }
        rest = rest[r.width..];
    }
    return buf[0..n];
}

/// HTTP-specific fmtinstall table. Standalone Hio writers can opt in via
/// their registry field without changing the usual lib9 %D directory verb.
pub const httpFormats: fmt.Registry = blk: {
    var reg = fmt.Registry{};
    installFormats(&reg) catch unreachable;
    break :blk reg;
};

pub fn installFormats(reg: *fmt.Registry) !void {
    try reg.fmtinstall('D', httpConversion);
    try reg.fmtinstall('U', httpConversion);
    try reg.fmtinstall('H', httpConversion);
}

fn httpConversion(out: *Io.Writer, spec: fmt.Spec, args: *[]const fmt.Arg) !void {
    const arg = try fmt.next(args);
    // hdatefmt calls fmtprint directly. Only %H and %U pass the original
    // width and precision to fmtstrcpy after encoding.
    if (spec.verb == 'D') return hdatefmt(out, switch (arg) {
        .uint => arg.uint,
        .int => std.math.cast(u64, arg.int) orelse return error.InvalidDate,
        else => return error.InvalidArgument,
    });
    if (arg != .str or arg.str == null) return error.InvalidArgument;
    var buf: [Hio.size * 2]u8 = undefined;
    if (spec.verb == 'H') return spec.field.fmtstrcpy(out, encodeHtml(&buf, arg.str.?));
    var url = Io.Writer.fixed(&buf);
    try hurlfmt(&url, arg.str.?);
    try spec.field.fmtstrcpy(out, url.buffered());
}

fn escapeDiagnostic(out: *Io.Writer, s: Str) !void {
    var rest = s;
    while (utf.decode(rest)) |r| {
        if (r.value == 0) break;
        const name = if (r.value < 256) httpName(r.value) else null;
        if (name) |entity| try out.writeAll(entity) else try utf.write(out, r.value);
        rest = rest[r.width..];
    }
}
/// The original hparsequery prepends pairs to a list, so later keys come first.
pub fn hparsequery(a: Alloc, source: Str) ![]Query {
    const search = std.mem.sliceTo(source, 0);
    const begin = if (std.mem.findScalarLast(u8, search, '?')) |i| i + 1 else 0;
    const text = try a.dupe(u8, search[begin..]);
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
    const result = try pairs.toOwnedSlice(a);
    linkNodes(Query, result);
    return result;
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
pub const MimeLexer = struct {
    rest: Str,
    buf: [32 * 1024]u8 = undefined,
    used: usize = 0,

    pub fn peek(l: *MimeLexer) u8 {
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

    pub fn take(l: *MimeLexer, c: u8) bool {
        if (c == 0 or l.peek() != c) return false;
        l.rest = l.rest[1..];
        return true;
    }

    pub fn word(l: *MimeLexer, allow_quote: bool) ?Str {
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
    if (std.ascii.startsWithIgnoreCase(s, "nan")) return std.math.nan(f32);
    var end: usize = 0;
    if (end < s.len and (s[end] == '-' or s[end] == '+')) end += 1;
    if (std.ascii.startsWithIgnoreCase(s[end..], "inf"))
        return if (s[0] == '-') -std.math.inf(f32) else std.math.inf(f32);
    while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
    if (end < s.len and s[end] == '.') {
        end += 1;
        while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
        if (end < s.len and s[end] == '.') {
            // lib9 strtod resets its decimal point before stopping here.
            var n: f64 = 0;
            for (s[0..end]) |c| {
                if (std.ascii.isDigit(c)) n = n * 10 + @as(f64, @floatFromInt(c - '0'));
            }
            return @floatCast(if (s[0] == '-') -n else n);
        }
    }
    if (end < s.len and (s[end] == 'e' or s[end] == 'E')) {
        var pos = end + 1;
        if (pos < s.len and (s[pos] == '-' or s[pos] == '+')) pos += 1;
        if (pos < s.len and std.ascii.isDigit(s[pos])) {
            while (pos < s.len and std.ascii.isDigit(s[pos])) pos += 1;
            end = pos;
        }
    }
    return @floatCast(std.fmt.parseFloat(f64, s[0..end]) catch 0);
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
            const key = l.word(false) orelse {
                // mimeok consumes one non-word token after a semicolon.
                if (l.peek() == '"') {
                    _ = l.word(true);
                } else if (l.rest.len != 0) l.rest = l.rest[1..];
                continue;
            };
            // Once a key was read, a missing '=' or value ends the
            // entire list, even when the next token is a comma.
            const value = (if (l.take('=')) l.word(true) else null) orelse {
                l.rest = "";
                break;
            };
            if (std.mem.eql(u8, key, "q")) rule.q = parameterNumber(value);
            if (std.mem.eql(u8, key, "mxb")) {
                const n = parameterNumber(value);
                rule.mxb = if (n >= -2147483648.0 and n < 2147483648.0) @intFromFloat(n) else std.math.minInt(i32);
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

/// Prepend the entries of an Accept-family field into the request arena.
pub fn hparseaccept(alloc: Alloc, head: *?*HContent, value: Str, multipart: bool) !void {
    var parser = AcceptParser{ .lex = .{ .rest = value }, .multipart = multipart };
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
            try hparseaccept(alloc, head, field.value, head == &h.oktype);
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
    try successPrefix(out, stamp, connectionLine(req));
}

fn successPrefix(out: *Io.Writer, stamp: u32, connection: Str) !void {
    try out.writeAll("HTTP/1.1 200 OK\r\nServer: Plan9\r\nDate: ");
    try hdatefmt(out, stamp);
    try out.writeAll("\r\n");
    try out.writeAll(connection);
}

/// Codes and messages from libhttpd/fail.c. HOK is a success sentinel,
/// handled by hokheaders instead of the diagnostic formatter.
pub const HReason = enum(u8) {
    HInternal,
    HTempFail,
    HUnimp,
    HBadReq,
    HBadSearch,
    HNotFound,
    HUnauth,
    HSyntax,
    HNoSearch,
    HNoData,
    HExpectFail,
    HUnkVers,
    HBadCont,
    HOK,
};

const Diagnostic = struct { status: Str, title: Str, message: Str };
const diagnostics = [_]Diagnostic{
    .{ .status = "500 Internal Error", .title = "Internal Error", .message = "This server could not process your request due to an internal error." },
    .{ .status = "500 Internal Error", .title = "Temporary Failure", .message = "The object %s is currently inaccessible.<p>Please try again later." },
    .{ .status = "501 Not implemented", .title = "Command not implemented", .message = "This server does not implement the %s command." },
    .{ .status = "400 Bad Request", .title = "Strange Request", .message = "Your client sent a query that this server could not understand." },
    .{ .status = "400 Bad Request", .title = "Inapplicable Search", .message = "Your client sent a search that cannot be applied to %s." },
    .{ .status = "404 Not Found", .title = "Object not found", .message = "The object %s does not exist on this server." },
    .{ .status = "403 Forbidden", .title = "Forbidden", .message = "You are not allowed to see the object %s." },
    .{ .status = "400 Bad Request", .title = "Garbled Syntax", .message = "Your client sent a query with incoherent syntax." },
    .{ .status = "403 Forbidden", .title = "Search not supported", .message = "The object %s does not support the search command." },
    .{ .status = "403 Forbidden", .title = "No data supplied", .message = "Search or forms data must be supplied to %s." },
    .{ .status = "403 Expectation Failed", .title = "Expectation Failed", .message = "This server does not support some of your request's expectations." },
    .{ .status = "501 Not Implemented", .title = "Unknown http version", .message = "This server does not know how to respond to http version %s." },
    .{ .status = "501 Not Implemented", .title = "Impossible format", .message = "This server cannot produce %s in any of the formats your client accepts." },
};

const keep_alive_header = "Connection: Keep-Alive\r\n";

fn connectionLine(req: ?*const Request) Str {
    if (req) |r| {
        const close = if (r.server.reader.state == .received_head) connectionToken(r, "close") else !r.head.keep_alive;
        if (close) return "Connection: close\r\n";
        if (http11(r)) return "";
    }
    return keep_alive_header;
}

// snprint leaves room for a terminating NUL and writes whole runes only.
fn truncatedBody(writer: *Io.Writer) Str {
    const bytes = writer.buffered();
    var start = bytes.len - 1;
    while (start != 0 and bytes[start] & 0xc0 == 0x80) start -= 1;
    return if (utf.fullrune(bytes[start..])) bytes else bytes[0..start];
}

fn failureBody(buf: *[Hio.size - 1]u8, diagnostic: Diagnostic, detail: Str) Str {
    var w = Io.Writer.fixed(buf);
    const parts = std.mem.cut(u8, diagnostic.message, "%s") orelse .{ diagnostic.message, "" };
    const arg = if (parts[0].len == diagnostic.message.len) "" else std.mem.sliceTo(detail, 0);
    w.print("<head><title>{s}</title></head>\n<body><h1>{s}</h1>\n{s}{s}{s}</body>\n", .{
        diagnostic.title, diagnostic.title, parts[0], arg, parts[1],
    }) catch return truncatedBody(&w);
    return w.buffered();
}

/// Write a complete Plan 9 error reply to a raw response stream. Like the
/// reference %s, detail is inserted verbatim. Escape untrusted text first.
/// Pass null when the request line could not be parsed.
pub fn hfail(out: *Io.Writer, req: ?*const Request, stamp: u32, reason: HReason, detail: Str) !void {
    try failureReply(out, stamp, reason, detail, connectionLine(req), req != null and req.?.head.method == .HEAD);
}

fn failureReply(out: *Io.Writer, stamp: u32, reason: HReason, detail: Str, connection: Str, head_only: bool) !void {
    if (reason == .HOK) return error.NotFailure;
    const diagnostic = diagnostics[@backingInt(reason)];
    var buf: [Hio.size - 1]u8 = undefined;
    const body = failureBody(&buf, diagnostic, detail);
    try out.print("HTTP/1.1 {s}\r\nDate: ", .{diagnostic.status});
    try hdatefmt(out, stamp);
    try out.print("\r\nServer: Plan9\r\nContent-Type: text/html\r\nContent-Length: {d}\r\n", .{body.len});
    try out.writeAll(connection);
    try out.writeAll("\r\n");
    if (!head_only) try out.writeAll(body);
    try out.flush();
}

const weekdays = [_]Str{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

pub fn hdatefmt(out: *Io.Writer, stamp: u64) !void {
    const d = calendar.Civil.fromSeconds(std.math.cast(i64, stamp) orelse return error.InvalidDate, .{});
    try out.print("{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        weekdays[d.weekday][0..3], d.day,                       calendar.months[d.month - 1][0..3], d.year,
        d.time.getHoursIntoDay(),  d.time.getMinutesIntoHour(), d.time.getSecondsIntoMinute(),
    });
}

const DateParser = struct {
    rest: Str,

    fn word(p: *DateParser) Str {
        while (p.rest.len != 0 and !std.ascii.isAlphanumeric(p.rest[0])) p.rest = p.rest[1..];
        const start = p.rest;
        while (p.rest.len != 0 and std.ascii.isAlphabetic(p.rest[0])) p.rest = p.rest[1..];
        return start[0 .. start.len - p.rest.len];
    }

    fn number(p: *DateParser, max: i32) !i32 {
        while (p.rest.len != 0 and !std.ascii.isDigit(p.rest[0])) p.rest = p.rest[1..];
        if (p.rest.len == 0) return error.InvalidDate;
        var n: i32 = 0;
        while (p.rest.len != 0 and std.ascii.isDigit(p.rest[0])) : (p.rest = p.rest[1..])
            n = n *% 10 +% (p.rest[0] - '0');
        if (n < 0 or n > max) return error.InvalidDate;
        return n;
    }

    fn year(p: *DateParser) !i32 {
        const y = try p.number(std.math.maxInt(i32));
        if (y >= 1970) return y - 1900;
        if (y >= 70 and y <= 99) return y;
        return error.InvalidDate;
    }

    fn month(name: Str) ?i32 {
        for (calendar.months, 0..) |m, i| {
            if (eq(m[0..3], name)) return @intCast(i);
        }
        return null;
    }
};

fn parseDate(s: Str) !u64 {
    var p = DateParser{ .rest = std.mem.sliceTo(s, 0) };
    const wd = p.word();
    for (weekdays) |day| {
        if (eq(day, wd) or eq(day[0..3], wd)) break;
    } else return error.InvalidDate;
    const first_month = DateParser.month(p.word());
    var tm = calendar.Tm{};
    tm.mday = try p.number(31);
    if (tm.mday == 0) return error.InvalidDate;
    tm.mon = first_month orelse DateParser.month(p.word()) orelse return error.InvalidDate;
    if (first_month == null) tm.year = try p.year();
    tm.hour = try p.number(23);
    tm.min = try p.number(59);
    tm.sec = try p.number(59);
    if (first_month != null) {
        tm.year = try p.year();
    } else if (!std.ascii.startsWithIgnoreCase(p.word(), "gmt")) return error.InvalidDate;
    // date.c accepts days 1..31 and lets tm2sec normalize month overflow.
    // A GMT conversion does not consult the local zone or perform I/O.
    return @intCast(try calendar.tm2sec(Io.failing, null, tm));
}

/// Checked timestamp for callers using 32-bit file metadata.
pub fn date(s: Str) !u32 {
    return std.math.cast(u32, try parseDate(s)) orelse error.InvalidDate;
}

pub fn hdate2sec(s: Str) u64 {
    return parseDate(s) catch 0;
}

pub fn header(req: *const Request, name: Str) ?Str {
    var it = req.iterateHeaders();
    while (it.next()) |field| if (eq(name, field.name)) return field.value;
    return null;
}
pub fn http11(req: *const Request) bool {
    return req.head.version == .@"HTTP/1.1";
}

const legacy_headers = @import("httpheaders.zig");
pub const HttpHead = legacy_headers.HttpHead;
pub const HRange = legacy_headers.HRange;
pub const HETag = legacy_headers.HETag;
pub const HFields = legacy_headers.HFields;
pub const hbuflen = Hio.bufLen;

/// Bind a parsed Transfer-Encoding field to a bounded stream. hbodypush
/// accepts only one coding without parameters, or no field at all.
pub fn hbodypush(in: *Hio, len: u64, transfer: []const HFields) !Hio {
    if (in.state != .read) return error.InvalidState;
    if (transfer.len > 1 or (transfer.len == 1 and (transfer[0].params.len != 0 or transfer[0].next != null)))
        return error.UnsupportedEncoding;
    const count = if (len == std.math.maxInt(u64)) std.math.maxInt(usize) else std.math.cast(usize, len) orelse return error.BodyTooLarge;
    return in.bodyPush(count, if (transfer.len == 0) null else transfer[0].s);
}

// Keep the diagnostic alongside the wire reply. Several distinct reasons
// share an HTTP status, so the status alone cannot supply a log message.
const ParserReply = struct {
    out: *Io.Writer,
    stamp: u32,
    reason: ?HReason = null,

    fn fail(r: *ParserReply, reason: HReason, detail: Str, connection: Str, head_only: bool) !void {
        try failureReply(r.out, r.stamp, reason, detail, connection, head_only);
        r.reason = reason;
    }
};

/// Parse non-credential fields into the request arena. HTTP/0.9 has
/// no header block. The caller supplies the domain for hostless clients.
pub fn hparseheaders(req: *HttpReq, in: *Hio, out: *Io.Writer, stamp: u32, domain: ?Str) !HttpHead {
    var head = HttpHead{};
    var reply = ParserReply{ .out = out, .stamp = stamp };
    try parseHeadersInto(&head, req, in, &reply, domain);
    return head;
}

fn parseHeadersInto(head: *HttpHead, req: *HttpReq, in: *Hio, reply: *ParserReply, domain: ?Str) !void {
    const a = req.arena.allocator();
    if (req.vermaj == 0) {
        head.host = if (domain) |d| try a.dupe(u8, d) else null;
        return;
    }
    var buf: [Hio.size]u8 = undefined;
    if (req.line.len >= buf.len) return error.HeaderTooLong;
    const raw = try hgethead(in, buf[req.line.len..], true);
    head.* = legacy_headers.parse(a, buf[req.line.len..][0..raw.len], req.isHttp11()) catch |err| switch (err) {
        error.HeaderSyntax => {
            head.closeit = true;
            try reply.fail(.HSyntax, "", "Connection: close\r\n", std.mem.eql(u8, req.meth, "HEAD"));
            return error.InvalidRequest;
        },
        else => return err,
    };
    if (req.isHttp11()) {
        if (head.host == null) {
            try reply.fail(.HBadReq, "", if (head.closeit) "Connection: close\r\n" else "", std.mem.eql(u8, req.meth, "HEAD"));
            return error.InvalidRequest;
        }
        if (req.urihost) |host| head.host = host;
    } else if (domain) |d| {
        if (head.host == null) head.host = try a.dupe(u8, d);
    }
}

/// Legacy libhttpd connection over borrowed streams. Request allocations
/// and header fields live until cleanup. The streams outlive all requests.
pub const HConnect = struct {
    /// Client context and optional reply logger survive request cleanup.
    /// The formatted message is borrowed only for the duration of the call.
    private: ?*anyopaque = null,
    replog: ?*const fn (*HConnect, Str) void = null,
    allocator: Alloc,
    hin: Hio,
    hout: Hio,
    req: ?HttpReq = null,
    head: HttpHead = .{},
    reqtime: u32 = 0,
    domain: ?Str = null,

    pub fn init(a: Alloc, in: *Io.Reader, out: *Io.Writer) HConnect {
        var hout = Hio.writer(out);
        hout.registry = &httpFormats;
        return .{ .allocator = a, .hin = Hio.reader(in), .hout = hout };
    }

    pub fn deinit(c: *HConnect) void {
        c.cleanup() catch {};
        c.* = undefined;
    }

    /// Flush pending bytes and the final chunk before reusing the
    /// connection. Release the request even if the transport failed.
    pub fn cleanup(c: *HConnect) !void {
        defer {
            if (c.req) |*r| r.deinit();
            c.req = null;
            c.head = .{};
        }
        try c.hout.xferenc(false);
    }

    fn send(c: *HConnect, reply: Str, comptime format: Str, args: anytype) !void {
        _ = try c.hout.write(reply);
        if (c.replog) |log| {
            // As in libhttpd, log after writing and before the final flush.
            // Logging allocation failure must not suppress an HTTP response.
            const msg = std.fmt.allocPrint(c.allocator, format, args) catch return c.hout.flush();
            defer c.allocator.free(msg);
            log(c, msg);
        }
        try c.hout.flush();
    }

    fn sendFailure(c: *HConnect, reply: Str, reason: HReason) !void {
        const d = diagnostics[@backingInt(reason)];
        try c.send(reply, "Reply: {s}\nReason: {s}\n", .{ d.status, d.title });
    }

    pub fn parseReq(c: *HConnect, stamp: u32) !void {
        if (c.req != null) {
            try c.fail(.HInternal, "");
            return error.RequestActive;
        }
        c.reqtime = stamp;
        var reply = Io.Writer.Allocating.init(c.allocator);
        defer reply.deinit();
        var parsed = ParserReply{ .out = &reply.writer, .stamp = stamp };
        c.req = parseRequest(c.allocator, &c.hin, &parsed) catch |err| {
            if (parsed.reason) |reason| try c.sendFailure(reply.written(), reason);
            return err;
        };
    }

    pub fn parseHeaders(c: *HConnect) !void {
        const req = if (c.req) |*r| r else return error.NoRequest;
        var reply = Io.Writer.Allocating.init(c.allocator);
        defer reply.deinit();
        var parsed = ParserReply{ .out = &reply.writer, .stamp = c.reqtime };
        parseHeadersInto(&c.head, req, &c.hin, &parsed, c.domain) catch |err| {
            if (parsed.reason) |reason| try c.sendFailure(reply.written(), reason);
            return err;
        };
    }

    /// Consume the returned body before parsing the next request.
    pub fn body(c: *HConnect) !Hio {
        if (c.req == null) return error.NoRequest;
        return hbodypush(&c.hin, c.head.contlen, c.head.transenc);
    }

    fn connection(c: *const HConnect) Str {
        if (c.head.closeit) return "Connection: close\r\n";
        return if (c.req.?.isHttp11()) "" else keep_alive_header;
    }

    pub fn okHeaders(c: *HConnect) !void {
        if (c.req == null) return error.NoRequest;
        var buf: [160]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try successPrefix(&out, c.reqtime, c.connection());
        _ = try c.hout.write(out.buffered());
    }

    pub fn fail(c: *HConnect, reason: HReason, detail: Str) !void {
        const req = if (c.req) |*r| r else return error.NoRequest;
        var reply = Io.Writer.Allocating.init(c.allocator);
        defer reply.deinit();
        try failureReply(&reply.writer, c.reqtime, reason, detail, c.connection(), std.mem.eql(u8, req.meth, "HEAD"));
        try c.sendFailure(reply.written(), reason);
    }

    pub fn redirected(c: *HConnect, how: Str, uri: Str) !void {
        const req = if (c.req) |*r| r else return error.NoRequest;
        if (std.mem.findAny(u8, how, "\r\n") != null) return error.InvalidStatus;
        var buf: [Hio.size - 1]u8 = undefined;
        const reply = try redirectFrom(c.allocator, c.head.host orelse "", req.uri, uri, &buf);
        defer c.allocator.free(reply.location);
        var out = Io.Writer.Allocating.init(c.allocator);
        defer out.deinit();
        try redirectReply(&out.writer, c.reqtime, how, reply, c.connection(), std.mem.eql(u8, req.meth, "HEAD"));
        try c.send(out.written(), "Reply: {s}\nRedirect: {s}\n", .{ how, reply.location });
    }

    pub fn moved(c: *HConnect, uri: Str) !void {
        return c.redirected("301 Moved Permanently", uri);
    }

    pub fn unallowed(c: *HConnect, allowed: Str) !void {
        const req = if (c.req) |*r| r else return error.NoRequest;
        if (std.mem.findAny(u8, allowed, "\r\n") != null) return error.InvalidMethod;
        var buf: [Hio.size - 1]u8 = undefined;
        const html = methodBody(&buf, req.meth, req.uri);
        var out = Io.Writer.Allocating.init(c.allocator);
        defer out.deinit();
        try out.writer.writeAll("HTTP/1.1 405 Method Not Allowed\r\nDate: ");
        try hdatefmt(&out.writer, c.reqtime);
        try out.writer.print("\r\nServer: Plan9\r\nContent-Type: text/html\r\nAllow: {s}\r\nContent-Length: {d}\r\n{s}\r\n", .{ allowed, html.len, c.connection() });
        if (!std.mem.eql(u8, req.meth, "HEAD")) try out.writer.writeAll(html);
        try c.send(out.written(), "Reply: 405 Method Not Allowed\nReason: Method Not Allowed\n", .{});
    }

    pub fn requestAllocator(c: *HConnect) !Alloc {
        return if (c.req) |*req| req.arena.allocator() else error.NoRequest;
    }
};

pub const hreqcleanup = HConnect.cleanup;

pub fn halloc(c: *HConnect, n: usize) ![]u8 {
    const buf = try (try c.requestAllocator()).alloc(u8, n);
    @memset(buf, 0);
    return buf;
}

pub fn hstrdup(c: *HConnect, s: Str) ![:0]u8 {
    return (try c.requestAllocator()).dupeSentinel(u8, std.mem.sliceTo(s, 0), 0);
}

pub fn hlower(s: []u8) []u8 {
    for (s) |*ch| {
        if (ch.* == 0) break;
        ch.* = std.ascii.toLower(ch.*);
    }
    return s;
}

/// Construct linked query pairs in the active request arena. Strings are
/// borrowed, as in hmkspairs. Use hstrdup for request-owned copies.
pub fn hmkspairs(c: *HConnect, key: Str, value: Str, next: ?*HSPairs) !*HSPairs {
    const node = try (try c.requestAllocator()).create(HSPairs);
    node.* = .{ .key = key, .value = value, .next = next };
    return node;
}

/// Keep the parameter slice used by the header parser. A linked parameter
/// list may be passed as first[0..1] and traversed through its next links.
pub fn hmkhfields(c: *HConnect, name: Str, params: []const HSPairs, next: ?*HFields) !*HFields {
    const node = try (try c.requestAllocator()).create(HFields);
    node.* = .{ .s = name, .params = params, .next = next };
    return node;
}

fn reverseNodes(comptime T: type, first: ?*T) ?*T {
    var result: ?*T = null;
    var node = first;
    while (node) |current| {
        node = current.next;
        current.next = result;
        result = current;
    }
    return result;
}

pub fn hrevspairs(first: ?*HSPairs) ?*HSPairs {
    return reverseNodes(HSPairs, first);
}

pub fn hrevhfields(first: ?*HFields) ?*HFields {
    return reverseNodes(HFields, first);
}

// Finalize next pointers only after the slice has stopped growing.
pub fn linkNodes(comptime T: type, nodes: []T) void {
    for (nodes, 0..) |*node, i| node.next = if (i + 1 < nodes.len) &nodes[i + 1] else null;
}

/// Plan 9 multipart boundary spelling and seed. The generator is local to
/// the call, so concurrent connections do not reseed one another.
pub fn hmkmimeboundary(c: *HConnect, io: Io) ![:0]u8 {
    const pid = switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux => std.os.linux.getpid(),
        else => std.c.getpid(),
    };
    return mimeBoundaryAt(c, Io.Timestamp.now(io, .real).toSeconds(), @intCast(pid));
}

fn mimeBoundaryAt(c: *HConnect, seconds: i64, pid: u32) ![:0]u8 {
    var generator = @import("lrand.zig").init((seconds << 16) | @as(i64, pid));
    var buf: [31]u8 = undefined;
    @memcpy(buf[0..5], "upas-");
    for (buf[5..]) |*ch| {
        // lib9 nrand(26) rejects values through MASK % 26 inclusive.
        var n = generator.next();
        while (n <= 0x7fffffff % 26) n = generator.next();
        ch.* = 'a' + @as(u8, @intCast(n % 26));
    }
    return hstrdup(c, &buf);
}

/// Legacy libhttpd request state. Owns the original line and decoded fields.
pub const HttpReq = struct {
    arena: std.heap.ArenaAllocator,
    line: Str,
    meth: Str = "",
    uri: Str = "",
    urihost: ?Str = null,
    search: ?Str = null,
    searchpairs: []const Query = &.{},
    vermaj: i32 = 0,
    vermin: i32 = 0,

    pub fn deinit(req: *HttpReq) void {
        req.arena.deinit();
        req.* = undefined;
    }

    pub fn isHttp11(req: *const HttpReq) bool {
        return req.vermaj > 1 or (req.vermaj == 1 and req.vermin > 0);
    }

    fn reject(req: *HttpReq, reply: *ParserReply, reason: HReason, detail: Str) !HttpReq {
        var escaped = Io.Writer.Allocating.init(req.arena.allocator());
        defer escaped.deinit();
        try escapeDiagnostic(&escaped.writer, detail);
        try reply.fail(reason, escaped.written(), if (req.isHttp11()) "" else keep_alive_header, std.mem.eql(u8, req.meth, "HEAD"));
        return error.InvalidRequest;
    }
};

/// Read one request line or the remaining header block through its blank
/// line. Pass the unused part of the header log to retain the shared limit.
pub fn hgethead(in: *Hio, buf: []u8, many: bool) !Str {
    var start: usize = 0;
    for (buf[0..@min(buf.len, Hio.size)], 0..) |*byte, i| {
        byte.* = in.getc() orelse {
            if (in.isError()) return error.ReadFailed;
            return if (i == 0) error.EndOfStream else error.Truncated;
        };
        if (byte.* != '\n') continue;
        if (!many or i == start or (i == start + 1 and buf[start] == '\r')) return buf[0 .. i + 1];
        start = i + 1;
    }
    return error.HeaderTooLong;
}

// strtoul consumes a decimal prefix, leaving the unparsed suffix for the
// original version diagnostic. The stored version numbers are C ints.
fn versionNumber(rest: *Str) i32 {
    var s = rest.*;
    const negative = std.mem.startsWith(u8, s, "-");
    if (negative or std.mem.startsWith(u8, s, "+")) s = s[1..];
    var n: u64 = 0;
    var overflow = false;
    const initial = s.len;
    while (s.len != 0 and std.ascii.isDigit(s[0])) : (s = s[1..]) {
        const digit = s[0] - '0';
        if (n > (std.math.maxInt(u64) - @as(u64, digit)) / 10) overflow = true;
        n = n *% 10 +% digit;
    }
    if (s.len == initial) return 0;
    rest.* = s;
    if (overflow) return -1;
    return @bitCast(@as(u32, @truncate(if (negative) 0 -% n else n)));
}

/// Parse one Plan 9 request line without consuming any headers or body.
/// On a syntax failure the diagnostic is written to out before returning
/// InvalidRequest. The Hio source controls blocking and timeouts.
pub fn hparsereq(a: Alloc, in: *Hio, out: *Io.Writer, stamp: u32) !HttpReq {
    var reply = ParserReply{ .out = out, .stamp = stamp };
    return parseRequest(a, in, &reply);
}

fn parseRequest(a: Alloc, in: *Hio, reply: *ParserReply) !HttpReq {
    var buf: [Hio.size]u8 = undefined;
    const line = try hgethead(in, &buf, false);
    var req = HttpReq{ .arena = .init(a), .line = undefined };
    errdefer req.deinit();
    const arena = req.arena.allocator();
    req.line = try arena.dupe(u8, line);
    var words = std.mem.tokenizeAny(u8, req.line, " \t\r\n");
    req.meth = std.mem.sliceTo(words.next() orelse return req.reject(reply, .HSyntax, ""), 0);
    const raw = std.mem.sliceTo(words.next() orelse return req.reject(reply, .HSyntax, ""), 0);
    if (raw.len == 0) return req.reject(reply, .HSyntax, "");
    if (words.next()) |word| {
        var version = std.mem.sliceTo(word, 0);
        if (!std.mem.startsWith(u8, version, "HTTP/")) return req.reject(reply, .HUnkVers, version);
        version = version[5..];
        req.vermaj = versionNumber(&version);
        if (req.vermaj != 1 or !std.mem.startsWith(u8, version, ".")) return req.reject(reply, .HUnkVers, version);
        version = version[1..];
        req.vermin = versionNumber(&version);
        if (version.len != 0) return req.reject(reply, .HUnkVers, version);
        if (words.next() != null) return req.reject(reply, .HSyntax, "");
    } else {
        if (!std.mem.eql(u8, req.meth, "GET")) return req.reject(reply, .HUnimp, req.meth);
        req.vermin = 9;
    }
    const target = splitUri(raw, req.isHttp11());
    if (req.isHttp11() and (!std.mem.startsWith(u8, target.path, "/") or std.mem.startsWith(u8, target.path, "//")))
        return req.reject(reply, .HBadReq, "");
    if (target.host) |host| req.urihost = try std.ascii.allocLowerString(arena, host);
    if (std.mem.cutScalar(u8, target.path, '?')) |pair| {
        req.search = pair[1];
        req.searchpairs = try hparsequery(arena, pair[1]);
    }
    req.uri = try absolutePath(arena, target.path);
    return req;
}

const RequestUri = struct { path: Str, host: ?Str = null };

fn requestUri(req: *const Request) !RequestUri {
    // A body reader can invalidate the request strings. Use the retained
    // header buffer only while it still belongs to this request.
    if (req.server.reader.state != .received_head) return .{ .path = "/" };
    const head = try Request.Head.parse(req.head_buffer);
    return splitUri(head.target, http11(req));
}

fn splitUri(raw: Str, modern: bool) RequestUri {
    var target = std.mem.sliceTo(raw, '#');
    if (modern) {
        if (std.ascii.startsWithIgnoreCase(target, "http://")) target = target[5..];
        if (std.mem.startsWith(u8, target, "//")) {
            // parseuri ignores the port of an absolute request URI.
            const end = std.mem.findScalarPos(u8, target, 2, '/') orelse target.len;
            return .{ .path = if (end == target.len) "/" else target[end..], .host = std.mem.sliceTo(target[2..end], ':') };
        }
    }
    return .{ .path = target };
}

fn redirectHost(req: *const Request) !Str {
    if ((try requestUri(req)).host) |host| return host;
    if (req.server.reader.state != .received_head) return "";
    if (!http11(req) and connectionToken(req, "host")) return "";
    var fields = req.iterateHeaders();
    var host: Str = "";
    while (fields.next()) |field| {
        if (eq(field.name, "Host")) host = field.value;
    }
    return host;
}

const Redirect = struct { location: Str, body: Str };

fn redirect(a: Alloc, req: *const Request, uri: Str, buf: *[Hio.size - 1]u8) !Redirect {
    const host = try std.ascii.allocLowerString(a, try redirectHost(req));
    defer a.free(host);
    const path = try diagnosticPath(a, req);
    defer a.free(path);
    return redirectFrom(a, host, path, uri, buf);
}

fn redirectFrom(a: Alloc, host: Str, path: Str, uri: Str, buf: *[Hio.size - 1]u8) !Redirect {
    if (std.mem.findAny(u8, uri, "\r\n") != null) return error.InvalidLocation;
    var location = Io.Writer.Allocating.init(a);
    errdefer location.deinit();
    // redirected.c treats any colon as a complete URI. For a relative
    // destination, normalize only the request path and preserve the suffix.
    const absolute = std.mem.findScalar(u8, uri, ':') != null;
    if (!absolute and host.len != 0) {
        try location.writer.writeAll("http://");
        try hurlfmt(&location.writer, host);
    }
    const start = location.writer.end;
    if (!absolute and !std.mem.startsWith(u8, uri, "/")) {
        const slash = std.mem.findScalarLast(u8, path, '/').?;
        try hurlfmt(&location.writer, path[0 .. slash + 1]);
    }
    _ = try writeUrl(&location.writer, uri, location.writer.end - start);
    var body = Io.Writer.fixed(buf);
    try body.writeAll("<head><title>Redirection</title></head>\r\n<body><h1>Redirection</h1>\r\nYour selection can be found <a href=\"");
    const html = finishLink(&body, location.written()[start..]);
    return .{ .location = try location.toOwnedSlice(), .body = html };
}

// Escape literal quotes without re-encoding percent sequences from %U.
fn finishLink(w: *Io.Writer, encoded: Str) Str {
    var parts = std.mem.splitScalar(u8, encoded, '"');
    while (parts.next()) |part| {
        w.writeAll(part) catch return truncatedBody(w);
        if (parts.peek() != null) w.writeAll("%22") catch return truncatedBody(w);
    }
    w.writeAll("\"> here</a>.<p></body>\r\n") catch return truncatedBody(w);
    return w.buffered();
}

/// Emit the original response bytes on a raw stream, including the caller's
/// status and date. Use hmoved for a 301 managed by std.http.Server.
pub fn hredirected(out: *Io.Writer, req: *const Request, a: Alloc, stamp: u32, how: Str, uri: Str) !void {
    if (std.mem.findAny(u8, how, "\r\n") != null) return error.InvalidStatus;
    var buf: [Hio.size - 1]u8 = undefined;
    const reply = try redirect(a, req, uri, &buf);
    defer a.free(reply.location);
    try redirectReply(out, stamp, how, reply, connectionLine(req), req.head.method == .HEAD);
    try out.flush();
}

fn redirectReply(out: *Io.Writer, stamp: u32, how: Str, reply: Redirect, connection: Str, head_only: bool) !void {
    try out.print("HTTP/1.1 {s}\r\nDate: ", .{how});
    try hdatefmt(out, stamp);
    try out.print("\r\nServer: Plan9\r\nContent-type: text/html\r\nContent-Length: {d}\r\nLocation: {s}\r\n", .{ reply.body.len, reply.location });
    try out.writeAll(connection);
    try out.writeAll("\r\n");
    if (!head_only) try out.writeAll(reply.body);
}

pub fn hmoved(req: *Request, a: Alloc, uri: Str) !void {
    var buf: [Hio.size - 1]u8 = undefined;
    const reply = try redirect(a, req, uri, &buf);
    defer a.free(reply.location);
    try req.respond(reply.body, .{ .status = .moved_permanently, .extra_headers = &.{
        .{ .name = "Location", .value = reply.location },
        .{ .name = "Server", .value = "Plan9" },
        .{ .name = "Content-Type", .value = "text/html" },
    } });
}

// Reproduce the path used in libhttpd's diagnostics. This is a display
// path, never a filesystem authorization check.
fn diagnosticPath(a: Alloc, req: *const Request) !Str {
    return absolutePath(a, (try requestUri(req)).path);
}

fn absolutePath(a: Alloc, target: Str) !Str {
    const decoded = try hurlunesc(a, std.mem.sliceTo(target, '?'));
    defer a.free(decoded);
    const path = decoded[0 .. std.mem.findAny(u8, decoded, "\x60;| ") orelse decoded.len];
    var result = Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    const out = &result.writer;
    try out.writeByte('/');
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            out.end = @max(1, std.mem.findScalarLast(u8, out.buffered(), '/').?);
        } else {
            if (out.end != 1) try out.writeByte('/');
            try out.writeAll(part);
        }
    }
    if (std.mem.startsWith(u8, out.buffered(), "/bin/")) out.end = 1;
    return result.toOwnedSlice();
}

fn methodBody(buf: *[Hio.size - 1]u8, method: Str, path: Str) Str {
    var w = Io.Writer.fixed(buf);
    w.print("<head><title>Method Not Allowed</title></head>\r\n" ++
        "<body><h1>Method Not Allowed</h1>\r\nYou can't {s} on <a href=\"", .{method}) catch return truncatedBody(&w);
    // Keep decoded quotes inside the href attribute.
    var parts = std.mem.splitScalar(u8, path, '"');
    while (parts.next()) |part| {
        hurlfmt(&w, part) catch return truncatedBody(&w);
        if (parts.peek() != null) w.writeAll("%22") catch return truncatedBody(&w);
    }
    w.writeAll("\"> here</a>.<p></body>\r\n") catch return truncatedBody(&w);
    return w.buffered();
}

pub fn hunallowed(req: *Request, allowed: Str) !void {
    if (std.mem.findAny(u8, allowed, "\r\n") != null) return error.InvalidMethod;
    const a = std.heap.page_allocator;
    const path = try diagnosticPath(a, req);
    defer a.free(path);
    var buf: [Hio.size - 1]u8 = undefined;
    const body = methodBody(&buf, @tagName(req.head.method), path);
    try req.respond(body, .{ .status = .method_not_allowed, .extra_headers = &.{
        .{ .name = "Server", .value = "Plan9" },
        .{ .name = "Content-Type", .value = "text/html" },
        .{ .name = "Allow", .value = allowed },
    } });
}
test "HTTP dates parse RFC 1123, RFC 850 and asctime" {
    const t = std.testing;
    for ([_]Str{ "Sun, 06 Nov 1994 08:49:37 GMT", "Sunday, 06-Nov-94 08:49:37 GMT", "Sun Nov  6 08:49:37 1994" }) |s| try t.expectEqual(784111777, hdate2sec(s));
    try t.expectEqual(1740830400, hdate2sec("Sat, 29 Feb 2025 12:00:00 GMT"));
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
    try std.testing.expect(std.mem.find(u8, out.buffered(), "Location: http://local/elsewhere") != null);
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

test "libhttpd failure replies preserve the status, length, and mixed line endings" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET /demo HTTP/1.1\r\nHost: local\r\nConnection: close\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    try hfail(&out, &req, 0, .HNotFound, "/demo");
    try t.expectEqualStrings("HTTP/1.1 404 Not Found\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\n" ++
        "Content-Type: text/html\r\nContent-Length: 132\r\nConnection: close\r\n\r\n" ++
        "<head><title>Object not found</title></head>\n<body><h1>Object not found</h1>\n" ++
        "The object /demo does not exist on this server.</body>\n", out.buffered());
    try t.expectError(error.NotFailure, hfail(&out, &req, 0, .HOK, ""));
}

test "libhttpd HEAD error includes the body length without sending the body" {
    var in = Io.Reader.fixed("HEAD / HTTP/1.0\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    try hfail(&out, &req, 0, .HExpectFail, "");
    try std.testing.expectEqualStrings("HTTP/1.1 403 Expectation Failed\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\n" ++
        "Content-Type: text/html\r\nContent-Length: 154\r\nConnection: Keep-Alive\r\n\r\n", out.buffered());
}

test "libhttpd failure lengths and bounded UTF-8 truncation" {
    var buf: [Hio.size - 1]u8 = undefined;
    for (diagnostics, [_]usize{ 149, 156, 148, 146, 149, 132, 115, 129, 146, 132, 154, 156, 162 }) |diagnostic, len|
        try std.testing.expectEqual(len, failureBody(&buf, diagnostic, "/demo").len);
    const long: [17000][2]u8 = @splat("λ".*);
    const result = failureBody(&buf, diagnostics[@backingInt(HReason.HNotFound)], std.mem.asBytes(&long));
    try std.testing.expectEqual(32766, result.len);
    try std.testing.expect(std.mem.endsWith(u8, result, "λ"));
}

test "libhttpd 405 page links to the normalized request path" {
    const t = std.testing;
    var in = Io.Reader.fixed("POST /a/../caf%C3%A9?q=test HTTP/1.1\r\nHost: local\r\nContent-Length: 0\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    var req = try server.receiveHead();
    try hunallowed(&req, "GET, HEAD");
    const reply = std.mem.cut(u8, out.buffered(), "\r\n\r\n").?;
    try t.expect(std.mem.find(u8, reply[0], "Allow: GET, HEAD") != null);
    try t.expectEqualStrings("<head><title>Method Not Allowed</title></head>\r\n" ++
        "<body><h1>Method Not Allowed</h1>\r\n" ++
        "You can't POST on <a href=\"/caf%e9\"> here</a>.<p></body>\r\n", reply[1]);
}

test "libhttpd method diagnostic keeps decoded quotes inside the link" {
    var buf: [Hio.size - 1]u8 = undefined;
    const body = methodBody(&buf, "POST", "/a\"b");
    try std.testing.expect(std.mem.find(u8, body, "href=\"/a%22b\"") != null);
}

test "libhttpd redirects resolve the request directory and prepend the Host only to Location" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET /dir/../docs/page?a=b HTTP/1.1\r\nHost: ExAmPle.test:8080\r\nConnection: close\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    try t.expectError(error.InvalidStatus, hredirected(&out, &req, t.allocator, 0, "302\r\n", "/"));
    try t.expectError(error.InvalidLocation, hredirected(&out, &req, t.allocator, 0, "302 Found", "a\nb"));
    try hredirected(&out, &req, t.allocator, 0, "302 Found", "next page?x=5%&y=é");
    try t.expectEqualStrings("HTTP/1.1 302 Found\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\n" ++
        "Content-type: text/html\r\nContent-Length: 160\r\nLocation: http://example.test:8080/docs/next%20page?x=5%25&y=%e9\r\nConnection: close\r\n\r\n" ++
        "<head><title>Redirection</title></head>\r\n<body><h1>Redirection</h1>\r\n" ++
        "Your selection can be found <a href=\"/docs/next%20page?x=5%25&y=%e9\"> here</a>.<p></body>\r\n", out.buffered());
}

test "libhttpd HEAD redirect without Host preserves parent components in the destination" {
    var in = Io.Reader.fixed("HEAD /folder/ HTTP/1.0\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    const req = try server.receiveHead();
    try hredirected(&out, &req, std.testing.allocator, 0, "301 Moved Permanently", "../next");
    try std.testing.expectEqualStrings("HTTP/1.1 301 Moved Permanently\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\n" ++
        "Content-type: text/html\r\nContent-Length: 145\r\nLocation: /folder/../next\r\nConnection: Keep-Alive\r\n\r\n", out.buffered());
}

test "libhttpd absolute request host overrides Host and absolute destinations bypass both" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET http://TARGET.example:9000/base/index HTTP/1.1\r\nHost: Host.example:8080\r\n\r\n");
    var buf: [2048]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var server = Server.init(&in, &out);
    var req = try server.receiveHead();
    try hredirected(&out, &req, t.allocator, 0, "301 Moved Permanently", "next");
    try t.expect(std.mem.find(u8, out.buffered(), "Content-Length: 140\r\nLocation: http://target.example/base/next\r\n\r\n") != null);
    out.end = 0;
    try hmoved(&req, t.allocator, "https://Elsewhere.test/x y");
    try t.expect(std.mem.find(u8, out.buffered(), "Location: https://Elsewhere.test/x%20y\r\n") != null);
    try t.expect(std.mem.endsWith(u8, out.buffered(), "href=\"https://Elsewhere.test/x%20y\"> here</a>.<p></body>\r\n"));
}

test "libhttpd URL and body limits truncate separately on an escape boundary" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET / HTTP/1.1\r\nHost: local\r\n\r\n");
    var out = Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    var server = Server.init(&in, &out.writer);
    const req = try server.receiveHead();
    const destination: [30000]u8 = @splat('%');
    try hredirected(&out.writer, &req, t.allocator, 0, "301 Moved Permanently", &destination);
    const reply = std.mem.cut(u8, out.written(), "\r\n\r\n").?;
    const location = std.mem.cut(u8, reply[0], "Location: ").?[1];
    try t.expectEqual(65542, location.len);
    try t.expect(std.mem.endsWith(u8, location, "%25"));
    try t.expectEqual(32767, reply[1].len);
}

test "libhttpd legacy request retains query pairs and leaves headers and body unread" {
    const t = std.testing;
    const line = "GET /dir/../doc/%E9?a+b=1&z=x+y#frag HTTP/1.1\r\n";
    const headers = "Host: local\r\nContent-Length: 1\r\n\r\n";
    var reader = Io.Reader.fixed(line ++ headers ++ "X");
    var io = Hio.reader(&reader);
    var buf: [Hio.size]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var req = try hparsereq(t.allocator, &io, &out, 0);
    defer req.deinit();
    try t.expectEqualStrings(line, req.line);
    try t.expect(req.isHttp11());
    try t.expectEqualStrings("GET", req.meth);
    try t.expectEqualStrings("/doc/é", req.uri);
    try t.expectEqualStrings("a+b=1&z=x+y", req.search.?);
    try t.expectEqualStrings("z", req.searchpairs[0].key);
    try t.expectEqualStrings("x y", req.searchpairs[0].value);
    try t.expectEqualStrings("a b", req.searchpairs[1].key);
    try t.expectEqual(0, out.end);
    try t.expectEqualStrings(headers, try hgethead(&io, buf[req.line.len..], true));
    try t.expectEqual('X', io.getc().?);
    try t.expectError(error.EndOfStream, hparsereq(t.allocator, &io, &out, 0));
}

test "libhttpd legacy request versions and absolute paths" {
    const t = std.testing;
    const cases = [_]struct { Str, i32, i32, Str, ?Str }{
        .{ "GET plain\n", 0, 9, "/plain", null },
        .{ "GET http://EXAMPLE.com:88/a/b/ HTTP/1.4\r\n", 1, 4, "/a/b/", "example.com" },
        .{ "GET /x%+1tail HTTP/1.1\n", 1, 1, "/x", null },
        .{ "GET /a HTTP/1.\n", 1, 0, "/a", null },
        .{ "GET /a HTTP/+1.-3\n", 1, -3, "/a", null },
        .{ "GET //host HTTP/1.1\n", 1, 1, "/", "host" },
        .{ "GET /bin/httpd HTTP/1.0\n", 1, 0, "/", null },
        .{ "GET /x//y HTTP/1.1\n", 1, 1, "/x//y", null },
        .{ "GET /a/%2e%2e/b%3Fm HTTP/1.1\n", 1, 1, "/b?m", null },
        .{ "GET http://Ex:123 HTTP/1.0\n", 1, 0, "/http://Ex:123", null },
    };
    for (cases) |case| {
        var reader = Io.Reader.fixed(case[0]);
        var io = Hio.reader(&reader);
        var out = Io.Writer.fixed(&.{});
        var req = try hparsereq(t.allocator, &io, &out, 0);
        defer req.deinit();
        try t.expectEqual(case[1], req.vermaj);
        try t.expectEqual(case[2], req.vermin);
        try t.expectEqualStrings(case[3], req.uri);
        if (case[4]) |host| try t.expectEqualStrings(host, req.urihost.?) else try t.expect(req.urihost == null);
    }
}

test "libhttpd request line diagnostics preserve version suffixes and HEAD suppression" {
    const t = std.testing;
    const cases = [_]struct { Str, Str, Str }{
        .{ "PUT /x\n", "501 Not implemented", "the PUT command." },
        .{ "GET / HTTP/2.0\n", "501 Not Implemented", "version .0." },
        .{ "GET / HTTP/1.1x\n", "501 Not Implemented", "version x." },
        .{ "GET / HTTP/1.1 b\n", "400 Bad Request", "incoherent syntax." },
        .{ "GET bad HTTP/1.1\n", "400 Bad Request", "could not understand." },
        .{ "GET http://Host//a HTTP/1.1\n", "400 Bad Request", "could not understand." },
        .{ "HEAD / HTTP/2.0\n", "501 Not Implemented", "Content-Length: 153\r\n\r\n" },
    };
    for (cases) |case| {
        var reader = Io.Reader.fixed(case[0]);
        var io = Hio.reader(&reader);
        var buf: [2048]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        try t.expectError(error.InvalidRequest, hparsereq(t.allocator, &io, &out, 0));
        try t.expect(std.mem.startsWith(u8, out.buffered()[9..], case[1]));
        try t.expect(std.mem.find(u8, out.buffered(), case[2]) != null);
        if (case[0][0] == 'H') try t.expect(std.mem.endsWith(u8, out.buffered(), "\r\n\r\n"));
    }
}

test "libhttpd request log rejects oversized and truncated lines" {
    const t = std.testing;
    const long: [Hio.size]u8 = @splat('a');
    var reader = Io.Reader.fixed(&long);
    var io = Hio.reader(&reader);
    var out = Io.Writer.fixed(&.{});
    try t.expectError(error.HeaderTooLong, hparsereq(t.allocator, &io, &out, 0));
    reader = Io.Reader.fixed("GET /");
    io = Hio.reader(&reader);
    try t.expectError(error.Truncated, hparsereq(t.allocator, &io, &out, 0));
}

test "libhttpd legacy folded headers, ranges, entity tags and expectations" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET / HTTP/1.1\r\nHost: ExAmPle.Test:80\r\nUser-Agent: test\r\n  again\r\n" ++
        "Connection: Keep-Alive, close\r\nExpect: foo\r\nFresh: pathstat/8\r\nFresh: have/4\r\n" ++
        "Range: bytes=0-5,,7-, -20\r\nRange: bytes=10-12,16-5\r\nRange: bytes=-\r\n" ++
        "If-Match: \"a\", W/\"b\",*\r\nIf-None-Match: \"c\"\r\nIf-Range: W/\"r\"\r\n" ++
        "If-Modified-Since: Sun, 06 Nov 1994 08:49:37 GMT\r\nTransfer-Encoding: gzip, chunked\r\n\r\nX");
    var io = Hio.reader(&reader);
    var out = Io.Writer.fixed(&.{});
    var req = try hparsereq(t.allocator, &io, &out, 0);
    defer req.deinit();
    const head = try hparseheaders(&req, &io, &out, 0, null);
    try t.expectEqualStrings("example.test:80", head.host.?);
    try t.expectEqualStrings(" test  again", head.client.?);
    try t.expect(head.closeit and head.persist and head.expectcont and head.expectother);
    try t.expectEqual(8, head.fresh_thresh);
    try t.expectEqual(4, head.fresh_have);
    try t.expectEqual(784111777, head.ifmodsince);
    try t.expectEqual(4, head.range.len);
    for (head.range, [_]u64{ 0, 7, 0, 0 }, [_]u64{ 5, std.math.maxInt(u64), 20, std.math.maxInt(u64) }, 0..) |r, start, stop, i| {
        try t.expectEqual(start, r.start);
        try t.expectEqual(stop, r.stop);
        try t.expectEqual(i >= 2, r.suffix);
    }
    try t.expectEqualStrings("*", head.ifmatch.?.etag);
    try t.expect(head.ifmatch.?.next.?.weak);
    try t.expectEqualStrings("b", head.ifmatch.?.next.?.etag);
    try t.expectEqualStrings("a", head.ifmatch.?.next.?.next.?.etag);
    try t.expectEqualStrings("c", head.ifnomatch.?.etag);
    try t.expect(head.ifrangeetag.?.weak);
    try t.expectEqualStrings("r", head.ifrangeetag.?.etag);
    try t.expectEqualStrings("gzip", head.transenc[0].s);
    try t.expectEqualStrings("chunked", head.transenc[1].s);
    try t.expectEqual('X', io.getc().?);
}

test "libhttpd header exclusions, invalid ranges and legacy decimal saturation" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET / HTTP/1.0\r\nUser-Agent: abc\r\nConnection: User-Agent\r\nTransfer-Encoding: one; abc=foo, two\r\nContent-Length: 4294967296\r\nRange: bytes=4294967300-\r\nRange: bytes=10-9,11-12\r\n\r\n");
    var io = Hio.reader(&reader);
    var out = Io.Writer.fixed(&.{});
    var req = try hparsereq(t.allocator, &io, &out, 0);
    defer req.deinit();
    const head = try hparseheaders(&req, &io, &out, 0, "default.test");
    try t.expectEqualStrings("default.test", head.host.?);
    try t.expect(head.client == null);
    try t.expectEqual(4294967295, head.contlen);
    try t.expectEqual(1, head.range.len);
    try t.expectEqual(4294967295, head.range[0].start);
    try t.expectEqual(1, head.transenc.len);
    try t.expectEqualStrings("one", head.transenc[0].s);
    try t.expectEqual(0, head.transenc[0].params.len);
}

test "libhttpd absolute URI host, transfer field parameters and date validation" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET http://target.test/path HTTP/1.1\r\nHost: other.test\r\n" ++
        "Transfer-Encoding: one; k \"v\", two\r\nIf-Range: Sun, 06 Nov 1994 08:49:37 GMT\r\n" ++
        "If-Unmodified-Since: Sun, 06 Nov 1994 08:49:37 GMT\r\nExpect: 100-continue\r\n" ++
        "Accept: text/plain\r\nAccept: image/*;mxb=6\r\nAccept-Encoding: gzip\r\n\r\n");
    var io = Hio.reader(&reader);
    var out = Io.Writer.fixed(&.{});
    var req = try hparsereq(t.allocator, &io, &out, 0);
    defer req.deinit();
    const head = try hparseheaders(&req, &io, &out, 0, null);
    try t.expectEqualStrings("target.test", head.host.?);
    try t.expectEqual(784111777, head.ifrangedate);
    try t.expectEqual(784111777, head.ifunmodsince);
    try t.expect(head.expectcont and !head.expectother);
    try t.expectEqualStrings("image", head.oktype.?.generic);
    try t.expectEqual(6, head.oktype.?.mxb);
    try t.expectEqualStrings("text", head.oktype.?.next.?.generic);
    try t.expectEqualStrings("gzip", head.okencode.?.generic);
    try t.expectEqualStrings("one", head.transenc[0].s);
    try t.expectEqualStrings("k", head.transenc[0].params[0].key);
    try t.expectEqualStrings("v", head.transenc[0].params[0].value);
    try t.expectEqualStrings("two", head.transenc[1].s);
}

test "libhttpd HTTP 0.9 leaves next bytes untouched and HTTP 1.1 requires Host" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET /\r\nGET / HTTP/1.1\r\nConnection: close\r\n\r\n");
    var io = Hio.reader(&reader);
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var old = try hparsereq(t.allocator, &io, &out, 0);
    defer old.deinit();
    const head = try hparseheaders(&old, &io, &out, 0, "default.test");
    try t.expectEqualStrings("default.test", head.host.?);
    var req = try hparsereq(t.allocator, &io, &out, 0);
    defer req.deinit();
    try t.expectError(error.InvalidRequest, hparseheaders(&req, &io, &out, 0, "default.test"));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "HTTP/1.1 400 Bad Request\r\n"));
    try t.expect(std.mem.find(u8, out.buffered(), "Content-Length: 146\r\nConnection: close\r\n\r\n") != null);
}

test "libhttpd HTTP/1.0 Connection reparse follows the final recognized field token" {
    const t = std.testing;
    const cases = [_]struct { Str, Str, bool }{
        .{ "Host: local\nConnection: Host, User-Agent\nUser-Agent: name", "local", false },
        .{ "Host: local\nConnection: User-Agent, Host\nUser-Agent: name", "default.test", false },
        .{ "Host: local\nConnection: Host, Host\nHost: later", "local", false },
        .{ "Host: local\nConnection: Host, close", "default.test", true },
        .{ "Host: local\nConnection: Connection, close", "local", false },
        .{ "Host: local\nConnection: Host, User-Agent\nContent-Length: 22\nConnection: Content-Length", "default.test", false },
        .{ "Host: local\nConnection: Host, User-Agent\nConnection: close", "local", true },
        .{ "Host (comment): LOCAL\nConnection: Range\nRange: {not-a-range}", "local", false },
    };
    for (cases) |case| {
        const raw = try std.mem.concat(t.allocator, u8, &.{ "GET / HTTP/1.0\nRange: bytes=0-2\n", case[0], "\n\n" });
        defer t.allocator.free(raw);
        var reader = Io.Reader.fixed(raw);
        var io = Hio.reader(&reader);
        var out = Io.Writer.fixed(&.{});
        var req = try hparsereq(t.allocator, &io, &out, 0);
        defer req.deinit();
        const head = try hparseheaders(&req, &io, &out, 0, "default.test");
        try t.expectEqualStrings(case[1], head.host.?);
        try t.expectEqual(case[2], head.closeit);
        try t.expect(head.client == null);
        try t.expectEqual(0, head.contlen);
        try t.expectEqual(@as(usize, if (std.mem.find(u8, case[0], "Connection: Range") == null) 1 else 0), head.range.len);
    }
}

test "libhttpd invalid header tokens close the connection with a syntax diagnostic" {
    const t = std.testing;
    for ([_]Str{
        "GET / HTTP/1.1\nHost: local\nRange: bytes={x}\n\n",
        "HEAD / HTTP/1.1\nHost: local\nRange: bytes={x}\n\n",
        "GET / HTTP/1.0\nRange: {not-a-range}\nConnection: Range\n\n",
        "GET / HTTP/1.0\nX{a}: value\n\n",
        "GET / HTTP/1.0\nRange: bytes=0-2\x01\n\n",
        "GET / HTTP/1.0\nContent-Length: 25 {suffix}\n\n",
    }) |raw| {
        var reader = Io.Reader.fixed(raw);
        var io = Hio.reader(&reader);
        var buf: [1024]u8 = undefined;
        var out = Io.Writer.fixed(&buf);
        var req = try hparsereq(t.allocator, &io, &out, 0);
        defer req.deinit();
        try t.expectError(error.InvalidRequest, hparseheaders(&req, &io, &out, 0, null));
        const expected = "HTTP/1.1 400 Bad Request\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\nContent-Type: text/html\r\nContent-Length: 129\r\nConnection: close\r\n\r\n";
        try t.expect(std.mem.startsWith(u8, out.buffered(), expected));
        if (raw[0] == 'H') try t.expectEqualStrings(expected, out.buffered()) else try t.expect(std.mem.endsWith(u8, out.buffered(), "incoherent syntax.</body>\n"));
    }
}

test "libhttpd braces in comments, quoted strings and free text are literal" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET / HTTP/1.0\r\nHost (comment): LOCAL\r\nRange: bytes=0-5, (a {comment}) 6-\r\n" ++
        "If-None-Match: \"{name}\"\r\nUser-Agent: {test}\r\nCustom: {name}\r\n\r\n");
    var io = Hio.reader(&reader);
    var out = Io.Writer.fixed(&.{});
    var req = try hparsereq(t.allocator, &io, &out, 0);
    defer req.deinit();
    const head = try hparseheaders(&req, &io, &out, 0, null);
    try t.expectEqualStrings("local", head.host.?);
    try t.expectEqualStrings(" {test}", head.client.?);
    try t.expectEqualStrings("{name}", head.ifnomatch.?.etag);
    try t.expectEqual(2, head.range.len);
}

test "libhttpd dates distinguish exact weekday and month names and require GMT only after day-first dates" {
    const t = std.testing;
    for ([_]Str{
        "Sun.06/Nov/94_08:49:37 gmt+1",
        "SUNday Nov  6 08:49:37 1994",
        "Sun stale 06 Nov 1994 08:49:37 gmtanything",
    }) |input| try t.expectEqual(784111777, hdate2sec(input));
    for ([_]Str{
        "Sun, 06 Nov 1994 08:49:37 UTC",
        "Sun, 06 Nov 1994 08:49:37",
        "Sunzz, 06 Nov 1994 08:49:37 GMT",
        "Sun, 06 November 1994 08:49:37 GMT",
        "Sun, 32 Nov 1994 08:49:37 GMT",
    }) |input| try t.expectError(error.InvalidDate, date(input));
    try t.expectEqual(767782177, hdate2sec("Tue, 31 Apr 1994 08:49:37 GMT"));
}

test "libhttpd dates retain wide Plan 9 timestamps" {
    const t = std.testing;
    const input = "Thu, 01 Jan 2107 00:00:01 GMT";
    const stamp = hdate2sec(input);
    try t.expectEqual(4323283201, stamp);
    try t.expectError(error.InvalidDate, date(input));
    var buf: [40]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try hdatefmt(&out, stamp);
    try t.expectEqualStrings("Sat, 01 Jan 2107 00:00:01 GMT", out.buffered());
}

test "libhttpd mimeok preserves prior rules on incomplete parameters" {
    const t = std.testing;
    for ([_]Str{ "image/gif;,text/plain", "image/gif;foo,text/plain", "image/gif;q=,text/plain" }) |value|
        try t.expect(!hcheckcontent("text/plain", value, 10));
    for ([_]Str{ "image/gif;;,text/plain", "image/gif;=,text/plain", "image/gif;\"quoted\",text/plain" }) |value|
        try t.expect(hcheckcontent("text/plain", value, 10));
}

test "libhttpd numeric Accept parameters use lib9 decimal prefixes and float narrowing" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var rules: ?*HContent = null;
    try hparseaccept(arena.allocator(), &rules, "text/plain;q=nan;mxb=inf, image/gif;q=-infinity;mxb=99999999999999", true);
    try t.expectEqual(-std.math.inf(f32), rules.?.q);
    try t.expectEqual(std.math.minInt(i32), rules.?.mxb);
    try t.expect(std.math.isNan(rules.?.next.?.q));
    try t.expectEqual(std.math.minInt(i32), rules.?.next.?.mxb);
    try t.expect(hcheckcontent("text/plain", "text/plain;mxb=1.2.3", 10));
    try t.expect(!hcheckcontent("text/plain", "text/plain;mxb=1.2.3", 13));
    try t.expect(!hcheckcontent("text/plain", "text/plain;mxb=\" 4cats\"", 10));
}

test "libhttpd parsed transfer fields create a bounded Hio body and preserve the next bytes" {
    const t = std.testing;
    var reader = Io.Reader.fixed("POST / HTTP/1.1\r\nHost: local\r\nTransfer-Encoding: CHUNKED\r\n\r\n3\r\nabc\r\n0\r\nZ");
    var in = Hio.reader(&reader);
    var out = Io.Writer.fixed(&.{});
    var req = try hparsereq(t.allocator, &in, &out, 0);
    defer req.deinit();
    const head = try hparseheaders(&req, &in, &out, 0, null);
    var body = try hbodypush(&in, head.contlen, head.transenc);
    for ("abc") |c| try t.expectEqual(c, body.getc().?);
    try t.expectEqual(null, body.getc());
    try t.expect(!body.isError());
    try t.expectEqual(1, try hbuflen(&in, in.pos));
    try t.expectEqual('Z', in.getc().?);
}

test "libhttpd hbodypush checks coding lists before consuming payload" {
    const t = std.testing;
    var reader = Io.Reader.fixed("ABX");
    var in = Hio.reader(&reader);
    const identity = HFields{ .s = "identity", .params = &.{} };
    const chunked = HFields{ .s = "chunked", .params = &.{} };
    const parameter = HFields{ .s = "chunked", .params = &.{.{ .key = "k", .value = "v" }} };
    try t.expectError(error.UnsupportedEncoding, hbodypush(&in, 1, &.{ identity, chunked }));
    try t.expectError(error.UnsupportedEncoding, hbodypush(&in, 1, &.{parameter}));
    var body = try hbodypush(&in, 2, &.{identity});
    try t.expectEqualStrings("AB", body.readBuf(null).?);
    try t.expectEqual(2, try hbuflen(&body, body.pos));
    try t.expectError(error.InvalidOffset, hbuflen(&body, 3));
    try t.expectEqual('X', in.getc().?);
}

test "libhttpd unescape uses exact table spellings and three-byte lib9 numbers" {
    const t = std.testing;
    for ([_]struct { Str, Str }{
        .{ "&lt;&amp;&quot;&apos;&gt;&nbsp;&Aacute;&aacute;&euro;&copy;", "<&\"&apos;>&nbsp;Áá&euro;&copy;" },
        .{ "&#1234;&#123;&#169;&copy;&215;&247;&times;&nbsp;", "&#1234;{©&copy;×÷&times;&nbsp;" },
        .{ "&#123;&#061;&#065;&#038;&#099;end", "{15\x03" },
        .{ "a&#x61;b", "a" },
        .{ "a&#-01;b", "a\xffb" },
        .{ "&#128;&#160;&#161;&#215;&#255;&#256;end", "\x80#128;\xa0#160;¡×ÿ" },
        .{ "λ\xff\x01\r\n\x00gone", "λ\xff\x01\r\n" },
    }) |case| {
        const result = try httpunesc(t.allocator, case[0]);
        defer t.allocator.free(result);
        try t.expectEqualStrings(case[1], result);
    }
}

test "libhttpd percent H and U have distinct rune handling" {
    const t = std.testing;
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try httpfmt(&out, "aλπ≤Δαβδεθμτχ←↑→↓≠中❤𝄞");
    try t.expectEqualStrings("a�PI<=CAP-DELTAALPHABETADELTAEPSILONTHETAMUTAUCHI<-^->v!=-d\x1e", out.buffered());
    out.end = 0;
    try httpfmt(&out, "<&\"é×÷>Ārest");
    try t.expectEqualStrings("&lt;&amp;&quot;&eacute;&215;&247;&gt;", out.buffered());
    out.end = 0;
    try hurlfmt(&out, "λπ≤Δ中❤𝄞");
    try t.expectEqualStrings("%3bb%3c0%2264%394%4e2d%2764%1d11e", out.buffered());
    out.end = 0;
    try escapeDiagnostic(&out, "<&λ←Ā");
    try t.expectEqualStrings("&lt;&amp;λ←Ā", out.buffered());
}

test "libhttpd query parser stops at NUL before finding the final query separator" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const result = try hparsequery(arena.allocator(), "?first=1?a+b=A+B&a=%E9&bad&dup=1&dup=2&tail\x00?ignored=1");
    try t.expectEqual(4, result.len);
    for (result, [_]Str{ "dup", "bad&dup", "a", "a b" }, [_]Str{ "2", "1", "é", "A B" }) |entry, key, value| {
        try t.expectEqualStrings(key, entry.key);
        try t.expectEqualStrings(value, entry.value);
    }
    const more = try hparsequery(arena.allocator(), "?foo=1&a+b=%2B&=val&empty=&x=%00hidden&bad=%E9%ZZ");
    for (more, [_]Str{ "bad", "x", "empty", "", "a b", "foo" }, [_]Str{ "é", "", "", "val", "+", "1" }) |entry, key, value| {
        try t.expectEqualStrings(key, entry.key);
        try t.expectEqualStrings(value, entry.value);
    }
}

test "libhttpd percent H stops after the final complete entity" {
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const input: [14000]u8 = @splat('&');
    try httpfmt(&out.writer, &input);
    try std.testing.expectEqual(65530, out.written().len);
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "&amp;&amp;"));
}

test "libhttpd HConnect cleanup finishes chunks and preserves pipelined input" {
    const t = std.testing;
    var in = Io.Reader.fixed("POST /one HTTP/1.0\r\nHost: FIRST\r\nContent-Length: 2\r\nConnection: User-Agent, keep-alive\r\nUser-Agent: ignored\r\n\r\nXY" ++
        "HEAD /two HTTP/1.1\r\nHost: SECOND\r\nConnection: close\r\nUser-Agent: second\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = HConnect.init(t.allocator, &in, &out);
    defer c.deinit();
    try c.parseReq(0);
    try c.parseHeaders();
    try t.expectEqualStrings("/one", c.req.?.uri);
    try t.expectEqualStrings("first", c.head.host.?);
    try t.expect(c.head.client == null and c.head.persist);
    var body = try c.body();
    try t.expectEqualStrings("XY", body.readBuf(null).?);
    try t.expectEqualStrings(&@as([10]u8, @splat(0)), try halloc(&c, 10));
    const copy = try hstrdup(&c, "AbC\x00ignored");
    try t.expectEqualStrings("abc", hlower(copy));
    try c.okHeaders();
    _ = try c.hout.write("Transfer-Encoding: chunked\r\n\r\n");
    try c.hout.xferenc(true);
    _ = try c.hout.write("abc");
    try hreqcleanup(&c);
    try t.expect(c.req == null and c.head.host == null and !c.head.persist);
    try t.expectError(error.NoRequest, halloc(&c, 1));
    try c.parseReq(1);
    try c.parseHeaders();
    try t.expectEqualStrings("/two", c.req.?.uri);
    try t.expectEqualStrings("second", c.head.host.?);
    try t.expectEqualStrings(" second", c.head.client.?);
    try t.expect(c.head.closeit and !c.head.persist);
    try c.fail(.HNotFound, c.req.?.uri);
    try c.cleanup();
    try c.cleanup();
    try t.expectEqualStrings("HTTP/1.1 200 OK\r\nServer: Plan9\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nConnection: Keep-Alive\r\n" ++
        "Transfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n" ++
        "HTTP/1.1 404 Not Found\r\nDate: Thu, 01 Jan 1970 00:00:01 GMT\r\nServer: Plan9\r\nContent-Type: text/html\r\nContent-Length: 131\r\nConnection: close\r\n\r\n", out.buffered());
    try t.expectError(error.EndOfStream, c.parseReq(2));
}

test "libhttpd HConnect active request check and malformed header retain state until cleanup" {
    const t = std.testing;
    var in = Io.Reader.fixed("GET / HTTP/1.1\r\nHost: local\r\nRange: {bad}\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = HConnect.init(t.allocator, &in, &out);
    defer c.deinit();
    try c.parseReq(0);
    try t.expectError(error.RequestActive, c.parseReq(1));
    try t.expect(std.mem.startsWith(u8, out.buffered(), "HTTP/1.1 500 Internal Error\r\n"));
    out.end = 0;
    try t.expectError(error.InvalidRequest, c.parseHeaders());
    try t.expect(c.head.closeit);
    try t.expect(std.mem.startsWith(u8, out.buffered(), "HTTP/1.1 400 Bad Request\r\n"));
    try c.cleanup();
    try t.expect(!c.head.closeit and c.req == null);
}

test "libhttpd HConnect releases request memory on a failed flush" {
    var in = Io.Reader.fixed("GET /\n");
    var out = Io.Writer.fixed(&.{});
    var c = HConnect.init(std.testing.allocator, &in, &out);
    defer c.deinit();
    try c.parseReq(0);
    try c.okHeaders();
    try std.testing.expectError(error.WriteFailed, c.cleanup());
    try std.testing.expect(c.req == null and c.hout.isError());
}

test "libhttpd request pair and field lists reverse in place without copying parameters" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET /\n");
    var out = Io.Writer.fixed(&.{});
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    try c.parseReq(0);
    const p = try hmkspairs(&c, "k", "a", null);
    const q = try hmkspairs(&c, "k", "b", p);
    try t.expect(hrevspairs(q) == p and p.next == q and q.next == null);
    const f = try hmkhfields(&c, "gzip", p[0..1], null);
    const g = try hmkhfields(&c, "identity", &.{}, f);
    try t.expect(hrevhfields(g) == f and f.next == g and g.next == null);
    try t.expect(&f.params[0] == p and f.params[0].next == q);
    try t.expect(hrevspairs(null) == null and hrevhfields(null) == null);
    try t.expect(hrevhfields(f) == g);
    try t.expectError(error.UnsupportedEncoding, hbodypush(&c.hin, 0, g[0..1]));
}

test "libhttpd parsed query and transfer fields retain list order after allocation" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET /?a=1&b=2&c=3 HTTP/1.0\r\nTransfer-Encoding: one; k \"v\" a b, two\r\n\r\n");
    var out = Io.Writer.fixed(&.{});
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    try c.parseReq(0);
    try c.parseHeaders();
    const query = c.req.?.searchpairs;
    try t.expectEqualStrings("c", query[0].key);
    try t.expect(query[0].next == &query[1] and query[1].next == &query[2] and query[2].next == null);
    const fields = c.head.transenc;
    try t.expect(fields[0].next == &fields[1] and fields[1].next == null);
    try t.expect(fields[0].params[0].next == &fields[0].params[1]);
    try t.expectEqualStrings("b", fields[0].params[0].next.?.value);
}

test "libhttpd MIME boundaries use Plan 9 srand and nrand" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET /\n");
    var out = Io.Writer.fixed(&.{});
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    try c.parseReq(0);
    for ([_]struct { i64, u32, Str }{
        .{ 0, 0, "upas-nbzzzgrpkpawamxdkhvuozrkzv" },
        .{ 1, 42, "upas-zrkhjeatfwijdqcxvlufhgoumj" },
        .{ 1700000000, 12345, "upas-jbbjykaofionkkxwkzeqborngu" },
        .{ 1800000000, 65537, "upas-fkwudmsawqlzwqwxxppqtmtpyw" },
    }) |case| try t.expectEqualStrings(case[2], try mimeBoundaryAt(&c, case[0], case[1]));
    const boundary = try hmkmimeboundary(&c, t.io);
    try t.expectEqual(31, boundary.len);
    try t.expectEqualStrings("upas-", boundary[0..5]);
    for (boundary[5..]) |ch| try t.expect(std.ascii.isLower(ch));
}

test "libhttpd HConnect redirects and method replies use the parsed request and flush" {
    const t = std.testing;
    var reader = Io.Reader.fixed("GET /a/b?q HTTP/1.0\r\n\r\nHEAD /a/b HTTP/1.1\r\nHost: example\r\nConnection: close\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    c.domain = "Local";
    try t.expectError(error.NoRequest, c.moved("x"));
    try c.parseReq(0);
    try c.parseHeaders();
    try t.expectError(error.InvalidLocation, c.moved("x\n"));
    try c.moved("n e%");
    try t.expectEqualStrings("HTTP/1.1 301 Moved Permanently\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\n" ++
        "Content-type: text/html\r\nContent-Length: 141\r\nLocation: http://Local/a/n%20e%25\r\nConnection: Keep-Alive\r\n\r\n" ++
        "<head><title>Redirection</title></head>\r\n<body><h1>Redirection</h1>\r\nYour selection can be found <a href=\"/a/n%20e%25\"> here</a>.<p></body>\r\n", out.buffered());
    try c.cleanup();
    out.end = 0;
    try c.parseReq(0);
    try c.parseHeaders();
    try t.expectError(error.InvalidStatus, c.redirected("302\r", "/"));
    try c.redirected("302 Found", "https://other/a");
    try t.expectEqualStrings("HTTP/1.1 302 Found\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\n" ++
        "Content-type: text/html\r\nContent-Length: 145\r\nLocation: https://other/a\r\nConnection: close\r\n\r\n", out.buffered());
}

test "libhttpd HConnect method reply preserves arbitrary verbs and suppresses HEAD body" {
    const t = std.testing;
    var reader = Io.Reader.fixed("PATCH /a/b HTTP/1.1\r\nHost: example\r\n\r\nHEAD /a/b HTTP/1.1\r\nHost: example\r\n\r\n");
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    try t.expectError(error.NoRequest, c.unallowed("GET"));
    const prefix = "HTTP/1.1 405 Method Not Allowed\r\nDate: Thu, 01 Jan 1970 00:00:00 GMT\r\nServer: Plan9\r\nContent-Type: text/html\r\nAllow: GET, HEAD\r\nContent-Length: ";
    try c.parseReq(0);
    try c.parseHeaders();
    try t.expectError(error.InvalidMethod, c.unallowed("GET\r"));
    try c.unallowed("GET, HEAD");
    try t.expectEqualStrings(prefix ++ "139\r\n\r\n<head><title>Method Not Allowed</title></head>\r\n<body><h1>Method Not Allowed</h1>\r\nYou can't PATCH on <a href=\"/a/b\"> here</a>.<p></body>\r\n", out.buffered());
    try c.cleanup();
    out.end = 0;
    try c.parseReq(0);
    try c.parseHeaders();
    try c.unallowed("GET, HEAD");
    try t.expectEqualStrings(prefix ++ "138\r\n\r\n", out.buffered());
}

test "libhttpd replog observes the formatted reply before flush and survives cleanup" {
    const t = std.testing;
    const Capture = struct {
        output: *Io.Writer,
        buffered: bool = true,
        calls: usize = 0,

        fn log(conn: *HConnect, msg: Str) void {
            const self: *@This() = @ptrCast(@alignCast(conn.private.?));
            self.buffered = self.buffered and conn.hout.pos > 0;
            self.calls += 1;
            self.output.writeAll(msg) catch unreachable;
        }
    };
    var reader = Io.Reader.fixed("HEAD /a/b HTTP/1.1\r\nHost: LOCAL\r\n\r\nGET / HTTP/1.1\r\n\r\nGET / HTTP/4.0\r\nGET /\n");
    var buf: [4096]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    var logbuf: [1024]u8 = undefined;
    var logs = Io.Writer.fixed(&logbuf);
    var capture = Capture{ .output = &logs };
    c.private = &capture;
    c.replog = Capture.log;
    try c.parseReq(0);
    try c.parseHeaders();
    try c.moved("n e%");
    try c.redirected("302 Found", "https://other/a");
    try c.unallowed("GET, HEAD");
    try c.fail(.HTempFail, "private");
    try c.cleanup();
    try c.parseReq(0);
    try t.expectError(error.InvalidRequest, c.parseHeaders());
    try c.cleanup();
    try t.expectError(error.InvalidRequest, c.parseReq(0));
    try c.parseReq(0);
    try c.okHeaders();
    try c.cleanup();
    try t.expectError(error.EndOfStream, c.parseReq(0));
    try t.expect(capture.buffered);
    try t.expectEqual(6, capture.calls);
    try t.expectEqualStrings("Reply: 301 Moved Permanently\nRedirect: http://local/a/n%20e%25\n" ++
        "Reply: 302 Found\nRedirect: https://other/a\n" ++
        "Reply: 405 Method Not Allowed\nReason: Method Not Allowed\n" ++
        "Reply: 500 Internal Error\nReason: Temporary Failure\n" ++
        "Reply: 400 Bad Request\nReason: Strange Request\n" ++
        "Reply: 501 Not Implemented\nReason: Unknown http version\n", logs.buffered());
}

test "Hio HTTP formats apply string field precision after escaping and leave dates intact" {
    const t = std.testing;
    var reader = Io.Reader.fixed("");
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var c = HConnect.init(t.allocator, &reader, &out);
    defer c.deinit();
    try t.expectEqual(0, try c.hout.print(t.allocator, "[%40.5D][%10.5U][%-9.6H] %U %H %d\n", &.{
        .{ .uint = 0 },    .{ .str = "a %" }, .{ .str = "<&" },
        .{ .str = "λ%" },
        .{ .str = "x&y" }, .{ .int = 42 },
    }));
    try c.hout.flush();
    try t.expectEqualStrings("[Thu, 01 Jan 1970 00:00:00 GMT][     a%20%][&lt;&a   ] %3bb%25 x&amp;y 42\n", out.buffered());
    try t.expectError(error.InvalidArgument, c.hout.print(t.allocator, "%U", &.{.{ .int = 42 }}));
    try t.expectError(error.MissingArgument, c.hout.print(t.allocator, "%D", &.{}));
}
