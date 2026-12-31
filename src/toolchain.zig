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
    return compile(a, io, env, cfg, args);
}
