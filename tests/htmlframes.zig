const std = @import("std");
const html = @import("html");
const Str = []const u8;

fn show(value: ?Str) Str {
    return value orelse "<nil>";
}

fn frames(out: *std.Io.Writer, head: ?*html.items.Kidinfo, depth: usize) !void {
    var current = head;
    while (current) |k| : (current = k.next) {
        try out.print("kid {d} {d} {s} {s} {d} {d} {d} {d} rows", .{
            depth, @intFromBool(k.isframeset), show(k.src), show(k.name), k.marginw, k.marginh, k.framebd, k.flags,
        });
        for (k.rows) |dim| try out.print(" {d}", .{dim.kindspec});
        try out.writeAll(" cols");
        for (k.cols) |dim| try out.print(" {d}", .{dim.kindspec});
        try out.writeByte('\n');
        try frames(out, k.kidinfos, depth + 1);
    }
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &buf);
    var targets = html.TargetMap.init(init.gpa);
    defer targets.deinit();
    const inspect = args.len > 1 and std.mem.eql(u8, args[1], "--items");
    for (args[if (inspect) @as(usize, 2) else 1..]) |input| {
        var doc = try html.parsehtmlWithTargets(init.gpa, input, "source", .utf8, &targets);
        defer doc.deinit();
        if (inspect) {
            const out = &stdout.interface;
            try html.printitems(out, doc.items, "items");
            const valid = try html.validitems(out, doc.items);
            try out.print("valid {d}\n", .{@intFromBool(valid)});
        } else try document(&stdout.interface, &doc);
    }
    try stdout.interface.flush();
}

fn document(out: *std.Io.Writer, doc: *const html.Docinfo) !void {
    try out.print("doc {s} {s} {s} {d} {d} {d} {d} {d} {s}\n", .{
        doc.base,                     show(doc.doctitle), show(doc.refresh), @backingInt(doc.mediatype), @backingInt(doc.scripttype),
        @intFromBool(doc.hasscripts), doc.frameid,        doc.target,        doc.targetname(doc.target),
    });
    try out.print("background {d} {s} {s}\n", .{ doc.background.color, show(doc.background.image), show(if (doc.backgrounditem) |img| img.imsrc else null) });
    var img = doc.images;
    while (img) |entry| : (img = entry.nextimage)
        try out.print("image {s} {d}\n", .{ entry.imsrc, @backingInt(entry.alignment) });
    var a = doc.anchors;
    while (a) |anchor| : (a = anchor.next)
        try out.print("target {d} {s}\n", .{ anchor.target, doc.targetname(anchor.target) });
    var it = doc.items;
    while (it) |item| : (it = item.next) {
        if (item.data == .text) try out.print("text {d} [{s}]\n", .{ item.state, item.data.text.s });
    }
    try frames(out, doc.kidinfo, 0);
}
