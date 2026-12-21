# Keep interactive navigation separate from the commands it launches.
choose() {
    local title=$1 item
    shift
    if [[ -t 0 ]] && command -v gum >/dev/null; then
        gum choose --header "$title" --height 10 --cursor.foreground 43 --header.foreground 81 -- "$@"
        return
    fi
    printf '\n%s\n' "$title" >&2
    local PS3="Number > "
    select item in "$@"; do
        if [[ $item ]]; then echo "$item"; return; fi
        echo "Choose a number from the list." >&2
    done
    return 1
}

pick_component() {
    local component
    component=$(choose "$1" "All services" "Hermes gateway" "Obsidian LiveSync" "R2 backups" Back) || return 1
    case $component in
        "All services") echo all ;;
        "Hermes gateway") echo hermes ;;
        "Obsidian LiveSync") echo obsidian ;;
        "R2 backups") echo r2 ;;
        *) return 1 ;;
    esac
}

menu_command() {
    local result=0
    "$cli" "$@" || result=$?
    if (( result != 0 && result != 130 )); then
        printf 'Retry with  theos %s\n' "$*" >&2
    fi
}

menu() {
    local choice action component
    local -a options entries=("Service status" "Guided setup" "Hermes Agent" "Obsidian LiveSync" "R2 backups")
    if [[ $(manager_state) != manual ]]; then entries+=("Manage services" "Logs"); fi
    entries+=("Diagnostics" "Updates" "Exit")
    show_services
    while choice=$(choose "What would you like to do?" "${entries[@]}"); do
        case $choice in
            "Service status") menu_command status ;;
            "Guided setup") menu_command setup ;;
            "Hermes Agent")
                options=("Install or reuse Hermes")
                if command -v hermes >/dev/null; then
                    options+=("Configure Hermes" "Gateway status")
                fi
                action=$(choose "Hermes Agent" "${options[@]}" Back) || continue
                case $action in
                    "Install or reuse Hermes") menu_command install hermes ;;
                    "Configure Hermes") menu_command config hermes ;;
                    "Gateway status") menu_command status hermes ;;
                esac ;;
            "Obsidian LiveSync")
                options=("Configure without starting")
                if user_manager_available; then options=("Configure and start" "${options[@]}"); fi
                if [[ -s $live ]]; then
                    options+=("Vault status" "Sync now")
                    if ! obsidian_running; then options+=("Run in foreground"); fi
                fi
                action=$(choose "Obsidian LiveSync" "${options[@]}" Back) || continue
                case $action in
                    "Configure and start") menu_command install obsidian ;;
                    "Configure without starting") menu_command install obsidian --no-start ;;
                    "Sync now") menu_command sync ;;
                    "Run in foreground") menu_command run obsidian ;;
                    "Vault status") menu_command status obsidian ;;
                esac ;;
            "R2 backups")
                options=("Configure backups")
                if [[ -s $conf/r2.json ]]; then
                    options+=("Backup status" "Back up now" "List snapshots" "Verify latest" "Restore snapshot")
                fi
                action=$(choose "R2 backups" "${options[@]}" Back) || continue
                case $action in
                    "Configure backups")
                        if user_manager_available; then menu_command config r2
                        else menu_command config r2 --no-start; fi ;;
                    "Backup status") menu_command status r2 ;;
                    "Back up now") menu_command backup ;;
                    "List snapshots") menu_command backup list ;;
                    "Verify latest") menu_command backup verify ;;
                    "Restore snapshot") menu_command backup restore ;;
                esac ;;
            "Manage services")
                require_user_manager || continue
                component=$(pick_component "Choose services") || continue
                action=$(choose "Manage $component" Status Start Restart Stop Back) || continue
                [[ $action != Back ]] || continue
                menu_command "${action,,}" "$component"
                if [[ $action != Status ]]; then show_services; fi ;;
            Logs)
                component=$(pick_component "Read logs") || continue
                action=$(choose "Logs for $component" "Recent entries" "Follow live" Back) || continue
                case $action in
                    "Recent entries") menu_command logs "$component" ;;
                    "Follow live") menu_command logs "$component" --follow ;;
                esac ;;
            Diagnostics) menu_command doctor ;;
            Updates)
                action=$(choose "Update components" "All installed components" "Hermes" "Obsidian" "Gum" Back) || continue
                case $action in
                    Back) continue ;;
                    "All installed components") menu_command update ;;
                    *) menu_command update "${action,,}" ;;
                esac ;;
            Exit) break ;;
        esac
    done
}
