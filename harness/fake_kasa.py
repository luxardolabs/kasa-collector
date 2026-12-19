"""Fake Kasa (IOT-protocol) device emulator for the e2e test harness.

Speaks the legacy TP-Link IOT protocol (XOR "autokey" cipher over UDP + TCP 9999)
well enough that python-kasa's `Discover.discover_single()` + `Device.update()`
build a real device and read live energy-meter data — so the collector can be
tested end-to-end against device types you don't physically own, no hardware.

One image emulates any device; configure via environment:
    KASA_FAKE_KIND   plug | plug_noemeter | strip   (default plug)
    KASA_FAKE_MODEL  device model         (default depends on kind)
    KASA_FAKE_ALIAS  friendly name        (default "Fake <MODEL>")
    KASA_FAKE_ID     deviceId             (default derived from alias)
    KASA_FAKE_MAC    MAC address          (default 50:C7:BF:00:00:01)
    KASA_FAKE_BASE_W base power in watts   (default 42.0)
    KASA_FAKE_OUTLETS strip outlet count   (default 6; strip only)
    KASA_FAKE_LEGACY_UNITS true: report emeter in A / V / W / kWh floats under
                      current/voltage/power/total, as HS110 hardware v1 firmware does
    KASA_FAKE_OUTLET_ALIAS one alias for EVERY outlet (default "<ALIAS> Outlet <n>";
                      strip only): outlets a user left with the same name

Device kinds:
    plug           — smart plug WITH energy monitoring (e.g. HS110, KP115)
    plug_noemeter  — smart plug WITHOUT energy monitoring (e.g. HS103)
    strip          — multi-outlet power strip, per-outlet emeter (e.g. HS300)

Standard library only (the logging module it shares with the collector included). Not part of the app package; test tooling only.
"""

import asyncio
import contextlib
import json
import logging
import math
import os
import random
import socket
import struct
import time
from typing import Any

from app.core.logging_config import configure_logging
from harness.liveness import keep_alive

logger = logging.getLogger("fake-kasa")

KEY0 = 0xAB
PORT = 9999


def encrypt(s: str) -> bytes:
    key = KEY0
    out = bytearray()
    for c in s.encode():
        key ^= c
        out.append(key)
    return bytes(out)


def decrypt(data: bytes) -> str:
    key = KEY0
    out = bytearray()
    for c in data:
        out.append(key ^ c)
        key = c
    return out.decode(errors="replace")


KIND = os.getenv("KASA_FAKE_KIND", "plug")
_DEFAULT_MODEL = {
    "plug": "HS110(US)",
    "plug_noemeter": "HS103(US)",
    "strip": "HS300(US)",
}
MODEL = os.getenv("KASA_FAKE_MODEL", _DEFAULT_MODEL.get(KIND, "HS110(US)"))
ALIAS = os.getenv("KASA_FAKE_ALIAS", f"Fake {MODEL}")
DEVICE_ID = os.getenv(
    "KASA_FAKE_ID", "8006" + "".join(f"{ord(c):02X}" for c in ALIAS)[:20]
)
MAC = os.getenv("KASA_FAKE_MAC", "50:C7:BF:00:00:01")
BASE_W = float(os.getenv("KASA_FAKE_BASE_W", "42.0"))
# Answer UNICAST only -- deaf to broadcast discovery, exactly like the real devices in
# KASACOLLEC-70. Captured on the wire, those plugs emitted nothing in response to a
# broadcast while siblings on the same segment replied, yet answered a direct query
# instantly with full emeter data. Modelled by binding UDP to this container's own
# address instead of 0.0.0.0: a socket bound to a unicast address never receives
# broadcast, which is the mechanism rather than an approximation of it.
UNICAST_ONLY = os.getenv("KASA_FAKE_UNICAST_ONLY", "false").lower() in (
    "1",
    "true",
    "yes",
)
# Seconds to answer broadcast normally before going deaf to it. 0 disables. This models
# the live sequence rather than just the end state: the device IS discovered, gets
# collected, and only then stops answering broadcast -- which is what made the collector
# delete it. A device that was never discoverable is a different (and easier) case.
DEAF_AFTER = float(os.getenv("KASA_FAKE_DEAF_AFTER", "0"))
OUTLETS = int(os.getenv("KASA_FAKE_OUTLETS", "6"))
LEGACY_UNITS = os.getenv("KASA_FAKE_LEGACY_UNITS", "false").lower() in (
    "1",
    "true",
    "yes",
)
OUTLET_ALIAS = os.getenv("KASA_FAKE_OUTLET_ALIAS", "")

HAS_EMETER = KIND in ("plug", "strip")
IS_STRIP = KIND == "strip"

# Per-emeter live state (keyed by child id, or "" for the top-level device).
_start = time.time()
_totals: dict[str, float] = {}


def _emeter_realtime(key: str, base_w: float) -> dict[str, int | float]:
    t = time.time() - _start
    # Deterministic-ish base + slow sway + jitter; unique phase per key.
    phase = (hash(key) % 100) / 100.0 * math.tau
    power_w = max(
        0.5, base_w + base_w * 0.25 * math.sin(t / 30.0 + phase) + random.uniform(-2, 2)
    )
    voltage_v = 120.0 + random.uniform(-0.8, 0.8)
    current_a = power_w / voltage_v
    _totals[key] = _totals.get(key, 1000.0) + power_w / 3600.0
    if LEGACY_UNITS:
        # HS110 hardware v1 firmware: A / V / W / kWh as floats, unsuffixed keys.
        return {
            "voltage": round(voltage_v, 3),
            "current": round(current_a, 4),
            "power": round(power_w, 3),
            "total": round(_totals[key] / 1000.0, 4),
            "err_code": 0,
        }
    return {
        "voltage_mv": int(voltage_v * 1000),
        "current_ma": int(current_a * 1000),
        "power_mw": int(power_w * 1000),
        "total_wh": int(_totals[key]),
        "err_code": 0,
    }


def _children() -> list[dict[str, Any]]:
    out: list[dict[str, Any]] = []
    for i in range(OUTLETS):
        out.append(
            {
                "id": f"{DEVICE_ID}{i:02d}",
                "state": 1,
                "alias": OUTLET_ALIAS or f"{ALIAS} Outlet {i + 1}",
                "on_time": 3600 + i * 60,
                "next_action": {"type": -1},
            }
        )
    return out


def sysinfo() -> dict[str, Any]:
    info: dict[str, Any] = {
        "sw_ver": "1.2.5 Build 171213 Rel.101523",
        "hw_ver": "1.0",
        "type": "IOT.SMARTPLUGSWITCH",
        "model": MODEL,
        "mac": MAC,
        "deviceId": DEVICE_ID,
        "hwId": "FAKE0000000000000000000000000001",
        "fwId": "FAKE0000000000000000000000000001",
        "oemId": "FAKE0000000000000000000000000001",
        "alias": ALIAS,
        "dev_name": "Wi-Fi Smart Device (Fake)",
        "icon_hash": "",
        "active_mode": "none",
        "feature": "TIM:ENE" if HAS_EMETER else "TIM",
        "updating": 0,
        "rssi": -45,
        "led_off": 0,
        "latitude": 0,
        "longitude": 0,
        "err_code": 0,
    }
    if IS_STRIP:
        info["children"] = _children()
        info["child_num"] = OUTLETS
    else:
        info["relay_state"] = 1
        info["on_time"] = 3600
    return info


def _child_base_w(child_id: str) -> float:
    # Vary base load per outlet so the dashboards show distinct series.
    try:
        idx = int(child_id[-2:])
    except ValueError:
        idx = 0
    return BASE_W * (0.5 + 0.3 * idx)


def handle(query: dict[str, Any]) -> dict[str, Any]:
    """Build a response mirroring the request's module/command structure."""
    child_ids = query.get("context", {}).get("child_ids") or []
    resp: dict[str, Any] = {}
    for mod, cmds in query.items():
        if mod == "context":
            continue
        resp[mod] = {}
        for cmd in cmds:
            if mod == "system" and cmd == "get_sysinfo":
                resp[mod][cmd] = sysinfo()
            elif mod == "emeter" and cmd == "get_realtime":
                if not HAS_EMETER:
                    resp[mod][cmd] = {"err_code": -1, "err_msg": "module not support"}
                elif child_ids:
                    cid = child_ids[0]
                    resp[mod][cmd] = _emeter_realtime(cid, _child_base_w(cid))
                else:
                    resp[mod][cmd] = _emeter_realtime("", BASE_W)
            elif mod == "emeter" and cmd == "get_daystat":
                resp[mod][cmd] = {"day_list": [], "err_code": 0}
            elif mod == "emeter" and cmd == "get_monthstat":
                resp[mod][cmd] = {"month_list": [], "err_code": 0}
            elif mod == "time" and cmd == "get_time":
                lt = time.localtime()
                resp[mod][cmd] = {
                    "year": lt.tm_year,
                    "month": lt.tm_mon,
                    "mday": lt.tm_mday,
                    "hour": lt.tm_hour,
                    "min": lt.tm_min,
                    "sec": lt.tm_sec,
                    "err_code": 0,
                }
            elif mod == "time" and cmd == "get_timezone":
                # index 13 -> America/Chicago in python-kasa's table (any resolvable ok)
                resp[mod][cmd] = {"index": 13, "err_code": 0}
            else:
                resp[mod][cmd] = {"err_code": -1, "err_msg": "module not support"}
    return resp


class UDPProtocol(asyncio.DatagramProtocol):
    transport: asyncio.DatagramTransport

    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        # The base signature is BaseTransport (contravariance), but a DatagramProtocol is
        # only ever handed a DatagramTransport -- narrow it for real rather than casting,
        # so a wrong transport fails loudly here instead of at the first sendto().
        if not isinstance(transport, asyncio.DatagramTransport):
            raise TypeError(
                f"expected a DatagramTransport, got {type(transport).__name__}"
            )
        self.transport = transport

    def datagram_received(self, data: bytes, addr: tuple[str | Any, int]) -> None:
        try:
            query = json.loads(decrypt(data))
        except Exception:
            return
        self.transport.sendto(encrypt(json.dumps(handle(query))), addr)


async def tcp_handler(
    reader: asyncio.StreamReader, writer: asyncio.StreamWriter
) -> None:
    try:
        while True:
            header = await reader.readexactly(4)
            (length,) = struct.unpack(">I", header)
            body = await reader.readexactly(length)
            query = json.loads(decrypt(body))
            enc = encrypt(json.dumps(handle(query)))
            writer.write(struct.pack(">I", len(enc)) + enc)
            await writer.drain()
    except asyncio.IncompleteReadError, ConnectionResetError:
        pass
    finally:
        # swallow: best-effort teardown of a connection that has already ended (the client
        # went away, or the read above failed). close() on an already-closed or half-dead
        # transport is the only thing that can raise here, and there is nothing left to
        # recover or report -- the request is over either way. Deliberate, not a dropped error.
        # Still true at 17cb907 (added 2026-09-05, reviewed 2026-12-19).
        with contextlib.suppress(Exception):
            writer.close()


async def main() -> None:
    loop = asyncio.get_running_loop()
    own_ip = socket.gethostbyname(socket.gethostname())
    udp_host = own_ip if UNICAST_ONLY else "0.0.0.0"
    transport, _ = await loop.create_datagram_endpoint(
        UDPProtocol, local_addr=(udp_host, PORT)
    )

    async def go_deaf() -> None:
        """Rebind UDP from 0.0.0.0 to this container's own address.

        A socket bound to a unicast address never receives broadcast, so after this the
        emulator is invisible to discovery while still answering a direct query -- the
        exact mechanism, not an approximation of it.
        """
        await asyncio.sleep(DEAF_AFTER)
        transport.close()
        # transport.close() only SCHEDULES the close, so the port is still bound on the
        # next line. Yield until the loop has actually released it, and bind the new
        # socket with SO_REUSEADDR -- without both, the rebind dies with EADDRINUSE and
        # the emulator stays audible, which would make the e2e assertion pass vacuously.
        for _ in range(50):
            await asyncio.sleep(0.1)
            sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            try:
                sock.bind((own_ip, PORT))
            except OSError:
                sock.close()
                continue
            await loop.create_datagram_endpoint(UDPProtocol, sock=sock)
            logger.info("%s is now DEAF to broadcast discovery", ALIAS)
            return
        raise RuntimeError(f"{ALIAS}: could not rebind to {own_ip}:{PORT} to go deaf")

    if DEAF_AFTER > 0 and not UNICAST_ONLY:
        asyncio.get_running_loop().create_task(go_deaf())
    server = await asyncio.start_server(tcp_handler, "0.0.0.0", PORT)
    extra = f", {OUTLETS} outlets" if IS_STRIP else ""
    reach = " UNICAST-ONLY (deaf to broadcast discovery)" if UNICAST_ONLY else ""
    logger.info(
        "%s (%s, kind=%s%s) on UDP+TCP :%s%s", ALIAS, MODEL, KIND, extra, PORT, reach
    )
    async with server, asyncio.TaskGroup() as tasks:
        tasks.create_task(keep_alive())
        tasks.create_task(server.serve_forever())


if __name__ == "__main__":
    configure_logging(service="fake-kasa", version="harness")
    asyncio.run(main())
