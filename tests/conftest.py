"""Shared pytest fixtures / test environment for kasa-collector.

`app.core.config.Config` reads configuration from the environment at import time
and calls ``sys.exit`` on *invalid* values. The InfluxDB connection settings are
plain ``os.getenv`` (default ``None``), so importing is safe without them, but we
set harmless dummy values here so any test that reads Config sees a complete,
valid configuration and never triggers a validation exit.
"""

import os

import pytest
from influxdb_client.client.influxdb_client import InfluxDBClient

_TEST_ENV = {
    "KASA_COLLECTOR_INFLUXDB_URL": "http://influxdb.test:8086",
    "KASA_COLLECTOR_INFLUXDB_TOKEN": "test-token",
    "KASA_COLLECTOR_INFLUXDB_ORG": "test-org",
    "KASA_COLLECTOR_INFLUXDB_BUCKET": "test-bucket",
}

for _key, _value in _TEST_ENV.items():
    os.environ.setdefault(_key, _value)

# Each pytest-xdist worker writes to a bucket of its own on the shared InfluxDB. The name is set
# here, before any test imports Config, which reads it once at import.
_WORKER = os.environ.get("PYTEST_XDIST_WORKER")
if _WORKER:
    os.environ["KASA_COLLECTOR_INFLUXDB_BUCKET"] += f"_{_WORKER}"


@pytest.fixture(scope="session")
def worker_host() -> str:
    """A loopback address of this worker's own, for a fake device on fixed ports: the workers
    share one network namespace, where discovery always asks UDP 20002."""
    return f"127.0.1.{int(_WORKER.removeprefix('gw')) + 1 if _WORKER else 1}"


@pytest.fixture(scope="session", autouse=True)
def _worker_bucket() -> None:
    """Create this worker's bucket; a run in one process uses the one the server starts with."""
    if not _WORKER:
        return
    with InfluxDBClient(
        url=os.environ["KASA_COLLECTOR_INFLUXDB_URL"],
        token=os.environ["KASA_COLLECTOR_INFLUXDB_TOKEN"],
        org=os.environ["KASA_COLLECTOR_INFLUXDB_ORG"],
    ) as client:
        client.buckets_api().create_bucket(
            bucket_name=os.environ["KASA_COLLECTOR_INFLUXDB_BUCKET"]
        )
