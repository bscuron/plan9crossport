const std = @import("std");
const Io = std.Io;
const Args = []const [:0]const u8;

const Pager = struct {
    io: Io,
    alloc: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    console: *Io.Reader,
    out: *Io.Writer,
    height: u32 = 22,

    fn page(p: Pager, in: *Io.Reader) !bool {
        while (true) {
            for (0..p.height) |i| {
                _ = try in.streamDelimiterEnding(p.out, '\n');
                if (in.seek == in.end) return false;
                in.toss(1);
                if (i + 1 < p.height) try p.out.writeByte('\n');
            }
            while (true) {
                try p.out.flush();
                const line = p.console.takeDelimiterInclusive('\n') catch |err| switch (err) {
                    error.EndOfStream => return true,
                    else => return err,
                };
                if (line[0] == 'q') return true;
                if (line[0] != '!') break;
                const command = try p.alloc.dupeSentinel(u8, line[1 .. line.len - 1], 0);
                defer p.alloc.free(command);
                _ = try @import("rc.zig").run(p.io, p.alloc, p.env, &.{ "-c", command }, p.out);
            }
        }
    }

    fn file(p: Pager, f: Io.File) !bool {
        var buf: [8192]u8 = undefined;
        var input = f.readerStreaming(p.io, &buf);
        return p.page(&input.interface);
    }
};

pub fn run(io: Io, alloc: std.mem.Allocator, env: *const std.process.Environ.Map, args: Args, out: *Io.Writer) !u8 {
    const path = if (@import("builtin").os.tag == .windows) "CONIN$" else "/dev/tty";
    const tty = Io.Dir.cwd().openFile(io, path, .{}) catch {
        std.debug.print("p: can't open {s}\n", .{path});
        return 1;
    };
    defer tty.close(io);
    var buf: [8192]u8 = undefined;
    var input = tty.readerStreaming(io, &buf);
    var pager = Pager{ .io = io, .alloc = alloc, .env = env, .console = &input.interface, .out = out };
    var files = false;
    for (args) |arg| {
        if (arg[0] == '-') {
            pager.height = @import("filesystem.zig").number(arg[1..], 10);
            if (pager.height == 0) pager.height = 22;
            continue;
        }
        files = true;
        const f = Io.Dir.cwd().openFile(io, arg, .{}) catch {
            std.debug.print("p: can't open {s}\n", .{arg});
            continue;
        };
        defer f.close(io);
        if (try pager.file(f)) return 0;
    }
    if (!files) _ = try pager.file(.stdin());
    return 0;
}

test "pager accepts shell escapes and quits before the next page" {
    var text = Io.Reader.fixed("a\nb\nc\nd\ne\n");
    var console = Io.Reader.fixed("!x=ok; whatis x\n\nq\n");
    var out = Io.Writer.Allocating.init(std.testing.allocator);
    defer out.deinit();
    const p = Pager{ .io = std.testing.io, .alloc = std.testing.allocator, .env = &std.process.Environ.Map.init(std.testing.allocator), .console = &console, .out = &out.writer, .height = 2 };
    try std.testing.expect(try p.page(&text));
    try std.testing.expectEqualStrings("a\nbx=ok\nc\nd", out.written());
}
