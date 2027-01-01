// Acme treats Ctrl and Alt changes during a mouse gesture as mouse
// events. Keep the physical mask separate so releasing a modifier never
// releases a real button, even if both supply the same bit.
pub fn Buttons(comptime Mouse: type) type {
    return struct {
        const Self = @This();
        last: Mouse = .{ .x = 0, .y = 0, .time = 0, .buttons = 0 },
        keys: u32 = 0,
        extra: u32 = 0,

        pub fn track(self: *Self, physical: Mouse) Mouse {
            self.last = physical;
            self.last.buttons &= 7; // wheel clicks are transient
            var m = physical;
            m.buttons |= self.extra;
            return m;
        }

        pub fn held(self: *const Self) bool {
            return self.last.buttons != 0 or self.extra != 0;
        }

        pub fn modifier(self: *Self, button: u32, down: bool) ?Mouse {
            // A modifier already held at button-down maps the primary
            // click. On the next key transition devdraw uses all held keys.
            if (down) self.keys |= button else self.keys &= ~button;
            if (!self.held()) return null;
            self.extra = self.keys;
            var m = self.last;
            m.buttons |= self.extra;
            return m;
        }
    };
}
