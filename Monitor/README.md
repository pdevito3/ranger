# Ranger host monitor

Install one monitor on each Linux host. Each monitor collects its own readings while your phone is asleep. It keeps the samples of the last 24 hours in SQLite, and Ranger adds them to its history. For the last 7 days, it keeps what the server and each container used, in steps of 5 minutes. It also watches the Docker containers of the host. Email or a push to your iPhone can report problems with containers, temperature, disk capacity and a peer host independently of the app.

For alerts on your iPhone, run the monitor as a container. See [Send alerts to your iPhone](#send-alerts-to-your-iphone). For the HTTP API or email, use the systemd service that follows.

## Install

Use a systemd Linux host with Python 3.9 or later, HTTPS enabled on your tailnet, and Tailscale connected. From this directory, run:

```sh
sudo install -d /opt/ranger
sudo install -m 0644 ranger_monitor.py alerts.py docker_api.py timeline.py /opt/ranger/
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

To update an older version, run the two `install -m 0644` commands again, then `sudo systemctl daemon-reload` and `sudo systemctl restart ranger-monitor`. The monitor keeps the readings of an older database. It deletes mail that the older version did not send yet, and sends the present problems again. If `DOCKER_HOST` has a different form than `unix:///path` or `tcp://host:port`, the monitor does not start.

In Ranger, add the HTTPS origin printed by Serve, including its port, and the token from `sudoedit /etc/ranger-monitor.env`. Repeat on the second host with its own token. Allow your iPhone to reach the chosen port in your tailnet access rules. The collector binds only to loopback. [Tailscale Serve command reference](https://tailscale.com/docs/reference/tailscale-cli/serve)

## Alerts

The monitor sends news about these problems:

| Problem | Text |
| --- | --- |
| A container that ran before ends with an error code, and nobody stopped it | `web stopped with exit code 1` |
| A container has 3 crashes in 10 minutes | `web restarts again and again` |
| The health check of a container fails | `web is unhealthy` |
| A container ran before a restart of the host, or before a restart or crash of Docker, and is off after it | `web did not start again` |
| The temperature stays high for RANGER_HOT_SECONDS | `Temperature at or above 80°C for 300 seconds` |
| The disk is almost full | `Disk usage at or above 90%` |
| The other server is off, has no network, or its monitor stopped or takes no samples | `nas.example does not answer` |

These cases give no alert:

- You stop, restart, kill, remove or recreate a container with any Docker tool. Two exceptions give an alert: `docker kill` with a signal other than KILL, TERM or INT, if the container ends, and a container that needs more than a minute to end after `docker kill`.
- A container ends with exit code 0. The monitor cannot see if it was a job or a service.
- A container was already off when the monitor started for the first time.
- A container that Docker created but cannot start, for example because its port is not free.
- One crash, if the restart policy starts the container again.
- A container of `docker compose run`, or one that ends with an error before a sample sees it running.

An alert opens when two samples in a row show the problem. One news item has all open problems, also one that went away a short time ago and can come back. So the news can list a problem for some minutes after its end. "All is OK again" follows when no problem is left and the last one stayed away for 5 minutes. This time doubles each time that the same problem comes back, up to 1 hour. After a day without the problem, it is 5 minutes again. If a reading is missing or Docker does not answer, its alerts stay as they are.

A stop in the last minute before a shutdown of Docker looks like a part of that shutdown. If the container is still off after the restart, the monitor reports it. Docker remembers only its last 256 events. If you stop a container while the monitor is off or cannot connect to Docker, the monitor can report that stop later.

On a host with systemd, each request of the monitor starts Docker again after `systemctl stop docker`. To keep Docker off, run `sudo systemctl stop docker.socket docker`.

The log shows each news item. To see it, run `journalctl -u ranger-monitor`. The HTTP API lists the alerts for temperature, disk and peer, and the state of each container. It does not list container problems as alerts.

## Configure readings and notifications

Edit `/etc/ranger-monitor.env` and run `sudo systemctl restart ranger-monitor` after changes.

| Variable | Default | Meaning |
| --- | --- | --- |
| RANGER_TOKEN | none | Token for the HTTP API, 32 or more URL-safe characters. If it is empty, the monitor does not open the port of the API. |
| RANGER_INTERVAL | 60 | Seconds between samples (1 to 3600) |
| RANGER_TEMP_C | 80 | High temperature in degrees Celsius |
| RANGER_HOT_SECONDS | 300 | Continuous seconds at or above the threshold |
| RANGER_DISK_PATH | / | Path on the filesystem to measure, such as the data volume of a NAS |
| RANGER_DISK_PERCENT | 90 | Disk fullness threshold, excluding reserved capacity |
| RANGER_SENSOR | automatic | Absolute path to a sysfs temperature reading in millidegrees Celsius |
| RANGER_HOST_SYS | /sys | Folder with the `/sys` of the host. A container needs it for network and disk throughput. |
| DOCKER_HOST | unix:///var/run/docker.sock | Docker Engine API, as `unix:///path` or `tcp://host:port` without TLS |
| RANGER_APNS_KEY | none | Text of the `.p8` key for APNs. Only the container image can use it. |
| RANGER_APNS_KEY_ID | none | ID of that key, 10 characters |
| RANGER_PORT | 8765 | Local listening port |
| RANGER_HEALTH_PORT | none | Port on all addresses that answers only `GET /v1/health`, without a token |
| RANGER_PEER_URL | none | Address of the other monitor: `https://` with a token, or `http://` without one |
| RANGER_PEER_TOKEN | none | Token of the other monitor. Only for `https://`, because `http://` would show it to the network. |
| RANGER_PEER_FAILURES | 3 | Failed checks in a row before the alert. The monitor makes one check for each sample. |
| RANGER_DB | ranger.sqlite3 | SQLite path, relative to /var/lib/ranger-monitor under systemd and `/data/ranger.sqlite3` in the image. The timeline is in a second file next to it, `ranger-timeline.sqlite3`, so that a problem with it stops no alert. |

Automatic detection uses the hottest recognized CPU hardware monitor or CPU/SoC thermal zone. To monitor an enclosure or motherboard sensor, set an explicit sensor path. The API reports a missing temperature or disk reading as an alert. No mail reports it. A missing or cool reading, or a gap longer than twice the sample interval, restarts the high-temperature timer. A brief service restart preserves an ongoing streak. Memory is the percentage of total RAM in use, without free memory, buffers, the file cache and reclaimable kernel memory. Load is the one-minute system load average. CPU usage and network and disk throughput are averages since the sample before. The first sample after a start has none of them. Only interfaces and disks with a `device` entry in `/sys` count, because virtual ones have none. A container has its own network, so without `RANGER_HOST_SYS` it reports no throughput. Without a network interface that counts, there is no disk throughput either, because a guest of LXC shows the disks of another machine. Disk monitoring measures capacity. SMART diagnostics require separate tooling.

For email delivery, add your provider's submission settings. The sender requires STARTTLS and validates the certificate. Configure your iPhone mail notifications for the recipient inbox.

```ini
RANGER_SMTP_HOST=smtp.example.com
RANGER_SMTP_PORT=587
RANGER_SMTP_FROM=ranger@example.com
RANGER_SMTP_TO=operator@example.com
RANGER_SMTP_USER=ranger@example.com
RANGER_SMTP_PASSWORD=your-provider-app-password
```

The service sends one message for each news item. If the mail server does not answer, the service tries again each 15 seconds. It then sends only the latest news, not the older messages. If a problem starts and ends while the mail server is off, you get no message.

For outage alerts, configure each host to watch the other. For the container image, see [Watch another server](#watch-another-server). For the systemd service, set these values to the peer's origin and token, allow access between the two hosts on the Serve port, and configure SMTP on both.

```ini
RANGER_PEER_URL=https://other-host.example.ts.net:8443
RANGER_PEER_TOKEN=token-from-the-other-host
RANGER_PEER_FAILURES=3
```

Each sample checks the peer's authenticated health endpoint. After three consecutive failed checks, the observing host reports that the peer does not answer. A successful check ends that. Stale samples, rejected credentials and an unreachable service all fail the check. Either host can send mail about its peer while it retains connectivity to the mail provider. A shared power or internet outage requires an observer outside that failure domain for immediate reporting.

## Send alerts to your iPhone

The container image sends a push through the Apple Push Notification service (APNs). It opens no port, unless you set `RANGER_HEALTH_PORT`. Ranger registers your iPhone over SSH, with `docker exec` in this container. The SSH account needs access to Docker.

1. In your Apple developer account, create a key for APNs. Allow the environment and the bundle ID of your build of Ranger. Download the `.p8` file.
2. Add these services to a compose file on the server. Replace `<owner>` with the GitHub account whose **Monitor image** workflow published the image. The image is for amd64 servers. Use an empty folder on the disk that you want to measure in place of `/srv/ranger-disk`.

```yaml
services:
  ranger:
    image: ghcr.io/<owner>/ranger-monitor:latest
    container_name: ranger
    init: true
    read_only: true
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    labels:
      ranger.sender: "1"
    environment:
      - DOCKER_HOST=tcp://ranger-docker:2375
      - RANGER_INTERVAL=30
      - RANGER_DISK_PATH=/disk
      - RANGER_HOST_SYS=/host/sys
      - RANGER_APNS_KEY=${RANGER_APNS_KEY:-}
      - RANGER_APNS_KEY_ID=${RANGER_APNS_KEY_ID:-}
    volumes:
      - ranger-data:/data
      - /srv/ranger-disk:/disk:ro
      - /sys/class/net:/host/sys/class/net:ro
      - /sys/block:/host/sys/block:ro
      - /sys/devices:/host/sys/devices:ro
    networks:
      - default
      - ranger-docker
    mem_limit: 96m
    pids_limit: 32
    restart: always

  # Gives ranger the container list, the events, and the CPU and memory of a container, and nothing else. A read-only socket does not limit that.
  ranger-docker:
    image: wollomatic/socket-proxy:1.14.0@sha256:fead157c4de4092461267092be49c993c2e6dd296a54c89ed04b8c870016b045
    container_name: ranger-docker
    command:
      - -listenip=0.0.0.0
      - -allowfrom=ranger
      - -allowGET=(/containers/(json|[0-9a-f]{64}/stats)|/events)
    user: "0:0"
    read_only: true
    cap_drop:
      - ALL
    security_opt:
      - no-new-privileges:true
    volumes:
      - /var/run/docker.sock:/var/run/docker.sock:ro
    networks:
      - ranger-docker
    mem_limit: 32m
    restart: always

networks:
  ranger-docker:
    internal: true

volumes:
  ranger-data: {}
```

3. Set two variables for the compose file, in a `.env` file next to it or in the web form of your Docker tool:
   - `RANGER_APNS_KEY`: the text of the `.p8` file. In a `.env` file, put the text between double quotes. The key also works if a web form replaces its line ends with spaces, or removes them. If a form reads one variable from each line, such as the advanced mode of Portainer, first put the key on one line.
   - `RANGER_APNS_KEY_ID`: the 10 characters of the key ID.

   People with access to Docker on this server can read the key with `docker inspect`. They can also see the device token in the events of Docker for a short time.
4. Start the services. They use `restart: always`, because Docker does not start an `unless-stopped` container again after a crash of Docker itself. When Ranger registers your iPhone, a test alert arrives.

Apple and other people who can see the push read only "One of your servers has news." The monitor encrypts the problems with a key that only your iPhone can use. A push shows at most 20 problems.

The monitor sends each iPhone only the latest news:

| Answer of Apple | What the monitor does |
| --- | --- |
| 200 | It sends nothing more until the next news. |
| 410, `BadDeviceToken` or `DeviceTokenNotForTopic` | It deletes the registration. Ranger can register the iPhone again. |
| Any other answer, or a late one | It logs the reason and tries again after 15 minutes. |
| No connection | It tries again at each sample. |

The app runs `python /app/ranger_monitor.py register <base64 of JSON>` and `python /app/ranger_monitor.py unregister <base64 of JSON>`. The answer of `register` tells if the monitor can read the containers, the temperature and the disk. It also has the answer of Apple to the test push. The field `apple` is null if an earlier push already reached the iPhone, because then no test push goes out. Add each server only once in Ranger, because a new entry for the same iPhone replaces the old one.

### Send stored samples to Ranger

Ranger reads the stored samples with `python /app/ranger_monitor.py history <base64 of JSON>`. This also works on an iPhone that is not registered. The request `{"after": 1798000000}` has a time of the server in Unix seconds. The answer is one line:

```json
{"now":1798000100.5,"readings":[{"timestamp":1798000070.1,"temperature":45.5,"memoryPercent":64.2,"diskPercent":17.2,"load":0.52,"cpuPercent":3.5,"network":{"down":2000,"up":100},"diskIO":{"down":1024,"up":51200}}]}
```

`now` is the time of the server. `readings` has the last sample of each minute after the given time, for at most 24 hours, with the oldest sample first. If the given time is in the future, for example after a correction of the server clock, the answer has all samples. Throughput is in bytes per second. The answer leaves out a value that the monitor could not read. Without `RANGER_DISK_PATH` it also leaves out the disk usage, because that value is about the container. The answer for 24 hours is about 300 KB, and Ranger accepts at most 512 KB.

If `RANGER_INTERVAL` is more than 60, the history in Ranger can have gaps.

### Send the timeline of the server and its containers

The timeline shows what used the server in the last 7 days. The app reads it with `python /app/ranger_monitor.py timeline <base64 of JSON>`. The request `{"seconds": 86400, "step": 300}` asks for the last 24 hours in steps of 5 minutes. The request `{"seconds": 604800, "step": 1800}` asks for 7 days in steps of 30 minutes. `step` is a multiple of 300, and an answer has at most 400 steps. The answer is one line:

```json
{"now":1798000100.5,"step":300,"times":[1797999300,1797999600],"server":{"cpuPercent":{"average":[12.5,31],"peak":[20.1,88]}},"containers":[{"name":"web","cpu":{"average":[null,150],"peak":[null,380]},"memory":{"average":[null,512],"peak":[null,530]}}],"problem":null}
```

- `times` has the start of each step, on the clock of the server. A step without a sample is not in the list. Each other list has one value for each step.
- `average` is the average of the samples in the step. `peak` is the highest sample. All values have three digits.
- `server` has `cpuPercent`, `memoryPercent`, `diskPercent`, `load`, `temperature`, `networkDown`, `networkUp`, `diskIODown` and `diskIOUp`, with the same units as the stored samples. The answer leaves out a value that no step has.
- `cpu` is in percent of one core, and `memory` is in megabytes of 1,000,000 bytes without the inactive file cache, the same as in `docker stats`. A container that did not run used 0. `null` means that the monitor has no value.
- `problem` tells why values of containers are missing now. It is `refused` if a proxy does not permit the request, `unavailable` if Docker does not answer, or `null`.

The monitor saves a step when it ends, so the newest step can be up to 5 minutes old. After an update from a version without the timeline, it starts with the values of the server from the last 24 hours. A container keeps its history if Docker makes it again with the same name. A container with a new name is a new container in the timeline.

If `RANGER_INTERVAL` is more than 300, the timeline has gaps.

With 40 containers, the file has 4 to 8 MB and each of these answers has about 300 KB. Each container name of the time range is in the answer, so a server that starts hundreds of containers with new names each week has larger answers.

For the values of containers, the proxy must permit `GET /containers/<ID>/stats`. This request gives the CPU, memory, network and disk counters of one container. It does not give its settings, environment, logs or files. Without it, alerts and the values of the server continue. To add it to an older compose file, replace the line `-allowGET` of the service `ranger-docker`:

```diff
-      - -allowGET=(/containers/json|/events)
+      - -allowGET=(/containers/(json|[0-9a-f]{64}/stats)|/events)
```

Then run `docker compose up -d ranger-docker`. The monitor finds the change without a restart. The first values come after about 10 minutes.

### Update the image

The **Monitor image** workflow publishes `latest` for each change of the monitor on `main`, after its tests pass. To update, run `docker compose pull ranger` and `docker compose up -d ranger`. An older compose file has no `RANGER_HOST_SYS` and no lines for `/sys`. Add them, or the history has gaps in network and disk throughput. If its proxy does not permit the stats of a container, the timeline has no containers. See [Send the timeline](#send-the-timeline-of-the-server-and-its-containers).

Each image also has a tag with the full SHA of its commit. This command shows the commit of the image that runs:

```sh
docker inspect ranger --format '{{index .Config.Labels "org.opencontainers.image.revision"}}'
```

To go back to an earlier version, replace `latest` with the SHA of that version, and run `docker compose up -d ranger`. If the image has no label with a commit, it is too old for an `http://` address in `RANGER_PEER_URL` and does not start. Then also remove `RANGER_PEER_URL`.

### Watch another server

A server that is off cannot send an alert. If you have two servers, let each sender watch the other one. Add these lines to the service `ranger` on each server:

```yaml
    environment:
      - RANGER_HEALTH_PORT=8766
      - RANGER_PEER_URL=http://other-server:8766
      - RANGER_PEER_FAILURES=10
    extra_hosts:
      - "other-server:192.0.2.10"
    ports:
      - "8766:8766"
```

Use the name and the address of the other server. The alert shows the name from `RANGER_PEER_URL`, for example "other-server does not answer". `extra_hosts` gives the container this name also if its DNS server does not know it. The iPhone must be registered on both servers.

With `RANGER_INTERVAL=30`, 10 failures give an alert after about 5 minutes. An update or a restart of the other server is usually shorter, so it gives no alert.

Port 8766 is open to each device that can reach the server, and it has no token. It answers `GET /v1/health` with `{"fresh": true}`, or with `{"fresh": false}` if the last sample is too old. It gives no other data and has no other path. The monitor accepts at most 4 connections at the same time on this port and closes each one after 5 seconds. A device that keeps these connections busy can cause a false alert, so use this port only in a network that you trust.

If both servers lose their power or their internet connection at the same time, no alert arrives. While a sender cannot connect to Apple, it does not count failures of the other server. So its own network outage causes no late false alert.

## Docker inventory and actions

The monitor uses the Docker Engine API directly. It does not need the `docker` command. If it cannot connect to Docker, host metrics stay available and there are no container alerts. A fresh install uses an unprivileged dynamic user. If you choose to grant it access to a group-owned Docker socket, use `sudo systemctl edit ranger-monitor` and add:

```ini
[Service]
SupplementaryGroups=docker
```

Granting the Docker group gives the service root-equivalent access to the host. The API allows only inventory by default. Restart the service after editing its unit. To enable container controls, set `RANGER_CONTROL=1` in its environment file and restart again. Every holder of that host's bearer token can then start, stop, or restart any listed container. [Docker post-installation guidance](https://docs.docker.com/engine/install/linux-postinstall/)

## API and tests

All endpoints on `RANGER_PORT` require `Authorization: Bearer <host-token>`. `GET /v1/status` returns the latest sample, history in ascending time order, active alert strings, Docker inventory, an optional inventory error, and whether controls are enabled. The status response also supplies a widget credential scoped to `GET /v1/summary`. The summary contains the time, temperature, memory usage, disk usage and load of the latest sample, and the number of active alerts. Rotating the host token rotates the widget credential. Open Ranger after rotation to update the widget. Sample timestamps are Unix seconds. Missing metrics are JSON null. Each sample in the status response also has the CPU usage in percent and the network and disk throughput in bytes per second. `GET /v1/health` reports whether local sampling is fresh. `POST /v1/containers/{full-id}/{start|stop|restart}` accepts the 64-character ID from inventory and returns `{"ok":true}` after Docker confirms the command.

Run `python3 -m unittest discover -s Monitor -v` from the repository root. The tests use temporary databases, a fake Docker API, and a real HTTP server on an ephemeral loopback port.

Run `python3 scripts/test-monitor-docker.py` to check the container alerts against a real Docker daemon. It needs Docker and takes about 5 minutes. The daemon runs in its own privileged container, which the script deletes at the end. Your containers are not touched.

The tests of push need the packages of `requirements-test.txt`. To run all tests, with a fake APNs server on your computer, use:

```sh
uv run --no-project --with-requirements Monitor/requirements-test.txt python -m unittest discover -s Monitor -v
```

To check the container image, run the command that follows. It builds the image and starts the services of this README in a separate Docker daemon. It takes about 12 minutes.

```sh
uv run --no-project --with-requirements Monitor/requirements-test.txt scripts/test-monitor-image.py
```

`sealed-alert.json` has a test key and an encrypted alert. `swift scripts/test-sealed-alert.swift` checks that CryptoKit can open it.
