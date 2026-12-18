#!/usr/bin/env python3
"""Serve seeded support threads to a throwaway kelpied for UI polish.

Starts the offline fake Kelpie HTTP and WebSocket servers with a fixed set of
threads and messages, a private session bus and a kelpied bound to them. Keep
it running, then point the app at the same bus:

    tests/integration/.venv/bin/python tests/integration/seed_ui.py
    DBUS_SYSTEM_BUS_ADDRESS=<printed address> ./zig-out/bin/kelpie

Never touches the dev stack. The machine id is read from /etc/machine-id
because the daemon derives its device identity from it; the fake server is
keyed to the same id so signed requests verify.
"""

from __future__ import annotations

import base64
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))

from fake_kelpie import (  # noqa: E402
    FakeKelpieServer,
    FakeWsServer,
    default_chat,
    default_message,
)

SEED_HEX = "".join(f"{value:02x}" for value in range(32))
PACKAGE_ROOT = Path(__file__).resolve().parents[2]
KELPIED = PACKAGE_ROOT / "zig-out" / "bin" / "kelpied"
KELPICTL = PACKAGE_ROOT / "zig-out" / "bin" / "kelpictl"


def chat_id(number: int) -> str:
    """Valid `dvr_` id: 26 lowercase base32 characters derived from `number`."""
    encoded = base64.b32encode(number.to_bytes(16, "big")).decode("ascii").lower()
    return "dvr_" + encoded[:26]


def stamp(minute: int) -> str:
    hour, minute = divmod(minute, 60)
    return f"2026-11-19T{9 + hour:02d}:{minute:02d}:00Z"


def msg(
    cid: str,
    index: int,
    body: str,
    *,
    staff: bool,
    minute: int,
    message_id: int,
) -> dict[str, Any]:
    return default_message(
        cid,
        body,
        direction="staff" if staff else "user",
        author="Ada" if staff else "You",
        message_id=str(1700000000000000000 + message_id),
    ) | {"created_at": stamp(minute)}


def seed(server: FakeKelpieServer) -> int:
    """Populate threads that exercise the chat list and thread pane."""
    counter = 0

    def next_id() -> int:
        nonlocal counter
        counter += 1
        return counter

    threads: list[tuple[str, str, str, list[tuple[str, bool, str]]]] = [
        (
            chat_id(1),
            "Install fails with a GPG signature error on the second run",
            "open",
            [
                ("user", False, "Hi, the update to the system image fails with a signature error."),
                ("user", False, "Happens every time after the first reboot.\nLog excerpt:\n  gpg: BAD signature from \"Devario release\""),
                ("staff", True, "Thanks for the log. Can you tell me which mirror you are on?"),
                ("user", False, "The default one. I also tried the EU mirror, same error. 🙁"),
                ("staff", True, "Thanks. We are checking the key rotation on the mirror. Please try `shelly update --refresh-keys` and tell me the output."),
                ("user", False, "Done, it says keys refreshed but the install still fails with the same signature error."),
                ("staff", True, "That narrows it down. One more check: does `date` show the correct time? Clock skew breaks signature validity windows."),
                ("user", False, "Oh, it was 40 minutes behind. Synced with NTP and it works now. Thank you!"),
                ("staff", True, "Great, glad it is resolved. I will close this thread; reopen it if anything comes back."),
            ],
        ),
        (
            chat_id(2),
            "Question about attachments and what happens to logs I share here",
            "open",
            [("user", False, "Is it safe to attach a full journal export? I want to know who can read it.")],
        ),
        (
            chat_id(3),
            "Wifi drops every ten minutes on the Aqueous desktop",
            "closed",
            [
                ("user", False, "Wifi disconnects about every ten minutes."),
                ("staff", True, "Which card do you have? `lspci -nn | grep -i network` would help."),
                ("user", False, "Intel AX210, driver iwlwifi."),
                ("staff", True, "Known power-save issue on that card. Try disabling power saving and reconnect."),
            ],
        ),
        (
            chat_id(4),
            "Long-running thread for scroll and density checks",
            "open",
            [
                (
                    "user" if index % 2 == 0 else "staff",
                    index % 2 == 1,
                    f"Message {index + 1}: " + ("filler text to check wrapping and spacing across the thread pane. " * (1 + index % 3)).strip(),
                )
                for index in range(24)
            ],
        ),
    ]

    for cid, subject, status, entries in threads:
        chat = default_chat(cid, subject, status)
        chat["short_code"] = f"{next_id():08X}"[-8:]
        messages: list[dict[str, Any]] = []
        for index, (_, staff, body) in enumerate(entries):
            minute = index * 3 + 1
            message = msg(cid, index, body, staff=staff, minute=minute, message_id=next_id())
            messages.append(message)
        if messages:
            chat["last_activity"] = messages[-1]["created_at"]
        chat["created_at"] = stamp(0)
        server.add_chat(chat, messages)
    return len(threads)


def write_config(path: Path, api_url: str, ws_url: str) -> None:
    path.write_text(
        f"api_base={api_url}\n"
        f"ws_url={ws_url}\n"
        "allow_insecure_http=true\n"
        "log_level=info\n",
        encoding="utf-8",
    )
    path.chmod(0o600)


def main() -> int:
    for label, path in (("kelpied", KELPIED), ("kelpictl", KELPICTL)):
        if not path.is_file():
            print(f"{label} not found at {path}; run `zig build` first", file=sys.stderr)
            return 2

    machine_id = Path("/etc/machine-id").read_text(encoding="ascii").strip()
    server = FakeKelpieServer(seed_hex=SEED_HEX, machine_id=machine_id)
    ws_server = FakeWsServer(seed_hex=SEED_HEX, machine_id=machine_id).start()
    ws_server.http_server = server
    server.ws_server = ws_server
    server.start()
    count = seed(server)

    procs: list[subprocess.Popen[bytes]] = []
    with tempfile.TemporaryDirectory(prefix="kelpie-seed-") as directory:
        root = Path(directory)
        state_dir = root / "state"
        state_dir.mkdir(mode=0o700)
        config = root / "kelpie.conf"
        write_config(config, server.base_url, ws_server.url)
        bus_address = f"unix:path={root / 'system-bus'}"
        env = os.environ.copy()
        env["DBUS_SYSTEM_BUS_ADDRESS"] = bus_address
        try:
            bus = subprocess.Popen(
                ["dbus-daemon", "--session", "--nofork", f"--address={bus_address}"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
            procs.append(bus)
            deadline = time.monotonic() + 5
            while subprocess.run(
                ["busctl", f"--address={bus_address}", "list"],
                capture_output=True,
                check=False,
            ).returncode != 0:
                if time.monotonic() > deadline:
                    raise RuntimeError("private bus did not start")
                time.sleep(0.1)

            log = (root / "kelpied.log").open("w", encoding="utf-8")
            daemon = subprocess.Popen(
                [str(KELPIED), "--config", str(config), "--state-dir", str(state_dir)],
                env=env,
                stdout=subprocess.DEVNULL,
                stderr=log,
            )
            procs.append(daemon)

            deadline = time.monotonic() + 20
            listed: list[Any] = []
            while time.monotonic() < deadline:
                result = subprocess.run(
                    [str(KELPICTL), "list", "--json"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=False,
                )
                if result.returncode == 0:
                    import json

                    listed = json.loads(result.stdout).get("chats", [])
                    if len(listed) >= count:
                        break
                time.sleep(0.25)
            else:
                print("daemon did not sync the seeded threads", file=sys.stderr)
                return 1

            print(f"seeded {len(listed)} threads; daemon running with private bus")
            print(f"DBUS_SYSTEM_BUS_ADDRESS={bus_address} ./zig-out/bin/kelpie")
            print("press Ctrl-C to stop", flush=True)
            signal.pause()
        except KeyboardInterrupt:
            pass
        finally:
            for proc in reversed(procs):
                proc.terminate()
            for proc in procs:
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
            server.stop()
            ws_server.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
