// Generate Acid aggregates, printers and complex declarations from ELF DWARF.
const std = @import("std");
const Io = std.Io;
const Alloc = std.mem.Allocator;
const Str = []const u8;
const T = std.dwarf.TAG;
const dt = @import("dwarftypes.zig");
const E = dt.Entry;
const W = Io.Writer;

fn fixed(a: Alloc, s: Str) !Str {
    for ([_]Str{ "append", "builtin", "complex", "delete", "do", "else", "eval", "fmt", "fn", "head", "if", "local", "loop", "ret", "tail", "then", "var", "whatis", "while" }) |keyword| {
        if (std.mem.eql(u8, s, keyword)) return std.fmt.allocPrint(a, "${s}", .{s});
    }
    return s;
}
fn less(_: void, x: *E, y: *E) bool {
    if (x.aggregate() != y.aggregate()) return !x.aggregate();
    if ((x.tag == T.union_type) != (y.tag == T.union_type)) return y.tag == T.union_type;
    const order = std.mem.order(u8, x.alias, y.alias);
    if (order != .eq) return order == .lt;
    if (!std.mem.eql(u8, x.name, y.name)) return std.mem.lessThan(u8, x.name, y.name);
    return x.children.items.len > y.children.items.len;
}
fn letter(e: E) u8 {
    const decimal = switch (e.encoding) {
        2, 5, 6, 7, 8 => true,
        else => false,
    };
    return switch (e.size) {
        1 => 'b',
        2 => if (decimal) 'd' else 'x',
        4 => if (decimal) 'D' else if (e.encoding == 4) 'f' else 'X',
        8 => if (decimal) 'V' else if (e.encoding == 4) 'F' else 'Y',
        else => 'X',
    };
}

fn enumeration(t: dt.Types, e: E, w: *W) !void {
    const n = e.alias;
    try w.print("// enum {s}\n", .{n});
    for (e.children.items) |i| {
        const v = t.entries.items[i];
        try w.print("{s} = {d};\n", .{ v.name, @as(i64, @bitCast(v.value)) });
    }
    try w.print("vals_{s} = {{\n", .{n});
    for (e.children.items) |i| try w.print("\t{d},\n", .{t.entries.items[i].value});
    try w.print("}};\nnames_{s} = {{\n", .{n});
    for (e.children.items) |i| try w.print("\t\"{s}\",\n", .{t.entries.items[i].name});
    try w.print("}};\ndefn {0s}(val) {{\n\tlocal i;\n\ti = match(val, vals_{0s});\n\tif i >= 0 then return names_{0s}[i];\n\treturn \"???\";\n}};\n", .{n});
}
fn aggregate(t: dt.Types, e: E, w: *W) !void {
    const n = e.alias;
    try w.print("sizeof{0s} = {1d};\naggr {0s} {{\n", .{ n, e.size });
    var empty = true;
    for (e.children.items) |i| {
        const m = t.entries.items[i];
        if (m.name.len == 0) continue;
        const v = t.resolve(m.ref) orelse continue;
        if (v.aggregate()) try w.print("\t{s}", .{v.alias}) else try w.print("\t'{c}'", .{letter(v.*)});
        try w.print(" {d} {s};\n", .{ m.value, m.name });
        empty = false;
    }
    if (empty) try w.writeAll("\t'X' 0 __dummy;\n");
    try w.print("}};\n\ndefn {0s}(addr) {{ indent_{0s}(addr, \"\"); }}\ndefn indent_{0s}(addr, indent) {{\n\tcomplex {0s} addr;\n", .{n});
    for (e.children.items) |i| {
        const m = t.entries.items[i];
        if (m.name.len == 0) continue;
        const v = t.resolve(m.ref) orelse continue;
        try w.print("\tprint(indent, \"{s}\t", .{m.name});
        if (v.aggregate()) {
            try w.print("{s}{{\\n\");\n\tindent_{s}(addr+{d}, indent+\"  \");\n\tprint(indent, \"}}\\n\");\n", .{ if (v.anonymous) "" else v.alias, v.alias, m.value });
            continue;
        }
        if (v.tag == T.pointer_type) if (t.resolve(v.ref)) |p| {
            if (p.aggregate()) try w.print("({s})", .{p.alias});
        };
        try w.print("\", addr.{s}", .{m.name});
        if (v.tag == T.array_type) try w.writeAll("\\X");
        if (v.tag == T.enumeration_type) try w.print(", \" \", {s}(addr.{s})", .{ v.alias, m.name });
        try w.writeAll(", \"\\n\");\n");
    }
    try w.writeAll("};\n\n");
}
fn number(e: *E, generation: *usize) void {
    if (e.generation != 0) return;
    generation.* += 1;
    e.generation = generation.*;
}

fn emit(a: Alloc, t: dt.Types, prefix: Str, w: *W, generation: *usize) !void {
    var list: std.ArrayList(*E) = .empty;
    for (t.entries.items) |*e| {
        // Acid assigns type numbers in encounter order, including forward references.
        switch (e.tag) {
            T.structure_type, T.union_type, T.class_type, T.enumeration_type, T.base_type, T.subroutine_type, T.typedef, T.pointer_type, T.array_type, T.const_type, T.volatile_type => number(e, generation),
            else => {},
        }
        switch (e.tag) {
            T.member, T.variable, T.formal_parameter, T.typedef, T.pointer_type, T.array_type, T.const_type, T.volatile_type => if (t.index.get(e.ref)) |index| number(&t.entries.items[index], generation),
            else => {},
        }
        if (e.aggregate() or e.tag == T.enumeration_type) try list.append(a, e) else e.name = try fixed(a, e.name);
    }
    std.mem.sort(*E, list.items, {}, less);
    for (list.items) |e| {
        if (e.alias.len != 0) {
            e.alias = try fixed(a, e.alias);
        } else if (e.name.len != 0) {
            e.alias = try std.fmt.allocPrint(a, "{s}_{s}", .{ if (e.tag == T.union_type) "union" else "struct", e.name });
        } else {
            e.alias = try std.fmt.allocPrint(a, "{s}_{d}_", .{ prefix, e.generation });
            e.anonymous = true;
        }
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (list.items) |e| {
        if ((try seen.getOrPut(a, e.alias)).found_existing) continue;
        if (e.aggregate()) try aggregate(t, e.*, w) else try enumeration(t, e.*, w);
    }
    for (t.entries.items) |e| {
        if ((e.tag != T.variable and e.tag != T.formal_parameter) or e.name.len == 0) continue;
        var v = t.resolve(e.ref) orelse continue;
        if (v.tag == T.pointer_type) v = t.resolve(v.ref) orelse continue;
        if (!v.aggregate()) continue;
        try w.print("complex {s} ", .{v.alias});
        var parent = e.parent;
        while (parent) |i| {
            const p = t.entries.items[i];
            if (p.tag == T.subprogram and p.name.len != 0) {
                try w.print("{s}:", .{p.name});
                break;
            }
            parent = p.parent;
        }
        try w.print("{s};\n", .{e.name});
    }
}
fn usage() u8 {
    std.debug.print("usage: acidtypes [-v] [-p prefix] executable...\n", .{});
    return 1;
}
fn diagnostic(w: *W, op: Str, path: Str, msg: Str) !void {
    try w.print("// {s} {s}: {s}\n\n", .{ op, path, msg });
    std.debug.print("{s} {s}: {s}\n", .{ op, path, msg });
}
pub fn run(io: Io, gpa: Alloc, args: []const [:0]const u8, w: *W) !u8 {
    var prefix: Str = "";
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') {
        const arg = args[i];
        i += 1;
        if (std.mem.eql(u8, arg, "--")) break;
        for (arg[1..], 2..) |c, j| switch (c) {
            'v' => {},
            'p' => {
                if (j < arg.len) prefix = arg[j..] else {
                    if (i == args.len) return usage();
                    prefix = args[i];
                    i += 1;
                }
                break;
            },
            else => return usage(),
        };
    }
    if (i == args.len) return usage();
    var generation: usize = 0;
    for (args[i..]) |path| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try w.print("\n//\n// symbols for {s}\n//\n\n", .{path});
        const data = Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited) catch |err| {
            try diagnostic(w, "open", path, if (err == error.FileNotFound) "No such file or directory" else @errorName(err));
            continue;
        };
        var d: std.debug.Dwarf = .{};
        var stabs: @import("mach.zig").Stabs = .{};
        const hdr = (@import("mach.zig").sections(data, &d, &stabs) catch null) orelse {
            try diagnostic(w, "open", path, "unknown file type: magic doesn't match");
            continue;
        };
        if (d.section(.debug_info) == null and stabs.records.len == 0) {
            try w.print("// no debugging symbols in {s}\n\n", .{path});
            continue;
        }
        var t: dt.Types = .{};
        t.read(a, d, hdr.endian) catch |err| {
            try diagnostic(w, "dwarf2acid", path, @errorName(err));
            continue;
        };
        try emit(a, t, prefix, w, &generation);
        if (stabs.records.len != 0) {
            const legacy = @import("stabtypes.zig").read(a, stabs, hdr.endian) catch |err| {
                try diagnostic(w, "dwarf2acid", path, @errorName(err));
                continue;
            };
            try emit(a, legacy, prefix, w, &generation);
        }
    }
    return 0;
}
