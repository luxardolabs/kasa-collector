# Testing

Everything runs in containers — no host Python, Poetry, or dependencies required.

## Unit tests + lint

Lint and test are decoupled from the `:dev` deploy image (per the fleet Build & Deploy Standard — a check built `FROM :dev` inherits a stale artifact and goes quietly false). Each ingredient stays fresh on its own: ruff and mypy run mount-only in the pinned luxlint image (which bakes the fleet's typed dependencies), and pytest runs in the Dockerfile's `test` stage (production's `production` stage plus the dev group), rebuilt from source on every `make test` with the working tree mounted read-only — so tests run on the interpreter, tzdata and venv production ships, against current source.

`make test` is luxarch's emitted test block. It starts a **real InfluxDB** (`kasa_test_influxdb`, compose profile `test`) in a compose project of its own per run — no published ports, tmpfs storage, torn down pass or fail — and points `KASA_COLLECTOR_INFLUXDB_*` at it, so `tests/test_influx_integration.py` writes through the collector's own async client and reads the points back. Branch coverage is measured with coverage.py and ratcheted against `[test].coverage_min` in `.luxlint.toml`: raise the floor as coverage rises, never lower it.

```bash
make test    # pytest in the `test` stage, real InfluxDB, coverage ratchet
make lint    # luxlint ruff/format (mount-only)
make mypy    # luxlint --mypy (mount-only)
make check   # the fleet gate: pins, lint, mypy, test, arch, audit, secret scan
```

`test-suite.pytest.ini` is the pytest config luxlint emits, committed so that a clone that cannot pull the guard images can run `make test-one FILES='tests/<file>.py'`. Never edit it: the test block refuses a copy that differs from the pinned luxlint's. After a luxlint bump that changes it, write it again with `luxlint --emit-config pytest > test-suite.pytest.ini`.

## End-to-end harness (no hardware)

`make test-e2e` proves the whole pipeline — **fake Kasa devices → collector → InfluxDB** — with zero physical devices and zero published host ports (so it's safe in CI and on a busy host).

```bash
make test-e2e
```

What it does:

1. Builds the collector image from the current source as `kasa-collector-e2e`, and the emulator as `kasa-collector-fake` — bare local names on a tag of this checkout's own, never pushed, so no registry is involved.
1. Brings up the `e2e` profile of `compose.yml` on a bridge network, under its own compose project so a teardown can never reach the dev or demo volumes: an ephemeral InfluxDB, a roster of fake Kasa devices (`harness/fake_kasa.py` speaking the real TP-Link IOT protocol, `harness/fake_smart.py` speaking KLAP v2), and the collector finding them by broadcast discovery (a Docker bridge floods broadcast). The roster: two emeter plugs (HS110, KP115), a non-emeter plug (HS103), a 6-outlet strip (HS300), a plug that goes deaf to discovery after 45 s, a 2-outlet strip whose outlets share one name, a plug on legacy-unit firmware, a SMART P316M strip over KLAP, and an HS300 behind KLAP (the strip discovery builds as a plug, which the collector re-classes).
1. Polls InfluxDB and asserts: emeter data for every emeter device; the non-emeter plug handled cleanly; the deaf plug still collected once discovery cannot see it; one series per outlet on every strip (the HS300, the twin strip, the P316M and the KLAP HS300), even for outlets sharing a name; no strip outlet point missing its `plug_id`; the legacy plug's readings written in milli-units; and, in the production image, that the collector's user can write `/app/output` but not its own code or venv; and every container healthy by its own `HEALTHCHECK`. Then it tears everything down.

To emulate other models or more devices, add services to `compose.yml` carrying `profiles: [demo, e2e]`, using the harness image and set `KASA_FAKE_KIND` (`plug` | `plug_noemeter` | `strip`), `KASA_FAKE_MODEL`, `KASA_FAKE_ALIAS`, `KASA_FAKE_BASE_W`, and (for strips) `KASA_FAKE_OUTLETS` and `KASA_FAKE_OUTLET_ALIAS`; `KASA_FAKE_LEGACY_UNITS=true` reports legacy A / V / W / kWh floats. See [`harness/README.md`](../harness/README.md) and [supported-devices.md](supported-devices.md) for the device kinds the emulator covers.

## Try the full system interactively

Two self-contained stacks bring up the collector with a bundled, auto-provisioned InfluxDB + Grafana (open http://localhost:3000 as `admin`: password `admin` for the demo, your `GRAFANA_PASSWORD` for the local stack):

- `make demo-up` — driven by **fake** devices (the harness emulators), so the dashboards populate with no hardware.
- `make local-up` — driven by **your real** Kasa devices on the network.

The demo runs the published GHCR release (`.env.demo`) plus the locally built emulator, so it needs no registry of your own; the local stack runs whatever `.env.local` pins. Stop them with `make demo-down` / `make local-down` (add `-clean` to also drop the data volumes). The dashboards they provision are documented in [grafana-dashboards.md](grafana-dashboards.md).

## See also

- [deployment.md](deployment.md) — production deployment and release flow
- [supported-devices.md](supported-devices.md) — device compatibility and the emulator's device kinds
