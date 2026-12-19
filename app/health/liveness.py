"""Liveness file: the health verdict, published for the image's HEALTHCHECK to read.

The HEALTHCHECK is the fleet's one probe (`scripts/healthcheck.py alive /tmp/alive 30`), which
imports no app code and only asks whether a file was touched recently. This task gives that file
its meaning: every INTERVAL_SECONDS it takes the collector's own verdict
(`app.health.check.check_heartbeat`: this run stored data recently enough) and touches the file
when healthy, or removes it when not. A collector whose event loop is stuck touches nothing, so the
file goes stale and the probe fails too.
"""

import asyncio
import logging
from pathlib import Path

from app.health.check import check_heartbeat

logger = logging.getLogger("KasaCollector")

# The path the Dockerfile's HEALTHCHECK names, in the container's own /tmp.
ALIVE_FILE = Path("/tmp/alive")
# A third of the probe's 30 s limit, so one late turn never reads as a dead collector.
INTERVAL_SECONDS = 10


def forget() -> None:
    """Remove the file. A restarted container keeps its /tmp, and with it the last run's."""
    try:
        ALIVE_FILE.unlink(missing_ok=True)
    except OSError as e:
        logger.warning("Could not remove the liveness file %s: %s", ALIVE_FILE, e)


def publish() -> tuple[bool, str]:
    """Make the file match the current verdict, and return that verdict.

    Never raises: an unwritable /tmp must not stop collection, and leaves the probe failing.
    """
    healthy, message = check_heartbeat()
    if not healthy:
        forget()
        return healthy, message
    try:
        ALIVE_FILE.touch()
    except OSError as e:
        logger.warning("Could not touch the liveness file %s: %s", ALIVE_FILE, e)
    return healthy, message


async def keep_publishing() -> None:
    """Publish the verdict until cancelled, logging each change of it with its reason."""
    was_healthy: bool | None = None
    while True:
        healthy, message = await asyncio.to_thread(publish)
        if healthy != was_healthy:
            if healthy:
                logger.info("Health: healthy (%s)", message)
            elif was_healthy is None:
                logger.info("Health: not healthy yet (%s)", message)
            else:
                logger.warning("Health: unhealthy (%s)", message)
            was_healthy = healthy
        await asyncio.sleep(INTERVAL_SECONDS)
