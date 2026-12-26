import unittest

import alerts
from alerts import Container, Event, Look


class ContainerRules(unittest.TestCase):
    """scripts/test-monitor-docker.py checks the same rules with a real Docker."""

    def setUp(self):
        self.memory, self.now = {}, 1000

    def look(self, state, *events, status="", after=30, oneoff=False, ident="1"):
        self.now += after
        rows = [Container(ident, "web", "nginx", state, status, oneoff)] if state else []
        self.memory, problems = alerts.check_containers(self.memory, Look(self.now, rows, events))
        return [problem.text for problem in problems]

    def event(self, action, seconds=1, **fields):
        return Event("1", self.now + seconds, action, **fields)

    def test_crash_and_requested_stop(self):
        self.look("running")
        crash = [self.event("die", exit=1)]
        self.assertEqual(self.look("exited", *crash), ["web stopped with exit code 1"])
        self.look("running", *crash, self.event("start"))
        stop = [self.event("kill", 1, signal="15"), self.event("die", 2, exit=143), self.event("stop", 3)]
        self.assertEqual(self.look("exited", *stop), [])

    def test_stop_request_before_a_sample_and_the_end_after_it(self):
        self.look("running")
        kill = self.event("kill", 29, signal="15")
        self.assertEqual(self.look("running", kill), [])
        self.assertEqual(self.look("exited", kill, self.event("die", exit=143)), [])

    def test_repeated_events_do_not_add_crashes(self):
        crash = [self.event("die", exit=1), self.event("start", 2)]
        for _ in range(3):
            self.assertEqual(self.look("running", *crash, after=5), [])

    def test_crash_loop_that_ends_stays_a_problem(self):
        crashes = [self.event("die", second, exit=1) for second in (1, 2, 3)]
        self.assertEqual(self.look("restarting", *crashes), ["web restarts again and again"])
        self.assertEqual(self.look("exited", *crashes), ["web stopped with exit code 1"])
        self.assertEqual(self.look("exited", after=alerts.LOOP_SECONDS), ["web stopped with exit code 1"])

    def test_stop_with_an_own_signal_is_not_a_crash(self):
        for _ in range(3):
            self.look("running")
            stop = [self.event("kill", 1, signal="3"), self.event("die", 2, exit=3), self.event("stop", 3)]
            self.assertEqual(self.look("exited", *stop), [])
            self.assertEqual(self.look("running", *stop, self.event("start")), [])

    def test_shutdown_stops_are_not_requests(self):
        self.look("running")
        stop = [self.event("kill", 28, signal="15"), self.event("die", 29, exit=0), self.event("stop", 29)]
        self.look("exited", *stop)
        alerts.forget_shutdown(self.memory, self.now)
        self.assertEqual(self.look("exited"), ["web did not start again"])

    def test_early_stop_request_outlives_a_shutdown(self):
        self.look("running")
        self.look("exited", self.event("kill", signal="9"), self.event("die", exit=137))
        self.look("exited", after=alerts.SHUTDOWN)
        alerts.forget_shutdown(self.memory, self.now)
        self.assertEqual(self.look("exited"), [])

    def test_not_a_service(self):
        self.assertEqual(self.look("exited"), [])
        self.assertEqual(self.look("exited", self.event("die", exit=127)), [])
        self.look("running", oneoff=True)
        self.assertEqual(self.look("exited", self.event("die", exit=1), oneoff=True), [])

    def test_new_container_with_the_same_name(self):
        self.look("running")
        self.assertEqual(self.look("exited", Event("2", self.now, "die", exit=1), ident="2"), ["web stopped with exit code 1"])
        self.assertEqual(self.look("running", ident="3", status="Up 5 seconds (unhealthy)"), ["web is unhealthy"])


class Phases(unittest.TestCase):
    def run_steps(self, pattern, period=30):
        tracked, found = {}, []
        for number, names in enumerate(pattern):
            problems = [alerts.Problem(name, name.upper()) for name in names]
            news = alerts.step(tracked, problems, number * period)
            if news is not None:
                found.append((number * period, news))
        return found

    def test_one_bad_sample_is_silent(self):
        self.assertEqual(self.run_steps(["", "a", "", "", ""]), [])

    def test_opens_once_and_clears_after_the_hold_time(self):
        self.assertEqual(self.run_steps(["a"] * 4 + [""] * 5 + ["a"] * 4 + [""] * 12), [(30, ["A"]), (390 + 300, [])])

    def test_two_problems_share_the_news(self):
        self.assertEqual(self.run_steps(["a", "a", "ab", "ab"] + ["b"] * 12 + [""] * 11),
                         [(30, ["A"]), (90, ["A", "B"]), (480 + 300, [])])

    def test_news_lists_a_problem_that_can_come_back(self):
        self.assertEqual(self.run_steps(["a", "a", "b", "b"] + ["ab"] * 3), [(30, ["A"]), (90, ["A", "B"])])

    def test_flapping_makes_few_alerts(self):
        day = ["a" if number * 30 % 900 < 90 else "" for number in range(2880)]
        self.assertEqual(len(self.run_steps(day)), 5)

    def test_unknown_keeps_the_phase(self):
        tracked = {}
        problem = [alerts.Problem("container:web", "web is unhealthy")]
        alerts.step(tracked, problem, 0)
        self.assertEqual(alerts.step(tracked, problem, 30), ["web is unhealthy"])
        for now in range(60, 6000, 30):
            self.assertIsNone(alerts.step(tracked, [], now, ["container:"]))
        self.assertIsNone(alerts.step(tracked, [], 6000))
        self.assertEqual(alerts.step(tracked, [], 6300), [])


if __name__ == "__main__":
    unittest.main()
