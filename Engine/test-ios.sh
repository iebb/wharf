#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash Engine/build-library.sh
mkdir -p Engine/out/native-fixtures/{sftp,smb}
python3 -m venv Engine/out/venv
Engine/out/venv/bin/pip -q install asyncssh impacket wsgidav cheroot pyftpdlib "moto[server]"
printf 'hello from sftp\n' > Engine/out/native-fixtures/sftp/hello.txt
printf 'hello from smb\n' > Engine/out/native-fixtures/smb/hello.txt
rm -f Engine/out/native-ready
Engine/out/venv/bin/python Engine/fixtures/sftp_fixture.py Engine/out/native-fixtures/sftp Engine/out/native-ready > Engine/out/native-sftp.log 2>&1 &
sftp_pid=$!
Engine/out/venv/bin/python Engine/fixtures/smb_fixture.py Engine/out/native-fixtures/smb 1445 > Engine/out/native-smb.log 2>&1 &
smb_pid=$!
Engine/out/venv/bin/python Engine/fixtures/additional_services.py > Engine/out/native-additional-services.log 2>&1 &
extra_pid=$!
trap 'kill "$extra_pid" "$sftp_pid" "$smb_pid" 2>/dev/null || true' EXIT
python3 - <<'PY'
import socket,time
for port in (2222,1445,18080,12121,15000):
    for attempt in range(50):
        try:
            with socket.create_connection(('127.0.0.1',port),timeout=.2): break
        except OSError: time.sleep(.1)
    else: raise RuntimeError('Fixture did not start')
PY
Engine/out/venv/bin/python - <<'PYSETUP'
import boto3
client = boto3.client('s3', endpoint_url='http://127.0.0.1:15000', region_name='us-east-1', aws_access_key_id='fixture-access', aws_secret_access_key='fixture-secret')
client.create_bucket(Bucket='wharf-native')
PYSETUP
# Engine save safety: injected backend failures, and modes on the SFTP fixture.
(cd Engine/src/rclone && WHARF_SFTP_FIXTURE_ROOT="$PWD/../../out/native-fixtures/sftp" CGO_ENABLED=1 go test ./wharfbridge/engine/ -run 'Save' -count=1 -v) 2>&1 | tee Engine/out/go-save-tests.log
airbuild-xcode test -project Wharf.xcodeproj -scheme Wharf -resultBundlePath .airbuild/artifacts/TestResults.xcresult "$@"
