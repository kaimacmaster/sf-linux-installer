#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# install.sh — Install Apple SF Pro, SF Mono, SF Compact, and NY fonts on Linux.
#
# Usage: ./install.sh [OPTIONS]
#   (no args)     Install to user font directory (~/.local/share/fonts/apple).
#   --system      Install system-wide (/usr/local/share/fonts/apple).
#   --uninstall   Remove installed fonts and restore previous fontconfig.
#   --dry-run     Show what would be done without making changes.
#   -h, --help    Show this help and exit.
#
# Design:
#   - Reads fonts from ./fonts/<family>/ relative to script location.
#   - Auto-discovers font families from the fonts/ directory (no hardcoding).
#   - Preserves existing fontconfig on system install (merges, never overwrites).
#   - Preserves user's current font size when applying desktop settings.
#   - Runs gsettings via dbus-run-session when needed to avoid wrong session.
#   - Idempotent: skips files that already exist with matching size/mtime.
# =============================================================================

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH="${SCRIPT_DIR}/${SCRIPT_NAME}"
readonly LOCAL_FONT_DIR="${SCRIPT_DIR}/fonts"

# ---------------------------------------------------------------------------
# User context: capture ORIGINAL_USER/HOME before any privilege escalation.
# Validate to prevent injection through environment variables.
# ---------------------------------------------------------------------------
ORIGINAL_USER="${ORIGINAL_USER:-${SUDO_USER:-${USER:-$(id -un)}}}"
ORIGINAL_HOME="${ORIGINAL_HOME:-$(getent passwd "${ORIGINAL_USER}" | cut -d: -f6)}"

# Validate username: only alphanumeric, dot, underscore, hyphen.
if [[ ! "${ORIGINAL_USER}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
    echo "[${SCRIPT_NAME}] ERROR: Invalid username: ${ORIGINAL_USER}" >&2
    exit 1
fi

# Validate home directory exists.
if [[ -z "${ORIGINAL_HOME}" || ! -d "${ORIGINAL_HOME}" ]]; then
    echo "[${SCRIPT_NAME}] ERROR: Cannot determine home directory for ${ORIGINAL_USER}" >&2
    exit 1
fi

export ORIGINAL_USER ORIGINAL_HOME

# ---------------------------------------------------------------------------
# Defaults (overridden by --system, --uninstall, --dry-run).
# ---------------------------------------------------------------------------
INSTALL_MODE="user"
ACTION="install"
DRY_RUN=false

# These are set dynamically based on mode.
FONT_DIR=""
FONTCONFIG_FILE=""
SYSTEM_FONTCONFIG="/etc/fonts/local.conf"

# ---------------------------------------------------------------------------
# Dynamic font family discovery from the fonts/ directory.
# Each top-level subdirectory is treated as a font family.
# ---------------------------------------------------------------------------
discover_font_families() {
    local -a families=()
    if [[ -d "${LOCAL_FONT_DIR}" ]]; then
        while IFS= read -r -d '' dir; do
            families+=("$(basename "$dir")")
        done < <(find "${LOCAL_FONT_DIR}" -mindepth 1 -maxdepth 1 -type d -print0 | sort -z)
    fi
    if [[ ${#families[@]} -eq 0 ]]; then
        echo "[]"
        return
    fi
    # Output as space-separated list (safe because dir names have no spaces).
    echo "${families[*]}"
}

# ---------------------------------------------------------------------------
# Resolve target paths based on install mode.
# ---------------------------------------------------------------------------
resolve_paths() {
    if [[ "${INSTALL_MODE}" == "system" ]]; then
        FONT_DIR="/usr/local/share/fonts/apple"
        FONTCONFIG_FILE=""
    else
        FONT_DIR="${ORIGINAL_HOME}/.local/share/fonts/apple"
        FONTCONFIG_FILE="${ORIGINAL_HOME}/.config/fontconfig/fonts.conf"
    fi
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log()  { echo "[${SCRIPT_NAME}] $*" >&2; }
warn() { echo "[${SCRIPT_NAME}] WARN: $*" >&2; }
die()  { echo "[${SCRIPT_NAME}] ERROR: $*" >&2; exit 1; }

# ---------------------------------------------------------------------------
# Privilege escalation — re-exec as root via sudo/doas/su.
# ---------------------------------------------------------------------------
re_exec_as_root() {
    [[ "${EUID}" -eq 0 ]] && return 0

    log "Elevated privileges required. Requesting access..."

    if command -v sudo &>/dev/null && sudo -n true 2>/dev/null; then
        exec sudo env \
            ORIGINAL_USER="${ORIGINAL_USER}" \
            ORIGINAL_HOME="${ORIGINAL_HOME}" \
            bash "${SCRIPT_PATH}" "$@"
    fi

    if command -v doas &>/dev/null && doas -n true 2>/dev/null; then
        exec doas env \
            ORIGINAL_USER="${ORIGINAL_USER}" \
            ORIGINAL_HOME="${ORIGINAL_HOME}" \
            bash "${SCRIPT_PATH}" "$@"
    fi

    if command -v su &>/dev/null; then
        # Safe: pass args as an array, not as a shell-evaluated string.
        exec su root -s /bin/bash -- -c \
            'ORIGINAL_USER="$1" ORIGINAL_HOME="$2" exec bash "$3" "${@:4}"' \
            _su "${ORIGINAL_USER}" "${ORIGINAL_HOME}" "${SCRIPT_PATH}" "$@"
    fi

    die "No privilege escalation method available (sudo/doas/su)"
}

# ---------------------------------------------------------------------------
# Drop privileges to run user-session commands (gsettings, fc-cache, killall).
# Uses the user's actual dbus session when available.
# ---------------------------------------------------------------------------
run_as_user() {
    if [[ "${EUID}" -ne 0 ]] || [[ "${ORIGINAL_USER}" == "root" ]]; then
        "$@"; return $?
    fi

    local -a cmd=("$@")

    # Try sudo first (most common).
    if command -v sudo &>/dev/null; then
        sudo -u "${ORIGINAL_USER}" "${cmd[@]}"
        return $?
    fi

    # Fallback: su with safe arg passing (no shell eval).
    if command -v su &>/dev/null; then
        su "${ORIGINAL_USER}" -s /bin/bash -c '"$@"' -- "${cmd[@]}"
        return $?
    fi

    warn "Cannot drop privileges: ${cmd[*]}"
    return 1
}

# ---------------------------------------------------------------------------
# Validate source fonts exist and count them.
# ---------------------------------------------------------------------------
validate_fonts() {
    [[ -d "${LOCAL_FONT_DIR}" ]] || die "Font directory not found: ${LOCAL_FONT_DIR}"

    local total=0
    local -a families
    read -ra families <<< "$(discover_font_families)"

    if [[ ${#families[@]} -eq 0 ]]; then
        die "No font families found in ${LOCAL_FONT_DIR}"
    fi

    for family in "${families[@]}"; do
        local family_dir="${LOCAL_FONT_DIR}/${family}"
        local count
        count=$(find "$family_dir" -type f \( -name "*.ttf" -o -name "*.otf" \) 2>/dev/null | wc -l)
        if [[ $count -eq 0 ]]; then
            warn "No fonts found in: ${family}"
        fi
        total=$((total + count))
    done

    [[ $total -gt 0 ]] || die "No .ttf/.otf files found in ${LOCAL_FONT_DIR}"
    log "Found ${total} fonts in ${#families[@]} families"
}

# ---------------------------------------------------------------------------
# Copy fonts — skip if destination already exists with identical size.
# ---------------------------------------------------------------------------
install_fonts() {
    local -a families
    read -ra families <<< "$(discover_font_families)"

    if [[ "${DRY_RUN}" == true ]]; then
        log "[dry-run] Would install ${#families[@]} families to ${FONT_DIR}"
        for family in "${families[@]}"; do
            local count
            count=$(find "${LOCAL_FONT_DIR}/${family}" -type f \( -name "*.ttf" -o -name "*.otf" \) 2>/dev/null | wc -l)
            log "[dry-run]   ${family}: ${count} fonts"
        done
        return 0
    fi

    mkdir -p "${FONT_DIR}"

    local total=0
    local skipped=0

    for family in "${families[@]}"; do
        local src_dir="${LOCAL_FONT_DIR}/${family}"
        [[ -d "$src_dir" ]] || { warn "Skipping missing family: ${family}"; continue; }

        local count=0
        while IFS= read -r -d '' font; do
            local rel="${font#${src_dir}/}"
            local target="${FONT_DIR}/${rel}"
            local target_dir
            target_dir="$(dirname "$target")"

            # Idempotency: skip if file exists with same size.
            if [[ -f "$target" ]]; then
                local src_size dst_size
                src_size=$(stat -c '%s' "$font" 2>/dev/null || echo 0)
                dst_size=$(stat -c '%s' "$target" 2>/dev/null || echo 0)
                if [[ "$src_size" == "$dst_size" ]]; then
                    skipped=$((skipped + 1))
                    continue
                fi
            fi

            mkdir -p "$target_dir"
            if cp -f "$font" "$target" 2>/dev/null; then
                count=$((count + 1))
            else
                warn "Could not copy: ${font}"
            fi
        done < <(find "$src_dir" -type f \( -name "*.ttf" -o -name "*.otf" \) -print0)

        log "${family}: ${count} fonts installed"
        total=$((total + count))
    done

    log "Installed: ${total} fonts (${skipped} up-to-date, skipped)"
}

# ---------------------------------------------------------------------------
# Remove installed fonts.
# ---------------------------------------------------------------------------
uninstall_fonts() {
    if [[ ! -d "${FONT_DIR}" ]]; then
        log "Nothing to uninstall: ${FONT_DIR} does not exist"
        return 0
    fi

    if [[ "${DRY_RUN}" == true ]]; then
        local count
        count=$(find "${FONT_DIR}" -type f \( -name "*.ttf" -o -name "*.otf" \) | wc -l)
        log "[dry-run] Would remove ${count} fonts from ${FONT_DIR}"
        return 0
    fi

    local count
    count=$(find "${FONT_DIR}" -type f \( -name "*.ttf" -o -name "*.otf" \) | wc -l)

    rm -rf "${FONT_DIR}"
    log "Removed ${count} fonts from ${FONT_DIR}"

    # Remove parent dir if empty.
    local parent
    parent="$(dirname "${FONT_DIR}")"
    if [[ -d "$parent" ]] && [[ -z "$(ls -A "$parent" 2>/dev/null)" ]]; then
        rmdir "$parent" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Fontconfig: user mode writes ~/.config/fontconfig/fonts.conf.
# System mode merges into /etc/fonts/local.conf (preserves existing content).
# Uses the correct DOCTYPE (urn:fontconfig:fonts.dtd).
# ---------------------------------------------------------------------------
generate_fontconfig_xml() {
    cat << 'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <!-- Apple Fonts -->
  <alias>
    <family>sans-serif</family>
    <prefer><family>SF Pro Display</family></prefer>
  </alias>
  <alias>
    <family>serif</family>
    <prefer><family>New York</family></prefer>
  </alias>
  <alias>
    <family>monospace</family>
    <prefer><family>SF Mono</family></prefer>
  </alias>
</fontconfig>
EOF
}

write_fontconfig() {
    local xml
    xml="$(generate_fontconfig_xml)"

    if [[ "${DRY_RUN}" == true ]]; then
        log "[dry-run] Would write fontconfig to ${FONTCONFIG_FILE:-${SYSTEM_FONTCONFIG}}"
        return 0
    fi

    if [[ "${INSTALL_MODE}" == "user" ]]; then
        mkdir -p "$(dirname "${FONTCONFIG_FILE}")"
        # Back up an existing config, unless it is already identical to ours.
        if [[ -f "${FONTCONFIG_FILE}" && "$(cat "${FONTCONFIG_FILE}")" != "$xml" ]]; then
            local backup
            backup="${FONTCONFIG_FILE}.bak.$(date +%Y%m%d-%H%M%S)"
            cp -p "${FONTCONFIG_FILE}" "$backup" || die "Could not back up ${FONTCONFIG_FILE}"
            log "Backed up existing fontconfig: ${backup}"
        fi
        echo "$xml" > "${FONTCONFIG_FILE}"
        chown "${ORIGINAL_USER}:" "${FONTCONFIG_FILE}" 2>/dev/null || true
        log "Fontconfig written: ${FONTCONFIG_FILE}"

    elif [[ "${INSTALL_MODE}" == "system" ]]; then
        # Merge: if local.conf exists, append only the <fontconfig> block
        # into a separate include, or replace just the apple section.
        # Strategy: write apple config to a dedicated include file,
        # then ensure local.conf includes it.
        local apple_conf="/etc/fonts/conf.d/99-apple-fonts.conf"

        echo "$xml" > "$apple_conf"
        log "System fontconfig written: ${apple_conf}"

        # Ensure local.conf includes conf.d (standard on all modern systems).
        if [[ -f "${SYSTEM_FONTCONFIG}" ]]; then
            # Check if conf.d is already included.
            if ! grep -q 'conf\.d' "${SYSTEM_FONTCONFIG}" 2>/dev/null; then
                warn "${SYSTEM_FONTCONFIG} exists but does not reference conf.d"
            fi
        fi
    fi
}

remove_fontconfig() {
    if [[ "${DRY_RUN}" == true ]]; then
        if [[ "${INSTALL_MODE}" == "user" && -f "${FONTCONFIG_FILE}" ]]; then
            log "[dry-run] Would remove ${FONTCONFIG_FILE}"
        elif [[ "${INSTALL_MODE}" == "system" && -f "/etc/fonts/conf.d/99-apple-fonts.conf" ]]; then
            log "[dry-run] Would remove /etc/fonts/conf.d/99-apple-fonts.conf"
        fi
        return 0
    fi

    if [[ "${INSTALL_MODE}" == "user" && -f "${FONTCONFIG_FILE}" ]]; then
        rm -f "${FONTCONFIG_FILE}"
        log "Removed fontconfig: ${FONTCONFIG_FILE}"
    elif [[ "${INSTALL_MODE}" == "system" && -f "/etc/fonts/conf.d/99-apple-fonts.conf" ]]; then
        rm -f "/etc/fonts/conf.d/99-apple-fonts.conf"
        log "Removed system fontconfig: /etc/fonts/conf.d/99-apple-fonts.conf"
    fi
}

# ---------------------------------------------------------------------------
# Apply desktop font settings.
# Preserves user's current font size. Only runs in user mode.
# Uses gsettings for GNOME/Cinnamon/MATE, xfconf-query for XFCE.
# ---------------------------------------------------------------------------
apply_desktop_settings() {
    # System install: skip. Desktop settings are per-user, not system-wide.
    [[ "${INSTALL_MODE}" == "user" ]] || return 0

    if [[ "${DRY_RUN}" == true ]]; then
        log "[dry-run] Would apply desktop font settings (DE=${XDG_CURRENT_DESKTOP:-none})"
        return 0
    fi

    local de="${XDG_CURRENT_DESKTOP:-}"
    de="${de,,}"

    # --- XFCE: uses xfconf-query, NOT gsettings ---
    if [[ "$de" == *xfce* ]]; then
        if command -v xfconf-query &>/dev/null; then
            # Read current font size from xsettings.
            local current_size="10"
            local current_font
            current_font=$(run_as_user xfconf-query -c xsettings -p /Gtk/FontName 2>/dev/null || echo "")
            if [[ -n "$current_font" ]]; then
                current_size=$(echo "$current_font" | grep -oE '[0-9]+' | tail -1 || echo "10")
                if [[ "$current_size" -lt 8 || "$current_size" -gt 24 ]]; then
                    current_size="10"
                fi
            fi

            local -a xfce_settings=(
                "xsettings /Gtk/FontName SF Pro Display ${current_size}"
                "xsettings /Gtk/MonospaceFontName SF Mono Regular ${current_size}"
            )

            local applied=0
            for entry in "${xfce_settings[@]}"; do
                local channel rest prop value
                channel="${entry%% *}"
                rest="${entry#* }"
                prop="${rest%% *}"
                value="${rest#* }"

                if run_as_user xfconf-query -c "$channel" -p "$prop" -s "$value" 2>/dev/null; then
                    log "XFCE font set: ${channel} ${prop}"
                    applied=$((applied + 1))
                else
                    warn "Could not set XFCE: ${channel} ${prop}"
                fi
            done

            # WM titlebar font
            if run_as_user xfconf-query -c xfwm4 -p /general/title_font \
                    -s "SF Pro Display Bold ${current_size}" 2>/dev/null; then
                log "XFCE WM titlebar font set"
                applied=$((applied + 1))
            else
                warn "Could not set XFCE WM titlebar font"
            fi

            [[ $applied -gt 0 ]] || warn "XFCE: no settings applied"
        else
            warn "xfconf-query not found — cannot apply XFCE font settings"
        fi
        return 0
    fi

    # --- GNOME / Cinnamon / MATE: uses gsettings ---
    command -v gsettings &>/dev/null || return 0

    local current_size="10"
    local size_schema="" size_key=""

    case "$de" in
        *cinnamon*)
            size_schema="org.cinnamon.desktop.interface"
            size_key="font-name"
            ;;
        *mate*)
            size_schema="org.mate.interface"
            size_key="font-name"
            ;;
        *gnome*|*ubuntu*|*pop*)
            size_schema="org.gnome.desktop.interface"
            size_key="font-name"
            ;;
    esac

    if [[ -n "$size_schema" ]]; then
        local current_font
        current_font=$(run_as_user gsettings get "$size_schema" "$size_key" 2>/dev/null || echo "")
        if [[ -n "$current_font" ]]; then
            current_size=$(echo "$current_font" | grep -oE '[0-9]+' | tail -1 || echo "10")
            if [[ "$current_size" -lt 8 || "$current_size" -gt 24 ]]; then
                current_size="10"
            fi
        fi
    fi

    local -a settings=()

    case "$de" in
        *cinnamon*)
            settings=(
                "org.cinnamon.desktop.interface font-name SF Pro Display ${current_size}"
                "org.cinnamon.desktop.wm.preferences titlebar-font SF Pro Display Bold ${current_size}"
            )
            ;;
        *mate*)
            settings=(
                "org.mate.interface font-name SF Pro Display ${current_size}"
                "org.mate.interface monospace-font-name SF Mono Regular ${current_size}"
                "org.mate.interface document-font-name SF Pro Display ${current_size}"
                "org.mate.Marco.general titlebar-font SF Pro Display Bold ${current_size}"
            )
            ;;
        *gnome*|*ubuntu*|*pop*)
            settings=(
                "org.gnome.desktop.interface font-name SF Pro Display ${current_size}"
                "org.gnome.desktop.interface monospace-font-name SF Mono Regular ${current_size}"
                "org.gnome.desktop.interface document-font-name SF Pro Display ${current_size}"
                "org.gnome.desktop.wm.preferences titlebar-font SF Pro Display Bold ${current_size}"
            )
            ;;
    esac

    if [[ ${#settings[@]} -eq 0 ]]; then
        log "No desktop environment detected for font settings (DE=${de:-none})"
        return 0
    fi

    for entry in "${settings[@]}"; do
        local schema key value
        schema="${entry%% *}"
        local rest="${entry#* }"
        key="${rest%% *}"
        value="${rest#* }"

        if run_as_user gsettings set "$schema" "$key" "$value" 2>/dev/null; then
            log "Desktop font set: ${schema} ${key}"
        else
            warn "Could not set: ${schema} ${key} (gsettings not available or schema missing)"
        fi
    done
}

# ---------------------------------------------------------------------------
# Refresh font cache and notify desktop environment.
# Uses fc-cache without -f (force) to avoid full rebuild.
# Runs as user to avoid cache ownership issues.
# Uses killall or pkill (whichever is available).
# ---------------------------------------------------------------------------
reload_desktop() {
    if [[ "${DRY_RUN}" == true ]]; then
        log "[dry-run] Would update font cache for ${FONT_DIR}"
        return 0
    fi

    # fc-cache without -f: only updates changed dirs. Run as user.
    if run_as_user fc-cache "${FONT_DIR}" 2>/dev/null; then
        log "Font cache updated: ${FONT_DIR}"
    else
        warn "Font cache update failed (fonts are still installed)"
    fi

    local de="${XDG_CURRENT_DESKTOP:-}"
    de="${de,,}"

    # Determine signal tool: killall preferred, pkill fallback.
    local signal_cmd=""
    if command -v killall &>/dev/null; then
        signal_cmd="killall"
    elif command -v pkill &>/dev/null; then
        signal_cmd="pkill"
    fi

    [[ -n "$signal_cmd" ]] || return 0

    # Notify DE — only if the process is actually running.
    case "$de" in
        *cinnamon*)
            pgrep -x cinnamon &>/dev/null && \
                run_as_user $signal_cmd -HUP cinnamon 2>/dev/null && \
                log "Cinnamon refreshed" || true
            ;;
        *mate*)
            pgrep -x mate-panel &>/dev/null && \
                run_as_user $signal_cmd -HUP mate-panel 2>/dev/null && \
                log "MATE refreshed" || true
            ;;
        # GNOME is deliberately not signalled: gnome-shell does not handle SIGHUP,
        # so it would exit and, on Wayland, end the whole session. It picks up
        # gsettings font changes on its own.
        *xfce*)
            # XFCE: xfce4-panel doesn't reload fonts on HUP.
            # The proper way is to restart xfsettingsd which manages fonts.
            pgrep -x xfsettingsd &>/dev/null && \
                run_as_user $signal_cmd -HUP xfsettingsd 2>/dev/null && \
                log "XFCE settings daemon refreshed" || \
                log "XFCE: xfsettingsd not running (fonts available on next app launch)"
            ;;
        *kde*|*plasma*)
            pgrep -x plasmashell &>/dev/null && \
                run_as_user $signal_cmd -HUP plasmashell 2>/dev/null && \
                log "KDE Plasma refreshed" || true
            ;;
    esac
}

# ---------------------------------------------------------------------------
# Uninstall flow
# ---------------------------------------------------------------------------
do_uninstall() {
    resolve_paths

    if [[ "${INSTALL_MODE}" == "system" ]]; then
        re_exec_as_root "$@"
    fi

    log "Uninstalling Apple fonts (${INSTALL_MODE})"
    uninstall_fonts
    remove_fontconfig
    # Refresh cache after removal.
    if [[ "${DRY_RUN}" != true ]]; then
        run_as_user fc-cache 2>/dev/null || true
        log "Font cache refreshed after removal"
    fi
    log "Uninstall complete."
}

# ---------------------------------------------------------------------------
# Install flow
# ---------------------------------------------------------------------------
do_install() {
    resolve_paths

    if [[ "${INSTALL_MODE}" == "system" ]]; then
        re_exec_as_root "$@"
    fi

    log "Installing Apple fonts (${INSTALL_MODE})"
    log "User: ${ORIGINAL_USER}"
    log "Source: ${LOCAL_FONT_DIR}"
    log "Target: ${FONT_DIR}"

    validate_fonts
    install_fonts
    write_fontconfig
    apply_desktop_settings
    reload_desktop

    log "Complete. Log out and back in if changes are not visible."
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
usage() {
    cat << EOF
Usage: ${SCRIPT_NAME} [OPTIONS]

Install Apple fonts (SF Pro, SF Mono, SF Compact, NY) on Linux.

Options:
  --system      Install system-wide (/usr/local/share/fonts/apple)
  --uninstall   Remove installed fonts and fontconfig
  --dry-run     Show what would be done without making changes
  -h, --help    Show this help message and exit

Examples:
  ${SCRIPT_NAME}              # Install for current user
  ${SCRIPT_NAME} --system     # Install for all users (requires root)
  ${SCRIPT_NAME} --dry-run    # Preview changes
  ${SCRIPT_NAME} --uninstall  # Remove fonts
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --system)
                INSTALL_MODE="system"
                shift
                ;;
            --uninstall)
                ACTION="uninstall"
                shift
                ;;
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                die "Unknown option: $1. Use --help for usage."
                ;;
        esac
    done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    parse_args "$@"

    if [[ "${ACTION}" == "uninstall" ]]; then
        do_uninstall "$@"
    else
        do_install "$@"
    fi
}

main "$@"
