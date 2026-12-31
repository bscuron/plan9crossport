// Public Zig APIs shared by Plan 9 programs.
pub const html = @import("html.zig");
pub const plumb = @import("plumb.zig");
pub const acme = @import("acme.zig");
pub const regexp = @import("regexp.zig");
pub const string = @import("string.zig");
pub const memdraw = @import("memdraw.zig");
pub const draw = @import("draw.zig");
pub const geometry = @import("geometry.zig");
pub const Bin = @import("bin.zig");
pub const avl = @import("avl.zig");
pub const complete = @import("complete.zig");
pub const diskfs = @import("diskfs.zig");
pub const disk = @import("disk.zig");
pub const vac = @import("vac.zig");
pub const serveVenti = @import("ventisrv.zig").serve;
pub const venti = @import("venti.zig");
pub const flate = @import("flate.zig");
pub const utf = @import("utf.zig");
pub const lib9p = @import("lib9p.zig");
pub const post9p = @import("post9p.zig");
pub const ninep = @import("ninep.zig");
pub const getns = @import("namespace.zig").getns;
pub const Client = @import("client.zig").Client;
pub const Session = @import("client.zig").Session;
pub const serveRamfs = @import("ramfs.zig").serve;

test {
    _ = post9p;
    _ = lib9p;
    _ = html;
    _ = plumb;
    _ = acme;
    _ = diskfs;
    _ = disk;
    _ = vac;
    _ = venti;
    _ = flate;
    _ = avl;
    _ = Bin;
    _ = geometry;
    _ = draw;
    _ = memdraw;
    _ = string;
    _ = regexp;
    _ = complete;
}
