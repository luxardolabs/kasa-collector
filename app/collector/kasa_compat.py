"""Local fixes for the python-kasa defects that cost the collector a device's readings.

``reclass_strip_if_needed`` is TEMPORARY: delete it the moment upstream classifies IOT
devices from sysinfo on the DISCOVERY path too. It vendors nothing: it rebuilds a
mis-classed device after ``update()``, so an upstream fix makes it a no-op, and
``verify_still_needed()`` says so out loud at startup.

``update_fresh`` updates a device so that what is read afterwards is this update's:

- python-kasa merges each IOT reply over the last one, and stops asking for energy once a
  reply carries an error for it, so a reading that did not arrive would be read again as
  new. The last energy reading is dropped first: a missing one then fails the update.
- A KLAP login that matches python-kasa's fallback (the account e-mail with Kasa's public
  setup password) REPLACES the configured login in that client, which then never offers
  the account's password again. When a device refuses the replaced login, the configured
  one is put back and the update is tried once more.

The re-class, in detail:

The affected devices are HS300(US) hw 2.0 on firmware ``1.1.2 Build 241220``. That build
removed the legacy XOR listener for KLAP-capable clients, reporting ``IOT.SMARTPLUGSWITCH``
/ ``KLAP`` / ``login_version: 2``. Strips still on ``1.0.21 Build 210524`` speak XOR and
are unaffected.

python-kasa 0.11.0.1 itself handles the rest: ``get_protocol`` honours
``login_version``, so a v2 device gets ``KlapTransportV2`` and authenticates, and
``_connect`` reads sysinfo over any transport, so ``Device.connect`` builds an
``IotStrip`` with its outlets.

What the re-class covers is DISCOVERY. ``Discover._get_device_instance()`` is synchronous and still
picks the class from the family table, where ``IOT.SMARTPLUGSWITCH`` is ``IotPlug``. The
probe saw every KLAP strip arrive from ``Discover.discover()`` as an ``IotPlug`` with no
children, so no per-outlet emeter. ``reclass_strip_if_needed()`` corrects that after
``update()``, when ``sys_info["children"]`` is the reliable signal. Upstream: #1748.
"""

import inspect
import logging
from functools import partial

from kasa import AuthenticationError, Device, Discover, Module
from kasa.iot import IotDevice, IotStrip
from kasa.transports import KlapTransport

# A named logger whose level the entrypoint sets (KASA_COLLECTOR_LOG_LEVEL_KASA_API): this
# module's whole value is announcing itself -- that a device needed the fix and, via
# verify_still_needed(), that the fix has become DEAD and should be deleted. A shim whose
# announcements are filtered out by the default level is a shim nobody knows is there.
logger = logging.getLogger("KasaCompat")


async def reclass_strip_if_needed(device: Device) -> Device:
    """Rebuild a multi-outlet device as ``IotStrip`` when it was built as ``IotPlug``.

    Call AFTER ``device.update()``, so ``sys_info`` is populated. A device whose sysinfo
    carries ``children`` is a strip; if python-kasa handed us a plain
    ``IotDevice``/``IotPlug`` for it (the discovery path), rebuild on the SAME protocol
    object so the established KLAP session is reused rather than re-handshaked.

    Returns the original device untouched in every other case, including when it is
    already an ``IotStrip`` (the XOR path, and ``Device.connect`` since 0.11), so this
    is a no-op on healthy devices.
    """
    if isinstance(device, IotStrip) or not isinstance(device, IotDevice):
        return device

    children = (device.sys_info or {}).get("children")
    if not children:
        return device

    logger.info(
        "kasa_compat: %s reports %d child outlets but was built as %s — rebuilding as "
        "IotStrip so per-outlet emeter is collected (python-kasa#1748)",
        device.host,
        len(children),
        type(device).__name__,
    )
    strip = IotStrip(device.host, protocol=device.protocol)
    await strip.update()
    return strip


def _forget_energy(device: Device) -> None:
    """Drop the last energy reading of an IOT device, or of each outlet of an IOT strip."""
    if not isinstance(device, IotDevice):
        return
    for target in device.children if isinstance(device, IotStrip) else [device]:
        # A new dict: an outlet that was never updated still shares its strip's.
        if isinstance(target, IotDevice) and (
            energy := target.modules.get(Module.Energy)
        ):
            target._last_update = {
                key: value
                for key, value in target._last_update.items()
                if key != energy._module
            }


def _restore_login(device: Device) -> bool:
    """Put the configured login back in a KLAP client; True when another had replaced it."""
    transport = device.protocol._transport
    if not isinstance(transport, KlapTransport) or not transport._credentials:
        return False
    configured = transport.generate_auth_hash(transport._credentials)
    if transport._local_auth_hash == configured:
        return False
    transport._local_auth_hash = configured
    return True


async def update_fresh(device: Device, *, outlets: bool = True) -> None:
    """``device.update()``, after which every energy reading is this update's.

    With ``outlets`` False an IOT strip's outlets are not read, and keep the readings they
    have: each outlet costs several requests, and the strip's own sysinfo needs none.
    """
    if not outlets and isinstance(device, IotStrip):
        read = partial(device.update, update_children=False)
    else:
        _forget_energy(device)
        read = device.update
    try:
        await read()
    except AuthenticationError:
        if not _restore_login(device):
            raise
        logger.info("%s refused its login; trying the configured one", device.host)
        await read()


def discovery_classes_from_family() -> bool:
    """True while upstream discovery still picks the device class from the family table."""
    src = inspect.getsource(Discover._get_device_instance)
    return "get_device_class_from_family" in src and "sys_info" not in src


def verify_still_needed() -> bool:
    """Report whether the discovery defect is still upstream; log loudly once it is gone.

    A fix that silently stops applying is the hollow green this module would otherwise
    become. Checked at startup, so an upstream fix surfaces as a prompt to DELETE the
    re-class rather than as a wrapper quietly doing nothing for another year.
    """
    if discovery_classes_from_family():
        logger.info(
            "kasa_compat: python-kasa discovery still classes IOT devices by family "
            "(python-kasa#1748) — KLAP strips are re-classed after update()."
        )
        return True
    logger.warning(
        "kasa_compat: python-kasa's Discover no longer picks the class from the family "
        "table alone — #1748 looks FIXED upstream. Re-test the KLAP strips without "
        "reclass_strip_if_needed() and delete it."
    )
    return False
