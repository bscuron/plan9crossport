// Windows owns clipboard memory. Reading CF_UNICODETEXT requests any
// delayed rendering now, so the text survives the producing process.
// The snarfer monitor never replaces clipboard formats.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Handle = std.os.windows.HANDLE;
const unicode_text = 13;
const api = struct {
    extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
    extern "user32" fn SetClipboardData(u32, Handle) callconv(.winapi) ?Handle;
    extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?Handle;
    extern "kernel32" fn GlobalFree(Handle) callconv(.winapi) ?Handle;
    extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) u32;
    extern "user32" fn IsClipboardFormatAvailable(u32) callconv(.winapi) i32;
    extern "user32" fn OpenClipboard(?std.os.windows.HWND) callconv(.winapi) i32;
    extern "user32" fn CloseClipboard() callconv(.winapi) i32;
    extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?Handle;
    extern "kernel32" fn GlobalLock(Handle) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GlobalSize(Handle) callconv(.winapi) usize;
    extern "kernel32" fn GlobalUnlock(Handle) callconv(.winapi) i32;
};
fn decode(a: Alloc, words: []const u16) ![]u8 {
    const end = std.mem.findScalar(u16, words, 0) orelse return error.UnterminatedText;
    return std.unicode.wtf16LeToWtf8Alloc(a, words[0..end]);
}
fn read(a: Alloc) !?[]u8 {
    if (api.IsClipboardFormatAvailable(unicode_text) == 0) return null;
    if (api.OpenClipboard(null) == 0) return error.ClipboardBusy;
    defer _ = api.CloseClipboard();
    const handle = api.GetClipboardData(unicode_text) orelse return null;
    const n = api.GlobalSize(handle) / 2;
    if (n == 0) return null;
    const raw = api.GlobalLock(handle) orelse return error.ClipboardBusy;
    defer _ = api.GlobalUnlock(handle);
    const words: [*]const u16 = @ptrCast(@alignCast(raw));
    return try decode(a, words[0..n]);
}
pub fn run(io: Io, a: Alloc, verbose: bool, out: *Io.Writer) !u8 {
    var last: ?u32 = null;
    while (true) {
        const sequence = api.GetClipboardSequenceNumber();
        if (last == null or sequence != last.?) {
            const data = read(a) catch |err| switch (err) {
                error.ClipboardBusy => {
                    try Io.sleep(io, .fromMilliseconds(20), .awake);
                    continue;
                },
                error.UnterminatedText => null,
                else => return err,
            };
            if (data) |text| {
                defer a.free(text);
                if (last != null and verbose) {
                    try out.print("snarf{{{s}}}\n", .{text});
                    try out.flush();
                }
            }
            last = sequence;
        }
        try Io.sleep(io, .fromMilliseconds(100), .awake);
    }
}
test "Unicode clipboard text ends before padding and joins surrogate pairs" {
    const t = std.testing;
    const text = try decode(t.allocator, &.{ 0x03b1, 0xd83d, 0xde80, 0, 0x1234 });
    defer t.allocator.free(text);
    try t.expectEqualStrings("α🚀", text);
    try t.expectError(error.UnterminatedText, decode(t.allocator, &.{65}));
}

// The Windows text format uses CRLF, while Plan 9 snarf uses LF.
fn encode(a: Alloc, data: []const u8) ![:0]u16 {
    if (std.mem.findScalar(u8, data, 0) != null) return error.EmbeddedNul;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    for (data, 0..) |c, i| {
        if (c == '\n' and (i == 0 or data[i - 1] != '\r')) try buf.append(a, '\r');
        try buf.append(a, c);
    }
    return std.unicode.wtf8ToWtf16LeAllocZ(a, buf.items);
}

fn normalize(data: []u8) []const u8 {
    var n: usize = 0;
    for (data, 0..) |c, i| {
        if (c == '\r' and i + 1 < data.len and data[i + 1] == '\n') continue;
        data[n] = c;
        n += 1;
    }
    return data[0..n];
}

pub fn snarf(a: Alloc, out: *std.ArrayList(u8)) !void {
    const value = try read(a);
    defer if (value) |data| a.free(data);
    out.clearRetainingCapacity();
    if (value) |data| try out.appendSlice(a, normalize(data));
}

// Only an explicit write from a graphical devdraw client replaces the clipboard.
pub fn write(a: Alloc, hwnd: std.os.windows.HWND, data: []const u8) !void {
    const words = try encode(a, data);
    defer a.free(words);
    const size = (words.len + 1) * 2;
    const mem = api.GlobalAlloc(2, size) orelse return error.OutOfMemory;
    errdefer _ = api.GlobalFree(mem);
    const dest: [*]u16 = @ptrCast(@alignCast(api.GlobalLock(mem) orelse return error.ClipboardBusy));
    @memcpy(dest[0 .. words.len + 1], words[0 .. words.len + 1]);
    _ = api.GlobalUnlock(mem);
    if (api.OpenClipboard(hwnd) == 0) return error.ClipboardBusy;
    defer _ = api.CloseClipboard();
    if (api.EmptyClipboard() == 0) return error.ClipboardBusy;
    _ = api.SetClipboardData(unicode_text, mem) orelse return error.ClipboardWriteFailed;
    // Ownership transfers to Windows on success.
}

test "snarf translates newlines without doubling CRLF or dropping isolated CR" {
    const t = std.testing;
    const encoded = try encode(t.allocator, "\nα🚀\r\n\rZ");
    defer t.allocator.free(encoded);
    const decoded = try decode(t.allocator, encoded[0 .. encoded.len + 1]);
    defer t.allocator.free(decoded);
    try t.expectEqualStrings("\r\nα🚀\r\n\rZ", decoded);
    try t.expectEqualStrings("\nα🚀\n\rZ", normalize(decoded));
    try t.expectError(error.EmbeddedNul, encode(t.allocator, "a\x00b"));
}
