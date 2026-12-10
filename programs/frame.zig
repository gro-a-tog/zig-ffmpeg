//! Writes the picture that a video shows at a given time as a PPM file,
//! which holds the size and then three bytes for each pixel. With
//! `--vulkan` the picture is decoded on a GPU where it can be and copied
//! back.
//!
//!     frame [--vulkan] FILE SECONDS OUT.ppm
//!
//! The picture is written as the decoder gives it. A file that asks for a
//! turn, which `streams` prints, is not turned.

const std = @import("std");
const ffmpeg = @import("ffmpeg");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());

    var uses_vulkan = false;
    var positional: [3][]const u8 = undefined;
    var count: usize = 0;
    for (arguments[1..]) |argument| {
        if (std.mem.eql(u8, argument, "--vulkan")) {
            uses_vulkan = true;
        } else if (count < positional.len) {
            positional[count] = argument;
            count += 1;
        } else usage();
    }
    if (count != positional.len) usage();
    const path, const time_text, const out_path = positional;
    const time_seconds = std.fmt.parseFloat(f64, time_text) catch usage();
    if (!(time_seconds >= 0)) usage();
    const time: std.Io.Duration = .fromNanoseconds(@intFromFloat(time_seconds * std.time.ns_per_s));

    var device: ?ffmpeg.vulkan.Device = if (uses_vulkan) try .create() else null;
    defer if (device) |*made| made.deinit();

    var demuxer: ffmpeg.Demuxer = try .openPath(gpa, path);
    defer demuxer.deinit();
    const index = demuxer.bestStream(.video) orelse std.process.fatal("{s} has no video", .{path});
    var decoder: ffmpeg.Decoder = try .init(&demuxer, index, .{ .vulkan = if (device) |*made| made else null });
    defer decoder.deinit();
    var packet: ffmpeg.Packet = try .init();
    defer packet.deinit();
    // The picture in hand and the one before it, which is the answer when
    // the file ends before the time.
    var frames: [2]ffmpeg.Frame = .{ try .init(), try .init() };
    defer for (&frames) |*frame| frame.deinit();

    // The key frame before the time, then forward to the first picture
    // that is shown at the time or after it.
    try demuxer.seek(time, .{});
    var current: usize = 0;
    var found: ?usize = null;
    var has_ended = false;
    search: while (true) {
        while (try decoder.receive(&frames[current])) {
            found = current;
            const shown = frames[current].time orelse break :search;
            if (shown.nanoseconds >= time.nanoseconds) break :search;
            current = 1 - current;
        }
        if (has_ended) break;
        while (true) {
            if (!try demuxer.readPacket(&packet)) {
                try decoder.sendEnd();
                has_ended = true;
                break;
            }
            if (packet.streamIndex() == index) {
                try decoder.send(&packet);
                break;
            }
        }
    }
    const decoded = &frames[found orelse std.process.fatal("{s} has no picture", .{path})];

    var downloaded: ffmpeg.Frame = try .init();
    defer downloaded.deinit();
    const is_hardware = decoded.isHardware();
    if (is_hardware) try decoded.download(&downloaded);
    const picture = if (is_hardware) &downloaded else decoded;

    const width = picture.width();
    const height = picture.height();
    const rgba = try gpa.alloc(u8, ffmpeg.Scaler.Format.rgba.len(width, height));
    defer gpa.free(rgba);
    var scaler: ffmpeg.Scaler = .init(.{});
    defer scaler.deinit();
    try scaler.convert(picture, .tight(.rgba, rgba, width, height));

    const file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writer(io, &buffer);
    const out = &writer.interface;
    try out.print("P6\n{d} {d}\n255\n", .{ width, height });
    var pixel: usize = 0;
    while (pixel < rgba.len) : (pixel += 4) try out.writeAll(rgba[pixel..][0..3]);
    try out.flush();

    var stdout_buffer: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &stdout_buffer);
    try stdout.interface.print("{s}: the picture of {d:.3} s, {d}x{d}, decoded {s}\n", .{
        out_path,
        if (decoded.time) |shown| @as(f64, @floatFromInt(shown.nanoseconds)) / std.time.ns_per_s else time_seconds,
        width,
        height,
        if (is_hardware) "on the GPU" else "in software",
    });
    try stdout.interface.flush();
}

fn usage() noreturn {
    std.process.fatal("usage: frame [--vulkan] FILE SECONDS OUT.ppm", .{});
}
