//! TIFF through libtiff (`../tiff.zig`, which the scanner and exports use
//! too): 8- or 16-bit RGB or greyscale, with its ICC profile and resolution.

const std = @import("std");

const codecs = @import("../codecs.zig");
const tiff = @import("../tiff.zig");

pub fn decode(allocator: std.mem.Allocator, path: []const u8) !codecs.Image {
    const page = try tiff.loadRgbPage(allocator, path);
    defer page.deinit(allocator);
    const channels: usize = page.samples_per_pixel;
    if ((channels != 1 and channels != 3) or (page.bits_per_sample != 8 and page.bits_per_sample != 16)) return error.UnsupportedImageLayout;
    const count = @as(usize, page.width) * page.height;
    const pixels = if (page.bits_per_sample == 8) try codecs.spread8(allocator, page.data[0 .. count * channels], channels) else blk: {
        const samples = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(page.data[0 .. count * channels * 2])));
        const pixels = try allocator.alloc(u16, count * 3);
        if (channels == 3) {
            @memcpy(pixels, samples);
        } else {
            for (samples, 0..) |value, i| @memset(pixels[i * 3 ..][0..3], value);
        }
        break :blk pixels;
    };
    errdefer allocator.free(pixels);
    return .{
        .width = page.width,
        .height = page.height,
        .pixels = pixels,
        .encoding = try encoding(allocator, path),
        .dpi = try tiff.readDpi(allocator, path),
        .format = .tiff,
    };
}

pub fn encoding(allocator: std.mem.Allocator, path: []const u8) !codecs.Encoding {
    const profile = try tiff.readIccProfile(allocator, path) orelse return .{ .display = null };
    defer allocator.free(profile);
    return .{ .display = try codecs.rgbProfile(allocator, profile) };
}

test "a greyscale TIFF decodes to grey RGB" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/grey.tif", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    const samples = [_]u8{ 0, 128, 255, 7 };
    try tiff.writeImage(allocator, path, .{ .width = 2, .height = 2, .samples_per_pixel = 1, .bits_per_sample = 8, .data = &samples }, .{});
    const image = try decode(allocator, path);
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), image.width);
    try std.testing.expectEqualSlices(u16, &.{ 128 * 257, 128 * 257, 128 * 257 }, image.pixels[3..6]);
    try std.testing.expect(image.encoding.display == null);
}
