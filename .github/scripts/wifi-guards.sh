#!/bin/bash
# One ordinary Wharf test host, separate from both replay devices.
set -euo pipefail
umask 077
ulimit -c 0
suites=(
  PlayedMusicCaptureTests OfflinePlaybackStoreTests OfflinePlaybackDispatchTests
  CachedMusicPresentationTests CachedMusicConfirmationTests
  MusicWiFiTransferTests MusicRefillGuardTests
)
selected=()
for suite in "${suites[@]}"; do selected+=("-only-testing:WharfTests/$suite"); done

lab=$(mktemp -d "$RUNNER_TEMP/WharfWiFi.XXXXXX")
device=''
cleanup() {
  if [[ -n "$device" ]]; then
    xcrun simctl shutdown "$device" >/dev/null 2>&1 || true
    xcrun simctl delete "$device" >/dev/null 2>&1 || true
  fi
  rm -rf "$lab"
}
trap cleanup EXIT
device=$(xcrun simctl create Wharf-WiFi-Guards com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro \
  com.apple.CoreSimulator.SimRuntime.iOS-27-2 2>/dev/null)
result="$lab/guards.xcresult"
status=0
# Never forward app output or diagnostics. Recover counts even on test failure.
xcodebuild test-without-building -project Wharf.xcodeproj -scheme Wharf \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
  -onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution -skipPackageUpdates \
  -parallel-testing-enabled NO -collect-test-diagnostics never \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 60 -maximum-test-execution-time-allowance 120 \
  -resultBundlePath "$result" "${selected[@]}" >/dev/null 2>&1 || status=$?

python3 -I -B - "$result" "${suites[@]}" <<'PY'
import json, subprocess, sys

def results(kind):
    data = subprocess.check_output(['xcrun', 'xcresulttool', 'get', 'test-results', kind, '--path', sys.argv[1]],
                                   stderr=subprocess.DEVNULL)
    return json.loads(data)

passed = dict.fromkeys(sys.argv[2:], 0)

def visit(node, suite=None):
    # Count actual cases, not aggregate suite results or substrings in diagnostics.
    kind = (node.get('nodeType') or '').lower()
    if kind == 'test suite':
        suite = node.get('name')
    if kind == 'test case':
        # Swift Testing may supply a display name. Use only exact suite names
        # or whole parent components of the case's identifier, never its title.
        parents = (node.get('nodeIdentifier') or '').split('/')[:-1]
        matches = set(passed).intersection([suite, *parents])
        if len(matches) != 1:
            raise SystemExit('Unrecognized test suite')
        suite = matches.pop()
        if (node.get('result') or '').lower() == 'passed':
            passed[suite] += 1
    for child in node.get('children') or []:
        visit(child, suite)

try:
    summary = results('summary')
    for root in results('tests')['testNodes']:
        visit(root)
    for suite, count in passed.items():
        print(f'{suite}: {count} passed')
    if (not all(passed.values()) or sum(passed.values()) != summary['passedTests'] or
            summary['failedTests'] or summary['skippedTests'] or summary.get('expectedFailures', 0)):
        raise SystemExit('Required app tests missing, failed or skipped')
except Exception:
    raise SystemExit('Unable to verify simulator test results')
PY
exit "$status"
