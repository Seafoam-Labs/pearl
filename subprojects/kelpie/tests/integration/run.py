#!/usr/bin/env python3
"""Offline fake-server integration harness for the B4 signed REST client.

Drives the headless kelpie-api-driver binary against fake_kelpie.py, asserting
canonical signatures, bodies/queries, error mapping, 401 skew retry and the
create-chat ambiguous policy. Requires the integration venv (PyNaCl).
"""

from __future__ import annotations

import importlib.util
import json
import os
import re
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import threading
import time
from collections.abc import Callable, Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Self, cast

SEED_HEX = "".join(f"{value:02x}" for value in range(32))
MACHINE_ID = "0123456789abcdef0123456789abcdef"
APP_VERSION = "0.1.0"
CLIENT_MSG_ID = "11111111-2222-4333-8444-555555555555"


def ensure_python_deps() -> None:
    if importlib.util.find_spec("nacl") is not None:
        return
    venv_python = Path(__file__).resolve().parent / ".venv" / "bin" / "python"
    if (
        venv_python.is_file()
        and Path(sys.executable).resolve() != venv_python.resolve()
    ):
        os.execv(str(venv_python), [str(venv_python), *sys.argv])
    print(
        "missing integration dependency PyNaCl; create a virtualenv and install "
        "tests/integration/requirements.txt",
        file=sys.stderr,
    )
    raise SystemExit(2)


ensure_python_deps()

from fake_kelpie import (
    DEFAULT_ATT_ID,
    DEFAULT_CHAT_ID,
    FakeKelpieServer,
    FakeResponse,
    FakeWsServer,
    default_chat,
    default_message,
    string_to_sign,
    verify_signature,
)


def check(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def run_driver(
    driver: str,
    server: FakeKelpieServer,
    *command: str,
    timeout_ms: int | None = None,
    connect_timeout_ms: int | None = None,
) -> tuple[int, dict[str, Any]]:
    args = [
        driver,
        *command,
        "--api-url",
        server.base_url,
        "--machine-id",
        MACHINE_ID,
        "--seed-hex",
        SEED_HEX,
        "--app-version",
        APP_VERSION,
        "--allow-insecure-http",
    ]
    if timeout_ms is not None:
        args += ["--timeout-ms", str(timeout_ms)]
    if connect_timeout_ms is not None:
        args += ["--connect-timeout-ms", str(connect_timeout_ms)]
    proc = subprocess.run(args, capture_output=True, text=True, timeout=20, check=False)
    lines = [line for line in proc.stdout.splitlines() if line.strip()]
    if not lines:
        raise AssertionError(
            f"driver produced no JSON output for {command}: rc={proc.returncode} "
            f"stdout={proc.stdout!r} stderr={proc.stderr!r}"
        )
    try:
        payload = json.loads(lines[-1])
    except json.JSONDecodeError as error:
        raise AssertionError(
            f"driver output was not JSON for {command}: {lines[-1]!r} stderr={proc.stderr!r}"
        ) from error
    return proc.returncode, payload


def run_s3_driver(
    driver: str, *args: str, timeout: float = 20.0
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
            f"s3 driver produced no JSON output for {args}: rc={proc.returncode} "
            f"stdout={proc.stdout!r} stderr={proc.stderr!r}"
        )
    try:
        payload = json.loads(lines[-1])
    except json.JSONDecodeError as error:
        raise AssertionError(
            f"s3 driver output was not JSON: {lines[-1]!r} stderr={proc.stderr!r}"
        ) from error
    if not isinstance(payload, dict):
        raise TypeError(f"s3 driver output was not an object: {payload!r}")
    return proc.returncode, payload


def expect_ok(
    driver: str,
    server: FakeKelpieServer,
    *command: str,
    **kwargs: Any,
) -> dict[str, Any]:
    code, payload = run_driver(driver, server, *command, **kwargs)
    check(code == 0, f"{command} expected success, got rc={code} payload={payload}")
    check(payload.get("ok") is True, f"{command} expected ok envelope: {payload}")
    return payload


def expect_failure(
    driver: str,
    server: FakeKelpieServer,
    *command: str,
    **kwargs: Any,
) -> dict[str, Any]:
    code, payload = run_driver(driver, server, *command, **kwargs)
    check(
        code == 1, f"{command} expected failure rc=1, got rc={code} payload={payload}"
    )
    check(payload.get("ok") is False, f"{command} expected error envelope: {payload}")
    return payload


def create_args() -> list[str]:
    return [
        "create-chat",
        "--subject",
        "  Help me  ",
        "--message",
        "café 🚀",
        "--client-msg-id",
        CLIENT_MSG_ID,
    ]


def send_args() -> list[str]:
    return [
        "send-message",
        "--chat-id",
        DEFAULT_CHAT_ID,
        "--body",
        "hello",
        "--client-msg-id",
        "abcd1234",
    ]


def messages_args() -> list[str]:
    return [
        "get-messages",
        "--chat-id",
        DEFAULT_CHAT_ID,
        "--after",
        "1700000000000000001",
        "--limit",
        "100",
    ]


def attachment_args() -> list[str]:
    return [
        "create-attachment",
        "--chat-id",
        DEFAULT_CHAT_ID,
        "--filename",
        "crash.log",
        "--size-bytes",
        "123",
        "--content-type",
        "text/plain",
    ]


def test_healthz(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        payload = expect_ok(driver, server, "healthz")
        check(payload["result"]["healthz"]["ok"] is True, "healthz must be true")
        check(len(server.requests) == 1, "expected one request")
        record = server.requests[0]
        check(record.method == "GET" and record.raw_path == "/healthz", "healthz route")
        check("x-device-id" not in record.headers, "healthz must not be signed")
        check("x-signature" not in record.headers, "healthz must not carry a signature")
        check(
            "content-type" not in record.headers,
            "healthz must not send a body content-type",
        )
        check(record.body == b"", "healthz body must be empty")


def test_register_tofu_body(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        payload = expect_ok(driver, server, "register")
        result = payload["result"]["register"]
        check(
            result["device_id"] == server.device_id, "device id is derived server-side"
        )
        check(result["created"] is True, "register created flag")
        record = server.requests[0]
        check(record.json_body is not None, "register body must be JSON")
        body = record.json_body
        assert body is not None
        check(body["machine_id"] == MACHINE_ID, "machine_id body field")
        check(body["public_key"] == server.public_key_b64, "public_key body field")
        check(body["app_version"] == APP_VERSION, "app_version body field")
        check(
            set(body) == {"machine_id", "public_key", "app_version", "timestamp"},
            f"register body has exactly the four fields: {sorted(body)}",
        )
        check(
            "x-device-id" not in record.headers,
            "register is not signature-authenticated",
        )
        check(
            record.headers.get("content-type") == "application/json",
            "register content-type",
        )
        check(
            record.headers.get("user-agent") == f"kelpie/{APP_VERSION}",
            "user agent format",
        )


def test_register_clock_skew_updates_timestamp(driver: str) -> None:
    with FakeKelpieServer(
        seed_hex=SEED_HEX,
        machine_id=MACHINE_ID,
        clock_offset_seconds=600,
    ) as server:
        payload = expect_ok(driver, server, "register")
        check(payload["clock_offset_updated"] is True, "offset update must be reported")
        check(
            abs(int(payload["clock_offset_seconds"]) - 600) <= 1, "server skew offset"
        )
        check(len(server.requests) == 2, "expected one 401 retry for register")
        first, second = server.requests
        check(first.status == 401, "first register attempt must be rejected")
        check(second.status == 200, "retry must succeed")
        assert first.json_body is not None and second.json_body is not None
        first_ts = int(first.json_body["timestamp"])
        second_ts = int(second.json_body["timestamp"])
        check(
            590 <= second_ts - first_ts <= 610,
            "retry timestamp must include the skew offset",
        )
        check(
            set(first.json_body) == {"machine_id", "public_key", "app_version", "timestamp"}
            and set(second.json_body)
            == {"machine_id", "public_key", "app_version", "timestamp"},
            "register retries keep the four-field body",
        )
        check("x-device-id" not in second.headers, "register remains unsigned")


def test_list_chats_signed_get(driver: str) -> None:
    chat = default_chat(DEFAULT_CHAT_ID, "Help")
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.chats = [chat]
        payload = expect_ok(driver, server, "list-chats")
        chats = payload["result"]["list_chats"]["chats"]
        check(len(chats) == 1, "chat list length")
        check(chats[0]["chat_id"] == DEFAULT_CHAT_ID, "chat id")
        check(chats[0]["status"] == "open", "chat status")
        record = server.requests[0]
        check(record.auth_ok is True, "list chats signature must verify")
        check(record.headers.get("x-device-id") == server.device_id, "device header")
        check(record.headers.get("accept") == "application/json", "accept header")
        check(record.headers.get("user-agent") == f"kelpie/{APP_VERSION}", "user agent")
        check("content-type" not in record.headers, "GET has no content type")
        check(record.body == b"", "GET body is empty")
        check(
            record.nonce is not None and not record.nonce_reused,
            "nonce is fresh UUIDv4",
        )


def test_create_chat_body_signing_and_dedupe(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        payload = expect_ok(driver, server, *create_args(), "--include-system-info")
        result = payload["result"]["create_chat"]
        check(result["deduplicated"] is False, "first create is not deduplicated")
        check(result["chat"]["subject"] == "Help me", "subject sent trimmed")
        check(result["message"]["body"] == "café 🚀", "unicode message body")
        record = server.requests[0]
        check(record.auth_ok is True, "create chat signature must verify")
        assert record.json_body is not None
        check(
            record.json_body["subject"] == "Help me", "server received trimmed subject"
        )
        check(record.json_body["message"] == "café 🚀", "server received message")
        check(record.json_body["client_msg_id"] == CLIENT_MSG_ID, "client_msg_id")
        system_info = record.json_body["system_info"]
        check(isinstance(system_info, dict), "system_info included")
        if isinstance(system_info, dict):
            check(
                system_info.get("os_version") == "Devario OS 1.4.2",
                "system info os_version",
            )
            check(system_info.get("kernel") == "6.12.3-test", "system info kernel")
            check(
                system_info.get("app_version") == APP_VERSION, "system info app_version"
            )
        check(
            record.headers.get("content-type") == "application/json",
            "POST content type",
        )

        replay = expect_ok(driver, server, *create_args(), "--include-system-info")
        check(replay["result"]["create_chat"]["deduplicated"] is True, "replay dedupes")
        check(len(server.requests) == 2, "replay is one additional request")
        check(server.requests[1].auth_ok is True, "replay signature verifies")

        plain = expect_ok(
            driver,
            server,
            "create-chat",
            "--subject",
            "Plain",
            "--message",
            "no diagnostics",
            "--client-msg-id",
            "22222222-3333-4444-8555-666666666666",
        )
        check(
            plain["result"]["create_chat"]["chat"]["subject"] == "Plain", "plain create"
        )
        assert server.requests[2].json_body is not None
        check(
            "system_info" not in server.requests[2].json_body,
            "system_info omitted by default",
        )


def test_get_messages_query_signing(driver: str) -> None:
    message = default_message(
        DEFAULT_CHAT_ID,
        "staff reply",
        direction="staff",
        author="Support · Ada",
        message_id="1700000000000000002",
    )
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.messages = [message]
        server.messages_has_more = True
        payload = expect_ok(driver, server, *messages_args())
        result = payload["result"]["get_messages"]
        check(result["has_more"] is True, "has_more parsed")
        check(result["messages"][0]["author"] == "Support · Ada", "staff author parsed")
        record = server.requests[0]
        check(record.auth_ok is True, "messages query signature must verify")
        check(
            record.query == {"after": "1700000000000000001", "limit": "100"},
            "query values",
        )
        check(record.body == b"", "GET messages body empty")


def test_send_message_and_close_chat(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.seed_uploaded_attachment(
            b"attachment body",
            filename="probe.txt",
            attachment_id=DEFAULT_ATT_ID,
        )
        payload = expect_ok(
            driver,
            server,
            "send-message",
            "--chat-id",
            DEFAULT_CHAT_ID,
            "--body",
            "hello",
            "--client-msg-id",
            "abcd1234",
            "--attachment-id",
            DEFAULT_ATT_ID,
        )
        result = payload["result"]["send_message"]
        check(result["message"]["body"] == "hello", "send body")
        check(result["message"]["client_msg_id"] == "abcd1234", "send client_msg_id")
        record = server.requests[0]
        check(record.auth_ok is True, "send signature verifies")
        assert record.json_body is not None
        check(
            record.json_body["attachment_ids"] == [DEFAULT_ATT_ID],
            "attachment ids body",
        )
        check(
            record.headers.get("content-type") == "application/json",
            "send content type",
        )

        replay = expect_ok(
            driver,
            server,
            "send-message",
            "--chat-id",
            DEFAULT_CHAT_ID,
            "--body",
            "hello",
            "--client-msg-id",
            "abcd1234",
        )
        check(replay["result"]["send_message"]["deduplicated"] is True, "send dedupes")
        assert server.requests[1].json_body is not None
        check(
            "attachment_ids" not in server.requests[1].json_body,
            "empty attachments omitted",
        )

    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        payload = expect_ok(driver, server, "close-chat", "--chat-id", DEFAULT_CHAT_ID)
        check(
            payload["result"]["close_chat"]["chat"]["status"] == "closed",
            "close status",
        )
        record = server.requests[0]
        check(record.auth_ok is True, "close signature verifies")
        check(record.method == "POST", "close uses POST")
        check(record.body == b"", "close body is empty")
        check("content-type" not in record.headers, "close has no content type")


def test_create_attachment_and_url(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        payload = expect_ok(driver, server, *attachment_args())
        result = payload["result"]["create_attachment"]
        check(result["attachment_id"] == DEFAULT_ATT_ID, "attachment id")
        check(result["content_type"] == "text/plain", "attachment content type")
        record = server.requests[0]
        check(record.auth_ok is True, "create attachment signature verifies")
        assert record.json_body is not None
        check(
            record.json_body
            == {
                "filename": "crash.log",
                "size_bytes": 123,
                "content_type": "text/plain",
            },
            "attachment body",
        )

        payload = expect_ok(
            driver,
            server,
            "attachment-url",
            "--chat-id",
            DEFAULT_CHAT_ID,
            "--attachment-id",
            DEFAULT_ATT_ID,
        )
        result = payload["result"]["attachment_url"]
        check("X-Amz-Signature" in result["url"], "presigned url parsed")
        record = server.requests[1]
        check(record.auth_ok is True, "attachment url signature verifies")
        check(record.method == "GET", "attachment url uses GET")


def test_401_clock_skew_signed_retry(driver: str) -> None:
    with FakeKelpieServer(
        seed_hex=SEED_HEX,
        machine_id=MACHINE_ID,
        clock_offset_seconds=-600,
    ) as server:
        payload = expect_ok(driver, server, "list-chats")
        check(
            payload["result"]["list_chats"]["chats"] == [], "list succeeds after retry"
        )
        check(payload["clock_offset_updated"] is True, "offset update reported")
        check(
            abs(int(payload["clock_offset_seconds"]) + 600) <= 1, "negative skew offset"
        )
        check(len(server.requests) == 2, "exactly one signed retry")
        first, second = server.requests
        check(first.status == 401 and first.auth_ok is False, "first attempt rejected")
        check(
            second.status == 200 and second.auth_ok is True,
            "second attempt signed and accepted",
        )
        check(first.nonce != second.nonce, "retry uses a fresh nonce")
        check(not second.nonce_reused, "retry nonce was never reused")
        assert first.timestamp is not None and second.timestamp is not None
        check(
            abs(int(second.timestamp) - server.server_now()) <= 5,
            "retry timestamp follows offset",
        )


def test_register_invalid_body_does_not_retry(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.override(
            "POST",
            r"/v1/devices/register",
            FakeResponse(
                400,
                {
                    "error": {
                        "code": "INVALID_BODY",
                        "message": "machine_id must be 32 lowercase hex characters",
                    }
                },
            ),
        )
        payload = expect_failure(driver, server, "register")
        error = payload["error"]
        check(error["code"] == "INVALID_BODY", "error code surfaced")
        check(error["http_status"] == 400, "http status surfaced")
        check(
            payload["clock_offset_updated"] is False,
            "no offset update for rejected body",
        )
        check(len(server.requests) == 1, "invalid body must not retry")


def test_429_retry_after_precedence(driver: str) -> None:
    cases = [
        (
            FakeResponse(
                429,
                {
                    "error": {
                        "code": "RATE_LIMITED",
                        "message": "slow",
                        "retry_after": 7,
                    }
                },
                headers={"Retry-After": "42"},
            ),
            42,
        ),
        (
            FakeResponse(
                429,
                {
                    "error": {
                        "code": "RATE_LIMITED",
                        "message": "slow",
                        "retry_after": 7,
                    }
                },
            ),
            7,
        ),
        (
            FakeResponse(429, {"error": {"code": "RATE_LIMITED", "message": "slow"}}),
            300,
        ),
    ]
    for response, expected in cases:
        with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
            server.override("GET", r"/v1/chats", response)
            payload = expect_failure(driver, server, "list-chats")
            error = payload["error"]
            check(error["code"] == "RATE_LIMITED", "rate limit code")
            check(
                error["retry_after"] == expected,
                f"retry_after expected {expected}: {error}",
            )
            check(error["http_status"] == 429, "429 status")
            check(
                server.requests[0].auth_ok is True,
                "signature verified before 429 override",
            )


def test_both_404_shapes(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.override(
            "GET",
            rf"/v1/chats/{DEFAULT_CHAT_ID}/messages",
            FakeResponse(
                404, {"error": {"code": "UNKNOWN_CHAT", "message": "Chat not found"}}
            ),
        )
        payload = expect_failure(driver, server, *messages_args())
        error = payload["error"]
        check(error["code"] == "UNKNOWN_CHAT", "structured 404 code preserved")
        check(error["message"] == "Chat not found", "structured 404 message preserved")
        check(server.requests[0].auth_ok is True, "signed 404 verified")

    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.override("GET", r"/healthz", FakeResponse(404, {"message": "Not Found"}))
        payload = expect_failure(driver, server, "healthz")
        error = payload["error"]
        check(error["code"] == "NOT_FOUND", "gateway plain 404 maps to NOT_FOUND")
        check(error["message"] == "Not Found", "gateway 404 message")


def test_error_mapping_matrix(driver: str) -> None:
    scenarios: list[tuple[list[str], str, str, int, str | None, bool]] = [
        (create_args(), "POST", r"/v1/chats", 403, "QUOTA_EXCEEDED", False),
        (
            send_args(),
            "POST",
            rf"/v1/chats/{DEFAULT_CHAT_ID}/messages",
            409,
            "CHAT_CLOSED",
            False,
        ),
        (
            messages_args(),
            "GET",
            rf"/v1/chats/{DEFAULT_CHAT_ID}/messages",
            410,
            "CHAT_EXPIRED",
            False,
        ),
        (
            ["register"],
            "POST",
            r"/v1/devices/register",
            409,
            "DEVICE_KEY_CONFLICT",
            False,
        ),
        (["list-chats"], "GET", r"/v1/chats", 403, "DEVICE_REVOKED", False),
        (
            attachment_args(),
            "POST",
            rf"/v1/chats/{DEFAULT_CHAT_ID}/attachments",
            413,
            "ATTACHMENT_TOO_LARGE",
            False,
        ),
        (create_args(), "POST", r"/v1/chats", 502, "FLUXER_ERROR", True),
    ]
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        for _, method, pattern, status, code, _ in scenarios:
            server.override(
                method,
                pattern,
                FakeResponse(status, {"error": {"code": code, "message": "forced"}}),
            )
        for index, (command, _, _, status, code, safe) in enumerate(scenarios):
            payload = expect_failure(driver, server, *command)
            error = payload["error"]
            check(error["code"] == code, f"expected code {code}: {error}")
            check(error["http_status"] == status, f"expected status {status}: {error}")
            check(
                error["create_retry_safe"] is safe,
                f"create_retry_safe for {code}: {error}",
            )
            if command[0] != "register":
                check(
                    server.requests[index].auth_ok is True,
                    f"signature verified for {code}",
                )


def test_ambiguous_create_timeout(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.override(
            "POST",
            r"/v1/chats",
            FakeResponse(
                201,
                {
                    "chat": default_chat(DEFAULT_CHAT_ID, "slow"),
                    "message": default_message(DEFAULT_CHAT_ID, "café 🚀"),
                },
                delay_seconds=1.0,
            ),
        )
        payload = expect_failure(driver, server, *create_args(), timeout_ms=300)
        error = payload["error"]
        check(error["code"] == "AMBIGUOUS_CREATE", f"ambiguous create code: {error}")
        check(error["kind"] == "transport", "ambiguous create is a transport failure")
        check(error["http_status"] == 0, "no HTTP response status")
        check(
            error["create_retry_safe"] is False, "ambiguous create must not auto-retry"
        )
        check(len(server.requests) == 1, "no second create request was sent")
        check(server.requests[0].auth_ok is True, "request signature was valid")
        assert server.requests[0].json_body is not None
        check(
            server.requests[0].json_body["client_msg_id"] == CLIENT_MSG_ID,
            "same client key sent once",
        )


def test_signed_request_verification_self_check(driver: str) -> None:
    # Cross-check the fake server's canonical verification against the recorded
    # attempt and the client's public key (covers unicode/query/body vectors).
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        expect_ok(driver, server, *create_args())
        record = server.requests[0]
        assert record.timestamp is not None and record.nonce is not None
        signature = record.headers["x-signature"]
        sts = string_to_sign(
            "POST",
            "/v1/chats",
            record.query,
            record.body,
            record.timestamp,
            record.nonce,
        )
        check(
            verify_signature(server.public_key_b64, signature, sts),
            "signature verified independently",
        )


# ---------------------------------------------------------- B5 controller harness


class DriverProcess:
    def __init__(
        self,
        executable: str,
        server: FakeKelpieServer,
        ws_server: FakeWsServer,
        *,
        state_dir: str,
        pre_registered: bool = False,
        ping_interval_ms: int | None = None,
        rollover_ms: int | None = None,
        timeout_ms: int | None = None,
    ) -> None:
        args = [
            executable,
            "--api-url",
            server.base_url,
            "--ws-url",
            ws_server.url,
            "--machine-id",
            MACHINE_ID,
            "--seed-hex",
            SEED_HEX,
            "--state-dir",
            state_dir,
            "--app-version",
            APP_VERSION,
            "--allow-insecure-http",
        ]
        if pre_registered:
            args.append("--pre-registered")
        if ping_interval_ms is not None:
            args += ["--ping-interval-ms", str(ping_interval_ms)]
        if rollover_ms is not None:
            args += ["--rollover-ms", str(rollover_ms)]
        if timeout_ms is not None:
            args += ["--timeout-ms", str(timeout_ms)]
        self.proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self._events: list[dict[str, Any]] = []
        self._condition = threading.Condition()
        self._stderr_lines: list[str] = []
        self._request_counter = 0
        self._stdout_thread = threading.Thread(target=self._read_stdout, daemon=True)
        self._stderr_thread = threading.Thread(target=self._read_stderr, daemon=True)
        self._stdout_thread.start()
        self._stderr_thread.start()

    def _read_stdout(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(event, dict):
                continue
            with self._condition:
                self._events.append(event)
                self._condition.notify_all()

    def _read_stderr(self) -> None:
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            self._stderr_lines.append(line.rstrip("\n"))

    def stderr_text(self) -> str:
        return "\n".join(self._stderr_lines)

    def send(self, payload: dict[str, Any]) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        self.proc.stdin.flush()

    def request(
        self,
        cmd: str,
        *,
        expected_type: str | None = None,
        timeout: float = 5.0,
        **fields: Any,
    ) -> dict[str, Any]:
        self._request_counter += 1
        request_id = f"r{self._request_counter}"
        payload: dict[str, Any] = {"cmd": cmd, "id": request_id}
        payload.update(fields)
        self.send(payload)
        if expected_type is None:
            expected_type = {
                "status": "status",
                "chats": "chats",
                "messages": "messages",
                "outbox": "outbox",
                "open": "open_result",
                "send": "send_result",
                "close": "close_result",
                "retry": "action_result",
                "discard": "action_result",
                "refresh": "action_result",
                "register": "action_result",
            }.get(cmd)
        return self.wait_event(
            lambda event: (
                event.get("id") == request_id
                and (expected_type is None or event.get("type") == expected_type)
            ),
            timeout,
            f"{cmd} result",
        )

    def wait_event(
        self,
        predicate: Callable[[dict[str, Any]], bool],
        timeout: float = 5.0,
        description: str = "",
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        with self._condition:
            while True:
                for index, event in enumerate(self._events):
                    if predicate(event):
                        return self._events.pop(index)
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError(
                        f"timed out waiting for {description or 'event'}; pending={self._events}; stderr={self.stderr_text()}"
                    )
                self._condition.wait(remaining)

    def wait_state(self, state: str, timeout: float = 5.0) -> dict[str, Any]:
        return self.wait_event(
            lambda event: event.get("type") == "state" and event.get("state") == state,
            timeout,
            f"state {state}",
        )

    def close(self) -> str:
        if self.proc.poll() is None:
            try:
                self.send({"cmd": "quit"})
                self.proc.wait(timeout=3)
            except Exception:  # noqa: BLE001
                self.proc.kill()
                self.proc.wait(timeout=3)
        self._stdout_thread.join(timeout=2)
        self._stderr_thread.join(timeout=2)
        return self.stderr_text()


def wait_until(
    predicate: Callable[[], bool], timeout: float = 5.0, description: str = ""
) -> None:
    deadline = time.monotonic() + timeout
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            if predicate():
                return
        except Exception as error:  # noqa: BLE001
            last_error = error
        time.sleep(0.02)
    raise AssertionError(
        f"timed out waiting for {description}; last_error={last_error}"
    )


@contextmanager
def controller_context(
    driver_path: str,
    *,
    pre_registered: bool = False,
    dynamic_chat_ids: bool = False,
    ping_interval_ms: int | None = None,
    rollover_ms: int | None = None,
    timeout_ms: int | None = None,
    configure: Callable[[FakeKelpieServer, FakeWsServer], None] | None = None,
) -> Generator[tuple[FakeKelpieServer, FakeWsServer, DriverProcess], None, None]:
    server = FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID)
    ws_server = FakeWsServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID).start()
    ws_server.http_server = server
    server.ws_server = ws_server
    server.dynamic_chat_ids = dynamic_chat_ids
    if configure is not None:
        configure(server, ws_server)
    server.start()
    with tempfile.TemporaryDirectory() as directory:
        driver = DriverProcess(
            driver_path,
            server,
            ws_server,
            state_dir=directory,
            pre_registered=pre_registered,
            ping_interval_ms=ping_interval_ms,
            rollover_ms=rollover_ms,
            timeout_ms=timeout_ms,
        )
        try:
            driver.wait_event(
                lambda event: event.get("type") == "ready", 5, "driver ready"
            )
            yield server, ws_server, driver
        finally:
            driver.close()
            server.stop()
            ws_server.stop()


def wait_online(driver: DriverProcess, timeout: float = 5.0) -> None:
    driver.wait_state("online", timeout)


def get_status(driver: DriverProcess) -> dict[str, Any]:
    return driver.request("status", timeout=3)


def wait_outbox_empty(
    driver: DriverProcess,
    *,
    timeout: float = 5.0,
    allow_failed: bool = False,
) -> dict[str, Any]:
    final: dict[str, Any] = {}

    def check() -> bool:
        nonlocal final
        final = get_status(driver)
        if final["outbox_pending"] != 0:
            return False
        return allow_failed or final["outbox_failed"] == 0

    wait_until(check, timeout, "outbox empty")
    return final


def get_messages(driver: DriverProcess, chat_id: str) -> list[dict[str, Any]]:
    result = driver.request("messages", chat_id=chat_id, timeout=3)
    messages = result.get("messages", [])
    assert isinstance(messages, list)
    return messages


def messages_for_route(server: FakeKelpieServer, route: str) -> list[Any]:
    return [record for record in server.requests if record.route == route]


def test_controller_register_connect_push_send_close(driver_path: str) -> None:
    with controller_context(driver_path, dynamic_chat_ids=True) as (
        server,
        ws_server,
        driver,
    ):
        wait_online(driver)
        routes = [record.route for record in server.requests]
        check(routes[0] == "register", f"first HTTP request must be register: {routes}")
        check("list_chats" in routes, "catch-up must list chats")
        handshake = ws_server.handshake_requests[0]
        check(handshake["status"] == 101, f"WS handshake failed: {handshake}")
        check(handshake["nonce_reused"] is False, "WS connect nonce must be fresh")
        check(handshake["device_id"] == server.device_id, "WS connect device id")

        opened = driver.request("open", subject="Printer", body="first message")
        check(opened["ok"] is True, f"open failed: {opened}")
        chat_id = opened["chat"]["chat_id"]
        check(re.fullmatch(r"dvr_[a-z2-7]{26}", chat_id) is not None, "chat id shape")
        check(opened["message"]["state"] == "sent", "created message state")
        check(server.find_chat(chat_id) is not None, "server stored the created chat")

        staff = server.add_staff_message(chat_id, "staff reply", push=True)
        pushed = driver.wait_event(
            lambda event: (
                event.get("type") == "message_received"
                and event.get("chat_id") == chat_id
            ),
            3,
            "live staff push",
        )
        check(pushed["message"]["id"] == staff["id"], "pushed id")
        check(pushed["message"]["direction"] == "staff", "pushed direction")
        check(pushed["message"]["body"] == "staff reply", "pushed body")

        messages = get_messages(driver, chat_id)
        check(len(messages) == 2, f"expected two messages after push: {messages}")
        check(
            [item["body"] for item in messages] == ["first message", "staff reply"],
            "message ordering",
        )

        sent = driver.request("send", chat_id=chat_id, body="user reply")
        check(sent["ok"] is True, f"send failed: {sent}")
        client_msg_id = sent["message"]["client_msg_id"]
        check(sent["message"]["state"] == "pending", "queued message is pending")
        wait_outbox_empty(driver)
        messages = get_messages(driver, chat_id)
        check(len(messages) == 3, f"expected three messages after ack: {messages}")
        reply = messages[2]
        check(reply["body"] == "user reply", "user reply body")
        check(reply["state"] == "sent", "user reply acked")
        check(reply["id"].isdigit(), "confirmed message has server id")
        send_records = [
            record for record in server.requests if record.route == "send_message"
        ]
        check(len(send_records) == 1, "one send request")
        check(send_records[0].auth_ok is True, "send signature verified")
        assert send_records[0].json_body is not None
        check(
            send_records[0].json_body.get("client_msg_id") == client_msg_id,
            "send client_msg_id matches",
        )

        # A duplicate echo push of the already-confirmed message must not duplicate.
        server_message = server.sent_messages[client_msg_id]
        server.push_message(chat_id, server_message)
        time.sleep(0.2)
        messages = get_messages(driver, chat_id)
        check(
            len([item for item in messages if item["id"] == server_message["id"]]) == 1,
            "echo push must be deduplicated",
        )

        closed = driver.request("close", chat_id=chat_id)
        check(closed["ok"] is True, f"close failed: {closed}")
        check(closed["chat"]["status"] == "closed", "close returns closed chat")
        wait_outbox_empty(driver)
        close_records = [
            record for record in server.requests if record.route == "close_chat"
        ]
        check(len(close_records) == 1, "one close request")
        check(close_records[0].auth_ok is True, "close signature verified")
        chats = driver.request("chats")["chats"]
        check(
            len(chats) == 1 and chats[0]["status"] == "closed",
            f"chat list closed: {chats}",
        )
        check(get_status(driver)["state"] == "online", "connection stays online")
        check(len(ws_server.live_connections()) == 1, "WS stays connected")


def test_controller_ws_fragmentation_ping_malformed_and_oversize(
    driver_path: str,
) -> None:
    def configure(server: FakeKelpieServer, _ws_server: FakeWsServer) -> None:
        initial = default_message(
            DEFAULT_CHAT_ID,
            "initial history",
            direction="staff",
            author="Support · Ada",
            message_id="1700000000000001001",
        )
        server.add_chat(default_chat(DEFAULT_CHAT_ID, "Help"), [initial])

    with controller_context(
        driver_path,
        pre_registered=True,
        ping_interval_ms=150,
        configure=configure,
    ) as (server, ws_server, driver):
        wait_online(driver)
        messages = get_messages(driver, DEFAULT_CHAT_ID)
        check(
            len(messages) == 1 and messages[0]["body"] == "initial history",
            f"history catch-up: {messages}",
        )
        connection = ws_server.wait_for_connection(1)
        check(connection.query.get("nonce") is not None, "WS handshake query")

        fragmented = default_message(
            DEFAULT_CHAT_ID,
            "fragmented reply",
            direction="staff",
            author="Support · Ada",
            message_id=server.next_message_id(),
        )
        raw = json.dumps(
            {"type": "message.new", "chat_id": DEFAULT_CHAT_ID, "message": fragmented},
            separators=(",", ":"),
        )
        third = len(raw) // 3
        check(
            connection.send_fragmented_text(
                [raw[:third], raw[third : 2 * third], raw[2 * third :]]
            ),
            "fragmented push sent",
        )
        pushed = driver.wait_event(
            lambda event: (
                event.get("type") == "message_received"
                and event.get("chat_id") == DEFAULT_CHAT_ID
            ),
            3,
            "fragmented push",
        )
        check(
            pushed["message"]["body"] == "fragmented reply",
            "fragmented push reassembled",
        )

        check(connection.send_text("{not json"), "malformed push sent")
        check(
            connection.send_text(
                json.dumps(
                    {"type": "future.event", "chat_id": DEFAULT_CHAT_ID},
                    separators=(",", ":"),
                )
            ),
            "unknown event sent",
        )
        check(connection.send_binary(b"\x00\x01binary"), "binary frame sent")
        check(connection.send_ping(b"probe"), "server ping sent")
        wait_until(
            lambda: connection.pong_received >= 1, 2, "client pong to server ping"
        )

        server.add_message(
            DEFAULT_CHAT_ID,
            default_message(
                DEFAULT_CHAT_ID,
                "after noise",
                direction="staff",
                author="Support · Ada",
                message_id=server.next_message_id(),
            ),
        )
        second = server.chat_messages[DEFAULT_CHAT_ID][-1]
        check(
            connection.send_json(
                {"type": "message.new", "chat_id": DEFAULT_CHAT_ID, "message": second}
            ),
            "second push sent",
        )
        pushed2 = driver.wait_event(
            lambda event: (
                event.get("type") == "message_received"
                and event.get("chat_id") == DEFAULT_CHAT_ID
            ),
            3,
            "second push",
        )
        check(pushed2["message"]["body"] == "after noise", "valid push after noise")
        messages = get_messages(driver, DEFAULT_CHAT_ID)
        check(len(messages) == 3, f"noise must not add messages: {messages}")

        check(ws_server.wait_for_ping_count(2, timeout=2) >= 2, "client ping cadence")
        check(
            driver.request("status")["state"] == "online",
            "still online before oversize",
        )

        handshakes_before = len(ws_server.handshake_requests)
        overlong = b"x" * (70 * 1024)
        check(connection.send_frame(0x1, overlong), "oversized frame sent")
        driver.wait_state("online", timeout=6)
        wait_until(
            lambda: len(ws_server.handshake_requests) > handshakes_before,
            5,
            "reconnect handshake after oversized frame",
        )
        check(
            driver.request("status")["state"] == "online",
            "online after oversized reconnect",
        )


def test_controller_rollover_reconnects_with_fresh_url(driver_path: str) -> None:
    with controller_context(
        driver_path,
        pre_registered=True,
        rollover_ms=200,
    ) as (_server, ws_server, driver):
        wait_online(driver)
        wait_until(
            lambda: len(ws_server.handshake_requests) >= 2, 5, "rollover reconnect"
        )
        driver.wait_state("online", 5)
        handshakes = ws_server.handshake_requests
        check(len(handshakes) >= 2, f"rollover handshakes: {len(handshakes)}")
        check(
            handshakes[0]["status"] == 101 and handshakes[1]["status"] == 101,
            "both handshakes 101",
        )
        check(
            handshakes[0]["nonce"] != handshakes[1]["nonce"],
            "rollover uses a fresh nonce",
        )
        check(
            all(item["nonce_reused"] is False for item in handshakes), "no nonce reuse"
        )


def test_controller_reconnect_catchup_pages_zero_loss_dupes(driver_path: str) -> None:
    initial_list: list[dict[str, Any]] = []

    def configure(server: FakeKelpieServer, _ws_server: FakeWsServer) -> None:
        initial = default_message(
            DEFAULT_CHAT_ID,
            "initial staff message",
            direction="staff",
            author="Support · Ada",
            message_id=server.next_message_id(),
        )
        initial_list.append(initial)
        server.max_page_size = 2
        server.add_chat(default_chat(DEFAULT_CHAT_ID, "Catch-up"), [initial])

    with controller_context(driver_path, pre_registered=True, configure=configure) as (
        server,
        ws_server,
        driver,
    ):
        wait_online(driver)
        messages = get_messages(driver, DEFAULT_CHAT_ID)
        check(len(messages) == 1, f"initial catch-up: {messages}")
        initial_id = initial_list[0]["id"]
        check(messages[0]["id"] == initial_id, "initial message id")
        request_mark = len(server.requests)

        ws_server.drop_all()
        driver.wait_state("offline", 3)
        added_ids: list[str] = []
        for index in range(5):
            message = default_message(
                DEFAULT_CHAT_ID,
                f"missed {index}",
                direction="staff",
                author="Support · Ada",
                message_id=server.next_message_id(),
            )
            added_ids.append(message["id"])
            server.add_message(DEFAULT_CHAT_ID, message)

        wait_until(
            lambda: (
                len(ws_server.live_connections()) >= 1
                and len(ws_server.handshake_requests) >= 2
            ),
            5,
            "reconnect",
        )
        driver.wait_state("online", 6)
        wait_until(
            lambda: len(get_messages(driver, DEFAULT_CHAT_ID)) == 6,
            5,
            "catch-up pages complete",
        )
        messages = get_messages(driver, DEFAULT_CHAT_ID)
        ids = [item["id"] for item in messages]
        check(len(set(ids)) == 6, f"deduplicated ids: {ids}")
        body_set = {item["body"] for item in messages}
        check(len(body_set) == 6, f"distinct message bodies: {body_set}")
        check(
            all(f"missed {index}" in body_set for index in range(5)),
            f"missed messages recovered: {body_set}",
        )
        catchup_requests = [
            record
            for record in server.requests[request_mark:]
            if record.route == "get_messages"
        ]
        check(len(catchup_requests) == 3, f"expected 3 pages: {len(catchup_requests)}")
        check(
            [record.query.get("after") for record in catchup_requests]
            == [initial_id, added_ids[1], added_ids[3]],
            f"cursor sequence: {[record.query for record in catchup_requests]}",
        )
        check(
            all(record.auth_ok is True for record in catchup_requests),
            "catch-up signatures verified",
        )


def test_controller_send_retry_dedupe_and_429_pause(driver_path: str) -> None:
    with controller_context(driver_path, dynamic_chat_ids=True) as (
        server,
        _ws_server,
        driver,
    ):
        wait_online(driver)
        chat_a = driver.request("open", subject="Retry", body="first")["chat"][
            "chat_id"
        ]
        server.override(
            "POST",
            rf"/v1/chats/{chat_a}/messages",
            FakeResponse(
                502, {"error": {"code": "FLUXER_ERROR", "message": "upstream"}}
            ),
        )
        sent = driver.request("send", chat_id=chat_a, body="retry me")
        check(sent["ok"] is True, f"send enqueue failed: {sent}")
        client_id = sent["message"]["client_msg_id"]
        wait_outbox_empty(driver, timeout=6)
        records = [
            record
            for record in server.requests
            if record.route == "send_message"
            and record.raw_path == f"/v1/chats/{chat_a}/messages"
        ]
        check(
            len(records) == 2,
            f"expected one retry: {[(r.status, r.nonce) for r in records]}",
        )
        check(records[0].status == 502 and records[1].status == 201, "retry statuses")
        check(records[0].nonce != records[1].nonce, "retries use fresh nonces")
        assert records[0].json_body is not None and records[1].json_body is not None
        check(
            records[0].json_body.get("client_msg_id") == client_id
            and records[1].json_body.get("client_msg_id") == client_id,
            "retries reuse client_msg_id",
        )
        check(len(server.sent_messages) == 1, "server dedupe leaves one message")
        messages = get_messages(driver, chat_a)
        check(len(messages) == 2, f"one initial + one reply: {messages}")
        check(messages[1]["state"] == "sent", "reply acked after retry")

        server.push_message(chat_a, server.sent_messages[client_id])
        time.sleep(0.2)
        messages = get_messages(driver, chat_a)
        check(len(messages) == 2, "echo push does not duplicate confirmed reply")

        chat_b = driver.request("open", subject="Paused", body="b first")["chat"][
            "chat_id"
        ]
        chat_c = driver.request("open", subject="Other", body="c first")["chat"][
            "chat_id"
        ]
        server.override(
            "POST",
            rf"/v1/chats/{chat_b}/messages",
            FakeResponse(
                429,
                {
                    "error": {
                        "code": "RATE_LIMITED",
                        "message": "slow",
                        "retry_after": 2,
                    }
                },
                headers={"Retry-After": "2"},
            ),
        )
        sent_b = driver.request("send", chat_id=chat_b, body="paused message")
        check(sent_b["ok"] is True, "paused send enqueue")
        wait_until(
            lambda: get_status(driver)["paused_message"] > 0,
            3,
            "429 pause recorded",
        )
        status = get_status(driver)
        check(status["outbox_pending"] >= 1, "paused item remains pending")
        sent_c = driver.request("send", chat_id=chat_c, body="other chat message")
        check(sent_c["ok"] is True, "other chat send enqueue")
        count_c_before = len(
            [
                r
                for r in server.requests
                if r.raw_path == f"/v1/chats/{chat_c}/messages" and r.method == "POST"
            ]
        )
        time.sleep(0.4)
        count_c_during = len(
            [
                r
                for r in server.requests
                if r.raw_path == f"/v1/chats/{chat_c}/messages" and r.method == "POST"
            ]
        )
        check(count_c_during == count_c_before, "message kind pause blocks other chats")
        wait_outbox_empty(driver, timeout=6)
        count_c_after = len(
            [
                r
                for r in server.requests
                if r.raw_path == f"/v1/chats/{chat_c}/messages" and r.method == "POST"
            ]
        )
        check(
            count_c_after == count_c_before + 1,
            "queued other-chat message sent after pause",
        )
        b_records = [
            record
            for record in server.requests
            if record.route == "send_message"
            and record.raw_path == f"/v1/chats/{chat_b}/messages"
        ]
        check(len(b_records) == 2, f"paused send retried once: {len(b_records)}")
        check(
            b_records[0].status == 429 and b_records[1].status == 201,
            "429 then success",
        )


def test_controller_terminal_chat_paths(driver_path: str) -> None:
    with controller_context(driver_path, dynamic_chat_ids=True) as (
        server,
        _ws_server,
        driver,
    ):
        wait_online(driver)

        expired = driver.request("open", subject="Expired", body="hello")["chat"][
            "chat_id"
        ]
        server.expired_chats.add(expired)
        sent = driver.request("send", chat_id=expired, body="expires")
        check(sent["ok"] is True, "enqueue before expiry")
        removed = driver.wait_event(
            lambda event: (
                event.get("type") == "chat_removed" and event.get("chat_id") == expired
            ),
            3,
            "expired removal",
        )
        check(removed["reason"] == "expired", "expired reason")
        check(
            all(
                chat["chat_id"] != expired for chat in driver.request("chats")["chats"]
            ),
            "expired chat removed",
        )
        status = wait_outbox_empty(driver)
        check(status["state"] == "online", "chat error keeps connection online")

        closed = driver.request("open", subject="Closed", body="hello")["chat"][
            "chat_id"
        ]
        server.mark_chat_closed(closed)
        sent_closed = driver.request("send", chat_id=closed, body="too late")
        client_closed = sent_closed["message"]["client_msg_id"]
        closed_event = driver.wait_event(
            lambda event: (
                event.get("type") == "chat_closed" and event.get("chat_id") == closed
            ),
            3,
            "chat closed transition",
        )
        check(closed_event["chat_id"] == closed, "chat closed signal")
        chats = {chat["chat_id"]: chat for chat in driver.request("chats")["chats"]}
        check(chats[closed]["status"] == "closed", "closed chat local state")
        wait_outbox_empty(driver, allow_failed=True)
        messages = get_messages(driver, closed)
        failed = [
            item for item in messages if item.get("client_msg_id") == client_closed
        ]
        check(
            len(failed) == 1 and failed[0]["state"] == "failed",
            f"failed row surfaced: {failed}",
        )
        check(
            failed[0]["error"]["code"] == "CHAT_CLOSED", f"failed error code: {failed}"
        )
        discarded = driver.request(
            "discard", chat_id=closed, client_msg_id=client_closed
        )
        check(discarded["ok"] is True, f"discard failed item: {discarded}")
        wait_outbox_empty(driver)

        unknown = driver.request("open", subject="Unknown", body="hello")["chat"][
            "chat_id"
        ]
        server.removed_chats.add(unknown)
        sent_unknown = driver.request("send", chat_id=unknown, body="gone")
        check(sent_unknown["ok"] is True, "enqueue before unknown removal")
        removed_unknown = driver.wait_event(
            lambda event: (
                event.get("type") == "chat_removed" and event.get("chat_id") == unknown
            ),
            3,
            "unknown removal",
        )
        check(removed_unknown["reason"] == "unknown", "unknown reason")
        check(
            all(
                chat["chat_id"] != unknown for chat in driver.request("chats")["chats"]
            ),
            "unknown chat removed",
        )


def test_controller_conflict_paths(driver_path: str) -> None:
    def configure_conflict(server: FakeKelpieServer, _ws_server: FakeWsServer) -> None:
        server.override(
            "POST",
            r"/v1/devices/register",
            FakeResponse(
                409, {"error": {"code": "DEVICE_KEY_CONFLICT", "message": "conflict"}}
            ),
        )

    with controller_context(driver_path, configure=configure_conflict) as (
        server,
        ws_server,
        driver,
    ):
        driver.wait_state("conflict", 5)
        status = get_status(driver)
        check(status["state"] == "conflict", "conflict state")
        check(
            status["last_error"]["code"] == "DEVICE_KEY_CONFLICT", "conflict last error"
        )
        registers = [record for record in server.requests if record.route == "register"]
        check(len(registers) == 1, "conflict does not retry registration")
        check(len(ws_server.handshake_requests) == 0, "conflict never connects WS")
        time.sleep(0.3)
        check(
            len([record for record in server.requests if record.route == "register"])
            == 1,
            "no registration retry loop",
        )
        retry = driver.request("register")
        check(
            retry["ok"] is False and retry["error"]["code"] == "DEVICE_KEY_CONFLICT",
            "conflict stays terminal",
        )


def test_controller_revoked_http_and_wss_terminal_paths(driver_path: str) -> None:
    # HTTP 403 DEVICE_REVOKED fails the outbox item and stops all traffic.
    with controller_context(
        driver_path, pre_registered=True, dynamic_chat_ids=True
    ) as (
        server,
        ws_server,
        driver,
    ):
        wait_online(driver)
        chat_id = driver.request("open", subject="Revoke", body="hello")["chat"][
            "chat_id"
        ]
        sent = driver.request("send", chat_id=chat_id, body="will be revoked")
        client_id = sent["message"]["client_msg_id"]
        server.revoked = True
        driver.wait_state("revoked", 3)
        status = get_status(driver)
        check(status["state"] == "revoked", "revoked state")
        check(status["last_error"]["code"] == "DEVICE_REVOKED", "revoked last error")
        wait_until(
            lambda: len(ws_server.live_connections()) == 0, 3, "socket closed on revoke"
        )
        outbox = driver.request("outbox")["items"]
        check(
            len(outbox) == 1 and outbox[0]["state"] == "failed",
            f"outbox failed on revoke: {outbox}",
        )
        check(outbox[0]["client_msg_id"] == client_id, "revoked outbox item id")
        check(outbox[0]["last_error_code"] == "DEVICE_REVOKED", "revoked outbox code")
        request_count = len(server.requests)
        time.sleep(0.3)
        check(len(server.requests) == request_count, "no traffic after revocation")
        rejected = driver.request("send", chat_id=chat_id, body="again")
        check(rejected["ok"] is False, "send rejected after revoke")
        check(rejected["error"]["code"] == "DEVICE_REVOKED", "local revoked error")

    # WSS handshake 403 falls back to one signed probe and is terminal when revoked.
    def configure_revoked(server: FakeKelpieServer, ws_server: FakeWsServer) -> None:
        server.revoked = True
        ws_server.revoked = True

    with controller_context(
        driver_path, pre_registered=True, configure=configure_revoked
    ) as (
        server,
        ws_server,
        driver,
    ):
        driver.wait_state("revoked", 5)
        status = get_status(driver)
        check(
            status["last_error"]["code"] == "DEVICE_REVOKED",
            f"WSS revoked error: {status}",
        )
        check(len(ws_server.handshake_requests) == 1, "one WS handshake attempt")
        check(
            ws_server.handshake_requests[0]["status"] == 403, "WSS handshake status 403"
        )
        probes = [record for record in server.requests if record.route == "list_chats"]
        check(len(probes) == 1, f"one signed probe: {len(probes)}")
        check(probes[0].status == 403, "probe status 403")
        time.sleep(0.3)
        check(len(ws_server.handshake_requests) == 1, "no WS reconnect after revoked")
        check(
            len([record for record in server.requests if record.route == "list_chats"])
            == 1,
            "no extra HTTP probes",
        )


def test_controller_create_policy_no_blind_retry(driver_path: str) -> None:
    with controller_context(driver_path, dynamic_chat_ids=True, timeout_ms=400) as (
        server,
        _ws_server,
        driver,
    ):
        wait_online(driver)
        server.override(
            "POST",
            r"/v1/chats",
            FakeResponse(
                201,
                {
                    "chat": default_chat(DEFAULT_CHAT_ID, "slow"),
                    "message": default_message(DEFAULT_CHAT_ID, "first"),
                },
                delay_seconds=1.0,
            ),
        )
        first = driver.request("open", subject="Slow", body="create once", timeout=3)
        check(first["ok"] is False, f"slow create must error: {first}")
        check(first["error"]["code"] == "AMBIGUOUS_CREATE", f"ambiguous code: {first}")
        creates = [
            record for record in server.requests if record.route == "create_chat"
        ]
        check(len(creates) == 1, "no blind create retry after timeout")
        assert creates[0].json_body is not None
        first_client_id = str(creates[0].json_body.get("client_msg_id"))
        first_nonce = creates[0].nonce

        second = driver.request("open", subject="Slow", body="create once", timeout=5)
        check(second["ok"] is True, f"manual retry succeeds: {second}")
        creates = [
            record for record in server.requests if record.route == "create_chat"
        ]
        check(len(creates) == 2, "manual retry sends one more request")
        assert creates[1].json_body is not None
        check(
            creates[1].json_body.get("client_msg_id") == first_client_id,
            "manual retry reuses pending create key",
        )
        check(creates[1].nonce != first_nonce, "manual retry uses fresh nonce")

        server.override(
            "POST",
            r"/v1/chats",
            FakeResponse(
                502, {"error": {"code": "FLUXER_ERROR", "message": "upstream"}}
            ),
        )
        third = driver.request(
            "open",
            subject="Safe",
            body="retry once",
            include_system_info=True,
            timeout=5,
        )
        check(third["ok"] is True, f"safe create retries once: {third}")
        creates = [
            record for record in server.requests if record.route == "create_chat"
        ]
        check(len(creates) == 4, f"expected safe retry pair: {len(creates)}")
        assert creates[2].json_body is not None and creates[3].json_body is not None
        check(
            creates[2].status == 502 and creates[3].status == 201, "safe retry statuses"
        )
        check(
            creates[2].json_body.get("client_msg_id")
            == creates[3].json_body.get("client_msg_id"),
            "safe retry reuses client_msg_id",
        )
        check(creates[2].nonce != creates[3].nonce, "safe retry uses fresh nonce")
        system_info = creates[3].json_body.get("system_info")
        check(isinstance(system_info, dict), f"system_info included: {system_info}")
        if isinstance(system_info, dict):
            check(
                system_info.get("os_version") == "Devario OS test",
                "system_info os_version",
            )
            check(system_info.get("kernel") == "6.12-test", "system_info kernel")
            check(
                system_info.get("app_version") == APP_VERSION, "system_info app_version"
            )


def test_b9_s3_worker_upload_download_cancel_and_expired(s3_driver: str) -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        root = Path(temp_dir)
        with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
            payload_bytes = b"kelpie attachment probe\n" * 12000
            upload_file = root / "probe file.txt"
            upload_file.write_bytes(payload_bytes)
            presigned = server.presign_attachment(
                filename="probe file.txt",
                size_bytes=len(payload_bytes),
                content_type="text/plain",
            )
            att_id = presigned["attachment_id"]
            upload_url = presigned["upload_url"]

            # Plain HTTP must be rejected unless the localhost test override is on.
            rc, out = run_s3_driver(
                s3_driver,
                "upload",
                "--url",
                upload_url,
                "--file",
                str(upload_file),
                "--content-type",
                "text/plain",
                "--size",
                str(len(payload_bytes)),
            )
            check(rc == 1 and out["kind"] == "invalid_url", f"http rejected: {out}")
            check(not server.requests, "rejected URL must not touch the server")

            rc, out = run_s3_driver(
                s3_driver,
                "upload",
                "--url",
                upload_url,
                "--file",
                str(upload_file),
                "--content-type",
                "text/plain",
                "--size",
                str(len(payload_bytes)),
                "--allow-insecure-http",
            )
            check(rc == 0 and out["ok"] is True, f"upload ok: {out}")
            check(out["bytes"] == len(payload_bytes), f"upload bytes: {out}")
            check(out["progress_events"] >= 1, f"upload progress: {out}")
            check(
                server.s3_objects.get(att_id) == payload_bytes, "uploaded bytes stored"
            )
            upload_records = [r for r in server.requests if r.route == "s3_upload"]
            check(
                len(upload_records) == 1, f"s3 upload requests: {len(upload_records)}"
            )
            record = upload_records[0]
            check(record.method == "PUT", "s3 upload uses PUT")
            check(
                record.headers.get("content-type") == "text/plain",
                f"exact content type: {record.headers}",
            )
            for forbidden in (
                "x-device-id",
                "x-signature",
                "x-nonce",
                "x-timestamp",
                "authorization",
                "cookie",
            ):
                check(
                    forbidden not in record.headers,
                    f"no {forbidden} header on S3 upload",
                )

            # Wrong Content-Type must be rejected by the presigned endpoint.
            wrong = server.presign_attachment(
                filename="wrong.txt",
                size_bytes=len(payload_bytes),
                content_type="text/plain",
            )
            rc, out = run_s3_driver(
                s3_driver,
                "upload",
                "--url",
                wrong["upload_url"],
                "--file",
                str(upload_file),
                "--content-type",
                "text/x-log",
                "--size",
                str(len(payload_bytes)),
                "--allow-insecure-http",
            )
            check(
                rc == 1 and out["kind"] == "http" and out["http_status"] == 403,
                f"wrong type rejected: {out}",
            )
            check(
                wrong["attachment_id"] not in server.s3_objects, "wrong type not stored"
            )

            # Download to a sanitized cache path with 0700/0600 modes and .part rename.
            server.s3_download_delay = 0.4
            cache_root = root / "cache"
            download_args = [
                "download",
                "--url",
                server.s3_object_url(att_id),
                "--cache-root",
                str(cache_root),
                "--attachment-id",
                att_id,
                "--name",
                "weird name?.txt",
                "--allow-insecure-http",
            ]
            proc = subprocess.Popen(
                [s3_driver, *download_args],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            part_path = cache_root / att_id / "weird_name_.txt.part"
            wait_until(lambda: part_path.exists(), 5, "download .part file appears")
            check(
                stat.S_IMODE(part_path.stat().st_mode) == 0o600, "part file mode 0600"
            )
            stdout, stderr = proc.communicate(timeout=15)
            check(proc.returncode == 0, f"download rc: {stdout} {stderr}")
            out = json.loads(stdout.strip().splitlines()[-1])
            check(
                out["ok"] is True and out["outcome"] == "download_ok",
                f"download outcome: {out}",
            )
            final_path = cache_root / att_id / "weird_name_.txt"
            check(Path(out["path"]) == final_path, f"download path: {out}")
            check(final_path.read_bytes() == payload_bytes, "downloaded bytes match")
            check(not part_path.exists(), "part file renamed away")
            check(
                stat.S_IMODE(final_path.stat().st_mode) == 0o600,
                "cached file mode 0600",
            )
            check(
                stat.S_IMODE((cache_root / att_id).stat().st_mode) == 0o700,
                "attachment dir mode 0700",
            )
            check(
                stat.S_IMODE(cache_root.stat().st_mode) == 0o700, "cache root mode 0700"
            )
            server.s3_download_delay = 0.0
            download_records = [r for r in server.requests if r.route == "s3_object"]
            check(len(download_records) == 1, "one S3 object GET")
            for forbidden in (
                "x-device-id",
                "x-signature",
                "x-nonce",
                "x-timestamp",
                "authorization",
                "cookie",
            ):
                check(
                    forbidden not in download_records[0].headers,
                    f"no {forbidden} header on S3 GET",
                )

            # Deleted object -> 404 not_found, no stale temp file left behind.
            server.delete_s3_object(att_id)
            missing_root = root / "missing-cache"
            rc, out = run_s3_driver(
                s3_driver,
                "download",
                "--url",
                server.s3_object_url(att_id),
                "--cache-root",
                str(missing_root),
                "--attachment-id",
                att_id,
                "--name",
                "probe.txt",
                "--allow-insecure-http",
            )
            check(
                rc == 1 and out["kind"] == "not_found" and out["http_status"] == 404,
                f"404 download: {out}",
            )
            check(
                not (missing_root / att_id / "probe.txt").exists(),
                "404 leaves no final file",
            )
            check(
                not (missing_root / att_id / "probe.txt.part").exists(),
                "404 leaves no part file",
            )

            # Cancel before/during transfer aborts without any cleanup call.
            big_bytes = b"z" * (512 * 1024)
            big_file = root / "big.txt"
            big_file.write_bytes(big_bytes)
            big = server.presign_attachment(
                filename="big.txt", size_bytes=len(big_bytes), content_type="text/plain"
            )
            before = len(server.requests)
            rc, out = run_s3_driver(
                s3_driver,
                "upload",
                "--url",
                big["upload_url"],
                "--file",
                str(big_file),
                "--content-type",
                "text/plain",
                "--size",
                str(len(big_bytes)),
                "--allow-insecure-http",
                "--cancel-immediately",
            )
            check(rc == 1 and out["kind"] == "aborted", f"cancel aborted: {out}")
            check(
                big["attachment_id"] not in server.s3_objects,
                "cancelled upload stored nothing",
            )
            cancel_requests = server.requests[before:]
            check(
                all(r.method != "DELETE" for r in cancel_requests),
                "no cleanup call on cancel",
            )
            check(
                not any(r.route == "s3_upload" for r in cancel_requests),
                "cancelled before network",
            )

            # Cancel during a slow upload aborts mid-transfer; the partial object
            # is dropped as an orphan with no cleanup request.
            server.s3_upload_read_delay = 0.02
            slow = server.presign_attachment(
                filename="slow.txt",
                size_bytes=len(big_bytes),
                content_type="text/plain",
            )
            before = len(server.requests)
            rc, out = run_s3_driver(
                s3_driver,
                "upload",
                "--url",
                slow["upload_url"],
                "--file",
                str(big_file),
                "--content-type",
                "text/plain",
                "--size",
                str(len(big_bytes)),
                "--allow-insecure-http",
                "--cancel-on-progress",
            )
            server.s3_upload_read_delay = 0.0
            check(rc == 1 and out["kind"] == "aborted", f"mid-upload cancel: {out}")
            check(out["progress_events"] >= 1, f"cancel saw progress: {out}")
            check(
                slow["attachment_id"] not in server.s3_objects,
                "aborted upload stored no object",
            )
            cancel_requests = server.requests[before:]
            check(
                all(r.method != "DELETE" for r in cancel_requests),
                "no cleanup call on mid-upload cancel",
            )


def test_b9_dbus_attachment_lifecycle(
    daemon_path: str, ctl_path: str, s3_driver: str
) -> None:
    if find_machine_id() is None:
        return

    def configure(server: FakeKelpieServer, _ws_server: FakeWsServer) -> None:
        opening = default_message(
            DEFAULT_CHAT_ID,
            "attachment lifecycle chat",
            message_id=server.next_message_id(),
        )
        server.add_chat(default_chat(DEFAULT_CHAT_ID, "Attachments"), [opening])

    with DaemonHarness(daemon_path, configure=configure) as h:
        h.wait_online(ctl_path)
        with tempfile.TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            data = b"attachment lifecycle payload\n" * 200
            file_path = root / "life cycle?.log"
            file_path.write_bytes(data)

            created = require_ok(
                bus_call(
                    h.address,
                    "CreateAttachment",
                    "ssts",
                    DEFAULT_CHAT_ID,
                    "life cycle?.log",
                    str(len(data)),
                    "text/x-log",
                ),
                "CreateAttachment",
            )
            att_id = str(created.get("attachment_id", ""))
            check(att_id.startswith("att_"), f"created attachment id: {created}")
            check(created.get("content_type") == "text/x-log", "created content type")
            upload_url = str(created.get("upload_url", ""))
            check(upload_url.startswith(h.server.base_url), f"upload url: {upload_url}")
            rc, out = run_s3_driver(
                s3_driver,
                "upload",
                "--url",
                upload_url,
                "--file",
                str(file_path),
                "--content-type",
                "text/x-log",
                "--size",
                str(len(data)),
                "--allow-insecure-http",
            )
            check(rc == 0 and out["ok"] is True, f"daemon upload: {out}")

            sent = require_ok(
                bus_call(
                    h.address,
                    "SendMessage",
                    "ssas",
                    DEFAULT_CHAT_ID,
                    "",
                    "1",
                    att_id,
                ),
                "SendMessage with attachment",
            )
            check(
                sent["message"].get("state") == "pending",
                f"pending attachment send: {sent}",
            )
            wait_until(
                lambda: (
                    json.loads(ctl(ctl_path, h.env, "status", "--json").stdout).get(
                        "outbox"
                    )
                    == {"pending": 0, "failed": 0}
                ),
                5,
                "attachment send drained",
            )

            def confirmed_attachment_message() -> dict[str, Any] | None:
                result = bus_call(
                    h.address, "GetMessages", "ssu", DEFAULT_CHAT_ID, "", "0"
                )
                for message in result.get("result", {}).get("messages", []):
                    if message.get("direction") == "user" and message.get(
                        "attachments"
                    ):
                        return cast(dict[str, Any], message)
                return None

            message = confirmed_attachment_message()
            if message is None:
                raise AssertionError("confirmed message with attachment appears")
            attachments = message.get("attachments", [])
            check(len(attachments) == 1, f"message attachments: {attachments}")
            check(attachments[0].get("id") == att_id, "message attachment id")
            check(
                attachments[0].get("name") == "life_cycle_.log",
                f"sanitized name: {attachments[0]}",
            )
            check(
                attachments[0].get("size_bytes") == len(data), "message attachment size"
            )
            check(
                attachments[0].get("content_type") == "text/x-log",
                "message attachment type",
            )
            check(attachments[0].get("url") == "", "own attachment url stripped")
            send_record = next(
                r
                for r in h.server.requests
                if r.route == "send_message"
                and r.json_body
                and r.json_body.get("attachment_ids") == [att_id]
            )
            if send_record.json_body is None:
                raise AssertionError("send record missing JSON body")
            check(
                send_record.json_body.get("body") == "",
                "empty body with attachment allowed",
            )
            check(h.server.s3_objects.get(att_id) == data, "foreign upload bytes match")

            own_url = require_ok(
                bus_call(h.address, "GetAttachmentUrl", "ss", DEFAULT_CHAT_ID, att_id),
                "GetAttachmentUrl",
            )
            own_download_url = str(own_url.get("url", ""))
            check(own_download_url.startswith(h.server.base_url), f"own url: {own_url}")
            cache_root = root / "cache"
            rc, out = run_s3_driver(
                s3_driver,
                "download",
                "--url",
                own_download_url,
                "--cache-root",
                str(cache_root),
                "--attachment-id",
                att_id,
                "--name",
                "life_cycle_.log",
                "--allow-insecure-http",
            )
            check(
                rc == 0 and out["outcome"] == "download_ok", f"own re-download: {out}"
            )
            check(Path(out["path"]).read_bytes() == data, "re-download bytes match")

            # Never-uploaded attachment id: message fails terminally, no retry loop.
            ghost = require_ok(
                bus_call(
                    h.address,
                    "CreateAttachment",
                    "ssts",
                    DEFAULT_CHAT_ID,
                    "ghost.txt",
                    "5",
                    "text/plain",
                ),
                "CreateAttachment ghost",
            )
            ghost_id = str(ghost["attachment_id"])
            before_sends = len(h.server.requests)
            ghost_send = require_ok(
                bus_call(
                    h.address,
                    "SendMessage",
                    "ssas",
                    DEFAULT_CHAT_ID,
                    "ghost",
                    "1",
                    ghost_id,
                ),
                "SendMessage ghost",
            )
            check(ghost_send["message"].get("state") == "pending", "ghost queued")
            wait_until(
                lambda: (
                    json.loads(ctl(ctl_path, h.env, "status", "--json").stdout)
                    .get("outbox", {})
                    .get("failed")
                    == 1
                ),
                5,
                "ghost outbox failed",
            )
            ghost_messages = bus_call(
                h.address, "GetMessages", "ssu", DEFAULT_CHAT_ID, "", "0"
            )
            failed_rows = [
                m
                for m in ghost_messages["result"]["messages"]
                if m.get("client_msg_id") == ghost_send["message"].get("client_msg_id")
            ]
            check(
                len(failed_rows) == 1 and failed_rows[0].get("state") == "failed",
                f"ghost failed row: {failed_rows}",
            )
            check(
                failed_rows[0].get("error", {}).get("code") == "INVALID_BODY",
                f"ghost error code: {failed_rows[0]}",
            )
            time.sleep(0.3)
            ghost_sends = [
                r
                for r in h.server.requests[before_sends:]
                if r.route == "send_message"
                and r.json_body
                and r.json_body.get("attachment_ids") == [ghost_id]
            ]
            check(
                len(ghost_sends) == 1,
                f"no retry loop for failed attachment send: {len(ghost_sends)}",
            )

            # Local validation rejects oversize and bad content types before network.
            requests_before = len(h.server.requests)
            oversize = bus_call(
                h.address,
                "CreateAttachment",
                "ssts",
                DEFAULT_CHAT_ID,
                "big.txt",
                str(10 * 1024 * 1024 + 1),
                "text/plain",
            )
            check(oversize.get("ok") is False, f"oversize error: {oversize}")
            check(
                oversize["error"]["code"] == "ATTACHMENT_TOO_LARGE",
                f"oversize code: {oversize}",
            )
            bad_type = bus_call(
                h.address,
                "CreateAttachment",
                "ssts",
                DEFAULT_CHAT_ID,
                "x.gif",
                "10",
                "image/gif",
            )
            check(
                bad_type.get("ok") is False
                and bad_type["error"]["code"] == "INVALID_BODY",
                f"bad type: {bad_type}",
            )
            check(
                len(h.server.requests) == requests_before,
                "local attachment validation makes no HTTP requests",
            )

            # Server-side 413 and 400 are surfaced through the D-Bus envelope.
            h.server.override(
                "POST",
                rf"/v1/chats/{DEFAULT_CHAT_ID}/attachments",
                h.server.error_response(413, "ATTACHMENT_TOO_LARGE", "too large"),
            )
            server_413 = bus_call(
                h.address,
                "CreateAttachment",
                "ssts",
                DEFAULT_CHAT_ID,
                "x.txt",
                "10",
                "text/plain",
            )
            check(
                server_413.get("ok") is False
                and server_413["error"]["code"] == "ATTACHMENT_TOO_LARGE",
                f"server 413: {server_413}",
            )
            h.server.override(
                "POST",
                rf"/v1/chats/{DEFAULT_CHAT_ID}/attachments",
                h.server.error_response(400, "INVALID_BODY", "bad attachment"),
            )
            server_400 = bus_call(
                h.address,
                "CreateAttachment",
                "ssts",
                DEFAULT_CHAT_ID,
                "x.txt",
                "10",
                "text/plain",
            )
            check(
                server_400.get("ok") is False
                and server_400["error"]["code"] == "INVALID_BODY",
                f"server 400: {server_400}",
            )

            # Expired object: presign still succeeds, download gets 404 -> expired.
            h.server.delete_s3_object(att_id)
            expired_url = require_ok(
                bus_call(h.address, "GetAttachmentUrl", "ss", DEFAULT_CHAT_ID, att_id),
                "GetAttachmentUrl expired",
            )
            expired_cache = root / "expired-cache"
            rc, out = run_s3_driver(
                s3_driver,
                "download",
                "--url",
                str(expired_url.get("url", "")),
                "--cache-root",
                str(expired_cache),
                "--attachment-id",
                att_id,
                "--name",
                "life_cycle_.log",
                "--allow-insecure-http",
            )
            check(
                rc == 1 and out["kind"] == "not_found" and out["http_status"] == 404,
                f"expired download: {out}",
            )

            # Staff attachment metadata keeps its Fluxer media-proxy URL through SQLite.
            staff_data = b"staff attachment payload"
            staff_att_id = "att_" + "b" * 32
            h.server.presign_attachment(
                filename="staff.log",
                size_bytes=len(staff_data),
                content_type="text/plain",
                attachment_id=staff_att_id,
            )
            h.server.s3_objects[staff_att_id] = staff_data
            initial_staff_url = (
                f"{h.server.base_url}/s3/object/{staff_att_id}?X-Amz-Signature=old"
            )
            staff_message = default_message(
                DEFAULT_CHAT_ID,
                "staff file attached",
                direction="staff",
                author="Support · Ada",
                message_id=h.server.next_message_id(),
                attachments=[
                    {
                        "id": staff_att_id,
                        "name": "staff.log",
                        "size_bytes": len(staff_data),
                        "content_type": "text/plain",
                        "url": initial_staff_url,
                    }
                ],
            )
            h.server.add_message(DEFAULT_CHAT_ID, staff_message)
            synced = require_ok(
                bus_call(h.address, "SyncChat", "s", DEFAULT_CHAT_ID),
                "SyncChat staff attachment",
            )
            check(synced["new_messages"] == 1, f"staff attachment sync: {synced}")
            staff_page = bus_call(
                h.address, "GetMessages", "ssu", DEFAULT_CHAT_ID, "", "0"
            )
            staff_rows = [
                m
                for m in staff_page["result"]["messages"]
                if m.get("id") == staff_message["id"]
            ]
            check(len(staff_rows) == 1, "staff message cached")
            staff_attachments = staff_rows[0].get("attachments", [])
            check(
                len(staff_attachments) == 1, f"staff attachments: {staff_attachments}"
            )
            staff_url = str(staff_attachments[0].get("url", ""))
            check(
                staff_url == initial_staff_url,
                f"staff url preserved across SQLite: {staff_attachments[0]}",
            )

            # Refreshing history via SyncChat must pick up a changed staff URL
            # without counting the existing message as new.
            refreshed_staff_url = (
                f"{h.server.s3_object_url(staff_att_id)}&X-Amz-Date=refresh"
            )
            staff_message["attachments"][0]["url"] = refreshed_staff_url
            resynced = require_ok(
                bus_call(h.address, "SyncChat", "s", DEFAULT_CHAT_ID),
                "SyncChat refreshed staff URL",
            )
            check(
                resynced["new_messages"] == 0,
                f"URL refresh is not a new message: {resynced}",
            )
            staff_page_after = bus_call(
                h.address, "GetMessages", "ssu", DEFAULT_CHAT_ID, "", "0"
            )
            staff_rows_after = [
                m
                for m in staff_page_after["result"]["messages"]
                if m.get("id") == staff_message["id"]
            ]
            check(len(staff_rows_after) == 1, "staff message still cached once")
            staff_url = str(staff_rows_after[0]["attachments"][0].get("url", ""))
            check(
                staff_url == refreshed_staff_url,
                f"staff url refreshed in cache: {staff_rows_after[0]}",
            )
            rc, out = run_s3_driver(
                s3_driver,
                "download",
                "--url",
                staff_url,
                "--cache-root",
                str(root / "staff-cache"),
                "--attachment-id",
                staff_att_id,
                "--name",
                "staff.log",
                "--allow-insecure-http",
            )
            check(rc == 0 and out["outcome"] == "download_ok", f"staff download: {out}")
            check(
                Path(out["path"]).read_bytes() == staff_data,
                "staff download bytes match",
            )


class LineProcess:
    def __init__(self, args: list[str], env: dict[str, str]) -> None:
        self.proc = subprocess.Popen(
            args,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
            env=env,
        )
        self.events: list[dict[str, Any]] = []
        self.stderr_lines: list[str] = []
        self._condition = threading.Condition()
        self._stdout_thread = threading.Thread(target=self._read_stdout, daemon=True)
        self._stderr_thread = threading.Thread(target=self._read_stderr, daemon=True)
        self._stdout_thread.start()
        self._stderr_thread.start()

    def _read_stdout(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            line = line.strip()
            if not line:
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            if not isinstance(event, dict):
                continue
            with self._condition:
                self.events.append(event)
                self._condition.notify_all()

    def _read_stderr(self) -> None:
        assert self.proc.stderr is not None
        for line in self.proc.stderr:
            self.stderr_lines.append(line.rstrip("\n"))

    def stderr_text(self) -> str:
        return "\n".join(self.stderr_lines)

    def mark(self) -> int:
        with self._condition:
            return len(self.events)

    def send(self, payload: dict[str, Any]) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(payload, separators=(",", ":")) + "\n")
        self.proc.stdin.flush()

    def send_line(self, line: str) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(line + "\n")
        self.proc.stdin.flush()

    def wait_event(
        self,
        predicate: Callable[[dict[str, Any]], bool],
        timeout: float = 5.0,
        description: str = "",
        since: int = 0,
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        with self._condition:
            while True:
                for event in self.events[since:]:
                    if predicate(event):
                        return event
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError(
                        f"timed out waiting for {description or 'event'}; "
                        f"events={self.events[since:]}; stderr={self.stderr_text()}"
                    )
                self._condition.wait(remaining)

    def close(self, quit_line: str | None = None) -> None:
        if self.proc.poll() is None:
            try:
                if quit_line is not None:
                    self.send_line(quit_line)
                    self.proc.wait(timeout=3)
                else:
                    self.proc.terminate()
                    self.proc.wait(timeout=3)
            except Exception:  # noqa: BLE001
                self.proc.kill()
                self.proc.wait(timeout=3)
        self._stdout_thread.join(timeout=2)
        self._stderr_thread.join(timeout=2)


def notification_interpreter() -> str | None:
    """Interpreter that can run the fake notification service (needs gi + dbus)."""
    for candidate in ("/usr/bin/python3", sys.executable):
        if not candidate or not Path(candidate).is_file():
            continue
        probe = subprocess.run(
            [candidate, "-c", "import gi, dbus"],
            capture_output=True,
            timeout=30,
            check=False,
        )
        if probe.returncode == 0:
            return candidate
    return None


def test_b10_notifications(notification_driver: str, python: str) -> None:
    chat_a = "dvr_aaaaaaaaaaaaaaaaaaaaaaaaaa"
    chat_b = "dvr_bbbbbbbbbbbbbbbbbbbbbbbbbb"
    chat_c = "dvr_cccccccccccccccccccccccccc"
    chat_d = "dvr_dddddddddddddddddddddddddd"
    with private_bus() as (_bus_proc, env, _address):
        script = Path(__file__).resolve().parent / "fake_notifications.py"
        fake = LineProcess([python, str(script)], env)
        driver: LineProcess | None = None
        try:
            fake.wait_event(
                lambda event: event.get("event") == "ready",
                description="fake notification service ready",
            )
            driver = LineProcess([notification_driver], env)
            driver.wait_event(
                lambda event: event.get("type") == "ready",
                description="notification driver ready",
            )

            def notify(
                chat_id: str, author: str, body: str
            ) -> tuple[dict[str, Any], dict[str, Any]]:
                assert driver is not None
                driver_mark = driver.mark()
                fake_mark = fake.mark()
                driver.send(
                    {
                        "cmd": "notify",
                        "chat_id": chat_id,
                        "author": author,
                        "body": body,
                    }
                )
                result = driver.wait_event(
                    lambda event: event.get("type") == "notified",
                    description="notify result",
                    since=driver_mark,
                )
                check(
                    result.get("ok") is True,
                    f"notify failed: {result}; driver stderr={driver.stderr_text()}",
                )
                call = fake.wait_event(
                    lambda event: event.get("event") == "notify",
                    description="Notify call",
                    since=fake_mark,
                )
                return result, call

            result, note = notify(chat_a, "Support · Ada", "Hello\n\nworld")
            check(result.get("ok") is True, f"notify ok: {result}")
            record = note["record"]
            check(record["app_name"] == "Kelpie - Support", "notification app name")
            check(record["app_icon"] == "org.devario.Kelpie", "notification icon")
            check(record["summary"] == "Community reply", "notification summary")
            check(
                record["body"] == "Support · Ada: Hello world",
                f"notification body: {record['body']!r}",
            )
            check(record["actions"] == ["default", "Open"], "notification actions")
            check(
                record["hints"] == {"desktop-entry": "org.devario.Kelpie"},
                f"notification hints: {record['hints']!r}",
            )
            check(record["expire_timeout"] == -1, "notification expire timeout")
            check(record["replaces_id"] == 0, "first notification has no replace id")
            first_id = int(note["id"])
            check(first_id > 0, "first notification id")

            result, note = notify(chat_a, "Support · Ada", "Second message")
            check(result.get("ok") is True, "replace notify ok")
            check(note["record"]["replaces_id"] == first_id, "replacement uses old id")
            check(int(note["id"]) == first_id, "replacement keeps server id")

            long_body = "x" * 240 + "\nsecond line"
            result, note = notify(chat_b, "Support", long_body)
            check(result.get("ok") is True, "long body notify ok")
            body_text = note["record"]["body"]
            check(len(body_text) <= 200, f"body truncated: {len(body_text)}")
            check(body_text.endswith("…"), "truncated body ends with ellipsis")
            check("\n" not in body_text, "newlines collapsed in notification body")
            check(note["record"]["replaces_id"] == 0, "chat B starts unreplaced")
            second_id = int(note["id"])

            driver_mark = driver.mark()
            fake.send_line(f"action {first_id} default")
            action = driver.wait_event(
                lambda event: event.get("type") == "action",
                description="ActionInvoked callback",
                since=driver_mark,
            )
            check(action.get("chat_id") == chat_a, f"action selects chat: {action}")

            result, note = notify(chat_a, "Support", "after action")
            check(result.get("ok") is True, "notify after action ok")
            check(
                note["record"]["replaces_id"] == 0,
                "acted notification is forgotten",
            )

            driver_mark = driver.mark()
            fake_mark = fake.mark()
            driver.send({"cmd": "dismiss", "chat_id": chat_b})
            dismissed = driver.wait_event(
                lambda event: event.get("type") == "dismissed",
                description="dismiss result",
                since=driver_mark,
            )
            check(dismissed.get("ok") is True, f"dismiss ok: {dismissed}")
            closed_call = fake.wait_event(
                lambda event: (
                    event.get("event") == "close" and event.get("id") == second_id
                ),
                description="CloseNotification for chat B",
                since=fake_mark,
            )
            check(closed_call.get("id") == second_id, "closed chat B notification")

            result, note = notify(chat_b, "Support", "after dismiss")
            check(result.get("ok") is True, "notify after dismiss ok")
            check(
                note["record"]["replaces_id"] == 0,
                "dismissed notification is forgotten",
            )

            result, note = notify(chat_c, "Support", "server closes")
            check(result.get("ok") is True, "chat C notify ok")
            third_id = int(note["id"])
            driver_mark = driver.mark()
            fake.send_line(f"close {third_id} 2")
            closed = driver.wait_event(
                lambda event: event.get("type") == "closed",
                description="NotificationClosed callback",
                since=driver_mark,
            )
            check(
                closed.get("id") == third_id and closed.get("reason") == 2,
                f"closed signal: {closed}",
            )
            result, note = notify(chat_c, "Support", "after server close")
            check(result.get("ok") is True, "notify after server close ok")
            check(
                note["record"]["replaces_id"] == 0,
                "server-closed notification is forgotten",
            )

            _result_a, note_a = notify(chat_a, "Support", "dismiss all A")
            _result_d, note_d = notify(chat_d, "Support", "dismiss all D")
            id_a = int(note_a["id"])
            id_d = int(note_d["id"])
            driver_mark = driver.mark()
            fake_mark = fake.mark()
            driver.send({"cmd": "dismiss_all"})
            driver.wait_event(
                lambda event: event.get("type") == "dismissed_all",
                description="dismiss all result",
                since=driver_mark,
            )
            fake.wait_event(
                lambda event: event.get("event") == "close" and event.get("id") == id_a,
                description="CloseNotification for A",
                since=fake_mark,
            )
            fake.wait_event(
                lambda event: event.get("event") == "close" and event.get("id") == id_d,
                description="CloseNotification for D",
                since=fake_mark,
            )
        finally:
            if driver is not None:
                driver.close(json.dumps({"cmd": "quit"}, separators=(",", ":")))
            fake.close("quit")


def find_machine_id() -> str | None:
    machine_id_path = Path("/etc/machine-id")
    if not machine_id_path.is_file():
        return None
    machine_id = machine_id_path.read_text(encoding="ascii").strip().lower()
    return machine_id if re.fullmatch(r"[0-9a-f]{32}", machine_id) else None


@contextmanager
def private_bus() -> Generator[
    tuple[subprocess.Popen[str], dict[str, str], str], None, None
]:
    with tempfile.TemporaryDirectory() as directory:
        address = f"unix:path={Path(directory) / 'system-bus'}"
        env = os.environ.copy()
        env["DBUS_SYSTEM_BUS_ADDRESS"] = address
        env["DBUS_SESSION_BUS_ADDRESS"] = address
        proc = subprocess.Popen(
            ["dbus-daemon", "--session", "--nofork", f"--address={address}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        try:
            wait_until(
                lambda: (
                    subprocess.run(
                        ["busctl", f"--address={address}", "list"],
                        capture_output=True,
                        timeout=2,
                        check=False,
                    ).returncode
                    == 0
                ),
                5,
                "private bus ready",
            )
            yield proc, env, address
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=3)


def ctl(
    ctl_path: str, env: dict[str, str], *args: str, stdin: str | None = None
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [ctl_path, *args],
        input=stdin,
        capture_output=True,
        text=True,
        env=env,
        timeout=15,
        check=False,
    )


def require_ok(envelope: dict[str, Any], label: str) -> dict[str, Any]:
    check(envelope.get("ok") is True, f"{label}: {envelope}")
    result = envelope.get("result")
    if not isinstance(result, dict):
        raise TypeError(f"{label} missing result object: {envelope}")
    return result


def bus_call(
    address: str,
    method: str,
    signature: str | None = None,
    *args: str,
) -> dict[str, Any]:
    cmd = [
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
        cmd.append(signature)
        cmd.extend(args)
    result = subprocess.run(
        cmd, capture_output=True, text=True, timeout=10, check=False
    )
    check(result.returncode == 0, f"busctl {method} failed: {result.stderr}")
    payload = json.loads(result.stdout)
    check(
        isinstance(payload, dict) and payload.get("type") == "s",
        f"busctl {method} reply shape: {result.stdout}",
    )
    data = payload.get("data", [])
    check(isinstance(data, list) and len(data) == 1, f"busctl {method} data: {payload}")
    envelope = json.loads(data[0])
    check(isinstance(envelope, dict), f"busctl {method} envelope: {envelope}")
    return envelope


class SignalMonitor:
    def __init__(self, env: dict[str, str]) -> None:
        self.lines: list[str] = []
        self.condition = threading.Condition()
        self.proc = subprocess.Popen(
            [
                "stdbuf",
                "-oL",
                "gdbus",
                "monitor",
                "--system",
                "--dest",
                "org.devario.Kelpie1",
                "--object-path",
                "/org/devario/Kelpie1",
            ],
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _read(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            with self.condition:
                self.lines.append(line.rstrip("\n"))
                self.condition.notify_all()

    def wait_for(
        self,
        predicate: Callable[[str], bool],
        timeout: float = 5.0,
        description: str = "",
    ) -> str:
        deadline = time.monotonic() + timeout
        with self.condition:
            while True:
                for line in self.lines:
                    if predicate(line):
                        return line
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise AssertionError(
                        f"timed out waiting for {description or 'signal'}; lines={self.lines}"
                    )
                self.condition.wait(remaining)

    def stop(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=3)
        self.thread.join(timeout=2)


class DaemonHarness:
    def __init__(
        self,
        daemon_path: str,
        *,
        configure: Callable[[FakeKelpieServer, FakeWsServer], None] | None = None,
        dynamic_chat_ids: bool = True,
        extra_config: str = "",
    ) -> None:
        machine_id = find_machine_id()
        if machine_id is None:
            raise AssertionError("fixture requires /etc/machine-id")
        self.machine_id = machine_id
        self.server = FakeKelpieServer(
            seed_hex=SEED_HEX,
            machine_id=machine_id,
        )
        self.server.dynamic_chat_ids = dynamic_chat_ids
        self.ws_server = FakeWsServer(seed_hex=SEED_HEX, machine_id=machine_id).start()
        self.ws_server.http_server = self.server
        self.server.ws_server = self.ws_server
        if configure is not None:
            configure(self.server, self.ws_server)
        self.server.start()
        self.tempdir = tempfile.TemporaryDirectory()
        root = Path(self.tempdir.name)
        self.root = root
        self.state_dir = root / "state"
        self._bus_cm = private_bus()
        self._bus_proc, self.env, self.address = self._bus_cm.__enter__()
        self.config_path = root / "kelpie.conf"
        self.config_path.write_text(
            f"api_base={self.server.base_url}\n"
            f"ws_url={self.ws_server.url}\n"
            "allow_insecure_http=true\n"
            "log_level=debug\n"
            f"{extra_config}",
            encoding="utf-8",
        )
        self.proc = subprocess.Popen(
            [
                daemon_path,
                "--config",
                str(self.config_path),
                "--state-dir",
                str(self.state_dir),
            ],
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self._stopped = False

    def stop_daemon(self) -> tuple[int, str]:
        if self._stopped:
            raise AssertionError("daemon already stopped")
        self._stopped = True
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                _, stderr = self.proc.communicate(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                _, stderr = self.proc.communicate(timeout=3)
        else:
            _, stderr = self.proc.communicate(timeout=1)
        return self.proc.returncode, stderr

    def close(self) -> None:
        if not self._stopped:
            self.stop_daemon()
        self._bus_cm.__exit__(None, None, None)
        self.tempdir.cleanup()
        self.server.stop()
        self.ws_server.stop()

    def wait_online(self, ctl_path: str, timeout: float = 10.0) -> dict[str, Any]:
        final: dict[str, Any] = {}

        def ready() -> bool:
            nonlocal final
            result = ctl(ctl_path, self.env, "status", "--json")
            if result.returncode != 0:
                return False
            parsed = json.loads(result.stdout)
            final = parsed
            return parsed.get("state") == "online"

        wait_until(ready, timeout, "daemon online")
        return final

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *_: object) -> None:
        self.close()


def test_b6_dbus_cli_methods_signals_and_errors(
    daemon_path: str, ctl_path: str
) -> None:
    if find_machine_id() is None:
        return

    def configure(server: FakeKelpieServer, _ws_server: FakeWsServer) -> None:
        initial = default_message(
            DEFAULT_CHAT_ID,
            "initial history",
            direction="staff",
            author="Support · Ada",
            message_id=server.next_message_id(),
        )
        server.add_chat(default_chat(DEFAULT_CHAT_ID, "Existing thread"), [initial])

    with DaemonHarness(daemon_path, configure=configure) as h:
        status = h.wait_online(ctl_path)
        check(status.get("version") == 1, f"status version: {status}")
        check(status.get("state") == "online", f"status state: {status}")
        check(
            status.get("device_id") == h.server.device_id,
            f"status device_id: {status}",
        )
        check(status.get("outbox") == {"pending": 0, "failed": 0}, f"outbox: {status}")
        check(status.get("limits", {}).get("max_open_chats") == 3, "limits in status")
        check(
            status.get("api_base") == h.server.base_url,
            f"api_base: {status}",
        )
        check(
            status.get("ws_url") == h.ws_server.url,
            f"ws_url: {status}",
        )
        check(isinstance(status.get("storage_bytes"), int), "storage bytes")

        human = ctl(ctl_path, h.env, "status")
        check(human.returncode == 0, f"status human rc: {human.stderr}")
        check("connection: online" in human.stdout, f"human connection: {human.stdout}")
        check(
            h.server.device_id in human.stdout,
            f"human device id: {human.stdout}",
        )
        check("open chats: 1" in human.stdout, f"human open chats: {human.stdout}")
        check("last_error: none" in human.stdout, f"human error: {human.stdout}")

        listed = ctl(ctl_path, h.env, "list", "--json")
        check(listed.returncode == 0, f"list rc: {listed.stderr}")
        chats = json.loads(listed.stdout).get("chats", [])
        check(
            any(
                item.get("chat_id") == DEFAULT_CHAT_ID
                and item.get("subject") == "Existing thread"
                for item in chats
            ),
            f"cached chat listed: {chats}",
        )
        human_list = ctl(ctl_path, h.env, "list")
        check(DEFAULT_CHAT_ID in human_list.stdout, f"list human: {human_list.stdout}")
        check("Existing thread" in human_list.stdout, "list human subject")

        messages = bus_call(h.address, "GetMessages", "ssu", DEFAULT_CHAT_ID, "", "0")
        check(messages.get("ok") is True, f"GetMessages: {messages}")
        bodies = [m.get("body") for m in messages["result"]["messages"]]
        check("initial history" in bodies, f"cached history: {bodies}")

        monitor = SignalMonitor(h.env)
        try:
            monitor.wait_for(
                lambda line: "Monitoring signals" in line,
                5,
                "signal monitor ready",
            )

            opened = ctl(
                ctl_path,
                h.env,
                "open",
                "--subject",
                "CLI signal test",
                "--json",
                stdin="first message",
            )
            check(opened.returncode == 0, f"open rc: {opened.stderr}")
            created = json.loads(opened.stdout)
            chat_id = created["chat"]["chat_id"]
            check(created["message"]["body"] == "first message", "open message body")
            monitor.wait_for(
                lambda line: "org.devario.Kelpie1.ChatListChanged" in line,
                5,
                "ChatListChanged signal",
            )
            monitor.wait_for(
                lambda line: (
                    "org.devario.Kelpie1.MessagesChanged" in line and chat_id in line
                ),
                5,
                "MessagesChanged signal",
            )

            sent = bus_call(
                h.address,
                "SendMessage",
                "ssas",
                chat_id,
                "hello via dbus",
                "0",
            )
            check(sent.get("ok") is True, f"SendMessage: {sent}")
            check(
                sent["result"]["message"].get("state") == "pending",
                f"pending send: {sent}",
            )
            wait_until(
                lambda: any(
                    record.route == "send_message" for record in h.server.requests
                ),
                5,
                "send reaches fake server",
            )
            wait_until(
                lambda: (
                    json.loads(ctl(ctl_path, h.env, "status", "--json").stdout).get(
                        "outbox"
                    )
                    == {"pending": 0, "failed": 0}
                ),
                5,
                "outbox drained",
            )

            staff = h.server.add_staff_message(chat_id, "staff pushed reply", push=True)
            line = monitor.wait_for(
                lambda item: (
                    "org.devario.Kelpie1.MessageReceived" in item
                    and chat_id in item
                    and "staff pushed reply" in item
                ),
                5,
                "MessageReceived signal",
            )
            check("staff" in line, f"staff direction in signal: {line}")
            messages = bus_call(h.address, "GetMessages", "ssu", chat_id, "", "0")
            check(
                any(
                    message.get("body") == "staff pushed reply"
                    for message in messages["result"]["messages"]
                ),
                f"push stored in cache: {messages}",
            )
            check(staff["body"] == "staff pushed reply", "server staff fixture")

            h.server.add_staff_message(chat_id, "catch-up only reply", push=False)
            synced = bus_call(h.address, "SyncChat", "s", chat_id)
            check(synced.get("ok") is True, f"SyncChat: {synced}")
            check(
                synced["result"].get("new_messages") == 1,
                f"SyncChat new_messages: {synced}",
            )
            check(
                synced["result"]["chat"].get("chat_id") == chat_id,
                "SyncChat chat",
            )

            attachment = bus_call(
                h.address,
                "CreateAttachment",
                "ssts",
                chat_id,
                "crash.log",
                "123",
                "text/plain",
            )
            check(attachment.get("ok") is True, f"CreateAttachment: {attachment}")
            att_id = attachment["result"].get("attachment_id")
            check(isinstance(att_id, str) and att_id.startswith("att_"), "att id")
            check(
                attachment["result"].get("expires_at") == "2026-11-19T15:10:00Z",
                "attachment expires_at",
            )
            att_url = bus_call(
                h.address, "GetAttachmentUrl", "ss", chat_id, str(att_id)
            )
            check(att_url.get("ok") is True, f"GetAttachmentUrl: {att_url}")
            check(
                str(att_url["result"].get("url", "")).startswith(
                    f"{h.server.base_url}/s3/object/"
                ),
                f"attachment url: {att_url}",
            )

            h.server.override(
                "POST",
                rf"/v1/chats/{chat_id}/attachments",
                h.server.error_response(
                    429, "RATE_LIMITED", "slow down", retry_after=7
                ),
            )
            limited = bus_call(
                h.address,
                "CreateAttachment",
                "ssts",
                chat_id,
                "crash.log",
                "123",
                "text/plain",
            )
            check(limited.get("ok") is False, f"429 envelope: {limited}")
            check(
                limited["error"].get("code") == "RATE_LIMITED", f"429 code: {limited}"
            )
            check(limited["error"].get("retry_after") == 7, f"429 retry: {limited}")

            invalid = bus_call(h.address, "GetMessages", "ssu", "bad", "", "0")
            check(invalid.get("ok") is False, f"invalid args: {invalid}")
            check(invalid["error"].get("code") == "INVALID_BODY", "invalid args code")
            unknown = bus_call(
                h.address,
                "SyncChat",
                "s",
                "dvr_bbbbbbbbbbbbbbbbbbbbbbbbbb",
            )
            check(unknown.get("ok") is False, f"unknown chat: {unknown}")
            check(
                unknown["error"].get("code") == "UNKNOWN_CHAT",
                f"unknown chat code: {unknown}",
            )

            refresh = bus_call(h.address, "Refresh")
            check(refresh.get("ok") is True, f"Refresh: {refresh}")
            check(refresh.get("result") == {}, f"Refresh result: {refresh}")
            registered = bus_call(h.address, "Register")
            check(registered.get("ok") is True, f"Register: {registered}")
            check(
                registered["result"].get("device_id") == h.server.device_id,
                "Register status",
            )

            closed = ctl(ctl_path, h.env, "close", chat_id)
            check(closed.returncode == 0, f"close rc: {closed.stderr}")
            check("status: closed" in closed.stdout, f"close human: {closed.stdout}")
            monitor.wait_for(
                lambda line: (
                    "org.devario.Kelpie1.ChatClosed" in line and chat_id in line
                ),
                5,
                "ChatClosed signal",
            )
            closed_again = bus_call(h.address, "CloseChat", "s", chat_id)
            check(closed_again.get("ok") is True, "CloseChat idempotent")
            check(
                closed_again["result"]["chat"].get("status") == "closed",
                "closed status",
            )
            after_close = bus_call(
                h.address, "SendMessage", "ssas", chat_id, "too late", "0"
            )
            check(after_close.get("ok") is False, f"closed send: {after_close}")
            check(after_close["error"].get("code") == "CHAT_CLOSED", "closed send code")

            h.server.expired_chats.add(chat_id)
            expired = bus_call(h.address, "SyncChat", "s", chat_id)
            check(expired.get("ok") is False, f"expired sync: {expired}")
            check(
                expired["error"].get("code") == "CHAT_EXPIRED",
                f"expired code: {expired}",
            )
            monitor.wait_for(
                lambda line: (
                    "org.devario.Kelpie1.ChatRemoved" in line
                    and chat_id in line
                    and "expired" in line
                ),
                5,
                "ChatRemoved signal",
            )

            usage = ctl(ctl_path, h.env, "bogus")
            check(usage.returncode == 2, f"usage exit code: {usage.returncode}")
            missing = ctl(ctl_path, h.env, "open")
            check(
                missing.returncode == 2,
                f"missing subject exit code: {missing.returncode}",
            )
            too_long = ctl(
                ctl_path,
                h.env,
                "open",
                "--subject",
                "Overflow",
                stdin="x" * 4001,
            )
            check(too_long.returncode == 2, f"stdin overflow rc: {too_long.returncode}")
            check("4000" in too_long.stderr, f"stdin overflow msg: {too_long.stderr}")
        finally:
            monitor.stop()

        second = subprocess.run(
            [
                daemon_path,
                "--config",
                str(h.config_path),
                "--state-dir",
                str(h.state_dir),
            ],
            env=h.env,
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        check(second.returncode != 0, "second daemon must exit non-zero")
        check(
            "dbus.start_failed" in second.stderr, f"second daemon log: {second.stderr}"
        )

        code, stderr = h.stop_daemon()
        check(code == 0, f"daemon exit code {code}: {stderr}")
        check("event=daemon.ready" in stderr, f"daemon ready: {stderr}")
        check("event=daemon.stopped" in stderr, "daemon stopped log")
        check("GLib-CRITICAL" not in stderr, f"d-bus shutdown warnings: {stderr}")
        check("staff pushed reply" not in stderr, "logs must not contain bodies")


def test_b6_register_error_envelope_and_retry(daemon_path: str, ctl_path: str) -> None:
    if find_machine_id() is None:
        return

    def reject_register(server: FakeKelpieServer, _ws_server: FakeWsServer) -> None:
        server.override(
            "POST",
            r"/v1/devices/register",
            FakeResponse(
                400,
                {
                    "error": {
                        "code": "INVALID_BODY",
                        "message": "machine_id must be 32 lowercase hex characters",
                    }
                },
            ),
            once=False,
        )

    with DaemonHarness(daemon_path, configure=reject_register) as h:
        wait_until(
            lambda: (
                ctl(ctl_path, h.env, "status", "--json").returncode == 0
                and json.loads(ctl(ctl_path, h.env, "status", "--json").stdout).get(
                    "state"
                )
                == "unregistered"
            ),
            5,
            "daemon unregistered after rejected registration body",
        )
        status = json.loads(ctl(ctl_path, h.env, "status", "--json").stdout)
        last_error = status.get("last_error") or {}
        check(
            last_error.get("code") == "INVALID_BODY",
            f"last error: {status}",
        )
        check(status.get("device_id", "") == "", f"unregistered device_id: {status}")
        failed = bus_call(h.address, "Register")
        check(failed.get("ok") is False, f"Register failure envelope: {failed}")
        check(
            failed["error"].get("code") == "INVALID_BODY",
            f"Register failure code: {failed}",
        )
        with h.server.lock:
            h.server.overrides.clear()
        retried = bus_call(h.address, "Register")
        check(retried.get("ok") is True, f"Register retry: {retried}")
        check(
            retried["result"].get("device_id") == h.server.device_id,
            f"Register retry status: {retried}",
        )
        wait_until(
            lambda: (
                json.loads(ctl(ctl_path, h.env, "status", "--json").stdout).get("state")
                == "online"
            ),
            5,
            "daemon online after retry",
        )
        check(h.stop_daemon()[0] == 0, "daemon clean shutdown after retry")


def test_b6_cli_service_unavailable(ctl_path: str) -> None:
    with tempfile.TemporaryDirectory() as directory:
        env = os.environ.copy()
        env["DBUS_SYSTEM_BUS_ADDRESS"] = f"unix:path={Path(directory) / 'missing-bus'}"
        result = subprocess.run(
            [ctl_path, "status"],
            env=env,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        check(result.returncode != 0, "absent service must fail")
        check(
            "not available" in result.stderr, f"absent service error: {result.stderr}"
        )


def test_gui_dbus_activation_client(activation_driver: str, daemon_path: str) -> None:
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        bus_dir = root / "activation"
        bus_dir.mkdir(mode=0o700)
        state_dir = bus_dir / "state"
        state_dir.mkdir(mode=0o700)
        services_dir = bus_dir / "services"
        services_dir.mkdir()
        bus_path = bus_dir / "bus"
        address = f"unix:path={bus_path}"
        config_path = bus_dir / "kelpie.conf"
        config_path.write_text(
            "api_base=https://127.0.0.1:9\nws_url=wss://127.0.0.1:9\nlog_level=info\n",
            encoding="utf-8",
        )
        config_path.chmod(0o600)
        pid_path = bus_dir / "daemon.pid"
        log_path = bus_dir / "daemon.log"
        wrapper_path = bus_dir / "kelpied-wrapper.sh"
        wrapper_path.write_text(
            "#!/bin/sh\n"
            f'echo $$ > "{pid_path}"\n'
            f'exec "{daemon_path}" --config "{config_path}" --state-dir "{state_dir}"\n',
            encoding="utf-8",
        )
        wrapper_path.chmod(0o755)
        (services_dir / "org.devario.Kelpie1.service").write_text(
            f"[D-BUS Service]\nName=org.devario.Kelpie1\nExec={wrapper_path}\n",
            encoding="utf-8",
        )
        bus_config = bus_dir / "bus.conf"
        bus_config.write_text(
            '<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"\n'
            '        "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">\n'
            "<busconfig>\n"
            "  <type>session</type>\n"
            f"  <listen>{address}</listen>\n"
            "  <auth>EXTERNAL</auth>\n"
            f"  <servicedir>{services_dir}</servicedir>\n"
            '  <policy context="default">\n'
            '    <allow send_destination="*" eavesdrop="true"/>\n'
            '    <allow eavesdrop="true"/>\n'
            '    <allow own="*"/>\n'
            "  </policy>\n"
            "</busconfig>\n",
            encoding="utf-8",
        )
        env = os.environ.copy()
        env["DBUS_SYSTEM_BUS_ADDRESS"] = address
        log_handle = log_path.open("w", encoding="utf-8")
        bus = subprocess.Popen(
            ["dbus-daemon", "--config-file", str(bus_config), "--nofork"],
            env=env,
            stdout=log_handle,
            stderr=log_handle,
            text=True,
        )
        daemon_pid: int | None = None
        try:
            wait_until(lambda: bus_path.exists(), 5, "private activation bus ready")
            result = subprocess.run(
                [activation_driver],
                env=env,
                capture_output=True,
                text=True,
                timeout=20,
                check=False,
            )
            lines = [line for line in result.stdout.splitlines() if line.strip()]
            check(
                result.returncode == 0 and len(lines) > 0,
                f"activation driver failed rc={result.returncode} "
                f"stdout={result.stdout!r} stderr={result.stderr!r}",
            )
            payload = json.loads(lines[-1])
            check(payload.get("queued") is True, f"activation queued early: {payload}")
            check(
                payload.get("activation_seen") is True,
                f"activation reply received: {payload}",
            )
            check(
                payload.get("activation_ok") is True,
                f"activation accepted: {payload}",
            )
            check(
                payload.get("available") is True,
                f"service owner appeared: {payload}",
            )
            status = bus_call(address, "GetStatus")
            check(status.get("ok") is True, f"activated daemon GetStatus: {status}")
            wait_until(lambda: pid_path.exists(), 5, "activated daemon pid written")
            daemon_pid = int(pid_path.read_text(encoding="utf-8").strip())
            check(
                (state_dir / "state.db").is_file(),
                "activated daemon created state.db",
            )
        finally:
            if daemon_pid is not None:
                try:
                    os.kill(daemon_pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline:
                    try:
                        os.kill(daemon_pid, 0)
                    except ProcessLookupError:
                        break
                    time.sleep(0.05)
                else:
                    try:
                        os.kill(daemon_pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            if bus.poll() is None:
                bus.terminate()
                try:
                    bus.wait(timeout=3.0)
                except subprocess.TimeoutExpired:
                    bus.kill()
                    bus.wait(timeout=3.0)
            log_handle.close()


def test_daemon_smoke_against_fake_stack(daemon_path: str) -> None:
    if find_machine_id() is None:
        return
    machine_id = find_machine_id()
    assert machine_id is not None

    server = FakeKelpieServer(seed_hex=SEED_HEX, machine_id=machine_id)
    ws_server = FakeWsServer(seed_hex=SEED_HEX, machine_id=machine_id).start()
    ws_server.http_server = server
    server.ws_server = ws_server
    initial = default_message(
        DEFAULT_CHAT_ID,
        "daemon initial history",
        direction="staff",
        author="Support · Ada",
        message_id=server.next_message_id(),
    )
    server.add_chat(default_chat(DEFAULT_CHAT_ID, "Daemon"), [initial])
    server.start()
    proc: subprocess.Popen[str] | None = None
    try:
        with (
            private_bus() as (_bus_proc, env, _address),
            tempfile.TemporaryDirectory() as directory,
        ):
            state_dir = Path(directory) / "state"
            config_path = Path(directory) / "kelpie.conf"
            config_path.write_text(
                f"api_base={server.base_url}\n"
                f"ws_url={ws_server.url}\n"
                "allow_insecure_http=true\n"
                "log_level=debug\n",
                encoding="utf-8",
            )
            proc = subprocess.Popen(
                [
                    daemon_path,
                    "--config",
                    str(config_path),
                    "--state-dir",
                    str(state_dir),
                ],
                env=env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )
            ws_server.wait_for_connection(1, timeout=10)
            wait_until(
                lambda: any(
                    record.route == "get_messages" for record in server.requests
                ),
                5,
                "daemon catch-up request",
            )
            db_path = state_dir / "state.db"
            wait_until(
                lambda: (
                    sqlite_query(
                        db_path,
                        "SELECT COUNT(*) FROM messages WHERE body = ?",
                        ("daemon initial history",),
                    )
                    >= 1
                ),
                5,
                "daemon initial history stored",
            )
            staff = default_message(
                DEFAULT_CHAT_ID,
                "daemon pushed reply",
                direction="staff",
                author="Support · Ada",
                message_id=server.next_message_id(),
            )
            server.add_message(DEFAULT_CHAT_ID, staff)
            ws_server.broadcast_json(
                {"type": "message.new", "chat_id": DEFAULT_CHAT_ID, "message": staff}
            )
            wait_until(
                lambda: (
                    sqlite_query(
                        db_path,
                        "SELECT COUNT(*) FROM messages WHERE body = ?",
                        ("daemon pushed reply",),
                    )
                    == 1
                ),
                5,
                "daemon live push stored",
            )
            proc.send_signal(signal.SIGTERM)
            _, stderr = proc.communicate(timeout=5)
            check(proc.returncode == 0, f"daemon exit code {proc.returncode}: {stderr}")
            check("event=daemon.ready" in stderr, f"daemon ready log: {stderr}")
            check("event=daemon.stopped" in stderr, "daemon stopped log")
            check(
                "GLib-CRITICAL" not in stderr,
                f"shutdown must not warn about removed sources: {stderr}",
            )
            check(
                "daemon pushed reply" not in stderr,
                "logs must not contain message bodies",
            )
            check(
                "daemon initial history" not in stderr,
                "logs must not contain history bodies",
            )
            check("event=registration.ok" in stderr, "registration log")
            check("event=connection.online" in stderr, "online log")

            identity_path = state_dir / "identity.json"
            key_path = state_dir / "device.key"
            identity_json = json.loads(identity_path.read_text(encoding="utf-8"))
            check(
                identity_json.get("registered_at") == "2026-11-19T15:04:05Z",
                f"identity registered_at: {identity_json}",
            )
            check(
                identity_json.get("device_id") == server.device_id,
                f"identity device_id: {identity_json}",
            )
            check(
                (key_path.stat().st_mode & 0o777) == 0o600,
                f"device.key mode: {oct(key_path.stat().st_mode & 0o777)}",
            )
            check(
                (identity_path.stat().st_mode & 0o777) == 0o644,
                f"identity.json mode: {oct(identity_path.stat().st_mode & 0o777)}",
            )
            check(
                sqlite_query(
                    state_dir / "state.db",
                    "SELECT COUNT(*) FROM messages WHERE body = ?",
                    ("daemon pushed reply",),
                )
                == 1,
                "pushed reply persisted after shutdown",
            )
            check(
                sqlite_query(state_dir / "state.db", "SELECT COUNT(*) FROM outbox")
                == 0,
                "outbox empty after shutdown",
            )
            check(len(ws_server.handshake_requests) >= 1, "daemon connected to WS")
            check(
                ws_server.handshake_requests[0]["status"] == 101,
                "daemon WS handshake ok",
            )
    finally:
        if proc is not None and proc.poll() is None:
            proc.kill()
            proc.wait(timeout=3)
        server.stop()
        ws_server.stop()


def sqlite_query(db_path: Path, query: str, params: tuple[Any, ...] = ()) -> int:
    if not db_path.exists():
        return 0
    connection = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=2)
    try:
        row = connection.execute(query, params).fetchone()
        return int(row[0]) if row is not None else 0
    except sqlite3.Error:
        return 0
    finally:
        connection.close()


TESTS: list[tuple[str, Callable[[str], None]]] = [
    ("test_healthz", test_healthz),
    (
        "test_register_tofu_body",
        test_register_tofu_body,
    ),
    (
        "test_register_clock_skew_updates_timestamp",
        test_register_clock_skew_updates_timestamp,
    ),
    ("test_list_chats_signed_get", test_list_chats_signed_get),
    (
        "test_create_chat_body_signing_and_dedupe",
        test_create_chat_body_signing_and_dedupe,
    ),
    ("test_get_messages_query_signing", test_get_messages_query_signing),
    ("test_send_message_and_close_chat", test_send_message_and_close_chat),
    ("test_create_attachment_and_url", test_create_attachment_and_url),
    ("test_401_clock_skew_signed_retry", test_401_clock_skew_signed_retry),
    (
        "test_register_invalid_body_does_not_retry",
        test_register_invalid_body_does_not_retry,
    ),
    ("test_429_retry_after_precedence", test_429_retry_after_precedence),
    ("test_both_404_shapes", test_both_404_shapes),
    ("test_error_mapping_matrix", test_error_mapping_matrix),
    ("test_ambiguous_create_timeout", test_ambiguous_create_timeout),
    (
        "test_signed_request_verification_self_check",
        test_signed_request_verification_self_check,
    ),
]


B5_TESTS: list[tuple[str, Callable[[str], None]]] = [
    (
        "test_controller_register_connect_push_send_close",
        test_controller_register_connect_push_send_close,
    ),
    (
        "test_controller_ws_fragmentation_ping_malformed_and_oversize",
        test_controller_ws_fragmentation_ping_malformed_and_oversize,
    ),
    (
        "test_controller_rollover_reconnects_with_fresh_url",
        test_controller_rollover_reconnects_with_fresh_url,
    ),
    (
        "test_controller_reconnect_catchup_pages_zero_loss_dupes",
        test_controller_reconnect_catchup_pages_zero_loss_dupes,
    ),
    (
        "test_controller_send_retry_dedupe_and_429_pause",
        test_controller_send_retry_dedupe_and_429_pause,
    ),
    ("test_controller_terminal_chat_paths", test_controller_terminal_chat_paths),
    ("test_controller_conflict_paths", test_controller_conflict_paths),
    (
        "test_controller_revoked_http_and_wss_terminal_paths",
        test_controller_revoked_http_and_wss_terminal_paths,
    ),
    (
        "test_controller_create_policy_no_blind_retry",
        test_controller_create_policy_no_blind_retry,
    ),
]


def main() -> int:
    if len(sys.argv) < 2:
        print(
            "usage: run.py /path/to/kelpie-api-driver [/path/to/kelpie-controller-driver /path/to/kelpied /path/to/kelpictl]",
            file=sys.stderr,
        )
        return 2
    driver = sys.argv[1]
    if not Path(driver).is_file():
        print(f"driver binary not found: {driver}", file=sys.stderr)
        return 2
    failed = 0
    total = 0
    for name, test in TESTS:
        total += 1
        try:
            test(driver)
            print(f"PASS {name}")
        except Exception as error:  # noqa: BLE001
            failed += 1
            print(f"FAIL {name}: {error}", file=sys.stderr)
    if len(sys.argv) >= 3:
        controller_driver = sys.argv[2]
        if not Path(controller_driver).is_file():
            print(
                f"controller driver binary not found: {controller_driver}",
                file=sys.stderr,
            )
            return 2
        for name, test in B5_TESTS:
            total += 1
            try:
                test(controller_driver)
                print(f"PASS {name}")
            except Exception as error:  # noqa: BLE001
                failed += 1
                print(f"FAIL {name}: {error}", file=sys.stderr)
    notification_driver = sys.argv[6] if len(sys.argv) >= 7 else None
    if notification_driver is not None:
        if not Path(notification_driver).is_file():
            print(
                f"notification driver binary not found: {notification_driver}",
                file=sys.stderr,
            )
            return 2
        notifier_python = notification_interpreter()
        if notifier_python is None:
            print(
                "SKIP test_b10_notifications (the fake notification service "
                "needs a python3 with the gi and dbus modules)",
                file=sys.stderr,
            )
        else:
            total += 1
            try:
                test_b10_notifications(notification_driver, notifier_python)
                print("PASS test_b10_notifications")
            except Exception as error:  # noqa: BLE001
                failed += 1
                print(f"FAIL test_b10_notifications: {error}", file=sys.stderr)
    if len(sys.argv) >= 4:
        daemon = sys.argv[3]
        if not Path(daemon).is_file():
            print(f"daemon binary not found: {daemon}", file=sys.stderr)
            return 2
        daemon_tests: list[tuple[str, Callable[[], None]]] = [
            (
                "test_daemon_smoke_against_fake_stack",
                lambda: test_daemon_smoke_against_fake_stack(daemon),
            ),
        ]
        ctl_path = sys.argv[4] if len(sys.argv) >= 5 else None
        s3_driver = sys.argv[5] if len(sys.argv) >= 6 else None
        activation_driver = sys.argv[7] if len(sys.argv) >= 8 else None
        if s3_driver is not None:
            if not Path(s3_driver).is_file():
                print(f"s3 driver binary not found: {s3_driver}", file=sys.stderr)
                return 2
            for test_name, test_fn in [
                (
                    "test_b9_s3_worker_upload_download_cancel_and_expired",
                    lambda: test_b9_s3_worker_upload_download_cancel_and_expired(
                        s3_driver
                    ),
                )
            ]:
                total += 1
                try:
                    test_fn()
                    print(f"PASS {test_name}")
                except Exception as error:  # noqa: BLE001
                    failed += 1
                    print(f"FAIL {test_name}: {error}", file=sys.stderr)
        if ctl_path is not None:
            if not Path(ctl_path).is_file():
                print(f"ctl binary not found: {ctl_path}", file=sys.stderr)
                return 2
            daemon_tests.extend(
                [
                    (
                        "test_b6_dbus_cli_methods_signals_and_errors",
                        lambda: test_b6_dbus_cli_methods_signals_and_errors(
                            daemon, ctl_path
                        ),
                    ),
                    (
                        "test_b6_register_error_envelope_and_retry",
                        lambda: test_b6_register_error_envelope_and_retry(
                            daemon, ctl_path
                        ),
                    ),
                    (
                        "test_b6_cli_service_unavailable",
                        lambda: test_b6_cli_service_unavailable(ctl_path),
                    ),
                ]
            )
            if s3_driver is not None:
                daemon_tests.append(
                    (
                        "test_b9_dbus_attachment_lifecycle",
                        lambda: test_b9_dbus_attachment_lifecycle(
                            daemon, ctl_path, s3_driver
                        ),
                    )
                )
        if activation_driver is not None:
            if not Path(activation_driver).is_file():
                print(
                    f"activation driver binary not found: {activation_driver}",
                    file=sys.stderr,
                )
                return 2
            daemon_tests.append(
                (
                    "test_gui_dbus_activation_client",
                    lambda: test_gui_dbus_activation_client(activation_driver, daemon),
                )
            )
        for name, test in daemon_tests:
            total += 1
            try:
                test()
                print(f"PASS {name}")
            except Exception as error:  # noqa: BLE001
                failed += 1
                print(f"FAIL {name}: {error}", file=sys.stderr)
    if failed:
        print(f"{failed} of {total} integration tests failed", file=sys.stderr)
        return 1
    print(f"{total} integration tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
