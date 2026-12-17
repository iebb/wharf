"""Opt-in synthetic media for Wharf's Debug shared-container override.

python3 Engine/fixtures/make-music-demo.py OUT [--lantern-cover Lantern-Row.jpg]
Needs only Python 3 and ffmpeg (libmp3lame, aac, flac, mjpeg). Omit the
original Quay Lines sleeve to leave Lantern Row unillustrated. OUT/Sleeves
is for inspection, not for copying into the music library or app bundle.

Later, on the macOS Builder with OUT present and a fresh Debug installation
in a dedicated simulator, set OUT and UDID and run before first launch:
    data=$(xcrun simctl get_app_container "$UDID" ad.neko.wharf data)
    root=$(mktemp -d "$data/tmp/music.XXXXXXXX")
    cp -R "$OUT/Wharf" "$root/"
    SIMCTL_CHILD_WHARF_SHARED_CONTAINER="$root" xcrun simctl launch "$UDID" ad.neko.wharf -lyrics.onlineConsent.v1 disabled
For HomeShareCaptures, set app.launchEnvironment["WHARF_SHARED_CONTAINER"]
to that root instead. Leave WHARF_UI_FIXTURES unset.
"""
import argparse
import math
from pathlib import Path
import subprocess


parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("out", type=Path, help="new or empty fixture directory")
parser.add_argument("--lantern-cover", type=Path, help="original Lantern Row test JPEG")
args = parser.parse_args()
out = args.out.resolve()
if out.exists() and (not out.is_dir() or any(out.iterdir())):
    parser.error(f"refusing to overwrite {out}")
if args.lantern_cover and not args.lantern_cover.is_file():
    parser.error("the Lantern Row sleeve must be a local file")

sleeves = out / "Sleeves"
music = out / "Wharf" / "Night Crossing"
studio = out / "Wharf" / "Studio Sessions"
for folder in (sleeves, music, studio):
    folder.mkdir(parents=True)


def ffmpeg(*options, data=None):
    subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-n", *options],
                   input=data, check=True)


# Original geometric prints. Encode from RGB so there is no font, image
# library or asset download. Keep JPEGs inside the 256 KiB header window.
def sleeve(name, palette, ink):
    colors = [bytes.fromhex(value) for value in palette.split()]
    pixels = bytearray()
    for y in range(768):
        for x in range(768):
            pixels.extend(colors[ink(x, y)])
    path = sleeves / (name + ".jpg")
    ffmpeg("-f", "rawvideo", "-pix_fmt", "rgb24", "-s", "768x768", "-i", "pipe:0",
           "-frames:v", "1", "-q:v", "2", "-pix_fmt", "yuvj420p", path, data=pixels)
    return path


def high_wire(x, y):
    if (x - 498)**2 + (y - 242)**2 < 152**2:
        return 4
    edge = y - abs(x - 240) * 0.58
    return 0 if edge < 120 else 1 + int((edge - 120) // 67) % 3


def saffron(x, y):
    arch = math.hypot(x - 384, min(0, y - 406))
    if arch > 334:
        return 0
    if arch > 158:
        return 1 + int(arch // 22) % 2
    return 3 if (x - 384)**2 + (y - 426)**2 < 107**2 else 4


def afterlight(x, y):
    if (x - 344)**2 + (y - 316)**2 < 216**2:
        return 4 if y < 290 or y % 24 < 15 else 3
    return sum(y > 420 + i * 104 + 74 * math.sin(x / 120 + i) for i in range(3))


def studio_cut(x, y):
    radius = math.hypot(x - 384, y - 384)
    if radius < 88:
        return 2
    return int((radius < 304) != (abs(x - y) < 80))


lantern = None
if args.lantern_cover:
    lantern = sleeves / "Lantern Row.jpg"
    ffmpeg("-f", "image2pipe", "-c:v", "mjpeg", "-i", "pipe:0", "-map_metadata", "-1",
           "-vf", "scale=768:768:flags=lanczos", "-frames:v", "1", "-q:v", "3", "-pix_fmt", "yuvj420p",
           lantern, data=args.lantern_cover.read_bytes())
wire = sleeve("High Wire", "062956 00baa7 136886 123761 b6ffed", high_wire)
arch = sleeve("Saffron", "ffe4a3 9f2d10 f27525 ffc632 501627", saffron)
dusk = sleeve("Afterlight", "5c2ba2 9e54dd 3b147a 160d3c ffa2ce", afterlight)
cut = sleeve("High Wire - Studio", "d3f364 122b22 ff6e51", studio_cut)


# Soft three-note pulse over a slower bass swell, a different key per file.
# Stream-copy the picture: ID3v2.3 APIC, iTunes ilst/covr or FLAC PICTURE.
def track(path, title, artist, album, cover, hz, seconds, *, corrupt=False):
    codec = {
        ".mp3": ["-c:a", "libmp3lame", "-b:a", "128k", "-id3v2_version", "3"],
        ".m4a": ["-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart"],
        ".flac": ["-c:a", "flac", "-sample_fmt", "s16"],
    }[path.suffix]
    source = (f"aevalsrc='0.14*sin(2*PI*{hz}*t*(1+0.5*mod(floor(t/0.75),3)))*sin(PI*t/0.75)^2"
              f"+0.05*sin(PI*{hz}*t)*sin(PI*t/3)^2':s=44100:d={seconds}")
    options = ["-f", "lavfi", "-i", source]
    if cover:
        options += ["-i", cover, "-map", "0:a", "-map", "1:v", "-c:v", "copy",
                    "-disposition:v:0", "attached_pic", "-metadata:s:v:0", "comment=Cover (front)"]
    tags = dict(title=title, artist=artist, album=album, album_artist=artist,
                track=str(int(path.name[:2])), disc="1", date="2026")
    options += ["-map_metadata", "-1"]
    for key, value in tags.items():
        options += ["-metadata", f"{key}={value}"]
    ffmpeg(*options, "-ac", "2", *codec, path)
    if corrupt:
        # Destroy only the JPEG payload; keep the APIC size, tags and audio frames intact.
        jpeg = cover.read_bytes()
        with path.open("r+b") as song:
            song.seek(song.read().index(jpeg))
            song.write(bytes(len(jpeg)))
    print(path.relative_to(out), path.stat().st_size)


track(music / "01 Lantern Row.m4a", "Lantern Row", "Quay Lines", "Harbour Lights", lantern, 220, 72)
(music / "01 Lantern Row.lrc").write_text("""[00:00.00]Lanterns bloom along the quay
[00:06.00]One by one they lean to sea
[00:12.00]Blue hills fold behind the town
[00:18.00]As the last sail tumbles down
[00:24.00]Take the turn by Lantern Row
[00:30.00]Where the ropes and shadows go
[00:36.00]Every window wakes in gold
[00:42.00]Every wave a story told
[00:48.00]Hear the hollow timber sing
[00:54.00]Hear the harbour bell begin
[01:00.00]One more light before we go
[01:06.00]All the way down Lantern Row
""", encoding="utf-8")
track(music / "02 High Wire.mp3", "High Wire", "Keelbird", "Crosswind", wire, 294, 39)
track(music / "03 Saffron.flac", "Saffron", "South Arcade", "Courtyard", arch, 262, 33)
track(music / "04 Low Water.m4a", "Low Water", "Firn & Fable", "Still Air", None, 196, 30)
track(music / "05 Afterlight.m4a", "All the Roads Behind the Harbour Turn to Silver When the Morning Comes",
      "Violet Foal", "Afterlight", dusk, 330, 42)
track(music / "06 Off Air.mp3", "Off Air", "Static Glass", "Radio Silence", wire, 247, 24, corrupt=True)
# Exact same filename and title, but different folder, sleeve, artist, audio and duration.
track(studio / "02 High Wire.mp3", "High Wire", "Fern Transit", "Studio Sessions", cut, 349, 27)
