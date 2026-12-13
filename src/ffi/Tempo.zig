//! Plays sound faster or slower at the pitch it has, through the filter
//! `atempo` of libavfilter.
//!
//! A `Tempo` takes interleaved 32-bit floats, as a `Resampler` writes
//! them, and gives interleaved floats at the same sample rate and with
//! the same channels: half as many at a rate of 2, and twice as many at a
//! rate of a half. `write` hands samples in, `read` takes out what the
//! filter has ready, and `finish` ends the sound, after which `read`
//! gives what the filter held back.
//!
//! The filter holds back a few hundredths of a second of sound, which it
//! needs to join one stretch of a wave to the next. Sound that jumps to
//! another place of its file starts a new `Tempo`, since what the old one
//! holds is sound of the place left.
//!
//! FFmpeg allocates the filters with `av_malloc` at `init`, and a buffer
//! for the samples of each `write` and of each run that `read` takes from
//! the filter.

const std = @import("std");
const av = @import("av.zig");
const c = av.c;

const Tempo = @This();

graph: *Graph,
source: *Filter,
stretch: *Filter,
sink: *Filter,
/// The frame that carries the samples of a `write` to the filter.
input: *Run,
/// The frame that `read` took from the filter last, and how many of its
/// moments a caller has had.
output: *Run,
taken: usize,
sample_rate: u32,
channel_count: u16,

pub const Graph = opaque {};
pub const Filter = opaque {};
pub const Run = opaque {};

/// The slowest and the fastest that `atempo` plays, `YAE_ATEMPO_MIN` and
/// `YAE_ATEMPO_MAX` of FFmpeg's `libavfilter/af_atempo.c`, which no
/// header gives.
pub const min_rate: f32 = 0.5;
pub const max_rate: f32 = 100;

pub const Options = struct {
    /// The samples of the sound in each second.
    sample_rate: u32,
    /// The channels of the sound, in FFmpeg's default layout for that
    /// many.
    channel_count: u16,
    /// The seconds of sound that play in each second, from `min_rate` to
    /// `max_rate`.
    rate: f32 = 1,
};

pub fn init(options: Options) av.Error!Tempo {
    if (options.sample_rate == 0 or options.channel_count == 0) return error.InvalidArgument;
    if (!isPlayable(options.rate)) return error.InvalidArgument;

    var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return error.OutOfMemory;
    errdefer c.avfilter_graph_free(&graph);

    var buffer: [128]u8 = undefined;
    const source = try create(graph.?, "abuffer", std.fmt.bufPrintSentinel(
        &buffer,
        "sample_rate={d}:sample_fmt=flt:channel_layout={d}c:time_base=1/{d}",
        .{ options.sample_rate, options.channel_count, options.sample_rate },
        0,
    ) catch unreachable);
    const stretch = try create(graph.?, "atempo", std.fmt.bufPrintSentinel(&buffer, "tempo={d}", .{options.rate}, 0) catch unreachable);
    const sink = try create(graph.?, "abuffersink", null);
    _ = try av.check(c.avfilter_link(source, 0, stretch, 0));
    _ = try av.check(c.avfilter_link(stretch, 0, sink, 0));
    _ = try av.check(c.avfilter_graph_config(graph, null));

    var input: ?*c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    errdefer c.av_frame_free(&input);
    const output = c.av_frame_alloc() orelse return error.OutOfMemory;

    return .{
        .graph = av.handleOf(Graph, graph.?),
        .source = av.handleOf(Filter, source),
        .stretch = av.handleOf(Filter, stretch),
        .sink = av.handleOf(Filter, sink),
        .input = av.handleOf(Run, input.?),
        .output = av.handleOf(Run, output),
        .taken = 0,
        .sample_rate = options.sample_rate,
        .channel_count = options.channel_count,
    };
}

pub fn deinit(tempo: *Tempo) void {
    var input: ?*c.AVFrame = av.raw(c.AVFrame, tempo.input);
    c.av_frame_free(&input);
    var output: ?*c.AVFrame = av.raw(c.AVFrame, tempo.output);
    c.av_frame_free(&output);
    var graph: ?*c.AVFilterGraph = av.raw(c.AVFilterGraph, tempo.graph);
    c.avfilter_graph_free(&graph);
    tempo.* = undefined;
}

/// Whether `rate` is one that the filter plays.
pub fn isPlayable(rate: f32) bool {
    return rate >= min_rate and rate <= max_rate;
}

/// Plays what is written from here on at `rate`. What the filter holds
/// of the sound written before comes out at the rate it had.
pub fn setRate(tempo: *Tempo, rate: f32) av.Error!void {
    if (!isPlayable(rate)) return error.InvalidArgument;
    var buffer: [32]u8 = undefined;
    const value = std.fmt.bufPrintSentinel(&buffer, "{d}", .{rate}, 0) catch unreachable;
    _ = try av.check(c.avfilter_process_command(av.raw(c.AVFilterContext, tempo.stretch), "tempo", value, null, 0, 0));
}

/// Hands `samples` to the filter, which go channel after channel for
/// each moment. `read` then gives what the filter makes of them.
pub fn write(tempo: *Tempo, samples: []const f32) av.Error!void {
    const moments = samples.len / tempo.channel_count;
    if (moments == 0) return;
    const frame = av.raw(c.AVFrame, tempo.input);
    // The filter takes the frame's buffer and leaves the frame empty, so
    // each write starts from an empty one, also after a failure.
    c.av_frame_unref(frame);
    frame.format = c.AV_SAMPLE_FMT_FLT;
    frame.sample_rate = @intCast(tempo.sample_rate);
    frame.nb_samples = @intCast(moments);
    c.av_channel_layout_default(&frame.ch_layout, tempo.channel_count);
    _ = try av.check(c.av_frame_get_buffer(frame, 0));
    const into: [*]f32 = @ptrCast(@alignCast(frame.data[0]));
    @memcpy(into[0 .. moments * tempo.channel_count], samples[0 .. moments * tempo.channel_count]);
    _ = try av.check(c.av_buffersrc_add_frame(av.raw(c.AVFilterContext, tempo.source), frame));
}

/// Ends the sound. `read` then gives what the filter held back, and the
/// filter takes nothing more.
pub fn finish(tempo: *Tempo) av.Error!void {
    _ = try av.check(c.av_buffersrc_add_frame(av.raw(c.AVFilterContext, tempo.source), null));
}

/// Copies sound that the filter has ready into `out`, channel after
/// channel for each moment, and returns how many samples it wrote for
/// each channel. Zero means that the filter has none ready: it waits for
/// more to be written, or the sound is finished and all of it was read.
pub fn read(tempo: *Tempo, out: []f32) av.Error!usize {
    const frame = av.raw(c.AVFrame, tempo.output);
    const channel_count: usize = tempo.channel_count;
    const room = out.len / channel_count;
    var written: usize = 0;
    while (written < room) {
        const held: usize = @intCast(frame.nb_samples);
        if (tempo.taken == held) {
            c.av_frame_unref(frame);
            tempo.taken = 0;
            const code = c.av_buffersink_get_frame(av.raw(c.AVFilterContext, tempo.sink), frame);
            if (code == av.again or code == av.eof) break;
            _ = try av.check(code);
            // The source gives floats and `atempo` takes them, so no
            // filter between them converts.
            if (frame.format != c.AV_SAMPLE_FMT_FLT or frame.ch_layout.nb_channels != tempo.channel_count) return error.Bug;
            continue;
        }
        const count = @min(held - tempo.taken, room - written);
        const from: [*]const f32 = @ptrCast(@alignCast(frame.data[0]));
        @memcpy(
            out[written * channel_count ..][0 .. count * channel_count],
            from[tempo.taken * channel_count ..][0 .. count * channel_count],
        );
        tempo.taken += count;
        written += count;
    }
    return written;
}

/// Makes the filter `name` in `graph` from its options written as text.
fn create(graph: *c.AVFilterGraph, name: [*:0]const u8, options: ?[*:0]const u8) av.Error!*c.AVFilterContext {
    // A build of FFmpeg without the filter has no sound at another rate.
    const filter = c.avfilter_get_by_name(name) orelse return error.Unsupported;
    var context: ?*c.AVFilterContext = null;
    _ = try av.check(c.avfilter_graph_create_filter(&context, filter, name, options, null, graph));
    return context.?;
}
