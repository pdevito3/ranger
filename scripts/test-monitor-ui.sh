#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RANGER_SIMULATOR:?Set RANGER_SIMULATOR to an available iPhone simulator UDID}"
work=$(mktemp -d)
logs=${RANGER_LOGS:-$work}
no_docker="unix://$work/no-docker.sock"
printf '84000\n' > "$work/temperature"
DOCKER_HOST="$no_docker" RANGER_SENSOR="$work/temperature" RANGER_DB="$work/history.sqlite3" RANGER_PORT=18765 \
    RANGER_INTERVAL=5 RANGER_HOT_SECONDS=2 RANGER_TOKEN=ranger-simulator-integration-token-only \
    python3 Monitor/ranger_monitor.py >"$logs/collector.log" 2>&1 &
collector=$!
uv run --script scripts/ssh-fixture.py "$work/fingerprint" >"$logs/ssh.log" 2>&1 &
ssh_server=$!
compose_server=
warning=
trap 'kill "$collector" "$ssh_server" $compose_server 2>/dev/null || true; wait "$collector" "$ssh_server" $compose_server 2>/dev/null || true; rm -rf "$work"; echo "$warning"' EXIT
# The Macs of GitHub have no Docker.
if docker info >/dev/null 2>&1; then
    python3 scripts/compose_server.py "$work/compose-port" >"$logs/compose.log" 2>&1 &
    compose_server=$!
    until [[ -s "$work/compose-port" ]] || ! kill -0 "$compose_server" 2>/dev/null; do sleep 1; done
    if [[ -s "$work/compose-port" ]]; then
        export TEST_RUNNER_RANGER_COMPOSE_PORT="$(cat "$work/compose-port")"
    else
        cat "$logs/compose.log"
        warning="warning: The separate Docker daemon did not start, so the SSH test server imitated one."
    fi
fi
for _ in {1..120}; do
    if [[ -s "$work/fingerprint" ]]; then break; fi
    if ! kill -0 "$ssh_server" 2>/dev/null; then cat "$logs/ssh.log"; exit 1; fi
    sleep 1
done
[[ -s "$work/fingerprint" ]] || { cat "$logs/ssh.log"; exit 1; }
export TEST_RUNNER_RANGER_SSH_FINGERPRINT="$(cat "$work/fingerprint")"
export TEST_RUNNER_RANGER_FIXTURE="$work"
kill -0 "$collector"
xcodebuild -project Ranger.xcodeproj -scheme Ranger -destination "platform=iOS Simulator,id=$RANGER_SIMULATOR" \
    -parallel-testing-enabled NO -skipPackagePluginValidation test "$@"
