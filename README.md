# Ranger

Ranger monitors Linux servers from an iPhone using their existing SSH service over Tailscale. The phone keeps 24 hours of readings, evaluates health alerts and shares the latest summary with a Home Screen widget. No Ranger software is required on the server for SSH monitoring or file transfers.

## Connect a server

1. Connect the iPhone to the same tailnet as the server. In Ranger, choose **Add server** and leave **SSH** selected.
2. Enter the server’s Tailscale hostname or IP, SSH port, username and password. Use an account that can read the metrics you want to monitor. This version supports SSH password authentication.
3. Tap **Save**. Ranger retrieves the host key without sending your password. Compare the displayed SHA256 fingerprint with a trusted server console or administrator. For a standard OpenSSH Ed25519 key, run `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub -E sha256` at the server console.
4. If the fingerprints match, tap **Trust and save**. Ranger remembers the key and verifies it before sending the password on each connection. It keeps the password in the device Keychain.

If the server’s host key changes, choose **Edit server**, turn on **Replace trusted host key**, and re-enter your password. Verify the replacement fingerprint before saving.

The **Metrics** tab shows CPU, memory and disk usage, network and disk throughput, uptime, and CPU temperature when Linux exposes a recognized sensor. Tap a server for its history, files and terminal. A value that Ranger cannot read appears as `--`.

The disk value is the largest local file system of the server, for example the data volume of a NAS. Network mounts do not count. Memory is the RAM that programs use. It leaves out free memory, buffers, the file cache and the kernel memory that Linux can reclaim. The cache of ZFS counts as used. For a ZFS pool, the disk value leaves out snapshots and virtual disks.

On an SSH host with Docker, the card names the container that uses the most CPU and the one that uses the most memory. **Where the load is** on the page of the server splits the CPU and the memory by container. Tap a bar to list its containers in order of use, and tap a container to open its page. The numbers are shares of the full server, with the cores or the size next to them. The CPU value of Docker is different, because Docker counts 100% for each core. **Not in a container** is the rest of the server value. Ranger reads the containers less often than the server, so this part is only approximate after a sudden change. Docker also counts some file cache as memory of a container, and Ranger does not count it as used memory of the server.

The chart below the bars shows what used the server in the last 24 hours or 7 days, also while Ranger was closed. Drag on the chart or tap it to choose a time. The bars and the list then show that time, until you tap **Back to now**. A vertical swipe on the chart still scrolls the page. The chart has steps of 5 minutes for 24 hours and of 30 minutes for 7 days. The areas are the averages, and the thin line is the highest value of the server in each step. The list also shows the peak of a container if it is well above its average. An empty part of the chart means that there is no value. A container that Docker created again with the same name keeps its history and its color.

This chart needs the [Ranger alert sender](Monitor/README.md) on the server, because the phone does not record containers. If the sender is missing or too old, or if it cannot read the containers, a message below the bars tells why. The rest of the page works without it. The newest step can be up to 10 minutes old in the chart of 24 hours, and up to 40 minutes old in the chart of 7 days.

Ranger shows a warning for a container that uses 90% or more of its own memory limit. At the limit, Linux can stop the container. This warning is only in the app and sends no notification.

The **Containers** tab groups each server's containers into standalone containers and Compose projects. It uses the SSH account's existing Docker permissions. Turn on **Allow container actions** for a host to start, stop and restart a container, or all containers of a Compose project, from its page, and to update or take down a Compose project. Ranger asks for confirmation each time. For a project, Ranger starts only the stopped containers and stops or restarts only the running ones. If Docker refuses some of them, Ranger names them and shows Docker's reason.

On an SSH host, the page of a server also lists its Docker images, volumes and networks. A container counts as a user of an image, volume or network even when it is stopped. **Size** adds the sizes of all images, so layers that images share count more than once.

**System** on that page shows the Docker engine, the disk use of images, containers, volumes and build cache, and up to 50 Docker events of the last 24 hours. It leaves out the events of commands in containers, such as health checks. Docker measures the disk use each time, which can take up to 45 seconds on a large server.

With **Allow container actions** on, **Cleanup** in the same section frees space with Docker's own prune commands. Dangling images and build cache are selected at first. You can also select stopped containers, all unused images, unused networks and unused volumes. Ranger names the selected parts and the server, and asks for confirmation. The data in removed containers and volumes is lost, and you must download or build a removed image again to use it. Volumes with driver options, such as NFS, stay. Docker also removes a network that only stopped containers use, and these containers cannot start again without it. You can leave the page, but keep the app open. At the end, Ranger shows the space that Docker freed, and names each part that failed with Docker's reason. After 10 minutes Ranger stops waiting, but Docker can continue.

A cleanup and a container action or update never run at the same time on a server that has `flock`. **Down** also never runs at the same time as another of these commands. Each command holds a lock on the empty file `.ranger-docker-<server name>.lock` in the home directory of the SSH account until it ends, also when the connection is lost. Without `flock` or a home directory, Ranger prevents this only while it waits for the command, and **Down** then prevents only the actions on its own project. The lock does not cover other SSH accounts or commands from outside Ranger.

Tap **Logs** on a container or a Compose project to read its last 200 log lines and then each new line as it arrives. Project actions, project logs and the running count leave out containers that `docker compose run` made. Ranger cuts lines longer than 2,000 bytes. The lists of images, volumes and networks stay in memory and are never saved on the phone.

## Compose projects

The page of a Compose project on an SSH host has these actions next to Start, Restart and Stop. They need **Allow container actions** and the Docker Compose plugin on the server. Ranger asks for confirmation each time.

- **Update** runs `docker compose pull` and then `docker compose up -d` in the folder of the project. It gives no other guarantee than these two commands. If `pull` fails, Ranger does not run `up`, and no container changes.
- **Down** removes the networks and all service containers with the name of the project. It runs `docker compose down` without the compose file, so it also works if Ranger cannot read the file, but `pre_stop` commands of the file do not run. The confirmation shows the number of containers. Volumes stay, and so do containers that `docker compose run` made. A new start uses the volumes with a name again, but not a volume without a name. Ranger cannot start the project again after that. Run `docker compose up` on the server, or redeploy the stack in Portainer.

**Compose file** shows the text of the files. It works without **Allow container actions**. A compose file can hold secrets, so Ranger keeps the text in memory and hides it when you leave the app. It never writes the text to the phone, the diagnostic export or the widget.

For an update, Ranger uses the folder, compose files and env files that Compose recorded in the labels of the containers. If the containers do not all name the same ones, Ranger cannot tell which are current, and does not update. It also does not use a file that you add later, for example an override file, and it does not update if somebody moved or deleted a recorded file. In these cases, run `docker compose up -d --force-recreate` with the correct files on the server once. If a container still names other files after that, its service left the file or needs a profile, or a second folder uses the same project name.

Compose itself sets these limits. A value or profile that somebody set only in a shell is not used, so put it in the env file of the project (`COMPOSE_PROFILES` for profiles). Compose does not record an `.env` file outside the project folder, so Ranger does not use it until you run `docker compose --env-file <path> up -d --force-recreate` once. A volume without a name can become empty if the image or the file changes. A number of containers from `--scale` goes back to the number in the file. A volume keeps its old options if they change in the file. A service of a profile that is not on gets no update. A service with `build:` is not built again, and `pull` can fail for it.

If the SSH account cannot read one of these files, the page shows the reason in place of **Update**. If the account can read none of the compose files, **Compose file** is unavailable too. For a stack that Portainer manages, only **Down** is available, because Portainer keeps the file in its own container and the variables in its own database. Update such a stack in Portainer. **Down** still works there.

An update runs on the server without the phone. You can close the app or lose the connection. Ranger connects again and shows the result, and the project page keeps it for a day. The state of the last update of each project is a file in `.ranger-compose-<server name>` in the home directory of the SSH account, which only that account can read. After a failure, it also holds the last lines that Compose printed. If the server restarts during an update, or ends the processes of an account when it logs out, Ranger says that the update ended without a result. A second start while an update runs does not start another one. An update has no time limit. If it waits for a container that does not end, stop that container from its page. If you stop a container while Docker still gets images, the update starts it again.

## Live logs

While the logs page is open, Ranger asks Docker for new lines every 2 seconds over one more SSH connection. The page follows the newest line. When you scroll up it stays where you are, and **Latest** goes back to the newest line. The pause button holds the page and closes the connection. When you continue, or come back to the app, Ranger reads the lines that it missed. If the connection is lost, the lines stay and Ranger connects again with the same delays as for live readings. The line at the bottom says **Live** only while Docker returns logs. If Docker returns none, for example because the container was created again under a new ID, that line shows the reason. To see the logs of the new container, go back and open it.

Ranger keeps the newest 2,000 lines, or 10,000 while you are scrolled up, so that the text you read does not move. It can read up to 2,000 new lines of a container, and up to 480 KB in total, at a time. If more lines arrive, the page shows **Some lines were skipped** at that place.

The menu next to the pause button copies the lines or shares them as a text file, for example to save it to Files. Both use the lines that match the filter. Touch and hold a line to copy only that line. Each copied line starts with its time in UTC, and lines of a Compose project also have the name of their container.

Logs can hold secrets, so Ranger keeps them in memory and hides them when you leave the app. It writes a file only when you share one. AirDrop or another app can still read that file after the share sheet closes, so Ranger deletes it the next time you share logs, open a logs page or start the app.

## Live readings

While Ranger is open, it keeps one SSH connection to each server and shows new readings every 2 seconds. It reads the containers and their usage every 10 seconds. **Live** in the history chart shows the last two minutes. These readings stay in memory. Ranger closes the connections when you leave the app, and the script on the server then stops. If the phone loses its network, the script can run until the server closes the dead connection, by default after about 15 minutes.

If a connection ends, the server appears as offline and Ranger connects again after 5 seconds. After each failure it waits longer, up to one minute. If the server refuses the password or its host key changed, Ranger does not try again by itself. Pull down or tap the refresh button to connect at once.

Live readings use about 1 MB of data an hour for each server, and about 0.6 MB more for each container. Containers with many labels use more.

Ranger asks a collector for its latest sample once a minute. A collector has no **Live** range, because by default it takes one sample a minute.

## Local history, alerts and widgets

Ranger saves one reading a minute for the 24-hour history. It takes readings while open, and it also requests background refreshes. iOS chooses when these run, so the phone can miss an outage or heat event while suspended. The chart shows gaps between observations.

A server that runs the Ranger alert sender closes these gaps. The sender takes samples all the time and keeps them for 24 hours. After Ranger connects, also in the background, it reads the samples that it does not have over the SSH login of the server and adds them to the history. This works without alert notifications. If the phone and the server have a reading for the same minute, Ranger keeps the one of the phone. Stored samples never raise an alert. Ranger corrects the difference if the clocks of the phone and the server do not agree. The disk value of the sender is the path in its settings, so the line can jump if that is not the disk that the card shows. An older sender has no stored samples for Ranger, or none with CPU usage and throughput, so [update it](Monitor/README.md#update-the-image).

A sender that has a timeline also gives the **7d** range for all values in **History**. The line is the average of each 30 minutes, and the light area above it goes up to the peak. Ranger reads the timeline over SSH while the page of the server is open, and asks only for the steps that it does not have. It saves one file for each server and range on the phone, so that the past of an offline server stays visible. If iOS deletes these files to get free space, Ranger reads them again. The widget does not use them.

The widget shows one server with its status, temperature, uptime, load, usage and throughput, and the time of the reading. If the name and status need the space, the medium size leaves out the load first and then the uptime. The small size shows the status, temperature and usage. To choose the server, touch and hold the widget and tap **Edit Widget**. The widget shows the first server until you choose one. It dims the values of a stale or offline server. [Apple background scheduling](https://developer.apple.com/documentation/backgroundtasks/choosing-background-strategies-for-your-app)

The widget reads the server itself, so you do not have to open Ranger. It asks iOS for a new reading every 15 minutes, but iOS decides when the widget runs and can wait longer. For an SSH host, the widget opens one connection, takes one reading and closes the connection, usually in 2 to 4 seconds. It does not connect if its last reading or its last failed connection is less than 1 minute old. In the widget, a reading from an SSH host becomes stale after 30 minutes. If the widget cannot read the server, it shows **Offline** with the last reading. If the server refuses the password, the widget does not connect again until Ranger has a new reading from that server. One reading cannot show the two alerts that need 5 minutes of high temperature or memory usage.

Enable alert notifications in Settings. A high-temperature alert requires observations at or above 80 °C spanning five minutes. One cooler reading, a failed check, a missing reading, or an interval longer than two minutes breaks the streak. The same five-minute rule applies to memory usage at or above 90%. Disk usage at or above 90% raises an immediate alert. On an SSH host, a root file system at or above 90% also raises an alert when it is not the disk that the card shows. On SSH hosts with Docker inventory access, Ranger alerts when Docker reports a container as unhealthy, restarting or dead. Exited jobs and containers still starting their health checks do not trigger alerts.

## Alerts while Ranger is closed

iOS decides when Ranger can check a server in the background, so its own alerts can come late. A server can run the Ranger alert sender, a container with the label `ranger.sender=1`. It sends alerts through Apple at any time. The alert shows the name of the server and its problems, and asks iOS to read the widget again. Apple cannot read these details. The sender encrypts them for this phone, and a small extension of Ranger opens them. If the extension cannot open them, for example before the first unlock after a restart of the phone, the alert says only that a server has news.

There is nothing to set up in the app. When alert notifications are on and Ranger finds the container, it registers this iPhone with `docker exec` over the SSH login of the server. It registers again once a day, and when the container or the address of the phone at Apple changes. It sends the address of the phone at Apple, the public key of the phone, the team and bundle ID of the app, and a random ID for the server. The private key stays in the Keychain of the phone. A new phone gets a test alert.

**Settings** shows the state of each server: if alerts are on, what the sender cannot read, or why Apple refused the test alert. While the sender runs, Ranger makes no alert of its own for containers, disk usage and high temperature, unless the sender cannot read that value, Apple refused the phone, or the phone could not renew its registration for two days. Ranger also reports a container that restarts, because the sender reports only restarts after a failure. If the sender stops, Ranger makes these alerts again and says that the sender does not run. Tap an alert to open its server.

When you remove a server or change its address or account, Ranger first tells the sender to forget the phone, and then deletes the login. If the server is off at that time, its sender can continue to send alerts. After you remove a server, such an alert arrives without a sound and says that it is from a removed server. After you change the address, such an alert still shows the name of the entry. To stop them, add the server and remove it again.

## SFTP files

Open an SSH host in **Metrics** and tap **Browse files** to start in the account’s SFTP directory. Tap a folder to navigate, or tap a regular file to download and share it or save it to Files. **Upload file** copies a file from the iOS document picker into the current folder. Uploads preserve existing files of the same name. An interrupted upload can leave a hidden `.ranger-*.part` file on the server. The SSH server must provide the SFTP subsystem.

## Terminal

Open an SSH host in **Metrics** and tap **Open terminal** to start a shell with the saved SSH account. It is a full terminal, so programs such as `htop`, `vim` and `tmux` work. The shell ends when you close the terminal or when the connection breaks. **Connect again** then starts a new shell. Start `tmux` on the server for work that must continue.

The bar above the keyboard has the keys that the keyboard of the phone does not have. Swipe the bar to see more keys.

- Tap **ctrl** or **alt** to use it for the next key. Hold it to lock it, and tap it to unlock it. It works with the keyboard and with the keys in the bar.
- Tap the arrows key to show the arrow keys. Hold an arrow to repeat it.
- Tap the pencil to write a message with more than one line. Ranger sends the text exactly as you typed it, and then Enter. In this field, the Return key of the keyboard starts a new line.
- Swipe the terminal to scroll back. Touch and hold the text to select and copy it.
- Tap **...** to change the text size or to edit the bar. In the editor you can move, remove and add keys, and make your own key that types a text. Do not put a password in a key, because Ranger does not keep the keys in the Keychain.

If the paste key does nothing, allow it in **Settings > Apps > Ranger > Paste from Other Apps** of iOS. A program on the server cannot read the clipboard of the phone. Ranger opens a link only when you tap it, and only `http` and `https` links.

On a collector host, **Open terminal** opens an existing authenticated HTTPS web terminal, such as Cockpit, using its own sign-in.

Settings includes System, Light and Dark appearances, Forest and Ember icons, and a diagnostic text export.

## Existing collector connections

Existing HTTPS collector entries continue to work. A collector does not send uptime or container ports, so those values appear as `--`. An older collector does not send CPU usage and throughput until you update it. It also does not send Compose projects, so its containers appear in one list. Images, volumes, networks, logs and the System section need an SSH host. The widget reads a collector directly, and an older collector sends it only the temperature and alerts until you update the collector. Choose **Collector** only if you already use one or want continuous server-side monitoring while your phone sleeps. Collectors can optionally send alert email over SMTP, also when a container stops or fails. [Collector setup](Monitor/README.md)

## Development

Open Ranger.xcodeproj and run the Ranger scheme on an iPhone simulator. The terminal uses [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm), which has a build tool plugin. Xcode asks one time if you trust the plugin. For `xcodebuild`, add `-skipPackagePluginValidation`, as the scripts do. A device build needs an Apple Developer team with the Push Notifications capability. For this build, set your development team and `RANGER_BUNDLE_IDENTIFIER` in project.yml and regenerate the project with XcodeGen.

Run `python3 -m unittest discover -s Monitor -v` for the optional collector, and `python3 scripts/test-monitor-docker.py` to check its container alerts against a separate Docker daemon. `python3 scripts/test-compose-docker.py` runs the scripts for Compose projects over SSH against a separate Docker daemon, with several shells. It needs Docker and `swiftc`. With Xcode and uv installed, run `scripts/test-shared-code.sh` to check the local history and the server scripts on the Mac. Run `RANGER_SIMULATOR=<simulator-UDID> scripts/test-monitor-ui.sh` for the unit, SSH, SFTP and collector integration tests in the simulator. The script starts disposable loopback services and generates a new SSH host key for each run. If Docker runs on the Mac, the test of the Compose projects uses a separate Docker daemon in a container. Without Docker, the SSH test server imitates one.

On GitHub, two jobs divide the simulator tests. The first job runs the tests in `LONG_TESTS` of `.github/workflows/ci.yml`, and the second job runs all other tests, so a new test needs no change there. If only UI tests fail, `scripts/test-monitor-ui-ci.sh` runs them one more time with new services and an erased simulator. A test that passes only then shows as a warning and in the job summary. The artifact `simulator-results-...` has the result bundle and the logs of the services for each attempt.

### TestFlight

Run `bundle install` once. Then `bundle exec fastlane beta` builds Ranger on a Mac and uploads it to TestFlight. `bundle exec fastlane build` makes `build/Ranger.ipa` and uploads nothing.

Before the first upload, these items must exist:

- The app record for `com.paul.ranger` in App Store Connect.
- The App IDs `com.paul.ranger.widget` and `com.paul.ranger.notify` in the Apple developer portal.
- An Apple Development and an Apple Distribution certificate in the keychain, and the development profiles that Xcode makes for a device build.
- An App Store Connect API key that can create profiles.
- An internal testing group with automatic distribution in TestFlight, with you as a tester.

Put these values in `fastlane/.env`, which Git ignores:

```sh
APP_STORE_CONNECT_API_KEY_KEY_ID=<key ID>
APP_STORE_CONNECT_API_KEY_ISSUER_ID=<issuer ID>
APP_STORE_CONNECT_API_KEY_KEY_FILEPATH=<full path of the .p8 file>
RANGER_TEAM_ID=<team ID>
```
