//! The Library view: every frame of the open roll or folder at once, strip
//! by strip, each with its own look, and what each strip's export did. A
//! frame opens in the Frame view, a strip's framing in the Strip view.
//! Strips are read in the background (library_worker.zig); thumbnails
//! render one at a time from each strip's small copy, again whenever a
//! frame's look changes, the last one showing until then.

const std = @import("std");
const cerealgrain = @import("cerealgrain");
const c = @import("sdl_nuklear.zig").c;
const chrome = @import("chrome.zig");
const filmstrip = @import("filmstrip.zig");
const frame_view = @import("frame_view.zig");
const roll_panel = @import("roll_panel.zig");

const State = cerealgrain.native_ui.State;
const codecs = cerealgrain.codecs;
const positive = cerealgrain.processing.positive;
const library_worker = cerealgrain.native_ui_library_worker;
const preview_worker = cerealgrain.native_ui_frame_preview_worker;
const frame_adjust = cerealgrain.processing.frame_adjust;
const workflow = cerealgrain.processing.workflow;
const processing_config = cerealgrain.processing.config;
const layoutRow = chrome.layoutRow;
const tooltip = chrome.tooltip;

const thumbnail_pixels = 256;
/// How often the folder is looked at again while the Library shows.
const sync_interval_ms = 1500;

const Thumb = struct {
    texture: ?*c.SDL_Texture = null,
    width: usize = 0,
    height: usize = 0,
    key: ?preview_worker.Key = null,
};

const ExportState = enum { none, current, stale };

const Entry = struct {
    path: []u8,
    /// What the worker was last asked for; a change asks again.
    stamp: u64,
    reading: bool = true,
    /// Bumped with each new reading, so thumbnails of the old one render
    /// again.
    version: usize = 0,
    data: ?library_worker.StripData = null,
    err: ?anyerror = null,
    adjust_stamp: u64 = 0,
    adjustments: []frame_adjust.Adjustments = &.{},
    /// The roll's or folder's look, under the frames' own.
    folder_look: frame_adjust.Adjustments = .{},
    record: ?cerealgrain.roll.ExportRecord = null,
    export_state: ExportState = .none,
    thumbs: []Thumb = &.{},

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.data) |data| data.deinit(allocator);
        allocator.free(self.adjustments);
        if (self.record) |record| record.deinit(allocator);
        destroyThumbs(allocator, self.thumbs);
    }

    fn frameCount(self: *const Entry) usize {
        return if (self.data) |data| data.frames.len else 0;
    }

    fn hasRings(self: *const Entry, frame: usize) bool {
        const record = self.record orelse return false;
        return std.mem.indexOfScalar(usize, record.newton_rings, frame + 1) != null;
    }
};

fn destroyThumbs(allocator: std.mem.Allocator, thumbs: []Thumb) void {
    for (thumbs) |thumb| if (thumb.texture) |texture| c.SDL_DestroyTexture(texture);
    allocator.free(thumbs);
}

pub const Request = union(enum) {
    /// Grade this frame (an index into the scan's frames) in the Frame view.
    open_frame: struct { path: []const u8, frame: usize },
    /// Fix this scan's framing in the Strip view.
    framing: []const u8,
    trash: []const u8,
    /// Copy this frame's own look, or paste the copied one into it.
    copy_look: FrameRef,
    paste_look: FrameRef,
    /// Open digital positives: files, or a folder.
    open_files,
    open_folder,
    /// Back to the scans from positives.
    open_scans,
    /// Export every positive with its look.
    export_all,
};

pub const FrameRef = struct { path: []const u8, frame: usize };

pub const Selection = struct { entry: usize, frame: usize };

pub const Library = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    worker: library_worker.Worker,
    renderer: preview_worker.Worker,
    entries: std.ArrayList(Entry) = .empty,
    pending: ?struct { entry: usize, frame: usize, key: preview_worker.Key } = null,
    selected: ?Selection = null,
    last_sync_ms: u64 = 0,
    synced_settings: u64 = 0,
    next_version: usize = 1,
    request: ?Request = null,
    /// Cells drawn last frame, for double clicks.
    cells: std.ArrayList(struct { rect: c.struct_nk_rect, selection: Selection }) = .empty,
    /// Columns in the grid as last drawn, for Up and Down.
    columns: usize = 1,
    scroll_to_selected: bool = false,
    /// The collection is positives, a cell each.
    positives: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, cache_dir: ?[]const u8) Library {
        return .{
            .allocator = allocator,
            .io = io,
            .worker = library_worker.Worker.init(allocator, io, cache_dir),
            .renderer = preview_worker.Worker.init(allocator),
        };
    }

    pub fn deinit(self: *Library) void {
        self.worker.deinit();
        self.renderer.deinit();
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.cells.deinit(self.allocator);
    }

    pub fn takeRequest(self: *Library) ?Request {
        const request = self.request;
        self.request = null;
        return request;
    }

    /// Whether `sync` would look at the folder again now.
    pub fn syncDue(self: *const Library, now_ms: u64) bool {
        return now_ms -% self.last_sync_ms >= sync_interval_ms;
    }

    /// Follows the folder's scans: new or changed ones are read, removed
    /// ones dropped; their looks and export records are read again when
    /// they change. At most every `sync_interval_ms` unless `force`.
    pub fn sync(self: *Library, model: *const State, rolls: *roll_panel.RollPanel, settings: library_worker.DetectSettings, now_ms: u64, force: bool) void {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&settings.scale_percent));
        hasher.update(settings.format orelse "");
        const settings_stamp = hasher.final() ^ @as(u64, @bitCast(@as(i64, settings.rotation))) ^ @as(u64, @intFromBool(settings.exact_aspect)) ^
            (@as(u64, settings.n_frames orelse 0) << 32) ^ @as(u64, @bitCast(settings.preview_size)) << 8;
        if (!force and settings_stamp == self.synced_settings and now_ms -% self.last_sync_ms < sync_interval_ms) return;
        self.last_sync_ms = now_ms;
        self.synced_settings = settings_stamp;
        self.positives = model.isPositive();

        const paths = model.processing_images.paths;
        // Drop scans no longer in the folder.
        var index: usize = 0;
        while (index < self.entries.items.len) {
            const entry = &self.entries.items[index];
            if (indexOfPath(paths, entry.path) == null) {
                entry.deinit(self.allocator);
                _ = self.entries.orderedRemove(index);
                self.selected = null;
            } else index += 1;
        }
        for (paths, 0..) |path, position| {
            const stamp = scanStamp(self.io, path, settings_stamp);
            const existing = self.findEntry(path);
            const entry = if (existing) |found| found else blk: {
                const owned = self.allocator.dupe(u8, path) catch continue;
                self.entries.insert(self.allocator, @min(position, self.entries.items.len), .{ .path = owned, .stamp = 0 }) catch {
                    self.allocator.free(owned);
                    continue;
                };
                break :blk &self.entries.items[@min(position, self.entries.items.len - 1)];
            };
            if (entry.stamp != stamp) {
                entry.stamp = stamp;
                entry.reading = true;
                self.worker.enqueue(stamp, path, settings) catch {};
            }
            self.refreshLooks(entry);
            self.refreshRecord(entry, model, rolls);
        }
        // Keep the folder's order.
        std.mem.sort(Entry, self.entries.items, paths, struct {
            fn lessThan(order: [][]u8, a: Entry, b: Entry) bool {
                return (indexOfPath(order, a.path) orelse 0) < (indexOfPath(order, b.path) orelse 0);
            }
        }.lessThan);
    }

    fn findEntry(self: *Library, path: []const u8) ?*Entry {
        for (self.entries.items) |*entry| if (std.mem.eql(u8, entry.path, path)) return entry;
        return null;
    }

    fn refreshLooks(self: *Library, entry: *Entry) void {
        const sidecar = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ entry.path, frame_adjust.suffix }) catch return;
        defer self.allocator.free(sidecar);
        const look_path = frame_adjust.folderLookPath(self.allocator, entry.path) catch return;
        defer self.allocator.free(look_path);
        const stamp = fileStamp(self.io, sidecar) ^ (fileStamp(self.io, look_path) *% 31);
        if (stamp == entry.adjust_stamp) return;
        entry.adjust_stamp = stamp;
        const loaded = frame_adjust.load(self.allocator, self.io, entry.path) catch return;
        self.allocator.free(entry.adjustments);
        entry.adjustments = loaded;
        entry.folder_look = frame_adjust.loadFolderLook(self.allocator, self.io, entry.path) catch .{};
    }

    fn refreshRecord(self: *Library, entry: *Entry, model: *const State, rolls: *roll_panel.RollPanel) void {
        if (model.isPositive()) {
            // Exported when its file is there, due again when its look
            // changed after.
            const output = positiveOutputPath(self.allocator, model, entry.path) catch return;
            defer self.allocator.free(output);
            const exported = std.Io.Dir.cwd().statFile(self.io, output, .{}) catch {
                entry.export_state = .none;
                return;
            };
            const look_path = frame_adjust.folderLookPath(self.allocator, entry.path) catch return;
            defer self.allocator.free(look_path);
            const sidecar = std.fmt.allocPrint(self.allocator, "{s}{s}", .{ entry.path, frame_adjust.suffix }) catch return;
            defer self.allocator.free(sidecar);
            var newest: i96 = 0;
            for ([_][]const u8{ look_path, sidecar }) |file| {
                const stat = std.Io.Dir.cwd().statFile(self.io, file, .{}) catch continue;
                newest = @max(newest, stat.mtime.nanoseconds);
            }
            entry.export_state = if (newest > exported.mtime.nanoseconds) .stale else .current;
            return;
        }
        if (entry.record) |record| record.deinit(self.allocator);
        entry.record = cerealgrain.roll.readExportRecord(self.allocator, self.io, entry.path) catch null;
        entry.export_state = if (rolls.active) |*roll| blk: {
            if (!roll.isProcessed(self.io, entry.path)) break :blk .none;
            break :blk if (roll.needsExport(self.io, entry.path)) .stale else .current;
        } else if (entry.record != null) .current else .none;
    }

    /// Takes what the worker read, and renders the next thumbnail that is
    /// out of date, unless `busy` (the Frame view's own render runs).
    pub fn update(self: *Library, renderer: *c.SDL_Renderer, model: *const State, busy: bool) void {
        var done: std.ArrayList(library_worker.Done) = .empty;
        defer done.deinit(self.allocator);
        self.worker.take(&done) catch {};
        for (done.items) |result| {
            var entry: ?*Entry = null;
            for (self.entries.items) |*candidate| {
                if (candidate.stamp == result.id) entry = candidate;
            }
            const target = entry orelse {
                if (result.data) |data| data.deinit(self.allocator);
                continue;
            };
            target.reading = false;
            target.err = result.err;
            if (result.data) |data| {
                if (target.data) |old| old.deinit(self.allocator);
                target.data = data;
                target.version = self.next_version;
                self.next_version += 1;
                if (target.thumbs.len != data.frames.len) {
                    destroyThumbs(self.allocator, target.thumbs);
                    target.thumbs = self.allocator.alloc(Thumb, data.frames.len) catch &.{};
                    @memset(target.thumbs, .{});
                }
            }
        }

        const taken = self.renderer.take() catch null;
        if (self.pending) |pending| {
            if (!self.renderer.isRunning()) {
                if (pending.entry < self.entries.items.len and pending.frame < self.entries.items[pending.entry].thumbs.len) {
                    const thumb = &self.entries.items[pending.entry].thumbs[pending.frame];
                    if (taken) |result| install(renderer, thumb, result);
                    thumb.key = pending.key;
                }
                if (taken) |result| self.renderer.allocator.free(result.pixels);
                self.pending = null;
            }
        } else if (taken) |result| self.renderer.allocator.free(result.pixels);
        if (busy or self.pending != null) return;

        var buffer: [processing_config.max_entries]processing_config.Override = undefined;
        const base = model.processing_config.overrides(&buffer);
        const coeffs = frame_view.stockCoefficients(model);
        const positives = model.isPositive();
        for (self.entries.items, 0..) |*entry, entry_index| {
            const data = entry.data orelse continue;
            for (0..@min(data.frames.len, entry.thumbs.len)) |frame| {
                const render_options = if (positives)
                    workflow.positiveRenderOptions(null, base, entry.folder_look, entry.adjustments, frame, codecs.sceneLinear(entry.path))
                else
                    workflow.layeredRenderOptions(null, base, entry.folder_look, entry.adjustments, frame, null);
                const key = preview_worker.Key{
                    .crop = .{
                        .positive = positives,
                        .primaries = render_options.primaries,
                        .generation = entry.version,
                        .raw_ptr = @intFromPtr(data.small.ptr),
                        .rect = data.smallRect(frame),
                        .coeffs = coeffs,
                        .dmin = data.dmin,
                    },
                    .render_options = render_options,
                };
                if (entry.thumbs[frame].key) |held| if (held.eql(key)) continue;
                const source = if (self.renderer.hasCrop(key.crop)) null else blk: {
                    const copied = preview_worker.CropSource.copyScaled(
                        self.allocator,
                        data.small,
                        data.small_width,
                        data.small_height,
                        key.crop.rect,
                        thumbnail_pixels,
                    ) catch {
                        entry.thumbs[frame].key = key;
                        continue;
                    };
                    break :blk copied.withEncoding(self.allocator, data.encoding) catch copied;
                };
                if (self.renderer.start(key, source) catch false) {
                    self.pending = .{ .entry = entry_index, .frame = frame, .key = key };
                }
                return;
            }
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

    /// Scans being read, or thumbnails rendering, for the top bar.
    pub fn activity(self: *Library, buffer: []u8) ?[]const u8 {
        if (self.worker.status(buffer)) |text| return text;
        var waiting: usize = 0;
        for (self.entries.items) |entry| {
            for (entry.thumbs) |thumb| {
                if (thumb.key == null) waiting += 1;
            }
        }
        if (waiting == 0) return null;
        return std.fmt.bufPrint(buffer, "Drawing {d} thumbnail{s}", .{ waiting, if (waiting == 1) "" else "s" }) catch null;
    }

    pub fn frameTotal(self: *const Library) usize {
        var total: usize = 0;
        for (self.entries.items) |*entry| total += entry.frameCount();
        return total;
    }

    /// The grid, over the canvas.
    pub fn drawGrid(self: *Library, ctx: *c.struct_nk_context, model: *const State) void {
        const footer = chrome.footerBarRect();
        const area = chrome.canvasArea(@intFromFloat(footer.w), @intFromFloat(footer.y + footer.h));
        const rect = c.nk_rect(@floatCast(area.x), @floatCast(area.y), @floatFromInt(area.w), @floatFromInt(area.h));
        self.cells.clearRetainingCapacity();
        if (c.nk_begin(ctx, "Library Grid", rect, 0) != 0) {
            const metrics = chrome.runtime_ui_config.metrics();
            const cell_h = metrics.row(60.0);
            const cell_w = @round(cell_h * 1.5);
            const region = c.nk_window_get_content_region(ctx);
            const spacing = ctx.style.window.spacing.x;
            self.columns = @max(1, @as(usize, @intFromFloat(@floor((region.w + spacing) / (cell_w + spacing)))));
            const positives = model.isPositive();
            if (self.entries.items.len == 0) {
                layoutRow(ctx, 40.0, 1);
                chrome.drawWrappedText(ctx, if (model.processing_images.paths.len != 0)
                    "Reading..."
                else if (positives)
                    "No photos here (" ++ codecs.names ++ ")"
                else
                    "No scans yet");
            }
            // Positives are one frame each: one grid, no headers.
            if (positives) c.nk_layout_row_static(ctx, cell_h, @intFromFloat(cell_w), @intCast(self.columns));
            for (self.entries.items, 0..) |*entry, entry_index| {
                if (!positives) self.drawHeader(ctx, entry);
                // A positive keeps its cell while it is read, or when it
                // cannot be.
                const count = if (positives) 1 else entry.frameCount();
                if (count == 0) continue;
                if (!positives) c.nk_layout_row_static(ctx, cell_h, @intFromFloat(cell_w), @intCast(self.columns));
                for (0..count) |frame| {
                    var bounds: c.struct_nk_rect = undefined;
                    const visible = c.nk_widget(&bounds, ctx) != c.NK_WIDGET_INVALID;
                    const selection = Selection{ .entry = entry_index, .frame = frame };
                    const is_selected = if (self.selected) |s| s.entry == entry_index and s.frame == frame else false;
                    if (is_selected and self.scroll_to_selected) {
                        self.scroll_to_selected = false;
                        self.scrollIntoView(ctx, bounds, rect);
                    }
                    if (!visible) continue;
                    const thumb = if (frame < entry.thumbs.len) entry.thumbs[frame] else Thumb{};
                    const current = if (thumb.key) |key| key.crop.generation == entry.version else false;
                    filmstrip.drawCell(ctx, bounds, .{
                        .texture = if (current or thumb.texture != null) thumb.texture else null,
                        .width = thumb.width,
                        .height = thumb.height,
                        .number = if (positives) entry_index + 1 else frame + 1,
                        .selected = is_selected,
                        .own_look = frame < entry.adjustments.len and !entry.adjustments[frame].isEmpty(),
                        .rings = entry.hasRings(frame) or (positives and entry.err != null),
                    });
                    self.cells.append(self.allocator, .{ .rect = bounds, .selection = selection }) catch {};
                    if (c.nk_input_mouse_clicked(&ctx.input, c.NK_BUTTON_LEFT, bounds) != 0) self.selected = selection;
                }
            }
        }
        c.nk_end(ctx);
    }

    fn scrollIntoView(self: *Library, ctx: *c.struct_nk_context, bounds: c.struct_nk_rect, window: c.struct_nk_rect) void {
        _ = self;
        var x: c.nk_uint = 0;
        var y: c.nk_uint = 0;
        c.nk_window_get_scroll(ctx, &x, &y);
        const top = window.y + ctx.style.window.padding.y;
        const bottom = window.y + window.h - ctx.style.window.padding.y;
        var target: f32 = @floatFromInt(y);
        if (bounds.y < top) target -= top - bounds.y + bounds.h * 0.5;
        if (bounds.y + bounds.h > bottom) target += bounds.y + bounds.h - bottom + bounds.h * 0.5;
        c.nk_window_set_scroll(ctx, x, @intFromFloat(@max(0.0, target)));
    }

    fn drawHeader(self: *Library, ctx: *c.struct_nk_context, entry: *Entry) void {
        const metrics = chrome.runtime_ui_config.metrics();
        const font = ctx.style.font;
        const region = c.nk_window_get_content_region(ctx);
        const pad = 2.0 * ctx.style.button.padding.x + 12.0 * metrics.scale;
        const framing_w = textWidth(font, "Edit Frames") + pad;
        const trash_w = textWidth(font, "Trash") + pad;
        const name_w = @max(1.0, region.w - framing_w - trash_w - 3.0 * ctx.style.window.spacing.x);
        c.nk_layout_row_begin(ctx, c.NK_STATIC, metrics.row(28.0), 3);
        c.nk_layout_row_push(ctx, name_w);
        chrome.drawText(ctx, std.fs.path.basename(entry.path));
        c.nk_layout_row_push(ctx, framing_w);
        tooltip(ctx, "And the film base, dust removal, and rings");
        if (c.nk_button_label(ctx, "Edit Frames") != 0) self.request = .{ .framing = entry.path };
        c.nk_layout_row_push(ctx, trash_w);
        tooltip(ctx, "With its frames and looks");
        if (c.nk_button_label(ctx, "Trash") != 0) self.request = .{ .trash = entry.path };
        c.nk_layout_row_end(ctx);

        var text_buffer: [320]u8 = undefined;
        var writer = std.Io.Writer.fixed(&text_buffer);
        if (entry.data) |data| {
            writer.print("{d} frame{s}", .{ data.frames.len, if (data.frames.len == 1) "" else "s" }) catch {};
            if (data.hand_framed) writer.writeAll(", placed by hand") catch {};
        }
        switch (entry.export_state) {
            .none => {},
            .current => writer.writeAll(", exported") catch {},
            .stale => writer.writeAll(", needs export: its frames or looks changed") catch {},
        }
        if (entry.record) |record| {
            if (record.newton_rings.len != 0) writer.writeAll(", Newton's rings found") catch {};
        }
        if (entry.reading) writer.writeAll(if (writer.end == 0) "Reading..." else ", reading...") catch {};
        if (entry.err) |err| writer.print("Could not read it ({s})", .{@errorName(err)}) catch {};
        layoutRow(ctx, 22.0, 1);
        const text = writer.buffered();
        c.nk_text_colored(ctx, text.ptr, @intCast(text.len), c.NK_TEXT_LEFT, chrome.nkColor(chrome.runtime_ui_config.palette().muted_text));
    }

    /// The panel: the collection, what is being read, and the selected
    /// frame.
    pub fn drawPanel(self: *Library, ctx: *c.struct_nk_context, model: *const State, rolls: *roll_panel.RollPanel, exporting: bool) void {
        var text_buffer: [320]u8 = undefined;
        const positives = model.isPositive();
        layoutRow(ctx, 24.0, 1);
        c.nk_label(ctx, "Library", c.NK_TEXT_LEFT);
        const plural: []const u8 = if (self.entries.items.len == 1) "" else "s";
        const collection = if (positives)
            std.fmt.bufPrint(&text_buffer, "Photos in {s}: {d}", .{ std.fs.path.basename(model.processing.input_dir), self.entries.items.len }) catch ""
        else if (rolls.active) |roll|
            std.fmt.bufPrint(&text_buffer, "Roll {s}: {d} strip{s}, {d} frames", .{ roll.name, self.entries.items.len, plural, self.frameTotal() }) catch ""
        else
            std.fmt.bufPrint(&text_buffer, "Scans folder: {d} scan{s}, {d} frames", .{ self.entries.items.len, plural, self.frameTotal() }) catch "";
        // Single lines in rows that are always there: the panel keeps its
        // shape whatever is selected or happening.
        layoutRow(ctx, 22.0, 1);
        chrome.drawText(ctx, collection);
        var activity_buffer: [320]u8 = undefined;
        layoutRow(ctx, 22.0, 1);
        chrome.drawText(ctx, self.activity(&activity_buffer) orelse "");

        layoutRow(ctx, 30.0, 2);
        tooltip(ctx, codecs.names ++ " files, from a camera, another scanner, or other photo software; graded as frames are, left where they are, their looks kept beside them");
        if (c.nk_button_label(ctx, "Open Photos...") != 0) self.request = .open_files;
        tooltip(ctx, "Every photo in a folder (" ++ codecs.names ++ ")");
        if (c.nk_button_label(ctx, "Open Photo Folder...") != 0) self.request = .open_folder;
        layoutRow(ctx, 30.0, 2);
        if (positives) {
            tooltip(ctx, "The roll, or the scans folder");
            if (c.nk_button_label(ctx, "Back to Scans") != 0) self.request = .open_scans;
            if (exporting) c.nk_widget_disable_begin(ctx);
            tooltip(ctx, "Each with its look, 16-bit, replacing earlier exports");
            if (c.nk_button_label(ctx, if (exporting) "Exporting..." else "Export All") != 0 and !exporting) self.request = .export_all;
            if (exporting) c.nk_widget_disable_end(ctx);
        } else {
            self.drawFolderButton(ctx, model, rolls);
            c.nk_spacing(ctx, 1);
        }

        layoutRow(ctx, 24.0, 1);
        c.nk_label(ctx, "Selected", c.NK_TEXT_LEFT);
        var lines: [3][]const u8 = .{ "None", "", "" };
        var line_buffers: [2][320]u8 = undefined;
        var open_ref: ?FrameRef = null;
        var framing_path: ?[]const u8 = null;
        if (self.selected) |selection| if (selection.entry < self.entries.items.len) {
            const entry = &self.entries.items[selection.entry];
            const own_look = selection.frame < entry.adjustments.len and !entry.adjustments[selection.frame].isEmpty();
            if (positives) {
                lines[0] = std.fs.path.basename(entry.path);
                if (entry.err) |err| {
                    lines[1] = std.fmt.bufPrint(&line_buffers[0], "Could not read it: {s}", .{@errorName(err)}) catch "Could not read it";
                } else {
                    lines[1] = switch (entry.export_state) {
                        .none => "Not exported",
                        .current => "Exported",
                        .stale => "Exported; look changed since",
                    };
                    open_ref = .{ .path = entry.path, .frame = selection.frame };
                }
                lines[2] = if (own_look) "Own look" else "";
            } else {
                lines[0] = std.fmt.bufPrint(&line_buffers[0], "{s}, frame {d}", .{ std.fs.path.basename(entry.path), selection.frame + 1 }) catch "";
                if (entry.record) |record| {
                    if (record.positiveFile(selection.frame)) |file| lines[1] = std.fmt.bufPrint(&line_buffers[1], "Exported as {s}", .{file}) catch "";
                }
                lines[2] = if (entry.hasRings(selection.frame))
                    (if (own_look) "Own look; Newton's rings found" else "Newton's rings found")
                else if (own_look) "Own look" else "";
                open_ref = .{ .path = entry.path, .frame = selection.frame };
                framing_path = entry.path;
            }
        };
        for (lines) |line| {
            layoutRow(ctx, 22.0, 1);
            chrome.drawText(ctx, line);
        }
        layoutRow(ctx, 30.0, if (positives) 1 else 2);
        if (open_ref == null) c.nk_widget_disable_begin(ctx);
        tooltip(ctx, "Its exposure, colour, and contrast (Enter, or double-click)");
        if (c.nk_button_label(ctx, "Edit") != 0) {
            if (open_ref) |ref| self.request = .{ .open_frame = .{ .path = ref.path, .frame = ref.frame } };
        }
        if (open_ref == null) c.nk_widget_disable_end(ctx);
        if (!positives) {
            if (framing_path == null) c.nk_widget_disable_begin(ctx);
            tooltip(ctx, "And the film base, dust removal, and rings");
            if (c.nk_button_label(ctx, "Edit Frames") != 0) {
                if (framing_path) |path| self.request = .{ .framing = path };
            }
            if (framing_path == null) c.nk_widget_disable_end(ctx);
        }
        if (positives) {
            layoutRow(ctx, 30.0, 1);
            self.drawFolderButton(ctx, model, rolls);
        }
    }

    fn drawFolderButton(self: *Library, ctx: *c.struct_nk_context, model: *const State, rolls: *roll_panel.RollPanel) void {
        const folder = if (model.isPositive()) model.processing.output_dir else rolls.framesDir() orelse model.processing.output_dir;
        tooltip(ctx, "The folder the exports are written to, in Finder");
        if (c.nk_button_label(ctx, "Show Exports") != 0) {
            cerealgrain.native_ui_folders.open(self.allocator, self.io, folder) catch {};
        }
    }

    /// Arrow keys move the selection, Enter grades it; a double click
    /// grades the frame under it.
    pub fn handleEvent(self: *Library, model: *const State, event: c.SDL_Event, text_editing: bool) void {
        if (model.active_view != .library) return;
        switch (event.type) {
            c.SDL_EVENT_KEY_DOWN => {
                if (text_editing) return;
                const chord = (event.key.mod & (c.SDL_KMOD_GUI | c.SDL_KMOD_CTRL)) != 0;
                if (chord) {
                    const selection = self.selected orelse return;
                    if (selection.entry >= self.entries.items.len) return;
                    const ref = FrameRef{ .path = self.entries.items[selection.entry].path, .frame = selection.frame };
                    switch (event.key.key) {
                        c.SDLK_C => self.request = .{ .copy_look = ref },
                        c.SDLK_V => self.request = .{ .paste_look = ref },
                        else => {},
                    }
                    return;
                }
                switch (event.key.key) {
                    c.SDLK_LEFT => self.step(-1),
                    c.SDLK_RIGHT => self.step(1),
                    c.SDLK_UP => self.step(-@as(isize, @intCast(self.columns))),
                    c.SDLK_DOWN => self.step(@intCast(self.columns)),
                    c.SDLK_RETURN, c.SDLK_KP_ENTER => self.openSelected(),
                    else => {},
                }
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (event.button.button != c.SDL_BUTTON_LEFT or event.button.clicks < 2) return;
                for (self.cells.items) |cell| {
                    if (chrome.pointInRect(cell.rect, event.button.x, event.button.y)) {
                        self.selected = cell.selection;
                        self.openSelected();
                        return;
                    }
                }
            },
            else => {},
        }
    }

    fn openSelected(self: *Library) void {
        const selection = self.selected orelse return;
        if (selection.entry >= self.entries.items.len) return;
        self.request = .{ .open_frame = .{ .path = self.entries.items[selection.entry].path, .frame = selection.frame } };
    }

    /// Moves the selection `delta` frames through the whole library, row
    /// by row within a strip.
    fn step(self: *Library, delta: isize) void {
        var flat: usize = 0;
        var total: usize = 0;
        for (self.entries.items, 0..) |*entry, index| {
            if (self.selected) |s| {
                if (s.entry == index) flat = total + s.frame;
            }
            total += if (self.positives) 1 else entry.frameCount();
        }
        if (total == 0) return;
        const target: usize = if (self.selected == null) 0 else @intCast(std.math.clamp(@as(isize, @intCast(flat)) + delta, 0, @as(isize, @intCast(total - 1))));
        var remaining = target;
        for (self.entries.items, 0..) |*entry, index| {
            const count = if (self.positives) 1 else entry.frameCount();
            if (remaining < count) {
                self.selected = .{ .entry = index, .frame = remaining };
                self.scroll_to_selected = true;
                return;
            }
            remaining -= count;
        }
    }
};

/// Where a positive's export goes, in the exports folder.
pub fn positiveOutputPath(allocator: std.mem.Allocator, model: *const State, path: []const u8) ![]u8 {
    return positive.outputPath(allocator, model.processing.output_dir, path);
}

fn textWidth(font: [*c]const c.struct_nk_user_font, text: []const u8) f32 {
    return font.*.width.?(font.*.userdata, font.*.height, text.ptr, @intCast(text.len));
}

fn indexOfPath(paths: []const []u8, path: []const u8) ?usize {
    for (paths, 0..) |candidate, index| if (std.mem.eql(u8, candidate, path)) return index;
    return null;
}

/// Size and modification time, 0 for a file that is not there.
fn fileStamp(io: std.Io, path: []const u8) u64 {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return 0;
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(std.mem.asBytes(&stat.size));
    hasher.update(std.mem.asBytes(&stat.mtime.nanoseconds));
    return hasher.final() | 1;
}

/// What reading a scan depends on: the scan, its hand framing, and the
/// detection settings.
fn scanStamp(io: std.Io, path: []const u8, settings_stamp: u64) u64 {
    var framing_buffer: [std.fs.max_path_bytes + 32]u8 = undefined;
    const framing = std.fmt.bufPrint(&framing_buffer, "{s}{s}", .{ path, cerealgrain.roll.framing_suffix }) catch path;
    var hasher = std.hash.Wyhash.init(settings_stamp);
    hasher.update(std.mem.asBytes(&fileStamp(io, path)));
    hasher.update(std.mem.asBytes(&fileStamp(io, framing)));
    return hasher.final();
}
