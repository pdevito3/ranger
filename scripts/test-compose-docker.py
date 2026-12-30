#!/usr/bin/env python3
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
AVAILABLE = "update problem: none\nfile problem: none"
NETWORK_STAYS = "Docker did not remove everything of the project."


def check_updates(server, shell):
    app, folder = Project(server, "app"), "/srv/it's, app"
    place = shlex.quote(folder)

    def up(options):
        server.sh(f"cd {place} && docker compose -p app {options} up -d 2>&1")

    server.publish(1)
    server.write("/srv/env/prod.env", "TAG=blue\nCOMPOSE_PROFILES=debug\nLC_ALL=de_DE.UTF-8")
    server.write(folder + "/prod.yml", f'services: {{web: {{environment: {{PASSWORD: "{SECRET}"}}}}}}')
    compose = f"""volumes: {{data: {{}}}}
services:
  web:
    {service(APP, 'environment: {TAG: "${TAG}", PLACE: "${PWD}", LOCALE: "${LC_ALL}"}', 'volumes: ["data:/data"]')}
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
    server.write("/srv/env/prod.env", "TAG=blue\nCOMPOSE_PROFILES=debug\nLC_ALL=de_DE.UTF-8\nCOMPOSE_REMOVE_ORPHANS=true")
    server.publish(2)

    expect(f"{shell}: check", app.answer("check"), AVAILABLE)
    expect(f"{shell}: state before the first update", app.state(), "none")
    old = app.containers()
    flock = server.sh("command -v flock").strip()
    server.sh(f"mv {flock} /flock")
    expect(f"{shell}: start without flock", app.update(), "1 running pull")
    expect(f"{shell}: result", app.ended(), "1 succeeded")
    server.sh(f"mv /flock {flock}")
    new = app.containers()
    changed = {name for name in new if old.get(name) != new[name]}
    expect(f"{shell}: containers that the update replaced", changed, {"app-web-1", "app-debug-1"})
    expect(f"{shell}: containers that stay", new.keys(), old.keys())
    expect(f"{shell}: image", [app.inside(name, "cat /version") for name in ("web", "debug")], ["2", "2"])
    expect(f"{shell}: settings", app.inside("web", "sh -c 'echo $TAG $PASSWORD $PLACE $LOCALE; ls /data'"), f"blue {SECRET} {folder} de_DE.UTF-8\nkeep")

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
    pulls = "ps -o args | grep '[/]docker-compose .*pull' | grep -c . || true"
    app.update()
    wait_for("pull of the update", lambda: server.sh(pulls).strip() != "0")
    time.sleep(1)
    server.sh(f"kill -9 $(sed 's/^running pull [0-9]* \\([0-9]*\\) .*/\\1/;q' /home/{ACCOUNT}/.ranger-compose-*/app.3)")
    expect(f"{shell}: update that was killed", app.state(), "3 lost pull")
    expect(f"{shell}: lock of the killed update", server.sh(f"flock -n -x /home/{ACCOUNT}/.ranger-docker-*.lock echo free", check=False).strip(), "free")
    server.sh("pkill -f 'compose.*pull'; rm /hold", check=False)

    server.publish(5)
    start = app.start_script()
    server.sh("touch /hold")
    server.write("/start", start)
    server.sh(f"""for phone in 1 2 3 4 5 6; do su - {ACCOUNT} -c "PATH=$PATH; $(cat /start)" >/answer.$phone & done; wait""")
    answers = [app.tool("read-update", server.sh(f"cat /answer.{phone}")) for phone in range(1, 7)]
    expect(f"{shell}: answers to six phones", answers, ["4 running pull"] * 6)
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
    app.update()
    failed = app.ended()
    expect(f"{shell}: failed start", failed.startswith("6 failed up ") and "not-a-command" in failed, True)

    states = server.sh(f"cd /home/{ACCOUNT}/.ranger-compose-*; stat -c '%a %U' . *; ls -A | wc -l")
    expect(f"{shell}: private state", [line.removeprefix("2") for line in states.splitlines()[:3]], [f"700 {ACCOUNT}", f"600 {ACCOUNT}", "1"])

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


def check_projects(server):
    app, both = Project(server, "app"), "docker compose -f compose.yml -f more.yml up -d"
    path, more = "/srv/app/compose.yml", "services: {web: {environment: {MORE: 1}}}"

    def file(**services):
        rows = [f"  {name}: {{image: '{BASE}', command: sleep 9999, stop_grace_period: 0s{more}}}" for name, more in services.items()]
        return "\n".join(["services:", *rows])

    def make(setup="docker compose up -d", then="", **files):
        server.sh("docker ps -aq --filter label=com.docker.compose.project=app | xargs -r docker rm -f; rm -rf /srv/app; mkdir -p /srv/app")
        for name, text in (files or {"compose": file(web="")}).items():
            server.write(f"/srv/app/{name}.yml", text)
        server.sh(f"cd /srv/app && {setup} 2>&1\n{then}")
        return app.answer("check")

    def expect_problem(what, reason, answer, shows=None):
        update, view = answer.splitlines()
        expect(f"{what}: update", update.startswith("update problem: " + reason) or update, True)
        expect(f"{what}: file problem", view.startswith("file problem: " + (reason if shows is None else "none")) or view, True)
        expect(f"{what}: file view", app.answer("files"), shows or reason)

    text = file(web="")
    plugin = server.sh("find / -name docker-compose -type f 2>/dev/null | head -n 1").strip()
    make("mkdir /srv/app/sub; echo A=1 > my.env; docker compose -p app --project-directory sub --env-file my.env -f compose.yml -f env=prod.yml up -d", **{"compose": text, "env=prod": more})
    server.write("/log", f"""#!/bin/sh
case "$*" in *metadata*|*version*) ;; *) echo "$(umask) $PWD: $*" >> /tmp/commands ;; esac
exec /plugin "$@\"""")
    server.sh(f"mv {plugin} /plugin; cp /log {plugin}; chmod 755 {plugin}")
    app.update()
    expect("commands: result", app.ended(), "1 succeeded")
    options = "compose --project-name app --project-directory /srv/app/sub --env-file /srv/app/my.env --file /srv/app/compose.yml --file /srv/app/env=prod.yml"
    expect("commands", server.sh("cat /tmp/commands").splitlines(), [f"0022 /srv/app/sub: {options} {command}" for command in ("pull", "up --detach")])
    server.sh(f"mv /plugin {plugin}; rm /tmp/commands")

    mixed = "The containers of this project name different compose files or env files, so Ranger cannot tell which ones are current."
    for what, setup in (("second file for one service", f"docker compose up -d; {both}"), ("separate files", "docker compose up -d web; docker compose -f more.yml up -d db"),
                        ("env file for one service", "docker compose up -d db; touch my.env; docker compose --env-file my.env up -d web")):
        answer = make(setup, compose=file(db="", web=""), more=file(web=", environment: {MORE: 1}", db=""))
        expect(what, answer.startswith("update problem: " + mixed) or answer, True)
    server.sh(f"cd /srv/app && {both} --force-recreate 2>&1")
    expect("second file for each service", app.answer("check"), AVAILABLE)

    make(compose=text, more=more)
    start = app.start_script()
    server.sh(f"cd /srv/app && {both} 2>&1")
    new, state = app.containers(), app.state()
    expect("start from before another start", run(*server.ssh, start).strip(), "containers=changed")
    expect("start from before another start: nothing changed", (app.containers(), app.state()), (new, state))
    make()
    rows = app.list().replace("project.config_files=/srv/app/compose.yml", "project.config_files=/srv/fake.yml")
    server.write("/srv/fake.yml", text)
    start = app.tool("update", app.ask("check"), rows)
    expect("faked file", run(*server.ssh, start).strip(), "containers=changed")

    make("docker compose up -d job", compose=file(job="", web=", depends_on: {job: {condition: service_completed_successfully}}"))
    app.update()
    wait_for("start that waits", lambda: app.state().endswith("running up"))
    run(*server.ssh, app.tool("stop", "job"))
    expect("start that waits for a container that somebody stopped", app.ended().split(" ")[1:3], ["failed", "up"])

    for broken, reason in (("services: {web: {imag: x}}", "imag"), (f'services: {{web: {{image: x, environment: {{PASSWORD: "{SECRET}${{b"}}}}}}', "invalid interpolation format")):
        make(then=f"cat > /srv/app/compose.yml <<'END'\n{broken}\nEND")
        app.update()
        failed = app.ended()
        expect(f"file with a fault: {reason}", ("failed pull " in failed and reason in failed or failed, SECRET in failed), (True, False))

    make("docker compose -f - up -d < compose.yml")
    expect("file from a pipe", app.answer("check").splitlines()[0], "update problem: Docker has no record of the compose file of this project.")
    portainer = "Portainer probably manages this project."
    server.write("/data/compose/7/docker-compose.yml", text)
    make("docker compose -p app -f /data/compose/7/docker-compose.yml up -d")
    expect("Portainer with a file on the server", app.answer("check"), f"update problem: {portainer} Update the stack in Portainer.\nfile problem: none")
    server.sh("rm -r /data/compose")
    expect("Portainer: both", [line.split(": ")[1].startswith(portainer) for line in app.answer("check").splitlines()], [True, True])

    missing = f"{path} does not exist on this server, or this SSH account cannot open its folder."
    expect_problem("denied file", f"This SSH account has no permission to read {path}.", make(then="chmod 600 /srv/app/compose.yml"))
    expect_problem("missing file", missing, make(then="rm /srv/app/compose.yml"))
    expect_problem("closed folder", missing, make(then="chmod 700 /srv/app"))
    shown = f"{path}\n{text}"
    expect_problem("denied env file", "This SSH account has no permission to read /srv/app/.env.", make("echo TAG=1 > .env; docker compose --env-file .env up -d; chmod 600 .env"), shown)
    expect_problem("closed project directory", "This SSH account cannot open /srv/app/sub.",
                   make("mkdir sub; docker compose -p app --project-directory sub -f compose.yml up -d; chmod 700 sub"), shown)
    expect_problem("home of another account", "An update keeps its state in the home directory of the SSH account", make(then=f"chown root /home/{ACCOUNT}"), shown)
    server.sh(f"chown {ACCOUNT} /home/{ACCOUNT}")
    expect_problem("no Compose plugin", "This server has no Docker Compose plugin", make(then=f"mv {plugin} /plugin"), shown)
    server.sh(f"mv /plugin {plugin}")
    make(then="head -c 300001 /dev/zero | tr '\\0' '#' >> /srv/app/compose.yml")
    expect("large file", app.answer("files"), "This file is too large to show.")

    make()
    server.publish(1)
    server.write("/srv/app/compose.yml", text.replace(BASE, APP))
    server.write("/start", app.start_script())
    server.sh(f'su - {ACCOUNT} -c "PATH=$PATH; $(cat /start)" | true')
    wait_for("update whose connection ended during the start", lambda: app.state().endswith("succeeded"))
    expect("connection that ended during the start: image", app.inside("web", "cat /version"), "1")

    make(compose=file(web=", volumes: ['data:/data']") + "\nvolumes: {data: {}}")
    expect("Down of a project with a volume", "down=0 left=0" in app.ask("down"), True)
    expect("volume after Down", server.sh("docker volume ls -q --filter name=app_data").strip(), "app_data")
    make("docker compose up -d && docker run -d --name guest --network app_default --stop-timeout 0 $(docker inspect --format '{{.Image}}' app-web-1) sleep 9999")
    expect("Down with a guest in the network", app.answer("down").split(" Docker reported: ")[0], NETWORK_STAYS)
    server.sh(f"docker rm -f guest; docker network prune -f; docker volume rm app_data; rm -rf /srv/* /home/{ACCOUNT}/.ranger-compose-*")


def main():
    build_tool()
    for version in VERSIONS:
        server = Server(version)
        try:
            server.start()
            print(server.sh("docker compose version").strip(), flush=True)
            check_projects(server)
            check_full_disk(server)
            for shell in SHELLS if version == VERSIONS[-1] else (SHELLS[0], SHELLS[-1]):
                server.sh(f"sed -i 's#^\\({ACCOUNT}:.*:\\)[^:]*$#\\1{shell}#' /etc/passwd")
                if shell.endswith("dash"):
                    server.sh(f"ln -sf {shell} /bin/sh")
                check_updates(server, shell)
        finally:
            server.close()
    if failures:
        sys.exit(1)
    print("Compose script checks passed.")


main()
