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
import subprocess
import sys
import tempfile
from collections.abc import Callable, Generator
from contextlib import contextmanager
from pathlib import Path
from typing import Any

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
    default_chat,
    default_message,
    string_to_sign,
    verify_signature,
)


def check(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


@contextmanager
def secret_file(text: str) -> Generator[str, None, None]:
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "app_attest.secret"
        path.write_text(text, encoding="utf-8")
        yield str(path)


def run_driver(
    driver: str,
    server: FakeKelpieServer,
    *command: str,
    attestation_secret_file: str | None = None,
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
    if attestation_secret_file is not None:
        args += ["--attestation-secret-file", attestation_secret_file]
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


def test_register_without_and_with_attestation(driver: str) -> None:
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
            "attestation" not in body,
            "attestation must be omitted when no secret is configured",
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

    with (
        FakeKelpieServer(
            seed_hex=SEED_HEX,
            machine_id=MACHINE_ID,
            attestation_secret="dev-secret",
        ) as server,
        secret_file("dev-secret\n") as path,
    ):
        payload = expect_ok(driver, server, "register", attestation_secret_file=path)
        check(
            payload["result"]["register"]["device_id"] == server.device_id,
            "register ok",
        )
        record = server.requests[0]
        assert record.json_body is not None
        check(
            "attestation" in record.json_body, "attestation included with secret file"
        )


def test_register_clock_skew_recomputes_attestation(driver: str) -> None:
    with (
        FakeKelpieServer(
            seed_hex=SEED_HEX,
            machine_id=MACHINE_ID,
            attestation_secret="dev-secret",
            clock_offset_seconds=600,
        ) as server,
        secret_file("dev-secret\n") as path,
    ):
        payload = expect_ok(driver, server, "register", attestation_secret_file=path)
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
            first.json_body["attestation"] != second.json_body["attestation"],
            "attestation recomputed",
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


def test_register_invalid_attestation_does_not_retry(driver: str) -> None:
    with FakeKelpieServer(seed_hex=SEED_HEX, machine_id=MACHINE_ID) as server:
        server.override(
            "POST",
            r"/v1/devices/register",
            FakeResponse(
                401,
                {
                    "error": {
                        "code": "INVALID_ATTESTATION",
                        "message": "Attestation verification failed",
                        "server_time": server.server_now(),
                    }
                },
            ),
        )
        payload = expect_failure(driver, server, "register")
        error = payload["error"]
        check(error["code"] == "INVALID_ATTESTATION", "error code surfaced")
        check(error["http_status"] == 401, "http status surfaced")
        check(
            error["server_time"] == server.server_now()
            or abs(int(error["server_time"]) - server.server_now()) <= 1,
            "server time parsed",
        )
        check(
            payload["clock_offset_updated"] is False,
            "no offset update for rejected attestation",
        )
        check(len(server.requests) == 1, "invalid attestation must not retry")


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


TESTS: list[tuple[str, Callable[[str], None]]] = [
    ("test_healthz", test_healthz),
    (
        "test_register_without_and_with_attestation",
        test_register_without_and_with_attestation,
    ),
    (
        "test_register_clock_skew_recomputes_attestation",
        test_register_clock_skew_recomputes_attestation,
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
        "test_register_invalid_attestation_does_not_retry",
        test_register_invalid_attestation_does_not_retry,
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


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: run.py /path/to/kelpie-api-driver", file=sys.stderr)
        return 2
    driver = sys.argv[1]
    if not Path(driver).is_file():
        print(f"driver binary not found: {driver}", file=sys.stderr)
        return 2
    failed = 0
    for name, test in TESTS:
        try:
            test(driver)
            print(f"PASS {name}")
        except Exception as error:  # noqa: BLE001
            failed += 1
            print(f"FAIL {name}: {error}", file=sys.stderr)
    if failed:
        print(f"{failed} of {len(TESTS)} integration tests failed", file=sys.stderr)
        return 1
    print(f"{len(TESTS)} integration tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
