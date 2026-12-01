//! The system's open dialogs, for digital positives: image files of the
//! formats this build reads, or a folder. SDL calls back when the person chooses, perhaps on another
//! thread; the choice waits here for the main loop to take it.

const std = @import("std");
const c = @import("sdl_nuklear.zig").c;
const codecs = @import("cerealgrain").codecs;

var mutex: std.atomic.Mutex = .unlocked;
/// The paths chosen, joined by newlines, until taken.
var chosen: ?[]u8 = null;
/// A dialog is open: another is not offered until it closes.
var open = std.atomic.Value(bool).init(false);

const filters = [_]c.SDL_DialogFileFilter{.{ .name = "Images", .pattern = codecs.dialog_pattern }};

pub fn isOpen() bool {
    return open.load(.acquire);
}

/// Asks for image files.
pub fn showFiles(window: *c.SDL_Window) void {
    if (open.swap(true, .acq_rel)) return;
    c.SDL_ShowOpenFileDialog(callback, null, window, &filters, filters.len, null, true);
}

/// Asks for a folder.
pub fn showFolder(window: *c.SDL_Window) void {
    if (open.swap(true, .acq_rel)) return;
    c.SDL_ShowOpenFolderDialog(callback, null, window, null, false);
}

fn callback(userdata: ?*anyopaque, filelist: [*c]const [*c]const u8, filter: c_int) callconv(.c) void {
    _ = userdata;
    _ = filter;
    defer open.store(false, .release);
    // Null on an error; an empty list when cancelled.
    const list = filelist orelse return;
    var joined: std.ArrayList(u8) = .empty;
    var index: usize = 0;
    while (list[index] != null) : (index += 1) {
        if (index != 0) joined.append(std.heap.page_allocator, '\n') catch return;
        joined.appendSlice(std.heap.page_allocator, std.mem.span(list[index])) catch return;
    }
    if (index == 0) {
        joined.deinit(std.heap.page_allocator);
        return;
    }
    const owned = joined.toOwnedSlice(std.heap.page_allocator) catch return;
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
    defer mutex.unlock();
    if (chosen) |old| std.heap.page_allocator.free(old);
    chosen = owned;
}

/// The paths chosen since the last call, newline-separated; the caller
/// frees them with `std.heap.page_allocator`.
pub fn take() ?[]u8 {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
    defer mutex.unlock();
    const result = chosen;
    chosen = null;
    return result;
}
