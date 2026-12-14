# zig-ffmpeg

Zig bindings of [FFmpeg](https://ffmpeg.org/) 9.1 for a player. A program
opens an MKV, MP4, WebM, Ogg, WAV, FLAC or MP3 file and gets its decoded
pictures and audio samples with their times.

The bindings fetch FFmpeg from the repository `ffmpeg`, which builds it with
`zig build` and holds no bindings. That repository is the one FFmpeg
dependency here, and a project that wants FFmpeg only as a C library fetches
it alone.

The bindings follow Zig master, and `build.zig.zon` names the oldest compiler
that builds them.

## What a caller can do

- **Open a file** from a path with `Demuxer.openPath`, or from a
  `*std.Io.Reader` with `Demuxer.openReader`, with a way to seek when the
  reader has one. A file that is decrypted as it streams never has to lie on
  disk.
- **List the streams** with `Demuxer.stream`: kind, codec, size, frame rate,
  sample rate, channel layout, duration, the turn a phone asks for, the
  shape of a pixel, the language and the title of a track, whether the file
  marks it as the default, and whether it is a cover and no video.
- **Read packets** with `Demuxer.readPacket`, **decode** them with a
  `Decoder`, **seek** to a time with `Demuxer.seek`, and reach the end with
  `false` and no error.
- **Read a picture** from a `Frame`: size, pixel format, each plane with its
  stride, color space and range, and its time as a `std.Io.Duration` from the
  start of its stream, or from the start of the file with
  `Decoder.Options.origin`, so that the streams of a file share one clock. A
  `PixelFormat` says the depth of its samples and where its colour
  differences are.
- **Convert** a picture to RGBA, or to two planes at the depth and with the
  colour differences it has, from NV12 to P416, with a `Scaler`, and audio to
  interleaved `f32` at a rate the caller names with a `Resampler`, both into
  buffers the caller owns.
- **Play sound at another speed** with a `Tempo`, which takes interleaved
  `f32` and gives it faster or slower at the pitch it has, through FFmpeg's
  filter `atempo`, from half the speed to a hundred times it.
- **Decode on a GPU.** `vulkan.Device.init` wraps the caller's Vulkan
  instance, physical device, device and queue families, and a `Decoder` given
  that device decodes H.264, HEVC, AV1 and VP9 on it. `Decoder.acceleration`
  says whether the device took the codec or FFmpeg decodes in software, and
  `Frame.vulkan` hands out the `VkImage`s of a picture with their format,
  layout and semaphore, so that a renderer shows it with no copy.
- **Errors** are the error set `Error`, mapped from FFmpeg's codes. A code
  with no name there comes out as `error.Unexpected` after it is logged.
- **FFmpeg's log** goes to `std.log` under the scope `ffmpeg`, once
  `log.setLevel` asks for it. It is quiet by default.

FFmpeg allocates what it makes with its own `av_malloc`. A function takes an
allocator only where the bindings allocate, and the doc comment of each type
says what FFmpeg allocates behind it. Nothing is kept for the whole process
but the level of the log, since FFmpeg has one log for the process.

Every use of FFmpeg's C is in `src/ffi`, and the build translates the headers
there with the forge's `translate-c`. No C type, C pointer or translated name
reaches a caller. Vulkan handles cross as numbers, since a caller has its own
translation of Vulkan's headers.

## An example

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

The build compiles this file, `examples/first_picture.zig`, as a test, and a
test holds this README to it.

## Options

They are the options of the build of FFmpeg, passed through to it. `zig
build` takes each on its command line, and a program that fetches the
bindings gives each to `b.dependency`, as "Use" shows.

| Option | Default | What it does |
|---|---|---|
| `-Dvulkan` | on for Linux and Windows | Vulkan video decoding, and `vulkan.Device`. Off, `vulkan.Device.init` returns `error.Unsupported`. |
| `-Ddav1d` | on | AV1 in software through dav1d. |
| `-Dvaapi` | off | VA-API decoding in FFmpeg, which links the system's libva. The bindings have no type for a VA-API device yet. |
| `-Dgpl` | off | The parts of FFmpeg under the GPL. |

## Use

```
zig fetch --save=ffmpeg git+https://github.com/gro-a-tog/zig-ffmpeg#COMMIT
```

```zig
// build.zig
const ffmpeg = b.dependency("ffmpeg", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ffmpeg", ffmpeg.module("ffmpeg"));
```

The module links FFmpeg, so `exe` needs nothing more.

A program sets an option of the table above where it imports the package,
by the option's name:

```zig
const ffmpeg = b.dependency("ffmpeg", .{
    .target = target,
    .optimize = optimize,
    .gpl = true,
});
```

## Programs

`zig build` installs two programs.

- `streams [--decode] [--vulkan] FILE` prints the streams of a file. With
  `--decode` it decodes all of the file to nowhere and counts the frames, and
  with `--vulkan` it decodes the video on a GPU where it can.
- `frame [--vulkan] FILE SECONDS OUT.ppm` writes the picture that a video
  shows at a time as a PPM file.

## Tests

```
zig build test
```

The tests run on the clips of `samples/`: two seconds each of FFmpeg's test
pattern and of a tone, one clip for each container and codec above.
`samples/make.sh` made them with the FFmpeg the system has installed, and
wrote into `samples/frames.txt` the checksums of what that FFmpeg decodes
from them, which the tests hold this package's decoders to.

The Vulkan test needs a GPU whose driver decodes H.264 through Vulkan video,
and is skipped without one. It opens no window.

## What is not here

No encoder, no muxer, no filter graph, no network protocol, no audio output
and no subtitle decoding. The package exports no C interface of its own,
since it would only wrap FFmpeg's: a C program links FFmpeg from the build
repository.
