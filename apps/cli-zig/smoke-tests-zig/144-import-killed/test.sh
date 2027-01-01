#!/bin/bash
DESCRIPTION="An import that is killed part way is finished by running it again"

# The import writes its records to the database in batches of 250. This kills it after the first batch is written and while the photos
# of the next are being stored, so the database holds some photos and the storage holds files that no record refers to. No record may
# refer to a file that is missing, and adding the same photos again must add exactly the ones that were left out.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"

# The pid of the import, until it has ended.
IMPORT_PID=""

cleanup_import_and_show_summary() {
    local exit_code=$?
    if [ -n "$IMPORT_PID" ]; then
        kill -KILL "$IMPORT_PID" 2>/dev/null || true
    fi
    return $exit_code
}
trap 'cleanup_import_and_show_summary; cleanup_and_show_summary' EXIT

# Waits until the first batch is written and some photos of the next are stored, which is when the import is killed.
# The import holds .db/write.lock for as long as it writes a batch.
wait_for_second_batch() {
    local db_dir="$1"
    local stored_count="$2"
    while kill -0 "$IMPORT_PID" 2>/dev/null; do
        if [ -d "$db_dir/.db/bson/collections" ] && [ ! -f "$db_dir/.db/write.lock" ]; then
            if [ "$(find "$db_dir/asset" -type f | wc -l)" -ge "$stored_count" ]; then
                return 0
            fi
        fi
        sleep 0.05
    done
    return 1
}

test_import_killed() {
    local test_number="$1"
    print_test_header "$test_number" "IMPORT KILLED PART WAY"

    local test_dir
    test_dir="$(get_test_dir "$test_number")"
    local db_dir="$test_dir/db"
    local photo_count=480
    local batch_size=250
    make_distinct_photos "$test_dir/photos" "$photo_count"

    invoke_command "Initialize a database" "$(get_zig_cli_command) init --db \"$db_dir\" --yes" 0

    log_info "Starting an import and killing it part way"
    # Random ids, because a killed process can lose its place in the test ids, and the next import would then repeat them.
    NODE_ENV=production "$(get_zig_cli_command)" add --db "$db_dir" "$test_dir/photos" --yes > "$test_dir/killed-import.log" 2>&1 &
    IMPORT_PID=$!
    if ! wait_for_second_batch "$db_dir" "$((batch_size + 30))"; then
        log_error "The import ended before it could be killed. Its output:"
        cat "$test_dir/killed-import.log"
        exit 1
    fi
    kill -KILL "$IMPORT_PID"
    wait "$IMPORT_PID" 2>/dev/null
    IMPORT_PID=""

    # Files that no record refers to are what a killed import may leave, and verify reports them, so it exits 1.
    local killed_output
    invoke_command "Verify the database the killed import left" "$(get_zig_cli_command) verify --db \"$db_dir\" --yes" 1 "killed_output"
    expect_output_value "$killed_output" "Files imported:" "$batch_size" "The first batch is in the database"
    expect_output_value "$killed_output" "Removed:" "0" "No file the database refers to is missing"
    expect_output_value "$killed_output" "Modified:" "0" "No file the database refers to is damaged"
    expect_output_string "$killed_output" "Asset record verification failed" "Every record matches its files" "false"

    local again_output
    invoke_command "Add the photos again" "$(get_zig_cli_command) add --db \"$db_dir\" \"$test_dir/photos\" --yes" 0 "again_output"
    expect_output_value "$again_output" "Files added:" "$((photo_count - batch_size))" "The photos that were left out are added"
    expect_output_value "$again_output" "Already added:" "$batch_size" "The photos of the first batch are not added twice"
    expect_output_value "$again_output" "Files failed:" "0" "No photo fails"

    invoke_command "Remove the files no record refers to" "$(get_zig_cli_command) remove-orphans --db \"$db_dir\" --yes" 0

    local summary_output
    invoke_command "Summarize the database" "$(get_zig_cli_command) summary --db \"$db_dir\" --yes" 0 "summary_output"
    expect_output_value "$summary_output" "Files imported:" "$photo_count" "The summary counts every photo"

    verify_database "$db_dir"
    test_passed
}

test_import_killed 144
