die() { echo "Theos: $*" >&2; exit 1; }
ctl() { systemctl --user "$@"; }
hermes_gateway_installed() { ctl cat hermes-gateway.service >/dev/null 2>&1; }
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
    local answer
    if [[ -t 0 ]] && command -v gum >/dev/null; then gum confirm --default=false "$1"; return; fi
    read -r -p "$1 [y/N] " answer || return 1
    [[ $answer == [Yy] || $answer == [Yy][Ee][Ss] ]]
}
choose() {
    local item
    if [[ -t 0 ]] && command -v gum >/dev/null; then gum choose -- "$@"; return; fi
    select item in "$@"; do if [[ $item ]]; then echo "$item"; return; fi; done
    return 1
}
origin() {
    [[ -z $1 || $1 =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?/?$ ]] || die "Use an HTTPS origin or leave it empty."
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
    url=$(ask "Hermes Webapp HTTPS origin (blank for loopback)" "$saved")
    origin "$url"
    if [[ $url ]] && [[ ${url%/} != "${saved%/}" ]]; then
        echo "Sign into Nous Portal to register the Webapp for public access."
        hermes auth add nous
        hermes webapp register --public-url "${url%/}"
    fi
    cfg integrate "${url%/}"
    hermes webapp --build-only
    if ! hermes_gateway_installed; then hermes gateway install --no-start-now --start-on-login; fi
    ctl enable hermes-gateway.service
    ctl restart hermes-gateway.service
}
install_hermes() {
    if ! command -v hermes >/dev/null; then
        curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash -s -- --no-gateway-service
        hash -r
        command -v hermes >/dev/null || die "Hermes installer did not put hermes on PATH."
        [[ -s $HOME/.hermes/config.yaml ]] || hermes setup
    elif confirm "Run the Hermes onboarding wizard again?"; then
        hermes setup
    fi
    configure_hermes
}
configure_obsidian() (
    local stage uri pass vault addr port token mcp=no url=""
    [[ -x $syncer ]] || die "Run theos install obsidian"
    stage=$(mktemp -d "$conf/.live.XXXXXX")
    trap 'rm -rf "$stage"' EXIT
    if [[ -s $live ]] && ! confirm "Import a different setup URI?"; then
        cp "$live" "$stage/config.yaml"
    else
        uri=$(ask "Obsidian LiveSync setup URI" "" secret-trim)
        [[ $uri == obsidian://* ]] || die "Expected an Obsidian LiveSync setup URI."
        pass=$(ask "Setup URI passphrase (optional)" "" secret)
        LIVESYNC_URI_PASSPHRASE="$pass" "$syncer" setup --config "$stage/config.yaml" "$uri" </dev/null
        unset uri pass
    fi
    vault=$(cfg get livesync.yaml vault_dir)
    vault=$(ask "Vault directory" "${vault:-$HOME/vault}")
    addr=$(cfg get livesync.yaml mcp addr)
    port=${addr##*:}
    port=${port:-42617}
    token=$(cfg get livesync.yaml mcp auth_token)
    if confirm "Enable Vault Board, MCP and OAuth?"; then
        mcp=yes
        port=$(ask "Loopback port" "$port")
        [[ $port =~ ^[1-9][0-9]{3,4}$ ]] && (( port >= 1024 && port < 65536 && port != 9120 )) || die "Invalid or reserved port."
        url=$(ask "Obsidian HTTPS origin (optional)" "$(cfg get livesync.yaml mcp oauth_issuer)")
        origin "$url"
        if [[ -z $token ]] || confirm "Change the MCP token?"; then
            token=$(ask "MCP token (blank generates one)" "" secret-trim)
            if [[ ! $token ]]; then
                token=$(/usr/bin/python3 -c 'import secrets;print(secrets.token_urlsafe(32))')
                echo "Generated a token in $live under mcp.auth_token."
            fi
        fi
        [[ $token =~ ^[[:graph:]]{16,}$ ]] || die "Use at least 16 characters without spaces."
    fi
    printf '%s\n' "$token" | cfg live "$stage/config.yaml" "$vault" "$mcp" "$port" "${url%/}"
    "$syncer" config validate --config "$stage/config.yaml" --db "$stage/validate.db"
    mv "$stage/config.yaml" "$live"
    if [[ ${1:-} == --no-start ]]; then
        echo "LiveSync configuration saved to $live."
        echo "To run the syncer in this shell:"
        printf '  %q daemon --config %q --mcp-proxy-upstream=\n' "$syncer" "$live"
        return 0
    fi
    ctl enable theos-obsidian.service
    ctl restart theos-obsidian.service
    if [[ -s $HOME/.hermes/config.yaml ]]; then cfg integrate; fi
    if hermes_gateway_installed; then ctl try-restart hermes-gateway.service; fi
)
sync_vault() (
    flock -x 9
    [[ -s $live ]] || die "Configure Obsidian first."
    if ctl is-active --quiet theos-obsidian.service; then
        if [[ $(cfg get livesync.yaml mcp enabled) == True ]]; then
            { printf 'Authorization: Bearer '; cfg get livesync.yaml mcp auth_token; } |
                curl --noproxy '*' -fsS -X POST -H @- "http://$(cfg get livesync.yaml mcp addr)/obsidian/api/sync"
            echo
            return
        fi
        ctl stop theos-obsidian.service
        trap 'ctl start theos-obsidian.service' EXIT
    fi
    "$syncer" sync --config "$live"
) 9>"$conf/sync.lock"

configure_r2() (
    local endpoint bucket minutes days access secret stage names
    endpoint=$(ask "R2 account endpoint" "$(cfg get r2.json endpoint)")
    endpoint=${endpoint%/}
    [[ $endpoint =~ ^https://[a-zA-Z0-9.-]+\.r2\.cloudflarestorage\.com$ ]] || die "Invalid R2 endpoint."
    bucket=$(ask "Backup bucket" "$(cfg get r2.json bucket)")
    [[ $bucket =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || die "Invalid bucket name."
    access=$(ask "Access key ID (blank keeps existing)" "" secret)
    secret=$(ask "Secret access key (blank keeps existing)" "" secret)
    if [[ ! $access && ! $secret ]]; then
        access=$(cfg get r2.json access)
        secret=$(cfg get r2.json secret)
    fi
    [[ $access && $secret ]] || die "Both access keys are required."
    minutes=$(cfg get r2.json minutes)
    days=$(cfg get r2.json days)
    minutes=$(ask "Backup interval in minutes" "${minutes:-5}")
    days=$(ask "Retention in days" "${days:-7}")
    [[ $minutes =~ ^[1-9][0-9]{0,4}$ && $days =~ ^[1-9][0-9]{0,3}$ ]] || die "Invalid backup schedule."
    stage=$(mktemp "$conf/.r2.XXXXXX")
    trap 'rm -f "$stage"' EXIT
    printf '%s\n%s\n' "$access" "$secret" | cfg r2 "$stage" "$endpoint" "$bucket" "$minutes" "$days"
    names=$(snapshot list "" "$stage")
    mv "$stage" "$conf/r2.json"
    cfg timer
    if [[ $names ]] && confirm "Restore an existing snapshot?"; then backup restore; fi
    ctl daemon-reload
    ctl enable theos-backup.timer
    ctl restart theos-backup.timer
)
backup() {
    local action=${1:-save} selection=${2:-} names running=no
    case $action in
        save|list|verify) snapshot "$action" "$selection" ;;
        restore)
            if [[ ! $selection ]]; then
                names=$(snapshot list)
                [[ $names ]] || die "No snapshots found."
                local -a choices
                mapfile -t choices <<< "$names"
                selection=$(choose "${choices[@]}")
            fi
            confirm "Restore $selection and replace the selected local Hermes files?" || return 0
            (
                if ctl is-active --quiet hermes-gateway.service; then
                    ctl stop hermes-gateway.service
                    running=yes
                fi
                trap 'if [[ $running == yes ]]; then ctl start hermes-gateway.service; fi' EXIT
                snapshot restore "$selection"
                cfg timer
                ctl daemon-reload
                ctl try-restart theos-backup.timer
            )
            ;;
        *) die "Use theos backup [list|verify|restore] [SNAPSHOT]" ;;
    esac
}
services() {
    local action=$1 unit
    local -a units=() filters=()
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
        journalctl --user --no-pager -n 100 "${filters[@]}"
    else
        ctl "$action" "${units[@]}"
    fi
}
doctor() {
    local failed=0
    if hermes_gateway_installed; then
        command -v hermes || failed=1
        ctl is-active hermes-gateway.service || failed=1
    fi
    if [[ -s $live ]]; then
        ctl is-active theos-obsidian.service || failed=1
        "$syncer" config validate --config "$live" || failed=1
        if [[ $(cfg get livesync.yaml mcp enabled) == True ]]; then
            curl --noproxy '*' -fsS --max-time 5 "http://$(cfg get livesync.yaml mcp addr)/healthz" || failed=1
        fi
    fi
    if [[ -s $conf/r2.json ]]; then
        ctl is-active theos-backup.timer || failed=1
        snapshot list >/dev/null || failed=1
        if ctl is-failed --quiet theos-backup.service; then echo "Last backup failed"; failed=1; fi
    fi
    if (( failed )); then die "Checks failed. Inspect theos logs."; fi
    echo "Checks passed."
}
