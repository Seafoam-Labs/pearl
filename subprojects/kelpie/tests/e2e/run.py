#!/usr/bin/env python3
"""Opt-in dev-stack end-to-end harness.

Real stack runs must be requested explicitly with ``KELPIE_DEV_E2E=1``. The
run starts a temporary daemon with a throwaway machine-id against the deployed
dev stack, opens a chat through ``kelpictl``, verifies the Fluxer thread,
posts a staff reply with the dev session token, waits for the live push and
closes the chat again.
"""

from __future__ import annotations

import json
import os
import re
import secrets
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from pathlib import Path
from typing import Any

DEFAULT_API_URL = "https://yr19kot2yd.execute-api.us-east-1.amazonaws.com"
DEFAULT_WS_URL = "wss://75n0bdsj96.execute-api.us-east-1.amazonaws.com/prod"
DEFAULT_CONFIG_DIR = Path.home() / ".config" / "kelpie"
DEFAULT_FLUXER_API_BASE = "https://fluxer.com/api"
DEFAULT_GUILD_ID = "1579935642001874944"
CHAT_ID_RE = re.compile(r"^dvr_[a-z2-7]{26}$")


def load_env_file(path: Path) -> dict[str, str]:
    data: dict[str, str] = {}
    if not path.exists():
        return data
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        data[key.strip()] = value
    return data


def load_json_file(path: Path) -> dict[str, Any]:
    if not path.exists():
        return {}
    try:
        parsed = json.loads(path.read_text(encoding="utf-8"))
    except ValueError:
        return {}
    return parsed if isinstance(parsed, dict) else {}


def http_json(
    method: str,
    url: str,
    *,
    headers: dict[str, str] | None = None,
    body: dict[str, Any] | None = None,
    timeout: float = 30.0,
) -> tuple[int, Any]:
    data = (
        json.dumps(body, separators=(",", ":")).encode("utf-8")
        if body is not None
        else None
    )
    request_headers = {"Accept": "application/json", **(headers or {})}
    if data is not None:
        request_headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        url,
        data=data,
        headers=request_headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read()
            status = int(response.status)
    except urllib.error.HTTPError as error:
        raw = error.read()
        status = int(error.code)
    try:
        payload: Any = json.loads(raw.decode("utf-8"))
    except ValueError:
        payload = raw.decode("utf-8", errors="replace")
    return status, payload


def wait_until(
    predicate: Callable[[], bool],
    timeout: float,
    description: str,
) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.25)
    raise AssertionError(f"timed out waiting for {description}")


def run_ctl(
    ctl_path: str,
    env: dict[str, str],
    *args: str,
    stdin: str | None = None,
    timeout: float = 45.0,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [ctl_path, *args],
        input=stdin,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


def ctl_json(
    ctl_path: str,
    env: dict[str, str],
    *args: str,
    stdin: str | None = None,
    timeout: float = 45.0,
) -> dict[str, Any]:
    result = run_ctl(ctl_path, env, *args, stdin=stdin, timeout=timeout)
    if result.returncode != 0:
        raise AssertionError(
            f"kelpictl {' '.join(args)} failed (rc={result.returncode}): {result.stderr.strip()}"
        )
    payload = json.loads(result.stdout)
    if not isinstance(payload, dict):
        raise TypeError(f"kelpictl {' '.join(args)} returned non-object JSON")
    return payload


def bus_call(
    address: str,
    method: str,
    signature: str | None = None,
    *args: str,
) -> dict[str, Any]:
    command = [
        "busctl",
        f"--address={address}",
        "--json=short",
        "call",
        "org.devario.Kelpie1",
        "/org/devario/Kelpie1",
        "org.devario.Kelpie1",
        method,
    ]
    if signature is not None:
        command.append(signature)
        command.extend(args)
    result = subprocess.run(
        command, capture_output=True, text=True, timeout=45.0, check=False
    )
    if result.returncode != 0:
        raise AssertionError(f"busctl {method} failed: {result.stderr.strip()}")
    payload = json.loads(result.stdout)
    data = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(data, list) or len(data) != 1:
        raise AssertionError(f"busctl {method} unexpected reply: {payload}")
    envelope = json.loads(data[0])
    if not isinstance(envelope, dict):
        raise TypeError(f"busctl {method} unexpected envelope")
    return envelope


def require_ok(envelope: dict[str, Any], label: str) -> dict[str, Any]:
    if envelope.get("ok") is not True:
        raise AssertionError(f"{label} failed: {envelope}")
    result = envelope.get("result")
    if not isinstance(result, dict):
        raise TypeError(f"{label} missing result object: {envelope}")
    return result


def run_s3_driver(
    driver: str, *args: str, timeout: float = 60.0
) -> tuple[int, dict[str, Any]]:
    proc = subprocess.run(
        [driver, *args],
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    lines = [line for line in proc.stdout.splitlines() if line.strip()]
    if not lines:
        raise AssertionError(
            f"s3 driver produced no JSON output: rc={proc.returncode} "
            f"stdout={proc.stdout!r} stderr={proc.stderr!r}"
        )
    payload = json.loads(lines[-1])
    if not isinstance(payload, dict):
        raise TypeError(f"s3 driver output was not an object: {payload!r}")
    return proc.returncode, payload


def main() -> int:
    if os.environ.get("KELPIE_DEV_E2E") != "1":
        print(
            "KELPIE_DEV_E2E=1 is required for dev-stack end-to-end runs",
            file=sys.stderr,
        )
        return 2

    package_root = Path(__file__).resolve().parents[2]
    default_bin = package_root / "zig-out" / "bin"
    daemon_path = str(
        Path(sys.argv[1]) if len(sys.argv) >= 2 else default_bin / "kelpied"
    )
    ctl_path = str(
        Path(sys.argv[2]) if len(sys.argv) >= 3 else default_bin / "kelpictl"
    )
    s3_driver_path = str(
        Path(sys.argv[3]) if len(sys.argv) >= 4 else default_bin / "kelpie-s3-driver"
    )
    for label, path in (
        ("kelpied", daemon_path),
        ("kelpictl", ctl_path),
        ("kelpie-s3-driver", s3_driver_path),
    ):
        if not Path(path).is_file():
            print(f"{label} binary not found: {path}", file=sys.stderr)
            return 2

    api_url = os.environ.get("KELPIE_DEV_API_URL", DEFAULT_API_URL)
    ws_url = os.environ.get("KELPIE_DEV_WS_URL", DEFAULT_WS_URL)
    secret_file = Path(
        os.environ.get(
            "KELPIE_ATTEST_SECRET_FILE",
            str(DEFAULT_CONFIG_DIR / "app_attest.secret"),
        )
    )
    if not secret_file.is_file() or secret_file.stat().st_size == 0:
        print(f"missing dev attestation secret: {secret_file}", file=sys.stderr)
        return 1

    health_status, health_body = http_json("GET", api_url.rstrip("/") + "/healthz")
    if (
        health_status != 200
        or not isinstance(health_body, dict)
        or health_body.get("ok") is not True
    ):
        print(
            f"dev stack healthz check failed: {health_status} {health_body}",
            file=sys.stderr,
        )
        return 1

    fluxer_state = load_json_file(DEFAULT_CONFIG_DIR / "fluxer-dev.json")
    fluxer_api_base = str(
        os.environ.get(
            "FLUXER_API_BASE",
            fluxer_state.get("api_base", DEFAULT_FLUXER_API_BASE),
        )
    ).rstrip("/")
    guild_id = str(
        os.environ.get(
            "FLUXER_GUILD_ID",
            fluxer_state.get("guild_id", DEFAULT_GUILD_ID),
        )
    )
    bot_env = load_env_file(DEFAULT_CONFIG_DIR / "fluxer-bot.env")
    session_env = load_env_file(DEFAULT_CONFIG_DIR / "fluxer-session.env")
    bot_token = os.environ.get("FLUXER_BOT_TOKEN") or bot_env.get(
        "FLUXER_BOT_TOKEN", ""
    )
    session_token = os.environ.get("FLUXER_SESSION_TOKEN") or session_env.get(
        "FLUXER_SESSION_TOKEN", ""
    )

    state_override = os.environ.get("KELPIE_DEV_E2E_DIR")
    tempdir = None
    if state_override:
        root = Path(state_override)
        root.mkdir(parents=True, exist_ok=True)
    else:
        tempdir = tempfile.TemporaryDirectory(prefix="kelpie-dev-e2e-")
        root = Path(tempdir.name)
    state_dir = root / "state"
    state_dir.mkdir(mode=0o700, exist_ok=True)
    machine_id = secrets.token_hex(16)
    machine_id_path = root / "machine-id"
    machine_id_path.write_text(machine_id + "\n", encoding="ascii")
    machine_id_path.chmod(0o600)
    config_path = root / "kelpie.conf"
    config_path.write_text(
        f"api_base={api_url}\n"
        f"ws_url={ws_url}\n"
        f"attestation_secret_file={secret_file}\n"
        "log_level=info\n",
        encoding="utf-8",
    )
    config_path.chmod(0o600)
    bus_address = f"unix:path={root / 'system-bus'}"
    env = os.environ.copy()
    env["DBUS_SYSTEM_BUS_ADDRESS"] = bus_address
    log_path = root / "daemon.log"
    bus_proc: subprocess.Popen[str] | None = None
    daemon_proc: subprocess.Popen[str] | None = None
    log_handle = None
    chat_id: str | None = None
    chat_closed = False

    def log_text() -> str:
        try:
            return log_path.read_text(encoding="utf-8", errors="replace")
        except FileNotFoundError:
            return ""

    try:
        bus_proc = subprocess.Popen(
            ["dbus-daemon", "--session", "--nofork", f"--address={bus_address}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        wait_until(
            lambda: (
                subprocess.run(
                    ["busctl", f"--address={bus_address}", "list"],
                    capture_output=True,
                    timeout=2,
                    check=False,
                ).returncode
                == 0
            ),
            5,
            "private bus ready",
        )
        log_handle = log_path.open("w", encoding="utf-8")
        daemon_proc = subprocess.Popen(
            [
                daemon_path,
                "--config",
                str(config_path),
                "--state-dir",
                str(state_dir),
                "--machine-id-file",
                str(machine_id_path),
            ],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=log_handle,
            text=True,
        )

        final_status: dict[str, Any] = {}

        def online() -> bool:
            nonlocal final_status
            if daemon_proc is not None and daemon_proc.poll() is not None:
                raise AssertionError(
                    f"kelpied exited early rc={daemon_proc.returncode}: {log_text()[-1000:]}"
                )
            result = run_ctl(ctl_path, env, "status", "--json")
            if result.returncode != 0:
                return False
            parsed = json.loads(result.stdout)
            final_status = parsed
            state = parsed.get("state")
            if state in ("conflict", "revoked"):
                raise AssertionError(f"terminal daemon state: {parsed}")
            return state == "online"

        wait_until(online, 30, "dev daemon online")
        if not final_status.get("device_id"):
            raise AssertionError(f"status has no device_id: {final_status}")
        print(f"device {final_status['device_id']} online")

        subject = "[DEV] desktop client bring-up"
        opening_body = "Hello from the dev bring-up client"
        opened = ctl_json(
            ctl_path,
            env,
            "open",
            "--subject",
            subject,
            "--json",
            stdin=opening_body,
        )
        chat = opened.get("chat")
        message = opened.get("message")
        if not isinstance(chat, dict) or not isinstance(message, dict):
            raise TypeError(f"open result shape: {opened}")
        chat_id = str(chat.get("chat_id", ""))
        if CHAT_ID_RE.fullmatch(chat_id) is None:
            raise AssertionError(f"unexpected chat id: {chat_id}")
        short_code = str(chat.get("short_code", ""))
        if not short_code:
            raise AssertionError(f"missing short_code: {chat}")
        if chat.get("status") != "open":
            raise AssertionError(f"chat not open: {chat}")
        if message.get("body") != opening_body:
            raise AssertionError(f"opening message body mismatch: {message}")
        print(f"opened chat {chat_id} [{short_code}]")

        listed = ctl_json(ctl_path, env, "list", "--json")
        if not any(
            item.get("chat_id") == chat_id and item.get("status") == "open"
            for item in listed.get("chats", [])
        ):
            raise AssertionError(f"chat missing from list: {listed}")

        # Attachment lifecycle against the real presigned S3 endpoints: upload,
        # send, re-download, local validation, and never-uploaded rejection.
        attachment_data = b"desktop client dev e2e attachment probe\n"
        attachment_name = "dev-e2e-probe.txt"
        attachment_file = root / attachment_name
        attachment_file.write_bytes(attachment_data)
        created_attachment = require_ok(
            bus_call(
                bus_address,
                "CreateAttachment",
                "ssts",
                chat_id,
                attachment_name,
                str(len(attachment_data)),
                "text/plain",
            ),
            "CreateAttachment",
        )
        attachment_id = str(created_attachment.get("attachment_id", ""))
        if not attachment_id.startswith("att_"):
            raise AssertionError(f"CreateAttachment id: {created_attachment}")
        upload_url = str(created_attachment.get("upload_url", ""))
        if not upload_url.startswith("https://"):
            raise AssertionError(
                f"presigned upload URL is not HTTPS: {created_attachment}"
            )
        rc, upload_out = run_s3_driver(
            s3_driver_path,
            "upload",
            "--url",
            upload_url,
            "--file",
            str(attachment_file),
            "--content-type",
            "text/plain",
            "--size",
            str(len(attachment_data)),
        )
        if rc != 0 or upload_out.get("ok") is not True:
            raise AssertionError(f"attachment upload failed: {upload_out}")
        attachment_body = "attachment e2e message"
        sent_attachment = require_ok(
            bus_call(
                bus_address,
                "SendMessage",
                "ssas",
                chat_id,
                attachment_body,
                "1",
                attachment_id,
            ),
            "SendMessage with attachment",
        )
        attachment_cmid = str(sent_attachment["message"].get("client_msg_id", ""))
        wait_until(
            lambda: (
                ctl_json(ctl_path, env, "status", "--json").get("outbox")
                == {"pending": 0, "failed": 0}
            ),
            20,
            "attachment send outbox drained",
        )
        attachment_page = require_ok(
            bus_call(bus_address, "GetMessages", "ssu", chat_id, "", "100"),
            "GetMessages after attachment send",
        )
        attachment_messages = [
            item
            for item in attachment_page.get("messages", [])
            if isinstance(item, dict)
            and item.get("client_msg_id") == attachment_cmid
            and item.get("body") == attachment_body
        ]
        if len(attachment_messages) != 1:
            raise AssertionError(
                f"attachment message missing/duplicated: {attachment_page}"
            )
        sent_attachments = attachment_messages[0].get("attachments", [])
        if len(sent_attachments) != 1 or not isinstance(sent_attachments[0], dict):
            raise AssertionError(
                f"attachment metadata missing: {attachment_messages[0]}"
            )
        if sent_attachments[0].get("id") != attachment_id:
            raise AssertionError(f"attachment id mismatch: {sent_attachments[0]}")
        if sent_attachments[0].get("size_bytes") != len(attachment_data):
            raise AssertionError(f"attachment size mismatch: {sent_attachments[0]}")
        if sent_attachments[0].get("url") != "":
            raise AssertionError(
                f"own attachment URL must be stripped: {sent_attachments[0]}"
            )
        own_url = require_ok(
            bus_call(bus_address, "GetAttachmentUrl", "ss", chat_id, attachment_id),
            "GetAttachmentUrl",
        )
        download_url = str(own_url.get("url", ""))
        if not download_url.startswith("https://"):
            raise AssertionError(f"presigned download URL is not HTTPS: {own_url}")
        cache_root = root / "attachment-cache"
        rc, download_out = run_s3_driver(
            s3_driver_path,
            "download",
            "--url",
            download_url,
            "--cache-root",
            str(cache_root),
            "--attachment-id",
            attachment_id,
            "--name",
            attachment_name,
        )
        if rc != 0 or download_out.get("outcome") != "download_ok":
            raise AssertionError(f"attachment re-download failed: {download_out}")
        downloaded_path = Path(str(download_out.get("path", "")))
        if downloaded_path.read_bytes() != attachment_data:
            raise AssertionError("re-downloaded attachment bytes differ")
        print("attachment upload/send/re-download verified")

        oversize = bus_call(
            bus_address,
            "CreateAttachment",
            "ssts",
            chat_id,
            "oversize.txt",
            str(10 * 1024 * 1024 + 1),
            "text/plain",
        )
        if (
            oversize.get("ok") is not False
            or oversize.get("error", {}).get("code") != "ATTACHMENT_TOO_LARGE"
        ):
            raise AssertionError(f"oversize attachment accepted: {oversize}")
        bad_type = bus_call(
            bus_address, "CreateAttachment", "ssts", chat_id, "x.gif", "10", "image/gif"
        )
        if (
            bad_type.get("ok") is not False
            or bad_type.get("error", {}).get("code") != "INVALID_BODY"
        ):
            raise AssertionError(f"bad attachment type accepted: {bad_type}")

        ghost = require_ok(
            bus_call(
                bus_address,
                "CreateAttachment",
                "ssts",
                chat_id,
                "ghost.txt",
                "5",
                "text/plain",
            ),
            "CreateAttachment ghost",
        )
        ghost_id = str(ghost.get("attachment_id", ""))
        ghost_send = require_ok(
            bus_call(
                bus_address,
                "SendMessage",
                "ssas",
                chat_id,
                "ghost attachment",
                "1",
                ghost_id,
            ),
            "SendMessage ghost",
        )
        ghost_cmid = str(ghost_send["message"].get("client_msg_id", ""))
        wait_until(
            lambda: (
                ctl_json(ctl_path, env, "status", "--json")
                .get("outbox", {})
                .get("failed")
                == 1
            ),
            20,
            "never-uploaded attachment send fails",
        )
        ghost_page = require_ok(
            bus_call(bus_address, "GetMessages", "ssu", chat_id, "", "100"),
            "GetMessages after ghost send",
        )
        ghost_rows = [
            item
            for item in ghost_page.get("messages", [])
            if isinstance(item, dict) and item.get("client_msg_id") == ghost_cmid
        ]
        if len(ghost_rows) != 1 or ghost_rows[0].get("state") != "failed":
            raise AssertionError(f"ghost attachment row not failed: {ghost_rows}")
        if ghost_rows[0].get("error", {}).get("code") != "INVALID_BODY":
            raise AssertionError(f"ghost attachment error code: {ghost_rows[0]}")
        require_ok(
            bus_call(
                bus_address,
                "DiscardOutboxItem",
                "ss",
                chat_id,
                ghost_cmid,
            ),
            "DiscardOutboxItem ghost",
        )
        wait_until(
            lambda: (
                ctl_json(ctl_path, env, "status", "--json").get("outbox")
                == {"pending": 0, "failed": 0}
            ),
            20,
            "failed attachment outbox discarded",
        )
        print("attachment validation and incomplete-upload rejection verified")

        if not bot_token:
            raise AssertionError(
                "FLUXER_BOT_TOKEN not found; expected ~/.config/kelpie/fluxer-bot.env"
            )
        thread_id = ""
        marker = f"[{short_code}]"

        def find_thread() -> bool:
            nonlocal thread_id
            status, payload = http_json(
                "GET",
                f"{fluxer_api_base}/v1/guilds/{guild_id}/threads/active",
                headers={"Authorization": f"Bot {bot_token}"},
            )
            if status != 200 or not isinstance(payload, dict):
                return False
            for thread in payload.get("threads", []):
                if not isinstance(thread, dict):
                    continue
                name = str(thread.get("name", ""))
                if marker in name and subject in name:
                    thread_id = str(thread.get("id", ""))
                    return bool(thread_id)
            return False

        wait_until(find_thread, 20, "Fluxer thread appears")
        print(f"thread {thread_id}")

        staff_body = "Staff reply from kelpictl dev e2e"
        if session_token:
            status, payload = http_json(
                "POST",
                f"{fluxer_api_base}/v1/channels/{thread_id}/messages",
                headers={
                    "Authorization": session_token,
                    "X-Fluxer-Features": "channel_threads",
                },
                body={"content": staff_body},
            )
            if status not in (200, 201):
                raise AssertionError(f"posting staff reply failed: {status} {payload}")
            print("posted staff reply")
        else:
            print(
                f"no dev session token; reply manually in the Fluxer thread {marker}",
                file=sys.stderr,
            )

        wait_until(
            lambda: "event=message.received" in log_text(),
            20,
            "live message.new push",
        )
        print("received live message.new push")

        synced = require_ok(
            bus_call(bus_address, "SyncChat", "s", chat_id),
            "SyncChat",
        )
        if synced.get("chat", {}).get("chat_id") != chat_id:
            raise AssertionError(f"SyncChat result mismatch: {synced}")
        page = require_ok(
            bus_call(bus_address, "GetMessages", "ssu", chat_id, "", "100"),
            "GetMessages",
        )
        messages = page.get("messages", [])
        if not isinstance(messages, list):
            raise TypeError(f"GetMessages shape: {page}")
        if not any(
            item.get("direction") == "staff"
            and item.get("body") == staff_body
            and item.get("state") == "sent"
            for item in messages
            if isinstance(item, dict)
        ):
            raise AssertionError(f"staff reply missing from cache: {messages}")
        if not any(
            item.get("direction") == "user" and item.get("body") == opening_body
            for item in messages
            if isinstance(item, dict)
        ):
            raise AssertionError(f"opening message missing from cache: {messages}")
        print("staff reply cached")

        closed = ctl_json(ctl_path, env, "close", chat_id, "--json")
        closed_chat = closed.get("chat")
        if not isinstance(closed_chat, dict) or closed_chat.get("status") != "closed":
            raise AssertionError(f"close result mismatch: {closed}")
        chat_closed = True
        print("closed chat")

        wait_until(
            lambda: "event=chat.closed" in log_text(),
            20,
            "chat.closed push",
        )
        print("received chat.closed push")

        def outbox_empty() -> bool:
            status_payload = ctl_json(ctl_path, env, "status", "--json")
            outbox = status_payload.get("outbox", {})
            return outbox.get("pending") == 0 and outbox.get("failed") == 0

        wait_until(outbox_empty, 20, "close outbox drained")

        listed_after = ctl_json(ctl_path, env, "list", "--json")
        if not any(
            item.get("chat_id") == chat_id and item.get("status") == "closed"
            for item in listed_after.get("chats", [])
        ):
            raise AssertionError(f"closed chat not in list: {listed_after}")
        page_after = require_ok(
            bus_call(bus_address, "GetMessages", "ssu", chat_id, "", "100"),
            "GetMessages after close",
        )
        if not page_after.get("messages"):
            raise AssertionError("closed chat history is not readable")

        if bot_token:

            def thread_locked() -> bool:
                status, payload = http_json(
                    "GET",
                    f"{fluxer_api_base}/v1/channels/{thread_id}",
                    headers={"Authorization": f"Bot {bot_token}"},
                )
                if status != 200 or not isinstance(payload, dict):
                    return False
                metadata = payload.get("thread_metadata")
                if isinstance(metadata, dict):
                    return bool(metadata.get("archived") or metadata.get("locked"))
                return bool(payload.get("archived") or payload.get("locked"))

            wait_until(thread_locked, 15, "Fluxer thread archived/locked")
            print("thread archived/locked")

        if daemon_proc.poll() is None:
            daemon_proc.send_signal(signal.SIGTERM)
            try:
                daemon_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon_proc.kill()
                daemon_proc.wait(timeout=3)
        logs = log_text()
        if daemon_proc.returncode != 0:
            raise AssertionError(
                f"daemon exit code {daemon_proc.returncode}: {logs[-1000:]}"
            )
        for marker_line in (
            "event=daemon.ready",
            "event=registration.ok",
            "event=connection.online",
            "event=message.received",
            "event=chat.closed",
            "event=daemon.stopped",
        ):
            if marker_line not in logs:
                raise AssertionError(f"missing daemon log {marker_line}: {logs}")
        if "GLib-CRITICAL" in logs:
            raise AssertionError(f"daemon shutdown warnings: {logs}")
        for forbidden in (
            opening_body,
            staff_body,
            attachment_body,
            "X-Signature",
            "X-Amz-Signature",
            "PRIVATE KEY",
            "app_attest.secret",
        ):
            if forbidden in logs:
                raise AssertionError(f"logs contain sensitive text {forbidden!r}")
        if "attestation_secret_file" in logs:
            raise AssertionError("logs leak the configured secret path")
        print("e2e passed")
        return 0
    finally:
        if (
            chat_id is not None
            and not chat_closed
            and daemon_proc is not None
            and daemon_proc.poll() is None
        ):
            run_ctl(ctl_path, env, "close", chat_id, timeout=15)
        if daemon_proc is not None and daemon_proc.poll() is None:
            daemon_proc.send_signal(signal.SIGTERM)
            try:
                daemon_proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                daemon_proc.kill()
                daemon_proc.wait(timeout=3)
        if log_handle is not None:
            log_handle.close()
        if bus_proc is not None and bus_proc.poll() is None:
            bus_proc.terminate()
            try:
                bus_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                bus_proc.kill()
                bus_proc.wait(timeout=3)
        if tempdir is not None:
            tempdir.cleanup()


if __name__ == "__main__":
    sys.exit(main())
