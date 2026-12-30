#!/usr/bin/env python3
import atexit
import os
from pathlib import Path
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

SOURCE, REGISTRY, BASE, APP = "alpine:3.20", "registry:2", "localhost:5001/base:1", "localhost:5001/app:1"
ACCOUNT, PASSWORD = "compose", "simulator-only"
RELAY = """
import http.server, os, time, urllib.error, urllib.request
class Relay(http.server.BaseHTTPRequestHandler):
    default_request_version = "HTTP/1.0"  # Docker tries TLS first, and goes on without it only after an answer with a status line.
    def do_GET(self):
        request = urllib.request.Request("http://localhost:5000" + self.path, method=self.command)
        for name in ("Accept", "Range"):
            if name in self.headers: request.add_header(name, ", ".join(self.headers.get_all(name)))
        try:
            if os.path.exists("/gone") and "/manifests/" in self.path: request.full_url += "-gone"
            answer = urllib.request.urlopen(request)
        except urllib.error.HTTPError as error:
            answer = error
        self.send_response(answer.status)
        for name in ("Content-Type", "Content-Length", "Docker-Content-Digest", "Content-Range"):
            if name in answer.headers: self.send_header(name, answer.headers[name])
        self.end_headers()
        if os.path.exists("/delay") and "/blobs/" in self.path: time.sleep(float(open("/delay").read()))
        while os.path.exists("/hold") and "/blobs/" in self.path: time.sleep(0.1)
        if self.command == "GET": self.wfile.write(answer.read())
    do_HEAD = do_GET
http.server.ThreadingHTTPServer(("127.0.0.1", 5001), Relay).serve_forever()
"""
work = Path(tempfile.mkdtemp())
atexit.register(shutil.rmtree, work, ignore_errors=True)
for name in (signal.SIGTERM, signal.SIGHUP):
    signal.signal(name, lambda *_: sys.exit(1))


def run(*command, check=True, text=None, cwd=None):
    done = subprocess.run(command, input=text, text=True, capture_output=True, timeout=300, cwd=cwd)
    if check and done.returncode:
        raise SystemExit(f"{command} failed: {done.stdout}{done.stderr}")
    return done.stdout


def wait_for(what, condition, seconds=60):
    deadline = time.monotonic() + seconds
    while not (result := condition()):
        if time.monotonic() > deadline:
            raise SystemExit(f"No result in {seconds} seconds: {what}")
        time.sleep(0.3)
    return result


class Server:
    def __init__(self, version):
        self.name, self.version = f"ranger-compose-test-{version}-{os.getpid()}", version

    def start(self):
        run("docker", "run", "-d", "--privileged", "--name", self.name, "-e", "DOCKER_TLS_CERTDIR=", "-p", "127.0.0.1::22", f"docker:{self.version}-dind")
        try:
            # A `docker exec` this early can end the start script of Docker 20.10 and 24, so the wait reads the log.
            wait_for("Docker daemon", lambda: "API listen on /var/run/docker.sock" in self.log())
        except SystemExit:
            print(self.log())
            raise
        for image in (SOURCE, REGISTRY):
            if not run("docker", "image", "ls", "-q", image):
                run("docker", "pull", "-q", image)
            archive = work / "image.tar"
            run("docker", "save", "-o", str(archive), image)
            run("docker", "cp", str(archive), f"{self.name}:/image.tar")
            self.sh("docker load -i /image.tar")
        key = work / "key"
        if not key.exists():
            run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key))
        self.sh(f"""
            apk del -q openssh-client 2>/dev/null
            apk add -q openssh bash dash zsh mksh python3 || exit 1
            ssh-keygen -A >/dev/null
            adduser -D {ACCOUNT}; echo {ACCOUNT}:{PASSWORD} | chpasswd 2>/dev/null; addgroup docker 2>/dev/null; addgroup {ACCOUNT} docker
            chgrp docker /var/run/docker.sock
            mkdir -p /home/{ACCOUNT}/.ssh; echo '{key.with_suffix(".pub").read_text().strip()}' > /home/{ACCOUNT}/.ssh/authorized_keys
            chown -R {ACCOUNT} /home/{ACCOUNT}; chmod 700 /home/{ACCOUNT}/.ssh
            echo 'SetEnv COMPOSE_REMOVE_ORPHANS=true COMPOSE_FILE=/other.yml' >> /etc/ssh/sshd_config
            /usr/sbin/sshd
            docker run -d --name registry --network host {REGISTRY} >/dev/null""")
        self.write("/relay.py", RELAY)
        run("docker", "exec", "-d", self.name, "python3", "/relay.py")
        copy = BASE.replace("5001", "5000")
        wait_for("registry", lambda: self.sh(f"docker tag {SOURCE} {copy} && docker push -q {copy} && docker pull -q {BASE}", check=False))
        port = run("docker", "port", self.name, "22").strip().rsplit(":", 1)[1]
        self.ssh = ["ssh", "-i", str(key), "-p", port, "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                    "-o", "LogLevel=ERROR", f"{ACCOUNT}@127.0.0.1"]
        wait_for("SSH server", lambda: run(*self.ssh, "echo ok", check=False))

    def log(self):
        return subprocess.run(["docker", "logs", self.name], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout

    def sh(self, script, check=True):
        return run("docker", "exec", "-i", self.name, "sh", check=check, text=script)

    def close(self):
        run("docker", "rm", "-fv", self.name)

    def write(self, path, text):
        self.sh(f"mkdir -p {shlex.quote(str(Path(path).parent))} && cat > {shlex.quote(path)} <<'END'\n{text}\nEND")

    def publish(self, version):
        self.write("/build/Dockerfile", f"FROM {BASE}\nLABEL version={version}\nRUN echo {version} > /version && echo {time.time()} > /time\nCMD [\"sleep\", \"9999\"]")
        image = APP.replace("5001", "5000")
        self.sh(f"docker build -q -t {image} /build && docker push -q {image} && docker rmi {image} && docker builder prune -af")


def service(image=APP, *lines):
    return "\n    ".join([f"image: {image}", "stop_grace_period: 0s", *lines])


def hold_projects(server, port_file):
    server.publish(1)
    server.sh(f"docker pull -q {APP} && docker tag {APP} localhost:5001/gone:1")
    web = service(APP, "environment:", '  TITLE: "Pictures of the family, sorted by year, with every album that somebody shared"', "  PASSWORD: fixture-secret")
    server.write("/srv/media/compose.yml", f"services:\n  web:\n    {web}\n  db:\n    {service(BASE, 'command: sleep 9999')}")
    server.write("/srv/broken/compose.yml", f"services:\n  web:\n    {service('localhost:5001/gone:1')}")
    server.write("/srv/mixed/compose.yml", f"services:\n  web:\n    {service(BASE, 'command: sleep 9999')}\n  db:\n    {service(BASE, 'command: sleep 9999')}")
    server.write("/srv/mixed/override.yml", "services: {db: {environment: {SIZE: 1}}}")
    server.write("/data/compose/7/docker-compose.yml", f"services:\n  web:\n    {service(BASE, 'command: sleep 9999')}")
    for folder in ("/srv/media", "/srv/broken", "/srv/mixed"):
        server.sh(f"cd {folder} && docker compose up -d 2>&1")
    server.sh("""cd /srv/mixed && docker compose -f compose.yml -f override.yml up -d 2>&1
        cd /srv/media && docker compose run web true 2>&1
        cd /data/compose/7 && docker compose -p portainer up -d 2>&1 && rm -r /data/compose""")
    server.publish(2)
    server.sh("echo 45 > /delay")
    port_file.write_text(server.ssh[server.ssh.index("-p") + 1])
    signal.pause()


if __name__ == "__main__":
    held = Server("29")
    try:
        held.start()
        hold_projects(held, Path(sys.argv[1]))
    finally:
        held.close()
