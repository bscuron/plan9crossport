// Native macOS GUI by default for graphical commands. XQuartz remains an
// explicit option for workflows using a local X11 server.
const std = @import("std");
const Cocoa = @import("cocoa.zig");
const X = @import("xwindow.zig");
const Io = std.Io;
const Image = @import("memdraw.zig").Image;
pub const Window = union(enum) {
    cocoa: Cocoa,
    x11: X,
    pub const Event = Cocoa.Event;
    pub const Mouse = Cocoa.Mouse;
    pub fn open(w: *Window, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16) !void {
        return w.create(io, a, env, title, width, height, false);
    }
    pub fn openResizable(w: *Window, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16) !void {
        return w.create(io, a, env, title, width, height, true);
    }
    pub fn openCocoaFrame(w: *Window, env: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16, origin: @import("draw.zig").Point) !@import("imageview.zig").Size {
        w.* = .{ .cocoa = undefined };
        try w.cocoa.createAt(title, width, height, true, origin);
        w.cocoa.mapButtons(env.get("mousebuttonmap") orelse "");
        return .{ .w = w.cocoa.width, .h = w.cocoa.height };
    }
    pub fn openDevdraw(w: *Window, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16, placement: X.Placement) !void {
        if (!std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "x11")) return w.openResizable(io, a, env, title, width, height);
        w.* = .{ .x11 = undefined };
        try w.x11.openDevdraw(io, a, env, title, width, height, placement);
    }
    pub fn requestResize(w: *Window, width: u16, height: u16) !void {
        switch (w.*) {
            inline else => |*win| try win.requestResize(width, height),
        }
    }
    pub fn takeResize(w: *Window) ?X.Size {
        return switch (w.*) {
            .x11 => |*win| win.takeResize(),
            .cocoa => |*win| win.takeResize(),
        };
    }
    fn create(w: *Window, io: Io, a: std.mem.Allocator, env: *const std.process.Environ.Map, title: []const u8, width: u16, height: u16, resizable: bool) !void {
        if (std.mem.eql(u8, env.get("PLAN9_DISPLAY") orelse "", "x11")) {
            w.* = .{ .x11 = undefined };
            try w.x11.open(io, a, env, title, width, height);
        } else {
            w.* = .{ .cocoa = undefined };
            try w.cocoa.create(title, width, height, resizable);
            w.cocoa.mapButtons(env.get("mousebuttonmap") orelse "");
        }
    }
    pub fn close(w: *Window) void {
        switch (w.*) {
            inline else => |*window| window.close(),
        }
    }
    pub fn foreground(w: *Window) !void {
        switch (w.*) {
            inline else => |*window| try window.foreground(),
        }
    }
    pub fn label(w: *Window, text: []const u8) !void {
        switch (w.*) {
            inline else => |*window| try window.label(text),
        }
    }
    pub fn warp(w: *Window, p: @import("draw.zig").Point) void {
        switch (w.*) {
            inline else => |*window| window.warp(p),
        }
    }
    pub fn warpPointer(w: *Window, p: @import("draw.zig").Point) !void {
        switch (w.*) {
            inline else => |*window| try window.warpPointer(p),
        }
    }
    pub fn setCursor(w: *Window, shape: ?@import("cursor.zig").Cursor2) !void {
        switch (w.*) {
            inline else => |*window| try window.setCursor(shape),
        }
    }
    pub fn enableDevdrawKeys(w: *Window) !void {
        switch (w.*) {
            .cocoa => try w.enableEditorKeys(),
            .x11 => |*window| try window.enableDevdrawKeys(),
        }
    }
    pub fn enableEditorKeys(w: *Window) !void {
        switch (w.*) {
            .cocoa => |*window| window.editor_keys = true,
            .x11 => |*window| try window.enableEditorKeys(),
        }
    }
    pub fn present(w: *Window, im: Image) !void {
        switch (w.*) {
            inline else => |*window| try window.present(im),
        }
    }
    pub fn waitEvent(w: *Window, ms: i32) !bool {
        return switch (w.*) {
            inline else => |*window| try window.waitEvent(ms),
        };
    }
    pub fn ready(w: *Window, buffered: bool) !bool {
        return switch (w.*) {
            inline else => |*window| try window.ready(buffered),
        };
    }
    pub fn lostFocus(w: *Window) bool {
        return w.* == .x11 and w.x11.lostFocus();
    }
    pub fn event(w: *Window) !Event {
        return switch (w.*) {
            .cocoa => |*window| try window.event(),
            .x11 => |*window| switch (try window.event()) {
                .mouse => |m| .{ .mouse = .{ .x = m.x, .y = m.y, .time = m.time, .buttons = m.buttons, .primary = m.primary, .shift = m.shift } },
                .key => |k| .{ .key = k },
                .ignored => .ignored,
                .expose => .expose,
                .close => .close,
            },
        };
    }
};
