#!/bin/sh
# Makes the clips of this directory, and frames.txt, with the FFmpeg that
# the system has installed and never with the one the package builds, so
# that the tests set the package's decoders against another build's. The
# clips here were made with FFmpeg 8.1.3.
#
# Each clip is two seconds of FFmpeg's test pattern `testsrc2` at 320x240
# and 25 frames a second, of a 440 Hz tone from `sine`, or of both.
#
# Two clips need more than the system's FFmpeg has. It has no software
# encoder for HEVC, so hevc_opus.mkv comes from its Vulkan encoder and
# needs a GPU that encodes HEVC. It has no encoder for AV1, so the AV1
# stream comes from `aomenc` of libaom, and FFmpeg only puts it in a file.
#
# Run it from anywhere: sh samples/make.sh
set -eu
cd "$(dirname "$0")"

# No window opens, and none may open on a desktop.
export WAYLAND_DISPLAY=no-compositor-serves-this
unset DISPLAY

ff() {
    ffmpeg -hide_banner -loglevel error -nostdin -y "$@"
}
video="-f lavfi -i testsrc2=size=320x240:rate=25"
tone="-f lavfi -i sine=frequency=440:sample_rate=48000"
exact="-t 2 -map_metadata -1 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact"

# A key frame every twelve frames, so that a seek has frames to land on.
ff $video $tone $exact -c:v libx264 -preset veryfast -threads 1 -g 12 -pix_fmt yuv420p \
    -c:a aac -b:a 64k -ac 2 -movflags +faststart h264_aac.mp4
# The same pictures marked as turned, as a phone held upright writes them.
ff -display_rotation:v:0 -90 -i h264_aac.mp4 -map 0:v -c copy -map_metadata -1 -fflags +bitexact h264_rotated.mp4
ff $video $tone $exact -c:v libx264 -preset veryfast -threads 1 -g 12 -pix_fmt yuv420p \
    -c:a pcm_s16le -ac 2 h264_pcm.mov
ff -init_hw_device vulkan=gpu -filter_hw_device gpu $video $tone $exact \
    -vf format=nv12,hwupload -c:v hevc_vulkan -g 12 -c:a libopus -b:a 48k -ac 2 hevc_opus.mkv
ff $video $tone $exact -c:v libvpx -b:v 300k -g 12 -threads 1 -c:a libvorbis -ac 2 vp8_vorbis.webm
ff $video $tone $exact -c:v libvpx-vp9 -b:v 200k -g 12 -threads 1 -row-mt 0 -c:a libopus -b:a 48k -ac 2 vp9_opus.webm

ffmpeg -hide_banner -loglevel error -nostdin $video -t 2 -pix_fmt yuv420p -f yuv4mpegpipe - |
    aomenc --quiet --passes=1 --cpu-used=8 --threads=1 --kf-max-dist=12 --target-bitrate=200 --ivf -o av1.ivf -
ff -i av1.ivf $tone $exact -c:v copy -c:a libopus -b:a 48k -ac 2 av1_opus.mkv
rm av1.ivf

# A small file that says more of itself than the others: pixels that are
# 32:27 as wide as high, as a wide DVD has them, pictures of ten bits with
# colour differences for every two samples, which start half a second
# after the sound, and two sound tracks, of which the file marks the
# second as the default.
ff -itsoffset 0.5 -f lavfi -i testsrc2=size=96x64:rate=25 $tone -f lavfi -i sine=frequency=880:sample_rate=48000 \
    -map 0:v -map 1:a -map 2:a -t 1 -fflags +bitexact -flags:v +bitexact -flags:a +bitexact \
    -vf setsar=32/27 -c:v libx264 -preset veryfast -threads 1 -g 12 -pix_fmt yuv422p10le \
    -colorspace bt709 -color_range tv -c:a libopus -b:a 32k -ac 1 \
    -metadata:s:a:0 language=eng -metadata:s:a:0 title=Main -disposition:a:0 0 \
    -metadata:s:a:1 language=deu -metadata:s:a:1 title=Kommentar -disposition:a:1 default described.mkv
# A song with its cover: one picture attached to the sound.
ff -f lavfi -i testsrc2=size=64x64:rate=1 -frames:v 1 cover.png
ff $tone -i cover.png -map 0:a -map 1:v -t 1 -fflags +bitexact -flags:a +bitexact -c:a libmp3lame -b:a 32k -ac 1 \
    -c:v png -id3v2_version 3 -disposition:v attached_pic cover.mp3
rm cover.png

ff $tone $exact -c:a libvorbis -ac 2 vorbis.ogg
ff -f lavfi -i sine=frequency=440:sample_rate=44100 $exact -c:a pcm_s16le -ac 2 pcm.wav
ff -f lavfi -i sine=frequency=440:sample_rate=44100 $exact -c:a flac -ac 2 flac.flac
ff $tone $exact -c:a libmp3lame -b:a 64k -ac 2 mp3.mp3

# What the system's FFmpeg decodes from each clip: for a clip with video
# the MD5 of the bytes of its first picture and of its last, in the pixel
# format the decoder gives, and for a clip of lossless audio the MD5 of all
# its samples as the decoder gives them.
: > frames.txt
for clip in h264_aac.mp4 h264_rotated.mp4 h264_pcm.mov hevc_opus.mkv vp8_vorbis.webm vp9_opus.webm av1_opus.mkv; do
    count=$(ffprobe -v error -select_streams v:0 -count_frames -show_entries stream=nb_read_frames -of csv=p=0 "$clip" | cut -d, -f1)
    first=$(ffmpeg -hide_banner -loglevel error -nostdin -noautorotate -i "$clip" -map 0:v:0 -frames:v 1 -f rawvideo - | md5sum | cut -d' ' -f1)
    last=$(ffmpeg -hide_banner -loglevel error -nostdin -noautorotate -i "$clip" -map 0:v:0 -vf "select=eq(n\,$((count - 1)))" -fps_mode passthrough -f rawvideo - | md5sum | cut -d' ' -f1)
    echo "video $clip $count $first $last" >> frames.txt
done
for clip in pcm.wav flac.flac h264_pcm.mov; do
    samples=$(ffmpeg -hide_banner -loglevel error -nostdin -i "$clip" -map 0:a:0 -f s16le - | md5sum | cut -d' ' -f1)
    echo "audio $clip $samples" >> frames.txt
done
