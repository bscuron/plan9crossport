const std = @import("std");
const Io = std.Io;
const utf = @import("utf.zig");
const Str = []const u8;
const Args = []const [:0]const u8;

fn starts(s: Str, prefix: Str) bool {
    return std.mem.startsWith(u8, s, prefix);
}

const Form = struct {
    const Tag = enum { refer, prefer, list, tped, dag, ideal, grap, chem, dformat, pic, tbl, eqn, man, ms, mm, bits, pictures };
    tags: std.EnumSet(Tag) = .empty,

    fn add(f: *Form, s: Str) void {
        if (std.mem.find(u8, s, "$LIST") != null) f.tags.insert(.list);
        if (std.mem.find(u8, s, "|reference") != null) f.tags.insert(.prefer);
        if (!starts(s, ".")) return;
        if (std.mem.eql(u8, s, ".P")) f.tags.insert(.mm);
        if (starts(s, ".TH") and utf.utflen(s[3..]) >= 3) f.tags.insert(.man);
        if (starts(s, ".begin ") and starts(std.mem.trimStart(u8, s[7..], " "), "dformat")) f.tags.insert(.dformat);
        const requests = [_]struct { Str, Tag }{
            .{ ".[", .refer }, .{ ".PP", .ms }, .{ ".LP", .ms }, .{ ".EQ", .eqn }, .{ ".TS", .tbl }, .{ ".PS", .pic }, .{ ".IS", .ideal }, .{ ".GS", .tped }, .{ ".G1", .grap }, .{ ".GD", .dag }, .{ ".cstart", .chem }, .{ ".BM", .bits }, .{ ".BP", .pictures }, .{ ".PI", .pictures },
        };
        for (requests) |r| if (starts(s, r[0])) f.tags.insert(r[1]);
    }

    fn print(f: *Form, out: *Io.Writer, names: Str, nroff: bool, dev: Str, options: usize) !void {
        const t = f.tags;
        var files = names;
        if (t.contains(.refer)) {
            try out.print("{s}{s}{s}| ", .{ if (t.contains(.list)) @as(Str, "refer -e ") else "refer ", files, if (t.contains(.list)) @as(Str, " ") else "" });
            files = "";
        } else if (t.contains(.prefer)) {
            try out.print("cat {s}| prefer{s}| ", .{ files, if (nroff) @as(Str, " -n") else "" });
            files = "";
        }
        for ([_]Tag{ .dag, .grap, .chem, .dformat }) |tag| if (t.contains(tag)) f.tags.insert(.pic);
        for ([_]Tag{ .tped, .dag, .ideal, .grap, .chem, .dformat, .pic, .tbl }) |tag| {
            if (!f.tags.contains(tag)) continue;
            try out.print("{s} {s} | ", .{ if (tag == .ideal) "ideal -q" else @tagName(tag), files });
            files = "";
        }
        if (t.contains(.eqn)) {
            try out.print("{s} {s} {s} | ", .{ if (nroff) @as(Str, "neqn") else "eqn", dev, files });
            files = "";
        }
        try out.writeAll(if (nroff) "nroff " else "troff ");
        if (t.contains(.man)) try out.writeAll("-man") else if (t.contains(.ms)) try out.writeAll("-ms") else if (t.contains(.mm)) try out.writeAll("-mm");
        if (t.contains(.bits)) try out.writeAll("-mbits");
        if (t.contains(.pictures)) try out.writeAll(" -mpictures");
        try out.writeByte(' ');
        for (0..options) |_| try out.writeAll(" $1");
        try out.print(" {s} {s}\n", .{ dev, files });
    }
};

fn request(line: Str) bool {
    return line.len > 0 and (line[0] == '.' or line[0] == '\'');
}

fn canonical(body: Str) bool {
    // The first sed inserts a separator only before two nonblank,
    // non-backslash runes. One-letter macros keep their indentation.
    var rest = body;
    for (0..2) |_| {
        const r = utf.decode(rest) orelse return false;
        switch (r.value) {
            ' ', '\t', '\\' => return false,
            else => rest = rest[r.width..],
        }
    }
    return true;
}

fn include(io: Io, a: std.mem.Allocator, out: *Io.Writer, source: Str, depth: usize) anyerror!bool {
    var line = source;
    var body: Str = "";
    if (request(line)) {
        var i: usize = 1;
        while (i + 1 < source.len) : (i += 1) {
            if (source[i - 1] != '\\' and starts(source[i..], "\\\"")) {
                line = source[0..i];
                break;
            }
        }
        body = std.mem.trimStart(u8, line[1..], " \t");
        if (body.len >= sed_limit - 2 and canonical(body)) {
            // sed inserts a space between the control character and
            // the request. Warn for each rune at or beyond its limit.
            const size = utf.utflen(body) + 2;
            for (0..size -| (sed_limit - 1)) |_| std.debug.print("sed: Output line too long.\n", .{});
            if (size > sed_limit) {
                // The final sed reads at most sed_limit runes, even
                // when the first substitution added one to a full line.
                var end = body.len - 1;
                while (body[end] & 0xc0 == 0x80) end -= 1;
                body = body[0..end];
            }
        }
    } else {
        // Even without a leading control character, awk can see a
        // standalone dot or apostrophe as the first whitespace field.
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (request(trimmed) and trimmed.len > 1 and (trimmed[1] == ' ' or trimmed[1] == '\t')) body = trimmed[1..];
    }
    var parts = std.mem.tokenizeAny(u8, body, " \t");
    const cmd = parts.next() orelse "";
    const nx = std.mem.eql(u8, cmd, "nx");
    if (nx or std.mem.eql(u8, cmd, "so")) {
        if (depth >= 64) return error.IncludeDepth;
        if (parts.next()) |path| _ = try scan(io, a, out, path, depth + 1, null);
        return nx;
    }
    if (request(line)) {
        try out.writeByte(line[0]);
        // Each enclosing soelim runs the final sed once more.
        var rest = if (canonical(body)) body else line[1..];
        for (0..depth + 1) |_| {
            if (!starts(rest, " ")) break;
            rest = rest[1..];
        }
        line = rest;
    }
    try out.print("{s}\n", .{line});
    return false;
}

const sed_limit = 8192;

fn sedLine(r: *Io.Reader, record: *Io.Writer.Allocating) !bool {
    var left: usize = sed_limit;
    while (utf.read(r) catch null) |rune| {
        if (rune.value == '\n') return true;
        if (rune.value == 0 or left == 0) continue;
        try utf.write(&record.writer, rune.value);
        left -= 1;
    }
    return record.written().len != 0;
}

fn expandPending(io: Io, a: std.mem.Allocator, out: *Io.Writer, pending: *Io.Writer.Allocating) !bool {
    defer pending.clearRetainingCapacity();
    var lines = std.mem.splitScalar(u8, pending.written(), '\n');
    while (lines.next()) |line| {
        if (lines.index == null) break;
        if (try include(io, a, out, line, 0)) return true;
    }
    return false;
}

fn scan(io: Io, a: std.mem.Allocator, out: *Io.Writer, path: ?Str, depth: usize, pending: ?*Io.Writer.Allocating) anyerror!bool {
    const file = if (path) |name| Io.Dir.cwd().openFile(io, name, .{}) catch |err| {
        if (err == error.IsDir) return false;
        std.debug.print("sed: Can't open {f}\n", .{utf.fmtString(name)});
        // awk ignores the status of recursive system() calls.
        if (depth != 0) return false;
        return error.CannotOpenInput;
    } else Io.File.stdin();
    defer if (path != null) file.close(io);
    var buf: [4096]u8 = undefined;
    var input = file.readerStreaming(io, &buf);
    const r = &input.interface;
    var record = Io.Writer.Allocating.init(a);
    defer record.deinit();
    while (true) {
        record.clearRetainingCapacity();
        if (!try sedLine(r, &record)) break;
        if (pending) |batch| {
            try batch.writer.writeAll(record.written());
            try batch.writer.writeByte('\n');
            if (batch.written().len >= 8192 and try expandPending(io, a, out, batch)) return true;
        } else if (try include(io, a, out, record.written(), depth)) return true;
    }
    return false;
}

pub fn run(io: Io, a: std.mem.Allocator, argv: Args, detect: bool, out: *Io.Writer) !u8 {
    if (detect) return doctype(io, a, argv, out);
    // The first sed buffers output across operands. It can report a
    // missing file before awk sees an earlier .so or exits on .nx.
    var batch = Io.Writer.Allocating.init(a);
    defer batch.deinit();
    const pending = if (argv.len > 1) &batch else null;
    var status: u8 = 0;
    for (0..@max(argv.len, 1)) |i| {
        const path = if (argv.len > 0) argv[i] else null;
        const stopped = scan(io, a, out, path, 0, pending) catch |err| switch (err) {
            error.CannotOpenInput => {
                status = 1;
                break;
            },
            else => return err,
        };
        if (stopped) break;
    }
    if (pending) |lines| _ = try expandPending(io, a, out, lines);
    return status;
}

// The tag set already ignores duplicates and input order, so we can
// consume grep's output one record at a time instead of sorting it.
// Keep a partial last record across file boundaries, as sort -u does.
const Requests = struct {
    form: Form = .{},
    line: Io.Writer.Allocating,
    writer: Io.Writer = .{ .buffer = &.{}, .vtable = &.{ .drain = drain } },

    fn commit(self: *Requests) void {
        self.form.add(std.mem.sliceTo(self.line.written(), 0));
        self.line.clearRetainingCapacity();
    }

    fn drain(w: *Io.Writer, data: []const Str, splat: usize) Io.Writer.Error!usize {
        const self: *Requests = @fieldParentPtr("writer", w);
        for (data, 0..) |slice, i| {
            if (slice.len == 0 or (i == data.len - 1 and splat == 0)) continue;
            if (std.mem.findScalar(u8, slice, '\n')) |n| {
                try self.line.writer.writeAll(slice[0..n]);
                self.commit();
                return n + 1;
            }
            try self.line.writer.writeAll(slice);
            return slice.len;
        }
        return 0;
    }
};

fn doctype(io: Io, a: std.mem.Allocator, argv: Args, out: *Io.Writer) !u8 {
    var args = argv;
    var nroff = false;
    var dev: Str = "";
    var options: usize = 0;
    while (args.len > 0 and starts(args[0], "-")) {
        if (std.mem.eql(u8, args[0], "-n")) nroff = true else if (std.mem.eql(u8, args[0], "-T")) dev = "-T" else options += 1;
        args = args[1..];
    }
    // Use the script's grep expression and exit status. For instance,
    // .begin without dformat matches grep but adds no preprocessor.
    const pattern = "\\$LIST|\\|reference|^\\.(EQ|TS|\\[|PS|IS|GS|G1|GD|PP|BM|LP|BP|PI|cstart|begin|TH...)|^\\.P$";
    const search = try a.alloc([:0]const u8, 2 + args.len);
    defer a.free(search);
    search[0] = "-h";
    search[1] = pattern;
    @memcpy(search[2..], args);
    var records = Requests{ .line = .init(a) };
    defer records.line.deinit();
    const status = try @import("grep.zig").run(io, a, search, false, &records.writer);
    if (records.line.written().len != 0) {
        std.debug.print("sort: newline added\n", .{});
        records.commit();
    }
    var names = Io.Writer.Allocating.init(a);
    defer names.deinit();
    for (args, 0..) |name, i| {
        if (i > 0) try names.writer.writeByte(' ');
        try names.writer.writeAll(name);
    }
    try records.form.print(out, names.written(), nroff, dev, options);
    return status;
}

test "grap implies pic before tables and equations" {
    var f = Form{};
    for ([_]Str{ ".G1", ".TS", ".EQ", ".PP" }) |s| f.add(s);
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try f.print(&out, "a", false, "", 0);
    try std.testing.expectEqualStrings("grap a | pic  | tbl  | eqn   | troff -ms   \n", out.buffered());
}

const TrefFields = struct {
    remaining: ?Str,
    fs: Str,

    fn next(fields: *TrefFields) ?Str {
        var text = fields.remaining orelse return null;
        if (std.mem.eql(u8, fields.fs, " ")) {
            text = std.mem.trimStart(u8, text, " \t\n");
            if (text.len == 0) return null;
            const end = std.mem.findAny(u8, text, " \t\n") orelse text.len;
            fields.remaining = text[end..];
            return text[0..end];
        }
        if (fields.fs.len == 0) {
            const rune = utf.decode(text) orelse return null;
            fields.remaining = text[rune.width..];
            return text[0..rune.width];
        }
        var split = std.mem.splitSequence(u8, text, fields.fs);
        const field = split.next();
        fields.remaining = if (split.index != null) split.rest() else null;
        return field;
    }
};

pub fn tref(io: Io, gpa: std.mem.Allocator, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var refs: std.StringHashMapUnmanaged(Str) = .empty;
    const awk = @import("awkparse.zig");
    var source: Str = "";
    var fs: Str = " ";
    var ofs: Str = " ";
    var ors: Str = "\n";
    var rs: u8 = '\n';
    var first = true;
    var nr: usize = 0;
    try out.writeAll(".nr Rp 1\n");
    var record = Io.Writer.Allocating.init(gpa);
    defer record.deinit();
    var used_input = false;
    var fnr: usize = 0;
    // The reference awk reports the last executed line of bin/tref
    // (BEGIN, the Rx rule, or the final print) on an input error.
    var script_line: usize = 4;
    for (0..args.len + 1) |i| {
        if (i == args.len and used_input) break;
        const name: Str = if (i < args.len) args[i] else "-";
        if (name.len == 0) continue;
        if (awk.assignment(name)) |at| {
            const key = name[0..at];
            const value = try awk.argument(a, name[at + 1 ..]);
            if (std.mem.eql(u8, key, "inputfile")) source = value;
            if (std.mem.eql(u8, key, "OFS")) ofs = value;
            if (std.mem.eql(u8, key, "ORS")) ors = value;
            if (std.mem.eql(u8, key, "FS")) fs = value;
            if (std.mem.eql(u8, key, "RS") and value.len != 0) rs = value[0];
            continue;
        }
        used_input = true;
        const stdin = std.mem.eql(u8, name, "-");
        const file = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(io, name, .{}) catch {
            std.debug.print("awk: can't open file {s}\n", .{name});
            if (script_line != 4) std.debug.print(" input record {s}:{d}\n", .{ name, fnr });
            std.debug.print(" source line {d}\n", .{script_line});
            return 2;
        };
        fnr = 0;
        defer if (!stdin) file.close(io);
        var buf: [8192]u8 = undefined;
        var input = file.readerStreaming(io, &buf);
        const r = &input.interface;
        while (true) {
            record.clearRetainingCapacity();
            _ = r.streamDelimiterEnding(&record.writer, rs) catch |err| switch (err) {
                error.ReadFailed => break,
                else => return err,
            };
            const line = std.mem.sliceTo(record.written(), 0);
            if (r.seek != r.end) r.toss(1) else if (line.len == 0) break;
            fnr += 1;
            var words = TrefFields{ .remaining = line, .fs = fs };
            const one = words.next() orelse "";
            const two = words.next() orelse "";
            if (!first) nr += 1;
            if (std.mem.eql(u8, one, "...") and std.mem.eql(u8, two, "Rx")) {
                script_line = 11;
                const value = words.next() orelse "";
                const key = words.next() orelse "";
                try refs.put(a, try a.dupe(u8, key), try a.dupe(u8, value));
                continue;
            }
            script_line = 29;
            if (first) {
                first = false;
                nr = 1;
                try out.print(".lf 1 {s}\n", .{source});
            }
            if (std.mem.eql(u8, one, ".Rf")) {
                if (refs.get(two)) |value| {
                    try out.print(".Rf{s}{s}", .{ ofs, value });
                    while (words.next()) |field| try out.print("{s}{s}", .{ ofs, field });
                    try out.writeAll(ors);
                    continue;
                }
                std.debug.print("tref: {s}:{d}: no ref for {s}\n", .{ source, nr, two });
            }
            try out.print("{s}{s}", .{ line, ors });
        }
    }
    return 0;
}

test "soelim preserves short requests and applies final sed at each level" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    for ([_]Str{ ".   €", ".  €x", "'\tX", ".  x\\a", ".  XX \\\"note", "ordinary \\\"text" }) |line| {
        try std.testing.expect(!try include(std.testing.io, std.testing.allocator, &out, line, 0));
    }
    try std.testing.expect(!try include(std.testing.io, std.testing.allocator, &out, ".   €", 1));
    try std.testing.expectEqualStrings(".  €\n.€x\n'\tX\n. x\\a\n.XX \nordinary \\\"text\n. €\n", out.buffered());
}

test "soelim strips NULs and decodes sed input as runes" {
    var in = Io.Reader.fixed("a\x00b\xffzzz\nend");
    var record = Io.Writer.Allocating.init(std.testing.allocator);
    defer record.deinit();
    try std.testing.expect(try sedLine(&in, &record));
    try std.testing.expectEqualStrings("ab�zzz", record.written());
    record.clearRetainingCapacity();
    try std.testing.expect(try sedLine(&in, &record));
    try std.testing.expectEqualStrings("end", record.written());
}

test "tref literal separators retain empty fields and default whitespace collapses" {
    var csv = TrefFields{ .remaining = ".Rf,key,,extra,", .fs = "," };
    for ([_]Str{ ".Rf", "key", "", "extra", "" }) |field| {
        try std.testing.expectEqualStrings(field, csv.next().?);
    }
    try std.testing.expect(csv.next() == null);
    var words = TrefFields{ .remaining = " \t.Rf  key\t\n", .fs = " " };
    try std.testing.expectEqualStrings(".Rf", words.next().?);
    try std.testing.expectEqualStrings("key", words.next().?);
    try std.testing.expect(words.next() == null);
}

test "soelim keeps complete runes through the sed line limit" {
    const a = std.testing.allocator;
    var data = Io.Writer.Allocating.init(a);
    defer data.deinit();
    for (0..sed_limit) |_| try data.writer.writeAll("€");
    try data.writer.writeAll("discarded\nnext\n");
    var input = Io.Reader.fixed(data.written());
    var record = Io.Writer.Allocating.init(a);
    defer record.deinit();
    try std.testing.expect(try sedLine(&input, &record));
    try std.testing.expectEqual(sed_limit * "€".len, record.written().len);
    record.clearRetainingCapacity();
    try std.testing.expect(try sedLine(&input, &record));
    try std.testing.expectEqualStrings("next", record.written());
}

test "doctype preserves partial records across grep output chunks" {
    var records = Requests{ .line = .init(std.testing.allocator) };
    defer records.line.deinit();
    try records.writer.writeAll(".E");
    try records.writer.writeAll("Q.PP\n.TH€a\n.G1\n");
    try std.testing.expect(records.form.tags.contains(.eqn));
    try std.testing.expect(records.form.tags.contains(.grap));
    try std.testing.expect(!records.form.tags.contains(.man));
    try std.testing.expect(!records.form.tags.contains(.ms));
}
