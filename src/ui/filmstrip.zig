//! The Frame view's filmstrip: every frame of the loaded scan as a
//! thumbnail with its own look, under the canvas. Thumbnails render in a
//! worker from a small copy of each frame, one at a time while the frame
//! being edited is not rendering, and again whenever a frame's look or
//! placement changes; until then the last one stays.

const std = @import("std");
const cerealgrain = @import("cerealgrain");
const c = @import("sdl_nuklear.zig").c;
const chrome = @import("chrome.zig");
const frame_view = @import("frame_view.zig");

const State = cerealgrain.native_ui.State;
const preview_worker = cerealgrain.native_ui_frame_preview_worker;

/// Thumbnails are rendered this many pixels on their long side.
const thumbnail_pixels = 256;
const max_frames = @typeInfo(@FieldType(State, "process_selections")).array.len;

const Thumb = struct {
    texture: ?*c.SDL_Texture = null,
    width: usize = 0,
    height: usize = 0,
    /// What the texture shows, or what failed to render.
    key: ?preview_worker.Key = null,
};

pub const Filmstrip = struct {
    worker: preview_worker.Worker,
    thumbs: [max_frames]Thumb = [_]Thumb{.{}} ** max_frames,
    pending: ?usize = null,
    pending_key: ?preview_worker.Key = null,
    /// The frame last scrolled into view.
    scrolled_to: ?usize = null,
    /// Wheel movement over the bar not yet applied, in points.
    wheel: f32 = 0.0,

    pub fn init(allocator: std.mem.Allocator) Filmstrip {
        return .{ .worker = preview_worker.Worker.init(allocator) };
    }

    pub fn deinit(self: *Filmstrip) void {
        self.worker.deinit();
        for (&self.thumbs) |*thumb| {
            if (thumb.texture) |texture| c.SDL_DestroyTexture(texture);
            thumb.* = .{};
        }
    }

    /// Takes a finished thumbnail, and starts the next one that is out of
    /// date, unless `editing_busy` (the edited frame's own render runs).
    pub fn update(self: *Filmstrip, renderer: *c.SDL_Renderer, model: *const State, editing_busy: bool) void {
        const taken = self.worker.take() catch null;
        if (self.pending) |index| {
            if (!self.worker.isRunning()) {
                const thumb = &self.thumbs[index];
                if (taken) |result| {
                    defer self.worker.allocator.free(result.pixels);
                    install(renderer, thumb, result);
                }
                // A failed render is not retried until its frame changes.
                thumb.key = self.pending_key;
                self.pending = null;
                self.pending_key = null;
            }
        }
        if (model.active_view != .frame or editing_busy or self.pending != null) return;
        const preview = model.processing_preview orelse return;
        for (0..model.process_selection_count) |index| {
            const key = frame_view.keyFor(model, index, null) orelse continue;
            if (self.thumbs[index].key) |held| if (held.eql(key)) continue;
            const source = if (self.worker.hasCrop(key.crop)) null else preview_worker.CropSource.copyScaled(
                self.worker.allocator,
                preview.preview_raw,
                preview.preview_width,
                preview.preview_height,
                key.crop.rect,
                thumbnail_pixels,
            ) catch {
                self.thumbs[index].key = key;
                continue;
            };
            if (self.worker.start(key, source) catch false) {
                self.pending = index;
                self.pending_key = key;
            }
            return;
        }
    }

    fn install(renderer: *c.SDL_Renderer, thumb: *Thumb, result: preview_worker.Result) void {
        if (thumb.texture == null or thumb.width != result.width or thumb.height != result.height) {
            if (thumb.texture) |texture| c.SDL_DestroyTexture(texture);
            thumb.texture = c.SDL_CreateTexture(renderer, c.SDL_PIXELFORMAT_RGB24, c.SDL_TEXTUREACCESS_STATIC, @intCast(result.width), @intCast(result.height));
            thumb.width = result.width;
            thumb.height = result.height;
        }
        const texture = thumb.texture orelse return;
        _ = c.SDL_UpdateTexture(texture, null, result.pixels.ptr, @intCast(result.width * 3));
    }

    /// Draws the thumbnails; a click shows that frame.
    pub fn draw(self: *Filmstrip, ctx: *c.struct_nk_context, model: *State) void {
        const rect = chrome.filmstripRect();
        if (rect.h <= 0.0 or rect.w <= 0.0) return;
        _ = c.nk_style_push_vec2(ctx, &ctx.style.window.padding, chrome.barPadding());
        defer _ = c.nk_style_pop_vec2(ctx);
        if (c.nk_begin(ctx, "Filmstrip", rect, c.NK_WINDOW_BORDER | c.NK_WINDOW_NO_SCROLLBAR) != 0) {
            const count = model.process_selection_count;
            const cell_h = chrome.filmstripCellHeight();
            const cell_w = @round(cell_h * 1.5);
            const generation = model.processingGeneration();
            const raw_ptr: usize = if (model.processing_preview) |preview| @intFromPtr(preview.preview_raw.ptr) else 0;
            c.nk_layout_row_static(ctx, cell_h, @intFromFloat(cell_w), @intCast(count));
            for (0..count) |index| {
                var bounds: c.struct_nk_rect = undefined;
                if (c.nk_widget(&bounds, ctx) == c.NK_WIDGET_INVALID) continue;
                const thumb = &self.thumbs[index];
                const current = if (thumb.key) |key| key.crop.generation == generation and key.crop.raw_ptr == raw_ptr else false;
                drawCell(ctx, bounds, .{
                    .texture = if (current) thumb.texture else null,
                    .width = thumb.width,
                    .height = thumb.height,
                    .number = index + 1,
                    .selected = index == model.frame_view_index,
                    .own_look = !model.process_frame_adjustments[index].isEmpty(),
                });
                if (c.nk_input_mouse_clicked(&ctx.input, c.NK_BUTTON_LEFT, bounds) != 0) model.frame_view_index = index;
            }
            self.scrollToSelected(ctx, model, cell_w, rect.w);
            if (self.wheel != 0.0) {
                var x: c.nk_uint = 0;
                var y: c.nk_uint = 0;
                c.nk_window_get_scroll(ctx, &x, &y);
                const content_w = @as(f32, @floatFromInt(count)) * (cell_w + ctx.style.window.spacing.x);
                const max_x = @max(0.0, content_w - rect.w + 2.0 * ctx.style.window.padding.x);
                const target = std.math.clamp(@as(f32, @floatFromInt(x)) - self.wheel, 0.0, max_x);
                c.nk_window_set_scroll(ctx, @intFromFloat(target), y);
                self.wheel = 0.0;
            }
        }
        c.nk_end(ctx);
    }

    /// The wheel over the bar scrolls it sideways, either wheel axis.
    pub fn handleEvent(self: *Filmstrip, event: c.SDL_Event) void {
        if (event.type != c.SDL_EVENT_MOUSE_WHEEL) return;
        const rect = chrome.filmstripRect();
        if (rect.h <= 0.0 or !chrome.pointInRect(rect, event.wheel.mouse_x, event.wheel.mouse_y)) return;
        const step = chrome.filmstripCellHeight() * 0.5;
        self.wheel += (event.wheel.y - event.wheel.x) * step;
    }

    /// Keeps the frame shown in view as it changes (arrow keys, Prev, Next).
    fn scrollToSelected(self: *Filmstrip, ctx: *c.struct_nk_context, model: *const State, cell_w: f32, visible_w: f32) void {
        const index = model.frame_view_index;
        if (self.scrolled_to == index) return;
        self.scrolled_to = index;
        const pitch = cell_w + ctx.style.window.spacing.x;
        var x: c.nk_uint = 0;
        var y: c.nk_uint = 0;
        c.nk_window_get_scroll(ctx, &x, &y);
        const left = @as(f32, @floatFromInt(index)) * pitch;
        const shown_from: f32 = @floatFromInt(x);
        if (left >= shown_from and left + cell_w <= shown_from + visible_w - 2.0 * pitch / 3.0) return;
        const target = @max(0.0, left - (visible_w - cell_w) / 2.0);
        c.nk_window_set_scroll(ctx, @intFromFloat(target), y);
    }
};

pub const Cell = struct {
    texture: ?*c.SDL_Texture,
    width: usize,
    height: usize,
    number: usize,
    selected: bool,
    own_look: bool,
    /// Newton's rings were found in the frame.
    rings: bool = false,
};

/// One thumbnail in `bounds`: the picture fitted inside (a dark box until
/// it renders), its number, and marks for a look of its own and for rings.
pub fn drawCell(ctx: *c.struct_nk_context, bounds: c.struct_nk_rect, cell: Cell) void {
    const metrics = chrome.runtime_ui_config.metrics();
    const palette = chrome.runtime_ui_config.palette();
    const canvas = c.nk_window_get_canvas(ctx);
    const inset = @round(3.0 * metrics.scale);
    if (cell.selected) c.nk_fill_rect(canvas, bounds, metrics.rounding, chrome.nkColor(palette.select_active));
    const inner = c.nk_rect(bounds.x + inset, bounds.y + inset, bounds.w - 2.0 * inset, bounds.h - 2.0 * inset);
    if (cell.texture != null and cell.width > 0 and cell.height > 0) {
        const scale = @min(inner.w / @as(f32, @floatFromInt(cell.width)), inner.h / @as(f32, @floatFromInt(cell.height)));
        const w = @as(f32, @floatFromInt(cell.width)) * scale;
        const h = @as(f32, @floatFromInt(cell.height)) * scale;
        const image = c.nk_image_ptr(cell.texture);
        c.nk_draw_image(canvas, c.nk_rect(inner.x + (inner.w - w) / 2.0, inner.y + (inner.h - h) / 2.0, w, h), &image, c.nk_rgb(255, 255, 255));
    } else {
        c.nk_fill_rect(canvas, inner, 0.0, chrome.nkColor(palette.background));
    }
    var label_buffer: [8]u8 = undefined;
    const label = std.fmt.bufPrint(&label_buffer, "{d}", .{cell.number}) catch "";
    const font = ctx.style.font;
    const label_w = font.*.width.?(font.*.userdata, font.*.height, label.ptr, @intCast(label.len)) + 2.0 * inset;
    const label_rect = c.nk_rect(inner.x, inner.y, label_w, font.*.height + inset);
    c.nk_fill_rect(canvas, label_rect, 0.0, chrome.nkColor(palette.window));
    c.nk_draw_text(canvas, c.nk_rect(label_rect.x + inset, label_rect.y, label_w, label_rect.h), label.ptr, @intCast(label.len), font, chrome.nkColor(palette.window), chrome.nkColor(palette.text));
    const r = metrics.color_dot_radius;
    if (cell.own_look) {
        c.nk_fill_circle(canvas, c.nk_rect(inner.x + inner.w - 3.0 * r, inner.y + r, 2.0 * r, 2.0 * r), chrome.nkColor(palette.toggle_cursor));
    }
    if (cell.rings) {
        // Amber, whatever the theme: a warning.
        c.nk_fill_circle(canvas, c.nk_rect(inner.x + inner.w - 3.0 * r, inner.y + inner.h - 3.0 * r, 2.0 * r, 2.0 * r), c.nk_rgb(240, 170, 40));
    }
}
