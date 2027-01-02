# /// script
# requires-python = ">=3.10"
# dependencies = ["asyncssh==2.25.0"]
# ///
"""Loopback SSH server for the simulator. Returns synthetic Linux readings."""

import asyncio
import base64
import contextlib
import itertools
import json
import logging
import math
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import NamedTuple
import zlib

import asyncssh

MONITOR = Path(__file__).resolve().parent.parent / "Monitor"
sys.path.insert(0, str(MONITOR))
import ranger_monitor

SYSTEMS = {
    "ranger": ("debian", "Debian GNU/Linux 12 (bookworm)", 24_597_600),
    "ubuntu": ("ubuntu", "Ubuntu 24.04.3 LTS", 35_100),
    "flaky": ("debian", "Debian GNU/Linux 12 (bookworm)", 7_200),
    "cleanup": ("debian", "Debian GNU/Linux 12 (bookworm)", 812_400),
    "recreated": ("debian", "Debian GNU/Linux 12 (bookworm)", 7_200),
    "busy": ("debian", "Debian GNU/Linux 12 (bookworm)", 7_200),
    "alerts": ("debian", "Debian GNU/Linux 12 (bookworm)", 7_200),
    "refused": ("ubuntu", "Ubuntu 24.04.3 LTS", 35_100),
    "stored": ("debian", "Debian GNU/Linux 12 (bookworm)", 812_400),
    "compose": ("debian", "Debian GNU/Linux 12 (bookworm)", 812_400),
    "loaded": ("debian", "Debian GNU/Linux 12 (bookworm)", 812_400),
    "past": ("debian", "Debian GNU/Linux 12 (bookworm)", 812_400),
}
SERVER_MEMORY = "7.544GiB"
LEVELS = {"loaded": {"cpu": (90, 96), "memory": (91, 94)}, "past": {"cpu": (24, 30), "memory": (88, 90)}}
WORK = Path(sys.argv[1]).parent


COMPOSE_TEXT = """services:
  web:
    image: localhost:5001/app:1
    environment:
      TITLE: "Pictures of the family, sorted by year, with every album that somebody shared"
      PASSWORD: fixture-secret
  db:
    image: localhost:5001/base:1
    command: sleep 9999
"""


def compose_file(project):
    return "/data/compose/7/docker-compose.yml" if project == "portainer" else f"/srv/{project}/compose.yml"


class Container:
    def __init__(self, number, name, image, ports="", project="", up="Up 3 days", health="", cpu=0.0, memory="", run_of="", more_files="", limit=SERVER_MEMORY):
        self.number, self.id, self.generation = number, f"{number:x}" * 64, 0
        self.name, self.image, self.ports, self.project = name, image, ports, project
        self.up, self.health, self.cpu, self.memory = up, health, cpu, memory
        self.run_of, self.started, self.more_files, self.limit = run_of, None, more_files, limit
        self.running, self.exited = bool(up), "Exited (0) 2 days ago"

    def row(self):
        if self.started:
            self.up = f"Up {max(2, int(time.monotonic() - self.started))} seconds"
        labels = {"org.opencontainers.image.title": self.name}
        if self.name == "ranger":
            labels["ranger.sender"] = "1"
        if self.project:
            labels |= {"com.docker.compose.project": self.project, "com.docker.compose.service": self.run_of or self.name.removeprefix(self.project + "-").removesuffix("-1"),
                       "com.docker.compose.oneoff": str(bool(self.run_of)),
                       "com.docker.compose.project.working_dir": str(Path(compose_file(self.project)).parent),
                       "com.docker.compose.project.config_files": compose_file(self.project) + self.more_files}
        status = self.up + (f" ({self.health})" if self.health else "") if self.running else self.exited
        ports = ", ".join(f"0.0.0.0:{port}/tcp, [::]:{port}/tcp" for port in self.ports.split())
        return json.dumps({
            "ID": self.id, "Names": self.name, "Image": self.image, "State": "running" if self.running else "exited",
            "Status": status, "Ports": ports if self.running else "",
            "Labels": ",".join(f"{key}={value}" for key, value in labels.items()),
        })

    def replace(self):
        self.generation += 1
        self.id = f"{self.number:x}{15 - self.generation:x}" * 32
        self.command("start")

    def command(self, action):
        self.running = action != "stop"
        if self.running:
            self.started = time.monotonic()
        else:
            self.exited = "Exited (0) 1 second ago"


class Image(NamedTuple):
    repository: str
    tag: str
    megabytes: float
    age: str
    containers: list


LOG_START = time.time()
STORED_LINES = 200
SECONDS_PER_LINE = 3
SECONDS_PER_BUSY_LINE = 0.005
LINES_WITH_LONG_NUMBER = 60


def log_lines(container, number, last, interval, request_offset):
    steps = STORED_LINES + int((time.time() - LOG_START) / interval)
    for step in range(max(1, steps - 5_000), steps + 1):
        nanoseconds = int(LOG_START) * 10**9 + int(interval * 10**9) * (step - STORED_LINES) + number * 400_000_000
        if nanoseconds > last:
            text = f"{container.name} request {step + request_offset} completed in {step * 7 % 90 + 3} ms"
            if step % 50 == 4:
                text = f"\x1b[33mWARN\x1b[0m {container.name} retried a slow query \udcff"
            yield nanoseconds, number, text


def log_frames(system, docker, logs):
    containers = [next(container for container in docker.containers if container.id == log.split(",")[1]) for log in logs]
    last = [int(log.split(",")[2].replace("-", "0")) for log in logs]
    limit = 2000 if any(last) else 200
    interval = SECONDS_PER_BUSY_LINE if system == "busy" else SECONDS_PER_LINE
    request_offset = 1_000 + LINES_WITH_LONG_NUMBER - STORED_LINES - int((time.time() - LOG_START) / interval) if system == "recreated" else 0
    for frame in itertools.count():
        lines, state = [], []
        for number, container in enumerate(containers):
            if system == "recreated" and container.name in ("jellyfin", "portainer_agent") and frame > 0:
                state.append(f"failed {number} Error response from daemon: No such container: {container.id}")
                continue
            new = list(log_lines(container, number, last[number], interval, request_offset))
            last[number] = new[-1][0] if new else last[number]
            lines += new
            state.append(f"mark {number} {last[number]} 1")
        rows = [" ".join(map(str, line)) for line in sorted(lines)[-limit:]]
        yield "\n".join(rows + state + ["frame=end"]) + "\n"


def size(megabytes):
    return f"{megabytes / 1000:.4g}GB" if megabytes >= 1000 else f"{megabytes:.4g}MB" if megabytes else "0B"


OLD_SENDER = "failed=Usage: ranger_monitor.py [register|unregister <base64 of JSON>]"


class FakeAlertSender:
    def __init__(self, account):
        self.account, self.phones, self.accepted, self.refusals = account, {}, set(), int(account == "refused")

    def answer(self, command, request):
        if command == "history":
            return stored_history(request) if self.account == "stored" else OLD_SENDER
        if command == "timeline":
            return timeline(request, self.account) if self.account in ("past", "refused") else OLD_SENDER
        request = json.loads(base64.b64decode(request, validate=True))
        if command == "unregister":
            self.phones.pop(request["server"], None)
            answer = {}
        else:
            expected = {"server", "token", "key", "topic", "team", "environment"}
            if (set(request) != expected or not re.fullmatch("[0-9a-f]{64}", request["token"])
                    or len(base64.b64decode(request["key"], validate=True)) != 32 or request["environment"] != "sandbox"):
                return "failed=The registration is not valid."
            is_accepted = self.phones.get(request["server"]) == request and request["server"] in self.accepted
            self.phones = {server: phone for server, phone in self.phones.items() if phone["token"] != request["token"]}
            self.phones[request["server"]] = request
            apple = {"status": 200, "reason": None}
            if not is_accepted and self.refusals:
                self.refusals, apple = self.refusals - 1, {"status": 403, "reason": "InvalidProviderToken"}
            elif not is_accepted:
                self.accepted.add(request["server"])
            answer = {"containers": True, "temperature": self.account != "refused", "disk": True, "apple": None if is_accepted else apple}
        (WORK / f"phones-{self.account}.json").write_text(json.dumps(self.phones))
        return json.dumps(answer)


def store_a_day():
    """The samples of a sender that ran for the last 24 hours, in its own database."""
    now, hours = time.time(), 3600
    with ranger_monitor.History(WORK / "stored.sqlite3").connection() as db:
        for moment in (now - age for age in range(0, 86_400, 30)):
            def value(name, low, high, period):
                return round(level("stored " + name, low, high, period, moment), 2)
            sample = dict(timestamp=moment, temperature=value("temperature", 42, 47, 14 * hours), memoryPercent=value("memory", 64, 68, 20 * hours),
                          diskPercent=17.2, load=value("load", 0.1, 0.9, 9 * hours), freshFor=300, cpuPercent=value("cpu", 2, 15, 9 * hours),
                          network=dict(down=round(value("received", 2_000, 24_000, 11 * hours)), up=round(value("sent", 1_000, 18_000, 16 * hours))),
                          diskIO=dict(down=round(value("read", 0, 240_000, 13 * hours)), up=round(value("written", 10_000, 970_000, 10 * hours))))
            db.execute("INSERT INTO samples VALUES (?, ?, NULL, '', '[]')", (moment, json.dumps(sample)))


def stored_history(request):
    if not (WORK / "stored.sqlite3").exists():
        store_a_day()
    with (WORK / "history-requests.jsonl").open("a") as file:
        file.write(base64.b64decode(request).decode() + "\n")
    return subprocess.run([sys.executable, str(MONITOR / "ranger_monitor.py"), "history", request], text=True, capture_output=True, check=True,
                          env=dict(os.environ, RANGER_DB=str(WORK / "stored.sqlite3"), RANGER_DISK_PATH="/")).stdout


PAST = {}


def past_use(name, moment):
    hours_ago = (PAST["read"] - moment) / 3600
    percent_of_one_core, megabytes = {
        "photos-machine-learning": (260 if 3 < hours_ago < 4.5 or 98 < hours_ago < 104 else 2, 820), "postgres": (22, 510),
        "photos-web": (12, 3_880 - 220 * min(max(hours_ago, 0), 12)), "download-sync": (5, 505), "home-hub": (9, 328), "media-server": (14, 640),
        "proxy": (0.6, 25), "paperless": (2, 224), "nightly-backup": (90, 150) if hours_ago % 24 > 23 else (0, 0),
        "old-importer": (40, 700) if hours_ago > 72 else (0, 0), "ranger": (0.4, 18),
    }[name]
    wave = 1 + 0.12 * math.sin(moment / 2_900 + len(name)) + 0.05 * math.sin(moment / 700 + 3 * len(name))
    return percent_of_one_core * wave, megabytes * (0.98 + 0.02 * wave)


def timeline(request, account):
    with (WORK / f"timeline-requests-{account}.jsonl").open("a") as file:
        file.write(base64.b64decode(request).decode() + "\n")
    request, now = json.loads(base64.b64decode(request)), time.time()
    names = [] if account == "refused" else ["download-sync", "home-hub", "media-server", "nightly-backup", "old-importer", "paperless",
                                             "photos-machine-learning", "photos-web", "postgres", "proxy", "ranger"]
    if request["seconds"] == 86_400:
        PAST["read"] = now
    step, hours = request["step"], lambda moment: (PAST["read"] - moment) / 3600
    parts = {}
    for at in range(int((now - request["seconds"]) // step * step), int(now) - 300, 300):
        if not 9 < hours(at) < 10.5:
            parts.setdefault(at // step * step, []).append(at)
    has_containers = [not any(40 < hours(at) < 46 for at in ats) for ats in parts.values()]

    def use(pairs):
        average = [pair and round(pair[0], 2) for pair in pairs]
        return dict(average=average, peak=[pair and round(pair[1], 2) for pair in pairs])

    def container(name, value, part, is_known):
        values = [past_use(name, at)[value] for at in part]
        short_peak = 330 if name == "media-server" and value == 0 and any(15 < hours(at) < 15.25 for at in part) else 0
        return [sum(values) / len(values), max(*values, 1.15 * max(values), short_peak)] if is_known else None

    def server(name, part):
        totals = [sum(past_use(container, at)[name == "memoryPercent"] for container in names or ["postgres"]) for at in part]
        scale, others = (0.25, 4) if name == "cpuPercent" else (100 / 8_100, 6)
        short_peak = 88 if name == "cpuPercent" and any(15 < hours(at) < 15.25 for at in part) else 0
        percents = [min(total * scale + others, 99) for total in totals]
        return [sum(percents) / len(percents), min(max(1.03 * max(percents), short_peak), 99)]

    def usual(low, high, period):
        return [[level("past", low, high, period, at), level("past", low, high, period, at) + (high - low) / 4] for at in parts]

    return json.dumps(dict(
        now=now, step=step, times=list(parts), problem="refused" if account == "refused" else None,
        server=dict({name: use([server(name, part) for part in parts.values()]) for name in ("cpuPercent", "memoryPercent")},
                    diskPercent=use(usual(16, 18, 900_000)), load=use(usual(0.4, 1.6, 200_000)), temperature=use(usual(42, 55, 170_000)),
                    networkDown=use(usual(2_000, 24_000, 90_000)), networkUp=use(usual(1_000, 18_000, 130_000)),
                    diskIODown=use(usual(0, 240_000, 110_000)), diskIOUp=use(usual(10_000, 970_000, 150_000))),
        containers=[dict(name=name, **{key: use([container(name, value, *part) for part in zip(parts.values(), has_containers)])
                                       for value, key in enumerate(("cpu", "memory"))}) for name in names]))


class FakeCompose:
    def __init__(self, docker):
        self.docker, self.updates, self.tasks = docker, {}, set()

    def report(self, project):
        if project not in self.updates:
            return "update=none"
        number, state, step, since, reason = self.updates[project]
        return f"update={state} step={step} number={number} age={int(time.time() - since)}" + (f"\nreason={reason}" if reason else "")

    def services(self, project):
        return [container for container in self.docker.containers if container.project == project and not container.run_of]

    def check(self, project):
        access = "missing" if project == "portainer" else "ok"
        return ["compose=ok", "home=ok", self.report(project), f"file={access} {compose_file(project)}", "directory=ok"]

    def files(self, command):
        for project in dict.fromkeys(container.project for container in self.docker.containers if container.project):
            if f"'{compose_file(project)}'" in command and project == "portainer":
                yield f"file=missing {compose_file(project)}"
            elif f"'{compose_file(project)}'" in command:
                yield f"file=ok {compose_file(project)}\ntext={base64.b64encode(COMPOSE_TEXT.encode()).decode()}"

    def start(self, project):
        number, state = self.updates.get(project, (0, None))[:2]
        if state != "running":
            self.updates[project] = (number + 1, "running", "pull", time.time(), None)
            task = asyncio.create_task(self.update(project, number + 1))
            self.tasks.add(task)
            task.add_done_callback(self.tasks.discard)
        return self.report(project)

    async def update(self, project, number):
        await asyncio.sleep(3 if project == "broken" else 45)
        if project == "broken":
            reason = 'Error response from daemon: failed to resolve reference "localhost:5001/gone:1": localhost:5001/gone:1: not found'
            self.updates[project] = (number, "failed", "pull", time.time(), reason)
            return
        self.updates[project] = (number, "running", "up", time.time(), None)
        await asyncio.sleep(4)
        for container in self.services(project):
            if container.name.endswith("web-1"):
                container.replace()
        self.updates[project] = (number, "succeeded", "up", time.time(), None)

    def take_down(self, project):
        removed = self.services(project)
        self.docker.containers = [container for container in self.docker.containers if container not in removed]
        return "down=0 left=0"

    async def answer(self, process):
        command = process.command
        match = re.search(r"^project=[\\']+([^\\']+)|--project-name '([^']+)'", command, re.MULTILINE)
        project = match and (match[1] or match[2])
        if not project and "# ranger-compose-file-v1" not in command:
            raise ValueError("The command names no project.")
        if "# ranger-compose-check-v1" in command:
            lines = self.check(project)
        elif "# ranger-compose-file-v1" in command:
            lines = list(self.files(command))
        elif "# ranger-compose-update-v1" in command:
            lines = [self.start(project)]
        elif "# ranger-compose-down-v1" in command:
            await asyncio.sleep(3)
            lines = [self.take_down(project)]
        else:
            while not process.channel.is_closing():
                process.stdout.write(self.report(project) + "\nframe=end\n")
                if self.updates.get(project, (0, None))[1] != "running":
                    break
                await asyncio.sleep(2)
            lines = []
        process.stdout.write("".join(line + "\n" for line in lines))
        process.exit(0)


class AccountDocker:
    def __init__(self, account):
        self.sender = FakeAlertSender(account)
        self.containers = [
            Container(1, "portainer_agent", "portainer/agent:2.33.5", "9001->9001", up="Up 10 hours", cpu=0.04, memory="18.4MiB"),
            Container(2, "jellyfin", "jellyfin/jellyfin:10.11", "8096->8096", "media", health="healthy", cpu=3.62, memory="612.8MiB"),
            Container(3, "forgejo", "codeberg.org/forgejo/forgejo:16", "2222->22 6183->3000", "media", up="Up 5 days", cpu=0.81, memory="214.1MiB"),
            Container(4, "paperless", "ghcr.io/paperless-ngx/paperless-ngx:latest", "8010->8000", "media", up="Up 9 hours",
                      health="unhealthy", cpu=1.27, memory="486.3MiB"),
            Container(5, "postgres", "postgres:17-alpine", "", "media", health="healthy", cpu=0.33, memory="96.7MiB"),
            Container(6, "nightly-backup", "restic/restic:0.18.1", project="media", up=""),
            Container(7, "media-paperless-run-1", "ghcr.io/paperless-ngx/paperless-ngx:latest", project="media", up="", run_of="paperless"),
        ]
        if account in ("alerts", "refused", "stored"):
            self.containers.append(Container(8, "ranger", "ghcr.io/example/ranger-monitor:1", up="Up 2 days", cpu=0.02, memory="16.2MiB"))
        if account == "compose":
            self.containers = [
                Container(1, "media-web-1", "localhost:5001/app:1", project="media", cpu=0.81, memory="214.1MiB"),
                Container(2, "media-db-1", "localhost:5001/base:1", project="media", cpu=0.33, memory="96.7MiB"),
                Container(3, "media-web-run-1", "localhost:5001/app:1", project="media", up="", run_of="web"),
                Container(4, "broken-web-1", "localhost:5001/gone:1", project="broken", cpu=0.02, memory="16.2MiB"),
                Container(5, "portainer-web-1", "localhost:5001/base:1", project="portainer", cpu=0.02, memory="16.2MiB"),
                Container(6, "mixed-web-1", "localhost:5001/base:1", project="mixed", cpu=0.02, memory="16.2MiB"),
                Container(7, "mixed-db-1", "localhost:5001/base:1", project="mixed", cpu=0.02, memory="16.2MiB", more_files=",/srv/mixed/override.yml"),
            ]
        if account in ("loaded", "past"):
            self.containers = [
                Container(1, "photos-machine-learning", "localhost:5001/app:1", project="photos", cpu=265.3, memory="814.2MiB"),
                Container(2, "photos-web", "localhost:5001/app:1", project="photos", cpu=12.4, memory="3.62GiB"),
                Container(3, "postgres", "localhost:5001/base:1", project="photos", cpu=52.8, memory="486.3MiB"),
                Container(4, "download-sync", "localhost:5001/base:1", cpu=5.2, memory="482.4MiB", limit="512MiB"),
                Container(5, "home-hub", "localhost:5001/base:1", cpu=8.6, memory="312.8MiB"),
                Container(6, "media-server", "localhost:5001/base:1", cpu=11.0, memory="612.8MiB"),
                Container(7, "proxy", "localhost:5001/base:1", cpu=0.6, memory="24.1MiB", limit="128MiB"),
                Container(8, "nightly-backup", "restic/restic:0.18.1", up=""),
                Container(9, "paperless", "localhost:5001/base:1", cpu=2.2, memory="214.1MiB"),
            ]
        if account == "past":
            self.numbered([1])[0].cpu, self.numbered([3])[0].cpu = 2.1, 22.4
            self.containers.append(Container(10, "ranger", "ghcr.io/example/ranger-monitor:1", up="Up 7 days", cpu=0.4, memory="16.2MiB"))
        self.compose = FakeCompose(self)
        self.images = dict(enumerate([
            Image("codeberg.org/forgejo/forgejo", "16", 194, "2 weeks ago", [3]),
            Image("codeberg.org/forgejo/forgejo", "<none>", 193, "3 months ago", []),
            Image("ghcr.io/paperless-ngx/paperless-ngx", "latest", 1420, "9 days ago", [4, 7]),
            Image("jellyfin/jellyfin", "10.11", 1210, "4 weeks ago", [2]),
            Image("portainer/agent", "2.33.5", 172, "5 weeks ago", [1]),
            Image("postgres", "17-alpine", 279, "6 weeks ago", [5]),
            Image("restic/restic", "0.18.1", 58.6, "4 months ago", [6]),
            Image("<none>", "<none>", 612, "7 weeks ago", []),
        ]))
        self.volumes = [("media_library", 48_200, [2]), ("media_postgres", 412, [5, 6]), ("d4" * 32, 96.5, [4]), ("old_downloads", 2_350, [])]
        self.networks = [("bridge", "bridge", "172.17.0.0/16", [1]), ("host", "host", "", []), ("none", "null", "", []),
                         ("media_default", "bridge", "172.20.0.0/16", [2, 3, 4, 5, 6]), ("old_frontend", "bridge", "172.21.0.0/16", [])]
        self.build_cache = 1_930
        self.system_was_read = asyncio.Event()
        self.is_cleaning = False
        now = time.time()
        self.events = [(now - 60 * minutes, *event) for minutes, *event in [
            (1290, "image", "pull", "jellyfin/jellyfin:10.11"), (1289, "container", "create", "jellyfin"),
            (1289, "container", "start", "jellyfin"), (544, "container", "restart", "paperless"),
            (320, "container", "start", "nightly-backup"), (318, "container", "die", "nightly-backup"),
            (44, "volume", "create", "old_downloads"), (12, "network", "create", "old_frontend"),
            (3, "container", "health_status: unhealthy", "paperless")]]

    def numbered(self, numbers):
        return [container for container in self.containers if container.number in numbers]

    def listing(self, command):
        uses = {container.id: [] for container in self.containers}

        def use(name, numbers):
            for container in self.numbered(numbers):
                uses[container.id].append(name)

        rows = []
        if "docker_within 5 image ls" in command:
            for number, image in self.images.items():
                row = {"ID": f"sha256:{number + 10:02x}" + f"{number:x}7c1" * 15 + "ab", "Repository": image.repository, "Tag": image.tag,
                       "Size": size(image.megabytes), "CreatedSince": image.age}
                use(row["ID"], image.containers)
                rows += [row] * (2 if image.repository == "<none>" else 1)
        elif "docker_within 5 volume ls" in command:
            for name, _, containers in self.volumes:
                use(name, containers)
                rows.append({"Name": name, "Driver": "local"})
        else:
            for name, driver, subnet, containers in self.networks:
                use(name, containers)
                rows.append({"ID": name.encode().hex(), "Name": name, "Driver": driver, "Subnets": [{"Subnet": subnet}] if subnet else None})
        return "\n".join([json.dumps(row) for row in rows] + ["uses=" + " ".join(names) for names in uses.values()] + ["docker=ok"]) + "\n"

    def disk_rows(self):
        image_sizes = {number: image.megabytes for number, image in self.images.items()}
        unused = [number for number, image in self.images.items() if not self.numbered(image.containers)]
        free = [volume for volume in self.volumes if not self.numbered(volume[2])]
        stopped = [container for container in self.containers if not container.running]
        rows = [
            ("Images", len(self.images), len(unused), sum(image_sizes.values()), sum(image_sizes[number] for number in unused)),
            ("Containers", len(self.containers), len(stopped), 12.5 * len(self.containers), 12.5 * len(stopped)),
            ("Local Volumes", len(self.volumes), len(free), sum(volume[1] for volume in self.volumes), sum(volume[1] for volume in free)),
            ("Build Cache", 38 if self.build_cache else 0, 38 if self.build_cache else 0, self.build_cache, self.build_cache),
        ]
        for kind, count, idle, used, reclaimable in rows:
            share = f" ({100 * reclaimable // used:.0f}%)" if used else ""
            yield {"Type": kind, "TotalCount": str(count), "Active": str(count - idle), "Size": size(used), "Reclaimable": size(reclaimable) + share}

    def system(self):
        self.system_was_read.set()
        engine = {"ServerVersion": "29.1.0", "OperatingSystem": "Debian GNU/Linux 12 (bookworm)", "NCPU": 4, "MemTotal": 8_100_000_000,
                  "Images": len(self.images), "KernelVersion": "6.1.0-example", "Architecture": "x86_64", "Driver": "overlay2",
                  "CgroupDriver": "systemd", "CgroupVersion": "2", "LoggingDriver": "json-file", "DockerRootDir": "/srv/storage/docker"}
        events = [{"time": int(moment), "type": kind, "action": action, "name": name} for moment, kind, action, name in self.events]
        return "\n".join(["engine=" + json.dumps(engine), *("event=" + json.dumps(event) for event in events), "events=ok",
                          *("disk=" + json.dumps(row) for row in self.disk_rows()), "disk=ok"]) + "\n"

    def prune(self, part):
        freed_megabytes = 0
        if part == "stopped containers":
            freed_megabytes = 12.5 * sum(not container.running for container in self.containers)
            self.containers = [container for container in self.containers if container.running]
        elif part.endswith("images"):
            unused = {number: image for number, image in self.images.items() if not self.numbered(image.containers)
                      and (part == "all unused images" or image.repository == "<none>")}
            freed_megabytes = sum(image.megabytes for image in unused.values())
            self.images = {number: image for number, image in self.images.items() if number not in unused}
        elif part == "unused volumes":
            freed_megabytes = sum(volume[1] for volume in self.volumes if not self.numbered(volume[2]))
            self.volumes = [volume for volume in self.volumes if self.numbered(volume[2])]
        elif part == "build cache":
            freed_megabytes, self.build_cache = self.build_cache, 0
        self.events.append((time.time(), part.split()[-1].removesuffix("s").replace("cache", "builder"), "prune", ""))
        return freed_megabytes

    def cleanup(self, command):
        for part in re.findall(r"^prune '([a-z ]+)' ", command, re.MULTILINE):
            if part == "unused networks":
                yield f"status=1 part={part}\nError response from daemon: a prune operation is already running"
            else:
                yield f"status=0 part={part}\nTotal reclaimed space: {size(self.prune(part))}"

    def control(self, action, ids):
        for container in (container for id in ids for container in self.containers if container.id == id):
            if action == "start" and container.name == "nightly-backup":
                yield "Error response from daemon: error while mounting volume: no such device"
            else:
                container.command(action)
                yield container.id


def level(name, low, high, period, moment=None):
    """A value that drifts between its limits and differs at each 2-second tick."""
    tick, phase = (moment or time.time()) // 2, zlib.crc32(name.encode()) % 628 / 100
    drift = 0.85 * math.sin(phase + 4 * math.pi * tick / period) + 0.15 * math.sin(phase + 2.4 * tick)
    return low + (high - low) * (1 + drift) / 2


def frames(system, docker):
    os_id, os_name, uptime = SYSTEMS[system]
    cpu, memory = (LEVELS.get(system, {}).get(name, usual) for name, usual in [("cpu", (2, 15)), ("memory", (64, 68))])
    if system in ("alerts", "stored", "past"):
        docker.containers[-1].running = not (WORK / "stop-sender").exists()
    received = sent = read = written = busy = 0
    ticks, last = 1, time.monotonic()
    for frame in itertools.count():
        lines = [
            f"timestamp={int(time.time())}", "physical= eth0", f"uptime={uptime + last:.2f}",
            f"cpu={9_000 + busy} 0 4000 {900_000 + ticks - busy} 700 0 0 0 0 0",
            f"net.eth0={8_000_000 + received} {5_000_000 + sent}", f"net.docker0={6_000_000 + sent} {6_000_000 + received}",
            f"disk.sda={70_000 + read} {90_000 + written}",
            "memorykb=7910156", f"memory={level(system + ' memory', *memory, 150):.2f}",
            "rootdisk=11.20", "diskkb=11718750000", "disk=17.20", f"load={level(system + ' load', 0.1, 0.9, 200):.2f}",
            f"temperature={level(system + ' temperature', 42, 47, 120):.1f}",
        ]
        if frame % 5 == 0:
            if system == "loaded" and frame:
                hub, media = docker.numbered([5, 6])
                hub.cpu, media.cpu = media.cpu, hub.cpu
            lines += [
                f'os.PRETTY_NAME="{os_name}"', f"os.ID={os_id}", "cores=4",
                *(container.row() for container in docker.containers), "docker=ok", "dockerversion=29.1.0", f"images={len(docker.images)}",
                *(f"stats={container.id} {container.cpu:.2f}% {container.memory} / {container.limit}" for container in docker.containers if container.running),
            ]
        yield "\n".join(lines + ["frame=end"]) + "\n"
        now = time.monotonic()
        elapsed, last = now - last, now
        ticks += round(400 * elapsed)
        busy += round(4 * elapsed * level(system + " cpu", *cpu, 90))
        received += round(elapsed * level(system + " received", 2_000, 24_000, 70))
        sent += round(elapsed * level(system + " sent", 1_000, 18_000, 110))
        read += round(elapsed * level(system + " read", 0, 480, 80))
        written += round(elapsed * level(system + " written", 20, 1_900, 60))


DOCKERS = {system: AccountDocker(system) for system in SYSTEMS}


async def stream(process, frames):
    system = process.get_extra_info("username")
    for number, frame in enumerate(frames):
        if system == "flaky" and number == 4:
            process.get_extra_info("connection").abort()
        if process.channel.is_closing():
            return
        process.stdout.write(frame)
        await asyncio.sleep(2)


class SimulatorServer(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    login_delay = 0

    async def validate_password(self, username, password):
        await asyncio.sleep(SimulatorServer.login_delay)
        return username in SYSTEMS and password == "simulator-only"


def record(event, value):
    with (WORK / "terminal.jsonl").open("a") as file:
        file.write(json.dumps([event, value]) + "\n")


async def flood(process):
    for start in itertools.count(0, 10_000):
        process.stdout.write("".join(f"{number}\r\n" for number in range(start, start + 10_000)))
        await process.stdout.drain()
        record("flood", start)


async def shell(process):
    process.channel.set_line_mode(False)
    SimulatorServer.login_delay = 0
    record("start", [process.get_terminal_type(), *process.get_terminal_size()[:2]])
    process.stdout.write("fixture$ ")
    line, output = "", None
    while True:
        try:
            text = await process.stdin.read(4096)
        except asyncssh.TerminalSizeChanged as change:
            record("size", [change.width, change.height])
            continue
        if not text:
            return
        record("input", text)
        for letter in text:
            if letter == "\x03" and output:
                output.cancel()
                output = None
                process.stdout.write("^C\r\nfixture$ ")
            elif letter != "\r":
                line += letter
                process.stdout.write(letter if letter.isprintable() else "^" + chr(ord(letter) + 64))
            else:
                command, line = line, ""
                process.stdout.write("\r\n")
                if command == "flood":
                    output = asyncio.create_task(flood(process))
                    continue
                if command == "clipboard":
                    process.stdout.write("\x1b]52;c;?\x07")
                elif command == "slow":
                    SimulatorServer.login_delay = 8
                elif command == "drop":
                    process.get_extra_info("connection").abort()
                elif command == "exit":
                    process.exit(0)
                    return
                process.stdout.write("fixture$ ")


async def handle(process):
    if process.command is None:
        await shell(process)
        return
    docker = DOCKERS[process.get_extra_info("username")]
    action = re.search(r"^output=\$\(without_lock docker (start|stop|restart)((?: [0-9a-f]{64})+) 2>&1\)$", process.command, re.MULTILINE)
    process.logger.info("Runs %s", action[1] if action else re.findall("# (ranger-[a-z0-9-]+)", process.command))
    if docker.is_cleaning and "flock " in process.command:
        process.stdout.write("Welcome\nranger-docker-locked\n")
        process.exit(0)
    elif action:
        if action[1] == "restart":
            await asyncio.sleep(25)
        elif action[1] == "start" and len(action[2].split()) > 1:
            await asyncio.sleep(40)
        process.stdout.write("\n".join(docker.control(action[1], action[2].split())) + "\n")
        process.exit(0)
    elif "# ranger-compose-" in process.command:
        await docker.compose.answer(process)
    elif "# ranger-docker-list-v1" in process.command:
        process.stdout.write(docker.listing(process.command))
        process.exit(0)
    elif "# ranger-docker-system-v1" in process.command:
        process.stdout.write(docker.system())
        process.exit(0)
    elif "# ranger-docker-cleanup-v1" in process.command:
        if docker is DOCKERS["flaky"]:
            process.get_extra_info("connection").abort()
            return
        docker.is_cleaning = True
        if "unused networks" not in process.command:
            docker.system_was_read.clear()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(docker.system_was_read.wait(), 120)
        await asyncio.sleep(15)
        docker.is_cleaning = False
        process.stdout.write("\n".join(docker.cleanup(process.command)) + "\n")
        process.exit(0)
    elif "# ranger-alert-sender-v1" in process.command:
        if not any(container.name == "ranger" and container.running for container in docker.containers):
            process.stdout.write("ranger-sender-missing\n")
            process.exit(0)
            return
        await asyncio.sleep(1)
        for command, request in re.findall(r"tell (register|unregister|history|timeline) ([A-Za-z0-9+/=]+)", process.command):
            answer = docker.sender.answer(command, request)
            server = json.loads(base64.b64decode(request)).get("server")
            process.logger.info("Alert sender: %s %s, answer %s", command, server, answer[:200])
            while command == "register" and (WORK / f"hold-{server}").exists():
                await asyncio.sleep(0.2)
        process.stdout.write(answer + "\n")
        process.exit(0)
    elif "# ranger-logs-v2" in process.command:
        logs = re.search(r"^logs='(.+)'$", process.command, re.MULTILINE)[1].split()
        await stream(process, log_frames(process.get_extra_info("username"), docker, logs))
    elif "# ranger-sample-v1" in process.command:
        await stream(process, frames(process.get_extra_info("username"), docker))
    else:
        process.exit(1)


async def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
    # A command can contain the address of the phone at Apple, and CI publishes this log.
    logging.getLogger("asyncssh").addFilter(lambda record: "  Command: " not in record.msg)
    key = asyncssh.generate_private_key("ssh-ed25519")
    root = WORK / "sftp"
    root.mkdir()
    (root / "device-notes.txt").write_text("fixture notes")
    (root / "reports").mkdir()
    async with await asyncssh.create_server(
        SimulatorServer, "127.0.0.1", 18766, server_host_keys=[key], process_factory=handle, errors="surrogateescape",
        sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=str(root))
    ):
        Path(sys.argv[1]).write_text(key.get_fingerprint("sha256"))
        await asyncio.Event().wait()


if __name__ == "__main__":
    asyncio.run(main())
