#!/bin/bash
# Protocol checks against builder-local fixtures. The Team simulator cannot
# reach 127.0.0.1 on the builder, so these run in this process, not in the app.
set -euo pipefail
cd "$(dirname "$0")/.."
bash Engine/build-library.sh
mkdir -p .airbuild/artifacts Engine/out/fixture-root
OUT="${1:-.airbuild/artifacts/protocol-report.json}"
python3 -m venv Engine/out/venv
Engine/out/venv/bin/pip -q install asyncssh impacket wsgidav cheroot pyftpdlib "moto[server]"
rm -rf Engine/out/fixture-root
mkdir -p Engine/out/fixture-root/sftp Engine/out/fixture-root/smb
printf 'hello from sftp\n' > Engine/out/fixture-root/sftp/hello.txt
printf 'hello from smb\n' > Engine/out/fixture-root/smb/hello.txt
python3 - <<'PY'
from pathlib import Path
p = Path("Engine/out/fixture-root/sftp/big.bin")
p.write_bytes(b"A" * (8 << 20))
PY
rm -f Engine/out/sftp-ready
Engine/out/venv/bin/python Engine/fixtures/sftp_fixture.py Engine/out/fixture-root/sftp Engine/out/sftp-ready > Engine/out/sftp.log 2>&1 &
sftp_pid=$!
Engine/out/venv/bin/python Engine/fixtures/smb_fixture.py Engine/out/fixture-root/smb 1445 > Engine/out/smb.log 2>&1 &
smb_pid=$!
Engine/out/venv/bin/python Engine/fixtures/additional_services.py > Engine/out/additional-services.log 2>&1 &
extra_pid=$!
cleanup() { kill "$extra_pid" "$sftp_pid" "$smb_pid" 2>/dev/null || true; }
trap cleanup EXIT
for _ in $(seq 1 40); do
  if [[ -f Engine/out/sftp-ready ]]; then
    break
  fi
  sleep 0.25
done
Engine/out/venv/bin/python Engine/verify_extended_protocols.py "$OUT" Engine/out/verify
echo "protocol report: $OUT"
