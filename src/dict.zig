const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const utf = @import("utf.zig");
const data = @import("dictdata.zig");
const ahd = @import("dictahd.zig");
const oed = @import("dictoed.zig");
const robert = @import("dictrobert.zig");
const collins = @import("dictcollins.zig");
const world = @import("dictworld.zig");
const index_search = @import("dictindex.zig");

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
fn simpleEnd(book: Str, start: usize) ?usize {
    const rest = book[start + 1 ..];
    const n = std.mem.findScalar(u8, rest[0..@min(rest.len, 8192)], '\n') orelse return null;
    return start + 2 + n;
}
fn nextEntry(format: data.Format, book: Str, start: usize) usize {
    if (start >= book.len) return book.len;
    if (format == .simple) return simpleEnd(book, start) orelse book.len;
    if (format == .ahd) return ahd.next(book, start) orelse book.len;
    if (format == .oed) return oed.next(book, start);
    if (format == .robert) return @min(book.len, ((start + 1) & ~@as(usize, 15)) + 16);
    if (format == .robertv) return robert.flexEnd(book, start) orelse book.len;
    if (format == .german) return collins.germanEnd(book, start) orelse book.len;
    if (format == .world) return start + world.size(book[start..]);
    if (format == .pgw) {
        var rest = book[start + 1 ..];
        while (std.mem.find(u8, rest, "<p>")) |pos| {
            rest = rest[pos + 3 ..];
            if (starts(rest, "<hw>") or starts(rest, "{")) return book.len - rest.len - 3;
        }
        return book.len;
    }
    var pos = start;
    while (std.mem.findScalar(u8, book[pos..], '\n')) |e| {
        pos += e + 1;
        if (pos >= book.len) break;
        const line = book[pos..][0 .. std.mem.findScalar(u8, book[pos..], '\n') orelse (book.len - pos)];
        if (switch (format) {
            .collins => starts(line, ">H<") and pos + line.len < book.len,
            .thesaurus => starts(line, "*L") and pos + line.len < book.len,
            .slang => starts(line, "me "),
            .movie => starts(line, "$$"),
            .roget => line.len > 0 and std.ascii.isDigit(line[0]) and std.mem.find(u8, line, " -- ") != null,
            else => false,
        }) return pos;
    }
    return book.len;
}

const Printer = struct {
    out: *Io.Writer,
    robert_files: ?*robert.Files = null,
    col: usize = 0,
    limit: usize = 60,
    offset: usize = 0,
    debug_offset: ?usize = null,
    // outchar counts every byte of raw records. outrune counts a single
    // column for each translated character, including non-ASCII runes.
    pub fn byte(p: *Printer, c: u8) !void {
        p.col += 1;
        if (c == ' ' and p.col > p.limit) {
            try p.out.writeByte('\n');
            p.col = 0;
        } else try p.out.writeByte(c);
    }
    pub fn rune(p: *Printer, c: u21) !void {
        if (c < 128) return p.byte(@intCast(c));
        try utf.write(p.out, c);
        p.col += 1;
    }
    pub fn put(p: *Printer, s: Str) !void {
        for (s) |c| {
            if (c & 0xc0 != 0x80) p.col += 1;
            if (c == ' ' and p.col > p.limit) {
                try p.out.writeByte('\n');
                p.col = 0;
            } else try p.out.writeByte(c);
        }
    }
    pub fn nl(p: *Printer, indent: u2) !void {
        if (indent == 0) {
            if (p.col != 0) try p.out.writeByte('\n');
            p.col = 0;
            return;
        }
        if (indent == 2) {
            if (p.col > 2) try p.out.writeByte('\n');
            try p.out.writeAll("\n  ");
        } else if (p.col <= 2) try p.out.writeAll("  "[p.col..]) else try p.out.writeAll("\n  ");
        p.col = 2;
    }
    fn pgw(p: *Printer, entry: Str, cmd: u8) !void {
        if (cmd == 'r') return p.put(entry);
        var active = cmd != 'h';
        var text = entry;
        while (text.len > 0) {
            const c = text[0];
            text = text[1..];
            if (c == '<') {
                const end = std.mem.findScalar(u8, text, '>') orelse break;
                const t = text[0..end];
                text = text[end + 1 ..];
                if (cmd == 'h') {
                    if (eq(t, "hw")) active = true;
                    if (eq(t, "/hw")) {
                        try p.put(" ");
                        active = false;
                    }
                }
                if (!active) continue;
                if (eq(t, "sn")) try p.nl(2) else if (eq(t, "p") or eq(t, "br") or eq(t, "col") or eq(t, "blockquote")) try p.nl(1) else if (eq(t, "/p")) try p.nl(0) else if (eq(t, "u") or eq(t, "/u")) try p.put("/");
            } else if (c == '&') {
                const end = std.mem.findScalar(u8, text, ';') orelse break;
                const spec = text[0..end];
                text = text[end + 1 ..];
                if (!active) continue;
                const code = for (data.entities) |item| {
                    if (eq(item.name, spec)) break item.value;
                } else @as(u21, 0xfffd);
                try utf.write(p.out, code);
                p.col += 1;
            } else if (active and c >= 32) try p.put(&.{c}) else if (active and c == '\n' and text.len != 0) try p.put(" ");
        }
        if (cmd == 'h') try p.nl(0);
    }
    fn roget(p: *Printer, entry: Str, cmd: u8) !void {
        const first = std.mem.findScalar(u8, entry, ' ') orelse return;
        var text = std.mem.trimStart(u8, entry[first..], " \t");
        if (cmd == 'h') {
            const end = std.mem.find(u8, text, " -- ") orelse text.len;
            var tokens = std.mem.tokenizeAny(u8, text[0..end], " \t\n");
            var close: u8 = 0;
            while (tokens.next()) |item| {
                if (item[0] == '[' or item[0] == '{') close = if (item[0] == '[') ']' else '}';
                if (close != 0) {
                    if (item[item.len - 1] == close) close = 0;
                    continue;
                }
                if (std.ascii.isAlphabetic(item[0])) try p.put(item);
            }
            return;
        }
        var space = false;
        while (text.len > 0) {
            if (starts(text, " -- ")) {
                try p.nl(2);
                text = text[4..];
                space = false;
                continue;
            }
            if (starts(text, "&c (")) {
                if (std.mem.findScalar(u8, text, ')')) |end| {
                    if (space) try p.put(" ");
                    try p.put("/");
                    try p.put(text[4..end]);
                    try p.put("/");
                    text = std.mem.trimStart(u8, text[end + 1 ..], " 0123456789");
                    continue;
                }
            }
            if (starts(text, "&c ")) {
                while (text.len > 0 and !std.ascii.isDigit(text[0])) text = text[1..];
                text = std.mem.trimStart(u8, text, "0123456789");
                continue;
            }
            const c = text[0];
            text = text[1..];
            if (c == '\n' and text.len > 0 and !std.ascii.isWhitespace(text[0])) {
                try p.nl(2);
                space = false;
                continue;
            }
            if (std.ascii.isWhitespace(c)) {
                space = true;
                continue;
            }
            if (space and c != ';' and c != ',' and c != '.') try p.put(" ");
            space = false;
            try p.put(&.{c});
        }
        try p.nl(0);
    }
    fn tagged(p: *Printer, entry: Str, cmd: u8, movie: bool) !void {
        if (movie and cmd == 'r') return p.out.writeAll(entry);
        var lines = std.mem.splitScalar(u8, entry, '\n');
        while (lines.next()) |line| {
            if (line.len < 3) continue;
            const tag = line[0..2];
            const value = std.mem.trimStart(u8, line[2..], " \t");
            if (eq(tag, if (movie) "TI" else "me")) {
                try p.put(value);
                try p.nl(0);
                if (cmd == 'h') return;
                continue;
            }
            if (cmd == 'h') continue;
            if (movie) {
                const labels = [_]Str{ "RD", "DR", "PR", "VD", "AU", "RT", "TX" };
                for (labels, [_]Str{ "Released: ", "Director: ", "Producer: ", "Video: ", "By: ", "Running time: ", "" }) |key, label| {
                    if (eq(key, tag)) {
                        try p.nl(1);
                        try p.put(label);
                        try p.put(value);
                    }
                }
                continue;
            }
            if (eq(tag, "nu")) try p.nl(2);
            if (eq(tag, "ps")) try p.nl(1);
            const tags = [_]Str{ "df", "dx", "et", "ex", "la", "nu", "pr", "ps", "xr", "xx" };
            for (tags, [_]Str{ "", "", "[", "E.g., ", "(", "", "[", "", "See ", "See " }, [_]Str{ ".  ", ".  ", "] ", ".  ", ") ", ".  ", "] ", ". ", ".  ", ".  " }) |key, before, after| {
                if (eq(key, tag)) {
                    try p.put(before);
                    for (value) |c| if (c != '@') {
                        try p.put(&.{c});
                    };
                    try p.put(after);
                    break;
                }
            }
        }
        try p.nl(0);
    }
    fn thesaurus(p: *Printer, entry: Str, cmd: u8) !void {
        var text = entry;
        while (text.len != 0) {
            const c = text[0];
            text = text[1..];
            if (cmd == 'r') {
                try p.byte(c);
                continue;
            }
            switch (c) {
                '*' => {
                    if (text.len == 0) break;
                    const tag = text[0];
                    text = text[1..];
                    if (cmd == 'h' and tag != 'L') break;
                    if (tag == 'L' and cmd != 'h') try p.nl(0);
                    if (tag == 'S' and text.len != 0) {
                        try p.put(&.{ '(', text[0], ')' });
                        text = text[1..];
                    }
                },
                '#' => {
                    if (text.len < 2) break;
                    const letter = text[0];
                    const digit = text[1];
                    text = text[2..];
                    if (digit < '1' or digit > '5') continue;
                    const accents: [5]u21 = switch (letter) {
                        'a' => .{ 'á', 'à', 'â', 'ä', 'a' },
                        'e' => .{ 'é', 'è', 'ê', 'ë', 'e' },
                        'o' => .{ 'ó', 'ò', 'ô', 'ö', 'o' },
                        'c' => .{ 'c', 'c', 'c', 'c', 'ç' },
                        else => {
                            try p.byte(letter);
                            continue;
                        },
                    };
                    try p.rune(accents[digit - '1']);
                },
                '+', '<' => {},
                ' ' => if (cmd == 'h' and starts(text, "*")) break else try p.byte(c),
                else => try p.byte(c),
            }
        }
        try p.nl(0);
    }

    fn print(p: *Printer, format: data.Format, entry: Str, cmd: u8) !void {
        switch (format) {
            .simple => {
                for (entry) |c| {
                    if (c == '\n' or (cmd == 'h' and c == '\t')) break;
                    try p.byte(if (c == '\t') ' ' else c);
                }
                try p.nl(0);
            },
            .pgw => try p.pgw(entry, cmd),
            .collins, .german => try collins.print(p, entry, cmd, format == .german),
            .oed => try oed.print(p, entry, cmd),
            .robert => try (p.robert_files orelse return error.MissingRobertFile).print(p, entry, cmd),
            .robertv => try robert.flex(p, entry, cmd),
            .world => try world.print(p, entry, cmd),
            .thesaurus => try p.thesaurus(entry, cmd),
            .roget => try p.roget(entry, cmd),
            .slang, .movie => try p.tagged(entry, cmd, format == .movie),
            .ahd => try ahd.print(p, entry, cmd),
        }
    }
};
const Session = struct {
    a: Allocator,
    format: data.Format,
    book: Str,
    index: Str,
    out: *Io.Writer,
    robert_files: ?*robert.Files = null,
    debug: bool = false,
    trace: bool = false,
    offsets: std.ArrayList(usize) = .empty,
    current: usize = 0,
    last: u8 = 0,
    fn reset(s: *Session, pos: usize) !void {
        s.offsets.clearRetainingCapacity();
        s.current = 0;
        try s.offsets.append(s.a, pos);
    }
    fn entryEnd(s: *Session, pos: usize) ?usize {
        // oednextoff returns the current seek position on EOF. A read
        // past the last entry therefore yields an empty record.
        if (s.format == .oed and pos >= s.book.len) return pos +| 1;
        if (pos >= s.book.len) return null;
        if (s.format == .simple) return simpleEnd(s.book, pos);
        if (s.format == .ahd) return ahd.next(s.book, pos);
        if (s.format == .robertv) return robert.flexEnd(s.book, pos);
        if (s.format == .german) return collins.germanEnd(s.book, pos);
        const end = nextEntry(s.format, s.book, pos);
        if (s.format == .robert and end - pos < 16) return null;
        // Both tagged formats require a following header. Only mkindex falls
        // back to EOF when the marker is missing.
        if ((s.format == .thesaurus or s.format == .collins) and end == s.book.len) return null;
        if (s.format == .world and end - pos < 6) return null;
        return end;
    }
    fn previous(s: *Session, here: usize) !void {
        // setdotprev searches successively larger windows, with byte
        // offset zero also serving as its "no previous record" sentinel.
        var distance: usize = 2000;
        while (true) : (distance *|= 2) {
            var pos = here -| distance;
            var last: usize = 0;
            while (true) {
                const after = s.entryEnd(pos) orelse return;
                if (after >= here) break;
                if (after <= pos) return;
                last = after;
                pos = after;
            }
            if (last != 0) return s.reset(last);
            if (distance >= here) {
                std.debug.print("dict: can't find a previous entry\n", .{});
                return;
            }
        }
    }
    fn command(s: *Session, input: Str) !void {
        const line = std.mem.sliceTo(input, '\n');
        var text = line;
        var addressed = true;
        if (text.len > 0) {
            const c = text[0];
            if (c == '/' or c == '!') {
                const end = (std.mem.findScalar(u8, text[1..], c) orelse text.len - 1) + 1;
                index_search.search(s.a, s.index, text[1..end], c == '/', s.trace, &s.offsets) catch |err| switch (err) {
                    error.NoMatch => {
                        if (s.offsets.items.len == 0) s.current = 0;
                        std.debug.print("dict: pattern not found\n", .{});
                        return;
                    },
                    error.PatternTooLong => return,
                    else => return err,
                };
                s.current = 0;
                text = text[@min(end + 1, text.len)..];
            } else if (c == '#' or std.ascii.isDigit(c)) {
                if (c == '#') text = text[1..];
                var n: usize = 0;
                while (n < text.len and std.ascii.isDigit(text[n])) n += 1;
                const pos = std.fmt.parseInt(usize, text[0..n], 10) catch return;
                if (c == '#') try s.reset(pos) else if (pos > 0 and pos <= s.offsets.items.len) {
                    s.current = pos - 1;
                } else std.debug.print("dict: .{d} not in range [1,{d}], ignored\n", .{ pos, s.offsets.items.len });
                text = text[n..];
            } else if (c == '.') text = text[1..] else addressed = false;
        }
        while (addressed and text.len > 0 and (text[0] == '+' or text[0] == '-')) : (text = text[1..]) {
            if (s.current >= s.offsets.items.len) return;
            const pos = s.offsets.items[s.current];
            if (text[0] == '+') {
                if (s.entryEnd(pos)) |end| {
                    try s.reset(end);
                } else std.debug.print("dict: couldn't find a next entry\n", .{});
            } else try s.previous(pos);
        }
        if (text.len == 0 and line.len == input.len) {
            std.debug.print("dict: unknown command \n", .{});
            return;
        }
        const command_char = if (text.len > 0) text[0] else switch (s.last) {
            0 => @as(u8, 'H'),
            'H' => 'p',
            else => s.last,
        };
        const cmd = std.ascii.toLower(command_char);
        if (std.mem.findScalar(u8, "ahpr", cmd) == null) {
            std.debug.print("dict: unknown command {c}\n", .{cmd});
            return;
        }
        if (text.len > 1) std.debug.print("dict: extra stuff after command {c} ignored\n", .{cmd});
        s.last = command_char;
        const all = cmd != command_char;
        if (all) s.current = 0;
        if (s.debug and all and cmd == 'a') try s.out.print("{d} entries, cur=1\n", .{s.offsets.items.len});
        while (s.current < s.offsets.items.len) {
            const pos = s.offsets.items[s.current];
            s.current += 1;
            if (all) try s.out.print("{d}\t", .{s.current});
            if (cmd == 'a') try s.out.print("#{d}\n", .{pos}) else {
                var p = Printer{ .out = s.out, .offset = pos, .robert_files = s.robert_files, .col = if (all) 4 + @as(usize, @intFromBool(s.current > 10)) else 0 };
                if (s.debug) p.debug_offset = pos;
                if (s.entryEnd(pos)) |end| {
                    try p.print(s.format, if (pos < s.book.len) s.book[pos..end] else "", cmd);
                } else {
                    std.debug.print("dict: couldn't seek to entry\n", .{});
                    try p.nl(0);
                }
                if (all and cmd != 'h') try s.out.writeByte('\n');
            }
            if (!all) break;
        }
        if (s.current >= s.offsets.items.len) s.current = 0;
    }
};
fn exists(io: Io, path: Str) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}
pub fn run(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer, mkindex: bool) !u8 {
    return runImpl(io, alloc, env, argv, out, mkindex) catch |err| if (err == error.MissingRobertFile or err == error.InvalidPattern) 1 else err;
}

fn runImpl(io: Io, alloc: Allocator, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer, mkindex: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("dictpath") orelse try std.fs.path.join(a, &.{ env.get("PLAN9") orelse ".", "dict" });
    var files = robert.Files{ .io = io, .alloc = alloc, .root = root };
    defer files.deinit();
    var key = false;
    var debug: u2 = 0;
    var name: ?Str = null;
    var line: ?Str = null;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, n| switch (flag) {
            'k' => key = true,
            'D' => debug +|= 1,
            'c', 'd' => {
                const value: Str = if (n < arg.len) arg[n..] else if (args.len > 0) blk: {
                    const v = args[0];
                    args = args[1..];
                    break :blk v;
                } else return error.Usage;
                if (flag == 'c') line = value else name = value;
                break;
            },
            else => return error.Usage,
        };
    }
    if (args.len > 1 or (args.len == 1 and line != null)) return error.Usage;
    if (args.len == 1) line = try std.fmt.allocPrint(a, "/{s}/P", .{args[0]});
    var selected: ?data.Book = null;
    for (data.books) |book| {
        if (name) |id| {
            if (!eq(id, book.name)) continue;
        } else if (!exists(io, try std.fs.path.join(a, &.{ root, book.path })) or !exists(io, try std.fs.path.join(a, &.{ root, book.index }))) continue;
        selected = book;
        break;
    }
    const info = selected orelse {
        if (name == null) {
            std.debug.print("dict: no dictionaries present on this system\n", .{});
            return 1;
        }
        try out.writeAll("Usage: dict [-d dict] [-k] [-c cmd] [word]\ndictionaries (brackets mark dictionaries not present on this system):\n");
        for (data.books) |book| {
            const present = exists(io, try std.fs.path.join(a, &.{ root, book.path })) and exists(io, try std.fs.path.join(a, &.{ root, book.index }));
            try out.print("   {s}{s}\t{s}{s}\n", .{ if (present) @as(Str, "") else "[", book.name, book.desc, if (present) @as(Str, "") else "]" });
        }
        return 1;
    };
    if (key) {
        if (info.format == .robert or info.format == .robertv) {
            try files.key(out);
            return 0;
        }
        try out.writeAll(switch (info.format) {
            .oed => @embedFile("oed-key.txt"),
            .pgw => @embedFile("pgw-key.txt"),
            .slang, .movie, .thesaurus => "No key\n",
            .collins, .german => "No pronunciation key yet\n",
            .ahd => "No pronunciations.\n",
            else => "No pronunciation key.\n",
        });
        return 0;
    }
    const path = try std.fs.path.join(a, &.{ root, info.path });
    const book = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch {
        std.debug.print("dict: can't open dictionary {s}\n", .{path});
        return 1;
    };
    if (mkindex) {
        var pos: usize = 0;
        while (pos < book.len) {
            const end = nextEntry(info.format, book, pos);
            try out.print("{d}\t", .{pos});
            var p = Printer{ .out = out, .offset = pos, .robert_files = &files, .col = 4, .limit = 2000 };
            if (debug != 0) p.debug_offset = pos;
            try p.print(info.format, book[pos..end], 'h');
            try p.nl(0);
            pos = end;
        }
        return 0;
    }
    const indexpath = try std.fs.path.join(a, &.{ root, info.index });
    const index = Io.Dir.cwd().readFileAlloc(io, indexpath, a, .unlimited) catch {
        std.debug.print("dict: can't open index {s}\n", .{indexpath});
        return 1;
    };
    var session = Session{ .a = alloc, .robert_files = &files, .book = book, .index = index, .debug = debug != 0, .trace = debug > 1, .out = out, .format = info.format };
    defer session.offsets.deinit(alloc);
    if (line) |l| {
        try session.command(l);
        return 0;
    }
    var buf: [8192]u8 = undefined;
    var reader = Io.File.stdin().readerStreaming(io, &buf);
    while (true) {
        try out.writeByte('*');
        try out.flush();
        const input = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream, error.StreamTooLong => break,
            else => return err,
        };
        try session.command(input);
    }
    return 0;
}
test "dictionary address deduplication, folded lookup, relative motion" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session{ .a = std.testing.allocator, .book = "Cat\tfeline\nDog\tcanine\n", .index = "Cat\t0\ncat\t0\nDog\t11\n", .out = &out, .format = .simple };
    defer s.offsets.deinit(s.a);
    try s.command("/cát/H");
    try s.command(".+p");
    try s.command("!Dog!A");
    try std.testing.expectEqualStrings("1\tCat\nDog canine\n1\t#11\n", out.buffered());
}

test "Collins and World headwords and record boundaries" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var printer = Printer{ .out = &out };
    const tagged = "*Lcaf#e1 *S1 tea\n*Lend\n";
    const end = nextEntry(.thesaurus, tagged, 0);
    try std.testing.expectEqualStrings("*Lend\n", tagged[end..]);
    try printer.print(.thesaurus, tagged[0..end], 'h');
    try printer.print(.thesaurus, tagged[0..end], 'p');
    const binary = "\x00\x05\x00\x01\x00\x03\xfe\x82\xa0\xff\xff \xff\x81\x43";
    try std.testing.expectEqual(binary.len, nextEntry(.world, binary ++ "tail", 0));
    try printer.print(.world, binary, 'h');
    try printer.print(.world, binary, 'p');
    try std.testing.expectEqualStrings("café\ncafé (1) tea\n\nあ\nあ ․\n", out.buffered());
}

test "Paperback Collins headwords, accents, pronunciation tags and German symbols" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var printer = Printer{ .out = &out };
    const french = ">H<cafe>ac<>X<>[<hidden>]<coffee\n>H<end>X<\n";
    const end = nextEntry(.collins, french, 0);
    try std.testing.expectEqualStrings(">H<end>X<\n", french[end..]);
    try printer.print(.collins, french[0..end], 'h');
    try printer.print(.collins, french[0..end], 'p');
    const german = "\x05h\x06gru^:\x90\x05p\x06 \xba69\xba \xba333\xba\r";
    try std.testing.expectEqual(german.len, nextEntry(.german, german ++ german, 0));
    try std.testing.expectEqual(german.len, nextEntry(.german, german ++ "tail", 0));
    try printer.print(.german, german, 'h');
    try printer.print(.german, german, 'p');
    try std.testing.expectEqualStrings("café\ncafé.  coffee\ngrüß\ngrüß ♦ \\N'333' \n", out.buffered());
}

test "Robert pointer boundaries and second-line verb headwords" {
    try std.testing.expectEqual(16, nextEntry(.robert, "0123456789abcdef0123456789abcdef", 0));
    const first = "1\naim\x82\nTenses$";
    const book = first ++ "2\nvoir\nrest$";
    const end = nextEntry(.robertv, book, 0);
    try std.testing.expectEqual(first.len, end);
    var buf: [64]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var printer = Printer{ .out = &out };
    try printer.print(.robertv, book[0..end], 'h');
    try printer.print(.robertv, book[end..], 'p');
    try std.testing.expectEqualStrings("\naimé2\nvoir\nrest\n", out.buffered());
}

test "OED entry boundaries, headword spaces and nested transliteration" {
    const first = "<e st=obs><hw>cafe&acu.</hw><pr><gk>ab<in>2</in>g</gk></pr></e>";
    const second = "<ve st=ali><hw>tea</hw></ve>";
    try std.testing.expectEqual(first.len, nextEntry(.oed, first ++ second, 0));
    var buf: [80]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var printer = Printer{ .out = &out };
    try printer.print(.oed, first, 'h');
    try printer.print(.oed, first, 'p');
    try printer.print(.oed, second, 'r');
    try std.testing.expectEqualStrings("café \n†café(αβ₂γ)\n" ++ second, out.buffered());
}

test "AHD absolute offsets, headword tag and final NL marker" {
    var book = "prefix!%@2@%caf\x82%@EH@% 50% off%@NL@%".*;
    for (&book, 0..) |*b, i| b.* ^= @intCast(i >> 1);
    const pos = "prefix!".len;
    const end = nextEntry(.ahd, &book, pos);
    try std.testing.expectEqual(book.len - "%@NL@%".len, end);
    var buf: [100]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var printer = Printer{ .out = &out, .offset = pos };
    for ("hpr") |cmd| try printer.print(.ahd, book[pos..end], cmd);
    try std.testing.expectEqualStrings("café\ncafé 50% off\n%@2@%café%@EH@% 50% off\n", out.buffered());
}

test "dictionary prefix lookup preserves or clears the current address like locate" {
    const a = std.testing.allocator;
    const index = "A\t0\nCafé\t2\ncafe\t2\nCAFES\t4\nDog\t9\n";
    var offsets: std.ArrayList(usize) = .empty;
    defer offsets.deinit(a);
    try index_search.search(a, index, "Cafe.*", true, false, &offsets);
    try std.testing.expectEqualSlices(usize, &.{ 2, 4 }, offsets.items);
    try std.testing.expectError(error.NoMatch, index_search.search(a, index, "A", true, false, &offsets));
    try std.testing.expectEqualSlices(usize, &.{ 2, 4 }, offsets.items);
    try std.testing.expectError(error.NoMatch, index_search.search(a, index, "CAFE", false, false, &offsets));
    try std.testing.expectEqual(0, offsets.items.len);
}
