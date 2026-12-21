//! Zig bindings of FFmpeg for a player: open a file, list its streams,
//! read its packets, decode them, and convert the frames.
//!
//! A `Demuxer` reads a file from a path or a `std.Io.Reader`. A `Decoder`
//! turns the `Packet`s of one stream into `Frame`s, in software or on the
//! caller's Vulkan device. A `Scaler` converts a picture to RGBA or NV12 and
//! a `Resampler` audio to interleaved floats, into the caller's buffers. A
//! `Tempo` plays those floats faster or slower at the same pitch.
//!
//! FFmpeg allocates with its own `av_malloc`. A function takes an allocator
//! only where the bindings allocate. The only process-wide state is the
//! level of `log`, since FFmpeg has one log for the process. No C type or
//! pointer reaches a caller.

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
