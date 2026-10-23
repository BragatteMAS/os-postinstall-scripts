#!/usr/bin/env bats
# tests/test-regressions.bats -- Unit regressions for fixes 02a73b2..fa03a06.
# Each test names the commit it guards. They isolate one function per test
# (no real installs, no network) so failures point straight at the cause.

load 'lib/bats-support/load'
load 'lib/bats-assert/load'

setup() {
    export NO_COLOR=1
    REPO_ROOT="${BATS_TEST_DIRNAME}/.."
}

# ── parse_flags (commit c44301d) ──────────────────────────────────

# Helper: extracts parse_flags() from setup.sh and runs it with the given args.
# Echoes a single line: DRY_RUN=<v> VERBOSE=<v> UNATTENDED=<v> REMAINING=<...>
_run_parse_flags() {
    bash -c '
        eval "$(awk "/^parse_flags\\(\\) \\{/,/^\\}\$/" "$1")"
        unset DRY_RUN VERBOSE UNATTENDED NONINTERACTIVE
        REMAINING_ARGS=()
        shift
        parse_flags "$@"
        echo "DRY_RUN=${DRY_RUN:-unset} VERBOSE=${VERBOSE:-unset} UNATTENDED=${UNATTENDED:-unset} REMAINING=[${REMAINING_ARGS[*]}]"
    ' _ "${REPO_ROOT}/setup.sh" "$@"
}

@test "[c44301d] parse_flags: --dry-run before positional sets DRY_RUN" {
    run _run_parse_flags --dry-run developer
    assert_success
    assert_output --partial "DRY_RUN=true"
    assert_output --partial "REMAINING=[developer]"
}

@test "[c44301d] parse_flags: --dry-run AFTER positional still sets DRY_RUN" {
    # The original bug: parse_flags broke at the first non-flag, so this
    # combination silently ran a real install.
    run _run_parse_flags developer --dry-run
    assert_success
    assert_output --partial "DRY_RUN=true"
    assert_output --partial "REMAINING=[developer]"
}

@test "[c44301d] parse_flags: interleaved flags and positionals" {
    run _run_parse_flags developer --verbose dotfiles
    assert_success
    assert_output --partial "VERBOSE=true"
    assert_output --partial "REMAINING=[developer dotfiles]"
}

@test "[c44301d] parse_flags: -- terminates option processing" {
    run _run_parse_flags --verbose -- --weird-arg
    assert_success
    assert_output --partial "VERBOSE=true"
    assert_output --partial "REMAINING=[--weird-arg]"
}

# ── wizard stdout/stderr split (commit 02a73b2) ───────────────────

@test "[02a73b2] wizard menu goes to stderr; only profile name to stdout" {
    # The bug: select_profile_interactive printed the menu via echo (stdout),
    # but callers used profile=$(select_profile_interactive ...) — command
    # substitution swallowed the menu. User saw only the read prompt.
    run bash -c '
        unset _LOGGING_SOURCED _PROGRESS_SOURCED _WIZARD_SOURCED
        source "'"$REPO_ROOT"'/src/core/logging.sh"
        source "'"$REPO_ROOT"'/src/core/progress.sh" 2>/dev/null
        source "'"$REPO_ROOT"'/src/core/wizard.sh"
        # Pipe "1\ny" so it picks minimal and confirms.
        # stderr → file (the menu must be there); stdout → captured (only
        # the profile name must be there).
        captured=$(printf "1\ny\n" | select_profile_interactive macos 2>/tmp/_wiz_err)
        echo "STDOUT=[$captured]"
        echo "---STDERR---"
        cat /tmp/_wiz_err
        rm -f /tmp/_wiz_err
    '
    assert_success
    # stdout is exactly the chosen profile, no menu noise
    assert_output --partial "STDOUT=[minimal]"
    # stderr (after marker) carries the menu options
    assert_output --partial "Choose installation profile:"
    assert_output --partial "1) minimal"
    assert_output --partial "2) developer"
    assert_output --partial "3) full"
    assert_output --partial "c) cancel"
}

# ── brew-cask failure classification (commit 8466ff3) ─────────────

# Mocks `brew install --cask` to emit a fixture stderr, then asserts that
# _brew_cask_install translates it into a human-readable reason.
_run_cask_install_with_brew_stderr() {
    local cask="$1" stderr_fixture="$2" rc="${3:-1}"
    bash -c '
        unset _LOGGING_SOURCED _ERRORS_SOURCED _IDEMPOTENT_SOURCED _STATE_SOURCED _PACKAGES_SOURCED
        source "'"$REPO_ROOT"'/src/core/logging.sh"
        source "'"$REPO_ROOT"'/src/core/errors.sh"
        source "'"$REPO_ROOT"'/src/core/idempotent.sh" 2>/dev/null

        # Stub state.sh + packages.sh so brew-cask.sh sources cleanly.
        save_package_state() { :; }
        load_packages() { PACKAGES=(); }
        export -f save_package_state load_packages

        # Stub brew so it never hits the real binary.
        STDERR_FIXTURE="$2"
        BREW_RC="$3"
        brew() {
            if [[ "$1" == "list" ]]; then
                return 1   # "not installed" so install path runs
            fi
            # `brew install --cask <name>`
            echo "$STDERR_FIXTURE" >&2
            return "$BREW_RC"
        }
        export -f brew

        # Skip the "verify Homebrew is available" gate at top of brew-cask.sh
        # by sourcing its function block only.
        eval "$(awk "/^_is_cask_installed\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/macos/install/brew-cask.sh")"
        eval "$(awk "/^_brew_cask_install\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/macos/install/brew-cask.sh")"

        unset DRY_RUN
        BREW_LOG=/dev/null _brew_cask_install "$1" 2>&1
    ' _ "$cask" "$stderr_fixture" "$rc"
}

@test "[8466ff3] cask classify: 'app already exists' → manual-install reason" {
    run _run_cask_install_with_brew_stderr "rectangle" \
        "Error: It seems there is already an App at '/Applications/Rectangle.app'."
    assert_failure
    assert_output --partial "Failed to install: rectangle (app exists at /Applications"
}

@test "[8466ff3] cask classify: unavailable cask → 'cask name not found'" {
    run _run_cask_install_with_brew_stderr "made-up-cask" \
        "Error: Cask 'made-up-cask' is unavailable: No Cask with this name exists."
    assert_failure
    assert_output --partial "cask name not found"
}

@test "[8466ff3] cask classify: connection error → 'network error'" {
    run _run_cask_install_with_brew_stderr "firefox" \
        "curl: (6) Could not resolve host: github.com"
    assert_failure
    assert_output --partial "network error"
}

# ── interactive defaults (Deney's "menu logic inverted" report) ─────

@test "[v5.4.0] show_category_menu default on timeout is 1 (All), not 3 (Skip)" {
    # Previously defaulted to 3 (Skip) — silently un-installed dev-env
    # categories for users who didn't react to the prompt within 30s.
    # New default 1 (All) matches the profile the user picked.
    # v5.6.0: call migrated to prompt_default "Select" <default> "1-3" 30 —
    # the default is now the 2nd positional arg (rendered into the hint).
    grep -qE 'prompt_default "Select" "1" "1-3"' "$REPO_ROOT/src/core/interactive.sh"
    ! grep -qE 'prompt_default "Select" "3" "1-3"' "$REPO_ROOT/src/core/interactive.sh"
}

@test "[v5.4.2] cask classify: 'conflicts with cask X' → conflict reason + fix hint" {
    run _run_cask_install_with_brew_stderr "github" \
        "Error: Cask github conflicts with cask github@beta. Remove the conflicting cask first."
    assert_failure
    assert_output --partial "conflicts with another cask (github@beta)"
    assert_output --partial "Fix: brew uninstall --cask github@beta && brew install --cask github"
}

@test "[v5.4.2] cask classify: 'app exists' includes --force hint" {
    run _run_cask_install_with_brew_stderr "claude" \
        "Error: It seems there is already an App at '/Applications/Claude.app'."
    assert_failure
    assert_output --partial "Fix: brew install --cask --force claude"
}

@test "[v5.4.3] select_preset falls back to project config when preset missing" {
    # Reported by Deney: a missing preset file silently skipped the whole
    # starship install ("pasta nao existente skippa o install"). Now we
    # warn + fall back to project_config instead of return 1.
    local tmp; tmp=$(mktemp -d)
    local fake_repo="$tmp/repo"
    mkdir -p "$fake_repo/terminal/presets" "$fake_repo/data/dotfiles/starship"
    # project_config exists; minimal.toml does NOT (the preset user picks)
    echo "format = '[project]'" > "$fake_repo/data/dotfiles/starship/starship.toml"

    run bash -c '
        SCRIPT_DIR="'"$fake_repo/terminal"'"
        HOME="'"$tmp"'"
        DRY_RUN=true
        INTERACTIVE=true
        log_info()  { echo "[INFO] $*"; }
        log_warn()  { echo "[WARN] $*"; }
        log_ok()    { echo "[OK] $*"; }
        log_error() { echo "[ERROR] $*"; }
        log_dry()   { echo "[DRY] $*"; }
        eval "$(awk "/^select_preset\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/terminal/setup.sh")"
        # User picks preset 2 (minimal) — file does not exist in fake_repo
        echo "2" | select_preset
    '

    assert_success
    assert_output --partial "Preset file not found"
    assert_output --partial "Falling back to project starship config"
    rm -rf "$tmp"
}

@test "[v5.4.1] terminal-setup diverts to .zshrc.local when target is symlink" {
    # Reported by Deney's M5: dotfiles-install.sh symlinks ~/.zshrc to
    # <repo>/data/dotfiles/zsh/zshrc. terminal-setup then `cat >> ~/.zshrc`
    # was writing INTO the repo file, polluting `git status`.
    # Fix: detect symlink, divert to ~/.zshrc.local (already sourced by repo rc).
    local tmp; tmp=$(mktemp -d)
    ln -s "/fake/repo/zshrc" "$tmp/.zshrc"

    run bash -c '
        SHELL_RC="'"$tmp/.zshrc"'"
        SHELL_NAME=zsh
        HOME="'"$tmp"'"
        DRY_RUN=true
        log_info() { :; }; log_warn() { :; }; log_ok() { :; }; run() { :; }
        update_shell_files() { :; }
        eval "$(awk "/^setup_shell\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/terminal/setup.sh")"
        setup_shell >/dev/null 2>&1
        echo "$SHELL_RC"
    '
    [[ "$output" == "$tmp/.zshrc.local" ]]
    rm -rf "$tmp"
}

@test "[v5.4.0] ask_tool default 'y' matches [Y/n] prompt convention" {
    # Previously prompt said [Y/n] (capital Y = default) but the actual
    # timeout default was "n". UX bug — Enter or timeout now installs.
    # v5.6.0: call migrated to prompt_default "Install ${tool}?" <default> "Y/n" 30 —
    # the default is now the 2nd positional arg (rendered into the hint).
    grep -qE 'prompt_default "Install \$\{tool\}\?" "y" "Y/n"' "$REPO_ROOT/src/core/interactive.sh"
    ! grep -qE 'prompt_default "Install \$\{tool\}\?" "n" "Y/n"' "$REPO_ROOT/src/core/interactive.sh"
}

@test "[8466ff3] cask install writes header + stderr to BREW_LOG" {
    # Validates the diagnostic path E2E: BREW_LOG must be appended with a
    # "=== brew install --cask <name> (rc=N) ===" header followed by the
    # actual brew stderr. Without this, observability silently does nothing.
    local brew_log
    brew_log="$(mktemp)"
    bash -c '
        unset _LOGGING_SOURCED _ERRORS_SOURCED _IDEMPOTENT_SOURCED
        source "'"$REPO_ROOT"'/src/core/logging.sh"
        source "'"$REPO_ROOT"'/src/core/errors.sh"
        source "'"$REPO_ROOT"'/src/core/idempotent.sh" 2>/dev/null
        save_package_state() { :; }
        load_packages() { PACKAGES=(); }
        export -f save_package_state load_packages

        brew() {
            if [[ "$1" == "list" ]]; then return 1; fi
            echo "Error: It seems there is already an App at /Applications/X.app." >&2
            return 1
        }
        export -f brew

        eval "$(awk "/^_is_cask_installed\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/macos/install/brew-cask.sh")"
        eval "$(awk "/^_brew_cask_install\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/macos/install/brew-cask.sh")"

        unset DRY_RUN
        # _brew_cask_install returns 1 by design (install failed). Swallow
        # the exit so bash -c does not fail the bats test — we only care
        # whether the diagnostic write happened.
        BREW_LOG="'"$brew_log"'" _brew_cask_install rectangle >/dev/null 2>&1 || true
        exit 0
    '

    # Header line with command + return code
    grep -qE "^=== brew install --cask rectangle \(rc=1\) ===$" "$brew_log"
    # Original stderr captured verbatim
    grep -q "It seems there is already an App at /Applications/X.app" "$brew_log"

    rm -f "$brew_log"
}

# ── snap classifier (v5.4.5) ─────────────────────────────────────────
#
# Mirrors v5.4.2 cask classifier pattern. snap_install() now does single
# attempt + classifier instead of retry_with_backoff. Helper stubs `sudo`
# (which is what snap_install invokes) to emit a fixture stderr.

_run_snap_install_with_stderr() {
    local pkg="$1" stderr_fixture="$2" rc="${3:-1}"
    bash -c '
        unset _LOGGING_SOURCED _ERRORS_SOURCED _IDEMPOTENT_SOURCED _STATE_SOURCED _PACKAGES_SOURCED
        source "'"$REPO_ROOT"'/src/core/logging.sh"
        source "'"$REPO_ROOT"'/src/core/errors.sh"
        source "'"$REPO_ROOT"'/src/core/idempotent.sh" 2>/dev/null
        save_package_state() { :; }
        load_packages() { PACKAGES=(); }
        export -f save_package_state load_packages

        STDERR_FIXTURE="$2"
        SNAP_RC="$3"
        snap() { return 1; }
        sudo() {
            >&2 echo "$STDERR_FIXTURE"
            return "$SNAP_RC"
        }
        export -f snap sudo

        eval "$(awk "/^is_snap_installed\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/linux/install/snap.sh")"
        eval "$(awk "/^snap_install\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/linux/install/snap.sh")"

        unset DRY_RUN
        snap_install "$1"
    ' _ "$pkg" "$stderr_fixture" "$rc"
}

@test "[v5.4.5] snap classify: 'no snap found' → not-found reason + hint" {
    run _run_snap_install_with_stderr "missing-pkg" \
        'error: no snap found for "missing-pkg"'
    assert_failure
    assert_output --partial "snap not found in store"
    assert_output --partial "Fix: snap find missing-pkg"
}

@test "[v5.4.5] snap classify: 'requires --classic' → classic flag hint" {
    run _run_snap_install_with_stderr "code" \
        'error: This revision of snap "code" was published using classic confinement and thus requires --classic'
    assert_failure
    assert_output --partial "package requires --classic confinement"
    assert_output --partial "prefix entry with 'classic:'"
}

# ── flatpak classifier (v5.4.5) ──────────────────────────────────────

_run_flatpak_install_with_stderr() {
    local app_id="$1" stderr_fixture="$2" rc="${3:-1}"
    bash -c '
        unset _LOGGING_SOURCED _ERRORS_SOURCED _IDEMPOTENT_SOURCED _STATE_SOURCED _PACKAGES_SOURCED
        source "'"$REPO_ROOT"'/src/core/logging.sh"
        source "'"$REPO_ROOT"'/src/core/errors.sh"
        source "'"$REPO_ROOT"'/src/core/idempotent.sh" 2>/dev/null
        save_package_state() { :; }
        load_packages() { PACKAGES=(); }
        export -f save_package_state load_packages

        STDERR_FIXTURE="$2"
        FLATPAK_RC="$3"
        flatpak() {
            if [[ "$1" == "list" ]]; then return 1; fi
            >&2 echo "$STDERR_FIXTURE"
            return "$FLATPAK_RC"
        }
        export -f flatpak

        eval "$(awk "/^is_flatpak_installed\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/linux/install/flatpak.sh")"
        eval "$(awk "/^flatpak_install\\(\\) \\{/,/^\\}\$/" "'"$REPO_ROOT"'/src/platforms/linux/install/flatpak.sh")"

        unset DRY_RUN
        flatpak_install "$1"
    ' _ "$app_id" "$stderr_fixture" "$rc"
}

@test "[v5.4.5] flatpak classify: 'Nothing matches' → not-found reason + hint" {
    run _run_flatpak_install_with_stderr "org.fake.app" \
        'error: Nothing matches org.fake.app in remote flathub'
    assert_failure
    assert_output --partial "app_id not found in flathub"
    assert_output --partial "Fix: flatpak search org.fake.app"
}

# ── linux main.sh: snap/flatpak waves no longer wrapped (v5.4.5) ─────

@test "[v5.4.5] linux main.sh: snap/flatpak dispatchers are not wrapped in retry_with_backoff" {
    # Mirror of macos/main.sh:215 NOTE — snap and flatpak dispatchers must
    # not be wrapped in retry_with_backoff. Wrapping deterministic errors
    # (package missing, classic flag missing) in retry wasted ~50s per
    # failure before per-package classifier was added in v5.4.5.
    run grep -nE 'retry_with_backoff bash .*(snap|flatpak)\.sh' \
        "$REPO_ROOT/src/platforms/linux/main.sh"
    assert_failure
}

# ── default surfacing convention (v5.4.6) ────────────────────────────
#
# v5.4.0 fixed show_category_menu, v5.4.4 fixed detect_previous_install.
# Same class: prompt offered numeric choices but did not surface the
# default, so Enter = surprise side effect. v5.4.6 closes the remaining
# two prompts that had the same shape (ai-tools ollama, group-selector
# bash fallback). Tests are grep-based — fingerprint that the convention
# is in the source. Behavior tests would require interactive stdin
# replay, which is overkill for a one-line prompt change.
# (the ai-tools ollama prompt was removed in v5.7.0 and its two tests with it)

@test "[v5.4.6] group-selector: bash-fallback prompt surfaces default=none" {
    grep -qE "default=none" \
        "$REPO_ROOT/src/core/group-selector.sh"
}

# ── linux main.sh: last orchestrator without wave-level retry (v5.4.7) ──

@test "[v5.4.7] linux main.sh: ai-tools dispatcher is not wrapped in retry_with_backoff" {
    # ai-tools.sh is an orchestrator (multiple sub-installers); wave-level
    # retry multiplied failures (each retry re-recorded the same failed
    # sub-installer). Same rationale as dev-env.sh:138 which never had
    # retry, and v5.4.5 dropped it for snap/flatpak. v5.4.7 closes the
    # last orchestrator still under wave-level retry.
    run grep -nE 'retry_with_backoff bash .*ai-tools\.sh' \
        "$REPO_ROOT/src/platforms/linux/main.sh"
    assert_failure
}

# ── macos dispatcher: winget-*.txt symmetry (v5.4.8) ─────────────────

@test "[v5.4.8] macos main.sh: all winget-*.txt files silenced as Windows-only" {
    # Discovered by v5.4.7 dry-run audit on full profile: macos/main.sh
    # only listed winget.txt as Windows-only; winget-developer.txt and
    # winget-full.txt fell through to the *) catch-all and printed
    # "WARN Unknown package file". Asymmetric with Linux which handles
    # all brew-cask-* variants. Now all three winget files are matched.
    grep -qE 'winget\.txt\|winget-developer\.txt\|winget-full\.txt' \
        "$REPO_ROOT/src/platforms/macos/main.sh"
}

# ── skip granular: section state helpers (v5.5.0) ────────────────────
#
# Deney's wishlist: "se ja fez partes anteriores tem que ter algo para
# pular mais facil." Section state lets dotfiles + terminal-blueprint
# get marked done after success, then skipped on subsequent runs.

_run_section_helpers_in_tmp_home() {
    local cmd="$1"
    local tmp; tmp=$(mktemp -d)
    bash -c '
        unset _LOGGING_SOURCED _PROGRESS_SOURCED
        export HOME="'"$tmp"'"
        export DRY_RUN=""
        source "'"$REPO_ROOT"'/src/core/logging.sh"
        source "'"$REPO_ROOT"'/src/core/progress.sh"
        '"$cmd"'
    '
    rm -rf "$tmp"
}

@test "[v5.5.0] mark_section_done writes section to state file" {
    run _run_section_helpers_in_tmp_home '
        mark_section_done "dotfiles"
        cat "$HOME/.config/os-postinstall/state"
    '
    assert_success
    assert_output --partial 'sections_done="dotfiles"'
}

@test "[v5.5.0] mark_section_done is idempotent (no duplicate entries)" {
    run _run_section_helpers_in_tmp_home '
        mark_section_done "dotfiles"
        mark_section_done "dotfiles"
        mark_section_done "dotfiles"
        grep "^sections_done=" "$HOME/.config/os-postinstall/state"
    '
    assert_success
    [[ "$output" == 'sections_done="dotfiles"' ]]
}

@test "[v5.5.0] mark_section_done appends multiple distinct sections" {
    run _run_section_helpers_in_tmp_home '
        mark_section_done "dotfiles"
        mark_section_done "terminal_blueprint"
        grep "^sections_done=" "$HOME/.config/os-postinstall/state"
    '
    assert_success
    assert_output --partial "dotfiles"
    assert_output --partial "terminal_blueprint"
}

@test "[v5.5.0] is_section_done returns 0 for marked, 1 for unmarked" {
    run _run_section_helpers_in_tmp_home '
        mark_section_done "dotfiles"
        if is_section_done "dotfiles"; then echo "DOTFILES_DONE"; fi
        if is_section_done "missing_section"; then echo "WRONG"; else echo "MISSING_NOT_DONE"; fi
    '
    assert_success
    assert_output --partial "DOTFILES_DONE"
    assert_output --partial "MISSING_NOT_DONE"
    refute_output --partial "WRONG"
}

@test "[v5.5.0] clear_sections_done removes line but preserves metadata" {
    run _run_section_helpers_in_tmp_home '
        DETECTED_OS=macos save_install_state "developer"
        mark_section_done "dotfiles"
        clear_sections_done
        cat "$HOME/.config/os-postinstall/state"
    '
    assert_success
    assert_output --partial "profile=developer"
    assert_output --partial "platform=macos"
    refute_output --partial "sections_done="
}

@test "[v5.5.0] save_install_state preserves existing sections_done" {
    # Regression: original save_install_state clobbered the whole file,
    # so a second save (e.g., final state save at end of setup.sh) would
    # nuke any sections_done lines mark_section_done had written.
    run _run_section_helpers_in_tmp_home '
        DETECTED_OS=macos save_install_state "developer"
        mark_section_done "dotfiles"
        DETECTED_OS=macos save_install_state "developer"
        cat "$HOME/.config/os-postinstall/state"
    '
    assert_success
    assert_output --partial 'sections_done="dotfiles"'
}

@test "[v5.5.0] detect_previous_install offers 4 options (Continue is new)" {
    grep -qE '1\) Continue \(skip sections marked done' \
        "$REPO_ROOT/src/core/progress.sh"
    grep -qE '2\) Reinstall everything' \
        "$REPO_ROOT/src/core/progress.sh"
    # v5.6.0: migrated to prompt_default "Select" "1" "1-4" — the surfaced
    # default is now the 2nd positional arg (rendered into the hint).
    grep -qE 'prompt_default "Select" "1" "1-4"' \
        "$REPO_ROOT/src/core/progress.sh"
}

@test "[v5.5.0] setup.sh gates dotfiles + terminal_blueprint on is_section_done" {
    grep -qE 'is_section_done "dotfiles"' "$REPO_ROOT/setup.sh"
    grep -qE 'is_section_done "terminal_blueprint"' "$REPO_ROOT/setup.sh"
    grep -qE 'mark_section_done "dotfiles"' "$REPO_ROOT/setup.sh"
    grep -qE 'mark_section_done "terminal_blueprint"' "$REPO_ROOT/setup.sh"
}

# ── v5.6.1: silent-layer regressions (M5 cutover findings, 2026-07-13) ──

@test "[v5.6.1] dispatch loops feed the profile on FD3 (stdin-drain guard)" {
    # Children (brew/apt/installers) inherit stdin; feeding the profile on
    # stdin let a real `brew install` drain it — the M5 full install silently
    # stopped after brew-developer.txt (casks/npm/ai-tools/csv never ran).
    grep -qE 'read -r pkg_file <&3' "$REPO_ROOT/src/platforms/macos/main.sh"
    grep -qE 'done 3< "\$profile_file"' "$REPO_ROOT/src/platforms/macos/main.sh"
    grep -qE 'read -r pkg_file <&3' "$REPO_ROOT/src/platforms/linux/main.sh"
    grep -qE 'done 3< "\$profile_file"' "$REPO_ROOT/src/platforms/linux/main.sh"
}

@test "[v5.6.1] install_csv_category fails loudly on 0 entries" {
    run bash -c '
        source "$1/src/core/logging.sh"
        FAILED_ITEMS=()
        source "$1/src/core/errors.sh"
        DATA_DIR="$1/data"
        source "$1/src/core/csv.sh"
        install_csv_category "no-such-category"
    ' _ "$REPO_ROOT"
    assert_failure
    assert_output --partial "0 entries"
}

@test "[v5.6.1] install_csv_category still succeeds on a real category (dry-run)" {
    run bash -c '
        source "$1/src/core/logging.sh"
        FAILED_ITEMS=()
        source "$1/src/core/errors.sh"
        DATA_DIR="$1/data"
        DRY_RUN=true
        source "$1/src/core/csv.sh"
        install_csv_category "rust-cli"
    ' _ "$REPO_ROOT"
    assert_success
    assert_output --partial "Summary (csv:rust-cli)"
    assert_output --partial "(total 19)"
}

@test "[v5.6.1] dry-run summary declares NOTHING was installed and hides post-install tips" {
    run bash -c '
        source "$1/src/core/logging.sh"
        FAILED_ITEMS=()
        source "$1/src/core/errors.sh"
        source "$1/src/core/progress.sh"
        DRY_RUN=true show_completion_summary "full" "macos"
    ' _ "$REPO_ROOT"
    assert_success
    assert_output --partial "DRY-RUN complete — NOTHING was installed."
    assert_output --partial "To install for real"
    refute_output --partial "What's next"
}

@test "[v5.6.1] real-run summary keeps the post-install tips" {
    run bash -c '
        source "$1/src/core/logging.sh"
        FAILED_ITEMS=()
        source "$1/src/core/errors.sh"
        source "$1/src/core/progress.sh"
        show_completion_summary "full" "macos"
    ' _ "$REPO_ROOT"
    assert_success
    assert_output --partial "What's next"
    refute_output --partial "NOTHING was installed"
}

@test "[v5.6.1] setup.sh optional layers are gated off in dry-run" {
    grep -qE '\[\[ "\$\{DRY_RUN:-\}" != "true" && "\$\{UNATTENDED:-\}" != "true" \]\]' \
        "$REPO_ROOT/setup.sh"
    grep -qE 'DRY_RUN.*Skipping optional config layers' "$REPO_ROOT/setup.sh"
}

@test "[v5.6.1] dev-env runs non-interactive for the full profile (no mid-install prompts)" {
    grep -qE 'NONINTERACTIVE=true bash "\$\{INSTALL_DIR\}/dev-env.sh"' \
        "$REPO_ROOT/src/platforms/macos/main.sh"
    grep -qE 'NONINTERACTIVE=true bash "\$\{INSTALL_DIR\}/dev-env.sh"' \
        "$REPO_ROOT/src/platforms/linux/main.sh"
}

@test "[v5.6.1] SCRIPT_VERSION, README badge and CHANGELOG head agree" {
    script_v=$(grep -Eo 'SCRIPT_VERSION="[0-9]+\.[0-9]+\.[0-9]+"' "$REPO_ROOT/setup.sh" \
        | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')
    badge_v=$(grep -Eo 'Version-[0-9]+\.[0-9]+\.[0-9]+-' "$REPO_ROOT/README.md" \
        | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')
    changelog_v=$(grep -Eom1 '^## \[[0-9]+\.[0-9]+\.[0-9]+\]' "$REPO_ROOT/CHANGELOG.md" \
        | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+')
    [ -n "$script_v" ]
    assert_equal "$script_v" "$badge_v"
    assert_equal "$script_v" "$changelog_v"
}

@test "[v5.7.0] sections_done with several sections survives being sourced" {
    # M5 fresh install 2026-09-14: the state file stored `sections_done=a b c`
    # unquoted; show_previous_install sources it, so the shell ran the 2nd
    # section name as a command ("terminal_blueprint: command not found") and
    # the wizard believed only one section was done.
    HOME="$BATS_TEST_TMPDIR" run bash -c '
        source "$1/src/core/logging.sh"
        source "$1/src/core/progress.sh"
        mark_section_done packages
        mark_section_done dotfiles
        mark_section_done terminal_blueprint
        sections_done=""
        source "$HOME/.config/os-postinstall/state"
        [[ "$sections_done" == "packages dotfiles terminal_blueprint" ]] || exit 1
        is_section_done terminal_blueprint || exit 2
        [[ "$(list_sections_done)" == *terminal_blueprint* ]] || exit 3
    ' _ "$REPO_ROOT"
    assert_success
}

# ── tap trust and retired install paths (v5.7.0) ─────────────────────

@test "[v5.7.0] brew_taps_in_packages lists each user/repo tap once" {
    run bash -c '
        source "$1/src/core/logging.sh"
        source "$1/src/platforms/macos/install/brew-taps.sh"
        PACKAGES=(git anomalyco/tap/opencode dmno-dev/tap/varlock anomalyco/tap/other bat)
        brew_taps_in_packages
    ' _ "$REPO_ROOT"
    assert_success
    assert_output $'anomalyco/tap\ndmno-dev/tap'
}

@test "[v5.7.0] brew installers ensure taps before installing (Homebrew 7 tap trust)" {
    # Fresh M5 2026-09-14: Homebrew 7 skipped packages from untrusted taps
    # with a warning while the run still summarised success.
    grep -qE '^ensure_brew_taps$' "$REPO_ROOT/src/platforms/macos/install/brew.sh"
    grep -qE '^ensure_brew_taps$' "$REPO_ROOT/src/platforms/macos/install/brew-cask.sh"
    grep -qE 'brew trust --tap' "$REPO_ROOT/src/platforms/macos/install/brew-taps.sh"
}

@test "[v5.7.0] ollama is no longer an install option (curl: retired)" {
    grep -c 'ollama.com/install.sh' "$REPO_ROOT/src/install/ai-tools.sh" | grep -qx 0
    grep -c '^curl:' "$REPO_ROOT/data/packages/ai-tools-full.txt" | grep -qx 0
    grep -c 'Ollama\.Ollama' "$REPO_ROOT/src/platforms/windows/install/ai-tools.ps1" | grep -qx 0
}

# ── bum runs unattended (Homebrew 7 ask mode) ────────────────────────

@test "bum upgrades brew without the Homebrew 7 confirmation prompt" {
    # Real run on macOS 2026-10-09 (Homebrew 7.0.9): `brew upgrade` stopped at
    # "Do you want to proceed with the upgrade? [y/n]". Every tool bum could
    # reach is stubbed, so nothing real is updated by this test.
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs"
    printf '#!/bin/sh\necho "NO_ASK=${HOMEBREW_NO_ASK:-unset} $*" >> "%s/brew.log"\n' \
        "$BATS_TEST_TMPDIR" > "$stubs/brew"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in bun npm uv; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    chmod +x "$stubs"/*

    PATH="$stubs:/usr/bin:/bin" run bash -c '
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        bum
    ' _ "$REPO_ROOT"
    assert_success
    assert_output --partial "bum: everything updated"

    run grep -x "NO_ASK=1 upgrade" "$BATS_TEST_TMPDIR/brew.log"
    assert_success
    run grep -x "NO_ASK=1 upgrade claude-code@latest" "$BATS_TEST_TMPDIR/brew.log"
    assert_success
    # The variable must not leak into the other brew calls.
    run grep -x "NO_ASK=unset update" "$BATS_TEST_TMPDIR/brew.log"
    assert_success
}

# ── bum keeps Python on the newest stable release ────────────────────

# Helper: stubs every tool bum could reach. brew and uv log their arguments
# and answer the queries of the Python steps from files in $BUM_FIXTURES, so
# nothing real is installed.
_bum_python_stubs() {
    export BUM_FIXTURES="$BATS_TEST_TMPDIR"
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs" "$BUM_FIXTURES/prefix/bin"
    printf '%s\n' '#!/bin/sh' \
        'echo "NO_ASK=${HOMEBREW_NO_ASK:-unset} $*" >> "$BUM_FIXTURES/brew.log"' \
        'case "$*" in' \
        '    --prefix) echo "$BUM_FIXTURES/prefix" ;;' \
        '    "list --installed-on-request") cat "$BUM_FIXTURES/brew-requested" 2>/dev/null ;;' \
        'esac' \
        'exit 0' > "$stubs/brew"
    printf '%s\n' '#!/bin/sh' \
        'echo "$*" >> "$BUM_FIXTURES/uv.log"' \
        'case "$*" in' \
        '    "python list --only-downloads cpython") cat "$BUM_FIXTURES/uv-downloads" 2>/dev/null ;;' \
        '    "python list --only-downloads 3.16") cat "$BUM_FIXTURES/uv-next" 2>/dev/null ;;' \
        'esac' \
        'exit 0' > "$stubs/uv"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in bun npm; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    chmod +x "$stubs"/*
}

# Helper: runs bum against the stubs. Arguments are VAR=value pairs.
_run_bum() {
    PATH="$BATS_TEST_TMPDIR/bin:/usr/bin:/bin" run env "$@" bash -c '
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        bum
    ' _ "$REPO_ROOT"
}

@test "bum installs the brew python alias again when python3 is gone" {
    # Real case on macOS 2026-10-10 (Homebrew 7.0.9): the `python` alias had
    # moved from python@3.14 to python@3.15. `brew upgrade` kept python@3.14,
    # which no longer provides python3, and python3 fell back to the system 3.9.
    _bum_python_stubs
    echo "python@3.14" > "$BUM_FIXTURES/brew-requested"

    _run_bum
    assert_success
    assert_output --partial "bum: everything updated"
    run grep -x "NO_ASK=1 install python" "$BUM_FIXTURES/brew.log"
    assert_success
}

@test "bum leaves brew python alone while it provides python3" {
    _bum_python_stubs
    echo "python@3.15" > "$BUM_FIXTURES/brew-requested"
    touch "$BUM_FIXTURES/prefix/bin/python3"

    _run_bum
    assert_success
    run grep "install python" "$BUM_FIXTURES/brew.log"
    assert_failure
}

@test "bum installs no brew python when none was asked for" {
    _bum_python_stubs
    printf 'git\nuv\n' > "$BUM_FIXTURES/brew-requested"

    _run_bum
    assert_success
    run grep "install python" "$BUM_FIXTURES/brew.log"
    assert_failure
}

@test "BUM_PYTHON=latest installs the newest Python pre-release with uv" {
    # Stubbed: uv 0.13.0 lists no pre-release (2026-10-13), so this branch has
    # not run against a real one. The lines follow the format of
    # `uv python list --only-downloads`.
    _bum_python_stubs
    printf '%s\n' \
        'cpython-3.16.0a2-macos-aarch64-none                 <download available>' \
        'cpython-3.16.0a2+freethreaded-macos-aarch64-none    <download available>' \
        > "$BUM_FIXTURES/uv-next"
    {
        cat "$BUM_FIXTURES/uv-next"
        printf '%s\n' \
            'cpython-3.15.0-macos-aarch64-none                   <download available>' \
            'cpython-3.15.0+freethreaded-macos-aarch64-none      <download available>' \
            'cpython-3.14.8-macos-aarch64-none                   <download available>' \
            'cpython-3.9.25-macos-aarch64-none                   <download available>'
    } > "$BUM_FIXTURES/uv-downloads"

    _run_bum BUM_PYTHON=latest
    assert_success
    assert_output --partial "bum: everything updated"
    run grep -x "python install cpython-3.16.0a2-macos-aarch64-none" "$BUM_FIXTURES/uv.log"
    assert_success
}

@test "BUM_PYTHON=latest says so when there is no pre-release" {
    _bum_python_stubs
    printf '%s\n' \
        'cpython-3.15.0-macos-aarch64-none                   <download available>' \
        'cpython-3.14.8-macos-aarch64-none                   <download available>' \
        > "$BUM_FIXTURES/uv-downloads"

    _run_bum BUM_PYTHON=latest
    assert_success
    assert_output --partial "python pre-release: none available"
    assert_output --partial "bum: everything updated"
    run grep "python install" "$BUM_FIXTURES/uv.log"
    assert_failure
}

@test "bum installs no Python pre-release unless BUM_PYTHON=latest" {
    _bum_python_stubs
    printf '%s\n' \
        'cpython-3.16.0a2-macos-aarch64-none                 <download available>' \
        > "$BUM_FIXTURES/uv-next"
    printf '%s\n' \
        'cpython-3.15.0-macos-aarch64-none                   <download available>' \
        > "$BUM_FIXTURES/uv-downloads"

    _run_bum
    assert_success
    run grep "python" "$BUM_FIXTURES/uv.log"
    assert_failure
}

# ── bum runs from $HOME ──────────────────────────────────────────────

@test "bum runs from HOME when the current directory is gone" {
    # Real run on macOS 2026-10-15: in a terminal without access to
    # ~/Documents, brew stopped at "getcwd: Operation not permitted"; a
    # deleted directory fails the same way. The brew stub logs where it ran.
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs" "$BATS_TEST_TMPDIR/home" "$BATS_TEST_TMPDIR/gone" "$BATS_TEST_TMPDIR/work"
    printf '#!/bin/sh\necho "$(pwd -P 2>/dev/null || echo gone)" >> "%s/brew.log"\n' \
        "$BATS_TEST_TMPDIR" > "$stubs/brew"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in bun npm uv; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    chmod +x "$stubs"/*

    HOME="$BATS_TEST_TMPDIR/home" PATH="$stubs:/usr/bin:/bin" run bash -c '
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        cd "$2" && rmdir "$2"
        bum
    ' _ "$REPO_ROOT" "$BATS_TEST_TMPDIR/gone"
    assert_success
    assert_output --partial "bum: everything updated"
    run sort -u "$BATS_TEST_TMPDIR/brew.log"
    assert_output "$(cd "$BATS_TEST_TMPDIR/home" && pwd -P)"

    # The caller stays in its own directory.
    HOME="$BATS_TEST_TMPDIR/home" PATH="$stubs:/usr/bin:/bin" run bash -c '
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        cd "$2" && bum >/dev/null 2>&1
        pwd -P
    ' _ "$REPO_ROOT" "$BATS_TEST_TMPDIR/work"
    assert_output "$(cd "$BATS_TEST_TMPDIR/work" && pwd -P)"
}

@test "bum keeps the exit status of a failed step when it runs from HOME" {
    # The subshell must not swallow a failure: the step is listed and bum
    # exits 1.
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs" "$BATS_TEST_TMPDIR/home"
    printf '#!/bin/sh\ncase "$1" in upgrade) exit 1 ;; esac\nexit 0\n' > "$stubs/brew"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in bun npm uv; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    chmod +x "$stubs"/*

    HOME="$BATS_TEST_TMPDIR/home" PATH="$stubs:/usr/bin:/bin" run bash -c '
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        bum
    ' _ "$REPO_ROOT"
    assert_failure
    assert_output --partial "bum: failed: brew upgrade"
}

@test "bum runs from HOME in zsh, called through an alias as in ~/.zshrc" {
    # The user's ~/.zshrc has `alias bum=_bum_then_regen`, a wrapper that
    # calls `\bum`. aliases.sh has to load with that alias defined, and the
    # function has to run from $HOME, keep its exit status and leave the
    # caller where it was. zsh -c parses its whole string first, so the call
    # goes through eval for the alias to expand.
    local zsh_bin
    zsh_bin="$(command -v zsh)" || skip "zsh not installed"
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs" "$BATS_TEST_TMPDIR/home" "$BATS_TEST_TMPDIR/gone" "$BATS_TEST_TMPDIR/work"
    printf '#!/bin/sh\necho "$(pwd -P 2>/dev/null || echo gone)" >> "%s/brew.log"\ncase "$1" in upgrade) exit 1 ;; esac\nexit 0\n' \
        "$BATS_TEST_TMPDIR" > "$stubs/brew"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in bun npm uv; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    chmod +x "$stubs"/*

    HOME="$BATS_TEST_TMPDIR/home" PATH="$stubs:/usr/bin:/bin" run "$zsh_bin" -f -c '
        _bum_then_regen() { \bum "$@"; }
        alias bum=_bum_then_regen
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        cd "$2" && rmdir "$2"
        eval bum
    ' _ "$REPO_ROOT" "$BATS_TEST_TMPDIR/gone"
    assert_failure
    assert_output --partial "bum: failed: brew upgrade"
    run sort -u "$BATS_TEST_TMPDIR/brew.log"
    assert_output "$(cd "$BATS_TEST_TMPDIR/home" && pwd -P)"

    HOME="$BATS_TEST_TMPDIR/home" PATH="$stubs:/usr/bin:/bin" run "$zsh_bin" -f -c '
        _bum_then_regen() { \bum "$@"; }
        alias bum=_bum_then_regen
        source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
        cd "$2" && eval bum >/dev/null 2>&1
        pwd -P
    ' _ "$REPO_ROOT" "$BATS_TEST_TMPDIR/work"
    assert_output "$(cd "$BATS_TEST_TMPDIR/work" && pwd -P)"
}

# ── opencode comes from brew on macOS ────────────────────────────────

# Helper: stubs every tool bum could reach; bun logs its arguments. The
# opencode binary goes in $1, the brew prefix or the bun one. ~/.bun/bin
# comes first in PATH, as on the machine where the bun copy hid brew's v2.
_bum_opencode_stubs() {
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs" "$BATS_TEST_TMPDIR/home/.bun/bin" "$BATS_TEST_TMPDIR/brew/bin"
    printf '#!/bin/sh\necho "$*" >> "%s/bun.log"\nexit 0\n' "$BATS_TEST_TMPDIR" > "$stubs/bun"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in brew npm uv; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    printf '#!/bin/sh\nexit 0\n' > "$1/opencode"
    chmod +x "$stubs"/* "$1/opencode"
}

# Helper: runs bum with HOME in the test dir and BUN_INSTALL unset.
_run_bum_opencode() {
    run env -u BUN_INSTALL HOME="$BATS_TEST_TMPDIR/home" \
        PATH="$BATS_TEST_TMPDIR/bin:$BATS_TEST_TMPDIR/home/.bun/bin:$BATS_TEST_TMPDIR/brew/bin:/usr/bin:/bin" \
        bash -c '
            source "$1/data/dotfiles/shared/aliases.sh" >/dev/null 2>&1
            bum
        ' _ "$REPO_ROOT"
}

@test "bum leaves a brew opencode to brew upgrade" {
    # Real case on macOS 2026-10-17: npm opencode-ai stops at 1.19.3 and v2
    # is on homebrew/core only; bun i -g would put 1.x ahead of brew's 2.0.32.
    _bum_opencode_stubs "$BATS_TEST_TMPDIR/brew/bin"

    _run_bum_opencode
    assert_success
    run grep opencode "$BATS_TEST_TMPDIR/bun.log"
    assert_failure
}

@test "bum updates a bun opencode with bun" {
    _bum_opencode_stubs "$BATS_TEST_TMPDIR/home/.bun/bin"

    _run_bum_opencode
    assert_success
    run grep -x "i -g opencode-ai@latest" "$BATS_TEST_TMPDIR/bun.log"
    assert_success
}

@test "ai-tools.sh skips bun:opencode-ai on macOS and installs it elsewhere" {
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs"
    printf '#!/bin/sh\necho "$*" >> "%s/bun.log"\nexit 0\n' "$BATS_TEST_TMPDIR" > "$stubs/bun"
    printf '#!/bin/sh\necho "${FAKE_UNAME:-Darwin}"\n' > "$stubs/uname"
    chmod +x "$stubs"/*

    for os in Darwin Linux; do
        FAKE_UNAME="$os" PATH="$stubs:/usr/bin:/bin" run bash -c '
            source "$1/src/install/ai-tools.sh"
            install_ai_tool bun:opencode-ai
            install_ai_tool bun:@openai/codex
        ' _ "$REPO_ROOT"
        assert_success
        mv "$BATS_TEST_TMPDIR/bun.log" "$BATS_TEST_TMPDIR/bun-$os.log"
    done

    run grep -x "add -g opencode-ai" "$BATS_TEST_TMPDIR/bun-Darwin.log"
    assert_failure
    run grep -x "add -g @openai/codex" "$BATS_TEST_TMPDIR/bun-Darwin.log"
    assert_success
    run grep -x "add -g opencode-ai" "$BATS_TEST_TMPDIR/bun-Linux.log"
    assert_success
}

# ── bum updates only the outdated npm globals ────────────────────────

# Helper: stubs every tool bum could reach. npm answers `ls` and `outdated`
# from files in $BUM_FIXTURES, in the --parseable format, and logs `update`.
# $1 is the exit status of `npm outdated`: 1 when something is outdated.
_bum_npm_stubs() {
    export BUM_FIXTURES="$BATS_TEST_TMPDIR"
    local stubs="$BATS_TEST_TMPDIR/bin"
    mkdir -p "$stubs"
    printf '%s\n' '#!/bin/sh' \
        'case "$1" in' \
        '    ls) cat "$BUM_FIXTURES/npm-globals" ;;' \
        "    outdated) cat \"\$BUM_FIXTURES/npm-outdated\"; exit $1 ;;" \
        '    update) echo "$*" >> "$BUM_FIXTURES/npm.log" ;;' \
        'esac' \
        'exit 0' > "$stubs/npm"
    printf '#!/bin/sh\necho Darwin\n' > "$stubs/uname"
    for tool in brew bun uv; do
        printf '#!/bin/sh\nexit 0\n' > "$stubs/$tool"
    done
    chmod +x "$stubs"/*
    printf '%s\n' /opt/homebrew/lib \
        /opt/homebrew/lib/node_modules/@bitwarden/cli \
        /opt/homebrew/lib/node_modules/docx \
        /opt/homebrew/lib/node_modules/npm > "$BUM_FIXTURES/npm-globals"
    : > "$BUM_FIXTURES/npm-outdated"
}

@test "bum reinstalls no npm global that is already on the latest release" {
    # Real run on macOS 2026-10-23 (npm 11.20.0): `npm update -g` with the six
    # globals reported "change docx 9.14.0 => 9.14.0" for each one and
    # reinstalled about 380 MB on every bum, while only npm was outdated.
    _bum_npm_stubs 1
    echo "/opt/homebrew/lib/node_modules/npm:npm@12.2.1:npm@11.20.0:npm@12.2.1:global" \
        > "$BUM_FIXTURES/npm-outdated"

    _run_bum
    assert_success
    assert_output --partial "npm globals: nothing outdated"
    run grep update "$BUM_FIXTURES/npm.log"
    assert_failure
}

@test "bum updates only the outdated npm globals" {
    _bum_npm_stubs 1
    printf '%s\n' \
        "/opt/homebrew/lib/node_modules/@bitwarden/cli:@bitwarden/cli@2026.11.0:@bitwarden/cli@2026.10.0:@bitwarden/cli@2026.11.0:global" \
        "/opt/homebrew/lib/node_modules/npm:npm@12.2.1:npm@11.20.0:npm@12.2.1:global" \
        > "$BUM_FIXTURES/npm-outdated"

    _run_bum
    assert_success
    run cat "$BUM_FIXTURES/npm.log"
    assert_output "update -g @bitwarden/cli"
}

@test "bum lists npm globals as failed when npm outdated cannot run" {
    # npm outdated exits 1 both when something is outdated and on errors such
    # as an unreachable registry; status 1 with no answer is the error.
    _bum_npm_stubs 1

    _run_bum
    assert_failure
    assert_output --partial "bum: failed: npm globals"
}
