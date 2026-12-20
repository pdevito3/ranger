# Ranger

Ranger is a personal iPhone app for monitoring Linux servers over Tailscale. Install the collector on the NAS and app server, then add each HTTPS address and its token in Fleet. Each server records its own temperature history, including while the phone is asleep.

[Collector installation, sensor selection, Docker and email settings](Monitor/README.md)

## On the iPhone

Open Ranger and choose **Add server**. The dashboard shows which host needs attention. Open a host to inspect temperature over 1, 6 or 24 hours, disk and memory usage, load and Docker containers. Container actions require the collector's control setting and confirmation in the app.

Add **Ranger Health** from the Home Screen widget gallery. Small and medium layouts request each server’s latest summary directly. When a reading is older than the freshness window (five minutes by default, longer for slow sampling) the widget shows when it was last seen. WidgetKit schedules refreshes. The app refreshes while open and requests background refreshes. iOS decides when background work runs. Enable local notifications in Ranger Settings for issues found on refresh. Configure SMTP on the collectors for alerts while the phone is asleep. Each collector can watch its peer for outages.

Temperature alert defaults are 80 °C for five continuous minutes. Tune these for the selected sensor on each machine. Cool readings, missing measurements and long sampling gaps restart the timer.

**Open terminal** accepts the HTTPS URL of an existing authenticated web terminal, such as a Cockpit terminal page reachable over your tailnet. The terminal uses its own sign-in. Ranger keeps the monitor token in Keychain and opens terminal sessions in a separate, ephemeral web view.

Settings includes System, Light and Dark appearances, Forest and Ember icons, and a diagnostic text export. The export contains recent app events and error codes. It excludes access tokens, terminal content and server addresses.

## Build and verify

Open Ranger.xcodeproj, select the Ranger scheme and run on an iPhone with Developer Mode enabled. For a device install, set your development team for both the app and widget and choose bundle identifiers available to your account in project.yml, then regenerate with XcodeGen. The app and widget use a shared Keychain access group for the widget summary and a summary-only credential. The monitor credential stays in the app's private group.

Run the collector tests with `python3 -m unittest discover -s Monitor -v`. Run `RANGER_SIMULATOR=<simulator-UDID> scripts/test-monitor-ui.sh` for the iPhone integration test. It starts the actual collector on loopback with a temporary database and a synthetic temperature sensor. In a Debug simulator build, Ranger accepts a loopback HTTP URL for this test. Device builds require HTTPS.
