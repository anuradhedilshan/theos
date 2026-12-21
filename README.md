# Theos VPS CLI

Theos sets up Hermes Agent, Obsidian LiveSync, and Cloudflare R2 snapshots on an Ubuntu or Debian VPS running systemd. Copy or clone this repository onto the VPS and run the installer from its root with an administrator account.

```sh
sudo ./install.sh
```

The account menu shows each username, home directory and any saved Hermes, LiveSync or R2 configuration it detects. When you run the installer with sudo, it lists your existing account first if eligible. Choose it to reuse your account, choose the dedicated `theos` option, or enter another existing username. You can also pass the username directly.

```sh
sudo ./install.sh --user ubuntu
```

For unattended runs without `--user`, the installer uses the managed `theos` account. It enables the selected account's systemd user manager at boot and opens the setup wizard. The wizard offers each component in order. Answer **No** to skip a step. If a component fails, the wizard continues and displays each setup result and service state at the end.

1. Complete the official Hermes onboarding and connect a model provider. Theos builds the Hermes Webapp and configures the gateway service.
2. Import an Obsidian **Self-hosted LiveSync** Setup URI. Enter its passphrase if the URI requires one. Choose whether to enable the Vault Board and MCP.
3. Enter the endpoint, bucket name, and credentials for a separate Cloudflare R2 backup bucket. Set the interval and retention or use the defaults.

For an Obsidian-only setup, skip Hermes and R2 backups. You can add Hermes later with `theos install hermes`. If you configure R2 first, you can list, verify, or restore existing snapshots. Scheduled backups start once Hermes configuration exists.

If Hermes already runs under the selected account, Theos keeps the running gateway. Use `theos status hermes` to check it. Obsidian setup can update the local Hermes MCP configuration. Restart Hermes when you want to apply that change to the running gateway.

Run `theos` from the selected account to see service status and open the menu. Choose a component to configure it or run an action. Select **Back** to return. Use the arrow keys and Enter with Gum or type a number at the basic terminal prompt. Run `theos setup` to repeat the wizard. To switch from an administrator shell, use `sudo -iu theos` or substitute the username you selected.

The wizard lets you correct invalid ports, HTTPS origins, R2 bucket names and backup intervals in place. Enter `-` to clear a saved HTTPS origin. If importing a LiveSync Setup URI fails, you can retry with a new URI and passphrase.

## Manual mode in Docker

For a Docker test container without systemd as PID 1, run `./install.sh --prepare-only` as root in an interactive terminal. Choose the account from the same menu. This installs the CLI and unit files without opening the wizard or starting services. Running `theos` as that account hides service management and journal logs. Guided setup saves the LiveSync and R2 settings for manual use.

To test only Obsidian setup, run this as the selected non-root account.

```sh
theos install obsidian --no-start
```

Paste a **Self-hosted LiveSync** Setup URI and follow the prompts. The CLI trims whitespace around the URI and keeps spaces in the passphrase. The command verifies the storage connection and saves `~/.config/theos/livesync.yaml`. It leaves services and Hermes configuration alone. Use `theos config obsidian --no-start` to repeat the wizard with the syncer already installed.

When you're ready to sync files, run `theos run obsidian`. This connects to the configured vault and keeps syncing until you press Ctrl+C. In a second terminal under the same account, run `theos status obsidian`. With MCP enabled, it shows active files, pending changes, conflicts and the last pull and push. Use `theos sync` to request a cycle. With MCP disabled, stop the foreground process before running a one-time sync.

For manual Hermes backups, run `theos config r2 --no-start` to check bucket access and save settings. Run `theos backup` when you want a snapshot. The interval takes effect when you configure the timer on a systemd host.

## CLI commands

| Command | Action |
| --- | --- |
| `theos` | Open the interactive menu |
| `theos install hermes` | Install and set up Hermes when needed |
| `theos config hermes` | Reopen the native Hermes wizard |
| `theos install obsidian` | Install LiveSync and import a Setup URI |
| `theos config r2` | Configure the backup bucket and timer |
| `theos start`, `stop`, `restart`, `status`, `logs` | Manage services. Optionally pass `hermes`, `obsidian`, or `r2` |
| `theos logs obsidian --follow` | Watch new journal entries for the syncer |
| `theos run obsidian` | Run continuous sync in the foreground |
| `theos status obsidian` | Show the vault path, enabled endpoints and available sync statistics |
| `theos status r2` | Show the backup bucket, retention and timer status |
| `theos sync` | Run a vault sync |
| `theos backup`, `backup list`, `backup verify`, `backup restore` | Manage Hermes snapshots |
| `theos update`, `doctor` | Update client software or check services |

## Vault and network

LiveSync keeps the default vault at `~/vault` and connects directly to your configured S3-compatible store. Enabling MCP serves the Vault Board at `/obsidian/` and MCP at `/mcp` on `127.0.0.1:42617`. When you set up both components, Theos adds a local MCP entry in Hermes automatically. The syncer has no upstream proxy configured.

Hermes Webapp listens on `127.0.0.1:9120`. For local access from your computer, forward the ports over SSH.

```sh
ssh -L 9120:127.0.0.1:9120 -L 42617:127.0.0.1:42617 your-user@your-vps
```

Run `hermes webapp --no-open` on the VPS from the selected account to get a one-use Hermes sign-in link. Open `http://localhost:42617/obsidian/` for the Vault Board and use the token saved under `mcp.auth_token` in `~/.config/theos/livesync.yaml`.

### Separate HTTPS proxy

For public HTTPS access, point two DNS names to your VPS and enter their HTTPS origins in the wizard. Complete Hermes's Nous Portal registration. The Obsidian origin becomes its OAuth issuer. Configure a proxy on the VPS to forward to the loopback ports. The default Hermes proxy trust list includes loopback when an HTTPS origin is configured.

For example, a Caddy proxy running on the same VPS can use this Caddyfile. Replace the example names with your own.

```caddyfile
hermes.example.com {
    reverse_proxy 127.0.0.1:9120
}

notes.example.com {
    reverse_proxy 127.0.0.1:42617
}
```

Preserve the incoming paths and forward WebSockets for Hermes if you use another proxy. Hermes still reaches Obsidian MCP over loopback.

## Storage and migration

| Data | Location in the selected account |
| --- | --- |
| Hermes config, sessions, and secrets | `~/.hermes/` |
| LiveSync config and metadata database | `~/.config/theos/` |
| Default vault | `~/vault/` |
| R2 backup configuration and credentials | `~/.config/theos/r2.json` |

Moving from Docker or Heroku is a fresh native install. Keep a copy of the old data before switching. Import the existing Setup URI to rebuild the VPS vault from its LiveSync bucket. If you migrate Hermes profiles or keys, use Hermes's own backup and import workflow. Reconfigure the LiveSync MCP entry with `theos config obsidian` after importing Hermes configuration.

## Backups

Use a separate R2 bucket with bucket-scoped read/write access. Automatic snapshots default to every five minutes, with seven days of retention. Snapshot names include a timestamp and a SHA-256 digest. Retention deletes recognized expired snapshots only within `theos/v1/`. Older Heroku backups use a different format and prefix.

Snapshots include Hermes configuration with credential fields filtered, selected user data directories, consistent SQLite copies, and non-secret schedule settings. They exclude the Obsidian vault and configuration, `.env` files, and known credential files. Freeform notes, skills and conversations are backed up as user data and may contain sensitive text. Use a private bucket. Restore verifies the archive, pauses the gateway, preserves the previous local files in a recovery directory, and leaves provider keys in the local Hermes environment. Close other Hermes sessions before restoring.

## Package access

Use `theos apt install ffmpeg` from the managed `theos` account. The VPS administrator controls the exact package names in `/etc/theos/allowed-packages`. The root-owned helper accepts those names from the configured apt repositories. When you choose an existing user with `--user`, package permissions follow that account's existing sudo policy.

## Verify the installation

Run `theos status` from the selected account for the gateway, syncer, and backup timer states. It shows process IDs and start times when available, plus the last backup result recorded by systemd and the next scheduled run. The setup wizard shows the same status alongside each setup result.

Run `theos doctor` to check service and storage connectivity. If you enabled R2 backups, run `theos backup` to take an initial snapshot and `theos backup verify` to check it. Use `theos logs obsidian` or `theos logs r2` to diagnose a service failure.

If the user manager is unavailable on the VPS, an administrator can enable it for the selected account. This example uses `agent`.

```sh
sudo loginctl enable-linger agent
sudo systemctl start "user@$(id -u agent).service"
sudo -iu agent
theos status
```

Run `bash tests/cli.sh` as a non-root user to check input validation, setup order and service output with a simulated user manager. The storage tests use local test data. Run `python3 -B tests/snapshots.py` with Python, PyYAML, and rclone installed. After installing the LiveSync binary with Theos, run `python3 -B tests/livesync.py` as the same user to test foreground sync, duplicate prevention, vault status and an authenticated sync.
