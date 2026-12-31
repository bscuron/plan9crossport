//! Sky catalogue queries. Optional .scat files are loaded on first use.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const chart = @import("scat/chart.zig");
const records = @import("scat/record.zig");
const tables = @import("scat/tables.zig");
const Record = records.Record;
const Kind = records.Kind;
const Reader = Io.Reader;
const Writer = Io.Writer;
const List = std.ArrayList(Record);
const Env = std.process.Environ.Map;
const read = records.read;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn trim(s: Str) Str {
    return std.mem.trim(u8, s, " \t\r");
}
fn tail(s: Str, word: Str) ?Str {
    if (!std.mem.startsWith(u8, s, word)) return null;
    if (s.len > word.len and std.ascii.isAlphabetic(s[word.len])) return null;
    return trim(s[word.len..]);
}
fn unsigned(s: Str) usize {
    return std.fmt.parseInt(u32, trim(s), 10) catch 0;
}
fn decimal(s: Str) f64 {
    return std.fmt.parseFloat(f64, s) catch 0;
}
fn prefix(name: Str, key: Str) bool {
    var i: usize = 0;
    for (key) |ch| {
        if (ch == ' ') continue;
        while (i < name.len and name[i] == ' ') i += 1;
        if (i >= name.len or std.ascii.toLower(name[i]) != ch) return false;
        i += 1;
    }
    return true;
}
fn named(line: Str) ?Record {
    const tab = std.mem.findScalar(u8, line, '\t') orelse return null;
    const ref = trim(line[tab + 1 ..]);
    for ([_]Str{ "sao", "ngc", "ic", "abell" }, [_]Kind{ .sao, .ngc, .ngc, .abell }) |word, kind| {
        const arg = tail(ref, word) orelse continue;
        return .{ .kind = kind, .name = line[0..tab], .index = unsigned(arg) + @as(usize, if (eq(word, "ic")) 7840 else 0) };
    }
    return null;
}
fn bayer(key: Str) ?[3]u8 {
    const space = std.mem.findScalar(u8, key, ' ') orelse return null;
    var value = [_]u8{ 0, 0, 0 };
    for (tables.constel, 0..) |c, i| if (eq(c, key[space + 1 ..])) {
        value[2] = @intCast(i);
        break;
    };
    if (value[2] == 0) return null;
    const number = unsigned(key[0..space]);
    if (number > 0 and number <= 100) {
        value[0] = @intCast(number);
        return value;
    }
    for (1..25) |i| for ([_]Str{ tables.greek[i], records.greeks[i] }) |letter| {
        if (std.mem.startsWith(u8, key, letter) and letter.len <= space) {
            value[0] = @intCast(100 + i);
            value[1] = @intCast(@min(9, unsigned(key[letter.len..space])));
            return value;
        }
    };
    return null;
}
const Session = struct {
    io: Io,
    arena: std.mem.Allocator,
    display_allocator: ?std.mem.Allocator = null,
    dir: Str,
    out: *Writer,
    files: std.StringHashMapUnmanaged(Str) = .empty,
    list: List = .empty,
    scratch: List = .empty,
    planets: [12]Record = undefined,
    nplanets: usize = 0,
    sidereal: f64 = 0,
    latitude: f64 = 0,
    gamma: f64 = 0,
    offsets: []usize = &.{},
    fn file(self: *Session, comptime base: Str) !Str {
        if (self.files.get(base)) |data| return data;
        const path = try std.fs.path.join(self.arena, &.{ self.dir, base ++ ".scat" });
        const data = Io.Dir.cwd().readFileAlloc(self.io, path, self.arena, .unlimited) catch {
            std.debug.print("scat: can't open {s}\n", .{path});
            return error.MissingCatalog;
        };
        try self.files.put(self.arena, base, data);
        return data;
    }
    fn nameFiles(self: *Session) !void {
        _ = try self.file("name");
        _ = try self.file("bayer");
    }
    fn db(self: *Session, kind: Kind) !Str {
        switch (kind) {
            .sao => {
                try self.nameFiles();
                return self.file("sao");
            },
            .ngc => {
                try self.nameFiles();
                const data = try self.file("ngc2000");
                _ = try self.file("ngc2000type");
                return data;
            },
            .abell => return self.file("abell"),
            else => unreachable,
        }
    }
    fn append(self: *Session, r: Record) !void {
        try self.list.append(self.arena, r);
    }
    fn load(self: *Session, kind: Kind, index: usize) !void {
        const data = try self.db(kind);
        try self.append(try Record.decode(kind, index, data));
    }
    fn patchData(self: *Session, index: usize) !Record {
        const dbfile = try self.file("patch");
        if (self.offsets.len == 0) {
            const sizes = try self.file("patchindex");
            self.offsets = try self.arena.alloc(usize, sizes.len);
            var n: usize = 0;
            for (sizes, self.offsets) |len, *v| {
                n += @as(usize, len) * 4;
                v.* = n;
            }
        }
        if (index == 0 or index >= self.offsets.len or self.offsets[index] > dbfile.len) return error.InvalidRecord;
        return .{ .kind = .patch, .index = index, .data = dbfile[self.offsets[index - 1]..self.offsets[index]] };
    }
    fn flat(self: *Session) !void {
        std.mem.swap(List, &self.scratch, &self.list);
        self.list.clearRetainingCapacity();
        for (self.scratch.items) |r| {
            if (r.kind == .patch) {
                const patch = if (r.data.len != 0) r else try self.patchData(r.index);
                var pos: usize = 4;
                while (pos + 4 <= patch.data.len) : (pos += 4) {
                    const child = records.keyRecord(read(u32, patch.data, pos));
                    try self.load(child.kind, child.index);
                }
            } else if (r.kind != .planet and r.data.len == 0) try self.load(r.kind, r.index) else try self.append(r);
        }
    }
    fn show(self: *Session, all: bool) !void {
        if (!all and self.list.items.len == 0) return self.out.writeAll("empty\n");
        if (!all and self.list.items.len > 2) return self.out.print("{d} items\n", .{self.list.items.len});
        for (self.list.items) |r| {
            try r.print(self.out);
            if (r.data.len == 0 or r.kind == .patch) continue;
            const data = self.files.get("name") orelse continue;
            var lines = std.mem.splitScalar(u8, data, '\n');
            var any = false;
            while (lines.next()) |line| {
                const entry = named(line) orelse continue;
                if (entry.kind != r.kind or entry.index != r.index) continue;
                if (!any) try self.out.writeByte('\t');
                any = true;
                try self.out.print(" \"{s}\"", .{entry.name});
            }
            if (any) try self.out.writeByte('\n');
        }
    }
    fn astronomy(self: *Session, env: *const Env, input: *Reader, flags: Str, initial: bool) !void {
        var storage = std.heap.ArenaAllocator.init(self.arena);
        defer storage.deinit();
        const alloc = storage.allocator();
        var args: std.ArrayList([:0]const u8) = .empty;
        try args.append(alloc, "-p");
        var parts = std.mem.tokenizeAny(u8, flags, " \t");
        while (parts.next()) |arg| try args.append(alloc, try alloc.dupeSentinel(u8, arg, 0));
        var result = Writer.Allocating.init(alloc);
        _ = try @import("astro.zig").runWithInput(self.io, alloc, env, args.items, input, &result.writer);
        if (!initial) try self.out.writeAll(result.written());
        try self.readPositions(result.written());
    }
    fn readPositions(self: *Session, data: Str) !void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        const header = lines.next() orelse return;
        try self.out.print("{s}\n", .{header});
        var location = std.mem.tokenizeScalar(u8, header, ' ');
        for (0..5) |_| _ = location.next();
        self.sidereal = records.parseAngle(location.next() orelse "");
        self.latitude = records.parseAngle(location.next() orelse "");
        self.nplanets = 0;
        while (lines.next()) |line| {
            if (line.len < 11 or self.nplanets == self.planets.len) break;
            const name = trim(line[0..10]);
            const short = if (std.mem.startsWith(u8, name, "The ")) name[4..] else name;
            var fields = std.mem.tokenizeScalar(u8, line[11..], ' ');
            const i = self.nplanets;
            self.planets[i] = .{ .kind = .planet, .index = i, .name = try std.ascii.allocLowerString(self.arena, short), .ra = records.parseAngle(fields.next() orelse break), .dec = records.parseAngle(fields.next() orelse break), .az = decimal(fields.next() orelse break), .alt = decimal(fields.next() orelse break), .semi = decimal(fields.next() orelse break), .phase = decimal(fields.next() orelse "") };
            self.nplanets += 1;
        }
    }
    fn lookupName(self: *Session, key: Str) !void {
        try self.nameFiles();
        var lines = std.mem.splitScalar(u8, try self.file("name"), '\n');
        while (lines.next()) |line| {
            const obj = named(line) orelse continue;
            if (prefix(obj.name, key)) try self.append(obj);
        }
        const target = bayer(key) orelse return;
        const data = try self.file("bayer");
        var pos: usize = 0;
        while (pos + 8 <= data.len) : (pos += 8) {
            const code = data[pos + 4 ..][0..3];
            if (code[0] != target[0] or code[2] != target[2] or (target[1] != 0 and code[1] != target[1])) continue;
            var name = key;
            if (target[0] > 100) {
                const i = target[0] - 100;
                if (std.mem.startsWith(u8, key, tables.greek[i])) name = try std.mem.concat(self.arena, u8, &.{ records.greeks[i], key[tables.greek[i].len..] });
            }
            try self.append(.{ .kind = .sao, .index = read(u32, data, pos), .name = try self.arena.dupe(u8, name) });
        }
    }
    fn cull(self: *Session, filters: Str, keep: bool) !void {
        var sao = false;
        var ngc = false;
        var abell = false;
        var messier = false;
        var types: [256]bool = @splat(false);
        var less: f64 = -std.math.inf(f64);
        var greater: f64 = std.math.inf(f64);
        var tokens = std.mem.tokenizeAny(u8, filters, " \t");
        while (tokens.next()) |word| {
            if (word[0] == '<' or word[0] == '>') {
                const value = std.fmt.parseFloat(f64, if (word.len == 1) tokens.next() orelse "" else word[1..]) catch return std.debug.print("bad magnitude\n", .{});
                if (word[0] == '<') less = @trunc(value * 10) else greater = @trunc(value * 10);
            } else if (eq(word, "sao")) sao = true else if (eq(word, "ngc")) ngc = true else if (eq(word, "abell")) abell = true else if (eq(word, "m")) messier = true else if (records.typeIndex(word)) |i| types[i] = true else return std.debug.print("syntax error in object list\n", .{});
        }
        try self.flat();
        if (sao) _ = try self.db(.sao);
        if (ngc) _ = try self.db(.ngc);
        if (abell) _ = try self.db(.abell);
        const m: Str = if (messier) try self.file("mindex") else "";
        var n: usize = 0;
        for (self.list.items) |r| {
            var match = records.real(r.mag) <= less or records.real(r.mag) >= greater or (sao and r.kind == .sao) or (abell and r.kind == .abell);
            if (r.kind == .ngc) {
                match = match or ngc or types[r.data[21]];
                var pos: usize = 2;
                while (pos + 2 <= m.len) : (pos += 4) if (read(u16, m, pos) == r.index) {
                    match = true;
                    break;
                };
            }
            if (match == keep) {
                self.list.items[n] = r;
                n += 1;
            }
        }
        self.list.items.len = n;
        try self.show(false);
    }
    fn expand(self: *Session, arg: Str) !void {
        const delta = if (arg.len == 0) 0 else std.fmt.parseInt(u8, arg, 10) catch return std.debug.print("syntax error in expand\n", .{});
        try self.flat();
        if (self.list.items.len == 0) return self.show(false);
        const field = chart.Field.bounds(self.list.items, records.real(delta));
        try field.print(self.out);
        var keep: usize = 0;
        for (self.list.items) |r| if (r.kind == .planet) {
            self.list.items[keep] = r;
            keep += 1;
        };
        self.list.items.len = keep;
        // A quarter-degree grid covers the coarser patches near the poles too.
        var seen: [92054]bool = @splat(false);
        var x = field.left;
        while (x <= @min(field.left + 360, field.right)) : (x += 0.25) {
            var y = field.low;
            while (y <= field.high) : (y += 0.25) {
                const index = records.patch(@mod(x, 360), y) orelse continue;
                if (index < seen.len) seen[index] = true;
            }
        }
        for (seen, 0..) |yes, index| if (yes) try self.append(try self.patchData(index));
        try self.flat();
        keep = 0;
        for (self.list.items) |r| if (field.contains(r)) {
            self.list.items[keep] = r;
            keep += 1;
        };
        self.list.items.len = keep;
        try self.show(false);
    }
    fn lookup(self: *Session, env: *const Env, input: *Reader, line: Str) !void {
        var s = trim(line);
        var reset = true;
        while (tail(s, "add")) |next| {
            s = next;
            reset = false;
        }
        if (s.len == 0) return self.show(false);
        if (tail(s, "print")) |rest| {
            if (rest.len != 0) return std.debug.print("print takes no arguments\n", .{});
            return self.show(true);
        }
        if (tail(s, "flat")) |rest| {
            if (rest.len != 0) return std.debug.print("flat takes no arguments\n", .{});
            if (self.list.items.len == 0) return std.debug.print("no records\n", .{});
            try self.flat();
            return self.show(false);
        }
        if (tail(s, "expand")) |arg| return self.expand(arg);
        if (tail(s, "plot")) |options| {
            try self.flat();
            const viewer = @import("imageview.zig");
            const a = self.display_allocator orelse self.arena;
            if (self.list.items.len > 0 and viewer.enabled(env)) {
                var bytes = Writer.Allocating.init(a);
                defer bytes.deinit();
                try chart.render(self.io, a, &bytes.writer, self.list.items, options, self.sidereal, self.latitude);
                _ = try viewer.display(self.io, a, env, "scat", bytes.written(), null);
                return;
            }
            return chart.render(self.io, a, self.out, self.list.items, options, self.sidereal, self.latitude);
        }
        if (tail(s, "astro")) |flags| return self.astronomy(env, input, flags, false);
        if (tail(s, "gamma")) |rest| {
            self.gamma = std.fmt.parseFloat(f64, rest) catch self.gamma;
            return self.out.print("{d:.2}\n", .{self.gamma});
        }
        if (tail(s, "keep")) |filters| return self.cull(filters, true);
        if (tail(s, "drop")) |filters| return self.cull(filters, false);
        for ([_]Str{ "sao", "ngc", "ic", "abell", "m" }, [_]usize{ 258998, 7840, 5386, 2712, 110 }, 0..) |word, limit, i| {
            const rest = tail(s, word) orelse continue;
            const end = std.mem.findNone(u8, rest, "0123456789") orelse rest.len;
            const n = unsigned(rest[0..end]);
            if (n == 0 or n > limit) return std.debug.print("{s} not found\n", .{s});
            if (i < 3 and trim(rest[end..]).len != 0) return std.debug.print("syntax error in {s}\n", .{word});
            if (reset) self.list.clearRetainingCapacity();
            if (i == 4) {
                const data = try self.file("mindex");
                var pos: usize = 0;
                while (pos + 4 <= data.len) : (pos += 4) {
                    const idx = read(u16, data, pos + 2);
                    if (data[pos] == n and idx != 0) try self.append(.{ .kind = .ngc, .index = idx });
                }
            } else try self.load(switch (i) {
                0 => .sao,
                3 => .abell,
                else => .ngc,
            }, if (i == 2) n + 7840 else n);
            return self.show(false);
        }
        for (tables.constel[1..], 0..) |name, i| {
            const rest = tail(s, name) orelse continue;
            if (rest.len != 0) return std.debug.print("syntax error in constellation\n", .{});
            const dbfile = try self.file("con");
            const index = try self.file("conindex");
            if (index.len < i * 2 + 4) return error.InvalidRecord;
            const start: usize = read(u16, index, i * 2);
            const end: usize = read(u16, index, i * 2 + 2);
            if (start > end or end > dbfile.len / 4) return error.InvalidRecord;
            if (reset) self.list.clearRetainingCapacity();
            for (start..end) |k| try self.append(.{ .kind = .patch, .index = read(u32, dbfile, k * 4) });
            return self.show(false);
        }
        for (self.planets[0..self.nplanets]) |p| if (tail(s, p.name) != null) {
            if (reset) self.list.clearRetainingCapacity();
            try self.append(p);
            return self.show(false);
        };
        if (records.typeIndex(s)) |t| {
            _ = try self.db(.ngc);
            if (reset) self.list.clearRetainingCapacity();
            for (try self.file("ngc2000type"), 1..) |v, i| if (v == t) {
                try self.append(.{ .kind = .ngc, .index = i });
            };
            return self.show(false);
        }
        if (s[0] == '"') {
            const end = std.mem.findScalarPos(u8, s, 1, '"') orelse return std.debug.print("bad star name\n", .{});
            if (reset) self.list.clearRetainingCapacity();
            try self.lookupName(s[1..end]);
            if (self.list.items.len == 0) return std.debug.print("{s} not found\n", .{s});
            return self.show(false);
        }
        if (std.ascii.isDigit(s[0])) {
            var fields = std.mem.tokenizeAny(u8, s, " \t");
            const ra = fields.next().?;
            const dec = fields.next() orelse "";
            if (std.mem.findScalar(u8, ra, 'h') == null or dec.len == 0) return std.debug.print("bad coordinates {s}\n", .{s});
            const index = records.patch(records.parseAngle(ra), records.parseAngle(dec)) orelse return std.debug.print("bad coordinates {s}\n", .{s});
            if (reset) self.list.clearRetainingCapacity();
            try self.append(try self.patchData(index));
            return self.show(false);
        }
        std.debug.print("unknown command {s}\n", .{line});
    }
};
pub fn run(io: Io, gpa: std.mem.Allocator, env: *const Env, args: []const [:0]const u8, out: *Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const dir = if (args.len > 0) args[0] else try std.fs.path.join(alloc, &.{ env.get("PLAN9") orelse ".", "sky" });
    var self = Session{ .io = io, .arena = alloc, .display_allocator = gpa, .dir = dir, .out = out };
    var buf: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buf);
    const input = &stdin.interface;
    try self.astronomy(env, input, "", true);
    try out.flush();
    var lower: [8192]u8 = undefined;
    while (true) {
        const text = input.takeSentinel('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        self.lookup(env, input, std.ascii.lowerString(&lower, text)) catch |err| switch (err) {
            error.MissingCatalog => return 1,
            error.InvalidRecord => {
                std.debug.print("scat: invalid catalog record\n", .{});
                return 1;
            },
            else => return err,
        };
        try out.flush();
    }
    // The reference returns status 1 on end of input.
    return 1;
}

test "scat named records, Messier index, flat and filtering" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var session = Session{ .io = std.testing.io, .arena = a, .dir = ".", .out = &out.writer };
    var env = Env.init(a);
    var stdin = Reader.fixed("");
    var ngc: [76]u8 = @splat(0);
    ngc[21] = 11;
    try session.files.put(a, "ngc2000", &ngc);
    try session.files.put(a, "name", "Orion\tngc1\n");
    try session.files.put(a, "bayer", "");
    try session.files.put(a, "ngc2000type", "\x0b");
    try session.files.put(a, "mindex", "\x01\x00\x01\x00");
    try session.lookup(&env, &stdin, "\"ori\"");
    try session.lookup(&env, &stdin, "add m1");
    try session.lookup(&env, &stdin, "add gx");
    try session.lookup(&env, &stdin, "flat");
    try session.lookup(&env, &stdin, "drop galaxy");
    try std.testing.expectEqualStrings("NGC1 \"Orion\"\nNGC1 \"Orion\"\nNGC1\n3 items\n3 items\nempty\n", out.written());
}
test "scat reads astro positions and observer coordinates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out = Writer.Allocating.init(a);
    var session = Session{ .io = std.testing.io, .arena = a, .dir = ".", .out = &out.writer };
    var env = Env.init(a);
    var stdin = Reader.fixed("");
    try session.readPositions("2024  4  8 18:00:00 GMT  2h13m57s +40°00'00\" +74°00'00\"    0\n   The sun  1h11m34s +07°35'09\"  207.4634   54.7118  959.7721  0.3384\n");
    try std.testing.expectEqual(40, session.latitude);
    try session.lookup(&env, &stdin, "sun");
    try std.testing.expect(std.mem.endsWith(u8, out.written(), "sun\t1h11m34.0s +7°35'09.0\" 207.46° 54.71° 15'59.8\" 0.3384\n"));
}

test "sky chart wraps across midnight, renders a zenith-up image" {
    const items = [_]Record{
        .{ .kind = .planet, .index = 0, .name = "sun", .ra = 359.7, .dec = 10, .semi = 960 },
        .{ .kind = .planet, .index = 1, .name = "moon", .ra = 0.5, .dec = 11, .semi = 982 },
    };
    const f = chart.Field.bounds(&items, 0);
    try std.testing.expect(f.contains(items[0]) and f.contains(items[1]));
    try std.testing.expectEqual(2.5, f.right - f.left);
    const alloc = std.testing.allocator;
    var out = Writer.Allocating.init(alloc);
    defer out.deinit();
    try chart.render(std.testing.io, alloc, &out.writer, &items, "dx 180 dy 160 zenithup", 172, 40);
    var reader = Io.Reader.fixed(out.written());
    var image = try @import("memdraw.zig").readmemimage(alloc, &reader);
    defer image.deinit();
    try std.testing.expectEqual(180, image.r.max.x);
    try std.testing.expectEqual(160, image.r.max.y);
}
