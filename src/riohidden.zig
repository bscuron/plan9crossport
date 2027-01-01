// Like rio's hiddenc, this list spans virtual desktops and X screens.
// Keep the most recently hidden window first, independent of creation order.
const std = @import("std");
pub const capacity = 128;

pub fn History(comptime Id: type) type {
    return struct {
        const Self = @This();
        ids: [capacity]Id = undefined,
        len: usize = 0,

        pub fn items(h: *const Self) []const Id {
            return h.ids[0..h.len];
        }

        pub fn push(h: *Self, id: Id) bool {
            h.remove(id);
            if (h.len == h.ids.len) return false;
            std.mem.copyBackwards(Id, h.ids[1..][0..h.len], h.items());
            h.ids[0] = id;
            h.len += 1;
            return true;
        }

        pub fn remove(h: *Self, id: Id) void {
            for (h.items(), 0..) |value, i| if (value == id) {
                std.mem.copyForwards(Id, h.ids[i..], h.items()[i + 1 ..]);
                h.len -= 1;
                return;
            };
        }
    };
}

test "hidden windows follow Hide order and a full menu refuses another hide" {
    var history: History(u32) = .{};
    for (0..128) |i| try std.testing.expect(history.push(@intCast(i)));
    try std.testing.expect(!history.push(128));
    history.remove(126);
    try std.testing.expect(history.push(41));
    try std.testing.expectEqualSlices(u32, &.{ 41, 127, 125 }, history.items()[0..3]);
    try std.testing.expectEqual(127, history.len);
}
