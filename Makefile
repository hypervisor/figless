# figless
#
# A thin wrapper around scripts/. Every target here is idempotent, so the
# first install and every reinstall after a pull are the same command:
#
#     make install
#
# `make help` lists the rest.

SHELL := /bin/bash
.DEFAULT_GOAL := help

APP := out/Figless.app
CLI := $(APP)/Contents/Helpers/figless

# The CLI lives inside the app bundle, so these targets work whether or not
# ~/.local/bin is on PATH.
define require_cli
test -x $(CLI) || { echo "figless is not built. Run: make build" >&2; exit 1; }
endef

.PHONY: help install install-app autostart build host specs cert update test test-shell test-visual \
        test-all harness preview doctor status restart uninstall clean distclean

help:
	@echo 'figless — make <target>'
	@echo
	@grep -hE '^[a-z][a-z-]*:.*## ' $(MAKEFILE_LIST) \
	  | awk 'BEGIN { FS = ":.*## " } { printf "  %-12s %s\n", $$1, $$2 }'
	@echo

# --- install ----------------------------------------------------------------

install: cert ## build and install everything; also how you update after a pull
	bash scripts/install-dev.sh

# The bundle is self-contained — CLI, specs, shell integration — so once it is
# out of out/ nothing at runtime looks at the checkout again.
install-app: cert ## install into ~/Applications, so the checkout is build-only
	bash scripts/install-dev.sh --to-applications

autostart: ## start figless at login (`figless autostart off` undoes it)
	@$(require_cli)
	@$(CLI) autostart on

# install-dev.sh rebuilds, re-links and restarts, and leaves .zshrc alone when
# the block is already there. There is nothing for a separate update path to do.
update: install ## same as install

uninstall: ## remove the integration, the CLI link and the app
	@$(require_cli)
	@$(CLI) uninstall

# --- build ------------------------------------------------------------------

build: ## build Figless.app into out/
	bash scripts/build.sh

host: ## rebuild only the Swift host — the fast loop
	bash scripts/build.sh --skip-ui --skip-specs

specs: ## rebuild the completion specs from upstream
	bash scripts/update-specs.sh --latest

cert: ## create the local signing certificate; keeps the Accessibility grant
	bash scripts/make-signing-cert.sh

# --- tests ------------------------------------------------------------------

test: ## popup, parser, app and CLI unit tests
	pnpm vitest run
	bash scripts/test-host.sh

test-shell: ## the zsh integration, under a real pseudoterminal
	pnpm run test:shell

test-visual: ## popup screenshot regressions
	pnpm run test:visual

test-all: test test-shell test-visual ## every suite

# --- working on it ----------------------------------------------------------

harness: ## serve the popup at 127.0.0.1:3124, with no app or terminal
	pnpm run harness

preview: ## open the popup with sample data, inside the app
	@$(require_cli)
	@$(CLI) preview

doctor: ## full diagnostic, with what to do about each problem
	@$(require_cli)
	@$(CLI) doctor

status: ## short summary of how figless is doing
	@$(require_cli)
	@$(CLI) status

restart: ## restart the background app
	@$(require_cli)
	@$(CLI) restart

# --- cleaning ---------------------------------------------------------------

# dist/ holds the compiled spec collection, which needs node and the network to
# rebuild. It is deliberately left alone here; `distclean` is where it goes.
clean: ## remove build output, keeping the compiled specs
	rm -rf out host/.build packages/*/dist proto/dist

distclean: clean ## also remove the compiled specs and the upstream clone
	rm -rf dist .upstream
