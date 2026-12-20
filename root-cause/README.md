# Root cause: macOS arm64 zig-unit-tests timeout

## The failure

- Test iOS run https://github.com/ashleydavis/photosphere/actions/runs/50582001423, job `zig-unit-tests` (job 156079621785), on commit `980d6939caa45cb34301b0b001675928bf6f095a`, runner `macos-26-arm64` image `20261215.0569.1`:
  - `2026-12-20T05:03:40.4960100Z Format test images and videos are in /Users/runner/work/photosphere/photosphere/test/formats`
  - `2026-12-20T05:42:26.4939820Z ##[error]The action 'Run the Zig unit tests' has timed out after 40 minutes.`
- Test macOS arm64 run https://github.com/ashleydavis/photosphere/actions/runs/50582001449, job `zig-unit-tests` (job 156078631632), on the same commit and runner image:
  - `2026-12-20T04:51:21.5927310Z Format test images and videos are in /Users/runner/work/photosphere/photosphere/test/formats`
  - `2026-12-20T05:31:19.0352190Z ##[error]The action 'Run the Zig unit tests' has timed out after 40 minutes.`

The step being run is `zig build test -Dcpu=baseline --summary all --test-timeout 20m`.

## The root cause

Commit `7942b2c02` ("Removal of arena allocations and fixes for memory leaks.") removed the per-test `std.heap.ArenaAllocator` from `packages-zig/bdb-zig/src/test/sort-index.test.zig` (100 occurrences, plus 293 other test files) and made the tests allocate directly from `std.testing.allocator`. In Zig 0.16.0 `std.testing.allocator` is a `std.heap.DebugAllocator` configured with `stack_trace_frames = 10` and `resize_stack_traces = true` (`lib/std/testing.zig` lines 21 to 29), so every allocation and free in those tests records allocation metadata and captures a stack trace. On macOS arm64 stack unwinding goes through the Mach-O `SelfInfo` unwinder (`lib/std/debug/SelfInfo/MachO.zig`, `can_unwind = true`), which makes that per-allocation bookkeeping very slow. The allocation-heavy multipage sort-index tests (1,600, 3,600 and 150,000 records) take 49 to 331 seconds each and gigabytes of memory, so the unit test program cannot finish inside the 40-minute job timeout. The old code, with an arena per test, passed the same tests in 566.9 seconds on macOS arm64.

## The experiment that proves it

Experiment run https://github.com/ashleydavis/photosphere/actions/runs/50592566790, on experiment commit `eaac5c8d6dace0a8891c18d7a86167dd00fc0336`, whose parent is the failed commit `980d6939caa45cb34301b0b001675928bf6f095a`. The workflow is `.github/workflows/root-cause-experiment.yml`.

Two jobs ran the failed commit unchanged (cause present), and two jobs ran commit `eaac5c8d6` where only `packages-zig/bdb-zig/src/test/sort-index.test.zig` differs: its 113 uses of `std.testing.allocator` are replaced by `std.heap.smp_allocator`, which does not use `DebugAllocator`. Every job ran the same step, `zig build test -Dcpu=baseline --summary all --test-timeout 20m`, with a 40-minute timeout on `macos-26` image `20261215.0569.1`, after compiling the unit test program once per side.

With the cause present (failed commit `980d6939c`):

- `present-ios` (job 156111237006): `2026-12-20T07:31:52.6791550Z ##[error]The action 'Run the Zig unit tests' has timed out after 40 minutes.`
- `present-macos-arm64` (job 156111236981): `2026-12-20T07:31:47.4739810Z ##[error]The action 'Run the Zig unit tests' has timed out after 40 minutes.`

With only that cause removed (commit `eaac5c8d6`):

- `removed-ios` (job 156110744167): success.
  - `2026-12-20T07:00:46.0200540Z Build Summary: 51/51 steps succeeded; 4417/4426 tests passed (9 skipped)`
  - `2026-12-20T07:00:46.0201310Z |  +- run test unit-tests 3859 pass, 8 skip (3867 total) 10m MaxRSS:2G`
- `removed-macos-arm64` (job 156110744128): success.
  - `2026-12-20T06:59:32.7750200Z Build Summary: 51/51 steps succeeded; 4417/4426 tests passed (9 skipped)`
  - `2026-12-20T06:59:32.7750940Z |  +- run test unit-tests 3859 pass, 8 skip (3867 total) 9m MaxRSS:2G`

## Supporting evidence from 13 December

- Debug timing diagnostic, macOS arm64 run https://github.com/ashleydavis/photosphere/actions/runs/49078225702 job 150972654052 and iOS run https://github.com/ashleydavis/photosphere/actions/runs/49078225723 job 150973378001, every test run directly with its duration printed. The slow tests are in `bdb-zig.src.test.sort-index.test`:
  - `1599/3867 ... deleteRecord finds the records of a value that spans pages outside the leaf the value leads to ... 266000ms`
  - `1600/3867 ... updateRecord finds the records of a value that spans pages outside the leaf the value leads to ... 256000ms`
  - `1611/3867 ... updateRecord removes a page emptied in the middle of the page chain, linking its neighbours ... 265000ms`
  - `1612/3867 ... deleteRecord removes a page emptied in the middle of the page chain, linking its neighbours ... 265000ms`
  - `1613/3867 ... updateRecord and deleteRecord of a record the index does not hold look through every page and change nothing ... 331000ms`
  - The 30-minute watchdog stopped the program at test 1614 of 3867, before the 150,000-record sort-index test.
- ReleaseSafe memory diagnostic, macOS arm64 run https://github.com/ashleydavis/photosphere/actions/runs/49125255254 job 151117278596, running the two test programs directly with the testing allocator:
  - `memorystatus: killing largest compressed process unit-tests [13547] 44129 MB`
  - `memorystatus: killing largest compressed process unit-tests [27028] 44157 MB`
  - The bdb program was killed at test 95 of 156 after 8 minutes; the full program was killed after 9 minutes.
- ReleaseSafe `smp_allocator` diagnostic, macOS arm64 run https://github.com/ashleydavis/photosphere/actions/runs/49129161295 job 151129557844, with only `sort-index.test.zig` changed to `std.heap.smp_allocator`:
  - `=== bdb: the test program exited with status 0`, `The run took 59 s`
  - `=== all: the test program exited with status 0`, `The run took 262 s`
- Old code with arenas, macOS arm64 run https://github.com/ashleydavis/photosphere/actions/runs/49092429942 job 151013548632, commit `82cd00750` (last green), Debug:
  - `Total time: 566.9s`
  - `Build Summary: 51/51 steps succeeded; 4391/4399 tests passed (8 skipped)`

A local Linux run (`mise exec -- zig build test -Dcpu=baseline -Dtest-file=bdb-zig/sort-index.test.zig --summary all --test-timeout 20m`) passed 151 tests in 3m with `MaxRSS:295M`; Linux does not use the Mach-O self-unwinder, so the slow behaviour was only observed in the macOS arm64 CI jobs.

## Evidence files

- `root-cause/logs/experiment-present-ios.log`: job log of experiment run 50592566790 job 156111237006, cause present, failed with the 40-minute timeout.
- `root-cause/logs/experiment-present-macos-arm64.log`: job log of experiment run 50592566790 job 156111236981, cause present, failed with the 40-minute timeout.
- `root-cause/logs/experiment-removed-ios.log`: job log of experiment run 50592566790 job 156110744167, cause removed, passed 4417/4426 tests.
- `root-cause/logs/experiment-removed-macos-arm64.log`: job log of experiment run 50592566790 job 156110744128, cause removed, passed 4417/4426 tests.
- `root-cause/logs/original-failure-ios.log`: job log of the original failing Test iOS run 50582001423 job 156079621785.
- `root-cause/logs/original-failure-macos-arm64.log`: job log of the original failing Test macOS arm64 run 50582001449 job 156078631632.
- `root-cause/logs/diagnostic-debug-timing-macos-arm64.log`: job log of the 13 December Debug timing diagnostic on macOS arm64, showing the 49 to 331 second sort-index tests.
- `root-cause/logs/diagnostic-debug-timing-ios.log`: job log of the same Debug timing diagnostic on iOS.
- `root-cause/logs/diagnostic-memory-kill-macos-arm64.log`: job log of the 13 December ReleaseSafe memory diagnostic, showing the jetsam kills at 44 GB compressed memory.
- `root-cause/logs/diagnostic-smp-pass-macos-arm64.log`: job log of the 13 December ReleaseSafe diagnostic with `std.heap.smp_allocator` in `sort-index.test.zig`, showing both test programs passing.
- `root-cause/logs/diagnostic-oldcode-pass-macos-arm64.log`: job log of the 13 December diagnostic on the last green commit `82cd00750`, showing the Debug unit tests passing in 566.9 seconds.
