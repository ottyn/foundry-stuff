#!/usr/bin/env bash

# installFoundry.sh
# chmod a+x /path/to/installFoundry.sh

# Automated FoundryVTT Node.js Installation on Linux
# Uses NVM, Node, NPM, and PM2
# Supports multi-instances with auto-port selection + Foundry reinstall option)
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

########################################
# REQUIREMENTS
########################################

command -v jq >/dev/null 2>&1 || {
    echo "jq is required but not installed."
    echo "Run: sudo apt install jq"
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
# SYSTEM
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
# NVM / NODE / NPM
########################################

install_nvm_node() {

    log "Installing / Updating NVM"

    curl -fsSL \
        https://raw.githubusercontent.com/nvm-sh/nvm/master/install.sh \
        | bash

    load_nvm

    echo "NVM Version: $(nvm --version)"

    log "Installing Node ${NODE_VERSION}.x"

    nvm install "${NODE_VERSION}" --latest-npm

    nvm alias default "${NODE_VERSION}"

    nvm use "${NODE_VERSION}"

    npm install -g npm@latest

    hash -r

    echo "Node Version: $(node -v)"
    echo "NPM Version : $(npm -v)"
}

########################################
# PM2
########################################

install_pm2() {

    log "Installing PM2"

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

    local service_name="pm2-${USER}.service"

    if systemctl list-unit-files --type=service | grep -q "^${service_name}"; then

        echo
        echo "PM2 startup service already exists."
        return
    fi

    local startup_cmd

    startup_cmd=$(
        pm2 startup systemd \
            -u "$USER" \
            --hp "$HOME" \
            2>&1 \
        | grep "sudo env" \
        | tail -1 \
        || true
    )

    if [[ -n "$startup_cmd" ]]; then

        echo
        echo "Executing startup configuration:"
        echo "$startup_cmd"

        eval "$startup_cmd"
    fi
}

########################################
# PM2 REBUILD SCRIPT
########################################

generate_pm2_rebuild_script() {

    local rebuild_script="$HOME/pm2-rebuild.sh"
    local pm2_json="/tmp/pm2-jlist.json"

    pm2 jlist > "$pm2_json"

    jq empty "$pm2_json" >/dev/null

    cat > "$rebuild_script" << EOF
#!/usr/bin/env bash

set -Eeuo pipefail

export NVM_DIR="\$HOME/.nvm"

source "\$NVM_DIR/nvm.sh"

nvm use ${NODE_VERSION} >/dev/null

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
            "$args" \
            >> "$rebuild_script"

    done

    echo "pm2 save --force" >> "$rebuild_script"

    chmod +x "$rebuild_script"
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

    generate_pm2_rebuild_script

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
        return
    fi

    log "Installing Cloudflared"

    sudo mkdir -p --mode=0755 /usr/share/keyrings

    curl -fsSL \
        https://pkg.cloudflare.com/cloudflare-main.gpg \
        | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null

    echo 'deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main' \
        | sudo tee /etc/apt/sources.list.d/cloudflared.list >/dev/null

    sudo apt update

    sudo apt install -y cloudflared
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

    generate_pm2_rebuild_script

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

    #
    # Handle both:
    # --dataPath=/path
    # --dataPath /path
    #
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

    #
    # Validate extracted paths
    #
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

    generate_pm2_rebuild_script

    echo
    echo "Instance removal completed successfully."
}

########################################
# SAFE DIRECTORY DELETE
########################################

safe_delete_dir() {

    local target="$1"

    #
    # Must not be empty
    #
    [[ -n "$target" ]] || {
        echo "Refusing to delete: empty path"
        return 1
    }

    #
    # Resolve symlinks and normalize path
    #
    target=$(realpath -e "$target" 2>/dev/null) || {
        echo "Refusing to delete: path does not exist"
        return 1
    }

    #
    # Must be a directory
    #
    [[ -d "$target" ]] || {
        echo "Refusing to delete: not a directory"
        return 1
    }

    #
    # Never allow critical locations
    #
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

    #
    # Must be under HOME
    #
    if [[ "$target" != "$HOME"/* ]]; then
        echo "Refusing to delete directory outside HOME:"
        echo "  $target"
        return 1
    fi

    #
    # Never delete HOME itself
    #
    if [[ "$target" == "$HOME" ]]; then
        echo "Refusing to delete HOME:"
        echo "  $target"
        return 1
    fi

    #
    # Allow:
    #   .../FoundryVTT
    #   .../FoundryUserData
    #
    if [[ "$(basename "$target")" =~ ^(FoundryVTT|FoundryUserData)$ ]]; then

        echo
        echo "Deleting:"
        echo "  $target"

        rm -rf --one-file-system -- "$target"
        return 0
    fi

    #
    # Allow instance root directories only if they
    # contain FoundryVTT or FoundryUserData
    #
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

	generate_pm2_rebuild_script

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

echo
echo "====================================="
echo " FoundryVTT Multi-Instance Installer "
echo "====================================="
echo

echo "1) New Install"
echo "2) Additional Instance"
echo "3) Reinstall Existing Instance"
echo "4) Delete Existing Instance"
echo "5) Repair / Rebuild PM2 Instances"

read -rp "Choose an option [1-5]: " choice

case "$choice" in

    1)
        update_system
        install_dependencies
        install_nvm_node
        install_pm2
        install_instance
        additional_instances

        read -rp "Install Cloudflared (y/n)? " cf_choice

        if [[ "$cf_choice" =~ ^[Yy]$ ]]; then
            install_cloudflared
        fi

        read -rp "Reboot now (recommended)? (y/n): " reboot_choice

        if [[ "$reboot_choice" =~ ^[Yy]$ ]]; then
            restart_system
        fi
        ;;

    2)
        install_instance
        additional_instances
        ;;

    3)
        reinstall_instance
        ;;
		
	4)
        delete_instance
        ;;
		
	5)
        repair_rebuild_instances
        ;;

    *)
        echo "Invalid choice."
        exit 1
        ;;
esac

echo
echo "Installation completed successfully."
echo "PM2 rebuild script:"
echo "  $HOME/pm2-rebuild.sh"