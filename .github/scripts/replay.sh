#!/bin/bash
# Run after build-for-testing; no installs, downloads or changes to a shared device.
set -euo pipefail
cd "$(dirname "$0")/../.."
umask 077
ulimit -c 0
exec python3 -I -B .github/scripts/replay.py
