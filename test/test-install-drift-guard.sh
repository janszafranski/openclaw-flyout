#!/usr/bin/env bash
# Tests for install.sh's drift guard.
#
# The guard exists because on 30 Sep 2026 an install silently overwrote five
# weeks of live-only bridge fixes that had never been committed. It was then
# written as a hand-kept list of two files inside the guard itself, and on
# 3 Dec 2026 that list was found to be missing two of the installer's own
# payloads (JAN-181): the *rendered* systemd unit, whose redirect truncated the
# target with no copy and nothing printed, and bin/flyout-dictate, which the
# installer did not deploy at all.
#
# So the load-bearing test here is not "a hand-edit is caught". It is "EVERY
# file this installer writes is caught" — the whole installed tree is
# hand-edited and every single file has to come back in the refusal. A payload
# added outside the manifest fails this suite the day it is added, which is the
# mechanism a comment asking people to keep a list in step never was.
#
#   ./test/test-install-drift-guard.sh
set -uo pipefail

SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0
FAIL=0

ok()  { PASS=$((PASS + 1)); printf '  ok    %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1"; printf '        %s\n' "$2"; }

check_eq() { # check_eq <name> <expected> <actual>
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected '$2', got '$3'"; fi
}

check()    { # check <name> <condition result: 0 pass> <detail>
    if [ "$2" -eq 0 ]; then ok "$1"; else bad "$1" "$3"; fi
}

# Search captured output WITHOUT a pipeline. `... | grep -q needle` is a trap
# under `set -o pipefail`: grep exits at the first match and closes the pipe,
# the writer is killed by SIGPIPE, and pipefail reports that 141 as the status
# of the whole pipeline — so a line that IS present reads as absent whenever
# grep wins the race. It is load-dependent, so it shows up as a payload or two
# going randomly "unreported" on a busy machine and never on an idle one.
contains() { # contains <haystack> <needle>
    case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/drift-guard-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# Install into a throwaway tree the same way --check builds its reference: the
# session resolver is overridden so nothing here can touch the real install, and
# REFERENCE_BUILD stops it enabling services or launching panels.
install_into() { # install_into <root> [source dir] -- stdout+stderr, exit status
    local root="$1" src="${2:-$SELF}"
    env OPENCLAW_FLYOUT_REFERENCE_BUILD=1 \
        XDG_SESSION_PATHS_HOME="$root" \
        XDG_SESSION_PATHS_XDG_CONFIG_HOME="$root/config" \
        XDG_SESSION_PATHS_XDG_DATA_HOME="$root/share" \
        XDG_SESSION_PATHS_SYSTEMD_USER_DIR="$root/units" \
        XDG_SESSION_PATHS_BIN_DIR="$root/bin" \
        bash "$src/install.sh" 2>&1
}

# Everything the installer deployed. shortcuts.json and title-flags.json are
# seeded only when absent and are then the user's own file, so they are not
# payloads and are deliberately unguarded — the same exclusion --check makes.
# Backups the guard itself leaves behind are not payloads either.
installed_payloads() { # installed_payloads <root>
    [ -d "$1" ] || return 0   # an install that died before its first write
    ( cd "$1" && find . -type f \
        ! -name 'shortcuts.json' ! -name 'title-flags.json' ! -name '*.local-*' \
        | sort )
}

# A hand-edit the repo does not contain: different content, and an mtime that
# beats every source in the checkout — including install.sh's own, which drives
# the rendered payloads and may have been edited today.
hand_edit() { # hand_edit <file>
    printf '\n# local hand-edit the repo does not have\n' >> "$1"
    touch -d "@$(( $(date +%s) + 3600 ))" "$1"
}

echo "install.sh drift guard"
echo

# --- a clean tree installs, and says what it wrote ---------------------------
echo "a clean install:"
CLEAN="$WORK/clean"
out="$(install_into "$CLEAN")"; rc=$?
check_eq "succeeds" 0 "$rc"
mapfile -t PAYLOADS < <(installed_payloads "$CLEAN")
check "wrote payloads" "$([ "${#PAYLOADS[@]}" -gt 0 ]; echo $?)" "nothing was installed at all"
check "the rendered unit carries the config-dir pin" \
    "$(grep -qxF "Environment=OPENCLAW_FLYOUT_CONFIG_DIR=$CLEAN/config/openclaw-flyout" \
         "$CLEAN/units/openclaw-ai-bridge.service"; echo $?)" \
    "the unit systemd would read has no pin — see JAN-60"
check "deploys bin/flyout-dictate, which shell.qml calls by bare name" \
    "$([ -x "$CLEAN/bin/flyout-dictate" ]; echo $?)" \
    "not installed, so the mic button has nothing to run (JAN-181)"
# A second run over its own output must be completely quiet. A rendered payload
# that compared unequal to the copy it just wrote would warn on every install,
# and a guard that cries wolf every time is a guard nobody reads.
out="$(install_into "$CLEAN")"; rc=$?
check_eq "re-running over its own output succeeds" 0 "$rc"
check_eq "and reports no drift" "" "$(printf '%s\n' "$out" | grep -F 'differs from the repo')"
check_eq "and leaves no backups behind" "" "$(find "$CLEAN" -name '*.local-*')"
echo

# --- THE regression: every payload is guarded, not a hand-kept two -----------
echo "every installed payload is guarded:"
mapfile -t PAYLOADS < <(installed_payloads "$CLEAN")
for f in "${PAYLOADS[@]}"; do hand_edit "$CLEAN/${f#./}"; done
out="$(install_into "$CLEAN")"; rc=$?
check "refuses to install over them" "$([ "$rc" -ne 0 ]; echo $?)" \
    "exit was 0 — the install proceeded over hand-edited files"
unreported=()
clobbered=()
for f in "${PAYLOADS[@]}"; do
    contains "$out" "$CLEAN/${f#./}" || unreported+=("$f")
    grep -qF 'local hand-edit the repo does not have' "$CLEAN/${f#./}" || clobbered+=("$f")
    [ -e "$CLEAN/${f#./}".local-* ] || true
done
check_eq "names every one of the ${#PAYLOADS[@]} in the refusal" "" "${unreported[*]}"
check_eq "and overwrote none of them" "" "${clobbered[*]}"
check_eq "and kept a copy of every one" \
    "${#PAYLOADS[@]}" "$(find "$CLEAN" -name '*.local-*' | wc -l)"
echo

# --- the exact JAN-181 case, in its own tree ---------------------------------
# The unit is rendered per install, so before JAN-181 it had no repo file to
# compare against, was in no list, and `awk ... > "$UNIT_DIR/..."` truncated the
# target before anything could look at it.
echo "a hand-edited bridge unit (the JAN-181 case):"
UNIT="$WORK/unit"
mkdir -p "$UNIT/units"
# The real edit was 600 -> 1800, and 1800 is now the committed value, so a
# fixture hardcoding it would hand-edit the file to exactly what the repo says
# and quietly assert nothing. Take the value from the repo and change it, and
# fail loudly if that ever stops producing a difference.
REPO_TIMEOUT="$(sed -n 's/^Environment=OPENCLAW_BRIDGE_TIMEOUT=//p' \
    "$SELF/systemd/openclaw-ai-bridge.service")"
LOCAL_TIMEOUT=$((REPO_TIMEOUT + 600))
check "the fixture edit differs from the committed value" \
    "$([ "$LOCAL_TIMEOUT" != "$REPO_TIMEOUT" ] && [ -n "$REPO_TIMEOUT" ]; echo $?)" \
    "no OPENCLAW_BRIDGE_TIMEOUT in the template, so this test edits nothing"
sed "s/^Environment=OPENCLAW_BRIDGE_TIMEOUT=.*/Environment=OPENCLAW_BRIDGE_TIMEOUT=$LOCAL_TIMEOUT/" \
    "$SELF/systemd/openclaw-ai-bridge.service" > "$UNIT/units/openclaw-ai-bridge.service"
touch -d "@$(( $(date +%s) + 3600 ))" "$UNIT/units/openclaw-ai-bridge.service"
out="$(install_into "$UNIT")"; rc=$?
check "refuses" "$([ "$rc" -ne 0 ]; echo $?)" "exit was 0 — the live-only value was reverted"
check_eq "keeps the hand-edited value" \
    "Environment=OPENCLAW_BRIDGE_TIMEOUT=$LOCAL_TIMEOUT" \
    "$(grep '^Environment=OPENCLAW_BRIDGE_TIMEOUT=' "$UNIT/units/openclaw-ai-bridge.service")"
check_eq "keeps exactly one copy of it" 1 "$(find "$UNIT/units" -name '*.local-*' | wc -l)"
# No half-install: the refusal has to come before the first write, or the next
# payload in the list is already gone by the time the guard speaks up.
check_eq "writes no other payload first" \
    "./units/openclaw-ai-bridge.service" "$(installed_payloads "$UNIT")"
echo

# --- an older differing file is documented behaviour, not a refusal ----------
# Only a target that looks NEWER than its source is a probable uncommitted
# hand-edit. An older one is a stale install, which is the thing install.sh is
# for — but a copy is still kept, because "stale" is a guess too.
echo "an installed file that differs but is older:"
OLD="$WORK/old"
install_into "$OLD" >/dev/null
printf '# stale\n' > "$OLD/bin/openclaw-cli-chat.sh"
touch -d '2020-01-01' "$OLD/bin/openclaw-cli-chat.sh"
out="$(install_into "$OLD")"; rc=$?
check_eq "installs over it" 0 "$rc"
check "with the repo version" \
    "$(cmp -s "$SELF/bin/openclaw-cli-chat.sh" "$OLD/bin/openclaw-cli-chat.sh"; echo $?)" \
    "the deployed file is not the one in the checkout"
check_eq "after keeping a copy" "# stale" "$(cat "$OLD"/bin/openclaw-cli-chat.sh.local-*)"
echo

# --- FORCE is an override, never a bypass of the backup ----------------------
echo "OPENCLAW_FLYOUT_FORCE=1:"
FORCED="$WORK/forced"
mkdir -p "$FORCED/units"
printf '# hand-edited\n' > "$FORCED/units/openclaw-ai-bridge.service"
touch -d "@$(( $(date +%s) + 3600 ))" "$FORCED/units/openclaw-ai-bridge.service"
rc=0; OPENCLAW_FLYOUT_FORCE=1 install_into "$FORCED" >/dev/null || rc=$?
check_eq "installs anyway" 0 "$rc"
check_eq "and still leaves the copy behind" \
    "# hand-edited" "$(cat "$FORCED"/units/openclaw-ai-bridge.service.local-*)"
echo

# --- the pin is verified on the render, before anything is written -----------
# A template whose [Service] header moved would render a unit with no pin and no
# error. Checking the render rather than the installed file means a broken
# template cannot leave a half-written unit at the destination either.
echo "a template with no [Service] section:"
BROKEN="$WORK/broken-src"
cp -r "$SELF" "$BROKEN"
rm -rf "$BROKEN/.git"
sed -i 's/^\[Service\]$/[Srevice]/' "$BROKEN/systemd/openclaw-ai-bridge.service"
BROKEN_ROOT="$WORK/broken"
out="$(install_into "$BROKEN_ROOT" "$BROKEN")"; rc=$?
check "fails" "$([ "$rc" -ne 0 ]; echo $?)" "exit was 0 — an unpinned unit was installed"
check "saying the pin could not be inserted" \
    "$(contains "$out" 'could not pin OPENCLAW_FLYOUT_CONFIG_DIR'; echo $?)" \
    "it failed for some other reason: $out"
check_eq "and installs nothing at all" "" "$(installed_payloads "$BROKEN_ROOT")"
echo

# --- uninstall.sh removes what install.sh deploys ----------------------------
# Two hand-kept lists that have to agree. flyout-dictate was missing from both
# for three months, so an uninstall left it on PATH.
echo "uninstall.sh covers install.sh's bin payloads:"
missing=()
for f in "$CLEAN"/bin/*; do
    case "$f" in *.local-*) continue ;; esac
    grep -qF "\$XDGS_BIN_DIR/$(basename "$f")" "$SELF/uninstall.sh" || missing+=("$(basename "$f")")
done
check_eq "every deployed bin/ file is in its rm list" "" "${missing[*]}"
echo

printf '%s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
