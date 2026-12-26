# Failed CLI pairing test in zig-unit-tests

## Failure

GitHub Actions run https://github.com/ashleydavis/photosphere/actions/runs/51924071883, workflow `CI`, job `zig-unit-tests` on Windows, step "Run the Zig unit tests". The CLI test binary reported 531 passed, 10 skipped and 1 failed. The failing test was `cli-c-databases.test.test.secrets send tells a mistyped pairing code from an absent device`.

The test expected the sender to print `Pairing code rejected: a device was found but it is using a different code.` but the sender printed `Receiver found!` and `Secret sent successfully!`.

## Root cause

`apps/cli-zig/src/test/cli-c-databases.test.zig` draws the sender's pairing code and the receiver's pairing code with two independent calls to `randomPairingCode`, and never checks that the two codes differ. Each code is a random number from 1000 to 9999, so the two values are equal about once in 9000 draws. When they are equal, the receiver started for the test is waiting for exactly the code the sender uses. The sender discovers that receiver and pairs with it, so the test's expected mismatch does not happen. The CI output is the matching-code path.

## Experiments

- `root-cause/experiment-1.log`: forced `randomPairingCode` to return 8684 on every call, making the sender and receiver codes equal. `zig build test -Dcli-test-file=cli-c-databases.test.zig` reported 35 pass, 2 fail. Both `dbs send tells a mistyped pairing code from an absent device` and `secrets send tells a mistyped pairing code from an absent device` failed, and the secrets test printed `Receiver found!` and `Secret sent successfully!`, matching the CI failure output.
- `root-cause/experiment-2.log`: restored random drawing and added `differentRandomPairingCode`, which redraws until the receiver's code differs from the sender's code, for both mismatch tests. The same test command exited with status 0 and all tests passed.

These runs show the two sides: equal codes cause the exact failure seen in CI; making the codes different removes it.

## Why external commands are in the unit test job

`build.zig` compiles every `*.test.zig` under `apps/cli-zig/src/test` into a single test binary named `cli-tests`, and `zig build test` runs that binary as part of its test step. CI's `zig-unit-tests` job therefore runs these files in the same job as the package unit tests.

The CLI files are not unit tests in the isolated sense. `apps/cli-zig/src/test/test-helpers.zig` provides these helpers used by `cli-c-databases.test.zig`:

- `runCli` spawns the built `psi` program with `std.process.run`, capturing stdout, stderr and exit code.
- `startCliAndWaitFor` spawns a second `psi` process as the receiving device and waits for text on its stdout.
- `cliEnvironment` creates temporary config, vault and temp directories, writes a local news feed, and selects a per-test UDP port with `freeUdpPort` so broadcasts do not collide with other tests.

These tests exercise the real command line, output formatting, exit codes, timers and local network discovery. That is why they use external commands. It also means they are integration tests: they depend on process startup, real sockets and LAN discovery broadcasts, filesystem paths, timeouts and random pairing codes. They are not isolated from the machine or from each other. In this case the isolation gap was inside the test's own inputs: the random codes were not constrained to differ.

## Files

- `root-cause/ci-failure.log`: failed job log from run 51924071883.
- `root-cause/experiment-1.log`: local run with forced equal pairing codes, showing both mismatch tests fail with the CI output.
- `root-cause/experiment-2.log`: local control run with codes guaranteed to differ, all tests passing.
