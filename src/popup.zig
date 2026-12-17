const std = @import("std");
const c = @import("c.zig").c;
const Config = @import("config.zig").Config;
const Color = @import("config.zig").Color;
const Layout = @import("config.zig").Layout;
const Candidate = @import("rime.zig").Candidate;
const DoubleBuffer = @import("shm.zig").DoubleBuffer;
const sdf = @import("sdf.zig");

const DEFAULT_SCALE_120: u32 = 120; // 1.0x until compositor reports preferred_scale

// Shadow canvas margins in logical pixels.
// Top margin doubles as the visual gap below the cursor under zwp_input_popup_surface_v2.
const SHADOW_MARGIN_TOP: i32 = 5;
const SHADOW_MARGIN_SIDE: i32 = 10;
const SHADOW_MARGIN_BOTTOM: i32 = 13;

// Concentric corner geometry in logical pixels (R_in = R_out - padding).
const OUTER_RADIUS_LOGICAL: f32 = 12.0;
const SEL_PAD_X_LOGICAL: i32 = 9;
const SEL_PAD_Y_LOGICAL: i32 = 4;
const IDX_GAP_LOGICAL: i32 = 4;
const COMMENT_GAP_LOGICAL: i32 = 3;
const DIVIDER_PAD_LOGICAL: i32 = 8;
const PAGER_GAP_LOGICAL: i32 = 3;
const PAGER_RIGHT_PAD_LOGICAL: i32 = 6;
const SMALL_FONT_DELTA_PT: f32 = 2.0;

// Fixed typography accents for luminance hierarchy.
const SELECTED_IDX_COLOR: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xbf }; // 75% white
const DIVIDER_COLOR: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0x26 }; // 15% white
const PAGER_DISABLED_ALPHA: u8 = 0x70;

fn toPixmanColor(col: Color) c.pixman_color_t {
    const p = col.toPremul16();
    return .{ .red = p[0], .green = p[1], .blue = p[2], .alpha = p[3] };
}

fn scalePx(logical: i32, scale_120: u32) i32 {
    if (logical <= 0) return 0;
    const num: i64 = @as(i64, logical) * @as(i64, scale_120) + 60;
    const out: i32 = @intCast(@divTrunc(num, 120));
    return @max(1, out);
}

fn unscaleCeil(phys: i32, scale_120: u32) i32 {
    const num: i64 = @as(i64, phys) * 120 + @as(i64, scale_120) - 1;
    const out: i32 = @intCast(@divTrunc(num, @as(i64, scale_120)));
    return @max(1, out);
}

const TextRun = struct {
    run: ?*c.fcft_text_run = null,
    width: i32 = 0,

    fn deinit(self: *TextRun) void {
        if (self.run) |r| {
            c.fcft_text_run_destroy(r);
            self.run = null;
        }
        self.width = 0;
    }
};

const CandidateRuns = struct {
    idx: TextRun = .{},
    text: TextRun = .{},
    comment: TextRun = .{},
    box_w: i32 = 0,

    fn deinit(self: *CandidateRuns) void {
        self.idx.deinit();
        self.text.deinit();
        self.comment.deinit();
        self.box_w = 0;
    }
};

fn rasterizeUtf8(allocator: std.mem.Allocator, font: *c.fcft_font, utf8: []const u8) !TextRun {
    if (utf8.len == 0) return .{};

    var cps: std.ArrayList(u32) = .empty;
    defer cps.deinit(allocator);

    var view = std.unicode.Utf8View.init(utf8) catch return .{};
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        try cps.append(allocator, cp);
    }
    if (cps.items.len == 0) return .{};

    const run = c.fcft_rasterize_text_run_utf32(
        font,
        cps.items.len,
        cps.items.ptr,
        c.FCFT_SUBPIXEL_DEFAULT,
    ) orelse return .{};

    var total_w: i32 = 0;
    for (0..run.*.count) |i| {
        const g = run.*.glyphs[i];
        total_w += g.*.advance.x;
    }
    return .{ .run = run, .width = total_w };
}

fn drawTextRun(
    dst: *c.pixman_image_t,
    run: *const TextRun,
    color: Color,
    start_x: i32,
    baseline_y: i32,
) void {
    const r = run.run orelse return;
    var pcol = toPixmanColor(color);
    const solid = c.pixman_image_create_solid_fill(&pcol) orelse return;
    defer _ = c.pixman_image_unref(solid);

    var pen_x: i32 = start_x;
    for (0..r.*.count) |i| {
        const g = r.*.glyphs[i];
        if (g.*.pix != null and g.*.width > 0 and g.*.height > 0) {
            const dx: i32 = pen_x + g.*.x;
            const dy: i32 = baseline_y - g.*.y;
            if (g.*.is_color_glyph) {
                c.pixman_image_composite32(
                    c.PIXMAN_OP_OVER,
                    g.*.pix,
                    null,
                    dst,
                    0,
                    0,
                    0,
                    0,
                    dx,
                    dy,
                    @intCast(g.*.width),
                    @intCast(g.*.height),
                );
            } else {
                c.pixman_image_composite32(
                    c.PIXMAN_OP_OVER,
                    solid,
                    g.*.pix,
                    dst,
                    0,
                    0,
                    0,
                    0,
                    dx,
                    dy,
                    @intCast(g.*.width),
                    @intCast(g.*.height),
                );
            }
        }
        pen_x += g.*.advance.x;
    }
}

fn fillRectOver(dst: *c.pixman_image_t, col: Color, x: i32, y: i32, w: i32, h: i32) void {
    if (w <= 0 or h <= 0) return;
    var pcol = toPixmanColor(col);
    var rect = c.pixman_rectangle16_t{
        .x = @intCast(x),
        .y = @intCast(y),
        .width = @intCast(w),
        .height = @intCast(h),
    };
    _ = c.pixman_image_fill_rectangles(c.PIXMAN_OP_OVER, dst, &pcol, 1, &rect);
}

fn loadFcftFont(allocator: std.mem.Allocator, pattern: []const u8, scale_120: u32) !*c.fcft_font {
    var names_owned: std.ArrayList([:0]u8) = .empty;
    defer {
        for (names_owned.items) |n| allocator.free(n);
        names_owned.deinit(allocator);
    }
    var names_ptrs: std.ArrayList([*c]const u8) = .empty;
    defer names_ptrs.deinit(allocator);

    var it = std.mem.splitScalar(u8, pattern, ',');
    while (it.next()) |raw_part| {
        const part = std.mem.trim(u8, raw_part, " \t");
        if (part.len == 0) continue;
        const z = try allocator.dupeSentinel(u8, part, 0);
        try names_owned.append(allocator, z);
        try names_ptrs.append(allocator, z.ptr);
    }
    if (names_ptrs.items.len == 0) {
        const fallback = try allocator.dupeSentinel(u8, "sans-serif:size=11", 0);
        try names_owned.append(allocator, fallback);
        try names_ptrs.append(allocator, fallback.ptr);
    }

    const dpi: f64 = 96.0 * (@as(f64, @floatFromInt(scale_120)) / 120.0);
    var attr_buf: [64]u8 = undefined;
    const attr = try std.fmt.bufPrintSentinel(&attr_buf, "dpi={d:.2}", .{dpi}, 0);

    return c.fcft_from_name(names_ptrs.items.len, names_ptrs.items.ptr, attr.ptr) orelse
        return error.FcftFontLoadFailed;
}

fn onPreferredScale(
    data: ?*anyopaque,
    _: ?*c.wp_fractional_scale_v1,
    scale: u32,
) callconv(.c) void {
    const self: *Popup = @ptrCast(@alignCast(data.?));
    if (scale > 0) {
        self.scale_120 = scale;
    }
}

const fractional_scale_listener = c.wp_fractional_scale_v1_listener{
    .preferred_scale = onPreferredScale,
};

fn onTextInputRectangle(
    _: ?*anyopaque,
    _: ?*c.zwp_input_popup_surface_v2,
    _: i32,
    _: i32,
    _: i32,
    _: i32,
) callconv(.c) void {}

const popup_surface_listener = c.zwp_input_popup_surface_v2_listener{
    .text_input_rectangle = onTextInputRectangle,
};

pub const Popup = struct {
    allocator: std.mem.Allocator,
    config: *const Config,

    surface: ?*c.wl_surface = null,
    popup_surface: ?*c.zwp_input_popup_surface_v2 = null,
    viewport: ?*c.wp_viewport = null,
    frac_scale: ?*c.wp_fractional_scale_v1 = null,

    scale_120: u32 = DEFAULT_SCALE_120,
    font_scale_120: u32 = 0,
    font: ?*c.fcft_font = null,
    small_font: ?*c.fcft_font = null,

    buffers: DoubleBuffer = .{},
    visible: bool = false,

    pub fn init(allocator: std.mem.Allocator, config: *const Config) Popup {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    pub fn deinit(self: *Popup) void {
        self.destroySurface();
        if (self.small_font) |sf| {
            c.fcft_destroy(sf);
            self.small_font = null;
        }
        if (self.font) |f| {
            c.fcft_destroy(f);
            self.font = null;
        }
        self.buffers.deinit();
    }

    pub fn destroySurface(self: *Popup) void {
        if (self.frac_scale) |fs| {
            c.wp_fractional_scale_v1_destroy(fs);
            self.frac_scale = null;
        }
        if (self.viewport) |vp| {
            c.wp_viewport_destroy(vp);
            self.viewport = null;
        }
        if (self.popup_surface) |ps| {
            c.zwp_input_popup_surface_v2_destroy(ps);
            self.popup_surface = null;
        }
        if (self.surface) |s| {
            c.wl_surface_destroy(s);
            self.surface = null;
        }
        self.visible = false;
    }

    pub fn hide(self: *Popup) void {
        if (!self.visible) return;
        self.destroySurface();
    }

    /// Releases SHM backing buffers while IME is suspended (re-allocated lazily on next show).
    pub fn releaseBuffers(self: *Popup) void {
        self.destroySurface();
        self.buffers.deinit();
    }

    fn ensureSurface(
        self: *Popup,
        compositor: *c.wl_compositor,
        im: *c.zwp_input_method_v2,
        viewporter: ?*c.wp_viewporter,
        frac_mgr: ?*c.wp_fractional_scale_manager_v1,
    ) !void {
        if (self.surface != null) return;

        const surf = c.wl_compositor_create_surface(compositor) orelse return error.CreateSurfaceFailed;
        const ps = c.zwp_input_method_v2_get_input_popup_surface(im, surf) orelse {
            c.wl_surface_destroy(surf);
            return error.CreatePopupSurfaceFailed;
        };
        _ = c.zwp_input_popup_surface_v2_add_listener(ps, &popup_surface_listener, self);

        self.surface = surf;
        self.popup_surface = ps;

        if (viewporter) |vp_mgr| {
            self.viewport = c.wp_viewporter_get_viewport(vp_mgr, surf);
        }
        // Only enable fractional scaling when wp_viewport is available to set logical size.
        if (self.viewport != null) {
            if (frac_mgr) |fm| {
                const fs = c.wp_fractional_scale_manager_v1_get_fractional_scale(fm, surf);
                if (fs != null) {
                    _ = c.wp_fractional_scale_v1_add_listener(fs, &fractional_scale_listener, self);
                    self.frac_scale = fs;
                }
            }
        }
    }

    const FontPair = struct {
        main: *c.fcft_font,
        small: *c.fcft_font,
    };

    fn ensureFonts(self: *Popup) !FontPair {
        if (self.font != null and self.font_scale_120 == self.scale_120) {
            return .{
                .main = self.font.?,
                .small = self.small_font orelse self.font.?,
            };
        }

        if (self.small_font) |old_sf| {
            c.fcft_destroy(old_sf);
            self.small_font = null;
        }
        if (self.font) |old| {
            c.fcft_destroy(old);
            self.font = null;
        }

        const main_font = try loadFcftFont(self.allocator, self.config.font, self.scale_120);
        self.font = main_font;
        self.font_scale_120 = self.scale_120;

        if (sdf.deriveSmallFontPattern(self.allocator, self.config.font, SMALL_FONT_DELTA_PT)) |small_pat| {
            defer self.allocator.free(small_pat);
            self.small_font = loadFcftFont(self.allocator, small_pat, self.scale_120) catch null;
        } else |_| {}

        return .{
            .main = main_font,
            .small = self.small_font orelse main_font,
        };
    }

    pub fn renderBadge(
        self: *Popup,
        compositor: *c.wl_compositor,
        shm: *c.wl_shm,
        im: *c.zwp_input_method_v2,
        viewporter: ?*c.wp_viewporter,
        frac_mgr: ?*c.wp_fractional_scale_manager_v1,
        badge_text: []const u8,
    ) !void {
        try self.ensureSurface(compositor, im, viewporter, frac_mgr);
        const fonts = try self.ensureFonts();

        var run = try rasterizeUtf8(self.allocator, fonts.main, badge_text);
        defer run.deinit();

        const scale: f32 = @as(f32, @floatFromInt(self.scale_120)) / 120.0;
        const margin_top = scalePx(SHADOW_MARGIN_TOP, self.scale_120);
        const margin_side = scalePx(SHADOW_MARGIN_SIDE, self.scale_120);
        const margin_bottom = scalePx(SHADOW_MARGIN_BOTTOM, self.scale_120);
        const pad_x = scalePx(self.config.padding_x + SEL_PAD_X_LOGICAL, self.scale_120);
        const pad_y = scalePx(self.config.padding_y + SEL_PAD_Y_LOGICAL, self.scale_120);
        const line_h = @max(1, fonts.main.*.height);

        const box_w = @max(1, run.width + 2 * pad_x);
        const box_h = @max(1, line_h + 2 * pad_y);
        const phys_w = box_w + 2 * margin_side;
        const phys_h = box_h + margin_top + margin_bottom;

        const slot = try self.buffers.acquire(shm, phys_w, phys_h);
        const pixels: [*]u32 = @ptrCast(@alignCast(slot.data.?));
        sdf.renderPanelSdf(pixels[0..@intCast(phys_w * phys_h)], .{
            .width = phys_w,
            .height = phys_h,
            .scale = scale,
            .box = .{
                .x = @floatFromInt(margin_side),
                .y = @floatFromInt(margin_top),
                .w = @floatFromInt(box_w),
                .h = @floatFromInt(box_h),
            },
            .r_out = OUTER_RADIUS_LOGICAL * scale,
            .bg = self.config.bg_color,
            .border = self.config.border_color,
            .sel_bg = self.config.selected_bg_color,
        });

        const dst = slot.pix.?;
        const baseline_y = margin_top + @divTrunc(box_h - fonts.main.*.height, 2) + fonts.main.*.ascent;
        drawTextRun(dst, &run, self.config.selected_fg_color, margin_side + pad_x, baseline_y);

        self.commitSlot(slot, phys_w, phys_h);
    }

    pub fn renderCandidates(
        self: *Popup,
        compositor: *c.wl_compositor,
        shm: *c.wl_shm,
        im: *c.zwp_input_method_v2,
        viewporter: ?*c.wp_viewporter,
        frac_mgr: ?*c.wp_fractional_scale_manager_v1,
        preedit: []const u8,
        candidates: []const Candidate,
        highlighted_index: usize,
        page_no: i32,
        is_last_page: bool,
        mode_badge: []const u8,
    ) !void {
        // Preedit stays inline inside the application; the popup renders candidates only.
        _ = preedit;
        _ = mode_badge;

        if (candidates.len == 0) {
            self.hide();
            return;
        }

        try self.ensureSurface(compositor, im, viewporter, frac_mgr);
        const fonts = try self.ensureFonts();

        const scale: f32 = @as(f32, @floatFromInt(self.scale_120)) / 120.0;
        const margin_top = scalePx(SHADOW_MARGIN_TOP, self.scale_120);
        const margin_side = scalePx(SHADOW_MARGIN_SIDE, self.scale_120);
        const margin_bottom = scalePx(SHADOW_MARGIN_BOTTOM, self.scale_120);

        const pad_x = scalePx(self.config.padding_x, self.scale_120);
        const pad_y = scalePx(self.config.padding_y, self.scale_120);
        const gap = scalePx(self.config.item_gap, self.scale_120);
        const sel_pad_x = scalePx(SEL_PAD_X_LOGICAL, self.scale_120);
        const sel_pad_y = scalePx(SEL_PAD_Y_LOGICAL, self.scale_120);
        const idx_gap = scalePx(IDX_GAP_LOGICAL, self.scale_120);
        const comment_gap = scalePx(COMMENT_GAP_LOGICAL, self.scale_120);
        const div_pad = scalePx(DIVIDER_PAD_LOGICAL, self.scale_120);
        const div_w = scalePx(1, self.scale_120);
        const pager_gap = scalePx(PAGER_GAP_LOGICAL, self.scale_120);
        const pager_right_pad = scalePx(PAGER_RIGHT_PAD_LOGICAL, self.scale_120);
        const line_h = @max(1, fonts.main.*.height);
        const pill_h = line_h + 2 * sel_pad_y;

        // 1. Rasterize candidates (smaller font for 1-9 indices and comments, main font for words).
        var cand_runs = try self.allocator.alloc(CandidateRuns, candidates.len);
        defer {
            for (cand_runs) |*r| r.deinit();
            self.allocator.free(cand_runs);
        }
        @memset(cand_runs, .{});

        var idx_buf: [16]u8 = undefined;
        var cands_total_w: i32 = 0;
        var cands_max_w: i32 = 0;

        for (candidates, 0..) |cand, i| {
            const idx_str = std.fmt.bufPrint(&idx_buf, "{d}", .{i + 1}) catch "";
            cand_runs[i].idx = try rasterizeUtf8(self.allocator, fonts.small, idx_str);
            cand_runs[i].text = try rasterizeUtf8(self.allocator, fonts.main, cand.text);
            if (cand.comment.len > 0) {
                cand_runs[i].comment = try rasterizeUtf8(self.allocator, fonts.small, cand.comment);
            }

            var inner_w = cand_runs[i].idx.width + idx_gap + cand_runs[i].text.width;
            if (cand_runs[i].comment.width > 0) {
                inner_w += comment_gap + cand_runs[i].comment.width;
            }
            const item_w = inner_w + 2 * sel_pad_x;
            cand_runs[i].box_w = item_w;
            cands_max_w = @max(cands_max_w, item_w);
            cands_total_w += item_w;
            if (i + 1 < candidates.len) {
                cands_total_w += gap;
            }
        }

        // 2. Optional pager section (current page only, no total page count).
        const show_pager = (page_no > 0 or !is_last_page);
        var prev_run: TextRun = .{};
        defer prev_run.deinit();
        var page_run: TextRun = .{};
        defer page_run.deinit();
        var next_run: TextRun = .{};
        defer next_run.deinit();

        var pager_section_w: i32 = 0;
        if (show_pager) {
            var page_buf: [16]u8 = undefined;
            const page_str = std.fmt.bufPrint(&page_buf, "{d}", .{page_no + 1}) catch "1";
            prev_run = try rasterizeUtf8(self.allocator, fonts.small, "‹");
            page_run = try rasterizeUtf8(self.allocator, fonts.small, page_str);
            next_run = try rasterizeUtf8(self.allocator, fonts.small, "›");
            const pager_w = prev_run.width + pager_gap + page_run.width + pager_gap + next_run.width;
            pager_section_w = div_pad + div_w + div_pad + pager_w + pager_right_pad;
        }

        const content_w: i32 = switch (self.config.layout) {
            .horizontal => cands_total_w + pager_section_w,
            .vertical => @max(cands_max_w, pager_section_w),
        };
        const row_gap = scalePx(2, self.scale_120);
        const content_h: i32 = switch (self.config.layout) {
            .horizontal => pill_h,
            .vertical => @as(i32, @intCast(candidates.len)) * pill_h +
                @as(i32, @intCast(candidates.len - 1)) * row_gap,
        };

        const box_w = @max(1, content_w + 2 * pad_x);
        const box_h = @max(1, content_h + 2 * pad_y);
        const phys_w = box_w + 2 * margin_side;
        const phys_h = box_h + margin_top + margin_bottom;

        // 3. Compute concentric radii and selection capsule rect.
        const min_pad_log: f32 = @floatFromInt(@min(self.config.padding_x, self.config.padding_y));
        const r_out = OUTER_RADIUS_LOGICAL * scale;
        const r_in = @max(2.0, OUTER_RADIUS_LOGICAL - min_pad_log) * scale;

        var sel_box: ?sdf.Rect = null;
        if (highlighted_index < candidates.len) {
            switch (self.config.layout) {
                .horizontal => {
                    var sx = margin_side + pad_x;
                    for (cand_runs[0..highlighted_index]) |r| {
                        sx += r.box_w + gap;
                    }
                    sel_box = .{
                        .x = @floatFromInt(sx),
                        .y = @floatFromInt(margin_top + pad_y),
                        .w = @floatFromInt(cand_runs[highlighted_index].box_w),
                        .h = @floatFromInt(pill_h),
                    };
                },
                .vertical => {
                    const sy = margin_top + pad_y + @as(i32, @intCast(highlighted_index)) * (pill_h + row_gap);
                    sel_box = .{
                        .x = @floatFromInt(margin_side + pad_x),
                        .y = @floatFromInt(sy),
                        .w = @floatFromInt(box_w - 2 * pad_x),
                        .h = @floatFromInt(pill_h),
                    };
                },
            }
        }

        // 4. Single-pass SDF: analytical drop shadow + outer rounded box + 1px inner highlight + concentric capsule.
        const slot = try self.buffers.acquire(shm, phys_w, phys_h);
        const pixels: [*]u32 = @ptrCast(@alignCast(slot.data.?));
        sdf.renderPanelSdf(pixels[0..@intCast(phys_w * phys_h)], .{
            .width = phys_w,
            .height = phys_h,
            .scale = scale,
            .box = .{
                .x = @floatFromInt(margin_side),
                .y = @floatFromInt(margin_top),
                .w = @floatFromInt(box_w),
                .h = @floatFromInt(box_h),
            },
            .r_out = r_out,
            .sel_box = sel_box,
            .r_in = r_in,
            .bg = self.config.bg_color,
            .border = self.config.border_color,
            .sel_bg = self.config.selected_bg_color,
        });

        // 5. Draw candidate typography and optional right-side divider + pager.
        const dst = slot.pix.?;
        switch (self.config.layout) {
            .horizontal => {
                var cur_x = margin_side + pad_x;
                const pill_y = margin_top + pad_y;
                const main_baseline = pill_y + @divTrunc(pill_h - fonts.main.*.height, 2) + fonts.main.*.ascent;
                const small_baseline = pill_y + @divTrunc(pill_h - fonts.small.*.height, 2) + fonts.small.*.ascent;

                for (cand_runs, 0..) |*r, i| {
                    const is_sel = (i == highlighted_index);
                    const idx_col = if (is_sel) SELECTED_IDX_COLOR else self.config.muted_color;
                    const txt_col = if (is_sel) self.config.selected_fg_color else self.config.fg_color;

                    var pen_x = cur_x + sel_pad_x;
                    drawTextRun(dst, &r.idx, idx_col, pen_x, small_baseline);
                    pen_x += r.idx.width + idx_gap;
                    drawTextRun(dst, &r.text, txt_col, pen_x, main_baseline);
                    if (r.comment.width > 0) {
                        pen_x += r.text.width + comment_gap;
                        drawTextRun(dst, &r.comment, idx_col, pen_x, small_baseline);
                    }
                    cur_x += r.box_w + gap;
                }

                if (show_pager) {
                    // Undo trailing item gap before placing the vertical divider.
                    const div_x = cur_x - gap + div_pad;
                    const div_h = @max(1, @divTrunc(pill_h, 2));
                    const div_y = margin_top + @divTrunc(box_h - div_h, 2);
                    fillRectOver(dst, DIVIDER_COLOR, div_x, div_y, div_w, div_h);

                    const dim_muted = Color{
                        .r = self.config.muted_color.r,
                        .g = self.config.muted_color.g,
                        .b = self.config.muted_color.b,
                        .a = PAGER_DISABLED_ALPHA,
                    };
                    const prev_col = if (page_no > 0) self.config.muted_color else dim_muted;
                    const next_col = if (!is_last_page) self.config.muted_color else dim_muted;

                    var px = div_x + div_w + div_pad;
                    drawTextRun(dst, &prev_run, prev_col, px, small_baseline);
                    px += prev_run.width + pager_gap;
                    drawTextRun(dst, &page_run, self.config.muted_color, px, small_baseline);
                    px += page_run.width + pager_gap;
                    drawTextRun(dst, &next_run, next_col, px, small_baseline);
                }
            },
            .vertical => {
                var cur_y = margin_top + pad_y;
                for (cand_runs, 0..) |*r, i| {
                    const is_sel = (i == highlighted_index);
                    const idx_col = if (is_sel) SELECTED_IDX_COLOR else self.config.muted_color;
                    const txt_col = if (is_sel) self.config.selected_fg_color else self.config.fg_color;
                    const main_baseline = cur_y + @divTrunc(pill_h - fonts.main.*.height, 2) + fonts.main.*.ascent;
                    const small_baseline = cur_y + @divTrunc(pill_h - fonts.small.*.height, 2) + fonts.small.*.ascent;

                    var pen_x = margin_side + pad_x + sel_pad_x;
                    drawTextRun(dst, &r.idx, idx_col, pen_x, small_baseline);
                    pen_x += r.idx.width + idx_gap;
                    drawTextRun(dst, &r.text, txt_col, pen_x, main_baseline);
                    if (r.comment.width > 0) {
                        pen_x += r.text.width + comment_gap;
                        drawTextRun(dst, &r.comment, idx_col, pen_x, small_baseline);
                    }
                    cur_y += pill_h + row_gap;
                }
            },
        }

        self.commitSlot(slot, phys_w, phys_h);
    }

    fn commitSlot(self: *Popup, slot: *@import("shm.zig").Slot, phys_w: i32, phys_h: i32) void {
        const surf = self.surface orelse return;
        const buf = slot.buffer orelse return;
        slot.busy = true;

        c.wl_surface_attach(surf, buf, 0, 0);
        if (self.viewport) |vp| {
            const logical_w = unscaleCeil(phys_w, self.scale_120);
            const logical_h = unscaleCeil(phys_h, self.scale_120);
            c.wp_viewport_set_destination(vp, logical_w, logical_h);
        }
        c.wl_surface_damage_buffer(surf, 0, 0, phys_w, phys_h);
        c.wl_surface_commit(surf);
        self.visible = true;
    }
};
