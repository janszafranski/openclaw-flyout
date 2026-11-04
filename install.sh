#!/usr/bin/env bash
# install.sh — install the OpenClaw flyout: a pinnable Quickshell side panel
# (qs -c openclaw-sidebar, Super+O) that chats with your OpenClaw agent via a
# local OpenAI-compatible bridge (127.0.0.1:8787). Run as your normal user.
#
#   ./install.sh            install or upgrade
#   ./install.sh --check    report whether the install matches this checkout
#                           AND whether it is where your session will find it
#   ./install.sh --where    print the destinations and where each came from
#
# Layout consumed (this repo):
#   bin/openclaw-ai-bridge.js  bin/openclaw-cli-chat.sh  bin/openclaw-dashboard.sh
#   quickshell/openclaw-sidebar/   (shell.qml + its *.qml components + icons/ +
#                                   shortcuts.json.example — copied wholesale, so
#                                   adding a component needs no change here)
#   systemd/openclaw-ai-bridge.service
#
# Destinations are resolved from the SESSION's environment, not this shell's —
# see tools/xdg-session-paths.sh for why that distinction is load-bearing.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log()  { printf '\033[1;36m::\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }
[[ ${EUID:-$(id -u)} -eq 0 ]] && die "Run as your normal user, not root."

CHECK=0
WHERE=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=1 ;;
    --where) WHERE=1 ;;
    -h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown option: $arg" ;;
  esac
done

# A reference build (--check) runs this same script into a throwaway tree. It
# must not touch the real session: no service enable, no hyprctl reload, no
# panel launch, no migration of the user's real config.
REFERENCE="${OPENCLAW_FLYOUT_REFERENCE_BUILD:-}"

# --- where everything goes ---------------------------------------------------
# shellcheck source=tools/xdg-session-paths.sh
. "$SELF/tools/xdg-session-paths.sh"
xdg_session_paths_resolve

BIN_DIR="$XDGS_BIN_DIR"
QS_DIR="$XDGS_CONFIG_HOME/quickshell/openclaw-sidebar"
CFG_DIR="$XDGS_CONFIG_HOME/openclaw-flyout"
UNIT_DIR="$XDGS_SYSTEMD_USER_DIR"
TRAY_DIR="$XDGS_DATA_HOME/openclaw-flyout/tray"
AUTOSTART_DIR="$XDGS_CONFIG_HOME/autostart"
HYPR_DIR="$XDGS_CONFIG_HOME/hypr"

if [[ "$WHERE" == 1 ]]; then
  echo "OpenClaw flyout destinations:"
  xdg_session_paths_report
  echo
  printf '  %-14s %s\n' 'panel'  "$QS_DIR"
  printf '  %-14s %s\n' 'config' "$CFG_DIR"
  printf '  %-14s %s\n' 'service' "$UNIT_DIR/openclaw-ai-bridge.service"
  printf '  %-14s %s\n' 'tray'   "$TRAY_DIR"
  printf '  %-14s %s\n' 'hypr'   "$HYPR_DIR"
  exit 0
fi

detect_de() {
  local d="${XDG_CURRENT_DESKTOP:-}:${DESKTOP_SESSION:-}"
  if [[ "$d" == *[Hh]yprland* ]] || pgrep -x Hyprland >/dev/null 2>&1; then echo hyprland
  elif [[ "$d" == *KDE* || "$d" == *plasma* ]] || [[ -n "${KDE_FULL_SESSION:-}" ]] \
       || pgrep -x plasmashell >/dev/null 2>&1; then echo kde
  else echo other; fi
}

# --- --check: is the panel Jan launches the code in this checkout, and is it
# --- somewhere his session actually looks? -----------------------------------
#
# Two questions, because answering only the first is how this app shipped
# "installed" three times over a machine where nothing happened:
#
#   1. Does every payload match this checkout? Built the paintshop-pro-linux
#      way — a pristine reference install into a throwaway tree, compared
#      payload by payload — so a file added to install.sh tomorrow is covered
#      the day it is added, with no list to keep in step.
#   2. Is each payload at the destination the SESSION resolves? On 4 Nov 2026
#      the panel was installed, complete and correct, under ~/.config while
#      Jan's session read ~/.config-ii, so `qs -c openclaw-sidebar` found
#      nothing at all. Every payload matched. The app did not exist.
if [[ "$CHECK" == 1 ]]; then
  STALE=()   # things that mean the flyout does not work in this session
  NOTES=()   # true, worth saying, but not this session's problem

  WORK="$(mktemp -d "${TMPDIR:-/tmp}/openclaw-flyout-check.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT

  if ! OPENCLAW_FLYOUT_REFERENCE_BUILD=1 \
       XDG_SESSION_PATHS_HOME="$WORK" \
       XDG_SESSION_PATHS_XDG_CONFIG_HOME="$WORK/config" \
       XDG_SESSION_PATHS_XDG_DATA_HOME="$WORK/share" \
       XDG_SESSION_PATHS_SYSTEMD_USER_DIR="$WORK/units" \
       XDG_SESSION_PATHS_BIN_DIR="$WORK/bin" \
       bash "$SELF/install.sh" >"$WORK/log" 2>&1; then
    echo "could not build a reference install from $SELF:" >&2
    cat "$WORK/log" >&2
    exit 1
  fi

  # Every file the reference install wrote must be present and identical at
  # the live destination the session resolves to. Asking it in that direction
  # covers new payloads automatically, and stays quiet about files the app
  # writes for itself (chat history, logs) which are not ours to compare.
  compare_tree() { # compare_tree <reference root> <live root>
    local reference="$1" live="$2" file relative
    [[ -d "$reference" ]] || return 0
    while IFS= read -r -d '' file; do
      relative="${file#"$reference/"}"
      # Seeded-only-if-absent user data: presence is checked, content is not.
      case "$relative" in shortcuts.json|title-flags.json)
        [[ -e "$live/$relative" ]] || STALE+=("$live/$relative is missing")
        continue ;;
      esac
      if [[ ! -e "$live/$relative" ]]; then
        STALE+=("$live/$relative is missing")
      elif ! cmp -s "$file" "$live/$relative"; then
        STALE+=("$live/$relative is not the version in this checkout")
      fi
    done < <(find "$reference" -type f -print0)
  }

  compare_tree "$WORK/config/quickshell/openclaw-sidebar" "$QS_DIR"
  compare_tree "$WORK/config/openclaw-flyout"             "$CFG_DIR"
  compare_tree "$WORK/share/openclaw-flyout/tray"         "$TRAY_DIR"
  # The unit embeds the resolved config dir, so the reference's throwaway roots
  # have to be rewritten to the real ones first — as with bin/ just below.
  # $WORK/config before bare $WORK: the session's config root is not
  # $XDGS_HOME/config.
  if [[ -d "$WORK/units" ]]; then
    find "$WORK/units" -type f -exec \
      sed -i "s|$WORK/config|$XDGS_CONFIG_HOME|g; s|$WORK|$XDGS_HOME|g" {} +
  fi
  compare_tree "$WORK/units"                              "$UNIT_DIR"
  # The launcher scripts embed the tray path, so compare them after rewriting
  # the reference's throwaway paths to the real ones.
  if [[ -d "$WORK/bin" ]]; then
    find "$WORK/bin" -type f -exec sed -i "s|$WORK/share|$XDGS_DATA_HOME|g; s|$WORK|$XDGS_HOME|g" {} +
  fi
  compare_tree "$WORK/bin" "$BIN_DIR"

  # --- the destination question ---------------------------------------------
  # Quickshell resolves `qs -c <name>` under the session's $XDG_CONFIG_HOME.
  # If the panel is not there, nothing above matters.
  if [[ ! -d "$QS_DIR" ]]; then
    STALE+=("the panel is not in $QS_DIR, so \`qs -c openclaw-sidebar\` cannot find it")
  elif [[ -L "$QS_DIR" ]]; then
    STALE+=("$QS_DIR is a symlink to $(readlink -f -- "$QS_DIR") — a stopgap, not an install; re-run ./install.sh")
  fi

  # Config left behind in a root the session does not read is orphaned, and
  # the user's own data may be sitting in it.
  for orphan in "$XDGS_HOME/.config/quickshell/openclaw-sidebar" "$XDGS_HOME/.config/openclaw-flyout"; do
    [[ "$orphan" == "$QS_DIR" || "$orphan" == "$CFG_DIR" ]] && continue
    if [[ -e "$orphan" && ! -L "$orphan" ]]; then
      STALE+=("$orphan is in a root your session does not read (it reads $XDGS_CONFIG_HOME) — re-run ./install.sh to move it")
    fi
  done

  # The bridge service: systemd must be able to enumerate the unit, which is
  # a different directory from the config root. See tools/xdg-session-paths.sh.
  if [[ ! -f "$UNIT_DIR/openclaw-ai-bridge.service" ]]; then
    STALE+=("openclaw-ai-bridge.service is not in $UNIT_DIR, where systemd --user looks")
  fi
  for orphan in "$XDGS_HOME"/.config*/systemd/user/openclaw-ai-bridge.service; do
    if [[ -e "$orphan" && "$orphan" != "$UNIT_DIR/openclaw-ai-bridge.service" ]]; then
      STALE+=("$orphan is a stale unit systemd --user does not read")
    fi
  done
  # The runtime half of the destination question, and the one that stayed broken
  # after the config was moved to the right root: the bridge reads its config dir
  # out of its own environment, and a login-started service has no
  # XDG_CONFIG_HOME. Unless the unit pins $CFG_DIR, the running bridge looks
  # somewhere other than where this installer writes, and says so in one startup
  # line nobody reads.
  if [[ -f "$UNIT_DIR/openclaw-ai-bridge.service" ]] \
     && ! grep -qxF "Environment=OPENCLAW_FLYOUT_CONFIG_DIR=$CFG_DIR" \
                    "$UNIT_DIR/openclaw-ai-bridge.service"; then
    STALE+=("the bridge service does not pin OPENCLAW_FLYOUT_CONFIG_DIR=$CFG_DIR, so at login it reads its config from \$HOME/.config/openclaw-flyout instead and title flags do nothing — re-run ./install.sh")
  fi

  # Autostart: the panel has to actually come up at login.
  if [[ "$(detect_de)" == hyprland ]]; then
    if [[ ! -f "$HYPR_DIR/hyprland.lua" ]]; then
      STALE+=("no Hyprland Lua config in $HYPR_DIR — the panel will not start at login")
    elif ! grep -rqF "start-openclaw-sidebar.sh" "$HYPR_DIR" 2>/dev/null; then
      STALE+=("nothing in $HYPR_DIR starts the panel at login")
    fi
    # Another config root wiring up the panel is a second session profile, not
    # a fault in this one. Worth saying — the panel now lives in this
    # session's root, so it will not start over there until ./install.sh is
    # re-run from that session — but it is not a reason for this check to be
    # permanently red, which is how a check stops being read.
    for other in "$XDGS_HOME"/.config*/hypr; do
      [[ -d "$other" && "$other" != "$HYPR_DIR" ]] || continue
      if grep -rqF "start-openclaw-sidebar.sh" "$other" 2>/dev/null; then
        NOTES+=("$other also starts the panel, for a different session. The panel is installed in $XDGS_CONFIG_HOME; log into that session and re-run ./install.sh to have it there too.")
      fi
    done
  fi

  if [[ "${#STALE[@]}" -eq 0 ]]; then
    echo "The OpenClaw flyout matches this checkout and is where your session looks:"
    xdg_session_paths_report
    for note in "${NOTES[@]+"${NOTES[@]}"}"; do printf '\nnote: %s\n' "$note"; done
    exit 0
  fi

  echo "The OpenClaw flyout is NOT correctly installed for your session:" >&2
  shown=0
  for problem in "${STALE[@]}"; do
    if [[ "$shown" -ge 12 ]]; then
      printf '  - ... and %s more\n' "$(( ${#STALE[@]} - shown ))" >&2
      break
    fi
    printf '  - %s\n' "$problem" >&2
    shown=$(( shown + 1 ))
  done
  echo >&2
  xdg_session_paths_report >&2
  echo >&2
  echo "Fix it with:  ./install.sh" >&2
  exit 1
fi

# --- prerequisites (warn, don't fail) ----------------------------------------
if [[ -z "$REFERENCE" ]]; then
  command -v node     >/dev/null 2>&1 || warn "Node.js not found — needed for the bridge (install 'nodejs')."
  command -v qs       >/dev/null 2>&1 || warn "Quickshell (qs) not found — needed for the panel (install 'quickshell')."
  command -v sqlite3  >/dev/null 2>&1 || warn "sqlite3 not found — needed to read chat history (install 'sqlite')."
  command -v openclaw >/dev/null 2>&1 || warn "The 'openclaw' CLI is not on PATH — the flyout needs OpenClaw installed to answer."
  log "Installing for your session:"
  xdg_session_paths_report
fi

# --- rescue config from a root the session does not read ---------------------
# Earlier versions of this script wrote to a hardcoded ~/.config. Where that
# is not the session's config root, the panel was installed somewhere
# Quickshell never looks, and the user's shortcuts.json and title-flags.json
# went with it. Move them rather than orphan them — and replace the symlink
# stopgap that was carrying this in the meantime.
if [[ -z "$REFERENCE" ]]; then
  OLD_ROOT="$XDGS_HOME/.config"
  if [[ "$OLD_ROOT" != "$XDGS_CONFIG_HOME" ]]; then
    xdg_session_paths_migrate "$OLD_ROOT/quickshell/openclaw-sidebar" "$QS_DIR"  "panel and shortcuts"
    xdg_session_paths_migrate "$OLD_ROOT/openclaw-flyout"             "$CFG_DIR" "bridge config"
  fi

  # Autostart wiring left in another config root is worse than useless once
  # the panel has moved: logging into that session would exec a start script
  # for a config directory that is no longer there. Only the block this
  # script wrote (between its own markers) is removed — never a user's line.
  #
  # The flyout is installed for ONE session, the one running now. To have it
  # in a second session too, log into that one and re-run ./install.sh.
  for stale_hypr in "$XDGS_HOME"/.config*/hypr; do
    [[ -d "$stale_hypr" && "$stale_hypr" != "$XDGS_CONFIG_HOME/hypr" ]] || continue
    while IFS= read -r stale_lua; do
      sed -i '/-- >>> openclaw-flyout >>>/,/-- <<< openclaw-flyout <<</d' "$stale_lua"
      printf '  retracted the autostart wiring in %s (your session reads %s)\n' \
        "$stale_lua" "$XDGS_CONFIG_HOME/hypr"
    done < <(grep -rlF -e "-- >>> openclaw-flyout >>>" "$stale_hypr" --include='*.lua' 2>/dev/null)
  done
fi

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

check_drift "$SELF/bin/openclaw-ai-bridge.js" "$BIN_DIR/openclaw-ai-bridge.js"
# Every component, not just shell.qml: since the split, shell.qml is a 150-line
# shell and the logic worth losing lives in Bridge.qml, UsageStrip.qml and the
# rest. Guarding only the entry point would quietly stop guarding anything.
# $QS_DIR, not $HOME/.config/...: the destination is the session's config root
# (see the path resolution above), which is not always under $HOME/.config.
for q in "$SELF"/quickshell/openclaw-sidebar/*.qml; do
  check_drift "$q" "$QS_DIR/$(basename "$q")"
done

if [[ ${#DRIFTED[@]} -gt 0 && -z "${OPENCLAW_FLYOUT_FORCE:-}" ]]; then
  warn "These installed files are NEWER than this checkout and differ from it:"
  for f in "${DRIFTED[@]}"; do warn "    $f"; done
  warn "That usually means they were hand-edited after the last install, and"
  warn "those edits are not in the repo. Installing would overwrite them."
  warn "Reconcile them first (diff against the saved .local-$STAMP copy), then"
  warn "re-run. To install anyway: OPENCLAW_FLYOUT_FORCE=1 ./install.sh"
  die "Refusing to overwrite newer local files."
fi

# --- deploy ------------------------------------------------------------------
log "Deploying bridge, panel and helper scripts"
install -Dm755 "$SELF/bin/openclaw-ai-bridge.js" "$BIN_DIR/openclaw-ai-bridge.js"
for f in openclaw-cli-chat.sh openclaw-dashboard.sh start-openclaw-sidebar.sh; do
  [[ -f "$SELF/bin/$f" ]] && install -Dm755 "$SELF/bin/$f" "$BIN_DIR/$f"
done
mkdir -p "$QS_DIR"
cp -r "$SELF/quickshell/openclaw-sidebar/." "$QS_DIR/"

# --- tray applet (optional "AI" taskbar icon that opens/closes the flyout) ----
# Deployed as a self-contained dir so its icons resolve relative to the script.
if [[ -f "$SELF/tray/openclaw-flyout-tray" ]]; then
  log "Deploying the flyout tray applet"
  mkdir -p "$TRAY_DIR"
  cp -r "$SELF/tray/." "$TRAY_DIR/"
  chmod +x "$TRAY_DIR/openclaw-flyout-tray"
  # Guard launcher: dedup so a repeat autostart fire won't spawn a second tray.
  install -Dm755 /dev/stdin "$BIN_DIR/start-openclaw-tray.sh" <<EOF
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
if [[ ! -f "$QS_DIR/shortcuts.json" && -f "$QS_DIR/shortcuts.json.example" ]]; then
  cp "$QS_DIR/shortcuts.json.example" "$QS_DIR/shortcuts.json"
fi

# --- private bridge config ----------------------------------------------------
# title-flags.json holds personal match tokens, so it lives here and never in the
# repo. Seed an empty default + the documented example; never clobber a real one.
if [[ -f "$SELF/config/title-flags.json.example" ]]; then
  mkdir -p "$CFG_DIR"
  cp "$SELF/config/title-flags.json.example" "$CFG_DIR/title-flags.json.example"
  [[ -f "$CFG_DIR/title-flags.json" ]] \
    || cp "$SELF/config/title-flags.json.example" "$CFG_DIR/title-flags.json"
fi

# --- bridge service ----------------------------------------------------------
# UNIT_DIR is the user manager's own unit path, which is NOT
# $XDGS_CONFIG_HOME/systemd/user: the manager starts at login, before the
# session sets XDG_CONFIG_HOME, so its search path never moves with it. A unit
# written under the session's config root is never enumerated.
#
# The unit also has to carry the config directory, for the same reason one step
# further on. The bridge resolves its own config dir from $XDG_CONFIG_HOME, and
# a service started at login does not have that variable at all: the manager
# starts before the compositor imports it. Measured here on 4 Nov 2026 — every
# login-started user service had HOME but no XDG_CONFIG_HOME, so the bridge fell
# back to $XDGS_HOME/.config/openclaw-flyout while the installer wrote
# $CFG_DIR, and the drawer title flags silently did nothing on every boot. The
# one startup line that ever named the right root came from a manual restart out
# of a session shell, which is why this read as "installed to the wrong place".
# Pinning the resolved directory makes the service read exactly where the
# install wrote, whatever the manager's environment happens to hold.
log "Installing the bridge service into $UNIT_DIR"
mkdir -p "$UNIT_DIR"
# awk -v, not sed: $CFG_DIR is a path, and it must not be read as a replacement
# pattern. Inserted after the [Service] header rather than after a particular
# Environment= line, so adding one to the template cannot move the pin out of
# its section.
awk -v pin="Environment=OPENCLAW_FLYOUT_CONFIG_DIR=$CFG_DIR" '
  { print }
  /^\[Service\]$/ && !pinned { print pin; pinned = 1 }
' "$SELF/systemd/openclaw-ai-bridge.service" > "$UNIT_DIR/openclaw-ai-bridge.service"
chmod 644 "$UNIT_DIR/openclaw-ai-bridge.service"
# A template whose [Service] header moved would render a unit with no pin and no
# error, which is the silent failure this whole change is about.
grep -qxF "Environment=OPENCLAW_FLYOUT_CONFIG_DIR=$CFG_DIR" \
  "$UNIT_DIR/openclaw-ai-bridge.service" \
  || die "could not pin OPENCLAW_FLYOUT_CONFIG_DIR into the unit — systemd/openclaw-ai-bridge.service has no [Service] section?"
if [[ -z "$REFERENCE" ]]; then
  # xdg_session_systemctl_user, not bare systemctl: an installer run from a
  # detached shell has no bus address, and bare systemctl there fails in a way
  # that reads as "no systemd session" and gets warned past.
  xdg_session_systemctl_user daemon-reload || true
  xdg_session_systemctl_user enable --now openclaw-ai-bridge.service \
    || warn "Could not enable the bridge service. Start it later with: systemctl --user enable --now openclaw-ai-bridge"
fi

# --- desktop integration -----------------------------------------------------
# The panel is a Quickshell layer-shell surface → needs a WAYLAND session
# (Hyprland or KDE-Wayland; it won't map on X11).
DE="$(detect_de)"
[[ -z "$REFERENCE" ]] && log "Desktop environment: $DE"
[[ "${XDG_SESSION_TYPE:-}" == x11 ]] && warn "X11 session — the panel needs Wayland; it may not appear."

MARK_A="-- >>> openclaw-flyout >>>"
MARK_B="-- <<< openclaw-flyout <<<"

# Append a marked block to a Lua config file, replacing any block we wrote
# before. Idempotent, and it never touches a line the user wrote.
lua_block() { # lua_block <file> <body...>
  local file="$1"; shift
  mkdir -p "$(dirname -- "$file")"
  [[ -f "$file" ]] || : > "$file"
  if grep -qF -e "$MARK_A" "$file"; then
    sed -i '/-- >>> openclaw-flyout >>>/,/-- <<< openclaw-flyout <<</d' "$file"
  fi
  # Removing the old block leaves the blank line that separated it. Strip
  # trailing blank lines before re-appending, or every re-install grows the
  # file by one.
  printf '%s' "$(< "$file")" > "$file.xdgs-tmp" && mv "$file.xdgs-tmp" "$file"
  { printf '\n%s\n' "$MARK_A"; printf '%s\n' "$@"; printf '%s\n' "$MARK_B"; } >> "$file"
}

if [[ "$DE" == hyprland ]]; then
  LUA="$HYPR_DIR/hyprland.lua"
  if [[ ! -f "$LUA" ]]; then
    warn "No Hyprland Lua config at $LUA. If you use a plain hyprland.conf, bind manually:"
    warn "  exec-once = qs -c openclaw-sidebar"
    warn "  bind = SUPER, O, exec, qs -c openclaw-sidebar ipc call sidebar toggle"
  elif grep -q 'require("custom\.execs")' "$LUA"; then
    # end-4 layout: hyprland.lua is a list of require()s and `custom/` is the
    # documented place for your own additions. Appending to hyprland.lua here
    # would be wrong twice over — a dots update overwrites it, and the block
    # would run before hyprland.lib defines `hl`.
    log "Wiring into the end-4 custom config in $HYPR_DIR/custom"
    lua_block "$HYPR_DIR/custom/execs.lua" \
      '-- Launch via a guard script (starts one panel; no-ops if already running) so a' \
      '-- repeated hyprland.start fire cannot spawn duplicate overlapping panels.' \
      "hl.exec_cmd(\"bash $BIN_DIR/start-openclaw-sidebar.sh\")" \
      "hl.exec_cmd(\"bash $BIN_DIR/start-openclaw-tray.sh\")"
    lua_block "$HYPR_DIR/custom/rules.lua" \
      'hl.layer_rule({ name = "openclaw-flyout-noblur", match = { namespace = "openclaw-sidebar" }, blur = false })'
    # Super+O is the documented toggle, but this layout ships its own binds and
    # end-4 already uses Super+O for its left sidebar. Adding a second bind to
    # a key that is taken gives the user two panels on one keypress, so the
    # conflict is reported instead of created.
    if grep -rqE '"SUPER *\+ *O"' "$HYPR_DIR" --include='*.lua' \
         --exclude-dir=custom 2>/dev/null; then
      warn "Super+O is already bound by your Hyprland config, so no toggle was added."
      warn "To bind one, add a free key to $HYPR_DIR/custom/keybinds.lua, e.g.:"
      warn "  hl.bind(\"SUPER + ALT + O\", hl.dsp.exec_cmd(\"qs -c openclaw-sidebar ipc call sidebar toggle\"))"
      lua_block "$HYPR_DIR/custom/keybinds.lua" \
        '-- Super+O is taken by this config, so the flyout has no toggle bind.' \
        '-- Add one on a free key here; the panel itself is started in execs.lua.'
    else
      lua_block "$HYPR_DIR/custom/keybinds.lua" \
        'hl.bind("SUPER + O", hl.dsp.exec_cmd("qs -c openclaw-sidebar ipc call sidebar toggle"), { description = "OpenClaw flyout" })'
    fi
    [[ -z "$REFERENCE" ]] && command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
  elif grep -q "hl\." "$LUA"; then
    # Flat layout: the user's binds live in hyprland.lua itself.
    #
    # "Already wired" is NOT just "our marker is there". A hand-wired config
    # counts too: if the Lua already mentions openclaw-sidebar, the user has
    # set this up themselves — very likely on a different key, because Super+O
    # may already belong to another panel. Appending our block over that adds a
    # second, conflicting bind on a key the user did not pick.
    if grep -q "openclaw-sidebar" "$LUA" && ! grep -qF -e "$MARK_A" "$LUA"; then
      log "hyprland.lua already wires up openclaw-sidebar by hand — leaving it alone"
      warn "Your own binds are kept as they are. If you want this install's defaults"
      warn "(Super+O toggle, autostart, no-blur rule), remove your lines and re-run."
    else
      log "Adding Super+O toggle, autostart and blur rule to $LUA"
      lua_block "$LUA" \
        '-- Launch via a guard script (starts one panel; no-ops if already running) so a' \
        '-- repeated hyprland.start fire cannot spawn duplicate overlapping panels.' \
        "hl.exec_cmd(\"bash $BIN_DIR/start-openclaw-sidebar.sh\")" \
        "hl.exec_cmd(\"bash $BIN_DIR/start-openclaw-tray.sh\")" \
        'hl.bind("SUPER + O", hl.dsp.exec_cmd("qs -c openclaw-sidebar ipc call sidebar toggle"), { description = "OpenClaw flyout" })' \
        'hl.layer_rule({ name = "openclaw-flyout-noblur", match = { namespace = "openclaw-sidebar" }, blur = false })'
      [[ -z "$REFERENCE" ]] && command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
    fi
  else
    warn "$LUA does not look like a Lua config this script can extend."
    warn "Bind manually:  exec-once = qs -c openclaw-sidebar"
  fi
else
  # KDE / other: XDG autostart for the panel + a note for the toggle shortcut
  install -Dm644 /dev/stdin "$AUTOSTART_DIR/openclaw-sidebar.desktop" <<EOF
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

# Pids whose argv is exactly `qs -c openclaw-sidebar`. NOT pgrep/pkill -f:
# that matches on a substring of the whole command line, so it also matches
# any shell whose own arguments happen to mention the panel — including this
# script's caller. It killed the wrong process once while this was being
# written, which is the reason for the long way round.
panel_pids() {
  local proc argv
  for proc in /proc/[0-9]*/cmdline; do
    # The group's redirect covers the read failing because the process exited
    # between the glob and here, which is routine on a busy machine.
    argv="$( { tr '\0' '\036' < "$proc"; } 2>/dev/null )" || continue
    [[ "$argv" == "qs"$'\036'"-c"$'\036'"openclaw-sidebar"$'\036' ]] || continue
    printf '%s\n' "$(basename -- "$(dirname -- "$proc")")"
  done
}

if [[ -z "$REFERENCE" ]] && command -v qs >/dev/null 2>&1; then
  # An already-running panel is still holding the shell.qml it was launched
  # with, from wherever it was launched — which, until this version, could be
  # a config root the session does not read. Leaving it up would mean the
  # install succeeded and the thing on screen was still the old one, so the
  # panel is restarted rather than left alone.
  mapfile -t RUNNING < <(panel_pids)
  if ! xdg_session_display_env >/dev/null; then
    # No session to launch into: this is an agent shell, an ssh login or a
    # cron job. Do NOT kill a panel that is running for the logged-in user and
    # then fail to bring it back — leave it alone and say what is needed.
    warn "No graphical session found, so the panel was not (re)started."
    warn "It will come up at next login. To start it now, from your own session:"
    warn "  bash $BIN_DIR/start-openclaw-sidebar.sh"
  else
    if [[ ${#RUNNING[@]} -gt 0 ]]; then
      log "Restarting the panel (pid ${RUNNING[*]}) so it loads from $QS_DIR"
      kill "${RUNNING[@]}" 2>/dev/null || true
      sleep 0.3
    else
      log "Launching the panel"
    fi
    if xdg_session_spawn qs -c openclaw-sidebar; then
      sleep 1
      if [[ -z "$(panel_pids)" ]]; then
        warn "The panel was started but is not running — check it by hand:"
        warn "  qs -c openclaw-sidebar"
      else
        log "Panel running: pid $(panel_pids | tr '\n' ' ')"
      fi
    else
      warn "Could not start the panel. Start it from your session with:"
      warn "  bash $BIN_DIR/start-openclaw-sidebar.sh"
    fi
  fi
fi

if [[ -z "$REFERENCE" ]]; then
  cat <<DONE

OpenClaw flyout installed into $XDGS_CONFIG_HOME.
  • Bridge: 127.0.0.1:8787 (systemd --user service in $UNIT_DIR)
  • It answers via your OpenClaw agent — make sure OpenClaw is installed and running.
  • Confirm it landed where your session looks:  ./install.sh --check
DONE
fi
