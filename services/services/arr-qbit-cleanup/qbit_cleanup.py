#!/usr/bin/env python3
"""Delete orphaned qBittorrent torrents when Radarr/Sonarr deletes media.

Designed to run as a Radarr/Sonarr Custom Script inside the container:
- Reads qBittorrent connection settings and category from /config/{radarr,sonarr}.db
- Reads the local API key from /config/config.xml to inspect /api/v3/queue
- Deletes a completed torrent (with files) only when:
  1. It belongs to the Radarr/Sonarr category
  2. It is 100% downloaded and not in Radarr/Sonarr's queue
  3. Its share ratio meets qBittorrent's configured ratio threshold
  4. All of its existing files on disk have st_nlink == 1 (no library hardlinks left)
"""

from __future__ import annotations

import argparse
import dataclasses
import fcntl
import http.cookiejar
import json
import os
import sqlite3
import sys
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET
from collections.abc import Mapping
from pathlib import Path
from typing import Any


@dataclasses.dataclass(frozen=True)
class AppContext:
    name: str
    db_path: Path
    category_key: str
    queue_param: str
    deleted_files_env: str
    event_type: str | None


@dataclasses.dataclass(frozen=True)
class QbitClientConfig:
    name: str
    base_url: str
    username: str
    password: str
    category: str


def log(msg: str) -> None:
    print(f"[qbit-cleanup] {msg}", file=sys.stderr, flush=True)


def detect_app(config_dir: Path, env: Mapping[str, str]) -> AppContext:
    if "radarr_eventtype" in env:
        return AppContext(
            name="radarr",
            db_path=config_dir / "radarr.db",
            category_key="movieCategory",
            queue_param="includeUnknownMovieItems=true",
            deleted_files_env="radarr_movie_deletedfiles",
            event_type=env["radarr_eventtype"],
        )
    if "sonarr_eventtype" in env:
        return AppContext(
            name="sonarr",
            db_path=config_dir / "sonarr.db",
            category_key="tvCategory",
            queue_param="includeUnknownSeriesItems=true",
            deleted_files_env="sonarr_series_deletedfiles",
            event_type=env["sonarr_eventtype"],
        )
    if (config_dir / "radarr.db").exists():
        return AppContext(
            name="radarr",
            db_path=config_dir / "radarr.db",
            category_key="movieCategory",
            queue_param="includeUnknownMovieItems=true",
            deleted_files_env="radarr_movie_deletedfiles",
            event_type=None,
        )
    if (config_dir / "sonarr.db").exists():
        return AppContext(
            name="sonarr",
            db_path=config_dir / "sonarr.db",
            category_key="tvCategory",
            queue_param="includeUnknownSeriesItems=true",
            deleted_files_env="sonarr_series_deletedfiles",
            event_type=None,
        )
    raise RuntimeError(f"Could not detect Radarr or Sonarr in {config_dir}")


def decide_action(ctx: AppContext, env: Mapping[str, str], cli_test: bool) -> str:
    if cli_test or ctx.event_type == "Test":
        return "test"
    if ctx.event_type is None:
        return "cleanup"
    if ctx.event_type in ("MovieDelete", "SeriesDelete"):
        if env.get(ctx.deleted_files_env, "").lower() == "false":
            log(f"Ignoring {ctx.event_type}: files were not deleted")
            return "skip"
        return "cleanup"
    if ctx.event_type in ("MovieFileDelete", "EpisodeFileDelete"):
        return "cleanup"
    log(f"Ignoring unsupported event type: {ctx.event_type}")
    return "skip"


def load_arr_config(config_dir: Path) -> tuple[int, str, str]:
    tree = ET.parse(config_dir / "config.xml")
    root = tree.getroot()
    port_text = (root.findtext("Port") or "").strip()
    api_key = (root.findtext("ApiKey") or "").strip()
    url_base = (root.findtext("UrlBase") or "").strip()
    if not port_text or not api_key:
        raise RuntimeError(f"Missing Port or ApiKey in {config_dir / 'config.xml'}")
    if url_base and not url_base.startswith("/"):
        url_base = "/" + url_base
    url_base = url_base.rstrip("/")
    return int(port_text), api_key, url_base


def load_qbit_clients(db_path: Path, category_key: str) -> list[QbitClientConfig]:
    uri = f"file:{urllib.parse.quote(str(db_path))}?mode=ro"
    conn = sqlite3.connect(uri, uri=True, timeout=10.0)
    try:
        rows = conn.execute(
            "SELECT Name, Settings FROM DownloadClients "
            "WHERE Implementation = 'QBittorrent' AND Enable = 1"
        ).fetchall()
    finally:
        conn.close()

    clients: list[QbitClientConfig] = []
    for name, settings_raw in rows:
        settings = json.loads(settings_raw)
        scheme = "https" if settings.get("useSsl") else "http"
        host = settings.get("host", "127.0.0.1")
        port = settings.get("port", 8080)
        url_base = (settings.get("urlBase") or "").strip().strip("/")
        base_url = f"{scheme}://{host}:{port}"
        if url_base:
            base_url = f"{base_url}/{url_base}"
        clients.append(
            QbitClientConfig(
                name=name,
                base_url=base_url,
                username=settings.get("username") or "",
                password=settings.get("password") or "",
                category=(settings.get(category_key) or "").strip(),
            )
        )
    return clients


def fetch_arr_queue_hashes(
    port: int, api_key: str, url_base: str, queue_param: str, timeout: float = 15.0
) -> set[str]:
    hashes: set[str] = set()
    page = 1
    page_size = 500
    while True:
        url = (
            f"http://127.0.0.1:{port}{url_base}/api/v3/queue"
            f"?page={page}&pageSize={page_size}&{queue_param}"
        )
        req = urllib.request.Request(url, headers={"X-Api-Key": api_key})
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode("utf-8"))
        records = data.get("records") or []
        for rec in records:
            dl_id = rec.get("downloadId")
            if isinstance(dl_id, str) and dl_id:
                hashes.add(dl_id.lower())
        total = int(data.get("totalRecords", len(records)))
        if page * page_size >= total or not records:
            break
        page += 1
    return hashes


class QbitApi:
    def __init__(self, cfg: QbitClientConfig, timeout: float = 15.0) -> None:
        self.cfg = cfg
        self.timeout = timeout
        self._opener = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar())
        )

    def _request(self, path: str, data: dict[str, str] | None = None) -> bytes:
        url = f"{self.cfg.base_url}{path}"
        encoded = (
            urllib.parse.urlencode(data).encode("utf-8") if data is not None else None
        )
        req = urllib.request.Request(
            url, data=encoded, headers={"Referer": self.cfg.base_url}
        )
        with self._opener.open(req, timeout=self.timeout) as resp:
            return resp.read()

    def login(self) -> None:
        if not self.cfg.username and not self.cfg.password:
            return
        body = (
            self._request(
                "/api/v2/auth/login",
                {"username": self.cfg.username, "password": self.cfg.password},
            )
            .decode("utf-8", errors="replace")
            .strip()
        )
        # qBittorrent 4.x returns "Ok.", while 5.3+ returns an empty 200 body
        # (and 401/403 on failure).
        if body not in ("", "Ok."):
            raise RuntimeError(
                f"qBittorrent login failed for {self.cfg.name} ({self.cfg.base_url}): {body}"
            )

    def get_preferences(self) -> dict[str, Any]:
        return json.loads(self._request("/api/v2/app/preferences").decode("utf-8"))

    def get_torrents(self, category: str) -> list[dict[str, Any]]:
        query = urllib.parse.urlencode({"category": category})
        return json.loads(
            self._request(f"/api/v2/torrents/info?{query}").decode("utf-8")
        )

    def get_torrent_files(self, torrent_hash: str) -> list[dict[str, Any]]:
        query = urllib.parse.urlencode({"hash": torrent_hash})
        return json.loads(
            self._request(f"/api/v2/torrents/files?{query}").decode("utf-8")
        )

    def delete_torrents(self, hashes: list[str], delete_files: bool = True) -> None:
        if not hashes:
            return
        self._request(
            "/api/v2/torrents/delete",
            {
                "hashes": "|".join(hashes),
                "deleteFiles": "true" if delete_files else "false",
            },
        )


def effective_ratio_limit(
    torrent: Mapping[str, Any], prefs: Mapping[str, Any]
) -> float | None:
    """Return the minimum share ratio required before deleting, or None if unlimited."""
    limit = torrent.get("ratio_limit", -2)
    if limit is not None and float(limit) >= 0:
        return float(limit)
    if limit == -1:
        return None
    if prefs.get("max_ratio_enabled") and float(prefs.get("max_ratio", -1)) >= 0:
        return float(prefs["max_ratio"])
    return None


def has_remaining_hardlinks(
    save_path: str, files: list[Mapping[str, Any]]
) -> bool | None:
    """Check whether any existing file in the torrent still has st_nlink > 1.

    Returns:
      True  - at least one existing file is still hardlinked elsewhere
      False - at least one file exists on disk and all existing files have st_nlink == 1
      None  - no torrent files were found on disk (skip safely)
    """
    existing = 0
    for entry in files:
        rel_name = entry.get("name")
        if not rel_name:
            continue
        full_path = os.path.join(save_path, rel_name)
        try:
            st = os.lstat(full_path)
        except FileNotFoundError:
            continue
        existing += 1
        if st.st_nlink > 1:
            return True
    if existing == 0:
        return None
    return False


def find_deletable_torrents(
    api: QbitApi,
    category: str,
    queue_hashes: set[str],
) -> list[dict[str, Any]]:
    if not category:
        log(f"Skipping client {api.cfg.name}: empty category configured")
        return []

    prefs = api.get_preferences()
    torrents = api.get_torrents(category)
    deletable: list[dict[str, Any]] = []

    for torrent in torrents:
        t_hash = str(torrent.get("hash", "")).lower()
        name = str(torrent.get("name", t_hash))

        # Double-check category match in case of API quirks.
        if torrent.get("category") != category:
            continue

        # Never touch incomplete torrents.
        if (
            float(torrent.get("progress", 0.0)) < 1.0
            or int(torrent.get("completion_on", 0)) <= 0
        ):
            continue

        # Never touch torrents still tracked in Radarr/Sonarr's queue.
        if t_hash in queue_hashes:
            continue

        # Respect qBittorrent's ratio threshold.
        ratio_threshold = effective_ratio_limit(torrent, prefs)
        ratio = float(torrent.get("ratio", 0.0))
        if ratio_threshold is not None and ratio < ratio_threshold:
            log(f"Keeping {name}: ratio {ratio:.2f} < threshold {ratio_threshold:.2f}")
            continue

        save_path = str(torrent.get("save_path", ""))
        files = api.get_torrent_files(t_hash)
        linked = has_remaining_hardlinks(save_path, files)
        if linked is True:
            continue
        if linked is None:
            log(f"Skipping {name}: no files found under {save_path!r} (path mismatch?)")
            continue

        deletable.append(torrent)

    return deletable


def run(config_dir: Path, env: Mapping[str, str], dry_run: bool, cli_test: bool) -> int:
    ctx = detect_app(config_dir, env)
    action = decide_action(ctx, env, cli_test)
    if action == "skip":
        return 0

    port, api_key, url_base = load_arr_config(config_dir)
    clients = load_qbit_clients(ctx.db_path, ctx.category_key)
    if not clients:
        log(f"No enabled qBittorrent download clients found in {ctx.db_path}")
        return 0

    lock_path = Path(f"/tmp/qbit-cleanup-{ctx.name}.lock")
    with lock_path.open("w") as lock_file:
        fcntl.flock(lock_file.fileno(), fcntl.LOCK_EX)

        queue_hashes = fetch_arr_queue_hashes(port, api_key, url_base, ctx.queue_param)

        for client_cfg in clients:
            api = QbitApi(client_cfg)
            api.login()
            if action == "test":
                api.get_preferences()
                api.get_torrents(client_cfg.category)
                log(
                    f"Test OK for {ctx.name} -> {client_cfg.name} "
                    f"(category={client_cfg.category!r}, queue={len(queue_hashes)})"
                )
                continue

            deletable = find_deletable_torrents(api, client_cfg.category, queue_hashes)
            if not deletable:
                log(f"No orphaned torrents to delete on {client_cfg.name}")
                continue

            for torrent in deletable:
                action_word = "Would delete" if dry_run else "Deleting"
                log(
                    f"{action_word} torrent {torrent.get('name')} "
                    f"(hash={torrent.get('hash')}, ratio={float(torrent.get('ratio', 0.0)):.2f})"
                )

            if not dry_run:
                api.delete_torrents(
                    [str(t["hash"]) for t in deletable], delete_files=True
                )

    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Delete orphaned qBittorrent torrents on Radarr/Sonarr delete events."
    )
    parser.add_argument(
        "--config-dir",
        type=Path,
        default=Path("/config"),
        help="Path to Radarr/Sonarr config directory (default: /config).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Log torrents that would be deleted without deleting them.",
    )
    parser.add_argument(
        "--test",
        action="store_true",
        help="Verify connectivity to Radarr/Sonarr and qBittorrent without deleting.",
    )
    args = parser.parse_args(argv)
    return run(args.config_dir, os.environ, dry_run=args.dry_run, cli_test=args.test)


if __name__ == "__main__":
    sys.exit(main())
