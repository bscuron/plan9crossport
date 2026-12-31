// Certificate file compatibility with libsec/port/decodepem.c and readcert.c.
// These routines extract bytes only. They do not verify a certificate.
const std = @import("std");
const Alloc = std.mem.Allocator;
const Str = []const u8;

pub const PEM = struct {
    pem: []u8,
    // Borrowed suffix at the same location as the C decoder's news pointer.
    rest: Str,
};

fn delimiter(line: Str, prefix: Str, label: Str) bool {
    return std.mem.startsWith(u8, line, prefix) and std.mem.endsWith(u8, line, "-----") and
        line.len >= prefix.len + 5 and std.mem.eql(u8, line[prefix.len .. line.len - 5], label);
}

// lib9 dec64 ignores all nonalphabet bytes (including '=') and accepts
// an incomplete last group. Leave an unmatched final sextet unused.
fn dec64(a: Alloc, data: Str) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    try bytes.ensureTotalCapacity(a, data.len - data.len / 4);
    var bits: u16 = 0;
    var count: u4 = 0;
    for (data) |c| {
        const value: u8 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+' => 62,
            '/' => 63,
            else => continue,
        };
        bits = (bits << 6) | value;
        count += 6;
        if (count >= 8) {
            count -= 8;
            bytes.appendAssumeCapacity(@truncate(bits >> count));
        }
    }
    return bytes.toOwnedSlice(a);
}

pub fn decodepem(a: Alloc, input: Str, label: Str) !PEM {
    const text = std.mem.sliceTo(input, 0);
    var start: ?usize = null;
    var pos: usize = 0;
    while (std.mem.findScalarPos(u8, text, pos, '\n')) |end| {
        const line = text[pos..end];
        if (start) |first| {
            if (delimiter(line, "-----END ", label)) {
                // The reference advances one byte into the END line.
                return .{ .pem = try dec64(a, text[first..pos]), .rest = text[pos + 1 ..] };
            }
        } else if (delimiter(line, "-----BEGIN ", label)) start = end + 1;
        pos = end + 1;
    }
    return error.BadPem;
}

pub const PEMChain = struct {
    pem: []u8,
    next: ?*PEMChain = null,

    pub fn deinit(first: *PEMChain, a: Alloc) void {
        var node: ?*PEMChain = first;
        while (node) |item| {
            node = item.next;
            a.free(item.pem);
            a.destroy(item);
        }
    }
};

pub fn decodepemchain(a: Alloc, input: Str, label: Str) !?*PEMChain {
    var first: ?*PEMChain = null;
    errdefer if (first) |item| item.deinit(a);
    var tail = &first;
    var rest = input;
    while (rest.len != 0) {
        const block = decodepem(a, rest, label) catch |err| switch (err) {
            error.BadPem => break,
            else => return err,
        };
        errdefer a.free(block.pem);
        const node = try a.create(PEMChain);
        node.* = .{ .pem = block.pem };
        tail.* = node;
        tail = &node.next;
        rest = block.rest;
    }
    return first;
}

pub fn readcert(io: std.Io, a: Alloc, path: Str) ![]u8 {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    defer a.free(data);
    return (try decodepem(a, data, "CERTIFICATE")).pem;
}

pub fn readcertchain(io: std.Io, a: Alloc, path: Str) !?*PEMChain {
    const data = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
    defer a.free(data);
    return decodepemchain(a, data, "CERTIFICATE");
}

test "libsec decodes the first matching PEM, preserving Plan 9 separators and remainder" {
    const t = std.testing;
    const data = "junk\n-----BEGIN CERTIFICATE-----\nQU!J\nD=ZA==\n-----END CERTIFICATE-----\n" ++
        "-----BEGIN CERTIFICATE-----\nQQ==\n-----END CERTIFICATE-----\n";
    const block = try decodepem(t.allocator, data, "CERTIFICATE");
    defer t.allocator.free(block.pem);
    try t.expectEqualStrings("ABCd", block.pem);
    try t.expectEqual(46, data.len - block.rest.len);
    try t.expectError(error.BadPem, decodepem(t.allocator, data, "OTHER"));
    try t.expectError(error.BadPem, decodepem(t.allocator, "-----BEGIN X-----\nQQ==\n-----END X-----", "X"));
    try t.expectError(error.BadPem, decodepem(t.allocator, "-----BEGIN X-----\r\nQQ==\r\n-----END X-----\r\n", "X"));

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "test.pem", .data = data ++ "-----BEGIN CERTIFICATE-----\n" });
    const path = try std.fs.path.join(t.allocator, &.{ t.TmpDir.parent_dir_path, &tmp.sub_path, "test.pem" });
    defer t.allocator.free(path);
    const first = try readcert(t.io, t.allocator, path);
    defer t.allocator.free(first);
    try t.expectEqualStrings("ABCd", first);
    const chain = (try readcertchain(t.io, t.allocator, path)).?;
    defer chain.deinit(t.allocator);
    try t.expectEqualStrings("ABCd", chain.pem);
    try t.expectEqualStrings("A", chain.next.?.pem);
    try t.expect(chain.next.?.next == null);
}
