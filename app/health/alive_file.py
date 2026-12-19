"""The liveness file the image's HEALTHCHECK reads, removed as soon as this module is imported.

A restarted container keeps its /tmp, and Docker's first probe comes seconds after the start. On a
slow board the collector is still importing its dependencies then, and the last run's file, under
30 s old, would answer for it: one pass reads as healthy until three later checks fail. So
`app.main` imports this module before anything else, and it imports nothing heavy itself.
"""

import logging
from pathlib import Path

from app.health.heartbeat import ALIVE_PATH

logger = logging.getLogger("KasaCollector")

# The path the Dockerfile's HEALTHCHECK names, in the container's own /tmp.
ALIVE_FILE = Path(ALIVE_PATH)


def forget() -> None:
    """Remove the file, if there is one. A failure is logged: the file then ages out."""
    try:
        if ALIVE_FILE.exists():
            ALIVE_FILE.unlink(missing_ok=True)
    except OSError as e:
        logger.warning("Could not remove the liveness file %s: %s", ALIVE_FILE, e)


forget()
