#!/bin/bash
# Focused, self-contained app tests. No production service, identity or signing assets.
set -euo pipefail
suites=(
  TransferRetryTests TextDecodingTests EditorSessionTests ViewerRouterTests
  ViewerIdentityTests LocationRebindingTests PlayerShareExitTests FolderSelectionTests
  ShareInboxTests ShareRecoveryTests ShareImportTests TelegramSendOwnerTests
  MusicPresentationTests MusicSlotRevisionTests LocalEmbeddedCoverTests
  TrackRowSourceTests TelegramMusicCoverTests MediaHistoryTests MediaLibraryHistoryTests
  MediaLibraryTests PlayerQueueTests PlayerSectionTests CachedMusicConfirmationTests
  CachedMusicPresentationTests CachedRecordingIdentityTests OfflinePlaybackRefreshTests
  OfflinePlaybackStoreTests PlayedMusicCaptureTests MediaPlayerIntegrationTests
  OfflinePlaybackRoutingTests A11yPlayerTests A11yViewersTests TelegramFileSelectionTests
)
selected=()
for suite in "${suites[@]}"; do selected+=("-only-testing:WharfTests/$suite"); done
result="$RUNNER_TEMP/WharfChecks.xcresult"
xcodebuild test-without-building -project Wharf.xcodeproj -scheme Wharf \
  -destination "$DESTINATION" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
  -onlyUsePackageVersionsFromResolvedFile -parallel-testing-enabled NO \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
  -resultBundlePath "$result" "${selected[@]}"
xcrun xcresulttool get test-results summary --path "$result" > "$RUNNER_TEMP/summary.json"
python3 - "$RUNNER_TEMP/summary.json" <<'PY'
import json, os, sys
summary = json.load(open(sys.argv[1]))
passed = summary['passedTests']
if passed < 233 or summary['failedTests'] or summary['skippedTests']:
    raise SystemExit('Too few tests ran or some checks failed')
with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as out:
    print(f"Simulator: {passed} passed, {summary['skippedTests']} skipped", file=out)
PY
