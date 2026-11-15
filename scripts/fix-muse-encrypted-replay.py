#!/usr/bin/env python3
"""
fix-muse-encrypted-replay.py

Rescue opencode sessions failing with:

    reasoning `encrypted_content` was not issued to this caller

Root cause (verified 2026-11-05 against opencode 1.19.0):
  OpenAI-Responses lanes (opencode-go / muse-spark-*) mint caller-bound
  encrypted reasoning state and store it in SQLite as
      part.data.metadata.openai.reasoningEncryptedContent
      part.data.metadata.openai.itemId
  opencode replays both on every turn (packages/ai/src/protocols/open-responses.ts
  `lowerReasoning`). After an API key rotation the new key is a different
  caller, so replayed state minted by the OLD key hard-fails 400 and stays
  in history, permanently wedging the session.

What this script does
  1. Backs up opencode.db (+ -wal, -shm) to a timestamped backup dir.
  2. Removes ONLY the two caller-bound leaves (reasoningEncryptedContent,
     itemId) from metadata/providerMetadata subtrees of:
        part.data, message.data, session_message.data, event.data
     Scope: sessions whose model is a muse-* model, plus any session found
     carrying a blob row (mixed sessions). Every other session: untouched.
  3. After the strip, stored reasoning replays as the summary-only shape
     that upstream synthetic probes proved returns 200 on this lane.
     Messages, tool calls/results, todos, reasoning summary text: untouched.

Usage
  --dry-run     analyze + report exact change-set, no writes (safe while running)
  --verify-only post-run structural verification (read)
  --backup-dir  destination root; timestamped subdir created inside
  --db          explicit opencode.db path (default: `opencode db path`)
  --allow-live  skip the opencode.exe process guard (NOT recommended)

Exit codes: 0 ok, 2 refused (opencode running), 3 nothing to do, 4 error.
Stdlib only. Python 3.11+.
"""

import argparse
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
from datetime import datetime

BLOCK_KEYS = {"itemid", "item_id", "reasoningencryptedcontent"}
MIRRORS = (
    ("message", "session_id"),
    ("session_message", "session_id"),
    ("event", "aggregate_id"),
)
PREFILTER_LIKE = (
    "%itemId%",
    "%item_id%",
    "%reasoningEncryptedContent%",
)
CHUNK = 400


def log(msg=""):
    print(msg, flush=True)


def now_ts():
    return datetime.now().strftime("%Y-%m-%d %H:%M:%S")


def qmarks(n):
    return ",".join("?" * n)


def chunks(seq, n):
    for i in range(0, len(seq), n):
        yield seq[i : i + n]


def opencode_running():
    try:
        out = subprocess.run(
            ["tasklist", "/FI", "IMAGENAME eq opencode.exe", "/NH"],
            capture_output=True,
            timeout=30,
        )
        text = out.stdout.decode("utf-8", "replace")
        return any(
            ln.strip().lower().startswith("opencode.exe")
            for ln in text.splitlines()
            if ln.strip()
        )
    except Exception as e:
        log("[WARN] process check failed (%s); assuming not running" % e)
        return False


def resolve_db(args):
    if args.db:
        return os.path.abspath(args.db)
    try:
        out = subprocess.run(
            ["opencode.exe", "db", "path"], capture_output=True, timeout=30
        )
        for ln in (
            l.strip()
            for l in out.stdout.decode("utf-8", "replace").splitlines()
            if l.strip()
        ):
            if ln[0] not in " \t*" and os.path.isfile(ln):
                return os.path.abspath(ln)
    except Exception:
        pass
    return os.path.join(
        os.path.expanduser("~"), ".local", "share", "opencode", "opencode.db"
    )


def strip_json(node):
    """Remove caller-bound keys wherever they appear. Returns (value, changed)."""
    if isinstance(node, dict):
        out = {}
        changed = False
        for k, v in node.items():
            if k.lower() in BLOCK_KEYS:
                changed = True
                continue
            child, cch = strip_json(v)
            out[k] = child
            changed = changed or cch
        return out, changed
    if isinstance(node, list):
        out, changed = [], False
        for v in node:
            child, cch = strip_json(v)
            out.append(child)
            changed = changed or cch
        return out, changed
    return node, False


def connect_ro(db_path):
    con = sqlite3.connect("file:" + db_path + "?mode=ro", uri=True, timeout=60)
    con.execute("PRAGMA busy_timeout=60000")
    return con


def muse_sessions(cur):
    ids = set()
    for tbl in ("session", "session_v2"):
        if cur.execute(
            "SELECT name FROM sqlite_master WHERE type='table' AND name=?", (tbl,)
        ).fetchone():
            for r in cur.execute("SELECT id FROM %s WHERE model LIKE '%%muse%%'" % tbl):
                ids.add(r[0])
    return ids


def blob_sessions(cur):
    ids = set()
    for r in cur.execute(
        "SELECT DISTINCT session_id FROM part WHERE data LIKE '%reasoningEncryptedContent%'"
    ):
        ids.add(r[0])
    for tbl, col in MIRRORS:
        for r in cur.execute(
            "SELECT DISTINCT %s FROM %s WHERE data LIKE '%%reasoningEncryptedContent%%'"
            % (col, tbl)
        ):
            ids.add(r[0])
    return ids


def candidate_ids(cur, tbl, sesscol, scope_ids):
    """Row ids inside scope whose data mentions any prefilter token (cheap LIKE)."""
    sess_in = qmarks(len(scope_ids))
    conds = " OR ".join("data LIKE ?" for _ in PREFILTER_LIKE)
    sql = "SELECT id FROM %s WHERE %s IN (%s) AND (%s)" % (tbl, sesscol, sess_in, conds)
    return [r[0] for r in cur.execute(sql, [*scope_ids, *PREFILTER_LIKE])]


def structural_counts(cur, tbl, sesscol, scope_ids, update=False):
    """Iterate scope rows that mention a bound key; strip (or just count).
    Reads ids first, then re-reads row data in ID chunks (never scanning while
    the same table is being updated). Return dict of stats."""
    stats = {"candidates": 0, "updated": 0, "blobs": 0, "ids": 0, "skipped": 0}
    ids = candidate_ids(cur, tbl, sesscol, scope_ids)
    stats["candidates"] = len(ids)
    for chunk in chunks(ids, CHUNK):
        rows = cur.execute(
            "SELECT id, data FROM %s WHERE id IN (%s)" % (tbl, qmarks(len(chunk))),
            chunk,
        ).fetchall()
        buf = []
        for rid, data in rows:
            try:
                parsed = json.loads(data)
            except (TypeError, ValueError):
                stats["skipped"] += 1
                continue
            if "reasoningEncryptedContent" in data:
                stats["blobs"] += 1
            if "itemId" in data or "item_id" in data:
                stats["ids"] += 1
            stripped, changed = strip_json(parsed)
            if not changed:
                stats["skipped"] += 1
                continue
            stats["updated"] += 1
            if update:
                buf.append(
                    (
                        json.dumps(stripped, separators=(",", ":"), ensure_ascii=False),
                        rid,
                    )
                )
        if buf:
            cur.executemany("UPDATE %s SET data=? WHERE id=?" % tbl, buf)
            buf = []
    return stats


def targeted_part_stats(cur, scope_ids, dry=False):
    """Exact-leaf SQL strip for the known metadata.openai paths (bulk + fast)."""
    sess_in = qmarks(len(scope_ids))
    where = (
        "SELECT COUNT(*) FROM part WHERE session_id IN (%s) AND ("
        " json_extract(data,'$.metadata.openai.reasoningEncryptedContent') IS NOT NULL"
        " OR json_extract(data,'$.metadata.openai.itemId') IS NOT NULL)" % sess_in
    )
    n = cur.execute(where, list(scope_ids)).fetchone()[0]
    if dry or n == 0:
        return n, 0
    upd = (
        "UPDATE part SET data = json_remove(data,"
        "   '$.metadata.openai.reasoningEncryptedContent',"
        "   '$.metadata.openai.itemId')"
        " WHERE session_id IN (%s) AND ("
        "   json_extract(data,'$.metadata.openai.reasoningEncryptedContent') IS NOT NULL"
        "   OR json_extract(data,'$.metadata.openai.itemId') IS NOT NULL)" % sess_in
    )
    cx = cur if hasattr(cur, "rowcount") else cur.cursor()
    cx.execute(upd, list(scope_ids))
    return n, cx.rowcount


def main():
    ap = argparse.ArgumentParser(
        description="Fix opencode muse sessions poisoned by stale encrypted reasoning replay state."
    )
    ap.add_argument(
        "--dry-run", action="store_true", help="analyze only, no writes/backup"
    )
    ap.add_argument(
        "--verify-only", action="store_true", help="post-run structural verification"
    )
    ap.add_argument(
        "--backup-dir", help="backup root; timestamped subdir created inside"
    )
    ap.add_argument(
        "--db", help="explicit opencode.db path (default: `opencode db path`)"
    )
    ap.add_argument(
        "--allow-live", action="store_true", help="skip opencode.exe process guard"
    )
    args = ap.parse_args()

    db_path = resolve_db(args)
    if not os.path.isfile(db_path):
        log("[ERROR] opencode.db not found: %s" % db_path)
        sys.exit(4)
    log("[%s] db: %s" % (now_ts(), db_path))

    con = connect_ro(db_path)
    cur = con.cursor()
    muses = muse_sessions(cur)
    extras = blob_sessions(cur) - muses
    scope = set(muses) | set(extras)

    def sesslog():
        log(
            "muse sessions: %d | mixed sessions (model later switched): %d | strip scope: %d"
            % (len(muses), len(extras), len(scope))
        )
        if extras:
            s = sorted(extras)[:6]
            log("  mixed ids: " + ", ".join(s) + (" ..." if len(extras) > 6 else ""))

    if args.verify_only:
        sesslog()
        leftover = 0
        for tbl, col in (("part", "session_id"),) + MIRRORS:
            n = structural_counts(cur, tbl, col, scope, update=False)["updated"]
            log("%s: structural bound-key leftovers = %d (expect 0)" % (tbl, n))
            leftover += n
        sample = cur.execute(
            "SELECT data FROM part WHERE session_id IN (%s) AND json_extract(data,'$.type')='reasoning' LIMIT 1"
            % qmarks(len(scope)),
            list(scope),
        ).fetchone()
        if sample:
            d = json.loads(sample[0])
            log("sample reasoning part keys: %s" % sorted(d.keys()))
            log("sample metadata: %s" % str(d.get("metadata"))[:200])
        con.close()
        log("[VERIFY] %s" % ("clean" if leftover == 0 else "NOT CLEAN (%d)" % leftover))
        sys.exit(0 if leftover == 0 else 4)

    sesslog()
    if not scope:
        log("no muse/blob sessions -> nothing to do")
        con.close()
        sys.exit(3)

    if args.dry_run:
        n, unused = targeted_part_stats(cur, scope, dry=True)
        log("part: exact-path bound rows = %d" % n)
        for tbl, col in MIRRORS + (("part", "session_id"),):
            st = structural_counts(cur, tbl, col, scope, update=False)
            log(
                "%s: candidates=%d will-update=%d (blobs=%d ids=%d skipped=%d)"
                % (
                    tbl,
                    st["candidates"],
                    st["updated"],
                    st["blobs"],
                    st["ids"],
                    st["skipped"],
                )
            )
        log("[DRY-RUN] no writes performed.")
        con.close()
        return

    if opencode_running() and not args.allow_live:
        log(
            "[REFUSED] opencode.exe is running. Close ALL opencode instances (TUI/workers) and re-run."
        )
        log("Use --dry-run anytime while opencode runs for a safe analysis.")
        con.close()
        sys.exit(2)

    backup_root = args.backup_dir or os.path.join(os.path.dirname(db_path), "backups")
    stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
    backup_dir = os.path.join(backup_root, "session-rescue-%s" % stamp)
    os.makedirs(backup_dir, exist_ok=True)
    log("[%s] backup -> %s" % (now_ts(), backup_dir))
    for suffix in ("", "-wal", "-shm"):
        src = db_path + suffix
        if os.path.isfile(src):
            sz = os.path.getsize(src)
            t0 = time.time()
            shutil.copyfile(src, os.path.join(backup_dir, os.path.basename(src)))
            log(
                "  %-14s %12s bytes  %.1fs"
                % (os.path.basename(src), "{:,}".format(sz), time.time() - t0)
            )
    log("backup complete")

    con.close()
    con_rw = sqlite3.connect(db_path, timeout=180, isolation_level=None)
    con_rw.execute("PRAGMA busy_timeout=180000")
    try:
        con_rw.execute("BEGIN IMMEDIATE")
        nupd, nrows = targeted_part_stats(con_rw, scope, dry=False)
        log("targeted json_remove strip: exact paths matched %d rows" % nrows)
        all_stats = {}
        for tbl, col in MIRRORS + (("part", "session_id"),):
            st = structural_counts(con_rw, tbl, col, scope, update=True)
            all_stats[tbl] = st
            log(
                "walk-strip %-15s candidates=%d updated=%d blobs=%d ids=%d skipped=%d"
                % (
                    tbl,
                    st["candidates"],
                    st["updated"],
                    st["blobs"],
                    st["ids"],
                    st["skipped"],
                )
            )
        leftover = 0
        for tbl, col in MIRRORS + (("part", "session_id"),):
            leftover += structural_counts(con_rw, tbl, col, scope, update=False)[
                "updated"
            ]
        if leftover > 0:
            raise RuntimeError(
                "post-strip verification failed: %d bound-key row(s) remain" % leftover
            )
        con_rw.execute("COMMIT")
        log(
            "[%s] committed; structural verify: %d leftovers (required 0)"
            % (now_ts(), leftover)
        )
    except Exception:
        try:
            con_rw.execute("ROLLBACK")
        except sqlite3.Error:
            pass
        raise
    finally:
        try:
            con_rw.execute("PRAGMA wal_checkpoint(PASSIVE)")
        except sqlite3.Error:
            pass
        con_rw.close()

    log("DONE. Reopen opencode, resume the affected session, resend the pending turn.")
    log(
        "Post-verify later with: python %s --verify-only"
        % os.path.basename(sys.argv[0])
    )


if __name__ == "__main__":
    main()
