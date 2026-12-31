// Native forms of the printfont, hardcopy and psencoding rc programs.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Args = []const [:0]const u8;
const Alloc = std.mem.Allocator;
fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn less(_: void, a: Str, b: Str) bool {
    return std.mem.lessThan(u8, a, b);
}
fn encoding(io: Io, a: Alloc, dir: Io.Dir, args: Args, out: *Io.Writer) !u8 {
    if (args.len != 0) {
        const name = args[0];
        if (eq(name, "Default")) return 0;
        if (eq(name, "Standard")) {
            dir.deleteFile(io, "Default.enc") catch |err| if (err != error.FileNotFound) return err;
            return 0;
        }
        if (std.mem.findAny(u8, name, "/\\:") != null) return error.InvalidEncoding;
        const data = dir.readFileAlloc(io, try a.print("{s}.enc", .{name}), a, .unlimited) catch {
            std.debug.print("unrecognized encoding name {s}\n", .{name});
            return 1;
        };
        var file = try dir.createFileAtomic(io, "Default.enc", .{ .replace = true });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, data);
        try file.replace(io);
        return 0;
    }
    const default = dir.readFileAlloc(io, "Default.enc", a, .unlimited) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var current: Str = "Standard";
    var names: std.ArrayList(Str) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!eq(entry.name, "Default.enc") and std.mem.endsWith(u8, entry.name, ".enc") and entry.kind == .file)
            try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort(Str, names.items, {}, less);
    for (names.items) |name| {
        if (default) |data| if (eq(data, try dir.readFileAlloc(io, name, a, .unlimited))) {
            current = name;
        };
        try out.print("{s}\n", .{name});
    }
    try out.print("Standard\nDefault={s}\n", .{current});
    return 0;
}
fn cat(io: Io, name: Str, out: *Io.Writer) !void {
    const stdin = eq(name, "-");
    const file = if (stdin) Io.File.stdin() else try Io.Dir.cwd().openFile(io, name, .{});
    defer if (!stdin) file.close(io);
    var buf: [8192]u8 = undefined;
    var r = file.readerStreaming(io, &buf);
    _ = try r.interface.streamRemaining(out);
}
pub const Mode = enum { printfont, hardcopy, psencoding };
pub fn run(io: Io, gpa: Alloc, root: ?Str, mode: Mode, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ root orelse ".", "postscript", "prologues" });
    if (mode == .psencoding) {
        const dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
        defer dir.close(io);
        return encoding(io, a, dir, args, out);
    }
    const hard = mode == .hardcopy;
    var prologue: Str = try std.fs.path.join(a, &.{ path, if (hard) "hardcopy.ps" else "printfont.ps" });
    var enc: Str = "Default";
    var landscape = false;
    var copies: std.ArrayList(Str) = .empty;
    var options = Io.Writer.Allocating.init(a);
    const w = &options.writer;
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const arg = args[i];
        i += 1;
        if (eq(arg, "--")) break;
        const flag = arg[1];
        if (!hard and (flag == 'q' or flag == 'v')) {
            const status: Str = if (flag == 'q') "false" else "true";
            try w.print(" /longnames {s} def /charwidth {s} def", .{ status, status });
            continue;
        }
        if (std.mem.findScalar(u8, if (hard) "cfpmsxyL" else "abcfgpmwxyzCEL", flag) == null) return error.Usage;
        const value: Str = if (arg.len > 2) arg[2..] else blk: {
            if (i == args.len) return error.Usage;
            i += 1;
            break :blk args[i - 1];
        };
        switch (flag) {
            'L' => prologue = value,
            'E' => enc = value,
            'C' => try copies.append(a, value),
            'p' => landscape = value.len != 0 and value[0] == 'l',
            'c' => try w.print(" /#copies {s} store", .{value}),
            'f' => try w.print(" /{s} /{s} def", .{ if (hard) "font" else "labelfont", value }),
            else => {
                const key: Str = switch (flag) {
                    'a' => "axescount",
                    'b' => "radix",
                    'g' => "graynotdef",
                    'm' => "magnification",
                    's' => "pointsize",
                    'w' => "linewidth",
                    'x' => "xoffset",
                    'y' => "yoffset",
                    'z' => "zerocell",
                    else => return error.Usage,
                };
                try w.print(" /{s} {s} def", .{ key, value });
            },
        }
    }
    try out.writeAll("%!PS\n");
    try cat(io, prologue, out);
    try out.writeAll("%%EndProlog\n%%BeginSetup\n");
    for (copies.items) |file| try cat(io, file, out);
    try out.print("{s} /landscape {} def\n", .{ options.written(), landscape });
    if (hard) {
        try out.writeAll("HardcopySetup\n%%EndSetup\n");
        if (i == args.len) try cat(io, "-", out);
        for (args[i..]) |file| try cat(io, file, out);
        try out.writeAll("%%Trailer\n(%stdout)(w) file -1 write\n");
    } else {
        if (enc.len != 0) {
            if (std.fs.path.isAbsolute(enc)) try cat(io, enc, out) else {
                const filename = try std.fs.path.join(a, &.{ path, try a.print("{s}.enc", .{enc}) });
                cat(io, filename, out) catch |err| if (err != error.FileNotFound) return err;
            }
        }
        try out.writeAll("setup\n%%EndSetup\n");
        for (args[i..]) |name| {
            if (eq(name, "all")) try out.writeAll("AllFonts\n") else if (name.len != 0) try out.print("{s}{s} PrintFont\n", .{ if (name[0] == '/') "" else "/", name });
        }
        try out.writeAll("%%Trailer\n");
    }
    return 0;
}
test "change default encoding atomically in an isolated directory" {
    const t = std.testing;
    var tmp = t.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Latin1.enc", .data = "sample" });
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var output = Io.Writer.Allocating.init(arena.allocator());
    try t.expectEqual(@as(u8, 0), try encoding(t.io, arena.allocator(), tmp.dir, &.{"Latin1"}, &output.writer));
    try t.expectEqual(@as(u8, 0), try encoding(t.io, arena.allocator(), tmp.dir, &.{}, &output.writer));
    try t.expectEqualStrings("Latin1.enc\nStandard\nDefault=Latin1.enc\n", output.written());
    try t.expectEqual(@as(u8, 0), try encoding(t.io, arena.allocator(), tmp.dir, &.{"Standard"}, &output.writer));
    try t.expectError(error.FileNotFound, tmp.dir.statFile(t.io, "Default.enc", .{}));
}
