#!/bin/bash
# Run one native UI lane on a fresh, disposable GitHub-hosted Simulator.
set -euo pipefail
lane=${1:?specify grid, phone, tablet, or video}
storage=false
if [[ "$lane" == phone && "${STORAGE_ONLY:-false}" == true ]]; then storage=true; fi
case "$DESTINATION" in
  'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.2') phone='iPhone 18 Pro'; runtime='com.apple.CoreSimulator.SimRuntime.iOS-27-2' ;;
  'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5') phone='iPhone 17 Pro'; runtime='com.apple.CoreSimulator.SimRuntime.iOS-26-5' ;;
  *) echo 'Unsupported simulator destination' >&2; exit 2 ;;
esac
case "$lane" in
  grid)
    model="$phone"
    cases=(FolderErrorActionsTests FolderGridNavigationTests FolderTileMenuTests TelegramChatTileMenuTests SelectionSafetyTests)
    minimum=9 ;;
  video)
    model="$phone"
    cases=(VideoContinuationTests)
    minimum=1 ;;
  phone|tablet)
    model="$phone"
    cases=(MediaNavigationTests/testLocalMusicPlaybackAndQueue MediaNavigationTests/testTimedLyricsAndPausedQueue)
    minimum=2
    if [[ "$lane" == tablet ]]; then
      model='iPad Pro 13-inch (M5)'
      cases+=(
        MediaNavigationTests/testTabletFolderAndSidebar
        MediaNavigationTests/testTabletToolbarShareTop
        MediaNavigationTests/testTabletToolbarShareBottom
        MediaNavigationTests/testTabletToolbarMoreTop
        MediaNavigationTests/testTabletToolbarMoreBottom
        TabletVideoTests/testDarkTideTurningAndStatusArea
        TabletVideoTests/testTideTurningPlaysAndReturnsToHarbourVideos
      )
      minimum=9
    fi
    if [[ "$storage" == true ]]; then
      umask 077
      ulimit -c 0
      if [[ "${STORAGE_AX5_ONLY:-false}" == true ]]; then
        cases=(MediaNavigationTests/testMusicCacheLargestText)
        minimum=1
      else
        cases=(MediaNavigationTests/testCachePlayedMusicStorage MediaNavigationTests/testMusicCacheLargestText)
        minimum=2
      fi
    elif [[ "$lane" == tablet && "${TABLET_FOCUS:-}" == rotation ]]; then
      cases=(TabletVideoTests/testDarkRotationThenSecondVideo)
      minimum=1
    elif [[ "$lane" == tablet && "${TABLET_FOCUS:-}" == buttons ]]; then
      cases=(MediaNavigationTests/testTabletToolbarMoreCenter MediaNavigationTests/testTabletToolbarMoreTop
             MediaNavigationTests/testTabletToolbarMoreBottom MediaNavigationTests/testTabletToolbarShareCenter
             MediaNavigationTests/testTabletToolbarShareTop MediaNavigationTests/testTabletToolbarShareBottom)
      minimum=6
    elif [[ "${FOCUSED_CONTROLS:-false}" == true && "$lane" == tablet ]]; then
      cases=(MediaNavigationTests/testTabletToolbarShareTop MediaNavigationTests/testTabletToolbarShareBottom
             MediaNavigationTests/testTabletToolbarMoreTop MediaNavigationTests/testTabletToolbarMoreBottom
             MediaNavigationTests/testTabletToolbarMoreCenter TabletVideoTests/testDarkTideTurningAndStatusArea)
      minimum=6
    elif [[ "${QUEUE_ONLY:-false}" == true || "${FOCUSED_CONTROLS:-false}" == true ]]; then
      # A scoped result proves only this flow. Keep default lanes unchanged.
      cases=(MediaNavigationTests/testLocalMusicPlaybackAndQueue)
      minimum=1
    fi ;;
  *) exit 2 ;;
esac
# Use a supported device type, not a pre-created instance (images vary).
device_type=$(xcrun simctl list devicetypes -j | python3 -c '
import json, sys
types = {d["name"]: d["identifier"] for d in json.load(sys.stdin)["devicetypes"]}
model = sys.argv[1]
if model.startswith("iPad") and model not in types:
    model = next(name for name in types if name.startswith("iPad Pro 13-inch"))
print(types[model])
' "$model")
echo "Creating $device_type on $runtime"
uuid=$(xcrun simctl create "Wharf-$lane" "$device_type" "$runtime")
cleanup() {
  xcrun simctl shutdown "$uuid" >/dev/null 2>&1 || true
  xcrun simctl delete "$uuid" || true
}
trap cleanup EXIT
xcrun simctl boot "$uuid"
xcrun simctl bootstatus "$uuid" -b >/dev/null
suite_args=()
for suite in "${cases[@]}"; do suite_args+=("-only-testing:HomeShareCaptures/$suite"); done
# Avoid long Xcode 27 diagnostic collection on a miss; explicit test assertions and screenshots remain.
if [[ "$lane" == tablet || "$lane" == phone ]]; then suite_args+=(-collect-test-diagnostics never); fi
result="$RUNNER_TEMP/Wharf-$lane.xcresult"
status=0
# The walkthrough job built this scheme once. Grid runs with the file tests,
# so that job must also build the UI runner before launching it.
action=test-without-building
if [[ "$lane" == grid ]]; then action=test; fi
# A fresh runner can produce a crash during teardown. Keep the full log and
# any incident reports local to this disposable job; print only fixed reasons.
if [[ "${TABLET_FOCUS:-}" == rotation ]]; then
  touch "$RUNNER_TEMP/wharf-rotation-start"
fi
run_ui() {
  xcodebuild "$action" -jobs 3 -project Wharf.xcodeproj -scheme HomeShareCaptures \
    -destination "platform=iOS Simulator,id=$uuid" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
    -onlyUsePackageVersionsFromResolvedFile -parallel-testing-enabled NO \
    -resultBundlePath "$result" "${suite_args[@]}"
}
if [[ "$storage" == true ]]; then
  # A failed assertion can still leave useful, explicitly named Storage views.
  ui_log=$(mktemp "$RUNNER_TEMP/wharf-storage.XXXXXX")
  run_ui >"$ui_log" 2>&1 || {
    status=$?
    echo 'Storage UI check failed'
    # No screenshot paths, XCTest issue text, accessibility trees or console output.
    python3 -I -B - "$ui_log" <<'PY'
import re, sys
lines = set()
with open(sys.argv[1], 'rb') as stream:
    for data in stream:
        hit = re.search(rb'MediaNavigationTests\.swift:(\d{1,4})\b', data)
        if hit and 350 <= int(hit[1]) <= 730:
            lines.add(int(hit[1]))
for line in sorted(lines)[:16]:
    print(f'Storage UI check line {line}')
PY
  }
  rm -f "$ui_log"
elif [[ "${TABLET_FOCUS:-}" == rotation ]]; then
  run_ui >"$RUNNER_TEMP/wharf-rotation.log" 2>&1 || status=$?
else
  run_ui || status=$?
fi
out="$RUNNER_TEMP/$lane-attachments"
if [[ -d "$result" ]]; then
  xcrun xcresulttool export attachments --path "$result" --output-path "$out" >"$RUNNER_TEMP/wharf-export.log" 2>&1 || status=1
fi
if [[ "${TABLET_FOCUS:-}" == rotation ]]; then
  python3 .github/scripts/rotation-outcome.py "$RUNNER_TEMP" "$uuid" "$out" || status=1
fi
if [[ "$storage" == true ]]; then
  # Narrow the disposable manifest before the shared exporter validates paths and image bytes.
  [[ -f "$out/manifest.json" ]] || { echo 'No Storage attachment manifest'; exit 1; }
  mkdir "$RUNNER_TEMP/WharfScreens"
  python3 -I -B - "$out/manifest.json" "$status" "${STORAGE_AX5_ONLY:-false}" <<'PY'
import json, re, sys
from pathlib import Path
manifest = Path(sys.argv[1])
selected, seen = [], set()
ax5_only = sys.argv[3] == 'true'
required = {'storage-ax5-1', 'storage-ax5-picker', 'storage-ax5-off', 'storage-ax5-off-usage',
            'storage-ax5-reopened', 'storage-ax5-reopened-usage'}
if not ax5_only:
    required.add('storage-normal')
for test in json.loads(manifest.read_text()):
    large = bool(re.search(r'\bMediaNavigationTests\b.*\btestMusicCacheLargestText\b', test['testIdentifier']))
    if not large and (ax5_only or not re.search(r'\bMediaNavigationTests\b.*\btestCachePlayedMusicStorage\b', test['testIdentifier'])):
        continue
    for item in test['attachments']:
        match = re.fullmatch(r'WharfMedia-(storage-normal|storage-ax5-(?:[1-6]|picker|(?:off|reopened)(?:-usage)?))(?:_[0-9]+_[A-Fa-f0-9-]+)?\.(?:png|jpe?g)',
                             item.get('suggestedHumanReadableName', ''))
        if match and match[1] not in seen and match[1].startswith('storage-ax5') == large:
            selected.append({'testIdentifier': test['testIdentifier'], 'attachments': [item]})
            seen.add(match[1])
if not selected or (sys.argv[2] == '0' and not required <= seen):
    raise SystemExit('Missing required Storage screenshots')
manifest.write_text(json.dumps(selected))
PY
fi
if [[ -d "$out" ]]; then
  python3 .github/scripts/export-screens.py "$out" "$RUNNER_TEMP/WharfScreens/$lane"
  if [[ "$storage" == true ]]; then echo 'storage_ready=true' >> "$GITHUB_OUTPUT"; fi
fi
if [[ $status != 0 ]]; then exit "$status"; fi
xcrun xcresulttool get test-results summary --path "$result" | python3 -c '
import json, os, sys
summary = json.load(sys.stdin)
if summary["passedTests"] < int(sys.argv[2]) or summary["failedTests"] or summary["skippedTests"]:
    raise SystemExit("Required UI tests did not all run successfully")
if sys.argv[3] == "true" and summary["passedTests"] != int(sys.argv[2]):
    raise SystemExit("Expected only selected Storage tests")
with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
    print(sys.argv[1], summary["passedTests"], "UI checks passed", file=out)
' "$lane" "$minimum" "$storage"
