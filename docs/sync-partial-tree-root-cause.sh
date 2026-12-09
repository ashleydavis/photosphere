#!/usr/bin/env bash
#
# Proves the partial-target sync root cause: sync does not bring a partial replica's tree up to its origin's.
#
# Exits 1 while the bug is present, and 0 once sync brings a partial target's tree up to date.
# See sync-partial-tree-root-cause.md beside this script.

set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PSI="${PSI:-$ROOT/zig-out/bin/psi}"
mkdir -p "$ROOT/tmp"
WORK="$(mktemp -d "$ROOT/tmp/sync-root-cause.XXXXXX")"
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
"$PSI" add --db "$ORIGIN" "$ROOT/test/test.jpg" "$ROOT/test/test.png" -y >/dev/null 2>&1 || fail "Could not add the first two photos."
"$PSI" replicate --db "$ORIGIN" --dest "$REPLICA" --partial --yes >/dev/null 2>&1 || fail "Could not make the partial replica."

baseline="$("$PSI" compare --db "$ORIGIN" --dest "$REPLICA" 2>&1)"
if ! printf '%s\n' "$baseline" | grep -q "No differences"; then
    echo "The replica does not match the origin before anything changes." >&2
    printf '%s\n' "$baseline" >&2
    exit 2
fi

"$PSI" add --db "$ORIGIN" "$ROOT/test/red.png" -y >/dev/null 2>&1 || fail "Could not add the third photo."
"$PSI" sync --db "$ORIGIN" --dest "$REPLICA" -y >/dev/null 2>&1 || fail "The sync failed."

result="$("$PSI" compare --db "$ORIGIN" --dest "$REPLICA" 2>&1)"

echo "Work directory: $WORK"
echo
printf '%s\n' "$result"
echo
if printf '%s\n' "$result" | grep -q "No differences"; then
    echo "PASS: the sync brought the partial replica's tree up to the origin's."
    exit 0
fi
echo "FAIL: the sync left the partial replica's tree behind the origin's."
echo "This is the root cause described in sync-partial-tree-root-cause.md."
exit 1
