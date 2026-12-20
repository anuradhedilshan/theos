#!/usr/bin/python3
"""Exercise snapshot upload, check, retention and rollback on Ubuntu."""
import datetime as dt
import io
import json
import sqlite3
import sys
import subprocess
import tarfile
import tempfile
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
import backup
import config

with tempfile.TemporaryDirectory() as temp:
    scratch = Path(temp)
    state = scratch / "hermes"
    conf = scratch / "config"
    vault = scratch / "vault"
    r2 = conf / "r2.json"
    live = conf / "livesync.yaml"
    store = scratch / "bucket"
    remote = store / "theos/v1"
    for directory in (state, conf, vault, remote):
        directory.mkdir(parents=True, exist_ok=True)

    real_check_output = subprocess.check_output

    def local_rclone(args, **kwargs):
        remote_prefix = "theos:backup-bucket/"
        return real_check_output(
            [str(store / arg.removeprefix(remote_prefix)) if arg.startswith(remote_prefix) else arg
             for arg in args], **kwargs)

    remote_settings = dict(bucket="backup-bucket", access="example", secret="example",
                           endpoint="https://example.r2.cloudflarestorage.com", minutes=5, days=7)
    config.write(r2, json.dumps(remote_settings))
    config.save_yaml(live, {"s3": {"bucket": "vault-bucket"}, "mcp": {
        "enabled": True, "addr": "127.0.0.1:42617", "auth_token": "local-only-token"}})
    config.save_yaml(state / "config.yaml", {"model": {"default": "example"},
                                               "api_key": "local-only-key"})
    (state / ".env").write_text("EXAMPLE=secret\n")
    (state / "sessions").mkdir()
    (state / "sessions" / "a.json").write_text("original session")
    (state / "sessions" / ".env").write_text("EXAMPLE=secret\n")
    db = sqlite3.connect(state / "state.db")
    assert db.execute("PRAGMA journal_mode=WAL").fetchone() == ("wal",)
    db.execute("CREATE TABLE history (item TEXT)")
    db.execute("INSERT INTO history VALUES ('wal entry')")
    db.commit()

    with patch.multiple(backup, BASE=conf, HERMES=state, LIVE=live, R2=r2), \
            patch.object(backup.subprocess, "check_output", local_rclone), \
            patch.multiple(config, LIVE=live, HERMES=state):
        old = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=8)).strftime(backup.STAMP)
        (remote / (old + "-" + "0" * 64 + ".tar.gz")).write_text("old snapshot")
        (remote / "untouched.txt").write_text("unmanaged object")
        backup.run("save")
        names = backup.list_names(remote_settings)
        assert len(names) == 1
        name = names[0]
        assert (remote / "untouched.txt").is_file()
        with tarfile.open(remote / name) as tar:
            assert set(tar.getnames()) == {"config.yaml", "schedule.json", "sessions/a.json", "state.db"}
            assert b"local-only-key" not in tar.extractfile("config.yaml").read()
        backup.run("verify")
        db.close()
        (state / "sessions" / "a.json").write_text("changed session")
        config.save_yaml(state / "config.yaml", {"api_key": "replacement-local-only-key"})
        archive = (remote / name).read_bytes()
        (remote / name).write_bytes(archive + b"corruption")
        try:
            backup.run("restore")
        except ValueError as error:
            assert "checksum" in str(error)
        else:
            raise AssertionError("Corrupted restore was accepted")
        assert (state / "sessions" / "a.json").read_text() == "changed session"
        (remote / name).write_bytes(archive)
        backup.run("restore")
        assert (state / "sessions" / "a.json").read_text() == "original session"
        assert (state / "sessions" / ".env").exists()
        with sqlite3.connect(state / "state.db") as restored:
            assert restored.execute("SELECT item FROM history").fetchone() == ("wal entry",)
        restored_config = config.load(state / "config.yaml")
        assert restored_config["api_key"] == "replacement-local-only-key"
        assert restored_config["mcp_servers"]["obsidian_syncer"]["url"] == "http://127.0.0.1:42617/mcp"
        assert any((item / "sessions" / "a.json").read_text() == "changed session"
                   for item in state.glob(".theos-before-restore-*") if (item / "sessions/a.json").exists())

        bad_archive = scratch / "unsafe.tar.gz"
        with tarfile.open(bad_archive, "w:gz") as tar:
            member = tarfile.TarInfo("../escaped")
            member.size = 3
            tar.addfile(member, io.BytesIO(b"bad"))
        try:
            backup.verify(bad_archive, scratch / "unsafe", backup.digest(bad_archive))
        except ValueError as error:
            assert "unexpected member" in str(error)
        else:
            raise AssertionError("Path traversal was accepted")

print("Snapshot round trip, retention, checksum and path checks passed.")
