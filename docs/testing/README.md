# Testing

Manual and automated test documentation for Photosphere.

## Running tests

All commands are run from the repo root.

Run the full set for your platform, all at once (compile, the unit tests, the Zig unit tests, the Zig CLI smoke tests, the Photosphere App smoke tests on the host and the mobile Photosphere App smoke tests):

```bash
bun run test:everything
```

Or `bun run tev` for short.

Runs are gated on changed paths: a script is only run when the paths it watches (listed in `what-changed.yaml`) differ from what they were at the last passing run, so a docs-only change runs nothing. Add `-- --force` to run everything regardless, or `-- --plan` to print the decision without running anything. `bun run test:everything:force` runs the whole set regardless. The gate needs the `what-changed` executable on your PATH, from [its releases page](https://github.com/ashleydavis/what-changed/releases).

That is also what the checked-in git hooks run. They gate commits and pushes locally, and they have to be installed once per clone. See [Git hooks](../git-hooks.md).

## Memory leaks fail the tests

Every suite builds what it tests in Debug. In Debug, Zig's `std.start` installs its `DebugAllocator`, which prints every allocation still live when a process exits:

```
error(DebugAllocator): memory address 0x... leaked:
```

That report does not change the exit code. The CLI smoke suite fails a test whose log holds one, and the desktop and mobile smoke suite fails a scenario whose logs hold one, so a leak fails the run and the test workflow job. The release workflows keep building `ReleaseSafe`.

A manual walkthrough treats a leak report the same way: it fails the step and the test.

Run all unit tests:

```bash
bun run test
```

Run a single unit test by name or pattern:

```bash
bun run test -- <test-name-or-pattern>
```

Run unit tests in watch mode:

```bash
bun run test:watch
```

Run all CLI smoke tests (see [The Zig port of psi](#the-zig-port-of-psi)):

```bash
bun run test:cli:zig
```

Run a single CLI smoke test by number or name:

```bash
bun run test:cli:zig -- 43
bun run test:cli:zig -- replicate-partial
```

Run the Photosphere App smoke tests, which drive the Photosphere App on Ziggy through its test hooks (see [Ziggy architecture](https://github.com/ashleydavis/ziggy/blob/main/docs/architecture.md), [Photosphere on Ziggy](../photosphere-on-ziggy.md) and [Photosphere smoke tests](../../apps/photosphere-smoke-tests/README.md)). The desktop suite runs on the host operating system, the mobile suites on the Android emulator pool or device and on the iOS simulator or a connected iOS device. `PHOTOSPHERE_SMOKE_SCENARIO=<number or name>` in front of any of them runs one scenario:

```bash
bun run test:ziggy       # desktop, on the host operating system
bun run test:ziggy:and   # Android emulator or attached device
bun run test:ziggy:ios   # iOS simulator or connected device (needs macOS with Xcode)
```

`bun run test:zig` runs `zig build test` at the root of the repository: the unit tests of every package in `packages-zig` and the tests of the Zig CLI, in one build. Ziggy's own tests run in its repository. `-Dtest-file=<package>/<file>.test.zig` (for the CLI `-Dcli-test-file=<file>.test.zig`) runs one file. `zig build compile` compiles every Zig source file and test set without running anything, including the Windows backend, the Windows native app check and the Android APK; the macOS and iOS cores need a Mac with Xcode.

### Hunting flaky tests

A suite that passes once has told you very little. A mode that fails one run in two hundred passes every normal check and still breaks a build later. `find-flakey-tests` drives the full suite in a loop and only calls it clean after a long unbroken streak of green runs:

```bash
bun run find-flakey-tests                    # asks what to loop, then how long a streak
bun run find-flakey-tests -- --script test   # loop one suite: test, test:cli:zig, test:ziggy, test:ziggy:and, test:ziggy:ios
bun run find-flakey-tests -- --target 500    # a longer streak
bun run find-flakey-tests -- --resume 42     # carry on from a session that banked 42 green runs
bun run find-flakey-tests -- --ladder        # each suite in turn, cheapest first
bun run find-flakey-tests -- --help
```

**Run with no arguments on a terminal and it asks** rather than assuming: which suite to loop (the suites above plus `everything` and `ladder`), then, for a single suite, whether to narrow to one test by number or part of its name, then how many consecutive green runs to require. Every prompt has a default, so pressing enter three times gives you `everything` until 100 green runs, which is what it used to do without asking. Passing `--script`, `--command` or `--ladder` skips the questions, and so does a run with no terminal attached, which is why the git hook and CI never block on it.

`--ladder` climbs the suites one at a time instead of looping the whole set: the full streak of the cheapest suite, then the next, on up through every suite the pre-commit hook runs, stopping at the first rung that fails. Looping everything is the slowest possible way to find a flaky unit test, and a red unit run names its test in seconds where the same failure inside a parallel run of everything has to be dug out of a lane. Each rung's run logs go in their own numbered subdirectory of the session, and a failure prints the command to carry on from that rung once it is fixed, since the rungs below it are already proven on this tree. `--target` is the streak required of every rung, and `--resume` applies to the first rung only, the one the session restarts on. Name your own rungs (from the same suites `--script` accepts) to climb something else: `--ladder "test test:cli:zig test:ziggy:ios"` is how to include the iOS suite on macOS, which the default rungs leave out because it can never pass on Linux.

Before each run it prints when that run should end and when the whole streak should, as a clock time and as a time from now. The estimate is the mean of the last ten runs, so it appears from the second run onwards, tightens as the session goes on, and follows the machine as it speeds up or slows down instead of staying anchored to how the session began. It counts time spent running only, so a pause waiting for an emulator pool, or a crashed run that is retried, puts the real finish later than the estimate says.

It runs `bun run test:everything -- --force` each time. `--force` matters: without it the gate skips suites that have not changed, so the loop could run hundreds of times without ever exercising the suite that is flaky.

It stops at the first real failure, because the point is the streak and a streak with a failure in it is not a streak. On failure it writes a report naming the lane and the test that failed, the tail of that run's output, snapshots of the per-test log files the next run would otherwise overwrite, and the state of the machine at that moment: free memory, attached devices, and any kernel out-of-memory kills in the last hour. That last part is there because several failures found this way were caused by the machine and not the code, and none of them were visible in the suite's own output.

A crash of the Bun runtime itself (SIGSEGV, SIGILL, a panic) is not a failure of the code under test, so such a run is retried rather than counted against the streak. Five in a row stops the session, since a result resting on that many crashes would mean nothing. Every crash is listed in the summary either way, so they can never pass unnoticed.

A sick Android emulator pool is treated the same way, and only when the looped command drives the emulators (`test:ziggy:and` and the whole set do; the unit tests, the CLI suite, the Photosphere App on the host and the iOS suite do not). The loop pauses rather than failing: it says the pool is sick, keeps the streak, and waits up to an hour for the emulators to come back, resuming by itself with however many devices are restarted. A run that went red while the pool was sick is not counted against the streak either. It gives up only if the pool stays away, or if five runs in a row go red with a sick pool.

Everything is written under `tmp/find-flakey-tests/<timestamp>/` (gitignored): one log per run, plus `report.txt` on failure. The paths are printed on the last lines of output.

Exit status is 0 when the streak is reached, 1 when a run failed, 2 on bad usage, 3 when too many Bun crashes in a row made the result meaningless, and 4 when the emulator pool it depends on did not come back.

The loop itself has no automated test. Its own behaviour on failure (counting the streak, bailing at the first failure, telling a Bun crash apart from a real failure, writing the report) is therefore unverified except by running it.

Once a suite is sound on its own, the next question is whether it is sound in company. That is [Hunting suites that break each other](#hunting-suites-that-break-each-other), below.

### Hunting suites that break each other

`bun run test:everything` starts the suites concurrently, so two of them that touch the same file, port, directory, lock or device can fail each other in ways that never show up when either is run alone. That is a different failure class from ordinary flakiness: the suite is not unreliable in itself, it is unreliable in company. It is also on the commit path, because that parallel runner is what the git hooks run, so a pair that interferes refuses a commit with a failure nobody can reproduce afterwards.

`check-parallel-tests` runs every selected script alone first, then runs every combination of two of them at the same time, and reports only the failures that appear in company and not alone:

```bash
bun run test:parallel                              # everything this machine can run, mobile included
bun run test:parallel -- --scripts "test test:cli:zig" # just these two, for a quick answer
bun run test:parallel -- --help
```

**A default run needs the emulator pool already up.** It checks every suite `bun run test:everything` starts in a parallel lane, plus the mobile suites this machine can run: each script alone, then every pair of them. Those are the suites that already run beside each other on every commit, so a pair that contends refuses a commit whether or not this check looked at it. `compile` (a build, not a suite) and `test:zig` are left out. The number of pairs grows with the square of the number of suites, so name `--scripts` explicitly when you want a quick answer: that gives you precisely the scripts you asked for and no mobile detection.

**Everything runs once.** Each script alone once, each combination once. A conflict that only shows up on some runs will be missed, so this answers whether a conflict is there, not how often it happens. That is a deliberate trade for a run you might actually start: `bun run find-flakey-tests` is the tool for the second question.

`test:ziggy:ios` is included only on macOS, and `test:ziggy:and` only where the Android tooling is installed and `bun run emu:and:status` reports a ready device. Either one that cannot run is dropped with a printed reason rather than left in to fail every combination it appears in, and the summary says how many combinations went unchecked as a result, so a reduced run can never be mistaken for a clean one. The check never starts, stops or restarts an emulator: that is the human's job.

**Self-pairs are included**, so three scripts is 6 combinations rather than 3: each script is also checked against a second copy of itself. Nothing in `test:everything` runs one suite twice at once, but two worktrees, two developers on one machine, or a rerun started before the last one finished all do. A self-pair failure means exactly that: the suite cannot be run twice at once, usually because it hardcodes a path, a port or a lock.

**Nothing is muted.** A pair that `SERIAL_GROUPS` in `scripts/test-everything-parallel.sh` keeps apart is reported as interference like any other, because a known conflict is still a conflict.

The three verdicts:

- **ok** - both scripts are sound alone and both sides passed when run together.
- **interference** - both scripts are sound alone and at least one side failed when they ran together. This is a real finding, and it is a bug to fix rather than one to write down: find what the pair contends on (a fixed port, path, lock or device) and make it per-run, so a second copy of the suite cannot collide with the first.
- **inconclusive** - at least one script failed on its own, so nothing the pair did proves anything. Ordinary flakiness has masked the answer. Run `bun run find-flakey-tests -- --script <name>` on that script first: the two tools are a pair, one proves a suite is sound alone and the other proves it is sound in company, and the second is only meaningful once the first has passed.

Exit status is 0 when nothing was found, 1 when interference was, 2 on bad usage, 3 when too many Bun crashes in a row made the result meaningless, 4 when the emulator pool degraded mid-run, and 5 when nothing was found but something was inconclusive.

Everything is written under `tmp/parallel-check/<timestamp>/` (gitignored): one log per side, plus a `report.txt` on a finding that names the failing side, quotes the useful part of the log, and records the state of the machine. Nothing is ever deleted or overwritten, so old sessions are yours to clear.

The check itself has no automated test. Like `find-flakey-tests`, it is an instrument rather than something on the commit path, and its own behaviour is verified by running it.

### Running both, and fixing what they find

`/test:harden` is the slash command that drives the pair in the order that costs least: it asks how many green runs a rung the ladder should require, runs `bun run test:parallel` first because it is the cheaper of the two, then `bun run find-flakey-tests -- --ladder --target <target>`, and fixes what either turns red, one minimal committed fix at a time in a worktree, until both pass.

Ten runs a rung is the usual answer to its question. Below about ten the result says very little, since a mode that fails one run in fifty passes a short streak most of the time. Name a few rungs with `--ladder "..."` to climb part of the set rather than all of it. The parallel check has no equivalent number: it runs each combination exactly once whatever is chosen.

The command is at `.claude/commands/test/harden.md`, and everything it does can be done by hand with the two commands above.

### Running the Android tests over several emulators

`bun run test:ziggy:and` runs one scenario per device at a time across every pool emulator on the LAN bridge, so the suite finishes faster with more emulators. See [the run script's notes](../../apps/photosphere-smoke-tests/run.md) for how the devices are chosen.

Bring up a pool of five alongside your own emulator:

```bash
bun run emu:and:up             # one writable emulator, keeps its state, for hand testing
bun run emu:and:pool:up        # five more, each on its own cloned AVD and its own tap
bun run emu:and:pool:down      # stops only the pool
bun run emu:and:pool:restart   # pool:down then pool:up, leaving your own emulator alone
bun run emu:and:down           # stops only your own emulator
```

Each pool emulator runs on a writable clone of your base AVD, about 8KB each, because two emulators cannot share one AVD. Set `PHOTOSPHERE_EMULATOR_COUNT` to change the pool size. Pin a run to particular devices with `PHOTOSPHERE_ANDROID_DEVICES="emulator-5556 emulator-5558"`, for example to leave your hand-testing emulator out of it.

### Every smoke test runs on an emulator and on a real device

There is no such thing here as a test that is only for an emulator. Every mobile smoke test is meant to pass on a pool emulator and on a mobile, and a test that passes on one and fails on the other is a broken test, not a test that has found its limit. The two differ in ways worth designing for, and there are only a few of them:

- **A mobile holds somebody's photo library.** A test that watches the whole library imports thousands of photos on a mobile and two on an emulator, so any test that switches automatic import on gives itself an album of its own (a directory of its own under `/sdcard/DCIM`, since MediaStore files an item under the directory it sits in) and points automatic import at that album alone. Tests 47, 49 and 50 all do this. Getting it wrong looks like a test waiting for a count it will never see.
- **A mobile reaches the host through the port reverses adb sets up over USB**, not over a real network, and a large upload through that tunnel can time out where the same upload over an emulator's network carries. Where that matters, the mobile gets a smaller fixture.
- **A mobile can be showing a lock screen**, and an app launched behind one is refused its foreground service by the platform. A test that needs a service says so and stops rather than failing later for a reason that reads as a product fault.
- **A mobile's data is not the harness's to destroy**, which is the next section.

What is legitimately not covered on a real device is a whole platform's mechanism, not a device: an iOS `BGProcessingTask` cannot be triggered from this harness at all, on a simulator or a mobile. Those tests skip on iOS. That is a different thing from a test that only works on an emulator, and there are none of those.

### The mobile tests wipe the app's data, and will not do it to a real mobile

Every mobile test starts by clearing the app's stored data, because a test that ran on state an earlier one left behind would pass or fail for reasons that have nothing to do with it. That wipe takes the storage sandbox with it: every database the app holds and everything imported into them.

On an emulator that costs nothing, since a pool emulator holds only what a test put there. On a real mobile it is somebody's photo library, and importing one takes the best part of an hour, so **the harness refuses to wipe a real device**. A run that needs the wipe and cannot have it fails and says so rather than testing against whatever was already there.

Set `PHOTOSPHERE_ALLOW_DEVICE_WIPE=1` to say the mobile's data is yours to destroy:

```bash
PHOTOSPHERE_ALLOW_DEVICE_WIPE=1 PHOTOSPHERE_ANDROID_DEVICES="<serial>" bun run test:ziggy:and
```

That is what the import performance test needs, since it measures an import starting from an empty database. Without the flag, a mobile test run against a real mobile stops at the first test that wants a clean app.

Anything reached by `adb connect` counts as a real device and is protected the same way. Only a local `emulator-<port>` target is wiped without asking.

`bun run android` never wipes anything: it installs over the top and leaves the app's data alone, so it is the way to put a new build on a mobile whose database you want to keep. The fixture variants (`android:50`, `android:1`, `android:0`) also copy that one fixture database onto the device over any earlier copy and register it in the app's `databases.toml`. Nothing else is touched.

Tests are dispatched in the order they are numbered, and nothing reorders or serialises them: there are no scheduling markers, so any test may run beside any other. The LAN-share tests are safe in company because discovery is disambiguated by the pairing code rather than by scheduling. See [apps/photosphere-smoke-tests/README.md](../../apps/photosphere-smoke-tests/README.md).

Every run ends with a timing block: where the wall clock went (build, install, loop, total), how many seconds of test work were done across how many workers, the packing efficiency (test work as a share of the emulators' available time, so a low number means they sat idle rather than that the tests are slow), and the ten slowest tests. That block is how to tell whether a change made the suite faster, and it is where to look for the test that is setting the length of a run.

With more than one worker, each test's output goes to `test-run.log` inside that test's own temporary directory (see [Every test gets its own directory](#every-test-gets-its-own-directory)) and only its status line is printed, since concurrent output would interleave. A single device keeps streaming to the terminal. The `FAIL` line and the run summary both print the full path.

Run every test across the monorepo via the shell script, which prints a summary of results. It does not run the tests in parallel, which makes it easier to see where a failure originates:

```bash
./run-tests.sh
```

Run performance benchmarks:

```bash
bun run perf
```

## The Zig port of psi

`bun run test:zig` runs the unit tests of the Zig CLI and of every Zig package, and `bun run test:cli:zig` runs the Zig counterparts of the TypeScript CLI smoke suites, one directory per test under `apps/cli-zig/smoke-tests-zig/`. The encrypted database, LAN share, parallel sync, parallel write lock and hash cache concurrency tests are part of `test:cli:zig`, and any one test runs on its own with `bun run test:cli:zig -- <number or name>`. [Zig test coverage](../zig-test-coverage.md) says how coverage is measured and where it stands.

The Zig CLI runs ImageMagick and FFmpeg from the libraries built into it and never starts an installed copy. The tests still need them installed: the smoke test scripts and some unit test helpers run installed `magick`, `ffmpeg` and `ffprobe` to make and check fixtures, so ImageMagick and FFmpeg must be on the PATH of any machine that runs the tests.

The format tests read images and videos made on the machine rather than committed, by `scripts/make-format-test-images.sh`. `zig build test` runs it first, and it keeps any files already there, so nothing has to be made by hand. It needs the installed ImageMagick and FFmpeg above.

## The Better Stack tokens

Telemetry sends the app's log lines and process metrics to Better Stack (see [Telemetry](../telemetry.md)), and the `72-telemetry` and `73-telemetry-metrics` smoke tests prove it by reading them back. These environment variables carry the tokens and the source's details, and none is in the code:

| Variable | What it is for |
|---|---|
| `BETTERSTACK_SOURCE_TOKEN` | The Better Stack source's ingestion token. `build.zig` reads it when the app is built and builds it in, so it must be set when the app is built. An app built without it sends no telemetry, and the unit tests need no token. |
| `BETTERSTACK_SOURCE_URL` | The Better Stack source's ingestion URL, such as `https://s<source id>.us-west-2a.betterstackdata.com`. `build.zig` builds it in the same way as the token, and an app built without it sends no telemetry. The unit tests need no URL. |
| `BETTERSTACK_SOURCE_ID` | The id of the Better Stack source, which scenarios 72 and 73 read the rows and points back from. Only those smoke tests need it, and they fail when it is not set. |
| `BETTERSTACK_TEAM_TOKEN` | The Better Stack query API token, which scenarios 72 and 73 use to read the rows and points back. Only those smoke tests need it, and they fail when it is not set. |

Set them all in your shell to run `bun run test:ziggy` or `bun run test:ziggy:and` with scenario 72.

### Keeping the tokens in `.env.local`

Keep them in `.env.local` at the repository root. The file is git-ignored, so it is never committed, and nothing else in the repository holds a token. It has one `NAME=value` line for each variable:

```shell
BETTERSTACK_SOURCE_TOKEN=<the ingestion token>
BETTERSTACK_SOURCE_URL=<the ingestion URL>
BETTERSTACK_SOURCE_ID=<the source id>
BETTERSTACK_TEAM_TOKEN=<the query token>
```

`bun run test:ziggy`, `bun run test:ziggy:and` and `bun run test:ziggy:ios` load it themselves, and so do `bun run tev` and the pre-commit hook, which run them. Unless every one of these variables is set in the shell already, the smoke runner reads `.env.local` from the repository root, or, in a worktree that has none of its own, from the main checkout's, so one file serves every worktree and a token is never copied into one.

Every build of the app reads `BETTERSTACK_SOURCE_TOKEN` and `BETTERSTACK_SOURCE_URL` from `.env.local` itself when they are not set: `build.zig` looks for the file in the repository root and then in each directory above it, nearest first, so a worktree under the main checkout finds the main checkout's. An app built without the token or the URL sends no telemetry. Make the file readable only by you (`chmod 600 .env.local`), and never paste a token anywhere else. In GitHub Actions they are the repository secrets of the same names, which every release and test workflow passes to its build and smoke test steps through `env:`. A pull request from a fork gets no secrets, so scenario 72 fails there.

## UI stories

The stories browser mounts every page, modal, dialog, and component in isolation with mock data, so each UI surface can be checked without seeding a real database. It is the main tool for reviewing how the UI looks, including how it fits on a small screen.

The story player cycles the live app through every story (in light and then dark), captures a screenshot of each, and fails if any story crashes while rendering:

```bash
bun run stories:ziggy      # Photosphere App on the host operating system
bun run stories:ziggy:and  # Photosphere App on the Android emulator or attached device
bun run stories:ziggy:ios  # Photosphere App on the iOS simulator
```

The web build has no scripted runner: start it with `bun run dev:ui`, open `http://localhost:5173/#/stories` (Vite's default port, which `apps/photosphere-frontend/vite.config.ts` leaves as it is), and click **▶ Play on automatic** to cycle the stories by hand.

Screenshots go to `stories-screenshots/<platform>/` (`ziggy`, `ziggy-android` and `ziggy-ios` for the Photosphere App), with an `index.html` showing each story's light and dark shots side by side. Add `-- --open` to open it when the run finishes.

Running the stories on the Photosphere App on Android or iOS (`stories:ziggy:and`, `stories:ziggy:ios`) renders every page at mobile resolution, which is the quickest way to catch a page that does not fit on mobile (content pushed off-screen, buttons out of reach, text clipped).

These runs are long, so `bun run test:everything` does not run them.

See [the stories README](../../packages/user-interface/src/stories/README.md) for the full reference: entry points on each platform, all runner options, how the cycle works, and how to add a new story.

## No test may touch the terminal

Every command a test runs must be given its non-interactive flag: `--yes` for `psi`, `-nostdin` for `ffmpeg`. A test has no user at a keyboard, and a command that reaches for the terminal anyway does not merely misbehave, it stops dead.

The reason is process groups. Each CLI smoke test runs under `timeout`, which puts the test in a process group of its own, and that group is not the terminal's foreground group. Reading the terminal from there, or switching it into raw mode, makes the kernel stop the process, and nothing ever resumes it. The test then sits there producing no output until the suite's 300 second timeout kills it.

This only happens when a terminal is attached, so the git hook, CI and any piped run never see it and the same tests pass there. That asymmetry is what made it look like flakiness: four tests (`74-s3-failures` and `77-s3-large-file` calling `ffmpeg`, `78-dbs-share-cancel` and `79-secrets-share-cancel` running a spinning `psi dbs send`) timed out together on an interactive run and passed on every unattended one.

On the `psi` side `--yes` now carries this meaning. `spinner(interactive)` in `apps/cli-zig/src/lib/spinner.zig` hands back the animated spinner when someone is watching and plain log lines when nobody is, so a non-interactive run says the same things without the terminal ever being taken hold of. A command run without `--yes` behaves exactly as it always did.

## A command's output has to be complete when something captures it

A `psi` command that prints more than about 8 KB into a pipe used to lose everything past it, silently, with a zero exit code. It only happened once the command had opened a database, and only when the far end of the pipe was slow to read, which is what a script capturing output gives a command and never what a terminal gives it. So it showed up as a smoke test that failed only in company: `73-s3-pagination` read a count out of a summary line that had gone missing and reported that the app had enumerated 0 objects, which sent three separate investigations at S3 for a fault that was in the printing.

The cause is `process.stdout` after this process has a Worker, and the CLI creates a pool of them as soon as it opens a database. From that point anything written beyond what the far end accepts immediately is discarded as it is written, not queued: measured on the pinned Bun, `psi find-orphans` printing 3,000 orphans delivered 8,127 bytes of 220,890 and no summary. Waiting does not recover it, and neither does ending the stream or letting the process end on its own; all three deliver exactly the same 8,127 bytes. `console.log` and `fs.writeSync(1, ...)` lose it alike.

So the CLI writes its own bytes and waits for them, which is what a blocking write to a terminal does anyway. `fs.writeSync` on a non-blocking descriptor raises EAGAIN when the far end is full instead of waiting, and can write fewer bytes than it was given; both are the caller's to deal with, and neither is dealt with by anything that writes a whole line and moves on. An earlier version of this opened `/dev/stdout` for a file description of its own instead, which worked on Linux and did nothing on macOS, where `/dev/fd/1` is a dup that shares the flags rather than a fresh description. `89-piped-output` is the test that holds this: it prints into a reader that sleeps before taking a byte, so it reproduces the loss on an idle machine rather than waiting for a busy one, and asserts that every line and the summary after them arrived. It caught the macOS half, on macOS, which is the only place it could be caught.

The other half is that a test must not read a truncated capture as a real answer. `parse_numeric` in `apps/cli-zig/smoke-tests-zig/lib/common.sh` used to answer 0 for a pattern that was not in the output, which is how a missing summary line became a count of zero. It now answers with nothing and says why, unless the caller passed a default explicitly. A test reading a value out of captured output must fail when the value is absent.

## Every test gets its own directory

Every test, not every suite, owns a uniquely named directory for its fixtures, logs and scratch space, and gets one without asking. Tests used to share directories and interfere with each other: one suite deleted `/tmp/photosphere` while another was writing its log header there, and two concurrent mobile runs wiped each other's live bridge logs out of `tests/<name>/tmp`.

Directories live under `/tmp/photosphere-tests/` (or `$TMPDIR` where that is set), named `<test-name>-<random>`, so a stray directory always names the test that made it. That root is deliberately not the CLI's own `/tmp/photosphere`, so no test can reach into what a real `psi` run is using.

A test never asks for its directory. The runner allocates one and exports two variables pointing at it, so the test, the app it launches and every `psi` process it starts all write inside it. In a mobile or desktop test the path is in `TMP_DIR`, set by `lib/common.sh`; do not set it yourself. A test run straight from the command line, outside its runner, allocates its own the same way.

- `TEST_TMP_DIR` is the test harness's own variable, naming the directory this test keeps its fixtures, vault, config and scratch space in. The shell suites read it; nothing in the application does.
- `PHOTOSPHERE_TMP_DIR` is an application setting, not a test one: it tells Photosphere where to put its temporary files, and any user can set it (it is listed on the wiki's Environment Variables page alongside `PHOTOSPHERE_LOG_DIR` and the rest). The runner points it at the test's directory so the app's own scratch files land there too. Without it every `psi` process on the machine shares one location, which is how `psi hash-cache clear` once deleted a directory out from under a suite running alongside (it cleared the whole of `/tmp/photosphere` back when one hash cache served the machine; it now clears one database's cache directory).

The allocator is `photosphere_test_temp_dir` in `scripts/lib/test-lib.sh`, shared by every suite: the CLI suite and the Photosphere App suite.

**Nothing removes these directories.** They accumulate, one per test per run. That is deliberate: keeping them is what made several intermittent failures diagnosable, and the deletion code that would clean them up is the same shape as the code that caused the `/tmp/photosphere` incident in the first place. `bun run find-flakey-tests` prints the count at the end of every session, so growth shows up on the session that caused it rather than weeks later as an unexplained slowdown. Remove them yourself when the count gets high.

## Every suite cleans up its processes, and proves it

A suite starts real processes: the Photosphere App under `xvfb-run` on Linux, an X server, a control bridge, a `psi` process per CLI test. Every one of those is stopped by the suite that started it, and every suite checks at the end that it left none of them running.

Stopping is by process group, not by walking the process tree. A tree walk asks the kernel who a process's children are, so it only works while the parent is alive: the moment the parent dies its children are reparented to init and the walk finds nothing, which is exactly the state a leak leaves behind. A process group survives reparenting, so `kill -- -<pgid>` still reaches every member. `scripts/lib/process-control.sh` is the one implementation of this, shared by the desktop suite, the mobile suite, both CLI suites and the story player.

The group is made with bash job control, not with `setsid`. Monitor mode is turned on for the launch alone and put back as it was found, and while it is on the shell puts each background job in a new process group whose pgid is the job's own pid. That works on Linux and macOS alike, where `setsid` is util-linux and does not exist at all. There is no branch on the host anywhere in the library, so there is no platform that silently gets a reduced version of the cleanup.

That job control really does this is checked at runtime rather than trusted, once per shell, by `process_control_verify_job_control`. It starts a real background job and asks the kernel which group the job landed in. If the answer is not a group of the job's own, launching refuses outright and says so, instead of handing back a process group id that was never confirmed. The distinction matters more than it looks: a missed process group leaks, but a wrong one names some other process's group, and the cleanup then kills whatever is inside it.

The leak check runs at the end of `apps/photosphere-smoke-tests/run.sh`. Each app a test launches records its process group in the file named by `PHOTOSPHERE_LAUNCHED_GROUPS`, which the runner exports before it starts anything; at the end the runner reports whatever is still alive in those groups and fails the run. **A leak check failure on a run whose tests all passed is a real failure, not noise.** It means the suite left something on the machine, and enough of those is what took the machine into an out-of-memory kill that took the Android emulator pool with it. Fix the cleanup that missed; do not delete the check.

It is scoped to the groups the suite itself created, and that precision is load-bearing rather than tidiness. `bun run test:everything` runs several suites at once in one checkout, so anything looser (matching this checkout's path, say) makes every suite report the others' live processes as its own leak. Naming the groups also reaches processes that match no pattern at all: the `Xvfb` server is in the group but mentions this checkout nowhere.

The CLI suite has no leak check. Nothing in it launches through `launch_in_process_group` (a test starts `psi` directly inside its batch subshell), so there is no group to scope to, and a check there could never fire. What keeps that suite from leaking is that its interrupt and exit traps kill each batch subshell's whole process tree rather than just the subshell.

There is one case the cleanup cannot cover, and nothing else covers it either. A SIGKILL runs no handler, so when `systemd-oomd` decides the machine is out of memory, or a runner is hard-killed, whatever was running is left behind however careful the suite was. The leak check will report those processes on the next run that notices them, but stopping them is a manual job: find them with `ps -A -o pid,ppid,args | grep <path to this checkout>` and kill what is orphaned (`-A` rather than `-e`, because macOS reads `-e` as "show the environment too").

## Manual testing

The manual end-to-end tests live under [e2e/](e2e/). Each test is a short markdown script with prerequisites, numbered steps, and expected results. They are split into:

- [e2e/cli/](e2e/cli/) - Tests for the `psi` CLI.
- [e2e/desktop/](e2e/desktop/) - Tests for the Photosphere desktop app.

Work through [e2e/CHECKLIST.md](e2e/CHECKLIST.md), which lists every test and tracks pass/fail status for the upcoming version.

### Running a manual test

- CLI tests: each test builds the CLI with `zig build` and puts `zig-out/bin` on the `PATH`, then runs `psi <command>`.
- Desktop tests: start the app from source with `bun run dev` (run from the repo root), then follow the on-screen steps. Some desktop tests also run CLI commands to set up or verify state.

### Use an isolated config and vault

By default the app reads and writes your real config at `~/.config/photosphere`, your system keychain, and any databases you normally use. To test against a throwaway environment that leaves your real setup untouched, set these environment variables before launching:

| Variable | Controls | Default |
|---|---|---|
| `PHOTOSPHERE_CONFIG_DIR` | Config dir (`config.toml`, `databases.toml`) | `~/.config/photosphere` |
| `PHOTOSPHERE_STATE_DIR` | State dir (`state.json`) | `~/.local/state/photosphere` |
| `PHOTOSPHERE_VAULT_DIR` | Secrets storage (plaintext mode only) | `~/.config/photosphere/vault` |
| `PHOTOSPHERE_VAULT_TYPE` | Vault backend: `plaintext` or `keychain` | `keychain` |
| `PHOTOSPHERE_LOG_DIR` | Log output | system temp |

Set `PHOTOSPHERE_VAULT_TYPE=plaintext` so secrets go to a directory instead of your system keychain.

Launch the desktop app with an isolated environment (run from the repo root):

```bash
TEST_DIR="/tmp/photosphere-isolated-$$"
mkdir -p "$TEST_DIR"/{config,vault,logs}

PHOTOSPHERE_CONFIG_DIR="$TEST_DIR/config" \
PHOTOSPHERE_STATE_DIR="$TEST_DIR/state" \
PHOTOSPHERE_VAULT_DIR="$TEST_DIR/vault" \
PHOTOSPHERE_VAULT_TYPE=plaintext \
PHOTOSPHERE_LOG_DIR="$TEST_DIR/logs" \
bun run dev
```

The same variables work for CLI tests. Set them in the shell before running `psi <command>` so the CLI and desktop app share the same isolated config and vault. If you are in a fresh shell (or did not run the desktop block above), set `TEST_DIR` first to the same path:

```bash
TEST_DIR="/tmp/photosphere-isolated-$$"
mkdir -p "$TEST_DIR"/{config,state,vault,logs}

export PHOTOSPHERE_CONFIG_DIR="$TEST_DIR/config"
export PHOTOSPHERE_STATE_DIR="$TEST_DIR/state"
export PHOTOSPHERE_VAULT_DIR="$TEST_DIR/vault"
export PHOTOSPHERE_VAULT_TYPE=plaintext
```

With an isolated config dir you start with no databases registered, so create or open one from the UI (or pre-create one with the CLI) as the test directs.

## How a mobile smoke test sets up its state

Set state up from outside the app, before it launches. Do not add a command, an event or a seeding function to the app so a test can reach in and set state up: that is scaffolding shipped to users which serves none of them, and adding it needs the human's approval first (see the rule in `CLAUDE.md`).

The two helpers to reach for, both defined per platform in `apps/photosphere-smoke-tests/lib/android.sh` and `apps/photosphere-smoke-tests/lib/ios.sh`:

- `"${PLATFORM}_reset_app_state"` - wipes everything the app has stored on the device: its storage sandbox, the WebView's localStorage and the keychain. Call it before `start_app`, so the app starts from a known state and nothing can write state back underneath it. On Android this is `pm clear`; on iOS it empties the app's data container and resets the simulator keychain.
- `"${PLATFORM}_seed_databases_config" '<databases json>' '<recent names json>' '<last database path>'` - writes the app's `databases.toml` into its settings directory with the configured databases, and the `databases` section of its `state.json` with the recents and the database to reopen on launch. The third argument is optional; omitting it leaves `last_opened_path` out of `state.json`, so the app starts on the welcome screen. Both files are rendered on the host with `jq`, from outside the app and before it starts.

Alongside those, `"${PLATFORM}_seed_database"` copies a database fixture into the sandbox and `"${PLATFORM}_reset_path"` removes a path under it.

The one exception is the news feed. `POST /seed-news` still goes through the app, because the news items live in WebView localStorage and no host-side tool can write that. The other commands that stay in the app (`pick-files`, `stage-export`, `stage-pick-folder`) stand in for native interactions a test cannot drive, not for state it could write itself.

## Structure

- [e2e/](e2e/) - End-to-end manual test scripts covering full user workflows
- [stories README](../../packages/user-interface/src/stories/README.md) - The stories browser and the cross-platform story player
- `apps/photosphere-smoke-tests/<n>-<name>/` - Photosphere App smoke tests (`bun run test:ziggy` / `bun run test:ziggy:and` / `bun run test:ziggy:ios`), platform-neutral and numbered. See [its README](../../apps/photosphere-smoke-tests/README.md)
