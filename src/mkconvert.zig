const std = @import("std");
const mk2make = "s/\\$([a-zA-Z0-9_][a-zA-Z0-9_]+)/$(\\1)/g\ns/^</include /\n/^include / s/mk/Make/g";
const make2mk = "s/\\$\\(([^)]+)\\)/$\\1/g\ns/^(.*)\\+=/\\1=$\\1 /g\ns/^include /</g\n/^</ s/Make/mk/g";

// Use the bundled editor for the two build-file filters.
pub fn run(io: std.Io, alloc: std.mem.Allocator, args: []const [:0]const u8, out: *std.Io.Writer, to_make: bool) !u8 {
    const argv = try alloc.alloc([:0]const u8, args.len + 1);
    defer alloc.free(argv);
    argv[0] = if (to_make) mk2make else make2mk;
    @memcpy(argv[1..], args);
    return @import("sed.zig").run(io, alloc, argv, out);
}
