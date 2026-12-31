const std = @import("std");
pub fn build(b: *std.Build) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    const exe = b.addExecutable(.{ .name = "9", .root_module = mod });
    b.installArtifact(exe);
    const suffix = mod.resolved_target.?.result.exeFileExt();
    for (std.meta.fieldNames(@import("src/command.zig").Command)) |name| {
        const file = b.addInstallFileWithDir(exe.getEmittedBin(), .bin, b.fmt("{s}{s}", .{ name, suffix }));
        b.getInstallStep().dependOn(&file.step);
    }
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    b.step("test", "Run tests").dependOn(&tests.step);
}
