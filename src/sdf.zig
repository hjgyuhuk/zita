const std = @import("std");
const Color = @import("config.zig").Color;

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

pub const PanelParams = struct {
    width: i32,
    height: i32,
    scale: f32,
    box: Rect,
    r_out: f32,
    sel_box: ?Rect = null,
    r_in: f32 = 0.0,
    bg: Color,
    border: Color,
    sel_bg: Color,
    shadow_offset_y: f32 = 2.5,
    shadow_spread: f32 = -2.5,
    shadow_alpha: f32 = 0.20,
    shadow_decay: f32 = 0.045,
};

/// Signed distance to a rounded rectangle centered at (cx, cy) with half-extents (hx, hy) and radius r.
/// Negative inside, 0 on boundary, positive outside.
pub fn sdRoundedBox(px: f32, py: f32, cx: f32, cy: f32, hx: f32, hy: f32, r: f32) f32 {
    const qx = @abs(px - cx) - (hx - r);
    const qy = @abs(py - cy) - (hy - r);
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    return @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0.0) - r;
}

inline fn clamp01(v: f32) f32 {
    return std.math.clamp(v, 0.0, 1.0);
}

inline fn toByte(v: f32) u32 {
    return @intFromFloat(@round(clamp01(v) * 255.0));
}

/// Packs straight-alpha float RGBA (0..1) into premultiplied WL_SHM_FORMAT_ARGB8888 (PIXMAN_a8r8g8b8).
pub inline fn packPremulArgb8888(r: f32, g: f32, b: f32, a: f32) u32 {
    const ca = clamp01(a);
    const ab = toByte(ca);
    const rb = toByte(r * ca);
    const gb = toByte(g * ca);
    const bb = toByte(b * ca);
    return (ab << 24) | (rb << 16) | (gb << 8) | bb;
}

/// Single-pass SDF renderer for the floating candidate/badge panel:
/// - Analytical soft drop shadow outside/beneath the panel
/// - Anti-aliased rounded outer box
/// - 1px inner highlight stroke along d in [-stroke_w, 0]
/// - Concentric rounded selection capsule (when sel_box is provided)
/// Writes premultiplied ARGB8888 directly into the wl_shm pixel buffer.
pub fn renderPanelSdf(pixels: []u32, params: PanelParams) void {
    const w: usize = @intCast(@max(0, params.width));
    const h: usize = @intCast(@max(0, params.height));
    if (w == 0 or h == 0 or pixels.len < w * h) return;

    const scale = @max(0.5, params.scale);
    const inv_scale = 1.0 / scale;

    const hx = params.box.w * 0.5;
    const hy = params.box.h * 0.5;
    const cx = params.box.x + hx;
    const cy = params.box.y + hy;
    const r_out = std.math.clamp(params.r_out, 0.0, @min(hx, hy));

    const shadow_cy = cy + params.shadow_offset_y * scale;
    const spread_px = params.shadow_spread * scale;
    const sh_hx = @max(1.0, hx + spread_px);
    const sh_hy = @max(1.0, hy + spread_px);
    const sh_r = std.math.clamp(r_out + spread_px, 0.0, @min(sh_hx, sh_hy));
    const stroke_w = @max(1.0, scale);

    // Pre-normalized colors (straight alpha, 0..1)
    const bg_r = @as(f32, @floatFromInt(params.bg.r)) / 255.0;
    const bg_g = @as(f32, @floatFromInt(params.bg.g)) / 255.0;
    const bg_b = @as(f32, @floatFromInt(params.bg.b)) / 255.0;
    const bg_a = @as(f32, @floatFromInt(params.bg.a)) / 255.0;

    const brd_r = @as(f32, @floatFromInt(params.border.r)) / 255.0;
    const brd_g = @as(f32, @floatFromInt(params.border.g)) / 255.0;
    const brd_b = @as(f32, @floatFromInt(params.border.b)) / 255.0;
    const brd_a = @as(f32, @floatFromInt(params.border.a)) / 255.0;

    const sel_r = @as(f32, @floatFromInt(params.sel_bg.r)) / 255.0;
    const sel_g = @as(f32, @floatFromInt(params.sel_bg.g)) / 255.0;
    const sel_b = @as(f32, @floatFromInt(params.sel_bg.b)) / 255.0;
    const sel_a = @as(f32, @floatFromInt(params.sel_bg.a)) / 255.0;

    const has_sel = params.sel_box != null;
    const scx: f32 = if (params.sel_box) |sb| sb.x + sb.w * 0.5 else 0.0;
    const scy: f32 = if (params.sel_box) |sb| sb.y + sb.h * 0.5 else 0.0;
    const shx: f32 = if (params.sel_box) |sb| sb.w * 0.5 else 0.0;
    const shy: f32 = if (params.sel_box) |sb| sb.h * 0.5 else 0.0;
    const r_in: f32 = if (params.sel_box != null) std.math.clamp(params.r_in, 0.0, @min(shx, shy)) else 0.0;

    for (0..h) |py| {
        const y = @as(f32, @floatFromInt(py)) + 0.5;
        const row_off = py * w;
        for (0..w) |px| {
            const x = @as(f32, @floatFromInt(px)) + 0.5;
            const d_out = sdRoundedBox(x, y, cx, cy, hx, hy, r_out);
            const outer_cov = clamp01(0.5 - d_out);

            if (outer_cov <= 0.0) {
                // Pure outside region: analytical soft drop shadow only.
                const d_s = sdRoundedBox(x, y, cx, shadow_cy, sh_hx, sh_hy, sh_r);
                const d_s_log = @max(0.0, d_s) * inv_scale;
                const a_shadow = params.shadow_alpha * @exp(-params.shadow_decay * d_s_log * d_s_log);
                pixels[row_off + px] = if (a_shadow > (0.5 / 255.0))
                    packPremulArgb8888(0.0, 0.0, 0.0, a_shadow)
                else
                    0;
                continue;
            }

            // Inside or on the anti-aliased edge of the outer panel.
            // Start with premultiplied panel background.
            var pr = bg_r * bg_a;
            var pg = bg_g * bg_a;
            var pb = bg_b * bg_a;
            var pa = bg_a;

            // Layer 1: Concentric selection capsule (SRC_OVER onto background).
            if (has_sel) {
                const d_sel = sdRoundedBox(x, y, scx, scy, shx, shy, r_in);
                const sel_cov = clamp01(0.5 - d_sel);
                if (sel_cov > 0.0) {
                    const sa = sel_a * sel_cov;
                    const inv_sa = 1.0 - sa;
                    pr = sel_r * sa + pr * inv_sa;
                    pg = sel_g * sa + pg * inv_sa;
                    pb = sel_b * sa + pb * inv_sa;
                    pa = sa + pa * inv_sa;
                }
            }

            // Layer 2: 1px inner highlight stroke along d_out in [-stroke_w, 0].
            if (brd_a > 0.0 and d_out > -(stroke_w + 0.5)) {
                const stroke_cov = clamp01(d_out + stroke_w + 0.5);
                if (stroke_cov > 0.0) {
                    const ba = brd_a * stroke_cov;
                    const inv_ba = 1.0 - ba;
                    pr = brd_r * ba + pr * inv_ba;
                    pg = brd_g * ba + pg * inv_ba;
                    pb = brd_b * ba + pb * inv_ba;
                    pa = ba + pa * inv_ba;
                }
            }

            // Apply outer anti-aliasing mask (premultiplied).
            pr *= outer_cov;
            pg *= outer_cov;
            pb *= outer_cov;
            pa *= outer_cov;

            // Layer 3: Composite over analytical drop shadow on edge pixels (or translucent fill).
            if (pa < 0.999) {
                const d_s = sdRoundedBox(x, y, cx, shadow_cy, sh_hx, sh_hy, sh_r);
                const d_s_log = @max(0.0, d_s) * inv_scale;
                const a_shadow = params.shadow_alpha * @exp(-params.shadow_decay * d_s_log * d_s_log);
                const inv_pa = 1.0 - pa;
                // Shadow RGB is (0, 0, 0), so only alpha accumulates.
                pa = pa + a_shadow * inv_pa;
            }

            const ab = toByte(pa);
            const rb = toByte(pr);
            const gb = toByte(pg);
            const bb = toByte(pb);
            pixels[row_off + px] = (ab << 24) | (rb << 16) | (gb << 8) | bb;
        }
    }
}

/// Derives a smaller fcft font fallback list by reducing each `:size=N` entry by `delta_pt`
/// (clamped to a minimum of 6pt), or appending `:size=9` when no explicit size is present.
pub fn deriveSmallFontPattern(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    delta_pt: f32,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var it = std.mem.splitScalar(u8, pattern, ',');
    var first = true;
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;

        if (!first) {
            try out.appendSlice(allocator, ", ");
        }
        first = false;

        if (std.mem.indexOf(u8, part, ":size=")) |idx| {
            const val_start = idx + ":size=".len;
            var val_end = val_start;
            while (val_end < part.len and part[val_end] != ':') : (val_end += 1) {}

            const num_str = part[val_start..val_end];
            if (std.fmt.parseFloat(f32, num_str)) |sz| {
                const small_sz = @max(6.0, sz - delta_pt);
                try out.appendSlice(allocator, part[0..val_start]);
                var buf: [32]u8 = undefined;
                const formatted = if (@floor(small_sz) == small_sz)
                    try std.fmt.bufPrint(&buf, "{d:.0}", .{small_sz})
                else
                    try std.fmt.bufPrint(&buf, "{d:.1}", .{small_sz});
                try out.appendSlice(allocator, formatted);
                try out.appendSlice(allocator, part[val_end..]);
                continue;
            } else |_| {}
        }

        try out.appendSlice(allocator, part);
        const fallback_sz = @max(6.0, 11.0 - delta_pt);
        var buf: [32]u8 = undefined;
        const formatted = try std.fmt.bufPrint(&buf, ":size={d:.0}", .{fallback_sz});
        try out.appendSlice(allocator, formatted);
    }

    if (out.items.len == 0) {
        try out.appendSlice(allocator, "sans-serif:size=9");
    }
    return out.toOwnedSlice(allocator);
}

test "sdRoundedBox signs and symmetry" {
    // Box [10, 110] x [10, 50], center (60, 30), half (50, 20), r=12
    const d_center = sdRoundedBox(60, 30, 60, 30, 50, 20, 12);
    try std.testing.expect(d_center < -15.0);

    const d_top_edge = sdRoundedBox(60, 10, 60, 30, 50, 20, 12);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), d_top_edge, 0.001);

    const d_outside = sdRoundedBox(60, 5, 60, 30, 50, 20, 12);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), d_outside, 0.001);
}

test "renderPanelSdf premultiplied alpha invariant, capsule, stroke, and shadow" {
    const w: i32 = 120;
    const h: i32 = 60;
    var pixels: [w * h]u32 = @splat(0);

    renderPanelSdf(&pixels, .{
        .width = w,
        .height = h,
        .scale = 1.0,
        .box = .{ .x = 10, .y = 5, .w = 100, .h = 36 },
        .r_out = 12,
        .sel_box = .{ .x = 14, .y = 9, .w = 40, .h = 28 },
        .r_in = 8,
        .bg = .{ .r = 0x28, .g = 0x28, .b = 0x2b, .a = 0xf5 },
        .border = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0x1a },
        .sel_bg = .{ .r = 0x4a, .g = 0x7d, .b = 0xff, .a = 0xff },
    });

    // Premultiplied alpha invariant: R, G, B <= A for every pixel.
    for (pixels) |px| {
        const a = (px >> 24) & 0xff;
        const r = (px >> 16) & 0xff;
        const g = (px >> 8) & 0xff;
        const b = px & 0xff;
        try std.testing.expect(r <= a);
        try std.testing.expect(g <= a);
        try std.testing.expect(b <= a);
    }

    // Center of blue selection capsule (x=34, y=23) should be solid #4a7dff.
    const sel_px = pixels[23 * w + 34];
    try std.testing.expectEqual(@as(u32, 0xff4a7dff), sel_px);

    // Interior of dark background (x=80, y=23) should have darker RGB than inner highlight edge.
    const bg_px = pixels[23 * w + 80];
    const edge_px = pixels[5 * w + 60]; // top inner highlight edge (y=5.5, d=-0.5)
    try std.testing.expect(((edge_px >> 16) & 0xff) > ((bg_px >> 16) & 0xff));

    // Shadow directly below bottom edge (x=60, y=44) must be pure black with non-zero alpha,
    // and stronger than at equal distance above top edge (x=60, y=1).
    const sh_below = pixels[44 * w + 60];
    const sh_above = pixels[1 * w + 60];
    try std.testing.expectEqual(@as(u32, 0), sh_below & 0x00ffffff);
    try std.testing.expect(((sh_below >> 24) & 0xff) > ((sh_above >> 24) & 0xff));
}

test "deriveSmallFontPattern shrinks sizes and preserves fallback list" {
    const alloc = std.testing.allocator;

    const p1 = try deriveSmallFontPattern(alloc, "sans-serif:size=11", 2.0);
    defer alloc.free(p1);
    try std.testing.expectEqualStrings("sans-serif:size=9", p1);

    const p2 = try deriveSmallFontPattern(alloc, "Noto Sans CJK SC:size=12:weight=regular, sans-serif", 2.0);
    defer alloc.free(p2);
    try std.testing.expectEqualStrings("Noto Sans CJK SC:size=10:weight=regular, sans-serif:size=9", p2);

    const p3 = try deriveSmallFontPattern(alloc, "monospace:size=7", 2.0);
    defer alloc.free(p3);
    try std.testing.expectEqualStrings("monospace:size=6", p3);
}
