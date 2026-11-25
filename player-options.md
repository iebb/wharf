# Player options (phase 2)

## Decision

Playback is AVFoundation only. AVPlayer reads remote files through a loopback
HTTP range bridge in the Go engine (`Engine/core/stream.go`). No decoder,
demuxer or media library ships with the app. ffmpeg is used only on the
Builder to generate test media.

## Options considered

| Option | Formats | Cost | Verdict |
| --- | --- | --- | --- |
| AVFoundation + loopback range bridge | MP4/MOV/M4V, H.264, HEVC, AAC, MP3, ALAC, FLAC; Opus in Ogg on iOS 27 | No new dependency; native controls, Now Playing and AirPlay audio come free | **Chosen** |
| Download first, then play the local copy | Same | 2 GB before the first frame; storage pressure | Rejected: startup is unbounded |
| AVAssetResourceLoaderDelegate (custom scheme) | Same | Swift chunk-serving code with its own buffering; harder to test outside the app | Rejected: the bridge is testable from Go and over plain HTTP |
| Bundled libVLC / ffmpeg (MKV, AVI, WebM, DTS…) | Nearly everything | Large binary, LGPL/GPL obligations, non-native controls | Rejected for phase 2; MKV fails honestly instead |

## Bridge rules

- Binds `127.0.0.1` on a random port only while a file is open; it stops when
  the last session closes.
- Each file has a 256-bit random token in the path, compared in constant time.
  The URL never carries a host, user name, password, key or remote path.
- Requests with a `Host` other than `127.0.0.1` are refused (DNS rebinding).
  Only GET and HEAD are allowed. Request lines are never logged.
- Single `bytes=` ranges, including suffix ranges, are answered with 206 from
  rclone ranged reads. Unsatisfiable ranges get 416.
- Remote read errors are kept per session and mapped to the engine's causes
  (auth, offline, timeout, notfound, denied). The app says "This file's format
  isn't supported" only when AVFoundation reports a format error.
- AirPlay receivers can't reach the loopback bridge, so remote video plays on
  the device. Only its audio may be routed. The AirPlay control is shown only
  when another route exists.

## Format matrix (Builder simulator, local and SFTP)

Plays: AAC `.m4a`, MP3, ALAC, FLAC, Opus in Ogg (`.opus`), HEVC `.mov`, H.264 MP4.
Unsupported (honest error): Matroska `.mkv`.
Not verified: Opus in CAF. ffmpeg 9.1 couldn't write the fixture, so its row in
the report comes from an empty stub file, not a real CAF.
