#!/usr/bin/env bash
#
# Reproduces the sync failure where a partial target holds every thumbnail and root file already, so the pass has no
# files to copy, and the originals it records in the target's tree are never saved. Exits 1 while the failure is
# present and 0 once the target's tree is saved for the files recorded without a copy.
#
# See sync-partial-save-root-cause.md beside this script.

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PSI="${PSI:-$ROOT/zig-out/bin/psi}"
mkdir -p "$ROOT/tmp"
WORK="$(mktemp -d "$ROOT/tmp/sync-partial-save.XXXXXX")"
ORIGIN="$WORK/origin"
REPLICA="$WORK/replica"

if [ ! -x "$PSI" ]; then
    echo "psi not found at $PSI. Build it with: zig build" >&2
    exit 2
fi

#
# Prints a message and exits 2 when the script cannot set up its temporary databases.
#
fail() {
    echo "$1" >&2
    exit 2
}

"$PSI" init --db "$ORIGIN" -y >/dev/null 2>&1 || fail "Could not create the origin database."
"$PSI" add --db "$ORIGIN" "$ROOT/test/test.jpg" -y >/dev/null 2>&1 || fail "Could not add the photo."
"$PSI" replicate --db "$ORIGIN" --dest "$REPLICA" --partial --yes >/dev/null 2>&1 || fail "Could not make the partial replica."

# Give the replica the thumbnail it keeps, the way a sync into a partial target does, then rebuild its tree from the
# files it holds. That is the state a partial replica has before the fix: entries for the thumbnail and the root files,
# and no entry for the original it leaves at the origin.
mkdir -p "$REPLICA/thumb"
cp -p "$ORIGIN"/thumb/* "$REPLICA/thumb/" 2>/dev/null || fail "Could not copy the thumbnail into the replica."
"$PSI" debug build-files-tree --db "$REPLICA" -y >/dev/null 2>&1 || fail "Could not rebuild the replica's tree."

# The state file carries a content hash that would let the sync return early before it loads the trees. The replica's
# tree is the reason this run exists, so the state goes and the sync has to look at the trees.
rm -f "$REPLICA/.db/state.dat"

mode="$("$PSI" summary --db "$REPLICA" 2>&1 | grep '^Mode:')"
if ! printf '%s\n' "$mode" | grep -q "partial"; then
    echo "The replica is not partial after rebuilding its tree:" >&2
    printf '%s\n' "$mode" >&2
    exit 2
fi

sync_output="$("$PSI" sync --db "$REPLICA" --dest "$ORIGIN" -y 2>&1)"
compare_output="$("$PSI" compare --db "$ORIGIN" --dest "$REPLICA" 2>&1)"

echo "Work directory: $WORK"
echo
printf '%s\n' "$sync_output"
echo
printf '%s\n' "$compare_output"
echo
if printf '%s\n' "$compare_output" | grep -q "No differences"; then
    echo "PASS: the sync brought the partial replica's tree up to the origin's."
    exit 0
fi
echo "FAIL: the sync left the partial replica's tree behind the origin's."
exit 1
