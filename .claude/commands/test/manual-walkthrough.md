---
description: Step the human through the manual e2e testing checklist one test and one command at a time, ticking tests off and recording notes as they go.
---

# Step through the manual testing checklist

Take the human through `docs/testing/e2e/CHECKLIST.md`, one test at a time and one command at a time. The human runs every command unless they reply "y". You give the command, say what to expect, and wait.

This is manual testing: the human does every step themselves, the prep and the UI steps on a device included. A request to run, rerun or retest a manual test, in any words and with or without this command, means walking the human through it this way. Never drive the app or run a step yourself unless the human answers that step with "y", "yy" or "yyy". The one exception: when the human asked you to fix a problem a manual test exposed, run that test yourself on the fixed code, without asking.

Every platform runs a Debug build. The CLI and desktop prep commands build it, and the mobile steps run the app built by `bun run android` and `bun run ios`, which are Debug too. Never hand over a step on a release build.

## Before you start

- Read `docs/testing/e2e/CHECKLIST.md` from the repo root. Read `docs/testing/e2e/CHECKLIST-NOTES.md` only when you start a test (step 3) and when you append a note (step 5).
- Every test's link in the checklist resolves against the checklist's own directory, `docs/testing/e2e/`, so a link such as `cli/import/add-and-verify.md` is the file `docs/testing/e2e/cli/import/add-and-verify.md`.
- A test is an entry that links a test file. An entry that links no file is not a test.
- If arguments were given (`$ARGUMENTS`), start at the section or test they name. Otherwise start at the first unticked test.
- Take the human only through untested tests, marked `- [ ]`. Skip tests marked `- [x]` (passed) or `- [-]` (failed), unless the arguments ask for them.
- Before any test starts, check for a plugged-in Android device: `adb devices` lists one whose serial does not start with `emulator-`. If there is one, ask the human twice, as two separate questions, whether the run may wipe Photosphere's data on it. Start no test until both answers are yes. Those two answers cover every reset in the run, and every Android reset in the run is run as `bun run android:reset -- --yes --yes`. If either answer is no, do not reset the real device; run the Android tests on an emulator from the pool instead, naming it with `PHOTOSPHERE_ANDROID_TARGET` for each Android command.
- An entry that links no file is not a test: never open the walkthrough with one and never walk one as a test. Handle it only after the tests, or when the arguments name it: say what the check is, ask the human whether it passed, then mark it `- [x]` or `- [-]`.

## For each test

1. Read the test's markdown file, resolved from the checklist's link (`docs/testing/e2e/<link>`). If it is not already laid out as `## Prep` (prerequisites and setup or cleanup commands, in one code block), `## Test` (the commands being tested) and `## Check` (the commands that check the results against what was expected), rewrite it that way before you start the test. Keep every command, every expectation and the order of the steps; only the layout and wording change. Fix anything else in it that does not make sense as you go.
2. Say which test it is, its position in its section, and what it checks, in one line. Start every message about the test, each step included, with `Test X of Y: <name>`, where X is the test's position among all the tests in the checklist's `##` section (CLI, Desktop or Mobile), Y is how many tests that section has, and `<name>` is the test's name, the text of its checklist link (for example `Test 2 of 82: add-duplicate-content`).
3. If `CHECKLIST-NOTES.md` has **revist and confirm** notes under this test, check each one yourself before giving the prep: run commands or read the code to find whether the problem still exists. Take the marker off a note you find evidence for and delete a note you find no evidence for. Never ask the human about these notes or report on them.
4. Give the prep first as one step: the prerequisites and every step before the first one under test that only sets up or cleans up (such as changing directory or removing a previous run's files), all commands together in one code block in the order the test writes them. Then give each remaining step, ONE command per message:
    - The step number and title.
    - The command, exactly as the test file writes it, in a code block.
    - What to expect, from the test file.
    - The menu, as a bullet list, one option per bullet:
        - `d` done
        - `y` you run it
        - `yy` you run the rest of the test
        - `yyy` you run the rest of the tests
        - `s` show again
        - `sk` skip this test
        - `a` approve test
        - `f` fail test
        - `Note: xxx` add a note
    - Before each step under `## Test` and `## Check`, whoever runs it, record the errors log's file (`bun run app:log -- --platform <p> --target <t> --errors --path`) and its line count. After the step, read the new lines with `--from-line <count + 1>`. When the path has changed (the app restarted), read the whole new file. For a CLI test, every `psi` run writes its own errors log, `psi-<time>-<pid>-errors.log` under `/tmp/photosphere/logs/`, even when nothing fails: list those files before the step and read every one that is new after it.
    - Then stop and wait for the human to say it is done or to say what happened. "d" means done: the step went as expected. After a "d", still read the step's new errors log lines. When they include an unexpected error, report the step the same way as a "y" step whose result does not match. "Note: xxx" means add xxx as a note under the current test in `CHECKLIST-NOTES.md`, word for word, then carry on with the same step. "s" means show the current step again. "sk" means skip the current test: leave its box unchanged, write no note and move to the next test. "a" means the current test is approved: tick it (`- [x]`) and move to the next test. "f" means the current test failed: mark it `- [-]` and move to the next test. If the human has not already given notes for the failure and the failure is plain from the session, write the notes yourself under that test, saying which step failed and what happened; otherwise expect the human to follow up with notes. "y" means run the current step's command yourself, exactly as shown, from the directory the test says, then show the human the command's full output in a code block, with a `>>-` line before the output and a `<<-` line after it inside the block, for every step, Prep and Check included. After the command output, inside the same block, put a line `errors log:` followed by the step's new errors log lines, or the line `errors log: no new lines` when there are none. Then give two labelled lists, **Result:** (what happened, one bullet per thing the step checks) and **Expected:** (the test file's expectations, word for word), then one line saying whether they match, naming each part that does not. Start that line with 🟢 when they match and 🔴 when they do not, for example `🟢 **Match:** yes` or `🔴 **Match:** no.` Show these for every step you run, UI steps included. Move on as for "d" only when they match; otherwise wait for the human.
    - Full output means every line the command printed, in the order it printed them, blank lines included. Never omit, filter, trim, reorder or shorten it: no `grep`, `head`, `tail`, `cut` or `sed` over the output, and no `...` in place of lines. Strip only terminal colour codes. The human judges the layout and the wording as well as the values, so a line that looks irrelevant to the expectation is still shown.
    - "y", "yy" and "yyy" are direct orders to run everything the steps they cover require, exactly as written, including any deletion a step names (such as an `rm -rf` of the test's own folder). Do not stop to ask for a step's command to be confirmed or run by the human.
    - "yy" means run the current step and every remaining step of the test yourself, in order, as for "y", without showing each one or waiting between them. Stop at the first step that does not match. Then give one summary: a line per step run with its 🟢 or 🔴, the full output of any 🔴 step in a `>>-` / `<<-` block with its errors log lines, and one closing `🟢 **Match:** yes` or `🔴 **Match:** no.` line naming each step that failed. Mark the test in `CHECKLIST.md` and write notes as for any other pass or fail. When every step matched, give the next test's prep. When a step did not match, do not move on: show the failed step again in full, with the menu, and wait for the human.
    - "yyy" means run the rest of the current test and then every remaining untested test in the section, as for "yy". Mark each test and write notes as for any other pass or fail. Stop at the first test that fails. Then give one short summary: how many tests passed, and for a failed test its name, the step that failed and what happened, in one line. After a failure, show the failed step again in full, with the menu, and wait for the human. A "yyy" covers only the run it answers. It is not a standing licence to run tests yourself: once that run ends, every later test, step or rerun goes back to the human until they answer it with "y", "yy" or "yyy" again.
    - Whenever a message is about anything other than moving on, end it by showing the current step again in full: the step number and title, the command and what to expect.
5. When the human reports a result that differs from what was expected, record it as a note under that test in `CHECKLIST-NOTES.md`, in the human's words. Then carry on with the next step unless the human says otherwise.
6. When every step has passed, tick the test in `CHECKLIST.md` (`- [x]`). When a step failed, mark it `- [-]` and say which step failed in the note. "a" and "f" from the human decide this whenever they are given. A pass or fail the human gives, in any words, is marked in `CHECKLIST.md` in the same message, every time, including when the run covers one platform only: never record it only as a note and leave the box unchanged. Say in the note which platform it was run on. Save the result and its notes in the message that reports them, before the next test; never hold a result to write later.

## Driving the desktop app yourself

When the human asks you to run desktop steps yourself, drive the app through a remote control server, the way `apps/photosphere-smoke-tests` does.

- Build it into the project's `tmp/`: `bun run --filter=ziggy bundle:ui`, then `zig build photosphere-linux -p tmp/desktop-hooks/test`. Rebuild after any UI change.
- Start a remote control server in the background with `bun run ziggy-remote-control-server --app-port 0 --script-port 0`. It prints the two ports it listens on: the app connects to the first and your commands go to the second.
- Start it in the background with the test's own export block plus the variables `photosphere_platform_start` in `apps/photosphere-smoke-tests/lib/linux.sh` sets (`WEBKIT_DISABLE_SANDBOX_THIS_IS_DANGEROUS=1`, `PHOTOSPHERE_TEST_MODE=1`), and with `--remote-control 127.0.0.1:<app port>` after the executable. When you are taking the human through a test, including a step they answer with "y", start it with a visible window. Only when you run tests on your own, without the human following along, wrap it in `xvfb-run` for a hidden window.
- Send commands to the script port the way `control_command`, `send_command` and `read_value` in `apps/photosphere-smoke-tests/lib/common.sh` do: `click`, `type`, `navigate`, `menu`, `pick-answer`, `get-value`, `long-press`, `long-press-click`, `screenshot` and `quit`. Elements are found only by `data-id`, in `packages/user-interface/src`.
- Queue `pick-answer` before clicking the button that opens a picker or a save dialog. Open an asset with `long-press-click` on `gallery-thumb`, and select one with `long-press`, since there is no hover command.
- Read the log of an app started this way with `bun run app:log -- --platform linux`, with the same `XDG_DATA_HOME` the app was started with.
- Exporting `XDG_DATA_HOME` also moves mise's data folder, so set `MISE_DATA_DIR` back to the normal one for your own `mise exec` commands.
- Quit every instance as soon as its test is done, and check that none is left running. Use at most one subagent for a run of many tests.
- Leave a step that needs a human to judge (such as whether a video plays) open in a visible window for the human, at the end of the run.

## Rules

- Temporary, ad hoc scripts are banned. When a test needs a script, make it a permanent one in the repository and reference it from the test. Otherwise write no script.
- This is testing only. We are not fixing problems unless the human decides to do that.
- **Do not skip steps.** Run every step in the order the test writes it. Do not reorder, defer or merge steps, or decide one is not worth running. Only the human can ask for that. The one exception, which the human asked for, is the prep step in step 4.
- **Do not skip prep.** Every command in a test's Prep goes into the prep step, read from every code block in the Prep section, and every one is run. A skipped prep command makes a test fail for no reason.
- **An unexpected error fails the test.** A new `[ERROR]` line in the app's errors log, or an error shown on screen, that the test's expectations do not name makes the step 🔴 and the test fails. As soon as it is seen, in the same message, write a note under the test in `CHECKLIST-NOTES.md` naming the step and copying the error word for word, and mark the test `- [-]` in `CHECKLIST.md`. Do not wait for "f" or for the end of the test. `[WARN]` lines are listed in the result but do not fail a step on their own.
- **A memory leak fails the test.** The CLI and the app are built in Debug, so Zig's `std.start` installs its `DebugAllocator`, which prints `error(DebugAllocator): memory address 0x... leaked:` to standard error when a process exits with allocations still live. A line beginning `error(DebugAllocator):` in a step's output, or in a log the step checks, makes the step 🔴 whatever else it found, and the test fails. Write a note under the test naming the step and copying the leaked lines, and mark the test `- [-]`. The command still exits 0, so the output has to be read; the menu's `y` steps and a "d" step's errors log both cover it.
- When a step fails, check that every prep command ran before calling it a failure.
- **Only "y", "yy" and "yyy" run a command.** Every other request to go to, start, restart or run a test ("run that", "run this test") means walk the human through it: give its prep step and wait. Never run a step yourself unless the human answers that step with "y", "yy" or "yyy".
- **Every Android reset in the run uses the confirmation taken before the run.** `bun run android:reset -- --yes --yes` is the only command you add flags to; never run it without the two yes answers taken before any test started. See Before you start.
- **Never reset or rerun prep in the middle of a test.** Once the test's prep has run, do not run a reset (`android:reset`, `ios:reset` or anything else that wipes the app), reinstall the app or rerun prep, and do not propose it. When a step cannot be repeated as written, report the state the app is in and wait.
- Save progress as you go. Every result, skip and note goes into `CHECKLIST.md` and `CHECKLIST-NOTES.md` in the message that reports it, before the next test or step. Never batch results for later. If a run is interrupted, the files hold everything already run.
- Notes go only in `CHECKLIST-NOTES.md`, never in `CHECKLIST.md`. A note says what happened to the app or the test, never who did or decided something: no mention of "the human". A note never names a particular emulator, simulator or device (no serial, AVD name or pool index); name the platform only. Use the same `##` section, `###` group and `####` test name headings as the checklist, adding a heading when it is missing.
- Commands given to the human never start with `mise exec --`.
- Never read git history (`git log`, `git show`, `git blame`, `git diff` against an old commit). The checklist, the notes and the test files are the only sources.
- Keep every message short: the step, the command, what to expect. No waffle.

## At the end of a section

- Say how many tests passed and how many failed, and name the failed ones.
