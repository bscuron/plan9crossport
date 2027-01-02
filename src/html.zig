// The scanner returns slices of the original input and leaves ownership
// with the caller. Decode entity references only after tokenization.
const std = @import("std");
const utf = @import("utf.zig");
const Str = []const u8;
const whitespace = " \t\r\n\x0b\x0c";

pub const Item = struct {
    kind: enum { text, start, end },
    text: Str,
    attrs: Str = "",
    decoded: []const Attributes.Entry = &.{},
    self_closing: bool = false,
    raw: bool = false,

    pub fn is(item: Item, name: Str) bool {
        return item.kind != .text and std.ascii.eqlIgnoreCase(item.text, name);
    }

    pub fn decodeText(item: Item, arena: std.mem.Allocator, terminated: bool) !Str {
        if (item.raw) return item.text;
        return decodeData(arena, item.text, terminated);
    }

    pub fn attributes(item: Item) Attributes {
        return .{ .rest = item.attrs, .decoded = item.decoded };
    }

    pub fn attributeEntry(item: Item, name: Str) ?Attributes.Entry {
        // gettag prepends each attribute. _tokaval therefore sees the
        // final occurrence, including an empty or boolean attribute.
        var attrs_it = item.attributes();
        var found: ?Attributes.Entry = null;
        while (attrs_it.next()) |entry| {
            if (std.ascii.eqlIgnoreCase(name, entry.key)) found = entry;
        }
        return found;
    }

    pub fn attribute(item: Item, name: Str) ?Str {
        return (item.attributeEntry(name) orelse return null).value;
    }

    pub fn value(item: Item, name: Str) ?Str {
        return (item.attributeEntry(name) orelse return null).string();
    }

    // The document arena holds decoded values so every consumer sees
    // the same text, including numeric and enumerated attribute readers.
    pub fn decodeAttributes(item: Item, arena: std.mem.Allocator) !Item {
        if (std.mem.findAny(u8, item.attrs, "&\t\r\n\x00") == null) return item;
        var entries: std.ArrayList(Attributes.Entry) = .empty;
        var it = item.attributes();
        while (it.next()) |entry| {
            const val = try decodeToken(arena, entry.value, .attribute);
            // gettag discards CR before storing runes. A leading NUL,
            // including &#0;, instead creates a non-null, empty string.
            const nul = val.len == 0 and std.mem.trimStart(u8, entry.value, "\r").len != 0;
            try entries.append(arena, .{ .key = entry.key, .value = val, .leading_nul = nul });
        }
        var result = item;
        result.attrs = "";
        result.decoded = entries.items;
        return result;
    }
};

/// Iteration retains source order and repeated attributes.
pub const Attributes = struct {
    rest: Str,
    decoded: []const Entry = &.{},
    pub const Entry = struct {
        key: Str,
        value: Str,
        leading_nul: bool = false,

        pub fn string(entry: Entry) ?Str {
            return if (entry.value.len != 0 or entry.leading_nul) entry.value else null;
        }
    };

    pub fn next(it: *Attributes) ?Entry {
        if (it.decoded.len != 0) {
            const entry = it.decoded[0];
            it.decoded = it.decoded[1..];
            return entry;
        }
        return it.scan(null);
    }

    fn quotedEnd(rest: Str, q: u8, trace: ?*LexTrace) usize {
        const end = std.mem.findScalar(u8, rest, q) orelse rest.len;
        // A '>' is literal only if the quote closes on its line.
        if (std.mem.findScalar(u8, rest[0..end], '>')) |gt| {
            if (std.mem.findScalarPos(u8, rest[0..end], gt, '\n')) |nl| {
                if (trace) |l| {
                    l.ampersands(rest[0..gt], true);
                    l.warn("apparent unmatched quote", .{});
                    l.backup(rest[nl + 1 ..], rest[gt + 1 ..]);
                }
                return gt;
            }
        }
        if (trace) |l| {
            // gettag probes to the closing quote for each '>'.
            // At EOF the first failed probe abandons the tag.
            var start: usize = 0;
            while (std.mem.findScalarPos(u8, rest[0..end], start, '>')) |i| {
                l.ampersands(rest[start..i], true);
                if (end == rest.len) return end;
                start = i + 1;
                l.backup(rest[end + 1 ..], rest[start..]);
            }
            l.ampersands(rest[start..end], end != rest.len);
        }
        return end;
    }

    fn scan(it: *Attributes, trace: ?*LexTrace) ?Entry {
        // gettag recovers at the next alphabetic attribute name or
        // bracket. A '<' inside an unquoted value is still data.
        const before = it.rest;
        while (it.rest.len != 0 and !std.ascii.isAlphabetic(it.rest[0])) {
            if (it.rest[0] == '<' or it.rest[0] == '>') break;
            it.rest = it.rest[1..];
        }
        if (trace) |l| {
            if (std.mem.trim(u8, before[0 .. before.len - it.rest.len], whitespace).len != 0)
                l.warn("expected attribute name", .{});
        }
        if (it.rest.len == 0 or it.rest[0] == '<' or it.rest[0] == '>') return null;
        var n: usize = 1;
        while (n < it.rest.len and nameChar(it.rest[n])) n += 1;
        const key = it.rest[0..n];
        if (trace) |l| {
            if (l.warnings != null and @import("htmlinspect.zig").attributeName(key) == null)
                l.warn("unknown attribute name {s}", .{key[0..@min(key.len, 1999)]});
        }
        var rest = std.mem.trimStart(u8, it.rest[n..], whitespace);
        var value: Str = "";
        if (rest.len != 0 and rest[0] == '=') {
            rest = std.mem.trimStart(u8, rest[1..], whitespace);
            if (rest.len != 0 and (rest[0] == '"' or rest[0] == '\'')) {
                const q = rest[0];
                rest = rest[1..];
                const end = quotedEnd(rest, q, trace);
                value = rest[0..end];
                rest = rest[end..];
                if (rest.len != 0 and rest[0] == q) rest = rest[1..];
            } else {
                var end: usize = 0;
                while (end < rest.len and rest[end] != '>' and !std.ascii.isWhitespace(rest[end])) {
                    // ampersand can consume a line break which would
                    // otherwise end this unquoted value.
                    if (rest[end] == '&') {
                        if (entity(rest[end + 1 ..], false)) |e| end += e.size;
                    }
                    end += 1;
                }
                value = rest[0..end];
                rest = rest[end..];
                if (trace) |l| l.ampersands(value, rest.len != 0);
            }
        }
        it.rest = rest;
        return .{ .key = key, .value = value };
    }
};

fn nameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.';
}

/// Run the diagnostic pass before building items. _gettoks reports all
/// tokens, even those beyond a closing frameset or consumed by getpcdata.
// Normalization runs before tokenization. Delay encoding warnings until
// the corresponding token is scanned, as in lex.c's getchar.
const EncodingWarnings = struct {
    const Event = struct { pos: usize, byte: u8 };
    events: std.ArrayList(Event) = .empty,
    emitted: usize = 0,

    fn flush(w: *EncodingWarnings, warnings: ?*std.Io.Writer, encoding: Encoding, end: usize) !void {
        const out = warnings orelse return;
        while (w.emitted < w.events.items.len) : (w.emitted += 1) {
            const event = w.events.items[w.emitted];
            if (event.pos >= end) break;
            if (encoding == .ascii)
                try out.print("non-ascii char ({x}) when US-ASCII specified\n", .{event.byte})
            else
                try out.writeAll("warning: invalid utf-8 sequence (starts with 80)\n");
        }
    }
};

pub const LexTrace = struct {
    out: ?*std.Io.Writer,
    warnings: ?*std.Io.Writer = null,
    verbose: bool,
    normalized: Str = "",
    offsets: std.ArrayList(usize) = .empty,
    failed: bool = false,
    previous: Str = "",

    pub fn offset(l: *const LexTrace, part: Str) usize {
        return l.offsets.items[@intFromPtr(part.ptr) - @intFromPtr(l.normalized.ptr)];
    }

    pub fn tokenOffset(l: *const LexTrace, tok: Item, scan: Scanner) usize {
        if (tok.raw) return l.offset(scan.script_start);
        const prefix: usize = switch (tok.kind) {
            .start => 1,
            .end => 2,
            .text => 0,
        };
        return l.offsets.items[@intFromPtr(tok.text.ptr) - @intFromPtr(l.normalized.ptr) - prefix];
    }

    fn warn(l: *LexTrace, comptime fmt: Str, args: anytype) void {
        const out = l.warnings orelse return;
        out.print("warning: " ++ fmt ++ "\n", args) catch {
            l.failed = true;
        };
    }

    fn backup(l: *LexTrace, now: Str, saved: Str) void {
        if (l.failed) return;
        const out = l.out orelse return;
        out.print("lex: backup; i={d}, savei={d}\n", .{ l.offset(now), l.offset(saved) }) catch {
            l.failed = true;
        };
    }

    fn rewindIncomplete(l: *LexTrace, saved: Str) void {
        l.warn("incomplete tag at end of page", .{});
        l.backup(saved[saved.len..], saved);
    }

    fn incomplete(l: *LexTrace, saved: Str) void {
        l.rewindIncomplete(saved);
        const out = l.out orelse return;
        // gettag rolls back without increasing the token count. _gettoks
        // prints the preceding token again, if one exists.
        if (!l.failed) out.writeAll(l.previous) catch {
            l.failed = true;
        };
    }

    fn comment(l: *LexTrace, after_bang: Str) void {
        // findstr resumes after each '-' when its lookahead fails.
        var rest = after_bang[2..];
        while (std.mem.findScalar(u8, rest, '-')) |i| {
            rest = rest[i + 1 ..];
            if (std.mem.startsWith(u8, rest, "->")) return;
            const probe = rest[@intFromBool(std.mem.startsWith(u8, rest, "-"))..];
            const r = utf.decode(probe) orelse break;
            l.backup(probe[r.width..], rest);
        }
        l.backup(after_bang[after_bang.len..], after_bang);
    }

    fn ampersands(l: *LexTrace, text: Str, terminated: bool) void {
        var input = text;
        while (std.mem.findScalar(u8, input, '&')) |i| {
            input = input[i + 1 ..];
            if (entity(input, terminated)) |e| {
                input = input[e.size..];
                continue;
            }
            var n: usize = 0;
            if (input.len > 0 and std.ascii.isAlphabetic(input[0])) {
                while (n < input.len and nameChar(input[n])) n += 1;
            } else if (std.mem.startsWith(u8, input, "#")) {
                n = input.len;
            } else if (utf.decode(input)) |r| n = r.width;
            l.backup(input[n..], input);
        }
    }

    pub fn run(l: *LexTrace, a: std.mem.Allocator, data: Str, encoding: Encoding, markup: bool) !Str {
        var pending = EncodingWarnings{};
        defer pending.events.deinit(a);
        l.normalized = try source(a, data, encoding, markup, if (l.out != null) &l.offsets else null, if (l.warnings != null) &pending else null);
        if (l.out) |out| try out.print("_gettoks starts, ts.i=0, ts.edata={d}\n", .{data.len});
        var count: usize = 0;
        if (markup) {
            var scan = Scanner{ .rest = l.normalized, .trace = l };
            var buffer: [2064]u8 = undefined;
            defer l.previous = "";
            while (scan.next()) |raw| {
                try pending.flush(l.warnings, encoding, l.normalized.len - scan.rest.len);
                count += 1;
                if (raw.kind == .text and !raw.raw and l.out != null) l.ampersands(raw.text, scan.rest.len != 0);
                // getscriptdata runs before the per-token print in _gettoks.
                if (raw.kind == .start and raw.is("script")) continue;
                const tok = try scan.joinScript(a, raw);
                if (tok.raw) scan.script = null;
                if (l.verbose and l.out != null) {
                    var line = std.Io.Writer.fixed(&buffer);
                    try @import("htmlinspect.zig").traceToken(&line, null, l.tokenOffset(raw, scan), a, try tok.decodeAttributes(a), scan.rest.len != 0);
                    l.previous = line.buffered();
                    try l.out.?.writeAll(l.previous);
                }
            }
        } else {
            var start: usize = 0;
            while (start < l.normalized.len) {
                start = if (std.mem.findScalarPos(u8, l.normalized, start, '\n')) |i| i + 1 else l.normalized.len;
                try pending.flush(l.warnings, encoding, start);
                count += 1;
                // The plain-text loop prints the next (zeroed) slot.
                if (l.verbose and l.out != null) try l.out.?.writeAll("lex: got token [0]<?>\n");
            }
        }
        try pending.flush(l.warnings, encoding, l.normalized.len);
        if (l.failed) return error.WriteFailed;
        if (l.out) |out| try out.print("lex: returning {d} tokens\n", .{count});
        return l.normalized;
    }
};

pub const Scanner = struct {
    rest: Str,
    script: ?Str = null,
    script_start: Str = "",
    trace: ?*LexTrace = null,

    pub fn joinScript(scan: Scanner, a: std.mem.Allocator, tok: Item) !Item {
        if (!tok.raw or scan.script == null) return tok;
        var ahead = scan;
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendSlice(a, tok.text);
        while (ahead.script != null) try joined.appendSlice(a, ahead.next().?.text);
        var shown = tok;
        shown.text = joined.items;
        return shown;
    }

    // getscriptdata probes every possible tag, including nested markup.
    // If a probe fails to emit a token, C's token rollback also drops the
    // script opener. Limit this recovery to the opener, never earlier tags.
    fn beginScript(s: *Scanner) bool {
        const input = s.rest;
        var pos: usize = 0;
        s.script_start = input;
        var complete = true;
        while (std.mem.findScalarPos(u8, input, pos, '<')) |i| {
            const tail = input[i..];
            if (tail.len == 1) {
                s.script = input[0..i];
                s.rest = "";
                return complete;
            }
            if (tail[1] == '!') {
                // The first rune after the ignored line is copied literally.
                const after = afterDeclaration(tail);
                pos = input.len - after.len + @min(1, after.len);
                continue;
            }
            if (s.trace) |l| l.backup(tail[1 + @as(usize, utf.decode(tail[1..]).?.width) ..], tail[1..]);
            const closing = tail[1] == '/';
            const inside = tail[1 + @as(usize, @intFromBool(closing)) ..];
            var probe_end: ?Str = null;
            if (inside.len != 0) {
                if (inside[0] == '!') {
                    // Only <! skips a line. A </! probe goes through gettag,
                    // which rolls back even a complete comment into raw text.
                    probe_end = afterComment(inside[1..], s.trace);
                } else if (std.ascii.isAlphabetic(inside[0])) {
                    if (tagToken(inside, closing, s.trace)) |tag| {
                        const end = inside[tag.text.len + tag.attrs.len ..];
                        probe_end = end[@intFromBool(end[0] == '>')..];
                        if (closing and tag.is("script")) {
                            if (s.trace) |l| l.backup(probe_end.?, tail);
                            s.script = input[0..i];
                            s.rest = tail;
                            return complete;
                        }
                    }
                } else {
                    if (s.trace) |l| l.backup(inside[utf.decode(inside).?.width..], tail[1..]);
                    probe_end = tail[1..];
                }
            }
            if (probe_end == null) {
                if (s.trace) |l| l.rewindIncomplete(tail[1..]);
                complete = false;
            }
            if (s.trace) |l| l.backup(probe_end orelse tail[1..], tail);
            pos = i + 1;
        }
        s.script = input;
        s.rest = "";
        return complete;
    }

    fn afterDeclaration(input: Str) Str {
        const eol = std.mem.findAny(u8, input, "\r\n") orelse input.len;
        var tail = input[eol..];
        if (std.mem.startsWith(u8, tail, "\r")) tail = tail[1..];
        if (std.mem.startsWith(u8, tail, "\n")) tail = tail[1..];
        return tail;
    }

    fn afterComment(after_bang: Str, trace: ?*LexTrace) ?Str {
        if (std.mem.startsWith(u8, after_bang, "--")) {
            if (trace) |l| l.comment(after_bang);
            if (std.mem.find(u8, after_bang[2..], "-->")) |end|
                return after_bang[end + 5 ..];
        }
        // Without a complete comment terminator, comment() falls back
        // to the first '>' like other declarations.
        const end = std.mem.findScalar(u8, after_bang, '>') orelse return null;
        return after_bang[end + 1 ..];
    }

    // Omitted declarations and zero bytes can split borrowed script text.
    fn scriptText(s: *Scanner) Item {
        var input = s.script.?;
        var pos: usize = 0;
        while (input.len > 0) {
            if (input[0] == 0) {
                input = input[1..];
            } else if (std.mem.startsWith(u8, input, "<!")) {
                input = afterDeclaration(input);
                if (input.len > 0 and input[0] != 0) {
                    pos = 1;
                    break;
                }
            } else break;
        }
        while (pos < input.len) : (pos += 1) {
            if (input[pos] == 0 or std.mem.startsWith(u8, input[pos..], "<!")) break;
        }
        const remaining = std.mem.trimStart(u8, input[pos..], "\x00");
        s.script = if (remaining.len > 0) remaining else null;
        return .{ .kind = .text, .text = input[0..pos], .raw = true };
    }

    fn dataText(s: *Scanner) ?Item {
        const input = s.rest;
        var i: usize = 0;
        var nonempty = false;
        while (i < input.len and input[i] != '<') {
            const byte = input[i];
            if (byte < ' ' and !std.ascii.isWhitespace(byte)) {
                if (s.trace) |l| l.warn("non-whitespace control character {d} ignored", .{byte});
            }
            if (byte == '&' and std.mem.startsWith(u8, input[i + 1 ..], "#")) {
                if (entity(input[i + 1 ..], false)) |e| {
                    // ampersand returns a signed int. A negative result
                    // ends getdata after consuming the reference.
                    if (e.rune < 0) {
                        s.rest = input[i + 1 + e.size ..];
                        break;
                    }
                    nonempty = nonempty or e.rune != 0;
                    i += 1 + e.size;
                    continue;
                }
            }
            nonempty = nonempty or byte >= ' ' or std.ascii.isWhitespace(byte);
            i += 1;
        } else s.rest = input[i..];
        // _Strndup returns nil for an empty decoded token, ending _gettoks.
        if (!nonempty) {
            s.rest = "";
            return null;
        }
        return .{ .kind = .text, .text = input[0..i] };
    }

    pub fn next(s: *Scanner) ?Item {
        if (s.script != null) return s.scriptText();
        while (s.rest.len > 0) {
            const input = s.rest;
            if (input[0] != '<') return s.dataText();

            // On incomplete markup gettag backs up to just after '<'
            // without publishing a token. The next pass reads the rest.
            s.rest = input[1..];
            const closing = std.mem.startsWith(u8, s.rest, "/");
            const inside = s.rest[@intFromBool(closing)..];
            if (inside.len == 0) {
                if (s.trace) |l| l.incomplete(s.rest);
                continue;
            }
            if (inside[0] == '!') {
                if (afterComment(inside[1..], s.trace)) |end| {
                    s.rest = end;
                } else if (s.trace) |l| l.incomplete(s.rest);
                continue;
            }
            if (!std.ascii.isAlphabetic(inside[0])) {
                if (s.trace) |l| l.backup(inside[utf.decode(inside).?.width..], s.rest);
                return .{ .kind = .text, .text = input[0..1] };
            }
            const tag = tagToken(inside, closing, s.trace) orelse {
                if (s.trace) |l| l.incomplete(s.rest);
                continue;
            };
            // A second '<' implicitly closes the tag and starts the next.
            s.rest = inside[tag.text.len + tag.attrs.len ..];
            if (s.rest[0] == '>') s.rest = s.rest[1..];
            if (!closing and tag.is("script") and !s.beginScript()) return s.scriptText();
            return tag;
        }
        return null;
    }

    fn tagToken(inside: Str, closing: bool, trace: ?*LexTrace) ?Item {
        var size: usize = 1;
        while (size < inside.len and nameChar(inside[size])) size += 1;
        var attrs = Attributes{ .rest = inside[size..] };
        while (attrs.scan(trace)) |entry| {
            // gettag treats exactly -1 from ampersand as end of
            // input. Back up to after '<', even for unknown keys.
            var value = entry.value;
            while (std.mem.find(u8, value, "&#")) |start| {
                value = value[start + 1 ..];
                if (entity(value, true)) |e| {
                    if (e.rune == -1) return null;
                    value = value[e.size..];
                }
            }
        }
        if (trace) |l| {
            if (attrs.rest.len != 0 and attrs.rest[0] == '<') l.warn("unclosed tag", .{});
        }
        if (attrs.rest.len == 0) return null;
        const tail = inside[size .. inside.len - attrs.rest.len];
        return Item{
            .kind = if (closing) .end else .start,
            .text = inside[0..size],
            .attrs = tail,
            .self_closing = std.mem.endsWith(u8, std.mem.trimEnd(u8, tail, whitespace), "/"),
        };
    }
};

pub const Encoding = enum(u8) { ascii = 1, latin1 = 2, utf8 = 3, unicode = 4 };

/// libhtml/utils.c converts counted strings, including embedded zeroes.
/// Unlike the lexer this does not remap Latin-1 punctuation bytes.
pub fn toStr(a: std.mem.Allocator, bytes: Str, encoding: Encoding) ![:0]u32 {
    if (encoding == .unicode) return error.UnsupportedEncoding;
    if (encoding != .utf8) {
        const result = try a.allocSentinel(u32, bytes.len, 0);
        for (bytes, result) |c, *r| r.* = c;
        return result;
    }
    var result: std.ArrayList(u32) = .empty;
    errdefer result.deinit(a);
    var input = bytes;
    while (utf.decode(input)) |r| {
        try result.append(a, r.value);
        input = input[r.width..];
    }
    return result.toOwnedSliceSentinel(a, 0);
}

pub fn fromStr(a: std.mem.Allocator, runes: []const u32, encoding: Encoding) ![:0]u8 {
    if (encoding == .unicode) return error.UnsupportedEncoding;
    const len = if (encoding == .utf8) utf.runenlen(runes) else runes.len;
    const result = try a.allocSentinel(u8, len, 0);
    if (encoding == .utf8) {
        var pos: usize = 0;
        for (runes) |r| {
            var buf: [utf.UTFmax]u8 = undefined;
            const n = utf.runetochar(&buf, r);
            @memcpy(result[pos..][0..n], buf[0..n]);
            pos += n;
        }
    } else {
        const limit: u32 = if (encoding == .ascii) 127 else 255;
        for (runes, result) |r, *c| c.* = if (r > limit) 0x80 else @intCast(r);
    }
    return result;
}

// libhtml/lex.c uses a pre-euro Windows punctuation table for ISO-8859-1.
const winchars = [_]u21{
    8226, 8226, 8226, 8218, 402,  8222, 8230, 8224, 8225,
    710,  8240, 352,  8249, 338,  8226, 8226, 8226, 8226,
    8216, 8217, 8220, 8221, 8226, 8211, 8212, 732,  8482,
    353,  8250, 339,  8226, 8226, 376,
};

fn nextRune(input: *Str, encoding: Encoding) ?u21 {
    if (input.len == 0) return null;
    switch (encoding) {
        .utf8 => {
            if (!utf.fullrune(input.*)) return null;
            const rune = utf.decode(input.*).?;
            input.* = input.*[rune.width..];
            return rune.value;
        },
        .unicode => {
            if (input.len < 2) return null;
            const c = std.mem.readInt(u16, input.*[0..2], .big);
            input.* = input.*[2..];
            return c;
        },
        .ascii, .latin1 => {
            const c = input.*[0];
            input.* = input.*[1..];
            if (encoding == .latin1 and c >= 127 and c <= 159) return winchars[c - 127];
            return c;
        },
    }
}

/// Decode a document before tokenization, preserving literal ampersands.
pub fn sourceText(a: std.mem.Allocator, s: Str, encoding: Encoding) !Str {
    return source(a, s, encoding, false, null, null);
}

pub fn sourceMarkup(a: std.mem.Allocator, s: Str, encoding: Encoding) !Str {
    return source(a, s, encoding, true, null, null);
}

fn source(a: std.mem.Allocator, s: Str, encoding: Encoding, markup: bool, offsets: ?*std.ArrayList(usize), pending: ?*EncodingWarnings) !Str {
    var result = std.Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    var input = s;
    var cr = false;
    var start: usize = 0;
    while (input.len > 0) {
        const byte = input[0];
        const r = nextRune(&input, encoding) orelse break;
        if (pending) |w| {
            if ((encoding == .ascii and byte > 127) or (encoding == .utf8 and byte == 0x80))
                try w.events.append(a, .{ .pos = result.writer.end, .byte = byte });
        }
        const end = s.len - input.len;
        const skip = cr and r == '\n';
        cr = !markup and r == '\r';
        // getdata discards controls only after tag and entity recognition.
        // gettag preserves them in attribute values.
        if (skip) {
            start = end;
            continue;
        }
        if (!markup and r < ' ' and !std.ascii.isWhitespace(@intCast(r))) continue;
        if (offsets) |map| {
            try map.appendNTimes(a, start, utf.runelen(r));
            start = end;
        }
        try utf.write(&result.writer, if (cr) '\n' else r);
    }
    if (offsets) |map| try map.append(a, s.len);
    return result.toOwnedSlice();
}

pub fn decode(a: std.mem.Allocator, s: Str, encoding: Encoding) !Str {
    const normalized = try sourceMarkup(a, s, encoding);
    defer a.free(normalized);
    return decodeEntities(a, normalized);
}

// libhtml/lex.c _chartab is distinct from the tcs entity set.
// _Strncmpci folds only the input, so the uppercase table entries
// cannot match. Binary search also misses the out-of-order ldots.
const entities = std.StaticStringMap(u21).initComptime(.{
    .{ "aacute", 225 },
    .{ "acirc", 226 },
    .{ "acute", 180 },
    .{ "aelig", 230 },
    .{ "agrave", 224 },
    .{ "alpha", 945 },
    .{ "amp", 38 },
    .{ "aring", 229 },
    .{ "atilde", 227 },
    .{ "auml", 228 },
    .{ "beta", 946 },
    .{ "brvbar", 166 },
    .{ "ccedil", 231 },
    .{ "cdots", 8943 },
    .{ "cedil", 184 },
    .{ "cent", 162 },
    .{ "chi", 967 },
    .{ "copy", 169 },
    .{ "curren", 164 },
    .{ "ddots", 8945 },
    .{ "deg", 176 },
    .{ "delta", 948 },
    .{ "divide", 247 },
    .{ "eacute", 233 },
    .{ "ecirc", 234 },
    .{ "egrave", 232 },
    .{ "emdash", 8212 },
    .{ "emsp", 8195 },
    .{ "endash", 8211 },
    .{ "ensp", 8194 },
    .{ "epsilon", 949 },
    .{ "eta", 951 },
    .{ "eth", 240 },
    .{ "euml", 235 },
    .{ "frac12", 189 },
    .{ "frac14", 188 },
    .{ "frac34", 190 },
    .{ "gamma", 947 },
    .{ "gt", 62 },
    .{ "iacute", 237 },
    .{ "icirc", 238 },
    .{ "iexcl", 161 },
    .{ "igrave", 236 },
    .{ "iota", 953 },
    .{ "iquest", 191 },
    .{ "iuml", 239 },
    .{ "kappa", 954 },
    .{ "lambda", 955 },
    .{ "laquo", 171 },
    .{ "ldquo", 8220 },
    .{ "lsquo", 8216 },
    .{ "lt", 60 },
    .{ "macr", 175 },
    .{ "mdash", 8212 },
    .{ "micro", 181 },
    .{ "middot", 183 },
    .{ "mu", 956 },
    .{ "nbsp", 160 },
    .{ "ndash", 8211 },
    .{ "not", 172 },
    .{ "ntilde", 241 },
    .{ "nu", 957 },
    .{ "oacute", 243 },
    .{ "ocirc", 244 },
    .{ "ograve", 242 },
    .{ "omega", 969 },
    .{ "omicron", 959 },
    .{ "ordf", 170 },
    .{ "ordm", 186 },
    .{ "oslash", 248 },
    .{ "otilde", 245 },
    .{ "ouml", 246 },
    .{ "para", 182 },
    .{ "phi", 966 },
    .{ "pi", 960 },
    .{ "plusmn", 177 },
    .{ "pound", 163 },
    .{ "psi", 968 },
    .{ "quad", 8193 },
    .{ "quot", 34 },
    .{ "raquo", 187 },
    .{ "rdquo", 8221 },
    .{ "reg", 174 },
    .{ "rho", 961 },
    .{ "rsquo", 8217 },
    .{ "sect", 167 },
    .{ "shy", 173 },
    .{ "sigma", 963 },
    .{ "sp", 8194 },
    .{ "sup1", 185 },
    .{ "sup2", 178 },
    .{ "sup3", 179 },
    .{ "szlig", 223 },
    .{ "tau", 964 },
    .{ "theta", 952 },
    .{ "thinsp", 8201 },
    .{ "thorn", 254 },
    .{ "times", 215 },
    .{ "trade", 8482 },
    .{ "uacute", 250 },
    .{ "ucirc", 251 },
    .{ "ugrave", 249 },
    .{ "uml", 168 },
    .{ "upsilon", 965 },
    .{ "uuml", 252 },
    .{ "varepsilon", 8712 },
    .{ "varphi", 981 },
    .{ "varpi", 982 },
    .{ "varrho", 1009 },
    .{ "vdots", 8942 },
    .{ "vsigma", 962 },
    .{ "vtheta", 977 },
    .{ "xi", 958 },
    .{ "yacute", 253 },
    .{ "yen", 165 },
    .{ "yuml", 255 },
    .{ "zeta", 950 },
});

// Keep ampersand's signed result until getdata or gettag has handled
// its distinct end-of-input sentinel. Rune conversion comes afterwards.
const Entity = struct { rune: i32, size: usize };

fn entity(input: Str, terminated: bool) ?Entity {
    if (input.len == 0) return null;
    var end: usize = 0;
    var rune: i32 = undefined;
    if (input[0] == '#') {
        const hex = std.mem.startsWith(u8, input, "#x");
        end = if (hex) 2 else 1;
        const base: u8 = if (hex) 16 else 10;
        var value: u32 = 0;
        while (end < input.len) : (end += 1) {
            const digit = std.fmt.charToDigit(input[end], base) catch break;
            value = value *% base +% digit;
        }
        rune = if (value >= 127 and value <= 159) winchars[value - 127] else @bitCast(value);
    } else {
        if (!std.ascii.isAlphabetic(input[0])) return null;
        var key: [10]u8 = undefined; // longest name is varepsilon
        while (end < input.len) : (end += 1) {
            const c = input[end];
            if (!nameChar(c)) break;
            if (end < key.len) key[end] = std.ascii.toLower(c);
        }
        if (end == input.len and !terminated) return null;
        var n = @min(end, key.len);
        while (n != 0) : (n -= 1) {
            if (entities.get(key[0..n])) |r| {
                // ampersand scans the whole name but can push back only
                // the suffix stored in its SMALLBUFSIZE-1 rune buffer.
                if (n != end) return .{ .rune = r, .size = n + (end -| 239) };
                rune = r;
                break;
            }
        } else return null;
    }
    if (end == input.len and !terminated) return null;
    if (end < input.len) switch (input[end]) {
        ';', '\r', '\n' => end += 1,
        else => {},
    };
    return .{ .rune = rune, .size = end };
}

pub fn decodeEntities(a: std.mem.Allocator, s: Str) !Str {
    return decodeData(a, s, false);
}

// At the end of a borrowed slice the following tag or attribute
// delimiter terminates an entity. The end of the document does not.
pub fn decodeData(a: std.mem.Allocator, s: Str, terminated: bool) !Str {
    return decodeToken(a, s, if (terminated) .data else .final_data);
}

fn decodeToken(a: std.mem.Allocator, s: Str, kind: enum { data, final_data, attribute }) !Str {
    const attr = kind == .attribute;
    var result = std.Io.Writer.Allocating.init(a);
    errdefer result.deinit();
    var input = s;
    while (input.len != 0) {
        const index = for (input, 0..) |byte, i| {
            if (byte == '&' or byte == '\r') break i;
            if (attr) {
                if (byte == 0 or byte == '\n' or byte == '\t') break i;
            } else if (byte < ' ' and !std.ascii.isWhitespace(byte)) break i;
        } else break;
        try result.writer.writeAll(input[0..index]);
        const c = input[index];
        input = input[index + 1 ..];
        if (c == '&') {
            if (entity(input, kind != .final_data)) |e| {
                if (attr and e.rune == 0) return result.toOwnedSlice();
                if (e.rune != 0 and (attr or e.rune > 0)) {
                    var buf: [utf.UTFmax]u8 = undefined;
                    const n = utf.runetochar(&buf, @bitCast(e.rune));
                    try result.writer.writeAll(buf[0..n]);
                }
                input = input[e.size..];
            } else try result.writer.writeByte('&');
        } else if (attr) {
            if (c == 0) return result.toOwnedSlice();
            if (c != '\r') try result.writer.writeByte(' ');
        } else if (c == '\r' and !std.mem.startsWith(u8, input, "\n")) try result.writer.writeByte('\n');
    }
    try result.writer.writeAll(input);
    return result.toOwnedSlice();
}

test "libhtml attributes normalize literal whitespace before expanding entities" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]Str{
        "title='a\tb\nc\rd\r\ne&#9;f&#10;g&#13;h'",
        "title='A&amp\nB&#33\nC&copy'",
        "title=a&amp\nb",
        "title='a&#0;b'",
        "title=first TITLE=last",
        "title=first title=''",
    }, [_]Str{ "a b cd e\tf\ng\rh", "A&B!C©", "a&b", "a", "last", "" }) |attrs, expected| {
        var scan = Scanner{ .rest = try std.mem.concat(arena.allocator(), u8, &.{ "<a ", attrs, ">" }) };
        const tag = try scan.next().?.decodeAttributes(arena.allocator());
        try t.expectEqualStrings(expected, tag.attribute("title").?);
        try t.expect(scan.next() == null);
    }
}

test "libhtml decodes attributes once for fields, direct lookups and generic metadata" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<form><input type='pa&#115;sword' size='&#52;' name='a&#x26;amp;'></form>" ++
        "<hr title='first\tvalue' title=last><a href=old HREF='next&amp;more'>go</a>", "", .utf8);
    defer doc.deinit();
    const field = doc.forms.?.fields.?;
    try t.expectEqual(.password, field.ftype);
    try t.expectEqual(4, field.size);
    try t.expectEqualStrings("a&amp;", field.name.?);
    try t.expectEqualStrings("first value", doc.items.?.next.?.genattr.?.title.?);
    try t.expectEqualStrings("next&more", doc.anchors.?.href.?);
}

test "libhtml ampersand accepts prefixes, numeric punctuation and optional delimiters" {
    const t = std.testing;
    for ([_]Str{
        "&AMP &AElig; &apos; &euro; &AMPersand; &notin; &ddots; &varepsilon; &ldots;",
        "A&#147;x&#148; &#x80; &#127! &#0; &#X41; &#x; &#65abc;",
        "a&amp\nb&#33\nc&amp",
        "&amp; &amp &#x41",
    }, [_]Str{
        "& æ &apos; &euro; &ersand; ¬in; ⋱ ∈ &ldots;",
        "A“x” • •!  X41;  Aabc;",
        "a&b!c&amp",
        "& & &#x41",
    }) |input, expected| {
        const decoded = try decodeEntities(t.allocator, input);
        defer t.allocator.free(decoded);
        try t.expectEqualStrings(expected, decoded);
    }
    var doc = try parsehtml(t.allocator, "<title>abc&copy</title><a href='a&AMP'>x&#65</a>", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("abc©", doc.doctitle.?);
    try t.expectEqualStrings("xA", doc.items.?.data.text.s);
    try t.expectEqualStrings("a&", doc.anchors.?.href.?);
}

test "HTML tags, quoted attributes, comments and raw script text" {
    var s = Scanner{ .rest = "<!-- a --><A href='a>b'>text</a><script>a<b</script>" };
    const link = s.next().?;
    try std.testing.expect(link.is("a"));
    try std.testing.expectEqualStrings("a>b", link.attribute("HREF").?);
    try std.testing.expectEqualStrings("text", s.next().?.text);
    try std.testing.expectEqual(.end, s.next().?.kind);
    try std.testing.expect(s.next().?.is("script"));
    try std.testing.expectEqualStrings("a<b", s.next().?.text);
    try std.testing.expect(s.next().?.is("script"));
    try std.testing.expect(s.next() == null);
}

test "libhtml malformed comments and incomplete markup resume at the reference boundary" {
    const t = std.testing;
    for ([_]Str{ "<!--skip>shown", "<!--skip>hidden-->shown", "<!doctype>shown", "</!ignore>shown", "<!--incomplete", "<unfinished", "</" }, [_]Str{ "shown", "shown", "shown", "shown", "!--incomplete", "unfinished", "/" }) |input, expected| {
        var scan = Scanner{ .rest = input };
        try t.expectEqualStrings(expected, scan.next().?.text);
        try t.expect(scan.next() == null);
    }
    var scan = Scanner{ .rest = "<?xml?></ b><" };
    for ([_]Str{ "<", "?xml?>", "<", "/ b>" }) |expected| try t.expectEqualStrings(expected, scan.next().?.text);
    try t.expect(scan.next() == null);
}

test "libhtml tag recovery distinguishes attribute values from unclosed tags" {
    const t = std.testing;
    var scan = Scanner{ .rest = "<b<i !!title='a>b' id=x<y>yes" };
    try t.expect(scan.next().?.is("b"));
    const italic = scan.next().?;
    try t.expect(italic.is("i"));
    try t.expectEqualStrings("a>b", italic.attribute("title").?);
    try t.expectEqualStrings("x<y", italic.attribute("id").?);
    try t.expectEqualStrings("yes", scan.next().?.text);
    scan = .{ .rest = "<a href='path>visible\nnext" };
    try t.expectEqualStrings("path", scan.next().?.attribute("href").?);
    try t.expectEqualStrings("visible\nnext", scan.next().?.text);
    scan = .{ .rest = "<a href='path>visible" };
    try t.expectEqualStrings("a href='path>visible", scan.next().?.text);
}

test "libhtml scripts match complete tag names and skip declaration lines" {
    const t = std.testing;
    var scan = Scanner{ .rest = "<script/>a</scripted></script-x>&amp;<!ignored</script>\r\nx</ScRiPt>yes" };
    try t.expect(scan.next().?.is("script"));
    try t.expectEqualStrings("a</scripted></script-x>&amp;", scan.next().?.text);
    try t.expectEqualStrings("x", scan.next().?.text);
    try t.expectEqual(.end, scan.next().?.kind);
    try t.expectEqualStrings("yes", scan.next().?.text);
    try t.expect(scan.next() == null);

    scan = .{ .rest = "<script><!--\n</script>still raw" };
    _ = scan.next();
    try t.expectEqualStrings("</script>still raw", scan.next().?.text);
    try t.expect(scan.next() == null);

    scan = .{ .rest = "<script></script><style>A<b>X</b></style>" };
    _ = scan.next();
    try t.expectEqualStrings("", scan.next().?.text);
    try t.expectEqual(.end, scan.next().?.kind);
    try t.expect(scan.next().?.is("style"));
    try t.expectEqualStrings("A", scan.next().?.text);
    try t.expect(scan.next().?.is("b"));

    var doc = try parsehtml(t.allocator, "<script/>x</scripted></head>hidden</script><style/>hidden</style>visible", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("visible", doc.items.?.data.text.s);
    try t.expect(doc.items.?.next == null);
}

/// Structured items are distinct from the scanner's borrowed tokens.
pub const items = @import("htmlitems.zig");
pub const MediaType = items.MediaType;
pub const ParseOptions = items.ParseOptions;
pub const parseDocument = items.parseDocument;
pub const parsehtml = items.parsehtml;
pub const parseplain = items.parseplain;
pub const parsehtmlWithTargets = items.parsehtmlWithTargets;
pub const TargetMap = items.TargetMap;
pub const Docinfo = items.Docinfo;
pub const printitems = @import("htmlinspect.zig").printitems;
pub const validitems = @import("htmlinspect.zig").validitems;
pub const Dimen = items.Dimen;
pub const dimenkind = items.dimenkind;
pub const dimenspec = items.dimenspec;

test {
    _ = items;
}

test "libhtml counted string conversion preserves embedded zero and high bytes" {
    const t = std.testing;
    const original = [_]u32{ 'A', 0, 0x80, 0xff, 0x20ac, 0x1f600 };
    for ([_]Encoding{ .ascii, .latin1, .utf8 }, [_]Str{ "A\x00\x80\x80\x80\x80", "A\x00\x80\xff\x80\x80", "A\x00\xc2\x80ÿ€😀" }) |encoding, expected| {
        const bytes = try fromStr(t.allocator, &original, encoding);
        defer t.allocator.free(bytes);
        try t.expectEqualStrings(expected, bytes);
        try t.expectEqual(0, bytes[bytes.len]);
        const runes = try toStr(t.allocator, bytes, encoding);
        defer t.allocator.free(runes);
        try t.expectEqual(0, runes[runes.len]);
        if (encoding == .utf8) {
            try t.expectEqualSlices(u32, &original, runes);
        } else {
            for (runes, bytes) |r, c| try t.expectEqual(c, r);
        }
    }
}

test "libhtml plain text and HTML lexical encodings" {
    const t = std.testing;
    var plain = try parseplain(t.allocator, "<b>&amp;\r\nx\ty\x01\r\x80", "", .latin1);
    defer plain.deinit();
    try t.expectEqual(.plain, plain.mediatype);
    const first = plain.items.?;
    try t.expectEqual(0, first.state);
    try t.expectEqualStrings("<b>&amp;", first.data.text.s);
    try t.expectEqual(17, first.data.text.fnt);
    try t.expectEqualStrings("x       ", first.next.?.data.text.s);
    try t.expectEqualStrings("y", first.next.?.next.?.data.text.s);
    try t.expectEqualStrings("•", first.next.?.next.?.next.?.data.text.s);
    var unicode = try parsehtml(t.allocator, "\x00<\x00b\x00>\x03\xbb\x00<\x00/\x00b\x00>\x00", "", .unicode);
    defer unicode.deinit();
    try t.expectEqualStrings("λ", unicode.items.?.data.text.s);
    try t.expectEqual(12, unicode.items.?.data.text.fnt);
    var ascii = try parseplain(t.allocator, "\x80\xff", "", .ascii);
    defer ascii.deinit();
    try t.expectEqualStrings("\xc2\x80ÿ", ascii.items.?.data.text.s);
}

test "libhtml parseDocument retains the media type and treats non-HTML input literally" {
    const t = std.testing;
    try t.expectEqual(8, @backingInt(MediaType.unknown));
    try t.expectEqual(27, @backingInt(MediaType.html));
    try t.expectEqual(35, @backingInt(MediaType.video_quicktime));
    for ([_]MediaType{ .unknown, .css, .javascript, .xml, .tab_separated_values, .appl_pdf }) |media| {
        var doc = try parseDocument(t.allocator, "<b>text &amp;</b>\r\na\tb", "src", .utf8, .{ .media = media });
        defer doc.deinit();
        try t.expectEqual(media, doc.mediatype);
        const first = doc.items.?;
        try t.expectEqualStrings("<b>text &amp;</b>", first.data.text.s);
        try t.expectEqual(17, first.data.text.fnt);
        try t.expectEqual(0, first.state);
        try t.expectEqualStrings("a       ", first.next.?.data.text.s);
        try t.expectEqual(items.IFbrk, first.next.?.state);
    }
}

test "libhtml build diagnostics validate the result and report empty framesets" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const options = ParseOptions{ .debug_build = &output.writer };
    var doc = try parseDocument(t.allocator, "<b>Hi</b>", "", .utf8, options);
    defer doc.deinit();
    var set = try parseDocument(t.allocator, "<frameset><frame src=x></frameset>", "", .utf8, options);
    defer set.deinit();
    try t.expectEqualStrings("getitems returning:\n Text 'Hi', fnt=12, fg=0 w=0, h=0, a=0, anchor=0\n" ++
        "getitems returning nil\n", output.writer.buffered());
    try t.expectError(error.InvalidItems, parseDocument(t.allocator, "<img src=x width=10000>", "", .utf8, options));
}

test "libhtml lexer traces script lookahead and byte offsets before parsing" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "<script>x</script>λ<b>z</b>", "", .utf8, .{ .debug_lex = &output.writer, .trace_tokens = true });
    defer doc.deinit();
    try t.expectEqualStrings("_gettoks starts, ts.i=0, ts.edata=28\n" ++
        "lex: backup; i=11, savei=10\nlex: backup; i=18, savei=9\n" ++
        "lex: got token [8]'x'\nlex: got token [9]</script>\nlex: got token [18]'λ'\n" ++
        "lex: got token [20]<b>\nlex: got token [23]'z'\nlex: got token [24]</b>\n" ++
        "lex: returning 7 tokens\n", output.writer.buffered());
    try t.expectEqualStrings("λ", doc.items.?.data.text.s);
}

test "libhtml script lookahead rewinds incomplete declarations before emitting raw text" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "before<script>x</!--unfinished", "", .utf8, .{
        .warnings = &output.writer,
        .debug_lex = &output.writer,
        .trace_tokens = true,
    });
    defer doc.deinit();
    try t.expectEqualStrings("_gettoks starts, ts.i=0, ts.edata=30\nlex: got token [0]'before'\n" ++
        "lex: backup; i=17, savei=16\nlex: backup; i=30, savei=18\n" ++
        "warning: incomplete tag at end of page\nlex: backup; i=30, savei=16\n" ++
        "lex: backup; i=16, savei=15\nlex: got token [14]'x</!--unfinished'\n" ++
        "lex: returning 2 tokens\n", output.writer.buffered());
}

test "libhtml quoted attribute probes interleave with entity backups and recover at newline" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const options = ParseOptions{ .warnings = &output.writer, .debug_lex = &output.writer, .trace_tokens = true };
    var quoted = try parseDocument(t.allocator, "<a href='a>b&bad;>c' title='d>e'>x</a>", "", .utf8, options);
    defer quoted.deinit();
    var unmatched = try parseDocument(t.allocator, "<a href='a&bad;>b&bad;\nc'>x</a>", "", .utf8, options);
    defer unmatched.deinit();
    var incomplete = try parseDocument(t.allocator, "before<a href='a>b&bad;", "", .utf8, options);
    defer incomplete.deinit();
    try t.expectEqualStrings("_gettoks starts, ts.i=0, ts.edata=38\nlex: backup; i=20, savei=11\n" ++
        "lex: backup; i=16, savei=13\nlex: backup; i=20, savei=18\nlex: backup; i=32, savei=30\n" ++
        "lex: got token [0]<a title=d>e href=a>b&bad;>c>\nlex: got token [33]'x'\n" ++
        "lex: got token [34]</a>\nlex: returning 3 tokens\n" ++
        "_gettoks starts, ts.i=0, ts.edata=31\nlex: backup; i=14, savei=11\n" ++
        "warning: apparent unmatched quote\nlex: backup; i=23, savei=16\n" ++
        "lex: got token [0]<a href=a&bad;>\nlex: backup; i=21, savei=18\n" ++
        "lex: got token [16]'b&bad;\nc'>x'\nlex: got token [27]</a>\nlex: returning 3 tokens\n" ++
        "_gettoks starts, ts.i=0, ts.edata=23\nlex: got token [0]'before'\n" ++
        "warning: incomplete tag at end of page\nlex: backup; i=23, savei=7\nlex: got token [0]'before'\n" ++
        "lex: backup; i=22, savei=19\nlex: got token [7]'a href='a>b&bad;'\nlex: returning 2 tokens\n", output.writer.buffered());
}

test "libhtml lexer summary includes backups without printing tokens" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "a &foo; < 2", "", .utf8, .{ .debug_lex = &output.writer });
    defer doc.deinit();
    try t.expectEqualStrings("_gettoks starts, ts.i=0, ts.edata=11\nlex: backup; i=6, savei=3\n" ++
        "lex: backup; i=10, savei=9\nlex: returning 3 tokens\n", output.writer.buffered());
}

test "libhtml combined traces preserve positions across CRLF and Latin-1 conversion" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "\xe9\r\nb", "", .latin1, .{
        .media = .plain,
        .debug_build = &output.writer,
        .debug_lex = &output.writer,
        .trace_tokens = true,
    });
    defer doc.deinit();
    try t.expect(std.mem.startsWith(u8, output.writer.buffered(), "_gettoks starts, ts.i=0, ts.edata=4\n" ++
        "lex: got token [0]<?>\nlex: got token [0]<?>\nlex: returning 2 tokens\n" ++
        "build: curstate 0, token [0]'é\n'\nbuild: curstate 80000000, token [3]'b'\n"));
}

test "libhtml level two build diagnostics follow the consumed tokens and state" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const options = ParseOptions{ .debug_build = &output.writer, .trace_tokens = true };
    var doc = try parseDocument(t.allocator, "<title>title</title><!-- x --><P id=x title='a &amp; b' id=y other=z>" ++
        "Hi &amp; bye</p><x></x><script>x<!a\ny</script>", "", .utf8, options);
    defer doc.deinit();
    try t.expectEqualStrings("build: curstate 4000000, token <title>\n" ++
        "build: curstate 4000000, token </title>\n" ++
        "build: curstate 4000000, token <p id=y title=a & b id=x>\n" ++
        "build: curstate 84000000, token 'Hi & bye'\n" ++
        "build: curstate 4000000, token </p>\n" ++
        "build: curstate c4000000, token <?>\n" ++
        "build: curstate c4000000, token <?>\n" ++
        "build: curstate c4000000, token <script>\n" ++
        "build: curstate c4000000, token 'xy'\n" ++
        "build: curstate c4000000, token </script>\n" ++
        "getitems returning:\nbrk(0) Text 'Hi & bye', fnt=2, fg=0 w=0, h=0, a=0, anchor=0\n", output.writer.buffered());
}

test "libhtml plain text build trace uses one token per literal line" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "a\r\nb\tc", "", .utf8, .{ .debug_build = &output.writer, .trace_tokens = true, .media = .plain });
    defer doc.deinit();
    try t.expect(std.mem.startsWith(u8, output.writer.buffered(), "build: curstate 0, token 'a\n'\n" ++
        "build: curstate 80000000, token 'b\tc'\ngetitems returning:\n"));
}

test "libhtml printitems preserves the reference diagnostic format" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<b>Hi</b><hr size=4 width=20%>", "", .utf8);
    defer doc.deinit();
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try printitems(&output.writer, doc.items, "items");
    try t.expect(try validitems(&output.writer, doc.items));
    try t.expectEqualStrings("items\n Text 'Hi', fnt=12, fg=0 w=0, h=0, a=0, anchor=0\n" ++
        "brk(0)Rule size=4, al=center, wspec=20% w=0, h=0, a=0, anchor=0\n", output.writer.buffered());
}

test "libhtml validitems reports nested failures and rejects missing grid slots safely" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<table><tr><td><img src=x width=9999></table>", "", .utf8);
    defer doc.deinit();
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try t.expect(try validitems(&output.writer, null));
    try t.expect(try validitems(&output.writer, doc.items));
    doc.images.?.imwidth = 10000;
    try t.expect(!try validitems(&output.writer, doc.items));
    try t.expect(std.mem.startsWith(u8, output.writer.buffered(), "invalid item: Image src=x"));
    try t.expect(std.mem.find(u8, output.writer.buffered(), "\n\ninvalid item: brk(0)Table tableid=1") != null);
    doc.images.?.imwidth = 1;
    doc.tables.?.rows[0].ascent = -9999;
    try t.expect(try validitems(&output.writer, doc.items));
    doc.tables.?.rows[0].ascent = -10000;
    try t.expect(!try validitems(&output.writer, doc.items));
    doc.tables.?.rows[0].ascent = 0;
    doc.tables.?.grid[0][0] = null;
    try t.expect(!try validitems(&output.writer, doc.items));
}

test "libhtml float layout preserves child dimensions, state and anchor isolation" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<pre><a href=x><img src=x align=left ismap id=i></a></pre>" ++
        "<table align=right id=t><tr><td>x</table>", "", .utf8);
    defer doc.deinit();
    const first = doc.items.?;
    const image = first.floating.?;
    try t.expectEqual(0x84000000, first.state);
    try t.expectEqual(1, first.anchorid);
    try t.expectEqualStrings("i", first.genattr.?.id.?);
    try t.expectEqual(.left, image.side);
    try t.expect(!image.infloats and image.nextfloat == null);
    try t.expectEqual(items.IFsmap, image.item.state);
    try t.expect(image.item.data.image == first.data.float);
    try t.expect(image.item.genattr == null);
    try t.expectEqual(0, image.item.anchorid);
    const second = first.next.?;
    const table = second.floating.?;
    try t.expectEqual(0xc4000000, second.state);
    try t.expectEqual(.right, table.side);
    try t.expectEqual(0, table.item.state);
    try t.expect(table.item.data.table == second.data.float_table);
    try t.expectEqual(@import("draw.zig").ZR, table.item.r);
    try t.expectEqual(@import("draw.zig").ZP, table.item.data.table.cells.?.pos);

    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    image.item.width = 37;
    try printitems(&output.writer, first, "layout");
    try t.expect(std.mem.find(u8, output.writer.buffered(), "map= w=37, h=0, a=0, anchor=0\n\n\t w=0, h=0, a=0, anchor=1") != null);
    try t.expect(try validitems(&output.writer, first));
    image.item.width = 10000;
    try t.expect(!try validitems(&output.writer, first));
}

test "libhtml image list shares layout items for inline, floating, form and background images" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<body background=bg><a href=x><img src=abc ismap><img src=def ismap align=left></a>" ++
        "<form><input type=image src=ghi width=15></form>", "doc", .utf8);
    defer doc.deinit();
    const button = doc.images.?;
    const floating = button.nextimage.?;
    const linked = floating.nextimage.?;
    const bg = linked.nextimage.?;
    try t.expect(bg == doc.backgrounditem);
    try t.expect(linked.item == doc.items);
    try t.expectEqual(1, linked.item.?.anchorid);
    try t.expectEqual(0x04400000, linked.item.?.state);
    try t.expect(floating.item == &linked.item.?.next.?.floating.?.item);
    try t.expectEqual(items.IFsmap, floating.item.?.state);
    for ([_]*items.Iimage{ button, bg }) |img| {
        const item = img.item.?;
        try t.expect(item.data.image == img);
        try t.expect(item.next == null and img.aux == null);
        try t.expectEqual(0, item.state);
        try t.expectEqual(0, item.anchorid);
        try t.expectEqual(0, item.width);
    }
    try t.expectEqual(15, button.imwidth);
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    try t.expect(try validitems(&output.writer, doc.items));
    button.item.?.width = 10000;
    try t.expect(!try validitems(&output.writer, doc.items));
}

test "libhtml filters literal controls in data after recognizing markup and entities" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "<b\x01r>x&amp\x01;A&#\x0165;B\x01C\r\x01\n" ++
        "<img alt='a\x01b' src='a\x00b'><img src=c\x01d><img src\x0b=\x0bx>", "doc", .utf8);
    defer doc.deinit();
    const text = doc.items.?.data.text;
    try t.expectEqual(12, text.fnt);
    try t.expectEqualStrings("x&;A65;BC ", text.s);
    const first = doc.items.?.next.?;
    try t.expectEqualStrings("a\x01b", first.data.image.altrep.?);
    try t.expectEqualStrings("a", first.data.image.imsrc);
    try t.expectEqualStrings("c\x01d", first.next.?.data.image.imsrc);
    try t.expectEqualStrings("x", first.next.?.next.?.data.image.imsrc);
    const decoded = try decode(t.allocator, "\r\x01\n&#1;", .utf8);
    defer t.allocator.free(decoded);
    try t.expectEqualStrings("\n\n\x01", decoded);
}

test "libhtml empty data ends tokenization and signed numeric overflow ends a run" {
    const t = std.testing;
    for ([_]Str{ "<b>\x01<i>tail", "<b>&#0;<i>tail", "<b>&#4294967295;<i>tail", "<b>&#4294967296;<i>tail" }) |input| {
        var scan = Scanner{ .rest = input };
        try t.expect(scan.next().?.is("b"));
        try t.expect(scan.next() == null);
        try t.expect(scan.next() == null);
    }
    var scan = Scanner{ .rest = "q&#4294967295;x<i>tail" };
    try t.expectEqualStrings("q", scan.next().?.text);
    try t.expectEqualStrings("x", scan.next().?.text);
    try t.expect(scan.next().?.is("i"));
    try t.expectEqualStrings("tail", scan.next().?.text);
    var doc = try parsehtml(t.allocator, "<b>\x01 <i>tail", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("tail", doc.items.?.data.text.s);
}

test "libhtml long entity names replay only the suffix held by the lexer" {
    const t = std.testing;
    const suffix = @as([263]u8, @splat('z')) ++ "end;!";
    const result = try decodeEntities(t.allocator, "&amp" ++ suffix);
    defer t.allocator.free(result);
    try t.expectEqualStrings("&" ++ @as([233]u8, @splat('z')) ++ "end;!", result);
    const unknown = try decodeEntities(t.allocator, "&unknown" ++ suffix);
    defer t.allocator.free(unknown);
    try t.expectEqualStrings("&unknown" ++ suffix, unknown);
}

test "libhtml gettag abandons a tag only for the signed minus-one entity sentinel" {
    const t = std.testing;
    for ([_][3]Str{
        .{ "<img src='a&#4294967295;b'>tail", "img src='a", "b'>tail" },
        .{ "<img src=a&#xffffffff;b>tail", "img src=a", "b>tail" },
        .{ "<img custom='a&#xFFFFFFFF;'>tail", "img custom='a", "'>tail" },
        .{ "<img alt=a&#xFFFFFFFF>tail", "img alt=a", ">tail" },
        .{ "<img alt='a&#8589934591;b'>tail", "img alt='a", "b'>tail" },
    }) |case| {
        var scan = Scanner{ .rest = case[0] };
        for (case[1..]) |expected| {
            const tok = scan.next().?;
            try t.expectEqual(.text, tok.kind);
            try t.expectEqualStrings(expected, tok.text);
        }
        try t.expect(scan.next() == null);
    }
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_][2]Str{
        .{ "<img alt='a&#4294967294;b'>tail", "a�b" },
        .{ "<img alt=a&#x80000000;b>tail", "a�b" },
        .{ "<img alt=a&#x100000041;b>tail", "aAb" },
        .{ "<img alt=a&#x100000000;b>tail", "a" },
        .{ "<img alt=a&#x110000;b>tail", "a�b" },
    }) |case| {
        var scan = Scanner{ .rest = case[0] };
        const tag = try scan.next().?.decodeAttributes(arena.allocator());
        try t.expect(tag.is("img"));
        try t.expectEqualStrings(case[1], tag.attribute("alt").?);
        try t.expectEqualStrings("tail", scan.next().?.text);
    }
}

test "libhtml script probes use ordinary tag recovery and retain raw text" {
    const t = std.testing;
    for ([_]Str{ "x<foo", "x</", "x</!", "x</!--oops", "z</script ", "z</script", "z</script bad='oops>shown", "x<y+z" }) |data| {
        const markup = try std.mem.concat(t.allocator, u8, &.{ "<script>", data });
        defer t.allocator.free(markup);
        var scan = Scanner{ .rest = markup };
        const tok = scan.next().?;
        try t.expect(tok.raw);
        try t.expectEqualStrings(data, tok.text);
        try t.expect(scan.next() == null);
    }
    var doc = try parsehtml(t.allocator, "<script>x&amp;<foo title='unterminated</script>visible", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("x&amp;<foo title='unterminated", doc.items.?.data.text.s);
    try t.expectEqualStrings("visible", doc.items.?.next.?.data.text.s);
    var scan = Scanner{ .rest = "<script>x<y+z</script>visible" };
    try t.expect(scan.next().?.is("script"));
    try t.expectEqualStrings("x<y+z", scan.next().?.text);
    try t.expectEqual(.end, scan.next().?.kind);
    try t.expectEqualStrings("visible", scan.next().?.text);
}

test "libhtml script data omits NUL and a final solitary angle bracket" {
    const t = std.testing;
    var scan = Scanner{ .rest = "<script>a\x00b\x01c\x00</script>tail" };
    try t.expect(scan.next().?.is("script"));
    try t.expectEqualStrings("a", scan.next().?.text);
    try t.expectEqualStrings("b\x01c", scan.next().?.text);
    try t.expectEqual(.end, scan.next().?.kind);
    try t.expectEqualStrings("tail", scan.next().?.text);
    scan = .{ .rest = "<script>z<" };
    try t.expect(scan.next().?.is("script"));
    try t.expectEqualStrings("z", scan.next().?.text);
    try t.expect(scan.next() == null);
}

test "libhtml layout tags and per-item form control data match html.h" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "a<hr><img src=x><form><input name=q><input type=image src=x></form>" ++
        "<table><tr><td>a</table><img src=y align=left><table align=right><tr><td>cell</table>&nbsp;", "", .utf8);
    defer doc.deinit();
    var current = doc.items;
    var control: u8 = 0;
    for ([_]u8{ 0, 1, 2, 3, 3, 4, 5, 5, 6 }) |expected| {
        const item = current.?;
        try t.expectEqual(expected, @backingInt(item.tag()));
        if (item.tag() == .formfield) {
            const field = item.data.formfield;
            try t.expect(item.form_aux == null);
            item.form_aux = &control;
            try t.expectEqual(-1, field.ctlid);
            if (field.image) |img| try t.expect(img.aux == null);
        }
        if (item.floating) |wrapper| {
            try t.expectEqual(if (wrapper.side == .left) items.Item.Tag.image else .table, wrapper.item.tag());
        }
        current = item.next;
    }
    try t.expect(current == null);
}

test "libhtml warnings report lexer issues before ignored markup and skipped items" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "<script>x</script><SPAN data-name=n>Hi</SPAN><p id=foo>z<IMG usemap=foo>", "", .utf8, .{ .warnings = &output.writer });
    defer doc.deinit();
    try t.expectEqualStrings("warning: unknown attribute name data-name\n" ++
        "warning: <SCRIPT> ignored\nwarning: skipping item:  nowrap Text 'x', fnt=2, fg=0 w=0, h=0, a=0, anchor=0\n\n" ++
        "warning: unimplemented HTML tag: span\nwarning: unimplemented HTML tag: span\n" ++
        "warning: can't handle non-local map foo\nwarning: <img> has no src attribute\n", output.writer.buffered());
    try t.expectEqualStrings("Hi", doc.items.?.data.text.s);
    var short = std.Io.Writer.fixed(&.{});
    try t.expectError(error.WriteFailed, parseDocument(t.allocator, "<p bad=x>", "", .utf8, .{ .warnings = &short }));
    try t.expectError(error.WriteFailed, parseDocument(t.allocator, "<img>", "", .utf8, .{ .warnings = &short }));
}

test "libhtml warnings preserve form defaults and invalid field IDs" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "<FORM enctype=multipart><input type=bad><input type=checkbox>" ++
        "<input type=radio><input type=image></form><textarea>hi</textarea>", "", .utf8, .{ .warnings = &output.writer });
    defer doc.deinit();
    try t.expectEqualStrings("form enctype multipart not handled\nwarning: name not found in table lookup: bad\n" ++
        "warning: checkbox form field missing name\nwarning: radio form field missing name or value\n" ++
        "warning: image form field missing src\n<TEXTAREA> not inside <FORM>\n", output.writer.buffered());
    try t.expectEqual(4, doc.forms.?.nfields);
    try t.expectEqual(.text, doc.forms.?.fields.?.ftype);
}

test "libhtml skipped text still updates whitespace and nonbreaking state" {
    const t = std.testing;
    var doc = try parsehtml(t.allocator, "a<noframes>&nbsp;</noframes>b<p><script>hi</script>  y  <b>z</b>", "", .utf8);
    defer doc.deinit();
    const second = doc.items.?.next.?;
    try t.expectEqual(items.IFwrap | items.IFnobrk, second.state);
    try t.expectEqualStrings("b", second.data.text.s);
    try t.expectEqualStrings("y ", second.next.?.data.text.s);
}

test "libhtml warning order follows numeric parsing and list marker generation" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try parseDocument(t.allocator, "<hr size=8pt width=2px noshade=yes><hr width=300cm>" ++
        "<ol type=i start=16><li value=17f>hello</ol><basefont size=2px><font size=3px>x</font>", "", .utf8, .{ .warnings = &output.writer });
    defer doc.deinit();
    try t.expectEqualStrings("warning: expected integer, got 8pt\nwarning: unknown units pxs\n" ++
        "warning: expected integer, got yes\nwarning: dimension spec too big: -5098\n" ++
        "warning: unknown list element type i\nwarning: expected integer, got 17f\n" ++
        "warning: unimplemented roman number > 15\nwarning: expected integer, got 2px\n", output.writer.buffered());
    try t.expectEqual(8, doc.items.?.data.rule.size);
}

test "libhtml emits encoding warnings at the corresponding lexer token" {
    const t = std.testing;
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    const options = ParseOptions{ .warnings = &output.writer, .debug_lex = &output.writer, .trace_tokens = true };
    var ascii = try parseDocument(t.allocator, "a\x80<b>\xff", "", .ascii, options);
    defer ascii.deinit();
    try t.expectEqualStrings("_gettoks starts, ts.i=0, ts.edata=6\n" ++
        "non-ascii char (80) when US-ASCII specified\nlex: got token [0]'a\u{80}'\nlex: got token [2]<b>\n" ++
        "non-ascii char (ff) when US-ASCII specified\nlex: got token [5]'ÿ'\nlex: returning 3 tokens\n", output.writer.buffered());
    output.writer.end = 0;
    var utf8 = try parseDocument(t.allocator, "a\x80\xff\xc2\x90<b>\x80", "", .utf8, options);
    defer utf8.deinit();
    try t.expectEqualStrings("_gettoks starts, ts.i=0, ts.edata=9\n" ++
        "warning: invalid utf-8 sequence (starts with 80)\nlex: got token [0]'a��\u{90}'\n" ++
        "lex: got token [5]<b>\nlex: returning 2 tokens\n", output.writer.buffered());
}
