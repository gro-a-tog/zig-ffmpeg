//! Converts decoded audio to interleaved 32-bit floats at a rate the
//! caller names, into buffers of the caller's, through libswresample.
//!
//! FFmpeg allocates the state of a conversion itself, with `av_malloc`,
//! at the first frame and again when the frames change rate, format or
//! channels. A conversion of frames that stay the same allocates nothing
//! as long as each call's buffer holds what `outputBound` says.

const std = @import("std");
const av = @import("av.zig");
const Frame = @import("Frame.zig");
const c = av.c;

const Resampler = @This();

handle: ?*Handle,
sample_rate: u32,
channel_count: ?u16,
/// What the frames looked like when the conversion was set up.
input: ?Input,

pub const Handle = opaque {};

pub const Options = struct {
    /// The samples of the output in each second.
    sample_rate: u32,
    /// The channels of the output, in FFmpeg's default layout for that
    /// many. Null keeps the channels of the frames.
    channel_count: ?u16 = null,
};

const Input = struct {
    sample_rate: u32,
    sample_format: av.SampleFormat,
    channel_layout: av.ChannelLayout,
};

pub fn init(options: Options) Resampler {
    return .{
        .handle = null,
        .sample_rate = options.sample_rate,
        .channel_count = options.channel_count,
        .input = null,
    };
}

pub fn deinit(resampler: *Resampler) void {
    var context: ?*c.SwrContext = if (resampler.handle) |handle| av.raw(c.SwrContext, handle) else null;
    c.swr_free(&context);
    resampler.* = undefined;
}

/// The channels of the output for `frame`.
pub fn outputChannelCount(resampler: *const Resampler, frame: *const Frame) u16 {
    return resampler.channel_count orelse frame.channelLayout().count;
}

/// The most samples for each channel that `convert` writes for `frame`.
/// A buffer of this many times `outputChannelCount` floats takes the
/// whole frame.
pub fn outputBound(resampler: *const Resampler, frame: *const Frame) usize {
    const source = av.raw(c.AVFrame, frame.handle);
    if (resampler.handle) |handle| {
        if (resampler.input) |input| {
            if (matches(input, frame)) {
                const bound = c.swr_get_out_samples(av.raw(c.SwrContext, handle), source.nb_samples);
                if (bound >= 0) return @intCast(bound);
            }
        }
    }
    // Before the first frame, the samples at the new rate and room for
    // what the filter holds back.
    const samples: u64 = @intCast(source.nb_samples);
    const rate: u64 = @intCast(@max(source.sample_rate, 1));
    return @intCast(samples * resampler.sample_rate / rate + 256);
}

/// Converts `frame` into `out`, whose samples go channel after channel
/// for each moment, and returns how many samples it wrote for each
/// channel. When `out` is too short for the frame, FFmpeg keeps the rest
/// and `drain` hands it out.
///
/// A frame of another rate, format or layout than the one before starts a
/// new conversion and drops what the last one held back.
pub fn convert(resampler: *Resampler, frame: *const Frame, out: []f32) av.Error!usize {
    const source = av.raw(c.AVFrame, frame.handle);
    if (source.nb_samples <= 0) return error.InvalidArgument;
    if (resampler.handle == null or resampler.input == null or !matches(resampler.input.?, frame))
        try resampler.configure(frame);
    const channel_count = resampler.outputChannelCount(frame);
    var planes: [1][*c]u8 = .{@ptrCast(out.ptr)};
    const written = try av.check(c.swr_convert(
        av.raw(c.SwrContext, resampler.handle.?),
        &planes,
        @intCast(out.len / channel_count),
        @ptrCast(source.extended_data),
        source.nb_samples,
    ));
    return @intCast(written);
}

/// Writes samples that FFmpeg held back, at the end of a stream or after
/// a `convert` whose buffer was too short, and returns how many it wrote
/// for each channel. Zero means that none are left.
pub fn drain(resampler: *Resampler, out: []f32) av.Error!usize {
    const handle = resampler.handle orelse return 0;
    const input = resampler.input orelse return 0;
    const channel_count = resampler.channel_count orelse input.channel_layout.count;
    var planes: [1][*c]u8 = .{@ptrCast(out.ptr)};
    const written = try av.check(c.swr_convert(
        av.raw(c.SwrContext, handle),
        &planes,
        @intCast(out.len / channel_count),
        null,
        0,
    ));
    return @intCast(written);
}

fn matches(input: Input, frame: *const Frame) bool {
    const layout = frame.channelLayout();
    return input.sample_rate == frame.sampleRate() and
        input.sample_format == frame.sampleFormat() and
        input.channel_layout.count == layout.count and
        input.channel_layout.mask == layout.mask;
}

fn configure(resampler: *Resampler, frame: *const Frame) av.Error!void {
    const source = av.raw(c.AVFrame, frame.handle);
    var context: ?*c.SwrContext = if (resampler.handle) |handle| av.raw(c.SwrContext, handle) else null;
    c.swr_free(&context);
    resampler.handle = null;
    resampler.input = null;

    var out_layout: c.AVChannelLayout = std.mem.zeroes(c.AVChannelLayout);
    defer c.av_channel_layout_uninit(&out_layout);
    if (resampler.channel_count) |count| {
        c.av_channel_layout_default(&out_layout, count);
    } else {
        _ = try av.check(c.av_channel_layout_copy(&out_layout, &source.ch_layout));
    }
    _ = try av.check(c.swr_alloc_set_opts2(
        &context,
        &out_layout,
        c.AV_SAMPLE_FMT_FLT,
        @intCast(resampler.sample_rate),
        &source.ch_layout,
        source.format,
        source.sample_rate,
        0,
        null,
    ));
    errdefer c.swr_free(&context);
    _ = try av.check(c.swr_init(context));
    resampler.handle = av.handleOf(Handle, context.?);
    resampler.input = .{
        .sample_rate = frame.sampleRate(),
        .sample_format = frame.sampleFormat(),
        .channel_layout = frame.channelLayout(),
    };
}
