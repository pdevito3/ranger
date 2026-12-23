# Ranger host monitor

Install one monitor on each Linux host. Each monitor collects its own readings while your phone is asleep. It keeps the last 24 hours in SQLite. Email can report changes in temperature, disk capacity, sensor availability, and peer reachability independently of the app.

## Install

Use a systemd Linux host with Python 3.9 or later, HTTPS enabled on your tailnet, and Tailscale connected. From this directory, run:

```sh
sudo install -d /opt/ranger
sudo install -m 0644 ranger_monitor.py /opt/ranger/
sudo install -m 0644 ranger-monitor.service /etc/systemd/system/
sudo sh -c 'umask 077; test -e /etc/ranger-monitor.env || python3 -c "import secrets; print(\"RANGER_TOKEN=\" + secrets.token_urlsafe(32))" > /etc/ranger-monitor.env'
sudo systemctl daemon-reload
sudo systemctl enable --now ranger-monitor
sudo systemctl status ranger-monitor
tailscale serve status
```

Choose an unused tailnet HTTPS port. For example, if 8443 is free, run:

```sh
sudo tailscale serve --bg --https=8443 http://127.0.0.1:8765
tailscale serve status
```

In Ranger, add the HTTPS origin printed by Serve, including its port, and the token from `sudoedit /etc/ranger-monitor.env`. Repeat on the second host with its own token. Allow your iPhone to reach the chosen port in your tailnet access rules. The collector binds only to loopback. [Tailscale Serve command reference](https://tailscale.com/docs/reference/tailscale-cli/serve)

## Configure readings and notifications

Edit `/etc/ranger-monitor.env` and run `sudo systemctl restart ranger-monitor` after changes.

| Variable | Default | Meaning |
| --- | --- | --- |
| RANGER_INTERVAL | 60 | Seconds between samples (1 to 3600) |
| RANGER_TEMP_C | 80 | High temperature in degrees Celsius |
| RANGER_HOT_SECONDS | 300 | Continuous seconds at or above the threshold |
| RANGER_DISK_PATH | / | Path on the filesystem to measure, such as the data volume of a NAS |
| RANGER_DISK_PERCENT | 90 | Disk fullness threshold, excluding reserved capacity |
| RANGER_SENSOR | automatic | Absolute path to a sysfs temperature reading in millidegrees Celsius |
| RANGER_PORT | 8765 | Local listening port |
| RANGER_DB | ranger.sqlite3 | SQLite path, relative to /var/lib/ranger-monitor under systemd |

Automatic detection uses the hottest recognized CPU hardware monitor or CPU/SoC thermal zone. To monitor an enclosure or motherboard sensor, set an explicit sensor path. Missing temperature readings produce a sensor alert. A missing or cool reading, or a gap longer than twice the sample interval, restarts the high-temperature timer. A brief service restart preserves an ongoing streak. Memory is the percentage of total RAM in use, without free memory, buffers, the file cache and reclaimable kernel memory. Load is the one-minute system load average. Disk monitoring measures capacity. SMART diagnostics require separate tooling.

For email delivery, add your provider's submission settings. The sender requires STARTTLS and validates the certificate. Configure your iPhone mail notifications for the recipient inbox.

```ini
RANGER_SMTP_HOST=smtp.example.com
RANGER_SMTP_PORT=587
RANGER_SMTP_FROM=ranger@example.com
RANGER_SMTP_TO=operator@example.com
RANGER_SMTP_USER=ranger@example.com
RANGER_SMTP_PASSWORD=your-provider-app-password
```

The service queues one message when the set of alerts changes, including when the final alert clears. Delivery failures stay in SQLite for retry. Inspect service logs with `journalctl -u ranger-monitor`.

For outage alerts, configure each host to watch the other. Set these values to the peer's origin and token, allow access between the two hosts on the Serve port, and configure SMTP on both.

```ini
RANGER_PEER_URL=https://other-host.example.ts.net:8443
RANGER_PEER_TOKEN=token-from-the-other-host
RANGER_PEER_FAILURES=3
```

Each sample checks the peer's authenticated health endpoint. After three consecutive failed checks, the observing host raises an alert. A successful check clears it. Stale samples, rejected credentials and an unreachable service all fail the check. Either host can send mail about its peer while it retains connectivity to the mail provider. A shared power or internet outage requires an observer outside that failure domain for immediate reporting.

## Docker inventory and actions

Ranger lists all containers when the service can run `docker ps -a`. Inventory failures leave host metrics available. A fresh install uses an unprivileged dynamic user. If you choose to grant it access to a group-owned Docker socket, use `sudo systemctl edit ranger-monitor` and add:

```ini
[Service]
SupplementaryGroups=docker
```

Granting the Docker group gives the service root-equivalent access to the host. The API allows only inventory by default. Restart the service after editing its unit. To enable container controls, set `RANGER_CONTROL=1` in its environment file and restart again. Every holder of that host's bearer token can then start, stop, or restart any listed container. [Docker post-installation guidance](https://docs.docker.com/engine/install/linux-postinstall/)

## API and tests

All endpoints require `Authorization: Bearer <host-token>`. `GET /v1/status` returns the latest sample, history in ascending time order, active alert strings, Docker inventory, an optional inventory error, and whether controls are enabled. The status response also supplies a widget credential scoped to `GET /v1/summary`. The summary contains the time, temperature, memory usage, disk usage and load of the latest sample, and the number of active alerts. Rotating the host token rotates the widget credential. Open Ranger after rotation to update the widget. Sample timestamps are Unix seconds. Missing metrics are JSON null. `GET /v1/health` reports whether local sampling is fresh. `POST /v1/containers/{full-id}/{start|stop|restart}` accepts the 64-character ID from inventory and returns `{"ok":true}` after Docker confirms the command.

Run `python3 -m unittest discover -s Monitor -v` from the repository root. The tests use temporary databases, a disposable Docker CLI, and a real HTTP server on an ephemeral loopback port.
