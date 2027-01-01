// Direct the three output files to the test's temporary working directory.
const std = @import("std");
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buf: [1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    const status = try @import("hosts").run(init.io, init.gpa, init.environ_map.get("PLAN9"), args[1..], &stdout.interface, ".");
    try stdout.interface.flush();
    return status;
}
