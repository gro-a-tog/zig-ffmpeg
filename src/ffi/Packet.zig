//! A packet: the compressed data of one video frame or of a few audio
//! frames, as `Demuxer.readPacket` takes it from a file and
//! `Decoder.send` gives it to a decoder.
//!
//! FFmpeg allocates the packet and its data itself, with `av_malloc`, so
//! no allocator is passed.

const std = @import("std");
const av = @import("av.zig");
const c = av.c;

const Packet = @This();

handle: *Handle,

pub const Handle = opaque {};

pub fn init() error{OutOfMemory}!Packet {
    const packet = c.av_packet_alloc() orelse return error.OutOfMemory;
    return .{ .handle = av.handleOf(Handle, packet) };
}

pub fn deinit(packet: *Packet) void {
    var pointer: ?*c.AVPacket = av.raw(c.AVPacket, packet.handle);
    c.av_packet_free(&pointer);
    packet.* = undefined;
}

/// Gives the data back and leaves the packet empty, ready for the next
/// `Demuxer.readPacket`.
pub fn clear(packet: *Packet) void {
    c.av_packet_unref(av.raw(c.AVPacket, packet.handle));
}

/// The index of the stream the packet belongs to.
pub fn streamIndex(packet: *const Packet) usize {
    return @intCast(av.raw(c.AVPacket, packet.handle).stream_index);
}

/// The compressed bytes. They stay valid until `clear` or `deinit`.
pub fn data(packet: *const Packet) []const u8 {
    const pointer = av.raw(c.AVPacket, packet.handle);
    if (pointer.data == null or pointer.size <= 0) return &.{};
    return pointer.data[0..@intCast(pointer.size)];
}

/// Whether a decoder can start at this packet.
pub fn isKey(packet: *const Packet) bool {
    return (av.raw(c.AVPacket, packet.handle).flags & c.AV_PKT_FLAG_KEY) != 0;
}

/// When the packet's frame is shown, in units of its stream's time base,
/// or null when the file does not say.
pub fn presentationTimestamp(packet: *const Packet) ?i64 {
    const pts = av.raw(c.AVPacket, packet.handle).pts;
    return if (pts == av.no_timestamp) null else pts;
}

/// When the packet is decoded, in units of its stream's time base, or
/// null when the file does not say.
pub fn decodeTimestamp(packet: *const Packet) ?i64 {
    const dts = av.raw(c.AVPacket, packet.handle).dts;
    return if (dts == av.no_timestamp) null else dts;
}
