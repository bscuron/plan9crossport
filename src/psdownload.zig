// DSC font download filter, shared by psdownload and psfonts.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

const Filter = struct {
    io: Io,
    a: std.mem.Allocator,
    out: *Io.Writer,
    dir: Str,
    fonts: std.StringHashMapUnmanaged(Str) = .empty,
    comment: Str = "%%DocumentFonts:",
    atend: bool = false,

    fn path(self: *Filter, name: Str) !Str {
        return if (std.fs.path.isAbsolute(name)) name else std.fs.path.join(self.a, &.{ self.dir, name });
    }

    fn readList(self: *Filter, list: Str, resident: bool) !void {
        var lines = std.mem.splitScalar(u8, list, '\n');
        var pending: ?Str = null;
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeAny(u8, line[0 .. std.mem.indexOfScalar(u8, line, '%') orelse line.len], " \t\r");
            while (fields.next()) |field| {
                if (resident) {
                    _ = self.fonts.remove(field);
                } else if (pending) |name| {
                    _ = try self.fonts.getOrPutValue(self.a, name, field);
                    pending = null;
                } else pending = field;
            }
        }
        if (pending != null) return error.InvalidFontMap;
    }

    fn embed(self: *Filter, line: Str) !void {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r\n");
        _ = fields.next();
        while (fields.next()) |name| {
            if (eq(name, "(atend)")) {
                self.atend = true;
                break;
            }
            // Removing an entry prevents repeat downloads, even across files.
            const item = self.fonts.fetchRemove(name) orelse continue;
            const file = Io.Dir.cwd().openFile(self.io, try self.path(item.value), .{}) catch continue;
            defer file.close(self.io);
            var buf: [8192]u8 = undefined;
            var reader = file.readerStreaming(self.io, &buf);
            _ = try reader.interface.streamRemaining(self.out);
        }
    }

    fn download(self: *Filter, reader: *Io.Reader) !void {
        var prefix = Io.Writer.Allocating.init(self.a);
        defer prefix.deinit();
        var continued = false;
        while (self.fonts.count() != 0) {
            const start = prefix.written().len;
            _ = try reader.streamDelimiterEnding(&prefix.writer, '\n');
            const eof = reader.bufferedLen() == 0;
            if (!eof) {
                reader.toss(1);
                try prefix.writer.writeByte('\n');
            }
            const line = prefix.written()[start..];
            if (!std.mem.startsWith(u8, line, "%%")) {
                if (!self.atend and !std.mem.startsWith(u8, line, "%!")) break;
                continued = false;
            } else if (std.mem.startsWith(u8, line, self.comment) or (continued and std.mem.startsWith(u8, line, "%%+"))) {
                try self.embed(line);
                continued = true;
            } else continued = false;
            if (eof) break;
        }
        try self.out.writeAll(prefix.written());
        _ = try reader.streamRemaining(self.out);
    }
};

pub fn run(io: Io, gpa: std.mem.Allocator, root: ?Str, args: []const [:0]const u8, wrapper: bool, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try std.fs.path.join(a, &.{ root orelse ".", "postscript", "font" });
    var filter: Filter = .{ .io = io, .a = a, .out = out, .dir = dir, .atend = wrapper };
    var map: Str = if (wrapper) "fontmap" else "map";
    var resident: ?Str = if (wrapper) try filter.path("lw+") else null;
    var printer: ?Str = null;
    var ignore = false;
    if (wrapper) try out.writeAll("%!PS-Adobe-2.0\n");
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const flags = args[i][1..];
        i += 1;
        if (eq(flags, "-")) break;
        for (flags, 0..) |flag, j| switch (flag) {
            'f' => filter.atend = true,
            'I' => ignore = true,
            'D' => {},
            'c', 'm', 'p', 'r', 'H', 'T' => {
                const value: Str = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                    if (i == args.len) return error.Usage;
                    i += 1;
                    break :blk args[i - 1];
                };
                switch (flag) {
                    'c' => filter.comment = value,
                    'm' => map = value,
                    'r' => resident = value,
                    'p' => printer = value,
                    'H' => filter.dir = value,
                    else => {},
                }
                break;
            },
            else => return error.Usage,
        };
    }
    const cwd = Io.Dir.cwd();
    const map_path = try filter.path(map);
    if (cwd.readFileAlloc(io, map_path, a, .unlimited)) |data| {
        filter.readList(data, false) catch |err| {
            if (err != error.InvalidFontMap) return err;
            std.debug.print("psdownload: map table format error - check {s}\n", .{map_path});
            if (!ignore) return 1;
        };
    } else |_| {}
    if (printer) |p| resident = try std.fs.path.join(a, &.{ dir, "printers", p });
    if (resident) |name| {
        if (cwd.readFileAlloc(io, name, a, .unlimited)) |data| try filter.readList(data, true) else |_| {}
    }
    const inputs: []const [:0]const u8 = if (i == args.len) &.{"-"} else args[i..];
    for (inputs) |input| {
        const stdin = eq(input, "-");
        const file = if (stdin) Io.File.stdin() else cwd.openFile(io, input, .{}) catch {
            std.debug.print("psdownload: can't open {s}\n", .{input});
            if (!ignore) return 1;
            continue;
        };
        defer if (!stdin) file.close(io);
        var buf: [8192]u8 = undefined;
        var reader = file.readerStreaming(io, &buf);
        try filter.download(&reader.interface);
    }
    return 0;
}

test "resident and duplicate fonts, continued comments and trailer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out = Io.Writer.Allocating.init(arena.allocator());
    var f: Filter = .{ .io = std.testing.io, .a = arena.allocator(), .out = &out.writer, .dir = "postscript/font" };
    try f.readList("% map\nOne NOTICE\nTwo missing\nThree missing\nFour missing", false);
    try f.readList("Three % resident", true);
    try std.testing.expectEqual(@as(usize, 3), f.fonts.count());
    const source = "%!PS\n%%DocumentFonts: One (atend)\n%%+ Two\nbody\n%%DocumentFonts: Four One";
    var input = Io.Reader.fixed(source);
    try f.download(&input);
    try std.testing.expectEqual(@as(usize, 0), f.fonts.count());
    const notice = try Io.Dir.cwd().readFileAlloc(std.testing.io, "postscript/font/NOTICE", arena.allocator(), .unlimited);
    try std.testing.expectEqualStrings(notice, out.written()[0..notice.len]);
    try std.testing.expectEqualStrings(source, out.written()[notice.len..]);
}
