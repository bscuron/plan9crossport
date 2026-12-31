//! Plan 9 astro ephemeris. Angular quantities are in radians unless marked.
const std = @import("std");
const tables = @import("tables.zig");
pub const pi: f64 = std.math.pi;
pub const pipi = 2 * pi;
pub const radian: f64 = pi / 180;
pub const radsec: f64 = radian / 3600;
const converge = 1e-14;
const atan2 = std.math.atan2;
pub fn fmod(a: f64, b: f64) f64 {
    return a - @floor(a / b) * b;
}
pub fn pinorm(a: f64) f64 {
    if (@abs(a) <= pi) return a;
    return fmod(a + pi, pipi) - pi;
}
pub fn pyth(x: f64) f64 {
    return @sqrt(@max(0, 1 - x * x));
}
pub const names = [_][]const u8{ "The sun", "The moon", "The shadow", "Mercury", "Venus", "Mars", "Jupiter", "Saturn", "Uranus", "Neptune", "Pluto", "Comet" };
pub const Point = struct {
    ra: f64,
    decl2: f64,
    semi2: f64,
    az: f64,
    el: f64,
    mag: f64,
    pub fn dist(p: Point, q: Point) f64 {
        const a = @sin(p.decl2) * @sin(q.decl2) + @cos(p.decl2) * @cos(q.decl2) * @cos(p.ra - q.ra);
        return @abs(atan2(pyth(a), a)) / radsec;
    }
};
const Series = struct {
    fp: []const f64,
    cp: []const i8,
    fn sum(series: *Series, comptime cosine: bool, args: []const f64) f64 {
        var total: f64 = 0;
        while (true) {
            const amplitude = series.fp[0];
            series.fp = series.fp[1..];
            if (amplitude == 0) return total;
            var phase = series.fp[0];
            series.fp = series.fp[1..];
            for (args, 0..) |arg, i| phase += @as(f64, @floatFromInt(series.cp[i])) * arg;
            series.cp = series.cp[args.len..];
            total += amplitude * (if (cosine) @cos(phase) else @sin(phase));
        }
    }
};
pub const Model = struct {
    occult: bool = false,
    comet_epoch: f64 = 37332.4784,

    wlong: f64 = 0,
    awlong: f64 = 0,
    nlat: f64 = 0,
    elev: f64 = 0,
    obliq: f64 = 0,
    phi: f64 = 0,
    eps: f64 = 0,
    tobliq: f64 = 0,
    dphi: f64 = 0,
    deps: f64 = 0,
    eday: f64 = 0,
    capt: f64 = 0,
    capt2: f64 = 0,
    capt3: f64 = 0,
    gst: f64 = 0,
    deltat: f64 = 0,
    erad: f64 = 0,
    glat: f64 = 0,
    xms: f64 = 0,
    yms: f64 = 0,
    zms: f64 = 0,
    xdot: f64 = 0,
    ydot: f64 = 0,
    zdot: f64 = 0,
    ecc: f64 = 0,
    incl: f64 = 0,
    node: f64 = 0,
    argp: f64 = 0,
    mrad: f64 = 0,
    anom: f64 = 0,
    motion: f64 = 0,
    lambda: f64 = 0,
    beta: f64 = 0,
    rad: f64 = 0,
    mag: f64 = 0,
    semi: f64 = 0,
    alpha: f64 = 0,
    delta: f64 = 0,
    rp: f64 = 0,
    hp: f64 = 0,
    ra: f64 = 0,
    decl: f64 = 0,
    semi2: f64 = 0,
    lha: f64 = 0,
    decl2: f64 = 0,
    lmb2: f64 = 0,
    az: f64 = 0,
    el: f64 = 0,
    meday: f64 = 0,
    seday: f64 = 0,
    mhp: f64 = 0,
    salph: f64 = 0,
    sdelt: f64 = 0,
    srad: f64 = 0,
    k1: f64 = 0,
    k2: f64 = 0,
    k3: f64 = 0,
    k4: f64 = 0,
    mnom: f64 = 0,
    msun: f64 = 0,
    noded: f64 = 0,
    dmoon: f64 = 0,
    da: f64 = 0,
    dd: f64 = 0,
    px: f64 = 0,
    epoch: f64 = 0,

    pub fn point(self: *Model) Point {
        return .{ .ra = self.ra, .decl2 = self.decl2, .semi2 = self.semi2, .az = self.az, .el = self.el, .mag = self.mag };
    }
    pub fn position(self: *Model, obj: usize) Point {
        switch (obj) {
            0 => self.fsun(),
            1 => self.moon(),
            2 => self.shad(),
            3 => self.merc(),
            4 => self.venus(),
            5 => self.mars(),
            6 => self.jup(),
            7 => self.sat(),
            8 => self.outer(&tables.uran),
            9 => self.outer(&tables.nept),
            10 => self.outer(&tables.plut),
            11 => self.comet(),
            else => unreachable,
        }
        return self.point();
    }
    fn lunarTerm(self: *Model, comptime cosine: bool, coef: f64, i: f64, j: f64, k: f64, m: f64, angle: f64) f64 {
        const x = (i * self.mnom + j * self.msun + k * self.noded + m * self.dmoon + angle) * radian;
        var value = coef * (if (cosine) @cos(x) else @sin(x));
        for ([_]f64{ i, j, k }, [_]f64{ self.k1, self.k2, self.k3 }) |power, factor| {
            for (0..@as(usize, @intFromFloat(@abs(power)))) |_| value *= factor;
        }
        if (@mod(m, 2) != 0) value *= self.k4;
        return value;
    }

    pub fn init(self: *Model) void {
        self.glat = self.nlat - (692.74 * radsec) * @sin(2.0 * self.nlat) + (1.16 * radsec) * @sin(4.0 * self.nlat);
        self.erad = 0.99832707e0 + 0.00167644e0 * @cos(2.0 * self.nlat) - 0.352e-5 * @cos(4.0 * self.nlat) + 0.001e-5 * @cos(6.0 * self.nlat) + 0.1568e-6 * self.elev;
    }
    pub fn setime(self: *Model, d: f64) void {
        self.eday = d + self.deltat / 86400.0;
        self.wlong = self.awlong + 15.0 * self.deltat * radsec;

        self.capt = self.eday / 36524.220e0;
        self.capt2 = self.capt * self.capt;
        self.capt3 = self.capt * self.capt2;
        self.nutate();
        self.eday += 0.1;
        self.sun();
        self.srad = self.rad;
        const xm: f64 = self.rad * @cos(self.beta) * @cos(self.lambda);
        const ym: f64 = self.rad * @cos(self.beta) * @sin(self.lambda);
        const zm: f64 = self.rad * @sin(self.beta);
        self.eday -= 0.1;
        self.sun();
        self.xms = self.rad * @cos(self.beta) * @cos(self.lambda);
        self.yms = self.rad * @cos(self.beta) * @sin(self.lambda);
        self.zms = self.rad * @sin(self.beta);
        const x: f64 = 0.057756;
        self.xdot = x * (xm - self.xms);
        self.ydot = x * (ym - self.yms);
        self.zdot = x * (zm - self.zms);
    }
    pub fn fsun(self: *Model) void {
        self.beta = 0;
        self.rad = 0;
        self.lambda = 0;
        self.motion = 0;
        self.helio();
        self.geo();
        self.seday = self.eday;
        self.salph = self.alpha;
        self.sdelt = self.delta;
        self.mag = self.lmb2;
    }
    pub fn shad(self: *Model) void {
        if (self.seday != self.eday)
            self.fsun();
        if (self.meday != self.eday)
            self.moon();
        self.alpha = fmod(self.salph + pi, pipi);
        self.delta = -self.sdelt;
        self.hp = self.mhp;
        self.semi = 1.0183 * self.mhp / radsec - 969.85 / self.srad;
        self.geo();
    }
    pub fn helio(self: *Model) void {
        // uses lambda, beta, rad, motion
        // sets alpha, delta, rp

        // helio converts from ecliptic heliocentric coordinates
        // referred to the mean equinox of date
        // to equatorial geocentric coordinates referred to
        // the true equator and equinox

        // compute geocentric distance of object and
        // compute light-time correction (i.i. planetary aberration)

        var xmp: f64 = self.rad * @cos(self.beta) * @cos(self.lambda);
        var ymp: f64 = self.rad * @cos(self.beta) * @sin(self.lambda);
        var zmp: f64 = self.rad * @sin(self.beta);
        self.rp = @sqrt((xmp + self.xms) * (xmp + self.xms) +
            (ymp + self.yms) * (ymp + self.yms) +
            (zmp + self.zms) * (zmp + self.zms));
        self.lmb2 = self.lambda - 0.0057756e0 * self.rp * self.motion;

        xmp = self.rad * @cos(self.beta) * @cos(self.lmb2);
        ymp = self.rad * @cos(self.beta) * @sin(self.lmb2);
        zmp = self.rad * @sin(self.beta);

        // compute annual parallax from the position of the sun

        xmp += self.xms;
        ymp += self.yms;
        zmp += self.zms;
        self.rp = @sqrt(xmp * xmp + ymp * ymp + zmp * zmp);

        // compute annual (i.e. stellar) aberration
        // from the orbital velocity of the earth
        // (by an incorrect method)

        xmp -= self.xdot * self.rp;
        ymp -= self.ydot * self.rp;
        zmp -= self.zdot * self.rp;

        // perform the nutation and so convert from the mean
        // equator and equinox to the true

        self.lmb2 = atan2(ymp, xmp);
        const beta2: f64 = atan2(zmp, @sqrt(xmp * xmp + ymp * ymp));
        self.lmb2 += self.phi;

        // change to equatorial coordinates

        xmp = self.rp * @cos(self.lmb2) * @cos(beta2);
        ymp = self.rp * (@sin(self.lmb2) * @cos(beta2) * @cos(self.tobliq) - @sin(self.tobliq) * @sin(beta2));
        zmp = self.rp * (@sin(self.lmb2) * @cos(beta2) * @sin(self.tobliq) + @cos(self.tobliq) * @sin(beta2));

        self.alpha = atan2(ymp, xmp);
        self.delta = atan2(zmp, @sqrt(xmp * xmp + ymp * ymp));

        self.hp = 8.794e0 * radsec / self.rp;
        self.semi /= self.rp;
        if (self.rad > 0 and self.rad < 2.0e5)
            self.mag += 2.17 * @log(self.rad * self.rp);
    }
    pub fn geo(self: *Model) void {
        // uses alpha, delta, rp

        // sets ra, decl, lha, decl2, az, el

        // geo converts geocentric equatorial coordinates
        // to topocentric equatorial and topocentric horizon
        // coordinates.
        // All are (usually) referred to the true equator.

        // convert to local hour angle and declination

        self.lha = self.gst - self.alpha - self.wlong;
        self.decl = self.delta;

        // compute diurnal parallax (requires geocentric latitude)

        const sa: f64 = @cos(self.decl) * @sin(self.lha);
        const ca: f64 = @cos(self.decl) * @cos(self.lha) - self.erad * @cos(self.glat) * @sin(self.hp);
        const sd: f64 = @sin(self.decl) - self.erad * @sin(self.glat) * @sin(self.hp);

        self.lha = atan2(sa, ca);
        self.decl2 = atan2(sd, @sqrt(sa * sa + ca * ca));
        const f: f64 = @sqrt(sa * sa + ca * ca + sd * sd);
        self.semi2 = self.semi / f;
        self.ra = self.gst - self.lha - self.wlong;
        self.ra = pinorm(self.ra);

        // convert to horizon coordinates

        const sel: f64 = @sin(self.nlat) * @sin(self.decl2) + @cos(self.nlat) * @cos(self.decl2) * @cos(self.lha);
        self.el = atan2(sel, pyth(sel));
        const saz: f64 = @sin(self.lha) * @cos(self.decl2);
        const caz: f64 = @cos(self.nlat) * @sin(self.decl2) - @sin(self.nlat) * @cos(self.decl2) * @cos(self.lha);
        self.az = pi + atan2(saz, -caz);

        self.az /= radian;
        self.el /= radian;
    }
    pub fn nutate(self: *Model) void {
        // uses radian, radsec
        // sets phi, eps, dphi, deps, obliq, gst, tobliq

        // nutation of the equinoxes is a wobble of the pole
        // of the earths rotation whose magnitude is about
        // 9 seconds of arc and whose period is about 18.6 years.
        // it depends upon the pull of the sun and moon on the
        // equatorial bulge of the earth.
        // phi and eps are the two angles which specify the
        // true pole with respect to the mean pole.
        // all coeffieients are from Exp. Supp. pp.44-45

        var mnom: f64 = 296.104608 + 13.0649924465 * self.eday + 9.192e-3 * self.capt2 + 14.38e-6 * self.capt3;
        mnom *= radian;
        var msun: f64 = 358.475833 + 0.9856002669 * self.eday - 0.150e-3 * self.capt2 - 3.33e-6 * self.capt3;
        msun *= radian;
        var noded: f64 = 11.250889 + 13.2293504490 * self.eday - 3.211e-3 * self.capt2 - 0.33e-6 * self.capt3;
        noded *= radian;
        var dmoon: f64 = 350.737486 + 12.1907491914 * self.eday - 1.436e-3 * self.capt2 + 1.89e-6 * self.capt3;
        dmoon *= radian;
        self.node = 259.183275 - 0.0529539222 * self.eday + 2.078e-3 * self.capt2 + 2.22e-6 * self.capt3;
        self.node *= radian;

        // long period terms

        self.phi = 0.0;
        self.eps = 0.0;
        self.dphi = 0.0;
        self.deps = 0.0;

        var series = Series{ .fp = &tables.nutfp, .cp = &tables.nutcp };
        self.phi = -(17.2327 + 0.01737 * self.capt) * @sin(self.node);
        self.phi += series.sum(false, &.{ self.node, noded, dmoon, msun });

        self.eps = series.sum(true, &.{ self.node, noded, dmoon, msun });

        // short period terms

        self.dphi = series.sum(false, &.{ self.node, noded, mnom, dmoon });

        self.deps = series.sum(true, &.{ self.node, noded, mnom });

        self.phi = (self.phi + self.dphi) * radsec;
        self.eps = (self.eps + self.deps) * radsec;
        self.dphi *= radsec;
        self.deps *= radsec;

        self.obliq = 23.452294 - 0.0130125 * self.capt - 1.64e-6 * self.capt2 + 0.503e-6 * self.capt3;
        self.obliq *= radian;
        self.tobliq = self.obliq + self.eps;

        self.gst = 99.690983 + 360.9856473354 * self.eday + 0.000387 * self.capt2;
        self.gst -= 180.0;
        self.gst = fmod(self.gst, 360.0);
        if (self.gst < 0.0)
            self.gst += 360.0;
        self.gst *= radian;
        self.gst += self.phi * @cos(self.obliq);
    }
    pub fn sun(self: *Model) void {
        self.ecc = 0.01675104 - 4.180e-5 * self.capt - 1.26e-7 * self.capt2;
        self.incl = 0;
        self.node = 0;
        self.argp = 281.220833 + 0.0000470684 * self.eday + 0.000453 * self.capt2 + 0.000003 * self.capt3;
        self.mrad = 1;
        self.anom = 358.475845 + 0.9856002670 * self.eday - 0.000150 * self.capt2 - 0.000003 * self.capt3;
        self.motion = 0.9856473354;

        var dmoon: f64 = 350.737681 + 12.1907491914 * self.eday - 0.001436 * self.capt2;
        var gmoon: f64 = 11.250889 + 13.2293504490 * self.eday - 0.003212 * self.capt2;
        var mmoon: f64 = 296.104608 + 13.0649924465 * self.eday + 9.192e-3 * self.capt2;
        var mven: f64 = 212.448 + 1.602121635 * self.eday;
        var merth: f64 = 358.476 + 0.985600267 * self.eday;
        var mmars: f64 = 319.590 + 0.524024095 * self.eday;
        var mjup: f64 = 225.269 + 0.083082362 * self.eday;
        var msat: f64 = 175.593 + 0.033450794 * self.eday;

        dmoon = fmod(dmoon, 360.0) * radian;
        gmoon = fmod(gmoon, 360.0) * radian;
        mmoon = fmod(mmoon, 360.0) * radian;
        mven *= radian;
        merth *= radian;
        mmars *= radian;
        mjup *= radian;
        msat *= radian;

        var series = Series{ .fp = &tables.sunfp, .cp = &tables.suncp };
        self.anom += series.sum(true, &.{ mmars, merth, mven, mjup }) / 3600.0;
        self.anom += series.sum(false, &.{ mmars, merth, mven, mjup, 0.07884 * self.capt }) / 3600.0;

        self.incl *= radian;
        self.node *= radian;
        self.argp *= radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        // computation of elliptic orbit

        self.lambda = self.anom + self.argp;

        var pturbl: f64 = (6910.057 - 17.240 * self.capt - 0.052 * self.capt2) * @sin(self.anom) + (72.338 - 0.361 * self.capt) * @sin(2.0 * self.anom) + (1.054 - 0.001 * self.capt) * @sin(3.0 * self.anom) + 0.018 * @sin(4.0 * self.anom);

        self.lambda += pturbl * radsec;

        self.beta = 0.0;

        var lograd: f64 = (30.57e-6 - 0.15e-6 * self.capt) - (7274.12e-6 - 18.14e-6 * self.capt - 0.05e-6 * self.capt2) * @cos(self.anom) - (91.38e-6 - 0.46e-6 * self.capt) * @cos(2.0 * self.anom) - (1.45e-6 - 0.01e-6 * self.capt) * @cos(3.0 * self.anom) - 0.02e-6 * @cos(4.0 * self.anom);

        pturbl = series.sum(true, &.{ mmars, merth, mven, mjup, msat });
        pturbl += series.sum(false, &.{ dmoon, mmoon, merth }) + 0.9;
        pturbl *= radsec;

        var pturbb: f64 = series.sum(true, &.{ merth, mven, mjup });
        pturbb += series.sum(false, &.{ gmoon, mmoon, dmoon });
        pturbb *= radsec;

        var pturbr: f64 = series.sum(true, &.{ mmars, merth, mven, mjup, msat });
        pturbr += series.sum(true, &.{ dmoon, mmoon, merth });

        self.lambda += pturbl;
        if (self.lambda > pipi)
            self.lambda -= pipi;

        self.beta += pturbb;

        lograd = (lograd + pturbr) * 2.30258509;
        self.rad = 1 + lograd * (1 + lograd * (0.5 + lograd / 6));

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);

        self.semi = 961.182;
        if (self.occult)
            self.semi = 959.63;
        self.mag = -26.5;
    }
    pub fn moon(self: *Model) void {
        // the fundamental elements - all referred to the epoch of
        // Jan 0.5, 1900 and to the mean equinox of date.

        var dlong: f64 = 270.434164 + 13.1763965268 * self.eday - 0.001133 * self.capt2 + 2.0e-6 * self.capt3;
        self.argp = 334.329556 + 0.1114040803 * self.eday - 0.010325 * self.capt2 - 12.0e-6 * self.capt3;
        self.node = 259.183275 - 0.0529539222 * self.eday + 0.002078 * self.capt2 + 2.0e-6 * self.capt3;
        var lsun: f64 = 279.696678 + 0.9856473354 * self.eday + 0.000303 * self.capt2;
        var psun: f64 = 281.220833 + 0.0000470684 * self.eday + 0.000453 * self.capt2 + 3.0e-6 * self.capt3;

        dlong = fmod(dlong, 360.0);
        self.argp = fmod(self.argp, 360.0);
        self.node = fmod(self.node, 360.0);
        lsun = fmod(lsun, 360.0);
        psun = fmod(psun, 360.0);

        const eccm: f64 = 22639.550;
        const eccs: f64 = 0.01675104 - 0.00004180 * self.capt;
        self.incl = 18461.400;
        const cpe: f64 = 124.986;
        const chp: f64 = 3422.451;

        // some subsidiary elements - they are all longitudes
        // and they are referred to the epoch 1/0.5 1900 and
        // to the fixed mean equinox of 1850.0.0

        const v0: f64 = 342.069128 + 1.6021304820 * self.eday;
        var t0: f64 = 98.998753 + 0.9856091138 * self.eday;
        const m0: f64 = 293.049675 + 0.5240329445 * self.eday;
        var j0: f64 = 237.352319 + 0.0830912295 * self.eday;

        // the following are periodic corrections to the
        // fundamental elements and constants.
        // arg3 is the "Great Venus Inequality".

        var arg1: f64 = 41.1 + 20.2 * (self.capt + 0.5);
        var arg2: f64 = dlong - self.argp + 33.0 + 3.0 * t0 - 10.0 * v0 - 2.6 * (self.capt + 0.5);
        var arg3: f64 = dlong - self.argp + 151.1 + 16.0 * t0 - 18.0 * v0 - (self.capt + 0.5);
        var arg4: f64 = self.node;
        var arg5: f64 = self.node + 276.2 - 2.3 * (self.capt + 0.5);
        var arg6: f64 = 313.9 + 13.0 * t0 - 8.0 * v0;
        var arg7: f64 = dlong - self.argp + 112.0 + 29.0 * t0 - 26.0 * v0;
        var arg8: f64 = dlong + self.argp - 2.0 * lsun + 273.0 + 21.0 * t0 - 20.0 * v0;
        var arg9: f64 = self.node + 290.1 - 0.9 * (self.capt + 0.5);
        var arg10: f64 = 115.0 + 38.5 * (self.capt + 0.5);
        arg1 *= radian;
        arg2 *= radian;
        arg3 *= radian;
        arg4 *= radian;
        arg5 *= radian;
        arg6 *= radian;
        arg7 *= radian;
        arg8 *= radian;
        arg9 *= radian;
        arg10 *= radian;

        dlong +=
            (0.84 * @sin(arg1) + 0.31 * @sin(arg2) + 14.27 * @sin(arg3) + 7.261 * @sin(arg4) + 0.282 * @sin(arg5) + 0.237 * @sin(arg6) + 0.108 * @sin(arg7) + 0.126 * @sin(arg8)) / 3600.0;

        self.argp +=
            (-2.10 * @sin(arg1) - 0.118 * @sin(arg3) - 2.076 * @sin(arg4) - 0.840 * @sin(arg5) - 0.593 * @sin(arg6)) / 3600.0;

        self.node +=
            (0.63 * @sin(arg1) + 0.17 * @sin(arg3) + 95.96 * @sin(arg4) + 15.58 * @sin(arg5) + 1.86 * @sin(arg9)) / 3600.0;

        t0 +=
            (-6.40 * @sin(arg1) - 1.89 * @sin(arg6)) / 3600.0;

        psun +=
            (6.40 * @sin(arg1) + 1.89 * @sin(arg6)) / 3600.0;

        const dgamma: f64 = -4.318 * @cos(arg4) - 0.698 * @cos(arg5) - 0.083 * @cos(arg9);

        j0 +=
            0.33 * @sin(arg10);

        // the following factors account for the fact that the
        // eccentricity, solar eccentricity, inclination and
        // parallax used by Brown to make up his coefficients
        // are both wrong and out of date.  Brown did the same
        // thing in a different way.

        self.k1 = eccm / 22639.500;
        self.k2 = eccs / 0.01675104;
        self.k3 = 1.0 + 2.708e-6 + 0.000108008 * dgamma;
        self.k4 = cpe / 125.154;
        const k5: f64 = chp / 3422.700;

        // the principal arguments that are used to compute
        // perturbations are the following differences of the
        // fundamental elements.

        self.mnom = dlong - self.argp;
        self.msun = lsun - psun;
        self.noded = dlong - self.node;
        self.dmoon = dlong - lsun;

        // solar terms in longitude

        var lterms: f64 = 0.0;
        var mp: usize = 0;
        while (tables.moontab[mp][0] != 0) : (mp += 1) {
            const t = tables.moontab[mp];
            lterms += self.lunarTerm(false, t[0], t[1], t[2], t[3], t[4], 0);
        }
        mp += 1;

        // planetary terms in longitude

        lterms += self.lunarTerm(false, 0.822, 0, 0, 0, 0, t0 - v0);
        lterms += self.lunarTerm(false, 0.307, 0, 0, 0, 0, 2.0 * t0 - 2.0 * v0 + 179.8);
        lterms += self.lunarTerm(false, 0.348, 0, 0, 0, 0, 3.0 * t0 - 2.0 * v0 + 272.9);
        lterms += self.lunarTerm(false, 0.176, 0, 0, 0, 0, 4.0 * t0 - 3.0 * v0 + 271.7);
        lterms += self.lunarTerm(false, 0.092, 0, 0, 0, 0, 5.0 * t0 - 3.0 * v0 + 199.0);
        lterms += self.lunarTerm(false, 0.129, 1, 0, 0, 0, -t0 + v0 + 180.0);
        lterms += self.lunarTerm(false, 0.152, 1, 0, 0, 0, t0 - v0);
        lterms += self.lunarTerm(false, 0.127, 1, 0, 0, 0, 3.0 * t0 - 3.0 * v0 + 180.0);
        lterms += self.lunarTerm(false, 0.099, 0, 0, 0, 2, t0 - v0);
        lterms += self.lunarTerm(false, 0.136, 0, 0, 0, 2, 2.0 * t0 - 2.0 * v0 + 179.5);
        lterms += self.lunarTerm(false, 0.083, -1, 0, 0, 2, -4.0 * t0 + 4.0 * v0 + 180.0);
        lterms += self.lunarTerm(false, 0.662, -1, 0, 0, 2, -3.0 * t0 + 3.0 * v0 + 180.0);
        lterms += self.lunarTerm(false, 0.137, -1, 0, 0, 2, -2.0 * t0 + 2.0 * v0);
        lterms += self.lunarTerm(false, 0.133, -1, 0, 0, 2, t0 - v0);
        lterms += self.lunarTerm(false, 0.157, -1, 0, 0, 2, 2.0 * t0 - 2.0 * v0 + 179.6);
        lterms += self.lunarTerm(false, 0.079, -1, 0, 0, 2, -8.0 * t0 + 6.0 * v0 + 162.6);
        lterms += self.lunarTerm(false, 0.073, 2, 0, 0, -2, 3.0 * t0 - 3.0 * v0 + 180.0);
        lterms += self.lunarTerm(false, 0.643, 0, 0, 0, 0, -t0 + j0 + 178.8);
        lterms += self.lunarTerm(false, 0.187, 0, 0, 0, 0, -2.0 * t0 + 2.0 * j0 + 359.6);
        lterms += self.lunarTerm(false, 0.087, 0, 0, 0, 0, j0 + 289.9);
        lterms += self.lunarTerm(false, 0.165, 0, 0, 0, 0, -t0 + 2.0 * j0 + 241.5);
        lterms += self.lunarTerm(false, 0.144, 1, 0, 0, 0, t0 - j0 + 1.0);
        lterms += self.lunarTerm(false, 0.158, 1, 0, 0, 0, -t0 + j0 + 179.0);
        lterms += self.lunarTerm(false, 0.190, 1, 0, 0, 0, -2.0 * t0 + 2.0 * j0 + 180.0);
        lterms += self.lunarTerm(false, 0.096, 1, 0, 0, 0, -2.0 * t0 + 3.0 * j0 + 352.5);
        lterms += self.lunarTerm(false, 0.070, 0, 0, 0, 2, 2.0 * t0 - 2.0 * j0 + 180.0);
        lterms += self.lunarTerm(false, 0.167, 0, 0, 0, 2, -t0 + j0 + 178.5);
        lterms += self.lunarTerm(false, 0.085, 0, 0, 0, 2, -2.0 * t0 + 2.0 * j0 + 359.2);
        lterms += self.lunarTerm(false, 1.137, -1, 0, 0, 2, 2.0 * t0 - 2.0 * j0 + 180.3);
        lterms += self.lunarTerm(false, 0.211, -1, 0, 0, 2, -t0 + j0 + 178.4);
        lterms += self.lunarTerm(false, 0.089, -1, 0, 0, 2, -2.0 * t0 + 2.0 * j0 + 359.2);
        lterms += self.lunarTerm(false, 0.436, -1, 0, 0, 2, 2.0 * t0 - 3.0 * j0 + 7.5);
        lterms += self.lunarTerm(false, 0.240, 2, 0, 0, -2, -2.0 * t0 + 2.0 * j0 + 179.9);
        lterms += self.lunarTerm(false, 0.284, 2, 0, 0, -2, -2.0 * t0 + 3.0 * j0 + 172.5);
        lterms += self.lunarTerm(false, 0.195, 0, 0, 0, 0, -2.0 * t0 + 2.0 * m0 + 180.2);
        lterms += self.lunarTerm(false, 0.327, 0, 0, 0, 0, -t0 + 2.0 * m0 + 224.4);
        lterms += self.lunarTerm(false, 0.093, 0, 0, 0, 0, -2.0 * t0 + 4.0 * m0 + 244.8);
        lterms += self.lunarTerm(false, 0.073, 1, 0, 0, 0, -t0 + 2.0 * m0 + 223.3);
        lterms += self.lunarTerm(false, 0.074, 1, 0, 0, 0, t0 - 2.0 * m0 + 306.3);
        lterms += self.lunarTerm(false, 0.189, 0, 0, 0, 0, self.node + 180.0);

        // solar terms in latitude

        var sterms: f64 = 0;
        while (tables.moontab[mp][0] != 0) : (mp += 1) {
            const t = tables.moontab[mp];
            sterms += self.lunarTerm(false, t[0], t[1], t[2], t[3], t[4], 0);
        }
        mp += 1;

        var cterms: f64 = 0;
        while (tables.moontab[mp][0] != 0) : (mp += 1) {
            const t = tables.moontab[mp];
            cterms += self.lunarTerm(true, t[0], t[1], t[2], t[3], t[4], 0);
        }
        mp += 1;

        var nterms: f64 = 0;
        while (tables.moontab[mp][0] != 0) : (mp += 1) {
            const t = tables.moontab[mp];
            nterms += self.lunarTerm(false, t[0], t[1], t[2], t[3], t[4], 0);
        }
        mp += 1;

        // planetary terms in latitude

        const pterms: f64 =
            self.lunarTerm(false, 0.215, 0, 0, 0, 0, dlong);

        // solar terms in parallax

        var spterms: f64 = 3422.700;
        while (tables.moontab[mp][0] != 0) : (mp += 1) {
            const t = tables.moontab[mp];
            spterms += self.lunarTerm(true, t[0], t[1], t[2], t[3], t[4], 0);
        }

        // planetary terms in parallax

        //spterms = spterms;

        // computation of longitude

        self.lambda = (dlong + lterms / 3600.0) * radian;

        // computation of latitude

        const arglat: f64 = (self.noded + sterms / 3600.0) * radian;
        const gamma1: f64 = 18519.700 * self.k3;
        const gamma2: f64 = -6.241 * self.k3 * self.k3 * self.k3;
        const gamma3: f64 = 0.004 * self.k3 * self.k3 * self.k3 * self.k3 * self.k3;

        const k6: f64 = (gamma1 + cterms) / gamma1;

        self.beta = k6 * (gamma1 * @sin(arglat) + gamma2 * @sin(3.0 * arglat) + gamma3 * @sin(5.0 * arglat) + nterms) + pterms;
        if (self.occult)
            self.beta -= 0.6;
        self.beta *= radsec;

        // computation of parallax

        spterms = k5 * spterms * radsec;
        self.hp = spterms + (spterms * spterms * spterms) / 6.0;

        self.rad = self.hp / radsec;
        self.rp = 1.0;
        self.semi = 0.0799 + 0.272453 * (self.hp / radsec);
        if (self.dmoon < 0.0)
            self.dmoon += 360.0;
        self.mag = self.dmoon / 360.0;

        // change to equatorial coordinates

        self.lambda += self.phi;
        const obl2: f64 = self.obliq + self.eps;
        const xmp: f64 = self.rp * @cos(self.lambda) * @cos(self.beta);
        const ymp: f64 = self.rp * (@sin(self.lambda) * @cos(self.beta) * @cos(obl2) - @sin(obl2) * @sin(self.beta));
        const zmp: f64 = self.rp * (@sin(self.lambda) * @cos(self.beta) * @sin(obl2) + @cos(obl2) * @sin(self.beta));

        self.alpha = atan2(ymp, xmp);
        self.delta = atan2(zmp, @sqrt(xmp * xmp + ymp * ymp));
        self.meday = self.eday;
        self.mhp = self.hp;

        self.geo();
    }
    pub fn merc(self: *Model) void {
        self.ecc = 0.20561421 + 0.00002046 * self.capt - 0.03e-6 * self.capt2;
        self.incl = 7.0028806 + 0.0018608 * self.capt - 18.3e-6 * self.capt2;
        self.node = 47.145944 + 1.185208 * self.capt + 0.0001739 * self.capt2;
        self.argp = 75.899697 + 1.555490 * self.capt + 0.0002947 * self.capt2;
        self.mrad = 0.3870986;
        self.anom = 102.279381 + 4.0923344364 * self.eday + 6.7e-6 * self.capt2;
        self.motion = 4.0923770233;

        var q0: f64 = 102.28 + 4.092334429 * self.eday;
        var v0: f64 = 212.536 + 1.602126105 * self.eday;
        var t0: f64 = -1.45 + 0.985604737 * self.eday;
        var j0: f64 = 225.36 + 0.083086735 * self.eday;
        var s0: f64 = 175.68 + 0.033455441 * self.eday;

        q0 *= radian;
        v0 *= radian;
        t0 *= radian;
        j0 *= radian;
        s0 *= radian;

        self.incl *= radian;
        self.node *= radian;
        self.argp *= radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        var enom: f64 = self.anom + self.ecc * @sin(self.anom);
        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1.0 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }
        const vnom: f64 = 2.0 * atan2(@sqrt((1.0 + self.ecc) / (1.0 - self.ecc)) * @sin(enom / 2.0), @cos(enom / 2.0));
        self.rad = self.mrad * (1.0 - self.ecc * @cos(enom));

        var series = Series{ .fp = &tables.mercfp, .cp = &tables.merccp };
        var pturbl: f64 = series.sum(true, &.{ q0, -v0 });
        pturbl += series.sum(true, &.{ q0, -t0 });
        pturbl += series.sum(true, &.{ q0, -j0 });
        pturbl += series.sum(true, &.{ q0, -s0 });

        var pturbr: f64 = series.sum(true, &.{ q0, -v0 });
        pturbr += series.sum(true, &.{ q0, -t0 });
        pturbr += series.sum(true, &.{ q0, -j0 });

        // reduce to the ecliptic

        self.lambda = vnom + self.argp + pturbl * radsec;
        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd);
        self.beta = atan2(sl, pyth(sl));

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1.0 + lograd;

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);
        self.semi = 3.34;

        var lsun: f64 = 99.696678 + 0.9856473354 * self.eday;
        lsun *= radian;
        const elong: f64 = self.lambda - lsun;
        const ci: f64 = (self.rad - @cos(elong)) / @sqrt(1.0 + self.rad * self.rad - 2.0 * self.rad * @cos(elong));
        const dlong: f64 = atan2(pyth(ci), ci) / radian;
        self.mag = -0.003 + 0.01815 * dlong + 0.0001023 * dlong * dlong;

        self.helio();
        self.geo();
    }
    pub fn venus(self: *Model) void {
        // here are the mean orbital elements

        self.ecc = 0.00682069 - 0.00004774 * self.capt + 0.091e-6 * self.capt2;
        self.incl = 3.393631 + 0.0010058 * self.capt - 0.97e-6 * self.capt2;
        self.node = 75.779647 + 0.89985 * self.capt + 0.00041 * self.capt2;
        self.argp = 130.163833 + 1.408036 * self.capt - 0.0009763 * self.capt2;
        self.mrad = 0.7233316;
        self.anom = 212.603219 + 1.6021301540 * self.eday + 0.00128605 * self.capt2;
        self.motion = 1.6021687039;

        // mean anomalies of perturbing planets

        var v0: f64 = 212.60 + 1.602130154 * self.eday;
        var t0: f64 = 358.63 + 0.985608747 * self.eday;
        var m0: f64 = 319.74 + 0.524032490 * self.eday;
        var j0: f64 = 225.43 + 0.083090842 * self.eday;
        var s0: f64 = 175.8 + 0.033459258 * self.eday;

        v0 *= radian;
        t0 *= radian;
        m0 *= radian;
        j0 *= radian;
        s0 *= radian;

        self.incl *= radian;
        self.node *= radian;
        self.argp *= radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        // computation of long period terms affecting the mean anomaly

        self.anom +=
            (2.761 - 0.022 * self.capt) * radsec * @sin(13.0 * t0 - 8.0 * v0 + 43.83 * radian + 4.52 * radian * self.capt) + 0.268 * radsec * @cos(4.0 * m0 - 7.0 * t0 + 3.0 * v0) + 0.019 * radsec * @sin(4.0 * m0 - 7.0 * t0 + 3.0 * v0) - 0.208 * radsec * @sin(s0 + 1.4 * radian * self.capt);

        // computation of elliptic orbit

        var enom: f64 = self.anom + self.ecc * @sin(self.anom);
        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }
        const vnom: f64 = 2 * atan2(@sqrt((1 + self.ecc) / (1 - self.ecc)) * @sin(enom / 2), @cos(enom / 2));
        self.rad = self.mrad * (1 - self.ecc * @cos(enom));

        self.lambda = vnom + self.argp;

        // perturbations in longitude

        var series = Series{ .fp = &tables.venfp, .cp = &tables.vencp };
        var pturbl: f64 = series.sum(true, &.{ v0, t0, m0, j0 });
        pturbl *= radsec;

        // perturbations in latidude

        var pturbb: f64 = series.sum(true, &.{ v0, t0, j0 });
        pturbb *= radsec;

        // perturbations in log radius vector

        const pturbr: f64 = series.sum(true, &.{ v0, t0, m0, j0 });

        // reduction to the ecliptic

        self.lambda += pturbl;
        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd);
        self.beta = atan2(sl, pyth(sl)) + pturbb;

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1 + lograd;

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);

        // computation of magnitude

        var lsun: f64 = 99.696678 + 0.9856473354 * self.eday;
        lsun *= radian;
        const elong: f64 = self.lambda - lsun;
        const ci: f64 = (self.rad - @cos(elong)) / @sqrt(1 + self.rad * self.rad - 2 * self.rad * @cos(elong));
        const dlong: f64 = atan2(pyth(ci), ci) / radian;
        self.mag = -4 + 0.01322 * dlong + 0.0000004247 * dlong * dlong * dlong;

        self.semi = 8.41;

        self.helio();
        self.geo();
    }
    pub fn mars(self: *Model) void {
        self.ecc = 0.09331290 + 0.000092064 * self.capt;
        self.incl = 1.850333 - 6.75e-4 * self.capt;
        self.node = 48.786442 + 0.770992 * self.capt;
        self.argp = 334.218203 + 1.840758 * self.capt + 1.30e-4 * self.capt2;
        self.mrad = 1.5236915;
        self.anom = 319.529425 + 0.5240207666 * self.eday + 1.808e-4 * self.capt2;
        self.motion = 0.5240711638;

        self.incl = self.incl * radian;
        self.node = self.node * radian;
        self.argp = self.argp * radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        var enom: f64 = self.anom + self.ecc * @sin(self.anom);
        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1.0 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }
        const vnom: f64 = 2.0 * atan2(@sqrt((1.0 + self.ecc) / (1.0 - self.ecc)) * @sin(enom / 2.0), @cos(enom / 2.0));
        self.rad = self.mrad * (1.0 - self.ecc * @cos(enom));

        self.lambda = vnom + self.argp;
        const pturbl: f64 = 0.0;
        self.lambda = self.lambda + pturbl * radsec;
        const pturbb: f64 = 0.0;
        const pturbr: f64 = 0.0;

        // reduce to the ecliptic

        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd) + pturbb * radsec;
        self.beta = atan2(sl, pyth(sl));

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1.0 + lograd;

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);
        self.semi = 4.68;

        var lsun: f64 = 99.696678 + 0.9856473354 * self.eday;
        lsun *= radian;
        const elong: f64 = self.lambda - lsun;
        const ci: f64 = (self.rad - @cos(elong)) / @sqrt(1.0 + self.rad * self.rad - 2.0 * self.rad * @cos(elong));
        const dlong: f64 = atan2(pyth(ci), ci) / radian;
        self.mag = -1.30 + 0.01486 * dlong;

        self.helio();
        self.geo();
    }
    pub fn jup(self: *Model) void {
        self.ecc = 0.0483376 + 163.0e-6 * self.capt;
        self.incl = 1.308660 - 0.0055 * self.capt;
        self.node = 99.43785 + 1.011 * self.capt;
        self.argp = 12.71165 + 1.611 * self.capt;
        self.mrad = 5.202803;
        self.anom = 225.22165 + 0.0830912 * self.eday - 0.0484 * self.capt;
        self.motion = 299.1284 / 3600.0;

        self.incl *= radian;
        self.node *= radian;
        self.argp *= radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        var enom: f64 = self.anom + self.ecc * @sin(self.anom);
        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1.0 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }
        const vnom: f64 = 2.0 * atan2(@sqrt((1.0 + self.ecc) / (1.0 - self.ecc)) * @sin(enom / 2.0), @cos(enom / 2.0));
        self.rad = self.mrad * (1.0 - self.ecc * @cos(enom));

        self.lambda = vnom + self.argp;

        const pturbl: f64 = 0.0;

        self.lambda += pturbl * radsec;

        const pturbb: f64 = 0.0;

        const pturbr: f64 = 0.0;

        // reduce to the ecliptic

        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd) + pturbb * radsec;
        self.beta = atan2(sl, pyth(sl));

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1.0 + lograd;

        self.lambda += 555.0 * radsec;
        self.beta -= 51.0 * radsec;
        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);
        self.semi = 98.47;

        self.mag = -8.93;
        self.helio();
        self.geo();
    }
    pub fn sat(self: *Model) void {
        self.ecc = 0.0558900 - 0.000347 * self.capt;
        self.incl = 2.49256 - 0.0044 * self.capt;
        self.node = 112.78364 + 0.87306 * self.capt;
        self.argp = 91.08897 + 1.95917 * self.capt;
        self.mrad = 9.538843;
        self.anom = 175.47630 + 0.03345972 * self.eday - 0.56527 * self.capt;
        self.motion = 120.4550 / 3600.0;

        self.incl *= radian;
        self.node *= radian;
        self.argp *= radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        var enom: f64 = self.anom + self.ecc * @sin(self.anom);
        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1.0 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }
        const vnom: f64 = 2.0 * atan2(@sqrt((1.0 + self.ecc) / (1.0 - self.ecc)) * @sin(enom / 2.0), @cos(enom / 2.0));
        self.rad = self.mrad * (1.0 - self.ecc * @cos(enom));

        self.lambda = vnom + self.argp;
        const pturbl: f64 = 0.0;
        self.lambda += pturbl * radsec;
        const pturbb: f64 = 0.0;
        const pturbr: f64 = 0.0;

        // reduce to the ecliptic

        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd) + pturbb * radsec;
        self.beta = atan2(sl, pyth(sl));

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1.0 + lograd;

        self.lambda -= 1185.0 * radsec;
        self.beta -= 51.0 * radsec;

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);
        self.semi = 83.33;

        // here begins the computation of magnitude
        // first find the geocentric equatorial coordinates of Saturn

        var sd: f64 = self.rad * (@cos(self.beta) * @sin(self.lambda) * @sin(self.obliq) +
            @sin(self.beta) * @cos(self.obliq));
        var sa: f64 = self.rad * (@cos(self.beta) * @sin(self.lambda) * @cos(self.obliq) -
            @sin(self.beta) * @sin(self.obliq));
        var ca: f64 = self.rad * @cos(self.beta) * @cos(self.lambda);
        sd += self.zms;
        sa += self.yms;
        ca += self.xms;
        self.alpha = atan2(sa, ca);
        self.delta = atan2(sd, @sqrt(sa * sa + ca * ca));

        // here are the necessary elements of Saturn's rings
        // cf. Exp. Supp. p. 363ff.

        var capj: f64 = 6.9056 - 0.4322 * self.capt;
        var capn: f64 = 126.3615 + 3.9894 * self.capt + 0.2403 * self.capt2;
        var eye: f64 = 28.0743 - 0.0128 * self.capt;
        var comg: f64 = 168.1179 + 1.3936 * self.capt;
        var omg: f64 = 42.9236 - 2.7390 * self.capt - 0.2344 * self.capt2;

        capj *= radian;
        capn *= radian;
        eye *= radian;
        comg *= radian;
        omg *= radian;

        // now find saturnicentric ring-plane coords of the earth

        var sb: f64 = @sin(capj) * @cos(self.delta) * @sin(self.alpha - capn) -
            @cos(capj) * @sin(self.delta);
        var su: f64 = @cos(capj) * @cos(self.delta) * @sin(self.alpha - capn) +
            @sin(capj) * @sin(self.delta);
        var cu: f64 = @cos(self.delta) * @cos(self.alpha - capn);
        const u: f64 = atan2(su, cu);
        const b: f64 = atan2(sb, @sqrt(su * su + cu * cu));

        // and then the saturnicentric ring-plane coords of the sun

        su = @sin(eye) * @sin(self.beta) +
            @cos(eye) * @cos(self.beta) * @sin(self.lambda - comg);
        cu = @cos(self.beta) * @cos(self.lambda - comg);
        const up: f64 = atan2(su, cu);

        // at last, the magnitude

        sb = @sin(b);
        self.mag = -8.68 + 2.52 * @abs(up + omg - u) -
            2.60 * @abs(sb) + 1.25 * (sb * sb);

        self.helio();
        self.geo();
    }
    pub fn outer(self: *Model, elem: *const [13]f64) void {
        var cy: f64 = (self.eday - elem[0]) / 36525.0;
        // per julian century

        self.mrad = elem[1] + elem[1 + 6] * cy;
        self.ecc = elem[2] + elem[2 + 6] * cy;

        cy = cy / 3600;
        // arcsec/deg per julian century

        self.incl = elem[3] + elem[3 + 6] * cy;
        self.node = elem[4] + elem[4 + 6] * cy;
        self.argp = elem[5] + elem[5 + 6] * cy;

        self.anom = elem[6] + elem[6 + 6] * cy - self.argp;
        self.motion = elem[6 + 6] / 36525.0 / 3600;

        self.incl *= radian;
        self.node *= radian;
        self.argp *= radian;
        self.anom = fmod(self.anom, 360.0) * radian;

        var enom: f64 = self.anom + self.ecc * @sin(self.anom);
        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1.0 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }
        const vnom: f64 = 2.0 * atan2(@sqrt((1.0 + self.ecc) / (1.0 - self.ecc)) * @sin(enom / 2.0), @cos(enom / 2.0));
        self.rad = self.mrad * (1.0 - self.ecc * @cos(enom));

        self.lambda = vnom + self.argp;
        const pturbl: f64 = 0.0;
        self.lambda += pturbl * radsec;
        const pturbb: f64 = 0.0;
        const pturbr: f64 = 0.0;

        // reduce to the ecliptic

        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd) + pturbb * radsec;
        self.beta = atan2(sl, pyth(sl));

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1.0 + lograd;

        self.lambda -= 1185.0 * radsec;
        self.beta -= 51.0 * radsec;

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);
        self.semi = 83.33;

        // here begins the computation of magnitude
        // first find the geocentric equatorial coordinates of Saturn

        var sd: f64 = self.rad * (@cos(self.beta) * @sin(self.lambda) * @sin(self.obliq) +
            @sin(self.beta) * @cos(self.obliq));
        var sa: f64 = self.rad * (@cos(self.beta) * @sin(self.lambda) * @cos(self.obliq) -
            @sin(self.beta) * @sin(self.obliq));
        var ca: f64 = self.rad * @cos(self.beta) * @cos(self.lambda);
        sd += self.zms;
        sa += self.yms;
        ca += self.xms;
        self.alpha = atan2(sa, ca);
        self.delta = atan2(sd, @sqrt(sa * sa + ca * ca));

        // here are the necessary elements of Saturn's rings
        // cf. Exp. Supp. p. 363ff.

        var capj: f64 = 6.9056 - 0.4322 * self.capt;
        var capn: f64 = 126.3615 + 3.9894 * self.capt + 0.2403 * self.capt2;
        var eye: f64 = 28.0743 - 0.0128 * self.capt;
        var comg: f64 = 168.1179 + 1.3936 * self.capt;
        var omg: f64 = 42.9236 - 2.7390 * self.capt - 0.2344 * self.capt2;

        capj *= radian;
        capn *= radian;
        eye *= radian;
        comg *= radian;
        omg *= radian;

        // now find saturnicentric ring-plane coords of the earth

        var sb: f64 = @sin(capj) * @cos(self.delta) * @sin(self.alpha - capn) -
            @cos(capj) * @sin(self.delta);
        var su: f64 = @cos(capj) * @cos(self.delta) * @sin(self.alpha - capn) +
            @sin(capj) * @sin(self.delta);
        var cu: f64 = @cos(self.delta) * @cos(self.alpha - capn);
        const u: f64 = atan2(su, cu);
        const b: f64 = atan2(sb, @sqrt(su * su + cu * cu));

        // and then the saturnicentric ring-plane coords of the sun

        su = @sin(eye) * @sin(self.beta) +
            @cos(eye) * @cos(self.beta) * @sin(self.lambda - comg);
        cu = @cos(self.beta) * @cos(self.lambda - comg);
        const up: f64 = atan2(su, cu);

        // at last, the magnitude

        sb = @sin(b);
        self.mag = -8.68 + 2.52 * @abs(up + omg - u) -
            2.60 * @abs(sb) + 1.25 * (sb * sb);

        self.helio();
        self.geo();
    }
    pub fn comet(self: *Model) void {
        self.ecc = 0.990111;
        self.incl = 28.12106 * radian;
        self.node = (93.1206 + 0.4593) * radian;
        self.argp = (34.6666 + 93.1206 + 0.4066) * radian;
        self.mrad = 0.5070601 / (1 - self.ecc);
        self.motion = 0.01720209895 * @sqrt(1 / (self.mrad * self.mrad * self.mrad)) / radian;
        self.anom = (self.eday - ((self.comet_epoch + 2415020) - 2415020)) * self.motion * radian;
        var enom: f64 = self.anom + self.ecc * @sin(self.anom);

        for (0..100) |_| {
            const dele: f64 = (self.anom - enom + self.ecc * @sin(enom)) /
                (1 - self.ecc * @cos(enom));
            enom += dele;
            if (@abs(dele) <= converge) break;
        }

        const vnom: f64 = 2 * atan2(@sqrt((1 + self.ecc) / (1 - self.ecc)) * @sin(enom / 2), @cos(enom / 2));
        self.rad = self.mrad * (1 - self.ecc * @cos(enom));
        self.lambda = vnom + self.argp;
        const pturbl: f64 = 0;
        self.lambda += pturbl * radsec;
        const pturbb: f64 = 0;
        const pturbr: f64 = 0;

        // reduce to the ecliptic

        const nd: f64 = self.lambda - self.node;
        self.lambda = self.node + atan2(@sin(nd) * @cos(self.incl), @cos(nd));

        const sl: f64 = @sin(self.incl) * @sin(nd) + pturbb * radsec;
        self.beta = atan2(sl, @sqrt(1 - sl * sl));

        const lograd: f64 = pturbr * 2.30258509;
        self.rad *= 1 + lograd;

        self.motion *= radian * self.mrad * self.mrad / (self.rad * self.rad);
        self.semi = 0;

        self.mag = 5.47 + 6.1 / 2.303 * @log(self.rad);

        self.helio();
        self.geo();
    }
    pub fn star(self: *Model) void {
        // remove E-terms of aberration
        // except when finding catalog mean places

        self.alpha += (0.341 / (3600.0 * 15.0)) * @sin((self.alpha + 11.26) * 15.0 * radian) / @cos(self.delta * radian);
        self.delta += (0.341 / 3600.0) * @cos((self.alpha + 11.26) * 15.0 * radian) * @sin(self.delta * radian) - (0.029 / 3600.0) * @cos(self.delta * radian);

        // correct for proper motion

        const tau: f64 = (self.eday - self.epoch) / 365.24220;
        self.alpha += tau * self.da / 3600.0;
        self.delta += tau * self.dd / 3600.0;
        self.alpha *= 15.0 * radian;
        self.delta *= radian;

        // convert to rectangular coordinates merely for convenience

        var xm: f64 = @cos(self.delta) * @cos(self.alpha);
        var ym: f64 = @cos(self.delta) * @sin(self.alpha);
        var zm: f64 = @sin(self.delta);

        // convert mean places at epoch of startable to current
        // epoch (i.e. compute relevant precession)

        const capt0: f64 = (self.epoch - 18262.427) / 36524.220e0;
        const capt1: f64 = (self.eday - self.epoch) / 36524.220;
        const capt12: f64 = capt1 * capt1;
        const capt13: f64 = capt12 * capt1;

        const xx: f64 = -(0.00029696 + 26.0e-8 * capt0) * capt12 - 13.0e-8 * capt13;
        const yx: f64 = -(0.02234941 + 1355.0e-8 * capt0) * capt1 - 676.0e-8 * capt12 + 221.0e-8 * capt13;
        const zx: f64 = -(0.00971690 - 414.0e-8 * capt0) * capt1 + 207.0e-8 * capt12 + 96.0e-8 * capt13;
        const yy: f64 = -(0.00024975 + 30.0e-8 * capt0) * capt12 - 15.0e-8 * capt13;
        const zy: f64 = -(0.00010858 + 2.0e-8 * capt0) * capt12;
        const zz: f64 = -(0.00004721 - 4.0e-8 * capt0) * capt12;

        const dxm: f64 = xx * xm + yx * ym + zx * zm;
        const dym: f64 = -yx * xm + yy * ym + zy * zm;
        const dzm: f64 = -zx * xm + zy * ym + zz * zm;

        xm = xm + dxm;
        ym = ym + dym;
        zm = zm + dzm;

        // convert to mean ecliptic system of date

        self.alpha = atan2(ym, xm);
        self.delta = atan2(zm, @sqrt(xm * xm + ym * ym));
        const cl: f64 = @cos(self.delta) * @cos(self.alpha);
        const sl: f64 = @cos(self.delta) * @sin(self.alpha) * @cos(self.obliq) + @sin(self.delta) * @sin(self.obliq);
        const sb: f64 = -@cos(self.delta) * @sin(self.alpha) * @sin(self.obliq) + @sin(self.delta) * @cos(self.obliq);
        self.lambda = atan2(sl, cl);
        self.beta = atan2(sb, @sqrt(cl * cl + sl * sl));
        self.rad = 1.0e9;
        if (self.px != 0)
            self.rad = 20600 / self.px;
        self.motion = 0;
        self.semi = 0;

        self.helio();
        self.geo();
    }
};
test "all planets and lunar shadow" {
    var model = Model{ .nlat = 40 * radian, .awlong = 74 * radian, .deltat = 32.184 };
    model.init();
    model.setime(45389.25);
    const azimuths = [_]f64{ 207.4634, 208.1226, 27.4608, 203.3869, 220.8322, 234.7768, 149.3088, 233.7821, 146.1474, 226.2162, 251.7381, 245.6766 };
    for (0..names.len) |i| {
        const p = model.position(i);
        try std.testing.expectApproxEqAbs(azimuths[i], p.az, 0.00005);
        try std.testing.expect(p.az >= 0 and p.az <= 360 and @abs(p.el) <= 90);
    }
    model.star();
}
