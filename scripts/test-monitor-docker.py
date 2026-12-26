#!/usr/bin/env python3
import contextlib
import http.client
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "Monitor"))
from alerts import SHUTDOWN

DAEMON = f"ranger-monitor-test-{os.getpid()}"
DAEMON_IMAGE, IMAGE = "docker:29-dind", "python:3.14-alpine"
INTERVAL = 3
FOREVER = "exec sleep 99999"
ON_GO = "until test -e /go; do sleep 0.2; done; "
STOPS_CLEANLY = 'trap "exit 0" TERM; sleep 99999 & wait'
SETTINGS = {"RANGER_INTERVAL": str(INTERVAL), "RANGER_DISK_PERCENT": "100", "RANGER_TEMP_C": "999"}

EXPECTED = {
    "stop-clean": None, "stop-forced": None, "stop-own-signal": None,
    "kill": None, "rm-force": None, "restart-command": None,
    "app-web-1": None,
    "job-ok": None, "run-rm-fails": None, "mistyped": None, "compose-run": None,
    "one-crash-recovers": None,
    "stop-then-300-events": None, "stop-then-cut": None,
    "stopped-crash-loop": None,
    "crashed-before-first-start": None,
    "crash": "stopped with exit code 1",
    "crash-then-cut": "stopped with exit code 3",
    "no-memory": "stopped with exit code 137",
    "five-restarts-fail": "stopped with exit code 5",
    "crash-loop": "restarts again and again",
    "unhealthy": "is unhealthy",
    "hup-then-crash": "stopped with exit code 4",
}
ANNOUNCED_THEN_GONE = {"stopped-crash-loop"}
AFTER_RESTART = {
    **EXPECTED,
    "stopped-by-user": None, "comes-back": None,
    "clean-end-at-shutdown": "did not start again", "no-restart-policy": "did not start again",
}

# After a crash of Docker, even "unless-stopped" containers stay off.
AFTER_CRASH = {**AFTER_RESTART, **dict.fromkeys(
    ("off-after-crash", "unhealthy", "app-web-1", "comes-back", "restart-command"), "did not start again")}
# Keeps the containers of the daemon alive when the daemon crashes, as on a real host.
DAEMON_LOOP = """running() { while pidof dockerd > /dev/null; do sleep 0.5; done; }
trap 'kill -TERM $(pidof dockerd); running; exit' TERM
while true; do dockerd-entrypoint.sh & sleep 3; running; done"""


def run(*command, check=True, **options):
    done = subprocess.run(command, text=True, capture_output=True, **options)
    if check and done.returncode:
        raise SystemExit(f"{command} failed: {done.stderr}")
    return done.stdout


def docker(*args, **options):
    return run("docker", "exec", "-i", DAEMON, "docker", *args, **options)


def start(name, script, *options):
    docker("run", "-d", "--name", name, *options, IMAGE, "sh", "-c", script)


def wait_for(what, condition, seconds=90):
    deadline = time.monotonic() + seconds
    while not condition():
        if time.monotonic() > deadline:
            raise SystemExit(f"No result in {seconds} seconds: {what}")
        time.sleep(0.5)


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class Relay:
    def __init__(self, target):
        self.target, self.open = target, []
        self.listener = socket.create_server(("127.0.0.1", 0))
        self.port = self.listener.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()

    def accept(self):
        while True:
            client = self.listener.accept()[0]
            try:
                daemon = socket.create_connection(("127.0.0.1", self.target), 5)
            except OSError:
                client.close()
                continue
            daemon.settimeout(None)
            self.open = [client, daemon]
            for source, sink in ((client, daemon), (daemon, client)):
                threading.Thread(target=self.copy, args=(source, sink), daemon=True).start()

    def copy(self, source, sink):
        with contextlib.suppress(OSError):
            while data := source.recv(65536):
                sink.sendall(data)
        self.shut(source, sink)

    def cut(self):
        self.shut(*self.open)

    def shut(self, *sockets):
        for each in sockets:
            with contextlib.suppress(OSError):
                each.shutdown(socket.SHUT_RDWR)


class Inside:
    name = "container"

    def __init__(self):
        docker("run", "-d", "--name", "ranger", "--init", "--read-only", "--restart", "always",
               "-v", "/var/run/docker.sock:/var/run/docker.sock:ro", "-v", "/monitor:/app:ro", "-v", "ranger-data:/data",
               "-e", "RANGER_DB=/data/ranger.sqlite3", *[f"-e{key}={value}" for key, value in SETTINGS.items()],
               IMAGE, "python", "/app/ranger_monitor.py")

    def state(self):
        body = docker("exec", "ranger", "python", "-c", "import sqlite3; print(sqlite3.connect('/data/ranger.sqlite3')"
                      ".execute('SELECT body FROM state').fetchone()[0])", check=False)
        return json.loads(body) if body else None

    def log(self):
        return run("docker", "exec", DAEMON, "sh", "-c", "docker logs ranger 2>&1")


class Outside:
    name = "process"

    def __init__(self, work, port):
        self.database, self.log_file = work / "ranger.sqlite3", work / "log"
        with self.log_file.open("w") as log:
            self.process = subprocess.Popen(
                [sys.executable, "Monitor/ranger_monitor.py"], stderr=log,
                env=dict(PATH=os.environ["PATH"], DOCKER_HOST=f"tcp://127.0.0.1:{port}", RANGER_DB=str(self.database), **SETTINGS))

    def state(self):
        with contextlib.closing(sqlite3.connect(self.database)) as db, contextlib.suppress(sqlite3.OperationalError):
            row = db.execute("SELECT body FROM state").fetchone()
            return json.loads(row[0]) if row else None

    def log(self):
        return self.log_file.read_text()


def wait_for_looks(monitors, count=3):
    after = time.time() + (count - 1) * INTERVAL
    for monitor in monitors:
        wait_for(f"new samples of the {monitor.name}\n{monitor.log()}",
                 lambda: (monitor.state() or {"looked": 0})["looked"] > after)


def check(title, expected, monitors):
    print(f"\n{title}")
    failed = False
    for monitor in monitors:
        tracked = monitor.state()["tracked"]
        found = {key.split(":")[1]: alert["text"] for key, alert in tracked.items() if alert["phase"] == "open"}
        news = [line for line in monitor.log().splitlines() if "News: " in line]
        for name in sorted(expected.keys() | found.keys()):
            wanted = f"{name} {expected[name]}" if expected.get(name) else None
            announced = bool(wanted) or name in ANNOUNCED_THEN_GONE
            told = any(f"{name} " in line.split("News: ")[1] for line in news)
            good = found.get(name) == wanted and told == announced
            failed |= not good
            print(f"  {'ok  ' if good else 'FAIL'} {monitor.name:9} {name:28} {found.get(name) or 'no alert'}"
                  + ("" if told == announced else "  (wrong news)"))
    if failed:
        for monitor in monitors:
            print(f"\nLog of the {monitor.name}:\n{monitor.log()}")
        raise SystemExit("The container alerts are wrong")


def scenarios(work):
    port = free_port()
    run("docker", "run", "-d", "--privileged", "--name", DAEMON, "-p", f"127.0.0.1:{port}:2375", "-e", "DOCKER_TLS_CERTDIR=",
        "-v", f"{Path('Monitor').resolve()}:/monitor:ro", "--entrypoint", "sh", DAEMON_IMAGE, "-c", DAEMON_LOOP)
    wait_for("the Docker daemon", lambda: docker("info", "--format", "{{.ServerVersion}}", check=False).strip())
    docker("pull", "-q", IMAGE)

    start("crashed-before-first-start", "exit 1")
    relay = Relay(port)
    monitors = [Inside(), Outside(work, relay.port)]
    outside = monitors[1]
    try:
        compose = ("compose", "-p", "app", "-f", "-")
        app = ('services: {web: {image: "%s", init: true, command: [sleep, "99999"], restart: unless-stopped, '
               'environment: {V: "%d"}}}')
        docker(*compose, "up", "-d", input=app % (IMAGE, 1))
        for name in ("stop-forced", "kill", "rm-force", "stopped-by-user", "stop-then-cut", "stop-then-300-events"):
            start(name, FOREVER)
        for name in ("restart-command", "comes-back"):
            start(name, STOPS_CLEANLY, "--restart", "unless-stopped")
        # After any "docker kill", Docker does not start an "unless-stopped" container at its next start.
        start("noise", STOPS_CLEANLY, "--restart", "always")
        start("stop-clean", STOPS_CLEANLY)
        start("clean-end-at-shutdown", STOPS_CLEANLY, "--restart", "on-failure:5")
        start("no-restart-policy", STOPS_CLEANLY)
        start("stop-own-signal", 'trap "exit 3" QUIT; sleep 99999 & wait', "--stop-signal", "QUIT")
        start("hup-then-crash", f"trap : HUP; {ON_GO} exit 4")
        start("crash", ON_GO + "exit 1")
        start("crash-then-cut", ON_GO + "exit 3")
        start("job-ok", ON_GO + "exit 0")
        start("no-memory", ON_GO + "exec python -c 'bytearray(10 ** 9)'", "--memory", "64m", "--memory-swap", "64m")
        start("one-crash-recovers", f"test -e /go && {FOREVER}; {ON_GO} exit 1", "--restart", "on-failure:5")
        start("crash-loop", "sleep 1; exit 1", "--restart", "unless-stopped")
        start("stopped-crash-loop", "exit 1", "--restart", "unless-stopped")
        start("unhealthy", FOREVER, "--restart", "unless-stopped",
              "--health-cmd", "false", "--health-interval", "1s", "--health-retries", "3")
        wait_for_looks(monitors)

        docker("stop", "stopped-by-user", "-t", "1")
        docker("stop", "stop-clean")
        docker("stop", "stop-forced", "-t", "1")
        docker("stop", "stop-own-signal")
        docker("kill", "kill")
        docker("rm", "-f", "rm-force")
        docker("restart", "restart-command")
        docker("stop", "stopped-crash-loop")
        docker("kill", "-s", "HUP", "hup-then-crash")
        docker(*compose, "up", "-d", input=app % (IMAGE, 2))
        docker("run", "--rm", "--name", "run-rm-fails", IMAGE, "sh", "-c", "exit 5", check=False)
        docker("run", "--name", "mistyped", IMAGE, "nonsense", check=False)
        docker(*compose, "run", "-T", "--name", "compose-run", "web", "sh", "-c", f"sleep {3 * INTERVAL}; exit 6",
               input=app % (IMAGE, 2), check=False)
        for name in ("crash", "job-ok", "no-memory", "one-crash-recovers", "hup-then-crash"):
            docker("exec", name, "touch", "/go")
        start("five-restarts-fail", "exit 5", "--restart", "on-failure:5")
        wait_for_looks(monitors)

        # Docker remembers 256 events. These push out the stop, so only an open request finds it.
        docker("stop", "stop-then-300-events", "-t", "0")
        api = http.client.HTTPConnection("127.0.0.1", port)
        for _ in range(300):
            api.request("POST", "/containers/noise/kill?signal=WINCH")
            api.getresponse().read()
        wait_for_looks(monitors)

        docker("stop", "stop-then-cut", "-t", "0")
        docker("exec", "crash-then-cut", "touch", "/go")
        time.sleep(0.5)
        relay.cut()
        wait_for("a cut connection\n" + outside.log(), lambda: "answers again" in outside.log())
        wait_for_looks(monitors)
        check("While Docker runs", EXPECTED, monitors)

        ports = docker("exec", "ranger", "cat", "/proc/net/tcp", "/proc/net/tcp6")
        if any(line.split()[3] == "0A" for line in ports.splitlines() if ":" in line.split()[0]):
            raise SystemExit("The monitor listens on a port without RANGER_TOKEN")
        print("\nok   no open port without RANGER_TOKEN")

        time.sleep(SHUTDOWN)
        run("docker", "restart", "-t", "60", DAEMON)
        wait_for("the restarted daemon", lambda: docker("info", "--format", "{{.ServerVersion}}", check=False).strip())
        wait_for_looks(monitors, 6)
        check("After a restart of Docker", AFTER_RESTART, monitors)

        start("off-after-crash", STOPS_CLEANLY)
        wait_for_looks(monitors)
        run("docker", "exec", DAEMON, "sh", "-c", "kill -KILL $(pidof dockerd)")
        time.sleep(2)
        wait_for("the daemon after its crash", lambda: docker("info", "--format", "{{.ServerVersion}}", check=False).strip())
        wait_for_looks(monitors, 6)
        check("After a crash of Docker", AFTER_CRASH, monitors)
    finally:
        outside.process.terminate()
        outside.process.wait()


if __name__ == "__main__":
    os.chdir(Path(__file__).resolve().parent.parent)
    with tempfile.TemporaryDirectory() as directory:
        try:
            scenarios(Path(directory))
        finally:
            run("docker", "rm", "-f", "-v", DAEMON, check=False)
