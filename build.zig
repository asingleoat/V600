const std = @import("std");

/// The libraries the processing code links, by pkg-config name.
const static_packages = [_][]const u8{ "libtiff-4", "libdeflate", "libjpeg", "zlib", "lcms2" };

const UiSmokeSpec = struct {
    arg: []const u8,
    name: []const u8,
    description: []const u8,
    clear_env: bool = false,
};

const ui_smoke_steps = [_]UiSmokeSpec{
    .{ .arg = "--smoke", .name = "ui-smoke", .description = "Run one native UI frame and exit" },
    .{ .arg = "--scanner-connect-smoke", .name = "native-scanner-connect-smoke", .description = "Verify native scanner startup begins in connecting state" },
    .{ .arg = "--process-worker-smoke", .name = "native-process-worker-smoke", .description = "Verify native Process worker keeps the UI responsive for a frame" },
    .{ .arg = "--roll-smoke", .name = "native-roll-smoke", .description = "Verify opening a roll points the Scan and Strip views at it" },
    .{ .arg = "--roll-name-input-smoke", .name = "native-roll-name-input-smoke", .description = "Verify typing into the roll name field reaches Nuklear" },
    .{ .arg = "--scan-sweep-smoke", .name = "native-scan-sweep-smoke", .description = "Verify the scan progress line draws over the scanned selection" },
    .{ .arg = "--roll-reframe-smoke", .name = "native-roll-reframe-smoke", .description = "Verify hand-placed Strip frames re-export a roll strip under the roll's names" },
    .{ .arg = "--roll-close-smoke", .name = "native-roll-close-smoke", .description = "Verify Close Roll returns while a strip exports and the export finishes after" },
    .{ .arg = "--process-dump-smoke", .name = "native-process-dump-smoke", .description = "Verify native Process selection dump diagnostics" },
    .{ .arg = "--process-export-smoke", .name = "native-process-export-smoke", .description = "Verify native Process export flow starts from the UI" },
    .{ .arg = "--frame-render-smoke", .name = "native-frame-render-smoke", .description = "Verify the Frame view renders its frame and re-renders it live as its look changes" },
    .{ .arg = "--positive-smoke", .name = "native-positive-smoke", .description = "Verify a digital positive renders As Shot in the Frame view, exports with its pixels kept, and shows in the Library" },
    .{ .arg = "--develop-smoke", .name = "native-develop-smoke", .description = "Verify the roll look, undo, copy and paste of looks, side-by-side comparison, and the before view in the Frame view" },
    .{ .arg = "--library-smoke", .name = "native-library-smoke", .description = "Verify the Library reads a folder's scans, draws their frames, and opens a frame and a strip's framing" },
    .{ .arg = "--frame-print-smoke", .name = "native-frame-print-smoke", .description = "Verify the Print view lists the printers, soft-proofs the frame, and lays it out on the sheet (never prints)" },
    .{ .arg = "--preview-render-smoke", .name = "native-preview-render-smoke", .description = "Verify the scan preview texture renders" },
    .{ .arg = "--scan-interaction-smoke", .name = "native-scan-interaction-smoke", .description = "Verify drawing and adjusting the scan selection on the preview" },
    .{ .arg = "--process-render-smoke", .name = "native-process-render-smoke", .description = "Verify the Strip view renders its inverted preview" },
    .{ .arg = "--process-interaction-smoke", .name = "native-process-interaction-smoke", .description = "Verify drawing, moving, rotating and deleting frames and the rebate on the Strip canvas" },
    .{ .arg = "--process-selector-smoke", .name = "native-process-selector-smoke", .description = "Verify choosing a scan from the Strip view's list" },
    .{ .arg = "--process-confirm-smoke", .name = "native-process-confirm-smoke", .description = "Verify the Strip view's delete confirmation" },
    .{ .arg = "--process-worker-screenshot-smoke", .name = "native-process-worker-screenshot-smoke", .description = "Verify the Strip view draws while its worker loads" },
    .{ .arg = "--preview-worker-smoke", .name = "native-preview-worker-smoke-skip", .description = "Verify native preview hardware smoke skips without CEREALGRAIN_HARDWARE_SMOKE=1", .clear_env = true },
    .{ .arg = "--scan-worker-smoke", .name = "native-scan-worker-smoke-skip", .description = "Verify native scan hardware smoke skips without CEREALGRAIN_HARDWARE_SMOKE=1", .clear_env = true },
    .{ .arg = "--roll-strip-smoke", .name = "native-roll-strip-smoke-skip", .description = "Verify the native Scan Strip hardware smoke skips without CEREALGRAIN_HARDWARE_SMOKE=1", .clear_env = true },
};

const ScannerSmokeSpec = struct {
    args: []const []const u8,
    name: []const u8,
    description: []const u8,
    clear_env: bool = false,
};

const scanner_smoke_steps = [_]ScannerSmokeSpec{
    .{ .args = &.{ "scanner", "smoke" }, .name = "scanner-smoke", .description = "Run gated scanner hardware smoke test" },
    .{ .args = &.{ "scanner", "smoke" }, .name = "scanner-smoke-skip", .description = "Verify scanner hardware smoke skips without CEREALGRAIN_HARDWARE_SMOKE=1", .clear_env = true },
    .{ .args = &.{ "scanner", "processing-smoke" }, .name = "scanner-processing-smoke-skip", .description = "Verify scanner processing smoke skips without CEREALGRAIN_HARDWARE_SMOKE=1", .clear_env = true },
    .{ .args = &.{ "scanner", "macos-smoke" }, .name = "macos-scanner-smoke-skip", .description = "Verify future macOS scanner hardware smoke skips without CEREALGRAIN_MACOS_HARDWARE_SMOKE=1", .clear_env = true },
};

const WebgpuProgramSpec = struct {
    step_name: []const u8,
    description: []const u8,
    exe_name: []const u8,
    source: []const u8,
    gpu_env_pair: bool = false,
};

const webgpu_programs = [_]WebgpuProgramSpec{
    .{ .step_name = "webgpu-smoke", .description = "Run optional WebGPU adapter/device smoke test", .exe_name = "cerealgrain-webgpu-smoke", .source = "src/tools/webgpu_smoke.zig" },
    .{ .step_name = "webgpu-sigmoid-compare", .description = "Compare the apply_sigmoid WGSL kernel against the CPU reference", .exe_name = "cerealgrain-webgpu-sigmoid-compare", .source = "src/tools/webgpu_sigmoid_compare.zig" },
    .{ .step_name = "webgpu-invert-negative-compare", .description = "Compare the invert_negative WGSL kernel against the Zig CPU oracle", .exe_name = "cerealgrain-webgpu-invert-negative-compare", .source = "src/tools/webgpu_invert_negative_compare.zig" },
    .{ .step_name = "webgpu-sigmoid-runtime-smoke", .description = "Verify CEREALGRAIN_PROCESSING_GPU selects the apply_sigmoid backend explicitly", .exe_name = "cerealgrain-webgpu-sigmoid-runtime-smoke", .source = "src/tools/webgpu_sigmoid_runtime_smoke.zig", .gpu_env_pair = true },
    .{ .step_name = "webgpu-invert-negative-runtime-smoke", .description = "Verify CEREALGRAIN_PROCESSING_GPU selects the invert_negative backend explicitly", .exe_name = "cerealgrain-webgpu-invert-negative-runtime-smoke", .source = "src/tools/webgpu_invert_negative_runtime_smoke.zig", .gpu_env_pair = true },
    .{ .step_name = "bench-webgpu-sigmoid", .description = "Benchmark apply_sigmoid CPU vs WebGPU at realistic sizes", .exe_name = "bench-webgpu-sigmoid", .source = "src/benchmarks/webgpu_sigmoid.zig" },
    .{ .step_name = "bench-webgpu-invert-negative", .description = "Benchmark invert_negative CPU vs WebGPU at realistic sizes", .exe_name = "bench-webgpu-invert-negative", .source = "src/benchmarks/webgpu_invert_negative.zig" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const enable_ui = b.option(bool, "ui", "Build the SDL3/Nuklear native UI") orelse false;
    const enable_webgpu = b.option(bool, "webgpu", "Build the optional WebGPU processing backend") orelse false;
    const static = b.option(bool, "static", "Link the CLI fully statically (Linux musl targets; built by the flake's cli-static package)") orelse false;
    // On unless static: the static CLI links what nixpkgs builds static,
    // which leaves these out.
    const codecs: Codecs = .{
        .jxl = b.option(bool, "jxl", "Read JPEG XL positives (libjxl; default on, off for -Dstatic)") orelse !static,
        .raw = b.option(bool, "raw", "Read camera raw positives, such as Sony ARW (LibRaw; default on, off for -Dstatic)") orelse !static,
    };
    if (static) {
        const result = target.result;
        if (result.os.tag != .linux or !result.abi.isMusl()) {
            std.process.fatal("-Dstatic=true needs a Linux musl target, such as -Dtarget=x86_64-linux-musl", .{});
        }
        if (enable_ui) std.process.fatal("-Dstatic=true builds the CLI only: the native UI loads its display libraries at run time", .{});
        if (codecs.jxl or codecs.raw) std.process.fatal("-Dstatic=true reads TIFF and JPEG only: leave out -Djxl and -Draw", .{});
    }

    // Read from git on every build, so the binaries always name the commit
    // they were built from. Nix builds have no .git and pass -Dversion.
    const version = b.option([]const u8, "version", "The version to embed; by default the commit's short hash, with -dirty for uncommitted changes") orelse gitVersion(b);

    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", version);
    build_options.addOption(bool, "webgpu", enable_webgpu);
    codecs.addOptions(build_options);

    const root_module = addRootModule(b, target, optimize, build_options, enable_webgpu, codecs, null, static);

    const exe = b.addExecutable(.{
        .name = "cerealgrain",
        .linkage = if (static) .static else null,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "cerealgrain", .module = root_module },
            },
        }),
    });
    b.installArtifact(exe);

    if (enable_ui) {
        const ui_exe = addUiExecutable(b, target, optimize, root_module, null);
        b.installArtifact(ui_exe);

        const ui_run_cmd = b.addRunArtifact(ui_exe);
        if (b.args) |args| {
            ui_run_cmd.addArgs(args);
        }
        const ui_run_step = b.step("run-ui", "Run the SDL3/Nuklear native UI");
        ui_run_step.dependOn(&ui_run_cmd.step);

        for (ui_smoke_steps) |spec| {
            const cmd = b.addRunArtifact(ui_exe);
            if (spec.clear_env) cmd.clearEnvironment();
            cmd.addArg(spec.arg);
            const step = b.step(spec.name, spec.description);
            step.dependOn(&cmd.step);
        }
    }

    if (b.graph.host.result.os.tag == .macos) {
        // Its own release build whatever the other options: the oldest
        // Apple Silicon CPU, and the newest macOS the Nix libraries require.
        const bundle_target = b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .macos,
            .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } },
            .cpu_model = .{ .explicit = &std.Target.aarch64.cpu.apple_m1 },
        });
        const bundle_options = b.addOptions();
        bundle_options.addOption([]const u8, "version", version);
        bundle_options.addOption(bool, "webgpu", false);
        codecs.addOptions(bundle_options);
        const bundle_root = addRootModule(b, bundle_target, .ReleaseFast, bundle_options, false, codecs, true, false);
        const bundle_ui = addUiExecutable(b, bundle_target, .ReleaseFast, bundle_root, true);
        // The CLI goes in too, so testers can send `scanner probe` output.
        const bundle_cli = b.addExecutable(.{
            .name = "cerealgrain",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = bundle_target,
                .optimize = .ReleaseFast,
                .strip = true,
                .imports = &.{
                    .{ .name = "cerealgrain", .module = bundle_root },
                },
            }),
        });
        const bundle_cmd = b.addSystemCommand(&.{ "sh", "scripts/macos_app_bundle.sh" });
        bundle_cmd.addArtifactArg(bundle_ui);
        bundle_cmd.addArtifactArg(bundle_cli);
        bundle_cmd.addArg(b.getInstallPath(.prefix, ""));
        bundle_cmd.addArg(version);
        bundle_cmd.has_side_effects = true;
        const bundle_step = b.step("app-bundle", "Build zig-out/CerealGrain.app and a disk image of it to share (macOS, Apple Silicon)");
        bundle_step.dependOn(&bundle_cmd.step);
    }

    var webgpu_steps: [webgpu_programs.len]*std.Build.Step = undefined;
    for (webgpu_programs, 0..) |spec, index| {
        webgpu_steps[index] = b.step(spec.step_name, spec.description);
    }
    if (enable_webgpu) {
        for (webgpu_programs, 0..) |spec, index| {
            const program = addProgram(b, root_module, target, optimize, spec.exe_name, spec.source);
            if (spec.gpu_env_pair) {
                const cpu_cmd = b.addRunArtifact(program);
                const gpu_cmd = b.addRunArtifact(program);
                gpu_cmd.setEnvironmentVariable("CEREALGRAIN_PROCESSING_GPU", "1");
                webgpu_steps[index].dependOn(&cpu_cmd.step);
                webgpu_steps[index].dependOn(&gpu_cmd.step);
            } else {
                const run_cmd = b.addRunArtifact(program);
                webgpu_steps[index].dependOn(&run_cmd.step);
            }
        }
    } else {
        for (webgpu_programs, 0..) |spec, index| {
            const missing_cmd = b.addSystemCommand(&.{
                "sh",
                "-c",
                b.fmt("echo '{s} requires zig build -Dwebgpu=true {s}' >&2; exit 1", .{ spec.step_name, spec.step_name }),
            });
            webgpu_steps[index].dependOn(&missing_cmd.step);
        }
    }

    const run_cmd = b.addRunArtifact(exe);
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }
    const run_step = b.step("run", "Run the CerealGrain CLI");
    run_step.dependOn(&run_cmd.step);

    for (scanner_smoke_steps) |spec| {
        const cmd = b.addRunArtifact(exe);
        if (spec.clear_env) cmd.clearEnvironment();
        cmd.addArgs(spec.args);
        const step = b.step(spec.name, spec.description);
        step.dependOn(&cmd.step);
    }

    const bench_color = addProgram(b, root_module, target, optimize, "bench-color-paths", "src/benchmarks/color_paths.zig");
    const bench_color_cmd = b.addRunArtifact(bench_color);
    const bench_color_step = b.step("bench-color", "Run headless processing color-path benchmarks");
    bench_color_step.dependOn(&bench_color_cmd.step);


    const bench_gpu_readiness_cmd = b.addRunArtifact(bench_color);
    bench_gpu_readiness_cmd.addArg("--gpu-readiness-gate");
    const bench_gpu_readiness_step = b.step("bench-gpu-readiness", "Run CPU benchmark coverage gate before GPU backend work");
    bench_gpu_readiness_step.dependOn(&bench_gpu_readiness_cmd.step);

    const bench_ir_inpaint = addProgram(b, root_module, target, optimize, "bench-ir-inpaint", "src/benchmarks/ir_inpaint.zig");
    const bench_ir_inpaint_cmd = b.addRunArtifact(bench_ir_inpaint);
    const bench_ir_inpaint_step = b.step("bench-ir-inpaint", "Run headless IR biharmonic inpaint benchmark");
    bench_ir_inpaint_step.dependOn(&bench_ir_inpaint_cmd.step);

    const bench_processing_commands = addProgram(b, root_module, target, optimize, "bench-processing-commands", "src/benchmarks/processing_commands.zig");
    const bench_processing_commands_cmd = b.addRunArtifact(bench_processing_commands);
    if (b.args) |args| {
        bench_processing_commands_cmd.addArgs(args);
    }
    const bench_processing_commands_step = b.step("bench-processing-commands", "Run user-visible Process command benchmarks");
    bench_processing_commands_step.dependOn(&bench_processing_commands_cmd.step);

    const tests = b.addTest(.{
        .root_module = root_module,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run Zig unit tests");
    test_step.dependOn(&run_tests.step);
}

fn addProgram(
    b: *std.Build,
    root_module: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    source: []const u8,
) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(source),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "cerealgrain", .module = root_module },
            },
        }),
    });
}

/// The optional image codecs (`src/codecs/`). TIFF and JPEG are always
/// built: the scanner path links their libraries anyway.
const Codecs = struct {
    jxl: bool,
    raw: bool,

    fn addOptions(self: Codecs, options: *std.Build.Step.Options) void {
        options.addOption(bool, "codec_jxl", self.jxl);
        options.addOption(bool, "codec_raw", self.raw);
    }

    fn link(self: Codecs, b: *std.Build, module: *std.Build.Module) void {
        module.addCSourceFile(.{ .file = b.path("src/codecs/jpeg.c"), .flags = &.{"-std=c99"} });
        if (self.jxl) {
            module.linkSystemLibrary("libjxl", .{ .use_pkg_config = .force });
            module.linkSystemLibrary("libjxl_threads", .{ .use_pkg_config = .force });
        }
        // LibRaw's thread-safe build: the Library and the Frame view decode
        // on worker threads at once.
        if (self.raw) {
            // Paths only: its pkg-config file also names lcms2, which would
            // then be linked twice (dyld refuses), and libstdc++; its own
            // dylib loads both.
            addPkgConfigPaths(b, module, "libraw_r");
            module.linkSystemLibrary("raw_r", .{ .use_pkg_config = .no });
            module.addCSourceFile(.{ .file = b.path("src/codecs/raw.c"), .flags = &.{"-std=c99"} });
        }
    }
};

fn addRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Step.Options,
    enable_webgpu: bool,
    codecs: Codecs,
    strip: ?bool,
    static: bool,
) *std.Build.Module {
    const root_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    root_module.addOptions("build_options", build_options);
    root_module.linkSystemLibrary("c", .{});
    if (static) {
        linkStaticLibraries(b, root_module);
        root_module.addCSourceFile(.{ .file = b.path("src/processing/jpeg.c"), .flags = &.{"-std=c99"} });
        codecs.link(b, root_module);
        return root_module;
    }
    root_module.linkSystemLibrary("libtiff-4", .{});
    root_module.linkSystemLibrary("zlib", .{ .use_pkg_config = .force });
    root_module.linkSystemLibrary("libdeflate", .{ .use_pkg_config = .force });
    root_module.linkSystemLibrary("libjpeg", .{ .use_pkg_config = .force });
    root_module.linkSystemLibrary("lcms2", .{ .use_pkg_config = .force });
    if (!target.query.isNativeOs()) addNixLibraryPaths(b, root_module);
    if (target.result.os.tag == .macos) {
        // USB transport for the Epson interpreter scanner backend.
        root_module.linkSystemLibrary("libusb-1.0", .{ .use_pkg_config = .force });
    }

    if (enable_webgpu) {
        const include_dir = requiredEnvPath(b, "WGPU_NATIVE_INCLUDE_DIR");
        const library_dir = requiredEnvPath(b, "WGPU_NATIVE_LIBRARY_DIR");
        root_module.addSystemIncludePath(.{ .cwd_relative = include_dir });
        root_module.addLibraryPath(.{ .cwd_relative = library_dir });
        root_module.addRPath(.{ .cwd_relative = library_dir });
        root_module.linkSystemLibrary("wgpu_native", .{ .use_pkg_config = .no });
    }

    root_module.addCSourceFile(.{ .file = b.path("src/processing/jpeg.c"), .flags = &.{"-std=c99"} });
    codecs.link(b, root_module);
    return root_module;
}

/// A package's include and library paths from pkg-config, without its
/// libraries.
fn addPkgConfigPaths(b: *std.Build, module: *std.Build.Module, package: []const u8) void {
    const pkg_config = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";
    var words = std.mem.tokenizeAny(u8, b.run(&.{ pkg_config, "--cflags-only-I", "--libs-only-L", package }), " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "-I")) {
            module.addIncludePath(.{ .cwd_relative = word[2..] });
        } else if (std.mem.startsWith(u8, word, "-L")) {
            module.addLibraryPath(.{ .cwd_relative = word[2..] });
            module.addRPath(.{ .cwd_relative = word[2..] });
        }
    }
}

/// Links the static libraries the Nix static build provides, with the flags
/// `pkg-config --static` gives (Zig's own pkg-config use leaves out the
/// private dependencies a static link needs).
fn linkStaticLibraries(b: *std.Build, module: *std.Build.Module) void {
    const pkg_config = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";
    var argv: std.ArrayList([]const u8) = .empty;
    argv.appendSlice(b.allocator, &.{ pkg_config, "--static", "--cflags", "--libs" }) catch @panic("OOM");
    argv.appendSlice(b.allocator, &static_packages) catch @panic("OOM");
    var words = std.mem.tokenizeAny(u8, b.run(argv.items), " \t\r\n");
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "-I")) {
            module.addIncludePath(.{ .cwd_relative = word[2..] });
        } else if (std.mem.startsWith(u8, word, "-L")) {
            module.addLibraryPath(.{ .cwd_relative = word[2..] });
        } else if (std.mem.startsWith(u8, word, "-l")) {
            module.linkSystemLibrary(word[2..], .{ .use_pkg_config = .no, .preferred_link_mode = .static });
        } else if (std.mem.endsWith(u8, word, ".a")) {
            module.addObjectFile(.{ .cwd_relative = word });
        }
    }
}

fn addUiExecutable(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    root_module: *std.Build.Module,
    strip: ?bool,
) *std.Build.Step.Compile {
    const ui_module = b.createModule(.{
        .root_source_file = b.path("src/ui/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .imports = &.{
            .{ .name = "cerealgrain", .module = root_module },
        },
    });
    ui_module.linkSystemLibrary("c", .{});
    ui_module.linkSystemLibrary("m", .{});
    ui_module.linkSystemLibrary("sdl3", .{ .use_pkg_config = .force });
    ui_module.linkSystemLibrary("nuklear", .{ .use_pkg_config = .force });
    ui_module.addCSourceFile(.{ .file = b.path("src/ui/nuklear_impl.c"), .flags = &.{"-std=c99"} });

    return b.addExecutable(.{
        .name = "cerealgrain-ui",
        .root_module = ui_module,
    });
}

/// The checkout's commit as git's short hash, with "-dirty" when tracked
/// files differ from it (untracked files do not count, as in Nix), or
/// "unknown" outside a git checkout.
fn gitVersion(b: *std.Build) []const u8 {
    const root = b.build_root.path orelse ".";
    var code: u8 = undefined;
    const hash = b.runAllowFail(&.{ "git", "-C", root, "rev-parse", "--short=7", "HEAD" }, &code, .ignore) catch return "unknown";
    const short = std.mem.trim(u8, hash, " \t\r\n");
    const status = b.runAllowFail(&.{ "git", "-C", root, "status", "--porcelain", "--untracked-files=no" }, &code, .ignore) catch return short;
    if (std.mem.trim(u8, status, " \t\r\n").len == 0) return short;
    return b.fmt("{s}-dirty", .{short});
}

/// Zig takes the Nix dev shell's library paths only when building for the
/// native OS. A target with an explicit OS version (the app bundle's macOS
/// minimum) needs them for the libraries linked without pkg-config.
fn addNixLibraryPaths(b: *std.Build, module: *std.Build.Module) void {
    const flags = b.graph.environ_map.get("NIX_LDFLAGS") orelse return;
    var words = std.mem.tokenizeAny(u8, flags, " \t\n");
    while (words.next()) |word| {
        if (std.mem.startsWith(u8, word, "-L") and word.len > 2) {
            module.addLibraryPath(.{ .cwd_relative = word[2..] });
        }
    }
}

fn requiredEnvPath(b: *std.Build, name: []const u8) []const u8 {
    return b.graph.environ_map.get(name) orelse {
        std.debug.panic("-Dwebgpu=true requires environment variable {s}", .{name});
    };
}
