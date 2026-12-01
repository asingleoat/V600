//! Exports digital positives in the background, one at a time: each with
//! the render settings worked out when it was queued, written to its own
//! path, and printed afterwards when asked.

const std = @import("std");

const positive = @import("../processing/positive.zig");
const render = @import("../processing/render.zig");
const print_order = @import("print_order.zig");

pub const Job = struct {
    input: []u8,
    output: []u8,
    options: render.RenderToDisplayOptions,
    print: ?print_order.PrintOrder = null,
};

pub const Worker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    queue: std.ArrayList(Job) = .empty,
    closing: bool = false,
    thread: ?std.Thread = null,
    /// What happened last, for the status line; under `mutex`.
    message_buffer: [320]u8 = undefined,
    message_len: usize = 0,
    /// Bumped as each export finishes, so the UI notices.
    finished: usize = 0,
    current_buffer: [std.fs.max_path_bytes]u8 = undefined,
    current_len: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Worker {
        return .{ .allocator = allocator, .io = io };
    }

    /// Finishes the export in progress and drops the rest.
    pub fn deinit(self: *Worker) void {
        self.mutex.lockUncancelable(self.io);
        self.closing = true;
        self.condition.signal(self.io);
        self.mutex.unlock(self.io);
        if (self.thread) |thread| thread.join();
        for (self.queue.items) |job| self.freeJob(job);
        self.queue.deinit(self.allocator);
    }

    pub fn enqueue(self: *Worker, input: []const u8, output: []const u8, options: render.RenderToDisplayOptions, print: ?print_order.PrintOrder) !void {
        const owned_input = try self.allocator.dupe(u8, input);
        errdefer self.allocator.free(owned_input);
        const owned_output = try self.allocator.dupe(u8, output);
        errdefer self.allocator.free(owned_output);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try self.queue.append(self.allocator, .{ .input = owned_input, .output = owned_output, .options = options, .print = print });
        if (self.thread == null) self.thread = try std.Thread.spawn(.{}, threadMain, .{self});
        self.condition.signal(self.io);
    }

    /// The file exporting and how many wait, or null when idle.
    pub fn status(self: *Worker, buffer: []u8) ?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.current_len == 0) return null;
        const name = std.fs.path.basename(self.current_buffer[0..self.current_len]);
        if (self.queue.items.len == 0) return std.fmt.bufPrint(buffer, "Exporting {s}", .{name}) catch null;
        return std.fmt.bufPrint(buffer, "Exporting {s}, {d} more", .{ name, self.queue.items.len }) catch null;
    }

    pub fn isBusy(self: *Worker) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.current_len != 0 or self.queue.items.len != 0;
    }

    /// The last export's outcome, copied into `buffer`, with the count of
    /// exports finished so far.
    pub fn lastMessage(self: *Worker, buffer: []u8) struct { text: []const u8, finished: usize } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const len = @min(self.message_len, buffer.len);
        @memcpy(buffer[0..len], self.message_buffer[0..len]);
        return .{ .text = buffer[0..len], .finished = self.finished };
    }

    fn freeJob(self: *Worker, job: Job) void {
        self.allocator.free(job.input);
        self.allocator.free(job.output);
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
            self.current_len = @min(job.input.len, self.current_buffer.len);
            @memcpy(self.current_buffer[0..self.current_len], job.input[0..self.current_len]);
            self.mutex.unlock(self.io);

            var message_buffer: [320]u8 = undefined;
            const message = self.run(job, &message_buffer);
            self.freeJob(job);

            self.mutex.lockUncancelable(self.io);
            self.current_len = 0;
            self.message_len = @min(message.len, self.message_buffer.len);
            @memcpy(self.message_buffer[0..self.message_len], message[0..self.message_len]);
            self.finished += 1;
            self.mutex.unlock(self.io);
        }
    }

    fn run(self: *Worker, job: Job, buffer: []u8) []const u8 {
        if (std.fs.path.dirname(job.output)) |dir| std.Io.Dir.cwd().createDirPath(self.io, dir) catch {};
        positive.exportPositive(self.allocator, job.input, job.output, job.options) catch |err| {
            return std.fmt.bufPrint(buffer, "Could not export {s}: {s}", .{ std.fs.path.basename(job.input), @errorName(err) }) catch "Could not export";
        };
        if (job.print) |*order| {
            const id = print_order.run(self.allocator, self.io, order, job.output) catch |err| {
                return std.fmt.bufPrint(buffer, "Exported {s}; could not print it: {s}", .{ job.output, @errorName(err) }) catch "Could not print";
            };
            return std.fmt.bufPrint(buffer, "Exported {s} and sent it to the printer (job {d})", .{ job.output, id }) catch "Printing";
        }
        return std.fmt.bufPrint(buffer, "Exported {s}", .{job.output}) catch "Exported";
    }
};

test "a positive export is queued, written, and reported" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const input = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/photo.tif", .{tmp.sub_path[0..]});
    defer allocator.free(input);
    const output = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/out/photo.tif", .{tmp.sub_path[0..]});
    defer allocator.free(output);
    var pixels: [8 * 6 * 3]u8 = undefined;
    for (&pixels, 0..) |*value, i| value.* = @intCast(i % 256);
    try @import("../tiff.zig").writeImage(allocator, input, .{ .width = 8, .height = 6, .samples_per_pixel = 3, .bits_per_sample = 8, .data = &pixels }, .{});
    var worker = Worker.init(allocator, io);
    defer worker.deinit();
    try worker.enqueue(input, output, .{ .primaries = .srgb }, null);
    var buffer: [320]u8 = undefined;
    var waited: usize = 0;
    while (worker.lastMessage(&buffer).finished == 0) : (waited += 1) {
        if (waited > 2000) return error.Timeout;
        try std.Io.sleep(io, .fromMilliseconds(5), .awake);
    }
    try std.testing.expect(std.mem.startsWith(u8, worker.lastMessage(&buffer).text, "Exported "));
    _ = try std.Io.Dir.cwd().statFile(io, output, .{});
}
