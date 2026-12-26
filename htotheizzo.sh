#!/bin/bash

set -euo pipefail

# Non-interactive mode for all package managers (no confirmation prompts)
export HOMEBREW_NO_INTERACTIVE=1
export DEBIAN_FRONTEND=noninteractive
export HOMEBREW_CLEANUP_MAX_AGE_DAYS=30   # default is 120

THISUSER=$(who am i | awk '{print $1}')
# `who am i` prints nothing without a terminal (launchd, cron, GUI)
THISUSER="${THISUSER:-$(id -un)}"

# Unattended mode (--unattended, used by the launchd agent): never prompt.
# Steps that need sudo are skipped unless credentials are already available.
UNATTENDED="${UNATTENDED:-}"
SUDO_SKIPPED_COUNT=0

# Offline run: set by check_network when an unattended run finds no network.
# Steps that download (updates, upgrades, self-updates) are then skipped;
# local cleanup, health checks and the summary still run. Interactive runs
# only warn and go on.
OFFLINE_RUN=0

# 1 once a brew upgrade stopped part-way (time limit or Ctrl-C): that run
# skips brew cleanup and the cache prune (even a plain brew cleanup deletes
# the partial *.incomplete downloads), so the next run resumes the downloads
# instead of starting over and timing out at the same point. After
# BREW_STOPPED_RUNS_MAX such runs in a row it cleans up anyway, so the cache
# cannot grow forever.
BREW_UPGRADE_TIMED_OUT=0
BREW_STOPPED_RUNS_MAX=7

# Time limits (seconds) for the Homebrew upgrade steps, so a stalled download
# cannot hang the run. Override with HTOTHEIZZO_BREW_CASK_TIMEOUT and
# HTOTHEIZZO_BREW_FORMULA_TIMEOUT.
BREW_CASK_TIMEOUT_DEFAULT=1800
BREW_FORMULA_TIMEOUT_DEFAULT=1800
# Same for brew bundle install (HTOTHEIZZO_BREW_BUNDLE_TIMEOUT) and for the
# read-only "outdated" listings: brew outdated, npm outdated in the size
# estimate (HTOTHEIZZO_OUTDATED_TIMEOUT)
# A first Brewfile install (Xcode from mas, big pkg casks) can take more than
# an hour, and mas downloads do not resume: a long limit for it
BREW_BUNDLE_TIMEOUT_DEFAULT=7200
OUTDATED_TIMEOUT_DEFAULT=300

# Scoped passwordless sudo for unattended runs (--install-sudoers).
# Exact command lines (absolute path + exact arguments) the daily agent may run
# as root without a password. Every entry must be a root-owned system binary
# that runs no user-controllable code: no shell, no wildcard, no editable
# script (never htotheizzo itself). xcodebuild (runs the selected, possibly
# user-owned Xcode) and periodic (runs scripts from possibly user-writable
# dirs) are deliberately absent. Changing this list changes the probe token,
# so users must re-run --install-sudoers.
SUDOERS_ALLOWED_CMDS=(
  "/usr/sbin/diskutil verifyVolume /"
  "/usr/sbin/purge"
  "/usr/libexec/locate.updatedb"
  "/usr/bin/dscacheutil -flushcache"
  "/usr/bin/killall -HUP mDNSResponder"
)
SUDOERS_DEFAULT_FILE="/etc/sudoers.d/htotheizzo"
# Override only for tests (existence checks); install/uninstall refuse it
# unless HTOTHEIZZO_TEST=1.
SUDOERS_FILE="${HTOTHEIZZO_SUDOERS_FILE:-$SUDOERS_DEFAULT_FILE}"
SUDOERS_ACTIVE=0
PENDING_OS_UPDATES=0

# Mock mode - if set, commands will be logged but not executed
MOCK_MODE="${MOCK_MODE:-}"

# Verbose mode - if set, package manager output streams live instead of being captured
VERBOSE_MODE="${VERBOSE_MODE:-}"

# Error tracking array
declare -a ERROR_LOG=()

log() {
    local message="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$message" >&2

    # Also write to log file if logging is enabled
    if [[ -n "${LOG_FILE:-}" ]] && [[ -z "${skip_file_logging:-}" ]]; then
        echo "$message" >> "$LOG_FILE" 2>/dev/null || true
    fi

    # Track warnings and errors
    if [[ "$1" == Warning:* ]] || [[ "$1" == Error:* ]]; then
        ERROR_LOG+=("$1")
    fi
}

# Display error summary at the end
show_error_summary() {
    local error_count=${#ERROR_LOG[@]}

    if [[ $error_count -eq 0 ]]; then
        echo ""
        echo "════════════════════════════════════════════════════════════════"
        log "✓ All updates completed successfully with no errors!"
        echo "════════════════════════════════════════════════════════════════"
        echo ""
    else
        echo ""
        echo "════════════════════════════════════════════════════════════════"
        log "⚠ Updates completed with $error_count warning(s)/error(s):"
        echo "════════════════════════════════════════════════════════════════"

        local counter=1
        for error in "${ERROR_LOG[@]}"; do
            echo "  $counter. $error" >&2
            ((counter++))
        done

        echo "════════════════════════════════════════════════════════════════"
        echo ""
    fi
}

# --- Mock mode -------------------------------------------------------------
# MOCK_MODE (--mock, --dry-run) must never change anything on the machine.
# Every command that installs, upgrades, deletes, cleans, restarts, opens an
# app or writes a setting goes through mutate (argv form), maybe_run (string
# form), run_with_fallback or _run_cleanup. Under MOCK_MODE they log
# "[MOCK] Would run: ..." and return 0 without running anything. Read-only
# probes (--version, brew outdated, docker info, ...) are called directly.
# With MOCK_MODE off, mutate "$@" runs exactly the same command as before.

# Log a [MOCK] line. Inside $(... 2>&1) captures it still reaches the
# terminal through fd 7 (the run's stderr, opened by update() in mock mode).
_mock_log() {
    if { true >&7; } 2>/dev/null; then
        log "[MOCK] $1" 2>&7
    else
        log "[MOCK] $1"
    fi
}

# Run a command that changes state, or only log it in mock mode
mutate() {
    if [[ -n "${MOCK_MODE:-}" ]]; then
        _mock_log "Would run: $*"
        return 0
    fi
    "$@"
}

# Same as mutate, for a command given as one string (evaluated)
maybe_run() {
    local cmd="$1"
    if [[ -n "${MOCK_MODE:-}" ]]; then
        _mock_log "Would run: $cmd"
        return 0
    else
        eval "$cmd"
    fi
}

# Emit a structured progress event for the GUI; fall back to a log line in terminal
progress() {
  if [ -t 1 ]; then
    log "==> $1"
  else
    echo "PROGRESS:$1"
  fi
}

# Keep sudo credentials alive in background for the duration of the script
keep_sudo_alive() {
  ( while kill -0 $$ 2>/dev/null; do sudo -v 2>/dev/null; sleep 240; done ) &
  local keepalive_pid=$!
  disown "$keepalive_pid" 2>/dev/null || true
  trap "kill $keepalive_pid 2>/dev/null || true" EXIT INT TERM
}

# Standardized error handling helper
run_with_fallback() {
  local cmd="$1"
  local description="$2"
  local silent="${3:-false}"

  # Every caller passes a command that changes state
  if [[ -n "${MOCK_MODE:-}" ]]; then
    _mock_log "Would run: $cmd"
    return 0
  fi

  if [[ "$silent" == "true" ]]; then
    if ! eval "$cmd" >/dev/null 2>&1; then
      log "Warning: $description failed"
      return 1
    fi
  else
    if ! eval "$cmd"; then
      log "Warning: $description failed"
      return 1
    fi
  fi
  return 0
}

log "Running as $THISUSER."

help() {
  echo "htotheizzo - a comprehensive system update automation script"
  echo ""
  echo "Usage: htotheizzo [OPTIONS]"
  echo ""
  echo "Options:"
  echo "  --help, -h          Show this help message"
  echo "  --mock, --dry-run   Run in mock mode (no actual operations)"
  echo "  --verbose, -v       Stream full package manager output live"
  echo "  --install-cron      Show how to install htotheizzo as a cron job"
  echo "  --install-launchd   Run daily via a launchd agent (macOS; catches up after sleep)"
  echo "  --uninstall-launchd Remove the launchd agent"
  echo "  --status            Show the launchd agent, sudo rule and recent runs"
  echo "  --unattended        Never prompt; skip steps that need sudo (used by the agent),"
  echo "                      and skip downloads when the network check fails"
  echo "  --install-sudoers   Let the unattended run do routine root maintenance without a password (macOS)"
  echo "  --uninstall-sudoers Remove that sudo rule"
  echo "  --create-snapshot   Create system snapshot before updates"
  echo ""
  echo "Environment Variables:"
  echo "  skip_<name>=1       Skip a specific package manager or feature"
  echo "  only_<name>=1       Run only the specified section(s); skip everything else"
  echo "  Examples: skip_brew=1  skip_sparkle=1  only_sparkle=1  only_brew=1 only_npm=1"
  echo "  force_weekly_cache_clean=1   Run the weekly Python/JS cache clean now"
  echo "  skip_antares_fda=1           Don't check antares' health app Full Disk Access grant"
  echo "  skip_brew_doctor=1           Don't run brew doctor after the Homebrew update"
  echo "  force_antares_reinstall=1    Reinstall antares watchers even if their definitions did not change"
  echo "  spotlight_rebuild=1          Rebuild the Spotlight index this run (off by default)"
  echo "  WEEKLY_CACHE_CLEAN_DAYS=N    Days between weekly cache cleans (default 7)"
  echo "  HTOTHEIZZO_BREW_CASK_TIMEOUT=S     Seconds brew upgrade --cask --greedy may take (default $BREW_CASK_TIMEOUT_DEFAULT)"
  echo "  HTOTHEIZZO_BREW_FORMULA_TIMEOUT=S  Seconds brew upgrade (formulae) may take (default $BREW_FORMULA_TIMEOUT_DEFAULT)"
  echo "  HTOTHEIZZO_BREW_BUNDLE_TIMEOUT=S   Seconds brew bundle install may take (default $BREW_BUNDLE_TIMEOUT_DEFAULT)"
  echo "  HTOTHEIZZO_OUTDATED_TIMEOUT=S      Seconds brew/npm outdated may take (default $OUTDATED_TIMEOUT_DEFAULT)"
  echo "                               On timeout: a warning, then the run goes on"
  echo "  HTOTHEIZZO_HOUR=H HTOTHEIZZO_MINUTE=M   Daily time for --install-launchd (default 02:00)"
  echo ""
  echo "Features:"
  echo "  - Updates 60+ package managers and tools"
  echo "  - System health checks (disk space, network, uptime)"
  echo "  - File logging with rotation"
  echo "  - Desktop notifications"
  echo "  - Browser cache cleanup"
  echo "  - Maintenance tasks (macOS/Linux)"
  echo ""
  echo "For more info: https://github.com/yanicklandry/htotheizzo"
}

# Returns true if any exported only_* variable is set to a non-empty value.
# Loops over exported names (compgen -e) in this shell: the old
# `env | grep -q` could return false under pipefail when grep quit early and
# env died of SIGPIPE, and then an only_ run would run every section.
# Exported only, like env: locals such as only_var below never count.
_only_mode_active() {
  local name
  for name in $(compgen -e); do
    case "$name" in
      only_*) [[ "$name" =~ ^only_[a-z0-9_]+$ && -n "${!name}" ]] && return 0 ;;
    esac
  done
  return 1
}

# Returns 0 (run) or 1 (skip) for a named section/tool, respecting skip_ and only_ vars.
# In only_ mode, only sections with only_<name>=1 are run; others are silently skipped.
should_run() {
  local name="${1//-/_}"
  local skip_var="skip_${name}"
  local only_var="only_${name}"
  [[ -n "${!skip_var:-}" ]] && return 1
  _only_mode_active && [[ -z "${!only_var:-}" ]] && return 1
  return 0
}

command_exists() {
  local cmd="$1"
  # Normalize variable name by replacing hyphens with underscores
  local normalized_cmd="${cmd//-/_}"
  local varname="skip_${normalized_cmd}"
  local skip_var="${!varname:-}"

  if [[ -n "${skip_var}" ]]; then
    log "Skipped $cmd"
    return 1
  fi

  # In only_ mode, silently skip any tool not listed in only_<cmd>=1
  if _only_mode_active; then
    local only_var="only_${normalized_cmd}"
    [[ -z "${!only_var:-}" ]] && return 1
  fi

  if ! command -v "$cmd" >/dev/null 2>&1; then
    return 1
  fi

  return 0
}

# System Health Checks

check_disk_space() {
  if [[ -n "${skip_disk_check:-}" ]]; then
    log "Skipped disk_check"
    return 0
  fi

  log "Checking disk space..."

  # Get disk usage percentage for the primary data volume
  local disk_used
  if [[ "$OSTYPE" == "darwin"* ]]; then
    # On macOS APFS, / is a small read-only system volume; real data lives on /System/Volumes/Data
    local data_vol="/System/Volumes/Data"
    [[ -d "$data_vol" ]] || data_vol="/"
    disk_used=$(df -h "$data_vol" | awk 'NR==2 {print $5}' | sed 's/%//')
  else
    disk_used=$(df -h / | awk 'NR==2 {print $5}' | sed 's/%//')
  fi

  if [[ -n "$disk_used" ]]; then
    local disk_free=$((100 - disk_used))
    log "Disk usage: ${disk_used}% used, ${disk_free}% free"

    if [[ $disk_used -gt 85 ]]; then
      log "Warning: Disk space is low (${disk_used}% used, ${disk_free}% free). Recommended to keep at least 15-20% free for optimal performance."
    else
      log "Disk space is healthy (${disk_free}% free)"
    fi
  else
    log "Warning: Could not determine disk space"
  fi
}

# True if any probe reaches the internet. Each probe is short and bounded
# (worst case, all failing: about 2 x 3s + 3 x 8s):
#   - ping by IP, so slow DNS cannot fail it. macOS ping -W is in
#     milliseconds (-W 5 gave up after 5 ms); -t is its timeout in seconds.
#   - HTTPS to hosts reachable from mainland China too (Google is blocked
#     there), with time for a slow DNS answer, then to an IP address (no DNS
#     at all) for networks that block ping and have very slow DNS.
_network_reachable() {
  local -a ping_limit=(-W 3)
  if [[ "$OSTYPE" == "darwin"* ]]; then ping_limit=(-t 3); fi
  local ip url
  for ip in 1.1.1.1 8.8.8.8; do
    if ping -c 1 "${ping_limit[@]}" "$ip" >/dev/null 2>&1; then return 0; fi
  done
  if command -v curl >/dev/null 2>&1; then
    for url in https://captive.apple.com/hotspot-detect.html https://github.com https://1.1.1.1; do
      if curl -fsS --connect-timeout 5 --max-time 8 -o /dev/null "$url" >/dev/null 2>&1; then return 0; fi
    done
  fi
  return 1
}

check_network() {
  if [[ -n "${skip_network_check:-}" ]]; then
    log "Skipped network_check"
    return 0
  fi

  log "Checking network connectivity..."

  if _network_reachable; then
    log "Network connectivity: OK"

    # Check for metered connections on macOS
    if [[ "$OSTYPE" == "darwin"* ]] && command -v networksetup >/dev/null 2>&1; then
      # Note: macOS doesn't have built-in metered connection detection via CLI
      # This is informational only
      log "Note: Large updates may consume significant bandwidth"
    fi
  elif [[ -n "$UNATTENDED" ]]; then
    # Nobody is there to retry: skip the downloads instead of letting each
    # one stall, and keep the local work. Said once, in the summary.
    OFFLINE_RUN=1
    export HOMEBREW_NO_AUTO_UPDATE=1
    log "Warning: Network check failed, so this unattended run skips every download (updates, upgrades, self-updates) and does only local cleanup and health checks"
  else
    log "Warning: Network connectivity check failed. Updates may fail without internet connection."
  fi
}

# In an offline run, log that a download step is skipped and return 0;
# otherwise return 1 so the caller runs the step.
offline_skip() {  # what
  (( OFFLINE_RUN == 1 )) || return 1
  log "Skipped (offline): $1"
}

check_uptime() {
  if [[ -n "${skip_uptime_check:-}" ]]; then
    log "Skipped uptime_check"
    return 0
  fi

  log "Checking system uptime..."

  # Parse uptime command
  if command -v uptime >/dev/null 2>&1; then
    local uptime_output
    uptime_output=$(uptime)
    log "System uptime: $uptime_output"

    # Extract uptime days if available
    if [[ "$uptime_output" =~ ([0-9]+)\ day ]]; then
      local uptime_days="${BASH_REMATCH[1]}"
      if [[ $uptime_days -gt 30 ]]; then
        log "Warning: System has been running for ${uptime_days} days. Consider rebooting to apply kernel updates and free memory."
      fi
    fi
  else
    log "Warning: Could not check system uptime"
  fi
}


check_battery() {
  if [[ "$OSTYPE" != "darwin"* ]]; then return 0; fi
  if [[ -n "${skip_battery_check:-}" ]]; then
    log "Skipped battery_check"
    return 0
  fi

  # Check if on battery power
  local power_source
  power_source=$(pmset -g batt 2>/dev/null | head -1 || echo "")

  if echo "$power_source" | grep -q "Battery Power"; then
    local battery_pct
    battery_pct=$(pmset -g batt 2>/dev/null | grep -oE '[0-9]+%' | head -1 | tr -d '%' || echo "100")
    log "Warning: Running on battery power (${battery_pct}%). Plug in power for long-running updates."
    if [[ "${battery_pct:-100}" -lt 20 ]]; then
      log "Warning: Battery is critically low (${battery_pct}%). Updates may be interrupted."
    fi
  else
    log "Power source: AC / external power"
  fi
}

# Logging and Notifications

setup_file_logging() {
  if [[ -n "${skip_file_logging:-}" ]]; then
    log "Skipped file_logging"
    return 0
  fi
  # Rotation moves and deletes old logs, and --status reads them
  if [[ -n "${MOCK_MODE:-}" ]]; then
    _mock_log "Would log to ${LOG_FILE:-${HOME}/logs/htotheizzo.log} (file logging and rotation are off in mock mode)"
    return 0
  fi

  # Set default log file location
  local log_dir="${HOME}/logs"
  export LOG_FILE="${LOG_FILE:-${log_dir}/htotheizzo.log}"

  # Create log directory if it doesn't exist
  if [[ ! -d "$log_dir" ]]; then
    mkdir -p "$log_dir" || {
      log "Warning: Could not create log directory $log_dir"
      return 1
    }
  fi

  # Rotate logs before starting
  rotate_logs

  log "Logging to: $LOG_FILE"

  # Note: File logging is handled by appending to LOG_FILE in the log() function
  # We don't use exec with tee as it can cause hanging issues
}

rotate_logs() {
  local log_dir="${HOME}/logs"
  local log_file="$log_dir/htotheizzo.log"
  local max_logs=10

  # Only rotate if log file exists and has content
  if [[ -f "$log_file" && -s "$log_file" ]]; then
    # Shift existing logs
    for ((i=max_logs-1; i>=1; i--)); do
      if [[ -f "$log_file.$i" ]]; then
        mv "$log_file.$i" "$log_file.$((i+1))" 2>/dev/null || true
      fi
      # Compress old logs (keep last 3 uncompressed)
      if [[ $i -gt 3 && -f "$log_file.$((i+1))" && ! -f "$log_file.$((i+1)).gz" ]]; then
        gzip "$log_file.$((i+1))" 2>/dev/null || true
      fi
    done

    # Move current log to .1
    mv "$log_file" "$log_file.1" 2>/dev/null || true

    # Remove logs beyond max_logs
    for ((i=max_logs+1; i<=max_logs+5; i++)); do
      rm -f "$log_file.$i" "$log_file.$i.gz" 2>/dev/null || true
    done
  fi
}

send_notification() {
  if [[ -n "${skip_notifications:-}" ]]; then
    return 0
  fi

  local title="$1"
  local message="$2"
  local notification_sent=false

  if [[ -n "${MOCK_MODE:-}" ]]; then
    _mock_log "Would send notification: $title - $message"
    return 0
  fi

  # macOS notifications
  if [[ "$OSTYPE" == "darwin"* ]] && command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"$message\" with title \"$title\"" 2>/dev/null && notification_sent=true
  fi

  # Linux notifications
  if [[ "$OSTYPE" == "linux-gnu" ]] && command -v notify-send >/dev/null 2>&1; then
    notify-send "$title" "$message" 2>/dev/null && notification_sent=true
  fi

  # Only log if notification was actually sent
  if [[ "$notification_sent" == "true" ]]; then
    log "Notification sent: $title - $message"
  fi
}

# New Update Functions

update_appimage() {
  if command_exists appimage || [[ -n "${skip_appimage:-}" ]]; then
    if [[ -n "${skip_appimage:-}" ]]; then
      log "Skipped appimage"
      return 0
    fi

    log "Checking for AppImage updates..."

    # Common AppImage locations
    local appimage_dirs=("$HOME/.local/bin" "$HOME/Applications" "$HOME/bin")
    local found_appimages=false

    for dir in "${appimage_dirs[@]}"; do
      if [[ -d "$dir" ]]; then
        # Find AppImage files
        local appimages
        appimages=$(find "$dir" -maxdepth 1 -name "*.AppImage" -type f 2>/dev/null || echo "")

        if [[ -n "$appimages" ]]; then
          found_appimages=true
          log "Found AppImages in $dir:"
          echo "$appimages" | while read -r appimage; do
            log "  - $(basename "$appimage")"
          done
        fi
      fi
    done

    if [[ "$found_appimages" == "true" ]]; then
      # Check if AppImageUpdate is available
      if command -v appimageupdatetool >/dev/null 2>&1; then
        log "AppImageUpdate tool is available for manual updates"
        log "Run: appimageupdatetool <AppImage-file>"
      elif command -v AppImageUpdate >/dev/null 2>&1; then
        log "AppImageUpdate is available for manual updates"
      else
        log "Note: AppImages found but no update tool installed"
        log "Install AppImageUpdate from: https://github.com/AppImage/AppImageUpdate"
      fi
    else
      log "No AppImages found in common locations"
    fi
  fi
}

clean_browser_caches() {
  if [[ -n "${skip_browser_cache:-}" ]]; then
    log "Skipped browser_cache"
    return 0
  fi

  log "Cleaning browser caches..."

  local cleaned_browsers=()

  # Firefox cache cleanup
  if [[ "$OSTYPE" == "darwin"* ]]; then
    local firefox_cache="$HOME/Library/Caches/Firefox"
  else
    local firefox_cache="$HOME/.cache/mozilla/firefox"
  fi

  if [[ -d "$firefox_cache" ]]; then
    log "Cleaning Firefox cache..."
    # 5 minutes max. -prune: don't walk into a cache2 dir that rm -rf removes anyway.
    _run_cleanup "Firefox cache cleanup" 300 \
      find "$firefox_cache" \( -name "*.tmp" -o -name "*.cache" -o \( -name "cache2" -type d -prune \) \) -exec rm -rf {} +

    cleaned_browsers+=("Firefox")
  fi

  # Chrome cache cleanup
  if [[ "$OSTYPE" == "darwin"* ]]; then
    local chrome_cache="$HOME/Library/Caches/Google/Chrome"
  else
    local chrome_cache="$HOME/.cache/google-chrome"
  fi

  if [[ -d "$chrome_cache" ]]; then
    log "Cleaning Chrome cache..."

    # Clean cache files only. -prune: don't walk into a Cache dir that rm -rf
    # removes anyway (a running Chrome churns files in it mid-walk).
    _run_cleanup "Chrome cache cleanup" 300 \
      find "$chrome_cache" \( -name "*.tmp" -o -name "*.cache" -o \( -name "Cache" -type d -prune \) \) -exec rm -rf {} +

    cleaned_browsers+=("Chrome")
  fi

  # Safari cache cleanup (macOS only)
  if [[ "$OSTYPE" == "darwin"* ]]; then
    local safari_cache="$HOME/Library/Caches/com.apple.Safari"

    if [[ -d "$safari_cache" ]]; then
      log "Cleaning Safari cache..."

      # Safari's cache is TCC-protected: background runs get "Operation not permitted"
      _run_cleanup "Safari cache cleanup" 300 \
        find "$safari_cache" \( -name "*.tmp" -o -name "*.cache" -o -name "Cache.db*" \) -exec rm -f {} +

      cleaned_browsers+=("Safari")
    fi
  fi

  if [[ ${#cleaned_browsers[@]} -gt 0 ]]; then
    log "Browser caches cleaned: ${cleaned_browsers[*]}"
  else
    log "No browser caches found to clean"
  fi
}

# Print the human-readable size of a path, or "0" if it does not exist.
# du exits 1 when some subfolders can't be read (e.g. TCC-protected folders
# under the launchd agent) but still prints the total, so keep that total
# instead of reporting "unknown".
_path_size() {
  [[ -e "$1" ]] || { echo "0"; return 0; }
  local out
  out=$(du -sh "$1" 2>/dev/null) || true
  out="${out%%$'\t'*}"
  out="${out#"${out%%[![:space:]]*}"}"   # macOS du left-pads the size
  echo "${out:-unknown}"
}

# Stop a process and every process it started: TERM first, KILL for whatever
# is still there 5s later. Each process is paused (STOP) before its children
# are listed, so none can start a new one that the list would miss.
_kill_tree() {  # pid
  local -a queue=("$1") all=()
  local p child i alive
  while (( ${#queue[@]} > 0 )); do
    p="${queue[0]}"
    queue=("${queue[@]:1}")
    # Not allowed to pause it (another user's process): still walk its children
    kill -STOP "$p" 2>/dev/null || true
    all+=("$p")
    while IFS= read -r child; do
      [[ -n "$child" ]] && queue+=("$child")
    done < <(pgrep -P "$p" 2>/dev/null || true)
  done
  (( ${#all[@]} > 0 )) || return 0
  kill -TERM "${all[@]}" 2>/dev/null || true
  kill -CONT "${all[@]}" 2>/dev/null || true
  for i in 1 2 3 4 5; do
    alive=0
    for p in "${all[@]}"; do
      if kill -0 "$p" 2>/dev/null; then alive=1; fi
    done
    (( alive == 1 )) || return 0
    sleep 1
  done
  for p in "${all[@]}"; do
    if kill -0 "$p" 2>/dev/null; then kill -9 "$p" 2>/dev/null || true; fi
  done
}

# Run a command under a time limit (whole seconds). Returns the command's own
# status, or 124 when the limit was reached; the command and everything it
# started are then stopped, so nothing it left behind keeps a $(...) capture
# waiting. Prefers gtimeout/timeout (both stop the command's descendants too,
# and KILL 30s after TERM); without either, a bash loop does the same job.
# A caller that sets _limit_foreground=1 (someone at the terminal) keeps the
# command in the terminal's process group, so Ctrl-C and password prompts
# work; only the command itself is then timed out (its children may live on,
# so capture its output into a file, not $(...)), and without a timeout tool
# there is no limit (the person there can stop it).
# Usage: _run_with_limit <seconds> <command> [args...]
_run_with_limit() {
  local limit="$1" rc=0 start=$SECONDS fg="${_limit_foreground:-}"
  shift
  local -a opts=(-k 30)
  if [[ -n "$fg" ]]; then opts=(--foreground -k 30); fi
  if command -v gtimeout >/dev/null 2>&1; then
    gtimeout "${opts[@]}" "$limit" "$@" || rc=$?
  elif command -v timeout >/dev/null 2>&1; then
    timeout "${opts[@]}" "$limit" "$@" || rc=$?
  elif [[ -n "$fg" ]]; then
    "$@" || rc=$?
  else
    "$@" &
    local pid=$!
    while kill -0 "$pid" 2>/dev/null && (( SECONDS - start < limit )); do
      sleep 1
    done
    if kill -0 "$pid" 2>/dev/null; then
      _kill_tree "$pid"
      wait "$pid" 2>/dev/null || true
      rc=124
    else
      wait "$pid" || rc=$?
    fi
  fi
  # A command that ignored TERM and needed the KILL exits 137, not 124
  if (( rc == 137 && SECONDS - start >= limit )); then rc=124; fi
  return "$rc"
}

# Run a cleanup command under a time limit and report what really happened.
# Instead of one "timed out or failed" warning, this tells apart:
#   - a real timeout (exit 124)
#   - folders macOS won't let this process open ("Operation not permitted",
#     normal for ~/Library/Caches under the launchd agent: TCC). Logged as
#     info, not a warning: there is nothing to fix without Full Disk Access.
#   - files that vanished mid-walk (app still running and churning its cache)
#   - any other error, logged with its first lines of stderr
# Always returns 0; problems are reported via log.
# Usage: _run_cleanup <label> <seconds> <command> [args...]
_run_cleanup() {
  local label="$1" limit="$2"
  shift 2
  # Every caller passes a deleting command
  if [[ -n "${MOCK_MODE:-}" ]]; then
    _mock_log "Would run ($label): $*"
    return 0
  fi
  local errfile rc=0
  errfile=$(mktemp "${TMPDIR:-/tmp}/htotheizzo-cleanup.XXXXXX") || errfile=/dev/null

  _run_with_limit "$limit" "$@" 2>"$errfile" || rc=$?

  if (( rc == 124 )); then
    log "Warning: $label timed out after ${limit}s"
  elif (( rc != 0 )); then
    local benign='Operation not permitted|Permission denied|No such file or directory'
    local denied vanished other names=""
    denied=$(grep -cE 'Operation not permitted|Permission denied' "$errfile" || true)
    vanished=$(grep -c 'No such file or directory' "$errfile" || true)
    other=$(grep -vE "$benign" "$errfile" | head -3 | tr '\n' ';' || true)

    if [[ -n "$other" ]]; then
      log "Warning: $label failed (exit $rc): ${other%;}"
    elif (( denied == 0 && vanished == 0 )); then
      log "Warning: $label failed (exit $rc)"
    fi
    if (( denied > 0 )); then
      local path
      while IFS= read -r path; do
        names+="${names:+, }${path##*/}"
      done < <(sed -nE 's/^[^:]+: (.*): (Operation not permitted|Permission denied)$/\1/p' "$errfile" | head -3)
      log "$label: skipped $denied protected item(s) macOS won't let this process open${names:+ ($names...)}"
    fi
    if (( vanished > 0 )); then
      log "$label: $vanished file(s) vanished during cleanup (app still running?)"
    fi
  fi

  [[ "$errfile" == /dev/null ]] || rm -f "$errfile"
  return 0
}

# True if a tool is installed and not disabled via skip_<tool>. Unlike
# command_exists, ignores only_ mode: the dev_caches section gate decides that.
_dev_tool_present() {
  local varname="skip_${1//-/_}"
  [[ -z "${!varname:-}" ]] && command -v "$1" >/dev/null 2>&1
}

# Daily/weekly schedule for caches of heavily used package managers (Python:
# pip, pipenv, uv; JS: npm, yarn, pnpm, bun). Wiping these forces every install
# to re-download, so they get a light daily pass (prune/verify, where the tool
# has one) and a full clean only once every WEEKLY_CACHE_CLEAN_DAYS days.
# Everything else keeps being cleaned on every run.
CACHE_STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/htotheizzo"
WEEKLY_CACHE_STAMP="$CACHE_STATE_DIR/last_weekly_cache_clean"
# Runs in a row whose brew upgrade stopped part-way (see BREW_UPGRADE_TIMED_OUT)
BREW_STOPPED_RUNS_FILE="$CACHE_STATE_DIR/brew_stopped_runs"

_brew_stopped_runs() {
  local n
  n=$(cat "$BREW_STOPPED_RUNS_FILE" 2>/dev/null || true)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  echo "$n"
}

# Sets the count of stopped runs in a row; 0 removes the file. A mock run
# writes nothing.
_brew_stopped_runs_set() {  # count
  [[ -z "${MOCK_MODE:-}" ]] || return 0
  if [[ "$1" -eq 0 ]]; then
    rm -f "$BREW_STOPPED_RUNS_FILE" 2>/dev/null || true
  else
    { mkdir -p "$CACHE_STATE_DIR" && echo "$1" > "$BREW_STOPPED_RUNS_FILE"; } 2>/dev/null || true
  fi
}
WEEKLY_CACHE_CLEAN_DAYS="${WEEKLY_CACHE_CLEAN_DAYS:-7}"
WEEKLY_CACHE_CLEAN_DUE=""

init_cache_schedule() {
  if [[ -n "${force_weekly_cache_clean:-}" ]]; then
    WEEKLY_CACHE_CLEAN_DUE=1
    log "Weekly cache clean forced (force_weekly_cache_clean=1)"
    return 0
  fi
  if [[ ! -f "$WEEKLY_CACHE_STAMP" ]]; then
    WEEKLY_CACHE_CLEAN_DUE=1
    log "Weekly cache clean due (no previous run recorded)"
    return 0
  fi
  local last now age_days
  last=$(cat "$WEEKLY_CACHE_STAMP" 2>/dev/null || echo "")
  if [[ ! "$last" =~ ^[0-9]+$ ]]; then
    WEEKLY_CACHE_CLEAN_DUE=1
    log "Weekly cache clean due (unreadable record in $WEEKLY_CACHE_STAMP)"
    return 0
  fi
  now=$(date +%s)
  # Round to the nearest day so a daily run a few hours earlier than last
  # week's still counts as 7 days, instead of slipping the clean to day 8.
  age_days=$(( (now - last + 43200) / 86400 ))
  if (( age_days >= WEEKLY_CACHE_CLEAN_DAYS )); then
    WEEKLY_CACHE_CLEAN_DUE=1
    log "Weekly cache clean due (last one ${age_days} day(s) ago)"
  else
    log "Weekly cache clean not due (last one ${age_days} day(s) ago, next in $((WEEKLY_CACHE_CLEAN_DAYS - age_days)) day(s)): Python/JS caches get the daily pass only"
  fi
}

weekly_cache_clean_due() {
  [[ -n "$WEEKLY_CACHE_CLEAN_DUE" ]]
}

# Record the weekly clean. Not in only_ mode: a partial run did not clean
# every heavy cache, so the next full run should still do it.
mark_weekly_cache_clean_done() {
  weekly_cache_clean_due || return 0
  _only_mode_active && return 0
  if [[ -n "$MOCK_MODE" ]]; then
    log "[MOCK] Would record weekly cache clean in $WEEKLY_CACHE_STAMP"
    return 0
  fi
  if mkdir -p "$CACHE_STATE_DIR" && date +%s > "$WEEKLY_CACHE_STAMP"; then
    log "Weekly cache clean recorded; next one in $WEEKLY_CACHE_CLEAN_DAYS day(s)"
  else
    log "Warning: could not record weekly cache clean in $WEEKLY_CACHE_STAMP"
  fi
}

# Run `uv cache <action>` without blocking on the cache lock. uv otherwise waits
# up to 300s while another uv process (e.g. a uvx MCP server) holds it.
_uv_cache() {
  local action="$1" out
  if [[ -n "$MOCK_MODE" ]]; then
    log "[MOCK] Would run: uv cache $action"
    return 0
  fi
  if ! out=$(UV_LOCK_TIMEOUT=1 uv cache "$action" 2>&1); then
    if [[ "$out" == *"waiting for lock"* ]]; then
      log "Skipping uv cache $action: cache is in use by another uv process"
    else
      log "Warning: uv cache $action failed: $out"
    fi
  elif [[ -n "$out" ]]; then
    log "$out"
  fi
  return 0
}

# Clear developer caches that their tools rebuild on demand.
# Deliberately does NOT touch installed runtimes (nvm Node versions, pyenv
# Python versions) or ~/.m2 (may hold locally installed, non-downloadable
# artifacts). Skip with skip_dev_caches=1, or run alone with only_dev_caches=1.
clean_dev_caches() {
  log "Cleaning developer caches (runtimes and toolchains are left alone)..."
  local cleaned=()

  if [[ -z "${HOME:-}" ]]; then
    log "Warning: HOME is not set; skipping developer cache cleanup"
    return 0
  fi

  # Bun package cache (weekly: heavily used JS cache, no prune command)
  if _dev_tool_present bun; then
    log "Bun cache: $(_path_size "$HOME/.bun/install/cache")"
    if weekly_cache_clean_due; then
      maybe_run "bun pm cache rm" && cleaned+=("bun") || log "Warning: bun cache cleanup failed"
    else
      log "Bun cache kept (weekly clean not due)"
    fi
  fi

  # Homebrew: remove all cached downloads, not just old ones (unless an
  # upgrade timed out this run: the next run resumes those downloads)
  if _dev_tool_present brew && (( BREW_UPGRADE_TIMED_OUT == 1 )); then
    log "Homebrew cache kept: an upgrade stopped part-way, so the next run reuses its downloads"
  elif _dev_tool_present brew; then
    log "Homebrew cache: $(_path_size "$(brew --cache 2>/dev/null)")"
    maybe_run "brew cleanup --prune=all" && cleaned+=("brew") || log "Warning: brew cleanup --prune=all failed"
  fi

  # Gradle download/transform caches (not wrapper distributions or config)
  if [[ -d "$HOME/.gradle/caches" ]]; then
    if pgrep -f GradleDaemon &>/dev/null; then
      log "Gradle daemon is running; skipping Gradle cache cleanup (run 'gradle --stop' first)"
    else
      log "Gradle caches: $(_path_size "$HOME/.gradle/caches")"
      maybe_run "rm -rf \"\$HOME/.gradle/caches\"" && cleaned+=("gradle") || log "Warning: Gradle cache cleanup failed"
    fi
  fi

  # CocoaPods spec/pod download cache
  if _dev_tool_present pod; then
    log "CocoaPods cache: $(_path_size "$HOME/Library/Caches/CocoaPods")"
    maybe_run "pod cache clean --all" && cleaned+=("cocoapods") || log "Warning: CocoaPods cache cleanup failed"
  fi

  # iOS Simulator devices whose runtime is no longer installed
  if [[ "$OSTYPE" == "darwin"* ]] && _dev_tool_present xcrun && xcrun simctl help &>/dev/null; then
    log "Removing unavailable iOS Simulator devices..."
    maybe_run "xcrun simctl delete unavailable" && cleaned+=("simulators") || log "Warning: simctl delete unavailable failed"
  fi

  # Cargo downloaded crates and extracted sources (index is kept)
  if [[ -d "$HOME/.cargo/registry" ]]; then
    log "Cargo registry cache: $(_path_size "$HOME/.cargo/registry/cache"), sources: $(_path_size "$HOME/.cargo/registry/src")"
    maybe_run "rm -rf \"\$HOME/.cargo/registry/cache\" \"\$HOME/.cargo/registry/src\"" && cleaned+=("cargo") || log "Warning: Cargo registry cleanup failed"
  fi

  # pnpm: drop store packages no project references. Weekly: pnpm's docs advise
  # pruning only occasionally, since pruned packages are often needed again.
  if _dev_tool_present pnpm; then
    if weekly_cache_clean_due; then
      maybe_run "pnpm store prune" && cleaned+=("pnpm") || log "Warning: pnpm store prune failed"
    else
      log "pnpm store kept (weekly prune not due)"
    fi
  fi

  if [[ ${#cleaned[@]} -gt 0 ]]; then
    log "Developer caches cleaned: ${cleaned[*]}"
  else
    log "No developer caches found to clean"
  fi
}

# Advanced Features

estimate_update_sizes() {
  if [[ -n "${skip_size_estimate:-}" ]]; then
    log "Skipped size_estimate"
    return 0
  fi

  log "Estimating update sizes..."
  local total_size_mb=0
  local size_info=()
  # Each listing is time-limited and read from a file, not $(...), so a
  # stalled network cannot hold the run here
  local limit tmp rc
  limit=$(_limit_from_env HTOTHEIZZO_OUTDATED_TIMEOUT "$OUTDATED_TIMEOUT_DEFAULT")
  # A mock run writes nothing (not even a temp file): no estimate there
  tmp=/dev/null
  if [[ -z "${MOCK_MODE:-}" ]]; then
    tmp=$(mktemp "${TMPDIR:-/tmp}/htotheizzo-outdated.XXXXXX") || tmp=/dev/null
  fi

  # Homebrew size estimation (macOS/Linux)
  if command -v brew >/dev/null 2>&1; then
    local brew_outdated
    rc=0
    _limited "$limit" brew outdated --verbose >"$tmp" 2>/dev/null || rc=$?
    brew_outdated=$(cat "$tmp" 2>/dev/null || true)
    if [[ $rc -eq 124 ]]; then
      log "Note: brew outdated took over $(_fmt_limit "$limit"); no Homebrew size estimate"
      brew_outdated=""
    fi

    if [[ -n "$brew_outdated" ]]; then
      # Count outdated packages
      local brew_count
      brew_count=$(echo "$brew_outdated" | wc -l | xargs)
      size_info+=("Homebrew: $brew_count packages")
    fi
  fi

  # apt size estimation (Linux)
  if command -v apt-get >/dev/null 2>&1 && [[ "$OSTYPE" == "linux-gnu" ]]; then
    local apt_size
    apt_size=$(apt-get -s upgrade 2>/dev/null | grep -i "need to get" | awk '{print $4, $5}' || echo "")

    if [[ -n "$apt_size" ]]; then
      size_info+=("apt: $apt_size")
    fi
  fi

  # npm size check (cross-platform)
  if command -v npm >/dev/null 2>&1; then
    local npm_outdated
    rc=0
    _limited "$limit" npm outdated -g --depth=0 >"$tmp" 2>/dev/null || rc=$?
    npm_outdated=$(tail -n +2 "$tmp" 2>/dev/null | wc -l | xargs || echo "0")
    if [[ $rc -eq 124 ]]; then
      log "Note: npm outdated took over $(_fmt_limit "$limit"); no npm size estimate"
      npm_outdated=0
    fi

    if [[ $npm_outdated -gt 0 ]]; then
      size_info+=("npm: $npm_outdated packages")
    fi
  fi

  [[ "$tmp" == /dev/null ]] || rm -f "$tmp"

  # Display size information
  if [[ ${#size_info[@]} -gt 0 ]]; then
    log "Update size estimates:"
    for info in "${size_info[@]}"; do
      log "  - $info"
    done
  elif [[ "$tmp" == /dev/null ]]; then
    log "No size estimate: the listings could not be saved (a mock run saves none)"
  else
    log "No size information available or all packages up to date"
  fi
}

install_cron_job() {
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "Installing htotheizzo as a cron job"
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  # Find the script path
  local script_path
  script_path=$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")

  log "Script location: $script_path"

  # Create log directory
  mkdir -p "$HOME/logs" 2>/dev/null || true

  # Suggest schedule
  log ""
  log "Suggested schedule options:"
  log "  1. Weekly (Sundays at 2 AM) - Recommended"
  log "  2. Bi-weekly (1st and 15th at 2 AM)"
  log "  3. Daily (3 AM)"
  log ""

  # Recommend weekly schedule
  local cron_entry="0 2 * * 0 $script_path >> $HOME/logs/htotheizzo.log 2>&1"

  log "Recommended cron entry:"
  log "$cron_entry"
  log ""
  log "To install manually:"
  log "1. Run: crontab -e"
  log "2. Add the line above"
  log "3. Save and exit"
  log ""
  log "To verify: crontab -l"
  if [[ "$OSTYPE" == "darwin"* ]]; then
    log ""
    log "On macOS, prefer --install-launchd: cron has no access to your shell PATH"
    log "and skips runs while the Mac is asleep."
  fi
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

# launchd agent (macOS). Runs the script daily through a login+interactive zsh
# so it sees the same PATH/nvm/pyenv setup as a manual run from the terminal.
LAUNCHD_LABEL="com.htotheizzo.daily"
LAUNCHD_PLIST="$HOME/Library/LaunchAgents/$LAUNCHD_LABEL.plist"
LAUNCHD_OUT_LOG="$HOME/logs/htotheizzo.launchd.log"

install_launchd_agent() {
  if [[ "$OSTYPE" != "darwin"* ]]; then
    log "Error: --install-launchd is macOS only (use --install-cron on Linux)"
    return 1
  fi
  local script_path hour="${HTOTHEIZZO_HOUR:-2}" minute="${HTOTHEIZZO_MINUTE:-0}" domain
  script_path=$(realpath "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")
  domain="gui/$(id -u)"
  if [[ ! "$hour" =~ ^[0-9]+$ || "$hour" -gt 23 || ! "$minute" =~ ^[0-9]+$ || "$minute" -gt 59 ]]; then
    log "Error: HTOTHEIZZO_HOUR must be 0-23 and HTOTHEIZZO_MINUTE 0-59"
    return 1
  fi

  mkdir -p "$HOME/Library/LaunchAgents" "$HOME/logs"
  cat > "$LAUNCHD_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>$LAUNCHD_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/zsh</string>
    <string>-lic</string>
    <string>exec '$script_path' --unattended</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key>
    <integer>$hour</integer>
    <key>Minute</key>
    <integer>$minute</integer>
  </dict>
  <key>WorkingDirectory</key>
  <string>$HOME</string>
  <key>StandardInPath</key>
  <string>/dev/null</string>
  <key>StandardOutPath</key>
  <string>$LAUNCHD_OUT_LOG</string>
  <key>StandardErrorPath</key>
  <string>$LAUNCHD_OUT_LOG</string>
  <key>Nice</key>
  <integer>10</integer>
  <key>LowPriorityIO</key>
  <true/>
</dict>
</plist>
EOF
  if ! plutil -lint "$LAUNCHD_PLIST" >/dev/null; then
    log "Error: generated plist is invalid: $LAUNCHD_PLIST"
    return 1
  fi

  # Reload if already installed
  launchctl bootout "$domain/$LAUNCHD_LABEL" 2>/dev/null || true
  if ! launchctl bootstrap "$domain" "$LAUNCHD_PLIST"; then
    log "Error: launchctl bootstrap failed for $LAUNCHD_PLIST"
    return 1
  fi
  log "Installed launchd agent $LAUNCHD_LABEL: runs daily at $(printf '%02d:%02d' "$hour" "$minute")"
  log "  (if the Mac is asleep then, it runs on wake)"
  log "  Script: $script_path --unattended"
  log "  Run log: $HOME/logs/htotheizzo.log, raw output: $LAUNCHD_OUT_LOG"
  log "  Run it now: launchctl kickstart $domain/$LAUNCHD_LABEL"
  log "  Check it:   htotheizzo.sh --status"
  if crontab -l 2>/dev/null | grep -q htotheizzo; then
    log "Note: a cron entry for htotheizzo still exists; remove it with 'crontab -e' to avoid double runs"
  fi
}

# The launchd output file is appended to on every run and not rotated by
# rotate_logs; truncate it once it passes 5 MB. launchd opens it in append
# mode, so truncating while this run writes to it is safe.
_trim_launchd_log() {
  [[ -f "$LAUNCHD_OUT_LOG" ]] || return 0
  local size
  size=$(stat -f %z "$LAUNCHD_OUT_LOG" 2>/dev/null || stat -c %s "$LAUNCHD_OUT_LOG" 2>/dev/null || echo 0)
  if (( size > 5 * 1024 * 1024 )); then
    : > "$LAUNCHD_OUT_LOG"
    log "Truncated $LAUNCHD_OUT_LOG (was over 5 MB)"
  fi
}

uninstall_launchd_agent() {
  launchctl bootout "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null || true
  rm -f "$LAUNCHD_PLIST"
  log "Removed launchd agent $LAUNCHD_LABEL"
}

# --- Scoped passwordless sudo for unattended runs -------------------------

# Current user name, restricted to characters that are safe in a sudoers rule
sudoers_user() {
  local user
  if [[ $EUID -eq 0 ]]; then
    echo "Error: run this as your normal user, not with sudo (the rule is for the user who runs the daily agent)" >&2
    return 1
  fi
  user=$(id -un)
  if [[ ! "$user" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Error: user name '$user' has characters htotheizzo won't put in a sudoers rule" >&2
    return 1
  fi
  printf '%s\n' "$user"
}

# Comma-separated command list for the rule; a command without arguments is
# written with "" so sudo permits it only with no arguments.
sudoers_rule_body() {
  local entry body=""
  for entry in "${SUDOERS_ALLOWED_CMDS[@]}"; do
    [[ "$entry" == *" "* ]] || entry="$entry \"\""
    body="${body:+$body, }$entry"
  done
  printf '%s\n' "$body"
}

# Harmless extra rule entry (/usr/bin/true <token>) whose argument changes
# whenever the user or the command list changes. If it runs without a
# password, the current rule is installed and effective; no need to read the
# root-only file.
sudoers_probe_token() {
  local user hash
  user=$(sudoers_user) || return 1
  hash=$(printf '%s\n%s\n' "$user" "$(sudoers_rule_body)" | /usr/bin/shasum -a 256 | cut -c1-8)
  printf 'htotheizzo-probe-%s\n' "$hash"
}

sudoers_rule_text() {
  local user token
  user=$(sudoers_user) || return 1
  token=$(sudoers_probe_token) || return 1
  printf '%s\n' \
    "# Generated by htotheizzo --install-sudoers. Do not edit by hand." \
    "# Lets the daily unattended run do these maintenance commands as root" \
    "# without a password (exact arguments only)." \
    "# Remove with: htotheizzo.sh --uninstall-sudoers" \
    "$user ALL=(root) NOPASSWD: $(sudoers_rule_body), /usr/bin/true $token"
}

# 0 if visudo accepts the file; prints visudo's complaint otherwise
sudoers_validate_file() {
  local out
  if ! out=$(/usr/sbin/visudo -cf "$1" 2>&1); then
    printf '%s\n' "$out" >&2
    return 1
  fi
  return 0
}

# 0 if the current rule runs without a password. -k ignores any cached
# credentials (an earlier attended sudo -v), -n never prompts.
sudoers_probe_ok() {
  local token
  token=$(sudoers_probe_token 2>/dev/null) || return 1
  command sudo -k -n /usr/bin/true "$token" </dev/null >/dev/null 2>&1
}

# 0 if "sudo <args>" is exactly one of the permitted command lines
sudo_cmd_allowed() {
  local wanted="$*" entry
  for entry in "${SUDOERS_ALLOWED_CMDS[@]}"; do
    if [[ "$wanted" == "$entry" ]]; then return 0; fi
  done
  return 1
}

_sudoers_path_guard() {
  if [[ "$SUDOERS_FILE" != "$SUDOERS_DEFAULT_FILE" && -z "${HTOTHEIZZO_TEST:-}" ]]; then
    echo "Error: refusing to manage $SUDOERS_FILE (only $SUDOERS_DEFAULT_FILE is supported)" >&2
    return 1
  fi
}

install_sudoers() {
  if [[ "$OSTYPE" != "darwin"* ]]; then
    echo "Error: --install-sudoers is macOS only" >&2
    return 1
  fi
  _sudoers_path_guard || return 1
  sudoers_user >/dev/null || return 1

  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/htotheizzo-sudoers.XXXXXX") || return 1
  if ! sudoers_rule_text > "$tmp" || ! sudoers_validate_file "$tmp"; then
    echo "Error: the generated sudoers rule failed validation; nothing was installed" >&2
    rm -f "$tmp"
    return 1
  fi

  echo "Administrator authentication is needed once to install $SUDOERS_FILE"
  if ! sudo -v; then
    echo "Error: authentication failed; nothing was installed" >&2
    rm -f "$tmp"
    return 1
  fi

  # Keep any previous rule until the new one is proven to work. The backup
  # name contains a dot, so sudo ignores it while it sits in sudoers.d.
  local backup=""
  if [[ -e "$SUDOERS_FILE" ]]; then
    backup="$SUDOERS_FILE.htotheizzo-backup"
    if ! sudo cp -p "$SUDOERS_FILE" "$backup"; then
      echo "Error: could not back up the existing $SUDOERS_FILE; nothing was changed" >&2
      rm -f "$tmp"
      return 1
    fi
  fi

  local cause=""
  if ! sudo /usr/bin/install -o root -g wheel -m 0440 "$tmp" "$SUDOERS_FILE"; then
    cause="could not write $SUDOERS_FILE"
  elif ! sudo cat "$SUDOERS_FILE" | cmp -s - <(sudoers_rule_text); then
    # The temp file was user-writable while we waited for the password
    cause="the installed file does not match the generated rule"
  elif ! sudo /usr/sbin/visudo -c >/dev/null 2>&1; then
    cause="the full sudoers configuration failed validation"
  elif ! sudoers_probe_ok; then
    cause="the rule is installed but not effective (is '#includedir /private/etc/sudoers.d' in /etc/sudoers?)"
  fi
  rm -f "$tmp"

  if [[ -n "$cause" ]]; then
    local restored=1
    if [[ -n "$backup" ]]; then
      sudo mv -f "$backup" "$SUDOERS_FILE" || restored=0
    else
      sudo rm -f "$SUDOERS_FILE" || restored=0
    fi
    if [[ $restored -eq 1 ]]; then
      echo "Error: $cause; rolled back" >&2
    else
      echo "Error: $cause; ROLLBACK FAILED: check $SUDOERS_FILE with 'sudo visudo -c' now" >&2
    fi
    return 1
  fi
  if [[ -n "$backup" ]]; then sudo rm -f "$backup" || true; fi

  echo "Installed $SUDOERS_FILE. The unattended run may now do these as root without a password:"
  local entry
  for entry in "${SUDOERS_ALLOWED_CMDS[@]}"; do echo "  $entry"; done
  echo "Remove it any time with: htotheizzo.sh --uninstall-sudoers"
  return 0
}

uninstall_sudoers() {
  _sudoers_path_guard || return 1
  if [[ ! -e "$SUDOERS_FILE" ]]; then
    echo "No htotheizzo sudoers rule is installed ($SUDOERS_FILE); nothing to remove"
    return 0
  fi
  echo "Administrator authentication is needed once to remove $SUDOERS_FILE"
  if ! sudo rm -f "$SUDOERS_FILE"; then
    echo "Error: could not remove $SUDOERS_FILE" >&2
    return 1
  fi
  echo "Removed $SUDOERS_FILE; unattended runs will skip steps that need sudo again"
  return 0
}

# --status section for the sudoers rule
show_sudoers_status() {
  echo "Unattended sudo rule ($SUDOERS_FILE):"
  if sudoers_probe_ok; then
    echo "  active (${#SUDOERS_ALLOWED_CMDS[@]} commands permitted)"
  elif [[ -e "$SUDOERS_FILE" ]]; then
    echo "  installed but outdated or not effective: re-run --install-sudoers"
  else
    echo "  not installed (run --install-sudoers)"
  fi
}

show_status() {
  echo "launchd agent ($LAUNCHD_LABEL):"
  if [[ -f "$LAUNCHD_PLIST" ]]; then
    launchctl print "gui/$(id -u)/$LAUNCHD_LABEL" 2>/dev/null \
      | grep -E $'^\t(state|runs|last exit code|pid) =' | sed 's/^[[:space:]]*/  /' \
      || echo "  plist exists but agent is not loaded (run --install-launchd)"
  else
    echo "  not installed (run --install-launchd)"
  fi
  echo ""
  if [[ "$OSTYPE" == "darwin"* ]]; then
    show_sudoers_status
    echo ""
  fi
  echo "Weekly Python/JS cache clean:"
  if [[ -f "$WEEKLY_CACHE_STAMP" ]] && [[ "$(cat "$WEEKLY_CACHE_STAMP")" =~ ^[0-9]+$ ]]; then
    echo "  last: $(date -r "$(cat "$WEEKLY_CACHE_STAMP")" '+%Y-%m-%d %H:%M')"
  else
    echo "  never recorded"
  fi
  echo ""
  echo "Recent runs (newest first):"
  # Every grep here may legitimately match nothing; keep set -e/pipefail from
  # ending the report early.
  local f first last skipped
  for f in "$HOME/logs/htotheizzo.log" "$HOME/logs/htotheizzo.log".{1..5}; do
    [[ -s "$f" ]] || continue
    first=$(head -1 "$f" | grep -oE '^\[[0-9-]+ [0-9:]+\]' || true)
    if grep -q "Authentication failed" "$f"; then
      last="FAILED: authentication"
    elif grep -q "htotheizzo is complete" "$f"; then
      last="completed"
      if grep -q "Unattended run" "$f"; then last="$last (unattended)"; fi
      skipped=$(grep -oE '[0-9]+ step\(s\) needing sudo were skipped' "$f" | head -1 || true)
      [[ -n "$skipped" ]] && last="$last, $skipped"
      if grep -q "Weekly cache clean recorded" "$f"; then last="$last, weekly cache clean"; fi
    else
      last="incomplete or still running"
    fi
    echo "  $first $last"
  done
  return 0
}

create_system_snapshot() {
  if [[ -n "${skip_snapshot:-}" ]]; then
    log "Skipped snapshot creation"
    return 0
  fi

  log "Creating system snapshot..."

  if [[ "$OSTYPE" == "darwin"* ]]; then
    # macOS: Use APFS snapshots via tmutil
    if command -v tmutil >/dev/null 2>&1; then
      log "Creating Time Machine local snapshot..."

      local snapshot_name="htotheizzo-$(date +%Y%m%d-%H%M%S)"

      if mutate sudo tmutil localsnapshot 2>/dev/null; then
        log "Snapshot created successfully"
        log "To restore: Use Time Machine or run 'tmutil listlocalsnapshots /' to see snapshots"

        # Save snapshot info for potential rollback
        if [[ -z "${MOCK_MODE:-}" ]]; then
          echo "$snapshot_name" > /tmp/htotheizzo_last_snapshot.txt
        fi
      else
        log "Warning: Failed to create Time Machine snapshot"
        log "Note: Snapshots require APFS filesystem and may need full disk access"
      fi
    else
      log "Warning: tmutil not available (Time Machine not configured)"
    fi
  elif [[ "$OSTYPE" == "linux-gnu" ]]; then
    log "Linux snapshot support:"
    log "  - For BTRFS: Use 'sudo btrfs subvolume snapshot'"
    log "  - For LVM: Use 'sudo lvcreate --snapshot'"
    log "  - Or install Timeshift for automatic snapshots"
    log "  - Manual backup recommended before major updates"
  fi
}

show_security_update_info() {
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "Security Update Information"
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  if [[ "$OSTYPE" == "darwin"* ]]; then
    log "macOS Security Updates:"
    log "  - Rapid Security Response (RSR) checks daily automatically"
    log "  - Security updates are prioritized in Software Update"
    log "  - Enable automatic security updates: System Preferences → Software Update"
    log ""
    log "  More info: https://support.apple.com/en-us/HT201222"
  elif [[ "$OSTYPE" == "linux-gnu" ]]; then
    log "Linux Security Updates:"
    log "  - Consider enabling unattended-upgrades for automatic security patches"
    log "  - Install: sudo apt install unattended-upgrades (Debian/Ubuntu)"
    log "  - Or: sudo yum install yum-cron (RHEL/CentOS)"
    log ""
    log "  Debian/Ubuntu: /etc/apt/apt.conf.d/50unattended-upgrades"
    log "  More info: https://wiki.debian.org/UnattendedUpgrades"
  fi

  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

update_linux() {
  log "Starting Linux updates..."
  
  # Test sudo access
  if ! sudo -n true 2>/dev/null; then
    log "Requesting sudo access..."
    sudo echo "Got sudo."
  fi
  
  if ! offline_skip "apt, snap, flatpak, AppImage and bun updates"; then
    update_apt
    update_snap
    update_flatpak
    update_appimage
    update_bun
  fi
  # Homebrew before the cache clean (as on macOS), so the clean knows
  # whether an upgrade stopped part-way
  if command_exists brew; then
    log "Updating Homebrew..."
    update_homebrew
  fi

  clean_logs
  if should_run browser_caches; then
    clean_browser_caches
  else
    log "Skipped browser_caches"
  fi
  if should_run dev_caches; then
    clean_dev_caches
  else
    log "Skipped dev_caches"
  fi
}

update_apt() {
  log "Updating apt packages..."
  export DEBIAN_FRONTEND=noninteractive
  
  # Execute apt commands directly instead of using eval
  mutate sudo apt -y update || log "Warning: 'apt update' failed"
  mutate sudo apt -y upgrade || log "Warning: 'apt upgrade' failed"
  mutate sudo apt -y dist-upgrade || log "Warning: 'apt dist-upgrade' failed"
  mutate sudo apt -y autoremove || log "Warning: 'apt autoremove' failed"
  mutate sudo apt -y autoclean || log "Warning: 'apt autoclean' failed"
  mutate sudo apt -y clean || log "Warning: 'apt clean' failed"
  mutate sudo apt-get autoremove --purge -y || log "Warning: 'apt-get autoremove --purge' failed"
  
  # Clean up package lists
  run_with_fallback "sudo rm -rf /var/lib/apt/lists/*" "package lists cleanup" true
}

update_snap() {
  if command_exists snap; then
    log "Available Snap updates:"
    snap refresh --list 2>/dev/null || true
    log "Updating Snap packages..."
    mutate sudo snap refresh || log "Warning: snap refresh failed"
    
    log "Clearing old Snaps"
    # Safer approach to removing disabled snaps
    local disabled_snaps
    if ! disabled_snaps=$(snap list --all 2>/dev/null | awk '/disabled/{print $1, $3}' | sort -u); then
      log "Warning: Failed to get disabled snaps list"
      return 1
    fi
    
    if [[ -n "$disabled_snaps" ]]; then
      echo "$disabled_snaps" | while read -r snapname revision; do
        if [[ -n "$snapname" && -n "$revision" ]]; then
          mutate sudo snap remove "$snapname" --revision="$revision" || log "Warning: failed to remove $snapname revision $revision"
        fi
      done
    fi
  fi
}

update_flatpak() {
  if command_exists flatpak; then
    log "Updating Flatpak packages..."
    mutate sudo flatpak update -y || log "Warning: flatpak update failed"
    mutate sudo flatpak uninstall --unused -y || log "Warning: flatpak cleanup failed"
  fi
}

update_bun() {
  if command_exists bun; then
    log "Updating Bun..."
    mutate bun upgrade || log "Warning: bun upgrade failed"
    log "Updating Bun global packages..."
    mutate bun pm global upgrade 2>/dev/null || log "Warning: bun global upgrade failed"
  fi
}

clean_logs() {
  if command_exists journalctl; then
    log "Cleaning logs using journalctl..."
    mutate sudo journalctl --vacuum-time=3d || log "Warning: journalctl cleanup failed"
  fi
}

update_vscode_ext() {
  if command_exists code; then
    log "Updating VS Code Extensions..."
    mutate code --update-extensions || log "Warning: VS Code extension update failed"
  fi
}

update_gsd() {
  # Detect GSD: requires claude CLI and the GSD installation marker
  if [[ -n "${skip_gsd:-}" ]]; then
    log "Skipped gsd"
    return 0
  fi
  _only_mode_active && [[ -z "${only_gsd:-}" ]] && return 0

  if ! command -v claude &>/dev/null; then
    return 0
  fi

  if [[ ! -f "${HOME}/.claude/gsd-file-manifest.json" ]]; then
    return 0
  fi

  log "Updating GSD (get-shit-done)..."
  # Run from $HOME so claude is not inside a code folder (avoids workspace prompts)
  # --dangerously-skip-permissions bypasses all interactive permission checks
  # --print runs non-interactively and exits when done
  (cd "$HOME" && mutate claude --dangerously-skip-permissions --print /gsd-update) \
    || log "Warning: GSD update failed"
}

update_claude() {
  # Update the Claude Code CLI itself
  if [[ -n "${skip_claude:-}" ]]; then
    log "Skipped claude"
    return 0
  fi
  _only_mode_active && [[ -z "${only_claude:-}" ]] && return 0

  # The native installer puts claude in ~/.local/bin, which is often missing
  # from PATH under cron or the GUI. Fall back to known install locations.
  local claude_bin
  claude_bin=$(command -v claude 2>/dev/null || true)
  if [[ -z "$claude_bin" ]]; then
    local candidate
    for candidate in "$HOME/.local/bin/claude" "$HOME/.claude/local/claude" \
                     /opt/homebrew/bin/claude /usr/local/bin/claude; do
      if [[ -x "$candidate" ]]; then
        claude_bin="$candidate"
        break
      fi
    done
  fi

  if [[ -z "$claude_bin" ]]; then
    log "Claude Code CLI not found, skipping claude update"
    return 0
  fi

  log "Updating Claude Code CLI ($claude_bin)..."
  if [[ -n "$MOCK_MODE" ]]; then
    log "[MOCK] $claude_bin update"
    return 0
  fi

  # Run from $HOME (not inside a project folder) and record the output in the log
  local output status=0 line
  output=$(cd "$HOME" && "$claude_bin" update 2>&1) || status=$?
  while IFS= read -r line; do
    [[ -n "$line" ]] && log "  $line"
  done <<< "$output"
  [[ $status -ne 0 ]] && log "Warning: claude update failed (exit $status)"
  return 0
}

# Seconds allowed for a step: the env var named $1 if it holds a positive
# whole number, else the default $2
_limit_from_env() {  # var_name default
  local val="${!1:-}"
  if [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val > 0 )); then
    echo "$((10#$val))"
    return 0
  fi
  if [[ -n "$val" ]]; then log "Note: $1=$val is not a positive number of seconds; using $2"; fi
  echo "$2"
}

# 1800 => "30 min", 90 => "90s"
_fmt_limit() {
  if (( $1 % 60 == 0 )); then echo "$(( $1 / 60 )) min"; else echo "${1}s"; fi
}

# mutate, under a time limit (status 124 when the limit was reached)
_mutate_limited() {  # seconds command [args...]
  if [[ -n "${MOCK_MODE:-}" ]]; then
    shift
    _mock_log "Would run: $*"
    return 0
  fi
  _limited "$@"
}

# _run_with_limit, in the foreground mode for an attended terminal run, so
# Ctrl-C and sudo prompts (pkg casks) keep working. Read-only commands call
# it directly; commands that change something go through _mutate_limited.
_limited() {  # seconds command [args...]
  local _limit_foreground=""
  if [[ -t 0 && -z "$UNATTENDED" ]]; then _limit_foreground=1; fi
  _run_with_limit "$@"
}

# brew outdated and the cask and formula upgrades, each upgrade under its
# time limit. A timeout is a warning; the run goes on.
# Note: brew upgrade automatically runs brew update first (since Homebrew 1.0)
_brew_upgrades() {  # with_casks
  local with_casks="${1:-false}"

  if [[ "$with_casks" == "true" ]]; then
    local outdated_limit outdated_rc=0
    outdated_limit=$(_limit_from_env HTOTHEIZZO_OUTDATED_TIMEOUT "$OUTDATED_TIMEOUT_DEFAULT")
    _limited "$outdated_limit" brew outdated --greedy || outdated_rc=$?
    if [[ $outdated_rc -eq 124 ]]; then
      log "Warning: brew outdated --greedy timed out after $(_fmt_limit "$outdated_limit") and was stopped (limit: HTOTHEIZZO_OUTDATED_TIMEOUT); going on with the upgrades"
    elif [[ $outdated_rc -ne 0 ]]; then
      log "Warning: brew outdated failed"
    fi

    local cask_limit cask_output="" cask_exit_code=0
    cask_limit=$(_limit_from_env HTOTHEIZZO_BREW_CASK_TIMEOUT "$BREW_CASK_TIMEOUT_DEFAULT")
    if [[ -n "${VERBOSE_MODE:-}" ]]; then
      _mutate_limited "$cask_limit" brew upgrade --cask --greedy || cask_exit_code=$?
    else
      # Capture cask upgrade output to extract error details. Into a file, not
      # $(...): a child brew leaves running cannot keep the run waiting.
      # A mock run writes no file, not even a temp file
      local cask_tmp=/dev/null
      if [[ -z "${MOCK_MODE:-}" ]]; then
        cask_tmp=$(mktemp "${TMPDIR:-/tmp}/htotheizzo-cask.XXXXXX") || cask_tmp=/dev/null
      fi
      _mutate_limited "$cask_limit" brew upgrade --cask --greedy >"$cask_tmp" 2>&1 || cask_exit_code=$?
      cask_output=$(cat "$cask_tmp" 2>/dev/null || true)
      [[ "$cask_tmp" == /dev/null ]] || rm -f "$cask_tmp"
    fi

    # Stopped part-way (time limit, or Ctrl-C = 130): keep its downloads
    if [[ $cask_exit_code -eq 124 || $cask_exit_code -eq 130 ]]; then BREW_UPGRADE_TIMED_OUT=1; fi
    if [[ $cask_exit_code -eq 124 ]]; then
      log "Warning: brew upgrade --cask --greedy timed out after $(_fmt_limit "$cask_limit") and was stopped (limit: HTOTHEIZZO_BREW_CASK_TIMEOUT); going on with the rest of the run"
    fi
    if [[ $cask_exit_code -ne 0 && -n "${VERBOSE_MODE:-}" ]]; then
      [[ $cask_exit_code -eq 124 ]] || log "Warning: brew cask upgrade failed"
    elif [[ $cask_exit_code -ne 0 ]]; then
      # Each cask once: brew names a failed cask on several lines
      local failed_casks
      failed_casks=$(echo "$cask_output" | grep -oE "Cask '[^']+'" | sed "s/Cask '//" | sed "s/'$//" | awk '!seen[$0]++' | tr '\n' ',' | sed 's/,$//; s/,/, /g' || true)
      if [[ -n "$failed_casks" ]]; then
        log "Warning: brew cask upgrade failed for: $failed_casks"
      elif [[ $cask_exit_code -ne 124 ]]; then
        log "Warning: brew cask upgrade failed"
      fi
      log "Cask upgrade output: $cask_output"

      # Detect missing app source errors and suggest the fix
      while IFS= read -r line; do
        if [[ "$line" =~ ^Error:\ ([^:]+):\ It\ seems\ the\ App\ source\ \'([^\']+)\'\ is\ not\ there ]]; then
          local broken_cask="${BASH_REMATCH[1]}"
          log "Fix: run: brew uninstall --cask --force $broken_cask && brew install --cask $broken_cask"
        fi
      done <<< "$cask_output"
    fi
  fi

  local formula_limit _brew_upgrade_exit=0
  formula_limit=$(_limit_from_env HTOTHEIZZO_BREW_FORMULA_TIMEOUT "$BREW_FORMULA_TIMEOUT_DEFAULT")
  if [[ -n "${VERBOSE_MODE:-}" ]]; then
    _mutate_limited "$formula_limit" brew upgrade || _brew_upgrade_exit=$?
    if [[ $_brew_upgrade_exit -ne 0 && $_brew_upgrade_exit -ne 124 ]]; then log "Warning: brew upgrade failed"; fi
  else
    # A mock run writes no file, not even this log. mktemp, not a fixed name:
    # a redirect to a file that cannot be made would skip brew upgrade itself
    local _brew_upgrade_log=/dev/null
    if [[ -z "${MOCK_MODE:-}" ]]; then
      _brew_upgrade_log=$(mktemp "${TMPDIR:-/tmp}/htotheizzo-brew-upgrade.XXXXXX") || _brew_upgrade_log=/dev/null
    fi
    local _brew_upgrade_out
    # Into the log file, not $(...): a child brew leaves running cannot keep
    # the run waiting. Kept only when the upgrade failed.
    _mutate_limited "$formula_limit" brew upgrade >"$_brew_upgrade_log" 2>&1 || _brew_upgrade_exit=$?
    _brew_upgrade_out=$(cat "$_brew_upgrade_log" 2>/dev/null || true)
    printf '%s\n' "$_brew_upgrade_out" | grep -E "^(==>|Error:|Warning:|✔|✘)" || true
    if [[ $_brew_upgrade_exit -eq 0 ]]; then
      [[ "$_brew_upgrade_log" == /dev/null ]] || rm -f "$_brew_upgrade_log"
    else
      local _failed_pkgs
      # No "Error:" line (a timeout, a crash) must not end the run (pipefail)
      _failed_pkgs=$(printf '%s\n' "$_brew_upgrade_out" | grep -E "^Error:" | sed 's/^Error: //' | head -5 | tr '\n' '; ' || true)
      if [[ -n "${_failed_pkgs:-}" ]]; then
        log "Warning: brew upgrade failed for: ${_failed_pkgs%; }"
      elif [[ $_brew_upgrade_exit -ne 124 ]]; then
        log "Warning: brew upgrade failed"
      fi
      [[ "$_brew_upgrade_log" == /dev/null ]] || log "Full brew upgrade log: $_brew_upgrade_log"
    fi
  fi
  if [[ $_brew_upgrade_exit -eq 124 || $_brew_upgrade_exit -eq 130 ]]; then BREW_UPGRADE_TIMED_OUT=1; fi
  if [[ $_brew_upgrade_exit -eq 124 ]]; then
    log "Warning: brew upgrade timed out after $(_fmt_limit "$formula_limit") and was stopped (limit: HTOTHEIZZO_BREW_FORMULA_TIMEOUT); going on with the rest of the run"
  fi
}

update_homebrew() {
  local with_casks="${1:-false}"

  if [[ "$with_casks" == "true" ]]; then
    log "Updating Homebrew with casks..."
  else
    log "Updating Homebrew..."
  fi

  local _upgraded=""
  if ! offline_skip "brew outdated and brew upgrade (cleanup and brew doctor still run)"; then
    _brew_upgrades "$with_casks"
    _upgraded=1
  fi

  # After an upgrade stopped part-way, no brew cleanup: even a plain one
  # deletes the partial (*.incomplete) downloads the next run resumes. After
  # BREW_STOPPED_RUNS_MAX stopped runs in a row, clean up anyway.
  local _stops _do_cleanup=1
  _stops=$(_brew_stopped_runs)
  if (( BREW_UPGRADE_TIMED_OUT == 1 )); then
    _stops=$((_stops + 1))
    if (( _stops < BREW_STOPPED_RUNS_MAX )); then
      _do_cleanup=""
      _brew_stopped_runs_set "$_stops"
      log "brew cleanup skipped: an upgrade stopped part-way ($_stops run(s) in a row), so the next run resumes its downloads"
    else
      _brew_stopped_runs_set 0
      log "brew cleanup runs anyway: upgrades stopped part-way $_stops runs in a row"
    fi
  elif [[ -z "$_upgraded" ]] && (( _stops > 0 )); then
    # Offline: keep the stopped run's downloads for the next online run
    _do_cleanup=""
    BREW_UPGRADE_TIMED_OUT=1
    log "brew cleanup skipped: a recent upgrade stopped part-way, so the next online run resumes its downloads"
  else
    _brew_stopped_runs_set 0
  fi
  local _cleanup_out="" _cleanup_exit=0
  if [[ -n "$_do_cleanup" ]]; then
    _cleanup_out=$(mutate brew cleanup -s 2>&1) || _cleanup_exit=$?
    printf '%s\n' "$_cleanup_out"
  fi
  if [[ $_cleanup_exit -ne 0 ]]; then
    if printf '%s\n' "$_cleanup_out" | grep -q "Permission denied"; then
      local _bad_path
      _bad_path=$(printf '%s\n' "$_cleanup_out" | grep -A1 "Fix your permissions on:" | tail -1 | tr -d ' ')
      log "Warning: brew cleanup failed (permission denied)"
      if [[ -n "${_bad_path:-}" ]]; then
        log "Fix: sudo chown -R \$(whoami) $_bad_path"
      else
        log "Fix: sudo chown -R \$(whoami) /opt/homebrew"
      fi
    else
      log "Warning: brew cleanup failed"
    fi
  fi
  mutate brew autoremove || log "Warning: brew autoremove failed"

  # Reconcile installed packages against Brewfile if one exists
  local brewfile="${HOMEBREW_BUNDLE_FILE:-$HOME/.Brewfile}"
  if [[ ! -f "$brewfile" ]]; then brewfile="$HOME/Brewfile"; fi
  if [[ -f "$brewfile" ]]; then
    log "Checking Brewfile: $brewfile"
    if ! brew bundle check --file="$brewfile" 2>/dev/null; then
      if ! offline_skip "brew bundle install"; then
        local bundle_limit bundle_rc=0
        bundle_limit=$(_limit_from_env HTOTHEIZZO_BREW_BUNDLE_TIMEOUT "$BREW_BUNDLE_TIMEOUT_DEFAULT")
        _mutate_limited "$bundle_limit" brew bundle install --file="$brewfile" || bundle_rc=$?
        if [[ $bundle_rc -eq 124 || $bundle_rc -eq 130 ]]; then
          # Stopped part-way: the later cache prune keeps its downloads too
          BREW_UPGRADE_TIMED_OUT=1
        fi
        if [[ $bundle_rc -eq 124 ]]; then
          log "Warning: brew bundle install timed out after $(_fmt_limit "$bundle_limit") and was stopped (limit: HTOTHEIZZO_BREW_BUNDLE_TIMEOUT); going on with the rest of the run"
        elif [[ $bundle_rc -ne 0 ]]; then
          log "Warning: brew bundle install failed"
        fi
      fi
    else
      log "Brewfile is up to date"
    fi
  fi

  check_brew_doctor
}

# brew doctor findings, filled by check_brew_doctor and shown at the end of the
# run by show_brew_doctor_hint. Report only: fixes are suggested, never run.
# Each fix is stored as "N|command", N being its warning's number in the
# end-of-run summary (its position in ERROR_LOG), so the two can be matched.
BREW_DOCTOR_REPORT="$CACHE_STATE_DIR/brew-doctor.txt"
declare -a BREW_DOCTOR_FIXES=()
declare -a BREW_DOCTOR_WARNINGS=()

# State of the brew doctor warning block being parsed.
_BD_HEADLINE="" _BD_MODE="" _BD_ACTIONABLE=0
declare -a _BD_ITEMS=() _BD_DEPS=() _BD_FIXES=()

# Turn the items listed under the current block into suggested fixes.
_brew_doctor_items_to_fixes() {
  (( ${#_BD_ITEMS[@]} > 0 )) || return 0
  case "$_BD_MODE" in
    link)
      _BD_FIXES+=("brew link ${_BD_ITEMS[*]}")
      ;;
    deprecated)
      local f users
      for f in "${_BD_ITEMS[@]}"; do
        users=$(brew uses --installed "$f" 2>/dev/null | tr '\n' ' ')
        users="${users% }"
        if [[ -n "$users" ]]; then
          log "brew doctor: deprecated $f is still needed by: $users; replace those first"
        else
          _BD_FIXES+=("brew uninstall $f  # deprecated; first check nothing outside Homebrew (venvs, LaunchAgents) uses it")
        fi
      done
      ;;
    deps)
      _BD_DEPS+=("${_BD_ITEMS[@]}")
      ;;
  esac
  _BD_ITEMS=()
}

# End of a warning block: log it as a numbered summary warning with its
# fixes. One exception: a "deprecated" warning that only lists formulae
# installed as dependencies (e.g. icu4c versions other formulae still need)
# has nothing to act on, so it is logged as info, not as a warning. Same for
# "formulae have the same name as core formulae": a tap in use (e.g.
# hashicorp/tap for terraform) ships formulae that share a core name. It only
# goes away by untapping a tap that is still needed, so it is info too.
_brew_doctor_end_block() {
  _brew_doctor_items_to_fixes
  if [[ -n "$_BD_HEADLINE" ]]; then
    if [[ "$_BD_HEADLINE" == *"same name as core formulae"* ]]; then
      log "brew doctor: some tap formulae share a name with core formulae (info; use full tap/name when installing them)"
    elif (( _BD_ACTIONABLE == 0 && ${#_BD_FIXES[@]} == 0 && ${#_BD_DEPS[@]} > 0 )); then
      log "brew doctor: deprecated dependencies ${_BD_DEPS[*]} (nothing to do until the formulae that need them move on)"
    else
      log "Warning: brew doctor: $_BD_HEADLINE"
      local n=${#ERROR_LOG[@]} fix
      BREW_DOCTOR_WARNINGS+=("$n|brew doctor: $_BD_HEADLINE")
      for fix in ${_BD_FIXES[@]+"${_BD_FIXES[@]}"}; do
        BREW_DOCTOR_FIXES+=("$n|$fix")
      done
    fi
  fi
  _BD_HEADLINE="" _BD_MODE="" _BD_ACTIONABLE=0 _BD_ITEMS=() _BD_DEPS=() _BD_FIXES=()
}

# Parse brew doctor output: each "Warning:" headline goes to the error summary,
# and its fix commands go to BREW_DOCTOR_FIXES. Commands brew prints itself
# (indented "brew ..." lines) are kept as is; kegs listed under "Run `brew
# link` on these:" become one brew link; deprecated formulae become a brew
# uninstall when nothing installed depends on them.
_parse_brew_doctor() {  # output
  local line re_warn='^Warning: (.*)$' re_cmd='^[[:space:]]+(brew .*)$' re_item='^[[:space:]]+([^[:space:]]+)$'
  while IFS= read -r line; do
    if [[ "$line" =~ $re_warn ]]; then
      _brew_doctor_end_block
      _BD_HEADLINE="${BASH_REMATCH[1]}"
    elif [[ "$line" == *'Run `brew link` on these:'* ]]; then
      _brew_doctor_items_to_fixes; _BD_MODE="link"; _BD_ACTIONABLE=1
    elif [[ "$line" == *"find replacements for the following formulae"* ]]; then
      _brew_doctor_items_to_fixes; _BD_MODE="deprecated"; _BD_ACTIONABLE=1
    elif [[ "$line" == *"installed as dependencies"* ]]; then
      _brew_doctor_items_to_fixes; _BD_MODE="deps"
    elif [[ "$line" =~ $re_cmd ]]; then
      _BD_FIXES+=("${BASH_REMATCH[1]}"); _BD_ACTIONABLE=1
    elif [[ -n "$_BD_MODE" && "$line" =~ $re_item ]]; then
      _BD_ITEMS+=("${BASH_REMATCH[1]}")
    elif [[ -n "$_BD_HEADLINE" && -z "$_BD_MODE" && "$line" =~ [^[:space:]] ]]; then
      # Any other explanation text: an unknown warning kind, keep it.
      _BD_ACTIONABLE=1
    fi
  done <<< "$1"
  _brew_doctor_end_block
}

# Print the suggested fixes as "  #N  command", N matching the summary, in
# warning order; a warning with no known fix gets a placeholder line.
_brew_doctor_fix_list() {
  local w n fix found
  for w in ${BREW_DOCTOR_WARNINGS[@]+"${BREW_DOCTOR_WARNINGS[@]}"}; do
    n="${w%%|*}" found=0
    for fix in ${BREW_DOCTOR_FIXES[@]+"${BREW_DOCTOR_FIXES[@]}"}; do
      if [[ "${fix%%|*}" == "$n" ]]; then
        printf '  #%s  %s\n' "$n" "${fix#*|}"
        found=1
      fi
    done
    (( found )) || printf '  #%s  (no command suggested; see the brew doctor output)\n' "$n"
  done
}

check_brew_doctor() {
  if [[ -n "${skip_brew_doctor:-}" ]]; then
    log "Skipped brew doctor"
    return 0
  fi
  if [[ -n "$MOCK_MODE" ]]; then
    log "[MOCK] Would run: brew doctor"
    return 0
  fi

  log "Running brew doctor..."
  local out rc=0
  out=$(brew doctor 2>&1) || rc=$?
  if (( rc == 0 )); then
    log "brew doctor: no issues"
    rm -f "$BREW_DOCTOR_REPORT"
    return 0
  fi

  _parse_brew_doctor "$out"
  if (( ${#BREW_DOCTOR_WARNINGS[@]} == 0 )); then
    rm -f "$BREW_DOCTOR_REPORT"   # only info-level findings: nothing to review
    return 0
  fi
  local fix
  for fix in ${BREW_DOCTOR_FIXES[@]+"${BREW_DOCTOR_FIXES[@]}"}; do
    log "Fix for warning #${fix%%|*}: ${fix#*|}"
  done

  mkdir -p "$CACHE_STATE_DIR" 2>/dev/null || true
  {
    echo "brew doctor report from htotheizzo, $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Warning numbers match the htotheizzo end-of-run summary."
    echo ""
    echo "== Warnings =="
    local w
    for w in ${BREW_DOCTOR_WARNINGS[@]+"${BREW_DOCTOR_WARNINGS[@]}"}; do
      printf '  #%s  %s\n' "${w%%|*}" "${w#*|}"
    done
    echo ""
    echo "== Suggested fixes (not run) =="
    _brew_doctor_fix_list
    echo ""
    echo "== brew doctor output =="
    printf '%s\n' "$out"
  } > "$BREW_DOCTOR_REPORT" 2>/dev/null || log "Note: could not write $BREW_DOCTOR_REPORT"
}

# Printed after the error summary: each fix under its summary warning number,
# then a ready-to-paste claude -p prompt that reviews the report. claude -p
# runs non-interactively, so it only advises: it never runs a fix.
show_brew_doctor_hint() {
  [[ -f "$BREW_DOCTOR_REPORT" ]] || return 0
  (( ${#BREW_DOCTOR_WARNINGS[@]} > 0 )) || return 0
  echo "Suggested brew doctor fixes (#N = warning number above, not run):" >&2
  _brew_doctor_fix_list >&2
  echo "" >&2
  echo "Report: $BREW_DOCTOR_REPORT. To have Claude check each fix before you run it:" >&2
  echo "" >&2
  echo "  claude -p \"Read $BREW_DOCTOR_REPORT from htotheizzo. For each numbered brew doctor warning, explain it, propose a fix when none is suggested, check each fix is safe on this Mac (for example that nothing outside Homebrew, such as a venv or LaunchAgent, still uses a formula before uninstalling it), and end with the fix commands that are safe to run. Do not run any of them.\"" >&2
  echo "" >&2
}

mac_disk_maintenance() {
  log "Performing disk maintenance..."
  
  # Verify disk integrity
  mutate sudo /usr/sbin/diskutil verifyVolume / || log "Warning: disk verification failed"
  
  # Clear memory caches
  log "Clearing memory caches..."
  mutate sudo /usr/sbin/purge || log "Warning: memory purge failed"
  
  # Clear user caches
  log "Clearing user caches..."
  if [[ -d ~/Library/Caches ]]; then
    log "User cache size: $(_path_size ~/Library/Caches)"
    # Only delete loose temp/cache/log files near the top of each app's cache.
    # 30s max. Under the launchd agent ~14 TCC-protected subfolders (Safari,
    # Music, CloudKit...) are unreadable; _run_cleanup reports that as info.
    log "Removing temporary cache files (this may take a while for large caches)..."
    _run_cleanup "User cache cleanup" 30 \
      find "$HOME/Library/Caches" -maxdepth 3 \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete
    log "Cache cleanup completed"
  fi
}

# Log a command's captured output line by line, promoting antares-style
# warning/error lines to "Warning:" so they reach show_error_summary. Runs in
# the current shell (here-string, not a pipe) so ERROR_LOG updates survive.
_log_antares_output() {  # prefix  output
  local prefix="$1" line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$line" =~ (^|[^[:alpha:]])(WARNING|[Ww]arning|ERROR|[Ee]rror|fatal): ]] || [[ "$line" == '!!'* ]]; then
      log "Warning: $prefix: $line"
    else
      log "  $line"
    fi
  done <<< "$2"
}

# Pull the antares checkout and, when the pull changed its launchd agent
# definitions (launchd/ or bin/install*.sh), reinstall its watchers with
# bin/install.sh. A plain code change needs no reinstall: the agents run the
# scripts straight from this checkout. install.sh also takes a backup and runs
# a full health check, so it's kept to the runs that need it. Opt-in agents with
# their own installer (install-uv-prune.sh, ...) are re-run only if installed.
# Runs before update_sparkle_apps so that uses the fresh updater.
# Only fast-forwards a clean checkout on its default branch: never touches
# local work. force_antares_reinstall=1 reinstalls even with nothing new.
update_antares() {
  local dir="${ANTARES_DIR:-$HOME/Developer/2026/antares}"
  local top real
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)
  real=$(cd -P "$dir" 2>/dev/null && pwd || true)
  if [[ -z "$top" || "$top" != "$real" || ! -f "$dir/bin/install.sh" ]]; then
    log "Antares checkout not found at $dir; skipping antares update"
    return 0
  fi

  progress "Updating antares"
  log "Updating antares ($dir)..."

  local branch default
  branch=$(git -C "$dir" symbolic-ref --short -q HEAD || true)
  default=$(git -C "$dir" symbolic-ref --short -q refs/remotes/origin/HEAD 2>/dev/null || true)
  if [[ -z "$default" ]]; then  # no origin/HEAD: trust the branch's upstream
    default=$(git -C "$dir" rev-parse --abbrev-ref -q '@{upstream}' 2>/dev/null || true)
  fi
  default="${default#origin/}"
  if [[ -z "$branch" || "$branch" != "$default" ]]; then
    log "Warning: antares is on '${branch:-detached HEAD}', not its default branch '${default:-unknown}'; skipping antares update"
    return 0
  fi
  if [[ -n "$(git -C "$dir" status --porcelain --untracked-files=no)" ]]; then
    log "Warning: antares has uncommitted changes; skipping antares update"
    return 0
  fi

  if [[ -n "${MOCK_MODE:-}" ]]; then
    log "[MOCK] git -C $dir pull --ff-only && (if agents changed) $dir/bin/install.sh"
    return 0
  fi

  # Unattended-safe pull: never prompt (no tty under launchd), fail fast on a
  # dead network or a stalled connection instead of blocking the whole run.
  local before after output pull_status=0
  before=$(git -C "$dir" rev-parse HEAD)
  output=$(GIT_TERMINAL_PROMPT=0 \
    GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4" \
    git -C "$dir" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=60 pull --ff-only --quiet 2>&1) || pull_status=$?
  after=$(git -C "$dir" rev-parse HEAD)

  local reinstall=""
  if [[ $pull_status -ne 0 ]]; then
    local line
    while IFS= read -r line; do [[ -n "$line" ]] && log "  $line"; done <<< "$output"
    log "Warning: antares git pull --ff-only failed (exit $pull_status: diverged or offline?)"
  elif [[ "$before" == "$after" ]]; then
    log "antares already up to date ($(git -C "$dir" log -1 --format=%h))"
  else
    log "antares updated $(git -C "$dir" log -1 --format=%h "$before")..$(git -C "$dir" log -1 --format=%h) ($(git -C "$dir" rev-list --count "$before..$after") commit(s))"
    if [[ -n "$(git -C "$dir" diff --name-only "$before" "$after" -- launchd 'bin/install*.sh' bin/health-app.env)" ]]; then
      reinstall=1
    else
      log "antares agent definitions unchanged; no watcher reinstall needed"
    fi
  fi
  [[ "${force_antares_reinstall:-}" == "1" ]] && reinstall=1
  if [[ -z "$reinstall" ]]; then return 0; fi

  log "Reinstalling antares watchers (bin/install.sh)..."
  local status=0
  output=$(cd "$dir" && bash bin/install.sh 2>&1) || status=$?
  _log_antares_output "antares install.sh" "$output"
  if [[ $status -ne 0 ]]; then log "Warning: antares bin/install.sh failed (exit $status)"; fi

  # Opt-in user agents: re-run their installer only if the agent is installed.
  # install-root-watchdog.sh needs sudo, so it's only reported, never run here.
  local installer label
  for installer in "$dir"/bin/install-*.sh; do
    [[ -f "$installer" ]] || continue
    label=$(sed -nE 's/^LABEL="([^"]+)".*/\1/p' "$installer" | head -1)
    [[ -n "$label" ]] || continue
    if [[ -f "$HOME/Library/LaunchAgents/$label.plist" ]]; then
      log "Reinstalling opt-in antares agent $label..."
      status=0
      output=$(cd "$dir" && bash "$installer" 2>&1) || status=$?
      _log_antares_output "antares $(basename "$installer")" "$output"
      if [[ $status -ne 0 ]]; then log "Warning: antares $(basename "$installer") failed (exit $status)"; fi
    elif [[ -f "/Library/LaunchDaemons/$label.plist" ]]; then
      log "Note: root antares daemon $label not reinstalled (needs: sudo $installer)"
    fi
  done
  return 0
}

# Check that antares' hourly health agent really runs with Full Disk Access
# through its launcher app (bin/health-app.sh). Without the grant macOS keeps
# prompting about chat-app folders, and every rebuild of the app silently drops
# it. On a problem: a Warning (end-of-run summary) and a dialog with a button
# that opens the Full Disk Access pane. The grant is read from the system TCC
# database, which needs Full Disk Access itself: when it isn't readable (e.g.
# under launchd), only the agent wiring is checked. Opt-in: does nothing until
# the app has been built. Skip with skip_antares_fda=1.
ANTARES_FDA_URL="x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
check_antares_health_fda() {
  if [[ -n "${skip_antares_fda:-}" ]]; then return 0; fi
  local dir="${ANTARES_DIR:-$HOME/Developer/2026/antares}"
  local app="$HOME/Applications/Antares Health.app" app_id="io.github.lenzai.antares.health"
  local exe="$app/Contents/MacOS/antares-health"
  local plist="$HOME/Library/LaunchAgents/io.github.lenzai.antares.health.plist"
  if [[ -f "$dir/bin/health-app.env" ]]; then  # antares' one place for these names
    local v
    v=$(sed -nE 's/^HEALTH_APP_ID="([^"]+)".*/\1/p' "$dir/bin/health-app.env")
    [[ -n "$v" ]] && app_id="$v"
  fi
  [[ -d "$app" && -f "$plist" ]] || return 0

  local problem=""
  if [[ "$(plutil -extract ProgramArguments.0 raw -o - "$plist" 2>/dev/null)" != "$exe" ]]; then
    problem="antares health agent doesn't launch through Antares Health.app, so it runs without Full Disk Access; re-run: only_antares=1 force_antares_reinstall=1 htotheizzo.sh"
  elif ! codesign --verify --strict "$app" 2>/dev/null; then
    problem="Antares Health.app fails its signature check; rebuild it (antares bin/health-app.sh --reveal) and grant Full Disk Access again"
  else
    local db="/Library/Application Support/com.apple.TCC/TCC.db" row
    if ! row=$(sqlite3 -readonly -separator '|' "$db" \
        "select auth_value, hex(csreq) from access where service='kTCCServiceSystemPolicyAllFiles' and client='$app_id'" 2>/dev/null); then
      log "antares health app: Full Disk Access grant not verifiable from here (TCC database unreadable); agent wiring ok"
      return 0
    fi
    if [[ -z "$row" ]]; then
      problem="Antares Health.app is not in the Full Disk Access list; add it and switch it on"
    elif [[ "${row%%|*}" != 2 ]]; then
      problem="Antares Health.app is in the Full Disk Access list but switched off; switch it on"
    else
      local req
      req=$(printf '%s' "${row#*|}" | xxd -r -p | csreq -r- -t 2>/dev/null || true)
      if [[ -n "$req" ]] && ! codesign --verify -R="$req" "$app" 2>/dev/null; then
        problem="Antares Health.app was rebuilt, so its Full Disk Access grant no longer applies; remove the old entry, add the app again and switch it on"
      fi
    fi
  fi

  if [[ -z "$problem" ]]; then
    log "antares health app: Full Disk Access granted"
    return 0
  fi
  log "Warning: $problem (System Settings > Privacy & Security > Full Disk Access: open \"$ANTARES_FDA_URL\")"
  [[ -n "${MOCK_MODE:-}" || -n "${skip_notifications:-}" ]] && return 0
  [[ "$OSTYPE" == darwin* ]] && command -v osascript >/dev/null 2>&1 || return 0
  # Detached so it never blocks the run (the 02:00 one included): it waits on
  # screen until answered, or gives up after 12 h.
  local msg="${problem//\"/\\\"}"
  nohup osascript \
    -e "set r to display dialog \"$msg\" with title \"htotheizzo: antares Full Disk Access\" buttons {\"Later\", \"Open Settings\"} default button \"Open Settings\" with icon caution giving up after 43200" \
    -e "if button returned of r is \"Open Settings\" then do shell script \"open '$ANTARES_FDA_URL'; open -R \" & quoted form of \"$app\"" \
    >/dev/null 2>&1 &
  disown 2>/dev/null || true
  log "Shown a dialog with a link to the Full Disk Access settings"
}

update_sparkle_apps() {
  progress "Updating Sparkle apps"
  log "Updating Sparkle apps..."

  local updater="${ANTARES_DIR:-$HOME/Developer/2026/antares}/bin/updates-apply.sh"

  if [[ ! -x "$updater" ]]; then
    log "Antares updater not found at $updater; skipping Sparkle app updates"
    return 0
  fi

  # Apps already kept current by `brew upgrade --cask` (ran earlier in this script)
  # don't need a second, failure-prone update path through their Sparkle feed.
  # A brew failure here must not end the run (set -e): warn and go on without
  # the filter. Plain command -v, not command_exists: skip_brew and only_ mode
  # decide whether brew upgrades run, not whether brew's apps are brew's.
  local _cask_app_paths="" _casks="" _cask_info=""
  if command -v brew >/dev/null 2>&1; then
    if ! _casks=$(brew list --cask 2>/dev/null); then
      log "Warning: brew list --cask failed, so Homebrew cask apps are not skipped by the Sparkle update this run"
      _casks=""
    fi
    # Never call brew info without a name: it then describes every cask there
    # is, and all their apps would count as installed by brew.
    if [[ -n "$_casks" ]]; then
      # shellcheck disable=SC2086  # one argument per cask name
      if ! _cask_info=$(HOMEBREW_NO_AUTO_UPDATE=1 brew info --cask --json=v2 $_casks 2>/dev/null); then
        # One unavailable cask fails the whole call: ask one cask at a time
        log "brew info failed for the cask list; asking one cask at a time"
        local _cask _one _failed="" _why=""
        _cask_info=""
        for _cask in $_casks; do
          if _one=$(HOMEBREW_NO_AUTO_UPDATE=1 brew info --cask --json=v2 "$_cask" 2>&1); then
            _cask_info+="$_one"$'\n'
          else
            _failed+="${_failed:+, }$_cask"
            [[ -n "$_why" ]] || _why=$(grep -m1 '^Error' <<< "$_one" || true)
          fi
        done
        if [[ -n "$_failed" ]]; then
          log "Warning: brew info failed for cask(s) $_failed: their apps are not skipped by the Sparkle update this run${_why:+ ($_why)}"
        fi
      fi
      # No match is fine: not every cask installs an app
      _cask_app_paths=$(grep -oE '"target"[[:space:]]*:[[:space:]]*"[^"]+\.app"' <<< "$_cask_info" \
        | sed -E 's/.*"target"[[:space:]]*:[[:space:]]*"//; s/"$//' || true)
    fi
  fi

  # Apps antares has been told to ignore (bin/updates-ignore.sh) — e.g. one pinned
  # at an older build on purpose for compatibility. That tool only silences
  # antares' own report; without this check we'd still auto-update it here.
  # Case-insensitive to match antares' own matching rule (_drop_ignored).
  local _antares_ignore_file="${ANTARES_HOME:-$HOME/antares}/updates-ignore.txt"
  local _ignored_names=""
  if [[ -f "$_antares_ignore_file" ]]; then
    _ignored_names=$(grep -v '^[[:space:]]*#' "$_antares_ignore_file" | grep -v '^[[:space:]]*$' | cut -f1)
  fi

  # Pass 1: discover Sparkle apps (filesystem only, no network)
  local -a _sparkle_apps=()
  local -a _skipped_cask_names=()
  local -a _skipped_ignore_names=()
  local _nullglob; _nullglob=$(shopt -p nullglob || true); shopt -s nullglob

  local IFS=:
  for root in ${SPARKLE_APP_DIRS:-/Applications}; do
    for app in "$root"/*.app; do
      local feed; feed=$(defaults read "$app/Contents/Info" SUFeedURL 2>/dev/null) || continue
      [[ "$feed" == http* ]] || continue
      if [[ -n "$_cask_app_paths" ]] && grep -qxF "$app" <<< "$_cask_app_paths"; then
        _skipped_cask_names+=("$(basename "$app" .app)")
        continue
      fi
      if [[ -n "$_ignored_names" ]] && grep -qFxi "$(basename "$app" .app)" <<< "$_ignored_names"; then
        _skipped_ignore_names+=("$(basename "$app" .app)")
        continue
      fi
      _sparkle_apps+=("$app")
    done
  done

  eval "$_nullglob"

  if [[ ${#_skipped_cask_names[@]} -gt 0 ]]; then
    log "Skipped ${#_skipped_cask_names[@]} Sparkle app(s) already kept current by Homebrew cask: $(IFS=', '; echo "${_skipped_cask_names[*]}")"
  fi

  if [[ ${#_skipped_ignore_names[@]} -gt 0 ]]; then
    log "Skipped ${#_skipped_ignore_names[@]} Sparkle app(s) ignored via antares (bin/updates-ignore.sh): $(IFS=', '; echo "${_skipped_ignore_names[*]}")"
  fi

  if [[ ${#_sparkle_apps[@]} -eq 0 ]]; then
    log "No Sparkle apps found in ${SPARKLE_APP_DIRS:-/Applications}."
    return 0
  fi

  # Log discovered apps before any network calls
  local _names=()
  for app in "${_sparkle_apps[@]}"; do _names+=("$(basename "$app" .app)"); done
  log "Found ${#_sparkle_apps[@]} Sparkle app(s): $(IFS=', '; echo "${_names[*]}")"

  # Pass 2: update each app
  for app in "${_sparkle_apps[@]}"; do
    local app_name
    app_name=$(basename "$app" .app)

    # Running-app skip (opt-in via skip_sparkle_running=1)
    if [[ -n "${skip_sparkle_running:-}" ]]; then
      local is_running
      is_running=$(osascript -e "application \"$app_name\" is running" 2>/dev/null || echo "false")
      if [[ "$is_running" == "true" ]]; then
        log "Skipping running Sparkle app: $app_name"
        continue
      fi
    fi

    # Mock mode gate
    if [[ -n "${MOCK_MODE:-}" ]]; then
      log "[MOCK] Would update Sparkle app: $app_name"
      continue
    fi

    # Delegate to antares updater; report per-app outcome
    local _spark_out _spark_exit=0
    _spark_out=$("$updater" "$app" 2>&1) || _spark_exit=$?
    if [[ $_spark_exit -ne 0 ]]; then
      local _spark_detail
      _spark_detail=$(printf '%s\n' "$_spark_out" | grep "✗" | head -1 || true)
      _spark_detail="${_spark_detail:-$(printf '%s\n' "$_spark_out" | grep -v "^$" | tail -3 | tr '\n' ' ' || true)}"
      log "Warning: Sparkle update failed for $app_name: ${_spark_detail:-no details}"
    elif printf '%s\n' "$_spark_out" | grep -q "already up to date"; then
      local _spark_cur
      _spark_cur=$(printf '%s\n' "$_spark_out" | grep -oE 'installed [^ ]+' | head -1 | cut -d' ' -f2 || true)
      log "$app_name: up to date${_spark_cur:+ ($_spark_cur)}"
    else
      local _spark_installed
      _spark_installed=$(printf '%s\n' "$_spark_out" | grep "^✓ installed" | sed 's/^✓ //' || true)
      log "$app_name: ${_spark_installed:-updated}"
    fi
  done
}

mac_system_maintenance() {
  log "Running system maintenance scripts..."
  
  # Update the locate database. (The periodic scripts this used to run are
  # gone from current macOS, and they execute scripts from directories that
  # can be user-writable, so they are not run here.)
  log "Updating locate database..."
  mutate sudo /usr/libexec/locate.updatedb || log "Warning: locate database update failed"
  
  # Flush DNS cache
  log "Flushing DNS cache..."
  mutate sudo /usr/bin/dscacheutil -flushcache || log "Warning: DNS cache flush failed"
  run_with_fallback "sudo /usr/bin/killall -HUP mDNSResponder" "mDNSResponder restart" true || true
}

mac_spotlight_rebuild() {
  log "Rebuilding Spotlight index..."
  mutate sudo mdutil -E / || log "Warning: Spotlight rebuild failed"
}

mac_reset_launchpad() {
  log "Resetting Launchpad..."
  mutate defaults write com.apple.dock ResetLaunchPad -bool true
  run_with_fallback "killall Dock" "Dock restart" true
}

run_time_machine_doctor() {
  if [[ -n "${skip_time_machine:-}" ]]; then
    log "Skipped time_machine doctor"
    return 0
  fi

  local script_dir
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  local doctor="$script_dir/time-machine/doctor.sh"

  if [[ ! -f "$doctor" ]]; then
    log "Time Machine doctor not found at $doctor, skipping."
    return 0
  fi

  log "Running Time Machine health check..."
  # Captured, not piped into the loop: a pipe runs it in a subshell, where the
  # ERROR_LOG entries log() adds would be lost.
  local output status=0 line
  output=$(bash "$doctor" 2>&1) || status=$?
  while IFS= read -r line; do
    # Indented so a stray tool message can't add its own summary entry
    case "$line" in Warning:*|Error:*) line="  $line" ;; esac
    log "$line"
  done <<< "$output"

  # Only [fail] lines are real problems and reach the summary, as one entry;
  # [warn] and [info] stay in the log.
  # sed strips the colors and picks the [fail] messages. LC_ALL=C: an invalid
  # byte must neither abort the run nor hide its line.
  local failures count=0 details=""
  failures=$(LC_ALL=C sed -n -e $'s/\033\\[[0-9;]*m//g' \
    -e 's/^[[:space:]]*\[fail\][[:space:]]*//p' <<< "$output")
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    count=$((count + 1))
    details+="${details:+; }$line"
  done <<< "$failures"

  if (( count > 0 )); then
    log "Warning: Time Machine: $count issue(s) ($details)"
  elif (( status != 0 )); then
    log "Warning: Time Machine doctor failed (exit $status)"
  fi
}

update_itself() {
  log "Updating htotheizzo itself..."
  local ourpwd="$PWD"
  local file="${BASH_SOURCE[0]}"
  local dir link realpath
  
  # Handle symlinks properly
  if [[ -L "$file" ]]; then
    log "Following symlink to find real script location..."
    cd "$(dirname "$file")" || { log "Warning: failed to cd to script directory"; return 1; }
    link=$(readlink "$(basename "$file")")
    
    while [[ -n "$link" ]]; do
      if [[ "$link" = /* ]]; then
        # Absolute path
        cd "$(dirname "$link")" || { log "Warning: failed to follow symlink"; return 1; }
      else
        # Relative path
        cd "$(dirname "$link")" || { log "Warning: failed to follow symlink"; return 1; }
      fi
      link=$(readlink "$(basename "$link")" 2>/dev/null || echo "")
    done
    
    realpath="$PWD/$(basename "$file")"
    cd "$ourpwd" || { log "Warning: failed to return to original directory"; return 1; }
    dir="$(cd -P "$(dirname "$realpath")" && pwd)" || { log "Warning: failed to resolve real directory"; return 1; }
  else
    # Not a symlink, use direct path
    dir="$(cd -P "$(dirname "$file")" && pwd)" || { log "Warning: failed to resolve script directory"; return 1; }
  fi
  
  log "Changing to git repository directory: $dir"
  cd "$dir" || { log "Warning: failed to change to git directory"; return 1; }
  
  # Check if we're in a git repository
  if ! git rev-parse --git-dir >/dev/null 2>&1; then
    log "Warning: not in a git repository, skipping self-update"
    cd "$ourpwd" || true
    return 1
  fi
  
  log "Running git pull..."
  if mutate git pull; then
    log "Successfully updated htotheizzo"
  else
    log "Warning: git pull failed"
  fi
  
  cd "$ourpwd" || log "Warning: failed to return to original directory"
}

update() {
  # Mock mode: [MOCK] lines reach the terminal even from inside $(... 2>&1)
  # and Homebrew's read-only probes (brew outdated, brew bundle check) do not
  # auto-update Homebrew itself.
  if [[ -n "${MOCK_MODE:-}" ]]; then exec 7>&2; export HOMEBREW_NO_AUTO_UPDATE=1; fi

  # Set up file logging first (before other operations)
  setup_file_logging

  # Decide once per run whether the weekly Python/JS cache clean is due
  init_cache_schedule

  # Request administrator privileges with native dialog (includes Touch ID)
  # Skip in mock mode or when SKIP_SUDO=1 (non-interactive test environments)
  if [[ -n "${MOCK_MODE:-}" || -n "${SKIP_SUDO:-}" ]]; then
    log "Mock mode: Skipping sudo authentication"
    if [[ -n "${MOCK_MODE:-}" ]]; then
      # Second line of defense behind mutate: commands that act outside this
      # process and have no read-only use here never run in mock mode, even
      # from a call site that forgot mutate. Nothing may run as root.
      sudo() { _mock_log "Would run: sudo $*"; return 0; }
      open() { _mock_log "Would run: open $*"; return 0; }
      osascript() { _mock_log "Would run: osascript $*"; return 0; }
      killall() { _mock_log "Would run: killall $*"; return 0; }
    fi
  elif [[ -n "$UNATTENDED" ]]; then
    _trim_launchd_log
    if sudo -n true 2>/dev/null; then
      log "Unattended run: sudo available without a prompt"
      keep_sudo_alive
    else
      if [[ "$OSTYPE" == "darwin"* ]] && sudoers_probe_ok; then
        SUDOERS_ACTIVE=1
        log "Unattended run: sudo rule active (${#SUDOERS_ALLOWED_CMDS[@]} commands permitted); other steps that need sudo will be skipped"
      else
        log "Unattended run: no sudo credentials; steps that need sudo will be skipped"
      fi
      # Shadow sudo for the rest of the run: there is no terminal to prompt on.
      # Run a command only if the --install-sudoers rule is active and the call
      # is exactly one of the permitted command lines; otherwise log and skip.
      sudo() {
        if [[ $SUDOERS_ACTIVE -eq 1 ]] && sudo_cmd_allowed "$@"; then
          command sudo -n "$@" </dev/null
          return $?
        fi
        SUDO_SKIPPED_COUNT=$((SUDO_SKIPPED_COUNT + 1))
        log "Skipped (needs sudo): sudo $*"
        return 0
      }
    fi
  else
    echo "Requesting administrator privileges..."
    if ! sudo -v; then
      log "Authentication failed. Exiting."
      send_notification "htotheizzo" "Authentication failed"
      exit 1
    fi
    # Keep sudo credentials refreshed for the entire run
    keep_sudo_alive
  fi

  echo "htotheizzo is running the update functions"

  if ! _only_mode_active; then
    progress "Running pre-update health checks"
    check_battery
    check_disk_space
    check_network
    # brew/npm outdated reach the network
    if ! offline_skip "update size estimate"; then
      estimate_update_sizes
    fi
    show_security_update_info
  fi

  # Optional: Create system snapshot before updates
  if [[ -n "${CREATE_SNAPSHOT:-}" ]]; then
    create_system_snapshot
  fi

  local is_raspberry=$(uname -a | grep raspberrypi)

  # detect the OS for the update functions
  if [[ "$OSTYPE" == "linux-gnu" ]]; then
    echo "Hey there Linux user. You rule."

    # update
    update_linux

  elif [[ "$OSTYPE" == "darwin"* ]]; then
    if ! _only_mode_active; then
      log "Hey there Mac user. At least it's not Windows."
      progress "Updating macOS packages"
    fi

    # Install Apple Command Line Tools (necessary after an update)
    if [[ -z "${skip_xcode_select:-}" ]] && command_exists xcode-select; then
      log "Checking Apple developer tools..."
      local dev_dir
      dev_dir=$(xcode-select -p 2>/dev/null || true)
      if [[ -n "$dev_dir" && -d "$dev_dir" ]]; then
        log "Developer tools OK: $dev_dir (updates come via softwareupdate)"
        # The Xcode license only exists for a full Xcode; with the standalone
        # Command Line Tools selected, xcodebuild refuses to run at all.
        # "-license check" needs no sudo and exits 0 once accepted.
        if [[ "$dev_dir" == *.app/Contents/Developer ]] && ! xcodebuild -license check >/dev/null 2>&1; then
          mutate sudo xcodebuild -license accept 2>/dev/null || log "Warning: xcodebuild license accept failed"
        fi
      elif [[ -n "$UNATTENDED" ]]; then
        log "Warning: Command Line Tools missing; run 'xcode-select --install'"
      else
        # Opens Apple's installer dialog
        mutate xcode-select --install 2>/dev/null || log "Warning: xcode-select --install failed"
      fi
    elif [[ -n "${skip_xcode_select:-}" ]]; then
      log "Skipped xcode-select"
    fi

    if command_exists brew; then
      update_homebrew true

      # Homebrew services cleanup
      log "Cleaning up Homebrew services..."
      mutate brew services cleanup || log "Warning: brew services cleanup failed"
    fi

    # CocoaPods update (iOS/macOS development)
    if command_exists pod && ! offline_skip "pod repo update"; then
      log "Updating CocoaPods repositories..."
      mutate pod repo update || log "Warning: pod repo update failed"
    fi

    if [[ -z "${skip_softwareupdate:-}" ]] && command_exists softwareupdate \
        && ! offline_skip "softwareupdate (macOS update list)"; then
      local sw_list
      sw_list=$(softwareupdate --list 2>&1 | grep -v "^Software Update Tool" | grep -v "^Copyright" || true)
      log "Available macOS software updates:"
      while IFS= read -r line; do log "$line"; done <<< "$sw_list"
      if [[ -n "$UNATTENDED" ]]; then
        # Installing macOS updates needs the owner's password on Apple
        # Silicon (root, Touch ID or a sudoers rule can't supply it), so the
        # unattended run only reports them. Not an error, not a skipped step.
        PENDING_OS_UPDATES=$(grep -cE '^\* Label:' <<< "$sw_list" || true)
        if (( PENDING_OS_UPDATES > 0 )); then
          log "macOS updates pending: $PENDING_OS_UPDATES; install them via System Settings (Automatic Updates) or an attended htotheizzo run"
        fi
      else
      progress "Installing macOS software updates"
      log "Installing Apple Software Updates"
      # Detect whether a major OS upgrade is in the list: it requires a second,
      # separate password prompt that bypasses sudo/Touch ID credential caching.
      local current_major found_major_upgrade=0
      current_major=$(sw_vers -productVersion 2>/dev/null | cut -d. -f1 || true)
      if [[ -n "$current_major" ]]; then
        while IFS= read -r ver_line; do
          local update_major
          update_major=$(echo "$ver_line" | grep -oE '[0-9]+' | head -1 || true)
          if [[ -n "$update_major" && "$update_major" -gt "$current_major" ]] 2>/dev/null; then
            found_major_upgrade=1
            break
          fi
        done < <(echo "$sw_list" | grep -oE 'Version: [0-9]+' || true)
      fi

      # On Apple Silicon, that second password can be supplied non-interactively via
      # --stdinpass if it's stashed in Keychain ahead of time (one-time setup):
      #   security add-generic-password -a "$THISUSER" -s htotheizzo-softwareupdate -w
      local su_pass=""
      if [[ "$found_major_upgrade" -eq 1 && "$(uname -m)" == "arm64" && -z "${MOCK_MODE:-}" ]]; then
        su_pass=$(security find-generic-password -a "$THISUSER" -s htotheizzo-softwareupdate -w 2>/dev/null || true)
        if [[ -z "$su_pass" ]]; then
          log "⚠ A major macOS upgrade is available; it needs a separate password beyond sudo/Touch ID."
          log "⚠ To run it unattended, store your admin password once in Keychain:"
          log "⚠   security add-generic-password -a \"$THISUSER\" -s htotheizzo-softwareupdate -w"
          log "⚠ Without it, softwareupdate will pause and prompt for your password on the terminal."
        fi
      fi

      if [[ -n "$su_pass" ]]; then
        log "Installing major macOS upgrade non-interactively via --stdinpass"
        mutate sudo softwareupdate --install --all --verbose --user "$THISUSER" --stdinpass <<< "$su_pass" || log "Warning: softwareupdate failed"
        su_pass=""
      elif [[ -n "${skip_softwareupdate_major:-}" ]]; then
        mutate sudo softwareupdate --install --recommended --verbose || log "Warning: softwareupdate failed"
      else
        mutate sudo softwareupdate --install --all --verbose || log "Warning: softwareupdate failed"
      fi
      fi
    elif [[ -n "${skip_softwareupdate:-}" ]]; then
      log "Skipped softwareupdate"
    fi

    # Update Mac App Store using : https://github.com/argon/mas
    if command_exists mas && ! offline_skip "Mac App Store updates"; then
      log "Updating Mac App Store..."
      MAS_NO_AUTO_INDEX=1
      mutate mas upgrade || log "Warning: mas upgrade failed"
    fi

    # Update Microsoft Office
    if [ -d "/Library/Application Support/Microsoft/MAU2.0/Microsoft AutoUpdate.app" ] \
        && ! offline_skip "Microsoft AutoUpdate"; then
      log "Opening Microsoft AutoUpdate..."
      mutate open "/Library/Application Support/Microsoft/MAU2.0/Microsoft AutoUpdate.app" || log "Warning: failed to open Microsoft AutoUpdate"
    fi

    if should_run antares; then
      if ! offline_skip "antares self-update (git pull)"; then
        update_antares
      fi
      check_antares_health_fda
    else
      log "Skipped antares"
    fi

    if should_run sparkle; then
      if ! offline_skip "Sparkle app updates"; then
        update_sparkle_apps
      fi
    else
      log "Skipped sparkle"
    fi

    # Run macOS maintenance tasks (can be skipped with environment variables)
    if should_run disk_maintenance; then
      mac_disk_maintenance
    else
      log "Skipped disk_maintenance"
    fi

    # Clean browser caches
    if should_run browser_caches; then
      clean_browser_caches
    else
      log "Skipped browser_caches"
    fi

    # Clean developer caches (rebuilt on demand)
    if should_run dev_caches; then
      clean_dev_caches
    else
      log "Skipped dev_caches"
    fi

    if should_run system_maintenance; then
      mac_system_maintenance
    else
      log "Skipped system_maintenance"
    fi

    # Full Spotlight reindex: expensive, so only when asked for
    # (spotlight_rebuild=1 or only_spotlight=1)
    if [[ "${spotlight_rebuild:-}" == "1" || -n "${only_spotlight:-}" ]] && should_run spotlight; then
      mac_spotlight_rebuild
    else
      log "Skipped spotlight"
    fi

    if should_run launchpad; then
      mac_reset_launchpad
    else
      log "Skipped launchpad"
    fi

    if should_run time_machine; then
      run_time_machine_doctor
    else
      log "Skipped time_machine"
    fi

  elif [[ -n "$is_raspberry" ]]; then
    log "Hello Raspberry Pi."
    # on linux, make sure they are the super user
    if [ "$UID" -ne 0 ]; then
      log "Please run as root"
      exit 1
    fi

    # update
    update_linux
    if command_exists rpi-update && ! offline_skip "rpi-update"; then
      mutate rpi-update || log "Warning: rpi-update failed"
    fi

  else
    echo "We don't have update functions for OS: ${OSTYPE}"
    echo "Moving on..."
  fi

  # Everything from here to the summary downloads. Offline, only the uv cache
  # prune from it runs. The container prune waits for the next online run (it
  # deletes images that could not be pulled again until then), and so do the
  # tool-specific cleanups (npm cache verify, cargo cache, composer, gem, rvm)
  # and the weekly cache cleans.
  if (( OFFLINE_RUN == 1 )); then
    log "Skipped (offline): self-update, VS Code extensions, Claude Code, GSD, the shell, language and dev tool updates, and the container prune"
    if command_exists uv; then
      progress "Pruning uv cache"
      _uv_cache prune
    fi
    finish_run
    return 0
  fi

  # Self-update (can be skipped with environment variable)
  if should_run self_update; then
    update_itself
  else
    log "Skipped self_update"
  fi

  update_vscode_ext
  update_claude
  update_gsd

  if ! _only_mode_active; then progress "Updating shell and dev tools"; fi
  if command_exists kav; then
    log "Updating Kaspersky Security Tools..."
    mutate kav update || log "Warning: kav update failed"
  fi

  if command_exists omz; then
    log "Updating Oh My ZSH..."
    mutate omz update --unattended || log "Warning: omz update failed"
  fi

  if command_exists apm; then
    log "Updating Atom packages (apm)..."
    mutate apm update --no-confirm || log "Warning: apm update failed"
  fi

  if ! _only_mode_active; then progress "Updating JavaScript/Node.js tools"; fi
  if command_exists npm; then
    log "Updating npm..."
    mutate npm install -g npm || log "Warning: npm self-update failed"
    
    log "Updating npm global packages..."
    # Get list of outdated global packages and update them
    local outdated_packages
    outdated_packages=$(npm outdated -g --depth=0 --json 2>/dev/null | jq -r 'keys[]' 2>/dev/null || echo "")
    
    if [[ -n "$outdated_packages" ]]; then
      echo "$outdated_packages" | while read -r package; do
        if [[ -n "$package" ]]; then
          log "Updating global package: $package"
          mutate npm install -g "$package@latest" || log "Warning: failed to update $package"
        fi
      done
    else
      # Fallback method if jq is not available
      log "Checking for outdated global packages..."
      mutate npm update -g || log "Warning: npm global update failed"
    fi
    
    if weekly_cache_clean_due; then
      progress "Cleaning npm cache (weekly)"
      mutate npm cache clean --force || log "Warning: npm cache clean failed"
    else
      # Daily: garbage-collect unneeded data and check integrity, keep the rest
      progress "Verifying npm cache"
      mutate npm cache verify || log "Warning: npm cache verify failed"
    fi
  fi

  if command_exists yarn; then
    log "Updating yarn..."
    local yarn_path yarn_version
    yarn_path=$(which yarn)
    yarn_version=$(yarn --version 2>/dev/null || echo "unknown")

    if [[ "$yarn_path" == *"homebrew"* ]]; then
      log "Yarn installed via Homebrew; updates with brew packages"
    elif [[ "$yarn_path" == "$HOME/.yarn/bin/yarn" || "$yarn_version" == 1.* ]]; then
      # Yarn Classic (1.x) is frozen at its final 1.22.x release and does not
      # self-update. This is expected, not an error. Modern projects should
      # move to Yarn Berry via corepack (`corepack enable`).
      log "Yarn Classic $yarn_version is the final 1.x release (frozen); no update needed"
    elif command_exists corepack; then
      log "Updating yarn via corepack..."
      mutate corepack enable || log "Warning: corepack enable failed"
      mutate corepack prepare yarn@stable --activate || log "Warning: corepack yarn update failed"
    elif command_exists npm; then
      log "Attempting yarn update via npm..."
      mutate npm install -g yarn --force || log "Warning: yarn update via npm failed"
    else
      log "Yarn found but no update method available; skipping"
    fi
    if weekly_cache_clean_due; then
      progress "Cleaning yarn cache (weekly)"
      mutate yarn cache clean || log "Warning: yarn cache clean failed"
    else
      log "yarn cache kept (weekly clean not due)"
    fi
  fi

  if command_exists nvm; then
    mutate nvm install stable
    mutate nvm use stable
    mutate nvm alias default stable
  fi

  # Volta (Node version manager)
  if command_exists volta; then
    log "Updating Volta managed Node to latest LTS..."
    mutate volta install node@lts || log "Warning: volta install node@lts failed"
  fi

  # fnm (Fast Node Manager)
  if command_exists fnm; then
    log "Updating fnm managed Node to latest LTS..."
    mutate fnm install --lts || log "Warning: fnm install --lts failed"
  fi

  if ! _only_mode_active; then progress "Updating Python tools"; fi
  if command_exists pip; then
    log "Updating pip packages..."
    export PIP_REQUIRE_VIRTUALENV=false

    local pip_output
    local pip_exit_code=0
    pip_output=$(mutate pip install --upgrade pip --user 2>&1) || pip_exit_code=$?

    if [[ $pip_exit_code -ne 0 ]]; then
      # Self-update failure is non-critical; pip is updated via Python/Homebrew
      if echo "$pip_output" | grep -q "externally-managed-environment"; then
        log "Note: pip self-update skipped (externally-managed by system/Homebrew)"
      else
        log "Note: pip self-update failed (will be updated via package managers)"
      fi
    fi

    # Update user packages more safely
    local pip_packages
    pip_packages=$(pip freeze --user | cut -d'=' -f1 2>/dev/null || echo "")
    if [[ -n "$pip_packages" ]]; then
      mutate xargs -n1 pip install -U --user <<< "$pip_packages" || log "Warning: pip package updates failed"
    fi
    export PIP_REQUIRE_VIRTUALENV=true
    if weekly_cache_clean_due; then
      progress "Purging pip cache (weekly)"
      mutate pip cache purge || log "Warning: pip cache purge failed"
    else
      log "pip cache kept (weekly purge not due)"
    fi
  fi

  if command_exists pip3; then
    log "Updating pip3 packages..."
    export PIP_REQUIRE_VIRTUALENV=false

    local pip3_output
    local pip3_exit_code=0
    pip3_output=$(mutate python3 -m pip install --upgrade pip --user 2>&1) || pip3_exit_code=$?

    if [[ $pip3_exit_code -ne 0 ]]; then
      # Self-update failure is non-critical; pip3 is updated via Python/Homebrew
      if echo "$pip3_output" | grep -q "externally-managed-environment"; then
        log "Note: pip3 self-update skipped (externally-managed by system/Homebrew)"
      else
        log "Note: pip3 self-update failed (will be updated via package managers)"
      fi
    fi

    # Update user packages more safely
    local pip3_packages
    pip3_packages=$(pip3 freeze --user | cut -d'=' -f1 2>/dev/null || echo "")
    if [[ -n "$pip3_packages" ]]; then
      mutate xargs -n1 pip3 install -U --user <<< "$pip3_packages" || log "Warning: pip3 package updates failed"
    fi
    export PIP_REQUIRE_VIRTUALENV=true
    if weekly_cache_clean_due; then
      progress "Purging pip3 cache (weekly)"
      mutate pip3 cache purge || log "Warning: pip3 cache purge failed"
    else
      log "pip3 cache kept (weekly purge not due)"
    fi
  fi

  if command_exists pipenv; then
    if weekly_cache_clean_due; then
      progress "Clearing pipenv cache (weekly)"
      mutate pipenv --clear || log "Warning: pipenv --clear failed"
    else
      log "pipenv cache kept (weekly clean not due)"
    fi
  fi

  if ! _only_mode_active; then progress "Updating Rust and systems tools"; fi
  # Rust/Cargo updates
  if command_exists rustup; then
    log "Checking Rust toolchain status..."
    rustup check 2>/dev/null || true
    log "Updating Rust toolchain..."
    mutate rustup update || log "Warning: rustup update failed"
  fi

  if command_exists cargo; then
    local cargo_installed
    cargo_installed=$(cargo install --list)
    # Check if cargo-update is installed for updating cargo packages
    if echo "$cargo_installed" | grep -q "cargo-update"; then
      log "Updating cargo-installed packages..."
      mutate cargo install-update -a || log "Warning: cargo install-update failed"
    fi
    if echo "$cargo_installed" | grep -q "cargo-cache"; then
      progress "Cleaning cargo cache"
      mutate cargo cache --autoclean || log "Warning: cargo cache autoclean failed"
    fi
  fi

  # pnpm updates
  if command_exists pnpm; then
    log "Updating pnpm global packages..."
    mutate pnpm update -g || log "Warning: pnpm global update failed"
  fi

  # Deno updates
  if command_exists deno; then
    log "Updating Deno..."
    deno_path=$(which deno)
    if [[ "$deno_path" =~ (/opt/homebrew|/usr/local|/home/linuxbrew) ]]; then
      log "Skipping deno upgrade (managed by Homebrew)"
    else
      mutate deno upgrade || log "Warning: deno upgrade failed"
    fi
  fi

  # Composer (PHP) updates
  if command_exists composer; then
    log "Updating Composer global packages..."
    mutate composer global update || log "Warning: composer global update failed"
    mutate composer clear-cache || log "Warning: composer cache clear failed"
  fi

  clean_containers

  # asdf version manager
  if command_exists asdf; then
    log "Updating asdf..."
    mutate asdf update || log "Warning: asdf update failed"
    mutate asdf plugin update --all || log "Warning: asdf plugin update failed"
  fi

  # pyenv version manager
  if command_exists pyenv; then
    log "Updating pyenv..."
    if [[ -d "$(pyenv root)/.git" ]]; then
      cd "$(pyenv root)" && mutate git pull && cd - >/dev/null || log "Warning: pyenv update failed"
    fi
  fi

  # rbenv version manager
  if command_exists rbenv; then
    log "Updating rbenv..."
    if [[ -d "$(rbenv root)/.git" ]]; then
      cd "$(rbenv root)" && mutate git pull && cd - >/dev/null || log "Warning: rbenv update failed"
    fi
    # Update ruby-build plugin if it exists
    if [[ -d "$(rbenv root)/plugins/ruby-build/.git" ]]; then
      cd "$(rbenv root)/plugins/ruby-build" && mutate git pull && cd - >/dev/null || log "Warning: ruby-build update failed"
    fi
  fi

  # SDKMAN version manager
  if command_exists sdk; then
    log "Updating SDKMAN..."
    mutate sdk selfupdate || log "Warning: sdk selfupdate failed"
    mutate sdk update || log "Warning: sdk update failed"
  fi

  # tfenv (Terraform version manager)
  if command_exists tfenv; then
    log "Updating tfenv..."
    if [[ -d "$HOME/.tfenv/.git" ]]; then
      cd "$HOME/.tfenv" && mutate git pull && cd - >/dev/null || log "Warning: tfenv update failed"
    fi
  fi

  # Flutter
  if command_exists flutter; then
    log "Updating Flutter..."
    mutate flutter upgrade || log "Warning: flutter upgrade failed"
  fi

  # Conda/Mamba
  if command_exists conda; then
    log "Updating Conda packages..."
    mutate conda update --all -y || log "Warning: conda update failed"
  fi

  if command_exists mamba; then
    log "Updating Mamba packages..."
    mutate mamba update --all -y || log "Warning: mamba update failed"
  fi

  # Helm
  if command_exists helm; then
    log "Updating Helm repositories..."
    mutate helm repo update || log "Warning: helm repo update failed"
  fi

  # tmux plugin manager
  if [[ -d "$HOME/.tmux/plugins/tpm" ]]; then
    log "Updating tmux plugins..."
    mutate "$HOME/.tmux/plugins/tpm/bin/update_plugins" all || log "Warning: tmux plugin update failed"
  fi

  # CPAN (Perl) - skipped by default due to macOS hardened runtime issues
  # To enable: unset skip_cpan before running or remove skip_cpan=1
  if [[ -z "${skip_cpan:-1}" ]] && command_exists cpan; then
    log "Updating CPAN modules..."
    mutate cpan -u || log "Warning: cpan update failed"
  fi

  # Go/Golang updates
  if command_exists go; then
    # Go has no self-update command. Resolve symlinks to spot a Homebrew Go:
    # the official installer also lives under /usr/local (/usr/local/go), and
    # a mise shim resolves to Cellar/mise, whose Go brew does not update.
    if [[ "$(realpath "$(command -v go)" 2>/dev/null)" =~ /Cellar/go(@[^/]+)?/ ]]; then
      log "Skipping Go toolchain update (managed by Homebrew)"
    else
      log "Note: Go cannot update itself; update it with the tool that installed it, or from https://go.dev/dl/"
    fi

    # Update globally installed go packages (if any)
    if [[ -d "$HOME/go/bin" ]]; then
      log "Go packages found in ~/go/bin"
      # Note: Go doesn't have a built-in update all command
      # Users typically manage this per-package
    fi
  fi

  # Poetry (Python dependency manager)
  if command_exists poetry; then
    log "Updating Poetry..."
    mutate poetry self-update || log "Warning: poetry self-update failed"
  fi

  # PDM (Python dependency manager)
  if command_exists pdm; then
    log "Updating PDM..."
    mutate pdm self update || log "Warning: pdm self update failed"
  fi

  # uv (Fast Python package installer and uvx tool runner)
  if command_exists uv; then
    # Check if uv was installed via Homebrew (which will update it automatically)
    uv_path=$(which uv)
    if [[ "$uv_path" =~ (/opt/homebrew|/usr/local|/home/linuxbrew) ]]; then
      log "Skipping uv self-update (managed by Homebrew)"
    else
      log "Updating uv (includes uvx)..."
      mutate uv self update || log "Warning: uv self update failed"
    fi
    if weekly_cache_clean_due; then
      progress "Cleaning uv cache (weekly)"
      _uv_cache clean
    else
      # Daily: drop only entries nothing uses any more
      progress "Pruning uv cache"
      _uv_cache prune
    fi
  fi

  # pixi (Fast multi-language package manager built on conda ecosystem)
  if command_exists pixi; then
    log "Updating pixi..."
    mutate pixi self-update || log "Warning: pixi self-update failed"
  fi

  # GitHub CLI
  if command_exists gh; then
    log "Updating GitHub CLI..."
    mutate gh extension upgrade --all || log "Warning: gh extension upgrade failed"
  fi

  # Google Cloud SDK
  if command_exists gcloud; then
    log "Updating Google Cloud SDK..."
    mutate gcloud components update --quiet || log "Warning: gcloud components update failed"
  fi

  # AWS CLI (v2 doesn't have auto-update via CLI, managed by package managers)
  if command_exists aws; then
    log "AWS CLI detected (update via package manager)"
  fi

  # Azure CLI
  if command_exists az; then
    log "Updating Azure CLI..."
    mutate az upgrade --yes || log "Warning: az upgrade failed"
  fi

  # kubectl (Kubernetes CLI)
  if command_exists kubectl; then
    log "kubectl detected (update via package manager)"
    # kubectl doesn't have self-update, managed via package managers
  fi

  # MacPorts (alternative to Homebrew on macOS)
  if command_exists port; then
    log "Updating MacPorts..."
    mutate sudo port selfupdate || log "Warning: port selfupdate failed"
    mutate sudo port upgrade outdated || log "Warning: port upgrade failed"
  fi

  # Nix package manager
  if command_exists nix-env; then
    log "Updating Nix packages..."
    mutate nix-channel --update || log "Warning: nix-channel update failed"
    mutate nix-env -u || log "Warning: nix-env upgrade failed"
  fi

  # mise (formerly rtx) - polyglot version manager
  if command_exists mise; then
    log "Updating mise..."
    mutate mise self-update || log "Warning: mise self-update failed"
    mutate mise plugins update || log "Warning: mise plugins update failed"
    mutate mise upgrade || log "Warning: mise upgrade (tool versions) failed"
  fi

  # proto - multi-language version manager (Rust-based alternative to asdf/mise)
  if command_exists proto; then
    log "Updating proto..."
    mutate proto upgrade || log "Warning: proto upgrade failed"
    mutate proto plugin upgrade || log "Warning: proto plugin upgrade failed"
  fi

  # pkgx - run anything, anywhere package runner
  if command_exists pkgx; then
    log "Updating pkgx..."
    mutate pkgx --sync || log "Warning: pkgx sync failed"
  fi

  # Zinit (Zsh plugin manager)
  if [[ -d "$HOME/.local/share/zinit/zinit.git" ]]; then
    log "Updating Zinit..."
    mutate zinit self-update || log "Warning: zinit self-update failed"
    mutate zinit update --all || log "Warning: zinit update failed"
  fi

  # Antibody (Zsh plugin manager)
  if command_exists antibody; then
    log "Updating Antibody..."
    mutate antibody update || log "Warning: antibody update failed"
  fi

  # Antigen (Zsh plugin manager)
  if [[ -f "$HOME/.antigen/antigen.zsh" ]]; then
    log "Updating Antigen plugins..."
    # Antigen updates itself and plugins on next shell load
    mutate antigen update || log "Warning: antigen update failed"
  fi

  # Fisher (Fish shell plugin manager)
  if command_exists fisher; then
    log "Updating Fisher plugins..."
    mutate fisher update || log "Warning: fisher update failed"
  fi

  # Starship prompt
  if command_exists starship; then
    log "Starship detected (update via package manager)"
    # Starship is typically updated via package managers
  fi

  # tldr (tealdeer) — refresh offline page cache
  if command_exists tldr; then
    log "Updating tldr page cache..."
    mutate tldr --update || log "Warning: tldr --update failed"
  fi

  # jenv (Java version manager)
  if command_exists jenv; then
    log "Updating jenv..."
    if [[ -d "$HOME/.jenv/.git" ]]; then
      cd "$HOME/.jenv" && mutate git pull && cd - >/dev/null || log "Warning: jenv update failed"
    fi
  fi

  # goenv (Go version manager)
  if command_exists goenv; then
    log "Updating goenv..."
    if [[ -d "$(goenv root)/.git" ]]; then
      cd "$(goenv root)" && mutate git pull && cd - >/dev/null || log "Warning: goenv update failed"
    fi
  fi

  # nodenv (Node version manager)
  if command_exists nodenv; then
    log "Updating nodenv..."
    if [[ -d "$(nodenv root)/.git" ]]; then
      cd "$(nodenv root)" && mutate git pull && cd - >/dev/null || log "Warning: nodenv update failed"
    fi
    # Update node-build plugin if it exists
    if [[ -d "$(nodenv root)/plugins/node-build/.git" ]]; then
      cd "$(nodenv root)/plugins/node-build" && mutate git pull && cd - >/dev/null || log "Warning: node-build update failed"
    fi
  fi

  if command_exists rvm; then
    log "Updating rvm"
    mutate rvm get stable || log "Warning: rvm update failed"
    mutate rvm cleanup all || log "Warning: rvm cleanup failed"
  fi

  if ! _only_mode_active; then progress "Updating Ruby gems"; fi
  # A user-owned Ruby (Homebrew, rbenv, ...) needs no sudo, and sudo there
  # would leave root-owned files behind; only the system Ruby needs it.
  local gem_sudo="sudo"
  if command_exists gem; then
    local gem_dir
    gem_dir=$(gem env gemdir 2>/dev/null || true)
    if [[ -n "$gem_dir" && -w "$gem_dir" ]]; then gem_sudo=""; fi
  fi

  if command_exists gem && [[ -n "$gem_sudo" && -n "$UNATTENDED" && -z "${MOCK_MODE:-}" ]] && declare -F sudo >/dev/null; then
    # sudo is shadowed in this unattended run and gem's sudo call sits inside
    # $(...), where the skip counter would be lost: skip and count it here.
    SUDO_SKIPPED_COUNT=$((SUDO_SKIPPED_COUNT + 2))
    log "Skipped (needs sudo): sudo gem update"
    log "Skipped (needs sudo): sudo gem cleanup"
  elif command_exists gem; then
    log "Updating ruby gems..."

    local gem_output
    local gem_exit_code=0
    gem_output=$(mutate $gem_sudo gem update 2>&1) || gem_exit_code=$?

    if [[ $gem_exit_code -ne 0 ]]; then
      # Extract failed gem names and reasons
      local failed_gems=$(echo "$gem_output" | grep -oE "Error installing [^:]+:" | sed 's/Error installing //' | sed 's/://' | tr '\n' ', ' | sed 's/,$//')
      local ruby_version_issue=$(echo "$gem_output" | grep -q "requires Ruby version" && echo " (Ruby version incompatibility)")

      if [[ -n "$failed_gems" ]]; then
        log "Warning: gem update failed for: $failed_gems$ruby_version_issue"
      else
        log "Warning: gem update failed$ruby_version_issue"
      fi
    fi

    mutate $gem_sudo gem cleanup || log "Warning: gem cleanup failed"
  fi


  finish_run
}

# Container cleanup (Docker Desktop, OrbStack, Podman)
clean_containers() {
  if command_exists docker; then
    # Check if Docker daemon is actually running
    if ! docker info &>/dev/null; then
      log "Docker command found but daemon is not running (skipping cleanup)"
    else
      # Detect which container runtime is being used
      if pgrep -q "OrbStack"; then
        log "Cleaning up OrbStack containers..."
      elif command_exists podman && docker --version 2>/dev/null | grep -q "podman"; then
        log "Cleaning up Podman containers..."
      else
        log "Cleaning up Docker containers..."
      fi
      mutate docker system prune -af --volumes || log "Warning: docker system prune failed"
      progress "Pruning Docker builder cache"
      mutate docker builder prune -f || log "Warning: docker builder prune failed"
    fi
  elif command_exists podman; then
    # Podman without docker alias - check if running
    if ! podman info &>/dev/null; then
      log "Podman command found but service is not running (skipping cleanup)"
    else
      log "Cleaning up Podman containers..."
      mutate podman system prune -af --volumes || log "Warning: podman system prune failed"
    fi
  fi
}

# Post-update checks, notes, the end-of-run summary and the notification
finish_run() {
  # Post-update checks
  if ! _only_mode_active; then
    check_uptime
  fi

  # Offline, the weekly cache cleans (in the skipped tool updates) did not run
  if (( OFFLINE_RUN == 0 )); then
    mark_weekly_cache_clean_done
  fi

  if (( SUDO_SKIPPED_COUNT > 0 )); then
    # "N step(s) needing sudo were skipped" is parsed by show_status
    if [[ "$OSTYPE" == "darwin"* && $SUDOERS_ACTIVE -eq 0 ]]; then
      log "Note: $SUDO_SKIPPED_COUNT step(s) needing sudo were skipped; run htotheizzo manually to do them, or run --install-sudoers once so the daily run can do the routine ones"
    else
      log "Note: $SUDO_SKIPPED_COUNT step(s) needing sudo were skipped; run htotheizzo manually to do them"
    fi
  fi

  if (( PENDING_OS_UPDATES > 0 )); then
    # Only when the setting is reliably off: a missing key or unreadable
    # file means "can't tell", so no tip.
    local auto_install
    auto_install=$(defaults read /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates 2>/dev/null || true)
    if [[ "$auto_install" == "0" ]]; then
      log "Tip: turn on System Settings > General > Software Update > Automatic Updates so macOS installs its own updates"
    fi
  fi

  log "htotheizzo is complete, you got 99 problems but updates ain't one"

  # Show error summary
  show_error_summary
  show_brew_doctor_hint

  # Send completion notification
  local error_count=${#ERROR_LOG[@]}
  local extra=""
  if (( ${#BREW_DOCTOR_WARNINGS[@]} > 0 )); then extra+="; see brew doctor fixes"; fi
  if (( SUDO_SKIPPED_COUNT > 0 )); then extra+="; $SUDO_SKIPPED_COUNT admin step(s) skipped"; fi
  if (( PENDING_OS_UPDATES > 0 )); then extra+="; macOS updates pending"; fi
  if (( OFFLINE_RUN == 1 )); then extra+="; offline, downloads skipped"; fi
  if [[ $error_count -eq 0 ]]; then
    send_notification "htotheizzo" "All updates completed successfully$extra"
  else
    send_notification "htotheizzo" "Updates completed with $error_count warning(s)$extra"
  fi
}

# Setup commands (launchd agent, sudo rule, cron) change the system: in mock
# mode they are only logged.
_mock_setup_exit() {
  if [[ -n "${MOCK_MODE:-}" ]]; then
    _mock_log "Would run: htotheizzo.sh $1"
    exit 0
  fi
}

main() {
  # --mock/--dry-run applies whatever its position: `--uninstall-launchd --mock`
  # must not run the setup command before the mock flag is parsed.
  local arg
  for arg in "$@"; do
    case "$arg" in
      --mock|--dry-run) export MOCK_MODE=1 ;;
    esac
  done
  # Mock mode writes no log file, not even one named by an inherited LOG_FILE
  if [[ -n "${MOCK_MODE:-}" ]]; then unset LOG_FILE; fi

  # Parse command line arguments
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --install-cron|--install-launchd|--uninstall-launchd|--install-sudoers|--uninstall-sudoers)
        _mock_setup_exit "$1"
        ;;
    esac
    case "$1" in
      --mock|--dry-run)
        export MOCK_MODE=1
        log "Running in MOCK mode - commands will be logged but not executed"
        shift
        ;;
      --verbose|-v)
        export VERBOSE_MODE=1
        log "Running in verbose mode - full package manager output will be shown"
        shift
        ;;
      --install-cron)
        install_cron_job
        exit 0
        ;;
      --install-launchd)
        install_launchd_agent
        exit $?
        ;;
      --uninstall-launchd)
        uninstall_launchd_agent
        exit 0
        ;;
      --status)
        show_status
        exit 0
        ;;
      --install-sudoers)
        install_sudoers
        exit $?
        ;;
      --uninstall-sudoers)
        uninstall_sudoers
        exit $?
        ;;
      --unattended)
        export UNATTENDED=1
        shift
        ;;
      --create-snapshot)
        export CREATE_SNAPSHOT=1
        log "System snapshot will be created before updates"
        shift
        ;;
      --help|-h)
        help
        exit 0
        ;;
      *)
        echo "Unknown option: $1"
        help
        exit 1
        ;;
    esac
  done

  # Set up file logging (handled by setup_file_logging in update())
  # Don't use exec with tee here as it can cause hanging issues

  update
}

main "$@"
