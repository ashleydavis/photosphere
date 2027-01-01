#!/bin/bash
DESCRIPTION="Corrupt files are reported, and the good photos beside them are imported"

# Adds a folder of good photos that also holds an empty file, a photo whose bytes are all zero and a video that is cut short. The good
# photos must be added, each corrupt file must be named in the output, and the command must exit 1 so a script can tell.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
trap cleanup_and_show_summary EXIT

test_import_corrupt_files() {
    local test_number="$1"
    print_test_header "$test_number" "IMPORT CORRUPT FILES"

    local test_dir
    test_dir="$(get_test_dir "$test_number")"
    local db_dir="$test_dir/db"
    make_distinct_photos "$test_dir/photos" 3
    : > "$test_dir/photos/empty.jpeg"
    head -c 50000 /dev/zero > "$test_dir/photos/zeros.jpeg"
    cp "$TEST_FILES_DIR/failing-import/incomplete-video.mp4" "$test_dir/photos/cut-short.mp4"

    invoke_command "Initialize a database" "$(get_zig_cli_command) init --db \"$db_dir\" --yes" 0

    local add_output
    invoke_command "Add the folder" "$(get_zig_cli_command) add --db \"$db_dir\" \"$test_dir/photos\" --yes" 1 "add_output"
    expect_output_value "$add_output" "Files added:" "3" "The good photos are added"
    expect_output_value "$add_output" "Files failed:" "2" "The corrupt photos are counted as failed"
    expect_output_string "$add_output" "Failed to hash file .*empty.jpeg" "The empty file is named"
    expect_output_string "$add_output" "Failed to hash file .*zeros.jpeg" "The file of zeros is named"
    expect_output_string "$add_output" "Invalid video .*cut-short.mp4" "The video that is cut short is named"

    verify_database "$db_dir"

    local again_output
    invoke_command "Add the folder again" "$(get_zig_cli_command) add --db \"$db_dir\" \"$test_dir/photos\" --yes" 1 "again_output"
    expect_output_value "$again_output" "Files added:" "0" "No photo is added twice"
    expect_output_value "$again_output" "Already added:" "3" "The good photos are found already there"
    expect_output_value "$again_output" "Files failed:" "2" "The corrupt photos are reported again"

    local summary_output
    invoke_command "Summarize the database" "$(get_zig_cli_command) summary --db \"$db_dir\" --yes" 0 "summary_output"
    expect_output_value "$summary_output" "Files imported:" "3" "Only the good photos are in the database"

    verify_database "$db_dir"
    test_passed
}

test_import_corrupt_files 145
