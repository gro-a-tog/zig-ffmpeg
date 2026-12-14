//! The tests of what a caller can do, on the clips of samples/. They run
//! from the root of the repository. samples/frames.txt holds what the
//! system's FFmpeg decoded from each clip, and the tests hold the
//! package's decoders to it.

const std = @import("std");
const testing = std.testing;
const Md5 = std.crypto.hash.Md5;
const ffmpeg = @import("root.zig");
const CountedLock = @import("ffi/CountedLock.zig");
const SlowReader = @import("ffi/SlowReader.zig");

/// A demuxer and a decoder of one of its streams, and the loop between
/// them.
const Player = struct {
    demuxer: ffmpeg.Demuxer,
    decoder: ffmpeg.Decoder,
    packet: ffmpeg.Packet,
    frame: ffmpeg.Frame,
    stream_index: usize,
    has_ended: bool,

    /// Takes over `demuxer`.
    fn init(demuxer: ffmpeg.Demuxer, kind: ffmpeg.MediaKind, options: ffmpeg.Decoder.Options) !Player {
        var owned = demuxer;
        errdefer owned.deinit();
        const stream_index = owned.bestStream(kind) orelse return error.StreamNotFound;
        var decoder: ffmpeg.Decoder = try .init(&owned, stream_index, options);
        errdefer decoder.deinit();
        var packet: ffmpeg.Packet = try .init();
        errdefer packet.deinit();
        const frame: ffmpeg.Frame = try .init();
        return .{
            .demuxer = owned,
            .decoder = decoder,
            .packet = packet,
            .frame = frame,
            .stream_index = stream_index,
            .has_ended = false,
        };
    }

    fn open(path: []const u8, kind: ffmpeg.MediaKind, options: ffmpeg.Decoder.Options) !Player {
        return init(try ffmpeg.Demuxer.openPath(testing.allocator, path), kind, options);
    }

    fn deinit(player: *Player) void {
        player.frame.deinit();
        player.packet.deinit();
        player.decoder.deinit();
        player.demuxer.deinit();
    }

    /// Decodes the next frame of the stream into `player.frame`. Returns
    /// false at the end of the file.
    fn next(player: *Player) !bool {
        while (true) {
            if (try player.decoder.receive(&player.frame)) return true;
            if (player.has_ended) return false;
            while (true) {
                if (!try player.demuxer.readPacket(&player.packet)) {
                    try player.decoder.sendEnd();
                    player.has_ended = true;
                    break;
                }
                if (player.packet.streamIndex() == player.stream_index) {
                    try player.decoder.send(&player.packet);
                    break;
                }
            }
        }
    }
};

/// The MD5 of a picture's pixels, plane after plane and row after row
/// without the padding, which is what FFmpeg's `rawvideo` writes.
fn pictureDigest(frame: *const ffmpeg.Frame) [32]u8 {
    var md5: Md5 = .init(.{});
    for (0..frame.planeCount()) |index| {
        const plane = frame.plane(index);
        for (0..plane.rows) |y| md5.update(plane.row(y));
    }
    var digest: [Md5.digest_length]u8 = undefined;
    md5.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

const Expected = struct {
    text: []u8,

    fn load() !Expected {
        return .{ .text = try std.Io.Dir.cwd().readFileAlloc(testing.io, "samples/frames.txt", testing.allocator, .limited(1 << 16)) };
    }

    fn deinit(expected: *Expected) void {
        testing.allocator.free(expected.text);
    }

    /// The fields after the kind and the name of the line for `clip`.
    fn fields(expected: *const Expected, kind: []const u8, clip: []const u8) !std.mem.TokenIterator(u8, .scalar) {
        var lines = std.mem.tokenizeScalar(u8, expected.text, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            if (!std.mem.eql(u8, words.next().?, kind)) continue;
            if (std.mem.eql(u8, words.next().?, clip)) return words;
        }
        return error.NoSuchClip;
    }
};

const video_clips = [_]struct { name: []const u8, codec: ffmpeg.Codec, format: []const u8 }{
    .{ .name = "h264_aac.mp4", .codec = .h264, .format = "mp4" },
    .{ .name = "h264_rotated.mp4", .codec = .h264, .format = "mp4" },
    .{ .name = "h264_pcm.mov", .codec = .h264, .format = "mov" },
    .{ .name = "hevc_opus.mkv", .codec = .hevc, .format = "matroska" },
    .{ .name = "vp8_vorbis.webm", .codec = .vp8, .format = "webm" },
    .{ .name = "vp9_opus.webm", .codec = .vp9, .format = "webm" },
    .{ .name = "av1_opus.mkv", .codec = .av1, .format = "matroska" },
};

const audio_clips = [_]struct { name: []const u8, codec: ffmpeg.Codec, sample_rate: u32, format: []const u8 }{
    .{ .name = "h264_aac.mp4", .codec = .aac, .sample_rate = 48000, .format = "mp4" },
    .{ .name = "h264_pcm.mov", .codec = .pcm_s16le, .sample_rate = 48000, .format = "mov" },
    .{ .name = "hevc_opus.mkv", .codec = .opus, .sample_rate = 48000, .format = "matroska" },
    .{ .name = "vp8_vorbis.webm", .codec = .vorbis, .sample_rate = 48000, .format = "webm" },
    .{ .name = "vorbis.ogg", .codec = .vorbis, .sample_rate = 48000, .format = "ogg" },
    .{ .name = "pcm.wav", .codec = .pcm_s16le, .sample_rate = 44100, .format = "wav" },
    .{ .name = "flac.flac", .codec = .flac, .sample_rate = 44100, .format = "flac" },
    .{ .name = "mp3.mp3", .codec = .mp3, .sample_rate = 48000, .format = "mp3" },
};

fn samplePath(buffer: []u8, name: []const u8) []const u8 {
    return std.fmt.bufPrint(buffer, "samples/{s}", .{name}) catch unreachable;
}

test "a file lists its streams" {
    var buffer: [64]u8 = undefined;
    for (video_clips) |clip| {
        var demuxer: ffmpeg.Demuxer = try .openPath(testing.allocator, samplePath(&buffer, clip.name));
        defer demuxer.deinit();
        try testing.expect(std.mem.indexOf(u8, demuxer.formatName(), clip.format) != null);
        const length = demuxer.duration().?;
        try testing.expect(length.toMilliseconds() >= 1900 and length.toMilliseconds() <= 2100);

        const stream = demuxer.stream(demuxer.bestStream(.video).?);
        try testing.expectEqual(clip.codec, stream.codec);
        try testing.expectEqualStrings(@tagName(clip.codec), stream.codec.name());
        const video = stream.media.video;
        try testing.expectEqual(320, video.width);
        try testing.expectEqual(240, video.height);
        try testing.expectEqual(ffmpeg.PixelFormat.yuv420p, video.pixel_format);
        try testing.expectEqualStrings("yuv420p", video.pixel_format.name());
        try testing.expectEqual(25.0, video.frame_rate.?.toFloat());
        const is_rotated = std.mem.eql(u8, clip.name, "h264_rotated.mp4");
        try testing.expectEqual(@as(u16, if (is_rotated) 90 else 0), video.rotation);
        try testing.expectEqual(0, stream.start.?.nanoseconds);
    }
    for (audio_clips) |clip| {
        var demuxer: ffmpeg.Demuxer = try .openPath(testing.allocator, samplePath(&buffer, clip.name));
        defer demuxer.deinit();
        try testing.expect(std.mem.indexOf(u8, demuxer.formatName(), clip.format) != null);
        const stream = demuxer.stream(demuxer.bestStream(.audio).?);
        try testing.expectEqual(clip.codec, stream.codec);
        const audio = stream.media.audio;
        try testing.expectEqual(clip.sample_rate, audio.sample_rate);
        try testing.expectEqual(2, audio.channel_layout.count);
        var text: [16]u8 = undefined;
        // A WAV file of two channels names no speakers.
        const layout = if (clip.codec == .pcm_s16le and std.mem.eql(u8, clip.format, "wav")) "2 channels" else "stereo";
        try testing.expectEqualStrings(layout, try std.fmt.bufPrint(&text, "{f}", .{audio.channel_layout}));
    }

    // The stream counts, and a kind the file does not have.
    var demuxer: ffmpeg.Demuxer = try .openPath(testing.allocator, "samples/h264_aac.mp4");
    defer demuxer.deinit();
    try testing.expectEqual(2, demuxer.streamCount());
    try testing.expectEqual(@as(?usize, null), demuxer.bestStream(.subtitle));
    try testing.expectEqual(50, demuxer.stream(0).frame_count.?);
    var audio_only: ffmpeg.Demuxer = try .openPath(testing.allocator, "samples/pcm.wav");
    defer audio_only.deinit();
    try testing.expectEqual(@as(?usize, null), audio_only.bestStream(.video));
}

test "every picture of a clip decodes, and the first and the last are the system FFmpeg's" {
    var expected: Expected = try .load();
    defer expected.deinit();
    var buffer: [64]u8 = undefined;
    for (video_clips) |clip| {
        if (clip.codec == .av1 and !ffmpeg.has_dav1d) continue;
        var fields = try expected.fields("video", clip.name);
        const count = try std.fmt.parseInt(usize, fields.next().?, 10);
        const first = fields.next().?;
        const last = fields.next().?;

        var player: Player = try .open(samplePath(&buffer, clip.name), .video, .{});
        defer player.deinit();
        try testing.expectEqual(ffmpeg.Decoder.Acceleration.software, player.decoder.acceleration);
        var decoded: usize = 0;
        var last_time: i96 = -1;
        var digest: [32]u8 = undefined;
        while (try player.next()) : (decoded += 1) {
            const frame = &player.frame;
            try testing.expectEqual(320, frame.width());
            try testing.expectEqual(240, frame.height());
            try testing.expectEqual(ffmpeg.PixelFormat.yuv420p, frame.pixelFormat());
            try testing.expect(!frame.isHardware());
            try testing.expectEqual(3, frame.planeCount());
            const luma = frame.plane(0);
            const chroma = frame.plane(1);
            try testing.expectEqual(320, luma.row_len);
            try testing.expectEqual(240, luma.rows);
            try testing.expectEqual(160, chroma.row_len);
            try testing.expectEqual(120, chroma.rows);
            try testing.expect(luma.stride >= luma.row_len and chroma.stride >= chroma.row_len);
            // The pictures are 40 ms apart and start at zero.
            const time = frame.time.?.nanoseconds;
            try testing.expectEqual(@as(i96, @intCast(decoded)) * 40 * std.time.ns_per_ms, time);
            try testing.expect(time > last_time);
            last_time = time;
            digest = pictureDigest(frame);
            if (decoded == 0) {
                try testing.expectEqualStrings(first, &digest);
                try testing.expect(frame.isKey());
            }
        }
        try testing.expectEqual(count, decoded);
        try testing.expectEqualStrings(last, &digest);
        // The end comes again without an error.
        try testing.expect(!try player.next());
    }
}

test "lossless audio decodes to the samples of the system FFmpeg" {
    var expected: Expected = try .load();
    defer expected.deinit();
    var buffer: [64]u8 = undefined;
    for ([_][]const u8{ "pcm.wav", "flac.flac", "h264_pcm.mov" }) |name| {
        var fields = try expected.fields("audio", name);
        const samples = fields.next().?;
        var player: Player = try .open(samplePath(&buffer, name), .audio, .{});
        defer player.deinit();
        var md5: Md5 = .init(.{});
        var sample_count: usize = 0;
        while (try player.next()) {
            const frame = &player.frame;
            try testing.expectEqual(ffmpeg.SampleFormat.s16, frame.sampleFormat());
            try testing.expectEqual(1, frame.samplePlaneCount());
            try testing.expectEqual(2, frame.channelLayout().count);
            try testing.expectEqual(frame.sampleCount() * 4, frame.samplePlane(0).len);
            md5.update(frame.samplePlane(0));
            sample_count += frame.sampleCount();
        }
        var digest: [Md5.digest_length]u8 = undefined;
        md5.final(&digest);
        try testing.expectEqualStrings(samples, &std.fmt.bytesToHex(digest, .lower));
        const rate = player.demuxer.stream(player.stream_index).media.audio.sample_rate;
        try testing.expectEqual(2 * rate, sample_count);
    }
}

test "a seek lands on the key frame before the time" {
    var player: Player = try .open("samples/h264_aac.mp4", .video, .{});
    defer player.deinit();
    // Decode a little first, so that the decoder holds frames to drop.
    for (0..5) |_| try testing.expect(try player.next());

    // The clip has a key frame every twelve pictures: 0, 480 and 960 ms.
    try player.demuxer.seek(.fromMilliseconds(1000), .{});
    player.decoder.flush();
    try testing.expect(try player.next());
    try testing.expectEqual(960, player.frame.time.?.toMilliseconds());
    try testing.expect(player.frame.isKey());

    try player.demuxer.seek(.fromMilliseconds(500), .{ .landing = .after });
    player.decoder.flush();
    try testing.expect(try player.next());
    try testing.expectEqual(960, player.frame.time.?.toMilliseconds());

    // From there the rest of the clip plays to its end.
    var rest: usize = 1;
    while (try player.next()) rest += 1;
    try testing.expectEqual(50 - 24, rest);

    // And a seek back to the start plays all of it again.
    try player.demuxer.seek(.zero, .{});
    player.decoder.flush();
    player.has_ended = false;
    var all: usize = 0;
    while (try player.next()) all += 1;
    try testing.expectEqual(50, all);
}

test "a picture converts to NV12 and to RGBA in the caller's buffers" {
    var player: Player = try .open("samples/h264_aac.mp4", .video, .{});
    defer player.deinit();
    try testing.expect(try player.next());
    const frame = &player.frame;
    try testing.expectEqual(ffmpeg.ColorRange.unspecified, frame.colorRange());
    try testing.expectEqual(ffmpeg.ColorSpace.unspecified, frame.colorSpace());

    var scaler: ffmpeg.Scaler = .init(.{});
    defer scaler.deinit();

    // NV12 of the same size holds the same numbers in another order.
    var nv12: [320 * 240 * 3 / 2]u8 = undefined;
    try testing.expectEqual(nv12.len, ffmpeg.Scaler.Format.nv12.len(320, 240));
    const picture: ffmpeg.Scaler.Picture = .tight(.nv12, &nv12, 320, 240);
    try scaler.convert(frame, picture);
    const luma = frame.plane(0);
    const u = frame.plane(1);
    const v = frame.plane(2);
    for (0..240) |y| try testing.expectEqualSlices(u8, luma.row(y), picture.planes[0].data[y * 320 ..][0..320]);
    for (0..120) |y| {
        const pairs = picture.planes[1].data[y * 320 ..][0..320];
        for (0..160) |x| {
            try testing.expectEqual(u.row(y)[x], pairs[2 * x]);
            try testing.expectEqual(v.row(y)[x], pairs[2 * x + 1]);
        }
    }

    // RGBA, with a stride wider than a row. Where the chroma around a
    // pixel is flat, the pixel is the BT.601 conversion of its numbers.
    const stride = 320 * 4 + 16;
    const rgba = try testing.allocator.alloc(u8, stride * 240);
    defer testing.allocator.free(rgba);
    @memset(rgba, 0x5a);
    try scaler.convert(frame, .{
        .format = .rgba,
        .width = 320,
        .height = 240,
        .planes = .{ .{ .data = rgba, .stride = stride }, .{} },
    });
    var checked: usize = 0;
    var cy: usize = 1;
    while (cy < 119) : (cy += 1) {
        var cx: usize = 1;
        while (cx < 159) : (cx += 1) {
            var is_flat = true;
            for (cy - 1..cy + 2) |ny| {
                for (cx - 1..cx + 2) |nx| {
                    if (u.row(ny)[nx] != u.row(cy)[cx] or v.row(ny)[nx] != v.row(cy)[cx]) is_flat = false;
                }
            }
            if (!is_flat) continue;
            const pixel = rgba[2 * cy * stride + 2 * cx * 4 ..][0..4];
            const luma_value: f64 = @floatFromInt(luma.row(2 * cy)[2 * cx]);
            const cb: f64 = @floatFromInt(u.row(cy)[cx]);
            const cr: f64 = @floatFromInt(v.row(cy)[cx]);
            const scaled = 1.164 * (luma_value - 16);
            const want = [3]f64{
                scaled + 1.596 * (cr - 128),
                scaled - 0.392 * (cb - 128) - 0.813 * (cr - 128),
                scaled + 2.017 * (cb - 128),
            };
            for (want, pixel[0..3]) |channel, got| {
                const clamped = std.math.clamp(channel, 0, 255);
                try testing.expectApproxEqAbs(clamped, @as(f64, @floatFromInt(got)), 3);
            }
            try testing.expectEqual(255, pixel[3]);
            checked += 1;
        }
    }
    try testing.expect(checked > 1000);
    // The padding of each row is untouched.
    try testing.expectEqual(0x5a, rgba[320 * 4]);

    // Another size, and a buffer that is too short for it.
    var small: [160 * 120 * 4]u8 = undefined;
    try scaler.convert(frame, .tight(.rgba, &small, 160, 120));
    try testing.expectEqual(255, small[3]);
    try testing.expectError(error.BufferTooSmall, scaler.convert(frame, .{
        .format = .rgba,
        .width = 160,
        .height = 120,
        .planes = .{ .{ .data = small[0 .. small.len - 1], .stride = 160 * 4 }, .{} },
    }));
}

/// Converts all the audio of `path` and returns the samples of the first
/// channel.
fn resampleFirstChannel(path: []const u8, options: ffmpeg.Resampler.Options, channel_count: usize) ![]f32 {
    const gpa = testing.allocator;
    var player: Player = try .open(path, .audio, .{});
    defer player.deinit();
    var resampler: ffmpeg.Resampler = .init(options);
    defer resampler.deinit();

    var first_channel: std.ArrayList(f32) = .empty;
    errdefer first_channel.deinit(gpa);
    var out: std.ArrayList(f32) = .empty;
    defer out.deinit(gpa);
    while (try player.next()) {
        try testing.expectEqual(channel_count, resampler.outputChannelCount(&player.frame));
        try out.resize(gpa, resampler.outputBound(&player.frame) * channel_count);
        const written = try resampler.convert(&player.frame, out.items);
        for (0..written) |index| {
            for (out.items[index * channel_count ..][0..channel_count]) |sample| try testing.expect(@abs(sample) <= 1);
            try first_channel.append(gpa, out.items[index * channel_count]);
        }
    }
    try out.resize(gpa, 4096 * channel_count);
    while (true) {
        const written = try resampler.drain(out.items);
        if (written == 0) break;
        for (0..written) |index| try first_channel.append(gpa, out.items[index * channel_count]);
    }
    return first_channel.toOwnedSlice(gpa);
}

/// How often `samples` goes from below zero to zero or above.
fn risingCrossings(samples: []const f32) usize {
    var count: usize = 0;
    for (samples[0 .. samples.len - 1], samples[1..]) |before, after| {
        if (before < 0 and after >= 0) count += 1;
    }
    return count;
}

test "a file says its tracks, the shape of its pixels and when each stream starts" {
    var demuxer: ffmpeg.Demuxer = try .openPath(testing.allocator, "samples/described.mkv");
    defer demuxer.deinit();
    try testing.expectEqual(3, demuxer.streamCount());
    const main = demuxer.stream(1);
    try testing.expectEqualStrings("eng", main.language.?);
    try testing.expectEqualStrings("Main", main.title.?);
    try testing.expect(!main.is_default);
    const commentary = demuxer.stream(2);
    try testing.expectEqualStrings("deu", commentary.language.?);
    try testing.expectEqualStrings("Kommentar", commentary.title.?);
    try testing.expect(commentary.is_default);
    // The one a player plays when the user chose none.
    try testing.expectEqual(2, demuxer.bestStream(.audio).?);

    const pictures = demuxer.stream(0);
    try testing.expectEqual(@as(?[]const u8, null), pictures.title);
    try testing.expect(!pictures.is_attached_picture);
    const video = pictures.media.video;
    try testing.expectEqual(ffmpeg.Rational{ .numerator = 32, .denominator = 27 }, video.sample_aspect_ratio.?);
    try testing.expectEqual(ffmpeg.PixelFormat.yuv422p10le, video.pixel_format);
    try testing.expectEqual(10, video.pixel_format.depth());
    try testing.expectEqual([2]u2{ 1, 0 }, video.pixel_format.chromaShift());

    // The sound starts the file, and the pictures start 13 pictures in.
    try testing.expectEqual(0, demuxer.start().?.toMilliseconds());
    try testing.expectEqual(0, main.start.?.toMilliseconds());
    try testing.expectEqual(520, pictures.start.?.toMilliseconds());

    // A clip of square pixels says so or says nothing.
    var square: ffmpeg.Demuxer = try .openPath(testing.allocator, "samples/h264_aac.mp4");
    defer square.deinit();
    if (square.stream(square.bestStream(.video).?).media.video.sample_aspect_ratio) |shape|
        try testing.expectEqual(shape.numerator, shape.denominator);

    var song: ffmpeg.Demuxer = try .openPath(testing.allocator, "samples/cover.mp3");
    defer song.deinit();
    try testing.expect(song.stream(song.bestStream(.video).?).is_attached_picture);
    try testing.expect(!song.stream(song.bestStream(.audio).?).is_attached_picture);
}

test "a decoder counts its frames' times from the stream's start or from the file's" {
    for ([_]ffmpeg.Decoder.Origin{ .stream, .file }, [_]i64{ 0, 520 }) |origin, first| {
        var player: Player = try .open("samples/described.mkv", .video, .{ .origin = origin });
        defer player.deinit();
        try testing.expect(try player.next());
        try testing.expectEqual(first, player.frame.time.?.toMilliseconds());
        try testing.expect(try player.next());
        try testing.expectEqual(first + 40, player.frame.time.?.toMilliseconds());
    }
}

/// Sample `x` of a row of 16-bit samples, the low byte first.
fn wide(row: []const u8, x: usize) u16 {
    return std.mem.readInt(u16, row[2 * x ..][0..2], .little);
}

test "a picture of ten bits converts to planes of sixteen with nothing lost, and to RGBA by the matrix named" {
    var player: Player = try .open("samples/described.mkv", .video, .{});
    defer player.deinit();
    try testing.expect(try player.next());
    const frame = &player.frame;
    try testing.expectEqual(ffmpeg.PixelFormat.yuv422p10le, frame.pixelFormat());
    try testing.expectEqual(ffmpeg.ColorSpace.bt709, frame.colorSpace());
    try testing.expectEqual(ffmpeg.Rational{ .numerator = 32, .denominator = 27 }, frame.sampleAspectRatio().?);
    try testing.expectEqual(ffmpeg.ChromaLocation.left, frame.chromaLocation());
    try testing.expect(!frame.colorTransfer().isHighDynamicRange());
    try testing.expect(!frame.isInterlaced());
    try testing.expect(!frame.isCorrupt());

    const Format = ffmpeg.Scaler.Format;
    const format: Format = .planes(frame.pixelFormat().depth(), frame.pixelFormat().chromaShift());
    try testing.expectEqual(Format.p210, format);
    try testing.expectEqual(Format.nv12, Format.planes(8, .{ 1, 1 }));
    try testing.expectEqual(Format.nv24, Format.planes(8, .{ 0, 0 }));
    try testing.expectEqual(Format.p012, Format.planes(12, .{ 1, 1 }));
    try testing.expectEqual(Format.p416, Format.planes(16, .{ 0, 0 }));
    // FFmpeg has no two planes for 4:1:1 or 4:4:0, and each takes the
    // smallest layout that loses none of it.
    try testing.expectEqual(Format.nv16, Format.planes(8, .{ 2, 0 }));
    try testing.expectEqual(Format.nv24, Format.planes(8, .{ 0, 1 }));
    try testing.expectEqual([2]u32{ 48, 64 }, format.chromaSize(96, 64));
    try testing.expectEqual([2]u32{ 49, 33 }, Format.nv12.chromaSize(97, 65));
    try testing.expectEqual((96 * 64 + 2 * 48 * 64) * 2, format.len(96, 64));

    var scaler: ffmpeg.Scaler = .init(.{});
    defer scaler.deinit();
    const deep = try testing.allocator.alloc(u8, format.len(96, 64));
    defer testing.allocator.free(deep);
    const picture: ffmpeg.Scaler.Picture = .tight(format, deep, 96, 64);
    try scaler.convert(frame, picture);
    // Each sample is the decoder's, in the top ten bits of sixteen.
    const luma = frame.plane(0);
    const u = frame.plane(1);
    const v = frame.plane(2);
    for (0..64) |y| {
        const row = picture.planes[0].data[y * picture.planes[0].stride ..];
        const pairs = picture.planes[1].data[y * picture.planes[1].stride ..];
        for (0..96) |x| try testing.expectEqual(wide(luma.row(y), x) << 6, wide(row, x));
        for (0..48) |x| {
            try testing.expectEqual(wide(u.row(y), x) << 6, wide(pairs, 2 * x));
            try testing.expectEqual(wide(v.row(y), x) << 6, wide(pairs, 2 * x + 1));
        }
    }

    // RGBA, with each pixel's colour differences spread and each sum
    // rounded. Where the colour differences around a pixel are flat, the
    // pixel is the BT.709 conversion of its numbers, which the frame
    // names, and another matrix gives another colour.
    var accurate: ffmpeg.Scaler = .init(.{ .is_accurate = true });
    defer accurate.deinit();
    var rgba: [96 * 64 * 4]u8 = undefined;
    try accurate.convert(frame, .tight(.rgba, &rgba, 96, 64));
    var other: [96 * 64 * 4]u8 = undefined;
    try accurate.convertAs(frame, .{ .color_space = .bt470bg }, .tight(.rgba, &other, 96, 64));
    var checked: usize = 0;
    var differing: usize = 0;
    for (1..63) |y| {
        var x: usize = 2;
        while (x < 94) : (x += 2) {
            const cx = x / 2;
            const cb = wide(u.row(y), cx);
            const cr = wide(v.row(y), cx);
            var is_flat = true;
            for ([_]usize{ y - 1, y, y + 1 }) |near_y| {
                for ([_]usize{ cx - 1, cx, cx + 1 }) |near_x| {
                    if (wide(u.row(near_y), near_x) != cb or wide(v.row(near_y), near_x) != cr) is_flat = false;
                }
            }
            if (!is_flat) continue;
            const luma_part = (@as(f64, @floatFromInt(wide(luma.row(y), x))) - 64) / 876;
            const blue_part = (@as(f64, @floatFromInt(cb)) - 512) / 896;
            const red_part = (@as(f64, @floatFromInt(cr)) - 512) / 896;
            const expected = [3]f64{
                luma_part + 1.5748 * red_part,
                luma_part - 0.1873 * blue_part - 0.4681 * red_part,
                luma_part + 1.8556 * blue_part,
            };
            const pixel = rgba[(y * 96 + x) * 4 ..][0..4];
            for (expected, pixel[0..3]) |channel, got|
                try testing.expectApproxEqAbs(std.math.clamp(channel, 0, 1) * 255, @as(f64, @floatFromInt(got)), 1.5);
            try testing.expectEqual(255, pixel[3]);
            checked += 1;
            if (!std.mem.eql(u8, pixel, other[(y * 96 + x) * 4 ..][0..4])) differing += 1;
        }
    }
    try testing.expect(checked > 200);
    try testing.expect(differing > 100);
}

test "audio converts to interleaved floats at the rate the caller names" {
    const gpa = testing.allocator;
    // Two seconds of a 440 Hz tone at 44100 Hz become two seconds at
    // 48000 Hz: 96000 samples and 880 waves.
    const lossless = try resampleFirstChannel("samples/pcm.wav", .{ .sample_rate = 48000 }, 2);
    defer gpa.free(lossless);
    try testing.expect(lossless.len >= 96000 - 64 and lossless.len <= 96000 + 64);
    const crossings = risingCrossings(lossless);
    try testing.expect(crossings >= 878 and crossings <= 882);
    var peak: f32 = 0;
    for (lossless) |sample| peak = @max(peak, @abs(sample));
    // The clip's two channels each carry the tone at 1/8 over the square
    // root of two, which is how FFmpeg spreads one channel over two.
    try testing.expectApproxEqAbs(0.125 * std.math.sqrt1_2, peak, 0.005);

    // One channel out of two, and a lower rate.
    const mono = try resampleFirstChannel("samples/flac.flac", .{ .sample_rate = 22050, .channel_count = 1 }, 1);
    defer gpa.free(mono);
    try testing.expect(mono.len >= 44100 - 64 and mono.len <= 44100 + 64);
    try testing.expect(risingCrossings(mono) >= 878 and risingCrossings(mono) <= 882);

    // The lossy codecs, whose decoders pad the ends of a stream.
    for ([_][]const u8{ "samples/h264_aac.mp4", "samples/hevc_opus.mkv", "samples/vorbis.ogg", "samples/mp3.mp3" }) |path| {
        const lossy = try resampleFirstChannel(path, .{ .sample_rate = 48000 }, 2);
        defer gpa.free(lossy);
        try testing.expect(lossy.len >= 96000 - 2400 and lossy.len <= 96000 + 2400);
        const waves = risingCrossings(lossy);
        try testing.expect(waves >= 860 and waves <= 900);
    }

    // A buffer too short for a frame leaves the rest for `drain`.
    var player: Player = try .open("samples/pcm.wav", .audio, .{});
    defer player.deinit();
    try testing.expect(try player.next());
    var resampler: ffmpeg.Resampler = .init(.{ .sample_rate = 44100 });
    defer resampler.deinit();
    var short: [64]f32 = undefined;
    const sample_count = player.frame.sampleCount();
    try testing.expect(sample_count > 32);
    try testing.expectEqual(32, try resampler.convert(&player.frame, &short));
    var drained: usize = 32;
    while (true) {
        const written = try resampler.drain(&short);
        if (written == 0) break;
        drained += written;
    }
    try testing.expectEqual(sample_count, drained);
}

/// The waves in each second of `samples` of one channel at 48000 Hz.
fn wavesPerSecond(samples: []const f32) f64 {
    const waves: f64 = @floatFromInt(risingCrossings(samples));
    const moments: f64 = @floatFromInt(samples.len);
    return waves * 48000 / moments;
}

/// Whether `samples` last `expected` moments, within a twentieth of a
/// second. The filter joins stretches of a twenty-fourth of a second, and
/// gives up to one of them more or less where a sound starts and ends.
fn lasts(samples: []const f32, expected: usize) bool {
    return samples.len >= expected - 2400 and samples.len <= expected + 2400;
}

/// Runs `samples` of one channel at 48000 Hz through a `Tempo` that starts
/// at `first` and plays what follows the moment `turn` at `second`, and
/// returns what comes out. `chunk` is how many floats each read may take.
fn stretch(samples: []const f32, first: f32, turn: usize, second: f32, chunk: usize) ![]f32 {
    const gpa = testing.allocator;
    var tempo: ffmpeg.Tempo = try .init(.{ .sample_rate = 48000, .channel_count = 1, .rate = first });
    defer tempo.deinit();
    var result: std.ArrayList(f32) = .empty;
    errdefer result.deinit(gpa);
    const buffer = try gpa.alloc(f32, chunk);
    defer gpa.free(buffer);

    var written: usize = 0;
    while (written < samples.len) {
        if (written == turn) try tempo.setRate(second);
        const end = @min(written + 1024, samples.len);
        try tempo.write(samples[written..end]);
        written = end;
        while (true) {
            const count = try tempo.read(buffer);
            if (count == 0) break;
            try result.appendSlice(gpa, buffer[0..count]);
        }
    }
    try tempo.finish();
    while (true) {
        const count = try tempo.read(buffer);
        if (count == 0) break;
        try result.appendSlice(gpa, buffer[0..count]);
    }
    return result.toOwnedSlice(gpa);
}

test "sound plays faster and slower at the pitch it has" {
    const gpa = testing.allocator;
    // Two seconds of a 440 Hz tone, 96000 samples of one channel.
    const tone = try resampleFirstChannel("samples/pcm.wav", .{ .sample_rate = 48000, .channel_count = 1 }, 1);
    defer gpa.free(tone);
    try testing.expect(tone.len >= 96000 - 64 and tone.len <= 96000 + 64);
    var peak: f32 = 0;
    for (tone) |sample| peak = @max(peak, @abs(sample));

    // At the file's own rate what comes out is as long as what went in.
    const same = try stretch(tone, 1, 0, 1, 4096);
    defer gpa.free(same);
    try testing.expect(lasts(same, 96000));
    try testing.expectApproxEqAbs(440, wavesPerSecond(same), 2);

    // Twice as fast, the tone lasts one second and is still at 440 Hz. A
    // sound played faster by taking every other sample would be as long
    // and have 880 waves.
    const fast = try stretch(tone, 2, 0, 2, 4096);
    defer gpa.free(fast);
    try testing.expect(lasts(fast, 48000));
    try testing.expectApproxEqAbs(440, wavesPerSecond(fast), 2);
    var fast_peak: f32 = 0;
    for (fast) |sample| fast_peak = @max(fast_peak, @abs(sample));
    try testing.expectApproxEqAbs(peak, fast_peak, 0.02);

    // Half as fast, it lasts four seconds.
    const slow = try stretch(tone, 0.5, 0, 0.5, 4096);
    defer gpa.free(slow);
    try testing.expect(lasts(slow, 192000));
    try testing.expectApproxEqAbs(440, wavesPerSecond(slow), 2);

    // A rate set halfway plays the first second as it is and the second
    // in half a second.
    const turned = try stretch(tone, 1, 48128, 2, 4096);
    defer gpa.free(turned);
    try testing.expect(lasts(turned, 72000));
    try testing.expectApproxEqAbs(440, wavesPerSecond(turned), 2);

    // A buffer shorter than what the filter has ready takes it in parts.
    const parts = try stretch(tone, 2, 0, 2, 64);
    defer gpa.free(parts);
    try testing.expectEqualSlices(f32, fast, parts);

    // Two channels stay two, each moment with both.
    var stereo: ffmpeg.Tempo = try .init(.{ .sample_rate = 48000, .channel_count = 2, .rate = 2 });
    defer stereo.deinit();
    const pairs = try gpa.alloc(f32, 9600 * 2);
    defer gpa.free(pairs);
    for (0..9600) |moment| {
        pairs[moment * 2] = tone[moment];
        pairs[moment * 2 + 1] = -tone[moment];
    }
    try stereo.write(pairs);
    try stereo.finish();
    var out: [4096]f32 = undefined;
    var moments: usize = 0;
    while (true) {
        const count = try stereo.read(&out);
        if (count == 0) break;
        for (0..count) |moment| try testing.expectApproxEqAbs(out[moment * 2], -out[moment * 2 + 1], 1e-6);
        moments += count;
    }
    try testing.expect(moments >= 4800 - 2400 and moments <= 4800 + 2400);
}

test "a rate that the filter does not play is refused" {
    try testing.expect(ffmpeg.Tempo.isPlayable(0.5) and ffmpeg.Tempo.isPlayable(100));
    try testing.expect(!ffmpeg.Tempo.isPlayable(0.25) and !ffmpeg.Tempo.isPlayable(0) and !ffmpeg.Tempo.isPlayable(std.math.nan(f32)));
    try testing.expectError(error.InvalidArgument, ffmpeg.Tempo.init(.{ .sample_rate = 48000, .channel_count = 2, .rate = 0.25 }));
    try testing.expectError(error.InvalidArgument, ffmpeg.Tempo.init(.{ .sample_rate = 0, .channel_count = 2 }));
    var tempo: ffmpeg.Tempo = try .init(.{ .sample_rate = 48000, .channel_count = 2 });
    defer tempo.deinit();
    try testing.expectError(error.InvalidArgument, tempo.setRate(200));
    try tempo.setRate(1.5);
}

test "a conversion to RGBA spreads the colour differences from where they lie" {
    var player: Player = try .open("samples/described.mkv", .video, .{});
    defer player.deinit();
    try testing.expect(try player.next());
    const frame = &player.frame;
    try testing.expectEqual(ffmpeg.ChromaLocation.left, frame.chromaLocation());

    var scaler: ffmpeg.Scaler = .init(.{ .is_accurate = true });
    defer scaler.deinit();
    var named: [96 * 64 * 4]u8 = undefined;
    try scaler.convert(frame, .tight(.rgba, &named, 96, 64));
    var left: [96 * 64 * 4]u8 = undefined;
    try scaler.convertAs(frame, .{ .chroma_location = .left }, .tight(.rgba, &left, 96, 64));
    var center: [96 * 64 * 4]u8 = undefined;
    try scaler.convertAs(frame, .{ .chroma_location = .center }, .tight(.rgba, &center, 96, 64));
    // The frame names the left, so naming it changes nothing.
    try testing.expectEqualSlices(u8, &named, &left);
    // In the middle of their two pixels, the colour differences lie half
    // a pixel further right, and every edge of colour moves with them.
    var moved: usize = 0;
    for (0..96 * 64) |pixel| {
        if (!std.mem.eql(u8, left[pixel * 4 ..][0..3], center[pixel * 4 ..][0..3])) moved += 1;
    }
    try testing.expect(moved > 100);
}

test "a file reads from a reader that hands out one byte at a time" {
    const gpa = testing.allocator;
    var expected: Expected = try .load();
    defer expected.deinit();

    // Without a seek, from a file whose index stands at its start.
    {
        const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, "samples/h264_aac.mp4", gpa, .unlimited);
        defer gpa.free(data);
        var reader: SlowReader = .init(data, null);
        var player: Player = try .init(try ffmpeg.Demuxer.openReader(gpa, reader.source(), .{}), .video, .{});
        defer player.deinit();
        var fields = try expected.fields("video", "h264_aac.mp4");
        _ = fields.next();
        try testing.expect(try player.next());
        try testing.expectEqualStrings(fields.next().?, &pictureDigest(&player.frame));
        var count: usize = 1;
        while (try player.next()) count += 1;
        try testing.expectEqual(50, count);
        try testing.expectEqual(data.len, reader.position);
    }

    // With a seek, from a file whose index stands at its end, and a seek
    // in time afterwards.
    {
        const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, "samples/h264_pcm.mov", gpa, .unlimited);
        defer gpa.free(data);
        var reader: SlowReader = .init(data, null);
        var player: Player = try .init(try ffmpeg.Demuxer.openReader(gpa, reader.seekableSource(), .{ .buffer_len = 4096 }), .video, .{});
        defer player.deinit();
        try testing.expect(reader.seek_count > 0);
        var count: usize = 0;
        while (try player.next()) count += 1;
        try testing.expectEqual(50, count);
        try player.demuxer.seek(.fromMilliseconds(1000), .{});
        player.decoder.flush();
        player.has_ended = false;
        try testing.expect(try player.next());
        try testing.expectEqual(960, player.frame.time.?.toMilliseconds());
    }

    // From a real file, through std's reader of it.
    {
        const file = try std.Io.Dir.cwd().openFile(testing.io, "samples/vp9_opus.webm", .{});
        defer file.close(testing.io);
        var buffer: [1024]u8 = undefined;
        var file_reader = file.reader(testing.io, &buffer);
        var player: Player = try .init(try ffmpeg.Demuxer.openReader(gpa, .fromFile(&file_reader), .{}), .video, .{});
        defer player.deinit();
        var count: usize = 0;
        while (try player.next()) count += 1;
        try testing.expectEqual(50, count);
    }
}

test "a reader that fails halfway ends in error.ReadFailed" {
    const gpa = testing.allocator;
    const data = try std.Io.Dir.cwd().readFileAlloc(testing.io, "samples/h264_aac.mp4", gpa, .unlimited);
    defer gpa.free(data);

    // The failure comes while the packets are read.
    {
        var reader: SlowReader = .init(data, data.len / 2);
        var player: Player = try .init(try ffmpeg.Demuxer.openReader(gpa, reader.source(), .{ .buffer_len = 4096 }), .video, .{});
        defer player.deinit();
        var count: usize = 0;
        const result = while (true) {
            const has_frame = player.next() catch |err| break err;
            if (!has_frame) break error.EndedWithoutFailure;
            count += 1;
        };
        try testing.expectEqual(error.ReadFailed, result);
        try testing.expect(count > 0 and count < 50);
        // The failure stays.
        try testing.expectError(error.ReadFailed, player.demuxer.readPacket(&player.packet));
    }

    // The failure comes while the file is opened.
    {
        var reader: SlowReader = .init(data, 100);
        try testing.expectError(error.ReadFailed, ffmpeg.Demuxer.openReader(gpa, reader.source(), .{}));
    }
}

test "a file that cannot be opened says why" {
    const gpa = testing.allocator;
    try testing.expectError(error.FileNotFound, ffmpeg.Demuxer.openPath(gpa, "samples/no-such-clip.mp4"));
    // A shell script is no media file.
    try testing.expectError(error.InvalidData, ffmpeg.Demuxer.openPath(gpa, "samples/make.sh"));
    var empty: SlowReader = .init("", null);
    try testing.expectError(error.InvalidData, ffmpeg.Demuxer.openReader(gpa, empty.source(), .{}));
}

test "a packet says where it belongs" {
    var demuxer: ffmpeg.Demuxer = try .openPath(testing.allocator, "samples/h264_aac.mp4");
    defer demuxer.deinit();
    var packet: ffmpeg.Packet = try .init();
    defer packet.deinit();
    var counts = [2]usize{ 0, 0 };
    var keys: usize = 0;
    while (try demuxer.readPacket(&packet)) {
        try testing.expect(packet.data().len > 0);
        try testing.expect(packet.presentationTimestamp() != null);
        try testing.expect(packet.decodeTimestamp() != null);
        counts[packet.streamIndex()] += 1;
        if (packet.streamIndex() == 0 and packet.isKey()) keys += 1;
    }
    try testing.expectEqual(50, counts[0]);
    try testing.expect(counts[1] > 80);
    // A key frame every twelve pictures.
    try testing.expectEqual(5, keys);
    try testing.expectEqual(0, packet.data().len);
}

test "a decoder refuses a packet while it holds frames" {
    var player: Player = try .open("samples/pcm.wav", .audio, .{});
    defer player.deinit();
    try testing.expect(try player.demuxer.readPacket(&player.packet));
    // The decoder keeps one frame and one packet, so the third packet
    // that comes before a frame is taken out is the one it refuses.
    try player.decoder.send(&player.packet);
    try player.decoder.send(&player.packet);
    try testing.expectError(error.FramesPending, player.decoder.send(&player.packet));
    try testing.expect(try player.decoder.receive(&player.frame));
    try player.decoder.sendEnd();
    try testing.expectError(error.InvalidArgument, player.decoder.send(&player.packet));
}

test "H.264 decodes on a Vulkan device of the caller's, to the pictures of the software decoder" {
    if (!ffmpeg.vulkan.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;

    // FFmpeg makes a device, and the test hands its handles in as a
    // renderer would hand in its own.
    var made = ffmpeg.vulkan.Device.create() catch |err| {
        std.debug.print("no Vulkan device ({t}), so the Vulkan test is skipped\n", .{err});
        return error.SkipZigTest;
    };
    defer made.deinit();
    var families: [ffmpeg.vulkan.max_queue_families]ffmpeg.vulkan.QueueFamily = undefined;
    const handles = made.options(&families);
    try testing.expect(handles.instance != .null and handles.physical_device != .null and handles.logical_device != .null);
    var device: ffmpeg.vulkan.Device = try .init(gpa, handles);
    defer device.deinit();
    if (!device.canDecode(.h264)) {
        std.debug.print("the Vulkan device decodes no H.264, so the Vulkan test is skipped\n", .{});
        return error.SkipZigTest;
    }

    var hardware: Player = try .open("samples/h264_aac.mp4", .video, .{ .vulkan = &device });
    defer hardware.deinit();
    try testing.expectEqual(ffmpeg.Decoder.Acceleration.vulkan, hardware.decoder.acceleration);
    try testing.expectEqualStrings("h264", hardware.decoder.name());
    var software: Player = try .open("samples/h264_aac.mp4", .video, .{});
    defer software.deinit();

    var downloaded: ffmpeg.Frame = try .init();
    defer downloaded.deinit();
    var scaler: ffmpeg.Scaler = .init(.{});
    defer scaler.deinit();
    var nv12: [320 * 240 * 3 / 2]u8 = undefined;
    const want: ffmpeg.Scaler.Picture = .tight(.nv12, &nv12, 320, 240);

    var count: usize = 0;
    while (try hardware.next()) : (count += 1) {
        try testing.expect(try software.next());
        const frame = &hardware.frame;
        try testing.expect(frame.isHardware());
        try testing.expectEqual(ffmpeg.PixelFormat.vulkan, frame.pixelFormat());
        try testing.expectEqual(0, frame.planeCount());
        try testing.expectEqual(software.frame.time.?.nanoseconds, frame.time.?.nanoseconds);

        const picture = frame.vulkan().?;
        try testing.expectEqual(320, picture.width);
        try testing.expectEqual(240, picture.height);
        // H.264 codes whole macroblocks of 16 samples.
        try testing.expectEqual(320, picture.image_width);
        try testing.expectEqual(240, picture.image_height);
        try testing.expectEqual(ffmpeg.PixelFormat.nv12, picture.software_format);
        try testing.expect(picture.image_count >= 1);
        picture.lock();
        const image = picture.image(0);
        picture.unlock();
        try testing.expect(image.image != .null);
        try testing.expect(image.semaphore != .null);
        try testing.expect(image.format != 0);

        // The numbers of the GPU's picture are the software decoder's.
        try frame.download(&downloaded);
        try testing.expectEqual(ffmpeg.PixelFormat.nv12, downloaded.pixelFormat());
        try scaler.convert(&software.frame, want);
        for (0..2) |index| {
            const plane = downloaded.plane(index);
            for (0..plane.rows) |y| {
                try testing.expectEqualSlices(u8, want.planes[index].data[y * 320 ..][0..320], plane.row(y));
            }
        }
    }
    try testing.expectEqual(50, count);
    try testing.expect(!try software.next());

    // The device has no decoder for VP8, so the same options decode it
    // in software, and the decoder says so.
    try testing.expect(!device.canDecode(.vp8));
    var fallback: Player = try .open("samples/vp8_vorbis.webm", .video, .{ .vulkan = &device });
    defer fallback.deinit();
    try testing.expectEqual(ffmpeg.Decoder.Acceleration.software, fallback.decoder.acceleration);
    try testing.expect(try fallback.next());
    try testing.expect(!fallback.frame.isHardware());
    try testing.expectEqual(@as(?ffmpeg.vulkan.Picture, null), fallback.frame.vulkan());
}

test "FFmpeg takes the caller's lock around each submission to a queue" {
    if (!ffmpeg.vulkan.enabled) return error.SkipZigTest;
    const gpa = testing.allocator;

    var made = ffmpeg.vulkan.Device.create() catch |err| {
        std.debug.print("no Vulkan device ({t}), so the Vulkan test is skipped\n", .{err});
        return error.SkipZigTest;
    };
    defer made.deinit();
    var families: [ffmpeg.vulkan.max_queue_families]ffmpeg.vulkan.QueueFamily = undefined;
    var handles = made.options(&families);
    var counted: CountedLock = .init;
    handles.queue_lock = counted.queueLock();
    {
        var device: ffmpeg.vulkan.Device = try .init(gpa, handles);
        defer device.deinit();
        if (!device.canDecode(.h264)) {
            std.debug.print("the Vulkan device decodes no H.264, so the Vulkan test is skipped\n", .{});
            return error.SkipZigTest;
        }
        var hardware: Player = try .open("samples/h264_aac.mp4", .video, .{ .vulkan = &device });
        defer hardware.deinit();
        try testing.expectEqual(ffmpeg.Decoder.Acceleration.vulkan, hardware.decoder.acceleration);
        var count: usize = 0;
        while (try hardware.next()) count += 1;
        try testing.expectEqual(50, count);
    }
    // Each picture is at least one submission, and every lock was given
    // back by the time the decoder and the device are gone.
    const lock_count = counted.lock_count.load(.monotonic);
    try testing.expect(lock_count >= 50);
    try testing.expectEqual(lock_count, counted.unlock_count.load(.monotonic));
    try testing.expect(!counted.is_held.load(.monotonic));
}

test "the example of the README is the one that compiles" {
    const gpa = testing.allocator;
    const readme = try std.Io.Dir.cwd().readFileAlloc(testing.io, "README.md", gpa, .unlimited);
    defer gpa.free(readme);
    const example = try std.Io.Dir.cwd().readFileAlloc(testing.io, "examples/first_picture.zig", gpa, .unlimited);
    defer gpa.free(example);
    try testing.expect(std.mem.indexOf(u8, readme, example) != null);
}
