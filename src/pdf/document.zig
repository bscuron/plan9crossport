// Reader for unencrypted PDF page trees, indirect objects and page streams.
// Object values borrow the input or inflated object-stream storage in the arena.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;
const Alloc = std.mem.Allocator;
pub fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}
pub fn starts(a: Str, b: Str) bool {
    return std.mem.startsWith(u8, a, b);
}
const space = " \r\n\t\x0c\x00";
const breaks = space ++ "()<>[]{}/%";
pub const Lexer = struct {
    data: Str,
    fn skip(l: *Lexer) void {
        while (true) {
            l.data = std.mem.trimStart(u8, l.data, space);
            if (!starts(l.data, "%")) break;
            l.data = l.data[std.mem.findAny(u8, l.data, "\r\n") orelse l.data.len ..];
        }
    }
    pub fn next(l: *Lexer) ?Str {
        l.skip();
        const s = l.data;
        if (s.len == 0) return null;
        var end: usize = 1;
        switch (s[0]) {
            '(' => {
                var depth: usize = 1;
                while (end < s.len and depth != 0) {
                    switch (s[end]) {
                        '(' => depth += 1,
                        ')' => depth -= 1,
                        '\\' => if (end + 1 < s.len) {
                            end += 1;
                        },
                        else => {},
                    }
                    end += 1;
                }
            },
            '<' => if (starts(s, "<<")) {
                end = 2;
            } else if (std.mem.findScalar(u8, s, '>')) |i| {
                end = i + 1;
            } else {
                end = s.len;
            },
            '>' => if (starts(s, ">>")) {
                end = 2;
            },
            ')', '[', ']', '{', '}' => {},
            else => end = if (std.mem.findAny(u8, s[1..], breaks)) |i| i + 1 else s.len,
        }
        l.data = s[end..];
        return s[0..end];
    }
    pub fn value(l: *Lexer) ?Str {
        l.skip();
        const before = l.data;
        const head = l.next() orelse return null;
        if (eq(head, "[") or eq(head, "<<")) {
            var depth: usize = 1;
            while (depth > 0) {
                const tok = l.next() orelse return null;
                if (eq(tok, "[") or eq(tok, "<<")) depth += 1;
                if (eq(tok, "]") or eq(tok, ">>")) depth -= 1;
            }
        } else if (std.ascii.isDigit(head[0])) {
            var look = l.*;
            const gen = look.next() orelse return head;
            if (std.ascii.isDigit(gen[0]) and eq(look.next() orelse "", "R")) l.* = look;
        }
        return before[0 .. before.len - l.data.len];
    }
    pub fn array(data: Str) Lexer {
        return .{ .data = if (data.len >= 2 and data[0] == '[' and data[data.len - 1] == ']') data[1 .. data.len - 1] else "" };
    }
};
pub fn get(dict: Str, key: Str) Str {
    if (!starts(dict, "<<")) return "";
    var l = Lexer{ .data = dict[2..] };
    while (l.next()) |k| {
        if (k[0] != '/') return "";
        const v = l.value() orelse return "";
        if (eq(k, key)) return v;
    }
    return "";
}
pub fn ref(s: Str) ?u32 {
    if (s.len == 0 or s[s.len - 1] != 'R') return null;
    var l = Lexer{ .data = s };
    const id = std.fmt.parseInt(u32, l.next() orelse return null, 10) catch return null;
    _ = l.next() orelse return null;
    return if (eq(l.next() orelse "", "R")) id else null;
}
pub fn num(s: Str) !f64 {
    const v = try std.fmt.parseFloat(f64, s);
    if (!std.math.isFinite(v) or @abs(v) > 1e9) return error.InvalidNumber;
    return v;
}
pub const Object = struct {
    value: Str,
    stream: ?Str = null,
    pub fn contents(o: Object, a: Alloc) !Str {
        const result = try @import("filters.zig").decode(a, o);
        if (result.jpeg) return error.UnsupportedFilter;
        return result.data;
    }
};
pub const Page = struct {
    dict: Str,
    box: Str = "",
    crop: Str = "",
    resources: Str = "",
    rotate: i32 = 0,
};
pub const Document = struct {
    a: Alloc,
    objects: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    pages: std.ArrayList(Page) = .empty,
    root: Str = "",
    visits: usize = 0,
    pub fn resolve(d: *const Document, s: Str) Str {
        var data = s;
        for (0..16) |_| {
            const id = ref(data) orelse return data;
            data = (d.objects.get(id) orelse return "").value;
        }
        return "";
    }
    fn scan(d: *Document, bytes: Str) !void {
        var l = Lexer{ .data = bytes };
        var compressed: std.ArrayList(Object) = .empty;
        while (l.next()) |tok| {
            if (eq(tok, "trailer")) {
                const trailer = l.value() orelse return error.InvalidTrailer;
                if (get(trailer, "/Encrypt").len != 0) return error.EncryptedPdf;
                if (get(trailer, "/Root").len != 0) d.root = get(trailer, "/Root");
                continue;
            }
            const id = std.fmt.parseInt(u32, tok, 10) catch continue;
            var look = l;
            _ = std.fmt.parseInt(u32, look.next() orelse break, 10) catch continue;
            if (!eq(look.next() orelse break, "obj")) continue;
            l = look;
            const val = l.value() orelse return error.InvalidObject;
            var obj = Object{ .value = val };
            const kind = get(val, "/Type");
            if (eq(kind, "/Catalog")) d.root = val;
            if (eq(kind, "/XRef")) {
                if (get(val, "/Encrypt").len != 0) return error.EncryptedPdf;
                if (get(val, "/Root").len != 0) d.root = get(val, "/Root");
            }
            const end = l.next() orelse return error.InvalidObject;
            if (eq(end, "stream")) {
                if (starts(l.data, "\r")) l.data = l.data[1..];
                if (starts(l.data, "\n")) l.data = l.data[1..];
                const n = std.fmt.parseInt(usize, d.resolve(get(val, "/Length")), 10) catch std.mem.find(u8, l.data, "endstream") orelse return error.InvalidStream;
                if (n > l.data.len) return error.InvalidStream;
                obj.stream = l.data[0..n];
                l.data = l.data[n..];
                if (!eq(l.next() orelse "", "endstream") or !eq(l.next() orelse "", "endobj")) return error.InvalidStream;
            } else if (!eq(end, "endobj")) return error.InvalidObject;
            try d.objects.put(d.a, id, obj);
            if (eq(kind, "/ObjStm")) try compressed.append(d.a, obj);
        }
        for (compressed.items) |obj| {
            const data = try obj.contents(d.a);
            const n = try std.fmt.parseInt(usize, get(obj.value, "/N"), 10);
            const start = try std.fmt.parseInt(usize, get(obj.value, "/First"), 10);
            if (start > data.len) return error.InvalidObjectStream;
            var header = Lexer{ .data = data[0..start] };
            for (0..n) |_| {
                const id = try std.fmt.parseInt(u32, header.next() orelse return error.InvalidObjectStream, 10);
                const offset = try std.fmt.parseInt(usize, header.next() orelse return error.InvalidObjectStream, 10);
                if (offset >= data.len - start) return error.InvalidObjectStream;
                var inner = Lexer{ .data = data[start + offset ..] };
                const value = inner.value() orelse return error.InvalidObjectStream;
                _ = try d.objects.getOrPutValue(d.a, id, .{ .value = value });
            }
        }
    }
    fn visit(d: *Document, node: Str, parent: Page, depth: usize) !void {
        d.visits += 1;
        if (depth > 64 or d.visits > 100000) return error.InvalidPageTree;
        const dict = d.resolve(node);
        var page = parent;
        page.dict = dict;
        const box = d.resolve(get(dict, "/MediaBox"));
        if (box.len != 0) page.box = box;
        const crop = d.resolve(get(dict, "/CropBox"));
        if (crop.len != 0) page.crop = crop;
        const resources = d.resolve(get(dict, "/Resources"));
        if (resources.len != 0) page.resources = resources;
        page.rotate = std.fmt.parseInt(i32, d.resolve(get(dict, "/Rotate")), 10) catch parent.rotate;
        if (eq(get(dict, "/Type"), "/Page")) return d.pages.append(d.a, page);
        var kids = Lexer.array(d.resolve(get(dict, "/Kids")));
        while (kids.value()) |kid| try d.visit(kid, page, depth + 1);
    }
    pub fn parse(a: Alloc, bytes: Str) !Document {
        var d = Document{ .a = a };
        try d.scan(bytes);
        const pages = get(d.resolve(d.root), "/Pages");
        try d.visit(pages, .{ .dict = "" }, 0);
        if (d.pages.items.len == 0) return error.NoPages;
        return d;
    }
};
test "page trees follow Kids order and inherit media boxes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const d = try Document.parse(arena.allocator(), "%PDF-1.3\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[4 0 R 3 0 R]/MediaBox[0 0 612 792]>>endobj\n3 0 obj<</Type/Page/Rotate 90>>endobj\n4 0 obj<</Type/Page>>endobj\ntrailer<</Root 1 0 R>>");
    try std.testing.expectEqual(@as(usize, 2), d.pages.items.len);
    try std.testing.expectEqualStrings("[0 0 612 792]", d.pages.items[0].box);
    try std.testing.expectEqual(@as(i32, 90), d.pages.items[1].rotate);
}

/// Iterate decoded bytes without allocating a second copy of a string.
pub const ByteString = struct {
    data: Str,
    hex: bool,

    pub fn init(token: Str) !ByteString {
        if (token.len < 2) return error.InvalidString;
        const hex = token[0] == '<' and token[token.len - 1] == '>';
        if (!hex and !(token[0] == '(' and token[token.len - 1] == ')')) return error.InvalidString;
        return .{ .data = token[1 .. token.len - 1], .hex = hex };
    }
    pub fn next(it: *ByteString) !?u8 {
        const s = &it.data;
        if (it.hex) {
            var high: ?u8 = null;
            while (s.len > 0) {
                const c = s.*[0];
                s.* = s.*[1..];
                if (c == 0 or std.ascii.isWhitespace(c)) continue;
                const nibble = try std.fmt.charToDigit(c, 16);
                if (high) |h| return h | nibble;
                high = nibble << 4;
            }
            return high;
        }
        while (s.len > 0) {
            if (starts(s.*, "\\\r\n")) {
                s.* = s.*[3..];
                continue;
            }
            if (starts(s.*, "\\\n") or starts(s.*, "\\\r")) {
                s.* = s.*[2..];
                continue;
            }
            if (s.*[0] == '\r') {
                s.* = s.*[if (starts(s.*, "\r\n")) @as(usize, 2) else 1..];
                return '\n';
            }
            if (s.len >= 2 and s.*[0] == '\\') {
                const escaped: ?u8 = switch (s.*[1]) {
                    'n' => '\n',
                    'r' => '\r',
                    't' => '\t',
                    'b' => 8,
                    'f' => 12,
                    else => null,
                };
                if (escaped) |c| {
                    s.* = s.*[2..];
                    return c;
                }
            }
            return try @import("../postscript/dpost.zig").character(s);
        }
        return null;
    }
};
