// The in-memory equivalents of the stages in src/cmd/index/make.index.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const romans = [_]Str{ "i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix", "x", "xi", "xii", "xiii", "xiv", "xv", "xvi", "xvii", "xviii", "xix", "xx", "xxi", "xxii", "xxiii", "xxiv", "xxv", "xxvi", "xxvii", "xxviii", "xxix", "xxx" };
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn member(list: Str, c: u8) bool {
    return std.mem.findScalar(u8, list, c) != null;
}
fn pageValue(s: Str) ?i64 {
    for (romans, 1..) |r, n| if (eq(r, s)) return @as(i64, @intCast(n)) - 1000;
    return std.fmt.parseInt(i64, s, 10) catch null;
}
fn number(w: *Io.Writer, v: i64) !void {
    if (v >= -999 and v <= -970) return w.writeAll(romans[@intCast(v + 999)]);
    try w.print("{d}", .{v});
}
const Hit = struct {
    term: Str,
    page: i64,
    kind: u8,
    fn less(_: void, x: Hit, y: Hit) bool {
        if (!eq(x.term, y.term)) return std.mem.lessThan(u8, x.term, y.term);
        if (x.page != y.page) return x.page < y.page;
        return x.kind < y.kind;
    }
};
const Row = struct {
    key: Str,
    primary: Str,
    secondary: Str,
    term: Str,
    refs: Str,
    fn less(_: void, x: Row, y: Row) bool {
        if (!eq(x.primary, y.primary)) return std.mem.lessThan(u8, x.primary, y.primary);
        if (!eq(x.secondary, y.secondary)) return std.mem.lessThan(u8, x.secondary, y.secondary);
        if (!eq(x.key, y.key)) return std.mem.lessThan(u8, x.key, y.key);
        if (!eq(x.term, y.term)) return std.mem.lessThan(u8, x.term, y.term);
        return std.mem.lessThan(u8, x.refs, y.refs);
    }
    fn category(row: Row) u8 {
        if (starts(row.refs, "{see")) return 0;
        if (starts(row.term, "[")) return 3;
        if (std.mem.findScalar(u8, row.term, '[') != null and std.mem.findScalar(u8, row.term, ']') != null) return 2;
        return 1;
    }
};
fn markup(w: *Io.Writer, text: Str, key: bool) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '%' and i + 1 < text.len) {
            const next = text[i + 1];
            if (member("%[]{}~", next)) {
                try w.writeByte(next);
                i += 1;
                continue;
            }
            if (next == 'e') {
                try w.writeAll(if (key) "\\" else "\\e");
                i += 1;
                continue;
            }
        }
        if (key and c == '\\' and i + 2 < text.len) {
            const cmd = text[i + 1];
            const arg = text[i + 2];
            if (cmd == 'f') {
                i += if (arg == '(') @as(usize, 4) else 2;
                continue;
            }
            if (cmd == 's' and member("+-0123456789", arg)) {
                i += 2;
                if (i + 1 < text.len and std.ascii.isDigit(text[i + 1])) i += 1;
                continue;
            }
        }
        if (key and c == '_') {
            try w.writeByte('0');
            continue;
        }
        switch (c) {
            '~' => try w.writeByte(' '),
            '[' => if (!key) try w.writeAll("\\[\\f(CW"),
            '{' => if (!key) try w.writeAll("\\f2"),
            ']', '}' => if (!key) try w.writeAll("\\fP"),
            '%' => {},
            else => try w.writeByte(c),
        }
    }
}
const Index = struct {
    a: Allocator,
    out: *Io.Writer,
    last: u8 = 0,
    hits: std.ArrayList(Hit) = .empty,
    rows: std.ArrayList(Row) = .empty,
    fn ingest(idx: *Index, input: Str) !void {
        var lines = std.mem.tokenizeScalar(u8, input, '\n');
        while (lines.next()) |line| {
            const tab = std.mem.findScalar(u8, line, '\t') orelse {
                std.debug.print("doclean: non index line: {s}\n", .{line});
                continue;
            };
            var term = line[tab + 1 ..];
            if (starts(term, "TL") or starts(term, "H1") or starts(term, "H2") or starts(term, "H3") or starts(term, "LASTPAGE")) continue;
            if (!starts(term, "IX ")) {
                std.debug.print("doclean: non index line: {s}\n", .{line});
                continue;
            }
            const page = pageValue(line[0..tab]) orelse {
                std.debug.print("deroman: bad number: {s}\n", .{line});
                continue;
            };
            term = std.mem.trimStart(u8, term[3..], " ");
            if (std.mem.find(u8, term, " #")) |p| {
                var j = p + 2;
                while (j < term.len and std.ascii.isDigit(term[j])) j += 1;
                if (j > p + 2 and j < term.len and term[j] == ' ') term = std.mem.trimEnd(u8, term[0..p], " ");
            }
            var kind: u8 = 'a';
            if (starts(term, "%begin") or starts(term, "%end")) {
                kind = term[1];
                term = std.mem.trimStart(u8, term[if (kind == 'b') @as(usize, 6) else 4..], " ");
            }
            var clean = Io.Writer.Allocating.init(idx.a);
            var tokens = std.mem.tokenizeScalar(u8, term, ' ');
            while (tokens.next()) |token| {
                if (clean.written().len > 0) try clean.writer.writeByte(' ');
                try clean.writer.writeAll(token);
            }
            const raw = clean.written();
            const rotated = try idx.a.dupe(u8, raw);
            const fixed = std.mem.find(u8, raw, " %key ") != null;
            if (!fixed) for (rotated, 0..) |*c, i| {
                if (c.* == '~' and (i == 0 or raw[i - 1] != '%')) c.* = ' ';
            };
            try idx.hits.append(idx.a, .{ .term = rotated, .kind = kind, .page = page });
            if (!fixed) for (raw, 0..) |c, i| {
                if (c == ' ') try idx.hits.append(idx.a, .{ .term = try std.fmt.allocPrint(idx.a, "{s}, {s}", .{ rotated[i + 1 ..], rotated[0..i] }), .kind = kind, .page = page });
            };
        }
    }
    fn add(idx: *Index, term: Str, refs: Str) !void {
        var key: Str = undefined;
        var title = term;
        if (std.mem.find(u8, term, " %key ")) |i| {
            key = term[i + 6 ..];
            title = term[0..i];
        } else {
            var w = Io.Writer.Allocating.init(idx.a);
            try markup(&w.writer, term, true);
            key = w.written();
            var alpha = false;
            for (key) |c| if (std.ascii.isAlphabetic(c)) {
                alpha = true;
                break;
            };
            if (!alpha) key = try std.mem.concat(idx.a, u8, &.{ "  ", key }) else if (std.ascii.isDigit(key[0])) key = try std.mem.concat(idx.a, u8, &.{ " ", key });
        }
        const secondary = try idx.a.dupe(u8, key);
        var primary = Io.Writer.Allocating.init(idx.a);
        for (secondary) |*c| {
            c.* = std.ascii.toUpper(c.*);
            if (std.ascii.isAlphanumeric(c.*) or c.* == ' ') try primary.writer.writeByte(c.*);
        }
        try idx.rows.append(idx.a, .{ .key = key, .primary = primary.written(), .secondary = secondary, .term = title, .refs = refs });
    }
    fn see(idx: *Index, input: Str) !void {
        var lines = std.mem.tokenizeScalar(u8, input, '\n');
        while (lines.next()) |line| {
            var fields = std.mem.splitScalar(u8, line, '\t');
            const term = fields.next().?;
            const target = fields.next() orelse "";
            const also = std.mem.find(u8, fields.next() orelse "", "%also") != null;
            try idx.add(term, try std.mem.concat(idx.a, u8, &.{ if (also) @as(Str, "{see also} ") else "{see} ", target }));
        }
    }
    fn collapse(idx: *Index) !void {
        std.mem.sort(Hit, idx.hits.items, {}, Hit.less);
        var rest: []const Hit = idx.hits.items;
        while (rest.len > 0) {
            const term = rest[0].term;
            var w = Io.Writer.Allocating.init(idx.a);
            while (rest.len > 0 and eq(rest[0].term, term)) {
                if (w.written().len != 0) try w.writer.writeAll(", ");
                const lo = rest[0].page;
                var hi = lo;
                var open = false;
                while (rest.len > 0 and eq(rest[0].term, term)) {
                    const h = rest[0];
                    if (!open and h.page > hi +| 1) break;
                    if (h.kind == 'b') open = true;
                    if (h.kind == 'e') open = false;
                    hi = h.page;
                    rest = rest[1..];
                }
                try number(&w.writer, lo);
                if (open or hi != lo) {
                    try w.writer.writeAll("\\(en");
                    if (open) try w.writer.writeAll("XXX") else try number(&w.writer, hi);
                }
            }
            try idx.add(term, w.written());
        }
    }
    fn emit(idx: *Index, key: Str, title: Str, refs: ?Str, sub: bool) !void {
        const letter = for (key) |c| {
            if (std.ascii.isAlphabetic(c)) break std.ascii.toLower(c);
            if (c == ' ' or std.ascii.isDigit(c)) break @as(u8, ' ');
        } else @as(u8, ' ');
        if (idx.last != letter) {
            idx.last = letter;
            try idx.out.print(".YY {c} {c}\n", .{ letter, std.ascii.toUpper(letter) });
        }
        try idx.out.writeAll(if (sub) ".ZZ\n\\&   " else ".XX\n\\&");
        try markup(idx.out, title, false);
        if (refs) |r| {
            try idx.out.writeAll(",  ");
            try markup(idx.out, r, false);
        }
        try idx.out.writeByte('\n');
    }
    fn group(idx: *Index, rows: []const Row) !void {
        if (rows.len == 0) return;
        if (rows.len == 1 or rows[0].category() == 0) {
            for (rows) |r| try idx.emit(r.key, r.term, r.refs, false);
            return;
        }
        const first = rows[0];
        var split = std.mem.findAny(u8, first.term, " ~") orelse first.term.len;
        var words: usize = 1;
        if (split < first.term.len and first.term[split] == ' ') {
            const second = std.mem.findScalar(u8, first.term[split + 1 ..], ' ') orelse first.term.len - split - 1;
            const pair = first.term[0 .. split + 1 + second];
            for (rows[1..]) |r| {
                if (!starts(r.term, pair) or r.term.len == pair.len or !member(" ,", r.term[pair.len])) break;
            } else {
                words = 2;
                split = pair.len;
            }
        }
        if (split < first.term.len) try idx.emit(first.key, std.mem.trimEnd(u8, first.term[0..split], ","), null, false);
        for (rows) |r| {
            var tail = r.term;
            for (0..words) |_| {
                const i = std.mem.findAny(u8, tail, ", ") orelse break;
                tail = std.mem.trimStart(u8, tail[i..], ", ");
            }
            try idx.emit(first.key, tail, r.refs, tail.len != r.term.len);
        }
    }
    fn render(idx: *Index) !void {
        try idx.collapse();
        std.mem.sort(Row, idx.rows.items, {}, Row.less);
        var rest: []const Row = idx.rows.items;
        var items: std.ArrayList(Row) = .empty;
        while (rest.len > 0) {
            const word = rest[0].key[0 .. std.mem.findScalar(u8, rest[0].key, ' ') orelse rest[0].key.len];
            const prefix = try std.mem.replaceOwned(u8, idx.a, word, ",", "");
            var n: usize = 1;
            while (n < rest.len) : (n += 1) {
                const k = rest[n].key;
                if (!starts(k, prefix) or (k.len > prefix.len and !member(" ,", k[prefix.len]))) break;
            }
            for (0..4) |category| {
                items.clearRetainingCapacity();
                for (rest[0..n]) |r| if (r.category() == category) {
                    try items.append(idx.a, r);
                };
                try idx.group(items.items);
            }
            rest = rest[n..];
        }
    }
};

pub fn run(io: Io, alloc: Allocator, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var idx = Index{ .a = a, .out = out };
    const paths: []const [:0]const u8 = if (args.len == 0) &.{"-"} else args;
    for (paths) |path| {
        if (eq(path, "-")) {
            var buf: [8192]u8 = undefined;
            var reader = Io.File.stdin().readerStreaming(io, &buf);
            try idx.ingest(try reader.interface.allocRemaining(a, .unlimited));
        } else try idx.ingest(try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited));
    }
    const cross = Io.Dir.cwd().readFileAlloc(io, "see.terms", a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    try idx.see(cross);
    try idx.render();
    return 0;
}
test "roman numbers, range collapsing, term rotation and see references" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [1024]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var idx = Index{ .a = arena.allocator(), .out = &out };
    try idx.ingest("1\tIX red apple\n2\tIX red apple\n3\tIX %begin red pear\n7\tIX %end red pear\nii\tIX [hello]~world\n");
    try idx.see("apple\tfruit\t%also\n");
    try idx.render();
    try std.testing.expectEqualStrings(@embedFile("index-test.txt"), out.buffered());
}
