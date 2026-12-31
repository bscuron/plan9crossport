// A foreground Venti service backed by Plan 9 arena partitions. Rebuild
// the lookup table from the clump log when opening a partition.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const vt = @import("venti.zig");
const va = @import("ventiarena.zig");
const Disk = @import("diskfs.zig").Disk;
const Score = vt.Score;

const Location = struct { arena: *const va.Arena, offset: u64, cached: ?*Lump = null };
const Lump = struct {
    node: std.DoublyLinkedList.Node = .{},
    key: Key,
    bytes: []u8,
};
const Cache = @import("diskfs.zig").Cache;
const Key = struct { score: Score, kind: u8 };
const Volume = struct { file: Io.File, part: va.Partition, cache: ?Cache = null };
const Compression = struct {
    encoder: @import("whack.zig").Encoder,
    buffer: [56 * 1024]u8,
};
const Store = struct {
    compression: ?*Compression = null,
    io: Io,
    a: Alloc,
    verbose: bool = false,
    readonly: bool = true,
    failed: bool = false,
    online: ?@import("ventiindexcmd.zig").Online = null,
    volumes: std.ArrayList(Volume) = .empty,
    index: std.AutoHashMapUnmanaged(Key, Location) = .empty,
    lock: Io.Mutex = .init,
    lumps: std.DoublyLinkedList = .{},
    used: u64 = 0,
    limit: u64 = 0,
    paged: bool = false,

    fn evict(s: *Store) void {
        const lump: *Lump = @fieldParentPtr("node", s.lumps.popLast().?);
        if (s.paged) {
            _ = s.index.remove(lump.key);
        } else s.index.getPtr(lump.key).?.cached = null;
        s.used -= @sizeOf(Lump) + lump.bytes.len;
        s.a.free(lump.bytes);
        s.a.destroy(lump);
    }
    fn remember(s: *Store, key: Key, loc: Location, data: Str) void {
        const need = data.len + @sizeOf(Lump);
        if (need > s.limit) return;
        while (s.used > s.limit - need) s.evict();
        // Cache misses must still succeed under memory pressure.
        const l = s.a.create(Lump) catch return;
        const bytes = s.a.dupe(u8, data) catch {
            s.a.destroy(l);
            return;
        };
        if (s.paged) s.index.put(s.a, key, loc) catch {
            s.a.free(bytes);
            s.a.destroy(l);
            return;
        };
        l.* = .{ .bytes = bytes, .key = key };
        s.lumps.prepend(&l.node);
        s.used += need;
        s.index.getPtr(key).?.cached = l;
    }

    fn initBlocks(s: *Store, bytes: u64) !void {
        const share = bytes / s.volumes.items.len;
        for (s.volumes.items) |*vol| {
            const bs = vol.part.blocksize;
            const count = std.math.cast(usize, share / bs) orelse return error.BadSize;
            if (count == 0) continue;
            const disk = Disk{ .io = s.io, .source = .{ .file = vol.file }, .size = (try vol.file.stat(s.io)).size };
            vol.cache = try Cache.init(s.a, disk, bs, count);
        }
    }

    fn deinit(s: *Store) void {
        if (s.compression) |c| s.a.destroy(c);
        if (s.online) |*on| on.deinit();
        while (s.lumps.last != null) s.evict();
        s.index.deinit(s.a);
        for (s.volumes.items) |*vol| {
            if (vol.cache) |*cache| cache.deinit();
            vol.part.deinit(s.a);
            vol.file.close(s.io);
        }
        s.volumes.deinit(s.a);
    }

    fn load(s: *Store, dir: Io.Dir, path: Str) !void {
        const file = try dir.openFile(s.io, path, .{ .mode = if (s.readonly) .read_only else .read_write, .lock = if (s.readonly) .shared else .exclusive, .lock_nonblocking = true, .follow_symlinks = false });
        errdefer file.close(s.io);
        const info = try file.stat(s.io);
        if (info.kind != .file) return error.ExpectedRegularFile;
        const disk = Disk{ .io = s.io, .source = .{ .file = file }, .size = info.size };
        const part = try va.Partition.open(s.a, disk);
        errdefer part.deinit(s.a);
        if (!s.paged) for (part.arenas) |*arena| {
            const stats = arena.tail.current;
            var pos: u64 = 0;
            for (0..stats.clumps) |_| {
                const c = try va.Clump.at(arena, pos) orelse return error.TruncatedArena;
                if (c.kind != vt.corrupt) try s.index.put(s.a, .{ .kind = vt.toDisk(c.kind), .score = c.score }, .{ .arena = arena, .offset = pos });
                pos += va.Clump.size + @as(u64, c.stored);
            }
            if (pos != stats.used) return error.BadArenaStats;
        };
        try s.volumes.append(s.a, .{ .file = file, .part = part });
    }

    fn find(s: *Store, key: Key) !?Location {
        if (s.index.get(key)) |cached| return cached;
        if (!s.paged) return null;
        const entry = try s.online.?.lookup(key.score, key.kind) orelse return null;
        return .{ .arena = entry.arena, .offset = entry.offset };
    }

    pub fn read(s: *Store, link: Score, kind: u8, buf: []u8) !Str {
        if (std.mem.eql(u8, &link, &vt.empty)) return buf[0..0];
        try s.lock.lock(s.io);
        defer s.lock.unlock(s.io);
        const key = Key{ .kind = vt.toDisk(kind), .score = link };
        const loc = try s.find(key) orelse return error.NotFound;
        if (loc.cached) |lump| {
            if (buf.len < lump.bytes.len) return error.BlockTooLarge;
            s.lumps.remove(&lump.node);
            s.lumps.prepend(&lump.node);
            const result = buf[0..lump.bytes.len];
            @memcpy(result, lump.bytes);
            return result;
        }
        // Keep the authoritative arena on the original file. Only reads of
        // published clumps use cached disk blocks.
        var arena = loc.arena.*;
        for (s.volumes.items) |*vol| {
            if (vol.file.handle != arena.disk.source.file.handle) continue;
            if (vol.cache) |*cache| arena.disk = try cache.disk().part(arena.disk.offset, arena.disk.size);
            break;
        }
        const c = try va.Clump.at(&arena, loc.offset) orelse return error.MissingBlock;
        if (vt.toDisk(c.kind) != key.kind or !std.mem.eql(u8, &link, &c.score)) return error.WrongBlock;
        const bytes = try c.read(s.a, &arena, loc.offset, buf);
        s.remember(key, loc, bytes);
        return bytes;
    }

    /// The store lock serializes writers. Hash the complete arena with
    /// its final sealed trailer and a zero checksum slot, then publish
    /// the sealed bit and checksum together in one trailer write.
    fn seal(s: *Store, arena: *va.Arena) !void {
        const h = arena.head;
        const trailer = h.size - h.blocksize;
        const tail = try s.a.alloc(u8, h.blocksize);
        defer s.a.free(tail);
        try arena.disk.read(trailer, tail);
        if (!std.meta.eql(try va.Trailer.unpack(h, tail), arena.tail)) return error.ChangedArena;
        if (!std.meta.eql(arena.tail.current, arena.tail.disk)) return error.UncommittedClump;
        var marker: [4]u8 = undefined;
        try arena.disk.read(h.blocksize + arena.tail.current.used, &marker);
        if (!std.mem.allEqual(u8, &marker, 0)) return error.UncommittedClump;
        tail[if (h.version == 5) @as(usize, 108) else 104] = 1;
        const buf = try s.a.alloc(u8, 256 * 1024);
        defer s.a.free(buf);
        var hash = std.crypto.hash.Sha1.init(.{});
        var pos: u64 = 0;
        while (pos < trailer) {
            const n = @min(buf.len, trailer - pos);
            try arena.disk.read(pos, buf[0..n]);
            hash.update(buf[0..n]);
            pos += n;
        }
        hash.update(tail);
        hash.final(tail[tail.len - 20 ..][0..20]);
        const updated = try va.Trailer.unpack(h, tail);
        const file = arena.disk.source.file;
        errdefer s.failed = true;
        try file.writePositionalAll(s.io, tail, arena.disk.offset + trailer);
        try file.sync(s.io);
        arena.tail = updated;
    }

    fn append(s: *Store, arena: *va.Arena, key: Key, data: Str, length: u16) !?Location {
        const h = arena.head;
        const stats = arena.tail.current;
        if (stats.sealed or !std.mem.allEqual(u8, &arena.tail.score, 0)) return null;
        const bs = h.blocksize;
        const per = bs / 25;
        const number = stats.clumps;
        if (number == std.math.maxInt(u32)) return null;
        const reserved = (@as(u64, (number + 1) / per) + 1) * bs;
        const used = stats.used +| data.len +| va.Clump.size;
        if (used +| reserved +| 8 > h.size - 2 * bs) {
            try s.seal(arena);
            return null;
        }
        const file = arena.disk.source.file;
        const pos = bs + stats.used;
        const dir = h.size - (@as(u64, number / per) + 2) * bs + number % per * 25;
        const trailer = h.size - bs;
        const base = arena.disk.offset;
        const now: u32 = @intCast(Io.Timestamp.now(s.io, .real).toSeconds());
        const compressed = data.len < length;
        var record: [va.Clump.size]u8 = @splat(0);
        std.mem.writeInt(u32, record[0..4], h.magic, .big);
        record[4] = key.kind;
        std.mem.writeInt(u16, record[5..7], @intCast(data.len), .big);
        std.mem.writeInt(u16, record[7..9], length, .big);
        @memcpy(record[9..29], &key.score);
        record[29] = if (compressed) 2 else 1;
        std.mem.writeInt(u32, record[34..38], now, .big);

        const tail = try s.a.alloc(u8, bs);
        defer s.a.free(tail);
        try arena.disk.read(trailer, tail);
        const current = try va.Trailer.unpack(h, tail);
        if (!std.meta.eql(current, arena.tail)) return error.ChangedArena;
        // An interrupted append may leave data beyond the recorded end.
        // Never overwrite a clump that is not accounted for in the trailer.
        var marker: [4]u8 = undefined;
        try arena.disk.read(pos, &marker);
        if (!std.mem.allEqual(u8, &marker, 0)) return error.UncommittedClump;
        const next = try std.math.add(u64, stats.uncompressed, length);
        std.mem.writeInt(u32, tail[72..76], number + 1, .big);
        std.mem.writeInt(u32, tail[76..80], try std.math.add(u32, stats.compressed, @intFromBool(compressed)), .big);
        if (number == 0) std.mem.writeInt(u32, tail[80..84], now, .big);
        std.mem.writeInt(u32, tail[84..88], now, .big);
        const i: usize = if (h.version == 5) 92 else 88;
        std.mem.writeInt(u64, tail[i..][0..8], used, .big);
        std.mem.writeInt(u64, tail[i + 8 ..][0..8], next, .big);
        @memset(tail[i + 16 .. i + 43], 0);
        const updated = try va.Trailer.unpack(h, tail);

        // Write the payload, terminator and reverse directory before making
        // the clump visible. Publish the trailer last, then the in-memory key.
        errdefer s.failed = true;
        try file.writePositionalAll(s.io, record[4..], base + pos + 4);
        try file.writePositionalAll(s.io, data, base + pos + record.len);
        try file.writePositionalAll(s.io, &marker, base + bs + used);
        try file.writePositionalAll(s.io, record[4..29], base + dir);
        try file.sync(s.io);
        try file.writePositionalAll(s.io, record[0..4], base + pos);
        try file.writePositionalAll(s.io, tail, base + trailer);
        try file.sync(s.io);
        arena.tail = updated;
        return .{ .arena = arena, .offset = stats.used };
    }

    fn prepare(s: *Store, kind: u8, data: Str) !Key {
        if (s.readonly) return error.ReadOnly;
        if (data.len > 56 * 1024 or kind > vt.root_type) return error.BadBlock;
        return .{ .score = vt.score(data), .kind = vt.toDisk(kind) };
    }
    pub fn write(s: *Store, kind: u8, data: Str) !Score {
        const key = try s.prepare(kind, data);
        if (data.len == 0) return vt.empty;
        return s.commit(kind, data, key);
    }
    fn commit(s: *Store, kind: u8, data: Str, key: Key) !Score {
        try s.lock.lock(s.io);
        defer s.lock.unlock(s.io);
        if (s.failed) return error.WriteFailed;
        if (try s.find(key) != null) return key.score;
        if (s.online) |*on| try on.prepare(key.score);
        if (!s.paged) try s.index.ensureUnusedCapacity(s.a, 1);
        if (s.compression == null) s.compression = try s.a.create(Compression);
        const c = s.compression.?;
        const stored = c.encoder.encode(data, &c.buffer) orelse data;
        for (s.volumes.items) |*vol| {
            for (vol.part.arenas) |*arena| {
                if (try s.append(arena, key, stored, @intCast(data.len))) |loc| {
                    if (s.online) |*on| on.commit(arena, loc.offset, key.score, kind, @intCast(data.len), @intCast(stored.len)) catch |err| {
                        s.failed = true;
                        return err;
                    };
                    // The previous last clump may share a cached disk
                    // block with the newly appended record.
                    if (vol.cache) |*cache| cache.sync();
                    if (!s.paged) s.index.putAssumeCapacity(key, loc);
                    return key.score;
                }
            }
        }
        return error.NoSpaceLeft;
    }
    pub fn sync(s: *Store) !void {
        if (s.readonly) return;
        try s.lock.lock(s.io);
        defer s.lock.unlock(s.io);
        if (s.failed) return error.WriteFailed;
        for (s.volumes.items) |vol| try vol.file.sync(s.io);
    }
    fn session(s: *Store, in: *Io.Reader, out: *Io.Writer) !void {
        try @import("ventisrv.zig").serve(s.a, in, out, s, 65535, s.verbose);
    }
};

// Queue only owned payloads. Admission is serialized so a full queue
// cannot leave an unbounded number of allocated blocks waiting to enter.
const Queued = struct {
    const Request = union(enum) {
        block: struct { key: Key, kind: u8, data: []u8 },
        barrier: *Io.Event,
    };
    store: *Store,
    pending: Io.Queue(Request),
    admission: Io.Mutex = .init,
    failed: Io.Event = .unset,

    fn worker(q: *Queued) void {
        const s = q.store;
        while (q.pending.getOneUncancelable(s.io)) |request| switch (request) {
            .block => |b| {
                defer s.a.free(b.data);
                if (q.failed.isSet()) continue;
                _ = s.commit(b.kind, b.data, b.key) catch |err| {
                    if (!@import("builtin").is_test) std.debug.print("venti: queued write failed: {t}\n", .{err});
                    q.failed.set(s.io);
                };
            },
            .barrier => |event| event.set(s.io),
        } else |_| {}
    }
    fn finish(q: *Queued, task: *Io.Future(void)) void {
        q.pending.close(q.store.io);
        task.await(q.store.io);
    }
    pub fn write(q: *Queued, kind: u8, data: Str) !Score {
        const s = q.store;
        const key = try s.prepare(kind, data);
        try q.admission.lock(s.io);
        defer q.admission.unlock(s.io);
        if (q.failed.isSet()) return error.WriteFailed;
        if (data.len == 0) return vt.empty;
        const bytes = try s.a.dupe(u8, data);
        errdefer s.a.free(bytes);
        try q.pending.putOne(s.io, .{ .block = .{ .key = key, .kind = kind, .data = bytes } });
        return key.score;
    }
    // Every read and sync must see all earlier acknowledged writes, even
    // when issued by another session. Keep the event alive until signaled.
    fn drain(q: *Queued) !void {
        var event: Io.Event = .unset;
        try q.pending.putOne(q.store.io, .{ .barrier = &event });
        event.waitUncancelable(q.store.io);
    }
    pub fn read(q: *Queued, link: Score, kind: u8, buf: []u8) !Str {
        try q.drain();
        return q.store.read(link, kind, buf);
    }
    pub fn sync(q: *Queued) !void {
        try q.drain();
        if (q.failed.isSet()) return error.WriteFailed;
        try q.store.sync();
    }
    fn session(q: *Queued, in: *Io.Reader, out: *Io.Writer) !void {
        try @import("ventisrv.zig").serve(q.store.a, in, out, q, 65535, q.store.verbose);
    }
};

fn eq(a: Str, b: Str) bool {
    return std.mem.eql(u8, a, b);
}

pub fn run(io: Io, a: Alloc, argv: []const [:0]const u8) !u8 {
    var args = argv;
    var config: Str = "venti.conf";
    var address: ?Str = null;
    var readonly = false;
    var queued = false;
    var lump_bytes: ?u64 = null;
    var block_bytes: ?u64 = null;
    var index_bytes: ?u64 = null;
    var store = Store{ .io = io, .a = a };
    defer store.deinit();
    while (args.len > 0) {
        const arg = args[0];
        args = args[1..];
        if (arg.len < 2 or arg[0] != '-') return error.Usage;
        for (arg[1..], 2..) |flag, end| switch (flag) {
            's' => {},
            'w' => queued = true,
            'd' => store.verbose = true,
            'r' => readonly = true,
            'c', 'a', 'B', 'C', 'I' => {
                const v = try @import("services.zig").value(arg[end..], &args);
                switch (flag) {
                    'c' => config = v,
                    'a' => address = v,
                    'B' => block_bytes = try va.units(v),
                    'I' => index_bytes = try va.units(v),
                    else => lump_bytes = try va.units(v),
                }
                break;
            },
            else => return error.Usage,
        };
    }
    store.readonly = readonly;
    const bytes = try @import("partconf.zig").ventiConfig(io, a, config);
    defer a.free(bytes);
    var indexed = false;
    var paths: std.ArrayList(Str) = .empty;
    defer paths.deinit(a);
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t\r");
        const key = fields.next() orelse continue;
        if (key[0] == '#') continue;
        if (eq(key, "queuewrites")) {
            if (fields.next()) |extra| if (extra[0] != '#') return error.BadConfig;
            queued = true;
            continue;
        }
        const v = fields.next() orelse return error.BadConfig;
        if (eq(key, "isect") or eq(key, "bloom")) indexed = true;
        if (eq(key, "arenas")) try paths.append(a, v) else if (eq(key, "addr")) {
            if (address == null) address = v;
        } else if (eq(key, "mem")) {
            if (lump_bytes == null) lump_bytes = try va.units(v);
        } else if (eq(key, "bcmem")) {
            if (block_bytes == null) block_bytes = try va.units(v);
        } else if (eq(key, "icmem")) {
            if (index_bytes == null) index_bytes = try va.units(v);
        } else if (!eq(key, "isect") and !eq(key, "index") and !eq(key, "bloom") and !eq(key, "httpaddr") and !eq(key, "webroot")) return error.BadConfig;
    }
    if (paths.items.len == 0) return error.MissingArenas;
    store.paged = indexed and index_bytes != null;
    for (paths.items) |path| try store.load(.cwd(), path);
    store.limit = lump_bytes orelse 0;
    if (block_bytes) |n| try store.initBlocks(n);
    if (indexed and (!readonly or store.paged)) store.online = try @import("ventiindexcmd.zig").Online.open(io, a, bytes, store.volumes.items, readonly, index_bytes);
    var listener = try @import("post9p.zig").Listener.init(io, a, address orelse "tcp!*!venti");
    defer listener.deinit(io);
    if (queued and !readonly) {
        var requests: [16]Queued.Request = undefined;
        var q = Queued{ .store = &store, .pending = .init(&requests) };
        var task = try io.concurrent(Queued.worker, .{&q});
        defer q.finish(&task);
        try listener.run(io, &q, Queued.session);
    } else try listener.run(io, &store, Store.session);
    return 0;
}

test "Venti append deduplicates by type, reads after reopen and keeps readonly storage unchanged" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(t.io, "part", .{ .read = true });
        defer file.close(t.io);
        try file.setLength(t.io, 2 * 1024 * 1024);
        const layout = va.Layout{ .block = 512 };
        _ = try layout.format(t.io, t.allocator, file, "local");
    }
    const payload = "test data test data test data test data";
    const key = vt.score(payload);
    {
        var s = Store{ .io = t.io, .a = t.allocator, .readonly = false };
        defer s.deinit();
        try s.load(tmp.dir, "part");
        try s.initBlocks(4096);
        var scratch: [128]u8 = undefined;
        for (0..2) |_| try t.expectEqual(key, try s.write(0, payload));
        try t.expectEqualStrings(payload, try s.read(key, 0, &scratch));
        try t.expectEqual(key, try s.write(8, payload));
        try t.expectEqualStrings(payload, try s.read(key, 8, &scratch));
        try t.expectEqual(2, s.index.count());
        try s.sync();
    }
    var r = Store{ .io = t.io, .a = t.allocator };
    defer r.deinit();
    try r.load(tmp.dir, "part");
    r.limit = payload.len + @sizeOf(Lump);
    var buf: [128]u8 = undefined;
    try t.expectEqualStrings(payload, try r.read(key, 0, &buf));
    try t.expectEqual(r.limit, r.used);
    try t.expectError(error.BlockTooLarge, r.read(key, 0, buf[0..2]));
    @memset(&buf, 0);
    try t.expectEqualStrings(payload, try r.read(key, 0, &buf));
    try t.expectEqualStrings(payload, try r.read(key, 8, &buf));
    try t.expectEqual(r.limit, r.used);
    try t.expect(r.index.get(.{ .score = key, .kind = vt.toDisk(0) }).?.cached == null);
    try t.expect(r.index.get(.{ .score = key, .kind = vt.toDisk(8) }).?.cached != null);
    try t.expectError(error.ReadOnly, r.write(0, "blocked"));
    const ar = &r.volumes.items[0].part.arenas[0];
    try t.expectEqual(2, ar.tail.disk.clumps);
    try t.expectEqual(2, ar.tail.disk.compressed);
    try va.check(t.allocator, ar);
}

test "full Venti arenas are sealed before the next arena is used" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]u32{ 4, 5 }) |version| {
        {
            const file = try tmp.dir.createFile(t.io, "part", .{ .read = true });
            defer file.close(t.io);
            try file.setLength(t.io, 3 * 1024 * 1024);
            const layout = va.Layout{ .block = 8192, .arena = 1024 * 1024, .version = version };
            try t.expectEqual(2, try layout.format(t.io, t.allocator, file, "test"));
        }
        var store = Store{ .io = t.io, .a = t.allocator, .readonly = false };
        defer store.deinit();
        try store.load(tmp.dir, "part");
        const arenas = store.volumes.items[0].part.arenas;
        var payload: [56 * 1024]u8 = undefined;
        var prng = std.Random.DefaultPrng.init(42);
        prng.random().bytes(&payload);
        for (0..18) |i| {
            payload[0] = @intCast(i);
            _ = try store.write(0, &payload);
        }
        try t.expect(arenas[0].tail.current.sealed);
        try t.expect(!arenas[1].tail.current.sealed);
        try t.expectEqual(1, arenas[1].tail.current.clumps);
        var buffer: [8192]u8 = undefined;
        var reader = store.volumes.items[0].file.reader(t.io, &buffer);
        try reader.seekTo(arenas[0].disk.offset);
        try t.expect((try va.verify(t.io, t.allocator, &reader.interface, 8192, 0)).verified);
        const before = arenas[0].tail;
        _ = try store.write(0, "after seal");
        try t.expectEqual(before, arenas[0].tail);
    }
}

test "queued Venti writes own data, drain for reads and sync, then finish on close" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(t.io, "part", .{ .read = true });
        defer file.close(t.io);
        try file.setLength(t.io, 2 * 1024 * 1024);
        _ = try (va.Layout{ .block = 512 }).format(t.io, t.allocator, file, "local");
    }
    var requests: [2]Queued.Request = undefined;
    {
        var s = Store{ .io = t.io, .a = t.allocator, .readonly = false };
        defer s.deinit();
        try s.load(tmp.dir, "part");
        var q = Queued{ .store = &s, .pending = .init(&requests) };
        var data = "block".*;
        const key = try q.write(0, &data);
        @memset(&data, 0);
        var task = try t.io.concurrent(Queued.worker, .{&q});
        defer q.finish(&task);
        var buf: [10]u8 = undefined;
        try t.expectEqualStrings("block", try q.read(key, 0, &buf));
        for (0..8) |i| {
            data[0] = @intCast(i);
            try t.expectEqual(vt.score(&data), try q.write(0, &data));
        }
        try q.sync();
        try t.expectEqual(9, s.index.count());
        _ = try q.write(0, "last");
    }
    var r = Store{ .io = t.io, .a = t.allocator };
    defer r.deinit();
    try r.load(tmp.dir, "part");
    try t.expectEqual(10, r.index.count());
    var buf: [10]u8 = undefined;
    try t.expectEqualStrings("last", try r.read(vt.score("last"), 0, &buf));
}

test "queued Venti reports failed write on sync and rejects later writes" {
    const t = std.testing;
    var s = Store{ .io = t.io, .a = t.allocator, .readonly = false };
    defer s.deinit();
    var requests: [1]Queued.Request = undefined;
    var q = Queued{ .store = &s, .pending = .init(&requests) };
    var task = try t.io.concurrent(Queued.worker, .{&q});
    defer q.finish(&task);
    _ = try q.write(0, "no arenas");
    try t.expectError(error.WriteFailed, q.sync());
    try t.expectError(error.WriteFailed, q.write(0, "next"));
}

test "libventi random edits and truncation preserve old snapshots through a local store" {
    if (!Io.net.has_unix_sockets) return error.SkipZigTest;
    const t = std.testing;
    const a = t.allocator;
    const io = t.io;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "arena", .{ .read = true });
        defer file.close(io);
        try file.setLength(io, 2 * 1024 * 1024);
        _ = try (va.Layout{ .block = 512 }).format(io, a, file, "edits");
    }
    var s = Store{ .io = io, .a = a, .readonly = false };
    defer s.deinit();
    try s.load(tmp.dir, "arena");
    const path = try std.fs.path.join(a, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "venti" });
    defer a.free(path);
    const addr = try std.mem.concat(a, u8, &.{ "unix!", path });
    defer a.free(addr);
    const Listener = @import("post9p.zig").Listener;
    var listener = try Listener.init(io, a, addr);
    defer listener.deinit(io);
    var task = try io.concurrent(struct {
        fn run(l: *Listener, store: *Store) !void {
            try l.run(t.io, store, Store.session);
        }
    }.run, .{ &listener, &s });
    defer task.cancel(io) catch {};
    var session: vt.Session = undefined;
    try session.connect(io, addr);
    defer session.close(io);
    const client = &session.client;
    var f = try vt.File.open(a, client, .{ .dsize = 256, .psize = 256, .kind = 0 }, 256);
    defer f.close(a);
    var original = try vt.File.open(a, client, try f.writeAt(a, 251, "start-block"), 256);
    defer original.close(a);
    var large = try vt.File.open(a, client, try original.writeAt(a, 12 * 256 - 3, "across"), 256);
    defer large.close(a);
    var edited = try vt.File.open(a, client, try large.writeAt(a, 255, "XX"), 256);
    defer edited.close(a);
    var short = try vt.File.open(a, client, try edited.resize(a, 258), 256);
    defer short.close(a);
    var expanded = try vt.File.open(a, client, try short.resize(a, 3200), 256);
    defer expanded.close(a);
    try client.sync();
    var buf: [3200]u8 = undefined;
    try t.expectEqual(11, try original.readAt(251, &buf));
    try t.expectEqualStrings("start-block", buf[0..11]);
    try t.expectEqual(3075, try edited.readAt(0, &buf));
    try t.expectEqualStrings("starXXblock", buf[251..262]);
    try t.expectEqualStrings("across", buf[3069..3075]);
    try t.expectEqual(try large.blockScore(12), try edited.blockScore(12));
    try t.expectEqual(3200, try expanded.readAt(0, &buf));
    try t.expectEqualStrings("starXXb", buf[251..258]);
    try t.expect(std.mem.allEqual(u8, buf[258..], 0));
    try exerciseDirectory(client, original.entry, edited.entry);

    // Compare a sequence of edits against freshly streamed snapshots.
    var expected: [4800]u8 = @splat(0);
    var entry = f.entry;
    for (0..16) |i| {
        var input = try vt.File.open(a, client, entry, 256);
        defer input.close(a);
        const off = (i * 1547 + 230) % 4150;
        if (i % 4 == 3) {
            entry = try input.resize(a, off);
            @memset(expected[off..], 0);
        } else {
            const patch: [557]u8 = @splat(@intCast(i + 1));
            @memcpy(expected[off..][0..patch.len], &patch);
            entry = try input.writeAt(a, off, &patch);
        }
        var stream = Io.Reader.fixed(expected[0..@intCast(entry.size)]);
        const copy = try vt.writeFile(a, client, &stream, vt.data_type, 256, 256);
        try t.expectEqual(copy.kind, entry.kind);
        try t.expectEqual(copy.link, entry.link);
    }
}

fn exerciseDirectory(client: *vt.Client, initial: vt.Entry, replacement: vt.Entry) !void {
    const t = std.testing;
    const a = t.allocator;
    var parent = vt.Entry{ .kind = vt.dir_type, .psize = 256, .dsize = 256 };
    for (0..7) |i| {
        var dir = try vt.File.open(a, client, parent, 256);
        defer dir.close(a);
        try t.expectEqual(i, try dir.dirSize());
        const result = try dir.insert(a, initial);
        try t.expectEqual(i, result.index);
        try t.expectEqual(0, result.gen);
        parent = result.directory;
        if (i == 5) try t.expectEqual(256, parent.size);
    }
    try t.expectEqual(296, parent.size);
    var full = try vt.File.open(a, client, parent, 256);
    defer full.close(a);
    try t.expectEqual(initial, try full.child(6, 0));
    var deleted = try vt.File.open(a, client, try full.remove(a, 5, 0), 256);
    defer deleted.close(a);
    try t.expectError(error.BadIndex, deleted.child(5, 0));
    const added = try deleted.insert(a, initial);
    try t.expectEqual(5, added.index);
    try t.expectEqual(1, added.gen);
    var reused = try vt.File.open(a, client, added.directory, 256);
    defer reused.close(a);
    try t.expectError(error.BadIndex, reused.replace(a, 5, replacement));
    try t.expectError(error.BadIndex, reused.remove(a, 5, 0));
    var updated = replacement;
    updated.gen = 1;
    var changed = try vt.File.open(a, client, try reused.replace(a, 5, updated), 256);
    defer changed.close(a);
    try t.expectEqual(updated, try changed.child(5, 1));
    try t.expectEqual(initial, try full.child(5, 0));
    try t.expectEqual(initial, try changed.child(6, 0));
}
