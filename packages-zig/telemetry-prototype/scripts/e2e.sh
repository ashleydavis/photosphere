#!/usr/bin/env bash
#
# Runs the telemetry prototype end to end and checks that every item carrying
# the run's test id, the global attribute and the thread attribute was read
# back from Better Stack.
#
set -euo pipefail

usage() {
    echo "Usage: $0 run"
    echo ""
    echo "Sends the telemetry, reads the test id and the emitted counts from its"
    echo "output, and checks in Better Stack that exactly that many items carry"
    echo "the test id, the global attribute and the thread attribute."
    echo ""
    echo "Requires BETTERSTACK_TEAM_TOKEN and BETTERSTACK_SOURCE_ID (to read the"
    echo "data back) and BETTERSTACK_SOURCE_TOKEN and BETTERSTACK_SOURCE_URL (to"
    echo "send it) in the environment."
}

if [ "$#" -eq 0 ]; then
    usage
    exit 1
fi

command="$1"

if [ "$command" != "run" ]; then
    usage
    exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The git-ignored .env.local holds the Better Stack details, so they do not have to be loaded into the shell first. It is looked for
# here and then in each directory above, nearest first, as the build looks for it.
env_directory="$repo_root"
while true; do
    if [ -f "$env_directory/.env.local" ]; then
        set -a
        source "$env_directory/.env.local"
        set +a
        break
    fi
    if [ "$env_directory" = "/" ]; then
        break
    fi
    env_directory="$(dirname "$env_directory")"
done

if [ -z "${BETTERSTACK_TEAM_TOKEN:-}" ]; then
    echo "BETTERSTACK_TEAM_TOKEN must be set." >&2
    exit 1
fi

if [ -z "${BETTERSTACK_SOURCE_TOKEN:-}" ]; then
    echo "BETTERSTACK_SOURCE_TOKEN must be set, because the program built here sends nothing without it." >&2
    exit 1
fi

if [ -z "${BETTERSTACK_SOURCE_URL:-}" ]; then
    echo "BETTERSTACK_SOURCE_URL must be set, because the program built here sends nothing without it." >&2
    exit 1
fi

if [ -z "${BETTERSTACK_SOURCE_ID:-}" ]; then
    echo "BETTERSTACK_SOURCE_ID must be set, because the data is read back from that source." >&2
    exit 1
fi

source_id="$BETTERSTACK_SOURCE_ID"

mkdir -p "$repo_root/tmp"
output_file="$repo_root/tmp/e2e-run-$$.log"

echo "Sending telemetry..."
( cd "$repo_root" && zig build run ) 2>&1 | tee "$output_file"

test_id="$(sed -n 's/^test id: //p' "$output_file" | head -1)"

sum_lines() {
    local total=0
    local value

    while read -r value; do
        total=$((total + value))
    done

    echo "$total"
}

sum_trace_spans() {
    local total=0
    local traces
    local spans_per_trace

    while read -r traces spans_per_trace; do
        total=$((total + traces * spans_per_trace))
    done

    echo "$total"
}

sum_trace_count() {
    local total=0
    local traces
    local spans_per_trace

    while read -r traces spans_per_trace; do
        total=$((total + traces))
    done

    echo "$total"
}

expected_logs="$(sed -n 's/^logs: \([0-9][0-9]*\) emitted$/\1/p' "$output_file" | sum_lines)"
expected_sum_points="$(sed -n 's/^sum metrics: \([0-9][0-9]*\) emitted$/\1/p' "$output_file" | sum_lines)"
expected_gauge_points="$(sed -n 's/^gauge metrics: \([0-9][0-9]*\) emitted$/\1/p' "$output_file" | sum_lines)"
traces_lines="$(sed -n 's/^traces: \([0-9][0-9]*\) traces of \([0-9][0-9]*\) spans emitted$/\1 \2/p' "$output_file")"
expected_traces="$(echo "$traces_lines" | sum_trace_count)"
expected_spans="$(echo "$traces_lines" | sum_trace_spans)"

if [ -z "$test_id" ]; then
    echo "The run printed no test id." >&2
    exit 1
fi

if [ -z "$expected_logs" ] || [ -z "$expected_sum_points" ] || [ -z "$expected_gauge_points" ] || [ -z "$traces_lines" ]; then
    echo "The run printed no emitted counts." >&2
    exit 1
fi

expected_roots=$expected_traces

query() {
    local source_type="$1"
    local sql="$2"

    curl -sS -X POST "https://telemetry.betterstack.com/api/v2/query" \
        -H "Authorization: Bearer ${BETTERSTACK_TEAM_TOKEN}" \
        -H "Content-Type: application/json" \
        --data "$(jq -n \
            --argjson source_id "$source_id" \
            --arg source_type "$source_type" \
            --arg query "$sql" \
            '{source_id: $source_id, source_type: $source_type, start_time: "now-1h", query: $query}')"
}

count_value() {
    local response="$1"
    local field="$2"

    if echo "$response" | jq -e 'has("errors")' >/dev/null; then
        echo "Better Stack query failed: ${response}" >&2
        exit 1
    fi

    echo "$response" | jq -r ".data.attributes.rows[0].${field} // 0"
}

echo "Checking Better Stack for test id ${test_id}..."

deadline=30
elapsed=0
logs=0
sum_points=0
gauge_points=0
all_points=0
spans=0
roots=0

while true; do
    logs="$(count_value "$(query logs "SELECT count() AS count FROM {{source}} WHERE position(raw, '${test_id}') > 0 AND position(raw, 'e2e-global-value') > 0")" count)"
    sum_points="$(count_value "$(query metrics "SELECT sum(metrics_count) AS count FROM {{source}} WHERE name = 'telemetry_prototype.requests' AND tags['test-id'] = '${test_id}' AND tags['e2e-global'] = 'e2e-global-value'")" count)"
    gauge_points="$(count_value "$(query metrics "SELECT sum(metrics_count) AS count FROM {{source}} WHERE name = 'telemetry_prototype.queue_depth' AND tags['test-id'] = '${test_id}' AND tags['e2e-global'] = 'e2e-global-value'")" count)"
    all_points="$(count_value "$(query metrics "SELECT sum(metrics_count) AS count FROM {{source}} WHERE tags['test-id'] = '${test_id}' AND tags['e2e-global'] = 'e2e-global-value'")" count)"
    spans_response="$(query spans "SELECT count() AS spans, countIf(JSONExtractString(raw, 'span', 'parent_span_id') = '') AS roots FROM {{source}} WHERE position(raw, '${test_id}') > 0 AND position(raw, 'e2e-global-value') > 0")"
    spans="$(count_value "$spans_response" spans)"
    roots="$(count_value "$spans_response" roots)"

    if [ "$logs" -eq "$expected_logs" ] \
        && [ "$sum_points" -eq "$expected_sum_points" ] \
        && [ "$gauge_points" -eq "$expected_gauge_points" ] \
        && [ "$all_points" -eq $((expected_sum_points + expected_gauge_points)) ] \
        && [ "$spans" -eq "$expected_spans" ] \
        && [ "$roots" -eq "$expected_roots" ]; then
        break
    fi

    if [ "$elapsed" -ge "$deadline" ]; then
        break
    fi

    sleep 2
    elapsed=$((elapsed + 2))
done

failed=0

check() {
    local name="$1"
    local actual="$2"
    local expected="$3"

    if [ "$actual" -eq "$expected" ]; then
        echo "  ${name}: ${actual} OK"
        return 0
    fi

    echo "  ${name}: ${actual} (expected ${expected}) FAILED"
    return 1
}

check "logs" "$logs" "$expected_logs" || failed=1
check "sum metric points" "$sum_points" "$expected_sum_points" || failed=1
check "gauge metric points" "$gauge_points" "$expected_gauge_points" || failed=1
check "all metric points" "$all_points" "$((expected_sum_points + expected_gauge_points))" || failed=1
check "spans" "$spans" "$expected_spans" || failed=1
check "root spans" "$roots" "$expected_roots" || failed=1

if [ "$failed" -eq 0 ]; then
    echo "PASSED"
    exit 0
fi

echo "FAILED"
exit 1
