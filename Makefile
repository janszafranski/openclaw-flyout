# OpenClaw flyout — convenience wrapper around the per-user install scripts.
# This is a user-level app (it installs into the session's config root and
# $HOME/.local, and enables a `systemctl --user` service), so there is no
# system PREFIX to stage into — `make install` simply runs the same install.sh
# a user would. `make where` prints the destinations it resolved and why.

.PHONY: all install uninstall where verify check help

all: help

help:
	@echo "OpenClaw flyout"
	@echo "  make install     deploy panel + bridge + service, wire autostart"
	@echo "  make uninstall   remove everything this installed"
	@echo "  make where       print the destinations and where each came from"
	@echo "  make verify      is the install this code, and where your session looks?"
	@echo "  make check       syntax-check the bridge + scripts, run the unit tests"

install:
	./install.sh

uninstall:
	./uninstall.sh

where:
	./install.sh --where

verify:
	./install.sh --check

# Best-effort static checks — skipped silently if the tool isn't present.
check:
	@command -v node >/dev/null 2>&1 && node --check bin/openclaw-ai-bridge.js && echo "bridge: OK" || echo "bridge: node not found, skipped"
	@command -v bash >/dev/null 2>&1 && bash -n install.sh && bash -n uninstall.sh && bash -n bin/openclaw-cli-chat.sh && echo "scripts: OK" || echo "scripts: bash not found, skipped"
	@./test/test-xdg-session-paths.sh
	@./test/test-install-drift-guard.sh
	@command -v node >/dev/null 2>&1 && node --test test/ || echo "tests: node not found, skipped"
# shell.qml has no static check: qmllint can't resolve the Quickshell imports and
# exits non-zero on a perfectly good file, and `qs` has no parse-only mode. The
# panel logic worth testing is mirrored into test/ instead.
