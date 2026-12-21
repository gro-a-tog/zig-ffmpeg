//! A queue lock for the tests: one lock for every queue of a device,
//! which counts how often FFmpeg took it and gave it back. It stands in
//! for the lock a renderer keeps on the queue it shares with FFmpeg.

const std = @import("std");
const vulkan = @import("vulkan.zig");

const CountedLock = @This();

is_held: std.atomic.Value(bool),
lock_count: std.atomic.Value(usize),
unlock_count: std.atomic.Value(usize),

pub const init: CountedLock = .{
    .is_held = .init(false),
    .lock_count = .init(0),
    .unlock_count = .init(0),
};

/// The lock as `vulkan.Device.Options` takes it. `counted` must outlive
/// the device.
pub fn queueLock(counted: *CountedLock) vulkan.Device.QueueLock {
    return .{ .context = counted, .lock = &lock, .unlock = &unlock };
}

fn lock(context: ?*anyopaque, queue_family: u32, index: u32) void {
    _ = queue_family;
    _ = index;
    const counted: *CountedLock = @ptrCast(@alignCast(context.?));
    // FFmpeg calls from its own threads, which no `std.Io` runs, and
    // holds the lock for one submission.
    while (counted.is_held.swap(true, .acquire)) std.atomic.spinLoopHint();
    _ = counted.lock_count.fetchAdd(1, .monotonic);
}

fn unlock(context: ?*anyopaque, queue_family: u32, index: u32) void {
    _ = queue_family;
    _ = index;
    const counted: *CountedLock = @ptrCast(@alignCast(context.?));
    _ = counted.unlock_count.fetchAdd(1, .monotonic);
    counted.is_held.store(false, .release);
}
