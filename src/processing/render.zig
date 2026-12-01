const std = @import("std");

const chroma = @import("chroma.zig");
const color = @import("color.zig");
const numeric = @import("numeric_fixture.zig");
const rgb_space = @import("rgb_space.zig");

pub const exact_percentile_sample_limit: usize = 0;
pub const default_percentile_sample_limit: usize = 16_384;

pub const Input = enum { negative, positive };

/// The display curve's contrast a positive is decoded at: rendered at this
/// contrast with no automatic exposure or white balance, it comes out as
/// it went in.
pub const positive_contrast: f64 = 1.0;

/// Positives' log exposures at or below this are black: the decoders'
/// floor (1e-7 of white) and the display curve's ends lie under it.
const positive_floor_log_exposure: f64 = -6.0;

/// The log10 exposure the display curve at `contrast` turns into display
/// light `light` (linear, 0 to 1): its inverse.
pub fn displayCurveInverse(light: f64, contrast: f64) f64 {
    const l = std.math.clamp(light, 1e-7, 1.0 - 1e-7);
    const key = std.math.pow(f64, displayCurveKeyPower(contrast), 1.0 / contrast);
    return @log10(key) + @log10(l / (1.0 - l)) / contrast;
}

pub const RenderToDisplayOptions = struct {
    /// Contrast of the display curve, a log-logistic through 18% grey: its
    /// exponent, so 1 is gentle and higher is punchier.
    contrast: f64 = 1.8,
    percentile_lo: f64 = 0.5,
    percentile_hi: f64 = 99.5,
    /// Exposure in stops on top of the automatic exposure.
    exposure_compensation: f64 = 0.0,
    /// How much of the automatic exposure applies, 0 (none: the input's
    /// own exposure, as a positive comes) to 1.
    auto_exposure: f64 = 1.0,
    /// What the input holds: film density (a negative, through the film's
    /// curve), or log exposure already (a positive, from positive.zig).
    input: Input = .negative,
    /// The display lightness (Oklab L, 0 to 1) the frame's highlights land
    /// at: automatic exposure then places the 99th percentile of the
    /// frame's lightness there, within two stops of where the log-average
    /// would put it, instead of the log-average at 18% grey. 0 is off.
    highlight_target: f64 = 0.0,
    /// How far exposure goes from the log-average's toward where
    /// `highlight_target` puts it, 0 to 1 (a look at part strength).
    highlight_mix: f64 = 1.0,
    /// Neutral-surface white balance, 0 (off) to 1: after the automatic
    /// white balance, before temperature/tint, the frame's nearly neutral
    /// surfaces (low chroma, midtones to highlights, not clipped) are
    /// measured in the render's own output and their average cast is
    /// taken out, by channel gains at constant brightness, half of it
    /// along blue-yellow. Frames with too little nearly neutral are left
    /// alone.
    neutral_white_balance: f64 = 0.0,
    /// Warmer (positive) or cooler: about half a stop per unit, red against
    /// blue.
    color_temp: f64 = 0.0,
    /// Magenta (positive) or green: about half a stop per unit on green.
    color_tint: f64 = 0.0,
    /// Automatic white balance, 0 (off) to 1: how far red and blue move from
    /// the stock's average balance onto green's density scale through their
    /// own black and white points, so neutral shadows and highlights render
    /// neutral whatever the light or the lab left in the negative.
    auto_white_balance: f64 = 1.0,
    /// The film's contrast: net density per decade of exposure on the
    /// straight part of its characteristic curve.
    film_gamma: f64 = 0.55,
    /// Width of the film's toe, in decades of exposure.
    film_toe: f64 = 0.25,
    /// Dye crosstalk the scan sees, from 0: colour differences in log
    /// exposure grow by 1 / (1 - dye_crosstalk).
    dye_crosstalk: f64 = 0.2,
    percentile_sample_limit: usize = default_percentile_sample_limit,
    /// The width of the frame being rendered, when the image is one frame:
    /// the white balance and exposure are then measured inside it, leaving
    /// out the slivers of film border a frame crop takes in. 0 measures the
    /// whole image.
    frame_width: usize = 0,
    /// Colour contrast within the image's colour families, on the display
    /// colours (chroma.zig), fitted where the white balance is measured;
    /// null leaves colour as the render gives it.
    chroma: ?chroma.Settings = null,
    /// The primaries of the render's channels (rgb_space.zig): how far the
    /// film's colours can reach. Exposure and colour contrast measure in it.
    primaries: rgb_space.Space = .srgb,
    /// The space to write when not `primaries` (screens take sRGB): colours
    /// outside its gamut come in at the same Oklab lightness and hue.
    output: ?rgb_space.Space = null,
    /// The image's width when it is not one frame (`frame_width` 0), so
    /// colour contrast can fit its families on the image's shape; 0 fits
    /// them on samples along it, without the spatial smoothing.
    image_width: usize = 0,
};

/// The share of a frame's width and height left out on each side when
/// measuring it (`RenderToDisplayOptions.frame_width`): enough for the film
/// border slivers of real crops; more starts to drop picture (5% shifted a
/// Portra frame's balance as much as its edge lettering did).
const frame_measure_inset: f64 = 0.025;

pub fn renderToDisplay(
    allocator: std.mem.Allocator,
    input: []const f64,
    output: []u16,
    options: RenderToDisplayOptions,
) !void {
    try renderPixels(f64, u16, allocator, input, output, options);
}

pub fn renderToDisplayU8(
    allocator: std.mem.Allocator,
    input: []const f64,
    output: []u8,
    options: RenderToDisplayOptions,
) !void {
    try renderPixels(f64, u8, allocator, input, output, options);
}

pub fn renderToDisplayU8F32(
    allocator: std.mem.Allocator,
    input: []const f32,
    output: []u8,
    options: RenderToDisplayOptions,
) !void {
    try renderPixels(f32, u8, allocator, input, output, options);
}

pub fn renderToDisplayU16F32(
    allocator: std.mem.Allocator,
    input: []const f32,
    output: []u16,
    options: RenderToDisplayOptions,
) !void {
    try renderPixels(f32, u16, allocator, input, output, options);
}

/// Display light, linear (before encoding), 0 to 1, in the output space:
/// for colour management to take on from (printing, soft proofs).
pub fn renderToLinear(
    allocator: std.mem.Allocator,
    input: []const f64,
    output: []f32,
    options: RenderToDisplayOptions,
) !void {
    try renderPixels(f64, f32, allocator, input, output, options);
}

pub fn renderToLinearF32(
    allocator: std.mem.Allocator,
    input: []const f32,
    output: []f32,
    options: RenderToDisplayOptions,
) !void {
    try renderPixels(f32, f32, allocator, input, output, options);
}

// The display transform, for the net density the inversion leaves (after
// Dmin and the stock's channel balance), per pixel:
//   1. red and blue onto green's density scale (automatic white balance);
//   2. the film's characteristic curve inverted, a straight line of slope
//      film_gamma with a softplus toe: log10 exposure;
//   3. dye crosstalk undone: colour differences around the pixel's mean log
//      exposure grow by 1 / (1 - dye_crosstalk);
//   4. exposure (automatic, to an 18% log-average, plus compensation) and
//      temperature/tint as log offsets, so gains on scene-linear light;
//   5. a log-logistic display curve through 18% grey, then sRGB encoding,
//      from a table over log exposure.

const display_table_entries: usize = 8192;
// The curve inversion is near-logarithmic at low density, so the table
// starts above it; densities outside the table are computed exactly.
const curve_table_entries: usize = 16384;
const curve_table_lo: f64 = 1.0 / 64.0;
const curve_table_hi: f64 = 4.0;
// Below the table (film base, and the thin negative of deep shadows; over a
// third of a strip preview) a second table steps through density by its
// floating-point bits: 256 cells per octave, linear within each, from 2^-30
// (under the exact inversion's 1e-9 floor) up to curve_table_lo = 2^-6.
const low_curve_octaves: u6 = 24;
const low_curve_cell_bits: u6 = 8;
const low_curve_entries: usize = (@as(usize, low_curve_octaves) << low_curve_cell_bits) + 1;
const low_curve_min_exponent: i32 = -30;
const low_curve_fraction_bits: u6 = 52 - low_curve_cell_bits;
const low_curve_floor: f64 = 1e-9;
const display_table_lo: f64 = -8.0;
const display_table_hi: f64 = 4.0;
const mid_grey: f64 = 0.18;
const temp_tint_decades: f64 = 0.15;
const render_pixels_per_worker: usize = 1 << 18;
const encode_table_entries: usize = 16384 + 1;

const DisplayTransform = struct {
    scale: [3]f64,
    offset: [3]f64,
    inv_gamma_toe: f64,
    toe: f64,
    /// The input is log exposure already (a positive).
    positive: bool = false,
    chroma_gain: f64,
    log_offset: [3]f64,
    table: [display_table_entries]f32,
    curve_table: [curve_table_entries]f32,
    low_curve_table: [low_curve_entries]f32,
    /// Luminance of linear light in the render's primaries.
    luma: [3]f64,
    lms: rgb_space.Lms,
    chroma_stage: ?*const ChromaStage = null,
};

/// The render in linear light: the colour contrast filter and its fit, the
/// conversion to the output space, and the tables around them (display
/// light before sRGB encoding, over the display table's log exposures, and
/// sRGB encoding over linear light): one allocation per render.
const ChromaStage = struct {
    /// Whether the filter changes anything.
    filtering: bool,
    /// Primaries to the output space's, when they differ.
    convert: ?[3][3]f32,
    output_lms: chroma.Lms,
    fit: chroma.Fit,
    filter: chroma.Filter,
    /// The render's primaries, which the filter works in.
    filter_lms: chroma.Lms,
    /// The fitting image in linear light, by channel, for the filter to
    /// measure its own output on.
    samples: [3][chroma.fit_side * chroma.fit_side]f32,
    linear_table: [display_table_entries]f32,
    encode_table: [encode_table_entries]f32,
};

fn renderPixels(
    comptime In: type,
    comptime Out: type,
    allocator: std.mem.Allocator,
    input: []const In,
    output: []Out,
    options: RenderToDisplayOptions,
) !void {
    if (input.len == 0 or input.len % 3 != 0 or input.len != output.len) return error.InvalidRenderBuffer;
    try validateRenderOptions(options);
    const transform = try allocator.create(DisplayTransform);
    defer allocator.destroy(transform);
    try buildDisplayTransform(In, allocator, input, options, transform);
    var stage: ?*ChromaStage = null;
    defer if (stage) |owned| allocator.destroy(owned);
    const output_space = options.output orelse options.primaries;
    if (options.chroma != null or output_space != options.primaries or Out == f32) {
        const owned = try allocator.create(ChromaStage);
        stage = owned;
        buildLinearTables(options, owned);
        owned.filtering = false;
        owned.convert = null;
        owned.output_lms = chroma.Lms.of(output_space);
        if (output_space != options.primaries) {
            const m = rgb_space.conversion(options.primaries, output_space);
            var convert: [3][3]f32 = undefined;
            for (0..3) |row| for (0..3) |column| {
                convert[row][column] = @floatCast(m[row][column]);
            };
            owned.convert = convert;
        }
        owned.filter_lms = chroma.Lms.of(options.primaries);
        if (options.chroma) |settings| {
            try buildChromaStage(In, input, options, settings, transform, owned);
            owned.filtering = !owned.filter.isIdentity();
        }
        if (owned.filtering or owned.convert != null or Out == f32) transform.chroma_stage = owned;
    }

    const pixel_count = input.len / 3;
    const worker_count = workerCountForPixels(pixel_count, render_pixels_per_worker);
    if (worker_count <= 1) {
        renderRange(In, Out, input, output, transform, 0, pixel_count);
        return;
    }
    const Context = RenderContext(In, Out);
    const threads = try allocator.alloc(std.Thread, worker_count);
    defer allocator.free(threads);
    const contexts = try allocator.alloc(Context, worker_count);
    defer allocator.free(contexts);
    var started: usize = 0;
    errdefer for (threads[0..started]) |thread| thread.join();
    for (0..worker_count) |worker_index| {
        contexts[worker_index] = .{
            .input = input,
            .output = output,
            .transform = transform,
            .pixel_start = pixel_count * worker_index / worker_count,
            .pixel_end = pixel_count * (worker_index + 1) / worker_count,
        };
        threads[worker_index] = try std.Thread.spawn(.{}, Context.run, .{&contexts[worker_index]});
        started += 1;
    }
    for (threads) |thread| thread.join();
}

fn RenderContext(comptime In: type, comptime Out: type) type {
    return struct {
        input: []const In,
        output: []Out,
        transform: *const DisplayTransform,
        pixel_start: usize,
        pixel_end: usize,

        fn run(context: *const @This()) void {
            renderRange(In, Out, context.input, context.output, context.transform, context.pixel_start, context.pixel_end);
        }
    };
}

fn renderRange(
    comptime In: type,
    comptime Out: type,
    input: []const In,
    output: []Out,
    transform: *const DisplayTransform,
    pixel_start: usize,
    pixel_end: usize,
) void {
    if (transform.chroma_stage) |stage| return renderRangeChroma(In, Out, input, output, transform, stage, pixel_start, pixel_end);
    if (Out == f32) unreachable;
    for (pixel_start..pixel_end) |pixel| {
        const index = pixel * 3;
        const x = displayLogExposure(transform, .{ input[index], input[index + 1], input[index + 2] });
        inline for (0..3) |channel| {
            output[index + channel] = quantizeDisplay(Out, displayLookup(transform, x[channel] + transform.log_offset[channel]));
        }
    }
}

/// renderRange in linear light, a span of pixels at a time: colour
/// contrast, then the conversion to the output space. With colour contrast
/// alone, pixels the filter leaves keep the plain render's values.
fn renderRangeChroma(
    comptime In: type,
    comptime Out: type,
    input: []const In,
    output: []Out,
    transform: *const DisplayTransform,
    stage: *const ChromaStage,
    pixel_start: usize,
    pixel_end: usize,
) void {
    const plain_first = Out != f32 and stage.convert == null;
    var pixels: chroma.Span = undefined;
    var start = pixel_start;
    while (start < pixel_end) : (start += chroma.span_pixels) {
        const count = @min(chroma.span_pixels, pixel_end - start);
        for (0..count) |i| {
            const index = (start + i) * 3;
            const x = displayLogExposure(transform, .{ input[index], input[index + 1], input[index + 2] });
            var light: [3]f32 = undefined;
            inline for (0..3) |channel| {
                const log_exposure = x[channel] + transform.log_offset[channel];
                if (Out != f32 and plain_first) output[index + channel] = quantizeDisplay(Out, displayLookup(transform, log_exposure));
                light[channel] = linearDisplayLookup(stage, log_exposure);
            }
            pixels.r[i] = light[0];
            pixels.g[i] = light[1];
            pixels.b[i] = light[2];
        }
        if (stage.filtering) stage.filter.applySpan(&pixels, count) else @memset(pixels.changed[0..count], false);
        if (plain_first) {
            for (0..count) |i| {
                if (!pixels.changed[i]) continue;
                const index = (start + i) * 3;
                output[index] = writeLinear(Out, stage, pixels.r[i]);
                output[index + 1] = writeLinear(Out, stage, pixels.g[i]);
                output[index + 2] = writeLinear(Out, stage, pixels.b[i]);
            }
            continue;
        }
        if (stage.convert) |m| {
            for (0..count) |i| {
                const r = pixels.r[i];
                const g = pixels.g[i];
                const b = pixels.b[i];
                pixels.r[i] = m[0][0] * r + m[0][1] * g + m[0][2] * b;
                pixels.g[i] = m[1][0] * r + m[1][1] * g + m[1][2] * b;
                pixels.b[i] = m[2][0] * r + m[2][1] * g + m[2][2] * b;
            }
            chroma.fitSpan(&stage.output_lms, &pixels, count);
        }
        for (0..count) |i| {
            const index = (start + i) * 3;
            output[index] = writeLinear(Out, stage, pixels.r[i]);
            output[index + 1] = writeLinear(Out, stage, pixels.g[i]);
            output[index + 2] = writeLinear(Out, stage, pixels.b[i]);
        }
    }
}

inline fn writeLinear(comptime Out: type, stage: *const ChromaStage, linear: f32) Out {
    if (Out == f32) return std.math.clamp(linear, 0.0, 1.0);
    return quantizeDisplay(Out, encodeLookup(stage, linear));
}

inline fn quantizeDisplay(comptime Out: type, display: f64) Out {
    return switch (Out) {
        u16 => displayToU16(display),
        u8 => @intCast(displayToU16(display) >> 8),
        else => @compileError("render output must be u8 or u16"),
    };
}

/// Log10 exposure of one pixel after channel alignment, curve inversion,
/// and crosstalk, before exposure and temperature/tint.
inline fn displayLogExposure(transform: *const DisplayTransform, rgb: anytype) [3]f64 {
    var x: [3]f64 = undefined;
    inline for (0..3) |channel| {
        const density = @as(f64, rgb[channel]) * transform.scale[channel] + transform.offset[channel];
        x[channel] = if (transform.positive) density else curveLookup(transform, density);
    }
    const mean = (x[0] + x[1] + x[2]) / 3.0;
    inline for (0..3) |channel| {
        x[channel] = mean + transform.chroma_gain * (x[channel] - mean);
    }
    return x;
}

/// Inverts density = gamma * toe * ln(1 + exp(x / toe)): a straight line of
/// slope gamma with a smooth toe at the film base.
fn filmLogExposure(density: f64, inv_gamma_toe: f64, toe: f64) f64 {
    const z = @min(@max(density, low_curve_floor) * inv_gamma_toe, 50.0);
    return toe * @log(std.math.expm1(z));
}

inline fn curveLookup(transform: *const DisplayTransform, density: f64) f64 {
    if (density < curve_table_lo) return lowCurveLookup(transform, density);
    const steps = @as(f64, @floatFromInt(curve_table_entries - 1));
    const position = (density - curve_table_lo) * (steps / (curve_table_hi - curve_table_lo));
    if (!(position >= 0.0) or position >= steps) return filmLogExposure(density, transform.inv_gamma_toe, transform.toe);
    const lower: usize = @intFromFloat(position);
    const fraction = position - @as(f64, @floatFromInt(lower));
    const lo: f64 = transform.curve_table[lower];
    const hi: f64 = transform.curve_table[lower + 1];
    return lo + (hi - lo) * fraction;
}

/// For densities below curve_table_lo: the biased exponent and the top
/// mantissa bits pick the cell, the rest of the mantissa is the fraction.
inline fn lowCurveLookup(transform: *const DisplayTransform, density: f64) f64 {
    const bits: u64 = @bitCast(@max(density, low_curve_floor));
    const first_cell = @as(u64, @intCast(1023 + low_curve_min_exponent)) << low_curve_cell_bits;
    const cell: usize = @intCast((bits >> low_curve_fraction_bits) - first_cell);
    const fraction_mask = (@as(u64, 1) << low_curve_fraction_bits) - 1;
    const fraction = @as(f64, @floatFromInt(bits & fraction_mask)) * (1.0 / @as(f64, @floatFromInt(@as(u64, 1) << low_curve_fraction_bits)));
    const lo: f64 = transform.low_curve_table[cell];
    const hi: f64 = transform.low_curve_table[cell + 1];
    return lo + (hi - lo) * fraction;
}

/// The density at the start of `cell` of the low curve table.
fn lowCurveCellDensity(cell: usize) f64 {
    const octave: i32 = @intCast(cell >> low_curve_cell_bits);
    const step = cell & ((@as(usize, 1) << low_curve_cell_bits) - 1);
    const base = std.math.ldexp(@as(f64, 1.0), octave + low_curve_min_exponent);
    return base * (1.0 + @as(f64, @floatFromInt(step)) / @as(f64, @floatFromInt(@as(usize, 1) << low_curve_cell_bits)));
}

inline fn displayLookup(transform: *const DisplayTransform, log_exposure: f64) f64 {
    const steps = @as(f64, @floatFromInt(display_table_entries - 1));
    const position = (log_exposure - display_table_lo) * (steps / (display_table_hi - display_table_lo));
    if (!(position > 0.0)) return transform.table[0];
    if (position >= steps) return transform.table[display_table_entries - 1];
    const lower: usize = @intFromFloat(position);
    const fraction = position - @as(f64, @floatFromInt(lower));
    const lo: f64 = transform.table[lower];
    const hi: f64 = transform.table[lower + 1];
    return lo + (hi - lo) * fraction;
}

inline fn linearDisplayLookup(stage: *const ChromaStage, log_exposure: f64) f32 {
    const steps = @as(f64, @floatFromInt(display_table_entries - 1));
    const position = (log_exposure - display_table_lo) * (steps / (display_table_hi - display_table_lo));
    if (!(position > 0.0)) return stage.linear_table[0];
    if (position >= steps) return stage.linear_table[display_table_entries - 1];
    const lower: usize = @intFromFloat(position);
    const fraction: f32 = @floatCast(position - @as(f64, @floatFromInt(lower)));
    const lo = stage.linear_table[lower];
    return lo + (stage.linear_table[lower + 1] - lo) * fraction;
}

/// sRGB encoding of linear light, interpolated: within 0.1 of a 16-bit
/// level.
inline fn encodeLookup(stage: *const ChromaStage, linear: f32) f64 {
    const steps: f32 = @floatFromInt(encode_table_entries - 1);
    const position = std.math.clamp(linear, 0.0, 1.0) * steps;
    const lower: usize = @min(@as(usize, @intFromFloat(position)), encode_table_entries - 2);
    const fraction = position - @as(f32, @floatFromInt(lower));
    const lo = stage.encode_table[lower];
    return lo + (stage.encode_table[lower + 1] - lo) * fraction;
}

/// Display value (sRGB-encoded, 0 to 1) for scene-linear exposure `exposure`,
/// with 18% grey at 18% display light.
fn displayCurve(exposure: f64, contrast: f64) f64 {
    return displayCurveWithKey(exposure, contrast, displayCurveKeyPower(contrast));
}

/// K^p of the display curve, the same for every exposure.
fn displayCurveKeyPower(contrast: f64) f64 {
    const k = mid_grey * std.math.pow(f64, 1.0 / mid_grey - 1.0, 1.0 / contrast);
    return std.math.pow(f64, k, contrast);
}

fn displayCurveWithKey(exposure: f64, contrast: f64, key_power: f64) f64 {
    return color.linearToSrgbValue(displayLightWithKey(exposure, contrast, key_power));
}

/// The display curve's light before sRGB encoding.
fn displayLightWithKey(exposure: f64, contrast: f64, key_power: f64) f64 {
    const ep = std.math.pow(f64, @max(exposure, 0.0), contrast);
    return ep / (ep + key_power);
}

fn buildLinearTables(options: RenderToDisplayOptions, stage: *ChromaStage) void {
    const key_power = displayCurveKeyPower(options.contrast);
    for (&stage.linear_table, 0..) |*entry, index| {
        const fraction = @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(display_table_entries - 1));
        const log_exposure = display_table_lo + fraction * (display_table_hi - display_table_lo);
        entry.* = @floatCast(displayLightWithKey(std.math.pow(f64, 10.0, log_exposure), options.contrast, key_power));
    }
    for (&stage.encode_table, 0..) |*entry, index| {
        entry.* = @floatCast(color.linearToSrgbValue(@as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(encode_table_entries - 1))));
    }
}

/// Fits the colour families to display colours sampled where the white
/// balance is measured, and builds the filter. The linear tables are built.
fn buildChromaStage(
    comptime In: type,
    input: []const In,
    options: RenderToDisplayOptions,
    settings: chroma.Settings,
    transform: *const DisplayTransform,
    stage: *ChromaStage,
) !void {

    // The fitting image: each pixel the mean display light of 2 x 2 points
    // spread over its cell of the measured region.
    const region = chromaRegion(input.len / 3, options);
    const size = chroma.fitSize(region.width, region.height);
    stage.fit.begin(size);
    const lanes = chroma.lanes;
    for (0..size[1]) |fy| {
        const ys = cellPoints(fy, size[1], region.height);
        var fx: usize = 0;
        while (fx < size[0]) : (fx += lanes) {
            const count = @min(lanes, size[0] - fx);
            var values: [3][lanes]f32 = @splat(@splat(0.0));
            for (0..count) |lane| {
                const xs = cellPoints(fx + lane, size[0], region.width);
                for (ys) |y| {
                    for (xs) |x| {
                        const index = ((region.y + y) * region.stride + region.x + x) * 3;
                        const exposure = displayLogExposure(transform, .{ input[index], input[index + 1], input[index + 2] });
                        inline for (0..3) |channel| values[channel][lane] += 0.25 * linearDisplayLookup(stage, exposure[channel] + transform.log_offset[channel]);
                    }
                }
            }
            for (0..3) |channel| @memcpy(stage.samples[channel][fy * size[0] + fx ..][0..count], values[channel][0..count]);
            const lab = chroma.oklabWith(&stage.filter_lms, .{ values[0], values[1], values[2] });
            const L: [lanes]f32 = lab[0];
            const a: [lanes]f32 = lab[1];
            const b: [lanes]f32 = lab[2];
            for (0..count) |lane| stage.fit.set(fx + lane, fy, .{ L[lane], a[lane], b[lane] });
        }
    }
    const model = stage.fit.model();
    try stage.filter.init(&model, settings);
    stage.filter.lms = stage.filter_lms;
    const count = size[0] * size[1];
    stage.filter.adaptBoost(stage.samples[0][0..count], stage.samples[1][0..count], stage.samples[2][0..count]);
}

/// The quarter points of cell `cell` of `cells` across `length` pixels.
fn cellPoints(cell: usize, cells: usize, length: usize) [2]usize {
    const lo = cell * length / cells;
    const span = @max(1, (cell + 1) * length / cells - lo);
    return .{ lo + span / 4, lo + (3 * span) / 4 };
}

/// Where colour contrast fits its families: a frame's measured region, or
/// a whole image of known width.
fn chromaRegion(pixel_count: usize, options: RenderToDisplayOptions) MeasureRegion {
    if (options.frame_width == 0 and options.image_width != 0 and pixel_count % options.image_width == 0) {
        return .{ .x = 0, .y = 0, .width = options.image_width, .height = pixel_count / options.image_width, .stride = options.image_width };
    }
    return measureRegion(pixel_count, options.frame_width);
}

fn buildDisplayTransform(
    comptime In: type,
    allocator: std.mem.Allocator,
    input: []const In,
    options: RenderToDisplayOptions,
    transform: *DisplayTransform,
) !void {
    transform.chroma_stage = null;
    transform.luma = rgb_space.luminanceWeights(options.primaries);
    transform.lms = rgb_space.lms(options.primaries);
    transform.scale = .{ 1.0, 1.0, 1.0 };
    transform.offset = .{ 0.0, 0.0, 0.0 };
    transform.inv_gamma_toe = 1.0 / (options.film_gamma * options.film_toe);
    transform.toe = options.film_toe;
    transform.positive = options.input == .positive;
    transform.chroma_gain = 1.0 / (1.0 - options.dye_crosstalk);
    transform.log_offset = .{ 0.0, 0.0, 0.0 };
    for (&transform.curve_table, 0..) |*entry, index| {
        const fraction = @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(curve_table_entries - 1));
        entry.* = @floatCast(filmLogExposure(curve_table_lo + fraction * (curve_table_hi - curve_table_lo), transform.inv_gamma_toe, transform.toe));
    }
    // Unclamped: the cell holding the floor starts just below it.
    for (&transform.low_curve_table, 0..) |*entry, cell| {
        entry.* = @floatCast(transform.toe * @log(std.math.expm1(lowCurveCellDensity(cell) * transform.inv_gamma_toe)));
    }
    const key_power = displayCurveKeyPower(options.contrast);
    for (&transform.table, 0..) |*entry, index| {
        const fraction = @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(display_table_entries - 1));
        const log_exposure = display_table_lo + fraction * (display_table_hi - display_table_lo);
        entry.* = @floatCast(displayCurveWithKey(std.math.pow(f64, 10.0, log_exposure), options.contrast, key_power));
    }

    const region = measureRegion(input.len / 3, options.frame_width);
    const region_count = region.width * region.height;
    const sample_count = percentileSampleCount(region_count, options.percentile_sample_limit);
    const values = try allocator.alloc(f32, sample_count * 3);
    defer allocator.free(values);
    const pixels = try allocator.alloc(usize, sample_count);
    defer allocator.free(pixels);
    var count: usize = 0;
    for (0..sample_count) |sample_index| {
        const region_index = if (sample_count == region_count) sample_index else stratifiedPixelIndex(region_count, sample_count, sample_index);
        const pixel = (region.y + region_index / region.width) * region.stride + region.x + region_index % region.width;
        const index = pixel * 3;
        const r: f64 = @as(f64, input[index]);
        const g: f64 = @as(f64, input[index + 1]);
        const b: f64 = @as(f64, input[index + 2]);
        // A negative's empty pixels have no density; a positive's input is
        // log exposure, mostly below zero, empty only at the decoder's floor.
        const measured = if (transform.positive) @max(r, @max(g, b)) > positive_floor_log_exposure else pixelLuminance(r, g, b) > 0.001;
        if (!measured) continue;
        values[count] = @floatCast(r);
        values[sample_count + count] = @floatCast(g);
        values[2 * sample_count + count] = @floatCast(b);
        pixels[count] = pixel;
        count += 1;
    }

    // Automatic white balance: red and blue onto green's density scale
    // through each channel's own black and white point.
    if (count > 0 and options.auto_white_balance > 0.0) {
        var lo: [3]f64 = undefined;
        var hi: [3]f64 = undefined;
        for (0..3) |channel| {
            const channel_values = values[channel * sample_count ..][0..count];
            const sorted = try allocator.dupe(f32, channel_values);
            defer allocator.free(sorted);
            std.sort.pdq(f32, sorted, {}, lessThanF32);
            lo[channel] = percentileSortedF32(sorted, options.percentile_lo);
            hi[channel] = percentileSortedF32(sorted, options.percentile_hi);
        }
        const green_span = hi[1] - lo[1];
        for ([_]usize{ 0, 2 }) |channel| {
            const span = hi[channel] - lo[channel];
            if (!(span > 1e-9) or !(green_span > 1e-9)) continue;
            const scale = green_span / span;
            const offset = lo[1] - scale * lo[channel];
            transform.scale[channel] = 1.0 + options.auto_white_balance * (scale - 1.0);
            transform.offset[channel] = options.auto_white_balance * offset;
        }
    }

    // Automatic exposure: the log-average luminance of scene-linear light
    // goes to 18%.
    var log_sum: f64 = 0.0;
    var log_count: usize = 0;
    for (pixels[0..count]) |pixel| {
        const index = pixel * 3;
        const x = displayLogExposure(transform, .{ input[index], input[index + 1], input[index + 2] });
        const luminance = lumaOf(
            transform.luma,
            std.math.pow(f64, 10.0, x[0]),
            std.math.pow(f64, 10.0, x[1]),
            std.math.pow(f64, 10.0, x[2]),
        );
        if (!(luminance > 0.0) or !std.math.isFinite(luminance)) continue;
        log_sum += @log10(luminance);
        log_count += 1;
    }
    const key_log = if (log_count > 0) log_sum / @as(f64, @floatFromInt(log_count)) else @log10(mid_grey);
    const automatic = @log10(mid_grey) - key_log;

    const temp = temp_tint_decades * options.color_temp;
    const tint = temp_tint_decades * options.color_tint;
    const shifts = [3]f64{ temp, -tint, -temp };
    const shift_mean = lumaOf(transform.luma, shifts[0], shifts[1], shifts[2]);
    var balance: [3]f64 = undefined;
    for (&balance, shifts) |*offset, shift| offset.* = shift - shift_mean;
    const anchor = options.auto_exposure * (if (options.highlight_target > 0.0 and count > 0 and options.highlight_mix > 0.0)
        automatic + options.highlight_mix * (try highlightExposure(In, allocator, input, pixels[0..count], transform, options.contrast, automatic, balance, options.highlight_target) - automatic)
    else
        automatic);
    const exposure = anchor + options.exposure_compensation * @log10(2.0);
    for (&transform.log_offset, balance) |*offset, shift| {
        offset.* = exposure + shift;
    }
    if (options.neutral_white_balance > 0.0 and count > 0) {
        const correction = try neutralBalance(In, allocator, input, pixels[0..count], transform, options.contrast, exposure, options.neutral_white_balance);
        for (&transform.log_offset, correction) |*offset, gain| offset.* += gain;
    }
}

/// Neutral-surface white balance: how near-neutral a colour must be to
/// count (a Gaussian weight of its chroma out to 1.5 widths, wide at first
/// so a strong cast is found, then narrowing as it is taken out), the
/// lightness it must have, the share of the frame that must lie within one
/// width, the largest correction per channel (in decades: about half a
/// stop), and the share of each step taken along the blue-yellow axis:
/// pale skies, haze, and sunsets read as nearly neutral, while a cast
/// along green-magenta is seldom the scene's own.
const neutral_chroma = [_]f64{ 0.07, 0.05, 0.035, 0.035, 0.035 };
const neutral_lightness = [2]f64{ 0.25, 0.92 };
const neutral_min_share: f64 = 0.03;
const neutral_max_gain: f64 = 0.15;
const neutral_temperature_share: f64 = 0.5;

/// Channel gains (log10, at constant luminance) that take the average cast
/// of the frame's nearly neutral surfaces out of the render, found by
/// measuring the render and correcting a few times over. Measured before
/// temperature and tint, which stay a deliberate cast on top.
fn neutralBalance(
    comptime In: type,
    allocator: std.mem.Allocator,
    input: []const In,
    pixels: []const usize,
    transform: *const DisplayTransform,
    contrast: f64,
    exposure: f64,
    strength: f64,
) ![3]f64 {
    const samples = try allocator.alloc([3]f32, pixels.len);
    defer allocator.free(samples);
    for (pixels, samples) |pixel, *sample| {
        const index = pixel * 3;
        const x = displayLogExposure(transform, .{ input[index], input[index + 1], input[index + 2] });
        for (sample, x) |*value, log_exposure| value.* = @floatCast(log_exposure + exposure);
    }
    const light = try displayLightTable(allocator, contrast);
    defer allocator.destroy(light);

    var gains = [3]f64{ 0.0, 0.0, 0.0 };
    for (neutral_chroma) |tolerance| {
        var sum = [3]f64{ 0.0, 0.0, 0.0 };
        var weight: f64 = 0.0;
        var near: usize = 0;
        for (samples) |sample| {
            var rgb: [3]f64 = undefined;
            for (&rgb, sample, gains) |*value, log_exposure, gain| value.* = lightLookup(light, log_exposure + gain);
            if (@max(rgb[0], rgb[1], rgb[2]) > 0.95) continue;
            const lab = chroma.oklabFromLinearWith(&transform.lms, rgb[0], rgb[1], rgb[2]);
            if (lab[0] < neutral_lightness[0] or lab[0] > neutral_lightness[1]) continue;
            const c = @sqrt(lab[1] * lab[1] + lab[2] * lab[2]) / tolerance;
            if (c >= 1.5) continue;
            if (c < 1.0) near += 1;
            const w = @exp(-c * c);
            for (&sum, rgb) |*total, value| total.* += w * value;
            weight += w;
        }
        if (@as(f64, @floatFromInt(near)) < neutral_min_share * @as(f64, @floatFromInt(samples.len))) break;
        const mean = [3]f64{ sum[0] / weight, sum[1] / weight, sum[2] / weight };
        const luminance = lumaOf(transform.luma, mean[0], mean[1], mean[2]);
        // The display curve's slope at that light, to turn a display ratio
        // into an exposure change.
        const slope = lightSlope(light, luminance);
        var step: [3]f64 = undefined;
        for (&step, mean) |*value, channel| value.* = @log10(luminance / channel) / slope;
        const temperature = (step[0] - step[2]) / 2.0;
        step[0] -= (1.0 - neutral_temperature_share) * temperature;
        step[2] += (1.0 - neutral_temperature_share) * temperature;
        const level = lumaOf(transform.luma, step[0], step[1], step[2]);
        for (&gains, step) |*gain, value| gain.* = std.math.clamp(gain.* + value - level, -neutral_max_gain, neutral_max_gain);
    }
    for (&gains) |*gain| gain.* *= strength;
    return gains;
}

/// Display light (before sRGB encoding) over the display table's log
/// exposures.
fn displayLightTable(allocator: std.mem.Allocator, contrast: f64) !*[display_table_entries]f32 {
    const light = try allocator.create([display_table_entries]f32);
    const key_power = displayCurveKeyPower(contrast);
    for (light, 0..) |*entry, index| {
        const fraction = @as(f64, @floatFromInt(index)) / @as(f64, @floatFromInt(display_table_entries - 1));
        entry.* = @floatCast(displayLightWithKey(std.math.pow(f64, 10.0, display_table_lo + fraction * (display_table_hi - display_table_lo)), contrast, key_power));
    }
    return light;
}

/// d log10(light) / d log10(exposure) where the display gives `target`
/// light, at least 0.2.
fn lightSlope(light: *const [display_table_entries]f32, target: f64) f64 {
    var lo: usize = 0;
    var hi: usize = display_table_entries - 1;
    while (hi - lo > 1) {
        const mid = (lo + hi) / 2;
        if (light[mid] < target) lo = mid else hi = mid;
    }
    const step = (display_table_hi - display_table_lo) / @as(f64, @floatFromInt(display_table_entries - 1));
    const a = @max(light[lo], 1e-6);
    const b = @max(light[hi], 1e-6);
    return @max(0.2, (@log10(b) - @log10(a)) / step);
}

/// How far, in decades, highlight-targeted exposure may move from the
/// log-average's: two stops.
const highlight_reach: f64 = 2.0 * 0.30103;
/// The share of the measured samples allowed above the highlight target.
const highlight_share: f64 = 0.01;

/// The exposure (log10) at which `highlight_share` of the samples come out
/// brighter than `target` lightness, by bisection, within highlight_reach
/// of `automatic`.
fn highlightExposure(
    comptime In: type,
    allocator: std.mem.Allocator,
    input: []const In,
    pixels: []const usize,
    transform: *const DisplayTransform,
    contrast: f64,
    automatic: f64,
    balance: [3]f64,
    target: f64,
) !f64 {
    const samples = try allocator.alloc([3]f32, pixels.len);
    defer allocator.free(samples);
    for (pixels, samples) |pixel, *sample| {
        const index = pixel * 3;
        const x = displayLogExposure(transform, .{ input[index], input[index + 1], input[index + 2] });
        for (sample, x, balance) |*value, log_exposure, shift| value.* = @floatCast(log_exposure + shift);
    }
    const light = try displayLightTable(allocator, contrast);
    defer allocator.destroy(light);
    // A grey's Oklab lightness is the cube root of its luminance.
    const target_luminance = target * target * target;
    const allowed: usize = @intFromFloat(@floor(highlight_share * @as(f64, @floatFromInt(samples.len))));
    var lo = automatic - highlight_reach;
    var hi = automatic + highlight_reach;
    for (0..16) |_| {
        const mid = (lo + hi) / 2.0;
        var brighter: usize = 0;
        for (samples) |sample| {
            const luminance = lumaOf(transform.luma, lightLookup(light, sample[0] + mid), lightLookup(light, sample[1] + mid), lightLookup(light, sample[2] + mid));
            if (luminance > target_luminance) brighter += 1;
        }
        if (brighter > allowed) hi = mid else lo = mid;
    }
    return lo;
}

inline fn lightLookup(light: *const [display_table_entries]f32, log_exposure: f64) f64 {
    const steps = @as(f64, @floatFromInt(display_table_entries - 1));
    const position = (log_exposure - display_table_lo) * (steps / (display_table_hi - display_table_lo));
    if (!(position > 0.0)) return light[0];
    if (position >= steps) return light[display_table_entries - 1];
    const lower: usize = @intFromFloat(position);
    const fraction = position - @as(f64, @floatFromInt(lower));
    return light[lower] + (light[lower + 1] - light[lower]) * fraction;
}

const MeasureRegion = struct {
    x: usize,
    y: usize,
    width: usize,
    height: usize,
    stride: usize,
};

fn measureRegion(pixel_count: usize, frame_width: usize) MeasureRegion {
    if (frame_width == 0 or pixel_count % frame_width != 0) {
        return .{ .x = 0, .y = 0, .width = pixel_count, .height = 1, .stride = pixel_count };
    }
    const frame_height = pixel_count / frame_width;
    const inset_x: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(frame_width)) * frame_measure_inset));
    const inset_y: usize = @intFromFloat(@floor(@as(f64, @floatFromInt(frame_height)) * frame_measure_inset));
    if (2 * inset_x >= frame_width or 2 * inset_y >= frame_height) {
        return .{ .x = 0, .y = 0, .width = frame_width, .height = frame_height, .stride = frame_width };
    }
    return .{
        .x = inset_x,
        .y = inset_y,
        .width = frame_width - 2 * inset_x,
        .height = frame_height - 2 * inset_y,
        .stride = frame_width,
    };
}

fn validateRenderOptions(options: RenderToDisplayOptions) !void {
    try validatePercentile(options.percentile_lo);
    try validatePercentile(options.percentile_hi);
    try validateWhiteBalance(options.auto_white_balance);
    const finite = std.math.isFinite;
    if (!finite(options.contrast) or options.contrast <= 0.0) return error.InvalidRenderContrast;
    if (!finite(options.exposure_compensation) or !finite(options.color_temp) or !finite(options.color_tint)) return error.InvalidRenderAdjustment;
    if (!finite(options.film_gamma) or options.film_gamma <= 0.0 or !finite(options.film_toe) or options.film_toe <= 0.0) return error.InvalidRenderFilmCurve;
    if (!finite(options.dye_crosstalk) or options.dye_crosstalk < 0.0 or options.dye_crosstalk >= 0.95) return error.InvalidRenderCrosstalk;
    if (options.chroma) |settings| try settings.validate();
    if (!finite(options.highlight_target) or options.highlight_target < 0.0 or options.highlight_target >= 1.0) return error.InvalidRenderAdjustment;
    if (!finite(options.highlight_mix) or options.highlight_mix < 0.0 or options.highlight_mix > 1.0) return error.InvalidRenderAdjustment;
    if (!finite(options.neutral_white_balance) or options.neutral_white_balance < 0.0 or options.neutral_white_balance > 1.0) return error.InvalidRenderWhiteBalance;
    if (!finite(options.auto_exposure) or options.auto_exposure < 0.0 or options.auto_exposure > 1.0) return error.InvalidRenderAdjustment;
}

fn workerCountForPixels(pixel_count: usize, min_pixels: usize) usize {
    if (pixel_count < min_pixels) return 1;
    const cpu_count = std.Thread.getCpuCount() catch 1;
    if (cpu_count <= 1) return 1;
    return @min(cpu_count - 1, pixel_count / min_pixels);
}

fn displayToU16(display: f64) u16 {
    return @intFromFloat(clamp(display * 65535.0, 0.0, 65535.0));
}

fn validateWhiteBalance(strength: f64) !void {
    if (!std.math.isFinite(strength) or strength < 0.0 or strength > 1.0) return error.InvalidRenderWhiteBalance;
}

fn validatePercentile(percentile: f64) !void {
    if (!std.math.isFinite(percentile) or percentile < 0.0 or percentile > 100.0) {
        return error.InvalidRenderPercentile;
    }
}

fn percentileSampleCount(pixel_count: usize, sample_limit: usize) usize {
    if (sample_limit == exact_percentile_sample_limit or sample_limit >= pixel_count) return pixel_count;
    return @max(sample_limit, 1);
}

pub fn percentileScratchSampleCount(pixel_count: usize, sample_limit: usize) usize {
    return percentileSampleCount(pixel_count, sample_limit);
}

fn stratifiedPixelIndex(pixel_count: usize, sample_count: usize, sample_index: usize) usize {
    const start: usize = @intCast((@as(u128, sample_index) * @as(u128, pixel_count)) / @as(u128, sample_count));
    const end: usize = @intCast((@as(u128, sample_index + 1) * @as(u128, pixel_count)) / @as(u128, sample_count));
    const width = @max(end - start, 1);
    const offset: usize = @intCast(splitmix64(@intCast(sample_index)) % @as(u64, @intCast(width)));
    return @min(start + offset, pixel_count - 1);
}

fn splitmix64(seed: u64) u64 {
    var value = seed +% 0x9E3779B97F4A7C15;
    value = (value ^ (value >> 30)) *% 0xBF58476D1CE4E5B9;
    value = (value ^ (value >> 27)) *% 0x94D049BB133111EB;
    return value ^ (value >> 31);
}

fn lumaOf(weights: [3]f64, r: f64, g: f64, b: f64) f64 {
    return weights[0] * r + weights[1] * g + weights[2] * b;
}

fn pixelLuminance(r: f64, g: f64, b: f64) f64 {
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

fn percentileSortedF32(values: []const f32, percentile: f64) f64 {
    const rank = (@as(f64, @floatFromInt(values.len - 1)) * percentile) / 100.0;
    const lower: usize = @intFromFloat(@floor(rank));
    const upper: usize = @intFromFloat(@ceil(rank));
    const fraction = rank - @as(f64, @floatFromInt(lower));
    const lower_value: f64 = @floatCast(values[lower]);
    const upper_value: f64 = @floatCast(values[upper]);
    return lower_value * (1.0 - fraction) + upper_value * fraction;
}

fn lessThanF32(_: void, lhs: f32, rhs: f32) bool {
    return lhs < rhs;
}

fn clamp(value: f64, lo: f64, hi: f64) f64 {
    return @min(@max(value, lo), hi);
}

fn expectRenderDisplayFixture(path: []const u8, options: RenderToDisplayOptions) !void {
    const allocator = std.testing.allocator;
    var fixture = try numeric.loadJsonFixture(allocator, std.testing.io, path);
    defer fixture.deinit();

    const value = fixture.value();
    const actual_u16 = try allocator.alloc(u16, value.expected.len);
    defer allocator.free(actual_u16);
    try renderToDisplay(allocator, value.input, actual_u16, options);

    const actual = try allocator.alloc(f64, value.expected.len);
    defer allocator.free(actual);
    for (actual_u16, actual) |sample, *out| {
        out.* = @floatFromInt(sample);
    }
    try numeric.assertCloseSlices(value.expected, actual, value.tolerance);
}

const fixture_adjusted_options = RenderToDisplayOptions{
    .contrast = 1.25,
    .percentile_lo = 5.0,
    .percentile_hi = 95.0,
    .exposure_compensation = 0.35,
    .color_temp = 0.4,
    .color_tint = -0.25,
};

test "render to display baseline matches its regression fixture" {
    try expectRenderDisplayFixture("test/fixtures/processing/numeric/render-to-display-baseline.json", .{
        .percentile_lo = 10.0,
        .percentile_hi = 90.0,
    });
}

test "render to display adjustments match their regression fixture" {
    try expectRenderDisplayFixture("test/fixtures/processing/numeric/render-to-display-adjusted.json", fixture_adjusted_options);
}

test "render to display handles no positive luminance" {
    try expectRenderDisplayFixture("test/fixtures/processing/numeric/render-to-display-no-positive-luminance.json", .{});
}

test "render to display validates buffers and options" {
    var out: [3]u16 = undefined;
    const allocator = std.testing.allocator;
    const rgb = [_]f64{ 0.1, 0.2, 0.3 };
    try std.testing.expectError(error.InvalidRenderBuffer, renderToDisplay(allocator, &.{ 0.1, 0.2 }, &out, .{}));
    try std.testing.expectError(error.InvalidRenderPercentile, renderToDisplay(allocator, &rgb, &out, .{ .percentile_lo = -1.0 }));
    try std.testing.expectError(error.InvalidRenderContrast, renderToDisplay(allocator, &rgb, &out, .{ .contrast = 0.0 }));
    try std.testing.expectError(error.InvalidRenderFilmCurve, renderToDisplay(allocator, &rgb, &out, .{ .film_gamma = 0.0 }));
    try std.testing.expectError(error.InvalidRenderCrosstalk, renderToDisplay(allocator, &rgb, &out, .{ .dye_crosstalk = 0.95 }));
    try std.testing.expectError(error.InvalidRenderWhiteBalance, renderToDisplay(allocator, &rgb, &out, .{ .auto_white_balance = 1.5 }));
}

fn greyRamp(comptime count: usize, red_scale: f64, red_offset: f64, blue_scale: f64, blue_offset: f64) [count * 3]f64 {
    var rgb: [count * 3]f64 = undefined;
    for (0..count) |pixel| {
        const density = 0.05 + 1.2 * @as(f64, @floatFromInt(pixel)) / @as(f64, @floatFromInt(count - 1));
        rgb[pixel * 3] = red_scale * density + red_offset;
        rgb[pixel * 3 + 1] = density;
        rgb[pixel * 3 + 2] = blue_scale * density + blue_offset;
    }
    return rgb;
}

fn maxChannelSpread(rgb: []const u16) u16 {
    var spread: u16 = 0;
    var index: usize = 0;
    while (index < rgb.len) : (index += 3) {
        const lo = @min(rgb[index], @min(rgb[index + 1], rgb[index + 2]));
        const hi = @max(rgb[index], @max(rgb[index + 1], rgb[index + 2]));
        spread = @max(spread, hi - lo);
    }
    return spread;
}

test "a neutral density ramp renders neutral" {
    const rgb = greyRamp(64, 1.0, 0.0, 1.0, 0.0);
    var out: [rgb.len]u16 = undefined;
    try renderToDisplay(std.testing.allocator, &rgb, &out, .{});
    try std.testing.expectEqual(@as(u16, 0), maxChannelSpread(&out));
}

test "automatic white balance removes a per-channel density scale and offset" {
    // Red at a lower contrast and blue at a higher one than green, each with
    // its own offset: what the scanner and the light do to a grey scene.
    const rgb = greyRamp(256, 0.77, 0.03, 1.22, -0.02);
    var balanced: [rgb.len]u16 = undefined;
    var unbalanced: [rgb.len]u16 = undefined;
    try renderToDisplay(std.testing.allocator, &rgb, &balanced, .{ .percentile_lo = 0.0, .percentile_hi = 100.0 });
    try renderToDisplay(std.testing.allocator, &rgb, &unbalanced, .{ .percentile_lo = 0.0, .percentile_hi = 100.0, .auto_white_balance = 0.0 });
    try std.testing.expect(maxChannelSpread(&balanced) <= 2);
    try std.testing.expect(maxChannelSpread(&unbalanced) > 2000);
}

test "linear output is the display render before encoding, in a wide space beyond sRGB" {
    const allocator = std.testing.allocator;
    var colourful = colourfulNegative();
    var encoded: [colourful.len]u16 = undefined;
    var linear: [colourful.len]f32 = undefined;
    try renderToDisplay(allocator, &colourful, &encoded, .{});
    try renderToLinear(allocator, &colourful, &linear, .{});
    for (encoded, linear) |e, l| {
        const decoded = color.srgbToLinearValue(@as(f64, @floatFromInt(e)) / 65535.0);
        try std.testing.expectApproxEqAbs(decoded, l, 2e-4);
    }

    // In Rec. 2020 the film's saturated colours reach past sRGB's gamut.
    try renderToLinear(allocator, &colourful, &linear, .{ .primaries = .rec2020 });
    const m = rgb_space.conversion(.rec2020, .srgb);
    var outside: usize = 0;
    var pixel: usize = 0;
    while (pixel < linear.len) : (pixel += 3) {
        const srgb = rgb_space.multiplyVector(m, .{ linear[pixel], linear[pixel + 1], linear[pixel + 2] });
        if (@min(srgb[0], srgb[1], srgb[2]) < -0.01) outside += 1;
    }
    try std.testing.expect(outside > 0);

    // Shown on an sRGB screen they come into its gamut, and greys render as
    // they do in sRGB.
    try renderToLinear(allocator, &colourful, &linear, .{ .primaries = .rec2020, .output = .srgb });
    for (linear) |v| try std.testing.expect(v >= 0.0 and v <= 1.0);
    const grey = greyRamp(64, 1.0, 0.0, 1.0, 0.0);
    var narrow: [grey.len]u16 = undefined;
    var wide: [grey.len]u16 = undefined;
    try renderToDisplay(allocator, &grey, &narrow, .{});
    try renderToDisplay(allocator, &grey, &wide, .{ .primaries = .rec2020, .output = .srgb });
    for (narrow, wide) |a, b| try std.testing.expect(@abs(@as(i32, a) - @as(i32, b)) <= 8);
}

test "neutral white balance takes a cast out of greys and leaves a frame without any alone" {
    // A grey ramp with a cast in density that the automatic white balance
    // is not there to take out.
    const rgb = greyRamp(256, 1.0, 0.04, 1.0, -0.04);
    var cast: [rgb.len]u16 = undefined;
    var neutral: [rgb.len]u16 = undefined;
    try renderToDisplay(std.testing.allocator, &rgb, &cast, .{ .auto_white_balance = 0.0 });
    try renderToDisplay(std.testing.allocator, &rgb, &neutral, .{ .auto_white_balance = 0.0, .neutral_white_balance = 1.0 });
    const before = maxChannelSpread(cast[64 * 3 .. 192 * 3]);
    const after = maxChannelSpread(neutral[64 * 3 .. 192 * 3]);
    try std.testing.expect(before > 3000);
    try std.testing.expect(after * 4 < before);

    // Saturated red throughout: nothing is nearly neutral.
    var red: [64 * 3]f64 = undefined;
    for (0..64) |pixel| red[pixel * 3 ..][0..3].* = .{ 0.3, 0.9 + 0.002 * @as(f64, @floatFromInt(pixel)), 0.85 };
    var off: [red.len]u16 = undefined;
    var on: [red.len]u16 = undefined;
    try renderToDisplay(std.testing.allocator, &red, &off, .{ .auto_white_balance = 0.0 });
    try renderToDisplay(std.testing.allocator, &red, &on, .{ .auto_white_balance = 0.0, .neutral_white_balance = 1.0 });
    try std.testing.expectEqualSlices(u16, &off, &on);
}

test "automatic exposure renders a uniform grey at 18 percent and compensation in stops" {
    var rgb: [12]f64 = undefined;
    @memset(&rgb, 0.6);
    var out: [12]u16 = undefined;
    try renderToDisplay(std.testing.allocator, &rgb, &out, .{});
    const grey = displayToU16(color.linearToSrgbValue(mid_grey));
    for (out) |sample| try std.testing.expect(@abs(@as(i32, sample) - @as(i32, grey)) <= 1);

    try renderToDisplay(std.testing.allocator, &rgb, &out, .{ .exposure_compensation = 1.0 });
    const brighter = displayToU16(displayCurve(2.0 * mid_grey, 1.8));
    for (out) |sample| try std.testing.expect(@abs(@as(i32, sample) - @as(i32, brighter)) <= 1);
}

test "crosstalk grows colour differences in log exposure by one over one minus it" {
    const transform = try std.testing.allocator.create(DisplayTransform);
    defer std.testing.allocator.destroy(transform);
    var neutral = [_]f64{ 0.5, 0.5, 0.5 };
    try buildDisplayTransform(f64, std.testing.allocator, &neutral, .{ .dye_crosstalk = 0.0 }, transform);
    const pixel = [3]f64{ 0.9, 0.6, 0.4 };
    const plain = displayLogExposure(transform, pixel);
    transform.chroma_gain = 1.0 / (1.0 - 0.2);
    const unmixed = displayLogExposure(transform, pixel);
    const mean = (plain[0] + plain[1] + plain[2]) / 3.0;
    for (plain, unmixed) |before, after| {
        try std.testing.expectApproxEqAbs((before - mean) / 0.8, after - mean, 1e-12);
    }
    // Far above the toe the curve is a straight line of slope gamma.
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), filmLogExposure(1.1, transform.inv_gamma_toe, transform.toe), 1e-3);
}

test "a frame's colour is measured inside it, not on the film border" {
    // A 200x100 neutral ramp with a strongly coloured 2 px border all round.
    const width = 200;
    const height = 100;
    var rgb: [width * height * 3]f64 = undefined;
    for (0..height) |y| {
        for (0..width) |x| {
            const index = (y * width + x) * 3;
            const density = 0.05 + 1.2 * @as(f64, @floatFromInt(x)) / @as(f64, @floatFromInt(width - 1));
            const border = x < 2 or y < 2 or x >= width - 2 or y >= height - 2;
            rgb[index] = if (border) 2.5 else density;
            rgb[index + 1] = if (border) 0.01 else density;
            rgb[index + 2] = if (border) 0.01 else density;
        }
    }
    var whole: [rgb.len]u16 = undefined;
    var framed: [rgb.len]u16 = undefined;
    try renderToDisplay(std.testing.allocator, &rgb, &whole, .{ .percentile_lo = 0.0, .percentile_hi = 100.0 });
    try renderToDisplay(std.testing.allocator, &rgb, &framed, .{ .percentile_lo = 0.0, .percentile_hi = 100.0, .frame_width = width });
    // Inside the border the measured frame stays neutral; measured whole, the
    // border's red tilts it.
    const inner_spread = struct {
        fn of(out: []const u16) u16 {
            var spread: u16 = 0;
            for (2..height - 2) |y| spread = @max(spread, maxChannelSpread(out[(y * width + 2) * 3 .. (y * width + width - 2) * 3]));
            return spread;
        }
    }.of;
    try std.testing.expect(inner_spread(&framed) <= 2);
    try std.testing.expect(inner_spread(&whole) > 2000);
}

test "the curve table follows the exact curve inversion" {
    const transform = try std.testing.allocator.create(DisplayTransform);
    defer std.testing.allocator.destroy(transform);
    var rgb = [_]f64{ 0.1, 0.5, 0.9 };
    try buildDisplayTransform(f64, std.testing.allocator, &rgb, .{}, transform);
    var density: f64 = 0.0;
    while (density < 4.5) : (density += 0.0003) {
        const exact = filmLogExposure(density, transform.inv_gamma_toe, transform.toe);
        try std.testing.expectApproxEqAbs(exact, curveLookup(transform, density), 1e-4);
    }
    // Below the main table, density by density ratio down past the floor,
    // and at and below zero.
    try std.testing.expectEqual(lowCurveCellDensity(low_curve_entries - 1), curve_table_lo);
    density = curve_table_lo;
    while (density > 1e-12) : (density *= 0.9993) {
        const exact = filmLogExposure(density, transform.inv_gamma_toe, transform.toe);
        try std.testing.expectApproxEqAbs(exact, curveLookup(transform, density), 2e-6);
    }
    const just_below = std.math.nextAfter(f64, curve_table_lo, 0.0);
    try std.testing.expectApproxEqAbs(filmLogExposure(just_below, transform.inv_gamma_toe, transform.toe), curveLookup(transform, just_below), 2e-6);
    for ([_]f64{ 0.0, -0.0, -0.3, -50.0 }) |below| {
        const floor_value = filmLogExposure(below, transform.inv_gamma_toe, transform.toe);
        try std.testing.expectApproxEqAbs(floor_value, curveLookup(transform, below), 2e-6);
    }
}

test "render paths agree: u8 is the u16 output shifted, f32 within one level" {
    const allocator = std.testing.allocator;
    var fixture = try numeric.loadJsonFixture(allocator, std.testing.io, "test/fixtures/processing/numeric/render-to-display-adjusted.json");
    defer fixture.deinit();
    const value = fixture.value();

    const expected_u16 = try allocator.alloc(u16, value.expected.len);
    defer allocator.free(expected_u16);
    try renderToDisplay(allocator, value.input, expected_u16, fixture_adjusted_options);

    const preview = try allocator.alloc(u8, value.expected.len);
    defer allocator.free(preview);
    try renderToDisplayU8(allocator, value.input, preview, fixture_adjusted_options);
    for (expected_u16, preview) |sample, byte| try std.testing.expectEqual(@as(u8, @intCast(sample >> 8)), byte);

    const input_f32 = try allocator.alloc(f32, value.input.len);
    defer allocator.free(input_f32);
    for (value.input, input_f32) |sample, *out| out.* = @floatCast(sample);
    const from_f32 = try allocator.alloc(u16, value.expected.len);
    defer allocator.free(from_f32);
    try renderToDisplayU16F32(allocator, input_f32, from_f32, fixture_adjusted_options);
    for (expected_u16, from_f32) |a, b| try std.testing.expect(@abs(@as(i32, a) - @as(i32, b)) <= 1);
}

/// A 64x64 negative whose dyes vary out of step, so its positive holds
/// many hues and chromas.
fn colourfulNegative() [64 * 64 * 3]f64 {
    var rgb: [64 * 64 * 3]f64 = undefined;
    for (0..64) |y| {
        for (0..64) |x| {
            const u = @as(f64, @floatFromInt(x)) / 63.0;
            const v = @as(f64, @floatFromInt(y)) / 63.0;
            const index = (y * 64 + x) * 3;
            rgb[index] = 0.5 + 0.35 * @sin(6.0 * u + 1.0 * v);
            rgb[index + 1] = 0.5 + 0.35 * @sin(5.0 * v + 2.0);
            rgb[index + 2] = 0.5 + 0.35 * @cos(4.0 * u - 3.0 * v);
        }
    }
    return rgb;
}

test "colour contrast leaves greys alone, and its identity settings change nothing" {
    const allocator = std.testing.allocator;
    var grey = greyRamp(256, 1.0, 0.0, 1.0, 0.0);
    var plain: [256 * 3]u16 = undefined;
    var filtered: [256 * 3]u16 = undefined;
    try renderToDisplay(allocator, &grey, &plain, .{ .auto_white_balance = 0.0 });
    try renderToDisplay(allocator, &grey, &filtered, .{ .auto_white_balance = 0.0, .chroma = .{} });
    try std.testing.expectEqualSlices(u16, &plain, &filtered);

    var colourful = colourfulNegative();
    var plain_colour: [64 * 64 * 3]u16 = undefined;
    var identity: [64 * 64 * 3]u16 = undefined;
    var contrast: [64 * 64 * 3]u16 = undefined;
    try renderToDisplay(allocator, &colourful, &plain_colour, .{});
    try renderToDisplay(allocator, &colourful, &identity, .{ .chroma = .{ .hue = 0.0, .chroma = 0.0, .boost = 0.0, .gain = 0.0 } });
    try std.testing.expectEqualSlices(u16, &plain_colour, &identity);
    try renderToDisplay(allocator, &colourful, &contrast, .{ .chroma = .{}, .image_width = 64 });
    var changed: usize = 0;
    for (0..64 * 64) |pixel| {
        if (!std.mem.eql(u16, plain_colour[pixel * 3 ..][0..3], contrast[pixel * 3 ..][0..3])) changed += 1;
    }
    try std.testing.expect(changed > 64 * 64 / 4);

    var u8_out: [64 * 64 * 3]u8 = undefined;
    try renderToDisplayU8(allocator, &colourful, &u8_out, .{ .chroma = .{}, .image_width = 64 });
    for (contrast, u8_out) |sample, byte| try std.testing.expectEqual(@as(u8, @intCast(sample >> 8)), byte);
    try std.testing.expectError(error.InvalidChromaSetting, renderToDisplay(allocator, &colourful, &contrast, .{ .chroma = .{ .gain = 0.9 } }));
}

test "highlight placement at part strength moves exposure part way" {
    const allocator = std.testing.allocator;
    var colourful = colourfulNegative();
    var plain: [64 * 64 * 3]u16 = undefined;
    var full: [64 * 64 * 3]u16 = undefined;
    var none: [64 * 64 * 3]u16 = undefined;
    var half: [64 * 64 * 3]u16 = undefined;
    try renderToDisplay(allocator, &colourful, &plain, .{});
    try renderToDisplay(allocator, &colourful, &full, .{ .highlight_target = 0.6 });
    try renderToDisplay(allocator, &colourful, &none, .{ .highlight_target = 0.6, .highlight_mix = 0.0 });
    try renderToDisplay(allocator, &colourful, &half, .{ .highlight_target = 0.6, .highlight_mix = 0.5 });
    try std.testing.expectEqualSlices(u16, &plain, &none);
    var sum = [3]u64{ 0, 0, 0 };
    for (plain, full, half) |p, f, h| {
        sum[0] += p;
        sum[1] += f;
        sum[2] += h;
    }
    try std.testing.expect((sum[2] > sum[0]) == (sum[1] > sum[0]));
    try std.testing.expect(@min(sum[0], sum[1]) < sum[2] and sum[2] < @max(sum[0], sum[1]));
}

test "highlight-targeted exposure puts the 99th percentile of lightness at the target" {
    const allocator = std.testing.allocator;
    var colourful = colourfulNegative();
    var out: [64 * 64 * 3]u16 = undefined;
    for ([_]f64{ 0.6, 0.8 }) |target| {
        try renderToDisplay(allocator, &colourful, &out, .{ .highlight_target = target });
        var lightness: [64 * 64]f64 = undefined;
        for (&lightness, 0..) |*l, pixel| {
            var linear: [3]f64 = undefined;
            for (&linear, 0..) |*v, channel| v.* = color.srgbToLinearValue(@as(f64, @floatFromInt(out[pixel * 3 + channel])) / 65535.0);
            l.* = std.math.cbrt(pixelLuminance(linear[0], linear[1], linear[2]));
        }
        std.mem.sort(f64, &lightness, {}, std.sort.asc(f64));
        try std.testing.expectApproxEqAbs(target, lightness[lightness.len * 99 / 100], 0.01);
    }
}

test "a positive's automatic exposure and white balance measure it" {
    const allocator = std.testing.allocator;
    // A grey scene a stop and a half under, with a warm cast: log exposures.
    const count = 64;
    var scene: [count * 3]f64 = undefined;
    for (0..count) |i| {
        const level = @log10(0.18 / 2.8) + 0.3 * (@as(f64, @floatFromInt(i % 8)) / 7.0 - 0.5);
        scene[i * 3] = level + 0.05;
        scene[i * 3 + 1] = level;
        scene[i * 3 + 2] = level - 0.05;
    }
    var as_shot: [count * 3]u16 = undefined;
    try renderToDisplay(allocator, &scene, &as_shot, .{ .input = .positive, .auto_exposure = 0.0, .auto_white_balance = 0.0, .dye_crosstalk = 0.0, .primaries = .srgb });
    var automatic: [count * 3]u16 = undefined;
    try renderToDisplay(allocator, &scene, &automatic, .{ .input = .positive, .auto_exposure = 1.0, .auto_white_balance = 1.0, .dye_crosstalk = 0.0, .primaries = .srgb });
    // Brighter, and the cast gone.
    var as_shot_green: u64 = 0;
    var automatic_green: u64 = 0;
    var cast: i64 = 0;
    for (0..count) |i| {
        as_shot_green += as_shot[i * 3 + 1];
        automatic_green += automatic[i * 3 + 1];
        cast += @intCast(@abs(@as(i64, automatic[i * 3]) - @as(i64, automatic[i * 3 + 2])));
    }
    try std.testing.expect(automatic_green > as_shot_green + count * 4000);
    try std.testing.expect(@divTrunc(cast, count) < 500);
}
