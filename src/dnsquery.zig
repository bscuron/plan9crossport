// Interactive client for the namespace's 9P dns file.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const client = @import("client.zig");
const bio = @import("bio.zig");
const utf = @import("utf.zig");

fn usage() u8 {
    std.debug.print("usage: dnsquery [-x service]\n", .{});
    return 1;
}

fn request(buf: *[bio.buffer_size + 20]u8, line: Str) !Str {
    var out = Io.Writer.fixed(buf);
    // strncpy pads the line after its first NUL. strcat uses the
    // visible name, while fswrite still counts the entire input line.
    const visible = std.mem.sliceTo(line, 0);
    try out.writeAll(visible);
    if (std.mem.indexOfScalar(u8, visible, ' ') == null) {
        const numeric = std.mem.eql(u8, @import("ndb.zig").ipattr(visible), "ip");
        try out.writeAll(if (numeric) " ptr" else " ip");
    }
    try out.splatByteAll(0, line.len - visible.len);
    const q = out.buffered();
    if (q.len <= 4 or !std.mem.endsWith(u8, q, "ptr") or
        std.mem.indexOf(u8, q, "IN-ADDR") != null or
        std.mem.indexOf(u8, q, "in-addr") != null) return q;

    // dnsquery reverses the dot-separated labels before the first space,
    // including for IPv6, and replaces the rest of the query.
    out.end = 0;
    const host = line[0 .. std.mem.indexOfScalar(u8, line, ' ') orelse line.len];
    var labels = std.mem.splitBackwardsScalar(u8, host, '.');
    while (labels.next()) |label| {
        try out.writeAll(label);
        try out.writeByte('.');
    }
    try out.writeAll("in-addr.arpa ptr");
    return out.buffered();
}

fn interact(io: Io, c: *client.Client, out: *Io.Writer) !void {
    var file = c.file();
    var input: bio.Input = undefined;
    input.init(io, Io.File.stdin());
    defer input.term();
    var buf: [bio.buffer_size + 20]u8 = undefined;
    while (true) {
        try out.writeAll("> ");
        try out.flush();
        const line = try input.bio.rdline('\n') orelse break;
        if (line.len <= 2) continue;
        const query = try request(&buf, line[0 .. line.len - 1]);
        _ = file.pwrite(query, 0) catch |err| {
            try out.writeByte('!');
            try utf.writeFmtString(out, if (err == error.Remote) c.remote_error else @errorName(err));
            try out.writeByte('\n');
            continue;
        };
        _ = try file.seek(0, .start);
        while (true) {
            const n = file.read(buf[0..1024]) catch break;
            if (n == 0) break;
            try utf.writeFmtString(out, buf[0..n]);
            try out.writeByte('\n');
            // The next read may block while the service resolves more names.
            try out.flush();
        }
    }
}

fn openDns(c: *client.Client, user: Str) !void {
    try c.mount(user, "");
    // nsopen unmounts the namespace root as soon as fsopen returns.
    // The walked file remains available for the interactive session.
    const root = client.File{ .client = c, .fid = c.root_fid };
    defer root.close();
    try c.walk("dns");
    errdefer c.file().close();
    try c.open(2);
}

pub fn run(io: Io, a: std.mem.Allocator, user: Str, namespace: ?Str, display: ?Str, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var args = argv;
    var service: Str = "dns";
    while (args.len != 0) {
        const opt = args[0];
        args = args[1..];
        if (std.mem.eql(u8, opt, "--") and args.len == 0) break;
        if (!std.mem.startsWith(u8, opt, "-x")) return usage();
        if (opt.len > 2) {
            service = opt[2..];
        } else {
            if (args.len == 0) return usage();
            service = args[0];
            args = args[1..];
        }
    }
    const ns = @import("namespace.zig").getns(io, a, user, namespace, display) catch {
        std.debug.print("dnsquery: open {s}!dns: no name space\n", .{service});
        return 1;
    };
    defer a.free(ns);
    const addr = try std.fmt.allocPrint(a, "unix!{s}/{s}", .{ ns, service });
    defer a.free(addr);
    const stream = client.dial(io, addr) catch |err| {
        std.debug.print("dnsquery: open {s}!dns: dial {s}: connect {s}: {s}\n", .{ service, addr, addr[5..], @import("metadata.zig").errorText(err) });
        return 1;
    };
    defer stream.close(io);
    var rb: [8192]u8 = undefined;
    var wb: [8192]u8 = undefined;
    var reader = stream.reader(io, &rb);
    var writer = stream.writer(io, &wb);
    var c = client.Client{ .reader = &reader.interface, .writer = &writer.interface, .quiet = true, .root_fid = 0, .fid = 1 };
    openDns(&c, user) catch |err| {
        const reason = switch (err) {
            error.Remote => c.remote_error,
            error.PartialWalk => "file 'dns' not found",
            else => @errorName(err),
        };
        // mount updates the initial frame limit after Rversion.
        const prefix: Str = if (err == error.Remote and c.limit == c.frame.len) "fsversion: fsrpc: " else "";
        std.debug.print("dnsquery: open {s}!dns: {s}{s}\n", .{ service, prefix, reason });
        return 1;
    };
    try interact(io, &c, out);
    return 0;
}

test "default queries and explicit reverse lookups" {
    var buf: [bio.buffer_size + 20]u8 = undefined;
    const expect = std.testing.expectEqualStrings;
    try expect("a.test ip", try request(&buf, "a.test"));
    try expect("3.2.0.192.in-addr.arpa ptr", try request(&buf, "192.0.2.3"));
    try expect("2001:db8::1.in-addr.arpa ptr", try request(&buf, "2001:db8::1"));
    try expect("test.a.in-addr.arpa ptr", try request(&buf, "a.test ptr"));
    try expect("2.0.192.IN-ADDR.ARPA ptr", try request(&buf, "2.0.192.IN-ADDR.ARPA ptr"));
}
