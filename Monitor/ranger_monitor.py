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
import sys
import threading
import time
from dataclasses import asdict, dataclass
from email.message import EmailMessage
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

from alerts import Look, Problem, Seen, Tracked, check_containers, current_problems, events_since, forget_shutdown, lost_events, step
from docker_api import ERRORS, Docker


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
    problems, missing = [], {}
    now = sample["timestamp"]
    temp = sample["temperature"]
    if temp is None or temp < rules.temperature:
        hot_since = None
        if temp is None:
            missing["temperature"] = "Temperature sensor unavailable"
    else:
        if previous is None or not 0 < now - previous <= 2 * rules.interval or hot_since is None:
            hot_since = now
        if now - hot_since >= rules.duration:
            problems.append(Problem("temperature", f"Temperature at or above {rules.temperature:g}°C for {rules.duration:g} seconds"))
    if sample["diskPercent"] is None:
        missing["disk"] = "Disk usage unavailable"
    elif sample["diskPercent"] >= rules.disk:
        problems.append(Problem("disk", f"Disk usage at or above {rules.disk:g}%"))
    return hot_since, problems, missing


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
        if ((url.scheme, bool(token)) not in (("https", True), ("http", False))
                or not url.hostname or url.username is not None or url.password is not None
                or url.path not in ("", "/") or url.query or url.fragment or failures < 1):
            raise ValueError("Configure an HTTPS peer origin with a token, or an HTTP peer origin without one, "
                             "and a positive failure count")
        return cls(url.hostname, url.port or (443 if token else 80), token, failures)

    def reachable(self):
        connection = http.client.HTTPSConnection if self.token else http.client.HTTPConnection
        conn = connection(self.host, self.port, timeout=5)
        try:
            conn.request("GET", "/v1/health", headers={"Authorization": "Bearer " + self.token} if self.token else {})
            response = conn.getresponse()
            return response.status == 200 and json.loads(response.read(1024)).get("fresh") is True
        except (OSError, http.client.HTTPException, ValueError, AttributeError):
            return False
        finally:
            conn.close()


def check_peer(peer, online):
    if peer.reachable():
        return True
    # Without a connection of its own, the monitor cannot know if the peer is off.
    return False if online() else None


class History:
    def __init__(self, path):
        self.path = path
        with self.connection() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS samples (at REAL PRIMARY KEY, body TEXT NOT NULL,
                    hot_since REAL, rule TEXT NOT NULL, alerts TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS peer (target TEXT PRIMARY KEY, failures INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS state (one INTEGER PRIMARY KEY CHECK (one = 1), body TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS news (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
                CREATE TABLE IF NOT EXISTS receiver (name TEXT PRIMARY KEY, told INTEGER NOT NULL,
                    shows_problems INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS registration (server TEXT PRIMARY KEY, token TEXT NOT NULL UNIQUE,
                    key BLOB NOT NULL, topic TEXT NOT NULL, team TEXT NOT NULL, environment TEXT NOT NULL,
                    told INTEGER, shows_problems INTEGER NOT NULL, retry_at REAL NOT NULL);
                DROP TABLE IF EXISTS mail;
            """)

    @contextlib.contextmanager
    def connection(self):
        with contextlib.closing(sqlite3.connect(self.path)) as db, db:
            yield db

    def record(self, sample, rules, peer=None, reachable=None, look=None):
        now = sample["timestamp"]
        rule = json.dumps([rules.interval, rules.temperature, rules.duration])
        with self.connection() as db:
            # Discard future-dated samples after a system clock correction.
            db.execute("DELETE FROM samples WHERE at > ?", (now,))
            row = db.execute("SELECT at, hot_since, rule FROM samples ORDER BY at DESC LIMIT 1").fetchone()
            previous, hot_since, old_rule = row or (None, None, None)
            hot_since, problems, missing = evaluate(sample, rules, previous, hot_since if rule == old_rule else None)
            if peer:
                target = f"{peer.host}:{peer.port}"
                db.execute("DELETE FROM peer WHERE target != ?", (target,))
                row = db.execute("SELECT failures FROM peer WHERE target = ?", (target,)).fetchone()
                failures = row[0] if row else 0
                if reachable is not None:
                    failures = 0 if reachable else failures + 1
                db.execute("INSERT OR REPLACE INTO peer VALUES (?, ?)", (target, failures))
                if failures >= peer.failures:
                    problems.append(Problem("peer", f"{peer.host} does not answer"))
            else:
                db.execute("DELETE FROM peer")
            db.execute("INSERT OR REPLACE INTO samples VALUES (?, ?, ?, ?, ?)",
                       (now, json.dumps(sample), hot_since, rule,
                        json.dumps([problem.text for problem in problems] + list(missing.values()))))
            db.execute("DELETE FROM samples WHERE at < ?", (now - 86400,))
            return self.update_alerts(db, now, problems, list(missing), look)

    def update_alerts(self, db, now, problems, unknown, look):
        row = db.execute("SELECT body FROM state").fetchone()
        state = json.loads(row[0]) if row else {"looked": now, "seen": {}, "tracked": {}}
        looked = state["looked"]
        seen = {name: Seen(**fields) for name, fields in state["seen"].items()}
        tracked = {key: Tracked(**fields) for key, fields in state["tracked"].items()}
        if look:
            if look.events_lost:
                forget_shutdown(seen, looked)
            seen, found = check_containers(seen, look)
            looked, problems = look.at, problems + found
        else:
            unknown = unknown + ["container:"]
        changed = step(tracked, problems, now, unknown)
        news = current_problems(tracked)
        db.execute("INSERT OR REPLACE INTO state VALUES (1, ?)", (json.dumps(dict(
            looked=looked, seen={name: asdict(value) for name, value in seen.items()},
            tracked={key: asdict(value) for key, value in tracked.items()})),))
        if not changed:
            db.execute("UPDATE news SET body = ?", (json.dumps(news),))
            return None
        db.execute("INSERT INTO news (body) VALUES (?)", (json.dumps(news),))
        db.execute("DELETE FROM news WHERE id < (SELECT max(id) FROM news)")
        return news

    def latest_news(self):
        with self.connection() as db:
            row = db.execute("SELECT id, body FROM news ORDER BY id DESC LIMIT 1").fetchone()
        return (row[0], json.loads(row[1])) if row else (0, [])

    def looked(self):
        with self.connection() as db:
            return json.loads(db.execute("SELECT body FROM state").fetchone()[0])["looked"]

    def fresh(self, max_age):
        with self.connection() as db:
            latest = db.execute("SELECT max(at) FROM samples").fetchone()[0]
        return latest is not None and -5 <= time.time() - latest <= max_age

    def snapshot(self):
        with self.connection() as db:
            rows = db.execute("SELECT body, alerts FROM samples ORDER BY at").fetchall()
        history = [json.loads(row[0]) for row in rows]
        return dict(sample=history[-1], history=history, alerts=json.loads(rows[-1][1]))


def news_text(news):
    return "\n".join(news or ["All is OK again"])


def deliver(history):
    news_id, problems = history.latest_news()
    with history.connection() as db:
        told, shows_problems = db.execute(
            "SELECT told, shows_problems FROM receiver WHERE name = 'mail'").fetchone() or (0, False)
    if news_id <= told:
        return
    if problems or shows_problems:
        send_mail(news_text(problems))
    with history.connection() as db:
        db.execute("INSERT OR REPLACE INTO receiver VALUES ('mail', ?, ?)", (news_id, bool(problems)))


def send_mail(text):
    msg = EmailMessage()
    msg["Subject"] = "Ranger alert update: " + socket.gethostname()
    msg["From"] = os.environ["RANGER_SMTP_FROM"]
    msg["To"] = os.environ["RANGER_SMTP_TO"]
    msg.set_content(text)
    with smtplib.SMTP(os.environ["RANGER_SMTP_HOST"], int(os.getenv("RANGER_SMTP_PORT", "587")), timeout=10) as smtp:
        smtp.starttls(context=ssl.create_default_context())
        if os.getenv("RANGER_SMTP_USER"):
            smtp.login(os.environ["RANGER_SMTP_USER"], os.environ["RANGER_SMTP_PASSWORD"])
        smtp.send_message(msg)


class JSONHandler(BaseHTTPRequestHandler):
    def reply(self, status, obj):
        data = json.dumps(obj, allow_nan=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class Handler(JSONHandler):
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
            fresh = self.server.history.fresh(self.server.max_age)
            return self.reply(200 if fresh else 503, {"fresh": fresh})
        if self.path != "/v1/status":
            return self.reply(404, {"error": "Unknown endpoint"})
        status = self.server.history.snapshot()
        try:
            rows, error = [dict(id=row.id, name=row.name, image=row.image, state=row.state)
                           for row in self.server.docker.containers()], None
        except ERRORS:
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
            if not any(row.id == container_id for row in self.server.docker.containers()):
                return self.reply(404, {"error": "Container no longer exists"})
            self.server.docker.control(container_id, command)
        except ERRORS:
            return self.reply(502, {"error": "Docker did not confirm the operation"})
        self.reply(200, {"ok": True})


def serve(history, docker, token, max_age):
    server = ThreadingHTTPServer(("127.0.0.1", int(os.getenv("RANGER_PORT", "8765"))), Handler)
    server.authorization = ("Bearer " + token).encode()
    server.widget_token = hmac.digest(token.encode(), b"ranger/widget-summary/v1", "sha256").hex()
    server.widget_authorization = ("Bearer " + server.widget_token).encode()
    server.controls = os.getenv("RANGER_CONTROL") == "1"
    server.history = history
    server.docker = docker
    server.max_age = max_age
    threading.Thread(target=server.serve_forever, daemon=True).start()
    logging.warning("Ranger listening on 127.0.0.1:%d", server.server_port)


class HealthHandler(JSONHandler):
    def version_string(self):
        return "Ranger"

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.path != "/v1/health":
            return self.reply(404, {"error": "Unknown endpoint"})
        fresh = self.server.history.fresh(self.server.max_age)
        self.reply(200 if fresh else 503, {"fresh": fresh})


class HealthServer(ThreadingHTTPServer):
    max_clients, max_client_seconds = 4, 5

    def __init__(self, port, history, max_age):
        self.history, self.max_age, self.deadlines = history, max_age, {}
        super().__init__(("", port), HealthHandler)

    def verify_request(self, request, client_address):
        return len(self.deadlines) < self.max_clients

    def process_request(self, request, client_address):
        self.deadlines[request] = time.monotonic() + self.max_client_seconds
        super().process_request(request, client_address)

    def shutdown_request(self, request):
        self.deadlines.pop(request, None)
        super().shutdown_request(request)

    def service_actions(self):
        # A socket timeout starts again with each byte, so it does not stop a client that sends one byte at a time.
        for request, deadline in list(self.deadlines.items()):
            if time.monotonic() > deadline:
                with contextlib.suppress(OSError):
                    request.shutdown(socket.SHUT_RDWR)

    def handle_error(self, request, client_address):
        if not isinstance(sys.exc_info()[1], OSError):
            super().handle_error(request, client_address)


def serve_health(history, port, max_age):
    server = HealthServer(port, history, max_age)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    logging.warning("Ranger answers health checks on port %d", server.server_port)


def open_history():
    return History(os.environ.get("RANGER_DB", "ranger.sqlite3"))


def open_docker():
    return Docker(os.getenv("DOCKER_HOST") or "unix:///var/run/docker.sock")


def load_push():
    try:
        import push
    except ImportError:
        raise ValueError("Alerts on a phone need the Ranger image on the server") from None
    return push


def open_apple(push):
    key, key_id = os.getenv("RANGER_APNS_KEY"), os.getenv("RANGER_APNS_KEY_ID")
    if not key or not key_id:
        raise ValueError("Set RANGER_APNS_KEY and RANGER_APNS_KEY_ID on the server")
    return push.Apple(key, key_id)


def register(text):
    push = load_push()
    phone = push.Registration.parse(push.decode(text))
    answer = push.register(open_history(), open_apple(push), phone, time.time())
    try:
        open_docker().containers()
        containers = True
    except ERRORS:
        containers = False
    reading = collect()
    # Without a path, the reading is about the file system of the container.
    disk = reading["diskPercent"] is not None and "RANGER_DISK_PATH" in os.environ
    return dict(containers=containers, temperature=reading["temperature"] is not None, disk=disk,
                apple=answer and dict(status=answer[0], reason=answer[1]))


def unregister(text):
    push = load_push()
    push.unregister(open_history(), push.server_id(push.decode(text)))
    return {}


def command(args):
    commands = dict(register=register, unregister=unregister)
    if len(args) != 2 or args[0] not in commands:
        raise SystemExit("Usage: ranger_monitor.py [register|unregister <base64 of JSON>]")
    try:
        print(json.dumps(commands[args[0]](args[1])))
    except ValueError as error:
        raise SystemExit(str(error))
    except (OSError, sqlite3.Error) as error:
        raise SystemExit(f"The alert sender has a problem: {error}")


def main():
    token = os.environ.get("RANGER_TOKEN", "")
    if token and not re.fullmatch(r"[A-Za-z0-9._~-]{32,}", token):
        raise SystemExit("Set RANGER_TOKEN to at least 32 URL-safe characters")
    rules = Rules(int(os.getenv("RANGER_INTERVAL", "60")), float(os.getenv("RANGER_TEMP_C", "80")),
                  int(os.getenv("RANGER_HOT_SECONDS", "300")), float(os.getenv("RANGER_DISK_PERCENT", "90")))
    email = bool(os.getenv("RANGER_SMTP_HOST"))
    if email:
        for name in ["FROM", "TO"] + (["PASSWORD"] if os.getenv("RANGER_SMTP_USER") else []):
            if not os.getenv("RANGER_SMTP_" + name):
                raise SystemExit("Set RANGER_SMTP_" + name)
    history = open_history()
    peer = Peer.configured()
    docker = open_docker()
    apple = None
    if os.getenv("RANGER_APNS_KEY") or os.getenv("RANGER_APNS_KEY_ID"):
        try:
            push = load_push()
            apple = open_apple(push)
        except ValueError as error:
            logging.warning("No alerts on phones: %s", error)

    executor = ThreadPoolExecutor(max_workers=2)
    probe = pushing = None

    def push_news():
        try:
            push.deliver(history, apple, time.time())
        except Exception:
            logging.exception("Push failed, the next sample tries again")

    def sample(look=None):
        nonlocal probe, pushing
        reachable = None
        if probe is not None and probe.done():
            reachable = probe.result()
            probe = None
        if peer and probe is None:
            probe = executor.submit(check_peer, peer, push.online if apple else lambda: True)
        reading = collect()
        reading["freshFor"] = max(300, 2 * rules.interval + 5)
        news = history.record(reading, rules, peer, reachable, look)
        if news is not None:
            logging.warning("News: %s", news_text(news).replace("\n", "; "))
        if apple and (pushing is None or pushing.done()):
            pushing = executor.submit(push_news)

    sample()
    max_age = 2 * rules.interval + 5
    if token:
        serve(history, docker, token, max_age)
    if os.getenv("RANGER_HEALTH_PORT"):
        serve_health(history, int(os.environ["RANGER_HEALTH_PORT"]), max_age)
    if email:
        def mail_loop():
            while True:
                try:
                    deliver(history)
                except Exception:
                    logging.exception("SMTP delivery failed, the next attempt sends the latest state")
                time.sleep(15)
        threading.Thread(target=mail_loop, daemon=True).start()

    timeout = min(10, rules.interval / 2)
    answered, stored, trusted, back = None, None, 0, None
    while True:
        deadline = time.monotonic() + rules.interval
        try:
            looked = history.looked()
            before, stored = stored, docker.stored_events(timeout)
            events_lost = lost_events(stored, before, looked)
            if events_lost:
                if before and stored:
                    trusted = stored[0]
                else:
                    # After a crash, Docker ends the containers that are left, with the same events as a stop by the user.
                    trusted = back or time.time()
            events = docker.events(events_since(looked, trusted, time.time()), max(0, deadline - time.monotonic()), timeout)
            look = Look(time.time(), docker.containers(timeout), events, events_lost)
            if answered is False:
                logging.warning("Docker answers again")
            answered, back = True, None
        except ERRORS as error:
            if answered is not False:
                logging.warning("Docker does not answer, container alerts wait: %s", error)
            answered, stored, look, back = False, None, None, None
            while time.monotonic() < deadline:
                time.sleep(min(1, max(0, deadline - time.monotonic())))
                back = (back or time.time()) if docker.answers() else None
        sample(look)


if __name__ == "__main__":
    if sys.argv[1:]:
        command(sys.argv[1:])
    else:
        main()
