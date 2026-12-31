// Read-only NFSv3 and MOUNTv3 requests over the Plan 9 diskfs interface.
const std = @import("std");
const rpc = @import("sunrpc.zig");
const disk = @import("diskfs.zig");
const Str = []const u8;
const Encoder = rpc.Encoder;
const Decoder = rpc.Decoder;
pub const program = 100003;
pub const mount_program = 100005;
pub const max_data = 8192;

fn idNumber(h: anytype) u64 {
    if (@TypeOf(h) != disk.FileId) return h.number;
    var n: u64 = 0;
    for (h.bytes[0..h.length]) |b| n = n * 256 + b;
    return n;
}
fn handle(e: *Encoder, h: anytype) !void {
    try e.bytes(h.bytes[0..h.length]);
}
fn attr(e: *Encoder, h: anytype, n: disk.Attributes, bs: u32) !void {
    const kind: u32 = switch (n.mode & 0xf000) {
        0x8000 => 1,
        0x4000 => 2,
        0x6000 => 3,
        0x2000 => 4,
        0xa000 => 5,
        0xc000 => 6,
        0x1000 => 7,
        else => return error.BadHandle,
    };
    for ([_]u32{ kind, n.mode & 0o7777, n.links, n.uid, n.gid }) |v| try e.word(v);
    try e.hyper(n.size);
    try e.hyper(n.blocks *| bs);
    const dev = if (kind == 3 or kind == 4) std.mem.readInt(u32, n.pointers[0..4], .little) else 0;
    try e.word((dev >> 8) & 255);
    try e.word(dev & 0xffff00ff);
    try e.hyper(0);
    try e.hyper(idNumber(h));
    for ([_]i64{ n.atime, n.mtime, n.ctime }) |stamp| {
        try e.word(@truncate(@as(u64, @bitCast(stamp))));
        try e.word(0);
    }
}
fn post(e: *Encoder, h: anytype, n: disk.Attributes, bs: u32) !void {
    try e.boolean(true);
    try attr(e, h, n, bs);
}

fn identity(call: rpc.Call, au: *rpc.AuthUnix) !disk.User {
    au.* = try rpc.AuthUnix.decode(call.cred);
    const nobody = std.math.maxInt(u32);
    const groups = au.groups[0..au.count];
    for (groups) |*gid| if (gid.* == 0) {
        gid.* = nobody;
    };
    return .{ .uid = if (au.uid == 0) nobody else au.uid, .gid = if (au.gid == 0) nobody else au.gid, .groups = groups };
}

fn mount(fs: anytype, call: rpc.Call, e: *Encoder) !void {
    var d = Decoder{ .rest = call.data };
    switch (call.procedure) {
        0, 4 => {},
        1 => {
            var au: rpc.AuthUnix = undefined;
            _ = try identity(call, &au);
            _ = try d.string(1024);
            try e.word(0);
            try handle(e, fs.root());
            try e.word(0);
        },
        2, 5 => try e.boolean(false),
        3 => _ = try d.string(1024),
        else => return error.NoProcedure,
    }
    try d.finish();
}

fn fail(e: *Encoder, proc: u32, status: u32) !void {
    try e.word(status);
    // Optional attributes are absent. Mutators also carry empty
    // pre-operation and post-operation attributes for weak consistency.
    const words: usize = switch (proc) {
        1 => 0,
        2, 7...13, 21 => 2,
        14 => 4,
        15 => 3,
        else => 1,
    };
    for (0..words) |_| try e.boolean(false);
}

fn readDir(fs: anytype, u: disk.User, h: anytype, d: *Decoder, e: *Encoder) !void {
    var cookie = try d.hyper();
    _ = try d.hyper();
    const count = @min(try d.word(), max_data);
    try e.boolean(false);
    try e.hyper(0);
    const start = e.pos;
    var eof = true;
    while (try fs.readDir(u, h, &cookie)) |entry| {
        const len = std.mem.alignForward(usize, entry.length, 4);
        if (e.pos - start + 24 + len + 8 > count) {
            if (start == e.pos) return error.TooSmall;
            eof = false;
            break;
        }
        try e.boolean(true);
        try e.hyper(idNumber(entry.id));
        try e.bytes(entry.name());
        try e.hyper(cookie);
    }
    try e.boolean(false);
    try e.boolean(eof);
}

fn execute(fs: anytype, call: rpc.Call, e: *Encoder) !void {
    const proc = call.procedure;
    if (proc > 21) return error.NoProcedure;
    var d = Decoder{ .rest = call.data };
    if (proc == 0) return d.finish();
    const raw = try d.bytes(64);
    switch (proc) {
        2, 7...15, 21 => return fail(e, proc, 30), // NFS3ERR_ROFS
        17 => return fail(e, proc, 10004),
        else => {},
    }
    const h = if (@hasDecl(@TypeOf(fs.*), "decodeHandle")) try fs.decodeHandle(raw) else try disk.FileId.fromBytes(raw);
    try e.word(0);
    if (proc >= 18) {
        try d.finish();
        try e.boolean(false);
        switch (proc) {
            18 => {
                for ([_]u64{ 1000000000, 0, 0, 100000, 0, 0 }) |v| try e.hyper(v);
                try e.word(0);
            },
            19 => {
                for (0..7) |_| try e.word(max_data);
                try e.hyper(1 << 60);
                for ([_]u32{ 1, 0, 24 }) |v| try e.word(v);
            },
            else => for ([_]u32{ 1, 1024, 1, 0, 0, 1 }) |v| try e.word(v),
        }
        return;
    }
    var au: rpc.AuthUnix = undefined;
    const user = try identity(call, &au);
    const bs = fs.blockSize();
    switch (proc) {
        1 => try attr(e, h, try fs.getattr(h), bs),
        3 => {
            const name = try d.string(1024);
            const dir = try fs.getattr(h);
            const child = try fs.lookup(user, h, name);
            try handle(e, child);
            try post(e, child, try fs.getattr(child), bs);
            try post(e, h, dir, bs);
        },
        4 => {
            const want = try d.word();
            const n = try fs.getattr(h);
            const access = n.access(user);
            var got: u32 = if (access & 4 != 0) 1 else 0;
            if (access & 1 != 0) got |= if (n.mode & 0xf000 == 0x4000) @as(u32, 2) else 32;
            try post(e, h, n, bs);
            try e.word(got & want);
        },
        5 => {
            var buf: [1024]u8 = undefined;
            try e.boolean(false);
            try e.bytes(try fs.readLink(user, h, &buf));
        },
        6 => {
            const offset = try d.hyper();
            const count = @min(max_data, try d.word());
            var buf: [max_data]u8 = undefined;
            const n = try fs.readFile(user, h, offset, buf[0..count]);
            try e.boolean(false);
            try e.word(@intCast(n));
            try e.boolean(offset +| n >= (try fs.getattr(h)).size);
            try e.bytes(buf[0..n]);
        },
        16 => try readDir(fs, user, h, &d, e),
        else => unreachable,
    }
    try d.finish();
}

fn nfsStatus(err: anyerror) u32 {
    return switch (err) {
        error.BadHandle => 10001,
        error.PermissionDenied => 13,
        error.FileNotFound => 2,
        error.NotDirectory => 20,
        error.NotFile => 21,
        error.NotLink => 22,
        error.NameTooLong => 63,
        error.TooSmall => 10005,
        else => 5,
    };
}

/// Dispatch one complete RPC packet. Replies borrow the supplied buffer.
pub fn dispatch(fs: anytype, packet: Str, buf: []u8, reject: bool) !Str {
    var e = Encoder{ .buffer = buf };
    const call = rpc.Call.decode(packet) catch |err| {
        if (err != error.RpcMismatch) return err;
        const xid = std.mem.readInt(u32, packet[0..4], .big);
        try (rpc.Reply{ .xid = xid, .status = .rpc_mismatch, .low = 2, .high = 2 }).encode(&e);
        return e.written();
    };
    var reply = rpc.Reply{ .xid = call.xid };
    if (reject) {
        reply.status = .auth_error;
        reply.auth_error = 5;
    } else if (call.program != mount_program and call.program != program) {
        reply.status = .program_unavailable;
    } else if (call.version != 3) {
        reply.status = .program_mismatch;
        reply.low = 3;
        reply.high = 3;
    } else {
        try reply.encode(&e);
        const start = e.pos;
        const op = if (call.program == mount_program) mount(fs, call, &e) else execute(fs, call, &e);
        if (op) |_| return e.written() else |err| switch (err) {
            error.ShortPacket, error.TrailingData, error.BadString, error.TooLong, error.TooManyGroups => reply.status = .garbage_arguments,
            error.NoProcedure => reply.status = .procedure_unavailable,
            error.TooWeak => {
                reply.status = .auth_error;
                reply.auth_error = 5;
            },
            error.NoSpaceLeft => return err,
            else => {
                e.pos = start;
                try fail(&e, call.procedure, nfsStatus(err));
                return e.written();
            },
        }
        e.pos = 0;
    }
    try reply.encode(&e);
    return e.written();
}

test "read-only NFSv3 calls use diskfs handles, group access and offsets" {
    const t = std.testing;
    const image = @import("ext2.zig").testImage();
    var fs = try disk.FileSystem.open(t.allocator, disk.Disk.memory(t.io, &image));
    defer fs.deinit();
    var auth: [400]u8 = undefined;
    var payload: [128]u8 = undefined;
    var request: [512]u8 = undefined;
    var result: [max_data + 512]u8 = undefined;
    const au = rpc.AuthUnix{ .stamp = 0, .sysname = "local", .uid = 42, .gid = 42, .groups = @splat(12), .count = 1 };
    const file = try fs.lookup(.{ .uid = 42, .gid = 42 }, fs.root(), "abc");
    for ([_]u32{ 0, 1, 3, 4, 5, 6, 7, 16, 17, 18, 19, 20 }) |proc| {
        var e = Encoder{ .buffer = &payload };
        if (proc != 0) try handle(&e, switch (proc) {
            5 => try fs.lookup(.{ .uid = 42, .gid = 42 }, fs.root(), "l"),
            6, 7 => file,
            else => fs.root(),
        });
        switch (proc) {
            3 => try e.bytes("abc"),
            4 => try e.word(63),
            6 => {
                try e.hyper(12288);
                try e.word(10);
            },
            16 => {
                try e.hyper(0);
                try e.hyper(0);
                try e.word(1024);
            },
            else => {},
        }
        const call = rpc.Call{ .program = program, .version = 3, .procedure = proc, .xid = proc, .cred = try au.encode(&auth), .data = e.written() };
        var req = Encoder{ .buffer = &request };
        try call.encode(&req);
        const reply = try rpc.Reply.decode(try dispatch(&fs, req.written(), &result, false));
        try t.expectEqual(rpc.Status.success, reply.status);
        var d = Decoder{ .rest = reply.data };
        if (proc != 0) try t.expectEqual(@as(u32, switch (proc) {
            7 => 30,
            17 => 10004,
            else => 0,
        }), try d.word());
        switch (proc) {
            0 => try d.finish(),
            1 => try t.expectEqual(2, try d.word()),
            3 => try t.expectEqualSlices(u8, file.bytes[0..4], try d.bytes(64)),
            4 => {
                _ = try d.take(88);
                try t.expectEqual(3, try d.word());
            },
            5 => {
                try t.expect(!try d.boolean());
                try t.expectEqualStrings("abc", try d.string(1024));
            },
            6 => {
                try t.expect(!try d.boolean());
                try t.expectEqual(3, try d.word());
                try t.expect(try d.boolean());
                try t.expectEqualStrings("end", try d.bytes(10));
            },
            16 => {
                _ = try d.take(12);
                try t.expect(try d.boolean());
                try t.expectEqual(3, try d.hyper());
                try t.expectEqualStrings("abc", try d.string(255));
                try t.expectEqual(12, try d.hyper());
            },
            else => {},
        }
    }
}
