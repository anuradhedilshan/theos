import http.client
import json
import os
import secrets
import sys
import tempfile
from pathlib import Path

import yaml

BASE = Path.home() / ".config/theos"
HERMES = Path.home() / ".hermes"
LIVE = BASE / "livesync.yaml"
R2 = BASE / "r2.json"
TIMER = Path.home() / ".config/systemd/user/theos-backup.timer.d/interval.conf"


def load(path):
    if not path.exists():
        return {}
    data = yaml.safe_load(path.read_text()) or {}
    if not isinstance(data, dict):
        raise ValueError(f"Expected a mapping in {path}")
    return data


def write(path, content):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w", delete=False) as temp:
        temp.write(content)
    os.replace(temp.name, path)


def save_yaml(path, data):
    write(path, yaml.safe_dump(data, sort_keys=False, allow_unicode=True))


def check_buckets(live, r2):
    if live and r2 and live["s3"]["bucket"] == r2["bucket"]:
        raise ValueError("Choose a dedicated backup bucket separate from LiveSync.")


def integrate(webapp=None):
    path = HERMES / "config.yaml"
    config = load(path)
    if webapp is not None:
        settings = config.setdefault("webapp", {})
        settings.update(enabled=True, host="127.0.0.1", port=9120, public_url=webapp)
        if webapp.startswith("https://"):
            settings.setdefault("trusted_proxies", ["127.0.0.1", "::1"])
    if LIVE.exists():
        mcp = load(LIVE)["mcp"]
        servers = config.setdefault("mcp_servers", {})
        if mcp["enabled"]:
            servers["obsidian_syncer"] = {
                "url": "http://" + mcp["addr"] + "/mcp",
                "headers": {"Authorization": "Bearer " + mcp["auth_token"]},
            }
        else:
            servers.pop("obsidian_syncer", None)
    if config != load(path):
        save_yaml(path, config)


def configure_live(source, vault, mcp, port, origin):
    source = Path(source)
    config = load(source)
    previous = load(LIVE)
    directory = Path(vault).expanduser().resolve()
    if Path.home().resolve() not in directory.parents or directory.relative_to(Path.home().resolve()).parts[0].startswith("."):
        raise ValueError("Choose a non-hidden vault directory inside the user's home.")
    check_buckets(config, load(R2))
    if previous and (previous["s3"] != config["s3"] or previous["vault_dir"] != str(directory)):
        db = BASE / ("metadata-" + secrets.token_hex(8) + ".db")
    else:
        db = previous.get("db_path", BASE / "metadata.db")
    token = sys.stdin.readline().strip()
    config.update(vault_dir=str(directory), db_path=str(db), mcp={
        "enabled": mcp == "yes", "addr": f"127.0.0.1:{port}",
        "auth_token": token, "allow_config_write": False,
        "oauth_enabled": mcp == "yes", "oauth_issuer": origin,
    })
    directory.mkdir(exist_ok=True, parents=True)
    save_yaml(source, config)


def set_timer(minutes):
    write(TIMER, f"[Timer]\nOnActiveSec=\nOnUnitInactiveSec=\n"
                 f"OnActiveSec={minutes}min\nOnUnitInactiveSec={minutes}min\n")


def syncer_request(mcp, *, sync=False):
    host, port = mcp["addr"].rsplit(":", 1)
    if host != "127.0.0.1" or not port.isdecimal() or not 1024 <= int(port) <= 65535:
        raise ValueError("Set a loopback address with theos config obsidian.")
    conn = http.client.HTTPConnection(host, int(port), timeout=180 if sync else 2)
    try:
        if sync:
            conn.request("POST", "/obsidian/api/sync", headers={
                "Authorization": "Bearer " + mcp["auth_token"]})
        else:
            conn.request("GET", "/healthz")
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError(f"LiveSync returned HTTP {response.status}. Check the syncer logs.")
        result = json.load(response)
        if not isinstance(result, dict):
            raise ValueError("Unexpected LiveSync response. Check the configured port.")
        return result
    except (OSError, http.client.HTTPException) as exc:
        raise ValueError(f"Cannot reach LiveSync on port {port}. Check the syncer logs.") from exc
    finally:
        conn.close()


def vault_status(offline=False):
    live = load(LIVE)
    if not live:
        print("Choose Obsidian LiveSync in the menu to configure the vault.")
        return
    print(f'Vault        {live["vault_dir"]}')
    mcp = live["mcp"]
    if not mcp["enabled"]:
        print("MCP and Vault Board are disabled.")
        return
    print(f'Vault Board  http://{mcp["addr"]}/obsidian/')
    print(f'MCP          http://{mcp["addr"]}/mcp')
    if mcp.get("oauth_issuer"):
        print(f'Public URL   {mcp["oauth_issuer"]}/obsidian/')
    if offline:
        print("Start LiveSync to see file counts and sync times.")
        return
    response = syncer_request(mcp)
    if not response.get("configured"):
        raise ValueError("LiveSync is running without a configured vault.")
    state = response["status"]
    print(f'Files        {state["active_files"]} active, {state["dirty_files"]} pending, '
          f'{state["conflict_files"]} conflicts')
    print(f'Last pull    {state.get("last_pull_at") or "No pull recorded"}')
    print(f'Last push    {state.get("last_push_at") or "No push recorded"}')


def main(command, *args):
    if command == "get":
        source, *keys = args
        value = load(HERMES / "config.yaml" if source == "hermes" else BASE / source)
        for key in keys:
            value = value.get(key, {}) if isinstance(value, dict) else {}
        if value != {} and value is not None:
            print(value)
    elif command == "integrate":
        integrate(*args)
    elif command == "live":
        configure_live(*args)
    elif command == "r2":
        path, endpoint, bucket, minutes, days = args
        access, secret = sys.stdin.read().splitlines()
        data = dict(endpoint=endpoint, bucket=bucket, minutes=int(minutes), days=int(days),
                    access=access, secret=secret)
        check_buckets(load(LIVE), data)
        write(Path(path), json.dumps(data, indent=2))
    elif command == "timer":
        set_timer(int(load(R2)["minutes"]))
    elif command == "sync":
        result = syncer_request(load(LIVE)["mcp"], sync=True)
        if not result.get("ok"):
            raise ValueError("Sync failed. Check the syncer logs.")
        print(f'Sync complete. Pulled {result["pulled"]}, pushed {result["pushed"]}.')
    elif command == "vault-status":
        vault_status(offline=args == ("offline",))
    else:
        raise ValueError("Unknown configuration command.")


if __name__ == "__main__":
    try:
        main(*sys.argv[1:])
    except (ValueError, TypeError, OSError, KeyError, yaml.YAMLError) as error:
        sys.exit("Invalid YAML configuration." if isinstance(error, yaml.YAMLError) else str(error))
