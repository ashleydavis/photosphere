#!/bin/bash

# Turns telemetry on from the developer screen and proves the app's system metrics reach Better Stack. The native app's sampler wakes
# once a minute, so the test waits for the first wake, and then reads the metrics back from Better Stack's query API: each of the five
# metrics every platform reports (CPU, memory, threads, file descriptors and sockets) must have a point from this platform that is
# newer than the start of the test. Runs on every platform except iOS, since the query runs on the host.

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$TEST_DIR/../lib/common.sh"

print_test_header 73 "telemetry metrics"

case "$PLATFORM" in
    ios)
        log_info "SKIP: telemetry from iOS does not reach Better Stack, because the iOS build has no root certificates to verify it with. Skipping."
        exit 77
        ;;
esac

# The Better Stack query API token and the id of the source the points are read back from, and the source's ingestion token and URL
# the app is built with.
if [ -z "${BETTERSTACK_TEAM_TOKEN:-}" ]; then
    log_error "BETTERSTACK_TEAM_TOKEN must be set to the Better Stack query API token."
    exit 1
fi
if [ -z "${BETTERSTACK_SOURCE_ID:-}" ]; then
    log_error "BETTERSTACK_SOURCE_ID must be set to the id of the Better Stack source the app sends its telemetry to."
    exit 1
fi
if [ -z "${BETTERSTACK_SOURCE_TOKEN:-}" ]; then
    log_error "BETTERSTACK_SOURCE_TOKEN must be set, because an app built without it sends no telemetry."
    exit 1
fi
if [ -z "${BETTERSTACK_SOURCE_URL:-}" ]; then
    log_error "BETTERSTACK_SOURCE_URL must be set, because an app built without it sends no telemetry."
    exit 1
fi

trap 'cleanup_apps "$TMP_DIR"' EXIT

# The metrics every platform reports. The battery's two are not here, because a machine can have no battery.
METRIC_NAMES="photosphere.cpu.usage photosphere.memory.resident photosphere.threads photosphere.file_descriptors photosphere.sockets"

# How long to wait for the sampler's first wake and for Better Stack to take in its points, in seconds.
DEADLINE_SECONDS=180

#
# Counts the points of a metric that this platform sent after the start of the test, and fails the test when Better Stack answers with
# an error. Usage: count_metric_points <metric name> <start time>
#
count_metric_points() {
    local metric_name="$1"
    local start_time="$2"
    local response
    response="$(curl -sS -X POST "https://telemetry.betterstack.com/api/v2/query" \
        -H "Authorization: Bearer ${BETTERSTACK_TEAM_TOKEN}" \
        -H "Content-Type: application/json" \
        --data "$(jq -n \
            --argjson source_id "$BETTERSTACK_SOURCE_ID" \
            --arg start_time "$start_time" \
            --arg query "SELECT sum(metrics_count) AS count FROM {{source}} WHERE name = '${metric_name}' AND tags['platform'] = '${PLATFORM}'" \
            '{source_id: $source_id, source_type: "metrics", start_time: $start_time, query: $query}')")" || exit 1
    if echo "$response" | jq -e 'has("errors")' > /dev/null; then
        log_error "The Better Stack query failed: $response" >&2
        exit 1
    fi
    echo "$response" | jq -r '.data.attributes.rows[0].count // 0'
}

# Points older than this belong to an earlier run.
START_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

start_app "$TMP_DIR"
wait_for_ready "$APP_PORT"

# Enable developer mode from the About page.
send_command "$APP_PORT" navigate '{"page":"/about"}' || exit 1
wait_for_value "$APP_PORT" "about-version" "Version"
send_command "$APP_PORT" click '{"dataId":"about-version"}' || exit 1
send_command "$APP_PORT" click '{"dataId":"about-version"}' || exit 1
send_command "$APP_PORT" click '{"dataId":"about-version"}' || exit 1
send_command "$APP_PORT" click '{"dataId":"about-version"}' || exit 1
wait_for_log "$TMP_DIR" "Developer mode enabled"

# Turn telemetry on from the developer screen.
send_command "$APP_PORT" navigate '{"page":"/developer"}' || exit 1
wait_for_value "$APP_PORT" "developer-tool-telemetry-toggle" "Telemetry enabled"
send_command "$APP_PORT" click '{"dataId":"developer-tool-telemetry-toggle"}' || exit 1
wait_for_log "$TMP_DIR" "Telemetry set to true"

# Wait for every metric to have a point.
MISSING_METRICS="$METRIC_NAMES"
DEADLINE=$((SECONDS + DEADLINE_SECONDS))
while [ "$SECONDS" -lt "$DEADLINE" ]; do
    MISSING_METRICS=""
    for METRIC_NAME in $METRIC_NAMES; do
        POINTS="$(count_metric_points "$METRIC_NAME" "$START_TIME")" || exit 1
        if [ "$POINTS" -eq 0 ]; then
            MISSING_METRICS="$MISSING_METRICS $METRIC_NAME"
        fi
    done
    if [ -z "$MISSING_METRICS" ]; then
        break
    fi
    sleep 5
done
if [ -n "$MISSING_METRICS" ]; then
    log_error "Better Stack has no point from $PLATFORM since $START_TIME for:$MISSING_METRICS"
    exit 1
fi
log_success "Better Stack has a point from $PLATFORM for each of: $METRIC_NAMES"

# Turn telemetry off again.
send_command "$APP_PORT" click '{"dataId":"developer-tool-telemetry-toggle"}' || exit 1
wait_for_log "$TMP_DIR" "Telemetry set to false"

# Telemetry reports its own failures on stderr, in a line that is not tagged as an error.
if grep -q "Telemetry error\|Telemetry: " "$TMP_DIR/app.log"; then
    log_error "Telemetry reported an error:"
    grep "Telemetry error\|Telemetry: " "$TMP_DIR/app.log"
    exit 1
fi
check_no_errors "$TMP_DIR"

stop_app "$APP_PORT" "$TMP_DIR"

log_success "Test 73 passed: telemetry metrics"
