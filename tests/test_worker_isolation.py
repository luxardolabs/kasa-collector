"""Each pytest-xdist worker has its own InfluxDB bucket and its own loopback address: without
them two workers' fake devices answer each other's discovery, in some runs only."""

import os

import pytest

from app.core.config import Config


@pytest.mark.unit
def test_a_worker_shares_neither_its_bucket_nor_its_address(worker_host):
    worker = os.environ.get("PYTEST_XDIST_WORKER")
    if worker is None:
        assert worker_host == "127.0.1.1"
        return
    assert Config.KASA_COLLECTOR_INFLUXDB_BUCKET.endswith(f"_{worker}")
    assert worker_host == f"127.0.1.{int(worker[2:]) + 1}"
