// Plan 9 draw/cmapcube.c: inspect the 256 system colors in RGB space.
const std = @import("std");
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const geo = @import("geometry.zig");
const window = @import("window.zig");
const Window = window.Window;
const Font = @import("font.zig").Font;

const Options = struct {
    hide: bool = false,
    background: ?u32 = null,

    fn parse(args: []const [:0]const u8) Options {
        var opts = Options{};
        for (args) |arg| {
            if (arg.len < 2 or arg[0] != '-' or std.mem.eql(u8, arg, "--")) break;
            for (arg[1..]) |flag| switch (flag) {
                'n' => opts.hide = true,
                'b' => opts.background = 0,
                'w' => opts.background = 0xffffff,
                else => {},
            };
        }
        return opts;
    }
};

const Vertex = struct {
    p: d.Point,
    z: f64,
    index: u8,

    fn farther(_: void, a: Vertex, b: Vertex) bool {
        return a.z > b.z;
    }
    fn square(v: Vertex) d.Rectangle {
        return d.rectaddpt(d.Rect(-3, -3, 4, 4), v.p);
    }
};

fn viewport(area: d.Rectangle) d.Rectangle {
    const size = @min(d.Dx(area), d.Dy(area));
    const p = d.divpt(d.subpt(d.addpt(area.min, area.max), d.Pt(size, size)), 2);
    return .{ .min = p, .max = d.addpt(p, d.Pt(size, size)) };
}

fn component(rgb: u32, shift: u5) f64 {
    return @as(f64, @floatFromInt((rgb >> shift) & 255)) / 255 - 0.5;
}

fn project(vertices: *[256]Vertex, view: d.Rectangle, q: geo.Quaternion) !void {
    var space = geo.Space{};
    geo.viewportRect(&space, view, 1);
    try geo.persp(&space, 30, 3, 7);
    geo.look(&space, geo.point(0, 0, -5), geo.point(0, 0, 0), geo.point(0, 1, 0));
    geo.qrot(&space, q);
    for (vertices, 0..) |*v, i| {
        const index: u8 = @intCast(i);
        const rgb = d.cmap2rgb(index);
        const world = geo.point(component(rgb, 16), component(rgb, 8), component(rgb, 0));
        const p = geo.xformpointd(world, null, &space);
        v.* = .{ .index = index, .p = d.Pt(@intFromFloat(p.x), @intFromFloat(p.y)), .z = p.z };
    }
}

fn hit(vertices: *const [256]Vertex, p: d.Point) ?u8 {
    // cmapcube scans the sorted list front to back, excluding slot zero.
    var i: usize = vertices.len;
    while (i > 1) {
        i -= 1;
        if (d.ptinrect(p, vertices[i].square())) return vertices[i].index;
    }
    return null;
}

fn label(buf: []u8, index: u8) ![]const u8 {
    const rgb = d.cmap2rgb(index);
    return std.fmt.bufPrint(buf, "index {d:>3} r {d:>3} g {d:>3} b {d:>3}", .{ index, rgb >> 16, (rgb >> 8) & 255, rgb & 255 });
}

const Cube = struct {
    win: *Window,
    font: *Font,
    screen: mem.Image,
    white: mem.Image,
    options: Options,
    view: d.Rectangle = d.ZR,
    vertices: [256]Vertex = undefined,
    orientation: geo.Quaternion = .one,
    previous: ?u8 = null,

    fn paint(c: *Cube, q: geo.Quaternion) !void {
        const screen = c.screen;
        screen.fill(0xff);
        c.view = d.ZR;
        var area = d.insetrect(screen.r, 3);
        area.min.y += c.font.height + 5;
        if (d.Dx(area) <= 0 or d.Dy(area) <= 0) return;
        const view = viewport(area);
        c.view = view;
        var canvas = screen;
        canvas.clipr = area;
        var y = area.min.y;
        while (y < area.max.y) : (y += 1) {
            var x = area.min.x;
            while (x < area.max.x) : (x += 1) {
                const pixel = c.options.background orelse if ((x - area.min.x + y - area.min.y) & 1 == 0) @as(u32, 0) else 0xffffff;
                screen.put(d.Pt(x, y), pixel);
            }
        }
        const radius = @divTrunc(d.Dx(view), 2);
        const center = d.addpt(view.min, d.Pt(radius, radius));
        try mem.memellipse(canvas, center, radius, radius, 1, c.white, d.ZP, .SoverD);
        try project(&c.vertices, view, q);
        const edges = [_][2]u8{
            .{ 0, 0x36 },    .{ 0x36, 0x32 }, .{ 0x32, 0x3f }, .{ 0x3f, 0 },
            .{ 0xf0, 0xf3 }, .{ 0xf3, 0xff }, .{ 0xff, 0xfc }, .{ 0xfc, 0xf0 },
            .{ 0, 0xf0 },    .{ 0x36, 0xf3 }, .{ 0x32, 0xff }, .{ 0x3f, 0xfc },
        };
        for (edges) |pair| try mem.memline(canvas, c.vertices[pair[0]].p, c.vertices[pair[1]].p, 0, 0, 0, c.white, d.ZP, .SoverD);
        std.mem.sort(Vertex, &c.vertices, {}, Vertex.farther);
        if (!c.options.hide) for (c.vertices) |v| {
            var square = v.square();
            if (!d.rectclip(&square, area)) continue;
            const rgb = d.cmap2rgb(v.index);
            y = square.min.y;
            while (y < square.max.y) : (y += 1) {
                var x = square.min.x;
                while (x < square.max.x) : (x += 1) screen.put(d.Pt(x, y), rgb);
            }
        };
        if (c.previous) |index| try c.drawLabel(index);
    }

    fn drawLabel(c: *Cube, index: u8) !void {
        var buf: [100]u8 = undefined;
        var p = d.Pt(2, 2);
        const clip = d.insetrect(c.screen.r, 3);
        for (try label(&buf, index)) |ch| {
            const g = try c.font.glyph(ch) orelse continue;
            g.render(c.screen, p, clip, 0xffffffff);
            p.x += g.advance;
        }
    }

    pub fn redraw(c: *Cube, q: geo.Quaternion) !void {
        try c.paint(q);
        try c.win.present(c.screen);
    }

    // Keep resize and expose events live inside qball's modal mouse loop.
    pub fn event(c: *Cube) !Window.Event {
        const e = try c.win.event();
        switch (e) {
            .ignored => if (c.win.takeResize()) |s| {
                const next = try mem.Image.init(c.screen.a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                c.screen.deinit();
                c.screen = next;
                c.previous = null;
                try c.redraw(c.orientation);
            },
            .expose => try c.win.present(c.screen),
            else => {},
        }
        return e;
    }

    fn loop(c: *Cube) !u8 {
        try c.redraw(c.orientation);
        var tracking: enum { idle, inspect, exit } = .idle;
        while (true) switch (try c.event()) {
            .close => return 0,
            .mouse => |mouse| {
                if (mouse.buttons == 0) {
                    if (tracking == .exit) return 0;
                    tracking = .idle;
                    continue;
                }
                if (tracking == .idle) {
                    if (mouse.buttons & 1 != 0) {
                        var m = mouse;
                        geo.qball(c, c.view, &m, &c.orientation, c, null) catch |err| switch (err) {
                            error.WindowClosed => return 0,
                            error.SmallControl => continue,
                            else => return err,
                        };
                        continue;
                    }
                    if (mouse.buttons & 2 != 0) tracking = .inspect else if (mouse.buttons & 4 != 0) tracking = .exit;
                }
                if (tracking == .inspect and d.Dx(c.view) > 0) {
                    const index = hit(&c.vertices, d.Pt(mouse.x, mouse.y)) orelse continue;
                    if (c.previous != index) {
                        c.previous = index;
                        try c.redraw(c.orientation);
                    }
                }
            },
            else => {},
        };
    }
};

pub fn run(io: std.Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, _: []const u8, args: []const [:0]const u8) !u8 {
    const dims = try window.initialSize(io, a, env);
    var win: Window = undefined;
    try win.openResizable(io, a, env, "cmapcube", dims.w, dims.h);
    defer win.close();
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var white = try mem.Image.init(a, d.Rect(0, 0, 1, 1), d.CMAP8);
    defer white.deinit();
    white.repl = true;
    white.clipr = d.Rect(-0x3fffffff, -0x3fffffff, 0x3fffffff, 0x3fffffff);
    white.fill(0xffffffff);
    var cube = Cube{ .win = &win, .font = &font, .white = white, .screen = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32), .options = Options.parse(args) };
    defer cube.screen.deinit();
    return cube.loop();
}

test "cmapcube preserves option order and stops on -- or operands" {
    const t = std.testing;
    try t.expectEqual(Options{}, Options.parse(&.{}));
    try t.expectEqual(Options{ .background = 0, .hide = true }, Options.parse(&.{ "-wnb", "--", "-w" }));
    try t.expectEqual(Options{ .background = 0xffffff }, Options.parse(&.{ "-b", "-xw", "operand", "-n" }));
}

test "cmapcube projects the red corner and picks the front of overlapping samples" {
    const t = std.testing;
    const view = viewport(d.Rect(3, 22, 517, 367));
    try t.expectEqual(d.Rect(87, 22, 432, 367), view);
    var vertices: [256]Vertex = undefined;
    try project(&vertices, view, .one);
    try t.expectEqual(d.Pt(187, 266), vertices[0xf0].p);
    std.mem.sort(Vertex, &vertices, {}, Vertex.farther);
    try t.expectEqual(0xf0, hit(&vertices, d.Pt(188, 266)).?);
    try t.expect(hit(&vertices, d.ZP) == null);
    var buf: [100]u8 = undefined;
    try t.expectEqualStrings("index 240 r 255 g   0 b   0", try label(&buf, 0xf0));
    vertices[0].p = d.ZP;
    try t.expect(hit(&vertices, d.ZP) == null);
    vertices[254].p = d.ZP;
    vertices[255].p = d.ZP;
    try t.expectEqual(vertices[255].index, hit(&vertices, d.Pt(3, 3)).?);
    try t.expect(hit(&vertices, d.Pt(4, 3)) == null);
}
