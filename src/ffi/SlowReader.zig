//! A reader for the tests: it hands out a file in memory one byte at a
//! time, and fails once a given number of bytes went out. It stands in
//! for an attachment that is decrypted as it streams.

const std = @import("std");
const Source = @import("Source.zig");

const SlowReader = @This();

data: []const u8,
position: usize,
/// The read that would hand out the byte after this many fails.
fail_after: ?usize,
/// How often FFmpeg asked for another place in the file.
seek_count: usize,
interface: std.Io.Reader,

pub fn init(data: []const u8, fail_after: ?usize) SlowReader {
    return .{
        .data = data,
        .position = 0,
        .fail_after = fail_after,
        .seek_count = 0,
        .interface = .{
            .vtable = &.{ .stream = stream },
            .buffer = &.{},
            .seek = 0,
            .end = 0,
        },
    };
}

/// A source that reads from the start to the end.
pub fn source(reader: *SlowReader) Source {
    return .{ .reader = &reader.interface };
}

/// A source that also seeks.
pub fn seekableSource(reader: *SlowReader) Source {
    return .{
        .reader = &reader.interface,
        .seek = .{ .size = reader.data.len, .seekToFn = seekTo },
    };
}

fn stream(interface: *std.Io.Reader, writer: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
    const reader: *SlowReader = @alignCast(@fieldParentPtr("interface", interface));
    if (reader.fail_after) |count| {
        if (reader.position >= count) return error.ReadFailed;
    }
    if (reader.position == reader.data.len) return error.EndOfStream;
    if (limit == .nothing) return 0;
    try writer.writeAll(reader.data[reader.position..][0..1]);
    reader.position += 1;
    return 1;
}

fn seekTo(interface: *std.Io.Reader, offset: u64) Source.SeekError!void {
    const reader: *SlowReader = @alignCast(@fieldParentPtr("interface", interface));
    if (offset > reader.data.len) return error.SeekFailed;
    reader.position = @intCast(offset);
    reader.seek_count += 1;
    interface.seek = 0;
    interface.end = 0;
}
