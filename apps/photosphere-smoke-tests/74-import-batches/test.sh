#!/bin/bash

# An import of more photos than one database write holds saves every photo.
#
# The import writes its records to the database in batches of 250, saving and freeing them in groups of 25. This imports enough photos for
# a full batch and a last, smaller one, then checks that the gallery shows every photo and that the database the app wrote verifies.

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$TEST_DIR/../lib/common.sh"

print_test_header 74 "import-batches"

trap 'cleanup_apps "$TMP_DIR"' EXIT

PHOTO_COUNT=310
make_distinct_photos "$REPO_DIR/test/multiple-files/test-1.jpeg" "$TMP_DIR/photos" "$PHOTO_COUNT"

"${PLATFORM}_reset_app_state" || exit 1

create_database "$TMP_DIR/test-db"
"${PLATFORM}_seed_database" "$TMP_DIR/test-db" "test-db" || exit 1
"${PLATFORM}_seed_databases_config" "[{\"name\":\"test-db\",\"path\":\"$("${PLATFORM}_app_path" "test-db")\"}]" || exit 1

start_app "$TMP_DIR"
wait_for_ready "$APP_PORT"

click_sidebar_item "$APP_PORT" open-database || exit 1
wait_for_log "$TMP_DIR" "Open database dialog opened"
send_command "$APP_PORT" click '{"dataId":"database-list-item-0"}' || exit 1
wait_for_log "$TMP_DIR" "Load assets task completed: 0 assets loaded"

send_command "$APP_PORT" click '{"dataId":"import-button"}' || exit 1
wait_for_log "$TMP_DIR" "Import page ready"

import_files "$APP_PORT" "$TMP_DIR/photos"/* || exit 1
wait_for_log "$TMP_DIR" "$PHOTO_COUNT assets imported" 240

send_command "$APP_PORT" navigate '{"page":"/"}' || exit 1
wait_for_log "$TMP_DIR" "Gallery loaded: $PHOTO_COUNT assets"
log_success "The gallery shows every photo"

check_no_errors "$TMP_DIR"
stop_app "$APP_PORT" "$TMP_DIR"

# What the app wrote, read by the CLI on this host.
fetch_app_database "test-db" "$TMP_DIR/fetched-db" || exit 1
if ! run_zig_cli "$TMP_DIR" verify --db "$TMP_DIR/fetched-db" --yes; then
    log_error "The database the app wrote does not verify"
    exit 1
fi
log_success "The database the app wrote verifies"

log_success "Test 74 passed: import-batches"
