const std = @import("std");
pub const Point3 = struct { x: f64, y: f64, z: f64, w: f64 = 1 };
pub fn point(x: f64, y: f64, z: f64) Point3 {
    return .{ .x = x, .y = y, .z = z };
}
pub fn add3(a: Point3, b: Point3) Point3 {
    return point(a.x + b.x, a.y + b.y, a.z + b.z);
}
pub fn sub3(a: Point3, b: Point3) Point3 {
    return point(a.x - b.x, a.y - b.y, a.z - b.z);
}
pub fn neg3(a: Point3) Point3 {
    return point(-a.x, -a.y, -a.z);
}
pub fn mul3(a: Point3, b: f64) Point3 {
    return point(a.x * b, a.y * b, a.z * b);
}
pub fn div3(a: Point3, b: f64) Point3 {
    return point(a.x / b, a.y / b, a.z / b);
}
pub fn eqpt3(a: Point3, b: Point3) bool {
    return a.x == b.x and a.y == b.y and a.z == b.z;
}
pub fn closept3(a: Point3, b: Point3, eps: f64) bool {
    return 2 * dist3(a, b) < eps * (len3(a) + len3(b));
}
pub fn dot3(a: Point3, b: Point3) f64 {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}
pub fn cross3(a: Point3, b: Point3) Point3 {
    return point(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
}
pub fn len3(p: Point3) f64 {
    return @sqrt(dot3(p, p));
}
pub fn dist3(a: Point3, b: Point3) f64 {
    return len3(sub3(a, b));
}
pub fn unit3(a: Point3) Point3 {
    return div3(a, len3(a));
}
pub fn midpt3(a: Point3, b: Point3) Point3 {
    return mul3(add3(a, b), 0.5);
}
pub fn lerp3(a: Point3, b: Point3, t: f64) Point3 {
    return add3(a, mul3(sub3(b, a), t));
}
pub fn vdiv3(a: Point3, b: Point3) f64 {
    return dot3(a, b) / dot3(b, b);
}
pub fn vrem3(a: Point3, b: Point3) Point3 {
    return sub3(a, mul3(b, vdiv3(a, b)));
}
// Retain the reference expression, including its origin-relative result.
pub fn reflect3(p: Point3, p0: Point3, p1: Point3) Point3 {
    const a = sub3(p, p0);
    const b = sub3(p1, p0);
    return add3(a, mul3(b, 2 * dot3(a, b) / dot3(b, b)));
}
pub fn nearseg3(p0: Point3, p1: Point3, p: Point3) Point3 {
    const d = sub3(p1, p0);
    const n = dot3(d, sub3(p, p0));
    if (n <= 0) return p0;
    const den = dot3(d, d);
    if (n >= den) return p1;
    return add3(p0, mul3(d, n / den));
}
const small = 1e-8;
pub fn pldist3(p: Point3, p0: Point3, p1: Point3) f64 {
    const d = sub3(p1, p0);
    const e = sub3(p, p0);
    const dd = dot3(d, d);
    if (dd < small * small) return len3(e);
    const de = dot3(d, e);
    const square = dot3(e, e) - de * de / dd;
    return if (square < small * small) 0 else @sqrt(square);
}
pub fn pn2f3(p: Point3, n: Point3) Point3 {
    var plane = n;
    plane.w = -dot3(p, n);
    return plane;
}
pub fn ppp2f3(a: Point3, b: Point3, c: Point3) Point3 {
    return pn2f3(a, cross3(sub3(b, a), sub3(c, a)));
}
pub fn fff2p3(a: Point3, b: Point3, c: Point3) Point3 {
    const bc = cross3(b, c);
    const det = dot3(a, bc);
    if (@abs(det) < small) return .{ .x = 0, .y = 0, .z = 0, .w = 0 };
    return div3(add3(add3(mul3(bc, -a.w), mul3(cross3(c, a), -b.w)), mul3(cross3(a, b), -c.w)), det);
}
pub fn pdiv4(p: Point3) Point3 {
    return if (p.w == 0) p else div3(p, p.w);
}
pub fn add4(a: Point3, b: Point3) Point3 {
    var r = add3(a, b);
    r.w = a.w + b.w;
    return r;
}
pub fn sub4(a: Point3, b: Point3) Point3 {
    var r = sub3(a, b);
    r.w = a.w - b.w;
    return r;
}

pub const Matrix = [4][4]f64;
pub const identity: Matrix = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } };
pub fn ident(m: *Matrix) void {
    m.* = identity;
}
pub fn product(a: Matrix, b: Matrix) Matrix {
    var m: Matrix = undefined;
    for (0..4) |i| for (0..4) |j| {
        var x: f64 = 0;
        for (0..4) |k| x += a[i][k] * b[k][j];
        m[i][j] = x;
    };
    return m;
}
pub fn matmul(a: *Matrix, b: Matrix) void {
    a.* = product(a.*, b);
}
pub fn matmulr(a: *Matrix, b: Matrix) void {
    a.* = product(b, a.*);
}

fn minorDet(m: Matrix, row: usize, col: usize, reverse: bool) f64 {
    var minor: [3]Point3 = undefined;
    var j: usize = 0;
    for (m, 0..) |values, i| {
        if (i == row) continue;
        var v: [3]f64 = undefined;
        var k: usize = 0;
        for (values, 0..) |x, n| {
            if (n == col) continue;
            v[k] = x;
            k += 1;
        }
        minor[j] = point(v[0], v[1], v[2]);
        j += 1;
    }
    const normal = if (reverse) cross3(minor[2], minor[1]) else cross3(minor[1], minor[2]);
    return dot3(minor[0], normal);
}
pub fn determinant(m: Matrix) f64 {
    var d = m[0][0] * minorDet(m, 0, 0, false);
    for (1..4) |j| {
        const term = m[0][j] * minorDet(m, 0, j, false);
        d = if (j % 2 == 0) d + term else d - term;
    }
    return d;
}
pub fn adjoint(m: Matrix, out: *Matrix) void {
    // libgeometry expands the adjoint's minors down their first column.
    // Transpose before expansion to preserve rounding under cancellation.
    const columns = transpose(m);
    for (0..4) |i| for (0..4) |j| {
        // Reverse the differences inside odd cofactors to preserve signed zero.
        out[i][j] = minorDet(columns, i, j, (i + j) % 2 != 0);
    };
}
pub fn invertmat(m: Matrix, out: *Matrix) f64 {
    const d = determinant(m);
    adjoint(m, out);
    if (d != 0) for (out) |*row| {
        for (row) |*v| v.* *= 1 / d;
    };
    return d;
}

test "planes, intersections, degenerate segments and perspective division" {
    const p = point(1, 2, 3);
    const x = pn2f3(p, point(1, 0, 0));
    const y = pn2f3(p, point(0, 1, 0));
    const z = ppp2f3(p, point(2, 2, 3), point(1, 3, 3));
    try std.testing.expectEqual(p, fff2p3(x, y, z));
    try std.testing.expectEqual(0, fff2p3(x, x, z).w);
    try std.testing.expectEqual(p, nearseg3(p, p, point(9, 0, 0)));
    try std.testing.expectEqual(3, pldist3(p, point(0, 2, 0), point(1, 2, 0)));
    try std.testing.expectEqual(p, pdiv4(add4(p, p)));
}
test "invertmat retains the adjoint for singular matrices and supports aliasing" {
    var m = identity;
    m[0][3] = 3;
    m[2][2] = 2;
    const original = m;
    try std.testing.expectEqual(2, invertmat(m, &m));
    matmul(&m, original);
    try std.testing.expectEqual(identity, m);
    m[0][0] = 0;
    try std.testing.expectEqual(0, invertmat(m, &m));
    try std.testing.expectEqual(1, m[0][0]);
    try std.testing.expectEqual(0, m[1][1]);
}

pub const Quaternion = struct {
    r: f64,
    i: f64,
    j: f64,
    k: f64,
    pub const one = Quaternion{ .r = 1, .i = 0, .j = 0, .k = 0 };
    fn vector(q: Quaternion) Point3 {
        return point(q.i, q.j, q.k);
    }
    fn from(r: f64, p: Point3) Quaternion {
        return .{ .r = r, .i = p.x, .j = p.y, .k = p.z };
    }
    fn scaled(q: Quaternion, s: f64) Quaternion {
        return .from(q.r * s, mul3(q.vector(), s));
    }
    fn dot(q: Quaternion, b: Quaternion) f64 {
        return q.r * b.r + q.i * b.i + q.j * b.j + q.k * b.k;
    }
};
pub fn qadd(q: Quaternion, b: Quaternion) Quaternion {
    return .from(q.r + b.r, add3(q.vector(), b.vector()));
}
pub fn qsub(q: Quaternion, b: Quaternion) Quaternion {
    return .from(q.r - b.r, sub3(q.vector(), b.vector()));
}
pub fn qneg(q: Quaternion) Quaternion {
    return q.scaled(-1);
}
pub fn qmul(q: Quaternion, b: Quaternion) Quaternion {
    // Keep libgeometry's evaluation order when large terms cancel.
    return .{
        .r = q.r * b.r - q.i * b.i - q.j * b.j - q.k * b.k,
        .i = q.r * b.i + b.r * q.i + q.j * b.k - q.k * b.j,
        .j = q.r * b.j + b.r * q.j + q.k * b.i - q.i * b.k,
        .k = q.r * b.k + b.r * q.k + q.i * b.j - q.j * b.i,
    };
}
pub fn qlen(q: Quaternion) f64 {
    return @sqrt(q.dot(q));
}
pub fn qunit(q: Quaternion) Quaternion {
    const len = qlen(q);
    return .from(q.r / len, div3(q.vector(), len));
}
pub fn qinv(q: Quaternion) Quaternion {
    const norm = q.dot(q);
    return .from(q.r / norm, div3(neg3(q.vector()), norm));
}
pub fn qdiv(q: Quaternion, b: Quaternion) Quaternion {
    return qmul(q, qinv(b));
}
pub const p9qdiv = qdiv;
pub fn slerp(q: Quaternion, b: Quaternion, t: f64) Quaternion {
    const angle = std.math.acos(std.math.clamp(q.dot(b), -1, 1));
    const s = @sin(angle);
    if (s == 0) return if (angle < std.math.pi / 2.0) q else b;
    return qadd(q.scaled(@sin((1 - t) * angle) / s), b.scaled(@sin(t * angle) / s));
}
pub fn qmid(q: Quaternion, b: Quaternion) Quaternion {
    const sum = qadd(q, b);
    if (qlen(sum) < 1e-12) return .{ .r = b.i, .i = -b.r, .j = b.k, .k = -b.j };
    return qunit(sum);
}
pub fn qsqrt(q: Quaternion) Quaternion {
    return qmid(q, .one);
}

pub fn qtom(out: *Matrix, q: Quaternion) void {
    const v = [_]f64{ q.i, q.j, q.k };
    out.* = identity;
    for (0..3) |i| {
        const j = (i + 1) % 3;
        const k = (i + 2) % 3;
        out[i][i] = 1 - 2 * (v[j] * v[j] + v[k] * v[k]);
        out[i][j] = 2 * (v[i] * v[j] + q.r * v[k]);
        out[j][i] = 2 * (v[i] * v[j] - q.r * v[k]);
    }
}
pub fn mtoq(m: Matrix) Quaternion {
    const eps = 0x1p-56;
    const r2 = 0.25 * (1 + m[0][0] + m[1][1] + m[2][2]);
    if (r2 > eps) {
        const r = @sqrt(r2);
        return .from(r, div3(point(m[1][2] - m[2][1], m[2][0] - m[0][2], m[0][1] - m[1][0]), 4 * r));
    }
    const i_squared = -0.5 * (m[1][1] + m[2][2]);
    if (i_squared > eps) {
        const i = @sqrt(i_squared);
        return .from(0, point(i, m[0][1] / (2 * i), m[0][2] / (2 * i)));
    }
    const j2 = 0.5 * (1 - m[2][2]);
    if (j2 > eps) {
        const j = @sqrt(j2);
        return .from(0, point(0, j, m[1][2] / (2 * j)));
    }
    return .from(0, point(0, 0, 1));
}

pub const Space = struct { t: Matrix = identity, tinv: Matrix = identity, next: ?*Space = null };
pub fn pushmat(a: std.mem.Allocator, parent: ?*Space) !*Space {
    const child = try a.create(Space);
    child.* = if (parent) |p| p.* else .{};
    child.next = parent;
    return child;
}
pub fn popmat(a: std.mem.Allocator, top: ?*Space) ?*Space {
    const child = top orelse return null;
    const parent = child.next;
    a.destroy(child);
    return parent;
}
pub fn ixform(s: *Space, m: Matrix, inv: Matrix) void {
    matmul(&s.t, m);
    matmulr(&s.tinv, inv);
}
pub fn xform(s: *Space, m: Matrix) void {
    var inv: Matrix = undefined;
    if (invertmat(m, &inv) != 0) ixform(s, m, inv);
}
fn transpose(m: Matrix) Matrix {
    var result: Matrix = undefined;
    for (0..4) |i| for (0..4) |j| {
        result[j][i] = m[i][j];
    };
    return result;
}
pub fn radians(d: f64) f64 {
    return d * (std.math.pi / 180.0);
}
pub fn rot(s: *Space, degrees: f64, axis: usize) void {
    const i = (axis + 1) % 3;
    const j = (axis + 2) % 3;
    var m = identity;
    m[i][i] = @cos(radians(degrees));
    m[j][j] = m[i][i];
    m[j][i] = @sin(radians(degrees));
    m[i][j] = -m[j][i];
    ixform(s, m, transpose(m));
}
pub fn qrot(s: *Space, q: Quaternion) void {
    var m: Matrix = undefined;
    qtom(&m, q);
    ixform(s, m, transpose(m));
}
pub fn scale(s: *Space, x: f64, y: f64, z: f64) void {
    var m = identity;
    var inv = identity;
    for ([_]f64{ x, y, z }, 0..) |v, i| {
        m[i][i] = v;
        inv[i][i] = 1 / v;
    }
    ixform(s, m, inv);
}
pub fn move(s: *Space, x: f64, y: f64, z: f64) void {
    var m = identity;
    var inv = identity;
    for ([_]f64{ x, y, z }, 0..) |v, i| {
        m[i][3] = v;
        inv[i][3] = -v;
    }
    ixform(s, m, inv);
}
pub fn look(s: *Space, eye: Point3, target: Point3, top: Point3) void {
    const dir = unit3(sub3(target, eye));
    const up = unit3(vrem3(sub3(top, eye), dir));
    var m = identity;
    for ([_]Point3{ cross3(dir, up), dir, up }, 0..) |v, i| m[i] = .{ v.x, v.y, v.z, 0 };
    ixform(s, m, transpose(m));
    move(s, -eye.x, -eye.y, -eye.z);
}
pub fn persp(s: *Space, fov: f64, near: f64, far: f64) !void {
    if (near <= 0 or far <= near or fov <= 0 or fov >= 180) return error.BadPerspective;
    const z = 1 / @tan(radians(fov) / 2);
    const depth = (far + near) / (far - near);
    xform(s, .{ .{ z, 0, 0, 0 }, .{ 0, depth, 0, far * (1 - depth) }, .{ 0, 0, z, 0 }, .{ 0, 1, 0, 0 } });
}
pub fn viewport(s: *Space, lo: [2]f64, hi: [2]f64, aspect: f64) void {
    const size = 0.5 * @min((hi[0] - lo[0]) * aspect, hi[1] - lo[1]);
    xform(s, .{ .{ size, 0, 0, (lo[0] + hi[0]) / 2 }, .{ 0, 0, -size, (lo[1] + hi[1]) / 2 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 0, 1 } });
}
/// Apply the Plan 9 viewport transform to a draw rectangle.
pub fn viewportRect(s: *Space, r: draw.Rectangle, aspect: f64) void {
    viewport(s, .{ @floatFromInt(r.min.x), @floatFromInt(r.min.y) }, .{ @floatFromInt(r.max.x), @floatFromInt(r.max.y) }, aspect);
}
fn apply(m: Matrix, p: Point3) Point3 {
    var r: [4]f64 = undefined;
    for (m, 0..) |row, i| r[i] = row[0] * p.x + row[1] * p.y + row[2] * p.z + row[3] * p.w;
    return .{ .x = r[0], .y = r[1], .z = r[2], .w = r[3] };
}
pub fn xformpoint(p: Point3, to: ?*const Space, from: ?*const Space) Point3 {
    const q = if (from) |f| apply(f.t, p) else p;
    return if (to) |t| apply(t.tinv, q) else q;
}
pub fn xformpointd(p: Point3, to: ?*const Space, from: ?*const Space) Point3 {
    return pdiv4(xformpoint(p, to, from));
}
pub fn xformplane(p: Point3, to: ?*const Space, from: ?*const Space) Point3 {
    const q = if (from) |f| apply(transpose(f.tinv), p) else p;
    return if (to) |t| apply(transpose(t.t), q) else q;
}

test "quaternion interpolation and axis rotations follow Plan 9 sign conventions" {
    const q = Quaternion.from(0, point(0, 0, 1));
    const half = qsqrt(q);
    try std.testing.expectApproxEqAbs(1.0, qmul(half, half).k, 1e-12);
    try std.testing.expectApproxEqAbs(half.k, slerp(.one, q, 0.5).k, 1e-12);
    var m: Matrix = undefined;
    qtom(&m, half);
    try std.testing.expectApproxEqAbs(1.0, qdiv(mtoq(m), half).r, 1e-12);
    var s = Space{};
    qrot(&s, half);
    rot(&s, 90, 2);
    try std.testing.expectApproxEqAbs(1.0, s.t[0][0], 1e-12);
}
test "space stack, perspective, plane translation and viewport round trip" {
    var base = Space{};
    move(&base, 2, 0, 0);
    const a = std.testing.allocator;
    const top = try pushmat(a, &base);
    defer std.debug.assert(popmat(a, top) == &base);
    const plane = xformplane(pn2f3(point(1, 0, 0), point(1, 0, 0)), null, top);
    try std.testing.expectEqual(-3, plane.w);
    viewport(top, .{ 0, 0 }, .{ 640, 480 }, 1);
    try persp(top, 90, 1, 100);
    look(top, point(0, 0, 0), point(0, 1, 0), point(0, 0, 1));
    scale(top, 2, 1, 1);
    const p = point(1, 2, 3);
    const projected = xformpointd(p, null, top);
    try std.testing.expect(closept3(p, xformpointd(projected, top, null), 1e-10));
}

const draw = @import("draw.zig");
const Window = @import("window.zig").Window;

const Ball = struct {
    center: draw.Point,
    radius: f64,
    axis: ?Quaternion,

    fn project(b: Ball, m: Window.Mouse) Quaternion {
        const x = @as(f64, @floatFromInt(@as(i64, m.x) - b.center.x)) / b.radius;
        const y = @as(f64, @floatFromInt(@as(i64, m.y) - b.center.y)) / b.radius;
        const rr = x * x + y * y;
        var p = if (rr > 1) div3(point(x, y, 0), @sqrt(rr)) else point(x, y, @sqrt(1 - rr));
        if (b.axis) |axis| {
            const normal = axis.vector();
            p = sub3(p, mul3(normal, dot3(normal, p)));
            const len = len3(p);
            if (len != 0) p = div3(p, len);
        }
        return .from(0, p);
    }
};

/// Track a press through release using Window.event or an equivalent source.
/// The renderer's redraw(Quaternion) method presents the current orientation.
/// A unit axis constrains motion to the plane perpendicular to its vector.
pub fn qball(source: anytype, r: draw.Rectangle, mouse: *Window.Mouse, result: *Quaternion, renderer: anytype, axis: ?Quaternion) !void {
    const radius = @divTrunc(@min(draw.Dx(r), draw.Dy(r)), 2) - 4;
    if (radius <= 0) return error.SmallControl;
    const ball = Ball{
        .center = draw.divpt(draw.addpt(r.min, r.max), 2),
        .radius = @floatFromInt(radius),
        .axis = axis,
    };
    const start = ball.project(mouse.*);
    if (qlen(start) == 0) return error.DegenerateAxis;
    const down = qinv(start);
    const initial = result.*;
    while (true) switch (try source.event()) {
        .mouse => |m| {
            mouse.* = m;
            if (m.buttons == 0) return;
            const next = ball.project(m);
            result.* = qmul(initial, qmul(down, next));
            try renderer.redraw(result.*);
        },
        .expose => try renderer.redraw(result.*),
        .close => return error.WindowClosed,
        else => {},
    };
}

test "qball tracks a constrained drag relative to the initial rotation" {
    const r = draw.Rect(10, 20, 118, 168);
    const press = Window.Mouse{ .x = 64, .y = 94, .buttons = 1, .time = 0 };
    var mouse = press;
    var events = BallEvents{ .pending = &.{
        .{ .key = 'a' },
        .{ .mouse = .{ .x = 94, .y = 94, .buttons = 1, .time = 1 } },
        .expose,
        .{ .mouse = .{ .x = 124, .y = 154, .buttons = 1, .time = 2 } },
        .{ .mouse = .{ .x = 64, .y = 94, .buttons = 0, .time = 3 } },
        .close,
    } };
    var q = Quaternion.from(0, point(1, 0, 0));
    try qball(&events, r, &mouse, &q, &events, Quaternion.from(0, point(0, 1, 0)));
    try std.testing.expectEqual(3, events.n);
    try std.testing.expectEqual(events.frames[0], events.frames[1]);
    try std.testing.expectApproxEqAbs(0.8, events.frames[0].i, 1e-12);
    try std.testing.expectApproxEqAbs(-0.6, events.frames[0].k, 1e-12);
    try std.testing.expectApproxEqAbs(-1.0, q.k, 1e-12);
    try std.testing.expectEqual(0, mouse.buttons);
    try std.testing.expectError(error.WindowClosed, qball(&events, r, &mouse, &q, &events, null));
    try std.testing.expectError(error.SmallControl, qball(&events, draw.ZR, &mouse, &q, &events, null));
}

const BallEvents = struct {
    pending: []const Window.Event,
    frames: [3]Quaternion = undefined,
    n: usize = 0,
    fn event(self: *@This()) !Window.Event {
        const e = self.pending[0];
        self.pending = self.pending[1..];
        return e;
    }
    fn redraw(self: *@This(), orientation: Quaternion) !void {
        self.frames[self.n] = orientation;
        self.n += 1;
    }
};

test "qball redraws at the constraint pole and tracks through a chord" {
    var events = BallEvents{ .pending = &.{
        .{ .mouse = .{ .x = 30, .y = 30, .buttons = 1, .time = 1 } },
        .{ .mouse = .{ .x = 30, .y = 50, .buttons = 3, .time = 2 } },
        .{ .mouse = .{ .x = 60, .y = 60, .buttons = 0, .time = 3 } },
    } };
    var mouse = Window.Mouse{ .x = 40, .y = 30, .buttons = 1, .time = 0 };
    var q = Quaternion.one;
    try qball(&events, draw.Rect(0, 0, 60, 60), &mouse, &q, &events, Quaternion.from(0, point(0, 0, 1)));
    try std.testing.expectEqual(2, events.n);
    try std.testing.expectEqual(Quaternion.from(0, point(0, 0, 0)), events.frames[0]);
    try std.testing.expectEqual(Quaternion.from(0, point(0, 0, -1)), events.frames[1]);
    try std.testing.expectEqual(events.frames[1], q);
    try std.testing.expectEqual(0, mouse.buttons);
    try std.testing.expectEqual(draw.Pt(60, 60), draw.Pt(mouse.x, mouse.y));
}

test "libgeometry quaternion cancellation and direct component division" {
    const product_q = qmul(.from(1e16, point(1e16, 1, 1)), .from(1, point(1, 1, 1)));
    try std.testing.expectEqual(Quaternion.from(-2, point(2e16, 0, 2e16)), product_q);
    const unit = qunit(.from(1, point(1, 3, 2)));
    try std.testing.expectEqual(@as(f64, 0.7745966692414834), unit.j);
    // The reciprocal squared norm overflows while the quotient stays finite.
    const inverse = qinv(.from(1e-155, point(0, 0, 0)));
    try std.testing.expectApproxEqRel(1.0000000000000031e155, inverse.r, 1e-14);
    try std.testing.expectEqual(point(0, 0, 0), inverse.vector());
}

test "viewport rectangle and quaternion rotation on a child space" {
    const a = std.testing.allocator;
    const base = try pushmat(a, null);
    defer std.debug.assert(popmat(a, base) == null);
    viewportRect(base, draw.Rect(-12, 5, 89, 120), 0.75);
    const child = try pushmat(a, base);
    defer std.debug.assert(popmat(a, child) == base);
    qrot(child, .from(0.5, point(0.5, 0.5, 0.5)));
    const pixel = xformpoint(point(1, 2, 3), null, child);
    try std.testing.expectEqual(point(114.25, 24.625, 3), pixel);
    try std.testing.expect(closept3(point(2, 3, 1), xformpoint(pixel, base, null), 1e-14));
}

test "adjoint column expansion preserves inverse point and plane transforms" {
    // plan9port invertmat returns determinant 1 even though expanding the
    // upper left cofactor along its first row loses the final unit.
    const m = Matrix{
        .{ 0, 1, 0, 0 },
        .{ 1, 1e16, 0, 1 },
        .{ 0, 1, 1, 0 },
        .{ 0, 1, 1e16, -1 },
    };
    var inverse = m;
    try std.testing.expectEqual(1, invertmat(inverse, &inverse));
    try std.testing.expectEqual(Matrix{
        .{ -1, 1, -1e16, 1 },
        .{ 1, 0, 0, 0 },
        .{ -1, 0, 1, 0 },
        .{ -1e16, 0, 1e16, -1 },
    }, inverse);
    try std.testing.expect(!std.math.signbit(inverse[1][2]));
    var s = Space{};
    xform(&s, m);
    const p = Point3{ .x = 1, .y = 0, .z = 0, .w = 0 };
    try std.testing.expectEqual(Point3{ .x = -1, .y = 1, .z = -1, .w = -1e16 }, xformpoint(p, &s, null));
    try std.testing.expectEqual(point(-1, 1, -1e16), xformplane(p, null, &s));
}

test "perspective maps near and far planes and preserves points at infinity" {
    var s = Space{};
    try persp(&s, 90, 2, 10);
    // xformpointd maps the whole frustum without clipping to its bounds.
    for ([_]struct { f64, f64 }{ .{ -2, 4 }, .{ 2, -1 }, .{ 10, 1 }, .{ 12, 13.0 / 12.0 } }) |case| {
        const p = xformpointd(point(2, case[0], -4), null, &s);
        try std.testing.expectApproxEqAbs(case[1], p.y, 1e-14);
        try std.testing.expectEqual(1, p.w);
    }
    const infinity = xformpointd(point(2, 0, -4), null, &s);
    try std.testing.expectEqual(0, infinity.w);
    try std.testing.expectEqual(-5, infinity.y);
    try std.testing.expectApproxEqAbs(2, infinity.x, 1e-14);
    try std.testing.expectApproxEqAbs(-4, infinity.z, 1e-14);
    for ([_]struct { f64, f64, f64 }{ .{ 2, 0.4, 0.4 }, .{ 10, 2, -2 } }) |case| {
        const plane = xformplane(.{ .x = 0, .y = 1, .z = 0, .w = -case[0] }, null, &s);
        try std.testing.expectApproxEqAbs(case[1], plane.y, 1e-14);
        try std.testing.expectApproxEqAbs(case[2], plane.w, 1e-14);
    }
    const saved = s;
    try std.testing.expectError(error.BadPerspective, persp(&s, 180, 2, 10));
    try std.testing.expectError(error.BadPerspective, persp(&s, 90, 0, 10));
    try std.testing.expectError(error.BadPerspective, persp(&s, 90, 10, 10));
    try std.testing.expectEqual(saved, s);
}
