const std = @import("std");
const builtin = @import("builtin");
const monotonicNowNs = @import("clock.zig").monotonicNowNs;

const c = @cImport({
    @cInclude("tiffio.h");
    @cInclude("libdeflate.h");
    @cInclude("time.h");
});

pub const scanner_custom_lut_tag: u32 = 50000;
pub const scanner_custom_lut_name: [:0]const u8 = "CustomFilmLUTs";
pub const scanner_custom_lut_marker = "Custom film LUTs applied";
/// The 768-byte gamma LUT (R, G, B x 256) the scanner applied to page 0,
/// stored as BYTE values; loaders invert it. See `linearizeRgb16`.
pub const scanner_lut_tag: u32 = 50001;
pub const scanner_lut_name: [:0]const u8 = "ScannerGammaLUT";
pub const scanner_lut_len: usize = 768;
pub const export_metadata_tag: u32 = 65000;
pub const export_metadata_name: [:0]const u8 = "CerealGrainMetadata";

var custom_tags_installed = false;
var previous_tag_extender: c.TIFFExtendProc = null;
var custom_field_infos = [_]c.TIFFFieldInfo{
    asciiFieldInfo(scanner_custom_lut_tag, scanner_custom_lut_name),
    asciiFieldInfo(export_metadata_tag, export_metadata_name),
    byteArrayFieldInfo(scanner_lut_tag, scanner_lut_name),
};

pub const Image = struct {
    width: u32,
    height: u32,
    samples_per_pixel: u16,
    bits_per_sample: u16,
    data: []u8,

    pub fn deinit(self: Image, allocator: std.mem.Allocator) void {
        allocator.free(self.data);
    }
};

pub const PageInfo = struct {
    width: u32,
    height: u32,
    /// The colour samples: 1 (grey) or 3 (RGB).
    samples_per_pixel: u16,
    bits_per_sample: u16,
    /// Further samples stored with each pixel (alpha), which reading drops.
    extra_samples: u16 = 0,
};

pub const RgbIrPageInfo = struct {
    rgb: PageInfo,
    ir: ?PageInfo = null,
};

pub const ImageView = struct {
    width: u32,
    height: u32,
    samples_per_pixel: u16,
    bits_per_sample: u16,
    data: []const u8,
};

pub const RgbIrPages = struct {
    rgb: Image,
    ir: ?Image = null,

    pub fn deinit(self: RgbIrPages, allocator: std.mem.Allocator) void {
        self.rgb.deinit(allocator);
        if (self.ir) |ir| ir.deinit(allocator);
    }
};

pub const RgbPageWithMetadata = struct {
    rgb: Image,
    dpi: ?u32 = null,
    ir: ?PageInfo = null,

    pub fn deinit(self: RgbPageWithMetadata, allocator: std.mem.Allocator) void {
        self.rgb.deinit(allocator);
    }
};

pub const RgbPageMetadataTimings = struct {
    open_ifd_ns: u64 = 0,
    rgb_read_ns: u64 = 0,
    ir_info_ns: u64 = 0,
};

pub const ImageList = struct {
    paths: [][]u8,

    pub fn deinit(self: ImageList, allocator: std.mem.Allocator) void {
        for (self.paths) |path| allocator.free(path);
        allocator.free(self.paths);
    }
};

/// The Software tag of every scan and export: the program and its commit.
pub const software = "CerealGrain " ++ @import("build_options").version;

pub const ScannerMetadata = struct {
    make: []const u8 = "EPSON",
    model: []const u8 = "Epson Scanner",
    software: []const u8 = software,
    dpi: ?u32 = null,
    datetime: ?[]const u8 = null,
    custom_luts_applied: bool = false,
    gamma_lut: ?*const [scanner_lut_len]u8 = null,
};

pub const Compression = enum { none, deflate };

pub const WriteImageOptions = struct {
    metadata_json: ?[]const u8 = null,
    big_tiff: bool = false,
    compression: Compression = .none,
    /// Written as XResolution/YResolution in pixels per inch.
    dpi: ?u32 = null,
    /// TIFF DateTime, "YYYY:MM:DD HH:MM:SS".
    datetime: ?[]const u8 = null,
    software: ?[]const u8 = null,
    /// An ICC profile to embed: the colour space the pixels are in.
    icc_profile: ?[]const u8 = null,
};

pub fn readDpi(allocator: std.mem.Allocator, path: []const u8) !?u32 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "r") orelse return null;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return null;
    return readCurrentDpi(tiff);
}

fn readCurrentDpi(tiff: *c.TIFF) ?u32 {
    var x_resolution: f32 = 0;
    if (c.TIFFGetField(tiff, c.TIFFTAG_XRESOLUTION, &x_resolution) == 0) {
        return null;
    }
    if (!std.math.isFinite(x_resolution) or x_resolution <= 0) return null;
    if (x_resolution > @as(f32, @floatFromInt(std.math.maxInt(u32)))) return null;
    return @intFromFloat(x_resolution);
}

pub fn writeScannerMetadata(allocator: std.mem.Allocator, path: []const u8, metadata: ScannerMetadata) !void {
    return writeScannerPageMetadata(allocator, path, 0, metadata);
}

pub fn writeScannerPageMetadata(allocator: std.mem.Allocator, path: []const u8, page: u16, metadata: ScannerMetadata) !void {
    if (metadata.custom_luts_applied or metadata.gamma_lut != null) ensureCustomTagsRegistered();

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "r+") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, page) == 0) return error.MissingTiffPage;
    try setScannerMetadataFields(allocator, tiff, metadata);
    if (c.TIFFRewriteDirectory(tiff) == 0) return error.TiffMetadataFailed;
}

fn setScannerMetadataFields(allocator: std.mem.Allocator, tiff: *c.TIFF, metadata: ScannerMetadata) !void {
    const make_z = try allocator.dupeZ(u8, metadata.make);
    defer allocator.free(make_z);
    const model_z = try allocator.dupeZ(u8, metadata.model);
    defer allocator.free(model_z);
    const software_z = try allocator.dupeZ(u8, metadata.software);
    defer allocator.free(software_z);

    try setAsciiField(tiff, c.TIFFTAG_MAKE, make_z.ptr);
    try setAsciiField(tiff, c.TIFFTAG_MODEL, model_z.ptr);
    try setAsciiField(tiff, c.TIFFTAG_SOFTWARE, software_z.ptr);

    var datetime_buffer: [20]u8 = undefined;
    if (metadata.datetime orelse currentTiffDateTime(&datetime_buffer)) |datetime| {
        const datetime_z = try allocator.dupeZ(u8, datetime);
        defer allocator.free(datetime_z);
        try setAsciiField(tiff, c.TIFFTAG_DATETIME, datetime_z.ptr);
    }

    if (metadata.dpi) |dpi| {
        const dpi_f: f32 = @floatFromInt(dpi);
        try setFloatField(tiff, c.TIFFTAG_XRESOLUTION, dpi_f);
        try setFloatField(tiff, c.TIFFTAG_YRESOLUTION, dpi_f);
        try setShortField(tiff, c.TIFFTAG_RESOLUTIONUNIT, c.RESUNIT_INCH);
    }

    if (metadata.custom_luts_applied) {
        const marker_z = try allocator.dupeZ(u8, scanner_custom_lut_marker);
        defer allocator.free(marker_z);
        try setAsciiField(tiff, scanner_custom_lut_tag, marker_z.ptr);
    }
    if (metadata.gamma_lut) |lut| {
        if (c.TIFFSetField(tiff, scanner_lut_tag, @as(u32, scanner_lut_len), lut) == 0) return error.TiffMetadataFailed;
    }
}

pub fn loadRgbIrPages(allocator: std.mem.Allocator, path: []const u8) !RgbIrPages {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    ensureCustomTagsRegistered();
    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return error.MissingRgbPage;
    const rgb = try readCurrentPage(allocator, tiff);
    errdefer rgb.deinit(allocator);
    try applyScannerLut(allocator, tiff, rgb);

    var ir: ?Image = null;
    errdefer if (ir) |page| page.deinit(allocator);
    if (c.TIFFSetDirectory(tiff, 2) != 0) {
        ir = try readCurrentPage(allocator, tiff);
    }

    return .{ .rgb = rgb, .ir = ir };
}

pub fn readRgbIrPageInfo(allocator: std.mem.Allocator, path: []const u8) !RgbIrPageInfo {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return error.MissingRgbPage;
    const rgb = try readCurrentPageInfo(tiff);

    const ir = if (c.TIFFSetDirectory(tiff, 2) != 0)
        try readCurrentPageInfo(tiff)
    else
        null;

    return .{ .rgb = rgb, .ir = ir };
}

/// The IR page, without reading the RGB; null when the scan has none.
pub fn loadIrPage(allocator: std.mem.Allocator, path: []const u8) !?Image {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 2) == 0) return null;
    return try readCurrentPage(allocator, tiff);
}

pub fn loadRgbPage(allocator: std.mem.Allocator, path: []const u8) !Image {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    ensureCustomTagsRegistered();
    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return error.MissingRgbPage;
    const rgb = try readCurrentPage(allocator, tiff);
    errdefer rgb.deinit(allocator);
    try applyScannerLut(allocator, tiff, rgb);
    return rgb;
}

/// Rows `first_row` up to `first_row + row_count` of the RGB page (fewer at
/// the page's end), with the scanner LUT inverted, without reading the rest.
/// The ICC profile embedded in the first page, if any.
pub fn readIccProfile(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);
    var size: u32 = 0;
    var data: ?*anyopaque = null;
    if (c.TIFFGetField(tiff, c.TIFFTAG_ICCPROFILE, &size, &data) == 0) return null;
    const bytes: [*]const u8 = @ptrCast(data orelse return null);
    return try allocator.dupe(u8, bytes[0..size]);
}

pub fn loadRgbPageRows(allocator: std.mem.Allocator, path: []const u8, first_row: u32, row_count: u32) !Image {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    ensureCustomTagsRegistered();
    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return error.MissingRgbPage;
    const info = try readCurrentPageInfo(tiff);
    // Scans have no alpha; band reads take the samples as stored.
    if (info.extra_samples != 0) return error.UnsupportedTiff;
    if (first_row >= info.height) return error.RowsOutsidePage;
    const rows = @min(row_count, info.height - first_row);
    const scanline_size_raw = c.TIFFScanlineSize(tiff);
    if (scanline_size_raw <= 0) return error.UnsupportedTiff;
    const scanline_size: usize = @intCast(scanline_size_raw);
    if (scanline_size != try expectedScanlineSize(info.width, info.samples_per_pixel, info.bits_per_sample)) {
        return error.UnsupportedTiff;
    }

    const data = try allocator.alloc(u8, try std.math.mul(usize, scanline_size, rows));
    errdefer allocator.free(data);
    for (0..rows) |index| {
        const offset = index * scanline_size;
        if (c.TIFFReadScanline(tiff, data[offset .. offset + scanline_size].ptr, first_row + @as(u32, @intCast(index)), 0) < 0) {
            return error.TiffReadFailed;
        }
    }
    const image = Image{
        .width = info.width,
        .height = rows,
        .samples_per_pixel = info.samples_per_pixel,
        .bits_per_sample = info.bits_per_sample,
        .data = data,
    };
    try applyScannerLut(allocator, tiff, image);
    return image;
}

/// The RGB page read from the top a band of rows at a time, with the
/// scanner LUT inverted, so a large scan can be scaled down without holding
/// it whole.
pub const RgbRowReader = struct {
    tiff: *c.TIFF,
    info: PageInfo,
    dpi: ?u32,
    /// The IR page's, when the scan has one.
    ir: ?PageInfo,
    scanline_size: usize,
    /// Inverse scanner LUT tables, three of 65536, when the page has a LUT.
    lut_tables: ?[]u16,
    next_row: u32 = 0,

    pub fn open(allocator: std.mem.Allocator, path: []const u8) !RgbRowReader {
        const path_z = try allocator.dupeZ(u8, path);
        defer allocator.free(path_z);
        ensureCustomTagsRegistered();
        const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
        errdefer c.TIFFClose(tiff);
        const ir = if (c.TIFFSetDirectory(tiff, 2) != 0) try readCurrentPageInfo(tiff) else null;
        if (c.TIFFSetDirectory(tiff, 0) == 0) return error.MissingRgbPage;
        const info = try readCurrentPageInfo(tiff);
        if (info.extra_samples != 0) return error.UnsupportedTiff;
        const scanline_size_raw = c.TIFFScanlineSize(tiff);
        if (scanline_size_raw <= 0) return error.UnsupportedTiff;
        const scanline_size: usize = @intCast(scanline_size_raw);
        if (scanline_size != try expectedScanlineSize(info.width, info.samples_per_pixel, info.bits_per_sample)) {
            return error.UnsupportedTiff;
        }
        var lut_tables: ?[]u16 = null;
        if (info.samples_per_pixel == 3 and info.bits_per_sample == 16) {
            var count: u32 = 0;
            var raw: ?*const u8 = null;
            if (c.TIFFGetField(tiff, scanner_lut_tag, &count, &raw) != 0 and count == scanner_lut_len) {
                if (raw) |lut_ptr| {
                    const lut: *const [scanner_lut_len]u8 = @ptrCast(lut_ptr);
                    lut_tables = try inverseLutTables(allocator, lut);
                }
            }
        }
        return .{
            .tiff = tiff,
            .info = info,
            .dpi = readCurrentDpi(tiff),
            .ir = ir,
            .scanline_size = scanline_size,
            .lut_tables = lut_tables,
        };
    }

    pub fn close(self: *RgbRowReader, allocator: std.mem.Allocator) void {
        if (self.lut_tables) |tables| allocator.free(tables);
        c.TIFFClose(self.tiff);
    }

    /// Reads the next rows into `out`, as many whole rows as fit; returns
    /// how many (0 at the page's end).
    pub fn read(self: *RgbRowReader, out: []u8) !u32 {
        const fit: u32 = @intCast(out.len / self.scanline_size);
        const rows = @min(fit, self.info.height - self.next_row);
        for (0..rows) |index| {
            const line = out[index * self.scanline_size ..][0..self.scanline_size];
            if (c.TIFFReadScanline(self.tiff, line.ptr, self.next_row + @as(u32, @intCast(index)), 0) < 0) {
                return error.TiffReadFailed;
            }
        }
        if (self.lut_tables) |tables| applyInverseLut(tables, out[0 .. rows * self.scanline_size]);
        self.next_row += rows;
        return rows;
    }
};

pub fn loadRgbPageWithMetadata(allocator: std.mem.Allocator, path: []const u8) !RgbPageWithMetadata {
    return loadRgbPageWithMetadataTimed(allocator, path, null);
}

pub fn loadRgbPageWithMetadataTimed(
    allocator: std.mem.Allocator,
    path: []const u8,
    timings: ?*RgbPageMetadataTimings,
) !RgbPageWithMetadata {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const open_started = monotonicNowNs();
    ensureCustomTagsRegistered();
    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return error.MissingRgbPage;
    const dpi = readCurrentDpi(tiff);
    const rgb_info = try readCurrentPageInfo(tiff);
    if (timings) |target| target.open_ifd_ns = monotonicNowNs() - open_started;

    const rgb_started = monotonicNowNs();
    const rgb = try readCurrentPageWithInfo(allocator, tiff, rgb_info);
    errdefer rgb.deinit(allocator);
    try applyScannerLut(allocator, tiff, rgb);
    if (timings) |target| target.rgb_read_ns = monotonicNowNs() - rgb_started;

    const ir_started = monotonicNowNs();
    const ir = if (c.TIFFSetDirectory(tiff, 2) != 0)
        try readCurrentPageInfo(tiff)
    else
        null;
    if (timings) |target| target.ir_info_ns = monotonicNowNs() - ir_started;

    return .{ .rgb = rgb, .dpi = dpi, .ir = ir };
}

pub fn writeImage(
    allocator: std.mem.Allocator,
    path: []const u8,
    image: ImageView,
    options: WriteImageOptions,
) !void {
    if (options.metadata_json != null) ensureCustomTagsRegistered();

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const mode = if (options.big_tiff) "w8" else "w";

    const tiff = openTiff(path_z.ptr, mode) orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    try writeImageDirectory(allocator, tiff, image, options);
}

pub const ScanPage = struct {
    image: ImageView,
    metadata: ?ScannerMetadata = null,
};

/// Writes scanner pages (for example RGB, thumbnail, IR) into one TIFF,
/// switching to BigTIFF when the pixel data would not fit a classic TIFF.
pub fn writeScanPages(allocator: std.mem.Allocator, path: []const u8, pages: []const ScanPage) !void {
    var total_bytes: u64 = 0;
    for (pages) |page| {
        total_bytes += page.image.data.len;
        if (page.metadata) |metadata| {
            if (metadata.custom_luts_applied or metadata.gamma_lut != null) ensureCustomTagsRegistered();
        }
    }
    const classic_limit: u64 = 0xF000_0000;

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const tiff = openTiff(path_z.ptr, if (total_bytes > classic_limit) "w8" else "w") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    for (pages) |page| {
        const scanline = try expectedScanlineSize(page.image.width, page.image.samples_per_pixel, page.image.bits_per_sample);
        const rows_per_strip: u32 = @intCast(@max(1, @min(page.image.height, scan_strip_bytes / @max(scanline, 1))));
        try setImageFields(tiff, page.image, rows_per_strip, .none);
        if (page.metadata) |metadata| try setScannerMetadataFields(allocator, tiff, metadata);
        try writeImageData(tiff, page.image, rows_per_strip);
    }
}

const scan_strip_bytes: usize = 4 * 1024 * 1024;

pub fn readAsciiTag(allocator: std.mem.Allocator, path: []const u8, tag: u32, name: []const u8) !?[]u8 {
    _ = name;
    if (isPrivateTag(tag) and !isKnownPrivateTag(tag)) return null;
    if (isPrivateTag(tag)) ensureCustomTagsRegistered();

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "r") orelse return null;
    defer c.TIFFClose(tiff);

    if (c.TIFFSetDirectory(tiff, 0) == 0) return null;

    var value_ptr: [*c]const u8 = null;
    if (c.TIFFGetField(tiff, tag, &value_ptr) == 0 or value_ptr == null) return null;
    return try allocator.dupe(u8, std.mem.sliceTo(value_ptr, 0));
}

/// The compression of the first page, or null for a scheme this module
/// does not write.
pub fn readCompression(allocator: std.mem.Allocator, path: []const u8) !?Compression {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    var scheme: u16 = c.COMPRESSION_NONE;
    _ = c.TIFFGetField(tiff, c.TIFFTAG_COMPRESSION, &scheme);
    return switch (scheme) {
        c.COMPRESSION_NONE => .none,
        c.COMPRESSION_ADOBE_DEFLATE => .deflate,
        else => null,
    };
}

/// The first page's DateTime tag, if any.
pub fn readDateTime(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    return readAsciiTag(allocator, path, c.TIFFTAG_DATETIME, "DateTime");
}

pub fn readExportMetadataJson(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    return readAsciiTag(allocator, path, export_metadata_tag, export_metadata_name);
}

pub fn findImages(allocator: std.mem.Allocator, io: std.Io, directory: []const u8) !ImageList {
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch {
        return .{ .paths = &.{} };
    };
    defer dir.close(io);

    var paths = std.array_list.Managed([]u8).init(allocator);
    errdefer {
        for (paths.items) |path| allocator.free(path);
        paths.deinit();
    }

    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (!isTiffFileName(entry.name) or isScanInProgress(entry.name)) continue;
        switch (entry.kind) {
            .file => {},
            // A link to a scan counts as the scan; a broken one does not.
            .sym_link => {
                const target = dir.statFile(io, entry.name, .{}) catch continue;
                if (target.kind != .file) continue;
            },
            else => continue,
        }
        const full_path = try joinPath(allocator, directory, entry.name);
        try paths.append(full_path);
    }

    std.mem.sort([]u8, paths.items, {}, lessThanBasenameIgnoreCase);
    return .{ .paths = try paths.toOwnedSlice() };
}

pub fn generateUniquePath(allocator: std.mem.Allocator, io: std.Io, base_path: []const u8) ![]u8 {
    if (!pathExists(io, base_path)) return allocator.dupe(u8, base_path);

    const dir = std.fs.path.dirname(base_path);
    const base_name = std.fs.path.basename(base_path);
    const stem = std.fs.path.stem(base_name);
    const suffix = std.fs.path.extension(base_name);

    var counter: u32 = 2;
    while (counter <= 999) : (counter += 1) {
        const candidate_name = try std.fmt.allocPrint(allocator, "{s}_{d:0>3}{s}", .{ stem, counter, suffix });
        defer allocator.free(candidate_name);
        const candidate = if (dir) |dir_name|
            try joinPath(allocator, dir_name, candidate_name)
        else
            try allocator.dupe(u8, candidate_name);
        if (!pathExists(io, candidate)) return candidate;
        allocator.free(candidate);
    }
    return error.NoUniquePath;
}

pub fn nextScanNumber(io: std.Io, directory: []const u8, prefix: []const u8) !usize {
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch return 1;
    defer dir.close(io);

    var highest: usize = 0;
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!isTiffFileName(entry.name) or !std.mem.startsWith(u8, entry.name, prefix)) continue;
        const rest = entry.name[prefix.len..];
        const digits_end = std.mem.indexOfNone(u8, rest, "0123456789") orelse rest.len;
        const number = std.fmt.parseInt(usize, rest[0..digits_end], 10) catch continue;
        highest = @max(highest, number);
    }
    return highest + 1;
}

/// Linux scans are written as `<name>` + this and renamed when finished.
pub const partial_suffix = ".partial.tiff";

/// A scan still being written: the Linux scan's partial file, or its RGB+IR
/// passes' intermediates (`<name>.rgb.tmp.tiff` and the like).
fn isScanInProgress(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, partial_suffix) or std.ascii.endsWithIgnoreCase(name, ".tmp.tiff");
}

pub fn isTiffFileName(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".tif") or std.ascii.endsWithIgnoreCase(name, ".tiff");
}

fn writeImageDirectory(
    allocator: std.mem.Allocator,
    tiff: *c.TIFF,
    image: ImageView,
    options: WriteImageOptions,
) !void {
    const rows_per_strip: u32 = switch (options.compression) {
        .none => image.height,
        .deflate => blk: {
            const scanline = try expectedScanlineSize(image.width, image.samples_per_pixel, image.bits_per_sample);
            break :blk @intCast(@max(1, @min(image.height, scan_strip_bytes / @max(scanline, 1))));
        },
    };
    try setImageFields(tiff, image, rows_per_strip, options.compression);

    if (options.metadata_json) |json| {
        const json_z = try allocator.dupeZ(u8, json);
        defer allocator.free(json_z);
        try setAsciiField(tiff, export_metadata_tag, json_z.ptr);
    }
    if (options.icc_profile) |icc| {
        const size = std.math.cast(u32, icc.len) orelse return error.TiffMetadataFailed;
        if (c.TIFFSetField(tiff, c.TIFFTAG_ICCPROFILE, size, icc.ptr) == 0) return error.TiffMetadataFailed;
    }
    if (options.dpi) |dpi| {
        const dpi_f: f32 = @floatFromInt(dpi);
        try setFloatField(tiff, c.TIFFTAG_XRESOLUTION, dpi_f);
        try setFloatField(tiff, c.TIFFTAG_YRESOLUTION, dpi_f);
        try setShortField(tiff, c.TIFFTAG_RESOLUTIONUNIT, c.RESUNIT_INCH);
    }
    if (options.datetime) |datetime| {
        const datetime_z = try allocator.dupeZ(u8, datetime);
        defer allocator.free(datetime_z);
        try setAsciiField(tiff, c.TIFFTAG_DATETIME, datetime_z.ptr);
    }
    if (options.software) |name| {
        const software_z = try allocator.dupeZ(u8, name);
        defer allocator.free(software_z);
        try setAsciiField(tiff, c.TIFFTAG_SOFTWARE, software_z.ptr);
    }

    const parallel_deflate = options.compression == .deflate and builtin.cpu.arch.endian() == .little and
        (image.bits_per_sample == 8 or image.bits_per_sample == 16);
    if (parallel_deflate) {
        try writeDeflateStripsParallel(allocator, tiff, image, rows_per_strip);
    } else {
        try writeImageData(tiff, image, rows_per_strip);
    }
}

/// libtiff's level for libdeflate when none is set.
const deflate_level: c_int = 6;

/// Deflate with horizontal differencing, as libtiff encodes it (libdeflate,
/// zlib-wrapped, on each strip's differenced rows), but strips compressed on
/// several threads and handed to libtiff as raw strips in order. Exports are
/// hundreds of megabytes, and libtiff compresses one strip at a time.
fn writeDeflateStripsParallel(allocator: std.mem.Allocator, tiff: *c.TIFF, image: ImageView, rows_per_strip: u32) !void {
    const scanline = image.data.len / @max(image.height, 1);
    const strip_bytes = @as(usize, rows_per_strip) * scanline;
    const strip_count = (image.data.len + strip_bytes - 1) / strip_bytes;
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const worker_count = @max(1, @min(strip_count, if (cpu_count > 1) cpu_count - 1 else 1));
    const batch = @min(strip_count, worker_count * 2);

    // A compressor holds its own state, so each thread gets one.
    const compressors = try allocator.alloc(*c.struct_libdeflate_compressor, worker_count);
    defer allocator.free(compressors);
    var allocated: usize = 0;
    defer for (compressors[0..allocated]) |compressor| c.libdeflate_free_compressor(compressor);
    for (compressors) |*compressor| {
        compressor.* = c.libdeflate_alloc_compressor(deflate_level) orelse return error.OutOfMemory;
        allocated += 1;
    }
    const bound = c.libdeflate_zlib_compress_bound(compressors[0], strip_bytes);

    const slots = try allocator.alloc(DeflateSlot, batch);
    defer allocator.free(slots);
    const buffers = try allocator.alloc(u8, batch * (strip_bytes + bound));
    defer allocator.free(buffers);
    for (slots, 0..) |*slot, index| {
        const base = index * (strip_bytes + bound);
        slot.* = .{ .scratch = buffers[base..][0..strip_bytes], .compressed = buffers[base + strip_bytes ..][0..bound] };
    }
    const threads = try allocator.alloc(std.Thread, worker_count);
    defer allocator.free(threads);

    var first: usize = 0;
    while (first < strip_count) : (first += batch) {
        const count = @min(batch, strip_count - first);
        for (slots[0..count], first..) |*slot, strip| {
            const offset = strip * strip_bytes;
            slot.source = image.data[offset..][0..@min(strip_bytes, image.data.len - offset)];
            slot.scanline = scanline;
            slot.samples_per_pixel = image.samples_per_pixel;
            slot.bits_per_sample = image.bits_per_sample;
            slot.compressed_len = 0;
            slot.failed = false;
        }
        const workers = @min(worker_count, count);
        var started: usize = 0;
        errdefer for (threads[0..started]) |thread| thread.join();
        for (0..workers) |worker| {
            threads[worker] = try std.Thread.spawn(.{}, compressDeflateSlots, .{ slots[0..count], compressors[worker], worker, workers });
            started += 1;
        }
        for (threads[0..workers]) |thread| thread.join();
        for (slots[0..count], first..) |slot, strip| {
            if (slot.failed) return error.TiffWriteFailed;
            if (c.TIFFWriteRawStrip(tiff, @intCast(strip), @constCast(slot.compressed.ptr), @intCast(slot.compressed_len)) < 0) {
                return error.TiffWriteFailed;
            }
        }
    }
    if (c.TIFFWriteDirectory(tiff) == 0) return error.TiffWriteFailed;
}

const DeflateSlot = struct {
    source: []const u8 = &.{},
    scratch: []u8,
    compressed: []u8,
    compressed_len: usize = 0,
    scanline: usize = 0,
    samples_per_pixel: u16 = 0,
    bits_per_sample: u16 = 0,
    failed: bool = false,
};

fn compressDeflateSlots(slots: []DeflateSlot, compressor: *c.struct_libdeflate_compressor, worker: usize, workers: usize) void {
    var index = worker;
    while (index < slots.len) : (index += workers) {
        const slot = &slots[index];
        const scratch = slot.scratch[0..slot.source.len];
        horizontalDifference(slot.source, scratch, slot.scanline, slot.samples_per_pixel, slot.bits_per_sample);
        const compressed_len = c.libdeflate_zlib_compress(compressor, scratch.ptr, scratch.len, slot.compressed.ptr, slot.compressed.len);
        if (compressed_len == 0) {
            slot.failed = true;
            continue;
        }
        slot.compressed_len = compressed_len;
    }
}

/// libtiff's horizontal predictor: each sample minus the same channel of
/// the pixel before it, row by row, wrapping.
fn horizontalDifference(source: []const u8, output: []u8, scanline: usize, samples_per_pixel: u16, bits_per_sample: u16) void {
    var row: usize = 0;
    while (row < source.len) : (row += scanline) {
        const in_row = source[row..][0..scanline];
        const out_row = output[row..][0..scanline];
        switch (bits_per_sample) {
            16 => {
                const stride: usize = samples_per_pixel;
                const samples = scanline / 2;
                for (0..samples) |i| {
                    const value = std.mem.readInt(u16, in_row[i * 2 ..][0..2], .little);
                    const previous = if (i >= stride) std.mem.readInt(u16, in_row[(i - stride) * 2 ..][0..2], .little) else 0;
                    std.mem.writeInt(u16, out_row[i * 2 ..][0..2], value -% previous, .little);
                }
            },
            8 => {
                const stride: usize = samples_per_pixel;
                for (0..scanline) |i| {
                    out_row[i] = in_row[i] -% (if (i >= stride) in_row[i - stride] else 0);
                }
            },
            else => unreachable,
        }
    }
}

fn setImageFields(tiff: *c.TIFF, image: ImageView, rows_per_strip: u32, compression: Compression) !void {
    const expected_len = try std.math.mul(
        usize,
        image.height,
        try expectedScanlineSize(image.width, image.samples_per_pixel, image.bits_per_sample),
    );
    if (expected_len != image.data.len) return error.UnsupportedTiff;

    _ = c.TIFFSetField(tiff, c.TIFFTAG_IMAGEWIDTH, @as(u32, image.width));
    _ = c.TIFFSetField(tiff, c.TIFFTAG_IMAGELENGTH, @as(u32, image.height));
    _ = c.TIFFSetField(tiff, c.TIFFTAG_SAMPLESPERPIXEL, @as(u16, image.samples_per_pixel));
    _ = c.TIFFSetField(tiff, c.TIFFTAG_BITSPERSAMPLE, @as(u16, image.bits_per_sample));
    switch (compression) {
        .none => _ = c.TIFFSetField(tiff, c.TIFFTAG_COMPRESSION, @as(u16, c.COMPRESSION_NONE)),
        // Horizontal differencing suits continuous-tone images. On film
        // exports level 6 is 3-5% smaller than level 1 and about 1% larger
        // than level 9 at a third of its time.
        .deflate => {
            if (c.TIFFSetField(tiff, c.TIFFTAG_COMPRESSION, @as(u16, c.COMPRESSION_ADOBE_DEFLATE)) == 0) return error.TiffWriteFailed;
            if (c.TIFFSetField(tiff, c.TIFFTAG_PREDICTOR, @as(u16, c.PREDICTOR_HORIZONTAL)) == 0) return error.TiffWriteFailed;
            if (c.TIFFSetField(tiff, c.TIFFTAG_ZIPQUALITY, @as(c_int, 6)) == 0) return error.TiffWriteFailed;
        },
    }
    _ = c.TIFFSetField(tiff, c.TIFFTAG_PLANARCONFIG, @as(u16, c.PLANARCONFIG_CONTIG));
    _ = c.TIFFSetField(tiff, c.TIFFTAG_ROWSPERSTRIP, rows_per_strip);
    const photometric: u16 = if (image.samples_per_pixel == 3) c.PHOTOMETRIC_RGB else c.PHOTOMETRIC_MINISBLACK;
    _ = c.TIFFSetField(tiff, c.TIFFTAG_PHOTOMETRIC, photometric);
}

fn writeImageData(tiff: *c.TIFF, image: ImageView, rows_per_strip: u32) !void {
    const strip_bytes = @as(usize, rows_per_strip) * (image.data.len / @max(image.height, 1));
    var strip: u32 = 0;
    var offset: usize = 0;
    while (offset < image.data.len) : (strip += 1) {
        const len = @min(strip_bytes, image.data.len - offset);
        if (c.TIFFWriteEncodedStrip(tiff, strip, @constCast(image.data[offset..].ptr), @intCast(len)) < 0) {
            return error.TiffWriteFailed;
        }
        offset += len;
    }
    if (c.TIFFWriteDirectory(tiff) == 0) return error.TiffWriteFailed;
}

/// Undoes the scanner LUT recorded on the current page, if any.
fn applyScannerLut(allocator: std.mem.Allocator, tiff: *c.TIFF, image: Image) !void {
    if (image.samples_per_pixel != 3 or image.bits_per_sample != 16) return;
    var count: u32 = 0;
    var raw: ?*const u8 = null;
    if (c.TIFFGetField(tiff, scanner_lut_tag, &count, &raw) == 0) return;
    if (count != scanner_lut_len) return;
    const lut: *const [scanner_lut_len]u8 = @ptrCast(raw orelse return);
    try linearizeRgb16(allocator, image.data, lut);
}

/// Maps 16-bit RGB samples scanned through a gamma LUT back to values
/// proportional to the sensor signal, in place.
///
/// The scanner looks up sensor value `s` at `lut[s / 256]`, interpolates
/// linearly between entries using the low bits, and outputs about
/// `257 * lut`, so the output keeps 16-bit precision. The inverse maps each
/// output onto the sensor scale and multiplies by one per-channel factor that
/// puts the LUT's white point at 65535. That factor is a constant density
/// offset per channel, which Dmin subtraction removes. Outputs clipped at
/// the black or white end map to the black or white point.
pub fn linearizeRgb16(allocator: std.mem.Allocator, data: []u8, lut: *const [scanner_lut_len]u8) !void {
    const tables = try inverseLutTables(allocator, lut);
    defer allocator.free(tables);
    applyInverseLut(tables, data);
}

/// The inverse of each channel's LUT, three tables of 65536.
fn inverseLutTables(allocator: std.mem.Allocator, lut: *const [scanner_lut_len]u8) ![]u16 {
    const tables = try allocator.alloc(u16, 3 * 65536);
    for (0..3) |channel| {
        const table = tables[channel * 65536 ..][0..65536];
        if (!buildInverseLut(lut[channel * 256 ..][0..256], table)) {
            for (table, 0..) |*value, index| value.* = @intCast(index);
        }
    }
    return tables;
}

fn applyInverseLut(tables: []const u16, data: []u8) void {
    const samples = data.len / 2;
    for (0..samples) |index| {
        const bytes = data[index * 2 ..][0..2];
        const value = std.mem.readInt(u16, bytes, .native);
        std.mem.writeInt(u16, bytes, tables[(index % 3) * 65536 + value], .native);
    }
}

/// Fills `out[y]` with the linearized value for LUT output `y`. Returns
/// false for a LUT that decreases anywhere or is flat, which is left as is.
fn buildInverseLut(lut: *const [256]u8, out: *[65536]u16) bool {
    for (lut[1..], lut[0..255]) |next, previous| {
        if (next < previous) return false;
    }
    // Knot k sits at sensor value 256 k and output 257 lut[k]. The rising
    // part runs from the last knot of the flat bottom to the first knot of
    // the flat top.
    var black: usize = 0;
    while (black < 255 and lut[black + 1] == lut[black]) black += 1;
    var white: usize = 255;
    while (white > 0 and lut[white - 1] == lut[white]) white -= 1;
    if (white <= black) return false;

    const scale = 65535.0 / @as(f64, @floatFromInt(white * 256));
    const black_value: u16 = @intFromFloat(@round(@as(f64, @floatFromInt(black * 256)) * scale));
    const black_out = @as(usize, lut[black]) * 257;
    const white_out = @as(usize, lut[white]) * 257;
    @memset(out[0 .. black_out + 1], black_value);
    @memset(out[white_out..], 65535);
    var knot = black;
    while (knot < white) : (knot += 1) {
        const out0 = @as(usize, lut[knot]) * 257;
        const out1 = @as(usize, lut[knot + 1]) * 257;
        if (out1 == out0) continue;
        var y = out0;
        while (y <= out1) : (y += 1) {
            const sensor = @as(f64, @floatFromInt(knot * 256)) +
                @as(f64, @floatFromInt(y - out0)) * 256.0 / @as(f64, @floatFromInt(out1 - out0));
            out[y] = @intFromFloat(@min(65535.0, @round(sensor * scale)));
        }
    }
    return true;
}

fn isPrivateTag(tag: u32) bool {
    return tag >= 32768;
}

fn isKnownPrivateTag(tag: u32) bool {
    return tag == scanner_custom_lut_tag or tag == scanner_lut_tag or tag == export_metadata_tag;
}

fn asciiFieldInfo(tag: u32, name: [:0]const u8) c.TIFFFieldInfo {
    return .{
        .field_tag = tag,
        .field_readcount = c.TIFF_VARIABLE,
        .field_writecount = c.TIFF_VARIABLE,
        .field_type = c.TIFF_ASCII,
        .field_bit = c.FIELD_CUSTOM,
        .field_oktochange = 1,
        .field_passcount = 0,
        .field_name = @constCast(name.ptr),
    };
}

fn byteArrayFieldInfo(tag: u32, name: [:0]const u8) c.TIFFFieldInfo {
    return .{
        .field_tag = tag,
        .field_readcount = c.TIFF_VARIABLE2,
        .field_writecount = c.TIFF_VARIABLE2,
        .field_type = c.TIFF_BYTE,
        .field_bit = c.FIELD_CUSTOM,
        .field_oktochange = 1,
        .field_passcount = 1,
        .field_name = @constCast(name.ptr),
    };
}

/// libtiff's TIFFOpen. Test builds silence its error printer: the tests
/// open missing files on purpose, and the errors come back as Zig errors.
fn openTiff(path: [*:0]const u8, mode: [*:0]const u8) ?*c.TIFF {
    if (builtin.is_test) _ = c.TIFFSetErrorHandler(null);
    return c.TIFFOpen(path, mode);
}

fn ensureCustomTagsRegistered() void {
    if (custom_tags_installed) return;
    previous_tag_extender = c.TIFFSetTagExtender(customTagExtender);
    custom_tags_installed = true;
}

fn customTagExtender(tiff: ?*c.TIFF) callconv(.c) void {
    const handle = tiff orelse return;
    _ = c.TIFFMergeFieldInfo(handle, &custom_field_infos, custom_field_infos.len);
    if (previous_tag_extender) |callback| callback(handle);
}

fn setAsciiField(tiff: *c.TIFF, tag: u32, value: [*:0]const u8) !void {
    if (c.TIFFSetField(tiff, tag, value) == 0) return error.TiffMetadataFailed;
}

fn setFloatField(tiff: *c.TIFF, tag: u32, value: f32) !void {
    if (c.TIFFSetField(tiff, tag, value) == 0) return error.TiffMetadataFailed;
}

fn setShortField(tiff: *c.TIFF, tag: u32, value: u16) !void {
    if (c.TIFFSetField(tiff, tag, value) == 0) return error.TiffMetadataFailed;
}

fn currentTiffDateTime(buffer: *[20]u8) ?[]const u8 {
    var now = c.time(null);
    var tm_storage: c.struct_tm = undefined;
    if (c.localtime_r(&now, &tm_storage) == null) return null;
    const written = c.strftime(buffer.ptr, buffer.len, "%Y:%m:%d %H:%M:%S", &tm_storage);
    if (written != 19) return null;
    return buffer[0..19];
}

fn readCurrentPage(allocator: std.mem.Allocator, tiff: *c.TIFF) !Image {
    const info = try readCurrentPageInfo(tiff);
    return readCurrentPageWithInfo(allocator, tiff, info);
}

fn readCurrentPageWithInfo(allocator: std.mem.Allocator, tiff: *c.TIFF, info: PageInfo) !Image {
    const scanline_size_raw = c.TIFFScanlineSize(tiff);
    if (scanline_size_raw <= 0) return error.UnsupportedTiff;
    const scanline_size: usize = @intCast(scanline_size_raw);
    const stored_samples = info.samples_per_pixel + info.extra_samples;
    const expected_scanline = try expectedScanlineSize(info.width, stored_samples, info.bits_per_sample);
    if (scanline_size != expected_scanline) return error.UnsupportedTiff;

    // The colour samples alone: alpha (an extra sample) is dropped row by row.
    const row_size = try expectedScanlineSize(info.width, info.samples_per_pixel, info.bits_per_sample);
    const data_len = try std.math.mul(usize, row_size, info.height);
    const data = try allocator.alloc(u8, data_len);
    errdefer allocator.free(data);
    const scratch = if (info.extra_samples == 0) null else try allocator.alloc(u8, scanline_size);
    defer if (scratch) |buffer| allocator.free(buffer);
    const sample_bytes: usize = info.bits_per_sample / 8;
    const color_bytes = info.samples_per_pixel * sample_bytes;
    const stored_bytes = @as(usize, stored_samples) * sample_bytes;

    var row: u32 = 0;
    while (row < info.height) : (row += 1) {
        const out = data[@as(usize, row) * row_size ..][0..row_size];
        const target = scratch orelse out;
        if (c.TIFFReadScanline(tiff, target.ptr, row, 0) < 0) {
            return error.TiffReadFailed;
        }
        if (scratch) |stored| {
            for (0..info.width) |x| @memcpy(out[x * color_bytes ..][0..color_bytes], stored[x * stored_bytes ..][0..color_bytes]);
        }
    }

    return .{
        .width = info.width,
        .height = info.height,
        .samples_per_pixel = info.samples_per_pixel,
        .bits_per_sample = info.bits_per_sample,
        .data = data,
    };
}

fn readCurrentPageInfo(tiff: *c.TIFF) !PageInfo {
    var width: u32 = 0;
    var height: u32 = 0;
    var samples_per_pixel: u16 = 1;
    var bits_per_sample: u16 = 1;
    var planar_config: u16 = c.PLANARCONFIG_CONTIG;
    var photometric: u16 = c.PHOTOMETRIC_RGB;
    var extra_count: u16 = 0;
    var extra_types: ?*u16 = null;

    if (c.TIFFGetField(tiff, c.TIFFTAG_IMAGEWIDTH, &width) == 0) return error.UnsupportedTiff;
    if (c.TIFFGetField(tiff, c.TIFFTAG_IMAGELENGTH, &height) == 0) return error.UnsupportedTiff;
    _ = c.TIFFGetField(tiff, c.TIFFTAG_SAMPLESPERPIXEL, &samples_per_pixel);
    _ = c.TIFFGetField(tiff, c.TIFFTAG_BITSPERSAMPLE, &bits_per_sample);
    _ = c.TIFFGetField(tiff, c.TIFFTAG_PLANARCONFIG, &planar_config);
    if (planar_config != c.PLANARCONFIG_CONTIG) return error.UnsupportedTiff;
    if (bits_per_sample != 8 and bits_per_sample != 16) return error.UnsupportedTiff;
    _ = c.TIFFGetField(tiff, c.TIFFTAG_PHOTOMETRIC, &photometric);
    _ = c.TIFFGetField(tiff, c.TIFFTAG_EXTRASAMPLES, &extra_count, &extra_types);
    // Grey or RGB, with any extra samples (alpha, as panorama stitchers
    // write) after them; CMYK and the like stay unsupported.
    if (extra_count >= samples_per_pixel) return error.UnsupportedTiff;
    const color = samples_per_pixel - extra_count;
    if (color != 1 and color != 3) return error.UnsupportedTiff;
    if (extra_count != 0 and photometric != c.PHOTOMETRIC_RGB and photometric != c.PHOTOMETRIC_MINISBLACK) return error.UnsupportedTiff;

    return .{
        .width = width,
        .height = height,
        .samples_per_pixel = color,
        .bits_per_sample = bits_per_sample,
        .extra_samples = extra_count,
    };
}

fn expectedScanlineSize(width: u32, samples_per_pixel: u16, bits_per_sample: u16) !usize {
    const bytes_per_sample = bits_per_sample / 8;
    return std.math.mul(usize, width, try std.math.mul(usize, samples_per_pixel, bytes_per_sample));
}


fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn joinPath(allocator: std.mem.Allocator, directory: []const u8, name: []const u8) ![]u8 {
    if (directory.len == 0 or std.mem.eql(u8, directory, ".")) {
        return allocator.dupe(u8, name);
    }
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, name });
}

fn lessThanBasenameIgnoreCase(_: void, a: []const u8, b: []const u8) bool {
    return asciiLessThanIgnoreCase(std.fs.path.basename(a), std.fs.path.basename(b));
}

fn asciiLessThanIgnoreCase(a: []const u8, b: []const u8) bool {
    const len = @min(a.len, b.len);
    for (a[0..len], b[0..len]) |a_ch, b_ch| {
        const lower_a = std.ascii.toLower(a_ch);
        const lower_b = std.ascii.toLower(b_ch);
        if (lower_a < lower_b) return true;
        if (lower_a > lower_b) return false;
    }
    return a.len < b.len;
}

test "reads page zero DPI from normal TIFF XResolution" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/normal-dpi.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writeMinimalTiff(allocator, path, .{ .numerator = 300, .denominator = 1 });

    try std.testing.expectEqual(@as(?u32, 300), try readDpi(allocator, path));
}

test "returns null when TIFF XResolution is missing" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/missing-dpi.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writeMinimalTiff(allocator, path, null);

    try std.testing.expectEqual(@as(?u32, null), try readDpi(allocator, path));
}

test "returns null when TIFF XResolution denominator is zero" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/zero-denominator-dpi.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writeMinimalTiff(allocator, path, .{ .numerator = 300, .denominator = 0 });

    try std.testing.expectEqual(@as(?u32, null), try readDpi(allocator, path));
}

test "loads RGB page zero and IR page two while skipping thumbnail page one" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/rgb-ir-pages.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writePageFixture(allocator, path, &.{
        .{ .width = 2, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 8, .data = &.{ 1, 2, 3, 4, 5, 6 } },
        .{ .width = 1, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 8, .data = &.{ 99, 98, 97 } },
        .{ .width = 1, .height = 2, .samples_per_pixel = 1, .bits_per_sample = 8, .data = &.{ 7, 8 } },
    });

    const pages = try loadRgbIrPages(allocator, path);
    defer pages.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 2), pages.rgb.width);
    try std.testing.expectEqual(@as(u32, 1), pages.rgb.height);
    try std.testing.expectEqual(@as(u16, 3), pages.rgb.samples_per_pixel);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, pages.rgb.data);
    try std.testing.expect(pages.ir != null);
    try std.testing.expectEqual(@as(u32, 1), pages.ir.?.width);
    try std.testing.expectEqual(@as(u32, 2), pages.ir.?.height);
    try std.testing.expectEqual(@as(u16, 1), pages.ir.?.samples_per_pixel);
    try std.testing.expectEqualSlices(u8, &.{ 7, 8 }, pages.ir.?.data);
}

test "loads committed Python tifffile RGB thumbnail IR fixture" {
    const allocator = std.testing.allocator;
    const path = "test/fixtures/tiff/rgb-thumb-ir.tiff";

    try std.testing.expectEqual(@as(?u32, 800), try readDpi(allocator, path));

    const pages = try loadRgbIrPages(allocator, path);
    defer pages.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 2), pages.rgb.width);
    try std.testing.expectEqual(@as(u32, 2), pages.rgb.height);
    try std.testing.expectEqual(@as(u16, 3), pages.rgb.samples_per_pixel);
    try std.testing.expectEqual(@as(u16, 16), pages.rgb.bits_per_sample);
    try std.testing.expectEqualSlices(u8, &.{
        232, 3, 233, 3, 234, 3,
        242, 3, 243, 3, 244, 3,
        252, 3, 253, 3, 254, 3,
        6,   4, 7,   4, 8,   4,
    }, pages.rgb.data);

    try std.testing.expect(pages.ir != null);
    try std.testing.expectEqual(@as(u32, 3), pages.ir.?.width);
    try std.testing.expectEqual(@as(u32, 2), pages.ir.?.height);
    try std.testing.expectEqual(@as(u16, 1), pages.ir.?.samples_per_pixel);
    try std.testing.expectEqual(@as(u16, 8), pages.ir.?.bits_per_sample);
    try std.testing.expectEqualSlices(u8, &.{ 31, 32, 33, 34, 35, 36 }, pages.ir.?.data);

    const rgb_with_metadata = try loadRgbPageWithMetadata(allocator, path);
    defer rgb_with_metadata.deinit(allocator);
    try std.testing.expectEqual(@as(?u32, 800), rgb_with_metadata.dpi);
    try std.testing.expectEqual(@as(u32, 2), rgb_with_metadata.rgb.width);
    try std.testing.expectEqual(@as(u16, 3), rgb_with_metadata.rgb.samples_per_pixel);
    try std.testing.expectEqualSlices(u8, pages.rgb.data, rgb_with_metadata.rgb.data);
    try std.testing.expect(rgb_with_metadata.ir != null);
    try std.testing.expectEqual(@as(u32, 3), rgb_with_metadata.ir.?.width);
    try std.testing.expectEqual(@as(u16, 1), rgb_with_metadata.ir.?.samples_per_pixel);
}

test "loads single-page TIFF without IR page" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/single-page.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writePageFixture(allocator, path, &.{
        .{ .width = 2, .height = 1, .samples_per_pixel = 1, .bits_per_sample = 16, .data = &.{ 1, 0, 2, 0 } },
    });

    const pages = try loadRgbIrPages(allocator, path);
    defer pages.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 2), pages.rgb.width);
    try std.testing.expectEqual(@as(u16, 16), pages.rgb.bits_per_sample);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 2, 0 }, pages.rgb.data);
    try std.testing.expect(pages.ir == null);
}

test "writes scanner TIFF metadata including DPI and custom LUT marker" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/scanner-metadata.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writePageFixture(allocator, path, &.{
        .{ .width = 1, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 16, .data = &.{ 1, 0, 2, 0, 3, 0 } },
    });

    try writeScannerMetadata(allocator, path, .{
        .model = "Epson Perfection V600 Photo",
        .software = "CerealGrain (SANE)",
        .dpi = 2400,
        .datetime = "2026:05:15 12:34:56",
        .custom_luts_applied = true,
    });

    const make = (try readAsciiTag(allocator, path, c.TIFFTAG_MAKE, "Make")).?;
    defer allocator.free(make);
    try std.testing.expectEqualStrings("EPSON", make);
    const model = (try readAsciiTag(allocator, path, c.TIFFTAG_MODEL, "Model")).?;
    defer allocator.free(model);
    try std.testing.expectEqualStrings("Epson Perfection V600 Photo", model);
    const software_tag = (try readAsciiTag(allocator, path, c.TIFFTAG_SOFTWARE, "Software")).?;
    defer allocator.free(software_tag);
    try std.testing.expectEqualStrings("CerealGrain (SANE)", software_tag);
    const datetime = (try readAsciiTag(allocator, path, c.TIFFTAG_DATETIME, "DateTime")).?;
    defer allocator.free(datetime);
    try std.testing.expectEqualStrings("2026:05:15 12:34:56", datetime);
    const marker = (try readAsciiTag(allocator, path, scanner_custom_lut_tag, scanner_custom_lut_name)).?;
    defer allocator.free(marker);
    try std.testing.expectEqualStrings(scanner_custom_lut_marker, marker);
    try std.testing.expectEqual(@as(?u32, 2400), try readDpi(allocator, path));
}

test "writes scanner metadata on the IR page of a combined RGB+IR file" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/rgb-ir-metadata.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    try writePageFixture(allocator, path, &.{
        .{ .width = 1, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 16, .data = &.{ 1, 0, 2, 0, 3, 0 } },
        .{ .width = 1, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 8, .data = &.{ 1, 2, 3 } },
        .{ .width = 1, .height = 1, .samples_per_pixel = 1, .bits_per_sample = 8, .data = &.{7} },
    });

    try writeScannerMetadata(allocator, path, .{ .model = "Epson Perfection V600 Photo", .dpi = 6400, .datetime = "2026:09:28 10:00:00" });
    try writeScannerPageMetadata(allocator, path, 2, .{ .model = "Epson Perfection V600 Photo", .dpi = 3200, .datetime = "2026:09:28 10:00:00" });
    try std.testing.expectError(error.MissingTiffPage, writeScannerPageMetadata(allocator, path, 3, .{}));

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const handle = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(handle);
    try std.testing.expect(c.TIFFSetDirectory(handle, 2) != 0);
    var model: [*c]const u8 = null;
    try std.testing.expect(c.TIFFGetField(handle, c.TIFFTAG_MODEL, &model) != 0);
    try std.testing.expectEqualStrings("Epson Perfection V600 Photo", std.mem.span(model));
    var datetime: [*c]const u8 = null;
    try std.testing.expect(c.TIFFGetField(handle, c.TIFFTAG_DATETIME, &datetime) != 0);
    try std.testing.expectEqualStrings("2026:09:28 10:00:00", std.mem.span(datetime));
    try std.testing.expectEqual(@as(?u32, 3200), readCurrentDpi(handle));
    try std.testing.expectEqual(@as(?u32, 6400), try readDpi(allocator, path));
}

test "writes RGB, thumbnail, and IR scan pages with per-page metadata" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/scan-pages.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);

    // Tall enough that the 4 MiB strip size splits the RGB page.
    const width: u32 = 512;
    const height: u32 = 1400;
    const rgb = try allocator.alloc(u8, @as(usize, width) * height * 6);
    defer allocator.free(rgb);
    for (rgb, 0..) |*byte, i| byte.* = @truncate(i *% 7);
    const ir = try allocator.alloc(u8, @as(usize, width) * height);
    defer allocator.free(ir);
    for (ir, 0..) |*byte, i| byte.* = @truncate(i *% 3);

    try writeScanPages(allocator, path, &.{
        .{
            .image = .{ .width = width, .height = height, .samples_per_pixel = 3, .bits_per_sample = 16, .data = rgb },
            .metadata = .{ .model = "Perfection V600", .dpi = 1600, .datetime = "2026:09:28 10:00:00", .custom_luts_applied = true },
        },
        .{ .image = .{ .width = 1, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 8, .data = &.{ 1, 2, 3 } } },
        .{
            .image = .{ .width = width, .height = height, .samples_per_pixel = 1, .bits_per_sample = 8, .data = ir },
            .metadata = .{ .model = "Perfection V600", .dpi = 800, .datetime = "2026:09:28 10:00:00" },
        },
    });

    var pages = try loadRgbIrPages(allocator, path);
    defer pages.deinit(allocator);
    try std.testing.expectEqualSlices(u8, rgb, pages.rgb.data);
    try std.testing.expectEqualSlices(u8, ir, pages.ir.?.data);
    try std.testing.expectEqual(@as(?u32, 1600), try readDpi(allocator, path));
    const marker = (try readAsciiTag(allocator, path, scanner_custom_lut_tag, scanner_custom_lut_name)).?;
    defer allocator.free(marker);
    try std.testing.expectEqualStrings(scanner_custom_lut_marker, marker);

    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);
    const handle = openTiff(path_z.ptr, "r") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(handle);
    try std.testing.expect(c.TIFFNumberOfStrips(handle) > 1);
    try std.testing.expect(c.TIFFSetDirectory(handle, 2) != 0);
    try std.testing.expectEqual(@as(?u32, 800), readCurrentDpi(handle));
}

const LutFixture = struct {
    lut: []const u8,
    samples_per_channel: usize,
    samples: []const u16,
    expected: []const u16,
};

fn loadLutFixture(allocator: std.mem.Allocator) !std.json.Parsed(LutFixture) {
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "test/fixtures/tiff/scanner-lut-linearize.json", allocator, .limited(64 * 1024));
    defer allocator.free(text);
    return std.json.parseFromSlice(LutFixture, allocator, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// Interleaves the fixture's per-channel samples into native-endian RGB16.
fn lutFixturePixels(allocator: std.mem.Allocator, fixture: LutFixture, values: []const u16) ![]u8 {
    const n = fixture.samples_per_channel;
    const data = try allocator.alloc(u8, n * 6);
    for (0..n) |pixel| {
        for (0..3) |channel| {
            std.mem.writeInt(u16, data[(pixel * 3 + channel) * 2 ..][0..2], values[channel * n + pixel], .native);
        }
    }
    return data;
}

fn expectLutFixturePixels(fixture: LutFixture, data: []const u8) !void {
    const n = fixture.samples_per_channel;
    for (0..n) |pixel| {
        for (0..3) |channel| {
            const actual = std.mem.readInt(u16, data[(pixel * 3 + channel) * 2 ..][0..2], .native);
            const expected = fixture.expected[channel * n + pixel];
            try std.testing.expect(@abs(@as(i32, actual) - @as(i32, expected)) <= 1);
        }
    }
}

test "linearizes scanner LUT output like the shared fixture" {
    const allocator = std.testing.allocator;
    var parsed = try loadLutFixture(allocator);
    defer parsed.deinit();
    const fixture = parsed.value;
    const data = try lutFixturePixels(allocator, fixture, fixture.samples);
    defer allocator.free(data);
    try linearizeRgb16(allocator, data, fixture.lut[0..scanner_lut_len]);
    try expectLutFixturePixels(fixture, data);
}

test "leaves identity LUT data unchanged" {
    const allocator = std.testing.allocator;
    var lut: [scanner_lut_len]u8 = undefined;
    for (&lut, 0..) |*value, index| value.* = @intCast(index % 256);
    var data: [12]u8 = undefined;
    for ([_]u16{ 0, 1, 257, 4000, 65280, 65535 }, 0..) |value, index| std.mem.writeInt(u16, data[index * 2 ..][0..2], value, .native);
    const original = data;
    try linearizeRgb16(allocator, &data, &lut);
    try std.testing.expectEqualSlices(u8, &original, &data);
}

test "loads the tifffile LUT fixture linearized" {
    const allocator = std.testing.allocator;
    var parsed = try loadLutFixture(allocator);
    defer parsed.deinit();
    const rgb = try loadRgbPage(allocator, "test/fixtures/tiff/scanner-lut.tiff");
    defer rgb.deinit(allocator);
    try expectLutFixturePixels(parsed.value, rgb.data);
}

test "scan pages carrying a gamma LUT load linearized" {
    const allocator = std.testing.allocator;
    var parsed = try loadLutFixture(allocator);
    defer parsed.deinit();
    const fixture = parsed.value;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/lut-scan.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);

    const data = try lutFixturePixels(allocator, fixture, fixture.samples);
    defer allocator.free(data);
    const width: u32 = @intCast(fixture.samples_per_channel);
    try writeScanPages(allocator, path, &.{.{
        .image = .{ .width = width, .height = 1, .samples_per_pixel = 3, .bits_per_sample = 16, .data = data },
        .metadata = .{ .dpi = 800, .custom_luts_applied = true, .gamma_lut = fixture.lut[0..scanner_lut_len] },
    }});

    const rgb = try loadRgbPage(allocator, path);
    defer rgb.deinit(allocator);
    try expectLutFixturePixels(fixture, rgb.data);
    var pages = try loadRgbIrPages(allocator, path);
    defer pages.deinit(allocator);
    try expectLutFixturePixels(fixture, pages.rgb.data);
    var with_metadata = try loadRgbPageWithMetadata(allocator, path);
    defer with_metadata.deinit(allocator);
    try expectLutFixturePixels(fixture, with_metadata.rgb.data);
}

test "row reads match the same rows of the full page, LUT inverted" {
    const allocator = std.testing.allocator;
    var parsed = try loadLutFixture(allocator);
    defer parsed.deinit();
    const fixture = parsed.value;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/lut-rows.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);

    const row = try lutFixturePixels(allocator, fixture, fixture.samples);
    defer allocator.free(row);
    const height: u32 = 6;
    const data = try allocator.alloc(u8, row.len * height);
    defer allocator.free(data);
    for (0..height) |index| {
        // Each row its own values: rotate the fixture row by a sample.
        const shift = (index * 2) % row.len;
        @memcpy(data[index * row.len ..][0 .. row.len - shift], row[shift..]);
        @memcpy(data[index * row.len + row.len - shift ..][0..shift], row[0..shift]);
    }
    const width: u32 = @intCast(fixture.samples_per_channel);
    try writeScanPages(allocator, path, &.{.{
        .image = .{ .width = width, .height = height, .samples_per_pixel = 3, .bits_per_sample = 16, .data = data },
        .metadata = .{ .dpi = 800, .custom_luts_applied = true, .gamma_lut = fixture.lut[0..scanner_lut_len] },
    }});

    const full = try loadRgbPage(allocator, path);
    defer full.deinit(allocator);
    const rows = try loadRgbPageRows(allocator, path, 2, 3);
    defer rows.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 3), rows.height);
    try std.testing.expectEqualSlices(u8, full.data[2 * row.len .. 5 * row.len], rows.data);

    const tail = try loadRgbPageRows(allocator, path, 4, 10);
    defer tail.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), tail.height);
    try std.testing.expectError(error.RowsOutsidePage, loadRgbPageRows(allocator, path, height, 1));
}

test "writes export TIFF with private JSON metadata tag" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/export-metadata.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    const json =
        \\{"frame":2,"variant":"ir_cleaned_inverted","stock":"kodak_gold"}
    ;
    try writeImage(allocator, path, .{
        .width = 2,
        .height = 1,
        .samples_per_pixel = 3,
        .bits_per_sample = 8,
        .data = &.{ 1, 2, 3, 4, 5, 6 },
    }, .{ .metadata_json = json });

    const pages = try loadRgbIrPages(allocator, path);
    defer pages.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), pages.rgb.width);
    try std.testing.expectEqual(@as(u16, 8), pages.rgb.bits_per_sample);
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6 }, pages.rgb.data);

    const written_json = (try readExportMetadataJson(allocator, path)).?;
    defer allocator.free(written_json);
    try std.testing.expectEqualStrings(json, written_json);
}

test "deflate TIFFs round-trip 16-bit RGB across strips with metadata, DPI, and date" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/deflate.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    // 6 MiB of pixels spans two 4 MiB strips.
    const width = 1024;
    const height = 1024;
    const samples = try allocator.alloc(u16, width * height * 3);
    defer allocator.free(samples);
    var prng = std.Random.DefaultPrng.init(600);
    for (samples, 0..) |*sample, index| {
        const pixel = index / 3;
        sample.* = @intCast((pixel % width) * 40 + (pixel / width) * 20 + prng.random().uintLessThan(u16, 64));
    }
    const json =
        \\{"frame":1,"variant":"inverted"}
    ;
    try writeImage(allocator, path, .{
        .width = width,
        .height = height,
        .samples_per_pixel = 3,
        .bits_per_sample = 16,
        .data = std.mem.sliceAsBytes(samples),
    }, .{ .metadata_json = json, .compression = .deflate, .dpi = 6400, .datetime = "2026:09:29 11:18:56" });

    try std.testing.expectEqual(Compression.deflate, (try readCompression(allocator, path)).?);
    try std.testing.expectEqual(@as(?u32, 6400), try readDpi(allocator, path));
    const datetime = (try readDateTime(allocator, path)).?;
    defer allocator.free(datetime);
    try std.testing.expectEqualStrings("2026:09:29 11:18:56", datetime);
    const image = try loadRgbPage(allocator, path);
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(samples), image.data);
    const written_json = (try readExportMetadataJson(allocator, path)).?;
    defer allocator.free(written_json);
    try std.testing.expectEqualStrings(json, written_json);

    const stat = try std.Io.Dir.cwd().statFile(std.testing.io, path, .{});
    try std.testing.expect(stat.size < samples.len * 2);
}

test "deflate TIFFs round-trip 8-bit RGB with an odd width across strips" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}/deflate8.tiff", .{tmp.sub_path[0..]});
    defer allocator.free(path);
    const width = 1999;
    const height = 1500;
    const samples = try allocator.alloc(u8, width * height * 3);
    defer allocator.free(samples);
    var prng = std.Random.DefaultPrng.init(800);
    for (samples, 0..) |*sample, index| {
        sample.* = @truncate((index / 3) % width + prng.random().uintLessThan(u8, 16));
    }
    try writeImage(allocator, path, .{
        .width = width,
        .height = height,
        .samples_per_pixel = 3,
        .bits_per_sample = 8,
        .data = samples,
    }, .{ .compression = .deflate });
    const image = try loadRgbPage(allocator, path);
    defer image.deinit(allocator);
    try std.testing.expectEqualSlices(u8, samples, image.data);
}

test "reads Python write_tiff exported frame metadata fixture" {
    const allocator = std.testing.allocator;
    const path = "test/fixtures/tiff/export-metadata.tiff";
    const expected_json =
        \\{"source": "scan_0001_rgbir_3200dpi.tiff", "rebate_rect": null, "crop": {"cx": 12.5, "cy": 16.25, "w": 20.0, "h": 8.0, "angle": -1.5}, "variant": "ir_cleaned_inverted", "stock": "kodak_gold", "contrast": 1.15, "dmin": [0.1, 0.2, 0.3]}
    ;

    const metadata = (try readExportMetadataJson(allocator, path)).?;
    defer allocator.free(metadata);
    try std.testing.expectEqualStrings(expected_json, metadata);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, metadata, .{});
    defer parsed.deinit();
    const object = parsed.value.object;
    try std.testing.expectEqualStrings("scan_0001_rgbir_3200dpi.tiff", object.get("source").?.string);
    try std.testing.expectEqualStrings("ir_cleaned_inverted", object.get("variant").?.string);
    try std.testing.expectEqualStrings("kodak_gold", object.get("stock").?.string);
    try std.testing.expectEqual(@as(usize, 3), object.get("dmin").?.array.items.len);

    const image = try loadRgbPage(allocator, path);
    defer image.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), image.width);
    try std.testing.expectEqual(@as(u32, 2), image.height);
    try std.testing.expectEqual(@as(u16, 3), image.samples_per_pixel);
    try std.testing.expectEqual(@as(u16, 8), image.bits_per_sample);
    try std.testing.expectEqualSlices(u8, &.{
        10,  20,  30,
        40,  50,  60,
        70,  80,  90,
        100, 110, 120,
    }, image.data);
}

test "finds TIFF images sorted by case-insensitive file name" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b.TIFF", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "A.tif", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan.png", .data = "" });
    try tmp.dir.symLink(std.testing.io, "A.tif", "c.tif", .{});
    try tmp.dir.symLink(std.testing.io, "missing.tif", "d.tif", .{});
    try tmp.dir.createDirPath(std.testing.io, "folder");
    try tmp.dir.symLink(std.testing.io, "folder", "e.tif", .{ .is_directory = true });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.tiff.partial.tiff", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "f.tiff.rgb.tmp.tiff", .data = "" });

    const dir_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir_path);
    const images = try findImages(allocator, std.testing.io, dir_path);
    defer images.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 3), images.paths.len);
    try std.testing.expect(std.mem.endsWith(u8, images.paths[0], "/A.tif"));
    try std.testing.expect(std.mem.endsWith(u8, images.paths[1], "/b.TIFF"));
    try std.testing.expect(std.mem.endsWith(u8, images.paths[2], "/c.tif"));

    const missing = try findImages(allocator, std.testing.io, ".zig-cache/tmp/does-not-exist-v600");
    defer missing.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), missing.paths.len);
}

test "generates Python-style unique paths with three-digit suffixes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir_path);
    const base_path = try std.fmt.allocPrint(allocator, "{s}/scan.tiff", .{dir_path});
    defer allocator.free(base_path);
    const first_available = try generateUniquePath(allocator, std.testing.io, base_path);
    defer allocator.free(first_available);
    try std.testing.expectEqualStrings(base_path, first_available);

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan.tiff", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan_002.tiff", .data = "" });
    const next = try generateUniquePath(allocator, std.testing.io, base_path);
    defer allocator.free(next);
    try std.testing.expect(std.mem.endsWith(u8, next, "/scan_003.tiff"));
}

test "continues scan numbering after the highest existing numbered TIFF" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try std.fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path[0..]});
    defer allocator.free(dir_path);
    try std.testing.expectEqual(@as(usize, 1), try nextScanNumber(std.testing.io, dir_path, "scan_"));

    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan_0003_rgb_800dpi.tiff", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan_0012_rgbir_3200dpi.tiff", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan_0040_rgb_800dpi.tiff.json", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "scan_preview.tiff", .data = "" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "companion_scan_0099.tiff", .data = "" });
    try std.testing.expectEqual(@as(usize, 13), try nextScanNumber(std.testing.io, dir_path, "scan_"));
    try std.testing.expectEqual(@as(usize, 100), try nextScanNumber(std.testing.io, dir_path, "companion_scan_"));
    try std.testing.expectEqual(@as(usize, 1), try nextScanNumber(std.testing.io, ".zig-cache/tmp/does-not-exist-v600", "scan_"));
}

const Rational = struct {
    numerator: u32,
    denominator: u32,
};

const IfdEntry = struct {
    tag: u16,
    field_type: u16,
    count: u32,
    value_or_offset: u32,
};

const PageSpec = struct {
    width: u32,
    height: u32,
    samples_per_pixel: u16,
    bits_per_sample: u16,
    data: []const u8,
};

fn writeMinimalTiff(allocator: std.mem.Allocator, path: []const u8, dpi: ?Rational) !void {
    const data = try minimalTiffBytes(allocator, dpi);
    defer allocator.free(data);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = data });
}

fn writePageFixture(allocator: std.mem.Allocator, path: []const u8, pages: []const PageSpec) !void {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const tiff = openTiff(path_z.ptr, "w") orelse return error.TiffOpenFailed;
    defer c.TIFFClose(tiff);

    for (pages) |page| {
        try writeImageDirectory(allocator, tiff, .{
            .width = page.width,
            .height = page.height,
            .samples_per_pixel = page.samples_per_pixel,
            .bits_per_sample = page.bits_per_sample,
            .data = page.data,
        }, .{});
    }
}

fn minimalTiffBytes(allocator: std.mem.Allocator, dpi: ?Rational) ![]u8 {
    const has_dpi = dpi != null;
    const entry_count: u16 = if (has_dpi) 12 else 9;
    const ifd_offset: u32 = 8;
    const ifd_end: u32 = ifd_offset + 2 + @as(u32, entry_count) * 12 + 4;
    const x_resolution_offset: u32 = ifd_end;
    const y_resolution_offset: u32 = ifd_end + 8;
    const pixel_offset: u32 = if (has_dpi) ifd_end + 16 else ifd_end;

    var out = std.array_list.Managed(u8).init(allocator);
    errdefer out.deinit();

    try out.appendSlice("II");
    try appendU16(&out, 42);
    try appendU32(&out, ifd_offset);
    try appendU16(&out, entry_count);

    try appendEntry(&out, .{ .tag = 256, .field_type = 4, .count = 1, .value_or_offset = 1 });
    try appendEntry(&out, .{ .tag = 257, .field_type = 4, .count = 1, .value_or_offset = 1 });
    try appendEntry(&out, .{ .tag = 258, .field_type = 3, .count = 1, .value_or_offset = 8 });
    try appendEntry(&out, .{ .tag = 259, .field_type = 3, .count = 1, .value_or_offset = 1 });
    try appendEntry(&out, .{ .tag = 262, .field_type = 3, .count = 1, .value_or_offset = 1 });
    try appendEntry(&out, .{ .tag = 273, .field_type = 4, .count = 1, .value_or_offset = pixel_offset });
    try appendEntry(&out, .{ .tag = 277, .field_type = 3, .count = 1, .value_or_offset = 1 });
    try appendEntry(&out, .{ .tag = 278, .field_type = 4, .count = 1, .value_or_offset = 1 });
    try appendEntry(&out, .{ .tag = 279, .field_type = 4, .count = 1, .value_or_offset = 1 });

    if (dpi) |_| {
        try appendEntry(&out, .{ .tag = 282, .field_type = 5, .count = 1, .value_or_offset = x_resolution_offset });
        try appendEntry(&out, .{ .tag = 283, .field_type = 5, .count = 1, .value_or_offset = y_resolution_offset });
        try appendEntry(&out, .{ .tag = 296, .field_type = 3, .count = 1, .value_or_offset = 2 });
    }

    try appendU32(&out, 0);
    if (dpi) |value| {
        try appendRational(&out, value);
        try appendRational(&out, value);
    }
    try out.append(0);
    return out.toOwnedSlice();
}

fn appendEntry(out: *std.array_list.Managed(u8), entry: IfdEntry) !void {
    try appendU16(out, entry.tag);
    try appendU16(out, entry.field_type);
    try appendU32(out, entry.count);
    try appendU32(out, entry.value_or_offset);
}

fn appendRational(out: *std.array_list.Managed(u8), value: Rational) !void {
    try appendU32(out, value.numerator);
    try appendU32(out, value.denominator);
}

fn appendU16(out: *std.array_list.Managed(u8), value: u16) !void {
    var bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &bytes, value, .little);
    try out.appendSlice(&bytes);
}

fn appendU32(out: *std.array_list.Managed(u8), value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try out.appendSlice(&bytes);
}

test "an RGB page with alpha reads as RGB, the alpha dropped" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrintSentinel(allocator, ".zig-cache/tmp/{s}/rgba.tif", .{tmp.sub_path[0..]}, 0);
    defer allocator.free(path);
    // 3 x 2, 16-bit RGBA with unassociated alpha, as Hugin writes panoramas.
    const width = 3;
    const height = 2;
    var pixels: [width * height * 4]u16 = undefined;
    for (&pixels, 0..) |*value, i| value.* = if (i % 4 == 3) 0xffff else @intCast(i * 1000);
    {
        const tiff = c.TIFFOpen(path.ptr, "w") orelse return error.TiffOpenFailed;
        defer c.TIFFClose(tiff);
        _ = c.TIFFSetField(tiff, c.TIFFTAG_IMAGEWIDTH, @as(u32, width));
        _ = c.TIFFSetField(tiff, c.TIFFTAG_IMAGELENGTH, @as(u32, height));
        _ = c.TIFFSetField(tiff, c.TIFFTAG_SAMPLESPERPIXEL, @as(c_int, 4));
        _ = c.TIFFSetField(tiff, c.TIFFTAG_BITSPERSAMPLE, @as(c_int, 16));
        _ = c.TIFFSetField(tiff, c.TIFFTAG_PHOTOMETRIC, @as(c_int, c.PHOTOMETRIC_RGB));
        _ = c.TIFFSetField(tiff, c.TIFFTAG_PLANARCONFIG, @as(c_int, c.PLANARCONFIG_CONTIG));
        var extra = [_]u16{c.EXTRASAMPLE_UNASSALPHA};
        _ = c.TIFFSetField(tiff, c.TIFFTAG_EXTRASAMPLES, @as(c_int, 1), &extra);
        for (0..height) |row| {
            if (c.TIFFWriteScanline(tiff, &pixels[row * width * 4], @intCast(row), 0) < 0) return error.TiffWriteFailed;
        }
    }
    const page = try loadRgbPage(allocator, path);
    defer page.deinit(allocator);
    try std.testing.expectEqual(@as(u16, 3), page.samples_per_pixel);
    const samples = std.mem.bytesAsSlice(u16, @as([]align(2) const u8, @alignCast(page.data)));
    try std.testing.expectEqual(@as(usize, width * height * 3), samples.len);
    for (0..width * height) |i| {
        for (0..3) |channel| try std.testing.expectEqual(pixels[i * 4 + channel], samples[i * 3 + channel]);
    }
}
