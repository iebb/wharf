#!/bin/bash
# Run one native UI lane on a fresh, disposable GitHub-hosted Simulator.
set -euo pipefail
lane=${1:?specify grid, phone, tablet, or video}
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
        TabletVideoTests
      )
      minimum=9
    fi
    if [[ "${FOCUSED_CONTROLS:-false}" == true && "$lane" == tablet ]]; then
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
xcodebuild "$action" -jobs 3 -project Wharf.xcodeproj -scheme HomeShareCaptures \
  -destination "platform=iOS Simulator,id=$uuid" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
  -onlyUsePackageVersionsFromResolvedFile -parallel-testing-enabled NO \
  -resultBundlePath "$result" "${suite_args[@]}" || status=$?
if [[ -d "$result" ]]; then
  out="$RUNNER_TEMP/$lane-attachments"
  xcrun xcresulttool export attachments --path "$result" --output-path "$out"
  python3 .github/scripts/export-screens.py "$out" "$RUNNER_TEMP/WharfScreens/$lane"
fi
if [[ $status != 0 ]]; then exit "$status"; fi
xcrun xcresulttool get test-results summary --path "$result" | python3 -c '
import json, os, sys
summary = json.load(sys.stdin)
if summary["passedTests"] < int(sys.argv[2]) or summary["failedTests"] or summary["skippedTests"]:
    raise SystemExit("Required UI tests did not all run successfully")
with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
    print(sys.argv[1], summary["passedTests"], "UI checks passed", file=out)
' "$lane" "$minimum"
