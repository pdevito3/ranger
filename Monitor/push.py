from __future__ import annotations

import base64
import json
import logging
import re
import socket
import subprocess
from dataclasses import astuple, dataclass
from urllib.parse import urlsplit
from uuid import UUID

from cryptography.exceptions import UnsupportedAlgorithm
from cryptography.hazmat.primitives import hashes, hpke
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey
from cryptography.hazmat.primitives.serialization import load_der_private_key

ORIGINS = {"sandbox": "https://api.sandbox.push.apple.com", "production": "https://api.push.apple.com"}
SUITE = hpke.Suite(hpke.KEM.X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.CHACHA20_POLY1305)
INFO = b"ranger/alert/v1"
MOST_PROBLEMS, MOST_TEXT = 20, 2800  # Apple accepts 4096 bytes, and sealing and base64 add a third.
SIGNATURE_SECONDS = 2400  # Apple accepts a signature for an hour, and wants the same one for 20 minutes.
WAIT_SECONDS = 900
TEST_SECONDS = 30
LATE = "Apple did not answer in time"
STORE_SECONDS = 30 * 86400  # Apple stores the latest push for a phone that is off, for 30 days at most.
SAME_PHONE = "server = ? AND token = ? AND key = ? AND topic = ? AND team = ? AND environment = ?"


def decode(text):
    try:
        request = json.loads(base64.b64decode(text, validate=True))
    except ValueError:
        request = None
    if not isinstance(request, dict):
        raise ValueError("The request of the app is not base64 of a JSON object")
    return request


def server_id(request):
    """In the form of `uuidString` in Swift, because iOS compares this text with the ID of a local alert."""
    try:
        return str(UUID(request["server"])).upper()
    except (KeyError, ValueError, AttributeError, TypeError):
        raise ValueError("The app sent no valid server") from None


@dataclass(frozen=True)
class Registration:
    server: str
    token: str
    key: bytes
    topic: str
    team: str
    environment: str

    @classmethod
    def parse(cls, request):
        server = server_id(request)
        for name, pattern in dict(token="([0-9a-fA-F]{2}){1,100}", key="[A-Za-z0-9+/]{43}=", topic="[A-Za-z0-9.-]{1,200}",
                                  team="[A-Z0-9]{10}", environment="|".join(ORIGINS)).items():
            value = request.get(name)
            if not isinstance(value, str) or not re.fullmatch(pattern, value):
                raise ValueError(f"The app sent no valid {name}")
        return cls(server, request["token"].lower(), base64.b64decode(request["key"]), request["topic"],
                   request["team"], request["environment"])


def sealed_push(phone, problems, **more):
    for count in range(min(len(problems), MOST_PROBLEMS), -1, -1):
        rest = [f"and {len(problems) - count} more"] if count < len(problems) else []
        text = json.dumps(dict(server=phone.server, problems=problems[:count] + rest, **more)).encode()
        if len(text) <= MOST_TEXT:
            break
    sealed = SUITE.encrypt(text, X25519PublicKey.from_public_bytes(phone.key), info=INFO)
    return json.dumps({"aps": {"alert": {"title": "Ranger", "body": "One of your servers has news."},
                               "sound": "default", "mutable-content": 1},
                       "sealed": base64.b64encode(sealed).decode()})


def base64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def quoted(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def private_key(p8_text):
    """Read the text of a .p8 file, also if its line ends are missing or are spaces."""
    return load_der_private_key(base64.b64decode(re.sub(r"-----[^-]+-----|\s", "", p8_text), validate=True), None)


def online():
    origin = urlsplit(ORIGINS["sandbox"])
    try:
        socket.create_connection((origin.hostname, origin.port or 443), timeout=5).close()
        return True
    except OSError:
        return False


class Apple:
    def __init__(self, key, key_id):
        try:
            self.key = private_key(key)
        except (ValueError, TypeError, UnsupportedAlgorithm):
            self.key = None
        if not isinstance(self.key, ec.EllipticCurvePrivateKey) or self.key.curve.name != "secp256r1":
            raise ValueError("RANGER_APNS_KEY on the server is not the text of a .p8 file")
        self.key_id = key_id.strip()
        self.signatures = {}
        self.logged = None

    def signature(self, team, now):
        made, signature = self.signatures.get(team, (None, None))
        if made is None or not 0 <= now - made < SIGNATURE_SECONDS:
            text = ".".join(base64url(json.dumps(part).encode()) for part in (
                {"alg": "ES256", "kid": self.key_id}, {"iss": team, "iat": int(now)}))
            r, s = decode_dss_signature(self.key.sign(text.encode(), ec.ECDSA(hashes.SHA256())))
            signature = text + "." + base64url(r.to_bytes(32, "big") + s.to_bytes(32, "big"))
            self.signatures[team] = now, signature
        return signature

    def send(self, phone, body, now):
        headers = {"authorization": "bearer " + self.signature(phone.team, now), "apns-topic": phone.topic,
                   "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": phone.server,
                   "apns-expiration": str(int(now) + STORE_SECONDS)}
        # Each user of the host can read the arguments of a process, so curl gets all values through stdin.
        config = [f"url = {quoted(ORIGINS[phone.environment] + '/3/device/' + phone.token)}", f"data-binary = {quoted(body)}",
                  *[f"header = {quoted(name + ': ' + value)}" for name, value in headers.items()]]
        try:
            done = subprocess.run(["curl", "--config", "-", "--http2", "--silent", "--show-error", "--max-time", "10",
                                   "--write-out", "\n%{http_code} %{time_appconnect}"],
                                  input="\n".join(config), text=True, capture_output=True, timeout=15)
        except subprocess.TimeoutExpired:
            return None, LATE
        answer, _, result = done.stdout.rpartition("\n")
        status, connected = result.split()
        if done.returncode:
            return None, LATE if float(connected) else done.stderr.strip()
        try:
            return int(status), json.loads(answer or "{}").get("reason")
        except (ValueError, AttributeError):
            return int(status), None


def push(history, apple, phone, body, now, told, shows_problems, retry_at):
    status, reason = apple.send(phone, body, now)
    # If the phone registered again during the request, the answer is not about the new registration.
    row, values = f"WHERE {SAME_PHONE} AND retry_at = ?", (*astuple(phone), retry_at)
    with history.connection() as db:
        if status == 200:
            db.execute("UPDATE registration SET told = ?, shows_problems = ?, retry_at = 0 " + row,
                       (told, shows_problems, *values))
        elif status == 410 or reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
            db.execute("DELETE FROM registration " + row, values)
        else:
            # After a late answer, the phone possibly shows the push.
            late = reason == LATE
            db.execute("UPDATE registration SET retry_at = ?, shows_problems = shows_problems OR ? " + row,
                       (now + WAIT_SECONDS if status or late else 0, late and shows_problems, *values))
    return status, reason


def register(history, apple, phone, now):
    try:
        body = sealed_push(phone, [], test=True)
    except ValueError:
        raise ValueError("The app sent no valid key") from None
    retry_at = now + TEST_SECONDS
    with history.connection() as db:
        db.execute("BEGIN IMMEDIATE")
        told, shows_problems = db.execute(
            f"SELECT told, shows_problems FROM registration WHERE {SAME_PHONE} AND retry_at = 0", astuple(phone)
        ).fetchone() or (None, False)
        if told is None:
            shows_problems = db.execute("SELECT coalesce(max(shows_problems), 0) FROM registration "
                                        "WHERE server = ? OR token = ?", (phone.server, phone.token)).fetchone()[0]
        db.execute("DELETE FROM registration WHERE server = ? OR token = ?", (phone.server, phone.token))
        # News would replace the test push or arrive before it, so it waits.
        db.execute("INSERT INTO registration VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                   (*astuple(phone), told, shows_problems, retry_at if told is None else 0))
    return push(history, apple, phone, body, now, 0, False, retry_at) if told is None else None


def unregister(history, server):
    with history.connection() as db:
        db.execute("DELETE FROM registration WHERE server = ?", (server,))


def deliver(history, apple, now):
    news_id, problems = history.latest_news()
    with history.connection() as db:
        rows = db.execute("SELECT * FROM registration WHERE coalesce(told, 0) < ? AND (? OR shows_problems) "
                          "AND retry_at NOT BETWEEN ? AND ?", (news_id, bool(problems), now, now + WAIT_SECONDS)).fetchall()
    for *fields, told, shows_problems, retry_at in rows:
        phone = Registration(*fields)
        status, reason = push(history, apple, phone, sealed_push(phone, problems), now, news_id, bool(problems), retry_at)
        if status:
            answer = f"Apple answered {status} {reason or ''}".rstrip()
        else:
            answer = LATE if reason == LATE else "no connection to Apple"
        if answer != apple.logged:
            logging.warning("Push: %s", answer if status or reason == LATE else f"{answer}, {reason}")
            apple.logged = answer
