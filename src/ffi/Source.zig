//! Where `Demuxer.openReader` reads a file from: a `std.Io.Reader`, and
//! the way to seek in it when it has one.
//!
//! A source that cannot seek plays from the start to the end. FFmpeg then
//! reads no index that stands at the end of a file, so an MP4 written
//! without `faststart` may not open, and `Demuxer.seek` fails.

const std = @import("std");

const Source = @This();

reader: *std.Io.Reader,
seek: ?Seek = null,

pub const Seek = struct {
    /// The length of the whole file in bytes, when it is known. Some
    /// formats need it to find their index.
    size: ?u64 = null,
    /// Makes the next read of `reader` start at `offset` bytes from the
    /// start of the file. It finds the state it needs from `reader`, as an
    /// implementation of `std.Io.Reader` finds its own with
    /// `@fieldParentPtr`.
    seekToFn: *const fn (reader: *std.Io.Reader, offset: u64) SeekError!void,
};

pub const SeekError = error{SeekFailed};

/// Reads from a file and seeks in it. `file_reader` outlives the demuxer.
pub fn fromFile(file_reader: *std.Io.File.Reader) Source {
    return .{
        .reader = &file_reader.interface,
        .seek = .{
            .size = file_reader.getSize() catch null,
            .seekToFn = fileSeekTo,
        },
    };
}

fn fileSeekTo(reader: *std.Io.Reader, offset: u64) SeekError!void {
    const file_reader: *std.Io.File.Reader = @alignCast(@fieldParentPtr("interface", reader));
    file_reader.seekTo(offset) catch return error.SeekFailed;
}
