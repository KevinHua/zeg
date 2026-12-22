# ──────────────────────────────────────────────────────────────────────────────
# Makefile for zeg — a Zellij-compatible terminal multiplexer in Zig
# ──────────────────────────────────────────────────────────────────────────────

ZIG       ?= zig
DIST_DIR  ?= dist

# Version reported by the installer; read from the source of truth so it matches
# the binary that was just built.
VERSION := $(shell sed -n 's/^pub const VERSION: \[\]const u8 = "\(.*\)";/\1/p' \
	src/utils/consts.zig | head -n 1)

# Release repository baked into dist/zeg-install.sh by `make installer`
# (OWNER/REPO). Empty means the installer requires --repo/--base-url; local
# installs never need it.
REPO      ?=

# Extra arguments forwarded to the installer by `install`/`install-dist`,
# e.g. INSTALL_ARGS="--user --with-share" or "--dry-run".
INSTALL_ARGS ?=

# Where `make deploy` publishes `dist/site` (the tree `https://zeg.joey.net.cn/`
# serves). Empty DEPLOY_HOST means this machine: the files land directly in
# DEPLOY_ROOT, which is the hostPath mounted read-only into the portal pod
# (`/srv/releases` inside zegsupa's nginx). Everything publishable lives in
# `$(DEPLOY_ROOT)/releases/` — archives, `latest.txt`, `SHA256SUMS` *and*
# `install.sh` (served as `/install.sh`). Set DEPLOY_HOST=user@node to publish
# over ssh instead.
DEPLOY_HOST ?=
DEPLOY_ROOT ?= /data/zeg
SITE_URL    ?= https://zeg.joey.net.cn

# Cross-compilation targets for distribution builds.
# Each entry is a Zig target triple.
DIST_TARGETS := \
	aarch64-macos \
	x86_64-macos \
	x86_64-linux-gnu \
	aarch64-linux-gnu \
	x86_64-linux-musl \
	aarch64-linux-musl

.PHONY: all build release install install-dist test clean dist packages installer installers deploy help \
	lib-ignore lib-bump lib-pull lib-ensure github-sync

all: build

## build       — Debug build (native host)
build: | lib-ensure
	$(ZIG) build

## release     — ReleaseSmall build (native host)
release: | lib-ensure
	$(ZIG) build -Doptimize=ReleaseSmall

## install     — Release build, then install that binary on this machine
# Installs the binary produced here (zig-out/bin/zeg), so nothing is downloaded
# and a stale dist/ archive can never be picked up by accident.
# Extra arguments are forwarded to the installer, e.g.
#   make install INSTALL_ARGS="--dry-run"
#   make install INSTALL_ARGS="--user --with-share"
install: release
	sh packaging/install.sh --local-dir zig-out --version $(VERSION) $(INSTALL_ARGS)

## install-dist — Rebuild all archives, then install from $(DIST_DIR)
# Same packages `make packages` publishes, verified against SHA256SUMS, so the
# installed binary is the one that ships. Slower: it cross-compiles every target.
install-dist: packages
	ZEG_PUBLISH_HINTS=0 ZEG_DEFAULT_REPO=$(REPO) sh packaging/make-installer.sh
	sh $(DIST_DIR)/zeg-install.sh --base-url $(abspath $(DIST_DIR)) \
		--version $(VERSION) $(INSTALL_ARGS)

## test        — Run all tests
test: | lib-ensure
	$(ZIG) build test

## help        — Show this help
help:
	@printf "Usage: make <target>\n\n"
	@printf "Targets:\n"
	@awk -F'## ' '/^## /{printf "  %-12s %s\n", $$2, $$3}' $(MAKEFILE_LIST)
	@echo ""
	@echo "Dist targets:"
	@for t in $(DIST_TARGETS); do printf "  dist/%-30s (%s)\n" "$$t/.done" "$$t"; done
	@echo "  dist                   all of the above"
	@echo ""
	@echo "Zig versions: 0.17.0 (default \`zig\`) and 0.17.1 are both supported."
	@echo "Pick the compiler on the command line, e.g. make build ZIG=zig-0.17.1"

## clean       — Remove all build artifacts
clean:
	rm -rf zig-out .zig-cache $(DIST_DIR)

# ── web-gateway static library submodule ────────────────────────────────────
#
# `zeg-web-gateway-lib` holds prebuilt `libzeg_web_gateway.a` archives (they are
# binaries, so they must not creep into this repository's history on every
# `git add -A`). `.gitmodules` already marks it `ignore = all`, which keeps it
# out of `git status`/`git diff`; `assume-unchanged` additionally keeps
# `git add -A` / `git commit -a` from staging a moved pointer. See AGENTS.md in
# the superproject.

## lib-ignore  — stop git add -A / commit -a from staging the .a submodule
lib-ignore:
	git update-index --assume-unchanged zeg-web-gateway-lib

## lib-bump    — stage a new zeg-web-gateway-lib pointer, then re-ignore it
lib-bump:
	git update-index --no-assume-unchanged zeg-web-gateway-lib
	git add zeg-web-gateway-lib
	git update-index --assume-unchanged zeg-web-gateway-lib
	@echo "staged: $$(git rev-parse --short :zeg-web-gateway-lib) (commit it explicitly)"

## lib-pull    — fetch/refresh the zeg-web-gateway-lib submodule (the .a archives)
# The archives are what `build.zig` links; a clone that skipped `--recurse-submodules`
# has an empty directory and the build stops with "no archive for <zig>". This
# checks out the commit `zeg` records (reproducible; `LIB_LATEST=1` follows the
# lib's own default branch instead), then reports which Zig versions are
# available, so a version mismatch is visible before `zig build`.
lib-pull:
	git submodule update --init $(if $(LIB_LATEST),--remote,) --checkout zeg-web-gateway-lib
	@printf 'lib at %s\n' "$$(git -C zeg-web-gateway-lib log -1 --format='%h %s')"
	@printf 'compiler: Zig %s\n' "$$($(ZIG) version 2>/dev/null || echo 'not found')"
	@for d in zeg-web-gateway-lib/vendor/*/; do \
		[ -d "$$d" ] || continue; \
		printf '  available: %s (%s targets)\n' "$$(basename "$$d")" "$$(ls -1 "$$d" | wc -l | tr -d ' ')"; \
	done
	@test -d "zeg-web-gateway-lib/vendor/$$($(ZIG) version 2>/dev/null)/x86_64-linux-gnu" \
		|| echo "note: no archives for this exact Zig version; build.zig falls back to the same minor (see AGENTS.md)"

# lib-ensure — internal; pull the archive submodule only when it is missing
# (no `##` help line on purpose: this is a dependency, not a user target)
# `build`, `release`, `test`, `dist` and `packages` depend on this, so a clone
# that skipped `--recurse-submodules` builds with a plain `make build` instead of
# stopping at build.zig's "missing prebuilt web gateway archive".
# Why not a plain `lib-pull` dependency: that would run a git round-trip (and,
# with LIB_LATEST=1, a fetch) plus its multi-line report on *every* build, and
# would hard-fail in a non-git source tree. Here a populated checkout is a silent
# no-op; only an empty `zeg-web-gateway-lib/vendor` triggers `lib-pull`, which is
# serialized with a mkdir lock so `make -j dist` pulls exactly once.
lib-ensure:
	@vendor=zeg-web-gateway-lib/vendor; \
	if [ -n "$$(ls -A "$$vendor" 2>/dev/null)" ]; then exit 0; fi; \
	if [ ! -e .git ]; then \
		echo "warning: $$vendor is empty and this is not a git checkout; the build will fail" >&2; \
		echo "         see README Build: the gateway archive comes from zeg-web-gateway-lib" >&2; \
		exit 0; \
	fi; \
	lock=.zig-cache/lib-ensure.lock; \
	mkdir -p .zig-cache; \
	n=0; \
	while ! mkdir "$$lock" 2>/dev/null; do \
		sleep 1; n=$$((n + 1)); \
		if [ "$$n" -ge 600 ]; then echo "error: timed out waiting for $$lock" >&2; exit 1; fi; \
	done; \
	trap 'rmdir "$$lock" 2>/dev/null' EXIT; \
	if [ -n "$$(ls -A "$$vendor" 2>/dev/null)" ]; then exit 0; fi; \
	echo "==> $$vendor is empty: fetching the prebuilt gateway archive (make lib-pull)"; \
	$(MAKE) --no-print-directory lib-pull

# ── Public mirror (one entry point) ─────────────────────────────────────────
#
# https://github.com/KevinHua/zeg never receives this repository's history:
# `public` is a parentless snapshot branch refreshed from `main`, one commit per
# run. `zeg-web-gateway-lib` is published with its full history because the
# snapshot's gitlink names a commit that must exist upstream. Plumbing only, so
# the working tree and the current branch are never touched.
#
# Only the common action lives here. Rewriting the published history and
# installing the pre-push hook are release chores: run them from the repository
# root (`make github-reset`, `make github-hook`), which call
# `tools/github-sync.sh {reset,hook}` directly. See docs/github-publish.md.

## github-sync — push zeg-web-gateway-lib + the `public` snapshot to GitHub
github-sync:
	sh tools/github-sync.sh sync

# ── Distribution builds ──────────────────────────────────────────────────────

# Template: one compile + install per target triple.
# Uses --prefix to install directly into $(DIST_DIR)/<target>/, which receives
# the release executable, all WASM plugins, the web page and the frp/service
# deployment templates.
define dist-rule

$(DIST_DIR)/$(1)/.done: | lib-ensure
	mkdir -p $(DIST_DIR)/$(1)
	cd $(CURDIR) && $(ZIG) build install \
		-Doptimize=ReleaseSmall \
		-Dtarget=$(1) \
		--prefix $(CURDIR)/$(DIST_DIR)/$(1)
	touch $$@

endef

$(foreach t,$(DIST_TARGETS),$(eval $(call dist-rule,$(t))))

## dist        — Cross-compile release for macOS (arm64, x64) and Linux (x64, arm64; glibc + musl)
dist: $(addsuffix /.done,$(addprefix $(DIST_DIR)/,$(DIST_TARGETS)))
	@echo "─────────────────────────────────────────────"
	@printf "%-32s %s\n" "Build" "Size"
	@echo "─────────────────────────────────────────────"
	@for d in $(DIST_DIR)/*/bin/zeg; do \
		if [ -f "$$d" ]; then \
			dir=$$(dirname $$(dirname $$d)); \
			name="$${dir#$(DIST_DIR)/}"; \
			sz=$$(du -sh "$$d" 2>/dev/null | cut -f1); \
			printf "%-32s %s\n" "$$name" "$$sz"; \
		fi; \
	done
	@echo "─────────────────────────────────────────────"

## packages    — Build distributable .tar.gz archives for all dist targets
# Force a fresh cross-build: `.done` markers are otherwise never invalidated
# when sources change, which would package stale binaries.
packages: | lib-ensure
	rm -f $(addsuffix /.done,$(addprefix $(DIST_DIR)/,$(DIST_TARGETS)))
	$(MAKE) dist
	sh packaging/make-release.sh

## installer   — Build the small universal installer (downloads the right archive)
# REPO=OWNER/REPO bakes a default release repository into the script.
installer:
	ZEG_DEFAULT_REPO=$(REPO) sh packaging/make-installer.sh

## installers  — Build the universal installer + per-platform self-extractors
installers: packages
	ZEG_DEFAULT_REPO=$(REPO) sh packaging/make-installer.sh
	sh packaging/make-self-extract.sh

## deploy      — Publish archives + installers to the portal
# Runs `installers` first (archives, the universal `dist/zeg-install.sh` and the
# per-platform self-extractors) and publishes what `https://zeg.joey.net.cn/`
# serves:
#   <site>/releases/  -> $(DEPLOY_ROOT)/releases/   (latest.txt, SHA256SUMS,
#                        archives, zeg-<v>-<os>-<arch>[-gnu]-install.sh,
#                        self-extract-SHA256SUMS)
#   <site>/install.sh -> $(DEPLOY_ROOT)/releases/install.sh  (`curl … | sh`,
#                        served by the portal as `/install.sh`)
# `dist/zeg-install.sh` is *not* published: `packaging/install.sh` already
# defaults to `latest` and the same DEFAULT_BASE_URL, so the generated file is
# byte identical to /install.sh on this deployment (`make installer` exists for
# forks that bake a different repo/feed).
# Installer artefacts are staged inside the site tree first, so the single
# `rsync --delete` publishes them together with the archives.
#
# Layout contract with the k3s portal (its hostPaths, see
# `../k3s/zegsupa/zegsupa.yaml`):
#
#   $(DEPLOY_ROOT)              = /data/zeg              (parent, NOT releases/)
#   $(DEPLOY_ROOT)/releases/    -> /srv/releases          archives, latest.txt,
#                                    SHA256SUMS, install.sh (= /install.sh)
#
# So publishing goes to `/data/zeg/releases/`; pointing DEPLOY_ROOT at
# `/data/zeg` is what makes the feed appear under `/releases/` on the site.
# DEPLOY_HOST is empty by default, i.e. this machine (`/data/zeg`, owned by the
# k3s hostPath); use DEPLOY_HOST=user@node for a remote node.
# The one-liner `install.sh` is staged *inside* `releases/` before the single
# `rsync --delete`, so the feed is published atomically and the portal serves it
# as `/install.sh` (nginx alias -> releases/install.sh).
#
# The recipe is one shell invocation on purpose: keep every line ending in a
# backslash and never put a bare `#` comment inside it — a comment line ends the
# continuation and the remainder would run in a fresh shell without `site`/`dest`.
# After rsync it verifies the two files the portal serves actually landed.
deploy: installers
	@set -eu; \
	site="$(DIST_DIR)/site"; \
	[ -f "$$site/install.sh" ] || { echo "error: $$site/install.sh missing" >&2; exit 1; }; \
	case "$(DEPLOY_ROOT)" in \
		*/releases|*/releases/) \
			echo "error: DEPLOY_ROOT must be the parent of releases/, but it is '$(DEPLOY_ROOT)'" >&2; \
			echo "       use DEPLOY_ROOT=/data/zeg (publishes /data/zeg/releases/)" >&2; \
			exit 1 ;; \
	esac; \
	cp $(DIST_DIR)/zeg-*-install.sh "$$site/releases/"; \
	cp "$(DIST_DIR)/self-extract-SHA256SUMS" "$$site/releases/"; \
	cp "$$site/install.sh" "$$site/releases/install.sh"; \
	case "$(DEPLOY_HOST)" in \
		""|localhost|127.0.0.1) \
			echo "==> publishing $$site -> $(DEPLOY_ROOT) (this machine)"; \
			mkdir -p "$(DEPLOY_ROOT)/releases"; \
			dest="$(DEPLOY_ROOT)" ;; \
		*) \
			echo "==> publishing $$site -> $(DEPLOY_HOST):$(DEPLOY_ROOT) (ssh)"; \
			ssh -n "$(DEPLOY_HOST)" "mkdir -p '$(DEPLOY_ROOT)/releases'"; \
			dest="$(DEPLOY_HOST):$(DEPLOY_ROOT)" ;; \
	esac; \
	rsync -av --delete "$$site/releases/" "$$dest/releases/"; \
	case "$(DEPLOY_HOST)" in \
		""|localhost|127.0.0.1) \
			for f in latest.txt install.sh; do \
				[ -s "$(DEPLOY_ROOT)/releases/$$f" ] || { \
					echo "error: $(DEPLOY_ROOT)/releases/$$f missing after publish" >&2; \
					exit 1; }; \
			done ;; \
		*) \
			ssh -n "$(DEPLOY_HOST)" "set -e; for f in latest.txt install.sh; do test -s '$(DEPLOY_ROOT)/releases/'\$$f || { echo \"error: $(DEPLOY_ROOT)/releases/\$$f missing after publish\" >&2; exit 1; }; done" ;; \
	esac; \
	echo; \
	echo "published $$site (version $(VERSION)) -> $$dest"; \
	echo "verify:"; \
	echo "  curl -fsSL $(SITE_URL)/releases/latest.txt"; \
	echo "  curl -fsSL $(SITE_URL)/install.sh | sh -s -- --dry-run"; \
	echo "  curl -fsSIL $(SITE_URL)/releases/zeg-$(VERSION)-linux-x86_64-install.sh | head -1"
