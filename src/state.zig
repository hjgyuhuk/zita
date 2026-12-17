const std = @import("std");

pub const InputMode = enum {
    chinese,
    english,

    pub fn flipped(self: InputMode) InputMode {
        return switch (self) {
            .chinese => .english,
            .english => .chinese,
        };
    }

    pub fn badge(self: InputMode) []const u8 {
        return switch (self) {
            .chinese => "中",
            .english => "EN",
        };
    }
};

/// XKB keysym constants used by the input state machine.
pub const Keysym = struct {
    pub const shift_l: u32 = 0xffe1;
    pub const shift_r: u32 = 0xffe2;
    pub const control_l: u32 = 0xffe3;
    pub const control_r: u32 = 0xffe4;
    pub const caps_lock: u32 = 0xffe5;
    pub const alt_l: u32 = 0xffe9;
    pub const alt_r: u32 = 0xffea;
    pub const super_l: u32 = 0xffeb;
    pub const super_r: u32 = 0xffec;
    pub const space: u32 = 0x0020;

    pub fn isShift(sym: u32) bool {
        return sym == shift_l or sym == shift_r;
    }

    pub fn isModifier(sym: u32) bool {
        return sym == shift_l or sym == shift_r or
            sym == control_l or sym == control_r or
            sym == alt_l or sym == alt_r or
            sym == super_l or sym == super_r or
            sym == caps_lock;
    }
};

/// Rime modifier bitmask values (compatible with X11/IBus/Fcitx5 masks).
pub const RimeMask = struct {
    pub const shift: u32 = 1 << 0;
    pub const lock: u32 = 1 << 1;
    pub const control: u32 = 1 << 2;
    pub const alt: u32 = 1 << 3;
    pub const super: u32 = 1 << 26;
    pub const release: u32 = 1 << 30;
};

pub const Modifiers = struct {
    shift: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    super: bool = false,
    caps_lock: bool = false,

    pub fn hasNonShift(self: Modifiers) bool {
        return self.ctrl or self.alt or self.super;
    }

    pub fn toRimeMask(self: Modifiers, is_release: bool) u32 {
        var mask: u32 = 0;
        if (self.shift) mask |= RimeMask.shift;
        if (self.caps_lock) mask |= RimeMask.lock;
        if (self.ctrl) mask |= RimeMask.control;
        if (self.alt) mask |= RimeMask.alt;
        if (self.super) mask |= RimeMask.super;
        if (is_release) mask |= RimeMask.release;
        return mask;
    }
};

pub const KeyEvent = struct {
    keysym: u32,
    pressed: bool,
    is_repeat: bool = false,
    mods: Modifiers = .{},
};

pub const Decision = union(enum) {
    pass_through,
    consume_only,
    toggle_mode: struct {
        badge: []const u8,
        commit_raw_preedit: bool,
    },
    send_to_rime: struct {
        keysym: u32,
        rime_mask: u32,
    },
};

pub const InputState = struct {
    /// Master IME switch controlled by Ctrl+Space. When false, Shift does NOT toggle mode.
    ime_enabled: bool = true,
    mode: InputMode = .chinese,
    active: bool = false,
    is_password: bool = false,
    has_preedit: bool = false,
    toggle_shift_enabled: bool = true,
    toggle_ctrl_space_enabled: bool = true,

    /// True while a lone Shift key is held down with no other key pressed yet.
    shift_tap_candidate: bool = false,
    /// True if Ctrl+Space pressed event was consumed and its release should also be swallowed.
    swallow_next_space_release: bool = false,

    pub fn currentBadge(self: *const InputState) []const u8 {
        if (!self.ime_enabled) return "OFF";
        return self.mode.badge();
    }

    pub fn setActive(self: *InputState, active: bool, is_password: bool) void {
        self.active = active;
        self.is_password = is_password;
        if (!active or is_password) {
            self.shift_tap_candidate = false;
            self.swallow_next_space_release = false;
            self.has_preedit = false;
        }
    }

    pub fn decide(self: *InputState, ev: KeyEvent) Decision {
        // Inactive or password fields always pass straight through without touching Rime.
        if (!self.active or self.is_password) {
            self.shift_tap_candidate = false;
            return .pass_through;
        }

        // Swallow matching release after Ctrl+Space press was consumed.
        if (!ev.pressed and ev.keysym == Keysym.space and self.swallow_next_space_release) {
            self.swallow_next_space_release = false;
            return .consume_only;
        }

        // 1. Ctrl+Space master IME toggle (no Alt/Super).
        // When toggled off, IME is suspended and lone Shift will NOT switch modes until Ctrl+Space is pressed again.
        if (self.toggle_ctrl_space_enabled and ev.pressed and !ev.is_repeat and
            ev.keysym == Keysym.space and ev.mods.ctrl and !ev.mods.shift and !ev.mods.alt and !ev.mods.super)
        {
            self.shift_tap_candidate = false;
            self.swallow_next_space_release = true;
            if (self.ime_enabled) {
                self.ime_enabled = false;
                const commit_raw = self.has_preedit;
                if (commit_raw) self.has_preedit = false;
                return .{ .toggle_mode = .{
                    .badge = "OFF",
                    .commit_raw_preedit = commit_raw,
                } };
            } else {
                self.ime_enabled = true;
                self.mode = .chinese;
                return .{ .toggle_mode = .{
                    .badge = self.mode.badge(),
                    .commit_raw_preedit = false,
                } };
            }
        }

        // When master IME is disabled via Ctrl+Space, pass everything through (including lone Shift).
        if (!self.ime_enabled) {
            self.shift_tap_candidate = false;
            return .pass_through;
        }

        // 2. Single-tap Shift tracking (only active when ime_enabled == true).
        if (Keysym.isShift(ev.keysym)) {
            if (ev.pressed) {
                if (!ev.is_repeat and self.toggle_shift_enabled and !ev.mods.hasNonShift()) {
                    self.shift_tap_candidate = true;
                } else {
                    self.shift_tap_candidate = false;
                }
                return .pass_through;
            } else {
                const was_tap = self.shift_tap_candidate;
                self.shift_tap_candidate = false;
                if (was_tap and self.toggle_shift_enabled) {
                    const next = self.mode.flipped();
                    const commit_raw = self.has_preedit and next == .english;
                    self.mode = next;
                    if (commit_raw) self.has_preedit = false;
                    return .{ .toggle_mode = .{
                        .badge = next.badge(),
                        .commit_raw_preedit = commit_raw,
                    } };
                }
                return .pass_through;
            }
        }

        // Any other key press cancels a pending lone Shift tap.
        if (ev.pressed) {
            self.shift_tap_candidate = false;
        }

        // Bare non-Shift modifiers always pass through.
        if (Keysym.isModifier(ev.keysym)) {
            return .pass_through;
        }

        // English passthrough mode: forward everything untouched.
        if (self.mode == .english) {
            return .pass_through;
        }

        // Chinese mode: only process key presses in Rime; key releases pass through
        // (unless we had active preedit and consumed the press, handled by caller).
        if (!ev.pressed) {
            return .pass_through;
        }

        // Shortcuts with Ctrl/Alt/Super (when not composing) should go directly to the app.
        if (ev.mods.hasNonShift() and !self.has_preedit) {
            return .pass_through;
        }

        return .{ .send_to_rime = .{
            .keysym = ev.keysym,
            .rime_mask = ev.mods.toRimeMask(false),
        } };
    }
};

test "lone Shift tap toggles Chinese and English" {
    var st = InputState{};
    st.setActive(true, false);

    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = Keysym.shift_l,
        .pressed = true,
    }));

    const d = st.decide(.{
        .keysym = Keysym.shift_l,
        .pressed = false,
    });
    try std.testing.expect(d == .toggle_mode);
    try std.testing.expectEqualStrings("EN", d.toggle_mode.badge);
    try std.testing.expect(!d.toggle_mode.commit_raw_preedit);
    try std.testing.expectEqual(InputMode.english, st.mode);
}

test "Shift+A does NOT trigger mode toggle" {
    var st = InputState{};
    st.setActive(true, false);

    _ = st.decide(.{ .keysym = Keysym.shift_l, .pressed = true });
    _ = st.decide(.{ .keysym = 'A', .pressed = true, .mods = .{ .shift = true } });
    _ = st.decide(.{ .keysym = 'A', .pressed = false, .mods = .{ .shift = true } });
    const d = st.decide(.{ .keysym = Keysym.shift_l, .pressed = false });

    try std.testing.expectEqual(Decision.pass_through, d);
    try std.testing.expectEqual(InputMode.chinese, st.mode);
}

test "Shift tap while composing commits raw preedit and switches to English" {
    var st = InputState{};
    st.setActive(true, false);
    st.has_preedit = true;

    _ = st.decide(.{ .keysym = Keysym.shift_r, .pressed = true });
    const d = st.decide(.{ .keysym = Keysym.shift_r, .pressed = false });

    try std.testing.expect(d == .toggle_mode);
    try std.testing.expectEqualStrings("EN", d.toggle_mode.badge);
    try std.testing.expect(d.toggle_mode.commit_raw_preedit);
    try std.testing.expect(!st.has_preedit);
}

test "Ctrl+Space suspends IME and blocks Shift until Ctrl+Space is pressed again" {
    var st = InputState{};
    st.setActive(true, false);

    // 1. Ctrl+Space turns IME off
    const d1 = st.decide(.{
        .keysym = Keysym.space,
        .pressed = true,
        .mods = .{ .ctrl = true },
    });
    try std.testing.expect(d1 == .toggle_mode);
    try std.testing.expectEqualStrings("OFF", d1.toggle_mode.badge);
    try std.testing.expect(!st.ime_enabled);

    const d2 = st.decide(.{
        .keysym = Keysym.space,
        .pressed = false,
        .mods = .{ .ctrl = true },
    });
    try std.testing.expectEqual(Decision.consume_only, d2);

    // 2. Lone Shift must NOT toggle while IME is off
    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = Keysym.shift_l,
        .pressed = true,
    }));
    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = Keysym.shift_l,
        .pressed = false,
    }));
    try std.testing.expect(!st.ime_enabled);

    // Letters pass through while IME is off
    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = 'a',
        .pressed = true,
    }));

    // 3. Second Ctrl+Space re-enables IME in Chinese mode
    const d3 = st.decide(.{
        .keysym = Keysym.space,
        .pressed = true,
        .mods = .{ .ctrl = true },
    });
    try std.testing.expect(d3 == .toggle_mode);
    try std.testing.expectEqualStrings("中", d3.toggle_mode.badge);
    try std.testing.expect(st.ime_enabled);
    try std.testing.expectEqual(InputMode.chinese, st.mode);
    _ = st.decide(.{ .keysym = Keysym.space, .pressed = false, .mods = .{ .ctrl = true } });

    // 4. Now lone Shift works again
    _ = st.decide(.{ .keysym = Keysym.shift_l, .pressed = true });
    const d4 = st.decide(.{ .keysym = Keysym.shift_l, .pressed = false });
    try std.testing.expect(d4 == .toggle_mode);
    try std.testing.expectEqualStrings("EN", d4.toggle_mode.badge);
}

test "password field forces pass_through even on Ctrl+Space and letters" {
    var st = InputState{};
    st.setActive(true, true);

    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = 'a',
        .pressed = true,
    }));
    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = Keysym.space,
        .pressed = true,
        .mods = .{ .ctrl = true },
    }));
}

test "Ctrl+Shift+Space does NOT toggle IME" {
    var st = InputState{};
    st.setActive(true, false);

    try std.testing.expectEqual(Decision.pass_through, st.decide(.{
        .keysym = Keysym.space,
        .pressed = true,
        .mods = .{ .ctrl = true, .shift = true },
    }));
    try std.testing.expect(st.ime_enabled);
    try std.testing.expectEqual(InputMode.chinese, st.mode);
}
