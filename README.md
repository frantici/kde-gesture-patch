# KDE KWin 3-Finger Gesture Patch

A quick-fix binary patch that changes the KDE Plasma overview touchpad gesture from a **4-finger swipe** to a **3-finger swipe**.

## Why?

KDE Plasma 6 hardcodes the overview effect to trigger on a 4-finger touchpad swipe. There is an open upstream issue to make this configurable, but no implementation yet. This patch modifies the `kwin_wayland` binary directly to use 3 fingers instead.

## Source

This patch is based on the guide by izissise:
**[Binary Patching KWin for 3-Finger Overview Gesture](https://blog.izissise.net/posts/kwin-gesture-patch/)**

The approach uses `objdump` to locate the `addTouchpadSwipeGesture` function calls and `sed`/`xxd` to replace the finger-count argument (`mov $0x4,%edx` -> `mov $0x3,%edx`) in the compiled binary.

## Target Version

- **KDE Plasma 6** (kwin_wayland)
- Designed primarily for **Fedora** but should work on other Linux distributions (Ubuntu, Arch, openSUSE, etc.) that ship `kwin_wayland`

## How It Works

The script does not rely on fixed byte offsets or hardcoded instruction sequences. Instead, it locates the function first, then finds the argument relative to it:

1. **Locates** the `kwin_wayland` binary dynamically (checks common paths, `$PATH`, and searches `/usr`)
2. **Disassembles** the binary with `objdump` to find all `call` instructions that target `addTouchpadSwipeGesture`
3. **For each call site**, examines the 32 bytes preceding the call looking for `mov $0x4,%edx` (`ba 04 00 00 00`) which is the finger-count argument
4. **Computes exact file offsets** using the `.text` section's VMA-to-file-offset mapping
5. **Checks** if each site is already patched (value is already `0x03`)
6. **Creates a backup** (`.bak` alongside the original)
7. **Patches** only the specific `04` byte to `03` at each identified offset using `dd`
8. **Validates** each patched byte and confirms file size is unchanged
9. **Restores SELinux context** if applicable (Fedora)

This approach is resilient to compiler variations (different register choices, instruction reordering, padding) because it doesn't depend on matching a full multi-instruction byte sequence. It finds the function by name, then looks for the known argument encoding near each call site.

## Requirements

- Root access (`sudo`)
- Standard tools: `xxd`, `objdump`, `grep`, `dd`
- KDE Plasma 6 with `kwin_wayland`

## Usage

### Apply the patch

```bash
sudo ./patch-kwin-gesture.sh
```

Then log out and back in (or reboot) for the change to take effect.

### Restore the original

```bash
sudo ./restore-kwin-gesture.sh
```

This restores the original binary from the `.bak` backup created during patching.

## Important Notes

- **This is a quick fix.** The gesture finger count is hardcoded in KWin's C++ source. Until KDE makes it configurable upstream, binary patching is the only way to change it without rebuilding from source.
- **Package updates will overwrite the patch.** After a `kwin` package update, you'll need to re-run the patch script.
- **Backup is preserved across re-runs.** If a `.bak` file already exists, the script keeps the original backup rather than overwriting it with a previously-patched binary.
- **The script will not patch an already-patched binary.** It detects 3-finger patterns and exits cleanly if the patch is already applied.

## Troubleshooting

| Problem | Solution |
|---------|----------|
| "Could not find a known byte pattern" | Your KDE version may use a different instruction sequence. Open an issue with the output of `objdump -d /usr/bin/kwin_wayland \| grep -B10 addTouchpadSwipeGesture` |
| Patch applied but gesture unchanged | Log out fully and log back in, or reboot. The running kwin process uses the old binary in memory. |
| SELinux denials after patching | The script runs `restorecon` automatically. If issues persist, run `sudo restorecon /usr/bin/kwin_wayland` manually. |

## License

This project is licensed under the **GNU General Public License v3.0** (GPL-3.0). See [LICENSE](LICENSE) for the full text.

This software is provided "as is", without warranty of any kind, express or implied. Use at your own risk. Binary patching modifies system files and may have unintended consequences.
