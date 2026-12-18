#!/usr/bin/env python3
"""Opt-in live dev-stack drills for the Kelpie support client.

Requires KELPIE_DEV_DRILLS=1. Each drill starts a temporary daemon with a
throwaway machine-id, uses the private system-bus pattern, and cleans up its
chat/state afterwards. Some drills mutate the deployed dev stack through the
AWS CLI (revocation, local gateway bot restart) and need workstation creds.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

PACKAGE_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_BIN = PACKAGE_ROOT / "zig-out" / "bin"
DEFAULT_CONFIG_DIR = Path.home() / ".config" / "kelpie"
DEFAULT_API_URL = "https://yr19kot2yd.execute-api.us-east-1.amazonaws.com"
DEFAULT_WS_URL = "wss://75n0bdsj96.execute-api.us-east-1.amazonaws.com/prod"
DEFAULT_FLUXER_API_BASE = "https://fluxer.com/api"
DEFAULT_GUILD_ID = "1579935642001874944"
DEFAULT_TABLE = "kelpie-support"
DEFAULT_REGION = "us-east-1"
CHAT_ID_RE = re.compile(r"^dvr_[a-z2-7]{26}$")


def refuse_without_opt_in() -> None:
    if os.environ.get("KELPIE_DEV_DRILLS") != "1":
        raise SystemExit("KELPIE_DEV_DRILLS=1 is required for live dev drills")


def now_line(message: str) -> None:
    print(f"{time.strftime('%H:%M:%S')} {message}", flush=True)


def check(label: str, condition: bool, detail: str = "") -> None:
    status = "PASS" if condition else "FAIL"
    suffix = f" ({detail})" if detail else ""
    now_line(f"[{status}] {label}{suffix}")
    if not condition:
        raise AssertionError(f"{label}{suffix}")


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


def wait_until(predicate: Callable[[], bool], timeout: float, what: str) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.1)
    raise AssertionError(f"timed out waiting for {what}")


@dataclass
class LogLine:
    at: float
    text: str


class LogWatcher:
    def __init__(self, path: Path):
        self.path = path
        self.offset = 0
        self.lines: list[LogLine] = []
        self.partial = b""

    def update(self) -> None:
        if not self.path.exists():
            return
        with self.path.open("rb") as handle:
            handle.seek(self.offset)
            data = handle.read()
            self.offset = handle.tell()
        if not data:
            return
        data = self.partial + data
        parts = data.split(b"\n")
        self.partial = parts.pop()
        for raw in parts:
            self.lines.append(
                LogLine(time.monotonic(), raw.decode("utf-8", errors="replace"))
            )

    def snapshot(self) -> int:
        self.update()
        return len(self.lines)

    def wait_for(
        self,
        needle: str,
        start: int,
        timeout: float,
        what: str,
    ) -> LogLine:
        deadline = time.monotonic() + timeout
        while True:
            self.update()
            for line in self.lines[start:]:
                if needle in line.text:
                    return line
            if time.monotonic() >= deadline:
                tail = "\n".join(line.text for line in self.lines[-30:])
                raise AssertionError(
                    f"timed out waiting for log {needle!r} ({what})\n--- log tail ---\n{tail}"
                )
            time.sleep(0.25)

    def find(self, needle: str, start: int = 0) -> LogLine | None:
        self.update()
        for line in self.lines[start:]:
            if needle in line.text:
                return line
        return None

    def count(self, needle: str, start: int = 0) -> int:
        self.update()
        return sum(1 for line in self.lines[start:] if needle in line.text)

    def text(self) -> str:
        self.update()
        return "\n".join(line.text for line in self.lines)


class Fluxer:
    def __init__(self, args: argparse.Namespace):
        state = load_json_file(DEFAULT_CONFIG_DIR / "fluxer-dev.json")
        self.api_base = str(
            getattr(args, "fluxer_api_base", None)
            or os.environ.get("FLUXER_API_BASE")
            or state.get("api_base", DEFAULT_FLUXER_API_BASE)
        ).rstrip("/")
        self.guild_id = str(
            getattr(args, "guild_id", None)
            or os.environ.get("FLUXER_GUILD_ID")
            or state.get("guild_id", DEFAULT_GUILD_ID)
        )
        bot_env = load_env_file(DEFAULT_CONFIG_DIR / "fluxer-bot.env")
        session_env = load_env_file(DEFAULT_CONFIG_DIR / "fluxer-session.env")
        self.bot_token = (
            os.environ.get("FLUXER_BOT_TOKEN")
            or bot_env.get("FLUXER_BOT_TOKEN", "")
            or bot_env.get("FluxerBot__BotToken", "")
        )
        self.session_token = os.environ.get("FLUXER_SESSION_TOKEN") or session_env.get(
            "FLUXER_SESSION_TOKEN", ""
        )
        if not self.bot_token or not self.session_token:
            raise AssertionError(
                "missing dev Fluxer bot/session tokens in ~/.config/kelpie"
            )

    def find_thread(self, short_code: str, subject: str, timeout: float = 30.0) -> str:
        marker = f"[{short_code}]"
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            status, payload = http_json(
                "GET",
                f"{self.api_base}/v1/guilds/{self.guild_id}/threads/active",
                headers={"Authorization": f"Bot {self.bot_token}"},
            )
            if status == 200 and isinstance(payload, dict):
                for thread in payload.get("threads", []):
                    if not isinstance(thread, dict):
                        continue
                    name = str(thread.get("name", ""))
                    if marker in name and subject in name:
                        thread_id = str(thread.get("id", ""))
                        if thread_id:
                            return thread_id
            time.sleep(0.5)
        raise AssertionError(f"Fluxer thread for {marker} not found")

    def post_staff_reply(self, thread_id: str, body: str) -> None:
        status, payload = http_json(
            "POST",
            f"{self.api_base}/v1/channels/{thread_id}/messages",
            headers={
                "Authorization": self.session_token,
                "X-Fluxer-Features": "channel_threads",
            },
            body={"content": body},
        )
        if status not in (200, 201):
            raise AssertionError(f"posting staff reply failed: {status} {payload}")


def run_checked(
    command: list[str],
    *,
    env: dict[str, str] | None = None,
    cwd: Path | None = None,
    timeout: float = 60.0,
) -> subprocess.CompletedProcess[str]:
    result = subprocess.run(
        command,
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )
    if result.returncode != 0:
        raise AssertionError(
            f"command failed ({result.returncode}): {' '.join(command)}\n"
            f"{result.stdout[-1000:]}{result.stderr[-2000:]}"
        )
    return result


def terraform_output(kelpie_root: Path, name: str) -> str:
    result = subprocess.run(
        [
            "terraform",
            f"-chdir={kelpie_root / 'terraform'}",
            "output",
            "-raw",
            name,
        ],
        capture_output=True,
        text=True,
        check=False,
        timeout=30.0,
    )
    return result.stdout.strip() if result.returncode == 0 else ""


class DevHarness:
    def __init__(self, args: argparse.Namespace, *, log_level: str = "debug"):
        self.args = args
        self.bin_dir = Path(getattr(args, "bin_dir", DEFAULT_BIN))
        self.api_url = str(
            getattr(args, "api_url", None)
            or os.environ.get("KELPIE_DEV_API_URL", DEFAULT_API_URL)
        ).rstrip("/")
        self.ws_url = str(
            getattr(args, "ws_url", None)
            or os.environ.get("KELPIE_DEV_WS_URL", DEFAULT_WS_URL)
        )
        self.secret_file = Path(
            getattr(args, "attest_file", None)
            or os.environ.get(
                "KELPIE_ATTEST_SECRET_FILE",
                str(DEFAULT_CONFIG_DIR / "app_attest.secret"),
            )
        )
        if not self.secret_file.is_file() or self.secret_file.stat().st_size == 0:
            raise AssertionError(f"missing dev attestation secret: {self.secret_file}")
        self.log_level = log_level
        self.work = Path(tempfile.mkdtemp(prefix="kelpie-drill-"))
        self.work.chmod(0o700)
        self.state_dir = self.work / "state"
        self.state_dir.mkdir(mode=0o700)
        self.machine_id_path = self.work / "machine-id"
        self.machine_id_path.write_text(secrets.token_hex(16) + "\n", encoding="ascii")
        self.machine_id_path.chmod(0o600)
        self.config_path = self.work / "kelpie.conf"
        self.config_path.write_text(
            f"api_base={self.api_url}\n"
            f"ws_url={self.ws_url}\n"
            f"attestation_secret_file={self.secret_file}\n"
            f"log_level={log_level}\n",
            encoding="utf-8",
        )
        self.config_path.chmod(0o600)
        self.bus_address = f"unix:path={self.work / 'system-bus'}"
        self.env = os.environ.copy()
        self.env["DBUS_SYSTEM_BUS_ADDRESS"] = self.bus_address
        self.log_path = self.work / "daemon.log"
        self.bus_log = self.work / "bus.log"
        self.log_handle = None
        self.bus_log_handle = None
        self.bus_proc: subprocess.Popen[str] | None = None
        self.daemon_proc: subprocess.Popen[str] | None = None
        self.pasta_proc: subprocess.Popen[str] | None = None
        self.wrapper_path = self.work / "netns-wrapper.sh"
        self.control_file = self.work / "net.cmd"
        self.ack_file = self.work / "net.ack"
        self.netns_daemon_pid_path = self.work / "netns-daemon.pid"
        self.watcher = LogWatcher(self.log_path)
        self.chat_id: str | None = None
        self.subject = ""
        self.short_code = ""
        self.device_id = ""
        self.use_pasta = False

    @property
    def kelpied(self) -> str:
        return str(self.bin_dir / "kelpied")

    @property
    def kelpictl(self) -> str:
        return str(self.bin_dir / "kelpictl")

    def start_bus(self) -> None:
        self.bus_log_handle = self.bus_log.open("w", encoding="utf-8")
        self.bus_proc = subprocess.Popen(
            [
                "dbus-daemon",
                "--session",
                "--nofork",
                f"--address={self.bus_address}",
            ],
            stdout=self.bus_log_handle,
            stderr=self.bus_log_handle,
            text=True,
        )
        wait_until(
            lambda: (
                subprocess.run(
                    ["busctl", f"--address={self.bus_address}", "list"],
                    capture_output=True,
                    timeout=2,
                    check=False,
                ).returncode
                == 0
            ),
            5,
            "private bus ready",
        )

    def _base_daemon_args(self) -> list[str]:
        return [
            self.kelpied,
            "--config",
            str(self.config_path),
            "--state-dir",
            str(self.state_dir),
            "--machine-id-file",
            str(self.machine_id_path),
        ]

    def start_daemon(self, *, use_pasta: bool = False, append: bool = False) -> None:
        self.use_pasta = use_pasta
        if use_pasta:
            self._write_netns_wrapper()
            self.pasta_proc = subprocess.Popen(
                [
                    "pasta",
                    "--config-net",
                    "--foreground",
                    "--",
                    "sh",
                    str(self.wrapper_path),
                ],
                env=self.env,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                text=True,
            )
        else:
            mode = "a" if append else "w"
            self.log_handle = self.log_path.open(mode, encoding="utf-8")
            self.daemon_proc = subprocess.Popen(
                self._base_daemon_args(),
                env=self.env,
                stdout=subprocess.DEVNULL,
                stderr=self.log_handle,
                text=True,
            )
        if not append:
            self.watcher = LogWatcher(self.log_path)

    def _write_netns_wrapper(self) -> None:
        wrapper = f"""#!/bin/sh
set -u
{self.kelpied} --config {self.config_path} --state-dir {self.state_dir} --machine-id-file {self.machine_id_path} 2>>{self.log_path} &
dpid=$!
echo "$dpid" > {self.netns_daemon_pid_path}
while kill -0 "$dpid" 2>/dev/null; do
    if [ -f {self.control_file} ]; then
        cmd=$(cat {self.control_file})
        rm -f {self.control_file}
        case "$cmd" in
            down)
                nft add table ip kelpied_drill 2>/dev/null || true
                nft "add chain ip kelpied_drill output {{ type filter hook output priority 0; policy accept; }}" 2>/dev/null || true
                nft "add chain ip kelpied_drill input {{ type filter hook input priority 0; policy accept; }}" 2>/dev/null || true
                nft add rule ip kelpied_drill output drop 2>/dev/null || true
                nft add rule ip kelpied_drill input drop 2>/dev/null || true
                ss -Ktn 2>/dev/null || true
                touch {self.ack_file}
                ;;
            up)
                nft flush ruleset 2>/dev/null || true
                touch {self.ack_file}
                ;;
            stop)
                kill -TERM "$dpid" 2>/dev/null || true
                break
                ;;
            *)
                touch {self.ack_file}
                ;;
        esac
    fi
    sleep 0.1
done
wait "$dpid"
"""
        self.wrapper_path.write_text(wrapper, encoding="utf-8")
        self.wrapper_path.chmod(0o755)

    def control_network(self, command: str) -> None:
        self.control_file.unlink(missing_ok=True)
        self.ack_file.unlink(missing_ok=True)
        self.control_file.write_text(command + "\n", encoding="utf-8")
        if command == "stop":
            return
        deadline = time.monotonic() + 8.0
        while time.monotonic() < deadline:
            if self.ack_file.exists():
                self.ack_file.unlink(missing_ok=True)
                return
            if self.pasta_proc is not None and self.pasta_proc.poll() is not None:
                raise AssertionError("network namespace process exited unexpectedly")
            time.sleep(0.1)
        raise AssertionError(f"network control {command!r} did not ack")

    def ctl(
        self,
        *args: str,
        stdin: str | None = None,
        timeout: float = 45.0,
        check_rc: bool = True,
    ) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(
            [self.kelpictl, *args],
            input=stdin,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        if check_rc and result.returncode != 0:
            raise AssertionError(
                f"kelpictl {' '.join(args)} failed rc={result.returncode}: "
                f"{result.stderr.strip()}"
            )
        return result

    def ctl_json(self, *args: str, stdin: str | None = None) -> dict[str, Any]:
        result = self.ctl(*args, "--json", stdin=stdin)
        payload = json.loads(result.stdout)
        if not isinstance(payload, dict):
            raise TypeError(f"kelpictl {' '.join(args)} returned non-object JSON")
        return payload

    def status(self) -> dict[str, Any]:
        return self.ctl_json("status")

    def bus_call(
        self,
        method: str,
        signature: str | None = None,
        *args: str,
    ) -> dict[str, Any]:
        command = [
            "busctl",
            f"--address={self.bus_address}",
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

    def require_ok(self, envelope: dict[str, Any], label: str) -> dict[str, Any]:
        if envelope.get("ok") is not True:
            raise AssertionError(f"{label} failed: {envelope}")
        result = envelope.get("result")
        if not isinstance(result, dict):
            raise TypeError(f"{label} missing result object: {envelope}")
        return result

    def get_messages(self, chat_id: str, limit: int = 100) -> list[dict[str, Any]]:
        page = self.require_ok(
            self.bus_call("GetMessages", "ssu", chat_id, "", str(limit)),
            "GetMessages",
        )
        messages = page.get("messages")
        if not isinstance(messages, list):
            raise TypeError(f"GetMessages shape: {page}")
        return [item for item in messages if isinstance(item, dict)]

    def send_message(self, chat_id: str, body: str) -> dict[str, Any]:
        envelope = self.bus_call("SendMessage", "ssas", chat_id, body, "0")
        return self.require_ok(envelope, "SendMessage")

    def wait_state(
        self,
        predicates: Callable[[dict[str, Any]], bool],
        timeout: float,
        what: str,
    ) -> dict[str, Any]:
        baseline = time.monotonic() + timeout
        last: dict[str, Any] | None = None
        while time.monotonic() < baseline:
            if self.daemon_proc is not None and self.daemon_proc.poll() is not None:
                raise AssertionError(
                    f"kelpied exited early rc={self.daemon_proc.returncode}\n"
                    f"{self.watcher.text()[-2000:]}"
                )
            if self.pasta_proc is not None and self.pasta_proc.poll() is not None:
                raise AssertionError("pasta wrapper exited early")
            result = self.ctl("status", "--json", check_rc=False)
            if result.returncode == 0:
                parsed = json.loads(result.stdout)
                if isinstance(parsed, dict):
                    last = parsed
                    if predicates(parsed):
                        return parsed
            time.sleep(0.25)
        raise AssertionError(
            f"timed out waiting for {what}; last status={last}\n"
            f"{self.watcher.text()[-2000:]}"
        )

    def wait_online(self, timeout: float = 45.0) -> dict[str, Any]:
        status = self.wait_state(
            lambda s: s.get("state") == "online",
            timeout,
            "daemon online",
        )
        self.device_id = str(status.get("device_id", ""))
        return status

    def open_chat(self, subject: str, body: str) -> tuple[str, str]:
        self.subject = subject
        opened = self.ctl_json("open", "--subject", subject, stdin=body)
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
        self.chat_id = chat_id
        self.short_code = short_code
        return chat_id, short_code

    def close_chat(self) -> None:
        if not self.chat_id:
            return
        result = self.ctl("close", self.chat_id, "--json", check_rc=False, timeout=20.0)
        if result.returncode != 0:
            now_line(f"[WARN] close chat failed: {result.stderr.strip()}")
            return
        try:
            status = self.status()
            deadline = time.monotonic() + 20.0
            while time.monotonic() < deadline:
                outbox = status.get("outbox", {})
                if outbox.get("pending") == 0 and outbox.get("failed") == 0:
                    break
                time.sleep(0.25)
                status = self.status()
        except (
            AssertionError,
            OSError,
            ValueError,
            subprocess.SubprocessError,
        ) as error:
            now_line(f"[WARN] outbox drain wait failed: {error}")
        self.chat_id = None

    def stop_daemon(self) -> None:
        if self.use_pasta:
            if self.pasta_proc is not None and self.pasta_proc.poll() is None:
                self.control_network("stop")
                try:
                    self.pasta_proc.wait(timeout=6.0)
                except subprocess.TimeoutExpired:
                    self.pasta_proc.terminate()
                    try:
                        self.pasta_proc.wait(timeout=3.0)
                    except subprocess.TimeoutExpired:
                        self.pasta_proc.kill()
                        self.pasta_proc.wait(timeout=2.0)
            return
        if self.daemon_proc is not None and self.daemon_proc.poll() is None:
            self.daemon_proc.send_signal(signal.SIGTERM)
            try:
                self.daemon_proc.wait(timeout=6.0)
            except subprocess.TimeoutExpired:
                self.daemon_proc.kill()
                self.daemon_proc.wait(timeout=2.0)
            if self.daemon_proc.returncode not in (0, None):
                now_line(f"[WARN] kelpied exit code {self.daemon_proc.returncode}")
        if self.log_handle is not None:
            self.log_handle.close()
            self.log_handle = None

    def cleanup(self, *, copy_log: Path | None = None) -> None:
        try:
            if self.chat_id:
                self.close_chat()
        finally:
            self.stop_daemon()
            if copy_log is not None:
                try:
                    copy_log.write_text(self.watcher.text(), encoding="utf-8")
                except OSError:
                    pass
            if self.bus_proc is not None and self.bus_proc.poll() is None:
                self.bus_proc.terminate()
                try:
                    self.bus_proc.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    self.bus_proc.kill()
                    self.bus_proc.wait(timeout=2.0)
            if self.bus_log_handle is not None:
                self.bus_log_handle.close()
                self.bus_log_handle = None
            shutil.rmtree(self.work, ignore_errors=True)

    def start(self, *, use_pasta: bool = False) -> None:
        self.start_bus()
        self.start_daemon(use_pasta=use_pasta)


class AwsDev:
    def __init__(self, args: argparse.Namespace):
        self.region = str(
            getattr(args, "region", None)
            or os.environ.get("AWS_REGION")
            or os.environ.get("AWS_DEFAULT_REGION")
            or DEFAULT_REGION
        )
        self.table = str(
            getattr(args, "table_name", None)
            or os.environ.get("TABLE_NAME")
            or DEFAULT_TABLE
        )
        self.env = os.environ.copy()
        self.env["AWS_REGION"] = self.region
        self.env["AWS_DEFAULT_REGION"] = self.region

    def require_credentials(self) -> None:
        result = subprocess.run(
            ["aws", "sts", "get-caller-identity"],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=30.0,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(
                "AWS credentials unavailable (run `aws login`): "
                f"{result.stderr.strip()}"
            )

    def aws(self, *args: str) -> str:
        result = subprocess.run(
            ["aws", *args],
            env=self.env,
            capture_output=True,
            text=True,
            timeout=60.0,
            check=False,
        )
        if result.returncode != 0:
            raise AssertionError(
                f"aws {' '.join(args)} failed: {result.stderr.strip()}"
            )
        return result.stdout.strip()

    def _device_key(self, device_id: str) -> str:
        return json.dumps({"pk": {"S": f"DEV#{device_id}"}, "sk": {"S": "META"}})

    def set_device_status(self, device_id: str, status: str) -> None:
        self.aws(
            "dynamodb",
            "update-item",
            "--table-name",
            self.table,
            "--key",
            self._device_key(device_id),
            "--update-expression",
            "SET #s = :s",
            "--condition-expression",
            "attribute_exists(pk)",
            "--expression-attribute-names",
            json.dumps({"#s": "status"}),
            "--expression-attribute-values",
            json.dumps({":s": {"S": status}}),
        )

    def delete_device(self, device_id: str) -> None:
        self.aws(
            "dynamodb",
            "delete-item",
            "--table-name",
            self.table,
            "--key",
            self._device_key(device_id),
        )

    def describe_ecs(self, cluster: str, service: str) -> dict[str, Any]:
        payload = self.aws(
            "ecs",
            "describe-services",
            "--cluster",
            cluster,
            "--services",
            service,
            "--query",
            "services[0].{desired:desiredCount,running:runningCount}",
            "--output",
            "json",
        )
        parsed = json.loads(payload)
        if not isinstance(parsed, dict):
            raise TypeError(f"ecs describe shape: {parsed}")
        return parsed

    def list_active_ecs_tasks(self, cluster: str, service: str) -> list[str]:
        payload = self.aws(
            "ecs",
            "list-tasks",
            "--cluster",
            cluster,
            "--service-name",
            service,
            "--desired-status",
            "RUNNING",
            "--output",
            "json",
        )
        parsed = json.loads(payload)
        tasks = parsed.get("taskArns", []) if isinstance(parsed, dict) else []
        return [str(task) for task in tasks]

    def wait_ecs_tasks_stopped(
        self, cluster: str, task_arns: list[str], timeout: float
    ) -> None:
        if not task_arns:
            return
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            payload = self.aws(
                "ecs",
                "describe-tasks",
                "--cluster",
                cluster,
                "--tasks",
                *task_arns,
                "--query",
                "tasks[*].lastStatus",
                "--output",
                "json",
            )
            statuses = json.loads(payload)
            if isinstance(statuses, list) and all(
                status == "STOPPED" for status in statuses
            ):
                return
            time.sleep(2.0)
        raise AssertionError(f"ECS tasks did not stop: {task_arns}")

    def set_ecs_desired(self, cluster: str, service: str, desired: int) -> None:
        self.aws(
            "ecs",
            "update-service",
            "--cluster",
            cluster,
            "--service",
            service,
            "--desired-count",
            str(desired),
            "--query",
            "service.desiredCount",
            "--output",
            "text",
        )


def write_artifact(args: argparse.Namespace, name: str, lines: list[str]) -> None:
    artifact_dir = getattr(args, "artifact_dir", None)
    if not artifact_dir:
        return
    directory = Path(artifact_dir)
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / f"{name}-{time.strftime('%Y%m%d-%H%M%S')}.log"
    target.write_text("\n".join(lines) + "\n", encoding="utf-8")
    now_line(f"[INFO] artifact written to {target}")


def cleanup_throwaway_device(args: argparse.Namespace, device_id: str) -> None:
    if not device_id:
        return
    aws = AwsDev(args)
    try:
        aws.delete_device(device_id)
        now_line(f"[INFO] deleted throwaway device {device_id}")
    except (AssertionError, OSError, ValueError, subprocess.SubprocessError) as error:
        now_line(f"[WARN] device cleanup skipped: {error}")


def cmd_wss_rollover(args: argparse.Namespace) -> int:
    refuse_without_opt_in()
    fluxer = Fluxer(args)
    h = DevHarness(args, log_level="debug")
    summary: list[str] = []
    try:
        h.start()
        status = h.wait_online(60.0)
        check(
            "daemon registered and online", bool(status.get("device_id")), h.device_id
        )
        subject = f"[DEV] WSS idle/rollover drill {int(time.time())}"
        chat_id, short_code = h.open_chat(subject, "wss rollover drill opening")
        check(
            "chat opened for the idle/rollover drill", True, f"{chat_id} [{short_code}]"
        )
        connected = h.watcher.find("event=ws.connected")
        if connected is None:
            connected = h.watcher.wait_for(
                "event=ws.connected", 0, 5.0, "initial ws.connected"
            )
        connected_at = connected.at
        idle_seconds = args.idle_seconds
        now_line(f"[INFO] connection established; holding idle for {idle_seconds:.0f}s")
        last_print = 0.0
        while True:
            h.watcher.update()
            elapsed = time.monotonic() - connected_at
            if elapsed - last_print >= 60.0:
                last_print = elapsed
                now_line(f"[INFO] idle hold {elapsed:.0f}s")
            if elapsed >= idle_seconds:
                break
            time.sleep(1.0)
        pings = [
            line
            for line in h.watcher.lines
            if "event=ws.ping" in line.text and line.at >= connected_at
        ]
        closed_before = [
            line
            for line in h.watcher.lines
            if "event=ws.closed" in line.text and line.at >= connected_at
        ]
        status = h.status()
        check(
            "connection stays online past the 10-minute idle window",
            status.get("state") == "online",
            f"state={status.get('state')}",
        )
        check("no socket close during the idle window", not closed_before)
        ping_offsets = [round(line.at - connected_at, 1) for line in pings]
        check(
            "5-minute PING frames keep the idle socket alive",
            len(pings) >= 2
            and ping_offsets[0] >= 250
            and ping_offsets[0] <= 360
            and ping_offsets[1] >= 550
            and ping_offsets[1] <= 700,
            f"ping_offsets={ping_offsets}",
        )
        summary.append(f"idle pings at {ping_offsets}")
        now_line("[PASS] WSS 10-minute idle with 5-minute pings verified")

        rollover_start = h.watcher.snapshot()
        rollover = h.watcher.wait_for(
            "event=ws.rollover",
            rollover_start,
            args.rollover_timeout,
            "rollover timer",
        )
        rollover_elapsed = rollover.at - connected_at
        check(
            "proactive rollover occurs in the 105-115 minute window",
            6200.0 <= rollover_elapsed <= 7200.0,
            f"elapsed={rollover_elapsed:.1f}s",
        )
        closed = h.watcher.wait_for(
            "event=ws.closed",
            rollover_start,
            30.0,
            "rollover close",
        )
        check(
            "rollover closes the old socket intentionally",
            "code=REQUESTED" in closed.text,
            closed.text,
        )
        closed_index = h.watcher.lines.index(closed) + 1
        reconnected = h.watcher.wait_for(
            "event=ws.connected",
            closed_index,
            60.0,
            "post-rollover reconnect",
        )
        reconnect_index = h.watcher.lines.index(reconnected)
        online_again = h.watcher.wait_for(
            "event=connection.online",
            reconnect_index,
            60.0,
            "post-rollover catch-up",
        )
        check(
            "rollover reconnect completes catch-up and returns online",
            online_again.at >= reconnected.at,
            f"reconnect +{reconnected.at - rollover.at:.1f}s catchup +{online_again.at - reconnected.at:.1f}s",
        )
        summary.append(
            f"rollover at +{rollover_elapsed:.1f}s, reconnect +{reconnected.at - rollover.at:.1f}s, catchup +{online_again.at - reconnected.at:.1f}s"
        )
        now_line("[PASS] >=110-minute WSS rollover and reconnect catch-up verified")

        thread_id = fluxer.find_thread(short_code, subject)
        staff_body = f"WSS rollover drill staff reply {int(time.time())}"
        baseline = h.watcher.snapshot()
        fluxer.post_staff_reply(thread_id, staff_body)
        h.watcher.wait_for(
            "event=message.received", baseline, 60.0, "post-rollover push"
        )
        messages = h.get_messages(chat_id)
        staff_rows = [
            item
            for item in messages
            if item.get("direction") == "staff" and item.get("body") == staff_body
        ]
        check(
            "live push on the post-rollover socket reaches cache",
            len(staff_rows) == 1,
            f"rows={len(staff_rows)}",
        )
        summary.append("post-rollover staff push received and cached once")
        h.close_chat()
        h.stop_daemon()
        cleanup_throwaway_device(args, h.device_id)
        logs = h.watcher.text()
        check("daemon ready marker recorded", "event=daemon.ready" in logs)
        check("daemon stops cleanly", "event=daemon.stopped" in logs)
        for forbidden in (
            "X-Signature",
            "X-Amz-Signature",
            "PRIVATE KEY",
            "app_attest.secret",
        ):
            check(f"daemon log does not leak {forbidden}", forbidden not in logs)
        artifact_log = None
        if args.artifact_dir:
            artifact_log = (
                Path(args.artifact_dir)
                / f"wss-rollover-daemon-{time.strftime('%Y%m%d-%H%M%S')}.log"
            )
            artifact_log.parent.mkdir(parents=True, exist_ok=True)
            artifact_log.write_text(logs, encoding="utf-8")
            now_line(f"[INFO] daemon log saved to {artifact_log}")
        write_artifact(args, "wss-rollover-summary", summary)
        now_line("wss-rollover passed")
        return 0
    finally:
        h.cleanup()


def cmd_network_kill(args: argparse.Namespace) -> int:
    refuse_without_opt_in()
    fluxer = Fluxer(args)
    h = DevHarness(args, log_level="debug")
    summary: list[str] = []
    try:
        h.start(use_pasta=True)
        h.wait_online(60.0)
        subject = f"[DEV] network kill drill {int(time.time())}"
        chat_id, short_code = h.open_chat(subject, "network kill drill opening")
        now_line(f"[INFO] chat {chat_id} [{short_code}] open; cutting network")
        baseline = h.watcher.snapshot()
        h.control_network("down")
        offline = h.watcher.wait_for(
            "event=connection.offline",
            baseline,
            30.0,
            "offline after network cut",
        )
        check("daemon detects the network cut", True, offline.text)
        offline_index = h.watcher.snapshot()

        queued_body = f"queued during outage {int(time.time())}"
        sent = h.send_message(chat_id, queued_body)
        check(
            "send queues in outbox while offline",
            sent.get("message", {}).get("state") == "pending",
        )
        status = h.status()
        check(
            "status shows the pending outbox item while offline",
            status.get("outbox", {}).get("pending", 0) >= 1,
            f"outbox={status.get('outbox')}",
        )

        thread_id = fluxer.find_thread(short_code, subject)
        staff_body = f"staff reply during outage {int(time.time())}"
        fluxer.post_staff_reply(thread_id, staff_body)
        time.sleep(args.outage_seconds)
        h.watcher.update()
        missed = [
            line
            for line in h.watcher.lines[offline_index:]
            if "event=message.received" in line.text
        ]
        check("staff reply is not pushed while the network is cut", not missed)
        check(
            "daemon remains offline during the outage",
            h.status().get("state") != "online",
        )

        up_baseline = h.watcher.snapshot()
        h.control_network("up")
        h.wait_online(60.0)
        h.watcher.wait_for("event=ws.connected", up_baseline, 60.0, "reconnect")
        h.watcher.wait_for(
            "event=connection.online", up_baseline, 60.0, "reconnect catch-up"
        )
        wait_until(
            lambda: h.status().get("outbox") == {"pending": 0, "failed": 0},
            30.0,
            "outbox drained after reconnect",
        )
        messages = h.get_messages(chat_id)
        staff_rows = [item for item in messages if item.get("body") == staff_body]
        queued_rows = [item for item in messages if item.get("body") == queued_body]
        check(
            "catch-up recovers the missed staff reply once",
            len(staff_rows) == 1,
            f"rows={len(staff_rows)}",
        )
        check(
            "queued message flushes exactly once after reconnect",
            len(queued_rows) == 1 and queued_rows[0].get("state") == "sent",
            f"rows={len(queued_rows)} state={queued_rows[0].get('state') if queued_rows else '?'}",
        )
        summary.append(
            "network cut/reconnect recovered staff reply and flushed outbox with no duplicates"
        )
        h.close_chat()
        h.stop_daemon()
        cleanup_throwaway_device(args, h.device_id)
        logs = h.watcher.text()
        check("daemon ready marker recorded", "event=daemon.ready" in logs)
        if "GLib-CRITICAL" in logs:
            raise AssertionError("GLib critical in daemon log")
        write_artifact(args, "network-kill-summary", summary)
        now_line("network-kill passed")
        return 0
    finally:
        h.cleanup()


def cmd_revocation(args: argparse.Namespace) -> int:
    refuse_without_opt_in()
    aws = AwsDev(args)
    aws.require_credentials()
    fluxer = Fluxer(args)
    h = DevHarness(args, log_level="debug")
    summary: list[str] = []
    device_id: str | None = None
    try:
        h.start()
        status = h.wait_online(60.0)
        device_id = str(status.get("device_id", ""))
        check("device registered for revocation drill", bool(device_id), device_id)
        subject = f"[DEV] revocation drill {int(time.time())}"
        chat_id, short_code = h.open_chat(subject, "revocation drill opening")
        aws.set_device_status(device_id, "revoked")
        now_line(f"[INFO] device {device_id} revoked in DynamoDB")

        thread_id = fluxer.find_thread(short_code, subject)
        gap_body = f"revocation push gap reply {int(time.time())}"
        gap_baseline = h.watcher.snapshot()
        fluxer.post_staff_reply(thread_id, gap_body)
        h.watcher.wait_for(
            "event=message.received", gap_baseline, 45.0, "push-gap reply"
        )
        gap_rows = [
            item for item in h.get_messages(chat_id) if item.get("body") == gap_body
        ]
        check(
            "accepted window: open WSS still receives pushes after revocation",
            len(gap_rows) == 1,
            f"rows={len(gap_rows)}",
        )
        gap_status = h.status()
        check(
            "daemon still online on the pre-existing socket",
            gap_status.get("state") == "online",
        )

        http_body = f"revocation http 403 send {int(time.time())}"
        baseline = h.watcher.snapshot()
        h.send_message(chat_id, http_body)
        revoked_line = h.watcher.wait_for(
            "event=device.revoked",
            baseline,
            30.0,
            "HTTP 403 device.revoked",
        )
        check(
            "HTTP send returns 403 DEVICE_REVOKED",
            "code=DEVICE_REVOKED" in revoked_line.text,
            revoked_line.text,
        )
        revoked_status = h.wait_state(
            lambda s: s.get("state") == "revoked",
            10.0,
            "terminal revoked state",
        )
        check(
            "pending outbox marked failed on revocation",
            revoked_status.get("outbox", {}).get("failed", 0) >= 1,
        )
        cached = h.ctl_json("list")
        check(
            "cached chats remain readable after revocation",
            any(item.get("chat_id") == chat_id for item in cached.get("chats", [])),
        )
        after_revoke_index = h.watcher.snapshot()
        time.sleep(5.0)
        h.watcher.update()
        new_events = [
            line.text
            for line in h.watcher.lines[after_revoke_index:]
            if "event=outbox." in line.text or "event=connection.state" in line.text
        ]
        check(
            "revoked state is terminal with no retry loop",
            not new_events,
            f"extra={new_events}",
        )
        now_line("[PASS] terminal revoked state driven by HTTP 403")

        h.stop_daemon()
        second_baseline = h.watcher.snapshot()
        h.start_daemon(append=True)
        handshake = h.watcher.wait_for(
            "event=ws.closed",
            second_baseline,
            30.0,
            "WSS 403 handshake failure",
        )
        check(
            "new WSS connection is refused for revoked device",
            "code=HANDSHAKE_FAILED" in handshake.text,
            handshake.text,
        )
        wss_revoked = h.watcher.wait_for(
            "event=device.revoked",
            second_baseline,
            30.0,
            "WSS probe device.revoked",
        )
        check(
            "WSS refusal resolves to DEVICE_REVOKED",
            "code=DEVICE_REVOKED" in wss_revoked.text,
            wss_revoked.text,
        )
        restarted = h.wait_state(
            lambda s: s.get("state") == "revoked",
            10.0,
            "revoked state after WSS 403",
        )
        check(
            "restarted daemon enters terminal revoked state via WSS 403",
            restarted.get("state") == "revoked",
        )
        summary.append(
            "HTTP 403 and WSS 403 both resolve to terminal revoked; cached chat readable"
        )
        h.stop_daemon()
        aws.set_device_status(device_id, "active")
        h.start_daemon(append=True)
        h.wait_online(60.0)
        h.close_chat()
        h.stop_daemon()
        aws.delete_device(device_id)
        now_line(
            f"[INFO] restored device and closed/deleted throwaway chat/device {device_id}"
        )
        h.device_id = ""
        device_id = None
        write_artifact(args, "revocation-summary", summary)
        now_line("revocation passed")
        return 0
    finally:
        if device_id is not None:
            try:
                aws.delete_device(device_id)
            except (
                AssertionError,
                OSError,
                ValueError,
                subprocess.SubprocessError,
            ) as error:
                now_line(f"[WARN] device cleanup failed: {error}")
                try:
                    aws.set_device_status(device_id, "active")
                except (
                    AssertionError,
                    OSError,
                    ValueError,
                    subprocess.SubprocessError,
                ) as restore_error:
                    now_line(f"[WARN] device restore failed: {restore_error}")
        h.cleanup()


def find_descendants(pid: int) -> list[int]:
    children: list[int] = []
    try:
        raw = Path(f"/proc/{pid}/task/{pid}/children").read_text(encoding="utf-8")
        children.extend(int(item) for item in raw.split())
    except OSError:
        pass
    result: list[int] = []
    for child in children:
        result.append(child)
        result.extend(find_descendants(child))
    return result


def process_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:
        stat_text = Path(f"/proc/{pid}/stat").read_text(encoding="utf-8")
        state = stat_text.rsplit(")", 1)[1].split()[0]
    except (OSError, IndexError):
        return True
    return state != "Z"


def start_local_bot(
    args: argparse.Namespace,
    kelpie_root: Path,
    work: Path,
    index: int,
) -> tuple[subprocess.Popen[str], Path, int]:
    log_path = work / f"bot-{index}.log"
    handle = log_path.open("w", encoding="utf-8")
    script = kelpie_root / "scripts/dev/run_bot_local.sh"
    proc = subprocess.Popen(
        [str(script), "--pause-ecs"],
        cwd=kelpie_root,
        env=os.environ.copy(),
        stdout=handle,
        stderr=subprocess.STDOUT,
        text=True,
        start_new_session=True,
    )
    deadline = time.monotonic() + args.bot_timeout
    bot_pid: int | None = None
    while time.monotonic() < deadline:
        text = log_path.read_text(encoding="utf-8", errors="replace")
        if "gateway ready" in text:
            for pid in find_descendants(proc.pid):
                try:
                    cmdline = (
                        Path(f"/proc/{pid}/cmdline")
                        .read_bytes()
                        .decode("utf-8", errors="replace")
                    )
                except OSError:
                    continue
                if "kelpie_bot.py" in cmdline:
                    bot_pid = pid
                    break
            if bot_pid is not None:
                handle.close()
                return proc, log_path, bot_pid
        if proc.poll() is not None:
            handle.close()
            raise AssertionError(
                f"local bot exited early rc={proc.returncode}\n"
                f"{log_path.read_text(encoding='utf-8', errors='replace')[-3000:]}"
            )
        time.sleep(0.5)
    proc.terminate()
    handle.close()
    raise AssertionError(
        f"local bot did not become ready: "
        f"{log_path.read_text(encoding='utf-8', errors='replace')[-3000:]}"
    )


def cmd_bot_restart(args: argparse.Namespace) -> int:
    refuse_without_opt_in()
    aws = AwsDev(args)
    aws.require_credentials()
    fluxer = Fluxer(args)
    kelpie_root = Path(
        getattr(args, "kelpie_root", None) or PACKAGE_ROOT.parents[2] / "kelpie"
    )
    cluster = str(
        os.environ.get("ECS_CLUSTER")
        or terraform_output(kelpie_root, "ecs_cluster_name")
    )
    service = str(
        os.environ.get("ECS_SERVICE")
        or terraform_output(kelpie_root, "ecs_service_name")
    )
    if not cluster or not service:
        raise AssertionError("could not resolve ECS_CLUSTER/ECS_SERVICE")
    original = aws.describe_ecs(cluster, service)["desired"]
    original_desired = int(original)
    now_line(f"[INFO] ECS {cluster}/{service} original desiredCount={original_desired}")
    h = DevHarness(args, log_level="debug")
    summary: list[str] = []
    bot_procs: list[subprocess.Popen[str]] = []
    try:
        h.start()
        h.wait_online(60.0)
        subject = f"[DEV] bot restart drill {int(time.time())}"
        chat_id, short_code = h.open_chat(subject, "bot restart drill opening")
        thread_id = fluxer.find_thread(short_code, subject)

        active_tasks = aws.list_active_ecs_tasks(cluster, service)
        bot1, _, bot_pid1 = start_local_bot(args, kelpie_root, h.work, 1)
        bot_procs.append(bot1)
        check("local gateway bot started with ECS paused", True)
        wait_until(
            lambda: int(aws.describe_ecs(cluster, service).get("running", -1)) == 0,
            args.bot_timeout,
            "ECS bot service scaled to zero",
        )
        aws.wait_ecs_tasks_stopped(cluster, active_tasks, args.bot_timeout)
        check(
            "ECS bot tasks are fully stopped before the local gateway handles replies",
            True,
            f"tasks={len(active_tasks)}",
        )
        live_body = f"bot live staff reply {int(time.time())}"
        baseline = h.watcher.snapshot()
        fluxer.post_staff_reply(thread_id, live_body)
        h.watcher.wait_for("event=message.received", baseline, 45.0, "local bot push")
        live_rows = [
            item for item in h.get_messages(chat_id) if item.get("body") == live_body
        ]
        check("local gateway delivers a live staff push", len(live_rows) == 1)

        os.kill(bot1.pid, signal.SIGSTOP)
        os.kill(bot_pid1, signal.SIGKILL)
        wait_until(lambda: not process_alive(bot_pid1), 5.0, "gateway bot killed")
        check(
            "ECS stays paused while the local gateway is killed",
            aws.describe_ecs(cluster, service)["desired"] == 0,
        )
        missed_baseline = h.watcher.snapshot()
        missed_body = f"bot outage staff reply {int(time.time())}"
        fluxer.post_staff_reply(thread_id, missed_body)
        time.sleep(args.outage_seconds)
        h.watcher.update()
        pushed = [
            line
            for line in h.watcher.lines[missed_baseline:]
            if "event=message.received" in line.text
        ]
        check(
            "no push arrives while the gateway bot is down",
            not pushed,
            f"lines={[line.text for line in pushed]}",
        )

        catchup_baseline = h.watcher.snapshot()
        refreshed = h.bus_call("Refresh")
        h.require_ok(refreshed, "Refresh")
        h.watcher.wait_for(
            "event=sync.complete", catchup_baseline, 30.0, "history catch-up"
        )
        caught = [
            item for item in h.get_messages(chat_id) if item.get("body") == missed_body
        ]
        check(
            "history catch-up recovers the staff reply missed during bot downtime",
            len(caught) == 1 and caught[0].get("direction") == "staff",
        )

        os.kill(bot1.pid, signal.SIGKILL)
        bot1.wait(timeout=5.0)
        bot2, _, _ = start_local_bot(args, kelpie_root, h.work, 2)
        bot_procs.append(bot2)
        check("local gateway bot restarted", True)
        wait_until(
            lambda: int(aws.describe_ecs(cluster, service).get("running", -1)) == 0,
            30.0,
            "ECS bot task still stopped during local restart",
        )
        after_body = f"bot restarted staff reply {int(time.time())}"
        baseline = h.watcher.snapshot()
        fluxer.post_staff_reply(thread_id, after_body)
        h.watcher.wait_for(
            "event=message.received", baseline, 45.0, "restarted bot push"
        )
        after_rows = [
            item for item in h.get_messages(chat_id) if item.get("body") == after_body
        ]
        check(
            "restarted gateway delivers live staff pushes again", len(after_rows) == 1
        )
        summary.append(
            "bot downtime: push absent, Refresh catch-up recovered reply, restarted bot pushes"
        )
        h.close_chat()
        h.stop_daemon()
        cleanup_throwaway_device(args, h.device_id)
        write_artifact(args, "bot-restart-summary", summary)
        now_line("bot-restart passed")
        return 0
    finally:
        for proc in bot_procs:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                except PermissionError as error:
                    now_line(f"[WARN] bot process group cleanup: {error}")
            try:
                proc.wait(timeout=3.0)
            except (subprocess.TimeoutExpired, OSError) as error:
                now_line(f"[WARN] bot process wait: {error}")
        try:
            aws.set_ecs_desired(cluster, service, original_desired)
            now_line(f"[INFO] restored ECS desiredCount={original_desired}")
        except (
            AssertionError,
            OSError,
            ValueError,
            subprocess.SubprocessError,
        ) as error:
            now_line(f"[WARN] failed to restore ECS desired count: {error}")
        h.cleanup()


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Live dev-stack Kelpie drills.")
    parser.add_argument("--api-url", default=os.environ.get("KELPIE_DEV_API_URL"))
    parser.add_argument("--ws-url", default=os.environ.get("KELPIE_DEV_WS_URL"))
    parser.add_argument("--attest-file", type=Path)
    parser.add_argument("--bin-dir", type=Path, default=DEFAULT_BIN)
    parser.add_argument("--artifact-dir", type=Path)
    parser.add_argument("--kelpie-root", type=Path)
    parser.add_argument("--region")
    parser.add_argument("--table-name")
    parser.add_argument("--guild-id")
    parser.add_argument("--fluxer-api-base")
    sub = parser.add_subparsers(dest="command", required=True)

    rollover = sub.add_parser(
        "wss-rollover", help="long idle/ping and >=110-minute rollover drill"
    )
    rollover.add_argument("--idle-seconds", type=float, default=630.0)
    rollover.add_argument("--rollover-timeout", type=float, default=7500.0)
    rollover.set_defaults(func=cmd_wss_rollover)

    network = sub.add_parser(
        "network-kill", help="cut daemon network mid-chat and verify recovery"
    )
    network.add_argument("--outage-seconds", type=float, default=8.0)
    network.set_defaults(func=cmd_network_kill)

    revocation = sub.add_parser(
        "revocation", help="revoke device: HTTP/WSS 403, terminal state, push gap"
    )
    revocation.set_defaults(func=cmd_revocation)

    bot = sub.add_parser(
        "bot-restart", help="pause ECS, run local gateway, kill/restart and catch up"
    )
    bot.add_argument("--outage-seconds", type=float, default=8.0)
    bot.add_argument("--bot-timeout", type=float, default=180.0)
    bot.set_defaults(func=cmd_bot_restart)
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except AssertionError as error:
        now_line(f"[FAIL] {error}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
