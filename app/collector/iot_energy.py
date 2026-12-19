"""The live energy reading of an IOT device, asked for on its own.

``device.update()`` queries every module python-kasa knows, keeps the last reply under the
new one, and stops asking for energy once a reply carries an error for it. A reading taken
from that state can be an earlier poll's, and over KLAP an HS300 costs 21 requests. The
energy poll stores one thing, so it asks for that: one request per plug or outlet, and only
what the reply holds is a reading.
"""

from collections.abc import Sequence
from typing import Any

from kasa.emeterstatus import EmeterStatus
from kasa.iot import IotDevice, IotStrip
from kasa.iot.iotstrip import merge_sums


class UnstorableReading(Exception):
    """A device answered, but with no reading that can be stored (an error in its place,
    a malformed payload, an emeter it lost).

    A device fault, not a storage one: the poller counts it as ``failed``, never as
    ``write_failed``, and the device still counts as reachable. It is never retried.
    """


async def _realtime(device: IotDevice, request: dict[str, Any]) -> EmeterStatus:
    target = device.emeter_type
    reply = await device.protocol.query(request | {target: {"get_realtime": {}}})
    answer = reply.get(target)
    reading = answer.get("get_realtime") if isinstance(answer, dict) else None
    if not isinstance(reading, dict):
        raise UnstorableReading(
            f"{device.host} answered without an energy reading: {answer!r}"
        )
    return EmeterStatus(reading)


async def read_energy(device: IotDevice) -> list[EmeterStatus]:
    """The device's reading now, or one per outlet of a strip, in the strip's order.

    Raises UnstorableReading when the device, or any outlet, answers without one: a strip
    is read whole or not at all.
    """
    if not isinstance(device, IotStrip):
        return [await _realtime(device, {})]
    return [
        await _realtime(device, {"context": {"child_ids": [outlet.child_id]}})
        for outlet in device.children
    ]


def strip_total(outlets: Sequence[EmeterStatus]) -> EmeterStatus:
    """A strip's reading: its outlets' sum, with the voltage averaged, as python-kasa's."""
    total = merge_sums(list(outlets))
    total["voltage_mv"] = int(total["voltage_mv"] / len(outlets))
    return EmeterStatus(total)
