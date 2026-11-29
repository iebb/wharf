"""Verify metadata and signed entitlements on the archive, not the source plists."""
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path


def require(condition, message):
    if not condition:
        raise SystemExit(f"error: Wharf Xcode Cloud: {message}")


def inspect(bundle, identifier, executable):
    require(bundle.is_dir(), f"missing {bundle.name} in archive")
    with (bundle / "Info.plist").open("rb") as info:
        plist = plistlib.load(info)
    require(plist.get("CFBundleIdentifier") == identifier, f"wrong bundle ID in {bundle.name}")
    require(plist.get("CFBundleExecutable") == executable and (bundle / executable).is_file(),
            f"missing or unexpected executable in {bundle.name}")
    subprocess.run(["codesign", "--verify", "--strict", str(bundle)], check=True)
    # Use Apple's XML output rather than the default textual DER representation.
    raw = subprocess.check_output(["codesign", "--display", "--entitlements", "-", "--xml", str(bundle)])
    require(raw, f"missing signed entitlements for {bundle.name}")
    entitlements = plistlib.loads(raw)
    app_id = entitlements.get("application-identifier", "").split(".", 1)
    require(len(app_id) == 2 and app_id[0] and app_id[1] == identifier,
            f"wrong signed application identifier for {bundle.name}")
    require(entitlements.get("com.apple.developer.team-identifier") == os.environ["CI_TEAM_ID"],
            f"wrong signing team for {bundle.name}")
    return plist.get("CFBundleShortVersionString", ""), plist.get("CFBundleVersion", ""), app_id[0], entitlements


app = Path(sys.argv[1])
share = sys.argv[2] == "yes"
version, build, prefix, entitlements = inspect(app, "ad.neko.wharf", "Wharf")
require(re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,2}", version), "invalid archive marketing version")
require(re.fullmatch(r"[1-9][0-9]*", build), "invalid archive build number")
require(build == os.environ["CI_BUILD_NUMBER"], "archive build number differs from CI_BUILD_NUMBER")

extensions = set((app / "PlugIns").glob("*.appex"))
if share:
    extension = app / "PlugIns/WharfShare.appex"
    require(extensions == {extension}, "archive must embed exactly the tracked Wharf share extension")
    ext_version, ext_build, ext_prefix, ext_entitlements = inspect(extension, "ad.neko.wharf.share", "WharfShare")
    require((ext_version, ext_build, ext_prefix) == (version, build, prefix),
            "share extension version, build or identifier prefix differs from the app")
    for role, signed in [("app", entitlements), ("share extension", ext_entitlements)]:
        require("group.ad.neko.wharf" in signed.get("com.apple.security.application-groups", []),
                f"missing shared App Group in signed {role}")
        require(f"{prefix}.ad.neko.wharf.shared" in signed.get("keychain-access-groups", []),
                f"missing shared Keychain group in signed {role}")
else:
    require(not extensions, "archive embeds an extension not expected by the project")
print(f"Verified signed archive: Wharf {version} ({build}), share extension: {'yes' if share else 'no'}.")
