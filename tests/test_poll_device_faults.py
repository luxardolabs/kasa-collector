"""A device that errs, or whose login was replaced, costs a poll only what it did not send.

Both polls, through the real python-kasa client, over in-process KLAP devices.
"""

import asyncio
import importlib.util
import itertools
import logging
import random
from pathlib import Path

import pytest
from kasa import (
    Credentials,
    Device,
    DeviceConfig,
    DeviceConnectionParameters,
    KasaException,
)
from kasa.credentials import DEFAULT_CREDENTIALS, get_default_credentials
from kasa.deviceconfig import DeviceEncryptionType, DeviceFamily
from kasa.exceptions import _ConnectionError
from kasa.httpclient import HttpClient

from app.collector.poller import Poller
from tests.fakes import emeter_storage

pytestmark = pytest.mark.unit

FAKE = Path(__file__).resolve().parent.parent / "harness" / "fake_smart.py"
USERNAME = "owner@example.invalid"
PASSWORD = "".join(["fake-", "attack-", "login"])
SETUP_PASSWORD = get_default_credentials(DEFAULT_CREDENTIALS["KASA"]).password
HOST = "127.0.0.1"


class Bench:
    """One in-process KLAP device, a poller on it, and what was written."""

    def __init__(self, monkeypatch, kind, protocol):
        for name, value in {
            "KASA_FAKE_USERNAME": USERNAME,
            "KASA_FAKE_PASSWORD": PASSWORD,
            "KASA_FAKE_PROTOCOL": protocol,
            "KASA_FAKE_KIND": kind,
            "KASA_FAKE_ALIAS": "Attacked",
        }.items():
            monkeypatch.setenv(name, value)
        spec = importlib.util.spec_from_file_location("fake_smart_attack", FAKE)
        assert spec is not None and spec.loader is not None
        self.fake = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.fake)
        self.protocol = protocol
        self.monkeypatch = monkeypatch
        self.servers = []
        real = self.fake.KlapServer

        def capture(*args):
            self.servers.append(real(*args))
            return self.servers[-1]

        monkeypatch.setattr(self.fake, "KlapServer", capture)
        self.written: list[dict] = []
        self.sysinfos: list[dict] = []
        self.reached: list[str] = []

        async def store(data):
            self.written.extend(data.values())
            return True

        async def store_sysinfo(data):
            self.sysinfos.extend(data.values())
            return True

        self.poller = object.__new__(Poller)
        self.poller.logger = logging.getLogger("test")
        self.poller.storage = emeter_storage(store)
        self.poller.storage.process_sysinfo_data = store_sysinfo
        self.poller.on_reachable = self.reached.append

    async def start(self):
        self.server = await self.fake.start_http(HOST, 0)
        family = (
            DeviceFamily.IotSmartPlugSwitch
            if self.protocol == "iot"
            else DeviceFamily.SmartTapoPlug
        )
        self.device = await Device.connect(
            config=DeviceConfig(
                host=HOST,
                credentials=Credentials(USERNAME, PASSWORD),
                connection_type=DeviceConnectionParameters(
                    family,
                    DeviceEncryptionType.Klap,
                    login_version=2,
                    http_port=self.server.sockets[0].getsockname()[1],
                ),
            )
        )
        await self.device.update()
        return self.device

    def login(self, username, password):
        for server in self.servers:
            server.user_hash = self.fake.auth_hash(username, password)
            server.sessions.clear()

    def bend(self, change):
        """``change(request, reply)`` edits every IOT reply in place."""
        real = self.fake.IOT.handle

        def handle(request):
            reply = real(request)
            change(request, reply)
            return reply

        self.monkeypatch.setattr(self.fake.IOT, "handle", handle)

    async def poll(self, interval=15, sysinfo=False):
        outcome = {"ok": 0, "failed": 0, "write_failed": 0}
        fetch = (
            self.poller.fetch_and_store_sysinfo
            if sysinfo
            else self.poller.fetch_and_store_emeter_data
        )
        await self.poller._fetch_counted(
            fetch, HOST, self.device, outcome, "fetch", interval
        )
        return outcome


@pytest.fixture
async def make_bench(monkeypatch):
    async def hostname(ip):
        return "device.lan"

    for module in ("poller", "utils", "device_manager"):
        monkeypatch.setattr(f"app.collector.{module}.get_hostname_cached", hostname)
    benches = []

    async def make(kind="plug", protocol="iot"):
        bench = Bench(monkeypatch, kind, protocol)
        await bench.start()
        benches.append(bench)
        return bench

    yield make
    for bench in benches:
        await bench.device.disconnect()
        bench.server.close()


def breaks_meter(kind):
    def change(_request, reply):
        if "emeter" in reply:
            if kind == "err":
                reply["emeter"] = {"err_code": -1, "err_msg": "module not support"}
            elif kind == "omitted":
                del reply["emeter"]

    return change


@pytest.mark.parametrize("kind", ["control-healthy", "err", "omitted"])
async def test_a_plug_whose_meter_errs_still_has_its_sysinfo_stored(
    make_bench, monkeypatch, kind
):
    bench = await make_bench()
    assert (await bench.poll(sysinfo=True))["ok"] == 1
    bench.sysinfos.clear()
    bench.bend(breaks_meter(kind))
    outcomes = [await bench.poll(sysinfo=True) for _ in range(3)]
    assert [o["ok"] for o in outcomes] == [1, 1, 1]
    assert len(bench.sysinfos) == 3


@pytest.mark.parametrize("kind", ["err", "omitted"])
async def test_a_plug_that_answers_without_a_reading_is_reachable(
    make_bench, monkeypatch, kind
):
    bench = await make_bench()
    bench.bend(breaks_meter(kind))
    await bench.poll()
    assert bench.reached == [HOST]


async def test_a_plug_that_answers_every_poll_is_not_pruned(
    make_bench, monkeypatch, tmp_path
):
    from app.collector.device_manager import DeviceManager
    from app.core.config import Config

    monkeypatch.setattr(Config, "KASA_COLLECTOR_DEVICE_HOSTS", None)
    monkeypatch.setattr(Config, "KASA_COLLECTOR_OUTPUT_DIR", str(tmp_path))
    monkeypatch.setattr(Config, "KASA_COLLECTOR_KEEP_MISSING_DEVICES", False)
    monkeypatch.setattr(Config, "KASA_COLLECTOR_DISCOVERY_MISS_THRESHOLD", 3)
    bench = await make_bench()
    manager = DeviceManager(logging.getLogger("test"))
    manager.devices[HOST] = bench.device
    manager.emeter_devices[HOST] = bench.device
    bench.poller.on_reachable = manager.mark_reachable
    bench.bend(breaks_meter("omitted"))
    for _ in range(3):  # three discovery rounds its broadcast answer is lost in
        await bench.poll()
        await bench.poll(sysinfo=True)
        await manager.remove_missing_devices({})
    assert HOST in manager.devices


def slow(monkeypatch, seconds):
    sent = []
    real = HttpClient.post

    async def post(self, url, **kwargs):
        sent.append(str(url))
        await asyncio.sleep(seconds)
        return await real(self, url, **kwargs)

    monkeypatch.setattr(HttpClient, "post", post)
    return sent


async def test_a_strip_whose_outlets_appear_in_a_sysinfo_poll_is_read(
    make_bench, monkeypatch
):
    state = {"booting": True}
    monkeypatch.setattr(Bench, "start", _start_booting(state, Bench.start))
    bench = await make_bench("strip")
    assert bench.device.children == []
    state["booting"] = False
    await bench.poll(sysinfo=True)
    assert len(bench.device.children) == 6
    assert [(await bench.poll())["ok"] for _ in range(3)] == [1, 1, 1]


def _start_booting(state, real):
    async def start(self):
        def change(_request, reply):
            if state["booting"] and "system" in reply:
                reply["system"]["get_sysinfo"]["children"] = []

        self.bend(change)
        return await real(self)

    return start


@pytest.mark.parametrize("kind", ["plug", "strip"])
async def test_interleaved_polls_store_only_readings_taken_in_the_poll(
    make_bench, monkeypatch, kind
):
    bench = await make_bench(kind)
    count, rng = itertools.count(1), random.Random(7)
    state = {"now": 0}

    def change(_request, reply):
        realtime = reply.get("emeter", {}).get("get_realtime")
        if realtime:
            state["now"] = next(count)
            realtime["power_mw"] = state["now"]
            if rng.random() < 0.1:
                reply["emeter"] = {"err_code": -1, "err_msg": "busy"}

    bench.bend(change)
    slow(monkeypatch, 0.002)
    stop, stale, stored = asyncio.Event(), [], 0

    async def sysinfo_loop():
        while not stop.is_set():
            await bench.poll(sysinfo=True)
            await asyncio.sleep(rng.random() * 0.01)

    task = asyncio.create_task(sysinfo_loop())
    for _ in range(60):
        bench.written.clear()
        before = state["now"]
        await bench.poll()
        for point in bench.written:
            if point["equipment_type"] == "device" and kind == "strip":
                continue
            stored += 1
            if point["emeter"]["power_mw"] <= before:
                stale.append((before, point["emeter"]["power_mw"]))
    stop.set()
    await task
    assert stored > 20
    assert stale == []


@pytest.mark.parametrize(
    ("kind", "protocol"), [("plug", "iot"), ("strip", "iot"), ("strip", "smart")]
)
async def test_both_polls_survive_a_replaced_login_at_once(make_bench, kind, protocol):
    bench = await make_bench(kind, protocol)
    bench.login(USERNAME, SETUP_PASSWORD)
    assert (await bench.poll())["ok"] == 1
    bench.login(USERNAME, PASSWORD)
    emeter, sysinfo = await asyncio.gather(bench.poll(), bench.poll(sysinfo=True))
    assert (emeter["ok"], sysinfo["ok"]) == (1, 1)
    assert (await bench.poll())["ok"] == 1


@pytest.mark.parametrize("credentials", [None, Credentials()])
async def test_a_client_with_no_login_offers_none_after_a_refusal(
    make_bench, credentials
):
    from app.collector.kasa_compat import with_klap_recovery

    bench = await make_bench()
    config = DeviceConfig(
        host=HOST,
        credentials=credentials,
        connection_type=bench.device.config.connection_type,
    )
    bench.login("", "")
    device = await Device.connect(config=config)
    try:
        before = device.protocol._transport._local_auth_hash
        bench.login(USERNAME, PASSWORD)
        with pytest.raises(KasaException):
            await with_klap_recovery(device, device.update)
        assert device.protocol._transport._local_auth_hash == before
    finally:
        await device.disconnect()


async def test_a_smart_strip_is_not_locked_out_by_a_replaced_login(make_bench):
    # python-kasa swallows a SMART device's refused login: update() fails on what is missing.
    bench = await make_bench("strip", "smart")
    bench.login(USERNAME, SETUP_PASSWORD)
    assert (await bench.poll())["ok"] == 1
    bench.login(USERNAME, PASSWORD)
    assert [(await bench.poll())["ok"] for _ in range(3)] == [1, 1, 1]


async def test_a_strip_costs_one_request_and_one_per_outlet(make_bench):
    bench = await make_bench("strip")
    requests = []
    bench.bend(lambda request, _reply: requests.append(request))
    assert (await bench.poll())["ok"] == 1
    assert [set(r) for r in requests] == [{"system"}] + [{"context", "emeter"}] * 6


def spoil_replies(monkeypatch, spoil, times):
    """The device's next ``times`` replies to a query arrive as ``spoil(body)``."""
    real = HttpClient.post
    queries: list[str] = []

    async def post(self, url, **kwargs):
        status, body = await real(self, url, **kwargs)
        if str(url).endswith("/request"):
            queries.append(str(url))
            if len(queries) <= times:
                body = spoil(body)
        return status, body

    monkeypatch.setattr(HttpClient, "post", post)
    return queries


SPOILED = {
    "truncated": lambda body: body[:-5],
    "html": lambda _body: b"<html><body>busy</body></html>",
    "bad-signature": lambda body: bytes(32) + body[32:],
}


@pytest.mark.parametrize("sysinfo", [False, True])
@pytest.mark.parametrize("kind", SPOILED)
async def test_one_unusable_reply_costs_no_reading(
    make_bench, monkeypatch, kind, sysinfo
):
    bench = await make_bench()
    spoil_replies(monkeypatch, SPOILED[kind], times=1)
    assert (await bench.poll(sysinfo=sysinfo))["ok"] == 1
    assert len(bench.sysinfos if sysinfo else bench.written) == 1


async def test_a_device_that_keeps_sending_unusable_replies_is_asked_twice(
    make_bench, monkeypatch
):
    bench = await make_bench()
    queries = spoil_replies(monkeypatch, SPOILED["truncated"], times=99)
    assert (await bench.poll())["failed"] == 1
    assert len(queries) == 2
    assert bench.written == []


async def test_a_refused_login_is_not_asked_again(make_bench):
    from kasa.exceptions import AuthenticationError

    from app.collector.kasa_compat import with_klap_recovery

    bench = await make_bench()
    calls = []

    async def refused():
        calls.append(1)
        raise AuthenticationError("refused")

    with pytest.raises(AuthenticationError):
        await with_klap_recovery(bench.device, refused)
    assert calls == [1]


def _count_posts(monkeypatch, fail=None):
    posts: list[str] = []
    real = HttpClient.post

    async def post(self, url, **kwargs):
        posts.append(str(url).rsplit("/", 1)[-1])
        if fail is not None:
            raise fail()
        return await real(self, url, **kwargs)

    monkeypatch.setattr(HttpClient, "post", post)
    return posts


async def _posts_of_one_update_then_recovery(bench, posts):
    """What one device.update() costs, and what the poll's wrapped one costs."""
    from app.collector.kasa_compat import with_klap_recovery

    with pytest.raises(KasaException):
        await bench.device.update()
    single = list(posts)
    posts.clear()
    with pytest.raises(KasaException):
        await with_klap_recovery(bench.device, bench.device.update)
    return single, list(posts)


@pytest.mark.parametrize(("kind", "protocol"), [("plug", "iot"), ("strip", "smart")])
async def test_a_refused_login_is_offered_once_per_poll(
    make_bench, monkeypatch, kind, protocol
):
    bench = await make_bench(kind, protocol)
    bench.login(USERNAME, "a-password-the-owner-changed")
    posts = _count_posts(monkeypatch)
    single, wrapped = await _posts_of_one_update_then_recovery(bench, posts)
    # The first request of `single` may still ride the old session: compare handshakes.
    assert wrapped.count("handshake1") <= single.count("handshake1")


@pytest.mark.parametrize(("kind", "protocol"), [("plug", "iot"), ("strip", "smart")])
async def test_a_dead_device_is_not_asked_again(
    make_bench, monkeypatch, kind, protocol
):
    bench = await make_bench(kind, protocol)
    posts = _count_posts(monkeypatch, fail=lambda: _ConnectionError("refused"))
    single, wrapped = await _posts_of_one_update_then_recovery(bench, posts)
    assert len(wrapped) <= len(single)


async def test_both_polls_of_a_strip_recover_at_once(make_bench, monkeypatch):
    bench = await make_bench("strip", "iot")
    spoil_replies(monkeypatch, SPOILED["bad-signature"], times=2)
    outcomes = await asyncio.gather(bench.poll(), bench.poll(sysinfo=True))
    assert [o["ok"] for o in outcomes] == [1, 1]
    assert len(bench.sysinfos) == 1
    assert len(bench.written) == len({p.get("plug_id") for p in bench.written})


async def test_the_second_call_is_cut_by_the_fetch_deadline(make_bench, monkeypatch):
    bench = await make_bench()
    real = HttpClient.post
    seen = []

    async def post(self, url, **kwargs):
        status, body = await real(self, url, **kwargs)
        if str(url).endswith("/request"):
            seen.append(1)
            if len(seen) == 1:
                return status, body[:-5]
            await asyncio.sleep(30)
        return status, body

    monkeypatch.setattr(HttpClient, "post", post)
    outcome = await asyncio.wait_for(bench.poll(interval=1), 3)
    assert outcome["failed"] == 1
    assert bench.written == []
    assert not bench.device.protocol._query_lock.locked()
