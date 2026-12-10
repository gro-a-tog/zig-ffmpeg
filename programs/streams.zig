//! Prints the streams of a media file. With `--decode` it also decodes
//! every picture and every sample of the file to nowhere and counts them,
//! and with `--vulkan` it decodes the video on a GPU where it can.
//!
//!     streams [--decode] [--vulkan] FILE

const std = @import("std");
const ffmpeg = @import("ffmpeg");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &stdout.interface;

    var decodes = false;
    var uses_vulkan = false;
    var path: ?[]const u8 = null;
    for (arguments[1..]) |argument| {
        if (std.mem.eql(u8, argument, "--decode")) {
            decodes = true;
        } else if (std.mem.eql(u8, argument, "--vulkan")) {
            uses_vulkan = true;
        } else if (path == null) {
            path = argument;
        } else usage();
    }

    var demuxer: ffmpeg.Demuxer = try .openPath(gpa, path orelse usage());
    defer demuxer.deinit();
    try out.print("{s}: {s}", .{ path.?, demuxer.formatName() });
    if (demuxer.duration()) |duration| try out.print(", {d:.3} s", .{seconds(duration)});
    try out.writeAll("\n");
    for (0..demuxer.streamCount()) |index| {
        const stream = demuxer.stream(index);
        try out.print("  {d}: {t} {s}", .{ index, stream.media, stream.codec.name() });
        switch (stream.media) {
            .video => |video| {
                try out.print(" {d}x{d} {s}", .{ video.width, video.height, video.pixel_format.name() });
                if (video.frame_rate) |rate| try out.print(" {d:.3} fps", .{rate.toFloat()});
                if (video.rotation != 0) try out.print(", shown turned {d} degrees clockwise", .{video.rotation});
            },
            .audio => |audio| try out.print(" {d} Hz {f}", .{ audio.sample_rate, audio.channel_layout }),
            else => {},
        }
        if (stream.duration) |duration| try out.print(", {d:.3} s", .{seconds(duration)});
        if (stream.frame_count) |count| try out.print(", {d} frames", .{count});
        try out.writeAll("\n");
    }
    if (decodes) try decode(gpa, init.io, &demuxer, uses_vulkan, out);
    try out.flush();
}

fn usage() noreturn {
    std.process.fatal("usage: streams [--decode] [--vulkan] FILE", .{});
}

fn seconds(duration: std.Io.Duration) f64 {
    return @as(f64, @floatFromInt(duration.nanoseconds)) / std.time.ns_per_s;
}

const Track = struct {
    decoder: ffmpeg.Decoder,
    frames: usize = 0,
    hardware_frames: usize = 0,
};

/// Decodes every video and audio stream of `demuxer` to nowhere, and
/// prints how many frames each gave and how long it all took.
fn decode(gpa: std.mem.Allocator, io: std.Io, demuxer: *ffmpeg.Demuxer, uses_vulkan: bool, out: *std.Io.Writer) !void {
    var device: ?ffmpeg.vulkan.Device = if (uses_vulkan) try .create() else null;
    defer if (device) |*made| made.deinit();

    const tracks = try gpa.alloc(?Track, demuxer.streamCount());
    defer gpa.free(tracks);
    @memset(tracks, null);
    defer for (tracks) |*slot| if (slot.*) |*track| track.decoder.deinit();
    for (tracks, 0..) |*slot, index| {
        switch (demuxer.stream(index).media) {
            .video => slot.* = .{ .decoder = try .init(demuxer, index, .{ .vulkan = if (device) |*made| made else null }) },
            .audio => slot.* = .{ .decoder = try .init(demuxer, index, .{}) },
            else => {},
        }
    }

    var packet: ffmpeg.Packet = try .init();
    defer packet.deinit();
    var frame: ffmpeg.Frame = try .init();
    defer frame.deinit();

    const start = std.Io.Timestamp.now(io, .awake);
    while (try demuxer.readPacket(&packet)) {
        if (tracks[packet.streamIndex()]) |*track| {
            try track.decoder.send(&packet);
            try drain(track, &frame);
        }
    }
    for (tracks) |*slot| {
        if (slot.*) |*track| {
            try track.decoder.sendEnd();
            try drain(track, &frame);
        }
    }
    const elapsed = seconds(start.durationTo(std.Io.Timestamp.now(io, .awake)));

    for (tracks, 0..) |slot, index| {
        const track = slot orelse continue;
        try out.print("  {d}: {d} frames from {s}", .{ index, track.frames, track.decoder.name() });
        if (track.hardware_frames != 0) try out.print(", {d} of them on the GPU", .{track.hardware_frames});
        if (demuxer.stream(index).media == .video)
            try out.print(", {d:.1} a second", .{@as(f64, @floatFromInt(track.frames)) / elapsed});
        try out.writeAll("\n");
    }
    try out.print("decoded in {d:.3} s\n", .{elapsed});
}

fn drain(track: *Track, frame: *ffmpeg.Frame) !void {
    while (try track.decoder.receive(frame)) {
        track.frames += 1;
        if (frame.isHardware()) track.hardware_frames += 1;
    }
}
