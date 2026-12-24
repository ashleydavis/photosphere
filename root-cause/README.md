# Import dry-run memory growth root cause

## Failure

`./photosphere-photo-library-2026-12-23/photo-library-import-preview.sh` runs `psi add --dry-run -v -y --db /mnt/snoopy/photosphere/ash-&-ant "/mnt/snoopy/media/photos/Photo Library"` inside a systemd user scope with `MemoryMax=6G`. Full-library dry runs grew until the scope killed psi with exit status 137. The run started at 14:41 on 2026-12-24 reached 3,181 MB at 28 minutes and was still growing. Earlier full runs were killed at about 6 GB around 19 minutes.

## Root cause

The memory growth has two independent causes in the dry-run import path.

1. `apps/cli-zig/index.zig` creates the CLI root allocator with `init.arena.allocator()`. That process-lifetime arena is passed into the Ziggy worker pool. Every worker message is decoded through a temporary arena backed by the never-freeing allocator, so each message permanently consumes memory. The preview passes `-v`, and the scanner logs one `Created temporary directory for file scanning` message per source item. The full-library logs contained 96,396 and 114,381 of those messages in two runs, so memory grows with the number of files scanned.
2. `SortIndex.leafCache` in `packages-zig/bdb-zig/src/lib/sort-index.zig` keeps every deserialized leaf page of the metadata `hash` sort index for the whole run. The real index has 129 leaf files of about 778 MB on disk. Hash lookups load leaf pages into that cache, and nothing evicts clean leaf pages on the lookup path, so memory grows with the number of hash lookups until the process hits the 6 GB limit.

## Experiment 1: CLI process arena

Run on 2026-12-24 with the preview script, a fresh `PHOTOSPHERE_CACHE_DIR`, the real database, and a synthetic source of 5000 empty PNG files under `tmp/exp-zero-5000`. The files fail validation, so no hash index lookup runs and the leaf cache cannot grow.

- Clean HEAD `e562a2e8a` using `init.arena.allocator()`: psi exit status 1 (the empty files fail), peak RSS 514 MB, 5001 `Created temporary directory for file scanning` messages and 5000 `Failed to hash file` messages (`rc-zero-baseline-preview-20261224-152202`).
- Only `apps/cli-zig/index.zig` changed to `std.heap.smp_allocator`: exit status 1, peak RSS 157 MB on the same 5000 files (`rc-zero-smp-preview-20261224-152310`).

The 357 MB difference is caused by the process-lifetime arena retaining worker message allocations.

## Experiment 2: hash-index leaf cache

These runs use the preview script, the real database, a fresh `PHOTOSPHERE_CACHE_DIR`, and the same 224 unzipped real 16 MP photos from `Atherton Oct2017.zip`. All builds are Debug. The arena change from Experiment 1 is present in every run.

- Baseline with no leaf-cache eviction: killed by the 6 GB scope with exit status 137 after 141 seconds, peak RSS 6142 MB, 47 photos validated (`rc-leaf-baseline-preview-20261224-152414`).
- First bounded attempt flushed `metadataCollection` before each hash lookup and `SortIndex` between fallback leaf loads. Peak RSS stayed at 1573 MB through 146 photos for 1374 seconds, then psi segfaulted with exit status 134 in `toSortIndexRecord`: the next fallback iteration freed leaf records that `matchingEntries` still borrowed (`rc-leaf-bounded-preview-20261224-152749`).
- Adding a stop after the first matching leaf avoided the use-after-free. The run stayed at peak 1550 MB through 40 validated photos after 227 seconds; it was stopped to add the faster separator comparison (`rc-leaf-bounded2-preview-20261224-155333`).
- Final bounded run: flush before each hash lookup, flush between fallback leaf loads, stop the fallback scan at the first matching leaf, and compare separator keys with `>=` so equality descends to the right child. The preview script completed with exit status 0, psi exited with code 0, 224 files were reported already in database, and peak RSS was 1566 MB over 1676 seconds (`rc-leaf-fixed-preview-20261224-155819`).
- Control removing only the two flush calls, while keeping the arena removal, first-match stop and separator comparison: killed by the 6 GB scope with exit status 137 after 147 seconds, peak RSS 6155 MB, 50 photos validated (`rc-leaf-noflush-preview-20261224-162819`).
- Repeat of the final bounded run from the final branch state after restoring the flush calls and rebuilding: the preview script completed with exit status 0, psi exited with code 0, 224 files were reported already in database, and peak RSS was 1548 MB over 1682 seconds (`rc-leaf-final-preview-20261224-163248`).

The control and the final run differ only in the two `flushCaches` calls. Without them the process reaches the 6 GB limit; with them the script completes at 1566 MB.

## Full library run

The 224-photo reproduction completed first. A full default-library dry run was then started on 2026-12-25 at 00:34:56 with the lightweight hash lookup experiment and ran to completion at 04:33:28, 14312 seconds later. It processed all 130,781 source files: 118,111 already in database, 11,204 ignored, 1,214 queued as dry-run would-import and 252 failed. Peak RSS was 4386 MB, below the 6 GB limit, and the process was not killed by the memory limit. psi exited with code 1 because 252 files failed validation or hashing.

The lightweight lookup experiment caches the raw leaf file buffers of the hash index (129 leaf pages) and scans record ids and value documents without decoding record fields. This keeps the hash lookup memory bounded while avoiding the roughly 7 seconds per lookup that full leaf deserialization took in the Debug build.

## Evidence files

- `rc-zero-baseline-preview-20261224-152202.log`, `-psi-process.csv`, `-tracking.log`: clean HEAD on 5000 empty PNG files, peak 514 MB.
- `rc-zero-smp-preview-20261224-152310.log`, `-psi-process.csv`, `-tracking.log`: arena allocator replaced, same 5000 files, peak 157 MB.
- `rc-leaf-baseline-preview-20261224-152414.log`, `-psi-process.csv`, `-tracking.log`: real database and 224 photos with no leaf-cache eviction, killed at 6142 MB.
- `rc-leaf-bounded-preview-20261224-152749.log`, `-psi-process.csv`: first bounded attempt, peak 1573 MB then segfault from flushing while fallback still borrowed records.
- `rc-leaf-bounded2-preview-20261224-155333.log`, `-psi-process.csv`: bounded run with first-match stop, peak 1550 MB, stopped after 40 photos.
- `rc-leaf-fixed-preview-20261224-155819.log`, `-psi-process.csv`, `-tracking.log`, `-files.csv`: final bounded run, psi exit code 0, script exit status 0, peak 1566 MB, all 224 files in database.
- `rc-leaf-noflush-preview-20261224-162819.log`, `-psi-process.csv`, `-tracking.log`: control without the two flush calls, killed at 6155 MB.
- `rc-leaf-final-preview-20261224-163248.log`, `-psi-process.csv`, `-tracking.log`, `-files.csv`: repeat of the final bounded run from the final branch state after the last edit, psi exit code 0, script exit status 0, peak 1548 MB, all 224 files in database.
- `rc-full-latest-preview-20261225-003456-psi-process.csv`, `-tracking.log`, `-summary.txt`: full default library run, 130,781 files processed, peak 4386 MB, no OOM kill, psi exit code 1 from 252 failed files.
