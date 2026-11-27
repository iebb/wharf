"""Builder-only folders for MediaRemoteCostTests: 500 camera-style JPEGs and
200 tagged songs, generated at test time and never committed.

usage: make-media-cost-fixtures.py OUT_DIR

Photos/  500 JPEGs, each with an Exif APP1 segment right after SOI holding
         DateTimeOriginal, OffsetTimeOriginal, Orientation and an IFD1 JPEG
         thumbnail (160x120), as cameras and phones write them.
Songs/   150 .mp3 (MPEG-1 Layer III, ID3v2.3 with APIC artwork) and 50 .m4a
         (AAC, iTunes ilst tags with covr artwork), 20 albums of 10 tracks.
Fallback/  photos with no embedded preview, read whole on Wi-Fi when 6 MB or
         smaller: a JPEG export, a PNG screenshot over one 4 MB read, a GIF and
         (when Pillow has it) a WebP; a 9 MB PNG over the cap; and one camera
         JPEG from Photos/, whose own preview keeps it header-only.
HEIC/    3 HEIC photos (HEVC, Exif item with DateTimeOriginal) taken in three
         different months, with file dates in three other months, so month
         headers show which date was read.
manifest.json  counts, sizes and totals per folder.

Needs Pillow, pillow-heif, piexif, mutagen and ffmpeg (libmp3lame, aac).
"""
import datetime, io, json, os, random, shutil, subprocess, sys

import piexif
from mutagen.id3 import APIC, ID3, TALB, TDRC, TIT2, TPE1, TPE2, TPOS, TRCK
from mutagen.mp4 import MP4, MP4Cover
from PIL import Image, ImageDraw, features
from pillow_heif import register_heif_opener

register_heif_opener()

PHOTOS, SONGS, ALBUMS = 500, 200, 20
MIN_PHOTO, MIN_SONG = 1 << 20, 3 << 20
# MediaLimits.wholePhoto and MediaLimits.maxRangeBytes.
WHOLE_PHOTO, MAX_RANGE = 6 << 20, 4 << 20

out = os.path.abspath(sys.argv[1])
photos_dir, songs_dir, fallback_dir, heic_dir, work = (os.path.join(out, d) for d in ("Photos", "Songs", "Fallback", "HEIC", ".work"))
for d in (photos_dir, songs_dir, fallback_dir, heic_dir, work):
    os.makedirs(d, exist_ok=True)
rng = random.Random(20261127)


def noisy(width, height, seed):
    """Sensor-like content: random noise over a colour gradient, so JPEG
    sizes are those of a detailed photo rather than of a flat test card."""
    local = random.Random(seed)
    noise = Image.frombytes("RGB", (width, height), local.randbytes(width * height * 3))
    gradient = Image.linear_gradient("L").resize((width, height)).convert("RGB")
    tint = Image.new("RGB", (width, height), tuple(local.randrange(256) for _ in range(3)))
    return Image.blend(Image.blend(gradient, tint, 0.5), noise, 0.55)


# --- Photos ---------------------------------------------------------------
bases = []
for index in range(25):
    image = noisy(2016, 1512, index)
    encoded = io.BytesIO()
    image.save(encoded, "JPEG", quality=88)
    bases.append((encoded.getvalue(), image.resize((160, 120))))

start = datetime.datetime(2026, 11, 20, 18, 0, 0)
for index in range(PHOTOS):
    jpeg, small = bases[index % len(bases)]
    # A distinct thumbnail per file: a marker drawn at an index-dependent spot.
    thumb_image = small.copy()
    ImageDraw.Draw(thumb_image).rectangle([index % 140, (index * 7) % 100, index % 140 + 20, (index * 7) % 100 + 20], fill=(255, 255, 255))
    thumb = io.BytesIO()
    thumb_image.save(thumb, "JPEG", quality=80)
    taken = start - datetime.timedelta(hours=index * 37, minutes=rng.randrange(60))
    stamp = taken.strftime("%Y:%m:%d %H:%M:%S").encode()
    exif = piexif.dump({
        "0th": {
            piexif.ImageIFD.Make: b"Wharf Fixtures",
            piexif.ImageIFD.Model: b"Cost Camera",
            piexif.ImageIFD.Orientation: 1,
            piexif.ImageIFD.DateTime: stamp,
            piexif.ImageIFD.XResolution: (72, 1),
            piexif.ImageIFD.YResolution: (72, 1),
        },
        "Exif": {
            piexif.ExifIFD.DateTimeOriginal: stamp,
            piexif.ExifIFD.DateTimeDigitized: stamp,
            piexif.ExifIFD.OffsetTimeOriginal: b"+01:00",
            piexif.ExifIFD.PixelXDimension: 2016,
            piexif.ExifIFD.PixelYDimension: 1512,
        },
        "1st": {
            piexif.ImageIFD.Compression: 6,
            piexif.ImageIFD.XResolution: (72, 1),
            piexif.ImageIFD.YResolution: (72, 1),
        },
        "thumbnail": thumb.getvalue(),
    })
    output = io.BytesIO()
    piexif.insert(exif, jpeg, output)
    path = os.path.join(photos_dir, f"IMG_{index + 1:04d}.JPG")
    with open(path, "wb") as f:
        f.write(output.getvalue())
    when = taken.timestamp()
    os.utime(path, (when, when))

# --- Fallback -------------------------------------------------------------
shutil.copy2(os.path.join(photos_dir, "IMG_0001.JPG"), os.path.join(fallback_dir, "IMG_0001.JPG"))
noisy(2016, 1512, 900).save(os.path.join(fallback_dir, "Export.jpg"), "JPEG", quality=88)
# Stored, not deflated, so its size is known: 1600 x 1200 x 3 plus filter bytes.
noisy(1600, 1200, 901).save(os.path.join(fallback_dir, "Screenshot.png"), "PNG", compress_level=0)
frames = [noisy(640, 480, 902 + i).convert("P") for i in range(2)]
frames[0].save(os.path.join(fallback_dir, "Animation.gif"), save_all=True, append_images=frames[1:], duration=200, loop=0)
if features.check("webp"):
    noisy(1200, 900, 904).save(os.path.join(fallback_dir, "Photo.webp"), "WEBP", quality=80)
noisy(2016, 1512, 905).save(os.path.join(fallback_dir, "Large.png"), "PNG", compress_level=0)
fallback_sizes = {f: os.path.getsize(os.path.join(fallback_dir, f)) for f in os.listdir(fallback_dir)}
if not MAX_RANGE < fallback_sizes["Screenshot.png"] <= WHOLE_PHOTO or fallback_sizes["Large.png"] <= WHOLE_PHOTO:
    raise SystemExit(f"Fallback: sizes off the caps: {fallback_sizes}")
for name in ("Export.jpg", "Animation.gif", "Photo.webp"):
    if name in fallback_sizes and not 128 << 10 < fallback_sizes[name] <= WHOLE_PHOTO:
        raise SystemExit(f"Fallback: {name} is {fallback_sizes[name]} bytes")

# --- HEIC -----------------------------------------------------------------
# Name, taken (UTC, mid-month so no time zone moves it) and file date: the
# file dates fall in other months, in the opposite order. Matches
# MediaRemoteCostTests.heicDatesComeFromHeaderReads.
HEIC_PHOTOS = (
    ("IMG_H001.HEIC", datetime.datetime(2025, 3, 14, 12, 0, 0), datetime.datetime(2026, 8, 20, 12, 0, 0)),
    ("IMG_H002.HEIC", datetime.datetime(2025, 7, 9, 12, 0, 0), datetime.datetime(2026, 6, 10, 12, 0, 0)),
    ("IMG_H003.HEIC", datetime.datetime(2025, 11, 21, 12, 0, 0), datetime.datetime(2026, 4, 5, 12, 0, 0)),
)
for index, (name, taken, modified) in enumerate(HEIC_PHOTOS):
    stamp = taken.strftime("%Y:%m:%d %H:%M:%S").encode()
    exif = piexif.dump({
        "0th": {piexif.ImageIFD.Make: b"Wharf Fixtures", piexif.ImageIFD.Orientation: 1, piexif.ImageIFD.DateTime: stamp},
        "Exif": {
            piexif.ExifIFD.DateTimeOriginal: stamp,
            piexif.ExifIFD.DateTimeDigitized: stamp,
            piexif.ExifIFD.OffsetTimeOriginal: b"+00:00",
        },
    })
    path = os.path.join(heic_dir, name)
    noisy(2016, 1512, 950 + index).save(path, "HEIF", quality=90, exif=exif)
    # The date must survive the encoder, or the test proves nothing.
    with Image.open(path) as check:
        found = piexif.load(check.info.get("exif") or b"Exif\0\0").get("Exif", {}).get(piexif.ExifIFD.DateTimeOriginal)
    with open(path, "rb") as f:
        brand = f.read(12)[8:12]
    if found != stamp or brand not in (b"heic", b"heix", b"mif1"):
        raise SystemExit(f"HEIC: {name} has date {found!r}, brand {brand!r}; wanted {stamp!r}")
    os.utime(path, (modified.timestamp(), modified.timestamp()))

# --- Songs ----------------------------------------------------------------
FF = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y"]
tones = []
for index, frequency in enumerate((220, 262, 330, 392, 440)):
    source = f"sine=frequency={frequency}:sample_rate=44100:duration=145"
    mp3 = os.path.join(work, f"tone{index}.mp3")
    m4a = os.path.join(work, f"tone{index}.m4a")
    subprocess.run(FF + ["-f", "lavfi", "-i", source, "-ac", "2", "-c:a", "libmp3lame", "-b:a", "192k", "-map_metadata", "-1", mp3], check=True)
    subprocess.run(FF + ["-f", "lavfi", "-i", source, "-ac", "2", "-c:a", "aac", "-b:a", "192k", "-map_metadata", "-1", m4a], check=True)
    tones.append((mp3, m4a))

covers = []
for album in range(ALBUMS):
    # Half the albums carry 500 px art, half 1000 px, as libraries mix both.
    side = 500 if album % 2 == 0 else 1000
    encoded = io.BytesIO()
    noisy(side, side, 1000 + album).save(encoded, "JPEG", quality=85)
    covers.append(encoded.getvalue())

for index in range(SONGS):
    album, track = divmod(index, SONGS // ALBUMS)
    mp3, m4a = tones[index % len(tones)]
    title, artist = f"Track {track + 1} of Album {album + 1}", f"Fixture Artist {album % 7 + 1}"
    album_name, year = f"Fixture Album {album + 1}", 2000 + album
    if index % 4 == 3:
        path = os.path.join(songs_dir, f"{index + 1:03d} {title}.m4a")
        shutil.copyfile(m4a, path)
        tags = MP4(path)
        tags["\xa9nam"], tags["\xa9ART"], tags["\xa9alb"], tags["aART"] = [title], [artist], [album_name], [artist]
        tags["trkn"], tags["disk"], tags["\xa9day"] = [(track + 1, 10)], [(1, 1)], [str(year)]
        tags["covr"] = [MP4Cover(covers[album], imageformat=MP4Cover.FORMAT_JPEG)]
        tags.save()
    else:
        path = os.path.join(songs_dir, f"{index + 1:03d} {title}.mp3")
        shutil.copyfile(mp3, path)
        tags = ID3()
        tags.add(TIT2(encoding=3, text=title))
        tags.add(TPE1(encoding=3, text=artist))
        tags.add(TPE2(encoding=3, text=artist))
        tags.add(TALB(encoding=3, text=album_name))
        tags.add(TRCK(encoding=3, text=f"{track + 1}/10"))
        tags.add(TPOS(encoding=3, text="1/1"))
        tags.add(TDRC(encoding=3, text=str(year)))
        tags.add(APIC(encoding=3, mime="image/jpeg", type=3, desc="Cover", data=covers[album]))
        tags.save(path, v2_version=3)

shutil.rmtree(work)

manifest = {}
for name, folder, minimum in (("Photos", photos_dir, MIN_PHOTO), ("Songs", songs_dir, MIN_SONG), ("Fallback", fallback_dir, 1), ("HEIC", heic_dir, MIN_PHOTO)):
    sizes = {f: os.path.getsize(os.path.join(folder, f)) for f in sorted(os.listdir(folder))}
    small = [f for f, s in sizes.items() if s < minimum]
    if small:
        raise SystemExit(f"{name}: {len(small)} files under {minimum} bytes, e.g. {small[:3]}")
    manifest[name] = {
        "files": len(sizes),
        "totalBytes": sum(sizes.values()),
        "minBytes": min(sizes.values()),
        "maxBytes": max(sizes.values()),
        "extensions": sorted({os.path.splitext(f)[1].lower() for f in sizes}),
    }
with open(os.path.join(out, "manifest.json"), "w") as f:
    json.dump(manifest, f, indent=2, sort_keys=True)
print(json.dumps(manifest, sort_keys=True))
