# KASACOLLEC-167: the container log caps are fixed, and the healthcheck is the image's own

`LOG_DRIVER`, `LOG_MAX_SIZE` and `LOG_MAX_FILE` in an env file have no effect from this release: `compose.yml` writes the values literally (json-file, 5 files of 10 MB). If you set one of them, edit the `x-logging` block in your `compose.yml` instead.

`compose.yml` names no healthcheck for the collector; the image's own HEALTHCHECK applies. It reads `/tmp/alive`, so a container run with a read-only root needs a writable `/tmp` (`--tmpfs /tmp`), even if `KASA_COLLECTOR_HEARTBEAT_FILE` is elsewhere. A compose file of your own that runs `python -m app.health.check` keeps working.

The fake-device stacks run through make (`make demo-up`, `make test-e2e`), which names their locally built image. Running compose by hand on any other stack prints a harmless warning that `TEST_TAG` is not set.
