import plistlib
import runpy
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

gate = runpy.run_path(str(Path(__file__).resolve().parents[1] / "verify-archive.py"))


class ArchiveTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.app = Path(temp.name) / "Wharf.app"
        self.extensions = ["WharfShare", "WharfLyricsActivity"]
        self.signatures = {}
        for name, suffix, point in [("Wharf", "", None), ("WharfShare", ".share", "com.apple.share-services"),
                                    ("WharfLyricsActivity", ".lyrics", "com.apple.widgetkit-extension")]:
            bundle = self.app / "PlugIns" / (name + ".appex") if point else self.app
            bundle.mkdir(parents=True)
            (bundle / name).write_bytes(b"fixture")
            info = dict(CFBundleIdentifier="ad.neko.wharf" + suffix, CFBundleVersion="14",
                        CFBundleShortVersionString="1.0.2", CFBundleExecutable=name)
            if point:
                info["NSExtension"] = {"NSExtensionPointIdentifier": point}
            (bundle / "Info.plist").write_bytes(plistlib.dumps(info))
            self.signatures[str(bundle)] = {
                "application-identifier": gate["TEAM"] + "." + info["CFBundleIdentifier"],
                "com.apple.developer.team-identifier": gate["TEAM"],
            }
            if suffix != ".lyrics":
                self.signatures[str(bundle)].update({
                    "com.apple.security.application-groups": ["group.ad.neko.wharf"],
                    "keychain-access-groups": [gate["TEAM"] + ".ad.neko.wharf.shared"],
                })

    def verify(self):
        def entitlements(args):
            return plistlib.dumps(self.signatures[args[-1]])
        with patch("subprocess.run") as verify, patch("subprocess.check_output", side_effect=entitlements):
            gate["verify_app"](self.app, "1.0.2", "14", self.extensions, signed=True)
            self.assertEqual(verify.call_count, 3)

    def test_distribution(self):
        self.verify()

    def test_wrong_lyrics_signer(self):
        self.signatures[str(self.app / "PlugIns/WharfLyricsActivity.appex")]["application-identifier"] = "wrong"
        with self.assertRaisesRegex(SystemExit, "wrong distribution entitlements"):
            self.verify()

    def test_unexpected_extension(self):
        (self.app / "PlugIns/Other.appex").mkdir()
        with self.assertRaisesRegex(SystemExit, "unexpected or missing"):
            self.verify()

    def test_source_build_mismatch(self):
        with self.assertRaisesRegex(SystemExit, "wrong version or build"):
            gate["verify_app"](self.app, "1.0.2", "1", self.extensions, signed=False)

    def test_missing_group(self):
        self.signatures[str(self.app)]["keychain-access-groups"] = []
        with self.assertRaisesRegex(SystemExit, "missing shared Keychain"):
            self.verify()
