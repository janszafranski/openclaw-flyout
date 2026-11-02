# OpenClaw flyout — convenience wrapper around the per-user install scripts.
# This is a user-level app (it installs into $HOME/.local and $HOME/.config,
# and enables a `systemctl --user` service), so there is no system PREFIX to
# stage into — `make install` simply runs the same install.sh a user would.

.PHONY: all install uninstall check test qml help

all: help

help:
	@echo "OpenClaw flyout"
	@echo "  make install     deploy panel + bridge + service into your \$$HOME, wire Super+O"
	@echo "  make uninstall   remove everything this installed"
	@echo "  make check       syntax + unit tests + QML load check (everything CI runs)"
	@echo "  make test        unit tests only"
	@echo "  make qml         instantiate every QML component once, fail on any warning"

install:
	./install.sh

uninstall:
	./uninstall.sh

# Everything CI runs, in increasing order of cost: syntax, then the bridge unit
# tests, then actually instantiating the panel. Each step is skipped (not failed)
# when its tool is absent, so this stays runnable on a machine without quickshell.
check:
	@command -v node >/dev/null 2>&1 && node --check bin/openclaw-ai-bridge.js && echo "bridge: OK" || echo "bridge: node not found, skipped"
	@command -v bash >/dev/null 2>&1 && bash -n install.sh && bash -n uninstall.sh && bash -n bin/openclaw-cli-chat.sh && echo "scripts: OK" || echo "scripts: bash not found, skipped"
	@$(MAKE) --no-print-directory test
	@$(MAKE) --no-print-directory qml

# The pure functions of the bridge. No fixtures, no server, no network: requiring
# the bridge is side-effect-free (see the require.main guard at its foot).
test:
	@command -v node >/dev/null 2>&1 && node --test test/ || echo "tests: node not found, skipped"

# Supersedes the old "shell.qml has no static check" note: qmllint indeed cannot
# resolve the Quickshell imports, but actually INSTANTIATING every component
# offscreen can, and that is what this does.
qml:
	@bash tools/qml-load-check.sh
