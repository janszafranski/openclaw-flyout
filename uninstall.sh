#!/usr/bin/env bash
# uninstall.sh — remove the OpenClaw flyout (panel, bridge, service, wiring).
#
# Destinations are resolved from the SESSION's environment, the same way
# install.sh resolves them — see tools/xdg-session-paths.sh. An uninstaller
# that guessed ~/.config would leave the real install in place and report
# success, which is the install-to-the-wrong-root bug wearing a hat.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log() { printf '\033[1;36m::\033[0m %s\n' "$*"; }
[[ ${EUID:-$(id -u)} -eq 0 ]] && { echo "Run as your normal user, not root." >&2; exit 1; }

# shellcheck source=tools/xdg-session-paths.sh
. "$SELF/tools/xdg-session-paths.sh"
xdg_session_paths_resolve

# Stop the panel by its exact argv. NB: never `pkill -f "qs -c openclaw-sidebar"`
# — that matches a substring of the whole command line, so it also kills any
# shell whose own arguments mention the panel, including the one running this.
# (It did exactly that once, while this was being written.)
for proc in /proc/[0-9]*/cmdline; do
  argv="$( { tr '\0' '\036' < "$proc"; } 2>/dev/null )" || continue
  [[ "$argv" == "qs"$'\036'"-c"$'\036'"openclaw-sidebar"$'\036' ]] || continue
  kill "$(basename -- "$(dirname -- "$proc")")" 2>/dev/null || true
done
xdg_session_systemctl_user disable --now openclaw-ai-bridge.service || true

log "Removing files"
# This list has to stay in step with install.sh's payload manifest. A payload
# missing from it is left behind on uninstall — flyout-dictate was missing from
# both for three months (JAN-181).
rm -f "$XDGS_BIN_DIR/openclaw-ai-bridge.js" \
      "$XDGS_BIN_DIR/openclaw-cli-chat.sh" \
      "$XDGS_BIN_DIR/openclaw-dashboard.sh" \
      "$XDGS_BIN_DIR/start-openclaw-sidebar.sh" \
      "$XDGS_BIN_DIR/start-openclaw-tray.sh" \
      "$XDGS_BIN_DIR/flyout-dictate" \
      "$XDGS_SYSTEMD_USER_DIR/openclaw-ai-bridge.service"
# Drop-ins are never written by install.sh, so they are local configuration and
# are left alone deliberately — this machine has had a retries.conf since
# 30 Aug 2026 that exists nowhere in the repo. Say so rather than silently
# leaving a .d directory that keeps overriding a unit that is gone.
if [[ -d "$XDGS_SYSTEMD_USER_DIR/openclaw-ai-bridge.service.d" ]]; then
  log "Left your own drop-ins in $XDGS_SYSTEMD_USER_DIR/openclaw-ai-bridge.service.d"
fi
# Leave shortcuts.json and title-flags.json in place (user data); remove the
# deployed panel, icons and tray.
rm -rf "$XDGS_CONFIG_HOME/quickshell/openclaw-sidebar" \
       "$XDGS_DATA_HOME/openclaw-flyout"
rm -f "$XDGS_CONFIG_HOME/autostart/openclaw-sidebar.desktop"
xdg_session_systemctl_user daemon-reload || true

# Our own marked blocks, in whichever Lua files they ended up in.
while IFS= read -r lua; do
  log "Removing Hyprland wiring from $lua"
  sed -i '/-- >>> openclaw-flyout >>>/,/-- <<< openclaw-flyout <<</d' "$lua"
done < <(grep -rlF -e "-- >>> openclaw-flyout >>>" "$XDGS_CONFIG_HOME/hypr" \
           --include='*.lua' 2>/dev/null || true)
command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
log "Done. Your shortcuts.json and title-flags.json were left in $XDGS_CONFIG_HOME."
