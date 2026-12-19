"""Run the production quota query on SQLite, including two competing writers."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
import re
import sqlite3
import tempfile
import threading
import unittest


ROOT = Path(__file__).resolve().parents[2]
STORE = ROOT / "src/Simplex/Chat/Store"
SOURCE = (STORE / "NoteFolders.hs").read_text(encoding="utf-8").split("freeVaultHasRoom ::")[1]
COUNT = re.search(r"\[sql\|(.*?)\|\]", SOURCE, re.S)[1]
LIMIT = int(re.search(r"incoming <= (\d+) - stored", SOURCE)[1])


class FreeVault(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "chat.db"
        self.db = sqlite3.connect(self.path, isolation_level=None)
        self.addCleanup(self.db.close)
        schema = (STORE / "SQLite/Migrations/chat_schema.sql").read_text(encoding="utf-8")
        for table in ("files", "note_folders"):
            self.db.executescript(re.search(rf"CREATE TABLE {table}\(.*?;", schema, re.S)[0])
        self.db.executemany("INSERT INTO note_folders (user_id) VALUES (?)", [(1,), (2,), (1,)])

    def add(self, user, folder, count, plus=False, sync=None):
        with closing(sqlite3.connect(self.path)) as db, db:
            if sync:
                sync.wait(timeout=5)
            db.execute("BEGIN IMMEDIATE")
            if not plus:
                row = db.execute(COUNT, (user, folder, user)).fetchone()
                if not row or (count and count > LIMIT - row[0]):
                    return False
            db.executemany(
                "INSERT INTO files(user_id, note_folder_id, chat_item_id, updated_at, "
                "file_name, file_size, chunk_size) VALUES (?, ?, 1, 'now', 'test', 32, 32)",
                [(user, folder)] * count,
            )
            return True

    def test_batch_and_deletion(self):
        self.assertTrue(self.add(1, 1, 4))
        self.assertFalse(self.add(1, 1, 2))
        self.assertTrue(self.add(1, 1, 1))
        self.assertFalse(self.add(1, 1, 1))
        self.assertTrue(self.add(2, 2, 5))
        self.assertFalse(self.add(2, 1, 1))
        self.db.execute("DELETE FROM files WHERE file_id = 1")
        self.assertTrue(self.add(1, 1, 1))

    def test_downgrade(self):
        self.assertFalse(self.add(1, 3, 1))
        self.assertTrue(self.add(1, 3, 6, plus=True))
        self.assertFalse(self.add(1, 1, 1))
        self.assertEqual(self.db.execute(COUNT, (1, 1, 1)).fetchone(), (6,))

    def test_downgrade_text(self):
        # A primary vault above the limit still accepts notes. Additional
        # folders are readable but reject even an attachment-free batch.
        self.assertTrue(self.add(1, 3, 6, plus=True))
        self.assertTrue(self.add(1, 3, 0, plus=True))
        self.assertFalse(self.add(1, 3, 0))
        self.assertTrue(self.add(1, 1, 0))
        self.assertFalse(self.add(1, 1, 1))
        self.assertIn("incoming == 0 || incoming <= 5 - stored", SOURCE)
        commands = (STORE.parent / "Library/Commands.hs").read_text(encoding="utf-8")
        self.assertRegex(commands, r"permitted <- if freeVault\s+then freeVaultHasRoom")
        self.assertIn('Nothing -> pure $ Left "free vault read only"', commands)

    def test_storekit_and_forwarding(self):
        ios = ROOT / "apps/ios"
        api = (ios / "Shared/Model/SimpleXAPI.swift").read_text(encoding="utf-8")
        config = (ios / "SimpleXChat/AppGroup.swift").read_text(encoding="utf-8")
        share = (ios / "SimpleX SE/ShareAPI.swift").read_text(encoding="utf-8")
        compose = (ios / "Shared/Views/Chat/ComposeMessage/ComposeView.swift").read_text(encoding="utf-8")
        self.assertIn("StoreKit.Transaction.currentEntitlements", config)
        self.assertIn("case let .verified(transaction)", config)
        self.assertIn("transaction.revocationDate == nil", config)
        self.assertEqual(api.count("await freeVaultLimitForWrite()"), 2)
        for process in [api, share]:
            self.assertIn("await XauXatPlusConfiguration.requiresFreeVaultLimit()", process)
        self.assertIn("if let forwarded = sent, !composeState.message.isEmpty", compose)
        self.assertIn("submittingVaultItem ? nil : forwarded.id", compose)

    def test_race(self):
        self.assertTrue(self.add(1, 1, 4))
        barrier = threading.Barrier(2)
        with ThreadPoolExecutor(max_workers=2) as pool:
            writes = [pool.submit(self.add, 1, 1, 1, sync=barrier) for _ in range(2)]
            self.assertEqual(sum(f.result() for f in writes), 1)
        self.assertEqual(self.db.execute(COUNT, (1, 1, 1)).fetchone(), (5,))


if __name__ == "__main__":
    unittest.main()
