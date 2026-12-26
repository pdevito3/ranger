from __future__ import annotations

import base64
import json
import logging
import re
import subprocess
from dataclasses import dataclass
from uuid import UUID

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
            if not re.fullmatch(pattern, str(request.get(name))):
                raise ValueError(f"The app sent no valid {name}")
        return cls(server, request["token"].lower(), base64.b64decode(request["key"]), request["topic"],
                   request["team"], request["environment"])


def payload(phone, problems, **more):
    """Return the body of a push. Only the phone can read the problems."""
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


class Apple:
    def __init__(self, key, key_id):
        """A web form can replace the line ends of the .p8 text with spaces, or remove them."""
        try:
            self.key = load_der_private_key(base64.b64decode(re.sub(r"-----[^-]+-----|\s", "", key), validate=True), None)
        except ValueError:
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
        """Return the status and the reason. The status is None if there was no answer."""
        headers = {"authorization": "bearer " + self.signature(phone.team, now), "apns-topic": phone.topic,
                   "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": phone.server,
                   "apns-expiration": str(int(now) + 86400)}
        # Each user of the host can read the arguments of a process, so curl gets all values through stdin.
        config = [f"url = {quoted(ORIGINS[phone.environment] + '/3/device/' + phone.token)}", f"data-binary = {quoted(body)}",
                  *[f"header = {quoted(name + ': ' + value)}" for name, value in headers.items()]]
        try:
            done = subprocess.run(["curl", "--config", "-", "--http2", "--silent", "--show-error", "--max-time", "10",
                                   "--write-out", "\n%{http_code}"],
                                  input="\n".join(config), text=True, capture_output=True, timeout=15)
        except subprocess.TimeoutExpired:
            return None, "No answer in 15 seconds"
        if done.returncode:
            return None, done.stderr.strip()
        answer, _, status = done.stdout.rpartition("\n")
        try:
            return int(status), json.loads(answer or "{}").get("reason")
        except (ValueError, AttributeError):
            return int(status), None


def push(history, apple, phone, body, now, told, shows_problems):
    status, reason = apple.send(phone, body, now)
    row, values = "WHERE server = ? AND token = ?", (phone.server, phone.token)
    with history.connection() as db:
        if status == 200:
            db.execute("UPDATE registration SET told = ?, shows_problems = ?, retry_at = 0 " + row,
                       (told, shows_problems, *values))
        elif status == 410 or reason in ("BadDeviceToken", "DeviceTokenNotForTopic"):
            db.execute("DELETE FROM registration " + row, values)
        else:
            db.execute("UPDATE registration SET retry_at = ? " + row, (now + WAIT_SECONDS if status else 0, *values))
    return status, reason


def register(history, apple, phone, now):
    """Return the answer of Apple to a test push, or None if an earlier push already reached the phone."""
    try:
        body = payload(phone, [], test=True)
    except ValueError:
        raise ValueError("The app sent no valid key") from None
    same = phone.server, phone.token
    with history.connection() as db:
        db.execute("BEGIN IMMEDIATE")
        told, shows_problems = db.execute("SELECT told, shows_problems FROM registration WHERE server = ? OR token = ? "
                                          "ORDER BY token = ? DESC", (*same, phone.token)).fetchone() or (None, False)
        db.execute("DELETE FROM registration WHERE server = ? OR token = ?", same)
        # News would replace the test push or arrive before it, so it waits.
        db.execute("INSERT INTO registration VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                   (*same, phone.key, phone.topic, phone.team, phone.environment, told, shows_problems,
                    now + TEST_SECONDS if told is None else 0))
    return push(history, apple, phone, body, now, 0, False) if told is None else None


def unregister(history, server):
    with history.connection() as db:
        db.execute("DELETE FROM registration WHERE server = ?", (server,))


def deliver(history, apple, now):
    news_id, problems = history.latest_news()
    with history.connection() as db:
        # A later time than the longest wait comes from a clock that was wrong.
        rows = db.execute("SELECT * FROM registration WHERE coalesce(told, 0) < ? AND (? OR shows_problems) "
                          "AND retry_at NOT BETWEEN ? AND ?", (news_id, bool(problems), now, now + WAIT_SECONDS)).fetchall()
    for *fields, told, shows_problems, retry_at in rows:
        phone = Registration(*fields)
        status, reason = push(history, apple, phone, payload(phone, problems), now, news_id, bool(problems))
        answer = f"Apple answered {status} {reason or ''}".rstrip() if status else "no connection to Apple"
        if answer != apple.logged:
            logging.warning("Push: %s", answer if status else f"{answer}, {reason}")
            apple.logged = answer
