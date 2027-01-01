#!/bin/bash
DESCRIPTION="Ctrl-C stops an import cleanly, and running it again finishes it"

# Sends the import the signal Ctrl-C sends while it is storing photos. It must end without crashing or hanging, and adding the same
# photos again must add every photo.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"

# The pid of the import, until it has ended.
IMPORT_PID=""

cleanup_import() {
    local exit_code=$?
    if [ -n "$IMPORT_PID" ]; then
        kill -KILL "$IMPORT_PID" 2>/dev/null || true
    fi
    return $exit_code
}
trap 'cleanup_import; cleanup_and_show_summary' EXIT

test_import_interrupted() {
    local test_number="$1"
    print_test_header "$test_number" "IMPORT INTERRUPTED WITH CTRL-C"

    local test_dir
    test_dir="$(get_test_dir "$test_number")"
    local db_dir="$test_dir/db"
    local import_log="$test_dir/interrupted-import.log"
    local photo_count=120
    make_distinct_photos "$test_dir/photos" "$photo_count"

    invoke_command "Initialize a database" "$(get_zig_cli_command) init --db \"$db_dir\" --yes" 0

    log_info "Starting an import and interrupting it part way"
    # Random ids, because an interrupted process can lose its place in the test ids, and the next import would then repeat them.
    NODE_ENV=production "$(get_zig_cli_command)" add --db "$db_dir" "$test_dir/photos" --yes > "$import_log" 2>&1 &
    IMPORT_PID=$!
    until [ -d "$db_dir/asset" ] && [ "$(find "$db_dir/asset" -type f | wc -l)" -ge 10 ]; do
        if ! kill -0 "$IMPORT_PID" 2>/dev/null; then
            log_error "The import ended before it could be interrupted. Its output:"
            cat "$import_log"
            exit 1
        fi
        sleep 0.05
    done
    kill -INT "$IMPORT_PID"

    local attempt
    for attempt in $(seq 1 120); do
        if ! kill -0 "$IMPORT_PID" 2>/dev/null; then
            break
        fi
        sleep 0.5
    done
    if kill -0 "$IMPORT_PID" 2>/dev/null; then
        log_error "The import is still running a minute after Ctrl-C. Its output:"
        cat "$import_log"
        exit 1
    fi
    wait "$IMPORT_PID" 2>/dev/null
    IMPORT_PID=""
    log_success "Ctrl-C stopped the import"

    cat "$import_log"
    local import_output
    import_output="$(cat "$import_log")"
    expect_output_string "$import_output" "panic:" "The import does not panic" "false"
    expect_output_string "$import_output" "Segmentation fault" "The import does not crash" "false"
    expect_output_string "$import_output" "files to the media database" "The import does not say it finished" "false"

    local again_output
    invoke_command "Add the photos again" "$(get_zig_cli_command) add --db \"$db_dir\" \"$test_dir/photos\" --yes" 0 "again_output"
    expect_output_value "$again_output" "Files added:" "$photo_count" "Every photo is added"

    invoke_command "Remove the files no record refers to" "$(get_zig_cli_command) remove-orphans --db \"$db_dir\" --yes" 0
    verify_database "$db_dir"
    test_passed
}

test_import_interrupted 147
