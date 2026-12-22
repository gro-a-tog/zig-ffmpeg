//! Zig bindings of FFmpeg for a player. A `Demuxer` reads a file's
//! `Packet`s, a `Decoder` turns those of one stream into `Frame`s, and a
//! `Scaler` and a `Resampler` convert frames into the caller's buffers.
//! FFmpeg allocates with its own `av_malloc`, and the only process-wide state
//! is the level of `log`.

const std = @import("std");
const build_options = @import("build_options");
const av = @import("ffi/av.zig");

pub const Demuxer = @import("ffi/Demuxer.zig");
pub const Source = @import("ffi/Source.zig");
pub const Packet = @import("ffi/Packet.zig");
pub const Decoder = @import("ffi/Decoder.zig");
pub const Frame = @import("ffi/Frame.zig");
pub const Scaler = @import("ffi/Scaler.zig");
pub const Resampler = @import("ffi/Resampler.zig");
pub const Tempo = @import("ffi/Tempo.zig");
pub const vulkan = @import("ffi/vulkan.zig");
pub const log = @import("ffi/log.zig");

pub const Error = av.Error;
pub const Rational = av.Rational;
pub const MediaKind = av.MediaKind;
pub const Codec = av.Codec;
pub const PixelFormat = av.PixelFormat;
pub const SampleFormat = av.SampleFormat;
pub const ColorSpace = av.ColorSpace;
pub const ColorRange = av.ColorRange;
pub const ColorTransfer = av.ColorTransfer;
pub const ColorPrimaries = av.ColorPrimaries;
pub const ChromaLocation = av.ChromaLocation;
pub const ChannelLayout = av.ChannelLayout;

/// The release of FFmpeg that the program links, such as "n9.1", as the
/// library itself reports it.
pub const version = av.version;

/// Whether the build decodes AV1 in software, the option `dav1d`.
pub const has_dav1d: bool = build_options.dav1d;

test {
    _ = av;
    _ = log;
    _ = @import("test.zig");
}
