import json
import os
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.request import Request, urlopen

package = Path(sys.argv[1])
postgres = Path(sys.argv[2])
redis = Path(sys.argv[3])

server_bin = package / "bin/affine-server"
predeploy_bin = package / "bin/affine-server-predeploy"
cli_bin = package / "bin/affine-server-cli"
runtime = package / "lib/affine-server"

assert not [p for p in runtime.rglob("*") if p.is_symlink() and not p.exists()]
assert (runtime / "dist/server-native.x64.node").is_file()
assert (runtime / "static/index.html").is_file()
assert (runtime / "static/admin/index.html").is_file()
assert (runtime / "static/mobile/index.html").is_file()


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


pg_port = free_port()
redis_port = free_port()
app_port = free_port()

with tempfile.TemporaryDirectory() as tmp:
    tmp_path = Path(tmp)
    pg_data = tmp_path / "pgdata"
    pg_sock = tmp_path / "pgsock"
    pg_sock.mkdir()
    redis_dir = tmp_path / "redis"
    redis_dir.mkdir()

    subprocess.run(
        [
            postgres / "bin/initdb",
            "-D",
            str(pg_data),
            "-U",
            "affine",
            "--auth=trust",
            "--no-locale",
            "--encoding=UTF8",
        ],
        check=True,
    )

    pg_proc = subprocess.Popen(
        [
            postgres / "bin/postgres",
            "-D",
            str(pg_data),
            "-k",
            str(pg_sock),
            "-h",
            "127.0.0.1",
            "-p",
            str(pg_port),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    redis_proc = subprocess.Popen(
        [
            redis / "bin/redis-server",
            "--bind",
            "127.0.0.1",
            "--port",
            str(redis_port),
            "--save",
            "",
            "--appendonly",
            "no",
            "--dir",
            str(redis_dir),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    server_proc = None
    try:
        # Wait for PostgreSQL
        deadline = time.monotonic() + 30
        while True:
            res = subprocess.run(
                [
                    postgres / "bin/pg_isready",
                    "-h",
                    "127.0.0.1",
                    "-p",
                    str(pg_port),
                    "-U",
                    "affine",
                ],
                capture_output=True,
            )
            if res.returncode == 0:
                break
            assert pg_proc.poll() is None, "postgres exited unexpectedly"
            assert time.monotonic() < deadline, "postgres did not become ready"
            time.sleep(0.2)

        subprocess.run(
            [
                postgres / "bin/createdb",
                "-h",
                "127.0.0.1",
                "-p",
                str(pg_port),
                "-U",
                "affine",
                "affine",
            ],
            check=True,
        )

        # Wait for Redis
        deadline = time.monotonic() + 15
        while True:
            res = subprocess.run(
                [
                    redis / "bin/redis-cli",
                    "-h",
                    "127.0.0.1",
                    "-p",
                    str(redis_port),
                    "PING",
                ],
                capture_output=True,
                text=True,
            )
            if res.returncode == 0 and "PONG" in res.stdout:
                break
            assert redis_proc.poll() is None, "redis exited unexpectedly"
            assert time.monotonic() < deadline, "redis did not become ready"
            time.sleep(0.2)

        app_env = {
            "HOME": os.environ["HOME"],
            "PATH": "",
            "DATABASE_URL": f"postgresql://affine@127.0.0.1:{pg_port}/affine",
            "REDIS_SERVER_HOST": "127.0.0.1",
            "REDIS_SERVER_PORT": str(redis_port),
            "AFFINE_SERVER_HOST": "127.0.0.1",
            "AFFINE_SERVER_PORT": str(app_port),
            "AFFINE_SERVER_EXTERNAL_URL": f"http://127.0.0.1:{app_port}",
            "AFFINE_INDEXER_ENABLED": "false",
        }

        # Run predeploy (generates private.key, runs Prisma migrations + data migrations)
        subprocess.run([predeploy_bin], env=app_env, check=True, timeout=120)
        assert (Path(os.environ["HOME"]) / ".affine/config/private.key").is_file()

        # Verify CLI wrapper works standalone
        subprocess.run([cli_bin, "--help"], env=app_env, check=True, timeout=30)

        # Start AFFiNE server and verify web, admin, and GraphQL endpoints
        log_path = tmp_path / "server.log"
        with open(log_path, "w+") as log:
            server_proc = subprocess.Popen(
                [server_bin],
                env=app_env,
                stdout=log,
                stderr=subprocess.STDOUT,
            )
            deadline = time.monotonic() + 90
            while True:
                if server_proc.poll() is not None:
                    log.seek(0)
                    print(log.read())
                    raise AssertionError("affine-server exited before serving HTTP")
                try:
                    with urlopen(f"http://127.0.0.1:{app_port}/", timeout=2) as resp:
                        web_html = resp.read().decode()
                    break
                except OSError:
                    if time.monotonic() >= deadline:
                        log.seek(0)
                        print(log.read())
                        raise
                    time.sleep(0.5)

            assert "<html" in web_html.lower(), "root response is not HTML"

            with urlopen(f"http://127.0.0.1:{app_port}/admin", timeout=5) as resp:
                admin_html = resp.read().decode()
                assert resp.status == 200 and "<html" in admin_html.lower()

            gql_req = Request(
                f"http://127.0.0.1:{app_port}/graphql",
                data=json.dumps(
                    {"query": "{ serverConfig { version initialized } }"}
                ).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            with urlopen(gql_req, timeout=5) as resp:
                payload = json.loads(resp.read().decode())
                assert resp.status == 200, payload
                assert "data" in payload and "serverConfig" in payload["data"], payload
                print("GraphQL serverConfig:", payload["data"]["serverConfig"])

    finally:
        if server_proc is not None and server_proc.poll() is None:
            server_proc.terminate()
            try:
                server_proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                server_proc.kill()
        for proc in (redis_proc, pg_proc):
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    proc.kill()
