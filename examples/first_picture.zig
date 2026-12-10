const std = @import("std");
const ffmpeg = @import("ffmpeg");

/// Decodes the first picture of the file at `path` into `rgba`, four
/// bytes for each pixel, and returns its size.
fn firstPicture(gpa: std.mem.Allocator, path: []const u8, rgba: *std.ArrayList(u8)) !struct { u32, u32 } {
    var demuxer: ffmpeg.Demuxer = try .openPath(gpa, path);
    defer demuxer.deinit();
    const index = demuxer.bestStream(.video) orelse return error.NoVideo;

    var decoder: ffmpeg.Decoder = try .init(&demuxer, index, .{});
    defer decoder.deinit();
    var packet: ffmpeg.Packet = try .init();
    defer packet.deinit();
    var frame: ffmpeg.Frame = try .init();
    defer frame.deinit();

    while (!try decoder.receive(&frame)) {
        if (!try demuxer.readPacket(&packet)) {
            try decoder.sendEnd();
            if (!try decoder.receive(&frame)) return error.NoPicture;
            break;
        }
        if (packet.streamIndex() == index) try decoder.send(&packet);
    }

    var scaler: ffmpeg.Scaler = .init(.{});
    defer scaler.deinit();
    const width = frame.width();
    const height = frame.height();
    try rgba.resize(gpa, ffmpeg.Scaler.Format.rgba.len(width, height));
    try scaler.convert(&frame, .tight(.rgba, rgba.items, width, height));
    return .{ width, height };
}

test firstPicture {
    const gpa = std.testing.allocator;
    var rgba: std.ArrayList(u8) = .empty;
    defer rgba.deinit(gpa);
    const width, const height = try firstPicture(gpa, "samples/h264_aac.mp4", &rgba);
    try std.testing.expectEqual(320, width);
    try std.testing.expectEqual(240, height);
    // Every pixel is opaque.
    try std.testing.expectEqual(255, rgba.items[3]);
}
