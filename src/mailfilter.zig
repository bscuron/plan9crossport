// Native equivalents of the Upas profile scripts, with no temporary token files.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;
const Command = @import("command.zig").Command;
const bayes = @import("bayes.zig");
const msgtok = @import("msgtok.zig");
const mail = @import("mail.zig");
const mailbox = @import("mailbox.zig");
fn features(a: Alloc, data: Str, now: i64) !bayes.Profile {
    const msg = try mailbox.Message.parse(a, data, 0);
    var body = Io.Writer.Allocating.init(a);
    try msg.text(&body.writer);
    var text = Io.Writer.Allocating.init(a);
    try text.writer.writeAll(msg.unixheader);
    try text.writer.writeAll(try mailbox.words(a, msg.header));
    try text.writer.writeByte('\n');
    if (std.mem.startsWith(u8, body.written(), "From ")) try text.writer.writeByte(' ');
    try text.writer.writeAll(try std.mem.replaceOwned(u8, a, body.written(), "\nFrom ", "\n From "));
    try text.writer.writeByte('\n');
    var tokens = Io.Writer.Allocating.init(a);
    try msgtok.tokenize(a, text.written(), msgtok.program_data, 20, false, &tokens.writer);
    var it = std.mem.tokenizeScalar(u8, tokens.written(), '\n');
    var p = bayes.Profile{};
    while (it.next()) |token| try p.increment(a, token, 1, now);
    return p;
}
fn children(io: Io, a: Alloc, env: *const Env, path: Str) ![]usize {
    var ids: std.ArrayList(usize) = .empty;
    if (Io.Dir.cwd().openDir(io, path, .{ .iterate = true })) |dir| {
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| try ids.append(a, std.fmt.parseInt(usize, e.name, 10) catch continue);
    } else |err| {
        if (err != error.FileNotFound or std.fs.path.isAbsolute(path)) return err;
        var listing = Io.Writer.Allocating.init(a);
        const status = try @import("client.zig").run(io, a, env.get("USER") orelse env.get("USERNAME") orelse "none", env.get("NAMESPACE"), env.get("DISPLAY"), &.{ "ls", "--", try a.dupeSentinel(u8, path, 0) }, &listing.writer);
        if (status != 0) return error.MailboxUnavailable;
        var lines = std.mem.tokenizeScalar(u8, listing.written(), '\n');
        while (lines.next()) |key| try ids.append(a, std.fmt.parseInt(usize, key, 10) catch continue);
    }
    std.mem.sort(usize, ids.items, {}, std.sort.asc(usize));
    return ids.items;
}
pub fn run(io: Io, gpa: Alloc, env: *const Env, cmd: Command, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    if (args.len == 0) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return error.NoHome;
    const path = args[0];
    const multiple = cmd == .spambox or cmd == .unspambox;
    const ids: []const usize = if (multiple) try children(io, a, env, path) else &.{0};
    if (ids.len == 0) {
        try out.print("no messages in {s}\n", .{path});
        return 1;
    }
    var profiles = [_]bayes.Profile{ .{}, .{} };
    for (&profiles, [_]Str{ "_prof.mbox", "_prof.spam" }) |*p, name| {
        const file = try std.fs.path.join(a, &.{ home, "mail", name });
        try p.load(io, a, file, 1, now);
    }
    if (multiple) try out.writeAll("adding");
    for (ids) |id| {
        var msg_arena = std.heap.ArenaAllocator.init(gpa);
        defer msg_arena.deinit();
        const m = msg_arena.allocator();
        const source = if (multiple) try std.fmt.allocPrint(m, "{s}/{d}", .{ path, id }) else path;
        const p = try features(m, try mail.load(io, m, env, source), now);
        if (cmd == .isspam) {
            var score = bayes.Score{};
            try score.classify(&profiles, &p, 15);
            try out.print("{s} {d:.6}\n", .{ profiles[score.best].name, score.prob });
            for (score.words[0..score.len]) |w| try out.print("  {s} {d:.6}\n", .{ w.key, w.prob[score.best] });
            if (score.best == 1) {
                try out.writeAll("spam\n");
                return 0;
            }
            try out.writeAll("ok\n");
            return 1;
        }
        if (multiple) try out.print("  {d}", .{id});
        for (p.table.keys(), p.table.values()) |key, value| {
            const k = try a.dupe(u8, key);
            const change = if (cmd == .spam or cmd == .spambox) value.count else -value.count;
            try profiles[0].increment(a, k, -change, now);
            try profiles[1].increment(a, k, change, now);
        }
    }
    for (&profiles) |*p| try p.save(io, a, p.name, now);
    return 0;
}

const regexp = @import("regexp.zig");
const memory_limit = 64 * 1024;
const message_limit = 128 * 1024 * 1024;
const block_size = 4096;

const Spill = struct {
    file: ?Io.File = null,
    len: usize = 0,
    oversized: bool = false,

    fn read(io: Io, a: Alloc, env: *const Env, input: *Io.Reader, prefix: usize) !Spill {
        if (prefix < memory_limit) return .{};
        const dir = env.get("TMPDIR") orelse env.get("TEMP") orelse if (@import("builtin").os.tag == .windows) "." else "/var/tmp";
        const name = try std.fs.path.join(a, &.{ dir, "mtXXXXXX" });
        const file = try @import("path.zig").opentemp(io, .cwd(), name, .{ .remove_on_close = true });
        errdefer file.close(io);
        var spill = Spill{ .file = file };
        var buf: [block_size]u8 = undefined;
        while (true) {
            const n = try input.readSliceShort(&buf);
            if (n == 0) break;
            try file.writePositionalAll(io, buf[0..n], spill.len);
            spill.len += n;
            if (prefix + spill.len > message_limit) {
                // m_read_to_file sets size to -1. m_print still emits
                // generated headers, but m_escape then writes no body.
                spill.oversized = true;
                break;
            }
        }
        return spill;
    }

    fn write(spill: Spill, io: Io, out: *Io.Writer) !void {
        const file = spill.file orelse return;
        var buf: [block_size]u8 = undefined;
        var offset: usize = 0;
        while (offset < spill.len) {
            const n = try file.readPositionalAll(io, &buf, offset);
            if (n == 0) return error.UnexpectedEndOfFile;
            try escapeBlock(buf[0..n], out);
            offset += n;
        }
    }
};

// m_escape treats each m_get result as a separate block. A final partial
// line is copied directly, even when the following block completes it.
fn escapeBlock(bytes: Str, out: *Io.Writer) !void {
    var raw = bytes;
    while (std.mem.findScalar(u8, raw, '\n')) |end| {
        if (std.mem.startsWith(u8, raw, "From ")) try out.writeByte(' ');
        try out.writeAll(raw[0 .. end + 1]);
        raw = raw[end + 1 ..];
    }
    try out.writeAll(raw);
}

const Envelope = struct {
    sender: Str,
    date: ?Str,
    raw: Str,
    headers: Headers = .{},

    fn parse(a: Alloc, bytes: Str, fallback: Str) !Envelope {
        var input = Io.Reader.fixed(bytes);
        return read(a, &input, fallback);
    }

    fn read(a: Alloc, input: *Io.Reader, fallback: Str) !Envelope {
        // common/mail.c FROMRE and REMFROMRE. A plain From line is
        // recognized only before any remote hops (send/message.c).
        const prefix = "^>?From[ \t]+((\".*\")?[^\" \t]+?(\".*\")?[^\" \t]+?)[ \t]+(.+)";
        var remote = try regexp.compile(a, prefix ++ "[ \t]+remote[ \t]+from[ \t]+(.*)\n$", .{ .libregexp = true });
        defer remote.deinit();
        var local = try regexp.compile(a, prefix ++ "\n$", .{ .libregexp = true });
        defer local.deinit();
        var hops = Io.Writer.Allocating.init(a);
        var sender: Str = "";
        var date: ?Str = null;
        var body = Io.Writer.Allocating.init(a);
        while (true) {
            const line = input.peekDelimiterInclusive('\n') catch |err| switch (err) {
                error.StreamTooLong, error.EndOfStream => break,
                else => return err,
            };
            if (line.len > 8192) break;
            input.toss(line.len);
            const match = try remote.find(line, 0) orelse (if (date == null) try local.find(line, 0) else null) orelse {
                // m_read retains this first non-envelope line before
                // requesting a further VMLIMIT bytes with s_read.
                try body.writer.writeAll(line);
                break;
            };
            const from = match.groups[1].?;
            sender = try a.dupe(u8, line[from.start..from.end]);
            const stamp = match.groups[4].?;
            date = try a.dupe(u8, line[stamp.start..stamp.end]);
            const system = match.groups[5] orelse break;
            if (system.start < system.end) try hops.writer.print("{s}!", .{line[system.start..system.end]});
        }
        const space = try body.writer.writableSliceGreedy(memory_limit);
        const n = try input.readSliceShort(space[0..memory_limit]);
        body.writer.advance(n);
        const raw = body.written();
        try hops.writer.writeAll(sender);
        const full = if (hops.written().len != 0) hops.written() else fallback;
        return .{ .sender = if (std.mem.cutScalar(u8, full, '!')) |v| v[1] else full, .date = date, .raw = raw };
    }
};

// A rejected -h match leaves a range in the body even though filter.c
// passes the sender as the next regexec's beginning-of-line pointer.
// libregexp's initial literal/anchor scan can jump past the saved end;
// regexec1 tests for equality with that end after advancing.
fn resumeRule(re: *const regexp.Regex, text: Str, range: regexp.Span) ?regexp.Span {
    const start = switch (re.code.items[re.start].op) {
        .bol => (std.mem.findScalarPos(u8, text, range.start, '\n') orelse return null) + 1,
        .char => |c| if (c < 128) std.mem.findScalarPos(u8, text, range.start, @intCast(c)) orelse return null else return range,
        else => return range,
    };
    if (range.start == range.end) return null;
    return .{ .start = start, .end = if (start > range.end) text.len else range.end };
}

fn destination(a: Alloc, m: *const Envelope, args: []const [:0]const u8, header: bool, body: bool) !Str {
    // findbody looks for a blank line, even for non-RFC headers. The
    // match may cross that boundary as long as it begins in the header.
    const text = std.mem.sliceTo(m.raw, 0);
    const boundary = if (std.mem.startsWith(u8, text, "\n")) 0 else if (std.mem.find(u8, text, "\n\n")) |i| i + 1 else text.len;
    // MAXPATHLEN in upas/common/sys.h includes the terminating NUL.
    const path = try a.alloc(u8, 128);
    var captures: [10]regexp.Resub = @splat(null);
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        var diagnostic: Str = undefined;
        var re = regexp.compileDiagnostic(a, args[i], .{ .libregexp = true, .libregexp_bol_scan = true }, &diagnostic) catch |err| {
            if (err == error.OutOfMemory) return err;
            std.debug.print("regerror: {s}\n", .{diagnostic});
            return error.BadRule;
        };
        defer re.deinit();
        // filter.c reuses match[0] even after -h rejects a body match.
        // Its byte range then bounds the next rule's first regexec.
        const first = if (captures[0] != null) text else m.sender;
        for ([_]Str{ first, text }, 0..) |target, j| {
            if (j != 0 and !header) break;
            if (captures[0]) |range| {
                captures[0] = resumeRule(&re, text, range);
                if (captures[0] == null) continue;
            }
            if (!try regexp.regexec(&re, target, &captures)) continue;
            if (j != 0 and !body and captures[0].?.start >= boundary) continue;
            if (i + 1 == args.len) return error.MissingDestination;
            return regexp.regsub(target, args[i + 1], path, &captures);
        }
    }
    return path[0..@import("utf.zig").strecpy(path, args[1])];
}
const calendar = @import("calendar.zig");

const Equiv = struct {
    hosts: std.StringHashMapUnmanaged(void) = .empty,

    fn load(a: Alloc, list: Str) !Equiv {
        var equiv = Equiv{};
        // skipequiv.c reads complete Brdline records, with commas and
        // whitespace as delimiters and case-sensitive host comparisons.
        var lines = std.mem.splitScalar(u8, list, '\n');
        while (lines.next()) |line| {
            if (lines.index == null or line.len >= 8192) break;
            var words = std.mem.tokenizeAny(u8, line, " \t,");
            while (words.next()) |word| try equiv.hosts.put(a, word, {});
        }
        return equiv;
    }

    fn addressField(name: Str) bool {
        // The C lexer spells RETURN_PATH with an underscore.
        if (std.ascii.eqlIgnoreCase(name, "return_path")) return true;
        const key = if (std.ascii.startsWithIgnoreCase(name, "resent-")) name[7..] else name;
        for ([_]Str{ "from", "sender", "reply-to", "to", "cc", "bcc" }) |field|
            if (std.ascii.eqlIgnoreCase(key, field)) return true;
        return false;
    }

    fn keyword(name: Str) bool {
        if (addressField(name)) return true;
        for ([_]Str{ "date", "resent-date", "remote", "subject", "precedence", "mime-version", "content-type", "message-id", "received", "mailer" }) |key|
            if (std.ascii.eqlIgnoreCase(name, key)) return true;
        return false;
    }

    const Token = struct {
        start: usize,
        end: usize,
        // Zero denotes a word, otherwise the RFC punctuation byte.
        kind: u8,
    };

    fn tokenize(a: Alloc, text: Str) ![]const Token {
        var tokens: std.ArrayList(Token) = .empty;
        var i: usize = 0;
        while (i < text.len) {
            if (std.ascii.isWhitespace(text[i])) {
                i += 1;
                continue;
            }
            // yywhite retains nested comments as part of the whitespace
            // after a token. They are copied when concatenating addresses.
            if (text[i] == '(') {
                var depth: usize = 1;
                i += 1;
                while (depth != 0 and i < text.len) : (i += 1) switch (text[i]) {
                    '\\' => i += @intFromBool(i + 1 < text.len),
                    '(' => depth += 1,
                    ')' => depth -= 1,
                    else => {},
                };
                continue;
            }
            const start = i;
            const punctuation = "@<>:,;";
            const kind = if (std.mem.findScalar(u8, punctuation, text[i]) != null) text[i] else 0;
            if (kind != 0) {
                i += 1;
            } else {
                var quoted = false;
                while (i < text.len) : (i += 1) {
                    const c = text[i];
                    if (c == '\\') {
                        i += @intFromBool(i + 1 < text.len);
                    } else if (c == '"') {
                        quoted = !quoted;
                    } else if (!quoted and (c == '(' or std.ascii.isWhitespace(c) or std.mem.findScalar(u8, punctuation, c) != null)) break;
                }
            }
            try tokens.append(a, .{ .start = start, .end = i, .kind = kind });
        }
        return tokens.items;
    }

    const AddressParser = struct {
        value: Str,
        tokens: []const Token,
        i: usize = 0,
        copied: usize = 0,
        out: *Io.Writer,
        equiv: *const Equiv,

        fn take(p: *AddressParser, kind: u8) bool {
            if (p.i == p.tokens.len or p.tokens[p.i].kind != kind) return false;
            p.i += 1;
            return true;
        }

        fn route(p: *AddressParser) !bool {
            const start = p.i;
            const routed = p.take('@');
            if (routed) {
                if (!p.take(0)) return false;
                while (p.take(',')) {
                    if (!p.take('@') or !p.take(0)) return false;
                }
                if (!p.take(':')) return false;
            }
            if (!p.take(0)) return false;
            if (routed and (p.i == p.tokens.len or p.tokens[p.i].kind != '@')) return false;
            while (p.take('@')) {
                if (!p.take(0)) return false;
            }

            const address = p.tokens[start..p.i];
            try p.out.writeAll(p.value[p.copied..address[0].start]);
            // smtp/rfc822.y concat moves intervening whitespace and
            // nested comments after the joined address, in input order.
            var first = p.value[address[0].start..address[0].end];
            while (std.mem.cutScalar(u8, first, '!')) |pair| {
                if (!p.equiv.hosts.contains(pair[0])) break;
                first = pair[1];
            }
            try p.out.writeAll(first);
            for (address[1..]) |token| try p.out.writeAll(p.value[token.start..token.end]);
            for (address[0 .. address.len - 1], address[1..]) |l, r| try p.out.writeAll(p.value[l.end..r.start]);
            p.copied = address[address.len - 1].end;
            return true;
        }

        fn parse(p: *AddressParser, key: Str) !?usize {
            const name = if (std.ascii.startsWithIgnoreCase(key, "resent-")) key[7..] else key;
            const destination_field = std.ascii.eqlIgnoreCase(name, "to") or std.ascii.eqlIgnoreCase(name, "cc") or std.ascii.eqlIgnoreCase(name, "bcc");
            const route_only = std.ascii.eqlIgnoreCase(key, "return_path");
            const groups = destination_field or std.ascii.eqlIgnoreCase(name, "reply-to");
            const list = groups or std.ascii.eqlIgnoreCase(key, "from");
            var depth: usize = 0;
            if (p.tokens.len != 0 or !destination_field) while (true) {
                const start = p.i;
                if (!route_only) while (p.take(0)) {};
                if (groups and p.i > start and p.take(':')) {
                    if (!p.take(';')) {
                        depth += 1;
                        continue;
                    }
                } else if (!route_only and p.take('<')) {
                    if (p.take('>')) {
                        try p.out.writeAll(p.value[p.copied..p.tokens[p.i - 2].start]);
                        try p.out.writeAll("pOsTmAsTeR");
                        p.copied = p.tokens[p.i - 1].end;
                    } else if (!try p.route() or !p.take('>')) return null;
                } else {
                    if (p.i > start + 1 or (p.i > start and p.i < p.tokens.len and p.tokens[p.i].kind == ':')) return null;
                    p.i = start;
                    if (!try p.route()) return null;
                    // A bare mailbox word needs a delimiter to distinguish
                    // it from the beginning of a display phrase.
                    if (!route_only and p.i == start + 1) {
                        if (p.i == p.tokens.len and !std.mem.endsWith(u8, p.value, "\n")) return null;
                        if (p.i < p.tokens.len and p.tokens[p.i].kind == '>') return null;
                    }
                }
                while (depth > 0 and p.take(';')) depth -= 1;
                if (!list or !p.take(',')) break;
            };
            if (depth != 0) return null;
            // A completed field can reduce before an unexpected word.
            // rfc822cruft resumes at node->end + 1 in that case.
            const end = if (p.i < p.tokens.len) p.tokens[p.i].start else p.value.len;
            try p.out.writeAll(p.value[p.copied..end]);
            return end;
        }
    };

    fn rewrite(e: *const Equiv, a: Alloc, raw: Str, headers: *Headers) !Str {
        // rfc822cruft reconstructs parsed fields before routing. A failed
        // parse is retained as body text unless another field follows it.
        var out = Io.Writer.Allocating.init(a);
        var next: usize = 0;
        var consumed: usize = 0;
        fields: while (next < raw.len) {
            const start = next;
            if (raw[start] == '\n' and consumed < start) {
                // yacc error recovery skips newlines until the next field.
                next += 1;
                continue;
            }
            if (std.ascii.isWhitespace(raw[start]) or raw[start] == '(') break;
            const end = std.mem.findScalarPos(u8, raw, start, '\n') orelse raw.len;
            next = @min(end + 1, raw.len);
            while (next < raw.len and (raw[next] == ' ' or raw[next] == '\t')) {
                const fold = std.mem.findScalarPos(u8, raw, next, '\n') orelse raw.len;
                next = @min(fold + 1, raw.len);
            }
            const bytes = raw[start..next];
            // yylex and yywhite discard NUL bytes in header tokens only.
            const field = if (std.mem.findScalar(u8, bytes, 0) != null) try std.mem.replaceOwned(u8, a, bytes, "\x00", "") else bytes;
            if (std.mem.findScalar(u8, field, ':') == null) continue;
            const tokens = try tokenize(a, field);
            const colon = for (tokens, 0..) |token, i| {
                if (token.kind == ':') break i;
            } else continue;
            if (colon == 0) continue;
            // The lexer attaches comments, folds and other whitespace to
            // the preceding token. Only the first word selects a production.
            const key = field[tokens[0].start..tokens[0].end];
            if (std.ascii.eqlIgnoreCase(key, "remote")) continue;
            if (colon > 1) {
                if (keyword(key)) continue;
                // badfieldname stops parsing optional fields containing
                // whitespace between name tokens. Trailing space is legal.
                for (tokens[0 .. colon - 1], tokens[1..colon]) |left, right| {
                    if (left.end != right.start) break :fields;
                }
            }
            var normalized_field = field;
            var field_end = next;
            const values = tokens[colon + 1 ..];
            const from = std.ascii.eqlIgnoreCase(key, "from");
            const date = std.ascii.eqlIgnoreCase(key, "date");
            if ((date or std.ascii.eqlIgnoreCase(key, "resent-date")) and values.len == 0) continue;
            if (addressField(key)) {
                var normalized = Io.Writer.Allocating.init(a);
                var parser = AddressParser{ .value = field, .tokens = values, .equiv = e, .out = &normalized.writer };
                const end_offset = try parser.parse(key) orelse continue;
                if (end_offset != field.len) field_end = next - (field.len - end_offset) + 1;
                normalized_field = normalized.written();
            }

            // smtp/rfc822.y missing() restores a skipped run just once.
            const skipped = raw[consumed..start];
            if (skipped.len > 1 and !std.mem.startsWith(u8, skipped, "From ")) {
                try out.writer.writeAll("BadHeader: ");
                try out.writer.writeAll(skipped);
            }
            headers.from = headers.from or from;
            headers.date = headers.date or date;
            headers.mime = headers.mime or std.ascii.eqlIgnoreCase(key, "mime-version");
            try out.writer.writeAll(normalized_field);
            if (field_end != next or field[field.len - 1] != '\n') try out.writer.writeByte('\n');
            consumed = field_end;
        }
        if (consumed == 0) return raw;
        if (consumed == raw.len or raw[consumed] != '\n') try out.writer.writeByte('\n');
        try out.writer.writeAll(raw[consumed..]);
        return out.written();
    }
};

fn loadEquivalentHosts(io: Io, a: Alloc, env: *const Env, raw: Str) !Equiv {
    if (std.mem.findScalar(u8, raw, '!') == null) return .{};
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    const path = try std.fs.path.join(a, &.{ root, "mail", "lib", "equivlist" });
    const list = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch return .{};
    return Equiv.load(a, list);
}

const Headers = struct {
    date: bool = false,
    from: bool = false,
    mime: bool = false,
};

fn writeDateHeader(date: Str, zone: calendar.Zone, out: *Io.Writer) !void {
    // m_print only emits an RFC date for six-field Unix timestamps.
    var tokens = std.mem.tokenizeAny(u8, date, " \t");
    var fields: [5]Str = undefined;
    for (&fields) |*field| field.* = tokens.next() orelse return;
    const year = tokens.rest();
    if (year.len == 0) return;
    try out.print("Date: {s}, {s} {s} {s} {s} ", .{ fields[0], fields[2], fields[1], year, fields[3] });
    if (std.mem.eql(u8, fields[4], std.mem.sliceTo(&zone.name, 0))) {
        const minutes = @abs(zone.offset) / 60;
        try out.print("{c}{d:0>2}{d:0>2}\n", .{ @as(u8, if (zone.offset < 0) '-' else '+'), minutes / 60, minutes % 60 });
    } else try out.print("{s}\n", .{fields[4]});
}

fn displayName(db: Str, sender: Str) ?Str {
    var lines = std.mem.tokenizeScalar(u8, db, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        if (!std.mem.eql(u8, fields.next().?, sender)) continue;
        for (0..3) |_| _ = fields.next();
        return fields.next();
    }
    return null;
}

fn writeHeaders(a: Alloc, message: Envelope, date: Str, zone: calendar.Zone, passwd: Str, out: *Io.Writer) !void {
    const unescape = @import("aliasmail.zig").unescapeSpecial;
    const sender = unescape(try a.dupe(u8, message.sender));
    try out.print("From {s} {s}\n", .{ sender, date });
    const text = std.mem.sliceTo(message.raw, 0);
    const headers = message.headers;
    if (!headers.date) try writeDateHeader(date, zone, out);
    if (!headers.mime) {
        for (text) |c| {
            if (c < 0x80) continue;
            try out.writeAll("MIME-Version: 1.0\nContent-Type: text/plain; charset=\"UTF-8\"\nContent-Transfer-Encoding: 8bit\n");
            break;
        }
    }
    if (!headers.from) {
        if (std.mem.eql(u8, message.sender, "/dev/null")) {
            try out.writeAll("From: Postmaster\n");
        } else if (displayName(passwd, message.sender)) |name| {
            try out.print("From: \"{s}\" <{s}>\n", .{ unescape(try a.dupe(u8, name)), sender });
        } else try out.print("From: {s}\n", .{sender});
    }
}

fn filterUsage() u8 {
    std.debug.print("usage: filter rcvr mailfile [regexp mailfile ...]\n", .{});
    return 1;
}

pub fn filter(io: Io, gpa: Alloc, env: *const Env, user: Str, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var header = false;
    var body = false;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') : (args = args[1..]) {
        if (std.mem.eql(u8, args[0], "--")) {
            args = args[1..];
            break;
        }
        for (args[0][1..]) |flag| switch (flag) {
            'b' => {
                body = true;
                header = true;
            },
            'h' => header = true,
            else => {},
        };
    }
    if (args.len < 2) return filterUsage();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [8192]u8 = undefined;
    var r = Io.File.stdin().readerStreaming(io, &buf);
    const upasname = env.get("upasname") orelse "";
    var message = try Envelope.read(a, &r.interface, if (upasname.len > 0) upasname else user);
    const spill = Spill.read(io, a, env, &r.interface, message.raw.len) catch |err| {
        if (err == error.Canceled) return err;
        const why: anyerror = r.err orelse err;
        std.debug.print("m_read: {s}\n", .{@import("metadata.zig").errorText(why)});
        return 1;
    };
    defer if (spill.file) |f| f.close(io);
    const equiv = try loadEquivalentHosts(io, a, env, message.raw);
    message.raw = try equiv.rewrite(a, message.raw, &message.headers);
    const path = destination(a, &message, args, header, body) catch |err| switch (err) {
        error.BadRule => return 1,
        error.MissingDestination => return filterUsage(),
        else => return err,
    };
    var data = Io.Writer.Allocating.init(a);
    const now = Io.Timestamp.now(io, .real).toSeconds();
    const zone = calendar.Zone.local(io, null, now);
    var stamp: [30]u8 = undefined;
    const date = message.date orelse std.mem.trimEnd(u8, calendar.asctime(&stamp, calendar.Tm.fromSeconds(now, zone)), "\n");
    const passwd = if (@import("builtin").os.tag == .windows or std.mem.findAny(u8, message.sender, "!@/") != null) "" else Io.Dir.cwd().readFileAlloc(io, "/etc/passwd", a, .limited(4 * 1024 * 1024)) catch "";
    try writeHeaders(a, message, date, zone, passwd, &data.writer);
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    var cache: @import("environment.zig").Cache = .{};
    var log = @import("diagnostics.zig").Syslog{ .host = cache.sysname(env), .root = root };
    defer log.deinit(io);
    const reg: @import("format.zig").Registry = .{};
    const unescape = @import("aliasmail.zig").unescapeSpecial;
    const recipient = if (std.mem.findScalarLast(u8, args[0], '!')) |i| args[0][i + 1 ..] else args[0];
    const local = unescape(try a.dupe(u8, recipient));
    const sender = unescape(try a.dupe(u8, message.sender));
    {
        // send/filter.c always locks beside the default mailbox, even
        // when a rule chooses a destination in a different directory.
        const lockpath = try std.fs.path.join(a, &.{ std.fs.path.dirname(args[1]) orelse "", "L.mbox" });
        const lock: ?Io.File = @import("upasdeliver.zig").lockMailbox(io, lockpath) catch |err| fallback: {
            if (err == error.Canceled) return err;
            if (err == error.LockTimeout) {
                std.debug.print("can't lock mail file {s}\n", .{args[1]});
                return 1;
            }
            log.syslog(io, &reg, false, "mail", "lock error: %s: %s", &.{ .{ .str = lockpath }, .{ .str = @import("metadata.zig").errorText(err) } });
            break :fallback null;
        };
        defer if (lock) |f| f.close(io);
        const f = openMailbox(io, path) catch |err| fallback: {
            if (err == error.Canceled) return err;
            const tmp = try std.mem.concat(a, u8, &.{ path, ".tmp" });
            const file = openMailbox(io, tmp) catch |why| {
                if (why == error.Canceled) return why;
                std.debug.print("can't open mail file {s}\n", .{path});
                return 1;
            };
            log.syslog(io, &reg, false, "mail", "error: used %s", &.{.{ .str = tmp }});
            break :fallback file;
        };
        defer f.close(io);
        appendMailbox(io, f, data.written(), message.raw, spill) catch |err| {
            if (err == error.Canceled) return err;
            std.debug.print("can't write mail file {s}\n", .{path});
            return 1;
        };
    }
    log.syslog(io, &reg, false, "mail", "delivered %s From %.256s %.256s %d", &.{
        .{ .str = local }, .{ .str = sender }, .{ .str = date }, .{ .int = if (spill.oversized) -1 else @intCast(message.raw.len + spill.len) },
    });
    return 0;
}

fn openMailbox(io: Io, path: Str) !Io.File {
    return Io.Dir.cwd().createFile(io, path, .{
        .truncate = false,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o662),
    });
}

fn appendMailbox(io: Io, file: Io.File, headers: Str, body: Str, spill: Spill) !void {
    try io.vtable.fileSeekTo(io.userdata, file, try file.length(io));
    var buf: [8192]u8 = undefined;
    var writer = file.writerStreaming(io, &buf);
    const out = &writer.interface;
    try out.writeAll(headers);
    if (!spill.oversized) {
        try escapeBlock(body, out);
        try spill.write(io, out);
    }
    try out.writeByte('\n');
    try out.flush();
}

test "sender and header matches precede body rules in the delivery filter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try Envelope.parse(a, "From host!user Fri\nSubject: news\n\nsales\n", "fallback");
    const rules = &.{ "rcvr", "default", "sales", "junk", "news", "newsletter", "^user$", "saved-&" };
    try std.testing.expectEqualStrings("saved-user", try destination(a, &m, rules, false, false));
    try std.testing.expectEqualStrings("newsletter", try destination(a, &m, rules, true, false));
    try std.testing.expectEqualStrings("junk", try destination(a, &m, rules, true, true));
}

test "filter strips one local hop, keeps the last remote sender and leaves a following local From in the message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try Envelope.parse(a, "From first Mon remote from outer\n>From user Tue remote from inner\nFrom next Wed\nBody\n", "fallback");
    try std.testing.expectEqualStrings("inner!user", m.sender);
    try std.testing.expectEqualStrings("Tue", m.date.?);
    try std.testing.expectEqualStrings("From next Wed\nBody\n", m.raw);
    const quoted = try Envelope.parse(a, ">From \"John Doe\" Fri\n", "fallback");
    try std.testing.expectEqualStrings("\"John Doe\"", quoted.sender);
    try std.testing.expectEqualStrings("Fri", quoted.date.?);
}

test "filter uses the login sender for bare messages and ends header matching at the first blank line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const m = try Envelope.parse(a, "From: other\nplain text\n\nsales\n", "host!owner");
    try std.testing.expectEqualStrings("owner", m.sender);
    try std.testing.expect(m.date == null);
    const rules = &.{ "rcvr", "default", "sales", "body", "plain text", "header" };
    try std.testing.expectEqualStrings("header", try destination(a, &m, rules, true, false));
    try std.testing.expectEqualStrings("body", try destination(a, &m, rules, true, true));
    const empty = try Envelope.parse(a, "\nplain text\n", "login");
    try std.testing.expectEqualStrings("default", try destination(a, &empty, rules, true, false));
}

test "filter generates Date, MIME and From in m_print order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w = Io.Writer.Allocating.init(a);
    const stamp = "Fri Jan  1 12:34:56 NST 2027";
    const zone = calendar.Zone{ .name = "NST".*, .offset = -12600 };
    const message = Envelope{ .sender = "me", .date = stamp, .raw = "Subject: café\n\nFrom: ignored\n" };
    try writeHeaders(a, message, stamp, zone, "me:x:42:42:Example User:/home/me:/bin/sh\n", &w.writer);
    try std.testing.expectEqualStrings("From me Fri Jan  1 12:34:56 NST 2027\nDate: Fri, 1 Jan 2027 12:34:56 -0330\nMIME-Version: 1.0\nContent-Type: text/plain; charset=\"UTF-8\"\nContent-Transfer-Encoding: 8bit\nFrom: \"Example User\" <me>\n", w.written());
    w.clearRetainingCapacity();
    var existing = Envelope{ .sender = "Abc%%21X", .date = stamp, .raw = "DATE: Fri\nFrom: other\nMime-Version: 1.0\n\ncafé\n" };
    existing.raw = try (Equiv{}).rewrite(a, existing.raw, &existing.headers);
    try writeHeaders(a, existing, stamp, zone, "", &w.writer);
    try std.testing.expectEqualStrings("From Abc!X Fri Jan  1 12:34:56 NST 2027\n", w.written());
    w.clearRetainingCapacity();
    const bulk = Envelope{ .sender = "/dev/null", .date = stamp, .raw = "Subject: test\n\nhi\n" };
    try writeHeaders(a, bulk, stamp, .{}, "", &w.writer);
    try std.testing.expectEqualStrings("From /dev/null Fri Jan  1 12:34:56 NST 2027\nDate: Fri, 1 Jan 2027 12:34:56 NST\nFrom: Postmaster\n", w.written());
}

test "filter strips equivalent host prefixes only in RFC address nodes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv = try Equiv.load(a, "outer,inner\nlocal\tother\nskip");
    const raw =
        "From: outer!inner!user@example.invalid (outer!friend)\n" ++
        "To: outer!label <local!bob>, outer!outside!inner!c, Outer!unknown,\n" ++
        "     \"outer!you\" <inner!x@local>, skip!last\n" ++
        "Resent-Cc: Friends: outer!bob, other!q;\n" ++
        "Return-Path: <outer!test>\nReturn_Path: outer!test\n" ++
        "Subject: outer!test\n\nFrom: outer!bob\n";
    const expected =
        "From: user@example.invalid (outer!friend)\n" ++
        "To: outer!label <bob>, outside!inner!c, Outer!unknown,\n" ++
        "     \"outer!you\" <x@local>, skip!last\n" ++
        "Resent-Cc: Friends: bob, q;\n" ++
        "Return-Path: <outer!test>\nReturn_Path: test\n" ++
        "Subject: outer!test\n\nFrom: outer!bob\n";
    var headers: Headers = .{};
    try std.testing.expectEqualStrings(expected, try equiv.rewrite(a, raw, &headers));
}

test "filter reads the first ordinary line after remote hops before applying the memory limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pad: [memory_limit - 6]u8 = @splat('x');
    const raw = "\n" ++ pad ++ "marker\ntrailer";
    const rules = &.{ "reader", "default", "marker", "match" };
    const local = try Envelope.parse(a, "From sender Wed\n" ++ raw, "login");
    try std.testing.expectEqual(memory_limit, local.raw.len);
    try std.testing.expectEqualStrings("default", try destination(a, &local, rules, true, true));
    const remote = try Envelope.parse(a, "From sender Wed remote from site\n" ++ raw, "login");
    try std.testing.expectEqual(memory_limit + 1, remote.raw.len);
    try std.testing.expectEqualStrings("match", try destination(a, &remote, rules, true, true));
}

test "filter recovers bad fields, recognizes folded headers and rewrites anonymous addresses before routing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv: Equiv = .{};
    var msg = Envelope{ .sender = "sender", .date = null, .raw = "Subject: hi\nFrom: two words\nDate:\n Fri\nTo: <>\nMIME-Version:\n\nbody\n" };
    msg.raw = try equiv.rewrite(a, msg.raw, &msg.headers);
    try std.testing.expectEqualStrings("Subject: hi\nBadHeader: From: two words\nDate:\n Fri\nTo: pOsTmAsTeR\nMIME-Version:\n\nbody\n", msg.raw);
    try std.testing.expect(!msg.headers.from and msg.headers.date and msg.headers.mime);
    try std.testing.expectEqualStrings("reject", try destination(a, &msg, &.{ "reader", "main", "^BadHeader:", "reject" }, true, false));
}

test "filter reconstructs the header separator and strips NULs only from parsed fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv: Equiv = .{};
    for ([_][2]Str{
        .{ "Subject: a\x00b\n\nbo\x00dy", "Subject: ab\n\nbo\x00dy" },
        .{ "Subject: hi\ncontinued text\n", "Subject: hi\n\ncontinued text\n" },
        .{ "Subject: hi", "Subject: hi\n\n" },
        .{ "From: a@b bad\nSubject: hi\n\nbody", "From: a@b \nBadHeader: ad\nSubject: hi\n\nbody" },
        .{ "From: me\r\n\r\nbody", "From: me\r\n\n\r\nbody" },
        .{ "no fields\n\nbody", "no fields\n\nbody" },
    }) |pair| {
        var headers: Headers = .{};
        try std.testing.expectEqualStrings(pair[1], try equiv.rewrite(a, pair[0], &headers));
    }
}

test "filter joins address nodes before routing and moves comments and folds after the address" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv = try Equiv.load(a, "outer\n");
    var msg = Envelope{ .sender = "sender", .date = null, .raw = "From: outer!a (one (two)) @ (three) b\n" ++
        "To: Friends: \"A, B\" <outer!joe @ here>, < (empty) >;\n" ++
        "Cc: x\t@\n y\nReply-To: <@site, @domain: outer!bob@abc>\n\nbody\n" };
    msg.raw = try equiv.rewrite(a, msg.raw, &msg.headers);
    try std.testing.expectEqualStrings("From: a@b (one (two))  (three) \n" ++
        "To: Friends: \"A, B\" <joe@here  >, pOsTmAsTeR;\n" ++
        "Cc: x@y\t\n \nReply-To: <@site,@domain:outer!bob@abc  >\n\nbody\n", msg.raw);
    try std.testing.expectEqualStrings("match", try destination(a, &msg, &.{ "reader", "main", "^From: a@b", "match" }, true, false));
}

test "filter rejects incomplete routes and treats Sender as one mailbox" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv: Equiv = .{};
    var headers: Headers = .{};
    const raw = "From: <a b>\nTo: x@@y\nSubject: hi\nSender: a @ b, c\n\n";
    try std.testing.expectEqualStrings("BadHeader: From: <a b>\nTo: x@@y\nSubject: hi\nSender: a@b  \n\n c\n\n", try equiv.rewrite(a, raw, &headers));
    try std.testing.expect(!headers.from);
}

test "filter reads the field separator after nested comments and folds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv = try Equiv.load(a, "outer\n");
    var msg = Envelope{ .sender = "sender", .date = null, .raw = "From(note: (x)) : outer!alice @ site\n" ++
        "Date\n (stamp): Fri\nMIME-Version(version): 1.0\n\ncafé\n" };
    msg.raw = try equiv.rewrite(a, msg.raw, &msg.headers);
    try std.testing.expect(msg.headers.from and msg.headers.date and msg.headers.mime);
    try std.testing.expectEqualStrings("From(note: (x)) : alice@site  \nDate\n (stamp): Fri\nMIME-Version(version): 1.0\n\ncafé\n", msg.raw);
    try std.testing.expectEqualStrings("match", try destination(a, &msg, &.{ "reader", "main", "alice@site", "match" }, true, false));
}

test "filter recovers malformed keywords but stops on whitespace inside an optional field name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const equiv = try Equiv.load(a, "outer\n");
    var headers: Headers = .{};
    const raw = "Date: (missing date)\nSubject note: hello\nTo: outer!bob\nBad field: hi\nFrom: outer!alice\n\nbody\n";
    const expected = "BadHeader: Date: (missing date)\nSubject note: hello\nTo: bob\n\nBad field: hi\nFrom: outer!alice\n\nbody\n";
    try std.testing.expectEqualStrings(expected, try equiv.rewrite(a, raw, &headers));
    try std.testing.expect(!headers.date and !headers.from);
}

test "filter truncates the default and expanded paths at MAXPATHLEN minus one bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = Envelope{ .sender = "λ", .raw = "", .date = null };
    const prefix: [126]u8 = @splat('x');
    const expected = prefix ++ "\xce";
    try std.testing.expectEqualStrings(expected, try destination(a, &msg, &.{ "reader", prefix ++ "λ" }, false, false));
    try std.testing.expectEqualStrings(expected, try destination(a, &msg, &.{ "reader", "default", "(λ)", prefix ++ "\\1" }, false, false));
}

test "filter reuses rejected body captures and follows libregexp line-start scans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const msg = Envelope{ .sender = "user", .raw = "Subject: cake\n\nsales\ndetail\n", .date = null };
    try std.testing.expectEqualStrings("default", try destination(a, &msg, &.{ "reader", "default", "sales", "skip", "user", "sender" }, true, false));
    try std.testing.expectEqualStrings("got-sales", try destination(a, &msg, &.{ "reader", "default", "sales", "skip", "(sales)", "got-\\1" }, true, false));
    try std.testing.expectEqualStrings("got-detail", try destination(a, &msg, &.{ "reader", "default", "sales", "skip", "^detail", "got-&" }, true, false));
    try std.testing.expectEqualStrings("default", try destination(a, &msg, &.{ "reader", "default", "^sales", "skip" }, true, true));
    try std.testing.expectEqualStrings("first", try destination(a, &msg, &.{ "reader", "default", "user", "first", "[" }, true, true));
}
