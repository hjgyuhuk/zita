const std = @import("std");
const c = @import("c.zig").c;
const Config = @import("config.zig").Config;
const state_mod = @import("state.zig");
const InputState = state_mod.InputState;
const Modifiers = state_mod.Modifiers;
const RimeEngine = @import("rime.zig").RimeEngine;
const Popup = @import("popup.zig").Popup;
const tray_mod = @import("tray.zig");
const Tray = tray_mod.Tray;
const TrayState = tray_mod.TrayState;

const TEXT_INPUT_PURPOSE_PASSWORD: u32 = 8;
const TEXT_INPUT_PURPOSE_PIN: u32 = 9;
const HINT_HIDE_MS: i64 = 800;

fn setTimerMs(fd: c_int, initial_ms: i64, interval_ms: i64) void {
    var spec: c.struct_itimerspec = std.mem.zeroes(c.struct_itimerspec);
    if (initial_ms > 0) {
        spec.it_value.tv_sec = @divTrunc(initial_ms, 1000);
        spec.it_value.tv_nsec = @rem(initial_ms, 1000) * 1_000_000;
    }
    if (interval_ms > 0) {
        spec.it_interval.tv_sec = @divTrunc(interval_ms, 1000);
        spec.it_interval.tv_nsec = @rem(interval_ms, 1000) * 1_000_000;
    }
    _ = c.timerfd_settime(fd, 0, &spec, null);
}

fn drainTimerFd(fd: c_int) void {
    var expirations: u64 = 0;
    _ = c.read(fd, &expirations, @sizeOf(u64));
}

pub const WaylandApp = struct {
    allocator: std.mem.Allocator,
    config: *const Config,
    rime: *RimeEngine,
    state: InputState,
    popup: Popup,
    tray: ?*Tray = null,

    display: *c.wl_display,
    registry: *c.wl_registry,
    compositor: ?*c.wl_compositor = null,
    shm: ?*c.wl_shm = null,
    seat: ?*c.wl_seat = null,
    im_manager: ?*c.zwp_input_method_manager_v2 = null,
    vk_manager: ?*c.zwp_virtual_keyboard_manager_v1 = null,
    viewporter: ?*c.wp_viewporter = null,
    frac_scale_mgr: ?*c.wp_fractional_scale_manager_v1 = null,

    im: ?*c.zwp_input_method_v2 = null,
    grab: ?*c.zwp_input_method_keyboard_grab_v2 = null,
    vk: ?*c.zwp_virtual_keyboard_v1 = null,

    xkb_ctx: *c.xkb_context,
    xkb_keymap: ?*c.xkb_keymap = null,
    xkb_state: ?*c.xkb_state = null,

    // Double-buffered zwp_input_method_v2 state applied on `done`
    pending_active: bool = false,
    pending_password: bool = false,
    pending_content_type_seen: bool = false,
    serial: u32 = 0,
    has_active_preedit: bool = false,

    // Repeat state
    repeat_fd: c_int = -1,
    hint_fd: c_int = -1,
    repeat_rate: i32 = 25,
    repeat_delay_ms: i32 = 400,
    repeat_keycode: ?u32 = null,
    repeat_last_time: u32 = 0,

    // Track evdev keycodes consumed on press so matching release is not forwarded
    consumed_keys: [16]u32 = @splat(0),
    consumed_count: usize = 0,

    debug: bool = false,
    running: bool = true,

    pub fn init(allocator: std.mem.Allocator, config: *const Config, rime: *RimeEngine, debug: bool) !*WaylandApp {
        const display = c.wl_display_connect(null) orelse return error.WaylandConnectFailed;
        errdefer c.wl_display_disconnect(display);

        const xkb_ctx = c.xkb_context_new(c.XKB_CONTEXT_NO_FLAGS) orelse return error.XkbContextFailed;
        errdefer c.xkb_context_unref(xkb_ctx);

        const repeat_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_NONBLOCK | c.TFD_CLOEXEC);
        if (repeat_fd < 0) return error.TimerFdFailed;
        errdefer _ = c.close(repeat_fd);

        const hint_fd = c.timerfd_create(c.CLOCK_MONOTONIC, c.TFD_NONBLOCK | c.TFD_CLOEXEC);
        if (hint_fd < 0) return error.TimerFdFailed;
        errdefer _ = c.close(hint_fd);

        const registry = c.wl_display_get_registry(display) orelse return error.RegistryFailed;
        errdefer c.wl_registry_destroy(registry);

        const self = try allocator.create(WaylandApp);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .config = config,
            .rime = rime,
            .state = .{
                .toggle_shift_enabled = config.toggle_shift,
                .toggle_ctrl_space_enabled = config.toggle_ctrl_space,
            },
            .popup = Popup.init(allocator, config),
            .display = display,
            .registry = registry,
            .xkb_ctx = xkb_ctx,
            .repeat_fd = repeat_fd,
            .hint_fd = hint_fd,
            .debug = debug,
        };
        errdefer self.destroyBoundObjects();

        _ = c.wl_registry_add_listener(registry, &registry_listener, self);
        _ = c.wl_display_roundtrip(display);

        try self.bindImeObjects();
        _ = c.wl_display_roundtrip(display);

        return self;
    }

    fn destroyBoundObjects(self: *WaylandApp) void {
        self.popup.deinit();

        if (self.grab) |g| {
            c.zwp_input_method_keyboard_grab_v2_release(g);
            self.grab = null;
        }
        if (self.im) |im| {
            c.zwp_input_method_v2_destroy(im);
            self.im = null;
        }
        if (self.vk) |vk| {
            c.zwp_virtual_keyboard_v1_destroy(vk);
            self.vk = null;
        }
        if (self.frac_scale_mgr) |fm| {
            c.wp_fractional_scale_manager_v1_destroy(fm);
            self.frac_scale_mgr = null;
        }
        if (self.viewporter) |vp| {
            c.wp_viewporter_destroy(vp);
            self.viewporter = null;
        }
        if (self.vk_manager) |m| {
            c.zwp_virtual_keyboard_manager_v1_destroy(m);
            self.vk_manager = null;
        }
        if (self.im_manager) |m| {
            c.zwp_input_method_manager_v2_destroy(m);
            self.im_manager = null;
        }
        if (self.seat) |s| {
            c.wl_seat_destroy(s);
            self.seat = null;
        }
        if (self.shm) |s| {
            c.wl_shm_destroy(s);
            self.shm = null;
        }
        if (self.compositor) |comp| {
            c.wl_compositor_destroy(comp);
            self.compositor = null;
        }
        if (self.xkb_state) |st| {
            c.xkb_state_unref(st);
            self.xkb_state = null;
        }
        if (self.xkb_keymap) |km| {
            c.xkb_keymap_unref(km);
            self.xkb_keymap = null;
        }
    }

    pub fn deinit(self: *WaylandApp) void {
        if (self.state.active and self.has_active_preedit) {
            if (self.im) |im| {
                // Omit set_preedit_string before commit to reset preedit cleanly per protocol.
                c.zwp_input_method_v2_commit(im, self.serial);
                _ = c.wl_display_flush(self.display);
            }
        }

        self.destroyBoundObjects();
        c.wl_registry_destroy(self.registry);
        c.xkb_context_unref(self.xkb_ctx);

        if (self.repeat_fd >= 0) _ = c.close(self.repeat_fd);
        if (self.hint_fd >= 0) _ = c.close(self.hint_fd);
        c.wl_display_disconnect(self.display);

        const alloc = self.allocator;
        alloc.destroy(self);
    }

    fn bindImeObjects(self: *WaylandApp) !void {
        const seat = self.seat orelse return error.MissingWlSeat;
        const im_mgr = self.im_manager orelse return error.MissingInputMethodManagerV2;
        const vk_mgr = self.vk_manager orelse return error.MissingVirtualKeyboardManagerV1;
        if (self.compositor == null or self.shm == null) return error.MissingCompositorOrShm;

        const im = c.zwp_input_method_manager_v2_get_input_method(im_mgr, seat) orelse
            return error.GetInputMethodFailed;
        self.im = im;
        _ = c.zwp_input_method_v2_add_listener(im, &im_listener, self);

        const grab = c.zwp_input_method_v2_grab_keyboard(im) orelse
            return error.GrabKeyboardFailed;
        self.grab = grab;
        _ = c.zwp_input_method_keyboard_grab_v2_add_listener(grab, &grab_listener, self);

        const vk = c.zwp_virtual_keyboard_manager_v1_create_virtual_keyboard(vk_mgr, seat) orelse
            return error.CreateVirtualKeyboardFailed;
        self.vk = vk;
    }

    pub fn setTray(self: *WaylandApp, tray: *Tray) void {
        self.tray = tray;
        self.syncTray();
    }

    pub fn syncTray(self: *WaylandApp) void {
        const t = self.tray orelse return;
        const ts: TrayState = if (!self.state.ime_enabled)
            .off
        else switch (self.state.mode) {
            .chinese => .chinese,
            .english => .english,
        };
        t.setState(ts);
    }

    /// Invoked on left-click of the SNI tray icon: toggles Chinese/English (or re-enables IME if OFF).
    pub fn toggleFromTray(self: *WaylandApp) void {
        if (!self.state.ime_enabled) {
            self.state.ime_enabled = true;
            self.state.mode = .chinese;
        } else {
            const next = self.state.mode.flipped();
            if (self.state.has_preedit and next == .english) {
                const raw = self.rime.commitRawInput() catch null;
                defer if (raw) |r| self.allocator.free(r);
                self.commitIm(raw, null, 0);
                self.state.has_preedit = false;
                self.popup.hide();
            }
            self.state.mode = next;
        }
        self.syncTray();
        _ = c.wl_display_flush(self.display);
    }

    pub fn displayFd(self: *WaylandApp) c_int {
        return c.wl_display_get_fd(self.display);
    }

    pub fn handleRepeatTimer(self: *WaylandApp) void {
        drainTimerFd(self.repeat_fd);
        if (self.repeat_keycode) |kc| {
            self.repeat_last_time +%= 1;
            self.handleKey(kc, self.repeat_last_time, true, true);
            _ = c.wl_display_flush(self.display);
        }
    }

    pub fn handleHintTimer(self: *WaylandApp) void {
        drainTimerFd(self.hint_fd);
        if (!self.has_active_preedit) {
            if (!self.state.ime_enabled) {
                self.popup.releaseBuffers();
                _ = c.malloc_trim(0);
            } else {
                self.popup.hide();
            }
            _ = c.wl_display_flush(self.display);
        }
    }

    fn stopRepeat(self: *WaylandApp) void {
        self.repeat_keycode = null;
        setTimerMs(self.repeat_fd, 0, 0);
    }

    fn startRepeat(self: *WaylandApp, keycode: u32, time: u32) void {
        if (self.repeat_rate <= 0 or self.repeat_delay_ms <= 0) return;
        const km = self.xkb_keymap orelse return;
        if (c.xkb_keymap_key_repeats(km, keycode + 8) == 0) return;

        self.repeat_keycode = keycode;
        self.repeat_last_time = time;
        const interval_ms: i64 = @max(1, @divTrunc(1000, self.repeat_rate));
        setTimerMs(self.repeat_fd, self.repeat_delay_ms, interval_ms);
    }

    fn markConsumed(self: *WaylandApp, keycode: u32) void {
        for (self.consumed_keys[0..self.consumed_count]) |k| {
            if (k == keycode) return;
        }
        if (self.consumed_count < self.consumed_keys.len) {
            self.consumed_keys[self.consumed_count] = keycode;
            self.consumed_count += 1;
        }
    }

    fn takeConsumed(self: *WaylandApp, keycode: u32) bool {
        for (self.consumed_keys[0..self.consumed_count], 0..) |k, i| {
            if (k == keycode) {
                self.consumed_count -= 1;
                self.consumed_keys[i] = self.consumed_keys[self.consumed_count];
                return true;
            }
        }
        return false;
    }

    fn currentModifiers(self: *WaylandApp) Modifiers {
        const st = self.xkb_state orelse return .{};
        return .{
            .shift = c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_SHIFT, c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .ctrl = c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_CTRL, c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .alt = c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_ALT, c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .super = c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_LOGO, c.XKB_STATE_MODS_EFFECTIVE) > 0,
            .caps_lock = c.xkb_state_mod_name_is_active(st, c.XKB_MOD_NAME_CAPS, c.XKB_STATE_MODS_EFFECTIVE) > 0,
        };
    }

    fn keysymForEvdev(self: *WaylandApp, evdev_key: u32) u32 {
        const st = self.xkb_state orelse return 0;
        return c.xkb_state_key_get_one_sym(st, evdev_key + 8);
    }

    fn forwardKey(self: *WaylandApp, time: u32, evdev_key: u32, pressed: bool) void {
        if (pressed) {
            // If a previously consumed key starts forwarding on repeat, ensure its release is forwarded too
            // and stop Zita's repeat timer so the client's own wl_keyboard repeat takes over cleanly.
            _ = self.takeConsumed(evdev_key);
            if (self.repeat_keycode) |rk| {
                if (rk == evdev_key) self.stopRepeat();
            }
        }
        if (self.debug) {
            std.log.info("[debug] forwardKey key={d} pressed={}", .{ evdev_key, pressed });
        }
        if (self.vk) |vk| {
            const kstate: u32 = if (pressed) c.WL_KEYBOARD_KEY_STATE_PRESSED else c.WL_KEYBOARD_KEY_STATE_RELEASED;
            c.zwp_virtual_keyboard_v1_key(vk, time, evdev_key, kstate);
        }
    }

    fn commitIm(self: *WaylandApp, commit_text: ?[]const u8, preedit: ?[]const u8, cursor_pos: i32) void {
        const im = self.im orelse return;
        var changed = false;

        if (commit_text) |txt| {
            if (txt.len > 0) {
                const z = self.allocator.dupeSentinel(u8, txt, 0) catch return;
                defer self.allocator.free(z);
                c.zwp_input_method_v2_commit_string(im, z.ptr);
                self.has_active_preedit = false;
                changed = true;
            }
        }

        if (preedit) |pre| {
            if (pre.len > 0) {
                const z = self.allocator.dupeSentinel(u8, pre, 0) catch return;
                defer self.allocator.free(z);
                const cur: i32 = @min(cursor_pos, @as(i32, @intCast(pre.len)));
                c.zwp_input_method_v2_set_preedit_string(im, z.ptr, cur, cur);
                self.has_active_preedit = true;
                changed = true;
            } else if (self.has_active_preedit) {
                // Omitting set_preedit_string before commit resets preedit to NULL per protocol.
                self.has_active_preedit = false;
                changed = true;
            }
        } else if (self.has_active_preedit) {
            self.has_active_preedit = false;
            changed = true;
        }

        if (changed) {
            if (self.debug) {
                std.log.info("[debug] commitIm serial={d} commit={s} preedit={s}", .{
                    self.serial,
                    commit_text orelse "",
                    preedit orelse "",
                });
            }
            c.zwp_input_method_v2_commit(im, self.serial);
        }
    }

    fn handleKey(self: *WaylandApp, evdev_key: u32, time: u32, pressed: bool, is_repeat: bool) void {
        if (!pressed and self.takeConsumed(evdev_key)) {
            return;
        }

        const sym = self.keysymForEvdev(evdev_key);
        if (sym == 0) {
            self.forwardKey(time, evdev_key, pressed);
            return;
        }

        const decision = self.state.decide(.{
            .keysym = sym,
            .pressed = pressed,
            .is_repeat = is_repeat,
            .mods = self.currentModifiers(),
        });

        switch (decision) {
            .pass_through => {
                self.forwardKey(time, evdev_key, pressed);
            },
            .consume_only => {},
            .toggle_mode => |t| {
                // Forward release of Shift if Shift was the trigger so client modifier state stays clean.
                if (state_mod.Keysym.isShift(sym)) {
                    self.forwardKey(time, evdev_key, pressed);
                }
                if (t.commit_raw_preedit) {
                    const raw = self.rime.commitRawInput() catch null;
                    defer if (raw) |r| self.allocator.free(r);
                    self.commitIm(raw, null, 0);
                } else {
                    self.rime.clearComposition();
                    self.commitIm(null, null, 0);
                }
                self.syncTray();
                if (self.compositor != null and self.shm != null and self.im != null) {
                    self.popup.renderBadge(
                        self.compositor.?,
                        self.shm.?,
                        self.im.?,
                        self.viewporter,
                        self.frac_scale_mgr,
                        t.badge,
                    ) catch {};
                    setTimerMs(self.hint_fd, HINT_HIDE_MS, 0);
                }
            },
            .send_to_rime => |r| {
                var res = self.rime.processKey(r.keysym, r.rime_mask) catch {
                    self.forwardKey(time, evdev_key, pressed);
                    return;
                };
                defer res.deinit(self.allocator);

                if (self.debug) {
                    std.log.info("[debug] rime key=0x{x} consumed={} commit={s} preedit={s}", .{
                        r.keysym,
                        res.consumed,
                        res.commit_text orelse "",
                        res.preedit orelse "",
                    });
                }
                if (!res.consumed) {
                    self.forwardKey(time, evdev_key, pressed);
                    return;
                }

                if (pressed and !is_repeat) {
                    self.markConsumed(evdev_key);
                    self.startRepeat(evdev_key, time);
                }

                // Cancel any transient mode badge timer once user is actively typing.
                setTimerMs(self.hint_fd, 0, 0);

                self.commitIm(res.commit_text, res.preedit, res.cursor_pos);
                self.state.has_preedit = res.hasActiveComposition();

                if (res.hasActiveComposition()) {
                    if (self.compositor != null and self.shm != null and self.im != null) {
                        self.popup.renderCandidates(
                            self.compositor.?,
                            self.shm.?,
                            self.im.?,
                            self.viewporter,
                            self.frac_scale_mgr,
                            res.preedit orelse "",
                            res.candidates,
                            res.highlighted_index,
                            res.page_no,
                            res.is_last_page,
                            self.state.mode.badge(),
                        ) catch {};
                    }
                } else {
                    self.popup.hide();
                }
            },
        }
    }
};

// ---------------- Wayland C Callbacks ----------------

fn onRegistryGlobal(
    data: ?*anyopaque,
    registry: ?*c.wl_registry,
    name: u32,
    iface_c: [*c]const u8,
    version: u32,
) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    const iface = std.mem.span(iface_c);

    if (std.mem.eql(u8, iface, "wl_compositor") and self.compositor == null) {
        self.compositor = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_compositor_interface, @min(version, 4)));
    } else if (std.mem.eql(u8, iface, "wl_shm") and self.shm == null) {
        self.shm = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_shm_interface, 1));
    } else if (std.mem.eql(u8, iface, "wl_seat") and self.seat == null) {
        self.seat = @ptrCast(c.wl_registry_bind(registry, name, &c.wl_seat_interface, @min(version, 5)));
    } else if (std.mem.eql(u8, iface, "zwp_input_method_manager_v2") and self.im_manager == null) {
        self.im_manager = @ptrCast(c.wl_registry_bind(registry, name, &c.zwp_input_method_manager_v2_interface, 1));
    } else if (std.mem.eql(u8, iface, "zwp_virtual_keyboard_manager_v1") and self.vk_manager == null) {
        self.vk_manager = @ptrCast(c.wl_registry_bind(registry, name, &c.zwp_virtual_keyboard_manager_v1_interface, 1));
    } else if (std.mem.eql(u8, iface, "wp_viewporter") and self.viewporter == null) {
        self.viewporter = @ptrCast(c.wl_registry_bind(registry, name, &c.wp_viewporter_interface, 1));
    } else if (std.mem.eql(u8, iface, "wp_fractional_scale_manager_v1") and self.frac_scale_mgr == null) {
        self.frac_scale_mgr = @ptrCast(c.wl_registry_bind(registry, name, &c.wp_fractional_scale_manager_v1_interface, 1));
    }
}

fn onRegistryGlobalRemove(_: ?*anyopaque, _: ?*c.wl_registry, _: u32) callconv(.c) void {}

const registry_listener = c.wl_registry_listener{
    .global = onRegistryGlobal,
    .global_remove = onRegistryGlobalRemove,
};

fn onImActivate(data: ?*anyopaque, _: ?*c.zwp_input_method_v2) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    self.pending_active = true;
}

fn onImDeactivate(data: ?*anyopaque, _: ?*c.zwp_input_method_v2) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    self.pending_active = false;
    self.pending_password = false;
    self.pending_content_type_seen = false;
}

fn onImSurrounding(_: ?*anyopaque, _: ?*c.zwp_input_method_v2, _: [*c]const u8, _: u32, _: u32) callconv(.c) void {}

fn onImTextChangeCause(_: ?*anyopaque, _: ?*c.zwp_input_method_v2, _: u32) callconv(.c) void {}

fn onImContentType(data: ?*anyopaque, _: ?*c.zwp_input_method_v2, _: u32, purpose: u32) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    self.pending_password = (purpose == TEXT_INPUT_PURPOSE_PASSWORD or purpose == TEXT_INPUT_PURPOSE_PIN);
    self.pending_content_type_seen = true;
}

fn onImDone(data: ?*anyopaque, _: ?*c.zwp_input_method_v2) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    self.serial +%= 1;

    const was_active = self.state.active;
    if (!was_active and self.pending_active and !self.pending_content_type_seen) {
        self.pending_password = false;
    }
    self.pending_content_type_seen = false;

    self.state.setActive(self.pending_active, self.pending_password);

    if (!self.pending_active or self.pending_password) {
        self.stopRepeat();
        self.consumed_count = 0;
        if (was_active or self.has_active_preedit) {
            self.rime.clearComposition();
            self.has_active_preedit = false;
            if (!self.state.ime_enabled) {
                self.popup.releaseBuffers();
            } else {
                self.popup.hide();
            }
        }
    }
}

fn onImUnavailable(data: ?*anyopaque, _: ?*c.zwp_input_method_v2) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    std.log.err("zwp_input_method_v2 unavailable (another input method is active on this seat)", .{});
    self.running = false;
}

const im_listener = c.zwp_input_method_v2_listener{
    .activate = onImActivate,
    .deactivate = onImDeactivate,
    .surrounding_text = onImSurrounding,
    .text_change_cause = onImTextChangeCause,
    .content_type = onImContentType,
    .done = onImDone,
    .unavailable = onImUnavailable,
};

fn onGrabKeymap(
    data: ?*anyopaque,
    _: ?*c.zwp_input_method_keyboard_grab_v2,
    format: u32,
    fd: i32,
    size: u32,
) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    defer _ = c.close(fd);

    if (self.vk) |vk| {
        c.zwp_virtual_keyboard_v1_keymap(vk, format, fd, size);
    }

    if (format != c.WL_KEYBOARD_KEYMAP_FORMAT_XKB_V1 or size == 0) return;

    const mapped = c.mmap(null, size, c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (mapped == c.MAP_FAILED) return;
    defer _ = c.munmap(mapped, size);

    const bytes: [*]const u8 = @ptrCast(mapped);
    const buf_len: usize = if (bytes[size - 1] == 0) size - 1 else size;
    const km = c.xkb_keymap_new_from_buffer(
        self.xkb_ctx,
        @ptrCast(mapped),
        buf_len,
        c.XKB_KEYMAP_FORMAT_TEXT_V1,
        c.XKB_KEYMAP_COMPILE_NO_FLAGS,
    ) orelse return;

    const st = c.xkb_state_new(km) orelse {
        c.xkb_keymap_unref(km);
        return;
    };

    if (self.xkb_state) |old| c.xkb_state_unref(old);
    if (self.xkb_keymap) |old| c.xkb_keymap_unref(old);
    self.xkb_keymap = km;
    self.xkb_state = st;
}

fn onGrabKey(
    data: ?*anyopaque,
    _: ?*c.zwp_input_method_keyboard_grab_v2,
    _: u32,
    time: u32,
    key: u32,
    kstate: u32,
) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    const pressed = (kstate == c.WL_KEYBOARD_KEY_STATE_PRESSED);

    if (!pressed) {
        if (self.repeat_keycode) |rk| {
            if (rk == key) self.stopRepeat();
        }
    } else {
        self.stopRepeat();
    }

    self.handleKey(key, time, pressed, false);
}

fn onGrabModifiers(
    data: ?*anyopaque,
    _: ?*c.zwp_input_method_keyboard_grab_v2,
    _: u32,
    depressed: u32,
    latched: u32,
    locked: u32,
    group: u32,
) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    if (self.xkb_state) |st| {
        _ = c.xkb_state_update_mask(st, depressed, latched, locked, 0, 0, group);
    }
    if (self.vk) |vk| {
        c.zwp_virtual_keyboard_v1_modifiers(vk, depressed, latched, locked, group);
    }
}

fn onGrabRepeatInfo(
    data: ?*anyopaque,
    _: ?*c.zwp_input_method_keyboard_grab_v2,
    rate: i32,
    delay: i32,
) callconv(.c) void {
    const self: *WaylandApp = @ptrCast(@alignCast(data.?));
    self.repeat_rate = rate;
    self.repeat_delay_ms = delay;
}

const grab_listener = c.zwp_input_method_keyboard_grab_v2_listener{
    .keymap = onGrabKeymap,
    .key = onGrabKey,
    .modifiers = onGrabModifiers,
    .repeat_info = onGrabRepeatInfo,
};
