#!/usr/bin/env bash
set -euo pipefail

#
# Read-only CSV report of filesystem metadata and merkle tree leaf metadata.
# The only psi command used is `psi debug merkle-tree --leaf-details`.
#

usage() {
    echo "Usage: $0 <database-directory> [output-csv-file]" >&2
}

if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    usage
    exit 2
fi

database="${1%/}"
output_csv="${2:-}"

if [ ! -d "$database" ]; then
    echo "Database directory not found: $database" >&2
    exit 1
fi

tree_output="$(psi debug merkle-tree --db "$database" --yes --leaf-details)"

declare -A tree_size_by_path=()
declare -A tree_modified_ms_by_path=()
declare -A tree_hash_by_path=()

while IFS= read -r line; do
    case "$line" in
        "LEAF"$'\t'*)
            IFS=$'\t' read -r _ path tree_size tree_modified_ms tree_hash <<< "$line"
            tree_size_by_path["$path"]="$tree_size"
            tree_modified_ms_by_path["$path"]="$tree_modified_ms"
            tree_hash_by_path["$path"]="$tree_hash"
            ;;
    esac
done <<< "$tree_output"

if [ -n "$output_csv" ]; then
    exec > "$output_csv"
fi

printf 'path,file_size,file_modified,tree_size,tree_modified,size_matches,date_matches,in_merkle_tree,tree_hash\n'

while IFS= read -r -d '' file; do
    relative_path="${file#"$database"/}"
    file_size="$(stat -c '%s' "$file")"
    file_time_raw="$(stat -c '%y' "$file")"
    file_modified="$(date -u -d "$file_time_raw" '+%Y-%m-%dT%H:%M:%S.%3NZ')"
    file_modified_ms="$(date -u -d "$file_time_raw" '+%s%3N')"

    tree_size="${tree_size_by_path[$relative_path]:-}"
    tree_modified=""
    tree_modified_ms="${tree_modified_ms_by_path[$relative_path]:-}"
    tree_hash="${tree_hash_by_path[$relative_path]:-}"
    in_merkle_tree="no"
    if [ -n "$tree_hash" ]; then
        in_merkle_tree="yes"
        tree_seconds=$((tree_modified_ms / 1000))
        tree_milliseconds=$((tree_modified_ms % 1000))
        tree_modified="$(date -u -d "@$tree_seconds" '+%Y-%m-%dT%H:%M:%S')"
        tree_modified="$(printf '%s.%03dZ' "$tree_modified" "$tree_milliseconds")"
    fi

    size_matches="no"
    date_matches="no"
    if [ "$in_merkle_tree" = "yes" ]; then
        if [ "$file_size" = "$tree_size" ]; then
            size_matches="yes"
        fi
        if [ "$file_modified_ms" = "$tree_modified_ms" ]; then
            date_matches="yes"
        fi
    fi

    csv_path="\"${relative_path//\"/\"\"}\""
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$csv_path" \
        "$file_size" \
        "$file_modified" \
        "$tree_size" \
        "$tree_modified" \
        "$size_matches" \
        "$date_matches" \
        "$in_merkle_tree" \
        "$tree_hash"
done < <(find "$database" -type f ! -path "$database/.db/*" -print0 | sort -z)
