#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RANGER_SIMULATOR:?Set RANGER_SIMULATOR to an available iPhone simulator UDID}"
work=$(mktemp -d)
printf '84000\n' > "$work/temperature"
RANGER_SENSOR="$work/temperature" RANGER_DB="$work/history.sqlite3" RANGER_PORT=18765 \
    RANGER_INTERVAL=1 RANGER_HOT_SECONDS=2 RANGER_TOKEN=ranger-simulator-integration-token-only \
    python3 Monitor/ranger_monitor.py >"$work/collector.log" 2>&1 &
pid=$!
trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -rf "$work"' EXIT
sleep 3
kill -0 "$pid"
xcodebuild -project Ranger.xcodeproj -scheme Ranger -destination "platform=iOS Simulator,id=$RANGER_SIMULATOR" \
    -parallel-testing-enabled NO test "$@"
