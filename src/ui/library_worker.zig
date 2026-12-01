//! The Library's background reader. For each scan of the open roll or
//! folder it finds the frames (hand-placed, else detected as the Strip view
//! detects them), the Dmin of the rebate, and a small copy of the strip for
//! thumbnails. The scan is read a band of rows at a time, never whole, and
//! what detection found is kept in a disk cache, so reopening the Library
//! reads nothing but the hand framing.

const std = @import("std");

const codecs = @import("../codecs.zig");
const processing_export = @import("../processing/export.zig");
const processing_frames = @import("../processing/frames.zig");
const quick_preview = @import("../processing/quick_preview.zig");
const workflow = @import("../processing/workflow.zig");
const roll = @import("../roll.zig");
const state = @import("state.zig");

/// The small copy's long side, in pixels: a 35mm frame of a strip of six
/// comes out about 300 pixels long.
pub const small_long_side = 2048;

/// What detection takes from the Strip view's settings.
pub const DetectSettings = struct {
    /// One of the Strip view's format names, which are static.
    format: ?[]const u8 = null,
    n_frames: ?usize = null,
    exact_aspect: bool = false,
    scale_percent: f64 = 0.0,
    rotation: i32 = 0,
    preview_size: i64 = 8192,
    /// Digital positives: each file one frame, whole, nothing detected.
    positive: bool = false,

    fn options(self: DetectSettings) workflow.AutoDetectOptions {
        return .{ .format = self.format, .n_frames = self.n_frames, .exact_aspect = self.exact_aspect };
    }

    fn hash(self: DetectSettings, hasher: *std.hash.Wyhash) void {
        hasher.update(self.format orelse "");
        const n_frames: usize = self.n_frames orelse 0;
        hasher.update(std.mem.asBytes(&n_frames));
        hasher.update(std.mem.asBytes(&self.exact_aspect));
        hasher.update(std.mem.asBytes(&self.scale_percent));
        hasher.update(std.mem.asBytes(&self.rotation));
        hasher.update(std.mem.asBytes(&self.preview_size));
        hasher.update(std.mem.asBytes(&self.positive));
    }
};

pub const StripData = struct {
    full_width: usize,
    full_height: usize,
    dpi: ?u32,
    has_ir: bool,
    /// 16-bit RGB, `small_scale` of the scan's size.
    small: []u16,
    small_width: usize,
    small_height: usize,
    small_scale: f64,
    /// In the scan's pixels, angles in degrees, as exports take them.
    frames: []processing_export.FrameRect,
    hand_framed: bool,
    dmin: ?[3]f64,
    /// How a positive's pixels relate to light (owned).
    encoding: codecs.Encoding = .{ .display = null },

    pub fn deinit(self: StripData, allocator: std.mem.Allocator) void {
        allocator.free(self.small);
        allocator.free(self.frames);
        self.encoding.deinit(allocator);
    }

    /// Frame `index`'s rectangle in the small copy's pixels.
    pub fn smallRect(self: *const StripData, index: usize) processing_export.FrameRect {
        var rect = self.frames[index];
        rect.cx *= self.small_scale;
        rect.cy *= self.small_scale;
        rect.w *= self.small_scale;
        rect.h *= self.small_scale;
        return rect;
    }
};

pub const Job = struct {
    id: usize,
    path: []u8,
    settings: DetectSettings,
};

pub const Done = struct {
    id: usize,
    data: ?StripData,
    err: ?anyerror,
};

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Where detection's findings are kept; null keeps nothing.
    cache_dir: ?[]const u8,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    done: std.ArrayList(Done) = .empty,
    closing: bool = false,
    thread: ?std.Thread = null,
    /// The scan being read, for the UI; under `mutex`.
    current_buffer: [std.fs.max_path_bytes]u8 = undefined,
    current_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, cache_dir: ?[]const u8) Worker {
        return .{ .allocator = allocator, .io = io, .cache_dir = cache_dir };
    }

    /// Stops after the scan being read, dropping the rest.
    pub fn deinit(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |thread| thread.join();
        self.thread = null;
        self.dropQueued();
        for (self.done.items) |done| if (done.data) |data| data.deinit(self.allocator);
        self.queue.deinit(self.allocator);
        self.done.deinit(self.allocator);
    }

    pub fn enqueue(self: *Worker, id: usize, path: []const u8, settings: DetectSettings) !void {
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.queue.append(self.allocator, .{ .id = id, .path = owned, .settings = settings });
        if (self.thread == null) self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        self.condition.signal(self.io);
    }

    /// Drops the scans not yet started.
    pub fn dropQueued(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.queue.items) |job| self.allocator.free(job.path);
        self.queue.clearRetainingCapacity();
    }

    /// The scans read since the last call; the caller owns their data.
    pub fn take(self: *Worker, out: *std.ArrayList(Done)) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try out.appendSlice(self.allocator, self.done.items);
        self.done.clearRetainingCapacity();
    }

    /// The scan being read and how many wait, or null when idle.
    pub fn status(self: *Worker, buffer: []u8) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.current_len == 0) return null;
        const name = std.fs.path.basename(self.current_buffer[0..self.current_len]);
        if (self.queue.items.len == 0) return std.fmt.bufPrint(buffer, "Reading {s}", .{name}) catch null;
        return std.fmt.bufPrint(buffer, "Reading {s}, {d} more", .{ name, self.queue.items.len }) catch null;
    }

    fn threadMain(self: *Worker) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            while (self.queue.items.len == 0 and !self.closing) self.condition.waitUncancelable(self.io, &self.mutex);
            if (self.closing) {
                self.mutex.unlock(self.io);
                return;
            }
            const job = self.queue.orderedRemove(0);
            self.current_len = @min(job.path.len, self.current_buffer.len);
            @memcpy(self.current_buffer[0..self.current_len], job.path[0..self.current_len]);
            self.mutex.unlock(self.io);

            var result = Done{ .id = job.id, .data = null, .err = null };
            if (readStrip(self.allocator, self.io, self.cache_dir, job.path, job.settings)) |data| {
                result.data = data;
            } else |err| {
                result.err = err;
            }
            self.allocator.free(job.path);

            self.mutex.lockUncancelable(self.io);
            self.current_len = 0;
            self.done.append(self.allocator, result) catch {
                if (result.data) |data| data.deinit(self.allocator);
            };
            self.mutex.unlock(self.io);
        }
    }
};

/// What detection found in a scan, as cached.
const Detected = struct {
    full_width: usize,
    full_height: usize,
    dpi: ?u32,
    has_ir: bool,
    small: []u16,
    small_width: usize,
    small_height: usize,
    small_scale: f64,
    frames: []processing_export.FrameRect,
    rebate: ?processing_frames.RebateOriginRect,
    dmin: ?[3]f64,

    fn deinit(self: Detected, allocator: std.mem.Allocator) void {
        allocator.free(self.small);
        allocator.free(self.frames);
    }
};

pub fn readStrip(allocator: std.mem.Allocator, io: std.Io, cache_dir: ?[]const u8, path: []const u8, settings: DetectSettings) !StripData {
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(path);
    hasher.update(std.mem.asBytes(&stat.size));
    hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    settings.hash(&hasher);
    const stamp = hasher.final();

    const detected = blk: {
        if (cache_dir) |dir| {
            if (readCache(allocator, io, dir, path, stamp)) |cached| break :blk cached else |_| {}
        }
        const fresh = try detect(allocator, path, settings);
        if (cache_dir) |dir| writeCache(allocator, io, dir, path, stamp, fresh) catch {};
        break :blk fresh;
    };
    errdefer detected.deinit(allocator);
    if (settings.positive) {
        return .{
            .full_width = detected.full_width,
            .full_height = detected.full_height,
            .dpi = detected.dpi,
            .has_ir = false,
            .small = detected.small,
            .small_width = detected.small_width,
            .small_height = detected.small_height,
            .small_scale = detected.small_scale,
            .frames = detected.frames,
            .hand_framed = false,
            .dmin = null,
            .encoding = codecs.encodingOf(allocator, path) catch .{ .display = null },
        };
    }

    const framing = try roll.loadFramingFile(allocator, io, path);
    defer if (framing) |owned| owned.deinit(allocator);
    var frames = detected.frames;
    var dmin = detected.dmin;
    if (framing) |owned| {
        allocator.free(detected.frames);
        frames = try allocator.dupe(processing_export.FrameRect, owned.frames);
        if (owned.rebate) |rebate| dmin = workflow.rebateDminFromRows(allocator, path, rebate) catch detected.dmin;
    }
    return .{
        .full_width = detected.full_width,
        .full_height = detected.full_height,
        .dpi = detected.dpi,
        .has_ir = detected.has_ir,
        .small = detected.small,
        .small_width = detected.small_width,
        .small_height = detected.small_height,
        .small_scale = detected.small_scale,
        .frames = frames,
        .hand_framed = framing != null,
        .dmin = dmin,
    };
}

fn detect(allocator: std.mem.Allocator, path: []const u8, settings: DetectSettings) !Detected {
    const preview = if (settings.positive)
        try workflow.loadPositivePreview(allocator, path, settings.preview_size)
    else
        try workflow.streamQuickPreview(allocator, path, settings.preview_size);
    defer preview.deinit(allocator);
    const scale = preview.info.preview_scale;

    var frames: []processing_export.FrameRect = &.{};
    var rebate: ?processing_frames.RebateOriginRect = null;
    if (settings.positive) {
        frames = try allocator.alloc(processing_export.FrameRect, 1);
        const w: f64 = @floatFromInt(preview.info.width);
        const h: f64 = @floatFromInt(preview.info.height);
        frames[0] = .{ .cx = w / 2.0, .cy = h / 2.0, .w = w, .h = h };
    } else if (workflow.autoDetectPreview(allocator, preview, settings.options())) |found| {
        var result = found;
        defer result.deinit(allocator);
        frames = try allocator.alloc(processing_export.FrameRect, result.frames.len);
        const grow = 1.0 + settings.scale_percent / 100.0;
        for (result.frames, frames) |frame, *out| {
            // As the Strip view places them, then in the scan's pixels.
            const selection = state.selectionFromDetectedFrame(frame, grow, settings.rotation);
            out.* = .{
                .cx = (selection.x + selection.w / 2.0) / scale,
                .cy = (selection.y + selection.h / 2.0) / scale,
                .w = selection.w / scale,
                .h = selection.h / scale,
                .angle = selection.angle * 180.0 / std.math.pi,
                .rotation = selection.rotation,
            };
        }
        if (result.rebate) |found_rebate| rebate = workflow.fullResolutionRebate(found_rebate, scale) catch null;
    } else |_| {}
    errdefer allocator.free(frames);
    const dmin: ?[3]f64 = if (rebate) |rect| workflow.rebateDminFromRows(allocator, path, rect) catch null else null;

    // The small copy, scaled down from the preview by area.
    const long = @max(preview.preview_width, preview.preview_height);
    const shrink = @min(1.0, @as(f64, small_long_side) / @as(f64, @floatFromInt(long)));
    const small_width: usize = @max(1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(preview.preview_width)) * shrink)));
    const small_height: usize = @max(1, @as(usize, @intFromFloat(@as(f64, @floatFromInt(preview.preview_height)) * shrink)));
    const small = try allocator.alloc(u16, small_width * small_height * 3);
    errdefer allocator.free(small);
    try quick_preview.resizeArea(u16, allocator, preview.preview_raw, preview.preview_width, preview.preview_height, 3, small, small_width, small_height);
    return .{
        .full_width = preview.info.width,
        .full_height = preview.info.height,
        .dpi = preview.info.dpi,
        .has_ir = preview.info.has_ir,
        .small = small,
        .small_width = small_width,
        .small_height = small_height,
        .small_scale = scale * @as(f64, @floatFromInt(small_width)) / @as(f64, @floatFromInt(preview.preview_width)),
        .frames = frames,
        .rebate = rebate,
        .dmin = dmin,
    };
}

const cache_magic = "CGLIB001";

const CacheHeader = extern struct {
    magic: [8]u8,
    stamp: u64,
    full_width: u64,
    full_height: u64,
    dpi: u32,
    has_ir: u32,
    small_width: u64,
    small_height: u64,
    small_scale: f64,
    frame_count: u64,
    has_rebate: u32,
    has_dmin: u32,
    rebate: [5]f64,
    dmin: [3]f64,
};

const CachedFrame = extern struct {
    cx: f64,
    cy: f64,
    w: f64,
    h: f64,
    angle: f64,
    rotation: i64,
};

fn cachePath(allocator: std.mem.Allocator, dir: []const u8, path: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{s}/{x:0>16}.strip", .{ dir, std.hash.Wyhash.hash(0, path) });
}

fn writeCache(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, path: []const u8, stamp: u64, detected: Detected) !void {
    try std.Io.Dir.cwd().createDirPath(io, dir);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    const rebate = detected.rebate orelse processing_frames.RebateOriginRect{ .x = 0, .y = 0, .w = 0, .h = 0 };
    const header = CacheHeader{
        .magic = cache_magic.*,
        .stamp = stamp,
        .full_width = detected.full_width,
        .full_height = detected.full_height,
        .dpi = detected.dpi orelse 0,
        .has_ir = @intFromBool(detected.has_ir),
        .small_width = detected.small_width,
        .small_height = detected.small_height,
        .small_scale = detected.small_scale,
        .frame_count = detected.frames.len,
        .has_rebate = @intFromBool(detected.rebate != null),
        .has_dmin = @intFromBool(detected.dmin != null),
        .rebate = .{ rebate.x, rebate.y, rebate.w, rebate.h, rebate.angle },
        .dmin = detected.dmin orelse .{ 0, 0, 0 },
    };
    try out.appendSlice(allocator, std.mem.asBytes(&header));
    for (detected.frames) |frame| {
        const cached = CachedFrame{ .cx = frame.cx, .cy = frame.cy, .w = frame.w, .h = frame.h, .angle = frame.angle, .rotation = frame.rotation };
        try out.appendSlice(allocator, std.mem.asBytes(&cached));
    }
    try out.appendSlice(allocator, std.mem.sliceAsBytes(detected.small));
    const file_path = try cachePath(allocator, dir, path);
    defer allocator.free(file_path);
    // Written beside, then renamed, so a reader never sees half a file.
    const partial = try std.fmt.allocPrint(allocator, "{s}.partial", .{file_path});
    defer allocator.free(partial);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = partial, .data = out.items });
    try std.Io.Dir.rename(std.Io.Dir.cwd(), partial, std.Io.Dir.cwd(), file_path, io);
}

fn readCache(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, path: []const u8, stamp: u64) !Detected {
    const file_path = try cachePath(allocator, dir, path);
    defer allocator.free(file_path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(256 << 20));
    defer allocator.free(bytes);
    if (bytes.len < @sizeOf(CacheHeader)) return error.CacheMiss;
    var header: CacheHeader = undefined;
    @memcpy(std.mem.asBytes(&header), bytes[0..@sizeOf(CacheHeader)]);
    if (!std.mem.eql(u8, &header.magic, cache_magic) or header.stamp != stamp) return error.CacheMiss;
    const frame_count: usize = @intCast(header.frame_count);
    const pixel_samples: usize = @intCast(header.small_width * header.small_height * 3);
    const frames_start = @sizeOf(CacheHeader);
    const pixels_start = frames_start + frame_count * @sizeOf(CachedFrame);
    if (bytes.len != pixels_start + pixel_samples * 2) return error.CacheMiss;
    const frames = try allocator.alloc(processing_export.FrameRect, frame_count);
    errdefer allocator.free(frames);
    for (frames, 0..) |*frame, index| {
        var cached: CachedFrame = undefined;
        @memcpy(std.mem.asBytes(&cached), bytes[frames_start + index * @sizeOf(CachedFrame) ..][0..@sizeOf(CachedFrame)]);
        frame.* = .{ .cx = cached.cx, .cy = cached.cy, .w = cached.w, .h = cached.h, .angle = cached.angle, .rotation = @intCast(cached.rotation) };
    }
    const small = try allocator.alloc(u16, pixel_samples);
    @memcpy(std.mem.sliceAsBytes(small), bytes[pixels_start..]);
    return .{
        .full_width = @intCast(header.full_width),
        .full_height = @intCast(header.full_height),
        .dpi = if (header.dpi == 0) null else header.dpi,
        .has_ir = header.has_ir != 0,
        .small = small,
        .small_width = @intCast(header.small_width),
        .small_height = @intCast(header.small_height),
        .small_scale = header.small_scale,
        .frames = frames,
        .rebate = if (header.has_rebate != 0) .{ .x = header.rebate[0], .y = header.rebate[1], .w = header.rebate[2], .h = header.rebate[3], .angle = header.rebate[4] } else null,
        .dmin = if (header.has_dmin != 0) header.dmin else null,
    };
}

test "a strip read once comes back from the cache the same" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/cache", .{tmp.sub_path[0..]});
    defer allocator.free(cache_dir);
    const path = "test/fixtures/tiff/rgb-thumb-ir.tiff";
    const first = try readStrip(allocator, io, cache_dir, path, .{ .format = "35mm" });
    defer first.deinit(allocator);
    const cached_path = try cachePath(allocator, cache_dir, path);
    defer allocator.free(cached_path);
    _ = try std.Io.Dir.cwd().statFile(io, cached_path, .{});
    const second = try readStrip(allocator, io, cache_dir, path, .{ .format = "35mm" });
    defer second.deinit(allocator);
    try std.testing.expectEqualSlices(u16, first.small, second.small);
    try std.testing.expectEqualSlices(processing_export.FrameRect, first.frames, second.frames);
    try std.testing.expectEqual(first.small_scale, second.small_scale);
    // Other settings are another detection.
    const other = try readStrip(allocator, io, null, path, .{ .format = "6x7" });
    defer other.deinit(allocator);
}
