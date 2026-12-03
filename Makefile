# OpenClaw flyout — convenience wrapper around the per-user install scripts.
# This is a user-level app (it installs into the session's config root and
# $HOME/.local, and enables a `systemctl --user` service), so there is no
# system PREFIX to stage into — `make install` simply runs the same install.sh
# a user would. `make where` prints the destinations it resolved and why.

.PHONY: all install uninstall where verify check test qml help

all: help

help:
	@echo "OpenClaw flyout"
	@echo "  make install     deploy panel + bridge + service, wire autostart"
	@echo "  make uninstall   remove everything this installed"
	@echo "  make where       print the destinations and where each came from"
	@echo "  make verify      is the install this code, and where your session looks?"
	@echo "  make check       syntax + unit tests + QML load check (everything CI runs)"
	@echo "  make test        unit tests only"
	@echo "  make qml         instantiate every QML component once, fail on any warning"

install:
	./install.sh

uninstall:
	./uninstall.sh

where:
	./install.sh --where

verify:
	./install.sh --check

# Everything CI runs, in increasing order of cost: syntax, then the path
# resolution tests, then the bridge unit tests, then actually instantiating the
# panel. Each step is skipped (not failed) when its tool is absent, so this
# stays runnable on a machine without quickshell.
#
# Note the `if command -v` shape rather than `cmd && step || echo skipped`:
# that older form routes a REAL failure into the skip message and exits 0, so a
# broken bridge or a failing suite reads as "tool not found, skipped" and CI
# goes green on nothing. A missing tool is a skip; a present tool that says no
# is a failure.
check:
	@if command -v node >/dev/null 2>&1; then node --check bin/openclaw-ai-bridge.js && echo "bridge: OK"; else echo "bridge: node not found, skipped"; fi
	@if command -v bash >/dev/null 2>&1; then bash -n install.sh && bash -n uninstall.sh && bash -n bin/openclaw-cli-chat.sh && echo "scripts: OK"; else echo "scripts: bash not found, skipped"; fi
	@./test/test-xdg-session-paths.sh
	@$(MAKE) --no-print-directory test
	@$(MAKE) --no-print-directory qml

# The pure functions of the bridge. No fixtures, no server, no network: requiring
# the bridge is side-effect-free (see the require.main guard at its foot).
#
# The files are listed by glob, not as `node --test test/`: a bare directory
# argument is only expanded by newer Node (it works on v26, and on the v22 that
# CI installs it is loaded as a module and throws MODULE_NOT_FOUND).
test:
	@if command -v node >/dev/null 2>&1; then node --test test/*.test.js; else echo "tests: node not found, skipped"; fi

# Supersedes the old "shell.qml has no static check" note: qmllint indeed cannot
# resolve the Quickshell imports, but actually INSTANTIATING every component
# offscreen can, and that is what this does.
qml:
	@bash tools/qml-load-check.sh
