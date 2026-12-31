const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const site = "https://9fans.github.io/plan9port/unix";
fn omitted(name: Str, section: u8, legacy: bool) bool {
    const extra = "grep(1) lseek(2) tcs(1) sed(1) rc(1) strcat(3) yacc(1)";
    const all = @embedFile("manomit.txt");
    var list = std.mem.tokenizeAny(u8, if (legacy) all ++ extra else all, " \n");
    while (list.next()) |key| {
        if (key.len == name.len + 3 and key[key.len - 2] == section and std.mem.startsWith(u8, key, name)) return true;
    }
    return false;
}
fn rewrite(data: Str, legacy: bool, out: *Io.Writer) !void {
    var s = data;
    const opening = "<a href=\"../man";
    while (s.len > 0) {
        if (std.mem.startsWith(u8, s, opening) and s.len > opening.len + 2) {
            const rest = s[opening.len..];
            if (rest[1] == '/') if (std.mem.find(u8, rest, ".html\">")) |k| {
                if (k >= 2 and omitted(rest[2..k], rest[0], legacy)) {
                    const body = rest[k + 7 ..];
                    if (std.mem.find(u8, body, "</a>")) |end| {
                        try out.writeAll(body[0..end]);
                        s = body[end + 4 ..];
                        continue;
                    }
                }
            };
        }
        if (legacy and s.len > 8 and std.mem.startsWith(u8, s, "../man") and s[7] == '/') {
            if (std.mem.findScalar(u8, s[8..], '.')) |end| {
                if (std.mem.startsWith(u8, s[8 + end ..], ".html")) {
                    try out.print("{s}{c}.html", .{ s[8 .. 8 + end], s[6] });
                    s = s[13 + end ..];
                    continue;
                }
            }
        }
        if (legacy and std.mem.startsWith(u8, s, site)) {
            try out.writeAll("<a href=\"" ++ site ++ "\">" ++ site ++ "</a>");
            s = s[site.len..];
            continue;
        }
        try out.writeByte(s[0]);
        s = s[1..];
    }
}
pub fn fix(io: Io, a: Alloc, args: Args, legacy: bool) !u8 {
    for (args) |path| {
        const raw = try Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        defer a.free(raw);
        var buf = Io.Writer.Allocating.init(a);
        defer buf.deinit();
        try rewrite(raw, legacy, &buf.writer);
        if (!std.mem.eql(u8, raw, buf.written())) try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.written() });
    }
    return 0;
}
pub fn links(io: Io, a: Alloc, args: Args, root: Str, out: *Io.Writer) !u8 {
    if (root.len == 0) return error.MissingPlan9;
    var text = Io.Writer.Allocating.init(a);
    defer text.deinit();
    for (0..@max(args.len, 1)) |i| {
        const stdin = args.len == 0 or std.mem.eql(u8, args[i], "-");
        const f = if (stdin) Io.File.stdin() else try Io.Dir.cwd().openFile(io, args[i], .{});
        defer if (!stdin) f.close(io);
        var buf: [8192]u8 = undefined;
        var input = f.readerStreaming(io, &buf);
        _ = try input.interface.streamRemaining(&text.writer);
    }
    const prefix = try std.mem.concat(a, u8, &.{ root, "/" });
    defer a.free(prefix);
    const minus = "&#8722;";
    var s = text.written();
    while (std.mem.find(u8, s, prefix)) |pos| {
        try out.writeAll(s[0..pos]);
        s = s[pos..];
        var n = prefix.len;
        var end: usize = 0;
        while (n < s.len) {
            if (std.ascii.isAlphanumeric(s[n]) or s[n] == '_' or s[n] == '/') {
                n += 1;
                end = n;
            } else if (s[n] == '.') n += 1 else if (std.mem.startsWith(u8, s[n..], minus)) n += minus.len else break;
        }
        if (end == 0) {
            try out.print("XXX{s}", .{prefix});
            s = s[prefix.len..];
            continue;
        }
        const path = try std.mem.replaceOwned(u8, a, s[0..end], minus, "-");
        defer a.free(path);
        var url: Str = path;
        while (true) {
            Io.Dir.cwd().access(io, url, .{}) catch {
                const slash = std.mem.lastIndexOfScalar(u8, url, '/') orelse break;
                if (slash + 1 == url.len) break;
                url = url[0 .. slash + 1];
                continue;
            };
            break;
        }
        const label = try std.mem.replaceOwned(u8, a, url, "-", minus);
        defer a.free(label);
        const tail = try std.mem.replaceOwned(u8, a, path[url.len..], "-", minus);
        defer a.free(tail);
        try out.print("<a href=\"{s}\">{s}</a>{s}", .{ url, label, tail });
        s = s[end..];
    }
    try out.writeAll(s);
    return 0;
}
