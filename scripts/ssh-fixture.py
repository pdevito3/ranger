# /// script
# requires-python = ">=3.10"
# dependencies = ["asyncssh==2.25.0"]
# ///
"""Loopback SSH server for the simulator. Returns synthetic Linux readings."""

import asyncio
import json
from pathlib import Path
import sys
import time

import asyncssh


class SimulatorServer(asyncssh.SSHServer):
    def password_auth_supported(self):
        return True

    def validate_password(self, username, password):
        return username == "ranger" and password == "simulator-only"


async def handle(process):
    if process.command is None:
        directory = "/fixture/home"
        process.stdout.write("Fixture shell ready\n")
        async for line in process.stdin:
            command = line.strip()
            if command == "pwd":
                process.stdout.write(directory + "\n")
            elif command == "cd reports":
                directory += "/reports"
            elif command == "exit":
                break
        process.exit(0)
        return
    if "# ranger-sample-v1" not in (process.command or ""):
        process.exit(1)
        return
    process.stdout.write(
        f"timestamp={int(time.time())}\ntemperature=48.5\nmemory=24\ndisk=31\nload=0.5\ndocker=ok\n"
    )
    process.stdout.write(json.dumps({
        "ID": "c" * 64, "Names": "fixture-api", "Image": "fixture:1",
        "State": "running", "Status": "Up 10 minutes (unhealthy)", "HealthStatus": "unhealthy",
    }) + "\n")
    process.exit(0)


async def main():
    key = asyncssh.generate_private_key("ssh-ed25519")
    root = Path(sys.argv[1]).parent / "sftp"
    root.mkdir()
    (root / "device-notes.txt").write_text("fixture notes")
    (root / "reports").mkdir()
    async with await asyncssh.create_server(
        SimulatorServer, "127.0.0.1", 18766, server_host_keys=[key], process_factory=handle,
        sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=str(root))
    ):
        Path(sys.argv[1]).write_text(key.get_fingerprint("sha256"))
        await asyncio.Event().wait()


if __name__ == "__main__":
    asyncio.run(main())
