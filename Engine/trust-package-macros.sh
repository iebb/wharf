#!/bin/bash
# Trust the package macros Wharf uses, as Xcode's "Trust & Enable" would, so
# xcodebuild runs without -skipMacroValidation. Each entry is pinned to the
# revision in Package.resolved: a changed pin needs this script to run again
# and any other macro still fails validation.
set -euo pipefail
cd "$(dirname "$0")/.."
python3 - <<'PY'
import json, pathlib
TRUSTED = {"swift-mtproto": ["TLCodingMacros"]}
resolved = json.loads(pathlib.Path("Wharf.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved").read_text())
pins = {pin["identity"]: pin["state"]["revision"] for pin in resolved["pins"]}
path = pathlib.Path.home() / "Library/org.swift.swiftpm/security/macros.json"
path.parent.mkdir(parents=True, exist_ok=True)
entries = json.loads(path.read_text()) if path.exists() else []
for identity, targets in TRUSTED.items():
    for target in targets:
        entries = [e for e in entries if (e.get("packageIdentity"), e.get("targetName")) != (identity, target)]
        entries.append({"fingerprint": pins[identity], "packageIdentity": identity, "targetName": target})
path.write_text(json.dumps(entries, indent=2, sort_keys=True))
PY
