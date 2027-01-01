"""Regression checks for the home screen and privacy-sensitive prompts."""

import runpy
import unittest
from pathlib import Path

audit = runpy.run_path(str(Path(__file__).with_name("audit-localizations.py")))
ios = audit["IOS"]


class LocalizationAudit(unittest.TestCase):
    def test_custom_labels_and_notification_interpolations(self):
        labels = {"Finishing…", "Finish", "Lock", "Registration failed: %@", "APNs token status: %@."}
        discovered = audit["keys"]([ios / "Shared" / "Views"])
        self.assertFalse(labels - discovered)
        for path in ios.glob("*.lproj/Localizable.strings"):
            if path.parent.stem != "en":
                with self.subTest(locale=path.parent.stem):
                    self.assertFalse(labels - audit["catalog"](path).keys())

    def test_xauxat_branding(self):
        # Network attribution is required in the consent and legal screens.
        network_disclosures = {
            "XauXat is an independent app for the SimpleX network. It is not affiliated with SimpleX Chat Ltd.",
            "The SimpleX network configuration lists SimpleX Chat Ltd and InFlux Technologies Limited (Flux). Calls require a relay outside Tor.",
            "Connect to the SimpleX network",
        }
        for target in [ios, ios / "SimpleX NSE", ios / "SimpleX SE"]:
            for path in target.glob("*.lproj/Localizable.strings"):
                with self.subTest(path=path):
                    for key, value in audit["catalog"](path).items():
                        if target == ios and key in network_disclosures:
                            self.assertIn("SimpleX", value)
                            self.assertNotRegex(value, r"(?i)messaging core")
                        else:
                            self.assertNotRegex(key + " " + value, r"(?i)simplex|messaging core")
        views = ios / "Shared/Views"
        for path in [views / "XauXatHomeView.swift", views / "UserSettings/VersionView.swift"]:
            code = path.read_text(encoding="utf-8")
            self.assertIn("appVersion", code)
            self.assertIn("appBuild", code)
            self.assertNotIn("apiGetVersion(", code)
            self.assertNotIn("Messaging core", code)

    def test_capture_warning_keeps_its_two_lines(self):
        for path in ios.glob("*.lproj/Localizable.strings"):
            with self.subTest(locale=path.parent.stem):
                warning = audit["catalog"](path)["What happens on XauXat, stays on XauXat."]
                lines = warning.split("\n")
                self.assertEqual(len(lines), 2)
                self.assertTrue(all("XauXat" in line for line in lines))

    def test_brazilian_call_wake_notices(self):
        strings = audit["catalog"](ios / "pt-BR.lproj/Localizable.strings")
        for prefix in ("Ring when XauXat is closed", "Someone calling you can wake", "For calls to ring while"):
            key, = [k for k in strings if k.startswith(prefix)]
            self.assertTrue(strings[key].strip())
            self.assertNotEqual(strings[key], key)

    def test_japanese_pin_advice(self):
        strings = audit["catalog"](ios / "ja.lproj/Localizable.strings")
        key = ("Short PINs are easy to guess. Use 12 digits with at least four different digits. "
               "Avoid sequences, repeated patterns and your device PIN.")
        self.assertIn("端末のPINは使用しないでください", strings[key])

    def test_portuguese_pending_message_and_subscription(self):
        strings = audit["catalog"](ios / "pt.lproj/Localizable.strings")
        self.assertEqual(strings["Queued for relay"], "Envio pendente")
        self.assertEqual(strings["Waiting for relay"], "A aguardar o relay")
        self.assertEqual(strings["Connecting relay"], "A ligar ao relay")

    def test_portuguese_conversation_actions(self):
        strings = audit["catalog"](ios / "pt.lproj/Localizable.strings")
        for key, label in {
            "Hide chat": "Arquivar",
            "Hide group": "Arquivar grupo",
            "Show group": "Desarquivar grupo",
            "Hidden groups PIN": "PIN dos grupos arquivados",
            "Set app PIN": "Definir PIN do XauXat",
            "Change passcode": "Alterar PIN do XauXat",
            "Use app PIN": "Usar o mesmo PIN de desbloqueio do XauXat",
            "Hide conversation": "Arquivar conversa",
            "Show conversation": "Desarquivar conversa",
            "Lock conversation": "Trancar conversa",
            "Remove conversation lock": "Destrancar conversa",
            "Lock": "Trancar",
            "Unlock chat": "Destrancar",
            "Unlock": "Desbloquear",
            "Block": "Bloquear",
        }.items():
            with self.subTest(key=key):
                self.assertEqual(strings[key], label)

    def test_shared_vault_actions_and_group_search(self):
        labels = {
            "Invite to shared vault": "Convidar para o cofre partilhado",
            "Leave shared vault": "Sair do cofre partilhado",
            "invitation to shared vault %@": "convite para o cofre partilhado %@",
            "Shared vault": "Cofre partilhado",
        }
        for path in ios.glob("*.lproj/Localizable.strings"):
            strings = audit["catalog"](path)
            with self.subTest(locale=path.parent.stem):
                self.assertFalse(labels.keys() - strings.keys())
                self.assertIn("To open groups with the app PIN, tap the archive button in group search.", strings)
                if path.parent.stem == "pt":
                    for key, label in labels.items():
                        self.assertEqual(strings[key], label)
                    instructions = [v for k, v in strings.items() if "in group search" in k]
                    self.assertEqual(len(instructions), 2)
                    self.assertTrue(all("pesquisa de grupos" in s for s in instructions))

    def test_shared_vault_notice(self):
        strings = audit["catalog"](ios / "pt.lproj/Localizable.strings")
        self.assertEqual(strings["Delete only for me"], "Apagar só para mim")
        notice, = [v for k, v in strings.items() if k.startswith("Everyone needs XauXat Plus.")]
        for phrase in ("Todos os participantes", "neste dispositivo", "só apagas a tua cópia",
                       "Apagar a conta", "desinstalar", "kill switch", "não elimina as cópias dos outros"):
            self.assertIn(phrase, notice)

    def test_portuguese_deletion_windows(self):
        strings = audit["catalog"](ios / "pt.lproj/Localizable.strings")
        for key in ("Allow your contacts to irreversibly delete sent messages. (24 hours)",
                    "Both you and your contact can irreversibly delete sent messages. (24 hours)"):
            self.assertIn("24 horas", strings[key])


if __name__ == "__main__":
    unittest.main()
