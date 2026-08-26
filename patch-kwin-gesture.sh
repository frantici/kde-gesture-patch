#!/usr/bin/env bash
#
# patch-kwin-gesture.sh
# Binary-patches KDE KWin to use 3-finger touchpad swipe for Overview
# instead of the hardcoded 4-finger gesture.
#
# Based on: https://blog.izissise.net/posts/kwin-gesture-patch/
#
# Approach:
#   1. Locate kwin_wayland binary dynamically
#   2. Use objdump -D to find all call sites to addTouchpadSwipeGesture
#   3. For each call site, look backwards for "mov $0x4,%edx" (ba 04 00 00 00)
#      which is the finger-count argument
#   4. Patch those specific bytes from 04 -> 03
#
# This is more robust than pattern-matching full instruction sequences because
# it finds the function first, then locates the argument relative to it.
# Works regardless of surrounding register setup or compiler variations.
#
# Designed for Fedora but should work on other Linux distributions running
# KDE Plasma 6 with kwin_wayland.
#
# Usage: sudo ./patch-kwin-gesture.sh
#

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# --- Confirmation prompt ---

echo ""
echo "=========================================="
echo " KDE KWin 3-Finger Gesture Patch"
echo "=========================================="
echo ""
echo "This script will modify your kwin_wayland binary to change the"
echo "overview touchpad gesture from 4-finger swipe to 3-finger swipe."
echo ""
echo "THIS SOFTWARE IS PROVIDED \"AS IS\", WITHOUT WARRANTY OF ANY KIND,"
echo "EXPRESS OR IMPLIED. USE AT YOUR OWN RISK."
echo ""
echo "Licensed under the GNU General Public License v3.0."
echo ""
echo "A backup of the original binary will be created before patching."
echo ""
read -rp "Are you sure you want to proceed? [y/N] " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    info "Aborted by user."
    exit 0
fi
echo ""

# --- Preflight checks ---

if [[ $EUID -ne 0 ]]; then
    error "This script must be run as root (use sudo)."
    exit 1
fi

for cmd in xxd objdump grep dd; do
    if ! command -v "$cmd" &>/dev/null; then
        error "Required command '$cmd' not found. Please install it."
        exit 1
    fi
done

# --- Locate kwin_wayland binary ---

KWIN_BIN=""

SEARCH_PATHS=(
    "/usr/bin/kwin_wayland"
    "/usr/local/bin/kwin_wayland"
    "/usr/libexec/kwin_wayland"
)

for path in "${SEARCH_PATHS[@]}"; do
    if [[ -f "$path" ]]; then
        KWIN_BIN="$path"
        break
    fi
done

if [[ -z "$KWIN_BIN" ]]; then
    KWIN_BIN=$(command -v kwin_wayland 2>/dev/null || true)
fi

if [[ -z "$KWIN_BIN" || ! -f "$KWIN_BIN" ]]; then
    KWIN_BIN=$(find /usr -name "kwin_wayland" -type f 2>/dev/null | head -n1 || true)
fi

if [[ -z "$KWIN_BIN" || ! -f "$KWIN_BIN" ]]; then
    error "Could not locate kwin_wayland binary. Is KDE Plasma installed?"
    exit 1
fi

info "Found kwin_wayland at: $KWIN_BIN"

# --- Find addTouchpadSwipeGesture call sites via objdump -D ---

SYMBOL_NAME="addTouchpadSwipeGesture"

info "Disassembling binary to locate '$SYMBOL_NAME' call sites..."
info "(This may take 10-30 seconds on large binaries...)"

# Use objdump -D (full disassembly, all sections including PLT) and grep
# for lines containing both "call" and our symbol name.
# We filter to only actual call instructions (not the PLT definition itself).
#
# Example matching lines:
#   80975:  e8 46 91 f8 ff   call  9ac0 <_ZN4KWin...addTouchpadSwipeGesture...@plt>
#   809b3:  e8 08 91 f8 ff   call  9ac0 <_ZN4KWin...addTouchpadSwipeGesture...@plt>

CALL_LINES=$(objdump -D "$KWIN_BIN" 2>/dev/null | grep -i "$SYMBOL_NAME" | grep -i "call" | grep -v "^0" || true)

# The grep -v "^0" filters out the PLT entry header line like:
#   0000000000009ac0 <_ZN4KWin...>:
# We only want the indented call instructions.
# But let's be more precise - call lines have leading whitespace:

if [[ -z "$CALL_LINES" ]]; then
    # Try without the filter
    CALL_LINES=$(objdump -D "$KWIN_BIN" 2>/dev/null | grep -i "$SYMBOL_NAME" | grep -iE '^\s+[0-9a-f]+:.*call' || true)
fi

if [[ -z "$CALL_LINES" ]]; then
    error "Could not find any call sites to '$SYMBOL_NAME' in $KWIN_BIN."
    error ""
    error "Debug: try running manually:"
    error "  objdump -D $KWIN_BIN | grep -i $SYMBOL_NAME"
    exit 1
fi

# Extract addresses from call lines
# Lines look like: "   80975:       e8 46 91 f8 ff          call   9ac0 <...>"
# The address is the hex before the colon, with leading whitespace.
CALL_ADDRS=()

while IFS= read -r line; do
    # Trim leading whitespace and extract hex address before ':'
    addr=$(echo "$line" | sed 's/^[[:space:]]*//' | cut -d: -f1)
    if [[ "$addr" =~ ^[0-9a-fA-F]+$ ]]; then
        CALL_ADDRS+=("$addr")
    fi
done <<< "$CALL_LINES"

if [[ ${#CALL_ADDRS[@]} -eq 0 ]]; then
    error "Found the symbol but could not parse call site addresses."
    error ""
    error "Raw grep output was:"
    error "$CALL_LINES"
    exit 1
fi

info "Found ${#CALL_ADDRS[@]} call site(s) to '$SYMBOL_NAME':"
for addr in "${CALL_ADDRS[@]}"; do
    info "  0x$addr"
done

# --- Convert virtual addresses to file offsets ---
# objdump shows virtual addresses. We need file offsets to read/write bytes.
# Parse section headers to build VMA -> file offset mapping.

vma_to_file_offset() {
    local vaddr_hex=$1
    local vaddr_dec=$((16#$vaddr_hex))

    while IFS= read -r sec_line; do
        local s_vma=$(echo "$sec_line" | awk '{print $4}')
        local s_size=$(echo "$sec_line" | awk '{print $3}')
        local s_fileoff=$(echo "$sec_line" | awk '{print $6}')

        local s_vma_dec=$((16#$s_vma))
        local s_size_dec=$((16#$s_size))
        local s_fileoff_dec=$((16#$s_fileoff))

        if [[ $vaddr_dec -ge $s_vma_dec ]] && [[ $vaddr_dec -lt $((s_vma_dec + s_size_dec)) ]]; then
            echo $((vaddr_dec - s_vma_dec + s_fileoff_dec))
            return 0
        fi
    done < <(objdump -h "$KWIN_BIN" 2>/dev/null | grep -E '^\s*[0-9]+ \.')

    # Fallback: for PIE binaries where VMA == file offset in .text
    echo "$vaddr_dec"
    return 1
}

# --- For each call site, find "mov $0x4,%edx" (ba 04 00 00 00) nearby ---
# The finger count is the second argument (passed in %edx per x86_64 SysV ABI).
# "mov $0x4,%edx" encodes as: ba 04 00 00 00
# It should appear within ~20 bytes before the call instruction.

SEARCH_WINDOW=32
FINGER_BYTE_PATTERN="ba04000000"  # mov $0x4,%edx

info ""
info "Scanning for finger-count arguments near each call site..."

PATCH_OFFSETS=()

for call_addr in "${CALL_ADDRS[@]}"; do
    CALL_FILE_OFFSET=$(vma_to_file_offset "$call_addr")

    # Search window: bytes before the call instruction
    WINDOW_START_FILE=$((CALL_FILE_OFFSET - SEARCH_WINDOW))

    if [[ $WINDOW_START_FILE -lt 0 ]]; then
        WINDOW_START_FILE=0
    fi

    # Read the window as hex
    WINDOW_HEX=$(xxd -p -l $SEARCH_WINDOW -s $WINDOW_START_FILE "$KWIN_BIN" | tr -d '[:space:]')

    # Look for "ba04000000" in this window (last occurrence, closest to call)
    PATTERN_POS=$(echo "$WINDOW_HEX" | grep -bo "$FINGER_BYTE_PATTERN" | tail -n1 | cut -d: -f1 || true)

    if [[ -n "$PATTERN_POS" ]]; then
        # In the hex string, each char is a nibble (half byte).
        # grep -bo gives character offset in the hex string.
        # Divide by 2 to get byte offset within the window.
        BYTE_OFFSET_IN_WINDOW=$((PATTERN_POS / 2))
        # The "04" byte is 1 byte into "ba 04 00 00 00"
        PATCH_FILE_OFFSET=$((WINDOW_START_FILE + BYTE_OFFSET_IN_WINDOW + 1))

        # Verify the byte at that offset is actually 0x04
        VERIFY_BYTE=$(xxd -p -l 1 -s "$PATCH_FILE_OFFSET" "$KWIN_BIN" | tr -d '[:space:]')

        if [[ "$VERIFY_BYTE" == "04" ]]; then
            PATCH_OFFSETS+=("$PATCH_FILE_OFFSET")
            info "  Call at 0x$call_addr -> finger count at file offset 0x$(printf '%x' $PATCH_FILE_OFFSET) [value: 0x04]"
        elif [[ "$VERIFY_BYTE" == "03" ]]; then
            info "  Call at 0x$call_addr -> already patched (value: 0x03)"
        else
            warn "  Call at 0x$call_addr -> unexpected byte 0x$VERIFY_BYTE at expected position"
        fi
    else
        # Check if already patched (ba03000000)
        PATCHED_POS=$(echo "$WINDOW_HEX" | grep -bo "ba03000000" | tail -n1 | cut -d: -f1 || true)
        if [[ -n "$PATCHED_POS" ]]; then
            info "  Call at 0x$call_addr -> already patched (3-finger)"
        else
            warn "  Call at 0x$call_addr -> could not find 'mov \$0x4,%%edx' in preceding $SEARCH_WINDOW bytes"
            warn "    Window hex: $WINDOW_HEX"
        fi
    fi
done

# --- Check results ---

if [[ ${#PATCH_OFFSETS[@]} -eq 0 ]]; then
    warn ""
    warn "No unpatched call sites found."
    warn "The binary may already be patched."
    warn "To re-patch, restore from backup first: sudo ./restore-kwin-gesture.sh"
    exit 0
fi

info ""
info "Found ${#PATCH_OFFSETS[@]} location(s) to patch."

# --- Create backup ---

BACKUP_PATH="${KWIN_BIN}.bak"

if [[ -f "$BACKUP_PATH" ]]; then
    warn "Backup already exists at $BACKUP_PATH (from a previous run). Keeping it."
else
    info "Creating backup at $BACKUP_PATH"
    cp -a "$KWIN_BIN" "$BACKUP_PATH"
fi

# --- Apply patches ---

info "Applying patch (4-finger -> 3-finger)..."

# Work on a copy to avoid corrupting the binary on failure
PATCHED_FILE=$(mktemp /tmp/kwin_wayland_patched.XXXXXX)
cp "$KWIN_BIN" "$PATCHED_FILE"

for offset in "${PATCH_OFFSETS[@]}"; do
    printf '\x03' | dd of="$PATCHED_FILE" bs=1 seek="$offset" count=1 conv=notrunc status=none
    info "  Patched offset 0x$(printf '%x' $offset): 0x04 -> 0x03"
done

# --- Verify the patch ---

PATCH_OK=true
for offset in "${PATCH_OFFSETS[@]}"; do
    VERIFY=$(xxd -p -l 1 -s "$offset" "$PATCHED_FILE" | tr -d '[:space:]')
    if [[ "$VERIFY" != "03" ]]; then
        error "Verification failed at offset 0x$(printf '%x' $offset): expected 03, got $VERIFY"
        PATCH_OK=false
    fi
done

if [[ "$PATCH_OK" != "true" ]]; then
    error "Patch verification failed. Aborting."
    rm -f "$PATCHED_FILE"
    exit 1
fi

# Sanity check: file size must be identical (we only changed byte values, not length)
ORIG_SIZE=$(stat -c%s "$KWIN_BIN")
PATCH_SIZE=$(stat -c%s "$PATCHED_FILE")

if [[ $PATCH_SIZE -ne $ORIG_SIZE ]]; then
    error "Patched file size ($PATCH_SIZE) differs from original ($ORIG_SIZE). Aborting."
    rm -f "$PATCHED_FILE"
    exit 1
fi

# --- Install the patched binary ---

mv "$PATCHED_FILE" "$KWIN_BIN"
chmod 755 "$KWIN_BIN"
chown root:root "$KWIN_BIN"

# Restore SELinux context if applicable (Fedora)
if command -v restorecon &>/dev/null; then
    restorecon "$KWIN_BIN" 2>/dev/null || true
fi

info ""
info "Patch applied successfully! (${#PATCH_OFFSETS[@]} call sites patched)"
info ""
info "The overview gesture is now triggered by a 3-finger swipe."
info "Please log out and back in (or reboot) for changes to take effect."
info ""
info "To restore the original: sudo ./restore-kwin-gesture.sh"
