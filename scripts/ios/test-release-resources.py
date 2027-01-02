"""Offline release checks. Simulated resources never stand in for the signed archive."""
import plistlib
from pathlib import Path
import runpy
import shutil
import tempfile
import unittest

verify = runpy.run_path(str(Path(__file__).with_name("verify-release-documents.py")))
ios = verify["ios"]
revision = "a" * 40


class ReleaseResources(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.app = Path(directory.name)
        for resource in verify["resources"]:
            shutil.copyfile(resource, self.app / resource.name)
        self.info = {"XauXatSourceRevision": revision,
                     "XauXatPlusProductID": "pt.exsoria.xauxat.plus.monthly"}

    def check_package(self, sha=revision):
        (self.app / "Info.plist").write_bytes(plistlib.dumps(self.info))
        verify["verify_archive"](self.app, sha)

    def test_complete(self):
        self.check_package()

    def test_missing_documents(self):
        for resource in verify["resources"]:
            with self.subTest(resource=resource.name):
                (self.app / resource.name).unlink()
                with self.assertRaisesRegex(SystemExit, "Missing or different"):
                    self.check_package()
                shutil.copyfile(resource, self.app / resource.name)

    def test_changed_terms(self):
        (self.app / "PRIVACY.md").write_bytes(b"obsolete")
        with self.assertRaisesRegex(SystemExit, "Missing or different"):
            self.check_package()

    def test_wrong_revision(self):
        with self.assertRaisesRegex(SystemExit, "source link"):
            self.check_package("b" * 40)
        self.info["XauXatSourceRevision"] = "xauxat/main"
        with self.assertRaisesRegex(SystemExit, "source link"):
            self.check_package("xauxat/main")

    def test_wrong_product(self):
        self.info["XauXatPlusProductID"] = "invalid"
        with self.assertRaisesRegex(SystemExit, "SKU"):
            self.check_package()

    def test_identity_management_is_free(self):
        views = ios / "Shared/Views"
        home = (views / "XauXatHomeView.swift").read_text(encoding="utf-8")
        profiles = (views / "UserSettings/UserProfilesView.swift").read_text(encoding="utf-8")
        self.assertNotIn("if canCreateIdentities || visibleIdentityCount > 1", home)
        self.assertIn("allowsProfileCreation: canCreateIdentities", home)
        self.assertIn("if allowsProfileCreation &&", profiles)
        self.assertIn('deleteModeButton("Local profile data only", false)', profiles)
        self.assertIn('deleteModeButton("Profile and server connections", true)', profiles)
        self.assertIn("Neither option cancels Plus", profiles)

    def test_preview_preconditions(self):
        group = (ios / "SimpleXChat/AppGroup.swift").read_text(encoding="utf-8")
        self.assertIn('GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT = "XauXat.previewDisclosure.v2.showAlert"', group)
        self.assertIn("GROUP_DEFAULT_PRIVACY_LINK_PREVIEWS_SHOW_ALERT: true", group)
        code = (ios / "SimpleXChat/ImageUtils.swift").read_text(encoding="utf-8")
        before = code.split("public func getLinkPreview(url:", 1)[1].split("LPMetadataProvider()", 1)[0]
        for marker in ("XauXatNetworkAgreement.canConnect", "privacyLinkPreviewsGroupDefault.get()",
                       "!privacyLinkPreviewsShowAlertGroupDefault.get()", '"onion"', '"simplexonflux.com"',
                       "else { cb(nil); return }"):
            self.assertIn(marker, before)

    def test_embedded_terms_in_core_cache_key(self):
        workflow = (verify["repo"] / ".github/workflows/xauxat-ios.yml").read_text(encoding="utf-8")
        keys = [line for line in workflow.splitlines() if "key: xauxat-ios-native-core-" in line]
        self.assertEqual(len(keys), 2)
        for key in keys:
            self.assertIn("'PRIVACY.md'", key)


if __name__ == "__main__":
    unittest.main()
