"""The live energy reading of an IOT device, asked for on its own.

``device.update()`` queries every module python-kasa knows, keeps the last reply under the
new one, and stops asking for energy once a reply carries an error for it. A reading taken
from that state can be an earlier poll's, and over KLAP an HS300 costs 21 requests. The
energy poll stores one thing, so it asks for that: one request per plug, or per outlet after
one for the strip, and only what the reply holds is a reading.

The device's identity is asked for too. Its readings are tagged with the name and id of the
last sysinfo, and an address can pass to another device between two polls.
"""

from collections.abc import Sequence
from typing import Any

from kasa.emeterstatus import EmeterStatus
from kasa.iot import IotDevice, IotStrip
from kasa.iot.iotstrip import merge_sums

from app.storage.influxdb import device_id_of

_SYSINFO: dict[str, Any] = {"system": {"get_sysinfo": {}}}


class UnstorableReading(Exception):
    """A device answered, but with no reading that can be stored (an error in its place,
    a malformed payload, an emeter it lost).

    A device fault, not a storage one: the poller counts it as ``failed``, never as
    ``write_failed``, and the device still counts as reachable. It is never retried.
    """


def _part(device: IotDevice, reply: Any, target: str, command: str) -> dict[str, Any]:
    """One command's answer in a reply, or UnstorableReading naming what came instead."""
    answer = reply.get(target) if isinstance(reply, dict) else reply
    part = answer.get(command) if isinstance(answer, dict) else None
    if not isinstance(part, dict):
        raise UnstorableReading(
            f"{device.host} answered without {target}.{command}: {answer!r:.200}"
        )
    return part


async def read_energy(device: IotDevice) -> list[EmeterStatus]:
    """The device's reading now, or one per outlet of a strip, in the strip's order.

    Raises UnstorableReading when the device answered with nothing to store: no reading
    from it or from any outlet (a strip is read whole or not at all), no emeter, or another
    device's identity. The device is then updated, so the next poll files it as that one.
    """
    target = device.emeter_type
    energy: dict[str, Any] = {target: {"get_realtime": {}}}
    strip = isinstance(device, IotStrip)
    with_reading = not strip and device.has_emeter

    reply = await device.protocol.query(_SYSINFO | (energy if with_reading else {}))
    found = device_id_of(_part(device, reply, "system", "get_sysinfo"))
    if found != device_id_of(device.sys_info):
        await device.update(update_children=False)
        raise UnstorableReading(f"another device now answers at {device.host}")
    if with_reading:
        return [EmeterStatus(_part(device, reply, target, "get_realtime"))]
    if not strip or not device.children:
        raise UnstorableReading(f"{device.host} reports no emeter to read")

    readings = []
    for outlet in device.children:
        context = {"context": {"child_ids": [outlet.child_id]}}
        reply = await device.protocol.query(context | energy)
        readings.append(EmeterStatus(_part(device, reply, target, "get_realtime")))
    return readings


def strip_total(outlets: Sequence[EmeterStatus]) -> EmeterStatus:
    """A strip's reading: its outlets' sum, with the voltage averaged, as python-kasa's."""
    total = merge_sums(list(outlets))
    total["voltage_mv"] = int(total["voltage_mv"] / len(outlets))
    return EmeterStatus(total)
