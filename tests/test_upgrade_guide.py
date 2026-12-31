"""The bundled-stack upgrade guide's own commands, run against a stand-in `docker`.

The guide's copy is the only way back from an InfluxDB upgrade, so its commands must stop
before they lose anything: a copy of the wrong volume, a copy that failed, or a way back with
no copies to put back. Docker creates a volume it is asked to mount and does not have, empty,
and the stand-in does the same.
"""

import os
import re
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest

pytestmark = pytest.mark.unit
REPO = Path(__file__).resolve().parents[1]
KINDS = ("influxdb_data", "influxdb_config", "grafana_data")

FAKE_DOCKER = r"""#!{python}
import os, re, subprocess, sys, tempfile
from pathlib import Path

volumes, args = Path(os.environ["VOLUMES"]), sys.argv[1:]
if args[:2] == ["volume", "inspect"]:
    sys.exit(any(not (volumes / name).is_dir() for name in args[2:]))
if args[:2] == ["volume", "create"]:
    (volumes / args[-1]).mkdir(exist_ok=True)
    sys.exit(0)
assert args[:2] == ["run", "--rm"], args
args = args[2:]
with tempfile.TemporaryDirectory() as root:
    while args[0] == "-v":
        name, target = args[1].removesuffix(":ro").split(":")
        (volumes / name).mkdir(exist_ok=True)
        place = Path(root + target)
        place.parent.mkdir(exist_ok=True)
        place.symlink_to(volumes / name)
        args = args[2:]
    assert args.pop(0) == "alpine"
    args = [re.sub(r"(?<![\w/.])/(from|to)\b", root + r"/\1", a) for a in args]
    path = os.environ["PATH"]
    if fail := os.environ.get("FAIL_COPY_OF"):
        cp = Path(root) / "cp"
        cp.write_text(
            f'#!/bin/sh\ncase "$*" in *{{fail}}*) echo "No space left on device" >&2; '
            f'exit 1;; esac\nPATH={{path}} exec cp "$@"\n'
        )
        cp.chmod(0o755)
        path = f"{{root}}:{{path}}"
    sys.exit(subprocess.run(args, env={{**os.environ, "PATH": path}}).returncode)
"""


def _guide_block(ending: str, section: str = "Upgrading the bundled ") -> str:
    """The one bash block that prints ``ending``, in the section so headed."""
    text = (REPO / "docs" / "troubleshooting.md").read_text()
    section = text.split(f"\n### {section}")[1].split("\n### ")[0]
    blocks = re.findall(r"^( *)```bash\n(.*?)^\1```", section, re.M | re.S)
    found = [textwrap.dedent(body) for _, body in blocks if ending in body]
    assert len(found) == 1, f"{len(found)} blocks print {ending!r}"
    return found[0]


class _Host:
    def __init__(self, tmp_path: Path) -> None:
        self.volumes = tmp_path / "volumes"
        self.volumes.mkdir()
        self.bin = tmp_path / "bin"
        self.bin.mkdir()
        docker = self.bin / "docker"
        docker.write_text(FAKE_DOCKER.format(python=sys.executable))
        docker.chmod(0o755)

    def live(self, kind: str, project: str = "kasa-collector") -> Path:
        return self.volumes / f"{project}_kasa_local_{kind}"

    def start_stack(self, reading: str, project: str = "kasa-collector") -> None:
        for kind in KINDS:
            self.live(kind, project).mkdir(exist_ok=True)
        (self.live("influxdb_data", project) / "influxd.bolt").write_text(reading)
        (self.live("grafana_data", project) / "grafana.db").write_text(reading)

    def run(self, block: str, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", "-c", block],
            env={
                "PATH": f"{self.bin}:{os.environ['PATH']}",
                "VOLUMES": str(self.volumes),
            }
            | env,
            capture_output=True,
            text=True,
            check=False,
        )

    def reading(self) -> str:
        return (self.live("influxdb_data") / "influxd.bolt").read_text()


@pytest.fixture
def host(tmp_path: Path) -> _Host:
    return _Host(tmp_path)


BACKUP, RESTORE = "backup complete", "restore complete"
MIGRATED = "authorizationhashedindexv1"


def test_the_way_back_restores_what_the_copy_took(host: _Host) -> None:
    """Ownership, mode and time included: InfluxDB and Grafana run as users of their own."""
    host.start_stack("before")
    database = host.live("grafana_data") / "grafana.db"
    database.chmod(0o640)
    os.utime(database, (1_000_000_000, 1_000_000_000))
    if os.geteuid() == 0:
        os.chown(database, 472, 0)
    was = database.stat()
    copied = host.run(_guide_block(BACKUP))
    assert (copied.returncode, copied.stdout) == (0, f"{BACKUP}\n"), copied.stderr
    host.start_stack(MIGRATED)
    (host.live("influxdb_data") / "new-file").write_text("since the upgrade")
    database.unlink()

    back = host.run(_guide_block(RESTORE))
    assert (back.returncode, back.stdout) == (0, f"{RESTORE}\n"), back.stderr
    assert host.reading() == "before"
    assert not (host.live("influxdb_data") / "new-file").exists()
    now = database.stat()
    for field in ("st_mode", "st_mtime", "st_uid", "st_gid"):
        assert getattr(now, field) == getattr(was, field), field


@pytest.mark.parametrize("copy", ["none", "empty", "unfinished"])
def test_the_way_back_without_a_complete_copy_changes_nothing(
    host: _Host, copy: str
) -> None:
    host.start_stack("all my history")
    if copy != "none":
        (host.volumes / "kasa-backup").mkdir()
    if copy == "unfinished":
        assert host.run(_guide_block(BACKUP)).returncode != 0
        (host.volumes / "kasa-backup" / "influxdb_data").mkdir()
        (host.volumes / "kasa-backup" / "influxdb_data" / "influxd.bolt").write_text(
            "x"
        )
    back = host.run(_guide_block(RESTORE))
    assert back.returncode != 0
    assert RESTORE not in back.stdout
    assert host.reading() == "all my history"


def test_a_copy_of_volumes_that_do_not_exist_is_refused(host: _Host) -> None:
    """The stack runs under another project name than the guide's default."""
    host.start_stack("history", project="my-project")
    copied = host.run(_guide_block(BACKUP))
    assert copied.returncode != 0
    assert BACKUP not in copied.stdout
    assert not list(host.volumes.glob("kasa-*")), "it made empty volumes"


@pytest.mark.parametrize("reading", ["", f"x {MIGRATED} x"], ids=["empty", "migrated"])
def test_data_that_is_no_way_back_is_not_copied(host: _Host, reading: str) -> None:
    host.start_stack(reading)
    copied = host.run(_guide_block(BACKUP))
    assert copied.returncode != 0
    assert BACKUP not in copied.stdout
    assert not (host.volumes / "kasa-backup").exists()


@pytest.mark.parametrize("kind", KINDS)
def test_a_copy_that_fails_is_no_way_back(host: _Host, kind: str) -> None:
    host.start_stack("history")
    copied = host.run(_guide_block(BACKUP), FAIL_COPY_OF=kind)
    assert copied.returncode != 0
    assert BACKUP not in copied.stdout
    assert host.run(_guide_block(RESTORE)).returncode != 0
    assert host.reading() == "history"


def test_a_second_copy_never_replaces_the_first(host: _Host) -> None:
    host.start_stack("before")
    assert host.run(_guide_block(BACKUP)).returncode == 0
    host.start_stack("later")
    assert host.run(_guide_block(BACKUP)).returncode != 0
    assert host.run(_guide_block(RESTORE)).returncode == 0
    assert host.reading() == "before"


@pytest.mark.parametrize("source", ["there", "missing"])
def test_carrying_an_older_stacks_history_over_stops_without_it(
    host: _Host, source: str
) -> None:
    if source == "there":
        for kind in KINDS:
            (host.volumes / f"kasa-collector_kasa_{kind}").mkdir()
            (host.volumes / f"kasa-collector_kasa_{kind}" / "file").write_text(kind)
    done = host.run(_guide_block("history copied", section="`make local-up`: "))
    copied = [(host.live(kind) / "file").exists() for kind in KINDS]
    if source == "there":
        assert (done.returncode, copied) == (0, [True] * 3), done.stderr
    else:
        assert done.returncode != 0
        assert not list(host.volumes.iterdir()), "it made empty volumes"


def test_the_way_back_to_volumes_that_do_not_exist_is_refused(host: _Host) -> None:
    """Under the wrong project name it would fill new volumes no stack uses."""
    host.start_stack("history")
    assert host.run(_guide_block(BACKUP)).returncode == 0
    for kind in KINDS:
        host.live(kind).rename(host.live(kind, project="my-project"))
    back = host.run(_guide_block(RESTORE))
    assert back.returncode != 0
    assert RESTORE not in back.stdout
    assert not host.live("influxdb_data").exists()
