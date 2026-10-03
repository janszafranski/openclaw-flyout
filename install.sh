#!/usr/bin/env bash
# install.sh — install the OpenClaw flyout: a pinnable Quickshell side panel
# (qs -c openclaw-sidebar, Super+O) that chats with your OpenClaw agent via a
# local OpenAI-compatible bridge (127.0.0.1:8787). Run as your normal user.
#
# Works on Hyprland and on KDE Plasma (Wayland) — both compositors implement
# zwlr_layer_shell_v1, which is all the panel needs. X11 is not supported.
#
# Layout consumed (this repo):
#   bin/openclaw-ai-bridge.js  bin/openclaw-cli-chat.sh  bin/openclaw-dashboard.sh
#   quickshell/openclaw-sidebar/   (shell.qml + Platform.qml + icons/
#                                   + shortcuts.json.example + platform.json.example)
#   systemd/openclaw-ai-bridge.service
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log()  { printf '\033[1;36m::\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }
[[ ${EUID:-$(id -u)} -eq 0 ]] && die "Run as your normal user, not root."

detect_de() {
  local d="${XDG_CURRENT_DESKTOP:-}:${DESKTOP_SESSION:-}"
  if [[ "$d" == *[Hh]yprland* ]] || pgrep -x Hyprland >/dev/null 2>&1; then echo hyprland
  elif [[ "$d" == *KDE* || "$d" == *plasma* ]] || [[ -n "${KDE_FULL_SESSION:-}" ]] \
       || pgrep -x plasmashell >/dev/null 2>&1; then echo kde
  else echo other; fi
}

# --- prerequisites (warn, don't fail) ----------------------------------------
command -v node     >/dev/null 2>&1 || warn "Node.js not found — needed for the bridge (install 'nodejs')."
command -v qs       >/dev/null 2>&1 || warn "Quickshell (qs) not found — needed for the panel (install 'quickshell')."
command -v sqlite3  >/dev/null 2>&1 || warn "sqlite3 not found — needed to read chat history (install 'sqlite')."
command -v openclaw >/dev/null 2>&1 || warn "The 'openclaw' CLI is not on PATH — the flyout needs OpenClaw installed to answer."

# --- deploy ------------------------------------------------------------------
log "Deploying bridge, panel and helper scripts"
install -Dm755 "$SELF/bin/openclaw-ai-bridge.js" "$HOME/.local/bin/openclaw-ai-bridge.js"
for f in openclaw-cli-chat.sh openclaw-dashboard.sh start-openclaw-sidebar.sh; do
  [[ -f "$SELF/bin/$f" ]] && install -Dm755 "$SELF/bin/$f" "$HOME/.local/bin/$f"
done
mkdir -p "$HOME/.config/quickshell/openclaw-sidebar"
cp -r "$SELF/quickshell/openclaw-sidebar/." "$HOME/.config/quickshell/openclaw-sidebar/"

# --- tray applet (optional "AI" taskbar icon that opens/closes the flyout) ----
# Deployed as a self-contained dir so its icons resolve relative to the script.
if [[ -f "$SELF/tray/openclaw-flyout-tray" ]]; then
  log "Deploying the flyout tray applet"
  TRAY_DIR="$HOME/.local/share/openclaw-flyout/tray"
  mkdir -p "$TRAY_DIR"
  cp -r "$SELF/tray/." "$TRAY_DIR/"
  chmod +x "$TRAY_DIR/openclaw-flyout-tray"
  # Guard launcher: dedup so a repeat autostart fire won't spawn a second tray.
  install -Dm755 /dev/stdin "$HOME/.local/bin/start-openclaw-tray.sh" <<EOF
#!/usr/bin/env bash
# Launch guard for the OpenClaw flyout tray. No-op if already running. Matches
# on the interpreter+script in /proc (never pkill/pgrep -f — self-matches).
for p in /proc/[0-9]*/cmdline; do
  if tr '\0' ' ' < "\$p" 2>/dev/null | grep -q 'openclaw-flyout-tray'; then exit 0; fi
done
# Discover the Wayland socket — quickshell's IPC matches instances by display, and a
# hardcoded literal is wrong on most systems and on any second session.
if [ -z "\${WAYLAND_DISPLAY:-}" ]; then
  for s in "\${XDG_RUNTIME_DIR:-/run/user/\$(id -u)}"/wayland-[0-9]*; do
    [ -S "\$s" ] && { WAYLAND_DISPLAY="\${s##*/}"; break; }
  done
fi
export WAYLAND_DISPLAY="\${WAYLAND_DISPLAY:-}"
setsid "$TRAY_DIR/openclaw-flyout-tray" >/tmp/openclaw-tray.log 2>&1 &
EOF
fi
# seed shortcuts.json from the example only if the user has none yet (never clobber)
if [[ ! -f "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json" \
      && -f "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json.example" ]]; then
  cp "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json.example" \
     "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json"
fi

# --- bridge service ----------------------------------------------------------
log "Installing + enabling the bridge service"
install -Dm644 "$SELF/systemd/openclaw-ai-bridge.service" "$HOME/.config/systemd/user/openclaw-ai-bridge.service"
if command -v systemctl >/dev/null 2>&1; then
  systemctl --user daemon-reload || true
  systemctl --user enable --now openclaw-ai-bridge.service 2>/dev/null \
    || warn "Could not enable the bridge service (no user systemd session?). Start it later with: systemctl --user enable --now openclaw-ai-bridge"
fi

# --- desktop integration -----------------------------------------------------
# The panel is a Quickshell layer-shell surface → needs a WAYLAND session
# (Hyprland or KDE-Wayland; it won't map on X11).
DE="$(detect_de)"; log "Desktop environment: $DE"
[[ "${XDG_SESSION_TYPE:-}" == x11 ]] && warn "X11 session — the panel needs Wayland; it may not appear."
if [[ "$DE" == hyprland ]]; then
  LUA="$HOME/.config/hypr/hyprland.lua"
  MARK_A="-- >>> openclaw-flyout >>>"
  MARK_B="-- <<< openclaw-flyout <<<"
  if [[ -f "$LUA" ]] && grep -q "hl\." "$LUA" && ! grep -qF -e "$MARK_A" "$LUA"; then
    log "Adding Super+O toggle, autostart and blur rule to hyprland.lua"
    cat >> "$LUA" <<EOF

$MARK_A
-- Launch via a guard script (starts one panel; no-ops if already running) so a
-- repeated hyprland.start fire can't spawn duplicate overlapping panels.
hl.exec_cmd("bash $HOME/.local/bin/start-openclaw-sidebar.sh")
hl.exec_cmd("bash $HOME/.local/bin/start-openclaw-tray.sh")
hl.bind(mod .. " + O", hl.dsp.exec_cmd("qs -c openclaw-sidebar ipc call sidebar toggle"), { description = "OpenClaw flyout" })
hl.layer_rule({ name = "openclaw-flyout-noblur", match = { namespace = "openclaw-sidebar" }, blur = false })
$MARK_B
EOF
    command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
  else
    log "Hyprland rules already present or no Lua config — skipping"
    warn "If you use a plain hyprland.conf, bind manually:"
    warn "  exec-once = qs -c openclaw-sidebar"
    warn "  bind = SUPER, O, exec, qs -c openclaw-sidebar ipc call sidebar toggle"
  fi
else
  # KDE / other: XDG autostart for the panel (+ the tray) and, on Plasma, a real
  # Meta+O global shortcut. The installer installs; it does not hand the user a
  # to-do list.
  install -Dm644 /dev/stdin "$HOME/.config/autostart/openclaw-sidebar.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=OpenClaw flyout
Exec=qs -c openclaw-sidebar
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
  log "Added XDG autostart for the panel"
  if [[ -x "$HOME/.local/bin/start-openclaw-tray.sh" ]]; then
    install -Dm644 /dev/stdin "$HOME/.config/autostart/openclaw-flyout-tray.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=OpenClaw flyout tray
Exec=bash $HOME/.local/bin/start-openclaw-tray.sh
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
    log "Added XDG autostart for the tray applet"
  fi

  if [[ "$DE" == kde ]]; then
    # kglobalaccel keys shortcuts by DESKTOP FILE, so the toggle needs its own entry in
    # an applications dir — the autostart entry above cannot carry the binding (it would
    # also relaunch the panel on every login instead of toggling).
    TOGGLE_DESKTOP="openclaw-flyout-toggle.desktop"
    install -Dm644 /dev/stdin "$HOME/.local/share/applications/$TOGGLE_DESKTOP" <<EOF
[Desktop Entry]
Type=Application
Name=OpenClaw flyout
GenericName=Toggle the OpenClaw AI flyout
Comment=Show or hide the OpenClaw chat panel
Exec=qs -c openclaw-sidebar ipc call sidebar toggle
Icon=utilities-terminal
Terminal=false
NoDisplay=true
X-KDE-GlobalAccel-CommandShortcut=true
EOF
    command -v update-desktop-database >/dev/null 2>&1 \
      && update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true

    # The value is "shortcut,default,friendly name" — kglobalaccel parses all three, and
    # an entry missing the trailing name shows up blank in System Settings.
    KWRITE=""; for c in kwriteconfig6 kwriteconfig5; do
      command -v "$c" >/dev/null 2>&1 && { KWRITE="$c"; break; }
    done
    if [[ -n "$KWRITE" ]]; then
      log "Registering the Meta+O global shortcut with kglobalaccel ($KWRITE)"
      "$KWRITE" --file kglobalshortcutsrc --group "$TOGGLE_DESKTOP" \
                --key "_k_friendly_name" "OpenClaw flyout"
      "$KWRITE" --file kglobalshortcutsrc --group "$TOGGLE_DESKTOP" \
                --key "_launch" "Meta+O,none,OpenClaw flyout"
      # kglobalaccel caches kglobalshortcutsrc, so the new bind is inert until it rereads.
      RELOADED=0
      for q in qdbus6 qdbus qdbus-qt6 qdbus-qt5; do
        command -v "$q" >/dev/null 2>&1 || continue
        "$q" org.kde.kglobalaccel /kglobalaccel org.kde.KGlobalAccel.reloadConfiguration \
          >/dev/null 2>&1 && { RELOADED=1; break; }
      done
      if [[ "$RELOADED" == 1 ]]; then
        log "Meta+O is bound now (System Settings → Shortcuts → OpenClaw flyout)"
      else
        warn "Bound Meta+O in kglobalshortcutsrc, but could not make kglobalaccel reread it."
        warn "It will be live after your next login (or: systemctl --user restart plasma-kglobalaccel)."
      fi
    else
      warn "Neither kwriteconfig6 nor kwriteconfig5 found — cannot register the shortcut."
      warn "Bind it by hand: System Settings → Shortcuts → Add Command:"
      warn "  qs -c openclaw-sidebar ipc call sidebar toggle"
    fi
  else
    warn "Unknown desktop — bind the toggle to a key yourself:"
    warn "  qs -c openclaw-sidebar ipc call sidebar toggle"
  fi
fi

command -v qs >/dev/null 2>&1 && { log "Launching the panel"; setsid -f qs -c openclaw-sidebar >/dev/null 2>&1 || true; }
cat <<'DONE'

OpenClaw flyout installed.
  • Toggle: Super+O   • Bridge: 127.0.0.1:8787 (systemd --user service)
  • It answers via your OpenClaw agent — make sure OpenClaw is installed and running.
DONE
