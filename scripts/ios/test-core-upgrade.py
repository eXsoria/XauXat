#!/usr/bin/env python3
"""Exercise the actual SQLite up scripts against synthetic 383-era stores.

From the chat checkout, run python3 scripts/ios/test-core-upgrade.py
--agent-root /path/to/patched/simplexmq. Both git histories must contain the
old pins. No external service, application data or database files are opened.
This models the migration planner in Python, not GHC, SQLCipher or iOS.
"""

import argparse
from contextlib import closing
from pathlib import Path
import re
import sqlite3
import subprocess

ROOT = Path(__file__).resolve().parents[2]
BUILD_383 = "4985152c922b42980e09c66bfa4e9edb009f848c"
OLD_AGENT = "efaad8e73436d60f5052f07dda6b71151ad5039b"
CHAT = Path("src/Simplex/Chat/Store/SQLite/Migrations")
AGENT = Path("src/Simplex/Messaging/Agent/Store/SQLite/Migrations")
MARKER = "m20261113_relay_accepted"
STAMP = "2026-12-01 10:00:00"


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def old(repo, revision, path):
    return subprocess.check_output(
        ["git", "-C", str(repo), "show", f"{revision}:{Path(path).as_posix()}"],
        encoding="utf-8",
    )


def read(path):
    return path.read_text(encoding="utf-8")


def names(source):
    section = source.split("schemaMigrations =", 1)[1].split("\n  ]", 1)[0]
    entries = re.findall(r'\("([a-zA-Z0-9_]+)",', section)
    require(entries and len(entries) == section.count('("') == len(set(entries)), "ambiguous migration registry")
    return sorted(entries)


def sql_block(source, symbol):
    result = re.search(r"^" + symbol + r'\s*=\s*(badgeSchema ""\s*<>\s*)?\[sql\|(.*?)\|\]', source, re.S | re.M)
    require(result, f"unsupported SQL definition {symbol}")
    # The client expands badgeSchema with an empty prefix. Do not select
    # the service's down SQL or a commented-out schema by accident.
    prefix = sql_block(source, "badgeSchemaTables").replace("@", "") if result[1] else ""
    return prefix + result[2]


def up_sql(directory, name):
    key = name.removeprefix("m")
    if name == MARKER:
        return sql_block(read(directory / "App.hs"), "relayAccepted")
    return sql_block(read(directory / f"M{key}.hs"), f"m{key}")


def legacy_marker():
    patch = old(ROOT, BUILD_383, "scripts/nix/simplexmq-redundant-contact-relays.patch")
    section = patch.split(f"diff --git a/{AGENT.as_posix()}/App.hs ", 1)[1].split("diff --git ", 1)[0]
    added = "\n".join(line[1:] for line in section.splitlines() if line.startswith("+"))
    require(MARKER in added, "missing 383 relay migration")
    return sql_block(added, "relayAccepted")


def install_schema(db, schema):
    # sqlite_sequence is automatically created by the AUTOINCREMENT declarations.
    schema = re.sub(r"^CREATE TABLE sqlite_sequence\(name,seq\);$", "", schema, flags=re.M)
    # Queue triggers require this symbol even without client_services rows.
    # Fail if the fixture would actually execute the native function.
    def no_client_services(*_):
        raise AssertionError("This test must not simulate native service state")
    db.create_function("simplex_xor_md5_combine", 2, no_client_services)
    db.executescript(schema)
    db.execute("PRAGMA foreign_keys = ON")
    require(db.execute("PRAGMA foreign_keys").fetchone() == (1,), "foreign keys disabled")


CHAT_DATA = """
BEGIN;
PRAGMA defer_foreign_keys=ON;
INSERT INTO users(user_id,contact_id,local_display_name,created_at,updated_at,agent_user_id)
  VALUES(1,1,'test','t','t',1);
INSERT INTO display_names(user_id,local_display_name,ldn_base,created_at,updated_at)
  VALUES(1,'test','test','t','t'),(1,'peer','peer','t','t'),(1,'vault','vault','t','t');
INSERT INTO contact_profiles(contact_profile_id,display_name,full_name,created_at,updated_at)
  VALUES(1,'test','','t','t'),(2,'peer','','t','t');
INSERT INTO contacts(contact_id,contact_profile_id,user_id,local_display_name,updated_at)
  VALUES(1,1,1,'test','t'),(2,2,1,'peer','t');
INSERT INTO group_profiles(group_profile_id,display_name,full_name,user_id,preferences,created_at,updated_at)
  VALUES(7,'vault','',1,'{"sharedVault":true,"membersCanSend":false}','t','t');
INSERT INTO groups(group_id,user_id,group_profile_id,local_display_name,created_at,updated_at)
  VALUES(7,1,7,'vault','t','t');
INSERT INTO group_members(group_member_id,group_id,member_id,member_role,member_category,member_status,
                          user_id,local_display_name,contact_profile_id,created_at,updated_at)
  VALUES(9,7,X'02','member','invitee','connected',1,'peer',2,'t','t');
INSERT INTO note_folders(note_folder_id,user_id) VALUES(3,1),(4,1);
INSERT INTO chat_items(chat_item_id,user_id,contact_id,group_id,note_folder_id,item_sent,item_ts,item_content,item_text,item_status)
  VALUES(10,1,2,NULL,NULL,1,'t','{}','chat','snd_sent'),
        (11,1,NULL,7,NULL,0,'t','{}','group','rcv_read'),
        (12,1,NULL,NULL,3,1,'t','{}','local','snd_sent');
INSERT INTO files(file_id,user_id,chat_item_id,note_folder_id,file_name,file_size,chunk_size,updated_at)
  VALUES(51,1,12,3,'synthetic.bin',8,8,'t');
COMMIT;
"""

AGENT_DATA = """
BEGIN;
PRAGMA defer_foreign_keys=ON;
INSERT INTO users(user_id) VALUES(1);
INSERT INTO connections(conn_id,conn_mode,user_id) VALUES(X'01','INV',1);
INSERT INTO servers(host,port,key_hash) VALUES('relay.invalid','5223',X'00');
INSERT INTO snd_queues(host,port,snd_id,conn_id,snd_private_key,e2e_dh_secret,status,snd_queue_id,snd_primary)
  VALUES('relay.invalid','5223',X'02',X'01',X'00',X'00','active',1,1);
INSERT INTO rcv_queues(host,port,rcv_id,conn_id,rcv_private_key,rcv_dh_secret,e2e_priv_key,snd_id,status,rcv_queue_id,rcv_primary)
  VALUES('relay.invalid','5223',X'03',X'01',X'00',X'00',X'00',X'04','active',1,1),
        ('relay.invalid','5223',X'05',X'01',X'00',X'00',X'00',X'06','active',2,0);
INSERT INTO ratchets(conn_id,ratchet_state) VALUES(X'01',X'1234');
INSERT INTO messages(conn_id,internal_id,internal_snd_id,internal_ts,msg_type,msg_body)
  VALUES(X'01',1,1,'t',X'01',X'00'),(X'01',2,2,'t',X'01',X'01');
INSERT INTO snd_messages(conn_id,internal_snd_id,internal_id,internal_hash)
  VALUES(X'01',1,1,X'02'),(X'01',2,2,X'03');
INSERT INTO snd_message_deliveries(conn_id,snd_queue_id,internal_id,failed)
  VALUES(X'01',1,1,2),(X'01',1,2,0);
INSERT INTO commands(command_id,conn_id,corr_id,command_tag,command)
  VALUES(81,X'01',X'01',X'01',X'04');
INSERT INTO snd_files(snd_file_id,snd_file_entity_id,user_id,num_recipients,key,nonce,path,status)
  VALUES(91,X'02',1,1,X'00',X'00','synthetic.bin','new');
COMMIT;
"""


def shape(db):
    # Compare every named table, index and trigger, including constraints
    # and AUTOINCREMENT. Ignore SQL formatting and dump comments.
    return {
        (kind, name): re.sub(r"\s+", "", re.sub(r"--[^\n]*", "", sql))
        for kind, name, sql in db.execute("SELECT type,name,sql FROM sqlite_schema WHERE sql IS NOT NULL")
    }


def contents(db, columns=None):
    if columns is None:
        tables = [row[0] for row in db.execute(
            "SELECT name FROM sqlite_schema WHERE type='table' AND name NOT IN ('sqlite_sequence','migrations')"
        )]
        columns = {t: ",".join(f'"{c[1]}"' for c in db.execute(f'PRAGMA table_info("{t}")')) for t in tables}
    rows = {t: sorted(db.execute(f'SELECT {cols} FROM "{t}"'), key=repr) for t, cols in columns.items()}
    return columns, rows


def plan(target, applied):
    # Mirror the exceptional ordering in sharedMigrateSchema, not a set
    # difference. Unrecognised or missing entries must still fail closed.
    if target.count(MARKER) == applied.count(MARKER) == 1:
        target = [MARKER] + [n for n in target if n != MARKER]
        applied = [MARKER] + [n for n in applied if n != MARKER]
    if applied != target[:len(applied)]:
        raise ValueError("unrecognised migration history")
    return target[len(applied):]


def history(db):
    return [r[0] for r in db.execute("SELECT name FROM migrations ORDER BY name ASC")]


def apply(db, name, sql, interrupt=False):
    # One transaction per step, with the migration row recorded before SQL.
    require(re.fullmatch(r"[a-z0-9_]+", name), "invalid migration name")
    try:
        db.executescript(
            f"BEGIN;\nINSERT INTO migrations(name,ts) VALUES('{name}','{STAMP}');\n" + sql
        )
        if interrupt:
            try:
                db.execute("INSERT INTO migrations(name,ts) VALUES(?,?)", (name, STAMP))
            except sqlite3.IntegrityError:
                db.rollback()
                return
            raise AssertionError("fault injection did not cause rollback")
        db.commit()
    except Exception:
        db.rollback()
        raise


def exercise(repo, revision, directory, kind, seed):
    agent = kind == "agent"
    registry = directory / "App.hs" if agent else directory.with_suffix(".hs")
    path = directory / f"{kind}_schema.sql"
    previous = names(old(repo, revision, registry))
    target = names(read(repo / registry))
    with closing(sqlite3.connect(":memory:")) as db, closing(sqlite3.connect(":memory:")) as expected:
        install_schema(db, old(repo, revision, path))
        install_schema(expected, read(repo / path))
        db.executemany("INSERT INTO migrations(name,ts) VALUES(?,?)", [(n, STAMP) for n in previous])
        db.commit()
        db.executescript(seed)
        if agent:
            marker = legacy_marker()
            require(marker.strip() == up_sql(repo / directory, MARKER).strip(), "relay SQL changed")
            apply(db, MARKER, marker)
            require(list(db.execute("SELECT internal_id,relay_accepted FROM snd_messages ORDER BY internal_id"))
                    == [(1, 1), (2, 0)], "accepted/pending marker mismatch")
            require(list(db.execute("SELECT internal_id,failed FROM snd_message_deliveries"))
                    == [(2, 0)], "pending delivery was lost")
        before = history(db)
        todo = plan(target, before)
        require(len(todo) == (7 if agent else 15), f"unexpected plan {todo}")
        require(MARKER not in todo, "383 already has the marker")
        if agent:
            require(plan(target, previous) == todo + [MARKER], "unpatched agent plan")
            require(before != target[:len(before)], "fixture did not reproduce the marker ordering problem")
        for invalid in [before[1:], sorted(before + ["20220101_unknown"]), sorted(before + [before[0]])]:
            try:
                plan(target, invalid)
            except ValueError:
                continue
            raise AssertionError("unexpected ledger accepted")
        fields, rows = contents(db)
        # Fail after the first AUTOINCREMENT schema rewrite and restart from
        # the persisted ledger. Exercise every intermediate prefix too.
        fault = next(n for n in todo if "autoincrement" in n)
        for i, name in enumerate(todo):
            require(plan(target, history(db)) == todo[i:], f"cannot resume before {name}")
            sql = up_sql(repo / directory, name)
            if name == fault:
                old_shape = shape(db)
                old_history = history(db)
                apply(db, name, sql, interrupt=True)
                require(history(db) == old_history and shape(db) == old_shape, "non-atomic migration")
            apply(db, name, sql)
        require(history(db) == target and not plan(target, history(db)), "upgrade repeated")
        db.execute("VACUUM")
        require(db.execute("PRAGMA integrity_check").fetchall() == [("ok",)], "integrity_check")
        require(not db.execute("PRAGMA foreign_key_check").fetchall(), "foreign_key_check")
        actual, wanted = shape(db), shape(expected)
        changed = sorted(k for k in actual.keys() | wanted.keys() if actual.get(k) != wanted.get(k))
        require(not changed, f"schema drift {changed}")
        _, after = contents(db, fields)
        require(rows == after, f"changed records {[t for t in rows if rows[t] != after[t]]}")
        if agent:
            ids = {"commands": 81, "snd_files": 91}
        else:
            ids = {"users": 1, "contacts": 2, "groups": 7, "group_members": 9, "files": 51}
            require(db.execute("SELECT auto_accept_group_invitations FROM users").fetchall() == [(0,)],
                    "existing users should not silently opt into group invitations")
        for table, last in ids.items():
            seq = db.execute("SELECT seq FROM sqlite_sequence WHERE name=?", (table,)).fetchall()
            require(seq == [(last,)], f"wrong sequence for {table}: {seq}")
        print(f"{kind}: {len(before)} -> {len(target)} migrations, {len(actual)} schema objects, "
              f"{sum(map(len, rows.values()))} synthetic rows preserved, rollback and resume OK")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--agent-root", type=Path, default=ROOT.parent / "rc001-mq7110")
    args = parser.parse_args()
    require(sqlite3.sqlite_version_info >= (3, 38), "SQLite >= 3.38 required for writable_schema RESET")
    require(OLD_AGENT in old(ROOT, BUILD_383, "cabal.project"), "383 agent pin changed")
    print(f"SQLite {sqlite3.sqlite_version}, synthetic 383 -> 7.1.10")
    exercise(ROOT, BUILD_383, CHAT, "chat", CHAT_DATA)
    planner = read(args.agent_root / AGENT.parent.parent / "Migrations.hs")
    require(MARKER in planner and "migrationsToRun (order migrations) (order currentMs)" in planner,
            "missing relay ordering fix in the patched agent")
    exercise(args.agent_root, OLD_AGENT, AGENT, "agent", AGENT_DATA)


if __name__ == "__main__":
    main()
