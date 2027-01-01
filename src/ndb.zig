const std = @import("std");
const Io = std.Io;
const fmt = @import("format.zig");
const Alloc = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;
fn eq(x: Str, y: Str) bool {
    return std.mem.eql(u8, x, y);
}
pub const Tuple = struct {
    attr: Str,
    value: Str,
    line: usize,
    fn print(t: Tuple, out: *Io.Writer) !void {
        try fmt.fmtprint(out, "%s=%s ", &.{ .{ .str = t.attr }, .{ .str = t.value } });
    }
};
pub const Entry = struct {
    fields: []const Tuple,
    offset: usize,
    /// Preserve the entry, including its line bindings, in a caller-owned
    /// arena independent of the file snapshot and search cache.
    pub fn clone(e: Entry, a: Alloc) !Entry {
        const fields = try a.alloc(Tuple, e.fields.len);
        for (fields, e.fields) |*dst, src| {
            dst.* = try ndbnew(a, src.attr, src.value);
            dst.line = src.line;
        }
        return .{ .fields = fields, .offset = e.offset };
    }
    pub fn match(e: Entry, key: Str, value: Str) ?usize {
        for (e.fields, 0..) |t, i| if (eq(t.attr, key) and eq(t.value, value)) return i;
        return null;
    }
    pub fn lookup(e: Entry, index: usize, attr: Str) ?Str {
        return (ndbfindattr(e, index, attr) orelse return null).value;
    }
};

pub const Ndbalen = 32;
pub const Ndbvlen = 64;

/// Allocate independent tuple strings in the caller's arena.
pub fn ndbnew(a: Alloc, attr: ?Str, val: ?Str) !Tuple {
    const name = std.mem.sliceTo(attr orelse "", 0);
    var tuple = Tuple{ .attr = try a.dupe(u8, name[0..@min(name.len, Ndbalen - 1)]), .value = "", .line = 0 };
    if (val) |value| try ndbsetval(a, &tuple, value);
    return tuple;
}

/// The slice length supplies ndbsetval's byte count. Ndbvlen limits
/// bounded lookups only, not the tuple's stored value.
pub fn ndbsetval(a: Alloc, tuple: *Tuple, value: Str) !void {
    tuple.value = try a.dupe(u8, std.mem.sliceTo(value, 0));
}

/// Prefer the matching tuple's line, wrapping around to its beginning.
/// A null index searches in entry order. The result borrows the entry.
pub fn ndbfindattr(e: Entry, index: ?usize, attr: Str) ?*const Tuple {
    if (index) |i| {
        const line = e.fields[i].line;
        for (e.fields[i..]) |*t| {
            if (t.line != line) break;
            if (eq(t.attr, attr)) return t;
        }
        for (e.fields[0..i]) |*t| if (t.line == line and eq(t.attr, attr)) return t;
    }
    for (e.fields) |*t| if (eq(t.attr, attr)) return t;
    return null;
}

fn copyValue(buf: *[Ndbvlen]u8, value: Str) void {
    const n = @min(value.len, Ndbvlen - 1);
    @memcpy(buf[0..n], value[0..n]);
    @memset(buf[n..], 0);
}

pub fn ndblookval(e: Entry, index: ?usize, attr: Str, buf: *[Ndbvlen]u8) ?*const Tuple {
    const field = ndbfindattr(e, index, attr) orelse return null;
    copyValue(buf, field.value);
    return field;
}

/// The cursor borrows a parsed database or an ordered index result.
/// A match advances past its entire entry, including any duplicate keys.
pub const Search = struct {
    remaining: []const Entry,
    index: ?usize = null,
};

pub fn ndbsearch(db: []const Entry, s: *Search, key: Str, val: Str) ?Entry {
    s.* = .{ .remaining = db };
    return ndbsnext(s, key, val);
}

pub fn ndbsnext(s: *Search, key: Str, val: Str) ?Entry {
    while (s.remaining.len != 0) {
        const entry = s.remaining[0];
        s.remaining = s.remaining[1..];
        s.index = entry.match(key, val) orelse continue;
        return entry;
    }
    s.index = null;
    return null;
}

/// The complete value and optional matching entry borrow the database.
pub fn ndbgetvalue(db: []const Entry, search: ?*Search, key: Str, val: Str, attr: Str, found: ?*?Entry) ?Str {
    var scratch: Search = undefined;
    const s = search orelse &scratch;
    if (found) |p| p.* = null;
    var hit = ndbsearch(db, s, key, val);
    while (hit) |entry| : (hit = ndbsnext(s, key, val)) {
        const value = entry.lookup(s.index.?, attr) orelse continue;
        if (found) |p| p.* = entry;
        return value;
    }
    return null;
}

pub fn ndbgetval(db: []const Entry, search: ?*Search, key: Str, val: Str, attr: Str, buf: ?*[Ndbvlen]u8) ?Entry {
    var entry: ?Entry = null;
    const value = ndbgetvalue(db, search, key, val, attr, &entry) orelse {
        if (buf) |b| b[0] = 0;
        return null;
    };
    if (buf) |b| copyValue(b, value);
    return entry;
}

/// Transformations allocate tuple slices in the caller's arena and borrow
/// the original strings. The parsed entries remain available for searches.
pub fn ndbreorder(a: Alloc, e: Entry, index: usize) !Entry {
    if (index >= e.fields.len) return error.InvalidTuple;
    if (index == 0) return e;
    const line = e.fields[index].line;
    var start = index;
    while (start > 0 and e.fields[start - 1].line == line) start -= 1;
    var end = index + 1;
    while (end < e.fields.len and e.fields[end].line == line) end += 1;
    // Rotate the lines, then rotate the chosen line to start at index.
    const fields = try std.mem.concat(a, Tuple, &.{
        e.fields[index..end], e.fields[start..index], e.fields[end..], e.fields[0..start],
    });
    return .{ .fields = fields, .offset = e.offset };
}

pub fn ndbconcatenate(a: Alloc, left: Entry, right: Entry) !Entry {
    if (left.fields.len == 0) return right;
    if (right.fields.len == 0) return left;
    const fields = try std.mem.concat(a, Tuple, &.{ left.fields, right.fields });
    // Offsets from separately parsed files can collide. Give each line
    // a distinct identity, including the first line after the join.
    var line: usize = 0;
    var previous = fields[0].line;
    for (fields, 0..) |*field, i| {
        if (i == left.fields.len or (i > 0 and field.line != previous)) line += 1;
        previous = field.line;
        field.line = line;
    }
    return .{ .fields = fields, .offset = left.offset };
}

pub fn ndbsubstitute(a: Alloc, e: Entry, index: usize, replacement: []const Tuple) !Entry {
    if (index >= e.fields.len) return error.InvalidTuple;
    const fields = try std.mem.concat(a, Tuple, &.{ e.fields[0..index], replacement, e.fields[index + 1 ..] });
    for (fields[index..][0..replacement.len]) |*field| field.line = e.fields[index].line;
    return .{ .fields = fields, .offset = e.offset };
}

pub fn ndbdiscard(a: Alloc, e: Entry, index: usize) !Entry {
    return ndbsubstitute(a, e, index, &.{});
}

/// Numeric addresses bypass the database. For names, retain every IP in
/// the first entry with an address, in entry order including duplicates.
pub fn ndbgetipaddr(a: Alloc, db: []const Entry, name: Str) !?Entry {
    return ipAddresses(.{ .a = a, .entries = db }, name);
}

fn ipAddresses(db: Lookup, name: Str) !?Entry {
    const a = db.a;
    const attr = ipattr(name);
    if (eq(attr, "ip")) {
        const fields = try a.alloc(Tuple, 1);
        fields[0] = try ndbnew(a, "ip", name);
        return .{ .fields = fields, .offset = 0 };
    }
    const matches = try db.find(attr, name, true);
    if (matches.len == 0) return null;
    var fields: std.ArrayList(Tuple) = .empty;
    const hit = matches[0];
    for (hit.fields) |t| {
        // C ends the line after each address, even for adjacent IPs.
        if (eq(t.attr, "ip")) try fields.append(a, .{ .attr = t.attr, .value = t.value, .line = fields.items.len });
    }
    return .{ .fields = fields.items, .offset = hit.offset };
}

/// Tuples borrow the input bytes. Use an arena for the database lifetime.
pub fn parse(a: Alloc, bytes: Str) ![]const Entry {
    return parseBounded(a, bytes, @import("bio.zig").buffer_size, null);
}

// Brdline returns nil without consuming a line that exceeds its buffer.
// Indexed searches can still seek to an entry beyond that line.
// If offset is supplied, parse just one entry at that byte position and
// advance it to the first line of the next entry, as Brdline/Bseek do.
fn parseBounded(a: Alloc, bytes: Str, line_limit: usize, offset: ?*usize) ![]const Entry {
    var db: std.ArrayList(Entry) = .empty;
    var fields: std.ArrayList(Tuple) = .empty;
    var pos: usize = if (offset) |off| off.* else 0;
    var start: usize = pos;
    while (std.mem.indexOfScalar(u8, bytes[pos..@min(bytes.len, pos + line_limit)], '\n')) |len| {
        const line = pos;
        var s = bytes[pos..][0..len];
        pos += len + 1;
        if (s.len != 0 and s[0] == '#') continue;
        if (fields.items.len != 0 and (s.len == 0 or std.mem.indexOfScalar(u8, " \t\r", s[0]) == null)) {
            try db.append(a, .{ .fields = try fields.toOwnedSlice(a), .offset = start });
            if (offset) |off| {
                off.* = line;
                return db.items;
            }
            start = line;
        }
        while (true) {
            s = std.mem.trimStart(u8, s, " \t\r");
            if (s.len == 0 or s[0] == '#') break;
            const stop = std.mem.indexOfAny(u8, s, "= \t\r") orelse s.len;
            const attr = std.mem.sliceTo(s[0..@min(stop, Ndbalen - 1)], 0);
            s = std.mem.trimStart(u8, s[stop..], " \t\r");
            var value: Str = "";
            if (s.len != 0 and s[0] == '=') {
                s = s[1..];
                if (s.len != 0 and s[0] == '"') {
                    s = s[1..];
                    const end = std.mem.indexOfScalar(u8, s, '"') orelse s.len;
                    value = s[0..end];
                    s = s[@min(end + 1, s.len)..];
                } else if (s.len != 0 and s[0] != '#') {
                    const end = std.mem.indexOfAny(u8, s, " \t\r") orelse s.len;
                    value = s[0..end];
                    s = s[end..];
                }
            }
            try fields.append(a, .{ .attr = attr, .value = std.mem.sliceTo(value, 0), .line = line });
        }
    }
    if (offset) |off| off.* = pos;
    if (fields.items.len != 0) try db.append(a, .{ .fields = fields.items, .offset = start });
    return db.items;
}
// An indexed seek may leave the pre-parsed prefix of the file. Keep a
// byte offset for those reads and a direct array index for ordinary scans.
const Cursor = union(enum) { entry: usize, offset: usize };
const ExtraEntry = struct { entry: Entry, next: usize };

fn missingIndex(out: *Io.Writer, path: Str, key: Str) !void {
    try fmt.fmtprint(out, "Missing or out of date hash file %s.%s.\n", &.{ .{ .str = path }, .{ .str = key } });
}

const Source = struct {
    path: Str,
    entries: []const Entry,
    bytes: Str,
    mtime: u32,
    indexes: std.StringHashMapUnmanaged(?Index) = .empty,
    extra: std.AutoHashMapUnmanaged(usize, ExtraEntry) = .empty,
    read_ahead: usize = 0,

    fn load(io: Io, a: Alloc, path: Str) !Source {
        const cwd = Io.Dir.cwd();
        const info = try cwd.statFile(io, path, .{});
        const bytes = try cwd.readFileAlloc(io, path, a, .unlimited);
        return .{ .path = path, .entries = try parse(a, bytes), .bytes = bytes, .mtime = @import("metadata.zig").seconds(info, false) };
    }

    fn indexFor(src: Source, io: Io, a: Alloc, attr: Str) !?Index {
        const name = try std.fmt.allocPrint(a, "{s}.{s}", .{ src.path, attr[0..@min(attr.len, Ndbalen - 1)] });
        defer a.free(name);
        const bytes = Io.Dir.cwd().readFileAlloc(io, name, a, .limited(chain + 8)) catch return null;
        return Index.openHeader(bytes, src.mtime) orelse {
            a.free(bytes);
            return null;
        };
    }

    fn position(src: Source, off: usize) usize {
        var lo: usize = 0;
        var hi = src.entries.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (src.entries[mid].offset < off) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    fn at(src: *Source, a: Alloc, off: usize, cursor: ?*Cursor) !?Entry {
        const i = src.position(off);
        if (i < src.entries.len and src.entries[i].offset == off) {
            if (cursor) |c| c.* = .{ .entry = i + 1 };
            return src.entries[i];
        }
        if (cursor) |c| c.* = .{ .offset = off };
        if (off >= src.bytes.len or (off != 0 and src.bytes[off - 1] != '\n')) return null;
        if (src.extra.get(off)) |hit| {
            if (cursor) |c| c.* = .{ .offset = hit.next };
            return hit.entry;
        }
        var end = off;
        const hit = try parseBounded(a, src.bytes, @import("bio.zig").buffer_size, &end);
        if (hit.len == 0) return null;
        try src.extra.put(a, off, .{ .entry = hit[0], .next = end });
        if (cursor) |c| c.* = .{ .offset = end };
        return hit[0];
    }

    // ndbopen searches for database= and seeks back to zero. If the
    // following entry already starts in the first Brdline buffer, Bseek
    // only adjusts the buffer cursor. The underlying descriptor stays
    // ahead, which matters when ndbmkhash replaces that buffer.
    fn configReadAhead(src: Source, config: Entry) usize {
        const end = @min(src.bytes.len, @import("bio.zig").buffer_size);
        if (config.offset >= end) return 0;
        if (config.offset != 0 and (src.indexes.get("database") orelse null) != null) return 0;
        const first = config.fields[0].line;
        var pos = first;
        if (pos >= end) return 0;
        while (std.mem.indexOfScalar(u8, src.bytes[pos..end], '\n')) |n| {
            const line = src.bytes[pos..][0..n];
            if (pos != first and (line.len == 0 or std.mem.indexOfScalar(u8, " #\t\r", line[0]) == null)) return end;
            pos += n + 1;
        }
        return 0;
    }

    fn candidates(src: *Source, io: Io, a: Alloc, key: Str, val: Str, out: *Io.Writer) ![]const Entry {
        const slot = try src.indexes.getOrPut(a, key);
        if (!slot.found_existing) slot.value_ptr.* = try src.indexFor(io, a, key);
        if (slot.value_ptr.*) |index| {
            var matches: std.ArrayList(Entry) = .empty;
            var offsets = index.lookup(val);
            while (offsets.next()) |off| {
                const e = try src.at(a, off, null) orelse break;
                if (e.match(key, val) != null) try matches.append(a, e);
            }
            return matches.items;
        }
        if (src.bytes.len <= 128 * 1024) return src.entries;
        try missingIndex(out, src.path, key);
        return &.{};
    }
};

/// Only the first database entry controls ordering. Relative includes
/// are resolved against the opening file and are never recursive.
/// A null path marks an exact spelling of the original file name. A
/// relative name resolving to the same file opens a second copy.
fn configuredPaths(a: Alloc, path: Str, config: ?Entry) ![]const ?Str {
    var paths: std.ArrayList(?Str) = .empty;
    if (config) |entry| {
        for (entry.fields) |f| {
            if (!eq(f.attr, "file")) continue;
            if (eq(f.value, path)) {
                try paths.append(a, null);
                continue;
            }
            const name = if (std.fs.path.isAbsolute(f.value) or std.fs.path.dirname(path) == null) f.value else try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, f.value });
            try paths.append(a, name);
        }
    }
    return paths.items;
}

fn sources(io: Io, a: Alloc, path: Str, out: *Io.Writer) ![]Source {
    var main = try Source.load(io, a, path);
    var files: std.ArrayList(Source) = .empty;
    const config = try main.candidates(io, a, "database", "", out);
    var search: Search = undefined;
    const hit = ndbsearch(config, &search, "database", "");
    if (hit) |entry| main.read_ahead = main.configReadAhead(entry);
    const paths = try configuredPaths(a, path, hit);
    try files.append(a, main);
    for (paths) |name| {
        if (name == null) {
            if (files.items.len > 1 and eq(files.items[0].path, path)) {
                _ = files.orderedRemove(0);
                try files.append(a, main);
            }
            continue;
        }
        const child = Source.load(io, a, name.?) catch continue;
        try files.append(a, child);
    }
    return files.items;
}

/// Each file owns its handle, parse cursor and arena. Entries returned by
/// ndbparse borrow this arena until the file is reopened or closed.
pub const Ndb = struct {
    io: Io,
    gpa: Alloc,
    path: Str,
    next: ?*Ndb = null,
    arena: std.heap.ArenaAllocator,
    file: ?Io.File = null,
    source: Source,
    inode: Io.File.INode = 0,
    version: u32 = 0,
    cursor: Cursor = .{ .entry = 0 },
    generation: usize = 0,
    nohash: bool = false,
    cache: std.ArrayList(Cached) = .empty,

    /// The cursor borrows the query strings and writer. Returned entries
    /// remain valid until their source file is reopened or closed.
    pub fn search(db: *Ndb, key: Str, value: Str, log: *Io.Writer) FileSearch {
        return .{ .file = db, .key = key, .value = value, .log = log };
    }

    /// Look up addresses in configured file order. The returned fields
    /// belong to the supplied arena and survive reopening the database.
    pub fn getIpAddr(db: *Ndb, arena: Alloc, name: Str, log: *Io.Writer) !?Entry {
        return ipAddresses(.{ .a = arena, .indexed = .{ .db = db, .log = log } }, name);
    }

    /// Apply host, @name and inherited subnet lookups to this file chain.
    pub fn ipInfo(db: *Ndb, arena: Alloc, key: Str, value: Str, requested: []const Str, log: *Io.Writer) !?Entry {
        return collectIpInfo(.{ .a = arena, .indexed = .{ .db = db, .log = log } }, key, value, requested);
    }

    /// Read the next entry into a separate arena, retaining it after
    /// ndbreopen or ndbclose.
    pub fn parseOwned(db: *Ndb, arena: Alloc) !?Entry {
        const entry = try db.readEntry() orelse return null;
        return try entry.clone(arena);
    }

    fn readEntry(db: *Ndb) !?Entry {
        switch (db.cursor) {
            .entry => |i| {
                if (i >= db.source.entries.len) return null;
                db.cursor = .{ .entry = i + 1 };
                return db.source.entries[i];
            },
            .offset => |off| return db.source.at(db.arena.allocator(), off, &db.cursor),
        }
    }

    fn flushCache(db: *Ndb) void {
        for (db.cache.items) |item| item.deinit(db.gpa);
        db.cache.deinit(db.gpa);
        db.cache = .empty;
    }

    fn openOne(io: Io, gpa: Alloc, path: Str) !*Ndb {
        const db = try gpa.create(Ndb);
        errdefer gpa.destroy(db);
        const name = try gpa.dupe(u8, path);
        errdefer gpa.free(name);
        db.* = .{ .io = io, .gpa = gpa, .path = name, .arena = .init(gpa), .source = undefined };
        errdefer db.arena.deinit();
        try ndbreopen(db);
        return db;
    }

    fn qidVersion(info: Io.File.Stat) u32 {
        const seconds = info.mtime.toSeconds() +% info.ctime.toSeconds();
        return @truncate(@as(u64, @bitCast(seconds)));
    }
};

const Position = struct {
    cursor: usize = 0,
    offsets: ?Index.Offsets = null,
    index: ?usize = null,

    fn advance(pos: *Position, db: *Ndb, key: Str, value: Str) !?Entry {
        pos.index = null;
        while (true) {
            const entry = if (pos.offsets) |*offsets| blk: {
                const off = offsets.next() orelse return null;
                break :blk try db.source.at(db.arena.allocator(), off, &db.cursor) orelse return null;
            } else blk: {
                db.cursor = .{ .entry = pos.cursor };
                const e = try db.readEntry() orelse return null;
                pos.cursor += 1;
                break :blk e;
            };
            pos.index = entry.match(key, value) orelse continue;
            return entry;
        }
    }
};

// Like ndbcache.c, cache only the first hit and its continuation. Entries
// and indexes borrow the immutable snapshot, so eviction needs to release
// only the key and value. Reopening the file invalidates every position.
const Cached = struct {
    key: Str,
    value: Str,
    position: Position,
    entry: ?Entry,

    fn deinit(item: Cached, a: Alloc) void {
        a.free(item.key);
        a.free(item.value);
    }
};

pub const FileSearch = struct {
    file: ?*Ndb,
    key: Str,
    value: Str,
    log: *Io.Writer,
    position: Position = .{},
    generation: ?usize = null,
    index: ?usize = null,

    fn first(s: *FileSearch, db: *Ndb) !?Entry {
        const info = if (db.file) |file| file.stat(db.io) catch null else null;
        if (info == null or info.?.inode != db.inode or Ndb.qidVersion(info.?) != db.version)
            try ndbreopen(db);
        s.generation = db.generation;
        // hfopen runs before _ndbcachesearch. A new index is retained
        // for subsequent lookups even if this query resumes a cached scan.
        const a = db.arena.allocator();
        var index: ?Index = null;
        if (!db.nohash) {
            index = db.source.indexes.get(s.key) orelse null;
            if (index == null) {
                index = try db.source.indexFor(db.io, a, s.key);
                if (index != null) try db.source.indexes.put(a, try a.dupe(u8, s.key), index);
            }
        }
        for (db.cache.items, 0..) |item, i| {
            if (!eq(item.key, s.key) or !eq(item.value, s.value)) continue;
            _ = db.cache.orderedRemove(i);
            db.cache.insertAssumeCapacity(0, item);
            s.position = item.position;
            return item.entry;
        }
        s.position = .{ .offsets = if (index) |h| h.lookup(s.value) else null };
        const hit = if (index == null and db.source.bytes.len > 128 * 1024) blk: {
            try missingIndex(s.log, db.path, s.key);
            break :blk null;
        } else try s.position.advance(db, s.key, s.value);
        const key = try db.gpa.dupe(u8, s.key);
        errdefer db.gpa.free(key);
        const value = try db.gpa.dupe(u8, s.value);
        errdefer db.gpa.free(value);
        if (db.cache.items.len == 128) db.cache.pop().?.deinit(db.gpa);
        try db.cache.insert(db.gpa, 0, .{ .key = key, .value = value, .position = s.position, .entry = hit });
        // ndbsearch returns immediately if hfread cannot read the bucket.
        // A subsequent search sees the cached miss and tries the next file.
        if (s.position.offsets) |offsets| {
            if (offsets.missing_bucket) s.file = null;
        }
        return hit;
    }

    pub fn next(s: *FileSearch) !?Entry {
        s.index = null;
        while (s.file) |db| : (s.file = db.next) {
            if (s.generation) |n| if (n != db.generation) return error.DatabaseReopened;
            const hit = if (s.generation == null) try s.first(db) else try s.position.advance(db, s.key, s.value);
            if (hit) |entry| {
                s.index = s.position.index;
                return entry;
            }
            s.generation = null;
            if (s.file == null) break;
        }
        return null;
    }

    /// Like C ndbsearch/ndbsnext, return a result independent of the file.
    pub fn nextOwned(s: *FileSearch, arena: Alloc) !?Entry {
        const entry = try s.next() orelse return null;
        return try entry.clone(arena);
    }

    pub fn nextValueOwned(s: *FileSearch, a: Alloc, attr: Str) !?Str {
        return s.nextValueWithEntryOwned(a, attr, null);
    }

    /// File-backed ndbgetvalue. The full value and optional entry are
    /// independent copies in the caller's arena, even on a cache hit.
    pub fn nextValueWithEntryOwned(s: *FileSearch, arena: Alloc, attr: Str, found: ?*?Entry) !?Str {
        if (found) |entry| entry.* = null;
        const hit = try s.nextBinding(attr) orelse return null;
        const value = try arena.dupe(u8, hit.value);
        if (found) |entry| entry.* = try hit.entry.clone(arena);
        return value;
    }

    /// File-backed ndbgetval. Only the optional buffer is truncated.
    pub fn nextValOwned(s: *FileSearch, arena: Alloc, attr: Str, buf: ?*[Ndbvlen]u8) !?Entry {
        const hit = try s.nextBinding(attr) orelse {
            if (buf) |b| b[0] = 0;
            return null;
        };
        const entry = try hit.entry.clone(arena);
        if (buf) |b| copyValue(b, hit.value);
        return entry;
    }

    pub fn nextValue(s: *FileSearch, attr: Str) !?Str {
        const hit = try s.nextBinding(attr) orelse return null;
        return hit.value;
    }

    fn nextBinding(s: *FileSearch, attr: Str) !?struct { entry: Entry, value: Str } {
        while (try s.next()) |entry| {
            if (entry.lookup(s.index.?, attr)) |value| return .{ .entry = entry, .value = value };
        }
        return null;
    }
};

/// Equivalent to ndbopen(nil), with the effective PLAN9 root supplied by
/// the caller. Preserve the spelling of #9/ndb/local because file= entries
/// reorder the main database only on an exact string match.
pub fn ndbopenDefault(io: Io, gpa: Alloc, root: ?Str, out: *Io.Writer) !*Ndb {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = root orelse std.fs.path.dirname(try std.process.executableDirPathAlloc(io, a)) orelse ".";
    const path = try @import("path.zig").unsharp(a, prefix, "#9/ndb/local");
    return ndbopen(io, gpa, path, out);
}

pub fn ndbopen(io: Io, gpa: Alloc, path: Str, out: *Io.Writer) !*Ndb {
    const main = try Ndb.openOne(io, gpa, path);
    var first = main;
    var last = main;
    errdefer ndbclose(first);
    var config = main.search("database", "", out);
    const hit = try config.next();
    main.cursor = .{ .entry = 0 };
    for (try configuredPaths(main.arena.allocator(), main.path, hit)) |name| {
        if (name == null) {
            if (first == main and main.next != null) {
                first = main.next.?;
                last.next = main;
                main.next = null;
                last = main;
            }
            continue;
        }
        const child = Ndb.openOne(io, gpa, name.?) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        last.next = child;
        last = child;
    }
    return first;
}

pub fn ndbclose(head: ?*Ndb) void {
    var link = head;
    while (link) |db| {
        link = db.next;
        if (db.file) |file| file.close(db.io);
        db.flushCache();
        db.arena.deinit();
        db.gpa.free(db.path);
        db.gpa.destroy(db);
    }
}

/// Append a disjoint chain, transferring ownership to the returned head.
pub fn ndbcat(head: ?*Ndb, tail: ?*Ndb) ?*Ndb {
    var last = head orelse return tail;
    while (last.next) |next| last = next;
    last.next = tail;
    return head;
}

pub fn ndbreopen(db: *Ndb) !void {
    if (db.file) |file| file.close(db.io);
    db.file = null;
    db.cursor = .{ .entry = 0 };
    db.flushCache();
    db.generation +%= 1;
    _ = db.arena.reset(.free_all);
    db.source = .{ .path = db.path, .entries = &.{}, .bytes = "", .mtime = 0 };
    const file = try Io.Dir.cwd().openFile(db.io, db.path, .{});
    errdefer file.close(db.io);
    const info = try file.stat(db.io);
    var reader = file.reader(db.io, &.{});
    const a = db.arena.allocator();
    const bytes = try reader.interface.allocRemaining(a, .unlimited);
    db.source.entries = try parse(a, bytes);
    db.source.bytes = bytes;
    db.source.mtime = @import("metadata.zig").seconds(info, false);
    db.inode = info.inode;
    db.version = Ndb.qidVersion(info);
    db.file = file;
}

pub fn ndbparse(db: *Ndb) ?Entry {
    return db.readEntry() catch null;
}

pub fn ndbchanged(head: ?*const Ndb) bool {
    const first = head orelse return false;
    const file = first.file orelse return false;
    // Plan9port stats the head descriptor even when checking later links.
    const info = file.stat(first.io) catch return false;
    var link = head;
    while (link) |db| : (link = db.next) {
        if (db.inode != info.inode or db.version != Ndb.qidVersion(info)) return true;
    }
    return false;
}

/// ndbparse reads the first file in the database's configured order.
pub fn firstFile(io: Io, a: Alloc, path: Str, out: *Io.Writer) ![]const Entry {
    return (try sources(io, a, path, out))[0].entries;
}

pub fn open(io: Io, a: Alloc, path: Str) ![]const Entry {
    var discard = Io.Writer.Discarding.init(&.{});
    return flatten(a, try sources(io, a, path, &discard.writer));
}

fn flatten(a: Alloc, files: []const Source) ![]const Entry {
    var all: std.ArrayList(Entry) = .empty;
    for (files) |file| try all.appendSlice(a, file.entries);
    return all.items;
}

pub fn query(db: []const Entry, key: Str, val: Str, result: ?Str, out: *Io.Writer) !void {
    if (result) |attr| {
        const value = ndbgetvalue(db, null, key, val, attr, null) orelse return;
        return fmt.fmtprint(out, "%s\n", &.{.{ .str = value }});
    }
    var search: Search = undefined;
    var hit = ndbsearch(db, &search, key, val);
    while (hit) |e| : (hit = ndbsnext(&search, key, val)) {
        for (e.fields) |t| try t.print(out);
        try out.writeByte('\n');
    }
}

pub fn run(io: Io, gpa: Alloc, root: ?Str, argv: Args, out: *Io.Writer, ip: bool) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var args = argv;
    var path: ?Str = null;
    while (args.len != 0 and args[0].len > 1 and args[0][0] == '-') {
        const opt = args[0];
        args = args[1..];
        if (eq(opt, "--")) break;
        // ARGBEGIN skips unknown options and ARGF takes the rest of the
        // option word after f, or the next argument when f ends the word.
        if (std.mem.indexOfScalar(u8, opt, 'f')) |i| {
            if (i + 1 < opt.len) {
                path = opt[i + 1 ..];
            } else if (args.len != 0) {
                path = args[0];
                args = args[1..];
            } else path = null;
        }
    }
    if (if (ip) args.len < 3 else args.len < 2 or args.len > 4) {
        if (ip) std.debug.print("usage: ipquery attr value rattribute\n", .{}) else std.debug.print("usage: query attr value [returned attribute]\n", .{});
        return 1;
    }
    const db = (if (path) |name| ndbopen(io, gpa, name, out) else ndbopenDefault(io, gpa, root, out)) catch {
        std.debug.print("no db files\n", .{});
        return 1;
    };
    defer ndbclose(db);
    if (ip) {
        if (try db.ipInfo(a, args[0], args[1], args[2..], out)) |entry| {
            for (entry.fields) |field| try field.print(out);
        }
        try out.writeByte('\n');
    } else {
        const count = if (args.len == 4) @max(0, @import("strtol.zig").atoi(args[3])) else 1;
        for (0..count) |_| {
            var matches = db.search(args[0], args[1], out);
            if (args.len >= 3) {
                if (try matches.nextValue(args[2])) |value| try fmt.fmtprint(out, "%s\n", &.{.{ .str = value }});
            } else while (try matches.next()) |entry| {
                for (entry.fields) |field| try field.print(out);
                try out.writeByte('\n');
            }
        }
    }
    return 0;
}

test "ndb lookup chooses same-line values before entry defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const db = try parse(arena.allocator(), "sys=a tag=\"with spaces\"\n ip=1 ether=x\n ip=2 ether=y\n# ignored\nsys=b\n");
    try std.testing.expectEqual(2, db.len);
    const i = db[0].match("ip", "2").?;
    try std.testing.expectEqualStrings("y", db[0].lookup(i, "ether").?);
    try std.testing.expectEqualStrings("with spaces", db[0].lookup(i, "tag").?);
}

const net = @import("ip.zig");
/// libndb distinguishes names from numeric addresses before an @ lookup.
pub fn ipattr(name: Str) Str {
    var dot = false;
    var alpha = false;
    var colon = false;
    var hex = false;
    for (name) |c| switch (c) {
        '0'...'9' => {},
        'a'...'f', 'A'...'F' => hex = true,
        'g'...'z', 'G'...'Z', '-' => alpha = true,
        '.' => dot = true,
        ':' => colon = true,
        else => return "sys",
    };
    if (alpha) return if (dot) "dom" else "sys";
    return if (colon or (dot and !hex)) "ip" else "sys";
}

const Lookup = struct {
    a: Alloc,
    entries: []const Entry = &.{},
    indexed: ?struct { db: *Ndb, log: *Io.Writer } = null,

    fn find(db: Lookup, key: Str, value: Str, first_ip: bool) ![]const Entry {
        var matches: std.ArrayList(Entry) = .empty;
        if (db.indexed) |src| {
            var search = src.db.search(key, value, src.log);
            while (try search.next()) |e| {
                if (first_ip and e.lookup(search.index.?, "ip") == null) continue;
                try matches.append(db.a, try e.clone(db.a));
                if (first_ip) break;
            }
        } else {
            for (db.entries) |e| {
                const i = e.match(key, value) orelse continue;
                if (first_ip and e.lookup(i, "ip") == null) continue;
                try matches.append(db.a, e);
                if (first_ip) break;
            }
        }
        return matches.items;
    }
};

const Selection = struct {
    requested: []const Str,
    found: []bool,
    db: Lookup,
    fields: std.ArrayList(Tuple) = .empty,
    line: usize = 0,

    fn append(s: *Selection, attr: Str, value: Str) !void {
        try s.fields.append(s.db.a, .{ .attr = attr, .value = value, .line = s.line });
    }

    fn attribute(request: Str) Str {
        const name = if (std.mem.startsWith(u8, request, "@")) request[1..] else request;
        return name[0..@min(name.len, Ndbalen - 1)];
    }

    fn filter(s: *Selection, fields: []const Tuple, ignore: []const bool) !void {
        var prev: ?usize = null;
        for (fields) |t| {
            for (s.requested, 0..) |request, i| {
                if (ignore[i] or !eq(attribute(request), t.attr)) continue;
                if (prev != t.line) {
                    s.line += 1;
                    prev = t.line;
                }
                s.found[i] = true;
                if (std.mem.startsWith(u8, request, "@")) {
                    if (try ipAddresses(s.db, t.value)) |e| {
                        for (e.fields) |field| try s.append(t.attr, field.value);
                    }
                } else try s.append(t.attr, t.value);
                break;
            }
        }
    }

    fn result(s: Selection) ?Entry {
        if (s.fields.items.len == 0) return null;
        return .{ .fields = s.fields.items, .offset = 0 };
    }
};

/// Collect host attributes, then inherit missing ones from enclosing networks.
/// Prefix a requested attribute with @ to expand names to their IP addresses.
/// Allocate in an arena and retain the database and input strings for the result.
pub fn ndbipinfo(a: Alloc, entries: []const Entry, key: Str, val: Str, requested: []const Str) !?Entry {
    return collectIpInfo(.{ .a = a, .entries = entries }, key, val, requested);
}

fn collectIpInfo(db: Lookup, key: Str, val: Str, requested: []const Str) !?Entry {
    const a = db.a;
    const found = try a.alloc(bool, requested.len);
    @memset(found, false);
    const ignore = try a.dupe(bool, found);
    var sel = Selection{ .requested = requested, .found = found, .db = db };
    var ip: ?Str = null;
    for (try db.find(key, val, false)) |e| {
        const i = e.match(key, val) orelse continue;
        if (ip == null) ip = e.lookup(i, "ip") orelse continue;
        try sel.filter((try ndbreorder(a, e, i)).fields, ignore);
    }
    if (ip == null and eq(key, "ip")) {
        ip = val;
        try sel.filter(&.{try ndbnew(a, "ip", val)}, ignore);
    }
    if (ip) |value| {
        const address = net.parseip(value) catch return sel.result();
        var bits: usize = if (net.isv4(address)) 128 else 65;
        const min: usize = if (net.isv4(address)) 100 else 2;
        while (bits > min) : (bits -= 1) {
            if (std.mem.indexOfScalar(bool, found, false) == null) break;
            const prefix: u8 = @intCast(bits - 1);
            if ((prefix != 64 or net.isv4(address)) and address[prefix / 8] & (@as(u8, 128) >> @intCast(prefix % 8)) == 0) continue;
            const subnet = net.maskip(address, net.mask(prefix));
            var buf: [40]u8 = undefined;
            for (try db.find("ip", net.formatAddress(&buf, subnet), false)) |e| {
                if (e.lookup(0, "ipnet") == null) continue;
                const m = if (e.lookup(0, "ipmask")) |s| net.parseipmask(s) catch continue else net.mask(net.defmask(subnet));
                if (!std.mem.eql(u8, &net.maskip(m, net.mask(prefix)), &m)) continue;
                @memcpy(ignore, found);
                try sel.filter(e.fields, ignore);
            }
        }
        for (requested, found) |request, done| {
            if (!eq(Selection.attribute(request), "ipmask")) continue;
            if (!done) {
                sel.line += 1;
                try sel.append("ipmask", try std.fmt.allocPrint(a, "/{d}", .{net.defmask(address)}));
            }
            break;
        }
    }
    return sel.result();
}

const chain = 1 << 23;
const empty = chain | 1;

/// A Plan 9 hash file has an eight-byte header and little-endian 24-bit
/// offsets. Chain offsets are relative to the end of the header.
pub const Index = struct {
    table: Str,
    length: usize,

    pub fn init(data: Str, mtime: u32) ?Index {
        const index = openHeader(data, mtime) orelse return null;
        if (index.length > index.table.len / 3) return null;
        return index;
    }

    // hfopen validates the header, then hfread reads individual slots.
    // A complete early slot can be used even if a later one was truncated.
    fn openHeader(data: Str, mtime: u32) ?Index {
        if (data.len < 8 or std.mem.readInt(u32, data[0..4], .little) != mtime) return null;
        const length = std.mem.readInt(u32, data[4..8], .little);
        if (length == 0 or length > std.math.maxInt(usize) / 3) return null;
        return .{ .table = data[8..], .length = length };
    }

    fn slot(index: Index, off: usize) u24 {
        return std.mem.readInt(u24, index.table[off..][0..3], .little);
    }

    pub fn lookup(index: Index, value: Str) Offsets {
        const bucket = hash(value, index.length);
        const missing = bucket >= index.table.len / 3;
        return .{
            .index = index,
            .ptr = if (missing) empty else index.slot(bucket * 3),
            .min_chain = index.length * 3,
            .missing_bucket = missing,
        };
    }

    pub const Offsets = struct {
        index: Index,
        ptr: u24,
        min_chain: usize,
        missing_bucket: bool = false,

        pub fn next(it: *Offsets) ?usize {
            const ptr = it.ptr;
            it.ptr = empty;
            if (ptr == empty) return null;
            if (ptr & chain == 0) return ptr;
            const off: usize = ptr & ~@as(u24, chain);
            // mkhash appends pairs in order. Reject cycles, overlaps and
            // truncated pairs before following the next link.
            if (off < it.min_chain or off % 3 != 0 or off + 6 > it.index.table.len) return null;
            const entry = it.index.slot(off);
            if (entry & chain != 0) return null;
            it.min_chain = off + 6;
            it.ptr = it.index.slot(off + 3);
            return entry;
        }
    };
};

test "ndb index follows collisions and stops on stale or broken chains" {
    const t = std.testing;
    var bytes: [23]u8 = @splat(0);
    bytes[0] = 17;
    bytes[4] = 1;
    for ([_]u24{ chain | 3, 0, chain | 9, 33, 1024 }, 0..) |v, i| std.mem.writeInt(u24, bytes[8 + i * 3 ..][0..3], v, .little);
    try t.expect(Index.init(&bytes, 18) == null);
    try t.expect(Index.init(bytes[0..10], 17) == null);
    var it = Index.init(&bytes, 17).?.lookup("a");
    for ([_]usize{ 0, 33, 1024 }) |off| try t.expectEqual(off, it.next().?);
    try t.expect(it.next() == null);
    std.mem.writeInt(u24, bytes[14..17], chain | 3, .little);
    it = Index.init(&bytes, 17).?.lookup("a");
    try t.expectEqual(0, it.next().?);
    try t.expect(it.next() == null);
    it = Index.init(bytes[0..16], 17).?.lookup("a");
    try t.expect(it.next() == null);
}

pub const ndbhash = hash;
pub fn hash(value: Str, length: usize) usize {
    var h: u64 = 0;
    for (std.mem.sliceTo(value, 0)) |ch| h = h *% 13 +% ch -% 'a';
    return @intCast(h % length);
}
fn hashLength(entries: []const Entry, key: Str) usize {
    var length: usize = 1;
    for (entries) |entry| for (entry.fields) |t| {
        if (eq(t.attr, key)) length += 2;
    };
    return length;
}

pub fn mkhash(io: Io, gpa: Alloc, args: Args) !u8 {
    var discard = Io.Writer.Discarding.init(&.{});
    return mkhashOutput(io, gpa, args, &discard.writer);
}

pub fn mkhashOutput(io: Io, gpa: Alloc, args: Args, out: *Io.Writer) !u8 {
    if (args.len != 2) {
        std.debug.print("mkhash: usage file attribute\n", .{});
        return 1;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = Io.Dir.cwd();
    const stamp = @import("metadata.zig").Stamp;
    const before = stamp.get(io, args[0]) orelse {
        std.debug.print("mkhash: can't open {s}\n", .{args[0]});
        return 1;
    };
    if (before.size >= chain) return error.FileTooBig;
    const files = try sources(io, a, args[0], out);
    // A database entry can put another file first. Never install its
    // offsets as the index for the requested file.
    if (!std.meta.eql(before, stamp.get(io, files[0].path) orelse return error.FileNotFound)) {
        std.debug.print("mkhash: {s} changed underfoot\n", .{args[0]});
        return 1;
    }
    // ndbmkhash uses Binits with a 16 KiB buffer, including unget space.
    const bio = @import("bio.zig");
    const limit = 16 * 1024 - bio.unget_size;
    const suffix = files[0].bytes[files[0].read_ahead..];
    const entries: []const Entry = blk: {
        // A count pass that consumes no line leaves Bseek at the same
        // descriptor offset for the write pass too.
        if (std.mem.indexOfScalar(u8, suffix[0..@min(suffix.len, limit)], '\n') == null) break :blk &.{};
        var lines = std.mem.splitScalar(u8, files[0].bytes, '\n');
        while (lines.next()) |line| {
            if (line.len >= bio.buffer_size) break :blk try parseBounded(a, files[0].bytes, limit, null);
        }
        break :blk files[0].entries;
    };
    const counted = if (files[0].read_ahead == 0 or entries.len == 0) entries else try parseBounded(a, suffix, limit, null);
    const length = hashLength(counted, args[1]);
    if (length * 3 >= chain) return error.FileTooBig;
    // A shortened count pass can underestimate the number of collisions.
    const capacity = if (files[0].read_ahead == 0) length * 2 else length + hashLength(entries, args[1]);
    const slots = try a.alloc(u24, capacity);
    @memset(slots, empty);
    const tails = try a.alloc(usize, length);
    for (tails, 0..) |*tail, i| tail.* = i;
    var used = length;
    for (entries) |entry| for (entry.fields) |t| {
        if (!eq(t.attr, args[1])) continue;
        const bucket = hash(t.value, length);
        const last = tails[bucket];
        if (slots[last] != empty) {
            if ((used + 2) * 3 >= chain) return error.FileTooBig;
            slots[used] = slots[last];
            slots[last] = @intCast(chain | used * 3);
            tails[bucket] = used + 1;
            used += 2;
        }
        slots[tails[bucket]] = @intCast(entry.offset);
    };
    const bytes = try a.alloc(u8, 8 + 3 * used);
    std.mem.writeInt(u32, bytes[0..4], @truncate(@as(u96, @bitCast(@divFloor(before.mtime, std.time.ns_per_s)))), .little);
    std.mem.writeInt(u32, bytes[4..8], @intCast(length), .little);
    for (slots[0..used], 0..) |v, i| std.mem.writeInt(u24, bytes[8 + i * 3 ..][0..3], v, .little);
    if (!std.meta.eql(before, stamp.get(io, args[0]) orelse return error.FileNotFound)) {
        std.debug.print("mkhash: {s} changed underfoot\n", .{args[0]});
        return 1;
    }
    const path = try std.fmt.allocPrint(a, "{s}.{s}", .{ args[0], args[1] });
    const file = cwd.createFile(io, path, .{
        .read = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o664),
    }) catch {
        std.debug.print("mkhash: can't create {s}\n", .{path});
        return 1;
    };
    defer file.close(io);
    // The original writes the header and hash table separately. A write
    // failure leaves the successful prefix available to the reader.
    for ([_]Str{ bytes[0..8], bytes[8..] }) |part| {
        file.writeStreamingAll(io, part) catch {
            std.debug.print("mkhash: writing {s}\n", .{path});
            return 1;
        };
    }
    return 0;
}

fn classify(word: Str) Str {
    var alpha = false;
    var dot = false;
    var slash = false;
    for (word) |ch| switch (ch) {
        '.' => dot = true,
        '/' => slash = true,
        'A'...'Z', 'a'...'z', '-' => alpha = true,
        '0'...'9' => {},
        else => return "sys",
    };
    if (slash) return if (dot or std.mem.indexOfScalar(u8, word, '-') != null) "sys" else "dk";
    if (dot) return if (alpha) "dom" else "ip";
    return "sys";
}
fn printGroup(fields: []const Tuple, out: *Io.Writer) !void {
    var primary: ?usize = null;
    for (fields, 0..) |t, i| {
        if (!eq(t.attr, "sys")) continue;
        try fmt.fmtprint(out, "sys = %s\n", &.{.{ .str = t.value }});
        primary = i;
        break;
    }
    var tab = primary != null;
    for (fields, 0..) |t, i| {
        if (primary == i) continue;
        if (tab) try out.writeByte('\t');
        tab = true;
        if (eq(t.attr, "dk")) {
            // C compares the prefix through the last slash, including
            // the shorter "nj/" spelling, then checks the final name.
            const pos = std.mem.findScalarLast(u8, t.value, '/').? + 1;
            if (pos < t.value.len and (t.value[pos] == 'C' or t.value[pos] == 'R') and
                std.mem.startsWith(u8, "nj/astro/", t.value[0..pos])) try out.writeAll("flavor=console ");
        }
        try fmt.fmtprint(out, "%s=%s\n", &.{ .{ .str = t.attr }, .{ .str = t.value } });
    }
}
pub fn mkdb(io: Io, gpa: Alloc, out: *Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var input: @import("bio.zig").Input = undefined;
    input.init(io, Io.File.stdin());
    defer input.term();
    var group: std.ArrayList(Tuple) = .empty;
    while (try input.bio.rdline('\n')) |line| {
        // getfields mutates our input buffer. Its final slot keeps the
        // unsplit remainder, as in ndbmkdb's NFIELDS array.
        var fields: [64]Str = undefined;
        const n = @import("fields.zig").getfields(@constCast(line[0 .. line.len - 1]), &fields, true, " \t");
        var same = false;
        var count: usize = 0;
        for (fields[0..n]) |word| {
            if (word[0] == '#') break;
            count += 1;
            if (eq(classify(word), "dom") and (Entry{ .fields = group.items, .offset = 0 }).match("dom", word) != null) same = true;
        }
        if (!same) {
            try printGroup(group.items, out);
            group = .empty;
            _ = arena.reset(.retain_capacity);
        }
        for (fields[0..count]) |word| {
            const attr = classify(word);
            if ((Entry{ .fields = group.items, .offset = 0 }).match(attr, word) == null)
                try group.append(a, .{ .attr = attr, .value = try a.dupe(u8, word), .line = 0 });
        }
    }
    try printGroup(group.items, out);
    return 0;
}

test "ipattr treats hexadecimal-only names differently from alphabetic domains" {
    const t = std.testing;
    try t.expectEqualStrings("sys", ipattr("abc.def"));
    try t.expectEqualStrings("sys", ipattr("label_1.test"));
    try t.expectEqualStrings("dom", ipattr("a.example"));
    try t.expectEqualStrings("ip", ipattr("2001:db8::1"));
    try t.expectEqualStrings("ip", ipattr("192.0.2.12"));
}

test "ndbgetvalue skips missing attributes and resumes at the next entry" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const long = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789tail";
    const db = try parse(arena.allocator(), "sys=a other=x\ntag=default\n prev=one tag=early sys=a tag=" ++ long ++ " sys=a\nsys=a tag=next\n");
    var search: Search = undefined;
    var found: ?Entry = null;
    try t.expectEqualStrings(long, ndbgetvalue(db, &search, "sys", "a", "tag", &found).?);
    const e = found.?;
    try t.expectEqual(3, search.index.?);
    try t.expectEqualStrings("default", ndbfindattr(e, null, "tag").?.value);
    try t.expectEqualStrings("one", ndbfindattr(e, search.index, "prev").?.value);

    var buf: [Ndbvlen]u8 = @splat('!');
    try t.expect(ndblookval(e, search.index, "absent", &buf) == null);
    try t.expectEqual('!', buf[0]);
    try t.expectEqualStrings(long, ndblookval(e, search.index, "tag", &buf).?.value);
    try t.expectEqualStrings(long[0..63], std.mem.sliceTo(&buf, 0));
    const next = ndbsnext(&search, "sys", "a").?;
    try t.expectEqualStrings("next", next.lookup(search.index.?, "tag").?);
    try t.expect(ndbsnext(&search, "sys", "a") == null);

    try t.expectEqual(e.offset, ndbgetval(db, null, "sys", "a", "tag", &buf).?.offset);
    try t.expectEqualStrings(long[0..63], std.mem.sliceTo(&buf, 0));
    try t.expect(ndbgetval(db, null, "sys", "a", "absent", &buf) == null);
    try t.expectEqual(0, buf[0]);
    try t.expect(ndbgetvalue(db, null, "sys", "a", "absent", &found) == null);
    try t.expect(found == null);
}

test "tuple rotations, replacement and concatenation preserve line lookup" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const original = (try parse(a, "a=one tag=two\n tag=three b=four c=five\n d=six\n"))[0];
    const replacement = (try parse(a, "x=seven\n y=eight\n"))[0];
    const tail = (try parse(a, "tag=nine z=ten\n"))[0];
    const rotated = try ndbreorder(a, original, 3);
    try t.expectEqualStrings("five", rotated.fields[1].value);
    const changed = try ndbsubstitute(a, rotated, 1, replacement.fields);
    try t.expectEqual(changed.fields[0].line, changed.fields[2].line);
    try t.expectEqualStrings("three", changed.lookup(2, "tag").?);
    const trimmed = try ndbdiscard(a, changed, 1);
    const joined = try ndbconcatenate(a, trimmed, tail);
    const values = [_]Str{ "four", "eight", "three", "six", "one", "two", "nine", "ten" };
    const lines = [_]usize{ 0, 0, 0, 1, 2, 2, 3, 3 };
    for (joined.fields, values, lines) |field, value, line| {
        try t.expectEqualStrings(value, field.value);
        try t.expectEqual(line, field.line);
    }
    try t.expectEqualStrings("two", joined.lookup(4, "tag").?);
    try t.expectEqualStrings("nine", joined.lookup(7, "tag").?);
    try t.expectEqualStrings("one", original.fields[0].value);
    try t.expectError(error.InvalidTuple, ndbdiscard(a, original, original.fields.len));
}

test "ndbgetipaddr keeps all addresses from the first qualifying entry" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try parse(a, "sys=a\nip=192.0.2.3\n sys=a ip=192.0.2.4 ip=192.0.2.3\nsys=a ip=192.0.2.5\n");
    const entry = (try ndbgetipaddr(a, db, "a")).?;
    for (entry.fields, [_]Str{ "192.0.2.3", "192.0.2.4", "192.0.2.3" }, 0..) |field, value, line| {
        try t.expectEqual(line, field.line);
        try t.expectEqualStrings("ip", field.attr);
        try t.expectEqualStrings(value, field.value);
    }
    try t.expect(try ndbgetipaddr(a, db, "absent") == null);
    for ([_]Str{ "192.0.2.22", "2001:db8::42" }) |ip| {
        const literal = (try ndbgetipaddr(a, &.{}, ip)).?;
        try t.expectEqualStrings(ip, literal.fields[0].value);
    }
}

test "ndbipinfo keeps host lines ahead of inherited network attributes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const db = try parse(a, "sys=one tag=skipped\ntag=other\n gw=r sys=one ip=192.0.2.13 tag=host\n" ++
        "sys=one tag=again\nsys=r ip=192.0.2.1 ip=192.0.2.2\n" ++
        "ipnet=site ip=192.0.2.0 ipmask=255.255.255.0 tag=site dns=r\n");
    const attrs = &.{ "@gw", "tag", "ip", "@dns", "ipnet" };
    const info = (try ndbipinfo(a, db, "sys", "one", attrs)).?;
    const values = [_]Str{ "192.0.2.13", "host", "192.0.2.1", "192.0.2.2", "other", "again", "site", "192.0.2.1", "192.0.2.2" };
    const lines = [_]usize{ 1, 1, 1, 1, 2, 3, 4, 4, 4 };
    for (info.fields, values, lines) |field, value, line| {
        try t.expectEqualStrings(value, field.value);
        try t.expectEqual(line, field.line);
    }
    try t.expectEqualStrings("gw", info.fields[2].attr);
    try t.expectEqualStrings("dns", info.fields[8].attr);
    try t.expect(try ndbipinfo(a, db, "sys", "absent", attrs) == null);
    const fallback = (try ndbipinfo(a, db, "ip", "10.2.3.4", &.{ "ip", "@ipmask", "ipmask" })).?;
    try t.expectEqual(2, fallback.fields.len);
    try t.expectEqualStrings("/104", fallback.lookup(0, "ipmask").?);
}

// Zig's Windows backend supports timestamps on files but panics on
// Dir.setTimestamps. Close the writer before rechecking the open database.
fn changeFixtureTime(dir: Io.Dir) !void {
    const io = std.testing.io;
    const file = try dir.openFile(io, "main", .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(std.time.ns_per_s) } });
}

test "ndbopen orders files and ndbreopen only rewinds one cursor" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "main" });
    defer t.allocator.free(path);
    const config = try std.fmt.allocPrint(t.allocator, "database file=missing file=child file=\"{s}\"\nsys=parent\n", .{path});
    defer t.allocator.free(config);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main", .data = config });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child", .data = "sys=one\nsys=two\n" });
    var log = Io.Writer.Discarding.init(&.{});
    const db = try ndbopen(t.io, t.allocator, path, &log.writer);
    defer ndbclose(db);
    try t.expectEqualStrings("one", ndbparse(db).?.fields[0].value);
    try t.expectEqualStrings("two", ndbparse(db).?.fields[0].value);
    try t.expect(ndbparse(db) == null);
    const parent = db.next.?;
    try t.expectEqualStrings("database", ndbparse(parent).?.fields[0].attr);
    try t.expect(ndbchanged(db));
    try t.expect(!ndbchanged(parent));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child", .data = "sys=updated\n" });
    try ndbreopen(db);
    try t.expectEqualStrings("updated", ndbparse(db).?.fields[0].value);
    try t.expectEqualStrings("parent", ndbparse(parent).?.fields[0].value);
    try changeFixtureTime(tmp.dir);
    try t.expect(ndbchanged(parent));
    try ndbreopen(parent);
    try t.expect(!ndbchanged(parent));
    try t.expectEqualStrings("database", ndbparse(parent).?.fields[0].attr);
    const extra = try ndbopen(t.io, t.allocator, db.path, &log.writer);
    try t.expect(ndbcat(db, extra) == db);
    try t.expect(parent.next == extra);
    try t.expectEqualStrings("updated", ndbparse(extra).?.fields[0].value);
}

pub const dnsquery = @import("ndbdns.zig").dnsquery;

test {
    _ = @import("ndbdns.zig");
}

test "ndbnew and ndbsetval own the visible bytes and preserve long values" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var name = "abcdefghijklmnopqrstuvwxyz123456789".*;
    var initial = "abc".*;
    var tuple = try ndbnew(a, &name, &initial);
    name[0] = 'Z';
    initial[0] = 'z';
    try t.expectEqualStrings("abcdefghijklmnopqrstuvwxyz12345", tuple.attr);
    try t.expectEqualStrings("abc", tuple.value);
    var long: [120]u8 = @splat('z');
    try ndbsetval(a, &tuple, &long);
    long[0] = 'a';
    try t.expectEqual(120, tuple.value.len);
    try t.expectEqual(65, ndbhash(tuple.value, 107));
    try ndbsetval(a, &tuple, "a\x00b");
    try t.expectEqualStrings("a", tuple.value);
    try t.expectEqual(0, ndbhash("a\x00b", 107));
    try t.expectEqual(106, ndbhash("α", 107));
    try t.expectEqual(89, ndbhash("!tag", 107));
    const blank = try ndbnew(a, null, null);
    try t.expectEqualStrings("", blank.attr);
    try t.expectEqualStrings("", blank.value);
}

test "file searches cache first hits, resume across files and reread changed sources" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "main" });
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main", .data = "database file=child\nsys=a tag=first\nsys=b tag=skip\nsys=a tag=second\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "child", .data = "tag=other\n sys=a tag=third\n" });
    var log = Io.Writer.Discarding.init(&.{});
    const db = try ndbopen(t.io, t.allocator, path, &log.writer);
    defer ndbclose(db);
    try t.expectEqual(1, db.cache.items.len);
    for (0..2) |_| {
        var matches = db.search("sys", "a", &log.writer);
        for ([_]Str{ "first", "second", "third" }) |tag|
            try t.expectEqualStrings(tag, (try matches.nextValue("tag")).?);
        try t.expect(try matches.next() == null);
        try t.expectEqual(2, db.cache.items.len);
        try t.expectEqual(1, db.next.?.cache.items.len);
    }
    var cached = db.search("sys", "a", &log.writer);
    try t.expectEqualStrings("first", (try cached.nextValue("tag")).?);
    try t.expect(ndbparse(db) == null);
    for (0..130) |i| {
        var buf: [8]u8 = undefined;
        var miss = db.search("sys", try std.fmt.bufPrint(&buf, "{d}", .{i}), &log.writer);
        try t.expect(try miss.next() == null);
    }
    try t.expectEqual(128, db.cache.items.len);
    try t.expectEqualStrings("129", db.cache.items[0].value);
    try t.expectEqualStrings("2", db.cache.items[127].value);
    try t.expectEqualStrings("second", (try cached.nextValue("tag")).?);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main", .data = "sys=a tag=updated\n" });
    try changeFixtureTime(tmp.dir);
    var fresh = db.search("sys", "a", &log.writer);
    try t.expectEqualStrings("updated", (try fresh.nextValue("tag")).?);
    try t.expectEqual(1, db.cache.items.len);
    try t.expectError(error.DatabaseReopened, cached.next());
    try t.expectEqualStrings("third", (try fresh.nextValue("tag")).?);
}

test "open database address and subnet results outlive the original files" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "main" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "main", .data = "database file=addresses\nsys=one ip=192.0.2.13 dns=some.test dns=some.test\ndom=some.test\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "addresses", .data = "dom=some.test ip=192.0.2.21 ip=192.0.2.22\ndom=some.test ip=192.0.2.23\nipnet=site ip=192.0.2.0 ipmask=255.255.255.0\n" });
    var log = Io.Writer.Discarding.init(&.{});
    const addresses, const info = blk: {
        const db = try ndbopen(t.io, t.allocator, path, &log.writer);
        defer ndbclose(db);
        const addresses = (try db.getIpAddr(a, "some.test", &log.writer)).?;
        const info = (try db.ipInfo(a, "sys", "one", &.{ "ip", "@dns", "ipnet" }, &log.writer)).?;
        break :blk .{ addresses, info };
    };
    try t.expectEqual(2, addresses.fields.len);
    try t.expectEqualStrings("192.0.2.21", addresses.fields[0].value);
    try t.expectEqualStrings("192.0.2.22", addresses.fields[1].value);
    const values = [_]Str{ "192.0.2.13", "192.0.2.21", "192.0.2.22", "192.0.2.21", "192.0.2.22", "site" };
    for (info.fields, values) |field, value| try t.expectEqualStrings(value, field.value);
    try t.expectEqualStrings("ipnet", info.fields[5].attr);
}

test "indexed seeks resume past a long line and owned results survive closure" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try std.fs.path.joinZ(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "local" });
    const padding = try a.alloc(u8, 8191);
    @memset(padding, 'x');
    const text = try std.mem.concat(a, u8, &.{ "sys=one\n#", padding, "\nsys=target tag=hit\nsys=after\nsys=last\n" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "local", .data = text });
    try t.expectEqual(0, try mkhash(t.io, t.allocator, &.{ file, "sys" }));
    var log = Io.Writer.Discarding.init(&.{});
    const target, const after, const value = blk: {
        const db = try ndbopen(t.io, t.allocator, file, &log.writer);
        defer ndbclose(db);
        try t.expectEqualStrings("one", ndbparse(db).?.fields[0].value);
        try t.expect(ndbparse(db) == null);
        var search = db.search("sys", "target", &log.writer);
        const target = (try search.nextOwned(a)).?;
        const after = (try db.parseOwned(a)).?;
        var cached = db.search("sys", "target", &log.writer);
        const value = (try cached.nextValueOwned(a, "tag")).?;
        try t.expectEqualStrings("last", ndbparse(db).?.fields[0].value);
        try t.expect(ndbparse(db) == null);
        try ndbreopen(db);
        break :blk .{ target, after, value };
    };
    try t.expectEqualStrings("target", target.fields[0].value);
    try t.expectEqual(8201, target.offset);
    try t.expectEqualStrings("after", after.fields[0].value);
    try t.expectEqual(8220, after.offset);
    try t.expectEqualStrings("hit", value);
}

test "file ndbgetvalue and ndbgetval return the same entry and preserve continuation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "00000000000000000000000000000000000000000000000000000000000000000000000000000000";
    try tmp.dir.writeFile(t.io, .{ .sub_path = "db", .data = "sys=a\ntag=default\n tag=" ++ long ++ " sys=a\nsys=a tag=next\n" });
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "db" });
    var log = Io.Writer.Discarding.init(&.{});
    const db = try ndbopen(t.io, t.allocator, path, &log.writer);
    defer ndbclose(db);
    var matches = db.search("sys", "a", &log.writer);
    var found: ?Entry = null;
    const value = (try matches.nextValueWithEntryOwned(a, "tag", &found)).?;
    try t.expectEqualStrings("sys", found.?.fields[matches.index.?].attr);
    try t.expectEqualStrings("next", (try matches.next()).?.fields[1].value);
    var buf: [Ndbvlen]u8 = undefined;
    matches = db.search("sys", "a", &log.writer);
    const bounded = (try matches.nextValOwned(a, "tag", &buf)).?;
    try t.expectEqualStrings(long[0..63], std.mem.sliceTo(&buf, 0));
    try t.expectEqualStrings("next", (try matches.nextValOwned(a, "tag", null)).?.fields[1].value);
    matches = db.search("sys", "a", &log.writer);
    try t.expect(try matches.nextValOwned(a, "missing", &buf) == null);
    try t.expectEqual(0, buf[0]);
    var miss = found;
    try t.expect(try matches.nextValueWithEntryOwned(a, "tag", &miss) == null);
    try t.expect(miss == null);
    try ndbreopen(db);
    try t.expectEqualStrings(long, value);
    try t.expectEqualStrings("default", found.?.fields[0].value);
    try t.expectEqualStrings(long, bounded.fields[1].value);
    try t.expect(value.ptr != found.?.fields[1].value.ptr);
}

test "cached NDB lookup opens a new index without changing the cached continuation" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "db" });
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "db", .data = "sys=a tag=first\nsys=b tag=second\nsys=a tag=third\n" });
    var log = Io.Writer.Discarding.init(&.{});
    const db = try ndbopen(t.io, t.allocator, path, &log.writer);
    defer ndbclose(db);
    var scan = db.search("sys", "a", &log.writer);
    try t.expectEqualStrings("first", (try scan.nextValue("tag")).?);

    // A current one-slot index with no entries distinguishes an indexed
    // miss from a linear search of the underlying data.
    var index: [11]u8 = undefined;
    std.mem.writeInt(u32, index[0..4], db.source.mtime, .little);
    std.mem.writeInt(u32, index[4..8], 1, .little);
    std.mem.writeInt(u24, index[8..11], empty, .little);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "db.sys", .data = &index });
    var cached = db.search("sys", "a", &log.writer);
    try t.expectEqualStrings("first", (try cached.nextValue("tag")).?);
    try tmp.dir.deleteFile(t.io, "db.sys");
    try t.expectEqualStrings("third", (try cached.nextValue("tag")).?);
    var indexed = db.search("sys", "b", &log.writer);
    try t.expect(try indexed.next() == null);
    try ndbreopen(db);
    var fresh = db.search("sys", "b", &log.writer);
    try t.expectEqualStrings("second", (try fresh.nextValue("tag")).?);
}
