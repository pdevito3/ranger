from __future__ import annotations

from dataclasses import dataclass, field
from typing import Literal

LOOP_SECONDS, LOOP_CRASHES = 600, 3
GONE_SECONDS = 600
STORED_EVENTS = 256  # Docker deletes its oldest event for each new one after that.
EVENT_OVERLAP = 60  # A stop request can come before a sample, and the end of the container after it.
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

    @property
    def has_use(self):
        return self.state in ("running", "paused")


@dataclass(frozen=True)
class Event:
    container: str
    at: float
    action: str
    signal: str = ""
    exit: int = 0


@dataclass(frozen=True)
class Look:
    at: float
    containers: list
    events: list
    events_lost: bool = False


@dataclass(frozen=True)
class Problem:
    key: str
    text: str


@dataclass
class Seen:
    id: str
    ran: bool = False
    asked: float | None = None
    exit: int | None = None
    crashes: list = field(default_factory=list)
    last_look: float = 0

    def apply(self, event):
        """Docker can report an event a second time. The result must stay the same."""
        if event.action == "start":
            self.asked = self.exit = None
        elif event.action == "kill" and event.signal in ("2", "9", "15"):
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
        self.crashes = [at for at in self.crashes if abs(now - at) < LOOP_SECONDS]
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
    by_id = {seen.id: seen for seen in memory.values()}
    kept, problems = {}, []
    for container in look.containers:
        if container.oneoff:
            continue
        seen = by_id.get(container.id) or Seen(container.id)
        # During an update, the new container first has a temporary name.
        service = memory.get(container.name)
        seen.ran = seen.ran or bool(service and service.ran)
        seen.last_look = look.at
        kept[container.name] = seen
        for event in look.events:
            if event.container == container.id:
                seen.apply(event)
        text = seen.check(container, look.at)
        if text:
            # A crash of an unhealthy container is a new problem, not a new text for the old one.
            key = "container:" + container.name + (":health" if text == "is unhealthy" else "")
            problems.append(Problem(key, f"{container.name} {text}"))
    for name, seen in memory.items():
        # An update removes the old container before the new one has its name.
        if name not in kept and seen.ran and abs(look.at - seen.last_look) < GONE_SECONDS:
            kept[name] = Seen(id="", ran=True, last_look=seen.last_look)
    return kept, problems


def events_since(looked, trusted, now):
    """Return the start of the next event request. Events before `trusted` are not requests of the user."""
    if trusted > now:  # The clock went back.
        trusted = 0
    return max(min(looked, now) - EVENT_OVERLAP, trusted)


def lost_events(stored, before, looked):
    """Docker loses its stored events when it restarts. `before` is None if the monitor had no connection before.

    With systemd, a request during a restart waits and does not fail, so only the stored events show that restart."""
    if before is None:
        return not stored or stored[0] > looked
    return bool(before) and before[-1] not in stored and len(stored) < STORED_EVENTS


def forget_shutdown(memory, last_look):
    """Docker writes the same events when it shuts down, so a stop in the last minute before that is not a request."""
    for seen in memory.values():
        if seen.asked is not None and abs(last_look - seen.asked) <= SHUTDOWN:
            seen.asked = seen.exit = None


@dataclass
class Tracked:
    text: str
    phase: Literal["pending", "open", "clearing", "closed"]
    since: float
    times_opened: int


def step(tracked, problems, now, unknown_prefixes=()):
    active = {problem.key: problem.text for problem in problems}
    opened = closed = False
    for key, text in active.items():
        alert = tracked.get(key)
        if alert is None or alert.phase == "closed":
            tracked[key] = Tracked(text, "pending", now, alert.times_opened if alert else 0)
        elif alert.phase == "pending":
            tracked[key] = Tracked(text, "open", now, alert.times_opened + 1)
            opened = True
        else:
            alert.text, alert.phase = text, "open"
    for key, alert in list(tracked.items()):
        alert.since = min(alert.since, now)
        if key in active or key.startswith(tuple(unknown_prefixes)):
            continue
        if alert.phase == "pending" and not alert.times_opened:
            del tracked[key]
        elif alert.phase == "pending":
            alert.phase = "closed"
        elif alert.phase == "open":
            alert.phase, alert.since = "clearing", now
        elif alert.phase == "clearing" and now - alert.since >= min(HOLD * 2 ** (alert.times_opened - 1), LONGEST_HOLD):
            alert.phase, alert.since, closed = "closed", now, True
        elif alert.phase == "closed" and now - alert.since >= DAY:
            del tracked[key]
    return opened or closed and not current_problems(tracked)


def current_problems(tracked):
    """A problem that is clearing can come back without news, so the news must not say that it ended."""
    return [alert.text for alert in tracked.values() if alert.phase in ("open", "clearing")]
