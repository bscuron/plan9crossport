const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const utf = @import("utf.zig");
const data = @import("dictdata.zig");
const ahd = @import("dictahd.zig");
const markup = @import("dictmarkup.zig");
const roget = @import("dictroget.zig");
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
fn lineEnd(format: data.Format, book: Str, start: usize) ?usize {
    // Each nextoff function is called with the current offset plus one.
    // Brdline leaves an oversized or unterminated line unconsumed.
    var reader = Io.Reader.fixed(book);
    reader.seek = start + 1;
    var input = @import("bio.zig").Biobuf{ .reader = &reader };
    const marker: Str = switch (format) {
        .simple => {
            _ = (input.rdline('\n') catch unreachable) orelse return null;
            return reader.seek;
        },
        .roget => return roget.next(&input),
        .collins => ">H<",
        .thesaurus => "*L",
        .slang => "me ",
        .movie => "$$",
        else => unreachable,
    };
    // Even the first fragment can be a header after an absolute seek.
    while (input.rdline('\n') catch unreachable) |line| {
        if (starts(line, marker)) return reader.seek - line.len;
    }
    return null;
}

// Logical address used by + and -. A binary header can describe an
// entry extending past EOF, and Robert offsets are purely arithmetic.
fn recordEnd(format: data.Format, book: Str, start: usize) ?usize {
    if (format != .robert and start >= book.len) return switch (format) {
        // These readers return the seek position at EOF, yielding an empty record.
        .oed, .pgw, .roget => start +| 1,
        else => null,
    };
    return switch (format) {
        .roget, .simple, .collins, .thesaurus, .slang, .movie => lineEnd(format, book, start),
        .ahd => ahd.next(book, start),
        .oed => markup.nextOed(book, start),
        .robert => robert.pointerEnd(start),
        .robertv => robert.flexEnd(book, start),
        .german => collins.germanEnd(book, start),
        .world => world.next(book, start),
        .pgw => markup.nextWebster(book, start),
    };
}

// mkindex uses the remaining bytes as a final record when nextoff fails.
fn nextEntry(format: data.Format, book: Str, start: usize) usize {
    if (start >= book.len) return book.len;
    return @min(recordEnd(format, book, start) orelse book.len, book.len);
}

// These C formatter globals persist between records and commands, but
// each invocation of dict or mkindex starts with a clean state.
const PrintState = struct {
    oed_values: markup.OedValues = @splat(""),
    collins_hidden: bool = false,
};

const Printer = struct {
    program: Str = "dict",
    state: PrintState = .{},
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
            .pgw, .oed => try markup.print(p, entry, cmd, format == .pgw),
            .collins, .german => try collins.print(p, entry, cmd, format == .german),
            .robert => try (p.robert_files orelse return error.MissingRobertFile).print(p, entry, cmd),
            .robertv => try robert.flex(p, entry, cmd),
            .world => try world.print(p, entry, cmd),
            .thesaurus => try p.thesaurus(entry, cmd),
            .roget => try roget.print(p, entry, cmd),
            .slang => try @import("dicttagged.zig").slang(p, entry, cmd),
            .movie => try @import("dicttagged.zig").movie(p, entry, cmd),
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
    print_state: PrintState = .{},
    fn reset(s: *Session, pos: usize) !void {
        s.offsets.clearRetainingCapacity();
        s.current = 0;
        try s.offsets.append(s.a, pos);
    }
    fn entryEnd(s: *Session, pos: usize) ?usize {
        return recordEnd(s.format, s.book, pos);
    }
    fn entryBytes(s: *Session, pos: usize) ?Str {
        const end = s.entryEnd(pos) orelse return null;
        // getentry uses the count actually returned by Bread. Never
        // pass an incomplete pointer to the auxiliary file decoder.
        if (end < pos) return null;
        const entry = s.book[@min(pos, s.book.len)..@min(end, s.book.len)];
        if (s.format == .robert and entry.len < 16) return null;
        return entry;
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
                if (n == 0) return;
                // strtoul saturates on overflow. The range diagnostic
                // formats the resulting unsigned long with %d.
                const pos = std.fmt.parseInt(usize, text[0..n], 10) catch std.math.maxInt(usize);
                if (c == '#') try s.reset(pos) else if (pos > 0 and pos <= s.offsets.items.len) {
                    s.current = pos - 1;
                } else std.debug.print("dict: .{d} not in range [1,{d}], ignored\n", .{ @as(i32, @bitCast(@as(u32, @truncate(pos)))), s.offsets.items.len });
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
            std.debug.print("dict: unknown command {f}\n", .{utf.fmtString(&.{cmd})});
            return;
        }
        if (text.len > 1) std.debug.print("dict: extra stuff after command {c} ignored\n", .{cmd});
        s.last = command_char;
        const all = cmd != command_char;
        if (all) s.current = 0;
        if (s.debug and all and cmd == 'a') try s.out.print("{d} entries, cur=1\n", .{s.offsets.items.len});
        // execcmd keeps one line length for the entire command. A
        // missing movie title leaves the numbered prefix on this line.
        var p = Printer{ .out = s.out, .state = s.print_state, .robert_files = s.robert_files };
        defer s.print_state = p.state;
        while (s.current < s.offsets.items.len) {
            const pos = s.offsets.items[s.current];
            s.current += 1;
            if (all) try s.out.print("{d}\t", .{s.current});
            if (cmd == 'a') try s.out.print("#{d}\n", .{pos}) else {
                p.offset = pos;
                if (all) p.col += 4 + @as(usize, @intFromBool(s.current > 10));
                if (s.debug) p.debug_offset = pos;
                if (s.entryBytes(pos)) |entry| {
                    try p.print(s.format, entry, cmd);
                } else {
                    std.debug.print("dict: couldn't seek to entry\n", .{});
                    if (s.format == .collins) try p.print(.collins, "", cmd) else try p.nl(0);
                }
                if (all and cmd != 'h') {
                    try s.out.writeByte('\n');
                    p.col = 0;
                }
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
fn present(io: Io, a: Allocator, root: Str, book: data.Book) !bool {
    return exists(io, try std.fs.path.join(a, &.{ root, book.path })) and
        exists(io, try std.fs.path.join(a, &.{ root, book.index }));
}

fn usage(io: Io, a: Allocator, root: Str, out: *Io.Writer) !u8 {
    try out.writeAll("Usage: dict [-d dict] [-k] [-c cmd] [word]\ndictionaries (brackets mark dictionaries not present on this system):\n");
    for (data.books) |book| {
        const found = try present(io, a, root, book);
        try out.print("   {s}{s}\t{s}{s}\n", .{ if (found) @as(Str, "") else "[", book.name, book.desc, if (found) @as(Str, "") else "]" });
    }
    return 1;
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
    var selected: ?data.Book = if (mkindex) data.books[0] else null;
    var line: ?Str = null;
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (eq(arg, "--")) break;
        for (arg[1..], 2..) |flag, n| switch (flag) {
            'D' => debug +|= 1,
            'k' => key = !mkindex,
            'c', 'd' => {
                // mkindex only implements -d and -D. ARGBEGIN ignores
                // other flags and leaves the next argument untouched.
                if (mkindex and flag == 'c') continue;
                const value: ?Str = if (n < arg.len) arg[n..] else if (args.len > 0) blk: {
                    const v = args[0];
                    args = args[1..];
                    break :blk v;
                } else null;
                if (flag == 'c') {
                    line = value orelse return usage(io, a, root, out);
                } else {
                    selected = for (data.books) |book| {
                        if (value != null and eq(value.?, book.name)) break book;
                    } else {
                        if (!mkindex) return usage(io, a, root, out);
                        std.debug.print("mkindex: unknown dictionary: {f}\n", .{utf.fmtString(value orelse "<nil>")});
                        return 1;
                    };
                }
                break;
            },
            else => if (!mkindex) return usage(io, a, root, out),
        };
    }
    const info = selected orelse for (data.books) |book| {
        if (try present(io, a, root, book)) break book;
    } else {
        std.debug.print("dict: no dictionaries present on this system\n", .{});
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
    if (!mkindex) {
        if (args.len > 1 or (args.len == 1 and line != null)) return usage(io, a, root, out);
        if (args.len == 1) line = try std.fmt.allocPrint(a, "/{s}/P\n", .{args[0]});
    }
    // The original indexer opens paths relative to its working directory.
    // Keep the port's explicit dictpath override and PLAN9/dict fallback.
    if (mkindex and env.get("dictpath") == null and exists(io, info.path)) files.root = ".";
    const path = try std.fs.path.join(a, &.{ files.root, info.path });
    const book = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch {
        std.debug.print("{s}: can't open dictionary {s}\n", .{ if (mkindex) @as(Str, "mkindex") else "dict", path });
        return 1;
    };
    if (mkindex) {
        var p = Printer{
            .out = out,
            .program = "mkindex",
            .robert_files = &files,
            .limit = 2000,
        };
        var pos: usize = 0;
        while (pos < book.len) {
            const end = nextEntry(info.format, book, pos);
            try out.print("{d}\t", .{pos});
            p.offset = pos;
            p.col = 4;
            if (debug != 0) p.debug_offset = pos;
            try p.print(info.format, book[pos..end], 'h');
            if (info.format != .roget and info.format != .movie) try p.nl(0);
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

test "Collins pronunciation state persists until a closing tag or headword" {
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var p = Printer{ .out = &out };
    try p.print(.collins, ">H<one>X< >[<hidden\n", 'p');
    try p.print(.collins, ">H<not printed>X<\n", 'r');
    try p.print(.collins, ">H<two>X<hidden>]<visible\n", 'p');
    try std.testing.expectEqualStrings("one.   visible\n", out.buffered());
    out.end = 0;
    try p.print(.collins, ">[<hidden\n", 'p');
    try p.print(.collins, ">H<word>X<\n", 'h');
    try p.print(.collins, "raw", 'r');
    try std.testing.expectEqualStrings("word\nraw\n", out.buffered());
}

test "binary dictionary addresses use declared offsets but reads stop at EOF" {
    const book = "\x00\x03\x00\x04\x00\x08one";
    var buf: [32]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session{ .a = std.testing.allocator, .book = book, .index = "", .out = &out, .format = .world };
    try std.testing.expectEqual(21, s.entryEnd(0).?);
    try std.testing.expectEqualStrings(book, s.entryBytes(0).?);
    try std.testing.expectEqual(book.len, nextEntry(.world, book, 0));
    try std.testing.expect(s.entryEnd(4) == null);
    s.format = .robert;
    try std.testing.expectEqual(16, s.entryEnd(0).?);
    try std.testing.expectEqual(32, s.entryEnd(15).?);
    try std.testing.expectEqual(48, s.entryEnd(32).?);
    try std.testing.expect(s.entryBytes(0) == null);
    try std.testing.expect(s.entryBytes(32) == null);
    try std.testing.expect(s.entryBytes(std.math.maxInt(usize)) == null);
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

test "Webster buffered accents, expansions and record boundaries" {
    const first = "<p><hw>cafe&acute;</hw><BR>&ffilig;ne&par;last";
    try std.testing.expectEqual(first.len, nextEntry(.pgw, first ++ "<p>{<hw>next</hw>", 0));
    var buf: [80]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var printer = Printer{ .out = &out };
    try printer.print(.pgw, first, 'h');
    try printer.print(.pgw, first, 'p');
    // A record without a closing tag leaves its last rune buffered.
    try std.testing.expectEqualStrings("café \n  café\n  ffine\n  las", out.buffered());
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

test "dictionary Brdline seeks, buffer limits and mkindex fallback" {
    const padding: [@import("bio.zig").buffer_size - 1]u8 = @splat('x');
    const exact = padding ++ "\n";
    const prefix = "*Lone\n";
    const over = prefix ++ "x" ++ exact ++ "*Ltwo\n";
    try std.testing.expectEqual(1, recordEnd(.thesaurus, "x*Lone\n", 0).?);
    try std.testing.expectEqual(prefix.len + exact.len, recordEnd(.thesaurus, prefix ++ exact ++ "*Ltwo\n", 0).?);
    try std.testing.expect(recordEnd(.thesaurus, over, 0) == null);
    try std.testing.expectEqual(over.len, nextEntry(.thesaurus, over, 0));
    try std.testing.expectEqual(prefix.len, recordEnd(.roget, over, 0).?);
    try std.testing.expectEqual(1, recordEnd(.roget, "xx" ++ exact, 0).?);
}

test "movie and slang lookup require a complete following header" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var s = Session{ .a = std.testing.allocator, .book = "$$\nTI One\n$$", .index = "", .out = &out, .format = .movie };
    try std.testing.expect(s.entryEnd(0) == null);
    s.book = "$$\nTI One\n$$\nTI Two\n";
    try std.testing.expectEqual(10, s.entryEnd(0).?);
    try std.testing.expect(s.entryEnd(10) == null);
    s.format = .slang;
    s.book = "me one\nme two";
    try std.testing.expect(s.entryEnd(0) == null);
    s.book = "me one\nme two\n";
    try std.testing.expectEqual(7, s.entryEnd(0).?);
}

test "Roget headwords, punctuation, cross-references and incomplete boundaries" {
    const entry = "1.\tRed [old form]eye {label} Cat -- red ,red; &c (bird) 45.\n  more ;text\n";
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    var p = Printer{ .out = &out };
    try p.print(.roget, entry, 'h');
    try std.testing.expectEqualStrings("RedeyeCat", out.buffered());
    out.end = 0;
    p.col = 0;
    try p.print(.roget, entry, 'p');
    try std.testing.expectEqualStrings("Red [old form]eye {label} Cat\n\n  red, red; /bird/. more; text\n", out.buffered());
    const book = entry ++ "2. incomplete -- last";
    try std.testing.expectEqual(entry.len, nextEntry(.roget, book, 0));
    try std.testing.expectEqual(entry.len + 1, nextEntry(.roget, book, entry.len));
}
