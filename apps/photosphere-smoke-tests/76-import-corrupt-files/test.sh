#!/bin/bash

# Corrupt files are shown as failed, and the good photos beside them are imported.
#
# Imports good photos together with an empty file and a photo whose bytes are all zero.

TEST_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$TEST_DIR/../lib/common.sh"

print_test_header 76 "import-corrupt-files"

trap 'cleanup_apps "$TMP_DIR"' EXIT

make_distinct_photos "$REPO_DIR/test/multiple-files/test-1.jpeg" "$TMP_DIR/photos" 3
: > "$TMP_DIR/photos/empty.jpeg"
head -c 50000 /dev/zero > "$TMP_DIR/photos/zeros.jpeg"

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
wait_for_log "$TMP_DIR" "3 assets imported"
wait_for_value "$APP_PORT" "import-failed-count" "Failed 2"
log_success "The import page shows that two files failed"

send_command "$APP_PORT" navigate '{"page":"/"}' || exit 1
wait_for_log "$TMP_DIR" "Gallery loaded: 3 assets"
log_success "The gallery shows the good photos"

# Every error in the log is about one of the two corrupt files. The one for the command that could not read the file of zeros has the
# file name on its next line, so it is matched by the command. The counts above fail if a good photo had that error.
check_no_errors "$TMP_DIR" "empty\.jpeg|zeros\.jpeg|Failed to execute command: magick identify -define jpeg:size=1x1 -format %G$"
stop_app "$APP_PORT" "$TMP_DIR"

# What the app wrote, read by the CLI on this host.
fetch_app_database "test-db" "$TMP_DIR/fetched-db" || exit 1
if ! run_zig_cli "$TMP_DIR" verify --db "$TMP_DIR/fetched-db" --yes; then
    log_error "The database the app wrote does not verify"
    exit 1
fi
log_success "The database the app wrote verifies"

log_success "Test 76 passed: import-corrupt-files"
