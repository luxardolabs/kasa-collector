# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

<!-- luxarch:claude-pointer asset v19 - DO NOT edit this marker line; it is how repo.claude_pointer_present knows your copy is current. Re-emit with `luxarch --emit claude-pointer`. -->

## How to work here (fleet conduct — read the standard, not just this block)

**`luxarch --doc FLEET-AGENT-CONDUCT-STANDARD` — read it in full before your first change.** It is the one home for *how* agents work in this fleet. This block is a pointer plus the handful of rules that get broken most; it is not a summary and does not replace reading it.

**`luxarch …` is a Docker image, not a host command.** Run `luxarch --doc X` as `docker run --rm -v <checkout>:/repo -w /repo <image> --doc X`, where `<checkout>` is the absolute path of the checkout you are in, written out (your issue's worktree when you are in one: inside a worktree Claude Code refuses a mount computed at run time, such as `"$PWD"`), and `<image>` is the Makefile's pinned `LUXARCH` image (set from `LUXARCH_VERSION`). There is no host install, and the pinned version is the one this repo's rules and docs match. `luxlint …` and `luxaudit …` are the same, with `LUXLINT` and `LUXAUDIT`.

**Which agent are you?** In a repo that hosts a luxios app (a nested `apps/ios/` with its own `CLAUDE.md`, beside the backend), there are two agents. If this machine has no Docker (`command -v docker` prints nothing), you are that app's agent: read its `CLAUDE.md` first, follow the iOS reading below, and leave the root guard gates (`make check`, the luxarch, luxlint and luxaudit images) to the backend agent. Never look for a Docker binary to install.

**Run `/fleet-start` at the start of every session and after every compact.** It rehydrates from LuxPM and restates the session rules.

**Report the result, not the mountain.** No "heavy", "multi-hour", "the big one", no narrating difficulty. Done + next in one line, with numbers.

**Decide; do not hand back a menu.** Whether to ask the owner is decided by the **class of action**, never by how confident you feel:

- **Ask** — deleting anything; changing scope; a deferral/allowlist/exemption; publishing outward (pushing another repo, a force-push, a history rewrite); a genuine product fork where the choice is taste, not correctness.
- **Do it** — aligning code to a ratified standard or a guard red; anything you have evidence for that is reversible in one commit. The standard already decided; say what you did.
- **Work what you find.** A finding you can fix is fixed in that change, with its test; the only other routes are `/escalate` for another repo's guard or emitted asset and, when it is the owner's call, its own issue filed at once `on_hold` with `waiting_on: "owner: <the question?>"`; never filed `todo` for later, `dropped`, a stated limit, a self-parked `on_hold` or left in chat (the conduct standard, "Work what you find; never defer it").

**Your mandate is one objective unless the owner, or this repo's orchestrator session for them, delegates a queue.** It ends delivered (through `/wrap-up`), blocked, or with a decision needed: report it, then stop. "Continue", "do it" and "yes" grant nothing new (the conduct standard, "Mandate and completion").

**Under a queue mandate, work the guard reds in `luxarch --plan` order. Never ask which family or sweep is next.** The order is decided. An escalation covers ONE site: its family keeps going.

**Check one rule or one file with a targeted run, never a filtered full scan.** `luxarch --rule <id>` runs only the matching rules (exact or substring, repeatable). `luxarch --path <file>` (repeatable: name every file you touched in one run) runs only the per-file rules, on those files alone, in seconds, and says how many whole-tree rules it left out; `--rule <id> --path <file>` shows one rule's sites in that file. The whole repo's per-rule counts are in `.luxarch-status.json` (`make status`). A full scan piped into `grep`, `head` or `tail` is denied by the emitted `targeted-guard-run` hook.

**An owner hold is exactly as wide as the owner said.** "Hold off on X" excludes X and nothing else. It is not permission to pause, ask, or check in about anything outside X. Skip the held family, say so in one line, and keep burning down the rest.

**Under a queue mandate, end every turn that worked guard reds with `reds: N (was M)`**, plus the held families by name. A queue turn that ends on a question while N > 0, outside an ask-class, is the failure this block exists to stop.

When you do ask: **one decision per message**, the evidence that makes it answerable, your recommendation stated as one, and a question answerable in one word. **A recommendation that ends in a menu is not a recommendation** — if you rejected the alternatives, re-offering them asks the owner to redo your analysis.

**Use the fleet skills; don't improvise the procedure.** `/fleet-start` to open a session. `/wrap-up` before you call anything done (tests you saw fail before the fix, every red in touched files, docs, gate, LuxPM closed out, all with evidence). `/adversarial` to have an independent agent attack a change touching auth, tenancy, data, money, secrets or deploys. `/pin-bump` to upgrade the guards. `/escalate` when a guard is wrong. `/release` to cut a release.

**You touched it, you own it.** Edit a file for any reason and it has a mypy, ruff or luxarch red: fix every one in that file, not just yours. Never spend time proving a red predates you; fix it. Test what you changed first. **Before fixing any mypy red, read `luxlint --playbook mypy-sweep` in full.**

**Align or escalate; never route around.** A guard red is fixed by changing the code, or escalated to the guard maintainer as genuinely wrong. Never by an exemption, a `# noqa`, a deferral, or a local config. Verification is not authorization: proving something is unreferenced does not license deleting it.

**Search LuxPM for a file before you change it to clear a red.** `luxpm_list_issues(path="<path>", project=<this repo's project>, sort_by="sequence_id", sort_order="asc", limit=100)` (the `edit-history` hook reads its result and names the next page's call when there is one; on a LuxPM without `path`, `search="<path>"` with every hit read), then `git log -- <file>`. A site that is on hold for someone else (the owner, another agent, a maintainer), in another agent's work, or under an open escalation is skipped and named, never changed. A red moved to another file, or out of a rule's sight, is not fixed: `/wrap-up` compares the whole repo's per-rule counts.

**Escalations go in THIS repo's LuxPM project** — label `fleet-escalation`, title `[<guard> ESCALATION] …`, self-contained enough to forward whole. **Search LuxPM for an existing issue first** (and comment on it if found); filing a new one is pre-authorized. **Never a GitHub issue** — there is no fallback. The maintainer sweeps the label across every project and picks it up where you filed it.

**A red stays RED while its escalation is open.** The fleet does not gate CI on red. A lit red is honest; a silenced one is a lie you will inherit.

**Commit as `luxardolabs`** using the global git config, and never `git -c user.email=…`. No AI attribution in commit messages.

## Project Overview

Kasa Collector is a Python-based data collection service for TP-Link Kasa smart plugs and power strips. It discovers devices on the network, collects energy consumption metrics, stores data in InfluxDB, and provides Grafana dashboards for visualization.

**Version**: see `VERSION` (CalVer `YYYY.0M.MICRO`; the VERSION file is the one version literal) **Python**: 3.14+ with modern Python features **Architecture**: Asynchronous event-driven with comprehensive resource management

## Common Development Commands

### Building and Running

The build/deploy flow follows the Luxardo Labs fleet standard. `VERSION` (repo root) is the source of truth; the `Makefile` drives everything and compose never builds. Run `make help` for the grouped command list.

```bash
# Commit first (both refuse a dirty tree). Build + push THIS commit as :sha-<commit>, pin
# .env.dev to it, restart the dev stack, then `make smoke`: the kasa-collector container must run
# this commit and reach healthy by its own HEALTHCHECK, and app.main / app.health.check must import
# in the production image (no HTTP surface, so SMOKE_URL stays empty). A FAIL fails the deploy.
# `make dev-pin TAG=sha-…` rolls back to a published tag; it refuses anything but `sha-<commit>` or a
# released version (`dev`, `latest` and `candidate-*` move or are unscanned).
make dev-deploy

# Bring the dev stack up on the dev host (DEV_HOST := devhost, an ssh alias) at whatever .env.dev pins
make dev-up          # make dev-logs / make dev-ps / make dev-down — all over ssh to DEV_HOST

# Release (luxarch's image block): refuses a dirty tree, an already-released VERSION, a local
# v<VERSION> tag not at HEAD, and a v<VERSION> missing from origin or pointing at another commit
# there; pushes the multi-arch build ONCE as an unpinned
# :candidate-<commit>, scans each platform BY DIGEST (luxaudit --image-archive refuses on any
# fixable HIGH/CRITICAL), then `imagetools create`s :VERSION from that digest. With
# PUBLIC_REGISTRY=ghcr.io the GitHub Release follows `make release-public`. prod pins TAG=<VERSION> in .env.prod. dev-deploy (publish-sha) scans before it
# pushes too, and publishes a commit's :sha-<commit> once, never rebuilt.
# `make audit`'s image leg is a MONITOR of what the registry already holds — it clears by releasing.
make release
# Copy the released :VERSION to GHCR (ghcr.io/luxardolabs/kasa-collector) by digest, rescanned
make release-public

# Remote prod deploy (luxarch's prod-deploy block; set the collector host explicitly — no fleet
# default). Run from the release's tag, with ENV_FILE=.env in the env file sent (the node keeps it as
# `.env`). The collector serves no HTTP, so its container proves the deploy (PROD_CONTAINERS).
make prod-deploy PROD_NODE=<host>
```

### The stacks — ONE `compose.yml`, six PROFILES

```bash
# collector-only → YOUR external InfluxDB/Grafana (edit .env.prod). The plug-in.
make up                # make down / logs / ps / shell

# dev: the owner's REAL devices + bundled InfluxDB + Grafana, ON THE DEV HOST (DEV_HOST).
# .env.dev sets COMPOSE_PROFILES=collector,bundled. No host port: Grafana is on the dev
# host's dev-edge network, served by name; InfluxDB is at a fixed address on kasa_dev
# (10.210.250.10), which .env.dev's KASA_COLLECTOR_INFLUXDB_URL names.
make dev-up            # make dev-down

# local: real devices + the published InfluxDB + Grafana on THIS machine (.env.local) —
# the stack for anyone running from a clone; profiles collector + local.
make local-up          # make local-down / local-clean / local-logs / local-ps

# demo: FAKE devices + the same published pair (watch it work, no hardware)
make demo-up           # http://localhost:3000 — make demo-down / demo-clean

# test: hardware-free end-to-end (all fake device kinds -> collector -> InfluxDB)
make test-e2e          # builds the images, runs by tag, pass/fail, self-tears-down

# The local/demo ports default to 3000/8086. They are DEPLOYMENT facts: set
# GRAFANA_PORT/INFLUX_PORT in .env.local / .env.demo when another app owns one.
# Compose never builds — `make` builds each image and compose runs it by pinned tag.

# Unit tests + lint. All decoupled from :dev (FLEET-BUILD-DEPLOY-STANDARD): ruff AND mypy
# are mount-only luxlint (the repo installs nothing). `make test` is luxarch's emitted test
# block: the Dockerfile's `test` stage (`production` + dev group) built from source, a
# REAL InfluxDB in an isolated per-run compose project (profile `test`), branch coverage
# ratcheted against [test].coverage_min in .luxlint.toml.
make test              # pytest    make lint   # ruff    make mypy   # types
```

### Development Workflow

Everything runs in containers — there is no host Python/Poetry requirement.

```bash
make lint            # luxlint — ruff/format/docs/secret checks (canonical config, mount-only)
make mypy            # luxlint --mypy — types, mount-only (fleet typed deps baked in the image)
make format          # THE canonical fixer (`luxlint --format`) — autofix + formatter + Markdown,
                     # all from the image, with the same config the checker reads. Never
                     # hand-roll it: an unpinned host formatter drifts from the pinned checker
                     # and applies its default width to a repo that carries no local config.
make test            # pytest in the Dockerfile `test` stage, against a throwaway real InfluxDB it starts and tears down
make poetry-lock     # regenerate poetry.lock (poetry-in-docker)
make gitleaks-staged # secret scan of staged changes (run before git commit)
make hooks           # one-time: install the pre-commit secret-scan hook (core.hooksPath)

docker logs kasa-collector          # view logs
make dev-shell                      # shell into the running container
```

## Architecture Overview

The application uses an asynchronous event-driven architecture with these key components:

1. **Main Orchestrator** (`app/main.py`) - Manages all components and the main event loop
1. **Device Manager** (`app/collector/device_manager.py`) - Handles device discovery and tracking
1. **Kasa API** (`app/collector/kasa_api.py`) - Wrapper for communicating with Kasa devices
1. **Poller** (`app/collector/poller.py`) - Periodic data collection with two intervals:
   - Energy meter data (15 seconds)
   - System information (60 seconds)
1. **InfluxDB Storage** (`app/storage/influxdb.py`) - Persists time-series data
1. **Configuration** (`app/core/config.py`) - Environment-based configuration management
1. **Health Check** (`app/health/check.py`) - the health verdict; `app/health/liveness.py` publishes it to `/tmp/alive` every 10 s for the image's `HEALTHCHECK` (luxarch's `scripts/healthcheck.py`)

## Key Configuration

All configuration is done through environment variables. Key settings include:

- **InfluxDB**: `KASA_COLLECTOR_INFLUXDB_URL`, `KASA_COLLECTOR_INFLUXDB_TOKEN`, `KASA_COLLECTOR_INFLUXDB_ORG`, `KASA_COLLECTOR_INFLUXDB_BUCKET`
- **Discovery**: `KASA_COLLECTOR_ENABLE_AUTO_DISCOVERY`, `KASA_COLLECTOR_DEVICE_DISCOVERY_INTERVAL`
- **Data Collection**: `KASA_COLLECTOR_DATA_FETCH_INTERVAL`, `KASA_COLLECTOR_SYSINFO_FETCH_INTERVAL`
- **Authentication**: `KASA_COLLECTOR_TPLINK_USERNAME`, `KASA_COLLECTOR_TPLINK_PASSWORD`
- **Operational Timeouts**: `KASA_COLLECTOR_TRANSPORT_CLEANUP_TIMEOUT`, `KASA_COLLECTOR_SHUTDOWN_TIMEOUT`, `KASA_COLLECTOR_DNS_CACHE_TTL`, `KASA_COLLECTOR_MAX_RETRY_DELAY`
- **Health Check**: `KASA_COLLECTOR_HEALTH_CHECK_MAX_AGE`
- **Container logs** (compose, not the app): one `x-logging` block on every deployed service, its values literal (json-file, 10m × 5; `repo.compose_logs_bounded`)
- **Bundled stack**: `GRAFANA_INFLUX_PASSWORD`, Grafana's read-only InfluxDB sign-in, created by `ops/influxdb/init-dbrp.sh` on InfluxDB's first start (an older volume needs it created once: docs/troubleshooting.md)

## Important Notes

- The application requires host networking for device discovery
- Data is stored both in InfluxDB and optionally as `.jsonl` files in `/app/output` (bind-mounted)
- Docker health check included for container orchestration (no web server required)
- At startup the collector waits up to 60 s for InfluxDB (`CONNECT_WINDOW_SECONDS` in `app/storage/influxdb.py`, retries capped by `KASA_COLLECTOR_MAX_RETRY_DELAY`), then exits with the connection banner
- Tests: pytest suite under `tests/`; `make test` (luxarch's test block) runs it in the Dockerfile's `test` stage — the `production` stage plus the dev group, rebuilt from source every run, never `FROM :dev` — with the source mounted read-only, against a real throwaway InfluxDB (`kasa_test_influxdb`, compose profile `test`) started in its own per-run compose project and torn down pass or fail. The suite runs on pytest-xdist workers, each with its own InfluxDB bucket (`tests/conftest.py`). Branch coverage is ratcheted against `[test].coverage_min` in `.luxlint.toml`
- Multi-platform builds support amd64 and arm64 architectures (`make release`), on the ONE shared fleet buildx builder (`luxardo-builder`, GC-capped) — never a per-project builder, which holds an un-deduplicated cache plus an idle buildkit daemon
- Build backend is **hatchling**, versioned dynamically from `VERSION`; Poetry stays the dependency manager in non-package mode (`poetry install --no-root` in both the builder and test stages of `Dockerfile`, so the backend is never exercised at image-build time; `harness/Dockerfile` installs nothing)
- Grafana dashboards are pre-configured in the `/grafana` directory
- Comprehensive resource cleanup and timeout management for long-running deployments
- The runtime image installs `tzdata` + `tzdata-legacy` — python-kasa resolves each device's timezone via `zoneinfo`, and TP-Link's timezone index uses legacy POSIX names (e.g. `PST8PDT`, `CST6CDT`) that would otherwise crash `update()`

### ONE `compose.yml` + `.env.<env>` — six profiles

The fleet standard is one compose file per repo: the STACK is a compose **profile** and the ENVIRONMENT is the `--env-file`, never an overlay file (`luxarch --doc FLEET-BUILD-DEPLOY-STANDARD`, `--playbook compose-hygiene`, `repo.compose_conventions`). **Compose never builds** — every image is built outside it and referenced by a PINNED tag, so the app image never floats (no `:latest`, no `${TAG:-latest}`).

| profile     | services                                            | selected by             |
| ----------- | --------------------------------------------------- | ----------------------- |
| `collector` | `kasa-collector` — HOST network, real devices       | `.env.prod`, `.env.dev` |
| `bundled`   | `kasa_influxdb` + `kasa_grafana` (no host port)     | `.env.dev`              |
| `local`     | `kasa_local_influxdb` + `kasa_local_grafana`        | `make local-up`         |
| `demo`      | the local pair + 4 fakes + `kasa-collector-demo`    | `.env.demo`             |
| `e2e`       | throwaway InfluxDB + 9 fakes + `kasa-collector-e2e` | `make test-e2e`         |
| `test`      | `kasa_test_influxdb` (tmpfs, no ports)              | `make test`             |

Each env file names its stack in `COMPOSE_PROFILES`: `.env.dev` → `collector,bundled`, `.env.demo` → `demo`. `make up` / `make prod-up` / `make prod-deploy` name the `collector` profile themselves and `make local-up` names `collector` + `local`, because a `.env.prod` or `.env.local` copied from `.env.example` carries the dev stack's `collector,bundled`. Only the local pair publishes ports (`GRAFANA_PORT`/`INFLUX_PORT`).

**The dev stack runs on the dev host** (`DEV_HOST := devhost`; `[dev_host] front = "none"` in `.luxarch.toml`, since the collector serves no HTTP and its deploy is proven by the container's health; FLEET-BUILD-DEPLOY-STANDARD, "The dev host"), which mounts this checkout at the same path and sits on the plugs' LAN. It publishes no host port: `kasa_grafana`, an ops UI rather than the stack's front, joins `dev-edge` at its pinned address 172.30.0.15 (the edge routes by address, never alias) and the edge serves it by its dev name, dev-kasa-collector on the fleet domain; it refuses an empty, `admin` or placeholder `GRAFANA_PASSWORD` and sets the env file's password on every start (`ops/grafana/dev-entrypoint.sh`). The host-networked collector cannot resolve service names, so `kasa_influxdb` has a fixed address (`KASA_DEV_INFLUX_ADDR`, default 10.210.250.10) on the `kasa_dev` network, pinned to `KASA_DEV_SUBNET` (default 10.210.250.0/24, the top of the dev host's Docker pool).

**Why three collector SERVICES rather than one.** `network_mode` is a property of a service and cannot vary by profile. The real collector needs HOST networking because its discovery broadcast must reach the physical LAN the plugs are on, which a container bridge does not; the fake-device stacks need BRIDGE networking so the collector resolves the emulators by service name, which host networking cannot do. Those are three different services, not one service in three moods. (This supersedes the previous note claiming demo/e2e had to be separate FILES — they had to be separate services, which profiles express fine.)

**Variables interpolate file-wide, regardless of profile.** `${ENV_FILE:?}` on the `collector` service is resolved even for an `--profile e2e` run, which is why `scripts/e2e-test.sh` exports `ENV_FILE` although nothing in the e2e profile reads it.

Images: the NAME declares provenance (`repo.image_name_declares_provenance`) and stacks pin only IMMUTABLE tags (`repo.deploy_tag_is_immutable`). `make dev-deploy` (→ `publish-sha`) pushes `:sha-<commit>` once (moving the `:dev` alias onto it) and `make release` pushes `:VERSION` only; both build the `production` stage through luxarch's emitted image block (`repo.image_block_wired`) — never a hand-written publish flow. GHCR gets `:VERSION` from `make release-public`, which also moves the public `:latest` to the released digest (`PUBLIC_LATEST := 1`, owner's call), and only when VERSION is origin's newest release. The hardware-free stacks run BARE local images that are never pushed: `make harness-build` → `kasa-collector-fake:$(TEST_TAG)`, `make test-e2e` → `kasa-collector-e2e:$(TEST_TAG)` (the production stage; TEST_TAG is the build core's per-checkout tag, which make exports to compose, so two checkouts never run each other's image; each is rebuilt from source right before use). The runtime image ships only the app's venv — no Poetry, no pip (luxaudit's image leg scans it). Bundled InfluxDB uses a v1 DBRP mapping (`ops/influxdb/init-dbrp.sh`) because the dashboards are InfluxQL; the Grafana datasource (uid `uDxwFcOGz`) signs in as the read-only v1 user `grafana` (`GRAFANA_INFLUX_PASSWORD`, created by that init script), never with the InfluxDB operator token, because its datasource proxy lends the credentials to every Grafana user. The emulator (`harness/fake_kasa.py`) does IOT plugs (emeter + non-emeter) and HS300-style strips (per-outlet emeter) via `KASA_FAKE_KIND`; `KASA_FAKE_OUTLET_ALIAS` gives every outlet one name, which the e2e `Fake Twin Strip` uses to prove outlets sharing a name keep separate series; `KASA_FAKE_LEGACY_UNITS` reports A / V / W / kWh floats as HS110 hardware v1 firmware does (the e2e `Fake Legacy Plug`). `harness/fake_smart.py` is a SMART P316M strip over KLAP v2 (the e2e `Fake P316M Strip`), proving a SMART strip's outlets are collected as separate series; with `KASA_FAKE_PROTOCOL=iot` it is an HS300 behind KLAP (the e2e `Fake KLAP HS300`), proving the discovery re-class in `kasa_compat.py`.

## Naming Convention

**IMPORTANT**: This project uses a split naming convention that follows industry standards:

### External/Infrastructure Names (use hyphens: `kasa-collector`)

- Docker image names: `ghcr.io/luxardolabs/kasa-collector` (public GHCR) and a private registry (host configured in the untracked `Makefile.local`)
- Container names: `kasa-collector`
- Git repository: `kasa-collector`
- Kubernetes resources
- Docker Compose project names
- InfluxDB bucket names

### Internal/Python Names (use underscores: `kasa_collector`)

- Python package: `app/` at the repo root (fleet layout standard — deployed apps use `app/`, not `src/`). Subpackages: `app/core`, `app/collector`, `app/storage`, `app/health`.
- Import statements are `app.`-prefixed: `from app.collector.kasa_api import KasaAPI`
- Entrypoint: `python -m app.main`; healthcheck: `scripts/healthcheck.py alive /tmp/alive 30` (in the Dockerfile only, so any pinned tag runs the check it ships); `python -m app.health.check` prints the verdict
- Container working directory: `/app`
- Volume mount targets: `/app/output`
- Environment variable prefixes: `KASA_COLLECTOR_*`

### Why This Split?

- **Hyphens** are standard for Docker, Kubernetes, URLs, and external systems
- **Underscores** are required for Python imports and module names
- This follows Python PEP8 and industry best practices

## Recent Changes (2025.7.0 baseline)

### Fixed Issues

- ✅ InfluxDB connection leaks - proper cleanup on shutdown
- ✅ Transport connection leaks - comprehensive cleanup with timeout
- ✅ Blocking DNS operations - replaced with async operations
- ✅ Task management - proper tracking and cancellation
- ✅ Broad exception handling - specific exception types
- ✅ Manual devices on different subnets - uses discover_single for cross-subnet support
- ✅ Type safety issues - all code passes mypy and pyright strict checking

### New Features

- 🚀 Docker health check without web server
- 🚀 DNS caching with configurable TTL
- 🚀 6 configurable operational timeouts
- 🚀 Modern Python 3.14 patterns (TaskGroup, exception groups)
- 🚀 Comprehensive retry logic with exponential backoff
- 🚀 Parallel device initialization for faster startup
- 🚀 asyncio-native InfluxDB writes (aiohttp `InfluxDBClientAsync`; one awaited write per device, a strip's points together, plus one collector_stats point per cycle)

## Code Quality Standards

The canonical ruff (lint + format) and mypy config is owned by **luxlint** (`.luxlint.toml`

- `make lint`), not kept in this repo — a local `[tool.ruff]`/`[tool.mypy]` is exactly the drift luxlint's `no_local_ruff_config` / `no_local_mypy_config` checks flag. Emit the canonical config for your editor with `--emit-config ruff > .ruff.local.toml` (gitignored):

```bash
make lint    # luxlint — ruff/format/docs/secret checks (canonical config, mount-only)
make mypy    # luxlint --mypy — mount-only; the fleet's typed dependency union is BAKED into
             # the image, so py.typed libs resolve. The old in-repo tail ran without the app's
             # deps, degrading every typed symbol to Any — a hollow-green type checker.
make arch    # architecture conformance via luxarch (pinned container, reads .luxarch.toml)
make plan    # the full arch red board: every red at once, phase-ordered + file-clustered
make test    # pytest
make check   # THE fleet gate: guard-version-check lint mypy test arch audit gitleaks
make status  # regenerate the committed guard-status files (.lux*-status.json), then COMMIT them.
             # The fleet reads these instead of re-running every guard on every repo
             # (`luxarch/scripts/fleet-status.py`). A lockfile, not a cache: guard-generated,
             # stamped with the commit it was computed at, freshness-verified on read — the
             # reader marks a row STALE when HEAD moves past that SHA, so a committed green
             # that no longer reflects the code can't pass as current. Regenerate and commit
             # AFTER the change it describes, or the row lands STALE immediately.
make onboard-check  # the MACHINE GATE for "is this repo onboarded" — wiring + honesty,
             # deliberately distinct from findings red/green. Checks all three guards run,
             # luxarch --assert-scans (no rule family inspected ZERO files — a hollow green),
             # luxlint --preflight (the mypy run is honest), luxaudit actually scans, secret
             # hooks committed, no public CI, and gitleaks over FULL history (the pre-commit
             # hook only sees staged diffs, so an old untouched leak passes every commit).
```

`make check` is byte-identical across every fleet app repo (`repo.makefile_canonical`) — a gate that quietly drops mypy, arch, or the secret scan reads exactly as green as one that runs them. It is luxarch's emitted gate (`--emit check-gate`): `guard-version-check` and `honest` run first and are fatal, then every leg in `CHECK_LEGS` runs and the gate fails naming each red one. Use `make plan` to work an arch list down. `guard-version-check` is **fatal** — a guard pin behind the published `:latest` fails the gate, so no one works off a stale guard; `make guard-upgrade` bumps every pin and prints what newly bites.

Secret scanning is fleet-owned too: there is no local `.gitleaks.toml` (luxlint's `secret.no_local_gitleaks_config` flags one). `make gitleaks` emits the canonical config (gitleaks defaults + the org denylist) from the luxlint image at scan time and runs it over full history; `make gitleaks-staged` scans staged changes. The committed `hooks/` (pre-commit → `gitleaks-staged`, pre-push → `gitleaks`) fire the scan on every commit/push once wired with `make hooks` (`core.hooksPath hooks`) — enforced by luxlint's `secret.githooks_wired`. There is deliberately **no** public CI: `make check` is the sole gate (luxarch's `repo.no_public_ci` — a public GitHub Actions workflow would expose its YAML + logs).

## Key Files to Know

- `app/main.py` - Main orchestrator with graceful shutdown
- `app/collector/device_manager.py` - Device lifecycle management
- `app/collector/poller.py` - Data collection with retry logic
- `app/collector/kasa_api.py` - Device communication with transport cleanup
- `app/collector/utils.py` - Shared utilities (retry decorator, device helpers)
- `app/collector/dns_cache.py` - DNS caching implementation
- `app/collector/kasa_compat.py` - the python-kasa workarounds: re-classes a KLAP HS300 that discovery builds as a plug (`verify_still_needed()` warns at startup once upstream fixes it), and asks a KLAP device once more when the library replaced its login, or when an IOT device's reply was no KLAP message (`with_klap_recovery()`)
- `app/collector/iot_energy.py` - an IOT device's live energy reading, asked for with the device's identity, never python-kasa's merged state
- `app/storage/influxdb.py` - InfluxDB time-series persistence
- `app/core/logging_config.py` - the fleet's one logging setup (`luxarch --emit logging`, never hand-edited): JSON lines on stdout, `LOG_FORMAT=text` for local runs; `app/main.py`'s `configure_app_logging()` installs it with the per-component `KASA_COLLECTOR_LOG_LEVEL_*` levels
- `app/storage/sysinfo_fields.py` - one InfluxDB field type per sysinfo key, and the keys never written (coordinates, ssid, bssid, lnk_on)
- `app/health/check.py` - the health verdict (fresh heartbeat, written by this run)
- `app/health/alive_file.py` - that file's path; importing it removes the last run's, so `app/main.py` imports it first
- `app/health/liveness.py` - publishes that verdict to `/tmp/alive`, which the HEALTHCHECK reads
- `app/health/heartbeat.py` - the heartbeat each storing cycle writes, which the health check reads
- `Makefile` / `VERSION` / `pyproject.toml` - Fleet build, versioning, deps + tooling
