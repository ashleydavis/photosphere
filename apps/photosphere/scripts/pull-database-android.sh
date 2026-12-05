#!/usr/bin/env bash

# Pulls a local Photosphere database off a connected Android mobile or emulator into a local directory so psi can inspect, verify and compare it. See pull-database-android.md.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/android-common.sh"
source "$PHOTOSPHERE_ANDROID_TOOLS_DIR/emulator-config.sh"

adb_command="$ANDROID_HOME/platform-tools/adb"
app_id="$PHOTOSPHERE_ANDROID_APP_ID"

usage="Usage: pull-database-android.sh [--target <adb serial>] [--out <directory>] <database | serial/database> | --list"
serial="${PHOTOSPHERE_ANDROID_TARGET:-}"
out_dir=""
list_only="false"
target_arg=""

while [ $# -gt 0 ]; do
    case "$1" in
        --target)
            if [ $# -lt 2 ]; then
                echo "$usage" >&2
                exit 2
            fi
            serial="$2"
            shift 2
            ;;
        --out)
            if [ $# -lt 2 ]; then
                echo "$usage" >&2
                exit 2
            fi
            out_dir="$2"
            shift 2
            ;;
        --list)
            list_only="true"
            shift
            ;;
        -h|--help)
            echo "$usage"
            exit 0
            ;;
        -*)
            echo "$usage" >&2
            exit 2
            ;;
        *)
            if [ -n "$target_arg" ]; then
                echo "$usage" >&2
                exit 2
            fi
            target_arg="$1"
            shift
            ;;
    esac
done

# Prints a short human-readable label for a connected Android serial (model for physical mobiles, AVD name for emulators).
device_label() {
    local dev_serial="$1"
    local label=""
    case "$dev_serial" in
        emulator-*)
            label="$("$adb_command" -s "$dev_serial" emu avd name 2>/dev/null | head -1 | tr -d '\r' || true)"
            ;;
        *)
            label="$("$adb_command" -s "$dev_serial" shell getprop ro.product.model 2>/dev/null | tr -d '\r' || true)"
            ;;
    esac
    if [ -n "$label" ]; then
        printf '%s (%s)' "$dev_serial" "$label"
    else
        printf '%s' "$dev_serial"
    fi
}

# Lists the serial of every connected Android device in the "device" state, one per line.
connected_devices() {
    "$adb_command" devices | awk 'NR > 1 && $2 == "device" { print $1 }'
}

# Checks whether the Photosphere package is installed on a device.
has_photosphere() {
    local dev_serial="$1"
    "$adb_command" -s "$dev_serial" shell pm path "$app_id" 2>/dev/null | grep -q '^package:'
}

# Prints local database names under files/dbs on one device, one per line.
list_device_databases() {
    local dev_serial="$1"
    "$adb_command" -s "$dev_serial" shell run-as "$app_id" ls files/dbs 2>/dev/null | tr -d '\r'
}

# Prints all databases on one device or on every connected device.
print_devices_and_databases() {
    local filter_serial="$1"
    local found_any="false"
    local dev_serial dbs db_name
    while IFS= read -r dev_serial; do
        if [ -z "$dev_serial" ]; then
            continue
        fi
        if [ -n "$filter_serial" ] && [ "$dev_serial" != "$filter_serial" ]; then
            continue
        fi
        found_any="true"
        echo "$(device_label "$dev_serial"):"
        if ! has_photosphere "$dev_serial"; then
            echo "  (Photosphere app absent)"
            continue
        fi
        dbs="$(list_device_databases "$dev_serial" || true)"
        if [ -z "$dbs" ]; then
            echo "  (no local databases)"
            continue
        fi
        while IFS= read -r db_name; do
            if [ -n "$db_name" ]; then
                echo "  $dev_serial/$db_name"
            fi
        done <<< "$dbs"
    done <<< "$(connected_devices)"

    if [ "$found_any" = "false" ]; then
        if [ -n "$filter_serial" ]; then
            echo "ERROR: Android device '$filter_serial' is missing from 'adb devices'." >&2
        else
            echo "ERROR: no Android devices are connected." >&2
        fi
        return 1
    fi
}

if [ "$list_only" = "true" ]; then
    print_devices_and_databases "$serial"
    exit 0
fi

if [ -z "$target_arg" ]; then
    echo "$usage" >&2
    echo "ERROR: pass <database> or <serial>/<database>, or --list to see all devices and databases." >&2
    exit 2
fi

database="$target_arg"
if [[ "$target_arg" == */* ]]; then
    combo_serial="${target_arg%%/*}"
    database="${target_arg#*/}"
    if [ -z "$combo_serial" ] || [ -z "$database" ]; then
        echo "ERROR: expected <serial>/<database>, got: '$target_arg'." >&2
        exit 2
    fi
    if [ -n "$serial" ] && [ "$serial" != "$combo_serial" ]; then
        echo "ERROR: --target '$serial' conflicts with device serial '$combo_serial' in '$target_arg'." >&2
        exit 2
    fi
    serial="$combo_serial"
fi

case "$database" in
    .|..|*/*)
        echo "ERROR: database name must be a single directory name under files/dbs, got: '$database'." >&2
        exit 2
        ;;
esac

if [ -n "$serial" ]; then
    if ! connected_devices | grep -Fxq "$serial"; then
        echo "ERROR: Android device '$serial' is missing from 'adb devices'." >&2
        exit 1
    fi
    if ! has_photosphere "$serial"; then
        echo "ERROR: Photosphere is missing on $(device_label "$serial"). Run 'bun run android' first." >&2
        exit 1
    fi
    if ! "$adb_command" -s "$serial" shell run-as "$app_id" test -d "files/dbs/$database"; then
        echo "ERROR: database '$database' was missing under files/dbs on $(device_label "$serial"). Available databases:" >&2
        print_devices_and_databases "$serial" >&2 || true
        exit 1
    fi
else
    # Search every connected device for the requested database name and fail if it exists on more than one.
    matching_serials=()
    while IFS= read -r dev_serial; do
        if [ -z "$dev_serial" ]; then
            continue
        fi
        if has_photosphere "$dev_serial" && "$adb_command" -s "$dev_serial" shell run-as "$app_id" test -d "files/dbs/$database"; then
            matching_serials+=("$dev_serial")
        fi
    done <<< "$(connected_devices)"

    if [ "${#matching_serials[@]}" -eq 0 ]; then
        echo "ERROR: database '$database' was missing on every connected device. Available devices and databases:" >&2
        print_devices_and_databases "" >&2 || true
        exit 1
    fi
    if [ "${#matching_serials[@]}" -gt 1 ]; then
        echo "ERROR: database '$database' exists on multiple devices. Specify which device/database to pull:" >&2
        for dev_serial in "${matching_serials[@]}"; do
            echo "  $dev_serial/$database  ($(device_label "$dev_serial"))" >&2
        done
        exit 1
    fi
    serial="${matching_serials[0]}"
fi

if [ -z "$out_dir" ]; then
    timestamp="$(date +%Y%m%d-%H%M%S)"
    out_dir="$PHOTOSPHERE_REPO_ROOT/tmp/android-db-pull/${database}-${timestamp}"
fi

dest_db="$out_dir/$database"
if [ -e "$dest_db" ]; then
    echo "ERROR: destination '$dest_db' already exists. Choose a fresh --out directory so snapshots stay separate." >&2
    exit 1
fi

# Counts files inside one subdirectory on the mobile (0 when the directory is absent).
count_mobile_files() {
    local sub_dir="$1"
    if "$adb_command" -s "$serial" shell run-as "$app_id" test -d "files/dbs/$database/$sub_dir"; then
        "$adb_command" -s "$serial" shell run-as "$app_id" ls "files/dbs/$database/$sub_dir" | tr -d '\r' | wc -l | tr -d ' '
    else
        echo "0"
    fi
}

# Counts files inside one subdirectory in the local copy (0 when the directory is absent).
count_local_files() {
    local sub_dir="$1"
    if [ -d "$dest_db/$sub_dir" ]; then
        ls "$dest_db/$sub_dir" | wc -l | tr -d ' '
    else
        echo "0"
    fi
}

mobile_thumbs="$(count_mobile_files thumb)"
mobile_assets="$(count_mobile_files asset)"

echo "Pulling '$serial/$database' from $(device_label "$serial") to $dest_db (mobile counts: $mobile_thumbs thumb, $mobile_assets asset)..."
mkdir -p "$out_dir"

"$adb_command" -s "$serial" exec-out run-as "$app_id" tar -c -C files/dbs "$database" | tar -x --warning=no-timestamp -C "$out_dir"

local_thumbs="$(count_local_files thumb)"
local_assets="$(count_local_files asset)"

if [ "$local_thumbs" != "$mobile_thumbs" ] || [ "$local_assets" != "$mobile_assets" ]; then
    echo "ERROR: copied file counts differed from mobile counts (copied: $local_thumbs thumb, $local_assets asset; mobile: $mobile_thumbs thumb, $mobile_assets asset)." >&2
    exit 1
fi

echo "Pulled '$serial/$database' to: $dest_db ($local_thumbs thumb, $local_assets asset)."
echo ""
echo "Verify the pulled mobile database:"
echo "  ./zig-out/bin/psi verify --db \"$dest_db\" --full --yes"
echo ""
echo "Compare against a remote database:"
echo "  ./zig-out/bin/psi compare --db \"$dest_db\" --dest s3:<bucket> --yes"
