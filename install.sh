#!/usr/bin/env bash
# install.sh — install the OpenClaw flyout: a pinnable Quickshell side panel
# (qs -c openclaw-sidebar, Super+O) that chats with your OpenClaw agent via a
# local OpenAI-compatible bridge (127.0.0.1:8787). Run as your normal user.
#
# Layout consumed (this repo):
#   bin/openclaw-ai-bridge.js  bin/openclaw-cli-chat.sh  bin/openclaw-dashboard.sh
#   quickshell/openclaw-sidebar/   (shell.qml + its *.qml components + icons/ +
#                                   shortcuts.json.example — copied wholesale, so
#                                   adding a component needs no change here)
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

# --- drift guard -------------------------------------------------------------
# The bridge and the panel's QML are deployed by plain overwrite (`install`,
# `cp -r`), and they are also the files anyone debugging this thing edits in place.
# That combination lost real work once: on 30 Sep 2026 an install silently
# overwrote five weeks of live-only bridge fixes — elicitation handling and the
# claim-collision retry budget — that had never been committed. They were only
# recoverable because a hand-made backup happened to be sitting next to them.
#
# So an overwrite of a *differing* target always leaves a copy behind, and if
# the target also looks NEWER than the repo source — the signature of a local
# hand-edit the repo does not yet contain — we stop instead of writing over it.
# Reconcile into the repo first, then install. OPENCLAW_FLYOUT_FORCE=1 proceeds
# anyway (the backup is taken either way).
STAMP="$(date +%Y%m%d-%H%M%S)"
DRIFTED=()

check_drift() { # check_drift <repo source> <live target>
  local src="$1" dst="$2" bak
  [[ -e "$dst" ]] || return 0
  cmp -s "$src" "$dst" && return 0   # identical — nothing to lose
  bak="$dst.local-$STAMP"
  cp -p "$dst" "$bak"
  warn "$(basename "$dst") differs from the repo — copy saved: $bak"
  [[ "$dst" -nt "$src" ]] && DRIFTED+=("$dst")
  return 0
}

check_drift "$SELF/bin/openclaw-ai-bridge.js" "$HOME/.local/bin/openclaw-ai-bridge.js"
# Every component, not just shell.qml: since the split, shell.qml is a 150-line
# shell and the logic worth losing lives in Bridge.qml, UsageStrip.qml and the
# rest. Guarding only the entry point would quietly stop guarding anything.
for q in "$SELF"/quickshell/openclaw-sidebar/*.qml; do
  check_drift "$q" "$HOME/.config/quickshell/openclaw-sidebar/$(basename "$q")"
done

if [[ ${#DRIFTED[@]} -gt 0 && -z "${OPENCLAW_FLYOUT_FORCE:-}" ]]; then
  warn "These installed files are NEWER than this checkout and differ from it:"
  for f in "${DRIFTED[@]}"; do warn "    $f"; done
  warn "That usually means they were hand-edited after the last install, and"
  warn "those edits are not in the repo. Installing would overwrite them."
  warn "Reconcile them into the repo first (diff against the saved .local-$STAMP"
  warn "copy), then re-run. To install anyway: OPENCLAW_FLYOUT_FORCE=1 ./install.sh"
  die "Refusing to overwrite newer local files."
fi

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
export WAYLAND_DISPLAY="\${WAYLAND_DISPLAY:-wayland-1}"
setsid "$TRAY_DIR/openclaw-flyout-tray" >/tmp/openclaw-tray.log 2>&1 &
EOF
fi
# seed shortcuts.json from the example only if the user has none yet (never clobber)
if [[ ! -f "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json" \
      && -f "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json.example" ]]; then
  cp "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json.example" \
     "$HOME/.config/quickshell/openclaw-sidebar/shortcuts.json"
fi

# --- private bridge config ----------------------------------------------------
# title-flags.json holds personal match tokens, so it lives here and never in the
# repo. Seed an empty default + the documented example; never clobber a real one.
if [[ -f "$SELF/config/title-flags.json.example" ]]; then
  mkdir -p "$HOME/.config/openclaw-flyout"
  cp "$SELF/config/title-flags.json.example" \
     "$HOME/.config/openclaw-flyout/title-flags.json.example"
  if [[ ! -f "$HOME/.config/openclaw-flyout/title-flags.json" ]]; then
    cp "$SELF/config/title-flags.json.example" \
       "$HOME/.config/openclaw-flyout/title-flags.json"
  fi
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
  # "Already wired" is NOT just "our marker is there". A hand-wired config counts
  # too: if the Lua already mentions openclaw-sidebar, the user has set this up
  # themselves — very likely on a different key, because `Super+O` may already
  # belong to another panel. Appending our block over that adds a *second*,
  # conflicting bind on a key the user did not pick. Any openclaw-sidebar
  # reference is therefore enough to leave the config alone.
  if [[ -f "$LUA" ]] && grep -q "hl\." "$LUA" \
       && ! grep -qF -e "$MARK_A" "$LUA" \
       && ! grep -q "openclaw-sidebar" "$LUA"; then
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
  elif [[ -f "$LUA" ]] && grep -q "openclaw-sidebar" "$LUA" && ! grep -qF -e "$MARK_A" "$LUA"; then
    log "hyprland.lua already wires up openclaw-sidebar by hand — leaving it alone"
    warn "Your own binds are kept as they are. If you want this install's defaults"
    warn "(Super+O toggle, autostart, no-blur rule), remove your lines and re-run."
  else
    log "Hyprland rules already present or no Lua config — skipping"
    warn "If you use a plain hyprland.conf, bind manually:"
    warn "  exec-once = qs -c openclaw-sidebar"
    warn "  bind = SUPER, O, exec, qs -c openclaw-sidebar ipc call sidebar toggle"
  fi
else
  # KDE / other: XDG autostart for the panel + a note for the toggle shortcut
  install -Dm644 /dev/stdin "$HOME/.config/autostart/openclaw-sidebar.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=OpenClaw flyout
Exec=qs -c openclaw-sidebar
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
  log "Added XDG autostart for the panel"
  warn "To bind Super+O: System Settings → Shortcuts → Add Command:"
  warn "  qs -c openclaw-sidebar ipc call sidebar toggle"
fi

command -v qs >/dev/null 2>&1 && { log "Launching the panel"; setsid -f qs -c openclaw-sidebar >/dev/null 2>&1 || true; }
cat <<'DONE'

OpenClaw flyout installed.
  • Toggle: Super+O   • Bridge: 127.0.0.1:8787 (systemd --user service)
  • It answers via your OpenClaw agent — make sure OpenClaw is installed and running.
DONE
