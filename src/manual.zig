const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Allocator = std.mem.Allocator;
const Pages = std.StringArrayHashMapUnmanaged(void);

fn order(_: void, a: Str, b: Str) bool {
    for (a[0..@min(a.len, b.len)], b[0..@min(a.len, b.len)]) |x, y| {
        if (x == y) continue;
        if (x == '.' or y == '.') return x == '.';
        if (x == '-' or y == '-') return x == '-';
        return x < y;
    }
    return a.len < b.len;
}

fn look(a: Allocator, io: Io, root: Str, args: Args, out: *Io.Writer) !u8 {
    var keys: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        var words = std.mem.tokenizeAny(u8, arg, " \n");
        while (words.next()) |word| {
            const key = try a.alloc(u8, word.len);
            var n: usize = 0;
            for (word) |c| {
                if (std.ascii.isAlphanumeric(c) or c == '_') {
                    key[n] = std.ascii.toLower(c);
                    n += 1;
                }
            }
            if (n > 0) try keys.append(a, key[0..n]);
        }
    }
    if (keys.items.len == 0) {
        std.debug.print("usage: lookman key ...\n", .{});
        return 1;
    }
    const path = try std.fs.path.join(a, &.{ root, "man", "lookman.index" });
    const data = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| {
        if (err == error.OutOfMemory) return err;
        for (keys.items) |_| std.debug.print("look: can't open {s}\n", .{path});
        return 1;
    };
    var pages: Pages = .empty;
    for (keys.items, 0..) |key, i| {
        var next: Pages = .empty;
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, key)) continue;
            const name = if (std.mem.cutScalarLast(u8, line, '\t')) |parts| parts[1] else line;
            if (i == 0 or pages.contains(name)) try next.put(a, name, {});
        }
        pages = next;
    }
    std.mem.sort(Str, pages.keys(), {}, struct {
        fn less(_: void, x: Str, y: Str) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    for (pages.keys()) |entry| {
        // Strip only numeric manN directory prefixes, as lookman's sed does.
        var name = entry;
        if (std.mem.cutLast(u8, entry, "/man/man")) |parts| {
            if (std.mem.findScalar(u8, parts[0], '/')) |first| {
                const n = std.mem.findNone(u8, parts[1], "0123456789") orelse parts[1].len;
                if (n < parts[1].len and parts[1][n] == '/') name = try std.mem.concat(a, u8, &.{ entry[0..first], parts[1][n + 1 ..] });
            }
        }
        const pair = std.mem.cutScalarLast(u8, name, '.') orelse {
            try out.print("{s}\n", .{name});
            continue;
        };
        try out.print("man {s} {s} # {s}({s})\n", .{ pair[1], pair[0], pair[0], pair[1] });
    }
    // The reference rc script exits with the nonempty status string "0".
    return 1;
}

// Read only the selected .fp records. man/fonts is an rc script, but
// the installed font sets use a quoted literal and need no shell execution.
fn fontRequests(source: Str) Str {
    var family: Str = "";
    var selected = false;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.index) |offset| {
        const raw = lines.next().?;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "MANFONT=")) family = std.mem.trim(u8, line[8..], " '\"");
        if (std.mem.startsWith(u8, line, "case ")) selected = std.mem.eql(u8, line[5..], family);
        if ((selected or family.len == 0) and std.mem.startsWith(u8, line, "FONTS='")) {
            const body = std.mem.trimStart(u8, source[offset..], " \t\r")["FONTS='".len..];
            const end = std.mem.findScalar(u8, body, '\'') orelse break;
            var commands = std.mem.tokenizeScalar(u8, body[0..end], '\n');
            while (commands.next()) |cmd| if (!std.mem.startsWith(u8, cmd, ".fp ")) return "";
            return body[0..end];
        }
    }
    return "";
}
fn typeset(io: Io, a: Allocator, root: Str, input: Str, out: *Io.Writer) !void {
    const config = try std.fs.path.join(a, &.{ root, "man", "fonts" });
    const source = Io.Dir.cwd().readFileAlloc(io, config, a, .limited(1024 * 1024)) catch "";
    const requests = std.mem.trimEnd(u8, fontRequests(source), "\r\n");
    const page = if (requests.len == 0) input else try std.mem.concat(a, u8, &.{ requests, "\n", input });
    try @import("troff.zig").formatManual(io, a, root, page, out, .device, false);
}

const View = enum { terminal, typeset, paths, proof, page, html };
const Env = std.process.Environ.Map;
fn preview(io: Io, a: Allocator, env: *const Env, root: Str, path: Str, view: View, out: *Io.Writer) !u8 {
    const cwd = Io.Dir.cwd();
    if (view == .html) {
        const ext = std.fs.path.extension(path);
        const existing = try std.fmt.allocPrintSentinel(a, "{s}.html", .{path[0 .. path.len - ext.len]}, 0);
        if (cwd.access(io, existing, .{})) |_| {
            return @import("desktop.zig").web(io, a, env, &.{existing});
        } else |_| {}
    }
    const input = try cwd.readFileAlloc(io, path, a, .unlimited);
    var device = Io.Writer.Allocating.init(a);
    try typeset(io, a, root, try @import("eqn.zig").manual(io, a, input), &device.writer);
    switch (view) {
        .proof => return @import("proof.zig").show(io, a, env, device.written(), out),
        .page => {
            var ps = Io.Writer.Allocating.init(a);
            try @import("tr2post.zig").convertInput(io, a, root, &.{}, device.written(), &ps.writer);
            const interactive = @import("imageview.zig").enabled(env);
            var pages = Io.Writer.Allocating.init(a);
            try @import("postscript/dpost.zig").render(a, ps.written(), 100, if (interactive) &pages.writer else out);
            if (interactive) try @import("pageview.zig").run(io, a, env, "page", pages.written(), &.{});
            return 0;
        },
        .html => {
            // Keep the generated page available for asynchronous browsers.
            const dir = env.get("TMPDIR") orelse env.get("TEMP") orelse if (@import("builtin").os.tag == .windows) "." else "/tmp";
            var random: [16]u8 = undefined;
            io.random(&random);
            const name = try std.fmt.allocPrint(a, "man-{x}.html", .{random});
            const filename = try std.fs.path.joinZ(a, &.{ dir, name });
            {
                const file = try cwd.createFile(io, filename, .{ .exclusive = true, .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600) });
                errdefer cwd.deleteFile(io, filename) catch {};
                defer file.close(io);
                var buffer: [8192]u8 = undefined;
                var writer = file.writerStreaming(io, &buffer);
                try @import("troff2html.zig").convertInput(a, device.written(), &writer.interface);
                try writer.interface.flush();
            }
            return @import("desktop.zig").web(io, a, env, &.{filename});
        },
        else => unreachable,
    }
}

const Section = struct {
    path: Str,
    index: Str,
};

fn sectionDirs(io: Io, a: Allocator, root: Str) !Pages {
    var dirs: Pages = .empty;
    var dir = Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ root, "man" }), .{ .iterate = true }) catch return dirs;
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.name.len <= 3 or !std.mem.startsWith(u8, entry.name, "man")) continue;
        if (entry.kind != .directory) {
            const stat = dir.statFile(io, entry.name, .{}) catch continue;
            if (stat.kind != .directory) continue;
        }
        try dirs.put(a, try a.dupe(u8, entry.name[3..]), {});
    }
    return dirs;
}

fn localPages(a: Allocator, io: Io, dir: Str, word: Str, pages: *Pages) !bool {
    var home = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return false;
    defer home.close(io);
    var it = home.iterate();
    var found = false;
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, word) or entry.kind == .directory) continue;
        const ext = entry.name[word.len..];
        if (ext.len < 2 or ext[0] != '.' or !std.ascii.isDigit(ext[1])) continue;
        try pages.put(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, entry.name }), {});
        found = true;
    }
    return found;
}

fn usage() u8 {
    std.debug.print("Usage: man [-hnpPtw] [0-9] [0-9] ... [--] name1 name2 ...\n", .{});
    return 1;
}

pub fn run(io: Io, alloc: Allocator, env: *const Env, search: bool, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const root = env.get("PLAN9") orelse try std.fs.path.resolve(a, &.{ try std.process.executableDirPathAlloc(io, a), ".." });
    if (search) return look(a, io, root, argv, out);
    var args = argv;
    const available = try sectionDirs(io, a, root);
    var sections: Pages = .empty;
    var view: View = .terminal;
    while (args.len != 0) {
        const arg = args[0];
        if (available.contains(arg)) {
            try sections.put(a, arg, {});
        } else if (std.mem.eql(u8, arg, "-w")) view = .paths else if (std.mem.eql(u8, arg, "-n")) {
            view = .terminal;
        } else if (std.mem.eql(u8, arg, "-t")) {
            view = .typeset;
        } else if (std.mem.eql(u8, arg, "-p")) {
            view = .proof;
        } else if (std.mem.eql(u8, arg, "-P")) {
            view = .page;
        } else if (std.mem.eql(u8, arg, "-h")) {
            view = .html;
        } else if (std.mem.eql(u8, arg, "--")) {
            args = args[1..];
            if (args.len == 0) return 1;
            break;
        } else if (std.mem.startsWith(u8, arg, "-")) return usage() else break;
        args = args[1..];
    }
    if (args.len == 0) return usage();
    if (sections.count() == 0) for (available.keys()) |sec| {
        if (std.ascii.isDigit(sec[0])) try sections.put(a, sec, {});
    };
    var pages: Pages = .empty;
    const indexes = try a.alloc(Section, sections.count());
    for (sections.keys(), indexes) |sec, *entry| {
        const dir = try std.fmt.allocPrint(a, "{s}/man/man{s}", .{ root, sec });
        const path = try std.fmt.allocPrint(a, "{s}/INDEX", .{dir});
        entry.* = .{ .path = dir, .index = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch "" };
    }
    for (args) |word| {
        var pattern = try @import("regexp.zig").Matcher.init(a, try std.fmt.allocPrint(a, "^{s} ", .{word}), .{});
        var found = false;
        for (indexes) |section| {
            var lines = std.mem.tokenizeScalar(u8, section.index, '\n');
            while (lines.next()) |line| {
                if (!try pattern.matches(line)) continue;
                const pair = std.mem.cutScalar(u8, line, ' ') orelse continue;
                try pages.put(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ section.path, pair[1] }), {});
                found = true;
            }
        }
        // Some local manuals are installed without rebuilding INDEX.
        if (!found and std.fs.path.basename(word).len == word.len) {
            for (indexes) |section| {
                if (try localPages(a, io, section.path, word, &pages)) found = true;
            }
        }
        if (!found) std.debug.print("man: no manual page {s}\n", .{word});
    }
    std.mem.sort(Str, pages.keys(), {}, order);
    var any = false;
    for (pages.keys()) |page| {
        Io.Dir.cwd().access(io, page, .{}) catch |err| {
            std.debug.print("ls: {s}: {s}\n", .{ page, @import("metadata.zig").errorText(err) });
            continue;
        };
        any = true;
        if (view == .paths) try out.print("{s}\n", .{page}) else {
            var per_page = std.heap.ArenaAllocator.init(alloc);
            defer per_page.deinit();
            const pa = per_page.allocator();
            if (view == .proof or view == .page or view == .html) {
                const status = try preview(io, pa, env, root, page, view, out);
                if (status != 0) return status;
                continue;
            }
            const mode: @import("troff.zig").Mode = if (view == .terminal) .terminal else .device;
            const source = try Io.Dir.cwd().readFileAlloc(io, page, pa, .unlimited);
            const equations = try @import("eqn.zig").manual(io, pa, source);
            const prepared = if (mode == .terminal) try @import("tbl.zig").terminalManual(io, pa, root, equations) else equations;
            if (mode == .device) try typeset(io, pa, root, prepared, out) else try @import("troff.zig").formatManual(io, pa, root, prepared, out, mode, true);
        }
    }
    return @intFromBool(!any);
}

test "manual section order puts the base page before extensions" {
    try std.testing.expect(order({}, "9p.3", "9p-cmdbuf.3"));
    try std.testing.expect(order({}, "9p-cmdbuf.3", "9pclient.3"));
}

fn signature(line: Str, key: Str) bool {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    while (words.next()) |entry| {
        const word = if (entry[0] == '*') entry[1..] else entry;
        if (word.len > key.len and word[key.len] == '(' and std.ascii.eqlIgnoreCase(word[0..key.len], key)) return true;
    }
    return false;
}
fn synopsis(a: Allocator, source: Str, key: Str, out: *Io.Writer) !void {
    const begin = std.mem.find(u8, source, ".SH SYNOPSIS") orelse return;
    var lines = std.mem.splitScalar(u8, source[begin..], '\n');
    _ = lines.next();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, ".SH ")) break;
        var text = std.mem.trim(u8, line, " \t\r");
        if (text.len == 0) continue;
        if (text[0] == '.') {
            if (!std.mem.startsWith(u8, text, ".B ")) continue;
            text = text[3..];
        }
        var words = std.mem.tokenizeAny(u8, text, " \t");
        while (words.next()) |word| {
            if (buf.items.len != 0) try buf.append(a, ' ');
            try buf.appendSlice(a, word);
        }
        if (std.mem.endsWith(u8, buf.items, ",")) continue;
        if (signature(buf.items, key)) try out.print("\t{s}\n", .{buf.items});
        buf.clearRetainingCapacity();
    }
}
fn systemMan(a: Allocator, io: Io, key: Str, out: *Io.Writer) !void {
    if (@import("builtin").os.tag == .windows) return;
    for ([_]Str{ "2", "3" }) |section| {
        const result = std.process.run(a, io, .{ .argv = &.{ "/usr/bin/man", section, key } }) catch continue;
        var end: usize = 0;
        for (result.stdout) |c| {
            if (c == 8) {
                end -|= 1;
                continue;
            }
            result.stdout[end] = c;
            end += 1;
        }
        var lines = std.mem.splitScalar(u8, result.stdout[0..end], '\n');
        var inside = false;
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, "SYNOPSIS") != null) inside = true;
            if (std.mem.find(u8, line, "DESCRIPTION") != null) inside = false;
            if (!inside or !signature(line, key)) continue;
            if (line[0] == ' ' or line[0] == '+') try out.print("\t{s}\n", .{line[1..]}) else try out.print("{s}\n", .{line});
        }
    }
}

pub fn sig(io: Io, gpa: Allocator, root: ?Str, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var keys: std.ArrayList(Str) = .empty;
    for (args) |arg| {
        var words = std.mem.tokenizeAny(u8, arg, " \n");
        while (words.next()) |word| {
            const key = try a.alloc(u8, word.len);
            var i: usize = 0;
            for (word) |c| if (std.ascii.isAlphanumeric(c) or c == '_') {
                key[i] = std.ascii.toLower(c);
                i += 1;
            };
            if (i != 0) try keys.append(a, key[0..i]);
        }
    }
    if (keys.items.len == 0) {
        std.debug.print("Usage: sig function ...\n", .{});
        return 1;
    }
    const prefix = root orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
    const dir = try Io.Dir.cwd().openDir(io, try std.fs.path.join(a, &.{ prefix, "man", "man3" }), .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.find(u8, entry.name, ".3") != null) try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort(Str, names.items, {}, order);
    var pages: std.ArrayList(Str) = .empty;
    for (names.items) |name| try pages.append(a, dir.readFileAlloc(io, name, a, .unlimited) catch continue);
    for (keys.items) |key| {
        for (pages.items) |page| try synopsis(a, page, key, out);
        try systemMan(a, io, key, out);
    }
    return 0;
}

test "manual font selection accepts only literal font mounts" {
    const source = "MANFONT=sample\ncase old\nFONTS='.fp 1 R Old\n'\ncase sample\nFONTS='.fp 1 R Roman\n.fp 2 I Italic\n'\n";
    try std.testing.expectEqualStrings(".fp 1 R Roman\n.fp 2 I Italic\n", fontRequests(source));
    try std.testing.expectEqualStrings("", fontRequests("FONTS='.fp 1 R Roman\n.so other\n'"));
}
