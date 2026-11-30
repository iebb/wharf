#!/bin/bash
set +x
set -euo pipefail
[[ ${CI_XCODEBUILD_ACTION:-} == archive ]] || exit 0
# Xcode Cloud already reports an xcodebuild failure; there is no archive to inspect.
[[ ${CI_XCODEBUILD_EXIT_CODE:?} == 0 ]] || exit 0
# Keep inputs available to shell checks, but not to git, grep or other helpers.
export -n WHARF_TELEGRAM_API_ID WHARF_TELEGRAM_API_HASH
source "$(dirname "$0")/wharf-cloud.sh"

[[ $telegram_count != 0 ]] || fail 'the tracked Telegram integration is required for Wharf distribution'
check_identity_file
WHARF_TELEGRAM_API_ID="$WHARF_TELEGRAM_API_ID" WHARF_TELEGRAM_API_HASH="$WHARF_TELEGRAM_API_HASH" \
  python3 -I ci_scripts/verify-archive.py "$identity"
