#!/bin/bash
# Shared benchmark terminal UI helpers.
# Uses charmbracelet gum when available, with ANSI fallback.

if command -v gum >/dev/null 2>&1; then
    GRS_UI_HAS_GUM="true"
else
    GRS_UI_HAS_GUM="false"
fi

_c() { printf '\033[%sm' "$1"; }
UI_BOLD=$(_c "1")
UI_BLUE=$(_c "1;34")
UI_GREEN=$(_c "0;32")
UI_RED=$(_c "0;31")
UI_YELLOW=$(_c "0;33")
UI_DIM=$(_c "2")
UI_RESET=$(_c "0")

ts() { date '+%H:%M:%S'; }

log() {
    local msg="$*"
    if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
        gum style --foreground 39 --bold "[$(ts)] ${msg}"
    else
        echo -e "${UI_BLUE}${UI_BOLD}[$(ts)] ==> ${msg}${UI_RESET}"
    fi
}

ok() {
    local msg="$*"
    if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
        gum style --foreground 42 "[OK] ${msg}"
    else
        echo -e "${UI_GREEN}  [OK] ${msg}${UI_RESET}"
    fi
}

warn() {
    local msg="$*"
    if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
        gum style --foreground 214 "[WARN] ${msg}"
    else
        echo -e "${UI_YELLOW}  [WARN] ${msg}${UI_RESET}"
    fi
}

err() {
    local msg="$*"
    if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
        gum style --foreground 196 --bold "[ERROR] ${msg}" >&2
    else
        echo -e "${UI_RED}  [ERROR] ${msg}${UI_RESET}" >&2
    fi
    exit 1
}

info() {
    local msg="$*"
    if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
        gum style --faint "  ${msg}"
    else
        echo -e "${UI_DIM}    ${msg}${UI_RESET}"
    fi
}

banner() {
    local title="$1"
    if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
        gum style --border rounded --padding "0 1" --margin "1 0" \
            --foreground 39 --border-foreground 39 "${title}"
    else
        echo ""
        echo -e "${UI_BLUE}${UI_BOLD}=== ${title} ===${UI_RESET}"
    fi
}

details() {
    local line
    for line in "$@"; do
        if [[ "$GRS_UI_HAS_GUM" == "true" ]]; then
            gum style --faint "  ${line}"
        else
            echo -e "${UI_DIM}  ${line}${UI_RESET}"
        fi
    done
    echo ""
}
