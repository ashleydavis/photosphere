# The S3 client leaks its request call, and its results borrow from it

## The problem

`S3Client.sendOnce` allocates a `MetaRequestCall` for every S3 request
(`packages-zig/storage-zig/src/lib/s3-client.zig:1657`). It hands the call back to `run`, which hands it to the
operation, and nobody frees it:

- `s3-client.zig:1659` has `defer call.deinit()`, but `deinit` frees only the mutex and condition variable. The
  struct itself, its copied response headers and its response body are never freed.
- Every operation reads its result out of that call (`ContentType`, `Body`, `ContentRange`, `ChecksumSHA256`), and
  those are slices into memory the call owns.
- `putObject`, `deleteObject`, `deleteObjects`, `copyObject` and the uploader discard the call after reading
  nothing from it, so those requests leak the whole call.
- The `run` retry path replaces the first call with a second one and never frees the first
  (`s3-client.zig:1557`).

The leak has been invisible because callers run inside arenas, which free the call along with everything else when
the arena is freed. `readEncryptionHeader` has the same shape: it returns a slice of the read buffer, and the read
buffer is never freed (`packages-zig/storage-zig/src/lib/read-encryption-header.zig:76-89`).

## Why it blocks removing the per-file arena in decrypt

Arena 20 sat in `packages-zig/node-api-zig/src/lib/decrypt.zig`, one arena per file, on `page_allocator`. It was
what freed each file's S3 call and its result buffers. Removing the arena without fixing the ownership above makes
every file leak its call, headers and body. That is the larger job this note records.

## Current state of the working tree

The work on this was started and then reverted, so no file carries it now:

- `s3-client.zig`, `read-encryption-header.zig`, `cloud-storage.zig` and `decrypt.zig` are back to their committed
  state.
- Arena 20 in `decrypt.zig` stays, approved, because removing it needs this fix first.

The bug is therefore still present and still hidden by the arenas that callers use.

## What a complete fix needs

1. Give `MetaRequestCall` a `destroy` that frees each header name and value, the headers list, the body list, the
   mutex and condition variable, and the struct.
2. In `sendOnce`, replace `defer call.deinit()` with `errdefer call.destroy()`, so a failed request frees its call
   and a successful one gives ownership to the caller.
3. In `run`, destroy the first call before retrying, and destroy the call after building the error from it.
4. Make each operation copy out what it returns and then destroy the call:
   - `headObject`: dupe `ContentType` and `ChecksumSHA256`.
   - `getObject`: move the body out with `call.body.toOwnedSlice(allocator)` and dupe `ContentRange`.
   - `listObjectsV2`: the parser already copies, so destroy the call after parsing.
   - `putObject`, `deleteObject`, `deleteObjects`, `copyObject`: destroy the call immediately.
   - `Upload.done`: destroy the call on both branches.
5. Free the request-side allocations in each operation too: the `ArrayList(IHeader)` each builds, the `max-keys`
   text, the `Content-MD5`, the copy source, and the body of `deleteObjects`.
6. In the `self.send` (replaced sender) path of `headObject`, `getObject` and `listObjectsV2`, copy the borrowed
   values onto the caller's allocator, so mock senders and the real client have the same ownership contract.
7. `readEncryptionHeader`: free the read buffer with `defer`, and return `allocator.dupe` of the 32-byte hash so the
   caller owns what it gets.
8. Update the callers that now own memory to free it: `cloud-storage.read`, `checkWriteLock`, `fileExists`,
   `storedHash`, `info`, plus `encrypt.zig` and `apps/cli-zig/src/cmd/list.zig` for the header hash. `listFiles` and
   `listDirs` return names that alias the parsed keys, so they must copy the names and the continuation token before
   freeing the parsed result.
9. With that done, the per-file arena in `decrypt` can go: pass the task allocator to `decryptFile` and free the two
   progress messages the batch loop builds. Until then that arena stays, because it is what frees each file's S3
   call.

## Something to check while doing it

`parseListObjectsV2` leaks the temporary text it reads for `IsTruncated`, and leaks its two lists and the
continuation token if parsing fails. The `CloudStorage.listFiles` and `listDirs` results alias the parsed keys, so
whoever frees the parse must first copy the names they return.

## Tests to run once fixed

- `bun run test:zig`
- `bun run test:cli:zig` for the decrypt command and `psi list`
- The storage package's own tests, especially the mock-sender ones in `cloud-storage-operations.test.zig`,
  `cloud-storage-locks.test.zig`, `s3-range-readable-stream.test.zig` and
  `cloud-storage-write-stream-hashed.test.zig`.
