import base64
import contextlib
import io
import json
import logging
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

try:
    from cryptography.hazmat.primitives import hashes, hpke
    import h2
except ImportError:
    raise unittest.SkipTest("The push tests need the packages of requirements-test.txt") from None
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import encode_dss_signature
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.serialization import BestAvailableEncryption, Encoding, NoEncryption, PrivateFormat

from fake_apns import FakeAPNs
import push
import ranger_monitor as monitor

SERVER, OTHER_SERVER = "0F3E6C1A-5D0B-4C52-9A59-3B1A2C4D5E6F", "7B0C9D8E-1F2A-4B3C-8D4E-5F6071829304"
TOKEN, OTHER_TOKEN = secrets.token_hex(32), secrets.token_hex(32)
SIGNING_KEY = ec.generate_private_key(ec.SECP256R1())
KEY_TEXT = SIGNING_KEY.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()).decode()
PHONE_KEY = X25519PrivateKey.generate()
SUITE = hpke.Suite(hpke.KEM.X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.CHACHA20_POLY1305)


def unsealed(sealed, key=PHONE_KEY):
    return json.loads(SUITE.decrypt(base64.b64decode(sealed), key, info=b"ranger/alert/v1"))


def from_base64url(text):
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


class Phones(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.answer(200)
        self.start_apple(0)
        address = f"https://localhost:{self.apple_port}"
        env = dict(RANGER_DB=str(self.root / "ranger.db"), RANGER_APNS_KEY=KEY_TEXT, RANGER_APNS_KEY_ID="ABC123DEFG",
                   DOCKER_HOST=f"unix://{self.root}/no-docker.sock", CURL_CA_BUNDLE=str(self.root / "ca.pem"))
        for patcher in (patch.dict(os.environ, env), patch.dict(push.ORIGINS, sandbox=address, production=address)):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.history, self.now = monitor.open_history(), time.time()
        self.start_sender()
        log = logging.StreamHandler(io.StringIO())
        self.log = log.stream
        logging.getLogger().addHandler(log)
        self.addCleanup(logging.getLogger().removeHandler, log)

    def start_apple(self, port):
        self.fake = FakeAPNs(self.root, ("127.0.0.1", port))
        self.apple_port = self.fake.server_address[1]
        threading.Thread(target=self.fake.serve_forever, daemon=True).start()
        self.addCleanup(self.stop_apple)

    def stop_apple(self):
        self.fake.shutdown()
        self.fake.server_close()

    def start_sender(self):
        self.apple = monitor.open_apple(push)

    def answer(self, status, reason=None, **more):
        answer = dict(status=status, **more)
        if reason:
            answer["body"] = json.dumps(dict(reason=reason))
        (self.root / "answer.json").write_text(json.dumps(answer))

    def release_answer(self):
        (self.root / "release").touch()

    def take_requests(self):
        file = self.root / "requests.jsonl"
        lines = file.read_text().splitlines() if file.exists() else []
        file.write_text("")
        return [json.loads(line) for line in lines]

    def wait_for_request(self):
        deadline, file = time.monotonic() + 20, self.root / "requests.jsonl"
        while not file.exists() or not file.read_text():
            self.assertLess(time.monotonic(), deadline, "No request to Apple")
            time.sleep(0.05)

    def pushed(self):
        return [unsealed(request["body"]["sealed"]) for request in self.take_requests()]

    def command(self, name, **changes):
        request = dict(server=SERVER, token=TOKEN, key=base64.b64encode(PHONE_KEY.public_key().public_bytes_raw()).decode(),
                       topic="com.example.invalid", team="DEF123GHIJ", environment="sandbox")
        request.update(changes)
        with contextlib.redirect_stdout(io.StringIO()) as output:
            monitor.command([name, base64.b64encode(json.dumps(request).encode()).decode()])
        lines = output.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        return json.loads(lines[0])

    def register(self, **changes):
        return self.command("register", **changes)["apple"]

    def register_and_drop_test_push(self):
        self.assertEqual(self.register(), {"status": 200, "reason": None})
        self.take_requests()

    def news(self, *problems):
        with self.history.connection() as db:
            db.execute("INSERT INTO news (body) VALUES (?)", (json.dumps(problems),))

    def deliver(self, minutes=0):
        push.deliver(self.history, self.apple, self.now + 60 * minutes)
        return [message["problems"] for message in self.pushed()]

    def test_answer_says_that_the_disk_of_the_server_is_readable(self):
        with patch.dict(os.environ, RANGER_DISK_PATH="/"):
            self.assertTrue(self.command("register")["disk"])

    def test_first_registration_sends_a_test_push(self):
        with patch.object(monitor, "collect", return_value=dict(temperature=None, diskPercent=0)):
            self.assertEqual(self.command("register"), {"containers": False, "temperature": False, "disk": False,
                                                        "apple": {"status": 200, "reason": None}})
        request, = self.take_requests()
        headers, body = request["headers"], request["body"]
        self.assertEqual({name: headers[name] for name in (":path", "apns-topic", "apns-push-type", "apns-collapse-id")},
                         {":path": "/3/device/" + TOKEN, "apns-topic": "com.example.invalid", "apns-push-type": "alert",
                          "apns-collapse-id": SERVER})
        self.assertEqual(unsealed(body.pop("sealed")), {"server": SERVER, "problems": [], "test": True})
        self.assertEqual(body, {"aps": {"alert": {"title": "Ranger", "body": "One of your servers has news."},
                                        "sound": "default", "mutable-content": 1}})

        scheme, token = headers["authorization"].split()
        head, claims, signature = token.split(".")
        self.assertEqual(scheme, "bearer")
        self.assertEqual(json.loads(from_base64url(head)), {"alg": "ES256", "kid": "ABC123DEFG"})
        signed = json.loads(from_base64url(claims))
        self.assertEqual(signed["iss"], "DEF123GHIJ")
        self.assertLess(abs(signed["iat"] - time.time()), 60)
        raw = from_base64url(signature)
        numbers = encode_dss_signature(int.from_bytes(raw[:32], "big"), int.from_bytes(raw[32:], "big"))
        SIGNING_KEY.public_key().verify(numbers, f"{head}.{claims}".encode(), ec.ECDSA(hashes.SHA256()))

    def test_later_registration_is_silent(self):
        self.register_and_drop_test_push()
        self.assertIsNone(self.register())
        self.news("web is unhealthy")
        self.assertEqual(self.deliver(), [["web is unhealthy"]])
        self.assertIsNone(self.register())
        self.assertEqual(self.deliver(), [])

    def test_new_token_or_new_server_entry_replaces_the_old_one(self):
        self.register_and_drop_test_push()
        self.news("web is unhealthy")
        self.deliver()
        for change in (dict(token=OTHER_TOKEN), dict(server=OTHER_SERVER, token=OTHER_TOKEN)):
            self.assertEqual(self.register(**change), {"status": 200, "reason": None})
            self.assertEqual([message.get("test") for message in self.pushed()], [True])
            self.assertEqual(self.deliver(), [["web is unhealthy"]])
        self.news()
        push.deliver(self.history, self.apple, self.now)
        request, = self.take_requests()
        self.assertEqual(request["headers"][":path"], "/3/device/" + OTHER_TOKEN)
        self.assertEqual(unsealed(request["body"]["sealed"]), {"server": OTHER_SERVER, "problems": []})

    def test_changed_or_refused_registration_shows_the_answer_of_apple(self):
        refused = {"status": 403, "reason": "BadEnvironmentKeyIdInToken"}
        self.register_and_drop_test_push()
        self.answer(**refused)
        for _ in range(2):
            self.assertEqual(self.register(environment="production"), refused)
        self.answer(200)
        self.register(environment="sandbox")
        self.news("web is unhealthy")
        self.answer(**refused)
        self.deliver()
        self.assertEqual(self.register(environment="sandbox"), refused)

    def test_late_answer_to_news_does_not_count_for_a_new_registration(self):
        self.answer(503)
        self.register()
        self.take_requests()
        self.answer(200, held=True)
        self.news("web is unhealthy")
        thread = threading.Thread(target=push.deliver, args=(self.history, self.apple, self.now + 3600))
        thread.start()
        self.wait_for_request()
        self.answer(200)
        self.register()
        self.release_answer()
        thread.join()
        self.take_requests()
        self.answer(200)
        self.assertEqual(self.deliver(), [["web is unhealthy"]])

    def test_late_answer_to_old_details_does_not_end_the_new_registration(self):
        self.register_and_drop_test_push()
        self.answer(400, "DeviceTokenNotForTopic", held=True)
        self.news("web is unhealthy")
        thread = threading.Thread(target=push.deliver, args=(self.history, self.apple, self.now))
        thread.start()
        self.wait_for_request()
        self.answer(200)
        self.register(topic="com.example.other")
        self.release_answer()
        thread.join()
        self.take_requests()
        self.assertEqual(self.deliver(), [["web is unhealthy"]])

    def test_failed_registration_does_not_lose_all_is_ok(self):
        self.register_and_drop_test_push()
        self.news("web is unhealthy")
        self.deliver()
        self.answer(503)
        self.register(token=OTHER_TOKEN)
        self.take_requests()
        self.news()
        self.answer(200)
        self.assertEqual(self.deliver(60), [[]])

    def test_apple_that_answers_late_gets_no_repeat_at_each_sample(self):
        self.register_and_drop_test_push()
        self.answer(200, delay=11)
        self.news("web is unhealthy")
        self.assertEqual(self.deliver(), [["web is unhealthy"]])
        self.assertIn("Push: Apple did not answer in time\n", self.log.getvalue())
        self.assertEqual(self.deliver(14), [])
        self.answer(200)
        self.news()
        self.assertEqual(self.deliver(16), [[]])

    def test_news_goes_once_to_each_phone(self):
        self.register_and_drop_test_push()
        self.register(server=OTHER_SERVER, token=OTHER_TOKEN)
        self.take_requests()
        self.news("web is unhealthy")
        self.assertEqual(self.deliver(), [["web is unhealthy"]] * 2)
        self.assertEqual(self.deliver(), [])
        self.news()
        self.assertEqual(self.deliver(), [[]] * 2)
        self.assertEqual(self.deliver(), [])

    def test_new_phone_gets_the_problems_that_are_open(self):
        self.news("web is unhealthy")
        self.register_and_drop_test_push()
        self.assertEqual(self.deliver(), [["web is unhealthy"]])

    def test_new_phone_gets_no_all_is_ok(self):
        self.news("web is unhealthy")
        self.news()
        self.register_and_drop_test_push()
        self.assertEqual(self.deliver(), [])

    def test_news_waits_for_the_test_push(self):
        self.answer(200, held=True)
        self.news("web is unhealthy")
        thread = threading.Thread(target=self.register)
        thread.start()
        self.wait_for_request()
        push.deliver(self.history, self.apple, time.time())
        self.release_answer()
        thread.join()
        self.assertEqual([message.get("test") for message in self.pushed()], [True])
        self.assertEqual(self.deliver(), [["web is unhealthy"]])

    def test_dead_token_ends_the_registration(self):
        for status, reason in ((410, "Unregistered"), (400, "BadDeviceToken"), (400, "DeviceTokenNotForTopic")):
            with self.subTest(reason):
                self.answer(200)
                self.register_and_drop_test_push()
                self.answer(status, reason)
                self.news("web is unhealthy")
                self.assertEqual(self.deliver(), [["web is unhealthy"]])
                self.answer(200)
                self.news("web restarts again and again")
                self.assertEqual(self.deliver(60), [])

    def test_refused_push_waits_and_then_sends_the_present_state(self):
        for answer in (dict(status=403, reason="InvalidProviderToken"), dict(status=429, reason="TooManyRequests"),
                       dict(status=503, body="<html>")):
            with self.subTest(answer):
                self.answer(200)
                self.register_and_drop_test_push() if answer["status"] == 403 else self.register()
                self.answer(**answer)
                self.news("web is unhealthy")
                self.assertEqual(self.deliver(), [["web is unhealthy"]])
                self.news("web is unhealthy", "Disk usage at or above 90%")
                self.assertEqual(self.deliver(14), [])
                self.answer(200)
                self.assertEqual(self.deliver(16), [["web is unhealthy", "Disk usage at or above 90%"]])
                self.assertIn(f"Apple answered {answer['status']}", self.log.getvalue())

    def test_wait_ends_after_a_clock_correction(self):
        self.register_and_drop_test_push()
        self.answer(503)
        self.news("web is unhealthy")
        self.deliver(10000)
        self.answer(200)
        self.assertEqual(self.deliver(), [["web is unhealthy"]])

    def test_registration_shows_the_reason_until_a_push_arrives(self):
        self.answer(403, "InvalidProviderToken")
        for _ in range(2):
            self.assertEqual(self.register(), {"status": 403, "reason": "InvalidProviderToken"})
        self.answer(200)
        self.assertEqual(self.register(), {"status": 200, "reason": None})
        self.assertIsNone(self.register())

    def test_online_only_while_apple_accepts_connections(self):
        self.assertTrue(push.online())
        self.stop_apple()
        self.assertFalse(push.online())
        self.start_apple(self.apple_port)

    def test_outage_sends_only_the_present_state(self):
        self.register_and_drop_test_push()
        self.stop_apple()
        for problems in (["web is unhealthy"], ["web is unhealthy", "db is unhealthy"], ["db is unhealthy"]):
            self.news(*problems)
            self.assertEqual(self.deliver(), [])
        self.start_apple(self.apple_port)
        self.assertEqual(self.deliver(), [["db is unhealthy"]])
        self.assertEqual(self.log.getvalue().count("no connection to Apple"), 1)

    def test_problem_that_ends_during_an_outage(self):
        self.register_and_drop_test_push()
        self.stop_apple()
        self.news("web is unhealthy")
        self.deliver()
        self.news()
        self.start_apple(self.apple_port)
        self.assertEqual(self.deliver(), [])

    def test_registration_during_an_outage(self):
        self.stop_apple()
        self.news("web is unhealthy")
        self.assertIsNone(self.register()["status"])
        self.start_apple(self.apple_port)
        self.assertEqual(self.deliver(), [["web is unhealthy"]])

    def test_unregister(self):
        self.register_and_drop_test_push()
        self.news("web is unhealthy")
        self.assertEqual(self.command("unregister", server=OTHER_SERVER), {})
        self.assertEqual(self.deliver(), [["web is unhealthy"]])
        for _ in range(2):
            self.assertEqual(self.command("unregister"), {})
        self.news()
        self.assertEqual(self.deliver(), [])

    def test_signature_is_reused_for_40_minutes(self):
        self.register_and_drop_test_push()
        tokens = []
        for minute in (0, 39, 41):
            self.news("web is unhealthy")
            push.deliver(self.history, self.apple, self.now + 60 * minute)
            tokens.append(self.take_requests()[0]["headers"]["authorization"])
        self.assertEqual(tokens[0], tokens[1])
        self.assertNotEqual(tokens[1], tokens[2])

    def test_key_text_after_a_web_form(self):
        for text in (KEY_TEXT.replace("\n", "\r\n"), KEY_TEXT.replace("\n", " "), KEY_TEXT.replace("\n", "")):
            with patch.dict(os.environ, RANGER_APNS_KEY=text):
                self.start_sender()
            self.assertEqual(self.apple.key.private_numbers(), SIGNING_KEY.private_numbers())

    def test_wrong_settings(self):
        other_curve = ec.generate_private_key(ec.SECP384R1()).private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()).decode()
        for name, value in (("RANGER_APNS_KEY", ""), ("RANGER_APNS_KEY_ID", ""), ("RANGER_APNS_KEY", KEY_TEXT[:100]),
                            ("RANGER_APNS_KEY", other_curve)):
            with patch.dict(os.environ, {name: value}), self.assertRaisesRegex(SystemExit, "^[^\n]*RANGER_APNS_KEY[^\n]* on the server[^\n]*$"):
                self.register()
        self.news("web is unhealthy")
        self.assertEqual(self.deliver(), [])

    def test_invalid_requests(self):
        for name, value in (("server", "web"), ("server", None), ("token", "ab\"\nurl = x"), ("token", ""), ("key", "AAAA"),
                            ("key", base64.b64encode(bytes(32)).decode()), ("topic", "a\nb"), ("team", "DEF"),
                            ("environment", "https://example.com")):
            with self.subTest(name=name, value=value), self.assertRaisesRegex(SystemExit, f"^The app sent no valid {name}$"):
                self.register(**{name: value})
        for args in ([], ["register"], ["register", "%%"], ["register", "W10="], ["remove", "e30="]):
            with self.subTest(args), self.assertRaises(SystemExit) as stop:
                monitor.command(args)
            self.assertIsInstance(stop.exception.code, str)
        self.news("web is unhealthy")
        self.assertEqual(self.deliver(), [])

    def test_long_news_fits_in_a_push(self):
        self.register_and_drop_test_push()
        problems = [f"container-{number} stopped with exit code 137" for number in range(25)]
        self.news(*problems)
        self.assertEqual(self.deliver(), [problems[:20] + ["and 5 more"]])
        self.news(*[str(number) * 300 for number in range(10)])
        push.deliver(self.history, self.apple, self.now)
        body = self.take_requests()[0]["body"]
        self.assertLessEqual(len(json.dumps(body)), 4096)
        shown = unsealed(body["sealed"])["problems"]
        self.assertEqual(shown[-1], f"and {11 - len(shown)} more")

    def test_no_secret_in_the_log_or_the_process_list(self):
        self.register_and_drop_test_push()
        self.answer(200, held=True)
        self.news("web is unhealthy")
        thread = threading.Thread(target=push.deliver, args=(self.history, self.apple, self.now))
        thread.start()
        self.wait_for_request()
        processes = subprocess.run(["ps", "-axww", "-o", "args"], text=True, capture_output=True, check=True).stdout
        self.release_answer()
        thread.join()
        request, = self.take_requests()
        self.stop_apple()
        self.news()
        self.deliver()
        self.assertIn("curl --config -", processes)
        self.assertIn("no connection", self.log.getvalue())
        for text in (TOKEN, request["body"]["sealed"], request["headers"]["authorization"].split()[1], KEY_TEXT.splitlines()[1]):
            self.assertNotIn(text, processes)
            self.assertNotIn(text, self.log.getvalue())

    def test_key_with_a_password_is_refused(self):
        key = SIGNING_KEY.private_bytes(Encoding.PEM, PrivateFormat.PKCS8, BestAvailableEncryption(b"secret")).decode()
        with self.assertRaisesRegex(ValueError, "not the text of a .p8 file"):
            push.Apple(key, "ABC123DEFG")

    def test_the_monitor_pushes_what_it_finds(self):
        self.register_and_drop_test_push()
        env = dict(os.environ, RANGER_INTERVAL="1", RANGER_DISK_PERCENT="0.0001")
        main = f"import push, ranger_monitor; push.ORIGINS.update({push.ORIGINS!r}); ranger_monitor.main()"
        process = subprocess.Popen([sys.executable, "-c", main], env=env, cwd=Path(__file__).parent, stderr=subprocess.PIPE)
        try:
            self.wait_for_request()
            time.sleep(3)
        finally:
            process.terminate()
            process.communicate()
        self.assertEqual(self.pushed(), [{"server": SERVER, "problems": ["Disk usage at or above 0.0001%"]}])

    def test_fixture_for_the_app(self):
        fixture = json.loads(Path(__file__).with_name("sealed-alert.json").read_text())
        key = X25519PrivateKey.from_private_bytes(base64.b64decode(fixture["privateKey"]))
        self.assertEqual(unsealed(fixture["sealed"], key), fixture["alert"])


if __name__ == "__main__":
    unittest.main()
