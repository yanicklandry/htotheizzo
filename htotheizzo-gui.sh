#!/bin/bash

# htotheizzo GUI launcher script
# This script launches the Electron GUI for htotheizzo

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUI_DIR="$SCRIPT_DIR/gui"

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" >&2
}

# Check if Node.js is installed
if ! command -v node >/dev/null 2>&1; then
    log "Error: Node.js is not installed. Please install Node.js to run the GUI."
    exit 1
fi

# Check if npm is installed
if ! command -v npm >/dev/null 2>&1; then
    log "Error: npm is not installed. Please install npm to run the GUI."
    exit 1
fi

# Navigate to GUI directory
cd "$GUI_DIR"

# Install dependencies if node_modules doesn't exist
if [ ! -d "node_modules" ]; then
    log "Installing GUI dependencies..."
    npm install
fi

# Check if Electron is installed locally
if [ ! -d "node_modules/electron" ]; then
    log "Installing Electron..."
    npm install electron --save-dev
fi

# An install made before the lock file moved to another Electron keeps running
# the old one: node_modules is never compared with the lock otherwise. A custom
# ELECTRON_OVERRIDE_DIST_PATH means the user supplies the binary, so skip it.
if [ -z "${ELECTRON_OVERRIDE_DIST_PATH:-}" ] && [ -f package-lock.json ] &&
    [ -f node_modules/electron/package.json ]; then
    # First "version" after the electron entry of the lock, and of the package
    ver='match($0, /"version": *"[^"]*"/) { v = substr($0, RSTART, RLENGTH); sub(/^"version": *"/, "", v); sub(/"$/, "", v); print v; exit }'
    want=$(awk '/"node_modules\/electron": \{/ {f=1} f && '"$ver" package-lock.json)
    have=$(awk "$ver" node_modules/electron/package.json)
    if [ -n "$want" ] && [ "$have" != "$want" ]; then
        log "Electron ${have:-?} is installed but the lock file wants $want: reinstalling GUI dependencies..."
        npm ci
    fi
fi

# Electron 45 has no postinstall: npm only unpacks the package and the binary
# is downloaded by node_modules/electron/install.js (npx install-electron), which
# also repairs an install that failed half way. path.txt is written last, so its
# absence means there is no usable binary.
if [ -z "${ELECTRON_OVERRIDE_DIST_PATH:-}" ] && [ ! -f "node_modules/electron/path.txt" ]; then
    log "Electron binary is missing: downloading it..."
    node node_modules/electron/install.js
fi

# Launch the GUI
log "Starting htotheizzo GUI..."

# macOS: replace this process with the Electron binary itself (issue #9).
# htotheizzo.app execs this script, so keeping one PID through the whole chain
# makes the Dock show a single htotheizzo icon. Going through npm would start
# Electron as a child process, which gets a second icon of its own.
# Do not set LSUIElement in the app bundle: it would hide that single icon.
# Keep the arguments in sync with the "start" and "dev" scripts in package.json.
# ELECTRON_OVERRIDE_DIST_PATH is resolved by npm's electron wrapper, so use that.
if [[ "$OSTYPE" == darwin* ]] && [ -z "${ELECTRON_OVERRIDE_DIST_PATH:-}" ] &&
    [ -f node_modules/electron/path.txt ]; then
    ELECTRON_BIN="$GUI_DIR/node_modules/electron/dist/$(< node_modules/electron/path.txt)"
    if [ -f "$ELECTRON_BIN" ] && [ -x "$ELECTRON_BIN" ]; then
        # The menu bar takes the app name from the running bundle's Info.plist,
        # not from productName in package.json. Every fresh install resets it.
        # Electron's ad-hoc signature does not cover that file.
        PLIST="${ELECTRON_BIN%/MacOS/*}/Info.plist"
        for key in CFBundleName CFBundleDisplayName; do
            if [ "$(plutil -extract "$key" raw "$PLIST" 2>/dev/null)" != "htotheizzo" ]; then
                plutil -replace "$key" -string htotheizzo "$PLIST" ||
                    log "Warning: could not set the app name in $PLIST"
            fi
        done
        if [ "${1:-}" = "--dev" ]; then
            exec "$ELECTRON_BIN" . --dev
        else
            exec "$ELECTRON_BIN" .
        fi
    fi
fi

# Other platforms, or no local Electron binary: let npm resolve it.
if [ "${1:-}" = "--dev" ]; then
    npm run dev
else
    npm start
fi