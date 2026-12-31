"""The dev stack runs on the dev host, publishes no port, and still reaches its InfluxDB.

FLEET-BUILD-DEPLOY-STANDARD, "The dev host": the dev stack runs where the committed DEV_HOST
says and publishes no host port; its Grafana is served by name through the dev host's edge.
The collector is on the host's network (discovery is a LAN broadcast), where no compose service
name resolves, so it reaches the dev InfluxDB at a fixed address on a pinned subnet. These read
the committed files compose and `make` read, so a regression fails here, not at the next deploy.
"""

import re
import subprocess
from fnmatch import fnmatch
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
COMPOSE = (REPO / "compose.yml").read_text()
MAKEFILE = (REPO / "Makefile").read_text()
DEV_GRAFANA_ENTRYPOINT = REPO / "ops" / "grafana" / "dev-entrypoint.sh"


def _service(name: str) -> str:
    """One service's block: from its `  <name>:` line to the next top-level key or service."""
    match = re.search(
        rf"^  {re.escape(name)}:\n((?:(?:    .*)?\n)+?)(?=^  \S|^\S|\Z)", COMPOSE, re.M
    )
    assert match, f"compose.yml has no service {name}"
    return match.group(1)


def _make_setting(name: str) -> list[str]:
    match = re.search(rf"^{name}\s*:=\s*(.+)$", MAKEFILE, re.M)
    assert match, f"{name} is not set with := in the Makefile"
    return match.group(1).split()


def test_the_dev_stack_runs_on_the_declared_dev_host() -> None:
    """dev-pin and smoke reach the dev host's docker; the repo's own dev-* targets must too,
    or they start, stop or read a stack on whichever machine runs make."""
    assert _make_setting("DEV_HOST") == ["devhost"]
    assert re.search(
        r"^DEV_DC\s+= DOCKER_HOST=ssh://\$\(DEV_HOST\) docker compose --env-file \.env\.dev$",
        MAKEFILE,
        re.M,
    )


@pytest.mark.parametrize("name", ["kasa_influxdb", "kasa_grafana"])
def test_the_dev_pair_publishes_no_host_port(name: str) -> None:
    service = _service(name)
    assert "ports:" not in service, name
    assert "profiles: [bundled]" in service, name


def test_the_dev_grafana_is_served_by_name_on_the_edge() -> None:
    """The dev Grafana is an ops UI the edge serves by its own dev name, at its PINNED
    address on `dev-edge`: a Grafana off that network, or one that joins without its pin
    (and so takes a random .128+ address), cannot be reached."""
    service = _service("kasa_grafana")
    assert "container_name: kasa_grafana" in service
    assert re.search(
        r"^    networks:\n      kasa_dev: \{\}\n(?:      #.*\n)*      dev-edge:\n"
        r"        ipv4_address: 172\.30\.0\.15$",
        service + "\n",
        re.M,
    )
    assert re.search(r"^  dev-edge:\n    external: true$", COMPOSE, re.M)


def test_the_dev_stack_declares_no_web_front_and_is_proven_by_its_container() -> None:
    """The collector serves no HTTP, so the stack has no front the edge reaches: it is
    declared `front = "none"` with no service, no SMOKE_URL is committed, and the deploy is
    proven by the collector container's own health."""
    toml = (REPO / ".luxarch.toml").read_text()
    table = re.search(r"^\[dev_host\]\n((?:[^\[\n].*\n?)*)", toml, re.M)
    assert table, "no [dev_host] table"
    keys = [ln for ln in table[1].splitlines() if ln and not ln.startswith("#")]
    assert keys == ['front = "none"'], keys
    assert _make_setting("SMOKE_CONTAINERS") == ["kasa-collector"]
    assert not re.search(r"^SMOKE_URL\s*:?=\s*\S", MAKEFILE, re.M)


def test_the_host_networked_collector_can_reach_the_dev_influxdb() -> None:
    """With no published port, the address the env template tells the collector to write to
    must be the dev InfluxDB's fixed address, inside the subnet its network is pinned to."""
    assert "network_mode: host" in _service("kasa-collector")
    influx = _service("kasa_influxdb")
    address = re.search(r"ipv4_address: \$\{KASA_DEV_INFLUX_ADDR:-([\d.]+)\}", influx)
    assert address, "the dev InfluxDB has no fixed address"
    subnet = re.search(r"- subnet: \$\{KASA_DEV_SUBNET:-([\d.]+)\.0/24\}", COMPOSE)
    assert subnet, "the kasa_dev network's subnet is not pinned"
    assert address[1].startswith(subnet[1] + "."), (address[1], subnet[1])
    assert "kasa_dev:" in influx
    template = (REPO / ".env.example").read_text()
    assert f"http://{address[1]}:8086" in template


def test_each_grafana_reaches_its_own_stacks_influxdb() -> None:
    datasource = (
        REPO / "grafana" / "provisioning" / "datasources" / "influxdb.yml"
    ).read_text()
    assert "url: http://${INFLUX_HOST}:8086" in datasource
    for grafana, influx, host, profiles in (
        # The dev Grafana shares dev-edge with every other dev stack, where a name can be
        # claimed by any container: it reaches InfluxDB by the address pinned on kasa_dev.
        (
            "kasa_grafana",
            "kasa_influxdb",
            "${KASA_DEV_INFLUX_ADDR:-10.210.250.10}",
            "[bundled]",
        ),
        (
            "kasa_local_grafana",
            "kasa_local_influxdb",
            "kasa_local_influxdb",
            "[local, demo]",
        ),
    ):
        assert f"INFLUX_HOST: {host}" in _service(grafana), grafana
        assert f"profiles: {profiles}" in _service(grafana), grafana
        assert f"profiles: {profiles}" in _service(influx), influx
    assert "ipv4_address: ${KASA_DEV_INFLUX_ADDR:-10.210.250.10}" in _service(
        "kasa_influxdb"
    )


def test_every_stack_runs_one_exact_influxdb_and_grafana_version() -> None:
    """The suite and the end-to-end run prove the InfluxDB that ships only when their
    throwaway InfluxDB is the same image. An exact version keeps a pull from moving a
    volume to a release its data cannot go back from."""
    for image, uses in (("influxdb", 3), ("grafana/grafana", 1)):
        tags = re.findall(rf"^\s+image: {re.escape(image)}:(\S+)$", COMPOSE, re.M)
        assert len(tags) == uses, (image, tags)
        assert len(set(tags)) == 1, (image, tags)
        assert re.fullmatch(r"\d+\.\d+\.\d+", tags[0]), (image, tags)


def test_grafana_runs_only_what_its_pinned_image_holds() -> None:
    """With internet access Grafana downloads apps and updates plugins at every start, so
    the image's exact version would not say what runs."""
    grafana_env = COMPOSE.split("x-grafana: &grafana")[1].split("\nservices:")[0]
    assert 'GF_PLUGINS_PREINSTALL_DISABLED: "true"' in grafana_env
    assert "GF_PLUGINS_PREINSTALL_DISABLED" not in COMPOSE.split("\nservices:")[1]


def test_grafana_never_holds_the_influxdb_admin_token() -> None:
    """Grafana's datasource proxy forwards any path with the datasource's credentials, so
    every Grafana user (Viewers too) can use them. They must be read-only: the v1 user
    `grafana` with READ on the one bucket, never the InfluxDB operator token."""
    datasource = (
        REPO / "grafana" / "provisioning" / "datasources" / "influxdb.yml"
    ).read_text()
    assert "INFLUX_TOKEN" not in datasource
    assert "user: grafana" in datasource
    assert "password: ${GRAFANA_INFLUX_PASSWORD}" in datasource

    grafana_env = COMPOSE.split("x-grafana: &grafana")[1].split("\nservices:")[0]
    assert "INFLUX_TOKEN" not in grafana_env
    assert "GRAFANA_INFLUX_PASSWORD" in grafana_env
    for grafana in ("kasa_grafana", "kasa_local_grafana"):
        assert "INFLUX_TOKEN" not in _service(grafana), grafana

    influx_env = COMPOSE.split("x-influx: &influx")[1].split("\nx-")[0]
    assert "GRAFANA_INFLUX_PASSWORD" in influx_env

    init = (REPO / "ops" / "influxdb" / "init-dbrp.sh").read_text()
    assert "influx v1 auth create" in init
    assert "--read-bucket" in init
    assert "--write-bucket" not in init

    for env_file in (".env.example", ".env.demo"):
        assert "GRAFANA_INFLUX_PASSWORD=" in (REPO / env_file).read_text(), env_file


def test_the_env_template_sets_up_influxdb_with_the_credentials_the_collector_writes_with() -> (
    None
):
    """The bundled InfluxDB is created with INFLUX_*; the collector writes with
    KASA_COLLECTOR_INFLUXDB_*. A template whose two differ gives a stack copied from it a
    collector whose every write is refused."""
    values = dict(
        line.split("=", 1)
        for line in (REPO / ".env.example").read_text().splitlines()
        if line and not line.startswith("#") and "=" in line
    )
    for part in ("ORG", "BUCKET", "TOKEN"):
        assert values[f"INFLUX_{part}"] == values[f"KASA_COLLECTOR_INFLUXDB_{part}"], (
            part
        )


def test_every_published_port_binds_to_loopback_by_default() -> None:
    """The local and demo pairs start from env files this public repo prints (placeholder
    InfluxDB operator token and passwords): a port on every interface hands the database to
    anyone on the LAN. Only an env file that names a bind address reaches further."""
    published = re.findall(
        r'^      - "(\$\{[A-Z_]+:-[^}]*\}):\$\{[A-Z_]+_PORT', COMPOSE, re.M
    )
    assert published, "no published port found"
    assert len(re.findall(r"^\s+ports:", COMPOSE, re.M)) == len(published)
    for bind in published:
        assert bind.endswith(":-127.0.0.1}"), bind


def test_the_collector_only_targets_start_the_collector_whatever_the_env_file_says() -> (
    None
):
    """.env.example's COMPOSE_PROFILES is the dev stack's, whose pair needs the dev host's
    network: a .env.prod copied from it must still start the collector alone."""
    for wrapper in ("RUN_DC", "PROD_DC"):
        assert re.search(
            rf"^{wrapper}\s+:= docker compose --env-file \.env\.prod --profile collector$",
            MAKEFILE,
            re.M,
        ), wrapper


def test_the_remote_deploy_runs_the_public_collector_alone_and_proves_its_container() -> (
    None
):
    """The collector serves no HTTP, so a deploy is proven by the collector's container. The
    node runs the published image and the `collector` profile, whatever the env file says, and
    a data directory the deploy creates there belongs to the uid the image runs as."""
    for setting in (
        "PROD_IMAGE := $(PUBLIC_REGISTRY)/$(IMAGE_NAME)",
        "PROD_PROFILES := collector",
        "PROD_CONTAINERS := kasa-collector",
        "PROD_DATA_OWNER := 1000:1000",
    ):
        assert re.search(rf"^{re.escape(setting)}$", MAKEFILE, re.M), setting
    assert "container_name: kasa-collector" in _service("kasa-collector")


@pytest.mark.parametrize(
    ("name", "ignored"),
    [
        (".env", True),
        (".env.prod", True),
        (".env.node", True),
        (".env.anything", True),
        (".env.example", False),
        (".env.demo", False),
        (".env.dev.local.example", False),
    ],
)
def test_git_ignores_every_env_file_that_can_hold_secrets(
    name: str, ignored: bool
) -> None:
    """An env file holds the TP-Link password and the InfluxDB token, and the repository is
    public. PROD_ENV_FILE lets the operator name one freely. The last matching rule wins."""
    verdict = False
    for line in (REPO / ".gitignore").read_text().splitlines():
        if line and not line.startswith("#") and fnmatch(name, line.lstrip("!")):
            verdict = not line.startswith("!")
    assert verdict is ignored


def test_the_rollback_steps_say_which_releases_deploy_another_way() -> None:
    """A release's tag brings back its own Makefile, and up to 2026.12.1 that has no
    prod-deploy block: `make prod-deploy VERSION=` from there does not deploy that version."""
    text = (REPO / "docs" / "deployment.md").read_text()
    rollback = re.search(r"^To roll back .*$", text, re.M)
    assert rollback, "no rollback paragraph"
    assert "2026.12.1 and older" in rollback[0]


def test_a_clone_can_still_run_its_real_devices_with_a_bundled_stack_here() -> None:
    """The dev stack runs on the fleet's dev host; anyone else running the collector from a
    clone keeps a stack on their own machine: the collector plus the published local pair,
    profiles named on the command line so .env.example's dev profiles never start the dev pair."""
    assert re.search(
        r"^LOCAL_DC := docker compose --env-file \.env\.local --profile collector"
        r" --profile local$",
        MAKEFILE,
        re.M,
    )
    for target in ("local-up", "local-down", "local-logs", "local-ps"):
        assert re.search(rf"^{target}:.*\n\t\$\(LOCAL_DC\) ", MAKEFILE, re.M), target
    for name in ("kasa_local_influxdb", "kasa_local_grafana"):
        assert "ports:" in _service(name), name


def test_the_demo_collector_writes_to_the_demos_influxdb() -> None:
    demo = _service("kasa-collector-demo")
    assert "KASA_COLLECTOR_INFLUXDB_URL: http://kasa_local_influxdb:8086" in demo
    assert "kasa_local_influxdb:\n        condition: service_healthy" in demo


def test_the_dev_grafana_starts_through_the_password_guard() -> None:
    service = _service("kasa_grafana")
    # sh exits 0, silently, when its script is a directory. Grafana must then fail loudly
    # instead of restarting in silence.
    assert 'entrypoint: ["/bin/sh", "-c", "test -f /ops/dev-entrypoint.sh' in service
    assert "exit 1; }; exec /bin/sh /ops/dev-entrypoint.sh" in service
    assert "        target: /ops/dev-entrypoint.sh\n" in service


def test_a_mounted_script_that_is_missing_stops_the_start() -> None:
    """Docker makes an empty directory for a missing bind source, and the service starts on
    it: InfluxDB with no DBRP mapping and no Grafana user, Grafana with no password guard."""
    mounts = re.findall(
        r"^      - .*\./ops/.*$|^        source: \./ops/.*$", COMPOSE, re.M
    )
    assert len(mounts) == 4, mounts
    refusing = re.findall(
        r"^      - type: bind\n        source: \./ops/\S+\n        target: \S+\n"
        r"        read_only: true\n        bind:\n          create_host_path: false$",
        COMPOSE,
        re.M,
    )
    assert len(refusing) == len(mounts)


def _guard(tmp_path: Path, password: str, cli_exit: int = 0):
    """Run the dev Grafana entrypoint with a stand-in `grafana` that records its arguments
    (one call per line) and what it read on stdin (in `<tmp>/stdin`)."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    cli = bin_dir / "grafana"
    cli.write_text(
        f'#!/bin/sh\nprintf "%s\\n" "$*" >> {calls}\ncat > {tmp_path / "stdin"}\n'
        f"exit {cli_exit}\n"
    )
    cli.chmod(0o755)
    run = subprocess.run(
        ["/bin/sh", str(DEV_GRAFANA_ENTRYPOINT)],
        env={
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "GF_SECURITY_ADMIN_PASSWORD": password,
        },
        capture_output=True,
        text=True,
        check=False,
    )
    return run, (calls.read_text().splitlines() if calls.exists() else [])


@pytest.mark.parametrize(
    "password",
    [
        "",
        "admin",
        "ADMIN",
        "choose-a-password",
        "   ",
        # the CLI reads stdin's first line only: `admin\n…` would set `admin`
        "admin\nZq7-unrelated-suffix",
        "S3cret-pw\r",
    ],
)
def test_the_dev_grafana_refuses_a_default_or_published_password(
    tmp_path: Path, password: str
) -> None:
    """Served by name, the dev Grafana never takes a password anyone can guess: none,
    Grafana's default, or the placeholder this public repo's env template shows."""
    run, calls = _guard(tmp_path, password)
    assert run.returncode == 1
    assert "REFUSING" in run.stderr
    assert calls == []


@pytest.mark.parametrize("password", ["S3cret pw with spaces*", "-Rk9vT2qLm8w"])
def test_the_dev_grafana_sets_its_admin_password_on_every_start(
    tmp_path: Path, password: str
) -> None:
    """Grafana applies GF_SECURITY_ADMIN_PASSWORD only when it creates its database, so a
    volume first started with admin/admin keeps it unless the entrypoint sets it each start.
    It goes on stdin, never as an argument: no `ps` shows it, and a leading `-` is no flag."""
    run, calls = _guard(tmp_path, password)
    assert calls == [
        "cli --homepath /usr/share/grafana admin reset-admin-password"
        " --password-from-stdin"
    ]
    assert (tmp_path / "stdin").read_text() == password
    assert password not in run.stdout + run.stderr


def test_the_dev_grafana_does_not_start_when_its_password_cannot_be_set(
    tmp_path: Path,
) -> None:
    run, calls = _guard(tmp_path, "S3cret-pw", cli_exit=1)
    assert run.returncode == 1
    assert "REFUSING" in run.stderr
    assert len(calls) == 1


INIT_DBRP = REPO / "ops" / "influxdb" / "init-dbrp.sh"


def _init(tmp_path: Path, password: str, auth_create_exit: int):
    """Run the InfluxDB init script with a stand-in `influx`: one call per line in
    `<tmp>/calls`; `bucket list` prints an id; `v1 auth create` exits as told."""
    bin_dir = tmp_path / "bin"
    bin_dir.mkdir()
    calls = tmp_path / "calls"
    cli = bin_dir / "influx"
    cli.write_text(
        "#!/bin/sh\n"
        f'for a in "$@"; do printf "[%s]" "$a"; done >> {calls}; echo >> {calls}\n'
        'case "$1 $2" in\n'
        '  "bucket list") printf "0123456789abcdef\\tkasa\\n" ;;\n'
        f'  "v1 auth") exit {auth_create_exit} ;;\n'
        "esac\n"
    )
    cli.chmod(0o755)
    run = subprocess.run(
        ["/bin/sh", str(INIT_DBRP)],
        env={
            "PATH": f"{bin_dir}:/usr/bin:/bin",
            "DOCKER_INFLUXDB_INIT_ORG": "kasa",
            "DOCKER_INFLUXDB_INIT_BUCKET": "kasa",
            "GRAFANA_INFLUX_PASSWORD": password,
        },
        capture_output=True,
        text=True,
        check=False,
    )
    return run, calls.read_text().splitlines()


def test_a_failed_grafana_user_never_ends_the_influxdb_init(tmp_path: Path) -> None:
    """InfluxDB refuses a password outside 8-72 characters. The image keeps /etc/influxdb2
    from a failed setup, so an init that exits non-zero leaves a fresh volume that never
    starts again: the failure is logged, and the init still succeeds."""
    run, calls = _init(tmp_path, "kasa123", auth_create_exit=1)
    assert run.returncode == 0, run.stderr
    assert "init-dbrp: ERROR: could not create read-only user 'grafana'" in run.stderr
    assert any(c.startswith("[v1][dbrp][create]") for c in calls)


def test_the_grafana_password_is_one_argument_even_with_a_leading_dash(
    tmp_path: Path,
) -> None:
    """`--password <value>` reads a value starting with `-` as a flag."""
    run, calls = _init(tmp_path, "-leading-dash-pw", auth_create_exit=0)
    assert run.returncode == 0, run.stderr
    create = [c for c in calls if c.startswith("[v1][auth][create]")]
    assert create and "[--password=-leading-dash-pw]" in create[0]
    assert "[--read-bucket][0123456789abcdef]" in create[0]


def test_the_collectors_default_output_is_a_volume_its_user_can_write() -> None:
    """The image runs as uid 1000 and owns /app/output. A host path Docker creates for a
    bind mount is owned by root, so the collector could not write its device roster or its
    exports there; a named volume is initialised from the image, owned by the collector."""
    assert "- ${OUTPUT_DIR:-kasa_collector_output}:/app/output" in _service(
        "kasa-collector"
    )
    volumes = COMPOSE.split("\nvolumes:\n")[1]
    assert re.search(r"^  kasa_collector_output:", volumes, re.M)
