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
import re

from app.health import alive_file
from app.health.check import check_heartbeat

logger = logging.getLogger("KasaCollector")

# A third of the probe's 30 s limit, so one late turn never reads as a dead collector.
INTERVAL_SECONDS = 10
_NUMBERS = re.compile(r"\d+")


def publish() -> tuple[bool, str]:
    """Make the file match the current verdict, and return that verdict.

    Never raises: an unwritable /tmp must not stop collection. The probe cannot pass without
    the file, so failing to touch it is itself a not-healthy verdict, with its reason.
    """
    healthy, message = check_heartbeat()
    if not healthy:
        alive_file.forget()
        return healthy, message
    try:
        alive_file.ALIVE_FILE.touch()
    except OSError as e:
        return False, f"{message}, but {alive_file.ALIVE_FILE} cannot be written: {e}"
    return healthy, message


async def keep_publishing() -> None:
    """Publish the verdict until cancelled, logging it once each time it or its reason changes.

    On the event loop, not in a thread: it is a few operations on tiny files in /tmp, a stuck
    loop must stop it, and the default thread pool can be full of DNS lookups.
    """
    last: tuple[bool, str] | None = None
    while True:
        healthy, message = publish()
        # The same reason reads the same but for its ages, which grow every turn.
        reason = _NUMBERS.sub("", message)
        if (healthy, reason) != last:
            if healthy:
                logger.info("Health: healthy (%s)", message)
            elif last is None:
                logger.info("Health: not healthy yet (%s)", message)
            else:
                logger.warning("Health: unhealthy (%s)", message)
            last = (healthy, reason)
        await asyncio.sleep(INTERVAL_SECONDS)
