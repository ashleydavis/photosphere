# Leaky JSON parses

Every `std.json` leaky parse in production code of Photosphere and Ziggy, with the allocator it is given: `parseFromSliceLeaky`, `parseFromValueLeaky`, `parseFromValueLeaky` inlined, and their relatives. A leaky parse frees nothing, so it is only safe when that allocator is an arena whose lifetime covers the values. Anything else leaks.

Tests, third-party ports and build caches are excluded. Generated from the working trees on 2026-12-02.

The allocator column is the expression at the call site. `allocator` says nothing on its own: whether it is an arena is decided by the caller, and that is what each review has to check. Expressions naming an arena are the safe ones.

## Photosphere: production

- `apps/cli-zig/src/cmd/add.zig:331` allocator `allocator`
- `apps/cli-zig/src/cmd/consolidate.zig:176` allocator `allocator`
- `apps/cli-zig/src/cmd/consolidate.zig:58` allocator `allocator`
- `apps/cli-zig/src/cmd/dbs.zig:1196` allocator `allocator`
- `apps/cli-zig/src/cmd/dbs.zig:1486` allocator `allocator`
- `apps/cli-zig/src/lib/check-for-updates.zig:27` allocator `allocator`
- `apps/cli-zig/src/lib/init-cmd.zig:111` allocator `allocator`
- `apps/photosphere/native/macos/src/native_calls.zig:102` allocator `allocator`
- `apps/photosphere/native/windows/src/native_calls.zig:146` allocator `allocator`
- `packages-zig/api-zig/src/lib/database-config.zig:92` allocator `allocator`
- `packages-zig/api-zig/src/lib/import-record.zig:156` allocator `allocator`
- `packages-zig/api-zig/src/lib/lan-share/lan-share-resolve.zig:57` allocator `allocator`
- `packages-zig/api-zig/src/lib/load-assets.zig:35` allocator `allocator`
- `packages-zig/bdb-zig/src/lib/sort-index.zig:725` allocator `self.allocator`
- `packages-zig/lan-share-network-zig/src/lib/lan-share-sender.zig:47` allocator `allocator`
- `packages-zig/mcp-zig/src/lib/streamable-http.zig:170` allocator `request_arena`
- `packages-zig/mcp-zig/src/lib/streamable-http.zig:463` allocator `request_arena`
- `packages-zig/node-api-zig/src/lib/asset-server-routes.zig:488` allocator `request_arena`
- `packages-zig/node-api-zig/src/lib/asset-server.zig:127` allocator `arena_state.allocator()`
- `packages-zig/node-api-zig/src/lib/check-database-exists.worker.zig:55` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/check-database-exists.worker.zig:69` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/check.worker.zig:86` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/check.worker.zig:95` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/check.zig:171` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/check.zig:82` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/check.zig:91` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/cleanup-sources.worker.zig:175` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/cleanup-sources.worker.zig:263` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/config.worker.zig:292` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/config.worker.zig:347` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/consolidate-database.worker.zig:107` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/consolidate-database.worker.zig:78` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/consolidate-database.worker.zig:92` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/create-database.worker.zig:46` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/create-default-database.worker.zig:141` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/create-default-database.worker.zig:199` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/evict-originals.worker.zig:237` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/evict-originals.worker.zig:252` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/get-database-summary.worker.zig:42` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/get-database-summary.worker.zig:58` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/get-import-record.worker.zig:49` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/get-import-record.worker.zig:62` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/hash-file.worker.zig:114` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/hash-file.worker.zig:177` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1086` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1095` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1413` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/import-assets.worker.zig:283` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/import-assets.worker.zig:983` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/import-assets.worker.zig:988` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:109` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:122` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:38` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:54` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:61` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:73` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/lan-share.worker.zig:97` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/load-assets.worker.zig:152` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/load-assets.worker.zig:186` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/load-assets.worker.zig:88` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/move-assets.worker.zig:118` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/move-assets.worker.zig:218` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/prefetch-database.worker.zig:235` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/prefetch-database.worker.zig:255` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/replicate-database.worker.zig:112` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/replicate-database.worker.zig:94` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/replicate-database.zig:125` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/replicate-database.zig:42` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/reset-app-storage.worker.zig:174` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/resolve-storage-credentials.zig:119` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/save-assets-batch.worker.zig:114` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/save-assets-batch.worker.zig:140` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/save-asset.worker.zig:63` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/set-database-origin.worker.zig:58` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/sync-database.worker.zig:283` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/sync-database.worker.zig:61` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:396` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:531` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/verify.worker.zig:209` allocator `allocator`
- `packages-zig/node-api-zig/src/lib/verify.zig:169` allocator `allocator`
- `packages-zig/node-utils-zig/src/lib/fs.zig:328` allocator `allocator`
- `packages-zig/node-utils-zig/src/lib/fs.zig:746` allocator `allocator`
- `packages-zig/node-utils-zig/src/lib/http-server.zig:337` allocator `arena`
- `packages-zig/node-utils-zig/src/lib/toml.zig:959` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/background-planning.zig:66` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/background-work.zig:607` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/background-work.zig:637` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/background-work.zig:748` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/databases.zig:93` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/logging.zig:30` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/main-process.zig:338` allocator `arena`
- `packages-zig/photosphere-core/src/lib/main-process.zig:364` allocator `arena`
- `packages-zig/photosphere-core/src/lib/main-process.zig:386` allocator `arena`
- `packages-zig/photosphere-core/src/lib/main-process.zig:411` allocator `arena`
- `packages-zig/photosphere-core/src/lib/main-process.zig:444` allocator `arena`
- `packages-zig/photosphere-core/src/lib/mcp-server.zig:405` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/mcp-server.zig:415` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/mobile-requests.zig:145` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/mobile-requests.zig:33` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/pickers.zig:42` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/saving-assets.zig:143` allocator `arena`
- `packages-zig/photosphere-core/src/lib/saving-assets.zig:147` allocator `arena`
- `packages-zig/photosphere-core/src/lib/saving-assets.zig:199` allocator `arena`
- `packages-zig/photosphere-core/src/lib/share-import.zig:101` allocator `arena`
- `packages-zig/photosphere-core/src/lib/share-import.zig:52` allocator `allocator`
- `packages-zig/photosphere-core/src/lib/share-import.zig:78` allocator `arena`
- `packages-zig/photosphere-core/src/lib/update-and-news.zig:49` allocator `allocator`
- `packages-zig/serialization-zig/src/lib/json-parse.zig:46` allocator `allocator`
- `packages-zig/storage-zig/src/lib/storage.zig:84` allocator `allocator`
- `packages-zig/tools-zig/src/lib/heic.zig:35` allocator `allocator`
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:350` allocator `allocator`
- `packages-zig/vault-zig/src/lib/macos-keychain-vault.zig:167` allocator `allocator`
- `packages-zig/vault-zig/src/lib/mobile-vault.zig:125` allocator `allocator`
- `packages-zig/vault-zig/src/lib/mobile-vault.zig:85` allocator `allocator`
- `packages-zig/vault-zig/src/lib/plaintext-vault.zig:157` allocator `allocator`
- `packages-zig/vault-zig/src/lib/plaintext-vault.zig:280` allocator `allocator`
- `packages-zig/vault-zig/src/lib/windows-keychain-vault.zig:140` allocator `allocator`
- `packages-zig/worker-zig/src/lib/device-media-source.zig:149` allocator `allocator`
- `packages-zig/worker-zig/src/lib/device-media-source.zig:185` allocator `allocator`
- `packages-zig/worker-zig/src/lib/device-media-source.zig:213` allocator `allocator`
- `packages-zig/worker-zig/src/lib/plan-auto-import.worker.zig:123` allocator `allocator`
- `packages-zig/worker-zig/src/lib/plan-prefetch.worker.zig:107` allocator `allocator`
- `packages-zig/worker-zig/src/lib/plan-sync.worker.zig:169` allocator `allocator`

## Ziggy: production

- `apps/ziggy-test-app/backend/src/lib/handlers.zig:808` allocator `allocator`
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:836` allocator `allocator`
- `packages/ziggy/config-state/src/lib/state.zig:33` allocator `arena`
- `packages/ziggy/core/src/lib/core.zig:1058` allocator `main_thread_arena`
- `packages/ziggy/core/src/lib/core.zig:1257` allocator `message_arena`
- `packages/ziggy/core/src/lib/core.zig:1382` allocator `message_arena`
- `packages/ziggy/core/src/lib/core.zig:266` allocator `arena`
- `packages/ziggy/core/src/lib/core.zig:758` allocator `arena`
- `packages/ziggy/core/src/lib/core.zig:768` allocator `arena`
- `packages/ziggy/core/src/lib/fake-native-app.zig:724` allocator `call_arena`
- `packages/ziggy/core/src/lib/handlers.zig:299` allocator `allocator`
- `packages/ziggy/core/src/lib/handlers.zig:354` allocator `allocator`
- `packages/ziggy/core/src/lib/native-message.zig:161` allocator `scratch_state.allocator()`
- `packages/ziggy/core/src/lib/remote-control.zig:463` allocator `arena`
- `packages/ziggy/core/src/lib/task-queue/task-queue.zig:475` allocator `allocator`
- `packages/ziggy/core/src/lib/task-runner.zig:480` allocator `allocator`
- `packages/ziggy/core/src/lib/test-commands.zig:126` allocator `arena`
- `packages/ziggy/core/src/lib/worker-messages.zig:240` allocator `allocator`
- `packages/ziggy/core/src/lib/worker-pool.zig:746` allocator `arena`
- `packages/ziggy/core/src/lib/worker-pool.zig:759` allocator `arena`
- `packages/ziggy/core/src/lib/worker-pool.zig:797` allocator `arena`
- `packages/ziggy/core/src/lib/worker-pool.zig:834` allocator `arena`

## Known issues

- The S3 client leaks its request call and the strings cut from it. Still open. See `docs/s3-call-ownership-problem.md`.
- The JSZip port had no way to free a loaded archive; a deinit was added and the zip utilities free their archives now.
- Ziggy native messages were leaky through `native-message.parse`; it now owns what it returns and `freeCall` frees it.

## Reported by the Photosphere test run

Run `mise exec -- zig build test --summary all` on 2026-12-03. The unit test step reports 3233 leaks. The raw output has 31,395 `memory address ... leaked` lines naming 536 distinct allocation sites: 473 in production code, 26 in test files and 37 in third-party ports. A leak is reported once per leaked address and the same trace is repeated in test output diffs, so the order below is by how often the run named each site, not a count of distinct allocations.

The frame named is the one nearest the allocation in that trace.

Run again on 2026-12-04, the step was stopped at 223 of 3816 tests, still printing leak traces, so the run below is the last one that finished. The 2026-12-04 run had reported 1034 leaks naming 78 sites by then, 70 of which the 2026-12-03 run does not name, so the tree has moved on since it.

```
- `packages-zig/node-utils-zig/src/test/toml.test.zig:82:51` 179
- `packages-zig/node-utils-zig/src/test/toml.test.zig:98:51` 106
- `packages-zig/node-utils-zig/src/lib/toml.zig:313:33` 89
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/test-uuid-generator.zig:112:34` 85
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/multi_array_list.zig:542:51` 69
- `packages-zig/node-utils-zig/src/lib/toml.zig:736:28` 49
- `packages-zig/utils-zig/src/test/reverse-geocode.test.zig:163:53` 46
- `packages-zig/utils-zig/src/test/reverse-geocode.test.zig:243:53` 39
- `packages-zig/node-utils-zig/src/lib/toml.zig:403:35` 39
- `packages-zig/node-utils-zig/src/lib/toml.zig:641:30` 35
- `packages-zig/node-utils-zig/src/lib/toml.zig:277:23` 28
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/array_list.zig:438:67` 25
- `packages-zig/node-utils-zig/src/test/toml.test.zig:111:51` 21
- `packages-zig/node-utils-zig/src/lib/toml.zig:910:41` 14
- `packages-zig/node-utils-zig/src/lib/toml.zig:543:29` 11
- `packages-zig/utils-zig/src/lib/batch-generator.zig:33:33` 10
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/format.zig:24:30` 10
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/timestamp-provider.zig:38:34` 10
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/wrapped-error.zig:51:42` 8
- `packages-zig/vault-zig/src/test/stand-ins.zig:33:27` 6
- `packages-zig/lan-share-core-zig/src/index.zig:258:60` 6
- `packages-zig/node-utils-zig/src/test/termination.test.zig:132:55` 5
- `packages-zig/utils-zig/src/test/batch-generator.test.zig:36:27` 5
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/errors.zig:259:30` 5
- `packages-zig/node-utils-zig/src/lib/toml.zig:253:30` 5
- `packages-zig/node-utils-zig/src/lib/toml.zig:222:29` 5
- `packages-zig/node-utils-zig/src/lib/toml.zig:707:25` 5
- `packages-zig/vault-zig/src/lib/keychain-types.zig:173:69` 4
- `packages-zig/vault-zig/src/lib/keychain-types.zig:172:41` 4
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/js-number.zig:168:28` 4
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:350:40` 4
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/format.zig:60:26` 4
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/format.zig:68:26` 4
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/format.zig:52:26` 4
- `packages-zig/lan-share-core-zig/src/test/share-receive.test.zig:56:29` 4
- `packages-zig/lan-share-core-zig/src/test/share-receive.test.zig:90:30` 4
- `packages-zig/lan-share-core-zig/src/test/share-receive.test.zig:34:38` 4
- `packages-zig/node-utils-zig/src/lib/toml.zig:489:35` 4
- `packages-zig/node-utils-zig/src/lib/toml.zig:922:50` 4
- `packages-zig/node-utils-zig/src/lib/toml.zig:930:34` 4
- `packages-zig/node-utils-zig/src/lib/toml.zig:907:35` 4
- `packages-zig/node-utils-zig/src/test/termination.test.zig:135:66` 3
- `packages-zig/node-utils-zig/src/test/termination.test.zig:218:55` 3
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/js-number.zig:172:28` 3
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:293:24` 3
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:287:35` 3
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/random-uuid-generator.zig:40:34` 3
- `packages-zig/node-utils-zig/src/lib/toml.zig:903:70` 3
- `packages-zig/node-utils-zig/src/lib/toml.zig:870:25` 3
- `packages-zig/vault-zig/src/lib/keychain-types.zig:151:49` 2
- `packages-zig/vault-zig/src/test/stand-ins.zig:29:61` 2
- `packages-zig/vault-zig/src/test/stand-ins.zig:31:48` 2
- `packages-zig/vault-zig/src/test/stand-ins.zig:30:47` 2
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/js-number.zig:138:32` 2
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/js-number.zig:130:28` 2
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:288:33` 2
- `packages-zig/utils-zig/src/test/thread-messages.zig:57:40` 2
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/array_hash_map.zig:1683:43` 2
- `packages-zig/node-utils-zig/src/lib/toml.zig:900:35` 2
- `packages-zig/vault-zig/src/lib/keychain-types.zig:150:49` 1
- `packages-zig/node-utils-zig/src/test/termination.test.zig:92:55` 1
- `packages-zig/node-utils-zig/src/test/termination.test.zig:221:66` 1
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:270:47` 1
- `packages-zig/utils-zig/src/lib/reverse-geocode.zig:276:25` 1
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/js-number.zig:197:24` 1
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/format.zig:15:30` 1
- `packages-zig/utils-zig/src/test/test-uuid-generator.test.zig:102:52` 1
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/core/src/lib/message-queue.zig:169:36` 1
- `/home/ash/projects/photosphere/ziggy/packages/ziggy/utils/src/lib/errors.zig:257:30` 1
- `packages-zig/utils-zig/src/lib/image.zig:61:63` 1
- `packages-zig/utils-zig/src/lib/image.zig:60:62` 1
- `packages-zig/utils-zig/src/lib/image.zig:62:57` 1
- `packages-zig/utils-zig/src/lib/js-date.zig:134:21` 1
- `packages-zig/node-utils-zig/src/lib/toml.zig:223:27` 1
- `packages-zig/node-utils-zig/src/lib/toml.zig:899:70` 1
- `packages-zig/node-utils-zig/src/lib/toml.zig:925:46` 1
- `packages-zig/node-utils-zig/src/lib/toml.zig:875:31` 1
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/array_list.zig:110:58` 1
```

### Production

```
packages-zig/storage-zig/src/lib/storage-factory.zig:32:31
packages-zig/storage-zig/src/lib/storage-factory.zig:51:31
packages-zig/serialization-zig/src/lib/bson.zig:602:49
packages-zig/serialization-zig/src/lib/serialization.zig:1458:118
packages-zig/serialization-zig/src/lib/bson.zig:629:37
packages-zig/bdb-zig/src/lib/collection.zig:531:53
packages-zig/bdb-zig/src/lib/collection.zig:530:52
packages-zig/bdb-zig/src/lib/collection.zig:245:53
packages-zig/serialization-zig/src/lib/bson.zig:555:40
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1767:38
packages-zig/media-tools-zig/src/lib/ffmpeg.zig:248:41
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1618:38
packages-zig/media-tools-zig/src/lib/image-magick.zig:142:47
packages-zig/bdb-zig/src/lib/json-stable-stringify.zig:73:32
packages-zig/node-api-zig/src/lib/bson-json.zig:41:56
packages-zig/serialization-zig/src/lib/bson.zig:256:35
packages-zig/bdb-zig/src/lib/js-value.zig:314:24
packages-zig/serialization-zig/src/lib/serialization.zig:368:43
packages-zig/node-api-zig/src/lib/config-file.zig:38:41
packages-zig/media-tools-zig/src/lib/image-magick.zig:223:52
packages-zig/node-api-zig/src/lib/third-party/exif-parser/exif.zig:131:29
packages-zig/node-utils-zig/src/lib/toml.zig:313:33
packages-zig/storage-zig/src/lib/file-storage.zig:34:87
packages-zig/storage-zig/src/lib/file-storage.zig:34:26
packages-zig/serialization-zig/src/lib/serialization.zig:856:39
packages-zig/node-api-zig/src/lib/databases-config.zig:44:32
packages-zig/serialization-zig/src/lib/bson.zig:340:31
packages-zig/merkle-tree-zig/src/lib/buffer-set.zig:67:33
packages-zig/serialization-zig/src/lib/serialization.zig:1425:99
packages-zig/serialization-zig/src/lib/serialization.zig:1422:43
packages-zig/merkle-tree-zig/src/lib/buffer-map.zig:72:37
packages-zig/vault-zig/src/lib/plaintext-vault.zig:280:40
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:498:38
packages-zig/node-utils-zig/src/lib/toml.zig:403:35
packages-zig/node-utils-zig/src/lib/toml.zig:736:28
packages-zig/serialization-zig/src/lib/serialization.zig:810:29
packages-zig/node-api-zig/src/lib/third-party/exif-parser/bufferstream.zig:182:45
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:983:66
packages-zig/node-api-zig/src/lib/hash-file.worker.zig:115:50
packages-zig/node-api-zig/src/lib/third-party/exif-parser/exif.zig:48:45
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1010:40
packages-zig/serialization-zig/src/lib/serialization.zig:1466:50
packages-zig/storage-zig/src/lib/storage-factory.zig:181:49
packages-zig/storage-zig/src/lib/storage-factory.zig:168:44
packages-zig/storage-zig/src/lib/storage-factory.zig:164:48
packages-zig/storage-zig/src/lib/storage-factory.zig:112:57
packages-zig/storage-zig/src/lib/storage-factory.zig:156:49
packages-zig/storage-zig/src/lib/storage-factory.zig:114:35
packages-zig/storage-zig/src/lib/file-storage.zig:234:50
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1428:50
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:945:38
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:404:50
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1086:64
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:2493:40
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1927:29
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1919:31
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1694:38
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1095:70
packages-zig/node-utils-zig/src/lib/fs.zig:625:40
packages-zig/photosphere-core/src/lib/vault.zig:169:47
packages-zig/bdb-zig/src/lib/shard.zig:68:25
packages-zig/bdb-zig/src/lib/shard.zig:56:33
packages-zig/serialization-zig/src/lib/serialization.zig:801:39
packages-zig/node-utils-zig/src/lib/fs.zig:63:30
packages-zig/node-utils-zig/src/lib/fs.zig:589:40
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1469:43
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1402:26
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1056:34
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1041:29
packages-zig/node-utils-zig/src/lib/in-process-tools.zig:91:39
packages-zig/media-tools-zig/src/lib/image-magick.zig:140:41
packages-zig/node-api-zig/src/lib/hash-cache.zig:385:46
packages-zig/vault-zig/src/lib/plaintext-vault.zig:77:32
packages-zig/bdb-zig/src/lib/json-stable-stringify.zig:85:45
packages-zig/media-tools-zig/src/lib/image-magick.zig:126:42
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1366:39
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:868:41
packages-zig/node-utils-zig/src/lib/toml.zig:222:29
packages-zig/node-api-zig/src/lib/databases-config.zig:73:33
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:515:38
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1026:40
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1024:46
packages-zig/storage-zig/src/lib/storage-factory.zig:48:26
packages-zig/serialization-zig/src/lib/serialization.zig:396:55
packages-zig/bdb-zig/src/lib/sort-index.zig:666:49
packages-zig/bdb-zig/src/lib/collection.zig:409:44
packages-zig/photosphere-core/src/lib/saving-assets.zig:281:47
packages-zig/node-utils-zig/src/lib/fs.zig:335:52
packages-zig/node-api-zig/src/lib/verify.worker.zig:207:51
packages-zig/node-api-zig/src/lib/verify.worker.zig:174:42
packages-zig/bdb-zig/src/lib/json-stable-stringify.zig:102:36
packages-zig/node-api-zig/src/lib/replicate-database.worker.zig:127:50
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:195:24
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:191:55
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:190:55
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:190:21
packages-zig/vault-zig/src/lib/plaintext-vault.zig:233:45
packages-zig/photosphere-core/src/lib/share-import.zig:78:66
packages-zig/node-api-zig/src/lib/hash.zig:119:35
packages-zig/node-api-zig/src/lib/hash-cache.zig:906:40
packages-zig/bdb-zig/src/lib/shard.zig:82:26
packages-zig/node-utils-zig/src/lib/in-process-tools.zig:65:36
packages-zig/node-api-zig/src/lib/state-file.zig:29:40
packages-zig/node-api-zig/src/lib/news-state.zig:111:23
packages-zig/photosphere-core/src/lib/pickers.zig:41:42
packages-zig/node-api-zig/src/lib/databases-config.zig:546:23
packages-zig/storage-zig/src/lib/file-storage.zig:548:55
packages-zig/node-utils-zig/src/lib/toml.zig:900:35
packages-zig/node-utils-zig/src/lib/fs.zig:457:46
packages-zig/node-api-zig/src/lib/databases-config.zig:87:33
packages-zig/bdb-zig/src/lib/sort-index.zig:380:148
packages-zig/bdb-zig/src/lib/collection.zig:418:55
packages-zig/bdb-zig/src/lib/collection.zig:413:54
packages-zig/tools-zig/src/lib/image.zig:348:63
packages-zig/tools-zig/src/lib/image.zig:328:87
packages-zig/tools-zig/src/lib/image.zig:328:38
packages-zig/tools-zig/src/lib/image.zig:302:47
packages-zig/tools-zig/src/lib/image.zig:274:39
packages-zig/tools-zig/src/lib/image.zig:258:47
packages-zig/tools-zig/src/lib/image.zig:257:47
packages-zig/tools-zig/src/lib/image.zig:256:83
packages-zig/tools-zig/src/lib/image.zig:256:40
packages-zig/tools-zig/src/lib/image.zig:256:145
packages-zig/node-utils-zig/src/lib/in-process-tools.zig:67:36
packages-zig/node-api-zig/src/lib/databases-config.zig:410:39
packages-zig/node-api-zig/src/lib/database-cache-dir.zig:34:21
packages-zig/bdb-zig/src/lib/merkle-tree.zig:88:44
packages-zig/serialization-zig/src/lib/bson.zig:450:35
packages-zig/node-api-zig/src/lib/database-base-dir.zig:38:32
packages-zig/bdb-zig/src/lib/sort-index.zig:1999:31
packages-zig/bdb-zig/src/lib/sort-index.zig:1973:52
packages-zig/photosphere-core/src/lib/databases.zig:464:47
packages-zig/node-api-zig/src/lib/hash.zig:92:26
packages-zig/vault-zig/src/lib/plaintext-vault.zig:179:47
packages-zig/photosphere-core/src/lib/saving-assets.zig:316:47
packages-zig/node-api-zig/src/lib/news-state.zig:98:41
packages-zig/photosphere-core/src/lib/saving-assets.zig:143:53
packages-zig/photosphere-core/src/lib/pickers.zig:51:25
packages-zig/node-utils-zig/src/lib/fs.zig:1005:21
packages-zig/node-api-zig/src/lib/databases-config.zig:226:29
packages-zig/bdb-zig/src/lib/collection.zig:578:34
packages-zig/photosphere-core/src/lib/events.zig:59:41
packages-zig/node-utils-zig/src/lib/toml.zig:910:41
packages-zig/node-api-zig/src/lib/replicate.zig:481:38
packages-zig/node-api-zig/src/lib/replicate.zig:320:109
packages-zig/node-api-zig/src/lib/replicate.zig:283:43
packages-zig/node-api-zig/src/lib/replicate.zig:276:39
packages-zig/node-api-zig/src/lib/replicate.zig:261:43
packages-zig/node-api-zig/src/lib/replicate.zig:247:43
packages-zig/node-api-zig/src/lib/replicate.zig:212:43
packages-zig/media-tools-zig/src/lib/image-magick.zig:195:35
packages-zig/photosphere-core/src/lib/background-work.zig:689:38
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:202:40
packages-zig/node-api-zig/src/lib/databases-config.zig:481:27
packages-zig/encryption-zig/src/lib/node-crypto.zig:409:30
packages-zig/bdb-zig/src/lib/js-value.zig:338:41
packages-zig/photosphere-core/src/lib/databases.zig:571:47
packages-zig/photosphere-core/src/lib/databases.zig:499:47
packages-zig/node-utils-zig/src/lib/fs.zig:897:39
packages-zig/node-utils-zig/src/lib/fs.zig:896:65
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:276:51
packages-zig/node-api-zig/src/lib/config.worker.zig:157:48
packages-zig/node-api-zig/src/lib/config.worker.zig:156:54
packages-zig/api-zig/src/lib/database-config.zig:109:51
packages-zig/storage-zig/src/lib/file-storage.zig:412:59
packages-zig/storage-zig/src/lib/file-storage.zig:409:116
packages-zig/serialization-zig/src/lib/bson.zig:624:32
packages-zig/photosphere-core/src/lib/vault.zig:132:47
packages-zig/photosphere-core/src/lib/saving-assets.zig:147:54
packages-zig/node-api-zig/src/lib/third-party/mime/Mime.zig:73:52
packages-zig/node-api-zig/src/lib/third-party/exif-parser/exif.zig:57:45
packages-zig/encryption-zig/src/lib/node-crypto.zig:467:39
packages-zig/bdb-zig/src/lib/sort-index.zig:641:42
packages-zig/bdb-zig/src/lib/sort-index.zig:477:46
packages-zig/bdb-zig/src/lib/sort-index.zig:448:45
packages-zig/bdb-zig/src/lib/sort-index.zig:445:45
packages-zig/bdb-zig/src/lib/sort-index.zig:442:46
packages-zig/storage-zig/src/lib/file-storage.zig:550:30
packages-zig/node-utils-zig/src/lib/toml.zig:875:31
packages-zig/node-utils-zig/src/lib/toml.zig:870:25
packages-zig/node-api-zig/src/lib/tree.zig:106:30
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:689:39
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:557:38
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:514:89
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1552:51
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1528:41
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1528:135
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1453:37
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1278:77
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1273:46
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1265:46
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1261:97
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1259:43
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1258:42
packages-zig/node-api-zig/src/lib/hash-cache.zig:104:21
packages-zig/node-api-zig/src/lib/file-scanner.zig:786:39
packages-zig/node-api-zig/src/lib/file-scanner.zig:784:34
packages-zig/node-api-zig/src/lib/file-scanner.zig:705:45
packages-zig/node-api-zig/src/lib/file-scanner.zig:704:57
packages-zig/node-api-zig/src/lib/app-state.zig:99:34
packages-zig/bdb-zig/src/lib/shard.zig:364:49
packages-zig/bdb-zig/src/lib/shard.zig:259:56
packages-zig/bdb-zig/src/lib/merkle-tree.zig:70:44
packages-zig/bdb-zig/src/lib/merkle-tree.zig:49:71
packages-zig/bdb-zig/src/lib/merkle-tree.zig:33:43
packages-zig/bdb-zig/src/lib/json-stable-stringify.zig:90:32
packages-zig/bdb-zig/src/lib/collection.zig:803:35
packages-zig/bdb-zig/src/lib/collection.zig:474:56
packages-zig/photosphere-core/src/lib/mcp-server.zig:444:47
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:988:68
packages-zig/node-api-zig/src/lib/hash-file.worker.zig:169:39
packages-zig/node-api-zig/src/lib/databases-config.zig:539:27
packages-zig/node-api-zig/src/lib/database-cache-dir.zig:44:21
packages-zig/encryption-zig/src/lib/node-crypto.zig:130:26
packages-zig/bdb-zig/src/lib/sort-index.zig:917:63
packages-zig/bdb-zig/src/lib/sort-index.zig:910:67
packages-zig/bdb-zig/src/lib/sort-index.zig:907:60
packages-zig/bdb-zig/src/lib/sort-index.zig:714:55
packages-zig/bdb-zig/src/lib/sort-index.zig:1305:46
packages-zig/bdb-zig/src/lib/database.zig:297:86
packages-zig/bdb-zig/src/lib/collection.zig:510:86
packages-zig/api-zig/src/lib/import-record.zig:215:41
packages-zig/api-zig/src/lib/import-record.zig:112:37
packages-zig/photosphere-core/src/lib/mobile-requests.zig:249:47
packages-zig/photosphere-core/src/lib/databases.zig:534:47
packages-zig/photosphere-core/src/lib/background-work.zig:672:35
packages-zig/node-api-zig/src/lib/sync-database.worker.zig:310:50
packages-zig/node-api-zig/src/lib/file-scanner.zig:231:39
packages-zig/node-api-zig/src/lib/file-scanner.zig:219:74
packages-zig/encryption-zig/src/lib/node-crypto.zig:648:35
packages-zig/encryption-zig/src/lib/encrypt-buffer.zig:49:26
packages-zig/encryption-zig/src/lib/encrypt-buffer.zig:37:39
packages-zig/encryption-zig/src/lib/encrypt-buffer.zig:34:41
packages-zig/photosphere-core/src/lib/share-import.zig:101:64
packages-zig/photosphere-core/src/lib/mobile-requests.zig:284:47
packages-zig/photosphere-core/src/lib/main-process.zig:123:47
packages-zig/photosphere-core/src/lib/background-work.zig:680:35
packages-zig/node-utils-zig/src/lib/toml.zig:723:41
packages-zig/node-api-zig/src/lib/hash-cache.zig:271:43
packages-zig/node-api-zig/src/lib/hash-cache.zig:1391:63
packages-zig/node-api-zig/src/lib/hash-cache.zig:1374:39
packages-zig/node-api-zig/src/lib/file-scanner.zig:685:39
packages-zig/node-api-zig/src/lib/file-scanner.zig:663:39
packages-zig/node-api-zig/src/lib/file-scanner.zig:219:33
packages-zig/node-api-zig/src/lib/databases-config.zig:488:23
packages-zig/node-api-zig/src/lib/app-config.zig:67:19
packages-zig/bdb-zig/src/lib/shard.zig:461:48
packages-zig/bdb-zig/src/lib/shard.zig:401:37
packages-zig/vault-zig/src/lib/plaintext-vault.zig:216:45
packages-zig/tools-zig/src/lib/image.zig:399:33
packages-zig/photosphere-core/src/lib/update-and-news.zig:256:47
packages-zig/photosphere-core/src/lib/pickers.zig:241:47
packages-zig/photosphere-core/src/lib/main-process.zig:81:37
packages-zig/photosphere-core/src/lib/config.zig:188:47
packages-zig/photosphere-core/src/lib/config.zig:153:47
packages-zig/photosphere-core/src/lib/background-work.zig:596:33
packages-zig/node-api-zig/src/lib/validation.zig:51:43
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:915:70
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:911:66
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:907:44
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:856:57
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:799:44
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:788:44
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:446:39
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:446:143
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:435:51
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:433:39
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:381:39
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:371:30
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:366:42
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:341:46
packages-zig/node-api-zig/src/lib/replicate-database.worker.zig:172:36
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:797:37
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:795:47
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:728:43
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:678:43
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:242:28
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1100:55
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1051:61
packages-zig/node-api-zig/src/lib/databases-config.zig:538:31
packages-zig/node-api-zig/src/lib/databases-config.zig:523:34
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:809:41
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:800:41
packages-zig/media-tools-zig/src/lib/image-magick.zig:201:35
packages-zig/media-tools-zig/src/lib/image-magick.zig:198:56
packages-zig/media-tools-zig/src/lib/image-magick.zig:134:94
packages-zig/media-tools-zig/src/lib/image-magick.zig:124:41
packages-zig/encryption-zig/src/lib/node-crypto.zig:562:47
packages-zig/photosphere-core/src/lib/update-and-news.zig:208:36
packages-zig/photosphere-core/src/lib/page-query.zig:47:36
packages-zig/photosphere-core/src/lib/page-query.zig:31:48
packages-zig/photosphere-core/src/lib/background-work.zig:299:40
packages-zig/photosphere-core/src/lib/background-work.zig:237:26
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:516:31
packages-zig/node-api-zig/src/lib/news-state.zig:123:34
packages-zig/node-api-zig/src/lib/hash-cache.zig:597:48
packages-zig/node-api-zig/src/lib/check-database-exists.worker.zig:58:46
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:763:41
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:754:42
packages-zig/encryption-zig/src/lib/node-crypto.zig:639:35
packages-zig/bdb-zig/src/lib/collection.zig:666:47
packages-zig/worker-zig/src/lib/plan-sync.worker.zig:166:51
packages-zig/tools-zig/src/lib/image.zig:478:42
packages-zig/photosphere-core/src/lib/pickers.zig:266:47
packages-zig/photosphere-core/src/lib/mobile-requests.zig:432:47
packages-zig/photosphere-core/src/lib/databases.zig:394:47
packages-zig/photosphere-core/src/lib/config.zig:128:41
packages-zig/node-api-zig/src/lib/replicate.zig:776:42
packages-zig/node-api-zig/src/lib/replicate.zig:690:42
packages-zig/node-api-zig/src/lib/replicate.zig:619:42
packages-zig/node-api-zig/src/lib/replicate.zig:400:39
packages-zig/node-api-zig/src/lib/replicate.zig:399:43
packages-zig/node-api-zig/src/lib/replicate.zig:1180:80
packages-zig/node-api-zig/src/lib/replicate-database.worker.zig:220:36
packages-zig/node-api-zig/src/lib/media-file-database.zig:409:35
packages-zig/merkle-tree-zig/src/lib/compare.zig:91:31
packages-zig/api-zig/src/lib/lan-share/lan-share-receive.zig:57:46
packages-zig/worker-zig/src/lib/plan-prefetch.worker.zig:104:51
packages-zig/photosphere-core/src/lib/saving-assets.zig:88:34
packages-zig/photosphere-core/src/lib/saving-assets.zig:199:53
packages-zig/photosphere-core/src/lib/main-process.zig:504:112
packages-zig/photosphere-core/src/lib/main-process.zig:503:74
packages-zig/node-api-zig/src/lib/hash-cache.zig:912:81
packages-zig/node-api-zig/src/lib/databases-config.zig:466:34
packages-zig/node-api-zig/src/lib/databases-config.zig:434:30
packages-zig/node-api-zig/src/lib/databases-config.zig:348:27
packages-zig/node-api-zig/src/lib/databases-config.zig:277:52
packages-zig/node-api-zig/src/lib/database-base-dir.zig:63:43
packages-zig/encryption-zig/src/lib/node-crypto.zig:327:44
packages-zig/storage-zig/src/lib/storage-factory.zig:116:31
packages-zig/photosphere-core/src/lib/vault.zig:194:47
packages-zig/photosphere-core/src/lib/recents.zig:139:47
packages-zig/photosphere-core/src/lib/mobile-requests.zig:88:95
packages-zig/photosphere-core/src/lib/mobile-requests.zig:407:47
packages-zig/photosphere-core/src/lib/mcp-server.zig:458:36
packages-zig/photosphere-core/src/lib/main-process.zig:317:43
packages-zig/photosphere-core/src/lib/main-process.zig:231:40
packages-zig/photosphere-core/src/lib/logging.zig:78:42
packages-zig/photosphere-core/src/lib/databases.zig:278:37
packages-zig/photosphere-core/src/lib/background-work.zig:479:71
packages-zig/node-api-zig/src/lib/sync-database.worker.zig:61:101
packages-zig/node-api-zig/src/lib/sync-database.worker.zig:181:40
packages-zig/node-api-zig/src/lib/news-state.zig:108:34
packages-zig/node-api-zig/src/lib/news-state.zig:104:31
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:639:32
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:255:27
packages-zig/node-api-zig/src/lib/hash-cache.zig:511:47
packages-zig/node-api-zig/src/lib/hash-cache.zig:474:43
packages-zig/node-api-zig/src/lib/databases-config.zig:554:34
packages-zig/node-api-zig/src/lib/databases-config.zig:353:23
packages-zig/encryption-zig/src/lib/encrypt-stream.zig:97:46
packages-zig/encryption-zig/src/lib/encrypt-stream.zig:246:38
packages-zig/encryption-zig/src/lib/encrypt-stream.zig:105:41
packages-zig/bdb-zig/src/lib/shard.zig:433:48
packages-zig/bdb-zig/src/lib/shard.zig:420:37
packages-zig/api-zig/src/lib/auto-import-settings.zig:225:25
packages-zig/worker-zig/src/lib/plan-auto-import.worker.zig:173:65
packages-zig/worker-zig/src/lib/plan-auto-import.worker.zig:120:51
packages-zig/vault-zig/src/lib/plaintext-vault.zig:402:31
packages-zig/storage-zig/src/lib/storage-factory.zig:177:45
packages-zig/storage-zig/src/lib/storage-factory.zig:174:58
packages-zig/photosphere-core/src/lib/update-and-news.zig:231:47
packages-zig/photosphere-core/src/lib/recents.zig:57:37
packages-zig/photosphere-core/src/lib/pickers.zig:291:47
packages-zig/photosphere-core/src/lib/mobile-requests.zig:457:47
packages-zig/photosphere-core/src/lib/mobile-requests.zig:317:47
packages-zig/photosphere-core/src/lib/mobile-requests.zig:163:99
packages-zig/photosphere-core/src/lib/main-process.zig:493:76
packages-zig/photosphere-core/src/lib/main-process.zig:444:50
packages-zig/photosphere-core/src/lib/main-process.zig:240:40
packages-zig/photosphere-core/src/lib/logging.zig:36:50
packages-zig/photosphere-core/src/lib/logging.zig:30:51
packages-zig/photosphere-core/src/lib/databases.zig:369:47
packages-zig/photosphere-core/src/lib/background-planning.zig:159:80
packages-zig/node-utils-zig/src/lib/yaml.zig:322:45
packages-zig/node-utils-zig/src/lib/photo-folders.zig:93:56
packages-zig/node-utils-zig/src/lib/photo-folders.zig:92:39
packages-zig/node-utils-zig/src/lib/photo-folders.zig:46:33
packages-zig/node-utils-zig/src/lib/photo-folders.zig:152:32
packages-zig/node-utils-zig/src/lib/photo-folders.zig:134:30
packages-zig/node-utils-zig/src/lib/photo-folders.zig:122:34
packages-zig/node-utils-zig/src/lib/node-fs.zig:74:60
packages-zig/node-utils-zig/src/lib/node-fs.zig:74:30
packages-zig/node-api-zig/src/lib/verify.worker.zig:237:30
packages-zig/node-api-zig/src/lib/resolve-storage-credentials.zig:254:43
packages-zig/node-api-zig/src/lib/resolve-storage-credentials.zig:251:65
packages-zig/node-api-zig/src/lib/resolve-storage-credentials.zig:178:32
packages-zig/node-api-zig/src/lib/reset-app-storage.worker.zig:86:48
packages-zig/node-api-zig/src/lib/reset-app-storage.worker.zig:111:57
packages-zig/node-api-zig/src/lib/hash-cache.zig:668:41
packages-zig/node-api-zig/src/lib/hash-cache.zig:487:31
packages-zig/node-api-zig/src/lib/databases-config.zig:484:43
packages-zig/node-api-zig/src/lib/config.worker.zig:441:27
packages-zig/node-api-zig/src/lib/app-config.zig:64:23
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1073:46
packages-zig/merkle-tree-zig/src/lib/merkle-tree.zig:1071:42
packages-zig/encryption-zig/src/lib/node-crypto.zig:716:35
packages-zig/encryption-zig/src/lib/node-crypto.zig:509:39
packages-zig/encryption-zig/src/lib/node-crypto.zig:493:43
packages-zig/encryption-zig/src/lib/node-crypto.zig:392:43
packages-zig/encryption-zig/src/lib/node-crypto.zig:163:26
packages-zig/encryption-zig/src/lib/key-utils.zig:190:46
packages-zig/encryption-zig/src/lib/encrypt-buffer.zig:204:26
packages-zig/bdb-zig/src/lib/sort-index.zig:1223:35
packages-zig/bdb-zig/src/lib/sort-index.zig:1214:48
packages-zig/bdb-zig/src/lib/sort-index.zig:1207:49
packages-zig/bdb-zig/src/lib/js-value.zig:89:32
packages-zig/api-zig/src/lib/import-record.zig:193:27
packages-zig/api-zig/src/lib/auto-import.zig:126:40
packages-zig/tools-zig/src/lib/file-info.zig:31:127
packages-zig/storage-zig/src/lib/storage-factory.zig:138:49
packages-zig/photosphere-core/src/lib/update-and-news.zig:194:36
packages-zig/photosphere-core/src/lib/update-and-news.zig:137:36
packages-zig/photosphere-core/src/lib/share-import.zig:52:44
packages-zig/photosphere-core/src/lib/share-import.zig:136:47
packages-zig/photosphere-core/src/lib/saving-assets.zig:341:47
packages-zig/photosphere-core/src/lib/mobile-requests.zig:83:99
packages-zig/photosphere-core/src/lib/mobile-requests.zig:187:102
packages-zig/photosphere-core/src/lib/mobile-requests.zig:175:99
packages-zig/photosphere-core/src/lib/mobile-requests.zig:130:101
packages-zig/photosphere-core/src/lib/mobile-requests.zig:113:100
packages-zig/photosphere-core/src/lib/main-process.zig:461:50
packages-zig/photosphere-core/src/lib/main-process.zig:338:70
packages-zig/photosphere-core/src/lib/main-process.zig:334:42
packages-zig/photosphere-core/src/lib/main-process.zig:333:73
packages-zig/photosphere-core/src/lib/logging.zig:84:33
packages-zig/photosphere-core/src/lib/logging.zig:67:47
packages-zig/photosphere-core/src/lib/logging.zig:155:43
packages-zig/photosphere-core/src/lib/config.zig:52:35
packages-zig/photosphere-core/src/lib/config.zig:43:39
packages-zig/node-utils-zig/src/lib/yaml.zig:95:25
packages-zig/node-utils-zig/src/lib/yaml.zig:695:28
packages-zig/node-utils-zig/src/lib/yaml.zig:309:33
packages-zig/node-utils-zig/src/lib/toml.zig:911:41
packages-zig/node-utils-zig/src/lib/in-process-tools.zig:93:43
packages-zig/node-api-zig/src/lib/verify.worker.zig:337:31
packages-zig/node-api-zig/src/lib/verify.worker.zig:335:69
packages-zig/node-api-zig/src/lib/verify.worker.zig:326:69
packages-zig/node-api-zig/src/lib/verify.worker.zig:326:35
packages-zig/node-api-zig/src/lib/verify.worker.zig:325:51
packages-zig/node-api-zig/src/lib/verify.worker.zig:324:51
packages-zig/node-api-zig/src/lib/validation.zig:43:45
packages-zig/node-api-zig/src/lib/upload-asset.worker.zig:514:31
packages-zig/node-api-zig/src/lib/reset-app-storage.worker.zig:119:38
packages-zig/node-api-zig/src/lib/reset-app-storage.worker.zig:100:30
packages-zig/node-api-zig/src/lib/news-state.zig:31:90
packages-zig/node-api-zig/src/lib/news-state.zig:30:61
packages-zig/node-api-zig/src/lib/news-state.zig:29:52
packages-zig/node-api-zig/src/lib/news-fetcher.zig:314:26
packages-zig/node-api-zig/src/lib/news-fetcher.zig:273:50
packages-zig/node-api-zig/src/lib/news-fetcher.zig:217:27
packages-zig/node-api-zig/src/lib/news-fetcher.zig:198:26
packages-zig/node-api-zig/src/lib/news-fetcher.zig:179:26
packages-zig/node-api-zig/src/lib/news-fetcher.zig:178:36
packages-zig/node-api-zig/src/lib/news-fetcher.zig:175:32
packages-zig/node-api-zig/src/lib/media-file-database.zig:506:39
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:193:59
packages-zig/node-api-zig/src/lib/import-assets.worker.zig:1068:47
packages-zig/node-api-zig/src/lib/file-scanner.zig:607:47
packages-zig/node-api-zig/src/lib/databases-config.zig:379:41
packages-zig/node-api-zig/src/lib/databases-config.zig:350:39
packages-zig/node-api-zig/src/lib/databases-config.zig:326:38
packages-zig/node-api-zig/src/lib/databases-config.zig:225:34
packages-zig/node-api-zig/src/lib/config.worker.zig:440:27
packages-zig/node-api-zig/src/lib/config.worker.zig:439:27
packages-zig/node-api-zig/src/lib/config.worker.zig:407:35
packages-zig/node-api-zig/src/lib/config.worker.zig:348:46
packages-zig/node-api-zig/src/lib/config.worker.zig:293:46
packages-zig/node-api-zig/src/lib/config-format.zig:458:45
packages-zig/node-api-zig/src/lib/config-format.zig:446:34
packages-zig/node-api-zig/src/lib/config-format.zig:418:50
packages-zig/encryption-zig/src/lib/node-crypto.zig:707:35
packages-zig/bdb-zig/src/lib/js-value.zig:343:24
```

### Tests and third-party ports

These are outside the inventory above: allocations the tests themselves made, and allocations inside the toml and exif-parser ports.

```
packages-zig/node-api-zig/src/test/hash-cache.test.zig:27:26
packages-zig/node-api-zig/src/test/hash-cache.test.zig:302:69
packages-zig/node-api-zig/src/test/hash-cache.test.zig:301:84
third-party/toml/src/parser.zig:1237:47
third-party/toml/src/parser.zig:1234:45
third-party/toml/src/parser.zig:1409:40
third-party/toml/src/parser.zig:1290:55
third-party/toml/src/parser.zig:1262:42
third-party/toml/src/parser.zig:853:55
packages-zig/photosphere-core/src/test/test-support.zig:76:59
packages-zig/photosphere-core/src/test/test-support.zig:155:39
third-party/toml/src/parser.zig:911:61
third-party/toml/src/parser.zig:909:56
third-party/toml/src/parser.zig:872:54
packages-zig/photosphere-core/src/test/test-support.zig:83:113
packages-zig/node-api-zig/src/test/temp-dirs.zig:16:41
packages-zig/node-api-zig/src/test/temp-dirs.zig:16:119
packages-zig/node-api-zig/src/test/temp-dirs.zig:14:57
third-party/toml/src/parser.zig:1286:55
third-party/toml/src/parser.zig:2003:27
third-party/toml/src/document.zig:1030:53
third-party/toml/src/parser.zig:1118:46
third-party/toml/src/parser.zig:1082:23
third-party/toml/src/document.zig:1029:32
third-party/toml/src/document.zig:656:27
third-party/toml/src/document.zig:1278:22
third-party/toml/src/document.zig:1089:39
third-party/toml/src/document.zig:1051:22
third-party/toml/src/document.zig:1043:40
third-party/toml/src/value.zig:282:35
third-party/toml/src/document.zig:480:46
packages-zig/node-api-zig/src/test/hash-cache.test.zig:400:69
packages-zig/node-api-zig/src/test/hash-cache.test.zig:399:84
third-party/toml/src/document.zig:488:66
third-party/toml/src/document.zig:431:60
third-party/toml/src/document.zig:430:52
third-party/toml/src/document.zig:429:51
packages-zig/worker-pool.test.zig:190:70
packages-zig/photosphere-core/src/test/main-process.test.zig:270:30
packages-zig/node-api-zig/src/test/hash-cache.test.zig:284:95
packages-zig/node-api-zig/src/test/hash-cache.test.zig:268:69
third-party/toml/src/value.zig:296:30
third-party/toml/src/parser.zig:233:30
third-party/toml/src/document.zig:500:34
third-party/toml/src/document.zig:495:46
third-party/toml/src/document.zig:220:38
third-party/toml/src/document.zig:1473:29
third-party/toml/src/document.zig:1455:43
packages-zig/node-api-zig/src/test/test-files.zig:32:42
packages-zig/node-api-zig/src/test/hash-cache.test.zig:534:118
third-party/toml/src/document.zig:865:37
third-party/toml/src/document.zig:861:43
third-party/toml/src/document.zig:485:34
third-party/toml/src/document.zig:1265:22
packages-zig/cli-a-infrastructure.test.zig:337:74
packages-zig/node-api-zig/src/test/hash-cache.test.zig:548:37
packages-zig/node-api-zig/src/test/hash-cache.test.zig:448:26
packages-zig/node-api-zig/src/test/hash-cache.test.zig:433:66
packages-zig/node-api-zig/src/test/hash-cache.test.zig:316:91
packages-zig/node-api-zig/src/test/hash-cache.test.zig:314:87
packages-zig/node-api-zig/src/test/hash-cache.test.zig:1277:40
packages-zig/node-api-zig/src/test/hash-cache.test.zig:1276:43
packages-zig/node-api-zig/src/test/hash-cache.test.zig:1249:54
```

## Reported by the Ziggy test run

Run `mise exec -- zig build test --summary all` in the Ziggy checkout on 2026-12-04. The root run was stopped after 35 minutes, and the `config-state` test binary was then run on its own and stopped after 4 minutes. Neither finished: the leaks are printed as each test ends, and the test step had not got through the set. Together they reported 59801 `memory address ... leaked` lines naming 262 distinct allocation sites.

The frame named is the one nearest the allocation in that trace. The order is by how often the run named each site, not a count of distinct allocations.

### Production

```
- `packages/ziggy/config-state/src/lib/state.zig:33:48` 18182
- `packages/ziggy/config-state/src/lib/typed.zig:165:51` 17677
- `packages/ziggy/config-state/src/lib/typed.zig:60:38` 17619
- `packages/ziggy/config-state/src/lib/typed.zig:285:30` 4017
- `packages/ziggy/utils/src/lib/test-uuid-generator.zig:112:34` 99
- `packages/ziggy/core/src/lib/task-queue/task-queue.zig:476:45` 97
- `packages/ziggy/utils/src/lib/random-uuid-generator.zig:40:34` 87
- `packages/ziggy/utils/src/lib/path.zig:135:30` 64
- `packages/ziggy/config-state/src/lib/platform.zig:56:35` 58
- `packages/ziggy/utils/src/lib/path.zig:108:32` 33
- `packages/ziggy/utils/src/lib/path.zig:352:39` 30
- `packages/ziggy/core/src/lib/handlers.zig:204:49` 29
- `packages/ziggy/utils/src/lib/path.zig:335:30` 26
- `packages/ziggy/config-state/src/lib/key-path.zig:42:33` 23
- `packages/ziggy/utils/src/lib/json.zig:13:41` 20
- `packages/ziggy/config-state/src/lib/atomic-file.zig:260:42` 20
- `packages/ziggy/core/src/lib/worker-messages.zig:226:41` 19
- `packages/ziggy/core/src/lib/task-queue/types.zig:221:67` 16
- `packages/ziggy/config-state/src/lib/atomic-file.zig:433:40` 14
- `packages/ziggy/utils/src/lib/path.zig:333:34` 14
- `packages/ziggy/utils/src/lib/js-number.zig:172:28` 13
- `packages/ziggy/config-state/src/lib/atomic-file.zig:399:40` 12
- `packages/ziggy/utils/src/lib/file-test-uuid-generator.zig:34:47` 12
- `packages/ziggy/utils/src/lib/timestamp-provider.zig:38:34` 11
- `packages/ziggy/utils/src/lib/format.zig:24:30` 10
- `packages/ziggy/config-state/src/lib/state.zig:58:41` 9
- `packages/ziggy/dev/src/lib/pickers.zig:46:54` 8
- `packages/ziggy/utils/src/lib/wrapped-error.zig:51:42` 8
- `packages/ziggy/utils/src/lib/file-test-uuid-generator.zig:70:30` 8
- `packages/ziggy/core/src/lib/worker.zig:401:41` 8
- `packages/ziggy/core/src/lib/exec.zig:116:46` 8
- `packages/ziggy/config-state/src/lib/typed.zig:278:26` 8
- `packages/ziggy/core/src/lib/handlers.zig:240:46` 7
- `packages/ziggy/core/src/lib/worker-messages.zig:240:40` 7
- `packages/ziggy/config-state/src/lib/key-path.zig:50:35` 7
- `packages/ziggy/config-state/src/lib/json-toml.zig:61:56` 6
- `packages/ziggy/config-state/src/lib/config.zig:293:37` 6
- `packages/ziggy/config-state/src/lib/key-path.zig:118:27` 6
- `packages/ziggy/config-state/src/lib/json-toml.zig:61:34` 6
- `packages/ziggy/config-state/src/lib/key-path.zig:107:35` 6
- `packages/ziggy/utils/src/lib/path.zig:330:38` 5
- `packages/ziggy/utils/src/lib/errors.zig:259:30` 5
- `packages/ziggy/core/src/lib/task-queue/json-value.zig:32:58` 5
- `packages/ziggy/core/src/lib/exec.zig:595:39` 5
- `packages/ziggy/dev/src/lib/pickers.zig:52:62` 4
- `packages/ziggy/dev/src/lib/pickers.zig:48:54` 4
- `packages/ziggy/dev/src/lib/pickers.zig:65:29` 4
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:956:51` 4
- `packages/ziggy/utils/src/lib/format.zig:60:26` 4
- `packages/ziggy/utils/src/lib/format.zig:68:26` 4
- `packages/ziggy/utils/src/lib/format.zig:52:26` 4
- `packages/ziggy/utils/src/lib/path.zig:392:42` 4
- `packages/ziggy/core/src/lib/json.zig:14:41` 4
- `packages/ziggy/core/src/lib/exec.zig:117:46` 4
- `packages/ziggy/config-state/src/lib/typed.zig:211:39` 4
- `packages/ziggy/config-state/src/lib/state.zig:39:46` 4
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:990:51` 3
- `packages/ziggy/config-state/src/lib/json-toml.zig:94:54` 3
- `packages/ziggy/config-state/src/lib/json-toml.zig:58:35` 3
- `packages/ziggy/config-state/src/lib/json-toml.zig:37:67` 3
- `packages/ziggy/config-state/src/lib/json-toml.zig:60:39` 3
- `packages/ziggy/config-state/src/lib/config.zig:167:32` 3
- `packages/ziggy/config-state/src/lib/key-path.zig:148:23` 3
- `packages/ziggy/config-state/src/lib/config.zig:308:31` 3
- `packages/ziggy/utils/src/lib/path.zig:303:56` 3
- `packages/ziggy/utils/src/lib/path.zig:692:110` 3
- `packages/ziggy/core/src/lib/message-queue.zig:169:36` 3
- `packages/ziggy/core/src/lib/native-message.zig:264:40` 3
- `packages/ziggy/core/src/lib/task-queue/json-value.zig:29:41` 3
- `packages/ziggy/core/src/lib/exec.zig:597:43` 3
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:587:28` 2
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:1024:51` 2
- `apps/ziggy-template/backend/src/lib/hello-world.zig:50:40` 2
- `apps/ziggy-template/backend/src/lib/hello-world.zig:52:44` 2
- `packages/ziggy/core/src/lib/handlers.zig:230:49` 2
- `packages/ziggy/core/src/lib/handlers.zig:236:50` 2
- `packages/ziggy/core/src/lib/handlers.zig:226:38` 2
- `packages/ziggy/core/src/lib/task-queue/json-value.zig:18:58` 2
- `packages/ziggy/core/src/lib/task-queue/job-progress.zig:17:19` 2
- `packages/ziggy/config-state/src/lib/state.zig:162:59` 2
- `packages/ziggy/dev/src/lib/pickers.zig:56:58` 1
- `packages/ziggy/dev/src/lib/pickers.zig:62:58` 1
- `packages/ziggy/dev/src/lib/pickers.zig:58:66` 1
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:146:57` 1
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:139:38` 1
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:393:33` 1
- `apps/ziggy-test-app/backend/src/lib/handlers.zig:234:43` 1
- `packages/ziggy/log/src/lib/console.zig:84:32` 1
- `packages/ziggy/log/src/lib/console.zig:114:32` 1
- `packages/ziggy/utils/src/lib/format.zig:15:30` 1
- `packages/ziggy/utils/src/lib/path.zig:299:50` 1
- `packages/ziggy/utils/src/lib/errors.zig:257:30` 1
- `packages/ziggy/utils/src/lib/js-number.zig:168:28` 1
- `packages/ziggy/core/src/lib/handlers.zig:244:34` 1
- `packages/ziggy/core/src/lib/task-runner.zig:460:81` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:411:37` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:413:41` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:414:44` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:412:44` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:599:43` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:408:42` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:425:42` 1
- `packages/ziggy/core/src/lib/worker.zig:138:42` 1
- `packages/ziggy/core/src/lib/worker-pool.zig:527:40` 1
- `packages/ziggy/core/src/lib/native-message.zig:270:43` 1
- `packages/ziggy/core/src/lib/native-message.zig:272:41` 1
- `packages/ziggy/core/src/lib/native-message.zig:274:46` 1
- `packages/ziggy/core/src/lib/native-message.zig:250:44` 1
- `packages/ziggy/core/src/lib/native-message.zig:255:43` 1
- `packages/ziggy/core/src/lib/task-queue/worker.zig:49:40` 1
- `packages/ziggy/core/src/lib/task-queue/worker.zig:47:39` 1
- `packages/ziggy/core/src/lib/task-queue/json-value.zig:17:72` 1
- `packages/ziggy/core/src/lib/task-queue/json-value.zig:21:41` 1
- `packages/ziggy/core/src/lib/task-queue/job-progress.zig:46:22` 1
- `packages/ziggy/core/src/lib/task-queue/job-progress.zig:42:18` 1
- `packages/ziggy/core/src/lib/exec.zig:612:47` 1
- `packages/ziggy/core/src/lib/exec.zig:614:44` 1
- `packages/ziggy/core/src/lib/task-queue/types.zig:153:69` 1
- `packages/ziggy/core/src/lib/task-queue/types.zig:160:78` 1
- `packages/ziggy/config-state/src/lib/typed.zig:178:55` 1
- `packages/ziggy/config-state/src/lib/typed.zig:67:46` 1
- `packages/ziggy/config-state/src/lib/typed.zig:183:38` 1
```

### Tests and third-party ports

```
- `packages/ziggy/utils/src/test/path.test.zig:23:40` 138
- `packages/ziggy/core/src/test/worker-messages.test.zig:13:54` 135
- `packages/ziggy/core/src/test/worker-messages.test.zig:14:52` 135
- `packages/ziggy/config-state/src/test/state.test.zig:273:40` 129
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:139:40` 103
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:403:77` 17
- `packages/ziggy/core/src/test/theme-start.test.zig:32:47` 14
- `packages/ziggy/core/src/test/theme-start.test.zig:33:44` 14
- `packages/ziggy/core/src/test/theme-start.test.zig:34:43` 14
- `packages/ziggy/core/src/test/worker-messages.test.zig:187:52` 14
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:109:24` 12
- `packages/ziggy/core/src/test/task-queue/json-value.test.zig:10:58` 11
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1234:45` 9
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1237:47` 9
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1290:55` 9
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1030:53` 9
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1262:42` 9
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1272:22` 9
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1291:48` 9
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:12:30` 9
- `packages/ziggy/core/src/test/dispatcher.test.zig:1212:47` 8
- `packages/ziggy/core/src/test/dispatcher.test.zig:1213:44` 8
- `packages/ziggy/core/src/test/dispatcher.test.zig:1214:43` 8
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:853:55` 6
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1029:32` 6
- `apps/ziggy-test-app/backend/src/test/config-handlers.test.zig:20:44` 6
- `apps/ziggy-test-app/backend/src/test/config-handlers.test.zig:21:45` 6
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:872:54` 6
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1018:27` 6
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1020:45` 6
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:909:56` 6
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:911:61` 6
- `packages/ziggy/core/src/test/theme-start.test.zig:76:45` 6
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:400:33` 6
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:401:38` 6
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:402:33` 6
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:403:32` 6
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:905:45` 5
- `packages/ziggy/core/src/test/app-log.test.zig:179:29` 5
- `packages/ziggy/core/src/test/app-log.test.zig:183:29` 5
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:117:59` 4
- `packages/ziggy/core/src/test/task-queue/types.test.zig:15:51` 4
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:1392:63` 4
- `packages/ziggy/core/src/test/task-queue/task-context.test.zig:69:49` 4
- `packages/ziggy/core/src/test/exec.test.zig:186:30` 4
- `packages/ziggy/core/src/test/worker-messages.test.zig:112:52` 4
- `packages/ziggy/core/src/test/worker-messages.test.zig:163:50` 4
- `packages/ziggy/config-state/src/test/state.test.zig:371:42` 4
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1265:22` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:865:37` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:488:66` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1051:22` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:861:43` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1278:22` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1089:39` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:1043:40` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:480:46` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1409:40` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:869:30` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:870:33` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:487:34` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/document.zig:656:27` 3
- `apps/ziggy-test-app/zig-pkg/toml-0.6.0-L7MJe3OzCwA3XOqr_osjlm3RKU-wMgeeap3oKpgdfuYw/src/parser.zig:1410:19` 3
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:32:24` 3
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:51:24` 3
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:70:24` 3
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:142:24` 3
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:166:24` 3
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:76:41` 3
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:1267:24` 3
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:1484:65` 3
- `packages/ziggy/core/src/test/exec.test.zig:52:24` 3
- `packages/ziggy/config-state/src/test/state.test.zig:354:57` 3
- `packages/ziggy/core/src/test/dispatcher.test.zig:1305:49` 2
- `packages/ziggy/core/src/test/dispatcher.test.zig:1364:53` 2
- `packages/ziggy/core/src/test/test-app.zig:200:47` 2
- `packages/ziggy/core/src/test/theme-start.test.zig:85:42` 2
- `packages/ziggy/core/src/test/theme-start.test.zig:93:53` 2
- `packages/ziggy/core/src/test/task-queue/types.test.zig:17:53` 2
- `packages/ziggy/core/src/test/task-queue/types.test.zig:19:57` 2
- `packages/ziggy/core/src/test/task-queue/concurrency.test.zig:230:77` 2
- `packages/ziggy/core/src/test/task-queue/concurrency.test.zig:228:33` 2
- `packages/ziggy/core/src/test/task-queue/concurrency.test.zig:229:38` 2
- `packages/ziggy/core/src/test/task-queue/concurrency.test.zig:230:32` 2
- `packages/ziggy/core/src/test/task-queue/job-progress.test.zig:28:55` 2
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:401:68` 2
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:1392:33` 2
- `packages/ziggy/core/src/test/exec.test.zig:168:44` 2
- `packages/ziggy/core/src/test/exec.test.zig:169:37` 2
- `packages/ziggy/core/src/test/worker-messages.test.zig:66:49` 2
- `packages/ziggy/core/src/test/worker-messages.test.zig:89:55` 2
- `packages/ziggy/config-state/src/test/state.test.zig:354:29` 2
- `packages/ziggy/log/src/test/log.test.zig:287:41` 1
- `packages/ziggy/log/src/test/log.test.zig:299:58` 1
- `packages/ziggy/log/src/test/log.test.zig:294:58` 1
- `packages/ziggy/utils/src/test/test-uuid-generator.test.zig:102:52` 1
- `packages/ziggy/utils/src/test/path.test.zig:280:62` 1
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:81:60` 1
- `packages/ziggy/utils/src/test/file-test-uuid-generator.test.zig:151:80` 1
- `packages/ziggy/core/src/test/main-thread.test.zig:478:44` 1
- `packages/ziggy/core/src/test/main-thread.test.zig:479:43` 1
- `packages/ziggy/core/src/test/main-thread.test.zig:487:45` 1
- `packages/ziggy/core/src/test/main-thread.test.zig:488:44` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1267:59` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1266:45` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1296:53` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1299:42` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1284:45` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1345:42` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1348:44` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1394:59` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1393:45` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1426:59` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1425:45` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1461:53` 1
- `packages/ziggy/core/src/test/dispatcher.test.zig:1452:45` 1
- `packages/ziggy/core/src/test/app.test.zig:222:47` 1
- `packages/ziggy/core/src/test/app.test.zig:407:50` 1
- `packages/ziggy/core/src/test/app.test.zig:384:47` 1
- `packages/ziggy/core/src/test/app.test.zig:293:35` 1
- `packages/ziggy/core/src/test/app.test.zig:299:43` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:66:44` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:67:43` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:75:45` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:76:44` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:669:39` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:825:55` 1
- `packages/ziggy/core/src/test/task-runner.test.zig:828:43` 1
- `packages/ziggy/core/src/test/task-queue/worker.test.zig:20:19` 1
- `packages/ziggy/core/src/test/task-queue/json-value.test.zig:14:57` 1
- `packages/ziggy/core/src/test/task-queue/types.test.zig:37:52` 1
- `packages/ziggy/core/src/test/task-queue/types.test.zig:36:51` 1
- `packages/ziggy/core/src/test/task-queue/concurrency.test.zig:229:68` 1
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:74:43` 1
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:1267:61` 1
- `packages/ziggy/core/src/test/task-queue/task-queue.test.zig:1484:35` 1
- `packages/ziggy/config-state/src/test/state.test.zig:139:32` 1
```

### std frames only

These traces name no frame of Ziggy: the allocation is inside std, and the trace left out the frames that called it.

```
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/multi_array_list.zig:542:51` 192
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/array_list.zig:438:67` 5
- `/home/ash/.local/share/mise/installs/zig/0.16.0/lib/std/mem/Allocator.zig:142:26` 1
```
