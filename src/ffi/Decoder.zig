//! Decodes the packets of one stream into frames.
//!
//! FFmpeg allocates the decoder, its threads and its frames itself, with
//! `av_malloc`, so no allocator is passed.

const std = @import("std");
const av = @import("av.zig");
const log = @import("log.zig");
const Demuxer = @import("Demuxer.zig");
const Frame = @import("Frame.zig");
const Packet = @import("Packet.zig");
const vulkan = @import("vulkan.zig");
const c = av.c;

const Decoder = @This();

handle: *Handle,
/// What `init` chose to decode with. A stream that the GPU turns down
/// once it sees the first packet, such as a profile it does not decode,
/// still comes out of FFmpeg's software decoder, and `Frame.isHardware`
/// says which made each frame.
acceleration: Acceleration,
time_base: av.Rational,
/// The timestamp that the times of the frames count from, in units of
/// `time_base`: that of the stream's first frame, or of the file's.
start: i64,

pub const Handle = opaque {};

pub const Acceleration = enum { software, vulkan };

pub const Options = struct {
    /// The threads the decoder may start. Null leaves the number to
    /// FFmpeg, which starts one for each core.
    thread_count: ?u32 = null,
    /// Decodes on this device when it has a decoder for the stream's
    /// codec, and in software when it has none. The device outlives the
    /// decoder.
    vulkan: ?*const vulkan.Device = null,
    /// What the times of the frames count from.
    origin: Origin = .stream,
};

pub const Origin = enum {
    /// The first frame of the stream, which then has the time zero.
    stream,
    /// The start of the file, `Demuxer.start`, as `Demuxer.seek` counts.
    /// The streams of a file then share one clock: sound that starts half
    /// a second after the pictures has its first frame at half a second.
    file,
};

/// Opens a decoder for stream `stream_index` of `demuxer`. Asserts that
/// the index is under `Demuxer.streamCount`.
pub fn init(demuxer: *const Demuxer, stream_index: usize, options: Options) av.Error!Decoder {
    log.install();
    const format = av.raw(c.AVFormatContext, demuxer.handle);
    std.debug.assert(stream_index < format.nb_streams);
    const stream: *c.AVStream = format.streams[stream_index];
    const parameters: *c.AVCodecParameters = stream.codecpar;

    var acceleration: Acceleration = .software;
    var codec: ?*const c.AVCodec = null;
    if (options.vulkan) |device| {
        if (device.canDecode(@fromBackingInt(@intCast(parameters.codec_id)))) {
            codec = findVulkanDecoder(parameters.codec_id);
            if (codec != null) acceleration = .vulkan;
        }
    }
    if (codec == null) codec = c.avcodec_find_decoder(parameters.codec_id);
    if (codec == null) return error.DecoderNotFound;

    var context: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
    errdefer c.avcodec_free_context(&context);
    _ = try av.check(c.avcodec_parameters_to_context(context, parameters));
    context.?.pkt_timebase = stream.time_base;
    // FFmpeg takes zero as one thread for each core.
    context.?.thread_count = if (options.thread_count) |count| @intCast(count) else 0;
    if (acceleration == .vulkan) {
        context.?.hw_device_ctx = c.av_buffer_ref(vulkan.reference(options.vulkan.?)) orelse
            return error.OutOfMemory;
    }
    _ = try av.check(c.avcodec_open2(context, codec, null));

    return .{
        .handle = av.handleOf(Handle, context.?),
        .acceleration = acceleration,
        .time_base = .{ .numerator = stream.time_base.num, .denominator = stream.time_base.den },
        .start = switch (options.origin) {
            .stream => if (stream.start_time == av.no_timestamp) 0 else stream.start_time,
            .file => if (format.start_time == av.no_timestamp) 0 else c.av_rescale_q(format.start_time, .{ .num = 1, .den = c.AV_TIME_BASE }, stream.time_base),
        },
    };
}

pub fn deinit(decoder: *Decoder) void {
    var context: ?*c.AVCodecContext = av.raw(c.AVCodecContext, decoder.handle);
    c.avcodec_free_context(&context);
    decoder.* = undefined;
}

/// The name of FFmpeg's decoder, such as "h264" or "libdav1d".
pub fn name(decoder: *const Decoder) []const u8 {
    return std.mem.span(av.raw(c.AVCodecContext, decoder.handle).codec.*.name);
}

/// Gives the decoder the next packet of its stream. Receive frames until
/// `receive` returns false before the next packet, or this returns
/// `error.FramesPending` and takes nothing.
pub fn send(decoder: *Decoder, packet: *const Packet) av.Error!void {
    const code = c.avcodec_send_packet(av.raw(c.AVCodecContext, decoder.handle), av.raw(c.AVPacket, packet.handle));
    // FFmpeg answers so to a packet after `sendEnd` without a `flush`.
    if (code == av.eof) return error.InvalidArgument;
    _ = try av.check(code);
}

/// Tells the decoder that its stream has ended, so that `receive` hands
/// out the frames it still holds.
pub fn sendEnd(decoder: *Decoder) av.Error!void {
    const code = c.avcodec_send_packet(av.raw(c.AVCodecContext, decoder.handle), null);
    if (code == av.eof) return;
    _ = try av.check(code);
}

/// Fills `frame` with the next decoded frame and sets its time. Returns
/// false when the decoder needs another packet first, and after
/// `sendEnd` when it has no frame left.
pub fn receive(decoder: *Decoder, frame: *Frame) av.Error!bool {
    frame.clear();
    const pointer = av.raw(c.AVFrame, frame.handle);
    const code = c.avcodec_receive_frame(av.raw(c.AVCodecContext, decoder.handle), pointer);
    if (code == av.again or code == av.eof) return false;
    _ = try av.check(code);
    frame.time = if (pointer.best_effort_timestamp == av.no_timestamp) null else av.duration(
        pointer.best_effort_timestamp - decoder.start,
        .{ .num = decoder.time_base.numerator, .den = decoder.time_base.denominator },
    );
    return true;
}

/// Drops what the decoder holds, after `Demuxer.seek` and before the
/// first packet from the new place.
pub fn flush(decoder: *Decoder) void {
    c.avcodec_flush_buffers(av.raw(c.AVCodecContext, decoder.handle));
}

/// FFmpeg's decoder of `id` that can decode on a Vulkan device. FFmpeg
/// lists dav1d before its own AV1 decoder, and only its own can.
fn findVulkanDecoder(id: c_uint) ?*const c.AVCodec {
    var iterator: ?*anyopaque = null;
    while (@as(?*const c.AVCodec, c.av_codec_iterate(&iterator))) |codec| {
        if (c.av_codec_is_decoder(codec) == 0 or codec.id != id) continue;
        var index: c_int = 0;
        while (@as(?*const c.AVCodecHWConfig, c.avcodec_get_hw_config(codec, index))) |config| : (index += 1) {
            if (config.pix_fmt == c.AV_PIX_FMT_VULKAN and
                (config.methods & c.AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX) != 0) return codec;
        }
    }
    return null;
}
