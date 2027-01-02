const std = @import("std");
const Io = std.Io;
const httpd = @import("httpd.zig");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Uri = std.Uri;
const Args = []const [:0]const u8;

const Options = struct {
    post: ?Str = null,
    file: ?Str = null,
    proxy: ?Uri = null,
    debug: bool = false,
    verbose: bool = false,
    headers: bool = false,
};

fn valid(uri: Uri) !void {
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return error.UnsupportedScheme;
    if (uri.user != null or uri.password != null) return error.UnsupportedCredentials;
    if (uri.host == null or uri.host.?.isEmpty()) return error.MissingHost;
}

fn connect(io: Io, uri: Uri) !Io.net.Stream {
    var buf: [256]u8 = undefined;
    const host = try uri.host.?.toRaw(&buf);
    const port = uri.port orelse 80;
    const addr = Io.net.IpAddress.parse(std.mem.trim(u8, host, "[]"), port) catch {
        const dns = try Io.net.HostName.init(host);
        return dns.connect(io, port, .{ .mode = .stream });
    };
    return addr.connect(io, .{ .mode = .stream });
}

fn request(w: *Io.Writer, opt: Options, uri: Uri, stat: ?Io.File.Stat) !void {
    try w.writeAll(if (opt.post == null) "GET " else "POST ");
    try uri.writeToStream(w, .{ .scheme = opt.proxy != null, .authority = opt.proxy != null, .port = true, .path = true, .query = true });
    try w.writeAll(" HTTP/1.0\r\nHost: ");
    try uri.writeToStream(w, .{ .authority = true, .port = true });
    try w.writeAll("\r\nUser-agent: Plan9/hget\r\n");
    if (opt.post) |body| {
        try w.print("Content-type: application/x-www-form-urlencoded\r\nContent-length: {d}\r\n", .{body.len});
    } else {
        try w.writeAll("Cache-Control: no-cache\r\nPragma: no-cache\r\n");
        if (stat) |s| if (s.size != 0) {
            try w.print("Range: bytes={d}-\r\nIf-Range: ", .{s.size});
            try httpd.hdatefmt(w, std.math.cast(u32, s.mtime.toSeconds()) orelse return error.InvalidTimestamp);
            try w.writeAll("\r\n");
        };
    }
    try w.writeAll("\r\n");
    if (opt.post) |body| try w.writeAll(body);
    try w.flush();
}

fn suffixLength(value: Str, start: u64) !u64 {
    if (!std.mem.startsWith(u8, value, "bytes ")) return error.InvalidRange;
    var fields = std.mem.tokenizeAny(u8, value[6..], "-/");
    const first = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidRange, 10);
    const last = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidRange, 10);
    const size = try std.fmt.parseInt(u64, fields.next() orelse return error.InvalidRange, 10);
    if (fields.next() != null or first != start or first > last or size == 0 or last != size - 1) return error.InvalidRange;
    return size - first;
}

fn copy(io: Io, r: *Io.Reader, w: *Io.Writer, start: u64, len: ?u64, verbose: bool) !void {
    var bytes: u64 = 0;
    var time = Io.Clock.awake.now(io).toSeconds();
    const total: i128 = if (len) |n| @as(i128, start) + n else -1;
    while (true) {
        const n = r.stream(w, .limited(65536)) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        bytes += n;
        if (verbose) {
            const now = Io.Clock.awake.now(io).toSeconds();
            if (now != time) std.debug.print("{d} {d}\n", .{ start + bytes, total });
            time = now;
        }
    }
    if (len != null and bytes != len.?) return error.TruncatedResponse;
    if (verbose) std.debug.print("{d} {d}\n", .{ start + bytes, total });
    try w.flush();
}

const Action = enum { full, partial, redirect, unchanged, unsatisfiable };

// Reject HTTP errors before displaying headers with -h.
fn checkStatus(name: Str, code: u16) !Action {
    const message: Str = switch (code) {
        200, 201, 202 => return .full,
        206 => return .partial,
        301, 302, 303, 307, 308 => return .redirect,
        304 => return .unchanged,
        416 => return .unsatisfiable,
        204 => "No Content",
        400 => "Bad Request",
        401, 402 => "Unauthorized",
        403 => "Forbidden by server",
        404 => "Not found on server",
        407 => "Proxy authentication required",
        500 => "Server choked",
        501 => "Server can't do it!",
        502 => "Bad gateway",
        503 => "Service unavailable",
        else => {
            std.debug.print("{s}: Unknown response code {d}\n", .{ name, code });
            return error.HttpStatus;
        },
    };
    std.debug.print("{s}: {s}\n", .{ name, message });
    return error.HttpStatus;
}

fn fetch(io: Io, a: Alloc, name: Str, out: *Io.Writer, url: Str, opts: Options) !void {
    var opt = opts;
    if (std.mem.findAny(u8, url, "\r\n ") != null) return error.InvalidUrl;
    var uri = try Uri.parse(url);
    const cwd = Io.Dir.cwd();
    const stat = if (opt.file) |path| cwd.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    } else null;
    if (stat) |s| if (s.kind != .file) return error.NotRegularFile;
    if (opt.proxy) |proxy| try valid(proxy);
    for (0..32) |_| {
        try valid(uri);
        const stream = try connect(io, opt.proxy orelse uri);
        defer stream.close(io);
        var reqbuf: [4096]u8 = undefined;
        var writer = stream.writer(io, &reqbuf);
        if (opt.debug) std.debug.print("hget -> {s} {f}\n", .{ if (opt.post == null) "GET" else "POST", uri });
        try request(&writer.interface, opt, uri, stat);
        var headbuf: [32768]u8 = undefined;
        var input = stream.reader(io, &headbuf);
        var http: std.http.Reader = .{ .in = &input.interface, .interface = undefined, .state = .ready, .side = .response, .max_head_len = headbuf.len };
        const raw = try http.receiveHead();
        const head = try std.http.Client.Response.Head.parse(raw);
        if (opt.debug) std.debug.print("hget <- {s}", .{raw});
        const action = try checkStatus(name, @backingInt(head.status));
        var location: ?Str = null;
        var lines = std.mem.splitSequence(u8, raw, "\r\n");
        _ = lines.next();
        var stamp: ?u32 = null;
        var range: ?Str = null;
        while (lines.next()) |line| {
            if (opt.headers) try out.print("{s}\n", .{line});
            if (line.len == 0) break;
            const i = std.mem.findScalar(u8, line, ':') orelse continue;
            const value = std.mem.trim(u8, line[i + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(line[0..i], "Location")) location = value;
            if (std.ascii.eqlIgnoreCase(line[0..i], "URI") and value.len > 0 and value[0] == '<')
                location = std.mem.sliceTo(value[1..], '>');
            if (std.ascii.eqlIgnoreCase(line[0..i], "Last-Modified")) stamp = httpd.date(value) catch null;
            if (std.ascii.eqlIgnoreCase(line[0..i], "Content-Range")) range = value;
        }
        var start: u64 = 0;
        var length = head.content_length;
        switch (action) {
            .redirect => {
                const loc = location orelse {
                    std.debug.print("{s}: redirect: no URL\n", .{name});
                    return error.HttpStatus;
                };
                if (std.mem.findAny(u8, loc, "\r\n ") != null) return error.InvalidLocation;
                var aux = try a.alloc(u8, 2 * headbuf.len);
                @memcpy(aux[0..loc.len], loc);
                uri = try uri.resolveInPlace(loc.len, &aux);
                if (head.status != .temporary_redirect and head.status != .permanent_redirect) opt.post = null;
                continue;
            },
            .unchanged => return,
            .unsatisfiable => if (stat) |s| {
                if (range) |v| if (std.mem.startsWith(u8, v, "bytes */") and try std.fmt.parseInt(u64, v[8..], 10) == s.size) return;
                return error.InvalidRange;
            } else return error.InvalidRange,
            .full => {},
            .partial => {
                if (stat == null or opt.post != null) return error.UnexpectedRange;
                start = stat.?.size;
                const need = try suffixLength(range orelse return error.InvalidRange, start);
                if (length != null and length.? != need) return error.InvalidRange;
                length = need;
            },
        }
        var bodybuf: [8192]u8 = undefined;
        const body = http.bodyReader(&bodybuf, head.transfer_encoding, head.content_length);
        const path = opt.file orelse return copy(io, body, out, start, length, opt.verbose);
        var tmp = try cwd.createFileAtomic(io, path, .{ .replace = true, .permissions = if (stat) |s| s.permissions else .default_file });
        defer tmp.deinit(io);
        var filebuf: [16384]u8 = undefined;
        var fw = tmp.file.writer(io, &filebuf);
        if (start != 0) {
            const old = try cwd.openFile(io, path, .{});
            defer old.close(io);
            var oldbuf: [8192]u8 = undefined;
            var reader = old.reader(io, &oldbuf);
            try reader.interface.streamExact64(&fw.interface, start);
        }
        try copy(io, body, &fw.interface, start, length, opt.verbose);
        if (stamp) |s| try tmp.file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, s) * std.time.ns_per_s) } });
        try tmp.replace(io);
        return;
    }
    return error.TooManyRedirects;
}

fn usage(name: Str) u8 {
    std.debug.print("usage: {s} [-hv] [-o outfile] [-p body] [-x netmtpt] url\n", .{name});
    return 1;
}

pub fn run(io: Io, alloc: Alloc, env: *const std.process.Environ.Map, name: Str, argv: Args, out: *Io.Writer) !u8 {
    // Redirect URIs may borrow earlier URLs, and repeated -p options
    // concatenate into the request body. Keep both alive through fetch.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var opt: Options = .{};
    var args = argv;
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        const arg = args[0];
        args = args[1..];
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |c, i| switch (c) {
            'h' => opt.headers = true,
            'd' => opt.debug = true,
            'v' => opt.verbose = true,
            'o', 'p', 'x' => {
                const value = if (i < arg.len) arg[i..] else blk: {
                    if (args.len == 0) return usage(name);
                    const v = args[0];
                    args = args[1..];
                    break :blk v;
                };
                switch (c) {
                    'o' => opt.file = value,
                    'p' => opt.post = if (opt.post) |p| try std.fmt.allocPrint(a, "{s}&{s}", .{ p, value }) else value,
                    else => if (!std.mem.eql(u8, value, "/net")) return usage(name),
                }
                break;
            },
            else => return usage(name),
        };
    }
    if (args.len != 1) return usage(name);
    if (env.get("httpproxy")) |v| if (v.len > 0) {
        opt.proxy = Uri.parse(v) catch return usage(name);
    };
    fetch(io, a, name, out, args[0], opt) catch |err| {
        if (err != error.HttpStatus) std.debug.print("{s}: {s}\n", .{ name, @errorName(err) });
        return 1;
    };
    return 0;
}
