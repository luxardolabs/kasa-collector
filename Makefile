# =============================================================================
# kasa-collector — fleet build/deploy Makefile
# Source of truth for the version is the VERSION file at the repo root.
# Compose never builds; the Makefile builds the image + pushes it to the registry,
# and the dev/prod stacks pull it. Mirrors the bb-boutique fleet standard, trimmed
# for a single-service collector (host networking, no db/redis/nginx/css).
# =============================================================================

VERSION := $(shell cat VERSION 2>/dev/null || git -c safe.directory=$(CURDIR) describe --tags --always 2>/dev/null || echo "0.0.0-dev")
TIMESTAMP := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)

# The private-registry host is kept OUT of this public tree — set it in an untracked
# Makefile.local (see Makefile.local.example). Included FIRST so its values win over the
# empty defaults below. Without it, the local/e2e stacks still build; only the targets
# that pull from the private registry (dev-deploy / release / prod / lint / arch / audit)
# need it. Lint/type/test are decoupled from :dev per FLEET-BUILD-DEPLOY-STANDARD — ruff AND
# mypy are mount-only luxlint (the repo installs nothing), pytest is a lock-keyed image.
-include Makefile.local

# Registry / images. REGISTRY comes from Makefile.local or the CLI; empty by default so no
# internal hostname is committed. Every tag (`:sha-<commit>`, `:$(VERSION)`, the `:dev` alias, the
# bare `:test` suite image) is composed by luxarch's image block below, from these settings.
REGISTRY ?=
IMAGE_NAME := luxardolabs/kasa-collector
# The released image is public too: `make release-public` copies the released, rescanned digest
# to GHCR (the fleet's external registry, not Docker Hub).
PUBLIC_REGISTRY ?= ghcr.io
# The public `:latest` moves with each release (owner's call): users pull it, so `release-public`
# moves it to the released digest too, and only when VERSION is origin's newest release.
PUBLIC_LATEST := 1
# The dev stack runs on the fleet's dev host, an ssh alias every coding machine resolves, so no
# internal host name is committed (FLEET-BUILD-DEPLOY-STANDARD, "The dev host"). `dev-pin` and
# `smoke` reach its docker over ssh, and so do the dev-* targets below. It is on the same LAN as
# the plugs, so the host-networked collector's discovery broadcast reaches them from there.
DEV_HOST := devhost
# LOCAL verification images for the hardware-free stacks, on this checkout's own TEST_TAG (the
# build core's, exported to compose), so two checkouts never run each other's. BARE on purpose, so they cannot be
# pushed by accident or mistaken for a deployable, and a clean clone needs no registry. The
# e2e image (the `production` stage) has its own `<repo>-<role>` name, so it never shares
# a tag with the image block's TEST_IMAGE (the `test` stage `make test` builds).
E2E_IMAGE  = kasa-collector-e2e:$(TEST_TAG)
FAKE_IMAGE = kasa-collector-fake:$(TEST_TAG)

# Architecture guard (luxarch) — pinned; pulled via LUXARCH_REGISTRY (Makefile.local).
# Bump LUXARCH_VERSION when adopting new rules. Unset host → `make arch` skips gracefully.
LUXARCH_REGISTRY ?=
LUXARCH_VERSION  := 0.393.0
LUXARCH_IMAGE    ?= $(LUXARCH_REGISTRY)/luxardolabs/luxarch:$(LUXARCH_VERSION)

# Code-style + type guard (luxlint) — pinned; pulled via LUXLINT_REGISTRY (Makefile.local),
# same out-of-tree pattern as luxarch. Unset host → make lint/format skip gracefully.
LUXLINT_REGISTRY ?=
LUXLINT_VERSION  := 0.91.0
LUXLINT_IMAGE    ?= $(LUXLINT_REGISTRY)/luxardolabs/luxlint:$(LUXLINT_VERSION)
# The luxlint ref the emitted gitleaks and test blocks read. Without the fleet registry it is the
# same pinned version from the local image store, never an unversioned build.
LUXLINT = $(if $(LUXLINT_REGISTRY),$(LUXLINT_IMAGE),luxlint:$(LUXLINT_VERSION))

# Dependency-vulnerability guard (luxaudit) — pinned; pulled via LUXAUDIT_REGISTRY (Makefile.local).
# Scans poetry.lock against the live OSV+PyPA feed. Unset host → `make audit` skips gracefully.
LUXAUDIT_REGISTRY ?=
LUXAUDIT_VERSION  := 0.25.0
LUXAUDIT_IMAGE    ?= $(LUXAUDIT_REGISTRY)/luxardolabs/luxaudit:$(LUXAUDIT_VERSION)
# The public image runs on other people's hardware (Raspberry Pis included), so every published
# build is multi-arch: the image block builds the candidate once per platform and scans each.
PLATFORMS ?= linux/amd64,linux/arm64

# Recursive (`=`): COMMIT is the image block's, defined below this line.
BUILD_ARGS = --build-arg BUILD_VERSION=$(VERSION) \
              --build-arg BUILD_TIMESTAMP=$(TIMESTAMP) \
              --build-arg BUILD_COMMIT=$(COMMIT)

# ANSI colors for `make help`
BLUE := \033[0;34m
GREEN := \033[0;32m
YELLOW := \033[0;33m
CYAN := \033[0;36m
NC := \033[0m
BOLD := \033[1m

# Poetry-in-docker — the build hosts carry no host poetry. A throwaway
# python:3.14-slim installs poetry into a /tmp venv with the repo mounted so the
# regenerated poetry.lock is written back to the host as the checkout owner.
REPO_UID := $(shell stat -c %u . 2>/dev/null || echo 1000)
REPO_GID := $(shell stat -c %g . 2>/dev/null || echo 1000)
# Pin Poetry for the poetry-in-docker targets to match the Dockerfile's POETRY_VERSION
# (overridable: `make poetry-lock POETRY_VERSION=x.y.z`). Keep in sync with the Dockerfile.
POETRY_VERSION ?= 2.5.4
POETRY_SPEC := poetry$(if $(POETRY_VERSION),==$(POETRY_VERSION),)
# POETRY_VIRTUALENVS_IN_PROJECT=false is load-bearing, not hygiene. The repo is mounted at
# /work, and Poetry silently ADOPTS an existing ./.venv when it finds one — so a stray local
# venv becomes the resolution environment inside the container. That is not theoretical: it
# made `poetry update --dry-run` report NO changes while 11 packages were actually behind
# (the truth only appeared when resolving in a throwaway copy). A container that reads host
# state through the mount isn't hermetic, and a lock tool that lies about "nothing to do" is
# the worst kind of quiet. Any venv Poetry needs (poetry-install) now lands in the cache under
# HOME=/tmp, ephemeral with the container. The fleet rule is no local .venv — everything in
# Docker; a .venv is at most a gitignored editor convenience and never an execution path.
POETRY_RUN := docker run --rm -u $(REPO_UID):$(REPO_GID) -e HOME=/tmp \
              -e POETRY_VIRTUALENVS_IN_PROJECT=false -e POETRY_VIRTUALENVS_CREATE=true \
              -v $(PWD):/work -w /work python:3.14-slim sh -c
POETRY_PIP := python -m venv /tmp/v && /tmp/v/bin/pip install -q --root-user-action=ignore $(POETRY_SPEC)

# Compose stacks (all .yml, short-form volumes). Four flavors:
#   compose.yml       THE one compose file. Stacks are PROFILES of it:
#     collector         the real collector, HOST network (prod + dev)
#     bundled           + bundled InfluxDB & Grafana (dev)
#     demo              fake devices + bundled stack, no hardware -> `make demo-up`
#     e2e               fakes + throwaway InfluxDB          -> `make test-e2e`
# ONE compose.yml (fleet standard): the STACK is the --profile and the ENVIRONMENT is
# the --env-file. The fake-device stacks need a bridge network so the collector can
# resolve the emulators by service name, which host networking cannot do — so they are
# separate SERVICES gated by profile, not separate files.
# The collector-only stack names its profile here, so a .env.prod copied from .env.example
# (whose COMPOSE_PROFILES is the dev stack's) starts the collector alone and never the dev
# pair, which needs the dev host's network.
RUN_DC  := docker compose --env-file .env.prod --profile collector
PROD_DC := docker compose --env-file .env.prod --profile collector
# The dev stack is on the dev host: compose there sends this checkout's path, which the dev
# host mounts at the same place.
DEV_DC  = DOCKER_HOST=ssh://$(DEV_HOST) docker compose --env-file .env.dev
DEMO_DC := docker compose --env-file .env.demo
# Your real devices + a bundled InfluxDB and Grafana on THIS machine, ports published: the
# stack for anyone running the collector from a clone. Its profiles are named here, so a
# `.env.local` copied from .env.example (whose COMPOSE_PROFILES is the dev stack's) still
# starts this one and never the dev pair.
LOCAL_DC := docker compose --env-file .env.local --profile collector --profile local


.PHONY: help version \
        publish-sha dev-deploy dev-pin harness-build release release-public gh-release buildx-setup smoke \
        docker-inspect docker-clean \
        up down restart logs ps shell \
        dev-up dev-down dev-clean dev-logs dev-ps dev-shell \
        prod-up prod-down prod-restart \
        demo-up demo-down demo-clean demo-logs demo-ps \
        prod-sync prod-deploy prod-ps prod-logs prod-health \
        poetry-lock poetry-update poetry-install \
        guard-version-check guard-upgrade honest lint mypy format test-build test arch plan status audit test-e2e check onboard-check \
        gitleaks gitleaks-staged hooks clean clean-all

.DEFAULT_GOAL := help

##@ General

help: ## Show this grouped command help
	@printf "\n$(BOLD)$(CYAN)kasa-collector$(NC)  $(YELLOW)v$(VERSION) ($(COMMIT))$(NC)\n"
	@awk 'BEGIN {FS = ":.*?## "} \
		/^##@/ { printf "\n$(BOLD)$(BLUE)%s$(NC)\n", substr($$0, 5); next } \
		/^[a-zA-Z0-9_-]+:.*?## / { printf "  $(GREEN)%-24s$(NC) %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@printf "\n"

version: ## Show version / build info
	@echo "Version:   $(VERSION)"
	@echo "Commit:    $(COMMIT)"
	@echo "Timestamp: $(TIMESTAMP)"
	@echo "Build:     $(SHA_IMAGE)  (alias $(DEV_ALIAS))"
	@echo "Release:   $(VERSION_IMAGE)"
	@echo "Public:    $(PUBLIC_IMAGE)"

##@ Docker — Build & Registry

# ONE shared fleet buildx builder — never a per-project one. Each per-project builder holds a
# completely separate cache (no base-layer/pip dedup, unbounded growth) plus an idle buildkit
# daemon; ten of them measured ~72G, deduplicating to ~10-15G on a single shared builder, which
# also buys cross-project cache hits. The buildkitd GC policy is the required second half
# (repo.buildx_builder_gc_capped) — a canonical name says nothing about whether it self-prunes.
# See luxarch --doc FLEET-BUILD-DEPLOY-STANDARD ("One shared buildx builder").
# luxarch:buildx-setup asset v4 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit buildx-setup`.
BUILDX_BUILDER ?= luxardo-builder
# Every value this target splices into its shell goes through `bx_sq` (one single-quoted word),
# and BUILDX_BUILDER must be one plain name: this target runs before the image block's own checks. Its
# own copy of the quoting, because a repo may use this
# target without the image block.
define bx_newline


endef
bx_sq = $(if $(findstring $(bx_newline),$(1)),$(error REFUSING: a value buildx-setup splices into its recipe holds a newline),'$(subst ','\'',$(1))')
buildx-setup:
	@set -f; case $(call bx_sq,$(BUILDX_BUILDER)) in ''|-*|*[!A-Za-z0-9_.-]*) echo "REFUSING: BUILDX_BUILDER is one builder name ([A-Za-z0-9_.-]), not "$(call bx_sq,$(BUILDX_BUILDER)); exit 1;; esac
	@set -f; mkdir -p $(call bx_sq,$(HOME)/.docker)
	@set -f; [ -f $(call bx_sq,$(HOME)/.docker/buildkitd.toml) ] || printf '[worker.oci]\n  gc = true\n  [[worker.oci.gcpolicy]]\n    keepBytes = "20GB"\n    all = true\n' > $(call bx_sq,$(HOME)/.docker/buildkitd.toml)
	@set -f; docker buildx inspect $(call bx_sq,$(BUILDX_BUILDER)) >/dev/null 2>&1 || \
	  docker buildx create --name $(call bx_sq,$(BUILDX_BUILDER)) --driver docker-container \
	    --buildkitd-config $(call bx_sq,$(HOME)/.docker/buildkitd.toml) --use
	@set -f; docker buildx use $(call bx_sq,$(BUILDX_BUILDER))
	@set -f; strays=$$(docker buildx ls 2>/dev/null | awk '$$2=="docker-container"{print $$1}' \
	  | grep -v '^\\_' | sed 's/\*$$//' | grep -vxF $(call bx_sq,$(BUILDX_BUILDER)) | tr '\n' ' '); \
	if [ -n "$$strays" ] && [ -z $(call bx_sq,$(ALLOW_STRAY_BUILDERS)) ]; then \
	  echo "REFUSING: stray per-project buildx builders are running: $$strays"; \
	  echo "Remove them:  docker buildx rm $$strays"; \
	  exit 1; \
	fi

# luxarch:build-core asset v3 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit build-core`.
# ── Build core: the image names, where each is built from, and the quoting every block splices with ──
# Emitted by `luxarch --emit build-core`. Paste it into the Makefile ABOVE the image block and the test
# block, with your settings (IMAGE_NAME, IMAGES, BUILD_CONTEXT, DOCKERFILE, …) above it: both blocks
# build with it. A repo whose images are built and published elsewhere (`[build].evidence`: an external
# CI) pastes the core alone: the test block runs, and the rules about publishing and deploying have
# nothing to judge (N/A).
# Same makefile, directly above the image block: that block's inline publish guard reads this core's
# lines (from this marker to the core's end marker) as its own, and refuses a name defined anywhere
# else. The core defines no
# target; a value it splices still goes through `sq` / `sqw`, and BUILD_ARGS stays the repo's own.
# First, before anything runs a shell (REPO_SLUG's `$(shell git …)` below): a shell startup file
# (BASH_ENV, ENV) and SHELLOPTS / BASHOPTS (a tracing `xtrace`) never reach a shell make starts,
# at make time or in a recipe. It stands in the core because a `$(shell)` here would run with them.
unexport BASH_ENV ENV SHELLOPTS BASHOPTS
# The repo's NAME, from its git remote, not the checkout directory: a repo cloned into another directory
# (checked out under a shorter name on a build host) would build and push an image nothing pulls, and
# the deploy would report success. With no remote it falls back to the
# directory. A repo whose image is named otherwise sets `IMAGE_NAME := luxardolabs/<name>` above the block.
override REPO_SLUG     := $(basename $(notdir $(shell git config --get remote.origin.url 2>/dev/null)))
IMAGE_NAME    ?= luxardolabs/$(or $(REPO_SLUG),$(notdir $(CURDIR)))

# One repo, one VERSION, one release, MORE THAN ONE image: a server and its agent, both built from the
# root with different Dockerfiles and both run by compose from one `TAG=`. Two copies of the block would
# collide, and one makefile per image would split the release and pin `.env.dev`'s TAG twice. EMPTY, the
# default, is one image (IMAGE_NAME, DOCKERFILE, BUILD_CONTEXT). Set, list the
# images above the block and give each its settings there, as `?=`:
#   IMAGES                 ?= backend agent
#   backend_IMAGE_NAME     ?= luxardolabs/backend
#   backend_DOCKERFILE     ?= Dockerfile
#   backend_BUILD_CONTEXT  ?= .
#   agent_IMAGE_NAME       ?= luxardolabs/agent
#   agent_DOCKERFILE       ?= agent/Dockerfile
#   agent_BUILD_CONTEXT    ?= .
#   agent_TARGET           ?= production
# `<name>_BUILD_CONTEXT` defaults to `.`, `<name>_DOCKERFILE` to `<context>/Dockerfile`, `<name>_TARGET`
# to `production`; `<name>_IMAGE_NAME` is required. `release` and `publish-sha` build and scan EVERY
# image before they push ANY: one failing scan and nothing is pushed, so a release ships whole or not
# at all. Every image gets the same `:$(VERSION)` and `:sha-<commit>`, and `dev-pin` checks each is in
# the registry before it writes the one shared `TAG=` once. The FIRST image is the one the single-image
# names below (IMAGE, VERSION_IMAGE, SHA_IMAGE, TEST_IMAGE) mean, so the suite, smoke and prod-deploy
# read it. A name is a shell word (letters, digits, `_`).
IMAGES        ?=
override IMAGE_LIST    := $(strip $(IMAGES))
override IMAGE_PRIMARY := $(firstword $(IMAGE_LIST))
# One image's settings and tags, `$(call img_<x>,<name>)`. An EMPTY name is the one image of IMAGES
# empty, so each value is exactly the single-image variable it stands beside.
override img_name       = $(if $(1),$($(1)_IMAGE_NAME),$(IMAGE_NAME))
override img_context    = $(if $(1),$(or $($(1)_BUILD_CONTEXT),.),$(BUILD_CONTEXT))
override img_dockerfile = $(if $(1),$(or $($(1)_DOCKERFILE),$(call img_context,$(1))/Dockerfile),$(DOCKERFILE))
override img_target     = $(or $(if $(1),$($(1)_TARGET)),production)
override img_test       = $(if $(1),$(notdir $(call img_name,$(1))):$(TEST_TAG),$(TEST_IMAGE))

# LOCAL verification image — BARE on purpose: it cannot be pushed by accident and cannot be
# mistaken for a deployable. Rebuilt from source every run, so the suite never inherits a stale
# interpreter or stale deps. It is NOT `:dev`; a test run on `:dev` judges correct code against whatever
# interpreter that image was last built with.
# Tagged PER CHECKOUT, `<name>:test-<checkout id>`, the id being the POSIX `cksum` of this
# checkout's absolute path ($(CURDIR)): the same on every run in one checkout, another in every other
# checkout of the repo. With one tag for every checkout, two worktrees' gates would build one tag and
# each run whichever image was built last. TEST_IMAGE is exported, so the compose service the repo runs
# it in names it
# `image: ${TEST_IMAGE}` and gets this checkout's tag (a literal `<name>:test` there is red,
# repo.compose_conventions). Without an id (cksum printed nothing) the tag holds a `!`, which docker
# refuses as a reference, so nothing falls back to a tag another checkout shares. The image block's
# `test-build` removes a tag whose checkout no longer exists on this machine.
# TEST_TAG, the tag alone, is exported too: any OTHER image the repo builds locally to verify with
# (an e2e run of the production stage, a fake device) is `<repo>-<role>:$(TEST_TAG)` in its build and
# `image: <repo>-<role>:${TEST_TAG}` in compose, never a literal `:test` (red, repo.compose_conventions).
# TEST_BUILD_LABELS labels such a build as `test-build` labels its own: `luxarch.test-build=1`, this
# checkout's path and this machine's id (TEST_MACHINE: /etc/machine-id; IOPlatformUUID on macOS; the
# hostname only when neither exists), so the image block's `test-build` removes a tag whose checkout
# no longer exists on this machine.
override TEST_CHECKOUT_ID := $(firstword $(shell printf '%s' '$(subst ','\'',$(CURDIR))' | cksum 2>/dev/null))
override TEST_TAG      := test-$(or $(TEST_CHECKOUT_ID),no-checkout-id!)
override TEST_IMAGE    := $(notdir $(if $(IMAGE_PRIMARY),$($(IMAGE_PRIMARY)_IMAGE_NAME),$(IMAGE_NAME))):$(TEST_TAG)
export TEST_IMAGE TEST_TAG
override TEST_MACHINE  := $(shell m=$$(cat /etc/machine-id 2>/dev/null); [ -n "$$m" ] || m=$$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p'); [ -n "$$m" ] || m=$$(hostname); printf '%s' "$$m")
override TEST_BUILD_LABELS = --label luxarch.test-build=1 --label $(call sq,luxarch.test-build.machine=$(TEST_MACHINE)) --label $(call sq,luxarch.test-build.checkout=$(CURDIR))

# Where the image is built from. Set these above the block when the app
# is not at the root, e.g. `BUILD_CONTEXT := apps/backend`. Keep the context as narrow as the app: in a
# repo that holds data which must never ship, a narrow context is what keeps that data out of every
# image, structurally, rather than one `.dockerignore` pattern away.
BUILD_CONTEXT ?= .
DOCKERFILE    ?= $(BUILD_CONTEXT)/Dockerfile

override define IB_NL


endef
# Every make value that lands in a recipe's shell text goes through `sq`, which makes it ONE
# single-quoted shell word whatever it holds (a `'` inside is written `'\''`), so no value is ever shell
# syntax: not `;`, not `$(…)`, not a glob, not a space. Quoting at the splice is the property, because a
# list of variables to check misses one (a command-line `IMAGE=…;touch …`, a `DOCKERFILE := Dockerfile
# --push`, a committed directory named into RELEASE_NOTES), and
# test_every_spliced_make_value_is_quoted reads both assets and refuses any `$(…)` in shell text that
# is not. `sqw` quotes each word of a list (BUILD_ARGS, RELEASE_NOTES, the profiles). Every recipe also
# starts `set -f`. A newline in a value would split the recipe itself (make runs each line as a command,
# `-i` or not), so `sq` refuses one at make time, before anything runs. The block cannot defend against its own Makefile: a recursive `BUILD_ARGS = …`
# whose expansion runs `$(eval …)` or `$(shell …)` is the repo's code running at make time.
override sq = $(if $(findstring $(IB_NL),$(1)),$(error REFUSING: a value a block splices into a recipe holds a newline. The recipe would split there and run what follows as commands. Remove it. The value is not printed because it may be a secret),'$(subst ','\'',$(1))')
override sqw = $(foreach w,$(1),$(call sq,$(w)))
# luxarch:build-core end - DO NOT edit this marker line: the image block's runtime guard reads its range.

# luxarch:image-block asset v38 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit image-block`.
# ── Images: ONE naming scheme, and the NAME declares what the image IS ──────────────────────────
# Emitted by `luxarch --emit image-block`. Two axes, both readable from the name alone:
#
#   Registry-qualified  ->  DEPLOY artifact  ->  built AND PUSHED
#   Bare (no registry)  ->  LOCAL artifact   ->  built from source every run, NEVER pushed
#
#   Immutable tag (:$(VERSION), :sha-…)  ->  a stack MAY pin it
#   Moving tag (:dev, :latest)           ->  a human alias; NOTHING pins it, NOTHING builds FROM it
#
# Immutable tags are the point: a moving tag (`:dev` rolls as `:latest` does) cannot be a deployment
# record, and a local-only image must not wear a registry name (repo.image_name_declares_provenance).
# The why: --doc FLEET-BUILD-DEPLOY-STANDARD.

# The GitHub Release, and the public copy it follows, are the gh-release block's (`luxarch --emit gh-release`): paste it directly
# BELOW this block, in the same makefile. `release` and `release-public` run its macros, every target
# refuses without it, and the inline guard checks its lines as the block's own.
# The image names, build inputs, TEST_IMAGE and the quoting (`sq`, `sqw`) are the build core's
# (`luxarch --emit build-core`): paste it directly ABOVE this block, in the same makefile. Every target
# refuses without it, and the inline guard checks the core's lines as the block's own.
# The registry HOST is set ABOVE the block, never here: a private repo in its Makefile
# (`REGISTRY := <host>:<port>`), a public one in its gitignored `Makefile.local`. Empty, every target
# that pushes or pins refuses.
REGISTRY      ?=
# Optional: `PRIVATE_REGISTRY := <host>:<port>` declares the private registry. Set, REGISTRY (and
# RELEASE_REGISTRY when it is REGISTRY) must be it; unset, REGISTRY is still never a public registry
# service, and a RELEASE_REGISTRY on another host than REGISTRY requires it.
PRIVATE_REGISTRY ?=
# The registry the RELEASE goes to, the one prod pulls from. Set it above the block when prod
# pulls elsewhere (`RELEASE_REGISTRY := registry.example.com`); one registry for both needs nothing.
RELEASE_REGISTRY ?= $(REGISTRY)
# Every build passes `--build-arg OS_UPGRADE_DATE=<today's UTC date>`. A cached `apt-get upgrade`
# layer is keyed on its parent and its text only, so its packages never update; a stage that declares
# `ARG OS_UPGRADE_DATE` above that RUN rebuilds it daily (repo.os_packages_refreshed). Again the same
# day: `make publish-sha OS_UPGRADE_DATE=<today>T<hhmm>`.
OS_UPGRADE_DATE ?= $(shell date -u +%Y-%m-%d)
# One image's tags, `$(call img_<x>,<name>)`. With an EMPTY name each is the single-image VARIABLE
# itself, so the ref checked is the ref pushed. None may be set from outside the makefile.
override img_base       = $(if $(1),$(REGISTRY)/$(call img_name,$(1)),$(IMAGE))
override img_release    = $(if $(1),$(RELEASE_REGISTRY)/$(call img_name,$(1)),$(RELEASE_IMAGE))
override img_version    = $(if $(1),$(call img_release,$(1)):$(VERSION),$(VERSION_IMAGE))
override img_sha        = $(if $(1),$(call img_base,$(1)):sha-$(COMMIT),$(SHA_IMAGE))
override img_alias      = $(if $(1),$(call img_base,$(1)):dev,$(DEV_ALIAS))
override img_candidate  = $(if $(1),$(call img_base,$(1)):candidate-$(COMMIT),$(CANDIDATE))
override img_public     = $(if $(1),$(PUBLIC_REGISTRY)/$(call img_name,$(1)):$(VERSION),$(PUBLIC_IMAGE))
# `$(call image_block_each,<macro>,<separator>)`: the macro once per image, in IMAGES order, joined by
# the separator; with IMAGES empty, once for the one image. It is why `make -n` prints each image's
# own commands.
override image_block_each = $(call $(1),$(firstword $(IMAGE_LIST)))$(foreach i,$(wordlist 2,$(words $(IMAGE_LIST)),$(IMAGE_LIST)),$(2) $(call $(1),$(i)))

# BASE — no tag; every tag composes from it. A comment sits ABOVE a value, never after it: make keeps
# the spaces before an inline `#` in the value (test_emitted_makefiles_have_no_inline_comment_on_an_assignment).
override IMAGE         := $(REGISTRY)/$(if $(IMAGE_PRIMARY),$($(IMAGE_PRIMARY)_IMAGE_NAME),$(IMAGE_NAME))
override RELEASE_IMAGE := $(RELEASE_REGISTRY)/$(if $(IMAGE_PRIMARY),$($(IMAGE_PRIMARY)_IMAGE_NAME),$(IMAGE_NAME))
override COMMIT        := $(shell git rev-parse --short=12 HEAD 2>/dev/null || echo unknown)

# IMMUTABLE deploy tags — the ONLY tags a stack may pin (`TAG=` in .env.<env>).
#   VERSION_IMAGE = cut releases, in the registry prod pulls from;  SHA_IMAGE = every other build,
#   addressable, no ceremony, in the dev registry.
override VERSION_IMAGE := $(RELEASE_IMAGE):$(VERSION)
override SHA_IMAGE     := $(IMAGE):sha-$(COMMIT)

# MOVING alias — for a human reading `docker images`. Never pinned by a stack, never a build input,
# never a base. If you delete this line nothing breaks; that is the test of an alias.
override DEV_ALIAS     := $(IMAGE):dev

# The architectures a release builds. EMPTY (the default) builds the host's one architecture with
# `docker build --load`. Set it, as buildx's comma list above the block, only for an image someone ELSE
# runs elsewhere (`PLATFORMS := linux/amd64,linux/arm64`): `release` and `publish-sha` then build every
# platform once on the shared builder (`luxarch --emit buildx-setup`) under a `candidate-<commit>` tag,
# scan EACH platform, and only then point the immutable tag at it (`imagetools create`).
# --doc FLEET-BUILD-DEPLOY-STANDARD, "Architectures".
PLATFORMS ?=
override IMAGE_BLOCK_COMMA := ,
override PLATFORM_LIST := $(subst $(IMAGE_BLOCK_COMMA), ,$(strip $(PLATFORMS)))
# A multi-arch candidate is pushed to REGISTRY, the private one, ALWAYS: a rejected candidate must
# never be public. `imagetools create` copies the scanned digest into RELEASE_REGISTRY afterwards.
override CANDIDATE     := $(IMAGE):candidate-$(COMMIT)

# ── Deploy: build AND push, always together (a registry tag built and not pushed names nothing) ──
# Every target that pushes or pins is ONE `set -e` shell (refusals, build, scan, push), so
# `make -i`, a `-i` in MAKEFLAGS or `.IGNORE:` cannot carry on past a refusal. The pieces below are
# shell text joined into that one line; never give one a recipe line of its own. The cut target is
# `release`, the name the release skill, the standard and repo.github_release_wired use.

# The registries are the makefile's: each of REGISTRY, RELEASE_REGISTRY and PUBLIC_REGISTRY comes
# from a makefile (`:=` in the Makefile or Makefile.local), and REGISTRY, where every candidate and
# `:sha` goes, is never the public registry. Hosts compare lowercased, without :443, loopback forms as
# localhost and docker hub's names as docker.io (not folded: 127.1, 2130706433, 0x7f.1).
# Every ref the block pushes is DERIVED (`:=` in the block); one set from outside refuses.
# The make INVOCATION is judged too. Every name the block sets is `override`, so a command-line
# value of one (silently ignored) refuses, as do `make -e`, `--eval`, MAKEFILES and MAKEFILE_LIST from
# outside; and the makefile make read FIRST must be this directory's default one (no `-f <wrapper>`).
# A makefile reading a file through HOME or PATH reads it in the clean evaluation too.
override define require_make_inputs
$(strip $(foreach w,$(MAKEOVERRIDES),$(if $(filter override,$(origin $(firstword $(subst :, ,$(subst =, ,$(w)))))),echo "REFUSING: $(firstword $(subst :, ,$(subst =, ,$(w)))) is set from the command line but the makefile defines it itself (an override): the image block refuses a value it would ignore"; exit 1; )))$(if $(filter-out --%,$(firstword $(MAKEFLAGS))),$(if $(findstring e,$(firstword $(MAKEFLAGS))),echo "REFUSING: make -e lets the environment override the makefile's own values: run make without -e"; exit 1; ))$(if $(filter --eval=%,$(MAKEFLAGS)),echo "REFUSING: make was run with --eval: it adds makefile text nobody committed. Run it without"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )\
[ -z $(call sq,$(strip $(MAKEFILES))) ] || { \
  echo "REFUSING: MAKEFILES is set, so make read makefiles before this one that nobody committed or named: unset it"; exit 1; }; \
ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f $(call sq,$(CURDIR))/"$$m" ]; then ib_dm=$$m; break; fi; done; \
[ -n "$$ib_dm" ] && [ $(call sq,$(abspath $(firstword $(MAKEFILE_LIST)))) = $(call sq,$(CURDIR))/"$$ib_dm" ] || { \
  echo "REFUSING: make read "$(call sq,$(firstword $(MAKEFILE_LIST)))" first, not this directory's default makefile ($${ib_dm:-none}): run make without -f, so what it reads is what a clean evaluation reads"; exit 1; }
endef

override IB_DERIVED_REFS = IMAGE RELEASE_IMAGE CANDIDATE SHA_IMAGE DEV_ALIAS VERSION_IMAGE PUBLIC_IMAGE PUBLIC_LATEST_IMAGE MIRROR_IMAGE TEST_IMAGE
# An artifact-image block that copies its image public without reading its config refuses every target.
override define require_registry
$(if $(value artifact_public_copy),$(if $(findstring public_config_clean,$(value artifact_public_copy)),,echo "REFUSING: the artifact-image block in this makefile copies its image to the public registry without reading what that would publish: it is older than this image block. Re-emit it: luxarch --emit artifact-image"; exit 1; ))\
$(require_make_inputs); $(if $(filter-out file override,$(origin REGISTRY)),echo "REFUSING: REGISTRY comes from the shell or the command line and not a makefile: set it above the image block with := (a public repo: in Makefile.local) and do not pass or export it. A registry taken from the shell is how an unscanned candidate reaches a public registry."; exit 1; )$(if $(filter-out file override,$(origin RELEASE_REGISTRY)),echo "REFUSING: RELEASE_REGISTRY comes from the shell or the command line and not a makefile: set it above the image block with := (a public repo: in Makefile.local) and do not pass or export it. A registry taken from the shell is how an unscanned candidate reaches a public registry."; exit 1; )$(if $(filter-out file override,$(origin PUBLIC_REGISTRY)),echo "REFUSING: PUBLIC_REGISTRY comes from the shell or the command line and not a makefile: set it above the image block with := (a public repo: in Makefile.local) and do not pass or export it. A registry taken from the shell is how an unscanned candidate reaches a public registry."; exit 1; )\
[ -n $(call sq,$(strip $(REGISTRY))) ] && [ -n $(call sq,$(strip $(RELEASE_REGISTRY))) ] || { \
  echo "REFUSING: REGISTRY is empty. Set it above the image block (a public repo: in Makefile.local)"; exit 1; }; \
ib_host() { printf '%s\n' "$$1" | sed -e 's|/.*||' | tr 'A-Z' 'a-z' | sed -e 's/:443$$//' -e 's/^127\.[0-9]*\.[0-9]*\.[0-9]*\(:\|$$\)/localhost\1/' -e 's/^0\.0\.0\.0\(:\|$$\)/localhost\1/' -e 's/^\[::1\]\(:\|$$\)/localhost\1/' -e 's/^\(index\|registry-1\)\.docker\.io$$/docker.io/' -e 's/^registry\.hub\.docker\.com$$/docker.io/'; }; \
rh=$$(ib_host $(call sq,$(strip $(REGISTRY)))); ph=$$(ib_host $(call sq,$(strip $(PUBLIC_REGISTRY)))); \
[ -z "$$ph" ] || [ "$$rh" != "$$ph" ] || { \
  echo "REFUSING: REGISTRY is PUBLIC_REGISTRY (one host: compared lowercased, without the default port :443, localhost and 127.0.0.1 alike). REGISTRY holds every candidate before its scan and every sha- build; the public registry gets only a released, rescanned version (make release-public)"; exit 1; }; \
$(if $(filter-out file override,$(origin PRIVATE_REGISTRY)),echo "REFUSING: PRIVATE_REGISTRY comes from the shell or the command line and not a makefile: declare it above the image block as a literal"; exit 1; )\
pv=$$(ib_host $(call sq,$(strip $(PRIVATE_REGISTRY)))); lh=$$(ib_host $(call sq,$(strip $(RELEASE_REGISTRY)))); \
[ -z "$$pv" ] || [ "$$rh" = "$$pv" ] || { \
  echo "REFUSING: REGISTRY is host $$rh, not PRIVATE_REGISTRY's $$pv, the registry this repo declares private: every candidate and every sha- build goes to REGISTRY"; exit 1; }; \
[ -z "$$pv" ] || [ "$$lh" != "$$rh" ] || [ "$$lh" = "$$pv" ] || { \
  echo "REFUSING: RELEASE_REGISTRY is REGISTRY (host $$lh) but not PRIVATE_REGISTRY's $$pv"; exit 1; }; \
case "$$rh" in localhost|localhost:*|*.*|*:*) ;; *) \
  echo "REFUSING: REGISTRY's first part $$rh has no . or :, so docker reads it as a Docker Hub namespace (docker.io/$$rh/…), a public registry. Give the private registry's host (<host>:<port>)"; exit 1 ;; esac; \
case "$$rh" in docker.io|ghcr.io|quay.io|public.ecr.aws|gcr.io|*.gcr.io|*.pkg.dev|registry.gitlab.com|mcr.microsoft.com) \
  echo "REFUSING: REGISTRY is $$rh, a public registry service: REGISTRY holds every candidate before its scan and every sha- build, so it is the private registry. Prod pulling from $$rh is RELEASE_REGISTRY := $$rh; REGISTRY stays private"; exit 1 ;; esac; \
[ "$$lh" = "$$rh" ] || [ -n "$$pv" ] || { \
  echo "REFUSING: RELEASE_REGISTRY (host $$lh) is not REGISTRY (host $$rh), so this repo releases somewhere other than where its candidates are built: declare REGISTRY's host private above the block (PRIVATE_REGISTRY := <host>:<port>), which the block then holds REGISTRY to"; exit 1; }; \
$(require_derived_refs)
endef

# The FACT behind the origin checks above. Every ref the block pushes must be its own formula
# over the makefile's values (IMAGE is REGISTRY/IMAGE_NAME, SHA_IMAGE is IMAGE:sha-COMMIT, …): an
# `override IMAGE :=` or an `override define IMAGE` in Makefile.local, or in a file MAKEFILES names,
# has an origin of `override` and a value that is not the derivation. MAKEFILES itself refuses: it
# reads makefiles nobody committed or named, before this one. And the values the refs are derived
# from (the registries, the names, PLATFORMS, COMMIT) must be the ones a CLEAN evaluation of these
# makefiles gives: make re-reads them under `env -i` (PATH and HOME only) with no command-line
# variables, and any difference refuses. That is what `REGISTRY := $(LUX_REGISTRY)` or
# `REGISTRY ?= $(SOME_REGISTRY)` inherited from a shell variable or the command line, which no origin
# check of REGISTRY itself can see. Makefile.local (gitignored, the public repos' home for REGISTRY)
# is read by the clean evaluation as by this one.
# the make binary running this one (MAKE_COMMAND), for the clean evaluation: a `$(MAKE)` in a recipe
# would run that line under `make -n`, and the line is the whole publish
override IB_MAKE := $(MAKE_COMMAND)
override IB_NAME = $(if $(IMAGE_PRIMARY),$($(IMAGE_PRIMARY)_IMAGE_NAME),$(IMAGE_NAME))
# The scanner that decides whether a candidate is pushed (LUXAUDIT_IMAGE or LUXAUDIT) is the
# makefile's too. Set on the command line, or composed from a command-line registry, it would choose the
# scan's verdict.
override IB_EVAL_VARS = REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY IMAGE_NAME IMAGES PLATFORMS COMMIT VERSION \
  MIRROR_VERSION MIRROR_IMAGE_NAME LUXAUDIT_IMAGE LUXAUDIT $(foreach i,$(IMAGE_LIST),$(i)_IMAGE_NAME) $(IB_DERIVED_REFS)
# A recipe line is expanded whole before it runs, so a `$(eval)` inside a variable the block
# expands late in it (BUILD_ARGS = $(eval REGISTRY := $(X))) can re-set a value every check above
# approved. Each guarded recipe starts with ib_run_snap (the values as its expansion begins) and ends
# with ib_unchanged, expanded last, which refuses before the line runs if any of them moved.
override ib_now_vars = $(foreach v,$(IB_EVAL_VARS),$(v)=$(strip $($(v)))|)
override define ib_run_snap
$(eval override IB_RUN_SNAP := $(subst $$,$$$$,$(ib_now_vars)))
endef
override define ib_unchanged
$(if $(and $(findstring |$(IB_RUN_SNAP)|,|$(ib_now_vars)|),$(findstring |$(ib_now_vars)|,|$(IB_RUN_SNAP)|)),,$(error REFUSING: a value the image block checked (a registry, an image name, the scanner) changed while make expanded the recipe, through a $$(eval) in a variable the block expands: nothing was built or pushed))
endef
override define require_derived_refs
ib_bad=; \
[ $(call sq,$(IMAGE)) = $(call sq,$(REGISTRY)/$(IB_NAME)) ] || ib_bad="$$ib_bad IMAGE"; \
[ $(call sq,$(RELEASE_IMAGE)) = $(call sq,$(RELEASE_REGISTRY)/$(IB_NAME)) ] || ib_bad="$$ib_bad RELEASE_IMAGE"; \
[ $(call sq,$(SHA_IMAGE)) = $(call sq,$(IMAGE):sha-$(COMMIT)) ] || ib_bad="$$ib_bad SHA_IMAGE"; \
[ $(call sq,$(DEV_ALIAS)) = $(call sq,$(IMAGE):dev) ] || ib_bad="$$ib_bad DEV_ALIAS"; \
[ $(call sq,$(CANDIDATE)) = $(call sq,$(IMAGE):candidate-$(COMMIT)) ] || ib_bad="$$ib_bad CANDIDATE"; \
[ $(call sq,$(VERSION_IMAGE)) = $(call sq,$(RELEASE_IMAGE):$(VERSION)) ] || ib_bad="$$ib_bad VERSION_IMAGE"; \
[ $(call sq,$(PUBLIC_IMAGE)) = $(call sq,$(PUBLIC_REGISTRY)/$(IB_NAME):$(VERSION)) ] || ib_bad="$$ib_bad PUBLIC_IMAGE"; \
[ $(call sq,$(PUBLIC_LATEST_IMAGE)) = $(call sq,$(PUBLIC_REGISTRY)/$(IB_NAME):latest) ] || ib_bad="$$ib_bad PUBLIC_LATEST_IMAGE"; \
[ $(call sq,$(MIRROR_IMAGE)) = $(call sq,$(REGISTRY)/$(MIRROR_IMAGE_NAME):$(MIRROR_VERSION)) ] || ib_bad="$$ib_bad MIRROR_IMAGE"; \
[ $(call sq,$(TEST_IMAGE)) = $(call sq,$(notdir $(IB_NAME)):$(TEST_TAG)) ] || ib_bad="$$ib_bad TEST_IMAGE"; \
[ -z "$$ib_bad" ] || { \
  echo "REFUSING:$$ib_bad is not the image block's derivation of it (an override, a define, or a setting placed below the block): every ref the block pushes is derived from REGISTRY and the image name, set above the block"; exit 1; }; \
ib_now=$(call sq,$(foreach v,$(IB_EVAL_VARS),$(v)=$(strip $($(v)))|)); \
ib_out=$$(cd $(call sq,$(CURDIR)) && env -i PATH="$$PATH" HOME="$$HOME" $(call sq,$(IB_MAKE)) -s --no-print-directory -f "$$ib_dm" '--eval=ib-clean-eval: ; @$$(info IB_CLEAN $$(foreach v,$$(IB_EVAL_VARS),$$(v)=$$(strip $$($$(v)))|)):' ib-clean-eval 2>&1) || true; \
ib_clean=$$(printf '%s\n' "$$ib_out" | sed -n 's/^IB_CLEAN //p'); \
[ -n "$$ib_clean" ] || { echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables), so nothing proves its registries and names are the makefile's. make said: $$(printf '%s\n' "$$ib_out" | grep -v '^IB_CLEAN' | tail -n 3 | tr '\n' ' ')"; exit 1; }; \
[ "$$ib_now" = "$$ib_clean" ] || { \
  ib_diff=$$(awk -v a="$$ib_now" -v b="$$ib_clean" 'function load(s, M,   n, i, k, v, P) { n = split(s, P, "|"); for (i = 1; i <= n; i++) { k = P[i]; sub(/^ +/, "", k); if (k == "") continue; v = k; sub(/=.*/, "", k); sub(/^[^=]*=/, "", v); M[k] = v } } BEGIN { load(a, A); load(b, B); for (k in A) if (!(k in B) || A[k] != B[k]) printf "%s ", k; for (k in B) if (!(k in A)) printf "%s ", k }'); \
  echo "REFUSING: $${ib_diff:-the variable list itself (IMAGES or another setting it is built from) }differ(s) from a clean evaluation of this makefile (env -i, no command-line variables): a value the block pushes with comes from the shell or the command line, directly or through a helper variable (REGISTRY := \$$(OTHER)). Write each registry as a literal above the block (REGISTRY := <host>:<port>, a public repo in Makefile.local)."; exit 1; }
endef

# The scanner every push is gated by (luxaudit >= 0.13.0 in LUXAUDIT_IMAGE or LUXAUDIT), checked
# before anything is built.
override define require_scanner
[ -n $(call sq,$(or $(LUXAUDIT_IMAGE),$(LUXAUDIT))) ] || { \
  echo "REFUSING: set LUXAUDIT_IMAGE to the pinned luxaudit; the candidate must be scanned before it is pushed"; exit 2; }
endef

# Every image IMAGES lists is named, by a shell word, and no two publish to one name.
override define require_images
$(if $(IMAGE_LIST),for i in $(call sqw,$(IMAGE_LIST)); do case "$$i" in (''|[0-9]*|*[!A-Za-z0-9_]*) \
  echo "REFUSING: IMAGES entry '$$i' is not a shell word ([A-Za-z_][A-Za-z0-9_]*)"; exit 1 ;; esac; done; \
$(foreach i,$(IMAGE_LIST),[ -n $(call sq,$(strip $($(i)_IMAGE_NAME))) ] || { \
  echo "REFUSING: IMAGES lists "$(call sq,$(i))" but "$(call sq,$(i)_IMAGE_NAME)" is empty: set it above the image block"; exit 1; }; )\
[ $(words $(IMAGE_LIST) $(foreach i,$(IMAGE_LIST),$($(i)_IMAGE_NAME))) -eq $(words $(sort $(IMAGE_LIST)) $(sort $(foreach i,$(IMAGE_LIST),$($(i)_IMAGE_NAME)))) ] || { \
  echo "REFUSING: IMAGES names one image twice or gives two images one IMAGE_NAME"; exit 1; }; )
endef

# A `sha-<commit>` tag is immutable only if the bits ARE that commit. `git rev-parse HEAD` says nothing
# about the working tree: build with uncommitted changes and the registry holds an image named after
# commit X that contains X plus whatever was dirty, which is indistinguishable afterwards from a
# truthful one and worse than `:dev`, which is at least honestly ambiguous. One repo published
# `sha-b55e9a7b25ed` carrying a lockfile that commit does not have: bump deps, `make dev-build` to see
# it works, commit after. That is the routine order, and this recipe invited it. Untracked
# files count, because they are in the build context. No escape hatch: every fleet repo builds and PUSHES,
# and a stack runs what was pushed, so commit first. `make test-build` is for the TEST suite, not the stack.
# A FAILED `git status` refuses: in a checkout git does not trust it exits 128 and prints nothing.
# A tracked file git was told to stop checking refuses too. `git status` does not report a file
# whose index entry is marked skip-worktree or assume-unchanged (`git update-index --skip-worktree`),
# even after it is edited, and the edit is still in the build context. `git ls-files -v` tags those (`S`
# skip-worktree, a lowercase tag assume-unchanged), and any one of them refuses, because nothing then
# proves its bytes are the commit's. A sparse checkout marks every file it leaves out, and those are
# missing from the build context, so it refuses as well. Clear the mark, commit what it hid, publish.
# `git status` is asked without the local settings that hide things from it: an fsmonitor hook
# reporting nothing changed, `status.showUntrackedFiles=no`, `submodule.<n>.ignore=all` or
# `diff.ignoreSubmodules`. These refusals are the early, readable message; what makes the image the
# commit is that it is BUILT from the commit (export_head below), not from this working tree.
override define refuse_dirty_tree
set -e; s=$$(git -c core.fsmonitor=false status --porcelain --untracked-files=all --ignore-submodules=none) || { \
  echo "REFUSING: git status failed, so nothing proves the working tree is clean (see git's error above)"; exit 1; }; \
if [ -n "$$s" ]; then \
  echo "REFUSING: the working tree is dirty, so sha-"$(call sq,$(COMMIT))" would not describe these bits:"; \
  printf '%s\n' "$$s" | sed 's/^/    /'; \
  echo "Commit first, then deploy what you pushed (make dev-deploy). make test-build is for the TEST suite only; it cannot run the stack."; \
  exit 1; \
fi; \
v=$$(git -c core.fsmonitor=false ls-files -v) || { \
  echo "REFUSING: git ls-files -v failed, so nothing proves no tracked file is hidden from git status"; exit 1; }; \
h=$$(printf '%s\n' "$$v" | grep -E '^([a-z]|S) ' || true); \
if [ -n "$$h" ]; then \
  echo "REFUSING: tracked files are marked skip-worktree/assume-unchanged, so git status cannot see an edit to them and sha-"$(call sq,$(COMMIT))" would not describe these bits:"; \
  printf '%s\n' "$$h" | sed 's/^/    /'; \
  echo "Clear the mark (git update-index --no-skip-worktree / --no-assume-unchanged <file>), commit what it hid, then publish."; \
  exit 1; \
fi
endef

# Refuse $(1) when the registry already holds it; $(2) says what to do instead. Fails CLOSED:
# `manifest inspect` exits 1 for "no such manifest" AND for an unreachable registry, so only the
# registry's own not-found answer reads as unpublished (a DNS blip must not let a re-push through).
override define refuse_published
if docker manifest inspect $(call sq,$(1)) >/dev/null 2>&1; then \
  echo "REFUSING: "$(call sq,$(1))" is already PUBLISHED. It is immutable: something pins it."; \
  echo $(call sq,$(2)); \
  exit 1; \
fi; \
out=$$(docker manifest inspect $(call sq,$(1)) 2>&1) || case "$$out" in \
  *[Nn]"o such manifest"*|*"manifest unknown"*) ;; \
  *) echo "REFUSING: cannot verify "$(call sq,$(1))" is unpublished: $$out"; exit 1 ;; \
esac
endef

# Every value the block splices into a docker command line is checked before anything runs, by
# make itself (it never reaches a shell): no shell metacharacter ; & | ( ) $ < > # \ ` or newline in
# BUILD_ARGS, PLATFORMS, BUILD_CONTEXT, DOCKERFILE, IMAGE_NAME, the registries, VERSION, COMMIT or any
# image's `<name>_IMAGE_NAME` / `_BUILD_CONTEXT` / `_DOCKERFILE` / `_TARGET`. A `; set --` in BUILD_ARGS
# would end the allowlist's word list. The one-word values (the
# targets, PLATFORMS, the names, registries and VERSION) also hold no quote or space; a target is one
# stage name ([A-Za-z0-9_.-]) and PLATFORMS a comma list of os/arch[/variant]. Then BUILD_ARGS goes
# through its allowlist (export_build_args).
override IB_LP := (
override IB_RP := )
override IB_HASH := \#
override IB_BS := $(strip \ )
override IB_DOLLAR := $$
override IB_META := ; & | $(IB_LP) $(IB_RP) < > $(IB_HASH) $(IB_BS) ` $(IB_DOLLAR)
# (a newline is reported as the WORD `newline`: `$(strip)` would erase the character itself, and did)
override ib_meta = $(strip $(foreach c,$(IB_META),$(findstring $(c),$(1))) $(if $(findstring $(IB_NL),$(1)),newline))
override IB_WORDS = PLATFORMS BUILD_CONTEXT DOCKERFILE IMAGE_NAME REGISTRY RELEASE_REGISTRY VERSION COMMIT \
  $(foreach i,$(IMAGE_LIST),$(i)_IMAGE_NAME $(i)_TARGET $(i)_BUILD_CONTEXT $(i)_DOCKERFILE) \
  MIRROR_VERSION MIRROR_IMAGE_NAME MIRROR_TARGET MIRROR_BUILD_CONTEXT MIRROR_DOCKERFILE
override IB_SPLICED = BUILD_ARGS $(IB_WORDS)
override ib_word_bad = $(or $(findstring ',$(1)),$(findstring ",$(1)),$(filter-out 0 1,$(words $(1))))
override define require_build_inputs
$(foreach v,$(IB_SPLICED),$(if $(call ib_meta,$($(v))),$(error REFUSING: $(v) holds a shell metacharacter (one of ; & | $(IB_LP) $(IB_RP) $(IB_DOLLAR) < > $(IB_HASH) backslash backtick or a newline). The image block splices it into the docker command line and checks every such value before anything runs)))$(foreach v,$(IB_WORDS),$(if $(call ib_word_bad,$($(v))),$(error REFUSING: $(v) must be one word with no quote or space: it is spliced into the docker command line)))$(if $(or $(findstring ',$(BUILD_ARGS)),$(findstring ",$(BUILD_ARGS))),$(error REFUSING: BUILD_ARGS holds a quote: each of its words is passed to docker as one argument as written))\
for t in $(foreach i,$(or $(IMAGE_LIST),_),$(call sq,$(call img_target,$(filter-out _,$(i))))); do case "$$t" in ''|*[!A-Za-z0-9_.-]*) \
  echo "REFUSING: a build target is one stage name ([A-Za-z0-9_.-]), not '$$t'"; exit 1 ;; esac; done; \
for p in $(call sqw,$(PLATFORM_LIST)); do printf '%s\n' "$$p" | grep -Eq '^[a-z0-9]+/[a-z0-9_]+(/[a-z0-9]+)?$$' || { \
  echo "REFUSING: PLATFORMS is a comma list of os/arch[/variant] (linux/amd64,linux/arm64), and '$$p' is not one"; exit 1; }; done;
endef

# Every image `release` and `publish-sha` push is BUILT FROM THE COMMIT, not from this working
# tree: a status check sees only what it was told to look for (a filter, an fsmonitor hook, a skip-worktree
# file, `ignore=all`, a gitignored file docker still sends); the export IS the commit. HEAD is cloned (`--shared`, so no object is copied) into a temporary directory and checked
# out there, with none of this checkout's local config, attributes or hooks, and with git's own
# environment cleared first (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE and the object-store variables,
# and config injected by a parent `git -c …`: GIT_CONFIG_PARAMETERS, GIT_CONFIG_COUNT/KEY_n/VALUE_n,
# GIT_TEMPLATE_DIR, GIT_ATTR_SOURCE), so the repository is the one this makefile is in; HEAD must be
# the COMMIT make tagged the image with. The clone and checkout read NO config but their own: system
# and global config are off (GIT_CONFIG_NOSYSTEM, and GIT_CONFIG_GLOBAL pointed at an empty file the
# export creates, which also drops the XDG config; not /dev/null, which a host can have replaced with a
# regular file) and so is the global attributes file, so only the commit's own .gitattributes apply and
# no filter driver is defined: the bytes are the commit's (system attributes, GIT_ATTR_NOSYSTEM, too:
# an `/etc/gitattributes` `eol=crlf` rewrites line endings). No filter runs, so git-lfs smudging is NOT
# done: a file in the export whose content is an lfs pointer refuses, and so does any tracked path the
# commit assigns a `filter=` (git-crypt, transcrypt: the image would hold ciphertext). git itself
# answers which paths those are (`git check-attr filter` over every tracked path, per submodule), so
# macros, quoted patterns and nested .gitattributes are read as git reads them.
# Each initialized
# submodule, recursively, is cloned the same way at the commit its superproject's tree records. The
# builds run in that copy, at this makefile's place in it, so BUILD_CONTEXT, DOCKERFILE and any
# relative path in BUILD_ARGS mean what they mean here, resolved inside the commit. A context or a
# Dockerfile whose real path leaves the commit (a committed symlink to a directory outside it, an
# absolute path) refuses: docker follows it, and the image would hold bytes no commit has.
# Build caching is unchanged: BuildKit and the classic builder key a COPY on file content, not on the
# path or mtime of the context, so an unchanged layer still hits the cache. The cost is one checkout
# of the tree per publish, in TMPDIR.
# Every temporary file or directory the block makes is removed by an EXIT trap, and that trap and each
# HUP/INT/TERM trap first set those three signals to ignored. make passes a signal it gets on to the
# recipe shell, so a signal to the whole process group (a Ctrl-C, a `kill` of the group) reaches the
# shell twice, and the second can land while it handles the first; left trapped, it runs `exit` again
# inside the cleanup and the shell ends before removing anything. The ignore is inherited, so the
# `rm` the cleanup starts is not killed by it either.
# Under the gitleaks scan's dry run (`GITLEAKS_SUBMAKE` given on make's command line, as only
# that scan's `make -n` gives it) the copy is named, never made: the recipe prints `cd
# GITLEAKS-COMMIT-SNAPSHOT`, and the scan reads each build after it as one inside the commit, which
# sends no working-tree file (history holds every byte it sends). A real run never has it.
override define export_tree
$(if $(filter command line,$(origin GITLEAKS_SUBMAKE)),cd GITLEAKS-COMMIT-SNAPSHOT,$(ib_export_tree))
endef
override define ib_export_tree
for v in $$(env | sed -n -e 's/^\(GIT_CONFIG_KEY_[0-9][0-9]*\)=.*/\1/p' -e 's/^\(GIT_CONFIG_VALUE_[0-9][0-9]*\)=.*/\1/p'); do unset "$$v"; done; \
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_NAMESPACE \
  GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_TEMPLATE_DIR GIT_ATTR_SOURCE; \
top=$$(git -C $(call sq,$(CURDIR)) rev-parse --show-toplevel) && pre=$$(git -C $(call sq,$(CURDIR)) rev-parse --show-prefix) && \
head=$$(git -C $(call sq,$(CURDIR)) rev-parse --verify HEAD) && short=$$(git -C $(call sq,$(CURDIR)) rev-parse --short=12 HEAD) || { \
  echo "REFUSING: git cannot name this checkout's commit, so there is nothing to build from"; exit 1; }; \
[ "$$short" = $(call sq,$(COMMIT)) ] || { \
  echo "REFUSING: this checkout is at $$short, but the image would be tagged sha-"$(call sq,$(COMMIT))": $(if $(filter command line environment%,$(origin COMMIT)),COMMIT="$(call sq,$(COMMIT))" was set $(if $(findstring command,$(origin COMMIT)),on the command line,in the environment); do not set it,a GIT_DIR / GIT_WORK_TREE (or another GIT_*) variable pointed make at another repository; unset it). sha-<commit> names the commit it is built from."; exit 1; }; \
ctxdir=$$(mktemp -d); trap 'trap "" HUP INT TERM; [ -z "$$ctxdir" ] || rm -rf "$$ctxdir"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
: > "$$ctxdir/empty"; \
xgit() { GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$$ctxdir/empty" git -c core.attributesFile="$$ctxdir/empty" -c core.hooksPath="$$ctxdir/no-hooks" -c advice.detachedHead=false "$$@"; }; \
xgit clone -q --no-checkout --shared "$$top" "$$ctxdir/src" && \
xgit -C "$$ctxdir/src" checkout -q --detach "$$head" || { \
  echo "REFUSING: could not check out $$head into a clean copy to build from"; exit 1; }; \
subs=$$(git -C "$$top" submodule foreach --quiet --recursive 'printf "%s|%s\n" "$$displaypath" "$$sm_path"') || { \
  echo "REFUSING: git submodule foreach failed, so the submodules cannot be exported"; exit 1; }; \
printf '%s\n' "$$subs" | while IFS='|' read -r p s; do [ -n "$$p" ] || continue; \
  sup=$${p%"$$s"}; sup=$${sup%/}; \
  sha=$$(xgit -C "$$ctxdir/src/$$sup" rev-parse --verify "HEAD:$$s") && \
  xgit clone -q --no-checkout --shared "$$top/$$p" "$$ctxdir/src/$$p" && \
  xgit -C "$$ctxdir/src/$$p" checkout -q --detach "$$sha" || { \
    echo "REFUSING: could not export submodule $$p at the commit $$head records for it"; exit 1; }; \
done; \
flt=$$( { printf '.\n'; printf '%s\n' "$$subs" | cut -d'|' -f1; } | while IFS= read -r m; do [ -n "$$m" ] || continue; \
  d="$$ctxdir/src/$$m"; \
  if [ "$$(xgit -C "$$d" ls-files -z | tr -cd '\n' | wc -c)" -ne 0 ]; then echo "$$m: a tracked path holds a newline"; continue; fi; \
  xgit -C "$$d" ls-files -z | xgit -C "$$d" check-attr -z --stdin filter | tr '\0' '\n' | \
  awk -v m="$$m" 'NR % 3 == 1 { p = $$0 } NR % 3 == 0 && $$0 != "unspecified" && $$0 != "unset" && $$0 != "set" { print (m == "." ? "" : m "/") p " (filter=" $$0 ")" }'; done); \
nlp=$$(printf '%s\n' "$$flt" | grep 'holds a newline' | head -n 1 || true); \
if [ -n "$$nlp" ]; then echo "REFUSING: $$nlp: the image block reads git's path lists one path per line and cannot read that one. No fleet repo has such a path; rename it."; exit 1; fi; \
[ -z "$$flt" ] || { echo "REFUSING: the commit assigns a filter driver: $$(printf '%s' "$$flt" | tr '\n' ' '). The image is built from the commit's stored bytes with no filter run, so a filtered file (git-crypt or transcrypt ciphertext, a git-lfs pointer) would ship as stored."; exit 1; }; \
lfs=$$(find "$$ctxdir/src" -name .git -prune -o -type f -size -2k -print 2>/dev/null | while IFS= read -r x; do if [ "$$(head -n 1 "$$x" 2>/dev/null)" = 'version https://git-lfs.github.com/spec/v1' ]; then printf '%s ' "$${x#$$ctxdir/src/}"; fi; done); \
[ -z "$$lfs" ] || { echo "REFUSING: the commit stores git-lfs pointers ($$lfs): the image is built from the commit's own bytes with no filter run, so the pointer would ship in place of the file. git-lfs is not supported by the image block."; exit 1; }; \
root=$$(cd "$$ctxdir/src" && pwd -P); cd "$$ctxdir/src/$$pre"
endef

# The clean copy, then what the app images build from. `publish-mirror` takes the copy and checks
# only the mirror's own context and Dockerfile, so a makefile that publishes nothing but a tool mirror
# (no app `./Dockerfile`) can publish it.
override define export_head
$(export_tree); \
$(call image_block_each,export_contained,;); \
$(export_build_args)
endef

# BUILD_ARGS is an ALLOWLIST, because what it hands docker is part of the build. Allowed, and nothing else (any other word refuses, named):
#   --build-arg K=V (a K=V pair: a bare `--build-arg VAR` reads the environment; K not BUILDKIT_*,
#     which reconfigures the builder, e.g. BUILDKIT_SYNTAX swaps the frontend)
#   --label K=V   --target T   --progress P   (each also as `--opt=value`)   --pull   --no-cache
#   --build-context <name>=<src>: a path that resolves inside the commit (relative to this Makefile),
#     or `docker-image://<ref>@sha256:<digest>`, pinned by digest. Nothing fetched by name or over the
#     network (https, git, ssh, an unpinned image) is the commit's bytes.
#   --secret: from the ENVIRONMENT only, read as buildx reads it (CSV fields, keys in any case):
#     `env=<VAR>`, or `type=env` with `src=<VAR>`; VAR a variable name. Never a file, never an id
#     standing in for one: inside the commit a file secret is a committed secret, outside it is
#     working-tree bytes. An environment secret is allowed by design: a secret is a build input, not
#     image content, unless the Dockerfile writes it into a layer.
# Not --platform: PLATFORMS is the one home for architectures, because only PLATFORMS' platforms are
# scanned before the digest is promoted (a `--platform` here would add an unscanned image to the index).
override define export_build_args
( set -f; set -- $(call sqw,$(BUILD_ARGS)); \
  bad() { echo "REFUSING: BUILD_ARGS passes $$1, which is not in the image block's BUILD_ARGS allowlist: $$2"; exit 1; }; \
  dash() { case "$$2" in -*) bad "$$1 $$2" "a value that starts with - is read as another option" ;; esac; }; \
  while [ $$# -gt 0 ]; do o=$$1; shift; \
  case "$$o" in \
    --pull|--no-cache) continue ;; \
    --*=-*) bad "$$o" "a value that starts with - is read as another option" ;; \
    --platform|--platform=*) bad "$$o" "set PLATFORMS above the image block instead: only PLATFORMS' platforms are scanned before the image is promoted" ;; \
    --build-arg=?*) a=$${o#*=} ;; \
    --build-arg) [ $$# -gt 0 ] || bad "$$o" "it needs K=V"; dash "$$o" "$$1"; a=$$1; shift ;; \
    --label=?*|--target=?*|--progress=?*) continue ;; \
    --label|--target|--progress) [ $$# -gt 0 ] || bad "$$o" "it needs a value"; dash "$$o" "$$1"; shift; continue ;; \
    --build-context|--secret) [ $$# -gt 0 ] || bad "$$o" "it needs a value"; dash "$$o" "$$1"; v=$$1; shift ;; \
    --push|--push=*|--output|--output=*|-o|-o?*|--load=*) bad "$$o" "it publishes or writes the image before it is scanned; the block pushes after the scan" ;; \
    --build-context=?*|--secret=?*) v=$${o#*=}; o=$${o%%=*} ;; \
    *) bad "$$o" "the allowed words are --build-arg K=V --label --target --pull --no-cache --progress, a --build-context in the commit or docker-image://<ref>@sha256:<digest>, and a --secret from the environment (id=<id>,env=<VAR>)" ;; \
  esac; \
  case "$$o" in --build-arg*) \
    case "$$a" in \
      BUILDKIT_*) bad "--build-arg $$a" "a BUILDKIT_ argument reconfigures the builder itself (BUILDKIT_SYNTAX swaps the frontend)" ;; \
      [A-Za-z_]*=*) k=$${a%%=*}; case "$$k" in *[!A-Za-z0-9_]*) bad "--build-arg $$a" "the name is [A-Za-z_][A-Za-z0-9_]*" ;; esac; continue ;; \
      *) bad "--build-arg $$a" "it is K=V: a bare name reads the value from the environment of whoever runs make" ;; \
    esac ;; \
  esac; \
  if [ "$$o" = --secret ]; then \
    printf '%s\n' "$$v" | awk '{ s = $$0; n = 0; f = ""; q = 0; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (q) { if (c == "\"") { if (substr(s, i + 1, 1) == "\"") { f = f c; i++ } else q = 0 } else f = f c } else if (c == "\"") q = 1; else if (c == ",") { F[++n] = f; f = "" } else f = f c } F[++n] = f; ty = ""; ev = ""; sr = ""; for (k = 1; k <= n; k++) { j = index(F[k], "="); key = tolower(j ? substr(F[k], 1, j - 1) : F[k]); val = j ? substr(F[k], j + 1) : ""; if (key == "type") ty = tolower(val); else if (key == "env") ev = val; else if (key == "src" || key == "source") sr = val } name = "^[A-Za-z_][A-Za-z0-9_]*$$"; if (ev != "") exit !(ev ~ name && (ty == "" || ty == "env")); exit !(ty == "env" && sr ~ name) }' && continue; \
    bad "--secret $$v" "a secret comes from the environment only, never a file: --secret id=<id>,env=<VARIABLE>"; \
  fi; \
  case "$$v" in ?*=*) ;; *) bad "--build-context $$v" "it is <name>=<source>" ;; esac; \
  p=$${v#*=}; \
  case "$$p" in \
    docker-image://*) printf '%s\n' "$$p" | grep -Eq '^docker-image://[^@[:space:]]+@sha256:[0-9a-f]{64}$$' && continue; \
      bad "--build-context $$v" "an image context is pinned by digest: docker-image://<ref>@sha256:<digest>" ;; \
    *://*|git@*|github.com/*|target:*) bad "--build-context $$v" "a context is a path in the commit or docker-image://<ref>@sha256:<digest>; a source fetched by name or over the network is not the commit's bytes" ;; \
  esac; \
  if [ -e "$$p" ] && r=$$(realpath -- "$$p" 2>/dev/null) && case "$$r/" in "$$root/"*) true ;; *) false ;; esac; then continue; fi; \
  bad "--build-context $$v" "$$p is not in commit "$(call sq,$(COMMIT))", so docker would build bytes the commit does not hold; give a path inside the repository, relative to this Makefile"; \
done )
endef

override define export_contained
for p in $(call sq,$(call img_context,$(1))) $(call sq,$(call img_dockerfile,$(1))); do \
  [ -e "$$p" ] && r=$$(realpath -- "$$p" 2>/dev/null) || { echo "REFUSING: $$p is not in commit "$(call sq,$(COMMIT))" (it is what "$(call sq,$(or $(1),the image))" builds from)"; exit 1; }; \
  case "$$r/" in "$$root/"*) ;; *) echo "REFUSING: $$p resolves to $$r, outside the repository: docker would follow it and build bytes commit "$(call sq,$(COMMIT))" does not hold"; exit 1 ;; esac; \
done
endef

# Back to this makefile's directory once every image is built and pushed, and the copy removed.
override define export_leave
cd $(call sq,$(CURDIR)); rm -rf "$$ctxdir"; ctxdir=
endef

# The candidate gate, used by every target that pushes: scan the exact bits just built, mount-only,
# and refuse the push on any fixable HIGH/CRITICAL (luxaudit >= 0.13.0 in LUXAUDIT_IMAGE or LUXAUDIT).
# `make audit`'s image leg reads what the registry already holds, so it can only clear AFTER a release,
# and as the gate it would deadlock. This is the gate.
# `/repo` is `$(CURDIR)`, this makefile's directory, never `$(PWD)`. luxaudit reads the repo's
# `.luxaudit.toml` from `/repo`, and `$(PWD)` is the CALLER's shell directory: `make -C <repo> release`
# run from another repo would scan with THAT repo's `[[ignore]]` list and pass what this one refuses.
override define scan_candidate
set -e; ref=$(call sq,$(or $(LUXAUDIT_IMAGE),$(LUXAUDIT))); \
if [ -z "$$ref" ]; then echo "REFUSING: set LUXAUDIT_IMAGE to the pinned luxaudit; the candidate must be scanned before it is pushed"; exit 2; fi; \
T=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$T"; [ -z "$${ctxdir:-}" ] || rm -rf "$$ctxdir"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
docker save $(call sq,$(1)) -o "$$T"; chmod 644 "$$T"; \
docker run --rm -v $(call sq,$(CURDIR)):/repo -v luxaudit-cache:/root/.cache/trivy -v "$$T":/candidate.tar:ro \
  "$$ref" --image-archive /candidate.tar --image-label $(call sq,$(1)) $${ib_ck_deps:+--with-dependencies}
endef

# Promote a PUSHED image by the digest that was scanned, never by its tag. A tag can move
# between the scan and the promotion (another push of the same name), and `imagetools create` from the
# tag would then publish bits nothing scanned. So ONE shell reads the image's digest once, refuses an
# empty or malformed one, pulls and scans EACH platform by `<repo>@sha256:<digest>`, and creates the
# immutable tags from that same `<repo>@sha256:<digest>`. Any finding stops it before the promotion.
#   $(1) the pushed ref  $(2) its repository (no tag)  $(3) the `-t <tag>` list to create
# `pull --platform` fetches one platform's image (an arm64 image is pulled and saved on an x86 host,
# never run) and `docker save --platform` (Docker >= 28) writes exactly that one. The local copy is
# removed before each pull: the classic image store refuses a second platform under one digest.
# In two halves, so every image is scanned before any is promoted: `promote_pin_scan` pins and
# scans ($(3) the shell variable holding the digest, `h` when empty), `promote_create` promotes.
# With more than one image each pins its own digest variable (`h_<name>`) and, once scanned, drops
# its local copy and its archive (the trap only cleans up after the last).
#   promote_pin_scan: $(1) the pushed ref  $(2) its repository (no tag)  $(3) the digest variable
#   promote_create:   $(1) the repository  $(2) the `-t <tag>` list to create  $(3) the digest variable
override define promote_pin_scan
set -e; ref=$(call sq,$(or $(LUXAUDIT_IMAGE),$(LUXAUDIT))); \
if [ -z "$$ref" ]; then echo "REFUSING: set LUXAUDIT_IMAGE to the pinned luxaudit; the image must be scanned before it is promoted"; exit 2; fi; \
$(or $(3),h)=$$(docker buildx imagetools inspect $(call sq,$(1)) --format '{{.Manifest.Digest.Encoded}}'); \
case "$$$(or $(3),h)" in ''|*[!0-9a-f]*) echo "REFUSING: could not read the digest of "$(call sq,$(1))"; nothing is promoted"; exit 1 ;; esac; \
pr=$(call sq,$(2)); T=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$T"; [ -z "$${ctxdir:-}" ] || rm -rf "$$ctxdir"; ( trap - HUP INT TERM; exec docker image rm "$$pr@sha256:$$$(or $(3),h)" ) >/dev/null 2>&1 || true' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
$(foreach p,$(or $(PLATFORM_LIST),host),docker image rm $(call sq,$(2))@sha256:$$$(or $(3),h) >/dev/null 2>&1 || true; docker pull -q $(if $(filter-out host,$(p)),--platform $(call sq,$(p)) )$(call sq,$(2))@sha256:$$$(or $(3),h); docker save $(if $(filter-out host,$(p)),--platform $(call sq,$(p)) )$(call sq,$(2))@sha256:$$$(or $(3),h) -o "$$T"; chmod 644 "$$T"; docker run --rm -v $(call sq,$(CURDIR)):/repo -v luxaudit-cache:/root/.cache/trivy -v "$$T":/candidate.tar:ro "$$ref" --image-archive /candidate.tar --image-label $(call sq,$(1) ($(p))) $${ib_ck_deps:+--with-dependencies}; )$(if $(3),rm -f "$$T"; docker image rm $(call sq,$(2))@sha256:$$$(3) >/dev/null 2>&1 || true; )
endef

override define promote_create
docker buildx imagetools create $(foreach t,$(2),-t $(call sq,$(t))) $(call sq,$(1))@sha256:$$$(or $(3),h)
endef

# Every build names its output (`--load`). On the fleet's shared builder (`buildx-setup`, driver
# `docker-container`) a build with no output writes only to the build cache: it warns, exits 0, and
# the tag the next line scans, pushes or runs does not exist. `--load` is a no-op on the `docker` driver.
# Every commit's deployable: build, scan, push `:sha-<commit>` (what a dev/demo stack pins) and move the
# `:dev` alias. NEVER the version tag: a dev deploy that pushed `:$(VERSION)` would overwrite the
# RELEASED tag prod pins with unreleased code.
# PLATFORMS set: the candidate is pushed, its digest pinned, every platform scanned by that digest,
# then `:sha-<commit>` and the alias both point at that one scanned digest.
# `:sha-<commit>` is published ONCE: no two builds are the same bytes (BUILD_TIMESTAMP, the package
# upgrade), so a rebuild would replace the image a running stack pins. Already in the registry, it is
# deployed as it is.
# One image ($(1) its name, empty for the one image of IMAGES empty): build + scan, then push.
override define publish_sha_build
docker build --load --provenance=false --target $(call sq,$(call img_target,$(1))) $(call sqw,$(BUILD_ARGS)) --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,$(1))) -t $(call sq,$(call img_sha,$(1))) $(call sq,$(call img_context,$(1))); \
$(call scan_candidate,$(call img_sha,$(1)))$(if $(1),; rm -f "$$T")
endef

override define publish_sha_push
docker push $(call sq,$(call img_sha,$(1))); \
docker tag $(call sq,$(call img_sha,$(1))) $(call sq,$(call img_alias,$(1))); docker push $(call sq,$(call img_alias,$(1)))
endef

override define publish_sha_multi_build
docker buildx build --platform $(call sq,$(PLATFORMS)) --push --provenance=false --target $(call sq,$(call img_target,$(1))) $(call sqw,$(BUILD_ARGS)) --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,$(1))) -t $(call sq,$(call img_candidate,$(1))) $(call sq,$(call img_context,$(1))); \
$(call promote_pin_scan,$(call img_candidate,$(1)),$(call img_base,$(1)),$(if $(1),h_$(1)))
endef

override define publish_sha_multi_push
$(call promote_create,$(call img_base,$(1)),$(call img_sha,$(1)) $(call img_alias,$(1)),$(if $(1),h_$(1)))
endef

override define publish_sha_single
$(call publish_sha_build,); \
$(call publish_sha_push,)
endef

override define publish_sha_multi
$(call publish_sha_multi_build,)\
$(call publish_sha_multi_push,)
endef

# IMAGES empty: the one image, and already published it is deployed as it is.
override define publish_sha_one
if docker manifest inspect $(call sq,$(SHA_IMAGE)) >/dev/null 2>&1; then \
  echo $(call sq,$(SHA_IMAGE))" is already published: one commit is one image, deployed as it is (not rebuilt)"; \
  exit 0; \
fi; \
out=$$(docker manifest inspect $(call sq,$(SHA_IMAGE)) 2>&1) || case "$$out" in \
  *[Nn]"o such manifest"*|*"manifest unknown"*) ;; \
  *) echo "REFUSING: cannot verify "$(call sq,$(SHA_IMAGE))" is unpublished: $$out"; exit 1 ;; \
esac; \
$(export_head); \
$(if $(PLATFORM_LIST),$(publish_sha_multi),$(publish_sha_single)); \
$(export_leave)
endef

# IMAGES set: an image whose `:sha-<commit>` is already published is skipped and deployed as it
# is (a run interrupted between two pushes resumes, never re-pushes). Every other image is built and
# scanned, and only when every scan has passed is any of them pushed.
override define publish_sha_todo
if docker manifest inspect $(call sq,$(call img_sha,$(1))) >/dev/null 2>&1; then \
  echo $(call sq,$(call img_sha,$(1)))" is already published: one commit is one image, deployed as it is (not rebuilt)"; \
else \
  out=$$(docker manifest inspect $(call sq,$(call img_sha,$(1))) 2>&1) || case "$$out" in \
    *[Nn]"o such manifest"*|*"manifest unknown"*) ;; \
    *) echo "REFUSING: cannot verify "$(call sq,$(call img_sha,$(1)))" is unpublished: $$out"; exit 1 ;; \
  esac; \
  todo="$$todo "$(call sq,$(1)); \
fi
endef

override image_block_todo = case " $$todo " in *" "$(call sq,$(1))" "*) $(call $(2),$(1)) ;; esac
override publish_sha_each_build = $(call image_block_todo,$(1),$(if $(PLATFORM_LIST),publish_sha_multi_build,publish_sha_build))
override publish_sha_each_push = $(call image_block_todo,$(1),$(if $(PLATFORM_LIST),publish_sha_multi_push,publish_sha_push))

override define publish_sha_images
todo=; \
$(call image_block_each,publish_sha_todo,;); \
if [ -z "$$todo" ]; then echo "every image of sha-"$(call sq,$(COMMIT))" is already published: deployed as they are"; exit 0; fi; \
$(export_head); \
$(call image_block_each,publish_sha_each_build,;); \
$(call image_block_each,publish_sha_each_push,;); \
$(export_leave)
endef

# Every target that pushes, pins or publishes STARTS with one inline guard, written into its
# recipe and not in a macro, because a macro is what code elsewhere can redefine (a goal-conditional
# include, a second `-f`, an untracked GNUmakefile). It uses only make's built-in functions and its
# own MAKE_COMMAND / MAKEFILE_LIST / MAKECMDGOALS (each origin-checked), and checks the FACT: make's
# own database (`make -pq` with the same goals, in a clean environment, on the tracked default
# makefile) defines every name the block sets INSIDE the block's lines (from its marker to its end
# marker) or the build core's (its marker to its end marker, above the block, same file;
# each marker and end marker exactly once in the file, a marker only with its version digit:
# a decoy pair of comment lines above the real core would make the core's range empty), no target- or
# pattern-specific value of one exists, no registry is re-set for a target the
# block runs, the recipe make runs is the block's, and make read no makefile the clean evaluation
# does not. SHELL / .SHELLFLAGS from outside and a tracing `-x` refuse, and BASH_ENV, ENV, SHELLOPTS and BASHOPTS never
# reach a recipe shell (`unexport`).
publish-sha: $(if $(PLATFORM_LIST),buildx-setup) ## Build + scan + PUSH this commit as :sha-<commit> (and move the :dev alias) — never the version
	@$(ib_run_snap)$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(and $(value gh_release_publish),$(value public_clean)),,$(error REFUSING: the image block (v38) publishes its public copy and its GitHub Release with the gh-release block (v4: gh_release_publish and public_clean), which this makefile does not define. Paste `luxarch --emit gh-release` directly below the image block))set -e; set -f; $(if $(filter-out default,$(origin MAKE_COMMAND)),echo "REFUSING: MAKE_COMMAND is set from outside the makefile"; exit 1; )$(if $(strip $(MAKEFILES)),echo "REFUSING: MAKEFILES is set so make read makefiles before this one that nobody committed or named: unset it"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )$(if $(filter-out default undefined,$(origin MAKECMDGOALS)),echo "REFUSING: MAKECMDGOALS is set from outside the makefile"; exit 1; )$(if $(filter command% environment%,$(origin SHELL) $(origin .SHELLFLAGS)),echo "REFUSING: SHELL or .SHELLFLAGS comes from the command line or the environment: the recipe would run in another shell"; exit 1; )$(if $(findstring x,$(filter-out --%,$(filter -%,$(.SHELLFLAGS)))),echo "REFUSING: .SHELLFLAGS traces the recipe (-x) and would print every value spliced into it"; exit 1; )\
	[ -z "$${BASH_ENV:-}$${ENV:-}" ] || { echo "REFUSING: BASH_ENV or ENV is set: a shell startup file ran before this recipe"; exit 1; }; case $$- in *x*) echo "REFUSING: the recipe shell traces its commands (-x) and would print every value spliced into it"; exit 1 ;; esac; \
	ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; \
	[ -n "$$ib_dm" ] && git ls-files --error-unmatch -- "$$ib_dm" >/dev/null 2>&1 || { \
	  echo "REFUSING: this directory's default makefile ($${ib_dm:-none}) is not tracked by git: what make reads first must be committed"; exit 1; }; \
	ib_ml='$(subst ','\'',$(MAKEFILE_LIST))'; set -- $$ib_ml; \
	[ "$$(cd "$$(dirname -- "$$1")" && pwd -P)/$$(basename -- "$$1")" = "$$(pwd -P)/$$ib_dm" ] || { \
	  echo "REFUSING: make read $$1 first and not this directory's default makefile ($$ib_dm): run make without -f"; exit 1; }; \
	ib_db=$$(env -i PATH="$$PATH" HOME="$$HOME" '$(subst ','\'',$(MAKE_COMMAND))' -pq -f "$$ib_dm" $(foreach g,$(MAKECMDGOALS),'$(subst ','\'',$(g))') 2>&1) || true; \
	printf '%s\n' "$$ib_db" | grep -q '^# Variables' && ! printf '%s\n' "$$ib_db" | grep -Eq '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' || { \
	  echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables) with these goals. make said: $$(printf '%s\n' "$$ib_db" | grep -E '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' | head -n 3 | tr '\n' ' ')"; exit 1; }; \
	ib_cml=$$(printf '%s\n' "$$ib_db" | sed -n 's/^MAKEFILE_LIST :*= *//p' | head -n 1); \
	for ib_x in $$ib_ml; do case " $$ib_cml " in *" $$ib_x "*) ;; *) \
	  echo "REFUSING: make read $$ib_x and a clean evaluation of $$ib_dm does not (a second -f): run make with the default makefile only"; exit 1 ;; esac; done; \
	ib_rl=$$(printf '%s\n' "$$ib_db" | awk -v t='$(subst ','\'',$@)' 'in_t && /^#  recipe to execute \(from / { s = $$0; sub(/^#  recipe to execute \(from \047/, "", s); f = s; sub(/\047, line [0-9]+\):$$/, "", f); l = s; sub(/^.*\047, line /, "", l); sub(/\):$$/, "", l); print f "|" l; exit } /^[^#\t ][^:]*:/ { in_t = (substr($$0, 1, length(t) + 1) == t ":") }'); \
	ib_bf=$${ib_rl%|*}; ib_rn=$${ib_rl##*|}; \
	[ -n "$$ib_rl" ] && [ -f "$$ib_bf" ] || { echo "REFUSING: make's database does not say where the recipe of "'$(subst ','\'',$@)'" is, so nothing proves it is the image block's"; exit 1; }; \
	set -- $$(awk '/^# luxarch:image-block asset v[0-9]/ { m = NR; nm++ } /^# luxarch:image-block end/ { e = NR; ne++ } /^# luxarch:build-core asset v[0-9]/ { cm = NR; ncm++ } /^# luxarch:build-core end/ { ce = NR; nce++ } /^# luxarch:gh-release asset v[0-9]/ { gm = NR; ngm++ } /^# luxarch:gh-release end/ { ge = NR; nge++ } /^# luxarch:dev-lane asset v[0-9]/ { dm = NR; ndm++ } /^# luxarch:dev-lane end/ { de = NR; nde++ } END { if (nm != 1 || ne != 1) { m = 0; e = 0 } if (ncm != 1 || nce != 1) { cm = 0; ce = 0 } if (ngm != 1 || nge != 1) { gm = 0; ge = 0 } if (ndm != 1 || nde != 1) { dm = 0; de = 0 } print m + 0 " " e + 0 " " cm + 0 " " ce + 0 " " gm + 0 " " ge + 0 " " dm + 0 " " de + 0 }' "$$ib_bf"); ib_m=$${1:-0}; ib_e=$${2:-0}; ib_cm=$${3:-0}; ib_ce=$${4:-0}; ib_gm=$${5:-0}; ib_ge=$${6:-0}; ib_dm=$${7:-0}; ib_de=$${8:-0}; \
	ib_lo=$$ib_m; ib_hi=$$ib_e; [ '$(subst ','\'',$@)' != gh-release ] || { ib_lo=$$ib_gm; ib_hi=$$ib_ge; }; [ "$$ib_m" -gt 0 ] && [ "$$ib_e" -gt "$$ib_m" ] && [ "$$ib_rn" -gt "$$ib_lo" ] && [ "$$ib_rn" -lt "$$ib_hi" ] || { \
	  echo "REFUSING: the recipe of "'$(subst ','\'',$@)'" make runs is $$ib_bf:$$ib_rn, which is not inside the block that ships it (gh-release: the gh-release block; every other target: the image block): a redefinition of the target replaced it"; exit 1; }; \
	[ "$$ib_cm" -gt 0 ] && [ "$$ib_ce" -gt "$$ib_cm" ] && [ "$$ib_ce" -lt "$$ib_m" ] || { \
	  echo "REFUSING: $$ib_bf has no build core directly above the image block (exactly one core marker and one core end marker in the file, both before the block's): the block's quoting and image names are the core's, and its guard checks them there. Paste luxarch --emit build-core above the block"; exit 1; }; \
	[ "$$ib_gm" -gt "$$ib_e" ] && [ "$$ib_ge" -gt "$$ib_gm" ] || { \
	  echo "REFUSING: $$ib_bf has no gh-release block below the image block (exactly one gh-release marker and one gh-release end marker in the file, both after the block's end): the release publishes its GitHub Release with it, and the guard checks its lines as the block's. Paste luxarch --emit gh-release below the block"; exit 1; }; \
	[ $(call sq,$(DEV_DEPLOY)) != compose ] || { [ "$$ib_dm" -gt "$$ib_e" ] && [ "$$ib_de" -gt "$$ib_dm" ]; } || { \
	  echo "REFUSING: $$ib_bf has no dev-lane block below the image block (exactly one dev-lane marker and one dev-lane end marker in the file, both after the block's end): dev-deploy and dev-pin run the compose dev lane's macros from it (v31), and the guard checks its lines as the block's. Paste luxarch --emit dev-lane below the block"; exit 1; }; \
	ib_nm=$$(awk -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" '(NR >= m && NR <= e || NR >= cm && NR <= ce || NR >= gm && NR <= ge || NR >= dm && NR <= de) && /^override / { s = $$0; sub(/^override +(define +)?/, "", s); sub(/[ \t:=+!?].*/, "", s); printf " %s", s } END { print " " }' "$$ib_bf"); \
	ib_bad=$$(printf '%s\n' "$$ib_db" | awk -v F="$$ib_bf" -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" -v names="$$ib_nm" -v tg='$(subst ','\'',release publish-sha release-public publish-mirror dev-deploy dev-pin gh-release $@ $(MAKECMDGOALS))' 'function bad(n, w, f, l) { if (index(names, " " n " ") && (w != "" || f != F || (l + 0 < m || l + 0 > e) && (l + 0 < cm || l + 0 > ce) && (l + 0 < gm || l + 0 > ge) && (l + 0 < dm || l + 0 > de))) printf "%s%s at %s:%s; ", n, (w != "" ? " (" w "-specific)" : ""), f, l; else if (w != "" && index(" REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY LUXAUDIT_IMAGE LUXAUDIT IMAGE_NAME PLATFORMS ", " " n " ") && reaches(sc)) printf "%s (%s-specific, %s) at %s:%s; ", n, w, sc, f, l } function reaches(p,   i, k, T, a, b) { k = split(tg, T, " "); i = index(p, "%"); for (a = 1; a <= k; a++) { if (i == 0 && T[a] == p) return 1; if (i > 0 && index(T[a], substr(p, 1, i - 1)) == 1 && length(T[a]) >= length(p) - 1 && substr(T[a], length(T[a]) - (length(p) - i) + 1) == substr(p, i + 1)) return 1 } return 0 } /^# Pattern-specific Variable Values/ { pat = 1 } /^# (Directories|Implicit Rules|Files)/ { pat = 0 } pat && /^[^#].* :$$/ { ph = $$0; sub(/ :$$/, "", ph) } /^# (makefile|\047override\047 directive|environment|environment under -e|command line|default|automatic)( \(from \047.*\047, line [0-9]+\))?$$/ { o = 1; f = ""; l = 0; if (match($$0, /\(from \047.*\047, line [0-9]+\)$$/)) { s = substr($$0, RSTART + 7, RLENGTH - 8); f = s; sub(/\047, line [0-9]+$$/, "", f); l = s; sub(/^.*\047, line /, "", l) } next } o && pat && /^# [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { sc = ph; bad($$2, "pattern", f, l); o = 0; next } o && /^[^#\t ][^:]*: [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { x = $$0; sc = x; sub(/:.*/, "", sc); sub(/^[^:]*: /, "", x); split(x, X, " "); bad(X[1], "target", f, l); o = 0; next } o && /^define [A-Za-z_]/ { bad($$2, "", f, l); o = 0; next } o && /^[A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { bad($$1, "", f, l); o = 0; next } { o = 0 }'); \
	[ -z "$$ib_bad" ] || { echo "REFUSING: make's own database (a clean evaluation with these goals) defines what the image block defines from outside the block: $${ib_bad%; }. The block's names are set inside it only."; exit 1; }; \
	$(require_registry); $(require_images)$(require_build_inputs)$(refuse_dirty_tree); $(require_scanner); \
	$(if $(IMAGE_LIST),$(publish_sha_images),$(publish_sha_one)); \
	echo "deploy it with:  make dev-deploy   (or: make dev-pin TAG=sha-"$(call sq,$(COMMIT))")"$(ib_unchanged)

# The tag on origin is compared, peeled, with the commit tagged here, so a local tag force-moved to
# HEAD and not pushed cannot hang the Release off origin's tag, another commit. `git ls-remote origin refs/tags/v<VERSION>^{}` (an annotated tag's commit; a lightweight tag is
# its own) must equal `v<VERSION>^{commit}` here, which `release` has already required to be HEAD. A
# standalone `make gh-release` after HEAD moved on compares with the local tag, the released commit.

# origin's `v<VERSION>`, peeled, is the commit tagged here (see the note above). gh-release
# and release-public both run it: a local tag moved onto another commit must not vouch for a
# re-pushed `:VERSION` that release-public would copy public.
override define require_origin_tag
rt=$$(git ls-remote origin $(call sq,refs/tags/v$(VERSION)) $(call sq,refs/tags/v$(VERSION)^{})) || { \
  echo "REFUSING: git ls-remote origin failed, so nothing proves v"$(call sq,$(VERSION))" is on origin at the released commit"; exit 1; }; \
o=$$(printf '%s\n' "$$rt" | awk -v r=$(call sq,refs/tags/v$(VERSION)) '$$2 == r "^{}" { p = $$1 } $$2 == r { t = $$1 } END { print (p != "" ? p : t) }'); \
[ -n "$$o" ] || { \
  echo "REFUSING: v"$(call sq,$(VERSION))" is not on origin; the GitHub Release hangs off the pushed tag:"; \
  echo "    git tag -a v"$(call sq,$(VERSION))" -m v"$(call sq,$(VERSION))" && git push origin v"$(call sq,$(VERSION)); exit 1; }; \
l=$$(git rev-parse -q --verify $(call sq,refs/tags/v$(VERSION)^{commit}) 2>/dev/null || true); \
[ -n "$$l" ] || { echo "REFUSING: v"$(call sq,$(VERSION))" is not tagged in this checkout, so nothing says which commit was released (git fetch --tags)"; exit 1; }; \
[ "$$o" = "$$l" ] || { \
  echo "REFUSING: origin's v"$(call sq,$(VERSION))" is commit $$o, but here v"$(call sq,$(VERSION))" is $$l, the commit released: the GitHub Release (and release-public's copy) would vouch for a commit that was not released. A released tag is never moved: bump VERSION and release again."; exit 1; }
endef

# Cut VERSION: the immutable release tag prod pins. Refuses when that version is ALREADY released, in
# the registry or as a git tag at another commit: a released version is never re-pushed, not even from
# its own commit (a rebuild is different bytes under a name prod already runs). Bump VERSION instead.
# A release pushes `:$(VERSION)` and nothing else. `:sha-<commit>` and the `:dev` alias are
# publish-sha's: pushed here, they would overwrite the sha a dev stack pins.
# PLATFORMS set: the same refusals first, then the candidate is pushed to REGISTRY, its digest
# pinned, every platform scanned by that digest, and `:$(VERSION)` created in RELEASE_REGISTRY from it.
# IMAGES set: every image's `:$(VERSION)` is refused if published, then every image is built and
# scanned, and pushed only after the last scan passed (one `set -e` shell): a failing scan of any
# image pushes none, so a release is refused whole.
override define release_build
docker build --load --provenance=false --target $(call sq,$(call img_target,$(1))) $(call sqw,$(BUILD_ARGS)) --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,$(1))) -t $(call sq,$(call img_version,$(1))) $(call sq,$(call img_context,$(1))); \
$(call scan_candidate,$(call img_version,$(1)))$(if $(1),; rm -f "$$T")
endef

override define release_push
docker push $(call sq,$(call img_version,$(1)))
endef

override define release_multi_build
docker buildx build --platform $(call sq,$(PLATFORMS)) --push --provenance=false --target $(call sq,$(call img_target,$(1))) $(call sqw,$(BUILD_ARGS)) --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,$(1))) -t $(call sq,$(call img_candidate,$(1))) $(call sq,$(call img_context,$(1))); \
$(call promote_pin_scan,$(call img_candidate,$(1)),$(call img_base,$(1)),$(if $(1),h_$(1)))
endef

override define release_multi_push
$(call promote_create,$(call img_base,$(1)),$(call img_version,$(1)),$(if $(1),h_$(1)))
endef

override define release_single
$(call image_block_each,release_build,;); \
$(call image_block_each,release_push,;)
endef

override define release_multi
$(call image_block_each,release_multi_build)\
$(call image_block_each,release_multi_push,;)
endef

# The whole gate before a release. The land queue's gate runs only the tests a change can reach
# (the check gate's `make land-gate`), so `make release` runs `make check` on the commit it releases,
# every leg, once its tag is proved to be HEAD and before anything is built, and refuses a red. The
# check gate's record of each leg that passed on this tree makes a commit already checked cost nothing.
# A red gate is released as FLEET-RELEASE-PROCESS §0 allows: every red leg the gate's own FAILED
# line names is in backticks in a list item under `## Known reds` in the one change_logs/<VERSION>.md
# HEAD commits, before the key of its escalation in this repo's LuxPM project (`<PROJECT>-<n>`, the
# project the committed .luxpm-receipt names). The check is per leg, the gate's own verdict: a rule's
# count cannot rise on the main line (the land check refuses it), and the release still scans every
# image it builds. Any other red refuses.
# The `audit` leg is judged as §0 judges it. Its image scan reads what the registry already
# holds, so a red there never holds the release that fixes it and is no known red to record. A red
# `audit` leg not recorded under `## Known reds` does not refuse: every image this release builds is
# scanned with luxaudit's dependency leg as well (`--with-dependencies`, which `ib_ck_deps` turns on in
# scan_candidate and promote_pin_scan), so the dependency leg and every ignore row are judged on what
# ships, and a finding refuses the push. A recorded `audit` leg releases as any recorded leg does.
# The gate's output files are removed on every exit, an interrupt included.
# It runs as make itself (MAKE_COMMAND, as make sets it), on this makefile, never `$(MAKE)`: a recipe
# line naming that runs even under `make -n`, which would release.
override define release_check
$(if $(filter-out default,$(origin MAKE_COMMAND)),$(error REFUSING: MAKE_COMMAND is set by the $(origin MAKE_COMMAND), so the gate make release runs first would not be make))echo "make check on v"$(call sq,$(VERSION))"'s commit before it is built (the whole gate: a red is not released)"; \
ib_ck_deps=; ib_ck_f=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$ib_ck_f" "$$ib_ck_f.rc" "$$ib_ck_f.kr"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; { ib_ck_r=0; $(call sq,$(MAKE_COMMAND)) --no-print-directory -C $(call sq,$(CURDIR)) -f $(call sq,$(abspath $(firstword $(MAKEFILE_LIST)))) check < /dev/null 2>&1 || ib_ck_r=$$?; echo "$$ib_ck_r" > "$$ib_ck_f.rc"; } | tee "$$ib_ck_f"; ib_ck_rc=$$(cat "$$ib_ck_f.rc" 2>/dev/null || echo 1); \
if [ "$$ib_ck_rc" != 0 ]; then \
  ib_ck_kr=$$(git ls-tree -r --name-only HEAD | awk -v n="change_logs/"$(call sq,$(VERSION))".md" '$$0 == n || substr($$0, length($$0) - length(n)) == "/" n'); \
  ib_ck_pj=$$(git show HEAD:.luxpm-receipt 2>/dev/null | tr -d '\r' | sed -n 's/^project: *\([A-Z][A-Z0-9]*\) *$$/\1/p' | head -n 1); \
  : > "$$ib_ck_f.kr"; if [ -n "$$ib_ck_kr" ] && [ "$$(printf '%s\n' "$$ib_ck_kr" | wc -l)" -eq 1 ]; then git show "HEAD:$$ib_ck_kr" > "$$ib_ck_f.kr"; else ib_ck_kr=; fi; \
  ib_ck_red=$$(sed -n 's/^✗ make check FAILED: *\(.*\) (every leg ran.*$$/\1/p' "$$ib_ck_f" | tail -n 1); ib_ck_miss=$$(awk -v kr="$$ib_ck_f.kr" -v pj="$$ib_ck_pj" 'function flush(   x, k, p, q, e) { x = item; item = ""; k = 0; while (match(substr(x, k + 1), /[A-Z][A-Z0-9]*-[0-9]+/)) { p = k + RSTART; e = p + RLENGTH; q = substr(x, p, RLENGTH); sub(/-.*/, "", q); if (pj != "" && q == pj && (p == 1 || substr(x, p - 1, 1) !~ /[A-Za-z0-9_.\/-]/) && substr(x, e, 1) !~ /[-A-Za-z0-9_]/) break; k = p + RLENGTH - 1; p = 0 } if (!p) return; x = substr(x, 1, p - 1); while (match(x, /`[^`]+`/)) { ok[substr(x, RSTART + 1, RLENGTH - 2)] = 1; x = substr(x, RSTART + RLENGTH) } } BEGIN { s = 0; fc = ""; fl = 0; cm = 0; item = ""; while ((getline l < kr) > 0) { sub(/\r$$/, "", l); t = l; sub(/^ ? ? ?/, "", t); if (fl) { u = t; sub(/[ \t]+$$/, "", u); if (substr(u, 1, 1) == fc && u ~ /^(`+|~+)$$/ && length(u) >= fl) fl = 0; continue } if (t ~ /^(```+|~~~+)/) { match(t, /^(`+|~+)/); fc = substr(t, 1, 1); fl = RLENGTH; flush(); continue } if (cm) { if (index(l, "-->")) cm = 0; continue } if (index(l, "<!--")) { if (!index(substr(l, index(l, "<!--") + 4), "-->")) cm = 1; flush(); continue } if (t ~ /^#+([ \t]|$$)/ || t ~ /^(=+|-+|\*\*\*+|___+)[ \t]*$$/) { flush(); s = (l ~ /^## Known reds( \([^)]*\))?[ \t]*$$/); continue } if (!s) continue; if (l ~ /^[ \t]*$$/) { flush(); continue } if (l ~ /^([-*+]|[0-9]+[.)]) /) { flush(); item = l; continue } if (item != "" && l ~ /^[ \t]/) item = item " " l; else flush() } flush() } /^✗ make check FAILED:/ { f = $$0; sub(/^✗ make check FAILED:/, "", f); sub(/ \(every leg ran.*$$/, "", f) } END { if (f == "") { print "(no leg: the gate printed no FAILED line)"; exit } n = split(f, L, " "); for (i = 1; i <= n; i++) if (!(L[i] in ok)) printf "%s ", L[i] }' "$$ib_ck_f"); \
  ib_ck_miss=" $$ib_ck_miss "; case "$$ib_ck_miss" in *" audit "*) ib_ck_deps=1; ib_ck_miss=$$(printf '%s' "$$ib_ck_miss" | sed 's/ audit / /g') ;; esac; ib_ck_miss=$$(printf '%s' "$$ib_ck_miss" | sed 's/^ *//; s/ *$$//'); \
  [ -z "$$ib_ck_miss" ] || { if [ -z "$$ib_ck_kr" ]; then echo "REFUSING: make check is red on v"$(call sq,$(VERSION))"'s commit (its legs above), and HEAD commits not exactly one change_logs/"$(call sq,$(VERSION))".md to record its red legs under ## Known reds, so nothing is built or pushed: fix the red, or record each red leg with its escalation (FLEET-RELEASE-PROCESS §0)"; elif [ -z "$$ib_ck_pj" ]; then echo "REFUSING: make check is red on v"$(call sq,$(VERSION))"'s commit (its legs above), and no committed .luxpm-receipt names this repo's LuxPM project, so no escalation key can be read, and nothing is built or pushed: fix the red, or commit the receipt (luxpm_issue_sync_receipt)"; else echo "REFUSING: make check is red on v"$(call sq,$(VERSION))"'s commit (its legs above), and $$ib_ck_kr at HEAD does not record the red leg(s) $$ib_ck_miss under ## Known reds (each leg in backticks in a list item, before its escalation's key in this repo's LuxPM project, $$ib_ck_pj-<n>), so nothing is built or pushed: fix the red, or record it (FLEET-RELEASE-PROCESS §0)"; fi; exit 1; }; \
  [ -z "$$ib_ck_deps" ] || echo "make check's audit leg is red and not recorded under ## Known reds: FLEET-RELEASE-PROCESS §0 holds no release on it, so each image this release builds is scanned with luxaudit's dependency leg as well (--with-dependencies), and a finding in either refuses its push"; \
  ib_ck_oth=$$(printf ' %s ' "$$ib_ck_red" | sed 's/ audit / /g; s/^ *//; s/ *$$//'); \
  if [ -z "$$ib_ck_deps" ]; then echo "make check is red on v"$(call sq,$(VERSION))"'s commit, and every red leg is recorded under ## Known reds in $$ib_ck_kr with its escalation: going on, as FLEET-RELEASE-PROCESS §0 allows"; \
  elif [ -n "$$ib_ck_oth" ]; then echo "make check is red on v"$(call sq,$(VERSION))"'s commit, and every red leg but audit ($$ib_ck_oth) is recorded under ## Known reds in $$ib_ck_kr with its escalation: going on, as FLEET-RELEASE-PROCESS §0 allows"; fi; \
fi; rm -f "$$ib_ck_f" "$$ib_ck_f.rc" "$$ib_ck_f.kr"; trap - EXIT; trap - HUP INT TERM
endef

# And, with PUBLIC_REGISTRY set, a version already public there: a new private `:$(VERSION)` would
# name other bits than the public one, and every copy is the released digest.
override define release_refuse
$(call refuse_published,$(call img_version,$(1)),Bump VERSION for a new release; deploy this commit to dev with make dev-deploy. If its GitHub Release is missing: make gh-release)$(if $(strip $(PUBLIC_REGISTRY)),; \
$(call refuse_published,$(call img_public,$(1)),A released version is immutable on the public registry too: bump VERSION.))
endef

release: $(if $(PLATFORM_LIST),buildx-setup) ## Cut VERSION: build + scan + PUSH :$(VERSION), then the GitHub Release, which `release-public` publishes instead when PUBLIC_REGISTRY is set (refuses an already-released VERSION)
	@$(ib_run_snap)$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(and $(value gh_release_publish),$(value public_clean)),,$(error REFUSING: the image block (v38) publishes its public copy and its GitHub Release with the gh-release block (v4: gh_release_publish and public_clean), which this makefile does not define. Paste `luxarch --emit gh-release` directly below the image block))set -e; set -f; $(if $(filter-out default,$(origin MAKE_COMMAND)),echo "REFUSING: MAKE_COMMAND is set from outside the makefile"; exit 1; )$(if $(strip $(MAKEFILES)),echo "REFUSING: MAKEFILES is set so make read makefiles before this one that nobody committed or named: unset it"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )$(if $(filter-out default undefined,$(origin MAKECMDGOALS)),echo "REFUSING: MAKECMDGOALS is set from outside the makefile"; exit 1; )$(if $(filter command% environment%,$(origin SHELL) $(origin .SHELLFLAGS)),echo "REFUSING: SHELL or .SHELLFLAGS comes from the command line or the environment: the recipe would run in another shell"; exit 1; )$(if $(findstring x,$(filter-out --%,$(filter -%,$(.SHELLFLAGS)))),echo "REFUSING: .SHELLFLAGS traces the recipe (-x) and would print every value spliced into it"; exit 1; )\
	[ -z "$${BASH_ENV:-}$${ENV:-}" ] || { echo "REFUSING: BASH_ENV or ENV is set: a shell startup file ran before this recipe"; exit 1; }; case $$- in *x*) echo "REFUSING: the recipe shell traces its commands (-x) and would print every value spliced into it"; exit 1 ;; esac; \
	ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; \
	[ -n "$$ib_dm" ] && git ls-files --error-unmatch -- "$$ib_dm" >/dev/null 2>&1 || { \
	  echo "REFUSING: this directory's default makefile ($${ib_dm:-none}) is not tracked by git: what make reads first must be committed"; exit 1; }; \
	ib_ml='$(subst ','\'',$(MAKEFILE_LIST))'; set -- $$ib_ml; \
	[ "$$(cd "$$(dirname -- "$$1")" && pwd -P)/$$(basename -- "$$1")" = "$$(pwd -P)/$$ib_dm" ] || { \
	  echo "REFUSING: make read $$1 first and not this directory's default makefile ($$ib_dm): run make without -f"; exit 1; }; \
	ib_db=$$(env -i PATH="$$PATH" HOME="$$HOME" '$(subst ','\'',$(MAKE_COMMAND))' -pq -f "$$ib_dm" $(foreach g,$(MAKECMDGOALS),'$(subst ','\'',$(g))') 2>&1) || true; \
	printf '%s\n' "$$ib_db" | grep -q '^# Variables' && ! printf '%s\n' "$$ib_db" | grep -Eq '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' || { \
	  echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables) with these goals. make said: $$(printf '%s\n' "$$ib_db" | grep -E '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' | head -n 3 | tr '\n' ' ')"; exit 1; }; \
	ib_cml=$$(printf '%s\n' "$$ib_db" | sed -n 's/^MAKEFILE_LIST :*= *//p' | head -n 1); \
	for ib_x in $$ib_ml; do case " $$ib_cml " in *" $$ib_x "*) ;; *) \
	  echo "REFUSING: make read $$ib_x and a clean evaluation of $$ib_dm does not (a second -f): run make with the default makefile only"; exit 1 ;; esac; done; \
	ib_rl=$$(printf '%s\n' "$$ib_db" | awk -v t='$(subst ','\'',$@)' 'in_t && /^#  recipe to execute \(from / { s = $$0; sub(/^#  recipe to execute \(from \047/, "", s); f = s; sub(/\047, line [0-9]+\):$$/, "", f); l = s; sub(/^.*\047, line /, "", l); sub(/\):$$/, "", l); print f "|" l; exit } /^[^#\t ][^:]*:/ { in_t = (substr($$0, 1, length(t) + 1) == t ":") }'); \
	ib_bf=$${ib_rl%|*}; ib_rn=$${ib_rl##*|}; \
	[ -n "$$ib_rl" ] && [ -f "$$ib_bf" ] || { echo "REFUSING: make's database does not say where the recipe of "'$(subst ','\'',$@)'" is, so nothing proves it is the image block's"; exit 1; }; \
	set -- $$(awk '/^# luxarch:image-block asset v[0-9]/ { m = NR; nm++ } /^# luxarch:image-block end/ { e = NR; ne++ } /^# luxarch:build-core asset v[0-9]/ { cm = NR; ncm++ } /^# luxarch:build-core end/ { ce = NR; nce++ } /^# luxarch:gh-release asset v[0-9]/ { gm = NR; ngm++ } /^# luxarch:gh-release end/ { ge = NR; nge++ } /^# luxarch:dev-lane asset v[0-9]/ { dm = NR; ndm++ } /^# luxarch:dev-lane end/ { de = NR; nde++ } END { if (nm != 1 || ne != 1) { m = 0; e = 0 } if (ncm != 1 || nce != 1) { cm = 0; ce = 0 } if (ngm != 1 || nge != 1) { gm = 0; ge = 0 } if (ndm != 1 || nde != 1) { dm = 0; de = 0 } print m + 0 " " e + 0 " " cm + 0 " " ce + 0 " " gm + 0 " " ge + 0 " " dm + 0 " " de + 0 }' "$$ib_bf"); ib_m=$${1:-0}; ib_e=$${2:-0}; ib_cm=$${3:-0}; ib_ce=$${4:-0}; ib_gm=$${5:-0}; ib_ge=$${6:-0}; ib_dm=$${7:-0}; ib_de=$${8:-0}; \
	ib_lo=$$ib_m; ib_hi=$$ib_e; [ '$(subst ','\'',$@)' != gh-release ] || { ib_lo=$$ib_gm; ib_hi=$$ib_ge; }; [ "$$ib_m" -gt 0 ] && [ "$$ib_e" -gt "$$ib_m" ] && [ "$$ib_rn" -gt "$$ib_lo" ] && [ "$$ib_rn" -lt "$$ib_hi" ] || { \
	  echo "REFUSING: the recipe of "'$(subst ','\'',$@)'" make runs is $$ib_bf:$$ib_rn, which is not inside the block that ships it (gh-release: the gh-release block; every other target: the image block): a redefinition of the target replaced it"; exit 1; }; \
	[ "$$ib_cm" -gt 0 ] && [ "$$ib_ce" -gt "$$ib_cm" ] && [ "$$ib_ce" -lt "$$ib_m" ] || { \
	  echo "REFUSING: $$ib_bf has no build core directly above the image block (exactly one core marker and one core end marker in the file, both before the block's): the block's quoting and image names are the core's, and its guard checks them there. Paste luxarch --emit build-core above the block"; exit 1; }; \
	[ "$$ib_gm" -gt "$$ib_e" ] && [ "$$ib_ge" -gt "$$ib_gm" ] || { \
	  echo "REFUSING: $$ib_bf has no gh-release block below the image block (exactly one gh-release marker and one gh-release end marker in the file, both after the block's end): the release publishes its GitHub Release with it, and the guard checks its lines as the block's. Paste luxarch --emit gh-release below the block"; exit 1; }; \
	[ $(call sq,$(DEV_DEPLOY)) != compose ] || { [ "$$ib_dm" -gt "$$ib_e" ] && [ "$$ib_de" -gt "$$ib_dm" ]; } || { \
	  echo "REFUSING: $$ib_bf has no dev-lane block below the image block (exactly one dev-lane marker and one dev-lane end marker in the file, both after the block's end): dev-deploy and dev-pin run the compose dev lane's macros from it (v31), and the guard checks its lines as the block's. Paste luxarch --emit dev-lane below the block"; exit 1; }; \
	ib_nm=$$(awk -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" '(NR >= m && NR <= e || NR >= cm && NR <= ce || NR >= gm && NR <= ge || NR >= dm && NR <= de) && /^override / { s = $$0; sub(/^override +(define +)?/, "", s); sub(/[ \t:=+!?].*/, "", s); printf " %s", s } END { print " " }' "$$ib_bf"); \
	ib_bad=$$(printf '%s\n' "$$ib_db" | awk -v F="$$ib_bf" -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" -v names="$$ib_nm" -v tg='$(subst ','\'',release publish-sha release-public publish-mirror dev-deploy dev-pin gh-release $@ $(MAKECMDGOALS))' 'function bad(n, w, f, l) { if (index(names, " " n " ") && (w != "" || f != F || (l + 0 < m || l + 0 > e) && (l + 0 < cm || l + 0 > ce) && (l + 0 < gm || l + 0 > ge) && (l + 0 < dm || l + 0 > de))) printf "%s%s at %s:%s; ", n, (w != "" ? " (" w "-specific)" : ""), f, l; else if (w != "" && index(" REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY LUXAUDIT_IMAGE LUXAUDIT IMAGE_NAME PLATFORMS ", " " n " ") && reaches(sc)) printf "%s (%s-specific, %s) at %s:%s; ", n, w, sc, f, l } function reaches(p,   i, k, T, a, b) { k = split(tg, T, " "); i = index(p, "%"); for (a = 1; a <= k; a++) { if (i == 0 && T[a] == p) return 1; if (i > 0 && index(T[a], substr(p, 1, i - 1)) == 1 && length(T[a]) >= length(p) - 1 && substr(T[a], length(T[a]) - (length(p) - i) + 1) == substr(p, i + 1)) return 1 } return 0 } /^# Pattern-specific Variable Values/ { pat = 1 } /^# (Directories|Implicit Rules|Files)/ { pat = 0 } pat && /^[^#].* :$$/ { ph = $$0; sub(/ :$$/, "", ph) } /^# (makefile|\047override\047 directive|environment|environment under -e|command line|default|automatic)( \(from \047.*\047, line [0-9]+\))?$$/ { o = 1; f = ""; l = 0; if (match($$0, /\(from \047.*\047, line [0-9]+\)$$/)) { s = substr($$0, RSTART + 7, RLENGTH - 8); f = s; sub(/\047, line [0-9]+$$/, "", f); l = s; sub(/^.*\047, line /, "", l) } next } o && pat && /^# [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { sc = ph; bad($$2, "pattern", f, l); o = 0; next } o && /^[^#\t ][^:]*: [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { x = $$0; sc = x; sub(/:.*/, "", sc); sub(/^[^:]*: /, "", x); split(x, X, " "); bad(X[1], "target", f, l); o = 0; next } o && /^define [A-Za-z_]/ { bad($$2, "", f, l); o = 0; next } o && /^[A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { bad($$1, "", f, l); o = 0; next } { o = 0 }'); \
	[ -z "$$ib_bad" ] || { echo "REFUSING: make's own database (a clean evaluation with these goals) defines what the image block defines from outside the block: $${ib_bad%; }. The block's names are set inside it only."; exit 1; }; \
	$(require_registry); $(require_images)$(require_build_inputs)$(refuse_dirty_tree); $(require_scanner); \
	$(call image_block_each,release_refuse,;); \
	t=$$(git rev-parse -q --verify $(call sq,refs/tags/v$(VERSION))"^{commit}" 2>/dev/null || true); \
	if [ -n "$$t" ] && [ "$$t" != "$$(git rev-parse HEAD)" ]; then \
	  echo "REFUSING: v"$(call sq,$(VERSION))" is already tagged at $$t, not HEAD: bump VERSION."; exit 1; \
	fi; \
	if [ "$$t" != "$$(git rev-parse HEAD)" ]; then \
	  echo "REFUSING: v"$(call sq,$(VERSION))" is not tagged at HEAD. Tag and push it first:"; \
	  echo "    git tag -a v"$(call sq,$(VERSION))" -m v"$(call sq,$(VERSION))" && git push origin v"$(call sq,$(VERSION)); exit 1; \
	fi; \
	$(release_check); \
	$(gh_release_preflight); \
	$(export_head); \
	$(if $(PLATFORM_LIST),$(release_multi),$(release_single)); \
	$(export_leave); \
	$(if $(strip $(PUBLIC_REGISTRY)),echo "The GitHub Release for v"$(call sq,$(VERSION))" follows the public copy: make release-public copies the release to "$(call sq,$(PUBLIC_REGISTRY))" and then publishes it",$(gh_release_publish)); \
	echo "released "$(call sq,$(call image_block_each,img_version))"; pin prod to TAG="$(call sq,$(VERSION))$(ib_unchanged)

# A PUBLIC copy of the release, for an image other people pull (a public collector on GHCR). Set
# `PUBLIC_REGISTRY := ghcr.io` above this block and the target exists; unset, there is none. It never
# builds: it pins the RELEASED `:$(VERSION)` by digest, rescans that digest on every platform (a CVE
# published since the release stops it) and copies it, so the public image is bit-identical to the
# one prod pins. Like `release` it refuses a version already public there, and only the registry's
# own not-found answer reads as unpublished.
# It refuses a dirty tree, as `release` does: the rescan reads this checkout's `.luxaudit.toml`, so
# an uncommitted `[[ignore]]` would clear it.
PUBLIC_REGISTRY ?=
PUBLIC_LATEST ?=
override PUBLIC_IMAGE := $(PUBLIC_REGISTRY)/$(if $(IMAGE_PRIMARY),$($(IMAGE_PRIMARY)_IMAGE_NAME),$(IMAGE_NAME)):$(VERSION)
override PUBLIC_LATEST_IMAGE := $(PUBLIC_REGISTRY)/$(if $(IMAGE_PRIMARY),$($(IMAGE_PRIMARY)_IMAGE_NAME),$(IMAGE_NAME)):latest

# IMAGES set: every image's checks first, every rescan next, the copies last.
# `make release-public PUBLIC_RESUME=1` resumes a copy that stopped part way, image by image: an
# image whose public `:$(VERSION)` exists must hold the digest just rescanned and only its `:latest`
# moves; an image whose public `:$(VERSION)` is absent is copied whole. Without it a public
# `:$(VERSION)` refuses, as always. It is one run's choice on this make's own command line: another
# origin, a parent make (MAKELEVEL) or an exported MAKEFLAGS naming it refuses. That check
# reads make's starting environment in /proc, so a resume runs on Linux only.
override IB_PUBLIC_RESUME = $(and $(filter command line,$(origin PUBLIC_RESUME)),$(filter 1,$(PUBLIC_RESUME)))
override define public_resume_gate
$(if $(filter-out undefined,$(origin PUBLIC_RESUME)),$(if $(filter-out command line,$(origin PUBLIC_RESUME)),echo "REFUSING: PUBLIC_RESUME is set in "$(call sq,$(origin PUBLIC_RESUME))": resuming a public copy is a choice for one run on the command line (make release-public PUBLIC_RESUME=1)"; exit 1; ,$(if $(IB_PUBLIC_RESUME),,echo "REFUSING: PUBLIC_RESUME="$(call sq,$(PUBLIC_RESUME))" is not 1"; exit 1; )))$(if $(IB_PUBLIC_RESUME),[ $(call sq,$(MAKELEVEL)) = 0 ] || { \
  echo "REFUSING: PUBLIC_RESUME came from a parent make (MAKELEVEL "$(call sq,$(MAKELEVEL))"): it is one run's choice on this make's own command line"; exit 1; }; \
ib_pe=$$(tr '\0' '\n' < /proc/$$PPID/environ) || { echo "REFUSING: PUBLIC_RESUME needs make's starting environment (/proc/$$PPID/environ) to tell this command line from an exported MAKEFLAGS"; exit 1; }; \
if printf '%s\n' "$$ib_pe" | grep -Eq '^(GNU)?MAKEFLAGS=.*PUBLIC_RESUME'; then echo "REFUSING: PUBLIC_RESUME is in an exported MAKEFLAGS: it is one run's choice on this make's own command line"; exit 1; fi; )
endef

override define public_seen
$(or $(if $(1),pv_$(1)),pv)=; \
if docker manifest inspect $(call sq,$(call img_public,$(1))) >/dev/null 2>&1; then $(or $(if $(1),pv_$(1)),pv)=1; \
elif out=$$(docker manifest inspect $(call sq,$(call img_public,$(1))) 2>&1); then $(or $(if $(1),pv_$(1)),pv)=1; \
else case "$$out" in *[Nn]"o such manifest"*|*"manifest unknown"*) ;; \
  *) echo "REFUSING: cannot verify whether "$(call sq,$(call img_public,$(1)))" is published: $$out"; exit 1 ;; esac; fi
endef

override define public_refuse
$(if $(IB_PUBLIC_RESUME),$(call public_seen,$(1)),$(call refuse_published,$(call img_public,$(1)),A released version is immutable: bump VERSION. If it holds the released digest (a copy that stopped before :latest): make release-public PUBLIC_RESUME=1)); \
docker manifest inspect $(call sq,$(call img_version,$(1))) >/dev/null 2>&1 || { \
  echo "REFUSING: "$(call sq,$(call img_version,$(1)))" is not released; run make release first (publish only what you released)"; exit 1; }
endef

# The copy is judged by what the released digest HOLDS, not by this checkout's settings.
# `imagetools create` copies the whole index, so PLATFORMS, changed since the release or empty, does not
# say what goes public, and a `:$(VERSION)` re-pushed after `make release` is not the release. The
# platforms are read from the digest itself (each image of an index, attestations aside; a single
# image, its own), every one is rescanned, and every one must carry an
# `org.opencontainers.image.revision` label (the canonical `BUILD_COMMIT`, short or full) naming the
# commit `v$(VERSION)` is tagged at here. A digest with no label, or another commit's, refuses.
# `public_clean` and `public_config_clean` (the gh-release block) refuse a digest that would publish a
# build attestation, or a platform's image whose config names the private registry.
#   $(1) the released ref  $(2) its repository (no tag)  $(3) the digest variable (`h` when empty)
override define public_pin_scan
set -e; ref=$(call sq,$(or $(LUXAUDIT_IMAGE),$(LUXAUDIT))); \
if [ -z "$$ref" ]; then echo "REFUSING: set LUXAUDIT_IMAGE to the pinned luxaudit; the image must be scanned before it is promoted"; exit 2; fi; \
$(or $(3),h)=$$(docker buildx imagetools inspect $(call sq,$(1)) --format '{{.Manifest.Digest.Encoded}}'); \
case "$$$(or $(3),h)" in ''|*[!0-9a-f]*) echo "REFUSING: could not read the digest of "$(call sq,$(1))"; nothing is promoted"; exit 1 ;; esac; \
$(call public_clean,$(1),$(2),$(3)); \
pr=$(call sq,$(2)); T=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$T"; [ -z "$${ctxdir:-}" ] || rm -rf "$$ctxdir"; ( trap - HUP INT TERM; exec docker image rm "$$pr@sha256:$$$(or $(3),h)" ) >/dev/null 2>&1 || true' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
rev=$$(git rev-parse -q --verify $(call sq,refs/tags/v$(VERSION)^{commit}) 2>/dev/null) || { \
  echo "REFUSING: v"$(call sq,$(VERSION))" is not tagged in this checkout, so nothing names the commit "$(call sq,$(1))" must be (git fetch --tags)"; exit 1; }; \
mt=$$(docker buildx imagetools inspect $(call sq,$(2))@sha256:$$$(or $(3),h) --format '{{.Manifest.MediaType}}') || { echo "REFUSING: could not read what "$(call sq,$(1))" holds; nothing is promoted"; exit 1; }; \
case "$$mt" in \
  *index*|*manifest.list*) \
    plats=$$(docker buildx imagetools inspect $(call sq,$(2))@sha256:$$$(or $(3),h) --format '{{range .Manifest.Manifests}}{{if index .Annotations "vnd.docker.reference.type"}}{{else if .Platform}}{{.Platform.OS}}/{{.Platform.Architecture}}{{if .Platform.Variant}}/{{.Platform.Variant}}{{end}} {{else}}none {{end}}{{end}}') && \
    revs=$$(docker buildx imagetools inspect $(call sq,$(2))@sha256:$$$(or $(3),h) --format '{{if eq (slice (printf "%T" .Image) 0 3) "map"}}{{range $$p, $$i := .Image}}{{or (index $$i.Config.Labels "org.opencontainers.image.revision") "-"}} {{end}}{{else}}{{or (index .Image.Config.Labels "org.opencontainers.image.revision") "-"}}{{end}}') ;; \
  *) \
    plats=$$(docker buildx imagetools inspect $(call sq,$(2))@sha256:$$$(or $(3),h) --format '{{.Image.OS}}/{{.Image.Architecture}}{{if .Image.Variant}}/{{.Image.Variant}}{{end}}') && \
    revs=$$(docker buildx imagetools inspect $(call sq,$(2))@sha256:$$$(or $(3),h) --format '{{if eq (slice (printf "%T" .Image) 0 3) "map"}}{{range $$p, $$i := .Image}}{{or (index $$i.Config.Labels "org.opencontainers.image.revision") "-"}} {{end}}{{else}}{{or (index .Image.Config.Labels "org.opencontainers.image.revision") "-"}}{{end}}') ;; \
esac || { echo "REFUSING: could not read the platforms and labels "$(call sq,$(1))" holds; nothing is promoted"; exit 1; }; \
case " $$plats " in *" none "*|*" / "*|"  ") echo "REFUSING: "$(call sq,$(1))" holds an image whose platform cannot be read, so it cannot be rescanned; nothing is promoted"; exit 1 ;; esac; \
[ "$$(echo $$plats | wc -w)" -eq "$$(echo $$revs | wc -w)" ] || { echo "REFUSING: "$(call sq,$(1))" holds $$(echo $$plats | wc -w) image(s) but $$(echo $$revs | wc -w) image config(s): nothing is promoted"; exit 1; }; \
for x in $$revs; do \
  case "$$x" in -|*[!0-9a-f]*) echo "REFUSING: an image of "$(call sq,$(1))" carries no org.opencontainers.image.revision label (it reads '$$x'), so nothing proves it is v"$(call sq,$(VERSION))"'s commit $$rev; nothing is promoted. Stamp it from BUILD_COMMIT (--doc FLEET-BUILD-DEPLOY-STANDARD)."; exit 1 ;; esac; \
  case "$$rev" in "$$x"*) [ $${#x} -ge 7 ] || { echo "REFUSING: an image of "$(call sq,$(1))" names its revision as '$$x', too short to name a commit; nothing is promoted"; exit 1; } ;; \
    *) echo "REFUSING: an image of "$(call sq,$(1))" was built from commit $$x, but v"$(call sq,$(VERSION))" is tagged at $$rev: the digest at :"$(call sq,$(VERSION))" is not the release; nothing is promoted"; exit 1 ;; esac; \
done; \
for p in $$plats; do \
  docker image rm $(call sq,$(2))@sha256:$$$(or $(3),h) >/dev/null 2>&1 || true; \
  docker pull -q --platform "$$p" $(call sq,$(2))@sha256:$$$(or $(3),h); \
  docker save --platform "$$p" $(call sq,$(2))@sha256:$$$(or $(3),h) -o "$$T"; chmod 644 "$$T"; \
  $(call public_config_clean,$(1)); \
  docker run --rm -v $(call sq,$(CURDIR)):/repo -v luxaudit-cache:/root/.cache/trivy -v "$$T":/candidate.tar:ro "$$ref" --image-archive /candidate.tar --image-label $(call sq,$(1))" ($$p)"; \
done; \
$(if $(3),rm -f "$$T"; docker image rm $(call sq,$(2))@sha256:$$$(3) >/dev/null 2>&1 || true; )
endef

override define public_scan
$(call public_pin_scan,$(call img_version,$(1)),$(call img_release,$(1)),$(if $(1),h_$(1)))
endef

# `PUBLIC_LATEST := 1` (empty, the default, leaves it alone) also moves the PUBLIC `:latest` to
# the digest just rescanned and copied, in the same `imagetools create`, so the alias never points at
# anything the copy did not. It is a human alias on the public registry, as `:dev` is in the private
# one: nothing of the fleet's pins it. Any other value refuses. It refuses, too, unless VERSION is
# the NEWEST release: the highest of origin's `v<digits.dots>` tags (`ls-remote --tags`), ordered as
# versions (SemVer and CalVer both order numerically, field by field), so re-publishing an older
# version cannot roll `:latest` back. That one publishes with `PUBLIC_LATEST=` on its command line.
override define public_gate
$(refuse_dirty_tree); \
$(require_origin_tag); \
case $(call sq,$(strip $(PUBLIC_LATEST))) in ''|1) ;; *) echo "REFUSING: PUBLIC_LATEST is empty or 1, not "$(call sq,$(PUBLIC_LATEST)); exit 1 ;; esac; \
if [ $(call sq,$(strip $(PUBLIC_LATEST))) = 1 ]; then \
  vt=$$(git ls-remote --tags --refs origin 'refs/tags/v*') || { echo "REFUSING: git ls-remote origin failed, so nothing proves v"$(call sq,$(VERSION))" is the newest release, and :latest is moved only to the newest"; exit 1; }; \
  top=$$(printf '%s\n' "$$vt" | sed -n 's|^[0-9a-f]*[[:space:]]*refs/tags/v\([0-9][0-9]*\(\.[0-9][0-9]*\)*\)$$|\1|p' | sort -V | tail -n 1); \
  [ "$$top" = $(call sq,$(VERSION)) ] || { \
    echo "REFUSING: PUBLIC_LATEST moves :latest only to the newest release, and origin's newest is v$${top:-<none>}, not v"$(call sq,$(VERSION))": publishing an older version must not roll :latest back. Publish it without PUBLIC_LATEST (make release-public PUBLIC_LATEST=)"; exit 1; }; \
fi
endef

ifneq ($(strip $(PUBLIC_REGISTRY)),)
release-public: ## Copy the RELEASED :$(VERSION) to $(PUBLIC_REGISTRY) by digest after rescanning it (run `make release` first)
	@$(ib_run_snap)$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(and $(value gh_release_publish),$(value public_clean)),,$(error REFUSING: the image block (v38) publishes its public copy and its GitHub Release with the gh-release block (v4: gh_release_publish and public_clean), which this makefile does not define. Paste `luxarch --emit gh-release` directly below the image block))set -e; set -f; $(if $(filter-out default,$(origin MAKE_COMMAND)),echo "REFUSING: MAKE_COMMAND is set from outside the makefile"; exit 1; )$(if $(strip $(MAKEFILES)),echo "REFUSING: MAKEFILES is set so make read makefiles before this one that nobody committed or named: unset it"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )$(if $(filter-out default undefined,$(origin MAKECMDGOALS)),echo "REFUSING: MAKECMDGOALS is set from outside the makefile"; exit 1; )$(if $(filter command% environment%,$(origin SHELL) $(origin .SHELLFLAGS)),echo "REFUSING: SHELL or .SHELLFLAGS comes from the command line or the environment: the recipe would run in another shell"; exit 1; )$(if $(findstring x,$(filter-out --%,$(filter -%,$(.SHELLFLAGS)))),echo "REFUSING: .SHELLFLAGS traces the recipe (-x) and would print every value spliced into it"; exit 1; )\
	[ -z "$${BASH_ENV:-}$${ENV:-}" ] || { echo "REFUSING: BASH_ENV or ENV is set: a shell startup file ran before this recipe"; exit 1; }; case $$- in *x*) echo "REFUSING: the recipe shell traces its commands (-x) and would print every value spliced into it"; exit 1 ;; esac; \
	ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; \
	[ -n "$$ib_dm" ] && git ls-files --error-unmatch -- "$$ib_dm" >/dev/null 2>&1 || { \
	  echo "REFUSING: this directory's default makefile ($${ib_dm:-none}) is not tracked by git: what make reads first must be committed"; exit 1; }; \
	ib_ml='$(subst ','\'',$(MAKEFILE_LIST))'; set -- $$ib_ml; \
	[ "$$(cd "$$(dirname -- "$$1")" && pwd -P)/$$(basename -- "$$1")" = "$$(pwd -P)/$$ib_dm" ] || { \
	  echo "REFUSING: make read $$1 first and not this directory's default makefile ($$ib_dm): run make without -f"; exit 1; }; \
	ib_db=$$(env -i PATH="$$PATH" HOME="$$HOME" '$(subst ','\'',$(MAKE_COMMAND))' -pq -f "$$ib_dm" $(foreach g,$(MAKECMDGOALS),'$(subst ','\'',$(g))') 2>&1) || true; \
	printf '%s\n' "$$ib_db" | grep -q '^# Variables' && ! printf '%s\n' "$$ib_db" | grep -Eq '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' || { \
	  echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables) with these goals. make said: $$(printf '%s\n' "$$ib_db" | grep -E '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' | head -n 3 | tr '\n' ' ')"; exit 1; }; \
	ib_cml=$$(printf '%s\n' "$$ib_db" | sed -n 's/^MAKEFILE_LIST :*= *//p' | head -n 1); \
	for ib_x in $$ib_ml; do case " $$ib_cml " in *" $$ib_x "*) ;; *) \
	  echo "REFUSING: make read $$ib_x and a clean evaluation of $$ib_dm does not (a second -f): run make with the default makefile only"; exit 1 ;; esac; done; \
	ib_rl=$$(printf '%s\n' "$$ib_db" | awk -v t='$(subst ','\'',$@)' 'in_t && /^#  recipe to execute \(from / { s = $$0; sub(/^#  recipe to execute \(from \047/, "", s); f = s; sub(/\047, line [0-9]+\):$$/, "", f); l = s; sub(/^.*\047, line /, "", l); sub(/\):$$/, "", l); print f "|" l; exit } /^[^#\t ][^:]*:/ { in_t = (substr($$0, 1, length(t) + 1) == t ":") }'); \
	ib_bf=$${ib_rl%|*}; ib_rn=$${ib_rl##*|}; \
	[ -n "$$ib_rl" ] && [ -f "$$ib_bf" ] || { echo "REFUSING: make's database does not say where the recipe of "'$(subst ','\'',$@)'" is, so nothing proves it is the image block's"; exit 1; }; \
	set -- $$(awk '/^# luxarch:image-block asset v[0-9]/ { m = NR; nm++ } /^# luxarch:image-block end/ { e = NR; ne++ } /^# luxarch:build-core asset v[0-9]/ { cm = NR; ncm++ } /^# luxarch:build-core end/ { ce = NR; nce++ } /^# luxarch:gh-release asset v[0-9]/ { gm = NR; ngm++ } /^# luxarch:gh-release end/ { ge = NR; nge++ } /^# luxarch:dev-lane asset v[0-9]/ { dm = NR; ndm++ } /^# luxarch:dev-lane end/ { de = NR; nde++ } END { if (nm != 1 || ne != 1) { m = 0; e = 0 } if (ncm != 1 || nce != 1) { cm = 0; ce = 0 } if (ngm != 1 || nge != 1) { gm = 0; ge = 0 } if (ndm != 1 || nde != 1) { dm = 0; de = 0 } print m + 0 " " e + 0 " " cm + 0 " " ce + 0 " " gm + 0 " " ge + 0 " " dm + 0 " " de + 0 }' "$$ib_bf"); ib_m=$${1:-0}; ib_e=$${2:-0}; ib_cm=$${3:-0}; ib_ce=$${4:-0}; ib_gm=$${5:-0}; ib_ge=$${6:-0}; ib_dm=$${7:-0}; ib_de=$${8:-0}; \
	ib_lo=$$ib_m; ib_hi=$$ib_e; [ '$(subst ','\'',$@)' != gh-release ] || { ib_lo=$$ib_gm; ib_hi=$$ib_ge; }; [ "$$ib_m" -gt 0 ] && [ "$$ib_e" -gt "$$ib_m" ] && [ "$$ib_rn" -gt "$$ib_lo" ] && [ "$$ib_rn" -lt "$$ib_hi" ] || { \
	  echo "REFUSING: the recipe of "'$(subst ','\'',$@)'" make runs is $$ib_bf:$$ib_rn, which is not inside the block that ships it (gh-release: the gh-release block; every other target: the image block): a redefinition of the target replaced it"; exit 1; }; \
	[ "$$ib_cm" -gt 0 ] && [ "$$ib_ce" -gt "$$ib_cm" ] && [ "$$ib_ce" -lt "$$ib_m" ] || { \
	  echo "REFUSING: $$ib_bf has no build core directly above the image block (exactly one core marker and one core end marker in the file, both before the block's): the block's quoting and image names are the core's, and its guard checks them there. Paste luxarch --emit build-core above the block"; exit 1; }; \
	[ "$$ib_gm" -gt "$$ib_e" ] && [ "$$ib_ge" -gt "$$ib_gm" ] || { \
	  echo "REFUSING: $$ib_bf has no gh-release block below the image block (exactly one gh-release marker and one gh-release end marker in the file, both after the block's end): the release publishes its GitHub Release with it, and the guard checks its lines as the block's. Paste luxarch --emit gh-release below the block"; exit 1; }; \
	[ $(call sq,$(DEV_DEPLOY)) != compose ] || { [ "$$ib_dm" -gt "$$ib_e" ] && [ "$$ib_de" -gt "$$ib_dm" ]; } || { \
	  echo "REFUSING: $$ib_bf has no dev-lane block below the image block (exactly one dev-lane marker and one dev-lane end marker in the file, both after the block's end): dev-deploy and dev-pin run the compose dev lane's macros from it (v31), and the guard checks its lines as the block's. Paste luxarch --emit dev-lane below the block"; exit 1; }; \
	ib_nm=$$(awk -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" '(NR >= m && NR <= e || NR >= cm && NR <= ce || NR >= gm && NR <= ge || NR >= dm && NR <= de) && /^override / { s = $$0; sub(/^override +(define +)?/, "", s); sub(/[ \t:=+!?].*/, "", s); printf " %s", s } END { print " " }' "$$ib_bf"); \
	ib_bad=$$(printf '%s\n' "$$ib_db" | awk -v F="$$ib_bf" -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" -v names="$$ib_nm" -v tg='$(subst ','\'',release publish-sha release-public publish-mirror dev-deploy dev-pin gh-release $@ $(MAKECMDGOALS))' 'function bad(n, w, f, l) { if (index(names, " " n " ") && (w != "" || f != F || (l + 0 < m || l + 0 > e) && (l + 0 < cm || l + 0 > ce) && (l + 0 < gm || l + 0 > ge) && (l + 0 < dm || l + 0 > de))) printf "%s%s at %s:%s; ", n, (w != "" ? " (" w "-specific)" : ""), f, l; else if (w != "" && index(" REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY LUXAUDIT_IMAGE LUXAUDIT IMAGE_NAME PLATFORMS ", " " n " ") && reaches(sc)) printf "%s (%s-specific, %s) at %s:%s; ", n, w, sc, f, l } function reaches(p,   i, k, T, a, b) { k = split(tg, T, " "); i = index(p, "%"); for (a = 1; a <= k; a++) { if (i == 0 && T[a] == p) return 1; if (i > 0 && index(T[a], substr(p, 1, i - 1)) == 1 && length(T[a]) >= length(p) - 1 && substr(T[a], length(T[a]) - (length(p) - i) + 1) == substr(p, i + 1)) return 1 } return 0 } /^# Pattern-specific Variable Values/ { pat = 1 } /^# (Directories|Implicit Rules|Files)/ { pat = 0 } pat && /^[^#].* :$$/ { ph = $$0; sub(/ :$$/, "", ph) } /^# (makefile|\047override\047 directive|environment|environment under -e|command line|default|automatic)( \(from \047.*\047, line [0-9]+\))?$$/ { o = 1; f = ""; l = 0; if (match($$0, /\(from \047.*\047, line [0-9]+\)$$/)) { s = substr($$0, RSTART + 7, RLENGTH - 8); f = s; sub(/\047, line [0-9]+$$/, "", f); l = s; sub(/^.*\047, line /, "", l) } next } o && pat && /^# [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { sc = ph; bad($$2, "pattern", f, l); o = 0; next } o && /^[^#\t ][^:]*: [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { x = $$0; sc = x; sub(/:.*/, "", sc); sub(/^[^:]*: /, "", x); split(x, X, " "); bad(X[1], "target", f, l); o = 0; next } o && /^define [A-Za-z_]/ { bad($$2, "", f, l); o = 0; next } o && /^[A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { bad($$1, "", f, l); o = 0; next } { o = 0 }'); \
	[ -z "$$ib_bad" ] || { echo "REFUSING: make's own database (a clean evaluation with these goals) defines what the image block defines from outside the block: $${ib_bad%; }. The block's names are set inside it only."; exit 1; }; \
	$(require_registry); $(require_images)$(require_build_inputs)$(public_gate); $(require_scanner); $(gh_release_preflight); $(public_resume_gate)\
	$(call image_block_each,public_refuse,;); \
	$(call image_block_each,public_scan)\
	$(if $(IB_PUBLIC_RESUME),$(call image_block_each,public_match,;); )\
	$(call image_block_each,public_copy,;); \
	$(gh_release_publish); \
	echo "published "$(call sq,$(call image_block_each,public_said,$(IMAGE_BLOCK_COMMA)))", the same digest"$(ib_unchanged)
endif

# ── A tool mirror: a pinned upstream tool image, tagged by the UPSTREAM version ──────────────────
# A repo that runs a third-party tool image (a browser-smoke runner FROM the upstream
# playwright image, plus the package that drives it) mirrors it into REGISTRY and pins it, so nothing
# pulls upstream at run time. Its immutable tag is the tool's version, not VERSION (it is rebuilt
# when the tool is bumped, never per release) and not a commit. A DECLARED mode, set above the block:
#   MIRROR_VERSION    := 1.48.0                 one literal, digits and dots: the tag, and the one
#                                               canonical home of the tool's version
#   MIRROR_IMAGE_NAME := luxardolabs/playwright
#   MIRROR_DOCKERFILE := Dockerfile.smoke       (default <context>/Dockerfile.mirror)
#   MIRROR_BUILD_CONTEXT := .                   (default .)   MIRROR_TARGET (default production)
# `make publish-mirror` refuses everything `publish-sha` refuses (a dirty tree, a registry from the
# shell, a value that is shell syntax, BUILD_ARGS outside its allowlist, a context or Dockerfile outside
# the commit), refuses a mirror tag already published (immutable: bump MIRROR_VERSION), builds from
# the commit with `--build-arg MIRROR_VERSION=<it>` (so the Dockerfile's `ARG MIRROR_VERSION` and the
# tag are one value), scans it, and only then pushes `$(REGISTRY)/<name>:<MIRROR_VERSION>`. A stack or
# a target pins MIRROR_IMAGE. `release` and `publish-sha` never touch it. It is built
# for this host's architecture (PLATFORMS is the app's).
MIRROR_VERSION       ?=
MIRROR_IMAGE_NAME    ?=
MIRROR_BUILD_CONTEXT ?= .
MIRROR_DOCKERFILE    ?= $(MIRROR_BUILD_CONTEXT)/Dockerfile.mirror
MIRROR_TARGET        ?= production
override MIRROR_IMAGE := $(REGISTRY)/$(MIRROR_IMAGE_NAME):$(MIRROR_VERSION)

override define require_mirror
$(if $(filter-out file override,$(origin MIRROR_VERSION)),echo "REFUSING: MIRROR_VERSION comes from the shell or the command line and not a makefile: declare it above the image block as one literal (MIRROR_VERSION := 1.48.0)"; exit 1; )\
printf '%s\n' $(call sq,$(MIRROR_VERSION)) | grep -Eqx '[0-9]+(\.[0-9]+)+' || { \
  echo "REFUSING: MIRROR_VERSION is the upstream tool's version as one literal of digits and dots (MIRROR_VERSION := 1.48.0), not '"$(call sq,$(MIRROR_VERSION))"'"; exit 1; }; \
[ -n $(call sq,$(strip $(MIRROR_IMAGE_NAME))) ] || { echo "REFUSING: set MIRROR_IMAGE_NAME above the image block (luxardolabs/<tool>)"; exit 1; }; \
case $(call sq,$(MIRROR_TARGET)) in ''|*[!A-Za-z0-9_.-]*) echo "REFUSING: MIRROR_TARGET is one stage name ([A-Za-z0-9_.-])"; exit 1 ;; esac; \
$(if $(filter $(strip $(MIRROR_IMAGE_NAME)),$(IMAGE_NAME) $(foreach i,$(IMAGE_LIST),$($(i)_IMAGE_NAME))),echo "REFUSING: MIRROR_IMAGE_NAME is an app image's name: a mirror is an image of its own"; exit 1; )\
$(if $(filter MIRROR,$(IMAGE_LIST)),echo "REFUSING: IMAGES lists MIRROR: that prefix is the tool mirror's settings"; exit 1; )\
[ $(call sq,$(MIRROR_IMAGE)) = $(call sq,$(REGISTRY)/$(MIRROR_IMAGE_NAME):$(MIRROR_VERSION)) ] || { \
  echo "REFUSING: the MIRROR_* settings are set BELOW the image block (or changed after it), so the mirror ref it computed is not theirs: set them above the block"; exit 1; }
endef

publish-mirror: ## Build + scan + PUSH the pinned tool mirror :$(MIRROR_VERSION) (the MIRROR_* settings above the block)
	@$(ib_run_snap)$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(and $(value gh_release_publish),$(value public_clean)),,$(error REFUSING: the image block (v38) publishes its public copy and its GitHub Release with the gh-release block (v4: gh_release_publish and public_clean), which this makefile does not define. Paste `luxarch --emit gh-release` directly below the image block))set -e; set -f; $(if $(filter-out default,$(origin MAKE_COMMAND)),echo "REFUSING: MAKE_COMMAND is set from outside the makefile"; exit 1; )$(if $(strip $(MAKEFILES)),echo "REFUSING: MAKEFILES is set so make read makefiles before this one that nobody committed or named: unset it"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )$(if $(filter-out default undefined,$(origin MAKECMDGOALS)),echo "REFUSING: MAKECMDGOALS is set from outside the makefile"; exit 1; )$(if $(filter command% environment%,$(origin SHELL) $(origin .SHELLFLAGS)),echo "REFUSING: SHELL or .SHELLFLAGS comes from the command line or the environment: the recipe would run in another shell"; exit 1; )$(if $(findstring x,$(filter-out --%,$(filter -%,$(.SHELLFLAGS)))),echo "REFUSING: .SHELLFLAGS traces the recipe (-x) and would print every value spliced into it"; exit 1; )\
	[ -z "$${BASH_ENV:-}$${ENV:-}" ] || { echo "REFUSING: BASH_ENV or ENV is set: a shell startup file ran before this recipe"; exit 1; }; case $$- in *x*) echo "REFUSING: the recipe shell traces its commands (-x) and would print every value spliced into it"; exit 1 ;; esac; \
	ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; \
	[ -n "$$ib_dm" ] && git ls-files --error-unmatch -- "$$ib_dm" >/dev/null 2>&1 || { \
	  echo "REFUSING: this directory's default makefile ($${ib_dm:-none}) is not tracked by git: what make reads first must be committed"; exit 1; }; \
	ib_ml='$(subst ','\'',$(MAKEFILE_LIST))'; set -- $$ib_ml; \
	[ "$$(cd "$$(dirname -- "$$1")" && pwd -P)/$$(basename -- "$$1")" = "$$(pwd -P)/$$ib_dm" ] || { \
	  echo "REFUSING: make read $$1 first and not this directory's default makefile ($$ib_dm): run make without -f"; exit 1; }; \
	ib_db=$$(env -i PATH="$$PATH" HOME="$$HOME" '$(subst ','\'',$(MAKE_COMMAND))' -pq -f "$$ib_dm" $(foreach g,$(MAKECMDGOALS),'$(subst ','\'',$(g))') 2>&1) || true; \
	printf '%s\n' "$$ib_db" | grep -q '^# Variables' && ! printf '%s\n' "$$ib_db" | grep -Eq '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' || { \
	  echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables) with these goals. make said: $$(printf '%s\n' "$$ib_db" | grep -E '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' | head -n 3 | tr '\n' ' ')"; exit 1; }; \
	ib_cml=$$(printf '%s\n' "$$ib_db" | sed -n 's/^MAKEFILE_LIST :*= *//p' | head -n 1); \
	for ib_x in $$ib_ml; do case " $$ib_cml " in *" $$ib_x "*) ;; *) \
	  echo "REFUSING: make read $$ib_x and a clean evaluation of $$ib_dm does not (a second -f): run make with the default makefile only"; exit 1 ;; esac; done; \
	ib_rl=$$(printf '%s\n' "$$ib_db" | awk -v t='$(subst ','\'',$@)' 'in_t && /^#  recipe to execute \(from / { s = $$0; sub(/^#  recipe to execute \(from \047/, "", s); f = s; sub(/\047, line [0-9]+\):$$/, "", f); l = s; sub(/^.*\047, line /, "", l); sub(/\):$$/, "", l); print f "|" l; exit } /^[^#\t ][^:]*:/ { in_t = (substr($$0, 1, length(t) + 1) == t ":") }'); \
	ib_bf=$${ib_rl%|*}; ib_rn=$${ib_rl##*|}; \
	[ -n "$$ib_rl" ] && [ -f "$$ib_bf" ] || { echo "REFUSING: make's database does not say where the recipe of "'$(subst ','\'',$@)'" is, so nothing proves it is the image block's"; exit 1; }; \
	set -- $$(awk '/^# luxarch:image-block asset v[0-9]/ { m = NR; nm++ } /^# luxarch:image-block end/ { e = NR; ne++ } /^# luxarch:build-core asset v[0-9]/ { cm = NR; ncm++ } /^# luxarch:build-core end/ { ce = NR; nce++ } /^# luxarch:gh-release asset v[0-9]/ { gm = NR; ngm++ } /^# luxarch:gh-release end/ { ge = NR; nge++ } /^# luxarch:dev-lane asset v[0-9]/ { dm = NR; ndm++ } /^# luxarch:dev-lane end/ { de = NR; nde++ } END { if (nm != 1 || ne != 1) { m = 0; e = 0 } if (ncm != 1 || nce != 1) { cm = 0; ce = 0 } if (ngm != 1 || nge != 1) { gm = 0; ge = 0 } if (ndm != 1 || nde != 1) { dm = 0; de = 0 } print m + 0 " " e + 0 " " cm + 0 " " ce + 0 " " gm + 0 " " ge + 0 " " dm + 0 " " de + 0 }' "$$ib_bf"); ib_m=$${1:-0}; ib_e=$${2:-0}; ib_cm=$${3:-0}; ib_ce=$${4:-0}; ib_gm=$${5:-0}; ib_ge=$${6:-0}; ib_dm=$${7:-0}; ib_de=$${8:-0}; \
	ib_lo=$$ib_m; ib_hi=$$ib_e; [ '$(subst ','\'',$@)' != gh-release ] || { ib_lo=$$ib_gm; ib_hi=$$ib_ge; }; [ "$$ib_m" -gt 0 ] && [ "$$ib_e" -gt "$$ib_m" ] && [ "$$ib_rn" -gt "$$ib_lo" ] && [ "$$ib_rn" -lt "$$ib_hi" ] || { \
	  echo "REFUSING: the recipe of "'$(subst ','\'',$@)'" make runs is $$ib_bf:$$ib_rn, which is not inside the block that ships it (gh-release: the gh-release block; every other target: the image block): a redefinition of the target replaced it"; exit 1; }; \
	[ "$$ib_cm" -gt 0 ] && [ "$$ib_ce" -gt "$$ib_cm" ] && [ "$$ib_ce" -lt "$$ib_m" ] || { \
	  echo "REFUSING: $$ib_bf has no build core directly above the image block (exactly one core marker and one core end marker in the file, both before the block's): the block's quoting and image names are the core's, and its guard checks them there. Paste luxarch --emit build-core above the block"; exit 1; }; \
	[ "$$ib_gm" -gt "$$ib_e" ] && [ "$$ib_ge" -gt "$$ib_gm" ] || { \
	  echo "REFUSING: $$ib_bf has no gh-release block below the image block (exactly one gh-release marker and one gh-release end marker in the file, both after the block's end): the release publishes its GitHub Release with it, and the guard checks its lines as the block's. Paste luxarch --emit gh-release below the block"; exit 1; }; \
	[ $(call sq,$(DEV_DEPLOY)) != compose ] || { [ "$$ib_dm" -gt "$$ib_e" ] && [ "$$ib_de" -gt "$$ib_dm" ]; } || { \
	  echo "REFUSING: $$ib_bf has no dev-lane block below the image block (exactly one dev-lane marker and one dev-lane end marker in the file, both after the block's end): dev-deploy and dev-pin run the compose dev lane's macros from it (v31), and the guard checks its lines as the block's. Paste luxarch --emit dev-lane below the block"; exit 1; }; \
	ib_nm=$$(awk -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" '(NR >= m && NR <= e || NR >= cm && NR <= ce || NR >= gm && NR <= ge || NR >= dm && NR <= de) && /^override / { s = $$0; sub(/^override +(define +)?/, "", s); sub(/[ \t:=+!?].*/, "", s); printf " %s", s } END { print " " }' "$$ib_bf"); \
	ib_bad=$$(printf '%s\n' "$$ib_db" | awk -v F="$$ib_bf" -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" -v names="$$ib_nm" -v tg='$(subst ','\'',release publish-sha release-public publish-mirror dev-deploy dev-pin gh-release $@ $(MAKECMDGOALS))' 'function bad(n, w, f, l) { if (index(names, " " n " ") && (w != "" || f != F || (l + 0 < m || l + 0 > e) && (l + 0 < cm || l + 0 > ce) && (l + 0 < gm || l + 0 > ge) && (l + 0 < dm || l + 0 > de))) printf "%s%s at %s:%s; ", n, (w != "" ? " (" w "-specific)" : ""), f, l; else if (w != "" && index(" REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY LUXAUDIT_IMAGE LUXAUDIT IMAGE_NAME PLATFORMS ", " " n " ") && reaches(sc)) printf "%s (%s-specific, %s) at %s:%s; ", n, w, sc, f, l } function reaches(p,   i, k, T, a, b) { k = split(tg, T, " "); i = index(p, "%"); for (a = 1; a <= k; a++) { if (i == 0 && T[a] == p) return 1; if (i > 0 && index(T[a], substr(p, 1, i - 1)) == 1 && length(T[a]) >= length(p) - 1 && substr(T[a], length(T[a]) - (length(p) - i) + 1) == substr(p, i + 1)) return 1 } return 0 } /^# Pattern-specific Variable Values/ { pat = 1 } /^# (Directories|Implicit Rules|Files)/ { pat = 0 } pat && /^[^#].* :$$/ { ph = $$0; sub(/ :$$/, "", ph) } /^# (makefile|\047override\047 directive|environment|environment under -e|command line|default|automatic)( \(from \047.*\047, line [0-9]+\))?$$/ { o = 1; f = ""; l = 0; if (match($$0, /\(from \047.*\047, line [0-9]+\)$$/)) { s = substr($$0, RSTART + 7, RLENGTH - 8); f = s; sub(/\047, line [0-9]+$$/, "", f); l = s; sub(/^.*\047, line /, "", l) } next } o && pat && /^# [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { sc = ph; bad($$2, "pattern", f, l); o = 0; next } o && /^[^#\t ][^:]*: [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { x = $$0; sc = x; sub(/:.*/, "", sc); sub(/^[^:]*: /, "", x); split(x, X, " "); bad(X[1], "target", f, l); o = 0; next } o && /^define [A-Za-z_]/ { bad($$2, "", f, l); o = 0; next } o && /^[A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { bad($$1, "", f, l); o = 0; next } { o = 0 }'); \
	[ -z "$$ib_bad" ] || { echo "REFUSING: make's own database (a clean evaluation with these goals) defines what the image block defines from outside the block: $${ib_bad%; }. The block's names are set inside it only."; exit 1; }; \
	$(require_mirror); $(require_registry); $(require_images)$(require_build_inputs)$(refuse_dirty_tree); $(require_scanner); \
	$(call refuse_published,$(MIRROR_IMAGE),A mirror tag is immutable: bump MIRROR_VERSION to mirror another upstream version.); \
	$(export_tree); \
	$(call export_contained,MIRROR); \
	$(export_build_args); \
	docker build --load --provenance=false --target $(call sq,$(call img_target,MIRROR)) $(call sqw,$(BUILD_ARGS)) --build-arg $(call sq,MIRROR_VERSION=$(MIRROR_VERSION)) --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,MIRROR)) -t $(call sq,$(MIRROR_IMAGE)) $(call sq,$(call img_context,MIRROR)); \
	$(call scan_candidate,$(MIRROR_IMAGE)); \
	docker push $(call sq,$(MIRROR_IMAGE)); \
	$(export_leave); \
	echo "mirrored "$(call sq,$(MIRROR_IMAGE))": pin it as MIRROR_IMAGE"$(ib_unchanged)

# ── Point an environment at a build ─────────────────────────────────────────────────────────────
# A NEW tag per build has to reach the stack, so the block pins it: PERSISTED into .env.<env>, because
# the stack comes back after a reboot from that file (`${TAG:?}`), not from the deploying shell.
# Exactly ONE line of it is rewritten in place; nothing else is read, printed or reordered (secrets).
# `prod-deploy` takes the same call for `.env.prod`; its transport is its own.

TAG ?= sha-$(COMMIT)

# Which compose profiles the dev stack runs. Where every service carries `profiles:`, a bare `up -d`
# selects NO service and exits 0, so declare it ONE of two ways (`repo.compose_up_selects_services`):
#   - COMPOSE_PROFILES=<profiles> in .env.dev, declared in the committed .env.example (leave this empty);
#   - or set the profiles above this block: `DEV_PROFILES := dev`. A `--profile` REPLACES the
#     env file's COMPOSE_PROFILES, so list every profile the dev stack needs.
# A service with no `profiles:` starts either way.
DEV_PROFILES ?=

# The env file the dev stack runs with, and the one `dev-pin` writes `TAG=` into. One stack needs
# nothing; a second (its own profile, env file and credentials) deploys with
#   make dev-deploy DEV_ENV_FILE=.env.dev-b DEV_PROFILES=dev-b SMOKE_CONTAINERS=<its containers>
# (`dev-deploy`'s sub-makes inherit the command line, and smoke reads the same file by default).
DEV_ENV_FILE ?= .env.dev

# The repo's own preconditions for a dev deploy, as make targets (`DEV_DEPLOY_CHECKS :=
# dev-front-pinned`): each a .PHONY target with a recipe of its own, declared in a makefile. dev-pin
# runs them inside its one `set -e` shell, after the main-checkout check and before anything is
# pinned, migrated or restarted; dev-deploy runs them first too, before it builds. A failed one
# refuses. A prerequisite (`dev-pin: dev-front-pinned`) is not one: under `make -i` (MAKEFLAGS=i,
# .IGNORE) make enters the recipe after a failed prerequisite. Under -i (or a bare .IGNORE), or with a
# check listed under .IGNORE, which would read a failed check as passed, it refuses: dev-deploy before
# it builds or pushes. Set from the shell or the command line, it refuses.
DEV_DEPLOY_CHECKS ?=

# `dev-pin` waits for the stack: running, and healthy where a service has a healthcheck, so `smoke`
# never probes a proxy whose app is not listening yet. Seconds to wait before failing the deploy:
DEV_WAIT_TIMEOUT ?= 120

# The compose services recreated when their bind-mounted config changed (the dev-lane block's
# dev_recreate, pasted below this block). The dev lane's own settings (DEV_COMPOSE_FILE, DEV_SETTLE)
# are in that block, which only the compose lane needs: under DEV_DEPLOY := kustomize or none no
# target refuses without it.
DEV_RECREATE ?=

# After dev-pin's checks and before `TAG=` is written, `dev-deploy` (dev-pin with DEV_PIN_MIGRATE=1)
# runs DEV_MIGRATE once in a throwaway container of DEV_MIGRATE_SERVICE at the new TAG (`compose run
# --rm --no-deps`, its fixed addresses dropped, after `up -d --no-recreate --wait` of what it needs);
# a failure writes and restarts nothing. First, dev-pin (a rollback too) asks compose whether it
# would recreate a network the stack is attached to, and refuses (the dev-lane block's dev_networks).
# Default: `alembic upgrade head` when the first image's
# context holds alembic.ini, in the first service running that image; a rollback does not migrate.
# Why and how: --doc FLEET-BUILD-DEPLOY-STANDARD, "A dev deploy: every check first, the schema before the code".
DEV_MIGRATE ?= $(if $(wildcard $(call img_context,$(IMAGE_PRIMARY))/alembic.ini),alembic upgrade head)
DEV_MIGRATE_SERVICE ?=
DEV_PIN_MIGRATE ?=

# Where the dev stack runs. `compose` (the default) is the stack above: `dev-pin` writes `TAG=` into
# DEV_ENV_FILE and restarts compose. `kustomize` is a Kubernetes dev cluster (FLEET-BUILD-DEPLOY-STANDARD,
# "Kubernetes (kustomize)"): the dev overlay DEV_OVERLAY pins each image the block publishes as
# `newTag: __TAG__`, and `dev-pin`, after the same checks, renders it AS COMMITTED (`git archive
# HEAD`, then `kubectl kustomize`), requires every `image:` naming one of those images to be exactly
# `:__TAG__`, substitutes TAG into the rendered copy (the tracked overlay is never written, so the
# next build's tree stays clean), refuses any `__X__` placeholder still left, applies it, and waits on
# each workload it applied, in its namespace (rollout, a Job's completion, a Pod's readiness).
# DEV_PRE_OVERLAYS are committed kustomizations applied, in order, before DEV_OVERLAY: what must
# exist or finish before the app rolls out (a Secret, the migration Job, cluster-scoped config). Each
# is rendered from HEAD with the same checks (an image the block publishes runs only at `:__TAG__`; no
# `__X__` placeholder left), every overlay renders and passes them before any is applied, and each is
# applied and waited on before the next: a Job that does not complete prints its logs and stops the
# deploy before the app's rollout. DEV_KUSTOMIZE renders on this machine; DEV_KUBECTL talks to the
# cluster and reads every manifest on its stdin, so it can be a kubectl on another host
# (`DEV_KUBECTL := ssh <node> kubectl`), or a local one with `--context <ctx>`.
# `DEV_DEPLOY := none`: this makefile deploys no dev stack, only a tool mirror (`publish-mirror`).
# `dev-deploy` and `dev-pin` then refuse and run nothing, so there is no deploy to probe
# (`repo.stack_smoke_wired`) and no `compose up` to judge (`repo.compose_up_selects_services`).
DEV_DEPLOY ?= compose
override IB_NO_STACK := DEV_DEPLOY is none: this makefile deploys no dev stack (it publishes a tool mirror only: make publish-mirror)
DEV_OVERLAY ?= k8s/overlays/dev
DEV_PRE_OVERLAYS ?=
# The overlays applied SERVER-SIDE, under DEV_FIELD_MANAGER as the owner of their fields
# (`apply --server-side --field-manager=<it> --force-conflicts`): cluster-scoped config another
# controller also writes (a k3s HelmChartConfig in kube-system, a storage operator's CRs). Each must
# be one of DEV_PRE_OVERLAYS or DEV_OVERLAY; every other overlay is applied client-side.
DEV_SERVER_SIDE ?=
DEV_FIELD_MANAGER ?=
DEV_KUSTOMIZE ?= kubectl kustomize
DEV_KUBECTL ?= kubectl

# The compose dev stack's Docker host: one `DEV_HOST := <host>` line in the committed Makefile, an ssh
# alias every coding machine resolves, or `local` (this shell's docker). `dev-pin` and `smoke` reach it
# as `DOCKER_HOST=ssh://<DEV_HOST>` (`private`: dev-pin's prerequisites and `publish-sha` stay on this
# machine). dev-pin writes nothing unless its value is that committed line (HEAD) exactly and the dev
# host reads this checkout at the same path (a probe file and the env file, by checksum over ssh). The
# stack publishes no host port (`repo.dev_host_declared`). A DEV_HOST from the shell is ignored.
DEV_HOST ?=
override IB_DEV_HOST = $(if $(filter file override,$(origin DEV_HOST)),$(strip $(DEV_HOST)))
override IB_AMBIENT_DOCKER_HOST := $(DOCKER_HOST)
# macOS's own make (3.81) stops reading at a line with two modifiers: it reads a refusal there instead.
ifneq ($(filter 3.%,$(MAKE_VERSION)),)
dev-pin smoke: export DOCKER_HOST = $(error REFUSING: GNU make $(MAKE_VERSION) is too old for this Makefile; it needs GNU make 4 or later. On macOS: brew install make; then run gmake)
else
dev-pin smoke: private export DOCKER_HOST = $(if $(filter-out local,$(IB_DEV_HOST)),ssh://$(IB_DEV_HOST),$(IB_AMBIENT_DOCKER_HOST))
endif

# A file with more than one `TAG=` line refuses (compose reads the LAST). One awk pass writes
# the file (awk ends every line it prints, so a last line with no newline is never joined to `TAG=`),
# and the rewrite is refused unless every line but `TAG=` is byte-for-byte what it was.
# The pin is judged by what COMPOSE resolves from the rewritten file, before it is written, as a
# reboot or `docker compose up` reads it: an `export TAG=` line, a `TAG=` below a line that uses
# `${TAG}`, or none at all would run the old tag or an invalid `…:` ref. `export TAG=`, `TAG = …` and
# `TAG: …` (after a BOM too) are TAG lines, rewritten in place as `TAG=<t>` (`TAG: <t>`, a BOM kept),
# and `config --images` reads the copy in an EMPTY environment (PATH, HOME, DOCKER_HOST / DOCKER_CONFIG /
# DOCKER_CONTEXT only), because a reboot has no shell: make exports every command-line variable, so
# `make dev-pin TAG=… REGISTRY=…` would otherwise resolve a `${REGISTRY}` the file does not hold.
# Nothing is written unless, of the images resolved, every one in a checked repository runs `:<t>`
# (a second service pinned by `${WORKER_TAG:-sha-old}` would run old bytes beside new) and at least
# one does. A checked image the stack does not run at all (a profile this stack leaves out) is fine.
# The stack is judged BY RESOLUTION: compose resolves the whole model (`config`) twice from the
# rewritten file, once in this deploy's own environment (what `up` runs now) and once as a reboot
# would (an empty environment: PATH, HOME and docker's own variables), and the two must be the SAME,
# byte for byte, but for `x-*` extension keys (at the top level, and directly under a service,
# network, volume, secret or config definition, where compose treats them as extensions; their
# anchored content shows where it is used) and a service's `build:` section (the image is built
# already, so a build argument cannot change what a reboot runs), unless that service's
# `pull_policy` is `build`: then `up` rebuilds, and its build arguments are compared too. A stated
# limit: with `pull_policy: missing` and the image absent locally while the registry is unreachable,
# `up` falls back to building, and those build arguments are not compared.
# Order counts: swapped `ports:` or reversed `command:` items differ. A difference refuses the pin,
# and the refusal prints nothing taken from the resolved model or from compose's messages (both carry
# values): only the NAMES of variables this deploy sets non-empty that the file does not, from
# `config --variables`, the file, and the pass-through `environment:` entries. A top-level secret or
# config read from the `environment:` resolves to its variable's name in the model, so compose is
# asked for those variables themselves, through a probe file holding one inert service
# (`profiles: [never]`, its own project name, so no `up` and no `--images` ever sees it): each must
# resolve non-empty after a reboot and the same as now. The verdict is the whole probe output, byte for
# byte (a PEM's later lines, a long value compose folds over several lines, all count); the variables
# are then compared one whole value at a time only to name the ones that differ. A name
# compose cannot interpolate (`MY.SECRET`, `1PW`) refuses: rename it to a plain identifier. When a resolution fails the refusal says which, and how to see why.
# prod-deploy judges only the node's own model: the node has no deploying shell.
#   $(1) the env file  $(2) the tag  $(3) the compose command, without --env-file (default
#   `docker compose`)  $(4) the image REPOSITORIES the pin checked, no tag (default: any image at `:<t>`)
#   $(5) optional: the directory standing in for the node, where the rewritten file is also written as
#   `.env`, because that is where the node holds it (a service's `env_file: .env` reads it there)
# $(6) optional: the NAME of a macro run after every check, before the write ("$$tmp" is the copy)
override define pin_env_tag
umask 077; f=$(call sq,$(1)); t=$(call sq,$(2)); b=$$(printf '\357\273\277'); \
[ -f "$$f" ] || { echo "$$f is missing — copy .env.example and fill it in first"; exit 1; }; \
n=$$(grep -cE "^($$b)?[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*[=:]" "$$f" || true); \
[ "$$n" -le 1 ] || { echo "refusing: $$f has more than one TAG= line ($$n; a line of a multi-line quoted value that starts with TAG= counts too), and compose reads the last: keep one (nothing written)"; exit 1; }; \
tmp=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$tmp" "$$tmp.err" "$$tmp.now" "$$tmp.boot" "$$tmp.a" "$$tmp.b" "$$tmp.probe.yml" "$$tmp.pb" "$$tmp.pn" "$$tmp.vb" "$$tmp.vn"; [ -z "$${pindir:-}" ] || rm -rf "$$pindir"; [ -z "$${rf:-}" ] || rm -f "$$rf"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
awk -v t="$$t" -v b="$$b" '{ p = ""; l = $$0; if (index(l, b) == 1) { p = b; l = substr(l, length(b) + 1) } } l ~ /^[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*[=:]/ && !d { sub(/^[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*/, "", l); print p (substr(l, 1, 1) == ":" ? "TAG: " : "TAG=") t; d=1; next} {print} END {if (!d) print "TAG=" t}' "$$f" > "$$tmp"; \
[ -s "$$tmp" ] || { echo "refusing to write an empty $$f"; exit 1; }; \
[ "$$(grep -vE "^($$b)?[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*[=:]" "$$f")" = "$$(grep -vE "^($$b)?[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*[=:]" "$$tmp")" ] || \
  { echo "refusing: rewriting $$f would change a line other than TAG= (nothing written)"; exit 1; }; \
grep -qxF -e "TAG=$$t" -e "TAG: $$t" -e "$$b""TAG=$$t" -e "$$b""TAG: $$t" "$$tmp" || { echo "refusing: TAG=$$t did not land on a line of its own in $$f"; exit 1; }; \
pin_resolve() { env -i PATH="$$PATH" HOME="$$HOME" $${DOCKER_HOST:+DOCKER_HOST="$$DOCKER_HOST"} $${DOCKER_CONFIG:+DOCKER_CONFIG="$$DOCKER_CONFIG"} $${DOCKER_CONTEXT:+DOCKER_CONTEXT="$$DOCKER_CONTEXT"} \
  docker compose $${nd:+-f "$$nd/compose.yml"} $(call sqw,$(3)) --env-file "$$tmp" config "$$@"; }; \
$(if $(strip $(5)),nd=$$pindir; cat "$$tmp" > "$$nd/.env",nd=); \
pin_unset_names() { sed -n -e 's/.*required variable \([A-Za-z_][A-Za-z0-9_]*\) is missing.*/\1/p' -e 's/.*The \\*"\([A-Za-z_][A-Za-z0-9_]*\)\\*" variable is not set.*/\1/p' "$$tmp.err" | sort -u; }; \
pin_unset() { \
  u=$$(pin_unset_names | tr '\n' ' '); \
  [ -z "$$u" ] || echo "Not set by $$f: $${u% }. A reboot resolves the stack from $$f alone, so a variable the Makefile exports or your shell sets is not there: define it in $$f (and a placeholder in .env.example)."; }; \
imgs=$$(pin_resolve --images 2>"$$tmp.err") || { \
  echo "refusing: $(if $(strip $(5)),the node's,the reboot's) resolution failed: compose cannot resolve the stack from $$f with TAG=$$t and nothing else (no shell variables; for prod-deploy, only what the node holds: compose.yml and this file as .env) (nothing written). Run: env -i PATH=\"\$$PATH\" HOME=\"\$$HOME\" docker compose $(if $(strip $(5)),-f compose.yml )--env-file "$$f" config, to see why (the reboot's environment; not printed here: compose's messages carry values)."; \
  pin_unset; exit 1; }; \
want=$(call sq,$(strip $(4))); \
if [ -n "$$want" ]; then \
  why=$$(printf '%s\n' "$$imgs" | awk -v repos="$$want" -v t="$$t" 'BEGIN { n = split(repos, R, " ") } { ref = $$0; dig = index(ref, "@"); if (dig) ref = substr(ref, 1, dig - 1); last = ref; sub(/.*\//, "", last); j = index(last, ":"); repo = ref; tag = ""; if (j) { tag = substr(last, j + 1); repo = substr(ref, 1, length(ref) - length(last) + j - 1) } for (k = 1; k <= n; k++) if (repo == R[k]) { seen = 1; if (dig || tag != t) { bad = bad " " $$0; if (!dig && tag == "") empty = 1 } } } END { if (!seen) { print "none"; exit 1 } if (bad != "") { print (empty ? "empty" : "other") bad; exit 1 } }') || true; \
else \
  why=; printf '%s\n' "$$imgs" | awk -v s=":$$t" 'length($$0) > length(s) && substr($$0, length($$0) - length(s) + 1) == s {f=1} END {exit !f}' || why=none; \
fi; \
if [ -n "$$why" ]; then \
  case "$$why" in \
    none) echo "refusing: with TAG=$$t in $$f, compose runs no image of $${want:-any repository} at :$$t (nothing written). It resolves:" ;; \
    *) echo "refusing: with TAG=$$t in $$f, compose would run $${why#* } (nothing written). It resolves:" ;; \
  esac; \
  printf '%s\n' "$$imgs" | sed 's/^/    /'; \
  case "$$why" in \
    empty*) echo "An image's tag is empty: a TAG= line must come before any line in $$f that uses \$${TAG}." ;; \
    other*) echo "Every service that runs a pinned image must take its tag from TAG (not a default or another variable)." ;; \
    *) echo "Name the pinned image with \$${TAG}, in compose.yml or above it in $$f, and set nothing it needs only in your shell." ;; \
  esac; pin_unset; exit 1; \
fi; \
pin_resolve > "$$tmp.boot" 2>/dev/null || { \
  echo "refusing: $(if $(strip $(5)),the node's,the reboot's) resolution failed: compose cannot resolve the stack from $$f, from the file alone (nothing written). Run: env -i PATH=\"\$$PATH\" HOME=\"\$$HOME\" docker compose $(if $(strip $(5)),-f compose.yml )--env-file "$$f" config, to see why (the reboot's environment; not printed here: compose's messages carry values)."; exit 1; }; \
need=$$(awk '/^(secrets|configs):/ { top = 1; next } /^[^ ]/ { top = 0 } top && /^    environment: / { v = substr($$0, 18); gsub(/^["\047]|["\047]$$/, "", v); print v }' "$$tmp.boot" | sort -u); \
odd=$$(printf '%s\n' "$$need" | grep -vxE '[A-Za-z_][A-Za-z0-9_]*' | grep -v '^$$' | tr '\n' ' ' || true); \
[ -z "$$odd" ] || { \
  echo "refusing: compose.yml's secrets or configs read the environment variable(s) $${odd% }, which compose cannot interpolate, so the image block cannot prove they resolve after a reboot (nothing written). Rename each to a plain identifier ([A-Za-z_][A-Za-z0-9_]*)."; exit 1; }; \
if [ -n "$$need" ]; then \
  { echo 'services:'; echo '  luxarch-pin-probe:'; echo '    image: scratch'; echo '    profiles: [never]'; echo '    environment:'; \
    i=0; for v in $$need; do printf '      PIN_%s: $${%s}\n' "$$i" "$$v"; i=$$((i + 1)); done; } > "$$tmp.probe.yml"; \
  pin_probe() { docker compose -p luxarch-pin-probe -f "$$tmp.probe.yml" --profile never --env-file "$$tmp" config; }; \
  pin_values() { awk '/^      PIN_[0-9]+:/ { k = $$1; sub(/:$$/, "", k); v = $$0; sub(/^[^:]*:[ ]?/, "", v); V[k] = v; cur = k; next } cur != "" && /^       / { V[cur] = V[cur] "\034" $$0; next } { cur = "" } END { for (k in V) print k "\t" V[k] }' "$$1" | sort; }; \
  pin_name() { i=0; for v in $$need; do [ "PIN_$$i" = "$$1" ] && printf '%s ' "$$v"; i=$$((i + 1)); done; }; \
  env -i PATH="$$PATH" HOME="$$HOME" $${DOCKER_HOST:+DOCKER_HOST="$$DOCKER_HOST"} $${DOCKER_CONFIG:+DOCKER_CONFIG="$$DOCKER_CONFIG"} $${DOCKER_CONTEXT:+DOCKER_CONTEXT="$$DOCKER_CONTEXT"} \
    docker compose -p luxarch-pin-probe -f "$$tmp.probe.yml" --profile never --env-file "$$tmp" config > "$$tmp.pb" 2>/dev/null || { \
    echo "refusing: $(if $(strip $(5)),the node's,the reboot's) resolution of the variables compose.yml's secrets and configs read failed (nothing written). Run: env -i PATH=\"\$$PATH\" HOME=\"\$$HOME\" docker compose $(if $(strip $(5)),-f compose.yml )--env-file "$$f" config, to see why (the reboot's environment; not printed here: compose's messages carry values)."; exit 1; }; \
  pin_values "$$tmp.pb" > "$$tmp.vb"; \
  empty=; for k in $$(awk -F '\t' '$$2 == "" || $$2 == "\"\"" || $$2 == "null" { print $$1 }' "$$tmp.vb"); do empty="$$empty$$(pin_name "$$k")"; done; \
  [ -z "$$empty" ] || { \
    echo "refusing: compose.yml's secrets or configs read $${empty% } from the environment, and after a reboot compose resolves them empty from $$f, so the stack cannot start (nothing written). Define them in $$f."; exit 1; }; \
  if [ -z "$$nd" ]; then \
    pin_probe > "$$tmp.pn" 2>/dev/null || { \
      echo "refusing: this deploy's resolution of the variables compose.yml's secrets and configs read failed (nothing written). Run: docker compose --env-file "$$f" config, to see why (not printed here: compose's messages carry values)."; exit 1; }; \
    pin_values "$$tmp.pn" > "$$tmp.vn"; \
    diffn=; if ! cmp -s "$$tmp.pn" "$$tmp.pb"; then \
      for k in $$(comm -3 "$$tmp.vn" "$$tmp.vb" | awk -F '\t' '{ print ($$1 == "" ? $$2 : $$1) }' | grep -E '^PIN_[0-9]+$$' | sort -u); do diffn="$$diffn$$(pin_name "$$k")"; done; \
      [ -n "$$diffn" ] || diffn="$$(echo $$need) "; \
    fi; \
    [ -z "$$diffn" ] || { \
      echo "refusing: with TAG=$$t in $$f, the secret or config variable(s) $${diffn% } resolve differently after a reboot, from $$f alone (nothing written). Set each in $$f to the value this deploy uses."; exit 1; }; \
  fi; \
fi; \
if [ -z "$$nd" ]; then \
  docker compose $(call sqw,$(3)) --env-file "$$tmp" config > "$$tmp.now" 2>/dev/null || { \
    echo "refusing: this deploy's resolution failed: compose cannot resolve the stack from $$f in this deploy's own environment (nothing written). Run: docker compose --env-file "$$f" config, to see why (not printed here: compose's messages carry values)."; exit 1; }; \
  pin_strip() { awk 'function ind(l) { return match(l, /[^ ]/) ? RSTART - 1 : length(l) } NR == FNR { i = ind($$0); if (i == 0) top = $$0; else if (i == 2) def = $$0; else if (i == 4 && top == "services:" && $$0 == "    pull_policy: build") keep[def] = 1; next } { i = ind($$0); if (skip && i > sind) next; skip = 0; if (i == 0) top = $$0; if (i == 2) def = $$0; line = substr($$0, i + 1); if ((i == 0 && line ~ /^x-/) || (i == 4 && top ~ /^(services|networks|volumes|secrets|configs):$$/ && line ~ /^x-/) || (i == 4 && top == "services:" && line ~ /^build:/ && !keep[def])) { skip = 1; sind = i; next } print }' "$$1" "$$1"; }; \
  pin_strip "$$tmp.now" > "$$tmp.a"; pin_strip "$$tmp.boot" > "$$tmp.b"; \
  if ! cmp -s "$$tmp.a" "$$tmp.b"; then \
    names=$$( { pin_resolve --variables 2>/dev/null | awk 'NR > 1 { print $$1 }'; \
      awk '/^    environment:$$/ { e = 1; next } e && /^      [A-Za-z_][A-Za-z0-9_]*:/ { k = $$1; sub(/:$$/, "", k); print k; next } { e = 0 }' "$$tmp.boot"; grep -oE '\$$\{?[A-Za-z_][A-Za-z0-9_]*' "$$tmp" | sed 's/^\$$[{]*//'; } | sort -u | \
      while read -r v; do if [ -n "$$(printenv "$$v")" ] && ! grep -qE "^[[:space:]]*(export[[:space:]]+)?$$v[[:space:]]*=" "$$tmp"; then printf '%s ' "$$v"; fi; done); \
    rm -f "$$tmp.now" "$$tmp.boot" "$$tmp.a" "$$tmp.b"; \
    echo "refusing: with TAG=$$t in $$f, the resolved stack differs after a reboot (nothing written)."; \
    if [ -n "$$names" ]; then echo "Set by this deploy and not by $$f: $${names% }."; fi; \
    echo "A variable this deploy sets (a Makefile export, your shell) that $$f does not, or sets differently, changes the stack at the next reboot: define it in $$f (and a placeholder in .env.example)."; exit 1; \
  fi; \
fi; \
rm -f "$$tmp.now" "$$tmp.boot" "$$tmp.a" "$$tmp.b" "$$tmp.probe.yml" "$$tmp.pb" "$$tmp.pn" "$$tmp.vb" "$$tmp.vn"; \
rm -f "$$tmp.err"; $(if $(strip $(6)),$($(strip $(6))); )cat "$$tmp" > "$$f"; \
echo "$$f: TAG=$$t"
endef

# `dev-deploy` and `dev-pin` run from the main checkout. compose takes a bind mount's source from
# the directory it runs in, so a stack deployed from a linked worktree (an agent's
# `<repo parent>/.worktrees/<repo>/<KEY>`) mounts that worktree's files and `dev-pin` writes `TAG=` into its copy of
# the env file; landing the worktree then removes them under the running stack. Deploy from the main
# checkout, after landing. `DEV_DEPLOY_FROM_WORKTREE=1` on the command line or in the environment
# deploys from a worktree anyway; set in a makefile, or to anything but `1`, it refuses. git is asked
# with the variables that point it at a repository (GIT_DIR, GIT_WORK_TREE, …) unset, so one set
# elsewhere cannot make a worktree read as the main checkout, and so is each superproject this
# checkout is a submodule of: a submodule checked out inside a linked worktree is in that worktree.
# A makefile is trusted code: a recipe of its own that runs
# `$(MAKE) dev-pin DEV_DEPLOY_FROM_WORKTREE=1` passes the value as a command line.
# DEV_DEPLOY_CHECKS, run as dev-pin's and dev-deploy's first step after require_main_checkout.
override define dev_deploy_checks
$(if $(filter-out file override,$(origin DEV_DEPLOY_CHECKS)),$(dev_deploy_checks_origin),$(if $(strip $(DEV_DEPLOY_CHECKS)),$(dev_deploy_checks_run),:))
endef
override define dev_deploy_checks_origin
echo "REFUSING: DEV_DEPLOY_CHECKS comes from the shell or the command line. The repo's preconditions for a dev deploy are declared in a makefile (DEV_DEPLOY_CHECKS := <targets>), never emptied for one run"; exit 1
endef
override define dev_deploy_checks_run
ib_ck_db=$$($(call sq,$(MAKE_COMMAND)) --no-print-directory -pq .luxarch-dev-deploy-checks-db 2>/dev/null) || :; \
case $(call sq,$(firstword -$(MAKEFLAGS))) in *i*) echo "REFUSING: make runs with -i, which reads a failed DEV_DEPLOY_CHECKS target as passed: deploy without -i"; exit 1;; esac; \
$(foreach t,$(DEV_DEPLOY_CHECKS),$(call dev_deploy_check_one,$(t)); ):
endef
override define dev_deploy_check_one
ib_ck=$(call sq,$(1)); \
  printf '%s\n' "$$ib_ck_db" | awk -v t="$$ib_ck" 'substr($$0, 1, length(t) + 1) == t ":" && substr($$0, length(t) + 2, 1) != "=" { b = 1; next } b && /^$$/ { b = 0 } b && /^#  *Phony target/ { p = 1 } b && /^#  *recipe to execute/ { r = 1 } END { exit !(p && r) }' || { \
    echo "REFUSING: DEV_DEPLOY_CHECKS names $$ib_ck, which is not a .PHONY target with a recipe of its own: declare it .PHONY (a file or directory named $$ib_ck reads as up to date, and the check never runs)"; exit 1; }; \
  ! printf '%s\n' "$$ib_ck_db" | awk -v t="$$ib_ck" '$$1 == ".IGNORE:" { for (i = 2; i <= NF; i++) if ($$i == t) f = 1 } END { exit !f }' || { \
    echo "REFUSING: the makefile lists $$ib_ck under .IGNORE, which reads a failed DEV_DEPLOY_CHECKS target as passed"; exit 1; }; \
  $(call sq,$(MAKE_COMMAND)) --no-print-directory $(call sq,$(1)) || { \
    echo "REFUSING: $$ib_ck (DEV_DEPLOY_CHECKS), the repo's own precondition for a dev deploy, failed: nothing was pinned, migrated or restarted"; exit 1; }
endef

override define require_main_checkout
case $(call sq,$(origin DEV_DEPLOY_FROM_WORKTREE)) in \
  undefined) \
    ib_git() { env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_INDEX_FILE -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE -u GIT_CEILING_DIRECTORIES git "$$@"; }; \
    ib_wd=$(call sq,$(CURDIR)); ib_n=0; \
    while :; do \
      ib_top=$$(cd "$$ib_wd" && ib_git rev-parse --show-toplevel 2>/dev/null) && \
      ib_gd=$$(cd "$$ib_top" && ib_git rev-parse --git-dir 2>/dev/null) && ib_gc=$$(cd "$$ib_top" && ib_git rev-parse --git-common-dir 2>/dev/null) && \
      ib_gd=$$(cd "$$ib_top" && cd "$$ib_gd" && pwd -P) && ib_gc=$$(cd "$$ib_top" && cd "$$ib_gc" && pwd -P) || { \
        echo "REFUSING: git cannot say whether "$(call sq,$(CURDIR))" is the main checkout or a linked worktree, so nothing shows what the dev stack would mount"; exit 1; }; \
      [ "$$ib_gd" = "$$ib_gc" ] || { \
        echo "REFUSING: "$(call sq,$(CURDIR))" is in a linked worktree ($$ib_top, git dir $$ib_gd), not the main checkout: a stack deployed from here mounts this worktree's files, and landing it removes them under the running stack. Land, then deploy from the main checkout ($${ib_gc%/.git}). To deploy from here anyway: DEV_DEPLOY_FROM_WORKTREE=1 on the command line"; exit 1; }; \
      ib_sp=$$(cd "$$ib_top" && ib_git rev-parse --show-superproject-working-tree 2>/dev/null) || ib_sp=; \
      ib_n=$$((ib_n + 1)); [ -n "$$ib_sp" ] && [ "$$ib_n" -lt 16 ] || break; ib_wd=$$ib_sp; \
    done ;; \
  'command line'|environment) \
    [ $(call sq,$(value DEV_DEPLOY_FROM_WORKTREE)) = 1 ] || { \
      echo "REFUSING: DEV_DEPLOY_FROM_WORKTREE="$(call sq,$(value DEV_DEPLOY_FROM_WORKTREE))" is not 1, the one value that deploys from a linked worktree"; exit 1; } ;; \
  *) echo "REFUSING: DEV_DEPLOY_FROM_WORKTREE is set in a makefile ("$(call sq,$(origin DEV_DEPLOY_FROM_WORKTREE))"): deploying from a linked worktree is a choice for one run, on the command line, never a setting"; exit 1 ;; \
esac
endef

# A deploy ends by probing what it deployed (`luxarch --emit smoke`, pasted below this block). A
# deploy that restarted the stack is not one that works: the suite runs in-process and cannot see the
# proxy, the server, the production image or a standalone entry point.
# Before it builds or pushes anything, dev-deploy makes dev-pin's dev-host checks in its own recipe, in a
# subshell: what they export never reaches the build, even under .ONESHELL. Every check of the pin
# too (ib_pin_dry), so a deploy dev-pin would refuse pushes nothing.
dev-deploy: ## Build+push THIS commit (:sha-…, never the version), pin $(DEV_ENV_FILE) to it, restart the dev stack, smoke it
	@$(if $(filter none,$(DEV_DEPLOY)),:,set -e; $(require_main_checkout); $(dev_deploy_checks))
	@$(if $(filter compose,$(DEV_DEPLOY)),$(if $(and $(value dev_up),$(value dev_networks)),,$(error REFUSING: the image block (v36) runs the compose dev lane with the dev-lane block (v3: dev_compose and dev_up and dev_recreate and dev_networks), which this makefile does not define. Paste `luxarch --emit dev-lane` below the image block)))$(if $(filter compose,$(DEV_DEPLOY)),( set -e; set -f; $(if $(filter-out local,$(IB_DEV_HOST)),DOCKER_HOST=ssh://$(call sq,$(IB_DEV_HOST)); export DOCKER_HOST; )ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; [ -n "$$ib_dm" ] || { echo "REFUSING: this directory has no default makefile"; exit 1; }; $(require_dev_env_file); $(require_dev_host); $(dev_host_same_files); TAG=sha-$(call sq,$(COMMIT)); export TAG; $(require_dev_compose_file); $(call pin_env_tag,$(DEV_ENV_FILE),sha-$(COMMIT),$(dev_compose_words),$(call image_block_each,img_base,),,ib_pin_dry) ) || exit 1,:)
	@$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(filter none,$(DEV_DEPLOY)),echo "REFUSING: "$(call sq,$(IB_NO_STACK)); exit 1,$(if $(and $(strip $(DEV_DEPLOY_CHECKS)),$(findstring i,$(firstword -$(MAKEFLAGS)))),echo "REFUSING: make runs with -i (or a bare .IGNORE) and reads a failed DEV_DEPLOY_CHECKS target as passed: nothing is built or pushed. Deploy without -i"; exit 1,$(MAKE) --no-print-directory publish-sha))
	@$(if $(filter none,$(DEV_DEPLOY)),:,$(MAKE) --no-print-directory dev-pin TAG=sha-$(call sq,$(COMMIT)) DEV_PIN_MIGRATE=1)
	@$(if $(filter none,$(DEV_DEPLOY)),:,$(MAKE) --no-print-directory smoke)

# The rollback path, and the only one that does not build: name a tag you already published.
# The registry is checked FIRST because the alternative is the outage above — a stack pinned to a
# name the registry never held, discovered at the next restart when there was nothing to re-pull.
# Every image is checked before the one shared `TAG=` is written, once.
override define dev_pin_check
docker manifest inspect $(call sq,$(call img_base,$(1)):$(TAG)) >/dev/null 2>&1 || \
  { echo $(call sq,$(call img_base,$(1)):$(TAG))" is not in the registry — publish it before pinning a stack to it"; exit 1; }
endef

# DEV_ENV_FILE reaches the shell as one word, so it must be one plain path (a space would pin
# one file and start the stack from another, or from none).
override define require_dev_deploy
case $(call sq,$(DEV_DEPLOY)) in compose) ;; \
  kustomize) $(if $(strip $(DEV_RECREATE)),echo "REFUSING: DEV_RECREATE recreates services of the compose dev lane: under kustomize a changed config ships in the overlay it renders"; exit 1) ;; \
  none) echo "REFUSING: "$(call sq,$(IB_NO_STACK)); exit 1 ;; \
  *) echo "REFUSING: DEV_DEPLOY must be compose, kustomize or none, not "$(call sq,$(DEV_DEPLOY)); exit 1 ;; esac
endef

# Each image the block publishes runs, in the rendered dev overlay, as exactly
# `<registry>/<name>:__TAG__` wherever an `image:` names it: never a digest (`@sha256:…`, which the
# kubelet pulls instead of the tag), no tag (`:latest`), a suffixed tag, or another tag; and at least
# one `image:` does. Only `image:` values are read (a pin in an annotation runs nothing), and a name is
# the whole value up to its digest (`@`) and its tag (the last `:` after the last `/`; a registry's
# `:<port>` is part of the name), so another registry's `x<registry>/<name>` is not this image. The
# "at least one" holds for DEV_OVERLAY (`$$km` set); a pre-overlay may run none of them (a Secret).
override define dev_kustomize_image
kv=$$(awk -v b=$(call sq,$(call img_base,$(1))) '/^[ \t]*(- )?image:[ \t]/ { v = $$0; sub(/^[ \t]*(- )?image:[ \t]*/, "", v); sub(/[ \t]+$$/, "", v); gsub(/^["\047]|["\047]$$/, "", v); n = v; sub(/@.*/, "", n); if (match(n, /:[^\/]*$$/)) n = substr(n, 1, RSTART - 1); if (n != b) next; if (v == b ":__TAG__") ok = 1; else bad = bad " " v } END { if (bad != "") print "BAD" bad; else if (!ok) print "NONE" }' "$$kr"); \
case "$$kv" in NONE) [ -z "$$km" ] || { \
  echo "REFUSING: the rendered dev overlay $$ov runs no container at "$(call sq,$(call img_base,$(1)))":__TAG__ (pin it with images: - name: … newTag: __TAG__): the tag dev-pin pins must be the one that runs"; exit 1; } ;; \
BAD*) echo "REFUSING: the rendered dev overlay $$ov also runs "$(call sq,$(call img_base,$(1)))" as:$${kv#BAD} (only :__TAG__, exactly, is the pin: not a digest, no tag, nor another tag)"; exit 1 ;; esac
endef

# What is applied is the COMMIT: the overlay is rendered from `git archive HEAD` (its bases too),
# so an edited or untracked file in the working tree never reaches the cluster. The workloads waited
# on are read from the render with their namespace: `rollout status` for a Deployment, StatefulSet or
# DaemonSet, completion for a Job, Ready for a Pod (a CronJob runs on its schedule, not at deploy).
# Every overlay (DEV_PRE_OVERLAYS in order, then DEV_OVERLAY) is rendered and checked before any
# is applied, so a bad app overlay never leaves a migration run against the cluster; then each is
# applied and its workloads waited on before the next is applied. A Job's template cannot change once
# the Job exists, so each Job an overlay holds is deleted just before that overlay is applied: the
# next deploy runs the migration again at its own TAG, and a retry re-runs a Job that failed. A Job
# that does not complete prints its logs. Every manifest reaches DEV_KUBECTL on its stdin
# (`apply -f -`), never as a local path. Each overlay is spelled one way (no `./`, `//` or trailing
# `/`), so no overlay is applied twice under two spellings.
override define dev_kustomize
kd=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$kd"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
mkdir "$$kd/src" && git archive --format=tar HEAD | tar -x -C "$$kd/src" || { echo "REFUSING: could not export HEAD to render the dev overlays from"; exit 1; }; \
kn=0; kall=; for ov in $(call sqw,$(DEV_PRE_OVERLAYS)) $(call sq,$(DEV_OVERLAY)); do \
  case "$$ov" in ''|-*|/*|*..*|*[!A-Za-z0-9._/-]*|.|./*|*/.|*/./*|*//*|*/) echo "REFUSING: DEV_OVERLAY and each of DEV_PRE_OVERLAYS must be one plain path inside the repo, spelled one way (letters, digits, . _ / -; no ./, //, /./ or trailing /), not $$ov"; exit 1 ;; esac; \
  case " $$kall " in *" $$ov "*) echo "REFUSING: $$ov is listed twice (DEV_PRE_OVERLAYS, DEV_OVERLAY): each overlay is applied once"; exit 1 ;; esac; kall="$$kall $$ov"; \
  { git cat-file -e "HEAD:$$ov/kustomization.yaml" || git cat-file -e "HEAD:$$ov/kustomization.yml"; } 2>/dev/null || { \
    echo "REFUSING: $$ov holds no committed kustomization: a dev overlay is what runs, so it must be committed"; exit 1; }; \
  kn=$$((kn + 1)); kr=$$kd/$$kn.render.yaml; ka=$$kd/$$kn.apply.yaml; km=; [ "$$ov" != $(call sq,$(DEV_OVERLAY)) ] || km=1; \
  $(call sqw,$(DEV_KUSTOMIZE)) "$$kd/src/$$ov" > "$$kr" || { echo "REFUSING: "$(call sq,$(DEV_KUSTOMIZE))" could not render $$ov (as committed)"; exit 1; }; \
  $(call image_block_each,dev_kustomize_image,;); \
  sed -e "s|__TAG__|"$(call sq,$(TAG))"|g" "$$kr" > "$$ka" || exit 1; \
  kl=$$(grep -o '__[A-Z][A-Z0-9_]*__' "$$ka" | sort -u | tr '\n' ' '); \
  [ -z "$$kl" ] || { echo "REFUSING: the rendered dev overlay $$ov still holds $$kl once TAG is substituted: the dev deploy substitutes __TAG__ only"; exit 1; }; \
  printf '%s\n' "$$ov" > "$$kd/$$kn.name"; \
done; \
ksv=$(call sq,$(strip $(DEV_SERVER_SIDE))); ksm=$(call sq,$(strip $(DEV_FIELD_MANAGER))); \
for s in $$ksv; do case " $$kall " in *" $$s "*) ;; *) \
  echo "REFUSING: DEV_SERVER_SIDE names $$s, which is not one of DEV_PRE_OVERLAYS or DEV_OVERLAY (spelled as they are)"; exit 1 ;; esac; done; \
[ -z "$$ksv" ] || printf '%s\n' "$$ksm" | grep -Eqx '[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?' || { \
  echo "REFUSING: DEV_SERVER_SIDE needs DEV_FIELD_MANAGER, the name server-side apply records as the owner of those fields (lowercase letters, digits and -, e.g. myapp-deploy)"; exit 1; }; \
ki=0; while [ "$$ki" -lt "$$kn" ]; do ki=$$((ki + 1)); ka=$$kd/$$ki.apply.yaml; ov=$$(cat "$$kd/$$ki.name"); \
  ksa=; case " $$ksv " in *" $$ov "*) ksa="--server-side --field-manager=$$ksm --force-conflicts" ;; esac; \
  kw=$$(awk 'function out() { if (k != "" && nm != "") print k "|" nm "|" ns } /^---/ { out(); k = ""; nm = ""; ns = ""; md = 0; next } /^kind:[ \t]/ { k = $$2 } /^metadata:/ { md = 1; next } /^[^ \t]/ { md = 0 } md && /^  name:[ \t]/ { nm = $$2 } md && /^  namespace:[ \t]/ { ns = $$2 } END { out() }' "$$ka" | tr -d "\"'"); \
  for w in $$kw; do case "$${w%%|*}" in Job) r=$${w#*|}; nm=$${r%%|*}; ns=$${r#*|}; set -- $${ns:+-n "$$ns"}; \
    $(call sqw,$(DEV_KUBECTL)) delete "$$@" "job/$$nm" --ignore-not-found >/dev/null || { echo "FAIL  could not delete the previous job/$$nm$${ns:+ (namespace $$ns)} before applying $$ov"; exit 1; } ;; esac; done; \
  $(call sqw,$(DEV_KUBECTL)) apply $$ksa -f - < "$$ka" >/dev/null || { echo "FAIL  kubectl apply$${ksa:+ (server-side)} of the rendered dev overlay $$ov failed"; exit 1; }; \
  for w in $$kw; do k=$${w%%|*}; r=$${w#*|}; nm=$${r%%|*}; ns=$${r#*|}; set -- $${ns:+-n "$$ns"}; \
    case "$$k" in \
      Deployment|StatefulSet|DaemonSet) $(call sqw,$(DEV_KUBECTL)) rollout status "$$@" "$$k/$$nm" --timeout=$(call sq,$(DEV_WAIT_TIMEOUT))s ;; \
      Job) $(call sqw,$(DEV_KUBECTL)) wait "$$@" --for=condition=complete "job/$$nm" --timeout=$(call sq,$(DEV_WAIT_TIMEOUT))s || { \
        echo "FAIL  job/$$nm$${ns:+ (namespace $$ns)} in $$ov did not complete; its logs:"; $(call sqw,$(DEV_KUBECTL)) logs "$$@" "job/$$nm" --tail=200 || true; false; } ;; \
      Pod) $(call sqw,$(DEV_KUBECTL)) wait "$$@" --for=condition=Ready "pod/$$nm" --timeout=$(call sq,$(DEV_WAIT_TIMEOUT))s ;; \
      *) true ;; \
    esac || { echo "FAIL  $$k/$$nm$${ns:+ (namespace $$ns)} did not become ready within "$(call sq,$(DEV_WAIT_TIMEOUT))"s"; exit 1; }; done; \
  echo "$$ov: applied at TAG="$(call sq,$(TAG)); \
done
endef

override define require_dev_env_file
case $(call sq,$(DEV_ENV_FILE)) in ''|-*|*[!A-Za-z0-9._/-]*) \
  echo "REFUSING: DEV_ENV_FILE must be one plain path (letters, digits, . _ / -), not "$(call sq,$(DEV_ENV_FILE)); exit 1 ;; esac
endef

# DEV_HOST is empty, `local`, or one ssh destination `[user@]host` of plain characters: it becomes
# `ssh://<it>`, so a space, an option or a path in it would point docker somewhere else.
override define require_dev_host
[ $(call sq,$(origin DEV_HOST)) != 'command line' ] || { echo "REFUSING: DEV_HOST is set on the command line: where the dev stack runs is the committed Makefile's DEV_HOST := line, never one run's choice"; exit 1; }; \
case $(call sq,$(IB_DEV_HOST)) in ''|local) ;; \
  -*|*@*@*|@*|*@|*[!A-Za-z0-9._@-]*) echo "REFUSING: DEV_HOST must be local or one ssh destination [user@]host (letters, digits, . _ -), not "$(call sq,$(DEV_HOST)); exit 1 ;; \
  *) [ $(call sq,$(DEV_DEPLOY)) = compose ] || { echo "REFUSING: DEV_HOST is the compose dev lane's Docker host; DEV_DEPLOY is "$(call sq,$(DEV_DEPLOY))" (kustomize reaches its cluster through DEV_KUBECTL)"; exit 1; } ;; esac
endef

# The committed-line check, then (a host) the same-checkout check: see DEV_HOST above.
override define dev_host_same_files
dh_all=$$(git show "HEAD:./$$ib_dm" 2>/dev/null | grep -E '^[[:space:]]*(export[[:space:]]+|override[[:space:]]+)*DEV_HOST[[:space:]]*(::?=|:::=|\?=|\+=|!=|=)' | grep -vxE 'DEV_HOST[[:space:]]*\?=[[:space:]]*') || dh_all=; \
dh_c=$$(printf '%s\n' "$$dh_all" | grep -E '^DEV_HOST[[:space:]]*:=') || dh_c=; \
[ "$$(printf '%s\n' "$$dh_all" | grep -c 'DEV_HOST' || true)" = "$$(printf '%s\n' "$$dh_c" | grep -c 'DEV_HOST' || true)" ] || { echo "REFUSING: the committed $$ib_dm (HEAD) sets DEV_HOST with another form than DEV_HOST := <host> at the start of a line ($$(printf '%s\n' "$$dh_all" | grep -vE '^DEV_HOST[[:space:]]*:=' | head -n 1)). Write it as exactly one line: DEV_HOST := devhost"; exit 1; }; \
[ "$$(printf '%s' "$$dh_c" | grep -c '^DEV_HOST' || true)" -le 1 ] || { echo "REFUSING: the committed $$ib_dm (HEAD) has more than one DEV_HOST := line, so where the dev stack runs depends on which one this machine evaluates. Keep one"; exit 1; }; \
dh_v=$$(printf '%s\n' "$$dh_c" | sed -n 's/^DEV_HOST[[:space:]]*:=[[:space:]]*//p' | sed 's/[[:space:]]*$$//'); \
case "$$dh_v" in *[!A-Za-z0-9._@-]*) echo "REFUSING: the committed $$ib_dm (HEAD) sets DEV_HOST to something other than a literal ($$dh_v). Write the host itself, with nothing after it: DEV_HOST := devhost"; exit 1 ;; esac; \
[ "$$dh_v" = $(call sq,$(IB_DEV_HOST)) ] || { echo "REFUSING: DEV_HOST is "$(call sq,$(IB_DEV_HOST))" in this run, but the committed $$ib_dm (HEAD) says DEV_HOST := $${dh_v:-<nothing>}. Where the dev stack runs is that committed line, exactly: a Makefile.local, a conditional or computed definition, or an uncommitted edit moved it. Remove that, or commit the change"; exit 1; }; \
if [ -n $(call sq,$(IB_DEV_HOST)) ] && [ $(call sq,$(IB_DEV_HOST)) != local ]; then \
  [ "$${DOCKER_HOST:-}" = ssh://$(call sq,$(IB_DEV_HOST)) ] || { echo "REFUSING: DEV_HOST is "$(call sq,$(IB_DEV_HOST))" but this recipe's docker is $${DOCKER_HOST:-unset, this machine}: the stack would start somewhere else"; exit 1; }; \
  cd -P . || exit 1; dh_d=$$(pwd -P); umask 077; \
  case "$$dh_d" in *[!A-Za-z0-9._/-]*) echo "REFUSING: this checkout's path $$dh_d holds a character other than letters, digits, . _ / -, so the dev host cannot be asked for the same path"; exit 1 ;; esac; \
  [ -s $(call sq,$(DEV_ENV_FILE)) ] || { echo "$$dh_d/"$(call sq,$(DEV_ENV_FILE))" is missing or empty — copy .env.example and fill it in first"; exit 1; }; \
  dh_n=$$(mktemp "$$dh_d/.luxarch-dev-host.XXXXXX") || { echo "REFUSING: could not write a probe file in $$dh_d to show the dev host reads this same directory"; exit 1; }; \
  trap 'trap "" HUP INT TERM; rm -f "$$dh_n"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
  od -An -N16 -tx1 /dev/urandom | tr -d ' \n' > "$$dh_n"; \
  dh_want=$$(cat -- "$$dh_n" "$$dh_d/"$(call sq,$(DEV_ENV_FILE)) | cksum); \
  dh_got=$$(ssh -o BatchMode=yes -o ConnectTimeout=10 $(call sq,$(IB_DEV_HOST)) cat -- "$$dh_n" "$$dh_d/"$(call sq,$(DEV_ENV_FILE)) 2>/dev/null </dev/null | cksum); \
  rm -f "$$dh_n"; trap - EXIT; dh_ok=; [ "$$dh_got" != "$$dh_want" ] || dh_ok=1; \
  [ -n "$$dh_ok" ] || { \
    echo "REFUSING: the dev host "$(call sq,$(IB_DEV_HOST))" does not read this checkout at $$dh_d (unreachable over ssh, not mounted there at this path, or a copy rather than the same directory: a file just written here is not there, or "$(call sq,$(DEV_ENV_FILE))" differs). Its docker would start the stack with bind mounts taken from its own filesystem, and a missing one as an empty directory: mount the checkout on the dev host at this same path"; exit 1; }; \
fi
endef

# The compose dev lane (dev_compose, dev_up, dev_recreate, the migration) is the block pasted below this
# one (luxarch --emit dev-lane), which dev-deploy and dev-pin run.

# `dev-pin` pins only an IMMUTABLE tag the block publishes: `sha-<commit>` (publish-sha's, the
# commit abbreviated as COMMIT is, 12 hex digits, up to the full 40) or a released version (digits and
# dots, tagged `v<version>` in this checkout), never `dev` or `latest` (they move at the next push) or
# `candidate-<commit>` (pushed BEFORE its scan, so possibly the very image the scan rejected).
override define require_pin_tag
t=$(call sq,$(TAG)); \
if printf '%s\n' "$$t" | grep -Eqx 'sha-[0-9a-f]{12,40}'; then :; \
elif printf '%s\n' "$$t" | grep -Eqx '[0-9]+(\.[0-9]+)+'; then \
  git rev-parse -q --verify "refs/tags/v$$t^{commit}" >/dev/null 2>&1 || { \
    echo "REFUSING: TAG=$$t is not a released version here (no tag v$$t; git fetch --tags), and dev-pin pins only an immutable, published tag"; exit 1; }; \
else \
  echo "REFUSING: TAG=$$t is not an immutable tag the image block publishes. Pin sha-<commit> (make publish-sha) or a released version; dev and latest move, and a candidate- tag is pushed before its scan."; exit 1; \
fi
endef

dev-pin: ## Point the dev stack (compose, or the kustomize dev overlay) at an ALREADY-PUBLISHED tag and restart it (rollback path)
	@$(ib_run_snap)$(if $(filter compose,$(DEV_DEPLOY)),$(if $(and $(value dev_up),$(value dev_networks)),,$(error REFUSING: the image block (v36) runs the compose dev lane with the dev-lane block (v3: dev_compose and dev_up and dev_recreate and dev_networks), which this makefile does not define. Paste `luxarch --emit dev-lane` below the image block)))$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(and $(value gh_release_publish),$(value public_clean)),,$(error REFUSING: the image block (v38) publishes its public copy and its GitHub Release with the gh-release block (v4: gh_release_publish and public_clean), which this makefile does not define. Paste `luxarch --emit gh-release` directly below the image block))set -e; set -f; $(if $(filter-out default,$(origin MAKE_COMMAND)),echo "REFUSING: MAKE_COMMAND is set from outside the makefile"; exit 1; )$(if $(strip $(MAKEFILES)),echo "REFUSING: MAKEFILES is set so make read makefiles before this one that nobody committed or named: unset it"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )$(if $(filter-out default undefined,$(origin MAKECMDGOALS)),echo "REFUSING: MAKECMDGOALS is set from outside the makefile"; exit 1; )$(if $(filter command% environment%,$(origin SHELL) $(origin .SHELLFLAGS)),echo "REFUSING: SHELL or .SHELLFLAGS comes from the command line or the environment: the recipe would run in another shell"; exit 1; )$(if $(findstring x,$(filter-out --%,$(filter -%,$(.SHELLFLAGS)))),echo "REFUSING: .SHELLFLAGS traces the recipe (-x) and would print every value spliced into it"; exit 1; )\
	[ -z "$${BASH_ENV:-}$${ENV:-}" ] || { echo "REFUSING: BASH_ENV or ENV is set: a shell startup file ran before this recipe"; exit 1; }; case $$- in *x*) echo "REFUSING: the recipe shell traces its commands (-x) and would print every value spliced into it"; exit 1 ;; esac; \
	ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; \
	[ -n "$$ib_dm" ] && git ls-files --error-unmatch -- "$$ib_dm" >/dev/null 2>&1 || { \
	  echo "REFUSING: this directory's default makefile ($${ib_dm:-none}) is not tracked by git: what make reads first must be committed"; exit 1; }; \
	ib_ml='$(subst ','\'',$(MAKEFILE_LIST))'; set -- $$ib_ml; \
	[ "$$(cd "$$(dirname -- "$$1")" && pwd -P)/$$(basename -- "$$1")" = "$$(pwd -P)/$$ib_dm" ] || { \
	  echo "REFUSING: make read $$1 first and not this directory's default makefile ($$ib_dm): run make without -f"; exit 1; }; \
	ib_db=$$(env -i PATH="$$PATH" HOME="$$HOME" '$(subst ','\'',$(MAKE_COMMAND))' -pq -f "$$ib_dm" $(foreach g,$(MAKECMDGOALS),'$(subst ','\'',$(g))') 2>&1) || true; \
	printf '%s\n' "$$ib_db" | grep -q '^# Variables' && ! printf '%s\n' "$$ib_db" | grep -Eq '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' || { \
	  echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables) with these goals. make said: $$(printf '%s\n' "$$ib_db" | grep -E '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' | head -n 3 | tr '\n' ' ')"; exit 1; }; \
	ib_cml=$$(printf '%s\n' "$$ib_db" | sed -n 's/^MAKEFILE_LIST :*= *//p' | head -n 1); \
	for ib_x in $$ib_ml; do case " $$ib_cml " in *" $$ib_x "*) ;; *) \
	  echo "REFUSING: make read $$ib_x and a clean evaluation of $$ib_dm does not (a second -f): run make with the default makefile only"; exit 1 ;; esac; done; \
	ib_rl=$$(printf '%s\n' "$$ib_db" | awk -v t='$(subst ','\'',$@)' 'in_t && /^#  recipe to execute \(from / { s = $$0; sub(/^#  recipe to execute \(from \047/, "", s); f = s; sub(/\047, line [0-9]+\):$$/, "", f); l = s; sub(/^.*\047, line /, "", l); sub(/\):$$/, "", l); print f "|" l; exit } /^[^#\t ][^:]*:/ { in_t = (substr($$0, 1, length(t) + 1) == t ":") }'); \
	ib_bf=$${ib_rl%|*}; ib_rn=$${ib_rl##*|}; \
	[ -n "$$ib_rl" ] && [ -f "$$ib_bf" ] || { echo "REFUSING: make's database does not say where the recipe of "'$(subst ','\'',$@)'" is, so nothing proves it is the image block's"; exit 1; }; \
	set -- $$(awk '/^# luxarch:image-block asset v[0-9]/ { m = NR; nm++ } /^# luxarch:image-block end/ { e = NR; ne++ } /^# luxarch:build-core asset v[0-9]/ { cm = NR; ncm++ } /^# luxarch:build-core end/ { ce = NR; nce++ } /^# luxarch:gh-release asset v[0-9]/ { gm = NR; ngm++ } /^# luxarch:gh-release end/ { ge = NR; nge++ } /^# luxarch:dev-lane asset v[0-9]/ { dm = NR; ndm++ } /^# luxarch:dev-lane end/ { de = NR; nde++ } END { if (nm != 1 || ne != 1) { m = 0; e = 0 } if (ncm != 1 || nce != 1) { cm = 0; ce = 0 } if (ngm != 1 || nge != 1) { gm = 0; ge = 0 } if (ndm != 1 || nde != 1) { dm = 0; de = 0 } print m + 0 " " e + 0 " " cm + 0 " " ce + 0 " " gm + 0 " " ge + 0 " " dm + 0 " " de + 0 }' "$$ib_bf"); ib_m=$${1:-0}; ib_e=$${2:-0}; ib_cm=$${3:-0}; ib_ce=$${4:-0}; ib_gm=$${5:-0}; ib_ge=$${6:-0}; ib_dm=$${7:-0}; ib_de=$${8:-0}; \
	ib_lo=$$ib_m; ib_hi=$$ib_e; [ '$(subst ','\'',$@)' != gh-release ] || { ib_lo=$$ib_gm; ib_hi=$$ib_ge; }; [ "$$ib_m" -gt 0 ] && [ "$$ib_e" -gt "$$ib_m" ] && [ "$$ib_rn" -gt "$$ib_lo" ] && [ "$$ib_rn" -lt "$$ib_hi" ] || { \
	  echo "REFUSING: the recipe of "'$(subst ','\'',$@)'" make runs is $$ib_bf:$$ib_rn, which is not inside the block that ships it (gh-release: the gh-release block; every other target: the image block): a redefinition of the target replaced it"; exit 1; }; \
	[ "$$ib_cm" -gt 0 ] && [ "$$ib_ce" -gt "$$ib_cm" ] && [ "$$ib_ce" -lt "$$ib_m" ] || { \
	  echo "REFUSING: $$ib_bf has no build core directly above the image block (exactly one core marker and one core end marker in the file, both before the block's): the block's quoting and image names are the core's, and its guard checks them there. Paste luxarch --emit build-core above the block"; exit 1; }; \
	[ "$$ib_gm" -gt "$$ib_e" ] && [ "$$ib_ge" -gt "$$ib_gm" ] || { \
	  echo "REFUSING: $$ib_bf has no gh-release block below the image block (exactly one gh-release marker and one gh-release end marker in the file, both after the block's end): the release publishes its GitHub Release with it, and the guard checks its lines as the block's. Paste luxarch --emit gh-release below the block"; exit 1; }; \
	[ $(call sq,$(DEV_DEPLOY)) != compose ] || { [ "$$ib_dm" -gt "$$ib_e" ] && [ "$$ib_de" -gt "$$ib_dm" ]; } || { \
	  echo "REFUSING: $$ib_bf has no dev-lane block below the image block (exactly one dev-lane marker and one dev-lane end marker in the file, both after the block's end): dev-deploy and dev-pin run the compose dev lane's macros from it (v31), and the guard checks its lines as the block's. Paste luxarch --emit dev-lane below the block"; exit 1; }; \
	ib_nm=$$(awk -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" '(NR >= m && NR <= e || NR >= cm && NR <= ce || NR >= gm && NR <= ge || NR >= dm && NR <= de) && /^override / { s = $$0; sub(/^override +(define +)?/, "", s); sub(/[ \t:=+!?].*/, "", s); printf " %s", s } END { print " " }' "$$ib_bf"); \
	ib_bad=$$(printf '%s\n' "$$ib_db" | awk -v F="$$ib_bf" -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v dm="$$ib_dm" -v de="$$ib_de" -v names="$$ib_nm" -v tg='$(subst ','\'',release publish-sha release-public publish-mirror dev-deploy dev-pin gh-release $@ $(MAKECMDGOALS))' 'function bad(n, w, f, l) { if (index(names, " " n " ") && (w != "" || f != F || (l + 0 < m || l + 0 > e) && (l + 0 < cm || l + 0 > ce) && (l + 0 < gm || l + 0 > ge) && (l + 0 < dm || l + 0 > de))) printf "%s%s at %s:%s; ", n, (w != "" ? " (" w "-specific)" : ""), f, l; else if (w != "" && index(" REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY LUXAUDIT_IMAGE LUXAUDIT IMAGE_NAME PLATFORMS ", " " n " ") && reaches(sc)) printf "%s (%s-specific, %s) at %s:%s; ", n, w, sc, f, l } function reaches(p,   i, k, T, a, b) { k = split(tg, T, " "); i = index(p, "%"); for (a = 1; a <= k; a++) { if (i == 0 && T[a] == p) return 1; if (i > 0 && index(T[a], substr(p, 1, i - 1)) == 1 && length(T[a]) >= length(p) - 1 && substr(T[a], length(T[a]) - (length(p) - i) + 1) == substr(p, i + 1)) return 1 } return 0 } /^# Pattern-specific Variable Values/ { pat = 1 } /^# (Directories|Implicit Rules|Files)/ { pat = 0 } pat && /^[^#].* :$$/ { ph = $$0; sub(/ :$$/, "", ph) } /^# (makefile|\047override\047 directive|environment|environment under -e|command line|default|automatic)( \(from \047.*\047, line [0-9]+\))?$$/ { o = 1; f = ""; l = 0; if (match($$0, /\(from \047.*\047, line [0-9]+\)$$/)) { s = substr($$0, RSTART + 7, RLENGTH - 8); f = s; sub(/\047, line [0-9]+$$/, "", f); l = s; sub(/^.*\047, line /, "", l) } next } o && pat && /^# [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { sc = ph; bad($$2, "pattern", f, l); o = 0; next } o && /^[^#\t ][^:]*: [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { x = $$0; sc = x; sub(/:.*/, "", sc); sub(/^[^:]*: /, "", x); split(x, X, " "); bad(X[1], "target", f, l); o = 0; next } o && /^define [A-Za-z_]/ { bad($$2, "", f, l); o = 0; next } o && /^[A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { bad($$1, "", f, l); o = 0; next } { o = 0 }'); \
	[ -z "$$ib_bad" ] || { echo "REFUSING: make's own database (a clean evaluation with these goals) defines what the image block defines from outside the block: $${ib_bad%; }. The block's names are set inside it only."; exit 1; }; \
	$(require_main_checkout); $(dev_deploy_checks); $(require_registry); $(require_images)$(require_dev_deploy); $(require_dev_env_file); $(require_dev_host); $(require_pin_tag); \
	$(call image_block_each,dev_pin_check,;); \
	$(if $(filter none,$(DEV_DEPLOY)),:,$(if $(filter kustomize,$(DEV_DEPLOY)),$(dev_kustomize),$(require_dev_compose_file); $(dev_host_same_files); $(call pin_env_tag,$(DEV_ENV_FILE),$(TAG),$(dev_compose_words),$(call image_block_each,img_base,),,$(if $(filter 1,$(DEV_PIN_MIGRATE)),dev_migrate,dev_networks)); $(dev_up)))$(ib_unchanged)

# ── Verify: build from source, locally, every run ───────────────────────────────────────────────
# The test image must carry the SAME app layers production ships, plus the dev group. Two Dockerfile
# shapes do that, and either is canonical:
#   - `FROM production AS test`, putting back what production stripped (`python -m ensurepip`)
#     before `poetry install --with dev`;
#   - one shared `app` stage that both `test` and `production` build FROM, when production also
#     strips poetry (FLEET-BUILD-DEPLOY-STANDARD: no pip/poetry in the runtime).
# Either way the Dockerfile needs a stage named `test`: this target builds it. IMAGES set: the
# first image's, the one the suite runs in (TEST_IMAGE). Under `DEV_DEPLOY := none` (a tool mirror
# only) it refuses and builds nothing, as `dev-deploy` and `dev-pin` do.
# It builds under TEST_IMAGE, this checkout's own tag (the build core's `<name>:test-<checkout
# id>`), never one that every checkout of the repo shares, so a target that depends on it
# (`db-verify`, `migration-check`) runs its own checkout's image when its compose service names
# `image: ${TEST_IMAGE}`. It refuses when the core could not compute the id. The image carries the
# core's TEST_BUILD_LABELS (`luxarch.test-build=1`, this checkout's path, this machine's id), as does
# any `<repo>-<role>:$(TEST_TAG)` image the repo builds itself, and before it builds it untags each
# image so labelled on this machine whose checkout directory no longer exists: one tag per live
# checkout, never one per checkout ever made. Its commit and build time are constants, set after
# BUILD_ARGS so they win: the image is never shipped, and a real stamp would run every step of the test
# stage below it again at each build.

test-build: ## Build the LOCAL test image from source, under this checkout's own tag (never pushed, never a deploy tag)
	@$(if $(and $(value sq),$(value sqw),$(value img_dockerfile),$(value TEST_TAG),$(value TEST_BUILD_LABELS)),,$(error REFUSING: the image block (v35) builds with the build core's (v2) quoting, image helpers, per-checkout test tag and its labels (sq, sqw, img_*, TEST_TAG, TEST_BUILD_LABELS), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(filter none,$(DEV_DEPLOY)),echo "REFUSING: "$(call sq,$(IB_NO_STACK))"; it has no app image to build a test stage of"; exit 1,$(if $(TEST_CHECKOUT_ID),,echo "REFUSING: the build core computed no id for this checkout (cksum printed nothing); the test image would share a tag with other checkouts"; exit 1; )set -f; \
	for r in $$(docker images --filter label=luxarch.test-build=1 --filter $(call sq,label=luxarch.test-build.machine=$(TEST_MACHINE)) --format '{{.Repository}}:{{.Tag}}' 2>/dev/null); do \
	  case "$$r" in (*'<none>'*) continue;; esac; \
	  c=$$(docker image inspect -f '{{index .Config.Labels "luxarch.test-build.checkout"}}' "$$r" 2>/dev/null) || continue; \
	  case "$$c" in (/*) [ -d "$$c" ] || docker rmi "$$r" >/dev/null 2>&1 || :;; esac; done; \
	docker build --load --target test $(TEST_BUILD_LABELS) $(call sqw,$(BUILD_ARGS)) --build-arg BUILD_COMMIT=test --build-arg BUILD_TIMESTAMP=1970-01-01T00:00:00Z --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,$(IMAGE_PRIMARY))) -t $(call sq,$(TEST_IMAGE)) $(call sq,$(call img_context,$(IMAGE_PRIMARY))) >/dev/null)
# luxarch:image-block end - DO NOT edit this marker line: the block's runtime guard reads its range.

# luxarch:dev-lane asset v4 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit dev-lane`.
# ── The compose dev lane: dev-pin brings the dev stack up on its pinned tag, then judges it ────────
# Emitted by `luxarch --emit dev-lane`. Paste it directly BELOW the image block (v31 or later), in the
# same makefile: the block's `dev-deploy` and `dev-pin` run its macros, every block target refuses
# without it, and the block's inline guard checks these lines as its own. Settings are `?=` defaults:
# set them above the image block, committed.

# Setting: the dev stack's compose file(s), named with `-f` on every compose call of the dev lane
# (several: in merge order). With none named, compose's own lookup would also merge a
# compose.override.yml from the checkout, or the files a COMPOSE_FILE in the environment or the env file
# names, into every dev deploy, judged by nothing. Left empty it is the one file compose would
# pick, and the lane refuses while an override file or a COMPOSE_FILE is there to be merged: name the
# files to deploy them, or compose.yml alone to leave them out ---------------------------------------
DEV_COMPOSE_FILE ?=
override dev_compose_file = $(or $(strip $(DEV_COMPOSE_FILE)),$(firstword $(wildcard compose.yaml compose.yml docker-compose.yaml docker-compose.yml)))
override dev_compose_words = $(foreach f,$(dev_compose_file),-f $(f)) $(foreach p,$(DEV_PROFILES),--profile $(p))
# Setting: seconds every long-running container must stay up, with no restart, once `up` returned
DEV_SETTLE ?= 10

# Each dev compose file is one plain path to a file git tracks in this checkout, committed as it is
# (an uncommitted edit would go live unreviewed), and there is at least one. Left undeclared, the
# checkout holds exactly one base compose file.
override define require_dev_compose_file
[ -n $(call sq,$(strip $(DEV_COMPOSE_FILE))) ] || { ib_cb=; for ib_cf in compose.yaml compose.yml docker-compose.yaml docker-compose.yml; do [ ! -e "$$ib_cf" ] || ib_cb="$$ib_cb $$ib_cf"; done; \
  [ "$$(echo $$ib_cb | wc -w)" -le 1 ] || { echo "REFUSING: DEV_COMPOSE_FILE is not set, and this checkout holds more than one base compose file ($$(echo $$ib_cb)): commit DEV_COMPOSE_FILE := <the one the dev stack is> above the image block"; exit 1; }; }; \
[ -n $(call sq,$(strip $(dev_compose_file))) ] || { echo "REFUSING: DEV_COMPOSE_FILE is empty and this directory holds no compose.yaml, compose.yml, docker-compose.yaml or docker-compose.yml: name the dev stack's compose file"; exit 1; }; \
for ib_cf in $(call sqw,$(dev_compose_file)); do case "$$ib_cf" in -*|*[!A-Za-z0-9._/-]*) \
    echo "REFUSING: each DEV_COMPOSE_FILE must be one plain path (letters, digits, . _ / -), not $$ib_cf"; exit 1 ;; esac; \
  [ -f "$$ib_cf" ] || { echo "REFUSING: DEV_COMPOSE_FILE names $$ib_cf, which is not a file in this checkout"; exit 1; }; \
  git ls-files --error-unmatch -- "$$ib_cf" >/dev/null 2>&1 || { echo "REFUSING: the dev compose file $$ib_cf is not tracked by git: the dev stack is what the repo commits"; exit 1; }; \
  git diff --quiet HEAD -- "$$ib_cf" 2>/dev/null || { echo "REFUSING: the dev compose file $$ib_cf has changes that are not committed, which a deploy would put live unreviewed: commit them, then deploy"; exit 1; }; done; \
if [ -z $(call sq,$(strip $(DEV_COMPOSE_FILE))) ]; then ib_cx=; \
  for ib_cf in compose.override.yaml compose.override.yml docker-compose.override.yaml docker-compose.override.yml; do [ ! -e "$$ib_cf" ] || ib_cx="$$ib_cx $$ib_cf"; done; \
  [ -z "$${COMPOSE_FILE:-}" ] || ib_cx="$$ib_cx COMPOSE_FILE(environment)"; \
  ! grep -Eq '^[[:space:]]*(export[[:space:]]+)?COMPOSE_FILE[[:space:]]*[=:]' $(call sq,$(DEV_ENV_FILE)) 2>/dev/null || ib_cx="$$ib_cx COMPOSE_FILE("$(call sq,$(DEV_ENV_FILE))")"; \
  [ -z "$$ib_cx" ] || { echo "REFUSING: DEV_COMPOSE_FILE is not set, and compose would merge$$ib_cx into the dev stack, which the dev lane names with -f alone: commit DEV_COMPOSE_FILE := "$(call sq,$(dev_compose_file))" plus the file(s) to deploy, or DEV_COMPOSE_FILE := "$(call sq,$(dev_compose_file))" to leave them out, above the image block"; exit 1; }; \
fi
endef

# `--wait` waits for the LONG-RUNNING services only, and a ONE-SHOT service (a run-once init that
# exits 0, which `up --wait` fails as "exited (0)") is judged by exiting 0. What is one-shot is read from compose's own model of this stack (`config`), never from a name: a
# service whose `restart` is `no` (or unset, compose's default) and that the stack DECLARES one-shot,
# as the target of a `depends_on: <it>: condition: service_completed_successfully` (compose itself then
# starts its dependent only after it exits 0). Every other service of the stack is waited for, by name;
# each one-shot must then be `exited 0`. A stack with no one-shot runs one plain `up --wait`. A
# service that exits 0 and is NOT declared is still waited for, and fails the deploy: declare it.
# Every call names the dev compose file(s) (`-f`); dev_compose_model is the same call reading its
# model from stdin (`-f -`) alone, as the checks that drop a fixed address do.
override define dev_compose
docker compose $(foreach f,$(dev_compose_file),-f $(call sq,$(f))) --env-file $(call sq,$(DEV_ENV_FILE)) $(foreach p,$(DEV_PROFILES),--profile $(call sq,$(p)))
endef
override define dev_compose_model
docker compose --env-file $(call sq,$(DEV_ENV_FILE)) $(foreach p,$(DEV_PROFILES),--profile $(call sq,$(p))) -f -
endef

override define dev_up
case $(call sq,$(DEV_WAIT_TIMEOUT)),$(call sq,$(DEV_SETTLE)) in ,*|*,|*[!0-9,]*) \
  echo "REFUSING: DEV_WAIT_TIMEOUT and DEV_SETTLE are whole numbers of seconds, not "$(call sq,$(DEV_WAIT_TIMEOUT))" and "$(call sq,$(DEV_SETTLE)); exit 1 ;; esac; \
svcs=$$($(dev_compose) config --services 2>/dev/null) && model=$$($(dev_compose) config 2>/dev/null) || { \
  echo "REFUSING: compose cannot resolve the dev stack from "$(call sq,$(DEV_ENV_FILE))" to tell its one-shot services from the long-running ones (run its config to see why; not printed here: it carries values)"; exit 1; }; \
once=$$(printf '%s\n' "$$model" | awk '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { s = $$1; sub(/:$$/, "", s); S[s] = 1; dep = 0; next } /^    [^ ]/ { dep = ($$0 == "    depends_on:"); if ($$1 == "restart:") { r = $$2; gsub(/["\047]/, "", r); R[s] = r } next } dep && /^      [^ ]/ { d = $$1; sub(/:$$/, "", d); next } dep && $$0 == "        condition: service_completed_successfully" { T[d] = 1 } END { for (x in T) if ((x in S) && (!(x in R) || R[x] == "no" || R[x] ~ /^on-failure/)) print x }' | sort -u); \
long=$$(printf '%s\n' "$$svcs" | awk -v once=" $$(echo $$once) " '$$0 != "" && index(once, " " $$0 " ") == 0'); \
ib_up_why() { for s in $$1; do \
  ps=$$($(dev_compose) ps -a --format '{{.Name}} {{.State}} {{.ExitCode}} {{.Health}}' "$$s" 2>/dev/null) || ps=; \
  [ -n "$$ps" ] || { echo "FAIL  $$s: compose reports no container for it"; continue; }; \
  printf '%s\n' "$$ps" | while read -r n st ec hl; do \
    case "$$st $$hl" in "running healthy"|"running ") continue ;; esac; \
    why=$$(docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Output}}{{end}}{{end}}' "$$n" 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1); \
    x=; [ "$$st" != exited ] || x=" (exit code $$ec)"; \
    echo "FAIL  $$s ($$n) is $$st$${hl:+ and $$hl}$$x$${why:+; its health check last said: $$why}"; \
    [ "$$st $$ec" != "exited 0" ] || echo "      $$s exited 0. If it runs once and exits (restart: \"no\"), declare it one-shot: the service that needs it gets depends_on: <it>: condition: service_completed_successfully. dev-pin then waits only for the long-running services and judges it by exiting 0."; \
  done; done; }; \
ib_snap=$$(for i in $$($(dev_compose) ps -a -q $$long 2>/dev/null); do docker inspect -f '{{.Id}} {{.RestartCount}}' "$$i" 2>/dev/null; done) || ib_snap=; \
ib_rc=0; \
if [ -z "$$once" ] || [ -z "$$long" ]; then \
  $(dev_compose) up -d --wait --wait-timeout $(call sq,$(DEV_WAIT_TIMEOUT)) || ib_rc=$$?; \
else \
  $(dev_compose) up -d --wait --wait-timeout $(call sq,$(DEV_WAIT_TIMEOUT)) $$long || ib_rc=$$?; \
fi; \
$(if $(strip $(DEV_RECREATE)),$(dev_up_judge_twice),$(dev_up_judge)); \
if [ -n "$$once" ] && [ -n "$$long" ]; then \
  for s in $$once; do st=$$($(dev_compose) ps -a --format '{{.State}} {{.ExitCode}} {{.Label "com.docker.compose.oneoff"}}' "$$s" | awk '$$3 == "False" { print $$1, $$2 }' | sort -u); \
    [ "$$st" = "exited 0" ] || { echo "FAIL: the one-shot service $$s did not exit 0 (compose reports: $${st:-no container}), so the dev stack is not up"; exit 1; }; done; \
fi$(foreach s,$(DEV_RECREATE),; $(call dev_recreate,$(s)))
endef

override define dev_recreate_sick
case " $$ib_sick " in *" "$(call sq,$(1))" "*) $(call dev_recreate,$(1)); [ -z "$$ch" ] || ib_did="$$ib_did "$(call sq,$(1)) ;; esac
endef
# With a DEV_RECREATE service in the stack, a failed judge is not always the verdict. On the config
# it started with, such a service may not be able to serve this deploy (the app moved to an address
# only the new one names): it fails, and a recreate that ran only after a passing judge would never
# come, on any retry. So when every service that failed is one of DEV_RECREATE, failed by its health
# check alone (it runs, on this deploy's configuration), each whose own config changed is recreated
# on it, and if any was the stack is judged once more. Any other failure stands at once and recreates nothing: the rest of the
# stack is not this deploy, or is broken, and an old app still serving behind its old proxy keeps it.
override define dev_up_judge_twice
ib_judge() { $(dev_up_judge); }; ib_try=1; set +e; ib_judge; ib_j=$$?; set -e; ib_try=; \
if [ "$$ib_j" != 0 ]; then \
  [ -z "$$ib_hard" ] || exit 1; \
  for s in $$ib_sick; do case " "$(call sq,$(strip $(DEV_RECREATE)))" " in *" $$s "*) ;; *) exit 1 ;; esac; done; \
  ib_did=$(foreach s,$(DEV_RECREATE),; $(call dev_recreate_sick,$(s))); \
  [ -n "$$ib_did" ] || exit 1; \
  echo "NOTE  the FAIL above is$$ib_did on the config it started with; it now runs the changed one, and the stack is judged again"; \
  ib_judge; \
fi
endef

# What `up --wait` returned is not the verdict. Compose judges a service it did not recreate by the
# health status its container last recorded, before the deploy: a proxy left unhealthy by an outage
# fails a good rollback at once, a proxy whose probe the deploy breaks passes until its next probes run
# with nobody watching, and a service with no healthcheck counts as up while it crash-loops. Whatever
# `up` returned, each container of every long-running service (a `compose run`
# container is not one) must run with no restart since before the `up` (none since it was created, for
# one the `up` created), and: one the `up` created and that has a healthcheck, turn healthy; one it did
# not recreate, pass a health check that STARTED after the `up` returned. Each is waited for up to
# DEV_WAIT_TIMEOUT, or one interval of its own healthcheck plus its timeout when that is longer. Then
# each must stay up, with the same restart count and start time, until DEV_SETTLE seconds after the
# `up`. When `up` itself failed, each container must also carry this deploy's configuration (compose's
# config-hash label, against `config --hash`), or the failure stands, named.
override define dev_up_judge
ib_fail=; ib_sick=; ib_hard=; ib_wait=; ib_all=; ib_t=$(call sq,$(DEV_WAIT_TIMEOUT)); ib_sl=$(call sq,$(DEV_SETTLE)); ib_t0=$$(date +%s); \
ib_last() { docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Start}}|{{.ExitCode}}{{println}}{{end}}{{end}}' "$$1" 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1 | tr ' ' '_'; }; \
ib_said() { docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Output}}{{end}}{{end}}' "$$1" 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1; }; \
ib_until() { ib_iv=$$(docker inspect -f '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Interval}} {{json .Config.Healthcheck.Timeout}}{{end}}' "$$1" 2>/dev/null) || ib_iv=; \
  set -- $$ib_iv 0 0; case "$$1$$2" in *[!0-9]*) set -- 0 0 ;; esac; \
  ib_w=$$((($$1 > 0 ? $$1 : 30000000000) / 1000000000 + ($$2 > 0 ? $$2 : 30000000000) / 1000000000 + 5)); \
  [ "$$ib_w" -ge "$$ib_t" ] || ib_w=$$ib_t; echo $$((ib_t0 + ib_w)); }; \
for s in $$long; do \
  ib_ids=$$($(dev_compose) ps -a -q "$$s" 2>/dev/null) || ib_ids=; ib_k=0; \
  ib_h=; [ "$$ib_rc" = 0 ] || ib_h=$$($(dev_compose) config --hash "$$s" 2>/dev/null | awk -v s="$$s" '$$1 == s { print $$2 }') || ib_h=; \
  for i in $$ib_ids; do \
    [ "$$(docker inspect -f '{{index .Config.Labels "com.docker.compose.oneoff"}}' "$$i" 2>/dev/null)" != True ] || continue; ib_k=$$((ib_k + 1)); \
    ib_id=$$(docker inspect -f '{{.Id}}' "$$i" 2>/dev/null) || ib_id=; \
    ib_st=$$(docker inspect -f '{{.RestartCount}} {{.State.Status}} {{with .State.Health}}{{.Status}}{{else}}none{{end}} {{.State.StartedAt}}' "$$i" 2>/dev/null) || ib_st=; \
    ib_n=$${ib_st%% *}; ib_r=$${ib_st#* }; ib_s=$${ib_r%% *}; ib_r=$${ib_r#* }; ib_hs=$${ib_r%% *}; ib_sa=$${ib_r#"$$ib_hs"}; ib_sa=$${ib_sa# }; \
    ib_pre=$$(printf '%s\n' "$$ib_snap" | awk -v i="$$ib_id" '$$1 == i { print $$2 }'); \
    if [ -z "$$ib_id" ] || [ -z "$$ib_st" ] || [ "$$ib_s" != running ]; then echo "FAIL  $$s ($$i) is $${ib_s:-gone} after the deploy, not running"; ib_fail=1; ib_hard=1; continue; fi; \
    [ "$${ib_pre:-0}" = "$$ib_n" ] || { echo "FAIL  $$s ($$i) restarted during the deploy (restart count $${ib_pre:-0}, then $$ib_n): it is crash-looping"; ib_fail=1; ib_hard=1; continue; }; \
    if [ "$$ib_rc" != 0 ]; then ib_hl=$$(docker inspect -f '{{index .Config.Labels "com.docker.compose.config-hash"}}' "$$i" 2>/dev/null) || ib_hl=; \
      [ -n "$$ib_h" ] && [ "$$ib_hl" = "$$ib_h" ] || { echo "FAIL  $$s ($$i) does not run this deploy's configuration: compose's wait failed before it was brought up to date"; ib_fail=1; ib_hard=1; continue; }; fi; \
    ib_all="$$ib_all $$s|$$i|$$ib_n|$$ib_sa"; \
    if [ "$$ib_hs" != none ]; then ib_by=$$(ib_until "$$i"); \
      if [ -n "$$ib_pre" ]; then ib_l=$$(ib_last "$$i") || ib_l=; ib_wait="$$ib_wait $$s|$$i|$$ib_by|$${ib_l%|*}"; else ib_wait="$$ib_wait $$s|$$i|$$ib_by|new"; fi; fi; \
  done; \
  [ "$$ib_k" -gt 0 ] || [ "$$ib_rc" = 0 ] || { echo "FAIL  $$s: compose reports no container for it after the deploy"; ib_fail=1; ib_hard=1; }; \
done; \
while [ -n "$$ib_wait" ]; do \
  ib_next=; for w in $$ib_wait; do s=$${w%%|*}; ib_r=$${w#*|}; i=$${ib_r%%|*}; ib_r=$${ib_r#*|}; ib_by=$${ib_r%%|*}; k=$${ib_r#*|}; ib_keep=; \
    if [ "$$k" = new ]; then ib_hs=$$(docker inspect -f '{{with .State.Health}}{{.Status}}{{end}}' "$$i" 2>/dev/null) || ib_hs=; \
      case "$$ib_hs" in healthy) ;; starting) ib_keep=$$w ;; *) echo "FAIL  $$s ($$i) is $${ib_hs:-gone} by its own health check: $$(ib_said "$$i")"; ib_fail=1; ib_sick="$$ib_sick $$s" ;; esac; \
    else ib_l=$$(ib_last "$$i") || ib_l=; \
      if [ -z "$$ib_l" ] || [ "$${ib_l%|*}" = "$$k" ]; then ib_keep=$$w; \
      elif [ "$${ib_l##*|}" = 0 ]; then echo "$$s ($$i): healthy by a health check started after the deploy"; \
      else ib_keep="$$s|$$i|$$ib_by|$${ib_l%|*}"; fi; fi; \
    if [ -n "$$ib_keep" ]; then if [ "$$(date +%s)" -lt "$$ib_by" ]; then ib_next="$$ib_next $$ib_keep"; \
      else ib_o=$$(ib_said "$$i") || ib_o=; echo "FAIL  $$s ($$i) passed no health check started after the deploy within $$((ib_by - ib_t0))s$${ib_o:+; its health check last said: $$ib_o}"; ib_fail=1; ib_sick="$$ib_sick $$s"; fi; fi; \
  done; ib_wait=$$ib_next; \
  [ -z "$$ib_wait" ] || sleep 1; \
done; \
ib_left=$$((ib_t0 + ib_sl - $$(date +%s))); [ -z "$$ib_all" ] || [ "$$ib_left" -le 0 ] || sleep "$$ib_left"; \
for e in $$ib_all; do s=$${e%%|*}; ib_r=$${e#*|}; i=$${ib_r%%|*}; ib_r=$${ib_r#*|}; ib_n=$${ib_r%%|*}; ib_sa=$${ib_r#*|}; \
  ib_st=$$(docker inspect -f '{{.RestartCount}} {{.State.Status}} {{.State.StartedAt}}' "$$i" 2>/dev/null) || ib_st=; \
  [ "$$ib_st" = "$$ib_n running $$ib_sa" ] || { echo "FAIL  $$s ($$i) did not stay up for $${ib_sl}s after the deploy (restart count $$ib_n, started $$ib_sa; then: $${ib_st:-gone}): it is crash-looping or was restarted"; ib_fail=1; ib_hard=1; }; \
done; \
if [ -n "$$ib_fail" ]; then [ "$$ib_rc" = 0 ] || ib_up_why "$${long:-$$svcs}"; [ -z "$${ib_try:-}" ] || return 1; exit 1; fi; \
[ "$$ib_rc" = 0 ] || echo "NOTE  compose's wait failed (exit $$ib_rc) on a health status recorded before this deploy; every service runs this deploy's configuration and passed a health check started after it"
endef

# DEV_RECREATE names services whose bind-mounted config compose cannot see change, each with the
# paths it starts from and an optional check run first in a throwaway container:
#   DEV_RECREATE := nginx
#   nginx_RECREATE_PATHS := nginx/nginx.conf nginx/templates
#   nginx_RECREATE_CHECK := nginx -t
# After `up --wait`, a service whose paths changed is checked, then recreated alone. Nothing enters
# the compose model. A missing path, an empty path list and a service the stack does not run refuse.
# The compose lane only.
# "changed" is the CONTENT, never an mtime: a hash of the paths' files (each one's name and its
# content's git blob id, a link followed to the file it names), against the hash recorded per container
# id in the git directory (`luxarch-dev-recreate/<service>`) when the lane last started or recreated it.
# An mtime compared with the container's start misses an older-mtime copy (`cp -p`, an extract), a
# renamed file, and clock skew between the file server and the docker host, each of which goes live
# unchecked at the next restart. A link that resolves outside the checkout (or nowhere) refuses: what
# the service starts from is the repo's. A container with no record that the `up` did not create (the
# first deploy on this block) is recreated once. A recreate refuses changes to the paths, or to a file a
# link in them names, that are not committed (an edit would go live unreviewed), and the paths are
# hashed again after it: a change while it was checked FAILs.
override define dev_recreate
s=$(call sq,$(1)); \
case "$$s" in ''|-*|*[!A-Za-z0-9._-]*) echo "REFUSING: DEV_RECREATE entry '$$s' is not a compose service name"; exit 1 ;; esac; \
[ -n $(call sq,$(strip $($(1)_RECREATE_PATHS))) ] || { \
  echo "REFUSING: DEV_RECREATE names $$s but "$(call sq,$(1)_RECREATE_PATHS)" is empty: name the bind-mounted config it starts from"; exit 1; }; \
for p in $(call sqw,$($(1)_RECREATE_PATHS)); do case "$$p" in -*|/*|..|../*|*/..|*/../*) \
    echo "REFUSING: "$(call sq,$(1)_RECREATE_PATHS)" names $$p: each is a path inside the repo"; exit 1 ;; esac; \
  [ -e "$$p" ] || { echo "REFUSING: "$(call sq,$(1)_RECREATE_PATHS)" names $$p, which is not in this checkout: a misspelt path would never recreate $$s"; exit 1; }; done; \
ids=$$($(dev_compose) ps -q "$$s" 2>/dev/null) || ids=; \
[ -n "$$ids" ] || { echo "REFUSING: DEV_RECREATE names $$s, but the dev stack runs no container for $$s"; exit 1; }; \
ib_root=$$(pwd -P); ib_ln=$$(find -L $(call sqw,$($(1)_RECREATE_PATHS)) -print 2>/dev/null | while IFS= read -r f; do [ -L "$$f" ] || continue; \
  r=$$(realpath -- "$$f" 2>/dev/null) && case "$$r/" in "$$ib_root"/*) printf 'ok %s\n' "$$r";; *) printf 'out %s\n' "$$f";; esac || printf 'out %s\n' "$$f"; done); \
ib_bad=$$(printf '%s\n' "$$ib_ln" | sed -n 's/^out //p' | tr '\n' ' '); [ -z "$$ib_bad" ] || { \
  echo "REFUSING: "$(call sq,$(1)_RECREATE_PATHS)" holds a link that resolves outside this checkout or nowhere ($$ib_bad): what $$s starts from must be in the repo"; exit 1; }; \
ib_tg=$$(printf '%s\n' "$$ib_ln" | sed -n 's/^ok //p'); \
ib_rh() { find -L $(call sqw,$($(1)_RECREATE_PATHS)) -type f -print | LC_ALL=C sort | while IFS= read -r f; do printf 'f %s %s\n' "$$f" "$$(git hash-object --no-filters --stdin < "$$f")"; done | git hash-object --stdin; }; \
ib_rd=$$(git rev-parse --git-common-dir)/luxarch-dev-recreate && mkdir -p "$$ib_rd" || { echo "REFUSING: no git directory to record which config $$s's container runs"; exit 1; }; ib_rf=$$ib_rd/$$s; \
h=$$(ib_rh) && [ -n "$$h" ] || { echo "REFUSING: could not hash "$(call sq,$(1)_RECREATE_PATHS)", so nothing says whether $$s runs its current config"; exit 1; }; \
ch=; why=; for id in $$ids; do fid=$$(docker inspect -f '{{.Id}}' "$$id" 2>/dev/null) && [ -n "$$fid" ] || { \
    echo "REFUSING: could not read $$s's container $$id, so nothing says whether it runs its current config"; exit 1; }; \
  rec=; [ ! -f "$$ib_rf" ] || rec=$$(awk -v i="$$fid" '$$1 == i { print $$2 }' "$$ib_rf"); \
  if [ "$$rec" = "$$h" ]; then :; \
  elif [ -z "$$rec" ] && ! printf '%s\n' "$${ib_snap:-}" | awk -v i="$$fid" '$$1 == i { f = 1 } END { exit !f }'; then :; \
  elif [ -z "$$rec" ]; then ch=1; why="no record of the config its container started from"; \
  else ch=1; why="its config changed since its container started"; fi; done; \
if [ -n "$$ch" ]; then \
  ib_dirty=$$(git status --porcelain --untracked-files=all -- $(call sqw,$($(1)_RECREATE_PATHS)) $$ib_tg) || { echo "REFUSING: git cannot say whether "$(call sq,$(1)_RECREATE_PATHS)" is committed"; exit 1; }; \
  [ -z "$$ib_dirty" ] || { echo "REFUSING: $$s's config has changes that are not committed ($$(printf '%s\n' "$$ib_dirty" | head -n 3 | tr '\n' ' ')), and a recreate would put them live unreviewed: commit them, then deploy"; exit 1; }; \
  $(if $(strip $($(1)_RECREATE_CHECK)),$(call dev_recreate_check,$(1)) || { \
    echo "FAIL  $$s's changed config fails its check ("$(call sq,$(strip $($(1)_RECREATE_CHECK)))"): $$s is not recreated and keeps running its previous one"; exit 1; }; )\
  $(dev_compose) up -d --wait --wait-timeout $(call sq,$(DEV_WAIT_TIMEOUT)) --force-recreate --no-deps "$$s" || { ib_up_why "$$s"; exit 1; }; \
  h2=$$(ib_rh) || h2=; [ "$$h2" = "$$h" ] || { echo "FAIL  $$s's config changed while it was checked and recreated, so what runs is not what was checked: deploy again"; exit 1; }; \
  echo "$$s: recreated ($$why)"; \
  ids=$$($(dev_compose) ps -q "$$s" 2>/dev/null) || ids=; \
fi; \
for id in $$ids; do fid=$$(docker inspect -f '{{.Id}}' "$$id" 2>/dev/null) && printf '%s %s\n' "$$fid" "$$h"; done > "$$ib_rf.new" && mv -f "$$ib_rf.new" "$$ib_rf"
endef

# The check runs while the service's own container holds its fixed addresses. `compose run` hands
# the throwaway container the service's networks with their `ipv4_address` / `ipv6_address` /
# `mac_address`, which docker refuses ("Address already in use"), so for a service that pins one the
# check runs on compose's resolved model of the stack (`config`: the same image, mounts and
# environment), read from stdin, with only those keys of that service dropped. A service that pins
# no address runs its check as `$(dev_compose) run`.
override define dev_recreate_check
m=$$($(dev_compose) config 2>/dev/null) || { \
  echo "REFUSING: compose cannot resolve the dev stack from "$(call sq,$(DEV_ENV_FILE))" to run $$s's check (run its config to see why; not printed here: it carries values)"; exit 1; }; \
fx=$$(printf '%s\n' "$$m" | awk -v s="$$s" '/^[^ ]/ { top = $$0; in_s = 0; print; next } top == "services:" && /^  [^ ]/ { in_s = ($$1 == s ":"); print; next } in_s && /^ +(ipv4_address|ipv6_address|mac_address):/ { next } { print }'); \
if [ "$$fx" = "$$m" ]; then \
  $(dev_compose) run --rm --no-deps -T "$$s" $(call sqw,$($(1)_RECREATE_CHECK)); \
else \
  printf '%s\n' "$$fx" | $(dev_compose_model) run --rm --no-deps -T "$$s" $(call sqw,$($(1)_RECREATE_CHECK)); \
fi
endef

# The migration's compose over pin_env_tag's rewritten "$$tmp"; its service (ib_ms) and model (ib_mm).
override define dev_migrate_compose
docker compose $(foreach f,$(dev_compose_file),-f $(call sq,$(f))) --env-file "$$tmp" $(foreach p,$(DEV_PROFILES),--profile $(call sq,$(p)))
endef
override define dev_migrate_model
docker compose --env-file "$$tmp" $(foreach p,$(DEV_PROFILES),--profile $(call sq,$(p))) -f -
endef
override define dev_migrate_service
ib_mm=$$($(dev_migrate_compose) config 2>/dev/null) || { echo "REFUSING: compose cannot resolve the dev stack from "$(call sq,$(DEV_ENV_FILE))" at TAG=$$t to run its migration (run its config to see why; not printed here: it carries values); nothing written"; exit 1; }; \
ib_ms=$(call sq,$(strip $(DEV_MIGRATE_SERVICE))); case "$$ib_ms" in -*|*[!A-Za-z0-9._-]*) echo "REFUSING: DEV_MIGRATE_SERVICE '$$ib_ms' is not a compose service name"; exit 1 ;; esac; \
if [ -z "$$ib_ms" ]; then ib_ms=$$(printf '%s\n' "$$ib_mm" | awk -v img=$(call sq,$(call img_base,$(IMAGE_PRIMARY))):"$$t" '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { s = $$1; sub(/:$$/, "", s); next } /^    image: / { v = substr($$0, 12); gsub(/^["\047]|["\047]$$/, "", v); if (v == img) { print s; exit } }'); \
  [ -n "$$ib_ms" ] || { echo "REFUSING: DEV_MIGRATE is set ("$(call sq,$(strip $(DEV_MIGRATE)))"), and no service of the dev stack runs "$(call sq,$(call img_base,$(IMAGE_PRIMARY)))":$$t to run it in: set DEV_MIGRATE_SERVICE to the service whose image holds the migrations; nothing written"; exit 1; }; \
else printf '%s\n' "$$ib_mm" | awk -v s="$$ib_ms" '/^[^ ]/ { top = $$0; next } top == "services:" && $$0 == "  " s ":" { f = 1 } END { exit !f }' || { echo "REFUSING: DEV_MIGRATE_SERVICE is $$ib_ms, which the dev stack does not run; nothing written"; exit 1; }; fi; ib_dn=$$(printf '%s\n' "$$ib_mm" | awk -v s="$$ib_ms" 'function flush() { if (n != "" && req) print n; n = "" } /^[^ ]/ { flush(); top = $$0; next } top != "services:" { next } /^  [^ ]/ { flush(); in_s = ($$1 == s ":"); d = 0; next } in_s && /^    [^ ]/ { flush(); d = ($$0 == "    depends_on:"); next } in_s && d && /^      [^ ]/ { flush(); n = $$1; sub(/:$$/,"", n); req = 1; next } in_s && d && $$0 == "        required: false" { req = 0 } END { flush() }'); ib_do=$$(printf '%s\n' "$$ib_mm" | awk -v s="$$ib_ms" -v need=" $$(echo $$ib_dn) " '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { c = $$1; sub(/:$$/, "", c); d = 0; next } /^    [^ ]/ { d = (c == s && $$0 == "    depends_on:"); if ($$1 == "restart:") { r = $$2; gsub(/["\047]/, "", r); R[c] = r } next } d && /^      [^ ]/ { n = $$1; sub(/:$$/, "", n); next } d && $$0 == "        condition: service_completed_successfully" { T[n] = 1 } END { for (x in T) if (index(need, " " x " ") && (!(x in R) || R[x] == "no" || R[x] ~ /^on-failure/)) print x }' | sort); ib_dr=$$(printf '%s\n' "$$ib_mm" | awk '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { c = $$1; sub(/:$$/, "", c); next } /^    restart: / { r = $$2; gsub(/["\047]/, "", r); if (r ~ /^on-failure/) print c }'); ib_dl=$$(printf '%s\n' $$ib_dn | awk -v once=" $$(echo $$ib_do) " '$$0 != "" && index(once, " " $$0 " ") == 0')
endef
# A deploy that would recreate a network the stack is attached to refuses before anything stops,
# before the pin is written and (dev-deploy) before the build. Compose recreates a project network
# whose definition changed (an edited subnet or ip_range, a rename): it stops the containers of the
# services it was asked for, then removes the network. Asked for the migration's database alone, it
# stops it, cannot remove a network the app still holds, and leaves it down under the running app.
# Compose itself is asked: `--dry-run create --no-recreate` of the whole stack changes
# nothing and prints the networks it would remove (its own rule: the hash of the definition against
# the live network's com.docker.compose.config-hash label; an external network, and one with no such
# label, is never recreated). One no container is on, a stopped one included, is left to compose: a
# container that exited keeps the removed network's id and cannot start again. The step named is
# compose's `down` by project name, run where no compose file is: it goes by compose's labels, so it
# also takes what this compose file does not name (a removed service, another profile's, a renamed
# network), which a `down` of this file leaves in place, and any other stack of the same project (a
# second dev stack, a demo), so every container it takes is listed. It leaves a `compose run`
# container running, and the network with it, so those are named first. The output form is
# set here, since a COMPOSE_PROGRESS in the shell would hide the lines read. Never model the rule
# here: compose changes it between versions.
override define dev_networks_plan
--dry-run create --no-recreate < /dev/null 2>&1
endef
override define dev_networks_judge
ib_nb=; for ib_n in $$(printf '%s\n' "$$ib_np" | grep -oE 'Network [^ ]+ +Remov(ing|ed)' | awk '{ print $$2 }' | sort -u); do \
  ib_na=$$(docker ps -a --filter "network=$$ib_n" --format '{{.Names}}' < /dev/null 2>/dev/null) || ib_na="what docker could not list"; \
  [ -z "$$ib_na" ] || ib_nb="$$ib_nb $$ib_n (attached: $$(echo $$ib_na))"; done; \
[ -z "$$ib_nb" ] || { ib_pj=$$($(dev_compose) config < /dev/null 2>/dev/null | sed -n 's/^name: *//p' | head -n 1 | tr -d "\"'") || ib_pj=; ib_po=$$(docker ps -a --filter "label=com.docker.compose.project=$$ib_pj" --filter label=com.docker.compose.oneoff=True --format '{{.Names}}' < /dev/null 2>/dev/null) || ib_po=; ib_pa=$$(docker ps -a --filter "label=com.docker.compose.project=$$ib_pj" --filter label=com.docker.compose.oneoff=False --format '{{.Names}}' < /dev/null 2>/dev/null) || ib_pa="what docker could not list"; echo "REFUSING: this deploy changes the definition of a network the dev stack is running on, and compose would stop the containers on it to recreate it:$$ib_nb. Nothing is stopped, migrated or written. It needs one step, once, when the dev stack may be down, and it is the operator's to run. It keeps the named volumes, and takes down every container of the project ($$(echo $$ib_pa)): start any other stack among them again afterwards. $${ib_po:+It leaves the compose run container(s) $$(echo $$ib_po) on the network: first let each finish, or remove it (docker rm -f). }From a directory that holds no compose file (your home directory), run: "$(call sq,$(if $(filter-out local,$(IB_DEV_HOST)),DOCKER_HOST=ssh://$(IB_DEV_HOST) ))"docker compose -p $${ib_pj:-<project>} down. Then deploy again. A container listed that is not this stack's is disconnected first (docker network disconnect)"; exit 1; }
endef
override define dev_networks
ib_np=$$(COMPOSE_PROGRESS=plain COMPOSE_ANSI=never $(dev_migrate_compose) $(dev_networks_plan)) || { \
  echo "REFUSING: compose could not plan this deploy at TAG=$$t, so nothing shows whether it would recreate a network under the running stack; nothing is stopped, migrated or written. Run: "$(call sq,$(if $(filter-out local,$(IB_DEV_HOST)),DOCKER_HOST=ssh://$(IB_DEV_HOST) ))"TAG=$$t "$(call sq,$(dev_compose) --dry-run create --no-recreate)", to see why (not printed here: compose's messages carry values)"; exit 1; }; \
$(dev_networks_judge)
endef
# pin_env_tag's `$(6)` hooks: the migration (dev-pin), and the check before the build (dev-deploy).
# What the migration's service depends on is started first, recreating nothing. A dependency it
# declares one-shot (`condition: service_completed_successfully`, restart `no` or `on-failure`, as
# dev_up reads one) is started with `up -d --no-recreate` and judged by exiting 0 within
# DEV_WAIT_TIMEOUT; the others with `up --wait`. Given the one-shot alone, without the service that
# declares it, `up --wait` judges it running-or-healthy and fails as soon as it exits, 0 included.
# A one-shot is judged by its own containers (compose's oneoff label False), never a `compose run`
# of it left behind, here and in dev_up; one that restarts on-failure is waited for until it exits 0.
override define dev_migrate
$(dev_networks); \
if [ -n $(call sq,$(strip $(DEV_MIGRATE))) ]; then $(dev_migrate_service); \
  ib_fx=$$(printf '%s\n' "$$ib_mm" | awk -v s="$$ib_ms" '/^[^ ]/ { top = $$0; in_s = 0; print; next } top == "services:" && /^  [^ ]/ { in_s = ($$1 == s ":"); print; next } in_s && /^ +(ipv4_address|ipv6_address|mac_address):/ { next } { print }'); \
  if [ -n "$$ib_dn" ]; then echo "starting what the migration in $$ib_ms needs, recreating nothing: $$(echo $$ib_dn)"; if [ -n "$$ib_dl" ]; then $(dev_migrate_compose) up -d --no-recreate --wait --wait-timeout $(call sq,$(DEV_WAIT_TIMEOUT)) $$ib_dl < /dev/null || { ib_bad=$$($(dev_migrate_compose) ps -a --format '{{.Service}} {{.State}} {{.Health}}' < /dev/null | awk -v need=" $$(echo $$ib_dl) " 'index(need, " " $$1 " ") && !($$2 == "running" && ($$3 == "" || $$3 == "healthy")) { printf "%s ", $$1 }'); echo "REFUSING: what the migration in $$ib_ms needs is not healthy in the dev stack after starting it: $${ib_bad:-$$(echo $$ib_dl)}(see above); nothing written"; exit 1; }; fi; if [ -n "$$ib_do" ]; then $(dev_migrate_compose) up -d --no-recreate $$ib_do < /dev/null || { echo "REFUSING: compose could not start the one-shot service(s) the migration in $$ib_ms needs in the dev stack: $$(echo $$ib_do) (see above); nothing written"; exit 1; }; ib_t0=$$(date +%s); for ib_o in $$ib_do; do while ib_st=$$($(dev_migrate_compose) ps -a --format '{{.State}} {{.ExitCode}} {{.Label "com.docker.compose.oneoff"}}' "$$ib_o" < /dev/null | awk '$$3 == "False" { print $$1, $$2 }' | sort -u) && [ -n "$$ib_st" ] && { printf '%s\n' "$$ib_st" | grep -qv '^exited ' || { [ "$$ib_st" != "exited 0" ] && case " $$(echo $$ib_dr) " in *" $$ib_o "*) true ;; *) false ;; esac; }; } && [ $$(($$(date +%s) - ib_t0)) -lt $(call sq,$(DEV_WAIT_TIMEOUT)) ]; do sleep 1; done; [ "$$ib_st" = "exited 0" ] || { echo "REFUSING: the one-shot service $$ib_o, which the migration in $$ib_ms needs to have completed (service_completed_successfully), did not exit 0 in the dev stack within "$(call sq,$(DEV_WAIT_TIMEOUT))"s of starting it (compose reports: $${ib_st:-no container}); nothing written"; exit 1; }; done; fi; fi; echo "migrating: "$(call sq,$(strip $(DEV_MIGRATE)))" in $$ib_ms at TAG=$$t, before the stack restarts on it"; \
  if [ "$$ib_fx" = "$$ib_mm" ]; then $(dev_migrate_compose) run --rm --no-deps -T "$$ib_ms" $(call sqw,$(DEV_MIGRATE)); else printf '%s\n' "$$ib_fx" | $(dev_migrate_model) run --rm --no-deps -T "$$ib_ms" $(call sqw,$(DEV_MIGRATE)); fi || { \
    echo "FAIL  the migration ("$(call sq,$(strip $(DEV_MIGRATE)))" in $$ib_ms at TAG=$$t) failed: nothing is written to $$f and the stack is not restarted, so it keeps running the build it ran. Fix the migration, then deploy again"; exit 1; }; \
else echo "migrations: none run (DEV_MIGRATE is empty: no alembic.ini at the first image's build context; set DEV_MIGRATE to the command that applies this image's migrations)"; fi
endef
# dev-deploy's early look at the networks, before the build: at the tag the env file holds, since
# the new one is not published yet. A plan compose cannot make here is judged by dev-pin.
override define ib_pin_dry
ib_np=$$(env -u TAG COMPOSE_PROGRESS=plain COMPOSE_ANSI=never $(dev_compose) $(dev_networks_plan)) || ib_np=; $(dev_networks_judge); \
$(if $(strip $(DEV_MIGRATE)),$(dev_migrate_service); )exit 0
endef
# luxarch:dev-lane end - DO NOT edit this marker line: the image block's runtime guard reads its range.

# luxarch:gh-release asset v4 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit gh-release`.
# ── The GitHub Release, and the public copy it follows ───────────────────────────────────────────
# Emitted by `luxarch --emit gh-release`. Paste it directly BELOW the image block (v38 or later), in the
# same makefile: the block's `release` and `release-public` run its macros, every block target refuses
# without it, and the block's inline guard checks these lines as its own.
# The GitHub Release: this version's user-facing notes on the repo's /releases page (--doc
# FLEET-RELEASE-PROCESS §9, `repo.github_release_wired`). `release` runs it last, and checks
# everything it needs
# BEFORE the first push, against the REMOTE: `gh release create --verify-tag` needs the tag on GitHub, so
# a tag that exists only locally would let the image push and the Release fail. If the Release step
# still fails, re-run `make gh-release` alone: it is idempotent, and it needs the pushed tag, not HEAD
# (`release` refuses an already-released version, and HEAD moves on after the release commit). With
# PUBLIC_REGISTRY set, `release-public` runs it last instead, after the public copy.
# RELEASE_NOTES is found, not assumed: `<app>/release_notes/$(VERSION).md` wherever the app lives, up to
# three directories down (`app/`, `src/<pkg>/`, `apps/backend/app/`). Set it above the image block only when
# more than one app ships notes.
RELEASE_NOTES ?= $(wildcard release_notes/$(VERSION).md */release_notes/$(VERSION).md */*/release_notes/$(VERSION).md */*/*/release_notes/$(VERSION).md)

# The Release is created, and read back, on ORIGIN's GitHub repository, named to gh with `-R
# github.com/<owner>/<repo>` on every `gh release` call. Without it gh acts on the repository IT
# resolves (GH_REPO in the shell, `gh repo set-default`, an `upstream` remote), where another app with
# the same tag passes `--verify-tag`, and the read-back would vouch for that repository. origin's URL is
# read as git expands it (`git remote get-url origin`, the URL `require_origin_tag` asked for the tag):
# https or ssh on github.com (ssh over port 443 at ssh.github.com too), or it refuses (an ssh host
# alias names no host it can check; the URL is not printed: it may carry a token). A GH_REPO
# naming another repository refuses, so a shell set up for another repo is never silently overridden.
override define gh_release_repo
ib_gho=$$(git remote get-url origin 2>/dev/null) || { echo "REFUSING: this checkout has no origin remote, so nothing names the GitHub repository the Release belongs to"; exit 1; }; \
ib_ghr=$$(printf '%s\n' "$$ib_gho" | awk 'NR == 1 { u = tolower($$0) } END { if (NR != 1) exit; if (!sub(/^(https?:\/\/([^\/@]*@)?github\.com(:443)?\/|ssh:\/\/([^\/@]*@)?(github\.com(:22)?|ssh\.github\.com(:443)?)\/|([^\/@:]*@)?github\.com:)/, "", u)) exit; sub(/\/$$/, "", u); sub(/\.git$$/, "", u); if (u ~ /^[a-z0-9_.-]+\/[a-z0-9_.-]+$$/ && u !~ /\/\.+$$/) print u }'); \
[ -n "$$ib_ghr" ] || { echo "REFUSING: origin's URL is not a github.com repository (https://github.com/<owner>/<repo>, git@github.com:<owner>/<repo>, or ssh://git@ssh.github.com:443/<owner>/<repo>), so it names no GitHub repository for the Release. An ssh host alias (git@<alias>:<owner>/<repo>) does not say which host it is: set origin to one of those forms (git remote set-url origin git@github.com:<owner>/<repo>.git)"; exit 1; }; \
[ -z "$${GH_REPO:-}" ] || [ "$$(printf '%s\n' "$$GH_REPO" | tr 'A-Z' 'a-z' | sed -e 's|^https://||' -e 's|^github\.com/||' -e 's|\.git$$||' -e 's|/$$||')" = "$$ib_ghr" ] || { \
  echo "REFUSING: GH_REPO is '$$GH_REPO', and origin is github.com/$$ib_ghr: the Release belongs to origin's repository. Unset GH_REPO"; exit 1; }
endef

override define gh_release_preflight
$(gh_release_image_block)command -v gh >/dev/null 2>&1 || { echo "REFUSING: the GitHub CLI (gh) is not installed; the release publishes its notes with it"; exit 1; }; \
ghv=$$(gh --version 2>/dev/null | head -n 1 || true); \
printf '%s\n' "$$ghv" | grep -Eq '^gh version [0-9]+\.[0-9]+\.[0-9]+' || { \
  echo "REFUSING: $$(command -v gh) is not the GitHub CLI: its --version printed '$$ghv', not 'gh version X.Y.Z'. Reinstall gh"; exit 1; }; \
ghh=$$(gh release view --help 2>&1 || true); case "$$ghh" in *--json*) ;; *) \
  echo "REFUSING: $$ghv is too old: its gh release view takes no --json, which the release reads the Release back with. Install a gh whose 'gh release view --help' lists --json"; exit 1 ;; esac; \
$(gh_release_repo); \
gh auth status --hostname github.com >/dev/null 2>&1 || { echo "REFUSING: gh is not authenticated to github.com (gh auth login)"; exit 1; }; \
set -- $(call sqw,$(RELEASE_NOTES)); if [ $$# -ne 1 ]; then \
  echo "REFUSING: need exactly ONE release notes file for "$(call sq,$(VERSION))", found $$#: "$(call sq,$(or $(RELEASE_NOTES),none)); \
  echo "Write <app>/release_notes/"$(call sq,$(VERSION))".md (luxarch --emit release-notes-guide), or set RELEASE_NOTES above the image block."; \
  exit 1; \
fi; \
$(require_origin_tag); \
$(gh_release_notes_tagged)
endef

# The notes published are the ones the tagged commit holds (`git cat-file blob v$(VERSION):<file>`,
# the path read from this directory), never the working tree's: an uncommitted edit, or one committed
# after the tag, would put text on the Release that the released commit does not carry. A tag that does
# not hold the notes file refuses, in the preflight, before anything is pushed. An absolute
# RELEASE_NOTES under this directory is read relative to it; one outside it names no file the tag holds.
override gh_release_notes_path = $(patsubst $(CURDIR)/%,%,$(strip $(RELEASE_NOTES)))
override define gh_release_notes_tagged
$(if $(filter /%,$(gh_release_notes_path)),echo "REFUSING: RELEASE_NOTES is "$(call sq,$(strip $(RELEASE_NOTES)))": outside this checkout ("$(call sq,$(CURDIR))") and so in no tagged commit. Set it to the notes file inside the repo"; exit 1; )\
git cat-file -e $(call sq,refs/tags/v$(VERSION)^{commit}:./$(gh_release_notes_path)) 2>/dev/null || { \
  echo "REFUSING: v"$(call sq,$(VERSION))" does not hold "$(call sq,$(strip $(RELEASE_NOTES)))": the GitHub Release publishes the notes the tagged commit holds. Commit the notes, then tag (a released tag is never moved: bump VERSION)"; exit 1; }
endef

# A Release is reported only when gh shows it published (by its tag, and not a draft): an exit
# status is no proof, and a `gh` that is not the GitHub CLI exits 0 having published nothing.
override define gh_release_shown
ib_ght=$$(gh release view $(call sq,v$(VERSION)) -R "github.com/$${ib_ghr:?}" --json tagName,isDraft --jq '.tagName + " " + (.isDraft | tostring)' 2>/dev/null || true); [ "$$ib_ght" = $(call sq,v$(VERSION))" false" ]
endef

override define gh_release_publish
if $(gh_release_shown); then \
  echo "GitHub Release v"$(call sq,$(VERSION))" already exists on github.com/$$ib_ghr, skipped (a Release, like its tag, is immutable)"; \
elif [ "$$ib_ght" = $(call sq,v$(VERSION))" true" ]; then \
  echo "REFUSING: GitHub Release v"$(call sq,$(VERSION))" is a draft, which nobody can see: publish or delete the draft v"$(call sq,$(VERSION)); exit 1; \
else \
  ( ib_nt=$$(mktemp) || { echo "REFUSING: mktemp failed, so there is no file to hand gh the tagged notes in; nothing was published"; exit 1; }; \
    trap 'trap "" HUP INT TERM; rm -f "$$ib_nt"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
    git cat-file blob $(call sq,refs/tags/v$(VERSION)^{commit}:./$(gh_release_notes_path)) > "$$ib_nt" || { \
      echo "REFUSING: could not read "$(call sq,$(strip $(RELEASE_NOTES)))" from v"$(call sq,$(VERSION))"; nothing was published"; exit 1; }; \
    gh release create $(call sq,v$(VERSION)) -R "github.com/$${ib_ghr:?}" --verify-tag --title $(call sq,$(VERSION)) --notes-file "$$ib_nt" || { \
      echo "REFUSING: gh release create v"$(call sq,$(VERSION))" failed; nothing was published"; exit 1; } ) || exit 1; \
  $(gh_release_shown) || { \
    echo "REFUSING: gh release create exited 0, but gh release view v"$(call sq,$(VERSION))" does not show the Release: nothing is published"; exit 1; }; \
  echo "Published GitHub Release v"$(call sq,$(VERSION))" on github.com/$$ib_ghr"; \
fi
endef

# With PUBLIC_REGISTRY set, users pull from there, so the GitHub Release follows the public copy:
# `release` leaves it to `release-public`, and a standalone `gh-release` refuses until every image's
# public `:$(VERSION)` exists (any answer but the manifest refuses, an unreachable registry too).
# And until the copy is the release, judged by digest as `release-public PUBLIC_RESUME=1` judges
# it: every image's public `:$(VERSION)` holds the digest of its released `:$(VERSION)` (another digest
# refuses: it is immutable, so bump VERSION), and with PUBLIC_LATEST its public `:latest` holds it too
# (a copy that stopped before `:latest` refuses and names the resume, which moves it and then publishes
# the Release). An older version, copied without moving `:latest`, runs with `PUBLIC_LATEST=` on the
# command line, as its copy did.
override define gh_release_public_check
case $(call sq,$(strip $(PUBLIC_LATEST))) in ''|1) ;; *) echo "REFUSING: PUBLIC_LATEST is empty or 1, not "$(call sq,$(PUBLIC_LATEST)); exit 1 ;; esac; \
docker manifest inspect $(call sq,$(call img_public,$(1))) >/dev/null 2>&1 || { \
  echo "REFUSING: "$(call sq,$(call img_public,$(1)))" is not published, and the GitHub Release follows the public copy (users pull from "$(call sq,$(PUBLIC_REGISTRY))"): make release-public publishes both"; exit 1; }; \
rd=$$(docker buildx imagetools inspect $(call sq,$(call img_version,$(1))) --format '{{.Manifest.Digest.Encoded}}' 2>/dev/null) || rd=; \
case "$$rd" in ''|*[!0-9a-f]*) echo "REFUSING: could not read the digest of the released "$(call sq,$(call img_version,$(1)))", so nothing proves "$(call sq,$(call img_public,$(1)))" is the release"; exit 1 ;; esac; \
pd=$$(docker buildx imagetools inspect $(call sq,$(call img_public,$(1))) --format '{{.Manifest.Digest.Encoded}}' 2>/dev/null) || pd=; \
case "$$pd" in ''|*[!0-9a-f]*) echo "REFUSING: could not read the digest of "$(call sq,$(call img_public,$(1)))", so nothing proves it is the release"; exit 1 ;; esac; \
[ "$$pd" = "$$rd" ] || { \
  echo "REFUSING: "$(call sq,$(call img_public,$(1)))" is PUBLISHED at another digest (sha256:$$pd) than the released "$(call sq,$(call img_version,$(1)))" (sha256:$$rd): the GitHub Release would name a public image that is not the release, and it is immutable. Bump VERSION."; exit 1; }$(if $(filter 1,$(strip $(PUBLIC_LATEST))),; \
ld=$$(docker buildx imagetools inspect $(call sq,$(call img_public_latest,$(1))) --format '{{.Manifest.Digest.Encoded}}' 2>/dev/null) || ld=; \
[ "$$ld" = "$$rd" ] || { \
  echo "REFUSING: "$(call sq,$(call img_public_latest,$(1)))" is not at the released digest sha256:$$rd (it reads '$${ld:-nothing}'): the public copy stopped before :latest. make release-public PUBLIC_RESUME=1 moves it and then publishes the GitHub Release. An older version that leaves :latest where it is: make gh-release PUBLIC_LATEST="; exit 1; })
endef

# The digest that goes public holds no build attestation and names no private registry. Provenance
# lists every base image by its full reference, the private registry's host and port included, and can
# hold the path of the checkout it was built in; `imagetools create` copies it with the images. buildx
# attaches one to every build it is not told otherwise, of one platform or of several, so every build
# the image and artifact-image blocks push passes `--provenance=false`, and what the digest holds is
# read before it is copied: an index that lists an attestation refuses.
#   $(1) the released ref  $(2) its repository (no tag)  $(3) the digest variable (`h` when empty)
override define public_clean
pl_at=$$(docker buildx imagetools inspect $(call sq,$(2))@sha256:$$$(or $(3),h) --format '{{if eq .Manifest.MediaType "application/vnd.oci.image.index.v1+json" "application/vnd.docker.distribution.manifest.list.v2+json"}}{{range .Manifest.Manifests}}{{if index .Annotations "vnd.docker.reference.type"}}attestation {{end}}{{end}}{{end}}') || { \
  echo "REFUSING: could not read what "$(call sq,$(1))" would publish; nothing is promoted to the public registry"; exit 1; }; \
[ -z "$$pl_at" ] || { \
  echo "REFUSING: "$(call sq,$(1))" carries a build attestation. It names the base images by their full reference, the private registry's included, and can name the checkout it was built in, and the public copy would publish it: nothing is promoted. The tag is immutable: publish a new one with this block, which attaches none (a release: bump VERSION; an artifact: commit)"; exit 1; }
endef

# And an image whose config holds the private registry's host refuses: its labels, its environment, its
# ONBUILD lines, and its history, where a build argument or a RUN line lands. The config is the one in
# the archive `docker save` wrote for the scan (`$$T`), every byte of it: buildx's `{{json .Image}}`
# leaves ONBUILD out. The host counts with any port or none, never inside a longer host name, and with
# JSON's and a URL's escapes read as the breaks they are. A one-word host (`registry`) counts where it
# reads as an address (after `//` or `@`, or before a port), and a loopback one only with its own port:
# a healthcheck asks `localhost` too.
#   $(1) the ref the archive was saved from
override define public_config_clean
pl_cn=$$(tar -xOf "$$T" manifest.json | grep -o '"Config":"[^"]*"' | head -n 1 | cut -d '"' -f 4) || pl_cn=; \
pl_cf=$$([ -n "$$pl_cn" ] && tar -xOf "$$T" "$$pl_cn") || pl_cf=; \
case "$$pl_cf" in '{'*) ;; *) \
  echo "REFUSING: could not read the image config of "$(call sq,$(1))", so nothing shows what the public copy would publish; nothing is promoted"; exit 1 ;; esac; \
pl_ho=$$(printf '%s\n' "$$pl_cf" | awk -v r=$(call sq,$(strip $(REGISTRY))) 'BEGIN { h = tolower(r); sub(/\/.*/, "", h); if (h !~ /^(localhost|127\.[0-9.]+|\[::1\])(:|$$)/) { sub(/:[0-9]+$$/, "", h); word = (h !~ /[.:]/) } if (h == "") bad = 1 } { s = tolower($$0); gsub(/\\u[0-9a-f][0-9a-f][0-9a-f][0-9a-f]|\\[bfnrt]|%[0-9a-f][0-9a-f]/, " ", s); o = 0; while (h != "" && (i = index(substr(s, o + 1), h)) > 0) { o += i; a = (o > 3 ? substr(s, o - 3, 3) : substr(s, 1, o - 1)); b = substr(s, o + length(h), 3); if (a ~ /[a-z0-9]$$/ || a ~ /[a-z0-9-]\.$$/ || a ~ /[a-z0-9]-+$$/ || b ~ /^[.-]*[a-z0-9]/) continue; if (word && a !~ /(\/\/|@)$$/ && b !~ /^:[0-9]/) continue; bad = 1 } } END { if (bad) print (h == "" ? "(REGISTRY is empty)" : h) }') || { \
  echo "REFUSING: could not search the image config of "$(call sq,$(1))" for the private registry's host; nothing is promoted"; exit 1; }; \
[ -z "$$pl_ho" ] || { \
  echo "REFUSING: the image config of "$(call sq,$(1))" names the private registry's host $$pl_ho (in a label, an environment variable, an ONBUILD line, or the history of a build argument or a RUN line), and the public copy would publish it: nothing is promoted. Take it out of the Dockerfile or BUILD_ARGS, then publish a new tag (a release: bump VERSION; an artifact: commit)"; exit 1; }
endef

# The image block above makes the public copy and must read the config before it does. One that does not
# is older than this block: each target that pushes or pins refuses as make reads this line, and
# `release` and `release-public`, by whatever goal they are reached, in their preflight.
override define gh_release_image_block
$(if $(value public_pin_scan),$(if $(findstring public_config_clean,$(value public_pin_scan)),,$(error REFUSING: the image block in this makefile copies a release to the public registry without reading what that would publish: it is older than the gh-release block below it. Re-emit it: luxarch --emit image-block)))
endef
$(if $(filter release publish-sha release-public publish-mirror publish-artifact dev-deploy dev-pin gh-release,$(MAKECMDGOALS)),$(gh_release_image_block))

# The public copy is a carbon copy (`--prefer-index=false`): buildx otherwise wraps a single image
# in a new index, another digest than the one prod pins. Arguments as promote_create's.
override define promote_copy
docker buildx imagetools create --prefer-index=false $(foreach t,$(2),-t $(call sq,$(t))) $(call sq,$(1))@sha256:$$$(or $(3),h)
endef

override img_public_latest = $(if $(1),$(PUBLIC_REGISTRY)/$(call img_name,$(1)):latest,$(PUBLIC_LATEST_IMAGE))

override define public_match
[ -z "$$$(or $(if $(1),pv_$(1)),pv)" ] || { pd=$$(docker buildx imagetools inspect $(call sq,$(call img_public,$(1))) --format '{{.Manifest.Digest.Encoded}}') || pd=; \
case "$$pd" in ''|*[!0-9a-f]*) echo "REFUSING: could not read the digest of "$(call sq,$(call img_public,$(1)))"; nothing is promoted"; exit 1 ;; esac; \
[ "$$pd" = "$$$(or $(if $(1),h_$(1)),h)" ] || { \
  echo "REFUSING: "$(call sq,$(call img_public,$(1)))" is PUBLISHED at another digest (sha256:$$pd) than the released "$(call sq,$(call img_version,$(1)))" (sha256:$$$(or $(if $(1),h_$(1)),h)): there is no copy to resume, and it is immutable. Bump VERSION."; exit 1; }; }
endef

override define public_copy
$(if $(IB_PUBLIC_RESUME),if [ -n "$$$(or $(if $(1),pv_$(1)),pv)" ]; then $(if $(filter 1,$(strip $(PUBLIC_LATEST))),$(call promote_copy,$(call img_release,$(1)),$(call img_public_latest,$(1)),$(if $(1),h_$(1))),echo $(call sq,$(call img_public,$(1)))" already holds the released digest: nothing to copy"); else $(call promote_copy,$(call img_release,$(1)),$(call img_public,$(1)) $(if $(filter 1,$(strip $(PUBLIC_LATEST))),$(call img_public_latest,$(1))),$(if $(1),h_$(1))); fi,$(call promote_copy,$(call img_release,$(1)),$(call img_public,$(1)) $(if $(filter 1,$(strip $(PUBLIC_LATEST))),$(call img_public_latest,$(1))),$(if $(1),h_$(1))))
endef

override public_said = $(call img_version,$(1)) as $(call img_public,$(1))

gh-release: ## Publish the GitHub Release for v$(VERSION) from its release notes (idempotent; `release` runs it, or `release-public` with PUBLIC_REGISTRY set)
	@$(ib_run_snap)$(if $(and $(value sq),$(value sqw),$(value img_dockerfile)),,$(error REFUSING: the image block (v18) builds with the build core's quoting and image helpers (sq, sqw, img_*), which this makefile does not define. Paste `luxarch --emit build-core` directly above the image block))$(if $(and $(value gh_release_publish),$(value public_clean)),,$(error REFUSING: the image block (v38) publishes its public copy and its GitHub Release with the gh-release block (v4: gh_release_publish and public_clean), which this makefile does not define. Paste `luxarch --emit gh-release` directly below the image block))set -e; set -f; $(if $(filter-out default,$(origin MAKE_COMMAND)),echo "REFUSING: MAKE_COMMAND is set from outside the makefile"; exit 1; )$(if $(strip $(MAKEFILES)),echo "REFUSING: MAKEFILES is set so make read makefiles before this one that nobody committed or named: unset it"; exit 1; )$(if $(filter-out file,$(origin MAKEFILE_LIST)),echo "REFUSING: MAKEFILE_LIST is set from outside the makefile"; exit 1; )$(if $(filter-out default undefined,$(origin MAKECMDGOALS)),echo "REFUSING: MAKECMDGOALS is set from outside the makefile"; exit 1; )$(if $(filter command% environment%,$(origin SHELL) $(origin .SHELLFLAGS)),echo "REFUSING: SHELL or .SHELLFLAGS comes from the command line or the environment: the recipe would run in another shell"; exit 1; )$(if $(findstring x,$(filter-out --%,$(filter -%,$(.SHELLFLAGS)))),echo "REFUSING: .SHELLFLAGS traces the recipe (-x) and would print every value spliced into it"; exit 1; )\
	[ -z "$${BASH_ENV:-}$${ENV:-}" ] || { echo "REFUSING: BASH_ENV or ENV is set: a shell startup file ran before this recipe"; exit 1; }; case $$- in *x*) echo "REFUSING: the recipe shell traces its commands (-x) and would print every value spliced into it"; exit 1 ;; esac; \
	ib_dm=; for m in GNUmakefile makefile Makefile; do if [ -f "$$m" ]; then ib_dm=$$m; break; fi; done; \
	[ -n "$$ib_dm" ] && git ls-files --error-unmatch -- "$$ib_dm" >/dev/null 2>&1 || { \
	  echo "REFUSING: this directory's default makefile ($${ib_dm:-none}) is not tracked by git: what make reads first must be committed"; exit 1; }; \
	ib_ml='$(subst ','\'',$(MAKEFILE_LIST))'; set -- $$ib_ml; \
	[ "$$(cd "$$(dirname -- "$$1")" && pwd -P)/$$(basename -- "$$1")" = "$$(pwd -P)/$$ib_dm" ] || { \
	  echo "REFUSING: make read $$1 first and not this directory's default makefile ($$ib_dm): run make without -f"; exit 1; }; \
	ib_db=$$(env -i PATH="$$PATH" HOME="$$HOME" '$(subst ','\'',$(MAKE_COMMAND))' -pq -f "$$ib_dm" $(foreach g,$(MAKECMDGOALS),'$(subst ','\'',$(g))') 2>&1) || true; \
	printf '%s\n' "$$ib_db" | grep -q '^# Variables' && ! printf '%s\n' "$$ib_db" | grep -Eq '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' || { \
	  echo "REFUSING: the image block could not re-read this makefile in a clean environment (env -i, no command-line variables) with these goals. make said: $$(printf '%s\n' "$$ib_db" | grep -E '^([^ #][^:]*:[0-9]+|make[^:]*): [*][*][*] ' | head -n 3 | tr '\n' ' ')"; exit 1; }; \
	ib_cml=$$(printf '%s\n' "$$ib_db" | sed -n 's/^MAKEFILE_LIST :*= *//p' | head -n 1); \
	for ib_x in $$ib_ml; do case " $$ib_cml " in *" $$ib_x "*) ;; *) \
	  echo "REFUSING: make read $$ib_x and a clean evaluation of $$ib_dm does not (a second -f): run make with the default makefile only"; exit 1 ;; esac; done; \
	ib_rl=$$(printf '%s\n' "$$ib_db" | awk -v t='$(subst ','\'',$@)' 'in_t && /^#  recipe to execute \(from / { s = $$0; sub(/^#  recipe to execute \(from \047/, "", s); f = s; sub(/\047, line [0-9]+\):$$/, "", f); l = s; sub(/^.*\047, line /, "", l); sub(/\):$$/, "", l); print f "|" l; exit } /^[^#\t ][^:]*:/ { in_t = (substr($$0, 1, length(t) + 1) == t ":") }'); \
	ib_bf=$${ib_rl%|*}; ib_rn=$${ib_rl##*|}; \
	[ -n "$$ib_rl" ] && [ -f "$$ib_bf" ] || { echo "REFUSING: make's database does not say where the recipe of "'$(subst ','\'',$@)'" is, so nothing proves it is the image block's"; exit 1; }; \
	set -- $$(awk '/^# luxarch:image-block asset v[0-9]/ { m = NR; nm++ } /^# luxarch:image-block end/ { e = NR; ne++ } /^# luxarch:build-core asset v[0-9]/ { cm = NR; ncm++ } /^# luxarch:build-core end/ { ce = NR; nce++ } /^# luxarch:gh-release asset v[0-9]/ { gm = NR; ngm++ } /^# luxarch:gh-release end/ { ge = NR; nge++ } END { if (nm != 1 || ne != 1) { m = 0; e = 0 } if (ncm != 1 || nce != 1) { cm = 0; ce = 0 } if (ngm != 1 || nge != 1) { gm = 0; ge = 0 } print m + 0 " " e + 0 " " cm + 0 " " ce + 0 " " gm + 0 " " ge + 0 }' "$$ib_bf"); ib_m=$${1:-0}; ib_e=$${2:-0}; ib_cm=$${3:-0}; ib_ce=$${4:-0}; ib_gm=$${5:-0}; ib_ge=$${6:-0}; \
	ib_lo=$$ib_m; ib_hi=$$ib_e; [ '$(subst ','\'',$@)' != gh-release ] || { ib_lo=$$ib_gm; ib_hi=$$ib_ge; }; [ "$$ib_m" -gt 0 ] && [ "$$ib_e" -gt "$$ib_m" ] && [ "$$ib_rn" -gt "$$ib_lo" ] && [ "$$ib_rn" -lt "$$ib_hi" ] || { \
	  echo "REFUSING: the recipe of "'$(subst ','\'',$@)'" make runs is $$ib_bf:$$ib_rn, which is not inside the block that ships it (gh-release: the gh-release block; every other target: the image block): a redefinition of the target replaced it"; exit 1; }; \
	[ "$$ib_cm" -gt 0 ] && [ "$$ib_ce" -gt "$$ib_cm" ] && [ "$$ib_ce" -lt "$$ib_m" ] || { \
	  echo "REFUSING: $$ib_bf has no build core directly above the image block (exactly one core marker and one core end marker in the file, both before the block's): the block's quoting and image names are the core's, and its guard checks them there. Paste luxarch --emit build-core above the block"; exit 1; }; \
	[ "$$ib_gm" -gt "$$ib_e" ] && [ "$$ib_ge" -gt "$$ib_gm" ] || { \
	  echo "REFUSING: $$ib_bf has no gh-release block below the image block (exactly one gh-release marker and one gh-release end marker in the file, both after the block's end): the release publishes its GitHub Release with it, and the guard checks its lines as the block's. Paste luxarch --emit gh-release below the block"; exit 1; }; \
	ib_nm=$$(awk -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" '(NR >= m && NR <= e || NR >= cm && NR <= ce || NR >= gm && NR <= ge) && /^override / { s = $$0; sub(/^override +(define +)?/, "", s); sub(/[ \t:=+!?].*/, "", s); printf " %s", s } END { print " " }' "$$ib_bf"); \
	ib_bad=$$(printf '%s\n' "$$ib_db" | awk -v F="$$ib_bf" -v m="$$ib_m" -v e="$$ib_e" -v cm="$$ib_cm" -v ce="$$ib_ce" -v gm="$$ib_gm" -v ge="$$ib_ge" -v names="$$ib_nm" -v tg='$(subst ','\'',release publish-sha release-public publish-mirror dev-deploy dev-pin gh-release $@ $(MAKECMDGOALS))' 'function bad(n, w, f, l) { if (index(names, " " n " ") && (w != "" || f != F || (l + 0 < m || l + 0 > e) && (l + 0 < cm || l + 0 > ce) && (l + 0 < gm || l + 0 > ge))) printf "%s%s at %s:%s; ", n, (w != "" ? " (" w "-specific)" : ""), f, l; else if (w != "" && index(" REGISTRY RELEASE_REGISTRY PUBLIC_REGISTRY PRIVATE_REGISTRY LUXAUDIT_IMAGE LUXAUDIT IMAGE_NAME PLATFORMS ", " " n " ") && reaches(sc)) printf "%s (%s-specific, %s) at %s:%s; ", n, w, sc, f, l } function reaches(p,   i, k, T, a, b) { k = split(tg, T, " "); i = index(p, "%"); for (a = 1; a <= k; a++) { if (i == 0 && T[a] == p) return 1; if (i > 0 && index(T[a], substr(p, 1, i - 1)) == 1 && length(T[a]) >= length(p) - 1 && substr(T[a], length(T[a]) - (length(p) - i) + 1) == substr(p, i + 1)) return 1 } return 0 } /^# Pattern-specific Variable Values/ { pat = 1 } /^# (Directories|Implicit Rules|Files)/ { pat = 0 } pat && /^[^#].* :$$/ { ph = $$0; sub(/ :$$/, "", ph) } /^# (makefile|\047override\047 directive|environment|environment under -e|command line|default|automatic)( \(from \047.*\047, line [0-9]+\))?$$/ { o = 1; f = ""; l = 0; if (match($$0, /\(from \047.*\047, line [0-9]+\)$$/)) { s = substr($$0, RSTART + 7, RLENGTH - 8); f = s; sub(/\047, line [0-9]+$$/, "", f); l = s; sub(/^.*\047, line /, "", l) } next } o && pat && /^# [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { sc = ph; bad($$2, "pattern", f, l); o = 0; next } o && /^[^#\t ][^:]*: [A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { x = $$0; sc = x; sub(/:.*/, "", sc); sub(/^[^:]*: /, "", x); split(x, X, " "); bad(X[1], "target", f, l); o = 0; next } o && /^define [A-Za-z_]/ { bad($$2, "", f, l); o = 0; next } o && /^[A-Za-z_.][A-Za-z0-9_.]* (::?:?=|=|\+=|\?=|!=)/ { bad($$1, "", f, l); o = 0; next } { o = 0 }'); \
	[ -z "$$ib_bad" ] || { echo "REFUSING: make's own database (a clean evaluation with these goals) defines what the image block defines from outside the block: $${ib_bad%; }. The block's names are set inside it only."; exit 1; }; \
	$(gh_release_preflight); \
	$(if $(strip $(PUBLIC_REGISTRY)),$(call image_block_each,gh_release_public_check,;); )$(gh_release_publish)$(ib_unchanged)
# luxarch:gh-release end - DO NOT edit this marker line: the image block's runtime guard reads its range.

# Smoke settings: this collector serves no HTTP, so the deployed stack is probed through its
# container (it must run this commit and reach healthy by its own HEALTHCHECK) and its two real
# entry points are imported in the production image. SMOKE_URL stays empty on purpose.
SMOKE_CONTAINERS := kasa-collector
SMOKE_ENTRY_MODULES := app.main app.health.check

# luxarch:smoke asset v21 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit smoke`.
# ── Smoke: probe the DEPLOYED stack from outside, after every dev deploy ──────────────────────────
# Emitted by `luxarch --emit smoke`; paste below the image block. `make test` runs the app in-process
# against its test stack, so it cannot see the proxy, the server, the production image or an entry
# point other than the app's: a rate limiter that takes the host down, a proxy serving an unstyled UI, a
# standalone script that crashes on a circular import in the production image, a Host-header defence no
# test exercises. Each probe below is aimed at one of them. `make dev-deploy` runs it
# (`repo.stack_smoke_wired`); a FAIL fails the deploy, and a probe that cannot run says NOT RUN and
# why, never a silent pass.
#
# Settings are `?=` defaults: override them above this block, committed (SMOKE_URL is the dev name).

# Setting: the dev stack's dev name, its first label only (e.g. dev-app), for a repo that must not
# commit the dev host's domain (a public repo whose dev names are on an internal domain the org
# denylist refuses). SMOKE_URL is then https://<SMOKE_DEV_NAME>.<DEV_DOMAIN>, and DEV_DOMAIN comes
# from each coding machine's environment (or its gitignored Makefile.local), as `DEV_HOST := devhost`
# comes from its ssh config; `make smoke` refuses while it is empty -----------------------
SMOKE_DEV_NAME ?=
DEV_DOMAIN ?=
# Setting: where the dev stack is reachable from the build host (e.g. https://dev.example.com) ---
SMOKE_URL ?= $(if $(strip $(SMOKE_DEV_NAME)),https://$(strip $(SMOKE_DEV_NAME)).$(strip $(DEV_DOMAIN)))
# Setting: the deployed containers to probe on the docker host the deploy restarted. Each must run
# THIS build (its image's org.opencontainers.image.revision label names the commit) and reach
# `healthy` by its own HEALTHCHECK. For a stack that serves no HTTP (a collector, a poller) this is
# the probe, and SMOKE_URL stays empty; an HTTP stack may list its containers too ----------
SMOKE_CONTAINERS ?=
# Setting: how many seconds a container may stay `starting` before its health probe FAILs --
SMOKE_HEALTH_WAIT ?= 180
# Setting: how many seconds every container must STAY healthy, with no restart, after its first
# healthy sample; a HEALTHCHECK with a longer interval stretches it to one interval, so that check
# has run again ------------------------------------------------------------------------------
SMOKE_HEALTH_SETTLE ?= 30
# Setting: the health path; its response must name the build's commit (any field name). A static-web
# site answers it too (FLEET-BUILD-DEPLOY-STANDARD, "A static-web site: nginx is the app") --------
SMOKE_HEALTH_PATH ?= /health
# Setting: a static asset the image serves (empty only if the app serves no static files) -----
SMOKE_STATIC_PATH ?= /static/css/app.css
# Setting: a path that needs authentication; the token comes from the SMOKE_AUTH_TOKEN env var -
SMOKE_AUTH_PATH ?=
# Setting: the content type the signed-in answer carries (e.g. application/json, or
# text/event-stream for a stream). Required with SMOKE_AUTH_PATH, so a proxy's or an error page's
# 200 cannot pass for a signed-in answer -------------------------------------------------
SMOKE_AUTH_TYPE ?=
# Setting: the package directory of standalone entry points, and the image's import root -------
SMOKE_SCRIPTS_DIR ?= app/scripts
SMOKE_IMPORT_ROOT ?= .
# Setting: entry-point MODULES outside that directory. The default is every `*_main` module at the
# app package's root, where the layout standard (fw.module_homes) puts a service's entry points
# (`app.portal_main`); list them yourself for any other place ---------------------------
SMOKE_ENTRY_MODULES ?= $(basename $(subst /,.,$(patsubst $(SMOKE_IMPORT_ROOT)/%,%,$(wildcard $(SMOKE_IMPORT_ROOT)/app/*_main.py))))
# Setting: the env file the dev stack runs with; each entry point is imported with it, because a
# module that builds the app's settings needs the config the deployed container has. By
# default the image block's DEV_ENV_FILE. Set it to the app's own settings file where the
# compose env file holds only interpolation values (`SMOKE_ENV_FILE := apps/backend/.env`).
# The build every probe expects is the one the deploy pinned, read from the `TAG=` line of the
# file `dev-pin` writes it to, the image block's DEV_ENV_FILE (`.env.dev` without the block), never from
# SMOKE_ENV_FILE, which holds the app's settings and may be another file.
# A second dev stack deployed with `DEV_ENV_FILE=…` is probed against its own pin -------------------
SMOKE_ENV_FILE ?= $(or $(DEV_ENV_FILE),.env.dev)
# No pin file where the image block deploys no compose stack (DEV_DEPLOY kustomize: dev-pin writes the
# overlay, never an env file; none: nothing is deployed), so a leftover `.env.dev` is never the pin.
override SMOKE_PIN_FILE = $(if $(filter kustomize none,$(DEV_DEPLOY)),,$(or $(DEV_ENV_FILE),.env.dev))
# Setting: extra `docker run` options for the entry-point imports (e.g. -e NAME=value) ----------
SMOKE_RUN_OPTS ?=
# Setting: extra curl options (e.g. --cacert <file> for a private CA) -------------------------
SMOKE_CURL_OPTS ?=
# Setting: the command prefix that runs a program inside the app's workload, for a stack whose
# containers are not on the docker host smoke reaches: a Kubernetes dev stack (`kubectl -n <ns> exec
# -i deploy/<app> --`, or `ssh <node> kubectl -n <ns> exec -i deploy/<app> --`). It must pass its
# standard input through (`exec -i`): the probe program arrives there, never on a command line that
# an ssh hop would re-parse. The forged-Host probe asks from inside through it, as it does through each
# SMOKE_CONTAINERS container, when a proxy in front of the stack answered SMOKE_URL first -------
SMOKE_EXEC ?=
# Setting: the port the app listens on inside that workload (required with SMOKE_EXEC) ------
SMOKE_EXEC_PORT ?=
# Setting: the repo's own checks of what the deployed stack depends on outside its containers
# (a bucket's CORS rule, a DNS name, a webhook registration): make targets, run in order once every
# probe above has passed; each that fails is a smoke FAIL, named, so the deploy fails ----------
SMOKE_CHECKS ?=

# A stack whose containers smoke cannot `docker exec` into (a Kubernetes dev stack behind a shared
# edge that picks its server by Host, whose 404 is the edge's) is asked from inside through SMOKE_EXEC,
# with its python3, else its node, reading the probe program on standard input: SMOKE_CONTAINERS is read
# with this machine's docker, which does not hold such a stack. Its loopback
# Hosts are asked the same way.
# SMOKE_CHECKS runs the repo's own checks of what the stack needs outside its containers (a media
# bucket's CORS rule, say).
# A container's health is judged by a health check that STARTED after the smoke began. A container
# keeps `.State.Health.Status` from before the deploy: a proxy whose probe the deploy broke reads
# `healthy` for up to its retries' worth of failing probes, and one left unhealthy by an outage reads
# `unhealthy` while its probe already passes. After the settle, the newest health check
# must again have started inside it and passed.
# The forged-Host probe credits only the stack's own refusal. In front of most dev stacks is an
# edge that picks its server by Host: a Host it does not serve gets the edge's own default-server 400 or
# 404, whatever the app's trusted-host check does. Through SMOKE_URL a refusal counts only when it is
# the app's (400, `Invalid host header`:
# Starlette's TrustedHostMiddleware and the trusted-host asset). Any other refusal, or a closed
# connection, came from a proxy that may stand in front of the stack, so the probe asks again from
# inside each SMOKE_CONTAINERS container whose HEALTHCHECK requests http://localhost:<port>, or runs
# the emitted probe (`healthcheck.py http <route> [port]`, `healthcheck.mjs <route> [port]`: its port
# argument, else the container's PORT, else 8000) (with
# its python3, else its curl), where nothing stands in front: there a 4xx, or a connection that
# opened and that the app then closed, is the stack's. A connection that never opened (refused, no
# route), a timeout or any other error asked nothing, and neither does a HEALTHCHECK whose port is
# not a number: a variable (`${WEB_PORT:-8080}`) is read from the container's environment as its
# shell reads it, and one the environment does not settle leaves the container not asked. With no
# container asked, it FAILs. Where the app's refusal was seen, the same
# place is sent `Host: localhost` and `Host: 127.0.0.1` (inside a container, on a path that is not
# its health path, which the trusted-host asset exempts for a loopback caller), and the app must
# refuse both: a loopback name left in a deployed ALLOWED_HOSTS lets any client send it.
# The `TAG=` pin is read as the image block's pin_env_tag reads it (`export TAG=`, `TAG = …`, an
# unquoted value's ` # comment`, quotes). The entry-point imports get SMOKE_ENV_FILE as docker reads an
# env file, one `KEY=value`
# per line, converted from compose's syntax (`export`, spaces around `=`, quotes, comments,
# `${VAR}`): docker refuses compose's lines (exit 125). Each
# value is the one `docker compose config` resolves: a double-quoted value's escapes (`\"`, `\n`,
# `\t`, `\\`, `\$`), single-quoted and unquoted values literal, `${X-d}` / `${X:-d}` / `${X+a}` /
# `${X:+a}` with defaults nested, the caller's environment first, then the file's earlier lines. A
# value holding a line break cannot be a line of docker's env file: it is left out, by name. A
# UTF-8 BOM before the first line, a `KEY: value` line and a bare `KEY` (the caller's value, as
# compose and docker both read it) are read as compose reads them, and a line compose would refuse
# (a space or a `$` in its key, a quote never closed) is named on stderr, never dropped unsaid.
# SMOKE_DEV_NAME and DEV_DOMAIN (above) declare the dev name without committing its domain.
# `smoke-browser` runs on THIS machine's docker, the one the shell that ran make names (the image
# block's IB_AMBIENT_DOCKER_HOST, or none), never the dev host this target's probes reach: its runner
# mounts this machine's directories (the pages, the suite, the traces), which the dev host does not
# hold, and it reaches SMOKE_URL over the network like any browser. The probes end with no `exit` when
# they pass, so under `.ONESHELL` (one shell for the whole recipe) the hand-off still runs: an `exit`
# there would end that one shell with 0 before `smoke-browser`.
# With the browser-smoke block pasted below this one (luxarch --emit browser-smoke), `make smoke`
# runs `smoke-browser` last, once every probe above has passed, so a page that breaks in a browser
# fails the deploy. Without that block (opt-in) the line does nothing.
# The key reaches curl on its standard input, never its command line, where any user on the
# host could read it for as long as curl runs (a stream holds it open). The signed-in probe wants
# SMOKE_AUTH_TYPE as its media type (any case) and a whole body, or be an event stream still open
# when the probe stops reading, and a wrong key must be refused: the real key with its second-to-last
# character before any `=` padding changed (in any case), so a check of the key's shape alone, or of
# its decoded bytes, does not pass. A forged Host passes only on
# a 4xx other than a timeout (408) or a rate limit (429): a 5xx is the app failing, not refusing.
# An empty SMOKE_CONTAINERS prints NOT RUN.
# A forged-Host 502 also names the SNI cause: a front proxy that sends the client's Host as its
# upstream TLS SNI meets the catch-all's ssl_reject_handshake, so even `return 400` never answers.
# The static-asset probe keeps its expected content type in its own variable: `want` is the build
# the stack should run, which every SMOKE_CONTAINERS probe after it compares.
# git's own error is shown when the commit cannot be read (a checkout owned by another user is git's
# "dubious ownership" refusal). Trusting the
# checkout is the operator's call, made once with git's own remedy, never bypassed here: the image
# block's dirty-tree check refuses the same checkout for the same reason.
# A forged Host that is answered names the defence to install (FLEET-BUILD-DEPLOY-STANDARD "Trusted
# hosts"). One healthy sample is not enough, because a container can crash and restart right after it: a
# container passes only when it is still healthy SMOKE_HEALTH_SETTLE seconds later (at least
# one interval of its HEALTHCHECK) with the same start time and restart count. The build expected is the
# one DEV_ENV_FILE's `TAG=` pins, not HEAD, so a `make dev-pin TAG=<release>` rollback is verified too.
# A forged-Host 502 behind a front proxy names its likely cause; a refusal is only credited when the
# same URL answers the real Host (a stack that answers nothing does not refuse anything).
# A stack with no HTTP surface has nothing for the HTTP probes to ask, and needs no SMOKE_URL. It is
# probed through its containers instead (SMOKE_CONTAINERS): the build each
# runs and the verdict of its own HEALTHCHECK, beside the entry-point imports.
# A 502/503/504 on the forged-Host probe is the PROXY answering for an app that did not, not a
# refusal: the probe can only pass on an answer from the app itself.
# Each SMOKE_CHECKS entry must be a .PHONY target with a recipe of its own, read from make's
# database: a target named like a file or directory (dns/) reads as up to date and never runs, and a
# path with no rule exits 0. A .PHONY target runs every time; nothing else is forced (-B would
# remake its prerequisites and every makefile make read, Makefile.local too). The checks are run by
# the make program by name, `$(MAKE_COMMAND)` (passed in as $(1)), never `$(MAKE)`.
# A dry run runs no check. GNU make EXECUTES a recipe line naming `$(MAKE)` even under `make -n`,
# so the SMOKE_CHECKS line names the program instead: `make -n smoke` prints the line, naming each
# check, and runs none.
# No check runs under `make -i` (MAKEFLAGS=i, or a bare `.IGNORE:`), nor one `.IGNORE:` names: -i
# ignores a failed recipe line and exits 0, so a check that failed would read as passed. The checks
# FAIL, unrun, and name the flag.
define smoke_checks
ck=0; db=$$($(1) --no-print-directory -pq .luxarch-smoke-checks-db 2>/dev/null); \
case "$(firstword -$(MAKEFLAGS))" in *i*) echo "FAIL  SMOKE_CHECKS not run: make runs with -i, which reads a failed check as passed"; exit 1;; esac; for t in $(SMOKE_CHECKS); do \
  ! printf '%s\n' "$$db" | awk -v t="$$t" '$$1 == ".IGNORE:" { for (i = 2; i <= NF; i++) if ($$i == t) f = 1 } END { exit !f }' || { \
    echo "FAIL  $$t (SMOKE_CHECKS) not run: the makefile lists it under .IGNORE, which reads a failed check as passed"; ck=1; continue; }; \
  printf '%s\n' "$$db" | awk -v t="$$t" 'substr($$0, 1, length(t) + 1) == t ":" && substr($$0, length(t) + 2, 1) != "=" { b = 1; next } b && /^$$/ { b = 0 } b && /^#  *Phony target/ { p = 1 } b && /^#  *recipe to execute/ { r = 1 } END { exit !(p && r) }' || { \
    echo "REFUSING: SMOKE_CHECKS names $$t, which is not a .PHONY target with a recipe of its own: declare it .PHONY (a file or directory named $$t reads as up to date, and the check never runs)"; exit 2; }; \
  if $(1) --no-print-directory "$$t"; then echo "PASS  $$t (SMOKE_CHECKS)"; else echo "FAIL  $$t (SMOKE_CHECKS): the repo's own check of what the deployed stack depends on outside its containers failed"; ck=1; fi; done; \
[ "$$ck" = 0 ] || exit 1
endef
smoke: ## Probe the deployed dev stack: build commit, static asset, forged Host refused, auth, containers healthy, standalone entry points
	@set -u; fail=0; \
	[ -n "$(strip $(SMOKE_URL)$(SMOKE_CONTAINERS))" ] || { echo "REFUSING: commit SMOKE_URL := https://<the dev stack's dev name> in the Makefile (or SMOKE_DEV_NAME := <its first label>, with DEV_DOMAIN from this machine), or SMOKE_CONTAINERS := <its containers> when it serves no HTTP"; exit 2; }; \
	[ -z "$(strip $(SMOKE_DEV_NAME))" ] || [ -n "$(strip $(DEV_DOMAIN))" ] || { echo "REFUSING: SMOKE_DEV_NAME is $(strip $(SMOKE_DEV_NAME)), and DEV_DOMAIN is empty, so the dev name has no domain: set DEV_DOMAIN (the dev host's domain) in this machine's environment or its gitignored Makefile.local"; exit 2; }; \
	[ -z "$(strip $(SMOKE_EXEC))" ] || case "$(strip $(SMOKE_EXEC_PORT))" in ''|*[!0-9]*) echo "REFUSING: SMOKE_EXEC is set, and SMOKE_EXEC_PORT ($(strip $(SMOKE_EXEC_PORT))) is not the port number the app listens on inside that workload"; exit 2;; esac; \
	probe() { curl -sS --max-time 15 $(SMOKE_CURL_OPTS) -o "$$B" -w '%{http_code} %{content_type}' "$$@" 2>/dev/null || echo "000 -"; }; \
	B=$$(mktemp); E=; trap 'trap "" HUP INT TERM; rm -f "$$B" $${E:+"$$E"}' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	sha=$$(git rev-parse --short=7 HEAD) || sha=; \
	pin=; if [ -n "$(SMOKE_PIN_FILE)" ] && [ -f "$(SMOKE_PIN_FILE)" ]; then pin=$$(awk 'NR == 1 && index($$0, "\357\273\277") == 1 { $$0 = substr($$0, length("\357\273\277") + 1) } /^[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*[=:]/ { v = $$0; sub(/^[[:space:]]*(export[[:space:]]+)?TAG[[:space:]]*[=:][[:space:]]*/, "", v); sub(/\r$$/, "", v); q = substr(v, 1, 1); if (q == "\"" || q == "\047") { v = substr(v, 2); i = index(v, q); if (i) v = substr(v, 1, i - 1) } else { sub(/[[:space:]]+#.*$$/, "", v); sub(/[[:space:]]+$$/, "", v) } p = v } END { print p }' "$(SMOKE_PIN_FILE)"); fi; \
	want=$$sha; what="this commit"; img="$(SHA_IMAGE)"; \
	if [ -n "$$pin" ] && { [ -z "$$sha" ] || case "$$pin" in sha-"$$sha"*) false;; *) true;; esac; }; then \
	  img="$(IMAGE):$$pin"; what="the pinned TAG=$$pin"; want=; \
	  if ! docker image inspect "$$img" >/dev/null 2>&1 && ! docker pull -q "$$img" >/dev/null 2>&1; then echo "FAIL  $(SMOKE_PIN_FILE) pins TAG=$$pin, and $$img is neither here nor pullable, so the build the stack should run cannot be named"; fail=1; \
	  else want=$$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$$img" 2>/dev/null | cut -c1-7); \
	    if [ -z "$$want" ]; then echo "FAIL  $$img carries no org.opencontainers.image.revision label, so the build the stack should run cannot be named"; fail=1; \
	    else echo "NOTE  $(SMOKE_PIN_FILE) pins TAG=$$pin (revision $$want), not this checkout ($${sha:-unknown}): probing the pinned build"; fi; fi; \
	elif [ -z "$$sha" ]; then echo "FAIL  cannot read this checkout's commit (git's error is above; a checkout owned by another user needs git config --global --add safe.directory $(CURDIR)), so the deployed build cannot be checked"; fail=1; fi; \
	if [ -z "$(SMOKE_URL)" ]; then echo "NOT RUN  HTTP probes (health, static asset, forged Host, auth): SMOKE_URL is empty, so the stack is probed only through SMOKE_CONTAINERS (right only for a stack that serves no HTTP)"; \
	else \
	r=$$(probe "$(SMOKE_URL)$(SMOKE_HEALTH_PATH)"); hcode=$${r%% *}; \
	if [ -z "$$want" ]; then :; \
	elif [ "$$hcode" = 200 ] && grep -q "$$want" "$$B"; then echo "PASS  health names $$what ($$want)"; \
	else echo "FAIL  $(SMOKE_HEALTH_PATH): $$r, and the response does not name $$want: the stack is not running $$what"; fail=1; fi; \
	if [ -n "$(SMOKE_STATIC_PATH)" ]; then \
	  r=$$(probe "$(SMOKE_URL)$(SMOKE_STATIC_PATH)"); ctype=$${r#* }; \
	  case "$(SMOKE_STATIC_PATH)" in *.css) mime=text/css;; *.js|*.mjs) mime=javascript;; *) mime=;; esac; \
	  if [ "$${r%% *}" = 200 ] && [ -s "$$B" ] && ! grep -qi '<html' "$$B" && { [ -z "$$mime" ] || case "$$ctype" in *"$$mime"*) true;; *) false;; esac; }; then echo "PASS  static asset served ($(SMOKE_STATIC_PATH), $$ctype)"; \
	  else echo "FAIL  $(SMOKE_STATIC_PATH): $$r: the proxy or image does not serve the built asset as $${mime:-a file} (a browser refuses a stylesheet or script with the wrong type)"; fail=1; fi; \
	else echo "NOT RUN  static asset: SMOKE_STATIC_PATH is empty (only right for an app that serves no static files)"; fi; \
	app400() { [ "$$1" = 400 ] && grep -qi 'invalid host header' "$$B"; }; \
	r=$$(probe -H "Host: smoke-forged.invalid" "$(SMOKE_URL)$(SMOKE_HEALTH_PATH)"); front=; appseen=; \
	case "$${r%% *}" in 2??|3??) echo "FAIL  a forged Host header was answered ($$r): the trusted-host defence is not on in the real stack. The app must refuse it: luxarch --doc FLEET-BUILD-DEPLOY-STANDARD, \"Trusted hosts\" (a Python app: luxarch --emit trusted-host; a static-web site: the nginx form in \"Per-app nginx\")"; fail=1;; \
	  000) if [ "$$hcode" = 000 ]; then echo "FAIL  the forged-Host probe got no answer, and neither did $(SMOKE_HEALTH_PATH) with the real Host: nothing is answering at $(SMOKE_URL), so whether it refuses a forged Host is unknown"; fail=1; \
	    else front="a closed connection"; fi;; \
	  502|503|504) if [ "$$hcode" = 200 ]; then echo "FAIL  the forged-Host probe got $${r%% *} while $(SMOKE_HEALTH_PATH) answers 200 through the same URL: a proxy in front of the stack reported a refusal it could not pass on (a closed connection: nginx's 444) as $${r%% *}, or the stack failed this request. Either way no refusal was seen. Behind another proxy, refuse with an answer: the app's trusted-host check answers 400 through any proxy, so let the forged Host reach it, or have the catch-all server return 400, not 444. If it already returns 400, the front proxy likely sends the client's Host as its upstream TLS SNI and the catch-all's ssl_reject_handshake drops the handshake: pin the proxy's upstream SNI to the real name, or drop ssl_reject_handshake behind a front proxy. Keep SMOKE_URL on the public address: FLEET-BUILD-DEPLOY-STANDARD, \"Trusted hosts\""; \
	    else echo "FAIL  the forged-Host probe got $${r%% *} from the proxy: the app did not answer, so whether it refuses a forged Host is unknown"; fi; fail=1;; \
	  408|429) echo "FAIL  the forged-Host probe got $${r%% *} ($$r): a timeout or a rate limit answered, not a check of the Host, so whether it is refused is unknown"; fail=1;; \
	  4??) if app400 "$${r%% *}"; then echo "PASS  forged Host refused by the app (400 Invalid host header)"; appseen=url; else front="$${r%% *}"; fi;; \
	  *) echo "FAIL  the forged-Host probe got $${r%% *} ($$r): a refusal is a 4xx, and an app that fails on a forged Host does not refuse it. The app must refuse it: luxarch --doc FLEET-BUILD-DEPLOY-STANDARD, \"Trusted hosts\""; fail=1;; esac; \
	uh=$$(printf '%s\n' "$(SMOKE_URL)" | sed -e 's|^[A-Za-z][A-Za-z0-9+.-]*://||' -e 's|[/:?].*||'); \
	if [ -n "$$front" ]; then \
	  portof() { pf_e=$$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$$1" 2>/dev/null) || return 1; pf_x=$$2; \
	    case "$$pf_x" in '$${'*'}') pf_x=$${pf_x#??}; pf_x=$${pf_x%?}; pf_n=$${pf_x%%[:-]*};; '$$'*) pf_x=$${pf_x#?}; pf_n=$$pf_x;; *) return 1;; esac; \
	    case "$$pf_n" in ''|[0-9]*|*[!A-Za-z0-9_]*) return 1;; esac; \
	    case "$$pf_x" in "$$pf_n") pf_m=; pf_d=;; "$$pf_n:-"*) pf_m=colon; pf_d=$${pf_x#"$$pf_n:-"};; "$$pf_n-"*) pf_m=dash; pf_d=$${pf_x#"$$pf_n-"};; *) return 1;; esac; \
	    pf_s=; pf_v=; pf_l=$$(printf '%s\n' "$$pf_e" | grep -m 1 "^$$pf_n=") && { pf_s=1; pf_v=$${pf_l#*=}; }; \
	    case "$$pf_m" in colon) [ -n "$$pf_v" ] || pf_v=$$pf_d;; dash) [ -n "$$pf_s" ] || pf_v=$$pf_d;; esac; \
	    case "$$pf_v" in ''|*[!0-9]*) return 1;; esac; printf '%s\n' "$$pf_v"; }; \
	  ipy='import http.client as h,sys;P=[0];sys.excepthook=lambda t,e,b:sys.stdout.write(chr(10)+("000" if P[0] and issubclass(t,(h.RemoteDisconnected,ConnectionResetError,BrokenPipeError)) else "no answer, "+t.__name__)+chr(10));a=sys.argv;c=(h.HTTPSConnection(a[1],int(a[2]),timeout=10,context=__import__("ssl")._create_unverified_context()) if a[5]=="https" else h.HTTPConnection(a[1],int(a[2]),timeout=10));c.connect();P[0]=1;c.request("GET",a[3],headers={"Host":__import__("urllib.parse").parse.unquote(a[4])});r=c.getresponse();sys.stdout.write(r.read(300).decode("latin-1")+"\n"+str(r.status)+"\n")'; \
	  ijs='const a=process.argv.slice(-5);let o=0;const r=require(a[4]==="https"?"https":"http").request({host:a[0],port:+a[1],path:a[2],headers:{Host:decodeURIComponent(a[3])},timeout:10000,rejectUnauthorized:false},s=>{let b="";s.setEncoding("latin1");s.on("data",d=>{if(b.length<300)b+=d});s.on("end",()=>process.stdout.write(b.slice(0,300)+"\n"+s.statusCode+"\n"))});r.on("socket",k=>k.on("connect",()=>{o=1}));r.on("timeout",()=>r.destroy(new Error("timeout")));r.on("error",e=>process.stdout.write("\n"+(o&&(e.code==="ECONNRESET"||/hang up/.test(e.message))?"000":"no answer, "+(e.code||e.message))+"\n"));r.end()'; \
	  inprobe() { if [ "$$1" = @exec ]; then u=http://127.0.0.1:$(strip $(SMOKE_EXEC_PORT)); eh=$$(printf '%s' "$$3" | sed -e 's/\[/%5B/g' -e 's/]/%5D/g'); \
	    o=$$(printf '%s\n' "$$ipy" | $(SMOKE_EXEC) python3 - 127.0.0.1 $(strip $(SMOKE_EXEC_PORT)) "$$2" "$$eh" http 2>/dev/null); rc=$$?; \
	    if [ -z "$$o" ] && [ "$$rc" != 0 ]; then o=$$(printf '%s\n' "$$ijs" | $(SMOKE_EXEC) node - 127.0.0.1 $(strip $(SMOKE_EXEC_PORT)) "$$2" "$$eh" http 2>/dev/null); rc=$$?; [ -n "$$o" ] || [ "$$rc" = 0 ] || return 3; fi; \
	    [ -n "$$o" ] || return 6; \
	  else ht=$$(docker inspect -f '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Test}}{{end}}' "$$1" 2>/dev/null); u=$$(printf '%s\n' "$$ht" | grep -oE 'https?://(localhost|127\.0\.0\.1)(:[^/[:space:]\\"'"'"']*)?' | head -n 1); \
	    if [ -z "$$u" ]; then cw=$$(printf '%s\n' "$$ht" | sed 's/","/ /g' | grep -oE 'healthcheck\.(py http|mjs) /[^[:space:]"\\]*( [0-9]+)?' | head -n 1); [ -n "$$cw" ] || return 2; \
	      hp=$$(printf '%s\n' "$$cw" | awk '{ n = ($$1 ~ /py$$/) ? 4 : 3; if (NF >= n) print $$n }'); if [ -n "$$hp" ]; then u="http://127.0.0.1:$$hp"; else u='http://127.0.0.1:$${PORT:-8000}'; fi; fi; \
	    pv=$${u#*://}; case "$$pv" in *:*) pv=$${pv#*:};; *) pv=;; esac; \
	    case "$$pv" in '') case "$$u" in https*) port=443;; *) port=80;; esac;; *[!0-9]*) port=$$(portof "$$1" "$$pv") || return 5;; *) port=$$pv;; esac; \
	    o=$$(docker exec "$$1" python3 -c "$$ipy" 127.0.0.1 "$$port" "$$2" "$$3" "$${u%%:*}" 2>/dev/null); rc=$$?; \
	    case "$$rc" in 126|127) o=$$(docker exec "$$1" curl -sk --max-time 10 -o - -w '\n%{http_code}\n' -H "Host: $$3" "$${u%%:*}://127.0.0.1:$$port$$2" 2>/dev/null); rc=$$?; case "$$rc" in 126|127) return 3;; 0) ;; 52|56) o=$$(printf '\n000');; *) o=$$(printf '\nno answer, curl exit %s' "$$rc");; esac;; esac; fi; \
	    printf '%s\n' "$$o" | sed '$$d' > "$$B"; code=$$(printf '%s\n' "$$o" | tail -n 1); case "$$code" in [0-9][0-9][0-9]) ;; *) return 4;; esac; }; \
	  asked=0; for c in $(SMOKE_CONTAINERS) $(if $(strip $(SMOKE_EXEC)),@exec); do cn=$$c; [ "$$c" != @exec ] || cn="the SMOKE_EXEC workload"; \
	    irc=0; inprobe "$$c" "$(SMOKE_HEALTH_PATH)" smoke-forged.invalid || irc=$$?; [ "$$irc" = 0 ] || { case "$$irc" in 3) echo "NOTE  $$cn has neither python3 nor $$([ "$$c" = @exec ] && echo node || echo curl) (or SMOKE_EXEC could not run there), so the forged Host cannot be sent from inside it";; 6) echo "NOTE  SMOKE_EXEC ran the probe and it read no program: SMOKE_EXEC must pass its standard input through (kubectl exec -i)";; 4) echo "NOTE  inside $$cn the forged Host got no answer from the app ($${code:-nothing to read}: no connection, a timeout or an error), so the app was not asked there";; 5) echo "NOTE  $$c's HEALTHCHECK names its port as $$pv, which is not a number and not resolvable from the container's environment, so the forged Host was not sent from inside it";; esac; continue; }; asked=$$((asked + 1)); \
	    case "$$code" in 000|4??) if [ "$$code" = 408 ] || [ "$$code" = 429 ]; then echo "FAIL  inside $$cn the forged-Host probe got $$code: a timeout or a rate limit, not a check of the Host"; fail=1; \
	        elif app400 "$$code"; then echo "PASS  forged Host refused by the app inside $$cn (400 Invalid host header); through SMOKE_URL a proxy in front of the stack answered first ($$front)"; appseen="$$appseen $$c"; \
	          if [ "$$c" = @exec ] && [ -n "$$want" ]; then if inprobe @exec "$(SMOKE_HEALTH_PATH)" "$$uh" && [ "$$code" = 200 ] && grep -q "$$want" "$$B"; then echo "PASS  inside the SMOKE_EXEC workload, $(SMOKE_HEALTH_PATH) for Host: $$uh names $$what ($$want): it is the deployed stack"; \
	          else echo "FAIL  inside the SMOKE_EXEC workload, $(SMOKE_HEALTH_PATH) for Host: $$uh answered $${code:-nothing} and does not name $$want: SMOKE_EXEC reaches another workload (a namespace or pod of another build), so its refusal says nothing of the deployed stack"; fail=1; fi; fi; \
	        elif [ "$$c" = @exec ]; then echo "FAIL  inside the SMOKE_EXEC workload the forged-Host probe got $$code, which is not the app's refusal (400 Invalid host header): SMOKE_EXEC_PORT is a proxy or sidecar that picks its server by Host, or a TLS port, not the app"; fail=1; \
	        else echo "PASS  forged Host refused inside $$cn ($$code, the stack's own refusal: a 4xx, or 000 for a connection it opened and then closed); through SMOKE_URL a proxy in front of the stack answered first ($$front)"; fi;; \
	      *) echo "FAIL  inside $$cn a forged Host header was answered ($$code): the trusted-host defence is not on in the real stack; through SMOKE_URL only a proxy in front of it refused ($$front). The app must refuse it: luxarch --doc FLEET-BUILD-DEPLOY-STANDARD, \"Trusted hosts\" (a Python app: luxarch --emit trusted-host; a static-web site: the nginx form in \"Per-app nginx\")"; fail=1;; esac; \
	  done; \
	  [ "$$asked" -gt 0 ] || { echo "FAIL  the forged-Host probe got $$front through SMOKE_URL, which is not the app's refusal (400 Invalid host header): an edge or proxy in front of the stack that picks its server by Host answers a Host it does not serve itself, so the probe never reached the stack. Let it ask from inside: for a compose stack list its containers in SMOKE_CONTAINERS (each whose HEALTHCHECK requests http://localhost:<port> or runs the emitted probe, luxarch --emit healthcheck, with its python3 or curl); for a Kubernetes stack set SMOKE_EXEC := kubectl -n <namespace> exec -i deploy/<app> -- (or ssh <node> kubectl …) and SMOKE_EXEC_PORT := <the app's port>, run with its python3 or node"; fail=1; }; \
	fi; \
	for lh in localhost 127.0.0.1 '[::1]' 0.0.0.0 localhost.; do \
	  if [ "$$appseen" = url ]; then [ "$$lh" != "$$uh" ] || continue; r=$$(probe -H "Host: $$lh" "$(SMOKE_URL)$(SMOKE_HEALTH_PATH)"); \
	    if app400 "$${r%% *}"; then echo "PASS  Host: $$lh refused by the app"; else echo "FAIL  Host: $$lh was not refused by the app ($$r): a loopback name in the deployed ALLOWED_HOSTS lets any client send it (the container's own HEALTHCHECK needs none: luxarch --doc FLEET-BUILD-DEPLOY-STANDARD, \"Trusted hosts\")"; fail=1; fi; \
	  else for c in $$appseen; do cn=$$c; [ "$$c" != @exec ] || cn="the SMOKE_EXEC workload"; inprobe "$$c" /smoke-loopback-host "$$lh" || { echo "FAIL  inside $$cn, Host: $$lh could not be sent (no answer, or no client to send it), so whether a loopback name is refused is unknown"; fail=1; continue; }; \
	    if app400 "$$code"; then echo "PASS  Host: $$lh refused by the app inside $$cn"; else echo "FAIL  inside $$cn, Host: $$lh was not refused by the app ($$code): a loopback name in the deployed ALLOWED_HOSTS lets any client send it (the container's own HEALTHCHECK needs none: luxarch --doc FLEET-BUILD-DEPLOY-STANDARD, \"Trusted hosts\")"; fail=1; fi; done; fi; \
	done; \
	if [ -n "$(SMOKE_AUTH_PATH)" ]; then \
	  r=$$(probe "$(SMOKE_URL)$(SMOKE_AUTH_PATH)"); \
	  case "$${r%% *}" in 401|403) echo "PASS  $(SMOKE_AUTH_PATH) refuses a request with no credentials ($${r%% *})";; \
	    *) echo "FAIL  $(SMOKE_AUTH_PATH) answered a request with NO credentials ($$r): it is not protected"; fail=1;; esac; \
	  aprobe() { w=$$(curl -sS --max-time 15 $(SMOKE_CURL_OPTS) -o "$$B" -w '%{http_code} %{content_type}' -H @- "$(SMOKE_URL)$(SMOKE_AUTH_PATH)" 2>/dev/null); echo "$$? $${w:-000 -}"; }; \
	  k=$${SMOKE_AUTH_TOKEN:-smoke-wrong-key-$$$$}; pad=; while case "$$k" in *=) true;; *) false;; esac; do pad="$$pad="; k=$${k%=}; done; \
	  h=$${k%??}; t=$${k#"$$h"}; c=$${t%?}; case "$$c" in [Aa]) c=B;; *) c=A;; esac; \
	  if [ $${#k} -lt 2 ]; then k="$${k}x$$pad"; else k="$$h$$c$${t#?}$$pad"; fi; h=; t=; \
	  r=$$(printf 'Authorization: Bearer %s\n' "$$k" | aprobe); k=; r=$${r#* }; \
	  case "$${r%% *}" in 401|403) echo "PASS  $(SMOKE_AUTH_PATH) refuses a wrong key ($${r%% *})";; \
	    *) echo "FAIL  $(SMOKE_AUTH_PATH) answered a WRONG key ($$r): it does not check the key it is given"; fail=1;; esac; \
	  if [ -z "$${SMOKE_AUTH_TOKEN:-}" ]; then echo "FAIL  SMOKE_AUTH_PATH is set but SMOKE_AUTH_TOKEN is not in the environment"; fail=1; \
	  elif [ -z "$(strip $(SMOKE_AUTH_TYPE))" ]; then echo "FAIL  SMOKE_AUTH_PATH is set but SMOKE_AUTH_TYPE is empty: set it to the content type the signed-in answer carries (application/json, text/event-stream, text/html), so a proxy's or an error page's 200 cannot pass"; fail=1; \
	  else r=$$(printf 'Authorization: Bearer %s\n' "$$SMOKE_AUTH_TOKEN" | aprobe); arc=$${r%% *}; r=$${r#* }; code=$${r%% *}; ctype=$$(printf '%s' "$${r#* }" | tr A-Z a-z); \
	    atype=$$(printf '%s' "$(strip $(SMOKE_AUTH_TYPE))" | tr A-Z a-z); \
	    base=$${ctype%%;*}; base=$${base%% *}; if [ "$$base" = "$$atype" ]; then typed=1; else typed=; fi; \
	    case "$$arc $$base" in "0 "*) [ -s "$$B" ] || typed=;; "28 text/event-stream") ;; *) typed=;; esac; \
	    if [ "$$code" = 200 ] && [ -n "$$typed" ]; then echo "PASS  authenticated request ($(SMOKE_AUTH_PATH), $$ctype)"; \
	    else echo "FAIL  authenticated $(SMOKE_AUTH_PATH): $$r (curl exit $$arc): a signed-in answer is a whole 200 of $(SMOKE_AUTH_TYPE) with a body, or an event stream still open when the probe stops reading"; fail=1; fi; fi; \
	else echo "NOT RUN  authenticated request: SMOKE_AUTH_PATH is empty"; fi; \
	fi; \
	settle=$(SMOKE_HEALTH_SETTLE); healthy=; \
	hlast() { docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Start}}|{{.ExitCode}}{{println}}{{end}}{{end}}' "$$1" 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1 | tr ' ' '_'; }; \
	hsaid() { docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Output}}{{end}}{{end}}' "$$1" 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1; }; \
	[ -n "$(strip $(SMOKE_CONTAINERS))" ] || echo "NOT RUN  containers (build and health): SMOKE_CONTAINERS is empty"; \
	for c in $(SMOKE_CONTAINERS); do \
	  if ! rev=$$(docker inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$$c" 2>/dev/null); then echo "FAIL  container $$c is not on this docker host: the deploy did not bring it up"; fail=1; continue; fi; \
	  if [ -n "$$want" ]; then case "$$rev" in *"$$want"*) echo "PASS  $$c runs $$what ($$want)";; \
	    *) echo "FAIL  $$c runs revision '$$rev', not $$want: the stack is not running $$what (an image with no org.opencontainers.image.revision label cannot say which build it is)"; fail=1;; esac; fi; \
	  life=$$(docker inspect -f '{{.RestartCount}} {{.State.StartedAt}}' "$$c" 2>/dev/null || echo gone); \
	  hw=$$(docker inspect -f '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Interval}} {{json .Config.Healthcheck.Timeout}}{{end}}' "$$c" 2>/dev/null) || hw=; set -- $$hw 0 0; case "$$1$$2" in *[!0-9]*) set -- 0 0;; esac; \
	  hw=$$((($${1:-0} > 0 ? $$1 : 30000000000) / 1000000000 + ($${2:-0} > 0 ? $$2 : 30000000000) / 1000000000 + 5)); [ "$$hw" -ge $(SMOKE_HEALTH_WAIT) ] || hw=$(SMOKE_HEALTH_WAIT); \
	  l0=$$(hlast "$$c"); fresh=; t=0; while :; do \
	    st=$$(docker inspect -f '{{.State.Status}} {{with .State.Health}}{{.Status}}{{else}}none{{end}}' "$$c" 2>/dev/null || echo "gone -"); \
	    case "$$st" in restarting*) ;; "running none") break;; running*) l=$$(hlast "$$c"); \
	      if [ -n "$$l" ] && [ "$${l%|*}" != "$${l0%|*}" ]; then if [ "$${l##*|}" = 0 ]; then fresh=$$l; break; fi; l0=$$l; fi;; *) break;; esac; \
	    [ "$$t" -lt "$$hw" ] || break; sleep 5; t=$$((t + 5)); \
	  done; \
	  if [ -n "$$fresh" ]; then \
	    iv=$$(docker inspect -f '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Interval}}{{end}}' "$$c" 2>/dev/null); \
	    case "$$iv" in ""|*[!0-9]*) iv=0;; esac; iv=$$((iv / 1000000000)); [ "$$iv" -gt 0 ] || iv=30; \
	    [ "$$iv" -le "$$settle" ] || settle=$$iv; healthy="$$healthy $$c=$$(printf '%s' "$$life" | tr ' ' '@')=$$fresh=$$hw"; \
	  else case "$$st" in \
	    "running none") echo "FAIL  $$c declares no HEALTHCHECK, so nothing shows its process works: declare one in its Dockerfile or compose service"; fail=1;; \
	    "running starting") echo "FAIL  $$c is still starting after $${hw}s: its HEALTHCHECK never passed"; fail=1;; \
	    "running unhealthy") echo "FAIL  $$c is unhealthy by its own HEALTHCHECK, and no health check started after the smoke began passed within $${hw}s: $$(hsaid "$$c")"; fail=1;; \
	    "running healthy") echo "FAIL  $$c passed no health check started after the smoke began within $${hw}s (its status reads healthy from an earlier one): $$(hsaid "$$c")"; fail=1;; \
	    *) echo "FAIL  $$c is not running ($$st): the deployed process stopped or is crash-looping"; fail=1;; esac; fi; \
	done; \
	if [ -n "$$healthy" ]; then sleep "$$settle"; for e in $$healthy; do \
	  c=$${e%%=*}; r=$${e#*=}; life=$$(printf '%s' "$${r%%=*}" | tr '@' ' '); r=$${r#*=}; f1=$${r%=*}; hw=$${r##*=}; \
	  t=0; while :; do l=$$(hlast "$$c"); [ -z "$$l" ] || [ "$${l%|*}" = "$${f1%|*}" ] || break; [ "$$t" -lt "$$hw" ] || break; sleep 5; t=$$((t + 5)); done; \
	  st=$$(docker inspect -f '{{.State.Status}} {{with .State.Health}}{{.Status}}{{else}}none{{end}}' "$$c" 2>/dev/null || echo "gone -"); \
	  now=$$(docker inspect -f '{{.RestartCount}} {{.State.StartedAt}}' "$$c" 2>/dev/null || echo gone); \
	  if [ "$$now" != "$$life" ]; then echo "FAIL  $$c restarted during the probe (restart count and start time '$$life', then '$$now'): it crashed after its HEALTHCHECK passed"; fail=1; \
	  elif [ "$${st%% *}" != running ]; then echo "FAIL  $$c is not running ($$st) $${settle}s after its HEALTHCHECK passed: the deployed process stopped"; fail=1; \
	  elif [ -z "$$l" ] || [ "$${l%|*}" = "$${f1%|*}" ]; then echo "FAIL  $$c ran no health check in the $${settle}s after its first one passed, so whether it still works is unknown"; fail=1; \
	  elif [ "$${l##*|}" != 0 ]; then echo "FAIL  $$c is unhealthy by its own HEALTHCHECK $${settle}s after it first passed: $$(hsaid "$$c")"; fail=1; \
	  else echo "PASS  $$c is healthy by its own HEALTHCHECK, and still is $${settle}s later with no restart"; fi; \
	done; fi; \
	n=0; mods=; \
	if [ -d "$(SMOKE_SCRIPTS_DIR)" ]; then root=$$(CDPATH= cd -P -- "$(SMOKE_IMPORT_ROOT)" && pwd -P) || exit 1; \
	  for f in $$(find "$(SMOKE_SCRIPTS_DIR)" -name '*.py' ! -name '__init__.py' | sort); do \
	  d=$$(CDPATH= cd -P -- "$$(dirname -- "$$f")" && pwd -P) || exit 1; \
	  case "$$d/" in "$${root%/}/"*) rel="$${d#"$${root%/}"}/$$(basename "$$f")"; rel=$${rel#/} ;; \
	    *) echo "REFUSING: $$f is not under SMOKE_IMPORT_ROOT ($(SMOKE_IMPORT_ROOT)), so it has no module name to import"; exit 1 ;; esac; \
	  mods="$$mods $$(printf '%s' "$${rel%.py}" | tr / .)"; done; fi; \
	mods=$$(printf '%s\n' $$mods $(SMOKE_ENTRY_MODULES) | sort -u); \
	if [ -n "$$mods" ]; then \
	  envf=; if [ -n "$(SMOKE_ENV_FILE)" ] && [ -f "$(SMOKE_ENV_FILE)" ]; then E=$$(umask 077; mktemp) || exit 1; envf="--env-file=$$E"; \
	    awk 'function get(m) { return (m in ENVIRON) ? ENVIRON[m] : ((m in V) ? V[m] : "") } \
	      function ex(v,   o, j, c, b, dep, m, op, d, set, val) { o = ""; while ((j = index(v, "$$")) > 0) { o = o substr(v, 1, j - 1); v = substr(v, j + 1); c = substr(v, 1, 1); if (c == "$$") { o = o "$$"; v = substr(v, 2); continue } if (c != "{") { if (match(v, /^[A-Za-z_][A-Za-z0-9_]*/)) { o = o get(substr(v, 1, RLENGTH)); v = substr(v, RLENGTH + 1) } else o = o "$$"; continue } dep = 0; for (b = 1; b <= length(v); b++) { c = substr(v, b, 1); if (c == "{") dep++; else if (c == "}" && !--dep) break } if (dep || !match(substr(v, 2), /^[A-Za-z_][A-Za-z0-9_]*/)) { o = o "$$"; continue } m = substr(v, 2, RLENGTH); op = substr(v, RLENGTH + 2, b - RLENGTH - 2); v = substr(v, b + 1); set = (m in ENVIRON) || (m in V); val = get(m); d = op; sub(/^:?[-+?]/, "", d); if ((op ~ /^:-/ && val == "") || (op ~ /^-/ && !set)) val = ex(d); else if (op ~ /^:\+/) val = (val != "") ? ex(d) : ""; else if (op ~ /^\+/) val = set ? ex(d) : ""; o = o val } return o v } \
	      function es(v,   o, j, c) { o = ""; while ((j = index(v, "\\")) > 0) { o = o substr(v, 1, j - 1); c = substr(v, j + 1, 1); v = substr(v, j + 2); if (c == "n") c = "\n"; else if (c == "r") c = "\r"; else if (c == "t") c = "\t"; else if (c == "a") c = "\007"; else if (c == "b") c = "\010"; else if (c == "f") c = "\014"; else if (c == "v") c = "\013"; else if (c == "0") c = "\\"; else if (c == "$$") c = "$$$$"; else if (c != "\\" && c != "\"") c = "\\" c; o = o c } return o v } \
	      function sq(s, q,   i, c, e) { Q = ""; e = 0; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (c == q && !e) return i; if (c == "\\" && !e) { e = 1; continue } if (e && c != q) Q = Q "\\"; e = 0; Q = Q c } return 0 } \
	      function put(k, v) { V[k] = v; if (v ~ /[\n\r]/) printf "note  %s in SMOKE_ENV_FILE holds a line break, which a docker env file cannot carry: the entry-point imports run without it\n", k > "/dev/stderr"; else print k "=" v } \
	      NR == 1 && index($$0, "\357\273\277") == 1 { $$0 = substr($$0, length("\357\273\277") + 1) } { sub(/\r$$/, "") } open != "" { buf = buf "\n" $$0; if (sq(buf, open)) { put(k, open == "\"" ? ex(es(Q)) : Q); open = "" } next } /^[[:space:]]*(#|$$)/ { next } \
	      { line = $$0; sub(/^[[:space:]]*(export[[:space:]]+)?/, "", line); e = match(line, /[=:]/); k = e ? substr(line, 1, e - 1) : line; sub(/[[:space:]]+$$/, "", k); if (k !~ /^[][A-Za-z0-9_.-]+$$/) { printf "note  line %d of SMOKE_ENV_FILE is no KEY=value, KEY: value or KEY line, so it is not converted: the entry-point imports run without it\n", NR > "/dev/stderr"; next } if (!e) { print k; next } v = substr(line, e + 1); sub(/^[[:space:]]+/, "", v); q = substr(v, 1, 1); if (q == "\047" || q == "\"") { buf = substr(v, 2); if (!sq(buf, q)) { open = q; next } put(k, q == "\"" ? ex(es(Q)) : Q) } else { j = index(v, " #"); if (j) v = substr(v, 1, j - 1); sub(/[[:space:]]+$$/, "", v); put(k, ex(v)) } } END { if (open != "") printf "note  %s in SMOKE_ENV_FILE opens a quote it never closes, so it is not converted, nor any line after it: the entry-point imports run without them\n", k > "/dev/stderr" }' "$(SMOKE_ENV_FILE)" > "$$E" || exit 1; fi; \
	  if ! docker image inspect "$$img" >/dev/null 2>&1 && ! docker pull -q "$$img" >/dev/null 2>&1; then \
	    echo "FAIL  entry points: $$img is neither built here nor pullable, so no module could be imported (deploy this commit first)"; fail=1; n=-1; \
	  else for mod in $$mods; do \
	    n=$$((n + 1)); \
	    if err=$$(docker run --rm $$envf $(SMOKE_RUN_OPTS) --entrypoint python "$$img" -c "import $$mod" 2>&1 >/dev/null); then echo "PASS  $$mod imports on its own in the production image"; \
	    else fail=1; why=$$(printf '%s\n' "$$err" | grep -E '^[A-Za-z_][A-Za-z0-9_.]*(Error|Exception|Exit)\b' | tail -n 1); why=$${why:-$$(printf '%s\n' "$$err" | grep -v '^[[:space:]]*$$' | tail -n 1)}; \
	      case "$$err" in *ImportError*|*ModuleNotFoundError*|*"circular import"*) echo "FAIL  $$mod does not import on its own in $$img (a circular or missing import the app's own import order hides): $$why";; \
	        *) echo "FAIL  $$mod raised at import in $$img: $$why"; [ -n "$$envf" ] || echo "      no env file was passed ($(SMOKE_ENV_FILE) not found): set SMOKE_ENV_FILE to the file the stack runs with";; esac; fi; \
	  done; fi; \
	fi; \
	[ "$$n" -ne 0 ] || echo "NOT RUN  entry points: no module under $(SMOKE_SCRIPTS_DIR) and no SMOKE_ENTRY_MODULES"; \
	[ "$$fail" = 0 ] || exit "$$fail"
	@$(if $(strip $(SMOKE_CHECKS)),$(call smoke_checks,$(MAKE_COMMAND)),:)
	@$(if $(value smoke_browser_block),$(if $(filter undefined,$(origin IB_AMBIENT_DOCKER_HOST)),,$(if $(IB_AMBIENT_DOCKER_HOST),DOCKER_HOST=$(call sq,$(IB_AMBIENT_DOCKER_HOST)),env -u DOCKER_HOST) )$(MAKE) --no-print-directory smoke-browser,:)

# The emulator is a TEST FIXTURE, never a released artifact: built locally under a BARE name and
# never pushed, so the demo and e2e stacks resolve it from the local store with no registry.
harness-build: ## Build the fake-device emulator image (compose never builds — it runs a tag)
	docker build --load $(TEST_BUILD_LABELS) -f harness/Dockerfile -t $(FAKE_IMAGE) .
	@echo "built $(FAKE_IMAGE)"

docker-inspect: ## Inspect release image metadata
	@docker inspect $(VERSION_IMAGE) --format='Version: {{index .Config.Labels "org.opencontainers.image.version"}}' 2>/dev/null || echo "Image not built"
	@docker inspect $(VERSION_IMAGE) --format='Built:   {{index .Config.Labels "org.opencontainers.image.created"}}' 2>/dev/null || true
	@docker inspect $(VERSION_IMAGE) --format='Commit:  {{index .Config.Labels "org.opencontainers.image.revision"}}' 2>/dev/null || true

docker-clean: ## Remove local image tags (this commit's :sha, :$(VERSION), the :dev alias, the bare test images)
	docker rmi $(SHA_IMAGE) $(VERSION_IMAGE) $(DEV_ALIAS) $(TEST_IMAGE) $(E2E_IMAGE) $(FAKE_IMAGE) 2>/dev/null || true

##@ Collector-only — plug into your existing InfluxDB/Grafana (compose.yml, .env.prod)

up: ## Start the collector against YOUR external InfluxDB (runs the TAG pinned in .env.prod)
	$(RUN_DC) up -d
	@echo "kasa-collector $(VERSION) running (collector only, host network)"

down: ## Stop the collector
	$(RUN_DC) down

restart: ## Restart the collector
	$(RUN_DC) restart

logs: ## Follow collector logs
	$(RUN_DC) logs -f

ps: ## Collector status
	$(RUN_DC) ps

shell: ## Shell into the collector container
	$(RUN_DC) exec kasa-collector /bin/bash

##@ Dev — the full stack on the dev host (DEV_HOST: your real devices + bundled InfluxDB + Grafana)

# Runs whatever .env.dev pins, on the dev host. To run new code: commit, then `make dev-deploy`
# (build + push :sha-<commit>, pin, restart). `make dev-pin TAG=…` rolls back to a published tag.
dev-up: ## Start the full dev stack on the dev host at the TAG pinned in .env.dev
	$(DEV_DC) up -d
	@echo "kasa-collector [dev] on $(DEV_HOST) — Grafana by its dev name through the dev host's edge (no host port)"

dev-down: ## Stop the dev stack (keep data volumes)
	$(DEV_DC) down

dev-clean: ## Stop the dev stack AND delete its data volumes
	$(DEV_DC) down -v

dev-logs: ## Follow dev stack logs
	$(DEV_DC) logs -f

dev-ps: ## Dev stack status
	$(DEV_DC) ps

dev-shell: ## Shell into the collector container
	$(DEV_DC) exec kasa-collector /bin/bash

##@ Local — your real devices + bundled InfluxDB + Grafana on THIS machine (.env.local)

local-up: ## Start the collector + a bundled InfluxDB and Grafana here, at the TAG pinned in .env.local
	$(LOCAL_DC) up -d
	@echo "kasa-collector [local] — Grafana on the port set by GRAFANA_PORT in .env.local (default 3000)"

local-down: ## Stop the local stack (keep data volumes)
	$(LOCAL_DC) down

local-clean: ## Stop the local stack AND delete its data volumes
	$(LOCAL_DC) down -v

local-logs: ## Follow local stack logs
	$(LOCAL_DC) logs -f

local-ps: ## Local stack status
	$(LOCAL_DC) ps

##@ Prod — local stack (pulls the :$(VERSION) pinned in .env.prod)

prod-up: ## Pull the pinned release + start prod stack
	$(PROD_DC) pull
	$(PROD_DC) up -d

prod-down: ## Stop prod stack
	$(PROD_DC) down

prod-restart: ## Restart prod stack
	$(PROD_DC) restart

##@ Prod — remote deploy (set PROD_NODE=<host>)

# The remote deploy is luxarch's block, below. The node has no fleet default: name it on the
# command line (`make prod-deploy PROD_NODE=collector01.example.com`) or in Makefile.local. It pulls
# the public image. The collector serves no HTTP, so its container proves the deploy. The node keeps
# the env file as `.env`, so the .env.prod sent there sets ENV_FILE=.env (docs/deployment.md).
PROD_DIR ?= /opt/kasa-collector
PROD_IMAGE := $(PUBLIC_REGISTRY)/$(IMAGE_NAME)
PROD_PROFILES := collector
PROD_CONTAINERS := kasa-collector
# The collector runs as uid 1000: a data directory the deploy creates (OUTPUT_DIR) belongs to it.
PROD_DATA_OWNER := 1000:1000

# luxarch:prod-deploy asset v13 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit prod-deploy`.
# ── Prod: deploy a RELEASED version to the prod node over SSH, then prove it is live ──────────────
# Emitted by `luxarch --emit prod-deploy`; paste below the image block (it uses VERSION, RELEASE_IMAGE,
# sq and pin_env_tag from there). `prod-sync` and `prod-deploy` are the fleet's target names
# (FLEET-BUILD-DEPLOY-STANDARD), and three repos each hand-wrote them: two different answers to quoting
# across two ssh hops, and one deploy that ended at `up -d` and never looked at what prod served.
#
# NO HOSTS LIVE HERE. The topology is a FACT of the operator's network, and in a public repo it is
# private: set PROD_JUMP / PROD_NODE / PROD_DIR in the gitignored Makefile.local. Every value that
# reaches a shell is checked first, and every remote step is a SCRIPT on stdin to `sh -s`, never a
# command line: each ssh hop re-parses a command line (`ssh jump ssh node 'a; b'` ran `b` on the jump
# host). Each target is ONE `set -e` shell, so no refusal can be skipped (`make -i` included).
#
#   make release            # :$(VERSION) built, scanned, pushed (the image block)
#   make prod-deploy        # run make check here and refuse a red, refuse an unpublished
#                           # :$(VERSION), pin TAG, send compose.yml + the env
#                           # file + PROD_FILES, pull, create missing data directories, recreate,
#                           # wait healthy, verify the live version (or, for a stack that serves no
#                           # HTTP, its containers: PROD_CONTAINERS)
#   git checkout v<older> && make prod-deploy VERSION=<older> PROD_MIGRATE=   # the rollback: the
#                           # same path, to a version already released, from that release's own
#                           # commit (any other refuses it), without its migrations (they do not
#                           # know the newer head the database is at)
#
# Settings are `?=` defaults: override them above this block, or in Makefile.local for the hosts.
#
# THE WHOLE GATE BEFORE PROD. The land queue's gate runs only the tests a change can reach
# (the check gate's `make land-gate`), so the whole suite runs here: `make prod-deploy` first runs
# `make check` on this checkout, every leg, once the registry has said what :$(VERSION) is, and a red
# refuses the deploy before anything is pinned or sent to the node. The check gate's record of each leg that passed on this tree
# (a clean checkout, within 24 hours) makes a commit `make check` already passed cost nothing. It runs
# as make itself (MAKE_COMMAND, as make sets it), on this makefile, never `$(MAKE)`: a recipe line
# naming that runs even under `make -n`, which would deploy. And the image is the commit the gate
# judged: every image of :$(VERSION) that carries an `org.opencontainers.image.revision` label (the
# image block stamps it from BUILD_COMMIT) must name this checkout's HEAD, or the deploy refuses
# before anything is sent. Deploy a release from a checkout of its tag (`git checkout v<VERSION>`), a
# rollback (`VERSION=<older>`) included. There `make check` is not run again: when git resolves the tag
# `v$(VERSION)` to HEAD and every image carries a revision label naming HEAD, `make release` ran `make
# check` on that very commit before it built them, and an incident rollback does
# not wait on a full suite. Only where this makefile carries the image block at v32 or later (whose
# `make release` runs that check): beside an older block, or none, every deploy runs `make check`. Any
# other HEAD runs `make check`.

# Setting: the jump host prod is reached through (empty: ssh straight to the node) -------------------
PROD_JUMP ?=
# Setting: how the jump is made. `proxyjump` (ssh -J) is ONE encrypted session from here to the node:
# the jump host relays bytes it cannot read. `nested` runs a second ssh ON the jump host, for a node
# that trusts only the jump host's key; the jump host then holds that key and sees the stream in the
# clear, the env file's secrets included. Use it only where the jump host is yours to trust ----------
PROD_JUMP_MODE ?= proxyjump
# Setting: the prod node, as ssh names it (a host, an address, or a Host alias in ~/.ssh/config) -----
PROD_NODE ?=
# Setting: the login on the node ---------------------------------------------------------------------
PROD_USER ?= root
# Setting: the stack's directory on the node (absolute, never `/`) -----------------------------------
PROD_DIR ?=
# Setting: the LOCAL env file prod runs with. It holds secrets, so it is gitignored; it is sent to the
# node as `.env`, so a plain `docker compose up` there still has TAG after a reboot ------------------
PROD_ENV_FILE ?= .env.prod
# Setting: the image prod's compose pulls, without the tag. A repo whose prod pulls the public copy
# (`make release-public`) sets it to that copy ---------------------------------------------------------
PROD_IMAGE ?= $(RELEASE_IMAGE)
# Setting: the compose profiles prod runs (or COMPOSE_PROFILES in the env file) -----------------------
PROD_PROFILES ?=
# Setting: the public address prod serves, the path whose JSON names the running version, and the key
# that holds it (`{"version": "1.2.3"}`). Another field that happens to hold the version is not it ----
PROD_URL ?=
PROD_VERSION_PATH ?= /health
PROD_VERSION_KEY ?= version
# Setting: the prod containers whose own image and HEALTHCHECK prove the release, by container
# name. A stack that serves no HTTP (a collector, a poller) has no PROD_URL: it declares that, with
# `[dev_host] front = "none"` in the committed .luxarch.toml, and names each container that runs its
# image here. After the recreate each must be a container of this stack, run the image whose
# org.opencontainers.image.version label is VERSION and whose .revision label is this checkout's
# commit, pass a health check of its own that started after the deploy, and stay up PROD_SETTLE
# seconds. Without that declaration an empty PROD_URL refuses, whatever is named here: an app that
# serves HTTP proves what it serves. Set beside PROD_URL, both are proved ---------------------------
PROD_CONTAINERS ?=
# Setting: seconds `up --wait` may take before the deploy fails ---------------------------------------
PROD_WAIT ?= 180
# Setting: seconds every running prod container must then stay up, with the same restart count
# and start time, before `prod-health` passes it (a crash loop is running between its restarts) -----
PROD_SETTLE ?= 10
# Setting: the command that applies the release's database migrations on the node, once, after
# the pull and before the recreate, in a throwaway container of PROD_MIGRATE_SERVICE (default: the
# first service that runs PROD_IMAGE at :VERSION). A failed migration stops the deploy before
# anything is recreated: prod keeps running the build it ran. Default: `alembic upgrade head` when the
# first image's build context holds alembic.ini. A rollback passes `PROD_MIGRATE=` (above) -------------------
PROD_MIGRATE ?= $(if $(wildcard $(or $(call img_context,$(IMAGE_PRIMARY)),.)/alembic.ini),alembic upgrade head)
PROD_MIGRATE_SERVICE ?=
# Setting: the tracked FILES a deployed service bind-mounts (`scripts/backup.sh`, `nginx/nginx.conf`),
# as paths from the repo root. prod-sync and prod-deploy send each one to the same path under PROD_DIR,
# beside compose.yml: committed (tracked, no uncommitted edit), checksummed on the node, with git's mode
# (755 or 644), and installed only when it, compose.yml and the env file have ALL arrived intact. A
# bind mount of a tracked path the list does not name is refused (require_prod_mounts) ---------------
PROD_FILES ?=
# Setting: the owner (`uid` or `uid:gid`, numbers) prod-deploy gives each bind-mounted data
# directory it creates on the node. A missing mount source under PROD_DIR is created before the
# migration and the recreate (docker would create it root-owned, which an app running as another user
# cannot write); only what it creates is chowned (an existing directory, an NFS one included, is left
# as it is), which needs PROD_USER to be root on the node: a failed chown removes the directory it
# made and fails, so the re-run tries again. Empty: created as PROD_USER, as docker would -------------
PROD_DATA_OWNER ?=

# Remote compose commands read nothing from stdin: the script itself arrives on stdin, and a command
# that read it would swallow the steps after it.
PROD_COMPOSE = docker compose -f compose.yml $(foreach p,$(PROD_PROFILES),--profile $(call sq,$(p)))
# BatchMode, so a missing key fails instead of prompting inside a pipe; `--` ends the options, so no
# value can be read as one.
PROD_SSH = $(if $(strip $(PROD_JUMP)),$(if $(filter nested,$(PROD_JUMP_MODE)),ssh -o BatchMode=yes -- $(call sq,$(PROD_JUMP)) ssh -o BatchMode=yes ,ssh -o BatchMode=yes -J $(call sq,$(PROD_JUMP)) ),ssh -o BatchMode=yes )-- $(call sq,$(PROD_USER)@$(PROD_NODE)) sh -s

# Every value that reaches a shell, here or on the node, is checked first: a name, an address, a
# number or a path, nothing a shell would read as syntax and nothing ssh would read as an option.
# compose.yml is the committed one (tracked, no uncommitted edit): it is what reaches prod.
define require_prod
for v in $(call sq,PROD_NODE=$(PROD_NODE)) $(call sq,PROD_USER=$(PROD_USER)) $(call sq,PROD_DIR=$(PROD_DIR)); do \
  [ -n "$${v#*=}" ] || { echo "REFUSING: $${v%%=*} is unset: set PROD_JUMP / PROD_NODE / PROD_DIR in Makefile.local (gitignored)"; exit 1; }; \
done; \
for v in $(call sq,PROD_JUMP=$(PROD_JUMP)) $(call sq,PROD_NODE=$(PROD_NODE)) $(call sq,PROD_USER=$(PROD_USER)); do \
  case "$${v#*=}" in -*|*[!A-Za-z0-9@._:-]*) echo "REFUSING: $${v%%=*} is not a plain host or login: $${v#*=}"; exit 1;; esac; \
done; \
case $(call sq,$(PROD_JUMP_MODE)) in proxyjump|nested) ;; *) echo "REFUSING: PROD_JUMP_MODE is proxyjump or nested, not "$(call sq,$(PROD_JUMP_MODE)); exit 1;; esac; \
case $(call sq,$(PROD_DIR)) in /*[!/]*) ;; *) echo "REFUSING: PROD_DIR must be an absolute path on the node, and not /"; exit 1;; esac; \
case $(call sq,$(PROD_DIR)) in *[!A-Za-z0-9/._-]*|*..*) echo "REFUSING: PROD_DIR is not a plain path: "$(call sq,$(PROD_DIR)); exit 1;; esac; \
for c in $(call sqw,$(PROD_CONTAINERS)); do case "$$c" in [A-Za-z0-9]*) ;; *) echo "REFUSING: PROD_CONTAINERS holds a word that is not a container name: $$c"; exit 1;; esac; case "$$c" in *[!A-Za-z0-9_.-]*) echo "REFUSING: PROD_CONTAINERS holds a word that is not a container name: $$c"; exit 1;; esac; done; \
case $(call sq,$(PROD_WAIT)) in ''|*[!0-9]*) echo "REFUSING: PROD_WAIT is a number of seconds, not "$(call sq,$(PROD_WAIT)); exit 1;; esac; \
case $(call sq,$(PROD_SETTLE)) in ''|*[!0-9]*) echo "REFUSING: PROD_SETTLE is a whole number of seconds, not "$(call sq,$(PROD_SETTLE)); exit 1;; esac; \
for p in $(call sqw,$(PROD_PROFILES)); do case "$$p" in -*|*[!A-Za-z0-9_.-]*) echo "REFUSING: PROD_PROFILES holds a word that is not a profile name: $$p"; exit 1;; esac; done; \
for v in $(call sq,VERSION=$(VERSION)) $(call sq,PROD_IMAGE=$(PROD_IMAGE)); do case "$${v#*=}" in ''|-*|*[!A-Za-z0-9@._:/-]*) echo "REFUSING: $${v%%=*} is not a plain version or image reference: $${v#*=}"; exit 1;; esac; done; \
case $(call sq,$(PROD_ENV_FILE)) in ''|-*|*[!A-Za-z0-9._/-]*) echo "REFUSING: PROD_ENV_FILE must be one plain path (letters, digits, . _ / -), not "$(call sq,$(PROD_ENV_FILE)); exit 1;; esac; \
case $(call sq,$(PROD_DATA_OWNER)) in '') ;; *[!0-9:]*|:*|*:|*:*:*) echo "REFUSING: PROD_DATA_OWNER is a numeric uid or uid:gid, not "$(call sq,$(PROD_DATA_OWNER)); exit 1;; esac; \
pf_seen=; for f in $(call sqw,$(PROD_FILES)); do \
  case "$$f" in -*|/*|.|..|./*|../*|*/|*//*|*/./*|*/../*|*/.|*/..|*[!A-Za-z0-9._/-]*) echo "REFUSING: PROD_FILES holds a word that is not a plain path from the repo root (letters, digits, . _ / -; no leading /, no . or .. part): $$f"; exit 1;; esac; \
  case "$$f" in compose.yml|compose.yaml|.env|.prod-files-changed|*.new) echo "REFUSING: PROD_FILES may not name $$f: the node's compose.yml, .env, .prod-files-changed and the .new files the sync writes are the block's own"; exit 1;; esac; \
  case " $$pf_seen " in *" $$f "*) echo "REFUSING: PROD_FILES names $$f twice: name each file once"; exit 1;; esac; pf_seen="$$pf_seen $$f"; \
  [ -f "$$f" ] && [ ! -L "$$f" ] || { echo "REFUSING: PROD_FILES names $$f, which is not a regular file here (a directory or a link is not sent: name each file)"; exit 1; }; \
  git ls-files --error-unmatch -- "$$f" >/dev/null 2>&1 || { echo "REFUSING: PROD_FILES names $$f, which is not tracked by git: what reaches prod is what the repo commits"; exit 1; }; \
  git diff --quiet HEAD -- "$$f" 2>/dev/null || { echo "REFUSING: PROD_FILES names $$f, which has changes that are not committed, which a deploy would put live unreviewed: commit them, then deploy"; exit 1; }; \
done; \
[ -f compose.yml ] || { echo "REFUSING: no compose.yml here to send"; exit 1; }; \
git ls-files --error-unmatch -- compose.yml >/dev/null 2>&1 || { echo "REFUSING: compose.yml is not tracked by git: the prod stack is what the repo commits"; exit 1; }; \
git diff --quiet HEAD -- compose.yml 2>/dev/null || { echo "REFUSING: compose.yml has changes that are not committed, which a deploy would put live unreviewed: commit them, then deploy"; exit 1; }; \
[ -f $(call sq,$(PROD_ENV_FILE)) ] || { echo "REFUSING: "$(call sq,$(PROD_ENV_FILE))" is missing: it is the env prod runs with (gitignored); create it from .env.example"; exit 1; }
endef

# What proves the deploy: PROD_URL, or the containers of a stack whose committed .luxarch.toml
# declares that it serves no HTTP. Reads the commit named by the shell variable pn_ref.
define prod_no_http
git show "$$pn_ref:.luxarch.toml" 2>/dev/null | awk '/^[[:space:]]*\[/ { s = ($$0 ~ /^[[:space:]]*\[dev_host\]/); next } s && /^[[:space:]]*front[[:space:]]*=[[:space:]]*"none"([[:space:]]|$$)/ { f = 1 } END { exit !f }'
endef
define require_prod_proof
[ -n $(call sq,$(strip $(PROD_URL))) ] || { pn_ref=HEAD; $(prod_no_http) && [ -n $(call sq,$(strip $(PROD_CONTAINERS))) ]; } || { \
  echo "REFUSING: PROD_URL is unset, so nothing can prove the deploy is live. An app that serves HTTP sets PROD_URL := https://<its prod name>. A stack that serves none (a collector, a poller) commits both: front = \"none\" under [dev_host] in .luxarch.toml, and PROD_CONTAINERS := <each container that runs its image> above this block"; exit 1; }
endef

# prod-sync installs compose.yml, the env file (as .env) and the PROD_FILES on the node, nothing
# more, so a deployed service that bind-mounts a path the repo TRACKS and PROD_FILES does not declare
# (`./nginx/nginx.conf`, `./nginx/conf.d`) finds nothing there: on a fresh node docker creates an empty
# directory in its place and the service fails at `up`, and on an older one a stale copy runs while the
# new config never ships. A mount of exactly a declared file passes (it is sent); a directory, or a
# path written any other way (`./a/../a/b`), or holding a space, is still judged by what git tracks under
# it; each mount is one line, and a `source:` compose folds past 80 columns is read whole. Refused before
# anything is sent, pushed or pulled, naming each service and mount, from compose's own model of the
# services PROD_PROFILES deploys, resolved as the node resolves them (compose.yml beside the env file as
# .env; the long `type: bind` form `config` prints, or a short `./src:dst`).
# A mount of an absolute path outside the checkout (a socket, /srv/data), or of a path under it that git
# does not track (a data directory the node creates and keeps: `./data`, `./logs`), is the node's own and
# passes; a directory with any tracked file under it (a `.gitkeep`) is tracked.
define require_prod_mounts
pm_d=$$(mktemp -d) && cp compose.yml "$$pm_d/compose.yml" && cp $(call sq,$(PROD_ENV_FILE)) "$$pm_d/.env" || { echo "REFUSING: could not copy compose.yml and "$(call sq,$(PROD_ENV_FILE))" to read the model the node resolves"; exit 1; }; \
pm_model=$$(cd "$$pm_d" && TAG=$(call sq,$(VERSION)) docker compose -f compose.yml --env-file .env $(foreach p,$(PROD_PROFILES),--profile $(call sq,$(p))) config 2>/dev/null) || pm_model=; pm_dd=$$(cd "$$pm_d" && pwd -P); rm -rf "$$pm_d"; \
[ -n "$$pm_model" ] || { echo "REFUSING: compose cannot resolve the stack from compose.yml and "$(call sq,$(PROD_ENV_FILE))" as the node holds them (at TAG="$(call sq,$(VERSION))"), so nothing shows what the node would mount (run its config to see why; not printed here: it carries values)"; exit 1; }; \
pm_here=$$(pwd -P); pm_bad=$$(printf '%s\n' "$$pm_model" | awk -v here="$$pm_here" -v cur=$(call sq,$(CURDIR)) -v node="$$pm_dd" -v nd="$$pm_d" 'function in_(x, d) { return d != "" && (x == d || index(x, d "/") == 1) } function rel(x) { if (in_(x, node)) return "." substr(x, length(node) + 1); if (in_(x, nd)) return "." substr(x, length(nd) + 1); if (in_(x, here)) return "." substr(x, length(here) + 1); if (in_(x, cur)) return "." substr(x, length(cur) + 1); return x } function under(x) { return x ~ /^\.\.?(\/|$$)/ || in_(x, here) || in_(x, cur) || in_(x, node) || in_(x, nd) } function flush() { if (pend != "" && under(pend)) printf "%s:%s\n", s, rel(pend); pend = ""; cont = 0 } /^[^ ]/ { flush(); top = $$0; next } top != "services:" { next } /^  [^ ]/ { flush(); s = $$1; sub(/:$$/, "", s); vol = 0; next } /^    [^ ]/ { flush(); vol = ($$0 == "    volumes:"); next } !vol { next } /^      - type: / { flush(); t = $$3; next } /^        source: / { src = $$0; sub(/^        source: /, "", src); gsub(/^["\047]|["\047]$$/, "", src); if (t == "bind") { pend = src; cont = 1 } next } cont && /^          [^ ]/ { x = $$0; sub(/^ +/, "", x); pend = pend " " x; next } { cont = 0 } /^      - / { flush(); v = $$0; sub(/^      - /, "", v); gsub(/^["\047]|["\047]$$/, "", v); src = v; sub(/:.*/, "", src); if (index(v, ":")) pend = src; next } END { flush() }'); \
pm_ifs=$$IFS; IFS=$$(printf '\n_'); IFS=$${IFS%_}; pm_hit=; for e in $$pm_bad; do pm_p=$${e#*:}; pm_p=$${pm_p#./}; case "$$pm_p" in *' '*) ;; *) case " "$(call sq,$(strip $(PROD_FILES)))" " in *" $$pm_p "*) continue;; esac;; esac; if [ -n "$$(git ls-files -- "$${pm_p:-.}" 2>/dev/null | head -n 1)" ]; then pm_hit="$$pm_hit $$e"; fi; done; IFS=$$pm_ifs; \
[ -z "$$pm_hit" ] || { echo "REFUSING: a deployed service bind-mounts a path the repo tracks ($${pm_hit# }) that PROD_FILES does not declare, and prod-sync installs only compose.yml, .env and the PROD_FILES on the node: there it is an empty directory, or a stale copy. Declare each tracked FILE the service mounts above this block (PROD_FILES := scripts/backup.sh nginx/nginx.conf) and mount that file, not the directory holding it: prod-sync then sends it beside compose.yml, checksummed. A data directory the node keeps for itself is not tracked: drop it from git (a .gitkeep too), or use a named volume"; exit 1; }
endef

# Write the remote script that installs compose.yml, the env file (as `.env`) and each PROD_FILES file
# (at its repo path, with git's mode). All land as `.new` files and are checksummed on the node,
# and only when ALL verify are they moved into place, so the live set is never half old, half new; a
# failure removes the `.new` files (the env one holds secrets). Where a declared file goes, an
# EMPTY directory (docker made it when the file was missing) is removed first, and a non-empty one, or
# a link, refuses before anything is removed: `mv` would put the file inside it and report success. A
# declared file whose content or mode changed is listed in .prod-files-changed, which prod-deploy reads
# to recreate what mounts it. The whole script is ONE brace group, closed by the target that sends it:
# `sh -s` runs a line as it arrives, and a script cut in transit (between the two `mv`s) would
# install half of it; the shell runs a group only once it has read all of it. POSIX tools only
# (busybox's sha256sum has no --quiet). The script goes to a private temp file and then to ssh's
# stdin, never onto a command line, because it carries the env file. A stray compose.yaml (which
# compose prefers when -f is absent) is moved aside under a timestamped name.
define prod_sync_script
S=$$(mktemp); chmod 600 "$$S"; trap 'trap "" HUP INT TERM; rm -f "$$S"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
pf_new=; for f in $(call sqw,$(PROD_FILES)); do pf_new="$$pf_new $$f.new"; done; \
{ echo '{'; echo 'set -e'; echo 'umask 077'; echo $(call sq,mkdir -p $(call sq,$(PROD_DIR))); echo $(call sq,cd $(call sq,$(PROD_DIR))); \
  echo "trap 'trap \"\" HUP INT TERM; rm -f compose.yml.new .env.new$$pf_new' EXIT"; echo "trap 'trap \"\" HUP INT TERM; exit 1' HUP INT TERM"; \
  for dst in compose.yml .env; do \
    case "$$dst" in compose.yml) src=compose.yml ;; *) src=$(call sq,$(PROD_ENV_FILE)) ;; esac; \
    sum=$$(sha256sum < "$$src" | cut -d' ' -f1); [ -n "$$sum" ] || { echo "REFUSING: cannot checksum $$src" >&2; exit 1; }; \
    echo "base64 -d > $$dst.new <<'LUXARCH_EOF'"; base64 < "$$src"; echo 'LUXARCH_EOF'; \
    echo "[ \"\$$(sha256sum < $$dst.new | cut -d' ' -f1)\" = $$sum ] || { echo 'REFUSING: $$dst did not arrive intact; nothing replaced' >&2; exit 1; }"; \
  done; \
  for f in $(call sqw,$(PROD_FILES)); do \
    case "$$(git ls-files -s -- "$$f")" in 100755*) mode=755 ;; *) mode=644 ;; esac; \
    sum=$$(sha256sum < "$$f" | cut -d' ' -f1); [ -n "$$sum" ] || { echo "REFUSING: cannot checksum $$f" >&2; exit 1; }; \
    case "$$f" in */*) echo "(umask 022; mkdir -p '$${f%/*}')" ;; esac; \
    echo "base64 -d > '$$f.new' <<'LUXARCH_EOF'"; base64 < "$$f"; echo 'LUXARCH_EOF'; echo "chmod $$mode '$$f.new'"; \
    echo "[ \"\$$(sha256sum < '$$f.new' | cut -d' ' -f1)\" = $$sum ] || { echo 'REFUSING: $$f did not arrive intact; nothing replaced' >&2; exit 1; }"; \
  done; \
  for f in $(call sqw,$(PROD_FILES)); do \
    echo "if [ -L '$$f' ]; then echo 'REFUSING: $$f is a link on the node, where the file goes (mv would follow it); nothing replaced' >&2; exit 1; fi"; \
    echo "if [ -d '$$f' ] && [ -n \"\$$(ls -A '$$f')\" ]; then echo 'REFUSING: $$f is a directory on the node, and not empty, where the file goes; nothing replaced' >&2; exit 1; fi"; \
  done; \
  for f in $(call sqw,$(PROD_FILES)); do \
    echo "if [ -d '$$f' ]; then rmdir '$$f'; fi"; \
    echo "if [ ! -f '$$f' ] || [ \"\$$(sha256sum < '$$f' | cut -d' ' -f1)\" != \"\$$(sha256sum < '$$f.new' | cut -d' ' -f1)\" ] || { [ -x '$$f' ] && [ ! -x '$$f.new' ]; } || { [ ! -x '$$f' ] && [ -x '$$f.new' ]; }; then echo '$$f' >> .prod-files-changed; fi"; \
  done; \
  echo 'mv compose.yml.new compose.yml'; echo 'mv .env.new .env'; \
  for f in $(call sqw,$(PROD_FILES)); do echo "mv '$$f.new' '$$f'"; done; \
  echo 'if [ -f compose.yaml ]; then b=compose.yaml.aside.$$(date +%Y%m%d%H%M%S); mv -n compose.yaml "$$b"; [ ! -e compose.yaml ]; echo "moved a stray compose.yaml to $$b"; fi'; \
} > "$$S"
endef

prod-sync: ## Send compose.yml, the prod env file and the PROD_FILES to the node (checksummed); restarts nothing
	@set -e; set -f; $(require_prod); $(require_prod_mounts); \
	$(prod_sync_script); \
	echo '}' >> "$$S"; $(PROD_SSH) < "$$S"; \
	echo "synced compose.yml$(if $(strip $(PROD_FILES)), with the PROD_FILES,) and "$(call sq,$(PROD_ENV_FILE))" to "$(call sq,$(PROD_NODE):$(PROD_DIR))" (checksums verified on the node)"

# The migration step of the node's script: compose's model of the stack on the node, the service
# that runs the release (or PROD_MIGRATE_SERVICE), its fixed addresses dropped (the running container
# holds them), and PROD_MIGRATE run once in a throwaway container of it, `--no-deps`: compose run would
# recreate a service it depends on whose config changed before `up` decides what to recreate, so what
# it needs is started first with `up -d --no-recreate --wait` (a first deploy, a rebooted node), and
# one still not healthy is refused, named. A dependency it declares one-shot (`condition:
# service_completed_successfully`, restart `no` or `on-failure`) is started with `up -d --no-recreate`
# and must exit 0 within PROD_WAIT: `up --wait` given it without the service that declares it judges
# it running-or-healthy and fails as soon as it exits, 0 included. It is judged by its own containers
# (oneoff label False), never a `compose run` of it left behind, and one that restarts on-failure is
# waited for until it exits 0. Under the script's `set -e` a
# failure ends the script before `up`. It is written into the script with `printf '%s\n'`: a shell's
# `echo` reads the backslashes in it.
define prod_migrate_line
pm_m=$$($(PROD_COMPOSE) config < /dev/null); pm_s=$(call sq,$(strip $(PROD_MIGRATE_SERVICE))); [ -n "$$pm_s" ] || pm_s=$$(printf '%s\n' "$$pm_m" | awk -v img=$(call sq,$(PROD_IMAGE):$(VERSION)) '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { s = $$1; sub(/:$$/, "", s); next } /^    image: / { v = substr($$0, 12); gsub(/^["\047]|["\047]$$/, "", v); if (v == img) { print s; exit } }'); [ -n "$$pm_s" ] || { echo "REFUSING: no service on the node runs "$(call sq,$(PROD_IMAGE):$(VERSION))" to run the migration in: set PROD_MIGRATE_SERVICE; nothing recreated" >&2; exit 1; }; pm_dn=$$(printf '%s\n' "$$pm_m" | awk -v s="$$pm_s" 'function flush() { if (n != "" && req) print n; n = "" } /^[^ ]/ { flush(); top = $$0; next } top != "services:" { next } /^  [^ ]/ { flush(); in_s = ($$1 == s ":"); d = 0; next } in_s && /^    [^ ]/ { flush(); d = ($$0 == "    depends_on:"); next } in_s && d && /^      [^ ]/ { flush(); n = $$1; sub(/:$$/,"", n); req = 1; next } in_s && d && $$0 == "        required: false" { req = 0 } END { flush() }'); pm_do=$$(printf '%s\n' "$$pm_m" | awk -v s="$$pm_s" -v need=" $$(echo $$pm_dn) " '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { c = $$1; sub(/:$$/, "", c); d = 0; next } /^    [^ ]/ { d = (c == s && $$0 == "    depends_on:"); if ($$1 == "restart:") { r = $$2; gsub(/["\047]/, "", r); R[c] = r } next } d && /^      [^ ]/ { n = $$1; sub(/:$$/, "", n); next } d && $$0 == "        condition: service_completed_successfully" { T[n] = 1 } END { for (x in T) if (index(need, " " x " ") && (!(x in R) || R[x] == "no" || R[x] ~ /^on-failure/)) print x }' | sort); pm_dr=$$(printf '%s\n' "$$pm_m" | awk '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { c = $$1; sub(/:$$/, "", c); next } /^    restart: / { r = $$2; gsub(/["\047]/, "", r); if (r ~ /^on-failure/) print c }'); pm_dl=$$(printf '%s\n' $$pm_dn | awk -v once=" $$(echo $$pm_do) " '$$0 != "" && index(once, " " $$0 " ") == 0'); if [ -n "$$pm_dn" ]; then echo "starting what the migration in $$pm_s needs, recreating nothing: $$(echo $$pm_dn)" >&2; if [ -n "$$pm_dl" ]; then $(PROD_COMPOSE) up -d --no-recreate --wait --wait-timeout $(call sq,$(PROD_WAIT)) $$pm_dl < /dev/null || { pm_bad=$$($(PROD_COMPOSE) ps -a --format '{{.Service}} {{.State}} {{.Health}}' < /dev/null | awk -v need=" $$(echo $$pm_dl) " 'index(need, " " $$1 " ") && !($$2 == "running" && ($$3 == "" || $$3 == "healthy")) { printf "%s ", $$1 }'); echo "REFUSING: what the migration in $$pm_s needs is not healthy on the node after starting it: $${pm_bad:-$$(echo $$pm_dl)}(see above); nothing recreated" >&2; exit 1; }; fi; if [ -n "$$pm_do" ]; then $(PROD_COMPOSE) up -d --no-recreate $$pm_do < /dev/null || { echo "REFUSING: compose could not start the one-shot service(s) the migration in $$pm_s needs on the node: $$(echo $$pm_do) (see above); nothing recreated" >&2; exit 1; }; pm_t0=$$(date +%s); for pm_o in $$pm_do; do while pm_st=$$($(PROD_COMPOSE) ps -a --format '{{.State}} {{.ExitCode}} {{.Label "com.docker.compose.oneoff"}}' "$$pm_o" < /dev/null | awk '$$3 == "False" { print $$1, $$2 }' | sort -u) && [ -n "$$pm_st" ] && { printf '%s\n' "$$pm_st" | grep -qv '^exited ' || { [ "$$pm_st" != "exited 0" ] && case " $$(echo $$pm_dr) " in *" $$pm_o "*) true ;; *) false ;; esac; }; } && [ $$(($$(date +%s) - pm_t0)) -lt $(call sq,$(PROD_WAIT)) ]; do sleep 1; done; [ "$$pm_st" = "exited 0" ] || { echo "REFUSING: the one-shot service $$pm_o, which the migration in $$pm_s needs to have completed (service_completed_successfully), did not exit 0 on the node within "$(call sq,$(PROD_WAIT))"s of starting it (compose reports: $${pm_st:-no container}); nothing recreated" >&2; exit 1; }; done; fi; fi; echo "migrating: "$(call sq,$(strip $(PROD_MIGRATE)))" in $$pm_s, before the stack is recreated"; printf '%s\n' "$$pm_m" | awk -v s="$$pm_s" '/^[^ ]/ { top = $$0; in_s = 0; print; next } top == "services:" && /^  [^ ]/ { in_s = ($$1 == s ":"); print; next } in_s && /^ +(ipv4_address|ipv6_address|mac_address):/ { next } { print }' | docker compose -f - $(foreach p,$(PROD_PROFILES),--profile $(call sq,$(p))) run --rm --no-deps -T "$$pm_s" $(call sqw,$(PROD_MIGRATE)) || { echo "FAIL  the migration ("$(call sq,$(strip $(PROD_MIGRATE)))") failed on the node: nothing is recreated, and prod keeps running the build it ran. A rollback to an older release runs from its own checkout, without migrations: git checkout v<older> && make prod-deploy VERSION=<older> PROD_MIGRATE=" >&2; exit 1; }
endef

# The network step of the node's script, after the pull and before anything else, a rollback's
# too. Compose recreates a project network whose definition changed: it stops the containers of the
# services it was asked for, then removes the network. The migration step asks for the database alone,
# so the app still holds the network, the removal fails, and the database stays down under it. The
# node's own compose is asked (`--dry-run create --no-recreate`, which changes nothing) which networks
# it would remove, and one a container is on, a stopped one included, refuses. The dev lane does the
# same, and says why the step it names is a `down` by project name.
define prod_networks_line
pn_p=$$(COMPOSE_PROGRESS=plain COMPOSE_ANSI=never $(PROD_COMPOSE) --dry-run create --no-recreate < /dev/null 2>&1) || { echo "REFUSING: compose could not plan this deploy on the node, so nothing shows whether it would recreate a network under the running stack; nothing is stopped, migrated or recreated. On the node, in "$(call sq,$(PROD_DIR))", run: "$(call sq,$(PROD_COMPOSE) --dry-run create --no-recreate)", to see why (not printed here: compose's messages carry values)" >&2; exit 1; }; pn_b=; for pn_n in $$(printf '%s\n' "$$pn_p" | grep -oE 'Network [^ ]+ +Remov(ing|ed)' | awk '{ print $$2 }' | sort -u); do pn_a=$$(docker ps -a --filter "network=$$pn_n" --format '{{.Names}}' < /dev/null 2>/dev/null) || pn_a="what docker could not list"; [ -z "$$pn_a" ] || pn_b="$$pn_b $$pn_n (attached: $$(echo $$pn_a))"; done; [ -z "$$pn_b" ] || { pn_j=$$($(PROD_COMPOSE) config < /dev/null 2>/dev/null | sed -n 's/^name: *//p' | head -n 1 | tr -d "\"'") || pn_j=; pn_o=$$(docker ps -a --filter "label=com.docker.compose.project=$$pn_j" --filter label=com.docker.compose.oneoff=True --format '{{.Names}}' < /dev/null 2>/dev/null) || pn_o=; pn_c=$$(docker ps -a --filter "label=com.docker.compose.project=$$pn_j" --filter label=com.docker.compose.oneoff=False --format '{{.Names}}' < /dev/null 2>/dev/null) || pn_c="what docker could not list"; echo "REFUSING: this deploy changes the definition of a network the prod stack is running on, and compose would stop the containers on it to recreate it:$$pn_b. Nothing is stopped, migrated or recreated: prod keeps running the build it ran (compose.yml and .env on the node are already the new ones). It needs one step, once, in a maintenance window, and it is the operator's to run. It keeps the named volumes, and takes down every container of the project ($$(echo $$pn_c)): start any other stack among them again afterwards. $${pn_o:+It leaves the compose run container(s) $$(echo $$pn_o) on the network: first let each finish, or remove it (docker rm -f). }On the node, from a directory that holds no compose file (your home directory), run: docker compose -p $${pn_j:-<project>} down. Then deploy again. A container listed that is not this stack's is disconnected first (docker network disconnect)" >&2; exit 1; }
endef

# The data-directory step of the node's script, after the pull and before the migration and the
# recreate. compose's model of the stack on the node names each bind mount's source (the long form
# `config` prints, its path absolute, or a short `./src:dst`); each one under PROD_DIR that is missing
# is created, a part at a time (`storage`, then `storage/files`), mode 755, and only what it creates is
# chowned to PROD_DATA_OWNER. docker would create it too, root-owned, which an app that runs as another
# user cannot write. A source outside PROD_DIR, or with a `..` part, is the node's own and is left,
# and so is one marked `create_host_path: false`: compose must refuse to start without it.
define prod_data_dirs_line
pd_m=$$($(PROD_COMPOSE) config < /dev/null); pd_p=$$(pwd -P); printf '%s\n' "$$pd_m" | awk -v here="$$pd_p" -v here2="$$PWD" 'function rel(x,   n, i, p, a) { if (index(x, here "/") == 1) x = substr(x, length(here) + 2); else if (index(x, here2 "/") == 1) x = substr(x, length(here2) + 2); else if (substr(x, 1, 2) == "./") x = substr(x, 3); else return ""; n = split(x, a, "/"); p = ""; for (i = 1; i <= n; i++) { if (a[i] == "..") return ""; if (a[i] == "" || a[i] == ".") continue; p = (p == "") ? a[i] : p "/" a[i] } return p } function flush(   r, n, i, a, p) { if (pend != "" && !keep) { r = rel(pend); n = split(r, a, "/"); p = ""; for (i = 1; i <= n; i++) { p = (p == "") ? a[i] : p "/" a[i]; if (!(p in seen)) { seen[p] = 1; print p } } } pend = ""; keep = 0; cont = 0 } /^[^ ]/ { flush(); top = $$0; next } top != "services:" { next } /^  [^ ]/ { flush(); s = $$1; sub(/:$$/, "", s); vol = 0; next } /^    [^ ]/ { flush(); vol = ($$0 == "    volumes:"); next } !vol { next } /^      - type: / { flush(); t = $$3; next } /^        source: / { src = $$0; sub(/^        source: /, "", src); gsub(/^["\047]|["\047]$$/, "", src); if (t == "bind") { pend = src; cont = 1 } next } cont && /^          [^ ]/ { x = $$0; sub(/^ +/, "", x); pend = pend " " x; next } { cont = 0 } /^          create_host_path: false$$/ { keep = 1; next } /^      - / { flush(); v = $$0; sub(/^      - /, "", v); gsub(/^["\047]|["\047]$$/, "", v); if (index(v, ":")) { pend = v; sub(/:.*/, "", pend) } next } END { flush() }' | while IFS= read -r pd_d; do if [ -e "$$pd_d" ] || [ -L "$$pd_d" ]; then continue; fi; mkdir -m 755 -- "$$pd_d" || exit 1; $(if $(strip $(PROD_DATA_OWNER)),chown -- $(call sq,$(strip $(PROD_DATA_OWNER))) "$$pd_d" || { rmdir -- "$$pd_d"; echo "FAIL  could not chown $$pd_d to "$(call sq,$(strip $(PROD_DATA_OWNER)))" (PROD_USER must be root on the node to give it away); removed it again" >&2; exit 1; }; )echo "created $$pd_d: a bind-mounted data directory the node did not have"; done || { echo "FAIL  a missing bind-mounted data directory could not be created on the node (see above); nothing recreated" >&2; exit 1; }
endef

# A declared file is installed by `mv`, a new inode, and a running container that bind-mounts the
# FILE keeps the old one; compose's config hash does not read the file, so `up -d` recreates nothing.
# The sync lists each declared file whose content changed (or that was not there) in
# .prod-files-changed on the node; after `up -d --wait`, every service that bind-mounts one is
# recreated (`--force-recreate --no-deps`), with every service that waits on one of them to complete
# (`condition: service_completed_successfully`): a one-shot reruns before what needs it. They are
# recreated without `--wait` and then the whole stack is waited for, as the deploy's own `up` is,
# because `up --wait` naming a one-shot without the service that declares it fails as soon as it exits
# (as the migration step above says). Only then is the list removed, so a `make prod-sync` alone, or a
# deploy
# that failed first, still recreates them on the next deploy.
define prod_recreate_line
if [ -s .prod-files-changed ]; then pr_m=$$($(PROD_COMPOSE) config < /dev/null); pr_p=$$(pwd -P); pr_f=" $$(sort -u .prod-files-changed | tr '\n' ' ') "; pr_s=$$(printf '%s\n' "$$pr_m" | awk -v here="$$pr_p" -v here2="$$PWD" -v files="$$pr_f" 'function rel(x,   n, i, p, a) { if (index(x, here "/") == 1) x = substr(x, length(here) + 2); else if (index(x, here2 "/") == 1) x = substr(x, length(here2) + 2); else if (substr(x, 1, 2) == "./") x = substr(x, 3); else return ""; n = split(x, a, "/"); p = ""; for (i = 1; i <= n; i++) { if (a[i] == "..") return ""; if (a[i] == "" || a[i] == ".") continue; p = (p == "") ? a[i] : p "/" a[i] } return p } function flush(   r) { if (pend != "") { r = rel(pend); if (r != "" && index(files, " " r " ")) print s } pend = ""; keep = 0; cont = 0 } /^[^ ]/ { flush(); top = $$0; next } top != "services:" { next } /^  [^ ]/ { flush(); s = $$1; sub(/:$$/, "", s); vol = 0; next } /^    [^ ]/ { flush(); vol = ($$0 == "    volumes:"); next } !vol { next } /^      - type: / { flush(); t = $$3; next } /^        source: / { src = $$0; sub(/^        source: /, "", src); gsub(/^["\047]|["\047]$$/, "", src); if (t == "bind") { pend = src; cont = 1 } next } cont && /^          [^ ]/ { x = $$0; sub(/^ +/, "", x); pend = pend " " x; next } { cont = 0 } /^          create_host_path: false$$/ { keep = 1; next } /^      - / { flush(); v = $$0; sub(/^      - /, "", v); gsub(/^["\047]|["\047]$$/, "", v); if (index(v, ":")) { pend = v; sub(/:.*/, "", pend) } next } END { flush() }' | sort -u); pr_d=$$(printf '%s\n' "$$pr_m" | awk -v sel=" $$(echo $$pr_s) " '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { c = $$1; sub(/:$$/, "", c); d = 0; next } /^    [^ ]/ { d = ($$0 == "    depends_on:"); next } d && /^      [^ ]/ { n = $$1; sub(/:$$/, "", n); next } d && $$0 == "        condition: service_completed_successfully" && index(sel, " " n " ") { print c }'); pr_s=$$(printf '%s\n' $$pr_s $$pr_d | sort -u); if [ -n "$$pr_s" ]; then echo "recreating $$(echo $$pr_s): a file it bind-mounts changed (PROD_FILES), or it waits on one that does"; $(PROD_COMPOSE) up -d --force-recreate --no-deps $$pr_s < /dev/null; $(PROD_COMPOSE) up -d --wait-timeout $(call sq,$(PROD_WAIT)) --wait < /dev/null; fi; rm -f .prod-files-changed; fi
endef

# The whole gate, on this checkout, before anything is sent; not again on the release tag's own
# commit when the images were built from it (prod_revision_line sets pv_match).
# A red gate deploys as FLEET-RELEASE-PROCESS §0 allows, as the image block releases one: every
# red leg is recorded under `## Known reds` in the committed change_logs/<VERSION>.md, before the key
# of its escalation in this repo's LuxPM project.
# The gate's output files are removed on every exit, an interrupt included.
define prod_check_line
$(if $(filter-out default,$(origin MAKE_COMMAND)),$(error REFUSING: MAKE_COMMAND is set by the $(origin MAKE_COMMAND), so the gate prod-deploy runs first would not be make))pv_tag=$$(git rev-parse -q --verify "refs/tags/v"$(call sq,$(VERSION))"^{commit}" 2>/dev/null) || pv_tag=; \
pv_ib=$$(sed -n 's/^# luxarch:image-block asset v\([0-9][0-9]*\) .*/\1/p' $(call sqw,$(MAKEFILE_LIST)) 2>/dev/null | head -n 1); case "$$pv_ib" in ''|*[!0-9]*) pv_ib=0 ;; esac; \
if [ -n "$$pv_match" ] && [ -n "$$pv_tag" ] && [ "$$pv_tag" = "$$pv_head" ] && [ "$$pv_ib" -ge 32 ]; then echo "make check not run again: HEAD is the release tag v"$(call sq,$(VERSION))" and the image was built from it (make release ran make check on this commit)"; \
else echo "make check on this checkout before the deploy (the whole gate: a red is not deployed)"; \
pv_ck_f=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$pv_ck_f" "$$pv_ck_f.rc" "$$pv_ck_f.kr"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; { pv_ck_r=0; $(call sq,$(MAKE_COMMAND)) --no-print-directory -C $(call sq,$(CURDIR)) -f $(call sq,$(abspath $(firstword $(MAKEFILE_LIST)))) check < /dev/null 2>&1 || pv_ck_r=$$?; echo "$$pv_ck_r" > "$$pv_ck_f.rc"; } | tee "$$pv_ck_f"; pv_ck_rc=$$(cat "$$pv_ck_f.rc" 2>/dev/null || echo 1); \
if [ "$$pv_ck_rc" != 0 ]; then \
  pv_ck_kr=$$(git ls-tree -r --name-only HEAD | awk -v n="change_logs/"$(call sq,$(VERSION))".md" '$$0 == n || substr($$0, length($$0) - length(n)) == "/" n'); \
  [ -n "$$pv_ck_kr" ] && [ "$$(printf '%s\n' "$$pv_ck_kr" | wc -l)" -eq 1 ] || { rm -f "$$pv_ck_f" "$$pv_ck_f.rc" "$$pv_ck_f.kr"; echo "REFUSING: make check is red on this checkout (its legs above), and HEAD commits not exactly one change_logs/"$(call sq,$(VERSION))".md to record its red legs under ## Known reds, so nothing is deployed: fix the red, or record each red leg with its escalation (FLEET-RELEASE-PROCESS §0)"; exit 1; }; \
  pv_ck_pj=$$(git show HEAD:.luxpm-receipt 2>/dev/null | tr -d '\r' | sed -n 's/^project: *\([A-Z][A-Z0-9]*\) *$$/\1/p' | head -n 1); \
  [ -n "$$pv_ck_pj" ] || { rm -f "$$pv_ck_f" "$$pv_ck_f.rc" "$$pv_ck_f.kr"; echo "REFUSING: make check is red on this checkout (its legs above), and no committed .luxpm-receipt names this repo's LuxPM project, so no escalation key can be read, and nothing is deployed: fix the red, or commit the receipt (luxpm_issue_sync_receipt)"; exit 1; }; \
  git show "HEAD:$$pv_ck_kr" > "$$pv_ck_f.kr"; pv_ck_miss=$$(awk -v kr="$$pv_ck_f.kr" -v pj="$$pv_ck_pj" 'function flush(   x, k, p, q, e) { x = item; item = ""; k = 0; while (match(substr(x, k + 1), /[A-Z][A-Z0-9]*-[0-9]+/)) { p = k + RSTART; e = p + RLENGTH; q = substr(x, p, RLENGTH); sub(/-.*/, "", q); if (pj != "" && q == pj && (p == 1 || substr(x, p - 1, 1) !~ /[A-Za-z0-9_.\/-]/) && substr(x, e, 1) !~ /[-A-Za-z0-9_]/) break; k = p + RLENGTH - 1; p = 0 } if (!p) return; x = substr(x, 1, p - 1); while (match(x, /`[^`]+`/)) { ok[substr(x, RSTART + 1, RLENGTH - 2)] = 1; x = substr(x, RSTART + RLENGTH) } } BEGIN { s = 0; fc = ""; fl = 0; cm = 0; item = ""; while ((getline l < kr) > 0) { sub(/\r$$/, "", l); t = l; sub(/^ ? ? ?/, "", t); if (fl) { u = t; sub(/[ \t]+$$/, "", u); if (substr(u, 1, 1) == fc && u ~ /^(`+|~+)$$/ && length(u) >= fl) fl = 0; continue } if (t ~ /^(```+|~~~+)/) { match(t, /^(`+|~+)/); fc = substr(t, 1, 1); fl = RLENGTH; flush(); continue } if (cm) { if (index(l, "-->")) cm = 0; continue } if (index(l, "<!--")) { if (!index(substr(l, index(l, "<!--") + 4), "-->")) cm = 1; flush(); continue } if (t ~ /^#+([ \t]|$$)/ || t ~ /^(=+|-+|\*\*\*+|___+)[ \t]*$$/) { flush(); s = (l ~ /^## Known reds( \([^)]*\))?[ \t]*$$/); continue } if (!s) continue; if (l ~ /^[ \t]*$$/) { flush(); continue } if (l ~ /^([-*+]|[0-9]+[.)]) /) { flush(); item = l; continue } if (item != "" && l ~ /^[ \t]/) item = item " " l; else flush() } flush() } /^✗ make check FAILED:/ { f = $$0; sub(/^✗ make check FAILED:/, "", f); sub(/ \(every leg ran.*$$/, "", f) } END { if (f == "") { print "(no leg: the gate printed no FAILED line)"; exit } n = split(f, L, " "); for (i = 1; i <= n; i++) if (!(L[i] in ok)) printf "%s ", L[i] }' "$$pv_ck_f"); rm -f "$$pv_ck_f" "$$pv_ck_f.rc" "$$pv_ck_f.kr"; \
  [ -z "$$pv_ck_miss" ] || { echo "REFUSING: make check is red on this checkout (its legs above), and $$pv_ck_kr at HEAD does not record the red leg(s) $$pv_ck_miss under ## Known reds (each leg in backticks in a list item, before its escalation's key in this repo's LuxPM project, $$pv_ck_pj-<n>), so nothing is deployed: fix the red, or record it (FLEET-RELEASE-PROCESS §0)"; exit 1; }; \
  echo "make check is red on this checkout, and every red leg is recorded under ## Known reds in $$pv_ck_kr with its escalation: going on, as FLEET-RELEASE-PROCESS §0 allows"; \
else rm -f "$$pv_ck_f" "$$pv_ck_f.rc" "$$pv_ck_f.kr"; fi; trap - EXIT; trap - HUP INT TERM; fi
endef

# The image deployed is the commit `make check` judged: each image of :$(VERSION) (each platform's,
# for an index) that carries an `org.opencontainers.image.revision` label names this checkout's HEAD
# (short or full, at least 7 hex digits). One that names another commit refuses. What `.Image` is picks
# how it is read: imagetools gives one image for an index of one platform (its attestation aside), as
# for a plain manifest, and a map of them for an index of several. Each image an index lists is a `+`:
# imagetools reads one image a platform, so more of them than labels is a second image nobody read.
define prod_revision_line
pv_match=; pv_bad=; pv_head=$$(git rev-parse -q --verify HEAD 2>/dev/null) || { echo "REFUSING: git cannot name this checkout's commit, so nothing ties the image to the gate that judged it"; exit 1; }; \
pv_revs=$$(docker buildx imagetools inspect $(call sq,$(PROD_IMAGE):$(VERSION)) --format '{{if eq .Manifest.MediaType "application/vnd.oci.image.index.v1+json" "application/vnd.docker.distribution.manifest.list.v2+json"}}{{range .Manifest.Manifests}}{{if index .Annotations "vnd.docker.reference.type"}}{{else}}+ {{end}}{{end}}{{end}}{{if eq (slice (printf "%T" .Image) 0 3) "map"}}{{range $$p, $$i := .Image}}{{or (index $$i.Config.Labels "org.opencontainers.image.revision") "-"}} {{end}}{{else}}{{or (index .Image.Config.Labels "org.opencontainers.image.revision") "-"}}{{end}}' < /dev/null) || { echo "REFUSING: could not read the labels of "$(call sq,$(PROD_IMAGE):$(VERSION)); exit 1; }; \
pv_n=0; for pv_x in $$pv_revs; do case "$$pv_x" in +) pv_n=$$((pv_n + 1)); continue ;; esac; pv_n=$$((pv_n - 1)); case "$$pv_x" in -) pv_bad=1; continue ;; *[!0-9a-f]*) echo "REFUSING: an image of "$(call sq,$(PROD_IMAGE):$(VERSION))" names its revision as '$$pv_x', not a commit"; exit 1 ;; esac; \
  case "$$pv_head" in "$$pv_x"*) [ $${#pv_x} -ge 7 ] || { echo "REFUSING: an image of "$(call sq,$(PROD_IMAGE):$(VERSION))" names its revision as '$$pv_x', too short to name a commit"; exit 1; }; pv_match=1 ;; \
    *) echo "REFUSING: "$(call sq,$(PROD_IMAGE):$(VERSION))" was built from commit $$pv_x, and make check judged this checkout at $$pv_head: deploy from a checkout of the commit the image was built from (git checkout v"$(call sq,$(VERSION))"), so the gate judged what ships"; exit 1 ;; esac; done; \
[ "$$pv_n" -le 0 ] || { echo "REFUSING: "$(call sq,$(PROD_IMAGE):$(VERSION))" holds two images for one platform, or one whose revision label is blank, so nothing shows which commit a node would run: release a new version"; exit 1; }; \
[ -z "$$pv_bad" ] || pv_match=
endef

# The proof of PROD_CONTAINERS, on the node after the recreate (pc_rev is this checkout's
# commit). The labels are read from the image the container runs, never from the container, whose
# compose `labels:` can say anything. A health check counts when it started after this step began: the
# status a container carries can date from before the deploy. Every container of the stack that runs
# the release's image is named (a declared one-shot, and a service PROD_PROFILES does not deploy,
# excepted), or the deploy is not proved; every other long-running one must stay up beside them.
define prod_containers_line
pc_bad=0; pc_life=; pc_all=" $$($(PROD_COMPOSE) ps -a -q < /dev/null | tr '\n' ' ') "; pc_last() { docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Start}}|{{.ExitCode}}{{println}}{{end}}{{end}}' "$$1" < /dev/null 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1 | tr ' ' '_'; }; for pc_c in $(call sqw,$(PROD_CONTAINERS)); do pc_i=$$(docker inspect -f '{{.Id}}' "$$pc_c" < /dev/null 2>/dev/null) || { echo "FAIL  $$pc_c is not on the node: the deploy did not start it"; pc_bad=1; continue; }; case "$$pc_all" in *" $$pc_i "*) ;; *) echo "FAIL  $$pc_c is not a container of this stack"; pc_bad=1; continue ;; esac; pc_m=$$(docker inspect -f '{{.Image}}' "$$pc_c" < /dev/null); pc_l=$$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}|{{index .Config.Labels "org.opencontainers.image.revision"}}' "$$pc_m" < /dev/null) || pc_l='|'; pc_v=$${pc_l%%|*}; pc_r=$${pc_l#*|}; if [ "$$pc_v" != $(call sq,$(VERSION)) ]; then echo "FAIL  $$pc_c runs an image whose org.opencontainers.image.version label is '$$pc_v', not "$(call sq,$(VERSION)); pc_bad=1; continue; fi; case "$$pc_rev" in "$$pc_r"*) [ $${#pc_r} -ge 7 ] ;; *) false ;; esac || { echo "FAIL  $$pc_c runs an image built from revision '$$pc_r', not $$pc_rev"; pc_bad=1; continue; }; pc_s=$$(docker inspect -f '{{.RestartCount}}|{{.State.StartedAt}}|{{.State.Status}}' "$$pc_c" < /dev/null); pc_h=$$(docker inspect -f '{{if .Config.Healthcheck}}{{json .Config.Healthcheck.Interval}} {{json .Config.Healthcheck.Timeout}}{{end}}' "$$pc_c" < /dev/null); case "$$(docker inspect -f '{{with .State.Health}}{{.Status}}{{end}}' "$$pc_c" < /dev/null)" in ''|none) echo "FAIL  $$pc_c declares no HEALTHCHECK, so nothing shows its process works: declare one in its Dockerfile"; pc_bad=1; continue ;; esac; set -- $$pc_h 0 0; case "$$1$$2" in *[!0-9]*) set -- 0 0 ;; esac; pc_w=$$((($$1 > 0 ? $$1 : 30000000000) / 1000000000 + ($$2 > 0 ? $$2 : 30000000000) / 1000000000 + 5)); [ "$$pc_w" -ge $(call sq,$(PROD_WAIT)) ] || pc_w=$(call sq,$(PROD_WAIT)); pc_0=$$(pc_last "$$pc_c") || pc_0=; pc_t=$$(date +%s); pc_ok=; while :; do pc_n=$$(pc_last "$$pc_c") || pc_n=; if [ -n "$$pc_n" ] && [ "$${pc_n%|*}" != "$${pc_0%|*}" ]; then [ "$${pc_n##*|}" != 0 ] || { pc_ok=1; break; }; pc_0=$$pc_n; fi; [ $$(($$(date +%s) - pc_t)) -lt "$$pc_w" ] || break; sleep 1; done; [ -n "$$pc_ok" ] || { echo "FAIL  $$pc_c passed no health check of its own started after the deploy within $${pc_w}s; it last said: $$(docker inspect -f '{{with .State.Health}}{{range .Log}}{{.Output}}{{end}}{{end}}' "$$pc_c" < /dev/null 2>/dev/null | grep -v '^[[:space:]]*$$' | tail -n 1)"; pc_bad=1; continue; }; pc_life="$$pc_life $$pc_c=$$pc_s"; done; $(prod_health_model); pc_rest=; for pc_i in $$pc_all; do pc_x=$$(docker inspect -f '{{.Name}}|{{.Config.Image}}|{{index .Config.Labels "com.docker.compose.service"}}|{{index .Config.Labels "com.docker.compose.oneoff"}}' "$$pc_i" < /dev/null 2>/dev/null) || continue; pc_c=$${pc_x%%|*}; pc_c=$${pc_c#/}; pc_x=$${pc_x#*|}; pc_m=$${pc_x%%|*}; pc_x=$${pc_x#*|}; [ "$${pc_x##*|}" != True ] || continue; case " $$(echo $$svcs) " in *" $${pc_x%%|*} "*) ;; *) continue ;; esac; case " $$(echo $$once) " in *" $${pc_x%%|*} "*) continue ;; esac; case " "$(call sq,$(strip $(PROD_CONTAINERS)))" " in *" $$pc_c "*) continue ;; esac; if [ "$$pc_m" = $(call sq,$(PROD_IMAGE):$(VERSION)) ]; then echo "FAIL  $$pc_c runs the release's image and PROD_CONTAINERS does not name it, so nothing proves it: name every container that runs the image"; pc_bad=1; continue; fi; pc_rest="$$pc_rest $$pc_c=$$(docker inspect -f '{{.RestartCount}}|{{.State.StartedAt}}|{{.State.Status}}' "$$pc_i" < /dev/null 2>/dev/null || echo gone)"; done; [ -z "$$pc_life$$pc_rest" ] || sleep $(call sq,$(PROD_SETTLE)); for pc_e in $$pc_rest; do pc_c=$${pc_e%%=*}; pc_s=$${pc_e#*=}; pc_n=$$(docker inspect -f '{{.RestartCount}}|{{.State.StartedAt}}|{{.State.Status}}' "$$pc_c" < /dev/null 2>/dev/null) || pc_n=gone; [ "$$pc_n" = "$$pc_s" ] && [ "$${pc_s##*|}" = running ] || { echo "FAIL  $$pc_c, another container of the stack, did not stay up ($$pc_s, then $$pc_n)"; pc_bad=1; }; done; for pc_e in $$pc_life; do pc_c=$${pc_e%%=*}; pc_s=$${pc_e#*=}; pc_n=$$(docker inspect -f '{{.RestartCount}}|{{.State.StartedAt}}|{{.State.Status}}' "$$pc_c" < /dev/null 2>/dev/null) || pc_n=gone; if [ "$$pc_n" = "$$pc_s" ] && [ "$${pc_s##*|}" = running ]; then echo "PASS  $$pc_c runs "$(call sq,$(VERSION))" ($$pc_rev) and passes its own HEALTHCHECK"; else echo "FAIL  $$pc_c did not stay up after its health check passed ($$pc_s, then $$pc_n): it is crash-looping, or was restarted"; pc_bad=1; fi; done; exit "$$pc_bad"
endef

# The rollback a failed deploy names, as a command that runs as it is printed. prod_revision_line
# refuses an image built from another commit than this checkout's, so an older release deploys only
# from its own tag. The version is the one the node's containers run before this deploy changes
# anything (the env file here can name a deploy that failed), when it is one release tagged here
# other than this one; else the operator fills it in. The checkout brings that release's own
# makefile back, so where its prod-deploy could not make the deploy the message says that instead.
define prod_was_line
pv_was=$$(printf '%s\n' $(call sq,cd $(call sq,$(PROD_DIR)) 2>/dev/null && $(PROD_COMPOSE) ps --format '{{.Image}}' < /dev/null 2>/dev/null || true) | $(PROD_SSH) 2>/dev/null | awk -v b=$(call sq,$(PROD_IMAGE):) 'index($$0, b) == 1 { print substr($$0, length(b) + 1) }' | sort -u) || pv_was=; \
case "$$pv_was" in ''|*[!0-9.]*|$(call sq,$(VERSION))) pv_was= ;; esac; \
[ -z "$$pv_was" ] || git rev-parse -q --verify "refs/tags/v$$pv_was^{commit}" >/dev/null 2>&1 || pv_was=; \
pv_g() { for pv_at in '' ':/'; do git -c grep.lineNumber=false -c grep.column=false grep --no-color -hE "$$2" "$$1" -- "$$pv_at*akefile*" "$$pv_at*.mk" 2>/dev/null && return; done; }; \
pv_ab=; pv_set=; if [ -n "$$pv_was" ]; then \
  pv_ab=$$(pv_g "v$$pv_was" '^# luxarch:prod-deploy asset v[0-9]+ ' | sed -n 's/^# luxarch:prod-deploy asset v\([0-9]*\) .*/\1/p' | head -n 1) || pv_ab=; \
  if [ -n $(call sq,$(strip $(PROD_URL))) ]; then pv_v='^[[:space:]]*PROD_URL[[:space:]]*[:?]*=[[:space:]]*[^[:space:]]'; [ -n "$$(pv_g HEAD "$$pv_v")" ] && [ -z "$$(pv_g "v$$pv_was" "$$pv_v")" ] || pv_set=1; \
  else [ -z "$$(pv_g "v$$pv_was" '^[[:space:]]*PROD_CONTAINERS[[:space:]]*[:?]*=[[:space:]]*[^[:space:]]')" ] || ! { pn_ref="v$$pv_was"; $(prod_no_http); } || pv_set=1; fi; fi; \
if [ -z "$$pv_was" ]; then pv_back="roll back with: git checkout v<the version prod runs> && make prod-deploy VERSION=<the version prod runs> PROD_MIGRATE="; \
elif [ -z "$$pv_ab" ] || { [ -z $(call sq,$(strip $(PROD_URL))) ] && [ "$$pv_ab" -lt 11 ]; }; then pv_back="roll back to $$pv_was, which prod ran before this deploy, the way that release was deployed: its own makefile carries $$([ -n "$$pv_ab" ] && echo "prod-deploy v$$pv_ab, which refuses a stack that serves no HTTP" || echo "no prod-deploy block")"; \
elif [ -z "$$pv_set" ]; then pv_back="roll back to $$pv_was, which prod ran before this deploy, the way that release was deployed: its own checkout does not set what proves a deploy (PROD_URL, or for a stack that serves no HTTP its declaration and PROD_CONTAINERS)"; \
else pv_back="(prod ran $$pv_was before this deploy) roll back with: git checkout v$$pv_was && make prod-deploy VERSION=$$pv_was PROD_MIGRATE="; fi
endef

# Every check runs FIRST, so a refused deploy changes nothing, here or on the node. Only the registry's
# answer that the manifest exists lets it through: an unreachable registry refuses too.
# pin_env_tag's temp copy holds the env file's secrets; it is removed here, because the next step's
# trap replaces the one pin_env_tag set for it.
# The pin is refused unless compose, given exactly what the node will hold and nothing else, runs
# $(PROD_IMAGE) at :$(VERSION) in every service that runs it. The text of the `TAG=` line alone does not
# show it: a `TAG=` below the line using `${TAG}`, or an `export TAG=`, resolves to the old image or
# none. The check runs compose on a
# copy of compose.yml in an empty directory beside the rewritten env file as `.env`, with an empty
# shell environment, because that is the node: prod-sync sends compose.yml and the env file (as
# `.env`), nothing more, so a service's `env_file: .env` resolves and any other file does not.
# A compose.yml that `include:`s or `extends:` another file therefore refuses here (the node would
# resolve a stale copy of it, or fail); merge it into compose.yml. `docker compose config`'s merged
# output is not sent: it holds every relative path as an absolute path on THIS machine, and interpolated
# it carries the secrets and freezes TAG into compose.yml.
# Needs image-block >= v17.
prod-deploy: ## Deploy the RELEASED :$(VERSION) to prod: make check here, pin TAG, send compose + env + PROD_FILES, pull, create data dirs, recreate, wait, verify live
	@set -e; set -f; $(require_prod); $(require_prod_mounts); \
	$(require_prod_proof); \
	out=$$(docker manifest inspect $(call sq,$(PROD_IMAGE):$(VERSION)) 2>&1) || { \
	  echo "REFUSING: "$(call sq,$(PROD_IMAGE):$(VERSION))" is not published, or the registry cannot say (run make release first):"; \
	  printf '%s\n' "$$out" | sed 's/^/    /'; exit 1; }; \
	$(prod_revision_line); \
	$(prod_check_line); \
	pindir=$$(mktemp -d); cp compose.yml "$$pindir/compose.yml"; \
	$(call pin_env_tag,$(PROD_ENV_FILE),$(VERSION),$(foreach p,$(PROD_PROFILES),--profile $(p)),$(PROD_IMAGE),node); \
	rm -f "$$tmp"; rm -rf "$$pindir"; pindir=; \
	$(prod_was_line); \
	$(prod_sync_script); \
	{ echo $(call sq,$(PROD_COMPOSE) pull < /dev/null); printf '%s\n' $(call sq,$(prod_networks_line)); printf '%s\n' $(call sq,$(prod_data_dirs_line)); $(if $(strip $(PROD_MIGRATE)),printf '%s\n' $(call sq,$(prod_migrate_line)); )echo $(call sq,$(PROD_COMPOSE) up -d --wait --wait-timeout $(call sq,$(PROD_WAIT)) < /dev/null); printf '%s\n' $(call sq,$(prod_recreate_line)); echo $(call sq,$(PROD_COMPOSE) ps < /dev/null); echo '}'; } >> "$$S"; \
	echo "deploying "$(call sq,$(PROD_IMAGE):$(VERSION))" to "$(call sq,$(PROD_NODE):$(PROD_DIR)); \
	$(PROD_SSH) < "$$S" || { \
	  echo "FAIL  the deploy did not finish on the node. "$(call sq,$(PROD_ENV_FILE))" here is now pinned to TAG="$(call sq,$(VERSION))", and prod may not be: re-run make prod-deploy, or $$pv_back"; exit 1; }; \
	$(if $(strip $(PROD_CONTAINERS)),{ printf '%s\n' 'set -e' $(call sq,cd $(call sq,$(PROD_DIR))); echo "pc_rev=$$pv_head"; printf '%s\n' $(call sq,$(prod_containers_line)); } | $(PROD_SSH) || { echo "FAIL  DEPLOY NOT PROVED: a container of PROD_CONTAINERS is not this release and healthy (above)"; exit 1; }; )\
	[ -n $(call sq,$(strip $(PROD_URL))) ] || exit 0; \
	B=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$S" "$$B"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	code=$$(curl -sS --max-time 15 -o "$$B" -w '%{http_code}' $(call sq,$(PROD_URL)$(PROD_VERSION_PATH)) 2>/dev/null) || code=000; \
	if [ "$$code" = 200 ] && grep -qE $(call sq,"$(PROD_VERSION_KEY)"[[:space:]]*:[[:space:]]*"$(subst .,\.,$(VERSION))") "$$B"; then \
	  echo "PASS  "$(call sq,$(PROD_URL)$(PROD_VERSION_PATH))" serves "$(call sq,$(PROD_VERSION_KEY) $(VERSION)); \
	else \
	  echo "FAIL  DEPLOY NOT LIVE: "$(call sq,$(PROD_URL)$(PROD_VERSION_PATH))" answered $$code, and its "$(call sq,"$(PROD_VERSION_KEY)")" is not "$(call sq,"$(VERSION)")":"; \
	  head -c 400 "$$B" | sed 's/^/    /'; echo; exit 1; \
	fi

prod-ps: ## The prod stack's containers, on the node
	@set -e; set -f; $(require_prod); \
	printf '%s\n' 'set -e' $(call sq,cd $(call sq,$(PROD_DIR))) $(call sq,$(PROD_COMPOSE) ps < /dev/null) | $(PROD_SSH)

prod-logs: ## Follow the prod stack's logs, on the node (Ctrl-C stops)
	@set -e; set -f; $(require_prod); \
	printf '%s\n' 'set -e' $(call sq,cd $(call sq,$(PROD_DIR))) $(call sq,$(PROD_COMPOSE) logs -f --tail 100 < /dev/null) | $(PROD_SSH)

# prod-health judges what it prints, and a compose failure on the node (no compose.yml) FAILs it. The
# version curl alone proves little: a liveness endpoint answers 200 while the app's own HEALTHCHECK
# fails. Every
# container of the stack, stopped ones included (`ps -a`), must be running, and healthy where it
# declares a HEALTHCHECK; a declared one-shot (restart "no", the target of a service_completed_successfully
# dependency, read from the node's compose model as dev_up reads it) may instead have exited 0. A `compose
# run` container and an orphan (a service compose.yml no longer defines) are not the stack's, and are not
# judged. Every long-running service compose.yml defines (with PROD_PROFILES) must have as many
# containers as its `scale` / `deploy.replicas` (default 1; 0 is none); a one-shot's exited container may
# be pruned. A running container that has restarted since it was created crashed, and FAILs: a
# container the deploy did not recreate keeps its restart count, so recreate it, or it is reported. Every
# running container must then stay up PROD_SETTLE seconds with the same restart count and start time: a
# crash loop reads `running` between its restarts. A node that lists none, or whose
# compose fails, FAILs. A one-shot may also restart on-failure. The live site is
# still asked after a FAIL on the node, so both are reported. The node's step is one line of the
# script on stdin (the define below), like the deploy's.
define prod_health_model
m=$$($(PROD_COMPOSE) config < /dev/null) && svcs=$$($(PROD_COMPOSE) config --services < /dev/null) || { echo "FAIL  docker compose could not read the stack's model on the node (its error is above)"; exit 1; }; once=$$(printf '%s\n' "$$m" | awk '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { s = $$1; sub(/:$$/, "", s); S[s] = 1; dep = 0; next } /^    [^ ]/ { dep = ($$0 == "    depends_on:"); if ($$1 == "restart:") { r = $$2; gsub(/["\047]/, "", r); R[s] = r } next } dep && /^      [^ ]/ { d = $$1; sub(/:$$/, "", d); next } dep && $$0 == "        condition: service_completed_successfully" { T[d] = 1 } END { for (x in T) if ((x in S) && (!(x in R) || R[x] == "no" || R[x] ~ /^on-failure/)) print x }'); reps=$$(printf '%s\n' "$$m" | awk '/^[^ ]/ { top = $$0; next } top != "services:" { next } /^  [^ ]/ { s = $$1; sub(/:$$/, "", s); R[s] = 1; dp = 0; next } /^    [^ ]/ { dp = ($$0 == "    deploy:"); if ($$1 == "scale:") { v = $$2; gsub(/["\047]/, "", v); R[s] = v + 0 } next } dp && /^      replicas:/ { v = $$2; gsub(/["\047]/, "", v); R[s] = v + 0 } END { for (x in R) print x, R[x] }')
endef
define prod_health_line
ids=$$($(PROD_COMPOSE) ps -a -q < /dev/null) || { echo "FAIL  docker compose could not list the stack's containers on the node (its error is above)"; exit 1; }; bad=0; n=0; seen=; life=; for c in $$ids; do l=$$(docker inspect -f "{{.Name}} {{.State.Status}} {{with .State.Health}}{{.Status}}{{else}}no-healthcheck{{end}} {{.Config.Image}} {{.State.ExitCode}} {{index .Config.Labels \"com.docker.compose.service\"}} {{index .Config.Labels \"com.docker.compose.oneoff\"}}" "$$c" < /dev/null) || { echo "FAIL  docker could not inspect the container $$c"; bad=1; continue; }; set -- $$l; [ "$${7:-}" != True ] || continue; case " $$(echo $$svcs) " in *" $${6:-} "*) ;; *) echo "NOTE  $${1#/} is of service $${6:-?}, which compose.yml does not define (an orphan): not judged"; continue;; esac; n=$$((n + 1)); seen="$$seen $$6"; echo "$$1 $$2 $$3 $$4"; case " $$(echo $$once) " in *" $$6 "*) [ "$$2 $$5" != "exited 0" ] || continue;; esac; case "$$2 $$3" in "running healthy"|"running no-healthcheck") rs=$$(docker inspect -f '{{.RestartCount}}|{{.State.StartedAt}}' "$$c" < /dev/null) || rs=; if [ "$${rs%%|*}" != 0 ]; then echo "FAIL  $${1#/} restarted $${rs%%|*} times since it was created: it crashed (a container the deploy did not recreate keeps its count: recreate it)"; bad=1; else life="$$life $$c|$${1#/}|$$rs"; fi;; *) echo "FAIL  $${1#/} is $$2 $$3$$([ "$$2" != exited ] || echo " (exit code $$5)"): every prod container must be running, and healthy by its own HEALTHCHECK where it declares one (a declared one-shot: exited 0)"; bad=1;; esac; done; [ "$$n" -gt 0 ] || { echo "FAIL  the node runs no container of this stack"; exit 1; }
endef
define prod_health_count
for s in $$svcs; do case " $$(echo $$once) " in *" $$s "*) continue;; esac; want=$$(printf '%s\n' "$$reps" | awk -v s="$$s" '$$1 == s { print $$2 }'); want=$${want:-1}; got=$$(printf '%s\n' $$seen | grep -cx "$$s" || true); [ "$$got" != "$$want" ] || continue; bad=1; if [ "$$got" = 0 ]; then echo "FAIL  compose.yml defines the service $$s, and the node has no container of it: it was removed, or never started"; else echo "FAIL  compose.yml runs $$want container(s) of the service $$s, and the node has $$got"; fi; done
endef
define prod_health_settle
ps_s=$(call sq,$(PROD_SETTLE)); [ -z "$$life" ] || sleep "$$ps_s"; for e in $$life; do c=$${e%%|*}; r=$${e#*|}; nm=$${r%%|*}; was=$${r#*|}; now=$$(docker inspect -f '{{.RestartCount}}|{{.State.StartedAt}}|{{.State.Status}}' "$$c" < /dev/null) || now=; [ "$$now" = "$$was|running" ] || { echo "FAIL  $$nm did not stay up for $${ps_s}s (restart count and start $$was, then $${now:-gone}): it is crash-looping, or was restarted"; bad=1; }; done; exit "$$bad"
endef
prod-health: ## Each prod container's state and health (FAIL unless every one is running, and healthy where it has a check), then what the live site says it runs
	@set -e; set -f; $(require_prod); \
	rc=0; printf '%s\n' 'set -e' $(call sq,cd $(call sq,$(PROD_DIR))) \
	  $(call sq,$(prod_health_model)) $(call sq,$(prod_health_line)) $(call sq,$(prod_health_count)) $(call sq,$(prod_health_settle)) | $(PROD_SSH) || rc=1; \
	if [ -n $(call sq,$(PROD_URL)) ]; then B=$$(mktemp); trap 'trap "" HUP INT TERM; rm -f "$$B"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	  code=$$(curl -sS --max-time 15 -o "$$B" -w '%{http_code}' $(call sq,$(PROD_URL)$(PROD_VERSION_PATH)) 2>/dev/null) || code=000; \
	  head -c 400 "$$B"; echo; [ "$$code" = 200 ] || { echo "FAIL  "$(call sq,$(PROD_URL)$(PROD_VERSION_PATH))" answered $$code"; rc=1; }; fi; \
	exit "$$rc"

##@ Demo / quickstart (self-contained: collector + InfluxDB + Grafana)

demo-up: harness-build ## Bring up the demo stack — FAKE devices + auto-provisioned InfluxDB + Grafana
	$(DEMO_DC) up -d
	@echo "Grafana:  http://localhost:3000  (admin/admin)  — dashboards populate from fake devices"
	@echo "InfluxDB: http://localhost:8086"

demo-down: ## Stop the demo stack (keep data volumes)
	$(DEMO_DC) down

demo-clean: ## Stop the demo stack AND delete its data volumes
	$(DEMO_DC) down -v

demo-logs: ## Follow demo stack logs
	$(DEMO_DC) logs -f

demo-ps: ## Demo stack status
	$(DEMO_DC) ps

##@ Dependencies (poetry in docker — no host poetry required)

poetry-lock: ## Generate/refresh poetry.lock from pyproject.toml (docker, no install)
	$(POETRY_RUN) '$(POETRY_PIP) && /tmp/v/bin/poetry lock'

poetry-update: ## Update deps to latest allowed + rewrite poetry.lock (docker)
	$(POETRY_RUN) '$(POETRY_PIP) && /tmp/v/bin/poetry update --lock'

poetry-install: ## Verify deps resolve + install cleanly from poetry.lock (docker, throwaway venv)
	$(POETRY_RUN) '$(POETRY_PIP) && /tmp/v/bin/poetry install --no-root --only main'

##@ Quality (lint · types · tests · secrets)

# luxarch:guard-version-check asset v2 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit guard-version-check`.
# FATAL currency check, the first step of `make check`: fails when any guard pin is behind the
# guard's published latest, so no agent works off a stale guard. `make guard-upgrade` clears it.
# Every guard it runs goes through the guard-run block's `$(GUARD_RUN)` (`luxarch --emit guard-run`,
# pasted above it), so each run is capped and labelled.
# Latest is the registry's `:latest`, pulled first (a cached `:latest` may be behind, so a failed
# pull fails the check), or with REGISTRY empty (guards loaded from the release tarball) the highest
# released `<guard>:X.Y.Z` on this machine. A guard whose latest cannot be read fails the check, as
# does a missing pin. The pin and latest are compared as versions (0.10.0 is above 0.9.0), never
# only for a difference: a pin newer than the latest this machine can see, or one that is not a
# released X.Y.Z (a pre-release, a moving tag), fails the check as currency NOT established, never
# as a pin to move back. A guard's own repo builds that guard from its source and holds no pin for
# it: where a VERSION file sits beside a pyproject.toml whose [project] name is a guard's and that
# guard has no pin, it is skipped with one line saying so.
# In the land queue's own worktree the queue keeps a record of the run (`luxarch-land-guards`, in that
# worktree's git directory): the first check of a run writes each latest it reads there, and every later
# one, the gate's included, compares with that, so a guard published while the run goes on fails the
# next run, never this one after an hour of work. A pin above the recorded latest (the base took a
# newer bump while the run went on) is compared with the published one, read again. The record opens
# with the queue's process id, and counts only in that worktree and while that process runs.
guard-version-check:  ## FATAL: fail if any guard pin is behind the published latest
	@rc=0; self=; run=$$(git rev-parse --absolute-git-dir 2>/dev/null)/luxarch-land-guards; case "$$run" in */worktrees/land-queue/*|*/worktrees/land-queue[0-9]/*) ;; *) run=;; esac; \
	if [ -n "$$run" ]; then qpid=$$(sed -n '1s/^queue \([0-9][0-9]*\)$$/\1/p' "$$run" 2>/dev/null); if [ -z "$$qpid" ] || ! kill -0 "$$qpid" 2>/dev/null; then run=; fi; fi; \
	if [ -f VERSION ] && [ -f pyproject.toml ]; then self=$$(sed -n -E '/^\[project\][[:space:]]*$$/,/^\[/s/^name[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' pyproject.toml); fi; \
	for g in luxarch luxlint luxaudit; do \
	  pin=$$(case $$g in luxarch) echo $(LUXARCH_VERSION);; luxlint) echo $(LUXLINT_VERSION);; luxaudit) echo $(LUXAUDIT_VERSION);; esac); \
	  if [ -z "$$pin" ] && [ -n "$$self" ] && [ "$$g" = "$$self" ]; then echo "$$g: this repo builds $$g from its own source (VERSION, pyproject.toml [project] name), so it holds no pin for it — skipped"; continue; fi; \
	  if [ -z "$$pin" ]; then printf '✗ %s: no pin in this makefile, so currency is NOT established\n' "$$g"; rc=1; continue; fi; \
	  ref="$(REGISTRY)/luxardolabs/$$g"; latest=; [ -z "$$run" ] || latest=$$(awk -v r="$$ref" '$$1 == r { v = $$2 } END { print v }' "$$run"); \
	  if [ -n "$$latest" ] && [ "$$latest" != "$$pin" ] && [ "$$(printf '%s\n%s\n' "$$pin" "$$latest" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" = "$$pin" ]; then latest=; fi; kept=$$latest; \
	  if [ -n "$$latest" ]; then printf '%s: compared with %s, its latest when this land queue run started\n' "$$g" "$$latest"; \
	  elif [ -n "$(REGISTRY)" ]; then \
	    if docker pull -q $(REGISTRY)/luxardolabs/$$g:latest >/dev/null 2>&1; then latest=$$($(GUARD_RUN) $(REGISTRY)/luxardolabs/$$g:latest --version 2>/dev/null | awk '{print $$2}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$$'); \
	    else printf '✗ %s: could not pull its latest, and a copy cached here may be behind, so currency is NOT established\n' "$$g"; rc=1; continue; fi; \
	  else \
	    latest=$$(docker images --format '{{.Tag}}' $$g 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$$' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1); \
	  fi; \
	  if [ -n "$$run" ] && [ -n "$$latest" ] && [ -z "$$kept" ]; then printf '%s %s\n' "$$ref" "$$latest" >> "$$run"; fi; \
	  if [ -z "$$latest" ]; then \
	    printf '✗ %s: could not read its latest, so currency is NOT established\n' "$$g"; rc=1; \
	  elif [ "$$latest" = "$$pin" ]; then :; \
	  elif ! printf '%s\n' "$$pin" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then \
	    printf '✗ %s pinned %s, which is not a released X.Y.Z, so it cannot be compared with latest %s: currency is NOT established\n' "$$g" "$$pin" "$$latest"; rc=1; \
	  elif [ "$$(printf '%s\n%s\n' "$$pin" "$$latest" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" != "$$latest" ]; then \
	    printf '✗ %s pinned %s, newer than the latest this machine can see (%s), so currency is NOT established. Keep the pin: load the newer release here (the guards bundle, or the registry), then re-run\n' "$$g" "$$pin" "$$latest"; rc=1; \
	  else \
	    printf '✗ %s pinned %s, latest %s — behind. Preview: --new-rules --since %s; then make guard-upgrade\n' "$$g" "$$pin" "$$latest" "$$pin"; rc=1; \
	  fi; done; exit $$rc

# luxarch:guard-upgrade asset v9 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit guard-upgrade`.
# Bumps each guard pin to its latest release and prints the rules the new luxarch adds (`--new-rules`).
# Every guard it runs goes through the guard-run block's `$(GUARD_RUN)` (`luxarch --emit guard-run`,
# pasted above it), so each run is capped and labelled, and the preview mounts `$(CURDIR)`, this
# makefile's directory, whatever directory `make -C` ran from.
# Latest is the registry's `:latest`, or with REGISTRY empty (guards loaded from the release tarball)
# the highest released `<guard>:X.Y.Z` on this machine, never `:local`. The pin is rewritten with `sed`
# into a temporary file beside the Makefile (its mode copied first), renamed over it (`mv`, one atomic
# step: a failed write leaves the Makefile as it was), then read back: the same on macOS and Linux.
# A guard whose latest cannot be read, or whose `:latest` could not be pulled (a copy cached here may
# be behind), is named and fails the run: "all pins already at latest" is printed only when every
# guard was read. A pin only ever moves up. The pin and latest are compared as versions (0.10.0 is
# above 0.9.0); a pin newer than the latest this machine can see, or one that is not a released
# X.Y.Z (a pre-release, a moving tag), is left as it is, named, and fails the run. A guard's own
# repo builds that guard from its source and holds no pin for it: where a VERSION file sits beside a
# pyproject.toml whose [project] name is a guard's and that guard has no pin, it is skipped with one
# line saying so; a pin it does hold is bumped as anywhere. Anywhere else a missing pin fails the
# run.
guard-upgrade:  ## Bump every guard pin to the published latest (prints what newly bites)
	@unread=; checked=; bumped=; self=; \
	if [ -f VERSION ] && [ -f pyproject.toml ]; then self=$$(sed -n -E '/^\[project\][[:space:]]*$$/,/^\[/s/^name[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' pyproject.toml); fi; \
	for g in luxarch luxlint luxaudit; do \
	  var=$$(echo $$g | tr a-z A-Z)_VERSION; \
	  old=$$(sed -n -E "s/^$$var[[:space:]]*:=[[:space:]]*([^[:space:]#]*).*/\\1/p" Makefile); \
	  if [ -z "$$old" ] && [ -n "$$self" ] && [ "$$g" = "$$self" ]; then echo "$$g: this repo builds $$g from its own source (VERSION, pyproject.toml [project] name), so it holds no pin for it — skipped"; continue; fi; \
	  if [ -n "$(REGISTRY)" ]; then \
	    img=$(REGISTRY)/luxardolabs/$$g; src="$$img:latest"; \
	    if docker pull -q $$img:latest >/dev/null 2>&1; then latest=$$($(GUARD_RUN) $$img:latest --version 2>/dev/null | awk '{print $$2}' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$$'); \
	    else latest=; src="$$img:latest (the pull failed, and a copy cached here may be behind)"; fi; \
	  else \
	    img=$$g; src="a released $$g:X.Y.Z image on this machine (REGISTRY is empty)"; \
	    latest=$$(docker images --format '{{.Tag}}' $$g 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$$' | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1); \
	  fi; \
	  if [ -z "$$old" ]; then echo "!! no $$var pin found in Makefile — NOT bumped"; unread="$$unread $$g"; continue; fi; \
	  if [ -z "$$latest" ]; then echo "!! could not read $$src — $$var left at $$old"; unread="$$unread $$g"; continue; fi; \
	  checked=1; \
	  if [ "$$old" = "$$latest" ]; then continue; fi; \
	  if ! printf '%s\n' "$$old" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$$'; then echo "!! $$var is $$old, not a released X.Y.Z, so it cannot be compared with latest $$latest — left as it is"; unread="$$unread $$g"; continue; fi; \
	  if [ "$$(printf '%s\n%s\n' "$$old" "$$latest" | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1)" != "$$latest" ]; then echo "!! $$var is $$old, newer than $$latest, the latest from $$src — left at $$old"; unread="$$unread $$g"; continue; fi; \
	  tmp=$$(mktemp ./.guard-upgrade.XXXXXX) && cp -p Makefile "$$tmp" && sed -E "s|^($$var[[:space:]]*:=[[:space:]]*).*|\\1$$latest|" Makefile > "$$tmp" && mv -f "$$tmp" Makefile; rc=$$?; \
	  if [ "$$rc" != 0 ]; then rm -f "$$tmp"; echo "!! could not rewrite Makefile (it is unchanged) — $$var NOT bumped"; exit 1; fi; \
	  new=$$(sed -n -E "s/^$$var[[:space:]]*:=[[:space:]]*([^[:space:]#]*).*/\\1/p" Makefile); \
	  if [ "$$new" != "$$latest" ]; then echo "!! $$var did NOT change (still $$new)"; exit 1; fi; \
	  echo "$$var $$old -> $$latest"; bumped=1; \
	  [ "$$g" = luxarch ] && $(GUARD_RUN) $$img:$$latest --new-rules --since $$old || true; \
	done; \
	if [ -n "$$bumped" ]; then echo "pins bumped — re-run make check"; fi; \
	if [ -z "$$checked" ]; then echo "!! could not read any guard's latest (the registry, or with REGISTRY empty this machine's released images) — NO pin was checked; currency NOT established"; exit 1; fi; \
	if [ -n "$$unread" ]; then echo "!! NOT checked:$$unread (no pin, its latest could not be read, or the pin is not one latest can replace) — currency NOT established"; exit 1; fi; \
	if [ -z "$$bumped" ]; then echo "all pins already at latest"; fi

lint: ## luxlint — ruff/format/docs/secret checks (canonical config, mount-only)
	@if [ -z "$(LUXLINT_REGISTRY)" ]; then \
	  echo "luxlint: LUXLINT_REGISTRY unset (see Makefile.local.example) — skipping"; \
	else $(GUARD_RUN) $(LUXLINT_IMAGE); fi

# mypy runs MOUNT-ONLY inside the luxlint image, exactly like ruff — the repo installs
# nothing. The old in-repo tail (a bare python:3.14-slim + pip install mypy) ran WITHOUT the
# app's deps, so every py.typed library degraded to Any and `strict` checked almost nothing:
# a hollow-green type checker. luxlint bakes the fleet's typed dependency union
# (standards/mypy-libs.txt), so imports resolve and the check is real. If a red concentrates
# on one import of a TYPED lib, that lib is missing from the baked set — ESCALATE to luxlint
# to add it; never add a local mypy config or a # type: ignore. See luxlint 0.24.0 ONBOARDING.
mypy: ## mypy (fleet typed deps baked, mount-only)
	@if [ -z "$(LUXLINT_REGISTRY)" ]; then \
	  echo "luxlint: LUXLINT_REGISTRY unset (see Makefile.local.example) — skipping"; \
	else $(GUARD_RUN) $(LUXLINT_IMAGE) --mypy; fi

# THE canonical fixer — `luxlint --format` (the only luxlint mode that writes). It applies
# the autofix + formatter legs with the SAME config the checker reads, and formats Markdown
# through the image's mdformat + mdformat-gfm, so fixer and checker can never diverge.
# Do NOT hand-roll this. The previous recipe pip-installed the formatter UNPINNED into a
# throwaway venv, so it could drift from the pinned checker's version; and invoking the
# host tool directly applies its DEFAULT width to a repo that deliberately carries no local
# config, which rewrote ~1000 files wrong in one fleet repo. A bare `mdformat` without the
# GFM plugin also COLLAPSES tables. See luxlint 0.11.0 / 0.12.0 and luxarch 0.21.3.
# (Wording note: this comment avoids the literal two-word formatter invocation on purpose —
# onboard-check greps the whole Makefile for it and cannot mask comments, so prose
# describing the standard would otherwise fail the probe forever. See luxarch 0.21.9,
# which hit exactly this self-match in its own recipe.)
format: ## Auto-fix + format Python and Markdown via the canonical luxlint fixer (writes back)
	@if [ -z "$(LUXLINT_REGISTRY)" ]; then \
	  echo "luxlint: LUXLINT_REGISTRY unset (see Makefile.local.example) — skipping"; \
	else $(GUARD_RUN) --user $(REPO_UID):$(REPO_GID) -e HOME=/tmp $(LUXLINT_IMAGE) --format; fi

# Test-block settings: the suite writes to a REAL InfluxDB (compose profile `test`), the one
# backing service the deployed stack runs (repo.test_stack_parity). conftest.py only fills
# Config defaults, so these reach the code under test.
TEST_SERVICES := kasa_test_influxdb
TEST_ENV := -e KASA_COLLECTOR_INFLUXDB_URL=http://kasa_test_influxdb:8086 \
            -e KASA_COLLECTOR_INFLUXDB_TOKEN=kasa-test-token \
            -e KASA_COLLECTOR_INFLUXDB_ORG=kasa -e KASA_COLLECTOR_INFLUXDB_BUCKET=kasa

# luxarch:test-block asset v25 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit test-block`.
# ── Test: THE suite, in the test image, against an isolated stack of real services ───────────────
# Emitted by `luxarch --emit test-block`; paste below the build core (`luxarch --emit build-core`:
# it builds with the core's `img_*` helpers and TEST_IMAGE, and the repo's BUILD_ARGS, and quotes every
# value it splices with the core's `sq` / `sqw`), and below the image block when the repo has one. The
# image block is optional: a repo whose images are built elsewhere carries no deploy lane that could
# not run there. Enforced by `repo.test_block_wired`.
# Settings are `?=` defaults: set them above this block. What the suite can see, and what only
# `make smoke` sees: --doc FLEET-MAKEFILE-STANDARD §1.
#
# Left to each repo, `make test` comes out four ways in four repos (a lint image with
# the source mounted, the dev image with pytest pip-installed at run time, a repo script, a test
# image), each with its own readiness loop and coverage wiring, and a coverage pipe under make's
# /bin/sh that hides pytest's failure. This is the documented practice of the tools instead:
#   - ISOLATED STACK (Docker Compose): the backing services run in a compose project of their own,
#     one per run (`-p`), so parallel runs never collide, the suite cannot reach the dev database or
#     cache at all (it is on another network), and teardown (`down --volumes --remove-orphans`)
#     removes exactly this run's containers and data, pass or fail, never the dev stack.
#   - NO INTERNET, NO HOST: the suite runs on a network of the run's own, `<project>-suite`,
#     created `--internal` (no route out of the docker host) with the bridge's IPv4 address inhibited
#     (`com.docker.network.bridge.inhibit_ipv4`), so the docker host has no address on it either:
#     `--internal` alone leaves the host on the gateway address, where a test reaches every port the
#     host listens on (measured: its sshd). Each container of the run's compose project joins it under its
#     service name, so the suite reaches its services, and only them: a test that loads a page cannot
#     call a real third-party API, and its result never depends on one. Neither the compose
#     project's network nor docker's default bridge would do: both have egress. There is no egress opt-in yet: a suite that needs the internet fails.
#     The FAIL line gives the suite's exit code and notes the network has no internet, as where the
#     suite ran, never as the cause of every failure. TEST_ENV is the suite's environment and nothing else: `-e NAME=value`,
#     `--env NAME=value` and `--env-file <file>` (or their `=` forms); any other word is refused,
#     since a docker option could join another network or reach the host. A bare `-e NAME` (which
#     copies NAME from the caller's environment) is refused, and so is an `--env-file` holding a
#     `$`, or outside the checkout: the suite gets only values this repository holds.
#   - READINESS from each service's own compose healthcheck (`up --wait`), not a sleep or a loop:
#     the service declares when it is ready. For Postgres, probe over TCP with the real role
#     (`pg_isready -h 127.0.0.1 -U <user> -d <db>`); over the socket it answers while initdb's
#     temporary server is still up. `repo.test_stack_parity` checks these are the services prod runs.
#   - THE TEST SERVER IS MARKED. Once its services are healthy, the run creates the role
#     `luxarch_test_server_<run token>` (NOLOGIN) on each of TEST_SERVICES running a Postgres server
#     (a container with no shell is skipped), from inside that server's own container (`compose
#     exec`, psql over the server's own socket as $POSTGRES_USER, with $POSTGRES_PASSWORD, the
#     container's PG* client settings dropped; only where the server's postmaster.pid names a
#     postgres process of that container, and refused unless the server psql reaches holds that
#     same postmaster.pid), and hands the token to the suite as LUXARCH_TEST_RUN. It refuses, and
#     fails the run, to mark a server whose data or socket directory (as written, and as the
#     container resolves it) is a mount that is not the run's own (a bind mount; a volume with
#     another driver, or driver options such as a bind `device`; a volume that is neither this
#     compose project's nor an anonymous one no other container uses), or whose pid namespace is
#     shared: that server's data outlives
#     the run, or is another server's. The test-db-bound block asks every Postgres connection for
#     that role before it lets anything through: TEST_DATABASE_URL's text does not say where the
#     driver lands (a query `host`, a `hostaddr`, PGHOSTADDR or a service file send it elsewhere),
#     production never has the role, and another run's server, or a marker left on storage that
#     outlived its run, has another name. A service running Postgres that cannot be marked fails
#     the run.
#   - THE TEST-DB-BOUND PLUGIN runs in every process of the run. When TEST_WORKDIR holds the package
#     `luxarch_test_db/` (the test-db-bound block's, `luxarch --emit test-db-bound --update
#     conftest.py`), the suite's run loads it with `-p luxarch_test_db.identity -p
#     luxarch_test_db.bound` (LUXARCH_TEST_DB_SCOPE=suite), and the migration tests' run with `-p
#     luxarch_test_db.identity` (LUXARCH_TEST_DB_SCOPE=server: any database, on a server this run
#     marked). Both put `luxarch_test_db/children` first on PYTHONPATH, before the image's own
#     value: its `sitecustomize` installs the identity check in every Python process the run starts
#     (a spawn or forkserver child, an alembic subprocess, an xdist worker), and no bytecode is read
#     from the checkout (PYTHONPYCACHEPREFIX): a committed `.pyc` would stand in for its source. PYTEST_ARGS holding
#     `--noconftest`, `--confcutdir`, a `@file` of arguments, or a `luxarch_test_db` plugin name is
#     refused: each would run the suite without the block's conftest or its plugin.
#   - Ctrl-C (or a SIGTERM) stops the suite, in any step. `--init`'s tini forwards a signal to
#     its own child only, which is the `sh` running pytest, so without more a 60-second suite runs
#     to its end after Ctrl-C (measured: 58s). `TINI_KILL_PROCESS_GROUP=1` makes tini signal the whole group. Each
#     docker step runs in the background while the shell waits on it, so the trap runs at once: it
#     records the signal, sends SIGTERM to the step's whole process tree, and the run exits 130
#     (INT) or 143 (TERM) with no later suite started; a SIGTERM sent to make alone reaches the suite
#     the same way. A suite that exits 128+ by itself is a failed suite, not a stopped run, and its
#     FAIL line names the signal that killed it (exit 137 is a SIGKILL, often out of memory). A shell
#     started with SIGINT ignored (`make test &` from a script, `nohup`) cannot see a Ctrl-C at all:
#     stop such a run with SIGTERM.
#   - LEFTOVERS: every image and container a run makes is labelled `luxarch.test-block=1` with its
#     run token, its shell's PID and PID namespace, this host's machine id and boot id, and this
#     checkout's path. `make test` first runs `make test-reap`, which removes only what proves it is
#     this checkout's, on this host, from this PID namespace, and from a run whose shell is gone;
#     anything else is listed and left alone (`make test-reap FORCE=1` also removes this checkout's
#     leftovers that cannot be proved dead, never a run proved alive). Teardown is retried until no network or volume of the run's project
#     remains, the image goes only then, and a stack that will not come down fails the suite.
#   - THE SERVICES' LOGS OF A FAILED SUITE. When the suite fails, its services do not start, or the run
#     is stopped, the last 2000 lines of each test service's log go to one file before the stack comes
#     down, and its path is printed under the FAIL line: why a database ended a connection is said
#     nowhere else. A suite that passed leaves none. THE FILE MAY HOLD SECRETS AND TEST ROWS, and is
#     readable by this user alone: do not paste it or attach it. It is `luxarch-test-log.<random>` in
#     $TMPDIR/luxarch-test-logs-<uid> (/tmp), outside every checkout, one file to a suite, so runs side by
#     side never share one. The run makes that folder for this user alone (700); one that is a link,
#     another account's or open to others keeps no logs, and the run says so and touches nothing in it. So
#     does a $TMPDIR where another account can put its own in the folder's place: it is this user's or
#     root's, and sticky (as /tmp is) or closed to other writers.
#     A file is 4 MiB at most; a failed run keeps the newest 50 and none older than a week. Collecting
#     never changes the run's exit, and the clean-up waits 20 seconds for it at the longest. A value the
#     services or TEST_ENV were given under a secret's name (a password, token or key), or as a URL's
#     login, is masked where it appears as written; anything else a service logs stays. On another
#     machine (ELSEWHERE) the runner brings the file back to the same folder here and prints its path.
#   - THE TEST IMAGE built from this source, the image's `test` stage (its `--with dev` stage), once
#     PER RUN under a tag of the run's own: `<TEST_IMAGE>-<run token>`, removed when the run
#     ends. Under a shared `<repo>:test`, another checkout of the same repo building it between
#     this run's build and its `docker run` would run this suite in THAT tree's image (measured). The fleet's
#     pytest config (`luxlint --emit-config pytest`: -ra, strict markers and config, warnings are
#     errors). A public repo commits it as `test-suite.pytest.ini` beside this makefile: a clone that
#     cannot pull the luxlint image runs `make test-one` and `make test-fast` by that copy, and `make
#     test` runs its tests and fails for want of the coverage ratchet. Where the image is there, the
#     run refuses a copy that differs from what it emits. The source is mounted read-only and pytest writes no cache into it.
#   - THE RUN'S FILES stay private: the run's directory keeps mktemp's 700, so no other local
#     user can reach the config pytest loads (a config can load plugins, in a container holding the
#     repo and the suite's credentials). Inside it, `cfg/` is 711 and each suite's `out-<suite>/` is
#     733: the image's non-root user, whatever its uid, can open the config by name and write its
#     coverage data, and nothing more. Measured: the container reaches a bind mount without the host
#     path above it, and a narrower out dir (711, 730, 755) fails coverage's write.
#   - COVERAGE with coverage.py itself, not pytest-cov: `coverage run --branch --parallel-mode` under
#     the sysmon core (fast branch coverage on Python 3.14), the repo's own coverage config read as
#     coverage reads it. On workers the block's plugin `luxarch_cov_worker` (written into the
#     run's cfg/py/, loaded with `-p`) starts coverage.py in each worker as pytest imports it, before any
#     conftest, with the same settings; each process writes a data file of its own, and `coverage
#     combine` makes them one figure for the whole run. Then `coverage report --precision=2` and
#     `coverage json` judged by `luxlint --coverage-ratchet` against the floor, `[test].coverage_min`
#     (it only ratchets up). The report has two decimals and the ratchet reads the json's exact totals: at
#     coverage's default of none, a true 89.5-89.99% prints as `90%`, over a floor of 90, and any printed
#     figure can round up onto it. A listed suite's floor file must set `coverage_min` (a ratchet
#     that runs OFF fails that suite). `coverage` belongs in the dev dependency group.
#   - WORKERS: the main run is spread over pytest-xdist workers, as many as the suite container's
#     own caps allow: its CPUs (the cgroup's CPU quota when it has one, `HEAVY_CPUS`; never the host's
#     core count, which `-n auto` reads), and one worker per TEST_WORKER_MIB (800) of its memory cap (`HEAVY_MEMORY`;
#     a worker the cap's OOM killer takes fails its test). It prints the count and what set it. Each
#     worker has a database of its own (`<db>_gw0`, ..., the test-db-bound block's) and a Redis
#     database of its own: the block's plugin `luxarch_worker_redis` moves every setting of
#     TEST_ENV that is a Redis URL to the worker's own database number before any conftest or app code
#     is imported, and the count never passes the databases the test Redis has (16, unless its compose
#     service starts with `--databases <n>`). A `make test-one` run (`test-affected` runs through it)
#     starts at most one worker per test file FILES selects (a directory: the test files in it). The migration tests' run stays one process.
#     `TEST_WORKERS` (`<suite>_TEST_WORKERS`) stays `auto`: `repo.test_suite_parallel` reds any other
#     value, and `luxarch --playbook test-isolation`, "Parallel runs", has the remedy for each
#     reason a suite was held to one process. pytest-xdist belongs in the dev dependency group beside
#     coverage: a run on workers without it fails, saying so. Worker options in PYTEST_ARGS (`-n auto`, `--numprocesses`,
#     `--maxprocesses`) are the block's: they are dropped, saying so, and PYTEST_ARGS holding nothing
#     else is the whole suite (`make test PYTEST_ARGS='-n auto'` judges the floor and runs the
#     migration tests).
#   - ELSEWHERE: where this host has a runner (`.luxarch-remote/remote_run.py` in the directory that
#     holds the repositories), the whole suite, and `make test-one` with TEST_REMOTE_FILES files or more,
#     run on a server of our own or a machine rented for the run. With TEST_OURS_FILES or more it runs on
#     a server of our own that has a free place, and with none free it runs here. The checkout's files go
#     there as they are, uncommitted ones too and none that git ignores, with each private image the test services name, and this recipe runs
#     there unchanged. Its exit 0 or 2 is the verdict. Exit 75 means nothing is known (no machine to be had,
#     the month's hours used, a lost connection, a test image that did not build there or services that
#     did not start), 1 a runner that broke, and the suite runs here. A host
#     with no runner runs it here, as do `make test-fast`, PYTEST_ARGS of your own and a TEST_SUITES given
#     for one run. The runner asks make on both sides what it would run: a registry, directory, host,
#     domain, port or tag of a makefile git ignores goes by value, and any other difference (a setting
#     given for one run, another goal, a file git does not hold) runs here, saying which.
#   - SERVICE MEMORY: the test services (TEST_SERVICES and each service compose starts for them)
#     and the suite share the run's HEAVY_MEMORY. The services take half of it, evenly, with no
#     flat ceiling (a suite's database grows with the suite): they are created first
#     (`compose create`), each capped with `docker update` (memory and swap) before it starts, and a
#     service whose own `mem_limit` is smaller keeps it; a service docker cannot cap fails the run.
#     The suite container and the ratchet's luxlint run get the rest; the `--emit-config pytest` run,
#     alone, the whole cap. The caps go on the created containers, not in a compose override file:
#     `-f` switches off compose's own file lookup (`compose.override.yaml`, a parent directory's
#     file), so the stack would read other files. The services run outside the fleet-ci slice
#     (`docker update` cannot move a container), each under its own cap.
#   - TEST_ENV is words, each passed to docker as it is (quoted with `sqw`): a word that holds a
#     quote, a `$`, a backslash or a backtick means only itself, never what a shell would make of it (`-e X="quoted"` sets X to
#     `"quoted"` with the quotes, `-e H=$$HOME` sets H to `$HOME`, not the host's home, and
#     `-e 'J={"a": 1}'` does not parse). `repo.test_block_wired` reds such a word: put that variable
#     in an `--env-file` that git tracks (`TEST_ENV := --env-file test-suite.env`: the fleet's
#     `.env.*` ignore patterns would keep `.env.test-suite` out of every clone).
#   - BOTH EXIT CODES reach make: pytest's and the ratchet's. No pipe carries either. The ratchet
#     reads coverage's own report file, never the suite's output (a printed `TOTAL … 100%` or
#     pytest's `[100%]` would otherwise pass for a measurement), and a report that measured nothing
#     fails.
#   - EVERY COLLECTED TEST REPORTS, in every run: pytest-xdist exits 0 over a test whose report a
#     worker could not send (INTERNALERROR, a lone surrogate in a log line), failing or not. The
#     plugin `luxarch_test_map` names each such test, and the run fails.
#   - SEVERAL SUITES, for a monorepo whose apps cannot share one pytest run (each its own
#     package root, dependency lock and image): `TEST_SUITES := backend agent` runs each in turn, in
#     its own image, stack and coverage floor, and `make test` fails when any one fails (all of them
#     run, so you see every failure). Empty, the default, is the one suite, exactly as before.
#   - THE ENV FILE compose interpolates with is one every checkout has: TEST_ENV_FILE defaults to
#     `test-suite.env`, then `.env.example`, both committed. Not `.env.test` or
#     `.env.dev`, which the fleet's `.env.*` pattern ignores: the main checkout would use its own while
#     an issue worktree or a fresh clone fell back to `.env.example`, silently, and its suite died on
#     compose interpolation. A TEST_ENV_FILE that does
#     not exist refuses, naming it; `repo.test_block_wired` reds one git does not track.
#     Empty (neither file exists), compose gets `--env-file /dev/null`: its implicit `.env` is a
#     file one checkout has and another does not.
#   - MIGRATION TESTS run as a second pytest run of the same suite, in the same container, image,
#     stack and coverage. A migration test builds a database of its own at an older revision
#     (`CREATE DATABASE` through the server's maintenance database, `alembic upgrade <parent>`, seed,
#     upgrade) and runs what a migration really runs, `CREATE INDEX CONCURRENTLY` among it: the
#     test-db-bound block refuses both, by design, so these tests cannot run under it. TEST_MIGRATIONS
#     names their directory (`tests/migrations`, its last part `migrations`): the main run ignores it
#     (`--ignore`), and it runs alone with `--confcutdir` set to it, so no conftest above it, the
#     block's included, is loaded; its own conftest.py builds and drops its databases. The
#     test-db-bound plugin's identity check still runs there (above). A one-off
#     PYTEST_ARGS narrows the main run only: a path in it would otherwise run outside the block. Coverage
#     combines both runs, and `make test` fails when either fails. Layout: `luxarch --playbook
#     test-isolation`, "Migration tests".
#   - A NARROWED RUN, `make test-fast PYTEST_ARGS='tests/test_orders.py -k refund'`, is `make test`
#     with the same isolation (its own image tag, compose project, labels and reaping, so concurrent
#     checkouts and agents never share a stack or an image) and no coverage verdict: the ratchet
#     judges the whole floor, so a narrowed run would always fail it, and the migration tests' own
#     run is skipped. Only `make test` judges the floor; the check gate runs it. The recipe reads
#     the goals make sets from its own command line (MAKECMDGOALS at origin `default`), inline, with
#     no variable of its own: a makefile, environment, target- or pattern-specific value, or a
#     MAKEOVERRIDES word handed to a sub-make keeps the ratchet on, and `make test test-fast` runs it.
#   - ONE TEST FILE, `make test-one FILES='tests/test_adversarial_x.py [more]'`, is that narrowed
#     run with exactly those pytest files or node ids (`tests/test_x.py::test_y`) as its arguments,
#     and any one-off PYTEST_ARGS after them: the suite's test image, the same network, services,
#     overlay, caps and isolation, a compose project of its own, no coverage verdict and no migration
#     tests' run. It is how an adversarial attacker runs the test it wrote: the block builds the image
#     and the stack, so the attacker builds no image, writes no harness and reads no compose file. It
#     refuses (exit 2), before anything runs, an empty FILES, and a word that is an option, absolute,
#     holds `..`, a symlink or a character outside `A-Za-z0-9._/:[]-`, or is not a file or directory
#     of this checkout (read from the suite's TEST_WORKDIR, symlinks resolved). With TEST_SUITES it
#     runs one suite, `SUITE=<name>` (default the first), and refuses a name the list does not hold.
#   - THE [shared] OVERLAY. A repo declaring `[shared]` keeps 0-byte placeholders in each app
#     that the real shared code is mounted over; the suite runs from the read-only `/repo` mount, so
#     it imports the placeholders unless the overlay is mounted there too. TEST_MOUNTS
#     (`<suite>_TEST_MOUNTS`) is that overlay: `-v <host path>:<path under /repo/<workdir>>[:ro]`
#     pairs, which luxlint emits as `$(call shared_overlay,/repo/<workdir>/app)` (`luxlint
#     --emit-shared-overlay`). The overlaid code is another package's, so it counts in ONE ratchet:
#     every suite leaves its overlay out of its coverage (`coverage run --omit`), except the suite
#     holding the shared tests, which sets `<suite>_TEST_OVERLAY_COV := 1` and measures it. Its
#     mounts land under a package its TEST_COV names (a directory under the workdir, or a package
#     name such as `mypkg` in a src layout). Coverage walks a package only through directories
#     holding an `__init__.py`, so every directory from that package down to the mount, and every
#     directory of the host path that holds code, holds one, and the host path exists. A mount
#     replaces a PLACEHOLDER only: a 0-byte file, or a package holding an empty `__init__.py` and
#     no other .py or .pyw, never a symlink. A mount over code with content would hide that code
#     from the suite's coverage. The run refuses an overlay no suite measures, and one two suites measure
#     (host paths compared as the files they are). It also refuses a pair outside that shape, a
#     path holding anything but letters, digits and `._/@+-` or a `..` part (make resolves
#     `link/..` after the symlink, docker as text), and a placeholder this checkout lacks (docker
#     cannot make a mount point inside the read-only mount). Both paths are read as docker reads
#     them: repeated slashes, `.` parts and a trailing slash dropped (luxlint's map writes
#     `$(SHARED_HOST)/.` when the whole shared directory is the overlay). Make compares the host paths on this machine, so
#     a DOCKER_HOST on another machine is outside what the run can check.
#   - THE TEST MAP. A full `make test` (never `test-fast` or `test-one`) records which test file
#     starts code in each file of the checkout: the block's plugin `luxarch_test_map` (written into the
#     run's cfg/py/, loaded with `-p` in the controller, each worker and the migration tests' run) is a
#     sys.monitoring tool of its own beside coverage.py's sysmon core, which it leaves as it is (the same
#     settings, the same figure). It records each function's first start in each test (PY_START, then
#     DISABLE, re-armed with restart_events() as each test starts), so it costs about a call per
#     function per test. After the suite each suite writes its map in its container (each file a test
#     started code in, from the checkout's root, with those test files, through TEST_WORKDIR), and when
#     every suite passed on a checkout `git status` shows clean, at the commit it started on, the
#     suites' maps are written as one to `<git common dir>/luxarch-test-map.json`, shared by every
#     worktree. A red run, a dirty tree, a moved HEAD or a process with no free tool id writes none; the
#     last map stands. The map holds each test's time too, and the next full run hands the tests nobody
#     has timed, then those of 5 s and more, longest first, to its workers before the rest.
#   - THE CHANGE'S TESTS, `make test-affected`: the land gate's test leg (the check gate's
#     `make land-gate`). The block's selector (Python, stdlib only, run with this machine's python3)
#     reads the change, `git diff` to HEAD from the merge base with LUXARCH_LAND_BASE (the land
#     queue's base) or TEST_AFFECTED_BASE, or from the map's commit when that is older (what landed
#     between them the map never saw), plus what is not committed and untracked files, and the map,
#     and picks the test files the change can reach: a changed test file, and each test that names a
#     changed or deleted one; for a changed Python
#     source file whose every changed line (old side and new) is inside a function or method body,
#     the tests the map names for it and for each file that imports it directly (or through a package
#     `__init__` that re-exports it), and each test file that imports one of them; for a file under a
#     tests/ directory, the tests that name it, where no other Python there does. Each suite's picks run through `make test-one` (its
#     image, stack and isolation, no coverage verdict). It runs the WHOLE `make test` when it cannot
#     read the reach: no map from this commit or an ancestor (or one from other suites); Python
#     changed outside a function body (a module-level value, an import, a class body, a decorator or
#     signature reaches tests through edges neither the imports nor the map show: a re-export by a
#     plain module, `importlib`), a function the map saw run as a module was imported, or one whose
#     decorator is named for a cache (what it made is kept, and read by tests that never ran it), a new,
#     deleted or unparsable Python file, or Python the map has not seen or that runs in no test; any other file that is not documentation or under tests/ (a
#     template, a prompt, data: code reads it by a computed path); a changed Makefile, Dockerfile,
#     compose file, lockfile, pyproject, conftest, `.ini`/`.cfg`, env file, `.luxlint.toml`, anything
#     under `fixtures/`, `migrations/` or a suite's TEST_MIGRATIONS; a pick outside the suites; no
#     change at all; more than 60% of the suite's test files; no python3; or a base it cannot read.
#     Documentation (`docs/`, and `*.md`/`*.rst`/`*.txt` at the checkout's top) and the guards'
#     status files reach only the tests that name them; when nothing can see the change it says so.
#     What TEST_ALWAYS (`<suite>_TEST_ALWAYS`) lists runs for every change, a docs-only one too. Code a session- or module-scoped fixture runs is mapped to the first test
#     that needed it, so a change there can miss a later test: the land gate is the quick gate, and
#     the whole suite runs in `make check` (release, and prod-deploy before a deploy).
#   - Each run's project is named from its own `mktemp -d` token, and refuses to run without one (a
#     PID repeats across containers and CI runners), and everything mounts the makefile's directory
#     ($(CURDIR)), so `make -C` runs the right suite.

# Setting: the compose command, and the profile holding the test services --------------------
TEST_COMPOSE ?= docker compose
TEST_PROFILE ?= test
# Setting: the env file compose interpolates the file with (it reads EVERY service, so an app
# service's `${TAG:?}` needs a value even when only the test services start). A committed file: put
# the test run's values in `test-suite.env` (no `.env.*` ignore pattern matches it) ---------------
TEST_ENV_FILE ?= $(firstword $(wildcard test-suite.env .env.example))
# Setting: the backing services the suite needs (each with a healthcheck); empty: none -----------
TEST_SERVICES ?= db-test
# Setting: the suite's environment: the test services' URLs, by service name on the test network -
TEST_ENV ?= -e TEST_DATABASE_URL=postgresql+asyncpg://postgres:postgres@db-test:5432/postgres
# Setting: where the suite runs from (a monorepo's apps/backend), and every package coverage
# measures, comma-separated (`app,collector`): it replaces any [tool.coverage.run] source ---------
TEST_WORKDIR ?= .
TEST_COV ?= app
# Setting: the luxlint key whose `[test].coverage_min` is the suite's floor, from this directory -
TEST_FLOOR ?= .luxlint.toml
# Setting: the suites, for a monorepo whose apps each have their own package root. Empty: ONE
# suite, set by the TEST_* settings above. Each name is an image's settings name, as in the image
# block's IMAGES: its test image is the `test` stage of `<name>_DOCKERFILE` in `<name>_BUILD_CONTEXT`,
# tagged from `<name>_IMAGE_NAME`. A suite's own settings are `<name>_TEST_SERVICES`, `_TEST_ENV`,
# `_TEST_WORKDIR`, `_TEST_COV`, `_TEST_FLOOR`, `_TEST_MIGRATIONS`, `_TEST_MOUNTS`,
# `_TEST_OVERLAY_COV`, `_TEST_WORKERS`, `_TEST_WORKER_MIB`; one it leaves unset is the TEST_* value. Every
# suite has a floor of its own: the run refuses two that name the same file. For example
#   TEST_SUITES          := backend agent
#   backend_TEST_WORKDIR := apps/backend
#   agent_TEST_WORKDIR   := apps/agent
#   agent_TEST_SERVICES  :=
#   agent_TEST_ENV       :=
#   agent_TEST_FLOOR     := apps/agent/.luxlint.toml
TEST_SUITES ?=
# Setting: the migration tests' directory, from TEST_WORKDIR (`tests/migrations`), run on their own
# outside the test-db-bound block; empty: none. A listed suite's is `<suite>_TEST_MIGRATIONS` ---
TEST_MIGRATIONS ?=
# Setting: the [shared] overlay mounted over the suite's placeholders, `-v <host>:<container>[:ro]`
# pairs inside /repo/<workdir> (`$(call shared_overlay,/repo/apps/backend/app)`); empty: none -----
TEST_MOUNTS ?=
# Setting: 1 on the ONE suite whose ratchet measures the overlay (it holds the shared tests); every
# other suite leaves its overlay out of its coverage --------------------------------------------
TEST_OVERLAY_COV ?=
# Setting: how many pytest-xdist workers the main run uses: `auto`, as many as the suite container's
# CPU and memory caps and the test Redis's databases allow. Leave it (repo.test_suite_parallel) ------
TEST_WORKERS ?= auto
# Setting: the memory one worker of this suite needs at its peak, in MiB (800 to 4096), where a heavy
# test is seen to need more than 800: the workers stay as many as the caps hold at that figure -------
TEST_WORKER_MIB ?= 800
# Setting: how many test files make `make test-one` a heavy run, one that goes to a rented machine -
TEST_REMOTE_FILES ?= 10
# Setting: how many make it worth sending to a server of our own, where the host has one with a free
# place: too few to rent for, so with none free it runs here -----------------------------------------
TEST_OURS_FILES ?= 5
# Setting: the tests `make test-affected` runs for every change, as `make test-one` takes them
# (`tests/test_layers.py`, a node id too): a test that reads the source as text runs none of what it
# judges, so the map never picks it. A listed suite's is `<suite>_TEST_ALWAYS`. Each must exist
# (repo.test_block_wired) ----------------------------------------------------------------------------
TEST_ALWAYS ?=
# The date the test image's build passes as `--build-arg OS_UPGRADE_DATE`, the image block's:
# today's UTC date, so a stage that declares `ARG OS_UPGRADE_DATE` above its `apt-get upgrade`
# (repo.os_packages_refreshed) is tested on the OS packages the day's release ships, not on a
# cached layer from the day the layer was first built. Defined by the image block when it is above.
OS_UPGRADE_DATE ?= $(shell date -u +%Y-%m-%d)
# Setting: NONE. For a one-off run only, on the command line: `make test-fast PYTEST_ARGS='-k orders'`.
# A committed value narrows THE suite for everyone (`repo.test_block_wired` reds one). The ratchet
# judges the whole floor, so a narrowed `make test` measures only what it touched and fails it:
# `make test-fast` runs the narrowed suite the same isolated way, without the ratchet ------------
PYTEST_ARGS ?=
# Setting: the branch `make test-affected` reads the change from (the merge base with it to HEAD) when
# the land queue names none (LUXARCH_LAND_BASE) -----------------------------------------------------
TEST_AFFECTED_BASE ?= main
# The check gate's `land-gate` runs this leg in place of `test`.
override land_test_leg := test-affected
# The guards' three status files and the LuxPM receipt are committed after the work is done. The suite's
# container shows each one as `{}`, and a `.git` directory as an empty one (in a linked worktree it is a
# file, and git answers nothing in the container), so a commit of those files alone changes nothing a test can read and the
# check gate keeps the suite's pass. Where Python the repo tracks names one, they are shown as they are, and
# the gate runs the tests that reach them. The gate asks below what else could show them to a test: the
# images (build context|Dockerfile), the compose services and the mounts.
override test_state_files = .luxarch-status.json .luxlint-status.json .luxaudit-status.json .luxpm-receipt
override test_state_names = lux(arch|lint|audit)-status|-status.{0,2}json|luxpm-receipt
override test_state_mounts = $(foreach f,$(test_state_files),$${hidden:+$$([ -f $(call sq,$(CURDIR)/$(f)) ] && [ ! -L $(call sq,$(CURDIR)/$(f)) ] && printf ' -v %s:/repo/%s:ro' "$$hidden" $(call sq,$(f)))})$${hidden:+$$([ -d ./.git ] && [ ! -L ./.git ] && printf ' -v %s.git:/repo/.git:ro' "$$hidden")}
override test_state_images = $(foreach s,$(test_suites),$(call img_context,$(call test_suite_image,$(s)))|$(call img_dockerfile,$(call test_suite_image,$(s))))
override test_state_services = $(sort $(foreach s,$(test_suites),$(call test_suite,$(s),SERVICES)))
override test_state_compose = $(call sqw,$(TEST_COMPOSE)) --env-file $(call sq,$(or $(TEST_ENV_FILE),/dev/null)) --profile $(call sq,$(TEST_PROFILE))
override test_state_mounts_from = $(foreach s,$(test_suites),$(call test_suite_mount_srcs,$(s)))

# One-off pytest arguments reach the container through the environment, never spliced into a quoted
# command line (`-k 'a or b'` would otherwise split it).
export PYTEST_ARGS

# The block's selector and test map, written by `test` into the run's cfg/ (the container's
# `map`, this machine's `merge`) and by `test-affected` into a file of its own (`select`), from the
# environment make gives each recipe. Python, stdlib only, from 3.8; it holds no `$`, so make passes
# it through as written.
define test_affected_py
"""The test block: the test map a full `make test` writes, and the tests a change can reach.

  select <checkout> <base> <suite>=<workdir>=<migrations>...   (make test-affected, on this machine)
      Prints ALL (the whole suite), or one `<suite><TAB><test file from its directory>` line for each
      test file the change can reach, or nothing (no test can see the change). Why: on stderr.
  map <parts directory> <out json> <workdir>   (in the suite's container, after the suite)
      Each file of the checkout a test started code in, from the checkout's root, with those tests.
  merge <out json> <commit> <suites> <suite maps>...   (make test, on this machine)
      The suites' maps as one, for the commit they were measured on; written whole or not at all.
"""

import ast
import json
import os
import re
import subprocess
import sys

# the guards' status files the land queue commits into every batch, and the LuxPM receipt: they hold no
# code, so what reads one names it, whole or built from its parts (f".{guard}-status.json")
STATE_NAMES = r"lux(arch|lint|audit)-status|-status.{0,2}json|luxpm-receipt"
SKIP = {".luxarch-status.json", ".luxlint-status.json", ".luxaudit-status.json", ".luxpm-receipt"}
# a change here reaches every test in ways no import or name shows
WHOLE_NAMES = {
    "Makefile", "GNUmakefile", "makefile", "Dockerfile", "Containerfile", ".dockerignore",
    "pyproject.toml", "setup.py", "setup.cfg", "tox.ini", "pytest.ini", ".coveragerc", "conftest.py",
    "alembic.ini", "test-suite.env", ".luxlint.toml", "Pipfile", ".python-version",
    "sitecustomize.py", "usercustomize.py",
}
WHOLE_PREFIXES = ("Makefile.", "Dockerfile", "compose.", "docker-compose", "requirements", ".env")
WHOLE_SUFFIXES = (".mk", ".lock", ".ini", ".cfg", ".pth", ".dockerfile")
WHOLE_PARTS = {"fixtures", "migrations", "luxarch_test_db"}
# documentation, only in docs/ and at the checkout's top: only a test that names it can see it. Any
# other file that is not Python (a template, a prompt, data) is read by code in ways no import or
# name shows (a computed path): outside a tests/ directory it runs the whole suite.
DOC_SUFFIXES = (".md", ".rst", ".adoc", ".txt")
DOC_NAMES = {".gitignore", ".gitattributes", ".editorconfig", ".luxarch.toml", ".luxaudit.toml", "CODEOWNERS"}
DOC_TOPS = {"docs"}
PRUNE = {"node_modules", "venv", "__pycache__"}
# the characters `make test-one` takes in a file name
SAFE = set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/-")
MOST = 0.6
MAP_NAME = "luxarch-test-map.json"


class All(Exception):
    """The change reaches what the selection cannot read: the whole suite runs."""


def git(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout


def norm(path):
    return "/".join(p for p in path.replace(os.sep, "/").split("/") if p not in ("", "."))


def parse_suites(words):
    """`<name>=<workdir>=<migrations>`: each suite's directory, and its migration tests' from the root."""
    suites = []
    for w in words:
        name, _eq, rest = w.partition("=")
        workdir, _eq, mig = rest.partition("=")
        suites.append((name, norm(workdir), norm(workdir + "/" + mig) if norm(mig) else ""))
    return suites


def suite_words(suites):
    return sorted(name + "=" + workdir for name, workdir, _mig in suites)


def changed_files(root, base, since=None):
    """Every path the change touches, from the checkout's root, and the commit it is read from: the
    merge base with `base`, or the map's commit `since` when that is older (what landed between them
    is what the map never saw); with what is not committed, and the files git does not track yet."""
    top = git(root, "rev-parse", "--show-toplevel").strip()
    prefix = norm(os.path.relpath(os.path.realpath(root), os.path.realpath(top)))
    mb = git(root, "merge-base", "HEAD", base).strip()
    if since:
        mb = git(root, "merge-base", since, mb).strip()
    paths = set(git(top, "diff", "--name-only", "--no-renames", mb, "HEAD").split("\n"))
    paths |= set(git(top, "diff", "--name-only", "--no-renames", "HEAD").split("\n"))
    paths |= set(git(top, "ls-files", "--others", "--exclude-standard").split("\n"))
    out = set()
    for p in paths:
        p = norm(p)
        if not p:
            continue
        if prefix:
            if not p.startswith(prefix + "/"):
                raise All(p + " is outside this makefile's directory")
            p = p[len(prefix) + 1:]
        out.add(p)
    return sorted(out), mb


_HUNK = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")


def function_bodies(text):
    """Every function and method body (not its decorators or signature): its first and last line, its
    name as Python qualifies it, and whether a decorator named for a cache keeps its answer. A body that
    starts on its `def` line has none."""
    found, todo = [], [(ast.parse(text), "")]
    while todo:
        node, prefix = todo.pop()
        for item in ast.iter_child_nodes(node):
            inner = prefix
            if isinstance(item, ast.ClassDef):
                inner = prefix + item.name + "."
            elif isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)):
                name, first = prefix + item.name, item.body[0].lineno
                inner = name + ".<locals>."
                if first > item.lineno and first > max([d.end_lineno for d in item.decorator_list] or [0]):
                    found.append((first, item.body[-1].end_lineno, name, any(map(caches, item.decorator_list))))
            todo.append((item, inner))
    return found


def caches(decorator):
    """`@cache`, `@functools.lru_cache(...)`, `@ttl_cache(60)`, `@memoize`: by the name it is called by."""
    at = decorator.func if isinstance(decorator, ast.Call) else decorator
    return re.search("cache|memo", (getattr(at, "attr", None) or getattr(at, "id", "")).lower()) is not None


def changed_functions(root, start, path):
    """The functions whose bodies hold every line the change touches in `path`, on its old side (at
    `start`) and its new side (the working tree): (name, whether a cache keeps its answer). None when a
    line is outside them all (a constant, an import, a decorator, a signature, which reach tests in ways
    neither the imports nor the map show), or the file is new, deleted or unparsable."""
    top = git(root, "rev-parse", "--show-toplevel").strip()
    prefix = norm(os.path.relpath(os.path.realpath(root), os.path.realpath(top)))
    at = (prefix + "/" + path) if prefix else path
    try:
        old_text = git(top, "show", start + ":" + at)
        with open(os.path.join(root, path), encoding="utf-8") as f:
            new_text = f.read()
        old_bodies, new_bodies = function_bodies(old_text), function_bodies(new_text)
    except (subprocess.CalledProcessError, OSError, SyntaxError, UnicodeDecodeError, ValueError):
        return None
    old, new = [], []
    for line in git(top, "diff", "-U0", "--no-renames", start, "--", at).splitlines():
        m = _HUNK.match(line)
        if m:
            a, b = int(m.group(1)), int(m.group(2) if m.group(2) is not None else 1)
            c, d = int(m.group(3)), int(m.group(4) if m.group(4) is not None else 1)
            old.extend(range(a, a + b))
            new.extend(range(c, c + d))
    touched = set()
    for lines, bodies in ((old, old_bodies), (new, new_bodies)):
        for n in lines:
            touched |= (around := {b[2:] for b in bodies if b[0] <= n <= b[1]})
            if not around:
                return None
    return touched


def read_map(root, suites):
    """The map the last full suite wrote, the functions it saw run as a module was imported, and its
    commit, when that is HEAD or an ancestor of it and its suites are these; three None otherwise."""
    try:
        common = git(root, "rev-parse", "--path-format=absolute", "--git-common-dir").strip()
        with open(os.path.join(common, MAP_NAME), encoding="utf-8") as f:
            data = json.load(f)
        git(root, "merge-base", "--is-ancestor", str(data["commit"]), "HEAD")
        files, early = data["files"], data["at_import"]
        if data["suites"] != suite_words(suites) or not isinstance(files, dict) or not isinstance(early, dict):
            return None, None, None
    except (subprocess.CalledProcessError, OSError, ValueError, KeyError, TypeError):
        return None, None, None
    return files, early, str(data["commit"])


def is_test(path):
    base = path.rsplit("/", 1)[-1]
    return base.endswith(".py") and (base.startswith("test_") or base.endswith("_test.py"))


def kind(path, suites):
    """skip, whole, doc, test, python or other."""
    if path in SKIP:
        return "skip"
    parts = path.split("/")
    base = parts[-1]
    if (
        base in WHOLE_NAMES
        or base.startswith(WHOLE_PREFIXES)
        or base.endswith(WHOLE_SUFFIXES)
        or WHOLE_PARTS & set(parts[:-1])
        or any(m and (path == m or path.startswith(m + "/")) for _n, _w, m in suites)
    ):
        return "whole"
    top = len(parts) == 1 and (base.endswith(DOC_SUFFIXES) or base in DOC_NAMES or base.startswith("LICENSE"))
    if top or parts[0] in DOC_TOPS:
        return "doc"
    if is_test(path):
        return "test"
    if base.endswith((".py", ".pyi")):
        return "python"
    return "other"


def walk(root, workdirs):
    """Every Python file under the suites' directories, from the checkout's root."""
    seen = set()
    for wd in workdirs:
        for d, dirs, files in os.walk(os.path.join(root, wd) if wd else root):
            dirs[:] = sorted(x for x in dirs if x not in PRUNE and not x.startswith("."))
            seen.update(norm(os.path.relpath(os.path.join(d, f), root)) for f in files if f.endswith(".py"))
    return sorted(seen)


def tracked_python(root):
    """Every Python file git tracks, from the checkout's root: the list the suite's container is hidden the
    guards' status files by."""
    named = git(root, "ls-files", "-z", "--full-name", "--", ":(top)*.py", ":(exclude,top).claude/*")
    prefix = git(root, "rev-parse", "--show-prefix").strip()
    paths = [p for p in named.split("\0") if p]
    outside = [p for p in paths if not p.startswith(prefix)]
    if outside and any(re.search(STATE_NAMES, text_of(git(root, "rev-parse", "--show-toplevel").strip(), p)) for p in outside):
        raise All("Python outside this makefile's directory names a file the guards write")
    return [p[len(prefix):] for p in paths if p.startswith(prefix)]


def module_parts(path):
    parts = path[: -len(".py")].split("/")
    if parts[-1] == "__init__":
        parts.pop()
    return tuple(parts)


def imports(root, path):
    """What a file imports: dotted names, each with the packages above it, matched against a file's
    path from its end; and relative imports, as paths from the checkout's root. None: no parse."""
    try:
        with open(os.path.join(root, path), encoding="utf-8") as f:
            tree = ast.parse(f.read())
    except (OSError, SyntaxError, UnicodeDecodeError, ValueError):
        return None
    here = path.split("/")[:-1]
    names, rel = set(), set()
    for item in ast.walk(tree):
        if isinstance(item, ast.Import):
            names.update(tuple(a.name.split(".")) for a in item.names)
        elif isinstance(item, ast.ImportFrom):
            mod = tuple(item.module.split(".")) if item.module else ()
            if item.level:
                pkg = tuple(here[: len(here) - item.level + 1])
                rel.add(pkg + mod)
                rel.update(pkg + mod + (a.name,) for a in item.names)
            elif mod:
                names.add(mod)
                names.update(mod + (a.name,) for a in item.names)
    names = {n[:i] for n in names for i in range(1, len(n) + 1)}
    rel = {r[:i] for r in rel for i in range(1, len(r) + 1)}
    return names, rel


_TEXT = {}


def text_of(root, path):
    if (root, path) in _TEXT:
        return _TEXT[(root, path)]
    _TEXT[(root, path)] = _read(root, path)
    return _TEXT[(root, path)]


def _read(root, path):
    try:
        with open(os.path.join(root, path), encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def select(root, changed, suites, tmap, early, in_bodies):
    """The test files the change can reach, from the checkout's root; raises All. `in_bodies(path)`
    gives the functions a changed Python file changed in, None when it changed outside them; `early`
    the functions each file ran as a module was imported."""
    if not changed:
        raise All("no change to select from")
    workdirs = sorted({w for _n, w, _m in suites})
    pys = walk(root, workdirs)
    tests = [p for p in pys if kind(p, suites) == "test"]
    picked, sources = set(), set()
    for p in changed:
        k = kind(p, suites)
        if k == "skip":
            for t in (t for t in tracked_python(root) if re.search(STATE_NAMES, text_of(root, t))):
                if kind(t, suites) == "test":
                    picked.add(t)
                elif is_test(t) or tmap is None or not tmap.get(t):
                    raise All(p + " is named by " + t + ", and nothing shows which tests that reaches")
                else:
                    picked.update(tmap[t])
            continue
        if k == "whole":
            raise All(p + " reaches every test in ways no import shows")
        if k == "test":
            if not any(not w or p.startswith(w + "/") for w in workdirs):
                raise All(p + " is a test outside every suite's directory")
            picked.add(p)
            # a test that finds another by its name fails when that one is renamed or gone
            picked |= {t for t in tests if t != p and p.rsplit("/", 1)[-1] in text_of(root, t)}
            continue
        if k != "doc" and tmap is None:
            raise All("no test map from a full make test on this commit or an ancestor of it")
        if k == "python":
            if p not in tmap:
                raise All(p + " is Python the test map has not seen")
            if not tmap[p]:
                raise All(p + " runs in no test, only on import, which every test can reach")
            touched = in_bodies(p)
            if touched is None:
                raise All(p + " changed outside a function body (a module-level value, an import, a class body, a decorator or signature), which reaches tests in ways neither the imports nor the map show")
            for name, kept in sorted(touched):
                if name in early.get(p, ()):
                    raise All(p + ": " + name + " runs as a module is imported, and what it made there reaches every test that reads it")
                if kept:
                    raise All(p + ": a cache keeps the answer of " + name + ", and only the first test to ask runs it")
            sources.add(p)
            continue
        names = {p, p.rsplit("/", 1)[-1]}
        by_tests = {t for t in tests if any(n in text_of(root, t) for n in names)}
        if k == "doc":
            picked |= by_tests
            continue
        if "tests" not in p.split("/")[:-1]:
            raise All(p + " is a file the code may read in ways no import or name shows (a template, a prompt, data)")
        if not by_tests:
            raise All(p + " is a file under tests/ that no test names")
        for h in pys:
            if not is_test(h) and any(n in text_of(root, h) for n in names):
                raise All(p + " is named by " + h + ", which any test may use")
        picked |= by_tests
    if sources:
        found = {p: imports(root, p) for p in pys}
        if any(v is None for v in found.values()):
            raise All("a Python file under the suites' directories does not parse")
        # a changed module and each module that imports it directly: a change to what it defines
        # at import reaches its importers, whose tests the map names. A package `__init__` that
        # imports it re-exports it: the walk goes on through it to the modules importing the package
        targets = {module_parts(s) for s in sources}
        reach, frontier = set(sources), set(targets)
        while frontier:
            ends = {f[i:] for f in frontier for i in range(len(f))}
            hops = set()
            for p in pys:
                if p in reach or is_test(p):
                    continue
                if found[p][0] & ends or found[p][1] & frontier:
                    reach.add(p)
                    if p.endswith("/__init__.py") or p == "__init__.py":
                        hops.add(module_parts(p))
            frontier = hops - targets
            targets |= hops
        ends = {f[i:] for f in targets for i in range(len(f))}
        picked.update(t for t in tests if found[t][0] & ends or found[t][1] & targets)
        for s in reach:
            picked.update(tmap.get(s, ()))
    picked = {t for t in picked if os.path.isfile(os.path.join(root, t))}
    for t in sorted(picked):
        if kind(t, suites) != "test":
            raise All(t + " runs only in the whole suite (a migration test, or a file outside the suites)")
        if set(t) - SAFE:
            raise All(t + " holds a character make test-one refuses")
    if len(picked) > MOST * len(tests):
        raise All("{} of {} test files: most of the suite".format(len(picked), len(tests)))
    return sorted(picked)


def by_suite(picked, suites):
    """`<suite><TAB><file from its directory>`: each file in the suite whose directory is the deepest
    one holding it."""
    lines = []
    for t in picked:
        own = [s for s in suites if not s[1] or t.startswith(s[1] + "/")]
        if not own:
            raise All(t + " is outside every suite's directory")
        name, wd, _mig = max(own, key=lambda s: len(s[1]))
        lines.append(name + "\t" + (t[len(wd) + 1:] if wd else t))
    return lines


def cmd_select(argv):
    root, base, suites = argv[0], argv[1], parse_suites(argv[2:])
    try:
        tmap, early, since = read_map(root, suites)
        changed, start = changed_files(root, base, since)
        lines = by_suite(
            select(root, changed, suites, tmap, early, lambda path: changed_functions(root, start, path)), suites
        )
    except (subprocess.CalledProcessError, OSError) as exc:
        print("test-affected: the change cannot be read against " + base + ": " + str(exc).strip(), file=sys.stderr)
        print("ALL")
        return 0
    except All as why:
        print("test-affected: " + str(why), file=sys.stderr)
        print("ALL")
        return 0
    print("test-affected: {} changed path(s); {} test file(s) can see them".format(len(changed), len(lines)), file=sys.stderr)
    if lines:
        print("\n".join(lines))
    return 0


def test_file(context, workdir):
    """A context is a test's file, as pytest names it from the suite's directory (`tests/test_x.py`);
    the map names it from the checkout's root."""
    path = norm(context.split("::", 1)[0])
    if not path.endswith(".py"):
        return None
    return norm(workdir + "/" + path)


def cmd_map(argv):
    """The plugin's parts (`part-<pid>.json`: [test file, started file] pairs; `early-<pid>.json`:
    [file, function] pairs, run as a module was imported) as the suite's map; none when a process could
    not record (`nomap`)."""
    parts, out, workdir = argv[0], argv[1], norm(argv[2])
    if os.path.exists(os.path.join(parts, "nomap")):
        print("test map: a process of this run had no free sys.monitoring tool id", file=sys.stderr)
        return 1
    files = {}
    names = sorted(n for n in os.listdir(parts) if n.startswith("part-") and n.endswith(".json"))
    if not names:
        print("test map: no process of this run recorded a part", file=sys.stderr)
        return 1
    for n in names:
        with open(os.path.join(parts, n), encoding="utf-8") as f:
            for context, started in json.load(f):
                if not started.startswith("/repo/") or not started.endswith(".py"):
                    continue
                tests = files.setdefault(norm(started[len("/repo/"):]), set())
                t = test_file(context, workdir) if context else None
                if t:
                    tests.add(t)
    early = {}
    for n in names:
        with open(os.path.join(parts, "early-" + n[len("part-"):]), encoding="utf-8") as f:
            for started, name in json.load(f):
                if started.startswith("/repo/"):
                    early.setdefault(norm(started[len("/repo/"):]), set()).add(name)
    times = {}
    for n in sorted(os.listdir(parts)):
        if n.startswith("times-") and n.endswith(".json"):
            with open(os.path.join(parts, n), encoding="utf-8") as f:
                times.update({k: round(v, 2) for k, v in json.load(f).items()})
    with open(out, "w", encoding="utf-8") as f:
        json.dump({"files": {k: sorted(v) for k, v in files.items()}, "at_import": {k: sorted(v) for k, v in early.items()}, "workdir": workdir, "times": times}, f, sort_keys=True)
    return 0


def cmd_merge(argv):
    out, commit = argv[0], argv[1]
    suites, maps = suite_words(parse_suites(argv[2].split())), [m for m in argv[3:] if os.path.isfile(m)]
    if len(maps) != len(suites):
        print("test map: {} suite(s) and {} map(s): not written".format(len(suites), len(maps)), file=sys.stderr)
        return 1
    files, early, times = {}, {}, {}
    for m in maps:
        with open(m, encoding="utf-8") as f:
            data = json.load(f)
        for src, tests in data["files"].items():
            files[src] = sorted(set(files.get(src, [])) | set(tests))
        for src, names in data["at_import"].items():
            early[src] = sorted(set(early.get(src, [])) | set(names))
        times[data["workdir"] or "."] = data["times"]
    tmp = out + ".tmp." + str(os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"commit": commit, "suites": suites, "files": files, "at_import": early, "times": times}, f, sort_keys=True)
    os.replace(tmp, out)
    return 0


def main(argv):
    cmds = {"select": cmd_select, "map": cmd_map, "merge": cmd_merge}
    if len(argv) < 2 or argv[1] not in cmds:
        print("usage: select | map | merge", file=sys.stderr)
        return 2
    return cmds[argv[1]](argv[2:])


if __name__ == "__main__":
    sys.exit(main(sys.argv))
endef
export LUXARCH_TEST_AFFECTED_PY = $(value test_affected_py)

# The block's test-map plugin, written into the run's cfg/py/ beside luxarch_cov_worker and loaded
# with `-p` in every pytest process of the run. Python, stdlib only; it holds no `$`.
define test_map_py
"""The test block: which test file starts code in each file of the checkout, for the test map; and, in
every run, that each test collected has reported.

A test whose report a pytest-xdist worker cannot send (a lone surrogate in its log, an exception that
does not serialise) is printed as INTERNALERROR and counted nowhere: the tests that did report make the
run exit 0. So a run that would pass names each test collected with no report, and exits 3.

The map is active in a full make test (LUXARCH_TEST_MAP), in every pytest process of the run: the controller, each
worker and the migration tests' run. A sys.monitoring tool of its own, never coverage.py's (coverage
keeps its sysmon core and its figure): PY_START records (the running test's file, the started code's
file) and returns DISABLE, and restart_events() as each test starts makes each code object fire once
per test. Each process writes its part to LUXARCH_TEST_MAP_DIR; a process with no free tool id (or a
Python without sys.monitoring) writes `nomap`, and the run writes no map.
"""
import json
import os
import sys

import pytest

_DIR = os.environ.get("LUXARCH_TEST_MAP_DIR", "/tmp/luxarch-map")
_ROOT = os.environ.get("LUXARCH_TEST_MAP_ROOT", "/repo/")
_mon = getattr(sys, "monitoring", None)
_tool = None
_test = ""
_seen = set()
# (file, function) started while a module of the checkout was being imported, by a test or before any;
# _loads: a module's own code started since the running test did
_early = set()
_loads = False
_took = {}
_collected = set()
_reported = set()
_lost = []
# a test at least this long, in seconds, is handed out before the shorter ones
_LONG = 5.0


def _last_times():
    """{test id: seconds} of this suite in the last full run that wrote a map; {} when there is none."""
    where = os.path.join(os.path.dirname(os.path.abspath(__file__)), "luxarch_test_times.json")
    workdir = os.path.relpath(os.getcwd(), _ROOT).replace(os.sep, "/")
    try:
        with open(where, encoding="utf-8") as f:
            return dict(json.load(f)["times"][workdir])
    except (OSError, ValueError, KeyError, TypeError):
        return {}


def pytest_runtest_logreport(report):
    # the controller sees every worker's report
    if report.when == "teardown":  # a test's last report: its setup's can arrive where the next is lost
        _reported.add(report.nodeid)
    if os.environ.get("LUXARCH_TEST_MAP") and not os.environ.get("PYTEST_XDIST_WORKER"):
        _took[report.nodeid] = _took.get(report.nodeid, 0) + report.duration


@pytest.hookimpl(optionalhook=True)
def pytest_xdist_node_collection_finished(node, ids):
    _collected.update(ids)


def pytest_collection_finish(session):
    _collected.update(item.nodeid for item in session.items)


@pytest.hookimpl(tryfirst=True)
def pytest_sessionfinish(session):
    config = session.config
    if hasattr(config, "workerinput") or config.option.collectonly or session.exitstatus != 0:
        return
    _lost.extend(sorted(_collected - _reported))
    if _lost:
        session.exitstatus = 3


def pytest_terminal_summary(terminalreporter):
    for nodeid in _lost:
        terminalreporter.write_line("FAIL  no report from " + nodeid + ": its outcome is lost (an INTERNALERROR above says why)")


@pytest.hookimpl(optionalhook=True)
def pytest_xdist_make_scheduler(config, log):
    """pytest-xdist's load scheduling, with the tests nobody has timed and then the longest ones handed
    out first, so a full machine is not left waiting for a few. The collection keeps its order."""
    times = _last_times()
    if not times or config.getoption("dist") != "load":
        return None
    from xdist.scheduler import LoadScheduling

    class LongestFirst(LoadScheduling):
        long = None

        def _order(self):
            if len(self.pending) < 2 * len(self.nodes):
                return set()
            took = {i: times.get(self.collection[i]) for i in self.pending}
            first = [i for i in self.pending if took[i] is None]
            first += sorted((i for i in self.pending if (took[i] or 0) >= _LONG), key=lambda i: -took[i])
            long = set(first)
            self.pending[:] = first + [i for i in self.pending if i not in long]
            return long

        def _send_tests(self, receiver, num):
            if self.long is None:
                self.long = self._order()
            if not self.pending or self.pending[0] not in self.long:
                super()._send_tests(receiver, num)
                return
            # one long test at a time, to whichever worker is free. A worker starts a test only once it
            # holds the next one, so a short one goes with it or behind the long one it already has
            queued = self.node2pending[receiver]
            short = next((k for k, i in enumerate(self.pending) if i not in self.long), 0)
            if queued and queued[-1] in self.long:
                take = [self.pending.pop(short)]
            else:
                take = [self.pending.pop(0)]
                if not queued and self.pending:
                    take.append(self.pending.pop(max(short - 1, 0)))
            queued.extend(take)
            receiver.send_runtest_some(take)

    return LongestFirst(config, log)


def _start(code, offset):
    global _loads
    if code.co_filename.startswith(_ROOT):
        _seen.add((_test, code.co_filename))
        if code.co_name == "<module>":
            _loads = True
        # CO_OPTIMIZED: a function's code, not a class body's
        elif code.co_flags & 1 and (not _test or (_loads and _importing())):
            _early.add((code.co_filename, code.co_qualname))
    return _mon.DISABLE


def _importing():
    """A module of the checkout is on the stack: its import is still running."""
    f = sys._getframe(2)
    while f and not (f.f_code.co_name == "<module>" and f.f_code.co_filename.startswith(_ROOT)):
        f = f.f_back
    return f is not None


def pytest_runtest_logstart(nodeid, location):
    global _test, _loads
    if _tool is not None:
        _test, _loads = nodeid.split("::", 1)[0], False
        _mon.restart_events()


def pytest_unconfigure(config):
    if _took:
        os.makedirs(_DIR, exist_ok=True)
        with open(os.path.join(_DIR, "times-" + str(os.getpid()) + ".json"), "w", encoding="utf-8") as f:
            json.dump(_took, f)
    if _tool is None:
        return
    _mon.set_events(_tool, 0)
    _mon.free_tool_id(_tool)
    with open(os.path.join(_DIR, "part-" + str(os.getpid()) + ".json"), "w", encoding="utf-8") as f:
        json.dump(sorted(_seen), f)
    with open(os.path.join(_DIR, "early-" + str(os.getpid()) + ".json"), "w", encoding="utf-8") as f:
        json.dump(sorted(_early), f)


def _begin():
    """As pytest loads this module, before any conftest: what one imports is seen."""
    global _tool
    if not os.environ.get("LUXARCH_TEST_MAP"):
        return
    os.makedirs(_DIR, exist_ok=True)
    free = [i for i in (3, 4, 2, 5) if _mon is not None and _mon.get_tool(i) is None]
    if not free:
        with open(os.path.join(_DIR, "nomap"), "w", encoding="utf-8") as f:
            f.write("no free sys.monitoring tool id\n")
        print("test map: no free sys.monitoring tool id in this process: no map from this run", file=sys.stderr)
        return
    _tool = free[0]
    _mon.use_tool_id(_tool, "luxarch-test-map")
    _mon.register_callback(_tool, _mon.events.PY_START, _start)
    _mon.set_events(_tool, _mon.events.PY_START)


_begin()
endef
export LUXARCH_TEST_MAP_PY = $(value test_map_py)

# The block's Redis plugin, written into the run's cfg/py/: the worker count asks it how many workers
# the test Redis has databases for, and each worker loads it with `-p`. Python, stdlib only; no `$`.
define test_redis_py
"""The test block: a Redis database of its own for each pytest-xdist worker.

Every environment setting whose value is a Redis URL (redis://, rediss://, valkey://) names a database
by the number in its path (none: 0). Worker gwN moves each to that number plus N times the width the
settings span, so two settings on databases 0 and 1 stay apart and no worker shares a key with another.
Imported by `-p` in the worker, before any conftest and the app. FLUSHDB empties one database, FLUSHALL
every worker's; pub/sub channels belong to the server, not to a database.
"""
import os
import re
import socket
from urllib.parse import unquote, urlsplit

_SCHEME = re.compile(r"(?:redis|valkey)s?://", re.I)
_URL = re.compile(r"((?:redis|valkey)s?://[^/?#]*)(?:/([0-9]*))?([?][^#]*)?", re.I)
# a Redis the plugin cannot move: another scheme (sentinel, a socket), or one named by its parts
_OTHER = re.compile(r"(?:redis|valkey)[\w+.-]*://", re.I)
_PART = re.compile(
    r"(?:.*_)?(?:REDIS|VALKEY)(?:_[A-Z0-9]+)*?_?(?:HOST(?:NAME)?S?|ADDR(?:ESS)?(?:ES)?|PORTS?|DB|DB_?(?:INDEX|NUM(?:BER)?)"
    r"|DATABASE|SOCKET(?:_PATH)?|SENTINELS?|SERVERS?|ENDPOINTS?|NODES?)",
    re.I,
)
_REMEDY = (
    ", so every worker would share one database: name the test Redis by one URL, "
    "redis://<host>:<port>/<number>, in TEST_ENV (luxarch --playbook test-isolation, Parallel runs)"
)


def _settings(env):
    """{name: (the URL up to its path, its database, its query)}. A Redis a worker cannot be moved off
    stops the run, by the setting's name (its value may hold a password): a URL that keeps its database
    anywhere but its path, a sentinel or socket URL, and a host, port or database set on its own."""
    found = {}
    for name, value in env.items():
        v = value.strip()
        if _SCHEME.match(v):
            m = _URL.fullmatch(v)
            if m is None or re.search(r"[?&]db=", m[3] or "", re.I):
                raise SystemExit(f"REFUSING: {name} is a Redis URL whose database is not the number in its path" + _REMEDY)
            found[name] = m[1], int(m[2] or 0), m[3] or ""
        elif _OTHER.match(v):
            raise SystemExit(f"REFUSING: {name} is a Redis URL of a scheme a worker cannot be given its own database on" + _REMEDY)
        elif v.lower().startswith("unix://") and re.search(r"[?&]db=|redis|valkey", name + " " + v, re.I):
            raise SystemExit(f"REFUSING: {name} is a Redis socket URL (unix://)" + _REMEDY)
        elif _OTHER.search(v):
            raise SystemExit(f"REFUSING: {name} holds a Redis URL inside its value" + _REMEDY)
        elif _PART.fullmatch(name):
            raise SystemExit(f"REFUSING: {name} sets one part of a Redis on its own" + _REMEDY)
    return found


def _databases(url):
    """How many databases the server has: its own answer; 16, the default, when it gives none (TLS, no
    CONFIG); None when nothing answers there, so the suite has no such Redis."""
    u = urlsplit(url)
    ask = [["CONFIG", "GET", "databases"]]
    if u.password:
        ask.insert(0, ["AUTH", *([unquote(u.username)] if u.username else []), unquote(u.password)])
    try:
        with socket.create_connection((u.hostname or "localhost", u.port or 6379), 5) as s:
            if u.scheme.lower().endswith("ss") or u.scheme.lower() == "valkeys":
                return 16
            for words in ask:
                raw = [w.encode() for w in words]
                s.sendall(b"*%d\r\n" % len(raw) + b"".join(b"%c%d\r\n%s\r\n" % (36, len(w), w) for w in raw))
            with s.makefile("rb") as f:
                said = [f.readline() for _ in ask][-1]
                return int([f.readline() for _ in range(4)][3]) if said.startswith(b"*2") else 16
    except OSError:
        return None


def _span(found):
    numbers = [db for _, db, _ in found.values()]
    return min(numbers), max(numbers) - min(numbers) + 1


def fit(env, n):
    """`n` workers, or as many as the Redis the settings name has databases for, and what to say."""
    found = _settings(env)
    have = [d for d in map(_databases, sorted({url for url, _, _ in found.values()})) if d]
    if not have:
        return n, ""
    low, span = _span(found)
    most = max((min(have) - low) // span, 1)
    return min(n, most), f", a test Redis of {min(have)} databases (for {most}; --databases <n> in its compose command raises it)"


def _move(env, worker):
    if worker[:2] != "gw" or not worker[2:].isdigit():
        return
    found = _settings(env)
    if found:
        _, span = _span(found)
        for name, (url, db, query) in found.items():
            env[name] = f"{url}/{db + int(worker[2:]) * span}{query}"


_move(os.environ, os.environ.get("PYTEST_XDIST_WORKER", ""))
endef
export LUXARCH_TEST_REDIS_PY = $(value test_redis_py)

# Masks, in a failed suite's service logs (THE SERVICES' LOGS, above), the values the services and the
# suite were given under a secret's name. It is no boundary: the folder is. awk's program: it reads
# their environment, then a line that starts the logs, then the logs. Any awk runs it (bytes, no
# interval expressions); it holds no `$`.
define test_logs_awk
function note(v) {
  if (v == "" || (v in seen) || index(" yes no true false on off none null trust 0 1 ", " " tolower(v) " ")) return
  seen[v]; word[++n] = v
}
function known(v,   a) {
  a = substr(v, 1, 1)
  if (length(v) > 2 && (a == "\"" || a == "\047") && substr(v, length(v)) == a) known(substr(v, 2, length(v) - 2))
  note(v); a = v; gsub(/["\\]/, "\\\\&", a); note(a)
  while (match(v, /%[0-9A-Fa-f][0-9A-Fa-f]/)) v = substr(v, 1, RSTART - 1) sprintf("%c", 16 * hex(substr(v, RSTART + 1, 1)) + hex(substr(v, RSTART + 2, 1))) substr(v, RSTART + 3)
  note(v)
}
function hex(c) { return index("0123456789abcdef", tolower(c)) - 1 }
function setting(s,   at, name, v) {
  sub(/^(-e|--env)=?/, "", s)
  if (flag) known(s)
  flag = s == "--requirepass"
  if (match(s, /requirepass[ =]+[^ ]+/)) { v = substr(s, RSTART, RLENGTH); sub(/^requirepass[ =]+/, "", v); known(v) }
  if (match(s, /^[A-Za-z_][A-Za-z0-9_.-]*=/)) {
    name = tolower(substr(s, 1, RLENGTH)); v = substr(s, RLENGTH + 1)
    if (held && length(s) > 7 && (v == "" || v == "=")) { known(s); return }
    held = name != "pwd=" && name ~ /pass|pwd|secret|token|key|credential|auth|(^|_)pw[_=]/ && name !~ /_(file|path|dir|method|args)=/
    if (held) known(v)
  } else if (held && length(s) > 7) known(s)
  if ((at = index(s, "://")) > 0) {
    name = substr(s, 1, at - 1); v = substr(s, at + 3)
    if (match(v, /^[^ ]*@/)) { v = substr(v, 1, RLENGTH - 1); at = index(v, ":"); if (at > 0 || name ~ /https?/) known(substr(v, at + 1)) }
  }
}
function without(s, w,   out, at, a, b) {
  out = ""
  while ((at = index(s, w)) > 0) {
    a = at > 1 ? substr(s, at - 1, 1) : substr(out, length(out)); b = substr(s, at + length(w), 1)
    out = out substr(s, 1, at - 1) (length(w) < 12 && (a ~ /[A-Za-z0-9_]/ || b ~ /[A-Za-z0-9_]/) ? w : "***")
    s = substr(s, at + length(w))
  }
  return out s
}
BEGIN {
  while ((getline s) > 0 && s != "-- the logs of the test services --") setting(s)
  for (i = 2; i <= n; i++) { w = word[i]; for (j = i - 1; j > 0 && length(word[j]) < length(w); j--) word[j + 1] = word[j]; word[j + 1] = w }
  while ((getline s) > 0) { s = substr(s, 1, 8000); for (i = 1; i <= n; i++) s = without(s, word[i]); print substr(s, 1, 4000) }
}
endef
export LUXARCH_TEST_LOGS_AWK = $(value test_logs_awk)

# The suites the run walks: `-` is the one suite of TEST_SUITES empty. `$(call test_suite_var,<suite>,<X>)`
# names the variable a suite's setting comes from: `-`'s is TEST_<X> itself, a listed suite's is
# `<suite>_TEST_<X>` when it is set (even to nothing), else TEST_<X>; `test_suite` is its value.
# `$(call test_suite_image,<suite>)` names its image's settings for the image block's `img_*` helpers
# (`-`: the first image, or the one image). Every value the recipe splices goes through the image
# block's `sq`/`sqw`, so a value is one shell word and never runs as a command. A floor is
# compared as the file it is (`realpath`), so two names of one file are one floor.
test_suites = $(or $(if $(filter default,$(origin MAKECMDGOALS)),$(if $(filter test,$(MAKECMDGOALS)),,$(if $(filter test-one,$(MAKECMDGOALS)),$(test_one_suite)))),$(strip $(TEST_SUITES)),-)
test_one_suite = $(if $(strip $(TEST_SUITES)),$(or $(strip $(SUITE)),$(firstword $(TEST_SUITES))),-)
test_suite_var = $(if $(filter -,$(1)),TEST_$(2),$(if $(filter undefined,$(origin $(1)_TEST_$(2))),TEST_$(2),$(1)_TEST_$(2)))
test_suite = $($(call test_suite_var,$(1),$(2)))
test_suite_image = $(if $(filter -,$(1)),$(IMAGE_PRIMARY),$(1))
test_suite_floors = $(foreach s,$(test_suites),$(or $(realpath $(call test_suite,$(s),FLOOR)),$(abspath $(call test_suite,$(s),FLOOR))))
# The overlay's host paths a suite mounts, and over every suite those measured (OVERLAY_COV 1)
# and those left out: each left out must be measured, and by one suite. A NARROWED run (`test-fast`,
# or TEST_SUITES given on the command line or in the environment) may leave out the suite that
# measures it, so it is not asked whether the overlay is measured; two suites measuring one overlay
# is wrong on any run.
test_suite_mount_srcs = $(sort $(foreach w,$(filter-out -v,$(call test_suite,$(1),MOUNTS)),$(foreach h,$(firstword $(subst :, ,$(w))),$(or $(realpath $(h)),$(abspath $(h))))))
test_overlay_measured = $(foreach s,$(test_suites),$(if $(filter 1,$(call test_suite,$(s),OVERLAY_COV)),$(call test_suite_mount_srcs,$(s))))
test_overlay_unmeasured = $(filter-out $(test_overlay_measured),$(foreach s,$(test_suites),$(if $(filter 1,$(call test_suite,$(s),OVERLAY_COV)),,$(call test_suite_mount_srcs,$(s)))))
test_suites_narrowed = $(or $(filter test-fast test-one,$(MAKECMDGOALS)),$(filter command line environment override,$(origin TEST_SUITES)))
# The run's memory in MiB (guard-run's HEAVY_MEMORY), which the test services and the suite share.
test_cap_mib = $(if $(value guard_caps_at),$(guard_cap_mib))
# Each run's labels (LEFTOVERS, below), written as literal words in every command that sets them,
# each value quoted: a dry run (`make -n`) prints the image build as it runs, so the gitleaks block
# reads the context it sends. A shell variable of flags would hide the build's word count. It is the
# block's own shell text (a define, as each code macro here), spliced as code, never as a value.
define test_labels
--label luxarch.test-block=1 --label "luxarch.test-block.run=$$tok" --label "luxarch.test-block.pid=$$$$" --label "luxarch.test-block.pidns=$$ns" --label "luxarch.test-block.boot=$$boot" --label "luxarch.test-block.machine=$$machine" --label "luxarch.test-block.host=$$host"
endef

# LEFTOVERS. Every image and container a run makes is labelled `luxarch.test-block=1`, with its run
# token, its shell's PID and PID namespace, this host's machine id (/etc/machine-id; IOPlatformUUID
# on macOS; the hostname only when neither exists) and boot id, its hostname, and this checkout's
# path; its run directory holds the same in an `owner` file. `make test` first runs `test-reap`,
# which removes only what PROVES it is this checkout's on this host (the machine id: one path can be
# two hosts' checkouts on a shared filesystem, and two hosts can share a docker daemon) and dead:
# from an earlier boot of this host (a reboot, a crash mid-run), or from this PID namespace with a
# shell `kill -0` reports gone ("No such process"). It removes its containers and image (tagged or
# not), its compose project's containers, networks and volumes (a project only when its name is
# `t…-test-<that object's own run token>[-<suite>]`), and its run directory. Anything else labelled
# `luxarch.test-block=1` is listed and left alone. `make test-reap FORCE=1` also removes this
# checkout's leftovers on this host that cannot be proved dead (another PID namespace), but never a
# run `kill -0` proves alive in this one.
test-reap: ## Remove what a dead `make test` of THIS checkout on this host left (FORCE=1: also what cannot be proved dead, never a live run)
	@$(if $(and $(value sq),$(value sqw),$(value img_test)),,$(error REFUSING: the test block builds with the build core's image helpers and quotes every value it splices with its sq and sqw, which this makefile does not define. Paste the build core above it: luxarch --emit build-core))set -u; set -f; \
	co=$(call sq,$(CURDIR)); ns=$$(readlink /proc/self/ns/pid 2>/dev/null || echo none); host=$$(hostname); \
	machine=$$(cat /etc/machine-id 2>/dev/null); [ -n "$$machine" ] || machine=$$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p'); [ -n "$$machine" ] || machine=$$host; \
	boot=$$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.bootsessionuuid 2>/dev/null || echo "$$machine"); \
	force=$(call sq,$(if $(filter test-reap,$(MAKECMDGOALS)),$(FORCE))); [ "$$force" = 1 ] || force=; \
	dead() { case "$$1" in ''|*[!0-9]*) return 1;; esac; case "$$(LC_ALL=C kill -0 "$$1" 2>&1)" in *[Nn]o\ such\ process*) return 0;; esac; return 1; }; \
	alive() { case "$$1" in ''|*[!0-9]*) return 1;; esac; ! dead "$$1"; }; \
	may() { [ "$$4" = "$$co" ] && [ "$$6" = "$$machine" ] || return 1; [ "$$5" = "$$boot" ] || return 0; \
	  if [ "$$2" = "$$ns" ]; then dead "$$1" && return 0; [ -n "$$force" ] && ! alive "$$1"; else [ -n "$$force" ]; fi; }; \
	lab() { docker inspect -f "{{index .Config.Labels \"luxarch.test-block.$$1\"}}" "$$2" 2>/dev/null; }; \
	gone=; kept=; \
	for x in $$(docker ps -aq --filter label=luxarch.test-block=1 | sed 's/^/c:/'; docker images -a -q --filter label=luxarch.test-block=1 | sed 's/^/i:/'); do \
	  k=$${x%%:*}; id=$${x#*:}; \
	  if may "$$(lab pid "$$id")" "$$(lab pidns "$$id")" - "$$(lab checkout "$$id")" "$$(lab boot "$$id")" "$$(lab machine "$$id")"; then \
	    run=$$(lab run "$$id"); proj=$$(lab project "$$id"); \
	    case "$$run" in ''|*[!a-z0-9]*) run=; proj=;; esac; \
	    case "$$proj" in t*-test-"$$run"|t*-test-"$$run"-*) ;; *) proj=;; esac; \
	    if [ -n "$$proj" ]; then \
	      for c in $$(docker ps -aq --filter "label=com.docker.compose.project=$$proj"); do docker rm -fv "$$c" >/dev/null 2>&1; done; \
	      for n in $$(docker network ls -q --filter "label=com.docker.compose.project=$$proj"); do docker network rm "$$n" >/dev/null 2>&1; done; \
	      for v in $$(docker volume ls -q --filter "label=com.docker.compose.project=$$proj"); do docker volume rm "$$v" >/dev/null 2>&1; done; fi; \
	    if [ "$$k" = c ]; then docker rm -fv "$$id" >/dev/null 2>&1; else \
	      [ -z "$$run" ] || for c in $$(docker ps -aq --filter "label=luxarch.test-block.run=$$run" --filter "label=luxarch.test-block.checkout=$$co"); do docker rm -fv "$$c" >/dev/null 2>&1; done; \
	      docker rmi -f "$$id" >/dev/null 2>&1; fi; gone="$$gone $$id"; \
	  else kept="$$kept $$id"; fi; done; \
	set +f; for d in "$${TMPDIR:-/tmp}"/luxarch-test.*; do \
	  [ -d "$$d" ] && [ -O "$$d" ] && [ -f "$$d/owner" ] || continue; \
	  opid=; ons=; oco=; oboot=; omachine=; { read -r opid; read -r ons; read -r oco; read -r oboot; read -r omachine; } < "$$d/owner"; \
	  if may "$$opid" "$$ons" - "$$oco" "$$oboot" "$$omachine"; then rm -rf "$$d"; gone="$$gone $${d##*/}"; fi; done; set -f; \
	[ -z "$$gone" ] || printf 'test-reap: removed what a dead run of this checkout left%s:%s\n' "$${force:+ (FORCE)}" "$$gone"; \
	[ -z "$$kept" ] || printf 'test-reap: leftovers from other runs, left alone:%s (their own checkout'"'"'s make test-reap removes a dead run'"'"'s; FORCE=1 there also what cannot be proved dead)\n' "$$kept"

# How the run stops. Every docker step runs in the background and the shell WAITS for it, so a
# signal runs the trap at once, whatever the step does with its own copy; the trap records it in a
# sticky file and sends SIGTERM to the step's whole process tree (`docker compose` runs its plugin as
# a child, which the CLI does not pass a SIGTERM to), and nothing starts after it: the run exits 130
# (INT) or 143 (TERM) and no later suite begins. A SIGTERM sent to make alone reaches the suite the
# same way. Only that stop file says the run was stopped: a suite that exits 128+ by itself is a
# failed suite, and the next suite still runs.
test: test-reap ## THE suite (each of TEST_SUITES in turn): its own test image, an isolated stack of real services, coverage ratchet
	@$(if $(and $(value sq),$(value sqw),$(value img_test)),,$(error REFUSING: the test block builds with the build core's image helpers and quotes every value it splices with its sq and sqw, which this makefile does not define. Paste the build core above it: luxarch --emit build-core))set -u; set -f; \
	co=$(call sq,$(CURDIR)); ns=$$(readlink /proc/self/ns/pid 2>/dev/null || echo none); host=$$(hostname); \
	machine=$$(cat /etc/machine-id 2>/dev/null); [ -n "$$machine" ] || machine=$$(ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p'); [ -n "$$machine" ] || machine=$$host; \
	boot=$$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.bootsessionuuid 2>/dev/null || echo "$$machine"); \
	one=$(call sq,$(if $(filter default,$(origin MAKECMDGOALS)),$(if $(filter test,$(MAKECMDGOALS)),,$(filter test-one,$(MAKECMDGOALS))))); \
	if [ -n "$$one" ]; then suites=$(call sq,$(strip $(TEST_SUITES))); suite=$(call sq,$(strip $(SUITE))); \
	  if [ -z "$$suites" ]; then [ -z "$$suite" ] || { printf 'REFUSING: SUITE is %s, and this repo runs one suite (TEST_SUITES is empty): make test-one FILES=<test files>, with no SUITE\n' "$$suite"; exit 2; }; \
	  else [ -z "$$suite" ] || case " $$suites " in (*" $$suite "*) ;; (*) suite=" ";; esac; case "$$suite" in (*[[:space:]]*) printf 'REFUSING: SUITE is %s: name one suite of TEST_SUITES (%s); empty runs the first\n' $(call sq,$(SUITE)) "$$suites"; exit 2;; esac; fi; \
	  files=$(call sq,$(strip $(FILES))); top=$$(CDPATH= cd -P -- $(call sq,$(CURDIR)) && pwd -P) || exit 2; wdir=$(call sq,$(CURDIR)/$(call test_suite,$(firstword $(test_suites)),WORKDIR)); \
	  [ -n "$$files" ] || { echo "REFUSING: make test-one runs only the test files FILES names, and FILES is empty: make test-one FILES='tests/test_x.py [more]'"; exit 2; }; \
	  for f in $$files; do t=$${f%%::*}; bad=; case "$$f" in (-*|/*|*[!]A-Za-z0-9._/:[-]*) bad=1;; esac; case "/$$t/" in (*/../*|*/./*) bad=1;; esac; \
	    if [ -z "$$bad" ]; then if [ -e "$$wdir/$$t" ] && [ ! -L "$$wdir/$$t" ]; then d=$$wdir/$$t; [ -d "$$d" ] || d=$$(dirname -- "$$d"); d=$$(CDPATH= cd -P -- "$$d" 2>/dev/null && pwd -P) || d=; case "$$d/" in ("$$top"/*) ;; (*) bad=1;; esac; else bad=1; fi; fi; \
	    [ -z "$$bad" ] || { printf 'REFUSING: FILES holds %s: each is a test file or directory of this checkout, from the suite'"'"'s directory (%s), or its node id (tests/test_x.py::test_y), with no option, no .. and no symlink\n' "$$f" $(call sq,$(call test_suite,$(firstword $(test_suites)),WORKDIR)); exit 2; }; done; \
	  PYTEST_ARGS="$$files$${PYTEST_ARGS:+ $$PYTEST_ARGS}"; export PYTEST_ARGS; else files=; fi; \
	ow=; nw=; set -- $${PYTEST_ARGS:-}; while [ $$# -gt 0 ]; do case "$$1" in (-n|--numprocesses|--maxprocesses) ow="$$ow $$1 $${2:-}"; shift; [ $$# -eq 0 ] || shift;; (-n?*|--numprocesses=*|--maxprocesses=*) ow="$$ow $$1"; shift;; (*) nw=1; shift;; esac; done; \
	[ -z "$$ow" ] || { if [ -n "$$nw" ]; then printf 'PYTEST_ARGS:%s sets workers, which the block sizes itself from the suite container'"'"'s caps (TEST_WORKERS): not used\n' "$$ow"; else printf 'PYTEST_ARGS:%s sets workers only, which the block sizes itself from the suite container'"'"'s caps (TEST_WORKERS): not used, and this is the whole suite\n' "$$ow"; PYTEST_ARGS=; fi; }; \
	away=; stay=$(call sq,$(filter test-fast,$(MAKECMDGOALS))$(findstring command,$(origin TEST_SUITES))$(findstring environment,$(origin TEST_SUITES))); \
	if [ -z "$${LUXARCH_THERE:-}$$stay" ] && command -v python3 >/dev/null 2>&1; then \
	  if [ -z "$$one" ]; then [ -n "$${PYTEST_ARGS:-}" ] || away=1; elif [ "$$PYTEST_ARGS" = "$$files" ]; then set -- $$files; if [ $$# -ge $(call sq,$(TEST_REMOTE_FILES)) ] 2>/dev/null; then away=1; elif [ $$# -ge $(call sq,$(TEST_OURS_FILES)) ] 2>/dev/null; then away=--ours; fi; fi; fi; \
	ours=$${away#1}; if [ -n "$$away" ]; then away=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || away=; away=$${away%/*/*}/.luxarch-remote/remote_run.py; [ -f "$$away" ] || away=; fi; \
	[ -z "$$ours" ] || [ -z "$$away" ] || grep -q -e "$$ours" "$$away" || away=; \
	if [ -n "$$away" ]; then sv=$(call sq,$(sort $(foreach s,$(test_suites),$(call test_suite,$(s),SERVICES)))); set --; im=; \
	  [ -z "$$sv" ] || im=$$($(call sqw,$(TEST_COMPOSE)) --env-file $(call sq,$(or $(TEST_ENV_FILE),/dev/null)) --profile $(call sq,$(TEST_PROFILE)) config --no-env-resolution --no-consistency --images $$sv 2>/dev/null) || { echo "remote-run: not run there: compose cannot name the images of the test services ($$sv)"; away=; }; fi; \
	if [ -n "$$away" ]; then for i in $$(printf '%s\n' "$$im" | sort -u); do \
	    case "$${i%%/*}" in ("$$i"|docker.io|ghcr.io|gcr.io|quay.io) ;; (*.*|*:*) set -- "$$@" --image "$$i";; esac; done; \
	  [ -z "$$ours" ] || set -- "$$ours" "$$@"; set -- "$$@" --goals $(call sq,$(MAKECMDGOALS)) --makefiles $(call sq,$(if $(LUXARCH_THERE),,$(strip $(MAKEFILE_LIST)))); \
	  if [ -z "$$one" ]; then set -- "$$@" test; else set -- "$$@" test-one "FILES=$$files"; [ -z "$$suite" ] || set -- "$$@" "SUITE=$$suite"; fi; \
	  python3 "$$away" "$$@" & kid=$$!; trap 'kill -TERM "$$kid"; while kill -0 "$$kid" 2>/dev/null; do wait "$$kid"; done; exit 143' HUP INT TERM; \
	  c=0; wait "$$kid" || c=$$?; trap - HUP INT TERM; case "$$c" in (1|75|126|127) ;; (*) exit "$$c";; esac; fi; \
	$(if $(value guard_caps),,$(error REFUSING: the suite runs under the guard-run block's memory and CPU caps (v6), which this makefile does not define: re-emit luxarch --emit guard-run above it))\
	unready() { case "$${LUXARCH_THERE:-}" in (/*) : > "$$LUXARCH_THERE";; esac; }; \
	D=$$(mktemp -d "$${TMPDIR:-/tmp}/luxarch-test.XXXXXXXXXXXX") || { echo "REFUSING: could not make this run's directory"; exit 2; }; \
	tok=$$(basename "$$D" | sed 's/^luxarch-test\.//' | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9'); \
	[ $${#tok} -ge 8 ] || { echo "REFUSING: could not make a unique name for this run"; rm -rf "$$D"; exit 2; }; \
	printf '%s\n%s\n%s\n%s\n%s\n' "$$$$" "$$ns" "$$co" "$$boot" "$$machine" > "$$D/owner" || { rm -rf "$$D"; exit 2; }; \
	[ -z $(call sq,$(TEST_ENV_FILE)) ] || [ -f $(call sq,$(TEST_ENV_FILE)) ] || { printf 'REFUSING: TEST_ENV_FILE is %s, which this checkout does not have: compose would fail on interpolation. Commit it (test-suite.env), or set TEST_ENV_FILE to a committed file\n' $(call sq,$(TEST_ENV_FILE)); rm -rf "$$D"; exit 2; }; \
	[ $(words $(test_suite_floors)) = $(words $(sort $(test_suite_floors))) ] || { printf 'REFUSING: two suites would share one coverage floor (%s): give each its own <suite>_TEST_FLOOR\n' $(call sq,$(foreach s,$(test_suites),$(s)=$(call test_suite,$(s),FLOOR))); rm -rf "$$D"; exit 2; }; \
	[ -z $(call sq,$(findstring %,$(foreach s,$(test_suites),$(call test_suite,$(s),MOUNTS)))) ] || { echo 'REFUSING: a TEST_MOUNTS path holds %, which make reads as a pattern: each path is letters, digits and ._/@+-'; rm -rf "$$D"; exit 2; }; \
	[ -n $(call sq,$(strip $(test_suites_narrowed))) ] || [ -z $(call sq,$(strip $(test_overlay_unmeasured))) ] || { printf 'REFUSING: no suite measures the overlay %s, and every suite mounting it leaves it out of its coverage: set <suite>_TEST_OVERLAY_COV := 1 on the suite holding its tests\n' $(call sq,$(strip $(test_overlay_unmeasured))); rm -rf "$$D"; exit 2; }; \
	[ $(words $(test_overlay_measured)) = $(words $(sort $(test_overlay_measured))) ] || { printf 'REFUSING: two suites measure one overlay (%s): it counts in one ratchet, so set <suite>_TEST_OVERLAY_COV := 1 on one suite only\n' $(call sq,$(strip $(test_overlay_measured))); rm -rf "$$D"; exit 2; }; \
	case "$${PYTEST_ARGS:-}" in (*noconftest*|*confcutdir*|*luxarch_test_db*|@*|*[[:space:]=]@*) printf 'REFUSING: PYTEST_ARGS is %s: --noconftest, --confcutdir, a @file of arguments or a luxarch_test_db plugin name runs the suite without the test-db-bound block'"'"'s conftest or plugin, which judge where it connects\n' "$$PYTEST_ARGS"; rm -rf "$$D"; exit 2;; esac; \
	stop="$$D/stop"; kid=; insuite=; nolint=; fast=$(if $(filter default,$(origin MAKECMDGOALS)),$(if $(filter test,$(MAKECMDGOALS)),,$(if $(filter test-fast test-one,$(MAKECMDGOALS)),1))); \
	kids() { p=$$1; if command -v pgrep >/dev/null 2>&1; then pgrep -P "$$p"; else set +f; for f in /proc/[0-9]*/stat; do read -r l < "$$f" 2>/dev/null || continue; set -- $${l##*)}; [ "$${2:-}" = "$$p" ] && { c=$${f#/proc/}; echo "$${c%/stat}"; }; done; set -f; fi; }; \
	tree() { for c in $$(kids "$$1"); do tree "$$c"; done; kill -TERM "$$1" 2>/dev/null; }; \
	trap 'trap "" HUP INT TERM; rm -rf "$$D"' EXIT; \
	clean() { cs=$$(git -c core.fsmonitor=false status --porcelain --untracked-files=all 2>/dev/null 8<&- 9<&-) && [ -z "$$cs" ] && git rev-parse -q --verify HEAD 2>/dev/null; }; \
	mapc=; tmap=; [ -n "$$fast" ] || { tmap=1; mapc=$$(clean) || mapc=; }; \
	trap 'echo 130 > "$$stop"; [ -z "$$kid" ] || { [ -n "$$insuite" ] && kill -TERM "$$kid" 2>/dev/null || tree "$$kid"; }' INT; \
	trap 'echo 143 > "$$stop"; [ -z "$$kid" ] || { [ -n "$$insuite" ] && kill -TERM "$$kid" 2>/dev/null || tree "$$kid"; }' TERM; \
	halt() { [ ! -s "$$stop" ] || exit "$$(cat "$$stop")"; }; \
	bg() { "$$@" & kid=$$!; while wait "$$kid"; r=$$?; kill -0 "$$kid" 2>/dev/null; do :; done; kid=; halt; return "$$r"; }; \
	bgin() { f=$$1; shift; "$$@" < "$$f" & kid=$$!; while wait "$$kid"; r=$$?; kill -0 "$$kid" 2>/dev/null; do :; done; kid=; halt; return "$$r"; }; \
	there() { case "$${LUXARCH_THERE:-}" in (/*) return 0;; esac; return 1; }; \
	alone() { ( umask 077; mkdir "$$1" ) 2>/dev/null; [ -d "$$1" ] && [ ! -L "$$1" ] && [ -O "$$1" ] || return 1; case "$$1:$$(LC_ALL=C ls -ld "$$1")" in (/*:d???--[-S]---[!+]*) ;; (*) return 1;; esac; }; \
	safe() { w=$$(LC_ALL=C ls -ldnL "$$1/." 2>/dev/null | { read -r m _ u _; printf '%s:%s' "$$m" "$$u"; }); case "$$w" in (*:0|*:"$$(id -u)") ;; (*) return 1;; esac; case "$$w" in (d????????[tT]*|d????-??-?*) return 0;; esac; return 1; }; \
	logs() { ld=$${LUXARCH_TEST_LOGS:-}; [ -n "$$ld" ] || { ! there || return 0; ld=$${TMPDIR:-/tmp}/luxarch-test-logs-$$(id -u); }; lf=$$D/$$p.log; \
	  { ( trap - HUP INT TERM; ids=$$(dc ps -a -q) && [ -n "$$ids" ] || exit 0; \
	      { [ -n "$${LUXARCH_TEST_LOGS:-}" ] || safe "$${TMPDIR:-/tmp}"; } && alone "$$ld" || { : > "$$lf.no"; exit 0; }; \
	      find "$$ld/." -maxdepth 1 -type f -name 'luxarch-test-log.*' -mtime +6 -exec rm -f {} +; \
	      ls -t "$$ld/." | { k=1; while read -r f; do case "$$f" in (luxarch-test-log.*[!A-Za-z0-9_]*|luxarch-test-log.) continue;; (luxarch-test-log.*) ;; (*) continue;; esac; [ -f "$$ld/$$f" ] || continue; k=$$((k + 1)); [ "$$k" -le 50 ] || rm -f "$$ld/$$f"; done; }; \
	      f=$$(umask 077; mktemp "$$ld/luxarch-test-log.XXXXXXXXXXXX") && printf '%s\n' "$$f" > "$$lf" || { : > "$$lf.no"; exit 0; }; \
	      { for w in "$$@"; do w=$${w#--env-file=}; if [ -f "$$w" ]; then cat "$$w"; echo; else printf '%s\n' "$$w"; fi; done; \
	        docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}{{range .Config.Cmd}}{{println .}}{{end}}' $$ids; \
	        printf '%s\n' '-- the logs of the test services --' "$$p"; dc logs --no-color --timestamps --tail 2000 2>&1; } \
	        | LC_ALL=C awk "$$LUXARCH_TEST_LOGS_AWK" | tail -c 4194304 > "$$f" && [ -s "$$f" ] && : > "$$lf.kept" ); : > "$$lf.done"; } </dev/null >/dev/null 2>&1 8<&- 9<&- & lp=$$!; \
	  n=0; while [ ! -e "$$lf.done" ] && kill -0 "$$lp" 2>/dev/null && [ "$$n" -lt 20 ]; do sleep 1; n=$$((n + 1)); done; \
	  late=; [ -e "$$lf.done" ] || { late=1; tree "$$lp"; echo '      the logs of the test services were not kept: docker did not give them in 20 seconds'; }; [ ! -e "$$lf.no" ] || printf '      the logs of the test services were not kept: %s is not a folder that this user made and nobody else can enter or replace\n' "$$ld"; [ -s "$$lf" ] || return 0; \
	  if [ -z "$$late" ] && [ -e "$$lf.kept" ]; then there || printf '      the logs of the test services: %s\n      (only you can read it; it may hold secrets and test rows: do not paste it or attach it)\n' "$$(cat "$$lf")"; \
	  else rm -f "$$(cat "$$lf")"; [ -n "$$late" ] || echo '      the logs of the test services were not kept: they could not be written'; fi; }; \
	run=t$$(printf '%s' $(call sq,$(notdir $(CURDIR))) | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')-test-$$tok; \
	mkdir "$$D/cfg" && chmod 711 "$$D/cfg" || exit 2; \
	bg docker run --rm --init $(guard_caps) $(test_labels) --label "luxarch.test-block.checkout=$$co" -v $(call sq,$(CURDIR)):/repo $(call sq,$(LUXLINT)) --emit-config pytest > "$$D/cfg/pytest.ini" || { [ -f $(call sq,$(CURDIR)/test-suite.pytest.ini) ] && ! docker image inspect $(call sq,$(LUXLINT)) >/dev/null 2>&1 || exit 2; nolint=1; \
	  cp $(call sq,$(CURDIR)/test-suite.pytest.ini) "$$D/cfg/pytest.ini" || exit 2; echo "test: the luxlint image cannot be pulled, so pytest reads the committed test-suite.pytest.ini"; }; \
	[ -n "$$nolint" ] || [ ! -f $(call sq,$(CURDIR)/test-suite.pytest.ini) ] || cmp -s $(call sq,$(CURDIR)/test-suite.pytest.ini) "$$D/cfg/pytest.ini" \
	  || { printf 'REFUSING: test-suite.pytest.ini is not the canonical pytest config, so a clone without the luxlint image would test by other settings. Write it again from the luxlint image and commit it: %s --emit-config pytest > test-suite.pytest.ini\n' $(call sq,$(LUXLINT)); exit 2; }; \
	chmod 644 "$$D/cfg/pytest.ini"; mkdir "$$D/cfg/py" && chmod 755 "$$D/cfg/py" || exit 2; failed=; \
	printf '%s\n' '"""The test block: how many pytest-xdist workers the caps of this container allow, as pytest words."""' 'import os' 'import sys' 'from importlib.util import find_spec' '' '' 'def _words(path):' '    try:' '        with open(path, encoding="ascii") as f:' '            return f.read().split()' '    except OSError:' '        return []' '' '' 'def _files(words):' '    found = set()' '    for word in words.split():' '        path = os.path.normpath(word.split("::", 1)[0])' '        if not os.path.isdir(path):' '            found.add(path)' '        for d, _, names in os.walk(path):' '            found.update(os.path.join(d, x) for x in names if x.endswith(".py") and (x.startswith("test_") or x.endswith("_test.py")))' '    return len(found)' '' '' 'def _workers(want, mib=800, words=""):' '    n = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else os.cpu_count() or 1' '    why = [f"{n} CPUs"]' '    q = _words("/sys/fs/cgroup/cpu.max") or _words("/sys/fs/cgroup/cpu/cpu.cfs_quota_us") + _words("/sys/fs/cgroup/cpu/cpu.cfs_period_us")' '    if len(q) == 2 and q[0].isdigit() and q[1].isdigit() and int(q[1]) > 0:' '        c = max(-(-int(q[0]) // int(q[1])), 1)' '        why.append(f"a CPU quota of {c}")' '        n = min(n, c)' '    m = _words("/sys/fs/cgroup/memory.max") or _words("/sys/fs/cgroup/memory/memory.limit_in_bytes")' '    if m and m[0].isdigit() and int(m[0]) < 1 << 60:' '        k = max(int(m[0]) // (mib << 20), 1)' '        why.append(f"a memory cap for {k} at {mib} MiB each")' '        n = min(n, k)' '    if want != "auto":' '        why.append(f"TEST_WORKERS {want}")' '        n = min(n, int(want))' '    if words:' '        t = _files(words)' '        why.append(f"{t} test file" if t == 1 else f"{t} test files")' '        n = min(n, t)' '    return max(n, 1), ", ".join(why)' '' '' 'def main():' '    n, why = _workers(os.environ.get("LUXARCH_TEST_WORKERS", "auto"), int(os.environ.get("LUXARCH_TEST_WORKER_MIB", "800")), os.environ.get("LUXARCH_TEST_FILES", ""))' '    if n > 1:' '        sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "py"))' '        from luxarch_worker_redis import fit' '' '        n, more = fit(os.environ, n)' '        why += more' '    xdist = find_spec("xdist") is not None' '    if n > 1 and not xdist:' '        print(f"FAIL  the suite runs on {n} pytest-xdist workers ({why}), and the test image has no pytest-xdist: add it to the dev dependency group", file=sys.stderr)' '        return 4' '    many = "s" if n > 1 else ""' '    print(f"suite: {n} worker{many} ({why})", file=sys.stderr)' '    print(f"-n {n} -p luxarch_worker_redis -p luxarch_cov_worker" if n > 1 else "-n 0" if xdist else "")' '    return 0' '' '' 'if __name__ == "__main__":' '    sys.exit(main())' > "$$D/cfg/luxarch_workers.py" && chmod 644 "$$D/cfg/luxarch_workers.py" || exit 2; \
	printf '%s\n' "$$LUXARCH_TEST_AFFECTED_PY" > "$$D/cfg/luxarch_affected.py" && chmod 644 "$$D/cfg/luxarch_affected.py" || exit 2; \
	printf '%s\n' '"""The test block: coverage.py in each pytest-xdist worker, from its first import, as coverage run measures the controller."""' 'import os' '' 'import coverage' 'import pytest' '' '_cov = None' 'if os.environ.get("PYTEST_XDIST_WORKER") and coverage.Coverage.current() is None:' '    _omit = [w for w in os.environ.get("LUXARCH_TEST_OMIT", "").split(",") if w]' '    _cov = coverage.Coverage(branch=True, source=os.environ["LUXARCH_TEST_COV"].split(","), omit=_omit or None, data_suffix=True)' '    _cov.start()' '' '' '@pytest.hookimpl(trylast=True)' 'def pytest_unconfigure(config):' '    if _cov is not None:' '        _cov.stop()' '        _cov.save()' > "$$D/cfg/py/luxarch_cov_worker.py" && chmod 644 "$$D/cfg/py/luxarch_cov_worker.py" || exit 2; \
	printf '%s\n' "$$LUXARCH_TEST_MAP_PY" > "$$D/cfg/py/luxarch_test_map.py" && chmod 644 "$$D/cfg/py/luxarch_test_map.py" || exit 2; \
	printf '%s\n' "$$LUXARCH_TEST_REDIS_PY" > "$$D/cfg/py/luxarch_worker_redis.py" && chmod 644 "$$D/cfg/py/luxarch_worker_redis.py" || exit 2; \
	[ -n "$$fast" ] || ! tm=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || [ ! -f "$$tm/luxarch-test-map.json" ] \
	  || { cp "$$tm/luxarch-test-map.json" "$$D/cfg/py/luxarch_test_times.json" && chmod 644 "$$D/cfg/py/luxarch_test_times.json"; } || exit 2; \
	$(foreach s,$(test_suites),insuite=1; ( \
	  p="$$run"$(if $(filter -,$(s)),,-$$(printf '%s' $(call sq,$(s)) | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')); out="$$D/$$p"; \
	  img=$(call sq,$(call img_test,$(call test_suite_image,$(s))))-"$$tok"; \
	  dc() { $(call sqw,$(TEST_COMPOSE)) -p "$$p" --env-file $(call sq,$(or $(TEST_ENV_FILE),/dev/null)) --profile $(call sq,$(TEST_PROFILE)) "$$@"; }; \
	  ran=$(if $(strip $(call test_suite,$(s),SERVICES)),,1); keep() { logs $(call sqw,$(call test_suite,$(s),ENV)); }; \
	  trap 'x=$$?; trap "" HUP INT TERM; [ "$$x" = 0 ] || [ -n "$$ran" ] || keep; ok=; for t in 1 2 3; do ( trap - HUP INT TERM; dc down --volumes --remove-orphans ) >/dev/null 2>&1; ( trap - HUP INT TERM; exec docker network rm "$$p-suite" ) >/dev/null 2>&1; [ -z "$$(trap - HUP INT TERM; docker network ls -q --filter "label=com.docker.compose.project=$$p"; docker volume ls -q --filter "label=com.docker.compose.project=$$p")" ] && { ok=1; break; }; done; if [ -n "$$ok" ]; then ( trap - HUP INT TERM; exec docker rmi -f "$$img" ) >/dev/null 2>&1; else printf "FAIL  the test stack %s did not come down (its networks or volumes remain): make test-reap removes it once they are free\n" "$$p"; exit 1; fi' EXIT; \
	  trap '[ -z "$$kid" ] || tree "$$kid"' TERM; \
	  mkdir "$$out" && chmod 733 "$$out" || exit 2; \
	  wm=$(call sq,$(strip $(call test_suite,$(s),WORKER_MIB))); case "$$wm" in ([89][0-9][0-9]|[123][0-9][0-9][0-9]|40[0-8][0-9]|409[0-6]) ;; (*) printf 'REFUSING: %s is %s: the MiB one worker needs at its peak, from 800 to 4096\n' $(call sq,$(call test_suite_var,$(s),WORKER_MIB)) "$$wm"; exit 2;; esac; \
	  wk=$(call sq,$(strip $(call test_suite,$(s),WORKERS))); case "$$wk" in (auto) ;; (''|0*|*[!0-9]*) printf 'REFUSING: %s is %s: auto (as many pytest-xdist workers as the suite container'"'"'s CPU and memory caps allow) or the most workers, a whole number from 1\n' $(call sq,$(call test_suite_var,$(s),WORKERS)) "$$wk"; exit 2;; esac; \
	  mig=$(call sq,$(call test_suite,$(s),MIGRATIONS)); mig=$${mig%/}; \
	  if [ -n "$$mig" ]; then case "/$$mig/" in (//*|*/../*|*/./*) mig=;; esac; case "$$mig" in (migrations|*/migrations) ;; (*) mig=;; esac; \
	    [ -n "$$mig" ] && [ -d $(call sq,$(CURDIR)/$(call test_suite,$(s),WORKDIR))/"$$mig" ] \
	      || { printf 'REFUSING: %s is %s: name the directory of the migration tests under %s, its last part migrations (tests/migrations)\n' $(call sq,$(call test_suite_var,$(s),MIGRATIONS)) $(call sq,$(call test_suite,$(s),MIGRATIONS)) $(call sq,$(call test_suite,$(s),WORKDIR)); exit 2; }; fi; \
	  wd=$$(printf '%s\n' /repo/$(call sq,$(call test_suite,$(s),WORKDIR)) | sed -e 's#//*#/#g' -e ':a' -e 's#/\./#/#' -e 'ta' -e 's#/\.$$##' -e 's#/$$##'); own=$(call sq,$(filter 1,$(call test_suite,$(s),OVERLAY_COV))); mnt=; omit=; set -- $(call sqw,$(call test_suite,$(s),MOUNTS)); \
	  while [ $$# -gt 0 ]; do \
	    m=$${2:-}; src=$${m%%:*}; dst=$${m#*:}; opt=$${dst#*:}; [ "$$opt" != "$$dst" ] || opt=; dst=$${dst%%:*}; \
	    src=$$(printf '%s\n' "$$src" | sed -e 's#//*#/#g' -e ':a' -e 's#/\./#/#' -e 'ta' -e 's#/\.$$##' -e 's#\(.\)/$$#\1#'); \
	    dst=$$(printf '%s\n' "$$dst" | sed -e 's#//*#/#g' -e ':b' -e 's#/\./#/#' -e 'tb' -e 's#/\.$$##' -e 's#\(.\)/$$#\1#'); bad=; \
	    [ "$$1" = -v ] || bad=1; case "$$opt" in (''|ro) ;; (*) bad=1;; esac; case "$$src$$dst" in (*[!A-Za-z0-9._/@+-]*) bad=1;; esac; \
	    case "$$src" in (/*) ;; (*) bad=1;; esac; case "$$dst/" in ("$$wd"/?*/) ;; (*) bad=1;; esac; case "/$$src/ /$$dst/" in (*/../*) bad=1;; esac; \
	    [ -z "$$bad" ] || { printf 'REFUSING: %s takes -v <host path>:<path under %s>[:ro] pairs, each path of letters, digits and ._/@+- (the [shared] overlay: $$(call shared_overlay,%s/app)); %s %s is not one\n' $(call sq,$(call test_suite_var,$(s),MOUNTS)) "$$wd" "$$wd" "$$1" "$$m"; exit 2; }; \
	    ph=$(call sq,$(CURDIR))/"$${dst#/repo/}"; \
	    [ -e "$$ph" ] || [ -L "$$ph" ] || { printf 'REFUSING: %s mounts over %s, which this checkout does not have: docker cannot make a mount point inside the read-only /repo. Commit the placeholder (a directory: an empty __init__.py in it, as git keeps no empty directory)\n' $(call sq,$(call test_suite_var,$(s),MOUNTS)) "$${dst#/repo/}"; exit 2; }; \
	    if [ ! -L "$$ph" ] && { { [ -f "$$ph" ] && [ ! -s "$$ph" ]; } || { [ -d "$$ph" ] && [ -f "$$ph/__init__.py" ] && [ -z "$$(find "$$ph" \( -name '*.py' -o -name '*.pyw' \) ! \( -name __init__.py -size 0 \) | head -n 1)" ]; }; }; then :; else \
	      printf 'REFUSING: %s mounts over %s, which is not a placeholder: the overlay replaces a 0-byte file, or a package holding an empty __init__.py and no other .py or .pyw, never code of the suite'"'"'s own\n' $(call sq,$(call test_suite_var,$(s),MOUNTS)) "$${dst#/repo/}"; exit 2; fi; \
	    if [ -n "$$own" ]; then root=; for c in $$(printf '%s' $(call sq,$(call test_suite,$(s),COV)) | tr ',' ' '); do c=$${c#./}; c=$${c%/}; [ "$$c" != . ] || c=; \
	      if [ -z "$$c" ] || [ -d $(call sq,$(CURDIR))$${wd#/repo}/"$$c" ]; then case "$$dst/" in ("$$wd$${c:+/$$c}"/*) root=$$wd$${c:+/$$c};; esac; \
	      else cp=$$(printf '%s' "$$c" | tr . /); case "$$dst/" in (*/"$$cp"/*) d2=$$dst/; root=$${d2%%/"$$cp"/*}/$$cp;; esac; fi; done; \
	    [ -n "$$root" ] || { printf 'REFUSING: %s measures its overlay, so each mount lands under a package it measures (%s); %s does not\n' $(call sq,$(call test_suite_var,$(s),OVERLAY_COV)) $(call sq,$(call test_suite,$(s),COV)) "$$dst"; exit 2; }; \
	    [ -e "$$src" ] || { printf 'REFUSING: %s measures the overlay %s, which does not exist\n' $(call sq,$(call test_suite_var,$(s),OVERLAY_COV)) "$$src"; exit 2; }; \
	    rel=$${dst#"$$root"/}; q=$$root; last=; nopkg=; for x in $$(printf '%s' "$$rel" | tr '/' ' '); do [ -z "$$last" ] || { q=$$q/$$last; [ -f $(call sq,$(CURDIR))/"$${q#/repo/}"/__init__.py ] || nopkg="$$nopkg $${q#/repo/}"; }; last=$$x; done; \
	    [ ! -d "$$src" ] || nopkg="$$nopkg$$(find "$$src" -type d ! -name __pycache__ | while read -r d; do [ -f "$$d/__init__.py" ] || [ -z "$$(find "$$d" \( -name '*.py' -o -name '*.pyw' \) | head -n 1)" ] || printf ' %s' "$$d"; done)"; \
	    [ -z "$$nopkg" ] || { printf 'REFUSING: %s measures its overlay, and coverage walks a package only through directories holding an __init__.py, so it would never report the code under%s: give each one an __init__.py\n' $(call sq,$(call test_suite_var,$(s),OVERLAY_COV)) "$$nopkg"; exit 2; }; fi; \
	    mnt="$$mnt -v $$src:$$dst$${opt:+:$$opt}"; [ -n "$$own" ] || omit="$$omit,$$dst,$$dst/*"; shift 2; done; omit=$${omit#,}; \
	  $(if $(filter -,$(s)),,printf '── suite %s (%s)\n' $(call sq,$(s)) $(call sq,$(call test_suite,$(s),WORKDIR));) \
	  bg docker build --load --target test $(test_labels) --label "luxarch.test-block.checkout=$$co" --label "luxarch.test-block.project=$$p" $(call sqw,$(BUILD_ARGS)) --build-arg BUILD_COMMIT=test --build-arg BUILD_TIMESTAMP=1970-01-01T00:00:00Z --build-arg $(call sq,OS_UPGRADE_DATE=$(OS_UPGRADE_DATE)) -f $(call sq,$(call img_dockerfile,$(call test_suite_image,$(s)))) -t "$$img" $(call sq,$(call img_context,$(call test_suite_image,$(s)))) >/dev/null \
	    || { unready; printf 'FAIL  the test image did not build: the test stage of %s\n' $(call sq,$(call img_dockerfile,$(call test_suite_image,$(s)))); exit 1; }; \
	  nx=; for w in $(call sqw,$(call test_suite,$(s),ENV)); do v=; if [ -n "$$nx" ]; then v=$$w; else case "$$w" in (-e|--env|--env-file) nx=$$w; continue;; (--env-file=*) nx=--env-file; v=$${w#*=};; (--env=*) nx=--env; v=$${w#*=};; (-e?*) nx=-e; v=$${w#-e};; \
	    (*) printf 'REFUSING: %s holds %s: TEST_ENV is the suite'"'"'s environment and nothing else: -e NAME=value and --env-file <file> (or their = forms). Any other docker option could join another network or reach the host and undo the suite'"'"'s isolation\n' $(call sq,$(call test_suite_var,$(s),ENV)) "$$w"; exit 2;; esac; fi; \
	    if [ "$$nx" = --env-file ]; then case "$$v" in (/*|..|../*|*/..|*/../*|*'$$'*) bad=1;; (*) bad=; d=$$(CDPATH= cd -P -- "$$(dirname -- "$$v")" 2>/dev/null && pwd -P) || d=; case "$$d/" in ("$$(pwd -P)"/*) ;; (*) bad=1;; esac; [ ! -L "$$v" ] || bad=1;; esac; \
	      [ -z "$$bad" ] || { printf 'REFUSING: %s hands the suite --env-file %s: the file must be in this checkout, named without a $$: the suite gets only values this repository holds\n' $(call sq,$(call test_suite_var,$(s),ENV)) "$$v"; exit 2; }; \
	    else case "$$v" in (*=*) ;; (*) printf 'REFUSING: %s holds %s %s with no =: a bare name copies that variable from the caller'"'"'s environment into the suite; write -e NAME=value\n' $(call sq,$(call test_suite_var,$(s),ENV)) "$$nx" "$$v"; exit 2;; esac; fi; nx=; done; \
	  [ -z "$$nx" ] || { printf 'REFUSING: %s ends with an option and no value\n' $(call sq,$(call test_suite_var,$(s),ENV)); exit 2; }; \
	  bg docker network create --internal -o com.docker.network.bridge.inhibit_ipv4=true $(test_labels) --label "luxarch.test-block.checkout=$$co" --label "com.docker.compose.project=$$p" "$$p-suite" >/dev/null \
	    || { printf 'FAIL  could not create the suite network %s\n' "$$p-suite"; exit 1; }; \
	  cap=$(call sq,$(test_cap_mib)); smib=$$cap; \
	  if [ -n $(call sq,$(strip $(call test_suite,$(s),SERVICES))) ]; then \
	    if [ -n "$$cap" ]; then \
	      bg dc create $(call sqw,$(call test_suite,$(s),SERVICES)) >/dev/null \
	        || { unready; printf 'FAIL  the test services could not be created: %s\n' $(call sq,$(call test_suite,$(s),SERVICES)); exit 1; }; \
	      ids=$$(dc ps -a -q); k=$$(printf '%s\n' $$ids | grep -c .); [ "$$k" -ge 1 ] || k=1; \
	      per=$$(awk -v m="$$cap" -v k="$$k" 'BEGIN { p = int(m / 2 / k); if (p < 6) p = 6; printf "%d\n", p * 1048576 }'); used=0; \
	      for cid in $$ids; do have=$$(docker inspect -f '{{.HostConfig.Memory}}' "$$cid" 2>/dev/null); case "$$have" in (''|0|*[!0-9]*) have=$$per;; esac; [ "$$have" -le "$$per" ] || have=$$per; \
	        docker update --memory "$$have" --memory-swap "$$have" "$$cid" >/dev/null \
	          || { printf 'FAIL  could not cap the test service container %s at %s MiB of this run'"'"'s %s MiB, so the run would pass its cap\n' "$$cid" "$$((have / 1048576))" "$$cap"; exit 1; }; \
	        used=$$((used + have)); done; \
	      smib=$$(awk -v m="$$cap" -v u="$$used" 'BEGIN { w = m - int((u + 1048575) / 1048576); if (w < 6) w = 6; print w }'); fi; \
	    bg dc up -d --wait --wait-timeout 120 $(call sqw,$(call test_suite,$(s),SERVICES)) \
	      || { unready; printf 'FAIL  the test services did not become healthy: %s\n' $(call sq,$(call test_suite,$(s),SERVICES)); exit 1; }; \
	    printf '%s\n' 'SELECT 1 / (CASE WHEN pg_catalog.inet_server_addr() IS NULL AND pg_catalog.rtrim(pg_catalog.pg_read_file('"'"'postmaster.pid'"'"'), E'"'"'\n'"'"') = :'"'"'pm'"'"' THEN 1 ELSE 0 END) AS its_own_server;' "CREATE ROLE luxarch_test_server_$$tok NOLOGIN;" > "$$D/mark.sql" || exit 2; \
	    for sv in $(call sqw,$(call test_suite,$(s),SERVICES)); do \
	      sid=$$(dc ps -q "$$sv" | head -n 1); full=$$(docker inspect -f '{{.Id}}' "$$sid" 2>/dev/null); why=; pmode=$$(docker inspect -f '{{.HostConfig.PidMode}}' "$$sid" 2>/dev/null); case "$$pmode" in (''|private) ;; (*) why="its pid namespace is shared ($$pmode)";; esac; pgd=$$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$$sid" 2>/dev/null | sed -n 's/^PGDATA=//p' | head -n 1); pgd=$${pgd:-/var/lib/postgresql/data}; res=$$(dc exec -T "$$sv" sh -c 'for d in "$${PGDATA:-/var/lib/postgresql/data}" /var/run/postgresql; do (cd "$$d" 2>/dev/null && pwd -P); done' 2>/dev/null </dev/null); [ -n "$$why" ] || why=$$(docker inspect -f '{{range .Mounts}}{{.Type}}|{{.Name}}|{{.Destination}}{{println}}{{end}}' "$$sid" 2>/dev/null | while IFS='|' read -r mt mn md; do [ -n "$$md" ] || continue; hit=; for dd in "$$pgd" /var/run/postgresql $$res; do case "$$dd/" in ("$$md"/*) hit=1;; esac; case "$$md/" in ("$$dd"/*) hit=1;; esac; done; [ -n "$$hit" ] || continue; case "$$mt" in (tmpfs) ;; (volume) vd=$$(docker volume inspect -f '{{.Driver}}|{{json .Options}}' "$$mn" 2>/dev/null); case "$$vd" in ('local|null'|'local|{}') ;; (*) echo "$$md is the volume $$mn, whose driver or options put its data elsewhere ($$vd)"; break;; esac; [ "$$(docker volume inspect -f '{{index .Labels "com.docker.compose.project"}}' "$$mn" 2>/dev/null)" = "$$p" ] && continue; others=$$(docker ps -aq --no-trunc --filter "volume=$$mn" | grep -v -x "$$full"); if printf '%s\n' "$$mn" | grep -qx '[0-9a-f]\{64\}' && [ -z "$$others" ]; then continue; fi; echo "$$md is the volume $$mn, which is not this run's own (it outlives the run, or another container uses it)"; break;; (*) echo "$$md is a $$mt mount, not this run's own"; break;; esac; done | head -n 1); \
	      bgin "$$D/mark.sql" dc exec -T -e LUXARCH_MARK_REFUSE="$$why" "$$sv" sh -c 'sock=; for f in /var/run/postgresql/.s.PGSQL.*; do case "$$f" in (*.lock) ;; (*) [ -S "$$f" ] && sock=$$f;; esac; done; pid=$${PGDATA:-/var/lib/postgresql/data}/postmaster.pid; pm=$$(cat "$$pid" 2>/dev/null); [ -n "$$sock" ] && [ -n "$$pm" ] && [ "$$(cat /proc/$$(head -n 1 "$$pid")/comm 2>/dev/null)" = postgres ] && command -v psql >/dev/null 2>&1 || exit 0; [ -z "$${LUXARCH_MARK_REFUSE:-}" ] || { printf "REFUSING to mark this Postgres server: %s\n" "$$LUXARCH_MARK_REFUSE" >&2; exit 3; }; unset PGHOST PGHOSTADDR PGPORT PGSERVICE PGSERVICEFILE PGDATABASE PGUSER PGOPTIONS PGSYSCONFDIR PGPASSFILE; [ -z "$${POSTGRES_PASSWORD_FILE:-}" ] || POSTGRES_PASSWORD=$$(cat "$$POSTGRES_PASSWORD_FILE"); PGPASSWORD=$${POSTGRES_PASSWORD:-} exec psql -h /var/run/postgresql -p "$${sock##*.}" -v pm="$$pm" -v ON_ERROR_STOP=1 -X -q -U "$${POSTGRES_USER:-postgres}" -d postgres' >/dev/null \
	        || { r=$$?; [ "$$r" = 126 ] || [ "$$r" = 127 ] || { printf 'FAIL  could not mark %s as this run'"'"'s test server: the role luxarch_test_server_<run token>, created over the server'"'"'s own socket as $$POSTGRES_USER, which the test-db-bound block asks every Postgres connection for\n' "$$sv"; exit 1; }; }; done; \
	    for cid in $$(dc ps -q); do sv=$$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$$cid" 2>/dev/null); \
	      [ -n "$$sv" ] && docker network connect --alias "$$sv" "$$p-suite" "$$cid" >/dev/null \
	        || { printf 'FAIL  %s (%s) could not join the suite network %s, so the suite cannot reach it\n' "$${sv:-a container}" "$$cid" "$$p-suite"; exit 1; }; done; fi; \
	  hidden=; git grep -qIE $(call sq,$(test_state_names)) -- ':(top)*.py' ':(exclude,top).claude/*' >/dev/null 2>&1 || { [ $$? != 1 ] || { hidden=$$D/state; printf '{}\n' > "$$hidden" && chmod 644 "$$hidden" && mkdir -p "$$hidden.git" && chmod 755 "$$hidden.git"; }; } || exit 2; \
	  bg docker run --rm --init $(if $(test_cap_mib),$(call guard_caps_at,$${smib}),$(guard_caps)) $(test_labels) --label "luxarch.test-block.checkout=$$co" -e TINI_KILL_PROCESS_GROUP=1 --network "$$p-suite" $(call sqw,$(call test_suite,$(s),ENV)) -e PYTEST_ADDOPTS="$${PYTEST_ARGS:-}" -e LUXARCH_TEST_RUN="$$tok" -e LUXARCH_TEST_MIGRATIONS="$$mig" -e LUXARCH_TEST_FAST="$$fast" -e LUXARCH_TEST_WORKERS="$$wk" -e LUXARCH_TEST_WORKER_MIB="$$wm" -e LUXARCH_TEST_FILES="$$files" \
	    -e LUXARCH_TEST_COV=$(call sq,$(call test_suite,$(s),COV)) -e LUXARCH_TEST_OMIT="$$omit" -e COVERAGE_CORE=sysmon -e LUXARCH_TEST_MAP="$$tmap" -e COVERAGE_FILE=/tmp/luxarch-coverage/.coverage -e PYTHONDONTWRITEBYTECODE=1 \
	    -v $(call sq,$(CURDIR)):/repo:ro$(test_state_mounts) $$mnt -v "$$D/cfg":/cfg:ro -v "$$out":/out -w /repo/$(call sq,$(call test_suite,$(s),WORKDIR)) "$$img" \
	    sh -c 'm=$${LUXARCH_TEST_MIGRATIONS:-}; o=$${LUXARCH_TEST_OMIT:-}; unset LUXARCH_TEST_DB_REFUSALS LUXARCH_TEST_DB_TARGET; p=; if [ -e luxarch_test_db ]; then PYTHONPATH="$$PWD/luxarch_test_db/children$${PYTHONPATH:+:$$PYTHONPATH}"; PYTHONPYCACHEPREFIX=/tmp/luxarch-pycache; export PYTHONPATH PYTHONPYCACHEPREFIX; p=1; fi; mkdir -p /tmp/luxarch-coverage || exit 2; w=$$(python /cfg/luxarch_workers.py) || exit 2; LUXARCH_TEST_DB_SCOPE=suite PYTHONPATH="$${PYTHONPATH:+$$PYTHONPATH:}/cfg/py" python -m coverage run --branch --parallel-mode --source="$$LUXARCH_TEST_COV" $${o:+"--omit=$$o"} -m pytest -c /cfg/pytest.ini --rootdir=. -p no:cacheprovider -p luxarch_test_map $${p:+-p luxarch_test_db.identity -p luxarch_test_db.bound} $${m:+"--ignore=$$m"} $$w; s=$$?; if [ -n "$$m" ] && [ -z "$${LUXARCH_TEST_FAST:-}" ]; then PYTEST_ADDOPTS= LUXARCH_TEST_DB_SCOPE=server PYTHONPATH="$${PYTHONPATH:+$$PYTHONPATH:}/cfg/py" python -m coverage run --branch --parallel-mode --source="$$LUXARCH_TEST_COV" $${o:+"--omit=$$o"} -m pytest -c /cfg/pytest.ini --rootdir=. -p no:cacheprovider -p luxarch_test_map $${p:+-p luxarch_test_db.identity} --confcutdir="$$m" "$$m"; ms=$$?; [ "$$ms" = 0 ] || echo "FAIL  the migration tests in $$m failed (exit $$ms)"; [ "$$s" != 0 ] || s=$$ms; fi; python -m coverage combine -q; python -m coverage report --show-missing --precision=2 > /out/coverage.txt; echo $$? > /out/coverage.rc; python -m coverage json -q -o - > /out/coverage.json; [ -z "$${LUXARCH_TEST_MAP:-}" ] || [ "$$s" != 0 ] || python /cfg/luxarch_affected.py map /tmp/luxarch-map /out/test-map.json "$${PWD#/repo}" || echo "test map: not written for this suite; the next make test-affected runs the whole suite"; cat /out/coverage.txt; exit $$s'; \
	  rc=$$?; \
	  [ "$$rc" = 0 ] || { if [ "$$rc" -gt 128 ]; then echo "FAIL  the suite was killed by signal $$((rc - 128)) (exit $$rc: exit 137 is often out of memory), so it did not finish."; else echo "FAIL  the suite failed (exit $$rc): the failures are above. (The suite runs on a network with no internet access.)"; fi; exit 1; }; \
	  ran=1; [ -z "$$fast" ] || { echo "$${one:-test-fast}: passed, with no coverage verdict and no migration tests (make test runs both)"; exit 0; }; \
	  [ "$$(cat "$$out/coverage.rc" 2>/dev/null)" = 0 ] || { printf 'FAIL  coverage measured nothing (coverage report: %s): check %s names the package the suite imports\n' "$$(tail -n 1 "$$out/coverage.txt" 2>/dev/null)" $(call sq,$(call test_suite_var,$(s),COV)); exit 1; }; \
	  [ -f $(call sq,$(abspath $(call test_suite,$(s),FLOOR))) ] || { printf 'FAIL  the coverage floor %s (%s) does not exist: put [test].coverage_min there\n' $(call sq,$(call test_suite,$(s),FLOOR)) $(call sq,$(call test_suite_var,$(s),FLOOR)); exit 1; }; \
	  cat "$$out/coverage.txt" "$$out/coverage.json" > "$$out/ratchet.in" 2>/dev/null; \
	  [ -z "$$nolint" ] || { echo "FAIL  the coverage ratchet did not run: the luxlint image cannot be pulled, so this run has no coverage verdict (the tests above ran; make test-fast runs them with none)"; exit 1; }; \
	  bgin "$$out/ratchet.in" docker run --rm -i --init $(if $(test_cap_mib),$(call guard_caps_at,$${smib}),$(guard_caps)) $(test_labels) --label "luxarch.test-block.checkout=$$co" -v $(call sq,$(CURDIR)):/repo $(call sq,$(LUXLINT)) --coverage-ratchet --config /repo/$(call sq,$(call test_suite,$(s),FLOOR)) > "$$out/ratchet.txt"; crc=$$?; \
	  sed -n '/coverage ratchet/,$$p' "$$out/ratchet.txt"; \
	  $(if $(filter -,$(s)),,! grep -q 'coverage ratchet OFF' "$$out/ratchet.txt" || { printf 'FAIL  suite %s has no floor: %s (%s) sets no [test].coverage_min\n' $(call sq,$(s)) $(call sq,$(call test_suite,$(s),FLOOR)) $(call sq,$(call test_suite_var,$(s),FLOOR)); exit 1; };) \
	  [ "$$crc" = 0 ] || { echo "FAIL  the coverage ratchet failed (its verdict is above): add tests, never lower the floor"; exit 1; } \
	) & kid=$$!; while wait "$$kid"; r=$$?; kill -0 "$$kid" 2>/dev/null; do :; done; kid=; insuite=; halt; [ "$$r" = 0 ] || failed="$$failed "$(call sq,$(s)); ) \
	[ -z "$$failed" ] || { $(if $(strip $(TEST_SUITES)),echo "FAIL  suites that failed:$$failed";) exit 1; }; \
	if [ -n "$$mapc" ] && [ "$$(clean)" = "$$mapc" ] && command -v python3 >/dev/null 2>&1 && tm=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && [ -n "$$tm" ]; then \
	  python3 "$$D/cfg/luxarch_affected.py" merge "$$tm/luxarch-test-map.json" "$$mapc" $(call sq,$(foreach s,$(test_suites),$(s)=$(call test_suite,$(s),WORKDIR))) $(foreach s,$(test_suites),"$$D/$$run"$(if $(filter -,$(s)),,-$$(printf '%s' $(call sq,$(s)) | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-'))/test-map.json) \
	    && echo "test map: written for $$mapc, for make test-affected" || echo "test map: not written; the next make test-affected runs the whole suite"; fi

# THE NARROWED RUN: `make test` with the same isolation and no coverage verdict. The recipe is
# `test`'s own: it reads this goal from make's command line.
test-fast: test ## One-off narrowed run, isolated like `make test`, no coverage verdict: make test-fast PYTEST_ARGS='tests/test_x.py -k y'

# THE ATTACKER'S RUN: `make test-fast` with exactly the test files (and node ids) FILES names
# as its pytest arguments. The recipe is `test`'s own: it reads this goal from make's command line.
test-one: test ## Only the named test files, isolated like `make test`, no coverage verdict: make test-one FILES='tests/test_x.py' [SUITE=<name>]

# THE CHANGE'S TESTS: the land gate's test leg. The selector (above) reads the change and the test
# map; each suite's picks run through `make test-one` (no coverage verdict), the whole `make test` runs
# when the selector says ALL, and nothing runs when no test can see the change.
test-affected: ## The tests the change can reach (the land gate's test leg): make test-one on each suite's picks, or the whole make test
	@$(if $(and $(value sq),$(value sqw)),,$(error REFUSING: the test block quotes every value it splices with the build core's sq and sqw, which this makefile does not define. Paste the build core above it: luxarch --emit build-core))set -u; set -f; \
	f=$$(mktemp "$${TMPDIR:-/tmp}/luxarch-affected.XXXXXXXXXXXX") || exit 2; trap 'rm -f "$$f"' EXIT; trap 'exit 1' HUP INT TERM; \
	printf '%s\n' "$$LUXARCH_TEST_AFFECTED_PY" > "$$f" || exit 2; \
	base=$${LUXARCH_LAND_BASE:-}; [ -n "$$base" ] || base=$(call sq,$(TEST_AFFECTED_BASE)); sel=ALL; \
	if command -v python3 >/dev/null 2>&1; then sel=$$(python3 "$$f" select $(call sq,$(CURDIR)) "$$base" $(foreach s,$(or $(strip $(TEST_SUITES)),-),$(call sq,$(s)=$(call test_suite,$(s),WORKDIR)=$(call test_suite,$(s),MIGRATIONS)))) || sel=ALL; \
	else echo 'test-affected: this machine has no python3 to select with'; fi; \
	case "$$sel" in \
	  (ALL) echo 'test-affected: the whole suite (make test), as the selector cannot read the change'"'"'s reach (above)'; $(MAKE) --no-print-directory test; exit $$?;; \
	  ('') echo 'test-affected: no test can see this change (make test runs them all; what TEST_ALWAYS lists runs)';; esac; \
	rc=0; for s in $(call sqw,$(or $(strip $(TEST_SUITES)),-)); do \
	  files=$$(printf '%s\n' "$$sel" | awk -F '\t' -v s="$$s" '$$1 == s { printf "%s ", $$2 }'); \
	  always=; case "$$s" in $(foreach s,$(or $(strip $(TEST_SUITES)),-),($(call sq,$(s))) always=$(call sq,$(strip $(call test_suite,$(s),ALWAYS)));;) esac; \
	  for t in $$always; do case " $$files" in (*" $${t%%::*} "*) ;; (*) files="$$files$$t ";; esac; done; [ -n "$$files" ] || continue; \
	  printf 'test-affected:%s %s\n' "$$([ "$$s" = - ] || printf ' suite %s:' "$$s")" "$$files"; \
	  if [ "$$s" = - ]; then $(MAKE) --no-print-directory test-one FILES="$$files" || rc=1; else $(MAKE) --no-print-directory test-one FILES="$$files" SUITE="$$s" || rc=1; fi; \
	done; exit $$rc

arch: ## Architecture conformance via luxarch (pinned; reads .luxarch.toml)
	@if [ -z "$(LUXARCH_REGISTRY)" ]; then \
	  echo "luxarch: LUXARCH_REGISTRY unset (see Makefile.local.example) — skipping"; \
	else $(GUARD_RUN) $(LUXARCH_IMAGE); fi

# Committed guard-status files, so the fleet can answer "who's red on what" by READING each
# repo instead of re-running every guard everywhere. The design is a LOCKFILE, not a cache:
# guard-generated (never hand-edited), stamped with the commit it was computed at, and
# freshness-verified on read — `fleet-status.py` marks a row STALE when HEAD has moved past
# the recorded SHA, so a committed green that no longer reflects the code cannot masquerade
# as current. The guards stay READ-ONLY on /repo (load-bearing: a guard must never mutate the
# code it judges), so `--json` is a pure stdout primitive and THIS recipe does the stamping.
# `|| true` because --json exits non-zero on a red repo — the verdict is IN the JSON, and a
# red repo still has a valid, committable status. `set -e` so a failed/empty stamp ABORTS
# rather than printing a false "wrote". See luxarch --doc FLEET-STATUS.
# luxarch:guard-run asset v22 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit guard-run`.
# ── GUARD_RUN: how every guard sees this checkout ───────────────────────────────────────────────────
# Emitted by `luxarch --emit guard-run`; paste it above the targets that run the guards (`status:`, and
# `arch:` / `lint:` / `audit:` where they run a guard image).
#
# Agents work in linked worktrees (`<repo parent>/.worktrees/<repo>/<ISSUE-KEY>`). A worktree's `.git` is a file
# pointing into the MAIN checkout's `.git`, and the hooks keep their session state (the heartbeat) in
# the main checkout's `.claude/`. A guard that mounts only the worktree at /repo can read neither:
# every rule that reads git or the heartbeat goes INERT there, and `make status` run in a worktree
# commits those INERT verdicts as the repo's record. So GUARD_RUN also mounts the main checkout,
# read-only, at its own path, where the worktree's `.git` file points. In the main checkout itself
# there is nothing more to mount. Not covered: a worktree whose `.git` names its gitdir by a RELATIVE
# path (`worktree.useRelativePaths`), which resolves from /repo to somewhere else; its git-reading
# rules stay INERT. The worktree hook makes worktrees with `git worktree add`, which writes absolute
# pointers unless that setting is on. A worktree beside the repository gets the same two mounts.
# The main checkout is mounted only from a linked worktree: git's own directory differs from the
# common one. A plain subdirectory of a checkout is not a worktree and gets no second mount. A
# worktree of a submodule or of a bare repository has a common directory not named `.git`: that
# directory itself is mounted. A git hook's GIT_DIR is not this checkout's, so it is ignored here.
override GUARD_MAIN := $(if $(filter command,$(origin GUARD_MAIN)),$(GUARD_MAIN),$(shell unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR; cd -P -- '$(subst ','\'',$(CURDIR))' 2>/dev/null && g=$$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) && d=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && [ "$$g" != "$$d" ] && if [ "$$(basename "$$d")" = .git ]; then dirname "$$d"; else printf '%s\n' "$$d"; fi))
#
# Every emitted block mounts `$(CURDIR)` as this checkout, and a relative `-include Makefile.local`
# is read from it. Under `make -f <path>` started in another directory, `$(CURDIR)` is that other
# directory: the guards would judge the wrong tree, and Makefile.local would not be read. So a run
# whose first makefile is not in the directory make runs in is refused; `make -C <dir>` is the way to
# run it from elsewhere. The makefile is found by joining MAKEFILE_LIST's words until they name a
# file (a path may hold spaces), and its directory is compared, as a whole string, with the shell's
# real one and with CURDIR; the longest joining that names a file wins, so a stray file named like
# the path's first word does not. MAKEFILES (makefiles read first) is refused. A CURDIR given on the
# top make's command line names the tree deliberately and is honoured; a sub-make, which inherits
# it, is judged like any run, except under `make -n`, which runs no guard. luxarch and luxlint
# read a makefile by such dry runs (in a copy of the tree, CURDIR naming the real one, each sub-make
# at its own MAKELEVEL): refused at the first sub-make, a correctly wired repo would read red. The block's own variables are set with `override` and never
# exported, so neither `make -e` nor a parent's bare `export` can hand a sub-make other values.
# Refused rather than misread: a `-f` path holding two spaces in a row or a tab
# (MAKEFILE_LIST collapses them: run `make -C`), and a checkout path holding `:` (docker reads it
# as a mount option). Not refused: under `make -n`, a guard line that make runs anyway (a `+` line,
# or one naming `$(MAKE)`) in a sub-make that inherited a command-line CURDIR.
override guard_same = $(and $(findstring |$(1)|,|$(2)|),$(findstring |$(2)|,|$(1)|))
override guard_dry := $(findstring n,$(filter-out -% %=%,$(firstword $(MAKEFLAGS))))
$(if $(strip $(MAKEFILES)),$(error REFUSING: MAKEFILES ($(MAKEFILES)) reads other makefiles first, so the guards' tree is not this makefile's: unset it))
unexport CURDIR GUARD_MAIN GUARD_HERE GUARD_PWD GUARD_RUN guard_same guard_dry
override GUARD_HERE := $(shell set -- $(foreach w,$(MAKEFILE_LIST),'$(subst ','\'',$(w))'); p=; for w do p="$${p:+$$p }$$w"; if [ -f "$$p" ]; then h=$$(cd -P -- "$$(dirname -- "$$p")" && pwd -P); fi; done; printf '%s\n' "$$h")
override GUARD_PWD := $(shell pwd -P)
$(if $(and $(filter command,$(origin CURDIR)),$(or $(filter 0,$(MAKELEVEL)),$(guard_dry))),,$(if $(and $(GUARD_HERE),$(call guard_same,$(GUARD_HERE),$(GUARD_PWD)),$(call guard_same,$(GUARD_HERE),$(CURDIR))),,$(if $(filter environment%,$(origin GUARD_MAIN)),$(error REFUSING: GUARD_MAIN comes from the environment, so the caller chose a tree to mount: unset it))$(error REFUSING: make runs in $(GUARD_PWD) (CURDIR $(CURDIR)), not in this makefile's directory $(or $(GUARD_HERE),(not found)), so every guard would read the wrong tree: run make -C <the makefile's directory>)))
override GUARD_RUN = docker run --rm $(guard_caps) $${LUXARCH_LAND_RUN:+--label "fleet.land-run=$$LUXARCH_LAND_RUN"} -v '$(subst ','\'',$(CURDIR))':/repo -v luxaudit-cache:/root/.cache/trivy $(if $(GUARD_MAIN),$(if $(call guard_same,$(CURDIR),$(GUARD_MAIN)),,-v '$(subst ','\'',$(GUARD_MAIN))':'$(subst ','\'',$(GUARD_MAIN))':ro))
# The trivy cache: every guard run mounts the `luxaudit-cache` volume at /root/.cache/trivy, the
# one the image scan mounts, so luxaudit downloads its vulnerability database (1.8 GB) only when the
# cached copy is out of date, not on every `make audit`. The other guards do not read it.
# Under the land queue a guard container also carries `fleet.land-run=<id>` (LUXARCH_LAND_RUN, which
# the queue sets per command): killing a docker CLI leaves its container running, so the queue removes
# a command's containers when it stops that command at its time limit.
#
# ── Caps: every guard and test container runs bounded ─────────────────────────────────────────────
# Each container a guard block starts is capped at HEAVY_MEMORY, memory and swap alike, with its OOM
# score raised to 500, so a run that grows is the one the kernel kills, never an app or its database.
# HEAVY_MEMORY defaults to half the memory docker reports (6g when docker gives no answer), or to what
# the machine's slice (below) has free, where that is less: a run that grows past it has the kernel
# throttle every run in the slice. HEAVY_CPUS adds a CPU quota (unset, a suite sizes its workers from
# the host's cores). Both are set in Makefile.local, never from the environment or the command line,
# and a HEAVY_MEMORY set there is taken as it is. One past 85% of the memory docker reports says so
# once on stderr: one run that grows to it takes the memory the app and its database need.
#
# Nothing counts jobs and nothing waits for a turn: every gate, leg and suite starts at once. The
# machine-wide bound is the kernel's. On a machine with a `fleet-ci.slice` systemd slice
# (FLEET_CI_SLICE; systemd names its cgroup, `systemctl show -p ControlGroup`, and nests a
# hyphenated name: fleet-ci.slice is fleet.slice/fleet-ci.slice), every capped container also runs inside it
# (`--cgroup-parent`), so all of them together stay within the slice's MemoryHigh, where the kernel
# throttles and reclaims, and its MemoryMax. App stacks and databases run outside the slice. Without
# the slice (macOS, where Docker Desktop's VM memory is the bound, or a machine nobody set up) each
# container keeps its own cap. The slice's unit file is in `luxarch --doc FLEET-AGENT-CONDUCT-STANDARD`,
# "Shared machine".
override guard_machine = $(eval override guard_machine := $(shell docker info --format '{{.NCPU}} {{.MemTotal}}' 2>/dev/null | awk '$$1 ~ /^[0-9]+$$/ && $$2 ~ /^[0-9]+$$/ { printf "%d %d\n", $$1, $$2 / 1048576; exit }'))$(guard_machine)
# A size of 0 is refused like any size docker cannot read: docker takes `--memory=0` as no limit.
override guard_size_mib = $(shell printf '%s\n' '$(subst ','\'',$($(1)))' | awk '{ v = tolower($$0); sub(/b$$/, "", v); sub(/i$$/, "", v); u = substr(v, length(v)); if (u ~ /^[kmgtp]$$/) v = substr(v, 1, length(v) - 1); else u = ""; sub(/ $$/, "", v); if (v !~ /^[0-9]+(\.[0-9]+)?$$/) { print "x"; exit } n = v + 0; if (u == "p") n *= 1073741824; else if (u == "t") n *= 1048576; else if (u == "g") n *= 1024; else if (u == "k") n /= 1024; else if (u == "") n /= 1048576; if (n <= 0) { print "x"; exit } if (n < 1) n = 1; printf "%d\n", n; exit }')
override guard_memory_mib = $(eval override guard_memory_mib := $(call guard_size_mib,HEAVY_MEMORY))$(if $(filter-out x,$(guard_memory_mib)),,$(error REFUSING: HEAVY_MEMORY is "$(HEAVY_MEMORY)", not a size docker reads (a number with k, m, g or t, as in 24g, 24GiB or 24576m): set it in Makefile.local))$(guard_memory_mib)
# The slice has free its memory.high, where the kernel starts to throttle (memory.max where that is lower
# or the only one set), less what it holds that the kernel cannot take back: memory.current without the
# page cache and the reclaimable slab. Each make reads it once, so a job that splits its cap does its
# sums on one figure; a sub-make is a run of its own and reads its own. A dry run starts nothing and is
# compared with another (the remote runner, the land queue), so it names half the machine.
# Never under 8192m (or half the machine, where that is less), saying so on stderr: a luxarch
# scan of a large repository holds near 6 GiB, and a suite whose services take half of it still has
# room for one worker of the most TEST_WORKER_MIB allows (4096).
override guard_default_memory = $(eval override guard_default_memory := $(or $(shell set -- $(guard_machine); [ $$# = 2 ] || exit 0; g='$(if $(guard_dry),,$(subst ','\'',$(guard_slice_cgroup)))'; { [ -z "$$g" ] || { g="/sys/fs/cgroup$$g"; for f in high max current; do echo "$$f $$(cat "$$g/memory.$$f")"; done; cat "$$g/memory.stat"; }; } 2>/dev/null | awk -v m="$$2" 'function n(k) { return v[k] ~ /^[0-9]+$$/ } { v[$$1] = $$2 } END { k = int(m / 2); if (k < 1024) k = 1024; b = n("high") ? v["high"] + 0 : -1; if (n("max") && (b < 0 || v["max"] + 0 < b)) b = v["max"] + 0; if (b >= 0 && n("current") && n("inactive_file")) { f = int((b - v["current"] + v["inactive_file"] + v["active_file"] + v["slab_reclaimable"]) / 1048576); if (f < 0) f = 0; l = k < 8192 ? k : 8192; if (f < l) { k = l; printf "guard-run: this machine has little memory free (%d MiB in its slice), so each container of this run is capped at %dm, the least a run is given\n", f, k | "cat 1>&2" } else if (f < k) k = f } printf "%dm\n", k }'),6g))$(guard_default_memory)
HEAVY_MEMORY ?= $(guard_default_memory)
override guard_over = $(eval override guard_over := $(shell set -- $(guard_machine); [ $$# = 2 ] || exit 0; awk -v p='$(guard_memory_mib)' -v m="$$2" 'BEGIN { if (p > m * 0.85) print m }'))$(if $(guard_over),$(warning HEAVY_MEMORY $(HEAVY_MEMORY) is more than 85% of the $(guard_over) MiB docker has: one run that grows to it takes the memory the app and its database need; lower it in Makefile.local))$(guard_over)
HEAVY_CPUS ?=
FLEET_CI_SLICE ?= fleet-ci.slice
unexport HEAVY_MEMORY HEAVY_CPUS FLEET_CI_SLICE guard_machine guard_size_mib guard_memory_mib guard_default_memory guard_over guard_caps_from guard_slice_cgroup guard_slice guard_caps guard_caps_at guard_cap_mib guard_slot
override guard_caps_from = $(foreach v,HEAVY_MEMORY HEAVY_CPUS FLEET_CI_SLICE,$(if $(filter environment% command,$(origin $(v))),$(error REFUSING: $(v) comes from the $(origin $(v)), so the caller chose how much of this machine a run may take: set it in Makefile.local)))
override guard_slice_cgroup = $(eval override guard_slice_cgroup := $(shell systemctl show -p ControlGroup --value '$(subst ','\'',$(FLEET_CI_SLICE))' 2>/dev/null < /dev/null))$(guard_slice_cgroup)
override guard_slice = $(if $(guard_slice_cgroup), --cgroup-parent='$(subst ','\'',$(FLEET_CI_SLICE))')
override guard_caps = $(guard_caps_from)$(if $(guard_memory_mib)$(guard_over),)--oom-score-adj=500 --memory='$(subst ','\'',$(HEAVY_MEMORY))' --memory-swap='$(subst ','\'',$(HEAVY_MEMORY))'$(guard_slice)$(if $(HEAVY_CPUS), --cpus='$(subst ','\'',$(HEAVY_CPUS))')
# A job that splits its cap between containers (db-verify) reads it in MiB and caps each at a share.
override guard_cap_mib = $(guard_memory_mib)
override guard_caps_at = $(guard_caps_from)--oom-score-adj=500 --memory=$(strip $(1))m --memory-swap=$(strip $(1))m$(guard_slice)$(if $(HEAVY_CPUS), --cpus='$(subst ','\'',$(HEAVY_CPUS))')
# guard_slot is `:`, so a repo recipe that starts with `$(guard_slot);` runs as written.
override guard_slot = :
# STAMP refuses a document that is not the expected guard's own (`"guard"` in every --json), so a
# crossed or empty file can never be committed as this repo's record.
STAMP = python3 -c 'import json,sys,os; d=json.load(open(sys.argv[1])); g=d.get("guard"); g==sys.argv[3] or sys.exit(f"status: {sys.argv[1]} holds {g!r} output, expected {sys.argv[3]!r}; refusing to stamp"); d["commit"]=os.environ["SHA"]; d["generated_at"]=os.environ["TS"]; json.dump(d,open(sys.argv[2],"w"),indent=2)'

# `mktemp`: a per-run file, never a fixed /tmp path every repo and user on the host shares.
# `-e LUXARCH_STATUS_WRITE=1` on the luxarch run ONLY: it tells repo.guard_status_current that this
# run is replacing the files, so the snapshot does not record a verdict on its own predecessors.
status: ## Regenerate the committed guard-status files (.lux*-status.json) — commit them
	@if [ -z "$(LUXARCH_REGISTRY)" ] || [ -z "$(LUXLINT_REGISTRY)" ] || [ -z "$(LUXAUDIT_REGISTRY)" ]; then \
	  echo "guard registry unset (see Makefile.local.example) — cannot generate status"; exit 1; \
	fi
	@set -e; export SHA=$$(git rev-parse HEAD) TS=$$(date -u +%FT%TZ); \
	J=$$(mktemp); trap 'rm -f "$$J"' EXIT INT TERM; \
	$(GUARD_RUN) $(LUXLINT_IMAGE)  --json > "$$J" || true; $(STAMP) "$$J" .luxlint-status.json luxlint; \
	$(GUARD_RUN) -e LUXARCH_STATUS_WRITE=1 $(LUXARCH_IMAGE) --json > "$$J" || true; $(STAMP) "$$J" .luxarch-status.json luxarch; \
	$(GUARD_RUN) $(LUXAUDIT_IMAGE) --json > "$$J" || true; $(STAMP) "$$J" .luxaudit-status.json luxaudit; \
	echo "wrote .lux*-status.json at $$SHA — commit them"

plan: ## The full red board — every arch red at once, phase-ordered + file-clustered
	@if [ -z "$(LUXARCH_REGISTRY)" ]; then \
	  echo "luxarch: LUXARCH_REGISTRY unset (see Makefile.local.example) — skipping"; \
	else $(GUARD_RUN) $(LUXARCH_IMAGE) --plan; fi

audit: ## Scan pinned deps against the live vulnerability feed (luxaudit)
	@if [ -z "$(LUXAUDIT_REGISTRY)" ]; then \
	  echo "luxaudit: LUXAUDIT_REGISTRY unset (see Makefile.local.example) — skipping"; \
	else $(GUARD_RUN) $(LUXAUDIT_IMAGE); fi

# The e2e stack runs the runtime stage built from CURRENT source, under the BARE verification
# name `$(E2E_IMAGE)` — never pushed, so a clean clone runs the hardware-free test with no
# registry and no pull. Compose never builds; it runs that tag (repo.compose_conventions).
test-e2e: harness-build ## Hardware-free end-to-end test: fake Kasa devices -> collector -> InfluxDB
	docker build --load --target production $(TEST_BUILD_LABELS) -f Dockerfile $(BUILD_ARGS) --build-arg OS_UPGRADE_DATE=$(OS_UPGRADE_DATE) -t $(E2E_IMAGE) .
	./scripts/e2e-test.sh

# THE fleet gate — byte-identical composition across every app repo. Five different `check`
# targets is five different answers to "is this repo green," and the drift hides holes: a gate
# that quietly drops mypy, or arch, or the secret scan reads exactly as green as one that runs
# them. Order: pin drift -> ruff -> types -> tests -> architecture -> dependency CVEs -> secrets.
# `check` is a GATE, not a report: Make stops at the FIRST failing step. For the full red board
# (every red at once, phase-ordered + file-clustered) run `make plan`.
# See luxarch --doc FLEET-MAKEFILE-STANDARD.
# luxarch:check-gate asset v19 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit check-gate`.
# ── The fleet gate: every leg runs, then the gate fails naming each red leg ───────────────────────
# Emitted by `luxarch --emit check-gate`; it replaces a hand-written `check:` line. A gate written as a
# prerequisite list (`check: … lint mypy test arch …`) stops at the FIRST failing leg: one ruff finding
# hid a 4,700-test suite, every hidden red cost one more fix-and-rerun cycle, and agents reached for
# `make -k`, which keeps going but also throws away the fatal steps' fatality.
#
# `guard-version-check` and `honest` are fatal and run first, as sub-makes the recipe starts: a stale
# guard or a rule family that scanned nothing makes every later verdict meaningless, and `make -o` can
# skip a prerequisite, which the recipe could never see. Each ends `|| exit 2`, so it stays fatal
# under `.ONESHELL`. Every other leg then runs. A leg that fails is recorded, never skipped, and the gate exits non-zero naming
# each one. `repo.makefile_canonical` credits CHECK_LEGS only when this recipe is the asset's own, so
# a hand-written loop that drops an exit code earns nothing.
#
# The recipe refuses, as make expands it, every way found for a caller to end the gate in a pass over
# a red leg. An expansion `$(error)` stops make even under `make -i` (which throws away every exit
# status, the gate's own included), and it is reached wherever `check` runs in this make, as a goal or
# as a prerequisite. A parent recipe that runs `$(MAKE) check` under its own `-i` still discards it.
#   - make's flags `-i` (errors ignored), `-t` (legs touched, not run) and `-e` (the environment
#     overrides the makefile's tool settings), in any spelling: MAKEFLAGS, GNUMAKEFLAGS, `+=`;
#   - `--eval`, `-I` (it can supply an included file such as Makefile.local) and MAKEFILES: each adds
#     makefile text from outside to this make and every leg, so the caller would choose what the
#     legs run, or which legs count;
#   - CHECK_LEGS, MAKE, MAKE_COMMAND, SHELL or .SHELLFLAGS from the environment or the command line,
#     and an empty CHECK_LEGS.
# A variable given on the command line never reaches a leg: `check` empties MAKEOVERRIDES for its
# sub-makes and unsets each such variable in the shell that starts them (make exports it there
# too; never PATH or a name the shell owns, like PPID or OPTIND), so each leg runs with the makefile's
# settings and `make release ALLOW_RETAG=1` still runs
# the gate. MAKEFLAGS or
# GNUMAKEFLAGS given as a command-line variable is refused, and MAKE and SHELL are checked as the
# recipe runs: make's own MAKE, and a POSIX shell.
# Under `make -n` the legs dry-run (each sub-make prints its commands) and the gate exits 1 with no
# verdict: nothing ran, so nothing passed. A second makefile given with `-f` is part
# of the makefile as far as make can tell, and a variable a leg runs that the makefile sets with `?=`
# or never sets (an image, a tool, its arguments) takes a value from the environment; the gate can
# tell neither from your own. `make -o check`, or `-o` in MAKEFLAGS in the environment, marks `check`
# itself as made, so nothing here runs, and an untracked Makefile.local can say `.IGNORE`: neither
# reaches a recipe. The emitted git hooks clear make's flags before they run it.
# Each leg ends with a `── make <leg>: <N>s` line, its wall time, so a slow gate says which leg holds
# the time.
# The legs run at once, each in its own sub-make with its output in a file of its own, so the gate
# takes as long as its slowest leg, not the sum of them. Each leg's output is printed whole, in
# CHECK_LEGS order, as soon as it and every leg before it have finished, and the summary names every
# red leg. A leg reads no terminal (its stdin is /dev/null).
# The gate counts no jobs and takes no lock: every leg starts at once. The kernel keeps a gate from
# taking the machine. Each container a leg runs is capped at HEAVY_MEMORY (the guard-run block), and
# on a machine with a `fleet-ci.slice` systemd slice every container a guard block starts runs
# inside it, so together they stay within the slice's MemoryHigh and MemoryMax, and the app stacks
# and their databases, outside the slice, are never the ones reclaimed or killed. On a Linux
# machine without the slice (a cgroup v2 root and no slice cgroup) the gate says so once on stderr
# before its legs: each container is then capped alone, and nothing bounds them together.
# A leg that passed is recorded against the tree it passed on, and not run again on that tree for
# 24 hours: a second `make check` on the same commit (the land queue's retry of a red gate,
# `make release` after the queue gated that commit) runs only the legs that have not passed there,
# and says which it took from the record. The record is kept only for a clean checkout (`git status`
# shows nothing, untracked files included) and is keyed on everything outside the tree a leg reads
# besides the tree itself: the commit's tree, the legs, the text of every makefile make read
# (Makefile.local included), the build arguments every image build passes (OS_UPGRADE_DATE, which
# changes each UTC day, and BUILD_ARGS, as make expands them, less the build's time stamp), and the
# image ID the docker daemon holds for each guard image the makefile names (LUXARCH, LUXLINT,
# LUXAUDIT, their _IMAGE forms and GITLEAKS_IMAGE), or its reference where that pins a digest: a leg
# that builds the image tests that day's OS layer, and one that runs a guard runs the image it finds, so
# a new day or a re-tagged image is a new
# key. The key holds what changes the content a leg tests. The time stamp (`--build-arg
# BUILD_TIMESTAMP=…` and the `--label org.opencontainers.image.created=…` it feeds) names when an
# image was built, not what it holds, and it changes every run, so it stays out of the key; every
# other build argument (BUILD_VERSION, BUILD_COMMIT, which the tree decides) stays in. It lives in
# git's common directory (`<git dir>/luxarch-gate/`, shared by every worktree of the repository);
# delete that directory to make every leg run again. The record's `git status` runs with
# `core.fsmonitor=false` and descriptors 8 and 9 closed, so it starts no fsmonitor daemon (a
# repository's `core.fsmonitor=true`, as macOS setups enable it) that would outlive
# the gate. Each gate on a clean tree deletes the records
# there that hold no pass from the last 24 hours. guard-version-check and honest run every time, and so
# do two legs that are never recorded: `audit`, whose verdict depends on what it fetches as it runs
# (the advisories, a released image), so an advisory published since its last pass makes the same
# tree red, and `gitleaks`, which judges the HISTORY, not the tree: a secret committed and then
# reverted leaves the tree it was committed on, and the history holds it. Under `make -n` nothing is
# recorded or reused.
# `make land-gate` is the land queue's gate (its default where the Makefile has the target): this
# gate, every refusal and leg the same, with the `test` leg replaced by the test block's
# `test-affected`, which runs only the tests the change can reach and the whole suite
# when it cannot tell. Only `make land-gate` given alone narrows it: `make check`, and a `check` any
# other goal reaches, runs the whole suite. A makefile without the test block (no `land_test_leg`
# set with `override` there) keeps `test`. What `test-affected` runs depends on the
# change, not only the tree, so it has a record of its own. The full suite runs in `make check`
# (before a release and before a prod deploy). The record's key also holds every value that narrows the
# test leg (PYTEST_ARGS,
# TEST_SUITES, TEST_FILES, FILES, SUITE, as this make sees them), so a narrowed run never stands for
# the whole one.
# `make land-gate` is every agent's close-out gate, and it runs only the legs the change can
# reach. It reads the paths the branch changes: `git diff` from the merge base of HEAD and
# LAND_GATE_BASE (a makefile setting: the test block's TEST_AFFECTED_BASE where the makefile sets it,
# else `main`) to the working tree, plus untracked files. Each leg is then picked by a FIXED table:
#   lint, arch, gitleaks, the test leg, and every leg the table does not name (a guard's parity)
#       run whatever the change is: lint formats markdown, arch reads docs (playbooks, the CLAUDE.md
#       pointer, every standard a rule cites), gitleaks judges history and every file, and the test
#       leg is `test-affected` (the test block's, which picks the tests from the change itself, so a
#       test that reads a doc still runs) or the whole `test`;
#   mypy and audit are skipped only when EVERY changed path is documentation: a `*.md` or `*.rst`
#       file anywhere, or a .png/.jpg/.jpeg/.gif/.svg/.webp file under docs/, AND the leg is the
#       emitted guard-run leg, as make's database (`make -pRrq`) shows it: one rule whose only recipe
#       line is `@$(GUARD_RUN) $(LUXLINT) --mypy` or `@$(GUARD_RUN) $(LUXAUDIT)`, no target-specific
#       or pattern-specific variable, no prerequisite but another emitted guard-run leg (lint, mypy,
#       arch, audit, each with no prerequisite of its own), GUARD_RUN the guard-run block's
#       `override`, and the image one reference. luxlint's mypy reads Python and its configuration,
#       luxaudit the dependency manifests, lockfiles, Python imports and released images: neither
#       reads documentation. A leg of any other form (one that builds an image first, which can COPY
#       a doc) runs, and the gate says why; a database it cannot read runs both. Audit also runs where
#       `.luxaudit.toml` can declare vendored files (it names `vendored`, or holds an escape that can
#       spell it) or cannot be read: luxaudit hashes every file a vendored manifest lists, a doc
#       among them.
# Every leg runs, and the gate says why, whenever the table cannot classify the change: a path of any
# other kind (a Makefile, a lockfile, a template, source), a symlink or submodule, a path git quotes
# (a control character or non-ASCII byte in it), no change at all, a base git cannot read or no merge
# base, or a file git is told to hide changes to (assume-unchanged or skip-worktree). What git ignores
# (Makefile.local, an `.env`) is not the branch's change. The gate prints the table's verdict before
# the legs, each skipped leg in its place, and its summary names the legs that ran and those it
# skipped. A skipped leg is never recorded: the next `make check` on that tree runs it, so a narrowed
# run never stands for the whole gate. LAND_GATE_BASE from the environment or the command line is
# refused: the caller would choose which legs run. `make check`, the whole gate, runs every leg: a
# release preflight, a release and a deploy run it.
# A leg's sub-make inherits nothing from the gate: no variable the gate exports, and no value
# the recipe's shell exports (each value the table's reader needs is given to that reader alone). The
# gitleaks block asks each goal of the makefile on its own, so a leg the gate starts is a build it has
# read; a leg run with a value of the gate's would be a build it could not read.
# The gate reports progress while its legs run. Each leg's output still prints whole, under its own
# heading, once the leg ends. Meanwhile the gate names each running leg's log (`tail -f` it), and every
# GATE_PROGRESS_SECS seconds it prints one line per leg still running: its elapsed time and its log's
# last line (the test leg's is pytest's progress). The progress lines change no verdict, leg or exit.
# A leg is running while it has written no result file and its process is still the gate's own child
# (read from /proc where the system has it): a process id alone is not proof, because the kernel hands
# an ended leg's id to the next process.
# A gate that ran to its end on a clean checkout, red or green, writes `.gate` beside the record of
# its green legs: the commit, the legs that ran (a reused one among them) and the legs that failed.
# `worktree.py ready` and `land` read it and refuse a branch no gate passed. A run the caller's environment narrowed
# (PYTEST_ARGS, TEST_SUITES, TEST_FILES, FILES, SUITE) writes none, nor does one whose checkout was not
# clean at its start and at its end, or whose HEAD moved; the gate then says NOT RECORDED and why. It is
# written under the key as it is at the end: a guard image a leg pulled changes the key, not the tree.
# Under `make land-gate` the tests that passed for a branch are not run again for the same code when
# the land queue gates it. The queue commits the guards' three status files before it gates, so its tree
# is never the branch's own; every other leg reads that new tree. A pass of the tests is kept for every
# file of the commit but those three, with the legs, makefiles, build inputs and guard images of the tree's
# own record, and it records the commit it passed at. It stands for a tree whose status files are its
# commit's. On a tree that differs from that commit in the status files alone, one question decides, the
# same for `make check` (below: which legs can read them). Less the commit an image is stamped with. A narrowed pass is kept for the merge base and the test map
# its selection was read from, too: when either moved, another test may be selected, so it runs. A pass of
# the whole suite (`test`, or a `test-affected` whose first lines say it could not narrow) stands for any
# selection. The names, modes and content of the files git ignores in the checkout are in
# the key as well (hashed, never shown), caches and the four files below aside, for a test may read one the
# queue's clean checkout does not hold: a cache is one of the known names, or a directory with a CACHEDIR.TAG. The
# pass is not kept, and the gate says why, where git ignores more than 5000 files or 256 MiB, where a mounted
# path or a build context is outside the checkout, or where the environment sets a TEST_ setting.
# `make check` never takes a narrowed pass.
# A landing runs each guard no more often than it needs. The land queue runs the guard legs (lint, mypy,
# arch, audit) itself first, less the scan its ratchet makes, and names the ones that passed so in
# LUXARCH_LAND_JUDGED: `make land-gate` does not run them again and says so. `.gate` names each one red,
# never passed, so `ready` judges it itself, whoever set the variable, and a release runs it. Any other
# name there is ignored, and `make check` reads none.
# A pass is kept while no file the leg can read has changed, and the gate names the commit it was given at.
# Four files are written after the work is done and hold no code: the guards' three status files and
# the LuxPM receipt (`gate_state`). Which legs can read them is a fact, never a claim:
#   - the test leg, of `make check` and of `make land-gate`: its pass stands on a commit that differs from it in
#     those files alone only where the suite runs by the emitted test block, unedited (its text but for the values
#     of its TEST_ settings is the one this gate holds the hash of, and make reads it as written, `make test` with
#     nothing added), and the block hides the four files and git's directory from the suite's container. It does
#     where no Python file git tracks, `.claude/` aside, names one, and nothing else shows them there: not the test
#     image (every Dockerfile line read in full: a stage the `test` stage is made of, with a COPY, ADD or RUN mount
#     of the checkout's top directory, counts as holding them, unless `.dockerignore` lists `.git` and the four),
#     not a build context, mount or tracked link, and not a test service, as `docker compose config` prints its
#     mounts. A line or answer that cannot be read counts as showing them, and so does a makefile that names one
#     where make reads it for every leg. The four must be plain files on both commits;
#     where the repo's Python names one, `test-affected` runs, with LUXARCH_LAND_BASE and LUXARCH_GATE_PASSED_AT set
#     to the commit that passed (never from the caller): the tests those files reach, or the whole suite where the
#     selector cannot tell. So it does with a `test-affected` of the repo's own that GATE_PASS_SINCE names.
#     In every other repo the leg runs, and the gate names the reason. Such a run renews no pass: 24 hours
#     after the whole suite ran, it runs again. A GATE_FIRST leg's
#     pass stands with the tests', for the test leg holds what it checks;
#   - a leg that only runs luxlint runs in a copy of the commit's files WITHOUT those four, in the gate's
#     temporary directory, so it cannot have read one: its pass is kept for the commit's other files. Make's
#     database says which legs do: the leg's recipe, and each prerequisite's, is `$(GUARD_RUN) $(LUXLINT)` or
#     `$(LUXLINT_IMAGE)`, `--mypy` or not, with nothing beside it but echo, printf, test, set, exit and plain
#     variables. Any other recipe can name a container or a compose project after its directory, read a file
#     git does not track (node_modules) or ask git for its history, so it stays in the checkout.
#     The leg's rule, its prerequisites' and every makefile variable they name must read the same in the copy
#     as in the checkout, and the pass is kept for that rule: a recipe make picks by one of the four files,
#     or a makefile that stops where git names no commit, runs in the checkout. So does a leg whose rule names a
#     variable that asks the shell or the disk each time it is read (`$(shell`, `$(wildcard`), but for the guard-run
#     block's own, which ask this machine its size.
#     GATE_COPY_LEGS adds a leg that does none of that, GATE_CHECKOUT_LEGS keeps one out. A leg that
#     needs a file the copy lacks fails there, and the gate says how to keep it in the checkout. The copy is a repository with no commit, so what the
#     leg reads of git (a commit stamp) is the same each time; its index lists the files it holds, and it
#     has the checkout's core.hooksPath, which is in the key. It holds the commit alone, and the untracked
#     makefiles make read (Makefile.local). What reads this recipe (gitleaks, for the image builds a leg
#     makes) reads the same leg as the checkout runs it. `test`, `arch`, `audit` and `gitleaks` are never
#     copied: they judge those files, the live feed or the history;
#   - every other leg is taken to read every file: its pass is kept for the whole tree alone.
# No copy is made, and the leg runs in the checkout with its pass kept for the whole tree, where the copy could
# differ from the checkout: a submodule, a file git is told to hide, a makefile above the checkout, a gate
# below the repository's root, a core.hooksPath that is no path in the checkout or that the repository's own
# configuration does not hold, git's own GIT_DIR and its
# like in the environment.
# Where a file on disk may not be the commit's though git calls it clean, no pass of any leg is recorded, and the gate
# names the cause: assume-unchanged or skip-worktree, a mode or link that core.fileMode or core.symlinks hides, an
# attribute or filter set outside the commit, other line endings, a submodule whose changes are ignored.
# A guard image this machine lacks is pulled before the record's key is read, so the pull a leg would make
# does not change the key as the gate runs. An image pinned by digest is keyed by the digest, whatever
# registry it is named at; whether each registry setting is set is in the key, for a leg may skip without one.

# Setting: the legs, in order, set in the makefile. An app repo's are exactly these; a repo with more
# legs (a guard's own parity suite) appends them. Removing one reds repo.makefile_canonical ----------
CHECK_LEGS ?= lint mypy test arch audit gitleaks
unexport CHECK_LEGS
# Setting: legs that run before the others, one at a time, and end the gate at the first red: checks
# of the whole repository that take seconds. Everything they check is in another leg too, so a makefile
# that sets none tests no less. `worktree.py ready` runs them on the branch. Read from the makefile alone.
# `lint`, `mypy`, `arch` and `audit` are left out: each stays red while a repo has standing guard reds, and
# would end every gate before a test ran.
GATE_FIRST ?=
unexport GATE_FIRST
override gate_first = $(if $(filter environment% command,$(origin GATE_FIRST)),,$(filter-out lint mypy arch audit,$(GATE_FIRST)))
unexport gate_first
# Setting: `override GATE_PASS_SINCE := 1`, beside a `test-affected` of the repo's own, says that it picks the
# tests of the change since the commit in LUXARCH_GATE_PASSED_AT whenever the gate hands it one. One that
# picks from anywhere else finds no change on the base and runs nothing, and no text of its recipe shows
# which it does, so the repo says it. Read from the makefile alone, by an `override`.
unexport GATE_PASS_SINCE
override gate_takes_since = $(if $(and $(filter override,$(origin GATE_PASS_SINCE)),$(filter 1,$(GATE_PASS_SINCE))),1)
unexport gate_takes_since
# Setting: legs to run in the copy beside the ones that only run luxlint: each reads none of the guards'
# status files, the receipt, git's history or an untracked file, and names nothing after its directory.
# Read from the makefile alone ---------------------------------------------------------------------
GATE_COPY_LEGS ?=
# Setting: legs that stay in the checkout whatever their recipe is ----------------------------------
GATE_CHECKOUT_LEGS ?=
unexport GATE_COPY_LEGS GATE_CHECKOUT_LEGS
# The legs the gate may copy, and those of them the makefile names. A setting from the environment or the
# command line copies nothing.
override gate_copyable = $(if $(filter environment% command,$(origin GATE_COPY_LEGS) $(origin GATE_CHECKOUT_LEGS)),,$(filter-out test test-affected arch audit gitleaks $(GATE_CHECKOUT_LEGS),$(CHECK_LEGS)))
override gate_copied = $(filter $(gate_copyable),$(GATE_COPY_LEGS))
unexport gate_copyable gate_copied
# The files that hold no code: the guards' status files and the LuxPM receipt, as one extended regular expression.
override gate_state = [.](lux(arch|lint|audit)-status[.]json|luxpm-receipt)
override gate_state_files = .luxarch-status.json .luxlint-status.json .luxaudit-status.json .luxpm-receipt
unexport gate_state gate_state_files
# What names one of them, whole or built from its parts (f".{guard}-status.json").
override gate_state_names = lux(arch|lint|audit)-status|-status.{0,2}json|luxpm-receipt
unexport gate_state_names
# The test block this gate knows: how many lines it has, and their hash, its TEST_ settings' values left out. A
# copy that differs by another byte is not it.
override gate_test_block = 1500 0f8b363aeb387855be6ac782851ef45b9079b4a7
unexport gate_test_block
# What each suite is built and run from, as the test block says: its images (build context|Dockerfile), the
# directories it mounts, and the compose command and services beside it.
override gate_suite = $(if $(filter override,$(origin test_state_images)),$(test_state_$(1)))
unexport gate_suite
# A TEST_ setting the caller's environment or command line set, a listed suite's among them.
override gate_test_env = $(strip $(foreach v,$(filter TEST_%,$(.VARIABLES)) $(foreach v,$(.VARIABLES),$(if $(findstring _TEST_,$(v)),$(v))),$(if $(filter environment% command,$(origin $(v))),$(v))))
unexport gate_test_env
# The most files, and bytes of them, that git may ignore in a checkout whose tests' pass is kept: each one's
# content is in the key, read at every gate.
override gate_ignored_most = 5000
override gate_ignored_bytes = 268435456
# What tools write for themselves, by name; any directory with a CACHEDIR.TAG is one too, and an empty `.cache`.
override gate_caches = (^|/)([.]claude|__pycache__|htmlcov|[.](pytest|ruff|mypy|import_linter)_cache)/|[.]pyc$$|(^|/)[.]coverage[^/]*$$|^$(gate_state)$$
unexport gate_ignored_most gate_ignored_bytes gate_caches
# The guard-run block's variables that ask this machine its size, the same wherever a leg runs (and so is the day
# in the emitted OS_UPGRADE_DATE, which the record's key holds).
override gate_machine_vars = guard_machine guard_size_mib guard_memory_mib guard_default_memory guard_over guard_slice_cgroup
unexport gate_machine_vars
# From make's database: the rule of `gr_leg` and of each prerequisite, and every variable of the makefile
# they name, however far; the checkout's own path reads as `.`, and `asks` marks one that asks the shell or the
# disk each time it is read. Nothing where make could not read the makefile.
define gate_rule_awk
function plain(t,  i, o) { o = ""; while (dir != "" && (i = index(t, dir))) { o = o substr(t, 1, i - 1) "."; t = substr(t, i + length(dir)) } return o t }
function names(t,  i, n, W) { n = split(t, W, /[^A-Za-z0-9_]+/); for (i = 1; i <= n; i++) if ((W[i] in val) && !(W[i] in seen)) { seen[W[i]] = 1; todo[++nv] = W[i] } }
function show(t, v) { t = plain(t); print t; if (!(v in machine) && t !~ /^OS_UPGRADE_DATE [?]?= [$][(]shell date -u [+]%Y-%m-%d[)]$/ && t ~ /[$][({](shell|wildcard|realpath|file|eval)[ \t]/) print "asks " v; names(t) }
BEGIN { leg = ENVIRON["gr_leg"]; dir = ENVIRON["gr_dir"]; n = split(ENVIRON["gr_machine"], P, " "); for (i = 1; i <= n; i++) machine[P[i]] = 1 }
/^# Files$/ { files = 1; cur = ""; next }
!files && indef { val[v] = val[v] "\n" $0; if ($0 == "endef") indef = 0; next }
!files && /^# (makefile|override|.override. directive|command line)/ { own = 1; next }
!files && /^#/ { own = 0; next }
!files && own { own = 0; v = $0; sub(/^(override |export |unexport )+/, "", v); if (sub(/^define /, "", v)) indef = 1; sub(/[ :+?!]*=.*/, "", v); sub(/ +$/, "", v); val[v] = $0; next }
!files { next }
$0 == "" { cur = ""; skip = 0; next }
$0 == "# Not a target:" { skip = 1; next }
substr($0, 1, 1) == "\t" { if (cur != "") rule[cur] = rule[cur] "\n" $0; next }
substr($0, 1, 1) == "#" || skip { next }
match($0, /^[^:#= \t]+:/) { cur = substr($0, 1, RLENGTH - 1); known[cur] = 1; rule[cur] = rule[cur] "\n" $0; r = substr($0, RLENGTH + 1); if (r !~ /=/) pre[cur] = pre[cur] " " r }
END { if (!files || !(leg in known)) exit; want[++nt] = leg; got[leg] = 1; for (i = 1; i <= nt; i++) { show(rule[want[i]], "its recipe"); n = split(pre[want[i]], P, /[ \t|:]+/); for (j = 1; j <= n; j++) if ((P[j] in known) && !(P[j] in got)) { got[P[j]] = 1; want[++nt] = P[j] } } for (i = 1; i <= nv; i++) show(val[todo[i]], todo[i]) }
endef
# Exits 1 unless make reads the test block (the first file) as it is written: each rule the suite runs by, with
# no line of the makefile's own added, and each `override`, none of them set again below.
define gate_block_awk
function head(t) { sub(/[ \t]*##.*/, "", t); gsub(/[ \t]+/, " ", t); sub(/ $/, "", t); return t }
FNR == 1 { nth++; cur = "" }
nth == 1 && /^test(-reap|-one|-affected)?:/ { cur = $0; sub(/:.*/, "", cur); rules[cur] = 1; want[cur] = head($0); next }
nth == 1 && /^\t/ { if (cur != "") want[cur] = want[cur] "\n" $0; next }
nth == 1 { cur = ""; if (/^override [a-z_]+ = / && !/[$][(]eval /) { t = $0; sub(/^override /, "", t); v = t; sub(/ .*/, "", v); vars[v] = t } next }
/^# Files$/ { files = 1; next }
/^# No pattern-specific variable values/ { plain = 1 }
!files { v = $0; sub(/^(override |export |unexport )+/, "", v); t = v; sub(/ .*/, "", v); if (v in vars) got[v] = got[v] t; next }
/^test(-reap|-one|-affected)?:/ { cur = $0; sub(/:.*/, "", cur); has[cur] = has[cur] head($0); next }
/^\t/ { if (cur != "") has[cur] = has[cur] "\n" $0; next }
/^$/ { cur = "" }
END { if (!files || !plain) exit 1; for (v in vars) if (got[v] != vars[v]) exit 1; for (r in rules) if (has[r] != want[r]) exit 1; exit !(("test" in rules) && ("test_state_mounts" in vars)) }
endef
# The first makefile line, outside a recipe and a `define`, that names one of those files: make reads it for every leg.
define gate_makefile_awk
BEGIN { names = ENVIRON["gm_names"] }
FNR == 1 { indef = cont = 0 }
/^((override|export) +)*define / { indef = 1 }
{ mine = indef || (cont ? was : substr($0, 1, 1) == "\t"); was = mine; cont = ($0 ~ /\\$/); if ($0 ~ /^endef/) indef = 0; if (mine) next; sub(/(^|[ \t])#.*/, ""); if ($0 ~ names && $0 !~ /^override (gate|test)_state(_files|_names)? = /) { print FILENAME; exit } }
endef
# Says what in a Dockerfile can put the checkout's top directory, git's or one of the four files in the `test` stage,
# or in a stage it is made of; nothing where none does. What it does not read in full counts as one that can. A
# stylesheet taken from a stage (the css stage's) brings nothing else of that stage.
define gate_image_awk
function no(w) { if (!said) print w; said = 1 }
function odd() { no("a line it cannot read in full: " substr(text, 1, 60)) }
function clean(p,  i, n, P, o) { n = split(p, P, "/"); o = ""; for (i = 1; i <= n; i++) { if (P[i] == "" || P[i] == ".") continue; if (P[i] == "..") { if (!sub(/\/[^\/]*$/, "", o)) o = ""; continue } o = o (o == "" ? "" : "/") P[i] } return o }
function like(p, s,  c) { if (p == "") return s == ""; c = substr(p, 1, 1); if (c == "*") return like(substr(p, 2), s) || (s != "" && like(p, substr(s, 2))); return s != "" && (c == "?" || c == substr(s, 1, 1)) && like(substr(p, 2), substr(s, 2)) }
function shows(p,  i, f) { if (p ~ /["\047\\\[<]/) { odd(); return 0 } if (p ~ /[$]/) return 1; p = clean(p); if (p == "") return 1; f = p; sub(/\/.*/, "", f); for (i = 1; i <= nf; i++) if (like(f, F[i])) return 1; return 0 }
function take(f) { f = tolower(f); if (f ~ /[$"]/) odd(); else if (f ~ /^[0-9]+$/) { if (f + 1 < c) uses[c] = uses[c] " " (f + 1); else odd() } else if (f in stage) uses[c] = uses[c] " " stage[f] }
function mount(o,  i, n, P, k, v, ty, fr, sr) { ty = "bind"; fr = ""; sr = "."; if (o ~ /["\047]/) { odd(); return } n = split(o, P, ","); for (i = 1; i <= n; i++) { k = P[i]; v = ""; if (index(k, "=")) { v = substr(k, index(k, "=") + 1); k = substr(k, 1, index(k, "=") - 1) } if (k == "type") ty = v; else if (k == "from") fr = v; else if (k == "source" || k == "src") sr = v; else if (k !~ /^(target|dst|destination|id|ro|readonly|rw|readwrite|sharing|uid|gid|mode|required|size|env)$/) odd() } if (ty == "secret" || ty == "ssh" || ty == "tmpfs") return; if (ty != "bind" && ty != "cache") odd(); else if (fr != "") take(fr); else if (ty == "bind" && shows(sr)) holds[c] = text }
function judge(st,  i, n, U) { if (st in seen) return; seen[st] = 1; if (st in holds) no(holds[st]); n = split(uses[st], U, " "); for (i = 1; i <= n; i++) judge(U[i]) }
BEGIN { nf = split(ENVIRON["gi_files"], F, " ") }
{ sub(/\r$/, "") }
/^#[ \t]*[Ee][Ss][Cc][Aa][Pp][Ee][ \t]*=/ { text = $0; odd() }
/^#[ \t]*[Ss][Yy][Nn][Tt][Aa][Xx][ \t]*=/ && !/=[ \t]*(docker[.]io\/)?docker\/dockerfile(:|@|[ \t]*$)/ { text = $0; odd() }
/^[ \t]*(#|$)/ { next }
{ l = l $0; if (sub(/\\[ \t]*$/, " ", l)) next; sub(/^[ \t]+/, "", l); text = l; l = ""; n = split(text, W, /[ \t]+/); op = toupper(W[1]); if (W[n] == "") n-- }
op == "RUN" || op == "COPY" || op == "ADD" { if (text ~ /<<-?["\047]?[A-Za-z_]/) odd() }
op == "FROM" { c++; i = 2; while (W[i] ~ /^--platform=/) i++; p = tolower(W[i]); uses[c] = ""; q = p; gsub(/[$][{][^}]*[}]|[$][a-z_0-9]+/, "", q); if (W[i] ~ /^--/ || (n != i && (n != i + 2 || toupper(W[i + 1]) != "AS")) || q ~ /[$"\047]/) odd(); if (p in stage) uses[c] = stage[p]; else if (q != p && q !~ /[\/:@]/) for (k = 1; k < c; k++) uses[c] = uses[c] " " k; if (n == i + 2) { q = tolower(W[n]); if ((q in stage) || q ~ /[$]/) odd(); stage[q] = c } next }
op == "RUN" { for (i = 2; W[i] ~ /^--/; i++) if (W[i] ~ /^--mount=/) mount(substr(W[i], 9)); else if (W[i] !~ /^--(network|security)=/) odd(); next }
op == "COPY" || op == "ADD" { fr = ""; for (i = 2; W[i] ~ /^--/; i++) if (W[i] ~ /^--from=/) fr = substr(W[i], 8); else if (W[i] !~ /^--(chown|chmod|link|parents|exclude|checksum|keep-git-dir)(=|$)/) odd(); m = 0; if (W[i] ~ /^\[/) { q = text; sub(/^[^\[]*/, "", q); if (q !~ /^\[[ \t]*"[^"\\]*"([ \t]*,[ \t]*"[^"\\]*")*[ \t]*\][ \t]*$/) odd(); k = split(q, Q, /"/); for (i = 2; i < k; i += 2) A[++m] = Q[i] } else for (; i <= n; i++) A[++m] = W[i]; if (m < 2) odd(); if (fr != "") { for (i = 1; i < m; i++) if (A[i] !~ /^[^*?$]*[.]css$/) { take(fr); break } next } for (i = 1; i < m; i++) if (A[i] !~ /^(https?:\/\/|git@)/ && shows(A[i])) holds[c] = text; next }
op !~ /^(ARG|ENV|LABEL|USER|WORKDIR|CMD|ENTRYPOINT|EXPOSE|HEALTHCHECK|SHELL|STOPSIGNAL|VOLUME|MAINTAINER)$/ { odd() }
END { if (l != "") { text = l; odd() } if (!("test" in stage)) no("no stage named test"); else judge(stage["test"]) }
endef
define gate_nl


endef
override gate_rule = $(subst $(gate_nl), ,$(value gate_rule_awk))
override gate_block = $(subst $(gate_nl), ,$(value gate_block_awk))
override gate_makefile = $(subst $(gate_nl), ,$(value gate_makefile_awk))
override gate_image = $(subst $(gate_nl), ,$(value gate_image_awk))
unexport gate_rule_awk gate_block_awk gate_makefile_awk gate_image_awk gate_nl gate_rule gate_block gate_makefile gate_image
# Set where the test block can run only the tests a change reaches.
override gate_narrows = $(if $(and $(filter override,$(origin land_test_leg)),$(filter test-affected,$(land_test_leg))),1)
unexport gate_narrows
# Setting: seconds between the gate's progress lines while legs run; 0 prints none ------------------
GATE_PROGRESS_SECS ?= 60
unexport GATE_PROGRESS_SECS
# Setting: the branch `make land-gate` reads the change from, the merge base with it to the working
# tree: the test block's TEST_AFFECTED_BASE where the makefile sets it, else main ------------------
LAND_GATE_BASE ?= $(if $(filter file override,$(origin TEST_AFFECTED_BASE)),$(TEST_AFFECTED_BASE),main)
# Set (to 1) when this run is `make land-gate` given alone: the only run that narrows the gate.
override land_gate_alone = $(if $(and $(filter default,$(origin MAKECMDGOALS)),$(filter land-gate,$(MAKECMDGOALS)),$(filter 1,$(words $(MAKECMDGOALS)))),1)
unexport land_gate_alone
# The recipe reads it as LUXARCH_LAND_GATE_RUN, the `override` `land-gate` sets for its prerequisite
# `check` alone, and only in a run that is `make land-gate` given alone: never a value from the
# caller's environment or command line, and never an `override` of the flag a makefile writes (an
# untracked Makefile.local), which `make check` would otherwise read. It is a make variable, never
# exported: a leg's sub-make inherits nothing from the gate.
unexport LUXARCH_LAND_GATE_RUN
# The legs this run takes: CHECK_LEGS, with `test` replaced by the test block's leg under `make land-gate`
# alone.
override check_legs = $(if $(and $(land_gate_alone),$(gate_narrows)),$(patsubst test,test-affected,$(CHECK_LEGS)),$(CHECK_LEGS))
unexport check_legs
# The guard images the record is keyed on: one pinned by digest by its reference, which names its content
# whether or not this machine holds it now, any other by the image ID the docker daemon holds for it.
override gate_images = $(sort $(foreach v,LUXARCH LUXLINT LUXAUDIT LUXARCH_IMAGE LUXLINT_IMAGE LUXAUDIT_IMAGE GITLEAKS_IMAGE,$($(v))))
unexport gate_images
override gate_tagged_images = $(foreach i,$(gate_images),$(if $(findstring @sha256:,$(i)),,$(i)))
unexport gate_tagged_images
# The build arguments the record is keyed on: BUILD_ARGS less the build's time stamp (both spellings).
override gate_build_args = $(filter-out --build-arg=BUILD_TIMESTAMP=% --label=org.opencontainers.image.created=%,$(subst --label org.opencontainers.image.created=,--label=org.opencontainers.image.created=,$(subst --build-arg BUILD_TIMESTAMP=,--build-arg=BUILD_TIMESTAMP=,$(strip $(BUILD_ARGS)))))
unexport gate_build_args
# The same for a pass of the tests, less the commit an image is stamped with: the status commit moves it.
override gate_test_args = $(filter-out --build-arg=BUILD_COMMIT=% --label=org.opencontainers.image.revision=%,$(subst --label org.opencontainers.image.revision=,--label=org.opencontainers.image.revision=,$(subst --build-arg BUILD_COMMIT=,--build-arg=BUILD_COMMIT=,$(gate_build_args))))
unexport gate_test_args
# The base `test-affected` reads the change from when LUXARCH_LAND_BASE names none.
override gate_test_base = $(or $(strip $(TEST_AFFECTED_BASE)),$(strip $(LAND_GATE_BASE)))
unexport gate_test_base
# The values that narrow the test leg the record is keyed on: a narrowed suite is another run.
override gate_narrowing = $(foreach v,PYTEST_ARGS TEST_SUITES TEST_FILES FILES SUITE,$(v)=$(strip $($(v))))
unexport gate_narrowing
# Those of them the caller's environment or command line set: such a run writes no `.gate`.
override gate_narrowed = $(strip $(foreach v,PYTEST_ARGS TEST_FILES FILES SUITE,$(if $(filter environment% command,$(origin $(v))),$(if $(strip $($(v))),$(v)))) $(sort $(gate_test_env)))
unexport gate_narrowed

check: override MAKEOVERRIDES :=
.PHONY: check
check: ## THE fleet gate: runs every leg, then fails naming each red one
	@$(foreach v,MAKEFLAGS GNUMAKEFLAGS,$(if $(filter command,$(origin $(v))),$(error REFUSING: $(v) is given as a command-line variable, so every leg would inherit flags this gate never saw: pass make's flags as flags)))$(if $(filter-out default,$(origin MAKE_COMMAND)),$(error REFUSING: MAKE_COMMAND is set by the $(origin MAKE_COMMAND), so a leg would not be make))$(if $(filter-out override,$(origin MAKEOVERRIDES)),$(error REFUSING: check's own `override MAKEOVERRIDES :=` is missing or changed, so a command-line variable would reach the legs: re-emit the gate))$(if $(subst $$(MAKE_COMMAND),,$(value MAKE)),$(error REFUSING: MAKE is $(value MAKE), not make's own $$(MAKE_COMMAND), so a leg would not be make))$(if $(and $(filter 1,$(words $(SHELL))),$(filter /bin/sh /usr/bin/sh /bin/bash /usr/bin/bash /bin/dash /usr/bin/dash /bin/zsh /usr/bin/zsh,$(SHELL))),,$(error REFUSING: SHELL is $(SHELL), not a POSIX shell that returns each leg's status))$(if $(or $(findstring i,$(filter-out -%,$(firstword $(MAKEFLAGS)))),$(findstring t,$(filter-out -%,$(firstword $(MAKEFLAGS)))),$(findstring e,$(filter-out -%,$(firstword $(MAKEFLAGS))))),$(error REFUSING: make -i ignores every failure, -t touches the legs instead of running them, and -e lets the environment override the makefile's tools (flags: $(filter-out -%,$(firstword $(MAKEFLAGS)))), so a red leg could pass: run make check without them))$(if $(findstring n,$(filter-out -%,$(firstword $(MAKEFLAGS)))),,$(if $(filter -I% --include-dir%,$(MAKEFLAGS)),$(error REFUSING: -I lets an included file (Makefile.local) come from another directory, into every leg: run make check without it))$(if $(filter --eval=%,$(MAKEFLAGS)),$(error REFUSING: --eval adds makefile text from the command line to every leg: put it in the makefile))$(if $(strip $(MAKEFILES)),$(error REFUSING: MAKEFILES ($(MAKEFILES)) reads other makefiles into every leg: unset it))$(foreach v,CHECK_LEGS MAKE MAKE_COMMAND SHELL .SHELLFLAGS $(if $(land_gate_alone),LAND_GATE_BASE),$(if $(filter environment% command,$(origin $(v))),$(error REFUSING: $(v) comes from the $(origin $(v)), so the caller chose how the legs run: set it in the makefile))))$(if $(strip $(CHECK_LEGS)),,$(error REFUSING: CHECK_LEGS is empty, so no leg would run))$(foreach v,$(filter-out PATH PPID SHELLOPTS BASHOPTS OPTIND UID EUID BASH_VERSINFO,$(.VARIABLES)),$(if $(filter command,$(origin $(v))),case '$(subst ','\'',$(v))' in ([0-9]*|*[!A-Za-z0-9_]*) ;; (*) unset '$(subst ','\'',$(v))';; esac; )) \
	$(if $(and $(value guard_slice),$(wildcard /sys/fs/cgroup/cgroup.controllers)),$(if $(guard_slice),,printf '%s\n' 'make check: this machine has no $(subst ','\'',$(FLEET_CI_SLICE)) (systemd gives it no cgroup: systemctl show -p ControlGroup $(subst ','\'',$(FLEET_CI_SLICE))), so each container is capped alone and nothing bounds them together: install it (luxarch --doc FLEET-AGENT-CONDUCT-STANDARD, "Shared machine")' >&2;)) \
	$(MAKE) --no-print-directory guard-version-check || exit 2; $(MAKE) --no-print-directory honest || exit 2; \
	D=$$(mktemp -d) || exit 2; pids=; slots=; running=; trap 'trap "" HUP INT TERM; [ -z "$$pids" ] || kill $$pids 2>/dev/null || :; rm -rf "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	gate_in() { printf '%s\n' '$(subst ','\'',$(CHECK_LEGS))' 'OS_UPGRADE_DATE=$(subst ','\'',$(OS_UPGRADE_DATE))' "BUILD_ARGS=$$1" 'NARROWING=$(subst ','\'',$(gate_narrowing))' 'REGISTRIES=$(foreach v,$(sort $(filter-out %NO_REGISTRY,$(filter %REGISTRY,$(.VARIABLES)))),$(v)$(if $(strip $($(v))),+,-))$(if $(filter /%,$(gate_images)), an image with none)' 'PINNED=$(foreach i,$(filter-out $(gate_tagged_images),$(gate_images)),$(lastword $(subst @, ,$(i))))'; $(if $(strip $(gate_tagged_images)),{ docker image inspect --format '{{.Id}}' -- $(foreach i,$(gate_tagged_images),'$(subst ','\'',$(i))') 2>&1 < /dev/null || :; } | LC_ALL=C sort;) cat -- $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))'); }; \
	hid() { git -c core.fsmonitor=false ls-files -v --full-name -- :/ 2>/dev/null 8<&- 9<&- | awk '/^(S|[abcdefghijklmnopqrstuvwxyz]) / { print substr($$0, 3); exit }'; }; \
	subs() { [ ! -e .gitmodules ] || git submodule --quiet foreach --quiet --recursive 'pwd -P' 2>/dev/null; }; \
	differs() { git -c core.fsmonitor=false -c core.fileMode=true -c core.symlinks=true diff-files --raw --ignore-submodules=all 2>/dev/null 8<&- 9<&- | awk '{ m = substr($$1, 2); if ($$2 != "000000" && m != $$2) { sub(/^[^\t]*\t/, ""); print; exit } }'; }; \
	endings() { git -c core.fsmonitor=false ls-files --eol "$$@" 2>/dev/null 8<&- 9<&- | awk '{ i = $$1; w = $$2; sub(/^i\//, "", i); sub(/^w\//, "", w); if (w != "" && i != w && !(w == "crlf" && $$0 ~ /eol=crlf/)) { sub(/^[^\t]*\t/, ""); print; exit } }'; }; \
	veil_in() { h=$$(hid); [ -z "$$h" ] || { printf 'git is told to hide changes to %s (assume-unchanged or skip-worktree). Undo it: git update-index --no-skip-worktree --no-assume-unchanged -- %s\n' "$$h" "$$h"; return; }; \
	  if [ "$$(git config --bool core.fileMode)" = false ] || [ "$$(git config --bool core.symlinks)" = false ]; then h=$$(differs); [ -z "$$h" ] || { printf 'the mode of %s is not the commit'"'"'s, and core.fileMode or core.symlinks hides it\n' "$$h"; return; }; fi; \
	  for a in "$$(git rev-parse --git-path info/attributes 2>/dev/null)" "$$(git config --path core.attributesFile || printf '%s' "$${XDG_CONFIG_HOME:-$${HOME:-}/.config}/git/attributes")" "$$(git var GIT_ATTR_SYSTEM 2>/dev/null || [ $$? -ne 129 ] || printf /etc/gitattributes)"; do ! grep -qsE '^[^#]*[[:space:]-](filter|text|eol|crlf|ident|binary|working-tree-encoding)([=[:space:]]|$$)' "$$a" || { printf '%s, outside the commit, has git change files as it compares them\n' "$$a"; return; }; done; \
	  for a in $$(git grep -hoE 'filter=[A-Za-z0-9_.-]+' HEAD -- '*.gitattributes' 2>/dev/null | sort -u); do a=$${a#filter=}; [ "$$a" = lfs ] || [ -z "$$(git config "filter.$$a.clean")$$(git config "filter.$$a.process")" ] || { printf 'the filter %s, set outside the commit, changes files as git compares them\n' "$$a"; return; }; done; \
	  h=; case "$$(git config core.autocrlf)" in ''|false|no|off|0) ! git grep -qE '(text|eol|crlf)' HEAD -- '*.gitattributes' 2>/dev/null || h=$$(endings ':(attr:text)' ':(attr:text=auto)');; *) h=$$(endings);; esac; [ -z "$$h" ] || printf 'the line endings of %s are not the commit'"'"'s, and git calls it clean\n' "$$h"; }; \
	veiled() { v=$$(veil_in); [ -n "$$v" ] || v=$$(subs | while IFS= read -r d; do w=$$(cd "$$d" && veil_in); [ -z "$$w" ] || { printf 'in %s, %s\n' "$$d" "$$w"; break; }; done); printf '%s' "$$v"; }; \
	unclean() { git -c core.fsmonitor=false status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null 8<&- 9<&-; }; \
	gate_key() { [ -z "$$(veiled)" ] && s=$$(unclean) && [ -z "$$s" ] && t=$$(git rev-parse -q --verify 'HEAD^{tree}' 2>/dev/null) && c=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && k=$$({ printf '%s\n' "$$t"; gate_in '$(subst ','\'',$(gate_build_args))'; } | git hash-object --stdin) && printf '%s/luxarch-gate/%s\n' "$$c" "$$k"; }; \
	spare() { echo "$$1" > "$$D/why"; return 1; }; \
	ignored_in() { git -c core.fsmonitor=false -c core.quotepath=off ls-files --others --ignored --exclude-standard --directory 2>/dev/null 8<&- 9<&- | LC_ALL=C grep -vE '$(gate_caches)' | while IFS= read -r f; do case "$$f" in .cache/|*/.cache/) [ -n "$$(ls -A "./$$f" 2>/dev/null)" ] || continue;; esac; case "$$f" in '"'*) printf '%s\n' "$$f";; */) [ "$$(head -c 43 "./$$f/CACHEDIR.TAG" 2>/dev/null)" = 'Signature: 8a477f597d28d172789f06886806bc55' ] || find "./$$f" \( -name .claude -o -name __pycache__ -o -name htmlcov -o -name .pytest_cache -o -name .ruff_cache -o -name .mypy_cache -o -name .import_linter_cache \) -prune -o -print 2>/dev/null;; *) printf './%s\n' "$$f";; esac; done; }; \
	ignored() { ( cd "./$$(git rev-parse --show-cdup)" && { ignored_in; subs | while IFS= read -r d; do ( cd "$$d" && ignored_in | sed "s#^\"\{0,1\}#&$${d}/#" ); done; } | head -n $$(($(gate_ignored_most) + 1)) | LC_ALL=C sort > "$$D/ignored"; \
	  LC_ALL=C awk '{ L[NR] = $$0 } /\/CACHEDIR[.]TAG$$/ { t = $$0; if ((getline l < t) > 0 && l ~ /^Signature: 8a477f597d28d172789f06886806bc55/) T[++n] = substr(t, 1, length(t) - 12); close(t) } END { for (i = 1; i <= NR; i++) { for (j = 1; j <= n; j++) if (index(L[i] "/", T[j]) == 1) break; if (j > n) print L[i] } }' "$$D/ignored" > "$$D/left"; \
	  [ "$$(grep -c '' "$$D/ignored")" -le $(gate_ignored_most) ] || { spare "git ignores more than $(gate_ignored_most) files here, most of the first ones under $$(awk -F / '{ n[$$2]++ } END { for (k in n) if (n[k] > m) { m = n[k]; b = k } print b }' "$$D/ignored"), and a test can read them"; return 1; }; \
	  ! grep -q '^"' "$$D/left" || { spare 'git ignores a file here whose name cannot be read by the line'; return 1; }; \
	  : > "$$D/files"; while IFS= read -r f; do if [ -h "$$f" ]; then printf 'link %s to %s\n' "$$f" "$$(readlink "$$f")"; [ ! -f "$$f" ] || printf '%s\n' "$$f" >> "$$D/files"; elif [ -f "$$f" ]; then x=; [ ! -x "$$f" ] || x=x; printf 'file%s %s\n' "$$x" "$$f"; printf '%s\n' "$$f" >> "$$D/files"; elif [ -d "$$f" ]; then printf 'dir %s\n' "$$f"; elif [ -e "$$f" ]; then printf 'other %s\n' "$$f"; else echo gone; fi; done < "$$D/left" > "$$D/kinds"; \
	  ! grep -qx gone "$$D/kinds" || { spare 'git ignores a file here that changes as it is read, or whose name cannot be read by the line'; return 1; }; \
	  [ ! -s "$$D/files" ] || { b=$$(tr '\n' '\0' < "$$D/files" | LC_ALL=C xargs -0 ls -dlnL 2>/dev/null | awk '{ s += $$5 } END { printf "%d\n", s }'); [ "$${#b}" -lt 10 ] && [ "$$b" -le $(gate_ignored_bytes) ] || { spare "the files git ignores here hold more than $$(($(gate_ignored_bytes) / 1048576)) MiB, and a test can read them"; return 1; }; }; \
	  h=$$(git hash-object --no-filters --stdin-paths < "$$D/files" 2>/dev/null) || { spare 'a file git ignores here cannot be read'; return 1; }; { cat "$$D/kinds"; printf '%s\n' "$$h"; } | git hash-object --stdin ); }; \
	inside() { q=$$(CDPATH= cd -P -- "$$1" 2>/dev/null && pwd -P) || q=$$(CDPATH= cd -P -- "$$(dirname -- "$$1")" 2>/dev/null && pwd -P) || return 1; case "$$q/" in "$$(pwd -P)"/*) return 0;; esac; return 1; }; \
	contexts() { printf '%s\n' $(foreach w,$(BUILD_ARGS),'$(subst ','\'',$(w))') | awk 'p { print; p = 0; next } $$0 == "--build-context" { p = 1; next } sub(/^--build-context=/, "") { print }' | sed -e '/:\/\//d' -e 's/^[^=]*=//' -e '/^$$/d'; }; \
	given() { printf '%s\n' $(foreach m,$(call gate_suite,mounts_from),'$(subst ','\'',$(m))') $(foreach m,$(call gate_suite,images),'$(subst ','\'',$(firstword $(subst |, ,$(m))))'); contexts; }; \
	unkept() { [ -z '$(gate_test_env)' ] || { echo '$(sort $(gate_test_env)) from the environment changed how the tests run: unset it'; return; }; given | while IFS= read -r m; do [ -z "$$m" ] || inside "$$m" || { printf 'the tests are given %s, which is outside this checkout: no commit holds it\n' "$$m"; break; }; done; }; \
	test_key() { rm -f "$$D/why"; v=$$(veiled); [ -n "$$v" ] || v=$$(unkept); [ -z "$$v" ] || { spare "$$v"; return 1; }; ig=$$(ignored) || return 1; c=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && t=$$(git ls-tree -r --full-tree HEAD 2>/dev/null | awk -F '\t' '$$2 !~ /^$(gate_state)$$/') && [ -n "$$t" ] && k=$$({ printf 'tests\n%s\nignored %s\n' "$$t" "$$ig"; gate_in '$(subst ','\'',$(gate_test_args))'; } | git hash-object --stdin) && printf '%s/luxarch-gate/%s\n' "$$c" "$$k"; }; \
	db_read() { $(MAKE) -pRrq --no-print-directory -- .luxarch-land-gate-database < /dev/null 2>/dev/null; }; \
	db() { [ -s "$$D/db" ] || db_read > "$$D/db" || :; }; \
	rule() { gr_leg="$$3" gr_dir="$$2" gr_machine='$(gate_machine_vars)' LC_ALL=C awk '$(gate_rule)' < "$$1"; }; \
	rule_id() { [ -s "$$D/rule.$$2" ] || { db; rule "$$D/db" "$$(pwd -P)" "$$1" > "$$D/rule.$$2"; }; git hash-object --stdin < "$$D/rule.$$2"; }; \
	rule_same() { [ -e "$$D/copy.db" ] || { mk='$(subst ','\'',$(MAKE_COMMAND))'; ( cd "$$D/tree" && "$$mk" -pRrq --no-print-directory -- .luxarch-land-gate-database < /dev/null > "$$D/copy.db" 2>/dev/null ) || :; }; [ -s "$$D/rule.$$2" ] && ! grep -q '^asks ' "$$D/rule.$$2" && rule "$$D/copy.db" "$$(cd "$$D/tree" && pwd -P)" "$$1" | cmp -s - "$$D/rule.$$2"; }; \
	copy_read() { db; < "$$D/db" gc_gr='$(origin GUARD_RUN)' gc_legs='$(filter-out $(gate_copied),$(gate_copyable))' awk 'function plain(t, s, w, i, n, P) { s = rec[t]; while (match(s, /"[^"]*"/)) { w = substr(s, RSTART, RLENGTH); gsub(/[$$][(]LUX(ARCH|LINT|AUDIT)_REGISTRY[)]/, "", w); if (w ~ /[$$][(]|`/) return 0; s = substr(s, 1, RSTART - 1) "Q" substr(s, RSTART + RLENGTH) } gsub(/[$$][(]GUARD_RUN[)] +[$$][(]LUXLINT(_IMAGE)?[)]( +--mypy)?/, "LUXLINT-RUN", s); gsub(/&&|[|][|]/, ";", s); if (s ~ /[`<>|&(){}\047\\*]/) return 0; n = split(s, P, ";"); for (i = 1; i <= n; i++) { w = P[i]; gsub(/^[ \t]+|[ \t]+$$/, "", w); while (sub(/^(if|then|else|elif|!)([ \t]+|$$)/, "", w)) ; if (w !~ /^($$|LUXLINT-RUN$$|(true|fi|echo|printf|set|exit|test|\[)([ \t]|$$)|[A-Za-z_][A-Za-z0-9_]*=[$$A-Za-z0-9?_]*$$)/) return 0 } return 1 } function ok(t, depth, i, n, P) { if (t == "guard-version-check") return 1; if (depth > 4 || lines[t] != 1 || bad[t]) return 0; if (nr[t] && !plain(t)) return 0; n = split(pre[t], P, /[ \t]+/); for (i = 1; i <= n; i++) if (P[i] != "" && !ok(P[i], depth + 1)) return 0; return nr[t] > 0 || pre[t] ~ /[^ \t]/ } /^# Make data base/ { db = 1 } /^# No pattern-specific variable values/ { nopat = 1 } /^# Files/ { files = 1; next } !files { next } $$0 == "" { cur = ""; skip = 0; next } $$0 == "# Not a target:" { skip = 1; next } substr($$0, 1, 1) == "\t" { if (cur != "") { l = substr($$0, 2); if (!cont && l ~ /^@?[ \t]*#/ && l !~ /\\$$/) next; if (!cont) { if (l ~ /^[@ \t]*[-+]/) bad[cur] = 1; sub(/^[@ \t]+/, "", l); rec[cur] = rec[cur] ";" } cont = sub(/\\$$/, " ", l); rec[cur] = rec[cur] l; nr[cur]++ } next } substr($$0, 1, 1) == "#" { next } !skip && match($$0, /^[^:#= \t]+:/) { t = substr($$0, 1, RLENGTH - 1); lines[t]++; r = substr($$0, RLENGTH + 1); if (r ~ /^:/ || r ~ /[=|]/) bad[t] = 1; else { pre[t] = r; cur = t; cont = 0 } next } END { if (!db || !files || !nopat || ENVIRON["gc_gr"] != "override") exit; n = split(ENVIRON["gc_legs"], L, /[ \t]+/); for (i = 1; i <= n; i++) if (L[i] != "" && ok(L[i], 0) && rec[L[i]] pre[L[i]] != "" && L[i] != "guard-version-check") printf " %s", L[i] }'; }; \
	copy_key() { [ -z "$${GIT_DIR:-}$${GIT_WORK_TREE:-}$${GIT_INDEX_FILE:-}" ] && [ -e .git ] || return 1; for f in $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))'); do case "/$$f/" in */../*) return 1;; esac; done; hp=$$(git config core.hooksPath 2>/dev/null) || hp=; case "$$hp/" in /?*|'~'*|../*|*/../*) return 1;; esac; [ "$$hp" = "$$(git config --worktree core.hooksPath 2>/dev/null || git config --local core.hooksPath 2>/dev/null)" ] || return 1; c=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && t=$$(git ls-tree -r --full-tree HEAD 2>/dev/null) && ! printf '%s\n' "$$t" | grep -q '^160000 ' && t=$$(printf '%s\n' "$$t" | awk -F '\t' '$$2 !~ /^$(gate_state)$$/') && [ -n "$$t" ] && k=$$({ printf 'copy\n%s\nhooks %s\n' "$$t" "$$hp"; gate_in '$(subst ','\'',$(gate_test_args))'; } | git hash-object --stdin) && printf '%s/luxarch-gate/%s\n' "$$c" "$$k"; }; \
	copy_made() { GIT_INDEX_FILE="$$D/index" git read-tree HEAD 2>/dev/null && GIT_INDEX_FILE="$$D/index" git update-index --force-remove -- $(gate_state_files) 2>/dev/null && mkdir "$$D/tree" && GIT_INDEX_FILE="$$D/index" git -c core.fsmonitor=false checkout-index -a -q --prefix="$$D/tree/" 8<&- 9<&- || return 1; for f in $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))'); do case "$$f" in /*) continue;; esac; [ -e "$$D/tree/$$f" ] || { case "$$f" in */*) mkdir -p "$$D/tree/$${f%/*}";; esac && cp "$$f" "$$D/tree/$$f"; } || return 1; done; git init -q "$$D/tree" 2>/dev/null && cp "$$D/index" "$$D/tree/.git/index" && { hp=$$(git config core.hooksPath 2>/dev/null) || hp=; [ -z "$$hp" ] || git -C "$$D/tree" config core.hooksPath "$$hp"; } && git -C "$$D/tree" config luxarch.copyof "$$(pwd -P | git hash-object --stdin)"; }; \
	copy_leg() { mk='$(subst ','\'',$(MAKE_COMMAND))'; cd "$$D/tree" && "$$mk" --no-print-directory "$$1"; }; \
	pick_key() { b=$${LUXARCH_LAND_BASE:-}; [ -n "$$b" ] || b='$(subst ','\'',$(gate_test_base))'; case "$$b" in ''|-*) return 1;; esac; b=$$(git rev-parse -q --verify "$$b^{commit}" 2>/dev/null) && b=$$(git merge-base HEAD "$$b" 2>/dev/null) && c=$$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) && m=$$({ cat -- "$$c/luxarch-test-map.json" 2>/dev/null || echo none; } | git hash-object --stdin) && printf 'test-affected.%s.%s\n' "$$b" "$$m"; }; \
	gc=$$(git rev-parse -q --verify HEAD 2>/dev/null) || gc=; R=; case '$(filter-out -%,$(firstword $(MAKEFLAGS)))' in *n*) ;; *) $(if $(strip $(gate_tagged_images)),for g in $(foreach i,$(gate_tagged_images),'$(subst ','\'',$(i))'); do docker image inspect -- "$$g" > /dev/null 2>&1 < /dev/null || docker pull -q -- "$$g" > /dev/null 2>&1 < /dev/null || :; done; )R=$$(gate_key) || R=; [ -n "$$R" ] || { h=$$(veiled); [ -z "$$h" ] || printf 'gate: this run is not recorded, for it may not test the commit: %s\n' "$$h" >&2; [ -n "$$h" ]; } || printf '%s\n' 'gate: this checkout has uncommitted changes (or git cannot read it), so this run is not recorded; worktree.py ready and land take only a recorded one: commit, then run it' >&2;; esac; \
	T=; P=; B=; Y=; CL=; if [ -n "$$R" ]; then T=$$(test_key) || { T=; cp "$$D/why" "$$D/why.first" 2>/dev/null || :; }; P=$$(pick_key) || P=; if [ -n '$(gate_copyable)' ]; then CL='$(gate_copied)'$$(copy_read) || CL='$(gate_copied)'; [ -z "$$CL" ] || B=$$(copy_key) || B=; fi; fi; \
	copied() { [ -n "$$B" ] && case " $$CL " in *" $$1 "*) ;; *) false;; esac; }; \
	passed_at() { if copied "$$1"; then find "$$B/$$2.$$(rule_id "$$1" "$$2")" -mmin -1440 2>/dev/null; fi; case "$$1" in audit|gitleaks) return 0;; test|test-affected) ;; *) find "$$R/$$2" -mmin -1440 2>/dev/null;; esac; [ -n "$$T" ] || return 0; for m in $$(t_marks "$$1"); do ! t_same "$$1" "$$m" || printf '%s\n' "$$m"; done; }; \
	t_marks() { case "$$1" in test) find "$$T/whole" -mmin -1440 2>/dev/null;; test-affected) find "$$T/test" -mmin -1440 2>/dev/null;; esac; [ "$$1" != test-affected ] || [ -z "$$P" ] || find "$$T/$$P" -mmin -1440 2>/dev/null; }; \
	reads() { [ -s "$$D/reads" ] || { reads_of > "$$D/reads.new" && [ -s "$$D/reads.new" ] || echo 'other git or make cannot say what the tests read' > "$$D/reads.new"; mv "$$D/reads.new" "$$D/reads"; }; cat "$$D/reads"; }; \
	reads_of() { [ -z "$$(git rev-parse --show-prefix 2>&1)" ] || { echo 'other the makefile is below the top of the repository'; return 0; }; \
	  o=; block_is || { takes_since && o=1; } || { echo 'other make test is not the emitted test block, unedited (luxarch --emit test-block)'; return 0; }; \
	  f=$$(gm_names='$(gate_state_names)' awk '$(gate_makefile)' $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))')) || return 1; [ -z "$$f" ] || { printf 'other %s names one of them where make reads it for every leg\n' "$$f"; return 0; }; \
	  [ -z "$$o" ] || { echo named; return 0; }; \
	  g=0; git grep -qIE '$(gate_state_names)' HEAD -- ':(top)*.py' ':(exclude,top).claude/*' 2>/dev/null || g=$$?; case "$$g" in 0) echo named; return 0;; 1) ;; *) return 1;; esac; \
	  if h=$$(hidden); then echo hidden; else printf 'other %s\n' "$$h"; fi; }; \
	takes_since() { [ -n '$(and $(gate_narrows),$(gate_takes_since))' ] && db && LC_ALL=C awk '/^test-affected:/ { f = 1; next } $$0 == "" { f = 0 } f && /^\t/ && /LUXARCH_GATE_PASSED_AT/ { x = 1 } END { exit !x }' "$$D/db"; }; \
	block_is() { set -- $(gate_test_block); awk -v n="$$1" '/^# luxarch:test-block asset /{ m++; k = n } k > 0 { print; k-- } END { exit m != 1 }' $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))') > "$$D/block" && [ "$$(sed 's/^\(TEST_[A-Z_]*\) *[:?]*=.*/\1/' "$$D/block" | git hash-object --stdin)" = "$$2" ] && db && LC_ALL=C awk '$(gate_block)' "$$D/block" "$$D/db"; }; \
	shown() { h=$$(pwd -P); q=$$(CDPATH= cd -P -- "$$1" 2>/dev/null && pwd -P) || { case "$$1" in */*) q=$${1%/*};; *) q=.;; esac; [ -e "$${q:-/}" ] || return 1; q=$$(CDPATH= cd -P -- "$${q:-/}" 2>/dev/null && pwd -P) || return 0; q=$${q%/}/$${1##*/}; }; case "$$h/" in "$${q%/}"/*) return 0;; esac; case "$$q/" in $(foreach f,.git $(gate_state_files),"$$h/$(f)/"*|)"$$h//"*) return 0;; esac; return 1; }; \
	hidden() { for w in $(foreach w,$(filter -f% --file% --target% --secret%,$(BUILD_ARGS)),'$(subst ','\'',$(w))'); do printf 'BUILD_ARGS holds %s\n' "$$w"; return 1; done; \
	  l=$$(contexts | while IFS= read -r w; do ! shown "$$w" || { printf '%s\n' "$$w"; break; }; done); [ -z "$$l" ] || { printf 'BUILD_ARGS gives the build the directory %s\n' "$$l"; return 1; }; \
	  for m in $(foreach m,$(call gate_suite,mounts_from),'$(subst ','\'',$(m))'); do ! shown "$$m" || { printf 'TEST_MOUNTS shows %s to the suite\n' "$$m"; return 1; }; done; \
	  [ -n '$(subst ','\'',$(call gate_suite,images))' ] || { echo 'the test block names no image'; return 1; }; \
	  for m in $(foreach m,$(call gate_suite,images),'$(subst ','\'',$(m))'); do x=$${m%%|*}; [ -d "$$x" ] || { printf 'the build context %s is no directory here\n' "$$x"; return 1; }; shown "$$x" || continue; [ "$$(cd -P -- "$$x" && pwd -P)" = "$$(pwd -P)" ] || { printf 'the build context %s holds the checkout\n' "$$x"; return 1; }; image_clean "$${m#*|}" || return 1; done; \
	  l=$$(git -c core.quotepath=on ls-files -s 2>/dev/null) || return 1; l=$$(printf '%s\n' "$$l" | sed -n 's/^120000 [^	]*	//p' | while IFS= read -r p; do x=$$(readlink -- "$$p" 2>/dev/null) || { printf '%s\n' "$$p"; break; }; case "$$x" in /*) ;; *) case "$$p" in */*) x=$${p%/*}/$$x;; esac;; esac; ! shown "$$x" || { printf '%s\n' "$$p"; break; }; done); [ -z "$$l" ] || { printf 'the link %s leads to them\n' "$$l"; return 1; }; \
	  services_clean; }; \
	services_clean() { [ -n '$(strip $(call gate_suite,services))' ] || return 0; $(call gate_suite,compose) config --no-env-resolution --no-consistency $(call gate_suite,services) > "$$D/services" 2>/dev/null < /dev/null && [ -s "$$D/services" ] || { echo 'compose cannot say what the test services mount'; return 1; }; \
	  ! grep -qE '^ +build:' "$$D/services" || { echo 'a test service is built from the repository'; return 1; }; \
	  l=$$(sed -nE 's/^ *(- )?(source|device|file): *//p' "$$D/services" | tr -d "\"'" | while IFS= read -r x; do case "$$x" in /*) ! shown "$$x" || { printf '%s\n' "$$x"; break; };; esac; done); [ -z "$$l" ] || { printf 'a test service mounts %s\n' "$$l"; return 1; }; }; \
	image_clean() { i=$$1.dockerignore; [ -e "$$i" ] || i=.dockerignore; if [ -f "$$i" ] && ! grep -q '^[[:space:]]*!' "$$i"; then k=0; for x in .git $(gate_state_files); do ! tr -d '\r' < "$$i" | sed 's#^[*][*]/##; s#^/##; s#/$$##' | grep -qxF -- "$$x" || k=$$((k + 1)); done; [ "$$k" -lt $(words .git $(gate_state_files)) ] || return 0; fi; [ -f "$$1" ] && x=$$(gi_files='.git $(gate_state_files)' LC_ALL=C awk '$(gate_image)' "$$1") || { printf '%s cannot be read\n' "$$1"; return 1; }; [ -z "$$x" ] || { printf '%s can put them in the test image (%s)\n' "$$1" "$$x"; return 1; }; }; \
	t_at() { c=$$(head -n 1 "$$1" 2>/dev/null) && case "$$c" in ''|-*) return 1;; esac && c=$$(git rev-parse -q --verify "$$c^{commit}" 2>/dev/null) && d=$$(git -c core.quotepath=on diff --name-only --no-renames --no-ext-diff --no-textconv --no-relative "$$c" HEAD -- 2>/dev/null) && [ -z "$$(printf '%s\n' "$$d" | grep -vxE '$(gate_state)' | sed '/^$$/d')" ] && printf '%s %s\n' "$$c" "$$(printf '%s' "$$d" | grep -c . || :)"; }; \
	t_same() { a=$$(t_at "$$2") || return 1; [ "$${a#* }" != 0 ] || return 0; [ "$$(reads)" = hidden ] && a=$$(git diff --raw --no-renames --no-ext-diff "$${a% *}" HEAD -- $(foreach f,$(gate_state_files),':(top)$(f)') 2>/dev/null) && ! printf '%s\n' "$$a" | grep -qvE '^:100(644|755) 100(644|755) .* M	'; }; \
	t_past() { for m in $$(t_marks "$$1"); do ! t_at "$$m" > /dev/null || return 0; done; return 1; }; \
	t_since() { [ -n '$(gate_narrows)' ] && [ -n "$$T" ] && [ -n "$$(t_marks "$$1")" ] && [ "$$(reads)" = named ] || return 1; for m in $$(t_marks "$$1"); do a=$$(t_at "$$m") || continue; touch -r "$$m" "$$D/aged.$$1" || return 1; printf '%s\n' "$${a% *}"; return 0; done; return 1; }; \
	whole_ran() { awk '/^── make test(-affected)?: / { next } !/^test-affected: / { exit } /^test-affected: the whole suite/ { f = 1; exit } END { exit !f }' "$$1"; }; \
	f_at() { { [ -n "$$T" ] && m=$$(find "$$T/first.$$1" -mmin -1440 2>/dev/null) && [ -n "$$m" ] && t_at "$$m" >/dev/null; } || return 0; printf '%s' "$${m:-}"; }; \
	from() { c=$$(head -n 1 "$$1" 2>/dev/null) || c=; w=$$(date -r "$$1" '+%F %T' 2>/dev/null) || w='an earlier run'; if [ "$$c" = "$$gc" ] || { a=$$(git rev-parse -q --verify "$$c^{tree}" 2>/dev/null) && [ "$$a" = "$$(git rev-parse -q --verify "$$gc^{tree}" 2>/dev/null)" ]; }; then printf 'passed on this tree at %s (commit %.12s), not run again' "$$w" "$$c"; else printf 'passed at commit %.12s (%s), and no file it reads has changed since: not run again' "$$c" "$$w"; fi; }; \
	G=check; S=; W=; J=; lj=$${LUXARCH_LAND_JUDGED:-}; unset LUXARCH_LAND_JUDGED; if [ '$(if $(and $(land_gate_alone),$(filter override,$(origin LUXARCH_LAND_GATE_RUN))),$(LUXARCH_LAND_GATE_RUN))' = 1 ]; then G=land-gate; lg_b='$(subst ','\'',$(LAND_GATE_BASE))'; lg_v=; lg_mb=; \
	  case "$$lg_b" in ''|-*) W="LAND_GATE_BASE ($$lg_b) is not a branch name";; *) \
	    if lg_mb=$$(git rev-parse -q --verify "$$lg_b^{commit}" 2>/dev/null 8<&- 9<&-) && lg_mb=$$(git merge-base HEAD "$$lg_mb" 2>/dev/null 8<&- 9<&-) && lg_p=$$(git -c core.quotepath=on -c core.fsmonitor=false diff --raw --no-abbrev --no-renames --no-color --no-ext-diff --no-relative --ignore-submodules=none "$$lg_mb" -- 2>/dev/null 8<&- 9<&-) && lg_u=$$(git -c core.quotepath=on -c core.fsmonitor=false ls-files --others --exclude-standard --full-name -- :/ 2>/dev/null 8<&- 9<&-); then \
	      lg_h=$$(hid); \
	      if [ -n "$$lg_h" ]; then W="git is told to hide changes to $$lg_h (assume-unchanged or skip-worktree)"; \
	      else lg_v=$$({ printf '%s\n' "$$lg_p"; printf '%s\n' "$$lg_u" | sed '/^$$/d; s/^/? /'; } | awk '$$0 == "" { next } { p = ""; k = 1 } substr($$0, 1, 1) == ":" && (t = index($$0, "\t")) { p = substr($$0, t + 1); k = (substr($$0, 2, 6) " " substr($$0, 9, 6)) ~ /1[26]0000/ } substr($$0, 1, 2) == "? " { p = substr($$0, 3); k = 0 } { n++ } !k && p !~ /^"/ && (p ~ /[.](md|rst)$$/ || p ~ /^docs[/].*[.](png|jpg|jpeg|gif|svg|webp)$$/) { d = 1; next } { o = 1; if (f == "") f = (p == "" ? $$0 : p) } END { printf "%s %d %s\n", (o ? "other" : (d ? "docs" : "none")), n, f }'); fi; \
	    else W="the change cannot be read against $$lg_b (git cannot read it, or HEAD has no merge base with it)"; fi;; esac; \
	  lg_n=$$(printf '%s' "$$lg_v" | awk '{ print $$2 + 0 }'); lg_f=$$(printf '%s' "$$lg_v" | cut -d ' ' -f 3-); \
	  case "$$lg_v" in docs\ *) lg_r=$$($(MAKE) -pRrq --no-print-directory -- .luxarch-land-gate-database < /dev/null 2>/dev/null | lg_i_mypy='$(subst ','\'',$(LUXLINT))' lg_i_audit='$(subst ','\'',$(LUXAUDIT))' lg_gr='$(origin GUARD_RUN)' awk 'BEGIN { want["mypy"] = "@$$(GUARD_RUN) $$(LUXLINT) --mypy"; want["audit"] = "@$$(GUARD_RUN) $$(LUXAUDIT)"; img["mypy"] = ENVIRON["lg_i_mypy"]; img["audit"] = ENVIRON["lg_i_audit"]; ok["@$$(GUARD_RUN) $$(LUXLINT)"] = 1; ok["@$$(GUARD_RUN) $$(LUXARCH)"] = 1; ok[want["mypy"]] = 1; ok[want["audit"]] = 1 } /^# Make data base/ { db = 1 } /^# No pattern-specific variable values/ { nopat = 1 } /^# Files/ { files = 1; next } !files { next } $$0 == "" { cur = ""; skip = 0; next } $$0 == "# Not a target:" { skip = 1; next } substr($$0, 1, 1) == "\t" { if (cur != "") { nr[cur]++; rec[cur] = substr($$0, 2) } next } substr($$0, 1, 1) == "#" { next } !skip && match($$0, /^[^:#= \t]+:/) { t = substr($$0, 1, RLENGTH - 1); lines[t]++; r = substr($$0, RLENGTH + 1); if (r ~ /^:/ || r ~ /=/) bad[t] = 1; else { pre[t] = r; cur = t } next } END { if (!db || !files) { print "unread"; exit } for (t in want) { why = ""; if (!nopat) why = "the makefile sets pattern-specific variables"; else if (lines[t] != 1 || bad[t] || nr[t] != 1 || rec[t] != want[t]) why = "its rule is not the emitted guard-run leg (" want[t] ", nothing else in its rule)"; else if (ENVIRON["lg_gr"] != "override") why = "GUARD_RUN is not the override of the guard-run block"; else if (img[t] !~ /^[A-Za-z0-9][A-Za-z0-9._:\/@-]*$$/) why = "its image is not one image reference"; else { n = split(pre[t], P, /[ \t|]+/); for (i = 1; i <= n; i++) { q = P[i]; if (q == "") continue; if (lines[q] != 1 || bad[q] || nr[q] != 1 || !(rec[q] in ok) || pre[q] ~ /[^ \t]/) why = "its prerequisite " q " is not an emitted guard-run leg" } } if (why == "") print "skip " t; else print "run " t " " why ", so nothing shows what it reads" } }'); lg_a=; if [ -e .luxaudit.toml ] || [ -L .luxaudit.toml ]; then lg_a=0; grep -qs -e vendored -e '\\' -- .luxaudit.toml < /dev/null 8<&- 9<&- || lg_a=$$?; case "$$lg_a" in 0) lg_a=".luxaudit.toml can declare vendored files (it names vendored, or holds an escape that can spell it), and luxaudit hashes every file a vendored manifest lists, a doc among them";; 1) lg_a=;; *) lg_a=".luxaudit.toml cannot be read, and it can declare vendored files, which luxaudit hashes, a doc among them";; esac; fi; [ -z "$$lg_a" ] || lg_r=$$(printf '%s\n' "$$lg_r" | awk -v w="$$lg_a" '$$1 == "skip" && $$2 == "audit" { print "run audit " w; next } { print }'); \
	    case "$$lg_r" in skip\ *|run\ *) S=$$(printf '%s\n' "$$lg_r" | awk '$$1 == "skip" { printf " %s", $$2 }'); printf '%s\n' "$$lg_r" | awk '$$1 == "run" { l = $$2; $$1 = ""; $$2 = ""; sub(/^ +/, ""); printf "make land-gate: %s runs on this documentation-only change: %s (the table: check-gate v13)\n", l, $$0 }'; [ -n "$$S" ] || W="neither mypy nor audit can be skipped (above)";; *) W="make's database could not be read, so nothing shows what mypy and audit read";; esac;; other\ *) W="$$lg_f is not documentation, so any leg can read it";; none\ *) W="the branch changes nothing against $$lg_b, so nothing shows which legs it can reach";; esac; \
	  if [ -n "$$S" ]; then printf 'make land-gate: the %s path(s) the branch changes against %s (merge base %s) are all documentation (*.md, *.rst, an image under docs/), which the emitted guard-run mypy and audit legs do not read: skipped:%s; every other leg runs (the table: check-gate v13)\n' "$$lg_n" "$$lg_b" "$$(printf '%s' "$$lg_mb" | cut -c1-12)" "$$S"; \
	  else printf 'make land-gate: every leg runs: %s (the table: check-gate v13)\n' "$$W"; fi; \
	  for l in lint mypy arch audit; do case " $$lj " in *" $$l "*) J="$$J $$l";; esac; done; \
	  [ -z "$$J" ] || printf "make land-gate: the land queue has these legs judged on this tree, so they do not run here:%s (check-gate v17)\n" "$$J"; fi; \
	first=; fran=; fpassed=; for fl in $(gate_first); do n=$$(printf '%s' "$$fl" | tr -c 'A-Za-z0-9_.-' '_'); fran="$$fran $$fl"; \
	  fm=; [ -z "$$R" ] || fm=$$(f_at "$$n"); if [ -n "$$fm" ]; then printf '\n── make %s: %s\n' "$$fl" "$$(from "$$fm")"; continue; fi; \
	  printf '\n── make %s (it runs first)\n' "$$fl"; if $(MAKE) --no-print-directory "$$fl" < /dev/null; then fpassed="$$fpassed $$n"; else first=" $$fl"; break; fi; done; \
	i=0; for leg in $(check_legs); do [ -z "$$first" ] || break; \
	  i=$$((i + 1)); n=$$(printf '%s' "$$leg" | tr -c 'A-Za-z0-9_.-' '_'); \
	  case " $$S $$J " in *" $$leg "*) slots="$$slots +"; continue;; esac; \
	  if [ -n "$$R" ] && [ -n "$$(passed_at "$$leg" "$$n")" ]; then slots="$$slots -"; continue; fi; \
	  na=; case "$$leg" in test|test-affected) [ -z "$$R" ] || na=$$(t_since "$$leg") || na=;; esac; \
	  nw=; case "$$leg" in test|test-affected) if [ -z "$$na" ] && [ -n "$$R" ] && [ -n "$$T" ] && t_past "$$leg"; then nw=$$(reads); case "$$nw" in other\ *) nw=$${nw#* };; named) nw='its Python names one';; *) nw='one was added, removed or is no plain file';; esac; fi;; esac; \
	  co=; if copied "$$leg"; then [ -n "$$Y" ] || { copy_made && Y=yes; } || Y=no; if [ "$$Y" = no ]; then :; elif rule_same "$$leg" "$$n"; then co="$$D/tree"; else CL=" $$CL "; CL="$${CL%% $$leg *} $${CL#* $$leg }"; printf 'gate: %s runs in the checkout: in a copy of the commit make reads another rule for it, or may (its variable asks the shell or the disk), or cannot read the makefile\n' "$$leg"; fi; fi; \
	  ( unset LUXARCH_GATE_PASSED_AT; started=$$(date +%s); rc=0; : > "$$D/$$i.log"; if [ -n "$$co" ]; then copy_leg "$$leg" < /dev/null >> "$$D/$$i.log" 2>&1 || rc=$$?; printf '%s %s\n' "$$rc" "$$(($$(date +%s) - started))" > "$$D/$$i.rc"; exit 0; fi; [ -z "$$nw" ] || printf '── make %s: an earlier pass differs from this commit in $(gate_state_files) alone, and a test could have read them: %s\n' "$$leg" "$$nw" > "$$D/$$i.log"; if [ -n "$$na" ]; then printf '── make %s: its tests passed at %s, whose tree is this one but for the guards'"'"' status files: it runs what they reach (check-gate v15)\n' "$$leg" "$$na" > "$$D/$$i.log"; fi; $(if $(gate_narrows),if [ -n "$$na" ]; then LUXARCH_LAND_BASE="$$na" LUXARCH_GATE_PASSED_AT="$$na" $(MAKE) --no-print-directory test-affected >> "$$D/$$i.log" 2>&1 < /dev/null || rc=$$?; else )$(MAKE) --no-print-directory "$$leg" >> "$$D/$$i.log" 2>&1 < /dev/null || rc=$$?$(if $(gate_narrows),; fi); printf '%s %s\n' "$$rc" "$$(($$(date +%s) - started))" > "$$D/$$i.rc" ) & pids="$$pids $$!"; slots="$$slots $$!"; running="$$running $$i:$$!:$$leg"; \
	done; \
	[ "$$Y" != yes ] || { l=$$(for l in $(check_legs); do ! copied "$$l" || printf ' %s' "$$l"; done); [ -z "$$l" ] || printf 'gate: these legs run in a copy of this commit without $(gate_state_files), so a commit of those alone does not run them again:%s\n' "$$l"; }; \
	gp='$(subst ','\'',$(strip $(GATE_PROGRESS_SECS)))'; case "$$gp" in ''|*[!0-9]*) gp=0;; esac; gs=$$(date +%s); \
	lg_alive() { [ ! -f "$$D/$$1.rc" ] || return 1; if [ -r "/proc/$$2/stat" ]; then [ "$$(sed 's/.*) [A-Za-z] //' "/proc/$$2/stat" 2>/dev/null | cut -d ' ' -f 1)" = "$$$$" ]; else kill -0 "$$2" 2>/dev/null; fi; }; \
	progress() { now=$$(date +%s); for e in $$running; do ei=$${e%%:*}; ep=$${e#*:}; el=$${ep#*:}; ep=$${ep%%:*}; lg_alive "$$ei" "$$ep" || continue; et=$$((now - gs)); last=$$(tail -n 40 "$$D/$$ei.log" 2>/dev/null | tr -d '\r' | sed '/^[[:space:]]*$$/d' | tail -n 1 | cut -c 1-160); printf '── make %s: running %sm %ss · %s\n' "$$el" "$$((et / 60))" "$$((et % 60))" "$${last:-(no output yet)}"; done; }; \
	if [ "$$gp" -gt 0 ] && [ -n "$$running" ]; then for e in $$running; do ei=$${e%%:*}; el=$${e#*:}; el=$${el#*:}; printf '── %s runs; its output so far: tail -f %s/%s.log\n' "$$el" "$$D" "$$ei"; done; fi; \
	set -- $$slots; failed=$$first; passed=; cpassed=; tpassed=; aged=; reused=; skipped=; judged=; ran=$$fran; i=0; for leg in $(check_legs); do [ -z "$$first" ] || break; \
	  i=$$((i + 1)); n=$$(printf '%s' "$$leg" | tr -c 'A-Za-z0-9_.-' '_'); p=$$1; shift; \
	  case "$$p" in +|-) ;; *) if [ "$$gp" -gt 0 ]; then while lg_alive "$$i" "$$p"; do w=0; while [ "$$w" -lt "$$gp" ] && lg_alive "$$i" "$$p"; do sleep 1; w=$$((w + 1)); done; ! lg_alive "$$i" "$$p" || progress; done; fi;; esac; \
	  printf '\n── make %s\n' "$$leg"; \
	  if [ "$$p" = + ]; then case " $$J " in *" $$leg "*) judged="$$judged $$leg"; printf "── make %s: not run: the land queue has it judged on this tree\n" "$$leg"; continue;; esac; skipped="$$skipped $$leg"; printf '── make %s: skipped: no path the branch changes can reach it (every one is documentation)\n' "$$leg"; continue; fi; ran="$$ran $$leg"; \
	  if [ "$$p" = - ]; then reused="$$reused $$leg"; printf '── make %s: %s\n' "$$leg" "$$(from "$$(passed_at "$$leg" "$$n" | head -n 1)")"; continue; fi; \
	  wait "$$p" 2>/dev/null || :; rc=; secs=; [ ! -f "$$D/$$i.rc" ] || read -r rc secs < "$$D/$$i.rc"; \
	  cat "$$D/$$i.log" 2>/dev/null || :; \
	  if [ "$$rc" != 0 ] && [ "$$Y" = yes ] && copied "$$leg"; then printf 'gate: %s ran in a copy of this commit that holds no untracked file and none of $(gate_state_files). If it failed for want of one, set GATE_CHECKOUT_LEGS to %s in the makefile: it then runs in the checkout\n' "$$leg" "$$leg"; fi; \
	  if [ "$$rc" != 0 ]; then failed="$$failed $$leg"; elif [ "$$leg" != audit ] && [ "$$leg" != gitleaks ] && [ "$$leg" != test ] && [ "$$leg" != test-affected ]; then if copied "$$leg" && [ "$$Y" = yes ]; then cpassed="$$cpassed $$n"; else passed="$$passed $$n"; fi; fi; \
	  if [ "$$rc" = 0 ]; then case "$$leg" in test) tpassed="test whole";; test-affected) tpassed=$$P; ! whole_ran "$$D/$$i.log" || tpassed=test;; esac; case "$$leg" in test|test-affected) aged=; [ ! -e "$$D/aged.$$leg" ] || whole_ran "$$D/$$i.log" || aged="$$D/aged.$$leg";; esac; fi; \
	  printf '── make %s: %ss\n' "$$leg" "$${secs:-?}"; \
	done; pids=; \
	if [ -n "$$R" ] && [ -n "$$passed" ] && [ "$$(gate_key)" = "$$R" ] && mkdir -p "$$R"; then for n in $$passed; do printf '%s\n' "$$gc" > "$$R/$$n"; done; fi; \
	if [ -n "$$B" ] && [ -n "$$cpassed" ] && [ "$$(gate_key)" = "$$R" ] && [ "$$(copy_key)" = "$$B" ] && mkdir -p "$$B"; then for n in $$cpassed; do printf '%s\n' "$$gc" > "$$B/$$n.$$(git hash-object --stdin < "$$D/rule.$$n")"; done; fi; \
	if [ -n "$$R" ] && [ -n "$$fpassed$$tpassed" ]; then nk=; [ -n "$$T" ] || nk=$$(cat "$$D/why.first" 2>/dev/null); if [ -z "$$nk" ] && [ -n "$$T" ] && [ "$$(gate_key)" = "$$R" ]; then t=$$(test_key) || t=; \
	  if [ "$$t" != "$$T" ]; then nk=$$(cat "$$D/why" 2>/dev/null); [ -n "$$nk" ] || nk='a file git ignores changed while the legs ran (a cache is left out by its CACHEDIR.TAG)'; \
	  elif mkdir -p "$$T"; then for n in $$fpassed; do printf '%s\n' "$$gc" > "$$T/first.$$n"; done; case "$$tpassed" in ''|test|"test whole") ;; *) [ "$$(pick_key)" = "$$tpassed" ] || tpassed=;; esac; for m in $$tpassed; do printf '%s\n' "$$gc" > "$$T/$$m"; [ -z "$$aged" ] || touch -r "$$aged" "$$T/$$m"; done; fi; fi; \
	  [ -z "$$nk" ] || printf '\ngate: the pass of the tests is not kept: %s\n' "$$nk"; fi; \
	case '$(filter-out -%,$(firstword $(MAKEFLAGS)))' in *n*) ;; *) gw=; gk=; if [ -z "$$R" ]; then gw=$$(veiled); [ -n "$$gw" ] || gw='the checkout had uncommitted changes when it started'; elif [ -n '$(gate_narrowed)' ]; then gw='$(gate_narrowed) from the environment narrowed it: unset it'; elif [ "$$(git rev-parse -q --verify HEAD 2>/dev/null)" != "$$gc" ]; then gw='HEAD moved while it ran'; elif ! gk=$$(gate_key) || [ -z "$$gk" ]; then gw="a leg left files git sees as changes (remove them, or add them to .gitignore): $$({ veiled; unclean; } | head -n 5 | tr '\n' ';')"; elif ! { mkdir -p "$$gk" && printf 'commit %s\nran%s\nfailed%s\n' "$$gc" "$$ran$$judged" "$$failed$$judged" > "$$gk/.gate.$$$$" && mv -f "$$gk/.gate.$$$$" "$$gk/.gate"; }; then gw='its record could not be written'; fi; [ -z "$$gw" ] || printf '\ngate: NOT RECORDED: %s. worktree.py ready and land will ask for this gate again\n' "$$gw" >&2; [ -z "$$R" ] || [ -z "$$gk" ] || [ "$$gk" = "$$R" ] || printf '\ngate: its passes were not kept, so the next gate on this tree runs every leg again: a guard image it found by its tag was removed or re-tagged while it ran\n' >&2;; esac; \
	if [ -n "$$R" ]; then for d in "$${R%/*}"/*/; do [ ! -d "$$d" ] || [ -n "$$(find "$$d" -type f -mmin -1440 2>/dev/null)" ] || find "$$d" -depth -delete 2>/dev/null || :; done; fi; \
	if [ -n "$$first" ]; then printf '\n✗ make check FAILED:%s (every leg ran that runs first, up to this one; the others were not run)\n' "$$first"; exit 1; fi; \
	if [ -n "$$failed" ]; then printf '\n✗ make check FAILED:%s (every leg ran%s; each one is above)\n' "$$failed" "$${skipped:+ that the change can reach; skipped:$$skipped}"; exit 1; fi; \
	case '$(filter-out -%,$(firstword $(MAKEFLAGS)))' in *n*) printf '\nmake -n: the legs above were printed, not run, so make %s gives no verdict\n' "$$G"; exit 1;; esac; \
	printf '\n✓ make %s: every leg passed (%s)%s%s%s\n' "$$G" "$${ran# }" "$${reused:+, on an earlier run:$$reused}" "$${skipped:+; skipped, as no path the change makes can reach them:$$skipped (make check runs them)}" "$${judged:+; judged by the land queue:$$judged}"

# The close-out gate: `make check` with only the legs the change can reach, its test leg the test
# block's `test-affected`.
.PHONY: land-gate
land-gate: override LUXARCH_LAND_GATE_RUN = $(land_gate_alone)
land-gate: check ## The close-out gate (and the land queue's): make check with only the legs the change can reach (every leg when it cannot tell)
	@:

# A green check must MEAN nothing was silently unchecked. `--assert-scans` fails only when a
# rule family inspected ZERO files (a dir it points at is empty/absent) — never on reds — and
# `--preflight` fails when the mypy run isn't honest. Both probes already lived in
# onboard-check, but that target isn't the daily gate: luxarch 0.114.0 closed exactly that
# loophole after a repo certified 8/9 green for two days with two blind rule families,
# because nothing turned the scanned-nothing footer into an exit code. Placed early in
# `check` so a later red step can't skip it.
honest: ## a green check must mean nothing was silently unchecked
	@if [ -z "$(LUXARCH_REGISTRY)" ] || [ -z "$(LUXLINT_REGISTRY)" ]; then \
	  echo "guard registry unset (see Makefile.local.example) — cannot verify honesty"; exit 1; \
	fi
	@$(GUARD_RUN) $(LUXARCH_IMAGE) --assert-scans
	@$(GUARD_RUN) $(LUXLINT_IMAGE) --preflight

# The machine gate for "is this repo ONBOARDED" — wiring + honesty, deliberately distinct
# from findings red/green. Passing means the SIGNALS ARE TRUSTWORTHY, so the reds it leaves
# are real and can be burned down with confidence; it says nothing about how many there are.
# `--assert-scans` is the hollow-green net: a rule family that inspected ZERO files (a dir it
# points at is empty/absent) is a false green, which the standard calls worse than a red.
# The full-history gitleaks leg matters because the pre-commit hook only sees STAGED diffs —
# a leak untouched since an old commit passes every commit yet stays in history.
# See luxarch --doc FLEET-ONBOARDING-STANDARD §5.
onboard-check: ## Prove the repo is onboarded: all three guards on + honest + privacy wired
	@set +e; fail=0; \
	if [ -z "$(LUXARCH_REGISTRY)" ] || [ -z "$(LUXLINT_REGISTRY)" ] || [ -z "$(LUXAUDIT_REGISTRY)" ]; then \
	  echo "guard registry unset (see Makefile.local.example) — cannot verify onboarding"; exit 1; \
	fi; \
	$(GUARD_RUN) $(LUXARCH_IMAGE)  --version      >/dev/null || { echo "luxarch not wired";  fail=1; }; \
	$(GUARD_RUN) $(LUXLINT_IMAGE)  --version      >/dev/null || { echo "luxlint not wired";  fail=1; }; \
	$(GUARD_RUN) $(LUXAUDIT_IMAGE) --version      >/dev/null || { echo "luxaudit not wired"; fail=1; }; \
	$(GUARD_RUN) $(LUXARCH_IMAGE)  --assert-scans >/dev/null 2>&1 || { echo "luxarch: a rule family scanned NOTHING (hollow green) — point it at real code or remove the surface"; fail=1; }; \
	$(GUARD_RUN) $(LUXLINT_IMAGE)  --preflight    >/dev/null || { echo "mypy run NOT honest (luxlint --preflight)"; fail=1; }; \
	$(GUARD_RUN) $(LUXAUDIT_IMAGE) 2>&1 | grep -q "scan could not run" && { echo "luxaudit can't scan — supply-chain blind"; fail=1; }; \
	[ -f hooks/pre-commit ] || { echo "secret git-hooks NOT wired (luxlint --emit-hooks | sh, commit hooks/)"; fail=1; }; \
	[ ! -d .github/workflows ] || { echo "public CI present — make check is the sole gate (remove .github/workflows)"; fail=1; }; \
	! grep -qE 'ruff[[:space:]]+format' Makefile 2>/dev/null || { echo "Makefile shells the formatter directly (wrong width) — use 'luxlint --format'"; fail=1; }; \
	$(MAKE) -s gitleaks >/dev/null 2>&1 || { echo "gitleaks found secrets in FULL history — the pre-commit hook only sees staged diffs; scrub before onboarding is complete"; fail=1; }; \
	[ $$fail -eq 0 ] && echo "onboard-check: all three guards on + honest + privacy wired + history clean ✓" || { echo "onboard-check FAILED"; exit 1; }

hooks: ## Install the committed git hooks (pre-commit + pre-push run the gitleaks scan)
	git config core.hooksPath hooks
	@printf "✓ core.hooksPath -> hooks (pre-commit + pre-push secret scan active)\n"

# luxarch:gitleaks asset v36 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit gitleaks`.
# ── The privacy gate: EVERY surface a commit publishes ──────────────────────────────────────────
# Emitted by `luxarch --emit gitleaks`. Drop in verbatim.
#
# `gitleaks` scans DIFF CONTENT. A commit's author/committer address lives in the commit object
# HEADER and never appears in a patch, so no content rule can ever match it — it is a surface the
# scanner does not read. A repo reported `no leaks found` over 963 commits while 29 of them carried a
# personal address in both the author and committer fields, and it would have reported exactly the
# same thing after the scrub: identical output, opposite truth. Measured across the fleet, EIGHT
# repos carry a personal address in history and two of them are PUBLIC.
#
# The commit MESSAGE is a third surface: it is neither a patch nor the header, so no scan of file
# content reads a denylisted host it names. Every commit and annotated-tag message in history is scanned
# with the same config as file
# content, and `gitleaks-commit-msg` scans the message being written (run by hooks/commit-msg).

# The fleet's makefiles need GNU make 4 or later. macOS ships GNU make 3.81, which cannot read this
# block (nor some others) and would stop every target with a parse error. make reads lines in order,
# so this refusal comes first and says what to do: `brew install make`, then run `gmake` (or put
# "$(brew --prefix)/opt/make/libexec/gnubin" first on PATH, so `make` is GNU make 4).
$(if $(filter 3.%,$(MAKE_VERSION)),$(error REFUSING: GNU make $(MAKE_VERSION) is too old for this Makefile; it needs GNU make 4 or later. On macOS: brew install make; then run gmake))

# Commit identities this repo accepts. The fleet account's `users.noreply.github.com` address, plus
# GitHub's own web-UI committer. Widen ONLY for a real outside contributor, with a comment saying who.
# NOT for the org account's real address: a role mailbox in commit metadata is published with every
# clone exactly like a personal one (six fleet repos carried it, one PUBLIC). Its
# omission here is the policy, not an oversight: the answer is the scrub printed below, and the
# repo's agent performs it once the OWNER approves the force-push.
# Anchored on the CLOSING BRACKET, because the compared line is `Name <email>` — not a bare
# address. The first cut allowed `^noreply@github.com$$`, which can NEVER match a
# `Name <email>` line, so the GitHub web-UI identity was silently DENIED and the canonical
# recipe would have refused on any repo carrying a web-UI commit. Measured across the fleet: it
# denied 4 of 6 distinct identity lines instead of the 3 real offenders.
# It was missed because the only repo it was tested on has no web-UI commits, so the broken
# branch never ran. The bracket also closes a substring hole: unanchored,
# `<x@users.noreply.github.com.attacker.test>` would have been allowed.
# The noreply address is `<local@users.noreply.github.com>`, and the local part has no `@`:
# `<dev.real@gmail.com.users.noreply.github.com>` is a real address in the clear. It is the fleet
# ACCOUNT, not any noreply address, so a stranger's (or a second account's) noreply committer is
# refused. The two allowed are the fleet account and GitHub's web-UI committer.
# The allowance is read from the makefile only: set it there, above this block, to add an identity.
# The identity pass refuses one from the environment or the command line, where a value left in
# the shell (`GIT_IDENTITY_OK=.`) would match every author and pass any identity. It is never
# exported, so a bare `export` in the makefile does not hand it to a sub-make as such a value.
# An allowance other than this default is honoured only while every makefile make reads is a
# file this repository commits, unchanged from HEAD (its content compared): an untracked, edited,
# other-repository or space-named makefile refuses it, whatever that makefile holds.
GIT_IDENTITY_OK ?= <214140984\+luxardolabs@users\.noreply\.github\.com>$$|<noreply@github\.com>$$
unexport GIT_IDENTITY_OK

# The secret scanner, PINNED and MIRRORED in the fleet registry. The fleet bans a moving tag everywhere
# it can see one: with one, the privacy gate could not run with ghcr unreachable or the local copy
# pruned, and nothing would record which scanner said "no leaks found". New detection rules still
# arrive, through the fleet's
# own mechanism: luxarch bumps this pin in a release, and `repo.emitted_assets_current` tells you to re-emit.
# The HOST is never written here: this asset is pasted verbatim into a committed Makefile, and on a
# public repo the fleet's own gitleaks disclosure tier refuses the private registry's name. The mirror
# lives beside the guards, so the ref is
# derived from wherever this repo already pulls luxlint (`$(LUXLINT)`, which the scan below needs
# anyway). It works whichever variable holds your guard registry (REGISTRY, LUXARCH_REGISTRY, …).
# Recursive `=` so it resolves at use, whatever order LUXLINT is defined in.
# PINNED BY DIGEST, and buildable off-network. The digest is the scanner's identity; the registry is
# only where it is fetched from. Beside a registry-qualified `$(LUXLINT)` it pulls the fleet mirror; with
# a local guard build (`luxlint:local`, on a machine with no access to the fleet registry, such as an
# airgapped laptop) it pulls the public image. The mirror and the public image share the digest, so both
# resolve to the same bits, and a tampered or re-tagged copy fails the pull instead of scanning.
override GITLEAKS_IMAGE = $(if $(findstring /,$(LUXLINT)),$(dir $(LUXLINT)),zricethezav/)gitleaks:v8.30.1@sha256:c00b6bd0aeb3071cbcb79009cb16a60dd9e0a7c60e2be9ab65d25e6bc8abbb7f

# `/repo` is `$(CURDIR)`, this makefile's directory, never `$(PWD)`, the CALLER's shell directory: `make
# -C <repo> gitleaks` run from another repo would scan THAT repo's history with THAT repo's config.
# A WORKTREE's `.git` is a file naming `<main>/.git/worktrees/<name>`, outside the `/repo` mount,
# where git fails in the container and gitleaks logs "not a git repository", scans 0 commits and passes.
# So git's common directory is mounted at its own absolute path, where that pointer leads, and a scan
# that reports no commit scanned
# while the repo has commits is refused, whatever the cause.
# Every `tr` that reads history bytes runs under `LC_ALL=C`, as the `awk` beside it does. BSD/macOS
# `tr` checks its input against the locale and aborts ("Illegal byte sequence") on a non-UTF-8 byte,
# which on a Mac would end the commit-message pass before gitleaks runs. The same holds for every `sed`,
# `sort` and `grep` that reads history bytes: BSD `grep` erroring on a non-UTF-8 author name inside `||
# true` would leave the identity pass empty, and it would PASS having read nothing.
# Every pass reads this checkout's repository, never one a caller's GIT_DIR (or a git hook's) names:
# the variables that point git elsewhere or change what it reads are unset for each pass.
# Every pass reads the commits a push publishes, never a local `git replace` that shows git another
# commit (another identity, message, path or content) in their place.
# The repository's own config cannot change what a pass reads either: each pass, the history scan's
# container included, runs git with these settings as command-line config, which outranks every config
# file. `core.useReplaceRefs=false`: git 2.39 (the git macOS ships) lets a repository's `true` turn
# replace refs back on over GIT_NO_REPLACE_OBJECTS. `i18n.logOutputEncoding=UTF-8`: a repository set to
# UTF-16 or UTF-32 output re-encodes every record git prints, the passes' header lines included, and
# the message and identity passes then read nothing. `core.bigFileThreshold=512m` (git's default): a
# lower one makes git treat every file as binary and print no patch. `diff.relative=false`: a relative
# diff drops every path outside the directory git runs in. `log.follow=false`: the binary pass reads
# one path per `git log`, which `log.follow` turns into following a rename to another file.
# `core.fsmonitor=false`: a repository's `true` (or a hook) has the passes' `git ls-files` and
# `git status` start an fsmonitor daemon, which inherits the gate's open descriptors and outlives
# the gate.
override GITLEAKS_GIT_CONFIG := GIT_CONFIG_COUNT=6 GIT_CONFIG_KEY_0=core.useReplaceRefs GIT_CONFIG_VALUE_0=false GIT_CONFIG_KEY_1=i18n.logOutputEncoding GIT_CONFIG_VALUE_1=UTF-8 GIT_CONFIG_KEY_2=core.bigFileThreshold GIT_CONFIG_VALUE_2=512m GIT_CONFIG_KEY_3=diff.relative GIT_CONFIG_VALUE_3=false GIT_CONFIG_KEY_4=log.follow GIT_CONFIG_VALUE_4=false GIT_CONFIG_KEY_5=core.fsmonitor GIT_CONFIG_VALUE_5=false
override GITLEAKS_HISTORY_ENV := unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE GIT_NAMESPACE GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM; export $(GITLEAKS_GIT_CONFIG);
.PHONY: gitleaks gitleaks-push gitleaks-staged gitleaks-commit-msg
# make's own flags are what MAKEFLAGS holds before ` -- `: a variable's value after it can read like a flag.
# Every container a scan runs is capped at HEAVY_MEMORY from the guard-run block. The scan runs one
# container at a time.
# A makefile without the guard-run block has no caps to read, and its containers run uncapped; one
# that defines `guard_caps` and leaves it empty is refused.
override gitleaks_caps = $(if $(strip $(value guard_caps)),$(guard_caps),$(if $(filter undefined,$(origin guard_caps)),,$(error REFUSING: guard_caps is defined and empty, so every scan container would run uncapped: re-emit luxarch --emit guard-run and do not set guard_caps again)))
override gitleaks_space := $(subst x,,x x)
override gitleaks_flags = $(subst :SP:, ,$(firstword $(subst :CUT:, ,$(subst $(gitleaks_space),:SP:,$(subst $(gitleaks_space)--$(gitleaks_space),:CUT:,x $(MAKEFLAGS))))))
override gitleaks_refusals = $(foreach v,MAKEFLAGS GNUMAKEFLAGS,$(if $(filter command,$(origin $(v))),$(error REFUSING: $(v) is given as a command-line variable, so the scan would run under flags it never saw: pass make's flags as flags)))$(if $(or $(findstring i,$(filter-out -%,$(firstword $(MAKEFLAGS)))),$(findstring t,$(filter-out -%,$(firstword $(MAKEFLAGS))))),$(error REFUSING: make -i or -t would let a finding pass: run the scan without it))$(if $(filter --eval=% -I% --include-dir%,$(gitleaks_flags)),$(error REFUSING: --eval or -I adds makefile text from outside, which could set the identity allowance: run the scan without it))$(if $(strip $(MAKEFILES)),$(error REFUSING: MAKEFILES ($(MAKEFILES)) reads other makefiles before this one: unset it))$(foreach v,SHELL .SHELLFLAGS,$(if $(filter environment% command,$(origin $(v))),$(error REFUSING: $(v) comes from the $(origin $(v)), so the scan would run in another shell)))$(if $(filter environment% command,$(origin MAKEFILE_LIST)),$(error REFUSING: MAKEFILE_LIST comes from the $(origin MAKEFILE_LIST), so the identity pass would read other makefiles: unset it))$(if $(findstring n,$(filter-out -% %=%,$(firstword $(MAKEFLAGS)))),,$(if $(filter command,$(origin CURDIR)),$(error REFUSING: CURDIR is on the command line, so the scan would read another repository's history and report it as this one's: use make -C <dir>)))$(if $(filter 0,$(MAKELEVEL)),$(foreach v,LUXLINT LUXLINT_IMAGE,$(if $(filter environment% command,$(origin $(v))),$(error REFUSING: $(v) comes from the $(origin $(v)), so the caller chose the image that decides this scan: set it in the makefile or Makefile.local))))
override gitleaks_no_waiver = if [ -e "$$D/t/.gitleaksignore" ]; then mv "$$D/t/.gitleaksignore" "$$(mktemp -d "$$D/t/gitleaksignore.XXXXXXXX")/"; fi;
unexport gitleaks_refusals gitleaks_no_waiver gitleaks_flags gitleaks_space gitleaks_caps
# The working-tree pass's make reading (python3 in the luxlint image, no network); what the builds it
# finds send is laid out and copied by the gitleaks-context block, pasted below the gitleaks-objects
# block (`luxarch --emit gitleaks-context`), which also holds the rest of this reader (`gitleaks_asker_py`,
# run after the text below). `builds` asks make which `docker build` / `buildx build`
# each target of each makefile git lists runs, and prints `B <context> <Dockerfile>` for each (`N <dir>
# <Dockerfile>` for a named `--build-context`), repo-relative, and `U <Dockerfile>` for one whose
# context it cannot read (an empty Dockerfile when that cannot be read either), with `R <Dockerfile>
# <makefile>: <target>` naming the recipe it is in (make is asked goal by goal for it), and `S <Dockerfile>` for
# one the image block builds in its commit copy, after the `cd GITLEAKS-COMMIT-SNAPSHOT` its
# `export_tree` prints under this dry run: that build sends only committed bytes, which history holds,
# so it adds no working-tree read (a directory of that name in the checkout is read as a directory).
# The copy is credited only in a recipe make's database places between the image block's or the
# artifact-image block's markers, whose runtime guards keep each block's recipes its own: a
# recipe of the repo's that calls `export_tree` may add a working-tree file to the copy before it
# builds, so there the `cd` is unread. `A <makefile>: <target>` names the artifact-image block's
# artifact build, which this dry run cannot read and the block scans with gitleaks at publish. make never sees the
# repo's makefiles: it reads a mirror in which each is a rewritten copy (the MAKE variable renamed, `+`
# prefixes dropped, so no recipe line runs under `-n`; every file make's MAKEFILE_LIST names, whatever
# its name, and none it reads from outside the mirror) and every other entry links to the checkout,
# with CURDIR pinned to the real directory, as luxarch's own makefile rules read one. It runs as
# `nobody` (where the container lets it drop root), with the checkout read-only and no network. What
# runs is the makefiles' `$(shell ...)`, the same text `make gitleaks` itself has just evaluated. Each
# printed command is split as the shell splits it (`cd <dir>` followed, shell keywords and wrappers such
# as `timeout 900` read past, a command substitution one unreadable word, a docker build it still cannot
# read an unreadable build), and a build's context is its one positional word, each valued flag's value skipped.
# Each goal is asked alone (MAKECMDGOALS is that goal), the default goal with none, a name no rule makes
# where `.DEFAULT` has a recipe; a goal whose dry run fails, or a makefile make generates as it reads
# it, is unread, named. A pattern rule is asked for each name that instances it, each sub-make for its
# goals with its `NAME=value` arguments, inherited variables and the environment make (`$(MAKE)` reads
# as `make GITLEAKS_ENV=<hex>`) and the shell hand it: a `for` variable with each word, another shell
# value as a stand-in and without it (unread where the stand-in reaches a build). Under `.ONESHELL`
# each line is read in every directory the recipe may have moved to; what cannot be asked is unread.
# A build that may run on the legacy builder (DOCKER_BUILDKIT not true by the line, the shell, make
# or the caller; podman) reads the context's `.dockerignore` and each Dockerfile's own.
override define gitleaks_stage_py
import os, sys
mode, w, d = sys.argv[1], os.fsencode(sys.argv[2]), os.fsencode(sys.argv[3])
if mode == "builds":
    import posixpath, re, shlex, subprocess, tempfile
    from concurrent.futures import ThreadPoolExecutor
    wr = os.fsdecode(w)
    base = tempfile.mkdtemp()
    os.chmod(base, 0o755)
    top = os.path.join(base, "r")
    ents = ("GNUmakefile", "makefile", "Makefile")
    def mkfile(n):
        return n in ents or n.startswith("Makefile") or n.endswith(".mk")
    mks, need = set(), {wr}
    with open(os.path.join(d, b"names"), "rb") as h:
        listed = {os.fsdecode(n) for n in h.read().split(b"\0") if n}
    held = set()  # each directory git lists a file under
    for x in listed:
        x = posixpath.dirname(x.rstrip("/"))
        while x and x not in held:
            held.add(x)
            x = posixpath.dirname(x)
    for here, dirs, files in os.walk(wr):
        # a nested repository git lists no file of (a submodule, an agent's worktree) holds no makefile
        # this checkout's make starts from; one a makefile includes is copied on demand
        dirs[:] = [x for x in dirs if x not in (".git", "node_modules", ".venv", "venv", "__pycache__") and not (os.path.lexists(os.path.join(here, x, ".git")) and os.path.relpath(os.path.join(here, x), wr) not in held)]
        for f in files:
            if mkfile(f):
                mks.add(os.path.join(here, f))
                p = here
                while p not in need:
                    need.add(p)
                    p = os.path.dirname(p)
    sub = re.compile(r"\$([({])MAKE([)}])")
    plus = re.compile(r"(?m)^(\t[@\- ]*)\+")
    for real in sorted(need, key=len):
        dst = top + real[len(wr):]
        os.makedirs(dst, exist_ok=True)
        os.chmod(dst, 0o755)
        for e in os.scandir(real):
            out = os.path.join(dst, e.name)
            if e.path in need and e.is_dir(follow_symlinks=False):
                continue
            if e.path in mks and e.is_file(follow_symlinks=False):
                with open(e.path, encoding="utf-8", errors="surrogateescape") as h:
                    t = h.read()
                with open(out, "w", encoding="utf-8", errors="surrogateescape") as h:
                    h.write(plus.sub(r"\1", sub.sub(r"$\1GITLEAKS_SUBMAKE\2", t)))
                os.chmod(out, 0o644)
            else:
                os.symlink(e.path, out)
    def own_copy(q):
        # the mirror path `q` becomes a rewritten copy of the file it stands for, each directory on the
        # way a real mirror directory; False when it is not under the mirror or names no file
        q = os.path.normpath(q)
        if q != top and not q.startswith(top + "/"):
            return False
        at = top
        for part in q[len(top) + 1:].split("/")[:-1]:
            at = os.path.join(at, part)
            if os.path.islink(at):
                real = os.readlink(at)
                if not os.path.isdir(real):
                    return False
                os.unlink(at)
                os.mkdir(at, 0o755)
                for e in os.scandir(real):
                    os.symlink(e.path, os.path.join(at, e.name))
            elif not os.path.isdir(at):
                return False
        if not os.path.islink(q):
            return os.path.isfile(q)
        real = os.readlink(q)
        if not os.path.isfile(real):
            return False
        with open(real, encoding="utf-8", errors="surrogateescape") as h:
            t = h.read()
        os.unlink(q)
        with open(q, "w", encoding="utf-8", errors="surrogateescape") as h:
            h.write(plus.sub(r"\1", sub.sub(r"$\1GITLEAKS_SUBMAKE\2", t)))
        os.chmod(q, 0o644)
        return True
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": "/nonexistent", "LANG": "C.UTF-8",
           "GIT_DIR": os.path.join(wr, ".git"), "GIT_WORK_TREE": wr, "GIT_CONFIG_COUNT": "1",
           "GIT_CONFIG_KEY_0": "safe.directory", "GIT_CONFIG_VALUE_0": "*"}
    vf = set("-t --tag --target -f --file --platform --build-arg --output -o --label --cache-from --cache-to --secret --ssh --progress --builder --iidfile --metadata-file --network --build-context --shm-size --add-host --allow --annotation --attest --sbom --provenance --call --cgroup-parent --ulimit --memory -m --memory-swap --cpu-shares -c --cpu-period --cpu-quota --cpuset-cpus --cpuset-mems --isolation --security-opt --label-file --policy".split())
    gv = set("-H --host --context -c --config -l --log-level --tlscacert --tlscert --tlskey".split())
    runs = set("run exec create start push pull tag rm rmi ps images inspect logs cp kill stop restart network volume login logout save load".split())
    found = set()
    # where an unread build comes from, for the refusal to name: `<makefile>: <target>`, or the
    # makefile alone when make could not be asked about it
    whence = [""]
    def unread(key):
        found.add(("U", key))
        found.add(("R", key, re.sub(r"[\x00-\x1f\x7f]", "?", whence[0])))
    # the image block's commit copy: its builds send only committed bytes
    snap, incopy = "GITLEAKS-COMMIT-SNAPSHOT", "\0copy"
    # Which emitted block each recipe a dry run prints is written in. The dry runs are asked
    # with `--trace`, so before each recipe's lines make names the file, line and target it reads the
    # recipe from (a prerequisite's, a dot-named target's, each its own). Only the lines of a recipe
    # between the image block's or the artifact-image block's markers, which their runtime guards
    # confine to the block, build in the copy as the block writes it; a recipe of the repo's own that
    # calls `export_tree` can add a working-tree file to the copy before it builds, so there the `cd`
    # into the copy is unread, as it is in a block recipe that a target- or pattern-specific value
    # set outside the markers reaches. `artifact` (v2 and later) scans what ARTIFACT_BUILD writes
    # before the image is built.
    emit = [frozenset()]
    marks = (("image", re.compile(r"# luxarch:image-block asset v(\d+) "), "# luxarch:image-block end"),
             ("artifact", re.compile(r"# luxarch:artifact-image asset v(\d+) "), "# luxarch:artifact-image end"))
    traced = re.compile(r"(.+?):(\d+): (?:update target|target) '(.*?)'(?: due to: .*| does not exist\.?)?")
    setat = re.compile(r"# (?:makefile|'override' directive) \(from '(.*)', line (\d+)\)$")
    def emitted_at(cwd, f, n):
        # the blocks line n of makefile f is inside: each block's one marker and one end marker in f
        try:
            with open(os.path.join(cwd, f), encoding="utf-8", errors="surrogateescape") as h:
                lines = h.read().split("\n")
        except OSError:
            return frozenset()
        here = set()
        for kind, start, end in marks:
            s = [(i, int(m.group(1))) for i, x in enumerate(lines, 1) for m in [start.match(x)] if m]
            e = [i for i, x in enumerate(lines, 1) if x.startswith(end)]
            if len(s) == 1 and len(e) == 1 and s[0][0] < n < e[0]:
                here.add(kind if kind == "image" or s[0][1] >= 2 else kind + "-v1")
        return frozenset(here)
    graphs = {}
    def db_graph(db):
        # from make's database: each target's prerequisites and where its recipe is written, and
        # each target- and pattern-specific value with where it is set
        if db not in graphs:
            pre, where, tvals, pvals = {}, {}, [], []
            for blk in db.split("\n# Files\n", 1)[-1].split("\n\n"):
                ls = blk.strip("\n").split("\n")
                m = rule.match(block(blk)[0])
                for t in m.group(1).split() if m else ():
                    pre.setdefault(t, set()).update(w for w in block(blk)[0][m.end():].split(";", 1)[0].split() if w != "|")
                    for x in ls:
                        r = re.match(r"#  recipe to execute \(from '(.*)', line (\d+)\):$", x)
                        if r:
                            where.setdefault(t, set()).add((r.group(1), int(r.group(2))))
                for i, x in enumerate(ls[:-1]):
                    r = setat.match(x)
                    if r and tvar.match(ls[i + 1]):
                        tvals.append((ls[i + 1].split(":", 1)[0].strip(), r.group(1), int(r.group(2))))
            if "\n# Pattern-specific Variable Values\n" in db:
                pat = None
                sect = db.split("\n# Pattern-specific Variable Values\n", 1)[1]
                for x in re.split(r"\n# (?:Directories|Implicit Rules|Files)\n", sect, maxsplit=1)[0].split("\n"):
                    if re.fullmatch(r"\S.* :", x):
                        pat = x[:-2].strip()
                    r = setat.match(x)
                    if r and pat:
                        pvals.append((pat, r.group(1), int(r.group(2))))
            graphs[db] = (pre, where, tvals, pvals)
        return graphs[db]
    def credited(ctx, key):
        # the emitted blocks a recipe the dry run printed (key: the file, line and target `--trace`
        # named) is written in: its target one this dry run reaches from its goals, make's database
        # placing that target's one recipe there, and no target- or pattern-specific value set
        # outside the markers reaching it (its own, or one it inherits from a target that reaches it)
        if ctx is None or key is None:
            return frozenset()
        (db, cwd, goals), (f, n, t) = ctx, key
        pre, where, tvals, pvals = db_graph(db)
        if where.get(t) != {(f, n)}:
            return frozenset()
        def down(g):
            seen, todo = set(), [g]
            while todo:
                x = todo.pop()
                if x not in seen:
                    seen.add(x)
                    todo += pre.get(x, ())
            return seen
        reach = set().union(*(down(g) for g in goals)) if goals else set()
        if t not in reach:
            return frozenset()
        up = {a for a in reach if t in down(a)}
        if any(T in up and not emitted_at(cwd, F, N) for T, F, N in tvals) or any(
                not emitted_at(cwd, F, N) and any(re.fullmatch(re.escape(P).replace("%", ".*", 1), a) for a in up)
                for P, F, N in pvals):
            return frozenset()
        return emitted_at(cwd, f, n)
    def rel_of(p, cwd):
        if p.startswith("/"):
            for pre in (wr, top):
                if p == pre or p.startswith(pre.rstrip("/") + "/"):
                    return posixpath.normpath(p[len(pre):].lstrip("/") or ".")
            return posixpath.normpath(p)
        return posixpath.normpath(posixpath.join(cwd, p))
    def spelled(p):
        # p (relative to the checkout) as its directories spell it. On a case-insensitive mount
        # (Docker Desktop on macOS) `makefile` opens `Makefile`, as make finds it there; the mirror,
        # on the container's case-sensitive filesystem, holds each file under its entry's own name
        out = ""
        for part in p.split("/"):
            if part in ("", ".", ".."):
                out = posixpath.join(out, part) if part else out
                continue
            try:
                names = os.listdir(os.path.join(wr, out))
            except OSError:
                return p
            if part not in names and os.path.lexists(os.path.join(wr, out, part)):
                m = [n for n in names if n.casefold() == part.casefold()]
                part = m[0] if len(m) == 1 else part
            out = posixpath.join(out, part)
        return posixpath.normpath(out) if out else p
    home = os.path.realpath(wr)
    def real(p):
        # a path through a symlink is the file or directory it reaches, which the build reads; one
        # that leaves the checkout is absolute, so the context is refused as outside it
        r = os.path.realpath(os.path.join(home, p))
        return "." if r == home else r[len(home) + 1:] if r.startswith(home + "/") else r
    def bad(x):
        # an expansion, a glob, a placeholder another program fills (xargs' `{}`) or a stand-in
        return any(c in x for c in "$`*?[{\x01") or x == ""
    def build(words, cwd, legacy=False):
        i = 1
        while i < len(words) and words[i].startswith("-"):
            i += 2 if words[i] in gv else 1
        rest = words[i:]
        # buildx always builds with BuildKit; podman is another builder, read as one that may not be
        legacy = posixpath.basename(words[0]) == "podman" or legacy and rest[:1] != ["buildx"]
        if rest[:1] == ["build"]:
            rest = rest[1:]
        elif len(rest) > 1 and rest[0] in ("buildx", "image", "builder") and rest[1] == "build":
            rest = rest[2:]
        elif rest[:1] and rest[0] in runs:
            return None  # a command that builds nothing (`docker run … pnpm build`)
        else:
            return False
        pos, df, named, j = [], None, [], 0
        while j < len(rest):
            a = rest[j]
            if a in ("-f", "--file") and j + 1 < len(rest):
                df, j = rest[j + 1], j + 2
                continue
            if a.startswith("--file="):
                df = a[7:]
            elif a.startswith("-f") and not a.startswith("--") and len(a) > 2:
                df = a[2:].lstrip("=")
            elif a == "--build-context" and j + 1 < len(rest):
                named.append(rest[j + 1])
                j += 2
                continue
            elif a.startswith("--build-context="):
                named.append(a[16:])
            elif a in vf:
                j += 2
                continue
            elif a == "-" or not a.startswith("-"):
                pos.append(a)
            j += 1
        if len(pos) == 1 and ("://" in pos[0] or pos[0].startswith("git@")):
            return True
        spelled = df if df is not None else posixpath.join(pos[0], "Dockerfile") if len(pos) == 1 else ""
        if cwd == incopy:
            found.add(("S", posixpath.normpath(spelled) if spelled else ""))
            return True
        if df == "-":  # a Dockerfile from stdin: which one it is cannot be read
            unread("")
            return True
        if bad(spelled):
            key = ""
        elif cwd is None:
            key = posixpath.normpath(spelled)
        else:
            key = real(rel_of(spelled, cwd))
        if cwd is None or len(pos) != 1 or pos[0] == "-" or bad(pos[0]):
            unread(key)
            return True
        # BuildKit reads `<Dockerfile>.dockerignore` by the name the build spells, a symlink's own
        # name included, so a build's Dockerfile field is that spelling; `key` is the file it reaches
        # the legacy builder reads only the context's `.dockerignore` (docker/cli, cli/command/image/
        # build.go runBuild: `build.ReadDockerignore(contextDir)`), never `<Dockerfile>.dockerignore`:
        # an empty Dockerfile field reads the context under each ignore file either builder may take
        ctx, dfr = real(rel_of(pos[0], cwd)), "" if bad(spelled) or legacy else rel_of(spelled, cwd)
        found.add(("B", ctx, dfr))
        for n in named:
            v = n.split("=", 1)[1] if "=" in n else ""
            if v and "://" not in v and not v.startswith("docker-image:") and not v.startswith("oci-layout:"):
                found.add(("N", "U" if bad(v) else real(rel_of(v, cwd)), key))
                if bad(v):
                    found.add(("R", key, re.sub(r"[\x00-\x1f\x7f]", "?", whence[0])))
        return True
    keywords = {"then", "else", "elif", "do", "if", "while", "until", "{", "!"}
    def fresh():  # a shell: what it sets (None: unset), exports, loops over, and whether that is unknown
        return {"v": {}, "x": set(), "blind": False, "loop": {}}
    shs, curtext, legacy_env = [fresh()], [""], [False]  # its text; DOCKER_BUILDKIT may pick the legacy builder
    wrappers = {"env": {"-u", "-C", "-S", "--chdir", "--unset", "--split-string"}, "exec": {"-a"}, "command": set(), "nohup": set(), "time": set(),
                "sudo": {"-u", "-g", "-C", "-D", "-h", "-p", "-U", "--chdir"}, "nice": {"-n"},
                "xargs": {"-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a"}, "timeout": {"-s", "-k"}}
    def redir(t):
        return bool(t) and set(t) <= set("<>&|") and ("<" in t or ">" in t)
    def ansi_end(s, j):
        # the index of the `'` that closes bash's `$'...'` opened at s[j] (backslash escapes inside)
        j += 2
        while j < len(s) and s[j] != "'":
            j += 2 if s[j] == "\\" else 1
        if j >= len(s):
            raise ValueError("an ANSI-C quote never closes")
        return j
    def flat(s, subs):
        # each command substitution stands in as one word, `$S<n>`, and its body goes to `subs[n]` to be
        # read as a command of its own (a build inside one, `img=$(docker build -q ...)`, is a build), in
        # the directory the segment holding it runs in. A
        # substitution, backtick or quote that never closes raises: the line cannot be read
        if "\x01" in s:
            raise ValueError("the text holds the stand-in's marker")
        out, i, q = [], 0, ""
        while i < len(s):
            c = s[i]
            if q == "'":
                q = "" if c == "'" else q
                out.append(c)
                i += 1
            elif c == "\\" and i + 1 < len(s):
                out.append(s[i:i + 2])
                i += 2
            elif not q and s.startswith("$'", i):
                out.append("$S")
                i = ansi_end(s, i) + 1
            elif s.startswith("$(", i) or c == "`":
                j = i + 1
                if c == "`":
                    while j < len(s) and s[j] != "`":
                        j += 2 if s[j] == "\\" else 1
                    if j >= len(s):
                        raise ValueError("a backtick never closes")
                    # the shell drops one level of backslash from a backtick body before running it
                    subs.append(re.sub(r"\\([`$\\])", r"\1", s[i + 1:j]))
                else:
                    # count the parentheses the shell counts: none inside quotes or after a backslash
                    # (a sed pattern's `\(` or `'(every …'` is text, not a nested command)
                    # each open paren keeps the quote it opened in: a nested `$(` starts unquoted and
                    # its `)` returns to the quote around it; a plain `(` changes no quote
                    j += 1
                    sq, opened = "", [""]
                    while j < len(s) and opened:
                        d = s[j]
                        if sq == "'":
                            sq = "" if d == "'" else sq
                        elif d == "\\":
                            j += 1
                        elif not sq and s.startswith("$'", j):
                            j = ansi_end(s, j)
                        elif s.startswith("$(", j):
                            opened.append(sq)
                            sq = ""
                            j += 1
                        elif d in "'\"":
                            sq = "" if sq == d else (sq or d)
                        elif not sq and d == "(":
                            opened.append(None)
                        elif not sq and d == ")":
                            back = opened.pop()
                            if back is not None:
                                sq = back
                        j += 1
                    if opened:
                        raise ValueError("a command substitution never closes")
                    j -= 1
                    subs.append(s[i + 2:j])
                # numbered, so the body is read in the directory in force where it stands; marked
                # with a control character no recipe holds, so no shell variable reads as one
                out.append(f"\x01S{len(subs) - 1}\x01")
                i = j + 1
            else:
                if c in "'\"":
                    q = "" if q == c else (q or c)
                out.append(c)
                i += 1
        return "".join(out)
    shells = {"sh", "bash", "dash", "zsh", "ksh"}
    def line(text, cwd):
        subs, done = [], set()
        try:
            lx = shlex.shlex(flat(text, subs), posix=True, punctuation_chars=";&|()<>")
            lx.whitespace_split = True
            lx.commenters = ""
            toks = list(lx)
        except ValueError:
            if "build" in text or "bake" in text:
                unread("")
            return None
        stack, seg, cur = [], [], cwd
        def seg_done(seg, cur):
            # each substitution in this segment runs before its command, in the directory in force here
            for t in seg:
                for n in re.findall("\x01S(\\d+)\x01", t):
                    if int(n) >= len(subs):
                        unread("")
                    elif int(n) not in done:
                        done.add(int(n))
                        line(subs[int(n)], cur)
            k, out = 0, []
            while k < len(seg):
                t = seg[k]
                if redir(t):
                    k += 2
                elif t.isdigit() and k + 1 < len(seg) and redir(seg[k + 1]):
                    k += 3
                else:
                    out.append(t)
                    k += 1
            words = list(out)
            here = cur  # the directory this command runs in (a wrapper may change it for it alone)
            pre, blind, st = [], False, shs[0]  # its `NAME=value` prefixes; an environment it cannot know
            while out:
                if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", out[0]):
                    pre.append(tuple(out.pop(0).split("=", 1)))
                elif out[0] in keywords:
                    out.pop(0)
                elif out[0] in wrappers:
                    wrap = out.pop(0)
                    blind = blind or wrap == "sudo"
                    while out and out[0].startswith("-"):
                        flag = out.pop(0)
                        gone = (out[0] if flag in ("-u", "--unset") and out else flag[8:] if flag.startswith("--unset=")
                                else flag[2:] if re.fullmatch(r"-u[^-].*", flag) else None)
                        if wrap == "env" and gone:
                            pre.append((gone, None))  # `env -u NAME`: NAME unset
                        else:  # `env -i`, `-S`: what the command gets is not read
                            blind = blind or wrap == "env" and flag not in ("-0", "--null", "-v", "--debug")
                        if (wrap == "env" and (flag in ("-C", "--chdir") or flag.startswith("--chdir=")
                                               or (flag.startswith("-C") and len(flag) > 2))) or (
                                wrap == "sudo" and (flag in ("-D", "--chdir") or flag.startswith("--chdir="))):
                            here = None  # `env -C dir` runs the command elsewhere: unread
                        if flag in wrappers[wrap] and out:
                            out.pop(0)
                    if wrap == "timeout" and out:
                        out.pop(0)
                else:
                    break
            if not out:  # a shell assignment: a later sub-make gets it where it is exported
                st["v"].update(pre)
                return cur
            if out[0] == "for" and len(out) > 1:  # `for s in a b`: s is each word, read where they are
                st["loop"][out[1]] = out[3:] if out[2:3] == ["in"] and not any(bad(x) for x in out[3:]) else None
                return cur
            if out[0] in ("export", "declare", "typeset", "readonly", "local", "unset"):
                x = out[0] == "export" or any(re.fullmatch(r"-[A-Za-z]*x[A-Za-z]*", a) for a in out[1:])
                for a in out[1:]:
                    n, eq, v = a.partition("=")
                    if a.startswith("-"):
                        st["blind"] = st["blind"] or (out[0] == "export" and "n" in a)
                    elif out[0] == "unset":
                        st["v"][n] = None
                    else:
                        st["v"].update([(n, v)] if eq else [])
                        st["x"].update([n] if x else [])
                return cur
            # `set -a`, or a file sourced into the shell, sets what a later command's environment holds
            if out[0] in (".", "source") and len(out) > 1 or out[0] == "set" and any(re.fullmatch(r"-[A-Za-z]*a[A-Za-z]*", a) or a == "allexport" for a in out[1:]):
                st["blind"] = True
                return cur
            bk = dict(pre).get("DOCKER_BUILDKIT", st["v"].get("DOCKER_BUILDKIT", ""))
            legacy = (bk not in (None, "") and (bad(bk) or bk not in ("1", "t", "T", "TRUE", "true", "True"))) or (
                "DOCKER_BUILDKIT" not in dict(pre) and "DOCKER_BUILDKIT" not in st["v"] and (st["blind"] or legacy_env[0] or "DOCKER_BUILDKIT" in curtext[0]))
            if out[0] == "cd":
                if out[1:] == [snap] and cur not in (None, incopy) and not os.path.lexists(os.path.join(wr, cur, snap)):
                    if emit[0] & {"image", "artifact", "artifact-v1"}:
                        return incopy
                    unread("")  # a copy only an emitted block's recipe is credited with
                    return None
                if cur == incopy and len(out) == 2 and not out[1].startswith("/"):
                    return incopy
                if len(out) == 2 and not bad(out[1]) and cur is not None:
                    return rel_of(out[1], cur)
                return None
            if out[0] == "pushd":  # a cd that popd undoes; after popd the directory is unknown
                if len(out) == 2 and not bad(out[1]) and cur not in (None, incopy):
                    return rel_of(out[1], cur)
                return None
            if out[0] == "popd":
                return None
            # a command string handed to a shell (`sh -c '...'`) or to eval is read as a command
            if posixpath.basename(out[0]) in shells:
                flag = next((i for i, x in enumerate(out[1:], 1) if re.fullmatch(r"-[A-Za-z]*c[A-Za-z]*", x)), None)
                if flag is not None and flag + 1 < len(out):
                    line(out[flag + 1], here)
                    return cur
            if out[0] == "eval" and len(out) > 1:
                said = " ".join(out[1:])
                line(said, here)
                # a cd that eval runs moves this shell: where it lands is not read
                return None if re.search(r"(?:^|[\s;&|(])(?:cd|pushd|popd)\b", said) else cur
            # a sub-make of another makefile or directory is asked for its own builds below
            if posixpath.basename(out[0]) in ("make", "gmake"):
                submake(out[1:], here, pre, st, blind or st["blind"])
                return cur
            # `find ... -execdir docker build ...` builds in each found file's directory: unread
            if posixpath.basename(out[0]) == "find" and "-execdir" in out and "build" in words:
                unread("")
                return cur
            # a command handed to a wrapper this does not know (a shell function: `bg docker build …`)
            # is read from its docker word on; a build it does not read (`compose build`, `buildx bake`,
            # whose contexts its own file names) is unread
            at = next((i for i, x in enumerate(out) if posixpath.basename(x) in ("docker", "podman")), None)
            read = build(out[at:], here, legacy) if at is not None else False
            if read is False and ("build" in words or "bake" in words) and any(posixpath.basename(x) in ("docker", "podman") for x in words):
                unread("")
            return cur
        # a function runs its body where it is called, which this reading does not follow: a line
        # that defines one whose own body names a build is unread (a wrapper such as `bg() { "$@" & }`
        # names none, and the build it is handed is read at its call)
        for m in re.finditer(r"(?:^|[\s;&|(])(?:function\s+[A-Za-z_][\w-]*|[A-Za-z_][\w-]*\s*\(\s*\))\s*\{", text):
            k, depth = m.end(), 1
            while k < len(text) and depth:
                depth += {"{": 1, "}": -1}.get(text[k], 0)
                k += 1
            if re.search(r"(?:^|[\s;&|({`])(?:\S*/)?(?:docker|podman)\s(?:(?![;&|]).)*?(?<=\s)(?:buildx\s+|image\s+|builder\s+)?build(?=[\s;&|)}]|$)", text[m.end():k]):
                unread("")
                return None
        split = []
        for t in toks:
            if set(t) <= set(";&|()") and t:
                split += re.findall(r"&&|\|\||\|&|;;|[;&|()]", t)
            else:
                split.append(t)
        in_case = 0
        for t in split + [";"]:
            if t == "case" and not seg:
                in_case += 1
                seg.append(t)
            elif t == "esac" and not seg and in_case:
                in_case -= 1
            elif t == ")" and in_case:
                seg = []  # a case pattern ends here: no subshell closes
            elif t in ("&&", "||", ";", "|", "&", "|&", ";;"):
                cur = seg_done(seg, cur)
                seg = []
            elif t == "(":
                cur = seg_done(seg, cur)
                seg = []
                stack.append(cur)
            elif t == ")":
                seg_done(seg, cur)
                seg = []
                cur = stack.pop() if stack else cur
            else:
                seg.append(t)
        return cur  # the directory the shell is in after this line (None: unknown)
    def commands(out, cwd, one=False):
        # under .ONESHELL a recipe is one shell, and a dry run does not show where one recipe ends
        # and the next begins: each line is read in every directory it may run in, the recipe's
        # own (a new recipe) and each one the lines before it may have moved to
        buf, curs = "", {cwd}
        shs[0], curtext[0] = fresh(), ""
        def read(text):
            nonlocal curs
            if not one:  # each line is a shell of its own: what it sets ends with it
                shs[0], curtext[0] = fresh(), ""
            curtext[0] += "\n" + text
            got = {line(text, c) for c in sorted(curs, key=str)}
            curs = got | {cwd} if one else {cwd}
        for raw in out.splitlines():
            if not buf and raw.lstrip().startswith("#"):
                continue  # a comment: the shell ends it at this newline, a trailing `\` included
            if raw.endswith("\\"):
                buf += raw[:-1] + " "
                continue
            read(buf + raw)
            buf = ""
        if buf:
            read(buf)
    def oneshell(db):
        return re.search(r"(?m)^\.ONESHELL:", db.split("\n# Files\n", 1)[-1]) is not None
    # each `make -f <file>` / `make -C <dir>` a recipe runs: (directory, makefiles, goals, recipe)
    submakes, made_subs = [], set()
    mflags = set("-I -j -l -o -W --include-dir --jobs --load-average --old-file --assume-old --new-file --assume-new --what-if".split())
    # the make whose dry run is being read: its directory, makefiles, command-line variables and
    # environment, and the environment it exports to every recipe (asked once, for a line that
    # spells `make` itself rather than `$(MAKE)`)
    parent, genv = [None], {}
    skipenv = {"MAKEFLAGS", "MFLAGS", "GNUMAKEFLAGS", "MAKELEVEL", "MAKEOVERRIDES", "MAKE_TERMOUT", "MAKE_TERMERR",
               "MAKE_RESTARTS", "GITLEAKS_SUBMAKE", "GITLEAKS_ENV", "CURDIR"}
    def global_env(p):
        key = (p["cwd"], p["args"], tuple(sorted(p["env"].items())), tuple(p["cvars"].values()))
        if key not in genv:
            genv[key] = None
            try:
                q = run(["-n", "--no-print-directory", *p["hold"], *p["args"], "--eval=__gitleaks_env__: ; @: $(GITLEAKS_SUBMAKE)",
                         "__gitleaks_env__"], p["cwd"], p["rel"], p["env"], tuple(p["cvars"].values()))
                m = re.search(r"GITLEAKS_ENV=([0-9a-f]*)", q.stdout) if q.returncode == 0 else None
                if m:
                    genv[key] = dict(x.split("=", 1) for x in bytes.fromhex(m.group(1)).decode("utf-8", "surrogateescape").split("\0") if "=" in x)
                    genv[key]["MAKEFLAGS"] = re.sub(r"--eval=__gitleaks_env__:.*?GITLEAKS_SUBMAKE\)", "", genv[key].get("MAKEFLAGS", ""))
            except (OSError, ValueError):
                pass
        return genv[key]
    def submake(args, here, pre=(), st=None, blind=False):
        st = st or fresh()
        # a make that runs no recipe (`-q`, `-p`, `-n`) builds nothing, and nor does one whose every
        # goal an `--eval` defines with a recipe naming no docker, podman, make or $(shell)
        if any(a in ("--question", "--print-data-base", "--just-print", "--dry-run", "--recon")
               or (re.fullmatch(r"-[A-Za-z]+", a) and set(a[1:]) & set("pqn")) for a in args):
            return
        evals = [a[7:] for a in args if a.startswith("--eval=")]
        aims, i = [], 0
        while i < len(args):
            a = args[i]
            i += 2 if a in ("-f", "--file", "--makefile", "-C", "--directory", "-I") or a in mflags else 1
            if not a.startswith("-") and "=" not in a:
                aims.append(a)
        if evals and aims and not re.search(r"docker|podman|\bg?make\b|\$[({]shell", " ".join(evals)) and all(
                any(e.split(":", 1)[0].split() and g in e.split(":", 1)[0].split() for e in evals) for g in aims):
            return
        # the artifact-image block's artifact build in the copy: what it writes into
        # ARTIFACT_OUT cannot be read ahead of the run, and the block scans all of it with
        # gitleaks before it builds the image, so it is named as scanned at publish
        if here == incopy and "artifact" in emit[0]:
            found.add(("A", re.sub(r"[\x00-\x1f\x7f]", "?", whence[0])))
            return
        if blind:  # `env -i`, sudo, `set -a`, a sourced file: its environment is unknown
            unread("")
            return
        # its directory and makefiles (each `-f` read from the last `-C`), goals, command-line variables
        # (inherited ones too), reading flags, and the environment make, the shell and the line give it
        p = parent[0]
        base, raw, goals, cv, fl, unk, blob, i = here, [], [], dict(p["cvars"]), [], set(), None, 0
        while i < len(args):
            a, v = args[i], None
            if a.startswith("GITLEAKS_ENV="):
                blob, i = a[13:], i + 1
                continue
            if a in ("-f", "--file", "--makefile", "-C", "--directory", "-I", "--include-dir"):
                v, i = (args[i + 1] if i + 1 < len(args) else ""), i + 2
            elif a.startswith(("--file=", "--makefile=", "--directory=", "--include-dir=")):
                a, v, i = a.split("=", 1)[0], a.split("=", 1)[1], i + 1
            elif re.match(r"-[fCI].", a):
                a, v, i = a[:2], a[2:].lstrip("="), i + 1
            elif a in mflags:
                i += 2
                continue
            else:
                m = re.match(r"(?:override\s+)?([^\s=:+?!$]+)\s*(?:::?=|:::=|\+=|\?=|!=|=)", a)
                if m:
                    cv[m.group(1)] = a
                    unk.update([m.group(1)] if bad(a[m.end():]) else [])
                elif a.startswith("--eval=") or a in ("-e", "--environment-overrides", "-r", "-R", "--no-builtin-rules", "--no-builtin-variables"):
                    fl.append(a)
                elif re.fullmatch(r"-[A-Za-z]+", a):
                    fl += ["-" + c for c in a[1:] if c in "erR"]
                elif not a.startswith("-"):
                    goals.append(a)
                i += 1
                continue
            if base is None or base == incopy or bad(v) or v.startswith("~"):
                unread("")
                return
            if a in ("-C", "--directory"):
                base = spelled(rel_of(v, base))
            elif a in ("-f", "--file", "--makefile"):
                raw.append(v)
            else:
                fl += ["-I", v]
        if base is None:
            unread("")
            return
        files = tuple(spelled(rel_of(f, base)) for f in raw) or tuple(spelled(rel_of(n, base)) for n in ents if os.path.lexists(os.path.join(wr, base, n)))[:1]
        g0 = global_env(p)
        got = g0 if blob is None else None
        if blob is not None:
            try:
                got = dict(x.split("=", 1) for x in bytes.fromhex(blob).decode("utf-8", "surrogateescape").split("\0") if "=" in x)
            except ValueError:
                got = None
        if got is None or g0 is None:
            unread("")
            return
        mf = got.get("MAKEFLAGS", "").split(" -- ")[0].split()
        if any(x.startswith(("--eval", "-I", "--include-dir")) for x in mf):
            unread("")
            return
        fl += ["-" + c for c in (mf[0] if mf and not mf[0].startswith("-") else "") if c in "erR"]
        envx = {k: v for k, v in got.items() if env.get(k) != v and k not in skipenv}
        over = bool(pre) or len(cv) > len(p["cvars"]) or any(cv[k] != p["cvars"].get(k) for k in cv) or any(
            got.get(k) != g0.get(k) for k in set(got) | set(g0) if k not in skipenv)
        for n, v in list(st["v"].items()) + list(pre):
            if n in st["x"] or n in envx or (n, v) in pre:
                over = True
                if v is None:
                    envx.pop(n, None)
                else:
                    envx[n] = v
                    unk.update([n] if bad(v) else [])
        # a stand-in this sub-make inherits stays one; a parent asked with values of its own is not
        # the makefile asked on its own
        unk |= {n for n, c in cv.items() if sentinel in c} | {k for k, v in envx.items() if sentinel in v}
        over = over or bool(p["cvars"]) or bool(p["env"])
        same = base == p["rel"] and files == p["files"]
        if same and not over and (len(goals) < 2 or any(bad(g) for g in goals)):
            return  # each goal of this makefile is asked on its own already
        if any(bad(g) for g in goals) or not files:
            unread("")
            return
        # a value that is a `for` loop's variable (`SUITE="$s"`) is asked with each word it takes
        def words(v):
            m = re.fullmatch(r"\$\{?([A-Za-z_]\w*)\}?", v or "")
            return st["loop"].get(m.group(1)) if m else None
        each = {n: words(c.split("=", 1)[1]) for n, c in cv.items() if n in unk} | {n: words(v) for n, v in envx.items() if n in unk}
        each = {n: w for n, w in each.items() if w}
        combos = [{}]
        for n, ws in each.items():
            combos = [dict(c, **{n: w}) for c in combos for w in ws]
        if len(combos) > 64:
            unread("")
            return
        for c in combos:
            cv1 = {n: (re.match(r"[^=]*=", x).group(0) + c[n] if n in c else x) for n, x in cv.items()}
            ev1 = {n: (c[n] if n in c else v) for n, v in envx.items()}
            submakes.append((base, files, tuple(goals), tuple(sorted(cv1.items())), tuple(sorted(ev1.items())), tuple(fl), tuple(sorted(unk - set(c))), whence[0]))
    mine = ("gitleaks", "gitleaks-staged", "gitleaks-commit-msg")
    rule = re.compile(r"^([^\s#=:][^#=]*?):{1,2}(?!=)")
    tvar = re.compile(r"[^\t#][^:]*: (?:override |export )?[^\s=:#]+ (?::{1,3}|\+|\?|!)?= ")
    def block(blk):
        # one rule in make's database: its head, whether it has a recipe, and the recipe as make
        # prints it, every line after `#  recipe to execute` to the blank line ending the rule (a
        # continuation as written, any .RECIPEPREFIX); None where a `\` runs it into that blank line
        ls = blk.strip("\n").split("\n")
        k = next((i for i, x in enumerate(ls) if x.startswith("#  recipe to execute")), len(ls))
        head = next((x for x in ls[:k] if x and not x.startswith(("#", ".RECIPEPREFIX = ")) and not tvar.match(x)), "")
        rec = ls[k + 1:]
        return head, k < len(ls), None if rec and rec[-1].endswith("\\") else "\n".join(rec)
    def goals_of(db, mk, extra=()):
        # every target the makefiles define, and each name a rule, a prerequisite or a sub-make's
        # goals give that a pattern rule matches (`image-%` runs as `image-backend`); a pattern
        # rule whose recipe runs docker or make and that no name instances is unread
        files = db.split("\n# Files\n", 1)[1]
        files = re.split(r"\n# (?:files hash-table stats|VPATH Search Paths)", files)[0]
        goals, named, prev = [], set(extra), ""
        for ln in files.splitlines():
            m = rule.match(ln)
            if m:
                named.update(m.group(1).split() + [w for w in ln[m.end():].split() if w != "|"])
                g = m.group(1).strip()
                if prev != "# Not a target:" and not g.startswith(".") and "%" not in g and g not in mine and g not in goals:
                    goals.append(g)
            prev = ln
        imp = db.split("\n# Implicit Rules\n", 1)[1].split("\n# Files\n", 1)[0] if "\n# Implicit Rules\n" in db else ""
        for blk in imp.split("\n\n"):
            head, _has, rec = block(blk)
            if ":" not in head:
                continue
            pats = [p for p in head.split(":", 1)[0].split() if "%" in p]
            hit = [w for w in sorted(named) for p in pats if len(w) >= len(p) and w.startswith(p.split("%", 1)[0])
                   and w.endswith(p.split("%", 1)[1]) and not w.startswith(".") and w not in mine]
            goals += [w for w in hit if w not in goals]
            if not hit and (rec is None or re.search(r"docker|podman|GITLEAKS_SUBMAKE|\bg?make\b", rec)):
                was, whence[0] = whence[0], mk + ": " + head.split(":", 1)[0].strip()
                unread("")
                whence[0] = was
        return goals
endef
unexport gitleaks_stage_py
# Every object a push publishes, read raw: each commit on a branch, a tag or HEAD, and every annotated
# tag object, the tags a tag points at included (a tag of a tag shows `for-each-ref` only its outer
# tagger and message). The identity and message passes both read this list. `$$X` names the list file
# and `$$N` the run's nonce; each git call writes a file, so a failing one stops the pass (`set -e`).
override gitleaks_objects = git rev-list --branches --tags --glob='refs/notes/*' HEAD > "$$X"; \
  git for-each-ref refs/heads refs/tags refs/notes --format='%(objecttype) %(objectname)' > "$$X.r"; \
  LC_ALL=C sed -n 's/^tag //p' "$$X.r" > "$$X.n"; LC_ALL=C sort -u "$$X.n" > "$$X.t"; \
  while [ -s "$$X.t" ]; do cat "$$X.t" >> "$$X"; \
    git cat-file --batch="$$N %(objectname) %(objecttype)" < "$$X.t" > "$$X.r"; LC_ALL=C tr -d '\000' < "$$X.r" > "$$X.c"; \
    LC_ALL=C awk -v n="$$N" -v mode=nested "$$GITLEAKS_OBJECTS_AWK" "$$X.c" > "$$X.n"; LC_ALL=C sort -u "$$X.n" > "$$X.t"; \
  done; \
  git cat-file --batch="$$N %(objectname) %(objecttype)" < "$$X" > "$$X.r"; LC_ALL=C tr -d '\000' < "$$X.r" > "$$X.c";
# `gitleaks-push` reads the range its first recipe line wrote, in a directory of the git dir
# named for the make process that runs the recipe (each line's shell has it as its parent), so every
# pass of one run reads the same range and two runs never share one.
override gitleaks_push_dir = P="$$(git rev-parse --absolute-git-dir)/luxarch-gitleaks-push.$$PPID";
override gitleaks_push_load = $(gitleaks_push_dir) [ -f "$$P/tips" ] || { echo "REFUSING: no pushed range was read (the first step of gitleaks-push writes it), so nothing says what this push publishes."; exit 1; }; T=$$(cat "$$P/tips"); [ -n "$$T" ] || exit 0; RV=$$(echo $$T --not $$(cat "$$P/not"));
# The objects one push publishes, read raw: each pushed commit and each pushed tag object (the tags a
# tag points at included), walked as `gitleaks_objects` walks the whole history's.
override gitleaks_push_objects = git rev-list $$RV > "$$X"; cat "$$P/tags" > "$$X.r"; \
  LC_ALL=C sed -n 's/^tag //p' "$$X.r" > "$$X.n"; LC_ALL=C sort -u "$$X.n" > "$$X.t"; \
  while [ -s "$$X.t" ]; do cat "$$X.t" >> "$$X"; \
    git cat-file --batch="$$N %(objectname) %(objecttype)" < "$$X.t" > "$$X.r"; LC_ALL=C tr -d '\000' < "$$X.r" > "$$X.c"; \
    LC_ALL=C awk -v n="$$N" -v mode=nested "$$GITLEAKS_OBJECTS_AWK" "$$X.c" > "$$X.n"; LC_ALL=C sort -u "$$X.n" > "$$X.t"; \
  done; \
  git cat-file --batch="$$N %(objectname) %(objecttype)" < "$$X" > "$$X.r"; LC_ALL=C tr -d '\000' < "$$X.r" > "$$X.c";
unexport gitleaks_push_dir gitleaks_push_load gitleaks_push_objects

# The object reader every identity, message and push pass runs (`$$GITLEAKS_OBJECTS_AWK`) is the
# gitleaks-objects block, pasted directly below this one (`luxarch --emit gitleaks-objects`).
unexport gitleaks_objects
gitleaks: override export GITLEAKS_OBJECTS_AWK = $(or $(value gitleaks_objects_awk),$(error REFUSING: the gitleaks-objects block is missing, so no commit identity or tag message could be read: run `luxarch --emit gitleaks-objects` and paste it directly below the gitleaks block))
gitleaks: override export GIT_NO_REPLACE_OBJECTS := 1
# A scan's shell starts with no startup file: bash sources BASH_ENV before every recipe line.
gitleaks gitleaks-push gitleaks-staged gitleaks-commit-msg: override export BASH_ENV :=
gitleaks gitleaks-push gitleaks-staged gitleaks-commit-msg: override export ENV :=
override define gitleaks_nl


endef
gitleaks: override export GITLEAKS_STAGE_PY = $(value gitleaks_stage_py)$(gitleaks_nl)$(value gitleaks_asker_py)
gitleaks: override export GITLEAKS_CONTEXT_PY = $(or $(value gitleaks_context_py),$(error REFUSING: the gitleaks-context block is missing, so what an image build sends could not be staged: run `luxarch --emit gitleaks-context` and paste it directly below the gitleaks-objects block))
gitleaks: ## secret scan over FULL HISTORY, what an image build sends, + the commit-identity pass (the hooks cover commit/push)
	+@$(gitleaks_refusals)true
	@# A caller cannot change what this scan reads or how its failures count: make's -i and -t, in any
	@# spelling, makefile text from --eval, -I or MAKEFILES (each could set the identity allowance), a
	@# SHELL or .SHELLFLAGS from outside, a CURDIR on the command line, and at the top level a LUXLINT or
	@# LUXLINT_IMAGE from outside (`GITLEAKS_IMAGE` cannot be set at all) are refused before any pass runs,
	@# on the first line, a `+` line: make runs it under -t too, and under .ONESHELL the first line's
	@# prefix is the recipe's. Under `make check`, a variable that reached the environment of a leg
	@# is not told apart from the makefile's own, since a bare `export` in it looks the same, and a
	@# MAKELEVEL from outside looks like a leg. `-o` and `-n` from outside never reach a recipe (the
	@# emitted git hooks clear make's flags), and an untracked Makefile.local can say `.IGNORE`.
	@# A shallow clone and a graft file each make git (and so every pass) read part of the history,
	@# and the scanned-nothing check below agrees with them: both are refused before any pass. A
	@# merge commit's own changes are read against its first parent (`--diff-merges=first-parent`), in
	@# this scan and the binary and path passes: git shows a merge no diff by default, so a secret
	@# only a merge added passed every pass. A partial clone (blobs fetched on demand, which the scan
	@# container cannot do) is refused like a shallow one, and so is a scan whose git log failed partway
	@# (gitleaks reports `ERR` and still exits 0). Every log reads the root commit (`--root`), without
	@# the repository's textconv drivers or display settings, which could hide a file or the output.
	@# The scan reads the repository's git directory, never the checkout: gitleaks runs in an empty
	@# directory with `GIT_DIR` naming that git directory and that empty directory as the work tree, so
	@# no `core.worktree` the repository sets (a submodule's points outside the mounts) and no
	@# `.gitattributes` in the checkout applies. gitleaks reads a `.gitleaksignore` from the
	@# directory it scans and from its ignore path, and both are that empty directory, so no file in the
	@# checkout (tracked, untracked or excluded) waives a finding. A leak that reached history is
	@# removed from it, never waived.
	@# gitleaks counts only commits that add a text line (as it reads them: first-parent, renames, no textconv);
	@# with none there is nothing to read and the scan passes, saying so. Binary files are the binary pass's.
	@set -e; $(GITLEAKS_HISTORY_ENV) C=$$(mktemp); O=$$(mktemp); E=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$O" "$$E"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	[ "$$(git rev-parse --is-shallow-repository)" = false ] || { echo "REFUSING: this clone is shallow, so the scan would read only part of the published history: run git fetch --unshallow first."; exit 1; }; \
	if [ -n "$$(git config --get extensions.partialClone)" ] || git config --type=bool --get-regexp '^remote\..*\.promisor$$' | grep -q ' true$$'; then \
	  echo "REFUSING: this is a partial clone, so the scan cannot read the blobs it lacks: clone the repository in full first."; exit 1; fi; \
	gf=$$(git rev-parse --path-format=absolute --git-path info/grafts); [ ! -e "$$gf" ] || { echo "REFUSING: $$gf rewrites history's parents, so the scan would skip the commits it hides: remove it (git replace --convert-graft-file) first."; exit 1; }; \
	G=$$(git -C '$(subst ','\'',$(CURDIR))' rev-parse --path-format=absolute --git-common-dir); \
	A=$$(git -C '$(subst ','\'',$(CURDIR))' rev-parse --absolute-git-dir); \
	n=$$(git -C '$(subst ','\'',$(CURDIR))' rev-list --count --all); \
	a=$$(git -C "$$E" --git-dir="$$A" --work-tree="$$E" -c color.ui=never log --all --full-history --format=tformat:C --numstat --root \
	  --diff-merges=first-parent --no-ext-diff --no-textconv > "$$O" && LC_ALL=C awk '$$0 == "C" { c = 0; next } !c && $$1 ~ /^[0-9]+$$/ && $$1 > 0 { c = 1; k++ } END { print k + 0 }' "$$O"); \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	rc=0; docker run --rm $(gitleaks_caps) -e GIT_NO_REPLACE_OBJECTS=1 $(foreach kv,$(GITLEAKS_GIT_CONFIG),-e $(kv)) -e GIT_DIR="$$A" -e GIT_WORK_TREE=/scan -v "$$G":"$$G":ro -v "$$C":/gl.toml:ro -v "$$E":/scan:ro -w /scan \
	  $(GITLEAKS_IMAGE) git /scan -c /gl.toml --redact -v --ignore-gitleaks-allow --gitleaks-ignore-path /scan \
	  --log-opts='--all --full-history --root --diff-merges=first-parent --no-textconv --no-ext-diff --no-color --pretty=medium --date=default --no-abbrev-commit' > "$$O" 2>&1 || rc=$$?; \
	cat "$$O"; [ "$$rc" -eq 0 ] || exit "$$rc"; \
	if LC_ALL=C grep -Eq 'stderr is not empty|ERR[^A-Za-z]*\[git\]' "$$O"; then \
	  echo "REFUSING: git failed partway through the history scan (ERR above), so what it had not read yet was never scanned."; exit 1; \
	fi; \
	if [ "$$a" -gt 0 ] && ! grep -Eq '(^|[^0-9])[1-9][0-9]* commits scanned' "$$O"; then \
	  echo "REFUSING: gitleaks scanned no commit of a history holding $$n ($$a adding a line): the history scan read nothing (above)."; exit 1; \
	fi; \
	[ "$$n" -eq 0 ] || [ "$$a" -gt 0 ] || echo "gitleaks: the $$n commit(s) of this history add no line: nothing to scan (a deletion or an empty commit publishes no content)"
	@# What `gitleaks git` never reads. It scans git's PATCHES, and git prints no patch for a file it
	@# treats as binary: a NUL byte, UTF-16 (a `Localizable.strings`), or a `binary` / `-diff` attribute.
	@# A token in any of them would reach the remote with "no leaks found". So every path git ever showed as
	@# binary is re-read as text, each added line as written (without the diff's `+`), and scanned by path
	@# (the config's path allowlists hold). In a file holding NUL bytes, NULs are deleted (UTF-16 reads as
	@# text), and each line that held one is added again with each run of NULs as one line break and no
	@# empty line kept (a NUL-separated table keeps each entry's edges, at near its text's size). NULs are taken
	@# out before sed reads a line: busybox sed cuts a line there.
	@# Which paths are binary is read from an empty work tree, run there, as the history scan reads
	@# them, so a `.gitattributes` in the checkout (committed or not) calls no file text here that the
	@# scan saw no patch for.
	@set -e; $(GITLEAKS_HISTORY_ENV) C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir "$$D/t" "$$D/none"; \
	git log --branches --tags HEAD --format= --name-only -z --root --diff-merges=first-parent > "$$D/names"; \
	nl=$$(LC_ALL=C tr -cd '\n' < "$$D/names" | wc -c); \
	[ "$$nl" -eq 0 ] || { echo "REFUSING: a path in history holds a newline, which this scan cannot name: rename it."; exit 1; }; \
	A=$$(git -C '$(subst ','\'',$(CURDIR))' rev-parse --absolute-git-dir); \
	git -C "$$D/none" --git-dir="$$A" --work-tree="$$D/none" -c color.ui=never log --branches --tags HEAD --format= --numstat -z --no-renames --root \
	  --diff-merges=first-parent --no-ext-diff --no-textconv > "$$D/numstat"; \
	T=$$(printf '\t'); LC_ALL=C tr '\000' '\n' < "$$D/numstat" | LC_ALL=C sed -n "s/^-$$T-$$T//p" \
	  | LC_ALL=C sort -u > "$$D/binary"; \
	if [ -s "$$D/binary" ]; then \
	  while IFS= read -r f; do \
	    mkdir -p "$$D/t/$$(dirname "$$f")"; \
	    git -c color.ui=never -c diff.noprefix=false --literal-pathspecs log --branches --tags HEAD \
	      --format= -p --text --no-color --src-prefix=a/ --dst-prefix=b/ --root --diff-merges=first-parent \
	      --no-ext-diff --no-textconv -- "$$f" > "$$D/p"; \
	    { LC_ALL=C tr -d '\000' < "$$D/p" | LC_ALL=C sed -n 's/^+//p'; [ "$$(LC_ALL=C tr -cd '\000' < "$$D/p" | wc -c)" -eq 0 ] \
	      || LC_ALL=C tr -s '\000' '\001' < "$$D/p" | LC_ALL=C sed -n 's/^+//p' | LC_ALL=C grep -a "$$(printf '\001')" \
	      | LC_ALL=C tr '\001' '\n' | LC_ALL=C sed '/^$$/d'; } > "$$D/t/$$f"; \
	  done < "$$D/binary"; \
	  $(gitleaks_no_waiver) \
	  docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	    $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	    --gitleaks-ignore-path /none; \
	fi
	@# Every commit and annotated-tag MESSAGE, scanned as a file with the same config (credential
	@# rules and the denylist). One `git log` and one `for-each-ref`, split on a header line carrying a
	@# per-run nonce, so a message cannot forge a header and steer its own lines out of the scan.
	@set -e; $(GITLEAKS_HISTORY_ENV) C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	N=$$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [ $${#N} -eq 32 ]; \
	mkdir -p "$$D/t/commit-message" "$$D/t/tag-message" "$$D/t/mergetag-message" "$$D/none"; \
	git log --branches --tags HEAD --format="$$N commit-message/%H%n%B" > "$$D/raw"; \
	X="$$D/objs"; $(gitleaks_objects) LC_ALL=C awk -v n="$$N" -v mode=msg "$$GITLEAKS_OBJECTS_AWK" "$$X.c" >> "$$D/raw"; \
	LC_ALL=C tr -d '\000' < "$$D/raw" > "$$D/msgs"; \
	LC_ALL=C awk -v n="$$N" -v d="$$D/t" \
	  '$$1 == n && NF == 2 { if (f != "") close(f); f = d "/" $$2; printf "" > f; next } \
	   f != "" { print > f }' "$$D/msgs"; \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none || { \
	  echo "REFUSING: a commit or tag MESSAGE carries a finding (the File above names it:"; \
	  echo "  commit-message/<sha>, tag-message/<object> or mergetag-message/<commit>-<n>). A message is"; \
	  echo "  published with its commit"; \
	  echo "  forever. Reword it (git rebase -i, or git filter-repo --message-callback for older"; \
	  echo "  history), re-run, and ask the OWNER to approve the force-push. Never force-push unapproved."; \
	  exit 1; }
	@# What a push publishes besides content and messages: every file PATH in history and every
	@# branch and tag NAME. A path is not a patch line, so `gitleaks git` reads none, and a file or
	@# a branch named for an internal host would pass every gate into a public remote.
	@set -e; $(GITLEAKS_HISTORY_ENV) C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir -p "$$D/t" "$$D/none"; \
	git -c core.quotePath=false -c color.ui=never log --branches --tags HEAD --format= --name-only \
	  --root --diff-merges=first-parent > "$$D/names"; LC_ALL=C sort -u < "$$D/names" > "$$D/t/paths"; \
	git for-each-ref --format='%(refname:short)' refs/heads refs/tags > "$$D/t/ref-names"; \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none || { \
	  echo "REFUSING: a file PATH or a branch/tag NAME carries a finding (File: paths or ref-names above)."; \
	  echo "  A name is published with the history it is in. Rename it (git mv; git branch -m; for older"; \
	  echo "  history git filter-repo --path-rename), re-run, and ask the OWNER to approve the force-push."; \
	  exit 1; }
	@# What an image build SENDS. The passes above read history, and a file git does not hold (one
	@# that is untracked, or gitignored and not dockerignored) still reaches the builder, where `COPY . .`
	@# puts it in the image. History holds every tracked file as HEAD has it, so what is left to read is
	@# each file git lists as untracked (gitignored included), changed against HEAD, marked
	@# assume-unchanged or skip-worktree, under a clean/smudge `filter` attribute (git-crypt, LFS: HEAD
	@# holds the cleaned bytes, the build sends the checkout's), or inside a submodule or a nested
	@# repository. BuildKit decides
	@# which of those each build sends, by its own ignore matcher: the paths are laid out as links and
	@# built as the context (`FROM scratch`, `COPY . /`, exported with `--output type=local`) under the
	@# ignore file BuildKit reads for that build, `<Dockerfile>.dockerignore` beside its Dockerfile, else
	@# the context's `.dockerignore`. Only what some build would send is laid out. git names an
	@# untracked directory once (`dir/`) and each build's ignore file is read first, so a tree every build
	@# leaves out (agents' worktrees under `.claude/worktrees/`, dockerignored) is never listed or walked;
	@# BuildKit still judges each path that is laid out. The builds are the ones the image block declares
	@# (`gitleaks_declared`, gitleaks-context block), and each other Dockerfile git holds or would add (`Dockerfile`,
	@# `Dockerfile.*`, `*.Dockerfile`, `*.dockerfile`, `Containerfile`, `*.Containerfile`; tracked, or
	@# untracked and not gitignored) at each context a makefile recipe builds it from, as make prints
	@# the recipe (`gitleaks_stage_py`'s `builds`): a recipe building `-f apps/b/Dockerfile.lint` from `.`
	@# has it read at the root, under the root's ignore file. Every recipe that builds it is read, so several
	@# contexts are each judged. One no recipe builds is read at its own directory, the context a build
	@# of that directory gives it. One a recipe builds from a context it cannot read (a shell variable,
	@# a `cd` to one, stdin), or a build command it cannot read at all, is read at its own directory and
	@# at the checkout root, beside the contexts it can. Every context a recipe spells is read,
	@# whatever Dockerfile it names (a path through a symlink is the file it reaches; one it cannot
	@# name is read under the context's ignore file and under each `<Dockerfile>.dockerignore` here,
	@# either of which that build may read). A Dockerfile the image block declares is read at its
	@# declared context and at every other context a recipe builds it from (the test block's build, a
	@# second build of it naming it with `-f`); one a recipe builds from a context it cannot read, or a build
	@# whose Dockerfile it cannot name (`-f -`, a shell variable, a path naming no Dockerfile here),
	@# is refused beside it, naming the recipe: what that build sends is unknown, so no read can
	@# stand in for it, as is a goal whose dry run fails. Where make cannot be asked at all, every
	@# build is read as one it cannot read. A build the image block (v31 or later) runs in its copy
	@# of the commit sends only committed bytes, which history holds: it adds no read. A context outside the checkout is
	@# refused. With no Dockerfile and no declared build, the untracked files git would add and the
	@# files changed against HEAD (staged included) are read instead: one commit puts them in history.
	@# What is sent is copied out and scanned by path, NULs stripped as the binary pass does. git reads
	@# this checkout as the work tree, whatever `core.worktree` the repository sets. A
	@# build no makefile recipe runs (a compose `build.context: .` for a nested Dockerfile, a
	@# `docker buildx bake` target, a script a recipe calls) is judged at its Dockerfile's directory
	@# (a recipe running `compose build` or `buildx bake` is refused beside it, unread), a gitignored
	@# Dockerfile is not found, and the pass needs `docker buildx`
	@# wherever there is a Dockerfile. The host tools it runs (`cut`, `sort -u`, `dirname --`, `find
	@# -print0`, `tr`, `sed`) are POSIX (`-print0` since POSIX.1-2024), and macOS ships each of them.
	@set -e; $(GITLEAKS_HISTORY_ENV) unset GIT_INDEX_FILE; C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir "$$D/t" "$$D/s" "$$D/none" "$$D/df"; : > "$$D/seen"; : > "$$D/sent"; T=$$(printf '\t'); \
	W='$(subst ','\'',$(CURDIR))'; A=$$(git -C "$$W" rev-parse --absolute-git-dir); \
	g() { git -C "$$W" --git-dir="$$A" --work-tree="$$W" -c core.quotePath=false "$$@"; }; \
	g ls-files -co --exclude-standard -z > "$$D/names"; \
	g ls-files -o --directory -z > "$$D/c0"; \
	if git --git-dir="$$A" rev-parse -q --verify 'HEAD^{tree}' > /dev/null; then g diff --name-only --no-renames --no-ext-diff -z HEAD >> "$$D/c0"; else g ls-files -c -z >> "$$D/c0"; fi; \
	g ls-files -v -z >> "$$D/c1"; g ls-files -s -z >> "$$D/c2"; g ls-files -z | g check-attr -z --stdin filter > "$$D/c3"; \
	nl=$$(cat "$$D/names" "$$D/c0" "$$D/c1" "$$D/c2" "$$D/c3" | LC_ALL=C tr -cd '\n' | wc -c); \
	[ "$$nl" -eq 0 ] || { echo "REFUSING: a path in the working tree holds a newline, which this scan cannot name: rename it."; exit 1; }; \
	{ LC_ALL=C tr '\000' '\n' < "$$D/c0"; \
	  LC_ALL=C tr '\000' '\n' < "$$D/c1" | { LC_ALL=C grep -E '^([a-z]|S) ' || true; } | LC_ALL=C cut -c 3-; \
	  LC_ALL=C tr '\000' '\n' < "$$D/c2" | LC_ALL=C sed -n "s|^160000 [0-9a-f]* [0-9]*$$T\(.*\)|\1/|p"; \
	  LC_ALL=C tr '\000' '\n' < "$$D/c3" | paste - - - | LC_ALL=C sed -n -e "/$${T}filter$${T}unspecified$$/d" -e "/$${T}filter$${T}unset$$/d" -e "s/$${T}filter$${T}[^$$T]*$$//p"; } | LC_ALL=C sort -u > "$$D/cand"; \
	LC_ALL=C tr '\000' '\n' < "$$D/names" \
	  | { LC_ALL=C grep -E '(^|/)(Dockerfile([._-][^/]+)?|dockerfile|[^/]+[._-][Dd]ockerfile|Containerfile([._-][^/]+)?|[^/]+[.]Containerfile)$$' || true; } \
	  | { LC_ALL=C grep -v '[.]dockerignore$$' || true; } > "$$D/dockerfiles"; \
	stage() { docker run --rm $(gitleaks_caps) --network none -u "$$(id -u):$$(id -g)" -v "$$W":/w:ro -v "$$D":/d --entrypoint python3 $(LUXLINT) -c "$$GITLEAKS_CONTEXT_PY" "$$1" /w /d; }; \
	{ $(gitleaks_declared) :; } > "$$D/builds"; printf '%s' "$${DOCKER_BUILDKIT-}" > "$$D/bk"; \
	if [ -s "$$D/dockerfiles" ] || [ -s "$$D/builds" ]; then \
	  docker buildx version > /dev/null 2>&1 || { echo "REFUSING: this repository has a Dockerfile or declares a build, and docker buildx is not installed, so what an image build sends cannot be staged for the scan: install it."; exit 1; }; \
	  printf 'FROM scratch\nCOPY . /\n' > "$$D/df/Dockerfile"; \
	  LC_ALL=C cut -f 2 "$$D/builds" | W="$$W" LC_ALL=C awk '{ p = $$0; w = ENVIRON["W"] "/"; if (index(p, w) == 1) p = substr(p, length(w) + 1); while (gsub(/\/[.]\//, "/", p)) {} gsub(/\/\/+/, "/", p); while (substr(p, 1, 2) == "./") p = substr(p, 3); if (p != "") print p }' | LC_ALL=C sort -u > "$$D/used"; \
	  docker run --rm $(gitleaks_caps) --network none -v "$$W":/w:ro -v "$$D":/d:ro --entrypoint python3 $(LUXLINT) -c "$$GITLEAKS_STAGE_PY" builds /w /d > "$$D/made" \
	    || { [ "$$?" != 3 ] || exit 1; echo "note: make could not be asked which builds the makefiles run, so every build is read as one whose context cannot be read."; printf 'U\t\nR\t\tthe makefiles (make could not be asked which builds they run)\n' > "$$D/made"; }; \
	  LC_ALL=C awk -F "$$T" '$$1 == "A" && !s[$$2]++ { print "note: " $$2 ": what its artifact build writes is scanned by gitleaks at publish (artifact-image v2), before the image is built" }' "$$D/made"; \
	  LC_ALL=C awk -F "$$T" '$$1 == "D" { print $$2 }' "$$D/made" >> "$$D/used"; \
	  LC_ALL=C sort -u "$$D/dockerfiles" "$$D/used" > "$$D/every"; \
	  LC_ALL=C awk -F "$$T" -v OFS="$$T" 'NR == FNR { e[$$0] = 1; next } { k = ($$1 == "N" && $$2 == "U") ? $$3 : (($$1 == "U" || $$1 == "R") ? $$2 : ""); if (k == "") next; for (f in e) if (f == k || substr(f, length(f) - length(k)) == "/" k) next; if ($$1 == "N") print "U", ""; else { $$2 = ""; print } }' "$$D/every" "$$D/made" > "$$D/stray"; \
	  cat "$$D/stray" >> "$$D/made"; \
	  LC_ALL=C awk -F "$$T" '$$1 == "B" { print $$2 FS $$3 } $$1 == "N" && $$2 != "U" { print $$2 FS }' "$$D/made" >> "$$D/builds"; \
	  while IFS= read -r f; do \
	    [ ! -f "$$f.dockerignore" ] || F="$$f" LC_ALL=C awk -F "$$T" '$$1 == "B" && $$3 == "" { print $$2 FS ENVIRON["F"] }' "$$D/made" >> "$$D/builds"; \
	    F="$$f" LC_ALL=C awk -F "$$T" '$$3 == ENVIRON["F"] && ($$1 == "B" || ($$1 == "N" && $$2 != "U")) { print }' "$$D/made" > "$$D/mine"; \
	    F="$$f" LC_ALL=C awk -F "$$T" '($$1 == "U" || $$1 == "R") && ($$2 == "" || $$2 == ENVIRON["F"] || substr(ENVIRON["F"], length(ENVIRON["F"]) - length($$2)) == "/" $$2) { print } $$1 == "N" && $$2 == "U" && $$3 == ENVIRON["F"] { print "U" }' "$$D/made" > "$$D/blind"; \
	    if LC_ALL=C grep -qxF -- "$$f" "$$D/used"; then \
	      LC_ALL=C grep -q '^U' "$$D/blind" || continue; \
	      echo "REFUSING: $$f, a Dockerfile the image block declares, is also built from a context this scan cannot read, so what that build sends cannot be scanned. The recipe:"; \
	      LC_ALL=C awk -F "$$T" '$$1 == "R" { print "  " $$3 }' "$$D/blind" | LC_ALL=C sort -u; \
	      echo "  Spell that build's context and Dockerfile as paths of this checkout (no shell variable, cd or stdin), or let the image block build it."; \
	      echo "  A recipe an emitted block writes is read once that block is current (the test block from v21, the image block's commit copy from v31): re-emit it."; \
	      exit 1; \
	    fi; \
	    LC_ALL=C grep -q . "$$D/mine" || printf '%s\t%s\n' "$$(dirname -- "$$f")" "$$f" >> "$$D/builds"; \
	    if LC_ALL=C grep -q '^U' "$$D/blind"; then \
	      printf '%s\t%s\n' "$$(dirname -- "$$f")" "$$f" . "$$f" >> "$$D/builds"; \
	    fi; \
	  done < "$$D/every"; \
	  mkdir "$$D/ig"; : > "$$D/ctx"; k=0; \
	  while IFS="$$T" read -r c f; do \
	    case "$$c" in -|*://*|git@*) continue ;; esac; \
	    c=$$(printf '%s\n' "$$c" | LC_ALL=C sed 's|^\(\./\)*||; s|/*$$||'); \
	    case "$$c" in "$$W") c=. ;; "$$W"/*) c=$${c#"$$W"/} ;; "") c=. ;; esac; \
	    case "$$c" in /*|..|../*|*/../*|*/..) echo "REFUSING: the build context $$c is outside this checkout, so this scan cannot read what it sends: build from inside the repository."; exit 1 ;; esac; \
	    if [ -n "$$f" ] && [ -f "$$f.dockerignore" ]; then i="$$f.dockerignore"; elif [ -f "./$$c/.dockerignore" ]; then i="./$$c/.dockerignore"; else i=; fi; \
	    ! LC_ALL=C grep -qxF -- "$$c$$T$$i" "$$D/seen" || continue; printf '%s\t%s\n' "$$c" "$$i" >> "$$D/seen"; \
	    k=$$((k + 1)); if [ -n "$$i" ]; then cp -- "$$i" "$$D/ig/$$k"; else : > "$$D/ig/$$k"; fi; \
	    printf '%s\t%s\t%s\n' "$$k" "$$c" "$$i" >> "$$D/ctx"; \
	  done < "$$D/builds"; \
	  stage farm; \
	  while IFS="$$T" read -r k c i; do \
	    cp -- "$$D/ig/$$k" "$$D/df/Dockerfile.dockerignore"; \
	    rm -rf "$$D/x"; mkdir -p "$$D/x" "$$D/s/$$c"; \
	    docker buildx build -q --provenance=false --sbom=false --output "type=local,dest=$$D/x" -f "$$D/df/Dockerfile" "$$D/s/$$c" > /dev/null \
	      || { echo "REFUSING: BuildKit could not judge the context $$c (ignore file: $${i:-none}), so what it sends cannot be scanned: see its error above."; exit 1; }; \
	    (cd "$$D/x" && find . \( -type l -o -type f \) -print0) | LC_ALL=C tr '\000' '\n' \
	      | if [ "$$c" = . ]; then LC_ALL=C sed 's|^[.]/||'; else LC_ALL=C sed "s|^[.]/|$$(printf '%s' "$$c" | LC_ALL=C sed 's/[|&\\]/\\&/g')/|"; fi >> "$$D/sent"; \
	  done < "$$D/ctx"; \
	  what="a file an image build would send"; fix="remove it from the working tree, or exclude it in the ignore file that build reads (.dockerignore, or <Dockerfile>.dockerignore beside the Dockerfile)"; \
	else \
	  { g ls-files -o --exclude-standard -z; \
	    if git --git-dir="$$A" rev-parse -q --verify 'HEAD^{tree}' > /dev/null; then g diff --name-only --no-renames --no-ext-diff -z HEAD; else g ls-files -c -z; fi; } \
	    | LC_ALL=C tr '\000' '\n' > "$$D/sent"; \
	  what="an untracked file git would add"; fix="remove it from the working tree, or gitignore it"; \
	fi; \
	LC_ALL=C sort -u "$$D/sent" > "$$D/n"; mv -f "$$D/n" "$$D/sent"; \
	[ ! -s "$$D/sent" ] || stage copy; \
	$(gitleaks_no_waiver) \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none || { \
	  echo "REFUSING: $$what carries a finding (the File above is its path in the repository)."; \
	  echo "  History does not hold it, so the passes above never read it. To fix: $$fix."; \
	  exit 1; }
	@# The identity pass — the half gitleaks structurally cannot do. It reads every author, committer
	@# and tagger, from git's formats and from the raw objects (nested tags and `mergetag` headers
	@# included), and every address a header or a signature carries. An address in a name field, and an
	@# identity line holding more than one `<` or `>`, is refused whatever the allowance says: the
	@# allowance is anchored on the line's end, and git's formats read only the first `<...>`.
	@# One name holding an address passes, a name that is exactly its own address (`a@corp <a@corp>`,
	@# byte for byte), and only when the allowance accepts that address: the shape a hosting platform's
	@# commit tool writes, which discloses nothing the address does not. Any other address in a name
	@# stays refused, including another allowed address, or the line's own in another case or with
	@# anything around it.
	@# A branch, tag or notes NAME holding an `@` is an identity line too (`a ref named <refs/…>`),
	@# and notes commits (`refs/notes/*`, which a push carries when the remote is set to) are read like
	@# branches. Remote-tracking refs stay unread, as above.
	@# Every control byte in an identity (a NUL in a decoded signer UID, a CR in a raw header) is
	@# written as `?` before anything compares the list, and grep reads it as text (`-a`): at one NUL
	@# GNU grep calls the whole list a binary file, prints only that, and finds no identity at all.
	@# Walks what THIS repo publishes (branches, tags, HEAD), NOT `--all`: a remote-tracking ref caches the
	@# remote's state, which during a scrub is by definition the un-rewritten history you are about to
	@# force-push over — `--all` refused the verified fix, and any `git fetch` re-armed it.
	@$(if $(filter environment% command,$(origin GIT_IDENTITY_OK)),$(error REFUSING: GIT_IDENTITY_OK comes from the $(origin GIT_IDENTITY_OK), so the caller chose which authors pass the identity pass: set it in the makefile))set -e; $(GITLEAKS_HISTORY_ENV) unset GIT_INDEX_FILE; I="$$(mktemp)"; Y="$$(mktemp -d)"; trap 'trap "" HUP INT TERM; rm -rf "$$I" "$$Y"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	if [ '$(subst ','\'',$(value GIT_IDENTITY_OK))' != '<214140984\+luxardolabs@users\.noreply\.github\.com>$$$$|<noreply@github\.com>$$$$' ]; then \
	  top=$$(git rev-parse --show-toplevel) && top=$$(CDPATH= cd -P -- "$$top" && pwd -P) || exit 1; \
	  rp() { readlink -f -- "$$1" 2>/dev/null || { [ ! -L "$$1" ] && d=$$(CDPATH= cd -P -- "$$(dirname -- "$$1")" 2>/dev/null && pwd -P) && printf '%s/%s\n' "$$d" "$$(basename -- "$$1")"; }; }; \
	  for f in $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))'); do \
	    r=; [ -f "$$f" ] && r=$$(rp "$$f") || r=; rel=$${r#"$$top"/}; \
	    if [ -z "$$r" ] || [ "$$rel" = "$$r" ] || ! git -c core.fsmonitor=false -C "$$top" ls-files --error-unmatch -- "$$rel" >/dev/null 2>&1 \
	      || [ "$$(git -C "$$top" hash-object -- "$$rel" 2>/dev/null)" != "$$(git -C "$$top" rev-parse -q --verify "HEAD:$$rel" 2>/dev/null)" ]; then \
	      echo "REFUSING: GIT_IDENTITY_OK is not the block's own allowance, and make reads $$f, which is not a file this repository commits, unchanged from HEAD (untracked, edited, in another repository, or named with a space): the allowance is honoured only when every makefile make reads is committed here."; exit 1; \
	    fi; \
	  done; \
	fi; \
	git log --branches --tags --glob='refs/notes/*' HEAD --pretty='%an <%ae>%n%cn <%ce>' > "$$I"; \
	git for-each-ref refs/tags --format='%(taggername) %(taggeremail)' | LC_ALL=C sed '/^ *$$/d' >> "$$I"; \
	git for-each-ref refs/heads refs/tags refs/notes --format='%(refname)' > "$$Y/refs"; LC_ALL=C sed -n 's/^\(.*@.*\)$$/a ref named <\1>/p' "$$Y/refs" >> "$$I"; \
	N=$$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [ $${#N} -eq 32 ]; X="$$Y/objs"; $(gitleaks_objects) \
	LC_ALL=C awk -v n="$$N" -v mode=id "$$GITLEAKS_OBJECTS_AWK" "$$X.c" > "$$Y/w0"; LC_ALL=C tr '\000-\010\013-\037\177' '?' < "$$Y/w0" > "$$Y/where"; LC_ALL=C cut -f1 "$$Y/where" >> "$$I"; \
	LC_ALL=C tr '\000-\011\013-\037\177' '?' < "$$I" > "$$Y/ids"; cat "$$Y/ids" > "$$I"; \
	bad=$$({ LC_ALL=C grep -avE '$(GIT_IDENTITY_OK)' "$$I" || true; LC_ALL=C awk '/^[^<]*@[^<]*</ { i = index($$0, " <"); if (i > 1 && substr($$0, length($$0)) == ">" && substr($$0, 1, i - 1) == substr($$0, i + 2, length($$0) - i - 2)) next; print }' "$$I" || true; LC_ALL=C grep -avE '^[^<>]* <[^<>]*>$$' "$$I" || true; } | LC_ALL=C sort -u); \
	if [ -n "$$bad" ]; then \
	  echo "REFUSING: a non-fleet identity appears in commit or tag METADATA (author/committer/tagger/signer):"; \
	  echo "$$bad" | LC_ALL=C sed 's/^/    /'; \
	  echo "$$bad" > "$$Y/bad"; w=$$(LC_ALL=C awk -F '\t' 'NR == FNR { b[$$0]; next } ($$1 in b) { print "    " $$2 ": " $$1 }' "$$Y/bad" "$$Y/where" | LC_ALL=C sort -u); \
	  if [ -n "$$w" ]; then echo "  read from the raw objects:"; echo "$$w"; \
	    echo "  A signature carries its signer's user ID when the key is named by address: name it by"; \
	    echo "  fingerprint (git config user.signingKey <fingerprint>) or sign as the fleet identity, then rewrite."; fi; \
	  echo "gitleaks cannot see this — it scans diffs, not commit headers, so it reported no leaks."; \
	  echo "An address here is attached to every affected commit forever, not to one line of one file."; \
	  echo "Scrub per FLEET-ONBOARDING-STANDARD §2: mirror backup -> git filter-repo -> re-verify with"; \
	  echo "  git log --branches --tags --glob='refs/notes/*' HEAD --pretty='%an <%ae>%n%cn <%ce>' | sort -u"; \
	  echo "-> ask the OWNER to approve the force-push, then do it yourself. Never force-push unapproved."; \
	  exit 1; \
	fi

# The STAGED scan the commit hook calls (`hooks/pre-commit` → `make gitleaks-staged`) is part of the
# asset. If your Makefile
# carries its own `gitleaks-staged`, delete it when you re-emit: this one replaces it.
# `-w /repo` is LOAD-BEARING. Without it git runs outside the repo, falls back to `git diff
# --no-index`, rejects `--staged`, and gitleaks EXITS 0: a staged secret would pass while git prints an
# error. The full-history scan passes it too. The denylist goes to a PER-RUN `mktemp` file, removed on
# exit. A fixed path in /tmp would outlive the run: on a host where commit and push run as different
# users, the next user's redirect is refused (`fs.protected_regular=1`, the Fedora default, blocks
# O_CREAT on another user's file in sticky /tmp even for root), and two repos scanning at once would
# share one file and its carve-outs. The staged bytes are read on the HOST and scanned as files, by
# path. `protect --staged` inside the container reads `.git/index`, not the temporary index git hands
# the hook in `$$GIT_INDEX_FILE`, so it never scans `git commit -a` or `git commit <path>`; it reads
# git's patches, which skip binary, NUL, UTF-16 and `-diff` files; and it honours a `# gitleaks:allow`
# on the secret's own line and a committed `.gitleaksignore`, with which a commit's author could waive
# their own leak. No pass reads a `.gitleaksignore`: neither new content nor history gets a waiver. A
# repo file
# with that name, copied to the scan root, is renamed there before the scan and scanned like any file.
gitleaks-staged: ## secret scan of the STAGED changes (run by hooks/pre-commit)
	+@$(gitleaks_refusals)true
	@set -e; C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir "$$D/t" "$$D/none"; \
	git -c core.quotePath=false diff --cached --name-only --diff-filter=ACMRT -z > "$$D/names"; \
	nl=$$(LC_ALL=C tr -cd '\n' < "$$D/names" | wc -c); \
	[ "$$nl" -eq 0 ] || { echo "REFUSING: a staged path holds a newline, which this scan cannot name: rename it."; exit 1; }; \
	LC_ALL=C tr '\000' '\n' < "$$D/names" | while IFS= read -r f; do \
	  [ -n "$$f" ] || continue; \
	  mkdir -p "$$D/t/$$(dirname "$$f")"; \
	  git -c core.quotePath=false -c color.ui=never --literal-pathspecs diff --cached --text --no-color --no-ext-diff --no-textconv -U0 -- "$$f" \
	    > "$$D/p"; \
	  { LC_ALL=C tr -d '\000' < "$$D/p" | LC_ALL=C sed -n 's/^+//p'; [ "$$(LC_ALL=C tr -cd '\000' < "$$D/p" | wc -c)" -eq 0 ] \
	    || LC_ALL=C tr -s '\000' '\001' < "$$D/p" | LC_ALL=C sed -n 's/^+//p' | LC_ALL=C grep -a "$$(printf '\001')" \
	      | LC_ALL=C tr '\001' '\n' | LC_ALL=C sed '/^$$/d'; } > "$$D/t/$$f"; \
	done; \
	$(gitleaks_no_waiver) \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none

# The message being WRITTEN, run by hooks/commit-msg (pre-commit cannot see it: git writes the
# message after that hook runs). The hook passes the file in `GITLEAKS_COMMIT_MSG`. The WHOLE file is
# scanned, comment lines included: `--cleanup=verbatim` publishes them, and a cut at the scissors line
# would let a verbatim message hide everything below one. No file to read is a refusal, never a pass.
gitleaks-commit-msg: ## secret + denylist scan of the commit MESSAGE being written (run by hooks/commit-msg)
	+@$(gitleaks_refusals)true
	@set -e; M="$${GITLEAKS_COMMIT_MSG:-}"; \
	if [ -z "$$M" ] || [ ! -f "$$M" ] || [ ! -r "$$M" ]; then \
	  echo "REFUSING: no commit message to scan (GITLEAKS_COMMIT_MSG='$$M'). hooks/commit-msg" >&2; \
	  echo "  passes the file git hands it; re-emit the hooks with luxlint --emit-hooks." >&2; \
	  exit 1; \
	fi; \
	C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir -p "$$D/t/commit-message" "$$D/none"; \
	LC_ALL=C tr -d '\000' < "$$M" > "$$D/t/commit-message/COMMIT_EDITMSG"; \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none || { \
	  echo "REFUSING: this commit's MESSAGE carries a finding. A message is published with the" >&2; \
	  echo "  commit forever: reword it and commit again. Never --no-verify." >&2; \
	  exit 1; }

# What ONE push publishes, for the pre-push hook. `gitleaks` reads the whole history (every
# commit, every tag, every name) and its time grows with the repository, and a release pushes twice (the
# branch and the tag). `gitleaks-push` runs the same passes,
# content (binary files read as text), messages, paths and names, and identities, over exactly what
# this push sends: the lines git hands the pre-push hook on stdin (`<local ref> <local sha> <remote
# ref> <remote sha>`), each commit reachable from a pushed sha and not from a commit the remote holds,
# and each pushed tag object (the tags it points at included). What the remote holds is read from the
# URL this push goes to (GITLEAKS_PUSH_URL, the hook's second argument): each ref `git ls-remote` of it
# lists whose commit is here, and each line's remote sha. Remote-tracking refs are never read: they
# describe the fetch URL as of the last fetch, so after `git remote set-url`, with a distinct pushurl,
# or after another clone rewrote the remote, they name commits this remote does not hold. ls-remote
# never asks for anything: no terminal prompt (GIT_TERMINAL_PROMPT=0), ssh in BatchMode (added to
# your GIT_SSH_COMMAND or core.sshCommand, which it keeps), and it is given 60 seconds. With no URL,
# or one ls-remote cannot read in that time without a prompt, nothing says what the remote holds:
# every pushed ref is scanned with its whole history, and the scan says why.
# A tag whose commit the remote holds is its tag object alone. A deleted ref publishes nothing. A line
# that is not git's is refused, never skipped. The working tree is not read: a push sends history.
# `make check` keeps the full-history `gitleaks`, so a gate still reads everything.
gitleaks-push: override export GITLEAKS_OBJECTS_AWK = $(or $(value gitleaks_objects_awk),$(error REFUSING: the gitleaks-objects block is missing, so no pushed identity or tag message could be read: run `luxarch --emit gitleaks-objects` and paste it directly below the gitleaks block))
gitleaks-push: override export GIT_NO_REPLACE_OBJECTS := 1
gitleaks-push: ## secret + identity scan of what THIS push publishes (run by hooks/pre-push, with the refs git hands it on stdin)
	+@$(gitleaks_refusals)true
	@set -e; $(GITLEAKS_HISTORY_ENV) $(gitleaks_push_dir) \
	[ "$$(git rev-parse --is-shallow-repository)" = false ] || { echo "REFUSING: this clone is shallow, so a pushed commit's history may not be here to scan: run git fetch --unshallow first."; exit 1; }; \
	gf=$$(git rev-parse --path-format=absolute --git-path info/grafts); [ ! -e "$$gf" ] || { echo "REFUSING: $$gf rewrites history's parents, so the scan would skip the commits it hides: remove it (git replace --convert-graft-file) first."; exit 1; }; \
	find "$${P%/*}" -maxdepth 1 -name 'luxarch-gitleaks-push.*' -mmin +60 -exec rm -rf -- {} + 2>/dev/null || :; \
	rm -rf -- "$$P"; mkdir -m 700 -- "$$P"; : > "$$P/tags"; : > "$$P/refs"; tips=; nots=; \
	while IFS=' ' read -r lr ls rr rs more; do \
	  [ -n "$$lr$$ls$$rr$$rs$$more" ] || continue; \
	  if [ -z "$$rr" ] || [ -n "$$more" ] || ! printf '%s\n%s\n' "$$ls" "$$rs" | LC_ALL=C grep -Eqx '[0-9a-f]{40}|[0-9a-f]{64}' \
	    || printf '%s\n%s\n' "$$ls" "$$rs" | LC_ALL=C grep -Eqvx '[0-9a-f]{40}|[0-9a-f]{64}'; then \
	    echo "REFUSING: '$$lr $$ls $$rr $$rs$${more:+ $$more}' is not a line git hands hooks/pre-push (<local ref> <local sha> <remote ref> <remote sha>), so what this push publishes is unknown: make gitleaks-push runs from that hook."; exit 1; \
	  fi; \
	  printf '%s\n%s\n' "$$lr" "$$rr" >> "$$P/refs"; \
	  case "$$rs" in *[!0]*) if git cat-file -e "$$rs^{commit}" 2>/dev/null < /dev/null; then nots="$$nots $$rs"; fi;; esac; \
	  case "$$ls" in *[!0]*) ;; *) continue;; esac; \
	  git cat-file -e "$$ls" < /dev/null || { echo "REFUSING: the pushed object $$ls is not in this repository, so it cannot be scanned."; exit 1; }; \
	  tips="$$tips $$ls"; [ "$$(git cat-file -t "$$ls" < /dev/null)" != tag ] || printf 'tag %s\n' "$$ls" >> "$$P/tags"; \
	done; \
	U="$${GITLEAKS_PUSH_URL:-}"; rc=0; \
	lsr() { if command -v timeout >/dev/null 2>&1; then timeout 60 "$$@"; elif command -v gtimeout >/dev/null 2>&1; then gtimeout 60 "$$@"; elif command -v perl >/dev/null 2>&1; then perl -e 'alarm shift; exec @ARGV or exit 127' 60 "$$@"; else "$$@"; fi; }; \
	if [ -n "$$U" ]; then sshc=$${GIT_SSH_COMMAND:-$$(git config --get core.sshCommand 2>/dev/null || :)}; \
	  ( export GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never SSH_ASKPASS_REQUIRE=never; if [ -n "$$sshc" ] || [ -z "$${GIT_SSH:-}" ]; then GIT_SSH_COMMAND="$${sshc:-ssh} -o BatchMode=yes -o ConnectTimeout=20"; export GIT_SSH_COMMAND; fi; lsr git ls-remote -- "$$U" ) > "$$P/held" 2> "$$P/held.err" < /dev/null || rc=$$?; fi; \
	if [ -n "$$U" ] && [ "$$rc" = 0 ]; then \
	  LC_ALL=C cut -f1 "$$P/held" | LC_ALL=C sed 's/$$/^{commit}/' | git cat-file --batch-check='%(objectname)' > "$$P/held.c"; \
	  nots="$$nots $$(LC_ALL=C grep -Ex '[0-9a-f]{40}|[0-9a-f]{64}' "$$P/held.c" | tr '\n' ' ')"; \
	else \
	  case "$$rc" in 124|142) why="git ls-remote did not answer within 60s";; *) why="git ls-remote failed (exit $$rc)";; esac; [ -n "$$U" ] || why="the hook passed no GITLEAKS_PUSH_URL"; \
	  nots=; echo "gitleaks-push: what the push URL holds could not be read ($$why), so every pushed ref is scanned with its whole history"; \
	  [ -z "$$U" ] || LC_ALL=C sed 's/^/  /' "$$P/held.err"; fi; \
	printf '%s\n' "$$tips" > "$$P/tips"; printf '%s\n' "$$nots" > "$$P/not"; \
	n=0; [ -z "$$tips" ] || n=$$(git rev-list --count $$tips --not $$nots); t=$$(LC_ALL=C grep -c . "$$P/tags" || :); \
	echo "gitleaks-push: this push publishes $$n commit(s) and $$t tag object(s); only they are scanned"
	@set -e; $(GITLEAKS_HISTORY_ENV) $(gitleaks_push_load) C=$$(mktemp); O=$$(mktemp); E=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$O" "$$E"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	[ "$$(git rev-parse --is-shallow-repository)" = false ] || { echo "REFUSING: this clone is shallow, so the scan would read only part of the published history: run git fetch --unshallow first."; exit 1; }; \
	if [ -n "$$(git config --get extensions.partialClone)" ] || git config --type=bool --get-regexp '^remote\..*\.promisor$$' | grep -q ' true$$'; then \
	  echo "REFUSING: this is a partial clone, so the scan cannot read the blobs it lacks: clone the repository in full first."; exit 1; fi; \
	gf=$$(git rev-parse --path-format=absolute --git-path info/grafts); [ ! -e "$$gf" ] || { echo "REFUSING: $$gf rewrites history's parents, so the scan would skip the commits it hides: remove it (git replace --convert-graft-file) first."; exit 1; }; \
	G=$$(git -C '$(subst ','\'',$(CURDIR))' rev-parse --path-format=absolute --git-common-dir); \
	A=$$(git -C '$(subst ','\'',$(CURDIR))' rev-parse --absolute-git-dir); \
	n=$$(git -C '$(subst ','\'',$(CURDIR))' rev-list --count $$RV); \
	a=$$(git -C "$$E" --git-dir="$$A" --work-tree="$$E" -c color.ui=never log $$RV --full-history --format=tformat:C --numstat --root \
	  --diff-merges=first-parent --no-ext-diff --no-textconv > "$$O" && LC_ALL=C awk '$$0 == "C" { c = 0; next } !c && $$1 ~ /^[0-9]+$$/ && $$1 > 0 { c = 1; k++ } END { print k + 0 }' "$$O"); \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	rc=0; docker run --rm $(gitleaks_caps) -e GIT_NO_REPLACE_OBJECTS=1 $(foreach kv,$(GITLEAKS_GIT_CONFIG),-e $(kv)) -e GIT_DIR="$$A" -e GIT_WORK_TREE=/scan -v "$$G":"$$G":ro -v "$$C":/gl.toml:ro -v "$$E":/scan:ro -w /scan \
	  $(GITLEAKS_IMAGE) git /scan -c /gl.toml --redact -v --ignore-gitleaks-allow --gitleaks-ignore-path /scan \
	  --log-opts="$$RV --full-history --root --diff-merges=first-parent --no-textconv --no-ext-diff --no-color --pretty=medium --date=default --no-abbrev-commit" > "$$O" 2>&1 || rc=$$?; \
	cat "$$O"; [ "$$rc" -eq 0 ] || exit "$$rc"; \
	if LC_ALL=C grep -Eq 'stderr is not empty|ERR[^A-Za-z]*\[git\]' "$$O"; then \
	  echo "REFUSING: git failed partway through the history scan (ERR above), so what it had not read yet was never scanned."; exit 1; \
	fi; \
	if [ "$$a" -gt 0 ] && ! grep -Eq '(^|[^0-9])[1-9][0-9]* commits scanned' "$$O"; then \
	  echo "REFUSING: gitleaks scanned no commit of a history holding $$n ($$a adding a line): the scan of this push read nothing (above)."; exit 1; \
	fi; \
	[ "$$n" -eq 0 ] || [ "$$a" -gt 0 ] || echo "gitleaks-push: the $$n pushed commit(s) add no line: nothing to scan (a deletion or an empty commit publishes no content)"
	@set -e; $(GITLEAKS_HISTORY_ENV) $(gitleaks_push_load) C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir "$$D/t" "$$D/none"; \
	git log $$RV --format= --name-only -z --root --diff-merges=first-parent > "$$D/names"; \
	nl=$$(LC_ALL=C tr -cd '\n' < "$$D/names" | wc -c); \
	[ "$$nl" -eq 0 ] || { echo "REFUSING: a path in history holds a newline, which this scan cannot name: rename it."; exit 1; }; \
	A=$$(git -C '$(subst ','\'',$(CURDIR))' rev-parse --absolute-git-dir); \
	git -C "$$D/none" --git-dir="$$A" --work-tree="$$D/none" -c color.ui=never log $$RV --format= --numstat -z --no-renames --root \
	  --diff-merges=first-parent --no-ext-diff --no-textconv > "$$D/numstat"; \
	T=$$(printf '\t'); LC_ALL=C tr '\000' '\n' < "$$D/numstat" | LC_ALL=C sed -n "s/^-$$T-$$T//p" \
	  | LC_ALL=C sort -u > "$$D/binary"; \
	if [ -s "$$D/binary" ]; then \
	  while IFS= read -r f; do \
	    mkdir -p "$$D/t/$$(dirname "$$f")"; \
	    git -c color.ui=never -c diff.noprefix=false --literal-pathspecs log $$RV \
	      --format= -p --text --no-color --src-prefix=a/ --dst-prefix=b/ --root --diff-merges=first-parent \
	      --no-ext-diff --no-textconv -- "$$f" > "$$D/p"; \
	    { LC_ALL=C tr -d '\000' < "$$D/p" | LC_ALL=C sed -n 's/^+//p'; [ "$$(LC_ALL=C tr -cd '\000' < "$$D/p" | wc -c)" -eq 0 ] \
	      || LC_ALL=C tr -s '\000' '\001' < "$$D/p" | LC_ALL=C sed -n 's/^+//p' | LC_ALL=C grep -a "$$(printf '\001')" \
	      | LC_ALL=C tr '\001' '\n' | LC_ALL=C sed '/^$$/d'; } > "$$D/t/$$f"; \
	  done < "$$D/binary"; \
	  $(gitleaks_no_waiver) \
	  docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	    $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	    --gitleaks-ignore-path /none; \
	fi
	@set -e; $(GITLEAKS_HISTORY_ENV) $(gitleaks_push_load) C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	N=$$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [ $${#N} -eq 32 ]; \
	mkdir -p "$$D/t/commit-message" "$$D/t/tag-message" "$$D/t/mergetag-message" "$$D/none"; \
	git log $$RV --format="$$N commit-message/%H%n%B" > "$$D/raw"; \
	X="$$D/objs"; $(gitleaks_push_objects) LC_ALL=C awk -v n="$$N" -v mode=msg "$$GITLEAKS_OBJECTS_AWK" "$$X.c" >> "$$D/raw"; \
	LC_ALL=C tr -d '\000' < "$$D/raw" > "$$D/msgs"; \
	LC_ALL=C awk -v n="$$N" -v d="$$D/t" \
	  '$$1 == n && NF == 2 { if (f != "") close(f); f = d "/" $$2; printf "" > f; next } \
	   f != "" { print > f }' "$$D/msgs"; \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none || { \
	  echo "REFUSING: a commit or tag MESSAGE carries a finding (the File above names it:"; \
	  echo "  commit-message/<sha>, tag-message/<object> or mergetag-message/<commit>-<n>). A message is"; \
	  echo "  published with its commit"; \
	  echo "  forever. Reword it (git rebase -i, or git filter-repo --message-callback for older"; \
	  echo "  history), re-run, and ask the OWNER to approve the force-push. Never force-push unapproved."; \
	  exit 1; }
	@set -e; $(GITLEAKS_HISTORY_ENV) $(gitleaks_push_load) C=$$(mktemp); D=$$(mktemp -d); trap 'trap "" HUP INT TERM; rm -rf "$$C" "$$D"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	docker run --rm $(gitleaks_caps) -v '$(subst ','\'',$(CURDIR))':/repo $(LUXLINT) --emit-config gitleaks > "$$C"; \
	mkdir -p "$$D/t" "$$D/none"; \
	git -c core.quotePath=false -c color.ui=never log $$RV --format= --name-only \
	  --root --diff-merges=first-parent > "$$D/names"; LC_ALL=C sort -u < "$$D/names" > "$$D/t/paths"; \
	LC_ALL=C sed -e 's|^refs/heads/||' -e 's|^refs/tags/||' "$$P/refs" > "$$D/t/ref-names"; \
	docker run --rm $(gitleaks_caps) -v "$$D/t":/scan:ro -w /scan -v "$$D/none":/none:ro -v "$$C":/gl.toml:ro \
	  $(GITLEAKS_IMAGE) dir . -c /gl.toml --redact -v --ignore-gitleaks-allow \
	  --gitleaks-ignore-path /none || { \
	  echo "REFUSING: a file PATH or a branch/tag NAME carries a finding (File: paths or ref-names above)."; \
	  echo "  A name is published with the history it is in. Rename it (git mv; git branch -m; for older"; \
	  echo "  history git filter-repo --path-rename), re-run, and ask the OWNER to approve the force-push."; \
	  exit 1; }
	@$(if $(filter environment% command,$(origin GIT_IDENTITY_OK)),$(error REFUSING: GIT_IDENTITY_OK comes from the $(origin GIT_IDENTITY_OK), so the caller chose which authors pass the identity pass: set it in the makefile))set -e; $(GITLEAKS_HISTORY_ENV) unset GIT_INDEX_FILE; $(gitleaks_push_dir) I="$$(mktemp)"; Y="$$(mktemp -d)"; trap 'trap "" HUP INT TERM; rm -rf "$$I" "$$Y" "$$P"' EXIT; trap 'trap "" HUP INT TERM; exit 1' HUP INT TERM; \
	if [ '$(subst ','\'',$(value GIT_IDENTITY_OK))' != '<214140984\+luxardolabs@users\.noreply\.github\.com>$$$$|<noreply@github\.com>$$$$' ]; then \
	  top=$$(git rev-parse --show-toplevel) && top=$$(CDPATH= cd -P -- "$$top" && pwd -P) || exit 1; \
	  rp() { readlink -f -- "$$1" 2>/dev/null || { [ ! -L "$$1" ] && d=$$(CDPATH= cd -P -- "$$(dirname -- "$$1")" 2>/dev/null && pwd -P) && printf '%s/%s\n' "$$d" "$$(basename -- "$$1")"; }; }; \
	  for f in $(foreach f,$(MAKEFILE_LIST),'$(subst ','\'',$(f))'); do \
	    r=; [ -f "$$f" ] && r=$$(rp "$$f") || r=; rel=$${r#"$$top"/}; \
	    if [ -z "$$r" ] || [ "$$rel" = "$$r" ] || ! git -c core.fsmonitor=false -C "$$top" ls-files --error-unmatch -- "$$rel" >/dev/null 2>&1 \
	      || [ "$$(git -C "$$top" hash-object -- "$$rel" 2>/dev/null)" != "$$(git -C "$$top" rev-parse -q --verify "HEAD:$$rel" 2>/dev/null)" ]; then \
	      echo "REFUSING: GIT_IDENTITY_OK is not the block's own allowance, and make reads $$f, which is not a file this repository commits, unchanged from HEAD (untracked, edited, in another repository, or named with a space): the allowance is honoured only when every makefile make reads is committed here."; exit 1; \
	    fi; \
	  done; \
	fi; \
	$(gitleaks_push_load) git log $$RV --pretty='%an <%ae>%n%cn <%ce>' > "$$I"; \
	cp "$$P/refs" "$$Y/refs"; LC_ALL=C sed -n 's/^\(.*@.*\)$$/a ref named <\1>/p' "$$Y/refs" >> "$$I"; \
	N=$$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [ $${#N} -eq 32 ]; X="$$Y/objs"; $(gitleaks_push_objects) \
	LC_ALL=C awk -v n="$$N" -v mode=id "$$GITLEAKS_OBJECTS_AWK" "$$X.c" > "$$Y/w0"; LC_ALL=C tr '\000-\010\013-\037\177' '?' < "$$Y/w0" > "$$Y/where"; LC_ALL=C cut -f1 "$$Y/where" >> "$$I"; \
	LC_ALL=C tr '\000-\011\013-\037\177' '?' < "$$I" > "$$Y/ids"; cat "$$Y/ids" > "$$I"; \
	bad=$$({ LC_ALL=C grep -avE '$(GIT_IDENTITY_OK)' "$$I" || true; LC_ALL=C awk '/^[^<]*@[^<]*</ { i = index($$0, " <"); if (i > 1 && substr($$0, length($$0)) == ">" && substr($$0, 1, i - 1) == substr($$0, i + 2, length($$0) - i - 2)) next; print }' "$$I" || true; LC_ALL=C grep -avE '^[^<>]* <[^<>]*>$$' "$$I" || true; } | LC_ALL=C sort -u); \
	if [ -n "$$bad" ]; then \
	  echo "REFUSING: a non-fleet identity appears in commit or tag METADATA (author/committer/tagger/signer):"; \
	  echo "$$bad" | LC_ALL=C sed 's/^/    /'; \
	  echo "$$bad" > "$$Y/bad"; w=$$(LC_ALL=C awk -F '\t' 'NR == FNR { b[$$0]; next } ($$1 in b) { print "    " $$2 ": " $$1 }' "$$Y/bad" "$$Y/where" | LC_ALL=C sort -u); \
	  if [ -n "$$w" ]; then echo "  read from the raw objects:"; echo "$$w"; \
	    echo "  A signature carries its signer's user ID when the key is named by address: name it by"; \
	    echo "  fingerprint (git config user.signingKey <fingerprint>) or sign as the fleet identity, then rewrite."; fi; \
	  echo "gitleaks cannot see this — it scans diffs, not commit headers, so it reported no leaks."; \
	  echo "An address here is attached to every affected commit forever, not to one line of one file."; \
	  echo "Scrub per FLEET-ONBOARDING-STANDARD §2: mirror backup -> git filter-repo -> re-verify with"; \
	  echo "  git log --branches --tags --glob='refs/notes/*' HEAD --pretty='%an <%ae>%n%cn <%ce>' | sort -u"; \
	  echo "-> ask the OWNER to approve the force-push, then do it yourself. Never force-push unapproved."; \
	  exit 1; \
	fi

# luxarch:gitleaks-objects asset v2 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit gitleaks-objects`.
# ── The gitleaks block's object reader: every header and signature a commit or tag publishes ──
# Emitted by `luxarch --emit gitleaks-objects`. Paste it into the Makefile directly BELOW the gitleaks
# block: the identity, message and push passes of that block run this program, and each refuses when it
# is missing. It is its own block because it is its own domain (git's raw object format, OpenPGP,
# X.509 and SSH signatures), and the gitleaks block with it inline was past the 1500 lines an emitted
# file may hold.
# Reads the raw objects `git cat-file --batch` prints, each after a `<nonce> <sha> <type>` line, and
# reads every header line a commit or tag carries, continuation lines included:
#   mode=id      prints `<identity><TAB><where>` for each author, committer and tagger line (the date
#                cut off), each address an unknown header holds, and each address a signature carries.
#   mode=msg     prints each tag message, a `mergetag` header's embedded tag included, as
#                `<nonce> tag-message/<sha>` (or `mergetag-message/<commit>-<n>`) and its lines.
#   mode=nested  prints the object each tag of a tag points at.
# A signature is a `gpgsig` / `gpgsig-sha256` header, or a signature block at the end of a tag message.
# An address in one is published with the object: gpg writes the signing user ID (subpacket 28) when
# the key is named by address, an X.509 signature carries the signer's certificate (gitsign's names
# the signer's address), and an armor header can say anything. OpenPGP packets are parsed: the
# signer's user ID, a User ID packet, a human-readable notation, an embedded signature and an
# embedded key block (subpacket 38, `gpg --include-key-block`: the signer's key with every user ID)
# are read;
# an issuer key ID or fingerprint names a key, not an address, and is not an identity. An SSHSIG is
# parsed and each printable string it holds is read; a certificate key and an X.509 signature are read
# for every address-shaped printable run. A signature in a form this cannot parse is refused as
# unreadable, never passed. awk has no bitwise operators, so bits are read with division, and powers of two come from a table
# (busybox awk can be built without `^`).
override define gitleaks_objects_awk
function b64init(   s, i) {
  s = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for (i = 1; i <= 64; i++) B64[substr(s, i, 1)] = i - 1
  P2[0] = 1
  for (i = 1; i <= 8; i++) P2[i] = P2[i - 1] * 2
}
function decode(text,   L, nl, k, i, c, acc, bits, cnt) {
  cnt = 0; acc = 0; bits = 0; nl = split(text, L, "\n")
  for (k = 1; k <= nl; k++) {
    if (L[k] ~ /^=/) break
    for (i = 1; i <= length(L[k]); i++) {
      c = substr(L[k], i, 1)
      if (c == "=") break
      if (!(c in B64)) return -1
      acc = acc * 64 + B64[c]; bits += 6
      if (bits >= 8) { bits -= 8; BY[++cnt] = int(acc / P2[bits]); acc = acc % P2[bits] }
    }
  }
  return cnt
}
function str(p, e,   s, i) {
  s = ""
  for (i = p; i <= e; i++) s = s sprintf("%c", BY[i])
  return s
}
function num(p, w,   v, k) {
  v = 0
  for (k = 0; k < w; k++) v = v * 256 + BY[p + k]
  return v
}
# A header git writes is skipped only when its value has the shape git writes there (an object
# id, a type word, an encoding name, a tag name with no `@`); any other header is judged, its name
# and value together, so `encoding <an address>` and a header named by an address are identities.
function shaped(hn, hv) {
  if (hn == "tree" || hn == "parent" || hn == "object") return hv ~ /^[0-9a-f]+$/ && (length(hv) == 40 || length(hv) == 64)
  if (hn == "type") return hv ~ /^(commit|tree|blob|tag)$/
  if (hn == "encoding") return hv ~ /^[A-Za-z0-9._:+-]+$/
  if (hn == "tag") return hv !~ /@/
  return 0
}
function out(s, where) {
  if (QUIET) return
  gsub(/[\t\n\r]/, " ", s)
  print s "\t" where
}
function emit(s, where) {
  if (s ~ /[<>]/) out(s, where)
  else if (s ~ /@/) out("signer <" s ">", where)
}
function unreadable(where) {
  out("a signature this pass cannot read <?>", where)
}
# An X.509 signature (CMS) is read as DER, by tag and length (indefinite lengths too): every
# IA5, UTF8, Printable, Teletex, Visible and BMP string, and every email and URI name, holding an `@`
# is an identity; an OCTET STRING that is itself DER is read too. DER it cannot read is unreadable.
# Read as printable runs, the length byte before an emailAddress would join the address.
function bmp(p, e,   s, i) {
  if ((e - p + 1) % 2) return "?"
  s = ""
  for (i = p; i < e; i += 2) s = s ((BY[i] == 0 && BY[i + 1] >= 32 && BY[i + 1] <= 126) ? sprintf("%c", BY[i + 1]) : "?")
  return s
}
function der(p, e, where, indef,   t, l1, n, len, k, s, q) {
  while (p <= e) {
    if (indef && p + 1 <= e && BY[p] == 0 && BY[p + 1] == 0) return p + 2
    t = BY[p++]
    if (t % 32 == 31 || p > e) return -1
    l1 = BY[p++]
    if (l1 < 128) len = l1
    else if (l1 == 128) len = -1
    else { n = l1 - 128; if (n > 4 || p + n - 1 > e) return -1; len = 0; for (k = 0; k < n; k++) len = len * 256 + BY[p + k]; p += n }
    if (len < 0) {
      if (int(t / 32) % 2 == 0) return -1
      p = der(p, e, where, 1)
      if (p < 0) return -1
      continue
    }
    if (p + len - 1 > e) return -1
    if (int(t / 32) % 2 == 1) { if (len > 0 && der(p, p + len - 1, where, 0) < 0) return -1 }
    else if (t == 30) { s = bmp(p, p + len - 1); if (s ~ /@/) emit(s, where) }
    else if (t == 12 || t == 19 || t == 20 || t == 22 || t == 26 || t == 129 || t == 134) { s = str(p, p + len - 1); if (s ~ /@/) emit(s, where) }
    else if (t == 4 && len > 1 && BY[p] == 48) {
      q = QUIET; QUIET = 1; k = der(p, p + len - 1, where, 0); QUIET = q
      if (k == p + len) der(p, p + len - 1, where, 0)
    }
    p += len
  }
  return indef ? -1 : p
}
function subs(p, e, where,   l1, len, t, nl, vl) {
  while (p <= e) {
    l1 = BY[p++]
    if (l1 < 192) len = l1
    else if (l1 < 255) { if (p > e) return 0; len = (l1 - 192) * 256 + BY[p++] + 192 }
    else { if (p + 3 > e) return 0; len = num(p, 4); p += 4 }
    if (len < 1 || p + len - 1 > e) return 0
    t = BY[p] % 128
    if (t == 28) emit(str(p + 1, p + len - 1), where)
    else if (t == 32) { if (!sig(p + 1, p + len - 1, where)) return 0 }
    else if (t == 38) { if (len < 3 || !pgp(p + 2, p + len - 1, where)) return 0 }
    else if (t == 20) {
      if (len < 9) return 0
      nl = num(p + 5, 2); vl = num(p + 7, 2)
      if (9 + nl + vl != len) return 0
      if (BY[p + 1] >= 128) emit(str(p + 9 + nl, p + 8 + nl + vl), where)
    }
    p += len
  }
  return p == e + 1
}
function sig(p, e, where,   v, w, cnt) {
  if (p > e) return 0
  v = BY[p]
  if (v == 3) return 1
  if (v != 4 && v != 5 && v != 6) return 0
  w = (v == 6) ? 4 : 2
  p += 4
  if (p + w - 1 > e) return 0
  cnt = num(p, w); p += w
  if (p + cnt - 1 > e || !subs(p, p + cnt - 1, where)) return 0
  p += cnt
  if (p + w - 1 > e) return 0
  cnt = num(p, w); p += w
  if (p + cnt - 1 > e || !subs(p, p + cnt - 1, where)) return 0
  return 1
}
function pgp(p, e, where,   h, tag, len, l1, lt, w) {
  while (p <= e) {
    h = BY[p++]
    if (h < 128) return 0
    if (int(h / 64) % 2) {
      tag = h % 64
      if (p > e) return 0
      l1 = BY[p++]
      if (l1 < 192) len = l1
      else if (l1 < 224) { if (p > e) return 0; len = (l1 - 192) * 256 + BY[p++] + 192 }
      else if (l1 == 255) { if (p + 3 > e) return 0; len = num(p, 4); p += 4 }
      else return 0
    } else {
      tag = int(h / 4) % 16; lt = h % 4
      if (lt == 3) len = e - p + 1
      else { w = (lt == 0) ? 1 : (lt == 1) ? 2 : 4; if (p + w - 1 > e) return 0; len = num(p, w); p += w }
    }
    if (p + len - 1 > e) return 0
    if (tag == 2) { if (!sig(p, p + len - 1, where)) return 0 }
    else if (tag == 13) emit(str(p, p + len - 1), where)
    else if (tag != 4 && tag != 6 && tag != 12 && tag != 14 && tag != 17) return 0
    p += len
  }
  return 1
}
function sshstrings(p, e, where,   len, s) {
  while (p <= e) {
    if (p + 3 > e) return 0
    len = num(p, 4); p += 4
    if (p + len - 1 > e) return 0
    s = str(p, p + len - 1)
    if (s ~ /^[ -~]*$/ && s ~ /@/ && s !~ /^[a-z0-9.-]+@openssh[.]com$/) emit(s, where)
    p += len
  }
  return 1
}
# An SSH certificate (PROTOCOL.certkeys), field by field: its key id and principals are judged as
# identities, and its key type and extension names (`…@openssh.com`) are not. Read as printable runs,
# the key type `ssh-ed25519-cert-v01@openssh.com` would be an address, and every certificate refused.
function sshfield(p, e,   len) {
  if (p + 3 > e) return -1
  len = num(p, 4)
  return (p + 3 + len > e) ? -1 : p + 4 + len
}
function sshprincipals(p, e, where,   len, s) {
  while (p <= e) {
    if (p + 3 > e) return 0
    len = num(p, 4); p += 4
    if (p + len - 1 > e) return 0
    s = str(p, p + len - 1)
    if (s ~ /@/) emit(s, where)
    p += len
  }
  return 1
}
# (name, data) pairs; data is empty or a string holding the value. A name is a name, never an
# identity (GitHub's SSH CA names an extension `login@github.com`); a value holding an `@` is judged.
function sshopts(p, e, where,   len, s) {
  while (p <= e) {
    if (p + 3 > e) return 0
    len = num(p, 4); p += 4; if (p + len - 1 > e) return 0
    p += len
    if (p + 3 > e) return 0
    len = num(p, 4); p += 4; if (p + len - 1 > e) return 0
    if (len >= 4 && num(p, 4) == len - 4) s = str(p + 4, p + len - 1)
    else s = str(p, p + len - 1)
    if (s ~ /@/) emit(s, where)
    p += len
  }
  return 1
}
function sshkey(p, e, where,   len, t, q0, q1, s) {
  if (!sshstrings(p, e, where)) return 0
  len = num(p, 4); t = str(p + 4, p + 3 + len)
  if (t !~ /^sk-/) return 1
  while (p <= e) { len = num(p, 4); q0 = p + 4; q1 = p + 3 + len; p = q1 + 1 }
  s = str(q0, q1); if (s ~ /@/) emit(s, where)
  return 1
}
function sshcert(p, e, where,   len, t, n, k, q, q0) {
  if (p + 3 > e) return 0
  len = num(p, 4); if (p + 3 + len > e) return 0
  t = str(p + 4, p + 3 + len); p += 4 + len
  if (t ~ /^ssh-ed25519-cert/) n = 2
  else if (t ~ /^sk-ssh-ed25519-cert/) n = 3
  else if (t ~ /^ecdsa-sha2-[a-z0-9]+-cert/ || t ~ /^ssh-rsa-cert/) n = 3
  else if (t ~ /^sk-ecdsa-sha2-[a-z0-9]+-cert/) n = 4
  else if (t ~ /^ssh-dss-cert/) n = 5
  else return 0
  for (k = 1; k <= n; k++) {
    q0 = p; p = sshfield(p, e); if (p < 0) return 0
    if (k == n && t ~ /^sk-/) { q = str(q0 + 4, p - 1); if (q ~ /@/) emit(q, where) }
  }
  p += 12
  if (p + 3 > e) return 0
  len = num(p, 4); p += 4; if (p + len - 1 > e) return 0
  if (len > 0) { q = str(p, p + len - 1); if (q ~ /@/) emit(q, where) }
  p += len
  if (p + 3 > e) return 0
  len = num(p, 4); p += 4; if (p + len - 1 > e || !sshprincipals(p, p + len - 1, where)) return 0
  p += len + 16
  for (k = 1; k <= 2; k++) {
    if (p + 3 > e) return 0
    len = num(p, 4); p += 4; if (p + len - 1 > e || !sshopts(p, p + len - 1, where)) return 0
    p += len
  }
  for (k = 1; k <= 3; k++) { p = sshfield(p, e); if (p < 0) return 0 }
  return p == e + 1
}
function ssh(e, where,   p, i, len) {
  if (e < 10 || str(1, 6) != "SSHSIG") return 0
  p = 11
  for (i = 1; i <= 5; i++) {
    if (p + 3 > e) return 0
    len = num(p, 4); p += 4
    if (p + len - 1 > e) return 0
    if (i == 1) {
      if (len >= 4 && num(p, 4) <= len - 4 && str(p + 4, p + 3 + num(p, 4)) ~ /-cert-/) { if (!sshcert(p, p + len - 1, where)) return 0 }
      else if (!sshkey(p, p + len - 1, where)) return 0
    } else if (i < 5 && str(p, p + len - 1) ~ /@/) emit(str(p, p + len - 1), where)
    p += len
  }
  return p == e + 1
}
# Each line is read as git reads it, a trailing `\r` and spaces dropped and a BEGIN line matched by
# its prefix; a line after the checksum (`=…`) or after base64 padding makes it unreadable; in a `gpgsig` value (`required`) a line outside an armor block is judged too, and one
# with no `@` makes the signature unreadable: the value is armor blocks and nothing else. Before a
# tag's signature is its message, which the message pass reads.
function armor(text, where, required,   L, nl, i, k, ty, body, found, ok, nb, hv, tail, bad) {
  nl = split(text, L, "\n"); found = 0
  for (k = 1; k <= nl; k++) sub(/[ \t\r]+$/, "", L[k])
  for (i = 1; i <= nl; i++) {
    if (!match(L[i], /^-----BEGIN (PGP SIGNATURE|PGP MESSAGE|SSH SIGNATURE|SIGNED MESSAGE)-----/)) {
      if (required && L[i] ~ /@/) emit(L[i], where)
      else if (required && L[i] != "") unreadable(where)
      continue
    }
    ty = substr(L[i], 12, RLENGTH - 16); body = ""; ok = 0; found++; tail = 0; bad = 0
    for (i++; i <= nl; i++) {
      if (index(L[i], "-----END " ty "-----") == 1) { ok = 1; break }
      if (L[i] ~ /^=/) { if (tail == 2) bad = 1; tail = 2 }
      else if (tail && L[i] != "") bad = 1
      else if (L[i] ~ "^[A-Za-z0-9+/=]+$") { body = body L[i] "\n"; if (L[i] ~ /=/) tail = 1 }
      else if (L[i] ~ /@/) { hv = L[i]; sub(/^[^:]*:[ ]*/, "", hv); emit(hv, where) }
    }
    nb = (ok && !bad) ? decode(body) : -1
    if (nb <= 0) { unreadable(where); continue }
    if (ty ~ /^PGP/) ok = pgp(1, nb, where)
    else if (ty == "SSH SIGNATURE") ok = ssh(nb, where)
    else ok = (der(1, nb, where, 0) == nb + 1)
    if (!ok) unreadable(where)
  }
  if (required && !found) unreadable(where)
}
function object(text, otyp, osha, where, name, top,   L, nl, i, hn, hv, sp, body, j, target) {
  nl = split(text, L, "\n"); i = 1
  while (i <= nl && L[i] != "") {
    hn = L[i]; sp = index(hn, " "); hv = (sp && sp < length(hn)) ? substr(hn, sp + 1) : ""; hn = (sp > 1) ? substr(hn, 1, sp - 1) : (sp ? "" : hn)
    for (i++; i <= nl && L[i] ~ /^ /; i++) hv = hv "\n" (length(L[i]) > 1 ? substr(L[i], 2) : "")
    if (mode == "nested") {
      if (hn == "object") target = hv
      else if (hn == "type" && hv == "tag" && top) print target
    } else if (hn == "mergetag") {
      object(hv, "tag", osha, "the mergetag in commit " osha, "mergetag-message/" osha "-" (++MT), 0)
    } else if (mode != "id") {
      continue
    } else if (hn == "author" || hn == "committer" || hn == "tagger") {
      sub(/ [0-9]+ [-+][0-9][0-9][0-9][0-9]$/, "", hv); out(hv, where)
    } else if (hn == "gpgsig" || hn == "gpgsig-sha256") {
      armor(hv, "the signature of " where, 1)
    } else if ((hn " " hv) ~ /@/ && !shaped(hn, hv)) {
      out(hn " <" hv ">", where)
    }
  }
  if (otyp != "tag") return
  body = ""
  for (j = i + 1; j <= nl; j++) body = body L[j] "\n"
  if (mode == "msg") printf "%s %s\n%s", n, name, body
  else if (mode == "id") armor(body, "the signature of " where, 0)
}
function flush() {
  if (typ == "commit") object(buf, typ, sha, "commit " sha, "", 1)
  else if (typ == "tag") object(buf, typ, sha, "tag " sha, "tag-message/" sha, 1)
  buf = ""; typ = ""
}
BEGIN { b64init(); buf = ""; typ = ""; sha = ""; MT = 0 }
NF == 3 && $1 == n { flush(); sha = $2; typ = $3; next }
{ buf = buf $0 "\n" }
END { flush() }
endef
unexport gitleaks_objects_awk

# luxarch:gitleaks-context asset v4 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit gitleaks-context`.
# ── The gitleaks block's build-context stager: what each image build would send, laid out and copied ──
# Emitted by `luxarch --emit gitleaks-context`. Paste it into the Makefile directly BELOW the
# gitleaks-objects block: the gitleaks block's working-tree pass runs this program, and refuses when it
# is missing. It is its own block because it is its own domain (BuildKit's ignore matcher), and the
# gitleaks block with it inline was past the 1500 lines an emitted file may hold.
# One process (python3 in the luxlint image, no network): `farm` lays out a link for each path in
# `cand` (a `dir/` entry: every file under it) for BuildKit to judge, only where one of the builds in
# `ctx` would send it (each build's own ignore file, read as BuildKit reads it, a directory it leaves
# out whole never walked; an ignore file holding an escape or a class `kind` does not read, or a byte
# outside printable ASCII, is not read here, so every path in that context is laid out), and `copy`
# copies each path in `sent` out of the checkout, a link as a link and a file with its NUL bytes
# stripped, below one empty line: gitleaks drops a file, and says nothing, when its first bytes are
# those of a program, a PDF or another binary type (so a finding's line reads one higher than the
# file's). Paths are bytes end to end.
# The builds this makefile's image block declares, one `<context><TAB><Dockerfile>` line each, for
# the working-tree pass: each image of IMAGES (or the one image) by the build core's `img_context` and
# `img_dockerfile`, the mirror when MIRROR_VERSION is set, and each `--build-context <name>=<dir>` in
# BUILD_ARGS (a named context reads its own `.dockerignore`, so its Dockerfile field is empty).
override gitleaks_q = '$(subst ','\'',$(1))'
override gitleaks_pair = printf '%s\t%s\n' $(call gitleaks_q,$(call img_context,$(1))) $(call gitleaks_q,$(call img_dockerfile,$(1)));
override gitleaks_named = $(patsubst --build-context=%,%,$(filter --build-context=%,$(BUILD_ARGS))) $(patsubst --build-context:NEXT:%,%,$(filter --build-context:NEXT:%,$(join $(BUILD_ARGS),$(addprefix :NEXT:,$(wordlist 2,$(words $(BUILD_ARGS)),$(BUILD_ARGS))))))
override gitleaks_declared = $(if $(value img_context),$(if $(IMAGE_LIST),$(foreach n,$(IMAGE_LIST),$(call gitleaks_pair,$(n))),$(call gitleaks_pair,))$(if $(strip $(MIRROR_VERSION)),$(call gitleaks_pair,MIRROR)))$(foreach x,$(strip $(gitleaks_named)),printf '%s\t\n' $(call gitleaks_q,$(patsubst $(firstword $(subst =, ,$(x)))=%,%,$(x)));)
unexport gitleaks_q gitleaks_pair gitleaks_named gitleaks_declared
override define gitleaks_context_py
import os, sys
mode, w, d = sys.argv[1], os.fsencode(sys.argv[2]), os.fsencode(sys.argv[3])
def names(f):
    with open(os.path.join(d, f), "rb") as h:
        return [n for n in h.read().split(b"\n") if n]
def entry(p):
    return os.path.islink(p) or os.path.isfile(p)
if mode == "farm":
    import posixpath, re
    def dec(b):
        return b.decode("utf-8", "surrogateescape")
    def clean(p):  # Go's filepath.Clean on a slash path
        p = posixpath.normpath(p)
        return p[1:] if p.startswith("//") else p
    def kind(p):
        # moby patternmatcher Pattern.compile. A `\` escapes one punctuation character and a `[...]` class
        # holds no `[`, `*`, `?` or `\`; any other escape or class raises ValueError (not judged here)
        reg, k, i, n = "^", "exact", 0, 0
        while i < len(p):
            ch, i, n = p[i], i + 1, n + 1
            if ch == "\\":
                if i >= len(p) or p[i].isalnum() or not p[i].isprintable():
                    raise ValueError(p)
                reg, k, i = reg + "\\" + p[i], "regexp", i + 1
            elif ch == "[":
                j = p.find("]", i)
                body = p[i:j] if j > 0 else ""
                if not body.lstrip("^") or re.search(r"[\[*?\\]", body):
                    raise ValueError(p)
                reg, k, i = reg + "[" + re.sub(r"([.+()|{}$])", r"\\\1", body) + "]", "regexp", j + 1
            elif ch == "]":
                raise ValueError(p)
            elif ch == "*" and p[i:i + 1] == "*":
                i += 2 if p[i + 1:i + 2] == "/" else 1
                if i < len(p) or k != "exact":
                    reg, k = reg + ("(.*/)?" if i < len(p) else ".*"), "regexp"
                k = "suffix" if n == 1 else k if i < len(p) or k != "exact" else "prefix"
            elif ch in "*?":
                reg, k = reg + ("[^/]*" if ch == "*" else "[^/]"), "regexp"
            else:  # Go leaves `^` unescaped: in a regexp pattern it anchors, as in Python
                reg += ch if ch == "^" else re.escape(ch)
        rx = re.compile(reg + r"\Z")
        return {"exact": lambda s: s == p, "prefix": lambda s: s.startswith(p[:-2]),
                "suffix": lambda s: s.endswith(p[2:]) or (p[2:3] == "/" and s == p[3:]),
                "regexp": lambda s: rx.match(s) is not None}[k]
    class Ignore:
        # one build's ignore file as BuildKit applies it: moby ignorefile.ReadAll and patternmatcher.New,
        # each path matched with its directory's results (MatchesUsingParentResults), and an excluded
        # directory left out whole when no exception can reach into it (fsutil filterFS.Walk)
        def __init__(self, pats):
            bare = [(e, p.removesuffix("/**").removesuffix("/*")) for e, _m, p in pats]
            self.pats, self.memo, self.exc = pats, {}, [p + "/" for e, p in bare if e]
            self.prefix = not any(e and re.search(r"[*?^\[\]\\]", p) for e, p in bare)
        def judge(self, path, parent):
            hit, info = False, [False] * len(self.pats)
            for j, (e, m, _p) in enumerate(self.pats):
                got = parent[j] if parent else False
                if not got and e == hit:
                    up = path.split("/")
                    got = m(path) or (not parent and any(m("/".join(up[:k])) for k in range(1, len(up))))
                info[j] = got
                hit = not e if got else hit
            return hit, info
        def skipped(self, dp):
            if dp not in self.memo:
                up = dp.rpartition("/")[0]
                gone, info = self.skipped(up) if up else (False, None)
                if not gone:
                    hit, info = self.judge(dp, info)
                    gone = hit and self.prefix and not any(x.startswith(dp + "/") for x in self.exc)
                self.memo[dp] = (gone, info)
            return self.memo[dp]
        def sends(self, path):
            up = path.rpartition("/")[0]
            gone, info = self.skipped(up) if up else (False, None)
            return not gone and not self.judge(path, info)[0]
    def ignore(b):
        # None where this cannot judge as BuildKit does (an escape or class `kind` does not read, a byte
        # outside printable ASCII, an over-long line, a bare `!`): every path in that context is laid out
        try:
            t, pats = b.decode("ascii"), []
            if re.search(r"[\x00-\x08\x0e-\x1f\x7f]|[^\n]{60000}", t):
                return None
            for ln in t.split("\n"):
                ln = ln.removesuffix("\r")
                if ln.startswith("#") or not ln.strip():
                    continue
                inv = ln.strip().startswith("!")
                ln = ln.strip()[1:].strip() if inv else ln.strip()
                ln = clean(ln) if ln else ln
                ln = clean(("!" if inv else "") + (ln[1:] if len(ln) > 1 and ln.startswith("/") else ln))
                if ln == "!":
                    return None
                e = ln.startswith("!")
                pats.append((e, kind(ln[e:]), ln[e:]))
        except (UnicodeDecodeError, ValueError, re.error):
            return None
        return Ignore(pats)
    # each build this pass stages: `<n> TAB <context> TAB <ignore file>`, its ignore file copied to ig/<n>
    ctx = []
    for ln in names(b"ctx"):
        n, c = ln.split(b"\t")[:2]
        with open(os.path.join(d, b"ig", n), "rb") as h:
            ctx.append((clean(dec(c)), ignore(h.read())))
    def inside(p, c):
        return p if c == "." else p[len(c) + 1:] if p.startswith(c + "/") else None
    def reaches(dp):  # a build sends something under the directory dp, or its context lies below it
        return any(c == dp or c.startswith(dp + "/") if (r := inside(dp, c)) is None else ig is None or not ig.skipped(r)[0] for c, ig in ctx)
    def sent(p):
        return any((r := inside(p, c)) is not None and (ig is None or ig.sends(r)) for c, ig in ctx)
    for p in names(b"cand"):
        src, got, s = os.path.join(w, p.rstrip(b"/")), [], dec(p.rstrip(b"/"))
        if p.endswith(b"/") and reaches(s):
            for here, dirs, files in os.walk(src):
                at = dec(os.path.relpath(here, w))
                dirs[:] = [n for n in dirs if os.path.islink(os.path.join(here, n)) or reaches(at + "/" + dec(n))]
                got += [os.path.relpath(os.path.join(here, n), w) for n in files + dirs if entry(os.path.join(here, n)) and sent(at + "/" + dec(n))]
        elif not p.endswith(b"/") and entry(src) and sent(s):
            got.append(p)
        for q in got:
            if b"\n" in q:
                print("REFUSING: a path in the working tree holds a newline, which this scan cannot name: rename it.")
                sys.exit(1)
            dst = os.path.join(d, b"s", q)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if not os.path.lexists(dst):
                os.symlink(b"-", dst)
elif mode == "copy":
    for p in names(b"sent"):
        src, dst = os.path.join(w, p), os.path.join(d, b"t", p)
        if not entry(src):
            continue
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        if os.path.islink(src):
            os.symlink(os.readlink(src), dst)
            continue
        with open(src, "rb") as i, open(dst, "wb") as o:
            o.write(b"\n")
            for chunk in iter(lambda: i.read(1 << 20), b""):
                o.write(chunk.replace(b"\0", b""))
endef
unexport gitleaks_context_py
# The rest of the gitleaks block's `builds` reader (its `gitleaks_stage_py` runs this after its own
# text, in the same scope): which goals may build, by make's database; asking each of them, and each
# sub-make, as a dry run; and printing what was read.
override define gitleaks_asker_py
    # each dry run has this long to answer, however many there are: one that runs out of it says
    # nothing of its recipe, so the reading stops there and says so (exit 3, which fails the leg),
    # never that a build context cannot be read
    dry_limit = 300
    drop = [os.geteuid() == 0]
    # `$(MAKE)` is `make GITLEAKS_ENV=<hex>`: the environment make hands that line (its exports, the
    # target's own included), so a sub-make is asked under the variables it would get
    submk = "GITLEAKS_SUBMAKE=make GITLEAKS_ENV=$(shell env -0 | od -An -v -tx1 | tr -d ' \\n')"
    def run(args, cwd, rel, more=None, cvars=()):
        a = ["make", *args, *cvars, submk, "CURDIR=" + posixpath.join(wr, rel).rstrip("/")]
        kw = dict(cwd=cwd, env={**env, **(more or {})}, capture_output=True, text=True, errors="surrogateescape", timeout=dry_limit, check=False)
        try:
            if drop[0]:
                try:
                    return subprocess.run(a, user=65534, group=65534, extra_groups=[], **kw)
                except PermissionError:
                    drop[0] = False
            return subprocess.run(a, **kw)
        except subprocess.TimeoutExpired:
            asked_for = " ".join(x for i, x in enumerate(args) if x != "-o" and args[i - 1 : i] != ["-o"])
            sys.stderr.write("REFUSING: the dry runs ran out of time: `make " + asked_for + "` in " + rel + " did not finish in "
                             + str(dry_limit) + " s. This machine is too loaded to ask make what the makefiles build, or a $(shell) "
                             "they run as they are read does not end. Nothing was judged about any build: run it again when the machine is free.\n")
            sys.stderr.flush()
            os._exit(3)
    buildy = re.compile(r"\b(?:docker|podman)\b(?![ \t]+(?:" + "|".join(runs | {"login", "logout", "info", "version"}) + r")\b)|\b(?:buildx|g?make)\b|GITLEAKS_SUBMAKE|\$[({](?:shell|eval)\b|\$[({]\$")
    def builder(db):
        # which goals may build, by make's database: a recipe, its prerequisites' (explicit, pattern or
        # `.DEFAULT`), and every variable they reference, followed to the end, naming docker or podman
        # (but for a subcommand that builds nothing: run, push, login), buildx or make; `$(shell)`,
        # `$(eval)`, a computed name and a second expansion count as naming one
        vals, rules = {}, {}
        for m in re.finditer(r"(?m)^(?:# )?(?:[^#\s:]+: )?(?:override |export )?([^\s=:#]+) (?::{1,3}|\+|\?|!)?= ?(.*)$", db):
            vals.setdefault(m.group(1), []).append(m.group(2))
        for m in re.finditer(r"(?ms)^define (\S+)\n(.*?)^endef$", db):
            vals.setdefault(m.group(1), []).append(m.group(2))
        def taints(text):
            todo, seen = [text], set()
            while todo:
                t = todo.pop()
                if buildy.search(t):
                    return True
                for a, b in re.findall(r"\$[({]\s*(?:call\s+|value\s+)?([^\s:,=()${}]+)|\$([A-Za-z0-9_])", t):
                    if (a or b) not in seen:
                        seen.add(a or b)
                        todo += vals.get(a or b, [])
            return False
        files, pats = db.split("\n# Files\n", 1)[1], []
        imp = db.split("\n# Implicit Rules\n", 1)[1].split("\n# Files\n", 1)[0] if "\n# Implicit Rules\n" in db else ""
        for sect, into in ((files, None), (imp, pats)):
            for blk in sect.split("\n\n"):
                line0, has, rec = block(blk)
                m = rule.match(line0)
                if m:
                    head = (line0[m.end():].split(";", 1) + [""])[:2]
                    dirty = rec is None or taints(rec + head[1]) or "$" in head[0]
                    for t in m.group(1).split():
                        if into is None:
                            rules.setdefault(t, []).append((head[0].replace("|", " ").split(), dirty, has))
                        else:
                            pats.append((t, dirty))
        dflt = any(d for _p, d, _h in rules.get(".DEFAULT", []))
        memo = {}
        def builds(g):
            if g not in memo:
                memo[g] = False
                rs = rules.get(g, [])
                if not any(h for _p, _d, h in rs):  # no recipe of its own: make runs a pattern rule's or .DEFAULT's
                    memo[g] = dflt or any(d for p, d in pats if re.fullmatch(re.escape(p).replace("%", ".*", 1), g))
                memo[g] = memo[g] or any(d or any(builds(x) for x in ps) for ps, d, _h in rs)
            return memo[g]
        return builds
    dummy, sentinel, truthy = "gitleaks-default-goal", "gitleaks-unread-value", ("", "1", "t", "T", "TRUE", "true", "True")
    with open(os.path.join(d, b"bk") if os.path.isfile(os.path.join(d, b"bk")) else os.devnull, "rb") as h:
        ubk = h.read().decode("utf-8", "surrogateescape")
    def database(args, cwd, rel, hold, more, cv):
        # make's database, each makefile a rewritten copy (`hold` gains them); None, unread, where it
        # cannot be read or make generates a makefile the checkout lacks (its recipe writes nothing here)
        try:
            for k in (0, 1):
                db = run(["-qpR", "--debug=m", *hold, *args, "__gitleaks_no_such_target__"], cwd, rel, more, cv).stdout
                listed_mk = re.search(r"(?m)^MAKEFILE_LIST :?= ?(.*)$", db)
                mklist = shlex.split(listed_mk.group(1)) if listed_mk else []
                if not listed_mk or not all(own_copy(os.path.join(cwd, m)) for m in mklist):
                    unread("")
                    return None
            hold += [y for m in mklist for y in ("-o", m)]
        except (OSError, ValueError):
            unread("")
            return None
        made = [m for m in re.findall(r"Must remake target '([^']*)'", db.split("Updating goal targets", 1)[0]) if not os.path.exists(os.path.join(cwd, m))
                and "#  recipe to execute" in (re.search(r"(?ms)^" + re.escape(m) + r":.*?(?:\n\n|\Z)", db.split("\n# Files\n", 1)[-1]) or re.match("", "")).group(0)]
        if "\n# Files\n" not in db or made:
            was = whence[0]
            whence[0] += " (make remakes " + made[0] + " as it reads the makefiles)" if made else ""
            unread("")
            whence[0] = was
            return None
        m = re.search(r"(?m)^DOCKER_BUILDKIT :?= ?(.*)$", db)
        legacy_env[0] = ubk not in truthy or m is not None and m.group(1).strip() not in truthy
        return db
    norule = re.compile(r"(?:\S+: )?\*\*\* No rule to make target '([^']*)'\.(?:  Stop\.)?")
    flagword = re.compile(r"\b(?:MAKEFLAGS|MFLAGS|MAKEOVERRIDES|GNUMAKEFLAGS)\b")
    flag_memo = {}
    def reads_flags(ctx):
        # a recipe this run reaches that is not written in an image or artifact-image block, or a
        # variable it references followed to the end, names make's own flags: it can print a line only
        # under `--trace` (a line printed as make reads the makefiles is followed by make's own trace
        # before any recipe, so it moves no recipe's place)
        if ctx is None:
            return True
        db, cwd, goals = ctx
        if (db, cwd, tuple(goals)) not in flag_memo:
            pre, where, _tv, _pv = db_graph(db)
            vals, recs = {}, {}
            for m in re.finditer(r"(?m)^(?:# )?(?:[^#\s:]+: )?(?:override |export )?([^\s=:#]+) (?::{1,3}|\+|\?|!)?= ?(.*)$", db):
                vals.setdefault(m.group(1), []).append(m.group(2))
            for m in re.finditer(r"(?ms)^define (\S+)\n(.*?)^endef$", db):
                vals.setdefault(m.group(1), []).append(m.group(2))
            for blk in db.split("\n# Files\n", 1)[-1].split("\n\n"):
                line0, _has, rec = block(blk)
                m = rule.match(line0)
                for t in m.group(1).split() if m and rec else ():
                    recs.setdefault(t, []).append(rec + line0[m.end():])
            reach, todo = set(), list(goals)
            while todo:
                x = todo.pop()
                if x not in reach:
                    reach.add(x)
                    todo += pre.get(x, ())
            def names_flags(text):
                todo, seen = [text], set()
                while todo:
                    s = todo.pop()
                    if flagword.search(s):
                        return True
                    for a, b in re.findall(r"\$[({]\s*(?:call\s+|value\s+)?([^\s:,=()${}]+)|\$([A-Za-z0-9_])", s):
                        if (a or b) not in seen:
                            seen.add(a or b)
                            todo += vals.get(a or b, [])
                return False
            flag_memo[(db, cwd, tuple(goals))] = any(
                names_flags(r) for t in reach for r in recs.get(t, ())
                if not any(emitted_at(cwd, F, N) for F, N in where.get(t, ())))
        return flag_memo[(db, cwd, tuple(goals))]
    def dry(q, rel, one1, label, is_default=False, goals=(), ctx=None, alone=None):
        # one dry run, read; one make stopped (an `$(error)`, a prerequisite no rule makes) printed part
        # of what it runs, so it is unread, named, as is a `.DEFAULT` build from the goal's name.
        # Each recipe it prints is read on its own, under the place `--trace` names for it, with the
        # emitted blocks it is written in (ctx: the database, directory and goals asked). A recipe
        # prints text too, a line shaped like a trace among it, so before any recipe is credited the
        # same dry run is asked without `--trace` (alone()): a line it prints that is shaped like a
        # trace is a recipe's own, and then nothing in this run is credited (every build in the copy
        # is read as the repo's). A recipe can print such a line only under `--trace` by reading make's
        # flags, so neither is anything credited where a recipe this run reaches outside the blocks
        # reads them (reads_flags)
        whence[0] = label
        if q is None:
            unread("")
            return
        f0, n0 = set(found), len(submakes)
        segs, key, buf = [], None, []
        for ln in q.stdout.split("\n"):
            m = traced.fullmatch(ln)
            if m:
                segs.append((key, buf))
                key, buf = (m.group(1), int(m.group(2)), m.group(3)), []
            else:
                buf.append(ln)
        segs.append((key, buf))
        segs = [(k, b) for k, b in segs if "".join(b).strip()]
        credit = [credited(ctx, key) for key, _b in segs]
        if any(credit):
            p = alone() if alone is not None else None
            if p is None or any(traced.fullmatch(x) for x in p.stdout.split("\n")) or reads_flags(ctx):
                credit = [frozenset()] * len(segs)
        for (key, buf), c in zip(segs, credit):
            emit[0] = c
            commands("\n".join(buf), rel, one1)
        emit[0] = frozenset()
        if is_default and (any(dummy in "\t".join(x) for x in found - f0) or any(dummy in str(s[:3]) for s in submakes[n0:])):
            found.intersection_update(f0)
            del submakes[n0:]
            whence[0] = label + " (its recipe builds from the goal's name)"
            unread("")
        # a goal with no rule at all runs nothing, there as here (`$(MAKE) smoke` with no smoke block)
        err = [x.strip() for x in (q.stderr or "").splitlines() if "***" in x]
        if q.returncode != 0 and not (err and all((m := norule.fullmatch(x)) and m.group(1) in goals for x in err)):
            whence[0] = label + " (its dry run failed: " + (err[-1] if err else "make exited " + str(q.returncode))[:200] + ")"
            unread("")
    def asked(fn):
        # what fn adds to the builds read and the sub-makes queued, taken back out
        f0, n0 = set(found), len(submakes)
        fn()
        got, subs = found - f0, submakes[n0:]
        found.intersection_update(f0)
        del submakes[n0:]
        return got, subs
    for dd in sorted(need, key=len):
        r0 = dd[len(wr):].lstrip("/")
        names = set(os.listdir(top + dd[len(wr):]))
        ent = next((n for n in ents if n in names), None)
        if ent is None or posixpath.join(r0, ent) not in listed:
            continue
        cwd = top + dd[len(wr):]
        rel = dd[len(wr):].lstrip("/") or "."
        whence[0] = posixpath.join(r0, ent)
        hold = [y for m in sorted(mks) if not os.path.relpath(m, dd).startswith("..") for y in ("-o", os.path.relpath(m, dd))]
        hold += [y for g in mine for y in ("-o", g)]
        mk = whence[0]
        db = database(["-f", ent], cwd, rel, hold, {}, ())
        if db is None:
            continue
        goals, one1 = goals_of(db, mk), oneshell(db)
        parent[0] = {"cwd": cwd, "rel": rel, "args": ("-f", ent), "env": {}, "cvars": {}, "hold": tuple(hold),
                     "files": (rel_of(ent, rel),)}
        # every goal on its own (MAKECMDGOALS is that goal alone), the default goal with none, and
        # a name no rule makes when `.DEFAULT` has a recipe; only a goal whose recipes may build is asked
        dg, builds = re.search(r"(?m)^\.DEFAULT_GOAL :?= ?(\S.*)$", db), builder(db)
        asks = ([None] if dg and builds(dg.group(1).strip()) else []) + [g for g in goals if builds(g)]
        asks += [dummy] if builds(dummy) and re.search(r"(?m)^\.DEFAULT:.*\n(?:#.*\n)*?#  recipe to execute", db.split("\n# Files\n", 1)[1]) else []
        def one(g, cwd=cwd, rel=rel, ent=ent, hold=hold, trace=True):
            try:
                return run(["-n", "-B", *(["--trace"] if trace else []), "--no-print-directory", *hold, "-f", ent, *([g] if g else [])], cwd, rel)
            except OSError:
                return None
        with ThreadPoolExecutor(max_workers=8) as pool:
            for g, q in zip(asks, pool.map(one, asks)):
                dry(q, rel, one1, mk + ": " + (".DEFAULT" if g == dummy else g or "(its default goal)"), g == dummy, [g],
                    None if g == dummy else (db, cwd, [g] if g else [dg.group(1).strip()] if dg else []), lambda g=g: one(g, trace=False))
    # each sub-make a recipe runs (`$(MAKE) -f docker.mk image`, `$(MAKE) -C dir`), asked for the
    # builds of the goals it is given, in the directory it runs in; one it cannot ask is unread
    while submakes:
        base, fs, gs, cv, ev, fl, unk, via = submakes.pop(0)
        if (base, fs, gs, cv, ev, fl) in made_subs:
            continue
        made_subs.add((base, fs, gs, cv, ev, fl))
        whence[0] = via + " (make -C " + " ".join([base, *(y for f in fs for y in ("-f", f)), *fl, *gs, *(c for _, c in cv)]) + ")"
        here = posixpath.normpath(posixpath.join(top, base))
        # a directory or makefile the checkout does not hold (one a recipe makes as it runs), one
        # outside it, and more sub-makes than a real tree runs, are unread
        if base.startswith(("/", "..")) or here != top and not here.startswith(top + "/") or len(made_subs) > 200 or not (
                os.path.isdir(os.path.join(wr, base)) and all(os.path.lexists(os.path.join(wr, f)) for f in fs)
                and all(own_copy(os.path.join(top, f)) for f in fs)):
            unread("")
            continue
        args = [y for f in fs for y in ("-f", posixpath.relpath(f, base))] + list(fl)
        def sub(cvd, envd, base=base, here=here, args=args, gs=gs, fs=fs, lab=whence[0]):
            hold = [y for f in fs for y in ("-o", posixpath.relpath(f, base))] + [y for g in mine for y in ("-o", g)]
            cvl, whence[0] = tuple(cvd.values()), lab
            db = database(args, here, base, hold, envd, cvl)
            if db is None:
                return
            goals_of(db, via, gs)
            dg, builds = re.search(r"(?m)^\.DEFAULT_GOAL :?= ?(\S.*)$", db), builder(db)
            if not any(builds(g) for g in gs or [dg.group(1).strip() if dg else dummy]):
                return
            parent[0] = {"cwd": here, "rel": base, "args": tuple(args), "env": envd, "cvars": cvd, "hold": tuple(hold), "files": fs}
            legacy_env[0] = legacy_env[0] or envd.get("DOCKER_BUILDKIT", "") not in truthy
            def ask(trace):
                try:
                    return run(["-n", "-k", "-B", *(["--trace"] if trace else []), "--no-print-directory", *hold, *args, *gs], here, base, envd, cvl)
                except OSError:
                    return None
            dry(ask(True), base, oneshell(db), lab, False, gs, (db, here, list(gs) or ([dg.group(1).strip()] if dg else [])), lambda: ask(False))
        cvd, envd = dict(cv), dict(ev)
        if not unk:
            sub(cvd, envd)
            continue
        # a value the shell fills in: asked as a stand-in and with the variable not given at all, and
        # both read; unread where the stand-in reaches a build's context, Dockerfile or a sub-make
        a = asked(lambda: sub({n: (n + "=" + sentinel if n in unk else c) for n, c in cvd.items()}, {k: sentinel if k in unk else v for k, v in envd.items()}))
        b = asked(lambda: sub({n: c for n, c in cvd.items() if n not in unk}, {k: v for k, v in envd.items() if k not in unk}))
        if any(sentinel in "\t".join(x) for x in a[0]) or any(sentinel in str(s[:3]) for s in a[1]):
            unread("")
            continue
        found.update(a[0] | b[0])
        submakes.extend(a[1] + b[1])
    # each Dockerfile the image block declares, as the file it is (`D`), so a recipe's build of it
    # under another spelling is known for a build of it
    declared = os.path.join(d, b"builds")
    with open(declared if os.path.isfile(declared) else os.devnull, "rb") as h:
        for x in h.read().split(b"\n"):
            x = os.fsdecode(x).split("\t")
            if len(x) > 1 and x[1] and not bad(x[1]):
                found.add(("D", real(rel_of(x[1], "."))))
    for f in sorted(found):
        sys.stdout.write("\t".join(f) + "\n")
endef
unexport gitleaks_asker_py

##@ Utilities

clean: ## Clean python/test caches
	find . -type d -name "__pycache__" -exec rm -rf {} + 2>/dev/null || true
	find . -type f -name "*.pyc" -delete 2>/dev/null || true
	rm -rf .pytest_cache/ .mypy_cache/ .ruff_cache/ .coverage htmlcov/

clean-all: clean docker-clean ## Clean caches + local docker image tags
