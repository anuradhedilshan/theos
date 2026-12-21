#!/usr/bin/python3
"""Exercise the released syncer's loopback listener with a simulated S3 bucket."""
import json
import os
import socket
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

CLI = Path(__file__).resolve().parents[1] / "bin/theos"


class S3(BaseHTTPRequestHandler):
    def do_HEAD(self):
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        if "list-type=2" not in self.path:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/xml")
        self.end_headers()
        self.wfile.write(b'<?xml version="1.0"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><IsTruncated>false</IsTruncated><KeyCount>0</KeyCount></ListBucketResult>')

    def log_message(self, *_):
        pass

with tempfile.TemporaryDirectory() as temp, ThreadingHTTPServer(("127.0.0.1", 0), S3) as s3:
    thread = threading.Thread(target=s3.serve_forever, daemon=True)
    thread.start()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        addr = "127.0.0.1:" + str(sock.getsockname()[1])
    root = Path(temp)
    env = dict(os.environ, HOME=temp)
    conf = root / ".config/theos/livesync.yaml"
    conf.parent.mkdir(parents=True)
    conf.write_text(json.dumps({
        "vault_dir": str(root / "vault"), "db_path": str(root / "meta.db"),
        "s3": {"bucket": "local-vault", "endpoint": f"http://127.0.0.1:{s3.server_port}",
               "region": "auto", "force_path_style": True, "access_key": "test-access",
               "secret_key": "test-secret"},
        "crypto": {"encrypt": False},
        "mcp": {"enabled": True, "addr": addr, "auth_token": "unit-test-vault-token",
                "proxy_upstream": "http://127.0.0.1:1"},
    }))
    binary = Path.home() / ".local/bin/obsidian-headless-syncer"
    local_bin = root / ".local/bin"
    local_bin.mkdir(parents=True)
    (local_bin / binary.name).symlink_to(binary)
    # Keep the test independent of services running under the actual login account.
    (local_bin / "systemctl").symlink_to("/usr/bin/false")
    def cli(*args):
        return subprocess.check_output([CLI, *args], env=env, timeout=10, text=True)

    subprocess.run([binary, "config", "validate", "--config", conf], check=True, timeout=20)
    assert "Start LiveSync" in cli("status", "obsidian")
    with (root / "sync.log").open("w+") as log:
        launch = [CLI, "run", "obsidian"]
        daemon = subprocess.Popen(launch, env=env, stdout=log, stderr=log)
        def call(path, method="GET", token=None):
            headers = {"Authorization": f"Bearer {token}"} if token else {}
            request = urllib.request.Request(f"http://{addr}{path}", method=method, headers=headers)
            try:
                with urllib.request.urlopen(request, timeout=3) as response:
                    return response.status, response.read()
            except urllib.error.HTTPError as error:
                return error.code, error.read()
        try:
            for attempt in range(60):
                try:
                    if call("/healthz")[0] == 200:
                        break
                except urllib.error.URLError:
                    time.sleep(0.1)
            else:
                log.seek(0)
                raise RuntimeError(log.read())
            assert call("/obsidian/")[0] == 200
            assert call("/no-proxy")[0] == 404
            assert call("/obsidian/api/sync", "POST")[0] == 401
            duplicate = subprocess.run(launch, env=env, capture_output=True, timeout=5)
            assert duplicate.returncode != 0 and b"already running" in duplicate.stderr
            report = cli("status", "obsidian")
            assert "Foreground sync" in report and "pending" in report and "conflicts" in report
            assert "unit-test-vault-token" not in report
            assert "Sync complete" in cli("sync")
            status, data = call("/obsidian/api/sync", "POST", "unit-test-vault-token")
            assert status == 200 and json.loads(data)["ok"], (status, data)
        finally:
            daemon.terminate()
            daemon.wait(timeout=10)
        assert "Start LiveSync" in cli("status", "obsidian")
        s3.shutdown()
print("LiveSync release, loopback HTTP, proxy override, authenticated sync passed.")
