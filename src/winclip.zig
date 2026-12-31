// Windows owns clipboard memory. Reading CF_UNICODETEXT requests any
// delayed rendering now, so the text survives the producing process.
// Never replace the user's other clipboard formats.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Handle = std.os.windows.HANDLE;
const unicode_text = 13;
const api = struct {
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
