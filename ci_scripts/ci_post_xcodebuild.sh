#!/bin/bash
set +x
set -euo pipefail
[[ ${CI_XCODEBUILD_ACTION:-} == archive ]] || exit 0
# Xcode Cloud already reports an xcodebuild failure; there is no archive to inspect.
[[ ${CI_XCODEBUILD_EXIT_CODE:?} == 0 ]] || exit 0
source "$(dirname "$0")/wharf-cloud.sh"

share=no
if grep -q 'ad\.neko\.wharf\.share;' Wharf.xcodeproj/project.pbxproj; then share=yes; fi
if [[ $telegram_count != 0 ]]; then check_identity_file; fi
app="${CI_ARCHIVE_PATH:?}/Products/Applications/Wharf.app"
env -u WHARF_TELEGRAM_API_ID -u WHARF_TELEGRAM_API_HASH python3 -I ci_scripts/verify-archive.py "$app" "$share"
if [[ $telegram_count != 0 ]]; then
  [[ $(telegram_generator --check-binary "$app/Wharf") == true ]] || fail 'Telegram binary identity check failed for Wharf.app'
  if [[ $share == yes ]]; then
    [[ $(telegram_generator --check-binary "$app/PlugIns/WharfShare.appex/WharfShare") == true ]] || fail 'Telegram binary identity check failed for WharfShare.appex'
  fi
  echo 'Telegram: generated identity present; plaintext hash not found in archived executable(s).'
fi
