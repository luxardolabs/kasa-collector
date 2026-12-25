"""Local fixes for the python-kasa defects that cost the collector a device's readings.

``with_klap_recovery`` makes a failed call to a KLAP device once more in two cases:

- The login matched python-kasa's fallback (the account e-mail with Kasa's public setup
  password), which REPLACES the configured login in that client: it then never offers the
  account's password again. The configured one is put back first.
- An IOT device answered with something that is not a KLAP message (a truncated body, a
  plain html page, a bad signature) or with an HTTP error, at the login too. python-kasa drops the session and raises a bare
  ``KasaException`` without asking again, and the next call logs in afresh.

``reclass_strip_if_needed`` is TEMPORARY: delete it the moment upstream classifies IOT
devices from sysinfo on the DISCOVERY path too. It vendors nothing: it rebuilds a
mis-classed device after ``update()``, so an upstream fix makes it a no-op, and
``verify_still_needed()`` says so out loud at startup.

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
from collections.abc import Awaitable, Callable

from kasa import Device, Discover, KasaException
from kasa.iot import IotDevice, IotStrip
from kasa.transports import KlapTransport

# A named logger whose level the entrypoint sets (KASA_COLLECTOR_LOG_LEVEL_KASA_API): this
# module's whole value is announcing itself -- that a device needed the fix and, via
# verify_still_needed(), that the fix has become DEAD and should be deleted. A shim whose
# announcements are filtered out by the default level is a shim nobody knows is there.
logger = logging.getLogger("KasaCompat")


def _replaced_login(device: Device) -> tuple[KlapTransport, bytes] | None:
    """A KLAP client whose configured login another has replaced, and that login's hash."""
    transport = getattr(getattr(device, "protocol", None), "_transport", None)
    if not isinstance(transport, KlapTransport) or not transport._credentials:
        return None
    configured = transport.generate_auth_hash(transport._credentials)
    return None if transport._local_auth_hash == configured else (transport, configured)


def _lost_its_session(device: Device, error: KasaException) -> bool:
    """Whether an IOT device's KLAP reply was unusable, so python-kasa dropped the session.

    Such a reply raises ``KasaException`` itself. Its subclasses each say something else (a
    refused login, a timeout, no connection, the device's own error) and are not asked
    again. A SMART device's update() raises the bare class for those too, as a missing
    response, so there it tells nothing.
    """
    transport = getattr(getattr(device, "protocol", None), "_transport", None)
    return (
        type(error) is KasaException
        and isinstance(device, IotDevice)
        and isinstance(transport, KlapTransport)
    )


async def with_klap_recovery[T](device: Device, call: Callable[[], Awaitable[T]]) -> T:
    """``call()``, made once more if a replaced login or an unusable reply failed it.

    On a replaced login any python-kasa error counts: a SMART device's update() reports a
    refused login as a missing response. The login is looked at before the call too: the
    device's other poll, failing on it at the same time, may have put the configured one
    back already.
    """
    replaced = _replaced_login(device)
    try:
        return await call()
    except KasaException as e:
        replaced = _replaced_login(device) or replaced
        if replaced is not None:
            transport, configured = replaced
            transport._local_auth_hash = configured
            logger.info(
                "%s: trying the configured login again after: %s", device.host, e
            )
        elif _lost_its_session(device, e):
            logger.info("%s: asking again in a new session after: %s", device.host, e)
        else:
            raise
        return await call()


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
