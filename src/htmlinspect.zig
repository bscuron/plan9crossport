// Item diagnostics and post-parse checks from libhtml/build.c.
const std = @import("std");
const h = @import("htmlitems.zig");
const Writer = std.Io.Writer;
const Str = []const u8;
const huge = 10000;

fn dimension(out: *Writer, d: h.Dimen) Writer.Error!void {
    try out.print("{d}", .{h.dimenspec(d)});
    switch (h.dimenkind(d)) {
        .percent => try out.writeByte('%'),
        .relative => try out.writeByte('*'),
        else => {},
    }
}

fn stateText(out: *Writer, state: u32) Writer.Error!void {
    if (state & h.IFbrk != 0) {
        const clear: Str = switch (state & (h.IFcleft | h.IFcright)) {
            h.IFcleft => " left",
            h.IFcright => " right",
            h.IFcleft | h.IFcright => " both",
            else => "",
        };
        try out.print("brk({d}{s})", .{ @intFromBool(state & h.IFbrksp != 0), clear });
    }
    if (state & h.IFnobrk != 0) try out.writeAll(" nobrk");
    if (state & h.IFwrap == 0) try out.writeAll(" nowrap");
    if (state & h.IFrjust != 0) try out.writeAll(" rjust");
    if (state & h.IFcjust != 0) try out.writeAll(" cjust");
    if (state & h.IFsmap != 0) try out.writeAll(" smap");
    const indent = (state & h.IFindentmask) >> h.IFindentshift;
    const hang = state & h.IFhangmask;
    if (indent > 0) try out.print(" indent={d}", .{indent});
    if (hang > 0) try out.print(" hang={d}", .{hang});
}

fn itemBody(out: *Writer, item: *const h.Item) Writer.Error!void {
    try stateText(out, item.state);
    switch (item.data) {
        .text => |text| try out.print(" Text '{s}', fnt={d}, fg={x}", .{ text.s, text.fnt, text.fg }),
        .rule => |rule| {
            try out.print("Rule size={d}, al={s}, wspec=", .{ rule.size, @tagName(rule.alignment) });
            try dimension(out, rule.wspec);
        },
        .image => |img| try out.print("Image src={s}, alt={s}, al={s}, w={d}, h={d} hsp={d}, vsp={d}, bd={d}, map={s}", .{
            img.imsrc,  img.altrep orelse "", @tagName(img.alignment), img.imwidth,                         img.imheight,
            img.hspace, img.vspace,           img.border,              if (img.map) |map| map.name else "",
        }),
        .formfield => |f| try out.print("Formfield {s}, fieldid={d}, formid={d}, name={s}, value={s}", .{
            @tagName(f.ftype), f.fieldid, f.form.formid, f.name orelse "", f.value orelse "",
        }),
        .table => |table| {
            try out.print("Table tableid={d}, width=", .{table.tableid});
            try dimension(out, table.width);
            try out.print(", nrow={d}, ncol={d}, ncell={d}, totw={d}, toth={d}\n", .{ table.nrow, table.ncol, table.ncell, table.totw, table.toth });
            var current = table.cells;
            while (current) |cell| : (current = cell.next)
                try out.print("Cell {d}.{d}, at ({d},{d}) ", .{ table.tableid, cell.cellid, cell.row, cell.col });
            try out.print("End of Table {d}", .{table.tableid});
        },
        .float, .float_table => {
            // The wrapped item has its own state, before additem applies
            // the enclosing paragraph and anchor to the float.
            const side = if (item.data == .float) item.data.float.alignment else item.data.float_table.alignment.halign;
            try out.print("Float, x={d} y={d}, side={s}, it=", .{ item.float_x, item.float_y, @tagName(side) });
            const inner = h.Item{
                .anchorid = 0,
                .state = if (item.data == .float and item.data.float.ismap) h.IFsmap else 0,
                .data = if (item.data == .float) .{ .image = item.data.float } else .{ .table = item.data.float_table },
            };
            try printItem(out, &inner);
        },
        .spacer => |kind| {
            const name: Str = switch (kind) {
                .none => "null",
                .general => "",
                else => @tagName(kind),
            };
            try out.print("Spacer {s} ", .{name});
        },
    }
}

fn printItem(out: *Writer, item: *const h.Item) Writer.Error!void {
    // The original %I formatter leaves two bytes free in its 2000-byte buffer.
    var buf: [1998]u8 = undefined;
    var bounded = Writer.fixed(&buf);
    itemBody(&bounded, item) catch {
        // snprint stops at a rune boundary. The next call can still
        // write ASCII into the bytes left by an incomplete rune.
        var start = bounded.end;
        while (start > 0 and buf[start - 1] & 0xc0 == 0x80) start -= 1;
        if (start > 0 and !@import("utf.zig").fullrune(buf[start - 1 .. bounded.end])) bounded.end = start - 1;
    };
    if (item.data == .float or item.data == .float_table)
        bounded.writeAll("\n\t") catch {};
    bounded.print(" w={d}, h={d}, a={d}, anchor={d}\n", .{ item.width, item.height, item.ascent, item.anchorid }) catch {};
    try out.writeAll(bounded.buffered());
}

/// Write the original printitems diagnostics to the supplied error writer.
pub fn printitems(out: *Writer, items: ?*const h.Item, msg: Str) Writer.Error!void {
    try out.print("{s}\n", .{msg});
    var current = items;
    while (current) |item| : (current = item.next) try printItem(out, item);
}

fn validDimension(d: h.Dimen) bool {
    return switch (h.dimenkind(d)) {
        .none => h.dimenspec(d) == 0,
        .pixels => h.dimenspec(d) < huge,
        else => true,
    };
}

fn validAlignment(a: @import("htmltable.zig").Alignment) bool {
    const horizontal = switch (a.halign) {
        .none, .left, .center, .right, .justify, .char => true,
        else => false,
    };
    const vertical = switch (a.valign) {
        .none, .top, .bottom, .middle, .baseline => true,
        else => false,
    };
    return horizontal and vertical;
}

fn validTable(out: *Writer, table: *const h.Table) Writer.Error!bool {
    if (!validAlignment(table.alignment) or !validDimension(table.width)) return false;
    if (table.border < 0 or table.border >= huge or table.cellspacing >= huge or table.cellpadding >= huge) return false;
    if (!try validitems(out, table.caption)) return false;
    if (table.caption_place != .top and table.caption_place != .bottom) return false;
    if (table.totw >= huge or table.toth >= huge) return false;
    if (table.nrow == 0 or table.ncol == 0) return true;
    if (table.rows.len != table.nrow or table.cols.len != table.ncol or table.grid.len != table.nrow) return false;
    for (table.rows) |row| if (row.height >= huge or row.ascent <= -huge or row.ascent >= huge or !validAlignment(row.alignment)) return false;
    for (table.cols) |col| if (col.width >= huge or !validAlignment(col.alignment)) return false;
    var current = table.cells;
    while (current) |cell| : (current = cell.next) {
        if (!validAlignment(cell.alignment) or !validDimension(cell.wspec)) return false;
        if (!try validitems(out, cell.content)) return false;
    }
    for (table.grid) |row| {
        if (row.len != table.ncol) return false;
        for (row) |cell| if (cell == null) return false;
    }
    return true;
}

fn validImage(img: *const h.Iimage) bool {
    return img.imwidth < huge and img.imheight < huge;
}

fn validItem(out: *Writer, item: *const h.Item) Writer.Error!bool {
    if (item.width >= huge or item.height >= huge or item.ascent <= -huge or item.ascent >= huge) return false;
    return switch (item.data) {
        .text => |text| text.fnt < 20 and text.ul <= 2,
        .rule => |rule| rule.size < huge,
        .image => |img| validImage(img),
        .float => |img| (img.alignment == .left or img.alignment == .right) and validImage(img),
        .formfield => |f| if (f.image) |img| validImage(img) else true,
        .table => |table| try validTable(out, table),
        .float_table => |table| (table.alignment.halign == .left or table.alignment.halign == .right) and try validTable(out, table),
        .spacer => true,
    };
}

/// Check item dimensions and descend into table captions and cells. Report
/// the first invalid item and its enclosing table, as in libhtml.
pub fn validitems(out: *Writer, items: ?*const h.Item) Writer.Error!bool {
    var current = items;
    while (current) |item| : (current = item.next) {
        if (!try validItem(out, item)) {
            try out.writeAll("invalid item: ");
            try printItem(out, item);
            try out.writeByte('\n');
            return false;
        }
    }
    return true;
}
