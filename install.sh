#!/bin/bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
die() { echo "$*" >&2; exit 1; }
usage() {
    echo "Usage: sudo ./install.sh [--user USER] [--prepare-only]"
    echo "Choose an account in the terminal menu or pass --user USER to select it directly."
}

read_account() {
    local account entry
    if ! entry=$(getent passwd -- "$target_user"); then
        printf "User '%s' does not exist.\n" "$target_user" >&2
        return 1
    fi
    IFS=: read -r account _ target_uid _ _ target_home target_shell <<< "$entry"
    if [[ $account != "$target_user" || ! $target_uid =~ ^[1-9][0-9]*$ ]]; then
        echo "Choose an existing non-root username." >&2
        return 1
    fi
    if [[ $target_home != /* || $target_home == / || ! -d $target_home ]]; then
        printf "User '%s' needs a home directory.\n" "$target_user" >&2
        return 1
    fi
}

check_existing_account() {
    read_account || return 1
    if ! runuser -u "$target_user" -- test -w "$target_home"; then
        printf "User '%s' needs write access to %s.\n" "$target_user" "$target_home" >&2
        return 1
    fi
}

managed_account_matches() {
    [[ -f /etc/theos/uid && $(< /etc/theos/uid) == "$1" &&
       $2 == /home/theos && $(id -Gn theos) == theos ]]
}

account_summary() {
    local directory=$1
    local -a configured=()
    [[ ! -s $directory/.hermes/config.yaml ]] || configured+=(Hermes)
    [[ ! -s $directory/.config/theos/livesync.yaml ]] || configured+=(LiveSync)
    [[ ! -s $directory/.config/theos/r2.json ]] || configured+=(R2)
    if (( ${#configured[@]} )); then
        printf '    Saved configuration   %s\n' "${configured[*]}" >&2
    fi
}

select_account() {
    local account account_uid account_home account_shell choice index managed_label=""
    local preferred=${SUDO_USER:-} preferred_home="" managed_index=-1
    local -a users=() homes=()

    if ! id theos >/dev/null 2>&1; then
        managed_label="Create a dedicated theos account"
    elif managed_account_matches "$(id -u theos)" "$(getent passwd theos | cut -d: -f6)"; then
        managed_label="Use the managed theos account"
    fi

    while IFS=: read -r account _ account_uid _ _ account_home account_shell; do
        [[ $account_uid =~ ^[1-9][0-9]*$ && $account_uid != 65534 && -d $account_home ]] || continue
        case $account_shell in ""|*/false|*/nologin) continue ;; esac
        if [[ $account == theos && $managed_label == "Use the managed theos account" ]]; then continue; fi
        if [[ $account == "$preferred" ]]; then
            preferred_home=$account_home
        elif (( account_uid >= 1000 )); then
            users+=("$account")
            homes+=("$account_home")
        fi
    done < <(getent passwd)
    if [[ -n $preferred_home ]]; then
        users=("$preferred" "${users[@]}")
        homes=("$preferred_home" "${homes[@]}")
    fi

    printf '\nChoose who runs Theos\nServices and data will belong to the selected account.\n\n' >&2
    for index in "${!users[@]}"; do
        printf '  %d) Use %s (%s)' "$((index + 1))" "${users[index]}" "${homes[index]}" >&2
        if [[ ${users[index]} == "$preferred" ]]; then printf ' [your account]' >&2; fi
        printf '\n' >&2
        account_summary "${homes[index]}"
    done
    index=${#users[@]}
    if [[ -n $managed_label ]]; then
        managed_index=$((++index))
        printf '  %d) %s (/home/theos)\n' "$managed_index" "$managed_label" >&2
        account_summary /home/theos
    fi
    local manual_index=$((index + 1))
    printf '  %d) Enter another existing username\n  0) Cancel\n' "$manual_index" >&2

    while read -r -p "Account number > " choice; do
        if [[ $choice == 0 ]]; then die "Account selection cancelled."; fi
        if [[ ! $choice =~ ^[1-9][0-9]{0,5}$ ]] || (( choice > manual_index )); then
            echo "Enter a number from the list." >&2
            continue
        fi
        if (( choice == managed_index )); then
            target_user=theos
            target_home=/home/theos
            existing_user=false
            return 0
        fi
        if (( choice == manual_index )); then
            read -r -p "Existing username > " target_user || break
        else
            target_user=${users[choice - 1]}
        fi
        if check_existing_account; then
            existing_user=true
            return 0
        fi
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

if $existing_user; then
    check_existing_account
elif id theos >/dev/null 2>&1; then
    read_account
    managed_account_matches "$target_uid" "$target_home" ||
        die "The existing theos account is unmanaged. Use --user theos to select it explicitly."
fi

printf '\nInstalling Theos for %s using %s.\n\n' "$target_user" "${target_home:-/home/theos}"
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
