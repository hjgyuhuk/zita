const std = @import("std");
const c = @import("c.zig").c;
const Color = @import("config.zig").Color;

const ICON_SIZE: i32 = 32;
const ICON_BYTES: usize = @intCast(ICON_SIZE * ICON_SIZE * 4);

const SniHandle = opaque {};
const ActivateCb = *const fn (?*anyopaque) callconv(.c) void;

extern fn zita_sni_init(
    icon_argb_be: [*]const u8,
    icon_width: i32,
    icon_height: i32,
    tooltip_desc: [*:0]const u8,
    on_activate: ?ActivateCb,
    userdata: ?*anyopaque,
) ?*SniHandle;

extern fn zita_sni_get_fd(sni: *SniHandle) c_int;
extern fn zita_sni_process(sni: *SniHandle) void;
extern fn zita_sni_update(
    sni: *SniHandle,
    icon_argb_be: [*]const u8,
    icon_width: i32,
    icon_height: i32,
    tooltip_desc: [*:0]const u8,
) void;
extern fn zita_sni_fini(sni: *SniHandle) void;

pub const TrayState = enum {
    chinese,
    english,
    off,

    pub fn tooltip(self: TrayState) [*:0]const u8 {
        return switch (self) {
            .chinese => "中文 (中) · Shift 切英文 / Ctrl+Space 关闭",
            .english => "English (EN) · Shift 切中文 / Ctrl+Space 关闭",
            .off => "已关闭 (OFF) · Ctrl+Space 重新开启",
        };
    }
};

fn toPixmanColor(col: Color) c.pixman_color_t {
    const p = col.toPremul16();
    return .{ .red = p[0], .green = p[1], .blue = p[2], .alpha = p[3] };
}

fn drawTextGlyphs(
    dst: *c.pixman_image_t,
    run: *c.fcft_text_run,
    color: Color,
    start_x: i32,
    baseline_y: i32,
) void {
    var pcol = toPixmanColor(color);
    const solid = c.pixman_image_create_solid_fill(&pcol) orelse return;
    defer _ = c.pixman_image_unref(solid);

    var cur_x = start_x;
    for (0..run.count) |i| {
        const g = run.glyphs[i];
        if (g.*.pix != null and g.*.width > 0 and g.*.height > 0) {
            c.pixman_image_composite32(
                c.PIXMAN_OP_OVER,
                solid,
                g.*.pix,
                dst,
                0,
                0,
                0,
                0,
                cur_x + g.*.x,
                baseline_y - g.*.y,
                @intCast(g.*.width),
                @intCast(g.*.height),
            );
        }
        cur_x += g.*.advance.x;
    }
}

/// Renders a crisp 32x32 transparent-background outlined text icon using fcft + pixman
/// and converts pixels to big-endian ARGB32 as required by the StatusNotifierItem spec.
fn renderIconArgbBe(
    font_pattern: []const u8,
    label: []const u8,
    pt_size: u32,
    fg: Color,
    outline: Color,
    out_be: *[ICON_BYTES]u8,
) void {
    @memset(out_be, 0);

    var native_pixels: [ICON_SIZE * ICON_SIZE]u32 = @splat(0);
    const dst = c.pixman_image_create_bits(
        c.PIXMAN_a8r8g8b8,
        ICON_SIZE,
        ICON_SIZE,
        &native_pixels,
        ICON_SIZE * 4,
    ) orelse return;
    defer _ = c.pixman_image_unref(dst);

    var font_names: [2][*c]const u8 = undefined;

    // Take primary font family before ':' or ',' if configured
    var base_family: []const u8 = "sans-serif";
    if (font_pattern.len > 0) {
        var comma_it = std.mem.splitScalar(u8, font_pattern, ',');
        if (comma_it.next()) |first| {
            var colon_it = std.mem.splitScalar(u8, std.mem.trim(u8, first, " \t"), ':');
            if (colon_it.next()) |fam| {
                if (fam.len > 0) base_family = fam;
            }
        }
    }

    var pat_buf: [128]u8 = undefined;
    const pat = std.fmt.bufPrintSentinel(&pat_buf, "{s}:size={d}:weight=bold", .{ base_family, pt_size }, 0) catch "sans-serif:size=16:weight=bold";
    var fb_buf: [64]u8 = undefined;
    const fb = std.fmt.bufPrintSentinel(&fb_buf, "sans-serif:size={d}:weight=bold", .{pt_size}, 0) catch "sans-serif:size=16:weight=bold";
    font_names[0] = pat.ptr;
    font_names[1] = fb.ptr;

    const font = c.fcft_from_name(2, &font_names, "dpi=96") orelse {
        convertToBigEndian(&native_pixels, out_be);
        return;
    };
    defer c.fcft_destroy(font);

    var cps_buf: [8]u32 = undefined;
    var cp_len: usize = 0;
    if (std.unicode.Utf8View.init(label)) |view| {
        var it = view.iterator();
        while (it.nextCodepoint()) |cp| {
            if (cp_len < cps_buf.len) {
                cps_buf[cp_len] = cp;
                cp_len += 1;
            }
        }
    } else |_| {}

    if (cp_len > 0) {
        if (c.fcft_rasterize_text_run_utf32(font, cp_len, &cps_buf, c.FCFT_SUBPIXEL_NONE)) |run| {
            defer c.fcft_text_run_destroy(run);

            // Compute tight optical bounding box for exact visual centering
            var pen_x: i32 = 0;
            var min_x: i32 = std.math.maxInt(i32);
            var max_x: i32 = std.math.minInt(i32);
            var min_y: i32 = std.math.maxInt(i32);
            var max_y: i32 = std.math.minInt(i32);

            for (0..run.*.count) |i| {
                const g = run.*.glyphs[i];
                if (g.*.width > 0 and g.*.height > 0) {
                    const gx0 = pen_x + g.*.x;
                    const gy0 = -g.*.y;
                    min_x = @min(min_x, gx0);
                    max_x = @max(max_x, gx0 + g.*.width);
                    min_y = @min(min_y, gy0);
                    max_y = @max(max_y, gy0 + g.*.height);
                }
                pen_x += g.*.advance.x;
            }

            if (max_x > min_x and max_y > min_y) {
                const text_w = max_x - min_x;
                const text_h = max_y - min_y;
                const start_x = @divTrunc(ICON_SIZE - text_w, 2) - min_x;
                const baseline_y = @divTrunc(ICON_SIZE - text_h, 2) - min_y;

                // 1px 8-neighbor dark outline for crisp contrast on both dark and light bars
                const offsets = [_][2]i32{
                    .{ -1, -1 }, .{ 0, -1 }, .{ 1, -1 },
                    .{ -1, 0 },              .{ 1, 0 },
                    .{ -1, 1 },  .{ 0, 1 },  .{ 1, 1 },
                };
                for (offsets) |off| {
                    drawTextGlyphs(dst, run, outline, start_x + off[0], baseline_y + off[1]);
                }

                // Foreground crisp fill on top
                drawTextGlyphs(dst, run, fg, start_x, baseline_y);
            }
        }
    }

    convertToBigEndian(&native_pixels, out_be);
}

fn clamp01(v: f32) f32 {
    return @min(1.0, @max(0.0, v));
}

fn premulArgb(r: f32, g: f32, b: f32, a: f32) u32 {
    const aa: u32 = @intFromFloat(@round(clamp01(a) * 255.0));
    const rr: u32 = @intFromFloat(@round(clamp01(r) * clamp01(a) * 255.0));
    const gg: u32 = @intFromFloat(@round(clamp01(g) * clamp01(a) * 255.0));
    const bb: u32 = @intFromFloat(@round(clamp01(b) * clamp01(a) * 255.0));
    return (aa << 24) | (rr << 16) | (gg << 8) | bb;
}

/// Renders a crisp 32x32 anti-aliased "prohibited" (🚫) icon with transparent background,
/// bright stroke fill, and dark outer outline (zero emoji font dependency).
fn renderProhibitedIconArgbBe(fg: Color, outline: Color, out_be: *[ICON_BYTES]u8) void {
    var native_pixels: [ICON_SIZE * ICON_SIZE]u32 = @splat(0);

    const cx: f32 = 15.5;
    const cy: f32 = 15.5;
    const ring_r: f32 = 10.5;
    const half_stroke: f32 = 1.65;
    const outline_w: f32 = 1.35;
    const inv_sqrt2: f32 = 0.70710678;

    const fg_r: f32 = @as(f32, @floatFromInt(fg.r)) / 255.0;
    const fg_g: f32 = @as(f32, @floatFromInt(fg.g)) / 255.0;
    const fg_b: f32 = @as(f32, @floatFromInt(fg.b)) / 255.0;

    const out_r: f32 = @as(f32, @floatFromInt(outline.r)) / 255.0;
    const out_g: f32 = @as(f32, @floatFromInt(outline.g)) / 255.0;
    const out_b: f32 = @as(f32, @floatFromInt(outline.b)) / 255.0;
    const out_a_max: f32 = @as(f32, @floatFromInt(outline.a)) / 255.0;

    for (0..@as(usize, ICON_SIZE)) |yi| {
        const dy: f32 = @as(f32, @floatFromInt(yi)) - cy;
        for (0..@as(usize, ICON_SIZE)) |xi| {
            const dx: f32 = @as(f32, @floatFromInt(xi)) - cx;
            const r: f32 = @sqrt(dx * dx + dy * dy);

            const d_ring: f32 = @abs(r - ring_r) - half_stroke;
            const d_slash: f32 = @max(@abs(dx - dy) * inv_sqrt2 - half_stroke, r - ring_r);
            const d: f32 = @min(d_ring, d_slash);

            // Coverage of bright fill and dark outline
            const fill_cov = clamp01(0.5 - d);
            const total_cov = clamp01(0.5 + outline_w - d);

            if (total_cov <= 0.001) continue;

            // Composite bright fill over dark outline
            const out_a = total_cov * out_a_max;
            const res_a = fill_cov + out_a * (1.0 - fill_cov);
            if (res_a <= 0.001) continue;

            const res_r = (fg_r * fill_cov + out_r * out_a * (1.0 - fill_cov)) / res_a;
            const res_g = (fg_g * fill_cov + out_g * out_a * (1.0 - fill_cov)) / res_a;
            const res_b = (fg_b * fill_cov + out_b * out_a * (1.0 - fill_cov)) / res_a;

            native_pixels[yi * ICON_SIZE + xi] = premulArgb(res_r, res_g, res_b, res_a);
        }
    }

    convertToBigEndian(&native_pixels, out_be);
}

fn convertToBigEndian(src: *const [ICON_SIZE * ICON_SIZE]u32, dst: *[ICON_BYTES]u8) void {
    for (src, 0..) |px, i| {
        const off = i * 4;
        dst[off + 0] = @intCast((px >> 24) & 0xff); // A
        dst[off + 1] = @intCast((px >> 16) & 0xff); // R
        dst[off + 2] = @intCast((px >> 8) & 0xff); // G
        dst[off + 3] = @intCast(px & 0xff); // B
    }
}

pub const Tray = struct {
    allocator: std.mem.Allocator,
    handle: ?*SniHandle = null,
    current: TrayState = .chinese,

    icon_zh: [ICON_BYTES]u8 = undefined,
    icon_en: [ICON_BYTES]u8 = undefined,
    icon_off: [ICON_BYTES]u8 = undefined,

    pub fn init(
        allocator: std.mem.Allocator,
        font_pattern: []const u8,
        on_activate: ?ActivateCb,
        userdata: ?*anyopaque,
    ) !*Tray {
        const self = try allocator.create(Tray);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
        };

        // Pre-render all 3 transparent outlined text icons once at startup
        const outline_dark = Color{ .r = 0x00, .g = 0x00, .b = 0x00, .a = 0xf0 };
        renderIconArgbBe(
            font_pattern,
            "中",
            21,
            .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xff },
            outline_dark,
            &self.icon_zh,
        );
        renderIconArgbBe(
            font_pattern,
            "EN",
            16,
            .{ .r = 0xcd, .g = 0xd6, .b = 0xf4, .a = 0xff },
            outline_dark,
            &self.icon_en,
        );
        renderProhibitedIconArgbBe(
            .{ .r = 0xe2, .g = 0xe8, .b = 0xf0, .a = 0xff },
            outline_dark,
            &self.icon_off,
        );

        self.handle = zita_sni_init(
            &self.icon_zh,
            ICON_SIZE,
            ICON_SIZE,
            TrayState.chinese.tooltip(),
            on_activate,
            userdata,
        );
        if (self.handle == null) {
            std.log.warn("SNI tray disabled (failed to connect to user D-Bus)", .{});
        }
        return self;
    }

    pub fn deinit(self: *Tray) void {
        if (self.handle) |h| {
            zita_sni_fini(h);
            self.handle = null;
        }
        const alloc = self.allocator;
        alloc.destroy(self);
    }

    pub fn fd(self: *const Tray) c_int {
        const h = self.handle orelse return -1;
        return zita_sni_get_fd(h);
    }

    pub fn process(self: *Tray) void {
        const h = self.handle orelse return;
        zita_sni_process(h);
    }

    pub fn setState(self: *Tray, state: TrayState) void {
        if (self.current == state) return;
        self.current = state;
        const h = self.handle orelse return;
        const pixels: [*]const u8 = switch (state) {
            .chinese => &self.icon_zh,
            .english => &self.icon_en,
            .off => &self.icon_off,
        };
        zita_sni_update(h, pixels, ICON_SIZE, ICON_SIZE, state.tooltip());
    }
};
