//! Digital positives (photographs from a camera, a raw from one, or a
//! scan from another scanner, in any format `codecs` reads) into the
//! render's input: log exposure, which the render takes with
//! `input = .positive`.
//!
//! A display-referred image is decoded through its ICC profile (sRGB
//! without one) to linear light in the render's primaries, then its display
//! curve is undone at `render.positive_contrast`: rendered with the As Shot
//! look (that contrast, no automatic exposure or white balance), it comes
//! out as it went in, and every setting moves away from it. A camera raw is
//! scene light already, linear in Rec. 2020 with 1 at the sensor's clipping
//! point: it is moved into the render's primaries, raised by
//! `raw_baseline_stops`, and taken as exposure directly, so the render's own
//! display curve does what a camera's picture style would (As Shot for raws
//! keeps Standard's contrast).

const std = @import("std");

const codecs = @import("../codecs.zig");
const icc = @import("icc.zig");
const tiff = @import("../tiff.zig");
const render = @import("render.zig");
const rgb_space = @import("rgb_space.zig");

/// Log exposures for `pixels` (16-bit RGB as the codec gave them) in
/// `primaries`.
pub fn sceneFromPositive(allocator: std.mem.Allocator, pixels: []const u16, encoding: codecs.Encoding, primaries: rgb_space.Space) ![]f64 {
    const linear = try allocator.alloc(f32, pixels.len);
    defer allocator.free(linear);
    try linearLight(pixels, linear, encoding, primaries);
    const scene = try allocator.alloc(f64, pixels.len);
    for (linear, scene) |light, *log_exposure| log_exposure.* = logExposure(light, encoding);
    return scene;
}

/// As `sceneFromPositive`, in single precision, for whole images.
pub fn sceneFromPositiveF32(allocator: std.mem.Allocator, pixels: []const u16, encoding: codecs.Encoding, primaries: rgb_space.Space) ![]f32 {
    // In place: the linear light becomes the log exposure.
    const scene = try allocator.alloc(f32, pixels.len);
    errdefer allocator.free(scene);
    try linearLight(pixels, scene, encoding, primaries);
    for (scene) |*value| value.* = @floatCast(logExposure(value.*, encoding));
    return scene;
}

/// How far a raw's linear light is raised to be exposure: cameras meter mid
/// grey well below 18% of clipping, keeping highlights. Measured on the
/// owner's Sony A7R III ARWs: rendered As Shot, their mean light matched the
/// camera's own JPEGs at +1.0 to +1.5 stops, all three within 0.1 stop of
/// each other at +1.2.
pub const raw_baseline_stops: f64 = 1.2;

fn logExposure(light: f32, encoding: codecs.Encoding) f64 {
    return switch (encoding) {
        .display => render.displayCurveInverse(light, render.positive_contrast),
        // Black is a floor, not minus infinity: the render's darkest
        // exposures are far above it.
        .scene_linear_rec2020 => @log10(@max(@as(f64, light), 1e-7)) + raw_baseline_stops * @log10(2.0),
    };
}

/// Linear light in `primaries`, 1 at the file's white (display-referred) or
/// the sensor's clipping point (a raw).
fn linearLight(pixels: []const u16, linear: []f32, encoding: codecs.Encoding, primaries: rgb_space.Space) !void {
    const source = switch (encoding) {
        .display => |profile| if (profile) |bytes| (icc.Profile.openMemory(bytes) catch try icc.spaceProfile(.srgb, .srgb_curve)) else try icc.spaceProfile(.srgb, .srgb_curve),
        .scene_linear_rec2020 => blk: {
            if (primaries == .rec2020) {
                for (pixels, linear) |value, *out| out.* = @as(f32, @floatFromInt(value)) / 65535.0;
                return;
            }
            break :blk try icc.spaceProfile(.rec2020, .linear);
        },
    };
    defer source.deinit();
    const linear_profile = try icc.spaceProfile(primaries, .linear);
    defer linear_profile.deinit();
    const transform = try icc.Transform.init(source, .rgb_u16, linear_profile, .rgb_f32, .{ .intent = .relative_colorimetric, .black_point_compensation = false });
    defer transform.deinit();
    transform.apply(pixels, linear, pixels.len / 3);
}

/// Where a positive's export goes: `<dir>/<stem>.tif` for a TIFF, and
/// `<dir>/<stem>_<extension>.tif` for other formats, so that a raw and the
/// JPEG the camera wrote beside it export to different files.
pub fn outputPath(allocator: std.mem.Allocator, dir: []const u8, input_path: []const u8) ![]u8 {
    const name = std.fs.path.basename(input_path);
    const stem = std.fs.path.stem(name);
    if (codecs.formatOf(name) == .tiff) return std.fmt.allocPrint(allocator, "{s}/{s}.tif", .{ dir, stem });
    var ext_buffer: [16]u8 = undefined;
    const ext = std.fs.path.extension(name);
    const lower = std.ascii.lowerString(&ext_buffer, ext[1..@min(ext.len, ext_buffer.len + 1)]);
    return std.fmt.allocPrint(allocator, "{s}/{s}_{s}.tif", .{ dir, stem, lower });
}

/// Renders the positive at `input_path` with `options` (a positive's,
/// `input` set here) and writes it to `output_path`: 16-bit, in the
/// render's output space, with that space's ICC profile.
pub fn exportPositive(allocator: std.mem.Allocator, input_path: []const u8, output_path: []const u8, options: render.RenderToDisplayOptions) !void {
    const image = try codecs.decode(allocator, input_path, .{});
    defer image.deinit(allocator);
    var render_options = options;
    render_options.input = .positive;
    render_options.frame_width = image.width;
    const scene = try sceneFromPositiveF32(allocator, image.pixels, image.encoding, render_options.primaries);
    defer allocator.free(scene);
    const rendered = try allocator.alloc(u16, scene.len);
    defer allocator.free(rendered);
    try render.renderToDisplayU16F32(allocator, scene, rendered, render_options);
    const space = render_options.output orelse render_options.primaries;
    const profile = try icc.spaceProfileBytes(allocator, space);
    defer allocator.free(profile);
    try tiff.writeImage(allocator, output_path, .{
        .width = @intCast(image.width),
        .height = @intCast(image.height),
        .samples_per_pixel = 3,
        .bits_per_sample = 16,
        .data = std.mem.sliceAsBytes(rendered),
    }, .{ .compression = .deflate, .dpi = image.dpi, .software = tiff.software, .icc_profile = profile });
}

test "a positive rendered As Shot comes out as it went in" {
    const allocator = std.testing.allocator;
    // A ramp of greys and colours, 16-bit sRGB.
    const count = 256;
    var pixels: [count * 3]u16 = undefined;
    var prng = std.Random.DefaultPrng.init(3);
    for (0..count) |i| {
        const grey: u16 = @intCast(i * 257);
        pixels[i * 3] = if (i % 4 == 0) grey else prng.random().int(u16);
        pixels[i * 3 + 1] = if (i % 4 == 0) grey else prng.random().int(u16);
        pixels[i * 3 + 2] = if (i % 4 == 0) grey else prng.random().int(u16);
    }
    const scene = try sceneFromPositive(allocator, &pixels, .{ .display = null }, .srgb);
    defer allocator.free(scene);
    var out: [count * 3]u16 = undefined;
    try render.renderToDisplay(allocator, scene, &out, .{
        .input = .positive,
        .contrast = render.positive_contrast,
        .auto_exposure = 0.0,
        .auto_white_balance = 0.0,
        .neutral_white_balance = 0.0,
        .dye_crosstalk = 0.0,
        .primaries = .srgb,
    });
    try std.testing.expect(worstDifference(&pixels, &out) <= 2);

    // Through Rec. 2020, the Mac's working space, and back to sRGB.
    const wide = try sceneFromPositive(allocator, &pixels, .{ .display = null }, .rec2020);
    defer allocator.free(wide);
    var wide_out: [count * 3]u16 = undefined;
    try render.renderToDisplay(allocator, wide, &wide_out, .{
        .input = .positive,
        .contrast = render.positive_contrast,
        .auto_exposure = 0.0,
        .auto_white_balance = 0.0,
        .neutral_white_balance = 0.0,
        .dye_crosstalk = 0.0,
        .primaries = .rec2020,
    });
    const rec2020 = try icc.spaceProfile(.rec2020, .srgb_curve);
    defer rec2020.deinit();
    const srgb = try icc.spaceProfile(.srgb, .srgb_curve);
    defer srgb.deinit();
    // In floats: 16-bit to 16-bit transforms go through a table that is
    // coarse near black.
    const back = try icc.Transform.init(rec2020, .rgb_f32, srgb, .rgb_f32, .{ .intent = .relative_colorimetric, .black_point_compensation = false });
    defer back.deinit();
    var wide_f32: [count * 3]f32 = undefined;
    for (wide_out, &wide_f32) |value, *out_value| out_value.* = @as(f32, @floatFromInt(value)) / 65535.0;
    var back_f32: [count * 3]f32 = undefined;
    back.apply(&wide_f32, &back_f32, count);
    var round_trip: [count * 3]u16 = undefined;
    for (back_f32, &round_trip) |value, *out_value| out_value.* = @intFromFloat(@round(std.math.clamp(value, 0.0, 1.0) * 65535.0));
    try std.testing.expect(worstDifference(&pixels, &round_trip) <= 16);
}

fn worstDifference(a: []const u16, b: []const u16) u32 {
    var worst: u32 = 0;
    for (a, b) |x, y| worst = @max(worst, @as(u32, @intCast(@abs(@as(i32, x) - @as(i32, y)))));
    return worst;
}

test "a positive TIFF exported As Shot keeps its pixels" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const input = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/photo.tif", .{tmp.sub_path[0..]});
    defer allocator.free(input);
    const output = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/photo_out.tif", .{tmp.sub_path[0..]});
    defer allocator.free(output);
    const width = 64;
    const height = 48;
    var pixels: [width * height * 3]u8 = undefined;
    for (&pixels, 0..) |*value, i| value.* = @intCast((i * 37) % 256);
    try tiff.writeImage(allocator, input, .{ .width = width, .height = height, .samples_per_pixel = 3, .bits_per_sample = 8, .data = &pixels }, .{});
    try exportPositive(allocator, input, output, .{
        .contrast = render.positive_contrast,
        .auto_exposure = 0.0,
        .auto_white_balance = 0.0,
        .neutral_white_balance = 0.0,
        .dye_crosstalk = 0.0,
        .primaries = .srgb,
    });
    const written = try tiff.loadRgbPage(allocator, output);
    defer written.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 16), written.bits_per_sample);
    const out = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(written.data)));
    var worst: u32 = 0;
    for (pixels, out) |a, b| worst = @max(worst, @as(u32, @intCast(@abs(@as(i32, a) * 257 - @as(i32, b)))));
    // Pure white comes out three 16-bit levels under, at the end of the
    // display curve's table.
    try std.testing.expect(worst <= 4);
}

test "a raw's scene light is its exposure, in the render's primaries" {
    const allocator = std.testing.allocator;
    // Rec. 2020 grey where the camera meters it, and the clipping point.
    const metered: u16 = @intFromFloat(@round(0.18 / std.math.pow(f64, 2.0, raw_baseline_stops) * 65535.0));
    const pixels = [_]u16{ metered, metered, metered, 65535, 65535, 65535 };
    for ([_]rgb_space.Space{ .rec2020, .srgb }) |primaries| {
        const scene = try sceneFromPositive(allocator, &pixels, .scene_linear_rec2020, primaries);
        defer allocator.free(scene);
        // Greys are grey in any primaries.
        for (scene[0..3]) |value| try std.testing.expectApproxEqAbs(@log10(0.18), value, 1e-3);
        for (scene[3..6]) |value| try std.testing.expectApproxEqAbs(raw_baseline_stops * @log10(2.0), value, 1e-3);
    }
    // Black stays finite.
    const black = try sceneFromPositive(allocator, &.{ 0, 0, 0 }, .scene_linear_rec2020, .rec2020);
    defer allocator.free(black);
    try std.testing.expect(std.math.isFinite(black[0]));
}

test "exports of a raw and its JPEG go to different files" {
    const allocator = std.testing.allocator;
    const raw = try outputPath(allocator, "frames/a", "photos/DSC01.ARW");
    defer allocator.free(raw);
    const jpeg = try outputPath(allocator, "frames/a", "photos/DSC01.JPG");
    defer allocator.free(jpeg);
    const tif = try outputPath(allocator, "frames/a", "photos/DSC01.tiff");
    defer allocator.free(tif);
    try std.testing.expectEqualStrings("frames/a/DSC01_arw.tif", raw);
    try std.testing.expectEqualStrings("frames/a/DSC01_jpg.tif", jpeg);
    try std.testing.expectEqualStrings("frames/a/DSC01.tif", tif);
}
