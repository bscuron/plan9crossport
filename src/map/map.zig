const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
const numeric = @import("../atof.zig");
const coord = @import("coordinates.zig");
const Place = coord.Place;
const Orientation = coord.Orientation;
const rad = coord.rad;
const pi: f64 = std.math.pi;
const conformal = @import("conformal.zig");
const projections = @import("projection.zig");
const Projection = projections.Projection;
const Point = projections.Point;
const Kind = projections.Kind;
const fuzz: f64 = 0.0001;
const earth = [4]f64{ -90, 90, -180, 180 };

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
fn option(s: Str) bool {
    return s.len >= 2 and s[0] == '-' and !std.ascii.isDigit(s[1]) and s[1] != '.';
}
fn number(s: Str) !f64 {
    const v = std.fmt.parseFloat(f64, s) catch return error.Argument;
    if (!std.math.isFinite(v)) return error.Argument;
    return v;
}
fn values(args: *Args, dest: []f64) !usize {
    var n: usize = 0;
    while (n < dest.len and args.len > 0 and !option(args.*[0])) : (n += 1) {
        dest[n] = numeric.atof(args.*[0]);
        if (!std.math.isFinite(dest[n])) return error.Argument;
        args.* = args.*[1..];
    }
    return n;
}

// Keep the clipping bounds separate from the survey range. In map.c
// radbds runs before windlim and before longitude ranges are unwrapped.
const Bounds = struct {
    south: f64,
    north: f64,
    west: f64,
    east: f64,
    wrap: enum { none, west, east },

    fn init(degrees: [4]f64, kind: enum { limits, window }) Bounds {
        return .{
            .south = degrees[0] * rad - fuzz,
            .north = degrees[1] * rad + fuzz,
            .west = degrees[2] * rad - fuzz,
            .east = degrees[3] * rad + fuzz,
            .wrap = if (kind == .window) .none else if (degrees[2] < -180) .west else if (degrees[3] > 180) .east else .none,
        };
    }

    fn contains(b: Bounds, g: Place) bool {
        if (g.lat.angle < b.south - fuzz or g.lat.angle > b.north + fuzz) return false;
        const lon = g.lon.angle;
        if (b.wrap == .west) return lon >= b.west + 2 * pi - fuzz or lon <= b.east + fuzz;
        if (b.wrap == .east) return lon >= b.west or lon <= b.east - 2 * pi + fuzz;
        return lon >= b.west - fuzz and lon <= b.east + fuzz;
    }
};

fn reduce(lon: f64) f64 {
    return if (lon > pi) lon - 2 * pi else if (lon < -pi) lon + 2 * pi else lon;
}

const File = struct {
    name: Str,
    color: Str,
    style: Str = "solid",
};

const Vertex = struct { x: f64, y: f64, move: bool };
const Symbol = std.ArrayList(Vertex);

const SymbolInput = struct {
    rest: Str,

    fn skip(input: *SymbolInput) void {
        input.rest = std.mem.trimStart(u8, input.rest, &std.ascii.whitespace);
    }

    fn word(input: *SymbolInput, limit: usize) Str {
        input.skip();
        const end = @min(limit, std.mem.findAny(u8, input.rest, &std.ascii.whitespace) orelse input.rest.len);
        const result = input.rest[0..end];
        input.rest = input.rest[end..];
        return result;
    }

    fn coordinate(input: *SymbolInput) !f64 {
        input.skip();
        const token = numeric.prefix(input.rest, false);
        const value = number(token) catch return error.SymbolSyntax;
        input.rest = input.rest[token.len..];
        return value;
    }
};

fn parseSymbols(m: *Map, path: Str) !void {
    const contents = Io.Dir.cwd().readFileAlloc(m.io, path, m.a, .unlimited) catch {
        std.debug.print("\r\ncannot open {s}\n", .{path});
        return error.Missing;
    };
    try parseSymbolData(m, contents);
}

fn parseSymbolData(m: *Map, contents: Str) !void {
    var input = SymbolInput{ .rest = contents };
    var range: f64 = 1;
    var name: ?Str = null;
    var vertices: Symbol = .empty;
    var count: usize = 0;
    var visible = true;
    var move = true;
    while (true) {
        input.skip();
        const cmd = if (input.rest.len == 0) 0 else input.rest[0];
        if (cmd == ':' or cmd == 'o' or cmd == 'c' or cmd == 0) {
            if (name) |key| {
                // putsym searches the first 19 entries in order, stopping
                // at the first empty symbol. A later duplicate cannot win.
                if (vertices.items.len == 0) visible = false;
                if (visible and !m.symbols.contains(key)) try m.symbols.put(m.a, key, vertices);
                count += 1;
                if (count == 19) return;
                name = null;
            }
            if (cmd == 0) return;
            if (cmd == ':') {
                input.rest = input.rest[1..];
                name = input.word(10);
                if (name.?.len == 0) return;
                vertices = .empty;
                move = true;
            } else {
                const end = std.mem.findScalar(u8, input.rest, '\n') orelse return;
                input.rest = input.rest[end + 1 ..];
            }
            continue;
        }
        if (cmd == 'r') {
            _ = input.word(input.rest.len);
            const xmin = try input.coordinate();
            const ymin = try input.coordinate();
            const xmax = try input.coordinate();
            const ymax = try input.coordinate();
            range = @max(xmax - xmin, ymax - ymin) / 2;
            if (range <= 0) return error.SymbolRange;
            continue;
        }
        if (name == null) return error.SymbolSyntax;
        if (cmd == 'm') {
            input.rest = input.rest[1..];
            move = true;
            continue;
        }
        if (cmd == 'v') input.rest = input.rest[1..];
        const x = try input.coordinate();
        const y = try input.coordinate();
        try vertices.append(m.a, .{ .x = x * 8192 / range, .y = y * 8192 / range, .move = move });
        move = false;
    }
}

const Map = struct {
    symbol_path: ?Str = null,
    symbols: std.StringHashMapUnmanaged(Symbol) = .empty,
    io: Io,
    a: Allocator,
    out: *Io.Writer,
    projection: Projection,
    orientation: Orientation = undefined,
    limits: [4]f64 = earth,
    rlimits: Bounds = undefined,
    rwindow: Bounds = undefined,
    window: [4]f64 = earth,
    survey: [4]f64 = earth,
    custom_survey: bool = false,
    grid: [3]f64 = .{ 10, 10, 2 },
    center: [3]f64 = @splat(0),
    position: [3]f64 = @splat(0),
    scale: f64 = 0,
    xcenter: f64 = 0,
    ycenter: f64 = 0,
    rotation: coord.Coordinate = undefined,
    flip: bool = false,
    reverse_sheet: bool = false,
    unbounded: bool = false,
    border: bool = true,
    cut: bool = false,
    long_lines: bool = false,
    dlat: f64 = 0,
    dlon: f64 = 0,
    delta: usize = 1,
    save_start: bool = false,
    save_end: bool = false,
    grid_color: Str = "z",
    edge_color: Str = "z",
    files: std.ArrayList(File) = .empty,
    tracks: std.ArrayList(File) = .empty,
    mapdir: Str = "",
    old: Place = std.mem.zeroes(Place),
    ox: i64 = 32767,
    oy: i64 = 32767,
    vertices: [20]Point = undefined,
    clip_edges: [20]struct { a: f64, b: f64, c: f64 } = undefined,
    vertex_count: usize = 0,

    fn options(m: *Map, env: *const std.process.Environ.Map, argv: Args) !void {
        var args = argv;
        var orientation = [3]f64{ 90, 0, 0 };
        var oriented = false;
        var color: Str = "z";
        var use_default = true;
        while (args.len > 0) {
            const flag = args[0];
            args = args[1..];
            if (!option(flag)) return error.Argument;
            switch (flag[1]) {
                'm', 't', 'u' => |op| {
                    if (op == 'm') use_default = false;
                    const files = if (op == 'm') &m.files else &m.tracks;
                    while (args.len != 0 and !option(args[0])) {
                        try files.append(m.a, .{ .name = args[0], .style = if (op == 'u') "dotdash" else "solid", .color = color });
                        args = args[1..];
                    }
                },
                'r' => m.flip = true,
                'x' => m.unbounded = true,
                'v' => {
                    if (m.projection.limb() == null) return error.InvalidLimb;
                    m.reverse_sheet = true;
                },
                'b' => {
                    m.border = false;
                    m.vertex_count = 0;
                    var pair: [2]f64 = undefined;
                    while (args.len >= 2 and try values(&args, &pair) == 2) {
                        if (m.vertex_count >= 19) return error.TooManyVertices;
                        m.vertices[m.vertex_count] = .{ .x = pair[0], .y = pair[1] };
                        m.vertex_count += 1;
                    }
                },
                's' => switch (if (flag.len > 2) flag[2] else 0) {
                    '1' => m.save_end = true,
                    0, '2' => m.save_start = true,
                    else => {},
                },
                'd' => {
                    if (args.len > 0 and !option(args[0])) {
                        const arg = std.mem.trimStart(u8, args[0], &std.ascii.whitespace);
                        var end: usize = @intFromBool(arg.len > 0 and (arg[0] == '-' or arg[0] == '+'));
                        while (end < arg.len and std.ascii.isDigit(arg[end])) end += 1;
                        m.delta = @abs(std.fmt.parseInt(i32, arg[0..end], 10) catch return error.Argument);
                        if (m.delta == 0) return error.Argument;
                        args = args[1..];
                    }
                },
                'y' => {
                    if (args.len == 0 or option(args[0])) continue;
                    m.symbol_path = args[0];
                    args = args[1..];
                },
                'C' => {
                    if (args.len != 0 and !option(args[0])) {
                        color = if (eq(args[0], "black")) "z" else args[0];
                        args = args[1..];
                    }
                },
                'g' => {
                    m.grid_color = color;
                    const n = try values(&args, &m.grid);
                    if (n == 0) m.grid[0] = 0;
                    if (n < 2) m.grid[1] = m.grid[0];
                },
                'o' => {
                    _ = try values(&args, &orientation);
                    oriented = true;
                },
                'l', 'w' => |opt| {
                    m.edge_color = color;
                    _ = try values(&args, if (opt == 'l') &m.limits else &m.window);
                },
                'k' => {
                    m.custom_survey = true;
                    _ = try values(&args, &m.survey);
                },
                'c' => {
                    _ = try values(&args, &m.center);
                },
                'p' => if (try values(&args, &m.position) != 3 or m.position[2] <= 0) return error.IncompletePosition,
                else => {},
            }
        }
        if (use_default) try m.files.append(m.a, .{ .name = env.get("MAP") orelse "world", .color = "z" });
        m.mapdir = env.get("MAPDIR") orelse try std.fs.path.join(m.a, &.{ env.get("PLAN9") orelse "", "map" });
        for ([_]*[4]f64{ &m.window, &m.limits, &m.survey }) |b| {
            b[0] = @max(-90, b[0]);
            b[1] = @min(90, b[1]);
            if (b == &m.limits) m.rlimits = .init(b.*, .limits);
            if (b == &m.window) m.rwindow = .init(b.*, .window);
            if (b[2] > b[3] and b != &m.window) b[3] += 360;
            if (b == &m.window and (b[2] > 180 or b[3] < -180)) return error.InvalidWindow;
            // Map windows can span multiple revolutions. Bound the arguments
            // before fixed-step floating point loops lose forward progress.
            if (b[1] <= b[0] or b[3] <= b[2] or @abs(b[2]) > 540 or b[3] - b[2] > 720)
                return if (b == &m.window) error.InvalidWindow else error.InvalidLimits;
        }
        var pole = orientation[0];
        if (pole > 90) pole = 180 - pole;
        if (pole < -90) pole = -180 - pole;
        if (@abs(pole) > 90) return error.InvalidOrientation;
        if ((m.projection.kind == .sp_mercator or m.projection.kind == .sp_albers) and @abs(orientation[0]) != 90) return error.Tilt;
        if (!oriented) orientation[2] = (m.limits[2] + m.limits[3]) / 2;
        m.orientation = .init(orientation[0], orientation[1], orientation[2]);
        const colat = 90 - m.window[0];
        m.limits[0] = @max(m.limits[0], pole - colat);
        m.limits[1] = @min(m.limits[1], pole + colat);
        if (m.limits[0] >= m.limits[1]) return error.InvalidLimits;
        if (!m.custom_survey) m.survey = m.limits;
        const bounds = if (m.custom_survey) m.survey else m.window;
        m.dlat = @min(m.limits[1] - m.limits[0], bounds[1] - bounds[0]) / 16;
        m.dlon = @min(m.limits[3] - m.limits[2], bounds[3] - bounds[2]) / 32;
        const coarse = @min(m.dlat, m.dlon);
        if (coarse < 1e-8 or m.grid[2] <= 0) return error.Argument;
        m.grid[0] = @abs(m.grid[0]);
        m.grid[1] = @abs(m.grid[1]);
        while (m.grid[2] > coarse / 2) m.grid[2] /= 2;
        for (m.grid) |distance| if (distance > 0 and distance < 1e-10) return error.Argument;
        m.rotation = .degrees(m.center[2]);
        if (m.projection.kind.cut()) {
            var lat = m.window[0];
            while (lat <= m.window[1]) : (lat += m.grid[2]) {
                const g = Place{ .lat = .degrees(lat), .lon = .radians(pi) };
                if (!m.rwindow.contains(g)) break;
                if (m.rlimits.contains(m.orientation.inverse().rotate(g))) {
                    m.cut = true;
                    break;
                }
            }
            m.long_lines = !m.cut;
        }
    }

    fn project(m: *const Map, g: Place, limb: bool) ?Point {
        var t = m.projection.project(g) orelse return null;
        if (!limb and t.back != m.reverse_sheet) return null;
        if (!std.math.isFinite(t.x) or !std.math.isFinite(t.y)) return null;
        if (m.flip) t.x = -t.x;
        return t;
    }

    fn sample(m: *const Map, lat: f64, lon: f64, purpose: enum { vertex, position }) ?Point {
        const g = m.orientation.rotate(.degrees(lat, lon));
        if (purpose == .vertex and !m.rwindow.contains(g)) {
            // normproj returns -1 without modifying the input vertex.
            return .{ .x = lat, .y = lon };
        }
        // Only the survey checks the requested sheet. A vertex or position
        // on the opposite sheet still has valid projected coordinates.
        return m.project(g, true);
    }

    fn prepare(m: *Map) !void {
        var xmin: f64 = 100;
        var xmax: f64 = -100;
        var ymin: f64 = 100;
        var ymax: f64 = -100;
        if (m.vertex_count == 0) {
            const step = @max(m.dlat, m.dlon);
            var previous: ?Point = .{ .x = 0, .y = 0 };
            var lat = m.survey[0];
            while (lat < m.survey[1] + step - fuzz) : (lat += step) {
                lat = @min(lat, m.survey[1]);
                var lon = m.survey[2];
                while (lon < m.survey[3] + step - fuzz) : (lon += step) {
                    const g = m.orientation.rotate(.degrees(lat, lon + if (lon < m.survey[3]) @as(f64, fuzz) else -fuzz));
                    // normproj signals the opposite sheet outside the
                    // window and leaves its last coordinates unchanged.
                    const outside = !m.custom_survey and !m.rwindow.contains(g);
                    if (!outside) previous = m.project(g, true);
                    const t = previous orelse continue;
                    if ((outside or t.back) != m.reverse_sheet) continue;
                    xmin = @min(xmin, t.x);
                    xmax = @max(xmax, t.x);
                    ymin = @min(ymin, t.y);
                    ymax = @max(ymax, t.y);
                }
            }
        } else {
            if (m.vertex_count < 2) return error.InvalidPolygon;
            for (m.vertices[0..m.vertex_count]) |*v| {
                v.* = m.sample(v.x, v.y, .vertex) orelse return error.InvisibleVertex;
                xmin = @min(xmin, v.x);
                xmax = @max(xmax, v.x);
                ymin = @min(ymin, v.y);
                ymax = @max(ymax, v.y);
            }
            if (m.vertex_count == 2) {
                m.vertices[2] = m.vertices[1];
                m.vertices[1].x = m.vertices[0].x;
                m.vertices[3] = .{ .x = m.vertices[2].x, .y = m.vertices[0].y };
                m.vertex_count = 4;
            }
            // The clipping test requires a convex polygon with no collinear
            // consecutive vertices. Validate after projecting the corners.
            var turn: f64 = 0;
            const n = m.vertex_count;
            for (m.vertices[0..n], 0..) |a, i| {
                const b = m.vertices[(i + 1) % n];
                const c = m.vertices[(i + 2) % n];
                const cross = (a.x - b.x) * (c.y - b.y) - (a.y - b.y) * (c.x - b.x);
                if (@abs(cross) <= fuzz or turn * cross < 0) return error.InvalidPolygon;
                turn = cross;
                const sign: f64 = if (turn < 0) 1 else -1;
                m.clip_edges[i] = .{
                    .a = sign * (b.y - a.y),
                    .b = sign * (a.x - b.x),
                    .c = sign * (a.x * b.y - a.y * b.x),
                };
            }
        }
        if (xmax <= xmin or ymax <= ymin) return error.EmptyMap;
        m.scale = 2 / @max(xmax - xmin, ymax - ymin);
        m.xcenter = (xmin + xmax) / 2;
        m.ycenter = (ymin + ymax) / 2;
        if (m.position[2] != 0) {
            const lat = m.position[0];
            const lon = m.position[1];
            const from = m.sample(lat - 0.5, lon, .position) orelse return error.InvalidPosition;
            const to = m.sample(lat + 0.5, lon, .position) orelse return error.InvalidPosition;
            const center = m.sample(lat, lon, .position) orelse return error.InvalidPosition;
            m.scale = 2 / (m.position[2] * std.math.hypot(to.x - from.x, to.y - from.y));
            m.xcenter = center.x;
            m.ycenter = center.y;
        }
        m.center[0] /= m.scale;
        m.center[1] /= m.scale;
        m.scale *= 8192 * 0.9;
    }

    const Pixel = struct { x: i64, y: i64 };

    fn clipped(m: *const Map, g: Place, limb: bool) ?Pixel {
        const t = m.project(g, limb) orelse return null;
        for (m.clip_edges[0..m.vertex_count]) |edge| {
            if (t.x * edge.a + t.y * edge.b - edge.c > 10 * fuzz) return null;
        }
        const x = t.x - m.xcenter;
        const y = t.y - m.ycenter;
        const px = @round((x * m.rotation.cos - y * m.rotation.sin + m.center[0]) * m.scale);
        const py = @round((x * m.rotation.sin + y * m.rotation.cos + m.center[1]) * m.scale);
        if (!(@abs(px) < 2147483648 and @abs(py) < 2147483648)) return null;
        return .{ .x = @intFromFloat(px), .y = @intFromFloat(py) };
    }

    fn pixel(m: *Map, g: Place, limb: bool, conn: u8) !u8 {
        const p = m.clipped(g, limb) orelse return 0;
        return m.emitPixel(p.x, p.y, conn);
    }

    fn emitPixel(m: *Map, ix: i64, iy: i64, conn: u8) !u8 {
        const distance = @abs(ix - m.ox) + @abs(iy - m.oy);
        if (!m.unbounded and (ix < -8192 or ix >= 8192 or iy < -8192 or iy >= 8192)) {
            m.ox = 32767;
            m.oy = 32767;
            return 0;
        }
        if (conn == 3) {} else if (conn == 0) try m.out.print("poi {d} {d}\n", .{ ix, iy }) else if (distance > if (m.long_lines) @as(u64, 32768) else 1024) {
            m.ox = 32767;
            m.oy = 32767;
            return 0;
        } else if (distance != 0) try m.out.print("v {d} {d}\n", .{ ix, iy });
        m.ox = ix;
        m.oy = iy;
        return if (distance <= 2) 2 else 1;
    }

    fn plot(m: *Map, place: Place, connected: u8, limb: bool) !u8 {
        if (!m.rlimits.contains(place)) return 0;
        var g = m.orientation.rotate(place);
        if (!m.rwindow.contains(g)) return 0;
        var conn = connected;
        var cuts: [3]f64 = .{ pi, 0, 0 };
        var count: usize = @intFromBool(m.cut);
        const tetra = m.projection.kind == .tetra;
        switch (m.projection.kind) {
            .guyou => count = if (g.lat.cos < 0.7071 or m.old.lat.cos < 0.7071) 2 else 1,
            .hex => if (g.lat.angle < -fuzz or m.old.lat.angle < -fuzz) {
                cuts = .{ -pi / 3, pi / 3, pi };
                count = 3;
            },
            .tetra => if (g.lat.sin <= -1.0 / @sqrt(3.0) and m.old.lat.sin <= -1.0 / @sqrt(3.0)) {
                cuts = .{ 0, pi, 0 };
                count = 2;
            },
            else => {},
        }
        for (cuts[0..count]) |seam| {
            var d1 = reduce(g.lon.angle - seam);
            var d2 = reduce(m.old.lon.angle - seam);
            const f1 = @abs(d1);
            const f2 = @abs(d2);
            if (f1 < fuzz) {
                d1 = if (d2 < 0) -fuzz / 2 else fuzz / 2;
                g.lon = .radians(reduce(seam + d1));
            }
            if (f2 < fuzz) {
                d2 = if (d1 < 0) -fuzz / 2 else fuzz / 2;
                m.old.lon = .radians(reduce(seam + d2));
                _ = try m.pixel(m.old, limb, 0);
            }
            if (f1 < fuzz and f2 < fuzz and conn != 0) {
                var drawn: u8 = 0;
                for (0..2) |_| {
                    g.lon = .radians(reduce(seam - reduce(g.lon.angle - seam)));
                    m.old.lon = .radians(reduce(seam - reduce(m.old.lon.angle - seam)));
                    if (!m.rlimits.contains(m.orientation.inverse().rotate(g))) continue;
                    // A seam is drawn on each sheet only if both endpoints
                    // on that sheet survive polygon clipping.
                    const current = m.clipped(g, false) orelse continue;
                    const prev = m.clipped(m.old, false) orelse continue;
                    _ = try m.emitPixel(prev.x, prev.y, 0);
                    _ = try m.emitPixel(current.x, current.y, 1);
                    drawn = 1;
                }
                m.old = g;
                return drawn;
            }
            if (!tetra and f1 <= pi * 2 / 3 and f2 <= pi * 2 / 3 and d1 * d2 < 0) {
                conn = 0;
                break;
            }
        }
        if (tetra) {
            const i = conformal.faces(g)[0];
            const j = conformal.faces(m.old)[0];
            if (i != j and i != 0 and j != 0) conn = 0;
        }
        m.old = g;
        return m.pixel(g, limb, conn);
    }

    fn gridPoint(m: *Map, lat: f64, lon: f64, invert: bool, conn: u8) !u8 {
        const g = Place.degrees(lat, lon);
        return m.plot(if (invert) m.orientation.inverse().rotate(g) else g, conn, false);
    }

    fn line(m: *Map, lat0: f64, lat1: f64, lon0: f64, lon1: f64, invert: bool) !void {
        const vertical = lat1 > lat0;
        const normal_step = @min(m.grid[2], if (vertical) m.dlat else m.dlon);
        var step = normal_step;
        var conn: u8 = 0;
        var x = if (vertical) lat0 else lon0;
        const end = if (vertical) lat1 else lon1;
        while (x <= end) : (x += step) {
            const previous = conn;
            conn = try m.gridPoint(if (vertical) x else lat0, if (vertical) lon0 else x, invert, conn);
            if (vertical and (m.projection.kind == .guyou or m.projection.kind == .tetra)) {
                const tetra = m.projection.kind == .tetra;
                const seam: f64 = if (tetra) 35.26438968 else 45;
                for ([_]f64{ -seam, seam }) |edge| if (x < edge and x + step > edge) {
                    if (tetra) _ = try m.gridPoint(edge - 0.001, lon0, invert, conn);
                    conn = try m.gridPoint(if (tetra) edge + 0.001 else edge, lon0, invert, if (tetra) 0 else conn);
                };
            }
            if (conn == 0 and previous != 0 and step > 0.05) {
                x -= step;
                step /= 2;
                conn = try m.gridPoint(if (vertical) x else lat0, if (vertical) lon0 else x, invert, conn);
            } else if (conn == 2) {
                step = normal_step;
                conn = 1;
            }
        }
        _ = try m.gridPoint(lat1, lon1, invert, conn);
    }

    fn edges(m: *Map, b: [4]f64, invert: bool) !void {
        const poles = m.projection.kind.poles();
        if (b[0] > -90 or (invert and poles & 1 != 0)) try m.line(b[0] + fuzz, b[0] + fuzz, b[2], b[3], invert);
        if (b[1] < 90 or (invert and poles & 2 != 0)) try m.line(b[1] - fuzz, b[1] - fuzz, b[2], b[3], invert);
        if (b[3] - b[2] < 360 or (invert and m.cut)) {
            try m.line(b[0], b[1], b[2] + fuzz, b[2] + fuzz, invert);
            try m.line(b[0], b[1], b[3] - fuzz, b[3] - fuzz, invert);
        }
    }

    fn frame(m: *Map) !void {
        const l = m.limits;
        if (!m.save_start) try m.out.writeAll("o\ne\n");
        try m.out.print("ra -8192 -8192 8192 8192\nco {s}\npe dotted\n", .{m.grid_color});
        if (m.grid[0] > 0) {
            var lat = @ceil(l[0] / m.grid[0]) * m.grid[0];
            while (lat <= l[1]) : (lat += m.grid[0]) try m.line(lat, lat, l[2], l[3], false);
        }
        if (m.grid[1] > 0) {
            var lon = @ceil(l[2] / m.grid[1]) * m.grid[1];
            while (lon <= l[3]) : (lon += m.grid[1]) try m.line(l[0], l[1], lon, lon, false);
        }
        try m.out.print("co {s}\npe solid\n", .{m.edge_color});
        if (m.border) {
            if (m.projection.limb()) |lat| {
                var conn: u8 = 0;
                var lon: f64 = -180;
                const step = @min(m.dlat, m.dlon) / 4;
                if (m.projection.kind == .homing) {
                    for ([_]f64{ -90, 90 }) |longitude| {
                        conn = 0;
                        var y: f64 = -90;
                        while (y <= 90) : (y += step) conn = try m.plot(m.orientation.inverse().rotate(.degrees(y, longitude)), conn, true);
                    }
                } else while (lon <= 180) : (lon += step) {
                    var y = lat;
                    if (m.projection.kind == .mecca) {
                        const a = m.projection.a;
                        if (@abs(a.sin) < 0.01) break;
                        y = std.math.atan(-@cos(lon * rad) / a.sin * a.cos) / rad;
                    }
                    conn = try m.plot(m.orientation.inverse().rotate(.degrees(y, lon)), conn, true);
                }
            }
            try m.edges(m.limits, false);
            try m.edges(m.window, true);
        }
    }

    fn symbol(m: *Map, label: Str, style: Str) !void {
        var parts = std.mem.tokenizeAny(u8, label[1..], " \t");
        const name = parts.next() orelse return;
        const scale = if (parts.next()) |s| number(s) catch 1 else 1;
        try m.out.writeAll("pe solid\n");
        if (m.symbols.get(name)) |vertices| {
            const x0 = m.ox;
            const y0 = m.oy;
            var dx: f64 = 0;
            var dy: f64 = scale;
            if (label[0] == ':' and !m.reverse_sheet) {
                const g = m.old;
                const base = m.project(g, false) orelse return;
                for ([_]f64{ 1, -1 }) |sign| {
                    var up = g;
                    up.lat = .radians(g.lat.angle + sign * rad / 2);
                    const next = m.project(up, false) orelse continue;
                    const x = (next.x - base.x) * sign;
                    const y = (next.y - base.y) * sign;
                    const length = std.math.hypot(x, y);
                    if (length == 0) continue;
                    const normalized = scale / length;
                    dx = x * normalized;
                    dy = y * normalized;
                    break;
                }
            }
            var conn: u8 = 0;
            for (vertices.items) |v| {
                const x = dy * v.x + dx * v.y;
                const y = dy * v.y - dx * v.x;
                if (!(@abs(x) < 2147483648 and @abs(y) < 2147483648)) return error.Argument;
                conn = try m.emitPixel(x0 + @as(i64, @intFromFloat(x)), y0 + @as(i64, @intFromFloat(y)), if (v.move) 0 else conn);
            }
        } else try m.out.print("t {s}\n", .{label});
        try m.out.print("pe {s}\n", .{style});
    }

    fn track(m: *Map, file: File) !void {
        const stdin = eq(file.name, "-");
        const input = if (stdin) Io.File.stdin() else Io.Dir.cwd().openFile(m.io, file.name, .{}) catch {
            std.debug.print("\r\ncan't find track {s}\n", .{file.name});
            return error.Missing;
        };
        defer if (!stdin) input.close(m.io);
        var buf: [8192]u8 = undefined;
        var reader = input.readerStreaming(m.io, &buf);
        try m.out.print("co {s}\npe {s}\n", .{ file.color, file.style });
        var conn: u8 = 0;
        const old = m.long_lines;
        m.long_lines = true;
        defer m.long_lines = old;
        var latitude: ?f64 = null;
        // fscanf reads across lines and leaves the first nonnumeric byte
        // for the label. Delay plotting until we know if this is a symbol.
        var pending: ?Place = null;
        while (try reader.interface.takeDelimiter('\n')) |text| {
            var rest = std.mem.trimStart(u8, text, &std.ascii.whitespace);
            while (rest.len > 0) {
                const symbol_label = rest[0] == ':' or rest[0] == '!';
                if (pending) |place| {
                    conn = try m.plot(place, if (conn == 0 and symbol_label) 3 else conn, false);
                    pending = null;
                }
                if (latitude == null and std.mem.findScalar(u8, "+-.0123456789", rest[0]) == null) {
                    if (conn != 0) {
                        if (symbol_label) {
                            try m.symbol(rest, file.style);
                        } else {
                            const label = rest[@intFromBool(rest[0] == '"')..];
                            const quote: Str = if (std.mem.startsWith(u8, label, " ")) "\"" else "";
                            try m.out.print("t {s}{s}{s}\n", .{ quote, label, quote });
                        }
                    }
                    conn = 0;
                    break;
                }
                const token = numeric.prefix(rest, false);
                const value = try number(token);
                if (latitude) |lat| {
                    pending = .degrees(lat, value);
                    latitude = null;
                } else latitude = value;
                rest = std.mem.trimStart(u8, rest[token.len..], &std.ascii.whitespace);
            }
        }
        if (pending) |place| _ = try m.plot(place, conn, false);
    }

    // Installed mapd probes each ten-degree patch at twice the grid
    // spacing before seeking to it, including for custom survey bounds.
    fn seeable(m: *const Map, i: i32, j: i32) bool {
        const step = 2 * m.grid[2];
        // For an extremely fine grid, sampling the entire patch costs
        // more than decoding it. Leave clipping to plot in that case.
        if (step < 0.01) return true;
        const south: f64 = @floatFromInt(i * 10);
        const west: f64 = @floatFromInt(j * 10);
        var lat = south;
        while (lat <= south + 10) : (lat += step) {
            var lon = west;
            while (lon <= west + 10) : (lon += step) {
                const g = m.orientation.rotate(.degrees(lat, lon));
                if (!m.rwindow.contains(g)) {
                    if (m.reverse_sheet) return true;
                } else if (m.project(g, false) != null) return true;
            }
        }
        return false;
    }

    fn data(m: *Map, file: File) !void {
        const cwd = Io.Dir.cwd();
        // A local map needs its matching .x. If either is missing, use
        // both files from MAPDIR to avoid mixing distinct data sets.
        const local_index = try std.mem.concat(m.a, u8, &.{ file.name, ".x" });
        const local = std.fs.path.isAbsolute(file.name) or
            ((cwd.access(m.io, file.name, .{ .read = true }) catch null) != null and (cwd.access(m.io, local_index, .{ .read = true }) catch null) != null);
        const name = if (local) file.name else try std.fs.path.join(m.a, &.{ m.mapdir, file.name });
        const index = if (local) local_index else try std.fs.path.join(m.a, &.{ m.mapdir, local_index });
        try m.out.print("co {s}\npe {s}\n", .{ file.color, file.style });
        const directory = cwd.readFileAlloc(m.io, index, m.a, .unlimited) catch {
            std.debug.print("\r\ncan't find map index {s}\n", .{index});
            return error.Missing;
        };
        const mapfile = cwd.openFile(m.io, name, .{}) catch {
            std.debug.print("\r\ncan't find map data {s}\n", .{name});
            return error.Missing;
        };
        defer mapfile.close(m.io);
        var buf: [8192]u8 = undefined;
        var reader = mapfile.reader(m.io, &buf);
        const input = &reader.interface;
        var offsets: [18][36]u64 = @splat(@splat(1));
        var words = std.mem.tokenizeAny(u8, directory, " \n\t\r");
        while (words.next()) |word| {
            const i = try std.fmt.parseInt(i32, word, 10);
            const j = try std.fmt.parseInt(i32, words.next() orelse return error.Argument, 10);
            const offset = try std.fmt.parseInt(u64, words.next() orelse return error.Argument, 10);
            if (i < -9 or i >= 9 or j < -18 or j >= 18) return error.Argument;
            offsets[@intCast(i + 9)][@intCast(j + 18)] = offset;
        }
        var lat: i32 = @intFromFloat(@floor(m.limits[0] / 10));
        while (@as(f64, @floatFromInt(lat * 10)) < m.limits[1]) : (lat += 1) {
            var lon: i32 = @intFromFloat(@floor(m.limits[2] / 10));
            while (@as(f64, @floatFromInt(lon * 10)) < m.limits[3]) : (lon += 1) {
                const j = @mod(lon + 18, 36) - 18;
                const pos = offsets[@intCast(lat + 9)][@intCast(j + 18)];
                if (pos % 2 != 0 or !m.seeable(lat, lon)) continue;
                try reader.seekTo(pos);
                while (true) {
                    input.fill(4) catch |err| if (err == error.EndOfStream) break else return err;
                    if (try input.takeByteSigned() != lat or try input.takeByteSigned() != j) break;
                    const count = try input.takeInt(i16, .little);
                    var x: i32 = 0;
                    var y: i32 = 0;
                    var conn: u8 = 0;
                    if (count < 0) {
                        x = 10 * @as(i32, try input.takeInt(i16, .little));
                        y = 10 * @as(i32, try input.takeInt(i16, .little));
                    }
                    for (0..@abs(count)) |k| {
                        if (count < 0) {
                            x += try input.takeByteSigned();
                            y += try input.takeByteSigned();
                        } else {
                            x = 10 * @as(i32, try input.takeInt(i16, .little));
                            y = 10 * @as(i32, try input.takeInt(i16, .little));
                        }
                        if (k % m.delta != 0 and k + 1 != @abs(count)) continue;
                        const g = Place{ .lat = .radians(1e-5 * @as(f64, @floatFromInt(x))), .lon = .radians(1e-5 * @as(f64, @floatFromInt(y))) };
                        conn = try m.plot(g, conn, false);
                        if (@abs(count) == 1) _ = try m.plot(g, conn, false);
                    }
                }
            }
        }
    }
};

pub fn draw(io: Io, a: Allocator, env: *const std.process.Environ.Map, args: Args, out: *Io.Writer) !void {
    if (args.len == 0) return error.MissingProjection;
    const kind = std.meta.stringToEnum(Kind, args[0]) orelse return error.UnknownProjection;
    var rest = args[1..];
    var params: [2]f64 = @splat(0);
    if (try values(&rest, params[0..kind.params()]) != kind.params()) return error.MissingParameters;
    var m = Map{ .a = a, .io = io, .out = out, .projection = try Projection.init(kind, params[0], params[1]) };
    try m.options(env, rest);
    try m.prepare();
    if (m.symbol_path) |path| try parseSymbols(&m, path);
    try m.frame();
    for (m.tracks.items) |file| try m.track(file);
    for (m.files.items) |file| try m.data(file);
    try m.out.writeAll("m 8192 -8192\n");
    if (!m.save_end) try m.out.writeAll("cl\n");
}

pub fn run(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, args: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    draw(io, arena.allocator(), env, args, out) catch |err| {
        if (err == error.WriteFailed) return err;
        if (err == error.UnknownProjection) {
            std.debug.print("projections:\n", .{});
            inline for (@typeInfo(Kind).@"enum".field_names) |name| {
                const n = comptime @field(Kind, name).params();
                std.debug.print(name ++ (if (n == 0) "" else if (n == 1) " p0" else " p0 p1") ++ "\n", .{});
            }
            return 1;
        }
        if (err == error.MissingParameters) {
            const kind = std.meta.stringToEnum(Kind, args[0]).?;
            std.debug.print("{s} needs {d} params\n", .{ args[0], kind.params() });
            return 1;
        }
        if (err != error.Missing) std.debug.print("map: \r\n{s}\n", .{switch (err) {
            error.MissingProjection => "usage: map projection params options",
            error.IncompletePosition => "incomplete positioning",
            error.SymbolSyntax => "-y file syntax error",
            error.SymbolRange => "bad ra command in -y file",
            error.InvalidPosition => "unreasonable position",
            error.InvalidLimb => "-v does not apply here",
            error.InvalidWindow => "unreasonable window",
            error.InvalidLimits => "unreasonable limits",
            error.InvalidOrientation => "unreasonable orientation",
            error.InvalidPolygon => "improper clipping polygon",
            error.InvisibleVertex => "invisible clipping vertex",
            error.TooManyVertices => "too many clipping vertices",
            error.Tilt => "can't tilt the spheroid",
            error.EmptyMap => "map seems to be empty",
            error.InvalidProjection => "unreasonable projection parameters",
            else => "error in arguments",
        }});
        return 1;
    };
    // The installed reference exits 1 even after successful rendering.
    return 1;
}

test "geographic limits wrap past the date line while windows clip directly" {
    const t = std.testing;
    const east = Bounds.init(.{ -30, 30, 140, 220 }, .limits);
    const west = Bounds.init(.{ -30, 30, -220, -140 }, .limits);
    const window = Bounds.init(.{ -30, 30, 140, 220 }, .window);
    for ([_]Bounds{ east, west }) |b| {
        try t.expect(b.contains(.degrees(5, 155)));
        try t.expect(b.contains(.degrees(-5, -155)));
        try t.expect(!b.contains(.degrees(5, 120)));
        try t.expect(!b.contains(.degrees(35, 155)));
    }
    try t.expect(!window.contains(.degrees(-5, -155)));
}

test "map symbols read compact plot coordinates and keep the first definition" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out = Io.Writer.fixed(&.{});
    var m = Map{ .a = arena.allocator(), .io = std.testing.io, .out = &out, .projection = try Projection.init(.mercator, 0, 0) };
    try parseSymbolData(&m, "o open\nra 0 0 16384 16384\n:a\nm0 0v1.25-25m 1 3\n:a\n2 2\ncl close\n");
    const points = m.symbols.get("a").?.items;
    try std.testing.expectEqual(3, points.len);
    try std.testing.expectEqual(Vertex{ .x = 1.25, .y = -25, .move = false }, points[1]);
    try std.testing.expect(points[2].move);
    try std.testing.expectError(error.SymbolRange, parseSymbolData(&m, "ra 0 0 0 0\n"));
    try std.testing.expectError(error.SymbolSyntax, parseSymbolData(&m, "v 1 2\n"));
}

test "mapd empty frame and save flags" {
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(1, try run(std.testing.io, gpa, &std.process.Environ.Map.init(gpa), &.{ "mercator", "-m", "-b", "-g" }, &out));
    try std.testing.expectEqualStrings("o\ne\nra -8192 -8192 8192 8192\nco z\npe dotted\nco z\npe solid\nm 8192 -8192\ncl\n", out.buffered());
}

const Feature = struct { prefix: Str, first: u16, last: u16 };
const features = [_]Feature{
    .{ .prefix = "riv", .first = 201, .last = 204 },
    .{ .prefix = "iriv", .first = 206, .last = 208 },
    .{ .prefix = "coast", .first = 101, .last = 104 },
    .{ .prefix = "shore", .first = 101, .last = 104 },
    .{ .prefix = "lake", .first = 101, .last = 104 },
    .{ .prefix = "ilake", .first = 106, .last = 107 },
    .{ .prefix = "ishore", .first = 106, .last = 107 },
    .{ .prefix = "reef", .first = 108, .last = 108 },
    .{ .prefix = "canal", .first = 210, .last = 212 },
    .{ .prefix = "glacier", .first = 115, .last = 115 },
    .{ .prefix = "state", .first = 401, .last = 401 },
    .{ .prefix = "province", .first = 401, .last = 401 },
    .{ .prefix = "countr", .first = 301, .last = 303 },
    .{ .prefix = "salt", .first = 109, .last = 110 },
    .{ .prefix = "ice", .first = 113, .last = 114 },
    .{ .prefix = "shel", .first = 113, .last = 114 },
};

pub fn wrapper(io: Io, gpa: Allocator, env: *const std.process.Environ.Map, argv: Args, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const requested = env.get("MAPDIR") orelse "";
    const dir = if (requested.len != 0) requested else try std.fs.path.join(a, &.{ env.get("PLAN9") orelse "", "map" });
    var args: std.ArrayList([:0]const u8) = .empty;
    var extra: std.ArrayList([:0]const u8) = .empty;
    var feature_mode = false;
    var selected = false;
    for (argv) |arg| {
        if (eq(arg, "-f")) {
            feature_mode = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-")) feature_mode = false;
        if (!feature_mode) {
            try args.append(a, arg);
            continue;
        }
        for (features) |feature| {
            if (!std.mem.startsWith(u8, arg, feature.prefix)) continue;
            const suffix = arg[arg.len - 1];
            const level = if (suffix >= '2' and suffix <= '4') suffix - '1' else 0;
            const first = if (feature.first == 101) @as(u16, 102) else feature.first;
            const last = @min(feature.first + level, feature.last);
            if (first > last) break;
            selected = true;
            for (first..last + 1) |n| {
                const path = try std.fs.path.join(a, &.{ dir, try std.fmt.allocPrint(a, "{d}", .{n}) });
                Io.Dir.cwd().access(io, path, .{ .read = true }) catch continue;
                try extra.append(a, try a.dupeSentinel(u8, path, 0));
            }
            break;
        } else {
            std.debug.print("map: unknown feature {s}\n", .{arg});
            return 1;
        }
    }
    if (selected) {
        try args.append(a, "-m");
        const path = try std.fs.path.join(a, &.{ dir, "101" });
        if (Io.Dir.cwd().access(io, path, .{ .read = true })) |_| try args.append(a, "101") else |_| {}
        try args.appendSlice(a, extra.items);
    }
    var vars = try env.clone(a);
    const configured: Str = vars.get("MAP") orelse "";
    if (configured.len == 0) try vars.put("MAP", "world");
    if (requested.len == 0) try vars.put("MAPDIR", dir);
    const program = env.get("MAPPROG") orelse "";
    if (program.len == 0) return run(io, gpa, &vars, args.items, out);
    // Pass the selected program and feature paths as distinct arguments.
    // In particular, do not interpret a path containing spaces as shell code.
    var command: std.ArrayList(Str) = .empty;
    try command.append(a, program);
    for (args.items) |arg| try command.append(a, arg);
    var child = try std.process.spawn(io, .{ .argv = command.items, .environ_map = &vars, .stdout = .pipe });
    errdefer child.kill(io);
    var buffer: [8192]u8 = undefined;
    var stream = child.stdout.?.readerStreaming(io, &buffer);
    _ = try stream.interface.streamRemaining(out);
    return switch (try child.wait(io)) {
        .exited => |status| status,
        else => 1,
    };
}

test "map resolves feature lists against MAPDIR" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("MAPDIR", "nonexistent");
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try std.testing.expectEqual(1, try wrapper(std.testing.io, gpa, &env, &.{ "mercator", "-f", "rivers3", "states", "-b", "-g" }, &out));
    try std.testing.expectEqualStrings("o\ne\nra -8192 -8192 8192 8192\nco z\npe dotted\nco z\npe solid\nm 8192 -8192\ncl\n", out.buffered());
}

test "map passes projection arguments and defaults to a selected MAPPROG" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const t = std.testing;
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("MAPPROG", "/bin/sh");
    try env.put("MAPDIR", "nonexistent map");
    try env.put("MAP", "");
    var buf: [128]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    const code = try wrapper(t.io, t.allocator, &env, &.{ "-c", "printf '%s\n' \"$MAP\" \"$MAPDIR\" \"$@\"; exit 7", "map", "mercator", "-f", "rivers3", "-t", "a b" }, &out);
    try t.expectEqual(7, code);
    try t.expectEqualStrings("world\nnonexistent map\nmercator\n-t\na b\n-m\n", out.buffered());
    try t.expectEqualStrings("", env.get("MAP").?);
}
