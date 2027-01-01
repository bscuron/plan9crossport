// RFC 822 messages and MIME parts. Parsed slices live in the caller's arena.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const eq = std.ascii.eqlIgnoreCase;
// Like lib9/tokenize, fold doubled quotes within a quoted field. Compact
// in the writable request copy so returned fields live through the write.
pub const Fields = struct {
    rest: []u8,

    pub fn next(it: *Fields) ?Str {
        const sep = " \t\r\n";
        const first = std.mem.findNone(u8, it.rest, sep) orelse return null;
        const src = it.rest[first..];
        var quoted = false;
        var n: usize = 0;
        var i: usize = 0;
        while (i < src.len) : (i += 1) {
            if (src[i] == '\'') {
                if (!quoted or i + 1 == src.len or src[i + 1] != '\'') {
                    quoted = !quoted;
                    continue;
                }
                i += 1;
            } else if (!quoted and std.mem.findScalar(u8, sep, src[i]) != null) break;
            src[n] = src[i];
            n += 1;
        }
        it.rest = src[i..];
        return src[0..n];
    }
};

// upas/fs exposes bare addresses separated by spaces. Mail uses commas
// between the same addresses in headers and reply drafts.
pub fn addresses(a: Alloc, raw: Str, separator: Str) !Str {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var begin: usize = 0;
    var quoted = false;
    var escaped = false;
    var angle = false;
    var comment: usize = 0;
    var done = false;
    for (raw) |c| {
        if (c == '\r' or c == '\n') continue;
        if (escaped) {
            escaped = false;
            if (comment == 0 and !done) try out.append(a, c);
            continue;
        }
        if (c == '\\') {
            escaped = true;
            if (comment == 0 and !done) try out.append(a, c);
            continue;
        }
        if (comment != 0) {
            if (c == '(') comment += 1;
            if (c == ')') comment -= 1;
            continue;
        }
        if (c == '"') quoted = !quoted;
        if (!quoted) switch (c) {
            '(' => {
                comment = 1;
                continue;
            },
            '<' => {
                angle = true;
                out.shrinkRetainingCapacity(begin);
                continue;
            },
            '>' => {
                angle = false;
                done = true;
                continue;
            },
            ' ', '\t' => continue,
            ',' => if (!angle) {
                if (out.items.len > begin) try out.appendSlice(a, separator);
                begin = out.items.len;
                done = false;
                continue;
            },
            else => {},
        };
        if (!done) try out.append(a, c);
    }
    if (out.items.len > 0 and begin == out.items.len) out.shrinkRetainingCapacity(begin - separator.len);
    return out.toOwnedSlice(a);
}

fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \t\r\n");
}
fn parameter(s: Str, name: Str) ?Str {
    var rest = s;
    while (std.mem.cutScalar(u8, rest, ';')) |segment| {
        rest = segment[1];
        const pair = std.mem.cutScalar(u8, rest, '=') orelse break;
        const key = trim(pair[0]);
        rest = trim(pair[1]);
        if (rest.len > 0 and rest[0] == '"') {
            rest = rest[1..];
            const end = std.mem.findScalar(u8, rest, '"') orelse rest.len;
            if (eq(key, name)) return rest[0..end];
            rest = rest[end..];
        } else if (eq(key, name)) return trim(std.mem.sliceTo(rest, ';'));
    }
    return null;
}

// upas/fs runs the matching handler for every header in wire order.
// Other fields have no handler and keep the port's first-value lookup.
fn replaceField(key: Str, value: Str) bool {
    if (eq(key, "content-transfer-encoding")) return eq(value, "base64") or eq(value, "quoted-printable");
    if (eq(key, "content-disposition")) return eq(trim(std.mem.sliceTo(value, ';')), "inline") or eq(trim(std.mem.sliceTo(value, ';')), "attachment");
    for ([_]Str{ "date", "from", "to", "sender", "reply-to", "subject", "cc", "bcc", "in-reply-to", "mime-version", "message-id", "content-type" }) |name| {
        if (eq(key, name)) return true;
    }
    return false;
}

fn decode(a: Alloc, bytes: Str, encoding: Str, header: bool) !Str {
    if (eq(encoding, "base64") or (header and eq(encoding, "B"))) {
        const d = std.base64.standard.decoderWithIgnore(" \r\t\n");
        const buf = try a.alloc(u8, d.calcSizeUpperBound(bytes.len));
        return buf[0 .. d.decode(buf, bytes) catch return bytes];
    }
    if (!eq(encoding, "quoted-printable") and !(header and eq(encoding, "Q"))) return bytes;
    var out = Io.Writer.Allocating.init(a);
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == '=') {
            if (std.mem.startsWith(u8, bytes[i..], "=\r\n")) {
                i += 2;
                continue;
            }
            if (std.mem.startsWith(u8, bytes[i..], "=\n")) {
                i += 1;
                continue;
            }
            if (i + 2 < bytes.len and std.ascii.isHex(bytes[i + 1]) and std.ascii.isHex(bytes[i + 2])) {
                try out.writer.writeByte(try std.fmt.parseInt(u8, bytes[i + 1 .. i + 3], 16));
                i += 2;
                continue;
            }
        }
        try out.writer.writeByte(if (header and bytes[i] == '_') ' ' else bytes[i]);
    }
    return out.written();
}
fn charset(a: Alloc, data: Str, name: Str) !Str {
    if (name.len == 0 or eq(name, "utf-8") or eq(name, "us-ascii")) return data;
    return @import("tcs.zig").toUtf(a, name, data);
}
pub fn words(a: Alloc, s: Str) !Str {
    if (std.mem.find(u8, s, "=?") == null) return s;
    var out = Io.Writer.Allocating.init(a);
    var rest = s;
    var last = false;
    while (std.mem.find(u8, rest, "=?")) |i| {
        const tail = rest[i + 2 ..];
        const cs = std.mem.cutScalar(u8, tail, '?') orelse break;
        const coding = std.mem.cutScalar(u8, cs[1], '?') orelse break;
        if (!eq(coding[0], "Q") and !eq(coding[0], "B")) {
            try out.writer.writeAll(rest[0 .. i + 2]);
            rest = tail;
            last = false;
            continue;
        }
        const end = std.mem.find(u8, coding[1], "?=") orelse break;
        if (!last or trim(rest[0..i]).len > 0) try out.writer.writeAll(rest[0..i]);
        const decoded = try decode(a, coding[1][0..end], coding[0], true);
        try out.writer.writeAll(try charset(a, decoded, cs[0]));
        rest = coding[1][end + 2 ..];
        last = true;
    }
    try out.writer.writeAll(rest);
    return out.written();
}
pub const Message = struct {
    remote_id: ?usize = null,
    raw: Str,
    rawbody: Str = "",
    raw_subject: Str = "",
    unixheader: Str = "",
    header: Str = "",
    mime_part: bool = false,
    // The MIME boundary owns the preceding newline. Keep track of it
    // for readers that follow upas/fs's inclusive part boundaries.
    boundary_newline: bool = false,
    body: Str = "",
    mime: Str = "text/plain",
    filename: Str = "",
    fields: std.StringHashMapUnmanaged(Str) = .empty,
    parts: std.ArrayList(Message) = .empty,
    pub fn field(m: *const Message, name: Str) Str {
        return m.fields.get(name) orelse "";
    }
    pub fn parse(a: Alloc, input: Str, depth: usize) anyerror!Message {
        return parsePart(a, input, depth, false);
    }
    fn parsePart(a: Alloc, input: Str, depth: usize, mime_part: bool) anyerror!Message {
        if (depth > 32) return error.MimeNesting;
        var m = Message{ .raw = input, .mime_part = mime_part };
        var rest = input;
        if (depth == 0 and std.mem.startsWith(u8, rest, "From ")) {
            const n = std.mem.findScalar(u8, rest, '\n') orelse return error.InvalidMailbox;
            m.unixheader = rest[0 .. n + 1];
            rest = rest[n + 1 ..];
        }
        const start = rest;
        var filename: ?Str = null;
        var boundary: Str = "";
        var charset_name: Str = "";
        while (rest.len > 0) {
            const n = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
            const line = std.mem.trimEnd(u8, rest[0..n], "\r");
            if (line.len == 0) {
                m.header = start[0 .. start.len - rest.len];
                rest = rest[@min(n + 1, rest.len)..];
                break;
            }
            const parts = std.mem.cutScalar(u8, line, ':') orelse break;
            const key = try std.ascii.allocLowerString(a, parts[0]);
            var val = trim(parts[1]);
            rest = rest[@min(n + 1, rest.len)..];
            while (rest.len > 0 and (rest[0] == ' ' or rest[0] == '\t')) {
                const e = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                val = try std.mem.concat(a, u8, &.{ val, " ", trim(rest[0..e]) });
                rest = rest[@min(e + 1, rest.len)..];
            }
            if (!mime_part or std.mem.startsWith(u8, key, "content-") or eq(key, "mime-version")) {
                val = trim(val);
                const value = try words(a, val);
                if (eq(key, "subject")) m.raw_subject = val;
                if (eq(key, "content-type")) {
                    // A later type replaces even a nonempty earlier type.
                    // Parameters survive until individually superseded.
                    m.mime = try std.ascii.allocLowerString(a, trim(std.mem.sliceTo(value, ';')));
                    if (filename == null) filename = parameter(value, "name");
                    if (parameter(value, "boundary")) |v| boundary = v;
                    if (parameter(value, "charset")) |v| charset_name = v;
                } else if (eq(key, "content-disposition")) {
                    if (parameter(value, "filename")) |v| filename = v;
                }
                if (!m.fields.contains(key) or replaceField(key, value)) try m.fields.put(a, key, value);
            }
            m.header = start[0 .. start.len - rest.len];
        }
        m.filename = filename orelse "";
        m.rawbody = rest;
        m.body = try decode(a, rest, m.field("content-transfer-encoding"), false);
        if (std.mem.startsWith(u8, m.mime, "text/")) m.body = try charset(a, m.body, charset_name);
        if (eq(m.mime, "message/rfc822") and m.body.len != 0) {
            const inner = try parsePart(a, m.body, depth + 1, false);
            try m.parts.append(a, inner);
            // An attached letter has complete RFC headers of its own.
            // Match upas/fs by exposing its metadata on a bare wrapper.
            if (m.field("reply-to").len == 0 and m.field("from").len == 0 and m.field("sender").len == 0) {
                for ([_]Str{ "from", "to", "date", "sender", "reply-to", "subject" }) |key| {
                    if (inner.fields.get(key)) |value| try m.fields.put(a, key, value);
                }
                if (inner.fields.contains("subject")) m.raw_subject = inner.raw_subject;
            }
        }
        if (std.mem.startsWith(u8, m.mime, "multipart/") and boundary.len != 0) {
            const marker = try std.mem.concat(a, u8, &.{ "--", boundary });
            var first: ?usize = null;
            var pos: usize = 0;
            while (pos < m.body.len) {
                const end = std.mem.findScalarPos(u8, m.body, pos, '\n') orelse m.body.len;
                const line = std.mem.trimEnd(u8, m.body[pos..end], " \r\t");
                if (std.mem.startsWith(u8, line, marker)) {
                    const suffix = line[marker.len..];
                    if (suffix.len == 0 or eq(suffix, "--")) {
                        if (first) |from| {
                            var bytes = m.body[from..pos];
                            const newline = std.mem.endsWith(u8, bytes, "\n");
                            if (newline) bytes = bytes[0 .. bytes.len - 1];
                            if (std.mem.endsWith(u8, bytes, "\r")) bytes = bytes[0 .. bytes.len - 1];
                            var part = try parsePart(a, bytes, depth + 1, true);
                            part.boundary_newline = newline;
                            try m.parts.append(a, part);
                        }
                        if (suffix.len != 0) {
                            first = null;
                            break;
                        }
                        first = @min(end + 1, m.body.len);
                    }
                }
                pos = end + 1;
            }
            // Preserve the last part of an interrupted delivery when the
            // closing boundary is missing.
            if (first) |from| if (from < m.body.len) {
                try m.parts.append(a, try parsePart(a, m.body[from..], depth + 1, true));
            };
        }
        return m;
    }
    pub fn text(m: *const Message, out: *Io.Writer) anyerror!void {
        if (eq(m.mime, "message/rfc822")) return out.writeAll(m.body);
        if (m.parts.items.len != 0) {
            if (eq(m.mime, "multipart/alternative") or eq(m.mime, "multipart/related")) {
                for (m.parts.items) |*part| if (eq(part.mime, "text/plain")) return part.text(out);
            }
            for (m.parts.items, 0..) |*part, i| {
                if (i > 0) try out.writeByte('\n');
                try part.text(out);
            }
        } else if (eq(m.mime, "text/html")) {
            var scan = @import("html.zig").Scanner{ .rest = m.body };
            while (scan.next()) |item| if (item.kind == .text) try out.writeAll(item.text);
        } else if (std.mem.startsWith(u8, m.mime, "text/") or std.mem.startsWith(u8, m.mime, "message/")) try out.writeAll(m.body) else try out.writeAll(m.mime);
    }
};
pub fn mbox(a: Alloc, raw: Str) ![]Message {
    var messages: std.ArrayList(Message) = .empty;
    var rest = raw;
    while (rest.len > 0) {
        const n = if (std.mem.find(u8, rest, "\nFrom ")) |pos| pos + 1 else rest.len;
        var msg = try Message.parse(a, rest[0..n], 0);
        if (msg.unixheader.len > 0) msg.body = try std.mem.replaceOwned(u8, a, msg.body, "\n>From ", "\nFrom ");
        try messages.append(a, msg);
        rest = rest[n..];
    }
    return messages.items;
}
test "mbox separators, folded encoded words, quoted printable and multipart alternatives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input = "From sender Mon Jan 1\nSubject: =?UTF-8?Q?Caf=C3=A9?=\n =?utf-8?B?IQ==?=\nContent-Type: multipart/alternative; boundary=\"b\"\n\n--b\nContent-Type: text/html\n\n<b>other</b>\n--b\nContent-Transfer-Encoding: quoted-printable\n\n=41=\nB\n--b--\nFrom other Tue Jan 2\nSubject: second\n\nraw\n>From sender\n";
    const list = try mbox(arena.allocator(), input);
    try std.testing.expectEqual(2, list.len);
    try std.testing.expectEqualStrings("Café!", list[0].field("subject"));
    var buf: [128]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    try list[0].text(&w);
    try std.testing.expectEqualStrings("AB", w.buffered());
    try std.testing.expectEqualStrings("raw\nFrom sender\n", list[1].body);
}
test "MIME text transfer and character set decoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const m = try Message.parse(arena.allocator(), "Content-Type: text/plain; charset=windows-1252\r\nContent-Transfer-Encoding: quoted-printable\r\n\r\n=80 10", 0);
    try std.testing.expectEqualStrings("€ 10", m.body);
}

test "mailbox addresses keep quoted local parts and strip display names and comments" {
    const t = std.testing;
    const list = try addresses(t.allocator,
        \\"Name, First" <first@example.invalid>, (nested (comment)) "x,y"@example.invalid, <third@example.invalid>, ,
    , ", ");
    defer t.allocator.free(list);
    try t.expectEqualStrings("first@example.invalid, \"x,y\"@example.invalid, third@example.invalid", list);
}

test "repeated MIME headers preserve parameters and apply recognized transfer encodings" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const m = try Message.parse(arena.allocator(), "Subject: old\nSubject: =?utf-8?Q?Caf=C3=A9?=\n" ++
        "Content-Type: multipart/related; boundary=b\nContent-Type: multipart/mixed\n\n" ++
        "--b\nContent-Type: text/html; charset=windows-1252; name=first\nContent-Type: text/plain\n" ++
        "Content-Disposition: inline; filename=chosen\nContent-Disposition: attachment\n" ++
        "Content-Transfer-Encoding: base64\nContent-Transfer-Encoding: quoted-printable\nContent-Transfer-Encoding:\n\n=80\n--b--\n", 0);
    try t.expectEqualStrings("Café", m.field("subject"));
    try t.expectEqualStrings("=?utf-8?Q?Caf=C3=A9?=", m.raw_subject);
    try t.expectEqualStrings("multipart/mixed", m.mime);
    try t.expectEqual(1, m.parts.items.len);
    const part = m.parts.items[0];
    try t.expectEqualStrings("text/plain", part.mime);
    try t.expectEqualStrings("chosen", part.filename);
    try t.expectEqualStrings("attachment", part.field("content-disposition"));
    try t.expectEqualStrings("€", part.body);
}
