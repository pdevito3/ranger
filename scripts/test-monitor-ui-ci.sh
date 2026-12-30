#!/bin/bash
# Runs test-monitor-ui.sh. If only UI tests fail, they get one more attempt with new test servers
# and an erased simulator, because a failed attempt can leave servers in Ranger. Do not use a simulator that has your own data.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RANGER_RESULTS:?Set RANGER_RESULTS to a folder. It keeps the results if a test fails}"

attempt() {
    local folder="$RANGER_RESULTS/attempt-$1"
    mkdir -p "$folder"
    RANGER_LOGS="$folder" scripts/test-monitor-ui.sh -resultBundlePath "$folder/Ranger.xcresult" "${@:2}"
}

results() { xcrun xcresulttool get test-results "$2" --path "$RANGER_RESULTS/attempt-$1/Ranger.xcresult"; }

if attempt 1 "$@"; then
    rm -rf "$RANGER_RESULTS/attempt-1"
    exit 0
fi

failures=$(results 1 summary | jq -r '.testFailures | unique_by(.targetName, .testIdentifierString)[]
    | [.targetName + "/" + .testIdentifierString, (.failureText | split("\n")[0][:300])] | @tsv')
again=()
while IFS=$'\t' read -r test _; do
    if [[ ! $test =~ ^RangerUITests/.+/test.+\(\)$ ]]; then
        echo "No second attempt, because this is not a failed UI test: ${test:-no test failed}"
        exit 1
    fi
    again+=("-only-testing:${test%()}")
done <<<"$failures"

xcrun simctl shutdown "$RANGER_SIMULATOR" || true
xcrun simctl erase "$RANGER_SIMULATOR"
xcrun simctl boot "$RANGER_SIMULATOR"
xcrun simctl bootstatus "$RANGER_SIMULATOR" -b
status=0
attempt 2 "${again[@]}" || status=$?

passed=$(results 2 tests | jq -r '.. | objects | select(.nodeType == "Test Case" and .result == "Passed").nodeIdentifier')
while IFS=$'\t' read -r test text; do
    if grep -qxF "${test#*/}" <<<"$passed"; then
        echo "::warning title=Passed only on the second attempt::$test: ${text//%/%25}"
        printf -- '- `%s` passed only on the second attempt. First failure: `%s`\n' "$test" "${text//\`/}" >>"${GITHUB_STEP_SUMMARY:-/dev/stdout}"
    elif [[ $status == 0 ]]; then
        echo "::error::$test did not run in the second attempt"
        status=1
    fi
done <<<"$failures"
exit "$status"
