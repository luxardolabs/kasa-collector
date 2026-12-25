"""Device discovery and management for Kasa smart devices.

This module handles the discovery, authentication, and lifecycle management of
TP-Link Kasa smart devices. It supports both automatic network discovery and
manual device configuration, manages device connections, and tracks device
capabilities (particularly energy monitoring).

Key responsibilities:
    - Automatic device discovery via broadcast
    - Manual device registration from configuration
    - Device authentication with retry logic
    - Tracking devices with energy monitoring capabilities
    - Managing device connections and graceful disconnection
    - Handling devices on different subnets

The module maintains three device registries:
    - devices: All discovered and manual devices
    - emeter_devices: Devices with energy monitoring capabilities
    - polling_devices: Devices that need periodic data collection
"""

import asyncio
import ipaddress
import json
import logging
import os
import socket
import time
from collections.abc import Awaitable, Callable
from datetime import UTC, datetime, timedelta
from pathlib import Path

from kasa import Device

from app.collector.dns_cache import get_hostname_cached
from app.collector.kasa_api import InsecureLoginRefused, KasaAPI
from app.collector.utils import get_device_name, measures_energy
from app.core.config import Config

_RESOLVE_TIMEOUT = 5.0


def _is_ipv4(entry: str) -> bool:
    try:
        ipaddress.IPv4Address(entry)
    except ValueError:
        return False
    return True


async def resolve_ipv4s(host: str) -> list[str]:
    """Every IPv4 address ``host`` resolves to now, in the resolver's order.

    Bounded: a resolver that does not answer costs one discovery pass at most
    ``_RESOLVE_TIMEOUT`` seconds per name, and raises TimeoutError (an OSError).
    """
    loop = asyncio.get_running_loop()
    async with asyncio.timeout(_RESOLVE_TIMEOUT):
        result = await loop.getaddrinfo(host, None, family=socket.AF_INET)
    return list(dict.fromkeys(str(entry[4][0]) for entry in result))


class DeviceManager:
    """Manages Kasa device discovery, authentication, and lifecycle.

    This class serves as the central registry for all Kasa devices, handling
    both automatic discovery and manual device configuration. It maintains
    separate registries for different device capabilities and manages the
    authentication process with retry logic.

    Attributes:
        logger: Logger instance for this class.
        devices: Dictionary of all devices (IP -> device object).
        emeter_devices: Dictionary of devices with energy monitoring.
        polling_devices: Dictionary of devices that need polling.
        first_discovery_complete: Flag to track initial discovery.
        device_hosts: List of manually configured device IPs.
        tplink_username: Optional TP-Link account username.
        tplink_password: Optional TP-Link account password.
        max_retries: Maximum authentication retry attempts.
        timeout_seconds: Timeout for authentication operations.
    """

    def __init__(self, logger: logging.Logger):
        """Initialize the DeviceManager.

        Args:
            logger: Logger instance for logging device operations.
        """
        self.logger = logger
        self.devices: dict[str, Device] = {}  # All devices (manual and discovered)
        self.emeter_devices: dict[
            str, Device
        ] = {}  # Only devices with emeter functionality
        self.polling_devices: dict[
            str, Device
        ] = {}  # Devices needing polling (can be expanded)
        self.first_discovery_complete = False  # Track if we've done initial discovery
        # Consecutive missed discovery rounds per device IP. Discovery is a lossy UDP
        # broadcast, so absence from ONE round does not mean the device is gone; a host
        # is pruned only after KASA_COLLECTOR_DISCOVERY_MISS_THRESHOLD consecutive misses.
        self.discovery_misses: dict[str, int] = {}
        # A DEVICE_HOSTS name found moved this pass -> the address to re-add it at.
        self._moved_to: dict[str, str] = {}
        # How a client the registry drops is closed. The poller replaces it with one
        # that waits for any fetch still holding the client (KasaCollector wires it).
        self.release_client: Callable[[Device], Awaitable[None]] = (
            KasaAPI.disconnect_device
        )
        # Configured DEVICE_HOSTS entry -> the registry key it resolved to. Devices are
        # keyed (and tagged in InfluxDB) by RESOLVED ADDRESS, so a manual host configured
        # by DNS name is indistinguishable from a discovered one in the data. This mapping
        # is what still lets reconcile/prune reason about "is this configured host
        # registered?" once the key is no longer the configured string.
        self.manual_addresses: dict[str, str] = {}
        # DEVICE_HOSTS name -> the address its unfinished add connects to. Discovery can
        # reach the device there first, and it is listed all the same. A record lives until
        # the next pass, so a name that stops resolving vouches for no address.
        self._adding_at: dict[str, str] = {}
        # Address -> a client registered there only on the strength of such a record, and
        # whether the address was known before it. The client may hold a login given to it
        # as listed, so it goes as soon as the address is not (_recall_loans).
        self._on_loan: dict[str, tuple[Device, bool]] = {}
        # Registry key -> monotonic timestamp of the last SUCCESSFUL poll. A poll that
        # returned data is direct evidence the device is present; a silent broadcast is
        # only an inference that it is not. When the two disagree the evidence wins —
        # see remove_missing_devices.
        self.last_poll_ok: dict[str, float] = {}
        # Addresses we have collected from before and are no longer polling, with the
        # monotonic time they were retired. Pruning stops a departed device eating the
        # poll budget; it does not forget the address, so a device that goes quiet for a
        # while comes back on its own. Retired devices cost one unicast probe per
        # discovery round, off the poll path.
        self.retired: dict[str, float] = {}
        # Every address we have ever successfully collected from, persisted across
        # restarts. Discovery is the whole point of this collector — nobody should have
        # to know their plug's IP — so a device found ONCE must stay collected for as
        # long as it answers, regardless of whether a later broadcast reaches it. Held
        # only in memory, a restart forgot every device broadcast could not currently
        # see, and the only recovery was the operator hand-listing addresses in
        # DEVICE_HOSTS: exactly the thing discovery exists to spare them.
        self._known_file = Path(Config.KASA_COLLECTOR_OUTPUT_DIR) / "known_devices.json"
        self.known_addresses: set[str] = self._load_known_addresses()

        # Initialize manual devices if provided
        self.device_hosts: list[str] = []
        if Config.KASA_COLLECTOR_DEVICE_HOSTS:
            self.device_hosts = [
                ip.strip() for ip in Config.KASA_COLLECTOR_DEVICE_HOSTS.split(",")
            ]

        # Initialize credentials if provided
        self.tplink_username = Config.KASA_COLLECTOR_TPLINK_USERNAME
        self.tplink_password = Config.KASA_COLLECTOR_TPLINK_PASSWORD

        # Addresses of new, unlisted devices we have already told the operator we are not
        # authenticating, so the "add it to DEVICE_HOSTS" line is logged once, not every
        # discovery round.
        self._unlisted_warned: set[str] = set()

        # Configurable retry and timeout settings for device authentication
        self.max_retries = Config.KASA_COLLECTOR_AUTH_MAX_RETRIES
        self.timeout_seconds = Config.KASA_COLLECTOR_AUTH_TIMEOUT

    async def connect(self) -> None:
        """Acquire the long-lived device (source) clients.

        Initializes manual devices and runs the initial discovery once at startup;
        the resulting device clients are reused across poll cycles and released via
        ``close()`` on shutdown. Periodic re-discovery runs as a separate task.
        """
        await self.reconcile_manual_devices()
        if Config.KASA_COLLECTOR_ENABLE_AUTO_DISCOVERY:
            self.logger.debug("Starting initial device discovery...")
            await self.discover_devices()

    async def close(self) -> None:
        """Release all device clients on shutdown (disconnect + clear registries)."""
        await self.disconnect_all_devices()

    async def reconcile_manual_devices(self) -> None:
        """Ensure every host in KASA_COLLECTOR_DEVICE_HOSTS is registered.

        Listing a host in the env var is an explicit operator statement — "collect
        this" — so it must not depend on a lossy broadcast, and it must not depend on
        the one moment the process happened to start. Previously this ran ONCE at
        startup: a manual host that was briefly unreachable then (a reboot, DNS not
        yet warm, a flapping link) was silently absent for the life of the process,
        recoverable only by restarting. That left the devices the operator explicitly
        asked for with the WEAKEST recovery — discovered hosts get another chance
        every discovery interval; manual ones got one chance ever.

        Now it runs on every discovery cycle and attempts only the hosts that are not
        currently registered, so an env-listed device always converges to collected
        without re-connecting (and re-handshaking) the ones already working. A host
        configured by name is resolved again first: one whose name now points elsewhere
        is dropped at its old address and re-added at the new one.
        """
        self._adding_at.clear()
        await self._release_moved_manual_hosts()
        await self._add_missing_manual_hosts()
        await self._recall_loans()

    async def _add_missing_manual_hosts(self) -> None:
        """Attempt every configured host that is not currently registered."""
        missing = [
            entry
            for entry in self.device_hosts
            if self.manual_addresses.get(entry, entry) not in self.devices
        ]
        if not missing:
            return
        if self.devices:
            # Not the first pass — say what is being recovered and why.
            self.logger.info(
                "Re-attempting %s configured device(s) not currently registered: %s",
                len(missing),
                ", ".join(missing),
            )
        await self._add_manual_devices(missing)

    async def _release_moved_manual_hosts(self) -> None:
        """Drop each name-configured host whose name no longer resolves to its address.

        The registry is keyed by the address a DEVICE_HOSTS name resolved to. After a
        DHCP move and a DNS update, that address belongs to something else: left in
        place, the configured device is never collected at its new address, and
        whatever took the old one keeps being polled, credentialed and written under
        the configured device's name. A name that does not resolve this pass (a DNS
        outage), or that still resolves to its address among others, keeps its
        registration. A moved name's old address is forgotten too, so the reclaim
        probe never re-registers whatever holds it now, and the name is re-added at
        the address this pass decided on.
        """
        for entry, address in list(self.manual_addresses.items()):
            if entry == address:
                continue  # configured by IP: there is nothing to re-resolve
            try:
                addresses = await resolve_ipv4s(entry)
            except OSError as e:
                self.logger.info(
                    "Could not re-resolve %s, keeping %s: %s", entry, address, e
                )
                continue
            if not addresses or address in addresses:
                continue
            resolved = addresses[0]
            self.logger.warning(
                "Configured device %s now resolves to %s, not %s: dropping the old "
                "address and connecting at the new one.",
                entry,
                resolved,
                address,
            )
            del self.manual_addresses[entry]
            self._moved_to[entry] = resolved
            if not self._is_listed(address):  # no other entry has it
                await self._drop_address(address)

    async def _recall_loans(self) -> None:
        """Drop each client on loan at an address that is no longer listed.

        Runs once every name of the pass is resolved. An address known before the loan
        stays known, so whatever answers there is probed again as the unlisted device it
        is.
        """
        for address, (client, was_known) in list(self._on_loan.items()):
            if self.devices.get(address) is not client:
                del self._on_loan[address]  # replaced, or already dropped
            elif not self._is_listed(address):
                del self._on_loan[address]
                await self._drop_address(address, forget=not was_known)

    async def _drop_address(self, address: str, *, forget: bool = True) -> None:
        """Unregister whatever is at ``address`` and close its client."""
        device = self.devices.pop(address, None)
        self.emeter_devices.pop(address, None)
        self.polling_devices.pop(address, None)
        self.last_poll_ok.pop(address, None)
        self.discovery_misses.pop(address, None)
        self.retired.pop(address, None)
        if forget:
            self._forget(address)
        if device is not None:
            await self._release(device)

    async def _add_manual_devices(self, hosts: list[str]) -> None:
        """Connect and register the given manually configured hosts, in parallel.

        Processes devices specified in KASA_COLLECTOR_DEVICE_HOSTS environment
        variable. Manual devices are useful for:
        - Devices on different subnets that can't be discovered
        - Specific devices you want to ensure are always monitored
        - Devices with static IPs that should always be included

        Uses parallel processing for faster initialization when multiple
        devices are configured. Errors for individual devices don't prevent
        others from being added.
        """
        if not hosts:
            return

        async def connect_address(entry: str) -> str:
            """The one address this attempt connects to and vouches for.

            Resolved here, once, and handed to get_device as an address: a second lookup
            of a name with several records could connect to another one.
            """
            if _is_ipv4(entry):
                return entry
            moved = self._moved_to.pop(entry, None)
            addresses = [moved] if moved else await resolve_ipv4s(entry)
            if not addresses:
                raise OSError(f"{entry} resolves to no IPv4 address")
            address = addresses[0]
            self._adding_at[entry] = address
            return address

        async def add_manual_device(ip: str) -> None:
            """Add a single manual device by IP address.

            Args:
                ip: IP address or hostname of the device to add.
            """
            try:
                device = await KasaAPI.get_device(
                    await connect_address(ip),
                    self.tplink_username,
                    self.tplink_password,
                )
                # Key on the RESOLVED address, not the configured string: device.host is
                # the IPv4 on every path, which makes the `ip` tag an actual IP for
                # manual and discovered devices alike.
                key = str(getattr(device, "host", "") or ip)
                previous = self.devices.get(key)
                if previous is not None and previous is not device:
                    # Discovery already holds this address: close its client first.
                    await self._release(previous)
                self.devices[key] = device
                self.manual_addresses[ip] = key
                self._adding_at.pop(ip, None)
                # Check and store devices based on emeter capabilities
                self._check_and_add_emeter_device(key, device)
                device_name = get_device_name(device)
                # Always show manually added devices at INFO level. Report the RESOLVED
                # address under "IP" and the configured entry separately -- the old line
                # printed the DEVICE_HOSTS string under "IP", which for a DNS-configured
                # host was a name, matching the tag defect this keying fixed.
                self.logger.info(
                    "Manually added device: %s (IP: %s, configured as: %s)",
                    device_name,
                    key,
                    ip,
                )
            # swallowed-exceptions: per-device boundary inside a TaskGroup. One unreachable
            # manual host must not cancel its siblings -- an unhandled raise here would abort
            # the whole parallel add. Traceback preserved via logger.exception.
            # Still true at 17cb907 (added 2026-09-05) (reviewed 2026-12-19)
            except Exception as e:
                self.logger.exception("Failed to add manual device %s: %s", ip, e)

        # Process all manual devices in parallel
        async with asyncio.TaskGroup() as tg:
            for ip in hosts:
                tg.create_task(add_manual_device(ip))

    async def discover_devices(self) -> None:
        """Discover Kasa devices on the local network.

        Performs network discovery using broadcast packets to find all Kasa
        devices on the same subnet. Discovered devices are authenticated in
        parallel for efficiency. Already known devices are skipped.

        Discovery behavior:
        - Skipped if KASA_COLLECTOR_ENABLE_AUTO_DISCOVERY is False
        - First discovery logs at INFO level, subsequent at DEBUG
        - Respects existing manual devices (won't override)
        - Authenticates new devices in parallel using TaskGroup
        - Tracks discovery time and schedules next discovery

        Note:
            Discovery only finds devices on the same subnet. For devices
            on different subnets, use manual configuration.
        """
        # Configured hosts are re-checked every pass, independently of discovery:
        # they are intent, and broadcast results have no bearing on them.
        await self.reconcile_manual_devices()

        if not Config.KASA_COLLECTOR_ENABLE_AUTO_DISCOVERY:
            self.logger.debug("Auto-discovery is disabled. Skipping device discovery.")
            return

        # Log at INFO level for first discovery, DEBUG for subsequent
        if not self.first_discovery_complete:
            self.logger.info("Starting initial device discovery...")
        else:
            self.logger.debug("Starting device discovery...")

        # Track the start time for measuring how long the discovery takes
        start_time = datetime.now(UTC)

        # Discover devices
        discovered_devices = await KasaAPI.discover_devices()
        num_discovered = len(discovered_devices)
        if num_discovered > 0:
            self.logger.info("Discovered %s devices.", num_discovered)
        else:
            self.logger.warning("No devices discovered on the network.")

        # Prune devices that have dropped off the network (no-op unless
        # KASA_COLLECTOR_KEEP_MISSING_DEVICES is False; never prunes manual hosts).
        await self.remove_missing_devices(discovered_devices)

        # Pruning stops us polling a device; it does not mean we forget it. Give every
        # previously-known address a direct probe — broadcast silence is not absence.
        await self.reclaim_retired_devices(discovered_devices)

        # List to hold async tasks for parallel execution
        auth_tasks = []

        for ip, device in discovered_devices.items():
            if ip not in self.devices:  # Only authenticate new devices
                allow_credentials = self._may_use_credentials(ip)
                auth_tasks.append(
                    self._authenticate_device_with_retry(ip, device, allow_credentials)
                )
                device_name = get_device_name(device)
                dns_name = await get_hostname_cached(ip)
                self.logger.debug(
                    "Device discovered: %s, IP: %s, DNS: %s", device_name, ip, dns_name
                )

        # Run all authentication tasks concurrently
        if auth_tasks:
            try:
                async with asyncio.TaskGroup() as tg:
                    for task_coro in auth_tasks:
                        tg.create_task(task_coro)
            except* Exception as eg:
                self.logger.exception(
                    "Error(s) during device authentication: %s",
                    "; ".join(type(exc).__name__ for exc in eg.exceptions),
                )

        # Track the time taken for discovery and authentication
        end_time = datetime.now(UTC)
        elapsed_time = (end_time - start_time).total_seconds()

        # Show completion at INFO level for first discovery
        if not self.first_discovery_complete:
            self.logger.info(
                "Initial device discovery completed in %.2f seconds.", elapsed_time
            )
            self.logger.info(
                "Found %s devices with energy monitoring capabilities.",
                len(self.emeter_devices),
            )
        else:
            self.logger.debug(
                "Device discovery completed in %.2f seconds.", elapsed_time
            )

        # Calculate the time of the next discovery based on the interval and log it
        next_discovery_interval = Config.KASA_COLLECTOR_DEVICE_DISCOVERY_INTERVAL
        # Compute in aware UTC, then .astimezone() to the container's zone for DISPLAY.
        # A bare .strftime() on an aware UTC value renders UTC verbatim — it does not
        # convert — so this log line would silently flip from local to UTC without it.
        next_discovery_time = (
            (datetime.now(UTC) + timedelta(seconds=next_discovery_interval))
            .astimezone()
            .strftime("%Y-%m-%d %H:%M:%S")
        )
        self.logger.debug("Next device discovery will run at %s.", next_discovery_time)

        # Mark first discovery as complete
        self.first_discovery_complete = True

    def _may_use_credentials(self, ip: str) -> bool:
        """Whether the TP-Link credentials may be handed to the device at ``ip``.

        True only for a device the operator listed in KASA_COLLECTOR_DEVICE_HOSTS (by its
        resolved address too), or for every device when KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES
        is set. Any other device is authenticated WITHOUT credentials, so a rogue responder
        on the LAN is never handed the account's credentials.

        It deliberately does NOT trust `known_addresses`. A device is remembered there the
        moment it is collected from AT ALL, credentials or not, so a plain IOT responder that
        needs none can put itself in that set; trusting it would let such a responder be handed
        the credentials on a later cycle (through `reclaim_retired_devices`). Listing, or the
        trust flag, is the only thing that authorises credentials.
        """
        if Config.KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES:
            return True
        return self._is_listed(ip)

    def _is_listed(self, ip: str) -> bool:
        """Whether the operator listed ``ip`` in KASA_COLLECTOR_DEVICE_HOSTS (or its address).

        A listed name counts at the address it is registered at, and at the one its
        latest add attempt resolved it to while that add has not succeeded.

        A device trusted only through KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES is not listed,
        so it is never logged in to over AES, whose every login hands the device a
        credential it could reuse (``KasaAPI.get_device``'s ``refuse_aes_login``).
        """
        return self._is_configured(ip) or ip in self._adding_at.values()

    def _is_configured(self, ip: str) -> bool:
        """Whether ``ip`` is an entry, or the address a name is registered at."""
        return ip in self.device_hosts or ip in self.manual_addresses.values()

    def _register(self, ip: str, device: Device) -> None:
        """Register a client that discovery or the reclaim probe connected."""
        if self._is_listed(ip) and not self._is_configured(ip):
            self._on_loan[ip] = (device, ip in self.known_addresses)
        self.devices[ip] = device
        self._check_and_add_emeter_device(ip, device)

    def _warn_unlisted(self, ip: str) -> None:
        """Tell the operator once that ``ip`` was found but had its credentials withheld.

        A discovered device that needs the TP-Link account but is neither listed nor
        trusted is left unauthenticated. Warn the first time only, so the
        line does not repeat every discovery cycle.
        """
        if ip in self._unlisted_warned:
            return
        self._unlisted_warned.add(ip)
        self.logger.warning(
            "Discovered device %s needs TP-Link credentials but is not trusted: it is "
            "not in KASA_COLLECTOR_DEVICE_HOSTS and "
            "KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES is off, so its credentials were "
            "withheld. Add it to KASA_COLLECTOR_DEVICE_HOSTS to collect from it, or set "
            "KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES=true to authenticate every "
            "discovered device (less safe).",
            ip,
        )

    def _warn_insecure_login(self, ip: str) -> None:
        """Tell the operator once that ``ip`` asked for a login that sends the password.

        The device is discovered, not listed, and its discovery reply asks for an AES
        login, which hands the device a credential it could log in to the owner's
        devices with. Anything on the LAN can answer discovery that way.
        """
        if ip in self._unlisted_warned:
            return
        self._unlisted_warned.add(ip)
        self.logger.warning(
            "Discovered device %s asks for an AES login, which hands the device a "
            "credential it could log in to your devices with, so its credentials were "
            "withheld. If it is your device, add it to KASA_COLLECTOR_DEVICE_HOSTS to "
            "collect from it.",
            ip,
        )

    async def _authenticate_device_with_retry(
        self, ip: str, discovered_device: Device | None, allow_credentials: bool = False
    ) -> None:
        """Authenticate a device with retry logic and multiple fallback strategies.

        Args:
            ip: IP address of the device to authenticate.
            discovered_device: Device object from discovery (may be None).

        Authentication strategy:
        1. Try using the discovered device object directly
        2. If that fails, create new connection with credentials
        3. If credentials fail, try without authentication
        4. Handle specific device types (SmartDevice vs legacy)

        The method implements exponential backoff and handles various
        error conditions including:
        - Connection timeouts
        - Authentication failures
        - Network connectivity issues
        - Device-specific protocol requirements
        """
        # Credentials are withheld from a device that is not allowed to receive them:
        # it is authenticated without them, and if it turns out to need them, it is left
        # alone with a one-time note to the operator.
        username = self.tplink_username if allow_credentials else None
        password = self.tplink_password if allow_credentials else None

        # First try to use the discovered device directly
        if discovered_device:
            # The RETURNED device is the one to keep: a discovered KLAP strip comes back
            # re-classed as IotStrip (python-kasa#1748), the object passed in does not.
            ready = await KasaAPI.authenticate_discovered_device(
                discovered_device, username, password
            )
            if ready is not None:
                self._register(ip, ready)
                device_name = get_device_name(ready)
                hostname = await get_hostname_cached(ip)
                # Show details on first run at INFO level
                if not self.first_discovery_complete:
                    self.logger.info(
                        "Authenticated device: %s (IP: %s, Host: %s)",
                        device_name,
                        ip,
                        hostname,
                    )
                else:
                    self.logger.debug(
                        "Authenticated device: %s (IP: %s, Host: %s)",
                        device_name,
                        ip,
                        hostname,
                    )
                return
            else:
                # A discovered SmartDevice reports no usable state without credentials,
                # and the discovery object never carries them (discovery enumerates without
                # credentials). If we are allowed to use them (the device is
                # listed or trusted), fall through to the credentialed get_device() retry
                # below -- that fresh connection DOES log in. If not, withhold them and tell
                # the operator once, rather than retrying a device we may not authenticate.
                if (
                    discovered_device.__class__.__name__ == "SmartDevice"
                    and not allow_credentials
                ):
                    self._warn_unlisted(ip)
                    return

        # Fallback to creating new connection if discovered device fails
        for attempt in range(1, self.max_retries + 1):
            try:
                # Add timeout for authentication process
                authenticated_device = await asyncio.wait_for(
                    KasaAPI.get_device(
                        ip,
                        username,
                        password,
                        refuse_aes_login=not self._is_listed(ip),
                    ),
                    timeout=self.timeout_seconds,
                )

                # If authentication is successful, store the device
                self._register(ip, authenticated_device)
                device_name = get_device_name(authenticated_device)
                hostname = await get_hostname_cached(ip)
                # Show details on first run at INFO level
                if not self.first_discovery_complete:
                    self.logger.info(
                        "Authenticated device: %s (IP: %s, Host: %s)",
                        device_name,
                        ip,
                        hostname,
                    )
                else:
                    self.logger.debug(
                        "Authenticated device: %s (IP: %s, Host: %s)",
                        device_name,
                        ip,
                        hostname,
                    )
                return  # Exit if authentication succeeds

            except InsecureLoginRefused:
                self._warn_insecure_login(ip)
                return
            except TimeoutError:
                self.logger.warning(
                    "Timeout authenticating %s. Retry %s/%s",
                    ip,
                    attempt,
                    self.max_retries,
                )
            except Exception as e:
                # Check if it's a credentials error specifically
                error_msg = str(e)
                if (
                    "credentials" in error_msg.lower()
                    or "authentication" in error_msg.lower()
                    or "challenge" in error_msg.lower()
                ):
                    self.logger.warning(
                        "Device %s requires authentication. Attempting without credentials...",
                        ip,
                    )
                    # Don't retry for credential errors
                    break
                elif "connection reset" in error_msg.lower():
                    self.logger.warning(
                        "Device %s reset connection. It may be offline or unreachable. Retry %s/%s",
                        ip,
                        attempt,
                        self.max_retries,
                    )
                else:
                    self.logger.warning(
                        "Failed to auth %s: %s. Retry %s/%s",
                        ip,
                        e,
                        attempt,
                        self.max_retries,
                    )

        # After max retries or credential failure, try without authentication
        try:
            # Try to connect without credentials as some devices may not require them
            unauthenticated_device = await KasaAPI.get_device(ip)
            self._register(ip, unauthenticated_device)
            device_name = get_device_name(unauthenticated_device)
            hostname = await get_hostname_cached(ip)
            # Show details on first run at INFO level
            if not self.first_discovery_complete:
                self.logger.info(
                    "Connected without auth: %s (IP: %s, Host: %s)",
                    device_name,
                    ip,
                    hostname,
                )
            else:
                self.logger.debug(
                    "Connected without auth: %s (IP: %s, Host: %s)",
                    device_name,
                    ip,
                    hostname,
                )
        # swallowed-exceptions: every branch logs except an unlisted device refused for
        # credentials we withheld on purpose; _warn_unlisted reports that once per address,
        # so a repeat each discovery cycle is the expected refusal, not a lost failure. (added 2026-11-02)
        except Exception as e:
            error_msg = str(e)
            needs_credentials = (
                "challenge" in error_msg.lower()
                or "credentials" in error_msg.lower()
                or "authentication" in error_msg.lower()
            )
            if "connection reset" in error_msg.lower():
                self.logger.exception(
                    "Device %s is unreachable (connection reset). "
                    "It may be offline, blocked by firewall, or have networking issues.",
                    ip,
                )
            elif needs_credentials and not allow_credentials:
                # A new device on the LAN that wants the account credentials. We did not
                # hand them over; tell the operator once how to opt it in.
                self._warn_unlisted(ip)
            elif "challenge" in error_msg.lower():
                self.logger.exception(
                    "Device %s requires TP-Link cloud credentials. "
                    "Please set KASA_COLLECTOR_TPLINK_USERNAME and "
                    "KASA_COLLECTOR_TPLINK_PASSWORD.",
                    ip,
                )
            else:
                self.logger.exception("Failed to connect to device %s: %s", ip, e)

    def _load_known_addresses(self) -> set[str]:
        """Read the persisted device roster, tolerating every way it can be unusable.

        A missing, unreadable or corrupt file must never stop the collector starting —
        it degrades to discovery-only, which is where we were before this existed.
        """
        try:
            raw = json.loads(self._known_file.read_text(encoding="utf-8"))
            addresses = {str(a) for a in raw.get("addresses", []) if a}
            if addresses:
                self.logger.info(
                    "Loaded %s previously-known device(s) to re-probe.", len(addresses)
                )
            return addresses
        except FileNotFoundError:
            return set()
        except (OSError, ValueError, AttributeError) as e:
            self.logger.warning(
                "Could not read %s (%s) — starting from discovery only.",
                self._known_file,
                e,
            )
            return set()

    def _remember(self, address: str) -> None:
        """Record an address we are collecting from, and persist the roster.

        Writes via a temp file + os.replace so a crash mid-write cannot leave a
        truncated roster that reads as "no devices" on the next start.
        """
        if address in self.known_addresses:
            return
        self.known_addresses.add(address)
        self._persist_known()

    def _forget(self, address: str) -> None:
        """Drop an address from the persisted roster."""
        if address not in self.known_addresses:
            return
        self.known_addresses.discard(address)
        self._persist_known()

    def _persist_known(self) -> None:
        """Write the roster via a temp file + os.replace."""
        try:
            self._known_file.parent.mkdir(parents=True, exist_ok=True)
            tmp = self._known_file.with_suffix(".tmp")
            tmp.write_text(
                json.dumps({"addresses": sorted(self.known_addresses)}, indent=2),
                encoding="utf-8",
            )
            os.replace(tmp, self._known_file)
        except OSError as e:
            # Persisting is an optimisation over discovery, never a precondition for it.
            self.logger.debug(
                "Could not persist known devices to %s: %s", self._known_file, e
            )

    async def reclaim_retired_devices(
        self, discovered_devices: dict[str, Device]
    ) -> None:
        """Re-probe addresses we used to collect from, by unicast.

        Discovery is a broadcast, and a device that stops answering one is not
        necessarily gone — measured live, two devices went silent for twelve hours and
        then started answering again on their own, with nothing changed. Broadcast
        silence drifts on a timescale of HOURS; pruning judges it in minutes.

        So a retired address gets a direct connection attempt each discovery round. That
        is the same call manual hosts use, and it demonstrably works where broadcast does
        not: every one of the devices that had gone silent answered `get_device()`
        instantly with full emeter data. A device that answers is re-registered and
        collection resumes by itself; one that does not stays retired, costing a single
        probe per round rather than a place in the 15-second poll cycle.

        Anything discovery DID return is dropped from the retired set here and left to
        the normal authentication path, so the two routes never both register a device.
        """
        for ip in list(self.retired):
            if ip in discovered_devices or ip in self.devices:
                self.retired.pop(ip, None)

        # Probe every address we have ever collected from that is not currently
        # registered and was not just discovered. `retired` covers devices pruned THIS
        # run; `known_addresses` additionally covers a restart, after which a device
        # broadcast cannot currently see would otherwise never be tried at all.
        candidates = [
            ip
            for ip in self.known_addresses | set(self.retired)
            if ip not in self.devices and ip not in discovered_devices
        ]
        if not candidates:
            return

        async def reclaim(ip: str) -> None:
            try:
                # Credentials only to a device allowed to receive them: a remembered
                # address is re-probed either way (an IOT device needs none), but a
                # self-promoted cred-less responder is never handed them.
                allow = self._may_use_credentials(ip)
                device = await KasaAPI.get_device(
                    ip,
                    self.tplink_username if allow else None,
                    self.tplink_password if allow else None,
                    refuse_aes_login=not self._is_listed(ip),
                )
                key = str(getattr(device, "host", "") or ip)
                self._register(key, device)
                self.mark_reachable(key)
                self.retired.pop(ip, None)
                self.discovery_misses.pop(key, None)
                self.logger.info(
                    "Recovered device not seen by discovery: %s (IP: %s)",
                    get_device_name(device),
                    key,
                )
            except InsecureLoginRefused:
                self._warn_insecure_login(ip)
            # swallowed-exceptions: per-device boundary inside a TaskGroup. A retired
            # address that is still unreachable is the EXPECTED case, not an error — it
            # stays retired and is retried next round. Raising here would cancel the
            # siblings and abort the whole reclaim pass.
            # Still true at 17cb907 (added 2026-09-20) (reviewed 2026-12-19)
            except Exception as e:
                self.logger.debug("Retired device %s still unreachable: %s", ip, e)

        async with asyncio.TaskGroup() as tg:
            for ip in candidates:
                tg.create_task(reclaim(ip))

    async def _release(self, device: Device) -> None:
        """Close a client the registry has dropped, through ``release_client``."""
        close = getattr(self, "release_client", None) or KasaAPI.disconnect_device
        await close(device)

    def is_current(self, key: str, device: Device) -> bool:
        """Whether ``device`` is still the client registered under ``key``."""
        return self.devices.get(key) is device

    async def connect_fresh(self, key: str) -> Device:
        """A new, updated client for the device registered under ``key``.

        Connected exactly as a reclaimed address is: credentials only where the
        trust rules allow them, and never over a password-sending login to a device
        that is not listed. An unfinished add lists only the client on loan there: one
        registered before it belongs to a device the name merely points at.
        """
        listed = self._is_configured(key) or key in self._on_loan
        allow = listed or Config.KASA_COLLECTOR_TRUST_DISCOVERED_DEVICES
        return await KasaAPI.get_device(
            key,
            self.tplink_username if allow else None,
            self.tplink_password if allow else None,
            refuse_aes_login=not listed,
        )

    def swap_client(self, key: str, old: Device, new: Device) -> bool:
        """Register ``new`` in place of ``old`` in every registry that holds it."""
        if getattr(self, "_shutting_down", False) or self.devices.get(key) is not old:
            return False
        self.devices[key] = new
        loans = getattr(self, "_on_loan", {})
        if key in loans and loans[key][0] is old:
            loans[key] = (new, loans[key][1])
        for registry in (self.emeter_devices, self.polling_devices):
            if registry.get(key) is old:
                registry[key] = new
        return True

    def mark_reachable(self, ip: str) -> None:
        """Record that a device answered a poll.

        Called by the poller for every device that responded, including one whose
        data then failed to reach InfluxDB — that is a storage failure, not a device
        failure, and the device is demonstrably present either way.

        Uses a monotonic clock: this is an elapsed-time question, and a wall clock can
        step backwards over an NTP correction or a DST change, which would make a fresh
        poll look stale and evict a live device.
        """
        self.last_poll_ok[ip] = time.monotonic()

    async def remove_missing_devices(
        self, discovered_devices: dict[str, Device]
    ) -> None:
        """Remove devices that are no longer discovered on the network.

        Args:
            discovered_devices: Dictionary of currently discovered devices.

        Only removes devices if KASA_COLLECTOR_KEEP_MISSING_DEVICES is False.
        This allows handling of temporarily offline devices vs permanently
        removed devices based on configuration preference.

        A device that has answered a poll recently is NEVER pruned, whatever discovery
        says. Broadcast absence is an inference; a successful poll is direct evidence.
        Healthy devices do stop answering broadcast while they keep serving every poll,
        and no miss threshold can tell those apart: it only counts how long to trust the
        wrong signal.
        """
        if Config.KASA_COLLECTOR_KEEP_MISSING_DEVICES:
            return
        threshold = Config.KASA_COLLECTOR_DISCOVERY_MISS_THRESHOLD
        # Pruning is evaluated once per discovery round, so "answered a poll within one
        # discovery interval" is the natural window: the device has proven itself since
        # about the last time this ran.
        grace = Config.KASA_COLLECTOR_DEVICE_DISCOVERY_INTERVAL
        now = time.monotonic()
        for ip in list(self.devices.keys()):
            # Never prune manually-configured devices: they won't appear in a
            # broadcast discovery result (e.g. cross-subnet), so their absence
            # there doesn't mean they're gone.
            # Never prune manually-configured devices. Match the configured entry AND the
            # address it resolved to, since the registry is keyed by resolved address.
            if ip in self.device_hosts or ip in self.manual_addresses.values():
                continue

            if ip in discovered_devices:
                # Seen again — any earlier misses were transient loss, not absence.
                self.discovery_misses.pop(ip, None)
                continue

            # It did not answer the broadcast, but is it actually gone? A device we are
            # still successfully polling is present, and that outranks the broadcast.
            last_ok = self.last_poll_ok.get(ip)
            if last_ok is not None and (now - last_ok) <= grace:
                self.discovery_misses.pop(ip, None)
                self.logger.debug(
                    "Not discovered but answered a poll %.0fs ago — keeping: %s",
                    now - last_ok,
                    ip,
                )
                continue

            misses = self.discovery_misses.get(ip, 0) + 1
            self.discovery_misses[ip] = misses
            if misses < threshold:
                # Tolerate a lossy round rather than dropping a healthy device out of
                # collection until the next discovery interval.
                self.logger.debug(
                    "Device not seen in discovery (%s/%s) — keeping: %s",
                    misses,
                    threshold,
                    ip,
                )
                continue

            missing_device = self.devices.pop(ip)
            self.discovery_misses.pop(ip, None)
            self.last_poll_ok.pop(ip, None)
            # Stop polling it, but REMEMBER it. reclaim_retired_devices() re-probes this
            # address by unicast every discovery round, so a device that comes back finds
            # its own way in.
            self.retired[ip] = time.monotonic()
            device_name = get_device_name(missing_device)
            self.emeter_devices.pop(
                ip, None
            )  # Remove from emeter devices if applicable
            self.polling_devices.pop(
                ip, None
            )  # Remove from polling devices if applicable
            # Its client is closed: a fresh one is made if it comes back.
            await self._release(missing_device)
            hostname = await get_hostname_cached(ip)
            self.logger.warning(
                "Device removed after %s consecutive missed discovery rounds: "
                "%s (IP: %s, Host: %s)",
                misses,
                device_name,
                ip,
                hostname,
            )

    def _check_and_add_emeter_device(self, ip: str, device: Device) -> None:
        """Check device capabilities and add to appropriate registries.

        Args:
            ip: IP address of the device.
            device: Device object to check.

        Examines the device for energy monitoring (emeter) capabilities
        and adds it to the appropriate registries. Devices with emeter
        are added to both emeter_devices and polling_devices registries.

        Also the one home for remembering the address: every registration path --
        discovery, authenticated, unauthenticated, manual and reclaim -- funnels
        through here, so the persisted roster cannot drift from the live one.
        """
        self._remember(ip)
        if measures_energy(device):
            self.emeter_devices[ip] = device
            self.polling_devices[ip] = (
                device  # Initially, only emeter devices get polled
            )

            # Log device emeter functionality as DEBUG
            device_name = get_device_name(device)
            self.logger.debug(
                "Device %s (IP: %s) supports emeter functionality.", device_name, ip
            )
        else:
            device_name = get_device_name(device)
            self.logger.debug("Device %s (IP: %s) no emeter support.", device_name, ip)

    async def disconnect_all_devices(self) -> None:
        """Disconnect from all devices during shutdown.

        Performs graceful disconnection from all managed devices,
        closing transport connections and clearing all registries.
        Uses concurrent disconnection for efficiency.

        This method should be called during application shutdown to
        ensure all resources are properly released.
        """
        # No client is swapped in from here on: it would be registered after the
        # registry's clients are closed, and never closed itself.
        self._shutting_down = True
        self.logger.info("Disconnecting from %s devices...", len(self.devices))
        await asyncio.gather(
            *(KasaAPI.disconnect_device(device) for device in self.devices.values()),
            return_exceptions=True,
        )

        self.devices.clear()
        self.emeter_devices.clear()
        self.polling_devices.clear()
        self.logger.info("All devices disconnected")
