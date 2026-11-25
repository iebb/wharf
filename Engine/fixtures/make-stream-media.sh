#!/bin/bash
# Builder-only test media for the streaming acceptance run. ffmpeg generates
# inputs here; it is never linked into or shipped with the app.
set -euo pipefail
OUT="$1"
mkdir -p "$OUT"
cd "$OUT"
command -v ffmpeg >/dev/null 2>&1 || brew install ffmpeg >/dev/null
FF=(ffmpeg -hide_banner -loglevel error -y)

# 20 s of 720p H.264 at a constant 16 Mbit/s, then looped by stream copy to
# about 2 GB with the movie header at the front, as a downloaded MP4 has it.
if [[ ! -f big.mp4 ]]; then
  "${FF[@]}" -f lavfi -i testsrc2=size=1280x720:rate=30 -f lavfi -i sine=frequency=440:sample_rate=48000 -t 20 \
    -c:v libx264 -preset ultrafast -pix_fmt yuv420p -g 60 -b:v 16M -minrate 16M -maxrate 16M -bufsize 16M -x264-params nal-hrd=cbr \
    -c:a aac -b:a 128k segment.mp4
  "${FF[@]}" -stream_loop 49 -i segment.mp4 -c copy -movflags +faststart big.mp4
fi
# A smaller copy of the same stream for the in-memory S3 fixture.
[[ -f medium.mp4 ]] || "${FF[@]}" -stream_loop 9 -i segment.mp4 -c copy -movflags +faststart medium.mp4

TONE=(-f lavfi -i sine=frequency=330:sample_rate=44100:duration=600)
# Two hours, so it is far larger than what AVPlayer buffers before it starts
# on a fast loopback link (a 10-minute file was fully buffered within 1 s).
[[ -f audio.m4a ]] || "${FF[@]}" -f lavfi -i sine=frequency=330:sample_rate=44100:duration=7200 -c:a aac -b:a 128k -metadata title="Fixture Tone" -metadata artist="Wharf Fixtures" audio.m4a
[[ -f audio.mp3 ]] || "${FF[@]}" "${TONE[@]}" -t 60 -c:a libmp3lame -b:a 192k audio.mp3 || echo "fixture audio.mp3 not produced"
[[ -f audio-alac.m4a ]] || "${FF[@]}" "${TONE[@]}" -t 60 -c:a alac audio-alac.m4a || echo "fixture audio-alac.m4a not produced"
[[ -f audio.flac ]] || "${FF[@]}" "${TONE[@]}" -t 60 -c:a flac audio.flac || echo "fixture audio.flac not produced"
[[ -f audio.opus ]] || "${FF[@]}" -f lavfi -i sine=frequency=330:sample_rate=48000:duration=60 -c:a libopus -b:a 96k audio.opus || echo "fixture audio.opus not produced"
[[ -f audio-opus.caf ]] || "${FF[@]}" -f lavfi -i sine=frequency=330:sample_rate=48000:duration=60 -c:a libopus -b:a 96k -f caf audio-opus.caf || echo "fixture audio-opus.caf not produced"
[[ -f hevc.mov ]] || "${FF[@]}" -i segment.mp4 -t 10 -c:v hevc_videotoolbox -b:v 4M -tag:v hvc1 -c:a copy hevc.mov || echo "fixture hevc.mov not produced"
# Same H.264/AAC streams in a Matroska container: AVFoundation doesn't open MKV.
[[ -f clip.mkv ]] || "${FF[@]}" -i segment.mp4 -c copy clip.mkv
ls -l > manifest.txt
for f in big.mp4 medium.mp4 audio.m4a clip.mkv; do ffprobe -v error -show_entries format=format_name,duration,size,bit_rate -of compact "$f" >> manifest.txt; done
cat manifest.txt
