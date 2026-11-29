#!/bin/bash
set +x
source "$(dirname "$0")/wharf-cloud.sh"

if [[ $telegram_count != 0 ]]; then
  # Never reuse cached or locally generated identity material on a Cloud runner.
  rm -f -- "$identity"
  telegram_generator
  check_identity_file
  if tracked Engine/trust-package-macros.sh; then
    env -u WHARF_TELEGRAM_API_ID -u WHARF_TELEGRAM_API_HASH /bin/bash Engine/trust-package-macros.sh
  fi
fi

(
  unset WHARF_TELEGRAM_API_ID WHARF_TELEGRAM_API_HASH
  command -v python3 >/dev/null || fail 'the selected macOS image needs Python 3'
  xcrun --sdk iphoneos --find clang >/dev/null
  xcrun --sdk iphonesimulator --find clang >/dev/null
  export GOTOOLCHAIN=local
  go_supported() {
    local version
    version=$(go env GOVERSION 2>/dev/null) || return 1
    [[ $version =~ ^go([0-9]+)\.([0-9]+)(\.[0-9]+)?$ ]] || return 1
    (( BASH_REMATCH[1] > 1 || (BASH_REMATCH[1] == 1 && BASH_REMATCH[2] >= 26) ))
  }
  # Engine/go.mod alone is not the floor: the pinned rclone source needs Go 1.26.
  if ! go_supported; then
    command -v brew >/dev/null || fail 'install stable Go 1.26+ or select a Cloud image with Homebrew'
    brew install go@1.26
    go_prefix=$(brew --prefix go@1.26)
    export PATH="$go_prefix/bin:$PATH"
    go_supported || fail 'stable Go 1.26+ is required for the pinned rclone source'
  fi
  /bin/bash Engine/build-library.sh
  for sdk in iphoneos iphonesimulator; do
    archive="Engine/out/$sdk/libwharf.a"
    [[ -s "$archive" ]] || fail "dependency build did not produce $archive"
    xcrun lipo -verify_arch arm64 "$archive"
  done
)
