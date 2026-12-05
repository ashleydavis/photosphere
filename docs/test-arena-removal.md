# Test arena removal

The worklist for removing arenas from test code in Photosphere and the sibling Ziggy checkout.

The rule: a test uses `std.testing.allocator`, so the leak checker fails when the test leaks. A test keeps an arena only when the code under test mandates one, meaning the code under test takes an arena, parses with a leaky parser, or is itself an arena.

## Scope

| Repository | Test files with arenas | Arena sites |
| --- | --- | --- |
| Photosphere | 292 | 3206 |
| Ziggy | 45 | 279 |

Production arenas are not part of this work. Photosphere has 30 approved production arenas and Ziggy has 6.

## Why this is not a mechanical replacement

Tests today allocate and free nothing, because the arena frees everything when the test ends. Swapping the allocator to `std.testing.allocator` makes every test fail at the leak check until each allocation it makes is freed, so the change is per test function:

1. Remove the local `ArenaAllocator` and its `defer deinit`.
2. Use `std.testing.allocator`.
3. Add a `defer` free for every allocation the test makes.
4. Run that package's tests and read the leak output. Repeat until the test is green.

A compile and a test run are needed after each package. The changes cannot be verified without them.

## Arenas the code under test mandates

### Photosphere

- `std.json.parseFromSliceLeaky` and `std.json.parseFromValueLeaky`. These have no free path, so the caller must supply an arena.
- Worker `run` functions that take an arena: `config.worker.zig`, `app-state.zig`, `news-state.zig`, `databases-config.zig`.
- `config-file.readSetting`, `state-file.readStateSetting`, `app-config-format.getAppConfig`, `app-config-format.setAppConfig`.
- `asset-server-routes.parseJsonBody`, `streamable-http.parseJsonBody`.
- Telemetry builders that take an arena: `mergeAttributes`, `buildLogPayload`, `buildMetric`, `buildMetricPayload`, `buildTracePayload`.
- A test that tests an arena itself.

### Ziggy

- `std.json.parseFromSliceLeaky` and `std.json.parseFromValueLeaky`.
- The `config-state` package API is arena based: `state.zig`, `typed.zig`, `key-path.zig`, `json-toml.zig`, `config-path.zig`.
- `theme.stateJson`.
- `new_instance.process_environ_map`.
- A test that tests an arena itself.

In a marked file only the tests that call these need an arena. Every other test in the same file is converted.

## Worklist

`*` marks a file that calls one of the arena-taking APIs above. Check each of its tests individually.

### Photosphere: `apps/cli-zig` (41 files, 423 sites)

| File | Sites | |
| --- | --- | --- |
| `apps/cli-zig/src/test/bug.test.zig` | 11 | |
| `apps/cli-zig/src/test/check-for-news.test.zig` | 11 | |
| `apps/cli-zig/src/test/check-for-updates.test.zig` | 3 | |
| `apps/cli-zig/src/test/clack-spinner.test.zig` | 2 | |
| `apps/cli-zig/src/test/clack-utils.test.zig` | 3 | |
| `apps/cli-zig/src/test/cli-a-infrastructure.test.zig` | 11 | |
| `apps/cli-zig/src/test/cli-b-setup.test.zig` | 26 | |
| `apps/cli-zig/src/test/cli-c-databases.test.zig` | 35 | |
| `apps/cli-zig/src/test/cli-d-commands.test.zig` | 13 | * |
| `apps/cli-zig/src/test/cli-d-rest-commands.test.zig` | 7 | |
| `apps/cli-zig/src/test/cmd.test.zig` | 3 | |
| `apps/cli-zig/src/test/commander.test.zig` | 17 | |
| `apps/cli-zig/src/test/commands.test.zig` | 90 | * |
| `apps/cli-zig/src/test/dbs-interactive.test.zig` | 7 | * |
| `apps/cli-zig/src/test/debug.test.zig` | 2 | |
| `apps/cli-zig/src/test/directory-picker.test.zig` | 7 | |
| `apps/cli-zig/src/test/file-logger.test.zig` | 7 | |
| `apps/cli-zig/src/test/find-orphans.test.zig` | 2 | |
| `apps/cli-zig/src/test/format.test.zig` | 16 | |
| `apps/cli-zig/src/test/hash-cache-tools.test.zig` | 2 | |
| `apps/cli-zig/src/test/index.test.zig` | 39 | |
| `apps/cli-zig/src/test/init-cmd.test.zig` | 3 | |
| `apps/cli-zig/src/test/log.test.zig` | 4 | |
| `apps/cli-zig/src/test/mcp-protocol.test.zig` | 15 | |
| `apps/cli-zig/src/test/mcp-tools.test.zig` | 1 | * |
| `apps/cli-zig/src/test/news.test.zig` | 12 | * |
| `apps/cli-zig/src/test/note.test.zig` | 3 | |
| `apps/cli-zig/src/test/picocolors.test.zig` | 4 | |
| `apps/cli-zig/src/test/print-notifications.test.zig` | 12 | * |
| `apps/cli-zig/src/test/process.test.zig` | 2 | |
| `apps/cli-zig/src/test/prompts.test.zig` | 6 | * |
| `apps/cli-zig/src/test/readline.test.zig` | 6 | |
| `apps/cli-zig/src/test/spinner.test.zig` | 4 | |
| `apps/cli-zig/src/test/storage-helper.test.zig` | 9 | |
| `apps/cli-zig/src/test/sync-watch.test.zig` | 4 | |
| `apps/cli-zig/src/test/terminal-utils.test.zig` | 3 | |
| `apps/cli-zig/src/test/tools-cmd.test.zig` | 2 | |
| `apps/cli-zig/src/test/worker-log.test.zig` | 5 | |
| `apps/cli-zig/src/test/worker-pool-long-error.test.zig` | 1 | |
| `apps/cli-zig/src/test/worker-pool.test.zig` | 9 | |
| `apps/cli-zig/src/test/wrap-ansi.test.zig` | 4 | |

### Photosphere: native apps (2 files, 4 sites)

| File | Sites | |
| --- | --- | --- |
| `apps/photosphere/native/macos/src/test/native_calls.test.zig` | 2 | |
| `apps/photosphere/native/windows/src/test/native_calls.test.zig` | 2 | |

### Photosphere: `packages-zig/api-zig` (19 files, 162 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/api-zig/src/test/asset-query.test.zig` | 17 | |
| `packages-zig/api-zig/src/test/auto-import-queue.test.zig` | 7 | |
| `packages-zig/api-zig/src/test/auto-import-settings.test.zig` | 9 | * |
| `packages-zig/api-zig/src/test/auto-import.test.zig` | 10 | * |
| `packages-zig/api-zig/src/test/database-config.test.zig` | 10 | * |
| `packages-zig/api-zig/src/test/database-descriptor.test.zig` | 2 | * |
| `packages-zig/api-zig/src/test/database-op.test.zig` | 4 | * |
| `packages-zig/api-zig/src/test/database-state.test.zig` | 13 | |
| `packages-zig/api-zig/src/test/import-record.test.zig` | 16 | |
| `packages-zig/api-zig/src/test/lan-share-receive.test.zig` | 10 | * |
| `packages-zig/api-zig/src/test/lan-share-resolve.test.zig` | 11 | * |
| `packages-zig/api-zig/src/test/load-assets.test.zig` | 4 | * |
| `packages-zig/api-zig/src/test/op.test.zig` | 7 | * |
| `packages-zig/api-zig/src/test/replicate-database.types.test.zig` | 3 | * |
| `packages-zig/api-zig/src/test/retention-policy.test.zig` | 21 | |
| `packages-zig/api-zig/src/test/save-assets.types.test.zig` | 2 | * |
| `packages-zig/api-zig/src/test/source-cleanup.test.zig` | 7 | |
| `packages-zig/api-zig/src/test/sync-settings.test.zig` | 3 | * |
| `packages-zig/api-zig/src/test/write-lock.test.zig` | 6 | |

### Photosphere: `packages-zig/bdb-zig` (20 files, 423 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/bdb-zig/src/test/cleanup-metadata.test.zig` | 22 | |
| `packages-zig/bdb-zig/src/test/collection.test.zig` | 47 | |
| `packages-zig/bdb-zig/src/test/continuation-token.test.zig` | 5 | |
| `packages-zig/bdb-zig/src/test/database.test.zig` | 22 | |
| `packages-zig/bdb-zig/src/test/duplicate-document.test.zig` | 3 | |
| `packages-zig/bdb-zig/src/test/iterate-shards.test.zig` | 3 | |
| `packages-zig/bdb-zig/src/test/json-stable-stringify.test.zig` | 5 | |
| `packages-zig/bdb-zig/src/test/js-value.test.zig` | 12 | |
| `packages-zig/bdb-zig/src/test/locale-compare.test.zig` | 1 | |
| `packages-zig/bdb-zig/src/test/merge-fields.test.zig` | 15 | |
| `packages-zig/bdb-zig/src/test/merge-records.test.zig` | 23 | |
| `packages-zig/bdb-zig/src/test/merge-values.test.zig` | 26 | |
| `packages-zig/bdb-zig/src/test/merkle-tree-ref.test.zig` | 19 | |
| `packages-zig/bdb-zig/src/test/merkle-tree.test.zig` | 16 | |
| `packages-zig/bdb-zig/src/test/metadata.test.zig` | 8 | |
| `packages-zig/bdb-zig/src/test/scenarios.test.zig` | 5 | |
| `packages-zig/bdb-zig/src/test/shard.test.zig` | 34 | |
| `packages-zig/bdb-zig/src/test/sort-index.test.zig` | 100 | |
| `packages-zig/bdb-zig/src/test/update-fields.test.zig` | 15 | |
| `packages-zig/bdb-zig/src/test/update-metadata.test.zig` | 42 | |

The two fixtures files, `packages-zig/bdb-zig/src/test/fixtures.zig` and the other test support files, are not in this list because they hold no arena of their own. Check them when a converted test calls them.

### Photosphere: `packages-zig/encryption-zig` (5 files, 89 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/encryption-zig/src/test/encrypt-buffer.test.zig` | 20 | |
| `packages-zig/encryption-zig/src/test/encrypt-stream.test.zig` | 17 | |
| `packages-zig/encryption-zig/src/test/interop.test.zig` | 4 | |
| `packages-zig/encryption-zig/src/test/key-utils.test.zig` | 22 | |
| `packages-zig/encryption-zig/src/test/node-crypto.test.zig` | 26 | |

### Photosphere: LAN share (4 files, 48 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/lan-share-core-zig/src/test/share-receive.test.zig` | 8 | |
| `packages-zig/lan-share-network-zig/src/test/https.test.zig` | 7 | |
| `packages-zig/lan-share-network-zig/src/test/lan-share-receiver.test.zig` | 14 | * |
| `packages-zig/lan-share-network-zig/src/test/lan-share-sender.test.zig` | 19 | * |

### Photosphere: `packages-zig/mcp-zig` (1 file, 26 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/mcp-zig/src/test/streamable-http.test.zig` | 26 | * |

### Photosphere: `packages-zig/media-tools-zig` (3 files, 36 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/media-tools-zig/src/test/ffmpeg.test.zig` | 15 | * |
| `packages-zig/media-tools-zig/src/test/image-magick.test.zig` | 18 | |
| `packages-zig/media-tools-zig/src/test/media-tools.test.zig` | 3 | |

### Photosphere: `packages-zig/merkle-tree-zig` (27 files, 357 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/merkle-tree-zig/src/test/balance-permutations.test.zig` | 2 | |
| `packages-zig/merkle-tree-zig/src/test/balance.test.zig` | 8 | |
| `packages-zig/merkle-tree-zig/src/test/binaryTreeConversion.test.zig` | 12 | |
| `packages-zig/merkle-tree-zig/src/test/buffer-map.test.zig` | 19 | |
| `packages-zig/merkle-tree-zig/src/test/buffer-set.test.zig` | 14 | |
| `packages-zig/merkle-tree-zig/src/test/buildMerkleTree.test.zig` | 25 | |
| `packages-zig/merkle-tree-zig/src/test/compare.test.zig` | 10 | |
| `packages-zig/merkle-tree-zig/src/test/deleteFile.test.zig` | 21 | |
| `packages-zig/merkle-tree-zig/src/test/golden.test.zig` | 9 | * |
| `packages-zig/merkle-tree-zig/src/test/iterators.test.zig` | 43 | |
| `packages-zig/merkle-tree-zig/src/test/merkle-diff.test.zig` | 52 | |
| `packages-zig/merkle-tree-zig/src/test/merkle.test.zig` | 8 | |
| `packages-zig/merkle-tree-zig/src/test/merkle-tree.test.zig` | 7 | |
| `packages-zig/merkle-tree-zig/src/test/metadata.test.zig` | 5 | |
| `packages-zig/merkle-tree-zig/src/test/permutation.test.zig` | 1 | |
| `packages-zig/merkle-tree-zig/src/test/prune-tree.test.zig` | 12 | |
| `packages-zig/merkle-tree-zig/src/test/rebuildTree.test.zig` | 11 | |
| `packages-zig/merkle-tree-zig/src/test/saved-file.test.zig` | 6 | |
| `packages-zig/merkle-tree-zig/src/test/saveLoadTree.test.zig` | 21 | |
| `packages-zig/merkle-tree-zig/src/test/sizeAddition.test.zig` | 4 | |
| `packages-zig/merkle-tree-zig/src/test/sizeDeletion.test.zig` | 5 | |
| `packages-zig/merkle-tree-zig/src/test/sizeUpdate.test.zig` | 4 | |
| `packages-zig/merkle-tree-zig/src/test/sorted-leaf-order.test.zig` | 3 | |
| `packages-zig/merkle-tree-zig/src/test/traverse.test.zig` | 41 | |
| `packages-zig/merkle-tree-zig/src/test/updateFile.test.zig` | 2 | |
| `packages-zig/merkle-tree-zig/src/test/upsertFile.test.zig` | 6 | |
| `packages-zig/merkle-tree-zig/src/test/visualize.test.zig` | 6 | |

### Photosphere: `packages-zig/node-api-zig` (89 files, 755 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/node-api-zig/src/test/app-config-format.test.zig` | 2 | * |
| `packages-zig/node-api-zig/src/test/app-config.test.zig` | 7 | * |
| `packages-zig/node-api-zig/src/test/apply-database-ops.test.zig` | 20 | * |
| `packages-zig/node-api-zig/src/test/app-state.test.zig` | 10 | * |
| `packages-zig/node-api-zig/src/test/asset-server-core.test.zig` | 7 | * |
| `packages-zig/node-api-zig/src/test/asset-server-routes.test.zig` | 3 | * |
| `packages-zig/node-api-zig/src/test/asset-server.test.zig` | 4 | |
| `packages-zig/node-api-zig/src/test/auto-import-scanner.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/bson-json.test.zig` | 8 | |
| `packages-zig/node-api-zig/src/test/check-database-exists.worker.test.zig` | 6 | * |
| `packages-zig/node-api-zig/src/test/check.worker.test.zig` | 1 | * |
| `packages-zig/node-api-zig/src/test/cleanup-sources.worker.test.zig` | 1 | * |
| `packages-zig/node-api-zig/src/test/config-file.test.zig` | 7 | |
| `packages-zig/node-api-zig/src/test/config.worker.test.zig` | 1 | * |
| `packages-zig/node-api-zig/src/test/consolidate-database.worker.test.zig` | 9 | |
| `packages-zig/node-api-zig/src/test/consolidate.test.zig` | 9 | |
| `packages-zig/node-api-zig/src/test/create-auto-import-scanner.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/create-database.worker.test.zig` | 6 | |
| `packages-zig/node-api-zig/src/test/create-default-database.worker.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/database-base-dir.test.zig` | 10 | |
| `packages-zig/node-api-zig/src/test/database-cache-dir.test.zig` | 5 | |
| `packages-zig/node-api-zig/src/test/database-reachable-timeout.test.zig` | 3 | * |
| `packages-zig/node-api-zig/src/test/databases-config.test.zig` | 53 | * |
| `packages-zig/node-api-zig/src/test/decrypt.test.zig` | 14 | |
| `packages-zig/node-api-zig/src/test/desktop-data-dir.test.zig` | 9 | |
| `packages-zig/node-api-zig/src/test/encrypt-file.test.zig` | 5 | |
| `packages-zig/node-api-zig/src/test/encrypt.test.zig` | 13 | |
| `packages-zig/node-api-zig/src/test/evict-originals.worker.test.zig` | 25 | * |
| `packages-zig/node-api-zig/src/test/exif-date.test.zig` | 7 | |
| `packages-zig/node-api-zig/src/test/exif-parser.test.zig` | 3 | * |
| `packages-zig/node-api-zig/src/test/file-scanner.test.zig` | 7 | |
| `packages-zig/node-api-zig/src/test/get-database-summary.worker.test.zig` | 9 | |
| `packages-zig/node-api-zig/src/test/get-import-record.worker.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/hash-cache.test.zig` | 23 | |
| `packages-zig/node-api-zig/src/test/hash-file.worker.test.zig` | 1 | * |
| `packages-zig/node-api-zig/src/test/hash.test.zig` | 12 | |
| `packages-zig/node-api-zig/src/test/heic-exif.test.zig` | 5 | |
| `packages-zig/node-api-zig/src/test/image.test.zig` | 10 | |
| `packages-zig/node-api-zig/src/test/import-assets.worker.test.zig` | 6 | * |
| `packages-zig/node-api-zig/src/test/import-record-storage.test.zig` | 2 | * |
| `packages-zig/node-api-zig/src/test/import.test.zig` | 6 | |
| `packages-zig/node-api-zig/src/test/lan-share.worker.test.zig` | 10 | |
| `packages-zig/node-api-zig/src/test/lazy-database-storage.test.zig` | 6 | |
| `packages-zig/node-api-zig/src/test/lazy-origin-storage.test.zig` | 12 | |
| `packages-zig/node-api-zig/src/test/load-assets.worker.test.zig` | 8 | |
| `packages-zig/node-api-zig/src/test/manual-import-scanner.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/media-file-database.test.zig` | 23 | |
| `packages-zig/node-api-zig/src/test/media-source-registry.test.zig` | 18 | |
| `packages-zig/node-api-zig/src/test/media-source.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/move-assets.worker.test.zig` | 12 | * |
| `packages-zig/node-api-zig/src/test/news-fetcher.test.zig` | 13 | |
| `packages-zig/node-api-zig/src/test/news-state.test.zig` | 8 | * |
| `packages-zig/node-api-zig/src/test/open-storage.test.zig` | 6 | |
| `packages-zig/node-api-zig/src/test/prefetch-database.worker.test.zig` | 12 | |
| `packages-zig/node-api-zig/src/test/repair.test.zig` | 7 | |
| `packages-zig/node-api-zig/src/test/replicate-database.test.zig` | 8 | * |
| `packages-zig/node-api-zig/src/test/replicate-database.worker.test.zig` | 14 | * |
| `packages-zig/node-api-zig/src/test/replicate.test.zig` | 34 | |
| `packages-zig/node-api-zig/src/test/reset-app-storage.worker.test.zig` | 7 | * |
| `packages-zig/node-api-zig/src/test/resolve-storage-credentials.test.zig` | 32 | |
| `packages-zig/node-api-zig/src/test/save-assets-batch.worker.test.zig` | 5 | * |
| `packages-zig/node-api-zig/src/test/save-asset.worker.test.zig` | 6 | |
| `packages-zig/node-api-zig/src/test/set-database-origin.worker.test.zig` | 6 | * |
| `packages-zig/node-api-zig/src/test/shared-hash-cache.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/state-file.test.zig` | 5 | |
| `packages-zig/node-api-zig/src/test/state-format.test.zig` | 1 | * |
| `packages-zig/node-api-zig/src/test/sync-database.worker.test.zig` | 15 | |
| `packages-zig/node-api-zig/src/test/sync-duplicate-content.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/sync-early-out.test.zig` | 3 | |
| `packages-zig/node-api-zig/src/test/sync-encrypted-lengths.test.zig` | 3 | |
| `packages-zig/node-api-zig/src/test/sync-metadata-edit.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/sync-push.test.zig` | 3 | |
| `packages-zig/node-api-zig/src/test/sync-timings-log.test.zig` | 3 | |
| `packages-zig/node-api-zig/src/test/sync-tree-saves.test.zig` | 4 | |
| `packages-zig/node-api-zig/src/test/sync-verbatim-push.test.zig` | 6 | |
| `packages-zig/node-api-zig/src/test/sync-verification.test.zig` | 5 | |
| `packages-zig/node-api-zig/src/test/task-data-dir.test.zig` | 5 | * |
| `packages-zig/node-api-zig/src/test/task-handlers.test.zig` | 1 | |
| `packages-zig/node-api-zig/src/test/third-party-jszip.test.zig` | 20 | |
| `packages-zig/node-api-zig/src/test/third-party-mime.test.zig` | 4 | |
| `packages-zig/node-api-zig/src/test/tree.test.zig` | 26 | |
| `packages-zig/node-api-zig/src/test/upload-asset.worker.test.zig` | 1 | * |
| `packages-zig/node-api-zig/src/test/validation.test.zig` | 9 | |
| `packages-zig/node-api-zig/src/test/verify.test.zig` | 12 | |
| `packages-zig/node-api-zig/src/test/verify.worker.test.zig` | 14 | * |
| `packages-zig/node-api-zig/src/test/video.test.zig` | 7 | |
| `packages-zig/node-api-zig/src/test/write-asset-stream.test.zig` | 17 | |
| `packages-zig/node-api-zig/src/test/write-asset-stream-verified.test.zig` | 5 | |
| `packages-zig/node-api-zig/src/test/zip-utils.test.zig` | 1 | |

The test support files in this package are not in the list because they hold no arena of their own: `app-state-format.test.zig`, `config-format.test.zig`, `recording-task-context.zig`. Check them when a converted test calls them.

### Photosphere: `packages-zig/node-utils-zig` (11 files, 199 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/node-utils-zig/src/test/fs.test.zig` | 100 | |
| `packages-zig/node-utils-zig/src/test/http-server.test.zig` | 13 | * |
| `packages-zig/node-utils-zig/src/test/in-process-tools.test.zig` | 5 | |
| `packages-zig/node-utils-zig/src/test/node-fs.test.zig` | 5 | |
| `packages-zig/node-utils-zig/src/test/path.test.zig` | 6 | * |
| `packages-zig/node-utils-zig/src/test/photo-folders.test.zig` | 21 | |
| `packages-zig/node-utils-zig/src/test/termination.test.zig` | 10 | |
| `packages-zig/node-utils-zig/src/test/test-timestamp-provider.test.zig` | 1 | |
| `packages-zig/node-utils-zig/src/test/test-uuid-generator.test.zig` | 7 | |
| `packages-zig/node-utils-zig/src/test/toml.test.zig` | 15 | * |
| `packages-zig/node-utils-zig/src/test/yaml.test.zig` | 16 | * |

### Photosphere: `packages-zig/photosphere-core` (18 files, 98 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/photosphere-core/src/test/asset-server.test.zig` | 1 | |
| `packages-zig/photosphere-core/src/test/background-planning.test.zig` | 7 | |
| `packages-zig/photosphere-core/src/test/background-work.test.zig` | 4 | * |
| `packages-zig/photosphere-core/src/test/databases.test.zig` | 2 | |
| `packages-zig/photosphere-core/src/test/events.test.zig` | 1 | |
| `packages-zig/photosphere-core/src/test/file-logger.test.zig` | 4 | |
| `packages-zig/photosphere-core/src/test/logging.test.zig` | 3 | |
| `packages-zig/photosphere-core/src/test/main-process.test.zig` | 5 | |
| `packages-zig/photosphere-core/src/test/main-state.test.zig` | 1 | * |
| `packages-zig/photosphere-core/src/test/mcp-server.test.zig` | 1 | |
| `packages-zig/photosphere-core/src/test/mobile-requests.test.zig` | 16 | |
| `packages-zig/photosphere-core/src/test/page-query.test.zig` | 2 | |
| `packages-zig/photosphere-core/src/test/pickers.test.zig` | 19 | * |
| `packages-zig/photosphere-core/src/test/saving-assets.test.zig` | 19 | |
| `packages-zig/photosphere-core/src/test/share-import.test.zig` | 2 | |
| `packages-zig/photosphere-core/src/test/state.test.zig` | 4 | |
| `packages-zig/photosphere-core/src/test/test-support.zig` | 3 | * |
| `packages-zig/photosphere-core/src/test/update-and-news.test.zig` | 4 | |

### Photosphere: remaining packages (8 files, 301 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/rest-api-zig/src/test/asset-server.test.zig` | 2 | |
| `packages-zig/serialization-zig/src/test/bson.test.zig` | 19 | |
| `packages-zig/serialization-zig/src/test/compressed-serialization.test.zig` | 23 | |
| `packages-zig/serialization-zig/src/test/gzip.test.zig` | 11 | * |
| `packages-zig/serialization-zig/src/test/json-parse.test.zig` | 3 | |
| `packages-zig/serialization-zig/src/test/serialization.test.zig` | 53 | * |
| `packages-zig/telemetry/src/lib/telemetry.test.zig` | 9 | * |
| `packages-zig/tools-zig/src/test/heic.test.zig` | 6 | |
| `packages-zig/tools-zig/src/test/image.command.test.zig` | 11 | |
| `packages-zig/tools-zig/src/test/image.test.zig` | 23 | |
| `packages-zig/tools-zig/src/test/video.info.test.zig` | 12 | |
| `packages-zig/tools-zig/src/test/video.probe.test.zig` | 10 | |
| `packages-zig/tools-zig/src/test/video.test.zig` | 1 | |
| `packages-zig/utils-zig/src/test/batch-generator.test.zig` | 7 | |
| `packages-zig/utils-zig/src/test/errors.test.zig` | 2 | |
| `packages-zig/utils-zig/src/test/format.test.zig` | 5 | |
| `packages-zig/utils-zig/src/test/image.test.zig` | 11 | |
| `packages-zig/utils-zig/src/test/random-uuid-generator.test.zig` | 2 | |
| `packages-zig/utils-zig/src/test/reverse-geocode.test.zig` | 5 | * |
| `packages-zig/utils-zig/src/test/standard-streams.test.zig` | 2 | |
| `packages-zig/utils-zig/src/test/test-uuid-generator.test.zig` | 7 | * |
| `packages-zig/utils-zig/src/test/timestamp-provider.test.zig` | 2 | |
| `packages-zig/utils-zig/src/test/uuid-generator.test.zig` | 1 | |
| `packages-zig/utils-zig/src/test/wrapped-error.test.zig` | 7 | |

### Photosphere: `packages-zig/storage-zig` (16 files, 174 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/storage-zig/integration-tests/cloud-storage.test.zig` | 36 | * |
| `packages-zig/storage-zig/src/test/cloud-storage-locks.test.zig` | 9 | |
| `packages-zig/storage-zig/src/test/cloud-storage-operations.test.zig` | 1 | |
| `packages-zig/storage-zig/src/test/cloud-storage-server-errors.test.zig` | 25 | |
| `packages-zig/storage-zig/src/test/cloud-storage-write-stream-hashed.test.zig` | 11 | |
| `packages-zig/storage-zig/src/test/encrypted-storage.test.zig` | 12 | |
| `packages-zig/storage-zig/src/test/file-storage-concurrent-write.test.zig` | 4 | |
| `packages-zig/storage-zig/src/test/file-storage-locks.test.zig` | 8 | * |
| `packages-zig/storage-zig/src/test/file-storage.test.zig` | 1 | |
| `packages-zig/storage-zig/src/test/file-storage-write-stream.test.zig` | 3 | |
| `packages-zig/storage-zig/src/test/read-encryption-header.test.zig` | 1 | |
| `packages-zig/storage-zig/src/test/s3-client.test.zig` | 3 | |
| `packages-zig/storage-zig/src/test/s3-range-readable-stream.test.zig` | 12 | |
| `packages-zig/storage-zig/src/test/storage-factory.test.zig` | 36 | |
| `packages-zig/storage-zig/src/test/storage-prefix-wrapper.test.zig` | 6 | |
| `packages-zig/storage-zig/src/test/walk-directory.test.zig` | 6 | |

### Photosphere: `packages-zig/vault-zig` (9 files, 154 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/vault-zig/src/test/get-vault.test.zig` | 8 | |
| `packages-zig/vault-zig/src/test/keychain-types.test.zig` | 10 | |
| `packages-zig/vault-zig/src/test/linux-keychain-vault.own-process.test.zig` | 1 | |
| `packages-zig/vault-zig/src/test/linux-keychain-vault.test.zig` | 27 | |
| `packages-zig/vault-zig/src/test/macos-keychain-vault.test.zig` | 25 | |
| `packages-zig/vault-zig/src/test/mobile-vault.test.zig` | 18 | * |
| `packages-zig/vault-zig/src/test/plaintext-vault.test.zig` | 45 | * |
| `packages-zig/vault-zig/src/test/windows-keychain-vault.own-process.test.zig` | 1 | |
| `packages-zig/vault-zig/src/test/windows-keychain-vault.test.zig` | 19 | |

### Photosphere: `packages-zig/worker-zig` (3 files, 24 sites)

| File | Sites | |
| --- | --- | --- |
| `packages-zig/worker-zig/src/test/device-media-source.test.zig` | 22 | |
| `packages-zig/worker-zig/src/test/network-status.test.zig` | 1 | |
| `packages-zig/worker-zig/src/test/sandbox.zig` | 1 | * |

### Ziggy: `packages/ziggy/config-state` (10 files, 103 sites)

| File | Sites | |
| --- | --- | --- |
| `packages/ziggy/config-state/src/test/atomic-file.test.zig` | 14 | |
| `packages/ziggy/config-state/src/test/config-path.test.zig` | 7 | * |
| `packages/ziggy/config-state/src/test/config.test.zig` | 28 | * |
| `packages/ziggy/config-state/src/test/fixtures/two-writers.zig` | 1 | * |
| `packages/ziggy/config-state/src/test/json-toml.test.zig` | 5 | * |
| `packages/ziggy/config-state/src/test/key-path.test.zig` | 6 | * |
| `packages/ziggy/config-state/src/test/state-path.test.zig` | 7 | * |
| `packages/ziggy/config-state/src/test/state.test.zig` | 16 | * |
| `packages/ziggy/config-state/src/test/toml-library.test.zig` | 5 | |
| `packages/ziggy/config-state/src/test/typed.test.zig` | 14 | * |

The config-state tests drive an arena-based API, so most of them keep the arena. Convert only a test that calls the code with `std.testing.allocator` without going through the arena-taking API.

### Ziggy: `packages/ziggy/core` (19 files, 131 sites)

| File | Sites | |
| --- | --- | --- |
| `packages/ziggy/core/src/test/app-log.test.zig` | 5 | |
| `packages/ziggy/core/src/test/dispatcher.test.zig` | 8 | * |
| `packages/ziggy/core/src/test/exec.test.zig` | 12 | |
| `packages/ziggy/core/src/test/main-thread.test.zig` | 1 | |
| `packages/ziggy/core/src/test/native-message.test.zig` | 9 | |
| `packages/ziggy/core/src/test/new_instance.test.zig` | 2 | * |
| `packages/ziggy/core/src/test/task-queue/concurrency.test.zig` | 11 | * |
| `packages/ziggy/core/src/test/task-queue/job-progress.test.zig` | 3 | |
| `packages/ziggy/core/src/test/task-queue/json-value.test.zig` | 2 | * |
| `packages/ziggy/core/src/test/task-queue/queue-backend.test.zig` | 1 | |
| `packages/ziggy/core/src/test/task-queue/task-context.test.zig` | 1 | * |
| `packages/ziggy/core/src/test/task-queue/task-queue.test.zig` | 43 | * |
| `packages/ziggy/core/src/test/task-queue/types.test.zig` | 2 | * |
| `packages/ziggy/core/src/test/task-queue/worker.test.zig` | 3 | |
| `packages/ziggy/core/src/test/task-runner.test.zig` | 1 | |
| `packages/ziggy/core/src/test/test-tasks.zig` | 1 | |
| `packages/ziggy/core/src/test/theme-start.test.zig` | 14 | |
| `packages/ziggy/core/src/test/worker-messages.test.zig` | 9 | * |
| `packages/ziggy/core/src/test/worker-pool.test.zig` | 3 | |

### Ziggy: remaining packages (16 files, 45 sites)

| File | Sites | |
| --- | --- | --- |
| `apps/ziggy-template/backend/src/test/test-environment.zig` | 0 | |
| `apps/ziggy-test-app/backend/src/test/config-handlers.test.zig` | 3 | |
| `apps/ziggy-test-app/backend/src/test/test-environment.zig` | 0 | |
| `packages/ziggy/dev/src/test/pickers.test.zig` | 0 | |
| `packages/ziggy/log/src/test/log.test.zig` | 1 | |
| `packages/ziggy/log/src/test/standard-streams.test.zig` | 1 | * |
| `packages/ziggy/utils/src/test/errors.test.zig` | 2 | * |
| `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig` | 7 | |
| `packages/ziggy/utils/src/test/format.test.zig` | 5 | |
| `packages/ziggy/utils/src/test/path.test.zig` | 6 | * |
| `packages/ziggy/utils/src/test/random-uuid-generator.test.zig` | 2 | |
| `packages/ziggy/utils/src/test/test-timestamp-provider.test.zig` | 1 | |
| `packages/ziggy/utils/src/test/test-uuid-generator.test.zig` | 7 | * |
| `packages/ziggy/utils/src/test/timestamp-provider.test.zig` | 2 | |
| `packages/ziggy/utils/src/test/uuid-generator.test.zig` | 1 | |
| `packages/ziggy/utils/src/test/wrapped-error.test.zig` | 7 | |

The three zero site files use `ArenaAllocator` as a type without initialising one. Read them before changing anything: a caller may hand them an arena.

## Order of work

One package at a time, smallest first, with a compile and test run after each:

1. `packages-zig/lan-share-network-zig`
2. `packages-zig/lan-share-core-zig`
3. `packages-zig/rest-api-zig`
4. `packages-zig/telemetry`
5. `packages-zig/utils-zig`
6. `packages-zig/worker-zig`
7. `packages-zig/mcp-zig`
8. `packages-zig/media-tools-zig`
9. `packages-zig/tools-zig`
10. `packages-zig/node-utils-zig`
11. `packages-zig/encryption-zig`
12. `packages-zig/serialization-zig`
13. `packages-zig/photosphere-core`
14. `packages-zig/vault-zig`
15. `packages-zig/storage-zig`
16. `packages-zig/api-zig`
17. `packages-zig/merkle-tree-zig`
18. `packages-zig/bdb-zig`
19. `packages-zig/node-api-zig`
20. `apps/cli-zig`
21. Ziggy: `utils`, `log`, `dev`, the test apps, then `core`, then `config-state`

## Done when

- No test file has a local arena unless a test in it calls an arena-taking API, and each kept arena has a comment saying which API mandates it.
- Every converted test uses `std.testing.allocator` and frees what it allocates.
- The tests of each package pass with leak checking on.
