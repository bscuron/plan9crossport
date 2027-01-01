const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const library = b.addModule("plan9", .{
        .root_source_file = b.path("src/plan9.zig"),
        .target = target,
        .optimize = optimize,
    });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (target.result.os.tag == .windows) {
        mod.linkSystemLibrary("user32", .{});
        mod.linkSystemLibrary("gdi32", .{});
        mod.linkSystemLibrary("advapi32", .{});
        library.linkSystemLibrary("advapi32", .{});
        mod.linkSystemLibrary("ws2_32", .{});
        library.linkSystemLibrary("ws2_32", .{});
        mod.linkSystemLibrary("dnsapi", .{});
        library.linkSystemLibrary("dnsapi", .{});
        library.linkSystemLibrary("iphlpapi", .{});
        mod.linkSystemLibrary("iphlpapi", .{});
    }
    const exe = b.addExecutable(.{ .name = "9", .root_module = mod });
    const installed = b.addInstallArtifact(exe, .{});
    b.getInstallStep().dependOn(&installed.step);
    if (target.result.os.tag == .windows) {
        const desktop = b.createModule(.{
            .root_source_file = b.path("src/win32_smoke.zig"),
            .target = target,
            .optimize = optimize,
        });
        desktop.linkSystemLibrary("user32", .{});
        desktop.linkSystemLibrary("gdi32", .{});
        const smoke = b.addTest(.{ .root_module = desktop });
        const windows_tests = b.step("windows-tests", "Install Windows binaries and the desktop test without running them");
        windows_tests.dependOn(b.getInstallStep());
        inline for (.{ .{ "rio-test", "src/rio_smoke.zig" }, .{ "rio-term", "src/rio_term_smoke.zig" } }) |spec| {
            const controller = b.createModule(.{
                .root_source_file = b.path(spec[1]),
                .target = target,
                .optimize = optimize,
            });
            controller.linkSystemLibrary("user32", .{});
            controller.linkSystemLibrary("gdi32", .{});
            const test_exe = b.addExecutable(.{ .name = spec[0], .root_module = controller });
            windows_tests.dependOn(&b.addInstallFile(test_exe.getEmittedBin(), spec[0] ++ ".exe").step);
        }
        windows_tests.dependOn(&b.addInstallFile(smoke.getEmittedBin(), "window-test.exe").step);
    }
    if (target.result.os.tag == .macos) {
        b.installDirectory(.{ .source_dir = b.path("mac"), .install_dir = .prefix, .install_subdir = "mac" });
        for ([_][]const u8{ "mac/9term.app/Contents/MacOS/9term", "mac/Plumb.app/Contents/MacOS/plumb" }) |dest| {
            b.getInstallStep().dependOn(&b.addInstallFileWithDir(exe.getEmittedBin(), .prefix, dest).step);
        }
    }
    b.installDirectory(.{ .source_dir = b.path("src/face"), .install_dir = .prefix, .install_subdir = "face" });
    b.installDirectory(.{ .source_dir = b.path("mail"), .install_dir = .prefix, .install_subdir = "mail" });
    b.getInstallStep().dependOn(&b.addInstallFileWithDir(b.path("src/upas/classify.re"), .prefix, "mail/lib/classify.re").step);
    b.installDirectory(.{ .source_dir = b.path("tmac"), .install_dir = .prefix, .install_subdir = "tmac" });
    b.installDirectory(.{ .source_dir = b.path("src/font"), .install_dir = .prefix, .install_subdir = "font" });
    b.installDirectory(.{ .source_dir = b.path("ndb"), .install_dir = .prefix, .install_subdir = "ndb" });
    b.installDirectory(.{ .source_dir = b.path("src/troff"), .install_dir = .prefix, .install_subdir = "troff" });
    b.installDirectory(.{ .source_dir = b.path("lp"), .install_dir = .prefix, .install_subdir = "lp", .exclude_extensions = &.{"lpdaemonl"} });
    b.installDirectory(.{ .source_dir = b.path("postscript"), .install_dir = .prefix, .install_subdir = "postscript" });
    b.installDirectory(.{ .source_dir = b.path("src/sky"), .install_dir = .prefix, .install_subdir = "sky" });
    b.installFile("src/amspell", "lib/amspell");
    b.installFile("src/brspell", "lib/brspell");
    b.installFile("src/troff/hyphen.tex", "lib/hyphen.tex");
    b.installDirectory(.{ .source_dir = b.path("src/data"), .install_dir = .prefix, .install_subdir = "lib" });
    b.installDirectory(.{ .source_dir = b.path("man"), .install_dir = .prefix, .install_subdir = "man", .exclude_extensions = &.{ "mkfile", "mkindex", "secindex" } });
    b.installDirectory(.{ .source_dir = b.path("plumb"), .install_dir = .prefix, .install_subdir = "plumb" });
    b.installDirectory(.{ .source_dir = b.path("news"), .install_dir = .prefix, .install_subdir = "news" });
    b.installFile("proto/allproto", "proto/allproto");
    for ([_][]const u8{ "unix", "dist" }) |name| b.installDirectory(.{ .source_dir = b.path(name), .install_dir = .prefix, .install_subdir = name });
    const copies = b.option(bool, "copies", "Install separate copies (true) or only the manifest (false). Default uses hard links");
    const suffix = mod.resolved_target.?.result.exeFileExt();
    const commands = @import("src/command.zig");
    const base = std.meta.fieldNames(commands.Command);
    const names = b.allocator.alloc([]const u8, base.len + commands.aliases.len) catch @panic("OOM");
    for (base, 0..) |name, i| names[i] = name;
    @memcpy(names[base.len..], &commands.aliases);
    if (copies == null) {
        const installer = b.addExecutable(.{
            .name = "install_commands",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/install_commands.zig"),
                .target = b.graph.host,
            }),
        });
        const link = b.addRunArtifact(installer);
        link.has_side_effects = true;
        link.step.dependOn(&installed.step);
        link.addDirectoryArg2(.{ .relative = .{ .base = .install_bin } }, .{});
        link.addArg(b.fmt("9{s}", .{suffix}));
        for (names) |name| link.addArg(b.fmt("{s}{s}", .{ name, suffix }));
        b.getInstallStep().dependOn(&link.step);
    } else if (!copies.?) {
        const contents = std.mem.join(b.allocator, "\n", names) catch @panic("OOM");
        const manifest = b.addWriteFiles().add("commands", b.fmt("{s}\n", .{contents}));
        b.getInstallStep().dependOn(&b.addInstallFileWithDir(manifest, .prefix, "commands").step);
    } else for (names) |name| {
        const file = b.addInstallFileWithDir(exe.getEmittedBin(), .bin, b.fmt("{s}{s}", .{ name, suffix }));
        b.getInstallStep().dependOn(&file.step);
    }
    const run_tests = b.step("test", "Run tests");
    const check = b.step("check", "Compile commands and tests without running them");
    check.dependOn(&exe.step);
    for ([_]*std.Build.Module{ mod, library }) |root| {
        const tests = b.addTest(.{ .root_module = root });
        check.dependOn(&tests.step);
        run_tests.dependOn(&b.addRunArtifact(tests).step);
    }
}
