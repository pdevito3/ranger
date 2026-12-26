import unittest

import alerts
from alerts import Container, Event, Look


class ContainerRules(unittest.TestCase):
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

    def test_clock_that_goes_back_after_a_stop_request(self):
        self.look("running")
        self.look("exited", self.event("kill", signal="15"), self.event("die", 2, exit=0))
        self.now -= 3600
        alerts.forget_shutdown(self.memory, self.now)
        self.assertEqual(self.look("exited"), [])

    def test_update_with_a_look_between_the_old_and_the_new_container(self):
        self.look("running")
        self.assertEqual(self.look(None), [])
        self.assertEqual(self.look(None), [])
        crash = Event("2", self.now, "die", exit=1)
        self.assertEqual(self.look("exited", crash, ident="2"), ["web stopped with exit code 1"])

    def test_update_with_a_look_at_the_temporary_name(self):
        self.look("running")
        rows = [Container("1", "web", "nginx", "running", ""), Container("2", "1_web", "nginx", "created", "")]
        self.memory, _ = alerts.check_containers(self.memory, Look(self.now, rows, []))
        crash = Event("2", self.now, "die", exit=1)
        self.assertEqual(self.look("exited", crash, ident="2"), ["web stopped with exit code 1"])

    def test_events_before_docker_answered_again_are_not_read(self):
        self.assertEqual(alerts.events_since(looked=1000, trusted=0, now=1010), 1000 - alerts.EVENT_OVERLAP)
        self.assertEqual(alerts.events_since(looked=1000, trusted=1005, now=1010), 1005)

    def test_lost_events(self):
        self.assertTrue(alerts.lost_events([], None, looked=10))
        self.assertTrue(alerts.lost_events([11, 12], None, looked=10))
        self.assertFalse(alerts.lost_events([9, 12], None, looked=10))
        self.assertTrue(alerts.lost_events([], [5, 6], looked=10))
        self.assertTrue(alerts.lost_events([11, 12], [5, 6], looked=10))
        self.assertFalse(alerts.lost_events([5, 6, 11], [5, 6], looked=10))
        self.assertFalse(alerts.lost_events([11], [], looked=10))

    def test_docker_that_deletes_its_oldest_events_did_not_restart(self):
        stored = list(range(alerts.STORED_EVENTS + 1))
        self.assertFalse(alerts.lost_events(stored[1:], stored[:-1], looked=stored[-2]))
        self.assertFalse(alerts.lost_events(stored[2:], stored[:-1], looked=stored[-2]))

    def test_clock_that_goes_back_after_a_restart_of_docker(self):
        self.assertEqual(alerts.events_since(looked=1000, trusted=1005, now=400), 400 - alerts.EVENT_OVERLAP)

    def test_name_that_is_gone_for_long_is_forgotten(self):
        self.look("running")
        self.look(None)
        self.assertEqual(self.look(None, after=alerts.GONE_SECONDS), [])
        self.assertEqual(self.memory, {})

    def test_not_a_service(self):
        self.assertEqual(self.look("exited"), [])
        self.assertEqual(self.look("exited", self.event("die", exit=127)), [])
        self.look("running", oneoff=True)
        self.assertEqual(self.look("exited", self.event("die", exit=1), oneoff=True), [])

    def test_new_container_with_the_same_name(self):
        self.look("running")
        self.assertEqual(self.look("exited", Event("2", self.now, "die", exit=1), ident="2"), ["web stopped with exit code 1"])
        self.assertEqual(self.look("running", ident="3", status="Up 5 seconds (unhealthy)"), ["web is unhealthy"])

    def test_crash_of_an_unhealthy_container_is_a_new_alert(self):
        tracked, news = {}, []
        crash = [self.event("die", 100, exit=1)]
        for state, events in [("running", [])] * 3 + [("exited", crash)] * 2:
            self.now += 30
            rows = [Container("1", "web", "nginx", state, "Up (unhealthy)" if state == "running" else "")]
            self.memory, problems = alerts.check_containers(self.memory, Look(self.now, rows, events))
            if alerts.step(tracked, problems, self.now):
                news.append(alerts.current_problems(tracked))
        self.assertEqual(news, [["web is unhealthy"], ["web is unhealthy", "web stopped with exit code 1"]])

    def test_interrupt_by_the_user(self):
        self.look("running")
        self.assertEqual(self.look("exited", self.event("kill", signal="2"), self.event("die", 2, exit=130)), [])

    def test_renamed_container_keeps_its_own_memory(self):
        def rows(first, second):
            return [Container("1", first, "nginx", "running", ""), Container("2", second, "nginx", "exited", "")]
        self.look("running")
        stopped = [Event("2", 1001, "kill", "15"), Event("2", 1002, "die", exit=0)]
        memory, _ = alerts.check_containers(self.memory, Look(1100, rows("web", "spare"), stopped))
        _, problems = alerts.check_containers(memory, Look(1200, rows("web-new", "web"), []))
        self.assertEqual(problems, [])


class Phases(unittest.TestCase):
    def run_steps(self, pattern, period=30):
        tracked, found = {}, []
        for number, names in enumerate(pattern):
            problems = [alerts.Problem(name, name.upper()) for name in names]
            if alerts.step(tracked, problems, number * period):
                found.append((number * period, alerts.current_problems(tracked)))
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

    def test_clock_that_goes_back_does_not_delay_the_end(self):
        tracked, problem = {}, [alerts.Problem("disk", "disk is full")]
        for now in (100000, 100030):
            alerts.step(tracked, problem, now)
        alerts.step(tracked, [], 100060)
        alerts.step(tracked, [], 1000)
        self.assertTrue(alerts.step(tracked, [], 1300))

    def test_flapping_makes_few_alerts(self):
        day = ["a" if number * 30 % 900 < 90 else "" for number in range(2880)]
        self.assertEqual(len(self.run_steps(day)), 5)

    def test_unknown_keeps_the_phase(self):
        tracked = {}
        problem = [alerts.Problem("container:web", "web is unhealthy")]
        alerts.step(tracked, problem, 0)
        self.assertTrue(alerts.step(tracked, problem, 30))
        for now in range(60, 6000, 30):
            self.assertFalse(alerts.step(tracked, [], now, ["container:"]))
        self.assertFalse(alerts.step(tracked, [], 6000))
        self.assertTrue(alerts.step(tracked, [], 6300))
        self.assertEqual(alerts.current_problems(tracked), [])


if __name__ == "__main__":
    unittest.main()
