#!/bin/bash

# An import that cannot write its records to the database is shown as failed, never as complete.
#
# Takes the S3 server away after the photos are uploaded and before their records are written. The import is held between the two by a
# write lock that another program appears to own: it uploads the photos, then waits for the lock. The lock is dated an hour ahead,
# because a lock expires ten seconds after its date.

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$TEST_DIR/../lib/common.sh"

print_test_header 77 "import-write-failure"

S3_STATE_DIR="$TMP_DIR/s3"

cleanup() {
    cleanup_apps "$TMP_DIR"
    stop_s3_emulator "$S3_STATE_DIR"
}
trap cleanup EXIT

PHOTO_COUNT=3
make_distinct_photos "$REPO_DIR/test/multiple-files/test-1.jpeg" "$TMP_DIR/photos" "$PHOTO_COUNT"

"${PLATFORM}_reset_app_state" || exit 1
start_s3_emulator "$S3_STATE_DIR"
S3_DB_PATH="s3:$S3_EMULATOR_BUCKET/write-failure"

# The host reaches the emulator on loopback. Only a mobile needs the host address that S3_ENDPOINT holds.
HOST_S3_ENDPOINT="http://127.0.0.1:$S3_EMULATOR_PORT"
AWS_ACCESS_KEY_ID="$S3_EMULATOR_ACCESS_KEY" \
AWS_SECRET_ACCESS_KEY="$S3_EMULATOR_SECRET_KEY" \
AWS_ENDPOINT_URL="$HOST_S3_ENDPOINT" \
AWS_REGION="us-east-1" \
    run_zig_cli "$TMP_DIR" init --db "$S3_DB_PATH" --yes || exit 1

start_app "$TMP_DIR"
wait_for_ready "$APP_PORT"

send_command "$APP_PORT" navigate '{"page":"secrets"}' || exit 1
wait_for_log "$TMP_DIR" "Secrets page loaded"
add_s3_secret_via_ui "$APP_PORT" "smoke-test-s3" "$S3_ENDPOINT" "us-east-1" "$S3_EMULATOR_ACCESS_KEY" "$S3_EMULATOR_SECRET_KEY" || exit 1
"${PLATFORM}_seed_databases_config" "[{\"name\":\"write-failure\",\"path\":\"$S3_DB_PATH\",\"s3Key\":\"smoke-test-s3\"}]" || exit 1

click_sidebar_item "$APP_PORT" open-database || exit 1
wait_for_log "$TMP_DIR" "Open database dialog opened"
send_command "$APP_PORT" click '{"dataId":"database-list-item-0"}' || exit 1
wait_for_log "$TMP_DIR" "Load assets task completed: 0 assets loaded"

send_command "$APP_PORT" click '{"dataId":"navbar-import-button"}' || exit 1
wait_for_log "$TMP_DIR" "Import page ready"

bun "$REPO_DIR/scripts/s3-object.ts" put \
    --endpoint "$HOST_S3_ENDPOINT" \
    --bucket "$S3_EMULATOR_BUCKET" \
    --access-key "$S3_EMULATOR_ACCESS_KEY" \
    --secret-key "$S3_EMULATOR_SECRET_KEY" \
    --key "write-failure/.db/write.lock" \
    --body "{\"owner\":\"another-program\",\"acquiredAt\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"timestamp\":$(( ($(date +%s) + 3600) * 1000 ))}" || exit 1

import_files "$APP_PORT" "$TMP_DIR/photos"/* || exit 1
wait_for_log "$TMP_DIR" "Failed to acquire write lock for final $PHOTO_COUNT pending database updates"

log_info "Stopping the S3 emulator before the records are written"
stop_s3_emulator "$S3_STATE_DIR"

wait_for_log "$TMP_DIR" "The import failed:" 240
wait_for_value "$APP_PORT" "import-status" "Import failed"
if grep -q "assets imported" "$TMP_DIR/app.log"; then
    log_error "The app said the import was complete"
    exit 1
fi
log_success "The app shows that the import failed"

log_success "Test 77 passed: import-write-failure"
