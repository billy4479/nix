import http.server
import json
import os
import sqlite3
import tempfile
import threading
import unittest
import urllib.parse
from pathlib import Path

import qbit_cleanup


class FakeArrAndQbitServer:
    """Minimal local HTTP server mocking both Radarr/Sonarr queue API and qBittorrent WebUI API."""

    def __init__(self) -> None:
        self.api_key = "test-api-key"
        self.qbit_user = "admin"
        self.qbit_pass = "secret"
        self.login_ok_body = "Ok."
        self.queue_records: list[dict] = []
        self.preferences: dict = {"max_ratio_enabled": True, "max_ratio": 4.0}
        self.torrents: list[dict] = []
        self.torrent_files: dict[str, list[dict]] = {}
        self.deleted_requests: list[dict[str, str]] = []
        self._authed = False

        outer = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: object) -> None:
                return

            def _send_json(self, obj: object, status: int = 200) -> None:
                body = json.dumps(obj).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def _send_text(
                self,
                text: str,
                status: int = 200,
                headers: dict[str, str] | None = None,
            ) -> None:
                body = text.encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "text/plain")
                if headers:
                    for k, v in headers.items():
                        self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def _require_qbit_auth(self) -> bool:
                if "SID=ok" not in (self.headers.get("Cookie") or ""):
                    self._send_text("Forbidden", status=403)
                    return False
                return True

            def do_GET(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                qs = urllib.parse.parse_qs(parsed.query)

                if parsed.path == "/api/v3/queue":
                    if self.headers.get("X-Api-Key") != outer.api_key:
                        self._send_text("Unauthorized", status=401)
                        return
                    self._send_json(
                        {
                            "page": 1,
                            "pageSize": 500,
                            "totalRecords": len(outer.queue_records),
                            "records": outer.queue_records,
                        }
                    )
                    return

                if not self._require_qbit_auth():
                    return

                if parsed.path == "/api/v2/app/preferences":
                    self._send_json(outer.preferences)
                elif parsed.path == "/api/v2/torrents/info":
                    cat = (qs.get("category") or [None])[0]
                    items = [
                        t for t in outer.torrents if cat is None or t["category"] == cat
                    ]
                    self._send_json(items)
                elif parsed.path == "/api/v2/torrents/files":
                    h = (qs.get("hash") or [""])[0].lower()
                    self._send_json(outer.torrent_files.get(h, []))
                else:
                    self._send_text("Not Found", status=404)

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length).decode("utf-8")
                form = {k: v[0] for k, v in urllib.parse.parse_qs(raw).items()}

                if self.path == "/api/v2/auth/login":
                    if (
                        form.get("username") == outer.qbit_user
                        and form.get("password") == outer.qbit_pass
                    ):
                        outer._authed = True
                        self._send_text(
                            outer.login_ok_body,
                            headers={"Set-Cookie": "SID=ok; Path=/"},
                        )
                    else:
                        self._send_text("Fails.")
                    return

                if not self._require_qbit_auth():
                    return

                if self.path == "/api/v2/torrents/delete":
                    outer.deleted_requests.append(form)
                    self._send_text("Ok.")
                else:
                    self._send_text("Not Found", status=404)

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()


class QbitCleanupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmpdir = tempfile.TemporaryDirectory()
        self.root = Path(self.tmpdir.name)
        self.config_dir = self.root / "config"
        self.qbit_dir = self.root / "data" / "qbittorrent"
        self.library_dir = self.root / "data" / "library"
        self.config_dir.mkdir(parents=True)
        self.qbit_dir.mkdir(parents=True)
        self.library_dir.mkdir(parents=True)
        self.server = FakeArrAndQbitServer()

    def tearDown(self) -> None:
        self.server.close()
        self.tmpdir.cleanup()

    def _setup_arr(self, app: str, category: str) -> None:
        (self.config_dir / "config.xml").write_text(
            f"<Config><Port>{self.server.port}</Port>"
            f"<ApiKey>{self.server.api_key}</ApiKey>"
            f"<UrlBase></UrlBase></Config>",
            encoding="utf-8",
        )
        db_path = self.config_dir / f"{app}.db"
        conn = sqlite3.connect(db_path)
        conn.execute(
            "CREATE TABLE DownloadClients "
            "(Id INTEGER PRIMARY KEY, Enable INTEGER, Name TEXT, Implementation TEXT, Settings TEXT)"
        )
        cat_key = "movieCategory" if app == "radarr" else "tvCategory"
        settings = json.dumps(
            {
                "host": "127.0.0.1",
                "port": self.server.port,
                "useSsl": False,
                "username": self.server.qbit_user,
                "password": self.server.qbit_pass,
                cat_key: category,
            }
        )
        conn.execute(
            "INSERT INTO DownloadClients (Enable, Name, Implementation, Settings) "
            "VALUES (1, 'qBittorrent', 'QBittorrent', ?)",
            (settings,),
        )
        conn.commit()
        conn.close()

    def _add_torrent(
        self,
        t_hash: str,
        name: str,
        category: str,
        files: list[tuple[str, bool]],
        *,
        progress: float = 1.0,
        completion_on: int = 1700000000,
        ratio: float = 4.5,
        ratio_limit: float = -2,
    ) -> None:
        """Create torrent files on disk; files is [(rel_path, create_hardlink)]."""
        self.server.torrents.append(
            {
                "hash": t_hash,
                "name": name,
                "category": category,
                "progress": progress,
                "completion_on": completion_on,
                "ratio": ratio,
                "ratio_limit": ratio_limit,
                "save_path": str(self.qbit_dir),
            }
        )
        file_entries = []
        for rel_path, linked in files:
            src = self.qbit_dir / rel_path
            src.parent.mkdir(parents=True, exist_ok=True)
            src.write_bytes(b"media")
            if linked:
                dst = self.library_dir / t_hash / Path(rel_path).name
                dst.parent.mkdir(parents=True, exist_ok=True)
                os.link(src, dst)
            file_entries.append({"name": rel_path})
        self.server.torrent_files[t_hash.lower()] = file_entries

    def test_deletes_only_unlinked_torrents_above_ratio_threshold(self) -> None:
        self._setup_arr("radarr", "radarr")

        # 1. Orphaned movie above global ratio (4.0) -> SHOULD BE DELETED
        self._add_torrent(
            "aaaa", "OrphanMovie", "radarr", [("orphan.mkv", False)], ratio=4.2
        )
        # 2. Still hardlinked movie -> KEEP
        self._add_torrent(
            "bbbb", "LinkedMovie", "radarr", [("linked.mkv", True)], ratio=5.0
        )
        # 3. Orphaned movie BELOW global ratio (4.0) -> KEEP
        self._add_torrent(
            "cccc", "LowRatioMovie", "radarr", [("lowratio.mkv", False)], ratio=1.8
        )
        # 4. Orphaned movie with per-torrent ratio_limit=1.0 and ratio=1.5 -> SHOULD BE DELETED
        self._add_torrent(
            "dddd",
            "CustomLimitOk",
            "radarr",
            [("custom_ok.mkv", False)],
            ratio=1.5,
            ratio_limit=1.0,
        )
        # 5. Orphaned movie with per-torrent ratio_limit=-1 (unlimited) -> SHOULD BE DELETED
        self._add_torrent(
            "eeee",
            "UnlimitedMovie",
            "radarr",
            [("unlim.mkv", False)],
            ratio=0.1,
            ratio_limit=-1,
        )
        # 6. Orphaned torrent in different category -> KEEP
        self._add_torrent(
            "ffff", "ManualTorrent", "", [("manual.mkv", False)], ratio=10.0
        )
        # 7. Still downloading -> KEEP
        self._add_torrent(
            "1111",
            "DownloadingMovie",
            "radarr",
            [("dl.mkv", False)],
            progress=0.5,
            completion_on=0,
            ratio=5.0,
        )
        # 8. Completed but still in Radarr queue (pending import) -> KEEP
        self._add_torrent(
            "2222", "QueuedMovie", "radarr", [("queued.mkv", False)], ratio=5.0
        )
        self.server.queue_records.append({"downloadId": "2222"})

        rc = qbit_cleanup.run(
            self.config_dir,
            {"radarr_eventtype": "MovieDelete", "radarr_movie_deletedfiles": "True"},
            dry_run=False,
            cli_test=False,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(self.server.deleted_requests), 1)
        deleted_hashes = set(self.server.deleted_requests[0]["hashes"].split("|"))
        self.assertEqual(deleted_hashes, {"aaaa", "dddd", "eeee"})
        self.assertEqual(self.server.deleted_requests[0]["deleteFiles"], "true")

    def test_season_pack_kept_until_all_episodes_unlinked(self) -> None:
        self._setup_arr("sonarr", "tv-sonarr")
        self._add_torrent(
            "9999",
            "Show.S01",
            "tv-sonarr",
            [
                ("Show.S01/ep1.mkv", True),
                ("Show.S01/ep2.mkv", False),
                ("Show.S01/info.nfo", False),
            ],
            ratio=4.0,
        )

        # Still has ep1 hardlinked -> must NOT delete
        qbit_cleanup.run(
            self.config_dir,
            {"sonarr_eventtype": "EpisodeFileDelete"},
            dry_run=False,
            cli_test=False,
        )
        self.assertEqual(self.server.deleted_requests, [])

        # Remove last hardlink -> now delete
        (self.library_dir / "9999" / "ep1.mkv").unlink()
        qbit_cleanup.run(
            self.config_dir,
            {"sonarr_eventtype": "EpisodeFileDelete"},
            dry_run=False,
            cli_test=False,
        )
        self.assertEqual(len(self.server.deleted_requests), 1)
        self.assertEqual(self.server.deleted_requests[0]["hashes"], "9999")

    def test_deletedfiles_false_is_noop(self) -> None:
        self._setup_arr("radarr", "radarr")
        self._add_torrent(
            "aaaa", "OrphanMovie", "radarr", [("orphan.mkv", False)], ratio=10.0
        )

        rc = qbit_cleanup.run(
            self.config_dir,
            {"radarr_eventtype": "MovieDelete", "radarr_movie_deletedfiles": "False"},
            dry_run=False,
            cli_test=False,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(self.server.deleted_requests, [])

    def test_event_test_verifies_connectivity_without_deleting(self) -> None:
        self._setup_arr("radarr", "radarr")
        self._add_torrent(
            "aaaa", "OrphanMovie", "radarr", [("orphan.mkv", False)], ratio=10.0
        )

        # Verify both qBittorrent 4.x ("Ok.") and 5.3+ (empty 200 body) login responses.
        for ok_body in ("Ok.", ""):
            self.server.login_ok_body = ok_body
            rc = qbit_cleanup.run(
                self.config_dir,
                {"radarr_eventtype": "Test"},
                dry_run=False,
                cli_test=False,
            )
            self.assertEqual(rc, 0)
        self.assertEqual(self.server.deleted_requests, [])

    def test_skips_torrent_with_no_files_on_disk(self) -> None:
        self._setup_arr("radarr", "radarr")
        self.server.torrents.append(
            {
                "hash": "dead",
                "name": "MissingFiles",
                "category": "radarr",
                "progress": 1.0,
                "completion_on": 1700000000,
                "ratio": 10.0,
                "ratio_limit": -2,
                "save_path": str(self.qbit_dir),
            }
        )
        self.server.torrent_files["dead"] = [{"name": "does_not_exist.mkv"}]

        rc = qbit_cleanup.run(
            self.config_dir,
            {"radarr_eventtype": "MovieDelete", "radarr_movie_deletedfiles": "True"},
            dry_run=False,
            cli_test=False,
        )
        self.assertEqual(rc, 0)
        self.assertEqual(self.server.deleted_requests, [])


if __name__ == "__main__":
    unittest.main()
