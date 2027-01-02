//! Plan 9 astro daily event search. Time is measured in two-hour samples.
const std = @import("std");
const astro = @import("model.zig");
const Clock = @import("time.zig").Clock;
const Str = []const u8;
const names = astro.names;
const Point = astro.Point;
const count = 12;
const step = 1.0 / 12.0;
const Track = [count + 2]Point;
const Event = struct {
    time: f64,
    significant: bool,
    timed: bool,
    message: [128]u8 = undefined,
    len: usize = 0,
    // Several planet and moon announcements share the time zero.
    // Use the reference host's tie ordering when its libc is available.
    extern "c" fn qsort(base: *anyopaque, n: usize, width: usize, compare: *const fn (*const anyopaque, *const anyopaque) callconv(.c) c_int) void;
    fn compare(a: *const anyopaque, b: *const anyopaque) callconv(.c) c_int {
        const l: *const Event = @ptrCast(@alignCast(a));
        const r: *const Event = @ptrCast(@alignCast(b));
        return if (less({}, l.*, r.*)) -1 else if (less({}, r.*, l.*)) 1 else 0;
    }
    fn sort(events: []Event) void {
        if (@import("builtin").link_libc) {
            qsort(events.ptr, events.len, @sizeOf(Event), compare);
        } else std.mem.sort(Event, events, {}, less);
    }
    fn less(_: void, a: Event, b: Event) bool {
        if (a.significant != b.significant) return a.significant;
        return a.time < b.time;
    }
};
fn real(n: usize) f64 {
    return @floatFromInt(n);
}
fn horizon(track: *const Track, elevation: f64, rising: bool) f64 {
    for (0..count) |i| {
        const a = track[i].el;
        const b = track[i + 1].el;
        if ((a <= elevation) == rising and (b > elevation) == rising) return real(i) + (elevation - a) / (b - a);
    }
    return -1;
}
fn crossing(track: *const Track, value: f64, season: bool, fall: bool) f64 {
    var last: f64 = 0;
    for (track[0 .. count + 1], 0..) |p, i| {
        var d = if (season) p.ra else p.mag;
        if (fall) d = astro.pinorm(d - astro.pi);
        if (i > 0 and value >= last and value < d) return real(i) - (value - d) / (last - d);
        last = d;
    }
    return -1;
}
fn extremum(a: *const Track, b: *const Track, minimum: bool) ?usize {
    var before: f64 = 0;
    var last: f64 = 0;
    for (0..count + @as(usize, if (minimum) 2 else 1)) |i| {
        const d = a[i].dist(b[i]);
        if (i >= 2 and (if (minimum) last <= before and last <= d else last >= before and last >= d)) return i - 2;
        before = last;
        last = d;
    }
    return null;
}
// Interpolate right ascension across the +/- pi discontinuity.
const Orbit = struct {
    a: Point,
    b: Point,
    c: Point,
    fn init(p: *const [3]Point) Orbit {
        var o = Orbit{ .a = p[0], .b = p[1], .c = p[2] };
        inline for (.{ "ra", "decl2", "semi2", "el" }, 0..) |field, i| {
            const first = @field(p[1], field) - @field(p[0], field);
            const second = @field(p[0], field) + @field(p[2], field) - 2 * @field(p[1], field);
            @field(o.b, field) = if (i < 2) astro.pinorm(first) else first;
            @field(o.c, field) = (if (i < 2) astro.pinorm(second) else second) / 2;
        }
        return o;
    }
    fn at(o: Orbit, x: f64) Point {
        var p = o.a;
        inline for (.{ "ra", "decl2", "semi2", "el" }) |field| {
            @field(p, field) += x * @field(o.b, field);
            @field(p, field) += x * (x - 1) * @field(o.c, field);
        }
        return p;
    }
};
const Minimum = struct { x: f64, i: usize, radius: f64, inner: f64 };
fn closest(a: Orbit, b: Orbit, margin: f64) ?Minimum {
    var x: f64 = 0;
    var d1: f64 = 0;
    var d2: f64 = 0;
    for (0..241) |i| {
        const p = a.at(x);
        const q = b.at(x);
        const d = p.dist(q);
        if (i >= 2 and d2 <= d1 and d2 <= d) {
            const r = p.semi2 + q.semi2;
            if (d2 > r + margin) return null;
            return .{ .x = x, .i = i - 1, .radius = r, .inner = @abs(p.semi2 - q.semi2) };
        }
        d1 = d2;
        d2 = d;
        x += 1.0 / 120.0;
    }
    return null;
}
const Contact = struct { time: f64 = -1, el: f64 = 0 };
const Contacts = [4]Contact;
const showers = [_]struct { f64, Str }{
    .{ -1.3572, "Quadrantid" }, .{ 0.7620, "Eta aquarid" }, .{ 1.5497, "Ophiuchid" }, .{ 2.1324, "Capricornid" }, .{ 2.1991, "Delta aquarid" }, .{ 2.2158, "Pisces australid" }, .{ 2.4331, "Perseid" }, .{ -2.6578, "Orionid" }, .{ -1.8678, "Phoenicid" }, .{ -1.7260, "Geminid" },
};
pub const Events = struct {
    day: f64,
    m: *astro.Model,
    tracks: [names.len + 1]Track = undefined,
    list: [100]Event = undefined,
    n: usize = 0,
    fn add(self: *Events, t: f64, timed: bool, significant: bool, comptime format: Str, args: anytype) void {
        if (t < 0) return;
        if (self.n == self.list.len) {
            std.debug.print("too many events\n", .{});
            return;
        }
        const e = &self.list[self.n];
        e.* = .{ .time = t, .timed = timed, .significant = significant };
        e.len = (std.fmt.bufPrint(&e.message, format, args) catch unreachable).len;
        self.n += 1;
    }
    fn sunElevation(self: *Events, t: f64) f64 {
        if (t < 0 or t >= count + 1) return -90;
        const i: usize = @intFromFloat(t);
        const sun = &self.tracks[0];
        return sun[i].el + (t - real(i)) * (sun[i + 1].el - sun[i].el);
    }
    fn solar(self: *Events) void {
        const sun = &self.tracks[0];
        for ([_]Str{ "Fall equinox", "Winter solstice", "Spring equinox", "Summer solstice" }, 0..) |label, j| {
            const target = if (j == 0) 0 else real(j) * astro.pi / 2 - astro.pi;
            self.add(crossing(sun, target, true, j == 0), true, true, "{s} at ", .{label});
        }
        for (showers) |shower| self.add(crossing(sun, shower[0], false, false), false, true, "{s}  meeteeor shouwer", .{shower[1]});
        self.add(horizon(sun, -18, true), true, false, "Twilight starts at ", .{});
        self.add(horizon(sun, -18, false), true, false, "Twilight ends at ", .{});
    }
    fn lunar(self: *Events) void {
        const moon = &self.tracks[1];
        for (0..count) |i| {
            const a = moon[i].mag;
            const b = moon[i + 1].mag;
            if (a > 0.75 and b < 0.25) self.add(0, false, false, "New moon", .{});
            for ([_]Str{ "First quarter moon", "Full moon", "Last quarter moon" }, 1..) |name, j| {
                if (a <= real(j) / 4 and b > real(j) / 4) self.add(0, false, false, "{s}", .{name});
            }
        }
    }
    fn occult(self: *Events, i: usize, j: usize) ?Contacts {
        const p = &self.tracks[i];
        const q = &self.tracks[j];
        const start = extremum(p, q, true) orelse return null;
        const coarse = closest(Orbit.init(p[start..][0..3]), Orbit.init(q[start..][0..3]), 50) orelse return null;
        // Resample a four-minute window around the one-minute estimate.
        const base = real(start) + (coarse.x - 3.0 / 120.0);
        var u: [3]Point = undefined;
        var v: [3]Point = undefined;
        for (0..3) |k| {
            self.m.setime(self.day + step * (base + real(k) / 60));
            u[k] = self.m.position(i);
            v[k] = if (j == names.len) q[0] else self.m.position(j);
        }
        const a = Orbit.init(&u);
        const b = Orbit.init(&v);
        const fine = closest(a, b, 0) orelse return null;
        if (base + real(fine.i) / 7200 < 0) return null;
        var result: Contacts = @splat(.{});
        for ([_]f64{ 1, -1 }) |dir| {
            var x = fine.x - 1.0 / 120.0;
            var last: f64 = 0;
            for (0..86401) |k| {
                const point = a.at(x);
                const d = point.dist(b.at(x));
                if (k > 0) {
                    const contact = Contact{ .time = base + (real(fine.i) + dir * (real(k) - 0.5)) / 7200, .el = point.el };
                    if (last <= fine.inner and d > fine.inner) result[if (dir > 0) 2 else 1] = contact;
                    if (d > fine.radius) {
                        if (last <= fine.radius) result[if (dir > 0) 3 else 0] = contact;
                        break;
                    }
                }
                last = d;
                x += dir / 120;
            }
        }
        return result;
    }
    fn pair(self: *Events, i: usize, j: usize) void {
        if (i == 1 or j == 1 or (i == 0 and (j == 3 or j == 4))) {
            const contacts = self.occult(i, j) orelse return;
            for (contacts, 0..) |c, k| {
                if (c.time < 0) continue;
                const action: Str = if (k < 2) "begins" else "ends";
                if (j == 1 or j == 2) {
                    self.add(c.time, true, true, "{s} eclipse of {s} {s} at ", .{ if (k == 0 or k == 3) "Partial" else "Total", names[i], action });
                } else if (k == 0 or k == 3) {
                    if (i == 0 and self.sunElevation(c.time) < 0) continue;
                    self.add(c.time, true, true, "{s} of {s} {s} at ", .{ if (i == 0) "Transit" else "Occultation", names[j], action });
                }
            }
        } else if (i != 0 and self.tracks[i][0].dist(self.tracks[j][0]) <= 5000) self.add(0, false, false, "{s} is in the house of {s}", .{ names[i], names[j] });
    }
    fn starField(line: Str, index: usize) f64 {
        const n = @import("../atof.zig").atof(line[index..]);
        return if (@abs(n) < 1e9) n else 0;
    }
    fn stars(self: *Events, data: Str) void {
        const moon = &self.tracks[1];
        const margin = 1000 * astro.radsec;
        const low = astro.fmod(moon[0].ra - margin, astro.pipi) * 12 / astro.pi;
        const high = (moon[count + 1].ra + margin) * 12 / astro.pi;
        const m = self.m;
        m.epoch = 50.0 * 365.24220 + 0.313;
        // rline returns EOF before handing an unterminated record to stars.
        const end = std.mem.findScalarLast(u8, data, '\n') orelse return;
        var lines = std.mem.splitScalar(u8, data[0..end], '\n');
        while (lines.next()) |line| {
            if (line.len <= 61) continue;
            m.alpha = starField(line, 17) + starField(line, 20) / 60 + starField(line, 23) / 3600;
            if (if (low > high) m.alpha < low and m.alpha > high else m.alpha < low or m.alpha > high) continue;
            const sao: i64 = @intFromFloat(starField(line, 0));
            m.da = starField(line, 30);
            const deg = starField(line, 37);
            m.delta = @abs(deg) + starField(line, 41) / 60 + starField(line, 44) / 3600;
            if (deg < 0) m.delta = -m.delta;
            m.dd = starField(line, 50);
            m.px = starField(line, 57);
            m.mag = starField(line, 61);
            m.star();
            const sd = 0.0896833 * @cos(m.beta) * @sin(m.lambda - 1.3820 + 0.00092422117 * m.eday) + 0.99597 * @sin(m.beta);
            if (@abs(sd) > 0.0183) continue;
            self.tracks[names.len] = @splat(m.point());
            const contacts = self.occult(1, names.len) orelse continue;
            const mag = self.tracks[names.len][0].mag;
            for ([_]usize{ 0, 3 }) |k| {
                const c = contacts[k];
                if (c.el < 0 or (mag > 2 and self.sunElevation(c.time) > -12)) continue;
                self.add(c.time, true, mag < 5, "Occultation of SAO {d} {s} at ", .{ sao, if (k == 0) "begins" else "ends" });
            }
        }
    }
    pub fn search(self: *Events, clock: *Clock, out: *std.Io.Writer, catalog: Str) !void {
        var day = self.day;
        for (0..count + 2) |k| {
            self.m.setime(day);
            for (0..names.len) |i| self.tracks[i][k] = self.m.position(i);
            day += step;
        }
        for (names, 0..) |name, i| {
            if (i == 2) continue;
            const track = &self.tracks[i];
            for ([_]bool{ true, false }) |rise| {
                const t = horizon(track, -0.833, rise);
                if (i == 0 or self.sunElevation(t) <= -12) self.add(t, true, false, "{s} {s} at ", .{ name, if (rise) "rises" else "sets" });
            }
            if (i == 0) self.solar();
            if (i == 1) self.lunar();
            if ((i == 3 or i == 4) and extremum(track, &self.tracks[0], false) != null) {
                var diff = horizon(track, 0, true) - horizon(&self.tracks[0], 0, true);
                if (diff < 0) diff += count;
                if (diff > count) diff -= count;
                self.add(0, false, true, "{s} elongation of {s}", .{ if (diff > count / 2) "Morning" else "Evening", name });
            }
            for (i + 1..names.len) |j| self.pair(i, j);
        }
        if (self.m.occult) self.stars(catalog);
        Event.sort(self.list[0..self.n]);
        for (self.list[0..self.n]) |*e| {
            if (e.significant and clock.speak) try out.writeAll("ding ding ding ");
            try out.writeAll(e.message[0..e.len]);
            if (e.timed) try clock.time(out, self.day + e.time * step);
            try out.writeByte('\n');
        }
    }
};

test "solar eclipse contacts and moon phase" {
    var m = astro.Model{ .nlat = 40 * astro.radian, .awlong = 74 * astro.radian, .deltat = 32.184 };
    m.init();
    var events = Events{ .day = 45388.5, .m = &m };
    var clock = Clock{};
    var buf: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try events.search(&clock, &out, "");
    try std.testing.expect(std.mem.startsWith(u8, out.buffered(), "Partial eclipse of The sun begins at 18:10:48 GMT\nPartial eclipse of The sun ends at 20:37:33 GMT\nNew moon\n"));
}
