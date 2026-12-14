//! What the wrappers of this directory share: the translated headers, the
//! error set that FFmpeg's codes map to, and the plain values that cross
//! the bindings. Nothing outside this directory imports this file, so its
//! functions that take or return FFmpeg's own types reach no caller.

const std = @import("std");

pub const c = @import("c");

const log = std.log.scoped(.ffmpeg);

/// What FFmpeg reports through its codes. Every function of the bindings
/// that can fail returns one of these, and a code that has no name here
/// comes out as `error.Unexpected` after the bindings log it.
pub const Error = error{
    /// FFmpeg could not allocate. It allocates with `av_malloc`, not with
    /// an allocator of the caller.
    OutOfMemory,
    FileNotFound,
    AccessDenied,
    /// The operating system failed a read or a seek of a file that FFmpeg
    /// opened by its path.
    InputOutput,
    /// The `std.Io.Reader` of a `Source` failed.
    ReadFailed,
    /// The file or the stream holds data that its format does not allow.
    InvalidData,
    InvalidArgument,
    /// FFmpeg has the format or the codec and not this feature of it.
    Unsupported,
    /// No demuxer of this build reads the file.
    DemuxerNotFound,
    /// No decoder of this build decodes the stream.
    DecoderNotFound,
    StreamNotFound,
    OptionNotFound,
    ProtocolNotFound,
    BufferTooSmall,
    /// A library that FFmpeg called failed, such as the Vulkan driver.
    External,
    /// FFmpeg found a bug in itself.
    Bug,
    /// The decoder has frames to give before it takes another packet.
    FramesPending,
    /// FFmpeg reported a failure it has no better name for.
    Unknown,
    Unexpected,
};

/// The code FFmpeg makes of an error number of the C library.
pub fn posix(comptime e: std.c.E) c_int {
    return -@as(c_int, @backingInt(e));
}

pub const eof: c_int = c.AVERROR_EOF;
pub const again = posix(.AGAIN);

/// Returns `code` when it reports no failure, and otherwise the error it
/// stands for.
pub fn check(code: c_int) Error!c_int {
    if (code >= 0) return code;
    return switch (code) {
        posix(.NOMEM) => error.OutOfMemory,
        posix(.NOENT) => error.FileNotFound,
        posix(.ACCES), posix(.PERM) => error.AccessDenied,
        posix(.IO) => error.InputOutput,
        posix(.INVAL) => error.InvalidArgument,
        posix(.NOSYS) => error.Unsupported,
        again => error.FramesPending,
        c.AVERROR_INVALIDDATA => error.InvalidData,
        c.AVERROR_PATCHWELCOME, c.AVERROR_EXPERIMENTAL => error.Unsupported,
        c.AVERROR_DEMUXER_NOT_FOUND => error.DemuxerNotFound,
        c.AVERROR_DECODER_NOT_FOUND => error.DecoderNotFound,
        c.AVERROR_STREAM_NOT_FOUND => error.StreamNotFound,
        c.AVERROR_OPTION_NOT_FOUND => error.OptionNotFound,
        c.AVERROR_PROTOCOL_NOT_FOUND => error.ProtocolNotFound,
        c.AVERROR_BUFFER_TOO_SMALL => error.BufferTooSmall,
        c.AVERROR_EXTERNAL => error.External,
        c.AVERROR_BUG, c.AVERROR_BUG2 => error.Bug,
        c.AVERROR_UNKNOWN => error.Unknown,
        else => {
            var buffer: [128]u8 = @splat(0);
            _ = c.av_strerror(code, &buffer, buffer.len);
            log.err("unexpected code {d} of FFmpeg: {s}", .{ code, std.mem.sliceTo(&buffer, 0) });
            return error.Unexpected;
        },
    };
}

/// The pointer to FFmpeg's struct behind a handle of the bindings.
pub fn raw(comptime T: type, handle: anytype) *T {
    return @ptrCast(@alignCast(handle));
}

/// The handle of the bindings for a pointer to FFmpeg's struct.
pub fn handleOf(comptime H: type, pointer: anytype) *H {
    return @ptrCast(pointer);
}

/// FFmpeg's mark of a time that is not known.
pub const no_timestamp: i64 = std.math.minInt(i64);

/// A fraction, as FFmpeg writes a time base or a frame rate.
pub const Rational = struct {
    numerator: i32,
    denominator: i32,

    pub fn toFloat(r: Rational) f64 {
        return @as(f64, @floatFromInt(r.numerator)) / @as(f64, @floatFromInt(r.denominator));
    }

    pub fn format(r: Rational, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{d}/{d}", .{ r.numerator, r.denominator });
    }
};

/// The fraction `q`, or null when FFmpeg left it unset, which it writes
/// with a zero on either side.
pub fn rational(q: c.AVRational) ?Rational {
    if (q.num == 0 or q.den == 0) return null;
    return .{ .numerator = q.num, .denominator = q.den };
}

/// The time of `timestamp` counted in `time_base`, or null when FFmpeg
/// marks it unknown.
pub fn duration(timestamp: i64, time_base: c.AVRational) ?std.Io.Duration {
    if (timestamp == no_timestamp or time_base.den == 0) return null;
    const nanoseconds = @divFloor(
        @as(i128, timestamp) * time_base.num * std.time.ns_per_s,
        time_base.den,
    );
    return .{ .nanoseconds = @intCast(nanoseconds) };
}

/// What a stream carries.
pub const MediaKind = enum {
    video,
    audio,
    subtitle,
    data,
    attachment,
    unknown,
};

pub fn mediaKind(kind: c_int) MediaKind {
    return switch (kind) {
        c.AVMEDIA_TYPE_VIDEO => .video,
        c.AVMEDIA_TYPE_AUDIO => .audio,
        c.AVMEDIA_TYPE_SUBTITLE => .subtitle,
        c.AVMEDIA_TYPE_DATA => .data,
        c.AVMEDIA_TYPE_ATTACHMENT => .attachment,
        else => .unknown,
    };
}

/// The codec of a stream. The names are the ones a chat client meets, and
/// every other codec of FFmpeg keeps its number and its `name`.
pub const Codec = enum(u32) {
    none = c.AV_CODEC_ID_NONE,
    h264 = c.AV_CODEC_ID_H264,
    hevc = c.AV_CODEC_ID_HEVC,
    vp8 = c.AV_CODEC_ID_VP8,
    vp9 = c.AV_CODEC_ID_VP9,
    av1 = c.AV_CODEC_ID_AV1,
    mpeg4 = c.AV_CODEC_ID_MPEG4,
    mjpeg = c.AV_CODEC_ID_MJPEG,
    png = c.AV_CODEC_ID_PNG,
    aac = c.AV_CODEC_ID_AAC,
    opus = c.AV_CODEC_ID_OPUS,
    vorbis = c.AV_CODEC_ID_VORBIS,
    flac = c.AV_CODEC_ID_FLAC,
    mp3 = c.AV_CODEC_ID_MP3,
    pcm_s16le = c.AV_CODEC_ID_PCM_S16LE,
    pcm_s16be = c.AV_CODEC_ID_PCM_S16BE,
    pcm_u8 = c.AV_CODEC_ID_PCM_U8,
    pcm_s24le = c.AV_CODEC_ID_PCM_S24LE,
    pcm_s32le = c.AV_CODEC_ID_PCM_S32LE,
    pcm_f32le = c.AV_CODEC_ID_PCM_F32LE,
    pcm_f64le = c.AV_CODEC_ID_PCM_F64LE,
    pcm_alaw = c.AV_CODEC_ID_PCM_ALAW,
    pcm_mulaw = c.AV_CODEC_ID_PCM_MULAW,
    _,

    /// The name FFmpeg gives the codec, such as "h264".
    pub fn name(codec: Codec) []const u8 {
        return std.mem.span(c.avcodec_get_name(@backingInt(codec)));
    }
};

/// How a video frame lays out its pixels. The names are FFmpeg's, and a
/// format without a name here keeps its number and its `name`.
pub const PixelFormat = enum(c_int) {
    none = c.AV_PIX_FMT_NONE,
    yuv420p = c.AV_PIX_FMT_YUV420P,
    yuyv422 = c.AV_PIX_FMT_YUYV422,
    rgb24 = c.AV_PIX_FMT_RGB24,
    bgr24 = c.AV_PIX_FMT_BGR24,
    yuv422p = c.AV_PIX_FMT_YUV422P,
    yuv444p = c.AV_PIX_FMT_YUV444P,
    gray8 = c.AV_PIX_FMT_GRAY8,
    yuvj420p = c.AV_PIX_FMT_YUVJ420P,
    yuvj422p = c.AV_PIX_FMT_YUVJ422P,
    yuvj444p = c.AV_PIX_FMT_YUVJ444P,
    nv12 = c.AV_PIX_FMT_NV12,
    nv21 = c.AV_PIX_FMT_NV21,
    argb = c.AV_PIX_FMT_ARGB,
    rgba = c.AV_PIX_FMT_RGBA,
    abgr = c.AV_PIX_FMT_ABGR,
    bgra = c.AV_PIX_FMT_BGRA,
    yuva420p = c.AV_PIX_FMT_YUVA420P,
    gbrp = c.AV_PIX_FMT_GBRP,
    yuv420p10le = c.AV_PIX_FMT_YUV420P10LE,
    yuv422p10le = c.AV_PIX_FMT_YUV422P10LE,
    yuv444p10le = c.AV_PIX_FMT_YUV444P10LE,
    yuv420p12le = c.AV_PIX_FMT_YUV420P12LE,
    yuv422p12le = c.AV_PIX_FMT_YUV422P12LE,
    yuv444p12le = c.AV_PIX_FMT_YUV444P12LE,
    gbrp10le = c.AV_PIX_FMT_GBRP10LE,
    pal8 = c.AV_PIX_FMT_PAL8,
    nv16 = c.AV_PIX_FMT_NV16,
    nv24 = c.AV_PIX_FMT_NV24,
    p010le = c.AV_PIX_FMT_P010LE,
    p012le = c.AV_PIX_FMT_P012LE,
    p016le = c.AV_PIX_FMT_P016LE,
    p210le = c.AV_PIX_FMT_P210LE,
    p212le = c.AV_PIX_FMT_P212LE,
    p216le = c.AV_PIX_FMT_P216LE,
    p410le = c.AV_PIX_FMT_P410LE,
    p412le = c.AV_PIX_FMT_P412LE,
    p416le = c.AV_PIX_FMT_P416LE,
    /// A frame on a GPU, as VA-API holds it.
    vaapi = c.AV_PIX_FMT_VAAPI,
    /// A frame on a GPU, as Vulkan holds it. `Frame.vulkan` reads it.
    vulkan = c.AV_PIX_FMT_VULKAN,
    _,

    /// The name FFmpeg gives the format, such as "yuv420p".
    pub fn name(format: PixelFormat) []const u8 {
        const text = c.av_get_pix_fmt_name(@backingInt(format));
        return if (text == null) "unknown" else std.mem.span(text);
    }

    /// Whether the frame is on a GPU and has no bytes to read.
    pub fn isHardware(format: PixelFormat) bool {
        return format == .vulkan or format == .vaapi;
    }

    /// The bits of one sample of the format's first component: 8 for
    /// `yuv420p`, 10 for `yuv420p10le`. Zero for a format FFmpeg does not
    /// describe.
    pub fn depth(format: PixelFormat) u8 {
        const description: *const c.AVPixFmtDescriptor = c.av_pix_fmt_desc_get(@backingInt(format)) orelse return 0;
        return @intCast(description.comp[0].depth);
    }

    /// How many times the width and the height of the luma are halved
    /// for the planes of colour differences: 1 and 1 for 4:2:0, 1 and 0
    /// for 4:2:2, 0 and 0 for 4:4:4 and for a format with none.
    pub fn chromaShift(format: PixelFormat) [2]u2 {
        const description: *const c.AVPixFmtDescriptor = c.av_pix_fmt_desc_get(@backingInt(format)) orelse return .{ 0, 0 };
        return .{ @intCast(description.log2_chroma_w), @intCast(description.log2_chroma_h) };
    }

    /// Whether the samples are red, green and blue, and not luma and
    /// colour differences. A format with a palette is.
    pub fn isRgb(format: PixelFormat) bool {
        const description: *const c.AVPixFmtDescriptor = c.av_pix_fmt_desc_get(@backingInt(format)) orelse return false;
        return (description.flags & (c.AV_PIX_FMT_FLAG_RGB | c.AV_PIX_FMT_FLAG_PAL)) != 0;
    }

    /// Whether a pixel says how opaque it is.
    pub fn hasAlpha(format: PixelFormat) bool {
        const description: *const c.AVPixFmtDescriptor = c.av_pix_fmt_desc_get(@backingInt(format)) orelse return false;
        return (description.flags & c.AV_PIX_FMT_FLAG_ALPHA) != 0;
    }
};

/// How an audio frame stores its samples. A name that ends in `p` keeps
/// each channel in a plane of its own.
pub const SampleFormat = enum(c_int) {
    none = c.AV_SAMPLE_FMT_NONE,
    u8 = c.AV_SAMPLE_FMT_U8,
    s16 = c.AV_SAMPLE_FMT_S16,
    s32 = c.AV_SAMPLE_FMT_S32,
    flt = c.AV_SAMPLE_FMT_FLT,
    dbl = c.AV_SAMPLE_FMT_DBL,
    u8p = c.AV_SAMPLE_FMT_U8P,
    s16p = c.AV_SAMPLE_FMT_S16P,
    s32p = c.AV_SAMPLE_FMT_S32P,
    fltp = c.AV_SAMPLE_FMT_FLTP,
    dblp = c.AV_SAMPLE_FMT_DBLP,
    s64 = c.AV_SAMPLE_FMT_S64,
    s64p = c.AV_SAMPLE_FMT_S64P,
    _,
};

/// The matrix between a frame's YUV and RGB.
pub const ColorSpace = enum(c_int) {
    rgb = c.AVCOL_SPC_RGB,
    bt709 = c.AVCOL_SPC_BT709,
    unspecified = c.AVCOL_SPC_UNSPECIFIED,
    fcc = c.AVCOL_SPC_FCC,
    bt470bg = c.AVCOL_SPC_BT470BG,
    smpte170m = c.AVCOL_SPC_SMPTE170M,
    smpte240m = c.AVCOL_SPC_SMPTE240M,
    ycgco = c.AVCOL_SPC_YCGCO,
    bt2020_ncl = c.AVCOL_SPC_BT2020_NCL,
    bt2020_cl = c.AVCOL_SPC_BT2020_CL,
    _,
};

/// Whether a frame's YUV uses the whole range of its numbers.
pub const ColorRange = enum(c_int) {
    unspecified = c.AVCOL_RANGE_UNSPECIFIED,
    /// 16 to 235 in 8 bits, as broadcast video has it.
    limited = c.AVCOL_RANGE_MPEG,
    /// 0 to 255 in 8 bits.
    full = c.AVCOL_RANGE_JPEG,
    _,
};

/// Where a sample of the colour differences lies among the samples of
/// luma it is for, in a frame with fewer of them than of luma.
pub const ChromaLocation = enum(c_int) {
    unspecified = c.AVCHROMA_LOC_UNSPECIFIED,
    /// Level with the left luma sample of its pair and halfway between
    /// the two rows, as MPEG-2, H.264 and their successors have it.
    left = c.AVCHROMA_LOC_LEFT,
    /// In the middle of its four luma samples, as JPEG and MPEG-1 have
    /// it.
    center = c.AVCHROMA_LOC_CENTER,
    /// On the top left luma sample, as BT.2020 has it.
    top_left = c.AVCHROMA_LOC_TOPLEFT,
    top = c.AVCHROMA_LOC_TOP,
    bottom_left = c.AVCHROMA_LOC_BOTTOMLEFT,
    bottom = c.AVCHROMA_LOC_BOTTOM,
    _,
};

/// The curve between a frame's numbers and light.
pub const ColorTransfer = enum(c_int) {
    bt709 = c.AVCOL_TRC_BT709,
    unspecified = c.AVCOL_TRC_UNSPECIFIED,
    gamma22 = c.AVCOL_TRC_GAMMA22,
    gamma28 = c.AVCOL_TRC_GAMMA28,
    smpte170m = c.AVCOL_TRC_SMPTE170M,
    linear = c.AVCOL_TRC_LINEAR,
    /// The curve of sRGB.
    iec61966_2_1 = c.AVCOL_TRC_IEC61966_2_1,
    bt2020_10 = c.AVCOL_TRC_BT2020_10,
    bt2020_12 = c.AVCOL_TRC_BT2020_12,
    /// The perceptual quantizer of HDR10 and Dolby Vision.
    smpte2084 = c.AVCOL_TRC_SMPTE2084,
    /// Hybrid log-gamma.
    arib_std_b67 = c.AVCOL_TRC_ARIB_STD_B67,
    _,

    /// Whether the curve reaches past the light of a standard display, so
    /// that a frame needs tone mapping to show as it was made.
    pub fn isHighDynamicRange(transfer: ColorTransfer) bool {
        return transfer == .smpte2084 or transfer == .arib_std_b67;
    }
};

/// The red, the green, the blue and the white that a frame's colours are
/// mixed from.
pub const ColorPrimaries = enum(c_int) {
    bt709 = c.AVCOL_PRI_BT709,
    unspecified = c.AVCOL_PRI_UNSPECIFIED,
    bt470bg = c.AVCOL_PRI_BT470BG,
    smpte170m = c.AVCOL_PRI_SMPTE170M,
    bt2020 = c.AVCOL_PRI_BT2020,
    /// Display P3.
    smpte432 = c.AVCOL_PRI_SMPTE432,
    _,
};

/// The channels of an audio stream.
pub const ChannelLayout = struct {
    count: u16,
    /// One bit for each speaker, in the order of FFmpeg's `AV_CH_` masks,
    /// or zero when the stream names no speakers.
    mask: u64 = 0,

    pub const mono: ChannelLayout = .{ .count = 1, .mask = 0x4 };
    pub const stereo: ChannelLayout = .{ .count = 2, .mask = 0x3 };

    pub fn format(layout: ChannelLayout, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        return switch (layout.mask) {
            0x4 => writer.writeAll("mono"),
            0x3 => writer.writeAll("stereo"),
            0xb => writer.writeAll("2.1"),
            0x33, 0x603 => writer.writeAll("quad"),
            0x3f, 0x60f => writer.writeAll("5.1"),
            0x63f => writer.writeAll("7.1"),
            else => writer.print("{d} channels", .{layout.count}),
        };
    }
};

pub fn channelLayout(layout: c.AVChannelLayout) ChannelLayout {
    return .{
        .count = @intCast(layout.nb_channels),
        .mask = if (layout.order == c.AV_CHANNEL_ORDER_NATIVE) layout.u.mask else 0,
    };
}

/// The release of FFmpeg that the program links, such as "n9.1", as the
/// library itself reports it.
pub fn version() []const u8 {
    return std.mem.span(c.av_version_info());
}

test version {
    try std.testing.expectEqualStrings("n9.1", version());
}

test check {
    try std.testing.expectEqual(@as(c_int, 7), try check(7));
    try std.testing.expectError(error.OutOfMemory, check(posix(.NOMEM)));
    try std.testing.expectError(error.InvalidData, check(c.AVERROR_INVALIDDATA));
    try std.testing.expectError(error.DemuxerNotFound, check(c.AVERROR_DEMUXER_NOT_FOUND));
    try std.testing.expectError(error.Unknown, check(c.AVERROR_UNKNOWN));
}

test "a pixel format says its depth and where its colour differences are" {
    try std.testing.expectEqual(8, PixelFormat.yuv420p.depth());
    try std.testing.expectEqual([2]u2{ 1, 1 }, PixelFormat.yuv420p.chromaShift());
    try std.testing.expectEqual(10, PixelFormat.yuv422p10le.depth());
    try std.testing.expectEqual([2]u2{ 1, 0 }, PixelFormat.yuv422p10le.chromaShift());
    try std.testing.expectEqual([2]u2{ 0, 0 }, PixelFormat.yuv444p.chromaShift());
    try std.testing.expectEqual(12, PixelFormat.yuv420p12le.depth());
    try std.testing.expect(!PixelFormat.yuv420p.isRgb());
    try std.testing.expect(PixelFormat.gbrp.isRgb());
    try std.testing.expect(PixelFormat.pal8.isRgb());
    try std.testing.expect(PixelFormat.rgba.hasAlpha());
    try std.testing.expect(PixelFormat.yuva420p.hasAlpha());
    try std.testing.expect(!PixelFormat.rgb24.hasAlpha());
    try std.testing.expectEqual(0, PixelFormat.none.depth());
}

test duration {
    const d = duration(90000, .{ .num = 1, .den = 90000 }).?;
    try std.testing.expectEqual(@as(i96, std.time.ns_per_s), d.nanoseconds);
    try std.testing.expectEqual(@as(?std.Io.Duration, null), duration(no_timestamp, .{ .num = 1, .den = 25 }));
}
