#!/usr/bin/env bash
# qml-load-check.sh — load every QML component in the panel once and fail on any
# QML warning or error. Run by `make check`; skipped silently if `qs` is absent.
#
# Why this exists: QML is not compiled, so a typo'd property or a stale singleton
# reference in (say) the recent-chats drawer is only discovered the moment that
# drawer is first opened — on your desktop, mid-conversation. `qmllint` cannot
# help: with no qmldir module it fails to resolve the local types and silently
# exits 0 even on `Rectanglee {}`. Actually instantiating everything is the only
# check that has teeth here.
#
# The harness is quickshell/openclaw-sidebar/_LoadCheck.qml — see the comment at
# the top of that file for why it can't just load shell.qml.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PANEL="$SELF/quickshell/openclaw-sidebar"

if ! command -v qs >/dev/null 2>&1; then
  echo "qml: quickshell (qs) not found, skipped"
  exit 0
fi

# A throwaway XDG profile, pre-seeded so the run produces no "file does not
# exist" noise of its own: we want a CLEAN log to be the pass condition, rather
# than a list of warnings someone has to eyeball every time.
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
CFG="$TMP/config/quickshell/openclaw-sidebar"
mkdir -p "$CFG" "$TMP/state" "$TMP/run"
cp -r "$PANEL/icons" "$CFG/" 2>/dev/null || true
# Non-empty so Config.qml loads it instead of seeding (and pointing the launcher
# buttons at icons by absolute path, which would then have to exist).
printf '{"shortcuts":[{"label":"LoadCheck","cmd":"true"}]}\n' > "$CFG/shortcuts.json"
mkdir -p "$TMP/state/quickshell"
printf '{"lastSession":"agent:main:ai-flyout"}\n' > "$TMP/state/quickshell/openclaw-sidebar.json"

LOG="$TMP/out.log"
set +e
XDG_CONFIG_HOME="$TMP/config" \
XDG_STATE_HOME="$TMP/state" \
XDG_RUNTIME_DIR="$TMP/run" \
QT_QPA_PLATFORM=offscreen \
  timeout 60 qs -p "$PANEL/_LoadCheck.qml" --no-color >"$LOG" 2>&1
rc=$?
set -e

# Loopback XHR to a bridge that may not be running is expected here, and so is
# the fileview race quickshell logs on shutdown. Everything else is a real find.
problems="$(grep -E '^\s*(ERROR|WARN scene:)' "$LOG" \
            | grep -v 'quickshell.io.fileview' || true)"

if [[ -n "$problems" ]]; then
  echo "qml: FAILED — QML reported problems:"
  printf '%s\n' "$problems"
  exit 1
fi
if ! grep -q '_LoadCheck: all components instantiated' "$LOG"; then
  echo "qml: FAILED — the load check did not finish (exit $rc):"
  cat "$LOG"
  exit 1
fi

# Stage 2: shell.qml itself. It cannot complete offscreen — its PanelWindow needs
# a real wlr-layer-shell compositor — but everything BEFORE that point (imports,
# the Bridge.polling binding, the IpcHandler) is created first, so the run still
# proves those are valid. Pass condition: the ONLY complaint is the expected
# missing PanelWindow backend.
#
# Known limit: nothing INSIDE the PanelWindow is reached offscreen, so the ~15
# lines where shell.qml sets PanelBody's properties and connects its signals are
# not covered. Measured: a bad import or a syntax error IS caught here, a typo'd
# PanelBody property is NOT. Keep that wiring short enough to read.
SHELL_LOG="$TMP/shell.log"
set +e
XDG_CONFIG_HOME="$TMP/config" \
XDG_STATE_HOME="$TMP/state" \
XDG_RUNTIME_DIR="$TMP/run" \
QT_QPA_PLATFORM=offscreen \
  timeout 60 qs -p "$PANEL/shell.qml" --no-color >"$SHELL_LOG" 2>&1
set -e
unexpected="$(grep -E '^\s*(ERROR|WARN scene:)' "$SHELL_LOG" \
              | grep -vE 'No PanelWindow backend loaded|Failed to load configuration' || true)"
if [[ -n "$unexpected" ]]; then
  echo "qml: FAILED — shell.qml reported problems before the PanelWindow:"
  printf '%s\n' "$unexpected"
  exit 1
fi
if ! grep -q 'No PanelWindow backend loaded' "$SHELL_LOG"; then
  # Either it loaded further than expected (a compositor IS available — fine) or
  # it failed for some other reason we should not swallow.
  if grep -qE '^\s*ERROR' "$SHELL_LOG"; then
    echo "qml: FAILED — shell.qml did not load:"
    cat "$SHELL_LOG"
    exit 1
  fi
fi

echo "qml: OK (all components instantiated, no warnings)"
