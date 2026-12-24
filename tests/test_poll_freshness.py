"""A poll stores only what the device answered in it, and survives a replaced login.

Through the real python-kasa client over KLAP, against harness/fake_smart.py as an HS300.
"""

import asyncio
import importlib.util
import logging
from pathlib import Path

import pytest
from kasa import Credentials, Device, DeviceConfig, DeviceConnectionParameters
from kasa.credentials import DEFAULT_CREDENTIALS, get_default_credentials
from kasa.deviceconfig import DeviceEncryptionType, DeviceFamily

from app.collector.poller import Poller
from tests.fakes import emeter_storage

pytestmark = pytest.mark.unit

FAKE = Path(__file__).resolve().parent.parent / "harness" / "fake_smart.py"
USERNAME = "owner@example.invalid"
PASSWORD = "".join(["fake-", "strip-", "login"])
KASA_DEFAULT = get_default_credentials(DEFAULT_CREDENTIALS["KASA"])


class Bench:
    """One in-process KLAP HS300, its poller, and what was written."""

    def __init__(self, fake, monkeypatch):
        self.fake = fake
        self.host = "127.0.0.1"
        self.servers = []
        real = fake.KlapServer

        def capture(*args):
            server = real(*args)
            self.servers.append(server)
            return server

        monkeypatch.setattr(fake, "KlapServer", capture)
        self.written: list[dict] = []
        self.reached: list[str] = []

        async def store(data):
            self.written.extend(data.values())
            return True

        self.poller = object.__new__(Poller)
        self.poller.logger = logging.getLogger("test")
        self.poller.storage = emeter_storage(store)
        self.poller.on_reachable = self.reached.append

    def login(self, username, password):
        """The device now accepts this account, and has dropped every session."""
        for server in self.servers:
            server.user_hash = self.fake.auth_hash(username, password)
            server.sessions.clear()

    async def poll(self, device, interval=15, sysinfo=False):
        outcome = {"ok": 0, "failed": 0, "write_failed": 0}
        fetch = self.poller.fetch_and_store_emeter_data
        if sysinfo:
            fetch = self.poller.fetch_and_store_sysinfo
        await self.poller._fetch_counted(
            fetch, self.host, device, outcome, "fetch", interval
        )
        return outcome


@pytest.fixture
async def bench(monkeypatch):
    for name, value in {
        "KASA_FAKE_USERNAME": USERNAME,
        "KASA_FAKE_PASSWORD": PASSWORD,
        "KASA_FAKE_PROTOCOL": "iot",
        "KASA_FAKE_KIND": "strip",
        "KASA_FAKE_ALIAS": "KLAP Strip",
        "KASA_FAKE_HTTP_PORT": "18081",
    }.items():
        monkeypatch.setenv(name, value)

    async def hostname(ip):
        return "strip.lan"

    for module in ("poller", "utils", "device_manager"):
        monkeypatch.setattr(f"app.collector.{module}.get_hostname_cached", hostname)
    spec = importlib.util.spec_from_file_location("fake_smart_adv", FAKE)
    assert spec is not None and spec.loader is not None
    fake = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fake)
    return Bench(fake, monkeypatch)


@pytest.fixture
async def strip(bench):
    server = await bench.fake.start_http("127.0.0.1", 0)
    device = await Device.connect(
        config=DeviceConfig(
            host="127.0.0.1",
            credentials=Credentials(USERNAME, PASSWORD),
            connection_type=DeviceConnectionParameters(
                DeviceFamily.IotSmartPlugSwitch,
                DeviceEncryptionType.Klap,
                login_version=2,
                http_port=server.sockets[0].getsockname()[1],
            ),
        )
    )
    yield device
    await device.disconnect()
    server.close()


@pytest.mark.parametrize(
    "account",
    [
        pytest.param(
            (KASA_DEFAULT.username, KASA_DEFAULT.password), id="control-kasa-default"
        ),
        pytest.param((USERNAME, KASA_DEFAULT.password), id="email-setup-password"),
    ],
)
async def test_a_brief_impersonator_does_not_lock_the_real_strip_out(
    bench, strip, account
):
    assert (await bench.poll(strip))["ok"] == 1
    bench.login(*account)  # something else answers at the address, for one poll
    await bench.poll(strip)
    bench.login(USERNAME, PASSWORD)  # the real strip is back
    outcomes = [await bench.poll(strip) for _ in range(3)]
    assert [o["ok"] for o in outcomes] == [1, 1, 1]


@pytest.mark.parametrize("restart", [True, False], ids=["control-restart", "running"])
async def test_a_listed_strip_that_takes_the_account_password_is_collected_again(
    bench, monkeypatch, tmp_path, restart, worker_host
):
    from app.collector.device_manager import DeviceManager
    from app.core.config import Config

    monkeypatch.setattr(Config, "KASA_COLLECTOR_DEVICE_HOSTS", worker_host)
    monkeypatch.setattr(Config, "KASA_COLLECTOR_TPLINK_USERNAME", USERNAME)
    monkeypatch.setattr(Config, "KASA_COLLECTOR_TPLINK_PASSWORD", PASSWORD)
    monkeypatch.setattr(Config, "KASA_COLLECTOR_OUTPUT_DIR", str(tmp_path))
    bench.host = worker_host
    serving = asyncio.create_task(bench.fake.serve(host=worker_host))
    manager = DeviceManager(logging.getLogger("test"))
    try:
        await asyncio.sleep(0.2)
        bench.login(USERNAME, KASA_DEFAULT.password)  # set up, account not synced yet
        await manager.reconcile_manual_devices()
        first = manager.emeter_devices[worker_host]
        assert (await bench.poll(first))["ok"] == 1

        bench.login(USERNAME, PASSWORD)  # the device takes the account's password
        if restart:
            await manager.close()
            manager = DeviceManager(logging.getLogger("test"))
        oks = []
        for _ in range(3):  # three discovery passes, a poll after each
            await manager.reconcile_manual_devices()
            oks.append((await bench.poll(manager.emeter_devices[worker_host]))["ok"])
        assert oks == [1, 1, 1]
    finally:
        await manager.close()
        serving.cancel()


@pytest.mark.parametrize("kind", ["err-once", "omitted-once", "omitted-always"])
async def test_an_outlet_with_no_reading_this_poll_is_not_written_as_fresh(
    bench, strip, monkeypatch, kind
):
    real = bench.fake.IOT.handle
    target = strip.children[2].child_id
    state = {"watts": 1000, "broken": 0}

    def handle(request):
        reply = real(request)
        if "emeter" in reply and request["context"]["child_ids"] == [target]:
            reply["emeter"]["get_realtime"]["power_mw"] = state["watts"]
            if state["broken"]:
                state["broken"] -= 1
                if kind == "err-once":
                    reply["emeter"] = {"err_code": -1, "err_msg": "busy"}
                else:
                    del reply["emeter"]
        return reply

    monkeypatch.setattr(bench.fake.IOT, "handle", handle)
    assert (await bench.poll(strip))["ok"] == 1
    state.update(watts=2000, broken=99 if kind == "omitted-always" else 1)
    seen = []
    for _ in range(3):
        bench.written.clear()
        await bench.poll(strip)
        seen += [
            p["emeter"]["power_mw"] for p in bench.written if p.get("plug_id") == "3"
        ]
    # A poll without the outlet's reading stores nothing of the strip; the next one, which
    # has it, stores it.
    assert seen == ([] if kind == "omitted-always" else [2000, 2000])


async def test_one_outlet_answering_an_html_page_writes_nothing(
    bench, strip, monkeypatch
):
    target = strip.children[3].child_id
    real = bench.fake.KlapSession.encrypt

    def encrypt(session, message, seq):
        if bench.bad:
            return b"<html><body>busy</body></html>"
        return real(session, message, seq)

    handle = bench.fake.IOT.handle

    def spy(request):
        bench.bad = request.get("context", {}).get("child_ids") == [target]
        return handle(request)

    bench.bad = False
    monkeypatch.setattr(bench.fake.KlapSession, "encrypt", encrypt)
    monkeypatch.setattr(bench.fake.IOT, "handle", spy)
    assert await bench.poll(strip) == {"ok": 0, "failed": 1, "write_failed": 0}
    assert bench.written == []


async def test_a_session_dropped_mid_poll_still_reads_every_outlet(
    bench, strip, monkeypatch
):
    real, count = bench.fake.IOT.handle, {"n": 0}

    def handle(request):
        count["n"] += 1
        if count["n"] % 5 == 0:
            bench.servers[0].sessions.clear()
        return real(request)

    monkeypatch.setattr(bench.fake.IOT, "handle", handle)
    for cycle in (1, 2, 3):
        assert (await bench.poll(strip))["ok"] == 1
        assert len(bench.written) == 7 * cycle


async def test_a_sysinfo_poll_reads_no_outlet(bench, strip, monkeypatch):
    # Both polls of a strip share one connection, so each request of this one delays the
    # emeter poll, and what it stores is the strip's own sysinfo.
    assert (await bench.poll(strip))["ok"] == 1
    real, outlets = bench.fake.IOT.handle, []

    def handle(request):
        outlets.extend(request.get("context", {}).get("child_ids", []))
        return real(request)

    stored = []

    async def store(data):
        stored.extend(data.values())
        return True

    monkeypatch.setattr(bench.fake.IOT, "handle", handle)
    bench.poller.storage.process_sysinfo_data = store
    assert (await bench.poll(strip, sysinfo=True))["ok"] == 1
    assert outlets == []
    assert len(stored[0]["sysinfo"]["children"]) == 6


async def test_a_login_the_device_refuses_outright_is_still_an_error(bench, strip):
    bench.login("someone-else@example.invalid", "another-" + PASSWORD)
    assert (await bench.poll(strip))["failed"] == 1
    assert bench.written == []
