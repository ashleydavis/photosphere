# Repair merkle tree metadata from storage

## Decisions not approved by a human
- `psi repair --commit` runs the repair and writes all changes. `psi repair --dry-run` runs the same checks and reports what would change without writing anything.
- With neither `--commit` nor `--dry-run`, `psi repair` prints its usage and tells the user to use `--dry-run` or `--commit`. With both, it prints the same usage and says both cannot be used at once.
- Every `psi repair --commit` run always refreshes the merkle tree's stored size and modified time from the database's own storage as part of the repair.
- Repair changes only `size` and `lastModified` on leaves for files that exist in storage and in the tree. It never changes content hashes, file contents, or missing leaves.

## Acceptance criteria
- `psi repair --commit` performs the repair and writes all changes.
- `psi repair --dry-run` performs the same checks and reports what would change without changing any file, database record or merkle tree leaf.
- `psi repair` with neither flag prints usage for `psi repair` and tells the user to use `--dry-run` or `--commit`.
- `psi repair --dry-run --commit` prints the same usage and says both flags cannot be used at once.
- Every `--commit` repair run updates every tree leaf whose stored size or modified time differs from the database's storage listing and saves `.db/files.dat`.
- The update works on local and S3 storage, including encrypted databases.
- Content hashes and file contents are unchanged.
- Leaves whose files are not in storage are left untouched; storage files with no tree leaf are ignored.
- Internal tree sizes are recalculated after leaf sizes change.
- Running repair again changes nothing in the tree.

## Overview
Some existing databases have merkle tree leaf sizes and modified times copied from another database by sync, so they do not match the files in the database's own storage. `psi verify` then hashes every file. Users cannot tell this is wrong, so repair corrects it automatically on every run. `psi repair` requires either `--commit` to make the repair or `--dry-run` to perform the same work and report what would change without writing. After the existing file and record checks finish, repair streams the database's own storage listing, updates each matching tree leaf's stored size and modified time, recalculates internal sizes and saves the tree.

## Issues

## Steps
- [x] 1. Edit `packages-zig/node-api-zig/src/lib/repair.zig` for the metadata refresh:
   - Add `dryRun: bool = false` to `IRepairOptions`.
   - Import `IListInfoResult = storage_zig.storage.IListInfoResult`, `CompareNames = merkle_tree_zig.merkle_tree.compareNames` if it is public, and `findItemInTree = merkle_tree_zig.merkle_tree.findItemInTree` if needed for the collation fallback.
   - Add a local `ListInfoOperation` retry operation with `storage: IStorage` and `next: ?[]const u8`, and `run` calling `self.storage.listInfo(allocator, io, "", 1000, self.next)`.
   - Add `fn findLeafInTree(node: ?*SortNode, targetName: []const u8) ?*SortNode` using the same binary search as `verify.zig` (`compareNames` against `right.minName`, falling back to `findItemInTree` only when names collate equal but differ byte for byte).
   - Add `fn recalculateSizes(node: ?*SortNode) void` that walks children first and sets each internal node's `size` to the sum of its children's `size`.
   - Add `fn refreshTreeMetadata(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, merkleTree: *IMerkleTree, progressCallback: ?ProgressCallback, dryRun: bool) !u64` returning the number of leaves whose metadata differs:
     - Stream listing pages using `ListInfoOperation`, `retry` with 3 attempts, 1000 ms, scale 2, 30000 ms and context `"Failed to list the database files"`. Process each page's files and free the page with `defer page.deinit(allocator)` before requesting the next page. Copy the next token before freeing the page, freeing the previous token. Never collect the database's files into a list in memory.
     - For each listed file, call `findLeafInTree(merkleTree.sort, file.path)`. Skip when null.
     - When `leaf.size != file.length` or `leaf.lastModified == null` or `leaf.lastModified.? != file.lastModified`, increment the updated count; when `!dryRun`, set `leaf.size = file.length`, `leaf.lastModified = file.lastModified` and `merkleTree.dirty = true`.
     - Report progress with `reportProgress(io, log, progressCallback, "Checking file metadata... {d} updated", .{updated})` after each page.
     - After listing, when `!dryRun and merkleTree.dirty`, call `recalculateSizes(merkleTree.sort)`.
     - Return the updated count.
   - In `repair()`, after the `nodeIterator` loop finishes and after the database records are committed, call `refreshTreeMetadata(allocator, io, log, assetStorage, &merkleTree, progressCallback, options.dryRun)`. This ordering keeps `checkFile` seeing the old metadata and hashing files whose metadata differs, so corruption checks are not skipped.
   - After `refreshTreeMetadata`, when `!options.dryRun and merkleTree.dirty`, call `tree.saveMerkleTree(allocator, io, log, &merkleTree, assetStorage)`.
   - Summary: Added `dryRun` to `IRepairOptions` and `refreshTreeMetadata` streaming one listing page at a time, with `recalculateSizes` and the tree save after the file/record checks. Per the user's request, the duplicated listing operation was moved to `retry-operations.zig` and the leaf lookup to `tree.zig` as shared helpers rather than duplicated in `repair.zig`.
- [x] 2. Edit `packages-zig/node-api-zig/src/lib/repair.zig` for dry-run mode:
   - Pass `options.dryRun` to `checkFile`, `repairFile`, `tryRepairFile` and `repairAssetRecord`.
   - In `tryRepairFile`, after the source existence, source info and source hash checks pass, when `dryRun` is true return true without calling `assetStorage.writeStream`, `assetStorage.info`, reading the copied file or hashing it. The source hash check still runs.
   - In `repairAssetRecord`, when `dryRun` is true, still report progress and append `nodeName` to `recordsRepaired` for a missing record or a wrong record hash, but skip `InsertOneOperation`, `UpdateOneOperation` and updating `recordIdToHash`.
   - In `repair()`, when `options.dryRun` is true, skip `bsonDatabase.commit(io, log)`, skip `tree.stampDatabaseStateLocked`, skip the tree save and any file write, and still free `ownedStrings` and `ownedValueArrays` after the node loop.
   - Summary: Threaded `dryRun` through file and record repair; dry-run validates source files and reports repaired/record lists without writing files, records, state or tree.
- [x] 3. Edit `apps/cli-zig/src/cmd/repair.zig`:
   - Add `commit: ?bool = null` and `dryRun: ?bool = null` to `IRepairCommandOptions` with comments.
   - Add a `printRepairUsage(log)` helper that logs `Usage: psi repair --db <path> --source <path> --dry-run` and `       psi repair --db <path> --source <path> --commit`.
   - At the start of `repairCommand`, before loading the target or source:
     - If `options.commit` and `options.dryRun` are both true, log the error `Both --dry-run and --commit cannot be used at once.`, call `printRepairUsage(log)` and exit with code 1.
     - If neither is true, log the error `Specify --dry-run to see what would change or --commit to make the repair.`, call `printRepairUsage(log)` and exit with code 1.
   - Pass `.dryRun = options.dryRun orelse false` to `repair(...)`.
   - When dry-run is true, log `Checking what repair would change for database:` and the progress `Checking database...`, print `Repair dry run - processed {d} files.`, label the lists as what would change (`Files that would be repaired:`, `Records that would be repaired:`) and end with `Dry run completed - no changes were made` or `Dry run completed - no changes needed`.
   - Summary: Added CLI options, usage validation for neither/both flags, dry-run headings/labels/status, and passed `dryRun` to repair.
- [x] 4. Edit `apps/cli-zig/index.zig`:
   - Add boolean `--commit` and `--dry-run` options to `repairDefinition`, with descriptions `Make the repair changes.` and `Show what repair would change without making any changes.`.
   - In `repairAction`, set `.commit = flagValue(options, "commit")` and `.dryRun = flagValue(options, "dryRun")` on the repair options.
   - Summary: Added the two boolean CLI options and parsed both into the repair outcome.
- [x] 5. Update existing repair invocations to pass `--commit`:
   - `apps/cli-zig/src/examples.zig` repair examples.
   - `apps/cli-zig/src/cmd/verify.zig` repair follow-up command and the expected strings in `apps/cli-zig/src/test/cli-d-commands.test.zig`.
   - `apps/cli-zig/smoke-tests-zig/70-s3-verify-repair/test.sh`, `apps/cli-zig/smoke-tests-zig/64-config-timestamps/test.sh` and `apps/cli-zig/smoke-tests-zig/lib/functions.sh`.
   - Existing repair invocations in `apps/cli-zig/src/test/commands.test.zig` and `apps/cli-zig/src/test/index.test.zig`.
   - Summary: Updated examples, verify hints, smoke scripts and existing CLI test invocations to pass `--commit`, and updated the expected verify hint strings.
- [x] 6. Add and update tests:
   - In `packages-zig/node-api-zig/src/test/repair.test.zig`, add:
     - `test "repair refreshes leaf size and modified time from storage and preserves content hashes"` using a temporary database or `MemoryStorage` with a saved merkle tree. Set leaf size and modified time to different values, save, run `repair`, reload the tree and assert the leaf now has the storage values and the same content hash.
     - `test "repair recalculates internal node sizes after refreshing metadata"` with at least two leaves, change both leaf sizes, run `repair`, assert the root and parent `size` equal the sums.
     - `test "repair leaves missing leaves untouched and ignores files without a leaf"` with a tree leaf absent from storage and a storage file absent from the tree; assert the tree leaf is unchanged.
     - `test "repair does not rewrite the merkle tree when metadata already matches"`; assert the tree file is not saved again.
     - `test "repair dry run reports missing and corrupted files without changing them"`; assert the result lists what would be repaired and the files are unchanged.
     - `test "repair dry run reports wrong and missing records without changing them"`; assert the records are unchanged and `recordsRepaired` lists them.
     - `test "repair dry run reports metadata leaves it would update without changing the tree"`; assert the leaf sizes and modified times are unchanged.
   - In `apps/cli-zig/src/test/commands.test.zig`, add:
     - `psi repair` with neither flag prints usage containing `--dry-run` and `--commit`, tells the user to use one of them, exits 1 and changes nothing.
     - `psi repair --dry-run --commit` prints usage and says both cannot be used at once, exits 1 and changes nothing.
     - `psi repair --dry-run` on a damaged database reports what would change, exits 0 and leaves the database unchanged.
     - Update existing repair tests to pass `--commit` and assert the repair still happens.
   - In `apps/cli-zig/src/test/index.test.zig`, assert `--commit` and `--dry-run` parse into the repair options.
   - Summary: Added the seven repair unit tests, three CLI flag/dry-run tests, the metadata refresh assertion in the existing commit repair test, and parser assertions for both flags.
- [x] 7. Build and run the affected tests and the full Zig test suite.
   - Summary: Full `zig build test` passed, targeted `repair.test.zig` passed (66 unit tests), `zig build compile` passed, and `bun run test:cli:zig` passed all 134 smoke tests. Evidence saved in `tmp/evidence/`.

## Unit Tests
- Repair refreshes leaf size and modified time from storage listing, preserves content hash, and saves the tree.
- Repair recalculates internal node sizes.
- Repair ignores leaves missing from storage and files with no leaf.
- Repair leaves an already matching tree unsaved.
- Repair dry run reports missing and corrupted files without changing them.
- Repair dry run reports wrong and missing records without changing them.
- Repair dry run reports metadata leaves it would update without changing the tree.

## Smoke Tests
- Run the CLI repair test in `commands.test.zig`; it exercises the real command against a copied database with `--commit`.
- Add one CLI assertion in `commands.test.zig` that a database with a deliberately altered tree leaf size or modified time, repaired with `--source --commit`, has the leaf corrected in `.db/files.dat` afterward.
- Add CLI assertions in `commands.test.zig` for `psi repair` with neither flag printing usage and exit code 1, `psi repair --dry-run --commit` printing usage and the conflict message with exit code 1, and `psi repair --dry-run` reporting changes without changing the database.
- Run `bun run test:cli:zig` to cover the existing CLI smoke suite.

## Verify
- `zig build test` passes and its output is saved to `tmp/evidence/tests`.
- `zig build test -Dtest-file=node-api-zig/repair.test.zig` passes; output saved to `tmp/evidence/tests`.
- `zig build compile` passes; output saved to `tmp/evidence/compile`.
- `bun run test:cli:zig` passes; output saved to `tmp/evidence/tests`.
- No CI-only checks are required.

## Review
- [x] The code compiles (evidence in `tmp/evidence/compile`).
- [x] All tests have passed (evidence in `tmp/evidence/tests`).
- [x] Acceptance criteria has been met (evidence in `tmp/evidence/acceptance`, including screenshots for GUI apps).
- [x] The documentation is updated and accurate to the code. When the plan had a documentation review stop and the human approved the documentation, the code conforms to the approved documentation. Otherwise the documentation conforms to the code. Check the documentation against the rules too.
- [x] Local project rules have been followed.
- [x] Global rules have been followed.

## Reviewed
- [ ] The code compiles (evidence in `tmp/evidence/compile`).
- [ ] All tests have passed (evidence in `tmp/evidence/tests`).
- [ ] Acceptance criteria has been met (evidence in `tmp/evidence/acceptance`, including screenshots for GUI apps).
- [ ] The documentation is updated and accurate to the code. When the plan had a documentation review stop and the human approved the documentation, the code conforms to the approved documentation. Otherwise the documentation conforms to the code. Check the documentation against the rules too.
- [ ] Local project rules have been followed.
- [ ] Global rules have been followed.

## Review issues

## Notes
- `psi repair` requires exactly one of `--dry-run` or `--commit`. Neither prints usage and tells the user to use `--dry-run` or `--commit`; both print usage and say both cannot be used at once.
- `--dry-run` runs the same source hash checks, file checks, record checks and metadata listing as `--commit`, but skips all writes, commits, stamps and tree saves.
- Every `--commit` repair refreshes merkle tree metadata automatically, so users never need to know their tree metadata is wrong.
- The refresh runs after the file checks so a metadata mismatch still triggers the content hash check that detects corruption.
- The refresh uses the storage listing rather than one `info` call per leaf so it stays linear for large local and S3 databases. It streams one listing page at a time and frees the page before requesting the next, so it never loads the database's full file list into memory. It uses the merkle tree that repair already loads.
- No documentation changes are part of this plan.
