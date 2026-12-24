const std = @import("std");
const c = @import("c.zig").c;
const Config = @import("config.zig").Config;
const RimeEngine = @import("rime.zig").RimeEngine;
const WaylandApp = @import("wayland.zig").WaylandApp;
const Tray = @import("tray.zig").Tray;

fn onTrayActivate(userdata: ?*anyopaque) callconv(.c) void {
    const app: *WaylandApp = @ptrCast(@alignCast(userdata.?));
    app.toggleFromTray();
}

const VERSION = "0.1.0";

fn getEnvSlice(name: [:0]const u8) ?[]const u8 {
    const ptr = c.getenv(name.ptr);
    if (ptr == null) return null;
    const s = std.mem.span(ptr);
    if (s.len == 0) return null;
    return s;
}

fn pathExists(path: [:0]const u8) bool {
    var st: c.struct_stat = undefined;
    return c.stat(path.ptr, &st) == 0;
}

fn ensureDirRecursive(allocator: std.mem.Allocator, dir_path: []const u8) !void {
    if (dir_path.len == 0) return;
    var buf = try allocator.alloc(u8, dir_path.len + 1);
    defer allocator.free(buf);
    @memcpy(buf[0..dir_path.len], dir_path);
    buf[dir_path.len] = 0;

    var i: usize = 1;
    while (i <= dir_path.len) : (i += 1) {
        if (i == dir_path.len or buf[i] == '/') {
            const saved = buf[i];
            buf[i] = 0;
            const rc = c.mkdir(@ptrCast(buf.ptr), 0o755);
            if (rc != 0) {
                const err_no = std.c._errno().*;
                if (err_no != c.EEXIST) return error.MkdirFailed;
            }
            buf[i] = saved;
        }
    }
}

const MAX_CONFIG_BYTES: usize = 1024 * 1024;

fn readFileAlloc(allocator: std.mem.Allocator, path: [:0]const u8) !?[]u8 {
    const fp = c.fopen(path.ptr, "rb") orelse return null;
    defer _ = c.fclose(fp);

    if (c.fseek(fp, 0, c.SEEK_END) != 0) return null;
    const len_l = c.ftell(fp);
    if (len_l <= 0) return null;
    if (c.fseek(fp, 0, c.SEEK_SET) != 0) return null;

    const len: usize = @intCast(len_l);
    if (len > MAX_CONFIG_BYTES) return error.ConfigTooLarge;

    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);

    const n = c.fread(buf.ptr, 1, len, fp);
    if (n == len) return buf;
    return try allocator.realloc(buf, n);
}

fn writeFileIfMissing(path: [:0]const u8, content: []const u8) !void {
    if (pathExists(path)) return;
    const fp = c.fopen(path.ptr, "wb") orelse return error.OpenFileFailed;
    defer _ = c.fclose(fp);
    const written = c.fwrite(content.ptr, 1, content.len, fp);
    if (written != content.len) return error.WriteFileFailed;
}

fn defaultConfigPath(allocator: std.mem.Allocator) !?[:0]u8 {
    if (getEnvSlice("XDG_CONFIG_HOME")) |cfg| {
        return try std.fmt.allocPrintSentinel(allocator, "{s}/zita/zita.conf", .{cfg}, 0);
    }
    if (getEnvSlice("HOME")) |home| {
        return try std.fmt.allocPrintSentinel(allocator, "{s}/.config/zita/zita.conf", .{home}, 0);
    }
    return null;
}

fn defaultDataDir(allocator: std.mem.Allocator) ![:0]u8 {
    if (getEnvSlice("XDG_DATA_HOME")) |data| {
        return try std.fmt.allocPrintSentinel(allocator, "{s}", .{data}, 0);
    }
    if (getEnvSlice("HOME")) |home| {
        return try std.fmt.allocPrintSentinel(allocator, "{s}/.local/share", .{home}, 0);
    }
    return try allocator.dupeSentinel(u8, "/tmp", 0);
}

const ResolvedRime = struct {
    shared_dir: [:0]u8,
    user_dir: [:0]u8,
    schema: [:0]u8,

    fn deinit(self: *ResolvedRime, allocator: std.mem.Allocator) void {
        allocator.free(self.shared_dir);
        allocator.free(self.user_dir);
        allocator.free(self.schema);
    }
};

const RIME_ICE_URLS = [_][:0]const u8{
    "https://github.com/iDvel/rime-ice/archive/refs/heads/main.zip",
    "https://ghfast.top/https://github.com/iDvel/rime-ice/archive/refs/heads/main.zip",
};

fn runCommand(argv: []const ?[*:0]const u8) bool {
    const pid = c.fork();
    if (pid < 0) return false;
    if (pid == 0) {
        _ = c.execvp(argv[0].?, @ptrCast(@constCast(argv.ptr)));
        c._exit(127);
    }
    var status: c_int = 0;
    if (c.waitpid(pid, &status, 0) < 0) return false;
    // WIFEXITED(s) && WEXITSTATUS(s) == 0
    return (status & 0x7f) == 0 and ((status >> 8) & 0xff) == 0;
}

fn fetchRimeIce(allocator: std.mem.Allocator, dest_dir: [:0]const u8) bool {
    if (std.fs.path.dirname(dest_dir)) |parent| {
        ensureDirRecursive(allocator, parent) catch return false;
    }

    const zip_part = std.fmt.allocPrintSentinel(allocator, "{s}.zip.part", .{dest_dir}, 0) catch return false;
    defer {
        _ = c.unlink(zip_part.ptr);
        allocator.free(zip_part);
    }

    var downloaded = false;
    for (RIME_ICE_URLS) |url| {
        std.log.info("downloading rime-ice from {s} ...", .{url});
        const curl_argv = [_]?[*:0]const u8{
            "curl",
            "-fSL",
            "--connect-timeout",
            "10",
            "--progress-bar",
            "-o",
            zip_part.ptr,
            url.ptr,
            null,
        };
        if (runCommand(&curl_argv)) {
            downloaded = true;
            break;
        }
        std.log.warn("download failed from {s}, trying fallback...", .{url});
    }
    if (!downloaded) return false;

    // Extract into a temporary staging directory first, then atomically rename into place.
    const tmp_dir = std.fmt.allocPrintSentinel(allocator, "{s}.tmp.{d}", .{ dest_dir, c.getpid() }, 0) catch return false;
    defer allocator.free(tmp_dir);
    ensureDirRecursive(allocator, tmp_dir) catch return false;

    std.log.info("extracting rime-ice to {s} ...", .{dest_dir});
    const tar_argv = [_]?[*:0]const u8{
        "bsdtar",
        "-xf",
        zip_part.ptr,
        "--strip-components=1",
        "-C",
        tmp_dir.ptr,
        null,
    };
    if (!runCommand(&tar_argv)) {
        std.log.warn("bsdtar extraction failed (staging left at {s})", .{tmp_dir});
        return false;
    }

    const schema_check = std.fmt.allocPrintSentinel(allocator, "{s}/rime_ice.schema.yaml", .{tmp_dir}, 0) catch return false;
    defer allocator.free(schema_check);
    if (!pathExists(schema_check)) {
        std.log.warn("extracted archive missing rime_ice.schema.yaml", .{});
        return false;
    }

    if (c.rename(tmp_dir.ptr, dest_dir.ptr) != 0) {
        std.log.warn("failed to move staged rime-ice into {s}", .{dest_dir});
        return false;
    }
    return true;
}

fn resolveRimePaths(allocator: std.mem.Allocator, cfg: *const Config) !ResolvedRime {
    const data_home = try defaultDataDir(allocator);
    defer allocator.free(data_home);

    const user_dir = if (cfg.rime_user_dir) |u|
        try allocator.dupeSentinel(u8, u, 0)
    else
        try std.fmt.allocPrintSentinel(allocator, "{s}/zita/rime-user", .{data_home}, 0);
    errdefer allocator.free(user_dir);

    var shared_dir: [:0]u8 = undefined;
    var detected_schema: []const u8 = "pinyin_simp";

    if (cfg.rime_shared_dir) |s| {
        shared_dir = try allocator.dupeSentinel(u8, s, 0);
        const ice_check = try std.fmt.allocPrintSentinel(allocator, "{s}/rime_ice.schema.yaml", .{s}, 0);
        defer allocator.free(ice_check);
        if (pathExists(ice_check)) detected_schema = "rime_ice";
    } else {
        const zita_ice = try std.fmt.allocPrintSentinel(allocator, "{s}/zita/rime-ice", .{data_home}, 0);
        const zita_ice_schema = try std.fmt.allocPrintSentinel(allocator, "{s}/rime_ice.schema.yaml", .{zita_ice}, 0);
        defer allocator.free(zita_ice_schema);

        if (pathExists(zita_ice_schema)) {
            shared_dir = zita_ice;
            detected_schema = "rime_ice";
        } else if (fetchRimeIce(allocator, zita_ice)) {
            std.log.info("rime-ice installed to {s}", .{zita_ice});
            shared_dir = zita_ice;
            detected_schema = "rime_ice";
        } else {
            std.log.warn("auto-download of rime-ice failed, falling back to /usr/share/rime-data", .{});
            allocator.free(zita_ice);
            shared_dir = try allocator.dupeSentinel(u8, "/usr/share/rime-data", 0);
            const candidates = [_]struct { file: [:0]const u8, id: []const u8 }{
                .{ .file = "/usr/share/rime-data/rime_ice.schema.yaml", .id = "rime_ice" },
                .{ .file = "/usr/share/rime-data/luna_pinyin_simp.schema.yaml", .id = "luna_pinyin_simp" },
                .{ .file = "/usr/share/rime-data/pinyin_simp.schema.yaml", .id = "pinyin_simp" },
                .{ .file = "/usr/share/rime-data/luna_pinyin.schema.yaml", .id = "luna_pinyin" },
            };
            for (candidates) |cand| {
                if (pathExists(cand.file)) {
                    detected_schema = cand.id;
                    break;
                }
            }
        }
    }
    errdefer allocator.free(shared_dir);

    const schema = if (cfg.rime_schema) |sc|
        try allocator.dupeSentinel(u8, sc, 0)
    else
        try allocator.dupeSentinel(u8, detected_schema, 0);

    return .{
        .shared_dir = shared_dir,
        .user_dir = user_dir,
        .schema = schema,
    };
}

fn setupSignalFd() !c_int {
    var mask: c.sigset_t = undefined;
    _ = c.sigemptyset(&mask);
    _ = c.sigaddset(&mask, c.SIGINT);
    _ = c.sigaddset(&mask, c.SIGTERM);
    if (c.sigprocmask(c.SIG_BLOCK, &mask, null) != 0) return error.SigProcMaskFailed;

    const sfd = c.signalfd(-1, &mask, c.SFD_NONBLOCK | c.SFD_CLOEXEC);
    if (sfd < 0) return error.SignalFdFailed;
    return sfd;
}

fn printUsage() void {
    const msg =
        \\zita - minimal Wayland Chinese IME (librime + fcft + pixman)
        \\
        \\Usage: zita [OPTIONS]
        \\  -c, --config <path>   Path to zita.conf (default: ~/.config/zita/zita.conf)
        \\  -d, --debug           Log key and commit events to stderr
        \\  -v, --version         Show version and exit
        \\  -h, --help            Show this help message
        \\
    ;
    _ = c.write(c.STDOUT_FILENO, msg.ptr, msg.len);
}

pub fn main(init: std.process.Init.Minimal) !void {
    const allocator = std.heap.c_allocator;

    var custom_config_path: ?[:0]const u8 = null;
    var debug_mode = false;
    const argv = init.args.vector;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const arg = std.mem.span(argv[i]);
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            printUsage();
            return;
        } else if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            const ver = "zita " ++ VERSION ++ "\n";
            _ = c.write(c.STDOUT_FILENO, ver.ptr, ver.len);
            return;
        } else if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--debug")) {
            debug_mode = true;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            if (i + 1 >= argv.len) {
                std.log.err("missing path argument for {s}", .{arg});
                printUsage();
                return error.MissingConfigPath;
            }
            i += 1;
            custom_config_path = std.mem.span(argv[i]);
        } else {
            std.log.err("unknown option: {s}", .{arg});
            printUsage();
            return error.UnknownOption;
        }
    }

    var cfg = try Config.initDefault(allocator);
    defer cfg.deinit(allocator);

    if (custom_config_path) |p| {
        if (try readFileAlloc(allocator, p)) |text| {
            defer allocator.free(text);
            try cfg.applyText(allocator, text);
        } else {
            std.log.warn("config file not found: {s}", .{p});
        }
    } else if (try defaultConfigPath(allocator)) |p| {
        defer allocator.free(p);
        if (try readFileAlloc(allocator, p)) |text| {
            defer allocator.free(text);
            try cfg.applyText(allocator, text);
        }
    }

    var rime_paths = try resolveRimePaths(allocator, &cfg);
    defer rime_paths.deinit(allocator);

    try ensureDirRecursive(allocator, rime_paths.user_dir);

    // Ensure default.custom.yaml activates the configured schema cleanly
    const default_custom = try std.fmt.allocPrintSentinel(
        allocator,
        "{s}/default.custom.yaml",
        .{rime_paths.user_dir},
        0,
    );
    defer allocator.free(default_custom);
    const default_custom_body = try std.fmt.allocPrint(
        allocator,
        "patch:\n  schema_list:\n    - schema: {s}\n  menu/page_size: 8\n",
        .{rime_paths.schema},
    );
    defer allocator.free(default_custom_body);
    try writeFileIfMissing(default_custom, default_custom_body);

    // Disable rime-ice spelling_hints comments (normally stripped by corrector.lua,
    // which is skipped because Zita omits librime-lua for minimal memory footprint).
    if (std.mem.eql(u8, rime_paths.schema, "rime_ice")) {
        const ice_custom = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}/rime_ice.custom.yaml",
            .{rime_paths.user_dir},
            0,
        );
        defer allocator.free(ice_custom);
        const ice_custom_body =
            "patch:\n" ++
            "  translator/spelling_hints: 0\n" ++
            "  translator/always_show_comments: false\n";
        try writeFileIfMissing(ice_custom, ice_custom_body);
    }

    if (!c.fcft_init(c.FCFT_LOG_COLORIZE_AUTO, false, c.FCFT_LOG_CLASS_ERROR)) {
        return error.FcftInitFailed;
    }
    defer c.fcft_fini();

    std.log.info("initializing librime (schema={s}, shared={s}, user={s})", .{
        rime_paths.schema,
        rime_paths.shared_dir,
        rime_paths.user_dir,
    });
    var rime = try RimeEngine.init(allocator, rime_paths.shared_dir, rime_paths.user_dir, rime_paths.schema);
    defer rime.deinit();

    const app = try WaylandApp.init(allocator, &cfg, &rime, debug_mode);
    defer app.deinit();

    const tray = try Tray.init(allocator, cfg.font, onTrayActivate, app);
    defer tray.deinit();
    app.setTray(tray);

    const sig_fd = try setupSignalFd();
    defer _ = c.close(sig_fd);

    std.log.info("zita {s} running on Wayland (Ctrl+Space: on/off, Shift: ZH/EN)", .{VERSION});

    const wl_fd = app.displayFd();
    var fds = [_]c.struct_pollfd{
        .{ .fd = wl_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = app.repeat_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = app.hint_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = sig_fd, .events = c.POLLIN, .revents = 0 },
        .{ .fd = tray.fd(), .events = c.POLLIN, .revents = 0 },
    };

    while (app.running) {
        while (c.wl_display_prepare_read(app.display) != 0) {
            if (c.wl_display_dispatch_pending(app.display) < 0) {
                app.running = false;
                break;
            }
        }
        if (!app.running) break;

        var want_wl_out = false;
        if (c.wl_display_flush(app.display) < 0) {
            if (std.c._errno().* == c.EAGAIN) {
                want_wl_out = true;
            } else {
                c.wl_display_cancel_read(app.display);
                break;
            }
        }
        fds[0].events = if (want_wl_out) (c.POLLIN | c.POLLOUT) else c.POLLIN;

        const ready = c.poll(&fds, fds.len, -1);
        if (ready < 0) {
            c.wl_display_cancel_read(app.display);
            if (std.c._errno().* == c.EINTR) continue;
            break;
        }

        if ((fds[0].revents & c.POLLIN) != 0) {
            if (c.wl_display_read_events(app.display) < 0) {
                break;
            }
            if (c.wl_display_dispatch_pending(app.display) < 0) {
                break;
            }
        } else {
            c.wl_display_cancel_read(app.display);
        }

        if ((fds[0].revents & c.POLLOUT) != 0) {
            if (c.wl_display_flush(app.display) < 0 and std.c._errno().* != c.EAGAIN) {
                break;
            }
        }
        if ((fds[0].revents & (c.POLLERR | c.POLLHUP)) != 0) {
            break;
        }
        if ((fds[1].revents & c.POLLIN) != 0) {
            app.handleRepeatTimer();
        }
        if ((fds[2].revents & c.POLLIN) != 0) {
            app.handleHintTimer();
        }
        if ((fds[3].revents & c.POLLIN) != 0) {
            app.running = false;
        }
        if (fds[4].fd >= 0) {
            if ((fds[4].revents & (c.POLLERR | c.POLLHUP | c.POLLNVAL)) != 0) {
                std.log.warn("SNI D-Bus connection closed; disabling tray polling", .{});
                fds[4].fd = -1;
            } else if ((fds[4].revents & c.POLLIN) != 0) {
                tray.process();
            }
        }
    }
}
