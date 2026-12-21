# Fix sync to record the target storage metadata

## Decisions not approved by a human
- Sync records the target storage's stored size and modified time in the target merkle tree, which requires one target `info` request per copied file.

## Acceptance criteria
- After a sync copies a file into the target, the target merkle tree leaf has the target storage's stored size and modified time.
- Normal copies and verbatim copies between encrypted databases both record the target storage's metadata.
- The partial-target branch, which records an origin file without copying it, keeps the source tree's metadata.
- A second sync does not copy the same file again or change its target metadata.
- Existing sync tests pass.

## Overview
Sync copied the source tree's `length` and `lastModified` into the target tree. Those values describe the source storage, not the target storage, so `psi verify` compares them against the target listing and treats every synced file as changed, and the fast listing verify runs the slow per-file hash path. Sync must read the target storage's actual stored metadata after copying a file and record that in the target tree.

## Issues

## Steps
- [x] 1. Edit `packages-zig/node-api-zig/src/lib/sync.zig`, function `copyFile`:
   - After `bytes.target.writeStreamHashed` returns, read the copied target file's metadata once with `const copiedFileInfo = try bytes.target.info(allocator, io, fileName) orelse return errors.throwError("Failed to copy {s} to target db.", .{fileName});` and keep `defer copiedFileInfo.deinit(allocator);`.
   - In the `if (!verifiedByTheStore)` branch, use that same `copiedFileInfo` for the `bytes.target.readableLength(copiedFileInfo)` check and remove the second `bytes.target.info` call.
   - In the final `upsertItem` call, set `.length = copiedFileInfo.length` and `.lastModified = copiedFileInfo.lastModified` instead of `sourceTreeInfo.length` and `sourceTreeInfo.lastModified`.
   - Remove the unused `sourceTreeInfo` lookup from the non-partial copy path; keep the source tree lookup in the partial-target branch that does not write a file.
   - Replace the comment above `upsertItem` with one saying the target tree records the target storage's stored size and modified time.
   - Summary: Updated `copyFile` in `sync.zig` to read `bytes.target.info` once after `writeStreamHashed`, use it for the length check and for the `upsertItem` `length` and `lastModified`, remove the non-partial `sourceTreeInfo` lookup, and updated the comment.
- [x] 2. Update `packages-zig/node-api-zig/src/test/sync-verbatim-push.test.zig`:
   - Rename the test `"records the file in the target's tree as the source's tree has it"` to describe target storage metadata.
   - Assert the target tree leaf hash equals the copied hash, and its `length` and `lastModified` equal `target.storage.storage().info(allocator, io, fileName)` values.
   - Add a test where the source tree metadata differs from the target storage metadata and assert the target tree leaf takes the target storage values.
   - Summary: Renamed the test to "records the target storage's metadata in the target's tree", compared the target leaf `length` and `lastModified` with the target storage `info`, and added "records the target storage's metadata when the source tree records different values".
- [x] 3. Update `packages-zig/node-api-zig/src/test/sync-encrypted-lengths.test.zig`:
   - Update the test `"the target's tree records the same length as the source's, so the file is not copied again"` to assert the target tree leaf length equals the target storage `info` length, and add a second push assertion that the file is not copied or re-recorded again.
   - Summary: Updated the test to assert the target leaf length and modified time equal the target storage `info`, and added a second push that leaves the source read-stream count and target leaf metadata unchanged.
- [x] 4. Update `packages-zig/node-api-zig/src/test/sync-push.test.zig`:
   - In the partial-target tests, assert the recorded original leaf equals the source tree leaf's length and modified time, because that branch copies no file and keeps source metadata.
   - Summary: Added source-tree length and modified-time assertions for partial-target recorded leaves in `sync-push.test.zig`.
- [x] 5. Check `packages-zig/node-api-zig/src/test/sync-verification.test.zig`, `sync-tree-saves.test.zig`, `sync-duplicate-content.test.zig` and `sync-early-out.test.zig` for assertions about source tree metadata being copied to the target and update them where they encode the old behavior.
   - Summary: `sync-tree-saves`, `sync-duplicate-content` and `sync-early-out` had no metadata-copy assertions. Updated the `sync-verification` test to expect one metadata lookup for the target file and no `storedHash` lookup.
- [x] 6. Build and run the Zig tests and CLI tests.
   - Summary: Ran the affected sync tests, full `zig build test`, `zig build compile`, `bun run test:cli:zig` and `bun run tev`; all passed. Fetched the WebView2 SDK and built the UI bundle required by `zig build compile`. Evidence is in `tmp/evidence/`.

## Unit Tests
- `sync-verbatim-push.test.zig`: target tree leaf has target storage size and modified time after a verbatim copy, and hash is unchanged.
- `sync-verbatim-push.test.zig`: source tree metadata differing from target storage metadata is replaced by target storage metadata in the target tree.
- `sync-encrypted-lengths.test.zig`: target tree length equals target storage `info` length; second push does not copy again.
- `sync-push.test.zig`: partial target branch keeps source tree metadata for files it records without copying.

## Smoke Tests
- Run the existing sync smoke coverage through `bun run test:cli:zig`; no new smoke script is added.

## Verify
- `zig build test` passes and its output is saved to `tmp/evidence/tests`.
- `zig build test -Dtest-file=node-api-zig/sync-verbatim-push.test.zig` and the other edited sync test files pass; the output is saved to `tmp/evidence/tests`.
- `zig build test -Dtest-file=node-api-zig/sync-encrypted-lengths.test.zig` passes; the output is saved to `tmp/evidence/tests`.
- `zig build compile` passes and its output is saved to `tmp/evidence/compile`.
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
- The source tree metadata is still used by the partial-target branch because that branch records a file the target does not store.
- Reading target `info` after each copy adds one target request per copied file. This is the cost of recording the target storage's actual metadata.
- No documentation changes are part of this plan.
