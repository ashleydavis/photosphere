# Repair merkle tree metadata from storage

## Decisions not approved by a human
- Every `psi repair` run always refreshes the merkle tree's stored size and modified time from the database's own storage as part of the repair. There is no option, separate command or separate output section for it.
- Repair changes only `size` and `lastModified` on leaves for files that exist in storage and in the tree. It never changes content hashes, file contents, or missing leaves.

## Acceptance criteria
- Every repair run updates every tree leaf whose stored size or modified time differs from the database's storage listing and saves `.db/files.dat`.
- The update works on local and S3 storage, including encrypted databases.
- Content hashes and file contents are unchanged.
- Leaves whose files are not in storage are left untouched; storage files with no tree leaf are ignored.
- Internal tree sizes are recalculated after leaf sizes change.
- Running repair again changes nothing in the tree.

## Overview
Some existing databases have merkle tree leaf sizes and modified times copied from another database by sync, so they do not match the files in the database's own storage. `psi verify` then hashes every file. Users cannot tell this is wrong, so repair corrects it automatically on every run. After the existing file and record checks finish, repair streams the database's own storage listing, updates each matching tree leaf's stored size and modified time, recalculates internal sizes and saves the tree.

## Issues

## Steps
1. Edit `packages-zig/node-api-zig/src/lib/repair.zig`:
   - Import `IListInfoResult = storage_zig.storage.IListInfoResult`, `CompareNames = merkle_tree_zig.merkle_tree.compareNames` if it is public, and `findItemInTree = merkle_tree_zig.merkle_tree.findItemInTree` if needed for the collation fallback.
   - Add a local `ListInfoOperation` retry operation with `storage: IStorage` and `next: ?[]const u8`, and `run` calling `self.storage.listInfo(allocator, io, "", 1000, self.next)`.
   - Add `fn findLeafInTree(node: ?*SortNode, targetName: []const u8) ?*SortNode` using the same binary search as `verify.zig` (`compareNames` against `right.minName`, falling back to `findItemInTree` only when names collate equal but differ byte for byte).
   - Add `fn recalculateSizes(node: ?*SortNode) void` that walks children first and sets each internal node's `size` to the sum of its children's `size`.
   - Add `fn refreshTreeMetadata(allocator: std.mem.Allocator, io: std.Io, log: ILog, assetStorage: IStorage, merkleTree: *IMerkleTree, progressCallback: ?ProgressCallback) !u64` returning the number of updated leaves:
     - Stream listing pages using `ListInfoOperation`, `retry` with 3 attempts, 1000 ms, scale 2, 30000 ms and context `"Failed to list the database files"`. Free each page with `defer page.deinit(allocator)` and copy the next token before freeing the page, freeing the previous token.
     - For each listed file, call `findLeafInTree(merkleTree.sort, file.path)`. Skip when null.
     - When `leaf.size != file.length` or `leaf.lastModified == null` or `leaf.lastModified.? != file.lastModified`, set `leaf.size = file.length`, `leaf.lastModified = file.lastModified`, set `merkleTree.dirty = true`, and increment the updated count.
     - Report progress with `reportProgress(io, log, progressCallback, "Checking file metadata... {d} updated", .{updated})` after each page.
     - After listing, when `merkleTree.dirty`, call `recalculateSizes(merkleTree.sort)`.
     - Return the updated count.
   - In `repair()`, after the `nodeIterator` loop finishes and after the database records are committed, call `refreshTreeMetadata(allocator, io, log, assetStorage, &merkleTree, progressCallback)`. This ordering keeps `checkFile` seeing the old metadata and hashing files whose metadata differs, so corruption checks are not skipped.
   - After `refreshTreeMetadata`, when `merkleTree.dirty`, call `tree.saveMerkleTree(allocator, io, log, &merkleTree, assetStorage)`.
2. Add tests in `packages-zig/node-api-zig/src/test/repair.test.zig`:
   - Add `test "repair refreshes leaf size and modified time from storage and preserves content hashes"` using a temporary database or `MemoryStorage` with a saved merkle tree. Set leaf size and modified time to different values, save, run `repair`, reload the tree and assert the leaf now has the storage values and the same content hash.
   - Add `test "repair recalculates internal node sizes after refreshing metadata"` with at least two leaves, change both leaf sizes, run `repair`, assert the root and parent `size` equal the sums.
   - Add `test "repair leaves missing leaves untouched and ignores files without a leaf"` with a tree leaf absent from storage and a storage file absent from the tree; assert the tree leaf is unchanged.
   - Add `test "repair does not rewrite the merkle tree when metadata already matches"`; assert the tree file is not saved again.
3. Check the existing repair tests in `packages-zig/node-api-zig/src/test/repair.test.zig` and `apps/cli-zig/src/test/commands.test.zig`. Update assertions only where they inspect the merkle tree after repair and now see the refreshed stored size and modified time.
4. Build and run the affected tests and the full Zig test suite.

## Unit Tests
- Repair refreshes leaf size and modified time from storage listing, preserves content hash, and saves the tree.
- Repair recalculates internal node sizes.
- Repair ignores leaves missing from storage and files with no leaf.
- Repair leaves an already matching tree unsaved.

## Smoke Tests
- Run the CLI repair test in `commands.test.zig`; it exercises the real command against a copied database.
- Add one CLI assertion in `commands.test.zig` that a database with a deliberately altered tree leaf size or modified time, repaired with `--source`, has the leaf corrected in `.db/files.dat` afterward.
- Run `bun run test:cli:zig` to cover the existing CLI smoke suite.

## Verify
- `zig build test` passes and its output is saved to `tmp/evidence/tests`.
- `zig build test -Dtest-file=node-api-zig/repair.test.zig` passes; output saved to `tmp/evidence/tests`.
- `zig build compile` passes; output saved to `tmp/evidence/compile`.
- `bun run test:cli:zig` passes; output saved to `tmp/evidence/tests`.
- No CI-only checks are required.

## Review
- [ ] The code compiles (evidence in `tmp/evidence/compile`).
- [ ] All tests have passed (evidence in `tmp/evidence/tests`).
- [ ] Acceptance criteria has been met (evidence in `tmp/evidence/acceptance`, including screenshots for GUI apps).
- [ ] The documentation is updated and accurate to the code. When the plan had a documentation review stop and the human approved the documentation, the code conforms to the approved documentation. Otherwise the documentation conforms to the code. Check the documentation against the rules too.
- [ ] Local project rules have been followed.
- [ ] Global rules have been followed.

## Reviewed
- [ ] The code compiles (evidence in `tmp/evidence/compile`).
- [ ] All tests have passed (evidence in `tmp/evidence/tests`).
- [ ] Acceptance criteria has been met (evidence in `tmp/evidence/acceptance`, including screenshots for GUI apps).
- [ ] The documentation is updated and accurate to the code. When the plan had a documentation review stop and the human approved the documentation, the code conforms to the approved documentation. Otherwise the documentation conforms to the code. Check the documentation against the rules too.
- [ ] Local project rules have been followed.
- [ ] Global rules have been followed.

## Review issues

## Notes
- Every repair refreshes merkle tree metadata automatically, so users never need to know their tree metadata is wrong.
- The refresh runs after the file checks so a metadata mismatch still triggers the content hash check that detects corruption.
- The refresh uses the storage listing rather than one `info` call per leaf so it stays linear for large local and S3 databases.
- No documentation changes are part of this plan.
