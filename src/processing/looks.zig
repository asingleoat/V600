//! Built-in looks: named sets of a frame's own render settings
//! (frame_adjust.zig) for the UI to apply to frames.

const std = @import("std");

const config = @import("config.zig");
const frame_adjust = @import("frame_adjust.zig");

pub const Setting = struct { key: frame_adjust.Key, value: f64 };

pub const Look = struct {
    name: [:0]const u8,
    description: []const u8,
    settings: []const Setting,

    /// The look as a frame's own settings, every one of them: those it
    /// does not name take Standard's, not the defaults (which are Pastel's)
    /// or processing.toml's, so a look comes out the same whatever those
    /// are. The frame's strength is left as it is.
    pub fn adjustments(self: Look) frame_adjust.Adjustments {
        var result = frame_adjust.Adjustments{};
        for (standard.settings) |setting| result.set(setting.key, setting.value);
        for (self.settings) |setting| result.set(setting.key, setting.value);
        return result;
    }
};

/// The plain render: contrast 1.8 through 18% grey, automatic exposure to
/// an 18% log-average, white balance from black and white points and
/// neutral surfaces, no cast, no colour contrast. The defaults before
/// Pastel, and what every look starts from.
pub const standard = Look{
    .name = "Standard",
    .description = "The plain render: medium contrast, automatic exposure to an 18% average, neutral colour, no colour contrast",
    .settings = &.{
        .{ .key = .render_contrast, .value = 1.8 },
        .{ .key = .dye_crosstalk, .value = 0.2 },
        .{ .key = .render_percentile_lo, .value = 0.5 },
        .{ .key = .render_percentile_hi, .value = 99.5 },
        .{ .key = .exposure_compensation, .value = 0.0 },
        .{ .key = .auto_exposure, .value = 1.0 },
        .{ .key = .render_highlight_target, .value = 0.0 },
        .{ .key = .auto_white_balance, .value = 1.0 },
        .{ .key = .neutral_white_balance, .value = 1.0 },
        .{ .key = .film_gamma, .value = 0.55 },
        .{ .key = .film_toe, .value = 0.25 },
        .{ .key = .color_temp, .value = 0.0 },
        .{ .key = .color_tint, .value = 0.0 },
        .{ .key = .color_contrast, .value = 0.0 },
        .{ .key = .color_contrast_families, .value = 12.0 },
        .{ .key = .color_contrast_target, .value = 0.0 },
        .{ .key = .color_contrast_gain, .value = 0.4 },
        .{ .key = .color_contrast_boost, .value = 0.3 },
        .{ .key = .color_contrast_radius, .value = 0.025 },
        .{ .key = .color_cohesion_hue, .value = 0.7 },
        .{ .key = .color_cohesion_chroma, .value = 0.55 },
    },
};

/// Muted, airy colour: soft contrast and highlights held off white
/// (0.84), a warm cast, and colour contrast that lifts muted frames to a
/// pastel colourfulness without adding to colourful ones. Fitted to the
/// colour signature of a reference photograph on the owner's frames.
pub const pastel = Look{
    .name = "Pastel",
    .description = "Muted, airy colour: soft contrast, highlights held off white, and colour contrast that brings muted frames up to a pastel colourfulness without adding to colourful ones",
    .settings = &.{
        .{ .key = .render_contrast, .value = 1.02 },
        .{ .key = .dye_crosstalk, .value = 0.05 },
        .{ .key = .render_percentile_lo, .value = 3.7 },
        .{ .key = .render_percentile_hi, .value = 96.7 },
        .{ .key = .exposure_compensation, .value = 0.0 },
        .{ .key = .render_highlight_target, .value = 0.84 },
        .{ .key = .auto_white_balance, .value = 0.99 },
        .{ .key = .film_gamma, .value = 0.6 },
        .{ .key = .film_toe, .value = 0.23 },
        .{ .key = .color_temp, .value = 0.26 },
        .{ .key = .color_tint, .value = -0.08 },
        .{ .key = .color_contrast, .value = 1.0 },
        .{ .key = .color_contrast_gain, .value = 0.5 },
        .{ .key = .color_contrast_boost, .value = 0.15 },
        .{ .key = .color_contrast_radius, .value = 0.035 },
        .{ .key = .color_cohesion_hue, .value = 0.85 },
        .{ .key = .color_cohesion_chroma, .value = 0.3 },
        .{ .key = .color_contrast_target, .value = 0.052 },
    },
};

/// Richer colour and a little more contrast, still true to life:
/// highlights at 0.90 (which also keeps bright skin from clipping), no
/// colour cast, and colour contrast that lifts muted frames toward a
/// vivid colourfulness without adding to colourful ones.
pub const vivid = Look{
    .name = "Vivid",
    .description = "Richer colour and a little more contrast, still true to life: highlights held just below white, no colour cast, and colour contrast that lifts muted frames without adding to colourful ones",
    .settings = &.{
        .{ .key = .render_contrast, .value = 2.0 },
        .{ .key = .dye_crosstalk, .value = 0.25 },
        .{ .key = .render_highlight_target, .value = 0.90 },
        .{ .key = .color_contrast, .value = 1.0 },
        .{ .key = .color_contrast_gain, .value = 0.4 },
        .{ .key = .color_contrast_boost, .value = 0.3 },
        .{ .key = .color_contrast_radius, .value = 0.03 },
        .{ .key = .color_cohesion_hue, .value = 0.5 },
        .{ .key = .color_cohesion_chroma, .value = 0.3 },
        .{ .key = .color_contrast_target, .value = 0.085 },
    },
};

pub const all = [_]Look{ pastel, vivid, standard };

/// A digital positive as it is: no automatic exposure or white balance,
/// the display curve it was decoded at, no colour contrast. Positives
/// start from it; every setting then moves away from the file.
pub const as_shot = Look{
    .name = "As Shot",
    .description = "The image as it is: no automatic exposure or white balance, and its own contrast and colour. Every setting moves away from it",
    .settings = &.{
        .{ .key = .render_contrast, .value = @import("render.zig").positive_contrast },
        .{ .key = .dye_crosstalk, .value = 0.0 },
        .{ .key = .auto_exposure, .value = 0.0 },
        .{ .key = .auto_white_balance, .value = 0.0 },
        .{ .key = .neutral_white_balance, .value = 0.0 },
    },
};

/// A camera raw as shot: the camera's exposure and white balance, through
/// Standard's display curve (a raw is scene light, so it needs one), with
/// nothing measured from the picture.
pub const as_shot_raw = Look{
    .name = "As Shot",
    .description = "The raw as the camera exposed it, in the camera's white balance, through the standard display curve: no automatic exposure or white balance. Every setting moves away from it",
    .settings = &.{
        .{ .key = .dye_crosstalk, .value = 0.0 },
        .{ .key = .auto_exposure, .value = 0.0 },
        .{ .key = .auto_white_balance, .value = 0.0 },
        .{ .key = .neutral_white_balance, .value = 0.0 },
    },
};

/// The look a positive starts from: a raw's (scene-linear) or a finished
/// image's.
pub fn asShot(scene_linear: bool) Look {
    return if (scene_linear) as_shot_raw else as_shot;
}

/// A look as positives take it: crosstalk, which on a positive has no dyes
/// to separate and only pushes colours apart, left at 0 for the person to
/// raise. White balance stays the look's own (film-style, automatic).
fn forPositives(comptime look: Look) Look {
    const settings = comptime blk: {
        var out: [look.settings.len + 1]Setting = undefined;
        var n: usize = 0;
        for (look.settings) |setting| {
            if (setting.key == .dye_crosstalk) continue;
            out[n] = setting;
            n += 1;
        }
        out[n] = .{ .key = .dye_crosstalk, .value = 0.0 };
        n += 1;
        const kept = out[0..n].*;
        break :blk kept;
    };
    return .{ .name = look.name, .description = look.description, .settings = &settings };
}

const pastel_positive = forPositives(pastel);
const vivid_positive = forPositives(vivid);

/// The presets offered for positives.
pub fn positivePresets(scene_linear: bool) [3]Look {
    return .{ asShot(scene_linear), pastel_positive, vivid_positive };
}

test "positives take the presets without crosstalk, with their own white balance" {
    for (positivePresets(true)[1..]) |look| {
        const adjustments = look.adjustments();
        try std.testing.expectEqual(@as(?f64, 0.0), adjustments.get(.dye_crosstalk));
        try std.testing.expect(adjustments.get(.auto_white_balance).? > 0.9);
    }
    try std.testing.expectEqual(@as(?f64, 2.0), vivid_positive.adjustments().get(.render_contrast));
    try std.testing.expectEqual(@as(?f64, 0.0), as_shot_raw.adjustments().get(.auto_white_balance));
}

test "a look sets every setting, the ones it does not name to Standard's, whatever the defaults" {
    const adjustments = vivid.adjustments();
    try std.testing.expectEqual(@as(?f64, 0.90), adjustments.get(.render_highlight_target));
    try std.testing.expectEqual(@as(?f64, 0.0), adjustments.get(.color_temp));
    try std.testing.expectEqual(@as(?f64, 0.55), adjustments.get(.film_gamma));
    try std.testing.expectEqual(@as(?f64, 12.0), adjustments.get(.color_contrast_families));
    try std.testing.expectEqual(@as(?f64, 0.26), pastel.adjustments().get(.color_temp));
    for (all) |look| try std.testing.expectEqual(@as(?f64, 1.0), look.adjustments().get(.neutral_white_balance));
    // Pastel is the default look: the built-in defaults are its settings.
    for (pastel.settings) |setting| {
        const default = config.defaultValue(@tagName(setting.key)).?;
        try std.testing.expectApproxEqAbs(setting.value, default.asFloat(), 1e-12);
    }
}
