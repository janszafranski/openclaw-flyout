#!/usr/bin/env bash
# uninstall.sh — remove the OpenClaw flyout (panel, bridge, service, wiring).
set -euo pipefail
log() { printf '\033[1;36m::\033[0m %s\n' "$*"; }
[[ ${EUID:-$(id -u)} -eq 0 ]] && { echo "Run as your normal user, not root." >&2; exit 1; }

# Stop the panel by its exact config namespace. NB: never `pkill qs` blindly —
# other Quickshell configs (bars, etc.) also run as `qs`.
pkill -f "qs -c openclaw-sidebar" 2>/dev/null || true
if command -v systemctl >/dev/null 2>&1; then
  systemctl --user disable --now openclaw-ai-bridge.service 2>/dev/null || true
fi
log "Removing files"
rm -f "$HOME/.local/bin/openclaw-ai-bridge.js" \
      "$HOME/.local/bin/openclaw-cli-chat.sh" \
      "$HOME/.local/bin/openclaw-dashboard.sh" \
      "$HOME/.config/systemd/user/openclaw-ai-bridge.service"
# Leave shortcuts.json and platform.json in place (user data); remove the panel + icons.
rm -rf "$HOME/.config/quickshell/openclaw-sidebar"
rm -f "$HOME/.config/autostart/openclaw-sidebar.desktop" \
      "$HOME/.config/autostart/openclaw-flyout-tray.desktop" \
      "$HOME/.local/share/applications/openclaw-flyout-toggle.desktop" \
      "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/openclaw-flyout.state"
command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload || true

# Plasma: drop the global shortcut we registered, then make kglobalaccel forget it.
for c in kwriteconfig6 kwriteconfig5; do
  command -v "$c" >/dev/null 2>&1 || continue
  log "Removing the Plasma global shortcut"
  "$c" --file kglobalshortcutsrc --group "openclaw-flyout-toggle.desktop" --delete-group 2>/dev/null || true
  for q in qdbus6 qdbus qdbus-qt6 qdbus-qt5; do
    command -v "$q" >/dev/null 2>&1 || continue
    "$q" org.kde.kglobalaccel /kglobalaccel org.kde.KGlobalAccel.reloadConfiguration >/dev/null 2>&1 && break
  done
  break
done

LUA="$HOME/.config/hypr/hyprland.lua"
if [[ -f "$LUA" ]] && grep -qF "openclaw-flyout" "$LUA"; then
  log "Removing Hyprland wiring"
  sed -i '/-- >>> openclaw-flyout >>>/,/-- <<< openclaw-flyout <<</d' "$LUA"
  command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
fi
log "Done."
