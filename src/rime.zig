const std = @import("std");
pub const c = @import("c.zig").c;

pub const Candidate = struct {
    text: []u8,
    comment: []u8,
};

pub const ProcessResult = struct {
    consumed: bool = false,
    commit_text: ?[]u8 = null,
    preedit: ?[]u8 = null,
    cursor_pos: i32 = 0,
    candidates: []Candidate = &.{},
    highlighted_index: usize = 0,
    page_no: i32 = 0,
    is_last_page: bool = true,

    pub fn deinit(self: *ProcessResult, allocator: std.mem.Allocator) void {
        if (self.commit_text) |t| allocator.free(t);
        if (self.preedit) |p| allocator.free(p);
        for (self.candidates) |cand| {
            allocator.free(cand.text);
            allocator.free(cand.comment);
        }
        if (self.candidates.len > 0) allocator.free(self.candidates);
        self.* = .{};
    }

    pub fn hasActiveComposition(self: *const ProcessResult) bool {
        if (self.preedit) |p| {
            if (p.len > 0) return true;
        }
        return self.candidates.len > 0;
    }
};

pub const RimeEngine = struct {
    allocator: std.mem.Allocator,
    api: *c.RimeApi,
    session: c.RimeSessionId,

    pub fn init(
        allocator: std.mem.Allocator,
        shared_dir: [:0]const u8,
        user_dir: [:0]const u8,
        schema_id: [:0]const u8,
    ) !RimeEngine {
        const api_ptr: *c.RimeApi = c.rime_get_api() orelse return error.RimeApiUnavailable;

        // Load only core built-in Rime modules (skip optional plugins like librime-lua).
        const core_modules = [_][*c]const u8{
            "core",
            "dict",
            "gears",
            "levers",
            null,
        };

        var traits: c.RimeTraits = std.mem.zeroes(c.RimeTraits);
        traits.data_size = @sizeOf(c.RimeTraits) - @sizeOf(c_int);
        traits.shared_data_dir = shared_dir.ptr;
        traits.user_data_dir = user_dir.ptr;
        traits.distribution_name = "Zita";
        traits.distribution_code_name = "zita";
        traits.distribution_version = "0.1.0";
        traits.app_name = "rime.zita";
        traits.modules = @constCast(&core_modules);
        traits.min_log_level = 2; // ERROR only

        api_ptr.setup.?(&traits);
        api_ptr.initialize.?(&traits);
        if (api_ptr.start_maintenance.?(0) != 0) {
            api_ptr.join_maintenance_thread.?();
        }
        // Return temporary dictionary compilation arenas to OS immediately.
        _ = c.malloc_trim(0);

        const session = api_ptr.create_session.?();
        if (session == 0) {
            api_ptr.finalize.?();
            return error.RimeSessionFailed;
        }

        if (schema_id.len > 0) {
            if (api_ptr.select_schema.?(session, schema_id.ptr) == 0) {
                std.log.warn("failed to select rime schema '{s}' (check schema_list in default.custom.yaml)", .{schema_id});
            }
        }
        api_ptr.set_option.?(session, "ascii_mode", 0);

        return .{
            .allocator = allocator,
            .api = api_ptr,
            .session = session,
        };
    }

    pub fn deinit(self: *RimeEngine) void {
        if (self.session != 0) {
            _ = self.api.destroy_session.?(self.session);
            self.session = 0;
        }
        self.api.finalize.?();
    }

    pub fn clearComposition(self: *RimeEngine) void {
        self.api.clear_composition.?(self.session);
    }

    /// Returns raw ASCII input currently in Rime's buffer and clears composition.
    pub fn commitRawInput(self: *RimeEngine) !?[]u8 {
        const raw_ptr = self.api.get_input.?(self.session);
        var out: ?[]u8 = null;
        if (raw_ptr != null) {
            const raw = std.mem.span(raw_ptr);
            if (raw.len > 0) {
                out = try self.allocator.dupe(u8, raw);
            }
        }
        self.api.clear_composition.?(self.session);
        return out;
    }

    pub fn processKey(self: *RimeEngine, keysym: u32, rime_mask: u32) !ProcessResult {
        var res = ProcessResult{};
        errdefer res.deinit(self.allocator);

        const handled = self.api.process_key.?(self.session, @bitCast(keysym), @bitCast(rime_mask));
        res.consumed = (handled != 0);
        if (!res.consumed) {
            return res;
        }

        var commit: c.RimeCommit = std.mem.zeroes(c.RimeCommit);
        commit.data_size = @sizeOf(c.RimeCommit) - @sizeOf(c_int);
        if (self.api.get_commit.?(self.session, &commit) != 0) {
            defer _ = self.api.free_commit.?(&commit);
            if (commit.text != null) {
                const slice = std.mem.span(commit.text);
                if (slice.len > 0) {
                    res.commit_text = try self.allocator.dupe(u8, slice);
                }
            }
        }

        var ctx: c.RimeContext = std.mem.zeroes(c.RimeContext);
        ctx.data_size = @sizeOf(c.RimeContext) - @sizeOf(c_int);
        if (self.api.get_context.?(self.session, &ctx) != 0) {
            defer _ = self.api.free_context.?(&ctx);

            if (ctx.composition.preedit != null and ctx.composition.length > 0) {
                const pre = std.mem.span(ctx.composition.preedit);
                if (pre.len > 0) {
                    res.preedit = try self.allocator.dupe(u8, pre);
                    res.cursor_pos = ctx.composition.cursor_pos;
                }
            }

            const n_cand: usize = if (ctx.menu.num_candidates > 0) @intCast(ctx.menu.num_candidates) else 0;
            if (n_cand > 0 and ctx.menu.candidates != null) {
                const list = try self.allocator.alloc(Candidate, n_cand);
                var filled: usize = 0;
                errdefer {
                    for (list[0..filled]) |item| {
                        self.allocator.free(item.text);
                        self.allocator.free(item.comment);
                    }
                    self.allocator.free(list);
                }
                for (0..n_cand) |i| {
                    const raw_c = ctx.menu.candidates[i];
                    const t_slice = if (raw_c.text != null) std.mem.span(raw_c.text) else "";
                    const c_slice = if (raw_c.comment != null) std.mem.span(raw_c.comment) else "";
                    list[i] = .{
                        .text = try self.allocator.dupe(u8, t_slice),
                        .comment = try self.allocator.dupe(u8, c_slice),
                    };
                    filled += 1;
                }
                res.candidates = list;
                res.highlighted_index = if (ctx.menu.highlighted_candidate_index >= 0)
                    @intCast(ctx.menu.highlighted_candidate_index)
                else
                    0;
                res.page_no = ctx.menu.page_no;
                res.is_last_page = (ctx.menu.is_last_page != 0);
            }
        }

        return res;
    }
};
