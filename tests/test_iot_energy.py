"""The energy poll asks an IOT device for its reading and its identity, and nothing else."""

import asyncio
import logging

import pytest
from kasa import Device, DeviceConfig
from kasa.iot import IotBulb, IotPlug, IotStrip

from tests import test_poll_device_faults as faults

pytestmark = pytest.mark.unit

make_bench = faults.make_bench
HOST = faults.HOST
OLD, NEW = "8006-OLD-DEVICE", "8006-NEW-DEVICE"


def become(bench, device_id, alias, **changes):
    """Another device answers at this address from now on (and knows no session)."""
    iot = bench.fake.IOT
    for name, value in {"DEVICE_ID": device_id, "ALIAS": alias, **changes}.items():
        bench.monkeypatch.setattr(iot, name, value)
    for server in bench.servers:
        server.sessions.clear()


async def kill(bench):
    bench.server.close()
    bench.server.close_clients()


@pytest.mark.parametrize("refresh", ["control-after-sysinfo", "energy-poll-alone"])
async def test_a_reading_is_filed_under_the_device_that_gave_it(make_bench, refresh):
    bench = await make_bench()
    become(bench, OLD, "Fridge")
    await bench.poll(sysinfo=True)
    assert (await bench.poll())["ok"] == 1
    assert (bench.written[0]["device_id"], bench.written[0]["alias"]) == (OLD, "Fridge")
    bench.written.clear()

    become(bench, NEW, "Heater")  # two plugs swapped leases after a router restart
    if refresh == "control-after-sysinfo":
        await bench.poll(sysinfo=True)
    for _ in range(4):  # the energy polls of one sysinfo interval
        await bench.poll()
    assert {(p["device_id"], p["alias"]) for p in bench.written} == {(NEW, "Heater")}
    # The poll that finds the new device is spent on learning what it is.
    assert len(bench.written) == (4 if refresh == "control-after-sysinfo" else 3)


async def test_a_plug_at_a_strips_old_address_is_not_stored_as_six_outlets(
    make_bench,
):
    bench = await make_bench("strip")
    assert (await bench.poll())["ok"] == 1
    assert isinstance(bench.device, IotStrip)
    bench.written.clear()
    become(bench, NEW, "Heater", IS_STRIP=False, KIND="plug", MODEL="HS110(US)")
    # A plug has no outlets: it answers for itself whatever the context says.
    for _ in range(3):
        await bench.poll()
    assert bench.written == []


async def test_an_xor_reading_is_filed_under_the_device_that_gave_it(make_bench):
    bench = await make_bench()  # only for its poller and its fake_kasa module
    iot, writers = bench.fake.IOT, []

    async def serve(reader, writer):
        writers.append(writer)
        await iot.tcp_handler(reader, writer)

    server = await asyncio.start_server(serve, HOST, 0)
    become(bench, OLD, "Fridge")
    device = IotPlug(
        HOST,
        config=DeviceConfig(
            host=HOST, port_override=server.sockets[0].getsockname()[1]
        ),
    )
    klap, bench.device = bench.device, device
    try:
        await device.update()
        assert (await bench.poll())["ok"] == 1
        assert bench.written[0]["device_id"] == OLD
        bench.written.clear()
        become(bench, NEW, "Heater")
        for writer in writers:
            writer.close()
        assert [(await bench.poll())["ok"] for _ in range(2)] == [0, 1]
        assert {p["device_id"] for p in bench.written} == {NEW}
    finally:
        await device.disconnect()
        server.close()
        bench.device = klap


def _no_feature(_request, reply):
    if "system" in reply:
        reply["system"]["get_sysinfo"]["feature"] = "TIM"


async def _dead(make_bench, monkeypatch, case):
    if case == "strip-without-outlets":
        monkeypatch.setattr(
            faults.Bench,
            "start",
            faults._start_booting({"booting": True}, faults.Bench.start),
        )
        bench = await make_bench("strip")
        assert bench.device.children == []
    else:
        bench = await make_bench()
        if case == "plug-lost-its-emeter":
            bench.bend(_no_feature)
    assert (await bench.poll(sysinfo=True))["ok"] == 1
    await kill(bench)
    bench.reached.clear()
    return bench


CASES = ["control-plug", "plug-lost-its-emeter", "strip-without-outlets"]


@pytest.mark.parametrize("case", CASES)
async def test_a_dead_device_is_not_counted_reachable(make_bench, monkeypatch, case):
    bench = await _dead(make_bench, monkeypatch, case)
    assert (await bench.poll(interval=2))["failed"] == 1
    assert bench.reached == []


@pytest.mark.parametrize("reply", [[], None, "busy", 7], ids=repr)
async def test_a_reply_that_is_no_object_is_an_answer(make_bench, monkeypatch, reply):
    bench = await make_bench()
    monkeypatch.setattr(bench.fake.IOT, "handle", lambda _request: reply)
    assert (await bench.poll())["failed"] == 1
    assert bench.written == []
    assert bench.reached == [HOST]


@pytest.mark.parametrize("shape", ["reading", "answer"])
async def test_a_huge_reply_is_not_logged_whole(make_bench, caplog, shape):
    bench = await make_bench()
    junk = "A" * 200_000

    def change(_request, reply):
        if "emeter" in reply:
            reply["emeter"] = (
                {"get_realtime": {"x": junk}} if shape == "reading" else junk
            )

    bench.bend(change)
    caplog.set_level(logging.INFO)
    caplog.clear()
    await bench.poll()
    size = sum(len(r.getMessage()) for r in caplog.records)
    assert size < 10_000, f"{shape}: {size} characters in {len(caplog.records)} lines"


@pytest.mark.parametrize(
    "bad", [None, "12", float("nan"), float("inf"), [], {}], ids=repr
)
@pytest.mark.parametrize("field", ["power_mw", "voltage_mv", "total_wh"])
async def test_a_strip_with_one_bad_value_stores_no_partial_strip(
    make_bench, bad, field
):
    bench = await make_bench("strip")

    def change(request, reply):
        ids = request.get("context", {}).get("child_ids", [""])
        if "emeter" in reply and ids[0].endswith("03"):
            reply["emeter"]["get_realtime"][field] = bad

    bench.bend(change)
    outcome = await bench.poll()
    assert bench.reached == [HOST]
    assert len(bench.written) in (0, 7)
    assert outcome["ok"] == (1 if bench.written else 0)


async def test_a_bulbs_reading_is_stored(make_bench):
    bench = await make_bench()
    target = "smartlife.iot.common.emeter"

    def change(request, reply):
        if "system" in reply:
            info = reply["system"]["get_sysinfo"]
            info.update(
                mic_type="IOT.SMARTBULB",
                mic_mac="50C7BF000001",
                model="KL110(US)",
                is_dimmable=1,
                is_color=0,
                is_variable_color_temp=0,
                light_state={"on_off": 1, "brightness": 50, "mode": "normal"},
                preferred_state=[],
            )
            for key in ("type", "mac", "feature"):
                info.pop(key, None)
        if target in request:
            reply[target]["get_realtime"] = {"power_mw": 8600, "err_code": 0}
        clock = "smartlife.iot.common.timesetting"
        if clock in request:
            reply[clock] = bench.fake.IOT.handle_time

    bench.fake.IOT.handle_time = bench.fake.IOT.handle(
        {"time": {"get_time": {}, "get_timezone": {}}}
    )["time"]
    bench.bend(change)
    plug, config = bench.device, bench.device.config
    bench.device = await Device.connect(config=config)
    try:
        assert isinstance(bench.device, IotBulb)
        assert (await bench.poll())["ok"] == 1
        assert bench.written[0]["emeter"]["power_mw"] == 8600
    finally:
        await bench.device.disconnect()
        bench.device = plug
