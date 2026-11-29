#!/usr/bin/env bash
#
# Measures the line coverage of the telemetry library's unit tests with kcov and
# fails when src/lib/telemetry.zig is not fully covered.
#
set -euo pipefail

usage() {
    echo "Usage: $0 run"
    echo ""
    echo "Builds the library's tests with the LLVM backend, runs them under kcov, prints"
    echo "the coverage of each source file and lists the uncovered lines of telemetry.zig."
    echo "Exits non-zero when telemetry.zig is below 100 percent."
    echo ""
    echo "Requires zig, kcov and jq on the PATH."
}

if [ "$#" -eq 0 ]; then
    usage
    exit 1
fi

if [ "$1" != "run" ]; then
    usage
    exit 1
fi

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
output_dir="$repo_root/tmp/coverage-run"
test_binary="$repo_root/tmp/telemetry-test-coverage"

mkdir -p "$repo_root/tmp"

# kcov reads the line table of the LLVM backend. The default backend's line table gives it nothing.
( cd "$repo_root" && zig test src/lib/telemetry.zig -fllvm --test-no-exec -femit-bin="$test_binary" )

kcov --include-path="$repo_root/src" "$output_dir" "$test_binary" > "$repo_root/tmp/coverage-run.log" 2>&1 || {
    cat "$repo_root/tmp/coverage-run.log"
    echo "The tests failed under kcov." >&2
    exit 1
}

report="$output_dir/$(basename "$test_binary")/codecov.json"
summary="$output_dir/$(basename "$test_binary")/coverage.json"

jq -r '.files[] | "\(.file | split("/") | last): \(.percent_covered) percent (\(.covered_lines) of \(.total_lines) lines)"' "$summary"

uncovered="$(jq -r '.coverage | to_entries[] | select(.key | endswith("telemetry.zig")) | .value | to_entries[] | select(.value | startswith("0/")) | .key' "$report" | sort -n | tr '\n' ' ')"

if [ -n "$uncovered" ]; then
    echo "Uncovered lines in telemetry.zig: $uncovered"
    exit 1
fi

echo "telemetry.zig is fully covered."
