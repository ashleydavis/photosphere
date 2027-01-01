#!/bin/bash
DESCRIPTION="An import that loses S3 before its records are written fails, and does not say it added photos"

# Takes the S3 server away after the photos are uploaded and before their records are written. `psi add` must exit 1 and must not say
# that it added photos, because none of them is in the database.
#
# The import is held between the two by a write lock that another program appears to own: it uploads the photos, then waits for the
# lock. The lock is dated an hour ahead, because a lock expires ten seconds after its date.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"

TEST_NUMBER=146
TEST_DIR="$(get_test_dir "$TEST_NUMBER")"
S3_STATE_DIR="$TEST_DIR/s3"

# The pid of the import, until it has ended.
IMPORT_PID=""

cleanup_s3_and_import() {
    local exit_code=$?
    if [ -n "$IMPORT_PID" ]; then
        kill_process_tree "$IMPORT_PID"
    fi
    stop_s3_emulator "$S3_STATE_DIR"
    return $exit_code
}
trap 'cleanup_s3_and_import; cleanup_and_show_summary' EXIT

source "$REPO_ROOT/scripts/lib/process-control.sh"

# Runs a scripts/s3-object.ts subcommand against the emulator's bucket.
s3_object() {
    local subcommand="$1"
    shift
    bun "$REPO_ROOT/scripts/s3-object.ts" "$subcommand" \
        --endpoint "$S3_ENDPOINT" \
        --bucket "$S3_EMULATOR_BUCKET" \
        --access-key "$S3_EMULATOR_ACCESS_KEY" \
        --secret-key "$S3_EMULATOR_SECRET_KEY" \
        "$@"
}

test_import_s3_write_failure() {
    local test_number="$1"
    print_test_header "$test_number" "S3 LOST BEFORE THE DATABASE WRITE"

    local photo_count=5
    make_distinct_photos "$TEST_DIR/photos" "$photo_count"

    start_s3_emulator "$S3_STATE_DIR"
    export_s3_env_credentials
    local s3_db="s3:$S3_EMULATOR_BUCKET/write-failure"
    invoke_command "Initialize the S3 database" "$(get_zig_cli_command) init --db \"$s3_db\" --yes" 0

    s3_object put --key "write-failure/.db/write.lock" \
        --body "{\"owner\":\"another-program\",\"acquiredAt\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"timestamp\":$(( ($(date +%s) + 3600) * 1000 ))}" || exit 1

    local import_log="$TEST_DIR/import.log"
    : > "$import_log"
    log_info "Starting an import, which will wait for the write lock once the photos are uploaded"
    "$(get_zig_cli_command)" add "$TEST_DIR/photos" --db "$s3_db" --yes > "$import_log" 2>&1 &
    IMPORT_PID=$!
    until grep -q "Failed to acquire write lock for final $photo_count pending database updates" "$import_log"; do
        if ! kill -0 "$IMPORT_PID" 2>/dev/null; then
            log_error "The import ended before it waited for the write lock. Its output:"
            cat "$import_log"
            exit 1
        fi
        sleep 0.1
    done
    expect_value "$(s3_object count --prefix "write-failure/asset/")" "$photo_count" "Every photo is uploaded"

    log_info "Stopping the S3 emulator before the records are written"
    stop_s3_emulator "$S3_STATE_DIR"
    wait "$IMPORT_PID"
    local import_exit_code=$?
    IMPORT_PID=""
    cat "$import_log"
    expect_value "$import_exit_code" "1" "The import fails"
    local import_output
    import_output="$(cat "$import_log")"
    expect_output_string "$import_output" "The import failed:" "The output says the import failed"
    expect_output_string "$import_output" "files to the media database" "The output does not say photos were added" "false"

    test_passed
}

test_import_s3_write_failure "$TEST_NUMBER"
