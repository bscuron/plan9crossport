// lib9 %F and %D conversions.
const std = @import("std");
const p = @import("ninep.zig");
const utf = @import("utf.zig");
const W = std.Io.Writer;
const Str = []const u8;

fn qid(w: *W, q: p.Qid) !void {
    try w.print("({x:0>16} {d} ", .{ q.path, q.version });
    for ("dalA", [_]u8{ 128, 64, 32, 8 }) |c, mask| if (q.kind & mask != 0) try w.writeByte(c);
    try w.writeByte(')');
}

fn signed(v: u32) i32 {
    return @bitCast(v);
}

fn directory(w: *W, d: p.Stat) !void {
    for ([_]Str{ d.name, d.uid, d.gid, d.muid }) |name| {
        try w.writeByte('\'');
        try utf.writeFmtString(w, name);
        try w.writeAll("' ");
    }
    try w.writeAll("q ");
    try qid(w, d.qid);
    try w.print(" m {s}{o} at {d} mt {d} l {d} t {d} d {d}", .{ if (d.mode == 0) @as(Str, "") else "0", d.mode, d.atime, d.mtime, @as(i64, @bitCast(d.length)), d.kind, signed(d.dev) });
}

fn dump(w: *W, data: Str) !void {
    const bytes = data[0..@min(data.len, 64)];
    const printable = for (bytes) |c| {
        if ((c != 0 and c < 32) or c > 127) break false;
    } else true;
    try w.writeByte('\'');
    for (bytes, 0..) |c, i| {
        if (printable) {
            if (c == 0) try w.writeAll("\\0") else try w.writeByte(c);
        } else {
            if (i != 0 and i % 4 == 0) try w.writeByte(' ');
            try w.print("{x:0>2}", .{c});
        }
    }
    try w.writeByte('\'');
}

fn message(w: *W, m: *const p.Message) !void {
    try w.print("{s} tag {d}", .{ @tagName(m.kind), m.tag });
    switch (m.kind) {
        .Tversion, .Rversion => {
            try w.print(" msize {d} version '", .{m.msize});
            try utf.writeFmtString(w, m.version);
            try w.writeByte('\'');
        },
        .Tauth, .Tattach => {
            if (m.kind == .Tattach) try w.print(" fid {d}", .{signed(m.fid)});
            try w.print(" afid {d} uname ", .{signed(m.afid)});
            try utf.writeFmtString(w, m.uname);
            try w.writeAll(" aname ");
            try utf.writeFmtString(w, m.aname);
        },
        .Rauth, .Rattach, .Ropen, .Ropenfd, .Rcreate => {
            try w.writeAll(" qid ");
            try qid(w, m.qid);
            if (m.kind == .Rauth or m.kind == .Rattach) return;
            try w.print(" iounit {d}", .{m.iounit});
            if (m.kind == .Ropenfd) try w.print(" unixfd {d}", .{signed(m.unixfd)});
            if (m.kind == .Rcreate) try w.writeByte(' ');
        },
        .Rerror => {
            try w.writeAll(" ename ");
            try utf.writeFmtString(w, m.ename);
        },
        .Tflush => try w.print(" oldtag {d}", .{m.oldtag}),
        .Rflush, .Rclunk, .Rremove, .Rwstat => {},
        .Twalk, .Rwalk => {
            if (m.kind == .Twalk) try w.print(" fid {d} newfid {d} nwname {d} ", .{ signed(m.fid), signed(m.newfid), m.nwalk }) else try w.print(" nwqid {d} ", .{m.nwalk});
            if (m.nwalk > p.max_walk) return;
            for (0..m.nwalk) |i| {
                try w.print("{d}:", .{i});
                if (m.kind == .Twalk) try utf.writeFmtString(w, m.names[i]) else try qid(w, m.qids[i]);
                try w.writeByte(' ');
            }
        },
        .Topen, .Topenfd, .Tcreate => {
            try w.print(" fid {d}", .{m.fid});
            if (m.kind == .Tcreate) {
                try w.writeAll(" name ");
                try utf.writeFmtString(w, m.name);
                try w.print(" perm {s}", .{p.dirmodefmt(m.perm)});
            }
            try w.print(" mode {d}", .{m.mode});
        },
        .Tread, .Twrite, .Rread, .Rwrite => {
            if (m.kind == .Tread or m.kind == .Twrite) try w.print(" fid {d} offset {d}", .{ signed(m.fid), @as(i64, @bitCast(m.offset)) });
            if (m.kind == .Twrite or m.kind == .Rread) {
                try w.print(" count {d} ", .{m.data.len});
                try dump(w, m.data);
            } else try w.print(" count {d}", .{m.count});
        },
        .Tclunk, .Tremove, .Tstat => try w.print(" fid {d}", .{m.fid}),
        .Twstat, .Rstat => {
            if (m.kind == .Twstat) try w.print(" fid {d}", .{m.fid}) else try w.writeByte(' ');
            var tmp: [200]u8 = undefined;
            if (m.stat.len <= tmp.len) {
                if (p.Stat.convM2D(m.stat, &tmp)) |result| {
                    try w.writeAll(" stat ");
                    return directory(w, result.entry);
                } else |_| {}
            }
            try w.print(" stat({d} bytes)", .{m.stat.len});
        },
    }
}

pub fn fcallfmt(buf: *[512]u8, m: *const p.Message) Str {
    var w = W.fixed(buf[0..511]);
    message(&w, m) catch {};
    return finish(&w, buf);
}
pub fn dirfmt(buf: *[160]u8, d: p.Stat) Str {
    var w = W.fixed(buf[0..159]);
    directory(&w, d) catch {};
    return finish(&w, buf);
}
fn finish(w: *W, buf: []u8) Str {
    var end = w.end;
    if (end == buf.len - 1) {
        var start = end - 1;
        while (start > 0 and buf[start] & 0xc0 == 0x80) start -= 1;
        if (!std.unicode.utf8ValidateSlice(buf[start..end])) end = start;
    }
    buf[end] = 0;
    return buf[0..end];
}
