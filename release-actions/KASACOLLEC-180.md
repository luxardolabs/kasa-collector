# KASACOLLEC-180

- Anyone who runs a bundled stack (`make local-up`): the bundled InfluxDB moves from 2.7 to 2.10.3 and Grafana from 11.3.0 to 13.4.1. InfluxDB migrates its data on the first start, and InfluxDB 2.7 cannot open it afterwards. Copy the volumes first: docs/troubleshooting.md, "Upgrading the bundled InfluxDB and Grafana".
- Anyone who copied the InfluxDB and Grafana services from `compose.yml` into their own stack still runs the old images, which hold critical vulnerabilities with a fix available. Move them to `influxdb:2.10.3` and `grafana/grafana:13.4.1` the same way. Pin an exact version, never `influxdb:latest`: a moving tag can change major version under your data.
- Nothing changes for a collector that writes to your own InfluxDB and Grafana.
- The bundled Grafana no longer downloads extra apps or updates its plugins when it starts (`GF_PLUGINS_PREINSTALL_DISABLED`): it runs what its image holds. A plugin you installed yourself stays.
