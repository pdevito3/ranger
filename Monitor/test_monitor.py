import base64
import contextlib
import http.client
from http.server import BaseHTTPRequestHandler
import io
import json
import os
from pathlib import Path
import re
import select
import socket
import smtplib
import socketserver
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

import ranger_monitor as monitor


class Sampling(unittest.TestCase):
    def test_linux_metrics(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {"RANGER_SENSOR": ""}):
            root = Path(tmp)
            cpu = root / "class/hwmon/hwmon0"
            cpu.mkdir(parents=True)
            (cpu / "name").write_text("coretemp")
            (cpu / "temp1_input").write_text("84500")
            (cpu / "temp2_input").write_text("74000")
            (cpu.parent / "hwmon1").symlink_to(root / "driver-that-is-gone")
            (root / "meminfo").write_text("MemTotal: 100 kB\nMemFree: 10 kB\nMemAvailable: 40 kB\nBuffers: 3 kB\nCached: 20 kB\n"
                                          "Shmem: 2 kB\nSReclaimable: 5 kB\n")
            sample = monitor.collect(root, root / "meminfo")
            self.assertEqual(sample["temperature"], 84.5)
            self.assertEqual(sample["memoryPercent"], 64)
            self.assertIsNotNone(sample["load"])
            self.assertIsNotNone(sample["diskPercent"])

    def test_memory_without_optional_or_required_fields(self):
        with tempfile.TemporaryDirectory() as tmp:
            meminfo = Path(tmp) / "meminfo"
            meminfo.write_text("MemTotal: 100 kB\nMemFree: 10 kB\nBuffers: 3 kB\nCached: 20 kB\n")
            self.assertEqual(monitor.collect(Path(tmp), meminfo)["memoryPercent"], 67)
            meminfo.write_text("MemTotal: 100 kB\nMemFree: 10 kB\nMemAvailable: 40 kB\nCached: 20 kB\n")
            self.assertIsNone(monitor.collect(Path(tmp), meminfo)["memoryPercent"])


class Rates(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.time = 1000
        self.write("stat", "cpu  100 0 100 700 100 0 0 0 0 0\ncpu0 1 1 1 1 1 1 1 1 1 1")
        self.interface("eth0", 5_000, 7_000)
        self.interface("veth1", 1, 1, device=False)
        self.disk("sda", 100, 200)
        self.disk("loop0", 1, 1, device=False)
        self.before = self.read()

    def write(self, path, text):
        path = self.root / path
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def interface(self, name, received, sent, device=True):
        if device:
            self.write(f"class/net/{name}/device/vendor", "")
        self.write(f"class/net/{name}/statistics/rx_bytes", f"{received}\n")
        self.write(f"class/net/{name}/statistics/tx_bytes", f"{sent}\n")

    def disk(self, name, read, written, device=True):
        if device:
            self.write(f"block/{name}/device/model", "")
        self.write(f"block/{name}/stat", f"  9 9 {read} 9 9 9 {written} 9 9 9 9\n")

    def read(self):
        self.time += 10
        with patch.object(monitor.time, "monotonic", return_value=self.time):
            return monitor.read_counters(self.root, self.root)

    def rates(self):
        return monitor.rates(self.before, self.read())

    def test_rates_between_two_samples(self):
        self.write("stat", "cpu  150 0 120 1500 130 0 0 0 50 0")
        self.interface("eth0", 25_000, 8_000)
        self.interface("eth1", 9_000_000, 9_000_000)
        self.interface("veth1", 9_000_000, 9_000_000, device=False)
        self.disk("sda", 120, 1_200)
        self.disk("loop0", 9_000, 9_000, device=False)
        self.assertEqual(self.rates(), {"cpuPercent": 7.78, "network": {"down": 2000, "up": 100}, "diskIO": {"down": 1024, "up": 51200}})

    def test_first_sample_has_no_rates(self):
        self.assertEqual(monitor.rates(None, self.before), {"cpuPercent": None, "network": None, "diskIO": None})

    def test_counters_that_go_back(self):
        self.write("stat", "cpu  1 0 1 7 1 0 0 0 0 0")
        self.interface("eth0", 0, 8_000)
        self.disk("sda", 0, 300)
        self.assertEqual(self.rates(), {"cpuPercent": None, "network": None, "diskIO": None})

    def test_missing_and_damaged_files(self):
        (self.root / "stat").unlink()
        self.write("class/net/eth0/statistics/rx_bytes", "")
        self.write("block/sda/stat", "1 2")
        self.assertEqual(self.rates(), {"cpuPercent": None, "network": None, "diskIO": None})
        nowhere = monitor.read_counters(self.root / "gone", self.root / "gone")
        self.assertEqual(monitor.rates(nowhere, nowhere), {"cpuPercent": None, "network": None, "diskIO": None})

    def test_a_container_does_not_report_its_own_traffic_or_the_disks_of_another_machine(self):
        for file in (self.root / "class/net/eth0/device").iterdir():
            file.unlink()
        (self.root / "class/net/eth0/device").rmdir()
        self.before = self.read()
        self.interface("eth0", 25_000, 8_000, device=False)
        self.disk("sda", 120, 1_200)
        self.write("stat", "cpu  150 0 120 1500 130 0 0 0 50 0")
        self.assertEqual(self.rates(), {"cpuPercent": 7.78, "network": None, "diskIO": None})

    def test_the_interfaces_of_the_host_come_from_the_mounted_folder(self):
        with patch.dict(os.environ, RANGER_HOST_SYS=str(self.root)):
            self.assertEqual(monitor.read_counters(self.root).network, {"eth0": (5_000, 7_000)})


class StoredHistory(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "samples.db"
        patcher = patch.dict(os.environ, RANGER_DB=str(self.path), RANGER_DISK_PATH="/disk")
        patcher.start()
        self.addCleanup(patcher.stop)
        self.now = 1_798_000_020.5
        clock = patch.object(monitor.time, "time", side_effect=lambda: self.now)
        clock.start()
        self.addCleanup(clock.stop)

    def store(self, *samples):
        with monitor.open_history().connection() as db:
            db.executemany("INSERT INTO samples VALUES (?, ?, NULL, '', '[]')",
                           [(sample["timestamp"], json.dumps(sample)) for sample in samples])

    def ask(self, request):
        text = request if isinstance(request, str) else base64.b64encode(json.dumps(request).encode()).decode()
        with contextlib.redirect_stdout(io.StringIO()) as output:
            monitor.command(["history", text])
        self.output = output.getvalue()
        self.assertEqual(self.output.count("\n"), 1)
        return json.loads(self.output)

    def times(self, after):
        return [reading["timestamp"] - self.now for reading in self.ask({"after": after})["readings"]]

    def sample(self, age, **values):
        return dict(dict(timestamp=self.now - age, temperature=None, memoryPercent=None, diskPercent=None, load=None), **values)

    def test_the_last_sample_of_each_minute_oldest_first(self):
        self.store(*(self.sample(age) for age in (0, 10, 30, 60, 80.5, 90)))
        self.assertEqual(self.times(0), [-80.5, -10, 0])
        self.assertEqual(self.ask({"after": 0})["now"], self.now)

    def test_only_samples_after_the_given_time(self):
        self.store(*(self.sample(age) for age in (0, 60, 120, 180)))
        self.assertEqual(self.times(self.now - 120), [-60, 0])
        self.assertEqual(self.times(self.now), [])

    def test_only_the_last_24_hours_and_nothing_in_the_future(self):
        self.store(*(self.sample(age) for age in (-60, 60, 86_399, 86_401)))
        self.assertEqual(self.times(-1), [-86_399, -60])

    def test_all_samples_after_a_correction_of_the_clock(self):
        self.store(self.sample(60), self.sample(3_600))
        self.assertEqual(self.times(self.now + 1), [-3_600, -60])

    def test_values_of_new_and_old_samples(self):
        self.store(self.sample(60, temperature=41.375, load=0.52001953125, freshFor=300),
                   self.sample(0, memoryPercent=64.25, diskPercent=17, cpuPercent=3.5, network=None, diskIO=dict(down=1, up=2), freshFor=300))
        old, new = self.ask({"after": 0})["readings"]
        self.assertEqual(old, dict(timestamp=self.now - 60, temperature=41.38, load=0.52))
        self.assertEqual(new, dict(timestamp=self.now, memoryPercent=64.25, diskPercent=17, cpuPercent=3.5, diskIO=dict(down=1, up=2)))

    def test_no_disk_usage_of_the_container_itself(self):
        self.store(self.sample(0, diskPercent=17, load=1))
        del os.environ["RANGER_DISK_PATH"]
        self.assertEqual(self.ask({"after": 0})["readings"], [dict(timestamp=self.now, load=1)])

    def test_invalid_requests(self):
        self.store(self.sample(0))
        for request in ({}, {"after": None}, {"after": "0"}, {"after": True}, {"after": float("nan")}, {"after": float("inf")},
                        {"after": 10 ** 400}, [0], "%%", ""):
            with self.subTest(request), self.assertRaises(SystemExit) as stop:
                self.ask(request)
            self.assertRegex(stop.exception.code, "^The (app sent no valid time|request of the app is not base64 of a JSON object)$")

    def test_an_answer_while_the_monitor_writes(self):
        self.store(self.sample(0))
        with contextlib.closing(sqlite3.connect(self.path)) as writer:
            writer.execute("BEGIN IMMEDIATE")
            self.assertEqual(self.times(0), [0])
            writer.rollback()

    def test_24_hours_stay_far_below_the_limit_of_the_app(self):
        traffic = dict(down=1_234_567_890, up=1_234_567_890)
        self.store(*(self.sample(age + 0.123456, temperature=104.25, memoryPercent=64.25, diskPercent=17.25, load=12.34, cpuPercent=12.34,
                                 network=traffic, diskIO=traffic, freshFor=300) for age in range(0, 86_400, 30)))
        self.assertGreaterEqual(len(self.ask({"after": 0})["readings"]), 1_440)
        self.assertLess(len(self.output), 0.75 * 512 * 1024)


class PeerSettings(unittest.TestCase):
    def configured(self, url, token=None):
        settings = dict(RANGER_PEER_URL=url, RANGER_PEER_FAILURES="10", **({"RANGER_PEER_TOKEN": token} if token else {}))
        with patch.dict(os.environ, settings, clear=True):
            return monitor.Peer.configured()

    def test_https_with_a_token_or_http_without_one(self):
        self.assertEqual(self.configured("https://nas.example:8443", "peer-token"), monitor.Peer("nas.example", 8443, "peer-token", 10))
        self.assertEqual(self.configured("https://nas.example", "peer-token").port, 443)
        self.assertEqual(self.configured("http://nas.example:8766/"), monitor.Peer("nas.example", 8766, "", 10))
        self.assertEqual(self.configured("http://nas.example").port, 80)

    def test_a_token_never_goes_over_http(self):
        for url, token in (("http://nas.example", "peer-token"), ("https://nas.example", None), ("ftp://nas.example", None),
                           ("http://user@nas.example", None), ("http://nas.example/v1/health", None)):
            with self.subTest(url), self.assertRaises(ValueError):
                self.configured(url, token)


class Alerts(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.history = monitor.History(Path(directory.name) / "samples.db")
        env = {"RANGER_SMTP_HOST": "mail.example", "RANGER_SMTP_FROM": "server@example.com",
               "RANGER_SMTP_TO": "operator@example.com", "RANGER_SMTP_USER": ""}
        for patcher in (patch.dict(os.environ, env), patch("ranger_monitor.smtplib.SMTP")):
            self.smtp = patcher.start()
            self.addCleanup(patcher.stop)
        self.transport = self.smtp.return_value.__enter__.return_value

    def record(self, timestamp, temp, disk=50):
        sample = dict(timestamp=timestamp, temperature=temp, diskPercent=disk, memoryPercent=None, load=None)
        self.news = self.history.record(sample, monitor.Rules(60, 80, 180, 90))
        return self.history.snapshot()["alerts"]

    def mails(self):
        monitor.deliver(self.history)
        return [call.args[0].get_content().strip() for call in self.transport.send_message.call_args_list]

    def test_sustained_heat_across_restart_and_transitions(self):
        self.assertFalse(self.record(0, 80))
        self.assertFalse(self.record(60, 81))
        self.history = monitor.History(self.history.path)
        self.assertFalse(self.record(120, 82))
        self.assertIn("Temperature", self.record(180, 83)[0])
        self.assertEqual(self.mails(), [])
        self.record(240, 83)
        hot = "Temperature at or above 80°C for 180 seconds"
        self.assertEqual(self.mails(), [hot])
        for second in range(300, 660, 60):
            self.assertFalse(self.record(second, 70))
            self.assertEqual(self.mails(), [hot] if second < 600 else [hot, "All is OK again"])

    def test_gaps_and_missing_sensor_reset_duration(self):
        self.record(0, 90)
        self.record(60, 90)
        self.assertFalse(self.record(240, 90))
        self.assertEqual(self.record(300, None), ["Temperature sensor unavailable"])
        self.assertFalse(self.record(360, 90))
        self.assertFalse(self.record(480, 90))

    def test_missing_reading_does_not_open_or_close_an_alert(self):
        for second in (0, 60, 120):
            self.assertEqual(self.record(second, None, None), ["Temperature sensor unavailable", "Disk usage unavailable"])
            self.assertIsNone(self.news)
        self.record(180, 40, 95)
        self.record(240, 40, 95)
        self.assertEqual(self.news, ["Disk usage at or above 90%"])
        for second in range(300, 1200, 60):
            self.record(second, 40, None)
            self.assertIsNone(self.news)

    def test_peer_outage_after_repeated_failure_and_recovery(self):
        peer = monitor.Peer("nas.example", 443, "peer-token", 3)
        for minute, reachable in enumerate([False, True, False, None, False, False, None, True]):
            sample = dict(timestamp=minute * 60, temperature=40, diskPercent=10, memoryPercent=None, load=None)
            news = self.history.record(sample, monitor.Rules(), peer, reachable)
            self.assertEqual(bool(self.history.snapshot()["alerts"]), minute in (5, 6))
            self.assertEqual(news, ["nas.example does not answer"] if minute == 6 else None)
            self.history = monitor.History(self.history.path)

    def test_no_peer_alert_while_the_monitor_has_no_connection(self):
        with socket.create_server(("127.0.0.1", 0)) as closed:
            peer = monitor.Peer("127.0.0.1", closed.getsockname()[1], "", 3)
        def news(minutes, online):
            for minute in minutes:
                sample = dict(timestamp=minute * 60, temperature=40, diskPercent=10, memoryPercent=None, load=None)
                yield self.history.record(sample, monitor.Rules(), peer, monitor.check_peer(peer, lambda: online))
        self.assertEqual(list(news(range(0, 20), online=False)), [None] * 20)
        self.assertEqual(list(news(range(20, 24), online=True)), [None, None, None, ["127.0.0.1 does not answer"]])

    def test_smtp_failure_retries_same_alert(self):
        self.record(0, 20, 95)
        self.record(60, 20, 95)
        self.transport.send_message.side_effect = [smtplib.SMTPException("offline"), None]
        with self.assertRaises(smtplib.SMTPException):
            monitor.deliver(self.history)
        self.assertEqual(self.mails(), ["Disk usage at or above 90%"] * 2)
        self.assertEqual(self.mails(), ["Disk usage at or above 90%"] * 2)
        self.assertEqual(self.transport.starttls.call_count, 2)

    def test_mail_outage_sends_only_the_present_state(self):
        self.record(0, 20, 95)
        self.record(60, 20, 95)
        for second in range(120, 500, 60):
            self.record(second, 20)
        self.assertEqual(self.mails(), [])
        for second in range(500, 681, 60):
            self.record(second, 90, 95)
        self.assertEqual(self.mails(), ["Disk usage at or above 90%"])
        self.record(740, 90, 95)
        self.assertEqual(self.mails()[1:], ["Disk usage at or above 90%\nTemperature at or above 80°C for 180 seconds"])

    def test_mail_outage_leaves_out_a_problem_that_ended(self):
        for second in range(0, 241, 60):
            self.record(second, 90, 95)
        for second in range(300, 661, 60):
            self.record(second, 90)
        self.assertEqual(self.mails(), ["Temperature at or above 80°C for 180 seconds"])

    def test_disk_alert_and_retention(self):
        self.assertTrue(self.record(0, 50, 91))
        self.assertTrue(self.record(86401, 50, None))
        self.assertEqual(len(self.history.snapshot()["history"]), 1)

    def test_database_of_an_older_version(self):
        path = self.history.path.with_name("old.db")
        with contextlib.closing(sqlite3.connect(path)) as db, db:
            db.executescript("""
                CREATE TABLE samples (at REAL PRIMARY KEY, body TEXT NOT NULL,
                    hot_since REAL, rule TEXT NOT NULL, alerts TEXT NOT NULL);
                CREATE TABLE peer (target TEXT PRIMARY KEY, failures INTEGER NOT NULL);
                CREATE TABLE mail (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
                INSERT INTO mail (body) VALUES ('old message');
            """)
            sample = dict(timestamp=60, temperature=90, diskPercent=50, memoryPercent=None, load=None)
            db.execute("INSERT INTO samples VALUES (60, ?, 0, '[60, 80, 180]', '[]')", (json.dumps(sample),))
        self.history = monitor.History(path)
        self.record(120, 90)
        self.assertEqual(len(self.history.snapshot()["history"]), 2)
        self.record(180, 90)
        self.record(240, 90)
        self.assertEqual(self.mails(), ["Temperature at or above 80°C for 180 seconds"])


class FakeDocker(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

    def __init__(self, path):
        self.state, self.events, self.commands, self.looks = "running", [], [], 0
        self.stalled = self.cut = False
        self.stats_requests, self.stats_stalled = 0, False
        super().__init__(str(path), FakeDockerHandler)
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def add_event(self, action, **attributes):
        self.events.append(json.dumps(dict(Action=action, timeNano=time.time_ns(),
                                           Actor=dict(ID="a" * 64, Attributes=attributes))).encode() + b"\n")

    def handle_error(self, request, client_address):
        pass


class FakeDockerHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def do_GET(self):
        if self.server.stalled:
            time.sleep(15)
        elif self.path.startswith("/events?"):
            self.send_response(200)
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.close_connection = True
            until = float(re.search(r"&until=([\d.]+)", self.path)[1])
            time.sleep(max(0, until - time.time()))
            since = float(re.search(r"since=([\d.]+)", self.path)[1])
            for line in [line for line in self.server.events if json.loads(line)["timeNano"] / 1e9 >= since]:
                self.wfile.write(b"%x\r\n%s\r\n" % (len(line), line))
            if self.server.cut and "&filters=" in self.path:
                self.server.cut = False
                return self.wfile.write(b'ff\r\n{"Action"')
            self.wfile.write(b"0\r\n\r\n")
        elif "/stats?" in self.path:
            self.server.stats_requests += 1
            if self.server.stats_stalled:
                time.sleep(15)
            self.answer(dict(cpu_stats=dict(cpu_usage=dict(total_usage=1), system_cpu_usage=1, online_cpus=1), memory_stats=dict(usage=1)))
        else:
            self.server.looks += 1
            self.answer([dict(Id="a" * 64, Names=["/linking/alias", "/web"], Image="nginx", State=self.server.state, Status="", Labels={})])

    def answer(self, value):
        body = json.dumps(value).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        self.server.commands.append(self.path)
        self.send_response(304 if self.path.endswith("/start") else 204)
        self.end_headers()


class Endpoint(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.container_id = "a" * 64
        self.token = "abcd" * 8
        self.docker = FakeDocker(self.root / "docker.sock")
        self.addCleanup(self.docker.server_close)
        self.addCleanup(self.docker.shutdown)

    def launch(self, **settings):
        env = {"RANGER_DB": str(self.root / "history.db"), "DOCKER_HOST": f"unix://{self.root}/docker.sock",
               "RANGER_DISK_PERCENT": "100", **settings}
        process = subprocess.Popen([sys.executable, str(Path(__file__).with_name("ranger_monitor.py"))],
                                   env=env, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
        def cleanup():
            process.terminate()
            process.wait(timeout=5)
            process.stderr.close()
        self.addCleanup(cleanup)
        return process

    def start(self, controls, **settings):
        self.process = self.launch(RANGER_PORT="0", RANGER_TOKEN=self.token, RANGER_CONTROL=str(int(controls)), **settings)
        line = self.process.stderr.readline()
        self.assertIn("127.0.0.1:", line)
        self.port = int(line.rstrip().split(":")[-1])

    def launch_with_health(self, **settings):
        process = self.launch(RANGER_HEALTH_PORT="0", RANGER_INTERVAL="1", **settings)
        line = process.stderr.readline()
        self.assertIn("health checks on port", line)
        self.port = int(line.split()[-1])
        return process

    def wait_for(self, condition):
        deadline = time.monotonic() + 10
        while not condition():
            self.assertLess(time.monotonic(), deadline, "The condition did not become true in time")
            time.sleep(0.05)

    def fetch(self, method, path, auth=True, token=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            headers = {"Authorization": "Bearer " + (token or self.token)} if auth else {}
            conn.request(method, path, headers=headers)
            response = conn.getresponse()
            return response.status, json.loads(response.read())
        finally:
            conn.close()

    def test_local_heat_during_stalled_peer_probe(self):
        with socket.socket() as peer:
            peer.bind(("127.0.0.1", 0))
            peer.listen()
            sensor = self.root / "temperature"
            sensor.write_text("95000")
            self.start(False, RANGER_SENSOR=str(sensor), RANGER_INTERVAL="1", RANGER_HOT_SECONDS="2",
                       RANGER_PEER_URL=f"https://127.0.0.1:{peer.getsockname()[1]}", RANGER_PEER_TOKEN=self.token)
            peer.settimeout(2)
            with peer.accept()[0]:
                deadline = time.monotonic() + 4
                while time.monotonic() < deadline:
                    _, summary = self.fetch("GET", "/v1/status")
                    if any("Temperature at or above" in alert for alert in summary["alerts"]):
                        return
                    time.sleep(0.1)
                self.fail("Local heat alert did not arrive while the peer TLS handshake was stalled")

    def test_stalled_inventory_returns_host_metrics(self):
        self.docker.stalled = True
        self.start(False, RANGER_INTERVAL="1")
        code, status = self.fetch("GET", "/v1/status")
        self.assertEqual(code, 200)
        self.assertIsNotNone(status["containersError"])
        self.assertIsNotNone(status["sample"]["diskPercent"])
        self.assertEqual(self.fetch("GET", "/v1/health"), (200, {"fresh": True}))
        self.assertGreater(len(self.fetch("GET", "/v1/status")[1]["history"]), 1)

    def test_no_port_without_a_token(self):
        with socket.socket() as unused:
            unused.bind(("127.0.0.1", 0))
            port = unused.getsockname()[1]
        process = self.launch(RANGER_PORT=str(port), RANGER_INTERVAL="1")
        self.wait_for(lambda: self.docker.looks >= 2)
        self.assertIsNone(process.poll())
        with self.assertRaises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", port), 1)

    def test_health_without_a_token_shows_nothing_else(self):
        self.start(True, RANGER_HEALTH_PORT="0")
        api_port, self.port = self.port, int(self.process.stderr.readline().split()[-1])
        self.assertEqual(self.fetch("GET", "/v1/health", False), (200, {"fresh": True}))
        for path in ("/", "/v1/status", "/v1/summary", "/v1/health/", "/v1/health?x"):
            self.assertEqual(self.fetch("GET", path), (404, {"error": "Unknown endpoint"}))
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        conn.request("POST", f"/v1/containers/{self.container_id}/stop", headers={"Authorization": "Bearer " + self.token})
        self.assertEqual(conn.getresponse().status, 501)
        conn.close()
        self.assertEqual(self.docker.commands, [])
        self.port = api_port
        self.assertEqual(self.fetch("GET", "/v1/health", False)[0], 401)

    def test_health_of_old_samples(self):
        history = monitor.History(self.root / "old.db")
        server = monitor.HealthServer(0, history, 65)
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.port = server.server_port
        self.assertEqual(self.fetch("GET", "/v1/health", False), (503, {"fresh": False}))
        for age, answer in ((70, (503, {"fresh": False})), (60, (200, {"fresh": True}))):
            sample = dict(timestamp=time.time() - age, temperature=40, diskPercent=10, memoryPercent=None, load=None)
            history.record(sample, monitor.Rules())
            self.assertEqual(self.fetch("GET", "/v1/health", False), answer)

    def test_slow_and_many_health_clients(self):
        process = self.launch_with_health()

        def connect():
            client = socket.create_connection(("127.0.0.1", self.port), 10)
            self.addCleanup(client.close)
            return client

        def closed(client):
            try:
                return client.recv(1024) == b""
            except ConnectionResetError:
                return True

        started = time.monotonic()
        slow = [connect() for _ in range(4)]
        for _ in range(20):
            self.assertTrue(closed(connect()))
        self.assertEqual(select.select(slow, [], [], 0)[0], [])
        looks = self.docker.looks
        with self.assertRaises(OSError):
            while time.monotonic() - started < 9:
                slow[0].sendall(b"G")
                time.sleep(0.2)
        self.assertTrue(all(closed(client) for client in slow[1:]))
        self.assertGreater(self.docker.looks, looks + 2)
        self.assertEqual(self.fetch("GET", "/v1/health", False), (200, {"fresh": True}))
        process.terminate()
        self.assertEqual(process.stderr.read(), "")

    def test_two_monitors_watch_each_other(self):
        other = self.launch_with_health()
        process = self.launch(RANGER_DB=str(self.root / "second.db"), RANGER_INTERVAL="1", RANGER_PEER_FAILURES="2",
                              RANGER_PEER_URL=f"http://localhost:{self.port}")
        looks = self.docker.looks
        self.wait_for(lambda: self.docker.looks >= looks + 8)
        other.terminate()
        self.assertIn("News: localhost does not answer", process.stderr.readline())

    def test_push_settings_without_the_packages_of_the_image(self):
        (self.root / "cryptography.py").write_text("raise ImportError")
        settings = dict(PYTHONPATH=str(self.root), RANGER_APNS_KEY="key", RANGER_APNS_KEY_ID="ABC123DEFG")
        process = self.launch(RANGER_INTERVAL="1", **settings)
        self.assertIn("need the Ranger image", process.stderr.readline())
        self.wait_for(lambda: self.docker.looks >= 2)
        self.assertIsNone(process.poll())
        done = subprocess.run([sys.executable, str(Path(__file__).with_name("ranger_monitor.py")), "register", "e30="],
                              env=settings, capture_output=True, text=True)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (1, "", "Alerts on a phone need the Ranger image on the server\n"))

    def test_connection_that_ends_in_the_middle_of_an_answer(self):
        self.docker.add_event("start")
        process = self.launch(RANGER_INTERVAL="1")
        self.wait_for(lambda: self.docker.looks)
        self.docker.add_event("die", exitCode="7")
        self.docker.state, self.docker.cut = "exited", True
        lines = [process.stderr.readline() for _ in range(3)]
        self.assertIn("does not answer", lines[0])
        self.assertIn("answers again", lines[1])
        self.assertIn("News: web stopped with exit code 7", lines[2])

    def test_slow_stats_delay_no_alert(self):
        self.docker.stats_stalled = True
        self.docker.add_event("start")
        process = self.launch(RANGER_INTERVAL="1")
        self.wait_for(lambda: self.docker.stats_requests)
        self.docker.add_event("die", exitCode="7")
        self.docker.state = "exited"
        begin = time.monotonic()
        self.assertIn("News: web stopped with exit code 7", process.stderr.readline())
        self.assertLess(time.monotonic() - begin, 4)

    def test_no_timeline_delays_no_alert(self):
        (self.root / "history-timeline.db").write_text("This is not a database. " * 100)
        self.docker.add_event("start")
        process = self.launch(RANGER_INTERVAL="1")
        self.wait_for(lambda: self.docker.stats_requests)
        self.docker.add_event("die", exitCode="7")
        self.docker.state = "exited"
        lines = iter(process.stderr.readline, "")
        self.assertIn("News: web stopped with exit code 7", next(line for line in lines if "News" in line))

    def test_restart_of_docker_between_two_requests(self):
        self.docker.add_event("start")
        process = self.launch(RANGER_INTERVAL="1")
        self.wait_for(lambda: self.docker.looks)
        self.docker.add_event("kill", signal="15")
        self.docker.add_event("die", exitCode="143")
        self.docker.add_event("stop")
        self.docker.state = "exited"
        looks = self.docker.looks
        self.wait_for(lambda: self.docker.looks >= looks + 2)
        self.docker.events = []
        self.assertIn("News: web did not start again", process.stderr.readline())

    def test_stop_by_the_user_after_a_restart_that_no_request_shows(self):
        self.docker.add_event("start")
        process = self.launch(RANGER_INTERVAL="1")
        self.wait_for(lambda: self.docker.looks)
        self.docker.events = []
        self.docker.add_event("start")
        self.docker.add_event("kill", signal="15")
        self.docker.add_event("die", exitCode="143")
        self.docker.add_event("stop")
        self.docker.state = "exited"
        looks = self.docker.looks
        self.wait_for(lambda: self.docker.looks >= looks + 5)
        process.terminate()
        self.assertNotIn("News", process.stderr.read())

    def test_read_only(self):
        self.start(False)
        self.assertEqual(self.fetch("GET", "/v1/status", False)[0], 401)
        self.assertEqual(self.fetch("GET", "/v1/health", False)[0], 401)
        self.assertEqual(self.fetch("GET", "/v1/health"), (200, {"fresh": True}))
        code, status = self.fetch("GET", "/v1/status")
        self.assertEqual(code, 200)
        self.assertEqual(status["history"][-1], status["sample"])
        self.assertEqual(status["containers"][0]["id"], self.container_id)
        self.assertFalse(status["controlsEnabled"])
        self.assertEqual(self.fetch("POST", "/v1/containers/" + self.container_id + "/stop")[0], 403)
        (self.root / "docker.sock").unlink()
        code, status = self.fetch("GET", "/v1/status")
        self.assertEqual(code, 200)
        self.assertIsNotNone(status["containersError"])

    def test_widget_can_only_read_the_summary(self):
        self.start(True)
        _, status = self.fetch("GET", "/v1/status")
        token = status["widgetToken"]
        code, summary = self.fetch("GET", "/v1/summary", token=token)
        self.assertEqual(code, 200)
        sample = {name: value for name, value in status["sample"].items() if name not in ("cpuPercent", "network", "diskIO")}
        self.assertEqual(summary, dict(sample, alertCount=len(status["alerts"])))
        self.assertIsNotNone(summary["diskPercent"])
        self.assertEqual(self.fetch("GET", "/v1/status", token=token)[0], 401)
        self.assertEqual(self.fetch("POST", "/v1/containers/" + self.container_id + "/stop", token=token)[0], 401)

    def test_authorized_control(self):
        self.start(True)
        path = "/v1/containers/" + self.container_id
        self.assertEqual(self.fetch("POST", path + "/stop", False)[0], 401)
        self.assertEqual(self.fetch("POST", path + "/remove")[0], 404)
        self.assertEqual(self.fetch("POST", "/v1/containers/web/start")[0], 404)
        self.assertEqual(self.fetch("POST", path.replace("a" * 64, "b" * 64) + "/stop")[0], 404)
        for action in ["start", "stop", "restart"]:
            self.assertEqual(self.fetch("POST", path + "/" + action), (200, {"ok": True}))
        self.assertEqual(self.docker.commands,
                         [f"/containers/{self.container_id}/{action}" for action in ["start", "stop", "restart"]])


if __name__ == "__main__":
    unittest.main()
