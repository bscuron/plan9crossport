// Scrolling auxstats graphs, one column per machine.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Env = std.process.Environ.Map;
const d = @import("draw.zig");
const mem = @import("memdraw.zig");
const Font = @import("font.zig").Font;
const window = @import("window.zig");
const Menu = @import("memmenu.zig");
const Size = @import("imageview.zig").Size;

const Metric = enum {
    @"802.11",
    battery,
    context,
    cpu,
    ether,
    ethererr,
    etherin,
    etherout,
    fault,
    fork,
    idle,
    intr,
    load,
    mem,
    swap,
    sys,
    syscall,
    user,
};
const metrics = std.enums.values(Metric);

const Options = struct {
    scale: f64 = 1,
    log: bool = false,
    labels: bool = false,
    interval: i32 = 1000,
    font: ?Str = null,
    winsize: Str = "",
    flags: [100]u8 = undefined,
    count: usize = 0,
    machines: []const [:0]const u8 = &.{},

    fn parse(argv: []const [:0]const u8) !Options {
        var opt = Options{};
        var args = argv;
        while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
            const arg = args[0];
            args = args[1..];
            if (std.mem.eql(u8, arg, "--")) break;
            for (arg[1..], 2..) |ch, pos| switch (ch) {
                'L' => opt.log = true,
                'Y' => opt.labels = true,
                'O' => {}, // oldsystem is accepted but unused by stats.c.
                'T', 'S', 'F', 'W' => {
                    const value = if (pos < arg.len) arg[pos..] else blk: {
                        if (args.len == 0) return error.Usage;
                        defer args = args[1..];
                        break :blk args[0];
                    };
                    switch (ch) {
                        'T' => {
                            const n = @import("strtol.zig").atoi(value);
                            if (n > 0) opt.interval = n *| 1000;
                        },
                        'S' => {
                            opt.scale = @import("atof.zig").atof(value);
                            if (!std.math.isFinite(opt.scale) or opt.scale <= 0) return error.Usage;
                        },
                        'F' => opt.font = value,
                        'W' => opt.winsize = value,
                        else => unreachable,
                    }
                    break;
                },
                else => {
                    if (opt.count == opt.flags.len or std.mem.indexOfScalar(u8, "8bcCeEfiIlmnsw", ch) == null) return error.Usage;
                    opt.flags[opt.count] = ch;
                    opt.count += 1;
                },
            };
        }
        opt.machines = args;
        return opt;
    }
};

const Counter = struct {
    absolute: bool = false,
    value: u64 = 0,
    max: u64 = 0,
    last: u64 = 0,
    load: u64 = 0,
    ticks: u32 = 0,

    fn sample(c: *Counter, metric: Metric, ms: i32) u64 {
        if (c.last == 0) c.last = c.value;
        if (metric == .load) {
            // Undo the five-second exponential moving average.
            c.ticks +%= 1;
            if (c.ticks % 5 == 0) {
                c.load = (c.value -% (c.last *% 1884 / 2048)) *% 2048 / 164;
                c.last = c.value;
            }
            return c.load;
        }
        if (c.absolute) return c.value;
        const delta: i64 = @bitCast((c.value -% c.last) *% @as(u64, @intCast(ms)));
        c.last = c.value;
        return @intCast(@max(0, @divTrunc(delta, 1000)));
    }
};

const Machine = struct {
    name: Str,
    lock: Io.Mutex = .init,
    counters: [metrics.len]Counter = @splat(.{}),
    child: ?std.process.Child = null,

    fn record(m: *Machine, line: []u8) void {
        var fields: [4]Str = undefined;
        if (@import("fields.zig").tokenize(line, &fields) < 3) return;
        const metric = std.meta.stringToEnum(Metric, fields[0]) orelse return;
        const counter = &m.counters[@backingInt(metric)];
        if (std.mem.startsWith(u8, fields[1], "=")) {
            counter.absolute = true;
            fields[1] = fields[1][1..];
        }
        const number = @import("strtol.zig").number;
        counter.value = number(fields[1], false).value;
        counter.max = number(fields[2], false).value;
    }

    fn read(m: *Machine, io: Io, file: Io.File) Io.Cancelable!void {
        defer file.close(io);
        var buf: [256]u8 = undefined;
        var used: usize = 0;
        while (used < buf.len) {
            const n = file.readStreaming(io, &.{buf[used..]}) catch return;
            if (n == 0) return;
            used += n;
            var begin: usize = 0;
            while (std.mem.findScalarPos(u8, buf[0..used], begin, '\n')) |end| {
                m.lock.lockUncancelable(io);
                m.record(buf[begin..end]);
                m.lock.unlock(io);
                begin = end + 1;
            }
            used -= begin;
            @memmove(buf[0..used], buf[begin..][0..used]);
        }
    }

    fn stop(m: *Machine, io: Io) void {
        const child = &m.child.?;
        if (@import("builtin").os.tag == .windows) {
            // Child.kill calls RtlReportSilentProcessExit, which aborts
            // under Wine before it can stop the auxstats process.
            const api = struct {
                extern "kernel32" fn TerminateProcess(std.os.windows.HANDLE, u32) callconv(.winapi) i32;
            };
            _ = api.TerminateProcess(child.id.?, 1);
            _ = child.wait(io) catch {};
        } else child.kill(io);
    }

    fn start(m: *Machine, io: Io, env: *const Env, group: *Io.Group, name: Str, local: Str) !void {
        const pair = std.mem.cutScalar(u8, name, ':');
        const host = if (pair) |p| p[0] else name;
        m.* = .{ .name = std.mem.sliceTo(host, '.') };
        const argv: []const Str = if (std.mem.eql(u8, name, local)) &.{"auxstats"} else if (pair) |p| &.{ "auxstats", host, p[1] } else &.{ "auxstats", host };
        m.child = try std.process.spawn(io, .{ .argv = argv, .environ_map = env, .stdin = .ignore, .stdout = .pipe });
        errdefer m.stop(io);
        try group.concurrent(io, read, .{ m, io, m.child.?.stdout.? });
        m.child.?.stdout = null; // owned by the reader
    }
};

const Palette = struct {
    background: u32,
    fill: u32,
    edge: u32,

    fn cmap(rgb: u32) u32 {
        return d.cmap2rgb(d.rgb2cmap(@truncate(rgb >> 16), @truncate(rgb >> 8), @truncate(rgb)));
    }
    fn init(index: usize) Palette {
        const colors = [_][3]u32{
            .{ 0xffaaaa, 0xffaaaa, 0xbb5d5d }, .{ 0xaaffff, 0x9eeeee, 0x8888cc },
            .{ 0xffffaa, 0xeeee9e, 0x99994c }, .{ 0xaaffaa, 0x88cc88, 0x448844 },
            .{ 0x00aaff, 0x00aaff, 0x0088cc }, .{ 0xeeeeee, 0xcccccc, 0x888888 },
        };
        const c = colors[index];
        return .{
            .background = if (index == 5) cmap(c[0]) else mem.composite((c[0] << 8) | 255, 0xffffffff, 63, .SoverD) >> 8,
            .fill = cmap(c[1]),
            .edge = cmap(c[2]),
        };
    }
};

fn box(screen: mem.Image, area: d.Rectangle, rgb: u32) void {
    var r = area;
    if (!d.rectclip(&r, screen.r)) return;
    var y = r.min.y;
    while (y < r.max.y) : (y += 1) {
        var x = r.min.x;
        while (x < r.max.x) : (x += 1) screen.put(d.Pt(x, y), rgb);
    }
}

fn text(screen: mem.Image, font: *Font, origin: d.Point, string: Str, limit: i32) !void {
    var pos = origin;
    var rest = string;
    while (@import("utf.zig").decode(rest)) |r| {
        if (pos.x >= limit) break;
        rest = rest[r.width..];
        const g = try font.glyph(r.value) orelse continue;
        g.render(screen, pos, screen.r, 0xff);
        pos.x += g.advance;
    }
}

const Trace = struct {
    history: std.ArrayList(u64) = .empty,
    max: u64 = 0,

    fn resize(t: *Trace, a: Alloc, width: usize) !void {
        const old = t.history.items.len;
        try t.history.resize(a, width + 1);
        if (width + 1 > old) @memset(t.history.items[old..], 0);
    }
    fn push(t: *Trace, value: u64) void {
        const data = t.history.items;
        if (data.len == 0) return;
        @memmove(data[1..], data[0 .. data.len - 1]);
        // update1 receives the unsigned reading as a signed long.
        data[0] = if (value > std.math.maxInt(i64)) 0 else value;
    }
    fn y(t: Trace, r: d.Rectangle, v: u64, opt: *const Options) i32 {
        var ratio = float(v) / (float(t.max) * opt.scale);
        if (opt.log and ratio > 0) ratio = (@log10(ratio) + 2) / 3;
        const offset = @as(f64, @floatFromInt(d.Dy(r))) * std.math.clamp(ratio, 0, 1);
        return @max(r.min.y, r.max.y - 2 - @as(i32, @intFromFloat(@ceil(offset))));
    }
    fn label(t: Trace, buf: []u8, k: usize, opt: *const Options) !Str {
        const value = float(t.max) * opt.scale * (if (opt.log) (if (k == 0) @as(f64, 0.1) else 1) else float(k + 1) / 4);
        const n = try @import("format.zig").snprint(buf, "%g", &.{.{ .float = value }});
        return buf[0..n];
    }
    fn paint(t: Trace, screen: mem.Image, r: d.Rectangle, colors: Palette, opt: *const Options, font: *Font, redraw: bool) !void {
        if (d.Dx(r) <= 0 or d.Dy(r) < 2) return;
        const data = t.history.items;
        var prev = t.y(r, data[0], opt);
        for (data[1..], 0..) |value, i| {
            const x = r.max.x - 1 - @as(i32, @intCast(i));
            const cur = t.y(r, value, opt);
            // redraw starts with a single point at the left edge.
            if (redraw and x == r.min.x) prev = cur;
            const upper = @min(prev, cur);
            const lower = @max(prev, cur) + 2;
            box(screen, d.Rect(x, r.min.y, x + 1, upper), colors.background);
            box(screen, d.Rect(x, upper, x + 1, lower), colors.edge);
            box(screen, d.Rect(x, lower, x + 1, r.max.y), colors.fill);
            prev = cur;
        }
        if (!redraw and float(data[0]) > float(t.max) * opt.scale * (if (opt.log) @as(f64, 10) else 1) and d.Dx(r) >= try font.stringWidth("9999999")) {
            var buf: [32]u8 = undefined;
            try text(screen, font, r.min, try std.fmt.bufPrint(&buf, "{d}", .{data[0]}), r.max.x);
        }
    }
};

fn float(x: u64) f64 {
    return @floatFromInt(x);
}

const Row = struct {
    metric: Metric,
    color: usize,
    palette: Palette,
    traces: []Trace,

    fn deinit(row: Row, a: Alloc) void {
        for (row.traces) |*t| t.history.deinit(a);
        a.free(row.traces);
    }
};

const Stats = struct {
    a: Alloc,
    opt: *const Options,
    machines: []Machine,
    rows: std.ArrayList(Row) = .empty,
    // stats.c tracks the last add/drop action, even for repeated flags.
    present: [metrics.len]bool = @splat(false),
    next_color: usize = 0,
    redraw: bool = true,
    changed_max: bool = false,

    fn deinit(s: *Stats) void {
        for (s.rows.items) |row| row.deinit(s.a);
        s.rows.deinit(s.a);
    }
    fn add(s: *Stats, metric: Metric) !void {
        if (s.rows.getLastOrNull()) |last| {
            if (last.color == s.next_color) s.next_color = (s.next_color + 1) % 6;
        }
        const traces = try s.a.alloc(Trace, s.machines.len);
        errdefer s.a.free(traces);
        @memset(traces, .{});
        try s.rows.append(s.a, .{ .metric = metric, .color = s.next_color, .palette = Palette.init(s.next_color), .traces = traces });
        s.present[@backingInt(metric)] = true;
        s.next_color = (s.next_color + 1) % 6;
    }
    fn configure(s: *Stats) !void {
        for (s.opt.flags[0..s.opt.count]) |flag| switch (flag) {
            '8' => try s.add(.@"802.11"),
            'b' => try s.add(.battery),
            'c' => try s.add(.context),
            'C' => try s.add(.cpu),
            'e' => try s.add(.ether),
            'n', 'E' => {
                try s.add(.etherin);
                try s.add(.etherout);
                if (flag == 'n') try s.add(.ethererr);
            },
            'f' => try s.add(.fault),
            'i' => try s.add(.intr),
            'I', 'l' => {
                try s.add(.load);
                if (flag == 'I') try s.add(.idle);
            },
            'm' => try s.add(.mem),
            's' => try s.add(.syscall),
            'w' => try s.add(.swap),
            else => unreachable,
        };
        if (s.rows.items.len == 0) try s.add(.load);
    }
    fn toggle(s: *Stats, metric: Metric) !void {
        if (!s.present[@backingInt(metric)]) return s.add(metric);
        if (s.rows.items.len == 1) return;
        for (s.rows.items, 0..) |row, i| {
            if (row.metric != metric) continue;
            s.rows.orderedRemove(i).deinit(s.a);
            s.present[@backingInt(metric)] = false;
            return;
        }
        unreachable;
    }
    fn update(s: *Stats, io: Io, push: bool) void {
        s.redraw = !push;
        for (s.machines, 0..) |*m, i| {
            m.lock.lockUncancelable(io);
            defer m.lock.unlock(io);
            for (s.rows.items) |row| {
                const c = &m.counters[@backingInt(row.metric)];
                const t = &row.traces[i];
                const value = c.sample(row.metric, s.opt.interval);
                const max = @max(c.max, 1);
                if (t.max != max) s.changed_max = true;
                t.max = max;
                if (push) t.push(value);
            }
        }
        // Like updateproc, consume pending maximum changes only on a
        // timer tick. A full redraw takes a fresh reading without scrolling.
        if (push and s.changed_max) {
            s.changed_max = false;
            s.update(io, false);
        }
    }
    fn draw(s: *Stats, screen: mem.Image, font: *Font) !void {
        const w = d.Dx(screen.r);
        const h = d.Dy(screen.r);
        const zero = @max(1, try font.stringWidth("0"));
        const left = zero + 5;
        const top = font.height + 4;
        const dy = @divTrunc(h - top, @as(i32, @intCast(s.rows.items.len)));
        const dx = @divTrunc(w - left, @as(i32, @intCast(s.machines.len)));
        screen.fill(0xffffffff);
        if (dx <= 0 or dy <= 0) return;
        const count: usize = if (s.opt.log) 2 else 3;
        var right = w;
        var buf: [64]u8 = undefined;
        if (s.opt.labels and dy > 3 * (font.height + 1)) {
            var width: i32 = 0;
            for (s.rows.items) |row| {
                const last = row.traces[row.traces.len - 1];
                for (0..count) |k| width = @max(width, try font.stringWidth(try last.label(&buf, k, s.opt)));
            }
            if (width < w - left - 30) right -= width + 5;
        }
        for (s.machines, 0..) |*m, i| {
            const x = left + dx * @as(i32, @intCast(i));
            try text(screen, font, d.Pt(x + 2, 2), m.name, x + 2 + @divTrunc(dx, zero) * zero);
        }
        for (s.rows.items, 0..) |row, j| {
            const y = top + dy * @as(i32, @intCast(j));
            const bottom = if (j + 1 == s.rows.items.len) h else y + dy - 1;
            box(screen, d.Rect(0, y - 1, w, y), 0);
            box(screen, d.Rect(0, y, left - 1, bottom), row.palette.background);
            var ly = y;
            for (@tagName(row.metric)) |ch| {
                if (ly + font.height - 2 > y + dy) break;
                try text(screen, font, d.Pt(2, ly), &.{ch}, left);
                ly += font.height - 2;
            }
            if (right < w) {
                const last = row.traces[row.traces.len - 1];
                box(screen, d.Rect(right + 1, y, w, bottom), row.palette.background);
                box(screen, d.Rect(right, y, right + 1, bottom), 0);
                for (0..count) |k| {
                    const tick = y + @divTrunc(dy * @as(i32, @intCast(count - k)), @as(i32, @intCast(count + 1)));
                    box(screen, d.Rect(right + 1, tick, right + 5, tick + 1), 0);
                    try text(screen, font, d.Pt(right + 5, tick - @divTrunc(font.height, 2)), try last.label(&buf, k, s.opt), w);
                }
            }
            for (row.traces, 0..) |*trace, i| {
                const x = left + dx * @as(i32, @intCast(i));
                const end = if (i + 1 == row.traces.len) right else x + dx - 1;
                box(screen, d.Rect(x - 1, y, x, bottom), 0);
                if (end <= x) continue;
                try trace.resize(s.a, @intCast(end - x));
                try trace.paint(screen, d.Rect(x, y, end, bottom), row.palette, s.opt, font, s.redraw);
            }
        }
    }
};

fn openFont(io: Io, a: Alloc, root: Str, name: ?Str) !Font {
    if (name) |path| {
        if (Font.openAt(io, a, root, path)) |font| return font else |_| {}
    }
    return Font.openAt(io, a, root, "/lib/font/bit/pelm/latin1.8.font") catch Font.openAt(io, a, root, "*default*");
}

pub fn run(io: Io, a: Alloc, env: *const Env, name: Str, args: []const [:0]const u8) !u8 {
    const opt = Options.parse(args) catch {
        std.debug.print("usage: stats [-LY] [-F font] [-O] [-S scale] [-W winsize] [-8bcCeEfiIlmnsw] [machine...]\n", .{});
        return 1;
    };
    var system = @import("environment.zig").Cache{};
    const local = system.sysname(env);
    const machines = try a.alloc(Machine, @max(1, opt.machines.len));
    defer a.free(machines);
    var n: usize = 0;
    var group: Io.Group = .init;
    defer {
        for (machines[0..n]) |*m| m.stop(io);
        group.cancel(io);
    }
    for (0..machines.len) |i| {
        machines[n].start(io, env, &group, if (opt.machines.len == 0) local else opt.machines[i], local) catch |err| {
            std.debug.print("spawn: {s}\n", .{@import("metadata.zig").errorText(err)});
            continue;
        };
        n += 1;
    }
    if (n == 0) return 1;
    var stats = Stats{ .a = a, .opt = &opt, .machines = machines[0..n] };
    defer stats.deinit();
    try stats.configure();
    const x11 = window.Window == @import("xwindow.zig") or std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "x11");
    var placement: @import("xwindow.zig").Placement = .{};
    var size: Size = if (opt.winsize.len != 0) explicit: {
        const target = @import("xshove.zig").windowSize(opt.winsize) catch {
            std.debug.print("{s}: bad syntax in window size '{s}'\n{s}: initdraw: muxrpc: unexpected eof\n", .{ name, opt.winsize, name });
            return 1;
        };
        if (target.width < 1 or target.height < 1 or target.width > 8192 or target.height > 8192) return error.InvalidSize;
        placement = .{ .mode = .explicit, .x = target.x, .y = target.y };
        break :explicit .{ .w = @intCast(target.width), .h = @intCast(target.height) };
    } else if (@hasDecl(window.Window, "openDevdraw") and x11) defaults: {
        const initial = try window.xDefaults(io, a, env, "stats");
        placement = initial.placement;
        break :defaults initial.size;
    } else try window.initialSize(io, a, env);
    var win: window.Window = undefined;
    // A coordinate separator distinguishes an explicit origin (including
    // 0,0) from a size-only request, which retains automatic placement.
    const positioned = std.mem.indexOfAny(u8, opt.winsize, ", ") != null;
    if (@hasDecl(window.Window, "openCocoaFrame") and !x11 and positioned) {
        size = try win.openCocoaFrame(env, "stats", size.w, size.h, d.Pt(placement.x, placement.y));
    } else if (@hasDecl(window.Window, "openDevdraw")) {
        try win.openDevdraw(io, a, env, "stats", size.w, size.h, placement);
    } else if (positioned) {
        try win.openResizableAt(a, "stats", size.w, size.h, d.Pt(placement.x, placement.y));
    } else try win.openResizable(io, a, env, "stats", size.w, size.h);
    defer win.close();
    var screen = try mem.Image.init(a, d.Rect(0, 0, size.w, size.h), d.XRGB32);
    defer screen.deinit();
    var font = try openFont(io, a, env.get("PLAN9") orelse ".", opt.font);
    defer font.deinit();
    const root = env.get("PLAN9") orelse ".";
    var menu_font = Font.openAt(io, a, root, env.get("font") orelse "*default*") catch try Font.openAt(io, a, root, "*default*");
    defer menu_font.deinit();
    var last: i32 = 0;
    var menu: ?Menu = null;
    var names: [metrics.len]Str = undefined;
    var labels: [metrics.len][32]u8 = undefined;
    var dirty = true;
    var tick = Io.Timestamp.now(io, .awake).toMilliseconds();
    stats.update(io, false);
    try stats.draw(screen, &font);
    while (true) {
        const now = Io.Timestamp.now(io, .awake).toMilliseconds();
        if (menu == null and now >= tick) {
            stats.update(io, true);
            tick = now + opt.interval;
            dirty = true;
        }
        if (dirty) {
            try stats.draw(screen, &font);
            if (menu) |popup| try popup.draw(screen, &menu_font, &names);
            try win.present(screen);
            dirty = false;
        }
        const remaining = tick - Io.Timestamp.now(io, .awake).toMilliseconds();
        if (menu == null and !try win.waitEvent(@intCast(@max(0, remaining)))) continue;
        switch (try win.event()) {
            .close => return 0,
            .key => |key| if (key == 'q' or key == 127) return 1,
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |r| {
                const next = try mem.Image.init(a, d.Rect(0, 0, r.w, r.h), d.XRGB32);
                screen.deinit();
                screen = next;
                stats.update(io, false);
                menu = null;
                dirty = true;
            },
            .mouse => |mouse| {
                const p = d.Pt(mouse.x, mouse.y);
                if (menu) |*popup| {
                    if (mouse.buttons & 4 == 0) {
                        // menuscan returns the last highlighted row on release.
                        if (popup.selected) |row| {
                            last = popup.layout.offset + row;
                            try stats.toggle(metrics[@intCast(last)]);
                            stats.update(io, false);
                        }
                        menu = null;
                        dirty = true;
                    } else dirty = popup.motion(p);
                } else if (mouse.buttons == 4) {
                    for (metrics, 0..) |metric, i| names[i] = try std.fmt.bufPrint(&labels[i], "{s}{s}", .{ if (stats.present[i]) "drop " else "add  ", @tagName(metric) });
                    menu = try Menu.open(screen, &menu_font, &names, p, last);
                    const item = menu.?.layout.item(menu.?.selected.?);
                    win.warp(d.divpt(d.addpt(item.min, item.max), 2));
                    dirty = true;
                }
            },
        }
    }
}

test "auxstats counter and absolute fields retain base-zero parsing and interval scaling" {
    const t = std.testing;
    var m = Machine{ .name = "fixture" };
    var first = "cpu 010 0x64 extra".*;
    m.record(&first);
    const cpu = &m.counters[@backingInt(Metric.cpu)];
    try t.expectEqual(100, cpu.max);
    try t.expectEqual(0, cpu.sample(.cpu, 2000));
    var next = "cpu 12 100".*;
    m.record(&next);
    try t.expectEqual(8, cpu.sample(.cpu, 2000));
    var reset = "cpu 1 100".*;
    m.record(&reset);
    try t.expectEqual(0, cpu.sample(.cpu, 1000));
    var absolute = "'mem' =0x40 0100".*;
    m.record(&absolute);
    const memory = &m.counters[@backingInt(Metric.mem)];
    try t.expectEqual(64, memory.sample(.mem, 2000));
    var plain = "mem 50 100".*;
    m.record(&plain);
    try t.expectEqual(50, memory.sample(.mem, 2000));
}

test "load inversion and linear and log plot coordinates" {
    const t = std.testing;
    var load = Counter{ .value = 2048 };
    for (0..4) |_| try t.expectEqual(0, load.sample(.load, 1000));
    load.value = 2212;
    try t.expectEqual(4096, load.sample(.load, 1000));
    const trace = Trace{ .max = 100 };
    const r = d.Rect(0, 20, 100, 320);
    try t.expectEqual(318, trace.y(r, 0, &.{}));
    try t.expectEqual(168, trace.y(r, 100, &.{ .scale = 2 }));
    try t.expectEqual(118, trace.y(r, 100, &.{ .log = true }));
    try t.expectEqual(20, trace.y(r, 1000, &.{ .log = true }));
}

test "expand stats flags, keep history through resize and retain the last graph" {
    const t = std.testing;
    const opt = try Options.parse(&.{ "-OYnI", "-T2", "-S", "0.5", "-W320x240", "host" });
    try t.expectEqual(2000, opt.interval);
    try t.expectEqual(0.5, opt.scale);
    try t.expectEqualStrings("320x240", opt.winsize);
    try t.expectEqualStrings("host", opt.machines[0]);
    var machines = [_]Machine{.{ .name = "local" }};
    var stats = Stats{ .a = t.allocator, .machines = &machines, .opt = &opt };
    defer stats.deinit();
    try stats.configure();
    const expected = [_]Metric{ .etherin, .etherout, .ethererr, .load, .idle };
    for (stats.rows.items, expected) |row, metric| try t.expectEqual(metric, row.metric);
    const trace = &stats.rows.items[0].traces[0];
    try trace.resize(t.allocator, 3);
    trace.push(30);
    trace.push(50);
    try trace.resize(t.allocator, 1);
    try trace.resize(t.allocator, 4);
    try t.expectEqualSlices(u64, &.{ 50, 30, 0, 0, 0 }, trace.history.items);
    for (expected) |metric| try stats.toggle(metric);
    try t.expectEqual(1, stats.rows.items.len);
    try t.expectEqual(Metric.idle, stats.rows.items[0].metric);
    try stats.toggle(.mem);
    try t.expectEqual(2, stats.rows.items.len);
}

test "maximum changes resample all rows without scrolling the load history twice" {
    const t = std.testing;
    var machines = [_]Machine{.{ .name = "local" }};
    var stats = Stats{ .a = t.allocator, .machines = &machines, .opt = &.{} };
    defer stats.deinit();
    try stats.add(.load);
    try stats.add(.battery);
    for (stats.rows.items) |row| try row.traces[0].resize(t.allocator, 3);
    const load = &machines[0].counters[@backingInt(Metric.load)];
    const battery = &machines[0].counters[@backingInt(Metric.battery)];
    battery.* = .{ .absolute = true, .value = 130, .max = 100 };

    stats.update(t.io, false);
    stats.update(t.io, true);
    try t.expect(stats.redraw);
    try t.expectEqual(3, load.ticks);
    stats.update(t.io, true);
    try t.expect(!stats.redraw);
    try t.expectEqual(4, load.ticks);

    battery.max = 200;
    battery.value = std.math.maxInt(u64);
    stats.update(t.io, true);
    try t.expect(stats.redraw);
    try t.expectEqual(6, load.ticks);
    try t.expectEqualSlices(u64, &.{ 0, 130, 130, 0 }, stats.rows.items[1].traces[0].history.items);
}

test "overlapping network flags drop the first copy then offer add" {
    const t = std.testing;
    const opt = try Options.parse(&.{"-En"});
    var machines = [_]Machine{.{ .name = "local" }};
    var stats = Stats{ .a = t.allocator, .machines = &machines, .opt = &opt };
    defer stats.deinit();
    try stats.configure();
    try stats.toggle(.etherin);
    try t.expect(!stats.present[@backingInt(Metric.etherin)]);
    try t.expectEqual(Metric.etherout, stats.rows.items[0].metric);
    try t.expectEqual(Metric.etherin, stats.rows.items[1].metric);
    try stats.toggle(.etherin);
    try t.expect(stats.present[@backingInt(Metric.etherin)]);
    try t.expectEqual(5, stats.rows.items.len);
    try t.expectEqual(Metric.etherin, stats.rows.items[4].metric);
}
