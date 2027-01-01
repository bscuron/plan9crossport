// lib9/readn.c and write.c return a short count after any progress.
const std = @import("std");
const Io = std.Io;

/// Read through short transfers. EOF before any data returns zero.
pub fn readn(io: Io, file: Io.File, buf: []u8) !usize {
    var total: usize = 0;
    while (total < buf.len) {
        const n = file.readStreaming(io, &.{buf[total..]}) catch |err| {
            if (total != 0 or err == error.EndOfStream) break;
            return err;
        };
        if (n == 0) break;
        total += n;
    }
    return total;
}

/// Plan 9 write retries short writes and reports an error only when
/// the first transfer fails. A zero-length transfer ends the loop.
pub fn write(io: Io, file: Io.File, data: []const u8) !usize {
    var total: usize = 0;
    while (total < data.len) {
        const n = file.writeStreaming(io, &.{}, &.{data[total..]}, 1) catch |err| {
            if (total != 0) break;
            return err;
        };
        if (n == 0) break;
        total += n;
    }
    return total;
}

test "readn and write retry short transfers and preserve progress on error" {
    const t = std.testing;
    const Fixture = struct {
        bytes: [5]u8 = undefined,
        offset: usize = 0,
        stop: usize,
        fail: bool,

        fn operate(userdata: ?*anyopaque, op: Io.Operation) Io.Cancelable!Io.Operation.Result {
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            const pos = self.offset;
            const left = @min(2, self.stop - pos);
            switch (op) {
                .file_read_streaming => |req| {
                    if (left == 0 and self.fail) return .{ .file_read_streaming = error.InputOutput };
                    const n = @min(left, req.data[0].len);
                    @memcpy(req.data[0][0..n], self.bytes[pos..][0..n]);
                    self.offset += n;
                    return .{ .file_read_streaming = n };
                },
                .file_write_streaming => |req| {
                    if (left == 0 and self.fail) return .{ .file_write_streaming = error.InputOutput };
                    const n = @min(left, req.data[0].len);
                    @memcpy(self.bytes[pos..][0..n], req.data[0][0..n]);
                    self.offset += n;
                    return .{ .file_write_streaming = n };
                },
                else => unreachable,
            }
        }
    };
    var vtable = Io.failing.vtable.*;
    vtable.operate = Fixture.operate;
    for ([_]bool{ true, false }) |fail| {
        for (0..6) |stop| {
            var fixture = Fixture{ .stop = stop, .fail = fail };
            const io = Io{ .userdata = &fixture, .vtable = &vtable };
            var buf: [5]u8 = undefined;
            const data = "a\x00bcd";
            if (stop == 0 and fail) {
                try t.expectError(error.InputOutput, write(io, .stdout(), data));
                try t.expectError(error.InputOutput, readn(io, .stdin(), &buf));
                continue;
            }
            try t.expectEqual(stop, try write(io, .stdout(), data));
            fixture.offset = 0;
            try t.expectEqual(stop, try readn(io, .stdin(), &buf));
            try t.expectEqualStrings(data[0..stop], buf[0..stop]);
        }
    }
}
