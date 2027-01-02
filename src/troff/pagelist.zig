const std = @import("std");

// getpn stores a range as its start followed by a negative end. chkpn
// consumes each entry in order, only when the current end is reached.
const PageList = @This();
entries: [18]i32 = undefined,
len: usize = 0,
index: usize = 0,
printing: bool = true,

pub fn parse(spec: []const u8) !PageList {
    var list = PageList{ .printing = false };
    var negative = false;
    var i: usize = 0;
    while (i < spec.len) {
        const c = spec[i];
        i += 1;
        switch (c) {
            '+', ',' => continue,
            '-' => {
                negative = true;
                continue;
            },
            else => {},
        }
        if (list.len == list.entries.len - 1) return error.TooManyPages;
        var n: i32 = 9999;
        if (std.ascii.isDigit(c)) {
            n = c - '0';
            while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1)
                n = n *% 10 +% (spec[i] - '0');
        }
        list.entries[list.len] = if (negative) -%n else n;
        negative = false;
        list.len += 1;
    }
    if (negative) {
        list.entries[list.len] = -9999;
        list.len += 1;
    }
    return list;
}

pub fn start(list: *PageList, page: i64) void {
    if (list.index == list.len) return;
    const entry = list.entries[list.index];
    list.printing = entry < 0 or entry == page;
}

pub fn end(list: *PageList, page: i64) bool {
    if (list.index == list.len or @abs(list.entries[list.index]) != page) return false;
    list.index += 1;
    return list.index == list.len;
}

test "getpn reserves room for an open range and list terminator" {
    const t = std.testing;
    const allowed = "1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,";
    const open = try parse(allowed ++ "-");
    try t.expectEqual(18, open.len);
    try t.expectEqual(-9999, open.entries[17]);
    try t.expectError(error.TooManyPages, parse(allowed ++ "2"));
}

test "page ranges advance only on the requested end number" {
    const t = std.testing;
    var list = try parse("2,4-6,8");
    for (1..9, [_]bool{ false, true, false, true, true, true, false, true }) |n, visible| {
        list.start(@intCast(n));
        try t.expectEqual(visible, list.printing);
        try t.expectEqual(n == 8, list.end(@intCast(n)));
    }
}
