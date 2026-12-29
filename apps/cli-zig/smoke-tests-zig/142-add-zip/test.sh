#!/bin/bash
DESCRIPTION="The photos in a zip, and in zips nested inside a zip, are added, and adding the zips again adds none"

# Adds test/zips/photos.zip, which holds two photos and a text file, then test/zips/nested.zip, which
# holds a photo and a zip that holds a photo and a zip that holds a photo. Every photo must be added
# under its path through the zips, and its original must match the photo that was zipped.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
trap cleanup_and_show_summary EXIT

# Checks that the add output names a photo by its path in the zip, and that its original in the database
# is the same as the file it was zipped from.
expect_photo_added() {
    local add_output="$1"
    local db_dir="$2"
    local path_in_zip="$3"
    local original="$4"

    local asset_id
    asset_id="$(echo "$add_output" | grep -F "$path_in_zip\" to the database with ID" | sed -n 's/.*with ID "\([^"]*\)".*/\1/p')"
    if [ -z "$asset_id" ]; then
        log_error "The add output does not say that $path_in_zip was added"
        exit 1
    fi
    if ! cmp "$db_dir/asset/$asset_id" "$original"; then
        log_error "The original of $path_in_zip differs from $original"
        exit 1
    fi
    log_success "$path_in_zip was added whole"
}

test_add_zip() {
    local test_number="$1"
    print_test_header "$test_number" "ADD ZIP AND NESTED ZIP"

    local zips_dir="$TEST_FILES_DIR/zips"
    local db_dir
    db_dir="$(get_test_dir "$test_number")/db"
    check_exists "$zips_dir/photos.zip" "The zip of photos"
    check_exists "$zips_dir/nested.zip" "The zip with zips inside it"

    invoke_command "Initialize a database" "$(get_zig_cli_command) init --db \"$db_dir\" --yes" 0

    local zip_output
    invoke_command "Add a zip" "$(get_zig_cli_command) add --db \"$db_dir\" \"$zips_dir/photos.zip\" --verbose --yes" 0 "zip_output"
    expect_output_value "$zip_output" "Files added:" "2" "Both photos in the zip are added"
    expect_output_value "$zip_output" "Files failed:" "0" "No file in the zip fails"
    expect_photo_added "$zip_output" "$db_dir" "photos.zip/red.png" "$TEST_FILES_DIR/red.png"
    expect_photo_added "$zip_output" "$db_dir" "photos.zip/trip/card.png" "$TEST_FILES_DIR/test.png"

    local nested_output
    invoke_command "Add a zip with zips inside it" "$(get_zig_cli_command) add --db \"$db_dir\" \"$zips_dir/nested.zip\" --verbose --yes" 0 "nested_output"
    expect_output_value "$nested_output" "Files added:" "3" "The photo at each level of the zip is added"
    expect_output_value "$nested_output" "Files failed:" "0" "No file in the nested zips fails"
    expect_photo_added "$nested_output" "$db_dir" "nested.zip/year.gif" "$TEST_FILES_DIR/animation.gif"
    expect_photo_added "$nested_output" "$db_dir" "nested.zip/trip.zip/trip.webp" "$TEST_FILES_DIR/test.webp"
    expect_photo_added "$nested_output" "$db_dir" "nested.zip/trip.zip/day.zip/day.gif" "$TEST_FILES_DIR/test.gif"

    local again_output
    invoke_command "Add both zips again" "$(get_zig_cli_command) add --db \"$db_dir\" \"$zips_dir\" --yes" 0 "again_output"
    expect_output_value "$again_output" "Files added:" "0" "No photo is added twice"
    expect_output_value "$again_output" "Files failed:" "0" "No file fails the second time"

    local summary_output
    invoke_command "Summarize the database" "$(get_zig_cli_command) summary --db \"$db_dir\" --yes" 0 "summary_output"
    expect_output_value "$summary_output" "Files imported:" "5" "The summary counts the five photos"

    verify_database "$db_dir"
    test_passed
}

test_add_zip 142
