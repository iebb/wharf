"""Check the Xcode archive and the separately signed App Store export."""
import os
import plistlib
import re
import subprocess
import sys
import tempfile
from pathlib import Path

TEAM = "7P8CLHDH5G"
HOST = "ad.neko.wharf"
SHARE = "WharfShare"
LYRICS = "WharfLyricsActivity"
EXTENSIONS = {
    SHARE: (HOST + ".share", "com.apple.share-services"),
    LYRICS: (HOST + ".lyrics", "com.apple.widgetkit-extension"),
}


def require(condition, message):
    if not condition:
        raise SystemExit(f"error: Wharf Xcode Cloud: {message}")


def inspect(bundle, name, version, build, signed):
    identifier, point = (HOST, None) if name == "Wharf" else EXTENSIONS[name]
    require(bundle.is_dir() and not bundle.is_symlink(), f"missing or linked {bundle.name}")
    with (bundle / "Info.plist").open("rb") as info:
        plist = plistlib.load(info)
    require(plist.get("CFBundleIdentifier") == identifier, f"wrong bundle ID in {bundle.name}")
    require(plist.get("CFBundleExecutable") == name and (bundle / name).is_file(),
            f"missing or unexpected executable in {bundle.name}")
    require((plist.get("CFBundleShortVersionString"), plist.get("CFBundleVersion")) == (version, build),
            f"wrong version or build number in {bundle.name}")
    if point:
        require(plist.get("NSExtension", {}).get("NSExtensionPointIdentifier") == point,
                f"wrong extension point in {bundle.name}")
    if not signed:
        return

    # Xcode Cloud can leave the source archive ad hoc signed and CI_TEAM_ID
    # unset. Require the distribution identity on the actual exported payload.
    requirement = (f'anchor apple generic and certificate leaf[subject.OU] = "{TEAM}" '
                   'and certificate leaf[field.1.2.840.113635.100.6.1.4] exists')
    subprocess.run(["codesign", "--verify", "--strict", "-R=" + requirement, str(bundle)], check=True)
    raw = subprocess.check_output(["codesign", "--display", "--entitlements", "-", "--xml", str(bundle)])
    entitlements = plistlib.loads(raw)
    require(entitlements.get("application-identifier") == f"{TEAM}.{identifier}" and
            entitlements.get("com.apple.developer.team-identifier") == TEAM and
            not entitlements.get("get-task-allow"), f"wrong distribution entitlements in {bundle.name}")
    if name in ("Wharf", SHARE):
        require("group.ad.neko.wharf" in entitlements.get("com.apple.security.application-groups", []),
                f"missing shared App Group in {bundle.name}")
        require(f"{TEAM}.{HOST}.shared" in entitlements.get("keychain-access-groups", []),
                f"missing shared Keychain group in {bundle.name}")


def verify_app(app, version, build, extensions, signed):
    plugins = app / "PlugIns"
    require(plugins.is_dir() and not plugins.is_symlink() and
            set(plugins.iterdir()) == {plugins / f"{name}.appex" for name in extensions},
            "unexpected or missing Wharf extension")
    inspect(app, "Wharf", version, build, signed)
    for name in extensions:
        inspect(plugins / f"{name}.appex", name, version, build, signed)


def verify_export(ipa, version, build, extensions):
    require(ipa.is_file() and not ipa.is_symlink(), "missing App Store export Wharf.ipa")
    with tempfile.TemporaryDirectory() as temp:
        subprocess.run(["ditto", "-x", "-k", str(ipa), temp], check=True)
        payload = Path(temp) / "Payload"
        app = payload / "Wharf.app"
        require(not payload.is_symlink() and list(payload.iterdir()) == [app], "unexpected IPA payload")
        verify_app(app, version, build, extensions, signed=True)


def setting(project, name, pattern):
    values = set(re.findall(rf"^\s*{name} = ([^;]+);", project, re.MULTILINE))
    require(len(values) == 1 and re.fullmatch(pattern, next(iter(values))), f"invalid or mixed {name}")
    return values.pop()


def main():
    project = Path("Wharf.xcodeproj/project.pbxproj").read_text()
    version = setting(project, "MARKETING_VERSION", r"[0-9]+(?:\.[0-9]+){1,2}")
    source_build = setting(project, "CURRENT_PROJECT_VERSION", r"[1-9][0-9]*")
    extensions = [SHARE]
    if "PRODUCT_BUNDLE_IDENTIFIER = ad.neko.wharf.lyrics;" in project:
        extensions.append(LYRICS)
    verify_app(Path(sys.argv[1]), version, source_build, extensions, signed=False)
    build = os.environ["CI_BUILD_NUMBER"]
    require(re.fullmatch(r"[1-9][0-9]*", build), "invalid CI_BUILD_NUMBER")
    ipa = Path(os.environ["CI_APP_STORE_SIGNED_APP_PATH"]) / "Wharf.ipa"
    verify_export(ipa, version, build, extensions)
    print(f"Verified App Store export: Wharf {version} ({build}), {', '.join(extensions)}.")


if __name__ == "__main__":
    main()
