//! Image file formats, for digital positives. Each format is one file under
//! `codecs/` holding all of its bindings to an outside library, and the
//! optional ones build only when asked (`-Djxl`, `-Draw`), so a codec can be
//! replaced by our own, or taken out, by touching that file, its build
//! lines, and the table below. Every codec gives the same `Image`.
//!
//! Like `tiff.zig`, this module is a leaf: it imports nothing of ours but
//! `tiff.zig` (the TIFF codec wraps it), and processing and the UI import
//! it. Nothing outside `codecs/` touches a codec's library.

const std = @import("std");
const build_options = @import("build_options");

const tiff_codec = @import("codecs/tiff.zig");
const jpeg = @import("codecs/jpeg.zig");
const jxl = if (build_options.codec_jxl) @import("codecs/jxl.zig") else struct {};
const raw = if (build_options.codec_raw) @import("codecs/raw.zig") else struct {};

pub const Format = enum { tiff, jpeg, jpeg_xl, raw };

/// How an image's numbers relate to light.
pub const Encoding = union(enum) {
    /// Display-referred, as the file encodes it, in the space its ICC
    /// profile describes (owned bytes; null for sRGB).
    display: ?[]u8,
    /// Scene-referred linear light in Rec. 2020 primaries (D65), 65535 at
    /// the sensor's clipping point: a camera raw, demosaiced, in the
    /// camera's white balance.
    scene_linear_rec2020,

    pub fn clone(self: Encoding, allocator: std.mem.Allocator) !Encoding {
        return switch (self) {
            .display => |profile| .{ .display = if (profile) |bytes| try allocator.dupe(u8, bytes) else null },
            .scene_linear_rec2020 => .scene_linear_rec2020,
        };
    }

    pub fn deinit(self: Encoding, allocator: std.mem.Allocator) void {
        switch (self) {
            .display => |profile| if (profile) |bytes| allocator.free(bytes),
            .scene_linear_rec2020 => {},
        }
    }

    pub fn isSceneLinear(self: Encoding) bool {
        return self == .scene_linear_rec2020;
    }
};

/// A decoded image, upright (its orientation applied).
pub const Image = struct {
    width: usize,
    height: usize,
    /// RGB, three samples a pixel; 8-bit sources spread by 257.
    pixels: []u16,
    encoding: Encoding,
    dpi: ?u32 = null,
    format: Format,

    pub fn deinit(self: Image, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.encoding.deinit(allocator);
    }
};

pub const Options = struct {
    /// The long side wanted, when less than the whole image will do (a
    /// preview): codecs that can decode smaller (JPEG's DCT scaling, a
    /// raw's half size) give at least this, and others the whole.
    long_side: ?usize = null,
};

const Entry = struct {
    format: Format,
    /// Lower case, without the dot.
    extensions: []const []const u8,
};

const raw_extensions = [_][]const u8{
    "arw", "srf", "sr2", "dng", "nef", "nrw", "cr2", "cr3", "crw", "raf",  "orf", "rw2",
    "rwl", "pef", "srw", "x3f", "3fr", "fff", "iiq", "erf", "mef", "mos", "kdc", "dcr",
};

/// The formats this build reads.
pub const available = blk: {
    var entries: []const Entry = &.{
        .{ .format = .tiff, .extensions = &.{ "tif", "tiff" } },
        .{ .format = .jpeg, .extensions = &.{ "jpg", "jpeg" } },
    };
    if (build_options.codec_jxl) entries = entries ++ &[_]Entry{.{ .format = .jpeg_xl, .extensions = &.{"jxl"} }};
    if (build_options.codec_raw) entries = entries ++ &[_]Entry{.{ .format = .raw, .extensions = &raw_extensions }};
    break :blk entries;
};

/// The format a file is read as, by its extension; null when this build
/// reads no such files.
pub fn formatOf(path: []const u8) ?Format {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return null;
    var lower_buffer: [8]u8 = undefined;
    if (ext.len - 1 > lower_buffer.len) return null;
    const lower = std.ascii.lowerString(&lower_buffer, ext[1..]);
    for (available) |entry| {
        for (entry.extensions) |candidate| if (std.mem.eql(u8, candidate, lower)) return entry.format;
    }
    return null;
}

/// The formats this build reads, in words: "TIFF, JPEG, JPEG XL, or camera
/// raw".
pub const names: []const u8 = blk: {
    var text: []const u8 = "";
    for (available, 0..) |entry, i| {
        const name = switch (entry.format) {
            .tiff => "TIFF",
            .jpeg => "JPEG",
            .jpeg_xl => "JPEG XL",
            .raw => "camera raw",
        };
        const separator = if (i == 0) "" else if (i + 1 == available.len) (if (available.len > 2) ", or " else " or ") else ", ";
        text = text ++ separator ++ name;
    }
    break :blk text;
};

/// The extensions this build reads, `;`-separated, for open dialogs.
pub const dialog_pattern: [:0]const u8 = blk: {
    var text: []const u8 = "";
    for (available) |entry| {
        for (entry.extensions) |ext| text = text ++ (if (text.len == 0) "" else ";") ++ ext;
    }
    break :blk (text ++ "\x00")[0..text.len :0];
};

pub fn decode(allocator: std.mem.Allocator, path: []const u8, options: Options) !Image {
    const format = formatOf(path) orelse return error.UnsupportedImageFormat;
    return switch (format) {
        .tiff => tiff_codec.decode(allocator, path),
        .jpeg => jpeg.decode(allocator, path, options),
        .jpeg_xl => if (build_options.codec_jxl) jxl.decode(allocator, path) else unreachable,
        .raw => if (build_options.codec_raw) raw.decode(allocator, path, options) else unreachable,
    };
}

/// How a file's pixels relate to light, read from its header alone: cheap
/// enough to call when a decode elsewhere has the pixels.
pub fn encodingOf(allocator: std.mem.Allocator, path: []const u8) !Encoding {
    const format = formatOf(path) orelse return error.UnsupportedImageFormat;
    return switch (format) {
        .tiff => tiff_codec.encoding(allocator, path),
        .jpeg => jpeg.encoding(allocator, path),
        .jpeg_xl => if (build_options.codec_jxl) jxl.encoding(allocator, path) else unreachable,
        .raw => .scene_linear_rec2020,
    };
}

/// Whether a file decodes to scene-linear light (a camera raw), known from
/// its name alone.
pub fn sceneLinear(path: []const u8) bool {
    return formatOf(path) == .raw;
}

/// An ICC profile the positive path can decode RGB through: kept only when
/// it describes RGB (a greyscale image's profile does not).
pub fn rgbProfile(allocator: std.mem.Allocator, bytes: []const u8) !?[]u8 {
    if (bytes.len < 128 or !std.mem.eql(u8, bytes[16..20], "RGB ")) return null;
    return try allocator.dupe(u8, bytes);
}

/// RGB from 8-bit samples, one or three a pixel, spread by 257.
pub fn spread8(allocator: std.mem.Allocator, samples: []const u8, channels: usize) ![]u16 {
    const count = samples.len / channels;
    const pixels = try allocator.alloc(u16, count * 3);
    if (channels == 3) {
        for (samples, pixels) |value, *out| out.* = @as(u16, value) * 257;
    } else {
        for (0..count) |i| @memset(pixels[i * 3 ..][0..3], @as(u16, samples[i * channels]) * 257);
    }
    return pixels;
}

/// The files in `dir_path` this build reads, sorted by name ignoring case
/// (none when the folder is missing); the caller frees each path and the
/// slice. A link counts as its file; a broken one does not.
pub fn listFolder(allocator: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![][]u8 {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return allocator.alloc([]u8, 0);
    defer dir.close(io);
    var paths: std.ArrayList([]u8) = .empty;
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit(allocator);
    }
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        if (formatOf(entry.name) == null) continue;
        switch (entry.kind) {
            .file => {},
            .sym_link => {
                const target = dir.statFile(io, entry.name, .{}) catch continue;
                if (target.kind != .file) continue;
            },
            else => continue,
        }
        try paths.append(allocator, try std.fs.path.join(allocator, &.{ dir_path, entry.name }));
    }
    std.mem.sort([]u8, paths.items, {}, struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(std.fs.path.basename(a), std.fs.path.basename(b));
        }
    }.lessThan);
    return paths.toOwnedSlice(allocator);
}

/// Turns RGB pixels upright from an EXIF orientation (1-8), into a new
/// buffer, updating the size.
pub fn applyOrientation(allocator: std.mem.Allocator, pixels: *[]u16, width: *usize, height: *usize, orientation: u16) !void {
    if (orientation <= 1 or orientation > 8) return;
    const w = width.*;
    const h = height.*;
    const swaps = orientation >= 5;
    const out_w = if (swaps) h else w;
    const out_h = if (swaps) w else h;
    const out = try allocator.alloc(u16, pixels.len);
    for (0..out_h) |y| {
        for (0..out_w) |x| {
            // Where output (x, y) comes from in the stored image.
            const sx, const sy = switch (orientation) {
                2 => .{ w - 1 - x, y },
                3 => .{ w - 1 - x, h - 1 - y },
                4 => .{ x, h - 1 - y },
                5 => .{ y, x },
                6 => .{ y, h - 1 - x },
                7 => .{ w - 1 - y, h - 1 - x },
                else => .{ w - 1 - y, x },
            };
            @memcpy(out[(y * out_w + x) * 3 ..][0..3], pixels.*[(sy * w + sx) * 3 ..][0..3]);
        }
    }
    allocator.free(pixels.*);
    pixels.* = out;
    width.* = out_w;
    height.* = out_h;
}

test {
    std.testing.refAllDecls(@This());
    _ = tiff_codec;
    _ = jpeg;
    if (build_options.codec_jxl) _ = jxl;
    if (build_options.codec_raw) _ = raw;
}

test "formats are read by extension, whatever its case" {
    try std.testing.expectEqual(@as(?Format, .tiff), formatOf("a/b/photo.TIF"));
    try std.testing.expectEqual(@as(?Format, .jpeg), formatOf("photo.jpeg"));
    try std.testing.expectEqual(@as(?Format, null), formatOf("notes.txt"));
    try std.testing.expectEqual(@as(?Format, null), formatOf("no_extension"));
    if (build_options.codec_raw) try std.testing.expectEqual(@as(?Format, .raw), formatOf("DSC00012.ARW"));
    if (build_options.codec_jxl) try std.testing.expectEqual(@as(?Format, .jpeg_xl), formatOf("photo.jxl"));
    try std.testing.expect(std.mem.indexOf(u8, dialog_pattern, "tif;tiff;jpg;jpeg") != null);
}

test "an orientation turns the pixels upright" {
    const allocator = std.testing.allocator;
    // 2 x 1: red then green.
    var pixels = try allocator.dupe(u16, &.{ 1, 0, 0, 0, 1, 0 });
    defer allocator.free(pixels);
    var w: usize = 2;
    var h: usize = 1;
    // 6: the camera turned clockwise; shown upright the image is 1 x 2,
    // red on top.
    try applyOrientation(allocator, &pixels, &w, &h, 6);
    try std.testing.expectEqual(@as(usize, 1), w);
    try std.testing.expectEqual(@as(usize, 2), h);
    try std.testing.expectEqualSlices(u16, &.{ 1, 0, 0, 0, 1, 0 }, pixels);
    try applyOrientation(allocator, &pixels, &w, &h, 3);
    try std.testing.expectEqualSlices(u16, &.{ 0, 1, 0, 1, 0, 0 }, pixels);
}

test "a folder lists the files this build reads" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "b.JPG", "a.tif", "notes.txt", ".hidden.jpg", "c.arw" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    const dir = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir);
    const paths = try listFolder(allocator, io, dir);
    defer {
        for (paths) |path| allocator.free(path);
        allocator.free(paths);
    }
    const expected: []const []const u8 = if (build_options.codec_raw) &.{ "a.tif", "b.JPG", "c.arw" } else &.{ "a.tif", "b.JPG" };
    try std.testing.expectEqual(expected.len, paths.len);
    for (expected, paths) |name, path| try std.testing.expectEqualStrings(name, std.fs.path.basename(path));
    const missing = try listFolder(allocator, io, "no/such/folder");
    defer allocator.free(missing);
    try std.testing.expectEqual(@as(usize, 0), missing.len);
}
