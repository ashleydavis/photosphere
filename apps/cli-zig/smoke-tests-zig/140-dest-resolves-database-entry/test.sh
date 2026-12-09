#!/bin/bash
DESCRIPTION="Resolve --dest by database entry name and linked encryption key"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../lib/common.sh"
trap cleanup_and_show_summary EXIT

test_dest_resolves_database_entry() {
    local test_number="$1"
    print_test_header "$test_number" "DEST RESOLVES DATABASE ENTRY"

    local test_dir="$TEST_TMP_DIR/dest-resolve"
    local source_dir="$test_dir/source"
    local dest_dir="$test_dir/dest"
    local key_name="dest-resolve-key"
    local shared_key_name="enc0140"
    local entry_name="dest-entry"

    mkdir -p "$test_dir"

    # The source database, with a file the sync can bring over.
    invoke_command "Init source database" "$(get_zig_cli_command) init --db \"$source_dir\" --yes" 0
    invoke_command "Add PNG to source database" "$(get_zig_cli_command) add --db \"$source_dir\" \"$TEST_FILES_DIR/test.png\" --yes" 0
    verify_database "$source_dir"

    # The destination is the same database as the source, so the sync accepts the pair. It is encrypted
    # with a key that is removed from the vault afterwards, so only the key linked to the database entry
    # can open it.
    local source_id_output
    invoke_command "Get source database ID" "$(get_zig_cli_command) database-id --db \"$source_dir\" --yes" 0 "source_id_output"
    local source_id
    source_id=$(echo "$source_id_output" | tail -1 | tr -d '\n' | sed 's/\x1b\[[0-9;]*m//g' | xargs)
    invoke_command "Init encrypted destination database" "$(get_zig_cli_command) init --db \"$dest_dir\" --key \"$key_name\" --generate-key --database-id \"$source_id\" --yes" 0
    verify_database "$dest_dir" --key "$key_name"

    local cli_vault_file="${PHOTOSPHERE_VAULT_DIR}/vault.json"
    local key_value
    key_value=$(jq -j --arg name "$key_name" '.[$name].value' "$cli_vault_file")
    seed_vault_secret "$shared_key_name" "encryption-key" "$key_value"

    invoke_command "Remove the original destination key from the vault" "$(get_zig_cli_command) secrets remove --name \"$key_name\" --yes" 0

    # Register the destination under a name that differs from its path, with the shared key linked.
    seed_databases_config "[{\"name\":\"$entry_name\",\"description\":\"\",\"path\":\"$dest_dir\",\"encryptionKey\":\"$shared_key_name\"}]"

    # The entry name must resolve to the entry's path, and the linked key must be used with no --dest-key.
    local by_name_output
    invoke_command "Sync with --dest naming the entry" "$(get_zig_cli_command) sync --db \"$source_dir\" --dest \"$entry_name\" --yes" 0 "by_name_output"
    expect_output_string "$by_name_output" "$dest_dir" "The sync target is the entry's path"
    expect_output_string "$by_name_output" "Sync completed successfully" "The sync through the entry name completed"
    verify_database "$dest_dir" --key "$shared_key_name"
    verify_database "$source_dir"

    # The entry's path must use the linked key too, without asking for one.
    invoke_command "Add JPG to source database" "$(get_zig_cli_command) add --db \"$source_dir\" \"$TEST_FILES_DIR/test.jpg\" --yes" 0
    local by_path_output
    invoke_command "Sync with --dest naming the entry's path" "$(get_zig_cli_command) sync --db \"$source_dir\" --dest \"$dest_dir\" --yes" 0 "by_path_output"
    expect_output_string "$by_path_output" "Sync completed successfully" "The sync through the entry's path completed"

    # A value that names no entry is treated as a path, exactly as before.
    local unknown_name="no-such-dest-entry"
    local unknown_output
    invoke_command "Sync with --dest naming no entry fails as a missing path" "$(get_zig_cli_command) sync --db \"$source_dir\" --dest \"$unknown_name\" --yes" 1 "unknown_output"
    expect_output_string "$unknown_output" "No database found at: $unknown_name" "The unknown name is treated as a path"

    test_passed
}

test_dest_resolves_database_entry "${1:-140}"
