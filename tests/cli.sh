#!/bin/bash
# Run as an ordinary user. The temporary home has no live settings or services.
set -euo pipefail
cd "$(dirname "$0")/.."
source lib/cli.sh
export HOME
HOME=$(mktemp -d)
trap 'rm -rf "$HOME"' EXIT
conf=$HOME/.config/theos
tools=$HOME/.local/bin
mkdir -p "$conf" "$tools"

[[ $(ask_number Port 42617 1024 65535 9120 <<< $'9120\n0\n 42001 ') == 42001 ]]
[[ $(ask_origin URL "" <<< $'http://example.com\n https://example.com/ ') == https://example.com ]]
[[ -z $(ask_origin URL https://example.com <<< '-') ]]
[[ $(ask URI "" secret-trim <<< '  abc  ') == abc ]]
[[ $(ask Passphrase "" secret <<< '  abc  ') == '  abc  ' ]]
confirm "Keep enabled?" true <<< ""
if confirm "Restore?" <<< ""; then exit 1; fi

# Simulate a reachable user manager with one failed service.
cat > "$tools/systemctl" <<'STUB'
#!/bin/bash
case $* in
    "--user show-environment") exit 0 ;;
    *"show "*theos-obsidian.service) printf 'LoadState=loaded\nActiveState=failed\n' ;;
    *"show "*hermes-gateway.service) printf 'LoadState=loaded\nActiveState=active\nMainPID=4321\n' ;;
    *) exit 1 ;;
esac
STUB
printf '#!/bin/bash\necho "$@"\n' > "$tools/journalctl"
chmod +x "$tools/systemctl" "$tools/journalctl"
ln -s /usr/bin/false "$tools/gum"
echo '{}' > "$conf/livesync.yaml"
report=$(bin/theos setup <<< $'n\nn\nn')
[[ $report == *"[1/3] Hermes"*"[2/3] Obsidian"*"[3/3] R2"* ]]
[[ $report == *Skipped*active*"PID 4321"*Skipped*failed*"theos logs obsidian"*Skipped* ]]
[[ $(bin/theos logs r2 --follow) == *"-u theos-backup.timer -u theos-backup.service --follow" ]]
[[ $(bin/theos logs --follow) == *"-u theos-obsidian.service --follow" ]]
echo "Input retries, saved defaults, setup order, service status and log filters passed."
