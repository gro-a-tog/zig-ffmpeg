//! Converts decoded pictures to RGBA, or to two planes of luma and of
//! pairs of colour differences, into buffers of the caller's, through
//! libswscale.
//!
//! FFmpeg allocates the tables of a conversion itself, with `av_malloc`,
//! at the first picture and again when the pictures change size or
//! format, or the place of their colour differences. A conversion of
//! pictures that stay the same allocates nothing.

const std = @import("std");
const av = @import("av.zig");
const Frame = @import("Frame.zig");
const c = av.c;

const Scaler = @This();

handle: ?*Handle,
filter: Filter,
is_accurate: bool,
/// What the context of `handle` was made for.
made_for: Conversion = undefined,

/// What decides the tables of a conversion.
const Conversion = struct {
    source: [2]c_int,
    source_format: c_int,
    target: [2]c_int,
    target_format: c_int,
    flags: c_uint,
    /// Where the colour differences of the source lie, across and down,
    /// in 256ths of a pixel from the first pixel of their group, or -513
    /// for where FFmpeg takes them to lie.
    chroma_position: [2]c_int,
};

pub const Handle = opaque {};

/// How a picture of another size is resampled, and how chroma is.
pub const Filter = enum { nearest, bilinear, bicubic };

pub const Options = struct {
    filter: Filter = .bilinear,
    /// Whether a conversion to RGBA spreads the colour differences over
    /// each pixel by `filter` and rounds each sum, which takes about
    /// twice the time. Without, a pixel takes the colour differences of
    /// the sample to its left, and a sum is cut off.
    is_accurate: bool = false,
};

/// The layouts a picture is converted to.
pub const Format = enum {
    /// Four bytes for each pixel: red, green, blue, alpha. Full range.
    rgba,
    /// A plane of luma, then a plane half as high with a pair of chroma
    /// bytes, U then V, for each two by two pixels. The range and the
    /// matrix stay the frame's, in this layout and in those after it.
    nv12,
    /// As `nv12`, with a pair for each two pixels of every row.
    nv16,
    /// As `nv12`, with a pair for every pixel.
    nv24,
    /// As `nv12`, with two bytes for each sample, the low byte first,
    /// and the sample in the top ten bits of the sixteen.
    p010,
    /// As `p010`, with the sample in the top twelve bits.
    p012,
    /// As `p010`, with a sample of sixteen bits.
    p016,
    /// `nv16` with samples as `p010`, `p012` and `p016` have them.
    p210,
    p212,
    p216,
    /// `nv24` with samples as `p010`, `p012` and `p016` have them.
    p410,
    p412,
    p416,

    /// The layout of two planes that holds a picture of `bits` bits a
    /// sample whose colour differences are halved `chroma_shift` times
    /// across and down, as `PixelFormat.depth` and
    /// `PixelFormat.chromaShift` say them, with no loss: `nv12` for
    /// `yuv420p` and `p210` for `yuv422p10le`. A layout FFmpeg has no
    /// two planes for takes the next one that loses nothing.
    pub fn planes(bits: u8, chroma_shift: [2]u2) Format {
        const row: [3]Format = if (bits <= 8)
            .{ .nv12, .nv16, .nv24 }
        else if (bits <= 10)
            .{ .p010, .p210, .p410 }
        else if (bits <= 12)
            .{ .p012, .p212, .p412 }
        else
            .{ .p016, .p216, .p416 };
        // FFmpeg has two planes with the colour differences halved
        // across, and across and down, and no other way.
        if (chroma_shift[0] == 0) return row[2];
        return if (chroma_shift[1] == 0) row[1] else row[0];
    }

    /// The bytes of one sample: 4 for a pixel of `rgba`, and 1 or 2 for a
    /// sample of luma or of a colour difference.
    pub fn sampleLen(format: Format) usize {
        return switch (format) {
            .rgba => 4,
            .nv12, .nv16, .nv24 => 1,
            .p010, .p012, .p016, .p210, .p212, .p216, .p410, .p412, .p416 => 2,
        };
    }

    /// The bits of a sample that hold the picture, which are its top
    /// ones.
    pub fn depth(format: Format) u8 {
        return switch (format) {
            .rgba, .nv12, .nv16, .nv24 => 8,
            .p010, .p210, .p410 => 10,
            .p012, .p212, .p412 => 12,
            .p016, .p216, .p416 => 16,
        };
    }

    /// How many times the width and the height are halved for the plane
    /// of colour differences.
    pub fn chromaShift(format: Format) [2]u1 {
        return switch (format) {
            .rgba, .nv24, .p410, .p412, .p416 => .{ 0, 0 },
            .nv16, .p210, .p212, .p216 => .{ 1, 0 },
            .nv12, .p010, .p012, .p016 => .{ 1, 1 },
        };
    }

    /// The pairs of colour differences across and down in a picture of
    /// this layout. Zero for `rgba`, which has none.
    pub fn chromaSize(format: Format, width: u32, height: u32) [2]u32 {
        if (format == .rgba) return .{ 0, 0 };
        const shift = format.chromaShift();
        return .{ (width + shift[0]) >> shift[0], (height + shift[1]) >> shift[1] };
    }

    /// The bytes of a picture in this layout with no padding, which
    /// `Picture.tight` takes.
    pub fn len(format: Format, width: u32, height: u32) usize {
        const w: usize = width;
        const h: usize = height;
        if (format == .rgba) return w * h * 4;
        const pairs = format.chromaSize(width, height);
        return (w * h + 2 * @as(usize, pairs[0]) * pairs[1]) * format.sampleLen();
    }

    fn pixelFormat(format: Format) c_int {
        return switch (format) {
            .rgba => c.AV_PIX_FMT_RGBA,
            .nv12 => c.AV_PIX_FMT_NV12,
            .nv16 => c.AV_PIX_FMT_NV16,
            .nv24 => c.AV_PIX_FMT_NV24,
            .p010 => c.AV_PIX_FMT_P010LE,
            .p012 => c.AV_PIX_FMT_P012LE,
            .p016 => c.AV_PIX_FMT_P016LE,
            .p210 => c.AV_PIX_FMT_P210LE,
            .p212 => c.AV_PIX_FMT_P212LE,
            .p216 => c.AV_PIX_FMT_P216LE,
            .p410 => c.AV_PIX_FMT_P410LE,
            .p412 => c.AV_PIX_FMT_P412LE,
            .p416 => c.AV_PIX_FMT_P416LE,
        };
    }
};

/// How luma and colour differences stand for colours: of the frame, in a
/// conversion to RGBA, and of the planes, in a conversion of a frame of
/// red, green and blue to planes. A conversion of luma and colour
/// differences to planes changes neither.
pub const Yuv = struct {
    /// Null takes the matrix the frame names, and BT.601 where it names
    /// none, as FFmpeg's own programs do.
    color_space: ?av.ColorSpace = null,
    /// Null takes the range the frame names, and the limited one where
    /// it names none.
    is_full_range: ?bool = null,
    /// Where the colour differences of the frame lie among its pixels,
    /// which a conversion to RGBA spreads them from. Null takes the place
    /// the frame names. A frame that names none has them in the middle of
    /// their pixels, as FFmpeg's own programs take it.
    chroma_location: ?av.ChromaLocation = null,
};

/// Where a converted picture goes. The caller owns the bytes.
pub const Picture = struct {
    format: Format,
    width: u32,
    height: u32,
    /// The one plane of RGBA, or the plane of luma and the plane of
    /// colour differences.
    planes: [2]Plane,

    pub const Plane = struct {
        data: []u8 = &.{},
        /// The bytes from the start of one row to the start of the next.
        stride: usize = 0,
    };

    /// A picture without padding in `buffer`, whose length is at least
    /// `format.len(width, height)`. The plane of colour differences
    /// follows the plane of luma.
    pub fn tight(format: Format, buffer: []u8, width: u32, height: u32) Picture {
        std.debug.assert(buffer.len >= format.len(width, height));
        const lens = rowLens(format, width);
        const luma_len = lens[0] * height;
        return .{
            .format = format,
            .width = width,
            .height = height,
            .planes = if (format == .rgba) .{ .{ .data = buffer[0..luma_len], .stride = lens[0] }, .{} } else .{
                .{ .data = buffer[0..luma_len], .stride = lens[0] },
                .{ .data = buffer[luma_len..][0 .. lens[1] * format.chromaSize(width, height)[1]], .stride = lens[1] },
            },
        };
    }
};

/// The bytes of a row of each plane of a picture `width` wide.
fn rowLens(format: Format, width: u32) [2]usize {
    if (format == .rgba) return .{ @as(usize, width) * 4, 0 };
    return .{
        @as(usize, width) * format.sampleLen(),
        2 * @as(usize, format.chromaSize(width, 1)[0]) * format.sampleLen(),
    };
}

pub fn init(options: Options) Scaler {
    return .{ .handle = null, .filter = options.filter, .is_accurate = options.is_accurate };
}

pub fn deinit(scaler: *Scaler) void {
    if (scaler.handle) |handle| c.sws_freeContext(av.raw(c.SwsContext, handle));
    scaler.* = undefined;
}

/// Where colour differences at `location` lie in a frame that halves
/// them `chroma_shift` times across and down, as FFmpeg's scaler counts:
/// in 256ths of a pixel from the first pixel of their group. A side that
/// is not halved, and a location that is not named, is left to FFmpeg.
fn chromaPosition(location: av.ChromaLocation, chroma_shift: [2]u2) [2]c_int {
    const across: c_int, const down: c_int = switch (location) {
        .left => .{ 0, 128 },
        .center => .{ 128, 128 },
        .top_left => .{ 0, 0 },
        .top => .{ 128, 0 },
        .bottom_left => .{ 0, 256 },
        .bottom => .{ 128, 256 },
        else => return .{ -513, -513 },
    };
    return .{
        if (chroma_shift[0] == 1) across else -513,
        if (chroma_shift[1] == 1) down else -513,
    };
}

/// Converts `frame`, a picture in memory, to the layout and the size of
/// `into`. A picture on a GPU needs `Frame.download` first.
///
/// A frame that names no matrix converts with BT.601, as FFmpeg's own
/// programs convert it. `convertAs` takes another.
pub fn convert(scaler: *Scaler, frame: *const Frame, into: Picture) av.Error!void {
    return scaler.convertAs(frame, .{}, into);
}

/// Converts as `convert` does, with the matrix and the range of `yuv`
/// where it names them.
pub fn convertAs(scaler: *Scaler, frame: *const Frame, yuv: Yuv, into: Picture) av.Error!void {
    if (frame.isHardware()) return error.InvalidArgument;
    if (into.width == 0 or into.height == 0) return error.InvalidArgument;
    const source = av.raw(c.AVFrame, frame.handle);
    const row_lens = rowLens(into.format, into.width);
    const rows: [2]usize = .{ into.height, into.format.chromaSize(into.width, into.height)[1] };
    for (into.planes, row_lens, rows) |plane, row_len, row_count| {
        if (row_count == 0) continue;
        if (plane.stride < row_len or plane.data.len < plane.stride * (row_count - 1) + row_len)
            return error.BufferTooSmall;
    }

    var flags: c_uint = switch (scaler.filter) {
        .nearest => c.SWS_POINT,
        .bilinear => c.SWS_BILINEAR,
        .bicubic => c.SWS_BICUBIC,
    };
    if (scaler.is_accurate) flags |= c.SWS_FULL_CHR_H_INT | c.SWS_FULL_CHR_H_INP | c.SWS_ACCURATE_RND;
    const frame_format: av.PixelFormat = @fromBackingInt(source.format);
    const conversion: Conversion = .{
        .source = .{ source.width, source.height },
        .source_format = source.format,
        .target = .{ @intCast(into.width), @intCast(into.height) },
        .target_format = into.format.pixelFormat(),
        .flags = flags,
        // Planes keep the colour differences they are given, so only a
        // conversion to RGBA asks where they lie.
        .chroma_position = if (into.format == .rgba)
            chromaPosition(yuv.chroma_location orelse @fromBackingInt(@intCast(source.chroma_location)), frame_format.chromaShift())
        else
            .{ -513, -513 },
    };
    if (scaler.handle == null or !std.meta.eql(scaler.made_for, conversion)) {
        if (scaler.handle) |handle| {
            var old: ?*c.SwsContext = av.raw(c.SwsContext, handle);
            c.sws_free_context(&old);
            scaler.handle = null;
        }
        var made: ?*c.SwsContext = c.sws_alloc_context() orelse return error.OutOfMemory;
        errdefer c.sws_free_context(&made);
        const fresh = made.?;
        fresh.src_w = conversion.source[0];
        fresh.src_h = conversion.source[1];
        fresh.src_format = conversion.source_format;
        fresh.dst_w = conversion.target[0];
        fresh.dst_h = conversion.target[1];
        fresh.dst_format = conversion.target_format;
        fresh.flags = conversion.flags;
        fresh.src_h_chr_pos = conversion.chroma_position[0];
        fresh.src_v_chr_pos = conversion.chroma_position[1];
        _ = try av.check(c.sws_init_context(fresh, null, null));
        scaler.handle = av.handleOf(Handle, fresh);
        scaler.made_for = conversion;
    }
    const context = av.raw(c.SwsContext, scaler.handle.?);

    const named: c_int = if (yuv.color_space) |space| @backingInt(space) else @intCast(source.colorspace);
    // A frame of red, green and blue names the matrix that says so,
    // which is no matrix for the planes it turns into.
    const matrix: c_int = if (named == c.AVCOL_SPC_UNSPECIFIED or named == c.AVCOL_SPC_RGB) c.SWS_CS_DEFAULT else named;
    const is_full_range = yuv.is_full_range orelse (source.color_range == c.AVCOL_RANGE_JPEG or switch (source.format) {
        c.AV_PIX_FMT_YUVJ420P, c.AV_PIX_FMT_YUVJ422P, c.AV_PIX_FMT_YUVJ444P => true,
        else => false,
    });
    const coefficients = c.sws_getCoefficients(matrix);
    // Red, green and blue use the whole range of their numbers.
    // FFmpeg refuses the details for a pair of formats that has no YUV
    // side, and such a pair needs none, so the answer is not an error.
    _ = c.sws_setColorspaceDetails(
        context,
        coefficients,
        @intFromBool(frame_format.isRgb() or is_full_range),
        coefficients,
        @intFromBool(into.format == .rgba or is_full_range),
        0,
        1 << 16,
        1 << 16,
    );

    const target_data: [4][*c]u8 = .{ into.planes[0].data.ptr, into.planes[1].data.ptr, null, null };
    const target_strides: [4]c_int = .{ @intCast(into.planes[0].stride), @intCast(into.planes[1].stride), 0, 0 };
    _ = try av.check(c.sws_scale(
        context,
        @ptrCast(&source.data),
        &source.linesize,
        0,
        source.height,
        &target_data,
        &target_strides,
    ));
}
