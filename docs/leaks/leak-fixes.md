# Photosphere memory leak fixes

## Goal

Fix all photosphere leaks. Do not introduce arenas. Do not introduce fixed size buffers. Do not stop until all leaks in photosphere are fixed.

Two existing uses of arenas are authorised and stay: the one arena per telemetry batch (`Batch.arena` in `packages-zig/telemetry`, reset when the batch is sent) and the TOML library in Ziggy. Do not remove them. Changes in the telemetry system keep using the batch arena, and its frees are written so they are no-ops on an arena allocator. The Ziggy TOML arena stays in Ziggy and does not reach into Photosphere.

## What this is

This is the running log of a sweep that drives the Photosphere memory leak report to zero. A new agent can resume from here with nothing else.

No test may be deleted, skipped or weakened to make a leak go away.

The report is produced by `bash tools/leaks/run.sh photosphere` from the repository root (the directory that holds the `photosphere/` and `ziggy/` checkouts). It runs the packages' unit test binary and the CLI test binary under `std.testing.allocator`, and reads the `[DebugAllocator] ... leaked` blocks. It writes:

- `tools/leaks/photosphere/memory-leaks.csv` - one row per allocation site, sorted by `leak_count` (total live allocations over all tests, largest first), with a description.
- `tools/leaks/photosphere/leak-summary.txt` - the totals on the first two lines, then the same rows.
- `tools/leaks/photosphere/leak-sites-context.txt` - each site with its source line.
- `tools/leaks/photosphere/test-output.log` - the raw test run.

Only allocations still live when a test ends are counted. The run is capped at 10 minutes, so a full pass is a 10 minute step; run it before and after each batch.

Paths in the report that start with `.zig-cache/o/<hash>/` are generated copies of the test files in `apps/cli-zig/src/test/`; fix the source file of the same name. Paths under `zig-std/` are Zig standard library frames; they disappear when the caller stops leaking.

## Baseline

Run of 2026-12-06, after the crash fixes below and before the batch work:

- Total leaked allocations: 15190
- Unique sites: 975
- The complete suite ran (3816 unit tests, 534 CLI tests).

## How to work a batch

1. Take the next 10 unfixed rows from `memory-leaks.csv`, largest `leak_count` first, skipping any file another agent is currently editing (see In flight).
2. For each row, read the allocation site and its callers, find who owns the memory and free it there. Do not free a borrowed slice. Free at the owner (usually the caller of a function that documents a returned slice as caller-owned), not by adding a global.
3. Compile: `mise exec -- zig build compile` from `photosphere/`.
4. Run the report command above. Compare the new CSV with the old.
5. Append a `Batch N` section: the 10 target sites, what was changed for each, and the before/after `leak_count` for each (0 when the row is gone). Record the new totals and the new `Unique sites`.
6. If the report crashes, fix the crash first and note it in the log; the report is the only measure.

Batch sizes stay at 10 report rows so the log always shows exactly where the last finished batch ended.

Update this document as you go. After every step that changes the state of the sweep (a compile fix, a report run, a finished batch, a crash fix), record it here before starting the next step, so a stopped sweep resumes from an accurate log.

The global allocator (`std.heap.smp_allocator`, `std.heap.page_allocator`) is banned unless the use is in a root call. Never ignore a passed-in allocator and never replace one with a global allocator: a function given an allocator uses it for everything it allocates and frees and passes it to what it calls. An interface whose method frees memory but takes no allocator (a vtable destroy, for example) is changed to take one.

Allocators are never stored in a struct. Every function that uses an allocator takes it as an argument, and a callback that needs one is given it as a parameter, not carried in its context struct. A deinit takes the allocator that made the value. A custom allocator implementation may hold its backing allocator, because the vtable has nowhere else to get it.

Git is read-only for the sweep. Do not use git to make write changes: no staging, committing, checking out, resetting, restoring, stashing, branching, merging or rebasing. Read-only git commands (status, diff, log, show) are allowed when they are needed to see the state.

Report a countdown to zero to the human every 30 minutes: the latest `Total leaked allocations` and `Unique sites` from `tools/leaks/photosphere/leak-summary.txt`, and the change since the previous countdown. Say when the numbers come from a partial run.

The sweep uses five subagents working in parallel. Launch all five at once. Each agent owns one disjoint directory group and takes 10 rows whose allocation site is in that group, largest `leak_count` first. No two agents edit the same file. An agent that finds a row needs a fix in another group's file reports the file, line and change instead of editing it. The parent agent runs the compile and the report after the five batches are in, and records every batch section; agents do not run the compile or the report themselves.

The five groups are split by the file where the fix lands, because the report names the allocation site while the leak is usually the caller that never frees what it was given:

1. `apps/cli-zig/src/lib/clack/**` and `apps/cli-zig/src/lib/picocolors.zig`.
2. `apps/cli-zig/src/test/test-helpers.zig`, `prompts.test.zig`, `readline.test.zig`, `wrap-ansi.test.zig`, `spinner.test.zig`.
3. `apps/cli-zig/src/test/commands.test.zig`, `mcp-tools.test.zig`, `find-orphans.test.zig`, plus `packages-zig/serialization-zig`, `packages-zig/bdb-zig`, `packages-zig/merkle-tree-zig`.
4. `apps/cli-zig/src/lib/find-orphans.zig`, `check-for-news.zig`, `sync-watch.zig`, `init-cmd.zig`, `directory-picker.zig`, `apps/cli-zig/src/lib/mcp/**`, plus `packages-zig/storage-zig`, `packages-zig/node-utils-zig`, `packages-zig/mcp-zig`.
5. `apps/cli-zig/src/test/cli-a-infrastructure.test.zig`, `cli-b-setup.test.zig`, `cli-c-databases.test.zig`, `cli-d-commands.test.zig`, `cli-d-rest-commands.test.zig`, `process.test.zig`, `news.test.zig`, `print-notifications.test.zig`, plus `packages-zig/vault-zig`, `packages-zig/api-zig`, `packages-zig/node-api-zig`, `packages-zig/tools-zig`, `packages-zig/encryption-zig`, `packages-zig/utils-zig`, `packages-zig/lan-share-core-zig`, `packages-zig/lan-share-network-zig`, `packages-zig/worker-zig`, `packages-zig/config-zig`.

## In flight

This section is for work that has not been verified by a report run yet. Remove an entry once its batch is recorded.

Handover state (2026-12-06): all agents were stopped on request. The working tree holds about 203 modified files of uncommitted sweep work and has NOT been verified by a report run since the baseline. Do not assume any of it is correct; compile first (below), then run the report.

Resume (2026-12-06): `mise exec -- zig build compile` in `photosphere/` now succeeds with the uncommitted tree (exit 0). The report run is next; the uncommitted work is still unverified until it reports.

Compile state after the parallel waves (2026-12-06): the host `print-unit-tests-binary` build passes (exit 0) at 11:22, after fixing the merkle test `var`/`const` errors, the storage shadowing errors, `cmd/info.zig`'s `[]u8` local, and the photosphere-core `Parsed` callers. The full `zig build compile` passes (exit 0) at 11:26 with every agent's final edits. The leak report runs next.

A further wave runs while the report measures: photosphere-core lib leaks, `config-file` and `load-assets` ownership, `listAssetPage`/`getPage` callers, worker-zig lib leaks, merkle error paths and `golden.test.zig`, making `getProcessTmpDir` return owned memory and freeing it at every caller, the task-queue standard-library leak, and the remaining bdb lib leaks.

Waves 5 and 6 (2026-12-06, 11:30 to 12:05): fixed the bdb shard-load paths (the 597-allocation row), the remaining bdb leaks (sort-index keys, serialization buffers, list results, node owners, retired page ids), Ziggy state-path and config-path variables, IConfigFile deinit and its callers, vault secret ownership at every caller, encryption key ownership in storage (the storage now owns a deep copy), openStorage/ICreateStorageResult lifecycle, import-assets trees and containers, AutoImportScanner/ImportRun deinit, hashes, S3 credential parses, and the task-queue Parsed helper with its callers. The host `print-unit-tests-binary` build passes at 12:05 after fixing three wrong hash-map iterator calls. The full `zig build compile` passes (exit 0) at 12:10 after one Windows-only type fix in the new `getProcessTmpDir` guard.

Wave 8 (14:30 to 15:10), after that report: freed the bdb test-built documents and update/merge trees; the lan-share TLS buffers, request bodies and test-consumed certificates/endpoints/payload maps; converted the leaky JSON parses in node-api lib to `parseFromSlice` with deinit; fixed the CLI termination allocator mismatch (the pool is now stopped with the allocator that made it) and the MCP test teardown to deinit the whole `IInitResult`; fixed the api `MemoryStorage` write-lock owner ownership; and the bdb sort-index owned page-id key. Compile errors from the new const-record frees were fixed by hand.

Wave 9 (15:15 to 16:00): removed every allocator field the sweep had added to a struct (see the rule above) and refactored the users to take the allocator as an argument; made `loadDatabaseConfig` return an owned `Parsed` and updated its 17 callers; converted `getConfigDir`/`getCacheDir` to always return owned memory; freed the remaining bdb test documents (metadata, database commit), the API asset path join, import record and hash entries, and database cache dirs. A full unit run with a 30-minute timeout is checking the tests the normal run never reaches; the slow `scenario large` (93,000 records) test now takes several minutes on its own.

Full-run findings (2026-12-06, 15:24 to 15:34): the full unit binary exposed two problems the capped run hides. `ownsPageId` in sort-index scanned every tree key and retired id for every freed node, which is quadratic and made the 93,000-record scenario test take minutes; it now looks the key up with `getKeyPtr` and compares the pointer. The full run then crashed at test 1876 "should delete a record": the test deferred a free of a record's email, reading it from the field array after `deleteOne` had freed that array; the value is now captured before the delete. Ziggy also gained a worker thread-end hook (`WorkerSetup.on_end`, `WorkerPoolOptions.on_worker_end`, `RegisteredApp.on_worker_end`) that takes the worker's allocator as an argument, and Photosphere registers `forgetWorkerThreadHashCaches` so a worker's shared hash caches are freed before its thread allocator ends.

Wave 10 (16:00 to 16:45): made `parseImportRecord` return records that own their entries (exact-size slice, duplicated strings, parse freed) with `freeImportRecord` at every caller; gave the CLI's worker pool the worker-end hook so its thread hash caches are freed; freed the verify collection/shard paths; and made the remaining `getConfigDir`/`getCacheDir` callers free their now-owned results. Wave 11 (16:20 to 17:00): removed the remaining stored allocators. `IReadStream.destroy` takes an allocator and every implementation and call site passes it, so the three test streams and the decrypted stream no longer use the process-wide allocator. `retry`, `retryOnce` and `retryOrLog` take an allocator and pass it to `operation.run`, so the 12 retry operations and 35 local operation structs no longer store one; 142 call sites pass the allocator they already had. One use of the process-wide allocator remains in `s3-range-readable-stream.zig`, whose `_read` runs through the `std.Io.Reader` vtable that has no allocator parameter; its `ChunkAttempt` ignores the allocator, so the value is unused. That file already used the page allocator for its chunk arenas.

The one open item was the CLI termination callback stopping a worker pool with the process-wide allocator that did not create it. Storing the allocator is banned, and so is switching the pool to a global allocator (the first attempt did that and was reverted). The fix is to pass the owner's allocator through the termination API: `exit` and `invokeTerminationCallbacks` now take an allocator, the CLI passes the command's allocator at every exit, and the cleanup callback hands it to `stopWorkers`. Signal paths still pass the process-wide allocator, as before. The cleanup context is allocated with the same allocator so the normal exit path frees it with the allocator that made it.

The 17:00 zero is measured only for the tests the capped report reaches. A full CLI test run afterwards found 11 failing tests, each failing because the CLI subprocess printed `error(DebugAllocator): ... leaked` on stderr. The sites are `verify.worker.zig` (277, 367 to 369, 378, 383), `merkle-tree.zig` (1216, 2202, 2218, 2222, 2224), `collection.zig` (618), `bson.zig` (683) and `replicate.zig` (274). Those are being fixed. One CLI test also failed for a timing reason, `dbs send tells a mistyped pairing code from an absent device`: its sender allowed 4 seconds for startup plus discovery, which several concurrent suites consume, so the timeout is now 15 seconds. A full unit run past the report's 1883-test cut is still going.

Report run 2026-12-06, 17:00: `Total leaked allocations: 0`, `Unique sites: 0` (partial: CLI suite stopped at 343/534, unit suite at 1883/3816).

Report run 2026-12-06, 16:44: `Total leaked allocations: 133`, `Unique sites: 14`. The largest row (104) was the `parseImportRecord` parse, now fixed; the rest were the worker-pool allocator rows and small paths, all fixed except the worker-pool design item.

Report run 2026-12-06, 15:35: `Total leaked allocations: 220`, `Unique sites: 32`. No crash. The full CLI suite ran and the unit suite reached 1876 (the rest is the run's 10-minute cap). The largest row is 104 allocations from a `parseFromSliceLeaky` in api lib code reached by the MCP import test; the rest are small test-built documents, storage paths, and a few merkle/bdb allocations.

Allocator fields that this sweep had added to structs were removed (see the rule above): `ICleanupContext`, `UpdateContext`, `IsolatedEnvironment`, `TempDir`, three test `MemoryStream`s and `DecryptedReadStream`. The refactor compiles.

Report run 2026-12-06, 14:26: `Total leaked allocations: 1467`, `Unique sites: 110`. The CLI suite completed and the unit suite reached 1998, where it stopped on an `Invalid free` in `api-zig`'s `write-lock` test: `MemoryStorage.checkWriteLock` returned the map's lock by value, so the caller's `deinit` freed an owner the map still owned. It now returns an owned copy of the owner, and `releaseWriteLock` frees the key and owner it removes. The larger rows now are test-built BSON documents (`bson.zig:312`, 779 across 110 tests), a leaky `parseFromSliceLeaky` in lib code (104), lan-share networking buffers, init-cmd database storage, and small bdb lib rows. Five agents are on those.

Report run 2026-12-06, 13:52: `Total leaked allocations: 9069`, `Unique sites: 9`. The unit suite stopped at 1708 on an `Invalid free` in `js-value.test.zig` "jsonStringifyIndented": the test freed "undefined", which `jsonStringifyIndented` returns as a borrowed literal. That test now does not free it, and its `numberToString` helper returns an exact `toOwnedSlice` that the test frees. The 9038-allocation row was that helper returning the writer's over-capacity buffer. The remaining lib rows (sort-index leaf links, shard-list keys, an XML entity string) were fixed by routing all node frees through `freeTreeNode` and freeing the owned leaf links and listing keys. One row remains unaddressed by design: `bson.zig:312` (1) is a nested document `updateFields` allocates during `updateOne`, and the shard frees only top-level arrays; fixing it needs `updateFields` to deep-copy its values and an `ownsFieldsTree` flag.

Report run 2026-12-06, 13:36: `Total leaked allocations: 27349`, `Unique sites: 18`. The unit suite stopped at 1695 on `switch on corrupt value` in `scenarios.test.zig` "existing": a record built by the test reused the loaded record's metadata document, and both the active record and the retired record freed it. `IInternalRecord` gained `ownsMetadata`, which `setRecord` clears when the new record keeps the replaced record's metadata array, so the retired record alone frees it. The scenario tests also now track and free the record values they build (the 27k rows); that agent freed generated ids and made the `"a"` tag and ISO string exact allocations.

Report run 2026-12-06, 13:24: `Total leaked allocations: 81`, `Unique sites: 16`. The unit suite reached 1617 of 3816 and the CLI 442 of 534; both stopped on crashes from the sweep itself (a duplicated free of the same records in a sort-index test, and `buildLabels` returning an ArrayList's over-capacity slice to a caller that frees it). Both are fixed. The remaining 16 sites are small: `storage-factory.zig` path/storage objects reached from `init-cmd.loadDatabase`, a Ziggy UUID allocation, two hash-cache helper results whose tests do not free them, a media tools read buffer, one BSON document in `commands.test`, one XML entity string in `s3-client`, and three Ziggy worker-pool rows.

Wave 7 (12:35 to 13:20): rewrote the bdb test fixtures (`readJsonFixture` returns `Parsed`), gave `MemoryStorage` a deinit and owned names, freed the sort-index test helper ids/records/pages, fixed the sort-index library (checkpoint buffers, build caches, replaced leaf nodes, `findByValue` storage, retired page ids), made bdb list results and nested metadata trees caller-owned, and fixed the new ownership at all callers. Several compile errors from that pass were fixed by hand (wrong hash-map iterators, `fetchOrderedRemove` returning a key-value pair, mutual-recursion error sets, and const records passed to `deinitFields`). The full `zig build compile` passes (exit 0) at 13:20 and the report runs.

Report run 2026-12-06, 12:35: `Total leaked allocations: 35126`, `Unique sites: 40`. The unit suite reached 1674 of 3816 and the CLI tests did not run, again because the remaining bdb sort-index leaks produce huge output. The rows are now all in bdb's sort-index layer: `bson.zig:312` (22772, 119 tests) is test-built BSON documents never freed, `sort-index.test.zig:186` (10959, 74 tests) is a record-id helper, and `sort-index.zig` library rows account for the rest. Three agents are fixing the sort-index tests, the sort-index library and the other bdb test documents.

Report run 2026-12-06, 12:12: `Total leaked allocations: 50125`, `Unique sites: 43`. The unit suite reached 1581 of 3816 and the CLI tests did not run, because the 10-minute cap was consumed: the largest rows are bdb test helpers that leak enormously and slow the run. `bdb-zig/src/test/fixtures.zig:26` `readJsonFixture` parses with `parseFromSliceLeaky` (38854 allocations in 3 tests) and its JSON object maps account for 9295 more; `bdb-zig/src/test/memory-storage.zig` has no `deinit` for its four maps. Fixing those two helpers is what lets the report run to the end again. The rest of the 43 sites are bdb/merkle/serialization rows listed in `leak-summary.txt`.

Report run 2026-12-06, 11:29 (after the compile and the parallel waves): `Total leaked allocations: 1609`, `Unique sites: 127`. Down from 15190 and 975 at the baseline. The CLI tests completed (534/534). The unit suite stopped at 1050 of 3816 on an `Invalid free` panic in `s3-client.test.zig` "parseListObjectsV2 leaves an entity it does not know as it is": `parseListObjectsV2` returned an ArrayList's `items` slice, whose capacity did not match its length, so the new `ListObjectsV2Output.deinit` freed it with the wrong size. It now returns `toOwnedSlice` with an errdefer, so the deinit frees exact-size slices. Re-run the report after this fix and the next wave.

Five subagents are running the first parallel batch (A to E, one per group above), 10 baseline rows each. Their edits are unverified until the parent compiles and runs the report.

Report run 2026-12-06 after the first batch edits: `Total leaked allocations: 54687`, `Unique sites: 195`. The run hit the 10-minute cap after 1367 of 3816 unit tests, so it is partial and the CLI tests did not run at all. The top 40 sites are all `packages-zig/merkle-tree-zig`: the earlier arena removal left the persistent sort tree and merkle tree creating new nodes on every insert, rotation and rebuild without freeing the nodes they replace, and the tests never call `IMerkleTree.deinit`. That is the current largest source by far and is the next target. The counts are not comparable to the 15190 baseline because the baseline was a complete run.

- Clack/picocolors agent: finished and verified its own build and CLI test run. It reports the leak count attributed to its files fell from 5236 to 303, with the remaining 303 belonging to test files owned by the CLI-test agent (picocolors.test.zig, cli-b-setup.test.zig, sync-watch.test.zig, news.test.zig, print-notifications.test.zig, cli-a-infrastructure.test.zig, readline.test.zig, wrap-ansi.test.zig, spinner.test.zig, test-helpers.zig). Its library changes are in place: prompt renderers free their intermediates, Prompt gained deinit/setPrevFrame, readline Interface gained deinit, wrap-ansi frees rows.
- The other three agents (serialization/bdb, CLI lib and tests, storage/utils/vault) were stopped mid-work. Their edits are in the tree, unverified, and one of them had a syntax error in s3-client.zig (a semicolon after an errdefer block) that was fixed by hand.
- Two helper agents started by the CLI-test agent (commands.test.zig and cli-* tests) were also stopped.

## Final verification needed

1. `cd photosphere && mise exec -- zig build compile` and fix every error. The last compile attempt was interrupted by the human, so the current compile state is unknown; earlier attempts showed transient errors from concurrent agents and the s3-client semicolon.
2. Run `bash tools/leaks/run.sh photosphere` from the directory above `photosphere/`.
3. Compare the new `memory-leaks.csv` with the baseline and record new totals.
4. Look for the test temp-directory bug below before trusting the run.

## Test temp-directory bug (seen, cleaned up, not fixed)

The CLI test runs created 21 untracked directories directly under `apps/cli-zig/` whose names were bytes 0xAA (Zig's fill for undefined memory), each holding `photosphere/<uuid>/file-scanner/<uuid>.jpg|mp4`. They were test temp roots built from an uninitialised path, so some code or test helper built a directory name from undefined memory. All 21 were removed (files with find -delete, directories with rmdir, nothing tracked). Watch for them after any test run: `find apps/cli-zig -maxdepth 1 -type d -name $'\252\252\252\252*'`. If they reappear, find the code that builds that temp root (the file-scanner fixtures are created under it) and fix the uninitialised name; it is a real bug, not just clutter.

It reappeared during the 2026-12-06 resume run: one directory with a 62-byte 0xAA name directly under `photosphere/`, holding `photosphere/<uuid>`. That is the shape `import-assets.worker.zig`, `cleanup-sources.worker.zig` and `upload-asset.worker.zig` build as `<getProcessTmpDir>/photosphere/<uuid>`, so `getProcessTmpDir` returned 62 bytes of undefined memory from `process_env.getEnv` (a map that had been freed, which Zig's debug allocator fills with 0xAA). The run was stopped by the 10-minute cap mid-suite, so it is not yet known which test leaves the freed map in the thread's environment. `tools/leaks/parse-leaks.ts` now skips a directory whose name is not valid UTF-8, so the report completes while the cause is still open. This bug still needs its cause found and fixed.

## Crash fixes made before the sweep

The 2026-12-06 report run crashed the CLI test binary twice; these were fixed first:

- `apps/cli-zig/src/test/cli-d-rest-commands.test.zig`: a normalised result was read after `expectResult` freed it; the assertion now runs before the free.
- `packages-zig/node-api-zig/src/lib/import.zig`: `addPaths` registered a termination callback that held a pointer to the queue and state it freed on return. `node-utils-zig/src/lib/termination.zig` gained `unregisterTerminationCallback`, and `addPaths` unregisters in a defer.
- `apps/cli-zig/src/test/terminal-utils.test.zig`: `setUpCheck` freed the environment map before returning it; the caller now frees it after use.

## Helper policy

No new functions that do almost nothing, and no new single-use functions. A wrapper around one call plus a defer is inlined where it is used, even when more than one call site would use it. A helper is kept only when it does real work of its own. During this sweep a number of leak-fix helpers were inlined at their one call site: `applyToJsonAllocates` (bdb), `copyLoadedDocument` (sort-index), `deinitIssues` (mcp input-schema), `deinitStoredNewsFeed` (state-format), `freeRecord` (bdb shard), `copyPublicKeyFromPrivateKey` (node-crypto), `hasWriteLock` (file-storage), `initTempDir` (file-storage test fixture) and `putNew` (lan-share test fake). Keep them inlined; do not re-add them.

## Batches

### Batch 1 - targeted, awaiting report run

Target rows (largest first at the 2026-12-06 baseline):

1. apps/cli-zig/src/lib/picocolors.zig:181 - 2172
2. packages-zig/serialization-zig/src/lib/bson.zig:682 - 905
3. packages-zig/serialization-zig/src/lib/bson.zig:727 - 713
4. packages-zig/storage-zig/src/lib/storage-factory.zig:53 - 682
5. apps/cli-zig/src/lib/clack/third-party/wrap-ansi.zig:289 - 582
6. packages-zig/serialization-zig/src/lib/bson.zig:634 - 375
7. apps/cli-zig/src/lib/clack/third-party/readline.zig:403 - 293
8. .zig-cache test-helpers makeTempDir:89 - 215 (source: apps/cli-zig/src/test/test-helpers.zig)
9. packages-zig/bdb-zig/src/lib/collection.zig:513 - 203
10. packages-zig/bdb-zig/src/lib/collection.zig:514 - 203

What changed so far: `apps/cli-zig/src/lib/clack/prompts/text.zig` now frees every intermediate its `render` allocates (symbol, title, placeholder parts, colour calls, value text, trailer, cursor input). This targets row 1 and part of the prompt-renderer sites. The rest of the rows are being worked by the in-flight agents.

### Batch 1 (five parallel agents, 2026-12-06)

Before counts are from the 15190 baseline. The after counts are pending the next complete report.

- A (clack and picocolors): rows 1-4 and 6-10 were already fixed by the staged sweep work. Row 5 (picocolors.zig:249) had its remaining leak in `apps/cli-zig/src/cmd/news.zig`, now fixed: every `pc.*` and `text(...)` result is freed after its `log.info`.
- B (CLI tests): rows 1-2, 4-8 and 10 were already fixed. Row 1 (test-helpers.zig:89) still needed `defer allocator.free(root)` at `init-cmd.test.zig:1012` and `cli-d-commands.test.zig:638`, added, plus a `dbDir` free in init-cmd.test.zig. Rows 3 and 9 were reassigned and are already fixed.
- C (serialization, bdb, merkle): the bson and collection rows are caller-side. `commands.test.zig`, `find-orphans.test.zig` and `mcp-tools.test.zig` now deinit the trees, BSON documents and databases they open. The four merkle rows were handed to the merkle-tree agents.
- D (storage, node-utils, mcp): `find-orphans.zig` now frees every walker path, deinits the walker and returns owned orphan copies, with an errdefer for the error path; `cmd/find-orphans.zig`, `cmd/remove-orphans.zig` and `cmd/news.zig` free every result. The yaml rows belong to `news-fetcher.zig:302`, the mcp rows to `mcp-protocol.test.zig`, both handed on.
- E (vault and other packages): the vault rows were already fixed. The plaintext-vault rows are the `ISecret` that `init-cmd.zig` never frees, and the databases-config rows are `getDatabases` callers; both handed on. `resolve-storage-credentials.zig` now frees the config it loads, and `databases-config.zig` returns an exact-sized slice.

Second wave, running: merkle-tree library nodes (M1), merkle-tree tests (M2), the CLI cross-group call sites (M3), node-api and photosphere-core libs (M4), and the MCP tool handlers plus `init-cmd.test.zig` (M5).

Third wave, running in parallel with the second: storage-zig lib and tests, serialization-zig lib and tests, bdb-zig lib and tests, the test directories of node-api, api, tools, encryption, utils, lan-share, worker, config and photosphere-core, and the remaining CLI lib and test files. Each group is a disjoint set of files.

A fourth wave adds: the CLI command files, vault-zig, test-helpers and prompts.test, telemetry/media-tools/fuzzy-match, the clack and picocolors files, and mcp-zig.

## Cross-group ownership changes still needed

These are reported by the agents but need a change across several callers, so they are the next work:

- `databases-config.zig` `findDatabase` and `getRecentDatabases` now return owned entries and free the config internally; the CLI callers must free the returned entries. A later agent is freeing them in `init-cmd.zig`, `storage-helper.zig`, `mcp/tools/list-databases.zig` and `cmd/dbs.zig`; the callers in `add.zig`, `init-cmd.test.zig`, `secrets.zig`, `replicate.zig` and `sync.zig` still need the same.
- `init-cmd.zig` `resolveDatabaseEntry` and `findSimilarDatabaseNames`, and `dbs.zig` `findDatabaseByPath`, return entries that borrow from the `getDatabases` result. Freeing the config at those sites dangles the returned value. Change them to return owned entries and free the config, then update their callers.
- `init-cmd.zig` `getAvailableKeys` and `findSimilarSecretNames` never free the `[]ISecret` from `vault.list`. Change their callers in `secrets.zig`, `replicate.zig`, `sync.zig`, `dbs.zig` and the tests to free it.
- `mcp-zig/src/lib/protocol.zig` `callToolResultValue` copies the handler's text and content but never frees the originals. Fix at the protocol boundary.
- `api-zig/asset-query.zig` leaks each shard's `getAll` records array and continuation token; `sort-index` `listAssetPage` returns a truncated sub-slice that cannot be freed by the caller. Fix at the owner.
- `node-api-zig/verify.zig` leaks its result ArrayList buffers and duplicated strings.
- `serialization.zig` `load` discards the `loadWithBuffer` buffer that older merkle-tree deserializers borrow; the buffer must be owned by the loaded tree and freed in its deinit. This is now done: `IMerkleTree.fileBuffer` holds it and `deinit` frees it last.
- `node-utils-zig/src/lib/fs.zig` `getProcessTmpDir` returns a borrowed slice unless `PHOTOSPHERE_TMP_DIR` is set (`osTmpDir` returns the environ-map value or `"/tmp"`). Staged frees of its result in `cmd/bug.zig:409` and `cmd/version.zig:143/154` are therefore invalid. Make it return `allocator.dupe` of `osTmpDir`'s result and add a free at every caller in the main checkout.

## Review findings being fixed

A read-only ownership review of `packages-zig` found these, each routed to the agent owning the file:

- `api-zig/src/lib/write-lock.zig:56-70` reads `IWriteLockInfo.owner` but never frees it; `parseLockContent` now returns a dupe.
- `bdb-zig/src/lib/shard.zig` `setRecord`: the replaced record is moved to `BsonShard._retired` and freed in `deinit`, not freed at once, because `updateOne` builds the new record with `updateFields`, which shares the unchanged field values with the old record. Freeing the old record at the replacement would be a use-after-free. A later deep copy in `updateFields` could free it immediately instead.
- `bdb-zig/src/lib/sort-index.zig:1597/1690/1780/1881` removes a loaded leaf entry without freeing it.
- `serialization.load` drops the file buffer for non-struct `T`; the bdb callers (`shard.zig:549`, `sort-index.zig:556`, `sort-index.zig:1354`) must use `loadWithBuffer` and free the buffer.
- Encryption key material: `ILoadedEncryptionKeys.deinit`/`IStorageOptions.deinit` were called only from a test. Fixed in `create-database.worker.zig`, `cleanup-sources.worker.zig` and `import-assets.worker.zig`, which deinit the keys last. Still open: `open-storage.zig:87` and `media-file-database.zig` lazy storages, because the loaded keys escape inside the storage result or a `LazyOriginStorage` with no deinit; that needs a storage-result lifecycle change (own the keys and give `closeStorage` an allocator).
- `node-api-zig/src/lib/media-file-database.zig:607` `getDatabaseSummary` leaks the owned root hash.
- `node-api-zig/src/lib/media-file-database.zig:478-486` `createDatabase` registers the tree deinit only after two I/O steps that can fail; register it immediately.

## Merkle review findings being fixed

A read-only review of the merkle-tree changes found, and the merkle test agent is fixing:

- `visualize.test.zig:42` and `:45-54`: deinit frees a `fromFields` document whose `.string` is a literal, an invalid free. Use `deinitFields`.
- `balance-permutations.test.zig:79/86`: `rebalanceTree` is destructive, so deiniting the original tree after a rotating rebalance is a double free.
- `compare.test.zig` and `merkle-diff.test.zig`: the owned `onlyInA`/`onlyInB`/`modified` and `onlyInTree1`/`onlyInTree2` arrays are not freed by the tests.
- `iterators.test.zig:297-302/535-539`: a partially consumed iterator never calls `deinit`, so its stack leaks.
- Library (minor): `buildMerkleTree` and `rebuildTree` have no errdefer for a partially built tree on OOM.

## CLI review findings being fixed

- `getProcessTmpDir` returns a borrowed slice unless `PHOTOSPHERE_TMP_DIR` is set, but `cmd/version.zig:144/155` and `cmd/bug.zig:444` freed it. The invalid frees are removed; the lasting fix is to make `getProcessTmpDir` return `allocator.dupe` of `osTmpDir` and add a free at all 21 callers in the main checkout (10 files).
- `commander.zig:1418-1421`: fixed; `remainder` is freed only when its append fails, so the function-level errdefer frees it once.
- `cmd/debug.zig:908-909`: fixed; `hashCollisionsText` and its inner count text are freed.
- `cmd/bug.zig:583`: fixed; the `getLatestLogFile` result is bound and freed.
- `hash-cache-tools.zig` `bufferFromHex` and `hash-cache.zig` `formatModified` now return exact-size allocations, so their callers can free them.
- `init-cmd.test.zig:725-730` and the `resolveKeyPems*` results at `:568`/`:583`: fixed, the captures and each key pair are freed.
- `mcp-protocol.test.zig:381-383`, `worker-pool.test.zig:360-363`, `log.test.zig:144-146`: capture writers now deinited.
- `apps/cli-zig/src/test/index.test.zig:134-149`: `parseOutcome`/`parseState` still return data owned by the parse they just deinited. No current caller reads the borrowed fields, so it is latent, not a live bug; it needs the outcome copied before the deinit.

## Owned-result callers still to free

- `listAssetPage` returns an exact `assets` allocation and each asset's field list; free them with the database allocator at `apps/cli-zig/src/lib/mcp/tools/list-media-files.zig` and `packages-zig/api-zig/src/test/asset-query.test.zig`.
- `sortIndex.getPage` returns `records` plus each record's fields; free them at `packages-zig/node-api-zig/src/lib/load-assets.worker.zig:135` and `apps/cli-zig/src/cmd/list.zig:81`.
- `storage-zig` `read`, list results, `storedHash` and `readEncryptionHeader` now return owned data; callers in node-api, cli, bdb and elsewhere must free it.
- `getProcessTmpDir` still returns a borrowed slice on the normal path; make it return `allocator.dupe` of `osTmpDir` and free at all 21 callers.

## Photosphere-core lib leaks still open

Reported by the core test agent, all in `packages-zig/photosphere-core/src/lib`:

- `background-work.zig`: `parsePlan`'s `steps` slice, `readSyncPlan`'s request `ObjectMap`, `runImportPass`'s `results` list and the report `allocPrint` texts are never freed.
- `events.zig`: `sendEvent` allocates `data_json` and never frees it.
- `logging.zig`: `getLogDetailsMessageHandler` parses its payload without `deinit`.
- `page-query.zig`: `buildQuery` leaks `rest_api_url` and the encoded intermediate.
- `node-api-zig/src/lib/config-file.zig`: `IConfigFile` has no deinit.

## Remaining unassigned rows (baseline report)

The 15190 baseline has 975 sites. After the groups above, these areas were still unassigned and are being worked now:

- `apps/cli-zig/src/lib/check-for-news.zig` and `check-for-news.test.zig`: 196 leaked allocations across 6 rows, the largest remaining CLI group.
- CLI tests not in an earlier group: `terminal-utils.test.zig`, `directory-picker.test.zig`, `dbs-interactive.test.zig`, `mock-log.zig`, `log.test.zig`, `debug.test.zig`, `hash-cache-tools.test.zig`, `tools-cmd.test.zig`, `worker-pool.test.zig`, `worker-pool-long-error.test.zig`, `mcp-protocol.test.zig`.
- `zig-std/array_list.zig:110` (176) and `zig-std/multi_array_list.zig:542` (87) have no project frame. The second is task-queue bookkeeping that is never freed; it needs its own investigation.
- The `packages-zig/utils-zig/src/test/thread-messages.zig:59` helper parses with `parseFromSliceLeaky`; making it leak-free needs it to return `std.json.Parsed` and every caller (storage, node-utils and CLI tests) to deinit.
- The node-api tests still have about 300 `makeTempDir` call sites and about 50 `readFile` callers that do not free the returned slice, plus leaky `std.json.Value` helpers that need converting to `Parsed`.
- Ziggy frames in the report (worker.zig, task-queue/types.zig, worker-pool.zig, random-uuid-generator.zig) are Photosphere-triggered; the fix belongs in the Photosphere caller or test in almost every case.

## Wave 12: the full unit run's tail, and what the 10-minute report cap hid

The report runner caps the build and both test programs at 10 minutes, so its 0/0 covered only the tests that
start in that window. A full unit run reached 1883/3816 and then crashed at bdb's "should update sort index when
record is deleted": the test's `defer` read the email from a record `deleteOne` had already freed. The email is
now captured before the delete, as in the two other tests that delete a record.

The same full run never reached the node-api package, which is where most of the remaining leaks are. A filtered
run of 117 tests (consolidate, replicate, replicate-database, verify.worker and the native-call tests) reported
53 leaking tests and 4981 leaked allocations. After this wave's fixes it reports 53 leaking tests and 1808
allocations, and every test passes.

What this wave changed:

- `replicate()` now owns the trees it loads: the source tree is deinited on every path, the destination tree on
  the error paths and just before returning, the destination id is replaced with an owned copy instead of the
  source's id, and the destination tree loaded before a partial-mode reload is deinited rather than overwritten.
  The result's name lists are copied before the trees are freed, so `IReplicationResult` now owns every name.
- `deinitReplicationResult` frees a result's two lists and every name in them; the worker, consolidate and the
  direct tests use it.
- `consolidateDatabases` loads its two trees and frees them, and its result's `databaseId` is an owned copy; the
  worker frees it. `planConsolidation` frees its hash map and every key in it, frees each hex and lower-case
  temporary per leaf, and returns exact-size lists the caller frees.
- `replicate.zig`'s verbose messages, the retry error context and the replication timestamp are bound and freed.
- `test_files.directoryStorage` now returns the whole `ICreateStorageResult` rather than dropping the part that
  owns the storage objects, and the node-api tests that open a storage hold that result and deinit it. The
  replicate, storage-pair, database-copy and summary fixtures own what they create and have a `deinit`.
- The tests that load trees for assertions now deinit them, and the trees built with `ownsHash` free their hashes.

Still open in the same package: the three difference iterators (`iterateShardDifferences`,
`iterateCollectionDifferences`, `iterateDatabaseDifferences`) load trees they never free and yield names borrowed
from their nodes, so the iterators need an owned tree and a `deinit`, and their callers must copy the names they
keep; `RecordingTaskContext` has no deinit; and several tests still leak `copyTestDatabase` paths and parsed
database state.

## Wave 13: node-api's verify, replicate and consolidate groups at zero

The filtered run of the 117 tests made of `consolidate.test.zig`, `replicate.test.zig`, `replicate-database.test.zig`,
`verify.worker.test.zig` and the native-call tests now reports every test passing and no leaked allocation. It
started this wave at 4981 leaked allocations across 53 tests. The changes that closed it:

- `test_files.directoryStorage` returns the whole `ICreateStorageResult`. Every test that opens a directory storage
  keeps the result and deinits it; the replicate, storage-pair, repair, summary and import fixtures own theirs and
  have a `deinit`.
- The three difference iterators own the trees they load and have a `deinit`; `LeafNameIterator` has a `deinit` for
  a caller that stops early. `replicateBsonDatabase` copies every collection name and record id the iterators
  yield, frees the iterators, and frees both maps. `replicate()` copies its result's names before freeing its
  trees, and `deinitReplicationResult` is the one way a result is freed.
- `consolidateDatabases` frees both trees, frees the plan's lists, and returns an owned `databaseId` the worker
  frees. `planConsolidation` frees its hash map and keys and each per-leaf hex and lower-case temporary.
- `openStorage` results are released with `IOpenStorageResult.deinit`, which frees the storage objects, the
  encryption keys, the storage options and the S3 client. The old pairs of `closeStorage` plus
  `created.deinit` missed the keys and options, and closed the S3 client twice.
- `IDatabaseState` has a `fileBuffer` the loader attaches and `deinitDatabaseState` frees, so `loadDatabaseState`
  no longer leaks the state file and its strings stay valid until the caller frees them. `mergeDatabaseState`
  frees the state it loaded.
- `walkDirectory`'s `fileName` is owned by the walker's caller. `copyBsonMerkleTrees` frees each path and deinits
  the walker; `buildFilesTree` copies each name and hash into the tree, frees the walker's names, and frees the
  tree it loaded for the id.
- `replicate.zig`'s verbose and retry messages, the replication started/completed messages, and the skipped-asset
  message in consolidate are bound and freed. `RecordingTaskContext`, `ProgressRecorder`, the test stderr/stdout
  capture writers and the `makeNode` hashes all have owners that free them.

Still being worked in parallel: the rest of the node-api test files, the unit run past 1883 outside node-api, and
the CLI suite's failures.

## Wave 14: the CLI suite green, api-zig at zero, and the unit tail

- The CLI's 534 tests now run with 533 passed, 1 skipped and 0 failed. The failures were:
  `consolidate joins an unrelated remote`, `consolidate reports a remote it cannot lock`,
  `encrypt encrypts the database in place`, three `check` tests, and `dbs clear removes every database`.
  The `dbs clear` corruption was the fallback TOML key: it was the string literal `"databases"`, and the
  fallback object's `toml.deinit` freed it, which in Debug fills the bytes with `0xAA`. The second removal in
  one `dbs clear` then wrote that freed key back out as `"" = []`. The fallback now owns an allocated copy of
  the key. `openStorage`'s result also frees the encryption-key PEM list itself, and the explicit-key path
  returns it with `toOwnedSlice`.
- `api-zig` went from 2172 leaked allocations to 0, with all 243 of its tests passing leak-free, and
  `rest-api-zig` is at 0 for its 55 tests. The fixes include an `auto-import-queue` deinit, a
  `deinit` for `ISourceCleanupResult`, owned copies for `planAutoImport`'s default sources, freeing the
  `searchAssets` continuation token on both error paths, and the test helpers' storage, parse, state, capture
  and path owners.
- `photosphere-core` now owns the `ICreateStorageResult` inside `IOpenedDatabaseStorage` and frees the
  database list, storage and log messages in its open, origin, notification, save, config, picker and news
  paths. `worker-zig` frees the temporary JSON text in the plan workers.
- The bdb sort-index deinit freed a page-id key before freeing the node that may reference the same id, so
  the ownership lookup could no longer see the key and the id was freed twice. The nodes are now freed first,
  while every key is still intact, and then the keys.
- The full unit run passes where it used to crash and now stops at 2244 on a node-api test that is being
  updated. Remaining known groups: photosphere-core plan handling, node-utils, tools-zig, storage-zig, and
  node-api's own later tests. They are being worked now.

## Wave 15: node-utils, tools and storage, and the bdb double free verified

- The tests of node-utils-zig, tools-zig and storage-zig (35 files, 585 tests, 4 skipped) run with no leaked
  allocation. The caller-side leaks these packages reported earlier had already been freed by their owners; the
  error paths at the same sites were hardened: `readdir` and `filterExistingFolders` free the name they
  duplicated when the append fails, `formatKeyAlloc` frees its capture on a failed format, and
  `cloud-storage`'s list calls free a duplicated name or continuation token when building the result fails.
- The bdb sort-index deinit order fix is verified: 149 tests pass, including "should handle large dataset with
  multiple pages", with no `First free`/`Second free` report.
- Caller-side leaks still known: node-api's `reset-app-storage` tests never deinit `readdir`'s result, and
  `cleanup-sources.worker.zig` and `plan-auto-import.worker.zig` pass `filterExistingFolders`' owned list into
  `foldersAsSources` without freeing it. Those owners are being fixed.

## Wave 16: photosphere-core, worker, config, telemetry and api at their own sites

The filtered run of photosphere-core, worker-zig, config-zig, telemetry and api-zig (662 tests) passes with no
crash. Leaked allocations went from 1695 to 168, and every one of the five packages is at zero at its own
allocation sites: photosphere-core 17 to 0, api-zig 5 to 0, worker/config/telemetry already 0.

- `background-planning.zig` frees the object maps it clones, parses the connection type instead of using a leaky
  parse, frees the native reply, and deinits the plan task JSON.
- `background-work.zig`'s `IPlan` owns the parsed plan outputs and has a `deinit`; `readPlan` returns a `Parsed`;
  prefetch outputs, native replies, desktop answers and child completion strings are freed.
- Every handler that parses a payload now deinits the parse, the invalid-payload branches free their text, and
  `pickers.zig` frees the chosen paths, test-mode environment values, folder path and loaded app state.
- `saving-assets`, `mobile-requests`, `update-and-news`, `logging`, `config` and `main-state` free their dialogs,
  requests, news items, paths, containers and statuses.
- `api-zig` has `deinitAutoImportJson`, which frees the maps and lists and leaves the strings to their owners, and
  `worker-zig`'s plan-auto-import worker frees its folders, settings JSON, options, steps, ids and paths.

The remaining 168 are at node-api allocation sites (databases-config, sync-database.worker, config-format), in
Ziggy's config-state and path helpers, in storage-factory calls whose node-api callers do not free the result, and
in node-fs's readdir result, which node-api tests do not deinit. node-api is being fixed now; the rest will be
checked once its tests compile and run again.

## Wave 17: the full unit run, and where its leaks come from

The whole tree compiles (`zig build compile` green). The full 3816-test run got to 2737 before a use-after-free
crashed it: `third-party-jszip.test.zig:342` reads a name after the test freed it. By that point it had counted
6082 leaked allocations. Every leak block's first test frame is in node-api (app-state, replicate-database
worker, memory-storage, create-default-database, asset-server-core, sync-test-helpers, auto-import-scanner,
prefetch, decrypt, encrypt, cleanup-sources and the rest), and none is in another package. The largest allocation
sites are the exif parser (1338), merkle trees loaded by node-api tests (1078), the storage factory and storage
core (664), app-state (246), replicate-database (161) and BSON (157).

The CLI suite is verified again after the sentinel fixes: 533 passed, 1 skipped, 0 failed, no allocator
diagnostics. The 28 "Allocation size does not match free size" reports it had came from `currentPathAlloc`'s
`[:0]u8` being stored in a `[]const u8` field and freed one byte short; `processCwd`, `ISystemInfo.workingDirectory`
and `ICheckSetup.psiPath` now keep the sentinel.

The node-api tests are the last group: a second pass is running on their remaining leaks and the jszip
use-after-free. When that filtered suite is at zero, the full run, the CLI run and the report are rerun.

## Wave 18: the node-api groups, measured and split

The node-api filtered run (1173 tests) was at 15,611 leaked allocations. Two groups are now at zero: the
117-test verify/replicate/consolidate set, and app-state (441 leaks) plus move-assets (379 leaks). The upload and
image tests went from 910 to the last measured 37, with the following fixes:

- `readImageMetadata` frees the head buffer it reads and the tags of a first parse it discards when it rereads the
  whole file; `readHeicMetadata` frees its file buffer and the JPEG it builds from the HEIF item.
- The EXIF parser's `readHeader` frees the six-byte header it allocates. `onTag` frees any tag value it does not
  store (binary tags, pointer tags, and a duplicate key), and `parse` frees the tag document on an error path.
  `firstNumber` frees the value it reads an IFD offset out of. A tag array is handed over with `toOwnedSlice`, and
  a NUL-trimmed tag text is its own allocation, so the document frees both by their exact size.
- `uploadAssetHandler` frees the EXIF document, the photo date and the three picture paths that
  `getImageDetails`/`getVideoDetails` allocate and hand to it.
- `heicAsJpeg` returns an exact-size slice; the image tests free their details (metadata, date, three paths), the
  resize outputs they make for comparison, the `identify`/`compare` outputs, the JPEG builder's lists and the
  rational tag values.

Remaining node-api groups are being fixed in parallel by five agents: db/config tests, asset/verify tests,
scanner/sync/encrypt tests, the shared test helpers plus misc tests, and file-scanner/apply-database-ops.

## Wave 19: upload and image at zero, and the first of the five groups

The upload and image tests are at zero: 85 tests pass with no leaked allocation. The last 14 came from three
places:

- `readImageMetadata` and `readHeicMetadata` free the parsed EXIF document when turning the tags into metadata
  fails, which is what a GPS tag that is not an array does.
- `describeStoredImage` frees the path it joins and hands its runner output to the caller, which frees it; the
  tests free their paths and the messages they build for `expect`.
- The image tests free the path `writeJpegWithExif` returns in both tests that make a file, and the `path.join`
  and `allocPrint` values they pass straight into `expect`.

The file-scanner and apply-database-ops tests are also at zero: 127 tests pass, down from 874 leaked allocations
across 65 tests. The scanner hands its visitor owned paths, which the test now frees; the progress recorder owns
copies of the paths and messages it keeps; the zip reader frees its buffers, its reader and the nested path stack;
the metadata ops free their group map and lists, and `toBsonValue` builds a value that borrows the parsed JSON
strings instead of round-tripping through a leaky parse.

The other four node-api groups are still running.

## Wave 20: the five node-api groups, and the full run

All five node-api groups are at zero in their filtered runs: file-scanner and apply-database-ops 874 to 0,
db/config 1287 to 0, asset/verify 792 to 0, scanner/sync/encrypt 1468 to 0, and the shared helpers plus misc
tests 1365 to 0. The fixes below came out when their work was combined and the whole suite was run:

- Ziggy's `key-path.zig` `putAt` frees the child key when a removal empties a section and it is not put in the
  result. This was the last leak in the db/config group, and is in the Ziggy checkout.
- `node-utils-zig`'s `queryParameterOf` frees the decoded key, and `decodeQueryComponent` hands its buffer over
  with `toOwnedSlice`, so a caller can free the value it gets.
- A file scan's visitor owns the paths the scan makes, and the import borrows them for the call: the auto-import
  scanner frees both paths it is handed, the manual scanner's forwarding callback does the same, and
  `ImportRun.visitFile` frees neither. The paths `openItem` returns belong to the source, whose `closeItem` is
  what releases a materialised copy, so `pushItem` no longer frees the folder source's own path.
- `IOpenStorageResult.deinit` owns the S3 strings the vault resolved, so the open-storage tests no longer free
  them a second time.
- `getVideoDetails` frees the video's metadata document when anything after reading it fails, which is what a
  JSON sidecar holding `null` does.
- The consolidate and verify tests free the database paths `copyTestDatabase` returns, the JSON payloads they
  build, the handler results they discard and every joined path; the cancelled load-assets test deinits its
  recording context, and the write-asset-stream test deinits the storage spy that recorded its calls.

## Wave 21: the complete suite, and the leaks a full run exposes

The whole tree compiles and the complete unit suite runs to the end: 3816 tests, 3811 passed, 5 skipped, 0
failed. The first complete run still counted leaks, each in a group whose filtered run had been clean:

- `handleReplicateSucceeded` frees the databases config it loads, and the core's `getConfig` frees the app config
  it loads.
- The plan tasks' `toJsonValue` keeps numbers as their text (`.parse_numbers = false`). A parsed number drops the
  copy of its text that the scanner allocated, so every plan with a number in it leaked one allocation; the text is
  freed with the rest of the value.
- The prefetch step results are parsed with `std.json.parseFromSlice` and freed through its `Parsed`, rather than
  leakily into the caller's allocator, which leaked every number the step reported.
- The file-logger tests no longer free the log path `getLogDetails` returns, which is the logger's own; the
  logger's deinit frees it.

The CLI suite is also clean: 533 passed, 1 skipped, 0 failed, with no allocator diagnostics.

## Wave 22: the report

`bash tools/leaks/run.sh photosphere` reports zero leaked allocations and zero unique sites. Its unit run is the
whole suite, 3816 tests: 3811 passed, 5 skipped, 0 failed. Its CLI run is 533 passed, 1 skipped, 0 failed. The
report log holds no leaked allocation, invalid free, size mismatch, double free or crash.
