#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc Shared/Models.swift Shared/LocalHistory.swift Shared/Health.swift Shared/WidgetHostSummary.swift scripts/test-local-history.swift -o "$work/check-history"
"$work/check-history"
swiftc Shared/Models.swift Shared/SSHProbe.swift Shared/Health.swift Shared/WidgetHostSummary.swift scripts/test-sample-script.swift -o "$work/check-script"
"$work/check-script"
swiftc Shared/Models.swift Shared/SSHProbe.swift App/ContainerCommand.swift App/DockerLock.swift App/DockerSystem.swift App/DockerCleanup.swift \
    App/AlertSender.swift App/ServerTimeline.swift Shared/LocalHistory.swift Shared/Health.swift Shared/ReadingText.swift Shared/WidgetHostSummary.swift scripts/test-docker-scripts.swift -o "$work/check-docker"
"$work/check-docker"
swiftc Shared/Models.swift Shared/SSHProbe.swift App/ContainerLogs.swift App/ContainerCommand.swift App/DockerLock.swift Shared/Health.swift \
    Shared/WidgetHostSummary.swift scripts/test-log-script.swift -o "$work/check-logs"
"$work/check-logs"
swift scripts/test-sealed-alert.swift
