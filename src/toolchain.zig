const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;
const List = std.ArrayList(Str);
const Args = []const [:0]const u8;
const os = @import("builtin").os.tag;
fn words(a: Alloc, list: *List, flags: Str) !void {
    var it = std.mem.tokenizeAny(u8, flags, " \t\n");
    while (it.next()) |word| try list.append(a, word);
}
fn execute(io: Io, env: *const Env, argv: []const Str) !u8 {
    var proc = try std.process.spawn(io, .{ .argv = argv, .environ_map = env });
    defer proc.kill(io);
    return switch (try proc.wait(io)) {
        .exited => |status| status,
        else => 1,
    };
}
const Config = struct {
    cc: Str,
    flags: Str,
    root: Str,
    fn load(a: Alloc, io: Io, env: *const Env) !Config {
        const base = env.get("PLAN9") orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
        var config = Config{ .root = base, .cc = env.get("CC9") orelse "", .flags = env.get("CC9FLAGS") orelse "" };
        const path = try std.fs.path.join(a, &.{ base, "config" });
        const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch "";
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const parts = std.mem.cutScalar(u8, line, '=') orelse continue;
            const value = std.mem.trim(u8, parts[1], " \t'\"\r");
            if (std.mem.eql(u8, parts[0], "CC9")) config.cc = value;
            if (std.mem.eql(u8, parts[0], "CC9FLAGS")) config.flags = value;
        }
        if (config.cc.len == 0) config.cc = switch (os) {
            .linux => "gcc",
            .windows => "zig cc",
            else => "clang",
        };
        return config;
    }
};
fn compile(a: Alloc, io: Io, env: *const Env, config: Config, args: Args) !u8 {
    var cmd: List = .empty;
    try words(a, &cmd, config.cc);
    try cmd.appendSlice(a, &.{ "-DPLAN9PORT", try std.fmt.allocPrint(a, "-I{s}/include", .{config.root}) });
    if (std.mem.eql(u8, config.cc, "tcc")) {
        try words(a, &cmd, "-c -g");
    } else {
        const gcc = std.mem.find(u8, config.cc, "gcc") != null or (os == .linux and std.mem.find(u8, config.cc, "clang") == null);
        try words(a, &cmd, "-O2 -c -Wall");
        if (gcc) try cmd.append(a, "-Wno-array-parameter");
        try words(a, &cmd, "-Wno-parentheses -Wno-missing-braces -Wno-switch -Wno-comment -Wno-sign-compare -Wno-unknown-pragmas");
        if (gcc) try words(a, &cmd, "-Wno-misleading-indentation -Wno-stringop-truncation -Wno-stringop-overflow -Wno-format-truncation -Wno-unused-but-set-variable -Wno-deprecated-declarations -fno-omit-frame-pointer -fsigned-char -fno-common -std=gnu11 -ggdb") else try words(a, &cmd, "-Wno-empty-body -Wno-unused-value -Wno-array-bounds -Wno-gnu-designator -Wno-array-bounds -Wno-unneeded-internal-declaration -Wno-deprecated-pragma -Wno-unused-but-set-variable -fsigned-char -fno-caret-diagnostics -fno-common -g");
        try words(a, &cmd, config.flags);
        if (os == .macos) try words(a, &cmd, "-g3 -m64");
    }
    for (args) |arg| try cmd.append(a, arg);
    return execute(io, env, cmd.items);
}
pub fn run(io: Io, gpa: Alloc, env: *const Env, cmd: @import("command.zig").Command, args: Args) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (cmd == .@"9ar") {
        var argv: List = .empty;
        if (os == .windows) try argv.append(a, "zig");
        try argv.append(a, "ar");
        for (args) |arg| try argv.append(a, arg);
        return execute(io, env, argv.items);
    }
    const cfg = try Config.load(a, io, env);
    if (cmd == .@"9l") return link(a, io, env, cfg, args);
    return compile(a, io, env, cfg, args);
}

// Read only named autolib markers from object symbol tables. Libraries
// precede their dependencies on a static linker's command line.
const Link = struct {
    a: Alloc,
    io: Io,
    paths: List = .empty,
    order: List = .empty,
    frameworks: List = .empty,
    visited: std.StringHashMapUnmanaged(void) = .empty,
    fn dep(l: *Link, name: Str) anyerror!void {
        if (l.visited.contains(name)) return;
        try l.visited.put(l.a, name, {});
        for (l.paths.items) |path| {
            const lib = try std.fmt.allocPrint(l.a, "{s}/lib{s}.a", .{ path, name });
            Io.Dir.cwd().access(l.io, lib, .{}) catch continue;
            try l.scan(lib, false);
        }
        if (std.mem.eql(u8, name, "memdraw") or std.mem.eql(u8, name, "memlayer") or std.mem.eql(u8, name, "frame")) try l.dep("draw");
        try l.order.append(l.a, name);
    }
    fn scan(l: *Link, file: Str, direct: bool) anyerror!void {
        const result = std.process.run(l.a, l.io, .{ .argv = &.{ "nm", file } }) catch |err| {
            if (err == error.FileNotFound and os == .windows) return;
            return err;
        };
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            const lib = std.mem.cutScalarLast(u8, line, ' ') orelse continue;
            const symbol = std.mem.trimStart(u8, lib[1], "_");
            const framework = std.mem.startsWith(u8, symbol, "p9l_autoframework_");
            const prefix: Str = if (framework) "p9l_autoframework_" else "p9l_autolib_";
            if (!std.mem.startsWith(u8, symbol, prefix)) continue;
            const name = std.mem.sliceTo(symbol[prefix.len..], ':');
            if (name.len == 0) continue;
            for (name) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-') break;
            } else {
                if (framework) {
                    for (l.frameworks.items) |prev| {
                        if (std.mem.eql(u8, prev, name)) break;
                    } else try l.frameworks.append(l.a, name);
                } else if (direct or (!std.mem.eql(u8, name, "thread") and !std.mem.eql(u8, name, "draw"))) try l.dep(name);
            }
        }
    }
};
fn link(a: Alloc, io: Io, env: *const Env, cfg: Config, argv: Args) !u8 {
    if (argv.len == 0) return 1;
    const auto = !std.mem.eql(u8, argv[0], "-l");
    const verbose = std.mem.eql(u8, argv[0], "-v");
    const args = if (!auto or verbose) argv[1..] else argv;
    var cmd: List = .empty;
    try words(a, &cmd, cfg.cc);
    try words(a, &cmd, cfg.flags);
    var l = Link{ .a = a, .io = io };
    const lib = try std.fs.path.join(a, &.{ cfg.root, "lib" });
    try l.paths.append(a, lib);
    try cmd.append(a, try std.fmt.allocPrint(a, "-L{s}", .{lib}));
    for (args) |arg| {
        try cmd.append(a, arg);
        if (std.mem.startsWith(u8, arg, "-L") and arg.len > 2) try l.paths.append(a, arg[2..]);
    }
    if (auto) {
        for (args) |arg| {
            if (std.mem.endsWith(u8, arg, ".o") or std.mem.endsWith(u8, arg, ".a")) try l.scan(arg, true);
        }
        var i = l.order.items.len;
        while (i > 0) {
            i -= 1;
            try cmd.append(a, try std.fmt.allocPrint(a, "-l{s}", .{l.order.items[i]}));
        }
        try cmd.append(a, "-l9");
        if (l.visited.contains("thread")) try words(a, &cmd, "-lthread -l9");
        if (l.visited.contains("sec")) try words(a, &cmd, "-lsec -l9");
    }
    try words(a, &cmd, switch (os) {
        .linux => "-lm -lutil -lresolv -lpthread",
        .macos => "-lresolv",
        .windows => "",
        else => "-lm -lutil",
    });
    for (l.frameworks.items) |name| try cmd.appendSlice(a, &.{ "-framework", name });
    if (verbose) {
        const line = try std.mem.join(a, " ", cmd.items);
        try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{line}));
    }
    return execute(io, env, cmd.items);
}
