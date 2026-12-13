//! Decoding on a Vulkan device, and the images of a frame decoded there.
//!
//! The bindings name no type of Vulkan's headers: a caller has its own
//! translation of them, and Zig would not take one translation's handle
//! for another's. A handle crosses as a number, `@intFromPtr` of the
//! caller's handle one way and `@ptrFromInt` the other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const av = @import("av.zig");
const log = @import("log.zig");
const Frame = @import("Frame.zig");
const c = av.c;

/// Whether the build has Vulkan decoding, the option `vulkan`. Without it
/// `Device.init` and `Device.create` return `error.Unsupported`.
pub const enabled = build_options.vulkan;

/// A `VkInstance`.
pub const Instance = enum(usize) { null = 0, _ };
/// A `VkPhysicalDevice`.
pub const PhysicalDevice = enum(usize) { null = 0, _ };
/// A `VkDevice`.
pub const LogicalDevice = enum(usize) { null = 0, _ };
/// A `VkImage`.
pub const Image = enum(u64) { null = 0, _ };
/// A `VkSemaphore`.
pub const Semaphore = enum(u64) { null = 0, _ };

/// `vkGetInstanceProcAddr` of the loader the caller's instance came from.
pub const GetInstanceProcAddr = *const fn (instance: Instance, name: [*:0]const u8) callconv(.c) ?*const fn () callconv(.c) void;

/// The most queue families a device hands to FFmpeg.
pub const max_queue_families = 64;
/// The most images a picture has.
pub const max_images = 8;

/// One queue family of the device that FFmpeg may submit to.
pub const QueueFamily = struct {
    index: u32,
    /// How many queues of the family the device was created with.
    count: u32,
    flags: Flags,

    /// The `VkQueueFlagBits` that FFmpeg asks about.
    pub const Flags = struct {
        graphics: bool = false,
        compute: bool = false,
        transfer: bool = false,
        video_decode: bool = false,
    };
};

/// A Vulkan device that FFmpeg decodes on.
pub const Device = struct {
    handle: *Handle,
    /// The lists of extension names FFmpeg keeps pointers to.
    names: []const [*:0]const u8,
    /// The caller's queue lock, where FFmpeg's callbacks find it.
    shared: ?*Shared = null,
    gpa: ?Allocator,

    pub const Handle = opaque {};

    pub const Options = struct {
        instance: Instance,
        physical_device: PhysicalDevice,
        logical_device: LogicalDevice,
        get_instance_proc_addr: GetInstanceProcAddr,
        /// The extensions the instance was created with. The strings
        /// outlive the device.
        instance_extensions: []const [*:0]const u8 = &.{},
        /// The extensions the device was created with. FFmpeg decodes
        /// with the video extensions it finds here. The strings outlive
        /// the device.
        device_extensions: []const [*:0]const u8,
        /// The families FFmpeg may use. Decoding needs one with
        /// `video_decode`, and FFmpeg takes the codecs of that family
        /// from the physical device.
        queue_families: []const QueueFamily,
        /// The caller's lock on each queue, which FFmpeg then takes
        /// around every submission in place of a lock of its own, so that
        /// the caller and FFmpeg can submit to one queue. Null leaves
        /// FFmpeg its own locks, and the caller then submits to no queue
        /// of a family it lists here.
        queue_lock: ?QueueLock = null,
    };

    /// A lock on the queues of the device that the caller and FFmpeg
    /// share. FFmpeg calls both from its decoding threads.
    pub const QueueLock = struct {
        /// Passed back to both functions. It outlives the device.
        context: ?*anyopaque,
        lock: *const fn (context: ?*anyopaque, queue_family: u32, index: u32) void,
        unlock: *const fn (context: ?*anyopaque, queue_family: u32, index: u32) void,
    };

    /// What `user_opaque` of the device context points at.
    const Shared = struct { queue_lock: QueueLock };

    fn lockQueue(context: [*c]c.AVHWDeviceContext, queue_family: u32, index: u32) callconv(.c) void {
        const shared: *const Shared = @ptrCast(@alignCast(context.*.user_opaque.?));
        shared.queue_lock.lock(shared.queue_lock.context, queue_family, index);
    }

    fn unlockQueue(context: [*c]c.AVHWDeviceContext, queue_family: u32, index: u32) callconv(.c) void {
        const shared: *const Shared = @ptrCast(@alignCast(context.*.user_opaque.?));
        shared.queue_lock.unlock(shared.queue_lock.context, queue_family, index);
    }

    /// Wraps a device of the caller's, which outlives this and every
    /// decoder on it. FFmpeg destroys nothing the caller made. `gpa`
    /// holds the lists of names for FFmpeg.
    pub fn init(gpa: Allocator, wrapped: Options) (av.Error || Allocator.Error)!Device {
        if (!enabled) return error.Unsupported;
        if (wrapped.queue_families.len > max_queue_families) return error.InvalidArgument;
        log.install();

        const instance_count = wrapped.instance_extensions.len;
        const names = try gpa.alloc([*:0]const u8, instance_count + wrapped.device_extensions.len);
        errdefer gpa.free(names);
        @memcpy(names[0..instance_count], wrapped.instance_extensions);
        @memcpy(names[instance_count..], wrapped.device_extensions);

        var reference_: ?*c.AVBufferRef = c.av_hwdevice_ctx_alloc(c.AV_HWDEVICE_TYPE_VULKAN) orelse
            return error.OutOfMemory;
        errdefer c.av_buffer_unref(&reference_);
        const context = contextOf(reference_.?);
        context.get_proc_addr = @ptrCast(wrapped.get_instance_proc_addr);
        context.inst = @ptrFromInt(@backingInt(wrapped.instance));
        context.phys_dev = @ptrFromInt(@backingInt(wrapped.physical_device));
        context.act_dev = @ptrFromInt(@backingInt(wrapped.logical_device));
        context.enabled_inst_extensions = @ptrCast(names[0..instance_count].ptr);
        context.nb_enabled_inst_extensions = @intCast(instance_count);
        context.enabled_dev_extensions = @ptrCast(names[instance_count..].ptr);
        context.nb_enabled_dev_extensions = @intCast(wrapped.device_extensions.len);
        for (wrapped.queue_families, context.qf[0..wrapped.queue_families.len]) |family, *target| {
            var flags: c_uint = 0;
            if (family.flags.graphics) flags |= c.VK_QUEUE_GRAPHICS_BIT;
            if (family.flags.compute) flags |= c.VK_QUEUE_COMPUTE_BIT;
            if (family.flags.transfer) flags |= c.VK_QUEUE_TRANSFER_BIT;
            if (family.flags.video_decode) flags |= c.VK_QUEUE_VIDEO_DECODE_BIT_KHR;
            target.* = .{
                .idx = @intCast(family.index),
                .num = @intCast(family.count),
                .flags = @intCast(flags),
                .video_caps = 0,
            };
        }
        context.nb_qf = @intCast(wrapped.queue_families.len);
        var shared: ?*Shared = null;
        errdefer if (shared) |made| gpa.destroy(made);
        if (wrapped.queue_lock) |queue_lock| {
            shared = try gpa.create(Shared);
            shared.?.* = .{ .queue_lock = queue_lock };
            const device_context: *c.AVHWDeviceContext = @ptrCast(@alignCast(reference_.?.data));
            device_context.user_opaque = shared;
            context.lock_queue = &lockQueue;
            context.unlock_queue = &unlockQueue;
        }
        _ = try av.check(c.av_hwdevice_ctx_init(reference_));
        return .{ .handle = av.handleOf(Handle, reference_.?), .names = names, .shared = shared, .gpa = gpa };
    }

    /// Has FFmpeg load Vulkan and make a device of its own, with every
    /// extension it can use. FFmpeg destroys that device in `deinit`.
    /// It opens no window and no display.
    pub fn create() av.Error!Device {
        if (!enabled) return error.Unsupported;
        log.install();
        var reference_: ?*c.AVBufferRef = null;
        _ = try av.check(c.av_hwdevice_ctx_create(&reference_, c.AV_HWDEVICE_TYPE_VULKAN, null, null, 0));
        return .{ .handle = av.handleOf(Handle, reference_.?), .names = &.{}, .gpa = null };
    }

    pub fn deinit(device: *Device) void {
        var reference_: ?*c.AVBufferRef = av.raw(c.AVBufferRef, device.handle);
        c.av_buffer_unref(&reference_);
        if (device.gpa) |gpa| {
            gpa.free(device.names);
            if (device.shared) |shared| gpa.destroy(shared);
        }
        device.* = undefined;
    }

    /// Whether the device has a queue family that decodes `codec`.
    pub fn canDecode(device: *const Device, codec: av.Codec) bool {
        if (!enabled) return false;
        const operation: c_uint = switch (codec) {
            .h264 => c.VK_VIDEO_CODEC_OPERATION_DECODE_H264_BIT_KHR,
            .hevc => c.VK_VIDEO_CODEC_OPERATION_DECODE_H265_BIT_KHR,
            .av1 => c.VK_VIDEO_CODEC_OPERATION_DECODE_AV1_BIT_KHR,
            .vp9 => c.VK_VIDEO_CODEC_OPERATION_DECODE_VP9_BIT_KHR,
            else => return false,
        };
        const context = contextOf(av.raw(c.AVBufferRef, device.handle));
        for (context.qf[0..@intCast(context.nb_qf)]) |family| {
            if ((family.flags & c.VK_QUEUE_VIDEO_DECODE_BIT_KHR) != 0 and
                (family.video_caps & operation) != 0) return true;
        }
        return false;
    }

    /// What `init` takes to wrap this same device again, which lets a
    /// caller draw with a device that `create` made. The queue families
    /// go into `queue_family_buffer`, and the lists of names stay valid
    /// until `deinit`.
    pub fn options(device: *const Device, queue_family_buffer: *[max_queue_families]QueueFamily) Options {
        const context = contextOf(av.raw(c.AVBufferRef, device.handle));
        const count: usize = @intCast(context.nb_qf);
        for (context.qf[0..count], queue_family_buffer[0..count]) |family, *target| {
            target.* = .{
                .index = @intCast(family.idx),
                .count = @intCast(family.num),
                .flags = .{
                    .graphics = (family.flags & c.VK_QUEUE_GRAPHICS_BIT) != 0,
                    .compute = (family.flags & c.VK_QUEUE_COMPUTE_BIT) != 0,
                    .transfer = (family.flags & c.VK_QUEUE_TRANSFER_BIT) != 0,
                    .video_decode = (family.flags & c.VK_QUEUE_VIDEO_DECODE_BIT_KHR) != 0,
                },
            };
        }
        return .{
            .instance = @fromBackingInt(@intFromPtr(context.inst)),
            .physical_device = @fromBackingInt(@intFromPtr(context.phys_dev)),
            .logical_device = @fromBackingInt(@intFromPtr(context.act_dev)),
            .get_instance_proc_addr = @ptrCast(context.get_proc_addr.?),
            .instance_extensions = nameList(context.enabled_inst_extensions, context.nb_enabled_inst_extensions),
            .device_extensions = nameList(context.enabled_dev_extensions, context.nb_enabled_dev_extensions),
            .queue_families = queue_family_buffer[0..count],
        };
    }
};

/// The images of a frame that a Vulkan device decoded. FFmpeg owns them,
/// and they live as long as the frame.
pub const Picture = struct {
    frame: *FrameHandle,
    frames: *FramesHandle,
    width: u32,
    height: u32,
    /// The size of each image, which is the picture's rounded up to the
    /// blocks the codec works in: 1088 rows for a picture of 1080 in
    /// H.264. The picture is the top-left part of the image, so a caller
    /// that samples the image samples `width / image_width` of it across
    /// and `height / image_height` down.
    image_width: u32,
    image_height: u32,
    /// The layout the picture would have in memory, which says what the
    /// planes of the images hold: `nv12` for 8 bits, `p010le` for 10.
    software_format: av.PixelFormat,
    /// One image with a plane for luma and one for chroma, which is what
    /// a decoder makes, or an image for each plane.
    image_count: usize,
    /// The `VkImageUsageFlags` the images were created with.
    usage: u32,
    /// The `VkImageCreateFlags` the images were created with.
    create_flags: u32,
    /// The array layers of each image.
    layer_count: u32,

    pub const FrameHandle = opaque {};
    pub const FramesHandle = opaque {};

    /// One image and what FFmpeg last did with it.
    pub const ImageState = struct {
        image: Image,
        /// The `VkFormat` of the image.
        format: u32,
        /// The `VkImageLayout` the image is in.
        layout: u32,
        /// The `VkAccessFlags2` of the last use.
        access: u64,
        /// A timeline semaphore. The image is ready once it reaches
        /// `semaphore_value`.
        semaphore: Semaphore,
        semaphore_value: u64,
        /// The queue family that owns the image, or `VK_QUEUE_FAMILY_IGNORED`.
        queue_family: u32,
    };

    /// What a caller that used an image writes back, so that FFmpeg knows
    /// the state it left the image in.
    pub const ImageUpdate = struct {
        layout: u32,
        access: u64,
        /// The value the caller's submission signals the semaphore to.
        semaphore_value: u64,
        queue_family: u32,
    };

    /// Keeps FFmpeg's threads from the images while a caller reads their
    /// state, submits work that uses them, and writes the state back.
    pub fn lock(picture: Picture) void {
        const frames = av.raw(c.AVHWFramesContext, picture.frames);
        const vulkan_frames: *c.AVVulkanFramesContext = @ptrCast(@alignCast(frames.hwctx.?));
        vulkan_frames.lock_frame.?(frames, av.raw(c.AVVkFrame, picture.frame));
    }

    pub fn unlock(picture: Picture) void {
        const frames = av.raw(c.AVHWFramesContext, picture.frames);
        const vulkan_frames: *c.AVVulkanFramesContext = @ptrCast(@alignCast(frames.hwctx.?));
        vulkan_frames.unlock_frame.?(frames, av.raw(c.AVVkFrame, picture.frame));
    }

    /// Image `index` and its state. Asserts that `index` is under
    /// `image_count`. Hold the lock while the state matters.
    pub fn image(picture: Picture, index: usize) ImageState {
        std.debug.assert(index < picture.image_count);
        const frame = av.raw(c.AVVkFrame, picture.frame);
        const frames = av.raw(c.AVHWFramesContext, picture.frames);
        const vulkan_frames: *c.AVVulkanFramesContext = @ptrCast(@alignCast(frames.hwctx.?));
        return .{
            .image = @fromBackingInt(@intFromPtr(frame.img[index])),
            .format = @intCast(vulkan_frames.format[index]),
            .layout = @intCast(frame.layout[index]),
            .access = frame.access[index],
            .semaphore = @fromBackingInt(@intFromPtr(frame.sem[index])),
            .semaphore_value = frame.sem_value[index],
            .queue_family = frame.queue_family[index],
        };
    }

    /// Records what the caller did with image `index`. Hold the lock.
    pub fn update(picture: Picture, index: usize, new: ImageUpdate) void {
        std.debug.assert(index < picture.image_count);
        const frame = av.raw(c.AVVkFrame, picture.frame);
        frame.layout[index] = @intCast(new.layout);
        frame.access[index] = new.access;
        frame.sem_value[index] = new.semaphore_value;
        frame.queue_family[index] = new.queue_family;
    }
};

/// FFmpeg's reference to the device, for the decoder beside this file.
pub fn reference(device: *const Device) *c.AVBufferRef {
    return av.raw(c.AVBufferRef, device.handle);
}

/// The picture of `handle` when Vulkan holds it, for `Frame.vulkan`.
pub fn pictureOf(handle: *Frame.Handle) ?Picture {
    const frame = av.raw(c.AVFrame, handle);
    if (frame.format != c.AV_PIX_FMT_VULKAN or frame.hw_frames_ctx == null) return null;
    const frames: *c.AVHWFramesContext = @ptrCast(@alignCast(frame.hw_frames_ctx.*.data));
    const vulkan_frames: *c.AVVulkanFramesContext = @ptrCast(@alignCast(frames.hwctx.?));
    const vulkan_frame: *c.AVVkFrame = @ptrCast(@alignCast(frame.data[0]));
    var image_count: usize = 0;
    while (image_count < max_images and vulkan_frame.img[image_count] != null) image_count += 1;
    return .{
        .frame = av.handleOf(Picture.FrameHandle, vulkan_frame),
        .frames = av.handleOf(Picture.FramesHandle, frames),
        .width = @intCast(frame.width),
        .height = @intCast(frame.height),
        .image_width = @intCast(frames.width),
        .image_height = @intCast(frames.height),
        .software_format = @fromBackingInt(frames.sw_format),
        .image_count = image_count,
        .usage = @intCast(vulkan_frames.usage),
        .create_flags = vulkan_frames.img_flags,
        .layer_count = @intCast(vulkan_frames.nb_layers),
    };
}

/// A list of extension names of FFmpeg's as a slice.
fn nameList(list: [*c]const [*c]const u8, count: c_int) []const [*:0]const u8 {
    if (list == null or count <= 0) return &.{};
    const pointers: [*]const [*:0]const u8 = @ptrCast(list);
    return pointers[0..@intCast(count)];
}

fn contextOf(reference_: *c.AVBufferRef) *c.AVVulkanDeviceContext {
    const device: *c.AVHWDeviceContext = @ptrCast(@alignCast(reference_.data));
    return @ptrCast(@alignCast(device.hwctx.?));
}
