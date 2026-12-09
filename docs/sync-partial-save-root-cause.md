# sync-partial-save-root-cause.sh

Reproduces the sync failure where a partial database records the originals it does not keep in its tree, the pass copies no files, and the tree is never saved. The script exits 1 while the failure is present and 0 once the tree is saved for what was recorded.

## Usage

```bash
bash docs/sync-partial-save-root-cause.sh
```

It needs `psi` built at `zig-out/bin/psi`. Set `PSI` to run a different binary.

## What it does

1. Creates a temporary origin database with one photo.
2. Makes a partial replica of it.
3. Gives the replica the thumbnail a sync would copy into it, rebuilds the replica's tree from the files it holds, and removes its state file so the sync reads the trees rather than returning early.
4. Syncs the replica to the origin and compares the two.

Every temporary database goes under `tmp/sync-partial-save.*` in the checkout. The directory is printed and left in place.

## Exit codes

- `0`: the sync saved the partial replica's tree, so the failure is fixed.
- `1`: the sync left the partial replica's tree behind, so the failure is present. The compare output is printed.
- `2`: the script could not set up its temporary databases, or `psi` is missing.

## Root cause

In `pushFiles` in `packages-zig/node-api-zig/src/lib/sync.zig`, line 1157, the final save of the target's merkle tree runs only when `state.filesCopied > 0 or assetsDeleted > 0`. A partial target records the `asset/` and `display/` entries it does not copy without counting them as copied, so a pass whose only differences are those entries copies no files, the guard is false, and the recorded tree is discarded.

- File: `packages-zig/node-api-zig/src/lib/sync.zig`
- Function: `pushFiles`
- Line: 1157

## Evidence

With the guard in place, the script exits 1:

```
Push completed: 0 files copied, 0 left behind for the next pass, 0 deleted from target
Push completed: 0 files copied, 0 left behind for the next pass, 0 deleted from target
Sync completed successfully!

Found differences: 2 files only in source
Files only in source:
  + asset/d89913c7-5b52-4dbb-94a4-7a52e33aef52
  + display/d89913c7-5b52-4dbb-94a4-7a52e33aef52
```

With only that guard removed, the same run exits 0:

```
No differences detected
```

Putting the guard back restores the failure.
