#!/bin/bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
die() { echo "$*" >&2; exit 1; }
usage() {
    echo "Usage: sudo ./install.sh [--user USER] [--prepare-only]"
    echo "Choose an account in the terminal menu or pass --user USER to select it directly."
}

select_account() {
    local account account_uid account_home account_shell choice
    local PS3="Choose the account for Theos > "
    local -a options=("Use the managed theos account")

    while IFS=: read -r account _ account_uid _ _ account_home account_shell; do
        [[ $account_uid =~ ^[0-9]+$ && $account_uid -ge 1000 &&
           $account_uid -ne 65534 && -d $account_home ]] || continue
        case $account_shell in ""|*/false|*/nologin) continue ;; esac
        options+=("Use existing account $account")
    done < <(getent passwd)
    options+=("Enter another existing username" "Cancel")

    select choice in "${options[@]}"; do
        case $choice in
            "Use the managed theos account") return 0 ;;
            "Use existing account "*)
                target_user=${choice#Use existing account }
                existing_user=true
                return 0 ;;
            "Enter another existing username")
                read -r -p "Existing username > " target_user || die "Account selection cancelled."
                [[ -n $target_user && $target_user != -* ]] || die "Enter an existing username."
                existing_user=true
                return 0 ;;
            Cancel) die "Account selection cancelled." ;;
            *) echo "Choose a number from the menu." >&2 ;;
        esac
    done
    die "Account selection cancelled."
}

target_user=theos
existing_user=false
prepare_only=false
while (( $# > 0 )); do
    case $1 in
        --user)
            (( $# >= 2 )) && [[ -n $2 && $2 != -* ]] || die "--user needs an existing username."
            target_user=$2
            existing_user=true
            shift ;;
        --prepare-only) prepare_only=true ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; die "Unknown argument: $1" ;;
    esac
    shift
done

[[ $EUID == 0 ]] || die "Run sudo ./install.sh"
source /etc/os-release
[[ $ID == ubuntu || $ID == debian ]] || die "Use Ubuntu or Debian."
if ! $prepare_only && [[ $(ps -p 1 -o comm=) != systemd ]]; then
    die "Boot with systemd or use --prepare-only to install files without starting services."
fi
cd "$(dirname "$(realpath "$0")")"
base=/usr/local/lib/theos

if ! $existing_user && [[ -t 0 && -t 2 ]]; then
    select_account
fi

read_account() {
    local account entry
    entry=$(getent passwd -- "$target_user") || die "User '$target_user' does not exist."
    IFS=: read -r account _ target_uid _ _ target_home target_shell <<< "$entry"
    [[ $account == "$target_user" && $target_uid =~ ^[1-9][0-9]*$ ]] || die "Choose an existing non-root username."
    [[ $target_home == /* && $target_home != / && -d $target_home ]] || die "User '$target_user' needs a home directory."
}

if $existing_user; then
    read_account
    runuser -u "$target_user" -- test -w "$target_home" ||
        die "User '$target_user' needs write access to '$target_home'."
elif id theos >/dev/null 2>&1; then
    read_account
    [[ -f /etc/theos/uid && $(< /etc/theos/uid) == "$target_uid" &&
       $target_home == /home/theos && $(id -Gn theos) == theos ]] ||
        die "The existing theos account is unmanaged. Use --user theos to select it explicitly."
fi

apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates curl git sudo python3 python3-yaml python3-venv rclone dbus-user-session \
    systemd util-linux procps iproute2 tar gzip unzip build-essential
install -d -m 755 /etc/theos "$base" /usr/local/bin /etc/systemd/user
if ! $existing_user && ! id theos >/dev/null 2>&1; then
    useradd --create-home --user-group --shell /bin/bash --home-dir /home/theos theos
    chmod 700 /home/theos
    id -u theos > /etc/theos/uid
    read_account
fi
install -m 755 bin/theos security/apt-install "$base/"
install -m 644 lib/*.py lib/*.sh "$base/"
ln -sfn "$base/theos" /usr/local/bin/theos
if ! $existing_user; then
    if [[ ! -f /etc/theos/allowed-packages ]]; then
        install -m 644 security/allowed-packages /etc/theos/
    fi
    policy=$(mktemp)
    trap 'rm -f "$policy"' EXIT
    printf 'theos ALL=(root) NOPASSWD: %s/apt-install\n' "$base" > "$policy"
    visudo -cf "$policy"
    install -m 440 "$policy" /etc/sudoers.d/theos
fi
install -m 644 systemd/theos-* /etc/systemd/user/
if $prepare_only; then
    echo "Theos installed for $target_user. Setup and services are pending."
    exit 0
fi
loginctl enable-linger "$target_user"
systemctl start "user@$target_uid.service"
runuser -u "$target_user" -- env -i HOME="$target_home" USER="$target_user" LOGNAME="$target_user" \
    SHELL="${target_shell:-/bin/bash}" \
    TERM="${TERM:-xterm}" LANG=C.UTF-8 PATH=/usr/local/bin:/usr/bin:/bin \
    XDG_RUNTIME_DIR="/run/user/$target_uid" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$target_uid/bus" \
    bash -c 'cd -- "$HOME" && systemctl --user daemon-reload && exec theos setup'
