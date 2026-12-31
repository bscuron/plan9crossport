// Named Plan 9 services share the namespace resolution used by the 9p client.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;

pub const Service = struct {
    listener: Io.net.Server,
    path: Str,
    allocator: Allocator,
    inode: Io.File.INode,

    pub fn deinit(s: *Service, io: Io) void {
        s.listener.deinit(io);
        defer s.allocator.free(s.path);
        const cwd = Io.Dir.cwd();
        const info = cwd.statFile(io, s.path, .{ .follow_symlinks = false }) catch return;
        if (info.inode == s.inode) cwd.deleteFile(io, s.path) catch {};
    }

    /// Each session owns its stream for the duration of the callback. The
    /// context is shared and must be safe for concurrent client requests.
    pub fn run(s: *Service, io: Io, context: anytype, comptime session: anytype) !void {
        const Worker = struct {
            fn serveClient(stream: Io.net.Stream, task_io: Io, ctx: @TypeOf(context)) Io.Cancelable!void {
                defer stream.close(task_io);
                var rb: [8192 + 24]u8 = undefined;
                var wb: [8192 + 24]u8 = undefined;
                var r = stream.reader(task_io, &rb);
                var w = stream.writer(task_io, &wb);
                session(ctx, &r.interface, &w.interface) catch return;
                w.interface.flush() catch return;
            }
        };
        var clients: Io.Group = .init;
        defer clients.cancel(io);
        while (true) {
            const stream = s.listener.accept(io) catch |err| switch (err) {
                error.ConnectionAborted => continue,
                else => return err,
            };
            clients.concurrent(io, Worker.serveClient, .{ stream, io, context }) catch |err| {
                stream.close(io);
                return err;
            };
        }
    }
};

pub fn validName(name: Str) bool {
    return !(name.len == 0 or std.mem.indexOfAny(u8, name, "/\\\x00") != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."));
}

pub fn listen(io: Io, a: Allocator, user: Str, env: *const Env, name: Str) !Service {
    if (!validName(name)) return error.BadServiceName;
    const namespace = try @import("namespace.zig").getns(io, a, user, env.get("NAMESPACE"), env.get("DISPLAY"));
    defer a.free(namespace);
    if (namespace.len == 0) return error.NamespaceNotSet;
    const path = try std.fs.path.join(a, &.{ namespace, name });
    return listenOwned(io, a, path);
}

pub fn listenPath(io: Io, a: Allocator, path: Str) !Service {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.BadServiceName;
    return listenOwned(io, a, try a.dupe(u8, path));
}

fn listenOwned(io: Io, a: Allocator, path: Str) !Service {
    errdefer a.free(path);
    if (@import("builtin").os.tag == .openbsd and path.len >= 104) return error.NameTooLong;
    const address = try Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    errdefer listener.deinit(io);
    const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    return .{ .listener = listener, .path = path, .allocator = a, .inode = stat.inode };
}

pub fn serve(io: Io, a: Allocator, user: Str, env: *const Env, name: Str, context: anytype, comptime session: anytype) !void {
    var service = try listen(io, a, user, env, name);
    defer service.deinit(io);
    try service.run(io, context, session);
}

test "namespace service accepts simultaneous clients and unposts on cancellation" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var env = Env.init(t.allocator);
    defer env.deinit();
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try std.process.currentPath(io, &path);
    const ns = try std.fs.path.join(t.allocator, &.{ path[0..len], t.TmpDir.parent_dir_path, &tmp.sub_path });
    defer t.allocator.free(ns);
    if (ns.len > 95) return error.SkipZigTest;
    try env.put("NAMESPACE", ns);
    try t.expectError(error.BadServiceName, listen(io, t.allocator, "user", &env, "../file"));
    const Host = struct {
        fn session(_: void, in: *Io.Reader, out: *Io.Writer) !void {
            const byte = try in.takeByte();
            try out.writeByte(byte);
        }
        fn run(s: *Service) !void {
            try s.run(t.io, {}, session);
        }
    };
    {
        var service = try listen(io, t.allocator, "user", &env, "echo");
        defer service.deinit(io);
        try t.expectError(error.AddressInUse, listen(io, t.allocator, "user", &env, "echo"));
        var task = try io.concurrent(Host.run, .{&service});
        defer task.cancel(io) catch {};
        const address = try Io.net.UnixAddress.init(service.path);
        const idle = try address.connect(io);
        defer idle.close(io);
        const active = try address.connect(io);
        defer active.close(io);
        var buf: [64]u8 = undefined;
        var out = active.writer(io, &buf);
        try out.interface.writeByte('x');
        try out.interface.flush();
        var in = active.reader(io, &buf);
        try t.expectEqual('x', try in.interface.takeByte());
    }
    try t.expectError(error.FileNotFound, tmp.dir.statFile(io, "echo", .{}));
}
