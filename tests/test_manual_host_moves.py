"""A DEVICE_HOSTS name that moves to another address, over whole discovery passes.

After a DHCP move and a DNS update, the configured device is collected at its new
address only, and whatever takes the old address is neither polled nor credentialed.
"""

import logging
from types import SimpleNamespace

import pytest

pytestmark = pytest.mark.unit

PASSWORD = "".join(["hunter2", "-secret"])


class Plug(SimpleNamespace):
    async def disconnect(self):
        self.closed = True


def _manager(monkeypatch, tmp_path, dns, *, trust=True):
    """A DeviceManager whose forward DNS is ``dns`` (a name -> a list of A records, or
    a callable giving one) and whose broadcast discovery sees nothing."""
    from app.collector import device_manager as dm_mod
    from app.core import config

    async def hostname(ip):
        return f"host-{ip}"

    async def resolve(host):
        if host not in dns:
            raise OSError(f"{host} does not resolve")
        records = dns[host]
        return list(records() if callable(records) else records)

    async def no_broadcast():
        return {}  # cross-subnet: why the device was listed by name

    monkeypatch.setattr(dm_mod, "get_hostname_cached", hostname)
    monkeypatch.setattr(dm_mod, "resolve_ipv4s", resolve)
    monkeypatch.setattr(dm_mod.KasaAPI, "discover_devices", no_broadcast)
    monkeypatch.setattr(config.Config, "KASA_COLLECTOR_OUTPUT_DIR", str(tmp_path))
    monkeypatch.setattr(config.Config, "KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES", trust)
    monkeypatch.setattr(config.Config, "KASA_COLLECTOR_ENABLE_AUTO_DISCOVERY", True)
    monkeypatch.setattr(config.Config, "KASA_COLLECTOR_TPLINK_USERNAME", "owner@x")
    monkeypatch.setattr(config.Config, "KASA_COLLECTOR_TPLINK_PASSWORD", PASSWORD)
    manager = dm_mod.DeviceManager(logging.getLogger("test"))
    manager.device_hosts = ["plug.lan"]
    return manager


def _connect_as(monkeypatch, address_for, calls):
    """get_device connects at ``address_for(entry)``; every call is recorded."""
    from app.collector import device_manager as dm_mod

    async def get_device(entry, user=None, pw=None, **kwargs):
        ip = address_for(entry)
        calls.append((entry, ip, pw))
        return Plug(alias=f"dev@{ip}", host=ip, has_emeter=True, closed=False)

    monkeypatch.setattr(dm_mod.KasaAPI, "get_device", get_device)


@pytest.mark.parametrize("trust", [True, False])
async def test_the_old_address_stays_dropped_over_a_whole_pass(
    monkeypatch, tmp_path, trust
):
    # The reclaim probe walks the remembered roster in the same pass: the moved name's
    # old address must not be in it.
    dns = {"plug.lan": ["10.0.0.50"]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=trust)
    calls: list = []
    _connect_as(monkeypatch, lambda e: dns[e][0] if e in dns else e, calls)

    await manager.discover_devices()
    assert set(manager.devices) == {"10.0.0.50"}

    dns["plug.lan"] = ["10.0.0.77"]
    calls.clear()
    await manager.discover_devices()

    assert set(manager.devices) == {"10.0.0.77"}
    assert "10.0.0.50" not in manager.known_addresses
    assert all(ip != "10.0.0.50" for _, ip, _ in calls), calls


async def test_a_name_with_two_records_in_rotating_order_never_reconnects(
    monkeypatch, tmp_path
):
    turn = {"n": 0}

    def rotating():
        turn["n"] += 1
        return ["10.0.0.50", "10.0.0.77"][:: 1 if turn["n"] % 2 else -1]

    dns = {"plug.lan": rotating}
    manager = _manager(monkeypatch, tmp_path, dns)
    calls: list = []
    _connect_as(monkeypatch, lambda e: rotating()[0] if e == "plug.lan" else e, calls)

    for _ in range(5):
        await manager.reconcile_manual_devices()

    assert len(calls) == 1, calls


async def test_a_moved_name_is_added_at_the_address_its_pass_decided_on(
    monkeypatch, tmp_path
):
    dns = {"plug.lan": ["10.0.0.50"]}
    manager = _manager(monkeypatch, tmp_path, dns)
    calls: list = []
    second_lookup = {"plug.lan": "10.0.0.99"}  # what a second lookup would say
    _connect_as(
        monkeypatch,
        lambda e: second_lookup.get(e, e),
        calls,
    )
    await manager.reconcile_manual_devices()

    dns["plug.lan"] = ["10.0.0.77"]
    await manager.reconcile_manual_devices()

    assert calls[-1][0] == "10.0.0.77"
    assert manager.manual_addresses == {"plug.lan": "10.0.0.77"}


async def test_a_re_add_onto_an_address_discovery_holds_closes_its_client(
    monkeypatch, tmp_path
):
    dns = {"plug.lan": ["10.0.0.50"]}
    manager = _manager(monkeypatch, tmp_path, dns)
    calls: list = []
    _connect_as(monkeypatch, lambda e: dns[e][0] if e in dns else e, calls)
    await manager.reconcile_manual_devices()

    discovered = Plug(alias="Kettle", host="10.0.0.77", has_emeter=True, closed=False)
    manager.devices["10.0.0.77"] = discovered
    manager.emeter_devices["10.0.0.77"] = discovered

    dns["plug.lan"] = ["10.0.0.77"]
    await manager.reconcile_manual_devices()

    assert manager.devices["10.0.0.77"] is not discovered
    assert discovered.closed


async def test_a_resolver_that_never_answers_is_bounded(monkeypatch):
    import asyncio

    from app.collector import device_manager as dm_mod

    async def hang(*args, **kwargs):
        await asyncio.sleep(30)

    monkeypatch.setattr(dm_mod, "_RESOLVE_TIMEOUT", 0.05)
    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", hang)

    with pytest.raises(OSError):
        await dm_mod.resolve_ipv4s("plug.lan")


async def test_get_devices_own_lookup_is_bounded(monkeypatch):
    import asyncio

    from app.collector import kasa_api

    async def hang(*args, **kwargs):
        await asyncio.sleep(30)

    monkeypatch.setattr(kasa_api, "RESOLVE_TIMEOUT", 0.05)
    monkeypatch.setattr(asyncio.get_running_loop(), "getaddrinfo", hang)

    with pytest.raises(TimeoutError):
        await kasa_api.KasaAPI.get_device("plug.lan")


STRANGER = "10.0.0.50"


class SmartDevice(SimpleNamespace):
    """A SMART responder: the class name is what the login path branches on."""

    async def disconnect(self):
        pass


def _broadcast(monkeypatch, found):
    """Discovery sees ``found``, and gets no state from any of it without a login."""
    from app.collector import device_manager as dm_mod

    async def discover():
        return dict(found)

    async def needs_login(device, user=None, pw=None):
        return None

    monkeypatch.setattr(dm_mod.KasaAPI, "discover_devices", discover)
    monkeypatch.setattr(dm_mod.KasaAPI, "authenticate_discovered_device", needs_login)


def _get_device(monkeypatch, answers, calls):
    """``answers(address)`` says whether a device answers; each call is recorded."""
    from app.collector import device_manager as dm_mod

    async def get_device(address, user=None, pw=None, *, refuse_aes_login=False):
        calls.append((address, pw, refuse_aes_login))
        if not answers(address):
            raise OSError(f"{address} unreachable")
        return Plug(alias=f"dev@{address}", host=address, has_emeter=True, closed=False)

    monkeypatch.setattr(dm_mod.KasaAPI, "get_device", get_device)


@pytest.mark.parametrize("trust", [True, False])
async def test_a_listed_name_whose_add_failed_is_listed_to_discovery(
    monkeypatch, tmp_path, trust
):
    manager = _manager(monkeypatch, tmp_path, {"plug.lan": ["10.0.0.77"]}, trust=trust)
    _broadcast(
        monkeypatch, {"10.0.0.77": SmartDevice(host="10.0.0.77", alias="Kettle")}
    )
    calls: list = []
    _get_device(monkeypatch, lambda _address: len(calls) > 1, calls)

    await manager.discover_devices()

    assert calls[1:] == [("10.0.0.77", PASSWORD, False)], calls
    assert set(manager.devices) == {"10.0.0.77"}
    assert manager._unlisted_warned == set()


async def test_a_name_that_stops_resolving_after_a_failed_add_lists_nothing(
    monkeypatch, tmp_path
):
    # The plug is off, its name lapses, and a stranger is handed its address.
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    found: dict = {}
    _broadcast(monkeypatch, found)
    calls: list = []
    _get_device(monkeypatch, lambda _address: bool(found), calls)
    await manager.discover_devices()
    assert manager.devices == {}

    del dns["plug.lan"]
    found[STRANGER] = SmartDevice(host=STRANGER, alias="stranger")
    calls.clear()
    await manager.discover_devices()

    assert not manager._is_listed(STRANGER)
    assert [c for c in calls if c[1] == PASSWORD] == []


@pytest.mark.parametrize("records", [[], ["10.0.0.77"]])
async def test_a_failed_adds_address_the_name_drops_is_not_listed(
    monkeypatch, tmp_path, records
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    calls: list = []
    _get_device(monkeypatch, lambda _address: False, calls)
    await manager.discover_devices()
    assert manager._is_listed(STRANGER)

    dns["plug.lan"] = records
    await manager.discover_devices()

    assert not manager._is_listed(STRANGER)
    assert manager._is_listed("10.0.0.77") is bool(records)


async def test_a_name_with_two_records_lists_only_the_address_it_connects_to(
    monkeypatch, tmp_path
):
    lookups = []

    def rotating():
        lookups.append(1)
        return [STRANGER, "10.0.0.77"][:: 1 if len(lookups) % 2 else -1]

    dns = {"plug.lan": rotating}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    calls: list = []
    _get_device(monkeypatch, lambda _address: True, calls)
    await manager.reconcile_manual_devices()

    connected = calls[0][0]
    assert manager.manual_addresses == {"plug.lan": connected}
    other = ({STRANGER, "10.0.0.77"} - {connected}).pop()
    assert manager._is_listed(connected)
    assert not manager._is_listed(other)


async def test_a_registered_names_old_address_is_not_listed_after_a_move(
    monkeypatch, tmp_path
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    calls: list = []
    _get_device(monkeypatch, lambda address: address == STRANGER, calls)
    await manager.reconcile_manual_devices()
    assert set(manager.devices) == {STRANGER}

    dns["plug.lan"] = ["10.0.0.77"]  # and the device is not up there yet
    await manager.reconcile_manual_devices()

    assert manager.manual_addresses == {}
    assert manager._is_listed("10.0.0.77")
    assert not manager._is_listed(STRANGER)


@pytest.mark.parametrize("first_add_fails", [False, True])
@pytest.mark.parametrize("trust", [False, True])
async def test_a_moved_names_old_address_keeps_no_credentialed_client(
    monkeypatch, tmp_path, first_add_fails, trust
):
    old, new = "10.0.0.50", "10.0.0.77"
    dns = {"plug.lan": [old]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=trust)
    found = {old: SmartDevice(host=old, alias="Kettle")}
    _broadcast(monkeypatch, found)
    calls: list = []
    _get_device(monkeypatch, lambda _a: not first_add_fails or len(calls) > 1, calls)
    await manager.discover_devices()
    assert set(manager.devices) == {old}

    dns["plug.lan"] = [new]
    found.clear()
    await manager.discover_devices()
    assert set(manager.devices) == {new}
    assert not manager._is_listed(old)
    assert old not in manager.known_addresses


@pytest.mark.parametrize("entries", [["plug.lan"], ["plug.lan", "plug.lan"]])
async def test_a_duplicate_entry_leaves_no_stale_listed_address(
    monkeypatch, tmp_path, entries
):
    import asyncio

    from app.collector import device_manager as dm_mod

    good, stranger = "10.0.0.77", "10.0.0.50"
    manager = _manager(monkeypatch, tmp_path, {}, trust=False)
    manager.device_hosts = entries
    lookups: list = []

    async def resolve(_host):
        lookups.append(1)
        if len(lookups) == 2:
            await asyncio.sleep(0.05)
            return [stranger, good]
        return [good, stranger]

    monkeypatch.setattr(dm_mod, "resolve_ipv4s", resolve)
    calls: list = []
    _get_device(monkeypatch, lambda a: a == good, calls)
    for _ in range(3):
        await manager.discover_devices()

    async def only_good(_host):
        return [good]

    monkeypatch.setattr(dm_mod, "resolve_ipv4s", only_good)
    for _ in range(3):
        await manager.discover_devices()
    assert manager._is_listed(good)
    assert not manager._is_listed(stranger)


def _hold(manager, address, alias):
    """What an earlier pass's discovery registered at ``address``."""
    client = Plug(alias=alias, host=address, has_emeter=True, closed=False)
    manager.devices[address] = client
    manager._check_and_add_emeter_device(address, client)
    return client


@pytest.mark.parametrize("add_fails_once", [False, True])
@pytest.mark.parametrize("keep_missing", [True, False])
@pytest.mark.parametrize("trust", [True, False])
async def test_a_client_older_than_the_failed_add_is_not_the_names(
    monkeypatch, tmp_path, add_fails_once, keep_missing, trust
):
    # The lamp discovery registered at "10.0.0.77" is gone; the listed plug got its address (a
    # router reboot) and is still starting when the name is first tried there.
    from app.core.config import Config

    monkeypatch.setattr(Config, "KASA_COLLECTOR_KEEP_MISSING_DEVICES", keep_missing)
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=trust)
    calls: list = []
    up = {"now": True}
    _get_device(monkeypatch, lambda _a: up["now"], calls)
    await manager.discover_devices()
    lamp = _hold(manager, "10.0.0.77", "Lamp")

    dns["plug.lan"] = ["10.0.0.77"]
    _broadcast(
        monkeypatch, {"10.0.0.77": SmartDevice(host="10.0.0.77", alias="Kettle")}
    )
    up["now"] = not add_fails_once
    await manager.discover_devices()
    up["now"] = True  # the plug answers from here on
    for _ in range(6):
        await manager.discover_devices()

    assert manager.devices["10.0.0.77"] is not lamp, (
        "the listed plug is never connected"
    )
    assert manager.emeter_devices["10.0.0.77"].alias == "dev@10.0.0.77"
    assert lamp.closed


@pytest.mark.parametrize("passes_by", [False, True])
async def test_a_neighbours_client_survives_a_name_that_only_passed_by(
    monkeypatch, tmp_path, passes_by
):
    # The name points at an unlisted, collected device for one pass; its add fails there.
    dns = {"plug.lan": [STRANGER] if passes_by else ["10.0.0.77"]}
    manager = _manager(monkeypatch, tmp_path, dns)
    neighbour = _hold(manager, STRANGER, "Neighbour")
    calls: list = []
    _get_device(monkeypatch, lambda a: a == "10.0.0.77", calls)
    await manager.discover_devices()
    dns["plug.lan"] = ["10.0.0.77"]
    await manager.discover_devices()
    assert manager.devices.get(STRANGER) is neighbour
    assert not neighbour.closed
    assert STRANGER in manager.known_addresses


@pytest.mark.parametrize("whole", [True, False])
async def test_a_half_started_device_discovery_registered_is_added_again(
    monkeypatch, tmp_path, whole
):
    from app.collector import device_manager as dm_mod

    # A device still starting: the add fails, then discovery gets a state with no meter.
    manager = _manager(monkeypatch, tmp_path, {"plug.lan": ["10.0.0.77"]})
    _broadcast(monkeypatch, {"10.0.0.77": Plug(alias="Strip", host="10.0.0.77")})

    async def ready(device, user=None, pw=None):
        return Plug(alias="Strip", host="10.0.0.77", has_emeter=whole, closed=False)

    monkeypatch.setattr(dm_mod.KasaAPI, "authenticate_discovered_device", ready)
    calls: list = []
    _get_device(monkeypatch, lambda _a: len(calls) > 1, calls)
    for _ in range(4):
        await manager.discover_devices()
    assert "10.0.0.77" in manager.emeter_devices


@pytest.mark.parametrize("registered", [False, True])
async def test_a_lapsed_name_whose_add_never_succeeded_lists_nothing(
    monkeypatch, tmp_path, registered
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    if registered:
        _hold(manager, STRANGER, "stranger")
    calls: list = []
    _get_device(monkeypatch, lambda _a: False, calls)
    await manager.discover_devices()
    del dns["plug.lan"]
    for _ in range(3):
        await manager.discover_devices()
    calls.clear()
    with pytest.raises(OSError):
        await manager.connect_fresh(STRANGER)
    assert [c for c in calls if c[1] == PASSWORD] == []
    assert not manager._is_listed(STRANGER)


async def test_a_client_kept_over_several_failed_adds_goes_when_the_name_moves(
    monkeypatch, tmp_path
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    found = {STRANGER: SmartDevice(host=STRANGER, alias="Kettle")}
    _broadcast(monkeypatch, found)
    calls: list = []
    # Only discovery's own login, the second call, is ever answered.
    _get_device(monkeypatch, lambda _address: len(calls) == 2, calls)
    for _ in range(3):
        await manager.discover_devices()
    client = manager.devices[STRANGER]

    dns["plug.lan"] = ["10.0.0.77"]
    found.clear()
    await manager.discover_devices()

    assert manager.devices == {}
    assert client.closed
    assert not manager._is_listed(STRANGER)
    assert STRANGER not in manager.known_addresses


async def test_a_neighbour_away_when_a_name_passes_by_is_still_remembered(
    monkeypatch, tmp_path
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns)
    _hold(manager, STRANGER, "Neighbour")
    calls: list = []
    _get_device(monkeypatch, lambda a: a == "10.0.0.77", calls)
    await manager.reconcile_manual_devices()
    del manager.devices[STRANGER]  # pruned: it missed several discovery rounds
    dns["plug.lan"] = ["10.0.0.77"]
    await manager.reconcile_manual_devices()
    assert STRANGER in manager.known_addresses


def _logins(monkeypatch, answers):
    """get_device whose clients carry the password they were given."""
    from app.collector import device_manager as dm_mod

    calls: list = []

    async def get_device(address, user=None, pw=None, *, refuse_aes_login=False):
        calls.append((address, pw, refuse_aes_login))
        if not answers(address, len(calls)):
            raise OSError(f"{address} unreachable")
        return Plug(
            alias=f"dev@{address}", host=address, has_emeter=True, closed=False, pw=pw
        )

    monkeypatch.setattr(dm_mod.KasaAPI, "get_device", get_device)
    return calls


# Each step is what DNS answers for "plug.lan" in one pass; None is a failed lookup.
PATHS = {
    "control-moves-at-once": [[STRANGER], ["10.0.0.77"]],
    "lapses-then-moves": [[STRANGER], None, ["10.0.0.77"]],
    "empty-then-moves": [[STRANGER], [], ["10.0.0.77"]],
    "rotates-then-moves": [[STRANGER], ["10.0.0.77", STRANGER], ["10.0.0.77"]],
    "lapses-fails-again-then-moves": [[STRANGER], None, [STRANGER], ["10.0.0.77"]],
}


@pytest.mark.parametrize("new_answers", [True, False])
@pytest.mark.parametrize("path", PATHS)
async def test_no_credentialed_client_stays_where_the_name_no_longer_points(
    monkeypatch, tmp_path, path, new_answers
):
    dns: dict = {}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    found = {STRANGER: SmartDevice(host=STRANGER, alias="Kettle")}
    _broadcast(monkeypatch, found)
    # The add fails; discovery's own login, the second call, is answered. After that
    # nothing answers at the old address, and the new one does or does not.
    calls = _logins(
        monkeypatch, lambda a, n: n == 2 or (a == "10.0.0.77" and new_answers)
    )
    for step, records in enumerate(PATHS[path]):
        if records is None:
            dns.pop("plug.lan", None)
        else:
            dns["plug.lan"] = records
        await manager.discover_devices()
        if step == 0:
            assert manager.devices[STRANGER].pw == PASSWORD
            assert calls[1] == (STRANGER, PASSWORD, False)
    for _ in range(3):  # the name has settled on the new address
        await manager.discover_devices()

    assert not manager._is_listed(STRANGER)
    left = manager.emeter_devices.get(STRANGER)
    assert left is None, f"still polled with the account's login: {left}"


@pytest.mark.parametrize("moving_name_listed_first", [False, True])
async def test_a_device_another_name_still_points_at_is_not_dropped(
    monkeypatch, tmp_path, moving_name_listed_first
):
    dns = {"plug.lan": [STRANGER], "kettle.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns)
    names = ["plug.lan", "kettle.lan"]
    manager.device_hosts = names if moving_name_listed_first else names[::-1]
    found = {STRANGER: SmartDevice(host=STRANGER, alias="Kettle")}
    _broadcast(monkeypatch, found)
    _logins(monkeypatch, lambda _a, n: n == 3)  # two adds fail, discovery's login works
    await manager.discover_devices()
    client = manager.devices[STRANGER]

    dns["plug.lan"] = ["10.0.0.77"]
    found.clear()  # one lost broadcast
    await manager.discover_devices()

    assert manager._is_listed(STRANGER)
    assert manager.devices.get(STRANGER) is client
    assert not client.closed


@pytest.mark.parametrize("swapped", [False, True])
async def test_a_neighbour_the_poller_reconnected_survives_a_passing_name(
    monkeypatch, tmp_path, swapped
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns)
    neighbour = _hold(manager, STRANGER, "Neighbour")
    _logins(monkeypatch, lambda a, _n: a == "10.0.0.77")
    await manager.discover_devices()
    if swapped:  # the poller reconnects a strip whose outlet was disabled
        fresh = Plug(alias="Neighbour", host=STRANGER, has_emeter=True, closed=False)
        assert manager.swap_client(STRANGER, neighbour, fresh)
    dns["plug.lan"] = ["10.0.0.77"]
    await manager.discover_devices()
    assert STRANGER in manager.devices
    assert STRANGER in manager.known_addresses


@pytest.mark.parametrize("handed_over", [False, True])
async def test_a_client_handed_from_one_name_to_another_is_dropped_too(
    monkeypatch, tmp_path, handed_over
):
    # kettle.lan leaves STRANGER in the pass plug.lan arrives there; then plug.lan leaves.
    dns = {"plug.lan": ["10.0.0.88"], "kettle.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    manager.device_hosts = ["plug.lan", "kettle.lan"]
    found = {STRANGER: SmartDevice(host=STRANGER, alias="Kettle")}
    _broadcast(monkeypatch, found)
    _logins(monkeypatch, lambda _a, n: n == 3)  # only discovery's login is answered
    await manager.discover_devices()
    assert manager.devices[STRANGER].pw == PASSWORD

    dns["kettle.lan"] = ["10.0.0.77"]
    if handed_over:
        dns["plug.lan"] = [STRANGER]
    await manager.discover_devices()
    dns["plug.lan"] = ["10.0.0.99"]
    for _ in range(3):
        await manager.discover_devices()

    assert not manager._is_listed(STRANGER)
    assert STRANGER not in manager.emeter_devices


@pytest.mark.parametrize("trust", [False, True])
async def test_two_names_that_swap_addresses_are_both_collected(
    monkeypatch, tmp_path, trust
):
    dns = {"plug.lan": [STRANGER], "kettle.lan": ["10.0.0.77"]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=trust)
    manager.device_hosts = ["plug.lan", "kettle.lan"]
    _broadcast(
        monkeypatch,
        {a: SmartDevice(host=a, alias="k") for a in (STRANGER, "10.0.0.77")},
    )
    _logins(monkeypatch, lambda _a, n: n > 2)
    await manager.discover_devices()
    dns.update({"plug.lan": ["10.0.0.77"], "kettle.lan": [STRANGER]})
    await manager.discover_devices()
    assert manager.manual_addresses == {"plug.lan": "10.0.0.77", "kettle.lan": STRANGER}
    assert set(manager.emeter_devices) == {STRANGER, "10.0.0.77"}
    assert not any(d.closed for d in manager.devices.values())


async def test_a_name_leaving_an_address_listed_by_ip_keeps_its_client(
    monkeypatch, tmp_path
):
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    manager.device_hosts = ["plug.lan", STRANGER]
    _broadcast(monkeypatch, {STRANGER: SmartDevice(host=STRANGER, alias="k")})
    _logins(monkeypatch, lambda _a, n: n == 3)
    await manager.discover_devices()
    client = manager.devices[STRANGER]
    dns["plug.lan"] = ["10.0.0.77"]
    await manager.discover_devices()
    assert manager.devices[STRANGER] is client
    assert not client.closed


@pytest.mark.parametrize("on_loan", [True, False])
async def test_a_reconnect_uses_the_listing_only_for_a_client_on_loan(
    monkeypatch, tmp_path, on_loan
):
    # The poller reconnects a client while a name's add is unfinished at its address.
    dns = {"plug.lan": [STRANGER]}
    manager = _manager(monkeypatch, tmp_path, dns, trust=False)
    if on_loan:
        _broadcast(monkeypatch, {STRANGER: SmartDevice(host=STRANGER, alias="Kettle")})
    else:
        _hold(manager, STRANGER, "Neighbour")
    calls = _logins(monkeypatch, lambda a, n: n > 1 and a == STRANGER)
    await manager.discover_devices()
    old = manager.devices[STRANGER]
    fresh = await manager.connect_fresh(STRANGER)
    assert calls[-1] == (STRANGER, PASSWORD if on_loan else None, not on_loan)

    assert manager.swap_client(STRANGER, old, fresh)
    dns["plug.lan"] = ["10.0.0.77"]
    _broadcast(monkeypatch, {})
    await manager.reconcile_manual_devices()
    assert (STRANGER in manager.devices) is not on_loan
