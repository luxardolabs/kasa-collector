# luxarch:healthcheck asset v1 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit healthcheck`.
"""The container healthcheck for a Python image: one probe, standard library only.

Emitted by `luxarch --emit healthcheck` to `scripts/healthcheck.py`; the image copies it in and the
compose `healthcheck.test` (or the Dockerfile `HEALTHCHECK`) runs it. repo.compose_healthcheck_canonical
requires this form on every long-running service of the deployed stack on a Python image this repo
builds (`--playbook compose-hygiene`, "One healthcheck per runtime").

A web service probes its readiness route:

    test: ["CMD", "python", "-I", "-S", "/app/scripts/healthcheck.py", "http", "/health/ready"]

It opens a TCP connection to 127.0.0.1 on the port (the third argument, else $PORT, else 8000),
sends one HTTP/1.0 GET with a Host header and exits 0 only when the status line is 2xx. A refused
connection, a timeout (2 s for the whole exchange), a non-2xx status or an answer that is not HTTP
exits 1, with one line on stderr that Docker keeps in the container's health log. A redirect is not
followed: a 3xx is a failure.

A worker probes its heartbeat: its loop touches a file each turn
(`pathlib.Path("/tmp/alive").touch()`), and the check is

    test: ["CMD", "python", "-I", "-S", "/app/scripts/healthcheck.py", "alive", "/tmp/alive", "120"]

which exits 0 only when the file exists and was modified at most that many seconds ago.

`-I` keeps the environment and the working directory off the import path; `-S` skips the site
packages, so no app code, settings module or third-party package is imported. Measured wall time
per run (median of 30, python:3.12-slim and python:3.9-slim): 15 ms for `http` against a local
server, 12 ms for `alive`. A `python -c` one-liner through urllib took 34-39 ms on the same host, and
a check that imports the app's settings and opens a database session took 4.7 s of a core.

Python 3.9 or later. Imports `os`, `socket`, `sys` and `time` only.
"""

import os
import socket
import sys
import time

TIMEOUT_SECONDS = 2.0
DEFAULT_PORT = 8000
_MAX_STATUS_LINE = 4096


def _fail(message: str) -> int:
    sys.stderr.write("healthcheck: " + message + "\n")
    return 1


def _port(args: list[str]) -> int:
    raw = args[0] if args else os.environ.get("PORT", "") or str(DEFAULT_PORT)
    if not raw.isdigit() or not 0 < int(raw) < 65536:
        raise ValueError("port " + repr(raw) + " is not a TCP port")
    return int(raw)


def _route_ok(route: str) -> bool:
    return route.startswith("/") and all(33 <= ord(c) < 127 for c in route)


def http(route: str, port: int) -> int:
    """GET `route` from 127.0.0.1:`port`; 0 on a 2xx status line, else 1."""
    if not _route_ok(route):
        return _fail("route " + repr(route) + " is not a path starting with /")
    request = "GET {} HTTP/1.0\r\nHost: 127.0.0.1:{}\r\nConnection: close\r\n\r\n"
    deadline = time.monotonic() + TIMEOUT_SECONDS
    head = b""
    try:
        with socket.create_connection(("127.0.0.1", port), TIMEOUT_SECONDS) as conn:
            conn.sendall(request.format(route, port).encode("ascii"))
            while b"\n" not in head and len(head) < _MAX_STATUS_LINE:
                left = deadline - time.monotonic()
                if left <= 0:
                    raise TimeoutError("timed out")
                conn.settimeout(left)
                chunk = conn.recv(1024)
                if not chunk:
                    break
                head += chunk
    except OSError as e:
        return _fail(f"GET {route} on port {port}: {str(e) or type(e).__name__}")
    line = head.split(b"\n", 1)[0].strip()
    parts = line.split()
    status = parts[1] if len(parts) > 1 else b""
    is_http = bool(parts) and parts[0].startswith(b"HTTP/")
    if is_http and len(status) == 3 and status.isdigit() and status.startswith(b"2"):
        return 0
    return _fail(f"GET {route} on port {port} answered {line[:80]!r}")


def alive(path: str, max_age: float) -> int:
    """0 when `path` exists and was modified at most `max_age` seconds ago, else 1."""
    try:
        age = time.time() - os.stat(path).st_mtime
    except OSError as e:
        return _fail(f"heartbeat {path}: {e}")
    if age > max_age:
        return _fail(f"heartbeat {path} is {age:.0f}s old (limit {max_age:g}s)")
    return 0


def main(argv: list[str]) -> int:
    usage = "usage: healthcheck.py http <route> [port] | alive <file> <max-age-seconds>"
    try:
        if len(argv) in (2, 3) and argv[0] == "http":
            return http(argv[1], _port(argv[2:]))
        if len(argv) == 3 and argv[0] == "alive":
            max_age = float(argv[2])
            if not max_age > 0:
                raise ValueError("max age " + argv[2] + " is not above 0")
            return alive(argv[1], max_age)
    except ValueError as e:
        return _fail(str(e))
    return _fail(usage)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
