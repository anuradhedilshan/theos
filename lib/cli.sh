die() { echo "Theos: $*" >&2; exit 1; }
ctl() { systemctl --user "$@"; }
user_manager_available() { ctl show-environment >/dev/null 2>&1; }
require_user_manager() {
    if user_manager_available; then return 0; fi
    printf 'Theos could not reach the systemd user manager for %s at %s.\n' "$(id -un)" "$XDG_RUNTIME_DIR" >&2
    if [[ $(ps -p 1 -o comm=) == systemd ]]; then
        printf 'As an administrator, run sudo loginctl enable-linger %q and sudo systemctl start user@%s.service.\n' "$(id -un)" "$UID" >&2
    else
        echo "Run theos setup to configure LiveSync and R2 for manual use." >&2
    fi
    return 1
}
hermes_gateway_installed() { ctl cat hermes-gateway.service >/dev/null 2>&1; }
hermes_gateway_running() {
    local status
    if ctl is-active --quiet hermes-gateway.service 2>/dev/null ||
            systemctl --system is-active --quiet hermes-gateway.service 2>/dev/null; then
        return 0
    fi
    command -v hermes >/dev/null || return 1
    status=$(NO_COLOR=1 hermes gateway status 2>/dev/null) || return 1
    # Hermes reports foreground and detached gateways through its own process check.
    [[ $status == *"Gateway is running"* || $status == *"Gateway process is running for this profile"* ]]
}
cfg() { /usr/bin/python3 "$lib/config.py" "$@"; }
snapshot() { /usr/bin/python3 "$lib/backup.py" "$@"; }
ask() {
    local text=$1 default=${2:-} mode=${3:-text} value
    local -a options=()
    if [[ -t 0 ]] && command -v gum >/dev/null; then
        if [[ $mode == secret* ]]; then options+=(--password); fi
        value=$(gum input --char-limit 0 --prompt "$text > " --value "$default" "${options[@]}") || return
    else
        if [[ $mode == secret* ]]; then options+=(-s); fi
        IFS= read -r "${options[@]}" -p "$text${default:+ [$default]} > " value || return
        if [[ $mode == secret* ]]; then echo >&2; fi
    fi
    if [[ $mode != secret ]]; then
        value=${value#"${value%%[![:space:]]*}"}
        value=${value%"${value##*[![:space:]]}"}
    fi
    printf '%s' "${value:-$default}"
}
confirm() {
    local answer default=${2:-false} hint=y/N
    if [[ -t 0 ]] && command -v gum >/dev/null; then gum confirm --default="$default" "$1"; return; fi
    if [[ $default == true ]]; then hint=Y/n; fi
    read -r -p "$1 [$hint] " answer || return 1
    if [[ -z $answer ]]; then [[ $default == true ]]; return; fi
    [[ $answer == [Yy] || $answer == [Yy][Ee][Ss] ]]
}
ask_origin() {
    local value label=$1
    if [[ $2 ]]; then label+=" (- to clear)"; fi
    while true; do
        value=$(ask "$label" "$2") || return
        if [[ $value == - ]]; then return 0; fi
        if [[ -z $value || $value =~ ^https://[a-zA-Z0-9.-]+(:[0-9]{1,5})?/?$ ]]; then
            printf '%s' "${value%/}"
            return
        fi
        echo "Enter an HTTPS origin such as https://notes.example.com or leave it blank." >&2
    done
}
ask_number() {
    local label=$1 default=$2 min=$3 max=$4 reserved=${5:-} value
    while true; do
        value=$(ask "$label" "$default") || return
        if [[ $value =~ ^[1-9][0-9]{0,4}$ ]] && (( value >= min && value <= max )) && [[ $value != "$reserved" ]]; then
            printf '%s' "$value"
            return
        fi
        echo "Enter a number from $min to $max${reserved:+ excluding $reserved}." >&2
    done
}
release() (
    local repository=$1 name=$2 arch version prefix work checksum archive
    case $(uname -m) in x86_64) arch=amd64;; aarch64) arch=arm64;; *) die "Unsupported CPU architecture";; esac
    version=$(curl -fsSL "https://api.github.com/repos/$repository/releases/latest" | /usr/bin/python3 -c \
        'import json,sys; print(json.load(sys.stdin)["tag_name"].removeprefix("v"))')
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "Unexpected release tag"
    prefix="https://github.com/$repository/releases/download/v$version"
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    cd "$work"
    curl -fsSLO "$prefix/checksums.txt"
    archive="${name}_${version}_linux_${arch}.tar.gz"
    if [[ $name == gum ]]; then
        archive=$(awk -v a="$arch" 'tolower($2) ~ "^gum_.*_linux_" (a=="amd64"?"(amd64|x86_64)":"(arm64|aarch64)") "[.]tar[.]gz$" {print $2}' checksums.txt)
        [[ $archive =~ ^gum_[a-zA-Z0-9_.-]+$ ]] || die "Gum release asset unavailable"
    fi
    checksum=$(awk -v a="$archive" '$2 == a {print $1}' checksums.txt)
    [[ $checksum =~ ^[[:xdigit:]]{64}$ ]] || die "Missing checksum for $archive"
    curl -fsSLO "$prefix/$archive"
    printf '%s  %s\n' "$checksum" "$archive" | sha256sum -c -
    tar -xzf "$archive"
    install -m 755 "$(find . -type f -name "$name" -print -quit)" "$HOME/.local/bin/$name.new"
    mv -f "$HOME/.local/bin/$name.new" "$HOME/.local/bin/$name"
)

configure_hermes() {
    local url saved
    saved=$(cfg get hermes webapp public_url)
    if [[ $saved != https://* ]]; then saved=""; fi
    url=$(ask_origin "Hermes Webapp HTTPS origin (blank for loopback)" "$saved")
    if [[ $url ]] && [[ ${url%/} != "${saved%/}" ]]; then
        echo "Sign into Nous Portal to register the Webapp for public access."
        hermes auth add nous
        hermes webapp register --public-url "${url%/}"
    fi
    cfg integrate "${url%/}"
    hermes webapp --build-only
    if ! hermes_gateway_installed; then hermes gateway install --no-start-now --start-on-login; fi
    ctl enable hermes-gateway.service
    if ctl is-active --quiet hermes-gateway.service; then
        if confirm "Restart the running Hermes gateway to apply changes?"; then
            ctl restart hermes-gateway.service
        fi
    else
        ctl start hermes-gateway.service
    fi
}
install_hermes() {
    if hermes_gateway_running; then
        echo "Hermes is already running. Keeping the existing gateway."
        return 0
    fi
    if ! user_manager_available; then
        echo "Hermes gateway services require systemd. You can use Hermes directly after onboarding."
    fi
    if ! command -v hermes >/dev/null; then
        curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --no-gateway-service
        hash -r
        command -v hermes >/dev/null || die "Hermes installer did not put hermes on PATH."
        [[ -s $HOME/.hermes/config.yaml ]] || hermes setup
    elif confirm "Run the Hermes onboarding wizard again?"; then
        hermes setup
    fi
    if user_manager_available; then configure_hermes; fi
}
configure_obsidian() (
    local stage uri pass vault addr port token mcp=no url=""
    [[ -x $syncer ]] || die "Run theos install obsidian"
    if foreground_running; then die "Stop the foreground syncer with Ctrl+C before reconfiguring."; fi
    if [[ ${1:-} == --no-start ]] && ctl is-active --quiet theos-obsidian.service 2>/dev/null; then
        die "Stop LiveSync with theos stop obsidian before changing settings without a restart."
    fi
    if [[ ${1:-} != --no-start ]]; then require_user_manager; fi
    stage=$(mktemp -d "$conf/.live.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    if [[ -s $live ]] && ! confirm "Import a different setup URI?"; then
        cp "$live" "$stage/config.yaml"
    else
        while true; do
            uri=$(ask "Obsidian LiveSync setup URI" "" secret-trim)
            if [[ $uri != obsidian://setuplivesync\?settings=?* ]]; then
                echo "Copy the complete Setup URI from Self-hosted LiveSync." >&2
                continue
            fi
            pass=$(ask "Setup URI passphrase (optional)" "" secret)
            if LIVESYNC_URI_PASSPHRASE="$pass" "$syncer" setup --config "$stage/config.yaml" "$uri" </dev/null; then
                unset uri pass
                break
            fi
            unset uri pass
            echo "Check the export passphrase and whether the Setup URI has expired." >&2
            confirm "Try another Setup URI?" || return 1
        done
    fi
    vault=$(cfg get livesync.yaml vault_dir)
    vault=$(ask "Vault directory" "${vault:-$HOME/vault}")
    addr=$(cfg get livesync.yaml mcp addr)
    port=${addr##*:}
    port=${port:-42617}
    token=$(cfg get livesync.yaml mcp auth_token)
    local enable_mcp=false
    if [[ $(cfg get livesync.yaml mcp enabled) == True ]]; then enable_mcp=true; fi
    if confirm "Enable Vault Board, MCP and OAuth?" "$enable_mcp"; then
        mcp=yes
        port=$(ask_number "Loopback port" "$port" 1024 65535 9120)
        url=$(ask_origin "Obsidian HTTPS origin (optional)" "$(cfg get livesync.yaml mcp oauth_issuer)")
        if [[ -z $token ]] || confirm "Change the MCP token?"; then
            while true; do
                token=$(ask "MCP token (blank generates one)" "" secret-trim)
                if [[ ! $token ]]; then
                    token=$(/usr/bin/python3 -c 'import secrets;print(secrets.token_urlsafe(32))')
                    break
                fi
                [[ $token =~ ^[[:graph:]]{16,}$ ]] && break
                echo "Use at least 16 characters without spaces." >&2
            done
        fi
    fi
    printf '%s\n' "$token" | cfg live "$stage/config.yaml" "$vault" "$mcp" "$port" "${url%/}"
    "$syncer" config validate --config "$stage/config.yaml" --db "$stage/validate.db"
    mv "$stage/config.yaml" "$live"
    if [[ $mcp == yes ]]; then
        printf 'Vault Board  http://127.0.0.1:%s/obsidian/\nToken        %s (mcp.auth_token)\n' "$port" "$live"
    fi
    if [[ ${1:-} == --no-start ]]; then
        echo "LiveSync configuration saved to $live."
        echo "Start continuous sync with: theos run obsidian"
        return 0
    fi
    ctl enable theos-obsidian.service
    ctl restart theos-obsidian.service
    if [[ -s $HOME/.hermes/config.yaml ]]; then
        cfg integrate
        echo "Updated Hermes MCP settings. Restart Hermes when you want to reload them."
    fi
)
foreground_running() {
    [[ -e $conf/foreground.lock ]] && ! flock -n "$conf/foreground.lock" true
}
obsidian_running() {
    foreground_running || ctl is-active --quiet theos-obsidian.service 2>/dev/null
}
run_obsidian() {
    [[ -x $syncer && -s $live ]] || die "Run theos install obsidian --no-start first."
    exec 9>"$conf/sync.lock"
    flock -n 9 || die "A sync is already in progress."
    if ctl is-active --quiet theos-obsidian.service 2>/dev/null; then
        die "LiveSync is already running as a service. Use theos sync to trigger a cycle."
    fi
    exec 8>"$conf/foreground.lock"
    flock -n 8 || die "A foreground syncer is already running."
    exec 9>&-
    echo "Starting LiveSync. Press Ctrl+C to stop."
    exec "$syncer" daemon --config "$live" --mcp-proxy-upstream=
}
sync_vault() (
    flock -n 9 || die "A sync is already in progress."
    [[ -s $live ]] || die "Configure Obsidian first."
    if obsidian_running; then
        if [[ $(cfg get livesync.yaml mcp enabled) == True ]]; then
            cfg sync
            return
        fi
        if foreground_running; then die "Continuous sync is active. Stop it first or enable MCP to trigger a cycle."; fi
        ctl stop theos-obsidian.service
        trap 'ctl start theos-obsidian.service' EXIT
    fi
    "$syncer" sync --config "$live"
) 9>"$conf/sync.lock"

configure_r2() (
    local endpoint bucket minutes days access secret stage names
    if [[ ${1:-} != --no-start ]]; then require_user_manager; fi
    while true; do
        endpoint=$(ask "R2 account endpoint" "$(cfg get r2.json endpoint)")
        endpoint=${endpoint%/}
        [[ $endpoint =~ ^https://[a-zA-Z0-9.-]+\.r2\.cloudflarestorage\.com$ ]] && break
        echo "Use the HTTPS endpoint ending in .r2.cloudflarestorage.com." >&2
    done
    while true; do
        bucket=$(ask "Backup bucket" "$(cfg get r2.json bucket)")
        [[ $bucket =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] && break
        echo "Enter a 3–63 character bucket name using lowercase letters, digits and hyphens." >&2
    done
    while true; do
        access=$(ask "Access key ID (blank keeps existing)" "" secret-trim)
        secret=$(ask "Secret access key (blank keeps existing)" "" secret)
        if [[ ! $access && ! $secret ]]; then
            access=$(cfg get r2.json access)
            secret=$(cfg get r2.json secret)
        fi
        [[ $access && $secret ]] && break
        echo "Provide both R2 keys, or leave both blank to reuse saved keys." >&2
    done
    minutes=$(cfg get r2.json minutes)
    days=$(cfg get r2.json days)
    minutes=$(ask_number "Backup interval in minutes" "${minutes:-5}" 1 99999)
    days=$(ask_number "Delete snapshots older than this many days" "${days:-7}" 1 9999)
    stage=$(mktemp "$conf/.r2.XXXXXX")
    trap 'rm -f "$stage"' EXIT
    printf '%s\n%s\n' "$access" "$secret" | cfg r2 "$stage" "$endpoint" "$bucket" "$minutes" "$days"
    names=$(snapshot list "" "$stage")
    mv "$stage" "$conf/r2.json"
    if [[ ${1:-} == --no-start ]]; then
        echo "R2 settings saved. Run theos backup for a manual snapshot."
        return 0
    fi
    cfg timer
    if [[ $names ]] && confirm "Restore an existing snapshot?"; then backup restore; fi
    ctl daemon-reload
    ctl enable theos-backup.timer
    ctl restart theos-backup.timer
)
backup() {
    local action=${1:-save} selection=${2:-} names running=no
    case $action in
        save|verify) snapshot "$action" "$selection" ;;
        list)
            names=$(snapshot list)
            if [[ -n $names ]]; then printf '%s\n' "$names"
            elif [[ -t 1 ]]; then echo "No snapshots yet. Run theos backup to create one."; fi ;;
        restore)
            if [[ ! $selection ]]; then
                names=$(snapshot list)
                [[ $names ]] || die "No snapshots found."
                local -a choices
                mapfile -t choices <<< "$names"
                selection=$(choose "Restore a snapshot (newest first)" "${choices[@]}" Back) || return 0
                [[ $selection != Back ]] || return 0
            fi
            confirm "Restore $selection and replace the selected local Hermes files?" || return 0
            (
                if ctl is-active --quiet hermes-gateway.service 2>/dev/null; then
                    ctl stop hermes-gateway.service
                    running=yes
                elif hermes_gateway_running; then
                    die "Stop the externally managed Hermes gateway before restoring."
                fi
                trap 'if [[ $running == yes ]]; then ctl start hermes-gateway.service; fi' EXIT
                snapshot restore "$selection"
                cfg timer
                if user_manager_available; then
                    ctl daemon-reload
                    ctl try-restart theos-backup.timer
                fi
            )
            ;;
        *) die "Use theos backup [list|verify|restore] [SNAPSHOT]" ;;
    esac
}
service_status_row() {
    local label=$1 unit=$2 config=$3 manager=$4 setup_result=${5:-}
    local state="not configured" details="-" properties key value
    local load="" active="" since="" pid=""

    if [[ $manager == available ]] &&
            properties=$(ctl show --property=LoadState --property=ActiveState \
                --property=MainPID --property=ActiveEnterTimestamp "$unit" 2>/dev/null); then
        while IFS='=' read -r key value; do
            case $key in
                LoadState) load=$value ;;
                ActiveState) active=$value ;;
                MainPID) pid=$value ;;
                ActiveEnterTimestamp) since=$value ;;
            esac
        done <<< "$properties"
    fi
    if [[ $load == loaded && -n $active && ( -s $config || $active != inactive ) ]]; then
        state=$active
        if [[ $state == active && -n $since && $since != n/a ]]; then details="Since $since"; fi
        if [[ $state == active && $pid =~ ^[1-9][0-9]*$ ]]; then
            if [[ $details == "-" ]]; then details="PID $pid"; else details="PID $pid · $details"; fi
        fi
    elif [[ -s $config ]]; then
        case $manager:$load in
            manual:*) state="configured"; details="Manual mode" ;;
            unavailable:*) state="unknown"; details="No user manager" ;;
            available:not-found) state="unit missing" ;;
            available:) state="unknown" ;;
            *) state=$load ;;
        esac
    fi
    if [[ $unit == hermes-gateway.service && $state != active ]] && hermes_gateway_running; then
        state=running
        details="Existing gateway"
    fi
    if [[ $unit == theos-obsidian.service ]] && foreground_running; then
        state=running
        details="Foreground sync"
    fi
    if [[ $unit == theos-backup.timer && -s $config && ! -s $HERMES_HOME/config.yaml ]]; then
        details="Waiting for Hermes config"
    fi
    if [[ $state == failed ]]; then
        case $unit in
            hermes-*) details="theos logs hermes" ;;
            theos-obsidian*) details="theos logs obsidian" ;;
            theos-backup*) details="theos logs r2" ;;
        esac
    fi
    local color="" reset=""
    if [[ -t 1 && -z ${NO_COLOR+x} && ${TERM:-dumb} != dumb ]]; then
        case $state in
            active|running) color=$'\e[32m' ;;
            failed|"unit missing") color=$'\e[31m' ;;
            "not configured") color=$'\e[2m' ;;
            *) color=$'\e[33m' ;;
        esac
        reset=$'\e[0m'
    fi
    printf '%-18s ' "$label"
    if [[ -n $setup_result ]]; then
        printf '%-10s ' "$setup_result"
    fi
    printf '%s%-16s%s %s\n' "$color" "$state" "$reset" "$details"
}
manager_state() {
    if user_manager_available; then echo available
    elif [[ $(ps -p 1 -o comm=) == systemd ]]; then echo unavailable
    else echo manual; fi
}
show_services() {
    local manager details key value backup_result="" backup_end=""
    manager=$(manager_state)
    printf '\nTheos   %s@%s\n\n' "$(id -un)" "$(hostname -s)"
    printf '%-18s ' Component
    if (( $# )); then printf '%-10s ' Setup; fi
    printf '%-16s %s\n' Status Details
    service_status_row "Hermes gateway" hermes-gateway.service "$HOME/.hermes/config.yaml" "$manager" "${1:-}"
    service_status_row "Obsidian syncer" theos-obsidian.service "$live" "$manager" "${2:-}"
    service_status_row "R2 backup timer" theos-backup.timer "$conf/r2.json" "$manager" "${3:-}"

    if [[ ! -s $live && ! -s $conf/r2.json && ! -s $HERMES_HOME/config.yaml ]]; then
        echo "To get started, choose Guided setup or run theos setup."
    fi
    if [[ $manager == manual ]]; then
        echo "Manual mode. Background services and scheduled backups require systemd."
        if [[ -s $live ]] && ! foreground_running; then
            echo "Start LiveSync with: theos run obsidian"
        fi
    elif [[ $manager == unavailable ]]; then
        echo
        require_user_manager || true
    elif [[ -s $conf/r2.json ]]; then
        echo
        if details=$(ctl show --property=Result --property=ExecMainExitTimestamp theos-backup.service 2>/dev/null); then
            while IFS='=' read -r key value; do
                case $key in
                    Result) backup_result=$value ;;
                    ExecMainExitTimestamp) backup_end=$value ;;
                esac
            done <<< "$details"
        fi
        if [[ -n $backup_end && $backup_end != n/a ]]; then
            printf 'Last scheduled backup  %s (%s)\n' "$backup_end" "${backup_result:-unknown}"
        else
            echo "No completed scheduled backup recorded by systemd."
        fi
        if ! ctl --no-pager --full list-timers --all theos-backup.timer; then
            echo "R2 backup schedule unavailable."
        fi
    fi
}
services() {
    local action=$1 unit
    local -a units=() filters=()
    if [[ $action == status && ${2:-all} == all ]]; then
        show_services
        return
    fi
    if [[ $action == status && ${2:-all} == hermes ]] && command -v hermes >/dev/null; then
        hermes gateway status
        return
    fi
    if [[ $action == status && ${2:-all} == obsidian ]]; then
        service_status_row "Obsidian syncer" theos-obsidian.service "$live" "$(manager_state)"
        if obsidian_running; then cfg vault-status; else cfg vault-status offline; fi
        return
    fi
    if [[ $action == status && ${2:-all} == r2 ]]; then
        service_status_row "R2 backup timer" theos-backup.timer "$conf/r2.json" "$(manager_state)"
        if [[ ! -s $conf/r2.json ]]; then echo "Choose R2 backups in the menu to set up the bucket."; return; fi
        printf 'Bucket       %s\nRetention    %s days\n' "$(cfg get r2.json bucket)" "$(cfg get r2.json days)"
        if ! user_manager_available; then echo "Run theos backup for a manual snapshot."; return; fi
        printf 'Interval     %s minutes\n' "$(cfg get r2.json minutes)"
    fi
    if [[ $action != logs ]]; then require_user_manager; fi
    case ${2:-all} in
        hermes) units=(hermes-gateway.service) ;;
        obsidian) units=(theos-obsidian.service) ;;
        r2) units=(theos-backup.timer) ;;
        all)
            if hermes_gateway_installed; then units+=(hermes-gateway.service); fi
            if [[ -s $live ]]; then units+=(theos-obsidian.service); fi
            if [[ -s $conf/r2.json ]]; then units+=(theos-backup.timer); fi ;;
        *) die "Choose hermes, obsidian or r2." ;;
    esac
    if [[ ${#units[@]} == 0 ]]; then echo "Run theos setup first."; return; fi
    if [[ $action == status || $action == logs ]]; then
        if [[ " ${units[*]} " == *" theos-backup.timer "* ]]; then units+=(theos-backup.service); fi
        if [[ $action == status ]]; then ctl --no-pager status "${units[@]}" || [[ $? == 3 ]]; return; fi
        for unit in "${units[@]}"; do filters+=(-u "$unit"); done
        if [[ ${3:-} == --follow ]]; then filters+=(--follow); fi
        journalctl --user --no-pager -n 100 "${filters[@]}"
    else
        if [[ " ${units[*]} " == *" theos-obsidian.service "* ]] && foreground_running; then
            die "Use Ctrl+C in the foreground LiveSync terminal before managing the service."
        fi
        ctl "$action" "${units[@]}"
    fi
}
doctor() {
    local failed=0 managed=true
    if ! user_manager_available; then
        managed=false
        if [[ $(ps -p 1 -o comm=) == systemd ]]; then
            require_user_manager || failed=1
        else
            echo "Manual mode. Skipping systemd checks."
        fi
    fi
    if hermes_gateway_running; then
        echo "Hermes gateway is running."
    elif $managed && hermes_gateway_installed; then
        echo "Hermes gateway is inactive. Run theos start hermes."
        failed=1
    else
        echo "Hermes gateway is unmanaged or absent."
    fi
    if [[ -s $live ]]; then
        if [[ ! -x $syncer ]]; then
            echo "LiveSync is missing. Run theos install obsidian."
            failed=1
        elif obsidian_running; then
            cfg vault-status || failed=1
        elif $managed; then
            echo "LiveSync is inactive. Run theos start obsidian."
            failed=1
        else
            echo "Start manual sync with theos run obsidian."
        fi
        if [[ -x $syncer ]]; then
            local scratch
            scratch=$(mktemp -d "$conf/.doctor.XXXXXX")
            "$syncer" config validate --config "$live" --db "$scratch/check.db" || failed=1
            rm -rf "$scratch"
        fi
    else
        echo "LiveSync setup skipped."
    fi
    if [[ -s $conf/r2.json ]]; then
        if $managed; then
            if ! ctl is-active --quiet theos-backup.timer; then
                echo "R2 timer is inactive. Run theos start r2."
                failed=1
            fi
            if ctl is-failed --quiet theos-backup.service; then echo "Last backup failed. Run theos logs r2."; failed=1; fi
        fi
        if snapshot list >/dev/null; then echo "R2 bucket is accessible."
        else echo "Check the R2 credentials with theos config r2."; failed=1; fi
    else
        echo "R2 setup skipped."
    fi
    if (( failed )); then die "One or more checks failed."; fi
    echo "Checks completed."
}
