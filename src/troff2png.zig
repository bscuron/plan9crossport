// The original troff2png script pipes a 1000 x 1000 page through Ghostscript.
// Render the same troff positions directly, then crop the white margins.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Raster = @import("raster.zig").Raster;
const mem = @import("memdraw.zig");
const draw = @import("draw.zig");
const png = @import("png.zig");
fn write(a: Alloc, image: mem.Image, out: *Io.Writer, stamp: u32) !void {
    const bounds = try @import("crop.zig").bounds(image, 0xffffffff);
    var result = try mem.Image.init(a, bounds, draw.GREY8);
    defer result.deinit();
    var y = bounds.min.y;
    while (y < bounds.max.y) : (y += 1) {
        var x = bounds.min.x;
        while (x < bounds.max.x) : (x += 1) {
            const p = draw.Pt(x, y);
            result.put(p, image.pixel(p));
        }
    }
    try png.write(a, out, result, .{}, stamp);
}
pub fn run(io: Io, a: Alloc, env: *const std.process.Environ.Map, argv: []const [:0]const u8, out: *Io.Writer) !u8 {
    var page = try Raster.init(a, 1000, 1000, 144);
    defer page.deinit();
    var buf: [4096]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&buf);
    const args = try a.alloc([:0]const u8, argv.len + 1);
    defer a.free(args);
    args[0] = "-ms";
    @memcpy(args[1..], argv);
    const status = try @import("troff.zig").render(io, a, env, args, &discard.writer, false, &page);
    if (status != 0) return status;
    try write(a, page.image, out, @intCast(Io.Timestamp.now(io, .real).toSeconds()));
    return 0;
}
test "raster output crops white margins before PNG encoding" {
    const a = std.testing.allocator;
    var page = try Raster.init(a, 200, 100, 144);
    defer page.deinit();
    try page.glyph("A", "B", 10, 180, 200);
    var data = Io.Writer.Allocating.init(a);
    defer data.deinit();
    try write(a, page.image, &data.writer, 0);
    var image = try png.read(a, data.written(), .{ .chan = draw.RGB24 });
    defer image.deinit();
    try std.testing.expect(draw.Dx(image.r) > 8 and draw.Dx(image.r) < 20);
    try std.testing.expect(draw.Dy(image.r) > 8 and draw.Dy(image.r) < 20);
}
