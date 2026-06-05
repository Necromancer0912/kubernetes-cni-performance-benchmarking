#!/bin/bash
# Shared terminal UI helpers for benchmark scripts.
# Uses Charmbracelet Gum when available, with plain-text fallback.

UI_HAS_GUM=false
if command -v gum >/dev/null 2>&1; then
    UI_HAS_GUM=true
fi

ui_now() {
    date '+%H:%M:%S'
}

ui_blank() {
    echo ""
}

ui_rule() {
    local label="${1:-}"
    if [[ "$UI_HAS_GUM" == true ]]; then
        if [[ -n "$label" ]]; then
            gum style --foreground 99 --bold "== ${label} =="
        else
            gum style --foreground 242 "----------------------------------------"
        fi
    else
        if [[ -n "$label" ]]; then
            printf "== %s ==\n" "$label"
        else
            printf '%s\n' "----------------------------------------"
        fi
    fi
}

ui_header() {
    local title="$1"
    local subtitle="${2:-}"

    if [[ "$UI_HAS_GUM" == true ]]; then
        gum style --border rounded --border-foreground 99 --foreground 255 --bold --padding "0 1" "$title"
        if [[ -n "$subtitle" ]]; then
            gum style --foreground 245 "$subtitle"
        fi
    else
        echo ""
        printf "=== %s ===\n" "$title"
        if [[ -n "$subtitle" ]]; then
            printf "%s\n" "$subtitle"
        fi
    fi
}

ui_kv() {
    local key="$1"
    local value="$2"

    if [[ "$UI_HAS_GUM" == true ]]; then
        gum style --foreground 246 "$(printf '%-14s %s' "${key}:" "$value")"
    else
        printf "  %-14s %s\n" "${key}:" "$value"
    fi
}

ui_info() {
    if [[ "$UI_HAS_GUM" == true ]]; then
        gum log --level info "$*"
    else
        printf "[%s] [INFO] %s\n" "$(ui_now)" "$*"
    fi
}

ui_ok() {
    if [[ "$UI_HAS_GUM" == true ]]; then
        gum log --level info --prefix "OK" "$*"
    else
        printf "[%s] [ OK ] %s\n" "$(ui_now)" "$*"
    fi
}

ui_warn() {
    if [[ "$UI_HAS_GUM" == true ]]; then
        gum log --level warn "$*"
    else
        printf "[%s] [WARN] %s\n" "$(ui_now)" "$*"
    fi
}

ui_error() {
    if [[ "$UI_HAS_GUM" == true ]]; then
        gum log --level error "$*" >&2
    else
        printf "[%s] [ERR ] %s\n" "$(ui_now)" "$*" >&2
    fi
}

ui_die() {
    ui_error "$*"
    exit 1
}
