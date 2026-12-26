#!/usr/bin/env bash

# Comprehensive test suite for htotheizzo
# Tests actual functionality, not just existence checks

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0

# Test directory
TEST_DIR=""

# ============================================================================
# SAFE ENVIRONMENT
# ============================================================================
# test.sh must never change anything on this Mac. Before the first test it
# builds, inside its own temp dir, a fake HOME and a PATH made only of:
#   stubs/    recording stubs for every tool htotheizzo.sh can change things
#             with (package managers, docker, open, osascript, sudo, ...)
#   safebin/  links to a short list of plain file and text utilities
# No /usr/bin, /bin, Homebrew or nvm dir is on PATH, so a call that gets past
# mock mode reaches a stub, never the real tool. Each stub call is appended to
# $HTZ_STUB_LOG; calls that would change something also go to
# $HTZ_STUB_MUTATIONS. assert_safe_env refuses to go on otherwise, and every
# run of htotheizzo.sh goes through htz, which checks it again.

# Tools that get a recording stub. git, plutil and defaults pass read-only
# calls through to the real tool (git rev-parse, plutil -extract, defaults read
# of a plist inside the test dir); everything else only records.
STUB_TOOLS=(
  brew npm npx pnpm yarn bun deno corepack nvm volta fnm node
  pip pip3 python python3 pipenv poetry pdm uv uvx pixi conda mamba
  gem ruby rvm rbenv pyenv goenv nodenv jenv tfenv cargo rustup go
  composer docker podman code mas claude kav omz apm asdf sdk flutter helm
  gh gcloud aws az kubectl port nix-env nix-channel mise proto pkgx zinit
  antibody antigen fisher starship tldr cpan snap flatpak apt apt-get
  journalctl rpi-update appimage appimageupdatetool AppImageUpdate
  open osascript softwareupdate sudo su killall pkill defaults tmutil mdutil
  diskutil purge dscacheutil launchctl xcode-select xcodebuild xcrun simctl
  pod security curl wget ssh scp rsync git plutil crontab tccutil pmset
  networksetup systemsetup shortcuts say notify-send nohup caffeinate
  codesign sqlite3 csreq ping
)

# Plain utilities test.sh and htotheizzo.sh need for real (they only read,
# or write where they are told to: inside the test dir)
SAFE_TOOLS=(
  awk basename bash cat chmod cmp comm cp cut date df diff dirname du env expr
  false find getconf grep gzip head id jq ln ls mkdir mktemp mv od pgrep printf
  readlink realpath rm rmdir sed seq sh shasum sleep sort stat sw_vers tail tee
  touch tr true uname uniq uptime wc which who xargs
)

# The stub every STUB_TOOLS name links to
write_stub() {
    cat > "$1" <<'STUB'
#!/bin/bash
# test.sh recording stub: see SAFE ENVIRONMENT in test.sh
tool=${0##*/}
call="$tool${*:+ $*}"
printf '%s\n' "$call" >> "${HTZ_STUB_LOG:-/dev/null}"
mutation() { printf '%s\n' "$call" >> "${HTZ_STUB_MUTATIONS:-/dev/null}"; exit 0; }
root="${HTZ_TEST_ROOT:-/nonexistent}"

case "$tool" in
  git)
    # Read-only subcommands run for real (fixtures are real repos)
    args=("$@"); i=0; sub=""
    while (( i < ${#args[@]} )); do
      case "${args[i]}" in
        -C|-c) i=$((i + 2)) ;;
        -*) i=$((i + 1)) ;;
        *) sub="${args[i]}"; break ;;
      esac
    done
    case "$sub" in
      ""|rev-parse|symbolic-ref|status|log|diff|show|rev-list|ls-files|describe|cat-file|merge-base)
        exec /usr/bin/git "$@" ;;
    esac
    mutation ;;
  plutil)
    case "${1:-}" in -lint|-extract|-p|-type) exec /usr/bin/plutil "$@" ;; esac
    mutation ;;
  defaults)
    if [[ "${1:-}" == read ]]; then
      if [[ "${2:-}" == "$root/"* && -n "${3:-}" ]]; then
        f="$2"; [[ "$f" == *.plist ]] || f="$f.plist"
        exec /usr/bin/plutil -extract "$3" raw -o - "$f"
      fi
      if [[ -n "${STUB_AUTO_UPDATE:-}" ]]; then echo "$STUB_AUTO_UPDATE"; exit 0; fi
      exit 1
    fi
    mutation ;;
  sudo)
    case "$*" in "-n true"|"-v"|"-k -n /usr/bin/true "*) exit 1 ;; esac
    mutation ;;
esac

# Read-only probes, some with canned output that sends the run down the
# longest path (outdated packages, installed plugins, ...)
case "$call" in
  *" --version"|*" -v"|*" -V"|*" version"|*" --help") echo "$tool 9.9.9 (stub)"; exit 0 ;;
  "brew --cache"*) echo "$HOME/Library/Caches/Homebrew"; exit 0 ;;
  "brew list --cask"*) echo "stubcask"; exit 0 ;;
  "brew info --cask"*) echo '{"target": "/Applications/StubCask.app"}'; exit 0 ;;
  "brew outdated"*|"brew list"*|"brew info"*|"brew uses"*|"brew config"*|"brew --prefix"*|"brew doctor"*) exit 0 ;;
  "brew bundle check"*) exit 1 ;;
  "npm outdated -g --depth=0 --json") echo '{"left-pad":{"current":"1.0.0"}}'; exit 0 ;;
  "npm outdated"*|"npm ls"*|"npm root"*) exit 0 ;;
  "pip freeze"*|"pip3 freeze"*) echo "requests==2.0.0"; exit 0 ;;
  "pip list"*|"pip3 list"*) exit 0 ;;
  "gem env gemdir") echo "$HOME/.gem"; exit 0 ;;
  "gem env"*|"gem list"*) exit 0 ;;
  "cargo install --list") printf 'cargo-update v1.0.0:\n    cargo-install-update\ncargo-cache v0.8.3:\n    cargo-cache\n'; exit 0 ;;
  "rustup check"*) exit 0 ;;
  "docker info"*|"podman info"*) exit 0 ;;
  "pyenv root"|"rbenv root"|"goenv root"|"nodenv root") echo "$HOME/.$tool"; exit 0 ;;
  "xcode-select -p"|"xcode-select --print-path") exit 2 ;;
  "xcodebuild -license check") exit 1 ;;
  "xcrun simctl help"*|"xcrun simctl list"*) exit 0 ;;
  "softwareupdate --list"*|"softwareupdate -l"*)
    printf '%b' "${STUB_SWU_LIST:-Software Update found the following new or updated software:\n* Label: Safari99-99\n\tTitle: Safari, Version: 99, Size: 1K, Recommended: YES,\n}"; exit 0 ;;
  "tmutil destinationinfo"*|"tmutil isexcluded"*|"tmutil status"*|"tmutil latestbackup"*|"tmutil listbackups"*|"tmutil listlocalsnapshots"*|"tmutil machinedirectory"*) exit 0 ;;
  "mdutil -s"*|"diskutil info"*|"diskutil list"*) exit 0 ;;
  "launchctl print"*|"launchctl list"*) exit 1 ;;
  "osascript -e application \""*"\" is running") echo false; exit 0 ;;
  "security find-generic-password"*) exit 44 ;;
  "curl -fsS "*"-o /dev/null https://"*) exit "${STUB_CURL_EXIT:-7}" ;;
  "ping "*) exit "${STUB_PING_EXIT:-2}" ;;
  "snap refresh --list"*|"snap list"*|"apt-get -s "*|"flatpak list"*) exit 0 ;;
  "pmset -g"*) echo "Now drawing from 'AC Power'"; exit 0 ;;
  "codesign --verify"*|"sqlite3 -readonly"*) exit 1 ;;
esac
mutation
STUB
    chmod +x "$1"
}

# Build the stub PATH and fake HOME under TEST_DIR and switch to them
init_safe_env() {
    # Real HOME, from the user database: HOME itself may already be fake
    REAL_HOME=$(eval echo "~$(id -un)")
    HTZ_TEST_ROOT="$TEST_DIR"
    local stubs="$TEST_DIR/stubs" safebin="$TEST_DIR/safebin" t src
    mkdir -p "$stubs" "$safebin" "$TEST_DIR/home" "$TEST_DIR/tmp"
    write_stub "$TEST_DIR/stub"
    for t in "${STUB_TOOLS[@]}"; do ln -s "$TEST_DIR/stub" "$stubs/$t"; done
    for t in "${SAFE_TOOLS[@]}"; do
        for src in "/usr/bin/$t" "/bin/$t"; do
            if [[ -x "$src" ]]; then ln -s "$src" "$safebin/$t"; break; fi
        done
    done
    HTZ_STUB_LOG="$TEST_DIR/stub_log"
    HTZ_STUB_MUTATIONS="$TEST_DIR/stub_mutations"
    : > "$HTZ_STUB_LOG"; : > "$HTZ_STUB_MUTATIONS"
    export HTZ_TEST_ROOT HTZ_STUB_LOG HTZ_STUB_MUTATIONS
    export PATH="$stubs:$safebin" HOME="$TEST_DIR/home" TMPDIR="$TEST_DIR/tmp"
    hash -r
}

# Exit 2 unless HOME and every PATH entry are inside TEST_DIR and every
# stubbed tool resolves to a stub. Called before every htotheizzo.sh run.
assert_safe_env() {
    local why="" p t
    if [[ -z "${HTZ_TEST_ROOT:-}" || "$HTZ_TEST_ROOT" != "$TEST_DIR" || ! -d "$TEST_DIR/stubs" ]]; then
        why+=" no-test-dir"
    fi
    [[ "$HOME" == "$TEST_DIR/"* ]] || why+=" HOME=$HOME"
    [[ -n "${REAL_HOME:-}" && "$HOME" != "$REAL_HOME" && "$HOME" != "$REAL_HOME/"* ]] || why+=" HOME-is-real"
    # An empty entry means "current directory" (the real repo); bash drops a
    # trailing one when splitting, so check for it here.
    [[ "$PATH" == :* || "$PATH" == *: || "$PATH" == *::* ]] && why+=" PATH-empty-entry"
    local IFS=:
    for p in $PATH; do
        [[ "$p" == "$TEST_DIR/"* ]] || why+=" PATH-entry=$p"
    done
    unset IFS
    for t in "${STUB_TOOLS[@]}"; do
        p=$(type -P "$t" 2>/dev/null || true)
        [[ "$p" == "$TEST_DIR/"* ]] || why+=" $t=${p:-missing}"
    done
    local _d _f
    while read -r _d _f t; do
        [[ "$_f" == *x* && -n "$t" ]] && why+=" exported-function=$t"
    done <<< "$(declare -F)"
    if [[ -n "$why" ]]; then
        echo "test.sh: refusing to run htotheizzo.sh outside its stub PATH and fake HOME:$why" >&2
        exit 2
    fi
}

# Run ./htotheizzo.sh (or the script given in HTZ_SCRIPT) inside the safe
# environment. Without MOCK_MODE it must be limited to selected sections
# (only_<name>=1) or be a command that changes nothing (--help, --status, ...).
htz() {
    assert_safe_env
    if [[ -z "${MOCK_MODE:-}" ]]; then
        local name only=""
        for name in $(compgen -e); do
            case "$name" in only_*) [[ "$name" =~ ^only_[a-z0-9_]+$ && -n "${!name}" ]] && only=1 ;; esac
        done
        case " $* " in
            *" --mock "*|*" --dry-run "*|*" --help "*|*" --status "*|*" --uninstall-sudoers "*) only=1 ;;
        esac
        if [[ -z "$only" ]]; then
            echo "test.sh: refusing a real (non-mock) run without only_<name>=1" >&2
            return 99
        fi
    fi
    "${HTZ_SCRIPT:-./htotheizzo.sh}" "$@"
}

# Run htotheizzo.sh with all package managers skipped (fast, safe for CI/tests).
# Keeps health checks, logging, and structural features active.
# Usage: run_htotheizzo_fast [extra args] > log 2>&1
run_htotheizzo_fast() {
    MOCK_MODE=1 skip_file_logging=1 \
    skip_softwareupdate=1 skip_xcode_select=1 \
    skip_disk_maintenance=1 skip_system_maintenance=1 \
    skip_spotlight="${skip_spotlight-1}" skip_launchpad=1 \
    skip_battery_check=1 \
    skip_brew=1 skip_mas=1 \
    skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
    skip_nvm=1 skip_nodenv=1 \
    skip_pip=1 skip_pip3=1 skip_pipenv=1 skip_poetry=1 skip_pdm=1 skip_uv=1 \
    skip_pyenv=1 skip_conda=1 skip_mamba=1 skip_pixi=1 \
    skip_gem=1 skip_rvm=1 skip_rbenv=1 \
    skip_rustup=1 skip_cargo=1 \
    skip_go=1 skip_goenv=1 \
    skip_composer=1 \
    skip_sdk=1 skip_jenv=1 \
    skip_docker=1 skip_podman=1 \
    skip_helm=1 skip_flutter=1 \
    skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
    skip_tfenv=1 \
    skip_gh=1 skip_gcloud=1 skip_az=1 \
    skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
    skip_sparkle=1 \
    skip_antibody=1 skip_zinit=1 skip_jenv=1 \
    skip_self_update=1 \
    skip_size_estimate=1 \
    htz "$@"
}

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

log_section() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo -e "${BLUE}$*${NC}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

log_test() {
    echo -e "${YELLOW}[TEST $TESTS_RUN]${NC} $*"
}

log_pass() {
    echo -e "${GREEN}[PASS]${NC} $*"
    TESTS_PASSED=$((TESTS_PASSED + 1))
}

log_fail() {
    echo -e "${RED}[FAIL]${NC} $*"
    TESTS_FAILED=$((TESTS_FAILED + 1))
}

# A test that could not run: neither a pass nor a failure, and counted
log_skip() {
    echo -e "${YELLOW}[SKIP]${NC} $*"
    TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
}

setup() {
    # Drop settings inherited from the caller's shell: they would change
    # what the runs below do (an exported only_x, LOG_FILE, ANTARES_DIR, ...)
    local name
    for name in $(compgen -e); do
        case "$name" in
            skip_*|only_*|force_*|spotlight_rebuild|MOCK_MODE|SKIP_SUDO|VERBOSE_MODE|UNATTENDED|CREATE_SNAPSHOT|\
            LOG_FILE|ANTARES_*|SPARKLE_APP_DIRS|HTOTHEIZZO_*|HOMEBREW_*|XDG_STATE_HOME|WEEKLY_CACHE_CLEAN_DAYS|STUB_*|TM_*|HTZ_*|\
            GIT_*|BASH_ENV|ENV|CDPATH|XDG_CONFIG_HOME|XDG_DATA_HOME|XDG_CACHE_HOME)
                # GIT_DIR from a git hook would point the fixture git calls at
                # the real repo; BASH_ENV runs in every child bash and could
                # put the real PATH back after assert_safe_env.
                unset "$name" ;;
        esac
    done
    # Exported bash functions (export -f sudo) run in every child bash before
    # PATH is searched, so a stub could be bypassed: stop exporting them.
    local _d _f
    while read -r _d _f name; do
        # shellcheck disable=SC2163  # unexport the function whose name is in $name
        [[ "$_f" == *x* && -n "$name" ]] && export -nf "$name"
    done <<< "$(declare -F)"
    TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/htotheizzo_test.XXXXXX")
    TEST_DIR=$(cd -P "$TEST_DIR" && pwd)
    trap cleanup EXIT
    log "Test directory: $TEST_DIR"
    init_safe_env
    assert_safe_env
    log "Safe environment: HOME=$HOME PATH=$PATH"
}

cleanup() {
    [[ -n "${TEST_KEEP:-}" ]] && { echo "kept $TEST_DIR"; return 0; }
    if [[ -n "$TEST_DIR" && -d "$TEST_DIR" ]]; then
        chmod -R u+rwx "$TEST_DIR" 2>/dev/null || true
        rm -rf "$TEST_DIR"
    fi
}

# Fixture factory for Sparkle-app update tests.
#
# Creates a minimal .app bundle with a SUFeedURL plist and a stub updates-apply.sh
# under a caller-supplied temp directory, so tests never touch /Applications or
# the real antares install.
#
# Usage:
#   make_sparkle_fixture <fixture_dir> [app_name] [feed_url]
#
# Outputs (relative to fixture_dir):
#   Applications/<app_name>.app/Contents/Info.plist  — contains SUFeedURL
#   antares/bin/updates-apply.sh                      — stub updater script
#   stub_args                                         — sentinel; each invocation
#                                                       of the stub appends its
#                                                       args here
#
# The stub respects two env vars the test may export before running htotheizzo:
#   STUB_SENTINEL   — path to the sentinel file (defaults to fixture_dir/stub_args)
#   STUB_EXIT_CODE  — exit code the stub should return (defaults to 0)
#
# Tests should set:
#   ANTARES_DIR="$fixture_dir/antares"
#   SPARKLE_APP_DIRS="$fixture_dir/Applications"
# Write <contents_dir>/Info.plist with a SUFeedURL. The script reads it with
# `defaults read <app>/Contents/Info SUFeedURL`; the defaults stub answers
# that with plutil, so the real defaults(1) is never run.
write_info_plist() {  # contents_dir  feed_url
    mkdir -p "$1"
    cat > "$1/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>SUFeedURL</key>
  <string>$2</string>
</dict>
</plist>
EOF
}

make_sparkle_fixture() {
    local fixture_dir="$1"
    local app_name="${2:-TestApp}"
    local feed_url="${3:-https://example.com/appcast.xml}"

    local app_contents="$fixture_dir/Applications/$app_name.app/Contents"
    local stub_path="$fixture_dir/antares/bin/updates-apply.sh"

    # Create directory structure
    mkdir -p "$app_contents"
    mkdir -p "$(dirname "$stub_path")"

    write_info_plist "$app_contents" "$feed_url"

    # Write stub updater — records args to sentinel, honours STUB_EXIT_CODE
    cat > "$stub_path" <<'STUB'
#!/usr/bin/env bash
_sentinel="${STUB_SENTINEL:-}"
if [[ -z "$_sentinel" ]]; then
    # Derive sentinel from our own location: <fixture>/antares/bin -> <fixture>/stub_args
    _sentinel="$(cd "$(dirname "$0")/../.." && pwd)/stub_args"
fi
echo "$@" >> "$_sentinel"
exit "${STUB_EXIT_CODE:-0}"
STUB
    chmod +x "$stub_path"
}

# ============================================================================
# SKIP FLAGS TESTS
# ============================================================================

test_skip_flags() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Skip flags prevent execution"

    local output
    output=$(skip_brew=1 skip_mas=1 skip_npm=1 skip_pip=1 \
        MOCK_MODE=1 skip_file_logging=1 \
        skip_softwareupdate=1 skip_disk_maintenance=1 skip_system_maintenance=1 \
        skip_spotlight=1 skip_launchpad=1 skip_xcode_select=1 \
        skip_battery_check=1 \
        htz 2>&1 || true)

    # Use || true: grep -c exits 1 on zero matches but still prints "0"
    local skipped_brew; skipped_brew=$(echo "$output" | grep -c "Skipped brew" || true)
    local skipped_mas;  skipped_mas=$(echo "$output"  | grep -c "Skipped mas"  || true)
    local skipped_npm;  skipped_npm=$(echo "$output"  | grep -c "Skipped npm"  || true)

    if [[ $skipped_brew -ge 1 ]] && [[ $skipped_mas -ge 1 ]] && [[ $skipped_npm -ge 1 ]]; then
        log_pass "Skip flags working correctly"
    else
        log_fail "Skip flags not working (brew:$skipped_brew mas:$skipped_mas npm:$skipped_npm)"
    fi
}

# ============================================================================
# MOCK MODE TESTS
# ============================================================================

test_mock_mode() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Mock mode executes without errors"

    local test_log="$TEST_DIR/mock_output.log"

    if run_htotheizzo_fast > "$test_log" 2>&1; then
        log_pass "Mock mode completed successfully"
    else
        log_fail "Mock mode failed with exit code $?"
    fi
}

test_health_checks() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Health checks run in mock mode"

    local test_log="$TEST_DIR/health_output.log"
    run_htotheizzo_fast > "$test_log" 2>&1

    local has_disk;    has_disk=$(grep -c "Checking disk space" "$test_log" || true)
    local has_network; has_network=$(grep -c "Checking network connectivity" "$test_log" || true)

    if [[ $has_disk -ge 1 ]] && [[ $has_network -ge 1 ]]; then
        log_pass "All health checks executed"
    else
        log_fail "Missing health checks (disk:$has_disk network:$has_network)"
    fi
}

test_error_tracking() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Error tracking and summary"

    local test_log="$TEST_DIR/error_output.log"
    run_htotheizzo_fast > "$test_log" 2>&1

    if grep -qi "updates completed" "$test_log"; then
        log_pass "Error summary displayed"
    else
        log_fail "No error summary found"
    fi
}

# ============================================================================
# CACHE CLEANUP TESTS
# ============================================================================

test_cache_find_pattern() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Cache cleanup finds all target files"

    local cache="$TEST_DIR/cache"
    mkdir -p "$cache"/{app1,app2}/{sub1,sub2}

    # Create test files
    touch "$cache/file.tmp"
    touch "$cache/file.cache"
    touch "$cache/file.log"
    touch "$cache/app1/nested.tmp"
    touch "$cache/app1/sub1/deep.cache"
    touch "$cache/app2/sub2/file.log"
    touch "$cache/keep.txt"
    touch "$cache/keep.dat"

    local found=$(find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f | wc -l | tr -d ' ')

    if [[ $found -eq 6 ]]; then
        log_pass "Found all 6 target files"
    else
        log_fail "Found $found files, expected 6"
    fi
}

test_cache_deletion() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Cache cleanup deletes only target files"

    local cache="$TEST_DIR/cache_del"
    mkdir -p "$cache"

    touch "$cache/delete.tmp"
    touch "$cache/delete.cache"
    touch "$cache/delete.log"
    touch "$cache/keep.txt"
    touch "$cache/keep.json"

    find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>/dev/null

    local remaining=$(find "$cache" -type f | wc -l | tr -d ' ')

    if [[ $remaining -eq 2 ]] && [[ -f "$cache/keep.txt" ]] && [[ -f "$cache/keep.json" ]]; then
        log_pass "Deleted 3 files, kept 2 safe files"
    else
        log_fail "Expected 2 files, found $remaining"
    fi
}

test_cache_performance() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Cache cleanup performance"

    local cache="$TEST_DIR/cache_perf"
    mkdir -p "$cache"/{dir1..20}/{sub1..5}

    for dir in "$cache"/*/; do
        for subdir in "$dir"/*/; do
            touch "$subdir/f.tmp" "$subdir/f.cache" "$subdir/f.log"
        done
    done

    local start=$(date +%s)
    find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>/dev/null
    local end=$(date +%s)
    local duration=$((end - start))

    local remaining=$(find "$cache" -type f | wc -l | tr -d ' ')

    if [[ $remaining -eq 0 ]] && [[ $duration -lt 5 ]]; then
        log_pass "Processed 300 files in ${duration}s"
    else
        log_fail "Took ${duration}s, ${remaining} files remaining"
    fi
}

test_timeout_functionality() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Timeout mechanism works"

    if ! command -v gtimeout >/dev/null 2>&1 && ! command -v timeout >/dev/null 2>&1; then
        log_skip "Timeout mechanism: no timeout command on the test PATH"
        return
    fi

    local timeout_cmd="timeout"
    command -v gtimeout >/dev/null 2>&1 && timeout_cmd="gtimeout"

    local script="$TEST_DIR/slow.sh"
    echo '#!/bin/bash' > "$script"
    echo 'sleep 10' >> "$script"
    chmod +x "$script"

    local start=$(date +%s)
    $timeout_cmd 2 "$script" 2>/dev/null || true
    local end=$(date +%s)
    local duration=$((end - start))

    if [[ $duration -le 3 ]]; then
        log_pass "Timeout killed process after ${duration}s"
    else
        log_fail "Timeout took ${duration}s (expected ~2s)"
    fi
}

test_timeout_skip_visible() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "A skipped test shows in the summary, not as a silent pass"

    local out plain fails="" bin="$TEST_DIR/timeout-bin"
    # In a subshell: the counters below are its own
    out=$(
        TESTS_RUN=0 TESTS_PASSED=0 TESTS_FAILED=0 TESTS_SKIPPED=0
        PATH="$TEST_DIR/stubs:$TEST_DIR/safebin"
        test_timeout_functionality
        print_summary
    ) || fails+=" exit=$?"
    plain=$(strip_ansi <<< "$out")
    [[ "$plain" == *"[SKIP] Timeout mechanism: no timeout command on the test PATH"* ]] || fails+=" no-skip-line"
    [[ "$plain" == *"Tests Skipped: 1"* ]] || fails+=" no-skip-count"
    [[ "$plain" == *"Tests Passed: 0"* && "$plain" == *"Tests Failed: 0"* ]] || fails+=" counted-as-pass-or-fail"
    [[ "$plain" == *"All tests passed! (1 skipped)"* ]] || fails+=" verdict-hides-skip"

    # With a timeout command the test runs and nothing is skipped
    mkdir -p "$bin"
    printf '#!/bin/bash\nexit 124\n' > "$bin/timeout"
    chmod +x "$bin/timeout"
    out=$(
        TESTS_RUN=0 TESTS_PASSED=0 TESTS_FAILED=0 TESTS_SKIPPED=0
        PATH="$bin:$TEST_DIR/stubs:$TEST_DIR/safebin"
        test_timeout_functionality
        print_summary
    ) || fails+=" exit2=$?"
    plain=$(strip_ansi <<< "$out")
    [[ "$plain" == *"Tests Passed: 1"* && "$plain" == *"Tests Skipped: 0"* ]] || fails+=" not-run-with-timeout"
    rm -rf "$bin"

    if [[ -z "$fails" ]]; then
        log_pass "Skip counted and named; a run with a timeout command passes"
    else
        log_fail "Visible skip:$fails"
    fi
}

test_empty_directory() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Handles empty directories"

    local cache="$TEST_DIR/empty"
    mkdir -p "$cache"

    local output
    output=$(find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>&1 || echo "error")

    if [[ "$output" != *"error"* ]]; then
        log_pass "Empty directory handled correctly"
    else
        log_fail "Error with empty directory"
    fi
}

test_permissions() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Handles permission errors gracefully"

    local cache="$TEST_DIR/perms"
    mkdir -p "$cache/ro"
    touch "$cache/ro/file.tmp"
    chmod 000 "$cache/ro"

    local exit_code=0
    find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>/dev/null || exit_code=$?

    chmod 755 "$cache/ro"

    if [[ $exit_code -eq 0 ]] || [[ $exit_code -eq 1 ]]; then
        log_pass "Permission errors handled gracefully"
    else
        log_fail "Unexpected exit code: $exit_code"
    fi
}

# Load _run_cleanup and _path_size from htotheizzo.sh with a log() that
# records into $CLEANUP_LOG (issue #28).
load_cleanup_helpers() {
    CLEANUP_LOG="$TEST_DIR/cleanup.log"
    : > "$CLEANUP_LOG"
    SUITE_LOG_FN=$(declare -f log)
    log() { echo "$1" >> "$CLEANUP_LOG"; }
    eval "$(sed -n '/^_path_size() {/,/^}/p; /^_kill_tree() {/,/^}/p; /^_run_with_limit() {/,/^}/p; /^_run_cleanup() {/,/^}/p' htotheizzo.sh)"
}

# Put the suite's own log() back after a helper test
restore_suite_log() {
    eval "$SUITE_LOG_FN"
}

test_run_cleanup_outcomes() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "_run_cleanup tells timeouts, protected folders and real errors apart"

    load_cleanup_helpers
    local dir="$TEST_DIR/run_cleanup"
    mkdir -p "$dir/locked" "$dir/open"
    touch "$dir/open/a.tmp" "$dir/locked/b.tmp"
    chmod 000 "$dir/locked"

    local fails=""
    _run_cleanup "Perm case" 10 find "$dir" -name "*.tmp" -type f -delete
    grep -q "^Warning:" "$CLEANUP_LOG" && fails+=" perm-case-warned"
    grep -q "Perm case: skipped 1 protected item(s).*(locked...)" "$CLEANUP_LOG" || fails+=" perm-case-not-reported"
    [[ -f "$dir/open/a.tmp" ]] && fails+=" readable-file-not-deleted"
    chmod 755 "$dir/locked"

    : > "$CLEANUP_LOG"
    _run_cleanup "Slow case" 1 sleep 5
    grep -q "^Warning: Slow case timed out after 1s$" "$CLEANUP_LOG" || fails+=" timeout-not-reported"

    : > "$CLEANUP_LOG"
    _run_cleanup "Error case" 10 sh -c 'echo "disk on fire" >&2; exit 3'
    grep -q "^Warning: Error case failed (exit 3): disk on fire$" "$CLEANUP_LOG" || fails+=" error-not-reported"

    : > "$CLEANUP_LOG"
    _run_cleanup "Clean case" 10 true
    [[ -s "$CLEANUP_LOG" ]] && fails+=" success-logged-something"
    restore_suite_log

    if [[ -z "$fails" ]]; then
        log_pass "Each outcome logged correctly"
    else
        log_fail "Wrong reporting:$fails ($(tr '\n' '|' < "$CLEANUP_LOG"))"
    fi
}

test_path_size_partial() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "_path_size keeps du's total when a subfolder is unreadable"

    load_cleanup_helpers
    local dir="$TEST_DIR/size_partial"
    mkdir -p "$dir/locked"
    head -c 20000 /dev/zero > "$dir/data.bin"
    chmod 000 "$dir/locked"
    local size
    size=$(_path_size "$dir")
    chmod 755 "$dir/locked"
    restore_suite_log

    if [[ "$size" =~ ^[0-9.,]+[BKMGTP]$ ]]; then
        log_pass "Reported size: $size"
    else
        log_fail "Got '$size'"
    fi
}

# ============================================================================
# CLI FLAGS TESTS
# ============================================================================

test_help_flag() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Help flag displays usage"

    # Capture all output first to avoid SIGPIPE from grep -q exiting early
    local output
    output=$(htz --help 2>&1)
    if echo "$output" | grep -q "comprehensive system update"; then
        log_pass "Help text displays correctly"
    else
        log_fail "Help text missing or incorrect"
    fi
}

test_dry_run_flag() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Dry-run/mock flag works"

    # Capture all output first to avoid SIGPIPE from head -20 exiting early
    local output
    output=$(skip_file_logging=1 skip_softwareupdate=1 skip_disk_maintenance=1 \
        skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 skip_xcode_select=1 \
        htz --mock 2>&1)

    if echo "$output" | grep -q "MOCK mode"; then
        log_pass "Mock mode flag works"
    else
        log_fail "Mock mode flag not working"
    fi
}

test_gsd_only_mode() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "GSD update respects only_ mode and skip_gsd"

    local home; home=$(mktemp -d "$TMPDIR/gsd.XXXXXX")
    mkdir -p "$home/.claude"
    : > "$home/.claude/gsd-file-manifest.json"
    local ran="[MOCK] Would run: claude --dangerously-skip-permissions --print /gsd-update"
    local out fails=""

    out=$(HOME="$home" MOCK_MODE=1 skip_file_logging=1 only_brew=1 htz 2>&1) || fails+=" exit1=$?"
    [[ "$out" == *"/gsd-update"* ]] && fails+=" ran-under-only_brew"
    out=$(HOME="$home" MOCK_MODE=1 skip_file_logging=1 only_claude=1 htz 2>&1) || fails+=" exit2=$?"
    [[ "$out" == *"/gsd-update"* ]] && fails+=" ran-under-only_claude"
    out=$(HOME="$home" MOCK_MODE=1 skip_file_logging=1 only_gsd=1 htz 2>&1) || fails+=" exit3=$?"
    [[ "$out" == *"$ran"* ]] || fails+=" not-run-under-only_gsd"
    # shellcheck disable=SC2119  # no extra args for htotheizzo.sh
    out=$(HOME="$home" run_htotheizzo_fast 2>&1) || fails+=" exit4=$?"
    [[ "$out" == *"$ran"* ]] || fails+=" not-run-in-full-run"
    # shellcheck disable=SC2119
    out=$(HOME="$home" skip_gsd=1 run_htotheizzo_fast 2>&1) || fails+=" exit5=$?"
    [[ "$out" == *"/gsd-update"* ]] && fails+=" ran-with-skip_gsd"
    [[ "$out" == *"Skipped gsd"* ]] || fails+=" no-skip-log"

    rm -rf "$home"

    if [[ -z "$fails" ]]; then
        log_pass "GSD runs in full and only_gsd runs, not in other only_ runs or with skip_gsd"
    else
        log_fail "GSD gate:$fails"
    fi
}

# ============================================================================
# INTEGRATION TEST
# ============================================================================

test_full_integration() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Full integration: cache cleanup end-to-end"

    local cache="$TEST_DIR/integration"
    mkdir -p "$cache"/{app1,app2,app3}/{sub1,sub2}

    for dir in "$cache"/*; do
        for subdir in "$dir"/*; do
            touch "$subdir/temp.tmp"
            touch "$subdir/data.cache"
            touch "$subdir/debug.log"
            touch "$subdir/keep.dat"
            touch "$subdir/keep.json"
        done
    done

    local before=$(find "$cache" -type f | wc -l | tr -d ' ')
    local target=$(find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f | wc -l | tr -d ' ')
    local safe=$(find "$cache" \( -name "*.dat" -o -name "*.json" \) -type f | wc -l | tr -d ' ')

    # Cleanup
    if command -v gtimeout >/dev/null 2>&1; then
        gtimeout 10 find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>/dev/null || true
    elif command -v timeout >/dev/null 2>&1; then
        timeout 10 find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>/dev/null || true
    else
        find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f -delete 2>/dev/null || true
    fi

    local after=$(find "$cache" -type f | wc -l | tr -d ' ')
    local remaining_target=$(find "$cache" \( -name "*.tmp" -o -name "*.cache" -o -name "*.log" \) -type f | wc -l | tr -d ' ')

    if [[ $remaining_target -eq 0 ]] && [[ $after -eq $safe ]]; then
        log_pass "Integration test: deleted $target files, kept $safe files"
    else
        log_fail "Integration failed: $remaining_target target files remaining"
    fi
}

# ============================================================================
# SPARKLE APP UPDATES TESTS
# ============================================================================

test_sparkle_skip_flag() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "skip_sparkle=1 bypasses Sparkle section"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "TestApp" "https://example.com/appcast.xml"
    local sentinel="$fixture_dir/stub_args"

    local output
    output=$(ANTARES_DIR="$fixture_dir/antares" \
             SPARKLE_APP_DIRS="$fixture_dir/Applications" \
             STUB_SENTINEL="$sentinel" \
             skip_sparkle=1 MOCK_MODE=1 skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)

    local skipped; skipped=$(echo "$output" | grep -c "Skipped sparkle" || true)
    local stub_invoked=0; [[ -f "$sentinel" ]] && stub_invoked=1

    rm -rf "$fixture_dir"

    if [[ $skipped -ge 1 && $stub_invoked -eq 0 ]]; then
        log_pass "skip_sparkle bypasses section and never invokes updater"
    else
        log_fail "skip_sparkle failed (skipped:$skipped stub_invoked:$stub_invoked)"
    fi
}

test_sparkle_missing_antares() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Missing antares updater skips cleanly without warning"

    local empty_dir; empty_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    local output
    output=$(ANTARES_DIR="$empty_dir" \
             MOCK_MODE=1 skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)

    rm -rf "$empty_dir"

    local has_progress; has_progress=$(echo "$output" | grep -c "Updating Sparkle apps" || true)
    local has_skip; has_skip=$(echo "$output" | grep -c "Antares updater not found" || true)
    local has_warning; has_warning=$(echo "$output" | grep -c "Warning:.*[Ss]parkle" || true)

    if [[ $has_progress -ge 1 && $has_skip -ge 1 && $has_warning -eq 0 ]]; then
        log_pass "Missing antares skips cleanly with no warning"
    else
        log_fail "Missing antares handling failed (progress:$has_progress skip:$has_skip warning:$has_warning)"
    fi
}

test_sparkle_mock_mode() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "MOCK_MODE never invokes the Sparkle updater"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "MockApp" "https://example.com/appcast.xml"
    local sentinel="$fixture_dir/stub_args"

    local output
    output=$(ANTARES_DIR="$fixture_dir/antares" \
             SPARKLE_APP_DIRS="$fixture_dir/Applications" \
             STUB_SENTINEL="$sentinel" \
             MOCK_MODE=1 skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)

    local has_mock; has_mock=$(echo "$output" | grep -c "\[MOCK\] Would update Sparkle app" || true)
    local stub_invoked=0; [[ -f "$sentinel" ]] && stub_invoked=1

    rm -rf "$fixture_dir"

    if [[ $has_mock -ge 1 && $stub_invoked -eq 0 ]]; then
        log_pass "MOCK_MODE logs intent and never invokes stub"
    else
        log_fail "MOCK_MODE failed (mock_log:$has_mock stub_invoked:$stub_invoked)"
    fi
}

test_sparkle_delegation() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Only valid-feed apps delegated; absolute path passed to updater"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "GoodApp" "https://example.com/appcast.xml"
    # Add a second app with non-http feed -- should be silently skipped
    write_info_plist "$fixture_dir/Applications/BadApp.app/Contents" "file:///local/feed.xml"
    local sentinel="$fixture_dir/stub_args"

    local output
    output=$(ANTARES_DIR="$fixture_dir/antares" \
             SPARKLE_APP_DIRS="$fixture_dir/Applications" \
             STUB_SENTINEL="$sentinel" \
             MOCK_MODE='' only_sparkle=1 HOME="$fixture_dir/home" skip_notifications=1 \
             SKIP_SUDO=1 \
             skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)

    local invocation_count=0
    [[ -f "$sentinel" ]] && invocation_count=$(wc -l < "$sentinel" | tr -d ' ')

    local good_app_path="$fixture_dir/Applications/GoodApp.app"
    local good_invoked=0
    [[ -f "$sentinel" ]] && grep -qF "$good_app_path" "$sentinel" && good_invoked=1

    local bad_invoked=0
    [[ -f "$sentinel" ]] && grep -q "BadApp" "$sentinel" && bad_invoked=1

    rm -rf "$fixture_dir"

    if [[ $invocation_count -eq 1 && $good_invoked -eq 1 && $bad_invoked -eq 0 ]]; then
        log_pass "Stub invoked once with absolute GoodApp path; BadApp skipped"
    else
        log_fail "Delegation failed (invocations:$invocation_count good:$good_invoked bad:$bad_invoked)"
    fi
}

test_sparkle_antares_ignore() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "App in antares' updates-ignore.txt is skipped, others still update"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "IgnoredApp" "https://example.com/appcast.xml"
    write_info_plist "$fixture_dir/Applications/KeptApp.app/Contents" "https://example.com/appcast.xml"
    local sentinel="$fixture_dir/stub_args"

    local antares_home="$fixture_dir/antares-home"
    mkdir -p "$antares_home"
    # Case differs from the fixture's app name on purpose: matching must be
    # case-insensitive, same as antares' own _drop_ignored.
    printf '# comment, skipped\nignoredapp\tpinned for a test\n' > "$antares_home/updates-ignore.txt"

    local output
    output=$(ANTARES_DIR="$fixture_dir/antares" \
             ANTARES_HOME="$antares_home" \
             SPARKLE_APP_DIRS="$fixture_dir/Applications" \
             STUB_SENTINEL="$sentinel" \
             MOCK_MODE='' only_sparkle=1 HOME="$fixture_dir/home" skip_notifications=1 \
             SKIP_SUDO=1 \
             skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)

    local invocation_count=0
    [[ -f "$sentinel" ]] && invocation_count=$(wc -l < "$sentinel" | tr -d ' ')

    local kept_invoked=0
    [[ -f "$sentinel" ]] && grep -qF "$fixture_dir/Applications/KeptApp.app" "$sentinel" && kept_invoked=1

    local ignored_invoked=0
    [[ -f "$sentinel" ]] && grep -qi "IgnoredApp" "$sentinel" && ignored_invoked=1

    local logged_skip; logged_skip=$(echo "$output" | grep -c "ignored via antares.*IgnoredApp" || true)

    rm -rf "$fixture_dir"

    if [[ $invocation_count -eq 1 && $kept_invoked -eq 1 && $ignored_invoked -eq 0 && $logged_skip -ge 1 ]]; then
        log_pass "IgnoredApp skipped (case-insensitive), KeptApp still delegated"
    else
        log_fail "Antares ignore handling failed (invocations:$invocation_count kept:$kept_invoked ignored:$ignored_invoked logged:$logged_skip)"
    fi
}

test_sparkle_no_apps_found() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Empty app dir produces 'No Sparkle apps found' log"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    # Create antares stub so we pass the updater-exists check
    mkdir -p "$fixture_dir/antares/bin"
    printf '#!/usr/bin/env bash\n' > "$fixture_dir/antares/bin/updates-apply.sh"
    chmod +x "$fixture_dir/antares/bin/updates-apply.sh"
    # Empty apps dir
    local apps_dir="$fixture_dir/Applications"
    mkdir -p "$apps_dir"

    local output
    output=$(ANTARES_DIR="$fixture_dir/antares" \
             SPARKLE_APP_DIRS="$apps_dir" \
             MOCK_MODE='' only_sparkle=1 HOME="$fixture_dir/home" skip_notifications=1 \
             SKIP_SUDO=1 \
             skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)

    rm -rf "$fixture_dir"

    local has_no_apps; has_no_apps=$(echo "$output" | grep -c "No Sparkle apps found" || true)

    if [[ $has_no_apps -ge 1 ]]; then
        log_pass "No Sparkle apps found log produced for empty dir"
    else
        log_fail "Expected 'No Sparkle apps found' not found in output"
    fi
}

test_sparkle_failure_tolerance() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Per-app failure logged as warning and run continues"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "FailApp" "https://example.com/appcast.xml"
    local sentinel="$fixture_dir/stub_args"

    local output exit_code
    output=$(ANTARES_DIR="$fixture_dir/antares" \
             SPARKLE_APP_DIRS="$fixture_dir/Applications" \
             STUB_SENTINEL="$sentinel" \
             STUB_EXIT_CODE=1 \
             MOCK_MODE='' only_sparkle=1 HOME="$fixture_dir/home" skip_notifications=1 \
             SKIP_SUDO=1 \
             skip_file_logging=1 \
             skip_softwareupdate=1 skip_xcode_select=1 skip_disk_maintenance=1 \
             skip_system_maintenance=1 skip_spotlight=1 skip_launchpad=1 \
             skip_battery_check=1 skip_brew=1 skip_mas=1 \
             skip_npm=1 skip_yarn=1 skip_pnpm=1 skip_bun=1 skip_deno=1 \
             skip_nvm=1 skip_nodenv=1 skip_pip=1 skip_pip3=1 skip_pipenv=1 \
             skip_poetry=1 skip_pdm=1 skip_uv=1 skip_pyenv=1 skip_conda=1 \
             skip_mamba=1 skip_pixi=1 skip_gem=1 skip_rvm=1 skip_rbenv=1 \
             skip_rustup=1 skip_cargo=1 skip_go=1 skip_goenv=1 skip_composer=1 \
             skip_sdk=1 skip_jenv=1 skip_docker=1 skip_podman=1 skip_helm=1 \
             skip_flutter=1 skip_asdf=1 skip_mise=1 skip_proto=1 skip_pkgx=1 \
             skip_tfenv=1 skip_gh=1 skip_gcloud=1 skip_az=1 \
             skip_pod=1 skip_kav=1 skip_apm=1 skip_fisher=1 \
             skip_antibody=1 skip_zinit=1 skip_self_update=1 skip_size_estimate=1 \
             htz 2>&1 || true)
    exit_code=$?

    rm -rf "$fixture_dir"

    local has_warning; has_warning=$(echo "$output" | grep -c "Warning: Sparkle update failed" || true)
    local has_summary; has_summary=$(echo "$output" | grep -ci "updates completed with.*warning" || true)

    if [[ $has_warning -ge 1 && $exit_code -eq 0 && $has_summary -ge 1 ]]; then
        log_pass "Failure logged as warning, run exits 0, summary shows warning count"
    else
        log_fail "Failure tolerance failed (warning:$has_warning exit:$exit_code summary:$has_summary)"
    fi
}

test_sparkle_regression() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Existing fast-path tests unaffected by Sparkle addition"

    local test_log="$TEST_DIR/regression_output.log"
    if run_htotheizzo_fast > "$test_log" 2>&1; then
        log_pass "Fast-path (with skip_sparkle=1) completes successfully"
    else
        log_fail "Fast-path regression: htotheizzo.sh exited non-zero"
    fi
}

# A brew that behaves like the real one for the two cask probes:
#   STUB_CASKS       cask names "brew list --cask" prints (empty: no casks)
#   STUB_INFO        JSON "brew info --cask --json=v2 <names>" prints
#   STUB_CATALOG     what it prints with no names (real brew: every cask)
#   STUB_LIST_FAILS  "brew list --cask" exits 1
#   STUB_INFO_FAILS  every "brew info" with names exits 1
# A cask named "gone" is unavailable: any "brew info" naming it exits 1.
make_cask_brew_stub() {  # bin_dir
    mkdir -p "$1"
    cat > "$1/brew" <<'STUB'
#!/bin/bash
case "$*" in
  "list --cask"*)
    [[ -n "${STUB_LIST_FAILS:-}" ]] && exit 1
    for c in ${STUB_CASKS:-}; do echo "$c"; done ;;
  "info --cask --json=v2")
    [[ -n "${STUB_CATALOG:-}" ]] && printf '%s\n' "$STUB_CATALOG" ;;
  "info --cask --json=v2 "*)
    if [[ -n "${STUB_INFO_FAILS:-}" || " $* " == *" gone "* ]]; then
      echo "Error: Cask 'gone' is unavailable" >&2
      exit 1
    fi
    # A cask without an app: results must add up, not replace each other
    if [[ "$*" == *" --json=v2 plain" ]]; then echo '{}'; exit 0; fi
    printf '%s\n' "${STUB_INFO:-}" ;;
esac
exit 0
STUB
    chmod +x "$1/brew"
}

test_sparkle_cask_probe() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Sparkle survives zero casks, casks without apps and a failing brew"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "CaskApp"
    make_cask_brew_stub "$fixture_dir/bin"
    local target="{\"target\": \"$fixture_dir/Applications/CaskApp.app\"}"
    local updated="[MOCK] Would update Sparkle app: CaskApp"
    local fails="" label out rc

    # Each case is a label followed by the stub settings
    local -a settings
    for label in no-casks no-casks-catalog font-casks info-fails list-fails cask-app one-bad-cask; do
        case "$label" in
            no-casks)         settings=(STUB_CASKS=) ;;
            no-casks-catalog) settings=(STUB_CASKS= "STUB_CATALOG=$target") ;;
            font-casks)       settings=(STUB_CASKS=font-x 'STUB_INFO={"font": ["x.ttf"]}') ;;
            info-fails)       settings=("STUB_CASKS=one two" STUB_INFO_FAILS=1) ;;
            list-fails)       settings=(STUB_LIST_FAILS=1 "STUB_CATALOG=$target") ;;
            cask-app)         settings=("STUB_CASKS=caskapp other" "STUB_INFO=$target") ;;
            one-bad-cask)     settings=("STUB_CASKS=gone caskapp plain" "STUB_INFO=$target") ;;
        esac
        out=$(
            export "${settings[@]}"
            PATH="$fixture_dir/bin:$PATH" ANTARES_DIR="$fixture_dir/antares" \
                SPARKLE_APP_DIRS="$fixture_dir/Applications" \
                HOME="$fixture_dir/home" MOCK_MODE=1 skip_file_logging=1 \
                only_sparkle=1 only_brew=1 htz 2>&1
        ) && rc=0 || rc=$?

        [[ $rc -eq 0 ]] || fails+=" $label:exit=$rc"
        [[ "$out" == *"Updates completed"* || "$out" == *"All updates completed"* ]] || fails+=" $label:no-summary"
        if [[ "$label" == cask-app || "$label" == one-bad-cask ]]; then
            [[ "$out" == *"already kept current by Homebrew cask: CaskApp"* ]] || fails+=" $label:not-skipped"
            [[ "$out" == *"$updated"* ]] && fails+=" $label:updated-twice"
        else
            [[ "$out" == *"$updated"* ]] || fails+=" $label:not-updated"
        fi
        case "$label" in
            info-fails) [[ "$out" == *"  1. Warning: brew info failed for cask(s) one, two:"* ]] || fails+=" $label:no-warning" ;;
            one-bad-cask) [[ "$out" == *"  1. Warning: brew info failed for cask(s) gone:"*"(Error: Cask 'gone' is unavailable)"* ]] || fails+=" $label:no-warning" ;;
            list-fails) [[ "$out" == *"  1. Warning: brew list --cask failed"* ]] || fails+=" $label:no-warning" ;;
            *) [[ "$out" == *"Warning: brew "* ]] && fails+=" $label:warned" ;;
        esac
    done

    rm -rf "$fixture_dir"

    if [[ -z "$fails" ]]; then
        log_pass "Run goes on in every case; a bad cask keeps the others filtered; brew failures warn"
    else
        log_fail "Sparkle cask probe:$fails"
    fi
}

# ============================================================================
# MOCK MODE CONTAINMENT TESTS
# ============================================================================

test_safe_env_refuses() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "test.sh refuses to run htotheizzo.sh outside its stub PATH and fake HOME"

    local fails="" out rc
    out=$(PATH="$PATH:/usr/bin:/bin" htz --help 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 2 && "$out" == *"refusing"*"PATH-entry=/usr/bin"* ]] || fails+=" system-path($rc)"
    out=$(PATH="$PATH:" htz --help 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 2 && "$out" == *"PATH-empty-entry"* ]] || fails+=" empty-path-entry($rc)"
    out=$(HOME="$REAL_HOME" htz --help 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 2 && "$out" == *"refusing"*"HOME"* ]] || fails+=" real-home($rc)"
    local brew_link="$TEST_DIR/stubs/brew"
    mv "$brew_link" "$TEST_DIR/brew.off"
    out=$(htz --help 2>&1) && rc=0 || rc=$?
    mv "$TEST_DIR/brew.off" "$brew_link"
    [[ $rc -eq 2 && "$out" == *"brew=missing"* ]] || fails+=" missing-stub($rc)"
    out=$(only_x='' htz 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 99 && "$out" == *"without only_"* ]] || fails+=" real-run-not-refused($rc)"
    # An exported function would run in the child bash before the stub
    # shellcheck disable=SC2329  # sudo is only exported, never called here
    out=$(sudo() { :; }; export -f sudo; htz --help 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 2 && "$out" == *"exported-function=sudo"* ]] || fails+=" exported-function($rc)"

    if [[ -z "$fails" ]]; then
        log_pass "Refuses a system PATH, the real HOME, a missing stub, an exported function and an unscoped real run"
    else
        log_fail "Safe environment checks:$fails"
    fi
}

test_only_mode_detection() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "_only_mode_active is reliable under pipefail with a large environment"

    local result results="" shell
    sed -n '/^_only_mode_active() {/,/^}/p' htotheizzo.sh > "$TEST_DIR/only_mode_fn.sh"
    cat > "$TEST_DIR/only_mode_check.sh" <<'EOF'
        set -euo pipefail
        eval "$(cat "$1")"
        # ~600 KB of environment (under ARG_MAX) around the only_ var:
        # env | grep -q used to die of SIGPIPE here and report "no only_
        # mode", so every section ran.
        pad=$(head -c 2000 /dev/zero | tr '\0' x)
        for i in $(seq 1 150); do export "a_pad_$i=$pad" "z_pad_$i=$pad"; done
        r=""
        export only_brew=1
        for i in $(seq 1 20); do _only_mode_active && r+="y" || r+="n"; done
        r+=" "
        export only_brew=
        _only_mode_active && r+="empty-counted " || true
        unset only_brew
        # shellcheck disable=SC2034  # set on purpose, not exported
        only_local=1
        _only_mode_active && r+="unexported-counted " || true
        export only_pip3=1
        _only_mode_active || r+="digit-name-missed "
        echo "$r"
EOF
    # The script runs under /bin/bash (3.2 on macOS): check that one too.
    for shell in "$BASH" /bin/bash; do
        [[ -x "$shell" ]] || continue
        result=$("$shell" "$TEST_DIR/only_mode_check.sh" "$TEST_DIR/only_mode_fn.sh" 2>&1) || true
        [[ "$result" == "yyyyyyyyyyyyyyyyyyyy " ]] || results+=" $shell:'$result'"
    done

    # Through the whole script: with only_brew=1 and a large environment,
    # brew runs (as [MOCK]) and nothing else does.
    local out
    out=$(
        pad=$(head -c 2000 /dev/zero | tr '\0' x)
        for i in $(seq 1 150); do export "a_pad_$i=$pad" "z_pad_$i=$pad"; done
        MOCK_MODE=1 only_brew=1 htz 2>&1
    ) || results+=" full-run-exit=$?"
    [[ "$out" == *"[MOCK] Would run: brew upgrade"* ]] || results+=" brew-not-run"
    [[ "$out" == *"docker system prune"* || "$out" == *"npm install -g"* ]] && results+=" other-sections-ran"

    if [[ -z "$results" ]]; then
        log_pass "only_ mode detected 20/20 times (also /bin/bash); empty, unexported and digit names handled; only_brew=1 runs brew only"
    else
        log_fail "Unreliable only_ detection:$results"
    fi
}

# Fake HOME and fixtures that send a full run down every path the stubs can
# reach: caches to clean, version-manager checkouts to pull, plugins to update,
# an antares checkout and a Sparkle app.
make_containment_fixture() {
    local h="$HOME" root="$TEST_DIR/contain" d
    mkdir -p "$root"
    for d in Library/Caches/Firefox/cache2 Library/Caches/Google/Chrome/Cache \
             Library/Caches/com.apple.Safari Library/Caches/SomeApp \
             .gradle/caches .cargo/registry/cache .cargo/registry/src \
             .tmux/plugins/tpm/bin .local/share/zinit/zinit.git .antigen \
             .pyenv/.git .rbenv/.git .rbenv/plugins/ruby-build/.git .goenv/.git \
             .nodenv/.git .nodenv/plugins/node-build/.git .tfenv/.git .jenv/.git \
             .claude .gem; do
        mkdir -p "$h/$d"
    done
    touch "$h/Library/Caches/Firefox/a.tmp" "$h/Library/Caches/Firefox/cache2/entry" \
          "$h/Library/Caches/Google/Chrome/b.tmp" "$h/Library/Caches/Google/Chrome/Cache/entry" \
          "$h/Library/Caches/com.apple.Safari/Cache.db" "$h/Library/Caches/SomeApp/c.log" \
          "$h/.gradle/caches/x.jar" "$h/.cargo/registry/cache/x.crate" "$h/.cargo/registry/src/x.rs" \
          "$h/.antigen/antigen.zsh" "$h/.claude/gsd-file-manifest.json"
    echo 'brew "jq"' > "$h/.Brewfile"
    ln -s "$TEST_DIR/stub" "$h/.tmux/plugins/tpm/bin/update_plugins"

    # antares: a clone with origin/HEAD, on its default branch, clean
    local g=(/usr/bin/git -c user.name=test -c user.email=test@example.invalid -c init.defaultBranch=main)
    mkdir -p "$root/antares-src/bin"
    ln -s "$TEST_DIR/stub" "$root/antares-src/bin/install.sh"
    ln -s "$TEST_DIR/stub" "$root/antares-src/bin/updates-apply.sh"
    "${g[@]}" -C "$root/antares-src" init -q
    "${g[@]}" -C "$root/antares-src" add -A
    "${g[@]}" -C "$root/antares-src" commit -qm fixture
    "${g[@]}" clone -q --bare "$root/antares-src" "$root/antares.git"
    "${g[@]}" clone -q "$root/antares.git" "$root/antares"
    write_info_plist "$root/Applications/SomeSparkleApp.app/Contents" "https://example.com/appcast.xml"
    mkdir -p "$root/antares-home"
}

# Every file and dir under the fake HOME and the fixtures, with size and mtime
containment_snapshot() {
    # .git internals left out: git status may refresh an index
    find "$HOME" "$TEST_DIR/contain" "$TMPDIR" -name .git -prune -o -exec stat -f '%N %z %m %p' {} + | sort
    # The script runs from the repo (main cd's to its own dir): a relative-path
    # mutation would land in the checkout. .git, node_modules and nested
    # worktrees left out (git status may refresh an index; size).
    find "$PWD" \( -name .git -o -name node_modules -o -name .claude \) -prune -o -exec stat -f '%N %z %m %p' {} + | sort
    # The one fixed path outside HOME the script writes (outside mock mode)
    stat -f '%N %z %m' /tmp/htotheizzo_last_snapshot.txt 2>/dev/null || echo "no /tmp snapshot marker"
}

test_mock_containment() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "MOCK_MODE full run: no mutating call reaches any tool, nothing on disk changes"

    make_containment_fixture
    local out rc fails="" root="$TEST_DIR/contain"
    containment_snapshot > "$TEST_DIR/contain.before"
    : > "$HTZ_STUB_LOG"; : > "$HTZ_STUB_MUTATIONS"

    # No skip_ flags: every section runs. Twice: the second run covers the
    # verbose branches and --create-snapshot.
    local verbose
    for verbose in "" 1; do
        out=$(MOCK_MODE=1 VERBOSE_MODE="$verbose" spotlight_rebuild=1 \
              ANTARES_DIR="$root/antares" ANTARES_HOME="$root/antares-home" \
              SPARKLE_APP_DIRS="$root/Applications" \
              htz ${verbose:+--create-snapshot} 2>&1) && rc=0 || rc=$?
        [[ $rc -eq 0 ]] || fails+=" exit${verbose:+-verbose}=$rc"
        echo "$out" > "$TEST_DIR/containment${verbose:+-verbose}.log"
    done

    if [[ -s "$HTZ_STUB_MUTATIONS" ]]; then
        fails+=" mutating-calls[$(sort -u "$HTZ_STUB_MUTATIONS" | tr '\n' '|')]"
    fi
    containment_snapshot > "$TEST_DIR/contain.after"
    if ! cmp -s "$TEST_DIR/contain.before" "$TEST_DIR/contain.after"; then
        fails+=" files-changed[$({ diff "$TEST_DIR/contain.before" "$TEST_DIR/contain.after" || true; } | grep '^[<>]' | head -8 | tr '\n' '|')]"
    fi

    # The run really went down those paths (not skipped, not aborted early):
    # each of these must be logged as [MOCK] instead of being run.
    local expected
    grep -F '[MOCK]' "$TEST_DIR/containment.log" > "$TEST_DIR/containment.mock" || true
    for expected in "brew upgrade --cask --greedy" "brew upgrade" "brew cleanup -s" "brew autoremove" \
        "brew bundle install" "brew services cleanup" "brew cleanup --prune=all" "xcode-select --install" \
        "sudo softwareupdate --install" "mas upgrade" "pod repo update" "sudo /usr/sbin/purge" \
        "(Firefox cache cleanup)" "(User cache cleanup)" "sudo mdutil -E /" "defaults write com.apple.dock" \
        "killall Dock" "git pull" "code --update-extensions" "claude --dangerously-skip-permissions" \
        "npm install -g npm" "npm install -g left-pad@latest" "npm cache" "corepack enable" "yarn cache clean" \
        "nvm install stable" "pip install -U --user" "pip3 install -U --user" "python3 -m pip install" \
        "rustup update" "cargo install-update -a" "cargo cache --autoclean" "pnpm update -g" "deno upgrade" \
        "composer global update" "docker system prune -af --volumes" "docker builder prune -f" \
        "asdf update" "conda update --all -y" "mamba update --all -y" "update_plugins all" \
        "uv self update" "uv cache" "gh extension upgrade --all" "gcloud components update" "az upgrade --yes" \
        "sudo port selfupdate" "nix-env -u" "mise upgrade" "proto upgrade" "pkgx --sync" "zinit update --all" \
        "antigen update" "tldr --update" "rvm get stable" "gem update" "gem cleanup" \
        "Would update Sparkle app: SomeSparkleApp" "Would send notification" "Would log to"; do
        grep -qF -- "$expected" "$TEST_DIR/containment.mock" || fails+=" not-reached[$expected]"
    done
    grep -F '[MOCK]' "$TEST_DIR/containment-verbose.log" > "$TEST_DIR/containment-verbose.mock" || true
    grep -qF "sudo tmutil localsnapshot" "$TEST_DIR/containment-verbose.mock" || fails+=" not-reached[sudo tmutil localsnapshot]"
    grep -q '\[MOCK\] git -C .*antares pull --ff-only' "$TEST_DIR/containment.log" || fails+=" not-reached[antares]"

    if [[ -z "$fails" ]]; then
        log_pass "$(grep -c '\[MOCK\]' "$TEST_DIR/containment.log") steps logged as [MOCK]; 0 mutating calls; fake HOME unchanged"
    else
        log_fail "Mock mode is not contained:$fails"
    fi
}

test_mock_setup_flags() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "--mock with setup flags (launchd agent, sudo rule) changes nothing"

    local fails="" out flag home="$TEST_DIR/home-setup"
    mkdir -p "$home"
    : > "$HTZ_STUB_MUTATIONS"
    for flag in --install-launchd --uninstall-launchd --install-sudoers --uninstall-sudoers --install-cron; do
        out=$(HOME="$home" htz --mock "$flag" 2>&1) || fails+=" $flag-exit"
        [[ "$out" == *"[MOCK] Would run: htotheizzo.sh $flag"* ]] || fails+=" $flag-not-mocked"
        # Mock flag after the setup flag must count too
        out=$(HOME="$home" htz "$flag" --dry-run 2>&1) || fails+=" $flag-dry-run-after-exit"
        [[ "$out" == *"[MOCK] Would run: htotheizzo.sh $flag"* ]] || fails+=" $flag-dry-run-after-not-mocked"
    done
    [[ -n "$(find "$home" -mindepth 1)" ]] && fails+=" files-written[$(find "$home" -mindepth 1 | tr '\n' ' ')]"
    [[ -s "$HTZ_STUB_MUTATIONS" ]] && fails+=" mutating-calls[$(tr '\n' '|' < "$HTZ_STUB_MUTATIONS")]"

    if [[ -z "$fails" ]]; then
        log_pass "Setup flags are only logged in mock mode"
    else
        log_fail "Setup flags in mock mode:$fails"
    fi
}

# Static checks that keep test_mock_containment meaningful for new code:
# a tool without a stub would be "not installed" here, so its section would be
# skipped and never checked; a system tool called by absolute path bypasses the
# stub PATH (defaults writes through cfprefsd whatever HOME says).
test_static_guards() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Every gated tool has a stub; no unexpected absolute-path system command"

    local fails="" name
    # timeout/gtimeout are left out on purpose (absent = no time limit);
    # uptime is a plain utility in safebin.
    grep -oE '(command_exists|_dev_tool_present|command -v) [a-zA-Z0-9_.-]+' htotheizzo.sh | awk '{print $NF}' | sort -u > "$TEST_DIR/gated-tools"
    while read -r name; do
        [[ " ${STUB_TOOLS[*]} timeout gtimeout uptime " == *" $name "* ]] || fails+=" no-stub[$name]"
    done < "$TEST_DIR/gated-tools"
    # Allowed: read-only or harmless (shasum, visudo, true), only ever run
    # through sudo (shadowed in mock mode, a stub in tests), zsh in the launchd
    # plist text, and "$dir"/bin/install-*.sh (not a system path).
    local allowed=" /usr/bin/shasum /usr/sbin/visudo /usr/bin/true /usr/bin/install /usr/sbin/diskutil /usr/sbin/purge /usr/libexec/locate.updatedb /usr/bin/dscacheutil /usr/bin/killall /bin/zsh /bin/install- "
    # Homebrew, /usr/local and app bundles too: those would reach a real tool
    # whatever PATH says. Allowed: the claude fallback paths (mock-guarded
    # update_claude) and /opt/homebrew in a log hint and path checks.
    allowed+="/opt/homebrew /opt/homebrew/bin/claude /usr/local/bin/claude "
    { grep -vE '^[[:space:]]*#' htotheizzo.sh | grep -oE "(^|[[:space:]\"'(>;|&=])(/(usr/)?(s?bin|libexec)|/opt|/usr/local|/Applications)/[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*" || true; } \
        | sed -E "s/^[[:space:]\"'(>;|&=]//" | sort -u > "$TEST_DIR/absolute-paths"
    while read -r name; do
        [[ "$allowed" == *" $name "* ]] || fails+=" absolute-path[$name]"
    done < "$TEST_DIR/absolute-paths"

    if [[ -z "$fails" ]]; then
        log_pass "All command_exists tools are stubbed; absolute-path system commands are on the allowlist"
    else
        log_fail "Static guard check:$fails"
    fi
}

test_go_toolchain_not_self_updated() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Go step never runs go install and tells a Homebrew Go from others"

    local fx="$TEST_DIR/go-step" out fails=""
    mkdir -p "$fx/Cellar/go/1.0/bin" "$fx/Cellar/mise/1.0/bin" "$fx/bin" "$fx/shims"
    # A copy, not a link: the script resolves symlinks to find the Cellar
    cp "$TEST_DIR/stub" "$fx/Cellar/go/1.0/bin/go"
    ln -s ../Cellar/go/1.0/bin/go "$fx/bin/go"
    cp "$TEST_DIR/stub" "$fx/Cellar/mise/1.0/bin/mise"
    ln -s ../Cellar/mise/1.0/bin/mise "$fx/shims/go"

    # Mock mode logs every mutating step, so a go install would show up in out
    out=$(PATH="$fx/bin:$PATH" MOCK_MODE=1 only_go=1 skip_file_logging=1 htz 2>&1) || fails+=" brew-exit=$?"
    [[ "$out" == *"Skipping Go toolchain update (managed by Homebrew)"* ]] || fails+=" brew-not-detected"
    [[ "$out" == *"go install"* ]] && fails+=" brew-go-install"
    out=$(MOCK_MODE=1 only_go=1 skip_file_logging=1 htz 2>&1) || fails+=" other-exit=$?"
    [[ "$out" == *"Note: Go cannot update itself"* ]] || fails+=" other-no-note"
    [[ "$out" == *"managed by Homebrew"* ]] && fails+=" other-seen-as-brew"
    [[ "$out" == *"go install"* ]] && fails+=" other-go-install"
    # A shim of a brewed version manager is not a Homebrew Go
    out=$(PATH="$fx/shims:$PATH" MOCK_MODE=1 only_go=1 skip_file_logging=1 htz 2>&1) || fails+=" shim-exit=$?"
    [[ "$out" == *"Note: Go cannot update itself"* ]] || fails+=" shim-no-note"
    rm -rf "$fx"

    if [[ -z "$fails" ]]; then
        log_pass "Homebrew Go skipped, other Go noted, no go install"
    else
        log_fail "Go step:$fails"
    fi
}

run_containment_tests() {
    log_section "Mock Mode Containment"
    test_static_guards
    test_safe_env_refuses
    test_only_mode_detection
    test_mock_containment
    test_mock_setup_flags
    test_go_toolchain_not_self_updated
}

# ============================================================================
# UNATTENDED SUDO TESTS (scoped sudoers rule, unattended-sudo spec)
# ============================================================================

# Recording stubs placed first on PATH, so these tests never reach the real
# sudo, softwareupdate, osascript, defaults or mdutil. Every call is appended
# to $STUB_CALLS.
#   sudo: rejects "-n true" (no cached credentials); accepts "-v" only when
#         STUB_ALLOW_V=1; accepts the probe "-k -n /usr/bin/true <token>" only
#         when <token> equals STUB_SUDO_TOKEN; records and accepts anything else.
#   softwareupdate --list: prints STUB_SWU_LIST.
#   defaults: prints STUB_AUTO_UPDATE, or fails when it is unset.
make_sudo_stubs() {
    STUB_BIN="$TEST_DIR/stubbin"
    STUB_CALLS="$TEST_DIR/stub_calls"
    export STUB_CALLS
    mkdir -p "$STUB_BIN" "$TEST_DIR/home"
    : > "$STUB_CALLS"
    cat > "$STUB_BIN/sudo" <<'STUB'
#!/bin/bash
echo "sudo $*" >> "$STUB_CALLS"
if [[ -n "${STUB_SUDO_EXEC:-}" ]]; then
  # Install/rollback tests: act on the temp rule file as the current user.
  # Only these subcommands are ever executed; anything else is just recorded.
  case "${1:-}" in
    -v) exit 0 ;;
    -k) [[ -z "${STUB_PROBE_FAIL:-}" && -f "$STUB_RULE_FILE" ]] && grep -qF "/usr/bin/true ${4:-none}" "$STUB_RULE_FILE"; exit $? ;;
    cp|mv|rm|cat) [[ "${*: -1}" == "$STUB_RULE_FILE"* || "${2:-}" == "$STUB_RULE_FILE"* || "${3:-}" == "$STUB_RULE_FILE"* ]] || exit 97; exec "$@" ;;
    /usr/bin/install) [[ "${*: -1}" == "$STUB_RULE_FILE" ]] || exit 97; rm -f "${*: -1}" && cp "${@: -2:1}" "${*: -1}" && chmod 0440 "${*: -1}"; exit $? ;;
    /usr/sbin/visudo) [[ -z "${STUB_VISUDO_FAIL:-}" ]]; exit $? ;;
    *) exit 0 ;;
  esac
fi
if [[ "${1:-}" == "-n" && "${2:-}" == "true" ]]; then exit 1; fi
if [[ "${1:-}" == "-v" ]]; then [[ -n "${STUB_ALLOW_V:-}" ]] && exit 0; exit 1; fi
if [[ "${1:-}" == "-k" && "${2:-}" == "-n" && "${3:-}" == "/usr/bin/true" ]]; then
  [[ -n "${STUB_SUDO_TOKEN:-}" && "${4:-}" == "$STUB_SUDO_TOKEN" ]] && exit 0
  exit 1
fi
exit 0
STUB
    cat > "$STUB_BIN/softwareupdate" <<'STUB'
#!/bin/bash
echo "softwareupdate $*" >> "$STUB_CALLS"
if [[ "${1:-}" == "--list" ]]; then printf '%b' "${STUB_SWU_LIST:-No new software available.\n}"; fi
exit 0
STUB
    cat > "$STUB_BIN/osascript" <<'STUB'
#!/bin/bash
echo "osascript $*" >> "$STUB_CALLS"
exit 0
STUB
    cat > "$STUB_BIN/defaults" <<'STUB'
#!/bin/bash
echo "defaults $*" >> "$STUB_CALLS"
if [[ -n "${STUB_AUTO_UPDATE:-}" ]]; then echo "$STUB_AUTO_UPDATE"; exit 0; fi
exit 1
STUB
    cat > "$STUB_BIN/mdutil" <<'STUB'
#!/bin/bash
echo "mdutil $*" >> "$STUB_CALLS"
exit 0
STUB
    chmod +x "$STUB_BIN"/*
}

# Load the sudoers constants and helpers from htotheizzo.sh (it runs main
# when executed, so it can't be sourced)
load_sudoers_helpers() {
    eval "$(sed -n '/^SUDOERS_ALLOWED_CMDS=(/,/^)/p; /^SUDOERS_DEFAULT_FILE=/p' htotheizzo.sh)"
    eval "$(sed -n '/^sudoers_user() {/,/^}/p; /^sudoers_rule_body() {/,/^}/p; /^sudoers_probe_token() {/,/^}/p; /^sudoers_rule_text() {/,/^}/p; /^sudoers_validate_file() {/,/^}/p; /^sudoers_probe_ok() {/,/^}/p; /^sudo_cmd_allowed() {/,/^}/p; /^_sudoers_path_guard() {/,/^}/p; /^install_sudoers() {/,/^}/p; /^uninstall_sudoers() {/,/^}/p' htotheizzo.sh)"
}

# Real (non-mock) unattended run limited to the sections the caller selects
# with only_<name>=1, with every external command that matters stubbed.
# Usage: only_x=1 [STUB_...=...] run_unattended_fast > log 2>&1
run_unattended_fast() {
    if [[ "$(PATH="$STUB_BIN:$PATH" command -v sudo)" != "$STUB_BIN/sudo" ]]; then
        echo "refusing to run: stub sudo is not first on PATH" >&2
        return 99
    fi
    PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" \
        MOCK_MODE='' SKIP_SUDO='' \
        skip_file_logging=1 skip_self_update=1 \
        htz --unattended
}

test_sudoers_rule_text() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Sudoers rule: valid, deterministic, only safe exact commands"

    local fails=""
    (
        load_sudoers_helpers
        sudoers_rule_text > "$TEST_DIR/rule1"
        sudoers_rule_text > "$TEST_DIR/rule2"
        sudoers_validate_file "$TEST_DIR/rule1" 2>/dev/null || echo "invalid-rule" >> "$TEST_DIR/rule_fails"
        cmp -s "$TEST_DIR/rule1" "$TEST_DIR/rule2" || echo "not-deterministic" >> "$TEST_DIR/rule_fails"
        [[ $(grep -c 'NOPASSWD:' "$TEST_DIR/rule1") -eq 1 ]] || echo "not-one-rule-line" >> "$TEST_DIR/rule_fails"
        grep -q "/usr/bin/true $(sudoers_probe_token)\$" "$TEST_DIR/rule1" || echo "no-probe-entry" >> "$TEST_DIR/rule_fails"
        grep -q '/usr/sbin/purge ""' "$TEST_DIR/rule1" || echo "no-empty-args-marker" >> "$TEST_DIR/rule_fails"

        local entry
        for entry in "${SUDOERS_ALLOWED_CMDS[@]}"; do
            [[ "$entry" =~ ^/usr/(bin|sbin|libexec)/ ]] || echo "non-system-path:$entry" >> "$TEST_DIR/rule_fails"
            [[ "$entry" == *[\*\?\[\\,:=!\"]* ]] && echo "meta-char:$entry" >> "$TEST_DIR/rule_fails"
            case "${entry%% *}" in
                */sh|*/bash|*/zsh|*/env|*/osascript|*/sudo|*/su|*/xcodebuild|*/periodic|*htotheizzo*)
                    echo "forbidden:$entry" >> "$TEST_DIR/rule_fails" ;;
            esac
        done

        printf '%s\n' 'u ALL=(root) NOPASSWD: purge' > "$TEST_DIR/broken_rule"
        sudoers_validate_file "$TEST_DIR/broken_rule" 2>/dev/null && echo "broken-rule-accepted" >> "$TEST_DIR/rule_fails"

        local token_before token_after
        token_before=$(sudoers_probe_token)
        SUDOERS_ALLOWED_CMDS+=("/usr/bin/true extra")
        token_after=$(sudoers_probe_token)
        [[ "$token_before" != "$token_after" ]] || echo "token-ignores-list" >> "$TEST_DIR/rule_fails"
    )
    [[ -f "$TEST_DIR/rule_fails" ]] && fails=$(tr '\n' ' ' < "$TEST_DIR/rule_fails")

    if [[ -z "$fails" ]]; then
        log_pass "Rule passes visudo, is stable, and lists only exact system commands"
    else
        log_fail "Rule problems: $fails"
    fi
}

test_sudoers_probe() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Sudoers probe: true only for the current token, never prompts"

    make_sudo_stubs
    local result
    result=$(
        load_sudoers_helpers
        token=$(sudoers_probe_token)
        export PATH="$STUB_BIN:$PATH"
        r=""
        STUB_SUDO_TOKEN="$token" sudoers_probe_ok && r+="current-ok "
        STUB_SUDO_TOKEN="htotheizzo-probe-stale000" sudoers_probe_ok || r+="stale-rejected "
        sudoers_probe_ok || r+="none-rejected "
        echo "$r"
    )
    if [[ "$result" == "current-ok stale-rejected none-rejected " ]] \
        && grep -q '^sudo -k -n /usr/bin/true htotheizzo-probe-' "$STUB_CALLS"; then
        log_pass "Probe uses -k -n and only accepts the current token"
    else
        log_fail "Probe results: '$result' calls: $(tr '\n' '|' < "$STUB_CALLS")"
    fi
}

test_install_sudoers_guards() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "--install-sudoers: macOS only; invalid rule installs nothing"

    make_sudo_stubs
    local fails="" out rc
    out=$(load_sudoers_helpers; export PATH="$STUB_BIN:$PATH"; unset HTOTHEIZZO_TEST; OSTYPE=linux-gnu; install_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 1 && "$out" == *"macOS only"* ]] || fails+=" non-macos($rc:$out)"

    out=$(
        load_sudoers_helpers
        export PATH="$STUB_BIN:$PATH"
        HTOTHEIZZO_TEST=1
        SUDOERS_FILE="$TEST_DIR/fake_sudoers"
        SUDOERS_ALLOWED_CMDS=("purge")
        install_sudoers 2>&1
    ) && rc=0 || rc=$?
    [[ $rc -eq 1 && "$out" == *"failed validation"* ]] || fails+=" invalid-not-rejected($rc)"
    [[ -s "$STUB_CALLS" ]] && fails+=" sudo-called($(tr '\n' '|' < "$STUB_CALLS"))"

    out=$(load_sudoers_helpers; export PATH="$STUB_BIN:$PATH"; unset HTOTHEIZZO_TEST; SUDOERS_FILE=/tmp/elsewhere; install_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 1 && "$out" == *"refusing"* ]] || fails+=" path-override-accepted"

    if [[ -z "$fails" ]]; then
        log_pass "Install refuses non-macOS, invalid rules and foreign paths without calling sudo"
    else
        log_fail "Install guards:$fails"
    fi
}

test_install_sudoers_transaction() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "--install-sudoers: installs, replaces, rolls back; --uninstall-sudoers removes"

    make_sudo_stubs
    local rule="$TEST_DIR/sudoers.d/htotheizzo" fails="" out rc
    mkdir -p "$TEST_DIR/sudoers.d"
    run_install() {
        (
            load_sudoers_helpers
            export PATH="$STUB_BIN:$PATH" STUB_SUDO_EXEC=1 STUB_RULE_FILE="$rule"
            HTOTHEIZZO_TEST=1
            SUDOERS_FILE="$rule"
            "$@"
        )
    }
    local expected
    expected=$(load_sudoers_helpers; sudoers_rule_text)

    out=$(run_install install_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 ]] || fails+=" fresh-rc=$rc($out)"
    [[ "$(cat "$rule" 2>/dev/null)" == "$expected" ]] || fails+=" fresh-content"
    [[ "$(stat -f %Lp "$rule" 2>/dev/null)" == "440" ]] || fails+=" mode"
    [[ "$out" == *"/usr/sbin/purge"* && "$out" == *"--uninstall-sudoers"* ]] || fails+=" fresh-output"

    out=$(run_install install_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 && "$(cat "$rule")" == "$expected" ]] || fails+=" reinstall"
    ls "$TEST_DIR/sudoers.d" | grep -q backup && fails+=" backup-left"

    chmod 644 "$rule"; echo "# old rule" > "$rule"
    out=$(STUB_PROBE_FAIL=1 run_install install_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 1 && "$out" == *"not effective"*"rolled back"* ]] || fails+=" probe-fail-rc=$rc"
    [[ "$(cat "$rule")" == "# old rule" ]] || fails+=" old-not-restored"
    ls "$TEST_DIR/sudoers.d" | grep -q backup && fails+=" backup-left-after-rollback"

    rm -f "$rule"
    out=$(STUB_VISUDO_FAIL=1 run_install install_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 1 && "$out" == *"failed validation; rolled back"* ]] || fails+=" visudo-fail-rc=$rc"
    [[ -e "$rule" ]] && fails+=" new-not-removed"

    out=$(run_install install_sudoers 2>&1) || true
    out=$(run_install uninstall_sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 && ! -e "$rule" && "$out" == *"Removed"* ]] || fails+=" uninstall"

    if [[ -z "$fails" ]]; then
        log_pass "Fresh install, reinstall, both rollbacks and uninstall behave"
    else
        log_fail "Install transaction:$fails"
    fi
}

test_sudoers_status_and_uninstall() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "--status sudo rule section and --uninstall-sudoers when absent"

    make_sudo_stubs
    local token fails="" out fake="$TEST_DIR/fake_sudoers"
    token=$(load_sudoers_helpers; sudoers_probe_token)
    rm -f "$fake"

    out=$(PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" HTOTHEIZZO_TEST=1 HTOTHEIZZO_SUDOERS_FILE="$fake" htz --status 2>&1)
    [[ "$out" == *"not installed (run --install-sudoers)"* ]] || fails+=" not-installed"

    touch "$fake"
    out=$(PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" HTOTHEIZZO_TEST=1 HTOTHEIZZO_SUDOERS_FILE="$fake" htz --status 2>&1)
    [[ "$out" == *"installed but outdated"* ]] || fails+=" outdated"

    out=$(PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" STUB_SUDO_TOKEN="$token" HTOTHEIZZO_TEST=1 HTOTHEIZZO_SUDOERS_FILE="$fake" htz --status 2>&1)
    [[ "$out" == *"active (5 commands permitted)"* ]] || fails+=" active"

    rm -f "$fake"
    local rc
    out=$(PATH="$STUB_BIN:$PATH" HTOTHEIZZO_TEST=1 HTOTHEIZZO_SUDOERS_FILE="$fake" htz --uninstall-sudoers 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 && "$out" == *"nothing to remove"* ]] || fails+=" uninstall-absent($rc)"
    grep -q 'sudo rm' "$STUB_CALLS" && fails+=" uninstall-called-sudo"

    if [[ -z "$fails" ]]; then
        log_pass "Status shows not installed / outdated / active; uninstall is a no-op when absent"
    else
        log_fail "Status/uninstall:$fails"
    fi
}

test_sudo_call_sites_match_allowlist() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Every permitted command is called with exactly its permitted form"

    local missing="" entry bin line
    while IFS= read -r entry; do
        grep -qF "sudo $entry " htotheizzo.sh || grep -qF "sudo $entry\"" htotheizzo.sh || missing+=" [$entry]"
        # every sudo call of this binary (by name or path) must use exactly this form
        bin="${entry%% *}"
        while IFS= read -r line; do
            [[ "$line" == *"sudo $entry "* || "$line" == *"sudo $entry\""* ]] || missing+=" [other-form:${line# }]"
        done < <(grep -E "sudo +(/[a-z/]+/)?${bin##*/}( |\"|$)" htotheizzo.sh | grep -v '^ *#' || true)
    done < <(load_sudoers_helpers; printf '%s\n' "${SUDOERS_ALLOWED_CMDS[@]}")

    if [[ -z "$missing" ]]; then
        log_pass "All permitted command lines appear verbatim at their call sites"
    else
        log_fail "No matching call site for:$missing"
    fi
}

test_unattended_rule_active() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Unattended + active rule: permitted steps run, others skipped and counted"

    make_sudo_stubs
    local token out rc fails=""
    token=$(load_sudoers_helpers; sudoers_probe_token)
    out=$(only_system_maintenance=1 only_spotlight=1 STUB_SUDO_TOKEN="$token" run_unattended_fast 2>&1) && rc=0 || rc=$?

    [[ $rc -eq 0 ]] || fails+=" exit=$rc"
    [[ "$out" == *"sudo rule active (5 commands permitted)"* ]] || fails+=" no-active-log"
    local cmd
    for cmd in "/usr/libexec/locate.updatedb" "/usr/bin/dscacheutil -flushcache" "/usr/bin/killall -HUP mDNSResponder"; do
        grep -qxF "sudo -n $cmd" "$STUB_CALLS" || fails+=" not-run[$cmd]"
    done
    grep -q 'mdutil' "$STUB_CALLS" && fails+=" mdutil-reached-sudo"
    [[ "$out" == *"Skipped (needs sudo): sudo mdutil -E /"* ]] || fails+=" mdutil-not-skipped"
    [[ "$out" == *"Note: 1 step(s) needing sudo were skipped"* ]] || fails+=" wrong-count"
    [[ "$out" == *"Notification sent: htotheizzo - All updates completed successfully; 1 admin step(s) skipped"* ]] || fails+=" notification"
    grep -q 'softwareupdate --install' "$STUB_CALLS" && fails+=" os-install"

    if [[ -z "$fails" ]]; then
        log_pass "3 permitted commands ran via sudo -n; Spotlight rebuild skipped and counted"
    else
        log_fail "Active rule:$fails"
    fi
}

test_unattended_rule_inactive() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Unattended without the rule: every sudo step skipped, as before"

    make_sudo_stubs
    local out rc fails=""
    out=$(only_system_maintenance=1 run_unattended_fast 2>&1) && rc=0 || rc=$?

    [[ $rc -eq 0 ]] || fails+=" exit=$rc"
    [[ "$out" == *"no sudo credentials; steps that need sudo will be skipped"* ]] || fails+=" no-skip-log"
    grep -v -e '^sudo -n true$' -e '^sudo -k -n /usr/bin/true ' -e '^osascript ' -e '^defaults ' "$STUB_CALLS" | grep -q '^sudo' && fails+=" sudo-ran($(tr '\n' '|' < "$STUB_CALLS"))"
    [[ "$out" == *"Note: 3 step(s) needing sudo were skipped"*"--install-sudoers"* ]] || fails+=" note"

    if [[ -z "$fails" ]]; then
        log_pass "No maintenance command reached sudo; 3 skipped and counted"
    else
        log_fail "Inactive rule:$fails"
    fi
}

test_unattended_softwareupdate() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Unattended: macOS updates reported, never installed; tip only when setting is off"

    make_sudo_stubs
    local list='Software Update found the following new or updated software:\n* Label: macOS Tahoe 27.2.1-26C10\n\tTitle: macOS Tahoe 27.2.1, Version: 27.2.1, Size: 1G, Recommended: YES, Action: restart,\n* Label: Safari26.2-26.2\n\tTitle: Safari, Version: 26.2, Size: 100M, Recommended: YES,\n'
    local out rc fails=""

    out=$(only_softwareupdate=1 STUB_SWU_LIST="$list" STUB_AUTO_UPDATE=0 run_unattended_fast 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 ]] || fails+=" exit=$rc"
    grep -q 'softwareupdate --install' "$STUB_CALLS" && fails+=" installed"
    [[ "$out" == *"macOS updates pending: 2"* ]] || fails+=" no-pending-log"
    [[ "$out" == *"Notification sent: htotheizzo - All updates completed successfully; macOS updates pending"* ]] || fails+=" notification"
    [[ "$out" == *"Tip: turn on System Settings"* ]] || fails+=" no-tip-when-off"
    [[ "$out" == *"needing sudo were skipped"* ]] && fails+=" counted-as-skip"

    : > "$STUB_CALLS"
    out=$(only_softwareupdate=1 STUB_SWU_LIST="$list" STUB_AUTO_UPDATE=1 run_unattended_fast 2>&1) || true
    [[ "$out" == *"Tip: turn on"* ]] && fails+=" tip-when-on"

    : > "$STUB_CALLS"
    out=$(only_softwareupdate=1 STUB_SWU_LIST="$list" run_unattended_fast 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 ]] || fails+=" unreadable-setting-exit=$rc"
    [[ "$out" == *"Tip: turn on"* ]] && fails+=" tip-when-unknown"

    : > "$STUB_CALLS"
    out=$(only_softwareupdate=1 run_unattended_fast 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 ]] || fails+=" zero-updates-exit=$rc"
    [[ "$out" == *"macOS updates pending"* ]] && fails+=" pending-when-none"
    [[ "$out" == *"Notification sent: htotheizzo - All updates completed successfully"$'\n'* || "$out" == *"Notification sent: htotheizzo - All updates completed successfully" ]] || fails+=" plain-notification"

    if [[ -z "$fails" ]]; then
        log_pass "Pending updates logged and notified, nothing installed, tip only when off"
    else
        log_fail "softwareupdate unattended:$fails"
    fi
}

test_spotlight_opt_in() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Spotlight rebuild runs only when requested"

    make_sudo_stubs
    local fails="" out
    out=$(PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" skip_spotlight= run_htotheizzo_fast 2>&1) || true
    grep -q 'mdutil' "$STUB_CALLS" && fails+=" rebuilt-by-default"
    [[ "$out" == *"Skipped spotlight"* ]] || fails+=" no-skip-log"

    : > "$STUB_CALLS"
    out=$(PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" skip_spotlight= spotlight_rebuild=1 run_htotheizzo_fast 2>&1) || true
    [[ "$out" == *"[MOCK] Would run: sudo mdutil -E /"* ]] || fails+=" not-rebuilt-when-requested"
    grep -q '^sudo' "$STUB_CALLS" && fails+=" mock-reached-sudo($(tr '\n' '|' < "$STUB_CALLS"))"

    out=$(PATH="$STUB_BIN:$PATH" HOME="$TEST_DIR/home" skip_spotlight= spotlight_rebuild=0 run_htotheizzo_fast 2>&1) || true
    [[ "$out" == *"mdutil"* ]] && fails+=" rebuilt-with-0"

    if [[ -z "$fails" ]]; then
        log_pass "Default run skips the rebuild; spotlight_rebuild=1 runs it"
    else
        log_fail "Spotlight gate:$fails"
    fi
}

test_help_lists_sudoers_flags() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Help lists the sudoers flags and the Spotlight opt-in"

    local output
    output=$(htz --help 2>&1)
    if [[ "$output" == *"--install-sudoers"* && "$output" == *"--uninstall-sudoers"* && "$output" == *"spotlight_rebuild=1"* ]]; then
        log_pass "Help documents --install-sudoers, --uninstall-sudoers, spotlight_rebuild"
    else
        log_fail "Help is missing sudoers flags or spotlight_rebuild"
    fi
}

run_unattended_sudo_tests() {
    log_section "Unattended sudo"
    test_sudoers_rule_text
    test_sudoers_probe
    test_install_sudoers_guards
    test_install_sudoers_transaction
    test_sudoers_status_and_uninstall
    test_sudo_call_sites_match_allowlist
    test_unattended_rule_active
    test_unattended_rule_inactive
    test_unattended_softwareupdate
    test_spotlight_opt_in
    test_help_lists_sudoers_flags
}

# ============================================================================
# TIME MACHINE DOCTOR SUMMARY TESTS (issue #30)
# ============================================================================

# Copy htotheizzo.sh into a temp dir so it picks up that dir's
# time-machine/doctor.sh (a stub, or a copy of the real one). It runs through
# htz on the safe stub PATH, with a tmutil of its own in front.
#   STUB_TM_DEST: text printed by "tmutil destinationinfo"
make_tm_fixture() {
    TM_DIR=$(mktemp -d "$TEST_DIR/tm.XXXXXX")
    mkdir -p "$TM_DIR/time-machine" "$TM_DIR/bin"
    cp htotheizzo.sh "$TM_DIR/"
    : > "$TM_DIR/unexpected"
    cat > "$TM_DIR/bin/tmutil" <<'STUB'
#!/bin/bash
case "${1:-}" in
  destinationinfo) printf '%b' "${STUB_TM_DEST:-}" ;;
  isexcluded) echo "[Excluded] ${2:-}" ;;
esac
exit 0
STUB
    chmod +x "$TM_DIR/bin/tmutil"
}

# Stub doctor: prints the given "tag message" lines, colored like the real
# one, then exits with the given status. Usage: write_stub_doctor 1 "fail x" ...
write_stub_doctor() {
    local status="$1" entry
    shift
    {
        echo '#!/usr/bin/env bash'
        for entry in "$@"; do
            printf 'echo -e %q\n' "  \\033[0;31m[${entry%% *}]\\033[0m ${entry#* }"
        done
        echo "exit $status"
    } > "$TM_DIR/time-machine/doctor.sh"
}

# Run only the Time Machine section of the fixture copy. Not in mock mode, which
# turns notifications off: osascript is a recording stub. Any other change a
# stub records means more than the Time Machine section ran.
run_tm_fixture() {
    local rc=0
    : > "$HTZ_STUB_LOG"; : > "$HTZ_STUB_MUTATIONS"
    PATH="$TM_DIR/bin:$PATH" MOCK_MODE='' SKIP_SUDO=1 \
        skip_file_logging=1 only_time_machine=1 \
        HTZ_SCRIPT="$TM_DIR/htotheizzo.sh" htz 2>&1 || rc=$?
    grep -v '^osascript ' "$HTZ_STUB_MUTATIONS" >> "$TM_DIR/unexpected" || true
    return "$rc"
}

strip_ansi() {
    sed $'s/\033\\[[0-9;]*m//g'
}

# Numbered entries of show_error_summary
tm_summary_entries() {
    grep -E '^  [0-9]+\. ' <<< "$1" || true
}

# Appends to $fails unless the run's summary and notification are warning free
assert_tm_clean() {  # label  output
    [[ -z "$(tm_summary_entries "$2")" ]] || fails+=" $1:summary[$(tm_summary_entries "$2")]"
    [[ "$2" == *"All updates completed successfully with no errors!"* ]] || fails+=" $1:no-success"
    grep -q 'Updates completed with' "$HTZ_STUB_LOG" && fails+=" $1:notification-warned"
    return 0
}

test_tm_issues_reach_summary() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Time Machine issues: exactly one Warning in summary and notification"

    make_tm_fixture
    write_stub_doctor 1 "info Backup volume not found" "fail Destination is local snapshot" \
        "warn Only 3G free" "fail No completed backup"
    # A stray tool message and an invalid byte: no extra entry, no aborted run
    sed -i '' '1a\
echo "Warning: stray tool message"; printf "bad byte \\377\\n  [fail] odd \\377 name\\n"
' "$TM_DIR/time-machine/doctor.sh"
    local out plain rc fails=""
    out=$(LC_ALL=en_US.UTF-8 run_tm_fixture) && rc=0 || rc=$?
    plain=$(LC_ALL=C strip_ansi <<< "$out")

    [[ $rc -eq 0 ]] || fails+=" exit=$rc"
    local expected="  1. Warning: Time Machine: 3 issue(s) (odd ? name; Destination is local snapshot; No completed backup)"
    local got; got=$(tm_summary_entries "$out" | LC_ALL=C tr '\377' '?')
    [[ "$got" == "$expected" ]] || fails+=" summary[$got]"
    grep -q 'Updates completed with 1 warning(s)' "$HTZ_STUB_LOG" || fails+=" notification"
    local line
    for line in "Warning: stray tool message" "[info] Backup volume not found" "[fail] Destination is local snapshot" "[warn] Only 3G free" "[fail] No completed backup"; do
        [[ "$plain" == *"$line"* ]] || fails+=" not-logged[$line]"
    done

    # A doctor that dies without reporting anything must not look healthy
    write_stub_doctor 3 "pass Drive mounted"
    out=$(run_tm_fixture) || true
    [[ "$(tm_summary_entries "$out")" == "  1. Warning: Time Machine doctor failed (exit 3)" ]] || fails+=" crash[$(tm_summary_entries "$out")]"

    [[ -s "$TM_DIR/unexpected" ]] && fails+=" other-tools-ran($(tr '\n' '|' < "$TM_DIR/unexpected"))"

    if [[ -z "$fails" ]]; then
        log_pass "All failures reported as one summary warning; a crashed doctor warns too"
    else
        log_fail "Time Machine issues:$fails"
    fi
}

test_tm_drive_missing_is_info() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Time Machine drive not plugged in: info only"

    make_tm_fixture
    cp time-machine/doctor.sh "$TM_DIR/time-machine/"
    local out plain fails=""
    out=$(TM_BACKUP_VOLUME="$TM_DIR/unplugged" \
          STUB_TM_DEST='Name          : unplugged\nKind          : Local\n' run_tm_fixture) || fails+=" exit=$?"
    plain=$(strip_ansi <<< "$out")
    [[ "$plain" == *"[info] Backup volume not found at $TM_DIR/unplugged (drive not plugged in?)"* ]] || fails+=" no-info-line"
    [[ "$plain" == *"[fail]"* ]] && fails+=" fail-line"
    [[ "$plain" == *"All checks passed."* ]] && fails+=" claims-all-passed"
    assert_tm_clean unplugged "$out"

    # The wrong destination still warns while the drive is away, on its own
    out=$(TM_BACKUP_VOLUME="$TM_DIR/unplugged" \
          STUB_TM_DEST='Name          : Macintosh HD\nKind          : Local\n' run_tm_fixture) || fails+=" exit2=$?"
    local entries; entries=$(tm_summary_entries "$out")
    [[ "$entries" == "  1. Warning: Time Machine: 1 issue(s) (Destination is local 'Macintosh HD' snapshot"* ]] || fails+=" wrong-dest[$entries]"

    # A differently named, unmounted destination is a wrong destination
    out=$(TM_BACKUP_VOLUME="$TM_DIR/unplugged" \
          STUB_TM_DEST='Name          : OldDisk\nKind          : Local\n' run_tm_fixture) || fails+=" exit5=$?"
    entries=$(tm_summary_entries "$out")
    [[ "$entries" == "  1. Warning: Time Machine: 1 issue(s) (Destination is 'OldDisk', not $TM_DIR/unplugged)" ]] || fails+=" unmounted-wrong[$entries]"

    # Drive away while another destination is mounted: still nothing to report
    out=$(TM_BACKUP_VOLUME="$TM_DIR/unplugged" \
          STUB_TM_DEST='Name          : NAS\nMount Point   : /Volumes/NAS\nName          : unplugged\n' run_tm_fixture) || fails+=" exit3=$?"
    assert_tm_clean other-destination "$out"

    # No destination at all warns even with the drive away
    out=$(TM_BACKUP_VOLUME="$TM_DIR/unplugged" \
          STUB_TM_DEST='tmutil: No destinations configured.\n' run_tm_fixture) || fails+=" exit4=$?"
    entries=$(tm_summary_entries "$out")
    [[ "$entries" == "  1. Warning: Time Machine: 1 issue(s) (No Time Machine destination configured."* ]] || fails+=" no-dest[$entries]"

    [[ -s "$TM_DIR/unexpected" ]] && fails+=" other-tools-ran($(tr '\n' '|' < "$TM_DIR/unexpected"))"

    if [[ -z "$fails" ]]; then
        log_pass "Missing drive alone is silent; wrong destination still warns"
    else
        log_fail "Time Machine unplugged:$fails"
    fi
}

test_tm_clean_doctor() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Time Machine healthy or advisory only: no warning; drive problems warn"

    make_tm_fixture
    write_stub_doctor 0 "pass Drive mounted" "warn Not excluded: x" "info Destination: Backup"
    local out fails=""
    out=$(run_tm_fixture) || fails+=" exit=$?"
    assert_tm_clean stub "$out"

    # Real doctor against a healthy fake volume
    cp time-machine/doctor.sh "$TM_DIR/time-machine/"
    local vol="$TM_DIR/Backup"
    mkdir -p "$vol/Backups.backupdb/mac/$(date +%Y-%m-%d)-000000"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" run_tm_fixture) || fails+=" exit2=$?"
    [[ "$(strip_ansi <<< "$out")" == *"[pass] Destination points to $vol"* ]] || fails+=" real-doctor-not-run-on-fake-volume"
    assert_tm_clean healthy "$out"

    # Second destination listed first: the backup volume is still configured
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : /Volumes/Other\nMount Point   : $vol\n" run_tm_fixture) || fails+=" exit3=$?"
    assert_tm_clean two-destinations "$out"

    # Drive present, destinations elsewhere and no completed backup: both count,
    # and every mounted destination is named on the one line
    rm -rf "$vol/Backups.backupdb/mac"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : /Volumes/Other\nMount Point   : $vol 1\n" run_tm_fixture) || fails+=" exit4=$?"
    local expected="  1. Warning: Time Machine: 2 issue(s) (Destination is '/Volumes/Other, $vol 1', not $vol; No completed backup found on $vol)"
    [[ "$(tm_summary_entries "$out")" == "$expected" ]] || fails+=" broken[$(tm_summary_entries "$out")]"

    # Standalone, the real doctor exits 1 on a failure and 0 when clean
    local rc=0
    PATH="$TM_DIR/bin:$PATH" TM_BACKUP_VOLUME="$vol" \
        STUB_TM_DEST='Mount Point   : /Volumes/Other\n' bash time-machine/doctor.sh > /dev/null 2>&1 || rc=$?
    [[ $rc -eq 1 ]] || fails+=" standalone-fail-exit=$rc"
    rc=0
    PATH="$TM_DIR/bin:$PATH" TM_BACKUP_VOLUME="$TM_DIR/unplugged" \
        STUB_TM_DEST='Name          : unplugged\n' bash time-machine/doctor.sh > /dev/null 2>&1 || rc=$?
    [[ $rc -eq 0 ]] || fails+=" standalone-clean-exit=$rc"

    # Backups.backupdb that can't be read (no Full Disk Access): no warning
    mkdir -p "$vol/Backups.backupdb"
    chmod 000 "$vol/Backups.backupdb"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" run_tm_fixture) || fails+=" exit6=$?"
    chmod 755 "$vol/Backups.backupdb"
    assert_tm_clean unreadable "$out"

    # No Backups.backupdb (APFS layout): can't tell, so no summary warning
    rm -rf "$vol/Backups.backupdb"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" run_tm_fixture) || fails+=" exit5=$?"
    [[ "$(strip_ansi <<< "$out")" == *"[warn] Could not check the last backup"* ]] || fails+=" no-unverified-line"
    assert_tm_clean no-backupdb "$out"

    [[ -s "$TM_DIR/unexpected" ]] && fails+=" other-tools-ran($(tr '\n' '|' < "$TM_DIR/unexpected"))"

    if [[ -z "$fails" ]]; then
        log_pass "Healthy and advisory runs stay silent; real drive problems warn once"
    else
        log_fail "Time Machine clean:$fails"
    fi
}

test_tm_old_backup_warns() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Time Machine backup older than 7 days reaches summary and notification"

    make_tm_fixture
    cp time-machine/doctor.sh "$TM_DIR/time-machine/"
    local vol="$TM_DIR/Backup" out fails="" day7 day8 day30
    day7=$(date -v-7d +%Y-%m-%d)
    day8=$(date -v-8d +%Y-%m-%d)
    day30=$(date -v-30d +%Y-%m-%d)

    mkdir -p "$vol/Backups.backupdb/mac/$day8-000000"
    # A second ticks between the two date calls of the age computation
    # shellcheck disable=SC2016  # $1 and $@ belong to the stub
    printf '#!/bin/bash\ncase "$1" in -*jf) sleep 1.1 ;; esac\nexec /bin/date "$@"\n' > "$TM_DIR/bin/date"
    chmod +x "$TM_DIR/bin/date"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" run_tm_fixture) || fails+=" exit=$?"
    local expected="  1. Warning: Time Machine: 1 issue(s) (Last backup was 8 days ago ($day8). Connect your drive more often.)"
    [[ "$(tm_summary_entries "$out")" == "$expected" ]] || fails+=" old[$(tm_summary_entries "$out")]"
    grep -q 'Updates completed with 1 warning(s)' "$HTZ_STUB_LOG" || fails+=" notification"

    # Exactly 7 days is not older than 7 days
    rm -rf "$vol/Backups.backupdb/mac"
    mkdir -p "$vol/Backups.backupdb/mac/$day7-235959"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" run_tm_fixture) || fails+=" exit2=$?"
    assert_tm_clean seven-days "$out"

    # The newest backup counts, not the folder that sorts last
    mkdir -p "$vol/Backups.backupdb/old-mac/$day30-000000"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" run_tm_fixture) || fails+=" exit3=$?"
    [[ "$(strip_ansi <<< "$out")" == *"[pass] Last backup: $day7"* ]] || fails+=" newest-not-picked"
    assert_tm_clean two-folders "$out"

    [[ -s "$TM_DIR/unexpected" ]] && fails+=" other-tools-ran($(tr '\n' '|' < "$TM_DIR/unexpected"))"

    if [[ -z "$fails" ]]; then
        log_pass "8 days old warns once; 7 days and an older second folder stay silent"
    else
        log_fail "Time Machine old backup:$fails"
    fi
}

# Fixture for the last-backup checks that go through tmutil. Replaces the
# fixture's tmutil with one that answers from the environment, and adds a
# scutil of its own so the ComputerName fallback is deterministic:
#   STUB_TM_LATEST / STUB_TM_LISTBACKUPS: output of those subcommands
#   STUB_TM_LATEST_FAIL=1: latestbackup and listbackups exit 1 with an error
#   STUB_TM_LATEST_ERR0=1: they print an error on stdout and exit 0
#   STUB_TM_MACHINEDIR: output of "tmutil machinedirectory"
#   STUB_COMPUTERNAME: output of "scutil --get ComputerName"
make_tm_age_fixture() {
    make_tm_fixture
    cp time-machine/doctor.sh "$TM_DIR/time-machine/"
    cat > "$TM_DIR/bin/tmutil" <<'STUB'
#!/bin/bash
case "${1:-}" in
  destinationinfo) printf '%b' "${STUB_TM_DEST:-}" ;;
  isexcluded) echo "[Excluded] ${2:-}" ;;
  latestbackup|listbackups)
    if [[ -n "${STUB_TM_LATEST_FAIL:-}" ]]; then
      echo "Failed to mount backup destination, error: Code=17" >&2; exit 1
    fi
    # Seen on a real Mac: the error goes to stdout and the exit status is 0
    if [[ -n "${STUB_TM_LATEST_ERR0:-}" ]]; then
      echo "Failed to mount backup destination, error: Error Domain=com.apple.backupd.ErrorDomain Code=17"; exit 0
    fi
    if [[ "$1" == latestbackup ]]; then printf '%b' "${STUB_TM_LATEST:-}"; else printf '%b' "${STUB_TM_LISTBACKUPS:-}"; fi ;;
  machinedirectory)
    [[ -n "${STUB_TM_MACHINEDIR:-}" ]] || { echo "No machine directory found for host." >&2; exit 1; }
    printf '%b' "$STUB_TM_MACHINEDIR" ;;
esac
exit 0
STUB
    cat > "$TM_DIR/bin/scutil" <<'STUB'
#!/bin/bash
[[ "$*" == "--get ComputerName" && -n "${STUB_COMPUTERNAME:-}" ]] || exit 1
echo "$STUB_COMPUTERNAME"
STUB
    chmod +x "$TM_DIR/bin/tmutil" "$TM_DIR/bin/scutil"
}

# Runs the real doctor standalone against the age fixture; prints its output
# without colors. The environment of the caller picks the stub answers.
run_tm_age_doctor() {
    PATH="$TM_DIR/bin:$PATH" TM_BACKUP_VOLUME="$TM_DIR/Backup" \
        bash "$TM_DIR/time-machine/doctor.sh" 2>&1 | strip_ansi || true
}

test_tm_apfs_backup_age() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Time Machine APFS volume (no Backups.backupdb): age comes from tmutil"

    make_tm_age_fixture
    local vol="$TM_DIR/Backup" out fails="" day2 day10 snap2 snap10
    mkdir -p "$vol"
    day2=$(date -v-2d +%Y-%m-%d); day10=$(date -v-10d +%Y-%m-%d)
    snap2="$day2-101500"; snap10="$day10-101500"

    # 10 days old, as APFS names it: [fail]
    out=$(STUB_TM_LATEST="/Volumes/.timemachine/UUID/$snap10.backup/$snap10.backup\n" run_tm_age_doctor)
    [[ "$out" == *"[fail] Last backup was 10 days ago ($day10)"* ]] || fails+=" ten-days-no-fail"

    # 2 days old: pass, no failure at all
    out=$(STUB_TM_LATEST="/Volumes/.timemachine/UUID/$snap2.backup/$snap2.backup\n" run_tm_age_doctor)
    [[ "$out" == *"[pass] Last backup: $day2 ("* ]] || fails+=" two-days-no-pass"
    [[ "$out" != *"[fail]"* ]] || fails+=" two-days-fail"

    # HFS+ style path with no suffix works too
    out=$(STUB_TM_LATEST="/Volumes/Backup/Backups.backupdb/mac/$snap10\n" run_tm_age_doctor)
    [[ "$out" == *"[fail] Last backup was 10 days ago"* ]] || fails+=" plain-name-no-fail"

    # latestbackup has nothing, listbackups does: the newest one counts
    out=$(STUB_TM_LISTBACKUPS="/x/$snap10.backup\n/x/$snap2.backup\n" run_tm_age_doctor)
    [[ "$out" == *"[pass] Last backup: $day2"* ]] || fails+=" listbackups-newest"

    # tmutil errors (destination not mounted, no Full Disk Access): today's
    # message, and no [fail]
    out=$(STUB_TM_LATEST_FAIL=1 run_tm_age_doctor)
    [[ "$out" == *"[warn] Could not check the last backup"* ]] || fails+=" error-no-warn"
    [[ "$out" != *"[fail]"* ]] || fails+=" error-fail[$(grep '\[fail\]' <<< "$out")]"
    out=$(STUB_TM_LATEST_ERR0=1 run_tm_age_doctor)
    [[ "$out" == *"[warn] Could not check the last backup"* && "$out" != *"[fail]"* ]] || fails+=" error-exit0"
    # Output that names no snapshot is the same as no answer
    out=$(STUB_TM_LATEST="/Volumes/Backup/Latest\n" run_tm_age_doctor)
    [[ "$out" == *"[warn] Could not check the last backup"* && "$out" != *"[fail]"* ]] || fails+=" garbage-output"

    # An unplugged drive stays info, whatever tmutil says
    rm -rf "$vol"
    out=$(STUB_TM_LATEST="/x/$snap10.backup\n" run_tm_age_doctor)
    [[ "$out" == *"[info] Drive not plugged in: last backup not checked."* && "$out" != *"[fail]"* ]] || fails+=" unplugged"

    # Through htotheizzo: the old APFS backup reaches the summary once
    mkdir -p "$vol"
    out=$(TM_BACKUP_VOLUME="$vol" STUB_TM_DEST="Mount Point   : $vol\n" \
        STUB_TM_LATEST="/x/$snap10.backup\n" run_tm_fixture) || fails+=" exit=$?"
    local expected="  1. Warning: Time Machine: 1 issue(s) (Last backup was 10 days ago ($day10). Connect your drive more often.)"
    [[ "$(tm_summary_entries "$out")" == "$expected" ]] || fails+=" summary[$(tm_summary_entries "$out")]"

    [[ -s "$TM_DIR/unexpected" ]] && fails+=" other-tools-ran($(tr '\n' '|' < "$TM_DIR/unexpected"))"

    if [[ -z "$fails" ]]; then
        log_pass "APFS: 10 days fails, 2 days passes, tmutil errors stay a warning"
    else
        log_fail "Time Machine APFS age:$fails"
    fi
}

test_tm_shared_drive_machine_folder() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Time Machine shared drive: only this Mac's folder sets the age"

    make_tm_age_fixture
    local vol="$TM_DIR/Backup" db="$TM_DIR/Backup/Backups.backupdb" out fails="" day1 day10
    day1=$(date -v-1d +%Y-%m-%d); day10=$(date -v-10d +%Y-%m-%d)
    mkdir -p "$db/mine/$day10-080000" "$db/other-mac/$day1-080000" "$db/other-mac/$day10-080000"

    # Another Mac backed up yesterday, this one 10 days ago: [fail]
    out=$(STUB_TM_MACHINEDIR="$db/mine\n" run_tm_age_doctor)
    [[ "$out" == *"[fail] Last backup was 10 days ago ($day10)"* ]] || fails+=" machinedirectory[$(grep -i 'last backup' <<< "$out")]"

    # tmutil has no answer: the folder named after the ComputerName stands in
    out=$(STUB_COMPUTERNAME="mine" run_tm_age_doctor)
    [[ "$out" == *"[fail] Last backup was 10 days ago ($day10)"* ]] || fails+=" computername[$(grep -i 'last backup' <<< "$out")]"

    # A machine directory on another volume is not this volume's folder
    out=$(STUB_TM_MACHINEDIR="/Volumes/Elsewhere/Backups.backupdb/mine\n" STUB_COMPUTERNAME="mine" run_tm_age_doctor)
    [[ "$out" == *"[fail] Last backup was 10 days ago"* ]] || fails+=" foreign-machinedir"

    # This Mac is the recent one: pass, whatever the other Mac did
    mkdir -p "$db/mine/$day1-090000"
    out=$(STUB_TM_MACHINEDIR="$db/mine\n" run_tm_age_doctor)
    [[ "$out" == *"[pass] Last backup: $day1 ("* && "$out" != *"[fail]"* ]] || fails+=" mine-recent"
    # A folder named *.inProgress inside a snapshot is backed-up data, not a stuck backup
    mkdir -p "$db/mine/$day1-090000/build.inProgress"
    out=$(STUB_TM_MACHINEDIR="$db/mine\n" run_tm_age_doctor)
    [[ "$out" != *"Stuck in-progress"* ]] || fails+=" stuck-inside-snapshot"
    # This Mac's own stuck backup is still reported
    mkdir -p "$db/mine/$day1-100000.inProgress"
    out=$(STUB_TM_MACHINEDIR="$db/mine\n" run_tm_age_doctor)
    [[ "$out" == *"Stuck in-progress backup found: $day1-100000.inProgress"* ]] || fails+=" own-stuck-missing"
    rm -rf "$db/mine/$day1-100000.inProgress"

    # This Mac's folder holds no completed backup, the other Mac's does: [fail]
    mkdir -p "$db/empty-mac"
    out=$(STUB_TM_MACHINEDIR="$db/empty-mac\n" run_tm_age_doctor)
    [[ "$out" == *"[fail] No completed backup found on $vol for this Mac"* ]] || fails+=" empty-folder[$(grep -i 'backup' <<< "$out" | head -3)]"

    # Another Mac's stuck in-progress backup is not this Mac's problem
    mkdir -p "$db/other-mac/$day10-120000.inProgress"
    out=$(STUB_TM_MACHINEDIR="$db/mine\n" run_tm_age_doctor)
    [[ "$out" != *"Stuck in-progress"* ]] || fails+=" other-mac-stuck"

    # Neither tmutil nor the name tells which folder is ours: every folder
    # counts, as before (the new Mac's backup is the newest overall here)
    out=$(run_tm_age_doctor)
    [[ "$out" == *"[pass] Last backup: $day1"* ]] || fails+=" unknown-folder[$(grep -i 'last backup' <<< "$out")]"
    [[ "$out" == *"[info] Could not tell which machine folder is this Mac's"* ]] || fails+=" unknown-folder-not-said"

    # Snapshot folders this check can't read by name (.backup suffix): tmutil
    # answers before the backup is called missing
    rm -rf "$db"; mkdir -p "$db/mine/$day1-101500.backup"
    out=$(STUB_TM_MACHINEDIR="$db/mine\n" STUB_TM_LATEST="/x/$day1-101500.backup\n" run_tm_age_doctor)
    [[ "$out" == *"[pass] Last backup: $day1"* && "$out" != *"[fail]"* ]] || fails+=" backup-suffix[$(grep -i 'backup' <<< "$out" | head -3)]"
    # Trailing slash on the volume path: this Mac's folder is still found
    mkdir -p "$db/other-mac/$day1-080000"
    out=$(PATH="$TM_DIR/bin:$PATH" TM_BACKUP_VOLUME="$vol/" STUB_TM_MACHINEDIR="$db/mine\n" \
        STUB_TM_LATEST="/x/$day1-101500.backup\n" bash "$TM_DIR/time-machine/doctor.sh" 2>&1 | strip_ansi || true)
    [[ "$out" == *"[pass] Last backup: $day1"* && "$out" != *"Could not tell which"* ]] || fails+=" trailing-slash"

    [[ -s "$TM_DIR/unexpected" ]] && fails+=" other-tools-ran($(tr '\n' '|' < "$TM_DIR/unexpected"))"

    if [[ -z "$fails" ]]; then
        log_pass "Other Macs' newer snapshots no longer hide this Mac's old backup"
    else
        log_fail "Time Machine shared drive:$fails"
    fi
}

run_time_machine_tests() {
    log_section "Time Machine doctor summary"
    test_tm_issues_reach_summary
    test_tm_drive_missing_is_info
    test_tm_clean_doctor
    test_tm_old_backup_warns
    test_tm_apfs_backup_age
    test_tm_shared_drive_machine_folder
}

# ============================================================================
# GUI TESTS (install manifest and launcher; no network, no Electron)
# ============================================================================

test_gui_install_manifest() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "GUI lock file matches package.json and Electron can install"

    local pkg=gui/package.json lock=gui/package-lock.json fails=""
    local want got
    # What npm ci compares: the lock file keeps a copy of these
    local fields='{dependencies, devDependencies, optionalDependencies, engines}'
    want=$(jq -cS "$fields" "$pkg")
    got=$(jq -cS ".packages[\"\"] | $fields" "$lock")
    [[ "$got" == "$want" ]] || fails+=" lock-root[$got!=$want]"
    want=$(jq -r '.devDependencies.electron' "$pkg")
    got=$(jq -r '.packages["node_modules/electron"].version' "$lock")
    [[ "${got%%.*}" == "$(sed 's/^[^0-9]*//; s/\..*//' <<< "$want")" ]] || fails+=" lock-electron[$got for $want]"
    # Electron below 45 has the high severity advisories npm audit reports
    [[ "$got" =~ ^[0-9]+\. ]] && (( ${got%%.*} >= 45 )) || fails+=" electron-too-old[$got]"
    # npm 12 blocks an install script unless this exact version is approved.
    # Electron 45 has none: install.js downloads the binary (htotheizzo-gui.sh
    # runs it), so nothing needs approving unless that comes back.
    if [[ "$(jq -r '.packages["node_modules/electron"].hasInstallScript // false' "$lock")" == true ]]; then
        [[ "$(jq -r --arg k "electron@$got" '.allowScripts[$k]' "$pkg")" == true ]] || fails+=" not-approved[electron@$got]"
    fi
    # extract-zip (old Electron's unzip) has two high severity advisories, and
    # its yauzl 2 stops after the first zip entry on Node 26. Electron 45 uses
    # its own unzip, so neither belongs in the lock; a yauzl that comes back
    # must be 3 or later.
    local v
    [[ -z "$(jq -r '.packages | keys[] | select(endswith("node_modules/extract-zip"))' "$lock")" ]] || fails+=" extract-zip-in-lock"
    for v in $(jq -r '.packages | to_entries[] | select(.key | endswith("node_modules/yauzl")) | .value.version' "$lock"); do
        [[ "${v%%.*}" -ge 3 ]] || fails+=" yauzl[$v]"
    done

    if [[ -z "$fails" ]]; then
        log_pass "Lock file in sync, Electron 45 or later, no vulnerable extract-zip"
    else
        log_fail "GUI install manifest:$fails"
    fi
}

# A copy of the launcher next to a fake Electron.app. The fake binary records
# its arguments and the app name macOS would read. plutil really runs, but only
# on files inside the fixture.
make_gui_fixture() {
    GUI_FIX=$(mktemp -d "$TEST_DIR/gui.XXXXXX")
    local app="$GUI_FIX/gui/node_modules/electron/dist/Electron.app/Contents"
    mkdir -p "$app/MacOS" "$GUI_FIX/bin"
    cp htotheizzo-gui.sh "$GUI_FIX/"
    printf 'Electron.app/Contents/MacOS/Electron' > "$GUI_FIX/gui/node_modules/electron/path.txt"
    cat > "$app/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Electron</string>
  <key>CFBundleDisplayName</key><string>Electron</string>
</dict>
</plist>
EOF
    cat > "$app/MacOS/Electron" <<'EOF'
#!/bin/bash
plist="$(dirname "$0")/../Info.plist"
echo "args=$* name=$(plutil -extract CFBundleName raw "$plist") display=$(plutil -extract CFBundleDisplayName raw "$plist")"
EOF
    cat > "$GUI_FIX/bin/plutil" <<'EOF'
#!/bin/bash
[[ "${!#}" == "$HTZ_TEST_ROOT/"* ]] || exit 97
case "$1" in
  -replace) echo "$*" >> "$HTZ_TEST_ROOT/plutil_writes"; [[ -z "${STUB_PLUTIL_FAIL:-}" ]] || exit 1 ;;
esac
exec /usr/bin/plutil "$@"
EOF
    chmod +x "$app/MacOS/Electron" "$GUI_FIX/bin/plutil"
}

run_gui_fixture() {
    assert_safe_env
    : > "$TEST_DIR/plutil_writes"
    PATH="$GUI_FIX/bin:$PATH" ELECTRON_OVERRIDE_DIST_PATH='' \
        bash "$GUI_FIX/htotheizzo-gui.sh" "$@" 2>&1
}

test_gui_app_name() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "GUI launcher names the Electron bundle after productName"

    if [[ "$OSTYPE" != darwin* ]]; then
        log_pass "Skipped: the menu bar name is macOS only"
        return
    fi

    local name fails="" out
    name=$(jq -r '.productName' gui/package.json)
    [[ "$name" == htotheizzo ]] || fails+=" productName[$name]"

    make_gui_fixture
    out=$(run_gui_fixture) || fails+=" exit=$?"
    [[ "$out" == *"args=. name=$name display=$name"* ]] || fails+=" first-run[$out]"

    # Already named: nothing is rewritten
    out=$(run_gui_fixture --dev) || fails+=" exit2=$?"
    [[ "$out" == *"args=. --dev name=$name display=$name"* ]] || fails+=" second-run[$out]"
    [[ -s "$TEST_DIR/plutil_writes" ]] && fails+=" rewritten"

    # A plist that cannot be written must not stop the launch
    make_gui_fixture
    out=$(STUB_PLUTIL_FAIL=1 run_gui_fixture) || fails+=" exit3=$?"
    [[ "$out" == *"Warning: could not set the app name"*"args=. name=Electron"* ]] || fails+=" write-failure[$out]"

    if [[ -z "$fails" ]]; then
        log_pass "Bundle name set once before launch; a write failure only warns"
    else
        log_fail "GUI app name:$fails"
    fi
}

test_gui_broken_install() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "GUI launcher downloads a missing Electron binary and replaces a stale install"

    local fails="" out

    make_gui_fixture
    : > "$HTZ_STUB_MUTATIONS"
    out=$(run_gui_fixture) || fails+=" exit=$?"
    grep -q '^\(npm\|node\) ' "$HTZ_STUB_MUTATIONS" && fails+=" healthy-tree-reinstalled"

    # What a failed unzip leaves behind: the package, no path.txt
    rm "$GUI_FIX/gui/node_modules/electron/path.txt"
    : > "$HTZ_STUB_MUTATIONS"
    out=$(run_gui_fixture) || fails+=" exit2=$?"
    # npm ci would not help: Electron 45 has no postinstall, so only
    # install.js downloads the binary (the stub leaves no path.txt, so the
    # launcher then falls back to npm start)
    grep -q '^npm ci' "$HTZ_STUB_MUTATIONS" && fails+=" npm-ci"
    [[ "$(head -1 "$HTZ_STUB_MUTATIONS")" == "node node_modules/electron/install.js" ]] \
        || fails+=" not-reinstalled[$(tr '\n' '|' < "$HTZ_STUB_MUTATIONS")]"
    : > "$HTZ_STUB_MUTATIONS"

    # A custom binary location is the user's: nothing is downloaded or
    # reinstalled for it, even when node_modules is stale and has no binary
    make_gui_fixture
    rm "$GUI_FIX/gui/node_modules/electron/path.txt"
    cp gui/package-lock.json "$GUI_FIX/gui/"
    printf '{"name":"electron","version":"39.8.10"}\n' > "$GUI_FIX/gui/node_modules/electron/package.json"
    : > "$HTZ_STUB_MUTATIONS"
    PATH="$GUI_FIX/bin:$PATH" ELECTRON_OVERRIDE_DIST_PATH="$GUI_FIX/custom" \
        bash "$GUI_FIX/htotheizzo-gui.sh" > /dev/null 2>&1 || true
    grep -q '^node ' "$HTZ_STUB_MUTATIONS" && fails+=" override-downloaded"
    grep -q '^npm ci' "$HTZ_STUB_MUTATIONS" && fails+=" override-reinstalled"
    : > "$HTZ_STUB_MUTATIONS"

    # A tree that still holds the Electron an older lock file named (what
    # git pull leaves on a machine that already has the GUI installed)
    local want
    want=$(jq -r '.packages["node_modules/electron"].version' gui/package-lock.json)
    make_gui_fixture
    cp gui/package-lock.json "$GUI_FIX/gui/"
    printf '{"name":"electron","version":"%s"}\n' "$want" > "$GUI_FIX/gui/node_modules/electron/package.json"
    : > "$HTZ_STUB_MUTATIONS"
    out=$(run_gui_fixture) || fails+=" exit3=$?"
    grep -q '^npm ci' "$HTZ_STUB_MUTATIONS" && fails+=" current-tree-reinstalled"
    printf '{"name":"electron","version":"39.8.10"}\n' > "$GUI_FIX/gui/node_modules/electron/package.json"
    : > "$HTZ_STUB_MUTATIONS"
    out=$(run_gui_fixture) || fails+=" exit4=$?"
    [[ "$(head -1 "$HTZ_STUB_MUTATIONS")" == "npm ci" ]] \
        || fails+=" stale-not-reinstalled[$(tr '\n' '|' < "$HTZ_STUB_MUTATIONS")]"
    [[ "$out" == *"Electron 39.8.10 is installed but the lock file wants $want"* ]] || fails+=" no-log[$out]"
    : > "$HTZ_STUB_MUTATIONS"

    if [[ -z "$fails" ]]; then
        log_pass "Only a tree without the binary runs the Electron installer; a stale one is reinstalled"
    else
        log_fail "GUI broken install:$fails"
    fi
}

run_gui_tests() {
    log_section "GUI Install and Launcher"
    test_gui_install_manifest
    test_gui_app_name
    test_gui_broken_install
}

print_summary() {
    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Test Summary"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "Tests Run:    $TESTS_RUN"
    echo -e "Tests Passed: ${GREEN}$TESTS_PASSED${NC}"
    if [[ $TESTS_FAILED -gt 0 ]]; then
        echo -e "Tests Failed: ${RED}$TESTS_FAILED${NC}"
    else
        echo "Tests Failed: $TESTS_FAILED"
    fi

    echo "Tests Skipped: $TESTS_SKIPPED"

    local pass_rate=0
    if (( TESTS_RUN - TESTS_SKIPPED > 0 )); then
        pass_rate=$((TESTS_PASSED * 100 / (TESTS_RUN - TESTS_SKIPPED)))
    fi
    echo "Pass Rate:    ${pass_rate}%"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    if [[ $TESTS_FAILED -eq 0 ]]; then
        local skipped=""
        (( TESTS_SKIPPED > 0 )) && skipped=" ($TESTS_SKIPPED skipped)"
        echo -e "${GREEN}✓ All tests passed!${NC}${skipped}"
        return 0
    else
        echo -e "${RED}✗ $TESTS_FAILED test(s) failed${NC}"
        return 1
    fi
}

# ============================================================================
# OFFLINE GUARD AND BREW TIME LIMITS
# ============================================================================

# Directory with a link to this machine's real gtimeout or timeout, for tests
# that need one (the stub PATH has neither). Prints nothing when there is none.
real_timeout_dir() {
    local dir="$TEST_DIR/timeout-real" t src
    for t in gtimeout timeout; do
        for src in "/opt/homebrew/bin/$t" "/usr/local/bin/$t" "/usr/bin/$t" "/bin/$t"; do
            if [[ -x "$src" ]]; then
                mkdir -p "$dir"
                ln -sf "$src" "$dir/$t"
                echo "$dir"
                return 0
            fi
        done
    done
}

# test_timeout_functionality with the machine's real timeout tool in front of
# the stub PATH; still a visible skip on a machine without one
test_timeout_functionality_real() {
    local dir saved="$PATH"
    dir=$(real_timeout_dir)
    if [[ -n "$dir" ]]; then PATH="$dir:$PATH"; fi
    test_timeout_functionality
    PATH="$saved"
}

# Full mock run with Homebrew and the other tools left on (stubs), so the
# offline guard has downloads to skip. Usage: run_mock_full [args] > log 2>&1
run_mock_full() {
    MOCK_MODE=1 skip_file_logging=1 skip_battery_check=1 htz --mock "$@"
}

test_offline_unattended_skips_downloads() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Unattended run with no network: downloads skipped, local work and summary kept"

    local out rc fails="" mutations_before
    : > "$HTZ_STUB_LOG"
    mutations_before=$(wc -l < "$HTZ_STUB_MUTATIONS")
    echo 'brew "jq"' > "$HOME/Brewfile"
    out=$(STUB_PING_EXIT=2 STUB_CURL_EXIT=28 run_mock_full --unattended 2>&1) && rc=0 || rc=$?
    rm -f "$HOME/Brewfile"
    [[ $rc -eq 0 ]] || fails+=" exit=$rc"
    [[ "$out" == *"Updates completed with"* ]] || fails+=" no-summary"
    local said
    said=$(grep -cE '^  [0-9]+\. Warning: Network check failed, so this unattended run skips every download' <<< "$out" || true)
    [[ "$said" == 1 ]] || fails+=" offline-warning-in-summary=$said"
    [[ "$out" == *"Updates may fail without internet connection"* ]] && fails+=" interactive-warning"
    [[ "$out" == *"offline, downloads skipped"* ]] || fails+=" no-offline-notification"
    # Downloads: none ran, each said once that it was skipped
    local w
    for w in "Would run: brew upgrade" "Would run: npm install" "Would run: mas upgrade" \
             "Would run: pod repo update" "Would run: rustup update" "gem update" \
             "Updating Sparkle apps" "Updating Claude Code CLI" "Would run: brew bundle install" \
             "Would run: docker system prune"; do
        [[ "$out" == *"$w"* ]] && fails+=" ran[$w]"
    done
    for w in "brew outdated" "npm outdated" "softwareupdate --list" "pip freeze"; do
        grep -q "^$w" "$HTZ_STUB_LOG" && fails+=" probed[$w]"
    done
    for w in "brew outdated and brew upgrade" "softwareupdate" "Mac App Store updates" \
             "antares self-update" "Sparkle app updates" "update size estimate" \
             "self-update, VS Code extensions, Claude Code, GSD" "brew bundle install"; do
        [[ "$out" == *"Skipped (offline): $w"* ]] || fails+=" not-said[$w]"
    done
    # Local work still ran
    for w in "Would run: brew cleanup -s" "Would run: brew autoremove" "Would run: brew doctor" \
             "Would run: uv cache prune" \
             "Checking disk space" "Checking system uptime"; do
        [[ "$out" == *"$w"* ]] || fails+=" missing[$w]"
    done
    [[ "$(wc -l < "$HTZ_STUB_MUTATIONS")" == "$mutations_before" ]] || fails+=" mock-mutated"

    if [[ -z "$fails" ]]; then
        log_pass "Downloads skipped and named once; cleanup, brew doctor and the summary still ran"
    else
        log_fail "Offline unattended run:$fails"
    fi
}

test_offline_interactive_and_online_unchanged() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "No network in an interactive run, or network in an unattended run: downloads still run"

    local out rc fails=""
    out=$(STUB_PING_EXIT=2 STUB_CURL_EXIT=28 run_mock_full 2>&1) && rc=0 || rc=$?
    [[ $rc -eq 0 ]] || fails+=" interactive-exit=$rc"
    [[ "$out" == *"Warning: Network connectivity check failed. Updates may fail without internet connection."* ]] || fails+=" interactive-no-warning"
    [[ "$out" == *"Would run: brew upgrade --cask --greedy"* ]] || fails+=" interactive-no-upgrade"
    [[ "$out" == *"Skipped (offline)"* ]] && fails+=" interactive-skipped"

    echo 'brew "jq"' > "$HOME/Brewfile"
    out=$(STUB_PING_EXIT=0 run_mock_full --unattended 2>&1) && rc=0 || rc=$?
    rm -f "$HOME/Brewfile"
    [[ $rc -eq 0 ]] || fails+=" online-exit=$rc"
    # The steps the offline test expects skipped do run online
    local w
    for w in "Would run: brew bundle install" "gem update" "Updating Sparkle apps" \
             "Would run: mas upgrade" "Would run: pod repo update" "Updating Claude Code CLI"; do
        [[ "$out" == *"$w"* ]] || fails+=" online-missing[$w]"
    done
    [[ "$out" == *"Network connectivity: OK"* ]] || fails+=" online-not-ok"
    [[ "$out" == *"Would run: brew upgrade --cask --greedy"* ]] || fails+=" online-no-upgrade"
    [[ "$out" == *"Skipped (offline)"* || "$out" == *"Warning: Network"* ]] && fails+=" online-skipped"

    if [[ -z "$fails" ]]; then
        log_pass "Interactive offline run warns and goes on; online unattended run upgrades"
    else
        log_fail "Network guard scope:$fails"
    fi
}

# ping and curl that behave like a Mac in mainland China: a ping reply takes
# longer than 5 ms (macOS ping -W is in milliseconds), Google is blocked,
# Apple and GitHub answer. STUB_ICMP_BLOCKED=1: no ping reply at all.
# STUB_DNS_DOWN=1: no name resolves in time (only a URL with an IP works).
make_china_net_stubs() {  # bin_dir calls_file
    mkdir -p "$1"
    cat > "$1/ping" <<STUB
#!/bin/bash
echo "ping \$*" >> "$2"
[[ -n "\${STUB_ICMP_BLOCKED:-}" ]] && exit 2
args=" \$* "
[[ "\$args" == *" -t "* ]] && exit 0
exit 2
STUB
    cat > "$1/curl" <<STUB
#!/bin/bash
echo "curl \$*" >> "$2"
case "\$*" in *google*) exit 28 ;; esac
if [[ -n "\${STUB_DNS_DOWN:-}" ]]; then
  case "\$*" in *"://"[0-9]*) exit 0 ;; esac
  exit 28
fi
exit 0
STUB
    chmod +x "$1/ping" "$1/curl"
}

test_network_probe_no_false_negative() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Network probe: a slow ping or a blocked Google is still a working network"

    if [[ "$OSTYPE" != darwin* ]]; then
        log_skip "Network probe: macOS ping semantics only"
        return
    fi
    local fx="$TEST_DIR/china-net" calls="$TEST_DIR/china-net/calls" out fails="" line n
    make_china_net_stubs "$fx/bin" "$calls"

    : > "$calls"
    # shellcheck disable=SC2119  # no arguments: a default fast run
    out=$(PATH="$fx/bin:$PATH" run_htotheizzo_fast 2>&1) || fails+=" slow-ping-exit"
    [[ "$out" == *"Network connectivity: OK"* ]] || fails+=" slow-ping-not-ok"

    : > "$calls"
    # shellcheck disable=SC2119  # no arguments: a default fast run
    out=$(PATH="$fx/bin:$PATH" STUB_ICMP_BLOCKED=1 run_htotheizzo_fast 2>&1) || fails+=" no-icmp-exit"
    [[ "$out" == *"Network connectivity: OK"* ]] || fails+=" no-icmp-not-ok"
    # Every probe is bounded
    n=0
    while IFS= read -r line; do
        n=$((n + 1))
        case "$line" in
            "ping "*) [[ " $line " =~ \ -t\ [1-9]\  ]] || fails+=" unbounded[$line]" ;;
            "curl "*) [[ " $line " =~ \ --max-time\ [1-9]\  ]] || fails+=" unbounded[$line]" ;;
        esac
    done < "$calls"
    (( n >= 1 && n <= 5 )) || fails+=" probes=$n"

    : > "$calls"
    # shellcheck disable=SC2119  # no arguments: a default fast run
    out=$(PATH="$fx/bin:$PATH" STUB_ICMP_BLOCKED=1 STUB_DNS_DOWN=1 run_htotheizzo_fast 2>&1) || fails+=" no-dns-exit"
    [[ "$out" == *"Network connectivity: OK"* ]] || fails+=" no-icmp-slow-dns-not-ok"
    rm -rf "$fx"

    if [[ -z "$fails" ]]; then
        log_pass "Slow ping, blocked Google and ping blocked with slow DNS all count as online; every probe bounded"
    else
        log_fail "Network probe:$fails"
    fi
}

# brew for the time-limit and cask-warning tests; every call is appended to
# $STUB_BREW_CALLS. STUB_BREW_MODE:
#   hang     both upgrades start a child and wait 20s (a stalled download);
#            every pid goes to $STUB_BREW_PIDS so the test can look for leftovers
#   hangcask only the cask upgrade hangs
#   hangoutdated  brew outdated (any form) hangs
#   hangbundle    brew bundle check says "install needed", and the install hangs
#   dupfail  the cask upgrade fails and names each cask twice, as brew does
make_brew_limit_stub() {  # bin_dir
    mkdir -p "$1"
    cat > "$1/brew" <<'STUB'
#!/bin/bash
echo "brew $*" >> "${STUB_BREW_CALLS:-/dev/null}"
hang() {
  echo $$ >> "$STUB_BREW_PIDS"
  sleep 20 & echo $! >> "$STUB_BREW_PIDS"
  wait
}
case "$*" in
  outdated*)
    [[ "${STUB_BREW_MODE:-}" == hangoutdated ]] && hang
    exit 0
    ;;
  "bundle check"*)
    [[ "${STUB_BREW_MODE:-}" == hangbundle ]] && exit 1
    exit 0
    ;;
  "bundle install"*)
    [[ "${STUB_BREW_MODE:-}" == hangbundle ]] && hang
    exit 0
    ;;
  "upgrade --cask --greedy"|upgrade)
    case "${STUB_BREW_MODE:-}" in
      hang|hangcask)
        [[ "$STUB_BREW_MODE" == hangcask && "$*" == upgrade ]] && exit 0
        echo $$ >> "$STUB_BREW_PIDS"
        sleep 20 & echo $! >> "$STUB_BREW_PIDS"
        sleep 20 & echo $! >> "$STUB_BREW_PIDS"
        wait
        ;;
      dupfail)
        [[ "$*" == upgrade ]] && exit 0
        echo "Error: Cask 'notion' download failed: Operation timed out"
        echo "Error: Cask 'lm-studio' download failed: Operation timed out"
        echo "Error: Problems with multiple casks:"
        echo "Cask 'notion': Download failed"
        echo "Cask 'lm-studio': Download failed"
        exit 1
        ;;
    esac
    ;;
esac
exit 0
STUB
    chmod +x "$1/brew"
}

# Real (non-mock) only_brew run, sudo skipped, with the brew stub in front.
# stdin is not a terminal, as under launchd (from a terminal, brew upgrades
# would run in the foreground mode). FIXTURE_TTY=1: run it in a terminal
# made by script(1) instead, as a person would.
run_brew_limit_fixture() {  # fixture_dir [env assignments...]
    local fx="$1"
    shift
    (
        # shellcheck disable=SC2163  # each argument is a NAME=value to export
        export "$@"
        export PATH="$fx/bin:$PATH" SKIP_SUDO=1 skip_file_logging=1 only_brew=1 \
            STUB_BREW_CALLS="$fx/calls" STUB_BREW_PIDS="$fx/pids"
        if [[ -n "${FIXTURE_TTY:-}" ]]; then
            assert_safe_env
            /usr/bin/script -q /dev/null "${HTZ_SCRIPT:-./htotheizzo.sh}" </dev/null | tr -d '\r'
        else
            htz </dev/null
        fi
    )
}

test_brew_upgrade_time_limit() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "A hanging brew upgrade is stopped at its limit; the run goes on"

    local fx="$TEST_DIR/brew-limit" fails="" out rc start took label dir pid verbose mode
    local stops_file="${XDG_STATE_HOME:-$HOME/.local/state}/htotheizzo/brew_stopped_runs"
    make_brew_limit_stub "$fx/bin"
    dir=$(real_timeout_dir)
    local tty
    # terminal: a person's run; only brew itself is stopped, its children
    # live on, and the run must not wait for them
    for label in bash-fallback verbose cask-only timeout-tool terminal; do
        verbose="" mode=hang tty=""
        [[ "$label" == verbose ]] && verbose=1
        [[ "$label" == cask-only ]] && mode=hangcask
        [[ "$label" == terminal ]] && tty=1
        if [[ "$label" == timeout-tool || "$label" == terminal ]]; then
            [[ -n "$dir" ]] || continue
            [[ -z "$tty" || -x /usr/bin/script ]] || continue
            mkdir -p "$fx/bin" && ln -sf "$dir"/* "$fx/bin/"
        fi
        : > "$fx/calls"; : > "$fx/pids"
        rm -f "$stops_file"
        start=$SECONDS
        # only_dev_caches too: its Homebrew cache prune must also hold off
        out=$(run_brew_limit_fixture "$fx" "STUB_BREW_MODE=$mode" "VERBOSE_MODE=$verbose" "FIXTURE_TTY=$tty" only_dev_caches=1 \
            HTOTHEIZZO_BREW_CASK_TIMEOUT=2 HTOTHEIZZO_BREW_FORMULA_TIMEOUT=2 2>&1) && rc=0 || rc=$?
        took=$((SECONDS - start))
        [[ $rc -eq 0 ]] || fails+=" $label:exit=$rc"
        # Two 2s limits take about 6s; the children sleep 20s, so a run that
        # waited for them takes 20s or more
        (( took < 15 )) || fails+=" $label:took=${took}s"
        [[ "$out" =~ \ [0-9]+\.\ Warning:\ brew\ upgrade\ --cask\ --greedy\ timed\ out\ after\ 2s ]] || fails+=" $label:no-cask-timeout"
        if [[ "$mode" == hangcask ]]; then
            [[ "$out" == *"Warning: brew upgrade timed out"* ]] && fails+=" $label:formula-timed-out"
        else
            [[ "$out" =~ \ [0-9]+\.\ Warning:\ brew\ upgrade\ timed\ out\ after\ 2s ]] || fails+=" $label:no-formula-timeout"
        fi
        [[ "$out" == *"Warning: brew upgrade failed"* || "$out" == *"Warning: brew cask upgrade failed"$'\n'* ]] && fails+=" $label:also-failed"
        # The run goes on with no brew cleanup at all: even a plain one
        # deletes the partial (*.incomplete) downloads the next run resumes
        grep -q "^brew cleanup" "$fx/calls" && fails+=" $label:cleanup-ran"
        [[ "$out" == *"brew cleanup skipped: an upgrade stopped part-way (1 run(s) in a row)"* ]] || fails+=" $label:no-kept-note"
        [[ "$(cat "$stops_file" 2>/dev/null)" == 1 ]] || fails+=" $label:stops-not-counted"
        [[ "$out" == *"Homebrew cache kept: an upgrade stopped part-way"* ]] || fails+=" $label:dev-caches-pruned"
        grep -q "^brew autoremove" "$fx/calls" || fails+=" $label:no-autoremove-after"
        grep -q "^brew doctor" "$fx/calls" || fails+=" $label:no-doctor-after"
        [[ $(wc -l < "$fx/pids") -ge 3 ]] || fails+=" $label:hang-not-started"
        while read -r pid; do
            if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
                # In a terminal run only brew is stopped: its children may stay
                [[ -n "$tty" ]] || fails+=" $label:left-running[$pid]"
                kill -9 "$pid" 2>/dev/null || true
            fi
        done < "$fx/pids"
        rm -f "$fx/bin/timeout" "$fx/bin/gtimeout"
    done
    [[ -n "$dir" ]] || log "  (no timeout tool on this machine: bash fallback only)"

    # The 7th stopped run in a row cleans up anyway (the cache cannot grow
    # forever) and starts the count again
    mkdir -p "${stops_file%/*}"; echo 6 > "$stops_file"
    : > "$fx/calls"; : > "$fx/pids"
    out=$(run_brew_limit_fixture "$fx" STUB_BREW_MODE=hangcask HTOTHEIZZO_BREW_CASK_TIMEOUT=1 2>&1) || fails+=" seventh:exit"
    grep -qx "brew cleanup -s" "$fx/calls" || fails+=" seventh:no-cleanup"
    [[ "$out" == *"brew cleanup runs anyway: upgrades stopped part-way 7 runs in a row"* ]] || fails+=" seventh:no-note"
    [[ -e "$stops_file" ]] && fails+=" seventh:count-kept"
    while read -r pid; do [[ -n "$pid" ]] && kill -9 "$pid" 2>/dev/null || true; done < "$fx/pids"

    # A run whose upgrades finish cleans up as usual and clears the count
    echo 2 > "$stops_file"
    : > "$fx/calls"
    out=$(run_brew_limit_fixture "$fx" STUB_BREW_MODE=ok 2>&1) || fails+=" done:exit"
    grep -qx "brew cleanup -s" "$fx/calls" || fails+=" done:no-cleanup"
    [[ -e "$stops_file" ]] && fails+=" done:count-kept"

    # Offline after a stopped run: the downloads wait for the next online run;
    # a mock run reads the count but writes nothing
    echo 2 > "$stops_file"
    out=$(STUB_PING_EXIT=2 STUB_CURL_EXIT=28 run_mock_full --unattended 2>&1) || fails+=" offline:exit"
    [[ "$out" == *"brew cleanup skipped: a recent upgrade stopped part-way"* ]] || fails+=" offline:cleaned"
    [[ "$out" == *"Homebrew cache kept: an upgrade stopped part-way"* || "$out" != *"Homebrew cache:"* ]] || fails+=" offline:pruned"
    [[ "$(cat "$stops_file" 2>/dev/null)" == 2 ]] || fails+=" offline:count-changed"
    rm -f "$stops_file"

    # A bad limit falls back to the default, and --help names both settings
    out=$(MOCK_MODE=1 skip_file_logging=1 only_brew=1 HTOTHEIZZO_BREW_CASK_TIMEOUT=soon htz 2>&1) || fails+=" bad-limit-exit"
    [[ "$out" == *"HTOTHEIZZO_BREW_CASK_TIMEOUT=soon is not a positive number of seconds; using 1800"* ]] || fails+=" bad-limit-not-said"
    out=$(htz --help 2>&1) || true
    [[ "$out" == *"HTOTHEIZZO_BREW_CASK_TIMEOUT"* && "$out" == *"HTOTHEIZZO_BREW_FORMULA_TIMEOUT"* ]] || fails+=" help"
    rm -rf "$fx"

    if [[ -z "$fails" ]]; then
        log_pass "Upgrades stopped after 2s with a warning each (also verbose, cask only), nothing left running, downloads kept, doctor still ran"
    else
        log_fail "brew time limit:$fails"
    fi
}

# _run_with_limit: prefers gtimeout, maps a KILL after the limit (137) to
# 124, keeps a 137 that came before the limit, and uses the bash fallback
# (which stops the whole tree) when no timeout tool is on PATH
test_run_with_limit_exit_codes() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "_run_with_limit exit codes and tool choice"

    local bin="$TEST_DIR/fake-timeout" saved="$PATH" fails="" rc t
    mkdir -p "$bin"
    # Fake timeout tools: record how they were called, wait FAKE_WAIT
    # seconds, exit FAKE_RC
    for t in gtimeout timeout; do
        # shellcheck disable=SC2016  # $* and FAKE_* expand in the fake, not here
        printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\nsleep "${FAKE_WAIT:-0}"\nexit "${FAKE_RC:-0}"\n' "$t" "$bin" > "$bin/$t"
        chmod +x "$bin/$t"
    done
    load_cleanup_helpers
    restore_suite_log
    PATH="$bin:$saved"

    : > "$bin/calls"
    FAKE_WAIT=1 FAKE_RC=137 _run_with_limit 1 true </dev/null && rc=0 || rc=$?
    [[ $rc -eq 124 ]] || fails+=" kill-after-limit=$rc"
    grep -q "^gtimeout -k 30 1 true$" "$bin/calls" || fails+=" not-gtimeout[$(tr '\n' '|' < "$bin/calls")]"

    FAKE_WAIT=0 FAKE_RC=137 _run_with_limit 5 true </dev/null && rc=0 || rc=$?
    [[ $rc -eq 137 ]] || fails+=" early-137=$rc"

    # Someone at the terminal: the command stays in the foreground group
    : > "$bin/calls"
    _limit_foreground=1 _run_with_limit 1 true </dev/null && rc=0 || rc=$?
    grep -q "^gtimeout --foreground -k 30 1 true$" "$bin/calls" || fails+=" no-foreground[$(tr '\n' '|' < "$bin/calls")]"

    rm -f "$bin/gtimeout"; hash -r; : > "$bin/calls"
    FAKE_RC=3 _run_with_limit 5 true </dev/null && rc=0 || rc=$?
    [[ $rc -eq 3 ]] || fails+=" command-status=$rc"
    grep -q "^timeout -k 30 5 true$" "$bin/calls" || fails+=" not-timeout"

    # No tool: the bash fallback stops a command and the child it started
    rm -f "$bin/timeout"; hash -r
    local pidfile="$bin/pids" start=$SECONDS pid
    _run_with_limit 1 bash -c 'sleep 30 & echo $! > "$1"; sleep 30' _ "$pidfile" </dev/null && rc=0 || rc=$?
    [[ $rc -eq 124 ]] || fails+=" fallback=$rc"
    # TERM then CONT: done in about the limit, not after the 5s KILL wait
    # (under 5s: room for a busy machine, still short of the 6s a KILL takes)
    (( SECONDS - start < 5 )) || fails+=" fallback-slow=$((SECONDS - start))s"
    pid=$(cat "$pidfile" 2>/dev/null || true)
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        fails+=" fallback-left-child"
        kill -9 "$pid" 2>/dev/null || true
    fi

    # No tool and someone at the terminal: no limit (they can stop it)
    start=$SECONDS
    _limit_foreground=1 _run_with_limit 1 sleep 2 </dev/null && rc=0 || rc=$?
    [[ $rc -eq 0 && $((SECONDS - start)) -ge 2 ]] || fails+=" foreground-no-tool=$rc"

    PATH="$saved"
    hash -r
    rm -rf "$bin"
    if [[ -z "$fails" ]]; then
        log_pass "gtimeout first, 137 after the limit => 124, early 137 kept, --foreground when asked, fallback stops the tree"
    else
        log_fail "_run_with_limit:$fails"
    fi
}

# _mutate_limited picks the foreground mode only with a terminal and without
# --unattended. Runs under script(1) for a real terminal; skips without it.
test_brew_limit_foreground_choice() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Brew upgrades use the foreground mode only in an attended terminal run"

    if [[ ! -x /usr/bin/script ]]; then
        log_skip "Foreground choice: no script(1) to provide a terminal"
        return
    fi
    local drv="$TEST_DIR/fg-choice.sh" fails="" out
    # shellcheck disable=SC2016  # the $ lines expand in the driver, not here
    {
        echo 'set -euo pipefail; MOCK_MODE=""; UNATTENDED="${UNATTENDED:-}"'
        sed -n '/^_mutate_limited() {/,/^}/p; /^_limited() {/,/^}/p' htotheizzo.sh
        echo '_run_with_limit() { echo "fg=[${_limit_foreground:-}]"; }'
        echo '_mutate_limited 5 brew upgrade'
    } > "$drv"
    out=$(UNATTENDED='' /usr/bin/script -q /dev/null bash "$drv" </dev/null 2>&1 | tr -d '\r') || true
    [[ "$out" == *"fg=[1]"* ]] || fails+=" terminal-attended[$out]"
    out=$(UNATTENDED=1 /usr/bin/script -q /dev/null bash "$drv" </dev/null 2>&1 | tr -d '\r') || true
    [[ "$out" == *"fg=[]"* ]] || fails+=" terminal-unattended[$out]"
    out=$(UNATTENDED='' bash "$drv" </dev/null 2>&1) || true
    [[ "$out" == *"fg=[]"* ]] || fails+=" no-terminal[$out]"
    rm -f "$drv"

    if [[ -z "$fails" ]]; then
        log_pass "Foreground with a terminal; full limit under --unattended or without a terminal"
    else
        log_fail "Foreground choice:$fails"
    fi
}

# brew outdated, brew bundle install and the size estimate's listings have
# a time limit too
test_brew_listing_time_limits() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "A hanging brew outdated or brew bundle install is stopped; the run goes on"

    local fx="$TEST_DIR/brew-list-limit" fails="" out rc start took pid
    make_brew_limit_stub "$fx/bin"

    # brew outdated --greedy before the upgrades
    : > "$fx/calls"; : > "$fx/pids"
    start=$SECONDS
    out=$(run_brew_limit_fixture "$fx" STUB_BREW_MODE=hangoutdated HTOTHEIZZO_OUTDATED_TIMEOUT=2 2>&1) && rc=0 || rc=$?
    took=$((SECONDS - start))
    [[ $rc -eq 0 ]] || fails+=" outdated:exit=$rc"
    (( took < 15 )) || fails+=" outdated:took=${took}s"
    [[ "$out" =~ \ [0-9]+\.\ Warning:\ brew\ outdated\ --greedy\ timed\ out\ after\ 2s ]] || fails+=" outdated:no-warning"
    grep -q "^brew upgrade --cask --greedy" "$fx/calls" || fails+=" outdated:no-upgrade-after"

    # The size estimate (health checks, so a full mock run)
    : > "$fx/calls"
    start=$SECONDS
    out=$(PATH="$fx/bin:$PATH" STUB_BREW_MODE=hangoutdated HTOTHEIZZO_OUTDATED_TIMEOUT=2 \
        STUB_BREW_CALLS="$fx/calls" STUB_BREW_PIDS="$fx/pids" run_mock_full </dev/null 2>&1) && rc=0 || rc=$?
    took=$((SECONDS - start))
    [[ $rc -eq 0 ]] || fails+=" estimate:exit=$rc"
    (( took < 20 )) || fails+=" estimate:took=${took}s"
    [[ "$out" == *"Note: brew outdated took over 2s; no Homebrew size estimate"* ]] || fails+=" estimate:no-note"
    [[ "$out" == *"Updates completed"* ]] || fails+=" estimate:no-summary"

    # brew bundle install after the upgrades
    echo 'brew "jq"' > "$HOME/Brewfile"
    : > "$fx/calls"
    start=$SECONDS
    out=$(run_brew_limit_fixture "$fx" STUB_BREW_MODE=hangbundle only_dev_caches=1 HTOTHEIZZO_BREW_BUNDLE_TIMEOUT=2 2>&1) && rc=0 || rc=$?
    took=$((SECONDS - start))
    rm -f "$HOME/Brewfile"
    [[ $rc -eq 0 ]] || fails+=" bundle:exit=$rc"
    (( took < 15 )) || fails+=" bundle:took=${took}s"
    [[ "$out" =~ \ [0-9]+\.\ Warning:\ brew\ bundle\ install\ timed\ out\ after\ 2s ]] || fails+=" bundle:no-warning"
    [[ "$out" == *"Warning: brew bundle install failed"* ]] && fails+=" bundle:also-failed"
    grep -q "^brew doctor" "$fx/calls" || fails+=" bundle:no-doctor-after"
    [[ "$out" == *"Homebrew cache kept: an upgrade stopped part-way"* ]] || fails+=" bundle:cache-pruned"

    while read -r pid; do
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            fails+=" left-running[$pid]"
            kill -9 "$pid" 2>/dev/null || true
        fi
    done < "$fx/pids"
    out=$(htz --help 2>&1) || true
    [[ "$out" == *"HTOTHEIZZO_BREW_BUNDLE_TIMEOUT"* && "$out" == *"HTOTHEIZZO_OUTDATED_TIMEOUT"* ]] || fails+=" help"
    rm -rf "$fx"

    if [[ -z "$fails" ]]; then
        log_pass "brew outdated, the size estimate and brew bundle install each stopped after 2s; the run went on"
    else
        log_fail "brew listing time limits:$fails"
    fi
}

test_cask_failure_names_once() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "A failed cask upgrade names each cask once"

    local fx="$TEST_DIR/brew-dup" out fails=""
    make_brew_limit_stub "$fx/bin"
    : > "$fx/calls"
    out=$(run_brew_limit_fixture "$fx" STUB_BREW_MODE=dupfail 2>&1) || fails+=" exit=$?"
    [[ "$out" =~ \ [0-9]+\.\ Warning:\ brew\ cask\ upgrade\ failed\ for:\ notion,\ lm-studio$'\n' ]] || fails+=" not-once[$(grep -m1 'cask upgrade failed for' <<< "$out")]"
    rm -rf "$fx"

    if [[ -z "$fails" ]]; then
        log_pass "Warning lists notion, lm-studio once each"
    else
        log_fail "Cask warning:$fails"
    fi
}

test_sparkle_filter_without_brew_section() {
    TESTS_RUN=$((TESTS_RUN + 1))
    log_test "Sparkle skips Homebrew cask apps even when the brew section is off"

    local fixture_dir; fixture_dir=$(mktemp -d "$TMPDIR/fixture.XXXXXX")
    make_sparkle_fixture "$fixture_dir" "CaskApp"
    make_cask_brew_stub "$fixture_dir/bin"
    local target="{\"target\": \"$fixture_dir/Applications/CaskApp.app\"}"
    local fails="" label out
    local -a extra
    for label in only-sparkle skip-brew; do
        case "$label" in
            only-sparkle) extra=(only_sparkle=1) ;;
            skip-brew)    extra=(only_sparkle=1 skip_brew=1) ;;
        esac
        out=$(
            export "${extra[@]}" "STUB_CASKS=caskapp other" "STUB_INFO=$target"
            PATH="$fixture_dir/bin:$PATH" ANTARES_DIR="$fixture_dir/antares" \
                SPARKLE_APP_DIRS="$fixture_dir/Applications" \
                HOME="$fixture_dir/home" MOCK_MODE=1 skip_file_logging=1 htz 2>&1
        ) || fails+=" $label:exit=$?"
        [[ "$out" == *"already kept current by Homebrew cask: CaskApp"* ]] || fails+=" $label:not-skipped"
        [[ "$out" == *"[MOCK] Would update Sparkle app: CaskApp"* ]] && fails+=" $label:updated-twice"
    done
    rm -rf "$fixture_dir"

    if [[ -z "$fails" ]]; then
        log_pass "Cask app skipped under only_sparkle=1 and skip_brew=1"
    else
        log_fail "Sparkle cask filter:$fails"
    fi
}

run_offline_guard_tests() {
    log_section "Offline Guard & Brew Time Limits"
    test_offline_unattended_skips_downloads
    test_offline_interactive_and_online_unchanged
    test_network_probe_no_false_negative
    test_brew_upgrade_time_limit
    test_run_with_limit_exit_codes
    test_brew_limit_foreground_choice
    test_brew_listing_time_limits
    test_cask_failure_names_once
    test_sparkle_filter_without_brew_section
}

# ============================================================================
# MAIN
# ============================================================================

main() {
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "htotheizzo Test Suite"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    cd "$(dirname "$0")"
    local test_only="${TEST_ONLY:-}"
    setup

    # TEST_ONLY=sudo runs just the unattended-sudo tests (fast iteration);
    # TEST_ONLY=containment just the mock-mode containment tests;
    # TEST_ONLY=tm just the Time Machine doctor tests; TEST_ONLY=gui just the GUI
    # install and launcher tests; TEST_ONLY=offline the offline guard and brew
    # time limit tests
    case "$test_only" in
        sudo) run_unattended_sudo_tests ;;
        containment) run_containment_tests ;;
        tm) run_time_machine_tests ;;
        gui) run_gui_tests ;;
        offline) run_offline_guard_tests ;;
    esac
    if [[ -n "$test_only" ]]; then
        cleanup
        print_summary && exit 0 || exit 1
    fi

    log_section "Skip Flags & CLI"
    test_skip_flags
    test_help_flag
    test_dry_run_flag
    test_gsd_only_mode

    log_section "Mock Mode & Health Checks"
    test_mock_mode
    test_health_checks
    test_error_tracking

    log_section "Cache Cleanup"
    test_cache_find_pattern
    test_cache_deletion
    test_cache_performance
    test_timeout_functionality_real
    test_timeout_skip_visible
    test_empty_directory
    test_permissions
    test_run_cleanup_outcomes
    test_path_size_partial

    log_section "Integration"
    test_full_integration

    log_section "Sparkle App Updates"
    test_sparkle_skip_flag
    test_sparkle_missing_antares
    test_sparkle_mock_mode
    test_sparkle_delegation
    test_sparkle_antares_ignore
    test_sparkle_no_apps_found
    test_sparkle_failure_tolerance
    test_sparkle_regression
    test_sparkle_cask_probe

    run_unattended_sudo_tests
    run_time_machine_tests
    run_gui_tests
    run_offline_guard_tests

    run_containment_tests

    cleanup

    if print_summary; then
        exit 0
    else
        exit 1
    fi
}

main "$@"
