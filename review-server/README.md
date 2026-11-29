# Wharf sample location (review server)

A public, read-only WebDAV share of Wharf's own sample files, for App Review
and demos. It runs on AirHost as the Worker `wharf-samples`.

- Site: https://wharf-samples.airhost.site/ (says what it is)
- WebDAV URL: **https://wharf-samples.airhost.site/dav/**
- No account. Wharf's WebDAV form asks for a User Name: any value (e.g.
  `review`) works; leave Password empty. The server ignores credentials.

All content is original to Kitta Ltd: the photos and the scenes in the videos
were generated with AirBuild imagegen, the songs with AirBuild audiogen (music
made for Kitta Ltd, shortened here), and the text, lyrics and PDF were written
by Kitta Ltd for this share. Nothing here comes from a third party.

## What the server does

`worker/index.js`, plain ESM, no dependencies:

- `OPTIONS` → `DAV: 1`, `Allow: OPTIONS, GET, HEAD, PROPFIND`.
- `PROPFIND` with `Depth: 0` or `1` → `207` with displayname,
  getcontentlength, getcontenttype, getlastmodified, creationdate,
  resourcetype and getetag. `Depth: infinity` → `403 propfind-finite-depth`.
- `GET`/`HEAD` → `Accept-Ranges: bytes`, ETag, Last-Modified; a single
  `Range` (`a-b`, `a-`, `-n`) → `206` with `Content-Range`; out of range →
  `416`; `If-Range` and `If-None-Match` honoured.
- `PUT`, `DELETE`, `MOVE`, `COPY`, `MKCOL`, `PROPPATCH`, `LOCK`, `UNLOCK`,
  `POST`, `PATCH` → `403` with a DAV error body saying the location is
  read-only.

Files are not served as static `public/` assets: AirHost's static files ignore
`Range` and answer `HEAD` without a length. `tools/build.py` packs `content/`
into base64 modules (`worker/data/`, `worker/manifest.js`); a range request
decodes only the bytes it needs.

## Rebuild and deploy

```sh
# Only when changing the media; needs the imagegen PNGs and the songs.
python3 -I tools/make-content.py IMAGE_DIR AUDIO_DIR
python3 -I tools/build.py            # writes worker/manifest.js and worker/data/
workers deploy wharf-samples --dir worker --environment production
```

`worker/manifest.js` and `worker/data/` are generated and not committed. Keep
`content/` under about 6.5 MB: base64 adds a third, and a deploy may be at
most 10 MiB compressed.

## Contents (23 files, 5.5 MB)

Photos: 1440×960 JPEGs with EXIF DateTimeOriginal (September to November
2026) and an embedded thumbnail. Make "Kitta Ltd", Model "AirBuild imagegen".

| File | Taken | Size |
|---|---|---|
| Photos/Harbour Morning.jpg | 2026-09-06 06:42 | 281 KB |
| Photos/Beach Dunes.jpg | 2026-09-13 19:18 | 302 KB |
| Photos/Garden Flowers.jpg | 2026-09-21 11:05 | 258 KB |
| Photos/Autumn Lane.jpg | 2026-10-04 15:30 | 305 KB |
| Photos/River Bridge.jpg | 2026-10-11 07:12 | 284 KB |
| Photos/Market Fruit.jpg | 2026-10-18 10:44 | 287 KB |
| Photos/City Rain.jpg | 2026-10-25 18:21 | 305 KB |
| Photos/Coffee Table.jpg | 2026-11-02 08:15 | 171 KB |
| Photos/Mountain Lake.jpg | 2026-11-08 13:02 | 285 KB |
| Photos/Snowy Cabin.jpg | 2026-11-21 16:40 | 295 KB |

Videos: 6-second 1280×720 H.264 (High) MP4s with a quiet AAC tone, fast
start, made with ffmpeg pans and zooms over the photos above. Four files so
Wharf's Automatic view (at least 4 files, 70% one kind) opens the Videos view.

| File | Size |
|---|---|
| Videos/Harbour Sunrise.mp4 | 313 KB |
| Videos/Mountain Lake Pan.mp4 | 310 KB |
| Videos/Snowy Cabin.mp4 | 321 KB |
| Videos/Market Stall.mp4 | 304 KB |

Music: 40-second 64 kbps MP3s with ID3 title, artist "Kitta Demo", album
"Review Samples", track n/4, genre, and cover art cropped from the photos.

| File | Size |
|---|---|
| Music/01 Dusty Lamp Hours.mp3 | 348 KB |
| Music/01 Dusty Lamp Hours.lrc | 431 B (timed lyrics written for this share) |
| Music/02 Gravel Road Morning.mp3 | 391 KB |
| Music/03 Neon Overpass.mp3 | 392 KB |
| Music/04 Slow Tide Glass.mp3 | 352 KB |

Documents: text written by Kitta Ltd about Wharf.

| File | Size |
|---|---|
| Documents/Wharf Quick Start.pdf | 1.9 KB |
| Documents/About This Location.txt | 646 B |
| Documents/Sample Guide.md | 719 B |
| Documents/sample-info.json | 548 B |
