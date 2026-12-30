#!/usr/bin/env python3
import json
from pathlib import Path
import shlex
import subprocess
import sys
import time

from compose_server import ACCOUNT, APP, BASE, Server, run, service, wait_for, work

VERSIONS, TOOL = sys.argv[1:] or ["29"], str(work / "compose-tool")
SOURCES = """Shared/Models.swift Shared/SSHProbe.swift Shared/Health.swift Shared/WidgetHostSummary.swift App/ContainerInventory.swift
    App/ContainerCommand.swift App/DockerLock.swift App/ComposeFiles.swift App/ComposeCheck.swift App/ComposeUpdate.swift App/ComposeDown.swift
    scripts/compose-tool.swift"""
SHELLS = ["/bin/ash", "/bin/bash", "/usr/bin/dash", "/bin/zsh", "/bin/mksh"]
SECRET = "hunter2"
failures = 0


def expect(what, actual, expected):
    global failures
    if actual != expected:
        failures += 1
        print(f"FAIL {what}\n  expected {expected!r}\n  got      {actual!r}", flush=True)


def build_tool():
    options = []
    if sys.platform != "darwin":
        # Linux has no Network module.
        (work / "Network.swift").write_text("public struct IPv6Address { public init?(_ text: String) { nil } }")
        run("swiftc", "-parse-as-library", "-emit-module", "-emit-library", "-static", "-module-name", "Network", "Network.swift", "-o", "libNetwork.a", cwd=work)
        options = ["-I", str(work), "-L", str(work), "-lNetwork"]
    run("swiftc", *SOURCES.split(), *options, "-o", TOOL, cwd=Path(__file__).resolve().parent.parent)


class Project:
    def __init__(self, server, name):
        self.server, self.name = server, name

    def list(self):
        return self.server.sh("docker ps -a --no-trunc --format '{{json .}}'")

    def tool(self, command, output="", rows=None):
        return run(TOOL, command, self.name, output, text=rows or self.list()).strip()

    def ask(self, command, output=""):
        return run(*self.server.ssh, self.tool(command, output))

    def answer(self, command, rows=None):
        # Docker lists the labels in a random order, and the app uses one list for the script and its answer.
        rows = rows or self.list()
        return self.tool("read-" + command, run(*self.server.ssh, self.tool(command, rows=rows)), rows)

    def state(self):
        return self.tool("read-update", self.ask("check"))

    def start_script(self):
        return self.tool("update", self.ask("check"))

    def update(self):
        return self.tool("read-update", run(*self.server.ssh, self.start_script()))

    def ended(self):
        wait_for("end of the update", lambda: "running" not in self.state())
        return self.state()

    def containers(self):
        rows = self.server.sh(f"""docker ps -aq --no-trunc --filter label=com.docker.compose.project={self.name} |
            xargs -r docker inspect --format '{{{{.Name}}}} {{{{.Id}}}}'""")
        return dict(row.lstrip("/").split() for row in rows.splitlines())

    def inside(self, service, command):
        return self.server.sh(f"docker exec {self.name}-{service}-1 {command}").strip()


SLEEPS = "command: sleep 9999"
NETWORK_STAYS = "Docker removed the containers, but not everything else of the project."


def check_updates(server, shell):
    app, folder = Project(server, "app"), "/srv/it's, app"
    place = shlex.quote(folder)

    def up(options):
        server.sh(f"cd {place} && docker compose -p app {options} up -d 2>&1")

    server.publish(1)
    server.write("/srv/env/prod.env", "TAG=blue\nCOMPOSE_PROFILES=debug")
    server.write(folder + "/prod.yml", f'services: {{web: {{environment: {{PASSWORD: "{SECRET}"}}}}}}')
    compose = f"""volumes: {{data: {{}}}}
services:
  web:
    {service(APP, 'environment: {TAG: "${TAG}", PLACE: "${PWD}"}', 'volumes: ["data:/data"]')}
  db:
    {service(BASE, SLEEPS)}
  debug:
    {service(APP, 'profiles: [debug]')}
"""
    server.write(folder + "/compose.yml", f"{compose}  old:\n    {service(BASE, SLEEPS)}")
    up("--env-file /srv/env/prod.env -f compose.yml -f prod.yml")
    server.sh("docker stop app-old-1")
    server.write(folder + "/compose.yml", compose)
    server.sh("docker exec app-web-1 touch /data/keep")
    server.sh(f"cd {place} && docker compose -p app --env-file /srv/env/prod.env run -d web sleep 9999 2>&1")
    server.write("/srv/env/prod.env", "TAG=blue\nCOMPOSE_PROFILES=debug\nCOMPOSE_REMOVE_ORPHANS=true")
    server.publish(2)

    plan = app.answer("check").splitlines()
    expect(f"{shell}: files", plan[:4], ["available", "files:", folder + "/compose.yml", folder + "/prod.yml"])
    expect(f"{shell}: changes and problems", plan[4:], ["unconfirmed:", "new:", "can skip:", "file problem: none"])
    expect(f"{shell}: secret in the answer of the server", SECRET in app.ask("check"), False)
    expect(f"{shell}: state before the first update", app.state(), "none")
    old = app.containers()
    expect(f"{shell}: start", app.update(), "1 running pull")
    expect(f"{shell}: result", app.ended(), "1 succeeded")
    new = app.containers()
    changed = {name for name in new if old.get(name) != new[name]}
    expect(f"{shell}: containers that the update replaced", changed, {"app-web-1", "app-debug-1"})
    expect(f"{shell}: containers that stay", new.keys(), old.keys())
    expect(f"{shell}: image", [app.inside(name, "cat /version") for name in ("web", "debug")], ["2", "2"])
    expect(f"{shell}: settings", app.inside("web", "sh -c 'echo $TAG $PASSWORD $PLACE; ls /data'"), f"blue {SECRET} {folder}\nkeep")

    server.publish(3)
    server.sh("touch /hold")
    expect(f"{shell}: start of a slow update", app.update(), "2 running pull")
    start = app.start_script()
    follow = subprocess.Popen([*server.ssh, app.tool("follow")], text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    follow.stdout.readline()
    server.sh(f"pkill -9 -f 'sshd.*{ACCOUNT}'")
    expect(f"{shell}: connection that ended", follow.wait(timeout=30), 255)
    expect(f"{shell}: state after the connection ended", app.state(), "2 running pull")
    expect(f"{shell}: second start", app.tool("read-update", run(*server.ssh, start)), "2 running pull")
    expect(f"{shell}: Down during an update", app.ask("down").strip(), "ranger-docker-locked")
    follow = subprocess.Popen([*server.ssh, app.tool("follow")], text=True, stdout=subprocess.PIPE)
    server.sh("rm /hold")
    frames = follow.communicate(timeout=60)[0].split("frame=end\n")
    expect(f"{shell}: last state while Ranger follows", app.tool("read-update", frames[-2]), "2 succeeded")
    expect(f"{shell}: image after the slow update", app.inside("web", "cat /version"), "3")

    server.publish(4)
    server.sh("touch /hold")
    app.update()
    server.sh(f"kill -9 $(sed 's/^running pull [0-9]* \\([0-9]*\\) .*/\\1/;q' /home/{ACCOUNT}/.ranger-compose-*/app.3)")
    expect(f"{shell}: update that was killed", app.state(), "3 lost pull")
    server.sh("pkill -f 'compose.*pull'; rm /hold", check=False)

    server.publish(5)
    start = app.start_script()
    server.sh("touch /hold")
    server.write("/start", start)
    server.sh(f"""for phone in 1 2 3 4 5 6; do su - {ACCOUNT} -c "PATH=$PATH; $(cat /start)" >/answer.$phone & done; wait""")
    answers = [app.tool("read-update", server.sh(f"cat /answer.{phone}")) for phone in range(1, 7)]
    expect(f"{shell}: answers to six phones", answers, ["4 running pull"] * 6)
    pulls = "ps -o args | grep '[/]docker-compose .*pull' | grep -vc help || true"
    wait_for("pull of the shared update", lambda: server.sh(pulls).strip() != "0")
    time.sleep(2)
    expect(f"{shell}: pulls that six phones started", server.sh(pulls).strip(), "1")
    server.sh("rm /hold")
    expect(f"{shell}: result of the shared update", app.ended(), "4 succeeded")

    old = app.containers()
    server.sh("touch /gone")
    app.update()
    failed = app.ended()
    expect(f"{shell}: failed pull", failed.startswith("5 failed pull ") and "not found" in failed, True)
    expect(f"{shell}: containers after a failed pull", app.containers(), old)
    server.sh("rm /gone")

    server.write(folder + "/prod.yml", f'services: {{web: {{command: not-a-command, environment: {{PASSWORD: "{SECRET}"}}}}}}')
    expect(f"{shell}: changed settings", app.answer("check").splitlines()[4:6], ["unconfirmed:", "web"])
    app.update()
    failed = app.ended()
    expect(f"{shell}: failed start", failed.startswith("6 failed up ") and "not-a-command" in failed, True)

    states = server.sh(f"cd /home/{ACCOUNT}/.ranger-compose-*; stat -c '%a %U' . *; ls -A | wc -l; cat *")
    expect(f"{shell}: private state", [line.removeprefix("2") for line in states.splitlines()[:3]], [f"700 {ACCOUNT}", f"600 {ACCOUNT}", "1"])
    expect(f"{shell}: secret in the state", SECRET in states, False)

    server.write("/srv/env/prod.env", "TAG=blue")
    script = app.tool("down")
    server.sh(f"cd {place} && docker compose -p app -f compose.yml --env-file /srv/env/prod.env up -d --scale db=2 2>&1")
    expect(f"{shell}: Down after a change", run(*server.ssh, script).strip(), "down=changed")
    server.sh("chmod 000 " + shlex.quote(folder))
    unreadable = f"{folder}/compose.yml does not exist on this server, or this SSH account cannot open its folder."
    expect(f"{shell}: files in a closed folder", app.answer("check").splitlines()[-1], "file problem: " + unreadable)
    removed = app.answer("down")
    # Before Compose 2.18, a network that `docker compose run` still uses is an error.
    expect(f"{shell}: Down", removed.split(" Docker reported: failed to remove network")[0] == NETWORK_STAYS if server.version == "20.10" else removed == "removed", True)
    expect(f"{shell}: containers after Down", [name.split("-run-")[0] for name in app.containers()], ["app-web"])
    expect(f"{shell}: volumes after Down", server.sh("docker volume ls -q --filter name=app_data").strip(), "app_data")
    server.sh(f"docker ps -aq --filter label=com.docker.compose.project=app | xargs docker rm -f; docker network prune -f; docker volume rm app_data; rm -rf /srv/* /home/{ACCOUNT}/.ranger*")


def check_full_disk(server):
    app = Project(server, "app")
    states = f"/home/{ACCOUNT}/.ranger-compose-" + server.sh("uname -n").strip()
    server.publish(1)
    server.write("/srv/app/compose.yml", f'services: {{web: {{image: "{APP}", stop_grace_period: 0s}}}}')
    server.sh("cd /srv/app && docker compose up -d --pull always 2>&1")
    server.publish(2)
    server.sh(f"mkdir -m 700 {states}; mount -t tmpfs -o size=16k,mode=700 none {states}; chown {ACCOUNT} {states}")
    fill = f"cat /dev/zero > {states}/ballast 2>/dev/null; true"
    server.sh(fill)
    expect("full disk: start", app.update(), "none")
    time.sleep(5)
    expect("full disk: image", app.inside("web", "cat /version"), "1")
    server.sh(f"rm {states}/ballast; touch /hold")
    expect("full disk: start with free space", app.update(), "1 running pull")
    server.sh(fill + "; rm /hold")
    expect("full disk: result without space", app.ended(), "1 lost pull")
    expect("full disk: image after the lost update", app.inside("web", "cat /version"), "1")
    server.sh(f"rm {states}/ballast; : > {states}/app.2")
    expect("full disk: empty state", app.state(), "2 lost up")
    expect("full disk: next update", app.update(), "3 running pull")
    expect("full disk: next result", app.ended(), "3 succeeded")
    server.sh(f"umount {states}; rm -r {states}; docker rm -f app-web-1; docker network prune -f; rm -rf /srv/app")


def check_plans(server):
    app = Project(server, "app")

    def plan(setup, **files):
        server.sh("rm -rf /srv/app; mkdir -p /srv/app; docker ps -aq --filter label=com.docker.compose.project=app | xargs -r docker rm -f")
        for name, text in files.items():
            server.write(f"/srv/app/{name}.yml", text)
        server.sh(f"cd /srv/app && {setup} 2>&1")
        return app.answer("check").split("\n", 1)

    def file(**services):
        rows = [f"  {name}: {{image: '{BASE}', command: sleep 9999, stop_grace_period: 0s{more}}}" for name, more in services.items()]
        return "\n".join(["services:", *rows])

    def is_refused(what, reason, answer):
        expect(what, answer.startswith("unavailable " + reason) or answer, True)

    mixed = "The containers of this project name different compose files, so Ranger cannot tell which files are current."
    is_refused("two separate files", mixed, plan("docker compose -f a.yml up -d && docker compose -f b.yml up -d", a=file(web=""), b=file(db=""))[0])

    scaled = plan("docker compose up -d --scale web=3 web", compose=file(web="", extra=""))
    expect("scaled service", scaled[1].split("new:\n")[1], "extra\ncan skip:\nfile problem: none")
    old = app.containers()
    app.update()
    expect("scaled service: result", app.ended(), "1 succeeded")
    new = app.containers()
    expect("scaled service: containers", (new.pop("app-extra-1", "") != "", new), (True, old))

    for number in (", scale: 3", ", deploy: {replicas: 3}"):
        plan("docker compose up -d --scale web=1", compose=file(web=number))
        old = app.containers()
        app.update()
        expect(f"fewer containers than in the file{number}", (app.ended().split(" ", 1)[1], app.containers()), ("succeeded", old))

    server.write("/srv/build/Dockerfile", f"FROM {BASE}")
    plan("docker compose up -d", compose=file(web="").replace(f"image: '{BASE}'", "build: /srv/build, image: 'localhost:5001/none:1'"))
    app.update()
    expect("service with a build", app.ended().split(" ", 1)[1], "succeeded")

    files = {"web": ", env_file: [web.env]", "db": ', environment: {TAG: "${TAG:-}"}'}
    env = plan("echo A=1 > web.env; docker compose up -d", compose=file(**files))
    expect("env file", (env[0], "db" in env[1]), ("available", False))
    more, both = "services: {web: {environment: {MORE: 1}}}", "docker compose -f compose.yml -f more.yml up -d"
    is_refused("second file for one service", mixed, plan(f"docker compose up -d; {both}", compose=file(db="", web=""), more=more)[0])
    server.sh(f"cd /srv/app && {both} --force-recreate 2>&1")
    expect("second file for each service", app.answer("check").splitlines()[:4], ["available", "files:", "/srv/app/compose.yml", "/srv/app/more.yml"])

    plan("docker compose up -d", compose=file(web=""), more=more)
    old = app.list()
    server.sh(f"cd /srv/app && {both} 2>&1")
    other = "Docker names other compose files for this project than the list in Ranger."
    is_refused("list from before another start", other, app.answer("check", old))
    plan("docker compose up -d", compose=file(web=""), more=more)
    start = app.start_script()
    server.sh(f"cd /srv/app && {both} 2>&1")
    new = app.containers()
    run(*server.ssh, start)
    expect("start from before another start", app.ended().split(" ", 1)[1], "changed")
    expect("start from before another start: containers", app.containers(), new)

    server.publish(1)
    plan("docker compose up -d", compose=file(web="").replace(BASE, APP), more=more)
    server.publish(2)
    server.sh("touch /hold")
    app.update()
    server.sh(f"cd /srv/app && {both} --pull never 2>&1")
    new = app.containers()
    server.sh("rm /hold")
    expect("other start during the pull", (app.ended().split(" ", 1)[1], app.containers()), ("changed", new))

    is_refused("second file in a closed folder", mixed, plan(
        "mkdir /srv/closed; echo 'services: {db: {environment: {MORE: 1}}}' > /srv/closed/more.yml; docker compose -f compose.yml -f /srv/closed/more.yml up -d; "
        "docker compose up -d --force-recreate --no-deps web; chmod 700 /srv/closed", compose=file(web="", db=""))[0])
    server.sh("cd /srv/app; docker compose -f compose.yml -f /srv/closed/more.yml up -d --force-recreate 2>&1")
    is_refused("each container with a file in a closed folder", "/srv/closed/more.yml does not exist on this server, or this SSH account cannot open its folder.", app.answer("check"))
    server.sh("rm -r /srv/closed")

    server.write("/fake/Dockerfile", f'FROM {BASE}\nLABEL note="a,com.docker.compose.project.config_files=/srv/fake.yml"')
    plan("docker build -q -t fake /fake && docker compose up -d", compose=file(web="").replace(BASE, "fake"))
    row, fake = json.loads(app.list().splitlines()[0]), "note=a,com.docker.compose.project.config_files=/srv/fake.yml"
    labels = row["Labels"].replace(fake, "").strip(",").replace(",,", ",")
    is_refused("image that fakes a file in a label", other, app.answer("check", json.dumps(row | {"Labels": f"{labels},{fake}"})))
    expect("image that fakes no file in a label", app.answer("check", json.dumps(row | {"Labels": f"{fake},{labels}"})).splitlines()[:3], ["available", "files:", "/srv/app/compose.yml"])

    server.publish(1)
    plan("docker compose up -d", compose=file(web="").replace(BASE, APP).replace("image:", "build: /srv/build, image:"))
    expect("service with a build and a published image", app.answer("check").split("can skip:\n")[1], "web\nfile problem: none")
    pinned = plan("docker compose up -d", compose=file(db=", pull_policy: always", web=", pull_policy: missing"))
    expect("service with a pull policy", pinned[1].split("can skip:\n")[1], "web\nfile problem: none")

    profile = plan("docker compose up -d", compose=file(web="", job=", profiles: [jobs], env_file: [/srv/none.env]"))
    expect("unused profile with a fault", profile[0], "available")
    app.update()
    expect("unused profile with a fault: result", app.ended().split(" ", 1)[1], "succeeded")
    stopped = plan("docker compose --profile jobs up -d; docker compose --profile jobs stop", compose=file(job=", profiles: [jobs]"))
    is_refused("only a stopped profile", "Each service in the compose file needs a profile.", stopped[0])

    plan("docker compose up -d job", compose=file(job="", web=", depends_on: {job: {condition: service_completed_successfully}}"))
    app.update()
    wait_for("start that waits", lambda: app.state().endswith("running up"))
    run(*server.ssh, app.tool("stop", "job"))
    expect("start that waits for a container that somebody stopped", app.ended().split(" ")[1:3], ["failed", "up"])

    twins = {name: f", container_name: model, profiles: [{name}]" for name in ("gpu", "cpu")}
    is_refused("started profile", "gpu runs, but the compose file does not start it without a profile", plan("docker compose --profile gpu up -d", compose=file(web="", **twins))[0])
    server.write("/srv/app/.env", "COMPOSE_PROFILES=gpu")
    expect("profile in the env file", app.answer("check").splitlines()[0], "available")
    app.update()
    expect("profile in the env file: result", app.ended().split(" ", 1)[1], "succeeded")
    needed = plan("docker compose --profile data up -d", compose=file(web=", depends_on: [db]", db=", profiles: [data]"))
    is_refused("service that needs one with a profile", "db runs, but" if server.version == "20.10" else "Docker Compose cannot use the files of this project. It reported: ", needed[0])
    is_refused("service that left the file", "old runs, but the compose file", plan("docker compose up -d; sed -i /old/d compose.yml", compose=file(web="", old=""))[0])

    named = file(web=", volumes: ['data:/data']") + '\nvolumes: {data: {name: "media${STAGE}"}}'
    is_refused("variable in the name of a volume", "The compose file uses STAGE, but", plan("STAGE=prod docker compose up -d", compose=named)[0])
    server.write("/srv/app/.env", "STAGE=prod")
    expect("variable in the env file", app.answer("check").splitlines()[0], "available")
    server.sh("docker rm -f app-web-1; docker volume rm mediaprod")
    passed = plan("TOKEN=x docker compose up -d", compose=file(web=", environment: [TOKEN]"))
    is_refused("variable without a warning", "The present containers use TOKEN, but", passed[0])
    never = plan("docker compose up -d", compose="x-services: {base: &base {environment: [OTHER]}}\n" + file(web=", environment: [TOKEN]"))
    expect("variable that no container has", never[0], "available")

    def is_lost(what, name, setup, compose):
        is_refused(what, f"The present containers use {name}, but", plan(setup, compose=compose)[0])

    top = "\nvolumes: {data: {name: 'media-${STAGE:-dev}'}}"
    is_lost("other volume without a warning", "media-prod", "STAGE=prod docker compose up -d", file(web=", volumes: ['data:/data']") + top)
    top = "\nnetworks: {default: {name: 'net-${STAGE:-dev}'}}"
    is_lost("other network without a warning", "net-prod", "STAGE=prod docker compose up -d", file(web="") + top)
    is_lost("other folder without a warning", "/srv/app/prod", "echo A=1 > web.env; STAGE=prod docker compose up -d", file(web=", env_file: [web.env], volumes: ['./${STAGE:-dev}:/data']"))
    top = "\nsecrets: {key: {file: './${STAGE:-dev}.txt'}}"
    is_lost("other secret without a warning", "/srv/app/prod.txt", "touch dev.txt prod.txt; STAGE=prod docker compose up -d", file(web=", secrets: [key]") + top)
    is_lost("variable of an env file", "TOKEN", "echo TOKEN > web.env; TOKEN=x docker compose up -d", file(web=", env_file: [web.env]"))
    other = ", volumes: ['/srv/app/prod:/data']"
    is_lost("folder that another service has", "/srv/app/prod", "STAGE=prod docker compose up -d", file(web=", volumes: ['./${STAGE:-dev}:/data']", db=other))
    is_lost("folder that the service has in another place", "/srv/app/prod", "STAGE=prod docker compose up -d", file(web=", volumes: ['./${STAGE:-dev}:/data', './prod:/other']"))
    server.write("/named/Dockerfile", f"FROM {BASE}\nENV FROM_IMAGE=1 TZ=UTC PUID=0\nVOLUME /cache")
    server.sh("docker build -q -t named /named")
    is_lost("variable of the image", "PUID and TZ", "PUID=1000 TZ=UTC docker compose up -d", file(web=", environment: [PUID, TZ]").replace(BASE, "named"))
    is_lost("variable of the image in an env file", "PUID", "echo PUID > web.env; PUID=1000 docker compose up -d", file(web=", env_file: [web.env]").replace(BASE, "named"))
    plan("echo TOKEN > web.env; docker compose up -d", compose=file(web=", env_file: [web.env]"))
    server.write("/srv/app/.env", "TOKEN=y")
    expect("variable of an env file with a value", app.answer("check").splitlines()[0], "available")

    every = file(web=", volumes: ['data:/data', './a b:/b', \"./it's:/i\", '/srv/link/:/l', '/var/run/docker.sock:/s', '${PWD}/../real//./x/:/dots/', './f\U0001F3AC:/film', './a$$b:/dollar'], secrets: [key], networks: [default, front]"
                     ", environment: {EMPTY: '', '1ST': 1, LINES: \"a\\nb: c\"}", reader=", volumes_from: [web]", host=", network_mode: host", alone=", network_mode: none", plain=", network_mode: bridge", usual=", network_mode: default")
    every = every.replace(BASE, "named") + "\nvolumes: {data: {name: '123'}}\nsecrets: {key: {file: ./key}}\nnetworks: {front: {}}"
    plan("mkdir -p /srv/real; ln -sfn /srv/real /srv/link; touch key; docker compose --env-file /dev/null up -d", compose=every)
    expect("project that uses everything", app.answer("check").splitlines()[0], "available")
    server.sh("docker rm -f $(docker ps -aq --filter label=com.docker.compose.project=app); docker volume prune -f; docker network prune -f; rm -r /srv/link /srv/real")

    piped = plan("docker compose -f - up -d < compose.yml", compose=file(web=""))
    is_refused("file from a pipe", "Docker has no record of the compose file of this project.", piped[0])

    for kind in ("secrets", "configs")[:1 if server.version == "20.10" else 2]:
        given = plan("TOKEN=x docker compose up -d", compose=file(web=f", {kind}: [key]") + f"\n{kind}: {{key: {{environment: TOKEN}}}}")
        is_refused(f"{kind} from a variable", "The compose file takes a secret or config from TOKEN.", given[0])

    profile = plan("docker compose --profile jobs up -d --scale job=2; docker compose --profile jobs stop job", compose=file(web="", job=", profiles: [jobs]"))
    app.update()
    expect("scaled service of a stopped profile", (profile[0], app.ended().split(" ", 1)[1]), ("available", "succeeded"))

    plan("docker compose -f compose.yml -f env=prod.yml up -d", compose=file(web=""), **{"env=prod": "services: {web: {environment: {A: 1}}}"})
    expect("path with an equals sign", app.answer("check").splitlines()[3], "/srv/app/env=prod.yml")

    plan("docker compose up -d", compose=file(web=", volumes: ['data:/data']") + "\nvolumes: {data: {}}")
    expect("Down of a project with a volume", "down=0 left=0" in app.ask("down"), True)
    expect("volume after Down", server.sh("docker volume ls -q --filter name=app_data").strip(), "app_data")
    server.sh("docker volume rm app_data")
    plan("docker compose up -d && docker run -d --name guest --network app_default --stop-timeout 0 $(docker inspect --format '{{.Image}}' app-web-1) sleep 9999", compose=file(web=""))
    expect("Down with a guest in the network", app.answer("down").split(" Docker reported: ")[0], NETWORK_STAYS)
    server.sh("docker rm -f guest; docker network rm app_default")

    plan("docker compose up -d", compose=file(web="").replace("stop_grace_period: 0s", "stop_grace_period: 9s"))
    server.sh("cd /srv/app; docker compose up -d --force-recreate >/dev/null 2>&1 &")
    wait_for("second container", lambda: len(app.containers()) == 2)
    server.sh("pkill -9 -f 'compose.*up'; sleep 10")
    expect("interrupted start: containers", len(app.containers()), 2)
    app.update()
    expect("interrupted start: result", app.ended().split(" ", 1)[1], "succeeded")
    expect("interrupted start: containers after the update", len(app.containers()), 1)

    vpn = {"vpn": "", "client": ', network_mode: "service:vpn"', "files": ", volumes_from: [vpn]", "other": ', environment: {TAG: "${TAG:-}"}'}
    joined = plan("docker compose -f compose.yml -f more.yml up -d", compose=file(**vpn), more="services: {other: {environment: {MORE: 1}}}")
    expect("services that use another one", joined, ["available", "files:\n/srv/app/compose.yml\n/srv/app/more.yml\nunconfirmed:\nclient\nfiles\n"
                                                     "new:\ncan skip:\nfile problem: none"])
    server.sh(f"docker ps -aq --filter label=com.docker.compose.project=app | xargs docker rm -f; docker network prune -f; rm -rf /srv/app /home/{ACCOUNT}/.ranger-compose-*")


def check_refusals(server):
    app = Project(server, "app")

    def answer(compose, setup="", options="", **files):
        server.sh("rm -rf /srv/app; mkdir -p /srv/app; docker ps -aq --filter label=com.docker.compose.project=app | xargs -r docker rm -f")
        for name, text in files.items():
            server.write("/srv/app/" + name.replace("_", "."), text)
        server.write("/srv/app/compose.yml", compose)
        server.sh(f"cd /srv/app && {options} docker compose up -d 2>&1")
        server.sh("cd /srv/app\n" + setup)
        return app.answer("check")

    plain = f"services: {{web: {{image: \"{BASE}\", command: sleep 9999, stop_grace_period: 0s, environment: {{TAG: \"${{TAG:-}}\"}}}}}}"
    path = "/srv/app/compose.yml"

    def expect_refusal(what, reason, *setup, shows=None, **options):
        lines = answer(plain, *setup, **options).splitlines()
        expect(f"{what}: update", lines[0].startswith("unavailable " + reason) or lines[0], True)
        expect(f"{what}: file problem", lines[1], "file problem: " + (reason if shows is None else "none"))
        expect(f"{what}: file view", app.answer("files"), shows or reason)

    is_empty = answer(plain.replace(":-", "")).splitlines()[0]
    expect("variable without a value", is_empty.startswith("unavailable The compose file uses TAG, but") or is_empty, True)
    server.write("/srv/app/.env", "TAG=")
    expect("empty variable in the env file", app.answer("check").splitlines()[0], "available")
    expect("variable of another shell", answer(plain, options="TAG=5").split("unconfirmed:\n")[1], "web\nnew:\ncan skip:\nfile problem: none")
    server.sh("head -c 300001 /dev/zero | tr '\\0' '#' >> " + path)
    expect("large file", app.answer("files"), "This file is too large to show.")
    expect_refusal("denied file", f"This SSH account has no permission to read {path}.", "chmod 600 compose.yml")
    expect_refusal("missing file", f"{path} does not exist on this server, or this SSH account cannot open its folder.", "rm compose.yml")
    expect_refusal("invalid file", "Docker Compose cannot use the files of this project. It reported: ",
                   "echo 'services: {web: {imag: x}}' > compose.yml", shows=f"{path}\nservices: {{web: {{imag: x}}}}")
    reason = answer(plain, f"echo 'services: {{web: {{image: x, environment: {{PASSWORD: \"{SECRET}${{b\"}}}}}}' > compose.yml").splitlines()[0]
    expect("invalid value", ("invalid interpolation format" in reason, SECRET in reason), (True, False))
    expect_refusal("denied env file", "Docker Compose cannot use the files of this project. It reported: ", "echo TAG=1 > .env; chmod 600 .env", shows=f"{path}\n{plain}")
    expect_refusal("home of another account", "An update keeps its state in the home directory of the SSH account", f"chown root /home/{ACCOUNT}", shows=f"{path}\n{plain}")
    server.sh(f"chown {ACCOUNT} /home/{ACCOUNT}")
    flock = server.sh("command -v flock").strip()
    answer(plain, f"mv {flock} /flock")
    app.update()
    expect("server without flock", app.ended(), "1 succeeded")
    server.sh(f"mv /flock {flock}; rm -r /home/{ACCOUNT}/.ranger-compose-*")
    plugin = server.sh("find / -name docker-compose -type f 2>/dev/null | head -n 1").strip()
    expect_refusal("no Compose plugin", "This server has no Docker Compose plugin", f"mv {plugin} /plugin", shows=f"{path}\n{plain}")
    server.sh(f"mv /plugin {plugin}; docker rm -f app-web-1; docker network prune -f; rm -rf /srv/app")


def main():
    build_tool()
    for version in VERSIONS:
        server = Server(version)
        try:
            server.start()
            print(server.sh("docker compose version").strip(), flush=True)
            check_refusals(server)
            check_plans(server)
            check_full_disk(server)
            for shell in SHELLS if version == VERSIONS[-1] else (SHELLS[0], SHELLS[-1]):
                server.sh(f"sed -i 's#^\\({ACCOUNT}:.*:\\)[^:]*$#\\1{shell}#' /etc/passwd")
                check_updates(server, shell)
        finally:
            server.close()
    if failures:
        sys.exit(1)
    print("Compose script checks passed.")


main()
