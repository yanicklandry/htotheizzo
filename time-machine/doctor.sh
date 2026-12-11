#!/usr/bin/env bash
# Time Machine doctor: checks your backup health and reports issues.
# Run as: bash doctor.sh   (no sudo needed for most checks)
# Exits 1 when there is at least one [fail]; htotheizzo.sh puts those lines in
# its end-of-run summary. A drive that is not plugged in is only [info].

set -uo pipefail

BACKUP_VOLUME="${TM_BACKUP_VOLUME:-/Volumes/Backup}"  # override is for tests
BACKUP_VOLUME="${BACKUP_VOLUME%/}"
WARN_FREE_GB=50      # warn if Backup volume has less than this free
WARN_DAYS_SINCE=7    # [fail] if last backup is older than this many days

# ── colours ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

pass() { echo -e "  ${GREEN}[pass]${NC} $*"; }
fail() { echo -e "  ${RED}[fail]${NC} $*"; ISSUES=$((ISSUES + 1)); }
warn() { echo -e "  ${YELLOW}[warn]${NC} $*"; WARNINGS=$((WARNINGS + 1)); }
info() { echo -e "  ${CYAN}[info]${NC} $*"; }

ISSUES=0
WARNINGS=0

echo -e "${BOLD}Time Machine Doctor${NC} — $(date '+%Y-%m-%d %H:%M')"
echo "────────────────────────────────────────────"

# ── 1. Drive mounted ─────────────────────────────────────────────────────────
echo -e "\n${BOLD}Drive${NC}"
if [[ -d "$BACKUP_VOLUME" ]]; then
    pass "Backup volume mounted at $BACKUP_VOLUME"
else
    info "Backup volume not found at $BACKUP_VOLUME (drive not plugged in?)"
fi

# ── 2. Disk space ────────────────────────────────────────────────────────────
echo -e "\n${BOLD}Disk space${NC}"
if [[ -d "$BACKUP_VOLUME" ]]; then
    DISK_INFO=$(df -g "$BACKUP_VOLUME" | tail -1)
    TOTAL_GB=$(echo "$DISK_INFO" | awk '{print $2}')
    USED_GB=$(echo  "$DISK_INFO" | awk '{print $3}')
    FREE_GB=$(echo  "$DISK_INFO" | awk '{print $4}')
    PCT=$(echo "$DISK_INFO" | awk '{print $5}')

    info "Total: ${TOTAL_GB}G  Used: ${USED_GB}G  Free: ${FREE_GB}G  ($PCT used)"

    if (( FREE_GB < WARN_FREE_GB )); then
        warn "Only ${FREE_GB}G free (threshold: ${WARN_FREE_GB}G). Consider deleting old snapshots."
    else
        pass "${FREE_GB}G free on backup volume."
    fi
fi

# ── 3. Time Machine destination ──────────────────────────────────────────────
echo -e "\n${BOLD}Time Machine destination${NC}"
TM_DEST=$(tmutil destinationinfo 2>/dev/null | grep "Mount Point" | awk -F': ' '{print $2}' || true)
# Captured: grep -q on a live pipe can fail under pipefail
TM_INFO=$(tmutil destinationinfo 2>&1 || true)
TM_NAMES=$(awk -F': ' '/^Name/ {print $2}' <<< "$TM_INFO")
if grep -q "No destinations configured" <<< "$TM_INFO"; then
    fail "No Time Machine destination configured. Run: sudo tmutil setdestination $BACKUP_VOLUME"
elif [[ -z "$TM_DEST" ]]; then
    # Nothing mounted: only a destination named like the backup volume is fine
    if grep -qxF "${BACKUP_VOLUME##*/}" <<< "$TM_NAMES"; then
        info "Destination: ${BACKUP_VOLUME##*/}"
    elif grep -qxF "Macintosh HD" <<< "$TM_NAMES"; then
        fail "Destination is local 'Macintosh HD' snapshot, not the external drive. Run: sudo tmutil setdestination $BACKUP_VOLUME"
    elif [[ -n "$TM_NAMES" ]]; then
        fail "Destination is '${TM_NAMES//$'\n'/, }', not $BACKUP_VOLUME"
    else
        info "Destination: unknown"
    fi
else
    # One line per mounted destination: any of them may be the backup volume
    if grep -qxF "$BACKUP_VOLUME" <<< "$TM_DEST"; then
        pass "Destination points to $BACKUP_VOLUME"
    elif [[ ! -d "$BACKUP_VOLUME" ]] && grep -qxF "${BACKUP_VOLUME##*/}" <<< "$TM_NAMES"; then
        info "Destination ${BACKUP_VOLUME##*/} is configured; its drive is not plugged in."
    else
        fail "Destination is '${TM_DEST//$'\n'/, }', not $BACKUP_VOLUME"
    fi
fi

# ── 4. Last backup date ──────────────────────────────────────────────────────
echo -e "\n${BOLD}Last backup${NC}"
BACKUPDB="$BACKUP_VOLUME/Backups.backupdb"
SNAP_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$'

# Snapshot names (YYYY-MM-DD-HHMMSS, APFS adds .backup) found in tmutil output,
# newest last. Any path component counts, so both layouts are understood.
snapshot_names() {
    tr '/' '\n' | sed 's/\.backup$//' | grep -E "$SNAP_RE" | sort
}

# Newest completed snapshot of this Mac according to tmutil, which reads the
# configured destination. Prints nothing when tmutil errors or has no answer
# (destination not mounted, no Full Disk Access).
tmutil_latest_snapshot() {
    local out name
    out=$(tmutil latestbackup 2>/dev/null) || out=""
    name=$(snapshot_names <<< "$out" | tail -1)
    if [[ -z "$name" ]]; then
        out=$(tmutil listbackups 2>/dev/null) || out=""
        name=$(snapshot_names <<< "$out" | tail -1)
    fi
    echo "$name"
}

# This Mac's folder in Backups.backupdb. A drive shared by several Macs has one
# folder each, and another Mac's newer backup must not hide this Mac's old one.
# Prints nothing when it can't be told (the caller then looks at every folder).
machine_folder() {
    local dir
    dir=$(tmutil machinedirectory 2>/dev/null) || dir=""
    dir="${dir%/}"
    # Only a folder of the checked volume counts: tmutil reports the destination
    if [[ -n "$dir" && "$(dirname "$dir")" == "$BACKUPDB" && -d "$dir" ]]; then
        echo "$dir"
        return 0
    fi
    dir=$(scutil --get ComputerName 2>/dev/null) || dir=""
    if [[ -n "$dir" && -d "$BACKUPDB/$dir" ]]; then
        echo "$BACKUPDB/$dir"
    fi
}

SNAP=""
MACHINE_DIR=""
CHECKABLE=1   # 0 when the last backup can't be told either way
if [[ -d "$BACKUP_VOLUME" ]]; then
    if [[ -d "$BACKUPDB" ]] && find "$BACKUPDB" -maxdepth 2 >/dev/null 2>&1; then
        MACHINE_DIR=$(machine_folder)
        if [[ -n "$MACHINE_DIR" ]]; then
            SNAP=$(find "$MACHINE_DIR" -maxdepth 1 -type d -name '????-??-??-??????' 2>/dev/null \
                | awk -F/ '{print $NF}' | sort | tail -1)
        else
            # Newest by snapshot name: sorting whole paths would pick the machine
            # folder that sorts last, even when its backups are the old ones
            SNAP=$(find "$BACKUPDB" -maxdepth 2 -type d -name '????-??-??-??????' \
                ! -name '*.inProgress' 2>/dev/null | awk -F/ '{print $NF}' | sort | tail -1)
            if [[ -n "$SNAP" ]] && (( $(find "$BACKUPDB" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l) > 1 )); then
                info "Could not tell which machine folder is this Mac's: using the newest backup of any Mac."
            fi
        fi
        # Snapshot folders named differently (an APFS .backup layout, say):
        # ask tmutil before calling the backup missing
        [[ -n "$SNAP" ]] || SNAP=$(tmutil_latest_snapshot)
    else
        # APFS backup volumes have no Backups.backupdb, and without Full Disk
        # Access it can't be read: ask tmutil, and if it can't tell either,
        # neither proves the backup is missing.
        SNAP=$(tmutil_latest_snapshot)
        [[ -n "$SNAP" ]] || CHECKABLE=0
    fi
fi

if [[ ! -d "$BACKUP_VOLUME" ]]; then
    info "Drive not plugged in: last backup not checked."
elif (( ! CHECKABLE )); then
    warn "Could not check the last backup: no readable Backups.backupdb on $BACKUP_VOLUME and tmutil gave no latest backup"
elif [[ -z "$SNAP" ]]; then
    fail "No completed backup found on $BACKUP_VOLUME${MACHINE_DIR:+ for this Mac}"
else
    SNAP_DATE="${SNAP:0:4}-${SNAP:5:2}-${SNAP:8:2}"
    TODAY=$(date +%Y-%m-%d)
    # Noon UTC on both sides gives whole days. Without a time, date fills in
    # the current one, and a second ticking between the two calls loses a day.
    DAYS=$(( ( $(date -ujf "%Y-%m-%d %H:%M:%S" "$TODAY 12:00:00" +%s) - $(date -ujf "%Y-%m-%d %H:%M:%S" "$SNAP_DATE 12:00:00" +%s) ) / 86400 ))

    if (( DAYS > WARN_DAYS_SINCE )); then
        fail "Last backup was $DAYS days ago ($SNAP_DATE). Connect your drive more often."
    else
        pass "Last backup: $SNAP_DATE ($DAYS days ago)"
    fi

    # check for stuck inProgress (this Mac's folder when known)
    if [[ -d "$BACKUPDB" ]]; then
        # Snapshots sit one level below this Mac's folder, two below Backups.backupdb
        STUCK_DEPTH=2; [[ -n "$MACHINE_DIR" ]] && STUCK_DEPTH=1
        STUCK=$(find "${MACHINE_DIR:-$BACKUPDB}" -maxdepth "$STUCK_DEPTH" -type d -name '*.inProgress' 2>/dev/null | head -1)
        if [[ -n "$STUCK" ]]; then
            warn "Stuck in-progress backup found: $(basename "$STUCK"). Delete it if it is old."
        fi
    fi
fi

# ── 5. Snapshots list ────────────────────────────────────────────────────────
echo -e "\n${BOLD}Snapshots on drive${NC}"
if [[ -d "$BACKUP_VOLUME/Backups.backupdb" ]]; then
    COUNT=$(find "$BACKUP_VOLUME/Backups.backupdb" -maxdepth 2 -type d -name '????-??-??-??????' \
        ! -name '*.inProgress' 2>/dev/null | wc -l | tr -d ' ')
    info "$COUNT completed snapshot(s) found"
    find "$BACKUP_VOLUME/Backups.backupdb" -maxdepth 2 -type d -name '????-??-??-??????' \
        2>/dev/null | sort | while read -r snap; do
        echo "         $(basename "$snap")"
    done
else
    info "No Backups.backupdb found on volume."
fi

# ── 6. Critical files check ──────────────────────────────────────────────────
echo -e "\n${BOLD}Critical local files${NC}"
check_path() {
    local label=$1 path=$2
    if [[ -e "$path" ]]; then
        pass "$label exists ($path)"
    else
        warn "$label not found ($path)"
    fi
}
check_path "SSH keys"   "$HOME/.ssh/id_rsa"
check_path "SSH keys"   "$HOME/.ssh/id_ed25519"
check_path "GPG keys"   "$HOME/.gnupg"
check_path ".gitconfig" "$HOME/.gitconfig"

# ── 7. Exclusions check ──────────────────────────────────────────────────────
echo -e "\n${BOLD}Recommended exclusions${NC}"
SHOULD_EXCLUDE=(
    "$HOME/.npm"
    "$HOME/.cache"
    "$HOME/.docker"
    "$HOME/Library/Caches"
    "$HOME/Library/Developer/Xcode/DerivedData"
    "$HOME/Library/Developer/CoreSimulator"
)
for path in "${SHOULD_EXCLUDE[@]}"; do
    if [[ ! -e "$path" ]]; then
        info "Not present (skipping): $path"
    elif tmutil isexcluded "$path" 2>/dev/null | grep -q '\[Excluded\]'; then
        pass "Excluded: $path"
    else
        warn "Not excluded: $path — run setup.sh to fix"
    fi
done

# ── summary ──────────────────────────────────────────────────────────────────
echo ""
echo "────────────────────────────────────────────"
if (( ISSUES == 0 && WARNINGS == 0 )) && [[ ! -d "$BACKUP_VOLUME" ]]; then
    echo -e "${CYAN}No issues found; drive not plugged in, so space and backups were not checked.${NC}"
elif (( ISSUES == 0 && WARNINGS == 0 )); then
    echo -e "${GREEN}All checks passed.${NC}"
elif (( ISSUES == 0 )); then
    echo -e "${YELLOW}${WARNINGS} warning(s), no critical issues.${NC}"
else
    echo -e "${RED}${ISSUES} issue(s), ${WARNINGS} warning(s). Review above.${NC}"
fi
echo ""

exit $(( ISSUES > 0 ? 1 : 0 ))
