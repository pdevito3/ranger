import http.client
import json
import socket
import time
from dataclasses import dataclass
from typing import Optional
from urllib.parse import quote, urlsplit

from alerts import Container, Event

ERRORS = (OSError, http.client.HTTPException, ValueError, LookupError, TypeError)
FILTERS = quote(json.dumps({"type": ["container"], "event": ["start", "kill", "die", "stop"]}))


class Forbidden(OSError):
    pass


@dataclass(frozen=True)
class Stats:
    """`cpu` and `system` are nanoseconds of the container and of all cores. `memory` is None if the kernel does not count it."""
    cpu: int
    system: int
    cores: int
    memory: Optional[int]


class UnixConnection(http.client.HTTPConnection):
    def __init__(self, path, timeout):
        super().__init__("docker", timeout=timeout)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def name_of(row):
    """A container also has the names that a linked container gives it, such as /web/database."""
    return min(row["Names"] or [row["Id"][:12]], key=lambda name: name.count("/")).lstrip("/")


class Docker:
    def __init__(self, address):
        self.url = urlsplit(address)
        if not (self.url.scheme == "unix" and self.url.path or self.url.scheme == "tcp" and self.url.hostname):
            raise ValueError("Set DOCKER_HOST to unix:///path or tcp://host:port")

    def request(self, method, path, timeout, expected=(200,)):
        if self.url.scheme == "unix":
            conn = UnixConnection(self.url.path, timeout)
        else:
            conn = http.client.HTTPConnection(self.url.hostname, self.url.port or 2375, timeout=timeout)
        try:
            conn.request(method, path)
            response = conn.getresponse()
            body = response.read()
        finally:
            conn.close()
        if response.status not in expected:
            raise (Forbidden if response.status == 403 else OSError)(f"Docker answered {response.status}: {body[:200].decode(errors='replace').strip()}")
        return body

    def answers(self):
        try:
            return bool(self.request("GET", "/containers/json?limit=1", 1))
        except ERRORS:
            return False

    def containers(self, timeout=4):
        return [Container(row["Id"], name_of(row), row["Image"], row["State"],
                          row["Status"], (row["Labels"] or {}).get("com.docker.compose.oneoff") == "True")
                for row in json.loads(self.request("GET", "/containers/json?all=1", timeout))]

    def stats(self, container_id, timeout=4):
        # Without `one-shot`, Docker waits a second for a second reading.
        row = json.loads(self.request("GET", f"/containers/{container_id}/stats?stream=false&one-shot=true", timeout))
        cpu, memory = row["cpu_stats"], row["memory_stats"]
        used, details = memory.get("usage"), memory.get("stats") or {}
        # The inactive file cache, in version 1 and 2 of cgroups.
        cache = details.get("total_inactive_file", details.get("inactive_file", 0))
        return Stats(cpu["cpu_usage"]["total_usage"], cpu["system_cpu_usage"], cpu["online_cpus"],
                     (used - cache if cache < used else used) if used else None)

    def events(self, since, seconds, timeout):
        """Return the events from `since` until `seconds` from now. Docker keeps the request open until then.
        Docker stores only its last 256 events, so later polls can miss some."""
        start = time.monotonic()
        path = f"/events?since={since:.9f}&until={time.time() + seconds:.9f}&filters={FILTERS}"
        lines = self.request("GET", path, seconds + timeout).splitlines()
        if time.monotonic() - start < seconds - 1:
            raise OSError("Docker ended the event stream early")
        rows = [json.loads(line) for line in lines if line]
        return [Event(row["Actor"]["ID"], row["timeNano"] / 1e9, row["Action"],
                      row["Actor"]["Attributes"].get("signal", ""), int(row["Actor"]["Attributes"].get("exitCode", 0)))
                for row in rows]

    def stored_events(self, timeout):
        """Return the time of each event that Docker still has.

        An event that comes during the request deletes the oldest one, so the answer must include it."""
        lines = self.request("GET", f"/events?since=0&until={time.time() + 0.2:.9f}", timeout).splitlines()
        return [json.loads(line)["timeNano"] / 1e9 for line in lines if line]

    def control(self, container_id, action):
        # 304: the container is already in the requested state.
        self.request("POST", f"/containers/{container_id}/{action}", 20, (204, 304))
