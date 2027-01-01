// libthread/ioproc.c and iorw.c. A single worker runs one operation at a
// time. A rendezvous transfers the caller's stack frame to the worker.
const std = @import("std");
const Io = std.Io;
const Ioproc = @This();

const Job = struct {
    run: *const fn (*Job) void,
    done: Io.Event = .unset,
};

io: Io,
requests: Io.Queue(*Job) = .init(&.{}),
worker: Io.Future(void),

/// The Ioproc must stay at a stable address from init through deinit.
pub fn init(p: *Ioproc, io: Io) !void {
    p.* = .{ .io = io, .worker = undefined };
    p.worker = try io.concurrent(serve, .{p});
}

fn serve(p: *Ioproc) void {
    while (p.requests.getOneUncancelable(p.io)) |job| {
        job.run(job);
        job.done.set(p.io);
    } else |_| {}
}

/// Stop accepting calls and wait for the current operation to finish.
pub fn deinit(p: *Ioproc) void {
    p.requests.close(p.io);
    p.worker.await(p.io);
}

fn Payload(comptime function: anytype) type {
    const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    return switch (@typeInfo(Result)) {
        .error_union => |eu| eu.payload,
        else => Result,
    };
}

/// Cancellation can withdraw a waiting caller. Once the worker accepts
/// the call, keep the arguments alive until it returns, as in iocall.
pub fn call(p: *Ioproc, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) anyerror!Payload(function) {
    const Frame = struct {
        job: Job = .{ .run = run },
        arguments: @TypeOf(args),
        result: anyerror!Payload(function) = undefined,

        fn run(job: *Job) void {
            const frame: *@This() = @alignCast(@fieldParentPtr("job", job));
            frame.result = @call(.auto, function, frame.arguments);
        }
    };
    var frame = Frame{ .arguments = args };
    try p.requests.putOne(p.io, &frame.job);
    frame.job.done.waitUncancelable(p.io);
    return frame.result;
}

pub fn open(p: *Ioproc, dir: Io.Dir, path: []const u8, options: Io.Dir.OpenFileOptions) !Io.File {
    return p.call(Io.Dir.openFile, .{ dir, p.io, path, options });
}

pub fn close(p: *Ioproc, file: Io.File) !void {
    return p.call(Io.File.close, .{ file, p.io });
}

fn readBytes(file: Io.File, io: Io, buf: []u8, all: bool) !usize {
    var total: usize = 0;
    while (total < buf.len) {
        const n = file.readStreaming(io, &.{buf[total..]}) catch |err| {
            if (total != 0 or err == error.EndOfStream) break;
            return err;
        };
        total += n;
        if (!all or n == 0) break;
    }
    return total;
}

pub fn read(p: *Ioproc, file: Io.File, buf: []u8) !usize {
    return p.call(readBytes, .{ file, p.io, buf, false });
}

pub fn readn(p: *Ioproc, file: Io.File, buf: []u8) !usize {
    return p.call(readBytes, .{ file, p.io, buf, true });
}

pub fn write(p: *Ioproc, file: Io.File, bytes: []const u8) !usize {
    return p.call(Io.File.writeStreaming, .{ file, p.io, &.{}, &.{bytes}, 1 });
}

pub fn sleep(p: *Ioproc, milliseconds: u32) !void {
    return p.call(Io.sleep, .{ p.io, .fromMilliseconds(milliseconds), .awake });
}

test "ioproc returns errors, short readn counts and EOF on a reusable worker" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var p: Ioproc = undefined;
    try p.init(t.io);
    defer p.deinit();
    try t.expectError(error.FileNotFound, p.open(tmp.dir, "missing", .{}));
    const out = try tmp.dir.createFile(t.io, "data", .{});
    try t.expectEqual(6, try p.write(out, "a\x00bxyz"));
    try p.close(out);
    const in = try p.open(tmp.dir, "data", .{});
    defer p.close(in) catch unreachable;
    var buf: [9]u8 = undefined;
    try t.expectEqual(2, try p.read(in, buf[0..2]));
    try t.expectEqual(4, try p.readn(in, buf[2..]));
    try t.expectEqualStrings("a\x00bxyz", buf[0..6]);
    try t.expectEqual(0, try p.read(in, &buf));
    try t.expectEqual(0, try p.readn(in, &buf));
    try p.sleep(0);
}

test "ioproc cancellation withdraws a queued operation without losing the active call" {
    const t = std.testing;
    const Gate = struct {
        entered: Io.Event = .unset,
        release: Io.Event = .unset,

        fn hold(g: *@This()) u32 {
            g.entered.set(t.io);
            g.release.waitUncancelable(t.io);
            return 42;
        }
        fn submit(p: *Ioproc, g: *@This()) !u32 {
            return p.call(hold, .{g});
        }
    };
    var p: Ioproc = undefined;
    try p.init(t.io);
    defer p.deinit();
    var g = Gate{};
    var active = try t.io.concurrent(Gate.submit, .{ &p, &g });
    errdefer {
        g.release.set(t.io);
        _ = active.await(t.io) catch 0;
    }
    try g.entered.wait(t.io);
    var queued = try t.io.concurrent(Gate.submit, .{ &p, &g });
    try t.expectError(error.Canceled, queued.cancel(t.io));
    g.release.set(t.io);
    try t.expectEqual(42, try active.await(t.io));
}

const openfd = @import("openfd.zig");
pub const Connection = union(enum) { file: Io.File, stream: Io.net.Stream };

fn connect(io: Io, address: []const u8) !Connection {
    const endpoint = try @import("dialparse.zig").parse(io, address);
    if (endpoint == .unix) {
        if (Io.Dir.cwd().openFile(io, endpoint.unix, .{ .mode = .read_write })) |file| {
            return .{ .file = file };
        } else |err| if (err == error.Canceled) return err;
    }
    return .{ .stream = try @import("dial.zig").connect(io, endpoint) };
}

pub fn dial(p: *Ioproc, address: []const u8) !Connection {
    return p.call(connect, .{ p.io, address });
}

fn sendDescriptor(io: Io, socket: Io.net.Stream, file: Io.File) !void {
    if (!openfd.supported) return error.Unsupported;
    var byte: [1]u8 = undefined;
    var writer = socket.writer(io, &byte);
    try openfd.send(&writer, .{ .socket = .{ .handle = file.handle, .address = undefined } });
}

pub fn sendfd(p: *Ioproc, socket: Io.net.Stream, file: Io.File) !void {
    return p.call(sendDescriptor, .{ p.io, socket, file });
}

pub fn recvfd(p: *Ioproc, socket: Io.net.Stream) !Io.File {
    if (!openfd.supported) return error.Unsupported;
    return p.call(openfd.receive, .{ p.io, socket });
}

fn readMessage(io: Io, file: Io.File, buf: []u8) usize {
    // libthread/iorw.c returns the supplied capacity, even at EOF.
    // Do not read ahead into the next message when dropping this reader.
    var reader = file.readerStreaming(io, &.{});
    _ = @import("ninep.zig").read9pmsg(&reader.interface, buf) catch {};
    return buf.len;
}

pub fn read9pmsg(p: *Ioproc, file: Io.File, buf: []u8) !usize {
    if (buf.len < 4) return error.ShortBuffer;
    return p.call(readMessage, .{ p.io, file, buf });
}

test "ioproc reads one 9P message at a time and reports the supplied capacity" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const packets = "\x05\x00\x00\x00a\x06\x00\x00\x00bc";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "messages", .data = packets });
    const file = try tmp.dir.openFile(t.io, "messages", .{});
    defer file.close(t.io);
    var p: Ioproc = undefined;
    try p.init(t.io);
    defer p.deinit();
    var buf: [16]u8 = @splat(0);
    try t.expectEqual(16, try p.read9pmsg(file, &buf));
    try t.expectEqualStrings(packets[0..5], buf[0..5]);
    try t.expectEqual(16, try p.read9pmsg(file, &buf));
    try t.expectEqualStrings(packets[5..], buf[0..6]);
    try t.expectEqual(16, try p.read9pmsg(file, &buf));
    try t.expectError(error.Malformed, p.dial("invalid"));
}

test "ioproc sends a file through a private Unix socket pair" {
    if (!openfd.supported) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sample", .data = "file" });
    const original = try tmp.dir.openFile(t.io, "sample", .{});
    defer original.close(t.io);
    const sockets = try openfd.pair(t.io);
    defer for (sockets) |s| s.close(t.io);
    var p: Ioproc = undefined;
    try p.init(t.io);
    defer p.deinit();
    try p.sendfd(sockets[0], original);
    const received = try p.recvfd(sockets[1]);
    defer received.close(t.io);
    var buf: [4]u8 = undefined;
    try t.expectEqual(4, try p.readn(received, &buf));
    try t.expectEqualStrings("file", &buf);
}
