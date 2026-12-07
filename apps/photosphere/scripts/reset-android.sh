#!/usr/bin/env bash

# Wipes everything Photosphere has stored on an Android emulator or a connected Android device, so the next `bun run android`
# starts from a fresh install. A real device is wiped only after two confirmations. See reset-android.md.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/android-common.sh"
source "$PHOTOSPHERE_ANDROID_TOOLS_DIR/emulator-config.sh"

adb_command="$ANDROID_HOME/platform-tools/adb"

serial="${PHOTOSPHERE_ANDROID_TARGET:-}"
confirmations=0
while [ $# -gt 0 ]; do
    case "$1" in
        --target)
            serial="$2"
            shift 2
            ;;
        --yes)
            confirmations=$((confirmations + 1))
            shift
            ;;
        *)
            echo "Usage: reset-android.sh [--target <adb serial>] [--yes]" >&2
            exit 2
            ;;
    esac
done

# The device is picked the way run-android.sh picks it, so the reset lands on the one the next `bun run android` uses. That puts a
# real device first.
requested="$serial"
photosphere_android_pick_device "$serial"
serial="$PHOTOSPHERE_ANDROID_SERIAL"

# An emulator's adb serial starts with emulator-, and its kernel reports itself as QEMU. A device whose serial was made to look like
# an emulator's still fails the second. Anything else is a real device, which holds the owner's data and is wiped only after the
# two confirmations below.
is_emulator="false"
case "$serial" in
    emulator-*)
        qemu="$("$adb_command" -s "$serial" shell getprop ro.kernel.qemu | tr -d '\r')"
        if [ "$qemu" != "1" ]; then
            echo "ERROR: $serial is named like an emulator but does not report itself as one (ro.kernel.qemu is '$qemu')." >&2
            exit 1
        fi
        is_emulator="true"
        ;;
esac

# A named emulator is wiped only while its device lock is held, by whoever is using it, for the whole time they use it. Taking the
# lock here instead would mean the caller letting go of it for the reset, and a smoke run queued on the lock takes the emulator in
# that gap. The picker already holds the lock for an emulator it chose itself. A real device has no lock.
if [ -n "$requested" ] && [ "$is_emulator" = "true" ]; then
    exec 8<>"$(android_device_lock_path "$serial")"
    if flock -n 8; then
        echo "ERROR: $serial is not locked. Hold $(android_device_lock_path "$serial") for as long as you use the emulator, then reset it." >&2
        exit 1
    fi
    exec 8>&-
fi

# A real device's data is the owner's, so wiping it takes two confirmations: two answers of yes at a terminal, or two --yes on the
# command line from a caller that has asked twice. One --yes is refused rather than treated as both.
if [ "$is_emulator" = "false" ]; then
    if [ "$confirmations" -ge 2 ]; then
        :
    elif [ "$confirmations" -eq 1 ]; then
        echo "ERROR: a real device is wiped only after two confirmations. Pass --yes twice, or run it at a terminal." >&2
        exit 1
    elif [ -t 0 ]; then
        device_name="$("$adb_command" -s "$serial" shell getprop ro.product.manufacturer | tr -d '\r') $("$adb_command" -s "$serial" shell getprop ro.product.model | tr -d '\r')"
        echo "This wipes everything Photosphere has stored on the real device $device_name ($serial): its databases, settings, secrets and the photo permission. The device's photo library is not touched."
        printf "Type yes to wipe it: "
        read -r first || first=""
        if [ "$first" != "yes" ]; then
            echo "Not wiped."
            exit 1
        fi
        printf "Type yes again to confirm: "
        read -r second || second=""
        if [ "$second" != "yes" ]; then
            echo "Not wiped."
            exit 1
        fi
    else
        echo "ERROR: a real device is wiped only after two confirmations, and no terminal is attached. Run it at a terminal, or pass --yes twice after asking twice." >&2
        exit 1
    fi
fi

if ! "$adb_command" -s "$serial" shell pm list packages "$PHOTOSPHERE_ANDROID_APP_ID" | tr -d '\r' | grep -qx "package:$PHOTOSPHERE_ANDROID_APP_ID"; then
    echo "Photosphere is not installed on $serial, so there is nothing to wipe."
    exit 0
fi

# pm clear removes the app's storage, its settings and its keystore entries, and puts its permissions back to never having been
# asked. The app is stopped first, so nothing it still has open is written back afterwards.
"$adb_command" -s "$serial" shell am force-stop "$PHOTOSPHERE_ANDROID_APP_ID"
result="$("$adb_command" -s "$serial" shell pm clear "$PHOTOSPHERE_ANDROID_APP_ID" 2>&1 | tr -d '\r')"
if [ "$result" != "Success" ]; then
    echo "ERROR: pm clear on $serial said: $result" >&2
    exit 1
fi
if [ "$is_emulator" = "true" ]; then
    echo "Wiped Photosphere's data on $serial ($("$adb_command" -s "$serial" emu avd name 2>/dev/null | head -1 | tr -d '\r'))."
else
    echo "Wiped Photosphere's data on the real device $serial ($("$adb_command" -s "$serial" shell getprop ro.product.model | tr -d '\r'))."
fi
