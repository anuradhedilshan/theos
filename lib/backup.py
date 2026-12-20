"""Snapshot selected Hermes data under a dedicated R2 prefix."""
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

import yaml

from config import BASE, HERMES, LIVE, R2, check_buckets, integrate, load, save_yaml, write

STAMP = "%Y%m%dT%H%M%S%fZ"
NAME = re.compile(r"(\d{8}T\d{12}Z)-([a-f0-9]{64})\.tar\.gz")
FILES = {"config.yaml", "SOUL.md", "USER.md", "state.db", "sessions.db"}
TREES = {"memories", "sessions", "skills", "cron"}
PRIVATE = re.compile(r"auth|secret|token|passphrase|password|credentials?|api.?key|"
                     r"access.?key|private.?key|cookies?|headers|^env$|^mcp_servers$", re.I)


def allowed(path):
    return (not path.is_absolute() and ".." not in path.parts and bool(path.parts)
            and (path.as_posix() in FILES or (path.parts[0] in TREES and len(path.parts) > 1
                 and not any(p.startswith(".") or p in {"node_modules", "cache", "__pycache__"}
                             or PRIVATE.search(p) for p in path.parts)
                 and not path.name.endswith((".key", ".pem", ".lock", "-wal", "-shm", "-journal")))))


def filtered(value):
    if isinstance(value, dict):
        return {k: filtered(v) for k, v in value.items() if not PRIVATE.search(str(k))}
    if isinstance(value, list):
        return [filtered(v) for v in value]
    return value


def merge(target, data):
    for key, value in data.items():
        if isinstance(value, dict) and isinstance(target.get(key), dict):
            merge(target[key], value)
        else:
            target[key] = value


def rclone(data, *args):
    check_buckets(load(LIVE), data)
    prefix = "theos:" + data["bucket"] + "/"
    settings = dict(TYPE="s3", PROVIDER="Cloudflare", REGION="auto", ENDPOINT=data["endpoint"],
                    ACCESS_KEY_ID=data["access"], SECRET_ACCESS_KEY=data["secret"],
                    NO_CHECK_BUCKET="true")
    env = os.environ.copy()
    env.update({"RCLONE_CONFIG_THEOS_" + k: v for k, v in settings.items()})
    return subprocess.check_output(["rclone", "--config", "/dev/null",
        *(prefix + a[6:] if a.startswith("theos:") else a for a in args)], env=env, text=True)


def list_names(data):
    prefix = "theos/v1/"
    entries = rclone(data, "lsf", "theos:", "--recursive", "--files-only",
                     "--include", "/theos/v1/*").splitlines()
    return sorted(path[len(prefix):] for path in entries
                  if path.startswith(prefix) and NAME.fullmatch(path[len(prefix):]))


def digest(path):
    sha256 = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            sha256.update(chunk)
    return sha256.hexdigest()


def create(work, data):
    if not (HERMES / "config.yaml").is_file():
        raise ValueError("Hermes configuration is missing.")
    archive = work / "snapshot.tar.gz"
    with tarfile.open(archive, "w:gz") as tar:
        for entry in sorted(TREES | FILES):
            root = HERMES / entry
            if root.is_symlink():
                continue
            for source in (root.rglob("*") if root.is_dir() else [root]):
                rel = source.relative_to(HERMES)
                if not allowed(rel) or source.is_symlink() or not source.is_file():
                    continue
                if entry == "config.yaml":
                    save_yaml(work / rel, filtered(load(source)))
                    source = work / rel
                elif source.suffix in {".db", ".sqlite", ".sqlite3"}:
                    copy = work / rel
                    copy.parent.mkdir(parents=True, exist_ok=True)
                    with sqlite3.connect(source.as_uri() + "?mode=ro", uri=True) as db, sqlite3.connect(copy) as out:
                        db.backup(out)
                        if out.execute("PRAGMA quick_check").fetchone() != ("ok",):
                            raise ValueError(f"Inconsistent database {rel}")
                    source = copy
                tar.add(source, arcname=rel.as_posix(), recursive=False)
        settings = {"minutes": data["minutes"], "days": data["days"]}
        write(work / "schedule.json", json.dumps(settings))
        tar.add(work / "schedule.json", arcname="schedule.json")
    return archive


def verify(archive, staging, sha256):
    if digest(archive) != sha256:
        raise ValueError("Snapshot checksum mismatch.")
    with tarfile.open(archive, "r:gz") as tar:
        for member in tar:
            rel = Path(member.name)
            if not member.isfile() or not (allowed(rel) or member.name == "schedule.json"):
                raise ValueError("Snapshot contains an unexpected member.")
            target = staging / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            with tar.extractfile(member) as source, target.open("xb") as out:
                shutil.copyfileobj(source, out)
            if member.mode & 0o100:
                target.chmod(0o700)
    if not (staging / "config.yaml").is_file():
        raise ValueError("Missing config.yaml in snapshot.")
    load(staging / "config.yaml")
    schedule = json.loads((staging / "schedule.json").read_text())
    if any(type(schedule[k]) is not int or not 1 <= schedule[k] <= 99999 for k in ("minutes", "days")):
        raise ValueError("Invalid backup schedule.")
    return schedule


def restore(staging, data, schedule):
    current = load(HERMES / "config.yaml")
    merge(current, filtered(load(staging / "config.yaml")))
    if "webapp" in current:
        current["webapp"].update(host="127.0.0.1", port=9120)
    save_yaml(staging / "config.yaml", current)
    (staging / "schedule.json").unlink()
    HERMES.mkdir(exist_ok=True)
    previous = Path(tempfile.mkdtemp(prefix=".theos-before-restore-", dir=HERMES))
    replaced = []
    try:
        for source in staging.iterdir():
            dest = HERMES / source.name
            if dest.is_symlink():
                raise ValueError(f"Refusing to replace symlink {dest}")
            if source.is_dir() and dest.is_dir():
                for item in dest.rglob("*"):
                    rel = item.relative_to(HERMES)
                    if (item.is_file() and not item.is_symlink() and not allowed(rel)
                            and not item.name.endswith(("-wal", "-shm", "-journal"))):
                        keep = staging / rel
                        keep.parent.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(item, keep)
            if dest.exists():
                dest.rename(previous / dest.name)
            replaced.append(dest)
            if dest.suffix == ".db":
                for suffix in ("-wal", "-shm", "-journal"):
                    sidecar = dest.with_name(dest.name + suffix)
                    if sidecar.exists():
                        sidecar.rename(previous / sidecar.name)
                        replaced.append(sidecar)
            source.rename(dest)
        integrate()
        write(R2, json.dumps(dict(data, **schedule), indent=2))
    except Exception:
        for path in reversed(replaced):
            if path.exists():
                path.rename(staging / path.name)
            old = previous / path.name
            if old.exists():
                old.rename(path)
        raise
    print(f"Previous local Hermes files saved in {previous}")


def run(action, selection=None, config=None):
    data = load(Path(config) if config else R2)
    if not data:
        raise ValueError("Configure the R2 backup target first.")
    names = list_names(data)
    if action == "list":
        for name in reversed(names):
            print(name)
        return
    work_parent = BASE
    if action == "restore":
        # The staging area and Hermes data must be on the same filesystem.
        HERMES.mkdir(exist_ok=True)
        work_parent = HERMES
    with tempfile.TemporaryDirectory(prefix=".theos-", dir=work_parent) as temp:
        work = Path(temp)
        if action == "save":
            archive = create(work, data)
            now = dt.datetime.now(dt.timezone.utc)
            name = now.strftime(STAMP) + "-" + digest(archive) + ".tar.gz"
            rclone(data, "copyto", str(archive), "theos:theos/v1/" + name)
            print("Uploaded", name)
            cutoff = (now - dt.timedelta(days=data["days"])).strftime(STAMP)
            for old in names:
                if NAME.fullmatch(old)[1] < cutoff:
                    rclone(data, "deletefile", "theos:theos/v1/" + old)
            return
        if not names:
            raise ValueError("No Theos snapshots found.")
        name = selection or names[-1]
        if name not in names:
            raise ValueError("Snapshot was not found.")
        archive = work / "download"
        rclone(data, "copyto", "theos:theos/v1/" + name, str(archive))
        schedule = verify(archive, work / "stage", NAME.fullmatch(name)[2])
        print("Verified", name)
        if action == "restore":
            restore(work / "stage", data, schedule)


if __name__ == "__main__":
    os.umask(0o077)
    try:
        with (BASE / "backup.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            run(*sys.argv[1:])
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError,
            sqlite3.Error, yaml.YAMLError, tarfile.TarError) as error:
        sys.exit("Backup operation failed: " + ("Invalid YAML." if isinstance(error, yaml.YAMLError) else str(error)))
