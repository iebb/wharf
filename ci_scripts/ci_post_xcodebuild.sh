#!/bin/bash
set +x
set -euo pipefail
[[ ${CI_XCODEBUILD_ACTION:-} == archive ]] || exit 0
# Xcode Cloud already reports an xcodebuild failure; there is no archive to inspect.
[[ ${CI_XCODEBUILD_EXIT_CODE:?} == 0 ]] || exit 0
source "$(dirname "$0")/wharf-cloud.sh"

if [[ $telegram_count != 0 ]]; then check_identity_file; fi
app="${CI_ARCHIVE_PATH:?}/Products/Applications/Wharf.app"
env -u WHARF_TELEGRAM_API_ID -u WHARF_TELEGRAM_API_HASH python3 -I ci_scripts/verify-archive.py "$app"
if [[ $telegram_count != 0 ]]; then
  [[ $(telegram_generator --check-binary "$app/Wharf") == true ]] || fail 'Telegram binary identity check failed for Wharf.app'
  for extension in "$app"/PlugIns/*.appex; do
    binary="$extension/$(basename "$extension" .appex)"
    [[ $(telegram_generator --check-binary "$binary") == true ]] || fail "Telegram check failed for ${extension##*/}"
  done
  echo 'Telegram: generated identity present; plaintext hash not found in archived executable(s).'
fi
