const std = @import("std");

pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,
    a: u8,

    /// Convert to premultiplied 16-bit-per-channel color expected by pixman_color_t.
    pub fn toPremul16(self: Color) [4]u16 {
        const a16: u32 = @as(u32, self.a) * 0x0101;
        const r16: u32 = (@as(u32, self.r) * 0x0101 * a16 + 0x7fff) / 0xffff;
        const g16: u32 = (@as(u32, self.g) * 0x0101 * a16 + 0x7fff) / 0xffff;
        const b16: u32 = (@as(u32, self.b) * 0x0101 * a16 + 0x7fff) / 0xffff;
        return .{
            @intCast(r16),
            @intCast(g16),
            @intCast(b16),
            @intCast(a16),
        };
    }

    pub fn parseHex(raw: []const u8) !Color {
        const s = if (raw.len > 0 and raw[0] == '#') raw[1..] else raw;
        if (s.len == 6) {
            return .{
                .r = try std.fmt.parseInt(u8, s[0..2], 16),
                .g = try std.fmt.parseInt(u8, s[2..4], 16),
                .b = try std.fmt.parseInt(u8, s[4..6], 16),
                .a = 0xff,
            };
        }
        if (s.len == 8) {
            return .{
                .r = try std.fmt.parseInt(u8, s[0..2], 16),
                .g = try std.fmt.parseInt(u8, s[2..4], 16),
                .b = try std.fmt.parseInt(u8, s[4..6], 16),
                .a = try std.fmt.parseInt(u8, s[6..8], 16),
            };
        }
        return error.InvalidColor;
    }
};

pub const Layout = enum {
    horizontal,
    vertical,
};

pub const Config = struct {
    rime_shared_dir: ?[]u8 = null,
    rime_user_dir: ?[]u8 = null,
    rime_schema: ?[]u8 = null,
    font: []u8,

    bg_color: Color = .{ .r = 0x28, .g = 0x28, .b = 0x2b, .a = 0xf5 },
    fg_color: Color = .{ .r = 0xe6, .g = 0xe6, .b = 0xea, .a = 0xff },
    border_color: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0x1a },
    selected_bg_color: Color = .{ .r = 0x4a, .g = 0x7d, .b = 0xff, .a = 0xff },
    selected_fg_color: Color = .{ .r = 0xff, .g = 0xff, .b = 0xff, .a = 0xff },
    preedit_color: Color = .{ .r = 0xf9, .g = 0xe2, .b = 0xaf, .a = 0xff },
    muted_color: Color = .{ .r = 0x78, .g = 0x78, .b = 0x80, .a = 0xff },

    padding_x: i32 = 4,
    padding_y: i32 = 4,
    item_gap: i32 = 4,
    layout: Layout = .horizontal,

    toggle_shift: bool = true,
    toggle_ctrl_space: bool = true,

    pub fn initDefault(allocator: std.mem.Allocator) !Config {
        return .{
            .font = try allocator.dupe(u8, "sans-serif:size=11"),
        };
    }

    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {
        if (self.rime_shared_dir) |p| allocator.free(p);
        if (self.rime_user_dir) |p| allocator.free(p);
        if (self.rime_schema) |p| allocator.free(p);
        allocator.free(self.font);
    }

    pub fn applyText(self: *Config, allocator: std.mem.Allocator, text: []const u8) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = std.mem.trim(u8, line[0..eq], " \t");
            const val = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (val.len == 0) continue;

            if (std.mem.eql(u8, key, "rime_shared_dir")) {
                if (self.rime_shared_dir) |old| allocator.free(old);
                self.rime_shared_dir = try allocator.dupe(u8, val);
            } else if (std.mem.eql(u8, key, "rime_user_dir")) {
                if (self.rime_user_dir) |old| allocator.free(old);
                self.rime_user_dir = try allocator.dupe(u8, val);
            } else if (std.mem.eql(u8, key, "rime_schema")) {
                if (self.rime_schema) |old| allocator.free(old);
                self.rime_schema = try allocator.dupe(u8, val);
            } else if (std.mem.eql(u8, key, "font")) {
                allocator.free(self.font);
                self.font = try allocator.dupe(u8, val);
            } else if (std.mem.eql(u8, key, "bg_color")) {
                self.bg_color = Color.parseHex(val) catch self.bg_color;
            } else if (std.mem.eql(u8, key, "fg_color")) {
                self.fg_color = Color.parseHex(val) catch self.fg_color;
            } else if (std.mem.eql(u8, key, "border_color")) {
                self.border_color = Color.parseHex(val) catch self.border_color;
            } else if (std.mem.eql(u8, key, "selected_bg_color")) {
                self.selected_bg_color = Color.parseHex(val) catch self.selected_bg_color;
            } else if (std.mem.eql(u8, key, "selected_fg_color")) {
                self.selected_fg_color = Color.parseHex(val) catch self.selected_fg_color;
            } else if (std.mem.eql(u8, key, "preedit_color")) {
                self.preedit_color = Color.parseHex(val) catch self.preedit_color;
            } else if (std.mem.eql(u8, key, "muted_color")) {
                self.muted_color = Color.parseHex(val) catch self.muted_color;
            } else if (std.mem.eql(u8, key, "padding_x")) {
                if (std.fmt.parseInt(i32, val, 10)) |v| {
                    self.padding_x = std.math.clamp(v, 0, 200);
                } else |_| {}
            } else if (std.mem.eql(u8, key, "padding_y")) {
                if (std.fmt.parseInt(i32, val, 10)) |v| {
                    self.padding_y = std.math.clamp(v, 0, 200);
                } else |_| {}
            } else if (std.mem.eql(u8, key, "item_gap")) {
                if (std.fmt.parseInt(i32, val, 10)) |v| {
                    self.item_gap = std.math.clamp(v, 0, 200);
                } else |_| {}
            } else if (std.mem.eql(u8, key, "layout")) {
                if (std.mem.eql(u8, val, "vertical")) {
                    self.layout = .vertical;
                } else if (std.mem.eql(u8, val, "horizontal")) {
                    self.layout = .horizontal;
                }
            } else if (std.mem.eql(u8, key, "toggle_shift")) {
                self.toggle_shift = parseBool(val) orelse self.toggle_shift;
            } else if (std.mem.eql(u8, key, "toggle_ctrl_space")) {
                self.toggle_ctrl_space = parseBool(val) orelse self.toggle_ctrl_space;
            }
        }
    }
};

fn parseBool(val: []const u8) ?bool {
    if (std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "1")) return true;
    if (std.mem.eql(u8, val, "false") or std.mem.eql(u8, val, "0")) return false;
    return null;
}

test "parse hex colors and premul16" {
    const c6 = try Color.parseHex("#1e2030");
    try std.testing.expectEqual(@as(u8, 0x1e), c6.r);
    try std.testing.expectEqual(@as(u8, 0x20), c6.g);
    try std.testing.expectEqual(@as(u8, 0x30), c6.b);
    try std.testing.expectEqual(@as(u8, 0xff), c6.a);

    const c8 = try Color.parseHex("#ff008080");
    try std.testing.expectEqual(@as(u8, 0x80), c8.a);
    const p = c8.toPremul16();
    try std.testing.expectEqual(@as(u16, 0x8080), p[3]);
    try std.testing.expectEqual(@as(u16, 0x8080), p[0]);
    try std.testing.expectEqual(@as(u16, 0x0000), p[1]);

    try std.testing.expectError(error.InvalidColor, Color.parseHex("#123"));
}

test "applyText parses overrides and ignores comments" {
    const alloc = std.testing.allocator;
    var cfg = try Config.initDefault(alloc);
    defer cfg.deinit(alloc);

    try cfg.applyText(alloc,
        \\# comment
        \\font = Noto Sans CJK SC:size=12
        \\bg_color = #112233ee
        \\layout = vertical
        \\toggle_shift = false
        \\padding_x = 14
    );

    try std.testing.expectEqualStrings("Noto Sans CJK SC:size=12", cfg.font);
    try std.testing.expectEqual(@as(u8, 0x11), cfg.bg_color.r);
    try std.testing.expectEqual(@as(u8, 0xee), cfg.bg_color.a);
    try std.testing.expectEqual(Layout.vertical, cfg.layout);
    try std.testing.expect(!cfg.toggle_shift);
    try std.testing.expect(cfg.toggle_ctrl_space);
    try std.testing.expectEqual(@as(i32, 14), cfg.padding_x);
}

test "applyText clamps out-of-range geometry values" {
    const alloc = std.testing.allocator;
    var cfg = try Config.initDefault(alloc);
    defer cfg.deinit(alloc);

    try cfg.applyText(alloc,
        \\padding_x = -5
        \\padding_y = 999
        \\item_gap = -100
    );

    try std.testing.expectEqual(@as(i32, 0), cfg.padding_x);
    try std.testing.expectEqual(@as(i32, 200), cfg.padding_y);
    try std.testing.expectEqual(@as(i32, 0), cfg.item_gap);
}
