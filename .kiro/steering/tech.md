# Technology Stack

## Architecture

Two independent layers that share no runtime coupling:

1. **Shell script layer** (`htotheizzo.sh`): Bash with `set -euo pipefail`. Handles all package manager logic. OS-detected branching (macOS / Linux / Windows). No external dependencies beyond standard POSIX tools.
2. **GUI layer** (`gui/`): Electron 39+ app. Spawns the shell script in a PTY via `node-pty`. Communicates over IPC. The GUI is a wrapper — it has no update logic of its own.

## Core Technologies

- **Language**: Bash (shell script), JavaScript (GUI)
- **Framework**: Electron 39+ (GUI only)
- **Runtime**: Node.js 18+ (GUI only), macOS/Linux/Windows shell (script)

## Key Technical Decisions

- **Structured progress events**: The script emits `PROGRESS:<label>` lines on stdout; the GUI parser reads these to drive the progress display. This is the approved pattern — do not use `simulateProgress()` for new work.
- **Sudo keepalive**: A background `sudo -v` loop (`keep_sudo_alive()`) runs for the duration of `update()`. Do not add additional `sudo -v` calls at the top of individual updater blocks.
- **Mock mode is a hard guarantee (`mutate`)**: `MOCK_MODE=1` (`--mock`, `--dry-run`) must never change anything on the machine. Every command that installs, upgrades, deletes, cleans, restarts, opens an app, sends a notification or writes a setting goes through `mutate <cmd> <args...>` (or `maybe_run "<string>"`, `run_with_fallback`, `_run_cleanup`, which are mock-aware too). Under mock they log `[MOCK] Would run: ...` and return 0; with mock off, `mutate "$@"` runs exactly the same command. Read-only probes (`--version`, `brew outdated`, `docker info`, `git rev-parse`) are called directly. In mock mode `sudo`, `open`, `osascript` and `killall` are also shadowed as a second line of defense, file logging and log rotation are off, and the setup flags (`--install-launchd`, `--install-sudoers`, ...) only log, wherever `--mock` appears on the command line. A new mutating command without `mutate` fails `test_mock_containment` in `test.sh`, provided its tool is in test.sh's `STUB_TOOLS` (`test_static_guards` fails if a tool gated with `command_exists`, `_dev_tool_present` or `command -v` has no stub) and it is called through `PATH`: never call a tool by absolute path (`/usr/bin`, `/opt/homebrew`, `/usr/local`, `/Applications`, ...) outside `sudo` (`test_static_guards` checks an allowlist).
- **`command_exists()`**: Always gate on this before invoking a tool. Absence of a tool is silent skip, not an error.
- **`MAS_NO_AUTO_INDEX=1`**: Set before `mas upgrade` to suppress the auto-index warning.
- **`only_<name>=1` mode**: Complement to `skip_<name>=1`. When any `only_*` var is set, `command_exists` silently skips everything not listed. Implemented via `_only_mode_active()` (loops over exported names with `compgen -e`; never `env | grep -q`, which can fail under `pipefail` when grep quits early) + `only_${name}` var check. Use for targeted runs (e.g. `only_brew=1 only_npm=1`).
- **`SKIP_SUDO=1`**: Disables the `keep_sudo_alive()` loop for non-interactive/test environments. `test.sh` sets what it needs itself: run it with no variables.
- **`test.sh` is safe by construction**: it builds its own fake `HOME` and a `PATH` made only of recording stubs (brew, npm, docker, sudo, open, osascript, softwareupdate, git, defaults, ...) and a short list of plain utilities, with no `/usr/bin`, `/bin` or Homebrew dir, and refuses to run otherwise (`assert_safe_env`). Every run of `htotheizzo.sh` goes through `htz`, which checks again and refuses a real (non-mock) run unless it is limited with `only_<name>=1` or is `--help`, `--status` or `--uninstall-sudoers` (stubs only). It also clears exported bash functions and variables such as `GIT_DIR` and `BASH_ENV` that could get around the stubs. Never run `htotheizzo.sh` itself in a test or agent session outside mock mode; for extra safety run the suite under `sandbox-exec` with a profile that denies writes outside a temp dir and all network.
- **Sparkle app discovery**: `update_sparkle_apps()` does a two-pass filesystem-only scan (`defaults read <app>/Contents/Info SUFeedURL`) before any network calls, so discovered apps are logged up front. Do not gate this section on `command_exists` — there's no local binary to check; gate on `should_run sparkle` and the antares updater's executable bit instead.
- **`should_run <name>`**: Preferred gating helper over ad-hoc `skip_<name>`/`only_<name>` checks inline — wraps both modes in one call (used by the sparkle and disk_maintenance sections).
- **Preflight check pattern**: `check_disk_space`, `check_network`, `check_uptime`, `check_battery` each gate on their own `skip_<check>_check=1` var, log warnings, and always `return 0` — a failed/skipped check never aborts the run. Follow this shape for new advisory checks.
- **File logging**: `setup_file_logging()` sets `LOG_FILE` (default `~/logs/htotheizzo.log`), calls `rotate_logs()`, then `log()` appends to it directly. Gated on `skip_file_logging=1`. Deliberately avoids `exec ... | tee` (caused hanging issues).
- **`send_notification <title> <message>`**: Best-effort native notification (`osascript` on macOS, `notify-send` on Linux). Gated on `skip_notifications=1`. Only logs on confirmed send — silent no-op if the OS notifier is unavailable.
- **Unattended sudo allowlist (`SUDOERS_ALLOWED_CMDS`)**: In `--unattended` runs, `sudo` is a shell function that only runs a call when the `--install-sudoers` rule is active (probe: `sudo -k -n /usr/bin/true htotheizzo-probe-<hash>`) and the call matches an allowlist entry exactly; everything else is logged `Skipped (needs sudo)` and counted. To make a new root step run unattended, add its exact command line (absolute path + exact args) to the array and call it in exactly that form. Never add a shell, wildcard args, an editable script, or a binary that executes user-controllable code (that is why `xcodebuild` and `periodic` are excluded); changing the list changes the probe hash, so users must re-run `--install-sudoers`. A `sudo` inside `$(...)` loses the skip counter (subshell): count it in the parent, as the gem block does.
- **macOS updates are attended-only**: unattended runs only list them (`PENDING_OS_UPDATES`, "macOS updates pending" in the notification); Apple Silicon needs owner credentials that sudo can't supply.
- **Spotlight rebuild is opt-in**: `mac_spotlight_rebuild` runs only with `spotlight_rebuild=1` or `only_spotlight=1`.

## Development Standards

### Shell
- `set -euo pipefail` at the top — strict mode is on
- All fallible commands end with `|| log "Warning: ..."` to prevent aborting the entire run
- New package manager blocks follow the existing `if command_exists <tool>; then ... fi` pattern

### GUI
- IPC channels: `run-htotheizzo` (start), `stop-htotheizzo` (stop), `htotheizzo-output` (stream), `htotheizzo-done` (complete)
- `preload.js` exposes the IPC bridge — do not access `ipcRenderer` directly from renderer code

## Development Environment

### Required Tools
- Bash 3.2 compatible code, no newer Bash required: `htotheizzo.sh` runs under macOS's bundled `/bin/bash` (its shebang), so no associative arrays, `${var,,}` or `mapfile`. The `time-machine/` scripts run under whichever `bash` is first on `PATH`, which can be 3.2 too (the `exclude-vendor.sh` launchd agent always uses `/bin/bash`).
- Node.js 18+ and npm (for GUI development)
- Electron (installed via `npm install` in `gui/`)

### Common Commands
```bash
# Run script directly
./htotheizzo.sh

# Run in mock mode (no real changes: every mutating step only logs [MOCK])
./htotheizzo.sh --mock

# Launch GUI (dev mode)
cd gui && npm start

# Run test suite (no variables: it sets up its own stub PATH and fake HOME)
./test.sh
TEST_ONLY=containment ./test.sh   # only the mock-mode containment tests
TEST_ONLY=sudo ./test.sh          # only the unattended-sudo tests
TEST_KEEP=1 ./test.sh             # keep the temp test dir for debugging
```

---
_Document standards and patterns, not every dependency_
