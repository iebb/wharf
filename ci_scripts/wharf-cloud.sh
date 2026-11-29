# Shared by the Xcode Cloud hooks. Do not trace commands that use workflow secrets.
set +x
set -euo pipefail

fail() { printf 'error: Wharf Xcode Cloud: %s\n' "$*" >&2; exit 1; }

cd "${CI_PRIMARY_REPOSITORY_PATH:?Xcode Cloud did not set CI_PRIMARY_REPOSITORY_PATH}"
tracked() { git ls-files --error-unmatch -- "$1" >/dev/null 2>&1; }

tracked Wharf.xcodeproj/project.pbxproj || fail 'expected the tracked Wharf project in the primary repository'
for manifest in airbuild.yaml .airbuild/airbuild.yaml; do
  if tracked "$manifest"; then fail "$manifest must stay out of Git"; fi
done

identity=Wharf/Generated/TelegramAppIdentity+Embedded.swift
if tracked "$identity"; then fail 'the generated Telegram identity must stay out of Git'; fi

# Master initially has none of these. Partial integration is a configuration error,
# not an excuse to archive a Telegram build with the feature unconfigured.
telegram_files=(Engine/generate-telegram-identity.sh Wharf/TelegramAppIdentity.swift
  Wharf/TelegramCredentialProvider.swift Packages/WharfTelegram/Package.swift)
telegram_count=0
for path in "${telegram_files[@]}"; do
  if tracked "$path"; then
    [[ -f "$path" ]] || fail "tracked dependency source missing: $path"
    telegram_count=$((telegram_count + 1))
  fi
done
if [[ $telegram_count != 0 && $telegram_count != ${#telegram_files[@]} ]] ||
   { [[ $telegram_count == 0 ]] && grep -q 'WharfTelegram' Wharf.xcodeproj/project.pbxproj; }; then
  fail 'incomplete tracked Telegram integration; do not distribute this source'
fi
if [[ $telegram_count != 0 ]]; then
  grep -q 'WharfTelegram' Wharf.xcodeproj/project.pbxproj || fail 'Telegram sources are not wired into the project'
  # These substitutions are not traced or passed as arguments to executables.
  [[ ${WHARF_TELEGRAM_API_ID:-} =~ ^[1-9][0-9]{0,9}$ ]] &&
    (( WHARF_TELEGRAM_API_ID <= 2147483647 )) || fail 'set the Xcode Cloud secret WHARF_TELEGRAM_API_ID to a positive 32-bit ID'
  [[ ${WHARF_TELEGRAM_API_HASH:-} =~ ^[0-9A-Fa-f]{32}$ ]] || fail 'set the Xcode Cloud secret WHARF_TELEGRAM_API_HASH to a 32-digit hex hash'
fi

telegram_generator() {
  # Adapt the tracked generator's existing password-book interface only for this
  # process. No installed password book, credential store or network is used.
  PATH="$PWD/ci_scripts/telegram-env:$PATH" /bin/bash Engine/generate-telegram-identity.sh "$@"
}

check_identity_file() {
  [[ -s "$identity" && ! -L "$identity" ]] && git check-ignore -q -- "$identity" ||
    fail 'the Telegram generator did not produce an ignored, nonempty source file'
}
