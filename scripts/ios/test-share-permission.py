"""Regression checks for the iOS share extension and its App Lock setting."""
from pathlib import Path
import re
import unittest

IOS = Path(__file__).resolve().parents[2] / "apps/ios"
SHARE = IOS / "SimpleX SE"
MODEL = (SHARE / "ShareModel.swift").read_text(encoding="utf-8")


class SharePermission(unittest.TestCase):
    def test_opt_in_and_default(self):
        defaults = (IOS / "SimpleXChat/AppGroup.swift").read_text(encoding="utf-8")
        settings = (IOS / "Shared/Views/UserSettings/PrivacySettings.swift").read_text(encoding="utf-8")
        self.assertIn("GROUP_DEFAULT_ALLOW_SHARE_EXTENSION: false", defaults)
        self.assertIn("allowShareExtensionGroupDefault = BoolDefault(defaults: groupDefaults, forKey: GROUP_DEFAULT_ALLOW_SHARE_EXTENSION)", defaults)
        self.assertIn("@AppStorage(GROUP_DEFAULT_ALLOW_SHARE_EXTENSION, store: groupDefaults) private var allowShareExtension = false", settings)
        self.assertIn('Toggle("Allow sharing with App Lock enabled", isOn: $allowShareExtension)', settings)

    def test_denial_can_dismiss_before_reading_input(self):
        entry = MODEL.split("func setup(context: NSExtensionContext) {", 1)[1]
        before_input = entry.split("context.inputItems", 1)[0].strip()
        self.assertTrue(before_input.startswith("if appLocalAuthEnabledGroupDefault.get() && !allowShareExtensionGroupDefault.get() {"))
        self.assertIn("completion = { context.completeRequest(returningItems: nil", before_input)
        self.assertLess(before_input.index("completion ="), before_input.index("errorAlert ="))
        self.assertRegex(before_input, r"return\s*\}\s*if let item =$")
        self.assertNotIn("initChat(", before_input)
        self.assertNotIn("setup()", before_input)

    def test_visible_destinations(self):
        listing = MODEL.split("var filteredChats:", 1)[1].split("func setup(", 1)[0]
        self.assertIn("guard let excluded = xauXatPickerExclusions() else { return [] }", listing)
        self.assertIn("!excluded.contains($0.id)", listing)
        self.assertIn("!excluded.contains(selected.id)", MODEL)
        self.assertIn("Turning this off blocks sharing even when XauXat is unlocked.", (IOS / "Shared/Views/UserSettings/PrivacySettings.swift").read_text(encoding="utf-8"))
        self.assertEqual(listing.count("filterChatsToForwardTo(chats: visibleChats)"), 2)

    def test_extension_copy(self):
        for path in SHARE.glob("*.lproj/Localizable.strings"):
            if path.parent.stem == "en":
                continue
            with self.subTest(locale=path.parent.stem):
                translations = path.read_text(encoding="utf-8")
                for prefix in ("Sharing is disabled.", "Create a profile in XauXat"):
                    self.assertIn('message: "' + prefix, MODEL)
                    self.assertEqual(translations.count('"' + prefix), 1)
                self.assertIsNone(re.search(r'^".*SimpleX', translations, re.M | re.I))


if __name__ == "__main__":
    unittest.main()
