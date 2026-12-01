//! The Frame view: one frame of the loaded scan at a time, its look edited
//! with a live preview. The preview is the frame cut from the strip
//! preview and rendered as its export is, with the frame's own settings
//! (see frame_preview_worker.zig); edits are the frame's own overrides of
//! processing.toml, saved beside the scan.

const std = @import("std");
const cerealgrain = @import("cerealgrain");
const c = @import("sdl_nuklear.zig").c;
const chrome = @import("chrome.zig");

const layoutRow = chrome.layoutRow;
const tooltip = chrome.tooltip;
const nkBool = chrome.nkBool;
const State = cerealgrain.native_ui.State;
const Key = cerealgrain.processing.frame_adjust.Key;
const preview_worker = cerealgrain.native_ui_frame_preview_worker;
const film_stocks = cerealgrain.processing.film_stocks;
const looks = cerealgrain.processing.looks;

/// The canvas, or with a look pinned, its two halves: the frame in the
/// pinned look on the left, in the look being edited on the right.
pub fn canvasBoxes(renderer: *c.SDL_Renderer, model: *const State) ?struct { main: c.SDL_FRect, compare: ?c.SDL_FRect } {
    const out = chrome.renderLogicalSize(renderer) orelse return null;
    const area = chrome.canvasArea(out.w, out.h);
    const full = c.SDL_FRect{ .x = @floatCast(area.x), .y = @floatCast(area.y), .w = @floatFromInt(area.w), .h = @floatFromInt(area.h) };
    if (model.pinnedLookShown() == null) return .{ .main = full, .compare = null };
    const half = full.w / 2.0;
    return .{
        .main = .{ .x = full.x + half, .y = full.y, .w = half, .h = full.h },
        .compare = .{ .x = full.x, .y = full.y, .w = half, .h = full.h },
    };
}

/// The Frame view's preview: its worker, and the texture of the last
/// render shown.
pub const FramePreview = struct {
    worker: preview_worker.Worker,
    texture: ?*c.SDL_Texture = null,
    width: usize = 0,
    height: usize = 0,
    shown: ?preview_worker.Key = null,
    /// The render running, so a changed look waits for it, then starts.
    pending: ?preview_worker.Key = null,
    estimated_dmin: bool = false,
    failed: bool = false,
    /// The screen's gamut: Display P3 when the renderer draws in extended
    /// linear sRGB (macOS), else sRGB.
    screen: cerealgrain.processing.rgb_space.Space = .srgb,
    wide_texture: bool = false,

    pub fn init(allocator: std.mem.Allocator, screen: cerealgrain.processing.rgb_space.Space) FramePreview {
        return .{ .worker = preview_worker.Worker.init(allocator), .screen = screen };
    }

    pub fn deinit(self: *FramePreview) void {
        self.worker.deinit();
        if (self.texture) |texture| c.SDL_DestroyTexture(texture);
        self.texture = null;
    }

    /// Takes a finished render, and starts the next when the frame or its
    /// look changed. Runs every UI frame while the view is shown.
    pub fn update(self: *FramePreview, renderer: *c.SDL_Renderer, model: *const State, proof: ?preview_worker.Proof) !void {
        try self.updateTo(renderer, model, wantedKey(model, proof));
    }

    /// As `update`, for the render `wanted` (null: nothing to render).
    pub fn updateTo(self: *FramePreview, renderer: *c.SDL_Renderer, model: *const State, wanted: ?preview_worker.Key) !void {
        if (self.worker.take() catch blk: {
            self.failed = true;
            self.pending = null;
            break :blk null;
        }) |result| {
            defer self.worker.allocator.free(result.pixels);
            self.pending = null;
            self.failed = false;
            try self.install(renderer, result);
        }
        var key = wanted orelse return;
        key.screen = self.screen;
        if (self.shown) |current| if (current.eql(key)) return;
        if (self.pending != null) return;
        const preview = model.processing_preview.?;
        const source = if (self.worker.hasCrop(key.crop))
            null
        else
            try (try preview_worker.CropSource.copy(self.worker.allocator, preview.preview_raw, preview.preview_width, preview.preview_height, key.crop.rect))
                .withEncoding(self.worker.allocator, if (key.crop.positive) model.positive_encoding else .{ .display = null });
        if (try self.worker.start(key, source)) self.pending = key;
    }

    fn install(self: *FramePreview, renderer: *c.SDL_Renderer, result: preview_worker.Result) !void {
        const wide = result.key.screen != .srgb;
        if (self.texture == null or self.width != result.width or self.height != result.height or self.wide_texture != wide) {
            if (self.texture) |texture| c.SDL_DestroyTexture(texture);
            self.texture = null;
            self.texture = (if (wide)
                chrome.createExtendedTexture(renderer, result.width, result.height)
            else
                c.SDL_CreateTexture(renderer, c.SDL_PIXELFORMAT_RGB24, c.SDL_TEXTUREACCESS_STATIC, @intCast(result.width), @intCast(result.height))) orelse
                return error.SdlFrameTextureFailed;
            self.width = result.width;
            self.height = result.height;
            self.wide_texture = wide;
        }
        const pitch: usize = result.width * @as(usize, if (wide) 8 else 3);
        if (!c.SDL_UpdateTexture(self.texture.?, null, result.pixels.ptr, @intCast(pitch))) return error.SdlFrameTextureFailed;
        self.shown = result.key;
        self.estimated_dmin = result.estimated_dmin;
    }

    /// Draws the frame as large as fits `box`.
    pub fn render(self: *const FramePreview, renderer: *c.SDL_Renderer, box: c.SDL_FRect) void {
        const texture = self.texture orelse return;
        const margin: f32 = chrome.runtime_ui_config.metrics().margin;
        const box_w = box.w - 2.0 * margin;
        const box_h = box.h - 2.0 * margin;
        if (box_w <= 0 or box_h <= 0) return;
        const scale = @min(box_w / @as(f32, @floatFromInt(self.width)), box_h / @as(f32, @floatFromInt(self.height)));
        const w = @as(f32, @floatFromInt(self.width)) * scale;
        const h = @as(f32, @floatFromInt(self.height)) * scale;
        const rect = c.SDL_FRect{
            .x = box.x + margin + (box_w - w) / 2.0,
            .y = box.y + margin + (box_h - h) / 2.0,
            .w = w,
            .h = h,
        };
        _ = c.SDL_RenderTexture(renderer, texture, null, &rect);
    }
};

/// The render the Frame view should show now, or null with no frame.
pub fn wantedKey(model: *const State, proof: ?preview_worker.Proof) ?preview_worker.Key {
    if (model.process_selection_count == 0) return null;
    var key = keyFor(model, @min(model.frame_view_index, model.process_selection_count - 1), proof) orelse return null;
    if (model.show_before) key.render_options = model.beforeRenderOptions();
    return key;
}

/// The render of frame `index` with its own look.
pub fn keyFor(model: *const State, index: usize, proof: ?preview_worker.Proof) ?preview_worker.Key {
    const preview = model.processing_preview orelse return null;
    if (index >= model.process_selection_count or preview.preview_raw.len == 0) return null;
    const selection = model.process_selections[index];
    if (!(selection.w >= 2.0 and selection.h >= 2.0)) return null;
    const coeffs = stockCoefficients(model);
    const render_options = model.frameRenderOptions(index);
    return .{
        .crop = .{
            .positive = model.isPositive(),
            .primaries = render_options.primaries,
            .generation = model.processingGeneration(),
            .raw_ptr = @intFromPtr(preview.preview_raw.ptr),
            .rect = .{
                .cx = selection.x + selection.w / 2.0,
                .cy = selection.y + selection.h / 2.0,
                .w = selection.w,
                .h = selection.h,
                .angle = selection.angle * 180.0 / std.math.pi,
                .rotation = selection.rotation,
            },
            .coeffs = coeffs,
            .dmin = model.processing.dmin,
        },
        .render_options = render_options,
        .proof = proof,
    };
}

/// The active stock's colour coefficients; Kodak Gold without one, as
/// exports invert.
pub fn stockCoefficients(model: *const State) film_stocks.Coefficients {
    if (model.activeStock()) |name| {
        if (model.processing_config.availableStock(name)) |stock| {
            if (stock.has_coeffs) return stock.coeffs;
        }
    }
    return film_stocks.kodak_gold_coeffs;
}

pub const Action = enum { none, export_frame };

const Slider = struct {
    label: [*:0]const u8,
    key: Key,
    min: f32,
    max: f32,
    step: f32,
    help: []const u8,
};

const tone_sliders = [_]Slider{
    .{ .label = "Contrast", .key = .render_contrast, .min = 1.0, .max = 3.0, .step = 0.05, .help = "Contrast of the display curve through 18% grey. 1 is gentle; higher values deepen shadows and brighten highlights" },
    .{ .label = "Highlights", .key = .render_highlight_target, .min = 0.0, .max = 0.98, .step = 0.01, .help = "Where automatic exposure puts the frame's highlights (its 99th percentile of lightness, 0 to 1): 0.84 keeps skies airy but off white. It moves exposure at most two stops from the usual automatic exposure. 0 instead puts the frame's average at 18% grey" },
    .{ .label = "Exposure", .key = .exposure_compensation, .min = -3.0, .max = 3.0, .step = 0.1, .help = "In stops, on top of automatic exposure. Positive values brighten" },
    .{ .label = "Auto exposure", .key = .auto_exposure, .min = 0.0, .max = 1.0, .step = 0.05, .help = "How much automatic exposure applies: 1 places the frame's highlights, or its average, as above; 0 keeps the image's own exposure, as a digital positive comes" },
};

const film_sliders = [_]Slider{
    .{ .label = "Color separation", .key = .dye_crosstalk, .min = 0.0, .max = 0.5, .step = 0.02, .help = "Dye crosstalk to undo: the scan sees each dye partly through the others, which mutes colour. Higher values restore more colour" },
    .{ .label = "Film contrast", .key = .film_gamma, .min = 0.3, .max = 1.0, .step = 0.01, .help = "The film's gamma, density per decade of exposure, that the inversion undoes. Lower values give the positive more contrast" },
    .{ .label = "Film toe", .key = .film_toe, .min = 0.05, .max = 0.6, .step = 0.01, .help = "How gradually the film's curve rises from its base, in the shadows. Higher values lift and soften the deep shadows" },
};

const white_point_sliders = [_]Slider{
    .{ .label = "Black %", .key = .render_percentile_lo, .min = 0.0, .max = 5.0, .step = 0.1, .help = "Percentile of each channel used as its black point for Auto WB. Higher values ignore more dark outliers" },
    .{ .label = "White %", .key = .render_percentile_hi, .min = 95.0, .max = 100.0, .step = 0.1, .help = "Percentile of each channel used as its white point for Auto WB. Lower values ignore more bright outliers such as specular highlights" },
};

const balance_sliders = [_]Slider{
    .{ .label = "Temp", .key = .color_temp, .min = -1.0, .max = 1.0, .step = 0.05, .help = "From blue to yellow; 0 is neutral. The pad's horizontal axis" },
    .{ .label = "Tint", .key = .color_tint, .min = -1.0, .max = 1.0, .step = 0.05, .help = "From green to magenta; 0 is neutral. The pad's vertical axis" },
};

const contrast_sliders = [_]Slider{
    .{ .label = "Local", .key = .color_contrast_gain, .min = 0.0, .max = 0.5, .step = 0.05, .help = "How much chroma differences between shades near each colour's centre grow. 0 keeps them as they are" },
    .{ .label = "Boost", .key = .color_contrast_boost, .min = 0.0, .max = 0.8, .step = 0.05, .help = "How much the frame's main colours gain chroma, each shade along its own hue, so greys and other colours keep theirs. 0 keeps each colour's saturation" },
    .{ .label = "Hue pull", .key = .color_cohesion_hue, .min = 0.0, .max = 1.0, .step = 0.05, .help = "How far each shade's hue moves toward its colour's. Higher makes each colour more even in hue" },
    .{ .label = "Chroma pull", .key = .color_cohesion_chroma, .min = 0.0, .max = 1.0, .step = 0.05, .help = "How far each shade's chroma moves toward its colour's, outside the core" },
};

/// The Frame view's panel: the frame picker, the frame's look, and export.
pub fn drawPanel(
    ctx: *c.struct_nk_context,
    model: *State,
    allocator: std.mem.Allocator,
    io: std.Io,
    config_path: []const u8,
    export_active: bool,
    /// What the folder's look is called: the roll's, or the scans folder's.
    folder_label: [*:0]const u8,
) Action {
    const count = model.process_selection_count;
    layoutRow(ctx, 24.0, 1);
    c.nk_label(ctx, if (model.isPositive()) "Images" else "Frames", c.NK_TEXT_LEFT);
    if (model.processing_preview == null) {
        chrome.drawWrappedText(ctx, "No scan open");
        return .none;
    }
    if (count == 0) {
        chrome.drawWrappedText(ctx, "No frames yet");
        return .none;
    }
    if (model.frame_view_index >= count) model.frame_view_index = count - 1;
    const index = model.frame_view_index;

    layoutRow(ctx, 28.0, 3);
    if (model.isPositive()) {
        // Each positive is one frame: Prev and Next step through the files.
        const nav = model.processingNavigationInfo();
        if (c.nk_button_label(ctx, "Prev") != 0) model.image_step_request = -1;
        var position_buffer: [32]u8 = undefined;
        chrome.drawText(ctx, std.fmt.bufPrint(&position_buffer, "Image {d} of {d}", .{ nav.image_idx + 1, nav.image_count }) catch "");
        if (c.nk_button_label(ctx, "Next") != 0) model.image_step_request = 1;
    } else {
        if (c.nk_button_label(ctx, "Prev") != 0 and index > 0) model.frame_view_index -= 1;
        var position_buffer: [32]u8 = undefined;
        chrome.drawText(ctx, std.fmt.bufPrint(&position_buffer, "Frame {d} of {d}", .{ index + 1, count }) catch "");
        if (c.nk_button_label(ctx, "Next") != 0 and index + 1 < count) model.frame_view_index += 1;
    }
    // Nothing here changes size as settings change: the panel never moves
    // under the pointer.
    const positive = model.isPositive();
    layoutRow(ctx, 24.0, 1);
    tooltip(ctx, "Hold \\ to see the frame without this look. A circular arrow by a setting: this look's own value, click it to reset. A blue dot: the roll's look's value");
    c.nk_label(ctx, "Look", c.NK_TEXT_LEFT);
    chrome.layoutRowRatios(ctx, 28.0, &apply_row_ratios);
    tooltip(ctx, "Which look the settings below change: each frame renders with the defaults, then the roll's look, then its own, each at its strength");
    c.nk_label(ctx, "Apply to", c.NK_TEXT_LEFT);
    if (chrome.optionClicked(ctx, "This Frame", model.look_target == .frame)) model.look_target = .frame;
    if (chrome.optionClicked(ctx, std.mem.span(folder_label), model.look_target == .folder)) model.look_target = .folder;
    const positive_presets = looks.positivePresets(model.positiveSceneLinear());
    const presets: []const looks.Look = if (positive) &positive_presets else &looks.all;
    chrome.layoutRowRatios(ctx, 28.0, &preset_row_ratios);
    c.nk_label(ctx, "Preset", c.NK_TEXT_LEFT);
    for (presets) |look| {
        tooltip(ctx, look.description);
        if (c.nk_button_label(ctx, look.name.ptr) != 0) {
            const target = model.lookAdjustments(index);
            const strength = target.get(.look_mix);
            target.* = look.adjustments();
            target.set(.look_mix, strength);
            model.markLookDirty();
        }
    }
    drawSlider(ctx, model, index, .{ .label = "Strength", .key = .look_mix, .min = 0.0, .max = 1.0, .step = 0.05, .help = "From the look under it (0) to all of it (1). Each setting goes part way; highlight placement and colour contrast fade in what they do. Keeps its value when you pick another preset" });
    for (tone_sliders) |slider| drawSlider(ctx, model, index, slider);

    layoutRow(ctx, 24.0, 1);
    c.nk_label(ctx, "Film", c.NK_TEXT_LEFT);
    for (film_sliders) |slider| {
        if (!positive) {
            drawSlider(ctx, model, index, slider);
        } else if (slider.key == .dye_crosstalk) {
            // A positive has no dyes to separate: the same step only pushes
            // colours apart.
            var positive_slider = slider;
            positive_slider.help = "Pushes each colour further from grey, a saturation boost: a positive has no dyes to separate. 0 keeps the image's own colour";
            drawSlider(ctx, model, index, positive_slider);
        } else {
            // Greyed, so the panel is the same for film and positives: a
            // positive skips the film curve, so these change nothing.
            var film_only = slider;
            film_only.help = "Film only: a positive has no film curve to invert";
            c.nk_widget_disable_begin(ctx);
            drawSlider(ctx, model, index, film_only);
            c.nk_widget_disable_end(ctx);
        }
    }

    layoutRow(ctx, 24.0, 1);
    c.nk_label(ctx, "Color Balance", c.NK_TEXT_LEFT);
    {
        // A positive's own white balance (a raw's from the camera), or the
        // film-style automatic balance below. Greyed for film, which has
        // none of its own.
        const camera = positive and model.lookSetting(index, .auto_white_balance) == 0.0 and model.lookSetting(index, .neutral_white_balance) == 0.0;
        layoutRow(ctx, 24.0, 1);
        if (!positive) c.nk_widget_disable_begin(ctx);
        tooltip(ctx, if (positive) "The white balance the photo came with: the camera's, for a raw. Unticked, Auto WB and Neutral WB balance it as they do film" else "Photos only: film has no white balance of its own");
        var camera_on = nkBool(camera);
        if (c.nk_checkbox_label(ctx, "Camera WB", &camera_on) != 0 and positive) {
            const film_style: f64 = if (camera_on != 0) 0.0 else 1.0;
            model.setLookSetting(index, .auto_white_balance, film_style);
            model.setLookSetting(index, .neutral_white_balance, film_style);
        }
        if (!positive) c.nk_widget_disable_end(ctx);
    }
    drawSlider(ctx, model, index, .{ .label = "Auto WB", .key = .auto_white_balance, .min = 0.0, .max = 1.0, .step = 0.05, .help = "Gives every channel its own black and white point so neutral shadows and highlights come out neutral. 0 is off, for scenes whose darkest and brightest parts are not neutral, like sunsets" });
    drawSlider(ctx, model, index, .{ .label = "Neutral WB", .key = .neutral_white_balance, .min = 0.0, .max = 1.0, .step = 0.05, .help = "Then takes the cast of the frame's nearly neutral surfaces (greys, whites, glass) out, keeping brightness. Frames with little that is nearly neutral are left alone" });
    var temp: f32 = @floatCast(model.lookSetting(index, .color_temp));
    var tint: f32 = @floatCast(model.lookSetting(index, .color_tint));
    if (colorPad(ctx, &temp, &tint)) {
        model.setLookSetting(index, .color_temp, kept(temp));
        model.setLookSetting(index, .color_tint, kept(tint));
    }
    for (balance_sliders) |slider| drawSlider(ctx, model, index, slider);
    if (c.nk_tree_push_hashed(ctx, c.NK_TREE_NODE, "Advanced", c.NK_MINIMIZED, "balance-advanced", 16, 0) != 0) {
        defer c.nk_tree_pop(ctx);
        for (white_point_sliders) |slider| drawSlider(ctx, model, index, slider);
    }

    layoutRow(ctx, 24.0, 1);
    c.nk_label(ctx, "Color Contrast", c.NK_TEXT_LEFT);
    settingRow(ctx, model, index, .color_contrast);
    tooltip(ctx, "Finds the frame's colourful objects (skin, sky, foliage) and spreads the shades of each apart in chroma around a richer centre, keeping hue and lightness. Greys are left alone");
    var contrast_on = nkBool(model.lookSetting(index, .color_contrast) != 0.0);
    if (c.nk_checkbox_label(ctx, "Color contrast", &contrast_on) != 0) {
        model.setLookSetting(index, .color_contrast, if (contrast_on != 0) 1.0 else 0.0);
    }
    {
        var target = shown(model.lookSetting(index, .color_contrast_target) * 1000.0);
        const target_before = target;
        settingRow(ctx, model, index, .color_contrast_target);
        tooltip(ctx, "How colourful to make muted frames, in thousandths of Oklab chroma (the frame's 90th percentile): the boost rises only as far as needed, and never past Boost; an already colourful frame gets none. 0 always applies Boost");
        c.nk_property_float(ctx, "Colorfulness", 0.0, &target, 150.0, 1.0, 0.25);
        if (@abs(target - target_before) > 0.000001) model.setLookSetting(index, .color_contrast_target, @round(@as(f64, target)) / 1000.0);
    }
    if (c.nk_tree_push_hashed(ctx, c.NK_TREE_NODE, "Advanced", c.NK_MINIMIZED, "contrast-advanced", 17, 0) != 0) {
        defer c.nk_tree_pop(ctx);
        var families: c_int = @intFromFloat(@round(model.lookSetting(index, .color_contrast_families)));
        const families_before = families;
        settingRow(ctx, model, index, .color_contrast_families);
        tooltip(ctx, "The most colours to find in the frame, the most common kept. Fewer leaves the rarer colours to the pull of the main ones, or alone when far from them");
        c.nk_property_int(ctx, "Colors", 1, &families, 12, 1, 1);
        if (families != families_before) model.setLookSetting(index, .color_contrast_families, @floatFromInt(families));
        drawSlider(ctx, model, index, contrast_sliders[0]);
        drawSlider(ctx, model, index, contrast_sliders[1]);
        var core = shown(model.lookSetting(index, .color_contrast_radius) * 1000.0);
        const core_before = core;
        settingRow(ctx, model, index, .color_contrast_radius);
        tooltip(ctx, "Size of the region about each colour's centre whose chroma differences grow, in thousandths of Oklab. It shrinks where colours crowd each other or the greys");
        c.nk_property_float(ctx, "Core", 0.0, &core, 80.0, 1.0, 0.25);
        if (@abs(core - core_before) > 0.000001) model.setLookSetting(index, .color_contrast_radius, @round(@as(f64, core)) / 1000.0);
        drawSlider(ctx, model, index, contrast_sliders[2]);
        drawSlider(ctx, model, index, contrast_sliders[3]);
    }

    layoutRow(ctx, 30.0, 2);
    switch (model.look_target) {
        .frame => {
            tooltip(ctx, "Drop this frame's own look: it takes the roll's look, or the defaults (Cmd+Z undoes)");
            if (c.nk_button_label(ctx, "Reset Frame") != 0) {
                model.process_frame_adjustments[index] = .{};
                model.process_adjustments_dirty = true;
            }
            tooltip(ctx, "Every frame of this scan takes this frame's own look");
            if (c.nk_button_label(ctx, "Copy to All") != 0) {
                for (model.process_frame_adjustments[0..count]) |*other| other.* = model.process_frame_adjustments[index];
                model.process_adjustments_dirty = true;
            }
        },
        .folder => {
            tooltip(ctx, "Frames without their own look take the defaults (Cmd+Z undoes)");
            if (c.nk_button_label(ctx, "Reset Roll") != 0) {
                model.folder_look = .{};
                model.folder_look_dirty = true;
            }
            tooltip(ctx, "The roll's look becomes this frame's own, with its strength");
            if (c.nk_button_label(ctx, "From Frame") != 0) {
                model.folder_look = model.process_frame_adjustments[index];
                model.folder_look_dirty = true;
            }
        },
    }
    // Greyed for positives: they start from As Shot, which processing.toml
    // does not change.
    layoutRow(ctx, 30.0, 1);
    if (positive) c.nk_widget_disable_begin(ctx);
    tooltip(ctx, if (positive) "Film only: photos start from As Shot" else "This look, at its strength, becomes the defaults (processing.toml) for every frame and roll without their own, and is dropped here");
    if (c.nk_button_label(ctx, "Make Default") != 0 and !positive) {
        makeDefault(model, allocator, io, config_path, index) catch |err| {
            var status_buffer: [96]u8 = undefined;
            model.setStatus(std.fmt.bufPrint(&status_buffer, "Could not save the defaults: {s}", .{@errorName(err)}) catch "Could not save the defaults");
        };
    }
    if (positive) c.nk_widget_disable_end(ctx);

    layoutRow(ctx, 24.0, 1);
    c.nk_label(ctx, "Compare Looks", c.NK_TEXT_LEFT);
    const pinned = model.pinnedLookShown() != null;
    layoutRow(ctx, 30.0, 2);
    tooltip(ctx, "Keeps the look as it is now beside the frame while you go on editing (P)");
    if (c.nk_button_label(ctx, if (pinned) "Pin Again" else "Pin This Look") != 0) model.pinLook();
    if (!pinned) c.nk_widget_disable_begin(ctx);
    tooltip(ctx, "Esc");
    if (c.nk_button_label(ctx, "Close") != 0 and pinned) model.pinned_look = null;
    if (!pinned) c.nk_widget_disable_end(ctx);

    layoutRow(ctx, 24.0, 1);
    c.nk_label(ctx, "Export", c.NK_TEXT_LEFT);
    layoutRow(ctx, 30.0, 1);
    if (export_active) c.nk_widget_disable_begin(ctx);
    tooltip(ctx, "This frame alone, with its look, replacing its earlier file");
    const export_pressed = c.nk_button_label(ctx, if (export_active) "Exporting..." else "Export This Frame") != 0 and !export_active;
    if (export_active) c.nk_widget_disable_end(ctx);
    return if (export_pressed) .export_frame else .none;
}

fn drawSlider(ctx: *c.struct_nk_context, model: *State, index: usize, slider: Slider) void {
    var value = shown(model.lookSetting(index, slider.key));
    const before = value;
    settingRow(ctx, model, index, slider.key);
    tooltip(ctx, slider.help);
    c.nk_property_float(ctx, slider.label, slider.min, &value, slider.max, slider.step, slider.step * 0.25);
    if (@abs(value - before) > 0.000001) model.setLookSetting(index, slider.key, kept(value));
}

const setting_row_ratios = [_]f32{ 0.07, 0.93 };
const apply_row_ratios = [_]f32{ 0.22, 0.34, 0.44 };
const preset_row_ratios = [_]f32{ 0.19, 0.27, 0.27, 0.27 };

/// Starts a setting's row with a mark for where its value comes from: the
/// look being edited (a reset arrow; a click drops the value), the roll's
/// look (a blue dot), or the defaults (nothing).
fn settingRow(ctx: *c.struct_nk_context, model: *State, index: usize, key: Key) void {
    chrome.layoutRowRatios(ctx, 26.0, &setting_row_ratios);
    const source = model.lookSource(index, key);
    const own = switch (model.look_target) {
        .frame => source == .frame,
        .folder => source == .folder,
    };
    tooltip(ctx, if (own)
        (if (model.look_target == .frame) "Reset: drop this frame's own value for the roll's look's, or the default" else "Reset: drop the roll's look's value for the default")
    else if (source == .folder)
        "From the roll's look"
    else
        "The default");
    var bounds: c.struct_nk_rect = undefined;
    if (c.nk_widget(&bounds, ctx) == c.NK_WIDGET_INVALID) return;
    const canvas = c.nk_window_get_canvas(ctx);
    const r = chrome.runtime_ui_config.metrics().color_dot_radius;
    const dot = c.nk_rect(bounds.x + bounds.w / 2.0 - r, bounds.y + bounds.h / 2.0 - r, 2.0 * r, 2.0 * r);
    const palette = chrome.runtime_ui_config.palette();
    // Greyed with its setting (nk_widget_disable_begin): no mark, no clicks.
    if (ctx.current.*.widgets_disabled != 0) return;
    if (own) {
        drawResetMark(canvas, bounds.x + bounds.w / 2.0, bounds.y + bounds.h / 2.0, r * 1.3, chrome.nkColor(palette.toggle_cursor));
        if (c.nk_input_mouse_clicked(&ctx.input, c.NK_BUTTON_LEFT, bounds) != 0) model.setLookSetting(index, key, null);
    } else if (source == .folder) {
        c.nk_fill_circle(canvas, dot, c.nk_rgb(110, 150, 225));
    }
}

/// A circular arrow, anticlockwise, the usual sign for undo or reset.
fn drawResetMark(canvas: *c.struct_nk_command_buffer, cx: f32, cy: f32, radius: f32, color: c.struct_nk_color) void {
    const start: f32 = -0.35 * std.math.pi;
    const finish: f32 = 1.25 * std.math.pi;
    c.nk_stroke_arc(canvas, cx, cy, radius, start, finish, 1.6, color);
    // The arrowhead at the arc's start, pointing back along it.
    const ex = cx + radius * @cos(start);
    const ey = cy + radius * @sin(start);
    const tx = @sin(start);
    const ty = -@cos(start);
    const size = radius * 0.75;
    const nx = @cos(start);
    const ny = @sin(start);
    c.nk_fill_triangle(canvas, ex + tx * size, ey + ty * size, ex + nx * size * 0.7, ey + ny * size * 0.7, ex - nx * size * 0.7, ey - ny * size * 0.7, color);
}

/// A setting as a property shows it: Nuklear cuts the digits off rather
/// than rounding, so 1.8 (1.7999999 in f32) would read 1.79.
fn shown(value: f64) f32 {
    return @floatCast(value + 0.00001);
}

/// A property's value as the setting keeps it: to four decimals.
fn kept(value: f32) f64 {
    return @round(@as(f64, value) * 10000.0) / 10000.0;
}


/// Saves the frame's own settings as processing.toml's, and drops them
/// from the frame, which now looks the same by default.
fn makeDefault(model: *State, allocator: std.mem.Allocator, io: std.Io, config_path: []const u8, index: usize) !void {
    const adjustments = bakedStrength(model, model.lookAdjustments(index).*);
    if (adjustments.isEmpty()) return;
    var buffer: [cerealgrain.processing.frame_adjust.max_overrides]cerealgrain.processing.config.Override = undefined;
    const updates = adjustments.overrides(&.{}, &buffer);
    try model.saveProcessingSettings(allocator, io, config_path, updates);
    model.lookAdjustments(index).* = .{};
    model.markLookDirty();
}

/// The frame's own settings at its strength, as plain settings (for Make
/// Default): each part way from the default's, as the render mixes them.
/// Highlight placement the defaults lack has no part-way setting, and keeps
/// the frame's.
fn bakedStrength(model: *const State, look: cerealgrain.processing.frame_adjust.Adjustments) cerealgrain.processing.frame_adjust.Adjustments {
    var own = look;
    const mix = own.mix();
    own.set(.look_mix, null);
    if (mix >= 1.0) return own;
    const default_contrast_on = model.configSetting(.color_contrast) != 0.0;
    for (std.enums.values(Key)) |key| {
        const value = own.get(key) orelse continue;
        const default = model.configSetting(key);
        const mixed = switch (key) {
            .color_contrast, .color_contrast_families, .look_mix => value,
            .render_highlight_target => if (default > 0.0) default + mix * (value - default) else value,
            .color_contrast_target => if (default > 0.0 and value > 0.0) default + mix * (value - default) else value,
            .color_contrast_gain, .color_contrast_boost, .color_cohesion_hue, .color_cohesion_chroma => if (default_contrast_on) default + mix * (value - default) else mix * value,
            else => default + mix * (value - default),
        };
        own.set(key, mixed);
    }
    return own;
}

/// The colour pad is being dragged (UI thread only).
var pad_dragging = false;

/// A pad for temperature (across) and tint (down); true when dragged.
fn colorPad(ctx: *c.struct_nk_context, temp: *f32, tint: *f32) bool {
    layoutRow(ctx, 88.0, 1);
    tooltip(ctx, "Drag the point to adjust color balance. Horizontal: temperature, blue to yellow. Vertical: tint, green to magenta. The center is neutral");
    var bounds: c.struct_nk_rect = undefined;
    if (c.nk_widget(&bounds, ctx) == c.NK_WIDGET_INVALID) return false;

    const canvas = c.nk_window_get_canvas(ctx);
    c.nk_fill_rect_multi_color(canvas, bounds, c.nk_rgb(60, 95, 170), c.nk_rgb(70, 150, 80), c.nk_rgb(195, 170, 55), c.nk_rgb(170, 75, 165));
    c.nk_stroke_rect(canvas, bounds, 2.0, 1.0, c.nk_rgb(85, 88, 96));
    c.nk_stroke_rect(canvas, c.nk_rect(bounds.x + bounds.w * 0.5, bounds.y, 1.0, bounds.h), 0.0, 1.0, c.nk_rgb(210, 210, 210));
    c.nk_stroke_rect(canvas, c.nk_rect(bounds.x, bounds.y + bounds.h * 0.5, bounds.w, 1.0), 0.0, 1.0, c.nk_rgb(210, 210, 210));

    const dot_x = bounds.x + ((temp.* + 1.0) * 0.5) * bounds.w;
    const dot_y = bounds.y + ((tint.* + 1.0) * 0.5) * bounds.h;
    const dot_radius = chrome.runtime_ui_config.metrics().color_dot_radius;
    const dot = c.nk_rect(dot_x - dot_radius, dot_y - dot_radius, dot_radius * 2.0, dot_radius * 2.0);
    c.nk_fill_circle(canvas, dot, c.nk_rgb(245, 245, 245));
    c.nk_stroke_circle(canvas, dot, 1.0, c.nk_rgb(20, 20, 24));

    // A drag starts only with a press on the pad, so a click elsewhere that
    // moves the layout (and the pad under the pointer) does not grab it.
    const input = &ctx.*.input;
    if (c.nk_input_is_mouse_down(input, c.NK_BUTTON_LEFT) == 0) {
        pad_dragging = false;
        return false;
    }
    if (c.nk_input_is_mouse_click_down_in_rect(input, c.NK_BUTTON_LEFT, bounds, 1) != 0) pad_dragging = true;
    if (!pad_dragging) return false;
    const before_temp = temp.*;
    const before_tint = tint.*;
    const mx = @min(bounds.x + bounds.w, @max(bounds.x, input.mouse.pos.x));
    const my = @min(bounds.y + bounds.h, @max(bounds.y, input.mouse.pos.y));
    temp.* = ((mx - bounds.x) / bounds.w) * 2.0 - 1.0;
    tint.* = ((my - bounds.y) / bounds.h) * 2.0 - 1.0;
    return @abs(temp.* - before_temp) > 0.000001 or @abs(tint.* - before_tint) > 0.000001;
}

/// The Frame view's keys, unless a text field is being edited: hold \ for
/// the frame one look down; Cmd+Z and Cmd+Shift+Z undo and redo the look
/// being edited; Cmd+C and Cmd+V copy and paste it; P pins the look as a
/// reference beside it, Esc closes the comparison.
pub fn handleKey(model: *State, event: c.SDL_Event, text_editing: bool) void {
    if (model.active_view != .frame) return;
    if (event.type == c.SDL_EVENT_KEY_UP) {
        if (event.key.key == c.SDLK_BACKSLASH) model.show_before = false;
        return;
    }
    if (event.type != c.SDL_EVENT_KEY_DOWN or text_editing) return;
    const chord = (event.key.mod & (c.SDL_KMOD_GUI | c.SDL_KMOD_CTRL)) != 0;
    const shift = (event.key.mod & c.SDL_KMOD_SHIFT) != 0;
    const index = model.frame_view_index;
    switch (event.key.key) {
        c.SDLK_BACKSLASH => model.show_before = true,
        c.SDLK_Z => if (chord) {
            if (!model.undoLook(shift)) model.setStatus(if (shift) "Nothing to redo for this look" else "Nothing to undo for this look");
        },
        c.SDLK_C => if (chord) {
            model.look_clipboard = model.lookAdjustmentsConst(index).*;
            model.setStatus(if (model.look_target == .frame) "Copied this frame's look" else "Copied the roll's look");
        },
        c.SDLK_P => if (!chord) model.pinLook(),
        c.SDLK_V => if (chord) {
            const look = model.look_clipboard orelse {
                model.setStatus("Copy a look first (Cmd+C)");
                return;
            };
            model.lookAdjustments(index).* = look;
            model.markLookDirty();
            model.setStatus(if (model.look_target == .frame) "Pasted the look into this frame" else "Pasted the look as the roll's");
        },
        c.SDLK_ESCAPE => model.pinned_look = null,
        else => {},
    }
}

/// Names what each half of the canvas shows when it is not plain: the
/// pinned look and the current one, and the frame without its look while \
/// is held.
pub fn drawCanvasLabels(ctx: *c.struct_nk_context, renderer: *c.SDL_Renderer, model: *const State) void {
    if (model.process_selection_count == 0) return;
    const pinned = model.pinnedLookShown() != null;
    if (!pinned and !model.show_before) return;
    const boxes = canvasBoxes(renderer, model) orelse return;
    var buffer: [96]u8 = undefined;
    const before_text: []const u8 = if (!model.show_before) "" else if (model.look_target == .frame) ", without its own look" else ", with the defaults";
    const main_text = if (pinned)
        std.fmt.bufPrint(&buffer, "Current{s}", .{before_text}) catch ""
    else
        std.fmt.bufPrint(&buffer, "Frame {d}{s}", .{ model.frame_view_index + 1, before_text }) catch "";
    canvasLabel(ctx, "Frame Label", boxes.main, main_text);
    if (boxes.compare) |box| canvasLabel(ctx, "Compare Label", box, "Pinned");
}

/// Notes on the canvas, not the panel, that the preview estimates the film
/// base (no Dmin is set; exports measure it from the whole scan): the note
/// comes and goes with the preview, and the panel must not move. It sits
/// under the comparison's labels.
pub fn drawDminNote(ctx: *c.struct_nk_context, renderer: *c.SDL_Renderer, preview: *const FramePreview) void {
    if (!preview.estimated_dmin) return;
    drawCanvasNote(ctx, renderer, "Dmin Note", 1, "Film base estimated from this frame (none marked)");
}

/// A note on the canvas's top left, on line `row` (0 is the first, where the
/// comparison's labels go).
pub fn drawCanvasNote(ctx: *c.struct_nk_context, renderer: *c.SDL_Renderer, name: [*:0]const u8, row: usize, text: []const u8) void {
    const out = chrome.renderLogicalSize(renderer) orelse return;
    const area = chrome.canvasArea(out.w, out.h);
    const label_h = chrome.runtime_ui_config.metrics().row(24.0) + 2.0 * chrome.barPadding().y + 2.0;
    const box = c.SDL_FRect{ .x = @floatCast(area.x), .y = @as(f32, @floatCast(area.y)) + @as(f32, @floatFromInt(row)) * (label_h + 4.0), .w = @floatFromInt(area.w), .h = label_h };
    canvasLabel(ctx, name, box, text);
}

fn canvasLabel(ctx: *c.struct_nk_context, name: [*:0]const u8, box: c.SDL_FRect, text: []const u8) void {
    const font = ctx.style.font;
    const metrics = chrome.runtime_ui_config.metrics();
    // Within the canvas: a long note is cut short rather than cover the panel.
    const w = @min(font.*.width.?(font.*.userdata, font.*.height, text.ptr, @intCast(text.len)) + 4.0 * metrics.window_padding_x, box.w - 2.0 * metrics.margin);
    const rect = c.nk_rect(box.x + metrics.margin, box.y + 2.0, w, metrics.row(24.0) + 2.0 * chrome.barPadding().y + 2.0);
    _ = c.nk_style_push_vec2(ctx, &ctx.style.window.padding, chrome.barPadding());
    defer _ = c.nk_style_pop_vec2(ctx);
    if (c.nk_begin(ctx, name, rect, c.NK_WINDOW_NO_SCROLLBAR | c.NK_WINDOW_NO_INPUT) != 0) {
        layoutRow(ctx, 24.0, 1);
        chrome.drawText(ctx, text);
    }
    c.nk_end(ctx);
}
