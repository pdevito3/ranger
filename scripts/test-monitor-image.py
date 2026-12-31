#!/usr/bin/env python3
import base64
from importlib import import_module
import json
import os
from pathlib import Path
import re
import time

from cryptography.hazmat.primitives import hpke
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.serialization import Encoding, NoEncryption, PrivateFormat

daemon = import_module("test-monitor-docker")
run, docker, wait_for, DAEMON = daemon.run, daemon.docker, daemon.wait_for, daemon.DAEMON

SERVER = "0F3E6C1A-5D0B-4C52-9A59-3B1A2C4D5E6F"
PHONE_KEY = X25519PrivateKey.generate()
KEY_TEXT = ec.generate_private_key(ec.SECP256R1()).private_bytes(Encoding.PEM, PrivateFormat.PKCS8, NoEncryption()).decode()
CRASHES_ONCE = "test -e /go && exec sleep 99999; until test -e /go; do sleep 0.2; done; exit 1"
STATS_RULE, OLD_RULE = "(/containers/(json|[0-9a-f]{64}/stats)|/events)", "(/containers/json|/events)"
STEADY_LOAD = f"""
services:
  steady:
    image: {daemon.IMAGE}
    init: true
    cpus: 0.5
    command: [python, -c, "memory = bytearray(100 * 2 ** 20)\\nwhile True: pass"]
"""
FAKE_IMAGE = """
FROM ranger-monitor
USER root
WORKDIR /app
COPY requirements-test.txt fake_apns.py /app/
RUN pip install -q -r requirements-test.txt
CMD ["python", "fake_apns.py", "/fake"]
"""
# The network has no way out, so no request can go to the real Apple while the fake one is off.
TEST_SERVICES = """
services:
  ranger:
    image: ranger-monitor
    environment: [RANGER_INTERVAL=3, CURL_CA_BUNDLE=/fake/ca.pem, "RANGER_PEER_URL=http://other-server:8766"]
    volumes: ["/fake/ca.pem:/fake/ca.pem:ro"]
  other-server:
    image: ranger-monitor
    container_name: other-server
    init: true
    environment: [RANGER_INTERVAL=3, RANGER_HEALTH_PORT=8766, RANGER_HOST_SYS=/host/sys]
    volumes: ["/fake/sys:/host/sys:ro"]
  apple:
    image: fake-apns
    container_name: apple
    volumes: ["/fake:/fake"]
    networks: {default: {aliases: [api.sandbox.push.apple.com]}}
networks: {default: {internal: true}}
"""
# The interfaces of the test daemon are all virtual, so one sender reads the counters of a pretended server.
FAKE_HARDWARE = """
cd /fake/sys && mkdir -p class/net/eth0/device class/net/eth0/statistics block/sda/device
count=0
while count=$((count + 1000)); do
    echo $count > class/net/eth0/statistics/rx_bytes
    echo $count > class/net/eth0/statistics/tx_bytes
    echo "1 1 $count 1 1 1 $count 1 1 1 1" > block/sda/stat
    sleep 1
done
"""


def shell(script, **options):
    return run("docker", "exec", "-i", DAEMON, "sh", "-c", script, **options)


def compose_up(key, services="readme"):
    run("docker", "exec", "-i", "-e", "RANGER_APNS_KEY=" + key, "-e", "RANGER_APNS_KEY_ID=ABC123DEFG", DAEMON,
        "docker", "compose", "-p", "test", "-f", f"/work/{services}.yml", "-f", "/work/test.yml", "up", "-d")


def register(token, server=SERVER):
    request = dict(server=server, token=token, key=base64.b64encode(PHONE_KEY.public_key().public_bytes_raw()).decode(),
                   topic="com.example.invalid", team="DEF123GHIJ", environment="sandbox")
    text = base64.b64encode(json.dumps(request).encode()).decode()
    return json.loads(docker("exec", "ranger", "python", "/app/ranger_monitor.py", "register", text))


def ask(sender, command, **request):
    text = base64.b64encode(json.dumps(request).encode()).decode()
    return json.loads(docker("exec", sender, "python", "/app/ranger_monitor.py", command, text))


def stored(sender, after=0):
    return ask(sender, "history", after=after)


def timeline(sender):
    return ask(sender, "timeline", seconds=86_400, step=300)


def start_steady_load():
    docker("compose", "-p", "app", "-f", "-", "up", "-d", "--force-recreate", input=STEADY_LOAD)
    return docker("inspect", "app-steady-1", "--format", "{{.Id}}").strip()


def steps_of_steady_load(after):
    answer = timeline("ranger")
    rows = [row for row in answer["containers"] if "steady" in row["name"]]
    if len(rows) > 1:
        raise SystemExit(f"FAIL one history of a container that Docker made again: {[row['name'] for row in rows]}")
    return [(row["cpu"]["average"][number], row["memory"]["average"][number]) for row in rows
            for number, at in enumerate(answer["times"]) if at >= after and row["cpu"]["average"][number] is not None]


def measured_by_docker():
    lines = [docker("stats", "--no-stream", "--format", "{{.CPUPerc}} {{.MemUsage}}", "app-steady-1").split() for _ in range(8)]
    return tuple(sum(values) / len(lines) for values in zip(*((float(cpu[:-1]), float(memory.removesuffix("MiB")) * 2 ** 20 / 1e6)
                                                             for cpu, memory, *_ in lines)))


def pushes():
    suite = hpke.Suite(hpke.KEM.X25519, hpke.KDF.HKDF_SHA256, hpke.AEAD.CHACHA20_POLY1305)
    requests = [json.loads(line) for line in shell("cat /fake/requests.jsonl 2>/dev/null; true").splitlines()]
    return requests, [json.loads(suite.decrypt(base64.b64decode(request["body"]["sealed"]), PHONE_KEY, info=b"ranger/alert/v1"))
                      for request in requests]


def expect(what, found, wanted):
    if found != wanted:
        raise SystemExit(f"FAIL {what}: {found}, not {wanted}")
    print(f"ok   {what}", flush=True)


def expect_push(what, *problems):
    count = expect_push.count = expect_push.count + 1
    wait_for(what, lambda: len(pushes()[1]) >= count, 400)
    time.sleep(12)
    expect(what, pushes()[1][count - 1:], [{"server": SERVER, "problems": list(problems)}])


def scenarios():
    run("docker", "run", "-d", "--privileged", "--name", DAEMON, "-v", f"{Path('Monitor').resolve()}:/monitor:ro",
        daemon.DAEMON_IMAGE)
    wait_for("the Docker daemon", lambda: docker("info", "--format", "{{.ServerVersion}}", check=False).strip())
    docker("build", "-q", "-t", "ranger-monitor", "/monitor")
    docker("build", "-q", "-t", "fake-apns", "-f", "-", "/monitor", input=FAKE_IMAGE)
    services = re.search(r"```yaml\n(services:.*?)```", Path("Monitor/README.md").read_text(), re.S)[1]
    shell("mkdir -p /work /fake/sys && cat > /work/readme.yml", input=services)
    if STATS_RULE not in services:
        raise SystemExit("The README has a different rule for the stats of a container")
    shell("cat > /work/old-rule.yml", input=services.replace(STATS_RULE, OLD_RULE))
    run("docker", "exec", "-d", DAEMON, "sh", "-c", FAKE_HARDWARE)
    shell("cat > /work/test.yml", input=TEST_SERVICES)
    shell("cat > /fake/answer.json", input='{"status": 200}')
    # The certificate must exist before the sender mounts it.
    docker("run", "--rm", "-v", "/fake:/fake", "fake-apns", "python", "-c",
           "import fake_apns, pathlib; fake_apns.write_certificate(pathlib.Path('/fake'))")

    for number, (form, key) in enumerate({"spaces": KEY_TEXT.replace("\n", " "), "one line": KEY_TEXT.replace("\n", ""),
                                          "line ends": KEY_TEXT}.items()):
        compose_up(key, "old-rule" if number == 0 else "readme")
        wait_for("the fake APNs server", lambda: shell("docker exec apple nc -z 127.0.0.1 443 && echo up", check=False))
        answer = register(f"{number:064x}")
        answer.pop("temperature")
        expect(f"registration, key text with {form}", answer,
               {"containers": True, "disk": True, "apple": {"status": 200, "reason": None}})
        if number == 0:
            first_load = start_steady_load()
            expect("an old rule of the proxy", timeline("ranger")["problem"], "refused")
            wait_for("a refused request", lambda: "No history of the containers" in shell("docker logs ranger 2>&1"))
            samples = len(stored("ranger")["readings"])
            wait_for("samples with an old rule of the proxy", lambda: len(stored("ranger")["readings"]) > samples)
        else:
            expect("the rule of the README", timeline("ranger")["problem"], None)
    expect("a sender without Docker", timeline("other-server")["problem"], "unavailable")
    expect("the same registration again", register(f"{number:064x}")["apple"], None)
    expect("one test push for each token", pushes()[1], [{"server": SERVER, "problems": [], "test": True}] * 3)
    expect_push.count = 3

    expect("user", docker("exec", "ranger", "id", "-u").strip(), "10001")
    wait_for("stored rates", lambda: {"cpuPercent", "network", "diskIO"} <= set(stored("other-server")["readings"][-1]))
    wait_for("stored CPU usage", lambda: "cpuPercent" in stored("ranger")["readings"][-1])
    answer = stored("ranger")
    expect("no traffic of the container itself", "network" in answer["readings"][-1], False)
    expect("disk usage of the server", "diskPercent" in answer["readings"][-1], True)
    expect("the sender sees the interfaces of the server", "docker0" in docker("exec", "ranger", "ls", "/host/sys/class/net").split(), True)
    expect("no reading twice", all(reading["timestamp"] > answer["now"] for reading in stored("ranger", answer["now"])["readings"]), True)
    ports = docker("exec", "ranger", "cat", "/proc/net/tcp", "/proc/net/tcp6")
    # Docker has its own DNS server at 127.0.0.11 in each container.
    expect("no open port", [line for line in ports.splitlines() if " 0A " in line and "0B00007F" not in line], [])
    second_load = start_steady_load()
    expect("Docker made the container again", second_load != first_load, True)
    recreated = time.time()
    reach = f"import http.client, sys\nfor method, path in (('GET', '/containers/{second_load}/stats?stream=false'), ('GET', '/containers/{second_load}/json'), ('GET', '/containers/{second_load}/logs'), ('GET', '/containers/json/json'), ('GET', '/info/events'), ('POST', '/containers/ranger/stop')):\n" \
            "    c = http.client.HTTPConnection('ranger-docker', 2375); c.request(method, path); print(c.getresponse().status)"
    expect("the filter stops other requests", docker("exec", "ranger", "python", "-c", reach).split(), ["200", "403", "403", "403", "403", "405"])

    for name in ("web", "db"):
        daemon.start(name, CRASHES_ONCE)
    time.sleep(12)
    shell("cat > /fake/answer.json", input='{"status": 200, "delay": 6}')
    docker("exec", "web", "touch", "/go")
    wait_for("a push for web", lambda: len(pushes()[0]) == 4)
    processes = shell("cat /proc/[0-9]*/cmdline | tr '\\0' ' '")
    expect_push("push for a crash", "web stopped with exit code 1")
    shell("cat > /fake/answer.json", input='{"status": 200}')

    docker("stop", "apple")
    docker("exec", "db", "touch", "/go")
    wait_for("an outage", lambda: "no connection to Apple" in shell("docker logs ranger 2>&1"))
    docker("start", "apple")
    expect_push("one push after an outage", "web stopped with exit code 1", "db stopped with exit code 1")

    log = shell("docker logs ranger 2>&1")
    requests = pushes()[0]
    expect("curl was in the process list", "curl --config -" in processes, True)
    secrets = [f"{2:064x}", KEY_TEXT.splitlines()[1], *[request["body"]["sealed"] for request in requests],
               *[request["headers"]["authorization"].split()[1] for request in requests]]
    expect("no secret in the log or the process list", [secret for secret in secrets if secret in log + processes], [])
    print("     memory of the sender:", docker("stats", "--no-stream", "--format", "{{.MemUsage}}", "ranger").strip())

    docker("start", "web", "db")
    expect_push("all is OK again")
    docker("stop", "other-server")
    expect_push("push for another server that is off", "other-server does not answer")

    wait_for("steps of a container", lambda: steps_of_steady_load(recreated), 640)
    expect("one history of a container that Docker made again", len(steps_of_steady_load(0)) > 1, True)
    (cpu, memory), (docker_cpu, docker_memory) = steps_of_steady_load(recreated)[-1], measured_by_docker()
    print(f"     sender: {cpu}% CPU, {memory} MB. docker stats: {docker_cpu:.1f}% CPU, {docker_memory:.1f} MB")
    expect("the same CPU as docker stats", abs(cpu - docker_cpu) < 10, True)
    expect("the same memory as docker stats", abs(memory - docker_memory) < 3, True)
    print(shell("docker logs ranger 2>&1"))


if __name__ == "__main__":
    os.chdir(Path(__file__).resolve().parent.parent)
    try:
        scenarios()
    except SystemExit:
        print(docker("compose", "-p", "test", "logs", check=False))
        raise
    finally:
        run("docker", "rm", "-f", "-v", DAEMON, check=False)
