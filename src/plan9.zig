// Public Zig APIs shared by Plan 9 programs.
pub const regexp = @import("regexp.zig");
pub const string = @import("string.zig");
pub const avl = @import("avl.zig");
pub const complete = @import("complete.zig");
pub const diskfs = @import("diskfs.zig");
pub const disk = @import("disk.zig");
pub const flate = @import("flate.zig");
pub const utf = @import("utf.zig");
pub const ninep = @import("ninep.zig");
pub const Client = @import("client.zig").Client;
pub const serveRamfs = @import("ramfs.zig").serve;

test {
    _ = diskfs;
    _ = disk;
    _ = flate;
    _ = avl;
    _ = string;
    _ = regexp;
    _ = complete;
}
