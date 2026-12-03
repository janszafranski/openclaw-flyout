#!/usr/bin/env bash
# Tests for tools/xdg-session-paths.sh.
#
# The point of this file is the negative controls. A resolver that always
# answered "$HOME/.config" would pass any test that only checks the happy
# path, and that is exactly the bug it exists to prevent — so most of what
# follows asserts that a wrong answer is NOT produced, and the suite proves
# it can bite by also running the old behaviour and watching it fail.
#
#   ./test/test-xdg-session-paths.sh
set -uo pipefail

SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$SELF/tools/xdg-session-paths.sh"

PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; }

check_eq() { # check_eq <name> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi
}

check_ne() { # check_ne <name> <forbidden> <actual>
    if [ "$2" != "$3" ]; then ok "$1"; else bad "$1" "must not be '$2', but it is"; fi
}

# Resolve inside a clean bash with a controlled environment and print one
# variable. env -i so no part of the caller's environment leaks in.
resolve() { # resolve <var to print> [NAME=VALUE ...]
    local want="$1"; shift
    env -i PATH="$PATH" "$@" bash -c '
        . "'"$LIB"'"
        xdg_session_paths_resolve
        eval "printf %s \"\$$1\""
    ' _ "$want"
}

REAL_HOME="$(getent passwd "$(id -u)" | cut -d: -f6)"

echo "xdg-session-paths, version $(sed -n 's/^XDG_SESSION_PATHS_VERSION=//p' "$LIB")"
echo

# --- the real home is found without trusting $HOME ---------------------------
echo "the real home:"
check_eq "found from the passwd database when HOME is unset" \
    "$REAL_HOME" "$(resolve XDGS_HOME)"
check_eq "found even when HOME points at a sandbox" \
    "$REAL_HOME" "$(resolve XDGS_HOME HOME=/tmp/agent-sandbox-that-does-not-exist)"
echo

# --- the agent sandbox must never be chosen ----------------------------------
# This is the JAN-78 failure in its exact shape: an agent run exports both
# HOME and XDG_CONFIG_HOME into a throwaway /tmp tree. Anything derived from
# those is deleted when the run ends, so neither may appear in a destination.
echo "an agent sandbox environment:"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/xdgs-sandbox.XXXXXX")"
mkdir -p "$SANDBOX/config" "$SANDBOX/data"
sandbox_env=(HOME="$SANDBOX"
             XDG_CONFIG_HOME="$SANDBOX/config"
             XDG_DATA_HOME="$SANDBOX/data")

check_eq "XDGS_HOME ignores the sandbox HOME" \
    "$REAL_HOME" "$(resolve XDGS_HOME "${sandbox_env[@]}")"
for var in XDGS_CONFIG_HOME XDGS_DATA_HOME XDGS_SYSTEMD_USER_DIR XDGS_BIN_DIR; do
    value="$(resolve "$var" "${sandbox_env[@]}")"
    case "$value" in
        "$SANDBOX"*) bad "$var is outside the sandbox" "got '$value', which is inside $SANDBOX" ;;
        "$REAL_HOME"/*) ok "$var is under the real home ($value)" ;;
        *) bad "$var is under the real home" "got '$value'" ;;
    esac
done
rm -rf "$SANDBOX"
echo

# --- negative control: the behaviour this library replaces -------------------
# If the old rule ("$HOME/.config", or "${XDG_CONFIG_HOME:-$HOME/.config}")
# gave the same answer as the resolver, these tests would be worthless. Run
# both rules against the sandbox environment and assert they DISAGREE.
echo "negative control — the rules this library replaces:"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/xdgs-sandbox.XXXXXX")"
old_hardcoded="$(env -i PATH="$PATH" HOME="$SANDBOX" bash -c 'printf %s "$HOME/.config"')"
old_honoured="$(env -i PATH="$PATH" HOME="$SANDBOX" XDG_CONFIG_HOME="$SANDBOX/config" \
    bash -c 'printf %s "${XDG_CONFIG_HOME:-$HOME/.config}"')"
resolved="$(resolve XDGS_CONFIG_HOME HOME="$SANDBOX" XDG_CONFIG_HOME="$SANDBOX/config")"
check_ne 'the old "$HOME/.config" rule is caught'                 "$old_hardcoded" "$resolved"
check_ne 'the old "${XDG_CONFIG_HOME:-...}" rule is also caught'  "$old_honoured"  "$resolved"
rm -rf "$SANDBOX"
echo

# --- an unusable value in the environment is rejected, not propagated -------
echo "unusable values:"
check_ne "a config root outside the home is not used" \
    "/etc/skel/.config" "$(resolve XDGS_CONFIG_HOME XDG_CONFIG_HOME=/etc/skel/.config)"
check_ne "a relative config root is not used" \
    ".config" "$(resolve XDGS_CONFIG_HOME XDG_CONFIG_HOME=.config)"
check_ne "the home itself is not a config root" \
    "$REAL_HOME" "$(resolve XDGS_CONFIG_HOME XDG_CONFIG_HOME="$REAL_HOME")"
echo

# --- overrides are honoured verbatim, including outside the home ------------
# --check builds a reference install into a throwaway tree, so the override
# must be taken as given even though no other input would be.
echo "explicit overrides:"
check_eq "config override" "/tmp/ref/config" \
    "$(resolve XDGS_CONFIG_HOME XDG_SESSION_PATHS_XDG_CONFIG_HOME=/tmp/ref/config)"
check_eq "data override" "/tmp/ref/share" \
    "$(resolve XDGS_DATA_HOME XDG_SESSION_PATHS_XDG_DATA_HOME=/tmp/ref/share)"
check_eq "systemd unit dir override" "/tmp/ref/units" \
    "$(resolve XDGS_SYSTEMD_USER_DIR XDG_SESSION_PATHS_SYSTEMD_USER_DIR=/tmp/ref/units)"
check_eq "bin override" "/tmp/ref/bin" \
    "$(resolve XDGS_BIN_DIR XDG_SESSION_PATHS_BIN_DIR=/tmp/ref/bin)"
check_eq "home override" "/tmp/ref" \
    "$(resolve XDGS_HOME XDG_SESSION_PATHS_HOME=/tmp/ref)"
echo

# --- config and systemd units are resolved separately -----------------------
# They are two different questions and a single variable cannot answer both:
# the user manager's unit path is fixed at login, the session's config root is
# not. On Jan's machine they genuinely differ, and that difference is the
# whole reason this is split.
echo "config root and systemd unit directory are independent:"
units="$(resolve XDGS_SYSTEMD_USER_DIR)"
config="$(resolve XDGS_CONFIG_HOME)"
check_ne "the unit directory is not just <config root>/systemd/user" \
    "$config/systemd/user" "$units"
case "$units" in
    */systemd/user) ok "the unit directory is a systemd user directory ($units)" ;;
    *) bad "the unit directory looks like a systemd user directory" "got '$units'" ;;
esac
echo

# --- migration ---------------------------------------------------------------
echo "migration:"
W="$(mktemp -d "${TMPDIR:-/tmp}/xdgs-migrate.XXXXXX")"
. "$LIB"

mkdir -p "$W/old/app"; echo keep > "$W/old/app/presets.json"
xdg_session_paths_migrate "$W/old/app" "$W/new/app" "presets" >/dev/null
check_eq "an orphaned config directory is moved" "keep" "$(cat "$W/new/app/presets.json" 2>/dev/null)"
check_eq "and the old one is gone" "absent" \
    "$([ -e "$W/old/app" ] && echo present || echo absent)"

# A stopgap symlink pointing at the old root is the thing being replaced.
mkdir -p "$W/old/sym"; echo payload > "$W/old/sym/file"
mkdir -p "$W/new"; ln -s "$W/old/sym" "$W/new/sym"
xdg_session_paths_migrate "$W/old/sym" "$W/new/sym" "config" >/dev/null
check_eq "a stopgap symlink is replaced by the real directory" "directory" \
    "$([ -L "$W/new/sym" ] && echo symlink || { [ -d "$W/new/sym" ] && echo directory || echo missing; })"
check_eq "and the payload survived" "payload" "$(cat "$W/new/sym/file" 2>/dev/null)"

# Real config already in the right place is the user's. Never clobbered.
mkdir -p "$W/old/both" "$W/new/both"
echo stale > "$W/old/both/file"; echo mine > "$W/new/both/file"
xdg_session_paths_migrate "$W/old/both" "$W/new/both" "config" >/dev/null
check_eq "existing config in the right root is not overwritten" "mine" "$(cat "$W/new/both/file")"

# A symlink pointing somewhere else entirely is the user's own arrangement.
mkdir -p "$W/old/other" "$W/elsewhere"; echo x > "$W/old/other/file"
ln -s "$W/elsewhere" "$W/new/other"
xdg_session_paths_migrate "$W/old/other" "$W/new/other" "config" >/dev/null
check_eq "an unrelated symlink is left alone" "symlink" \
    "$([ -L "$W/new/other" ] && echo symlink || echo replaced)"

xdg_session_paths_migrate "$W/old/absent" "$W/new/absent" "config" >/dev/null
check_eq "migrating a path that does not exist is a no-op" "absent" \
    "$([ -e "$W/new/absent" ] && echo present || echo absent)"
rm -rf "$W"
echo

# --- the installed service reads the directory the installer wrote to --------
# JAN-60. Resolving the install destination from the session is necessary but
# not sufficient: the bridge resolves its OWN config dir from $XDG_CONFIG_HOME
# at startup, and a service started at login does not have that variable —
# the user manager comes up before the compositor imports it. So the installer
# wrote .config-ii/openclaw-flyout and the running bridge read
# .config/openclaw-flyout, and the drawer title flags did nothing for five
# weeks. Nothing failed: there is one startup line, and it names a path.
#
# The two halves are asserted against each other here, because that is the
# property that was broken while every other test passed.
echo "the bridge service reads where the installer writes:"
W="$(mktemp -d "${TMPDIR:-/tmp}/xdgs-unit.XXXXXX")"
if OPENCLAW_FLYOUT_REFERENCE_BUILD=1 \
   XDG_SESSION_PATHS_HOME="$W" \
   XDG_SESSION_PATHS_XDG_CONFIG_HOME="$W/config" \
   XDG_SESSION_PATHS_XDG_DATA_HOME="$W/share" \
   XDG_SESSION_PATHS_SYSTEMD_USER_DIR="$W/units" \
   XDG_SESSION_PATHS_BIN_DIR="$W/bin" \
   bash "$SELF/install.sh" >"$W/log" 2>&1; then
    unit="$W/units/openclaw-ai-bridge.service"
    # Where the install actually put the config the bridge has to read.
    written="$([ -f "$W/config/openclaw-flyout/title-flags.json" ] \
        && echo "$W/config/openclaw-flyout" || echo "NOT INSTALLED")"
    # Where the installed unit tells the bridge to read it from.
    pinned="$(sed -n 's/^Environment=OPENCLAW_FLYOUT_CONFIG_DIR=//p' "$unit" 2>/dev/null)"
    check_eq "title-flags.json is installed under the resolved config root" \
        "$W/config/openclaw-flyout" "$written"
    check_eq "and the unit pins that exact directory" "$written" "$pinned"
    # The negative control, and the actual JAN-60 bug: the rule the bridge
    # falls back to when the unit does not pin anything. A login-started
    # service has no XDG_CONFIG_HOME, so this is "$HOME/.config", which is NOT
    # where the install went. Without the pin these two are the live mismatch.
    check_ne "the unpinned login-time fallback is a different directory" \
        "$W/.config/openclaw-flyout" "$pinned"
    check_eq "the pin is a single line in [Service], not [Install]" "Service" \
        "$(awk '/^\[/ { section = substr($0, 2, length($0) - 2) }
                /^Environment=OPENCLAW_FLYOUT_CONFIG_DIR=/ { print section }' "$unit" \
           2>/dev/null | paste -sd,)"
else
    bad "a reference install can be built" "$(tail -n 5 "$W/log" 2>/dev/null)"
fi
rm -rf "$W"
echo

# --- a panel left in another config root is found and cleared ----------------
# JAN-178. `qs -c openclaw-sidebar` resolves the panel under the LAUNCHING
# process's $XDG_CONFIG_HOME, falling back to $HOME/.config. So a panel left in
# a root this session does not read still loads — for a cron job, a
# `systemd --user` unit, a fresh TTY, a recovery session. One sat at
# $HOME/.config/quickshell/openclaw-sidebar for three weeks: the live panel was
# correct, so everything looking only at the resolved root stayed green, and
# re-running the installer did not clear it, because the migration declines
# (rightly) when the destination already has a panel in it.
#
# These assert the installer's end state, not its output, because the output
# said the right thing throughout the three weeks.
echo "a panel orphaned in another config root:"
W="$(mktemp -d "${TMPDIR:-/tmp}/xdgs-orphan.XXXXXX")"
H="$W/home"

# A PATH with every command the installer needs except qs, systemctl and
# hyprctl. Without those three it skips the panel kill/launch, the service
# enable and the compositor reload — so a full, non-reference install runs
# entirely inside $H and cannot reach the real session. It has to be a real
# install: a reference build skips the migration and orphan passes by design,
# and those passes are the subject of this test.
STUB="$W/path"
mkdir -p "$STUB"
for dir in $(printf '%s\n' "$PATH" | tr ':' ' '); do
    [ -d "$dir" ] || continue
    ln -s "$dir"/* "$STUB/" 2>/dev/null || true
done
rm -f "$STUB/qs" "$STUB/systemctl" "$STUB/hyprctl"

install_for_session() { # install_for_session <args...>
    env PATH="$STUB" \
        XDG_SESSION_PATHS_HOME="$H" \
        XDG_SESSION_PATHS_XDG_CONFIG_HOME="$H/.config-ii" \
        XDG_SESSION_PATHS_XDG_DATA_HOME="$H/.local/share" \
        XDG_SESSION_PATHS_SYSTEMD_USER_DIR="$H/units" \
        XDG_SESSION_PATHS_BIN_DIR="$H/.local/bin" \
        bash "$SELF/install.sh" "$@"
}

if install_for_session >"$W/install.log" 2>&1; then
    # The situation as found on 3 Dec 2026: a correct install in the session's
    # root, so migration has nothing to rescue and declines — plus a panel at
    # the unresolved default, and one at a third root no single hardcoded path
    # could name. The orphans carry user data (shortcuts.json) on purpose.
    default="$H/.config/quickshell/openclaw-sidebar"
    third="$H/.config-kde/quickshell/openclaw-sidebar"
    mkdir -p "$default" "$third"
    echo stale > "$default/shell.qml"
    echo mine  > "$default/shortcuts.json"
    echo stale > "$third/shell.qml"

    # Reported before it is cleared, in both roots — this is what stayed quiet.
    report="$(install_for_session --check 2>&1 || true)"
    for root in "$default" "$third"; do
        case "$report" in
            *"$root"*) ok "--check reports $(basename "$(dirname "$(dirname "$root")")")/..." ;;
            *) bad "--check reports $root" "not named in the report" ;;
        esac
    done

    # The negative control, and the actual JAN-178 miss: a check that knows one
    # alternative root cannot see a panel in any other one. If this said
    # "visible" the enumeration would be pointless.
    check_eq "a single \$HOME/.config rule could not have seen the third root" \
        "invisible" \
        "$(case "$third" in "$H/.config/"*) echo visible ;; *) echo invisible ;; esac)"

    if install_for_session >"$W/clear.log" 2>&1; then
        for root in "$default" "$third"; do
            check_eq "the panel at ${root#"$H/"} is cleared" "gone" \
                "$([ -e "$root" ] && echo present || echo gone)"
        done
        # Clearing must not become a way to lose the panel that works, nor the
        # user's own data in the copy it takes.
        check_eq "the panel in the session's own root survives" "installed" \
            "$([ -s "$H/.config-ii/quickshell/openclaw-sidebar/shell.qml" ] \
                && echo installed || echo MISSING)"
        check_eq "the orphan's shortcuts.json is kept in the copy" "mine" \
            "$(find "$H/.local/share/openclaw-flyout/orphans" -name shortcuts.json \
                -exec cat {} + 2>/dev/null)"
        # Copies of something the user is meant to look at, so not hidden.
        check_eq "the copies are not hidden directories" "" \
            "$(find "$H/.local/share/openclaw-flyout/orphans" -mindepth 1 -maxdepth 1 \
                -name '.*' -printf '%f\n' 2>/dev/null)"
        # And the copy must not be somewhere a stray `qs -c` would read it,
        # which rules out every quickshell config root.
        copies_in_config="$(find "$H"/.config* -name 'shell.qml*' \
            -not -path "$H/.config-ii/*" 2>/dev/null | wc -l)"
        check_eq "no copy is left behind in a config root" "0" "$copies_in_config"
    else
        bad "the installer clears the orphans" "$(tail -n 5 "$W/clear.log")"
    fi

    # A symlink is not an orphan: it resolves somewhere, and where that is the
    # live install, a stray launch gets the right panel. Removing it would be a
    # regression — it is the one arrangement that makes a default launch work.
    # Its own precondition, not the previous block's, so a failure above cannot
    # turn into a second failure here.
    rm -rf "$default"
    ln -s "$H/.config-ii/quickshell/openclaw-sidebar" "$default"
    install_for_session >"$W/symlink.log" 2>&1 || true
    check_eq "a symlink to the live panel is left alone" "symlink" \
        "$([ -L "$default" ] && echo symlink || echo removed)"
else
    bad "an install can be run for a throwaway session" \
        "$(tail -n 5 "$W/install.log" 2>/dev/null)"
fi
rm -rf "$W"
echo

# --- the vendored copies have not drifted ------------------------------------
# This file is duplicated into every repo that installs for a session, because
# they are separate repos with nothing shared between them. A comment asking
# people to keep the copies in step is not a mechanism, so this checks. Each
# sibling is skipped when it is not present — a fresh clone of one repo should
# not fail because the others are not checked out next to it.
echo "vendored copies:"
canonical="$(md5sum < "$LIB")"
checked=0
for sibling in "$SELF/../link2ctl/tools/xdg-session-paths.sh" \
               "$SELF/../hermes-flyout/tools/xdg-session-paths.sh" \
               "$SELF/../desktop-manager/scripts/xdg-session-paths.sh"; do
    [ -r "$sibling" ] || continue
    checked=$((checked + 1))
    name="$(cd "$(dirname "$sibling")/.." && basename "$(pwd)")"
    check_eq "$name's copy is identical" "$canonical" "$(md5sum < "$sibling")"
done
[ "$checked" -eq 0 ] && echo "  skip  no sibling repos checked out alongside this one"
echo

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
