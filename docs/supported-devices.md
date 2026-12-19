# Supported Devices

Kasa Collector reads energy and system data from TP-Link Kasa smart plugs and power strips through the [python-kasa](https://github.com/python-kasa/python-kasa) library. If python-kasa can talk to a device, Kasa Collector generally can too — python-kasa's compatibility list is the ultimate reference for what hardware works.

## Two device families

TP-Link ships two protocol families, and they differ in what setup they need:

- **IOT protocol** (legacy plugs and strips) — discovered and read with no account over the legacy transport. An IOT device on KLAP firmware (an HS300 on firmware 1.1.2, for example) needs your TP-Link credentials like a SMART device. Devices with energy monitoring (an "emeter") report power, voltage, current, and cumulative energy out of the box. These work with zero configuration beyond the InfluxDB settings.
- **SMART / KLAP protocol** (newer devices) — require your TP-Link cloud credentials. Set `KASA_COLLECTOR_TPLINK_USERNAME` and `KASA_COLLECTOR_TPLINK_PASSWORD` (see [Configuration](configuration.md#authentication-tp-link)). Without credentials these devices are discovered but cannot be authenticated or polled.

Devices without an energy meter (for example the HS103 plug) are handled cleanly: they are discovered and registered, but neither energy nor system information is collected from them, and their absence of an emeter is not treated as an error.

## Per-outlet monitoring

Multi-outlet power strips expose a separate energy meter per outlet: IOT strips such as the **HS300**, and SMART strips such as the **P316M** and **P304M**, whose outlets each carry their own energy module. Kasa Collector records each outlet as its own series, so you can see per-outlet power and energy — not just a strip-wide total — in the Grafana dashboards. A SMART strip's total is written too when the strip measures one.

## Tested and known-good models

These have been verified directly:

| Model  | Type        | Energy monitoring | Notes                                                       |
| ------ | ----------- | ----------------- | ----------------------------------------------------------- |
| HS110  | Smart plug  | Yes               | IOT protocol.                                               |
| KP115  | Smart plug  | Yes               | IOT protocol.                                               |
| HS300  | Power strip | Yes (per-outlet)  | IOT protocol; each outlet reported separately.              |
| KP125M | Smart plug  | Yes               | SMART/KLAP — requires TP-Link credentials.                  |
| HS103  | Smart plug  | No                | IOT protocol; discovered and registered, nothing collected. |

Other Kasa devices are commonly discovered automatically when they advertise the energy capability. If a device is supported by python-kasa but not listed here, it is worth trying.

Some newer devices and firmware versions use an encryption called TPAP, which python-kasa cannot speak, so the collector cannot read them. Turning on third-party compatibility in the official app helps on some of them.

## Testing without hardware

Kasa Collector ships a hardware-free end-to-end harness (`make test-e2e`) built on fake device emulators: `harness/fake_kasa.py` speaks the real IOT protocol over UDP/TCP, and `harness/fake_smart.py` a SMART power strip over KLAP v2 (discovery on UDP 20002, login and encrypted requests over HTTP). python-kasa builds genuine device objects from both and reads live emeter data.

The IOT emulator covers the IOT device shapes on the legacy transport, selectable via `KASA_FAKE_KIND`:

- `plug` — a smart plug **with** energy monitoring (e.g. HS110, KP115).
- `plug_noemeter` — a smart plug **without** energy monitoring (e.g. HS103), to exercise the no-emeter path.
- `strip` — an HS300-style multi-outlet strip with **per-outlet emeter** data.

The SMART emulator is a P316M-style strip with six outlets that each measure their own energy; with `KASA_FAKE_PROTOCOL=iot` it is an HS300 behind KLAP instead, the shape discovery builds as a plug and the collector re-classes as a strip. See [Testing](testing.md) for how to run the harness.

## Compatibility reference

The underlying library is python-kasa `0.13.x` (`>=0.13.0`). For the authoritative and continually updated list of supported models and protocols, consult the [python-kasa supported devices documentation](https://github.com/python-kasa/python-kasa).
