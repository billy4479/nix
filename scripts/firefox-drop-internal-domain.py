#!/usr/bin/env -S nix shell nixpkgs#python3 --command python3
"""Rewrite *.internal.<domain> entries to *.<domain> in Firefox places.sqlite.

Updates moz_origins, moz_places (including url_hash and rev_host),
moz_inputhistory, and related references so URL bar autofill and history
autocomplete point to the new flat domains.
"""

from __future__ import annotations

import argparse
import glob
import os
import re
import shutil
import sqlite3
import sys
import tempfile
from dataclasses import dataclass
from datetime import datetime
from pathlib import Path
from urllib.parse import urlsplit, urlunsplit


@dataclass
class Stats:
    origins_renamed: int = 0
    origins_merged: int = 0
    places_renamed: int = 0
    places_merged: int = 0
    input_rewritten: int = 0
    bookmarks_touched: int = 0


def mozilla_hash_string(value: str) -> int:
    """Port of mozilla::HashString used by Firefox Places."""
    h = 0
    for byte in value.encode("utf-8"):
        h = (((h << 5) | (h >> 27)) & 0xFFFFFFFF) ^ byte
        h = (h * 0x9E3779B9) & 0xFFFFFFFF
    return h


def mozilla_hash_url(url: str) -> int:
    """Port of mozilla::places::HashURL (48-bit prefix + spec hash)."""
    colon = url.find(":")
    prefix = url[:colon] if colon != -1 else ""
    prefix_hash = mozilla_hash_string(prefix) & 0xFFFF
    url_hash = mozilla_hash_string(url) & 0xFFFFFFFF
    return (prefix_hash << 32) | url_hash


def rewrite_host(host: str, domain: str) -> str | None:
    """Rewrite '<sub...>.internal.<domain>[:port]' -> '<sub...>.<domain>[:port]'."""
    if not host or host.startswith("["):
        return None
    name, sep, port = host.partition(":")
    suffix = f".internal.{domain}".lower()
    lower_name = name.lower()
    if not lower_name.endswith(suffix) or len(lower_name) == len(suffix):
        return None
    new_name = name[: -len(suffix)] + f".{domain}"
    return f"{new_name}{sep}{port}" if sep else new_name


def rewrite_url(url: str, domain: str) -> tuple[str, str] | None:
    """Rewrite only the hostname of a URL, returning (new_url, new_hostname)."""
    parts = urlsplit(url)
    if not parts.netloc:
        return None
    userinfo, at, hostport = parts.netloc.rpartition("@")
    new_hostport = rewrite_host(hostport, domain)
    if new_hostport is None:
        return None
    new_netloc = f"{userinfo}{at}{new_hostport}" if at else new_hostport
    new_url = urlunsplit(
        (parts.scheme, new_netloc, parts.path, parts.query, parts.fragment)
    )
    new_hostname = new_hostport.partition(":")[0].lower()
    return new_url, new_hostname


def is_firefox_profile_locked(profile_dir: Path) -> bool:
    """Return True if Firefox appears to hold the profile lock."""
    lock_path = profile_dir / "lock"
    if not lock_path.is_symlink():
        return False
    try:
        target = os.readlink(lock_path)
    except OSError:
        return True
    match = re.search(r":\+(\d+)$", target)
    if not match:
        return True
    pid = int(match.group(1))
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def discover_databases(profile_arg: str | None) -> list[Path]:
    if profile_arg:
        p = Path(profile_arg).expanduser()
        if p.is_dir():
            p = p / "places.sqlite"
        if not p.is_file():
            sys.exit(f"error: places.sqlite not found at {p}")
        return [p]

    firefox_dir = Path.home() / ".mozilla" / "firefox"
    found = sorted(firefox_dir.glob("*/places.sqlite"))
    if not found:
        sys.exit(f"error: no places.sqlite found under {firefox_dir}")
    return found


def table_exists(conn: sqlite3.Connection, name: str) -> bool:
    row = conn.execute(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?", (name,)
    ).fetchone()
    return row is not None


def migrate_origins(conn: sqlite3.Connection, domain: str, stats: Stats) -> None:
    pattern = f"%.internal.{domain}%"
    rows = conn.execute(
        """
        SELECT id, prefix, host, frecency
        FROM moz_origins
        WHERE lower(host) LIKE lower(?)
        ORDER BY id
        """,
        (pattern,),
    ).fetchall()

    for old_id, prefix, old_host, old_frecency in rows:
        new_host = rewrite_host(old_host, domain)
        if new_host is None:
            continue

        existing = conn.execute(
            "SELECT id, frecency FROM moz_origins WHERE prefix = ? AND host = ?",
            (prefix, new_host),
        ).fetchone()

        if existing is not None:
            new_id, new_frecency = existing
            if old_frecency >= 0 and new_frecency >= 0:
                merged_frecency = new_frecency + old_frecency
            else:
                merged_frecency = max(new_frecency, old_frecency)

            conn.execute(
                "UPDATE moz_places SET origin_id = ? WHERE origin_id = ?",
                (new_id, old_id),
            )
            conn.execute(
                """
                UPDATE moz_origins
                SET frecency = ?, recalc_frecency = 1, recalc_alt_frecency = 1
                WHERE id = ?
                """,
                (merged_frecency, new_id),
            )
            conn.execute("DELETE FROM moz_origins WHERE id = ?", (old_id,))
            stats.origins_merged += 1
        else:
            conn.execute(
                """
                UPDATE moz_origins
                SET host = ?, recalc_frecency = 1, recalc_alt_frecency = 1
                WHERE id = ?
                """,
                (new_host, old_id),
            )
            stats.origins_renamed += 1


def merge_place(
    conn: sqlite3.Connection,
    old_id: int,
    new_id: int,
    old_row: tuple,
    now_us: int,
    has_extra: bool,
    has_metadata: bool,
    has_shortcuts: bool,
) -> int:
    (
        _id,
        _url,
        old_title,
        old_visit_count,
        old_hidden,
        old_typed,
        old_frecency,
        old_last_visit,
        old_foreign_count,
    ) = old_row

    (
        new_title,
        new_visit_count,
        new_hidden,
        new_typed,
        new_frecency,
        new_last_visit,
        new_foreign_count,
    ) = conn.execute(
        """
        SELECT title, visit_count, hidden, typed, frecency, last_visit_date, foreign_count
        FROM moz_places
        WHERE id = ?
        """,
        (new_id,),
    ).fetchone()

    conn.execute(
        "UPDATE moz_historyvisits SET place_id = ? WHERE place_id = ?",
        (new_id, old_id),
    )
    conn.execute(
        "UPDATE moz_historyvisits SET triggeringPlaceId = ? WHERE triggeringPlaceId = ?",
        (new_id, old_id),
    )

    bm_cur = conn.execute(
        """
        UPDATE moz_bookmarks
        SET fk = ?, lastModified = ?, syncChangeCounter = syncChangeCounter + 1
        WHERE fk = ?
        """,
        (new_id, now_us, old_id),
    )
    bookmarks_touched = bm_cur.rowcount

    conn.execute(
        """
        INSERT INTO moz_inputhistory (place_id, input, use_count)
        SELECT ?, input, use_count FROM moz_inputhistory WHERE place_id = ?
        ON CONFLICT(place_id, input)
        DO UPDATE SET use_count = moz_inputhistory.use_count + excluded.use_count
        """,
        (new_id, old_id),
    )
    conn.execute("DELETE FROM moz_inputhistory WHERE place_id = ?", (old_id,))

    conn.execute(
        "UPDATE OR IGNORE moz_annos SET place_id = ? WHERE place_id = ?",
        (new_id, old_id),
    )
    conn.execute("DELETE FROM moz_annos WHERE place_id = ?", (old_id,))

    conn.execute(
        "UPDATE OR IGNORE moz_keywords SET place_id = ? WHERE place_id = ?",
        (new_id, old_id),
    )
    conn.execute("DELETE FROM moz_keywords WHERE place_id = ?", (old_id,))

    if has_extra:
        conn.execute(
            "UPDATE OR IGNORE moz_places_extra SET place_id = ? WHERE place_id = ?",
            (new_id, old_id),
        )
        conn.execute("DELETE FROM moz_places_extra WHERE place_id = ?", (old_id,))

    if has_metadata:
        conn.execute(
            """
            UPDATE moz_places_metadata
            SET referrer_place_id = NULL
            WHERE (place_id = ? AND referrer_place_id = ?)
               OR (place_id = ? AND referrer_place_id = ?)
            """,
            (old_id, new_id, new_id, old_id),
        )
        conn.execute(
            "UPDATE OR IGNORE moz_places_metadata SET place_id = ? WHERE place_id = ?",
            (new_id, old_id),
        )
        conn.execute("DELETE FROM moz_places_metadata WHERE place_id = ?", (old_id,))
        conn.execute(
            """
            UPDATE moz_places_metadata
            SET referrer_place_id = CASE WHEN place_id = ? THEN NULL ELSE ? END
            WHERE referrer_place_id = ?
            """,
            (new_id, new_id, old_id),
        )

    if has_shortcuts:
        conn.execute(
            """
            UPDATE moz_newtab_shortcuts_interaction
            SET place_id = ?
            WHERE place_id = ?
            """,
            (new_id, old_id),
        )

    merged_last_visit = None
    if new_last_visit is not None and old_last_visit is not None:
        merged_last_visit = max(new_last_visit, old_last_visit)
    else:
        merged_last_visit = (
            new_last_visit if new_last_visit is not None else old_last_visit
        )

    conn.execute(
        """
        UPDATE moz_places
        SET title = ?,
            visit_count = ?,
            hidden = ?,
            typed = ?,
            frecency = ?,
            last_visit_date = ?,
            foreign_count = ?,
            recalc_frecency = 1,
            recalc_alt_frecency = 1
        WHERE id = ?
        """,
        (
            new_title if new_title else old_title,
            (new_visit_count or 0) + (old_visit_count or 0),
            min(new_hidden, old_hidden),
            max(new_typed, old_typed),
            max(new_frecency, old_frecency),
            merged_last_visit,
            (new_foreign_count or 0) + (old_foreign_count or 0),
            new_id,
        ),
    )
    conn.execute("DELETE FROM moz_places WHERE id = ?", (old_id,))
    return bookmarks_touched


def migrate_places(
    conn: sqlite3.Connection, domain: str, stats: Stats, now_us: int
) -> None:
    has_extra = table_exists(conn, "moz_places_extra")
    has_metadata = table_exists(conn, "moz_places_metadata")
    has_shortcuts = table_exists(conn, "moz_newtab_shortcuts_interaction")

    pattern = f"%.internal.{domain}%"
    rows = conn.execute(
        """
        SELECT id, url, title, visit_count, hidden, typed, frecency,
               last_visit_date, foreign_count
        FROM moz_places
        WHERE lower(url) LIKE lower(?)
        ORDER BY id
        """,
        (pattern,),
    ).fetchall()

    for row in rows:
        old_id, old_url = row[0], row[1]
        rewritten = rewrite_url(old_url, domain)
        if rewritten is None:
            continue
        new_url, new_hostname = rewritten
        new_rev_host = new_hostname[::-1] + "."
        new_url_hash = mozilla_hash_url(new_url)

        existing = conn.execute(
            "SELECT id FROM moz_places WHERE url_hash = ? AND url = ?",
            (new_url_hash, new_url),
        ).fetchone()
        if existing is None:
            existing = conn.execute(
                "SELECT id FROM moz_places WHERE url = ?",
                (new_url,),
            ).fetchone()

        if existing is not None and existing[0] != old_id:
            stats.bookmarks_touched += merge_place(
                conn,
                old_id,
                existing[0],
                row,
                now_us,
                has_extra,
                has_metadata,
                has_shortcuts,
            )
            stats.places_merged += 1
        else:
            conn.execute(
                """
                UPDATE moz_places
                SET url = ?,
                    rev_host = ?,
                    url_hash = ?,
                    recalc_frecency = 1,
                    recalc_alt_frecency = 1
                WHERE id = ?
                """,
                (new_url, new_rev_host, new_url_hash, old_id),
            )
            bm_cur = conn.execute(
                """
                UPDATE moz_bookmarks
                SET lastModified = ?, syncChangeCounter = syncChangeCounter + 1
                WHERE fk = ?
                """,
                (now_us, old_id),
            )
            stats.bookmarks_touched += bm_cur.rowcount
            stats.places_renamed += 1


def migrate_inputhistory(conn: sqlite3.Connection, domain: str, stats: Stats) -> None:
    suffix_re = re.compile(rf"\.internal\.{re.escape(domain)}", re.IGNORECASE)
    pattern = f"%.internal.{domain}%"
    rows = conn.execute(
        """
        SELECT place_id, input, use_count
        FROM moz_inputhistory
        WHERE lower(input) LIKE lower(?)
        """,
        (pattern,),
    ).fetchall()

    for place_id, old_input, use_count in rows:
        new_input = suffix_re.sub(f".{domain}", old_input)
        if new_input == old_input:
            continue
        conn.execute(
            """
            INSERT INTO moz_inputhistory (place_id, input, use_count)
            VALUES (?, ?, ?)
            ON CONFLICT(place_id, input)
            DO UPDATE SET use_count = moz_inputhistory.use_count + excluded.use_count
            """,
            (place_id, new_input, use_count),
        )
        conn.execute(
            "DELETE FROM moz_inputhistory WHERE place_id = ? AND input = ?",
            (place_id, old_input),
        )
        stats.input_rewritten += 1


def run_migration(db_path: Path, domain: str) -> Stats:
    stats = Stats()
    now_us = int(datetime.now().timestamp() * 1_000_000)

    conn = sqlite3.connect(db_path, timeout=2.0, isolation_level=None)
    try:
        conn.execute("PRAGMA foreign_keys = ON")
        conn.execute("BEGIN IMMEDIATE")
        try:
            migrate_origins(conn, domain, stats)
            migrate_places(conn, domain, stats, now_us)
            migrate_inputhistory(conn, domain, stats)

            fk_errors = conn.execute("PRAGMA foreign_key_check").fetchall()
            if fk_errors:
                raise RuntimeError(
                    f"foreign_key_check failed ({len(fk_errors)} errors): {fk_errors[:3]}"
                )
            integrity = conn.execute("PRAGMA quick_check").fetchone()[0]
            if integrity != "ok":
                raise RuntimeError(f"quick_check failed: {integrity}")

            conn.execute("COMMIT")
        except Exception:
            conn.execute("ROLLBACK")
            raise
    finally:
        conn.close()

    return stats


def process_database(
    db_path: Path, domain: str, dry_run: bool, no_backup: bool
) -> None:
    profile_dir = db_path.parent
    print(f"Profile: {profile_dir}")

    if dry_run:
        with tempfile.TemporaryDirectory() as tmpdir:
            for src in glob.glob(str(db_path) + "*"):
                shutil.copy2(src, tmpdir)
            tmp_db = Path(tmpdir) / db_path.name
            stats = run_migration(tmp_db, domain)
            print_stats(stats, dry_run=True)
        return

    if is_firefox_profile_locked(profile_dir):
        sys.exit(
            f"error: Firefox appears to be running on {profile_dir}.\n"
            "Close Firefox completely before running this script (or pass --dry-run)."
        )

    if not no_backup:
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        backup_path = db_path.with_name(f"{db_path.name}.bak-{stamp}")
        shutil.copy2(db_path, backup_path)
        print(f"  Backup: {backup_path}")

    stats = run_migration(db_path, domain)
    print_stats(stats, dry_run=False)


def print_stats(stats: Stats, dry_run: bool) -> None:
    prefix = "  [dry-run] " if dry_run else "  "
    print(
        f"{prefix}origins: {stats.origins_renamed} renamed, {stats.origins_merged} merged"
    )
    print(
        f"{prefix}places: {stats.places_renamed} renamed, {stats.places_merged} merged"
    )
    print(f"{prefix}input history entries rewritten: {stats.input_rewritten}")
    print(f"{prefix}bookmarks updated: {stats.bookmarks_touched}")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Rewrite *.internal.<domain> entries to *.<domain> in Firefox history."
    )
    parser.add_argument(
        "--domain",
        default="polpetta.online",
        help="Base domain to strip '.internal' from (default: polpetta.online)",
    )
    parser.add_argument(
        "--profile",
        help="Path to a Firefox profile directory or places.sqlite (default: auto-discover)",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Simulate the migration on a temporary copy without modifying Firefox data",
    )
    parser.add_argument(
        "--no-backup",
        action="store_true",
        help="Do not create a places.sqlite.bak-* backup before modifying",
    )
    args = parser.parse_args()

    dbs = discover_databases(args.profile)
    for db_path in dbs:
        process_database(db_path, args.domain, args.dry_run, args.no_backup)


if __name__ == "__main__":
    main()
