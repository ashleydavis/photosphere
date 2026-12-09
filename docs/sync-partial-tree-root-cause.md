# Root cause: sync cannot update a partial target's merkle tree

## Evidence

Experiment 1, temporary databases only. The only change was commenting out the partial-target block in `PushState.copyFile`, then rebuilding.

With the block present:

```
## origin after the add
Mode:             full
Total files:      10

## sync origin -> replica
Push completed: 1 files copied, 0 left behind for the next pass, 0 deleted from target
Sync completed successfully!

## replica after the sync
Mode:             partial
Total files:      8

## compare origin -> replica
Found differences: 2 files only in source
Files only in source:
  + asset/e581e7fe-6171-493d-b359-477c90d363ce
  + display/e581e7fe-6171-493d-b359-477c90d363ce
```

With only that block removed:

```
## replica before the sync
Mode:             partial
Total files:      8

## sync origin -> replica with the experimental build
Push completed: 2 files copied, 0 left behind for the next pass, 0 deleted from target
Sync completed successfully!

## replica after the sync
Mode:             partial
Total files:      10

## compare origin -> replica
No differences detected
```

## Root cause

In `PushState.copyFile` in `packages-zig/node-api-zig/src/lib/sync.zig`, lines 677 to 691, a partial target returns before copying any file that is neither under `thumb/` nor a root-level file, and a file's merkle entry is written only by the copy that follows, so sync never records those entries and a partial replica's tree can never reach the origin's.

- File: `packages-zig/node-api-zig/src/lib/sync.zig`
- Function: `PushState.copyFile`
- Lines: 677 to 691

## Reproduction

The script beside this document repeats it and exits 1 while the cause is present:

```bash
bash docs/sync-partial-tree-root-cause.sh
```

It creates a temporary origin database with two photos, replicates it as a partial replica, adds a third photo to the origin, syncs, and compares the two. It prints the compare output and the directory it used.

## On the real databases

- The 5,380 and 8,134 differences are the same mechanism: entries absent from the partial copy's tree that sync cannot add.
- Whether the extra files in the S3 bucket are legitimate additions was not proven here.
- A pull from S3 was not run; the experiment used local temporary databases. The real databases were not touched.
- The experimental edit was undone: `git diff` for `sync.zig` is 0 lines and the build passes.

## Evidence

The two outputs above were recorded from that sequence, once with the partial-target block in `copyFile` present and once with only that block removed. Running the script against the current code reproduces the first.
