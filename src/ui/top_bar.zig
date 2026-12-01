//! The bar across the top of the window: the views, what is open, the work
//! running in the background whichever view is showing, and the panel's
//! show/hide toggle. Also the window-wide keyboard shortcuts. The Strip
//! view is framing, opened from a strip in the Library, so it shows under
//! Library with a Done button back.

const std = @import("std");
const builtin = @import("builtin");
const cerealgrain = @import("cerealgrain");
const c = @import("sdl_nuklear.zig").c;
const chrome = @import("chrome.zig");
const roll_panel = @import("roll_panel.zig");

const State = cerealgrain.native_ui.State;
const View = @TypeOf(@as(State, undefined).active_view);
const ProcessExportWorker = cerealgrain.native_ui_process_export_worker.Worker;

const views = [_]View{ .scan, .library, .frame, .print };

/// The tab a view shows under.
fn tabOf(view: View) View {
    return switch (view) {
        .strip => .library,
        else => view,
    };
}

/// `library_activity` is the Library's own background work, if any.
pub fn draw(
    ctx: *c.struct_nk_context,
    model: *State,
    rolls: *roll_panel.RollPanel,
    export_worker: *ProcessExportWorker,
    library_activity: ?[]const u8,
) void {
    _ = c.nk_style_push_vec2(ctx, &ctx.style.window.padding, chrome.barPadding());
    defer _ = c.nk_style_pop_vec2(ctx);
    if (c.nk_begin(ctx, "Top Bar", chrome.topBarRect(), chrome.topBarFlags()) != 0) {
        const metrics = chrome.runtime_ui_config.metrics();
        const region = c.nk_window_get_content_region(ctx);
        const font = ctx.style.font;
        const pad = 2.0 * ctx.style.selectable.padding.x + 12.0 * metrics.scale;
        // Sized for the longer label, so the bar keeps still as it flips.
        const toggle_w = textWidth(font, "Show Panel") + 2.0 * ctx.style.button.padding.x + 12.0 * metrics.scale;
        var tabs_w: f32 = 0.0;
        for (views) |view| tabs_w += textWidth(font, std.mem.span(view.titleZ())) + pad;
        var activity_buffer: [320]u8 = undefined;
        const activity = activityText(&activity_buffer, model, rolls, export_worker, library_activity);
        const cancellable = scanCancellable(model, rolls);
        const framing = model.active_view == .strip;
        const done_w: f32 = if (framing) textWidth(font, "Done") + 2.0 * ctx.style.button.padding.x + 12.0 * metrics.scale else 0.0;
        const cancel_w: f32 = if (cancellable) textWidth(font, "Cancel") + 2.0 * ctx.style.button.padding.x + 12.0 * metrics.scale else 0.0;
        const activity_w: f32 = if (activity.len == 0) 0.0 else @min(textWidth(font, activity) + 16.0 * metrics.scale, region.w * 0.45);
        const fixed = tabs_w + toggle_w + cancel_w + activity_w + done_w +
            ctx.style.window.spacing.x * @as(f32, @floatFromInt(views.len + 4));
        const context_w = @max(1.0, region.w - fixed);

        c.nk_layout_row_begin(ctx, c.NK_STATIC, metrics.row(28.0), @intCast(views.len + 5));
        for (views) |view| {
            c.nk_layout_row_push(ctx, textWidth(font, std.mem.span(view.titleZ())) + pad);
            chrome.tooltip(ctx, viewHelp(view));
            const shown = tabOf(model.active_view) == view;
            // The label returns its state, which a click flips: in
            // framing, clicking the lit Library tab goes back to it.
            const now = c.nk_select_label(ctx, view.titleZ(), c.NK_TEXT_CENTERED, @intFromBool(shown)) != 0;
            if (now != shown) model.show(view);
        }
        c.nk_layout_row_push(ctx, context_w);
        var context_buffer: [320]u8 = undefined;
        chrome.drawText(ctx, contextText(&context_buffer, model, rolls));
        c.nk_layout_row_push(ctx, done_w);
        if (framing) {
            chrome.tooltip(ctx, "Back to the Library (Esc)");
            if (c.nk_button_label(ctx, "Done") != 0) model.show(.library);
        } else c.nk_spacing(ctx, 1);
        c.nk_layout_row_push(ctx, activity_w);
        if (activity.len != 0) c.nk_text(ctx, activity.ptr, @intCast(activity.len), c.NK_TEXT_RIGHT) else c.nk_spacing(ctx, 1);
        c.nk_layout_row_push(ctx, cancel_w);
        if (cancellable) {
            chrome.tooltip(ctx, "Stop the scan; nothing is saved");
            if (c.nk_button_label(ctx, "Cancel") != 0) model.requestScannerCancel();
        } else c.nk_spacing(ctx, 1);
        c.nk_layout_row_push(ctx, toggle_w);
        chrome.tooltip(ctx, "Tab");
        if (c.nk_button_label(ctx, if (chrome.panel_hidden) "Show Panel" else "Hide Panel") != 0) chrome.panel_hidden = !chrome.panel_hidden;
        c.nk_layout_row_end(ctx);
    }
    c.nk_end(ctx);
}

fn textWidth(font: [*c]const c.struct_nk_user_font, text: []const u8) f32 {
    return font.*.width.?(font.*.userdata, font.*.height, text.ptr, @intCast(text.len));
}

const chord_name = if (builtin.os.tag == .macos) "Cmd" else "Ctrl";

fn viewHelp(view: View) []const u8 {
    return switch (view) {
        .scan => "Preview, select the film, scan, and rolls (" ++ chord_name ++ "+1)",
        .library => "Every frame of the roll or folder (" ++ chord_name ++ "+2)",
        .frame => "One frame's exposure, colour, and contrast; the arrow keys step through the frames (" ++ chord_name ++ "+3)",
        .print => "The frame on the sheet, soft-proofed for the paper (" ++ chord_name ++ "+4)",
        else => "",
    };
}

/// The open roll, and in the views working on a scan, which scan.
fn contextText(buffer: []u8, model: *State, rolls: *const roll_panel.RollPanel) []const u8 {
    const roll_name: ?[]const u8 = if (rolls.active) |roll| roll.name else null;
    const scan_name: ?[]const u8 = if (model.active_view.isProcessing()) blk: {
        const nav = model.processingNavigationInfo();
        if (nav.image_count == 0) break :blk null;
        break :blk nav.filename;
    } else null;
    const doing: []const u8 = if (model.active_view == .strip) "Framing " else "";
    if (roll_name) |roll| {
        if (scan_name) |scan| return std.fmt.bufPrint(buffer, "Roll {s}  ·  {s}{s}", .{ roll, doing, scan }) catch roll;
        return std.fmt.bufPrint(buffer, "Roll {s}", .{roll}) catch roll;
    }
    if (scan_name) |scan| return std.fmt.bufPrint(buffer, "{s}{s}", .{ doing, scan }) catch scan;
    return "";
}

/// The scanner's work, a roll's exports, and a frame export or print,
/// whichever are running.
pub fn activityText(
    buffer: []u8,
    model: *State,
    rolls: *roll_panel.RollPanel,
    export_worker: *ProcessExportWorker,
    library_activity: ?[]const u8,
) []const u8 {
    var writer = std.Io.Writer.fixed(buffer);
    var parts: usize = 0;
    if (library_activity) |text| {
        writer.writeAll(text) catch {};
        parts += 1;
    }
    if (model.scannerWorkActive()) {
        if (model.scanner_progress_percent) |percent| {
            writer.print("{s} {d}%", .{ model.scanStatusDisplay(), percent }) catch {};
        } else {
            writer.writeAll(model.scanStatusDisplay()) catch {};
        }
        parts += 1;
    }
    for ([_]?*cerealgrain.roll.Processor{ rolls.processor, rolls.finishing }) |maybe| {
        const processor = maybe orelse continue;
        var status_buffer: [192]u8 = undefined;
        const status = processor.status(&status_buffer) orelse continue;
        if (parts != 0) writer.writeAll("  ·  ") catch {};
        writer.print("Exporting {s}", .{status}) catch {};
        // `pending` counts the strip in progress too.
        const queued = processor.pending() -| 1;
        if (queued != 0) writer.print(", {d} more queued", .{queued}) catch {};
        parts += 1;
    }
    const export_status = model.processExportStatus();
    if (export_worker.isRunning() or export_status.exporting) {
        if (parts != 0) writer.writeAll("  ·  ") catch {};
        writer.print("Exporting frames, {d} written", .{export_status.files_written}) catch {};
    }
    return writer.buffered();
}

/// A scan, or the preview Scan Strip runs, can stop part way; a plain
/// preview cannot.
fn scanCancellable(model: *const State, rolls: *const roll_panel.RollPanel) bool {
    if (!model.scannerWorkActive() or model.scanner.cancel_requested) return false;
    return !(model.preview_requested and !rolls.stripInFlight());
}

/// Shortcuts that work in every view: Cmd+1 to Cmd+4 (Ctrl elsewhere) pick
/// the view, Tab shows or hides the panel, and in the Frame view the arrow
/// keys step through the frames. None while a text field is being edited.
pub fn handleKey(model: *State, event: c.SDL_Event, text_editing: bool) void {
    if (event.type != c.SDL_EVENT_KEY_DOWN or text_editing) return;
    const chord = (event.key.mod & (c.SDL_KMOD_GUI | c.SDL_KMOD_CTRL)) != 0;
    switch (event.key.key) {
        c.SDLK_1, c.SDLK_2, c.SDLK_3, c.SDLK_4 => if (chord) model.show(views[event.key.key - c.SDLK_1]),
        c.SDLK_TAB => if (!chord) {
            chrome.panel_hidden = !chrome.panel_hidden;
        },
        c.SDLK_LEFT, c.SDLK_UP => if (model.active_view == .frame) {
            if (model.isPositive()) {
                model.image_step_request = -1;
            } else if (model.frame_view_index > 0) model.frame_view_index -= 1;
        },
        c.SDLK_RIGHT, c.SDLK_DOWN => if (model.active_view == .frame) {
            if (model.isPositive()) {
                model.image_step_request = 1;
            } else if (model.frame_view_index + 1 < model.process_selection_count) model.frame_view_index += 1;
        },
        else => {},
    }
}
