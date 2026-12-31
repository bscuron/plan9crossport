// Offline metadata used by the image directories in cmd/smugfs.
// All values and strings borrow their parsed document's lifetime.
const std = @import("std");
const Value = std.json.Value;
const Str = []const u8;
const Writer = std.Io.Writer;
const Alloc = std.mem.Allocator;

pub fn parse(a: Alloc, bytes: Str) !std.json.Parsed(Value) {
    return std.json.parseFromSlice(Value, a, bytes, .{ .duplicate_field_behavior = .use_first, .allocate = .alloc_always });
}

pub fn walk(root: Value, path: Str) ?Value {
    var v = root;
    var rest = path;
    while (rest.len != 0) {
        const end = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        if (end >= 128) return null;
        const elem = rest[0..end];
        rest = if (end < rest.len) rest[end + 1 ..] else "";
        v = switch (v) {
            .array => |list| blk: {
                const i = std.fmt.parseInt(usize, elem, 10) catch return null;
                if (i >= list.items.len) return null;
                break :blk list.items[i];
            },
            .object => |map| map.get(elem) orelse return null,
            else => return null,
        };
    }
    return v;
}

pub fn string(v: Value, path: Str) ?Str {
    const item = walk(v, path) orelse return null;
    return if (item == .string) item.string else null;
}

pub fn integer(v: Value, path: Str) i64 {
    const item = walk(v, path) orelse return -1;
    return switch (item) {
        .integer => |n| n,
        .float => |n| if (n >= -0x1p63 and n < 0x1p63) @intFromFloat(n) else -1,
        else => -1,
    };
}

pub fn byId(list: Value, id: i64) ?Value {
    if (list != .array or id < 0) return null;
    for (list.array.items) |entry| if (integer(entry, "id") == id) return entry;
    return null;
}

pub fn imageName(a: Alloc, image: Value, id: i64) ![]u8 {
    if (string(image, "FileName")) |name| if (name.len != 0) return a.dupe(u8, name);
    return std.fmt.allocPrint(a, "{d}.jpg", .{id});
}

const sizes = [_][2]Str{
    .{ "TinyURL", "tiny" },         .{ "ThumbURL", "thumb" },   .{ "SmallURL", "small" },     .{ "MediumURL", "medium" },
    .{ "LargeURL", "large" },       .{ "XLargeURL", "xlarge" }, .{ "X2LargeURL", "xxlarge" }, .{ "X3LargeURL", "xxxlarge" },
    .{ "OriginalURL", "original" },
};

pub fn bestUrl(image: Value) ?Str {
    var i: usize = sizes.len;
    while (i > 0) {
        i -= 1;
        if (string(image, sizes[i][0])) |s| return s;
    }
    return null;
}

pub fn writeUrls(out: *Writer, image: Value) !void {
    for (sizes) |pair| if (string(image, pair[0])) |s| try out.print("{s} {s}\n", .{ pair[1], s });
}

fn field(out: *Writer, image: Value, key: Str) !void {
    if (string(image, key)) |s| try out.print("{s}\t{s}\n", .{ key, s });
}

pub fn writeImageSettings(out: *Writer, image: Value) !void {
    for ([_]Str{ "id", "Position", "Serial" }) |key| try out.print("{s}\t{d}\n", .{ key, integer(image, key) });
    try out.print("Size\t{d}\t{d}x{d}\nHidden\t", .{ integer(image, "Size"), integer(image, "Width"), integer(image, "Height") });
    try printValue(out, walk(image, "Hidden"), 0, false);
    try out.writeByte('\n');
    for ([_]Str{ "Caption", "LastUpdated", "FileName", "MD5Sum", "Watermark", "Format", "Keywords", "Date", "AlbumURL" }) |key| try field(out, image, key);
    for (sizes) |pair| try field(out, image, pair[0]);
    try field(out, image, "Album");
}

// %J and %#J are diagnostic displays. Their trailing commas and unescaped
// strings are part of the bytes returned by the original ctl files.
fn printValue(out: *Writer, opt: ?Value, n: usize, pretty: bool) (Writer.Error || error{TooDeep})!void {
    if (n > 128) return error.TooDeep;
    const v = opt orelse return out.writeAll("nil");
    switch (v) {
        .string => |s| try out.print("\"{s}\"", .{s}),
        .integer => |number| try out.print("{d}", .{number}),
        .float => |number| try out.print("{d}", .{number}),
        .number_string => |number| try out.writeAll(number),
        .bool => |b| try out.writeAll(if (b) "true" else "false"),
        // parsename in the reference returns Jtrue for the token null.
        // Preserve that quirk only in the display, keeping JSON null typed.
        .null => try out.writeAll("true"),
        .array, .object => {
            const obj = v == .object;
            const values = if (obj) v.object.values() else v.array.items;
            try out.writeByte(if (obj) '{' else '[');
            for (values, 0..) |child, i| {
                if (pretty) {
                    try out.writeByte('\n');
                    try out.splatByteAll(' ', (n + 1) * 4);
                }
                if (obj) try out.print("\"{s}\" : ", .{v.object.keys()[i]});
                try printValue(out, child, n + 1, pretty);
                try out.writeByte(',');
            }
            if (pretty) if (values.len != 0) {
                try out.writeByte('\n');
                try out.splatByteAll(' ', n * 4);
            };
            try out.writeByte(if (obj) '}' else ']');
        },
    }
}

pub fn writeCtl(out: *Writer, value: Value) !void {
    try printValue(out, value, 0, true);
    try out.writeByte('\n');
}

test "smugfs walks arrays, preserves missing fields and prints the original compact display" {
    const t = std.testing;
    const doc = try parse(t.allocator,
        \\{"Images":[{"id":7,"Size":4.5,"Hidden":null},{"FileName":"a.jpg"}]}
    );
    defer doc.deinit();
    const v = doc.value;
    try t.expectEqual(7, integer(v, "Images/0/id"));
    try t.expectEqual(4, integer(v, "Images/0/Size"));
    try t.expectEqual(-1, integer(v, "Images/1/id"));
    try t.expectEqualStrings("a.jpg", string(v, "Images/1/FileName/").?);
    try t.expect(walk(v, "Images/2") == null);
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    try printValue(&w, v, 0, false);
    try t.expectEqualStrings(
        \\{"Images" : [{"id" : 7,"Size" : 4.5,"Hidden" : true,},{"FileName" : "a.jpg",},],}
    , w.buffered());
}

test "smugfs image settings preserve field order, fallback names and image resolution priority" {
    const t = std.testing;
    const doc = try parse(t.allocator,
        \\[{"id":9,"Size":99,"Width":10,"Height":5,"X2LargeURL":"b","Caption":"海","TinyURL":"a","Hidden":false}]
    );
    defer doc.deinit();
    const im = byId(doc.value, 9).?;
    const name = try imageName(t.allocator, im, 9);
    defer t.allocator.free(name);
    try t.expectEqualStrings("9.jpg", name);
    try t.expectEqualStrings("b", bestUrl(im).?);
    var buf: [512]u8 = undefined;
    var w = Writer.fixed(&buf);
    try writeUrls(&w, im);
    try t.expectEqualStrings("tiny a\nxxlarge b\n", w.buffered());
    w = Writer.fixed(&buf);
    try writeImageSettings(&w, im);
    try t.expectEqualStrings("id\t9\nPosition\t-1\nSerial\t-1\nSize\t99\t10x5\nHidden\tfalse\nCaption\t海\nTinyURL\ta\nX2LargeURL\tb\n", w.buffered());
}

test "smugfs control file indentation and first matching name" {
    const t = std.testing;
    const doc = try parse(t.allocator,
        \\{"Album":{"Title":"sun","Title":"moon"}}
    );
    defer doc.deinit();
    try t.expectEqualStrings("sun", string(doc.value, "Album/Title").?);
    var buf: [128]u8 = undefined;
    var out = Writer.fixed(&buf);
    try writeCtl(&out, doc.value);
    try t.expectEqualStrings("{\n    \"Album\" : {\n        \"Title\" : \"sun\",\n    },\n}\n", out.buffered());
    try t.expectError(error.SyntaxError, parse(t.allocator, "{} extra"));
}

/// Owns parsed replies keyed by the complete request. Returned values are
/// borrowed until the corresponding entry is evicted, flushed or replaced.
pub const ReplyCache = struct {
    const Entry = struct {
        node: std.DoublyLinkedList.Node = .{},
        request: Str,
        reply: std.json.Parsed(Value),
    };

    allocator: Alloc,
    limit: usize = 1000,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,
    recent: std.DoublyLinkedList = .{},

    pub fn deinit(self: *ReplyCache) void {
        self.flush(null);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    fn touch(self: *ReplyCache, entry: *Entry) void {
        self.recent.remove(&entry.node);
        self.recent.prepend(&entry.node);
    }

    pub fn get(self: *ReplyCache, request: Str) ?Value {
        const entry = self.entries.get(request) orelse return null;
        self.touch(entry);
        return entry.reply.value;
    }

    pub fn put(self: *ReplyCache, request: Str, bytes: Str) !void {
        if (self.limit == 0) return;
        const a = self.allocator;
        const reply = try parse(a, bytes);
        errdefer reply.deinit();
        if (self.entries.get(request)) |entry| {
            self.touch(entry);
            entry.reply.deinit();
            entry.reply = reply;
            return;
        }
        const key = try a.dupe(u8, request);
        errdefer a.free(key);
        const entry = try a.create(Entry);
        errdefer a.destroy(entry);
        entry.* = .{ .request = key, .reply = reply };
        try self.entries.put(a, key, entry);
        self.recent.prepend(&entry.node);
        while (self.entries.count() > self.limit) self.discard(@fieldParentPtr("node", self.recent.last.?));
    }

    fn discard(self: *ReplyCache, entry: *Entry) void {
        self.recent.remove(&entry.node);
        _ = self.entries.remove(entry.request);
        entry.reply.deinit();
        self.allocator.free(entry.request);
        self.allocator.destroy(entry);
    }

    pub fn flush(self: *ReplyCache, substring: ?Str) void {
        var node = self.recent.first;
        while (node) |n| {
            node = n.next;
            const entry: *Entry = @fieldParentPtr("node", n);
            if (substring == null or std.mem.indexOf(u8, entry.request, substring.?) != null) self.discard(entry);
        }
    }
};

test "smugfs reply cache owns input, promotes hits and invalidates matching requests" {
    const t = std.testing;
    var cache: ReplyCache = .{ .allocator = t.allocator, .limit = 3 };
    defer cache.deinit();
    var key = "albums.get&Id=1".*;
    var bytes = "{\"name\":\"sun\"}".*;
    try cache.put(&key, &bytes);
    @memset(&key, 'x');
    @memset(&bytes, 'x');
    try cache.put("images.get&Id=2", "[]");
    try cache.put("albums.get&Id=3", "[]");
    try t.expectEqualStrings("sun", string(cache.get("albums.get&Id=1").?, "name").?);
    try cache.put("images.get&Id=4", "[]");
    try t.expect(cache.get("images.get&Id=2") == null);
    try cache.put("images.get&Id=4", "42");
    try t.expectError(error.UnexpectedEndOfInput, cache.put("images.get&Id=4", "["));
    cache.flush("get&Id=1");
    try t.expect(cache.get("albums.get&Id=1") == null);
    try t.expect(cache.get("albums.get&Id=3") != null);
    cache.flush("albums.get&");
    try t.expectEqual(1, cache.entries.count());
    try t.expectEqual(42, cache.get("images.get&Id=4").?.integer);
    cache.flush(null);
    try t.expectEqual(0, cache.entries.count());
}
