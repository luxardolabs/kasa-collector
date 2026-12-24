# KASACOLLEC-176

- Anyone who deploys to a remote node with the Makefile: set `ENV_FILE=.env` and `REGISTRY=ghcr.io` in the `.env.prod` you deploy from. `make prod-deploy` now keeps the env file on the node as `.env`, runs from the release's own tag (`git checkout v<VERSION>`), and passes only when the collector's container runs that release and is healthy.
- `make prod-logs` and `make prod-ps` now read the remote node. For the stack on this machine use `make logs` and `make ps`.
- `make prod-status`, `make prod-logs-remote`, `make prod-init` and `make prod-rollback` are gone: use `make prod-ps`, `make prod-logs`, `OUTPUT_DIR` (the deploy creates the directory) and `git checkout v<older> && make prod-deploy VERSION=<older>`.
- The bundled InfluxDB (dev, local, demo) and the dev Grafana are recreated once at the next `up`. Their data volumes stay.
- Log lines for a failed device-authentication or poll cycle name the error types in the message. The error's text is in the traceback.
