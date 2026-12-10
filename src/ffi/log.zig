//! FFmpeg's log, sent to `std.log` under the scope `ffmpeg`.
//!
//! FFmpeg has one log for the whole process, and its callback takes no
//! pointer of the caller's. So the level below is the one piece of state
//! the bindings keep for the whole process. It starts quiet: FFmpeg's
//! failures reach a caller as errors, and its messages reach `std.log`
//! only once `setLevel` asks for them.

const std = @import("std");
const av = @import("av.zig");
const c = av.c;

const log = std.log.scoped(.ffmpeg);

pub const Level = enum(u8) {
    /// Nothing is logged.
    quiet,
    err,
    warn,
    info,
    debug,
};

var level: std.atomic.Value(Level) = .init(.quiet);

/// Sends FFmpeg's messages of `new` and of every graver level to
/// `std.log`, which still filters them by its own level for the scope
/// `ffmpeg`.
pub fn setLevel(new: Level) void {
    level.store(new, .monotonic);
    install();
}

/// Replaces FFmpeg's own callback, which writes to the standard error
/// stream. Everything that opens a part of FFmpeg calls this first.
pub fn install() void {
    c.av_log_set_callback(callback);
}

const Callback = @typeInfo(@typeInfo(@TypeOf(c.av_log_set_callback)).@"fn".param_types[0].?).optional.child;
/// How the C library passes the arguments of a format string on.
const Arguments = @typeInfo(@typeInfo(Callback).pointer.child).@"fn".param_types[3].?;

fn callback(context: ?*anyopaque, message_level: c_int, format: [*c]const u8, arguments: Arguments) callconv(.c) void {
    const mapped: Level = if (message_level <= c.AV_LOG_ERROR)
        .err
    else if (message_level <= c.AV_LOG_WARNING)
        .warn
    else if (message_level <= c.AV_LOG_INFO)
        .info
    else if (message_level <= c.AV_LOG_DEBUG)
        .debug
    else
        return;
    if (@backingInt(mapped) > @backingInt(level.load(.monotonic))) return;

    var line: [1024]u8 = undefined;
    var print_prefix: c_int = 1;
    const len = c.av_log_format_line2(context, message_level, format, arguments, &line, line.len, &print_prefix);
    if (len < 0) return;
    const text = std.mem.trimEnd(u8, line[0..@min(@as(usize, @intCast(len)), line.len - 1)], "\n");
    switch (mapped) {
        .quiet => unreachable,
        .err => log.err("{s}", .{text}),
        .warn => log.warn("{s}", .{text}),
        .info => log.info("{s}", .{text}),
        .debug => log.debug("{s}", .{text}),
    }
}

test "a message of FFmpeg passes through the callback" {
    // At the level `info` the message goes to `std.log.info`, which the
    // test runner drops, so this shows only that the arguments of a format
    // string cross the callback. A message under the level goes nowhere.
    setLevel(.info);
    defer setLevel(.quiet);
    c.av_log(null, c.AV_LOG_INFO, "the bindings log %d and %s\n", @as(c_int, 7), "text");
    c.av_log(null, c.AV_LOG_DEBUG, "under the level\n");
}
