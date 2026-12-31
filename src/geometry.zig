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

fn cofactor(m: Matrix, row: usize, col: usize) f64 {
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
    const d = dot3(minor[0], cross3(minor[1], minor[2]));
    return if ((row + col) % 2 == 0) d else -d;
}
pub fn determinant(m: Matrix) f64 {
    var d: f64 = 0;
    for (0..4) |j| d += m[0][j] * cofactor(m, 0, j);
    return d;
}
pub fn adjoint(m: Matrix, out: *Matrix) void {
    var result: Matrix = undefined;
    for (0..4) |i| for (0..4) |j| {
        result[j][i] = cofactor(m, i, j);
    };
    out.* = result;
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
