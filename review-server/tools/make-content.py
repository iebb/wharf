#!/usr/bin/env python3
"""Builds review-server/content/ from our own generated sources.

    python3 -I tools/make-content.py IMAGE_DIR AUDIO_DIR

IMAGE_DIR holds the imagegen PNGs named below; AUDIO_DIR holds the AirBuild
audiogen songs "01 Dusty Lamp Hours.mp3" and so on. Needs ffmpeg.
"""
import os, shutil, struct, subprocess, sys, tempfile, json

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "content")

PHOTOS = [  # source stem, file name, capture time (local, no offset)
    ("harbour-morning", "Harbour Morning.jpg", "2026:09:06 06:42:10"),
    ("beach-dunes", "Beach Dunes.jpg", "2026:09:13 19:18:44"),
    ("garden-flowers", "Garden Flowers.jpg", "2026:09:21 11:05:02"),
    ("autumn-lane", "Autumn Lane.jpg", "2026:10:04 15:30:27"),
    ("river-bridge", "River Bridge.jpg", "2026:10:11 07:12:55"),
    ("market-fruit", "Market Fruit.jpg", "2026:10:18 10:44:31"),
    ("city-rain", "City Rain.jpg", "2026:10:25 18:21:09"),
    ("coffee-table", "Coffee Table.jpg", "2026:11:02 08:15:40"),
    ("mountain-lake", "Mountain Lake.jpg", "2026:11:08 13:02:18"),
    ("snowy-cabin", "Snowy Cabin.jpg", "2026:11:21 16:40:03"),
]

VIDEOS = [  # source stem, file name, motion
    ("harbour-morning", "Harbour Sunrise.mp4", "zoomin"),
    ("mountain-lake", "Mountain Lake Pan.mp4", "panright"),
    ("snowy-cabin", "Snowy Cabin.mp4", "zoomout"),
    ("market-fruit", "Market Stall.mp4", "panleft"),
]

SONGS = [  # source file, output name, artwork photo
    ("01 Dusty Lamp Hours.mp3", "01 Dusty Lamp Hours.mp3", "coffee-table"),
    ("02 Gravel Road Morning.mp3", "02 Gravel Road Morning.mp3", "autumn-lane"),
    ("03 Neon Overpass.mp3", "03 Neon Overpass.mp3", "city-rain"),
    ("04 Slow Tide Glass.mp3", "04 Slow Tide Glass.mp3", "beach-dunes"),
]
SONG_SECONDS = 40

LYRICS = """[ti:Dusty Lamp Hours]
[ar:Kitta Demo]
[al:Review Samples]
[by:Kitta Ltd]
[00:00.00]Dusty Lamp Hours
[00:04.00]A sample lyric file written for Wharf
[00:09.00]The lamp is low, the kettle hums
[00:14.00]Pages turn while the evening comes
[00:19.00]Every line here moves in time
[00:24.00]Shown beside the song in Wharf
[00:29.00]Tap a line to jump right there
[00:34.00]The record spins without a care
[00:37.00]Thanks for listening
"""


def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


# --- EXIF -----------------------------------------------------------------

ASCII, SHORT, LONG, UNDEF = 2, 3, 4, 7


def ifd_bytes(entries, start, next_ifd):
    """entries: [(tag, type, value)] -> bytes of the IFD placed at offset start (TIFF-relative)."""
    entries = sorted(entries)
    head = struct.pack("<H", len(entries))
    data_off = start + 2 + 12 * len(entries) + 4
    body, extra = b"", b""
    for tag, typ, value in entries:
        if typ == ASCII:
            raw = value.encode() + b"\0"
            count = len(raw)
        elif typ == UNDEF:
            raw = value
            count = len(raw)
        elif typ == SHORT:
            raw = struct.pack("<H", value)
            count = 1
        else:
            raw = struct.pack("<I", value)
            count = 1
        if len(raw) <= 4:
            body += struct.pack("<HHI", tag, typ, count) + raw.ljust(4, b"\0")
        else:
            body += struct.pack("<HHII", tag, typ, count, data_off + len(extra))
            extra += raw + (b"\0" if len(raw) % 2 else b"")
    return head + body + struct.pack("<I", next_ifd) + extra


def exif_segment(when, width, height, thumb):
    common = [
        (0x010F, ASCII, "Kitta Ltd"),
        (0x0110, ASCII, "AirBuild imagegen"),
        (0x0112, SHORT, 1),
        (0x0131, ASCII, "Wharf review sample"),
        (0x0132, ASCII, when),
        (0x013B, ASCII, "Kitta Ltd"),
        (0x8298, ASCII, "Copyright 2026 Kitta Ltd. AI-generated sample image."),
    ]
    exif = [
        (0x9000, UNDEF, b"0232"),
        (0x9003, ASCII, when),
        (0x9004, ASCII, when),
        (0xA001, SHORT, 1),
        (0xA002, LONG, width),
        (0xA003, LONG, height),
    ]
    # Lay out IFD0, then the Exif IFD, then IFD1 and the thumbnail; sizes don't
    # depend on offsets, so measure with placeholders first.
    ifd0_len = len(ifd_bytes(common + [(0x8769, LONG, 0)], 8, 0))
    exif_start = 8 + ifd0_len
    exif_len = len(ifd_bytes(exif, exif_start, 0))
    ifd1_start = exif_start + exif_len
    ifd1_len = len(ifd_bytes([(0x0103, SHORT, 6), (0x0201, LONG, 0), (0x0202, LONG, 0)], ifd1_start, 0))
    thumb_start = ifd1_start + ifd1_len
    tiff = b"II*\0" + struct.pack("<I", 8)
    tiff += ifd_bytes(common + [(0x8769, LONG, exif_start)], 8, ifd1_start)
    tiff += ifd_bytes(exif, exif_start, 0)
    tiff += ifd_bytes([(0x0103, SHORT, 6), (0x0201, LONG, thumb_start), (0x0202, LONG, len(thumb))], ifd1_start, 0)
    tiff += thumb
    payload = b"Exif\0\0" + tiff
    assert len(payload) + 2 < 65536
    return b"\xff\xe1" + struct.pack(">H", len(payload) + 2) + payload


def strip_app_segments(jpeg):
    """Drop APP0..APP15 after SOI; keep everything else."""
    assert jpeg[:2] == b"\xff\xd8"
    i, out = 2, b"\xff\xd8"
    while jpeg[i] == 0xFF and 0xE0 <= jpeg[i + 1] <= 0xEF:
        (length,) = struct.unpack(">H", jpeg[i + 2:i + 4])
        i += 2 + length
    return out, jpeg[i:]


def make_photo(src, dst, when, tmp):
    big = os.path.join(tmp, "big.jpg")
    small = os.path.join(tmp, "thumb.jpg")
    # Highest quality that keeps the photo under about 300 KB.
    for q in range(4, 15):
        run("ffmpeg", "-y", "-i", src, "-vf", "scale=1440:-2:flags=lanczos", "-q:v", str(q), big)
        if os.path.getsize(big) <= 300_000:
            break
    run("ffmpeg", "-y", "-i", src, "-vf", "scale=240:-2:flags=lanczos", "-q:v", "6", small)
    with open(big, "rb") as f:
        jpeg = f.read()
    with open(small, "rb") as f:
        thumb = f.read()
    w, h = probe_size(big)
    soi, rest = strip_app_segments(jpeg)
    with open(dst, "wb") as f:
        f.write(soi + exif_segment(when, w, h, thumb) + rest)


def probe_size(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height",
                          "-of", "csv=p=0", path], check=True, capture_output=True, text=True).stdout.strip()
    w, h = out.split(",")
    return int(w), int(h)


# --- Video ------------------------------------------------------------------

def make_video(src, dst, motion):
    seconds, fps = 6, 30
    frames = seconds * fps
    # Upscale first so zoompan moves smoothly instead of in whole-pixel steps.
    zp = {
        "zoomin": "z='1+0.25*on/%d':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)'" % frames,
        "zoomout": "z='1.25-0.25*on/%d':x='iw/2-(iw/zoom/2)':y='ih/2-(ih/zoom/2)'" % frames,
        "panright": "z=1.2:x='(iw-iw/zoom)*on/%d':y='ih/2-(ih/zoom/2)'" % frames,
        "panleft": "z=1.2:x='(iw-iw/zoom)*(1-on/%d)':y='ih/2-(ih/zoom/2)'" % frames,
    }[motion]
    vf = "scale=3840:-2,zoompan=%s:d=%d:s=1280x720:fps=%d,format=yuv420p" % (zp, frames, fps)
    run("ffmpeg", "-y", "-loop", "1", "-i", src,
        "-f", "lavfi", "-i", "sine=frequency=220:sample_rate=44100,volume=0.05,afade=t=in:d=1,afade=t=out:st=%d:d=1" % (seconds - 1),
        "-vf", vf, "-t", str(seconds), "-frames:v", str(frames),
        "-c:v", "libx264", "-profile:v", "high", "-level", "4.0", "-preset", "slow", "-b:v", "380k", "-maxrate", "600k", "-bufsize", "1200k",
        "-g", "30", "-c:a", "aac", "-b:a", "48k", "-ac", "1",
        "-metadata", "title=" + os.path.splitext(os.path.basename(dst))[0],
        "-metadata", "comment=Original sample video made by Kitta Ltd from AI-generated images",
        "-metadata", "copyright=2026 Kitta Ltd",
        "-movflags", "+faststart", "-shortest", dst)


# --- Music ------------------------------------------------------------------

def make_song(src, dst, art_src, track, tmp):
    art = os.path.join(tmp, "art.jpg")
    run("ffmpeg", "-y", "-i", art_src, "-vf", "crop=ih:ih,scale=400:400:flags=lanczos", "-q:v", "5", art)
    run("ffmpeg", "-y", "-i", src, "-i", art, "-map", "0:a", "-map", "1:v",
        "-t", str(SONG_SECONDS), "-af", "afade=t=out:st=%d:d=4" % (SONG_SECONDS - 4),
        "-c:a", "libmp3lame", "-b:a", "64k", "-ac", "2", "-c:v", "copy",
        "-map_metadata", "0", "-id3v2_version", "3",
        "-metadata", "comment=Original AI-generated instrumental by AirBuild audiogen for Kitta Ltd (shortened sample)",
        "-metadata", "copyright=2026 Kitta Ltd",
        "-metadata", "track=%d/%d" % (track, len(SONGS)),
        "-metadata:s:v", "title=Album cover", "-metadata:s:v", "comment=Cover (front)",
        "-disposition:v", "attached_pic", dst)


# --- Documents --------------------------------------------------------------

ABOUT_TXT = """About this sample location

This read-only WebDAV location holds sample files for trying Wharf, a file
manager for iPhone and iPad. Every file here was made by Kitta Ltd or
generated with AirBuild's AI tools for Kitta Ltd; none of it comes from anyone
else.

Things to try in Wharf:
- Open Photos to see pictures grouped by the month they were taken.
- Play a video in Videos and drag the scrubber to seek.
- Play "01 Dusty Lamp Hours" in Music to see its lyrics.
- Open the PDF and the Markdown file in Documents.
- Copy any file to On My iPhone.

This location is read-only, so adding, renaming or deleting files here is
refused by the server.
"""

GUIDE_MD = """# Wharf sample location

This WebDAV share is a **read-only** set of sample files for Wharf.

## Folders

| Folder | What's inside |
|---|---|
| Photos | Ten photos with capture dates from September to November 2026 |
| Videos | Four short H.264 videos |
| Music | Four tagged songs with cover art, one with a lyrics file |
| Documents | This guide, a PDF, a text file and a JSON file |

## Ownership

All content is original to Kitta Ltd. Images, music and the scenes in the
videos were generated with AirBuild's AI tools; the text was written for this
sample.

## Notes

- The server answers reads (`PROPFIND`, `GET`, `HEAD`) only.
- Writes such as uploads, new folders, renames and deletes return
  *403 Forbidden*.
"""

SAMPLE_JSON = {
    "name": "Wharf sample location",
    "owner": "Kitta Ltd",
    "readOnly": True,
    "protocol": "WebDAV",
    "folders": {
        "Photos": {"files": 10, "months": ["2026-09", "2026-10", "2026-11"]},
        "Videos": {"files": 4, "codec": "H.264", "seconds": 6},
        "Music": {"files": 4, "lyrics": "01 Dusty Lamp Hours.lrc"},
        "Documents": {"files": 4},
    },
    "content": "Original to Kitta Ltd; images and music AI-generated with AirBuild tools.",
}

PDF_LINES = [
    ("Helvetica-Bold", 22, "Wharf Quick Start"),
    ("Helvetica", 11, ""),
    ("Helvetica", 12, "Wharf is a file manager for iPhone and iPad. It connects to"),
    ("Helvetica", 12, "file servers and cloud storage you choose and lets you browse,"),
    ("Helvetica", 12, "preview, play and copy files."),
    ("Helvetica", 11, ""),
    ("Helvetica-Bold", 14, "Add a location"),
    ("Helvetica", 12, "1. Tap Add Location."),
    ("Helvetica", 12, "2. Choose WebDAV, SFTP, SMB, FTP or S3."),
    ("Helvetica", 12, "3. Enter the server address and, if needed, sign-in details."),
    ("Helvetica", 11, ""),
    ("Helvetica-Bold", 14, "Browse and preview"),
    ("Helvetica", 12, "Folders full of photos, videos or music switch to a media view"),
    ("Helvetica", 12, "automatically. Tap a file to open it; videos and songs stream."),
    ("Helvetica", 11, ""),
    ("Helvetica-Bold", 14, "Copy files"),
    ("Helvetica", 12, "Long-press a file and choose Copy To... to keep it on this device."),
    ("Helvetica", 11, ""),
    ("Helvetica", 10, "This sample document was written by Kitta Ltd for the Wharf"),
    ("Helvetica", 10, "sample location. Copyright 2026 Kitta Ltd."),
]


def pdf_escape(s):
    return s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")


def make_pdf(dst):
    lines = ["BT", "72 740 Td"]
    first = True
    for font, size, text in PDF_LINES:
        name = "/F2" if font.endswith("Bold") else "/F1"
        if not first:
            lines.append("0 -%d Td" % int(size * 1.6))
        first = False
        lines.append("%s %d Tf" % (name, size))
        if text:
            lines.append("(%s) Tj" % pdf_escape(text))
    lines.append("ET")
    stream = "\n".join(lines).encode()
    objs = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R /F2 5 0 R >> >> /Contents 6 0 R >>",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>",
        b"<< /Length %d >>\nstream\n" % len(stream) + stream + b"\nendstream",
        b"<< /Title (Wharf Quick Start) /Author (Kitta Ltd) /Creator (Kitta Ltd) >>",
    ]
    out = b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"
    offsets = []
    for i, body in enumerate(objs, 1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(objs) + 1)
    for off in offsets:
        out += b"%010d 00000 n \n" % off
    out += b"trailer\n<< /Size %d /Root 1 0 R /Info 7 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objs) + 1, xref)
    with open(dst, "wb") as f:
        f.write(out)


def main():
    images, audio = sys.argv[1], sys.argv[2]
    if os.path.exists(OUT):
        shutil.rmtree(OUT)
    for d in ("Photos", "Videos", "Music", "Documents"):
        os.makedirs(os.path.join(OUT, d))
    with tempfile.TemporaryDirectory() as tmp:
        for stem, name, when in PHOTOS:
            make_photo(os.path.join(images, stem + ".png"), os.path.join(OUT, "Photos", name), when, tmp)
        for stem, name, motion in VIDEOS:
            make_video(os.path.join(images, stem + ".png"), os.path.join(OUT, "Videos", name), motion)
        for track, (src, name, art) in enumerate(SONGS, 1):
            make_song(os.path.join(audio, src), os.path.join(OUT, "Music", name), os.path.join(images, art + ".png"), track, tmp)
    with open(os.path.join(OUT, "Music", "01 Dusty Lamp Hours.lrc"), "w") as f:
        f.write(LYRICS)
    docs = os.path.join(OUT, "Documents")
    make_pdf(os.path.join(docs, "Wharf Quick Start.pdf"))
    with open(os.path.join(docs, "About This Location.txt"), "w") as f:
        f.write(ABOUT_TXT)
    with open(os.path.join(docs, "Sample Guide.md"), "w") as f:
        f.write(GUIDE_MD)
    with open(os.path.join(docs, "sample-info.json"), "w") as f:
        json.dump(SAMPLE_JSON, f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    main()
