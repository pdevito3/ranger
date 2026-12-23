#!/usr/bin/env python3
"""Ranger's per-host Linux monitor. Requires Python 3.9 or later."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import hmac
import http.client
import json
import logging
import math
import os
import re
import shutil
import smtplib
import socket
import sqlite3
import ssl
import subprocess
import threading
import time
from dataclasses import dataclass
from email.message import EmailMessage
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit


@dataclass(frozen=True)
class Rules:
    interval: int = 60
    temperature: float = 80
    duration: int = 300
    disk: float = 90

    def __post_init__(self):
        if not 1 <= self.interval <= 3600 or self.duration < 0:
            raise ValueError("Invalid sample interval or temperature duration")
        if not math.isfinite(self.temperature) or not 0 < self.disk <= 100:
            raise ValueError("Invalid temperature or disk threshold")


def read_text(path):
    try:
        return path.read_text().strip()
    except OSError:
        return ""


def temperature(sysfs, sensor):
    if sensor:
        paths = [Path(sensor)]
    else:
        paths = []
        for chip in (sysfs / "class/hwmon").glob("hwmon*"):
            if read_text(chip / "name") in {"coretemp", "k10temp", "zenpower", "cpu_thermal"}:
                paths.extend(chip.glob("temp*_input"))
        for zone in (sysfs / "class/thermal").glob("thermal_zone*"):
            if re.search("cpu|soc|x86_pkg", read_text(zone / "type"), re.I):
                paths.append(zone / "temp")
    values = []
    for path in paths:
        try:
            value = int(read_text(path)) / 1000
            if -50 <= value <= 200:
                values.append(value)
        except ValueError:
            continue
    return max(values, default=None)


def collect(sysfs=Path("/sys"), meminfo=Path("/proc/meminfo")):
    memory = disk = load = None
    try:
        kb = {name: int(value) for name, value in re.findall(r"^(\w+):\s+(\d+)", read_text(meminfo), re.M)}
        used = kb["MemTotal"] - kb["MemFree"] - kb["Buffers"] - kb["Cached"] - kb.get("SReclaimable", 0) + kb.get("Shmem", 0)
        memory = round(100 * used / kb["MemTotal"], 2)
    except (KeyError, ZeroDivisionError):
        pass
    try:
        usage = shutil.disk_usage(os.getenv("RANGER_DISK_PATH", "/"))
        disk = round(100 * usage.used / (usage.used + usage.free), 2)
    except (OSError, ZeroDivisionError):
        pass
    try:
        load = os.getloadavg()[0]
    except OSError:
        pass
    return dict(timestamp=time.time(), temperature=temperature(sysfs, os.getenv("RANGER_SENSOR")),
                memoryPercent=memory, diskPercent=disk, load=load)


def evaluate(sample, rules, previous, hot_since):
    alerts = []
    now = sample["timestamp"]
    temp = sample["temperature"]
    if temp is None or temp < rules.temperature:
        hot_since = None
        if temp is None:
            alerts.append("Temperature sensor unavailable")
    else:
        if previous is None or not 0 < now - previous <= 2 * rules.interval or hot_since is None:
            hot_since = now
        if now - hot_since >= rules.duration:
            alerts.append(f"Temperature at or above {rules.temperature:g}°C for {rules.duration:g} seconds")
    if sample["diskPercent"] is None:
        alerts.append("Disk usage unavailable")
    elif sample["diskPercent"] >= rules.disk:
        alerts.append(f"Disk usage at or above {rules.disk:g}%")
    return hot_since, alerts


@dataclass(frozen=True)
class Peer:
    host: str
    port: int
    token: str
    failures: int

    @classmethod
    def configured(cls):
        address = os.getenv("RANGER_PEER_URL")
        if not address:
            return None
        url = urlsplit(address)
        token = os.environ.get("RANGER_PEER_TOKEN", "")
        failures = int(os.getenv("RANGER_PEER_FAILURES", "3"))
        if (url.scheme != "https" or not url.hostname or url.username is not None or url.password is not None
                or url.path not in ("", "/") or url.query or url.fragment or not token or failures < 1):
            raise ValueError("Configure an HTTPS peer origin, token, and positive failure count")
        return cls(url.hostname, url.port or 443, token, failures)

    def reachable(self):
        conn = http.client.HTTPSConnection(self.host, self.port, timeout=5)
        try:
            conn.request("GET", "/v1/health", headers={"Authorization": "Bearer " + self.token})
            response = conn.getresponse()
            return response.status == 200 and json.loads(response.read(1024)).get("fresh") is True
        except (OSError, http.client.HTTPException, ValueError, AttributeError):
            return False
        finally:
            conn.close()


class History:
    def __init__(self, path):
        self.path = path
        with self.connection() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS samples (at REAL PRIMARY KEY, body TEXT NOT NULL,
                    hot_since REAL, rule TEXT NOT NULL, alerts TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS peer (target TEXT PRIMARY KEY, failures INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS mail (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
            """)

    @contextlib.contextmanager
    def connection(self):
        with contextlib.closing(sqlite3.connect(self.path)) as db, db:
            yield db

    def record(self, sample, rules, send_mail, peer=None, reachable=None):
        now = sample["timestamp"]
        rule = json.dumps([rules.interval, rules.temperature, rules.duration])
        with self.connection() as db:
            # Discard future-dated samples after a system clock correction.
            db.execute("DELETE FROM samples WHERE at > ?", (now,))
            row = db.execute("SELECT at, hot_since, rule, alerts FROM samples ORDER BY at DESC LIMIT 1").fetchone()
            previous, hot_since, old_rule, previous_alerts = row or (None, None, None, "[]")
            hot_since, alerts = evaluate(sample, rules, previous, hot_since if rule == old_rule else None)
            if peer:
                target = f"{peer.host}:{peer.port}"
                db.execute("DELETE FROM peer WHERE target != ?", (target,))
                row = db.execute("SELECT failures FROM peer WHERE target = ?", (target,)).fetchone()
                failures = row[0] if row else 0
                if reachable is not None:
                    failures = 0 if reachable else failures + 1
                db.execute("INSERT OR REPLACE INTO peer VALUES (?, ?)", (target, failures))
                if failures >= peer.failures:
                    alerts.append(f"Peer {target} unavailable or stale")
            else:
                db.execute("DELETE FROM peer")
            db.execute("INSERT OR REPLACE INTO samples VALUES (?, ?, ?, ?, ?)",
                       (now, json.dumps(sample), hot_since, rule, json.dumps(alerts)))
            db.execute("DELETE FROM samples WHERE at < ?", (now - 86400,))
            if send_mail and json.loads(previous_alerts) != alerts:
                body = (time.strftime("%Y-%m-%d %H:%M:%S UTC", time.gmtime(now)) + "\n" +
                        "\n".join(alerts or ["All monitored alerts cleared"]))
                db.execute("INSERT INTO mail (body) VALUES (?)", (body,))

    def snapshot(self):
        with self.connection() as db:
            rows = db.execute("SELECT body, alerts FROM samples ORDER BY at").fetchall()
        history = [json.loads(row[0]) for row in rows]
        return dict(sample=history[-1], history=history, alerts=json.loads(rows[-1][1]))


def deliver(history):
    with history.connection() as db:
        pending = db.execute("SELECT id, body FROM mail ORDER BY id LIMIT 1").fetchone()
    if not pending:
        return
    msg = EmailMessage()
    msg["Subject"] = "Ranger alert update: " + socket.gethostname()
    msg["From"] = os.environ["RANGER_SMTP_FROM"]
    msg["To"] = os.environ["RANGER_SMTP_TO"]
    msg.set_content(pending[1])
    with smtplib.SMTP(os.environ["RANGER_SMTP_HOST"], int(os.getenv("RANGER_SMTP_PORT", "587")), timeout=10) as smtp:
        smtp.starttls(context=ssl.create_default_context())
        if os.getenv("RANGER_SMTP_USER"):
            smtp.login(os.environ["RANGER_SMTP_USER"], os.environ["RANGER_SMTP_PASSWORD"])
        smtp.send_message(msg)
    with history.connection() as db:
        db.execute("DELETE FROM mail WHERE id = ?", (pending[0],))


def docker(*args, timeout=20):
    return subprocess.run(["docker", *args], check=True, text=True, timeout=timeout,
                          capture_output=True).stdout


def containers():
    output = docker("ps", "-a", "--no-trunc", "--format", "{{json .}}", timeout=4)
    rows = [json.loads(line) for line in output.splitlines() if line]
    return [dict(id=row["ID"], name=row["Names"], image=row["Image"], state=row["State"])
            for row in rows]


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, obj):
        data = json.dumps(obj, allow_nan=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self, summary=False):
        value = self.headers.get("Authorization", "").encode()
        if hmac.compare_digest(value, self.server.authorization) or (summary and hmac.compare_digest(value, self.server.widget_authorization)):
            return True
        self.reply(401, {"error": "Bearer token required"})
        return False

    def do_GET(self):
        if not self.authorized(summary=self.path == "/v1/summary"):
            return
        if self.path == "/v1/summary":
            with self.server.history.connection() as db:
                body, alerts = db.execute("SELECT body, alerts FROM samples ORDER BY at DESC LIMIT 1").fetchone()
            sample = json.loads(body)
            return self.reply(200, dict(timestamp=sample["timestamp"], temperature=sample["temperature"],
                                        memoryPercent=sample["memoryPercent"], diskPercent=sample["diskPercent"],
                                        load=sample["load"], alertCount=len(json.loads(alerts)),
                                        freshFor=sample.get("freshFor", 300)))
        if self.path == "/v1/health":
            with self.server.history.connection() as db:
                latest = db.execute("SELECT max(at) FROM samples").fetchone()[0]
            fresh = latest is not None and -5 <= time.time() - latest <= self.server.max_age
            return self.reply(200 if fresh else 503, {"fresh": fresh})
        if self.path != "/v1/status":
            return self.reply(404, {"error": "Unknown endpoint"})
        status = self.server.history.snapshot()
        try:
            rows, error = containers(), None
        except (OSError, subprocess.SubprocessError, ValueError, KeyError):
            rows, error = [], "Docker inventory unavailable"
        self.reply(200, dict(status, widgetToken=self.server.widget_token, containers=rows, containersError=error,
                             controlsEnabled=self.server.controls))

    def do_POST(self):
        if not self.authorized():
            return
        action = re.fullmatch(r"/v1/containers/([0-9a-f]{64})/(start|stop|restart)", self.path)
        if not action:
            return self.reply(404, {"error": "Unknown endpoint or container ID"})
        if not self.server.controls:
            return self.reply(403, {"error": "Container controls disabled"})
        container_id, command = action.groups()
        try:
            if not any(row["id"] == container_id for row in containers()):
                return self.reply(404, {"error": "Container no longer exists"})
            docker(command, container_id)
        except (OSError, subprocess.SubprocessError, ValueError, KeyError):
            return self.reply(502, {"error": "Docker did not confirm the operation"})
        self.reply(200, {"ok": True})


def main():
    token = os.environ.get("RANGER_TOKEN", "")
    if not re.fullmatch(r"[A-Za-z0-9._~-]{32,}", token):
        raise SystemExit("Set RANGER_TOKEN to at least 32 URL-safe characters")
    rules = Rules(int(os.getenv("RANGER_INTERVAL", "60")), float(os.getenv("RANGER_TEMP_C", "80")),
                  int(os.getenv("RANGER_HOT_SECONDS", "300")), float(os.getenv("RANGER_DISK_PERCENT", "90")))
    email = bool(os.getenv("RANGER_SMTP_HOST"))
    if email:
        for name in ["FROM", "TO"] + (["PASSWORD"] if os.getenv("RANGER_SMTP_USER") else []):
            if not os.getenv("RANGER_SMTP_" + name):
                raise SystemExit("Set RANGER_SMTP_" + name)
    history = History(os.environ.get("RANGER_DB", "ranger.sqlite3"))
    peer = Peer.configured()

    executor = ThreadPoolExecutor(max_workers=1) if peer else None
    probe = None

    def sample():
        nonlocal probe
        reachable = None
        if probe is not None and probe.done():
            reachable = probe.result()
            probe = None
        if executor is not None and probe is None:
            probe = executor.submit(peer.reachable)
        reading = collect()
        reading["freshFor"] = max(300, 2 * rules.interval + 5)
        history.record(reading, rules, email, peer, reachable)

    sample()
    with ThreadingHTTPServer(("127.0.0.1", int(os.getenv("RANGER_PORT", "8765"))), Handler) as server:
        server.authorization = ("Bearer " + token).encode()
        server.widget_token = hmac.digest(token.encode(), b"ranger/widget-summary/v1", "sha256").hex()
        server.widget_authorization = ("Bearer " + server.widget_token).encode()
        server.controls = os.getenv("RANGER_CONTROL") == "1"
        server.history = history
        server.max_age = 2 * rules.interval + 5
        threading.Thread(target=server.serve_forever, daemon=True).start()
        if email:
            def mail_loop():
                while True:
                    try:
                        deliver(history)
                    except Exception:
                        logging.exception("SMTP delivery failed, message remains queued")
                    time.sleep(15)
            threading.Thread(target=mail_loop, daemon=True).start()
        logging.warning("Ranger listening on 127.0.0.1:%d", server.server_port)
        while True:
            time.sleep(rules.interval)
            sample()


if __name__ == "__main__":
    main()
