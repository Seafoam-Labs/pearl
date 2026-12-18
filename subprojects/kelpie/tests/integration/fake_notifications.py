#!/usr/bin/env python3
"""Fake org.freedesktop.Notifications service on a private session bus.

Prints JSON-lines events for every Notify/CloseNotification call and accepts
``action <id> <key>`` / ``close <id> <reason>`` / ``quit`` lines on stdin so the
integration harness can drive server-side actions and closures.
"""

from __future__ import annotations

import json
import sys
import threading
from typing import Any

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib  # ty: ignore[missing-module-member]

BUS_NAME = "org.freedesktop.Notifications"
OBJECT_PATH = "/org/freedesktop/Notifications"


def jsonable(value: Any) -> Any:
    if isinstance(value, dbus.Boolean):
        return bool(value)
    if isinstance(value, (dbus.String, str)):
        return str(value)
    if isinstance(
        value,
        (
            dbus.Int16,
            dbus.Int32,
            dbus.Int64,
            dbus.UInt16,
            dbus.UInt32,
            dbus.UInt64,
            dbus.Byte,
            int,
        ),
    ):
        return int(value)
    if isinstance(value, (dbus.Double, float)):
        return float(value)
    if isinstance(value, (dbus.Array, dbus.Struct, list, tuple)):
        return [jsonable(item) for item in value]
    if isinstance(value, (dbus.Dictionary, dict)):
        return {str(key): jsonable(item) for key, item in value.items()}
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).decode("utf-8", "replace")
    return str(value)


def emit_event(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, separators=(",", ":")) + "\n")
    sys.stdout.flush()


class FakeNotifications(dbus.service.Object):
    def __init__(self, bus: dbus.Bus) -> None:
        super().__init__(bus, OBJECT_PATH)
        self.next_id = 1
        self.active: set[int] = set()
        self.lock = threading.Lock()

    @dbus.service.method(BUS_NAME, in_signature="susssasa{sv}i", out_signature="u")
    def Notify(
        self,
        app_name: Any,
        replaces_id: Any,
        app_icon: Any,
        summary: Any,
        body: Any,
        actions: Any,
        hints: Any,
        expire_timeout: Any,
    ) -> Any:
        requested = int(replaces_id)
        with self.lock:
            if requested != 0 and requested in self.active:
                notification_id = requested
            else:
                notification_id = self.next_id
                self.next_id += 1
            self.active.add(notification_id)
        record = {
            "app_name": str(app_name),
            "replaces_id": requested,
            "app_icon": str(app_icon),
            "summary": str(summary),
            "body": str(body),
            "actions": [str(item) for item in actions],
            "hints": {str(key): jsonable(value) for key, value in hints.items()},
            "expire_timeout": int(expire_timeout),
        }
        emit_event({"event": "notify", "id": notification_id, "record": record})
        return dbus.UInt32(notification_id)

    @dbus.service.method(BUS_NAME, in_signature="u", out_signature="")
    def CloseNotification(self, notification_id: Any) -> None:
        nid = int(notification_id)
        emit_event({"event": "close", "id": nid})
        with self.lock:
            existed = nid in self.active
            self.active.discard(nid)
        if existed:
            self.NotificationClosed(dbus.UInt32(nid), dbus.UInt32(3))

    @dbus.service.method(BUS_NAME, in_signature="", out_signature="as")
    def GetCapabilities(self) -> Any:
        return dbus.Array(["body", "actions"], signature="s")

    @dbus.service.method(BUS_NAME, in_signature="", out_signature="ssss")
    def GetServerInformation(self) -> tuple[str, str, str, str]:
        return ("FakeNotifications", "Test", "1.0", "1.2")

    @dbus.service.signal(BUS_NAME, signature="us")
    def ActionInvoked(self, notification_id: Any, action_key: Any) -> None:
        pass

    @dbus.service.signal(BUS_NAME, signature="uu")
    def NotificationClosed(self, notification_id: Any, reason: Any) -> None:
        pass

    def send_action(self, notification_id: int, action_key: str) -> None:
        self.ActionInvoked(dbus.UInt32(notification_id), action_key)
        emit_event(
            {
                "event": "action_sent",
                "id": notification_id,
                "action": action_key,
            }
        )

    def send_closed(self, notification_id: int, reason: int) -> None:
        with self.lock:
            self.active.discard(notification_id)
        self.NotificationClosed(dbus.UInt32(notification_id), dbus.UInt32(reason))
        emit_event({"event": "closed_sent", "id": notification_id, "reason": reason})


def stdin_loop(loop: GLib.MainLoop, service: FakeNotifications) -> None:
    for raw in sys.stdin:
        parts = raw.strip().split()
        if not parts:
            continue
        if parts[0] == "action" and len(parts) >= 3:
            notification_id = int(parts[1])
            action_key = parts[2]
            GLib.idle_add(
                lambda nid=notification_id, key=action_key: (
                    service.send_action(nid, key),
                    False,
                )[1]
            )
        elif parts[0] == "close" and len(parts) >= 2:
            notification_id = int(parts[1])
            reason = int(parts[2]) if len(parts) >= 3 else 2
            GLib.idle_add(
                lambda nid=notification_id, value=reason: (
                    service.send_closed(nid, value),
                    False,
                )[1]
            )
        elif parts[0] == "quit":
            GLib.idle_add(lambda: (loop.quit(), False)[1])
            break


def main() -> int:
    dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
    bus = dbus.SessionBus()
    name = dbus.service.BusName(
        BUS_NAME,
        bus,
        allow_replacement=False,
        replace_existing=False,
        do_not_queue=True,
    )
    _ = name
    service = FakeNotifications(bus)
    loop = GLib.MainLoop()
    threading.Thread(target=stdin_loop, args=(loop, service), daemon=True).start()
    emit_event({"event": "ready"})
    loop.run()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
