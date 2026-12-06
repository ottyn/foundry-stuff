#!/usr/bin/env bash

# Only run on FoundryVTT 14.371.0 or greater if instances are running behind a Cloudflare tunnel
# Updates the options.json file for all FoundryVTT instances in PM2
# Sets the proxyPort and proxySSL options to 443 and true respectively

set -Eeuo pipefail

REQUIRED_VERSION="14.371.0"
BACKUP_SUFFIX="$(date +%Y%m%d_%H%M%S)"

#
# Returns success if version1 >= version2
#
version_ge() {
    [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n1)" == "$1" ]]
}

echo "Scanning PM2 processes..."
echo

pm2 jlist | jq -c '.[]' | while read -r app; do

    APP_NAME=$(echo "$app" | jq -r '.name')
    SCRIPT_PATH=$(echo "$app" | jq -r '.pm2_env.pm_exec_path // empty')

    DATA_PATH=""
    FOUNDRY_VERSION=""

    #
    # Validate script path
    #
    if [[ -z "$SCRIPT_PATH" ]]; then
        echo "[$APP_NAME] Missing script path. Skipping."
        continue
    fi

    #
    # Extract args into bash array
    #
    mapfile -t ARGS < <(
        echo "$app" | jq -r '
            (.pm2_env.args // [])
            | .[]
            | select(type=="string")
        '
    )

    #
    # Find --dataPath using either:
    #   --dataPath=/path
    #   --dataPath /path
    #
    for ((i=0; i<${#ARGS[@]}; i++)); do
        arg="${ARGS[$i]}"

        if [[ "$arg" =~ ^--dataPath= ]]; then
            DATA_PATH="${arg#--dataPath=}"
            break
        fi

        if [[ "$arg" == "--dataPath" ]]; then
            next_index=$((i + 1))

            if [[ $next_index -lt ${#ARGS[@]} ]]; then
                DATA_PATH="${ARGS[$next_index]}"
                break
            fi
        fi
    done

    if [[ -z "$DATA_PATH" ]]; then
        echo "[$APP_NAME] No --dataPath argument found. Skipping."
        continue
    fi

    #
    # Determine Foundry version from package.json
    #
    PACKAGE_JSON="$(dirname "$SCRIPT_PATH")/package.json"

    if [[ ! -f "$PACKAGE_JSON" ]]; then
        echo "[$APP_NAME] package.json not found:"
        echo "  $PACKAGE_JSON"
        continue
    fi

    FOUNDRY_VERSION=$(jq -r '.version // empty' "$PACKAGE_JSON")

    if [[ -z "$FOUNDRY_VERSION" ]]; then
        echo "[$APP_NAME] Unable to determine Foundry version."
        continue
    fi

    if ! version_ge "$FOUNDRY_VERSION" "$REQUIRED_VERSION"; then
        echo "[$APP_NAME] Foundry $FOUNDRY_VERSION is below $REQUIRED_VERSION. Skipping."
        continue
    fi

    OPTIONS_FILE="${DATA_PATH}/Config/options.json"

    if [[ ! -f "$OPTIONS_FILE" ]]; then
        echo "[$APP_NAME] options.json not found:"
        echo "  $OPTIONS_FILE"
        continue
    fi

    CURRENT_PORT=$(jq -r '.proxyPort // empty' "$OPTIONS_FILE")
    CURRENT_SSL=$(jq -r '.proxySSL // empty' "$OPTIONS_FILE")

    #
    # Skip if already configured
    #
    if [[ "$CURRENT_PORT" == "443" && "$CURRENT_SSL" == "true" ]]; then
        echo "[$APP_NAME] Foundry $FOUNDRY_VERSION already configured."
        continue
    fi

    echo "[$APP_NAME]"
    echo "  Foundry Version : $FOUNDRY_VERSION"
    echo "  Data Path       : $DATA_PATH"
    echo "  Updating        : $OPTIONS_FILE"

    cp -a "$OPTIONS_FILE" "${OPTIONS_FILE}.${BACKUP_SUFFIX}.bak"

    TMP_FILE=$(mktemp)

    jq '
        .proxyPort = 443
        | .proxySSL = true
    ' "$OPTIONS_FILE" > "$TMP_FILE"

    mv "$TMP_FILE" "$OPTIONS_FILE"

    echo "  Configuration updated"

    if pm2 restart "$APP_NAME" >/dev/null; then
        echo "  PM2 restart successful"
    else
        echo "  WARNING: PM2 restart failed"
    fi

    echo
done

echo "Done."
