const std = @import("std");
const utf = @import("utf.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Str = []const u8;
const Args = []const [:0]const u8;

fn number(s: *Str, default: usize) usize {
    var n: usize = 0;
    while (s.len != 0 and std.ascii.isDigit(s.*[0])) {
        n = n *| 10 +| (s.*[0] - '0');
        s.* = s.*[1..];
    }
    return if (n == 0) default else n;
}

fn character(s: *Str, default: u8) u8 {
    if (s.len == 0 or std.ascii.isDigit(s.*[0])) return default;
    const c = s.*[0];
    s.* = s.*[1..];
    return c;
}

const Options = struct {
    files: std.ArrayList(Str) = .empty,
    length: usize = 66,
    width: usize = 0,
    page_capacity: usize = 0,
    margin: usize = 10,
    spacing: usize = 1,
    offset: usize = 0,
    columns: usize = 1,
    balance: bool = false,
    mode: enum { down, across, merge } = .down,
    first: usize = 1,
    heading: ?Str = null,
    pad: bool = false,
    feed: bool = false,
    separator: ?u8 = null,
    num: usize = 0,
    num_sep: u8 = '\t',
    expand: usize = 0,
    expand_char: u8 = '\t',
    compress: usize = 0,
    compress_char: u8 = '\t',

    fn expands(o: *const Options, c: u21) bool {
        return o.expand != 0 and o.expand_char < 128 and o.expand_char == c;
    }

    fn parse(o: *Options, a: Allocator, argv: Args) !void {
        var args = argv;
        while (args.len > 0) {
            var arg: Str = args[0];
            args = args[1..];
            if (arg.len == 0 or (arg[0] != '-' and arg[0] != '+')) {
                try o.files.append(a, arg);
                continue;
            }
            if (std.mem.eql(u8, arg, "-")) {
                try o.files.append(a, "");
                continue;
            }
            if (arg[0] == '-') arg = arg[1..];
            var heading_args: usize = 0;
            while (arg.len > 0) {
                const c = std.ascii.toLower(arg[0]);
                if (std.ascii.isDigit(c)) {
                    o.columns = number(&arg, 1);
                    continue;
                }
                arg = arg[1..];
                switch (c) {
                    '+' => o.first = number(&arg, 1),
                    'd' => o.spacing = 2,
                    'e' => {
                        o.expand_char = character(&arg, o.expand_char);
                        o.expand = number(&arg, 8);
                    },
                    'i' => {
                        o.compress_char = character(&arg, o.compress_char);
                        o.compress = number(&arg, 8);
                    },
                    'h' => {
                        // findopt decrements argc for each h, but does
                        // not advance argv until the whole option ends.
                        if (heading_args == args.len) continue;
                        heading_args += 1;
                        o.heading = args[0];
                    },
                    'f' => o.feed = true,
                    'l' => o.length = number(&arg, 66),
                    'w' => o.width = number(&arg, 0),
                    'o' => o.offset = number(&arg, 0),
                    'a' => o.mode = .across,
                    'm' => o.mode = .merge,
                    'p' => o.pad = true,
                    't' => o.margin = 0,
                    'b' => o.balance = true,
                    's' => {
                        o.separator = if (arg.len > 0) arg[0] else '\t';
                        if (arg.len > 0) arg = arg[1..];
                    },
                    'n' => {
                        o.num_sep = character(&arg, o.num_sep);
                        o.num = number(&arg, 5);
                        o.balance = true;
                    },
                    else => return error.BadOption,
                }
            }
            if (heading_args != 0) args = args[1 .. args.len - heading_args + 1];
        }
        if (o.files.items.len == 0) try o.files.append(a, "");
        if (o.mode == .merge) o.columns = o.files.items.len;
        if (o.length <= o.margin) o.margin = 0;
        if (o.columns > 1 and o.expand == 0) o.expand = 8;
        if (o.width == 0) o.width = if (o.columns > 1 and o.separator == null) 72 else 512;
        o.width -|= if (o.mode == .merge) o.num else o.num *| o.columns;
        // nexbuf reserves a sentinel at the end of its rune buffer.
        o.page_capacity = ((o.length - o.margin / 2) / o.spacing +| 1) *| (o.width +| 1);
        o.width = (o.width -| (o.columns - 1)) / o.columns;
        if (o.width == 0) return error.TooNarrow;
    }
};

const Record = struct {
    text: []const u21,
    end: enum { newline, feed, eof } = .newline,
};

const Input = struct {
    file: Io.File,
    name: Str,
    reader: Io.File.Reader,
    eof: bool = false,
    buffer_left: usize = 0,

    fn bufferRune(in: *Input) !void {
        if (in.buffer_left <= 1) return error.PageBufferOverflow;
        in.buffer_left -= 1;
    }

    // Bgetrune treats a failed read as the end of this stream. For
    // example, an open directory is empty, and other files still print.
    fn peekRune(in: *Input, offset: usize) ?utf.Rune {
        if (in.eof) return null;
        const reader = &in.reader.interface;
        const lead = (reader.peek(offset + 1) catch return null)[offset];
        const bytes = reader.peek(offset + utf.required(lead)) catch return null;
        return utf.decode(bytes[offset..]);
    }

    fn pageReady(inputs: []Input) bool {
        // get(0) refills the first file's one-rune lookahead before
        // pr flushes the previous page. An exhausted first file gives
        // a blank cell if another merged file still has a complete rune.
        if (inputs[0].peekRune(0)) |r| {
            _ = inputs[0].peekRune(r.width);
            return true;
        }
        for (inputs[1..]) |*in| if (in.peekRune(0) != null) return true;
        return false;
    }

    fn next(in: *Input, a: Allocator, o: *const Options) !?Record {
        var text: std.ArrayList(u21) = .empty;
        const down = o.mode == .down and o.columns > 1;
        var pos: usize = 0;
        while (!in.eof) {
            const c = (utf.read(&in.reader.interface) catch null) orelse {
                in.eof = true;
                break;
            };
            if (c.value == '\n' and (down or !o.expands('\n'))) {
                if (down) try in.bufferRune();
                return .{ .text = text.items };
            }
            if (c.value == 12 and !down and !o.expands(12)) return .{ .text = text.items, .end = if (o.columns == 1) .feed else .newline };
            // nexbuf clips physical lines before expanding tabs or splitting
            // embedded form feeds into display rows.
            if (down) {
                if (c.value >= 32) pos += 1;
                const skip = pos > o.width;
                if (!skip) try in.bufferRune();
                if (c.value == 8 and pos == 0) {
                    in.buffer_left += 1;
                    continue;
                }
                if (c.value == 8 or c.value == 27) pos -|= 1;
                if (skip) continue;
            }
            try text.append(a, c.value);
        }
        if (text.items.len == 0) return null;
        return .{ .text = text.items, .end = .eof };
    }
};

// The down-column buffer is divided using complete newline-terminated
// lines. Only after that does get() treat a form feed as a line break.
fn columns(a: Allocator, lines: []const Record, o: *const Options, limit: usize) ![]const []const Record {
    const complete = lines.len - @as(usize, @intFromBool(lines[lines.len - 1].end == .eof));
    const result = try a.alloc([]const Record, @min(o.columns, lines.len));
    var start: usize = 0;
    for (result, 0..) |*column, index| {
        const n = if (!o.balance) limit else complete / o.columns + @as(usize, @intFromBool(index < complete % o.columns));
        const end = if (index + 1 == o.columns) lines.len else @min(start +| n, lines.len);
        var cells: std.ArrayList(Record) = .empty;
        var physical = lines[start..end];
        var joined: [1]Record = undefined;
        if (o.expands('\n') and physical.len != 0) {
            // nexbuf splits physical lines before get() expands a
            // newline selected as the input tab character.
            var text: std.ArrayList(u21) = .empty;
            for (physical) |line| {
                try text.appendSlice(a, line.text);
                if (line.end == .newline) try text.append(a, '\n');
            }
            joined[0] = .{ .text = text.items, .end = .eof };
            physical = &joined;
        }
        for (physical) |line| {
            if (o.expands(12)) {
                try cells.append(a, line);
                continue;
            }
            var rest = line.text;
            while (std.mem.findScalar(u21, rest, 12)) |split| {
                try cells.append(a, .{ .text = rest[0..split] });
                rest = rest[split + 1 ..];
            }
            if (rest.len != 0 or line.end != .eof) try cells.append(a, .{ .text = rest, .end = line.end });
        }
        column.* = cells.items;
        start = end;
    }
    return result;
}

const Row = struct {
    o: *const Options,
    w: *Io.Writer,
    pending: usize,
    pos: i128 = 0,
    extra_lines: usize = 0,
    input_pos: usize = 0,
    col: usize = 0,
    printed: usize = 0,

    fn flush(row: *Row) !void {
        const tab = row.o.compress;
        while (row.pending > 0) {
            const n = if (tab != 0) @as(i128, tab) - @rem(row.pos, tab) else 0;
            if (n > 0 and row.pending > 1 and row.pending >= n) {
                try row.w.writeByte(row.o.compress_char);
                row.pos += n;
                row.pending -= @intCast(n);
            } else {
                try row.w.writeByte(' ');
                row.pos += 1;
                row.pending -= 1;
            }
        }
    }

    fn numberLabel(row: *Row, n: usize) !void {
        try row.flush();
        var buf: [32]u8 = undefined;
        const s = try std.fmt.bufPrint(&buf, "{d}", .{n});
        try row.w.splatByteAll(' ', row.o.num -| s.len);
        try row.w.writeAll(s);
        row.pos += row.o.num;
        try row.separator(row.o.num_sep);
    }

    fn cell(row: *Row, text: []const u21) !void {
        row.col = 0;
        row.printed = 0;
        for (text) |c| {
            if (c == ' ' or row.o.expands(c)) {
                const n = if (row.o.expands(c)) row.o.expand - row.input_pos % row.o.expand else 1;
                row.input_pos +|= n;
                row.col +|= n;
                row.pending +|= n;
                continue;
            }
            if (c >= 32) row.input_pos +|= 1 else if (c == '\r') row.input_pos = 0 else if (c == 8 or c == 27) row.input_pos -|= 1;
            try row.put(c);
        }
    }

    // pr.c routes both separators through put before resetting the
    // column position. A full column can suppress either separator.
    fn separator(row: *Row, c: u8) !void {
        // Option characters are signed bytes in pr.c. A high byte
        // reaches Bputrune as Runeerror but ISPRINT gives it zero width.
        if (c < 128) return row.put(c);
        if (row.col > row.o.width) return;
        try row.flush();
        try utf.write(row.w, 0xfffd);
        row.printed = row.col;
    }

    fn put(row: *Row, c: u21) !void {
        if (c == ' ') {
            row.pending +|= 1;
            row.col +|= 1;
            return;
        }
        if (c == 8 or c == 27) {
            if (c == 8 and row.col == 0) return;
            if (c == 8 and row.pending == 0 and row.col > row.printed) {
                row.col -= 1;
                return;
            }
            row.col -|= 1;
            if (c == 8 and row.pending != 0) {
                row.pending -= 1;
                return;
            }
        } else if (c == '\r' or c == '\n' or c == 12) {
            if (c == '\n') row.extra_lines += 1;
            row.printed = 0;
            row.pending = 0;
            row.pos = 0;
            row.col = 0;
        } else if (c >= 32) row.col +|= 1;
        if (row.col > row.o.width) return;
        try row.flush();
        try utf.write(row.w, c);
        row.printed = row.col;
        if (c >= 32) row.pos += 1 else if (c == 8 or c == 27) row.pos -|= 1;
    }
};

fn printPages(io: Io, alloc: Allocator, zone: ?Str, o: *const Options, inputs: []Input, out: *Io.Writer) !bool {
    const down = o.mode == .down and o.columns > 1;
    const body = o.length - o.margin;
    // A newline used as a separator counts against the page length.
    // Buffered columns still fill a complete physical page before output.
    const separators = if (o.separator == '\n') o.columns - 1 else 0;
    const number_lines: usize = if (o.num != 0 and o.num_sep == '\n') (if (o.mode == .across) o.columns else 1) else 0;
    const physical_rows = body / o.spacing;
    // mustopen peeks one rune. Buffered columns undo that with Bungetc,
    // which pushes back just the final byte of the first rune. The next
    // decode sees a lone continuation byte, or EOF if it was the last byte.
    if (down) {
        const first = inputs[0].peekRune(0) orelse return false;
        inputs[0].reader.interface.toss(first.width - 1);
        if (physical_rows == 0) return true;
    }
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var page: usize = 0;
    var line: usize = 1;
    var date_buf: [128]u8 = undefined;
    var date = Io.Writer.fixed(&date_buf);
    if (o.margin != 0) {
        const seconds = if (inputs.len == 1 and inputs[0].name.len != 0)
            (try inputs[0].file.stat(io)).mtime.toSeconds()
        else
            Io.Timestamp.now(io, .real).toSeconds();
        try @import("calendar.zig").writeDate(io, zone, seconds, &date);
    }
    var finished = false;
    while (!finished) {
        if (!down) {
            if (!Input.pageReady(inputs)) break;
            try out.flush();
        }
        // Suppressed pages skip numberLabel() but still emit separators
        // through put(), which increments Line before checking Fpage.
        const skipped = page + 1 < o.first;
        const height = o.spacing +| separators +| (if (skipped) 0 else number_lines);
        const display_rows = (body - 1) / height + 1;
        const row_limit = if (down) physical_rows else display_rows;
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var records: std.ArrayList(Record) = .empty;
        var forced = false;
        if (down) inputs[0].buffer_left = o.page_capacity;
        if (o.mode == .merge and inputs.len > 1) {
            // An exhausted file supplies blank cells while any other
            // stream still has input. The last row stops at the last file
            // with actual data, including on an exact page boundary.
            var last: usize = 0;
            for (0..row_limit) |_| {
                const before = records.items.len;
                for (inputs) |*in| {
                    const data = try in.next(a, o);
                    try records.append(a, data orelse .{ .text = &.{} });
                    if (data != null) last = records.items.len;
                }
                if (last <= before) {
                    records.items.len = last;
                    break;
                }
            }
            if (last < records.items.len) {
                for (inputs) |*in| {
                    if (in.peekRune(0) != null) break;
                } else records.items.len = last;
            }
        } else {
            while (records.items.len < row_limit *| o.columns) {
                const data = try inputs[0].next(a, o) orelse break;
                try records.append(a, data);
                if (data.end == .feed) {
                    forced = true;
                    break;
                }
            }
        }
        const count = records.items.len;
        if (count == 0) break;
        const cols = if (down) try columns(a, records.items, o, physical_rows) else &.{};
        // nexbuf fills only complete double-spaced rows. On an odd body
        // putpage asks for another row, and exhausting any column on
        // that row stops the file even if physical input remains.
        if (down) {
            finished = cols.len < o.columns;
            for (cols) |column| {
                if (column.len < display_rows) finished = true;
            }
        }
        // On a short final page some separators may be absent. Count
        // actual emitted newlines before ending a buffered page.
        const rows = if (down) cols[0].len else (count + o.columns - 1) / o.columns;
        if (rows == 0) break;
        // Down columns call nexbuf before the first get(0).
        if (down) try out.flush();
        if (down and rows <= display_rows and cols[0][rows - 1].end == .eof) finished = true;
        page += 1;
        if (skipped) {
            const empty_feed = forced and records.items[count - 1].text.len == 0;
            line += (if (o.mode == .across) count else @min(rows, display_rows)) - @as(usize, @intFromBool(empty_feed));
            continue;
        }
        if (o.margin != 0) {
            const title = o.heading orelse if (inputs.len == 1) inputs[0].name else "";
            const stamp = date.buffered();
            try out.writeAll("\n\n");
            var header = Row{ .w = out, .o = o, .pending = o.offset };
            try header.flush();
            try out.print("{s} {s}  {f} Page {d}\n\n\n", .{ stamp[4..16], stamp[stamp.len - 5 .. stamp.len - 1], utf.fmtString(title), page });
        }
        var printed: usize = o.margin / 2;
        var input_pos: usize = 0;
        for (0..rows) |i| {
            var row = Row{ .o = o, .w = out, .pending = o.offset };
            var unterminated = false;
            var first = true;
            for (0..o.columns) |col| {
                const data = if (down) blk: {
                    if (col >= cols.len or i >= cols[col].len) break;
                    break :blk cols[col][i];
                } else blk: {
                    const index = i * o.columns + col;
                    if (index >= count) break;
                    break :blk records.items[index];
                };
                if (data.end == .feed and data.text.len == 0) break;
                if (!first) {
                    if (o.separator) |c| {
                        try row.separator(c);
                    } else row.pending = @max(1, row.pending +| o.width +| 1 -| row.col);
                }
                if (o.num != 0 and (first or o.mode == .across)) {
                    try row.numberLabel(line);
                    line += 1;
                }
                first = false;
                row.input_pos = input_pos;
                try row.cell(data.text);
                // get() synthesizes a newline for an exhausted merge file
                // while another stream has input, resetting tab expansion.
                input_pos = if (data.end == .eof and o.mode != .merge) row.input_pos else 0;
                unterminated = data.end == .eof and col == 0;
                if (data.end == .feed or (down and data.end == .eof)) break;
            }
            printed += row.extra_lines;
            if (forced and i == rows - 1 or unterminated) break;
            const n = @max(1, @min(o.spacing, o.length - o.margin / 2 -| printed));
            try out.splatByteAll('\n', n);
            printed += n;
            if (printed >= o.length - o.margin / 2) break;
        }
        if (o.margin != 0 or forced or printed >= o.length) {
            if (o.feed) try out.writeByte(12) else try out.splatByteAll('\n', o.length -| printed);
        }
    }
    if (o.pad and page % 2 == 1 and page >= o.first) {
        if (o.feed) try out.writeByte(12) else try out.splatByteAll('\n', o.length);
    }
    return down or page != 0;
}

fn fatal(out: *Io.Writer, message: Str) !u8 {
    // die() writes the diagnostic on stderr but its newline on stdout.
    try out.flush();
    std.debug.print("pr: {s}", .{message});
    try out.writeByte('\n');
    return 1;
}

pub fn run(io: Io, alloc: Allocator, zone: ?Str, args: Args, out: *Io.Writer) !u8 {
    var o = Options{};
    defer o.files.deinit(alloc);
    o.parse(alloc, args) catch |err| {
        const msg: Str = switch (err) {
            error.TooNarrow => "width too small",
            error.OutOfMemory => return err,
            else => "bad option",
        };
        return fatal(out, msg);
    };
    const group = if (o.mode == .merge) o.columns else 1;
    var readers: [9]Input = undefined;
    var buffers: [9][8192]u8 = undefined;
    var status: u8 = 0;
    var start: usize = 0;
    while (start < o.files.items.len) : (start += group) {
        var opened: usize = 0;
        defer for (readers[0..opened]) |in| {
            if (in.name.len != 0) in.file.close(io);
        };
        for (o.files.items[start..][0..group], 0..) |name, index| {
            if (index == readers.len) return fatal(out, "too many files");
            const f = if (name.len == 0) Io.File.stdin() else Io.Dir.cwd().openFile(io, name, .{}) catch {
                std.debug.print("pr: can't open {f}\n\n", .{utf.fmtString(name)});
                status = 1;
                continue;
            };
            readers[opened] = .{ .file = f, .name = name, .reader = f.readerStreaming(io, &buffers[opened]) };
            // mustopen reads the first rune of each merge file in order.
            if (o.mode == .merge) _ = readers[opened].peekRune(0);
            opened += 1;
        }
        if (opened != group) continue;
        const nonempty = printPages(io, alloc, zone, &o, readers[0..group], out) catch |err| switch (err) {
            error.PageBufferOverflow => return fatal(out, "page-buffer overflow"),
            else => return err,
        };
        if (!nonempty and o.mode != .merge) {
            std.debug.print("pr: {f} -- empty file\n\n", .{utf.fmtString(readers[0].name)});
            status = 1;
        }
    }
    return status;
}

test "pr balances columns and expands custom tabs" {
    var o = Options{};
    defer o.files.deinit(std.testing.allocator);
    try o.parse(std.testing.allocator, &.{ "-t2b", "-e:4", "-w15" });
    try std.testing.expect(o.balance);
    try std.testing.expectEqual(7, o.width);
    var buf: [64]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var row = Row{ .o = &o, .w = &w, .pending = 0 };
    try row.cell(&.{ 'a', ':', 'b' });
    try std.testing.expectEqualStrings("a   b", w.buffered());
}

test "pr grouped heading flags and signed byte separators" {
    var o = Options{};
    defer o.files.deinit(std.testing.allocator);
    try o.parse(std.testing.allocator, &.{ "-hh", "title", "first", "last" });
    try std.testing.expectEqualStrings("title", o.heading.?);
    try std.testing.expectEqual(1, o.files.items.len);
    try std.testing.expectEqualStrings("first", o.files.items[0]);
    var buf: [8]u8 = undefined;
    var w = Io.Writer.fixed(&buf);
    var row = Row{ .o = &o, .w = &w, .pending = 0, .col = o.width };
    try row.separator(0x80);
    try std.testing.expectEqualStrings("�", w.buffered());
    try std.testing.expectEqual(o.width, row.col);
}
