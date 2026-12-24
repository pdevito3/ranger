import http.client
import json
import os
from pathlib import Path
import socket
import smtplib
import subprocess
import sys
import tempfile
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


class Alerts(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.history = monitor.History(Path(directory.name) / "samples.db")

    def record(self, timestamp, temp, disk=50):
        sample = dict(timestamp=timestamp, temperature=temp, diskPercent=disk, memoryPercent=None, load=None)
        self.history.record(sample, monitor.Rules(60, 80, 180, 90), True)
        return self.history.snapshot()["alerts"]

    def test_sustained_heat_across_restart_and_transitions(self):
        self.assertFalse(self.record(0, 80))
        self.assertFalse(self.record(60, 81))
        self.history = monitor.History(self.history.path)
        self.assertFalse(self.record(120, 82))
        self.assertIn("Temperature", self.record(180, 83)[0])
        self.record(240, 83)
        self.assertFalse(self.record(300, 70))
        with self.history.connection() as db:
            rows = db.execute("SELECT body FROM mail ORDER BY id").fetchall()
        self.assertEqual(len(rows), 2)
        self.assertIn("cleared", rows[-1][0])

    def test_gaps_and_missing_sensor_reset_duration(self):
        self.record(0, 90)
        self.record(60, 90)
        self.assertFalse(self.record(240, 90))
        self.assertEqual(self.record(300, None), ["Temperature sensor unavailable"])
        self.assertFalse(self.record(360, 90))
        self.assertFalse(self.record(480, 90))

    def test_peer_outage_after_repeated_failure_and_recovery(self):
        peer = monitor.Peer("nas.example", 443, "peer-token", 3)
        for minute, reachable in enumerate([False, True, False, None, False, False, None, True]):
            sample = dict(timestamp=minute * 60, temperature=40, diskPercent=10, memoryPercent=None, load=None)
            self.history.record(sample, monitor.Rules(), True, peer, reachable)
            self.assertEqual(bool(self.history.snapshot()["alerts"]), minute in (5, 6))
            self.history = monitor.History(self.history.path)

    def test_smtp_failure_retries_same_alert(self):
        self.record(0, 20, 95)
        env = {"RANGER_SMTP_HOST": "mail.example", "RANGER_SMTP_FROM": "server@example.com",
               "RANGER_SMTP_TO": "operator@example.com", "RANGER_SMTP_USER": ""}
        with patch.dict(os.environ, env), patch("ranger_monitor.smtplib.SMTP") as smtp:
            transport = smtp.return_value.__enter__.return_value
            transport.send_message.side_effect = [smtplib.SMTPException("offline"), None]
            with self.assertRaises(smtplib.SMTPException):
                monitor.deliver(self.history)
            monitor.deliver(self.history)
            monitor.deliver(self.history)
            self.assertEqual(transport.send_message.call_count, 2)
            for call in transport.send_message.call_args_list:
                self.assertIn("Disk usage", call.args[0].get_content())
            self.assertEqual(transport.starttls.call_count, 2)

    def test_disk_alert_and_retention(self):
        self.assertTrue(self.record(0, 50, 91))
        self.assertTrue(self.record(86401, 50, None))
        self.assertEqual(len(self.history.snapshot()["history"]), 1)


class Endpoint(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.container_id = "a" * 64
        self.token = "abcd" * 8
        cli = self.root / "docker"
        cli.write_text("#!" + sys.executable + "\n"
                       "import sys, json, os\n"
                       "with open(os.environ['COMMANDS'], 'a') as f: f.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                       "if sys.argv[1] == 'ps': print(json.dumps(dict(ID='a'*64, Names='web', Image='nginx', State='running')))\n")
        cli.chmod(0o700)

    def start(self, controls, **settings):
        env = dict(PATH=str(self.root), RANGER_PORT="0", RANGER_TOKEN=self.token,
                   RANGER_DB=str(self.root / "history.db"), COMMANDS=str(self.root / "commands"),
                   RANGER_CONTROL=str(int(controls)), **settings)
        process = subprocess.Popen([sys.executable, str(Path(__file__).with_name("ranger_monitor.py"))],
                                   env=env, stderr=subprocess.PIPE, stdout=subprocess.DEVNULL, text=True)
        def cleanup():
            process.terminate()
            process.wait(timeout=5)
            process.stderr.close()
        self.addCleanup(cleanup)
        line = process.stderr.readline()
        self.assertIn("127.0.0.1:", line)
        self.port = int(line.rstrip().split(":")[-1])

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
        cli = self.root / "docker"
        cli.write_text("#!" + sys.executable + "\nimport time\ntime.sleep(15)\n")
        self.start(False)
        code, status = self.fetch("GET", "/v1/status")
        self.assertEqual(code, 200)
        self.assertIsNotNone(status["containersError"])
        self.assertIsNotNone(status["sample"]["diskPercent"])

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
        (self.root / "docker").unlink()
        code, status = self.fetch("GET", "/v1/status")
        self.assertEqual(code, 200)
        self.assertIsNotNone(status["containersError"])

    def test_widget_can_only_read_the_summary(self):
        self.start(True)
        _, status = self.fetch("GET", "/v1/status")
        token = status["widgetToken"]
        code, summary = self.fetch("GET", "/v1/summary", token=token)
        self.assertEqual(code, 200)
        self.assertEqual(summary, dict(status["sample"], alertCount=len(status["alerts"])))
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
        commands = [json.loads(line) for line in (self.root / "commands").read_text().splitlines()]
        self.assertEqual([cmd for cmd in commands if cmd[0] != "ps"],
                         [[action, self.container_id] for action in ["start", "stop", "restart"]])


if __name__ == "__main__":
    unittest.main()
