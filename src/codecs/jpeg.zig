//! JPEG through libjpeg-turbo (`jpeg.c`): RGB or greyscale, its ICC
//! profile, its EXIF orientation applied, its JFIF resolution, and decoded
//! smaller by DCT scaling when a preview will do.

const std = @import("std");

const codecs = @import("../codecs.zig");

const Decoded = extern struct {
    rgb: ?[*]u8,
    width: c_int,
    height: c_int,
    icc: ?[*]u8,
    icc_len: c_uint,
    exif: ?[*]u8,
    exif_len: c_uint,
    density_unit: c_int,
    x_density: c_int,

    fn free(self: *Decoded) void {
        std.c.free(self.rgb);
        std.c.free(self.icc);
        std.c.free(self.exif);
    }
};

extern fn cerealgrain_codec_jpeg_decode(path: [*:0]const u8, long_side: c_int, header_only: c_int, out: *Decoded) c_int;
extern fn cerealgrain_codec_jpeg_write(path: [*:0]const u8, rgb: [*]const u8, width: c_int, height: c_int, icc: ?[*]const u8, icc_len: c_uint, exif: ?[*]const u8, exif_len: c_uint) c_int;

fn read(allocator: std.mem.Allocator, path: []const u8, long_side: ?usize, header_only: bool) !Decoded {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    var decoded: Decoded = undefined;
    const wanted: c_int = @intCast(@min(long_side orelse 0, std.math.maxInt(c_int)));
    return switch (cerealgrain_codec_jpeg_decode(path_z.ptr, wanted, @intFromBool(header_only), &decoded)) {
        0 => decoded,
        -1 => error.FileNotFound,
        -3 => error.UnsupportedImageLayout,
        -4 => error.OutOfMemory,
        else => error.JpegDecodeFailed,
    };
}

pub fn decode(allocator: std.mem.Allocator, path: []const u8, options: codecs.Options) !codecs.Image {
    var decoded = try read(allocator, path, options.long_side, false);
    defer decoded.free();
    var width: usize = @intCast(decoded.width);
    var height: usize = @intCast(decoded.height);
    var pixels = try codecs.spread8(allocator, decoded.rgb.?[0 .. width * height * 3], 3);
    errdefer allocator.free(pixels);
    try codecs.applyOrientation(allocator, &pixels, &width, &height, orientation(exifBytes(decoded)));
    const encoding_value = try encodingFrom(allocator, decoded);
    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
        .encoding = encoding_value,
        .dpi = switch (decoded.density_unit) {
            1 => if (decoded.x_density > 1) @intCast(decoded.x_density) else null,
            2 => if (decoded.x_density > 1) @intFromFloat(@round(@as(f64, @floatFromInt(decoded.x_density)) * 2.54)) else null,
            else => null,
        },
        .format = .jpeg,
    };
}

pub fn encoding(allocator: std.mem.Allocator, path: []const u8) !codecs.Encoding {
    var decoded = try read(allocator, path, null, true);
    defer decoded.free();
    return encodingFrom(allocator, decoded);
}

fn encodingFrom(allocator: std.mem.Allocator, decoded: Decoded) !codecs.Encoding {
    const bytes = decoded.icc orelse return .{ .display = null };
    return .{ .display = try codecs.rgbProfile(allocator, bytes[0..decoded.icc_len]) };
}

fn exifBytes(decoded: Decoded) []const u8 {
    const bytes = decoded.exif orelse return &.{};
    return bytes[0..decoded.exif_len];
}

/// The orientation (EXIF tag 0x0112) in the first IFD of an EXIF block (the
/// TIFF structure after "Exif\0\0"); 1, upright, when it has none.
fn orientation(exif: []const u8) u16 {
    if (exif.len < 8) return 1;
    const endian: std.builtin.Endian = if (std.mem.eql(u8, exif[0..2], "II")) .little else if (std.mem.eql(u8, exif[0..2], "MM")) .big else return 1;
    const ifd = std.mem.readInt(u32, exif[4..8], endian);
    if (ifd > exif.len -| 2) return 1;
    const count = std.mem.readInt(u16, exif[ifd..][0..2], endian);
    for (0..count) |i| {
        const at = ifd + 2 + i * 12;
        if (at + 12 > exif.len) return 1;
        if (std.mem.readInt(u16, exif[at..][0..2], endian) != 0x0112) continue;
        const value = std.mem.readInt(u16, exif[at + 8 ..][0..2], endian);
        return if (value >= 1 and value <= 8) value else 1;
    }
    return 1;
}

/// A minimal big-endian EXIF block holding only an orientation.
fn exifWithOrientation(value: u16) [26]u8 {
    var exif: [26]u8 = undefined;
    @memcpy(exif[0..4], "MM\x00\x2a");
    std.mem.writeInt(u32, exif[4..8], 8, .big);
    std.mem.writeInt(u16, exif[8..10], 1, .big);
    std.mem.writeInt(u16, exif[10..12], 0x0112, .big);
    std.mem.writeInt(u16, exif[12..14], 3, .big);
    std.mem.writeInt(u32, exif[14..18], 1, .big);
    std.mem.writeInt(u16, exif[18..20], value, .big);
    std.mem.writeInt(u16, exif[20..22], 0, .big);
    std.mem.writeInt(u32, exif[22..26], 0, .big);
    return exif;
}

fn writeTestJpeg(allocator: std.mem.Allocator, path: []const u8, rgb: []const u8, width: usize, height: usize, icc: ?[]const u8, exif: ?[]const u8) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const status = cerealgrain_codec_jpeg_write(
        path_z.ptr,
        rgb.ptr,
        @intCast(width),
        @intCast(height),
        if (icc) |bytes| bytes.ptr else null,
        if (icc) |bytes| @intCast(bytes.len) else 0,
        if (exif) |bytes| bytes.ptr else null,
        if (exif) |bytes| @intCast(bytes.len) else 0,
    );
    if (status != 0) return error.JpegWriteFailed;
}

test "the orientation is read from either byte order" {
    var exif = exifWithOrientation(6);
    try std.testing.expectEqual(@as(u16, 6), orientation(&exif));
    try std.testing.expectEqual(@as(u16, 1), orientation(""));
    try std.testing.expectEqual(@as(u16, 1), orientation("garbage!"));
    // Little-endian, the same entry.
    var little: [26]u8 = undefined;
    @memcpy(little[0..4], "II\x2a\x00");
    std.mem.writeInt(u32, little[4..8], 8, .little);
    std.mem.writeInt(u16, little[8..10], 1, .little);
    std.mem.writeInt(u16, little[10..12], 0x0112, .little);
    std.mem.writeInt(u16, little[12..14], 3, .little);
    std.mem.writeInt(u32, little[14..18], 1, .little);
    std.mem.writeInt(u32, little[18..22], 8, .little);
    std.mem.writeInt(u32, little[22..26], 0, .little);
    try std.testing.expectEqual(@as(u16, 8), orientation(&little));
}

test "a JPEG decodes with its profile and orientation, and smaller on request" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/photo.jpg", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    // 64 x 32: the left half red, the right half blue.
    const width = 64;
    const height = 32;
    var rgb: [width * height * 3]u8 = undefined;
    for (0..height) |y| for (0..width) |x| {
        const pixel = rgb[(y * width + x) * 3 ..][0..3];
        pixel.* = if (x < width / 2) .{ 220, 20, 20 } else .{ 20, 20, 220 };
    };
    // Any RGB profile will do; a made-up 128-byte header marks one.
    var profile = [_]u8{0} ** 128;
    @memcpy(profile[16..20], "RGB ");
    const exif = exifWithOrientation(6);
    try writeTestJpeg(allocator, path, &rgb, width, height, &profile, &exif);

    const image = try decode(allocator, path, .{});
    defer image.deinit(allocator);
    // Turned upright: 32 x 64, red on top.
    try std.testing.expectEqual(@as(usize, 32), image.width);
    try std.testing.expectEqual(@as(usize, 64), image.height);
    try std.testing.expect(image.pixels[0] > 50000 and image.pixels[2] < 15000);
    const last = image.pixels[image.pixels.len - 3 ..];
    try std.testing.expect(last[2] > 50000 and last[0] < 15000);
    try std.testing.expectEqualSlices(u8, &profile, image.encoding.display.?);
    try std.testing.expectEqual(codecs.Format.jpeg, image.format);

    const header = try encoding(allocator, path);
    defer header.deinit(allocator);
    try std.testing.expectEqualSlices(u8, &profile, header.display.?);

    // A quarter will do for a long side of 16.
    const small = try decode(allocator, path, .{ .long_side = 16 });
    defer small.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 8), small.width);
    try std.testing.expectEqual(@as(usize, 16), small.height);
}
