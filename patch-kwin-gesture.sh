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
#   2. Use objdump to find all call sites to addTouchpadSwipeGesture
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

# --- Find addTouchpadSwipeGesture call sites via objdump ---

SYMBOL_NAME="addTouchpadSwipeGesture"

info "Disassembling binary to locate '$SYMBOL_NAME' call sites..."

# Get the full disassembly around call sites to addTouchpadSwipeGesture
# We need to find the 'call' instructions that reference this symbol and then
# look backwards for the mov $0x4,%edx instruction that sets the finger count.

# First verify the symbol exists
if ! objdump -t "$KWIN_BIN" 2>/dev/null | grep -q "$SYMBOL_NAME" && \
   ! objdump -T "$KWIN_BIN" 2>/dev/null | grep -q "$SYMBOL_NAME" && \
   ! objdump -d "$KWIN_BIN" 2>/dev/null | grep -q "$SYMBOL_NAME"; then
    error "Could not find '$SYMBOL_NAME' in $KWIN_BIN."
    error "This binary may not contain the touchpad gesture code."
    exit 1
fi

info "Symbol '$SYMBOL_NAME' confirmed present."

# Find the addresses of call instructions to addTouchpadSwipeGesture
# objdump output looks like:
#   d7b65:  e8 06 dd f7 ff   call  55870 <...addTouchpadSwipeGesture...>
CALL_ADDRS=()

while IFS= read -r line; do
    # Extract the address (first field before the colon)
    addr=$(echo "$line" | grep -oP '^\s*[0-9a-f]+' | tr -d ' ')
    if [[ -n "$addr" ]]; then
        CALL_ADDRS+=("$addr")
    fi
done < <(objdump -d "$KWIN_BIN" 2>/dev/null | grep -i "call.*$SYMBOL_NAME")

if [[ ${#CALL_ADDRS[@]} -eq 0 ]]; then
    error "Found the symbol but could not locate any call sites."
    error "The binary may be stripped in an unexpected way."
    exit 1
fi

info "Found ${#CALL_ADDRS[@]} call site(s) to '$SYMBOL_NAME'."

# --- For each call site, find the "mov $0x4,%edx" instruction nearby ---
# The instruction "mov $0x4,%edx" encodes as: ba 04 00 00 00
# It should appear within ~20 bytes before the call instruction.
# We search a window of 32 bytes before each call site for this pattern.

SEARCH_WINDOW=32
FINGER_BYTE_PATTERN="ba04000000"  # mov $0x4,%edx
PATCHED_BYTE="03"                  # change to mov $0x3,%edx

# We need to figure out the file offset vs virtual address difference.
# objdump shows virtual addresses. We need to convert to file offsets.
# Get the .text section info to compute the offset.

TEXT_INFO=$(objdump -h "$KWIN_BIN" 2>/dev/null | grep '\.text')
if [[ -z "$TEXT_INFO" ]]; then
    error "Could not find .text section in binary."
    exit 1
fi

# Parse: Idx Name Size VMA LMA File_off Algn
# e.g.:  13 .text  005a1234  0000000000055000  0000000000055000  00055000  2**4
TEXT_VMA=$(echo "$TEXT_INFO" | awk '{print $4}')
TEXT_FILEOFF=$(echo "$TEXT_INFO" | awk '{print $6}')

# Convert hex to decimal
TEXT_VMA_DEC=$((16#$TEXT_VMA))
TEXT_FILEOFF_DEC=$((16#$TEXT_FILEOFF))

# The offset adjustment: file_offset = virtual_address - text_vma + text_fileoff
OFFSET_ADJUST=$((TEXT_FILEOFF_DEC - TEXT_VMA_DEC))

info "Text section: VMA=0x$TEXT_VMA, FileOffset=0x$TEXT_FILEOFF (adjust=$OFFSET_ADJUST)"

# Collect the file offsets where we need to patch (the 04 byte in "ba 04 00 00 00")
PATCH_OFFSETS=()

for call_addr in "${CALL_ADDRS[@]}"; do
    CALL_VMA=$((16#$call_addr))
    
    # Search window: 32 bytes before the call instruction
    WINDOW_START_VMA=$((CALL_VMA - SEARCH_WINDOW))
    WINDOW_START_FILE=$((WINDOW_START_VMA + OFFSET_ADJUST))
    
    # Read the 32-byte window as hex
    WINDOW_HEX=$(xxd -p -l $SEARCH_WINDOW -s $WINDOW_START_FILE "$KWIN_BIN" | tr -d '[:space:]')
    
    # Look for "ba04000000" in this window
    # Find the position within the window
    PATTERN_POS=$(echo "$WINDOW_HEX" | grep -bo "$FINGER_BYTE_PATTERN" | tail -n1 | cut -d: -f1 || true)
    
    if [[ -n "$PATTERN_POS" ]]; then
        # Each hex char = half a byte, so divide position by 2 for byte offset within window
        BYTE_OFFSET_IN_WINDOW=$((PATTERN_POS / 2))
        # The "04" byte is at position +1 within "ba 04 00 00 00"
        PATCH_FILE_OFFSET=$((WINDOW_START_FILE + BYTE_OFFSET_IN_WINDOW + 1))
        
        # Verify the byte at that offset is actually 0x04
        VERIFY_BYTE=$(xxd -p -l 1 -s $PATCH_FILE_OFFSET "$KWIN_BIN")
        
        if [[ "$VERIFY_BYTE" == "04" ]]; then
            PATCH_OFFSETS+=("$PATCH_FILE_OFFSET")
            info "  Call at 0x$call_addr -> found finger count at file offset 0x$(printf '%x' $PATCH_FILE_OFFSET)"
        elif [[ "$VERIFY_BYTE" == "03" ]]; then
            info "  Call at 0x$call_addr -> already patched (value is 0x03)"
        else
            warn "  Call at 0x$call_addr -> unexpected byte value 0x$VERIFY_BYTE at expected position"
        fi
    else
        # Check if already patched (ba03000000)
        PATCHED_POS=$(echo "$WINDOW_HEX" | grep -bo "ba03000000" | tail -n1 | cut -d: -f1 || true)
        if [[ -n "$PATCHED_POS" ]]; then
            info "  Call at 0x$call_addr -> already patched (3-finger)"
        else
            warn "  Call at 0x$call_addr -> could not find finger count instruction in preceding $SEARCH_WINDOW bytes"
        fi
    fi
done

# --- Check results ---

if [[ ${#PATCH_OFFSETS[@]} -eq 0 ]]; then
    # Check if everything was already patched
    ALL_HEX=$(xxd -p -c 0 "$KWIN_BIN" | tr -d '[:space:]')
    ALREADY_COUNT=$(echo "$ALL_HEX" | grep -o "ba03000000" | wc -l || true)
    
    warn "No unpatched call sites found."
    warn "The binary may already be patched (found $ALREADY_COUNT instances of 'mov \$0x3,%edx')."
    warn "If you want to re-patch, restore from backup first: sudo ./restore-kwin-gesture.sh"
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

# Work on a copy
PATCHED_FILE=$(mktemp /tmp/kwin_wayland_patched.XXXXXX)
cp "$KWIN_BIN" "$PATCHED_FILE"

for offset in "${PATCH_OFFSETS[@]}"; do
    # Write 0x03 at the specific offset
    printf '\x03' | dd of="$PATCHED_FILE" bs=1 seek="$offset" count=1 conv=notrunc status=none
    info "  Patched offset 0x$(printf '%x' $offset): 0x04 -> 0x03"
done

# --- Verify the patch ---

PATCH_OK=true
for offset in "${PATCH_OFFSETS[@]}"; do
    VERIFY=$(xxd -p -l 1 -s "$offset" "$PATCHED_FILE")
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

# Sanity check: file size should be identical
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
