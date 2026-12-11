# Root cause of the app-smoke-tests memory leak

## The failure

- Run: https://github.com/ashleydavis/photosphere/actions/runs/48747023311, workflow "Test macOS arm64", job `app-smoke-tests` (`149857256094`), commit `39ff4635e`.
- The job built the app in Debug, so `std.start` installed `DebugAllocator`, and the smoke suite failed every scenario whose app log held a leak report.
- Result: `Passed 59, skipped 2, failed 14`, with `Failed: 35-auto-import 42-s3-sync-prefetch 49-background-import 45-s3-share-replica-sync 51-database-list-live 53-photo-date 55-existing-remote-auto-import 56-large-asset-push 50-background-sync 57-prefetch-retries 58-sync-waits-for-prefetch 59-prefetch-encrypted-replica 62-sync 71-background-jobs`.
- The same failures were in the previous runs on zig-2 from 2026-12-10 and 2026-12-09, so this was constant, not intermittent. The last run whose `app-smoke-tests` job passed was on 2026-11-30, before leak detection was added to the smoke suite; every run since has failed.

## The root cause

The macOS and Windows native-call handlers for `backgroundLog` parsed the request with `std.json.parseFromSliceLeaky` and never freed the result. Unlike `parseFromSlice`, that call does not give the caller a `Parsed` with a `deinit`; whatever it allocated stays. When the background work's message contains a JSON escape, such as the quoted database path in `No database to fill in: "..." is not a partial replica`, the scanner copies the message out of the request instead of borrowing it, and that copy is leaked on every such report. The Linux native app parsed the same request with `parseFromSlice` and `defer parsed.deinit()`, so it never leaked and its smoke suite passed.

The failing scenarios are the ones that run background work and report a message with an escape; the macOS leak reports name `_json.parseFromSliceLeaky` in the allocation stack, and the 62-sync report names the handler itself.

## The experiments

Experiment 1 (local, cause present): a test in `apps/photosphere/native/macos/src/test/native_calls.test.zig` passed the 62-sync message, whose quoted path arrives escaped, through the same `call` with `std.testing.allocator`. Expected a DebugAllocator leak report. It failed with `1 leaks`, and the stack ended at `native_calls.zig:102:52 in call`. The command was `mise exec -- zig build test -Dtest-file=__native_calls_only__ --summary all`; its full output is `local-experiment-1.log`.

Experiment 2 (local, cause removed): the macOS and Windows handlers were changed to `parseFromSlice` with `defer parsed.deinit()`, and nothing else. The same command then printed `Build Summary: 51/51 steps succeeded; 611/612 tests passed (1 skipped)` and no DebugAllocator report. Full output: `local-experiment-2.log`.

Experiment 3 (workflow, both sides): run https://github.com/ashleydavis/photosphere/actions/runs/48771426096, `root-cause-experiment.yml` on `macos-26`, run by hand on `tmp-root-cause-macos-smoke-leak`. Both jobs built the app in Debug and ran scenario 62-sync only, differing only in the commit checked out. `cause-present` checked out `3fa92e814`, the leaking code, and failed with `LEAK REPORT in app.log`, `error(DebugAllocator): memory address 0x12f2c1000 leaked:` and `FAILED: 62-sync leaked memory`; its result line was `Passed 0, skipped 0, failed 1`. `cause-removed` checked out `ec2aa2360`, which differs from it only in freeing the parsed report, and passed with `PASSED: 62-sync` and `Passed 1, skipped 0, failed 0`. Both job logs are `ci-run-48771426096-cause-present.log` and `ci-run-48771426096-cause-removed.log`.

Experiment 4 (workflow, the whole job): run https://github.com/ashleydavis/photosphere/actions/runs/48773297138, job `full-suite-cause-removed`, on `macos-26-arm64` image version `20261130.0538.1`, the same image and version as the failing job. It checked out `ec2aa2360` and ran the whole app smoke suite, the same 73 scenarios the failing job ran. Result: `Passed 73, skipped 2, failed 0`, where the failing job's result was `Passed 59, skipped 2, failed 14` from the same 73 scenarios. The whole job passes with only the one cause removed, so every one of the 14 failing scenarios is explained by it. Its log is `ci-run-48773297138-full-suite-cause-removed.log`.

## What the files show

- `ci-run-48747023311-app-smoke-tests.log`: the full log of the failing job, downloaded with `gh run view 48747023311 --job 149857256094 --log`. Line 3417 holds `FAILED: 62-sync leaked memory`.
- `ci-run-48747023311-62-sync-app.log`: the app log of scenario 62 from the failing run, holding the leak report and its stack through `parseFromSliceLeaky`.
- `ci-run-48747023311-scenario-logs/`: every scenario's app log and runner log from the failing job, so each failing scenario's leak reports can be read.
- `local-experiment-1.log`: the local cause-present test run, failing with the leak at the same handler.
- `local-experiment-2.log`: the local cause-removed test run, passing with no leak.
- `ci-run-48771426096-cause-present.log` and `ci-run-48771426096-cause-removed.log`: the two jobs of the 62-sync experiment.
- `ci-run-48773297138-full-suite-cause-removed.log`: the whole smoke suite on the fixed commit, passing all 73 scenarios.
- `.github/workflows/root-cause-experiment.yml` and `.github/workflows/root-cause-experiment-full-suite.yml` on this branch: the experiments, so they can be run again. The first is started by hand, the second by a push to this branch.
