#!/bin/bash

# An import that is running when the app is killed is finished by importing the same photos again.
#
# The app is stopped while photos are being imported, before their records are written to the database, so files are in the database's
# storage that no record refers to. After a restart the same photos are imported again. Every one of them must be added, which fails if
# the app remembered a photo as imported before its record was written.

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$TEST_DIR/../lib/common.sh"

print_test_header 75 "import-killed"

trap 'cleanup_apps "$TMP_DIR"' EXIT

# Full-size photos, and enough of them that the import is still running when the app is stopped. Fewer than the 250 of a database write,
# so the records are written only when the import ends.
PHOTO_COUNT=60
make_distinct_photos "$REPO_DIR/test/test.jpg" "$TMP_DIR/photos" "$PHOTO_COUNT"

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

# An item is listed once its photo has been hashed, so the import is under way.
wait_for_value "$APP_PORT" "import-item-path" "photo-"
log_info "Killing the app while it imports"
cleanup_apps "$TMP_DIR"
if grep -q "assets imported" "$TMP_DIR/app.log"; then
    log_error "The import ended before the app was killed"
    exit 1
fi

start_app "$TMP_DIR"
# start_app truncates app.log, so the cursor has to go back to the top.
reset_log_cursor "$TMP_DIR"
wait_for_ready "$APP_PORT"

click_sidebar_item "$APP_PORT" open-database || exit 1
wait_for_log "$TMP_DIR" "Open database dialog opened"
send_command "$APP_PORT" click '{"dataId":"database-list-item-0"}' || exit 1
wait_for_log "$TMP_DIR" "Load assets task completed: 0 assets loaded"

send_command "$APP_PORT" click '{"dataId":"navbar-import-button"}' || exit 1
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

# The files the killed import stored are still there, with no record that refers to them.
run_zig_cli "$TMP_DIR" remove-orphans --db "$TMP_DIR/fetched-db" --yes || exit 1
if ! run_zig_cli "$TMP_DIR" verify --db "$TMP_DIR/fetched-db" --yes; then
    log_error "The database the app wrote does not verify"
    exit 1
fi
log_success "The database the app wrote verifies"

log_success "Test 75 passed: import-killed"
