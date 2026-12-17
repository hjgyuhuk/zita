const std = @import("std");
const c = @import("c.zig").c;

pub const Slot = struct {
    buffer: ?*c.wl_buffer = null,
    pix: ?*c.pixman_image_t = null,
    data: ?[*]u8 = null,
    size: usize = 0,
    width: i32 = 0,
    height: i32 = 0,
    stride: i32 = 0,
    busy: bool = false,

    pub fn destroy(self: *Slot) void {
        if (self.pix) |p| {
            _ = c.pixman_image_unref(p);
            self.pix = null;
        }
        if (self.buffer) |b| {
            c.wl_buffer_destroy(b);
            self.buffer = null;
        }
        if (self.data) |ptr| {
            _ = c.munmap(ptr, self.size);
            self.data = null;
        }
        self.size = 0;
        self.width = 0;
        self.height = 0;
        self.stride = 0;
        self.busy = false;
    }
};

fn onBufferRelease(data: ?*anyopaque, _: ?*c.wl_buffer) callconv(.c) void {
    const slot: *Slot = @ptrCast(@alignCast(data.?));
    slot.busy = false;
}

const buffer_listener = c.wl_buffer_listener{
    .release = onBufferRelease,
};

pub const DoubleBuffer = struct {
    // 3 slots (lazily allocated) prevent overwriting an in-flight buffer during rapid resizes.
    slots: [3]Slot = .{ .{}, .{}, .{} },

    pub fn deinit(self: *DoubleBuffer) void {
        for (&self.slots) |*s| s.destroy();
    }

    /// Acquires a free buffer slot matching `(width, height)`, recreating SHM if size changed.
    pub fn acquire(self: *DoubleBuffer, shm: *c.wl_shm, width: i32, height: i32) !*Slot {
        if (width <= 0 or height <= 0) return error.InvalidBufferSize;

        // 1. Prefer an idle slot that already has the exact requested dimensions.
        for (&self.slots) |*s| {
            if (!s.busy and s.buffer != null and s.width == width and s.height == height) {
                return s;
            }
        }

        // 2. Otherwise pick the first idle slot (preferring an unallocated or already-free slot).
        var chosen: ?*Slot = null;
        for (&self.slots) |*s| {
            if (!s.busy) {
                chosen = s;
                break;
            }
        }

        // 3. Fallback if all slots are still marked busy by the compositor.
        const slot = chosen orelse blk: {
            for (&self.slots) |*s| {
                if (s.buffer != null and s.width == width and s.height == height) {
                    return s;
                }
            }
            break :blk &self.slots[0];
        };

        slot.destroy();

        const stride: i32 = width * 4;
        const size: usize = @intCast(@as(i64, stride) * @as(i64, height));

        const fd = c.memfd_create("zita-shm", c.MFD_CLOEXEC);
        if (fd < 0) return error.MemfdCreateFailed;
        defer _ = c.close(fd);

        if (c.ftruncate(fd, @intCast(size)) != 0) return error.FtruncateFailed;

        const mapped = c.mmap(null, size, c.PROT_READ | c.PROT_WRITE, c.MAP_SHARED, fd, 0);
        if (mapped == c.MAP_FAILED) return error.MmapFailed;
        const ptr: [*]u8 = @ptrCast(mapped);

        const pool = c.wl_shm_create_pool(shm, fd, @intCast(size)) orelse {
            _ = c.munmap(ptr, size);
            return error.ShmPoolFailed;
        };
        defer c.wl_shm_pool_destroy(pool);

        const wl_buf = c.wl_shm_pool_create_buffer(
            pool,
            0,
            width,
            height,
            stride,
            c.WL_SHM_FORMAT_ARGB8888,
        ) orelse {
            _ = c.munmap(ptr, size);
            return error.ShmBufferFailed;
        };

        const pix = c.pixman_image_create_bits(
            c.PIXMAN_a8r8g8b8,
            width,
            height,
            @ptrCast(@alignCast(ptr)),
            stride,
        ) orelse {
            c.wl_buffer_destroy(wl_buf);
            _ = c.munmap(ptr, size);
            return error.PixmanImageFailed;
        };

        slot.* = .{
            .buffer = wl_buf,
            .pix = pix,
            .data = ptr,
            .size = size,
            .width = width,
            .height = height,
            .stride = stride,
            .busy = false,
        };
        _ = c.wl_buffer_add_listener(wl_buf, &buffer_listener, slot);
        return slot;
    }
};
