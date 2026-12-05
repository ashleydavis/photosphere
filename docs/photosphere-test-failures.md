# Photosphere test failures

Run with `mise exec -- zig build test --summary all` at the repository root. The default optimize mode is Debug. Last run: 2026-12-03.

## Results

| Step | Total | Passed | Skipped | Failed | Crashed | Leaks |
| --- | --- | --- | --- | --- | --- | --- |
| unit tests of the packages | 3816 | 3787 | 5 | 9 | 15 | 3233 |
| tests of the CLI (`cli-tests`) | 534 | 519 | 1 | 14 | 0 | 0 |
| termination-test | 13 | 13 | 0 | 0 | 0 | 0 |
| apple-sdk | 5 | 5 | 0 | 0 | 0 | 0 |
| translate-target | 2 | 2 | 0 | 0 | 0 | 0 |

`Build Summary: 44/51 steps succeeded (2 failed); 4328/4372 tests passed (6 skipped, 23 failed, 15 crashed)`.

Four runs of this work, all on 2026-12-03:

| Run | Passed | Failed | Crashed |
| --- | --- | --- | --- |
| before the caches were removed | 4275/4391 | 39 | 71 |
| after the caches were removed | 4296/4372 | 37 | 33 |
| after fixing `encodeAsn1Length` | 4311/4372 | 40 | 15 |
| after returning the JSON null result | 4328/4372 | 23 | 15 |

The first run's 71 crashes were 42 `A database could not free the collection metadata`, which removing the caches fixed. The fall from 33 to 15 crashes is the 23 `Invalid free` reports in the LAN share tests: `encodeAsn1Length` returned a list's items, a slice of a larger allocation, and `encodeAsn1Tag` freed it as though it were the whole allocation. It now returns an owned slice. The fall from 40 to 23 failures is the 17 tests calling `parseResult` on a handler that returned a Zig null: `saveAssetHandler`, `uploadAssetHandler` and `syncDatabaseHandler` returned no reply where the caller expects the JSON text `null`, and now return it.

The leaks are recorded in [leaky parses](leaky-parses.md#reported-by-the-photosphere-test-run).

## Failures

### Output comparison failed on leak reports (14)

The expected output is empty or the expected lines, and the found output is the same text followed by `[DebugAllocator] ... memory address ... leaked:` traces from the child process.

- `commands.test.test.verify prints the report`
- `commands.test.test.verify reports a modified file`
- `commands.test.test.consolidate creates a remote that does not exist, then finds it already joined`
- `commands.test.test.consolidate joins an unrelated remote`
- `commands.test.test.consolidate reports a remote it cannot lock`
- `commands.test.test.replicate prints the report and copies the files`
- `commands.test.test.encrypt encrypts the database in place, then skips what it already encrypted`
- `commands.test.test.decrypt decrypts the database in place`
- `commands.test.test.check reports which files are already in the database`
- `commands.test.test.check scans a directory`
- `commands.test.test.mcp answers an MCP session`
- `commands.test.test.secrets send and receive transfer a secret over the local network`
- `commands.test.test.dbs send and receive transfer a database and its secrets over the local network`
- `node-api-zig.src.test.lan-share.worker.test.test.receiveShareHandler calls receiver.start with the supplied code and returns the delivered payload`

### A payload envelope came back where the payload was expected (1)

`node-api-zig.src.test.lan-share.worker.test.test.sendPayloadHandler constructs the sender with payload/code, sends to the endpoint, and returns success true`: expected the secret document on its own, found `{"codeHash":"d7697570462f7562b83e81258de0f1e41832e98072e44c36ec8efec46786e24e","payload":{...}}`.

### Failed assertions (7)

- `commands.test.test.check reports a file it cannot hash`: `expect(std.mem.endsWith(u8, result.stderr, failedLine))` at `apps/cli-zig/src/test/commands.test.zig:2406`
- `lan-share-network-zig.src.test.lan-share-receiver.test.test.a payload that is zero written as a fraction is falsy, and a number too long for an integer is not`: `expect((try receivePayloadText(discoveryPort, allocator, "0.0")) == null)` at `lan-share-receiver.test.zig:34`
- ``lan-share-network-zig.src.test.lan-share-sender.test.test.a falsy payload is received as no payload, as the callers' `if (!rawPayload)` reads it``: `expect((try sendAndReceive(discoveryPort, allocator, .{ .bool = false })) == null)` at `lan-share-sender.test.zig:373`
- `node-api-zig.src.test.import-assets.worker.test.test.no more child tasks than the configured limit are in flight at once, and every file is still hashed`: `expect(context.backend.peakTasksInFlight <= limit)` at `import-assets.worker.test.zig:808`
- `node-api-zig.src.test.import-assets.worker.test.test.the limit is read from the task data, so a different caller gets a different limit`: `expect(context.backend.peakTasksInFlight <= 2)` at `import-assets.worker.test.zig:827`
- `node-api-zig.src.test.import-assets.worker.test.test.a missing or nonsensical concurrency limit fails loudly rather than importing unbounded`: expected `error.Thrown`, found a JSON object
- `node-api-zig.src.test.media-source-registry.test.test.two folders are presented as one composite source`: expected 2, found 88764200

### Third-party ZIP load failed (1)

`node-api-zig.src.test.third-party-jszip.test.test.names that are array indexes come first, in order, and a repeated name keeps its place`: `TypeError: Cannot set properties of null (setting 'unsafeOriginalName')` at `node-api-zig/src/lib/third-party/jszip/load.zig:48`.

## Crashes

15 crash reports. The causes, by message:

- 6 with `Segmentation fault`, in `hash-file.worker` and `shared-hash-cache`, iterating the shared hash cache map at `hash-cache.zig:1409` from `forgetSharedHashCaches`
- 8 with `attempt to use null value`, in the LAN share tests
- 1 with `access of union field 'string' while field 'object' is active`, at `lan-share-receiver.test.zig:316`

| Test file | Crashed |
| --- | --- |
| `lan-share-network-zig` lan-share-receiver | 4 |
| `lan-share-network-zig` lan-share-sender | 1 |
| `node-api-zig` hash-file.worker | 4 |
| `node-api-zig` lan-share.worker | 4 |
| `node-api-zig` shared-hash-cache | 2 |

Which hash-file and shared-hash-cache tests crash is not the same from one run to the next.

## Crashed tests, by file

#### `lan-share-network-zig.src.test.lan-share-receiver` (4)

- accepts payload with correct code hash
- answers a body that is not JSON with 400 and a path it does not serve with 404, and keeps waiting
- a payload with a repeated key is read with its last value
- does not abort when request count stays within budget

#### `lan-share-network-zig.src.test.lan-share-sender` (1)

- full send-receive round trip

#### `node-api-zig.src.test.hash-file.worker` (4)

- computes hash via validateAndHash when not in cache
- does not send any messages
- looks a photo library item up by the identity it was given, not by its temporary path
- throws when validateAndHash returns undefined

#### `node-api-zig.src.test.lan-share.worker` (4)

- findReceiverHandler cancels the sender when the context reports cancellation
- findReceiverHandler returns { endpoint: null } on timeout
- receiveShareHandler cancels the receiver when the context reports cancellation and stops watching afterwards
- receiveShareHandler returns { payload: null } when no payload arrives before the timeout

#### `node-api-zig.src.test.shared-hash-cache` (2)

- a cache that has been written since is read again
- caches in different directories are kept apart
