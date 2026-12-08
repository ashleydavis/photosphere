#!/usr/bin/env bash

# Reads the kcov reports a coverage build wrote and fails when the line coverage is below 91%. A line counts as covered
# when any report has it covered, so the reports add up rather than counting the same line twice. See check-coverage.md.

set -uo pipefail

# The line coverage the tests must reach, as a percentage. Why the floor is 91% is in docs/zig-test-coverage.md.
threshold="91.0"

if [ "$#" -lt 1 ]; then
    echo "Usage: check-coverage.sh <report-directory>" >&2
    exit 2
fi

report_directory="$1"

reports=()
while IFS= read -r report; do
    reports+=("$report")
done < <(find "$report_directory" -name cobertura.xml 2>/dev/null | sort)

if [ "${#reports[@]}" -eq 0 ]; then
    echo "No coverage report was found under $report_directory." >&2
    exit 2
fi

# Prints "file:line" for every line each report knows about.
valid_lines() {
    awk '
        /<class /{ for (fieldIndex = 1; fieldIndex <= NF; fieldIndex++) if ($fieldIndex ~ /^filename=/) { sourceFile = $fieldIndex; gsub(/filename="|"/, "", sourceFile) } }
        /<line /{ match($0, /number="[0-9]+"/); lineNumber = substr($0, RSTART + 8, RLENGTH - 9); print sourceFile ":" lineNumber }
    ' "$1"
}

# Prints "file:line" for every line any report has covered.
covered_lines() {
    awk '
        /<class /{ for (fieldIndex = 1; fieldIndex <= NF; fieldIndex++) if ($fieldIndex ~ /^filename=/) { sourceFile = $fieldIndex; gsub(/filename="|"/, "", sourceFile) } }
        /<line /{ match($0, /number="[0-9]+"/); lineNumber = substr($0, RSTART + 8, RLENGTH - 9); if ($0 !~ /hits="0"/) print sourceFile ":" lineNumber }
    ' "$1"
}

# The reports overlap: a line may be in more than one, so the totals come from the union of the lines themselves.
all_valid="$(for report in "${reports[@]}"; do valid_lines "$report"; done | sort -u | wc -l)"
all_covered="$(for report in "${reports[@]}"; do covered_lines "$report"; done | sort -u | wc -l)"

if [ "$all_valid" -eq 0 ]; then
    echo "The coverage reports hold no lines." >&2
    exit 2
fi

percent="$(awk -v covered="$all_covered" -v valid="$all_valid" 'BEGIN { printf "%.2f", covered * 100 / valid }')"
echo "Line coverage: ${percent}% (${all_covered} of ${all_valid} lines, ${#reports[@]} reports)"

if awk -v percent="$percent" -v threshold="$threshold" 'BEGIN { exit !(percent + 0 >= threshold + 0) }'; then
    echo "Coverage is at or above ${threshold}%."
    exit 0
fi

echo "Coverage is below ${threshold}%." >&2
exit 1
