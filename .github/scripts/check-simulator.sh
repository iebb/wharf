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
lane=${1:-standard}
if [[ "$lane" == artwork ]]; then
  # Select individual Swift Testing cases where a suite also covers saved copies or FLAC ranges.
  suites=(
    'MediaPlayerIntegrationTests/clockAdvancesWhileArtworkIsHeld()'
    'MediaPlayerIntegrationTests/lateArtworkCannotFollowSkip()'
    'MediaPlayerIntegrationTests/ordinaryEmbeddedArtworkPlays()'
    'MediaPlayerIntegrationTests/rapidPausedSkipsDoNotPlayRecordOrSeek()'
    'MediaPlayerIntegrationTests/historyRemovedWhileMinimizedCannotReplaceTheCurrentSong()'
    'MusicPresentationTests/nativeArtworkCatalogAndPlaybackFromInventedTracks()'
    'LocalEmbeddedCoverTests/nativeAndLeaseBoundaries()'
    PlayerQueueTests TelegramMusicCoverTests CachedMusicPresentationTests
  )
fi
selected=()
for suite in "${suites[@]}"; do selected+=("-only-testing:WharfTests/$suite"); done
result="$RUNNER_TEMP/WharfChecks.xcresult"
run_tests() {
  xcodebuild test-without-building -project Wharf.xcodeproj -scheme Wharf \
    -destination "$DESTINATION" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
    -onlyUsePackageVersionsFromResolvedFile -parallel-testing-enabled NO \
    -test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
    -resultBundlePath "$result" "${selected[@]}"
}
status=0
if [[ "$lane" == artwork ]]; then
  # Keep app output private; still report test results if xcodebuild failed.
  run_tests 2>&1 | LC_ALL=C awk '
    match($0, /WHARF_ART_(CLOCK|SKIP) [0-9]+ [0-9]+ [0-9]+$/) || match($0, /WHARF_ART_ORDINARY [0-9]+ [0-9]+$/) {
      if (RLENGTH <= 80) print substr($0, RSTART, RLENGTH)
    }
    /[Ee]rror:|recorded an issue|[Ee]xpectation failed|[Rr]equirement failed/ && match($0, /MediaPlayerIntegrationTests.swift:[0-9]+/) {
      print "Fixture check location:", substr($0, RSTART, RLENGTH)
    }' || status=$?
else
  run_tests
fi
xcrun xcresulttool get test-results summary --path "$result" > "$RUNNER_TEMP/summary.json"
xcrun xcresulttool get test-results tests --path "$result" > "$RUNNER_TEMP/test-tree.json"
python3 - "$RUNNER_TEMP/summary.json" "$RUNNER_TEMP/test-tree.json" "$lane" <<'PY'
import json, os, sys
summary = json.load(open(sys.argv[1]))
passed = summary['passedTests']
artwork = sys.argv[3] == 'artwork'
# An increased total in some other suite cannot substitute for any of these tests.
required = {
    'ShareSessionTests': ['tryAgainSkipsUnconfirmedSends', 'tryAgainIsHiddenWhenOnlyUnconfirmedSendsRemain'],
    'DownloadTransferTests': ['explicitRetryRetainsLocalDirectoryAndExactSourceWithoutAReplaceDecision',
                              'replaceRequiresAFreshExactBasename', 'sameSizeReplacementDoesNotRevealAsAnOlderDownload'],
    'VideoPlaybackTests': ['pipStopClosesUnlessTheOriginalInterfaceWasActuallyRestored',
                           'sharedPlayerSurvivesRehostingAndRejectsAnOldItemClose', 'closingAnAdvancingVideoReleasesPlayback'],
}
if artwork:
    required = {
        'MediaPlayerIntegrationTests': ['clockAdvancesWhileArtworkIsHeld', 'lateArtworkCannotFollowSkip', 'ordinaryEmbeddedArtworkPlays',
                                        'rapidPausedSkipsDoNotPlayRecordOrSeek', 'historyRemovedWhileMinimizedCannotReplaceTheCurrentSong'],
        'TelegramMusicCoverTests': ['filesStartsThumbnailOnlySongAndRejectsDelayedSameRouteReplacement'],
        'MusicPresentationTests': ['nativeArtworkCatalogAndPlaybackFromInventedTracks'],
        'LocalEmbeddedCoverTests': ['nativeAndLeaseBoundaries'],
    }

def passed_nodes(node, parents=''):
    path = parents + '/' + (node.get('name') or '') + '/' + (node.get('nodeIdentifier') or '')
    if (node.get('result') or '').lower() == 'passed':
        yield path
    for child in node.get('children') or []:
        yield from passed_nodes(child, path)

nodes = [n for root in json.load(open(sys.argv[2]))['testNodes'] for n in passed_nodes(root)]
missing = []
for suite, names in required.items():
    count = 0
    for name in names:
        confirmed = any(suite in path and name in path for path in nodes)
        if artwork:
            print(f"{suite}/{name}: {'passed' if confirmed else 'not passed'}")
        if confirmed:
            count += 1
        else:
            missing.append(f'{suite}/{name}')
    print(f'Confirmed required cases: {suite} ({count}/{len(names)})')
if missing:
    raise SystemExit('Missing passing cases: ' + ', '.join(missing))
# Seven selected cases plus 4 queue, 9 Telegram cover and 4 cached presentation tests.
minimum = 24 if artwork else 267
if passed < minimum or summary['failedTests'] or summary['skippedTests']:
    raise SystemExit('Too few tests ran or some checks failed')
print(f'Simulator app checks: {passed} passed; none failed or skipped')
with open(os.environ['GITHUB_STEP_SUMMARY'], 'a') as out:
    print(f"Simulator: {passed} passed, {summary['skippedTests']} skipped", file=out)
PY
exit "$status"
