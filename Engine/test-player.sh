#!/bin/bash
# Playback acceptance on the Builder: range-bridge Go tests, generated media
# on loopback SFTP/SMB/WebDAV/FTP/S3 fixtures, then StreamingAcceptanceTests
# in the iOS Simulator. Figures are simulator figures.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
bash Engine/build-library.sh
mkdir -p .airbuild/artifacts
# build-library.sh caches Engine/out. The generated media is several GB once
# every server has a copy, so it must never be in that cache: clear what an
# earlier run may have left, and clear it again on exit before the save.
clear_media() { rm -rf Engine/out/media Engine/out/native-fixtures Engine/out/fixture-root; }
clear_media
(cd Engine/src/rclone && CGO_ENABLED=1 go test ./wharfbridge/engine/ -run 'Range|Stream' -count=1 -v) 2>&1 | tee Engine/out/go-stream-tests.log

MEDIA="$ROOT/Engine/out/media"
bash Engine/fixtures/make-stream-media.sh "$MEDIA"

rm -rf Engine/out/native-fixtures Engine/out/fixture-root
mkdir -p Engine/out/native-fixtures/{sftp,smb} Engine/out/fixture-root/{webdav,ftp}
# Hard links: every server reads the same 2 GB file without extra copies.
for dir in Engine/out/native-fixtures/sftp Engine/out/native-fixtures/smb Engine/out/fixture-root/webdav Engine/out/fixture-root/ftp; do
  for f in "$MEDIA"/*; do
    [[ -f "$f" && "$(basename "$f")" != segment.mp4 ]] && ln "$f" "$dir/$(basename "$f")"
  done
done

python3 -m venv Engine/out/venv
Engine/out/venv/bin/pip -q install asyncssh impacket wsgidav cheroot pyftpdlib "moto[server]"
rm -f Engine/out/native-ready
Engine/out/venv/bin/python Engine/fixtures/sftp_fixture.py Engine/out/native-fixtures/sftp Engine/out/native-ready > Engine/out/player-sftp.log 2>&1 &
sftp_pid=$!
Engine/out/venv/bin/python Engine/fixtures/smb_fixture.py Engine/out/native-fixtures/smb 1445 > Engine/out/player-smb.log 2>&1 &
smb_pid=$!
Engine/out/venv/bin/python Engine/fixtures/additional_services.py > Engine/out/player-additional-services.log 2>&1 &
extra_pid=$!
trap 'kill "$extra_pid" "$sftp_pid" "$smb_pid" 2>/dev/null || true; clear_media' EXIT
python3 - <<'PY'
import socket,time
for port in (2222,1445,18080,12121,15000):
    for attempt in range(100):
        try:
            with socket.create_connection(('127.0.0.1',port),timeout=.2): break
        except OSError: time.sleep(.1)
    else: raise RuntimeError('Fixture did not start')
PY
Engine/out/venv/bin/python - "$MEDIA" <<'PYSETUP'
import sys, boto3
media = sys.argv[1]
client = boto3.client('s3', endpoint_url='http://127.0.0.1:15000', region_name='us-east-1', aws_access_key_id='fixture-access', aws_secret_access_key='fixture-secret')
client.create_bucket(Bucket='wharf-stream')
for name in ('medium.mp4', 'audio.m4a'):
    client.upload_file(f'{media}/{name}', 'wharf-stream', name)
print('S3 fixture objects uploaded')
PYSETUP

cp "$MEDIA/manifest.txt" .airbuild/artifacts/stream-media-manifest.txt
rm -rf .airbuild/artifacts/StreamResults.xcresult
TEST_RUNNER_WHARF_STREAM_FIXTURES="$MEDIA" \
TEST_RUNNER_WHARF_STREAM_REPORT="$ROOT/.airbuild/artifacts/stream-report.json" \
  airbuild-xcode test -project Wharf.xcodeproj -scheme Wharf \
    -resultBundlePath .airbuild/artifacts/StreamResults.xcresult \
    -only-testing:WharfTests/StreamingAcceptanceTests "$@"
