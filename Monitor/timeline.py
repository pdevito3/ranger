import contextlib
import json
import logging
import sqlite3
import time
from itertools import groupby
from pathlib import Path

from docker_api import ERRORS, Forbidden, Stats

STEP = 300
KEPT = 7 * 86400
SAMPLES_KEPT = 86400
# More of them could use up the memory limit of the container, and Linux would stop the monitor.
LONGEST_ANSWER = 400
NOT_RUNNING = ([0, 0], [0, 0])


def rounded(value):
    value = round(float(f"{value:.3g}"), 2)
    return int(value) if value.is_integer() else value


def joined(values):
    known = [value for value in values if value]
    if not known:
        return None
    averages, peaks = zip(*known)
    return [rounded(sum(averages) / len(known)), rounded(max(peaks))]


def join_server(parts):
    values = {name: joined(part.get(name) for part in parts) for name in sorted({name for part in parts for name in part})}
    return {name: value for name, value in values.items() if value}


def join_containers(parts):
    known = [part for part in parts if part is not None]
    if not known:
        return None
    return {name: [joined(part.get(name, NOT_RUNNING)[value] for part in known) for value in (0, 1)]
            for name in sorted({name for part in known for name in part})}


def server_part(reading):
    values = {name: value for name, value in reading.items() if name != "timestamp"}
    for name in ("network", "diskIO"):
        for way, amount in values.pop(name, {}).items():
            values[name + way.capitalize()] = amount
    return {name: [value, value] for name, value in values.items()}


def container_use(before, after):
    cpu = memory = None
    if before and after and after.cpu >= before.cpu and after.system > before.system:
        percent = 100 * after.cores * (after.cpu - before.cpu) / (after.system - before.system)
        cpu = [percent, percent]
    if after and after.memory is not None:
        memory = [after.memory / 1e6] * 2
    return [cpu, memory]


@contextlib.contextmanager
def connection(path):
    with contextlib.closing(sqlite3.connect(path)) as db, db:
        db.execute("CREATE TABLE IF NOT EXISTS steps (at INTEGER PRIMARY KEY, body TEXT NOT NULL)")
        yield db


def timeline_path(database):
    path = Path(database)
    return path.with_name(path.stem + "-timeline" + path.suffix)


class Recorder:
    def __init__(self, path, docker, samples):
        self.path, self.docker, self.samples = path, docker, samples
        self.parts, self.stats = [], {}
        self.saved = self.refused_at = None

    def record(self, now, containers):
        self.parts = [part for part in self.parts if part[0] <= now] + [(now, self.measure(containers))]
        self.save(now)

    def measure(self, containers):
        # A proxy can write each refused request to its log.
        if containers is None or self.refused_at is not None and time.monotonic() - self.refused_at < STEP:
            return None
        before, self.stats, use = self.stats, {}, {}
        # A container that was not in the last look started after it, with a counter of 0.
        started = next((Stats(0, stats.system, stats.cores, None) for stats in before.values() if stats), None)
        for container in containers:
            if not container.has_use:
                continue
            old, new = before.get(container.id, started), None
            try:
                new = self.docker.stats(container.id)
            except Forbidden as error:
                if self.refused_at is None:
                    logging.warning("No history of the containers, see the README: %s", error)
                self.refused_at, self.stats = time.monotonic(), {}
                return None
            except ERRORS:
                pass
            use[container.name] = container_use(old, new)
            self.stats[container.id] = new
        self.refused_at = None
        return use

    def save(self, now):
        end = int(now // STEP * STEP)
        if self.saved == end:
            return
        done = [part for part in self.parts if part[0] < end]
        self.parts = [part for part in self.parts if part[0] >= end]
        with connection(self.path) as db:
            if self.saved is None:
                last = db.execute("SELECT max(at) FROM steps WHERE at < ?", (end,)).fetchone()[0]
                self.saved = 0 if last is None else last + STEP
            self.saved = min(self.saved, end)
            start = max(self.saved, end - SAMPLES_KEPT)
            for at in range(start, end, STEP):
                readings = self.samples(at, at + STEP)
                if not readings:
                    continue
                body = dict(server=join_server([server_part(reading) for reading in readings]),
                            containers=join_containers([use for taken, use in done if at <= taken < at + STEP]))
                db.execute("INSERT OR REPLACE INTO steps VALUES (?, ?)", (at, json.dumps(body, separators=(",", ":"))))
            db.execute("DELETE FROM steps WHERE at < ?", (end - KEPT,))
        self.saved = end


def columns(values):
    return dict(average=[value and value[0] for value in values], peak=[value and value[1] for value in values])


def container_problem(docker):
    try:
        running = [container for container in docker.containers() if container.has_use]
        if running:
            docker.stats(running[0].id)
    except Forbidden:
        return "refused"
    except ERRORS:
        return "unavailable"
    return None


def read_timeline(path, now, seconds, step):
    times, servers, containers = [], [], []
    with connection(path) as db:
        rows = db.execute("SELECT at, body FROM steps WHERE at >= ? AND at <= ? ORDER BY at",
                          (int((now - seconds) // step * step), now - STEP))
        for at, group in groupby(rows, lambda row: row[0] // step * step):
            parts = [json.loads(body) for _, body in group]
            times.append(at)
            servers.append(join_server([part["server"] for part in parts]))
            containers.append(join_containers([part["containers"] for part in parts]))

    def use(name, value):
        return columns([None if part is None else part.get(name, NOT_RUNNING)[value] for part in containers])

    names = sorted({name for part in containers if part for name in part})
    return dict(now=now, step=step, times=times,
                server={name: columns([part.get(name) for part in servers]) for name in sorted({name for part in servers for name in part})},
                containers=[dict(name=name, cpu=use(name, 0), memory=use(name, 1)) for name in names])
