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

FAKE_DOCKER = """#!{python}
import os, subprocess, sys
from pathlib import Path

root, args = Path(os.environ["VOLUMES"]), sys.argv[1:]
if args[:2] == ["volume", "inspect"]:
    sys.exit(any(not (root / name).is_dir() for name in args[2:]))
if args[:2] == ["volume", "create"]:
    (root / args[2]).mkdir(exist_ok=True)
    sys.exit(0)
assert args[:2] == ["run", "--rm"], args
args, mounts = args[2:], {{}}
while args[0] == "-v":
    name, target = args[1].removesuffix(":ro").split(":")
    (root / name).mkdir(exist_ok=True)
    mounts[target], args = str(root / name), args[2:]
assert args.pop(0) == "alpine"
if os.environ.get("FAIL_COPY_OF") and any(
    m.endswith(os.environ["FAIL_COPY_OF"]) for m in mounts.values()
):
    sys.exit("cp: write error: No space left on device")
for target, path in mounts.items():
    args = [a.replace(target, path) for a in args]
sys.exit(subprocess.run(args).returncode)
"""


def _guide_block(ending: str) -> str:
    """The guide's one bash block that prints ``ending``."""
    text = (REPO / "docs" / "troubleshooting.md").read_text()
    section = text.split("### Upgrading the bundled InfluxDB and Grafana\n")[1]
    section = section.split("\n### ")[0]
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


def test_the_way_back_restores_what_the_copy_took(host: _Host) -> None:
    """The config volume is empty here, as on a stack whose volume was added later."""
    host.start_stack("before")
    copied = host.run(_guide_block(BACKUP))
    assert (copied.returncode, copied.stdout) == (0, f"{BACKUP}\n"), copied.stderr
    host.start_stack("migrated")
    (host.live("influxdb_data") / "new-file").write_text("since the upgrade")

    back = host.run(_guide_block(RESTORE))
    assert (back.returncode, back.stdout) == (0, f"{RESTORE}\n"), back.stderr
    assert host.reading() == "before"
    assert not (host.live("influxdb_data") / "new-file").exists()


def test_the_way_back_without_copies_changes_nothing(host: _Host) -> None:
    host.start_stack("all my history")
    back = host.run(_guide_block(RESTORE))
    assert back.returncode != 0
    assert RESTORE not in back.stdout
    assert host.reading() == "all my history"


def test_the_way_back_refuses_an_empty_copy(host: _Host) -> None:
    host.start_stack("all my history")
    for kind in KINDS:
        (host.volumes / f"kasa-backup-{kind}").mkdir()
    back = host.run(_guide_block(RESTORE))
    assert back.returncode != 0
    assert host.reading() == "all my history"


def test_a_copy_of_volumes_that_do_not_exist_is_refused(host: _Host) -> None:
    """The stack runs under another project name than the guide's default."""
    host.start_stack("history", project="my-project")
    copied = host.run(_guide_block(BACKUP))
    assert copied.returncode != 0
    assert BACKUP not in copied.stdout
    assert not list(host.volumes.glob("kasa-*")), "it made empty volumes"


@pytest.mark.parametrize("kind", KINDS)
def test_a_copy_that_fails_is_not_reported_complete(host: _Host, kind: str) -> None:
    host.start_stack("history")
    copied = host.run(_guide_block(BACKUP), FAIL_COPY_OF=kind)
    assert copied.returncode != 0
    assert BACKUP not in copied.stdout


def test_a_second_copy_never_replaces_the_first(host: _Host) -> None:
    """Run again after the upgrade, it would put migrated data over the way back."""
    host.start_stack("before")
    assert host.run(_guide_block(BACKUP)).returncode == 0
    host.start_stack("migrated")
    again = host.run(_guide_block(BACKUP))
    assert again.returncode != 0
    assert (
        host.volumes / "kasa-backup-influxdb_data" / "influxd.bolt"
    ).read_text() == "before"
