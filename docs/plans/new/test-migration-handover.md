# Task handler test migration: handover

## Goal

Ziggy and Photosphere both compile (`zig build compile` in each), and every Zig test in both passes.

## What is in progress

The test half of the task-handler signature migration. The production half is already done in the working tree.

**Done:**

- Handlers now take `(services: TaskServices, timers: Timers, io: std.Io, allocator, context: TaskContext, data)` instead of the old `(allocator, io, timers, log, data, ITaskContext)`.
- `packages-zig/node-api-zig/src/test/recording-task-context.zig` is rebuilt around a real `RunningTask` and `WorkerRuntime`: `services(log)` gives the handler a `TaskServices`, `context()` gives a `TaskContext`, `events()` and `messagesOfType()` read what the handler sent, and `cancel()` posts a cancel the handler's `isCancelled` sees.
- `packages-zig/node-api-zig/src/test/test-environment.zig` has `testServices(log)`, `testTaskContext()` and `parseResult(allocator, result)`, and the missing `utils-zig` import at line 59 was added.
- `taskEntries` was removed. The handler list is now written out where each pool is made: `node_api_task_entries` in `packages-zig/photosphere-core/src/index.zig`, `task_types` in `apps/cli-zig/src/lib/init-cmd.zig` and `task_entries` in `test-environment.zig`.
- Seven test files are converted and compile: `get-import-record`, `create-database`, `create-default-database`, `get-database-summary`, `set-database-origin`, `sync-database` and `load-assets`.
- Ziggy compiles: `zig build compile` in `/home/ash/projects/photosphere/ziggy` succeeds with no errors.

**Not done, which is why Photosphere does not compile:** 18 node-api test files still call the old signature. `zig build compile` reports 56 errors, all in `packages-zig/node-api-zig/src/test/`, and no production file fails.

## Reproducing

Run every command through `mise exec --`, from the directory named.

- Photosphere compile: `mise exec -- zig build compile` in this repository's root (`/home/ash/projects/photosphere/photosphere`). It currently fails with `error: 56 compilation errors`, all in `packages-zig/node-api-zig/src/test/`, and no production file fails.
- Ziggy compile: `mise exec -- zig build compile` in `/home/ash/projects/photosphere/ziggy`. It passes.
- Ziggy tests: `mise exec -- zig build test` in that same Ziggy checkout. It fails in `apps/ziggy-test-app/backend`, including a `DebugAllocator` leak from `std.json.parseFromValueLeaky` in the payload-stats handler (see below).
- Photosphere tests: `bun run test:zig` from the Photosphere root, or `bun run test:everything`. Neither can pass until compile does, so fix compile first.

## Where things are

- Test helpers: `packages-zig/node-api-zig/src/test/test-environment.zig`. It has `task_entries` (the pool's task types), `setupEnvironment`, `testServices(log)`, `testTaskContext()` and `parseResult(allocator, result) !std.json.Value`. `testServices` still sets `.task = undefined`, so it is safe only for a handler that never touches its task.
- A second, local copy of `testServices`/`testTaskContext` lives in `packages-zig/node-api-zig/src/test/config.worker.test.zig` (line 43).
- `packages-zig/node-api-zig/src/test/recording-task-context.zig` is the helper for a handler that does touch its task: `services(log)` gives a real `TaskServices`, `context()` a `TaskContext`, `events()` and `messagesOfType()` what the handler sent, and `cancel()` a cancel it will see.
- The new signature, for reference: `fn (services: ziggy.task_runner.TaskServices, timers: Timers, io: std.Io, allocator: std.mem.Allocator, context: ziggy.task_runner.TaskContext, data: std.json.Value) anyerror!?[]const u8`.
- `TaskServices` is defined in Ziggy at `packages/ziggy/core/src/lib/task-runner.zig`, holding `task: *RunningTask` and `log: ILog`. `RunningTask` holds `worker: *WorkerRuntime`, task id and source, children and failure.
- Handlers that touch `services.task` (for example `services.task.worker.uuid_generator`, `services.isCancelled`) will crash on the `undefined` task, so the fake cannot be a struct of nulls.

## Also failing, separately

Ziggy's `zig build test` fails in `apps/ziggy-test-app/backend` before the library is reached:

- `test.payload-stats reports the length and checksum of a multi-megabyte payload`, `counts the bytes of text with non-ASCII characters` and `without text is an error reply` each log an error, and the first leaks from `std.json.parseFromValueLeaky` (`std/json/static.zig:733`, allocating a slice).
- `test.file-roundtrip`, `test.cancelling hello-long`, `test.queue-from-app`, `test.cancel-from-app`, `test.run-in-turn`, `test.pick-files`, `test.pick-folder`, `test.pick-file` and `test.a cancelled dialog` also log errors; `test.cancelling hello-long` reports `[Frontend] the page failed`.
- These are in the same handler migration: they call handlers through the app's own registration and fail on the same signature change. Fix them after Photosphere compiles.

## Working tree

The migration is already applied across 164 files and is uncommitted. Do not revert, stash or check any of it out. The human stages files as they review, so `git diff` can look empty for work that is staged: use `git status` and `git diff HEAD`.

## Failing files and call sites

56 errors, by file, from `zig build compile` in this checkout (all in `packages-zig/node-api-zig/src/test/`):

- `replicate-database.worker.test.zig`: 14 call sites, lines 120 to 402
- `consolidate-database.worker.test.zig`: 9 call sites, lines 155 to 359
- `lan-share.worker.test.zig`: 7, line 245 (a `TaskHandler` type mismatch in `HandlerRun`) and lines 499 to 631
- `prefetch-database.worker.test.zig`: 4, lines 103, 175, 199, 336
- `evict-originals.worker.test.zig`: 3, lines 192, 694, 713
- `check-database-exists.worker.test.zig`: 3, lines 59, 145, 166
- `save-asset.worker.test.zig`: 2, lines 28, 161
- `save-assets-batch.worker.test.zig`: 2, lines 38, 189
- `move-assets.worker.test.zig`: 2, lines 191, 430
- `config.worker.test.zig`: 2, lines 159 and 169. `Sandbox.readConfig` returns `std.json.Value`, but the handlers now return `?[]const u8`, so it needs `parseResult`, and the assertion at 169 compares that to `.null`
- `verify.worker.test.zig`: 1, line 50
- `upload-asset.worker.test.zig`: 1, line 184, seven arguments where six are expected (the old tool runner argument)
- `reset-app-storage.worker.test.zig`: 1, line 85
- `import-assets.worker.test.zig`: 1, line 798
- `hash-file.worker.test.zig`: 1, line 170, seven arguments where six are expected (the old tool runner argument)
- `create-auto-import-scanner.test.zig`: 1, line 13 imports `registerFolderMediaSourceBuilder`, which no longer exists
- `cleanup-sources.worker.test.zig`: 1, line 15 imports `registerFolderMediaSourceBuilder`, which no longer exists
- `check.worker.test.zig`: 1, line 194, seven arguments where six are expected (the old tool runner argument)

`test-task-context.zig` still returns `ITaskContext` and is still used by `config`, `evict-originals`, `move-assets`, `reset-app-storage`, `save-asset` and `save-assets-batch`; those files have to move to `RecordingTaskContext` or lose it.

## The open design question

Resolved: `RecordingTaskContext` is no longer a vtable fake. It builds a real `RunningTask` on a `WorkerRuntime` that the recorder owns, so every `TaskServices` call a handler makes reaches a task that answers, sends and cancels. The recorder supports a task cancelled from the start (`cancelAfterCalls = 0`) and one that never cancels; any other count panics, since no test asks for it.

## Constraints still in force

- One change at a time. No adapters, wrappers or new files.
- No `info.params` signature reflection, no formatting changes, no renames.
- Setting the log to `null` is banned. No arena allocators without approval.
- No git operations that change state: no stage, commit, push, checkout of changes, reset or branch commands.
- Every test is run and any failure fixed at its cause. Never fake, skip or loosen a test.
- Work in this checkout. Run commands through `mise exec --`.
