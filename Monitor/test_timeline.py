import base64
import contextlib
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import unittest
from unittest.mock import patch

import ranger_monitor as monitor
import timeline
from alerts import Container
from docker_api import Docker, Forbidden, Stats

START = 1_798_000_200
MB = 1_000_000


def container(name, number, state="running"):
    return Container(f"{number:064x}", name, "image", state, "")


class Use(unittest.TestCase):
    def test_cpu_is_in_percent_of_one_core(self):
        before, after = Stats(10, 1_000, 4, 0), Stats(310, 1_800, 4, 5 * MB)
        self.assertEqual(timeline.container_use(before, after), [[150, 150], [5, 5]])

    def test_a_counter_that_starts_again_gives_no_cpu(self):
        for before in (None, Stats(500, 1_000, 4, 0), Stats(100, 9_000, 4, 0)):
            self.assertEqual(timeline.container_use(before, Stats(300, 9_000, 4, MB)), [None, [1, 1]])

    def test_a_container_without_an_answer_is_unknown(self):
        self.assertEqual(timeline.container_use(Stats(1, 1, 4, 0), None), [None, None])

    def test_memory_without_the_file_cache(self):
        def memory(stats):
            row = dict(cpu_stats=dict(cpu_usage=dict(total_usage=1), system_cpu_usage=2, online_cpus=3), memory_stats=stats)
            with patch.object(Docker, "request", return_value=json.dumps(row)):
                return Docker("tcp://docker").stats("a" * 64).memory

        self.assertEqual(memory(dict(usage=100, stats=dict(inactive_file=30, file=60))), 70)
        self.assertEqual(memory(dict(usage=100, stats=dict(total_inactive_file=30, inactive_file=5))), 70)
        self.assertEqual(memory(dict(usage=100, stats=dict(inactive_file=100))), 100)
        self.assertEqual(memory(dict(usage=100)), 100)
        self.assertIsNone(memory({}))


class FakeDocker:
    def __init__(self):
        self.use, self.time, self.cpu, self.error, self.requests = {}, 0, {}, None, 0

    def advance(self, seconds):
        self.time += seconds
        for item, (percent, _) in self.use.items():
            self.cpu[item.id] = self.cpu.get(item.id, 0) + seconds * percent * 1e7

    def containers(self):
        if isinstance(self.error, TimeoutError):
            raise self.error
        return list(self.use)

    def stats(self, container_id):
        self.requests += 1
        if self.error:
            raise self.error
        memory = next(memory for item, (_, memory) in self.use.items() if item.id == container_id)
        return Stats(self.cpu.get(container_id, 0), self.time * 2e9, 2, memory * MB)


class Timeline(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "ranger.sqlite3"
        self.now, self.docker = START, FakeDocker()
        for patcher in (patch.dict(os.environ, RANGER_DB=str(self.path), RANGER_DISK_PATH="/disk"),
                        patch.object(monitor.time, "time", side_effect=lambda: self.now),
                        patch.object(timeline.time, "monotonic", side_effect=lambda: self.docker.time),
                        patch.object(monitor, "open_docker", return_value=self.docker)):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.start_monitor()

    def start_monitor(self):
        self.history = monitor.open_history()
        self.recorder = timeline.Recorder(
            timeline.timeline_path(monitor.database()), self.docker,
            lambda start, end: [monitor.stored_reading(sample) for sample in self.history.samples(start, end)])

    def store(self, **values):
        sample = dict(dict(timestamp=self.now, temperature=None, memoryPercent=None, diskPercent=None, load=None), **values)
        with self.history.connection() as db:
            db.execute("INSERT INTO samples VALUES (?, ?, NULL, '', '[]')", (self.now, json.dumps(sample)))

    def run_for(self, seconds, interval=30, look=True, **values):
        for _ in range(0, seconds, interval):
            self.store(**values)
            self.recorder.record(self.now, list(self.docker.use) if look else None)
            self.now += interval
            self.docker.advance(interval)

    def ask(self, seconds=86_400, step=300, **request):
        text = base64.b64encode(json.dumps(dict(dict(seconds=seconds, step=step), **request)).encode()).decode()
        with contextlib.redirect_stdout(io.StringIO()) as output:
            monitor.command(["timeline", text])
        self.output = output.getvalue()
        self.assertEqual(self.output.count("\n"), 1)
        return json.loads(self.output)

    def containers(self, *range):
        return {row["name"]: (row["cpu"], row["memory"]) for row in self.ask(*range)["containers"]}

    def test_average_and_peak_of_a_step(self):
        web = container("web", 1)
        self.docker.use = {web: (10, 100)}
        self.run_for(270, cpuPercent=20, network=dict(down=100, up=1))
        self.docker.use = {web: (190, 400)}
        self.run_for(60, cpuPercent=70, network=dict(down=300, up=1))
        self.now += 5
        answer = self.ask()
        self.assertEqual((answer["now"], answer["step"], answer["times"], answer["problem"]), (START + 335, 300, [START], None))
        self.assertEqual(answer["server"], {"cpuPercent": {"average": [25], "peak": [70]},
                                            "networkDown": {"average": [120], "peak": [300]}, "networkUp": {"average": [1], "peak": [1]}})
        self.assertEqual(self.containers()["web"], ({"average": [10], "peak": [10]}, {"average": [130], "peak": [400]}))

    def test_the_step_that_still_runs_is_not_in_the_answer(self):
        self.docker.use = {container("web", 1): (10, 100)}
        self.run_for(300)
        self.assertEqual((self.ask()["times"], self.containers()), ([], {}))

    def test_wide_steps_keep_a_short_peak(self):
        web = container("web", 1)
        for seconds, percent in ((600, 0), (30, 180), (1_200, 0)):
            self.docker.use = {web: (percent, 100)}
            self.run_for(seconds)
        cpu, memory = self.containers(604_800, 1_800)["web"]
        self.assertEqual(cpu, {"average": [3], "peak": [180]})
        self.assertEqual(memory, {"average": [100], "peak": [100]})

    def test_the_history_continues_with_a_new_id(self):
        self.docker.use = {container("web", 1): (20, 100)}
        self.run_for(300)
        self.docker.use = {container("web", 2): (20, 100)}
        self.docker.cpu[container("web", 2).id] = 30 * 20 * 1e7
        self.run_for(330)
        self.assertEqual(self.containers(), {"web": ({"average": [20, 20], "peak": [20, 20]}, {"average": [100, 100], "peak": [100, 100]})})

    def test_two_containers_of_one_service_stay_apart(self):
        self.docker.use = {container("app-web-1", 1): (20, 100), container("app-web-2", 2): (40, 50)}
        self.run_for(330)
        self.assertEqual({name: (cpu["peak"], memory["peak"]) for name, (cpu, memory) in self.containers().items()},
                         {"app-web-1": ([20], [100]), "app-web-2": ([40], [50])})

    def test_a_container_that_does_not_run_uses_nothing(self):
        web, job = container("web", 1), container("job", 2)
        self.docker.use = {web: (20, 100), container("off", 3, "exited"): (0, 0)}
        self.run_for(300)
        self.docker.use = {web: (20, 100), job: (50, 300)}
        self.run_for(150)
        self.docker.use = {web: (20, 100)}
        self.run_for(180)
        rows = self.containers()
        self.assertEqual(rows.keys(), {"web", "job"})
        self.assertEqual(rows["job"][1], {"average": [0, 150], "peak": [0, 300]})

    def test_the_cpu_of_a_job_that_only_one_sample_sees(self):
        web, job = container("web", 1), container("job", 2)
        self.docker.use = {web: (20, 100)}
        self.run_for(150)
        self.docker.use, self.docker.cpu[job.id] = {web: (20, 100), job: (150, 300)}, 30 * 150 * 1e7
        self.run_for(30)
        self.docker.use = {web: (20, 100)}
        self.run_for(150)
        self.assertEqual(self.containers()["job"][0], {"average": [15], "peak": [150]})

    def test_the_first_sample_after_a_start_does_not_count_the_cpu_of_the_past(self):
        web = container("web", 1)
        self.docker.use = {web: (20, 100)}
        self.docker.advance(86_400)
        self.run_for(330)
        self.docker.error = OSError("500")
        self.run_for(300)
        self.docker.error = None
        self.run_for(300)
        self.assertEqual(self.containers()["web"][0]["peak"], [20, 20, 20])

    def test_a_step_in_which_no_container_ran_is_zero(self):
        web = container("web", 1)
        for use in ({web: (20, 100)}, {}, {web: (20, 100)}):
            self.docker.use = use
            self.run_for(300)
        self.run_for(30)
        self.assertEqual(self.containers()["web"][1]["average"], [100, 0, 100])

    def test_no_answer_of_docker_is_not_zero(self):
        self.docker.use = {container("web", 1): (20, 100)}
        self.run_for(300, load=1)
        self.run_for(300, look=False, load=1)
        self.docker.error = TimeoutError()
        self.run_for(300, load=1)
        self.docker.error = None
        self.run_for(330, load=1)
        self.assertEqual(self.ask()["server"]["load"]["average"], [1, 1, 1, 1])
        self.assertEqual(self.containers()["web"][1]["average"], [100, None, None, 100])

    def test_the_answer_tells_why_there_are_no_containers(self):
        self.docker.use = {container("web", 1): (20, 100)}
        for error, problem in ((Forbidden("403"), "refused"), (TimeoutError(), "unavailable"), (OSError("500"), "unavailable"), (None, None)):
            self.docker.error = error
            self.assertEqual(self.ask()["problem"], problem)

    def test_a_refusal_is_logged_once_and_ends_without_a_restart(self):
        self.docker.use = {container("web", 1): (20, 100)}
        self.docker.error = Forbidden("403")
        with self.assertLogs() as logs:
            self.run_for(900, load=1)
        self.assertEqual((len(logs.output), self.docker.requests), (1, 3))
        self.docker.error = None
        self.run_for(630, load=1)
        self.assertEqual(self.ask()["server"]["load"]["average"], [1, 1, 1, 1, 1])
        self.assertEqual(self.containers()["web"][1]["average"], [None, None, None, 100, 100])

    def test_a_restart_continues_the_step(self):
        self.docker.use = {container("web", 1): (20, 100)}
        self.run_for(420, load=1)
        self.start_monitor()
        self.run_for(210, load=3)
        self.assertEqual(self.ask()["server"]["load"], {"average": [1, 2.2], "peak": [1, 3]})
        self.assertEqual(self.containers()["web"][1]["average"], [100, 100])

    def test_a_new_timeline_starts_with_the_samples_that_the_older_version_stored(self):
        for _ in range(4):
            self.store(load=1)
            self.now += 21_600
        self.run_for(30, load=1)
        self.assertEqual(self.ask()["server"]["load"]["average"], [1, 1, 1, 1])

    def test_a_correction_of_the_clock_loses_no_step(self):
        self.docker.use = {container("web", 1): (20, 100)}
        self.run_for(1_200, load=1)
        self.now -= 900
        with self.history.connection() as db:
            db.execute("DELETE FROM samples WHERE at >= ?", (self.now,))
        self.run_for(930, load=2)
        self.assertEqual(self.ask()["server"]["load"]["average"], [1, 2, 2, 2])
        self.assertEqual(self.containers()["web"][1]["average"], [100, 100, 100, 100])

    def test_a_sleep_of_the_server_is_a_gap(self):
        self.run_for(300, load=1)
        self.now += 3_600
        self.run_for(330, load=1)
        self.assertEqual(self.ask()["times"], [START, START + 3_900])

    def test_a_failed_write_loses_no_server_value(self):
        self.run_for(300, load=1)
        with patch.object(self.recorder, "path", self.path.parent), self.assertRaises(sqlite3.Error):
            self.run_for(30, load=1)
        self.now += 30
        self.run_for(300, load=1)
        self.assertEqual(self.ask()["server"]["load"]["average"], [1, 1])

    def test_the_disk_of_the_container_itself_is_not_stored(self):
        del os.environ["RANGER_DISK_PATH"]
        self.run_for(330, diskPercent=17, load=1)
        self.assertEqual(self.ask()["server"].keys(), {"load"})

    def test_invalid_requests(self):
        for request in (dict(seconds=0), dict(seconds="86400"), dict(seconds=604_801), dict(step=0), dict(step=301), dict(step=True),
                        dict(step=None), dict(seconds=604_800, step=300), dict(seconds=300, step=600)):
            with self.subTest(request), self.assertRaisesRegex(SystemExit, "^The app sent no valid range$"):
                self.ask(**request)

    def test_seven_days_of_40_containers_stay_small(self):
        self.docker.use = {container(f"project-{number}-service-1", number): (1.23 * number, 10.1 * 1.17 ** number) for number in range(40)}
        traffic = dict(down=1_234_567, up=1_234_567)
        self.run_for(8 * 86_400, 300, temperature=54.25, memoryPercent=64.25, diskPercent=17.25, load=12.34, cpuPercent=12.34,
                     network=traffic, diskIO=traffic)
        for seconds, step, steps in ((86_400, 300, 288), (604_800, 1_800, 336)):
            self.assertAlmostEqual(len(self.ask(seconds, step)["times"]), steps, delta=1)
            self.assertLess(len(self.output), 0.75 * 512 * 1024)
        self.assertLess(self.recorder.path.stat().st_size, 10 * MB)


if __name__ == "__main__":
    unittest.main()
