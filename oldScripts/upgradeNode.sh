#!/usr/bin/env bash

#
# upgrade-node.sh
#
# Ubuntu 24.04 + NVM + Node + NPM + PM2
#

set -Eeuo pipefail

trap 'echo ""; echo "ERROR on line $LINENO"; echo "FAILED COMMAND: $BASH_COMMAND"; exit 1' ERR

########################################
# CONFIG
########################################

NODE_VERSION="24"

########################################
# REQUIREMENTS
########################################

command -v jq >/dev/null 2>&1 || {
    echo "jq is required but not installed."
    echo "Install with:"
    echo "  sudo apt install jq"
    exit 1
}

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
# BUILD PM2 REBUILD SCRIPT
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

########################################
# PM2 BACKUP
########################################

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

########################################
# UPDATE NVM
########################################

install_nvm() {

    log "Installing / Updating NVM"

    curl -fsSL \
        https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh \
        | bash

    load_nvm

    echo "NVM Version: $(nvm --version)"
}

########################################
# INSTALL NODE
########################################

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

########################################
# INSTALL PM2
########################################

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
    echo "PM2 Version:"
    pm2 -v
}

########################################
# PM2 SYSTEMD
########################################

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

########################################
# RECREATE PM2 APPLICATIONS
########################################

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

########################################
# CLEANUP OLD NODE VERSIONS
########################################

cleanup_old_node_versions() {

    log "Cleaning up old Node versions"

    local current_node
    current_node=$(node -v)

    echo "Keeping active Node version  : $current_node"
    if [[ -n "$PREVIOUS_NODE" && "$PREVIOUS_NODE" != "$current_node" ]]; then
        echo "Keeping fallback Node version: $PREVIOUS_NODE"
    fi

    if [[ -d "$NVM_DIR/versions/node" ]]; then
        for dir in "$NVM_DIR/versions/node"/*; do
            [[ -d "$dir" ]] || continue
            local ver
            ver=$(basename "$dir")

            if [[ "$ver" != "$current_node" && "$ver" != "$PREVIOUS_NODE" ]]; then
                echo "Uninstalling older Node version: $ver"
                nvm uninstall "$ver"
            fi
        done
    fi

    # Clear NVM's download cache to free additional disk space
    nvm cache clear || true
}

########################################
# VERIFY
########################################

verify_installation() {

    log "Verification"

    load_nvm

    echo "NVM  : $(nvm --version)"
    echo "Node : $(node -v)"
    echo "NPM  : $(npm -v)"
    echo "PM2  : $(pm2 -v)"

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

########################################
# MAIN
########################################

log "Starting Upgrade"

load_nvm

PREVIOUS_NODE=$(node -v 2>/dev/null || echo "")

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

verify_installation

log "Upgrade Complete"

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