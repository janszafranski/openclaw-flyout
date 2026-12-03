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
# Layout consumed (this repo) — the authoritative list is the payload manifest
# further down; this is the shape of it:
#   bin/openclaw-ai-bridge.js  bin/openclaw-cli-chat.sh  bin/openclaw-dashboard.sh
#   bin/start-openclaw-sidebar.sh  bin/flyout-dictate
#   quickshell/openclaw-sidebar/   (shell.qml + icons/ + shortcuts.json.example)
#   tray/   (openclaw-flyout-tray + icons/)
#   config/title-flags.json.example
#   systemd/openclaw-ai-bridge.service   (rendered — see the manifest)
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

# --- what counts as an orphan ------------------------------------------------
# `qs -c openclaw-sidebar` resolves the panel under the *launching process's*
# $XDG_CONFIG_HOME, falling back to $HOME/.config. So a panel left behind in a
# config root this session does not read is not merely orphaned data — it is
# the panel that loads for anything started without this session's variable: a
# cron job, a `systemd --user` unit, a fresh TTY, a recovery session.
#
# On 14 Nov 2026 a run of an older checkout — its install.sh still wrote a
# hardcoded $HOME/.config — parked a September-era shell.qml at
# $HOME/.config/quickshell/openclaw-sidebar. It sat there three weeks. Nothing
# was wrong with the panel the session loads, so everything that looked only at
# $QS_DIR stayed green, and the migration below declines (correctly) when the
# destination is already populated. Both halves of that miss came from naming
# one alternative root instead of enumerating them, so this enumerates, and
# every site that asks "is there a stale panel anywhere" asks it here.
#
# A symlink is not an orphan: it resolves somewhere, and where that somewhere
# is this install, a stray launch gets the right panel.
openclaw_orphan_dirs() {
  local root candidate
  for root in "$XDGS_HOME"/.config*; do
    [[ -d "$root" ]] || continue
    for candidate in "$root/quickshell/openclaw-sidebar" "$root/openclaw-flyout"; do
      [[ "$candidate" == "$QS_DIR" || "$candidate" == "$CFG_DIR" ]] && continue
      [[ -d "$candidate" && ! -L "$candidate" ]] || continue
      printf '%s\n' "$candidate"
    done
  done
}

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

  # Config left behind in a root the session does not read is orphaned, the
  # user's own data may be sitting in it, and in the panel's case it is still
  # loadable by any launch that does not carry this session's XDG_CONFIG_HOME.
  # See openclaw_orphan_dirs for which roots that means and why.
  while IFS= read -r orphan; do
    STALE+=("$orphan is in a root your session does not read (it reads $XDGS_CONFIG_HOME), but one that a launch without XDG_CONFIG_HOME set would read first — re-run ./install.sh to clear it")
  done < <(openclaw_orphan_dirs)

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
  # Every root, not just $XDGS_HOME/.config: that one is where the versions
  # this paragraph describes wrote, but it is not the only root a checkout or
  # a second session profile can have left config in.
  for old_root in "$XDGS_HOME"/.config*; do
    [[ -d "$old_root" && "$old_root" != "$XDGS_CONFIG_HOME" ]] || continue
    xdg_session_paths_migrate "$old_root/quickshell/openclaw-sidebar" "$QS_DIR"  "panel and shortcuts"
    xdg_session_paths_migrate "$old_root/openclaw-flyout"             "$CFG_DIR" "bridge config"
  done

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

# --- what this installer overwrites ------------------------------------------
# The panel is a Quickshell layer-shell surface → needs a WAYLAND session
# (Hyprland or KDE-Wayland; it won't map on X11). Detected up here because it
# decides whether the XDG autostart entry is one of the payloads below.
DE="$(detect_de)"
[[ -z "$REFERENCE" ]] && log "Desktop environment: $DE"
[[ "${XDG_SESSION_TYPE:-}" == x11 ]] && warn "X11 session — the panel needs Wayland; it may not appear."

# Every payload is declared here, once. The drift guard walks this list and the
# deploy below installs from it, in that order, so a payload added to the list
# is guarded the day it is added and there is no way to write one past the
# guard.
#
# It used to be a hand-kept list of two files inside the guard itself, which is
# how JAN-181 happened: the bridge service unit is *rendered* per install, so it
# was in no list, and the redirect that wrote it truncated the target. An
# install silently reverted a request timeout that had been raised live and
# never committed — no copy kept, nothing printed. JAN-178 was this same guard
# not looking in every directory; that was it not looking at every file.
PAYLOAD_MODE=()   # file mode for install(1), or "tree" for a recursive copy
PAYLOAD_SRC=()
PAYLOAD_DST=()
payload() { # payload <mode|tree> <source> <destination>
  PAYLOAD_MODE+=("$1"); PAYLOAD_SRC+=("$2"); PAYLOAD_DST+=("$3")
}

# A rendered payload has no file in the repo to compare a live one against, so
# it is rendered into a temp dir first and then declared like any other file.
RENDER="$(mktemp -d "${TMPDIR:-/tmp}/openclaw-flyout-render.XXXXXX")"
trap 'rm -rf "$RENDER"' EXIT

# The guard's stop condition is "the live file is NEWER than the source it came
# from", so a rendered payload has to carry the mtime of the repo file that
# drives its content. Without this every render looks brand new, the comparison
# can never be true, and a hand-edit underneath it is backed up but not stopped.
rendered_from() { # rendered_from <repo file the content came from> <rendered file>
  touch -r "$1" "$2"
}

payload 755 "$SELF/bin/openclaw-ai-bridge.js" "$BIN_DIR/openclaw-ai-bridge.js"
# flyout-dictate backs shell.qml's mic button, which calls it by bare name and
# so needs it on PATH. It arrived in three commits that never touched this
# script's hand-kept list, so it has never been installed at all — and --check,
# which compares a reference install rather than the repo, could not see a
# payload the installer does not know about. The same defect as the unit, one
# step earlier.
for f in openclaw-cli-chat.sh openclaw-dashboard.sh start-openclaw-sidebar.sh flyout-dictate; do
  [[ -f "$SELF/bin/$f" ]] && payload 755 "$SELF/bin/$f" "$BIN_DIR/$f"
done
payload tree "$SELF/quickshell/openclaw-sidebar" "$QS_DIR"

# --- tray applet (optional "AI" taskbar icon that opens/closes the flyout) ----
# Deployed as a self-contained dir so its icons resolve relative to the script.
if [[ -f "$SELF/tray/openclaw-flyout-tray" ]]; then
  payload tree "$SELF/tray" "$TRAY_DIR"
  # Guard launcher: dedup so a repeat autostart fire won't spawn a second tray.
  cat > "$RENDER/start-openclaw-tray.sh" <<EOF
#!/usr/bin/env bash
# Launch guard for the OpenClaw flyout tray. No-op if already running. Matches
# on the interpreter+script in /proc (never pkill/pgrep -f — self-matches).
for p in /proc/[0-9]*/cmdline; do
  if tr '\0' ' ' < "\$p" 2>/dev/null | grep -q 'openclaw-flyout-tray'; then exit 0; fi
done
export WAYLAND_DISPLAY="\${WAYLAND_DISPLAY:-wayland-1}"
setsid "$TRAY_DIR/openclaw-flyout-tray" >/tmp/openclaw-tray.log 2>&1 &
EOF
  rendered_from "${BASH_SOURCE[0]}" "$RENDER/start-openclaw-tray.sh"
  payload 755 "$RENDER/start-openclaw-tray.sh" "$BIN_DIR/start-openclaw-tray.sh"
fi

# --- private bridge config ----------------------------------------------------
# title-flags.json holds personal match tokens, so it lives here and never in the
# repo. The documented example is a payload; the real file is seeded after the
# deploy, only if the user has none yet.
if [[ -f "$SELF/config/title-flags.json.example" ]]; then
  payload 644 "$SELF/config/title-flags.json.example" "$CFG_DIR/title-flags.json.example"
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
#
# awk -v, not sed: $CFG_DIR is a path, and it must not be read as a replacement
# pattern. Inserted after the [Service] header rather than after a particular
# Environment= line, so adding one to the template cannot move the pin out of
# its section.
awk -v pin="Environment=OPENCLAW_FLYOUT_CONFIG_DIR=$CFG_DIR" '
  { print }
  /^\[Service\]$/ && !pinned { print pin; pinned = 1 }
' "$SELF/systemd/openclaw-ai-bridge.service" > "$RENDER/openclaw-ai-bridge.service"
# A template whose [Service] header moved would render a unit with no pin and no
# error, which is the silent failure JAN-60 was about. Verified on the render,
# before anything is written, so a broken template cannot leave the live unit
# half-installed either.
grep -qxF "Environment=OPENCLAW_FLYOUT_CONFIG_DIR=$CFG_DIR" \
  "$RENDER/openclaw-ai-bridge.service" \
  || die "could not pin OPENCLAW_FLYOUT_CONFIG_DIR into the unit — systemd/openclaw-ai-bridge.service has no [Service] section?"
rendered_from "$SELF/systemd/openclaw-ai-bridge.service" "$RENDER/openclaw-ai-bridge.service"
payload 644 "$RENDER/openclaw-ai-bridge.service" "$UNIT_DIR/openclaw-ai-bridge.service"

# KDE / other: XDG autostart brings the panel up at login. Hyprland gets Lua
# wiring instead, further down.
if [[ "$DE" != hyprland ]]; then
  cat > "$RENDER/openclaw-sidebar.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=OpenClaw flyout
Exec=qs -c openclaw-sidebar
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
  rendered_from "${BASH_SOURCE[0]}" "$RENDER/openclaw-sidebar.desktop"
  payload 644 "$RENDER/openclaw-sidebar.desktop" "$AUTOSTART_DIR/openclaw-sidebar.desktop"
fi

# --- drift guard -------------------------------------------------------------
# Every payload above is deployed by plain overwrite (`install`, `cp -r`), and
# some of them are also the files anyone debugging this thing edits in place.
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

# A tree payload is a recursive copy, so it is guarded file by file. Walking the
# source means live files the app wrote for itself (chat history, the user's own
# shortcuts.json) are not ours to compare and are left alone.
check_drift_tree() { # check_drift_tree <repo source dir> <live target dir>
  local src="$1" dst="$2" file relative
  [[ -d "$src" ]] || return 0
  while IFS= read -r -d '' file; do
    relative="${file#"$src/"}"
    check_drift "$file" "$dst/$relative"
  done < <(find "$src" -type f -print0)
}

for i in "${!PAYLOAD_DST[@]}"; do
  if [[ "${PAYLOAD_MODE[$i]}" == tree ]]; then
    check_drift_tree "${PAYLOAD_SRC[$i]}" "${PAYLOAD_DST[$i]}"
  else
    check_drift "${PAYLOAD_SRC[$i]}" "${PAYLOAD_DST[$i]}"
  fi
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

# The same guard, one directory wider. A stale panel in another config root is
# not inert data: it is what `qs -c openclaw-sidebar` loads for any launch that
# does not carry this session's XDG_CONFIG_HOME (openclaw_orphan_dirs says
# why). The migration above rescues one into this session when there is nothing
# here yet; what it declines to move — because this session already has a panel
# — is cleared here, rather than left parked at the path a default launch reads
# first. Clearing it is the stance this script already takes where it retracts
# the autostart wiring in other roots: the flyout is installed for ONE session,
# the one running now. Log into another session and re-run ./install.sh to have
# it there as well.
#
# A copy is kept, as everywhere else in this guard, but unlike check_drift this
# never refuses the install. The "newer than the repo" test does not carry the
# meaning here that it carries for the live file. An orphan's mtime is when
# some old checkout last *copied* it there, not when anyone edited it: the file
# this was written for (JAN-178) was stamped 14 Nov and its contents were
# September's — 50 of master's declarations missing, two pre-refactor
# leftovers. Refusing on that would have hard-blocked every install until
# someone reconciled a file strictly behind the repo. The copy is what makes
# this safe; a stop would only make it stuck.
#
# The copy is dated and lands under $XDGS_DATA_HOME — deliberately not beside
# the original, which sits inside a quickshell config root where a stray
# `qs -c openclaw-sidebar` could find the copy too.
if [[ -z "$REFERENCE" ]]; then
  while IFS= read -r orphan; do
    # The root it came from, flattened into the name — two roots can orphan
    # the same leaf. The leading dot goes: these copies exist to be noticed,
    # and a directory of hidden ones is not.
    orphan_bak="${orphan#"$XDGS_HOME/"}"
    orphan_bak="${orphan_bak#.}"
    orphan_bak="$XDGS_DATA_HOME/openclaw-flyout/orphans/${orphan_bak//\//-}-$STAMP"
    mkdir -p -- "$(dirname -- "$orphan_bak")"
    cp -a -- "$orphan" "$orphan_bak"
    rm -rf -- "$orphan"
    warn "cleared $orphan"
    warn "    It is in a root your session does not read, but one that a launch"
    warn "    without XDG_CONFIG_HOME set would read first. Copy saved:"
    warn "    $orphan_bak"
  done < <(openclaw_orphan_dirs)
fi

# --- deploy ------------------------------------------------------------------
# Nothing is written before this point, and everything written is a manifest
# entry the guard above has already seen.
log "Deploying the bridge, panel, tray, service and helper scripts"
for i in "${!PAYLOAD_DST[@]}"; do
  printf '  %s\n' "${PAYLOAD_DST[$i]}"
  if [[ "${PAYLOAD_MODE[$i]}" == tree ]]; then
    mkdir -p "${PAYLOAD_DST[$i]}"
    cp -r "${PAYLOAD_SRC[$i]}/." "${PAYLOAD_DST[$i]}/"
  else
    install -D "-m${PAYLOAD_MODE[$i]}" "${PAYLOAD_SRC[$i]}" "${PAYLOAD_DST[$i]}"
  fi
done
# cp -r does not promise the source's exec bit, and the tray is launched directly.
[[ -f "$TRAY_DIR/openclaw-flyout-tray" ]] && chmod +x "$TRAY_DIR/openclaw-flyout-tray"

# --- seeded user data: present it once, never clobber a real one -------------
# seed shortcuts.json from the example only if the user has none yet
if [[ ! -f "$QS_DIR/shortcuts.json" && -f "$QS_DIR/shortcuts.json.example" ]]; then
  cp "$QS_DIR/shortcuts.json.example" "$QS_DIR/shortcuts.json"
fi
# title-flags.json holds personal match tokens, so it lives in $CFG_DIR and
# never in the repo. Seed an empty default from the example deployed above.
if [[ -f "$CFG_DIR/title-flags.json.example" && ! -f "$CFG_DIR/title-flags.json" ]]; then
  cp "$CFG_DIR/title-flags.json.example" "$CFG_DIR/title-flags.json"
fi

if [[ -z "$REFERENCE" ]]; then
  # xdg_session_systemctl_user, not bare systemctl: an installer run from a
  # detached shell has no bus address, and bare systemctl there fails in a way
  # that reads as "no systemd session" and gets warned past.
  xdg_session_systemctl_user daemon-reload || true
  xdg_session_systemctl_user enable --now openclaw-ai-bridge.service \
    || warn "Could not enable the bridge service. Start it later with: systemctl --user enable --now openclaw-ai-bridge"
fi

# --- desktop integration -----------------------------------------------------
# $DE was resolved before the payload manifest, because it decides whether the
# XDG autostart entry is one of the payloads. Here it decides the login wiring:
# Hyprland Lua below, or the autostart entry already deployed above.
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
  # KDE / other: the XDG autostart entry is a payload, deployed above. Only the
  # toggle shortcut is left, and that one is the user's to add.
  log "Added XDG autostart for the panel: $AUTOSTART_DIR/openclaw-sidebar.desktop"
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
