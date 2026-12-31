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
fn contains(line: Str, pattern: Str) bool {
    return std.mem.find(u8, line, pattern) != null;
}
fn cleanCompiler(a: Alloc, line: Str) !?Str {
    for ([_]Str{
        "__p9l_autolib_",       ": error: for each function it appears", "is dangerous, better use", "is almost always misused",
        ": In function ",       ": At top level:",                       "In file included from",    "        from",
        "use of C99 long long", "ISO C forbids conversion",              "marked deprecated",        "is deprecated",
        "warn_unused_result",   "expanded from macro",
    }) |text| if (contains(line, text)) return null;
    if (contains(line, ": error: ") and contains(line, "Each undeclared identifier")) return null;
    if (contains(line, "support ") and contains(line, "long long")) return null;
    var trimmed = line;
    const suffix = "first use in this function";
    if (line.len >= suffix.len + 3 and std.mem.endsWith(u8, line[0 .. line.len - 1], suffix) and line[line.len - suffix.len - 3] == ' ') trimmed = line[0 .. line.len - suffix.len - 3];
    if (!contains(trimmed, "\", line ")) return trimmed;
    var out: std.ArrayList(u8) = .empty;
    var rest = trimmed;
    while (std.mem.findScalar(u8, rest, '"')) |i| {
        const tail = rest[i + 1 ..];
        const j = std.mem.findScalar(u8, tail, '"') orelse break;
        if (j != 0 and std.mem.startsWith(u8, tail[j..], "\", line ")) {
            const number = tail[j + 8 ..];
            const len = std.mem.findNone(u8, number, "0123456789") orelse number.len;
            if (len > 0) {
                try out.appendSlice(a, rest[0..i]);
                try out.appendSlice(a, tail[0..j]);
                try out.append(a, ':');
                try out.appendSlice(a, number[0..len]);
                rest = number[len..];
                continue;
            }
        }
        try out.appendSlice(a, rest[0 .. i + 1]);
        rest = tail;
    }
    try out.appendSlice(a, rest);
    return out.items;
}
fn cleanLinker(line: Str) ?Str {
    var rest = line;
    if (std.mem.cutLast(u8, line, ": In function `")) |parts| {
        if (std.mem.cutScalar(u8, parts[1], ':')) |tail| rest = std.mem.trimStart(u8, tail[1], " ");
    }
    if (rest.len == 0) return null;
    for ([_]Str{ "is often misused", "is almost always misused", "is dangerous, better use", "text-based stub", "ld: warning: ignoring duplicate libraries:" }) |text| if (contains(rest, text)) return null;
    return rest;
}
// Capture the same streams as the scripts without a shell pipeline.
// This keeps stdin available to a compiler reading source from "-".
fn driver(a: Alloc, io: Io, env: *const Env, argv: []const Str, linker: bool) !u8 {
    const cwd = Io.Dir.cwd();
    const tmp = env.get("TMPDIR") orelse env.get("TEMP") orelse if (os == .windows) "." else "/tmp";
    var random: [16]u8 = undefined;
    io.random(&random);
    const name = try std.fmt.allocPrint(a, "p9cc-{x}.out", .{random});
    const path = try std.fs.path.join(a, &.{ tmp, name });
    const file = try cwd.createFile(io, path, .{ .exclusive = true, .read = true, .permissions = if (os == .windows) .default_file else .fromMode(0o600) });
    defer cwd.deleteFile(io, path) catch {};
    defer file.close(io);
    var child = std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdout = if (linker) .{ .file = file } else .inherit, .stderr = .{ .file = file } }) catch |err| {
        if (err != error.FileNotFound) return err;
        std.debug.print("{s}: {s}: not found\n", .{ if (linker) @as(Str, "9l") else "9c", argv[0] });
        return 127;
    };
    defer child.kill(io);
    const status = try child.wait(io);
    const diagnostics = try a.alloc(u8, @intCast((try file.stat(io)).size));
    const n = try file.readPositionalAll(io, diagnostics, 0);
    var lines = std.mem.splitScalar(u8, diagnostics[0..n], '\n');
    var previous: ?Str = null;
    const dest = if (linker) Io.File.stdout() else Io.File.stderr();
    var buf: [4096]u8 = undefined;
    var writer = dest.writerStreaming(io, &buf);
    while (lines.next()) |line| {
        if (line.len == 0 and lines.index == null) break;
        const text = (if (linker) cleanLinker(line) else try cleanCompiler(a, line)) orelse continue;
        if (!linker and previous != null and std.mem.eql(u8, previous.?, text)) continue;
        try writer.interface.print("{s}\n", .{text});
        previous = text;
    }
    try writer.interface.flush();
    return switch (status) {
        .exited => |code| code,
        .signal => |sig| 128 +% @as(u8, @truncate(@backingInt(sig))),
        else => 1,
    };
}
const Host = enum {
    bsd,
    linux,
    darwin,
    hpux,
    osf,
    sun,
    aix,
    windows,
    unknown,
    fn parse(name: Str) Host {
        if (contains(name, "BSD") or contains(name, "DragonFly")) return .bsd;
        if (contains(name, "Linux")) return .linux;
        if (contains(name, "Darwin")) return .darwin;
        if (contains(name, "HP-UX")) return .hpux;
        if (contains(name, "OSF1")) return .osf;
        if (contains(name, "SunOS")) return .sun;
        if (contains(name, "AIX")) return .aix;
        if (contains(name, "Windows")) return .windows;
        return .unknown;
    }
};
fn hostName() Str {
    return switch (os) {
        .openbsd => "OpenBSD",
        .netbsd => "NetBSD",
        .freebsd => "FreeBSD",
        .dragonfly => "DragonFly",
        .windows => "Windows",
        .linux => "Linux",
        .macos => "Darwin",
        .illumos => "SunOS",
        else => @tagName(os),
    };
}
const Config = struct {
    host: Host = .unknown,
    system: Str,
    version: Str,
    x11: Str,
    nowsys: bool,
    cc: Str,
    flags: Str,
    root: Str,
    fn load(a: Alloc, io: Io, env: *const Env, linker: bool) !Config {
        const base = env.get("PLAN9") orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
        var config = Config{
            .system = env.get("SYSNAME") orelse hostName(),
            .version = env.get("SYSVERSION") orelse "",
            .x11 = env.get("X11") orelse "",
            .nowsys = std.mem.eql(u8, env.get("WSYSTYPE") orelse "", "nowsys"),
            .root = base,
            .cc = env.get("CC9") orelse "",
            .flags = env.get("CC9FLAGS") orelse "",
        };
        const path = try std.fs.path.join(a, &.{ base, "config" });
        const data = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1024 * 1024)) catch "";
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            const parts = std.mem.cutScalar(u8, line, '=') orelse continue;
            const value = std.mem.trim(u8, parts[1], " \t'\"\r");
            if (std.mem.eql(u8, parts[0], "SYSNAME")) config.system = value;
            if (std.mem.eql(u8, parts[0], "SYSVERSION")) config.version = value;
            if (std.mem.eql(u8, parts[0], "X11")) config.x11 = value;
            if (std.mem.eql(u8, parts[0], "WSYSTYPE")) config.nowsys = std.mem.eql(u8, value, "nowsys");
            if (std.mem.eql(u8, parts[0], "CC9")) config.cc = value;
            if (std.mem.eql(u8, parts[0], "CC9FLAGS")) config.flags = value;
        }
        if (config.system.len == 0) config.system = hostName();
        config.host = Host.parse(config.system);
        if (config.x11.len == 0) config.x11 = "/usr/X11R6";
        if (config.cc.len == 0) config.cc = switch (config.host) {
            .sun, .hpux, .osf => "cc",
            .aix => "xlc_r",
            .linux => "gcc",
            .windows => "zig cc",
            .unknown => "cc",
            .bsd => if (linker) "gcc" else "cc",
            .darwin => if (linker) "gcc" else "clang",
        };
        return config;
    }
};
fn compile(a: Alloc, io: Io, env: *const Env, config: Config, args: Args) !u8 {
    var cmd: List = .empty;
    try words(a, &cmd, config.cc);
    try cmd.appendSlice(a, &.{ "-DPLAN9PORT", try std.fmt.allocPrint(a, "-I{s}/include", .{config.root}) });
    const gcc = config.host == .linux or ((config.host == .bsd or config.host == .sun) and contains(config.cc, "gcc"));
    if (config.host == .linux and std.mem.eql(u8, config.cc, "tcc")) {
        try words(a, &cmd, "-c -g");
    } else if (config.host == .osf or config.host == .hpux) {
        try words(a, &cmd, "-g -O -c");
        if (config.host == .hpux) try cmd.append(a, "-Ae");
    } else if (config.host == .aix) {
        try words(a, &cmd, "-c -O2 -qmaxmem=-1 -qsuppress=1506-236 -qsuppress=1506-358 -qsuppress=1500-010 -qsuppress=1506-224 -qsuppress=1506-1300 -qsuppress=1506-342 -g -qdbxextra -qfullpath");
        try words(a, &cmd, config.flags);
        try words(a, &cmd, "-g -D__AIX__");
    } else if (config.host == .sun and std.mem.eql(u8, config.cc, "cc")) {
        try words(a, &cmd, "-mt -g -O -c -xCC -D__sun__");
    } else if (gcc or config.host == .windows or config.host == .darwin or (config.host == .bsd and contains(config.cc, "clang"))) {
        try words(a, &cmd, "-O2 -c -Wall");
        if (gcc) try cmd.append(a, "-Wno-array-parameter");
        try words(a, &cmd, "-Wno-parentheses -Wno-missing-braces -Wno-switch -Wno-comment -Wno-sign-compare -Wno-unknown-pragmas");
        if (gcc) try words(a, &cmd, "-Wno-misleading-indentation -Wno-stringop-truncation -Wno-stringop-overflow -Wno-format-truncation -Wno-unused-but-set-variable -Wno-deprecated-declarations -fno-omit-frame-pointer -fsigned-char -fno-common -std=gnu11 -ggdb") else try words(a, &cmd, "-Wno-empty-body -Wno-unused-value -Wno-array-bounds -Wno-gnu-designator -Wno-array-bounds -Wno-unneeded-internal-declaration -Wno-deprecated-pragma -Wno-unused-but-set-variable -fsigned-char -fno-caret-diagnostics -fno-common -g");
        try words(a, &cmd, config.flags);
        if (config.host == .darwin) try words(a, &cmd, "-g3 -m64");
        if (config.host == .sun) try words(a, &cmd, "-g -Wformat=0 -D__sun__");
    } else {
        std.debug.print("9c does not know how to compile on {s}-{s}\n", .{ config.system, config.cc });
        return 1;
    }
    if (config.host == .sun) {
        var flag: std.ArrayList(u8) = .empty;
        try flag.appendSlice(a, "-D__");
        for ([_]Str{ "-s", "-r" }) |opt| {
            const u = try std.process.run(a, io, .{ .argv = &.{ "uname", opt }, .environ_map = env });
            for (std.mem.trimEnd(u8, u.stdout, "\r\n")) |c| try flag.append(a, if (c == '.' or c == ' ') '_' else c);
        }
        try flag.appendSlice(a, "__");
        try cmd.append(a, flag.items);
    }
    for (args) |arg| try cmd.append(a, arg);
    return driver(a, io, env, cmd.items, false);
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
    const cfg = try Config.load(a, io, env, cmd == .@"9l");
    if (cmd == .@"9l") return link(a, io, env, cfg, args);
    return compile(a, io, env, cfg, args);
}

// Read only named markers from object symbol tables. No marker is ever
// interpreted as shell code.
const Link = struct {
    const Library = struct {
        deps: List = .empty,
        ready: bool = false,
    };
    a: Alloc,
    io: Io,
    host: Host,
    verbose: bool,
    paths: List = .empty,
    objects: List = .empty,
    frameworks: List = .empty,
    libs: std.StringArrayHashMapUnmanaged(Library) = .empty,

    fn print(l: *Link, comptime fmt: Str, args: anytype) !void {
        try Io.File.stdout().writeStreamingAll(l.io, try std.fmt.allocPrint(l.a, fmt, args));
    }
    fn report(l: *Link, key: Str, names: []const Str) !void {
        if (!l.verbose) return;
        try l.print("{s} {s}{s}\n", .{ key, if (names.len > 0) @as(Str, " ") else "", try std.mem.join(l.a, " ", names) });
    }
    fn sortNames(list: *List) void {
        std.mem.sort(Str, list.items, {}, struct {
            fn before(_: void, left: Str, right: Str) bool {
                return std.mem.lessThan(u8, left, right);
            }
        }.before);
        var n: usize = 0;
        for (list.items) |item| {
            if (n > 0 and eq(item, list.items[n - 1])) continue;
            list.items[n] = item;
            n += 1;
        }
        list.shrinkRetainingCapacity(n);
    }
    fn scan(l: *Link, file: Str, direct: bool, names: *List) !void {
        const args: []const Str = switch (if (direct) l.host else Host.unknown) {
            .aix => &.{ "nm", "-A", "-B", file },
            .osf => &.{ "nm", "-B", file },
            else => &.{ "nm", file },
        };
        const result = std.process.run(l.a, l.io, .{ .argv = args }) catch |err| {
            if (err == error.FileNotFound and os == .windows) return;
            return err;
        };
        var lines = std.mem.splitScalar(u8, result.stdout, '\n');
        while (lines.next()) |line| {
            const parts = std.mem.cutLast(u8, line, "__p9l_auto") orelse continue;
            const marker = parts[1];
            const framework = std.mem.startsWith(u8, marker, "framework_");
            const prefix: Str = if (framework) "framework_" else "lib_";
            if (!std.mem.startsWith(u8, marker, prefix)) continue;
            const name = std.mem.sliceTo(marker[prefix.len..], ':');
            if (name.len == 0) continue;
            for (name) |c| {
                if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-') break;
            } else if (framework) {
                if (direct) try l.frameworks.append(l.a, name);
            } else if (direct or (!eq(name, "thread") and !eq(name, "draw"))) try names.append(l.a, name);
        }
    }
    fn discover(l: *Link) !void {
        try l.report("ofiles", l.objects.items);
        if (l.verbose) try l.print("lpaths {s}\n", .{try std.mem.join(l.a, " ", l.paths.items)});
        var roots: List = .empty;
        for (l.objects.items) |file| try l.scan(file, true, &roots);
        sortNames(&roots);
        sortNames(&l.frameworks);
        try l.report("autolibs1", roots.items);
        for (roots.items) |root| try l.libs.put(l.a, root, .{});

        // The insertion order doubles as 9l's breadth-first work queue.
        var index: usize = 0;
        while (index < l.libs.count()) : (index += 1) {
            const name = l.libs.keys()[index];
            var deps: List = .empty;
            for (l.paths.items) |path| {
                const lib = try std.fmt.allocPrint(l.a, "{s}/lib{s}.a", .{ path, name });
                Io.Dir.cwd().access(l.io, lib, .{}) catch continue;
                var local: List = .empty;
                try l.scan(lib, false, &local);
                sortNames(&local);
                for (local.items) |dep| if (!eq(dep, name)) {
                    try deps.append(l.a, dep);
                };
            }
            if (eq(name, "memdraw") or eq(name, "memlayer") or eq(name, "frame")) try deps.append(l.a, "draw");
            if (l.verbose) try l.print("can{s}: true", .{name});
            for (deps.items) |dep| {
                if (!l.libs.contains(dep)) try l.libs.put(l.a, dep, .{});
                if (l.verbose) try l.print(" && have{s}", .{dep});
            }
            if (l.verbose) try l.print("\n", .{});
            // The script overrides canmemlayer after discovery.
            if (eq(name, "memlayer")) {
                deps.clearRetainingCapacity();
                try deps.append(l.a, "draw");
            }
            l.libs.values()[index].deps = deps;
        }
        try l.report("autolibs", l.libs.keys());
    }
    fn order(l: *Link, cmd: *List) !void {
        const first = cmd.items.len;
        while (cmd.items.len - first < l.libs.count()) {
            const before = cmd.items.len;
            for (l.libs.keys(), l.libs.values()) |name, *lib| {
                if (lib.ready) continue;
                for (lib.deps.items) |dep| {
                    if (!l.libs.get(dep).?.ready) break;
                } else {
                    try cmd.append(l.a, try std.fmt.allocPrint(l.a, "-l{s}", .{name}));
                    lib.ready = true;
                }
            }
            if (cmd.items.len == before) {
                var unresolved: List = .empty;
                for (l.libs.keys(), l.libs.values()) |name, lib| if (!lib.ready) {
                    try unresolved.append(l.a, name);
                };
                const last = unresolved.items[unresolved.items.len - 1];
                try l.print("dependency cycle:  {s}; breaking with {s}\n", .{ try std.mem.join(l.a, " ", unresolved.items), last });
                l.libs.getPtr(last).?.deps.clearRetainingCapacity();
            }
        }
        const flags = cmd.items[first..];
        std.mem.reverse(Str, flags);
        if (l.verbose) try l.print("liborder {s}{s}\n", .{ try std.mem.join(l.a, " ", flags), if (flags.len > 0) @as(Str, " ") else "" });
    }
    fn extras(l: *Link, cfg: Config, cmd: *List) !void {
        try cmd.append(l.a, "-l9");
        if (l.libs.contains("thread")) try words(l.a, cmd, "-lthread -l9");
        if (l.libs.contains("sec")) try words(l.a, cmd, "-lsec -l9");
        if (l.libs.contains("ndb")) for ([_]Str{ "/usr/lib/libresolv.a", "/usr/lib/libresolv.dylib" }) |file| {
            const stat = Io.Dir.cwd().statFile(l.io, file, .{}) catch continue;
            if (stat.kind == .file) {
                try cmd.append(l.a, "-lresolv");
                break;
            }
        };
        if (l.libs.contains("X11") and !cfg.nowsys) {
            const machine = std.process.run(l.a, l.io, .{ .argv = &.{ "uname", "-m" } }) catch null;
            for ([_]Str{ "lib64", "lib" }, 0..) |sub, i| {
                if (i == 0 and (machine == null or !eq(std.mem.trimEnd(u8, machine.?.stdout, "\r\n"), "x86_64"))) continue;
                const path = try std.fs.path.join(l.a, &.{ cfg.x11, sub });
                const stat = Io.Dir.cwd().statFile(l.io, path, .{}) catch continue;
                if (stat.kind == .directory) try cmd.append(l.a, try std.mem.concat(l.a, u8, &.{ "-L", path }));
            }
            try cmd.append(l.a, "-lX11");
        }
        try l.report("autoframeworks", l.frameworks.items);
        std.mem.reverse(Str, l.frameworks.items);
    }
};
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn link(a: Alloc, io: Io, env: *const Env, cfg: Config, argv: Args) !u8 {
    if (argv.len == 0 or argv[0].len == 0) return 1;
    const auto = !std.mem.eql(u8, argv[0], "-l");
    const verbose = std.mem.eql(u8, argv[0], "-v");
    const args = if (!auto or verbose) argv[1..] else argv;
    var cmd: List = .empty;
    try words(a, &cmd, cfg.cc);
    switch (cfg.host) {
        .darwin => try cmd.append(a, "-m64"),
        .sun => try cmd.append(a, "-g"),
        .hpux, .unknown => {
            std.debug.print("do not know how to link on {s}\n", .{cfg.system});
            return 1;
        },
        else => {},
    }
    try words(a, &cmd, cfg.flags);
    if (cfg.host == .sun) {
        if (std.mem.eql(u8, cfg.version, "5.8")) try cmd.append(a, "-i");
        if (std.mem.eql(u8, cfg.version, "5.6") or std.mem.eql(u8, cfg.version, "5.7")) std.debug.print("do not know how to link right thread library on {s}\n", .{cfg.system});
    }
    var l = Link{ .a = a, .io = io, .verbose = verbose, .host = cfg.host };
    const lib = try std.fs.path.join(a, &.{ cfg.root, "lib" });
    try l.paths.append(a, lib);
    try cmd.append(a, try std.fmt.allocPrint(a, "-L{s}", .{lib}));
    for (args) |arg| {
        try cmd.append(a, arg);
        if (std.mem.startsWith(u8, arg, "-L") and arg.len > 2) try l.paths.append(a, arg[2..]);
    }
    if (auto) {
        for (args) |arg| {
            if (std.mem.endsWith(u8, arg, ".o") or std.mem.endsWith(u8, arg, ".a")) try l.objects.append(a, arg);
        }
        try l.discover();
        try l.order(&cmd);
        try l.extras(cfg, &cmd);
    }
    try words(a, &cmd, switch (cfg.host) {
        .linux => "-lm -lutil -lresolv -lpthread",
        .darwin => "-lresolv",
        .windows => "",
        .aix => "-lm",
        .sun => "-lm -lrt -lpthread -lsocket -lnsl",
        else => "-lm -lutil",
    });
    // In the scripts the first positional argument shares a shell word
    // with the library list. Only subsequent -L flags become runtime paths.
    const path_args = if (cfg.host == .sun) argv else args;
    if (path_args.len > 1) {
        const prefix: Str = switch (cfg.host) {
            .sun => "-R",
            .bsd, .osf, .linux => "-Wl,-rpath,",
            else => "",
        };
        if (prefix.len != 0) for (path_args[1..]) |arg| {
            if (std.mem.startsWith(u8, arg, "-L")) try cmd.append(a, try std.mem.concat(a, u8, &.{ prefix, arg[2..] }));
        };
    }
    if (cfg.host == .sun and std.mem.eql(u8, cfg.version, "5.8")) try words(a, &cmd, "/usr/lib/lwp/libthread.so -R/usr/lib/lwp:/usr/lib");
    for (l.frameworks.items) |name| try cmd.appendSlice(a, &.{ "-framework", name });
    if (verbose) {
        const line = try std.mem.join(a, " ", cmd.items);
        try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(a, "{s}\n", .{line}));
    }
    return driver(a, io, env, cmd.items, true);
}
