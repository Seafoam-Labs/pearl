"""Offline fake Kelpie HTTP server for the API integration harness.

Validates request signatures canonically (Ed25519 via PyNaCl), emulates the
deployed API error envelope and lets tests inject forced responses, delays and
clock skew. Test-only: never touches the real stack.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import re
import threading
import time
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Self, cast
from urllib.parse import quote, unquote

from nacl.exceptions import BadSignatureError
from nacl.signing import SigningKey, VerifyKey

CHAT_ID_RE = re.compile(r"^dvr_[a-z2-7]{26}$")
ATT_ID_RE = re.compile(r"^att_[0-9a-f]{32}$")
CLIENT_MSG_ID_RE = re.compile(r"^[A-Za-z0-9-]{8,64}$")
UUID_V4_RE = re.compile(
    r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
)
ALLOWED_CONTENT_TYPES = {
    "text/plain",
    "text/x-log",
    "text/csv",
    "application/json",
    "application/pdf",
    "application/zip",
    "application/gzip",
    "application/x-tar",
    "application/x-gzip",
    "image/png",
    "image/jpeg",
    "image/webp",
}

DEFAULT_CHAT_ID = "dvr_abcdefghijklmnopqrstuvwxyz"
DEFAULT_ATT_ID = "att_" + "a" * 32
FIXED_TIME = "2026-11-19T15:04:05Z"
EMPTY_BODY_SHA256 = hashlib.sha256(b"").hexdigest()


def derive_device_id(machine_id: str) -> str:
    return hashlib.sha256(("devario:" + machine_id).encode("utf-8")).hexdigest()


def derive_public_key_b64(seed: bytes) -> str:
    signing_key = SigningKey(seed)
    return base64.b64encode(bytes(signing_key.verify_key)).decode("ascii")


def canonical_query(params: dict[str, str]) -> str:
    if not params:
        return ""
    pairs = sorted((str(k), str(v)) for k, v in params.items())
    return "&".join(f"{quote_rfc3986(k)}={quote_rfc3986(v)}" for k, v in pairs)


def quote_rfc3986(value: str) -> str:
    return quote(value, safe="", encoding="utf-8", errors="strict")


def string_to_sign(
    method: str,
    path: str,
    query: dict[str, str],
    body: bytes,
    timestamp: str,
    nonce: str,
) -> str:
    body_hash = hashlib.sha256(body).hexdigest() if body else EMPTY_BODY_SHA256
    return "\n".join(
        [method.upper(), path, canonical_query(query), body_hash, timestamp, nonce]
    )


def compute_attestation(
    secret: str,
    machine_id: str,
    public_key_b64: str,
    app_version: str,
    timestamp: str,
) -> str:
    payload = f"{machine_id}\n{public_key_b64}\n{app_version}\n{timestamp}"
    mac = hmac.new(
        secret.encode("utf-8"), payload.encode("utf-8"), hashlib.sha256
    ).digest()
    return base64.b64encode(mac).decode("ascii")


def verify_signature(public_key_b64: str, signature_b64: str, sts: str) -> bool:
    try:
        key = VerifyKey(base64.b64decode(public_key_b64, validate=True))
        signature = base64.b64decode(signature_b64, validate=True)
        key.verify(sts.encode("utf-8"), signature)
        return True
    except (BadSignatureError, ValueError, TypeError):
        return False


def parse_query(raw: str) -> dict[str, str]:
    params: dict[str, str] = {}
    if not raw:
        return params
    for part in raw.split("&"):
        if not part:
            continue
        key, sep, value = part.partition("=")
        params[unquote(key)] = unquote(value) if sep else ""
    return params


@dataclass
class FakeResponse:
    status: int
    payload: dict[str, Any] | None = None
    raw_body: bytes | None = None
    headers: dict[str, str] = field(default_factory=dict)
    delay_seconds: float = 0.0


@dataclass
class Override:
    method: str | None
    path_pattern: re.Pattern[str]
    response: FakeResponse
    once: bool = True
    consumed: bool = False


@dataclass
class RequestRecord:
    method: str
    raw_path: str
    query: dict[str, str]
    headers: dict[str, str]
    body: bytes
    json_body: dict[str, Any] | None
    route: str | None = None
    signed: bool = False
    auth_ok: bool | None = None
    timestamp: str | None = None
    nonce: str | None = None
    nonce_reused: bool = False
    status: int = 0
    response: dict[str, Any] | None = None


ROUTES: list[tuple[str, re.Pattern[str], str, bool]] = [
    ("POST", re.compile(r"^/v1/devices/register$"), "register", False),
    ("GET", re.compile(r"^/v1/chats$"), "list_chats", True),
    ("POST", re.compile(r"^/v1/chats$"), "create_chat", True),
    (
        "GET",
        re.compile(r"^/v1/chats/(?P<chat_id>dvr_[a-z2-7]{26})/messages$"),
        "get_messages",
        True,
    ),
    (
        "POST",
        re.compile(r"^/v1/chats/(?P<chat_id>dvr_[a-z2-7]{26})/messages$"),
        "send_message",
        True,
    ),
    (
        "POST",
        re.compile(r"^/v1/chats/(?P<chat_id>dvr_[a-z2-7]{26})/close$"),
        "close_chat",
        True,
    ),
    (
        "POST",
        re.compile(r"^/v1/chats/(?P<chat_id>dvr_[a-z2-7]{26})/attachments$"),
        "create_attachment",
        True,
    ),
    (
        "GET",
        re.compile(
            r"^/v1/chats/(?P<chat_id>dvr_[a-z2-7]{26})/attachments/(?P<att_id>att_[0-9a-f]{32})/url$"
        ),
        "attachment_url",
        True,
    ),
    ("GET", re.compile(r"^/healthz$"), "healthz", False),
]


def match_route(method: str, path: str) -> tuple[str | None, bool, dict[str, str]]:
    for route_method, pattern, name, signed in ROUTES:
        match = pattern.fullmatch(path)
        if match and route_method == method:
            return name, signed, match.groupdict()
    return None, False, {}


def default_chat(chat_id: str, subject: str, status: str = "open") -> dict[str, Any]:
    return {
        "chat_id": chat_id,
        "subject": subject,
        "status": status,
        "short_code": "A1B2C3D4",
        "created_at": FIXED_TIME,
        "last_activity": FIXED_TIME,
        "expires_at": "2026-12-19T15:04:05Z",
    }


def default_message(
    chat_id: str,
    body: str,
    *,
    direction: str = "user",
    author: str = "You",
    message_id: str = "1700000000000000001",
    client_msg_id: str | None = None,
    attachments: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    message: dict[str, Any] = {
        "id": message_id,
        "chat_id": chat_id,
        "direction": direction,
        "author": author,
        "body": body,
        "attachments": attachments or [],
        "created_at": FIXED_TIME,
    }
    if client_msg_id is not None:
        message["client_msg_id"] = client_msg_id
    return message


class FakeKelpieServer:
    def __init__(
        self,
        *,
        seed_hex: str,
        machine_id: str,
        app_version: str = "0.1.0",
        attestation_secret: str | None = None,
        clock_offset_seconds: int = 0,
    ) -> None:
        self.seed = bytes.fromhex(seed_hex)
        self.machine_id = machine_id.lower()
        self.device_id = derive_device_id(self.machine_id)
        self.public_key_b64 = derive_public_key_b64(self.seed)
        self.app_version = app_version
        self.attestation_secret = attestation_secret
        self.clock_offset_seconds = clock_offset_seconds
        self.requests: list[RequestRecord] = []
        self.overrides: list[Override] = []
        self.seen_nonces: set[str] = set()
        self.chats: list[dict[str, Any]] = []
        self.messages: list[dict[str, Any]] = []
        self.messages_has_more = False
        self.created_chats: dict[str, tuple[dict[str, Any], dict[str, Any]]] = {}
        self.sent_messages: dict[str, dict[str, Any]] = {}
        self._httpd: _HTTPServer | None = None
        self._thread: threading.Thread | None = None
        self.port: int | None = None

    @property
    def base_url(self) -> str:
        assert self.port is not None
        return f"http://127.0.0.1:{self.port}"

    def start(self) -> Self:
        server = _HTTPServer(("127.0.0.1", 0), _Handler)
        server.fake = self
        self._httpd = server
        self.port = int(server.server_address[1])
        self._thread = threading.Thread(target=server.serve_forever, daemon=True)
        self._thread.start()
        return self

    def stop(self) -> None:
        if self._httpd is not None:
            self._httpd.shutdown()
            self._httpd.server_close()
            self._httpd = None
        if self._thread is not None:
            self._thread.join(timeout=5)
            self._thread = None

    def __enter__(self) -> Self:
        return self.start()

    def __exit__(self, *_: object) -> None:
        self.stop()

    def server_now(self) -> int:
        return int(time.time()) + self.clock_offset_seconds

    def override(
        self,
        method: str | None,
        path_pattern: str,
        response: FakeResponse,
        *,
        once: bool = True,
    ) -> None:
        self.overrides.append(
            Override(method, re.compile(path_pattern), response, once)
        )

    def error_response(
        self,
        status: int,
        code: str,
        message: str,
        *,
        retry_after: int | None = None,
        headers: dict[str, str] | None = None,
        server_time: int | None = None,
        extra: dict[str, Any] | None = None,
    ) -> FakeResponse:
        error: dict[str, Any] = {"code": code, "message": message}
        if status == 401:
            error["server_time"] = (
                self.server_now() if server_time is None else server_time
            )
        if retry_after is not None:
            error["retry_after"] = retry_after
        if extra:
            error.update(extra)
        response_headers = dict(headers or {})
        if retry_after is not None and "Retry-After" not in response_headers:
            response_headers["Retry-After"] = str(retry_after)
        return FakeResponse(status, {"error": error}, headers=response_headers)

    def handle(
        self,
        handler: BaseHTTPRequestHandler,
        method: str,
        path: str,
        query: dict[str, str],
        headers: dict[str, str],
        body: bytes,
    ) -> None:
        json_body: dict[str, Any] | None = None
        if body:
            try:
                decoded: Any = json.loads(body.decode("utf-8"))
            except (UnicodeDecodeError, ValueError):
                decoded = None
            if isinstance(decoded, dict):
                json_body = cast(dict[str, Any], decoded)

        record = RequestRecord(
            method=method,
            raw_path=path,
            query=query,
            headers=headers,
            body=body,
            json_body=json_body,
        )
        self.requests.append(record)
        route, signed, params = match_route(method, path)
        record.route = route
        record.signed = signed

        if route is None:
            self.respond(handler, record, FakeResponse(404, {"message": "Not Found"}))
            return

        if signed:
            error = self.authenticate_signed(record, method, path, query, body)
            if error is not None:
                record.auth_ok = False
                self.respond(handler, record, error)
                return
            record.auth_ok = True

        forced = self.take_override(method, path)
        if forced is not None:
            self.respond(handler, record, forced)
            return

        response: FakeResponse
        if route == "healthz":
            response = FakeResponse(200, {"ok": True})
        elif route == "register":
            response = self.handle_register(record)
        elif route == "list_chats":
            response = FakeResponse(200, {"chats": self.chats})
        elif route == "create_chat":
            response = self.handle_create_chat(record)
        elif route == "get_messages":
            response = self.handle_get_messages(record, params["chat_id"])
        elif route == "send_message":
            response = self.handle_send_message(record, params["chat_id"])
        elif route == "close_chat":
            response = self.handle_close_chat(params["chat_id"])
        elif route == "create_attachment":
            response = self.handle_create_attachment(record, params["chat_id"])
        elif route == "attachment_url":
            response = FakeResponse(
                200,
                {
                    "url": "https://s3.example.test/object?X-Amz-Signature=stub",
                    "expires_at": "2026-11-19T15:10:00Z",
                },
            )
        else:
            response = self.error_response(404, "NOT_FOUND", "Unknown route")
        self.respond(handler, record, response)

    def authenticate_signed(
        self,
        record: RequestRecord,
        method: str,
        path: str,
        query: dict[str, str],
        body: bytes,
    ) -> FakeResponse | None:
        headers = record.headers
        device_id = headers.get("x-device-id", "")
        timestamp = headers.get("x-timestamp", "")
        nonce = headers.get("x-nonce", "")
        signature = headers.get("x-signature", "")
        record.timestamp = timestamp
        record.nonce = nonce
        if not all([device_id, timestamp, nonce, signature]):
            return self.error_response(
                401, "INVALID_SIGNATURE", "Missing authentication headers"
            )
        if not (timestamp.isascii() and timestamp.isdigit()):
            return self.error_response(
                401, "INVALID_TIMESTAMP", "Request timestamp outside the ±300 s window"
            )
        if abs(self.server_now() - int(timestamp)) > 300:
            return self.error_response(
                401, "INVALID_TIMESTAMP", "Request timestamp outside the ±300 s window"
            )
        if device_id != self.device_id:
            return self.error_response(401, "INVALID_SIGNATURE", "Unknown device")
        if not UUID_V4_RE.fullmatch(nonce):
            return self.error_response(401, "INVALID_SIGNATURE", "Invalid nonce")
        record.nonce_reused = nonce in self.seen_nonces
        self.seen_nonces.add(nonce)
        sts = string_to_sign(method, path, query, body, timestamp, nonce)
        if not verify_signature(self.public_key_b64, signature, sts):
            return self.error_response(
                401, "INVALID_SIGNATURE", "Signature verification failed"
            )
        return None

    def take_override(self, method: str, path: str) -> FakeResponse | None:
        for override in self.overrides:
            if override.consumed:
                continue
            if override.method is not None and override.method != method:
                continue
            if override.path_pattern.fullmatch(path) is None:
                continue
            if override.once:
                override.consumed = True
            return override.response
        return None

    def respond(
        self,
        handler: BaseHTTPRequestHandler,
        record: RequestRecord,
        response: FakeResponse,
    ) -> None:
        if response.delay_seconds > 0:
            time.sleep(response.delay_seconds)
        if response.raw_body is not None:
            data = response.raw_body
        elif response.payload is not None:
            data = json.dumps(response.payload, separators=(",", ":")).encode("utf-8")
        else:
            data = b""
        record.status = response.status
        record.response = response.payload
        try:
            handler.send_response(response.status)
            if "Content-Type" not in response.headers:
                handler.send_header("Content-Type", "application/json")
            for key, value in response.headers.items():
                handler.send_header(key, value)
            handler.send_header("Content-Length", str(len(data)))
            handler.end_headers()
            if data:
                handler.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError):
            pass

    # ----------------------------------------------------------- default routes

    def handle_register(self, record: RequestRecord) -> FakeResponse:
        body = record.json_body
        if body is None:
            return self.error_response(
                400, "INVALID_BODY", "Body must be a JSON object"
            )
        machine_id = str(body.get("machine_id", "")).strip().lower()
        public_key = str(body.get("public_key", ""))
        app_version = str(body.get("app_version", ""))
        timestamp_value = body.get("timestamp")
        attestation = str(body.get("attestation", ""))
        if not re.fullmatch(r"[0-9a-f]{32}", machine_id):
            return self.error_response(
                400, "INVALID_BODY", "machine_id must be 32 lowercase hex characters"
            )
        try:
            public_key_raw = base64.b64decode(public_key, validate=True)
        except (ValueError, TypeError):
            return self.error_response(
                400,
                "INVALID_BODY",
                "public_key must be base64 of a 32-byte Ed25519 key",
            )
        if len(public_key_raw) != 32:
            return self.error_response(
                400,
                "INVALID_BODY",
                "public_key must be base64 of a 32-byte Ed25519 key",
            )
        if not app_version:
            return self.error_response(400, "INVALID_BODY", "app_version is required")
        if not isinstance(timestamp_value, (int, str)) or isinstance(
            timestamp_value, bool
        ):
            return self.error_response(
                401,
                "ATTESTATION_EXPIRED",
                "Registration timestamp outside the ±300 s window",
            )
        timestamp_text = str(timestamp_value)
        if not (timestamp_text.isascii() and timestamp_text.isdigit()):
            return self.error_response(
                401,
                "ATTESTATION_EXPIRED",
                "Registration timestamp outside the ±300 s window",
            )
        if abs(self.server_now() - int(timestamp_text)) > 300:
            return self.error_response(
                401,
                "ATTESTATION_EXPIRED",
                "Registration timestamp outside the ±300 s window",
            )
        if self.attestation_secret is not None:
            expected = compute_attestation(
                self.attestation_secret,
                machine_id,
                public_key,
                app_version,
                timestamp_text,
            )
            if not hmac.compare_digest(expected, attestation):
                return self.error_response(
                    401, "INVALID_ATTESTATION", "Attestation verification failed"
                )
        return FakeResponse(
            200,
            {
                "device_id": derive_device_id(machine_id),
                "registered_at": FIXED_TIME,
                "created": True,
            },
        )

    def handle_create_chat(self, record: RequestRecord) -> FakeResponse:
        body = record.json_body
        if body is None:
            return self.error_response(
                400, "INVALID_BODY", "Body must be a JSON object"
            )
        subject = str(body.get("subject", "")).strip()
        message_body = str(body.get("message", ""))
        client_msg_id = str(body.get("client_msg_id", "")) or None
        if not 1 <= len(subject) <= 100:
            return self.error_response(
                400, "INVALID_BODY", "subject must be 1-100 characters"
            )
        if not 1 <= len(message_body) <= 4000:
            return self.error_response(
                400, "INVALID_BODY", "message must be 1-4000 characters"
            )
        if (
            client_msg_id is not None
            and CLIENT_MSG_ID_RE.fullmatch(client_msg_id) is None
        ):
            return self.error_response(
                400, "INVALID_BODY", "client_msg_id must be 8-64 chars of [A-Za-z0-9-]"
            )
        system_info = body.get("system_info")
        if isinstance(system_info, dict):
            for key in ("os_version", "kernel", "app_version"):
                value = cast(dict[str, Any], system_info).get(key)
                if value is not None and len(str(value)) > 200:
                    return self.error_response(
                        400, "INVALID_BODY", "system_info value too long"
                    )
        if client_msg_id is not None and client_msg_id in self.created_chats:
            chat, first = self.created_chats[client_msg_id]
            return FakeResponse(
                200, {"chat": chat, "message": first, "deduplicated": True}
            )
        chat = default_chat(DEFAULT_CHAT_ID, subject)
        first = default_message(
            DEFAULT_CHAT_ID,
            message_body,
            message_id="1700000000000001000",
            client_msg_id=client_msg_id,
        )
        if client_msg_id is not None:
            self.created_chats[client_msg_id] = (chat, first)
        return FakeResponse(201, {"chat": chat, "message": first})

    def handle_get_messages(self, record: RequestRecord, chat_id: str) -> FakeResponse:
        after = record.query.get("after")
        if after is not None and not (after.isascii() and after.isdigit()):
            return self.error_response(
                400, "INVALID_BODY", "after must be a message id"
            )
        limit = record.query.get("limit")
        if limit is not None:
            try:
                parsed_limit = int(limit)
            except ValueError:
                return self.error_response(
                    400, "INVALID_BODY", "limit must be an integer"
                )
            _ = parsed_limit
        return FakeResponse(
            200,
            {
                "chat_id": chat_id,
                "messages": self.messages,
                "has_more": self.messages_has_more,
            },
        )

    def handle_send_message(self, record: RequestRecord, chat_id: str) -> FakeResponse:
        body = record.json_body
        if body is None:
            return self.error_response(
                400, "INVALID_BODY", "Body must be a JSON object"
            )
        text = str(body.get("body", ""))
        client_msg_id = str(body.get("client_msg_id", ""))
        attachment_ids = body.get("attachment_ids") or []
        if CLIENT_MSG_ID_RE.fullmatch(client_msg_id) is None:
            return self.error_response(
                400, "INVALID_BODY", "client_msg_id must be 8-64 chars of [A-Za-z0-9-]"
            )
        if not isinstance(attachment_ids, list):
            return self.error_response(
                400, "INVALID_BODY", "attachment_ids must be a list of at most 4 ids"
            )
        attachment_list = cast(list[object], attachment_ids)
        if len(attachment_list) > 4:
            return self.error_response(
                400, "INVALID_BODY", "attachment_ids must be a list of at most 4 ids"
            )
        for item in attachment_list:
            if ATT_ID_RE.fullmatch(str(item)) is None:
                return self.error_response(
                    400,
                    "INVALID_BODY",
                    "attachment_ids must reference uploaded objects",
                )
        if len(text) > 4000 or (not text.strip() and not attachment_list):
            return self.error_response(
                400,
                "INVALID_BODY",
                "body must be 1-4000 characters (or attachments present)",
            )
        if client_msg_id in self.sent_messages:
            return FakeResponse(
                200,
                {"message": self.sent_messages[client_msg_id], "deduplicated": True},
            )
        message = default_message(
            chat_id,
            text,
            message_id="1700000000000002000",
            client_msg_id=client_msg_id,
        )
        self.sent_messages[client_msg_id] = message
        return FakeResponse(201, {"message": message})

    def handle_close_chat(self, chat_id: str) -> FakeResponse:
        return FakeResponse(
            200, {"chat": default_chat(chat_id, "Help", status="closed")}
        )

    def handle_create_attachment(
        self, record: RequestRecord, chat_id: str
    ) -> FakeResponse:
        _ = chat_id
        body = record.json_body
        if body is None:
            return self.error_response(
                400, "INVALID_BODY", "Body must be a JSON object"
            )
        filename = str(body.get("filename", ""))
        try:
            size_bytes = int(body.get("size_bytes", 0))
        except (TypeError, ValueError):
            return self.error_response(
                400, "INVALID_BODY", "size_bytes must be an integer"
            )
        content_type = str(body.get("content_type", ""))
        if not filename:
            return self.error_response(400, "INVALID_BODY", "filename is required")
        if not 1 <= size_bytes <= 10 * 1024 * 1024:
            return self.error_response(
                413, "ATTACHMENT_TOO_LARGE", "Attachments must be 1-10485760 bytes"
            )
        if content_type not in ALLOWED_CONTENT_TYPES:
            return self.error_response(
                400, "INVALID_BODY", f"content_type not allowed: {content_type}"
            )
        return FakeResponse(
            200,
            {
                "attachment_id": DEFAULT_ATT_ID,
                "upload_url": "https://s3.example.test/upload?X-Amz-Signature=stub",
                "expires_at": "2026-11-19T15:10:00Z",
                "content_type": content_type,
            },
        )


class _HTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    fake: FakeKelpieServer


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "FakeKelpie/1.0"

    def log_message(self, format: str, *args: object) -> None:
        _ = format, args

    def do_GET(self) -> None:
        self._handle("GET")

    def do_POST(self) -> None:
        self._handle("POST")

    def _handle(self, method: str) -> None:
        path, _, raw_query = self.path.partition("?")
        query = parse_query(raw_query)
        headers = {key.lower(): value for key, value in self.headers.items()}
        try:
            content_length = int(headers.get("content-length", "0"))
        except ValueError:
            content_length = 0
        body = self.rfile.read(content_length) if content_length > 0 else b""
        server = cast(_HTTPServer, self.server)
        server.fake.handle(self, method, path, query, headers, body)
