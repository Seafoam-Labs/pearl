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
import socket
import struct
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
    content_length: int = 0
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
    (
        "PUT",
        re.compile(r"^/s3/upload/(?P<att_id>att_[0-9a-f]{32})$"),
        "s3_upload",
        False,
    ),
    (
        "GET",
        re.compile(r"^/s3/object/(?P<att_id>att_[0-9a-f]{32})$"),
        "s3_object",
        False,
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


def sanitize_filename(filename: str) -> str:
    basename = filename.replace("\\", "/").rsplit("/", 1)[-1]
    cleaned = re.sub(r"[^A-Za-z0-9._-]", "_", basename)
    return cleaned[:100]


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
        self.registered_public_key: str | None = None
        self.clock_offset_seconds = clock_offset_seconds
        self.requests: list[RequestRecord] = []
        self.overrides: list[Override] = []
        self.seen_nonces: set[str] = set()
        self.chats: list[dict[str, Any]] = []
        self.messages: list[dict[str, Any]] = []
        self.messages_has_more = False
        self.created_chats: dict[str, tuple[dict[str, Any], dict[str, Any]]] = {}
        self.sent_messages: dict[str, dict[str, Any]] = {}
        self.chat_messages: dict[str, list[dict[str, Any]]] = {}
        self.attachment_meta: dict[str, dict[str, Any]] = {}
        self.s3_objects: dict[str, bytes] = {}
        self.s3_download_delay: float = 0.0
        self.s3_upload_read_delay: float = 0.0
        self._next_attachment_counter = 0
        self.expired_chats: set[str] = set()
        self.removed_chats: set[str] = set()
        self.revoked = False
        self.dynamic_chat_ids = False
        self.max_page_size: int | None = None
        self.ws_server: FakeWsServer | None = None
        self.lock = threading.RLock()
        self._next_chat_counter = 0
        self._next_message_id_value = 1700000000000002000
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

    def next_message_id(self) -> str:
        with self.lock:
            self._next_message_id_value += 1
            return str(self._next_message_id_value)

    def next_chat_id(self) -> str:
        alphabet = "abcdefghijklmnopqrstuvwxyz234567"
        with self.lock:
            self._next_chat_counter += 1
            value = self._next_chat_counter
        chars = []
        for _ in range(26):
            chars.append(alphabet[value % 32])
            value //= 32
        return "dvr_" + "".join(reversed(chars))

    def next_attachment_id(self) -> str:
        with self.lock:
            index = self._next_attachment_counter
            self._next_attachment_counter += 1
        if index == 0:
            return DEFAULT_ATT_ID
        return f"att_{index:032x}"

    def s3_upload_url(self, att_id: str) -> str:
        return f"{self.base_url}/s3/upload/{att_id}?X-Amz-Signature=stub"

    def s3_object_url(self, att_id: str) -> str:
        return f"{self.base_url}/s3/object/{att_id}?X-Amz-Signature=stub"

    def presign_attachment(
        self,
        *,
        chat_id: str = DEFAULT_CHAT_ID,
        filename: str = "probe.txt",
        size_bytes: int,
        content_type: str = "text/plain",
        attachment_id: str | None = None,
    ) -> dict[str, Any]:
        att_id = attachment_id or self.next_attachment_id()
        meta = {
            "attachment_id": att_id,
            "chat_id": chat_id,
            "filename": filename,
            "sanitized_filename": sanitize_filename(filename),
            "size_bytes": size_bytes,
            "content_type": content_type,
        }
        with self.lock:
            self.attachment_meta[att_id] = meta
        return {
            "attachment_id": att_id,
            "upload_url": self.s3_upload_url(att_id),
            "expires_at": "2026-11-19T15:10:00Z",
            "content_type": content_type,
        }

    def seed_uploaded_attachment(
        self,
        data: bytes,
        *,
        chat_id: str = DEFAULT_CHAT_ID,
        filename: str = "probe.txt",
        content_type: str = "text/plain",
        attachment_id: str | None = None,
    ) -> dict[str, Any]:
        created = self.presign_attachment(
            chat_id=chat_id,
            filename=filename,
            size_bytes=len(data),
            content_type=content_type,
            attachment_id=attachment_id,
        )
        att_id = created["attachment_id"]
        with self.lock:
            self.s3_objects[att_id] = data
        return created

    def delete_s3_object(self, att_id: str) -> None:
        with self.lock:
            self.s3_objects.pop(att_id, None)

    def find_chat(self, chat_id: str) -> dict[str, Any] | None:
        with self.lock:
            for chat in self.chats:
                if chat.get("chat_id") == chat_id:
                    return chat
        return None

    def upsert_chat(self, chat: dict[str, Any]) -> None:
        with self.lock:
            for index, existing in enumerate(self.chats):
                if existing.get("chat_id") == chat.get("chat_id"):
                    self.chats[index] = chat
                    return
            self.chats.append(chat)

    def add_chat(
        self, chat: dict[str, Any], messages: list[dict[str, Any]] | None = None
    ) -> None:
        with self.lock:
            self.upsert_chat(chat)
            self.chat_messages[chat["chat_id"]] = list(messages or [])

    def add_message(self, chat_id: str, message: dict[str, Any]) -> None:
        with self.lock:
            self.chat_messages.setdefault(chat_id, []).append(message)
            chat = self.find_chat(chat_id)
            if chat is not None and str(message.get("created_at", "")) > str(
                chat.get("last_activity", "")
            ):
                chat["last_activity"] = message["created_at"]

    def add_staff_message(
        self,
        chat_id: str,
        body: str,
        *,
        author: str = "Support · Ada",
        push: bool = False,
    ) -> dict[str, Any]:
        message = default_message(
            chat_id,
            body,
            direction="staff",
            author=author,
            message_id=self.next_message_id(),
        )
        with self.lock:
            self.add_message(chat_id, message)
        if push and self.ws_server is not None:
            self.ws_server.broadcast_json(
                {"type": "message.new", "chat_id": chat_id, "message": message}
            )
        return message

    def push_message(self, chat_id: str, message: dict[str, Any]) -> None:
        if self.ws_server is not None:
            self.ws_server.broadcast_json(
                {"type": "message.new", "chat_id": chat_id, "message": message}
            )

    def push_chat_closed(self, chat_id: str) -> None:
        if self.ws_server is not None:
            self.ws_server.broadcast_json({"type": "chat.closed", "chat_id": chat_id})

    def mark_chat_closed(
        self, chat_id: str, *, push: bool = False
    ) -> dict[str, Any] | None:
        with self.lock:
            chat = self.find_chat(chat_id)
            if chat is None:
                return None
            was_open = chat.get("status") == "open"
            chat["status"] = "closed"
        if was_open and push:
            self.push_chat_closed(chat_id)
        return chat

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
            content_length=int(headers.get("content-length", "0") or "0"),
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
            if self.revoked:
                self.respond(
                    handler,
                    record,
                    self.error_response(
                        403, "DEVICE_REVOKED", "This device has been revoked"
                    ),
                )
                return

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
            with self.lock:
                response = FakeResponse(200, {"chats": list(self.chats)})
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
            response = self.handle_attachment_url(params["chat_id"], params["att_id"])
        elif route == "s3_upload":
            response = self.handle_s3_upload(record, params["att_id"])
        elif route == "s3_object":
            response = self.handle_s3_object(params["att_id"])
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
        public_key_b64 = self.registered_public_key or self.public_key_b64
        if not verify_signature(public_key_b64, signature, sts):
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
        self.registered_public_key = public_key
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
        with self.lock:
            if client_msg_id is not None and client_msg_id in self.created_chats:
                chat, first = self.created_chats[client_msg_id]
                return FakeResponse(
                    200, {"chat": chat, "message": first, "deduplicated": True}
                )
            chat_id = self.next_chat_id() if self.dynamic_chat_ids else DEFAULT_CHAT_ID
            chat = default_chat(chat_id, subject)
            first = default_message(
                chat_id,
                message_body,
                message_id=self.next_message_id(),
                client_msg_id=client_msg_id,
            )
            self.upsert_chat(chat)
            self.chat_messages.setdefault(chat_id, []).append(first)
            if client_msg_id is not None:
                self.created_chats[client_msg_id] = (chat, first)
        return FakeResponse(201, {"chat": chat, "message": first})

    def handle_get_messages(self, record: RequestRecord, chat_id: str) -> FakeResponse:
        after = record.query.get("after")
        if after is not None and not (after.isascii() and after.isdigit()):
            return self.error_response(
                400, "INVALID_BODY", "after must be a message id"
            )
        parsed_limit = 50
        limit = record.query.get("limit")
        if limit is not None:
            try:
                parsed_limit = int(limit)
            except ValueError:
                return self.error_response(
                    400, "INVALID_BODY", "limit must be an integer"
                )
            if parsed_limit < 1 or parsed_limit > 100:
                return self.error_response(
                    400, "INVALID_BODY", "limit must be between 1 and 100"
                )
        with self.lock:
            if chat_id in self.expired_chats:
                return self.error_response(410, "CHAT_EXPIRED", "This chat has expired")
            if chat_id in self.removed_chats:
                return self.error_response(404, "UNKNOWN_CHAT", "Chat not found")
            if chat_id not in self.chat_messages:
                return FakeResponse(
                    200,
                    {
                        "chat_id": chat_id,
                        "messages": self.messages,
                        "has_more": self.messages_has_more,
                    },
                )
            messages = list(self.chat_messages.get(chat_id, []))
            if after is not None:
                after_num = int(after)
                messages = [
                    item
                    for item in messages
                    if int(str(item.get("id", "0"))) > after_num
                ]
            effective_limit = parsed_limit
            if self.max_page_size is not None:
                effective_limit = min(effective_limit, self.max_page_size)
            page = messages[:effective_limit]
            has_more = len(messages) > len(page)
        return FakeResponse(
            200,
            {
                "chat_id": chat_id,
                "messages": page,
                "has_more": has_more,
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
        with self.lock:
            if chat_id in self.expired_chats:
                return self.error_response(410, "CHAT_EXPIRED", "This chat has expired")
            if chat_id in self.removed_chats:
                return self.error_response(404, "UNKNOWN_CHAT", "Chat not found")
            chat = self.find_chat(chat_id)
            if chat is not None and chat.get("status") == "closed":
                return self.error_response(409, "CHAT_CLOSED", "This chat is closed")
            message_attachments: list[dict[str, Any]] = []
            for item in attachment_list:
                att_id = str(item)
                meta = self.attachment_meta.get(att_id)
                data = self.s3_objects.get(att_id)
                if meta is None or data is None:
                    return self.error_response(
                        400,
                        "INVALID_BODY",
                        "attachment_ids must reference uploaded objects",
                    )
                if meta["chat_id"] != chat_id:
                    return self.error_response(
                        400, "INVALID_BODY", "attachment belongs to another chat"
                    )
                if len(data) != meta["size_bytes"]:
                    return self.error_response(
                        400, "INVALID_BODY", "attachment size does not match upload"
                    )
                message_attachments.append(
                    {
                        "id": att_id,
                        "name": meta["sanitized_filename"],
                        "size_bytes": meta["size_bytes"],
                        "content_type": meta["content_type"],
                        "url": "",
                    }
                )
            if client_msg_id in self.sent_messages:
                return FakeResponse(
                    200,
                    {
                        "message": self.sent_messages[client_msg_id],
                        "deduplicated": True,
                    },
                )
            message = default_message(
                chat_id,
                text,
                message_id=self.next_message_id(),
                client_msg_id=client_msg_id,
                attachments=message_attachments,
            )
            self.sent_messages[client_msg_id] = message
            if chat_id in self.chat_messages:
                self.add_message(chat_id, message)
        return FakeResponse(201, {"message": message})

    def handle_close_chat(self, chat_id: str) -> FakeResponse:
        with self.lock:
            if chat_id in self.expired_chats:
                return self.error_response(410, "CHAT_EXPIRED", "This chat has expired")
            if chat_id in self.removed_chats:
                return self.error_response(404, "UNKNOWN_CHAT", "Chat not found")
            chat = self.find_chat(chat_id)
            if chat is None:
                return FakeResponse(
                    200, {"chat": default_chat(chat_id, "Help", status="closed")}
                )
            was_open = chat.get("status") == "open"
            chat["status"] = "closed"
            result = dict(chat)
        if was_open:
            self.push_chat_closed(chat_id)
        return FakeResponse(200, {"chat": result})

    def handle_create_attachment(
        self, record: RequestRecord, chat_id: str
    ) -> FakeResponse:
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
            self.presign_attachment(
                chat_id=chat_id,
                filename=filename,
                size_bytes=size_bytes,
                content_type=content_type,
            ),
        )

    def handle_attachment_url(self, chat_id: str, att_id: str) -> FakeResponse:
        with self.lock:
            meta = self.attachment_meta.get(att_id)
        if meta is None or meta["chat_id"] != chat_id:
            return self.error_response(
                404, "UNKNOWN_ATTACHMENT", "Attachment not found"
            )
        return FakeResponse(
            200,
            {
                "url": self.s3_object_url(att_id),
                "expires_at": "2026-11-19T15:10:00Z",
            },
        )

    def handle_s3_upload(self, record: RequestRecord, att_id: str) -> FakeResponse:
        if not record.query.get("X-Amz-Signature"):
            return FakeResponse(403, raw_body=b"")
        with self.lock:
            meta = self.attachment_meta.get(att_id)
        if meta is None:
            return FakeResponse(404, raw_body=b"")
        if len(record.body) != record.content_length:
            return FakeResponse(400, raw_body=b"")
        content_type = record.headers.get("content-type", "")
        if content_type != meta["content_type"]:
            return FakeResponse(403, raw_body=b"")
        with self.lock:
            self.s3_objects[att_id] = record.body
        return FakeResponse(200, raw_body=b"")

    def handle_s3_object(self, att_id: str) -> FakeResponse:
        with self.lock:
            meta = self.attachment_meta.get(att_id)
            data = self.s3_objects.get(att_id)
        if meta is None or data is None:
            return FakeResponse(
                404,
                raw_body=b"<Error><Code>NoSuchKey</Code></Error>",
                headers={"Content-Type": "application/xml"},
            )
        return FakeResponse(
            200,
            raw_body=data,
            headers={"Content-Type": meta["content_type"]},
            delay_seconds=self.s3_download_delay,
        )


class FakeWsConnection:
    def __init__(
        self,
        server: FakeWsServer,
        sock: socket.socket,
        query: dict[str, str],
        headers: dict[str, str],
    ) -> None:
        self.server = server
        self.sock = sock
        self.query = query
        self.headers = headers
        self.send_lock = threading.Lock()
        self.closed = False
        self.ping_received = 0
        self.pong_received = 0
        self.close_received = 0
        self.ping_times: list[float] = []
        self.reader: threading.Thread | None = None

    def send_frame(self, opcode: int, payload: bytes, fin: bool = True) -> bool:
        header = bytearray()
        header.append((0x80 if fin else 0) | (opcode & 0x0F))
        length = len(payload)
        if length < 126:
            header.append(length)
        elif length < 65536:
            header.append(126)
            header += struct.pack("!H", length)
        else:
            header.append(127)
            header += struct.pack("!Q", length)
        with self.send_lock:
            if self.closed:
                return False
            try:
                self.sock.sendall(bytes(header) + payload)
                return True
            except OSError:
                self.closed = True
                return False

    def send_text(self, text: str) -> bool:
        return self.send_frame(0x1, text.encode("utf-8"))

    def send_json(self, payload: dict[str, Any]) -> bool:
        return self.send_text(json.dumps(payload, separators=(",", ":")))

    def send_fragmented_text(self, parts: list[str], delay: float = 0.02) -> bool:
        if not parts:
            return self.send_text("")
        for index, part in enumerate(parts):
            final = index == len(parts) - 1
            opcode = 0x1 if index == 0 else 0x0
            if not self.send_frame(opcode, part.encode("utf-8"), fin=final):
                return False
            if not final and delay > 0:
                time.sleep(delay)
        return True

    def send_binary(self, payload: bytes) -> bool:
        return self.send_frame(0x2, payload)

    def send_ping(self, payload: bytes = b"ping") -> bool:
        return self.send_frame(0x9, payload)

    def close(self, *, send_frame: bool = True) -> None:
        with self.send_lock:
            if self.closed:
                return
            if send_frame:
                try:
                    self.sock.sendall(b"\x88\x00")
                except OSError:
                    pass
            self.closed = True
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                self.sock.close()
            except OSError:
                pass

    def _recv_exact(self, count: int) -> bytes | None:
        data = b""
        while len(data) < count:
            try:
                chunk = self.sock.recv(count - len(data))
            except OSError:
                return None
            if not chunk:
                return None
            data += chunk
        return data

    def read_loop(self) -> None:
        while not self.closed:
            head = self._recv_exact(2)
            if head is None:
                break
            first, second = head[0], head[1]
            opcode = first & 0x0F
            masked = (second & 0x80) != 0
            length = second & 0x7F
            if length == 126:
                ext = self._recv_exact(2)
                if ext is None:
                    break
                length = struct.unpack("!H", ext)[0]
            elif length == 127:
                ext = self._recv_exact(8)
                if ext is None:
                    break
                length = struct.unpack("!Q", ext)[0]
            mask = self._recv_exact(4) if masked else b""
            payload = self._recv_exact(length) if length else b""
            if payload is None or (masked and mask is None):
                break
            if masked and mask:
                payload = bytes(payload[i] ^ mask[i % 4] for i in range(len(payload)))
            if opcode == 0x9:
                self.ping_received += 1
                self.ping_times.append(time.monotonic())
                self.send_frame(0xA, payload)
            elif opcode == 0xA:
                self.pong_received += 1
            elif opcode == 0x8:
                self.close_received += 1
                self.send_frame(0x8, b"")
                break
            elif opcode == 0x1:
                self.server.received_texts.append(payload.decode("utf-8", "replace"))
        self.closed = True
        try:
            self.sock.close()
        except OSError:
            pass


class FakeWsServer:
    def __init__(
        self,
        *,
        seed_hex: str,
        machine_id: str,
        signed_path: str = "/prod",
        clock_offset_seconds: int = 0,
    ) -> None:
        self.seed = bytes.fromhex(seed_hex)
        self.machine_id = machine_id.lower()
        self.device_id = derive_device_id(self.machine_id)
        self.public_key_b64 = derive_public_key_b64(self.seed)
        self.signed_path = signed_path
        self.clock_offset_seconds = clock_offset_seconds
        self.http_server: FakeKelpieServer | None = None
        self.revoked = False
        self.quota_exceeded = False
        self.reject_queue: list[tuple[int, dict[str, Any] | None]] = []
        self.handshake_requests: list[dict[str, Any]] = []
        self.connections: list[FakeWsConnection] = []
        self.received_texts: list[str] = []
        self.seen_nonces: set[str] = set()
        self.lock = threading.RLock()
        self._listener: socket.socket | None = None
        self._thread: threading.Thread | None = None
        self.port: int | None = None

    @property
    def url(self) -> str:
        assert self.port is not None
        return f"ws://127.0.0.1:{self.port}{self.signed_path}"

    def start(self) -> Self:
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.1", 0))
        listener.listen(16)
        self._listener = listener
        self.port = int(listener.getsockname()[1])
        self._thread = threading.Thread(target=self._accept_loop, daemon=True)
        self._thread.start()
        return self

    def stop(self) -> None:
        with self.lock:
            connections = list(self.connections)
        for connection in connections:
            connection.close(send_frame=False)
        if self._listener is not None:
            try:
                self._listener.close()
            except OSError:
                pass
            self._listener = None
        if self._thread is not None:
            self._thread.join(timeout=5)
            self._thread = None

    def __enter__(self) -> Self:
        return self.start()

    def __exit__(self, *_: object) -> None:
        self.stop()

    def server_now(self) -> int:
        return int(time.time()) + self.clock_offset_seconds

    def reject_next(
        self,
        status: int,
        payload: dict[str, Any] | None = None,
        *,
        times: int = 1,
    ) -> None:
        with self.lock:
            for _ in range(times):
                self.reject_queue.append((status, payload))

    def _accept_loop(self) -> None:
        listener = self._listener
        assert listener is not None
        while True:
            try:
                sock, _ = listener.accept()
            except OSError:
                return
            thread = threading.Thread(
                target=self._handle_socket, args=(sock,), daemon=True
            )
            thread.start()

    def _http_response(
        self, sock: socket.socket, status: int, body: dict[str, Any] | None
    ) -> None:
        reason = {
            101: "Switching Protocols",
            401: "Unauthorized",
            403: "Forbidden",
            429: "Too Many Requests",
        }.get(status, "Error")
        data = (
            json.dumps(body, separators=(",", ":")).encode("utf-8")
            if body is not None
            else b""
        )
        response = (
            f"HTTP/1.1 {status} {reason}\r\n"
            "Content-Type: application/json\r\n"
            f"Content-Length: {len(data)}\r\n"
            "Connection: close\r\n\r\n"
        ).encode("ascii") + data
        try:
            sock.sendall(response)
        except OSError:
            pass
        try:
            sock.close()
        except OSError:
            pass

    def _handle_socket(self, sock: socket.socket) -> None:
        sock.settimeout(5.0)
        data = b""
        try:
            while b"\r\n\r\n" not in data:
                chunk = sock.recv(4096)
                if not chunk:
                    sock.close()
                    return
                data += chunk
                if len(data) > 65536:
                    sock.close()
                    return
        except OSError:
            try:
                sock.close()
            except OSError:
                pass
            return
        header_text = data.split(b"\r\n\r\n", 1)[0].decode("latin-1")
        lines = header_text.split("\r\n")
        request_line = lines[0]
        parts = request_line.split(" ")
        if len(parts) < 2:
            self._http_response(sock, 400, None)
            return
        path_with_query = parts[1]
        path, _, raw_query = path_with_query.partition("?")
        query = parse_query(raw_query)
        headers = {}
        for line in lines[1:]:
            if ":" in line:
                key, value = line.split(":", 1)
                headers[key.strip().lower()] = value.strip()
        record: dict[str, Any] = {
            "path": path,
            "query": dict(query),
            "headers": headers,
            "status": 0,
            "device_id": query.get("device_id"),
            "timestamp": query.get("timestamp"),
            "nonce": query.get("nonce"),
            "signature": query.get("signature"),
        }
        with self.lock:
            self.handshake_requests.append(record)
            reject = self.reject_queue.pop(0) if self.reject_queue else None
        if reject is not None:
            status, payload = reject
            record["status"] = status
            self._http_response(sock, status, payload)
            return
        if self.revoked:
            record["status"] = 403
            self._http_response(
                sock,
                403,
                {
                    "error": {
                        "code": "DEVICE_REVOKED",
                        "message": "This device has been revoked",
                    }
                },
            )
            return
        if self.quota_exceeded:
            record["status"] = 403
            self._http_response(
                sock,
                403,
                {
                    "error": {
                        "code": "QUOTA_EXCEEDED",
                        "message": "Maximum 3 concurrent connections per device",
                    }
                },
            )
            return
        device_id = str(query.get("device_id", ""))
        timestamp = str(query.get("timestamp", ""))
        nonce = str(query.get("nonce", ""))
        signature = str(query.get("signature", ""))
        if path != self.signed_path:
            record["status"] = 404
            self._http_response(sock, 404, None)
            return
        if not all([device_id, timestamp, nonce, signature]):
            record["status"] = 401
            self._http_response(
                sock,
                401,
                {
                    "error": {
                        "code": "INVALID_SIGNATURE",
                        "message": "Missing connect parameters",
                    }
                },
            )
            return
        if (
            not (timestamp.isascii() and timestamp.isdigit())
            or abs(self.server_now() - int(timestamp)) > 300
        ):
            record["status"] = 401
            self._http_response(
                sock,
                401,
                {
                    "error": {
                        "code": "INVALID_TIMESTAMP",
                        "message": "Connect timestamp outside the ±300 s window",
                    }
                },
            )
            return
        expected_public_key = self.public_key_b64
        expected_device_id = self.device_id
        if self.http_server is not None:
            if self.http_server.registered_public_key is not None:
                expected_public_key = self.http_server.registered_public_key
            expected_device_id = derive_device_id(self.http_server.machine_id)
        if device_id != expected_device_id:
            record["status"] = 401
            self._http_response(
                sock,
                401,
                {"error": {"code": "INVALID_SIGNATURE", "message": "Unknown device"}},
            )
            return
        if UUID_V4_RE.fullmatch(nonce) is None:
            record["status"] = 401
            self._http_response(
                sock,
                401,
                {"error": {"code": "INVALID_SIGNATURE", "message": "Invalid nonce"}},
            )
            return
        with self.lock:
            record["nonce_reused"] = nonce in self.seen_nonces
            self.seen_nonces.add(nonce)
        signed_query = {k: v for k, v in query.items() if k != "signature"}
        sts = string_to_sign(
            "GET", self.signed_path, signed_query, b"", timestamp, nonce
        )
        if not verify_signature(expected_public_key, signature, sts):
            record["status"] = 401
            self._http_response(
                sock,
                401,
                {
                    "error": {
                        "code": "INVALID_SIGNATURE",
                        "message": "Signature verification failed",
                    }
                },
            )
            return
        key = headers.get("sec-websocket-key", "")
        accept = base64.b64encode(
            hashlib.sha1(
                (key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")
            ).digest()
        ).decode("ascii")
        response = (
            "HTTP/1.1 101 Switching Protocols\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
        ).encode("ascii")
        try:
            sock.sendall(response)
        except OSError:
            try:
                sock.close()
            except OSError:
                pass
            return
        sock.settimeout(None)
        connection = FakeWsConnection(self, sock, query, headers)
        with self.lock:
            record["status"] = 101
            self.connections.append(connection)
        connection.reader = threading.Thread(target=connection.read_loop, daemon=True)
        connection.reader.start()

    def live_connections(self) -> list[FakeWsConnection]:
        with self.lock:
            return [
                connection for connection in self.connections if not connection.closed
            ]

    def wait_for_connection(
        self, count: int = 1, timeout: float = 5.0
    ) -> FakeWsConnection:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            live = self.live_connections()
            if len(live) >= count:
                return live[count - 1]
            time.sleep(0.01)
        raise AssertionError(
            f"timed out waiting for {count} WS connection(s): accepted={len(self.connections)} live={len(self.live_connections())}"
        )

    def broadcast_json(self, payload: dict[str, Any]) -> int:
        sent = 0
        for connection in self.live_connections():
            if connection.send_json(payload):
                sent += 1
        return sent

    def broadcast_text(self, text: str) -> int:
        sent = 0
        for connection in self.live_connections():
            if connection.send_text(text):
                sent += 1
        return sent

    def drop_all(self) -> None:
        with self.lock:
            connections = list(self.connections)
        for connection in connections:
            connection.close(send_frame=False)

    def close_all(self) -> None:
        with self.lock:
            connections = list(self.connections)
        for connection in connections:
            connection.close(send_frame=True)

    def total_pings(self) -> int:
        with self.lock:
            return sum(connection.ping_received for connection in self.connections)

    def wait_for_ping_count(self, minimum: int, timeout: float = 5.0) -> int:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            count = self.total_pings()
            if count >= minimum:
                return count
            time.sleep(0.02)
        raise AssertionError(
            f"timed out waiting for {minimum} client ping(s): got {self.total_pings()}"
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

    def do_PUT(self) -> None:
        self._handle("PUT")

    def _handle(self, method: str) -> None:
        path, _, raw_query = self.path.partition("?")
        query = parse_query(raw_query)
        headers = {key.lower(): value for key, value in self.headers.items()}
        try:
            content_length = int(headers.get("content-length", "0"))
        except ValueError:
            content_length = 0
        slow_upload = (
            method == "PUT" and path.startswith("/s3/upload/") and content_length > 0
        )
        if slow_upload:
            fake = getattr(self.server, "fake", None)
            delay = (
                float(getattr(fake, "s3_upload_read_delay", 0.0))
                if fake is not None
                else 0.0
            )
            if delay > 0:
                chunks: list[bytes] = []
                remaining = content_length
                while remaining > 0:
                    chunk = self.rfile.read(min(16384, remaining))
                    if not chunk:
                        break
                    chunks.append(chunk)
                    remaining -= len(chunk)
                    time.sleep(delay)
                body = b"".join(chunks)
            else:
                body = self.rfile.read(content_length)
        else:
            body = self.rfile.read(content_length) if content_length > 0 else b""
        server = cast(_HTTPServer, self.server)
        server.fake.handle(self, method, path, query, headers, body)
