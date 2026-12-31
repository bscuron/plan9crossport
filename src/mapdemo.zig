// Projection captions and ordering from src/cmd/map/mapdemo.rc.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Str = []const u8;
const Arg = [:0]const u8;
const map = @import("map/map.zig");
const plot = @import("plot.zig");
const Kind = @import("map/projection.zig").Kind;
const Slide = struct { group: Str, projection: Kind, caption: Str, options: []const Arg = &.{} };
const headings = [_]Str{
    "Equatorial projections centered on long. 0. Parallels are straight lines.",
    "Azimuthal: centered on the North Pole, Parallels are concentric circles, Meridians are equally spaced radial lines",
    "Polar conic projections symmetric about the Prime Meridian. Parallels are segments of concentric circles.",
    "Projections with bilateral symmetry about the Prime Meridian and the equator.",
    "Doubly periodic conformal projections.",
    "Retroazimuthal projections. Directions to center are true.",
    "Miscellaneous projections.",
    "Maps based on the spheroid",
};
const slides = [_]Slide{
    .{ .group = headings[0], .projection = .mercator, .caption = "equally spaced straight meridians, conformal, straight compass courses" },
    .{ .group = headings[0], .projection = .sinusoidal, .caption = "equally spaced parallels, equal-area, same as bonne(0)" },
    .{ .group = headings[0], .projection = .cylequalarea, .caption = "equally spaced straight meridians, equal-area, true scale on Eq", .options = &.{"0"} },
    .{ .group = headings[0], .projection = .cylindrical, .caption = "central projection on tangent cylinder" },
    .{ .group = headings[0], .projection = .rectangular, .caption = "equally spaced parallels, equally spaced straight meridians, true scale on Eq", .options = &.{"0"} },
    .{ .group = headings[0], .projection = .gall, .caption = "parallels spaced stereographically on prime meridian, equally spaced straight meridians, true scale on Eq", .options = &.{"0"} },
    .{ .group = headings[0], .projection = .mollweide, .caption = "(homalographic) equal-area, hemisphere is a circle" },
    .{ .group = headings[0], .projection = .gilbert, .caption = "globe mapped conformally on hemisphere, viewed orthographically" },
    .{ .group = headings[1], .projection = .azequidistant, .caption = "equally spaced parallels, true distances from pole" },
    .{ .group = headings[1], .projection = .azequalarea, .caption = "equal area" },
    .{ .group = headings[1], .projection = .gnomonic, .caption = "central projecton on tangent plane, straight great circles" },
    .{ .group = headings[1], .projection = .perspective, .caption = "viewed along earth's axis 2 earth radii from center of earth", .options = &.{"2"} },
    .{ .group = headings[1], .projection = .orthographic, .caption = "viewed from infinity" },
    .{ .group = headings[1], .projection = .stereographic, .caption = "conformal, projected from opposite pole" },
    .{ .group = headings[1], .projection = .laue, .caption = "radius = tan(2\\(mu colatitude ), used in xray crystallography" },
    .{ .group = headings[1], .projection = .fisheye, .caption = "fisheye view of stereographic map, index of refraction 2", .options = &.{ "2", "-o", "40.75", "74" } },
    .{ .group = headings[1], .projection = .newyorker, .caption = "New Yorker map from viewing pedestal of radius .5", .options = &.{ ".5", "-o", "40.75", "74" } },
    .{ .group = headings[2], .projection = .conic, .caption = "central projection on cone tangent at 40", .options = &.{"40"} },
    .{ .group = headings[2], .projection = .simpleconic, .caption = "equally spaced parallels, true scale on 20 and 50", .options = &.{ "20", "50" } },
    .{ .group = headings[2], .projection = .lambert, .caption = "conformal, true scale on 20 and 50", .options = &.{ "20", "50" } },
    .{ .group = headings[2], .projection = .albers, .caption = "equal-area, true scale on 20 and 50", .options = &.{ "20", "50" } },
    .{ .group = headings[2], .projection = .bonne, .caption = "equally spaced parallels, equal-area, parallel 40 developed from tangent cone", .options = &.{"40"} },
    .{ .group = headings[3], .projection = .polyconic, .caption = "parallels developed from tangent cones, equally spaced along Prime Meridian" },
    .{ .group = headings[3], .projection = .aitoff, .caption = "equal-area projection of globe onto 2-to-1 ellipse, based on azequalarea" },
    .{ .group = headings[3], .projection = .lagrange, .caption = "conformal, maps whole sphere into a circle" },
    .{ .group = headings[3], .projection = .bicentric, .caption = "points plotted at true azimuth from two centers on the equator at longitudes +-40, great circles are straight lines", .options = &.{"40"} },
    .{ .group = headings[3], .projection = .elliptic, .caption = "points are plotted at true distance from two centers on the equator at longitudes +-40", .options = &.{"40"} },
    .{ .group = headings[3], .projection = .globular, .caption = "hemisphere is circle, circular meridians and parallels" },
    .{ .group = headings[3], .projection = .vandergrinten, .caption = "sphere is circle, meridians as in globular, circular arc parallels resemble mercator" },
    .{ .group = headings[4], .projection = .guyou, .caption = "W and E hemispheres are square" },
    .{ .group = headings[4], .projection = .square, .caption = "World is square with Poles at diagonally opposite corners" },
    .{ .group = headings[4], .projection = .tetra, .caption = "map on tetrahedron with edge tangent to Prime Meridian at S Pole, unfolded into equilateral triangle" },
    .{ .group = headings[4], .projection = .hex, .caption = "world is hexagon centered on N Pole, N and S hemispheres are equilateral triangles" },
    .{ .group = headings[5], .projection = .mecca, .caption = "equally spaced vertical meridians", .options = &.{ "21.4", "-o", "90", "-39.8" } },
    .{ .group = headings[5], .projection = .homing, .caption = "distances to Mecca are true", .options = &.{ "21.4", "-o", "90", "-39.8" } },
    .{ .group = headings[6], .projection = .harrison, .caption = "oblique perspective from above the North Pole, 2 earth radii from the earth, looking along the Date Line 40 degrees off vertical", .options = &.{ "2", "40" } },
    .{ .group = headings[6], .projection = .trapezoidal, .caption = "equally spaced parallels, straight meridians equally spaced along parallels, true scale at 20 and 50 on Prime Meridian", .options = &.{ "20", "50" } },
    .{ .group = headings[6], .projection = .lune, .caption = "conformal, polar cap above Eq is 60-degree lune", .options = &.{ "0", "60" } },
    .{ .group = headings[7], .projection = .sp_mercator, .caption = "equally spaced straight meridians, conformal" },
    .{ .group = headings[7], .projection = .sp_albers, .caption = "equal-area, true scale on 20 and 50", .options = &.{ "20", "50" } },
};

const Demo = struct {
    io: Io,
    a: Alloc,
    env: *const Env,
    skip_data: bool,
    external: bool = false,
    index: usize = 0,

    pub fn next(d: *Demo, out: *Io.Writer) !bool {
        if (d.index == slides.len) return false;
        const slide = slides[d.index];
        d.index += 1;
        const projection = @tagName(slide.projection);
        try out.print("o\nra -8192 -8492 8192 8492\ne\nm -8192 8192\nt {s}\nm -8192 -8192\nt {s} - {s}\n", .{ slide.group, projection, slide.caption });
        var arena = std.heap.ArenaAllocator.init(d.a);
        defer arena.deinit();
        const a = arena.allocator();
        var args: std.ArrayList(Arg) = .empty;
        try args.append(a, projection);
        try args.appendSlice(a, slide.options);
        try args.appendSlice(a, &.{ "-s", "-d", "5" });
        if (d.skip_data) try args.append(a, "-m");
        if (d.external) {
            _ = try map.wrapper(d.io, a, d.env, args.items, out);
        } else try map.draw(d.io, a, d.env, args.items, out);
        return true;
    }
};
pub fn run(io: Io, a: Alloc, env: *const Env, args: []const Arg, out: *Io.Writer) !u8 {
    if (args.len != 0) return error.Usage;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    var vars = try env.clone(tmp);
    const requested: Str = env.get("MAPDIR") orelse "";
    const dir = if (requested.len != 0) requested else try std.fs.path.join(tmp, &.{ env.get("PLAN9") orelse "", "map" });
    try vars.put("MAPDIR", dir);
    try vars.put("MAP", "world");
    const program: Str = env.get("MAPPROG") orelse "";
    // The pinned distribution does not bundle the optional world dataset.
    // Retain the projection grid and limbus when it is not installed.
    var skip = false;
    if (program.len == 0) {
        for ([_]Str{ "world", "world.x" }) |file| {
            const path = try std.fs.path.join(tmp, &.{ dir, file });
            Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => {
                    skip = true;
                    break;
                },
                else => return err,
            };
        }
    }
    var demo = Demo{ .io = io, .a = a, .env = &vars, .skip_data = skip, .external = program.len != 0 };
    try plot.series(io, a, env, out, &demo, 5000);
    return 0;
}

test "every projection appears once in the map course and draws its grid" {
    const t = std.testing;
    var env = Env.init(t.allocator);
    defer env.deinit();
    var demo = Demo{ .io = t.io, .a = t.allocator, .env = &env, .skip_data = true };
    var seen: [@typeInfo(Kind).@"enum".field_names.len]bool = @splat(false);
    for (slides) |slide| {
        try t.expect(!seen[@backingInt(slide.projection)]);
        seen[@backingInt(slide.projection)] = true;
        var out = Io.Writer.Allocating.init(t.allocator);
        defer out.deinit();
        try t.expect(try demo.next(&out.writer));
        try t.expect(std.mem.indexOf(u8, out.written(), slide.caption) != null);
        try t.expect(std.mem.endsWith(u8, out.written(), "cl\n"));
    }
    try t.expectEqual(@typeInfo(Kind).@"enum".field_names.len, slides.len);
}
