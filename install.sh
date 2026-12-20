#!/bin/bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
die() { echo "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || die "Run sudo ./install.sh"
[[ $# == 0 || ( $# == 1 && $1 == --prepare-only ) ]] || die "Usage: install.sh [--prepare-only]"
source /etc/os-release
[[ $ID == ubuntu || $ID == debian ]] || die "Use Ubuntu or Debian."
if [[ $# == 0 && $(ps -p 1 -o comm=) != systemd ]]; then
    die "Boot with systemd or use --prepare-only to install files without starting services."
fi
cd "$(dirname "$(realpath "$0")")"
base=/usr/local/lib/theos
if id theos >/dev/null 2>&1; then
    [[ -f /etc/theos/uid && $(< /etc/theos/uid) == "$(id -u theos)" &&
       $(id -u theos) != 0 && $(getent passwd theos | cut -d: -f6) == /home/theos &&
       $(id -Gn theos) == theos ]] || die "The existing theos account does not match the managed account."
fi
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git sudo python3 python3-yaml python3-venv rclone dbus-user-session \
    systemd util-linux procps iproute2 tar gzip unzip build-essential
install -d -m 755 /etc/theos "$base" /usr/local/bin /etc/systemd/user
if ! id theos >/dev/null 2>&1; then
    useradd --create-home --user-group --shell /bin/bash --home-dir /home/theos theos
    id -u theos > /etc/theos/uid
fi
chmod 700 /home/theos
install -m 755 bin/theos security/apt-install "$base/"
install -m 644 lib/*.py lib/*.sh "$base/"
ln -sfn "$base/theos" /usr/local/bin/theos
if [[ ! -f /etc/theos/allowed-packages ]]; then
    install -m 644 security/allowed-packages /etc/theos/
fi
policy=$(mktemp)
trap 'rm -f "$policy"' EXIT
printf 'theos ALL=(root) NOPASSWD: %s/apt-install\n' "$base" > "$policy"
visudo -cf "$policy"
install -m 440 "$policy" /etc/sudoers.d/theos
install -m 644 systemd/theos-* /etc/systemd/user/
if [[ $# == 1 ]]; then echo "Theos installed. Setup and services are pending."; exit 0; fi
uid=$(id -u theos)
loginctl enable-linger theos
systemctl start "user@$uid.service"
cd /home/theos
runuser -u theos -- env -i HOME=/home/theos USER=theos LOGNAME=theos SHELL=/bin/bash \
    TERM="${TERM:-xterm}" LANG=C.UTF-8 PATH=/usr/local/bin:/usr/bin:/bin \
    XDG_RUNTIME_DIR="/run/user/$uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
    bash -c 'systemctl --user daemon-reload && exec theos setup'
