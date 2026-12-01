//! JPEG XL through libjxl: 16-bit RGB in the colour space the file was
//! encoded from (its ICC profile; lossy files are converted back to it),
//! upright, greyscale spread to RGB.

const std = @import("std");

const codecs = @import("../codecs.zig");

const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("jxl/decode.h");
    @cInclude("jxl/encode.h");
    @cInclude("jxl/resizable_parallel_runner.h");
});

/// A decoder fed from the file a chunk at a time, as it asks.
const Session = struct {
    decoder: *c.JxlDecoder,
    runner: *anyopaque,
    file: *c.FILE,
    allocator: std.mem.Allocator,
    input: std.ArrayList(u8) = .empty,
    closed: bool = false,

    const chunk = 1 << 20;

    fn open(allocator: std.mem.Allocator, path: []const u8, events: c_int) !Session {
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        const file = c.fopen(path_z.ptr, "rb") orelse return error.FileNotFound;
        errdefer _ = c.fclose(file);
        const decoder = c.JxlDecoderCreate(null) orelse return error.OutOfMemory;
        errdefer c.JxlDecoderDestroy(decoder);
        const runner = c.JxlResizableParallelRunnerCreate(null) orelse return error.OutOfMemory;
        errdefer c.JxlResizableParallelRunnerDestroy(runner);
        if (c.JxlDecoderSetParallelRunner(decoder, c.JxlResizableParallelRunner, runner) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
        if (c.JxlDecoderSubscribeEvents(decoder, events) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
        return .{ .decoder = decoder, .runner = runner, .file = file, .allocator = allocator };
    }

    fn close(self: *Session) void {
        c.JxlDecoderDestroy(self.decoder);
        c.JxlResizableParallelRunnerDestroy(self.runner);
        _ = c.fclose(self.file);
        self.input.deinit(self.allocator);
    }

    /// The next event the decoder stops at, reading more of the file as it
    /// needs.
    fn next(self: *Session) !c.JxlDecoderStatus {
        while (true) {
            const status = c.JxlDecoderProcessInput(self.decoder);
            if (status == c.JXL_DEC_ERROR) return error.JxlDecodeFailed;
            if (status != c.JXL_DEC_NEED_MORE_INPUT) return status;
            if (self.closed) return error.JxlTruncated;
            // Keep what the decoder has not used, and add the next chunk.
            const unused = if (self.input.items.len == 0) 0 else c.JxlDecoderReleaseInput(self.decoder);
            std.mem.copyForwards(u8, self.input.items[0..unused], self.input.items[self.input.items.len - unused ..]);
            self.input.shrinkRetainingCapacity(unused);
            try self.input.ensureUnusedCapacity(self.allocator, chunk);
            const read = c.fread(self.input.unusedCapacitySlice().ptr, 1, chunk, self.file);
            self.input.items.len += read;
            if (c.JxlDecoderSetInput(self.decoder, self.input.items.ptr, self.input.items.len) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
            if (read < chunk) {
                c.JxlDecoderCloseInput(self.decoder);
                self.closed = true;
            }
        }
    }

    fn profile(self: *Session) !?[]u8 {
        var size: usize = 0;
        if (c.JxlDecoderGetICCProfileSize(self.decoder, c.JXL_COLOR_PROFILE_TARGET_DATA, &size) != c.JXL_DEC_SUCCESS) return null;
        const bytes = try self.allocator.alloc(u8, size);
        defer self.allocator.free(bytes);
        if (c.JxlDecoderGetColorAsICCProfile(self.decoder, c.JXL_COLOR_PROFILE_TARGET_DATA, bytes.ptr, size) != c.JXL_DEC_SUCCESS) return null;
        return codecs.rgbProfile(self.allocator, bytes);
    }
};

pub fn decode(allocator: std.mem.Allocator, path: []const u8) !codecs.Image {
    var session = try Session.open(allocator, path, c.JXL_DEC_BASIC_INFO | c.JXL_DEC_COLOR_ENCODING | c.JXL_DEC_FULL_IMAGE);
    defer session.close();
    var info: c.JxlBasicInfo = undefined;
    var format = c.JxlPixelFormat{ .num_channels = 3, .data_type = c.JXL_TYPE_UINT16, .endianness = c.JXL_NATIVE_ENDIAN, .@"align" = 0 };
    var samples: ?[]u16 = null;
    defer if (samples) |owned| allocator.free(owned);
    var encoding_value: codecs.Encoding = .{ .display = null };
    errdefer encoding_value.deinit(allocator);
    while (true) {
        const status = try session.next();
        if (status == c.JXL_DEC_BASIC_INFO) {
            if (c.JxlDecoderGetBasicInfo(session.decoder, &info) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
            format.num_channels = if (info.num_color_channels == 1) 1 else 3;
            c.JxlResizableParallelRunnerSetThreads(session.runner, c.JxlResizableParallelRunnerSuggestThreads(info.xsize, info.ysize));
        } else if (status == c.JXL_DEC_COLOR_ENCODING) {
            // A greyscale profile does not describe RGB: such files decode as
            // sRGB greys.
            if (format.num_channels == 3) encoding_value = .{ .display = try session.profile() };
        } else if (status == c.JXL_DEC_NEED_IMAGE_OUT_BUFFER) {
            var size: usize = 0;
            if (c.JxlDecoderImageOutBufferSize(session.decoder, &format, &size) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
            const buffer = try allocator.alloc(u16, size / 2);
            samples = buffer;
            if (c.JxlDecoderSetImageOutBuffer(session.decoder, &format, buffer.ptr, size) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
        } else if (status == c.JXL_DEC_FULL_IMAGE or status == c.JXL_DEC_SUCCESS) {
            break;
        }
    }
    const source = samples orelse return error.JxlDecodeFailed;
    const width: usize = info.xsize;
    const height: usize = info.ysize;
    // With its orientation applied, the image may have turned.
    const swapped = info.orientation >= c.JXL_ORIENT_TRANSPOSE;
    const out_width = if (swapped) height else width;
    const out_height = if (swapped) width else height;
    const pixels = if (format.num_channels == 3) blk: {
        samples = null;
        break :blk source;
    } else blk: {
        const pixels = try allocator.alloc(u16, out_width * out_height * 3);
        for (source[0 .. out_width * out_height], 0..) |value, i| @memset(pixels[i * 3 ..][0..3], value);
        break :blk pixels;
    };
    return .{
        .width = out_width,
        .height = out_height,
        .pixels = pixels,
        .encoding = encoding_value,
        .format = .jpeg_xl,
    };
}

pub fn encoding(allocator: std.mem.Allocator, path: []const u8) !codecs.Encoding {
    var session = try Session.open(allocator, path, c.JXL_DEC_BASIC_INFO | c.JXL_DEC_COLOR_ENCODING);
    defer session.close();
    var grey = false;
    while (true) {
        const status = try session.next();
        if (status == c.JXL_DEC_BASIC_INFO) {
            var info: c.JxlBasicInfo = undefined;
            if (c.JxlDecoderGetBasicInfo(session.decoder, &info) != c.JXL_DEC_SUCCESS) return error.JxlDecodeFailed;
            grey = info.num_color_channels == 1;
        } else if (status == c.JXL_DEC_COLOR_ENCODING) {
            return .{ .display = if (grey) null else try session.profile() };
        } else if (status == c.JXL_DEC_SUCCESS) {
            return .{ .display = null };
        }
    }
}

/// Writes 16-bit sRGB losslessly, stored turned by `orientation`: for tests.
fn writeTestJxl(allocator: std.mem.Allocator, path: []const u8, pixels: []const u16, width: u32, height: u32, orientation: c.JxlOrientation) !void {
    const encoder = c.JxlEncoderCreate(null) orelse return error.OutOfMemory;
    defer c.JxlEncoderDestroy(encoder);
    var info: c.JxlBasicInfo = undefined;
    c.JxlEncoderInitBasicInfo(&info);
    info.xsize = width;
    info.ysize = height;
    info.bits_per_sample = 16;
    info.num_color_channels = 3;
    info.uses_original_profile = c.JXL_TRUE;
    info.orientation = orientation;
    if (c.JxlEncoderSetBasicInfo(encoder, &info) != c.JXL_ENC_SUCCESS) return error.JxlEncodeFailed;
    var colour: c.JxlColorEncoding = undefined;
    c.JxlColorEncodingSetToSRGB(&colour, c.JXL_FALSE);
    if (c.JxlEncoderSetColorEncoding(encoder, &colour) != c.JXL_ENC_SUCCESS) return error.JxlEncodeFailed;
    const settings = c.JxlEncoderFrameSettingsCreate(encoder, null);
    if (c.JxlEncoderSetFrameLossless(settings, c.JXL_TRUE) != c.JXL_ENC_SUCCESS) return error.JxlEncodeFailed;
    const format = c.JxlPixelFormat{ .num_channels = 3, .data_type = c.JXL_TYPE_UINT16, .endianness = c.JXL_NATIVE_ENDIAN, .@"align" = 0 };
    if (c.JxlEncoderAddImageFrame(settings, &format, pixels.ptr, pixels.len * 2) != c.JXL_ENC_SUCCESS) return error.JxlEncodeFailed;
    c.JxlEncoderCloseInput(encoder);
    var out = try allocator.alloc(u8, 1 << 16);
    defer allocator.free(out);
    var used: usize = 0;
    while (true) {
        var next: [*c]u8 = out.ptr + used;
        var available: usize = out.len - used;
        const status = c.JxlEncoderProcessOutput(encoder, &next, &available);
        used = out.len - available;
        if (status == c.JXL_ENC_SUCCESS) break;
        if (status != c.JXL_ENC_NEED_MORE_OUTPUT) return error.JxlEncodeFailed;
        out = try allocator.realloc(out, out.len * 2);
    }
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const file = c.fopen(path_z.ptr, "wb") orelse return error.FileNotFound;
    defer _ = c.fclose(file);
    if (c.fwrite(out.ptr, 1, used, file) != used) return error.WriteFailed;
}

test "a JPEG XL decodes losslessly, upright, with its profile" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/photo.jxl", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    // 3 x 2, stored turned a quarter clockwise.
    const stored = [_]u16{
        1000, 2000, 3000, 4000,  5000,  6000,  7000,  8000,  9000,
        100,  200,  300,  400,   500,   600,   700,   800,   900,
    };
    try writeTestJxl(allocator, path, &stored, 3, 2, c.JXL_ORIENT_ROTATE_90_CW);
    const image = try decode(allocator, path);
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), image.width);
    try std.testing.expectEqual(@as(usize, 3), image.height);
    // Turned upright, the stored bottom-left pixel is the top left.
    try std.testing.expectEqualSlices(u16, &.{ 100, 200, 300, 1000, 2000, 3000 }, image.pixels[0..6]);
    try std.testing.expectEqualSlices(u16, &.{ 700, 800, 900, 7000, 8000, 9000 }, image.pixels[12..18]);
    try std.testing.expect(image.encoding.display != null);
    const header = try encoding(allocator, path);
    defer header.deinit(allocator);
    try std.testing.expectEqualSlices(u8, image.encoding.display.?, header.display.?);
}
