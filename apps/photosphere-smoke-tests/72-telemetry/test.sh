#!/bin/bash

# Turns telemetry on from the developer screen and proves its log lines reach Better Stack. The test navigates to a page address that
# carries a unique id, which the page logs, and then reads that id back from Better Stack's query API. The number of rows carrying the
# id must equal the number of lines in app.log that carry it. Runs on every platform except iOS, since the query runs on the host.

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$TEST_DIR/../lib/common.sh"

print_test_header 72 "telemetry"

case "$PLATFORM" in
    ios)
        log_info "SKIP: telemetry from iOS does not reach Better Stack, because the iOS build has no root certificates to verify it with. Skipping."
        exit 77
        ;;
esac

# The Better Stack query API token and the id of the source the rows are read back from, and the source's ingestion token and URL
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

#
# Counts the Better Stack log rows that contain a text, and fails the test when Better Stack answers with an error.
# Usage: count_betterstack_rows <text>
#
count_betterstack_rows() {
    local text="$1"
    local response
    response="$(curl -sS -X POST "https://telemetry.betterstack.com/api/v2/query" \
        -H "Authorization: Bearer ${BETTERSTACK_TEAM_TOKEN}" \
        -H "Content-Type: application/json" \
        --data "$(jq -n \
            --argjson source_id "$BETTERSTACK_SOURCE_ID" \
            --arg query "SELECT count() AS count FROM {{source}} WHERE position(raw, '${text}') > 0" \
            '{source_id: $source_id, source_type: "logs", start_time: "now-1h", query: $query}')")" || exit 1
    if echo "$response" | jq -e 'has("errors")' > /dev/null; then
        log_error "The Better Stack query failed: $response" >&2
        exit 1
    fi
    echo "$response" | jq -r '.data.attributes.rows[0].count // 0'
}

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

# The page logs the address it navigates to, so a unique id in the address is a unique id in a log line sent to Better Stack.
# The id is 16 random bytes in hex, read with od, which every platform's shell has (the Windows runner has no uuidgen).
RANDOM_HEX="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
if [ "${#RANDOM_HEX}" -ne 32 ]; then
    log_error "Could not make a unique run id from /dev/urandom: got '$RANDOM_HEX'."
    exit 1
fi
TELEMETRY_RUN_ID="telemetry-smoke-$RANDOM_HEX"
send_command "$APP_PORT" navigate "{\"page\":\"/developer?run=$TELEMETRY_RUN_ID\"}" || exit 1
wait_for_log "$TMP_DIR" "$TELEMETRY_RUN_ID"
EXPECTED_ROWS="$(grep -c "$TELEMETRY_RUN_ID" "$TMP_DIR/app.log")"
log_info "app.log has $EXPECTED_ROWS line(s) carrying $TELEMETRY_RUN_ID"

# Wait for Better Stack to ingest them.
FOUND_ROWS=0
DEADLINE=$((SECONDS + 60))
while [ "$SECONDS" -lt "$DEADLINE" ]; do
    FOUND_ROWS="$(count_betterstack_rows "$TELEMETRY_RUN_ID")" || exit 1
    if [ "$FOUND_ROWS" -eq "$EXPECTED_ROWS" ]; then
        break
    fi
    sleep 2
done
if [ "$FOUND_ROWS" -ne "$EXPECTED_ROWS" ]; then
    log_error "Better Stack has $FOUND_ROWS row(s) carrying $TELEMETRY_RUN_ID, expected $EXPECTED_ROWS."
    exit 1
fi
log_success "Better Stack has the $FOUND_ROWS row(s) carrying $TELEMETRY_RUN_ID"

# Turn telemetry off again.
send_command "$APP_PORT" click '{"dataId":"developer-tool-telemetry-toggle"}' || exit 1
wait_for_log "$TMP_DIR" "Telemetry set to false"

# Telemetry reports its own failures on stderr, in a line that is not tagged as an error.
if grep -q "Telemetry error" "$TMP_DIR/app.log"; then
    log_error "Telemetry reported an error:"
    grep "Telemetry error" "$TMP_DIR/app.log"
    exit 1
fi
check_no_errors "$TMP_DIR"

stop_app "$APP_PORT" "$TMP_DIR"

log_success "Test 72 passed: telemetry"
