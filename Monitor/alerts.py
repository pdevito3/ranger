"""The rules that turn samples into alerts. This module does no I/O and does not read the clock."""
from __future__ import annotations

from dataclasses import dataclass, field

LOOP_SECONDS, LOOP_CRASHES = 600, 3
SHUTDOWN = 60
HOLD, LONGEST_HOLD, DAY = 300, 3600, 86400


@dataclass(frozen=True)
class Container:
    id: str
    name: str
    image: str
    state: str
    status: str
    oneoff: bool = False  # made by "docker compose run"


@dataclass(frozen=True)
class Event:
    container: str
    at: float
    action: str
    signal: str = ""
    exit: int = 0


@dataclass(frozen=True)
class Look:
    """What Docker told about its containers at one time."""
    at: float
    containers: list
    events: list             # since the last look or earlier
    restarted: bool = False  # Docker does not remember events from before the last look


@dataclass(frozen=True)
class Problem:
    key: str
    text: str


@dataclass
class Seen:
    """What the monitor remembers of the container with one name."""
    id: str
    ran: bool = False           # an earlier sample saw it running, or it restarted again and again
    asked: float | None = None  # time of a stop request through the Docker API
    exit: int | None = None     # None if Docker did not report an end
    crashes: list = field(default_factory=list)

    def apply(self, event):
        """Docker can report an event a second time. The result must stay the same."""
        if event.action == "start":
            self.asked = self.exit = None
        elif event.action == "kill" and event.signal in ("9", "15"):
            self.asked = event.at
        elif event.action == "die":
            self.exit = event.exit
            if self.asked is None and self.exit and event.at not in self.crashes:
                self.crashes.append(event.at)
        elif event.action == "stop":
            # If the image has its own stop signal, only this event shows that the end was not a crash.
            if self.asked is None and self.exit:
                self.crashes = self.crashes[:-1]
            self.asked = event.at

    def check(self, container, now):
        self.crashes = [at for at in self.crashes if at > now - LOOP_SECONDS]
        loop = len(self.crashes) >= LOOP_CRASHES
        self.ran = self.ran or loop or container.state == "running"
        if container.state == "running":
            self.asked = self.exit = None
        if container.state in ("running", "restarting"):
            if loop:
                return "restarts again and again"
            return "is unhealthy" if "(unhealthy)" in container.status else None
        if container.state not in ("exited", "dead") or self.asked is not None or not self.ran:
            return None
        if self.exit is None:
            return "did not start again"
        return f"stopped with exit code {self.exit}" if self.exit else None


def check_containers(memory, look):
    kept, problems = {}, []
    for container in look.containers:
        if container.oneoff:
            continue
        old = memory.get(container.name)
        seen = old if old and old.id == container.id else Seen(container.id, ran=bool(old and old.ran))
        kept[container.name] = seen
        for event in look.events:
            if event.container == container.id:
                seen.apply(event)
        text = seen.check(container, look.at)
        if text:
            problems.append(Problem("container:" + container.name, f"{container.name} {text}"))
    return kept, problems


def forget_shutdown(memory, last_look):
    """Docker writes the same events when it shuts down, so a stop in the last minute before that is not a request."""
    for seen in memory.values():
        if seen.asked is not None and seen.asked >= last_look - SHUTDOWN:
            seen.asked = seen.exit = None


@dataclass
class Tracked:
    text: str
    phase: str   # pending, open, clearing, closed
    since: float
    opened: int  # how often it opened, until it stays closed for a day


def step(tracked, problems, now, unknown=()):
    """Change the phase of each alert. Return the news: all open problems, [] for "all is OK again", or None.
    An alert keeps its phase if its key starts with a text in `unknown`."""
    active = {problem.key: problem.text for problem in problems}
    opened = closed = False
    for key, text in active.items():
        alert = tracked.get(key)
        if alert is None or alert.phase == "closed":
            tracked[key] = Tracked(text, "pending", now, alert.opened if alert else 0)
        elif alert.phase == "pending":
            tracked[key] = Tracked(text, "open", now, alert.opened + 1)
            opened = True
        else:
            alert.text, alert.phase = text, "open"
    for key, alert in list(tracked.items()):
        if key in active or key.startswith(tuple(unknown)):
            continue
        if alert.phase == "pending" and not alert.opened:
            del tracked[key]
        elif alert.phase == "pending":
            alert.phase = "closed"
        elif alert.phase == "open":
            alert.phase, alert.since = "clearing", now
        elif alert.phase == "clearing" and now - alert.since >= min(HOLD * 2 ** (alert.opened - 1), LONGEST_HOLD):
            alert.phase, alert.since, closed = "closed", now, True
        elif alert.phase == "closed" and now - alert.since >= DAY:
            del tracked[key]
    # A problem that is clearing can come back without news, so the news must still list it.
    current = [alert.text for alert in tracked.values() if alert.phase in ("open", "clearing")]
    return current if opened or closed and not current else None
