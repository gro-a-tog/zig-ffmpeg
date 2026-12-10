//! Converts decoded pictures to RGBA or NV12, into buffers of the
//! caller's, through libswscale.
//!
//! FFmpeg allocates the tables of a conversion itself, with `av_malloc`,
//! at the first picture and again when the pictures change size or
//! format. A conversion of pictures that stay the same allocates nothing.

const std = @import("std");
const av = @import("av.zig");
const Frame = @import("Frame.zig");
const c = av.c;

const Scaler = @This();

handle: ?*Handle,
filter: Filter,

pub const Handle = opaque {};

/// How a picture of another size is resampled, and how chroma is.
pub const Filter = enum { nearest, bilinear, bicubic };

pub const Options = struct {
    filter: Filter = .bilinear,
};

/// The layouts a picture is converted to.
pub const Format = enum {
    /// Four bytes for each pixel: red, green, blue, alpha. Full range.
    rgba,
    /// A plane of luma, then a plane half as high with a pair of chroma
    /// bytes, U then V, for each two by two pixels. The range and the
    /// matrix stay the frame's.
    nv12,

    /// The bytes of a picture in this layout with no padding, which
    /// `Picture.tight` takes.
    pub fn len(format: Format, width: u32, height: u32) usize {
        const w: usize = width;
        const h: usize = height;
        return switch (format) {
            .rgba => w * h * 4,
            .nv12 => w * h + chromaRowLen(width) * ((h + 1) / 2),
        };
    }
};

/// Where a converted picture goes. The caller owns the bytes.
pub const Picture = struct {
    format: Format,
    width: u32,
    height: u32,
    /// The one plane of RGBA, or the luma and the chroma plane of NV12.
    planes: [2]Plane,

    pub const Plane = struct {
        data: []u8 = &.{},
        /// The bytes from the start of one row to the start of the next.
        stride: usize = 0,
    };

    /// A picture without padding in `buffer`, whose length is at least
    /// `format.len(width, height)`. The chroma plane of NV12 follows the
    /// luma plane.
    pub fn tight(format: Format, buffer: []u8, width: u32, height: u32) Picture {
        std.debug.assert(buffer.len >= format.len(width, height));
        const w: usize = width;
        const h: usize = height;
        return .{
            .format = format,
            .width = width,
            .height = height,
            .planes = switch (format) {
                .rgba => .{ .{ .data = buffer[0 .. w * h * 4], .stride = w * 4 }, .{} },
                .nv12 => .{
                    .{ .data = buffer[0 .. w * h], .stride = w },
                    .{ .data = buffer[w * h ..][0 .. chromaRowLen(width) * ((h + 1) / 2)], .stride = chromaRowLen(width) },
                },
            },
        };
    }
};

pub fn init(options: Options) Scaler {
    return .{ .handle = null, .filter = options.filter };
}

pub fn deinit(scaler: *Scaler) void {
    if (scaler.handle) |handle| c.sws_freeContext(av.raw(c.SwsContext, handle));
    scaler.* = undefined;
}

/// Converts `frame`, a picture in memory, to the layout and the size of
/// `into`. A picture on a GPU needs `Frame.download` first.
///
/// A frame that names no matrix converts with BT.601, as FFmpeg's own
/// programs convert it.
pub fn convert(scaler: *Scaler, frame: *const Frame, into: Picture) av.Error!void {
    if (frame.isHardware()) return error.InvalidArgument;
    if (into.width == 0 or into.height == 0) return error.InvalidArgument;
    const source = av.raw(c.AVFrame, frame.handle);
    const height: usize = into.height;
    const row_lens: [2]usize = switch (into.format) {
        .rgba => .{ @as(usize, into.width) * 4, 0 },
        .nv12 => .{ into.width, chromaRowLen(into.width) },
    };
    const rows: [2]usize = switch (into.format) {
        .rgba => .{ height, 0 },
        .nv12 => .{ height, (height + 1) / 2 },
    };
    for (into.planes, row_lens, rows) |plane, row_len, row_count| {
        if (row_count == 0) continue;
        if (plane.stride < row_len or plane.data.len < plane.stride * (row_count - 1) + row_len)
            return error.BufferTooSmall;
    }

    const target_format: c_int = switch (into.format) {
        .rgba => c.AV_PIX_FMT_RGBA,
        .nv12 => c.AV_PIX_FMT_NV12,
    };
    const flags: c_int = switch (scaler.filter) {
        .nearest => c.SWS_POINT,
        .bilinear => c.SWS_BILINEAR,
        .bicubic => c.SWS_BICUBIC,
    };
    const context: *c.SwsContext = c.sws_getCachedContext(
        if (scaler.handle) |handle| av.raw(c.SwsContext, handle) else null,
        source.width,
        source.height,
        source.format,
        @intCast(into.width),
        @intCast(into.height),
        target_format,
        flags,
        null,
        null,
        null,
    ) orelse {
        // FFmpeg freed the context it was given.
        scaler.handle = null;
        return error.Unsupported;
    };
    scaler.handle = av.handleOf(Handle, context);

    const matrix: c_int = if (source.colorspace == c.AVCOL_SPC_UNSPECIFIED)
        c.SWS_CS_DEFAULT
    else
        @intCast(source.colorspace);
    const is_full_range = source.color_range == c.AVCOL_RANGE_JPEG or switch (source.format) {
        c.AV_PIX_FMT_YUVJ420P, c.AV_PIX_FMT_YUVJ422P, c.AV_PIX_FMT_YUVJ444P => true,
        else => false,
    };
    const coefficients = c.sws_getCoefficients(matrix);
    // FFmpeg refuses the details for a pair of formats that has no YUV
    // side, and such a pair needs none, so the answer is not an error.
    _ = c.sws_setColorspaceDetails(
        context,
        coefficients,
        @intFromBool(is_full_range),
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

fn chromaRowLen(width: u32) usize {
    return 2 * ((@as(usize, width) + 1) / 2);
}
