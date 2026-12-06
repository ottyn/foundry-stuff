#!/usr/bin/env bash

# setupFoundry.sh
# chmod a+x /path/to/setupFoundry.sh

# Automated FoundryVTT Node.js Installation & Maintenance on Linux
# Uses NVM, Node, NPM, and PM2
# Supports multi-instances, auto-port selection, reinstall, delete, repair, and runtime upgrades
#
# Tested using: Ubuntu 24.04 + FoundryVTT + NVM + Node + PM2
#

set -Eeuo pipefail

trap 'echo ""; echo "ERROR on line $LINENO"; echo "FAILED COMMAND: $BASH_COMMAND"; exit 1' ERR

########################################
# CONFIGURATION
########################################

NODE_VERSION="24"
BASE_PORT=30000
REQUIRED_FOUNDRY_PROXY_VERSION="14.371.0"

########################################
# LOGGING
########################################

log() {
    echo
    echo "============================================================"
    echo "$1"
    echo "============================================================"
}

########################################
# REQUIREMENTS CHECK
########################################

require_jq() {
    command -v jq >/dev/null 2>&1 || {
        echo "jq is required but not installed."
        echo "Install with:"
        echo "  sudo apt install jq"
        exit 1
    }
}

########################################
# LOAD NVM
########################################

load_nvm() {

    export NVM_DIR="$HOME/.nvm"

    if [[ -s "$NVM_DIR/nvm.sh" ]]; then
        # shellcheck disable=SC1091
        source "$NVM_DIR/nvm.sh"
    fi

    if [[ -s "$NVM_DIR/bash_completion" ]]; then
        # shellcheck disable=SC1091
        source "$NVM_DIR/bash_completion"
    fi
}

########################################
# SYSTEM & DEPENDENCIES
########################################

update_system() {

    log "Updating package indexes"

    sudo apt update
}

install_dependencies() {

    log "Installing dependencies"

    sudo apt install -y \
        ca-certificates \
        curl \
        wget \
        unzip \
        nano \
        jq
}

########################################
# NVM / NODE / NPM / PM2
########################################

install_nvm() {

    log "Installing / Updating NVM"

    curl -fsSL \
        https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh \
        | bash

    load_nvm

    echo "NVM Version: $(nvm --version)"
}

install_node() {

    log "Installing latest Node ${NODE_VERSION}.x"

    nvm install "${NODE_VERSION}" --latest-npm

    nvm alias default "${NODE_VERSION}"

    nvm use "${NODE_VERSION}"

    npm install -g npm@latest

    hash -r

    echo "Node Version: $(node -v)"
    echo "NPM Version : $(npm -v)"
}

install_pm2() {

    log "Installing latest PM2"

    npm install -g pm2@latest

    hash -r

    echo
    echo "Node Binary:"
    which node

    echo
    echo "PM2 Binary:"
    which pm2

    echo
    echo "Node Version:"
    node -v

    echo
    echo "PM2 Version:"
    pm2 -v
}

rebuild_pm2_service() {

    local service_name="pm2-${USER}.service"

    log "Rebuilding PM2 systemd service"

    pm2 unstartup systemd \
        -u "$USER" \
        --hp "$HOME" \
        >/dev/null 2>&1 || true

    sudo systemctl daemon-reload

    local startup_cmd

    startup_cmd=$(
        pm2 startup systemd \
            -u "$USER" \
            --hp "$HOME" \
            2>&1 |
        grep "sudo env" |
        tail -1 ||
        true
    )

    if [[ -z "$startup_cmd" ]]; then

        echo
        echo "ERROR: Unable to determine PM2 startup command."
        echo

        pm2 startup systemd \
            -u "$USER" \
            --hp "$HOME" || true

        exit 1
    fi

    echo
    echo "Executing PM2 startup command:"
    echo "$startup_cmd"
    echo

    eval "$startup_cmd"

    sudo systemctl daemon-reload

    if systemctl list-unit-files --type=service | grep -q "^${service_name}"; then

        echo
        echo "PM2 service ready:"
        echo "  ${service_name}"

    else

        echo
        echo "ERROR: PM2 service was not created."

        exit 1
    fi
}

ensure_pm2_service() {

    local service_name="pm2-${USER}.service"

    if systemctl list-unit-files --type=service | grep -q "^${service_name}"; then
        echo
        echo "PM2 startup service already exists."
        return
    fi

    rebuild_pm2_service
}

########################################
# PM2 BACKUP & REBUILD SCRIPT
########################################

build_pm2_rebuild_script() {

    if ! command -v pm2 >/dev/null 2>&1; then
        log "PM2 not installed - skipping process export"
        return
    fi

    log "Creating PM2 rebuild script"

    local rebuild_script="$HOME/pm2-rebuild.sh"
    local pm2_json="/tmp/pm2-jlist.json"

    pm2 jlist > "$pm2_json"

    if ! jq empty "$pm2_json" >/dev/null 2>&1; then
        echo
        echo "ERROR: PM2 did not return valid JSON."
        echo "Contents of $pm2_json:"
        cat "$pm2_json"
        exit 1
    fi

    cat > "$rebuild_script" << EOF
#!/usr/bin/env bash

set -Eeuo pipefail

export NVM_DIR="\$HOME/.nvm"

if [[ -s "\$NVM_DIR/nvm.sh" ]]; then
    # shellcheck disable=SC1091
    source "\$NVM_DIR/nvm.sh"
fi

nvm use "${NODE_VERSION}" >/dev/null

hash -r

echo "Using Node:"
which node

echo "Node Version:"
node -v

EOF

    jq -c '.[]' "$pm2_json" | while read -r proc
    do

        name=$(jq -r '.name' <<< "$proc")

        script=$(jq -r '.pm2_env.pm_exec_path' <<< "$proc")

        args=$(jq -r '
            .pm2_env.args
            | if . == null then ""
              elif type=="array" then join(" ")
              else .
              end
        ' <<< "$proc")

        printf 'pm2 start "%s" --name "%s" -- %s\n' \
            "$script" \
            "$name" \
            "$args" >> "$rebuild_script"

    done

    cat >> "$rebuild_script" << 'EOF'

pm2 save --force

EOF

    chmod +x "$rebuild_script"

    echo
    echo "Created rebuild script:"
    echo "  $rebuild_script"
}

backup_pm2() {

    if ! command -v pm2 >/dev/null 2>&1; then
        log "PM2 not installed yet"
        return
    fi

    log "Saving PM2 configuration"

    pm2 save

    local ts
    ts=$(date +%Y%m%d_%H%M%S)

    if [[ -f "$HOME/.pm2/dump.pm2" ]]; then

        cp \
            "$HOME/.pm2/dump.pm2" \
            "$HOME/.pm2/dump.pm2.backup.${ts}"

        echo "Backup saved:"
        echo "$HOME/.pm2/dump.pm2.backup.${ts}"

    fi

    log "Stopping PM2"

    pm2 kill || true
}

recreate_pm2_processes() {

    local rebuild_script="$HOME/pm2-rebuild.sh"

    if [[ ! -f "$rebuild_script" ]]; then
        echo
        echo "No rebuild script found."
        echo "Skipping PM2 recreation."
        return
    fi

    log "Deleting existing PM2 definitions"

    pm2 delete all || true

    log "Recreating PM2 processes"

    bash "$rebuild_script"

    sleep 10

    log "Updating PM2 daemon"

    pm2 save --force

    pm2 list

    local process_count

    process_count=$(pm2 jlist | jq length)

    if [[ "$process_count" -eq 0 ]]; then
        echo "ERROR: No PM2 processes recreated."
        exit 1
    fi

    echo
    echo "$process_count PM2 processes recreated."
}

cleanup_old_node_versions() {

    log "Cleaning up old Node versions (keeping top 2)"

    local current_node
    current_node=$(node -v)

    if [[ -d "$NVM_DIR/versions/node" ]]; then
        local -a installed_versions=()
        mapfile -t installed_versions < <(
            find "$NVM_DIR/versions/node" -mindepth 1 -maxdepth 1 -type d -exec basename {} \; | sort -V
        )

        local count=${#installed_versions[@]}
        echo "Installed Node versions found: ${installed_versions[*]}"

        if (( count > 2 )); then
            for (( i=0; i < count-2; i++ )); do
                local ver="${installed_versions[$i]}"
                # Safety check: never uninstall the currently active version
                if [[ "$ver" != "$current_node" ]]; then
                    echo "Uninstalling older Node version: $ver"
                    nvm uninstall "$ver"
                fi
            done
        else
            echo "2 or fewer versions installed; nothing to remove."
        fi
    fi

    nvm cache clear || true
}

verify_runtime_upgrade() {

    log "Verification"

    load_nvm

    echo "NVM  : $(nvm --version)"
    echo "Node : $(node -v)"
    echo "NPM  : $(npm -v)"
    echo "PM2  : $(pm2 -v)"

    echo
    echo "Installed Node Versions:"
    nvm ls --no-colors

    echo
    echo "Node Path:"
    which node

    echo
    echo "PM2 Path:"
    which pm2

    echo
    echo "PM2 Applications:"
    pm2 list

    echo
    echo "PM2 Daemon Version Check:"
    pm2 -v

    echo
    echo "Systemd Service:"
    sudo systemctl status "pm2-${USER}" \
        --no-pager \
        --lines=10 || true
}

upgrade_runtime() {

    log "Starting NVM / Node / NPM / PM2 Upgrade"

    build_pm2_rebuild_script

    backup_pm2

    install_nvm

    install_node

    install_pm2

    rebuild_pm2_service

    recreate_pm2_processes

    pm2 kill

    sudo systemctl restart "pm2-${USER}" || true

    cleanup_old_node_versions

    verify_runtime_upgrade

    log "Runtime Upgrade Complete"

    echo
    echo "Recommended Checks"
    echo "------------------"
    echo "pm2 list"
    echo "pm2 logs"
    echo "systemctl status pm2-${USER}"
    echo
    echo "Node runtime upgrade completed successfully."
    echo "Reloading shell environment..."
    exec bash
}

########################################
# DIRECTORIES
########################################

create_directories() {

    read -rp "Enter folder name for Foundry server install: " fvttfolder

    [[ -z "$fvttfolder" ]] && {
        echo "Folder name cannot be empty."
        exit 1
    }

    if [[ -e "$HOME/$fvttfolder" ]]; then
        echo
        echo "Install directory already exists:"
        echo "  $HOME/$fvttfolder"
        return 1
    fi

    mkdir -p "$HOME/$fvttfolder/FoundryVTT"
    mkdir -p "$HOME/$fvttfolder/FoundryUserData"

    export FVTT_FOLDER="$HOME/$fvttfolder/FoundryVTT"
    export FVTT_USERDATA="$HOME/$fvttfolder/FoundryUserData"
}

########################################
# DOWNLOAD FOUNDRY
########################################

download_foundry() {

    read -rp "Enter FoundryVTT timed NodeJS URL: " tdurl

    [[ -z "$tdurl" ]] && {
        echo "URL cannot be empty."
        exit 1
    }

    log "Downloading FoundryVTT"

    wget -O "$FVTT_FOLDER/foundryvtt.zip" "$tdurl"

    unzip -q "$FVTT_FOLDER/foundryvtt.zip" -d "$FVTT_FOLDER"

    rm -f "$FVTT_FOLDER/foundryvtt.zip"

    if [[ -f "$FVTT_FOLDER/package.json" ]]; then

        FOUNDRY_VERSION=$(
            jq -r '.version // "unknown"' \
            "$FVTT_FOLDER/package.json"
        )

        echo
        echo "Installed Foundry Version: $FOUNDRY_VERSION"
    fi
}

########################################
# PORTS
########################################

get_next_port() {

    local used_ports

    used_ports=$(
        pm2 jlist 2>/dev/null |
        jq -r '
            .[]
            | .pm2_env.args[]
            | select(test("^--port="))
            | split("=")[1]
        ' 2>/dev/null || true
    )

    local port=$BASE_PORT

    while echo "$used_ports" | grep -qx "$port"; do
        port=$((port + 1))
    done

    echo "$port"
}

########################################
# START INSTANCE
########################################

configure_pm2() {

    read -rp "Enter PM2 instance name: " fvttinstance

    if pm2 jlist | jq -e --arg NAME "$fvttinstance" \
    '.[] | select(.name==$NAME)' >/dev/null
    then
        echo
        echo "Instance name already exists."
        return 1
    fi

    [[ -z "$fvttinstance" ]] && {
        echo "Instance name cannot be empty."
        exit 1
    }

    local port

    port=$(get_next_port)

    echo
    echo "Starting '$fvttinstance' on port $port"

    pm2 start "$FVTT_FOLDER/main.js" \
        --name "$fvttinstance" \
        -- \
        --dataPath="$FVTT_USERDATA" \
        --port="$port"

    sleep 10

    status=$(
        pm2 jlist |
        jq -r --arg NAME "$fvttinstance" '
            .[]
            | select(.name==$NAME)
            | .pm2_env.status
        '
    )

    if [[ "$status" != "online" ]]; then

        echo
        echo "Foundry failed to start."

        pm2 list

        exit 1
    fi

    pm2 save

    configure_instance_proxy_options "$fvttinstance" "$FVTT_FOLDER" "$FVTT_USERDATA"

    build_pm2_rebuild_script

    echo
    echo "Foundry instance is online."
}

########################################
# INSTALL INSTANCE
########################################

install_instance() {

    create_directories

    download_foundry

    configure_pm2
}

########################################
# ADDITIONAL INSTANCES
########################################

additional_instances() {

    while true
    do

        read -rp "Install another instance? (y/n): " choice

        case "$choice" in
            y|Y)
                install_instance
                ;;
            n|N)
                break
                ;;
            *)
                echo "Please enter y or n."
                ;;
        esac

    done
}

########################################
# CLOUDFLARED
########################################

install_cloudflared() {

    if command -v cloudflared >/dev/null 2>&1; then
        echo "Cloudflared already installed."
    else
        log "Installing Cloudflared"

        sudo mkdir -p --mode=0755 /usr/share/keyrings

        curl -fsSL \
            https://pkg.cloudflare.com/cloudflare-main.gpg \
            | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null

        echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' \
            | sudo tee /etc/apt/sources.list.d/cloudflared.list >/dev/null

        sudo apt update

        sudo apt install -y cloudflared
    fi

    if systemctl is-active --quiet cloudflared 2>/dev/null; then
        echo "Cloudflared service is already active and running."
        return 0
    fi

    echo
    read -rp "Configure Cloudflared tunnel service now? (y/n): " cf_svc_choice

    if [[ ! "$cf_svc_choice" =~ ^[Yy]$ ]]; then
        echo "Skipping Cloudflared service configuration."
        return 0
    fi

    echo
    echo "Paste the command from your Cloudflare Zero Trust dashboard"
    echo "(e.g., sudo cloudflared service install <KEY>) or just the <KEY>:"
    read -rp "> " cf_input

    # Strip leading/trailing whitespace and extract the token cleanly
    local cf_token
    cf_token=$(awk '{print $NF}' <<< "$cf_input")

    # Validate that the token looks like a valid base64/JWT tunnel key (no spaces or shell metacharacters)
    if [[ -z "$cf_token" || ! "$cf_token" =~ ^[A-Za-z0-9._=-]+$ ]]; then
        echo "Invalid Cloudflare tunnel key format. Skipping service installation."
        return 1
    fi

    log "Installing Cloudflared Tunnel Service"

    sudo cloudflared service install "$cf_token"

    sudo systemctl enable --now cloudflared

    sleep 2

    if systemctl is-active --quiet cloudflared; then
        echo
        echo "Cloudflared tunnel service is installed and running."
    else
        echo
        echo "WARNING: Cloudflared service did not report active status."
        sudo systemctl status cloudflared --no-pager --lines=5 || true
        return 1
    fi
}

########################################
# PROXY OPTIONS (CLOUDFLARED >= 14.371)
########################################

version_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

is_cloudflared_running() {
    if systemctl is-active --quiet cloudflared 2>/dev/null || pgrep -x cloudflared >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

configure_instance_proxy_options() {

    local instance_name="$1"
    local foundry_dir="$2"
    local userdata_dir="$3"

    if ! is_cloudflared_running; then
        echo "Cloudflared is not running; skipping proxyPort/proxySSL update."
        return 0
    fi

    local package_json="${foundry_dir}/package.json"
    if [[ ! -f "$package_json" ]]; then
        echo "[$instance_name] package.json not found; skipping proxy options check."
        return 0
    fi

    local foundry_version
    foundry_version=$(jq -r '.version // empty' "$package_json")

    if [[ -z "$foundry_version" ]] || ! version_ge "$foundry_version" "$REQUIRED_FOUNDRY_PROXY_VERSION"; then
        echo "[$instance_name] Foundry ${foundry_version:-unknown} is below $REQUIRED_FOUNDRY_PROXY_VERSION; skipping proxy options update."
        return 0
    fi

    local options_file="${userdata_dir}/Config/options.json"

    # Wait up to 15s for Foundry's first boot to generate Config/options.json
    local attempts=0
    while [[ ! -f "$options_file" && $attempts -lt 15 ]]; do
        sleep 1
        attempts=$((attempts + 1))
    done

    if [[ ! -f "$options_file" ]]; then
        echo "[$instance_name] options.json not found at $options_file; skipping."
        return 0
    fi

    local current_port current_ssl
    current_port=$(jq -r '.proxyPort // empty' "$options_file")
    current_ssl=$(jq -r '.proxySSL // empty' "$options_file")

    if [[ "$current_port" == "443" && "$current_ssl" == "true" ]]; then
        echo "[$instance_name] Foundry $foundry_version proxyPort/proxySSL already configured."
        return 0
    fi

    local backup_suffix
    backup_suffix="$(date +%Y%m%d_%H%M%S)"

    echo "[$instance_name] Updating proxyPort=443 and proxySSL=true for Foundry $foundry_version..."

    cp -a "$options_file" "${options_file}.${backup_suffix}.bak"

    local tmp_file
    tmp_file=$(mktemp)

    jq '
        .proxyPort = 443
        | .proxySSL = true
    ' "$options_file" > "$tmp_file"

    mv "$tmp_file" "$options_file"

    pm2 restart "$instance_name" >/dev/null
    echo "[$instance_name] Proxy options updated and PM2 instance restarted."
}

sync_all_proxy_options() {

    log "Updating Cloudflare Proxy Options (Foundry >= ${REQUIRED_FOUNDRY_PROXY_VERSION})"

    if ! is_cloudflared_running; then
        echo "Cloudflared is not running on this server. Nothing to update."
        return 0
    fi

    local count
    count=$(pm2 jlist | jq length)

    if [[ "$count" -eq 0 ]]; then
        echo "No PM2 instances found."
        return 0
    fi

    pm2 jlist | jq -c '.[]' | while read -r app; do
        local app_name app_script app_dir app_data
        app_name=$(jq -r '.name' <<< "$app")
        app_script=$(jq -r '.pm2_env.pm_exec_path // empty' <<< "$app")
        app_dir="${app_script%/main.js}"
        app_data=$(jq -r '.pm2_env.args[]? | select(startswith("--dataPath=")) | sub("^--dataPath="; "")' <<< "$app")

        if [[ -n "$app_dir" && -n "$app_data" ]]; then
            configure_instance_proxy_options "$app_name" "$app_dir" "$app_data"
        else
            echo "[$app_name] Unable to determine paths; skipping."
        fi
    done
}


########################################
# REINSTALL
########################################

reinstall_instance() {

    log "Reinstall Existing Instance"

    mapfile -t instances < <(
        pm2 jlist | jq -r '.[].name'
    )

    [[ ${#instances[@]} -eq 0 ]] && {
        echo "No PM2 instances found."
        exit 1
    }

    for i in "${!instances[@]}"
    do
        instance_json=$(
            pm2 jlist |
            jq -c --arg NAME "${instances[$i]}" \
            '.[] | select(.name==$NAME)'
        )

        script_path=$(
            echo "$instance_json" |
            jq -r '.pm2_env.pm_exec_path'
        )

        package_json="${script_path%/main.js}/package.json"

        version="unknown"

        if [[ -f "$package_json" ]]; then
            version=$(
                jq -r '.version // "unknown"' \
                "$package_json"
            )
        fi

        printf "%2d) %s (v%s)\n" \
            "$((i+1))" \
            "${instances[$i]}" \
            "$version"
    done

    read -rp "Select instance: " choice

    if ! [[ "$choice" =~ ^[0-9]+$ ]]; then
        echo "Invalid selection."
        return
    fi

    index=$((choice - 1))

    if (( index < 0 || index >= ${#instances[@]} )); then
        echo "Invalid selection."
        return
    fi

    instance_name="${instances[$index]}"

    instance_json=$(
        pm2 jlist |
        jq -r --arg NAME "$instance_name" \
        '.[] | select(.name==$NAME)'
    )

    script_path=$(
        echo "$instance_json" |
        jq -r '.pm2_env.pm_exec_path'
    )

    FVTT_USERDATA=""

    mapfile -t args < <(
        echo "$instance_json" |
        jq -r '.pm2_env.args[]?'
    )

    for ((i=0; i<${#args[@]}; i++))
    do
        arg="${args[$i]}"

        if [[ "$arg" =~ ^--dataPath= ]]; then
            FVTT_USERDATA="${arg#--dataPath=}"
            break
        fi

        if [[ "$arg" == "--dataPath" ]]; then
            next_index=$((i + 1))

            if [[ $next_index -lt ${#args[@]} ]]; then
                FVTT_USERDATA="${args[$next_index]}"
                break
            fi
        fi
    done

    if [[ -z "$FVTT_USERDATA" ]]; then
        echo "Unable to determine UserData path."
        return 1
    fi

    FVTT_FOLDER="${script_path%/main.js}"

    backup_dir="${FVTT_FOLDER}_backup_$(date +%Y%m%d_%H%M%S)"

    pm2 stop "$instance_name"

    read -rp "Enter FoundryVTT timed NodeJS URL: " tdurl

    mv "$FVTT_FOLDER" "$backup_dir"

    [[ -d "$backup_dir" ]] || {
        echo "Backup creation failed."
        return 1
    }

    echo "Backup created:"
    echo "$backup_dir"

    mkdir -p "$FVTT_FOLDER"

    wget -O "$FVTT_FOLDER/foundryvtt.zip" "$tdurl"

    unzip -q "$FVTT_FOLDER/foundryvtt.zip" -d "$FVTT_FOLDER"

    rm -f "$FVTT_FOLDER/foundryvtt.zip"

    if [[ ! -f "$FVTT_FOLDER/package.json" ]]; then
        echo "Invalid Foundry archive."
        return 1
    fi

    FOUNDRY_VERSION=$(
        jq -r '.version // "unknown"' \
        "$FVTT_FOLDER/package.json"
    )

    echo "Installed Foundry Version: $FOUNDRY_VERSION"

    pm2 restart "$instance_name"

    pm2 save

    configure_instance_proxy_options "$instance_name" "$FVTT_FOLDER" "$FVTT_USERDATA"

    build_pm2_rebuild_script

    echo
    echo "Reinstall completed successfully."
}

########################################
# REBOOT
########################################

restart_system() {

    echo
    echo "Rebooting in 5 seconds..."
    sleep 5

    sudo reboot
}

########################################
# DELETE INSTANCE
########################################

delete_instance() {

    log "Delete Existing Instance"

    mapfile -t instances < <(
        pm2 jlist | jq -r '.[].name'
    )

    if [[ ${#instances[@]} -eq 0 ]]; then
        echo "No PM2 instances found."
        return
    fi

    echo

    for i in "${!instances[@]}"
    do
        instance_json=$(
            pm2 jlist |
            jq -c --arg NAME "${instances[$i]}" \
            '.[] | select(.name==$NAME)'
        )

        script_path=$(
            echo "$instance_json" |
            jq -r '.pm2_env.pm_exec_path'
        )

        package_json="${script_path%/main.js}/package.json"

        version="unknown"

        if [[ -f "$package_json" ]]; then
            version=$(
                jq -r '.version // "unknown"' \
                "$package_json"
            )
        fi

        printf "%2d) %s (v%s)\n" \
            "$((i+1))" \
            "${instances[$i]}" \
            "$version"
    done

    echo

    read -rp "Select instance to delete: " choice

    if ! [[ "$choice" =~ ^[0-9]+$ ]]; then
        echo "Invalid selection."
        return
    fi

    local index=$((choice - 1))

    if (( index < 0 || index >= ${#instances[@]} )); then
        echo "Invalid selection."
        return
    fi

    local instance_name="${instances[$index]}"

    local instance_json

    instance_json=$(
        pm2 jlist |
        jq -c --arg NAME "$instance_name" \
        '.[] | select(.name==$NAME)'
    )

    if [[ -z "$instance_json" ]]; then
        echo "Unable to locate PM2 instance."
        return
    fi

    local script_path
    local foundry_dir
    local userdata_dir=""

    script_path=$(
        echo "$instance_json" |
        jq -r '.pm2_env.pm_exec_path'
    )

    foundry_dir="${script_path%/main.js}"

    mapfile -t args < <(
        echo "$instance_json" |
        jq -r '.pm2_env.args[]?'
    )

    for ((i=0; i<${#args[@]}; i++))
    do
        arg="${args[$i]}"

        if [[ "$arg" =~ ^--dataPath= ]]; then
            userdata_dir="${arg#--dataPath=}"
            break
        fi

        if [[ "$arg" == "--dataPath" ]]; then
            next_index=$((i + 1))

            if [[ $next_index -lt ${#args[@]} ]]; then
                userdata_dir="${args[$next_index]}"
                break
            fi
        fi
    done

    if [[ -z "$foundry_dir" ]]; then
        echo "Unable to determine Foundry install path."
        return
    fi

    echo
    echo "Instance Information"
    echo "--------------------"
    echo "Instance Name : $instance_name"
    echo "Foundry Path  : $foundry_dir"
    echo "UserData Path : ${userdata_dir:-NOT FOUND}"
    echo

    read -rp "Delete PM2 instance '$instance_name'? (y/n): " confirm

    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        return
    fi

    echo
    echo "Removing PM2 instance..."

    pm2 delete "$instance_name"
    pm2 save

    echo
    echo "PM2 instance removed successfully."

    echo
    echo "File Removal Options"
    echo "--------------------"
    echo "1) Keep all files"
    echo "2) Delete Foundry installation only"
    echo "3) Delete UserData only"
    echo "4) Delete both"

    read -rp "Choose [1-4]: " delete_choice

    case "$delete_choice" in

        1)

            echo
            echo "Files retained."
            ;;

        2)

            echo
            echo "Directories to be deleted:"
            echo "  $foundry_dir"
            echo

            du -sh "$foundry_dir" 2>/dev/null || true

            echo
            read -rp "Type DELETE to permanently remove these files: " confirm_delete

            if [[ "$confirm_delete" != "DELETE" ]]; then
                echo "Deletion cancelled."
                return
            fi

            if ! safe_delete_dir "$foundry_dir"; then
                echo "Deletion aborted."
                return
            fi
            ;;

        3)

            if [[ -z "$userdata_dir" ]]; then
                echo "UserData path not found."
                return
            fi

            echo
            echo "Directories to be deleted:"
            echo "  $userdata_dir"
            echo

            du -sh "$userdata_dir" 2>/dev/null || true

            echo
            read -rp "Type DELETE to permanently remove these files: " confirm_delete

            if [[ "$confirm_delete" != "DELETE" ]]; then
                echo "Deletion cancelled."
                return
            fi

            if ! safe_delete_dir "$userdata_dir"; then
                echo "Deletion aborted."
                return
            fi
            ;;

        4)

            if [[ -z "$userdata_dir" ]]; then
                echo "UserData path not found."
                return
            fi

            instance_dir="$(dirname "$foundry_dir")"

            if [[ "$(dirname "$userdata_dir")" != "$instance_dir" ]]; then
                echo
                echo "Foundry and UserData are not under the same parent."
                echo "Refusing bulk delete."
                return
            fi

            echo
            echo "Directory to be deleted:"
            echo "  $instance_dir"
            echo

            du -sh "$instance_dir" 2>/dev/null || true

            echo
            read -rp "Type DELETE to permanently remove ALL files: " confirm_delete

            if [[ "$confirm_delete" != "DELETE" ]]; then
                echo "Deletion cancelled."
                return
            fi

            if ! safe_delete_dir "$instance_dir"; then
                echo "Deletion aborted."
                return
            fi
            ;;

        *)

            echo
            echo "Invalid choice."
            echo "No files deleted."
            ;;
    esac

    build_pm2_rebuild_script

    echo
    echo "Instance removal completed successfully."
}

########################################
# SAFE DIRECTORY DELETE
########################################

safe_delete_dir() {

    local target="$1"

    [[ -n "$target" ]] || {
        echo "Refusing to delete: empty path"
        return 1
    }

    target=$(realpath -e "$target" 2>/dev/null) || {
        echo "Refusing to delete: path does not exist"
        return 1
    }

    [[ -d "$target" ]] || {
        echo "Refusing to delete: not a directory"
        return 1
    }

    case "$target" in
        "/"      | \
        "/root"  | \
        "/home"  | \
        "/usr"   | \
        "/var"   | \
        "/etc"   | \
        "/opt"   | \
        "/bin"   | \
        "/sbin"  | \
        "/boot"  | \
        "/srv" )
            echo "Refusing to delete protected directory:"
            echo "  $target"
            return 1
            ;;
    esac

    if [[ "$target" != "$HOME"/* ]]; then
        echo "Refusing to delete directory outside HOME:"
        echo "  $target"
        return 1
    fi

    if [[ "$target" == "$HOME" ]]; then
        echo "Refusing to delete HOME:"
        echo "  $target"
        return 1
    fi

    if [[ "$(basename "$target")" =~ ^(FoundryVTT|FoundryUserData)$ ]]; then

        echo
        echo "Deleting:"
        echo "  $target"

        rm -rf --one-file-system -- "$target"
        return 0
    fi

    if [[ -d "$target/FoundryVTT" || -d "$target/FoundryUserData" ]]; then

        echo
        echo "Deleting:"
        echo "  $target"

        rm -rf --one-file-system -- "$target"
        return 0
    fi

    echo
    echo "Refusing to delete unexpected directory:"
    echo "  $target"

    return 1
}

########################################
# REPAIR / REBUILD PM2 INSTANCES
########################################

repair_rebuild_instances() {

    log "Repair / Rebuild PM2 Instances"

    local rebuild_script="$HOME/pm2-rebuild.sh"

    if [[ ! -f "$rebuild_script" ]]; then
        echo "Rebuild script not found:"
        echo "  $rebuild_script"
        return 1
    fi

    if [[ ! -x "$rebuild_script" ]]; then
        chmod +x "$rebuild_script"
    fi

    echo
    echo "This will:"
    echo "  1) Delete all existing PM2 processes"
    echo "  2) Recreate all instances from:"
    echo "     $rebuild_script"
    echo

    read -rp "Continue? (y/n): " confirm

    [[ ! "$confirm" =~ ^[Yy]$ ]] && {
        echo "Cancelled."
        return
    }

    echo
    echo "Stopping PM2 processes..."

    pm2 delete all 2>/dev/null || true

    echo
    echo "Regenerating rebuild script..."

    build_pm2_rebuild_script

    echo
    echo "Rebuilding PM2 configuration..."

    bash "$rebuild_script"

    echo
    echo "Verifying PM2 status..."

    pm2 list

    if pm2 list | grep -Eiq 'errored|stopped'; then
        echo
        echo "WARNING: One or more processes failed to start."
        return 1
    fi

    echo
    echo "All PM2 instances rebuilt successfully."
}

########################################
# MAIN
########################################

load_nvm

echo
echo "====================================="
echo " FoundryVTT Multi-Instance Manager   "
echo "====================================="
echo

echo "1) New Install"
echo "2) Additional Instance"
echo "3) Reinstall Existing Instance"
echo "4) Delete Existing Instance"
echo "5) Repair / Rebuild PM2 Instances"
echo "6) Upgrade NVM / Node / NPM / PM2"
echo "7) Update Cloudflared Proxy Options"

read -rp "Choose an option [1-7]: " choice

case "$choice" in

    1)
        update_system
        install_dependencies
        install_nvm
        install_node
        install_pm2
        ensure_pm2_service
        install_instance
        additional_instances

        read -rp "Install Cloudflared (y/n)? " cf_choice

        if [[ "$cf_choice" =~ ^[Yy]$ ]]; then
            install_cloudflared

            # Configure proxy options for instances created before Cloudflared was installed
            pm2 jlist | jq -c '.[]' | while read -r app; do
                app_name=$(jq -r '.name' <<< "$app")
                app_script=$(jq -r '.pm2_env.pm_exec_path // empty' <<< "$app")
                app_dir="${app_script%/main.js}"
                app_data=$(jq -r '.pm2_env.args[]? | select(startswith("--dataPath=")) | sub("^--dataPath="; "")' <<< "$app")
                [[ -n "$app_dir" && -n "$app_data" ]] && configure_instance_proxy_options "$app_name" "$app_dir" "$app_data"
            done
        fi


        read -rp "Reboot now (recommended)? (y/n): " reboot_choice

        if [[ "$reboot_choice" =~ ^[Yy]$ ]]; then
            restart_system
        fi
        ;;

    2)
        require_jq
        install_instance
        additional_instances
        ;;

    3)
        require_jq
        reinstall_instance
        ;;

    4)
        require_jq
        delete_instance
        ;;

    5)
        require_jq
        repair_rebuild_instances
        ;;

    6)
        require_jq
        upgrade_runtime
        ;;

    7)
        require_jq
        sync_all_proxy_options
        ;;

    *)
        echo "Invalid choice."
        exit 1
        ;;
esac

echo
echo "Operation completed successfully."
echo "PM2 rebuild script:"
echo "  $HOME/pm2-rebuild.sh"
