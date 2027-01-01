#!/bin/bash
DESCRIPTION="An import of more photos than one database write holds saves every photo"

# The import writes its records to the database in batches of 250, saving and freeing them in groups of 25. This adds enough photos
# for a full batch and a last, smaller one, then checks that every photo is in the database and that none is added again.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
trap cleanup_and_show_summary EXIT

test_import_batches() {
    local test_number="$1"
    print_test_header "$test_number" "IMPORT MORE THAN ONE BATCH"

    local test_dir
    test_dir="$(get_test_dir "$test_number")"
    local db_dir="$test_dir/db"
    local photo_count=310
    make_distinct_photos "$test_dir/photos" "$photo_count"

    invoke_command "Initialize a database" "$(get_zig_cli_command) init --db \"$db_dir\" --yes" 0

    local add_output
    invoke_command "Add the photos" "$(get_zig_cli_command) add --db \"$db_dir\" \"$test_dir/photos\" --yes" 0 "add_output"
    expect_output_value "$add_output" "Files added:" "$photo_count" "Every photo is added"
    expect_output_value "$add_output" "Files failed:" "0" "No photo fails"

    local summary_output
    invoke_command "Summarize the database" "$(get_zig_cli_command) summary --db \"$db_dir\" --yes" 0 "summary_output"
    expect_output_value "$summary_output" "Files imported:" "$photo_count" "The summary counts every photo"

    local list_output
    invoke_command "List the photos" "$(get_zig_cli_command) list --db \"$db_dir\" --page-size 1000 --yes" 0 "list_output"
    expect_value "$(echo "$list_output" | grep -o 'photo-[0-9]*\.jpeg' | sort -u | wc -l | tr -d '[:space:]')" "$photo_count" "Every photo is listed"

    verify_database "$db_dir"

    local again_output
    invoke_command "Add the photos again" "$(get_zig_cli_command) add --db \"$db_dir\" \"$test_dir/photos\" --yes" 0 "again_output"
    expect_output_value "$again_output" "Files added:" "0" "No photo is added twice"
    expect_output_value "$again_output" "Already added:" "$photo_count" "Every photo is found already there"

    verify_database "$db_dir"
    test_passed
}

test_import_batches 143
