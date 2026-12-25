# Copyright (c) Meta Platforms, Inc. and affiliates.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

"""BlueZ GATT peripheral for Muse Gadget setup (dbus-fast port).

changxing60: ImmortalWrt has no python3-dbus/python3-gi in its feed, only
python3-dbus-fast, so this replaces the SDK's dbus-python/GLib ble_server
with the same BleServer surface (open/run/stop/mtu/send_packets/disconnect)
on dbus-fast + asyncio. The GATT layout, UUIDs and adapter handling match
the upstream module; only the D-Bus transport differs.
"""

from __future__ import annotations

import asyncio
import logging
import signal
import threading
from pathlib import Path
from typing import Callable

from dbus_fast import BusType, Message, MessageType, Variant
from dbus_fast.aio import MessageBus
from dbus_fast.service import PropertyAccess, ServiceInterface, dbus_property, method, signal as dbus_signal

from musegadget.ble_framing import CHUNK_STAGGER_S, MAX_PACKET_BYTES
from musegadget.ble_setup import BluetoothUnavailable

log = logging.getLogger(__name__)

BLUEZ_SERVICE = "org.bluez"
DBUS_OM_IFACE = "org.freedesktop.DBus.ObjectManager"
DBUS_PROP_IFACE = "org.freedesktop.DBus.Properties"
GATT_MANAGER_IFACE = "org.bluez.GattManager1"
GATT_SERVICE_IFACE = "org.bluez.GattService1"
GATT_CHRC_IFACE = "org.bluez.GattCharacteristic1"
LE_ADV_MANAGER_IFACE = "org.bluez.LEAdvertisingManager1"
LE_ADV_IFACE = "org.bluez.LEAdvertisement1"
ADAPTER_IFACE = "org.bluez.Adapter1"
DEVICE_IFACE = "org.bluez.Device1"

SERVICE_UUID = "7fdd3d1c-38ea-46cf-8b46-314ecf5f240c"
RX_UUID = "4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01"
TX_UUID = "d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c"
PAIRED_FLAG_COMPANY_ID = 0xFFFF

APP_PATH = "/org/musegadget/app0"
ADV_PATH = "/org/musegadget/advertisement0"
_ASSUMED_MTU = MAX_PACKET_BYTES + 3
SYSFS_CLASS = Path("/sys/class")

_ADAPTER_GONE = ("org.freedesktop.DBus.Error.UnknownObject", "org.freedesktop.DBus.Error.UnknownMethod",
                 "org.freedesktop.DBus.Error.InvalidArgs")


def bluetooth_block(adapter: str | None = None) -> str | None:
    if adapter:
        entries = (SYSFS_CLASS / "bluetooth" / adapter.rsplit("/", 1)[-1]).glob("rfkill*")
    else:
        entries = (SYSFS_CLASS / "rfkill").glob("*")
    blocks = set()
    for entry in entries:
        try:
            if (entry / "type").read_text().strip() == "bluetooth":
                blocks.update(kind for kind in ("hard", "soft") if (entry / kind).read_text().strip() == "1")
        except OSError:
            continue
    if "hard" in blocks:
        return "Bluetooth is turned off by a hardware switch (rfkill hard block): turn the switch on and pair again."
    if blocks:
        return "Bluetooth is turned off (rfkill soft block): run `rfkill unblock bluetooth` as root and pair again."
    return None


# changxing60: BlueZ extended advertising registers but never reaches the
# air on the 5.4 vendor kernel / Marlin3 controller, so drive the HCI
# extended advertising commands directly (legacy PDU, name in adv data).
def _hci_ext_advertise(local_name: str, enable: bool) -> None:
    import ctypes, os, select, struct, time
    libc = ctypes.CDLL(None, use_errno=True)
    fd = libc.socket(31, 3, 1)
    addr = struct.pack("<HHH", 31, 0, 0) + b"\0" * 10
    if libc.bind(fd, addr, len(addr)) != 0:
        raise OSError(ctypes.get_errno(), os.strerror(ctypes.get_errno()))
    flt = struct.pack("<IIIH", 0xFFFFFFFF, 0xFFFFFFFF, 0xFFFFFFFF, 0)
    libc.setsockopt(fd, 0, 2, flt, len(flt))
    def cmd(op, params):
        os.write(fd, bytes([1]) + struct.pack("<HB", op, len(params)) + params)
        end = time.time() + 3
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 0.5)
            if not r:
                continue
            data = os.read(fd, 256)
            if data[0] == 4 and data[1] == 0x0E:
                if data[6] != 0:
                    raise OSError(f"HCI {op:#x} status {data[6]}")
                return
        raise OSError(f"HCI {op:#x} timeout")
    try:
        cmd(0x2039, bytes([0, 0]))
        if not enable:
            return
        cmd(0x203C, bytes([0]))
        params = struct.pack("<BH", 0, 0x0013)
        params += (160).to_bytes(3, "little") + (160).to_bytes(3, "little")
        params += bytes([7, 0, 0]) + b"\0" * 6 + bytes([0, 127, 1, 0, 1, 0, 0])
        cmd(0x2036, params)
        name = local_name.replace("MuseGadget", "MuseGadget-", 1).encode()
        uuid_le = bytes.fromhex("0c245fcf4e31468bcf46ea381c3ddd7f")
        adv = bytes.fromhex("020106") + bytes([0x11, 0x07]) + uuid_le + bytes.fromhex("04ffffff00")
        cmd(0x2037, bytes([0, 3, 1, len(adv)]) + adv)
        scan = bytes([len(name) + 1, 0x09]) + name
        cmd(0x2038, bytes([0, 3, 1, len(scan)]) + scan)
        cmd(0x2039, bytes([1, 1, 0, 0, 0]))
    finally:
        os.close(fd)


class Advertisement(ServiceInterface):
    def __init__(self, local_name: str) -> None:
        super().__init__(LE_ADV_IFACE)
        self._local_name = local_name

    @dbus_property(access=PropertyAccess.READ)
    def Type(self) -> 's':
        return "peripheral"

    @dbus_property(access=PropertyAccess.READ)
    def LocalName(self) -> 's':
        return self._local_name

    @dbus_property(access=PropertyAccess.READ)
    def ServiceUUIDs(self) -> 'as':
        return [SERVICE_UUID]

    @dbus_property(access=PropertyAccess.READ)
    def ManufacturerData(self) -> 'a{qv}':
        # changxing60 Marlin3 legacy advertising caps at 31 bytes:
        # name + 128-bit UUID + manufacturer data overflows and BlueZ
        # rejects registration. The app lists by ble_name, so drop the
        # paired-flag manufacturer data on this controller.
        return {}

    @dbus_property(access=PropertyAccess.READ)
    def Includes(self) -> 'as':
        return []

    @method()
    def Release(self):
        log.info("advertisement released by BlueZ")


class Characteristic(ServiceInterface):
    def __init__(self, service_path: str, index: int, uuid: str, flags: list[str],
                 on_write: Callable[[bytes, dict], None] | None = None) -> None:
        super().__init__(GATT_CHRC_IFACE)
        self.path = f"{service_path}/char{index}"
        self._service_path = service_path
        self._uuid = uuid
        self._flags = flags
        self._on_write = on_write
        self.notifying = False
        self._value = b""

    @dbus_property(access=PropertyAccess.READ)
    def Service(self) -> 'o':
        return self._service_path

    @dbus_property(access=PropertyAccess.READ)
    def UUID(self) -> 's':
        return self._uuid

    @dbus_property(access=PropertyAccess.READ)
    def Flags(self) -> 'as':
        return self._flags

    @dbus_property(access=PropertyAccess.READ)
    def Descriptors(self) -> 'ao':
        return []

    @dbus_property(access=PropertyAccess.READ)
    def Value(self) -> 'ay':
        return self._value

    @method()
    def ReadValue(self, options: 'a{sv}') -> 'ay':
        return self._value

    @method()
    def WriteValue(self, value: 'ay', options: 'a{sv}'):
        if self._on_write:
            self._on_write(bytes(value), {k: v.value for k, v in options.items()})

    @method()
    def StartNotify(self):
        log.info("client subscribed to %s", self._uuid)
        self.notifying = True

    @method()
    def StopNotify(self):
        self.notifying = False

    def notify(self, value: bytes) -> None:
        self._value = value
        if self.notifying:
            self.emit_properties_changed({"Value": value})


class Service(ServiceInterface):
    def __init__(self, index: int, uuid: str) -> None:
        super().__init__(GATT_SERVICE_IFACE)
        self.path = f"{APP_PATH}/service{index}"
        self._uuid = uuid
        self.characteristics: list[Characteristic] = []

    @dbus_property(access=PropertyAccess.READ)
    def UUID(self) -> 's':
        return self._uuid

    @dbus_property(access=PropertyAccess.READ)
    def Primary(self) -> 'b':
        return True

    @dbus_property(access=PropertyAccess.READ)
    def Characteristics(self) -> 'ao':
        return [c.path for c in self.characteristics]


class Application(ServiceInterface):
    def __init__(self, services: list[Service]) -> None:
        super().__init__(DBUS_OM_IFACE)
        self._services = services

    @method()
    def GetManagedObjects(self) -> 'a{oa{sa{sv}}}':
        objects = {}
        for service in self._services:
            objects[service.path] = {GATT_SERVICE_IFACE: {
                "UUID": Variant("s", service.UUID),
                "Primary": Variant("b", True),
                "Characteristics": Variant("ao", [c.path for c in service.characteristics]),
            }}
            for chrc in service.characteristics:
                objects[chrc.path] = {GATT_CHRC_IFACE: {
                    "Service": Variant("o", chrc.Service),
                    "UUID": Variant("s", chrc.UUID),
                    "Flags": Variant("as", chrc.Flags),
                    "Descriptors": Variant("ao", []),
                }}
        return objects


class BleServer:
    """Owns the adapter while setup is open; implements the setup Transport."""

    def __init__(self, local_name: str, on_write: Callable[[bytes], None],
                 on_disconnect: Callable[[], None]) -> None:
        self._local_name = local_name
        self._on_write = on_write
        self._on_disconnect = on_disconnect
        self._mtu = _ASSUMED_MTU
        self._device_path: str | None = None
        self._lock = threading.Lock()
        self._loop: asyncio.AbstractEventLoop | None = None
        self._bus: MessageBus | None = None
        self._adapter_path = ""
        self._saved_adapter: dict = {}
        self._tx: Characteristic | None = None
        self._stop_event: asyncio.Event | None = None

    # -- Transport --------------------------------------------------------------

    def mtu(self) -> int:
        with self._lock:
            return self._mtu

    def send_packets(self, packets: list[bytes]) -> None:
        if self._loop is not None:
            asyncio.run_coroutine_threadsafe(self._send(packets), self._loop)

    async def _send(self, packets: list[bytes]) -> None:
        for i, packet in enumerate(packets):
            if i:
                await asyncio.sleep(CHUNK_STAGGER_S)
            if self._tx is not None:
                self._tx.notify(packet)

    def disconnect(self, delay: float) -> None:
        if self._loop is not None:
            asyncio.run_coroutine_threadsafe(self._disconnect_after(delay), self._loop)

    async def _disconnect_after(self, delay: float) -> None:
        await asyncio.sleep(delay)
        with self._lock:
            path = self._device_path
        if path and self._bus is not None:
            try:
                introspection = await self._bus.introspect(BLUEZ_SERVICE, path)
                device = self._bus.get_proxy_object(BLUEZ_SERVICE, path, introspection).get_interface(DEVICE_IFACE)
                await device.call_disconnect()
            except Exception as err:
                log.warning("disconnect failed: %s", err)

    # -- Lifecycle --------------------------------------------------------------

    def open(self) -> None:
        """Turn an adapter on, or raise BluetoothUnavailable. Runs its own loop
        briefly; run() reconnects on the serving loop."""
        asyncio.run(self._open())

    async def _open(self) -> None:
        bus = await MessageBus(bus_type=BusType.SYSTEM).connect()
        try:
            adapters = await self._le_adapters(bus)
            if not adapters:
                raise BluetoothUnavailable(bluetooth_block() or "No Bluetooth adapter found; pairing needs Bluetooth LE.")
            failed, blocks, tried = [], [], set(adapters)
            async for path in self._then_new(bus, adapters, tried):
                try:
                    saved = {k: await self._prop_get(bus, path, ADAPTER_IFACE, k) for k in ("Alias", "Pairable")}
                    await self._prop_set(bus, path, ADAPTER_IFACE, "Powered", Variant("b", True))
                except Exception as exc:
                    name = getattr(exc, "type", "") or ""
                    if name in _ADAPTER_GONE:
                        continue
                    if name not in ("org.bluez.Error.Failed", "org.bluez.Error.Blocked", "org.bluez.Error.Busy"):
                        raise
                    failed.append(path)
                    blocks.append(bluetooth_block(path))
                    continue
                if failed:
                    log.info("pairing on %s: %s didn't turn on", path, ", ".join(failed))
                self._adapter_path, self._saved_adapter = path, saved
                return
            raise BluetoothUnavailable(next((b for b in blocks if b), None)
                                       or "Bluetooth didn't turn on: check `rfkill list` and `bluetoothctl show`, "
                                       "then pair again.")
        finally:
            bus.disconnect()

    async def _then_new(self, bus, adapters, tried):
        for path in adapters:
            yield path
        again = [p for p in await self._le_adapters(bus, again=True) if p not in tried]
        tried.update(again)
        for path in again:
            yield path

    async def _le_adapters(self, bus, again: bool = False) -> list[str]:
        introspection = await bus.introspect(BLUEZ_SERVICE, "/")
        om = bus.get_proxy_object(BLUEZ_SERVICE, "/", introspection).get_interface(DBUS_OM_IFACE)
        objects = await om.call_get_managed_objects()
        usable, unknown, full = [], [], []
        for path, ifaces in objects.items():
            if ADAPTER_IFACE not in ifaces:
                continue
            if not (GATT_MANAGER_IFACE in ifaces and LE_ADV_MANAGER_IFACE in ifaces):
                unknown.append(str(path))
                continue
            slots = ifaces[LE_ADV_MANAGER_IFACE].get("SupportedInstances")
            (full if slots is not None and int(slots.value) <= 0 else usable).append(str(path))
        if again:
            return usable + unknown
        return usable or unknown + full

    async def _prop_get(self, bus, path, iface, prop):
        introspection = await bus.introspect(BLUEZ_SERVICE, path)
        props = bus.get_proxy_object(BLUEZ_SERVICE, path, introspection).get_interface(DBUS_PROP_IFACE)
        return (await props.call_get(iface, prop)).value

    async def _prop_set(self, bus, path, iface, prop, variant):
        introspection = await bus.introspect(BLUEZ_SERVICE, path)
        props = bus.get_proxy_object(BLUEZ_SERVICE, path, introspection).get_interface(DBUS_PROP_IFACE)
        await props.call_set(iface, prop, variant)

    def run(self) -> None:
        asyncio.run(self._serve())

    async def _serve(self) -> None:
        self._loop = asyncio.get_running_loop()
        self._stop_event = asyncio.Event()
        bus = self._bus = await MessageBus(bus_type=BusType.SYSTEM).connect()
        try:
            await self._prop_set(bus, self._adapter_path, ADAPTER_IFACE, "Alias", Variant("s", self._local_name))
            await self._prop_set(bus, self._adapter_path, ADAPTER_IFACE, "Pairable", Variant("b", False))

            service = Service(0, SERVICE_UUID)
            rx = Characteristic(service.path, 0, RX_UUID, ["write", "write-without-response"],
                                on_write=self._handle_write)
            self._tx = Characteristic(service.path, 1, TX_UUID, ["read", "notify"])
            service.characteristics = [rx, self._tx]
            bus.export(APP_PATH, Application([service]))
            bus.export(service.path, service)
            bus.export(rx.path, rx)
            bus.export(self._tx.path, self._tx)
            bus.export(ADV_PATH, Advertisement(self._local_name))

            bus.add_message_handler(self._handle_message)
            await bus.call(Message(destination="org.freedesktop.DBus", path="/org/freedesktop/DBus",
                                   interface="org.freedesktop.DBus", member="AddMatch",
                                   signature="s",
                                   body=[f"type='signal',interface='{DBUS_PROP_IFACE}',member='PropertiesChanged',"
                                         f"arg0='{DEVICE_IFACE}'"]))

            introspection = await bus.introspect(BLUEZ_SERVICE, self._adapter_path)
            adapter_obj = bus.get_proxy_object(BLUEZ_SERVICE, self._adapter_path, introspection)
            try:
                await adapter_obj.get_interface(GATT_MANAGER_IFACE).call_register_application(APP_PATH, {})
                log.info("GATT service registered")
                _hci_ext_advertise(self._local_name, True)
                log.info("advertising as %s", self._local_name)
            except Exception as err:
                log.error("registration failed: %s", err)
                return

            for signum in (signal.SIGTERM, signal.SIGINT):
                self._loop.add_signal_handler(signum, self._stop_event.set)
            await self._stop_event.wait()
        finally:
            await self._teardown(bus)
            bus.disconnect()
            self._loop = None

    def stop(self) -> None:
        if self._loop is not None and self._stop_event is not None:
            self._loop.call_soon_threadsafe(self._stop_event.set)

    # -- Internals --------------------------------------------------------------

    def _handle_write(self, value: bytes, options: dict) -> None:
        with self._lock:
            if "mtu" in options and int(options["mtu"]) != self._mtu:
                self._mtu = int(options["mtu"])
                log.info("ATT MTU %d", self._mtu)
            if "device" in options:
                self._device_path = str(options["device"])
        self._on_write(value)

    def _handle_message(self, msg: Message) -> None:
        if msg.message_type is not MessageType.SIGNAL or msg.member != "PropertiesChanged":
            return
        if not msg.body or msg.body[0] != DEVICE_IFACE:
            return
        changed = {k: v.value for k, v in msg.body[1].items()}
        if "Connected" not in changed:
            return
        log.info("device %s %s", msg.path, "connected" if changed["Connected"] else "disconnected")
        if not changed["Connected"]:
            with self._lock:
                ours = self._device_path in (None, msg.path)
                if ours:
                    self._device_path = None
                    self._mtu = _ASSUMED_MTU
            if ours:
                self._on_disconnect()

    async def _teardown(self, bus) -> None:
        try:
            introspection = await bus.introspect(BLUEZ_SERVICE, self._adapter_path)
            adapter_obj = bus.get_proxy_object(BLUEZ_SERVICE, self._adapter_path, introspection)
            try:
                _hci_ext_advertise(self._local_name, False)
            except Exception:
                pass
            for iface, method_name, path in (
                (GATT_MANAGER_IFACE, "call_unregister_application", APP_PATH),
            ):
                try:
                    await getattr(adapter_obj.get_interface(iface), method_name)(path)
                except Exception:
                    pass
        except Exception:
            pass
        for key, value in self._saved_adapter.items():
            try:
                sig = "s" if isinstance(value, str) else "b"
                await self._prop_set(bus, self._adapter_path, ADAPTER_IFACE, key, Variant(sig, value))
            except Exception as err:
                log.warning("could not restore adapter %s: %s", key, err)
