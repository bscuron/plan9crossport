const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

fn usage() u8 {
    std.debug.print("usage: src [-n] [-s symbol] executable ...\n", .{});
    return 1;
}

fn regular(io: Io, path: Str) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

fn candidate(io: Io, a: Alloc, path: [:0]const u8) !?[:0]const u8 {
    if (regular(io, path)) return path;
    if (@import("builtin").os.tag == .windows and !std.ascii.endsWithIgnoreCase(path, ".exe")) {
        const exe = try std.fmt.allocPrintSentinel(a, "{s}.exe", .{path}, 0);
        if (regular(io, exe)) return exe;
    }
    return null;
}

fn find(io: Io, a: Alloc, env: *const Env, name: [:0]const u8) !?[:0]const u8 {
    if (try candidate(io, a, name)) |path| return path;
    if (std.fs.path.dirname(name) != null) return null;
    if (env.get("PLAN9")) |root| {
        const path = try std.fs.path.joinZ(a, &.{ root, "bin", name });
        if (try candidate(io, a, path)) |match| return match;
    }
    var dirs = std.mem.splitScalar(u8, env.get("PATH") orelse "", std.fs.path.delimiter);
    while (dirs.next()) |dir| {
        const path = try std.fs.path.joinZ(a, &.{ dir, name });
        if (try candidate(io, a, path)) |match| return match;
    }
    return null;
}

pub fn run(io: Io, alloc: Alloc, user: Str, env: *const Env, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var print = false;
    var names = [_]Str{ "", "threadmain", "p9main", "main" };
    while (args.len > 0 and std.mem.startsWith(u8, args[0], "-")) {
        if (eq(args[0], "-n")) {
            print = true;
        } else if (eq(args[0], "-s") and args.len > 1) {
            names[0] = args[1];
            args = args[1..];
        } else return usage();
        args = args[1..];
    }
    if (args.len == 0) return usage();
    var status: u8 = 0;
    for (args) |name| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try find(io, a, env, name) orelse {
            std.debug.print("{s}: not found\n", .{name});
            try out.print("src: can't find {s}\n", .{name});
            continue;
        };
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        var header: [4]u8 = undefined;
        const magic = header[0..try file.readPositionalAll(io, &header, 0)];
        var dest = path;
        if (@import("mach.zig").executable(magic)) {
            const data = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
            const loc = @import("mach.zig").source(a, data, names[@intFromBool(names[0].len == 0)..]) catch null;
            dest = if (loc) |pos| try std.fmt.allocPrintSentinel(a, "{s}:{d}", .{ pos.file_name, pos.line }, 0) else "(executable)";
        } else if (!std.mem.startsWith(u8, magic, "#!")) {
            var buf: Io.Writer.Allocating = .init(a);
            _ = try @import("file.zig").run(io, a, &.{path}, &buf.writer);
            const kind = std.mem.trimEnd(u8, buf.written(), "\n");
            const desc = kind[@min(path.len, kind.len)..];
            if (std.mem.find(u8, desc, "executable") == null and std.mem.find(u8, desc, "shared object") == null) {
                std.debug.print("src: can't find source for {s} - unrecognized type {s}\n", .{ path, kind });
                continue;
            }
            dest = "(executable)";
        }
        if (print) try out.print("{s}\n", .{dest}) else status = try @import("edit.zig").run(io, a, user, env, &.{dest}, out, false);
    }
    return status;
}
