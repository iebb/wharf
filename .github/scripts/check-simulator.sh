#!/bin/bash
# Focused, self-contained app tests. No production service, identity or signing assets.
set -euo pipefail
suites=(
  ShareSessionTests DownloadTransferTests VideoPlaybackTests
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
xcrun xcresulttool get test-results tests --path "$result" > "$RUNNER_TEMP/test-tree.json"
python3 - "$RUNNER_TEMP/summary.json" "$RUNNER_TEMP/test-tree.json" <<'PY'
import json, os, sys
summary = json.load(open(sys.argv[1]))
passed = summary['passedTests']
if passed < 267 or summary['failedTests'] or summary['skippedTests']:
    raise SystemExit('Too few tests ran or some checks failed')
# An increased total in some other suite cannot substitute for any of these tests.
required = {
    'ShareSessionTests': ['tryAgainSkipsUnconfirmedSends', 'tryAgainIsHiddenWhenOnlyUnconfirmedSendsRemain'],
    'DownloadTransferTests': ['explicitRetryRetainsLocalDirectoryAndExactSourceWithoutAReplaceDecision',
                              'replaceRequiresAFreshExactBasename', 'sameSizeReplacementDoesNotRevealAsAnOlderDownload'],
    'VideoPlaybackTests': ['pipStopClosesUnlessTheOriginalInterfaceWasActuallyRestored',
                           'sharedPlayerSurvivesRehostingAndRejectsAnOldItemClose', 'closingAnAdvancingVideoReleasesPlayback'],
}

def passed_nodes(node, parents=''):
    path = parents + '/' + (node.get('name') or '') + '/' + (node.get('nodeIdentifier') or '')
    if (node.get('result') or '').lower() == 'passed':
        yield path
    for child in node.get('children') or []:
        yield from passed_nodes(child, path)

nodes = [n for root in json.load(open(sys.argv[2]))['testNodes'] for n in passed_nodes(root)]
for suite, names in required.items():
    for name in names:
        if not any(suite in path and name in path for path in nodes):
            raise SystemExit(f'Missing passing case: {suite}/{name}')
    print(f'Confirmed required cases: {suite} ({len(names)})')
print(f'Simulator app checks: {passed} passed; none failed or skipped')
with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as out:
    print(f"Simulator: {passed} passed, {summary['skippedTests']} skipped", file=out)
PY
