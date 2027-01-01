// Windows icon collections. Each directory entry names one bottom-up bitmap
// and its one-bit transparency mask, or a PNG in newer files.
const std = @import("std");
const mem = @import("memdraw.zig");
const metadata = @import("metadata.zig");
const d = @import("draw.zig");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
fn get(comptime T: type, data: Str, i: usize) T {
    return std.mem.readInt(T, data[i..][0..@sizeOf(T)], .little);
}
fn stride(w: usize, bits: usize) usize {
    return (w * bits + 31) / 32 * 4;
}
fn sample(row: Str, x: usize, bits: usize) u8 {
    const shift: u3 = @intCast(8 - bits - x * bits % 8);
    return (row[x * bits / 8] >> shift) & @as(u8, @intCast((@as(usize, 1) << @intCast(bits)) - 1));
}
const Bitmap = struct {
    img: Str,
    w: usize,
    h: usize,
    n: usize,
    bits: usize,
    xor: usize,
    andoff: usize,
};

// Bgeticon reports every bitmap once at startup, even when its tile is
// outside the window. Inspect the directory without expanding those pixels.
fn bitmap(data: Str, entry: Str, debug: bool) !?Bitmap {
    const len: usize = get(u32, entry, 8);
    const off: usize = get(u32, entry, 12);
    if (off > data.len or len > data.len - off or len < 40) return error.BadIcon;
    const img = data[off..][0..len];
    if (std.mem.startsWith(u8, img, "\x89PNG\r\n\x1a\n")) {
        return null;
    }
    if (get(u32, img, 0) != 40 or get(u16, img, 12) != 1 or get(u32, img, 16) != 0) return error.BadIcon;
    const w: usize = get(u32, img, 4);
    const h: usize = get(u32, img, 8) / 2;
    if (w == 0 or h == 0 or w > 256 or h > 256) return error.InvalidDimensions;
    const bits: usize = get(u16, img, 14);
    switch (bits) {
        1, 2, 4, 8, 24, 32 => {},
        else => return error.BadDepth,
    }
    const n: usize = if (bits > 8) 0 else if (entry[2] != 0) entry[2] else @as(usize, 1) << @intCast(bits);
    const xor = 40 + 4 * n;
    const andoff = xor + stride(w, bits) * h;
    if (andoff > len or (bits != 32 and andoff + stride(w, 1) * h > len)) return error.Truncated;
    if (debug) std.debug.print("w {d} h {d} ncolor {d} bits {d} len {d} offset {d}\n", .{ w, h, n, bits, len, off });
    return .{ .img = img, .w = w, .h = h, .n = n, .bits = bits, .xor = xor, .andoff = andoff };
}
fn frame(a: Alloc, data: Str, entry: Str, mask: bool, debug: bool) !mem.Image {
    const info = try bitmap(data, entry, debug) orelse {
        const off: usize = get(u32, entry, 12);
        return @import("png.zig").readIcon(a, data[off..][0..get(u32, entry, 8)], mask);
    };
    const img = info.img;
    const len = img.len;
    const w = info.w;
    const h = info.h;
    const n = info.n;
    const bits = info.bits;
    const xor = info.xor;
    const andoff = info.andoff;
    var map: [256]u8 = undefined;
    for (0..n) |i| {
        const pos = 40 + 4 * i;
        map[i] = d.rgb2cmap(img[pos + 2], img[pos + 1], img[pos]);
    }
    var result = try mem.Image.init(a, d.Rect(0, 0, @intCast(w), @intCast(h)), if (mask) d.GREY1 else if (bits <= 8) d.CMAP8 else d.RGB24);
    errdefer result.deinit();
    var alpha = false;
    if (bits == 32) for (0..w * h) |i| {
        if (img[xor + i * 4 + 3] != 0) {
            alpha = true;
            break;
        }
    };
    for (0..h) |y| {
        const row = img[xor + y * stride(w, bits) ..];
        const androw = if (andoff + stride(w, 1) * h <= len) img[andoff + y * stride(w, 1) ..] else "";
        for (0..w) |x| {
            const visible = if (alpha) row[x * 4 + 3] != 0 else androw.len == 0 or sample(androw, x, 1) == 0;
            const value: u32 = if (mask) @intFromBool(visible) else if (!visible) mem.encode(result.chan, 0xffffffff) else if (bits <= 8) blk: {
                const i = sample(row, x, bits);
                if (i >= n) return error.BadPalette;
                break :blk map[i];
            } else blk: {
                const p = row[x * (bits / 8) ..];
                break :blk @as(u32, p[2]) << 16 | @as(u32, p[1]) << 8 | p[0];
            };
            result.put(d.Pt(@intCast(x), @intCast(h - 1 - y)), value);
        }
    }
    return result;
}
fn entries(data: Str) !usize {
    if (data.len < 6) return error.BadDirectory;
    if (get(u32, data, 0) != 65536) return error.BadHeader;
    const count = get(u16, data, 4);
    for (0..count) |i| {
        if (i >= (data.len - 6) / 16) return error.BadDirectory;
        if (data[6 + 16 * i + 3] != 0) return error.BadHeader;
    }
    return count;
}
pub fn read(a: Alloc, data: Str, mask: bool, debug: bool, out: *Io.Writer) !void {
    const count = try entries(data);
    for (0..count) |i| {
        var im = try frame(a, data, data[6 + i * 16 ..], mask, debug);
        defer im.deinit();
        try mem.writememimage(im, out);
    }
}
const Icon = struct {
    w: usize,
    h: usize,
    bits: usize,
    n: usize,
    data: []u8,
    fn init(a: Alloc, im: mem.Image) !Icon {
        const w: usize = @intCast(d.Dx(im.r));
        const h: usize = @intCast(d.Dy(im.r));
        if (w > 256 or h > 256) return error.InvalidDimensions;
        const grey = switch (im.chan) {
            d.GREY1, d.GREY2, d.GREY4, d.GREY8 => true,
            else => false,
        };
        // toico's mk8bit draws packed greys into GREY8 and other
        // layouts into CMAP8 before finding the palette. Preserve the
        // original image for the port's separate transparency mask.
        var converted: ?mem.Image = null;
        defer if (converted) |*im8| im8.deinit();
        const target = if (grey) d.GREY8 else d.CMAP8;
        if (im.chan != target) {
            converted = try mem.Image.init(a, im.r, target);
            try mem.memimagedraw(converted.?, im.r, im, im.r.min, null, d.ZP, .S);
        }
        const indices = (converted orelse im).data;
        var used: [256]bool = @splat(false);
        for (indices) |index| used[index] = true;
        var map: [256]u8 = undefined;
        var palette: [256]u32 = @splat(0);
        var colors: usize = 0;
        for (used, 0..) |active, i| {
            if (!active) continue;
            map[i] = @intCast(colors);
            palette[colors] = if (grey) @intCast(i * 0x010101) else d.cmap2rgb(@intCast(i));
            colors += 1;
        }
        const bits: usize = if (colors <= 2) 1 else if (colors <= 4) 2 else if (colors <= 16) 4 else 8;
        const n = @as(usize, 1) << @intCast(bits);
        const offset = 40 + 4 * n;
        const andoff = offset + stride(w, bits) * h;
        const data = try a.alloc(u8, andoff + stride(w, 1) * h);
        @memset(data, 0);
        std.mem.writeInt(u32, data[0..4], 40, .little);
        std.mem.writeInt(u32, data[4..8], @intCast(w), .little);
        std.mem.writeInt(u32, data[8..12], @intCast(2 * h), .little);
        data[12] = 1;
        data[14] = @intCast(bits);
        for (0..n) |i| std.mem.writeInt(u32, data[40 + 4 * i ..][0..4], palette[i], .little);
        for (indices, 0..) |index, i| {
            const x = i % w;
            const y = h - 1 - i / w;
            const shift: u3 = @intCast(8 - bits - x * bits % 8);
            data[offset + y * stride(w, bits) + x * bits / 8] |= map[index] << shift;
            if (im.rgba(d.addpt(im.r.min, d.Pt(@intCast(x), @intCast(i / w)))) & 255 == 0)
                data[andoff + y * stride(w, 1) + x / 8] |= @as(u8, 128) >> @intCast(x % 8);
        }
        return .{ .w = w, .h = h, .bits = bits, .n = n, .data = data };
    }
};
fn write(icons: []const Icon, out: *Io.Writer) !void {
    var offset: usize = 6 + 16 * icons.len;
    try out.writeAll("\x00\x00\x01\x00");
    try out.writeInt(u16, @intCast(icons.len), .little);
    for (icons) |icon| {
        if (offset > std.math.maxInt(u32)) return error.TooLarge;
        try out.writeAll(&.{ @truncate(icon.w), @truncate(icon.h), @truncate(icon.n), 0, 1, 0, @intCast(icon.bits), 0 });
        try out.writeInt(u32, @intCast(icon.data.len), .little);
        try out.writeInt(u32, @intCast(offset), .little);
        offset = try std.math.add(usize, offset, icon.data.len);
    }
    for (icons) |icon| try out.writeAll(icon.data);
}
const viewer = @import("imageview.zig");
const Env = std.process.Environ.Map;
fn usage(name: Str) u8 {
    std.debug.print("usage: {s} -W winsize [file]\n", .{name});
    return 1;
}

pub fn run(io: Io, a: Alloc, env: *const Env, name: Str, args: Args, encode: bool, out: *Io.Writer) !u8 {
    var size: Str = "";
    var debug = false;
    var mask = false;
    var files = args;
    while (files.len > 0 and files[0].len > 1 and files[0][0] == '-') {
        const flags = files[0][1..];
        files = files[1..];
        if (std.mem.eql(u8, flags, "-")) break;
        if (encode) continue;
        for (flags, 0..) |c, j| switch (c) {
            'W' => {
                const spec = if (j + 1 < flags.len) flags[j + 1 ..] else blk: {
                    if (files.len == 0) return usage(name);
                    const arg = files[0];
                    files = files[1..];
                    break :blk arg;
                };
                size = spec;
                break;
            },
            'd' => debug = true,
            'm' => mask = true,
            else => {},
        };
    }
    if (!encode and files.len > 1) return usage(name);
    if (files.len > 65535) return error.Usage;
    var icons: std.ArrayList(Icon) = .empty;
    defer {
        for (icons.items) |icon| a.free(icon.data);
        icons.deinit(a);
    }
    try icons.ensureTotalCapacity(a, @max(files.len, 1));
    for (0..@max(files.len, 1)) |i| {
        const path = if (files.len == 0) "/dev/stdin" else files[i];
        const file = if (files.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, path, .{}) catch |err| {
            if (err == error.Canceled) return err;
            const why = metadata.errorText(metadata.pathError(io, path, err));
            if (encode) std.debug.print("{s}: opening {s}: {s}\n", .{ name, path, why }) else std.debug.print("{s}: opening: {s}\n", .{ name, why });
            return 1;
        };
        defer if (files.len > 0) file.close(io);
        var buf: [8192]u8 = undefined;
        var in = file.readerStreaming(io, &buf);
        if (!encode) {
            const data = try in.interface.allocRemaining(a, .unlimited);
            defer a.free(data);
            const count = entries(data) catch |err| {
                const reason: Str = if (err == error.BadHeader) "unknown header format" else "unexpected EOF";
                std.debug.print("{s}: reading header: {s}\n", .{ name, reason });
                return 1;
            };
            if (viewer.enabled(env)) {
                browse(io, a, env, data, count, mask, debug, name, size) catch |err| {
                    if (err == error.BadWindowSize) return 1;
                    return err;
                };
            } else try read(a, data, mask, debug, out);
            return 0;
        }
        var diagnostic: mem.ReadDiagnostic = .{ .display = true };
        var im = mem.readWithDiagnostic(a, &in.interface, &diagnostic) catch |err| {
            const reason = if (in.err) |failure| metadata.errorText(failure) else diagnostic.message(err);
            std.debug.print("{s}: reading image {s}: {s}\n", .{ name, path, reason });
            return 1;
        };
        defer im.deinit();
        const icon = Icon.init(a, im) catch |err| {
            if (err != error.InvalidDimensions) return err;
            std.debug.print("{s}: can't unload {s}: unloadimage: buffer too small\n", .{ name, path });
            return 1;
        };
        icons.appendAssumeCapacity(icon);
    }
    try write(icons.items, out);
    return 0;
}
test "odd-width icons preserve palette indices on padded rows in a collection" {
    const a = std.testing.allocator;
    var encoded = Io.Writer.Allocating.init(a);
    defer encoded.deinit();
    var icons: [4]Icon = undefined;
    var count: usize = 0;
    defer for (icons[0..count]) |icon| a.free(icon.data);
    for ([_]usize{ 2, 4, 16, 32 }, 0..) |colors, i| {
        var im = try mem.Image.init(a, d.Rect(-3, 7, 30, 9), d.CMAP8);
        defer im.deinit();
        for (im.data, 0..) |*v, k| v.* = @intCast(k % colors);
        icons[i] = try Icon.init(a, im);
        count += 1;
        try std.testing.expectEqual(@as(usize, 1) << @intCast(i), icons[i].bits);
    }
    try write(&icons, &encoded.writer);
    var decoded = Io.Writer.Allocating.init(a);
    defer decoded.deinit();
    try read(a, encoded.written(), false, false, &decoded.writer);
    var r = Io.Reader.fixed(decoded.written());
    for ([_]usize{ 2, 4, 16, 32 }) |colors| {
        var im = try mem.readmemimage(a, &r);
        defer im.deinit();
        for (im.data, 0..) |v, k| try std.testing.expectEqual(@as(u8, @intCast(k % colors)), v);
    }
    try std.testing.expectEqual(0, r.bufferedLen());
}
test "icon mask is one for visible pixels and transparent pixels display as white" {
    const a = std.testing.allocator;
    var im = try mem.Image.init(a, d.Rect(0, 0, 2, 1), d.RGBA32);
    defer im.deinit();
    im.put(d.Pt(0, 0), 0xff);
    const icon = try Icon.init(a, im);
    defer a.free(icon.data);
    var encoded = Io.Writer.Allocating.init(a);
    defer encoded.deinit();
    try write(&.{icon}, &encoded.writer);
    const data = encoded.written();
    var mask = try frame(a, data, data[6..], true, false);
    defer mask.deinit();
    try std.testing.expectEqual(1, mask.pixel(d.Pt(0, 0)));
    try std.testing.expectEqual(0, mask.pixel(d.Pt(1, 0)));
    var view = try frame(a, data, data[6..], false, false);
    defer view.deinit();
    try std.testing.expectEqual(0xffffffff, view.rgba(d.Pt(1, 0)));
    try std.testing.expectError(error.BadIcon, frame(a, data[0 .. data.len - 1], data[6..], false, false));
}

const Menu = @import("viewmenu.zig").Menu;
const Font = @import("font.zig").Font;
const Window = @import("window.zig").Window;
const commands = [_]Str{ "write image", "write mask", "exit" };
const Thumb = struct { rect: d.Rectangle, entry: Str, image: mem.Image };
fn clear(thumbs: *std.ArrayList(Thumb)) void {
    for (thumbs.items) |*t| t.image.deinit();
    thumbs.clearRetainingCapacity();
}
fn save(io: Io, a: Alloc, data: Str, entry: Str, mask: bool, buf: []u8) !Str {
    var im = try frame(a, data, entry, mask, false);
    defer im.deinit();
    const path = try std.fmt.bufPrint(buf, "{d}x{d}.{s}", .{ d.Dx(im.r), d.Dy(im.r), if (mask) @as(Str, "mask") else "img" });
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var bytes: [8192]u8 = undefined;
    var writer = file.writerStreaming(io, &bytes);
    try mem.writememimage(im, &writer.interface);
    try writer.interface.flush();
    return path;
}
fn browse(io: Io, a: Alloc, env: *const Env, data: Str, n: usize, mask: bool, debug: bool, name: Str, size: Str) !void {
    var font = try Font.open(io, a, "*default*");
    defer font.deinit();
    var win: Window = undefined;
    const dims = try @import("window.zig").openSized(&win, io, a, env, name, "ico", size) orelse return error.BadWindowSize;
    defer win.close();
    if (debug) for (0..n) |i| {
        _ = bitmap(data, data[6 + 16 * i ..], true) catch continue;
    };
    var screen = try mem.Image.init(a, d.Rect(0, 0, dims.w, dims.h), d.XRGB32);
    defer screen.deinit();
    var thumbs: std.ArrayList(Thumb) = .empty;
    defer thumbs.deinit(a);
    defer clear(&thumbs);
    var cached: ?usize = null;
    var menu: ?Menu = null;
    var writing: ?bool = null;
    var first: usize = 0;
    var dirty = true;
    var buttons: u32 = 0;
    var primary: u32 = 0;
    var buf: [96]u8 = undefined;
    var message: Str = "";
    var pointer = d.Pt(-1, -1);
    while (true) {
        if (dirty) {
            screen.fill(0x808080ff);
            if (cached != first) {
                cached = first;
                clear(&thumbs);
                var x: i32 = 1;
                for (first..n) |i| {
                    if (x >= screen.r.max.x) break;
                    const entry = data[6 + 16 * i ..][0..16];
                    var im = frame(a, data, entry, mask, false) catch |err| {
                        std.debug.print("ico: bad rectangle: {s}\n", .{@errorName(err)});
                        continue;
                    };
                    errdefer im.deinit();
                    const r = d.rectaddpt(im.r, d.Pt(x, font.height + 2));
                    try thumbs.append(a, .{ .rect = r, .entry = entry, .image = im });
                    x = r.max.x + 1;
                }
            }
            for (thumbs.items) |t| {
                const r = t.rect;
                var edge = d.insetrect(r, -1);
                if (d.rectclip(&edge, screen.r)) {
                    var y = edge.min.y;
                    while (y < edge.max.y) : (y += 1) {
                        var col = edge.min.x;
                        while (col < edge.max.x) : (col += 1) screen.put(d.Pt(col, y), 0);
                    }
                }
                try mem.memimagedraw(screen, r, t.image, d.ZP, null, d.ZP, .S);
            }
            var label = message;
            if (writing) |is_mask| {
                label = if (is_mask) "select mask" else "select image";
            } else if (message.len == 0) for (thumbs.items) |t| {
                if (d.ptinrect(pointer, t.rect)) label = try std.fmt.bufPrint(&buf, "{d}x{d}", .{ d.Dx(t.rect), d.Dy(t.rect) });
            };
            var col: i32 = 0;
            for (label) |c| {
                const glyph = try font.glyph(c) orelse continue;
                glyph.render(screen, d.Pt(col, 0), screen.r, 0xffffffff);
                col += glyph.advance;
            }
            if (menu) |m| try m.draw(screen, &font, 0);
            try win.present(screen);
            dirty = false;
        }
        switch (try win.event()) {
            .close => return,
            .expose => try win.present(screen),
            .ignored => if (win.takeResize()) |s| {
                const next = try mem.Image.init(a, d.Rect(0, 0, s.w, s.h), d.XRGB32);
                screen.deinit();
                screen = next;
                cached = null;
                menu = null;
                dirty = true;
            },
            .key => |k| {
                switch (k) {
                    'q' => return,
                    27 => {
                        writing = null;
                        menu = null;
                    },
                    'n', 0xf012 => first = @min(first + 1, n -| 1),
                    'p', 0xf011 => first -|= 1,
                    else => continue,
                }
                dirty = true;
            },
            .mouse => |m| {
                const was = buttons;
                if (m.buttons & 1 == 0) primary = 0 else if (primary == 0) primary = m.primary;
                buttons = (m.buttons & ~@as(u32, 1)) | primary;
                const p = d.Pt(m.x, m.y);
                dirty = true;
                if (menu) |*popup| {
                    const old = popup.selected;
                    popup.hit(p);
                    if (buttons == 4 and popup.selected == old) dirty = false;
                    if (buttons != 4) {
                        if (buttons == 0) if (popup.selected) |i| {
                            if (i == 2) return;
                            writing = i == 1;
                        };
                        menu = null;
                    }
                } else if (buttons == 4 and was == 0) {
                    message = "";
                    if (writing) |is_mask| {
                        writing = null;
                        for (thumbs.items) |t| if (d.ptinrect(p, t.rect)) {
                            message = save(io, a, data, t.entry, is_mask, &buf) catch |err| @errorName(err);
                            break;
                        };
                    } else menu = Menu.open(screen, p, 4, 0, 0, &commands, &font);
                } else if (buttons & 8 != 0) first -|= 1 else if (buttons & 16 != 0) first = @min(first + 1, n -| 1) else if (buttons != 0) writing = null else {
                    dirty = false;
                    for (thumbs.items) |t| if (d.ptinrect(p, t.rect) != d.ptinrect(pointer, t.rect)) {
                        dirty = true;
                        message = "";
                        break;
                    };
                }
                pointer = p;
            },
        }
    }
}
