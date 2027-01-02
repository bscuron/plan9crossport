// Structured table records and pre-layout grid assignment from libhtml.
const std = @import("std");
const h = @import("htmlitems.zig");
const draw = @import("draw.zig");

// The layout engine owns these opaque handles, as in html.h.
pub const Lay = opaque {};

pub const TFparsing = 1 << 7;
pub const TFnowrap = 1 << 6;
pub const TFisth = 1 << 5;

pub const Alignment = struct {
    halign: h.Align = .none,
    valign: h.Align = .none,
};

pub const Background = struct {
    color: u32 = 0xffffff,
    image: ?[]const u8 = null,
};

pub const Tablecol = struct {
    width: usize = 0,
    pos: draw.Point = draw.ZP,
    alignment: Alignment = .{},
};

pub const Tablerow = struct {
    next: ?*Tablerow = null,
    cells: ?*Tablecell = null,
    alignment: Alignment = .{},
    background: Background,
    flags: u8 = TFparsing,
    height: usize = 0,
    pos: draw.Point = draw.ZP,
    ascent: i32 = 0,
};

pub const Tablecell = struct {
    next: ?*Tablecell,
    nextinrow: ?*Tablecell,
    cellid: usize,
    content: ?*h.Item = null,
    lay: ?*Lay = null,
    rowspan: usize,
    colspan: usize,
    alignment: Alignment,
    flags: u8,
    wspec: h.Dimen,
    hspec: u32,
    background: Background,
    minw: usize = 0,
    maxw: usize = 0,
    ascent: i32 = 0,
    pos: draw.Point = draw.ZP,
    row: usize = 0,
    col: usize = 0,
};

pub const Table = struct {
    next: ?*Table = null,
    tableid: usize,
    rows: []Tablerow = &.{},
    cols: []Tablecol = &.{},
    nrow: usize = 0,
    ncol: usize = 0,
    cells: ?*Tablecell = null,
    // The C parser assigns cell IDs but leaves this layout field at zero.
    ncell: usize = 0,
    grid: [][]?*Tablecell = &.{},
    alignment: Alignment,
    width: h.Dimen,
    border: i64,
    cellspacing: u32,
    cellpadding: u32,
    background: Background,
    caption: ?*h.Item = null,
    caption_place: h.Align = .bottom,
    caption_lay: ?*Lay = null,
    // newtable clears this immediately after assigning the opening token.
    tabletok: ?*const @import("html.zig").Item = null,
    caph: usize = 0,
    availw: usize = 0,
    totw: usize = 0,
    toth: usize = 0,
    flags: u8 = 0,

    pub fn finish(table: *Table, a: std.mem.Allocator, rows: []Tablerow) !void {
        table.rows = rows;
        table.nrow = rows.len;
        // finish_table copies the parsing list into an array before
        // reversing each cell list. The copied next pointers still refer
        // to the earlier parsing records, whose heads are the last cells.
        if (rows.len > 1) {
            const previous = try a.dupe(Tablerow, rows[0 .. rows.len - 1]);
            for (previous, rows[1..], 0..) |*record, *row, i| {
                record.flags = 0;
                record.next = if (i == 0) null else &previous[i - 1];
                row.next = record;
            }
        }
        // Rows and global cell lists were built by prepending. Restore both
        // orders before exposing the document. Only the last cell of the
        // final row gets build.c's explicit rowspan adjustment.
        var cur = table.cells;
        table.cells = null;
        while (cur) |cell| {
            cur = cell.next;
            cell.next = table.cells;
            table.cells = cell;
        }

        // Compute placements before allocating the rectangular grid. A row
        // may need extra columns where a previous rowspan is still active.
        var occupied: std.ArrayList(usize) = .empty;
        for (rows, 0..) |*row, r| {
            row.flags = 0;
            cur = row.cells;
            if (r + 1 == rows.len) {
                if (cur) |last| {
                    if (last.rowspan > 1) last.rowspan = 1;
                }
            }
            row.cells = null;
            while (cur) |cell| {
                cur = cell.nextinrow;
                cell.nextinrow = row.cells;
                row.cells = cell;
            }
            var col: usize = 0;
            cur = row.cells;
            while (cur) |cell| : (cur = cell.nextinrow) {
                while (col < occupied.items.len and occupied.items[col] > r) col += 1;
                cell.row = r;
                cell.col = col;
                const end = std.math.add(usize, col, cell.colspan) catch return error.TableTooLarge;
                // Do not let a single extreme span expand tiny markup into
                // an unbounded dense pointer grid.
                if (end > (16 * 1024 * 1024) / rows.len) return error.TableTooLarge;
                if (end > occupied.items.len) try occupied.appendNTimes(a, 0, end - occupied.items.len);
                if (cell.rowspan > 1) {
                    @memset(occupied.items[col..end], r +| cell.rowspan);
                } else {
                    // finish_table consumes an existing rowspan only when it
                    // places that cell. A colspan can cross an occupied column
                    // and postpone its remaining rows without replacing it.
                    for (occupied.items[col..end]) |*until| {
                        if (until.* > r) until.* +|= 1;
                    }
                }
                col = end;
            }
        }
        table.ncol = occupied.items.len;
        table.cols = try a.alloc(Tablecol, table.ncol);
        @memset(table.cols, .{});
        table.grid = try a.alloc([]?*Tablecell, rows.len);
        const slots = try a.alloc(?*Tablecell, table.ncol * rows.len);
        @memset(slots, null);
        for (table.grid, 0..) |*row, r| row.* = slots[r * table.ncol ..][0..table.ncol];
        cur = table.cells;
        while (cur) |cell| : (cur = cell.next) {
            @memset(table.grid[cell.row][cell.col..][0..cell.colspan], cell);
        }
        // Fill only unclaimed positions. A new multi-row cell supersedes
        // the previous span in each of its columns.
        for (0..table.ncol) |col| {
            var pending: ?*Tablecell = null;
            var left: usize = 0;
            for (table.grid) |row| {
                if (row[col]) |cell| {
                    if (cell.rowspan > 1) {
                        pending = cell;
                        left = cell.rowspan - 1;
                    }
                } else if (left > 0) {
                    row[col] = pending;
                    left -= 1;
                }
            }
        }
    }
};

// Synthetic parsehtml(TextHtml, UTF_8) fixtures compared with libhtml.a.
const t = std.testing;

test "libhtml caption states nest in cells and stay open across a table close" {
    var nested = try h.parsehtml(t.allocator, "<table><td>A<caption>B</caption>C<td>D</table>", "", .utf8);
    defer nested.deinit();
    const table = nested.tables.?;
    try t.expectEqualStrings("B", table.caption.?.data.text.s);
    const first = table.cells.?.content.?;
    try t.expectEqualStrings("A", first.data.text.s);
    try t.expectEqualStrings("C", first.next.?.data.text.s);
    try t.expectEqualStrings("D", table.cells.?.next.?.content.?.data.text.s);

    var unclosed = try h.parsehtml(t.allocator, "before<table><caption>title<tr><td>cell</table>after", "", .utf8);
    defer unclosed.deinit();
    try t.expectEqualStrings("before", unclosed.items.?.data.text.s);
    try t.expect(unclosed.items.?.next == null);
    try t.expect(unclosed.tables.?.caption == null);
    try t.expectEqualStrings("cell", unclosed.tables.?.cells.?.content.?.data.text.s);
}

test "libhtml caption diagnostics track the available parser states" {
    var output = std.Io.Writer.Allocating.init(t.allocator);
    defer output.deinit();
    var doc = try h.parseDocument(t.allocator, "<caption>out</caption><table><caption>one</caption>" ++
        "<caption>two</caption><tr><td>cell</table>", "", .utf8, .{ .warnings = &output.writer });
    defer doc.deinit();
    try t.expectEqualStrings("warning: <CAPTION> outside <TABLE>\nwarning: unexpected </CAPTION>\n" ++
        "warning: more than one <CAPTION> in <TABLE>\nwarning: unexpected </CAPTION>\n", output.writer.buffered());
}

test "libhtml table caption, spacing, alignment and cell inheritance" {
    var doc = try h.parsehtml(t.allocator, "before<table width=80% align=center border cellpadding=2 cellspacing=4 bgcolor=red>" ++
        "<caption>Title <i>here</i></caption><tr align=right valign=top bgcolor=blue>" ++
        "<th rowspan=2 width=3em height=24 nowrap>Head<th colspan=2 align=left>B</tr>" ++
        "<tr><td bgcolor=#123456>one<td>two </tr></table>after", "", .utf8);
    defer doc.deinit();
    const item = doc.items.?.next.?;
    const table = doc.tables.?;
    try t.expect(table == item.data.table);
    try t.expectEqual(0x84800000, item.state);
    try t.expectEqualStrings("after", item.next.?.data.text.s);
    try t.expectEqual(0x84000000, item.next.?.state);
    try t.expectEqual(2, table.nrow);
    try t.expectEqual(3, table.ncol);
    try t.expectEqual(0, table.ncell);
    try t.expectEqual(.center, table.alignment.halign);
    try t.expectEqual(0x40000050, table.width.kindspec);
    try t.expectEqual(1, table.border);
    try t.expectEqual(4, table.cellspacing);
    try t.expectEqual(2, table.cellpadding);
    try t.expectEqual(0xff0000, table.background.color);
    try t.expectEqual(.top, table.caption_place);
    try t.expectEqualStrings("Title ", table.caption.?.data.text.s);
    try t.expectEqualStrings("here", table.caption.?.next.?.data.text.s);
    try t.expectEqual(7, table.caption.?.next.?.data.text.fnt);
    const header = table.cells.?;
    try t.expect(header == table.rows[0].cells.?);
    try t.expectEqual(.right, header.alignment.halign);
    try t.expectEqual(.top, header.alignment.valign);
    try t.expectEqual(TFisth | TFnowrap, header.flags);
    try t.expectEqual(0xcc, header.background.color);
    try t.expectEqual(0x2000002d, header.wspec.kindspec);
    try t.expectEqual(24, header.hspec);
    try t.expectEqual(0, header.content.?.state);
    try t.expectEqual(12, header.content.?.data.text.fnt);
    try t.expect(header == table.grid[1][0].?);
    const second = header.next.?;
    try t.expect(second == header.nextinrow.?);
    try t.expect(second == table.grid[0][2].?);
    try t.expectEqual(.left, second.alignment.halign);
    try t.expectEqual(.top, second.alignment.valign);
    try t.expect(second.nextinrow == null);
    const third = second.next.?;
    try t.expect(third == table.rows[1].cells.?);
    try t.expectEqual(0x123456, third.background.color);
    try t.expectEqual(.middle, third.alignment.valign);
    try t.expectEqual(1, third.row);
    try t.expectEqual(1, third.col);
    const fourth = third.next.?;
    try t.expectEqual(0xff0000, fourth.background.color);
    try t.expectEqualStrings("two", fourth.content.?.data.text.s);
}

test "libhtml grid shares spanning cells and retains holes" {
    var doc = try h.parsehtml(t.allocator, "<table><tr><td rowspan=3 colspan=2>A<td>B<td>C<tr><td>D<tr><td>E</table>", "", .utf8);
    defer doc.deinit();
    const table = doc.tables.?;
    const expected = [_][4]usize{ .{ 1, 1, 2, 3 }, .{ 1, 1, 4, 0 }, .{ 1, 1, 5, 0 } };
    for (table.grid, expected) |row, ids| {
        for (row, ids) |cell, id| try t.expectEqual(id, if (cell) |c| c.cellid else 0);
    }
    try t.expect(table.grid[0][0] == table.grid[2][1]);
    try t.expectEqual(2, table.rows[2].cells.?.col);
}

test "libhtml nested tables keep parent and child content separate" {
    var doc = try h.parsehtml(t.allocator, "a<table><tr><td>b<table><tr><td>c</td></tr></table>d</td><td>e</td></tr></table>f", "", .utf8);
    defer doc.deinit();
    const outer = doc.tables.?;
    const inner = outer.next.?;
    try t.expectEqual(1, outer.tableid);
    try t.expectEqual(2, inner.tableid);
    try t.expectEqual(5, outer.cellspacing);
    try t.expectEqual(1, outer.cellpadding);
    try t.expectEqual(.bottom, outer.caption_place);
    try t.expectEqualStrings("a", doc.items.?.data.text.s);
    try t.expectEqualStrings("f", doc.items.?.next.?.next.?.data.text.s);
    const cell = outer.cells.?;
    try t.expectEqualStrings("b", cell.content.?.data.text.s);
    try t.expect(cell.content.?.next.?.data.table == inner);
    try t.expectEqualStrings("c", inner.cells.?.content.?.data.text.s);
    try t.expectEqualStrings("d", cell.content.?.next.?.next.?.data.text.s);
    try t.expectEqualStrings("e", cell.next.?.content.?.data.text.s);
}

test "libhtml table cell styles are local but anchors and forms are shared" {
    var doc = try h.parsehtml(t.allocator, "<body bgcolor=green><a href=x><form><table><tr><th>A<i>B</i>C<td><input name=field></tr>" ++
        "<tr><td colspan=2>text <a href=y>inner</a> tail</tr></table></form>outer</a>", "", .utf8);
    defer doc.deinit();
    const table = doc.tables.?;
    try t.expectEqual(0x8000, table.background.color);
    const first = table.cells.?;
    try t.expectEqual(.center, first.alignment.halign);
    var item = first.content;
    for ([_]u8{ 12, 7, 2 }) |fnt| {
        try t.expectEqual(fnt, item.?.data.text.fnt);
        try t.expectEqual(1, item.?.anchorid);
        item = item.?.next;
    }
    try t.expect(first.next.?.content.?.data.formfield == doc.forms.?.fields.?);
    try t.expectEqual(2, table.grid[1][0].?.content.?.next.?.anchorid);
    try t.expectEqual(1, doc.items.?.next.?.anchorid);
}

test "libhtml floating and incomplete tables and implied rows" {
    var doc = try h.parsehtml(t.allocator, "<table align=left><td>abc<td rowspan=2>def</table>done", "", .utf8);
    defer doc.deinit();
    const table = doc.items.?.data.float_table;
    try t.expectEqual(.left, table.alignment.halign);
    try t.expectEqual(1, table.nrow);
    try t.expectEqual(1, table.cells.?.next.?.rowspan);
    try t.expectEqual(h.IFwrap, doc.items.?.state);
    try t.expectEqualStrings("done", doc.items.?.next.?.data.text.s);

    var incomplete = try h.parsehtml(t.allocator, "x<table><tr></tr></table>y<table align=right><th>unclosed", "", .utf8);
    defer incomplete.deinit();
    try t.expectEqual(0, incomplete.tables.?.next.?.nrow);
    const last = incomplete.items.?.next.?.next.?;
    try t.expectEqual(h.IFwrap, last.state);
    try t.expectEqualStrings("unclosed", last.data.table.cells.?.content.?.data.text.s);
}

test "libhtml rejects extreme spans before allocating the grid" {
    try t.expectError(error.TableTooLarge, h.parsehtml(t.allocator, "<table><td colspan=4294967295>value</table>", "", .utf8));
}

test "libhtml widening for row spans keeps earlier rows intact" {
    // The original realloc path clears the beginning of each row and
    // leaves uninitialized slots at the newly allocated end.
    var doc = try h.parsehtml(t.allocator, "<table><tr><td rowspan=2>A<td>B<tr><td>C<td>D</table>", "", .utf8);
    defer doc.deinit();
    const table = doc.tables.?;
    try t.expectEqual(3, table.ncol);
    try t.expect(table.grid[0][0] == table.cells);
    try t.expect(table.grid[0][0] == table.grid[1][0]);
    try t.expect(table.grid[0][2] == null);
    try t.expectEqual(4, table.grid[1][2].?.cellid);
}

test "libhtml row and cell starts end paragraph alignment before table output" {
    for ([_][]const u8{
        "<p align=right>before<table align=left><tr><td>x</table>after",
        "<p align=right>before<table align=right><td>x</table>after",
        "<p align=right>before<table align=left><th>x</table>after",
    }) |input| {
        var doc = try h.parsehtml(t.allocator, input, "", .utf8);
        defer doc.deinit();
        const before = doc.items.?;
        try t.expectEqual(h.IFwrap | h.IFbrk | h.IFrjust, before.state);
        const table = before.next.?;
        try t.expectEqual(h.IFwrap, table.state);
        try t.expectEqual(h.IFwrap | h.IFbrk, table.next.?.state);
    }
    var doc = try h.parsehtml(t.allocator, "<p align=right>before<table><tr>middle<td>x", "", .utf8);
    defer doc.deinit();
    const middle = doc.items.?.next.?;
    try t.expectEqualStrings("middle", middle.data.text.s);
    try t.expectEqual(h.IFwrap, middle.state);
    try t.expectEqual(h.IFwrap, middle.next.?.state);
}

test "libhtml floating table wrapper takes metadata from the closing tag" {
    var doc = try h.parsehtml(t.allocator, "<table align=right id=a><td>x</table id=b>" ++
        "<table id=c><td>y</table id=d>", "", .utf8);
    defer doc.deinit();
    const wrapper = doc.items.?;
    try t.expectEqualStrings("b", wrapper.genattr.?.id.?);
    try t.expect(wrapper.floating.?.item.genattr == null);
    try t.expect(wrapper.next.?.genattr == null);
}

test "libhtml finishing a table resumes output in skipped markup" {
    for ([_][]const u8{ "x<style>hidden<table><td>cell</table>after</style>end", "x<style>hidden<table><td>cell" }, 0..) |input, i| {
        var doc = try h.parsehtml(t.allocator, input, "", .utf8);
        defer doc.deinit();
        const table = doc.items.?.next.?;
        try t.expectEqualStrings("cell", table.data.table.cells.?.content.?.data.text.s);
        if (i == 0) {
            try t.expectEqualStrings("after", table.next.?.data.text.s);
            try t.expectEqualStrings("end", table.next.?.next.?.data.text.s);
        } else try t.expect(table.next == null);
    }
    var doc = try h.parsehtml(t.allocator, "x<style>hidden<table></table>after", "", .utf8);
    defer doc.deinit();
    try t.expectEqualStrings("after", doc.items.?.next.?.data.text.s);
}

test "libhtml captions start black and pop to the document color" {
    for ([_][]const u8{
        "<body text=red><table><caption>a<font color=green>b</font>c</caption><th>d</font>e</sup>f</pre>g<td>h</table>i",
        "<body text=red><table><caption>a<a href=x>b</a>c</caption><td>d</table>e",
    }, [_]u32{ 0x8000, 0xcc }, 0..) |input, middle, i| {
        var doc = try h.parsehtml(t.allocator, input, "", .utf8);
        defer doc.deinit();
        const table = doc.tables.?;
        var item = table.caption;
        for ([_]u32{ 0, middle, 0xff0000 }) |fg| {
            try t.expectEqual(fg, item.?.data.text.fg);
            item = item.?.next;
        }
        if (i == 0) {
            item = table.cells.?.content;
            for ("defg") |letter| {
                try t.expectEqualStrings(&.{letter}, item.?.data.text.s);
                try t.expectEqual(12, item.?.data.text.fnt);
                item = item.?.next;
            }
        }
    }
}

test "libhtml a body color change in a cell preserves the outer foreground" {
    var doc = try h.parsehtml(t.allocator, "<body text=red><table><td>a<body text=green>b<td>c</table>d", "", .utf8);
    defer doc.deinit();
    const first = doc.tables.?.cells.?;
    try t.expectEqual(0x8000, doc.text);
    try t.expectEqual(0xff0000, first.content.?.data.text.fg);
    try t.expectEqual(0x8000, first.content.?.next.?.data.text.fg);
    try t.expectEqual(0xff0000, first.next.?.content.?.data.text.fg);
    try t.expectEqual(0xff0000, doc.items.?.next.?.data.text.fg);
}

test "libhtml finished table rows keep the original parsing links" {
    var doc = try h.parsehtml(t.allocator, "<table><tr><td>a<td>b<tr><td>c<td>d</tr><tr><td>e<td>f</table>", "", .utf8);
    defer doc.deinit();
    const table = doc.tables.?;
    try t.expect(table.tabletok == null);
    const rows = table.rows;
    try t.expectEqual(3, rows.len);
    try t.expect(rows[0].next == null);
    for (rows, 0..) |row, i| try t.expectEqual(2 * i + 1, row.cells.?.cellid);
    const previous = rows[2].next.?;
    try t.expectEqual(0, previous.flags);
    try t.expectEqual(4, previous.cells.?.cellid);
    try t.expect(previous.cells == rows[1].cells.?.nextinrow);
    try t.expect(previous.next == rows[1].next);
    try t.expectEqual(2, previous.next.?.cells.?.cellid);
    try t.expect(previous.next.?.next == null);
}

test "libhtml an empty row cannot reopen the preceding row" {
    var doc = try h.parsehtml(t.allocator, "<table><tr><td>a<tr></tr><td>b</table>", "", .utf8);
    defer doc.deinit();
    const table = doc.tables.?;
    try t.expectEqual(2, table.nrow);
    try t.expectEqual(1, table.ncol);
    try t.expectEqual(1, table.grid[0][0].?.cellid);
    try t.expectEqual(2, table.grid[1][0].?.cellid);
}

test "libhtml colspan crossing a rowspan defers or replaces the earlier cell" {
    var doc = try h.parsehtml(t.allocator, "<table><tr><td>A<td rowspan=2>B<td>C<td>D" ++
        "<tr><td colspan=2>E<td>F<td>G<tr><td>H<td>I<td>J</table>", "", .utf8);
    defer doc.deinit();
    const table = doc.tables.?;
    const expected = [_][4]usize{ .{ 1, 2, 3, 4 }, .{ 5, 5, 6, 7 }, .{ 8, 2, 9, 10 } };
    for (table.grid, expected) |row, ids| {
        for (row, ids) |cell, id| try t.expectEqual(id, cell.?.cellid);
    }
    try t.expect(table.grid[2][1] == table.grid[0][1]);
    try t.expectEqual(2, table.rows[2].cells.?.nextinrow.?.col);

    var replaced = try h.parsehtml(t.allocator, "<table><tr><td>A<td rowspan=3>B<td>C<td>D" ++
        "<tr><td rowspan=2 colspan=2>E<td>F<td>G<tr><td>H<td>I<tr><td>J<td>K<td>L<td>M</table>", "", .utf8);
    defer replaced.deinit();
    const grid = replaced.tables.?.grid;
    try t.expect(grid[1][0] == grid[2][1]);
    try t.expectEqual(11, grid[3][1].?.cellid);
}
