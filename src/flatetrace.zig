// libflate counts the original parse before choosing a block encoding.
const std = @import("std");

// The reference counters accumulate across blocks and calls, including
// calls made without debugging. Keep simultaneous encoders race-free.
var nlits = std.atomic.Value(usize).init(0);
var nmatches = std.atomic.Value(usize).init(0);

const Block = struct {
    matches: usize,
    extra: u32,
    fixed: u64,
    dynamic: u64,
    huffman: u64,
    stored: bool,
    literal_only: bool,
    final: bool,
};

fn literal(b: u8) void {
    // Plan 9 fmt omits a lone non-ASCII byte in the %c field.
    if (b < 128) {
        std.debug.print("\tlit {x:0>2} {c}\n", .{ b, b });
    } else {
        std.debug.print("\tlit {x:0>2} \n", .{b});
    }
}

pub fn report(debug: usize, tokens: anytype, data: []const u8, block: Block) void {
    const literals = tokens.len - block.matches;
    const lit_total = nlits.fetchAdd(literals, .monotonic) +% literals;
    const match_total = nmatches.fetchAdd(block.matches, .monotonic) +% block.matches;
    if (debug == 0) return;
    var entries: usize = 0;
    var run: usize = 0;
    for (tokens) |t| {
        if (t.len == 1) {
            run += 1;
            if (run == 7) {
                entries += 1;
                run = 0;
            }
        } else {
            // Only a three-byte match without a preceding literal run
            // fits in one parse word.
            entries += if (run == 0 and t.len == 3) @as(usize, 1) else 2;
            run = 0;
        }
    }
    if (run != 0) entries += 1;
    std.debug.print("block: bytes={d} entries={d} extra bits={d}\n\tuncompressed={d} fixed={d} dynamic={d} huffman={d}\n\tnlit={d} matches={d} eof={d}\n", .{
        data.len,  entries,     block.extra,               (data.len + 4) * 8, block.fixed, block.dynamic, block.huffman,
        lit_total, match_total, @intFromBool(block.final),
    });
    if (debug < 3 or block.stored) return;
    if (block.literal_only) {
        for (data) |b| literal(b);
        return;
    }
    for (tokens) |t| {
        if (t.len == 1) {
            literal(@intCast(t.distance));
        } else {
            std.debug.print("\t<{d}, {d}>\n", .{ t.distance, t.len });
        }
    }
}
