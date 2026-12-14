//! A decoded frame: one picture of a video stream, or a run of samples of
//! an audio stream, as `Decoder.receive` fills it.
//!
//! FFmpeg allocates the frame and its buffers itself, with `av_malloc`
//! and from the pools of its decoders, so no allocator is passed.

const std = @import("std");
const build_options = @import("build_options");
const av = @import("av.zig");
const vulkan_frames = @import("vulkan.zig");
const c = av.c;

const Frame = @This();

handle: *Handle,
/// When the frame is shown, counted from the start of its stream.
/// `Decoder.receive` sets it, to null when the stream gives the frame no
/// time.
time: ?std.Io.Duration = null,

pub const Handle = opaque {};

/// One plane of a picture in memory.
pub const Plane = struct {
    /// The rows of the plane, each `stride` bytes after the one before.
    data: []const u8,
    stride: usize,
    /// The bytes of a row that hold pixels. The rest of a stride is
    /// padding.
    row_len: usize,
    rows: usize,

    /// The pixels of row `y`, without the padding.
    pub fn row(p: Plane, y: usize) []const u8 {
        return p.data[y * p.stride ..][0..p.row_len];
    }
};

pub fn init() error{OutOfMemory}!Frame {
    const frame = c.av_frame_alloc() orelse return error.OutOfMemory;
    return .{ .handle = av.handleOf(Handle, frame) };
}

pub fn deinit(frame: *Frame) void {
    var pointer: ?*c.AVFrame = av.raw(c.AVFrame, frame.handle);
    c.av_frame_free(&pointer);
    frame.* = undefined;
}

/// Gives the buffers back and leaves the frame empty. `Decoder.receive`
/// does this itself before it fills a frame.
pub fn clear(frame: *Frame) void {
    c.av_frame_unref(av.raw(c.AVFrame, frame.handle));
    frame.time = null;
}

/// The width of a picture in pixels, and zero for audio.
pub fn width(frame: *const Frame) u32 {
    return @intCast(av.raw(c.AVFrame, frame.handle).width);
}

/// The height of a picture in pixels, and zero for audio.
pub fn height(frame: *const Frame) u32 {
    return @intCast(av.raw(c.AVFrame, frame.handle).height);
}

/// The layout of a picture's pixels. Asserts that the frame is a picture.
pub fn pixelFormat(frame: *const Frame) av.PixelFormat {
    const pointer = av.raw(c.AVFrame, frame.handle);
    std.debug.assert(pointer.width > 0);
    return @fromBackingInt(pointer.format);
}

/// Whether the picture is on a GPU and has no planes in memory.
pub fn isHardware(frame: *const Frame) bool {
    return av.raw(c.AVFrame, frame.handle).hw_frames_ctx != null;
}

/// The number of planes of a picture in memory, and zero for a picture
/// on a GPU.
pub fn planeCount(frame: *const Frame) usize {
    if (frame.isHardware()) return 0;
    const count = c.av_pix_fmt_count_planes(av.raw(c.AVFrame, frame.handle).format);
    return if (count < 0) 0 else @intCast(count);
}

/// Plane `index` of a picture in memory. The bytes stay valid until the
/// frame is cleared, filled again or freed. Asserts that `index` is under
/// `planeCount`.
pub fn plane(frame: *const Frame, index: usize) Plane {
    const pointer = av.raw(c.AVFrame, frame.handle);
    std.debug.assert(index < frame.planeCount());
    // A decoder gives rows from the top, so no stride is negative.
    var strides: [4]isize = @splat(0);
    for (&strides, pointer.linesize[0..4]) |*stride, linesize| stride.* = linesize;
    var sizes: [4]usize = @splat(0);
    const filled = c.av_image_fill_plane_sizes(&sizes, pointer.format, pointer.height, &strides);
    std.debug.assert(filled >= 0);
    const stride: usize = @intCast(strides[index]);
    const row_len = c.av_image_get_linesize(pointer.format, pointer.width, @intCast(index));
    return .{
        .data = pointer.data[index][0..sizes[index]],
        .stride = stride,
        .row_len = @intCast(row_len),
        .rows = if (stride == 0) 0 else sizes[index] / stride,
    };
}

pub fn colorSpace(frame: *const Frame) av.ColorSpace {
    return @fromBackingInt(@intCast(av.raw(c.AVFrame, frame.handle).colorspace));
}

pub fn colorRange(frame: *const Frame) av.ColorRange {
    return @fromBackingInt(@intCast(av.raw(c.AVFrame, frame.handle).color_range));
}

/// The curve between the picture's numbers and light.
pub fn colorTransfer(frame: *const Frame) av.ColorTransfer {
    return @fromBackingInt(@intCast(av.raw(c.AVFrame, frame.handle).color_trc));
}

pub fn colorPrimaries(frame: *const Frame) av.ColorPrimaries {
    return @fromBackingInt(@intCast(av.raw(c.AVFrame, frame.handle).color_primaries));
}

/// Where the picture's samples of colour differences lie among its luma.
pub fn chromaLocation(frame: *const Frame) av.ChromaLocation {
    return @fromBackingInt(@intCast(av.raw(c.AVFrame, frame.handle).chroma_location));
}

/// The width of one pixel of the picture over its height, or null when
/// the decoder does not know it. `Demuxer.Stream.Video` has the one the
/// file says, which a container may know where its stream does not.
pub fn sampleAspectRatio(frame: *const Frame) ?av.Rational {
    return av.rational(av.raw(c.AVFrame, frame.handle).sample_aspect_ratio);
}

/// Whether the picture is two fields, of the odd and of the even rows,
/// taken at two moments.
pub fn isInterlaced(frame: *const Frame) bool {
    return (av.raw(c.AVFrame, frame.handle).flags & c.AV_FRAME_FLAG_INTERLACED) != 0;
}

/// Whether the decoder found faults in the data of the frame and made
/// what it could of it.
pub fn isCorrupt(frame: *const Frame) bool {
    const pointer = av.raw(c.AVFrame, frame.handle);
    return (pointer.flags & c.AV_FRAME_FLAG_CORRUPT) != 0 or pointer.decode_error_flags != 0;
}

/// Whether the frame decodes without any frame before it.
pub fn isKey(frame: *const Frame) bool {
    return (av.raw(c.AVFrame, frame.handle).flags & c.AV_FRAME_FLAG_KEY) != 0;
}

/// The number of samples of each channel of an audio frame, and zero for
/// a picture.
pub fn sampleCount(frame: *const Frame) usize {
    return @intCast(av.raw(c.AVFrame, frame.handle).nb_samples);
}

/// The samples of an audio frame in each second.
pub fn sampleRate(frame: *const Frame) u32 {
    return @intCast(av.raw(c.AVFrame, frame.handle).sample_rate);
}

/// How an audio frame stores its samples. Asserts that the frame is audio.
pub fn sampleFormat(frame: *const Frame) av.SampleFormat {
    const pointer = av.raw(c.AVFrame, frame.handle);
    std.debug.assert(pointer.nb_samples > 0);
    return @fromBackingInt(pointer.format);
}

/// The planes of an audio frame: one for each channel when the sample
/// format keeps the channels apart, and one for all of them otherwise.
pub fn samplePlaneCount(frame: *const Frame) usize {
    const pointer = av.raw(c.AVFrame, frame.handle);
    if (pointer.nb_samples <= 0) return 0;
    return if (c.av_sample_fmt_is_planar(pointer.format) != 0) @intCast(pointer.ch_layout.nb_channels) else 1;
}

/// The samples of plane `index` of an audio frame as the decoder made
/// them, in the frame's sample format and the byte order of the machine.
/// `Resampler` converts them. Asserts that `index` is under
/// `samplePlaneCount`.
pub fn samplePlane(frame: *const Frame, index: usize) []const u8 {
    const pointer = av.raw(c.AVFrame, frame.handle);
    const plane_count = frame.samplePlaneCount();
    std.debug.assert(index < plane_count);
    const sample_len: usize = @intCast(c.av_get_bytes_per_sample(pointer.format));
    const channels: usize = if (plane_count == 1) @intCast(pointer.ch_layout.nb_channels) else 1;
    const len = @as(usize, @intCast(pointer.nb_samples)) * sample_len * channels;
    return pointer.extended_data[index][0..len];
}

pub fn channelLayout(frame: *const Frame) av.ChannelLayout {
    return av.channelLayout(av.raw(c.AVFrame, frame.handle).ch_layout);
}

/// Copies a picture on a GPU into memory, into `into`, in the format the
/// GPU holds it in, such as NV12. FFmpeg allocates the planes of `into`.
pub fn download(frame: *const Frame, into: *Frame) av.Error!void {
    into.clear();
    const source = av.raw(c.AVFrame, frame.handle);
    const target = av.raw(c.AVFrame, into.handle);
    _ = try av.check(c.av_hwframe_transfer_data(target, source, 0));
    _ = try av.check(c.av_frame_copy_props(target, source));
    into.time = frame.time;
}

/// The images of a picture that Vulkan holds, or null for every other
/// frame.
pub fn vulkan(frame: *const Frame) ?vulkan_frames.Picture {
    if (!build_options.vulkan) return null;
    return vulkan_frames.pictureOf(frame.handle);
}
