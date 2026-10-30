# Aliases compatible with both zsh and bash
# Requires bash or zsh — not compatible with sh/dash

# Guard: skip silently if sourced by sh/dash
[ -z "$BASH_VERSION" ] && [ -z "$ZSH_VERSION" ] && { return 0 2>/dev/null || exit 0; }

# -----------------------------------------------------------------------------
# Navigation
# -----------------------------------------------------------------------------
alias ..="cd .."
alias ...="cd ../.."
alias ....="cd ../../.."
alias .....="cd ../../../.."

# -----------------------------------------------------------------------------
# List (use modern tools if available)
# -----------------------------------------------------------------------------
if command -v eza &>/dev/null; then
    alias ls="eza"
    alias ll="eza -la --git --group-directories-first"
    alias la="eza -a"
    alias lt="eza --tree --level=2"
    alias lta="eza --tree --level=2 -a"
else
    # Fallback to ls with color
    if ls --color=auto /dev/null &>/dev/null; then
        alias ls="ls --color=auto"
    fi
    alias ll="ls -lAh"
    alias la="ls -A"
fi

# -----------------------------------------------------------------------------
# Safety nets (interactive only — bypassed in scripts automatically)
# -----------------------------------------------------------------------------
alias rm="rm -i"
alias cp="cp -i"
alias mv="mv -i"
alias mkdir="mkdir -p"

# -----------------------------------------------------------------------------
# Git shortcuts (pattern: g + first letter(s) of subcommand)
# -----------------------------------------------------------------------------
alias g="git"
alias gs="git status"
alias gd="git diff"
alias gds="git diff --staged"
alias ga="git add"
alias gap="git add -p"
alias gc="git commit"
alias gca="git commit --amend"
alias gp="git push"
alias gpl="git pull"
alias gf="git fetch"
alias gl="git log --oneline -20"
alias glo="git log --oneline --graph --all"
alias gb="git branch"
alias gco="git checkout"
alias gcb="git checkout -b"
alias gsw="git switch"
alias gst="git stash"

# -----------------------------------------------------------------------------
# Utilities
# -----------------------------------------------------------------------------
alias c="clear"
alias path='echo "$PATH" | tr ":" "\n"'
alias now="date '+%Y-%m-%d %H:%M:%S'"

# Disk usage
alias df="df -h"
alias du="du -h"
alias duh="du -h -d 1"

# Network (platform-aware)
if command -v ss &>/dev/null; then
    alias ports="ss -tulanp"
else
    alias ports="lsof -iTCP -sTCP:LISTEN -nP"
fi

# -----------------------------------------------------------------------------
# System update — bum
# -----------------------------------------------------------------------------
# Every step runs on its own: one failure does not stop the others, and the
# failed steps are listed at the end (exit status 1). Steps are picked by which
# tools exist, not by machine: brew anywhere, apt/yum/pacman outside macOS,
# then the AI coding CLIs already installed, global npm packages and uv tools.
# Python stays on the newest stable release through the brew `python` alias;
# BUM_PYTHON=latest adds the newest pre-release through uv.
# Windows has the same command in the PowerShell profile (terminal-setup.ps1),
# without the two Python steps.
_bum_step() {  # _bum_step <label> <command...>
    local label="$1"; shift
    printf '==> %s\n' "$label"
    "$@" || _bum_failed="${_bum_failed}${_bum_failed:+, }${label}"
}

# npm and corepack follow the node install, so they are left to the package manager.
_bum_npm_globals() {
    npm ls -g --depth=0 --parseable 2>/dev/null \
        | sed -n 's|.*/node_modules/||p' \
        | grep -v -x -e npm -e corepack
}

# Only the outdated globals are passed: `npm update -g <names>` reinstalls
# every name it gets, even one already on the latest release (npm 11.20,
# 2026-10-23: about 380 MB on each bum with nothing to update).
_bum_npm_update() {
    local outdated rc
    outdated=$(npm outdated -g --parseable 2>/dev/null); rc=$?
    # npm outdated exits 1 both when something is outdated and on errors
    [ "$rc" -eq 0 ] || [ -n "$outdated" ] || return 1
    outdated=$(printf '%s\n' "$outdated" \
        | sed -n 's|^.*/node_modules/\([^:]*\):.*|\1|p' \
        | grep -v -x -e npm -e corepack)
    if [ -z "$outdated" ]; then
        printf '==> %s\n' "npm globals: nothing outdated"
        return 0
    fi
    printf '%s\n' "$outdated" | xargs npm update -g
}

# True when a Python was installed with brew on request and brew no longer
# provides python3. Only the formula behind the `python` alias provides it,
# and `brew upgrade` stays on the installed formula when the alias moves to a
# new release: python3 falls back to the system Python.
_bum_brew_python_stale() {
    brew list --installed-on-request 2>/dev/null | grep -q '^python@' \
        && [ ! -e "$(brew --prefix)/bin/python3" ]
}

# Newest Python pre-release uv can download, as the name uv installs it by
# (cpython-3.16.0a2-macos-aarch64-none): the release after the newest stable
# one. Prints nothing when there is none. uv only knows the versions of its
# own release, so this runs after uv was updated.
_bum_python_prerelease() {
    local stable
    stable=$(uv python list --only-downloads cpython 2>/dev/null \
        | sed -n 's/^cpython-3\.\([0-9][0-9]*\)\.[0-9][0-9]*-.*/\1/p' \
        | sort -n | tail -1)
    [ -n "$stable" ] || return 0
    uv python list --only-downloads "3.$((stable + 1))" 2>/dev/null \
        | sed -n '/+/!s/^\(cpython-[^ ]*\).*/\1/p' | head -1
}

# 2026-10-30: daily provenance report for the agent skills (read-only; the
# update stays manual: local_modified and prompt drift need a human decision).
_bum_skills_check() {
    local dir="$HOME/Documents/GitHub/bragatte_skills"
    [ -d "$dir" ] || { print -u2 "skills-check: $dir ausente"; return 0 }
    ( builtin cd -- "$dir" && command uv run --frozen python3 -B upstream/skills-upstream.py check ) \
        2>/dev/null | awk '{c[$1]++} END {printf "  skills: "; for (k in c) printf "%s=%d ", k, c[k]; print ""}'
    return 0
}

# Keyword form on purpose: `bum() {` fails to parse in zsh when the user
# already has an alias named bum (PITFALLS 12.17).
# Runs from $HOME in a subshell: brew refuses to start in a directory that
# was deleted or that macOS privacy controls block, and the caller stays put.
function bum {
    ( builtin cd -- "$HOME" && _bum_run )
}

_bum_run() {
    local _bum_failed="" _bum_pre=""

    # System packages
    if command -v brew >/dev/null 2>&1; then
        _bum_step "brew update" brew update
        # Homebrew 7 asks for confirmation before upgrading; HOMEBREW_NO_ASK
        # keeps bum unattended (older versions ignore the variable).
        _bum_step "brew upgrade" env HOMEBREW_NO_ASK=1 brew upgrade
        # Python follows the newest stable release: the alias, not a version.
        if _bum_brew_python_stale; then
            _bum_step "brew install python" env HOMEBREW_NO_ASK=1 brew install python
        fi
    fi
    if [ "$(uname -s)" != "Darwin" ]; then
        if command -v apt >/dev/null 2>&1; then
            # Without Error-Mode=any, apt update exits 0 when it cannot
            # reach the repositories and the failure goes unnoticed.
            _bum_step "apt update" sudo apt update -o APT::Update::Error-Mode=any
            _bum_step "apt upgrade" sudo apt upgrade -y
            _bum_step "apt autoremove" sudo apt autoremove -y
        elif command -v yum >/dev/null 2>&1; then
            _bum_step "yum update" sudo yum update -y
        elif command -v pacman >/dev/null 2>&1; then
            _bum_step "pacman -Syu" sudo pacman -Syu
        fi
    fi

    # AI coding CLIs: only the ones already installed are updated
    if command -v brew >/dev/null 2>&1 && brew list --cask claude-code@latest >/dev/null 2>&1; then
        _bum_step "claude-code" env HOMEBREW_NO_ASK=1 brew upgrade claude-code@latest
    fi
    if command -v bun >/dev/null 2>&1; then
        # Only the bun copy of opencode is updated here; the brew one (macOS)
        # goes with brew upgrade. Reinstalling it with bun would put npm's
        # 1.x in ~/.bun/bin, ahead of brew's v2 in PATH.
        if [ "$(command -v opencode 2>/dev/null)" = "${BUN_INSTALL:-$HOME/.bun}/bin/opencode" ]; then
            _bum_step "opencode-ai" bun i -g opencode-ai@latest
        fi
        if command -v codex >/dev/null 2>&1; then
            _bum_step "@openai/codex" bun i -g @openai/codex@latest
        fi
    fi

    # Global npm packages
    if command -v npm >/dev/null 2>&1 && [ -n "$(_bum_npm_globals)" ]; then
        _bum_step "npm globals" _bum_npm_update
    fi

    # Agent skills (bragatte_skills): read-only provenance report.
    _bum_step "skills-check" _bum_skills_check

    # Python CLI tools installed with uv
    if command -v uv >/dev/null 2>&1; then
        _bum_step "uv tools" uv tool upgrade --all
        # Opt-in: BUM_PYTHON=latest also installs the newest Python
        # pre-release, next to the stable one. python3 stays on stable.
        if [ "${BUM_PYTHON:-}" = "latest" ]; then
            _bum_pre="$(_bum_python_prerelease)"
            if [ -n "$_bum_pre" ]; then
                _bum_step "python pre-release" uv python install "$_bum_pre"
            else
                printf '==> %s\n' "python pre-release: none available"
            fi
        fi
    fi

    # Housekeeping (brew doctor is informational, never counted as a failure)
    if command -v brew >/dev/null 2>&1; then
        _bum_step "brew cleanup" brew cleanup
        printf '==> %s\n' "brew doctor"
        brew doctor 2>&1 | grep -v 'Please note' || true
    fi

    if [ -n "$_bum_failed" ]; then
        echo "bum: failed: $_bum_failed" >&2
        return 1
    fi
    echo "bum: everything updated"
}
