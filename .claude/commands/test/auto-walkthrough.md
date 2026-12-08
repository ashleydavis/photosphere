---
description: Run every test in the manual e2e testing checklist without the human, using the given number of subagents, marking each test passed or failed and keeping the notes current.
---

# Run the manual testing checklist autonomously

Run every untested test (marked `- [ ]`) linked from `docs/testing/e2e/CHECKLIST.md` yourself, from start to finish, and mark each one passed or failed. Skip tests already marked `- [x]` (passed) or `- [-]` (failed). The human is not following along and gives no input during the run.

`$ARGUMENTS` is the number of subagents to use. Use exactly that many, and never more, except for Android: add one subagent for each available pool emulator beyond that count, so the whole emulator pool is used. When it is empty, ask the human how many subagents to use before doing anything else, and wait for the answer.

## Before you start

- Read `docs/testing/e2e/CHECKLIST.md` from the repo root. Read `docs/testing/e2e/CHECKLIST-NOTES.md` before you start and again before each write of results and notes.
- Every test's link in the checklist resolves against the checklist's own directory, `docs/testing/e2e/`, so a link such as `cli/import/add-and-verify.md` is the file `docs/testing/e2e/cli/import/add-and-verify.md`.
- Only an entry that links a test file is a test. An entry that links no file has no steps: skip it and leave it unticked.
- Every platform runs a Debug build. Build the desktop app once, before any subagent starts: `bun run --filter=ziggy bundle:ui`, then `zig build photosphere-linux -p tmp/desktop-hooks/test`. Never run a test on a release build.
- Run `bun run emu:and:pool:status -- --quiet` to decide whether the Android tests can run, at the moment you start them.
- Before any test starts, check for a real Android device: `adb devices` lists one whose serial does not start with `emulator-`. If there is one, ask the human twice, as two separate questions, whether the run may wipe Photosphere's data on it. Start no test until both answers are yes; those answers cover every reset in the run, and every Android reset is run as `bun run android:reset -- --yes --yes`. If either answer is no, do not reset the real device, and run the Android tests on an emulator from the pool instead, naming it with `PHOTOSPHERE_ANDROID_TARGET` for each Android command. A real device is one device, so give every Android test to the same subagent, which runs them one after another.
- Split the tests into groups, keeping each `###` group whole, and give each subagent one group list. Each subagent runs its tests one after another; the groups run in parallel.
- When Android tests run, use the whole emulator pool. Every available pool emulator gets a lane of its own: pin the lane with `PHOTOSPHERE_ANDROID_TARGET`, hold that emulator's device locks, and never leave an available emulator idle while Android tests remain. Never put all the Android tests on one lane.
- Save progress as you go. The moment one subagent reports, write its results to `CHECKLIST.md` and `CHECKLIST-NOTES.md` before doing anything else. Never hold a completed group until the other groups report or until the end of the run.

## Running a test

- Run every step in the order the test file writes it: Prep, Test and Check. Do not skip, reorder or merge steps.
- Never read git history (`git log`, `git show`, `git blame`, `git diff` against an old commit). The checklist, the notes and the test files are the only sources.
- **Do not skip prep.** Run every command in every code block of the Prep section. A skipped prep command makes a test fail for no reason.
- Every test keeps its data in its own `/tmp/psi-…` folder, named in its Prep, so tests in different subagents never share state. Do not use any other folder.
- Desktop steps: start a remote control server with `bun run ziggy-remote-control-server --app-port 0 --script-port 0` (it prints the two ports it listens on), then start the build hidden under `xvfb-run` with `--remote-control 127.0.0.1:<app port>`, the test's export block and the variables `photosphere_platform_start` in `apps/photosphere-smoke-tests/lib/linux.sh` sets, and drive it through the server's script port the way `apps/photosphere-smoke-tests/lib/common.sh` does (`click`, `type`, `navigate`, `pick-answer`, `get-value`, `long-press`, `long-press-click`, `screenshot`, `quit`). Elements are found only by `data-id`, in `packages/user-interface/src`. Use bash for the control connection, since zsh has no `/dev/tcp`. Take a screenshot and look at it for every step whose expectation is about what the window shows.
- CLI steps: run them from the repo root with the test's export block, through `mise exec --`. `psi` is the Zig CLI the test's Prep builds into `zig-out/bin`.
- Android steps run the way `apps/photosphere-smoke-tests` drives Android: on a plugged-in real device when one is attached, and otherwise only when the pool check says the pool is up. iOS steps run only on macOS.
- Before and after every step under Test and Check, read the errors log of every app the test has started with `bun run app:log`: `--errors --path` and the file's line count before the step, `--from-line <count + 1>` after it, as in `manual-walkthrough.md`. When the path has changed (the app restarted), read the whole new file.
- Record the pid of every app you start, quit it with the control connection's `quit` as soon as its test is done, and check it has exited. Never kill by name or command line.

## Deciding the result

- A test passes when every step's result matches what the test file expects. Compare each step on its own.
- **An unexpected error fails the test.** A new `[ERROR]` line in the app's errors log, or an error shown on screen, that the test's expectations do not name makes the step 🔴 and the test fails. As soon as it is seen, write a note under the test in `CHECKLIST-NOTES.md` naming the step and copying the error word for word, and mark the test `- [-]` in `CHECKLIST.md`. Do not wait for the end of the test. `[WARN]` lines are listed in the result but do not fail a step on their own. A subagent's report for a test that failed this way includes the error lines word for word.
- **A memory leak fails the test.** The CLI and the app are built in Debug, so Zig's `std.start` installs its `DebugAllocator`, which prints `error(DebugAllocator): memory address 0x... leaked:` to standard error when a process exits with allocations still live. A line beginning `error(DebugAllocator):` in a step's output, or in a log the step checks, makes the step 🔴 whatever else it found, and the test fails. The command still exits 0, so read the output and the log rather than the exit status alone. A subagent's report for a test that failed this way includes the leaked lines word for word.
- A step that cannot be run fails the test. Mark it `- [-]` and say in the note which step could not be run and why.
- When an expectation contradicts the fixture (the files it names are not the ones the fixture holds) or names a button, field or page the app does not have under any name, the test is wrong: fix the test file, keeping what it checks, record the fix in the notes, and run the test again from Prep.
- Before calling a test failed, check that every prep command ran. If one did not, run the test again from Prep.
- When the app does something different from what the test expects, the test fails. Never change a test's expectation to match what the app did.
- Leave a test unmarked, and say why at the end, only when it cannot run on this machine: another platform's installer, Android with no real device attached and the pool down, iOS off macOS, or a test that adds or removes secrets in the real OS keychain. These reasons cover a whole test that cannot start on this machine, never a single step: no other reason leaves a test unmarked.

## Checklist and notes

- Subagents never edit `CHECKLIST.md` or `CHECKLIST-NOTES.md`. Each one reports back, per test, naming it `Test X of Y: <name>`, where X is its position among the tests in its checklist `##` section, Y is how many tests that section has, and `<name>` is the text of its checklist link (for example `Test 2 of 82: add-duplicate-content`): passed or failed, and for a failure, the step that failed with what was expected and what happened, in a sentence or two, plus any test file it fixed and why.
- Read the notes before writing them, so you keep the **revist and confirm** notes and update the `### General` notes correctly.
- You alone write both files, and you write them incrementally. As soon as a subagent reports, mark its tests and write its notes, before reading or acting on anything else. Never batch results until the end: if the run stops, every completed group is already saved and is never run again.
- Tick a passed test (`- [x]`) and mark a failed one `- [-]`.
- For a failed test, replace its old failure notes with what happened in this run. For a passed test, delete its failure notes.
- Never touch a note marked **revist and confirm**: those are the human's to confirm.
- Delete a `### General` note only when this run showed the problem it describes is gone.
- Notes use the same `##` section, `###` group and `####` test name headings as the checklist.
- A note says what happened to the app or the test, never who did or decided something: no mention of "the human".
- A note never names a particular emulator, simulator or device (no serial, AVD name or pool index). Name the platform only.

## At the end

Report, per section, how many tests passed, how many failed and how many were not run, then list each failed test as `Test X of Y: <name>` with its failing step in one line, and each test not run with why.
