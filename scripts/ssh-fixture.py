# /// script
# requires-python = ">=3.10"
# dependencies = ["asyncssh==2.25.0"]
# ///
"""Loopback SSH server for the simulator. Returns synthetic Linux readings."""

import asyncio
import itertools
import json
import math
from pathlib import Path
import re
import sys
import time
from typing import NamedTuple
import zlib

import asyncssh


SYSTEMS = {
    "ranger": ("debian", "Debian GNU/Linux 12 (bookworm)", 24_597_600),
    "ubuntu": ("ubuntu", "Ubuntu 24.04.3 LTS", 35_100),
    # The connection of this account ends after 4 frames.
    "flaky": ("debian", "Debian GNU/Linux 12 (bookworm)", 7_200),
}


class Container:
    def __init__(self, number, name, image, ports="", project="", up="Up 3 days", health="", cpu=0.0, memory="", run_of=""):
        self.id = f"{number:x}" * 64
        self.name, self.image, self.ports, self.project = name, image, ports, project
        self.up, self.health, self.cpu, self.memory = up, health, cpu, memory
        self.run_of, self.started = run_of, None
        self.running, self.exited = bool(up), "Exited (0) 2 days ago"

    def row(self):
        if self.started:
            self.up = f"Up {max(2, int(time.monotonic() - self.started))} seconds"
        labels = {"org.opencontainers.image.title": self.name}
        if self.project:
            labels |= {"com.docker.compose.project": self.project, "com.docker.compose.service": self.run_of or self.name,
                       "com.docker.compose.oneoff": str(bool(self.run_of)),
                       "com.docker.compose.project.config_files": f"/srv/{self.project}/docker-compose.yml"}
        status = self.up + (f" ({self.health})" if self.health else "") if self.running else self.exited
        ports = ", ".join(f"0.0.0.0:{port}/tcp, [::]:{port}/tcp" for port in self.ports.split())
        return json.dumps({
            "ID": self.id, "Names": self.name, "Image": self.image, "State": "running" if self.running else "exited",
            "Status": status, "Ports": ports if self.running else "",
            "Labels": ",".join(f"{key}={value}" for key, value in labels.items()),
        })

    def command(self, action):
        self.running = action != "stop"
        if self.running:
            self.started = time.monotonic()
        else:
            self.exited = "Exited (0) 1 second ago"


CONTAINERS = [
    Container(1, "portainer_agent", "portainer/agent:2.33.5", "9001->9001", up="Up 10 hours", cpu=0.04, memory="18.4MiB"),
    Container(2, "jellyfin", "jellyfin/jellyfin:10.11", "8096->8096", "media", health="healthy", cpu=3.62, memory="612.8MiB"),
    Container(3, "forgejo", "codeberg.org/forgejo/forgejo:16", "2222->22 6183->3000", "media", up="Up 5 days", cpu=0.81, memory="214.1MiB"),
    Container(4, "paperless", "ghcr.io/paperless-ngx/paperless-ngx:latest", "8010->8000", "media", up="Up 9 hours",
              health="unhealthy", cpu=1.27, memory="486.3MiB"),
    Container(5, "postgres", "postgres:17-alpine", "", "media", health="healthy", cpu=0.33, memory="96.7MiB"),
    Container(6, "nightly-backup", "restic/restic:0.18.1", project="media", up=""),
    Container(7, "media-paperless-run-1", "ghcr.io/paperless-ngx/paperless-ngx:latest", project="media", up="", run_of="paperless"),
]


class Image(NamedTuple):
    repository: str
    tag: str
    size: str
    age: str
    containers: list


IMAGES = [
    Image("codeberg.org/forgejo/forgejo", "16", "194MB", "2 weeks ago", [3]),
    Image("codeberg.org/forgejo/forgejo", "<none>", "193MB", "3 months ago", []),
    Image("ghcr.io/paperless-ngx/paperless-ngx", "latest", "1.42GB", "9 days ago", [4, 7]),
    Image("jellyfin/jellyfin", "10.11", "1.21GB", "4 weeks ago", [2]),
    Image("portainer/agent", "2.33.5", "172MB", "5 weeks ago", [1]),
    Image("postgres", "17-alpine", "279MB", "6 weeks ago", [5]),
    Image("restic/restic", "0.18.1", "58.6MB", "4 months ago", [6]),
    Image("<none>", "<none>", "612MB", "7 weeks ago", []),
]
VOLUMES = [("media_library", [2]), ("media_postgres", [5, 6]), ("d4" * 32, [4]), ("old_downloads", [])]
NETWORKS = [("bridge", "bridge", "172.17.0.0/16", [1]), ("host", "host", "", []), ("none", "null", "", []),
            ("media_default", "bridge", "172.20.0.0/16", [2, 3, 4, 5, 6]), ("old_frontend", "bridge", "172.21.0.0/16", [])]


def listing(command):
    uses = {container.id: [] for container in CONTAINERS}

    def use(name, numbers):
        for number in numbers:
            uses[CONTAINERS[number - 1].id].append(name)

    rows = []
    if "docker_within 5 image ls" in command:
        for number, image in enumerate(IMAGES):
            row = {"ID": f"sha256:{number + 10:02x}" + f"{number:x}7c1" * 15 + "ab", "Repository": image.repository, "Tag": image.tag,
                   "Size": image.size, "CreatedSince": image.age}
            use(row["ID"], image.containers)
            rows += [row] * (2 if image.repository == "<none>" else 1)
    elif "docker_within 5 volume ls" in command:
        for name, containers in VOLUMES:
            use(name, containers)
            rows.append({"Name": name, "Driver": "local"})
    else:
        for name, driver, subnet, containers in NETWORKS:
            use(name, containers)
            rows.append({"ID": name.encode().hex(), "Name": name, "Driver": driver, "Subnets": [{"Subnet": subnet}] if subnet else None})
    return "\n".join([json.dumps(row) for row in rows] + ["uses=" + " ".join(names) for names in uses.values()] + ["docker=ok"]) + "\n"


LOG_READS = itertools.count(1)


def logs(ids):
    read = next(LOG_READS)
    containers = [next(container for container in CONTAINERS if container.id == id) for id in ids]
    lines = []
    for step in range(200 // len(containers)):
        for number, container in enumerate(containers):
            text = f"{container.name} request {step + 1} completed in {step * 7 % 90 + 3} ms"
            if step == 3:
                text = f"\x1b[33mWARN\x1b[0m {container.name} retried a slow query, read {read}"
            lines.append(f"2026-01-01T00:{step // 60:02}:{step % 60:02}.{number:09}Z {number} {text}")
    return "\n".join(lines) + " \udcff\n"


def control(action, ids):
    for container in (container for id in ids for container in CONTAINERS if container.id == id):
        if action == "start" and container.name == "nightly-backup":
            yield "Error response from daemon: error while mounting volume: no such device"
        else:
            container.command(action)
            yield container.id


def level(name, low, high, period):
    """A value that drifts between its limits and differs at each 2-second tick."""
    tick, phase = time.time() // 2, zlib.crc32(name.encode()) % 628 / 100
    drift = 0.85 * math.sin(phase + 4 * math.pi * tick / period) + 0.15 * math.sin(phase + 2.4 * tick)
    return low + (high - low) * (1 + drift) / 2


def frames(system):
    os_id, os_name, uptime = SYSTEMS[system]
    received = sent = read = written = busy = 0
    ticks, last = 1, time.monotonic()
    for frame in itertools.count():
        lines = [
            f"timestamp={int(time.time())}", "physical= eth0", f"uptime={uptime + last:.2f}",
            f"cpu={9_000 + busy} 0 4000 {900_000 + ticks - busy} 700 0 0 0 0 0",
            f"net.eth0={8_000_000 + received} {5_000_000 + sent}", f"net.docker0={6_000_000 + sent} {6_000_000 + received}",
            f"disk.sda={70_000 + read} {90_000 + written}",
            "memorykb=7910156", f"memory={level(system + ' memory', 64, 68, 150):.2f}",
            "rootdisk=11.20", "diskkb=11718750000", "disk=17.20", f"load={level(system + ' load', 0.1, 0.9, 200):.2f}",
            f"temperature={level(system + ' temperature', 42, 47, 120):.1f}",
        ]
        if frame % 5 == 0:
            lines += [
                f'os.PRETTY_NAME="{os_name}"', f"os.ID={os_id}", "cores=4",
                *(container.row() for container in CONTAINERS), "docker=ok", "dockerversion=29.1.0", "images=30",
                *(f"stats={container.id} {container.cpu:.2f}% {container.memory} / 7.544GiB" for container in CONTAINERS if container.running),
            ]
        yield "\n".join(lines + ["frame=end"]) + "\n"
        now = time.monotonic()
        elapsed, last = now - last, now
        ticks += round(400 * elapsed)
        busy += round(4 * elapsed * level(system + " cpu", 2, 15, 90))
        received += round(elapsed * level(system + " received", 2_000, 24_000, 70))
        sent += round(elapsed * level(system + " sent", 1_000, 18_000, 110))
        read += round(elapsed * level(system + " read", 0, 480, 80))
        written += round(elapsed * level(system + " written", 20, 1_900, 60))


async def stream(process):
    system = process.get_extra_info("username")
    for number, frame in enumerate(frames(system)):
        if system == "flaky" and number == 4:
            process.get_extra_info("connection").abort()
        if process.channel.is_closing():
            return
        process.stdout.write(frame)
        await asyncio.sleep(2)


class SimulatorServer(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username in SYSTEMS and password == "simulator-only"


async def handle(process):
    if process.command is None:
        directory = "/fixture/home"
        process.stdout.write("Fixture shell ready\n")
        async for line in process.stdin:
            command = line.strip()
            if command == "pwd":
                process.stdout.write(directory + "\n")
            elif command == "cd reports":
                directory += "/reports"
            elif command == "exit":
                break
        process.exit(0)
        return
    action = re.fullmatch(r"docker (start|stop|restart)((?: [0-9a-f]{64})+) 2>&1; exit 0", process.command)
    logged = re.search(r"^for id in((?: [0-9a-f]{64})+); do$", process.command, re.MULTILINE)
    if action:
        if action[1] == "restart":
            await asyncio.sleep(25)
        elif action[1] == "start" and len(action[2].split()) > 1:
            await asyncio.sleep(40)
        process.stdout.write("\n".join(control(action[1], action[2].split())) + "\n")
        process.exit(0)
    elif "# ranger-docker-list-v1" in process.command:
        process.stdout.write(listing(process.command))
        process.exit(0)
    elif "# ranger-logs-v1" in process.command and logged:
        process.stdout.write(logs(logged[1].split()))
        process.exit(0)
    elif "# ranger-sample-v1" in process.command:
        await stream(process)
    else:
        process.exit(1)


async def main():
    key = asyncssh.generate_private_key("ssh-ed25519")
    root = Path(sys.argv[1]).parent / "sftp"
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
