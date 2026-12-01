//! Camera raws (Sony ARW, DNG, and the rest LibRaw reads) through LibRaw
//! (`raw.c`): scene-linear light in Rec. 2020 primaries, in the camera's
//! white balance, 65535 at the sensor's clipping point, upright; decoded at
//! half size when a preview will do.

const std = @import("std");

const codecs = @import("../codecs.zig");

const Decoded = extern struct {
    image: ?*anyopaque,
    pixels: ?[*]const u16,
    width: c_int,
    height: c_int,
    colors: c_int,
    @"error": c_int,
};

extern fn cerealgrain_codec_raw_decode(path: [*:0]const u8, long_side: c_int, output_color: c_int, out: *Decoded) c_int;
extern fn cerealgrain_codec_raw_free(decoded: *Decoded) void;
extern fn cerealgrain_codec_raw_message(err: c_int) [*:0]const u8;

const output_rec2020: c_int = 8;
const output_srgb: c_int = 1;

pub fn decode(allocator: std.mem.Allocator, path: []const u8, options: codecs.Options) !codecs.Image {
    return decodeAs(allocator, path, options, output_rec2020);
}

fn decodeAs(allocator: std.mem.Allocator, path: []const u8, options: codecs.Options, output_color: c_int) !codecs.Image {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    var decoded: Decoded = undefined;
    const wanted: c_int = @intCast(@min(options.long_side orelse 0, std.math.maxInt(c_int)));
    if (cerealgrain_codec_raw_decode(path_z.ptr, wanted, output_color, &decoded) != 0) {
        std.log.warn("{s}: {s}", .{ path, cerealgrain_codec_raw_message(decoded.@"error") });
        return error.RawDecodeFailed;
    }
    defer cerealgrain_codec_raw_free(&decoded);
    const width: usize = @intCast(decoded.width);
    const height: usize = @intCast(decoded.height);
    const channels: usize = @intCast(decoded.colors);
    const source = decoded.pixels.?[0 .. width * height * channels];
    const pixels = try allocator.alloc(u16, width * height * 3);
    if (channels == 3) {
        @memcpy(pixels, source);
    } else {
        for (source, 0..) |value, i| @memset(pixels[i * 3 ..][0..3], value);
    }
    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
        .encoding = .scene_linear_rec2020,
        .format = .raw,
    };
}

/// Raws from the camera this was first written for, when the project has
/// them: `scans/raw/` (gitignored) holds the owner's Sony A7R III ARWs,
/// shot in APS-C crop mode (5184 x 3464 after LibRaw's crop), this one
/// with the camera held upright (EXIF "Rotate 270 CW").
const sample_upright = "scans/raw/2026-09-04_090028__ilce-7rm3.ARW";

fn haveSample() bool {
    std.Io.Dir.cwd().access(std.testing.io, sample_upright, .{}) catch return false;
    return true;
}

test "an ARW decodes upright, linear, at half size for a preview" {
    const allocator = std.testing.allocator;
    if (!haveSample()) return error.SkipZigTest;
    const full = try decode(allocator, sample_upright, .{});
    defer full.deinit(allocator);
    try std.testing.expectEqual(codecs.Encoding.scene_linear_rec2020, full.encoding);
    try std.testing.expectEqual(@as(usize, 3464), full.width);
    try std.testing.expectEqual(@as(usize, 5184), full.height);
    const half = try decode(allocator, sample_upright, .{ .long_side = 2048 });
    defer half.deinit(allocator);
    try std.testing.expectEqual(full.width / 2, half.width);
    try std.testing.expectEqual(full.height / 2, half.height);
    // Wanting more than half, it decodes whole.
    const whole = try decode(allocator, sample_upright, .{ .long_side = 3000 });
    defer whole.deinit(allocator);
    try std.testing.expectEqual(full.height, whole.height);
}

test "LibRaw's Rec. 2020 output is its sRGB output in other primaries" {
    // Confirms output_color 8 is Rec. 2020: the same raw decoded to linear
    // sRGB and to linear Rec. 2020 differ by the matrix between them.
    const allocator = std.testing.allocator;
    if (!haveSample()) return error.SkipZigTest;
    const path = sample_upright;
    const wide = try decodeAs(allocator, path, .{ .long_side = 1024 }, output_rec2020);
    defer wide.deinit(allocator);
    const srgb = try decodeAs(allocator, path, .{ .long_side = 1024 }, output_srgb);
    defer srgb.deinit(allocator);
    // Linear sRGB to Rec. 2020 (ITU-R BT.2087).
    const m = [3][3]f64{
        .{ 0.6274, 0.3293, 0.0433 },
        .{ 0.0691, 0.9195, 0.0114 },
        .{ 0.0164, 0.0880, 0.8956 },
    };
    var worst: f64 = 0;
    var compared: usize = 0;
    var i: usize = 0;
    while (i < srgb.pixels.len) : (i += 3) {
        const s = srgb.pixels[i..][0..3];
        // Clipped sRGB pixels lost what the matrix needs.
        if (@max(s[0], @max(s[1], s[2])) > 60000 or @min(s[0], @min(s[1], s[2])) < 200) continue;
        for (0..3) |row| {
            var value: f64 = 0;
            for (0..3) |col| value += m[row][col] * @as(f64, @floatFromInt(s[col]));
            worst = @max(worst, @abs(value - @as(f64, @floatFromInt(wide.pixels[i + row]))));
        }
        compared += 1;
    }
    try std.testing.expect(compared > 1000);
    // LibRaw works in 16-bit integers between steps.
    try std.testing.expect(worst < 64);
}
