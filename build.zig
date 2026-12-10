const std = @import("std");
const Translator = @import("translate_c").Translator;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const os = target.result.os.tag;

    // The options of the build of FFmpeg, passed through to it. Each
    // default is the build's own.
    const vulkan = b.option(
        bool,
        "vulkan",
        "Decode H.264, HEVC, AV1 and VP9 on the GPU through Vulkan video (default: on for Linux and Windows)",
    ) orelse (os == .linux or os == .windows);
    const dav1d = b.option(
        bool,
        "dav1d",
        "Decode AV1 in software through dav1d, which the build compiles from source (default: on)",
    ) orelse true;
    const vaapi = b.option(
        bool,
        "vaapi",
        "Decode through VA-API, which links the system's libva, libva-drm and libdrm (default: off)",
    ) orelse false;
    const gpl = b.option(
        bool,
        "gpl",
        "Build the parts of FFmpeg under the GPL, which puts the whole library under it (default: off)",
    ) orelse false;

    const ffmpeg = b.dependency("ffmpeg", .{
        .target = target,
        .optimize = optimize,
        .vulkan = vulkan,
        .dav1d = dav1d,
        .vaapi = vaapi,
        .gpl = gpl,
    });

    // The build translates the headers that the bindings wrap, and only
    // the files of src/ffi import the translation.
    const translated: Translator = .init(b, b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("src/ffi/ffmpeg.h"),
        .target = target,
        .optimize = optimize,
        // Fields start from zero, as Zig's own translation had them.
        .default_init = true,
    });
    translated.linkLibrary(ffmpeg.artifact("ffmpeg"));
    if (vulkan) {
        translated.defineCMacro("FFMPEG_VULKAN", "1");
        translated.addIncludePath(ffmpeg.namedLazyPath("vulkan_headers"));
    }

    const options = b.addOptions();
    options.addOption(bool, "vulkan", vulkan);
    options.addOption(bool, "dav1d", dav1d);
    const module = b.addModule("ffmpeg", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c", .module = translated.mod },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });

    for ([_][]const u8{ "streams", "frame" }) |name| {
        const program = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("programs/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "ffmpeg", .module = module }},
            }),
        });
        b.installArtifact(program);
    }

    const tests = b.addTest(.{ .name = "ffmpeg", .root_module = module });
    const run_tests = b.addRunArtifact(tests);
    // The tests open the clips of samples/ and the README by paths from
    // the build root.
    run_tests.setCwd(b.path("."));
    // A test that reaches a GPU opens no window, and none may open on the
    // desktop of whoever runs the tests.
    run_tests.setEnvironmentVariable("WAYLAND_DISPLAY", "no-compositor-serves-this");
    run_tests.removeEnvironmentVariable("DISPLAY");
    // The tests read the clips and reach a GPU, so a run that passed once
    // says nothing about the next, and each run asked for is run.
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run the tests of the bindings");
    test_step.dependOn(&run_tests.step);

    // The example of the README, compiled as a caller compiles it.
    const example = b.addTest(.{ .name = "example", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/first_picture.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ffmpeg", .module = module }},
    }) });
    const run_example = b.addRunArtifact(example);
    run_example.setCwd(b.path("."));
    run_example.has_side_effects = true;
    test_step.dependOn(&run_example.step);
}
