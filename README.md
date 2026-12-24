# zig-ffmpeg

Zig bindings for [FFmpeg](https://ffmpeg.org/) 9.1, made for a media
player. A program opens an MKV, MP4, MOV, WebM, Ogg, WAV, FLAC or MP3 file
and gets its decoded pictures and audio samples with their timestamps.

The bindings get FFmpeg from the [ffmpeg](https://github.com/gro-a-tog/ffmpeg)
repository, which builds it from source with `zig build`. That is the only
FFmpeg dependency, and no system FFmpeg is needed. A project that wants
FFmpeg only as a C library can depend on that repository alone.

zig-ffmpeg follows Zig master. This version is tested with 0.18.0-dev.2015
([x86_64 Linux](https://ziglang.org/builds/zig-x86_64-linux-0.18.0-dev.2015+515fccac4.tar.xz)),
the newest build on ziglang.org on 2026-12-24.

## Features

- **Opening files.** `Demuxer.openPath` opens a file by its path.
  `Demuxer.openReader` reads a file through a `Source`, which is a
  `*std.Io.Reader` with a seek function when the reader can seek. A file
  that is decrypted as it streams never has to be on disk.
- **Stream information.** `Demuxer.stream` describes each stream: kind,
  codec, size, frame rate, sample rate, channel layout, duration, rotation
  in degrees from the display matrix, sample aspect ratio, language and
  title. It also says whether the file marks the stream as the default,
  and whether the stream is an attached picture, such as cover art,
  rather than video.
- **Reading and decoding.** `Demuxer.readPacket` reads packets, a
  `Decoder` decodes them, and `Demuxer.seek` seeks to a time. At the end of
  the file, `readPacket` returns `false`, not an error. After a seek, call
  `Decoder.flush` on each decoder of the file.
- **Pictures.** A `Frame` gives a picture's size, pixel format, planes
  with their strides, color space, range, transfer, primaries and chroma
  location. Its `time` is a `std.Io.Duration` from the start of its
  stream. With `Decoder.Options.origin` set to `.file`, it counts from the
  start of the file instead, so all streams of a file share one clock. A
  `PixelFormat` gives its bit depth and chroma subsampling.
- **Conversion.** A `Scaler` converts a picture to RGBA, or to a
  two-plane YUV format from NV12 to P416 that keeps the picture's bit
  depth and chroma subsampling. A `Resampler` converts audio to
  interleaved `f32` at a sample rate you choose. Both write into buffers
  that you own.
- **Playback speed.** A `Tempo` makes interleaved `f32` audio faster or
  slower without changing its pitch, through FFmpeg's `atempo` filter. The
  speed ranges from 0.5 to 100 times the original.
- **GPU decoding.** `vulkan.Device.init` wraps your Vulkan instance,
  physical device, logical device and queue families. A `Decoder` given
  that device decodes H.264, HEVC, AV1 and VP9 on it.
  `Decoder.acceleration` says whether the device took the codec or FFmpeg
  decodes in software. `Frame.vulkan` returns the `VkImage`s of a picture
  with their format, layout and semaphore, so a renderer can show the
  picture without a copy.
- **Errors.** FFmpeg's error codes map to the error set `Error`. The
  bindings log a code that has no name there and return
  `error.Unexpected`.
- **Logging.** FFmpeg's log goes to `std.log` under the scope `ffmpeg`
  once `log.setLevel` turns it on. It is off by default.

## Install

```sh
zig fetch --save=ffmpeg git+https://github.com/gro-a-tog/zig-ffmpeg#<commit>
```

The package's own name is `zig_ffmpeg`. `--save=ffmpeg` saves the
dependency as `ffmpeg`, the name the lines below use.

```zig
// build.zig
const ffmpeg = b.dependency("ffmpeg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ffmpeg", ffmpeg.module("ffmpeg"));
```

The module links FFmpeg, so `exe` needs nothing more.

## Options

The options pass through to the build of FFmpeg. `zig build` takes them
on the command line, and a program that depends on the bindings passes
them to `b.dependency` by name:

```zig
const ffmpeg = b.dependency("ffmpeg", .{
    .target = target,
    .optimize = optimize,
    .gpl = true,
});
```

| Option | Default | What it does |
|---|---|---|
| `-Dvulkan` | on for Linux and Windows | Builds Vulkan video decoding and `vulkan.Device`. When off, `vulkan.Device.init` returns `error.Unsupported`. |
| `-Ddav1d` | on | Builds AV1 decoding in software through dav1d. |
| `-Dvaapi` | off | Builds VA-API decoding in FFmpeg, which links the system's libva, libva-drm and libdrm. The bindings have no type for a VA-API device yet. |
| `-Dgpl` | off | Builds the parts of FFmpeg under the GPL. The whole library is then under the GPL, version 2 or later. |

## Usage

```zig
const std = @import("std");
const ffmpeg = @import("ffmpeg");

/// Decodes the first picture of the file at `path` into `rgba`, four
/// bytes for each pixel, and returns its size.
fn firstPicture(gpa: std.mem.Allocator, path: []const u8, rgba: *std.ArrayList(u8)) !struct { u32, u32 } {
    var demuxer: ffmpeg.Demuxer = try .openPath(gpa, path);
    defer demuxer.deinit();
    const index = demuxer.bestStream(.video) orelse return error.NoVideo;

    var decoder: ffmpeg.Decoder = try .init(&demuxer, index, .{});
    defer decoder.deinit();
    var packet: ffmpeg.Packet = try .init();
    defer packet.deinit();
    var frame: ffmpeg.Frame = try .init();
    defer frame.deinit();

    while (!try decoder.receive(&frame)) {
        if (!try demuxer.readPacket(&packet)) {
            try decoder.sendEnd();
            if (!try decoder.receive(&frame)) return error.NoPicture;
            break;
        }
        if (packet.streamIndex() == index) try decoder.send(&packet);
    }

    var scaler: ffmpeg.Scaler = .init(.{});
    defer scaler.deinit();
    const width = frame.width();
    const height = frame.height();
    try rgba.resize(gpa, ffmpeg.Scaler.Format.rgba.len(width, height));
    try scaler.convert(&frame, .tight(.rgba, rgba.items, width, height));
    return .{ width, height };
}

test firstPicture {
    const gpa = std.testing.allocator;
    var rgba: std.ArrayList(u8) = .empty;
    defer rgba.deinit(gpa);
    const width, const height = try firstPicture(gpa, "samples/h264_aac.mp4", &rgba);
    try std.testing.expectEqual(320, width);
    try std.testing.expectEqual(240, height);
    // Every pixel is opaque.
    try std.testing.expectEqual(255, rgba.items[3]);
}
```

The build compiles this file, `examples/first_picture.zig`, as a test, and
a test checks that this README shows it unchanged.

## Programs

`zig build` installs two programs:

- `streams [--decode] [--vulkan] FILE` prints the streams of a file. With
  `--decode`, it also decodes every frame of the file, discards the frames
  and counts them. With `--vulkan`, it decodes the video on a GPU where it
  can.
- `frame [--vulkan] FILE SECONDS OUT.ppm` writes the picture that a video
  shows at a given time as a PPM file. It does not apply the stream's
  rotation.

## Build and test

| Command | What it does |
|---|---|
| `zig build` | Builds FFmpeg and the bindings, and installs `streams` and `frame`. |
| `zig build test` | Runs the tests and the README example. |

The tests run on the clips in `samples/`, one for each container and codec
listed above. Each clip holds two seconds of FFmpeg's test pattern, of a
tone, or of both. `samples/make.sh` made them with the system's FFmpeg,
8.1.3, not with the one this package builds. It also wrote checksums of
the frames that FFmpeg decoded into `samples/frames.txt`, and the tests
compare this package's decoders against them.

The Vulkan tests need a GPU whose driver decodes H.264 through Vulkan
video, and they are skipped without one. They open no window.

## Memory and C

FFmpeg allocates its own objects with `av_malloc`. A function takes an
allocator only where the bindings themselves allocate, and the doc
comment of each type says what FFmpeg allocates behind it. The bindings
keep no state for the whole process except the log level, because FFmpeg
has one log for the whole process.

All use of FFmpeg's C API is in `src/ffi`. The build translates the
FFmpeg headers that `src/ffi` uses with
[translate-c](https://github.com/gro-a-tog/translate-c).
No C type, C pointer or translated name reaches a caller. Vulkan handles
cross the API as integers, since a caller has its own translation of
Vulkan's headers.

## Not included

The bindings have no encoding, no muxing, no general filter graph, no
network protocols, no audio output and no subtitle decoding.

The package exports no C API of its own, since it would only wrap
FFmpeg's. A C program links FFmpeg from the
[ffmpeg](https://github.com/gro-a-tog/ffmpeg) repository.

## License

MIT. See [LICENSE](LICENSE). The license covers the bindings.

FFmpeg itself is under the LGPL, version 2.1 or later. Built with
`-Dgpl`, it is under the GPL, version 2 or later.
