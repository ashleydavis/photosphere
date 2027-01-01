#!/bin/bash

# Shared library for Photosphere CLI smoke tests.
# Sourced by each individual test script.

# Absolute path to the smoke-tests/ directory (one level above lib/).
SMOKE_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/.."

# Absolute path to the repository root, for reaching the helper scripts under scripts/.
REPO_ROOT="$(cd "$SMOKE_TESTS_DIR/../../.." && pwd)"

# The Zig psi the runner built for this run.
source "$REPO_ROOT/apps/cli-zig/test-cli-binaries.sh"

# The Zig CLI every test here runs, which the runner built for this run.
test_zig_cli_path > /dev/null || exit 1

# LAN pairing codes, allocated so a test cannot take one another run on the machine is using.
source "$REPO_ROOT/scripts/lib/test-lib.sh"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color
# Where this test keeps its fixtures, vault, config and scratch space. The orchestrator allocates a
# directory per test and passes it in; a test run straight from the command line inherits whatever is
# set, and otherwise gets a directory allocated for it, never one shared with another run.
export TEST_TMP_DIR="${TEST_TMP_DIR:-$(photosphere_test_temp_dir cli-test)}"

# The same directory again under Photosphere's own temp-directory setting, so the temporary files
# every psi process this test starts writes (the log directory among them) land inside this test's
# own directory rather than in a location shared with every other test on the machine.
export PHOTOSPHERE_TMP_DIR="$TEST_TMP_DIR"

# And the hash caches, which are not temporary files: they live with the user's own data so they
# outlive a restart, so pointing the temp directory at this test says nothing about where they go.
export PHOTOSPHERE_CACHE_DIR="$TEST_TMP_DIR/cache"

TEST_DB_DIR="$TEST_TMP_DIR/shared/test-db"
TEST_FILES_DIR="../../test"
MULTIPLE_IMAGES_DIR="../../test/multiple-files"
DUPLICATE_IMAGES_DIR="../../test/duplicate-images"

# Isolate the vault and config so tests don't pollute the user's real data.
export PHOTOSPHERE_VAULT_DIR="${TEST_TMP_DIR}/vault"
export PHOTOSPHERE_CONFIG_DIR="${TEST_TMP_DIR}/config"
export PHOTOSPHERE_STATE_DIR="${TEST_TMP_DIR}/state"
# And the data directory, which psi shares with the desktop app and resolves a relative database path or a short
# database name against (its dbs directory), so no test reads or writes the user's own or another test's databases.
export PHOTOSPHERE_DATA_DIR="${TEST_TMP_DIR}/data"
export PHOTOSPHERE_VAULT_TYPE="plaintext"

# Get test directory path for a given test number
get_test_dir() {
    local test_number="$1"
    echo "$TEST_TMP_DIR/$test_number"
}

# Get the Zig CLI command: the Zig port of psi (apps/cli-zig), which runs the ported commands. Built
# for this run into a directory of its own (see test-cli-binaries.sh), never the shared zig-out.
get_zig_cli_command() {
    test_zig_cli_path
}
# Track test results
TESTS_PASSED=0
TESTS_FAILED=0
FAILED_TESTS=()

cleanup_and_show_summary() {
    local exit_code=$?
    echo ""
    
    # Show final status message - this should be the last thing printed
    echo ""
    echo "============================================================================"
    echo "============================================================================"
    if [ $TESTS_FAILED -eq 0 ] && [ $exit_code -eq 0 ]; then
        echo -e "${GREEN}✓✓✓ ALL SMOKE TESTS PASSED ✓✓✓${NC}"
        echo -e "${GREEN}Tests Passed: $TESTS_PASSED${NC}"
    else
        echo -e "${RED}✗✗✗ SMOKE TESTS FAILED ✗✗✗${NC}"
        echo -e "${RED}Exit Code: $exit_code${NC}"
        if [ $TESTS_FAILED -gt 0 ]; then
            echo -e "${RED}Tests Failed: $TESTS_FAILED${NC}"
            if [ ${#FAILED_TESTS[@]} -gt 0 ]; then
                echo -e "${RED}Failed Tests:${NC}"
                for failed_test in "${FAILED_TESTS[@]}"; do
                    echo -e "${RED}  - $failed_test${NC}"
                done
            fi
        else
            echo -e "${RED}Test execution was aborted (likely due to an assertion failure)${NC}"
        fi
        if [ $TESTS_PASSED -gt 0 ]; then
            echo -e "${GREEN}Tests Passed: $TESTS_PASSED${NC}"
        fi
    fi
    echo "============================================================================"
    echo "============================================================================"
    
    # Exit with the appropriate code
    exit $exit_code
}

# Global variable to store which ImageMagick command to use
# Preserve parent-exported value; auto-detect if not set
if [ -z "${IMAGEMAGICK_IDENTIFY_CMD:-}" ]; then
    if command -v magick &>/dev/null; then
        IMAGEMAGICK_IDENTIFY_CMD="magick identify"
    elif command -v identify &>/dev/null; then
        IMAGEMAGICK_IDENTIFY_CMD="identify"
    else
        IMAGEMAGICK_IDENTIFY_CMD=""
    fi
fi

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

# Print test header with double-line format
print_test_header() {
    local test_number="$1"
    local test_name="$2"
    echo ""
    echo "============================================================================"
    echo "============================================================================"
    echo "=== TEST $test_number: $test_name ==="
    echo "============================================================================"
    echo "============================================================================"
}

log_success() {
    echo -e "${GREEN}[PASS]${NC} $1"
}

log_error() {
    echo -e "${RED}[FAIL]${NC} $1"
}

# Array to store test results with hashes
TEST_RESULTS=()

# Check that the leaf nodes of a database's files merkle tree are in sorted order
check_merkle_tree_order() {
    local db_dir="$1"
    local description="${2:-merkle tree}"
    
    if [ ! -f "$db_dir/.db/files.dat" ]; then
        return 0  # Tree doesn't exist, skip check
    fi
    
    local check_cmd="$(get_zig_cli_command) -q debug check-merkle-tree --db \"$db_dir\" --yes"
    local check_output
    local exit_code
    
    # Run the check command and capture output and exit code
    check_output=$(eval "$check_cmd" 2>&1)
    exit_code=$?
    
    if [ $exit_code -ne 0 ]; then
        log_error "Leaf nodes are not in sorted order for $description"
        log_error "Database: $db_dir"
        log_error "Command: $check_cmd"
        log_error "Exit code: $exit_code"
        echo "$check_output"
        exit 1
    fi
}

# Verify that aggregate root hashes match between original and replica
verify_root_hashes_match() {
    local original_dir="$1"
    local replica_dir="$2"
    local description="${3:-databases}"
    
    log_info "Verifying aggregate root hashes match for $description"
    
    # Get aggregate root hash (includes both files and BSON database merkle trees)
    local original_hash_output
    local replica_hash_output
    invoke_command "Get original aggregate root hash" "$(get_zig_cli_command) root-hash --db $original_dir --yes" 0 "original_hash_output"
    invoke_command "Get replica aggregate root hash" "$(get_zig_cli_command) root-hash --db $replica_dir --yes" 0 "replica_hash_output"
    
    local original_hash=$(echo "$original_hash_output" | tail -1 | tr -d '\n' | sed 's/\x1b\[[0-9;]*m//g' | xargs)
    local replica_hash=$(echo "$replica_hash_output" | tail -1 | tr -d '\n' | sed 's/\x1b\[[0-9;]*m//g' | xargs)
    
    if [ "$original_hash" = "$replica_hash" ]; then
        log_success "Aggregate root hashes match: $original_hash"
    else
        log_error "Aggregate root hashes do not match"
        log_error "Original hash: $original_hash"
        log_error "Replica hash: $replica_hash"
        
        # Show merkle trees for debugging
        log_info "Showing merkle trees for original database:"
        $(get_zig_cli_command) debug merkle-tree --db "$original_dir" --yes --records

        log_info "Showing merkle trees for replica database:"
        $(get_zig_cli_command) debug merkle-tree --db "$replica_dir" --yes --records
        
        exit 1
    fi
}

# Test counting functions - only increment once per test function
test_passed() {
    ((TESTS_PASSED++))
    
    # Capture database hash if database exists
    if [ -d "$TEST_DB_DIR" ] && [ -f "$TEST_DB_DIR/.db/files.dat" ]; then
        local hash_output
        if hash_output=$($(get_zig_cli_command) root-hash --db "$TEST_DB_DIR" --yes 2>/dev/null | tail -1 | tr -d '\n' | sed 's/\x1b\[[0-9;]*m//g' | xargs); then
            TEST_RESULTS+=("PASS:$hash_output")
        else
            TEST_RESULTS+=("PASS:hash_failed")
        fi
        
        # Check that merkle tree leaf nodes are in sorted order
        check_merkle_tree_order "$TEST_DB_DIR/.db/files.dat" "main database"
    fi
}

test_failed() {
    local test_name="${1:-unknown}"
    ((TESTS_FAILED++))
    FAILED_TESTS+=("$test_name")
    
    # Capture database hash if database exists
    if [ -d "$TEST_DB_DIR" ] && [ -f "$TEST_DB_DIR/.db/files.dat" ]; then
        local hash_output
        if hash_output=$($(get_zig_cli_command) root-hash --db "$TEST_DB_DIR" --yes 2>/dev/null | tail -1 | tr -d '\n' | sed 's/\x1b\[[0-9;]*m//g' | xargs); then
            TEST_RESULTS+=("FAIL:$test_name:$hash_output")
        else
            TEST_RESULTS+=("FAIL:$test_name:hash_failed")
        fi
    fi
    
    # Exit immediately on any test failure
    log_error "Test failed: $test_name - aborting test suite"
    exit 1
}

log_warning() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}


# Show test hash summary for local console output
# Check if a value matches expected value
expect_value() {
    local actual="$1"
    local expected="$2"
    local description="$3"
    
    if [ "$actual" = "$expected" ]; then
        log_success "$description: $actual"
        return 0
    else
        log_error "$description: expected $expected, got $actual"
        exit 1
    fi
}

# Parse a value from output and check if it matches expected value
#
# The label has to be present. parse_numeric returns its default of 0 when it finds no match, so an
# assertion expecting 0 used to pass just as readily against output that never mentioned the label at
# all: twenty assertions of the form expect_output_value "$output" "Removed:" "0" would not have
# noticed the CLI dropping, renaming or failing to print that line. Checking for the label first
# turns "the number is not there" into a failure instead of a zero.
expect_output_value() {
    local output="$1"
    local pattern="$2"
    local expected="$3"
    local description="$4"

    if ! echo "$output" | grep -q "$pattern"; then
        log_error "$description: the output contains no '$pattern' line, so there is no value to check"
        echo "$output"
        exit 1
    fi

    local actual=$(parse_numeric "$output" "$pattern")
    expect_value "$actual" "$expected" "$description"
}

# Check if output contains expected string pattern
expect_output_string() {
    local output="$1"
    local pattern="$2"
    local description="$3"
    local should_contain="${4:-true}"
    
    if [ "$should_contain" = "true" ]; then
        if echo "$output" | grep -q "$pattern"; then
            log_success "$description"
            return 0
        else
            log_error "$description (pattern '$pattern' not found in output)"
            exit 1
        fi
    else
        if echo "$output" | grep -q "$pattern"; then
            log_error "$description (pattern '$pattern' should not be in output)"
            exit 1
        else
            log_success "$description"
            return 0
        fi
    fi
}

# Parse a numeric value from output based on a pattern
#
# A pattern that is not in the output is answered with the given default, and with nothing at all when
# no default was given. It used to answer 0 either way, and 0 is a number a test will happily compare
# against: "the summary line is missing from what we captured" was reported as "the app enumerated 0
# objects", and that description sent three separate investigations at S3 when the fault was a command
# losing the end of its own output. A caller that wants 0 for an absent pattern says so by passing it.
parse_numeric() {
    local output="$1"
    local pattern="$2"
    local default_given=0
    local default_value=""
    if [ "$#" -ge 3 ]; then
        default_given=1
        default_value="$3"
    fi

    local clean_output="$output"
    
    # Escape special regex characters in the pattern - but keep parentheses as literals
    local escaped_pattern=$(echo "$pattern" | sed 's/[[\.*^$+?{|]/\\&/g')
    
    # Try to extract numeric value in different positions relative to pattern
    local value=""
    
    # First try: number follows pattern (e.g., "Total files: 15")
    value=$(echo "$clean_output" | sed -n "s/.*${escaped_pattern}[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -1)
    
    # If not found, try: number precedes pattern (e.g., "15 files added")
    if [ -z "$value" ]; then
        value=$(echo "$clean_output" | sed -n "s/.*\([0-9][0-9]*\)[[:space:]]*${escaped_pattern}.*/\1/p" | head -1)
    fi
    
    if [ -n "$value" ]; then
        echo "$value"
        return 0
    fi

    if [ "$default_given" -eq 1 ]; then
        echo "$default_value"
        return 0
    fi

    # To stderr, and nothing to stdout: this runs inside a command substitution, so anything said on
    # stdout would be captured as the answer, and an `exit` here would end only the subshell.
    {
        echo -e "${RED}[FAIL]${NC} No number could be read for '$pattern', which is not in the output."
        echo "  The last few lines of what was searched:"
        echo "$clean_output" | tail -5 | sed 's/^/    /'
    } >&2
    return 1
}

# Validate that a file is a valid image with expected mime type
expect_image() {
    local file_path="$1"
    local expected_mime="$2"
    local description="$3"
    
    if [ ! -f "$file_path" ]; then
        log_error "$description: File not found: $file_path"
        exit 1
    fi
    
    # Use ImageMagick to get format and validate the image
    local format_output
    local magick_error
    local full_command="$IMAGEMAGICK_IDENTIFY_CMD -format \"%m\" \"$file_path\""
    # The format is read from identify's standard output only. Its warnings go to standard error, and are kept apart so they
    # are shown when the check fails: ImageMagick 7.1.2-35 prints "ParseError missing >" for valid XMP holding a "/" inside
    # rdf:Seq, and merged into the output it turned "JPEG" into an unknown format.
    local magick_error_file
    magick_error_file=$(mktemp)
    format_output=$(eval "$full_command" 2>"$magick_error_file")
    local exit_code=$?
    magick_error=$(cat "$magick_error_file")
    rm -f "$magick_error_file"

    if [ $exit_code -ne 0 ] || [ -z "$format_output" ]; then
        log_error "$description: ImageMagick validation failed - corrupt or invalid image at $file_path"
        echo "Failed command: $full_command"
        echo "ImageMagick output:"
        echo "$format_output"
        echo "ImageMagick errors:"
        echo "$magick_error"
        exit 1
    fi
    
    # Convert ImageMagick format to mime type
    local mime_type=""
    case "$format_output" in
        "JPEG") mime_type="image/jpeg" ;;
        "PNG") mime_type="image/png" ;;
        "WEBP") mime_type="image/webp" ;;
        "GIF") mime_type="image/gif" ;;
        "TIFF") mime_type="image/tiff" ;;
        "BMP") mime_type="image/bmp" ;;
        *) mime_type="image/unknown" ;;
    esac

    # Check if mime type matches expected
    if [ "$mime_type" != "$expected_mime" ]; then
        log_error "$description: Wrong mime type - expected $expected_mime, got $mime_type (format: $format_output) at $file_path"
        echo "ImageMagick errors:"
        echo "$magick_error"
        exit 1
    fi
    
    log_success "$description: Valid $mime_type"
    return 0
}

# Validate that a file is a valid video with expected mime type
expect_video() {
    local file_path="$1"
    local expected_mime="$2"
    local description="$3"
    
    if [ ! -f "$file_path" ]; then
        log_error "$description: File not found: $file_path"
        exit 1
    fi
    
    # Use ffprobe to get format and validate the video
    local ffprobe_output
    local format_command="ffprobe -v quiet -show_format -show_entries format=format_name \"$file_path\""
    ffprobe_output=$(eval "$format_command" 2>&1)
    local exit_code=$?
    
    if [ $exit_code -ne 0 ]; then
        log_error "$description: ffprobe validation failed - not a valid video file at $file_path"
        echo "Failed command: $format_command"
        echo "ffprobe output:"
        echo "$ffprobe_output"
        exit 1
    fi
    
    local format_output=$(echo "$ffprobe_output" | grep "format_name=" | cut -d'=' -f2)
    if [ -z "$format_output" ]; then
        log_error "$description: ffprobe validation failed - no format found at $file_path"
        echo "Failed command: $format_command"
        echo "ffprobe output:"
        echo "$ffprobe_output"
        exit 1
    fi
    
    # Check that it has a video stream
    local stream_output
    local stream_command="ffprobe -v error -show_entries stream=codec_type -of default=noprint_wrappers=1:nokey=1 \"$file_path\""
    stream_output=$(eval "$stream_command" 2>&1)
    exit_code=$?
    
    if [ $exit_code -ne 0 ] || ! echo "$stream_output" | grep -q "video"; then
        log_error "$description: ffprobe validation failed - no video stream found at $file_path"
        echo "Failed command: $stream_command"
        echo "ffprobe stream output:"
        echo "$stream_output"
        exit 1
    fi
    
    # Convert ffprobe format to mime type
    local mime_type=""
    case "$format_output" in
        *"mp4"*) mime_type="video/mp4" ;;
        *"mov"*) mime_type="video/quicktime" ;;
        *"avi"*) mime_type="video/x-msvideo" ;;
        *"mkv"*) mime_type="video/x-matroska" ;;
        *"webm"*) mime_type="video/webm" ;;
        *"flv"*) mime_type="video/x-flv" ;;
        *) mime_type="video/unknown" ;;
    esac
    
    # Check if mime type matches expected
    if [ "$mime_type" != "$expected_mime" ]; then
        log_error "$description: Wrong mime type - expected $expected_mime, got $mime_type (format: $format_output) at $file_path"
        exit 1
    fi
    
    log_success "$description: Valid $mime_type"
    return 0
}

# Validate assets added to the database
validate_database_assets() {
    local db_dir="$1"
    local source_file="$2"
    local expected_mime="$3"
    local asset_type="$4"  # "image" or "video"
    local add_output="$5"  # CLI output from add command
    
    # Extract asset ID from the verbose CLI output (path in output may be absolute, so match "Added file" and "with ID" only)
    local asset_id=$(echo "$add_output" | grep "Added file.*to the database with ID" | sed -n 's/.*with ID "\([^"]*\)".*/\1/p' | head -1)
    if [ -z "$asset_id" ]; then
        # Try to extract from "matches existing records" line for files already in database
        # The UUID is on the next line after "matches existing records:"
        asset_id=$(echo "$add_output" | grep -A 1 "matches existing records:" | tail -1 | sed 's/^[[:space:]]*//' | head -1)
    fi
    if [ -z "$asset_id" ]; then
        log_error "Failed to extract asset ID for $source_file from CLI output"
        log_error "Full CLI output:"
        echo "$add_output"
        exit 1
    fi
    
    log_info "Validating $asset_type assets for asset ID: $asset_id..."
    
    # Find the asset file using the asset ID
    local asset_file="$db_dir/asset/$asset_id"
    if [ ! -f "$asset_file" ]; then
        log_error "Asset file not found in database for asset ID: $asset_id"
        exit 1
    fi
    
    # Validate the main asset
    if [ "$asset_type" = "image" ]; then
        expect_image "$asset_file" "$expected_mime" "Original $asset_type asset (expected: $expected_mime)"
        
        # Check for display version (always JPEG)
        local display_file="$db_dir/display/$asset_id"
        if [ -f "$display_file" ]; then
            expect_image "$display_file" "image/jpeg" "Display version of $asset_type asset (expected: image/jpeg)"
        fi
        
        # Check for thumbnail (always JPEG)
        local thumb_file="$db_dir/thumb/$asset_id"
        if [ -f "$thumb_file" ]; then
            expect_image "$thumb_file" "image/jpeg" "Thumbnail version of $asset_type asset (expected: image/jpeg)"
        fi
    elif [ "$asset_type" = "video" ]; then
        expect_video "$asset_file" "$expected_mime" "Original $asset_type asset (expected: $expected_mime)"
        
        # Check for video thumbnail (should be a JPEG image)
        local thumb_file="$db_dir/thumb/$asset_id"
        if [ -f "$thumb_file" ]; then
            expect_image "$thumb_file" "image/jpeg" "Thumbnail of $asset_type asset (expected: image/jpeg)"
        fi
    fi
    
    log_success "All $asset_type assets validated successfully"
}


# Unified command invocation function
invoke_command() {
    local description="$1"
    local command="$2"
    local expected_exit_code="${3:-0}"
    local output_var_name="${4:-}"
    
    log_info "Running: $description"
    echo ""
    echo -e "${YELLOW}NODE_ENV:${NC} ${NODE_ENV:-'(not set)'}"
    echo -e "${YELLOW}Command:${NC}"
    echo -e "${BLUE}$command${NC}"
    echo ""
    
    # For macOS, check if binary exists and is executable
    if [[ "$OSTYPE" == "darwin"* ]] && [[ "$command" == *"psi"* ]]; then
        local binary_path=$(echo "$command" | awk '{print $1}')
        if [ -f "$binary_path" ]; then
            log_info "Binary exists at: $binary_path"
            file "$binary_path" || true
            log_info "Binary permissions: $(ls -la "$binary_path")"
        fi
    fi
    
    local command_output=""
    local actual_exit_code=0
    
    # Ensure NODE_ENV is passed to the command - force it to testing for deterministic UUIDs
    local env_prefix="NODE_ENV=testing "
    local full_command="$env_prefix$command"
    
    if [ -n "$output_var_name" ]; then
        # Capture output and display it, ensuring all output is visible
        # Execute command and capture both output and exit code properly
        command_output=$(eval "$full_command" 2>&1)
        actual_exit_code=$?
        # Display the output after capturing it
        echo ">>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>"
        echo "$command_output"
        echo "<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<"
        
        # Store output in caller's variable
        eval "$output_var_name=\"\$command_output\""
    else
        # Execute without capturing output
        echo ">>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>>"
        eval "$full_command"
        actual_exit_code=$?
        echo "<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<<"
    fi
    
    # Check exit code and log results
    if [ $actual_exit_code -eq $expected_exit_code ]; then
        if [ $expected_exit_code -eq 0 ]; then
            log_success "$description"
            
            # Print root hash after successful psi commands that might affect the database. Not after a
            # verify_database (which sets SKIP_ROOT_HASH_PRINT), which reads the database and changes
            # nothing, so the hash would be the one printed after the step it checks.
            if [[ "$command" == *"psi"* ]] && [ "${SKIP_ROOT_HASH_PRINT:-}" != "true" ]; then
                # Extract database path from command
                local db_path=""
                if [[ "$command" == *"--db "* ]]; then
                    db_path=$(echo "$command" | sed -n 's/.*--db \([^ ]*\).*/\1/p')
                elif [ -n "$TEST_DB_DIR" ]; then
                    db_path="$TEST_DB_DIR"
                fi
                
                # Check if database exists and print root hash
                if [ -n "$db_path" ] && [ -d "$db_path" ] && [ -f "$db_path/.db/files.dat" ]; then
                    echo ""
                    echo -e "[@@@@@@] ${YELLOW}[ROOT-HASH]${NC} $($(get_zig_cli_command) root-hash --db "$db_path" --yes 2>/dev/null || echo "N/A")"
                    echo ""
                fi
            fi
        else
            log_success "$description (expected failure with exit code $actual_exit_code)"
        fi
        return 0
    else
        if [ $expected_exit_code -eq 0 ]; then
            log_error "$description (exit code: $actual_exit_code)"
            # Special handling for macOS illegal instruction error
            if [ $actual_exit_code -eq 132 ] && [[ "$OSTYPE" == "darwin"* ]]; then
                log_error "Illegal instruction error on macOS - binary may be compiled for wrong architecture"
            fi
        else
            log_error "$description (expected failure but command succeeded)"
        fi
        exit 1  # Exit immediately on failure
    fi
}

# Runs psi verify on a database the Zig CLI has just created or modified, and fails the test unless it
# passes, so the integrity of every database the tests write is checked. Any further arguments (a
# --key) go to verify.
# Usage: verify_database <database> [verify arguments...]
verify_database() {
    local database_dir="$1"
    shift
    local verify_arguments=""
    if [ $# -gt 0 ]; then
        verify_arguments="$(printf ' %q' "$@")"
    fi
    # verify takes deterministic test UUIDs for its tasks from a counter of its own, so checking a
    # database does not move the ids the next command under test hands out, which the tests assert on.
    local verify_counter_dir="$TEST_TMP_DIR/verify-uuid-counter"
    mkdir -p "$verify_counter_dir"
    SKIP_ROOT_HASH_PRINT=true invoke_command "Verify $database_dir" "TEST_TMP_DIR=\"$verify_counter_dir\" $(get_zig_cli_command) verify --db \"$database_dir\"$verify_arguments --yes"
}


# Check if a directory/file exists
check_exists() {
    local path="$1"
    local description="$2"
    
    if [ -e "$path" ]; then
        log_success "$description exists: $path"
        return 0
    else
        log_error "$description missing: $path"
        exit 1  # Exit immediately on failure
    fi
}

# Check if a directory is empty
check_empty() {
    local path="$1"
    local description="$2"
    
    if [ -z "$(ls -A "$path" 2>/dev/null)" ]; then
        log_success "$description is empty: $path"
        return 0
    else
        log_error "$description is not empty: $path"
        exit 1  # Exit immediately on failure
    fi
}

# Count files in summary output
count_files_in_summary() {
    local summary_output="$1"
    # Extract number from summary output like "1 files in database"
    echo "$summary_output" | grep -o '[0-9]\+ files' | grep -o '[0-9]\+' | head -1
}

# Detect platform and set build command
detect_platform() {
    case "$(uname -s)" in
        Linux*)     echo "linux";;
        Darwin*)    echo "mac";;
        CYGWIN*|MINGW*|MSYS*) echo "win";;
        *)          echo "linux";;  # Default to linux
    esac
}

# Detect architecture
detect_architecture() {
    case "$(uname -m)" in
        x86_64|amd64)    echo "x64";;
        arm64|aarch64)   echo "arm64";;
        *)               echo "x64";;  # Default to x64
    esac
}

# Cross-platform tree command
show_tree() {
    local directory="$1"
    local platform=$(detect_platform)
    
    log_info "Attempting to show directory structure for: $directory"
    
    # Try different tree command approaches
    if command -v tree &> /dev/null; then
        case "$platform" in
            "win")
                # Windows tree command syntax: tree [path] [options]
                # Try different Windows tree syntaxes
                if tree /f /a "$directory" 2>/dev/null; then
                    log_info "Used Windows tree command: tree /f /a $directory"
                elif cmd //c tree "$directory" //f //a 2>/dev/null; then
                    log_info "Used Windows tree via cmd: tree $directory //f //a"
                elif cmd //c tree "$directory" /f /a 2>/dev/null; then
                    log_info "Used Windows tree via cmd: tree $directory /f /a"
                else
                    # Fall back to Unix-style tree (if installed via chocolatey)
                    log_info "Windows tree failed, trying Unix-style tree"
                    tree "$directory" 2>/dev/null || {
                        log_warning "tree command failed, using ls -la instead"
                        ls -la "$directory"
                    }
                fi
                ;;
            *)
                # Linux/macOS tree command
                log_info "Using Unix-style tree command"
                tree "$directory" 2>/dev/null || {
                    log_warning "tree command failed, using ls -la instead"
                    ls -la "$directory"
                }
                ;;
        esac
    else
        log_warning "tree command not available, using ls -la instead"
        ls -la "$directory"
    fi
}

# Seeds one secret into the plaintext vault's single vault.json file, which holds every secret keyed
# by its name. The name goes into a JSON key, so a colon, slash or space in it needs no encoding.
# The merge is a read-modify-write, so seeding a second secret keeps the first. An absent vault file
# starts from an empty object, and a vault file that does not parse fails the test outright rather
# than being silently replaced with a fresh one.
# Usage: seed_vault_secret "shared:abc123" "s3-credentials" '{"region":"us-east-1",...}'
seed_vault_secret() {
    local secret_name="$1"
    local secret_type="$2"
    local secret_value="$3"

    mkdir -p "$PHOTOSPHERE_VAULT_DIR"
    local vault_file="${PHOTOSPHERE_VAULT_DIR}/vault.json"
    if [ ! -f "$vault_file" ]; then
        printf '%s' '{}' > "$vault_file"
    fi

    # jq --arg passes each value in as data, never as text spliced into a template, so a name or
    # value containing a quote, a backslash or a newline is escaped by jq rather than becoming
    # syntax. jq prints a trailing newline the vault's own writer does not, so printf strips it.
    local merged
    if ! merged=$(jq -c --arg name "$secret_name" --arg type "$secret_type" --arg value "$secret_value" \
        '. + {($name): {name: $name, type: $type, value: $value}}' "$vault_file"); then
        log_error "Vault file $vault_file is not valid JSON"
        return 1
    fi
    printf '%s' "$merged" > "$vault_file"
    chmod 600 "$vault_file"
}

# Starts the local MinIO S3 emulator in the given state directory and reads back what it bound.
#
# On return S3_EMULATOR_PORT, S3_EMULATOR_BUCKET, S3_EMULATOR_ACCESS_KEY and S3_EMULATOR_SECRET_KEY
# are exported (from the emulator's own env file), along with S3_ENDPOINT, the http:// URL the CLI
# reaches it at. The endpoint is addressed by IP, never "localhost": without path-style addressing
# the SDK puts the bucket into the hostname, which on a machine that resolves *.localhost reaches the
# server but names no bucket, so the database reads back empty instead of failing.
#
# A failure to start is fatal: an S3 test that cannot get a server must fail, never skip.
# Usage: start_s3_emulator <state-dir>
start_s3_emulator() {
    local state_dir="$1"

    mkdir -p "$state_dir"
    if ! (cd "$REPO_ROOT" && bun run s3-emulator start "$state_dir"); then
        log_error "Could not start the local S3 emulator"
        exit 1
    fi
    # shellcheck disable=SC1090
    source "$state_dir/env"
    export S3_ENDPOINT="http://127.0.0.1:$S3_EMULATOR_PORT"
    log_info "S3 emulator at $S3_ENDPOINT, bucket $S3_EMULATOR_BUCKET"
}

# Stops the S3 emulator recorded in the given state directory. Never fails, including when nothing
# was ever started, so it is safe in an unconditional trap.
# Usage: stop_s3_emulator <state-dir>
stop_s3_emulator() {
    local state_dir="$1"
    (cd "$REPO_ROOT" && bun run s3-emulator stop "$state_dir") >/dev/null 2>&1 || true
    return 0
}

# Exports the emulator's credentials as the AWS_* variables the CLI falls back to when the database
# entry names no vault secret. This is the "point the CLI at a bucket" path a user takes with a
# self-hosted server. The endpoint goes in AWS_ENDPOINT_URL, the name the AWS CLI reads too, so `aws`
# reaches the same bucket from the same shell. Requires start_s3_emulator to have run first.
export_s3_env_credentials() {
    export AWS_ACCESS_KEY_ID="$S3_EMULATOR_ACCESS_KEY"
    export AWS_SECRET_ACCESS_KEY="$S3_EMULATOR_SECRET_KEY"
    export AWS_ENDPOINT_URL="$S3_ENDPOINT"
    export AWS_REGION="us-east-1"
}

# Writes the emulator's credentials into the vault as an s3-credentials secret, which is the
# credential path the desktop and mobile apps actually use. Requires start_s3_emulator to have run.
# Usage: seed_s3_vault_secret <secret-name>
seed_s3_vault_secret() {
    local secret_name="$1"

    seed_vault_secret "$secret_name" "s3-credentials" \
        "{\"region\":\"us-east-1\",\"accessKeyId\":\"$S3_EMULATOR_ACCESS_KEY\",\"secretAccessKey\":\"$S3_EMULATOR_SECRET_KEY\",\"endpoint\":\"$S3_ENDPOINT\"}"
}

#
# Returns 0 when the given database path is a plain local directory, which is the only kind that can
# be produced by copying one.
#
# The S3 tests pass their path with the quotes still around it, because invoke_command evals what it
# is given, so those are stripped before the scheme is looked at.
# Usage: is_local_db_path <db-path>
#
is_local_db_path() {
    local db_path="$1"
    db_path="${db_path#\"}"
    db_path="${db_path%\"}"
    case "$db_path" in
        s3:*|fs:*)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

#
# Creates a database holding the 5 standard test files (PNG, JPG, MP4, 2 from multiple-files).
#
# A copy of the run's prebuilt fixture when there is one, because 18 tests each spent about 5 seconds
# building the identical 7.5MB database and copying it takes under a second. PHOTOSPHERE_SMOKE_FIXTURE_5_FILES
# names the directory the runner built it in, holding the database at db/ and the UUID counter beside
# it.
#
# The counter is copied with it, and that is not tidiness. TestUuidGenerator counts from zero per
# TEST_TMP_DIR, so a test that copied the fixture and then added an asset would be handed counter 1
# again and mint a UUID the copied database already contains.
#
# Falls back to building the database when there is no fixture (a single test run from the command
# line) or when the destination is not a local directory (the S3 tests, whose database lives in a
# bucket and cannot be copied into place).
# Usage: create_db_with_5_files <db-path>
#
create_db_with_5_files() {
    local db_dir="$1"
    if [ -n "${PHOTOSPHERE_SMOKE_FIXTURE_5_FILES:-}" ] && [ -d "${PHOTOSPHERE_SMOKE_FIXTURE_5_FILES:-}/db" ] && is_local_db_path "$db_dir"; then
        log_info "Copying the prebuilt five-file database from $PHOTOSPHERE_SMOKE_FIXTURE_5_FILES"
        mkdir -p "$(dirname "$db_dir")"
        cp -r "$PHOTOSPHERE_SMOKE_FIXTURE_5_FILES/db" "$db_dir"
        mkdir -p "$TEST_TMP_DIR"
        cp "$PHOTOSPHERE_SMOKE_FIXTURE_5_FILES/photosphere-test-uuid-counter" "$TEST_TMP_DIR/photosphere-test-uuid-counter"
        return 0
    fi

    invoke_command "Initialize database" "$(get_zig_cli_command) init --db $db_dir --yes"
    verify_database "$db_dir"
    populate_db_with_5_files "$db_dir"
}

# Populate a pre-initialized database with the 5 standard test files (PNG, JPG, MP4, 2 from multiple-files).
populate_db_with_5_files() {
    local db_dir="$1"
    invoke_command "Add PNG file" "$(get_zig_cli_command) add --db $db_dir $TEST_FILES_DIR/test.png --yes"
    verify_database "$db_dir"
    invoke_command "Add JPG file" "$(get_zig_cli_command) add --db $db_dir $TEST_FILES_DIR/test.jpg --yes"
    verify_database "$db_dir"
    invoke_command "Add MP4 file" "$(get_zig_cli_command) add --db $db_dir $TEST_FILES_DIR/multiple-files/test.mp4 --yes"
    verify_database "$db_dir"
    if [ -d "$MULTIPLE_IMAGES_DIR" ]; then
        invoke_command "Add multiple images" "$(get_zig_cli_command) add --db $db_dir $MULTIPLE_IMAGES_DIR/ --yes"
        verify_database "$db_dir"
    fi
}

# Writes databases.toml directly from a JSON list of database entries. Each entry takes name, path
# and optionally description, origin, s3Key, encryptionKey and geocodingKey, written under the keys
# the CLI writes them under. The strings are written as JSON strings, whose escapes are also TOML's.
# Usage: seed_databases_config '[{"name":"my-photos","description":"","path":"/tmp/db"}]'
seed_databases_config() {
    local databases_json="$1"

    mkdir -p "$PHOTOSPHERE_CONFIG_DIR"
    echo "$databases_json" | jq -j '
        (map(
            "\n[[databases]]\n"
            + ([
                ["name", .name],
                ["description", (.description // "")],
                ["path", .path],
                ["origin", .origin],
                ["s3_key", .s3Key],
                ["encryption_key", .encryptionKey],
                ["geocoding_key", .geocodingKey]
            ]
            | map(select(.[1] != null) | "\(.[0]) = \(.[1] | tojson)\n")
            | add)
        ) | add // "")
    ' > "${PHOTOSPHERE_CONFIG_DIR}/databases.toml"
}

# Writes a PNG of random size (100 to 299 pixels a side) filled with one random colour, so every call
# produces a file whose content differs from the last. Uses ImageMagick 7's magick where it exists and
# ImageMagick 6's convert otherwise. Logs and returns 1 when ImageMagick fails or neither is present.
# Usage: generate_png_file <file path>
generate_png_file() {
    local file_path="$1"
    local width=$((100 + RANDOM % 200))
    local height=$((100 + RANDOM % 200))
    local red=$((RANDOM % 256))
    local green=$((RANDOM % 256))
    local blue=$((RANDOM % 256))

    # Determine which ImageMagick command to use
    local imagemagick_cmd=""
    if command -v magick &> /dev/null; then
        imagemagick_cmd="magick"
    elif command -v convert &> /dev/null; then
        imagemagick_cmd="convert"
    fi

    # Generate a random colored PNG using ImageMagick
    $imagemagick_cmd -size ${width}x${height} "xc:rgb($red,$green,$blue)" "$file_path"

    if [ $? -ne 0 ]; then
        log_error "Failed to generate PNG file: $file_path"
        return 1
    fi

    return 0
}

#
# Makes a directory of small photos that each have content of their own, named photo-1.jpeg upwards. The importer adds a file's content
# once, so each copy has its number appended after the end of the JPEG data, which changes its hash and not its image.
# Usage: make_distinct_photos <dir> <count>
#
make_distinct_photos() {
    local photos_dir="$1"
    local photo_count="$2"
    mkdir -p "$photos_dir" || exit 1
    local photo_number
    for photo_number in $(seq 1 "$photo_count"); do
        cp "$MULTIPLE_IMAGES_DIR/test-1.jpeg" "$photos_dir/photo-$photo_number.jpeg" || exit 1
        printf '%s' "$photo_number" >> "$photos_dir/photo-$photo_number.jpeg" || exit 1
    done
}
