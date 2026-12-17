#!/bin/bash
# Independent groups: a stuck test cannot hide results for another area.
set -euo pipefail
area=${1:?specify shares, files, covers, player or storage}
case "$area" in
  shares) suites=(ShareInboxTests ShareRecoveryTests ShareImportTests TelegramSendOwnerTests TelegramFileSelectionTests) ;;
  files) suites=(TransferRetryTests TextDecodingTests EditorSessionTests ViewerRouterTests
                 ViewerIdentityTests LocationRebindingTests PlayerShareExitTests FolderSelectionTests A11yViewersTests) ;;
  covers) suites=(MusicPresentationTests MusicSlotRevisionTests LocalEmbeddedCoverTests
                  TrackRowSourceTests TelegramMusicCoverTests) ;;
  player) suites=(MediaHistoryTests MediaLibraryHistoryTests MediaLibraryTests PlayerQueueTests
                  PlayerSectionTests MediaPlayerIntegrationTests A11yPlayerTests) ;;
  storage) suites=(CachedMusicConfirmationTests CachedMusicPresentationTests CachedRecordingIdentityTests
                   OfflinePlaybackRefreshTests OfflinePlaybackStoreTests PlayedMusicCaptureTests OfflinePlaybackRoutingTests) ;;
  *) exit 2 ;;
esac
selected=()
for suite in "${suites[@]}"; do selected+=("-only-testing:WharfTests/$suite"); done
result="$RUNNER_TEMP/WharfChecks-$area.xcresult"
xcodebuild test-without-building -project Wharf.xcodeproj -scheme Wharf \
  -destination "$DESTINATION" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
  -onlyUsePackageVersionsFromResolvedFile -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
  -resultBundlePath "$result" "${selected[@]}"
xcrun xcresulttool get test-results summary --path "$result" > "$RUNNER_TEMP/$area-summary.json"
python3 - "$RUNNER_TEMP/$area-summary.json" "${#suites[@]}" "$area" <<'PY'
import json, os, sys
summary = json.load(open(sys.argv[1]))
passed = summary['passedTests']
if passed < int(sys.argv[2]) or summary['failedTests']:
    raise SystemExit('Too few tests ran or some checks failed')
message = f"{sys.argv[3]}: {passed} passed, {summary['skippedTests']} skipped"
print(message)
with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as out:
    print(message, file=out)
PY
