#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RANGER_SIMULATOR:?Set RANGER_SIMULATOR to an available iPhone simulator UDID}"
work=$(mktemp -d)
no_docker="unix://$work/no-docker.sock"
printf '84000\n' > "$work/temperature"
DOCKER_HOST="$no_docker" RANGER_SENSOR="$work/temperature" RANGER_DB="$work/history.sqlite3" RANGER_PORT=18765 \
    RANGER_INTERVAL=1 RANGER_HOT_SECONDS=2 RANGER_TOKEN=ranger-simulator-integration-token-only \
    python3 Monitor/ranger_monitor.py >"$work/collector.log" 2>&1 &
collector=$!
uv run --script scripts/ssh-fixture.py "$work/fingerprint" >"$work/ssh.log" 2>&1 &
ssh_server=$!
trap 'kill "$collector" "$ssh_server" 2>/dev/null || true; wait "$collector" "$ssh_server" 2>/dev/null || true; rm -rf "$work"' EXIT
for _ in {1..120}; do
    if [[ -s "$work/fingerprint" ]]; then break; fi
    if ! kill -0 "$ssh_server" 2>/dev/null; then cat "$work/ssh.log"; exit 1; fi
    sleep 1
done
[[ -s "$work/fingerprint" ]] || { cat "$work/ssh.log"; exit 1; }
export TEST_RUNNER_RANGER_SSH_FINGERPRINT="$(cat "$work/fingerprint")"
export TEST_RUNNER_RANGER_FIXTURE="$work"
kill -0 "$collector"
swiftc Shared/Models.swift Shared/LocalHistory.swift Shared/Health.swift Shared/WidgetHostSummary.swift scripts/test-local-history.swift -o "$work/check-history"
"$work/check-history"
swiftc Shared/Models.swift Shared/SSHProbe.swift Shared/Health.swift Shared/WidgetHostSummary.swift scripts/test-sample-script.swift -o "$work/check-script"
"$work/check-script"
swiftc Shared/Models.swift Shared/SSHProbe.swift App/ContainerCommand.swift App/DockerLock.swift App/DockerSystem.swift App/DockerCleanup.swift \
    App/AlertSender.swift Shared/LocalHistory.swift Shared/Health.swift Shared/ReadingText.swift Shared/WidgetHostSummary.swift scripts/test-docker-scripts.swift -o "$work/check-docker"
"$work/check-docker"
swiftc Shared/Models.swift Shared/SSHProbe.swift App/ContainerLogs.swift App/ContainerCommand.swift App/DockerLock.swift Shared/Health.swift \
    Shared/WidgetHostSummary.swift scripts/test-log-script.swift -o "$work/check-logs"
"$work/check-logs"
swift scripts/test-sealed-alert.swift
xcodebuild -project Ranger.xcodeproj -scheme Ranger -destination "platform=iOS Simulator,id=$RANGER_SIMULATOR" \
    -parallel-testing-enabled NO test "$@"
