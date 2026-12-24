"""What a failed cycle logs: a device's error may quote what it was sent, so the message names
the type of each error, and the error itself goes through the traceback, which is scrubbed."""

import asyncio
import logging
from types import SimpleNamespace

import pytest

from app.collector.device_manager import DeviceManager
from app.collector.kasa_api import KasaAPI
from app.collector.poller import Poller
from app.core.config import Config

TEXT = "what the device was sent"


async def _nothing(*args):
    return None


async def _fail(*args):
    raise RuntimeError(TEXT)


async def _through_poller(method: str) -> None:
    async def stop(**kwargs):
        raise asyncio.CancelledError  # ends the endless loop after one cycle

    poller = object.__new__(Poller)
    poller.logger = logging.getLogger("test")
    poller._fetch_counted = _fail
    poller.storage = SimpleNamespace(write_collector_metrics=stop)
    with pytest.raises(asyncio.CancelledError):
        await getattr(poller, method)({"10.0.0.1": object()})


async def _through_manager(monkeypatch) -> None:
    async def discover():
        return {"10.0.0.1": SimpleNamespace(alias="a", host="h")}

    monkeypatch.setattr(KasaAPI, "discover_devices", discover)
    monkeypatch.setattr("app.collector.device_manager.get_hostname_cached", _nothing)
    monkeypatch.setattr(Config, "KASA_COLLECTOR_ENABLE_AUTO_DISCOVERY", True)
    manager = DeviceManager(logging.getLogger("test"))
    manager.reconcile_manual_devices = _nothing
    manager.remove_missing_devices = _nothing
    manager.reclaim_retired_devices = _nothing
    manager._authenticate_device_with_retry = _fail
    await manager.discover_devices()


@pytest.mark.parametrize(
    "where", ["periodic_emeter_fetch", "periodic_sysinfo_fetch", "discover_devices"]
)
async def test_a_failed_cycle_names_the_error_type_and_keeps_the_error_in_the_traceback(
    caplog, monkeypatch, where
):
    if where == "discover_devices":
        await _through_manager(monkeypatch)
    else:
        await _through_poller(where)

    (record,) = [r for r in caplog.records if r.levelno == logging.ERROR]
    assert record.getMessage().endswith(": RuntimeError")
    assert TEXT not in record.getMessage()
    assert record.exc_info is not None
    assert isinstance(record.exc_info[1], ExceptionGroup)
    assert TEXT in str(record.exc_info[1].exceptions[0])
