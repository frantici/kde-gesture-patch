#!/usr/bin/env bash
#
# restore-kwin-gesture.sh
# Restores the original kwin_wayland binary from the backup created
# by patch-kwin-gesture.sh.
#
# Usage: sudo ./restore-kwin-gesture.sh
#

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# --- Preflight checks ---

if [[ $EUID -ne 0 ]]; then
    error "This script must be run as root (use sudo)."
    exit 1
fi

# --- Locate kwin_wayland binary ---

KWIN_BIN=""

SEARCH_PATHS=(
    "/usr/bin/kwin_wayland"
    "/usr/local/bin/kwin_wayland"
    "/usr/libexec/kwin_wayland"
)

for path in "${SEARCH_PATHS[@]}"; do
    if [[ -f "$path" || -f "${path}.bak" ]]; then
        KWIN_BIN="$path"
        break
    fi
done

if [[ -z "$KWIN_BIN" ]]; then
    KWIN_BIN=$(command -v kwin_wayland 2>/dev/null || true)
fi

if [[ -z "$KWIN_BIN" ]]; then
    KWIN_BIN=$(find /usr -name "kwin_wayland" -type f 2>/dev/null | head -n1 || true)
fi

if [[ -z "$KWIN_BIN" ]]; then
    # Last resort: look for the .bak file directly
    BAK_FOUND=$(find /usr -name "kwin_wayland.bak" -type f 2>/dev/null | head -n1 || true)
    if [[ -n "$BAK_FOUND" ]]; then
        KWIN_BIN="${BAK_FOUND%.bak}"
    fi
fi

if [[ -z "$KWIN_BIN" ]]; then
    error "Could not locate kwin_wayland binary or backup."
    exit 1
fi

BACKUP_PATH="${KWIN_BIN}.bak"

# --- Restore from backup ---

if [[ ! -f "$BACKUP_PATH" ]]; then
    error "No backup found at $BACKUP_PATH"
    error "Cannot restore without a backup. Was patch-kwin-gesture.sh run previously?"
    exit 1
fi

info "Found backup at: $BACKUP_PATH"
info "Restoring original kwin_wayland binary..."

cp -a "$BACKUP_PATH" "$KWIN_BIN"
chmod 755 "$KWIN_BIN"
chown root:root "$KWIN_BIN"

# Restore SELinux context if applicable (Fedora)
if command -v restorecon &>/dev/null; then
    restorecon "$KWIN_BIN" 2>/dev/null || true
fi

info "Original binary restored successfully."
info ""

# Ask whether to remove the backup
read -rp "Remove backup file? [y/N] " remove_backup
if [[ "$remove_backup" =~ ^[Yy]$ ]]; then
    rm -f "$BACKUP_PATH"
    info "Backup removed."
else
    info "Backup kept at $BACKUP_PATH"
fi

info ""
info "Please log out and back in (or reboot) for changes to take effect."
