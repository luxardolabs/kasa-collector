# =============================================================================
# kasa-collector — multi-stage image (fleet standard)
#   --target production : the runtime — every deploy tag is built from it (:sha-<commit> by
#                         `make dev-deploy`, :VERSION by `make release`, and the local
#                         kasa-collector-e2e image by `make test-e2e`).
#   --target test       : production + the dev group; `make test` runs the suite in it (never pushed).
# Runtime dependency versions come from poetry.lock. The runtime carries ONLY the app's
# venv: no Poetry, no pip, no build tools (luxaudit's image leg scans what ships).
# =============================================================================

# ---- Stage 1: builder — resolve + install runtime deps with Poetry ----------
FROM python:3.14-slim AS builder

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    POETRY_VERSION=2.4.1 \
    POETRY_VIRTUALENVS_CREATE=false \
    POETRY_NO_INTERACTION=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:$PATH

RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
    && rm -rf /var/lib/apt/lists/*

# Install Poetry with pip (pinned + wheel-hash-verified) rather than the piped
# remote installer — no unpinned `curl … | python3 -` execution at build time.
# Poetry goes into the builder's SYSTEM Python; the app's deps go into /opt/venv (the active
# VIRTUAL_ENV, which Poetry installs into with virtualenvs.create=false). Only the venv is
# copied to the runtime, so Poetry and its dependency tree never ship.
RUN /usr/local/bin/python -m pip install --no-cache-dir "poetry==$POETRY_VERSION" \
    && /usr/local/bin/python -m venv /opt/venv

WORKDIR /app
COPY pyproject.toml poetry.lock* ./
# Poetry's installer sets the process umask to 0 for a moment while its other threads write
# files, so a file can land writable by everyone: the modes are set after the install.
RUN /usr/local/bin/poetry install --no-root --only main \
    && /opt/venv/bin/python -m pip uninstall -y pip \
    && chmod -R a+rX,go-w /opt/venv

# ---- Stage 2: production — lean runtime image --------------------------------
FROM python:3.14-slim AS production

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:$PATH

# tzdata (+ tzdata-legacy): python-kasa resolves each device's timezone via
# zoneinfo.ZoneInfo, which needs the system tz database (absent from python:*-slim).
# TP-Link's timezone index uses legacy POSIX zone names (e.g. index 6 = PST8PDT,
# plus EST5EDT/CST6CDT/MST7MDT) which Debian bookworm split into tzdata-legacy —
# without it, update() raises ZoneInfoNotFoundError on most US devices.
# `apt-get upgrade`: the base image lags Debian's security fixes (openssl, pcre2, …), and
# only a rebuild from an upgraded layer clears them: OS_UPGRADE_DATE, today's UTC date from the
# image block, makes every day's first build fetch them again. The base image's own pip goes too:
# nothing runs it, and it vendors urllib3/msgpack/setuptools that no upgrade reaches.
ARG OS_UPGRADE_DATE
RUN apt-get update && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends tzdata tzdata-legacy \
    && rm -rf /var/lib/apt/lists/* \
    && python -m pip uninstall -y pip

# The app's venv (main deps only) — the one thing the runtime takes from the builder.
COPY --from=builder /opt/venv /opt/venv

WORKDIR /app

# Non-root runtime user
RUN useradd -m -u 1000 appuser

# Application code (only the package — tests/docs stay out of the runtime image), owned by
# root: the runtime user can read it, never rewrite it. COPY keeps the checkout's modes, so
# they are set here: a checkout made under umask 077 would leave appuser unable to import.
COPY app /app/app
COPY scripts/healthcheck.py /app/scripts/healthcheck.py
RUN chmod -R a+rX,go-w /app/app /app/scripts

# The one directory the collector writes: the exports and the device roster, ./output
# relative to WORKDIR when nothing is bind-mounted there. The heartbeat lives in /tmp.
RUN mkdir -p /app/output && chown appuser:appuser /app/output

# Bytecode for the standard library, the venv and the app: the runtime user cannot write
# __pycache__, so without it every start recompiles its imports. A library or package file
# that does not compile is only reported.
RUN python -m compileall -q -j 0 $(python -c 'import sysconfig; p = sysconfig.get_paths(); print(p["stdlib"], p["purelib"])') || true; python -m compileall -q -j 0 /app

USER appuser

# Build metadata LAST so ARG churn doesn't bust the dependency layers above.
ARG BUILD_VERSION=unknown
ARG BUILD_TIMESTAMP=unknown
ARG BUILD_COMMIT=unknown
ENV KASA_COLLECTOR_VERSION=${BUILD_VERSION} \
    KASA_COLLECTOR_BUILD_TIMESTAMP=${BUILD_TIMESTAMP} \
    BUILD_VERSION=${BUILD_VERSION} \
    BUILD_TIMESTAMP=${BUILD_TIMESTAMP} \
    BUILD_COMMIT=${BUILD_COMMIT}
LABEL org.opencontainers.image.title="Kasa Collector" \
      org.opencontainers.image.description="Kasa Collector — TP-Link Kasa energy metrics to InfluxDB" \
      org.opencontainers.image.source="https://github.com/luxardolabs/kasa-collector" \
      org.opencontainers.image.url="https://www.luxardolabs.com" \
      org.opencontainers.image.vendor="Luxardo Labs" \
      org.opencontainers.image.licenses="AGPL-3.0-only" \
      org.opencontainers.image.version="${BUILD_VERSION}" \
      org.opencontainers.image.revision="${BUILD_COMMIT}" \
      org.opencontainers.image.created="${BUILD_TIMESTAMP}"

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
  CMD ["python", "-I", "-S", "/app/scripts/healthcheck.py", "alive", "/tmp/alive", "30"]

CMD ["python3", "-m", "app.main"]

# ---- Stage 3: test — the runtime above plus the dev group (`make test-build`) ----
# FROM production, so the suite runs on exactly the interpreter, tzdata and venv production ships.
# Production stripped pip; it is put back here only to install Poetry, which installs the dev
# group into the same /opt/venv. Never pushed: `make test` runs it under this checkout's
# own local tag, with the source mounted read-only over /repo.
FROM production AS test
USER root
ARG POETRY_VERSION=2.4.1
RUN python -m ensurepip \
    && python -m pip install --no-cache-dir "poetry==${POETRY_VERSION}"
COPY pyproject.toml poetry.lock ./
RUN POETRY_VIRTUALENVS_CREATE=false poetry install --no-root --with dev --no-interaction --no-ansi
USER appuser
