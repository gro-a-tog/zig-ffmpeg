//! Reads a media file: finds its streams and hands out their packets.
//!
//! FFmpeg allocates the demuxer and everything it reads with `av_malloc`.
//! The allocator a demuxer takes holds only what the bindings keep beside
//! it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const av = @import("av.zig");
const log = @import("log.zig");
const Packet = @import("Packet.zig");
const Source = @import("Source.zig");
const c = av.c;

const Demuxer = @This();

handle: *Handle,
/// What a demuxer that reads from a `Source` keeps for FFmpeg's calls.
state: ?*State,
gpa: Allocator,

pub const Handle = opaque {};
pub const State = opaque {};

pub const ReaderOptions = struct {
    /// The size of the buffer FFmpeg reads the source through. FFmpeg
    /// allocates it itself.
    buffer_len: usize = 32 * 1024,
};

/// One stream of a file, as the file describes it.
pub const Stream = struct {
    index: usize,
    codec: av.Codec,
    /// The unit that the timestamps of the stream's packets count.
    time_base: av.Rational,
    /// When the stream's first frame is shown, counted from the start of
    /// the file's own clock.
    start: ?std.Io.Duration,
    /// How long the stream plays, when the file says so for the stream.
    /// `Demuxer.duration` has the length of the whole file.
    duration: ?std.Io.Duration,
    /// The number of frames, when the file says.
    frame_count: ?u64,
    /// Bits in each second, when the file says.
    bit_rate: ?u64,
    /// The language of the stream as the file names it, mostly three
    /// letters of ISO 639-2 such as "eng". The bytes are the demuxer's.
    language: ?[]const u8,
    /// The title the file gives the stream, such as "Commentary". The
    /// bytes are the demuxer's.
    title: ?[]const u8,
    /// Whether the file marks the stream as the one of its kind to play
    /// when the user chose none.
    is_default: bool,
    /// Whether the stream is one picture that belongs to the file, such
    /// as the cover of a song, and not a video.
    is_attached_picture: bool,
    media: Media,

    pub const Media = union(av.MediaKind) {
        video: Video,
        audio: Audio,
        subtitle,
        data,
        attachment,
        unknown,
    };

    pub const Video = struct {
        width: u32,
        height: u32,
        pixel_format: av.PixelFormat,
        /// The average number of frames in each second.
        frame_rate: ?av.Rational,
        /// The width of one pixel over its height, as the stream or the
        /// container says, or null when neither does. A picture shows
        /// `width` times this wide.
        sample_aspect_ratio: ?av.Rational,
        /// The degrees to turn a decoded picture clockwise before it is
        /// shown: 0, 90, 180 or 270 for the files a phone writes.
        rotation: u16,
        color_space: av.ColorSpace,
        color_range: av.ColorRange,
    };

    pub const Audio = struct {
        sample_rate: u32,
        channel_layout: av.ChannelLayout,
        sample_format: av.SampleFormat,
    };
};

const Io = struct {
    source: Source,
    context: *c.AVIOContext,
    /// Where the next read of the source starts, in bytes from the start
    /// of the file.
    position: u64 = 0,
    /// Whether the reader of the source failed. FFmpeg turns the failure
    /// into a code of its own, and this keeps its cause.
    failed: bool = false,
};

/// Opens the file at `path`. FFmpeg opens and reads the file itself, with
/// the C library and through no `std.Io`. `openReader` reads through one.
pub fn openPath(gpa: Allocator, path: []const u8) (av.Error || Allocator.Error)!Demuxer {
    log.install();
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(path_z);
    var context: ?*c.AVFormatContext = null;
    _ = try av.check(c.avformat_open_input(&context, path_z.ptr, null, null));
    var demuxer: Demuxer = .{ .handle = av.handleOf(Handle, context.?), .state = null, .gpa = gpa };
    errdefer demuxer.deinit();
    _ = try av.check(c.avformat_find_stream_info(context, null));
    return demuxer;
}

/// Opens the file that `source` reads. The reader of `source` outlives
/// the demuxer. A reader that fails gives `error.ReadFailed`, here and in
/// every later call that reads.
pub fn openReader(gpa: Allocator, source: Source, options: ReaderOptions) (av.Error || Allocator.Error)!Demuxer {
    log.install();
    const io = try gpa.create(Io);
    errdefer gpa.destroy(io);

    const buffer: [*c]u8 = @ptrCast(c.av_malloc(options.buffer_len) orelse return error.OutOfMemory);
    const io_context = c.avio_alloc_context(
        buffer,
        @intCast(options.buffer_len),
        0,
        io,
        readCallback,
        null,
        if (source.seek != null) seekCallback else null,
    ) orelse {
        c.av_free(buffer);
        return error.OutOfMemory;
    };
    io.* = .{ .source = source, .context = io_context };
    errdefer freeIo(io);

    var context: ?*c.AVFormatContext = c.avformat_alloc_context() orelse return error.OutOfMemory;
    context.?.pb = io_context;
    // FFmpeg frees the context it was given when it cannot open the file.
    const opened = c.avformat_open_input(&context, null, null, null);
    if (opened < 0) return failure(io, opened);
    errdefer c.avformat_close_input(&context);
    const found = c.avformat_find_stream_info(context, null);
    if (found < 0) return failure(io, found);
    return .{ .handle = av.handleOf(Handle, context.?), .state = @ptrCast(io), .gpa = gpa };
}

pub fn deinit(demuxer: *Demuxer) void {
    var context: ?*c.AVFormatContext = av.raw(c.AVFormatContext, demuxer.handle);
    c.avformat_close_input(&context);
    if (demuxer.state) |state| {
        const io: *Io = @ptrCast(@alignCast(state));
        freeIo(io);
        demuxer.gpa.destroy(io);
    }
    demuxer.* = undefined;
}

/// The name FFmpeg gives the file's format, such as "matroska,webm".
pub fn formatName(demuxer: *const Demuxer) []const u8 {
    return std.mem.span(av.raw(c.AVFormatContext, demuxer.handle).iformat.*.name);
}

/// How long the file plays, when the file says or FFmpeg could work it
/// out.
pub fn duration(demuxer: *const Demuxer) ?std.Io.Duration {
    return av.duration(av.raw(c.AVFormatContext, demuxer.handle).duration, .{ .num = 1, .den = c.AV_TIME_BASE });
}

/// When the first frame of the file's earliest stream is shown, on the
/// file's own clock, which need not start at zero: a transport stream's
/// mostly does not. Null when the file does not say.
pub fn start(demuxer: *const Demuxer) ?std.Io.Duration {
    return av.duration(av.raw(c.AVFormatContext, demuxer.handle).start_time, .{ .num = 1, .den = c.AV_TIME_BASE });
}

pub fn streamCount(demuxer: *const Demuxer) usize {
    return av.raw(c.AVFormatContext, demuxer.handle).nb_streams;
}

/// Describes stream `index`. Asserts that `index` is under `streamCount`.
pub fn stream(demuxer: *const Demuxer, index: usize) Stream {
    const context = av.raw(c.AVFormatContext, demuxer.handle);
    std.debug.assert(index < context.nb_streams);
    const st: *c.AVStream = context.streams[index];
    const par: *c.AVCodecParameters = st.codecpar;
    return .{
        .index = index,
        .codec = @fromBackingInt(@intCast(par.codec_id)),
        .time_base = .{ .numerator = st.time_base.num, .denominator = st.time_base.den },
        .start = av.duration(st.start_time, st.time_base),
        .duration = av.duration(st.duration, st.time_base),
        .frame_count = if (st.nb_frames > 0) @intCast(st.nb_frames) else null,
        .bit_rate = if (par.bit_rate > 0) @intCast(par.bit_rate) else null,
        .language = tag(st.metadata, "language"),
        .title = tag(st.metadata, "title"),
        .is_default = (st.disposition & c.AV_DISPOSITION_DEFAULT) != 0,
        .is_attached_picture = (st.disposition & c.AV_DISPOSITION_ATTACHED_PIC) != 0,
        .media = switch (av.mediaKind(par.codec_type)) {
            .video => .{ .video = .{
                .width = @intCast(par.width),
                .height = @intCast(par.height),
                .pixel_format = @fromBackingInt(par.format),
                .frame_rate = av.rational(st.avg_frame_rate) orelse av.rational(st.r_frame_rate),
                .sample_aspect_ratio = av.rational(c.av_guess_sample_aspect_ratio(context, st, null)),
                .rotation = rotation(par),
                .color_space = @fromBackingInt(@intCast(par.color_space)),
                .color_range = @fromBackingInt(@intCast(par.color_range)),
            } },
            .audio => .{ .audio = .{
                .sample_rate = @intCast(par.sample_rate),
                .channel_layout = av.channelLayout(par.ch_layout),
                .sample_format = @fromBackingInt(par.format),
            } },
            .subtitle => .subtitle,
            .data => .data,
            .attachment => .attachment,
            .unknown => .unknown,
        },
    };
}

/// The index of the stream of `kind` that a player shows when the user
/// chose none, or null when the file has no stream of that kind.
pub fn bestStream(demuxer: *const Demuxer, kind: av.MediaKind) ?usize {
    const media_type: c_int = switch (kind) {
        .video => c.AVMEDIA_TYPE_VIDEO,
        .audio => c.AVMEDIA_TYPE_AUDIO,
        .subtitle => c.AVMEDIA_TYPE_SUBTITLE,
        .data => c.AVMEDIA_TYPE_DATA,
        .attachment => c.AVMEDIA_TYPE_ATTACHMENT,
        .unknown => return null,
    };
    const index = c.av_find_best_stream(av.raw(c.AVFormatContext, demuxer.handle), media_type, -1, -1, null, 0);
    return if (index < 0) null else @intCast(index);
}

/// Reads the next packet of the file into `packet`, whichever stream it
/// belongs to. Returns false at the end of the file, with `packet` empty.
pub fn readPacket(demuxer: *Demuxer, packet: *Packet) av.Error!bool {
    packet.clear();
    const context = av.raw(c.AVFormatContext, demuxer.handle);
    const code = c.av_read_frame(context, av.raw(c.AVPacket, packet.handle));
    if (code >= 0) return true;
    if (demuxer.state) |state| {
        const io: *Io = @ptrCast(@alignCast(state));
        if (io.failed) return error.ReadFailed;
    }
    if (code != av.eof) return failed(code);
    // FFmpeg also ends a file whose reads failed, and keeps the failure
    // beside the file.
    if (context.pb != null and context.pb.*.@"error" < 0 and context.pb.*.@"error" != av.eof)
        return failed(context.pb.*.@"error");
    return false;
}

pub const SeekOptions = struct {
    /// Which key frame the seek lands on, measured against the time asked
    /// for.
    landing: enum { before, after } = .before,
};

/// Moves to a key frame near `time`, which counts from the start of the
/// file, so that the next packet read is that frame's. Every decoder of
/// the file needs `Decoder.flush` before it takes the packet.
pub fn seek(demuxer: *Demuxer, time: std.Io.Duration, options: SeekOptions) av.Error!void {
    const context = av.raw(c.AVFormatContext, demuxer.handle);
    const microseconds: i64 = @intCast(@divFloor(time.nanoseconds, std.time.ns_per_us));
    const file_start: i64 = if (context.start_time == av.no_timestamp) 0 else context.start_time;
    const target = microseconds + file_start;
    const code = switch (options.landing) {
        .before => c.avformat_seek_file(context, -1, std.math.minInt(i64), target, target, 0),
        .after => c.avformat_seek_file(context, -1, target, target, std.math.maxInt(i64), 0),
    };
    if (code < 0) {
        if (demuxer.state) |state| {
            const io: *Io = @ptrCast(@alignCast(state));
            if (io.failed) return error.ReadFailed;
        }
        return failed(code);
    }
}

fn failed(code: c_int) av.Error {
    _ = av.check(code) catch |err| return err;
    unreachable;
}

/// The error of a call that read through `io` and returned `code`.
fn failure(io: *const Io, code: c_int) av.Error {
    return if (io.failed) error.ReadFailed else failed(code);
}

fn freeIo(io: *Io) void {
    // FFmpeg may have replaced the buffer the context was made with.
    c.av_freep(@ptrCast(&io.context.buffer));
    var context: ?*c.AVIOContext = io.context;
    c.avio_context_free(&context);
}

/// The value of `key` in `dictionary`, or null when it is absent or
/// empty.
fn tag(dictionary: ?*c.AVDictionary, key: [*:0]const u8) ?[]const u8 {
    const entry: *const c.AVDictionaryEntry = c.av_dict_get(dictionary, key, null, 0) orelse return null;
    const value = std.mem.span(@as([*:0]const u8, entry.value));
    return if (value.len == 0) null else value;
}

fn rotation(par: *const c.AVCodecParameters) u16 {
    const side_data = c.av_packet_side_data_get(
        par.coded_side_data,
        par.nb_coded_side_data,
        c.AV_PKT_DATA_DISPLAYMATRIX,
    );
    if (side_data == null or side_data.*.size < 9 * @sizeOf(i32)) return 0;
    const matrix: [*]const i32 = @ptrCast(@alignCast(side_data.*.data));
    // The matrix turns the picture counterclockwise by the angle FFmpeg
    // reads from it.
    const degrees = -c.av_display_rotation_get(matrix);
    if (std.math.isNan(degrees)) return 0;
    return @intCast(@mod(@as(i32, @intFromFloat(@round(degrees))), 360));
}

fn readCallback(state: ?*anyopaque, buffer: [*c]u8, len: c_int) callconv(.c) c_int {
    const io: *Io = @ptrCast(@alignCast(state.?));
    const count = io.source.reader.readSliceShort(buffer[0..@intCast(len)]) catch {
        io.failed = true;
        return av.posix(.IO);
    };
    if (count == 0) return av.eof;
    io.position += count;
    return @intCast(count);
}

fn seekCallback(state: ?*anyopaque, offset: i64, whence: c_int) callconv(.c) i64 {
    const io: *Io = @ptrCast(@alignCast(state.?));
    const source_seek = io.source.seek.?;
    if ((whence & c.AVSEEK_SIZE) != 0)
        return if (source_seek.size) |size| @intCast(size) else av.posix(.NOSYS);
    const base: i64 = switch (whence & ~@as(c_int, c.AVSEEK_FORCE)) {
        c.SEEK_SET => 0,
        c.SEEK_CUR => @intCast(io.position),
        c.SEEK_END => if (source_seek.size) |size| @intCast(size) else return av.posix(.NOSYS),
        else => return av.posix(.INVAL),
    };
    const target = base + offset;
    if (target < 0) return av.posix(.INVAL);
    source_seek.seekToFn(io.source.reader, @intCast(target)) catch return av.posix(.IO);
    io.position = @intCast(target);
    return target;
}
