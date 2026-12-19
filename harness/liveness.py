"""The heartbeat each fake device touches, which its image's HEALTHCHECK reads."""

import asyncio
from pathlib import Path

ALIVE_FILE = Path("/tmp/alive")
INTERVAL_SECONDS = 10


async def keep_alive() -> None:
    """Touch the file every turn of the event loop that serves the device, until cancelled."""
    while True:
        await asyncio.to_thread(ALIVE_FILE.touch)
        await asyncio.sleep(INTERVAL_SECONDS)
