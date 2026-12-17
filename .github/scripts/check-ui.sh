#!/bin/bash
# Run one native UI lane on a fresh, disposable GitHub-hosted Simulator.
set -euo pipefail
lane=${1:?specify grid, phone, or tablet}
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
  phone|tablet)
    model="$phone"
    if [[ "$lane" == tablet ]]; then model='iPad Pro 13-inch (M5)'; fi
    cases=(MediaNavigationTests)
    minimum=1 ;;
  *) exit 2 ;;
esac
device_type=$(xcrun simctl list devices available -j | python3 -c '
import json, sys
print(next(d["deviceTypeIdentifier"] for d in json.load(sys.stdin)["devices"][sys.argv[1]] if d["name"] == sys.argv[2]))
' "$runtime" "$model")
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
result="$RUNNER_TEMP/Wharf-$lane.xcresult"
status=0
xcodebuild test -quiet -jobs 3 -project Wharf.xcodeproj -scheme HomeShareCaptures \
  -destination "platform=iOS Simulator,id=$uuid" -derivedDataPath "$RUNNER_TEMP/WharfDD" \
  -onlyUsePackageVersionsFromResolvedFile -parallel-testing-enabled NO \
  -resultBundlePath "$result" "${suite_args[@]}" || status=$?
if [[ "$lane" != grid && -d "$result" ]]; then
  out="$RUNNER_TEMP/$lane-attachments"
  xcrun xcresulttool export attachments --path "$result" --output-path "$out"
  python3 .github/scripts/export-screens.py "$out" "$RUNNER_TEMP/WharfScreens/$lane"
fi
if [[ $status != 0 ]]; then exit "$status"; fi
xcrun xcresulttool get test-results summary --path "$result" | python3 -c '
import json, os, sys
summary = json.load(sys.stdin)
if summary["passedTests"] < int(sys.argv[2]) or summary["failedTests"]:
    raise SystemExit("Required UI tests did not all run successfully")
with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as out:
    print(sys.argv[1], summary["passedTests"], "UI checks passed", file=out)
' "$lane" "$minimum"
