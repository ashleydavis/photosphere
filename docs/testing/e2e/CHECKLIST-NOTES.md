# E2E Test Checklist Notes

Notes from manual test runs of [CHECKLIST.md](CHECKLIST.md). Headings and test names match the checklist.

Upcoming version: 0.0.9

## CLI

### General

- Most CLI tests kept their data in the one shared folder `/tmp/psi-test`, so two tests running at once deleted each other's databases. Every CLI test now uses its own folder, `/tmp/psi-cli-<group>-<test>`.
- `psi add` always reports `Total size: 0 Bytes`, and `psi list` shows `Size: Unknown` for every asset.
- `psi list` on an S3 database filled by syncing from the Android app shows each mobile photo's `Path` as the app's temporary copy, `/data/user/0/au.com.codecapers.photosphere.ziggy/cache/.media-tmp`, rather than where the photo was on the mobile.

### Inspect

#### list-paging

- Passed. The test file's Check step 2 counted UUID lines with `grep '^[0-9a-f-]{36} '`, but `psi list` colour-wraps each UUID in ANSI escapes, so the count was always 0. The test file now strips the escapes with `sed 's/\x1b\[[0-9;]*m//g'` before the greps, keeping the same checks. The counts came out as 50 with no duplicates.

### Move

#### move-file-between-databases

- Passed under the known-issue rule. Step 1 printed `error: unknown command 'move'` and `(Did you mean remove?)` and exited 1; steps 2 and 3 showed the same known issue (the source still lists `test.jpg`, the destination is empty). The `psi move` command does not exist.

### Replication

#### replicate-partial-copy

- Passed under the known-issue rule. Step 1 reported `Total files copied: 0` and `Total records copied: 0` with `✅ Replication completed successfully`; that is intended, because a partial replica fetches its files lazily. Step 2 printed `No files found in the database.` where `test.jpg` was expected, the documented `psi list` problem on partial replicas, which reads only the local disk. Steps 3 and 4 passed: `psi verify` on the replica passed with `Files imported: 1` and 0 failures, and `psi origin` printed the source path.

#### replicate-unrelated-fails

- Passed. It prints the documented stray `An unknown error occurred` line before the real error.

### Vault (keychain)

#### add-view-edit-delete

- Not run. Both keychain tests add and remove secrets with fixed names in the real OS keychain of the machine running them, so they were not run automatically.

### Origin

#### consolidate-unrelated-remote

- Passed. Step 2 printed `[WARN] Failed to acquire write lock after 3 attempts`, apparently from a lock left by the step 1 sync that fails as expected, but it still pushed the file and exited 0. That warning is the documented known issue.

## Onboarding

#### onboard-existing-remote

- Android and Linux: passed on the Android emulator pool and on the Linux desktop app, driven through the test-hooks build and its control connection. No errors log lines and no memory-leak reports.

#### onboard-new-remote

- Android and Linux: passed on the Android emulator pool and on the Linux desktop app, driven through the test-hooks build and its control connection. No errors log lines and no memory-leak reports.

## Desktop

All desktop results below come from a test-hooks build of the app driven through its control connection on Linux, one isolated instance per test.

### General

- The "Import complete" toast never closes on its own (`duration: 0` in `main.tsx`), and it sits on top of later toasts, even after switching databases.
- The navbar badge says "1 photos", and the import toast for a video says "View photo".
- The Actions column on Manage Databases runs off the right edge of a 1200px window: the last icon is cut off and the Edit button is out of view.
- The About page gives the MCP URL as the fixed `localhost:3475`, but in test mode the server picks a free port (51375 in this run).
- Exporting `XDG_DATA_HOME` as the desktop tests' Prep says also moves mise's data folder. In the CLI terminal `mise exec` then installs the whole toolchain again into the test's `data` folder (one such download timed out and failed the Prep `zig build`), and `mise exec -- bun` can fail with "bun couldn't exec". Anyone whose tools come from mise hits this.
- The control connection answers `{"ok":true}` to a click on a `data-id` that does not exist. Only app.log records "element not found".
- After importing a directory, the gallery repeats month headings out of order (August 2026, October 2026, August 2026, October 2026).
- The "Import complete" toast covers the Replicate dialog's Start replication button.
- In the video viewer, the Quick Info panel overlaps the video's controls.

### Import

#### import-directory

- Passed. Test step 2 showed the documented repeated month headings out of order. Only four thumbnails fitted the window and the control connection has no scroll command, but the navbar read 5 photos and the import result listed 5 added assets.

#### import-video

- Passed. The video appeared with its thumbnail; the viewer opened with a valid `src` and `autoPlay` and the UI stayed responsive while it played. The playing frames could not be seen in a screenshot: taking one while the video viewer is open makes the WebKit web process exit (`the web view could not make a snapshot`, then `UiDidNotAnswer`). No `[ERROR]` was logged.

### Replication

#### replicate-full-copy

- Passed. The progress indicator was not seen because the single asset replicated before a screenshot could be taken, which the documented note covers. The dialog showed its success message, the replica listed the same asset and `psi verify` passed, and `psi origin` showed the source path.

#### replicate-partial-copy

- Passed under the known-issue rule. Step 6: `psi list` on the replica printed `No files found in the database.` where `test.jpg` was expected, the documented `psi list` problem on partial replicas. Steps 1 to 5, 7 and 8 passed: `psi verify` on the replica passed with `Files imported: 1` and `psi origin` printed the source path. No new lines in the errors logs.

### Database

#### load-50-asset-fixture

- Passed. The bottom five thumbnails were below the fold and could not be scrolled to: the control connection has no scroll command, which is the documented limitation. The app logged `Load assets task completed: 50 assets loaded`, the visible thumbnails rendered with no broken placeholders, and an asset's detail view opened with its larger preview and metadata. No new lines in the errors log.

### Secrets

#### add-duplicate-name

- Passed under the known-issue rule. Step 1 added `dup-secret` as an api-key with the value `first-value-111`. Step 2: the duplicate was refused and the vault still held only the first value, but the Add Secret dialog stayed open with no error in it and no toast; the only record was the errors log, word for word: `[ERROR] [Frontend] Save error:` / `Error: A secret named 'dup-secret' already exists.` / `addSecret@ziggy-app://app/assets/index-BgEHmxom.js:62721:22`. That is the documented issue of an error shown only in the log. Step 3: the page showed `1 secret` and one `dup-secret` row, and the vault held one `dup-secret` with `first-value-111`.

#### view-secret

- Passed. "Add secret" with only a name filled in saves an `s3-credentials` secret with every field empty, and nothing checks for it, which is the documented known issue. View and **Reveal** worked.

### LAN Share

#### share-database

- Passed. Step 1 showed the documented warning toast "Database not found: /tmp/psi-desktop-share-database/sender/test-db" after adding `test-db` at its made-up path, and logged nothing to the errors log. The Add Database dialog closed. The receiver's revealed PEM matched the sender's, and the two vault entries hashed the same.

## Mobile

### General

Known issues. Each is noted under the tests it shows up in, and none of them fails a test:

- The Import page does not list imports made since the database was opened.
- The app shows the database id nowhere.
- **Find photos already in my database** shows no count.
- The app reloads the gallery from the top when it comes back from the background.
- An error or a result that is only logged and never shown on screen.

### Automatic import

#### auto-import-new-remote

- Android: passed on the emulator pool. Step 6 was skipped for the known Import page issue: it does not list imports made since the database was opened. Step 8's first receive attempt timed out because the 60-second pairing window closed while the code was still being typed; the CLI logged `No device found within 60 seconds` and the app `Receive gave up after 60191ms`, which is the timeout path the test file documents, and the retry with a fixed code succeeded. Every other step passed, with no errors log lines.


#### auto-import-existing-remote

- Android: passed on the emulator pool. Step 10 was skipped for the known Import page issue: it does not list imports made since the database was opened. Every other step passed, with no errors log lines.

#### auto-import-no-permission

- Android: passed on the emulator pool. Step 1's toggle staying on with no message is the known on-screen issue; underneath, the setting correctly became `enabled = false` and no database was created. Steps 2 and 3 passed: with the permission granted the database was created and the import started, and revoking the permission made Android end the app, after which it asked again and logged the automatic-import-switched-off message on **Don't allow**. No crash and no errors log lines.

#### auto-import-delete-after-backup

- Android: passed under the known-issue rule. Step 1 could not get past the documented "Find photos already in my database shows no count" issue: the button never changed to **Delete N photo(s) from this device**, so steps 2 to 5 could not be attempted. No new failure and no errors log lines.

### Import

#### import-photo-and-video

- Android: passed on the emulator pool. Step 4 was skipped for the known Import page issue. The photo and the video imported, the video opened without an emulator crash, and its picture changed between frames, so playback was confirmed. Importing the photo again reported it was already there and the gallery stayed at 2. No new errors log lines.

### Gallery

#### view-and-edit-asset

- Android: passed on the emulator pool. Step 2's missing file size and camera details are the documented known omissions. Step 5's swipe does not move between photos, which is documented; the on-screen arrows do and Quick Info follows. Zoom was not checked. The description edit survived closing and reopening the database. No errors log lines.

#### export-asset

- Android: passed on the emulator pool. The saved photo and video are byte for byte the stored originals, cancelling the save dialog left nothing behind, and the saved video played from the device (its frames differed). No errors log lines.

### Download

#### download-assets

- Android: passed on the emulator pool, with the documented known issue at step 4: there is no cancel control and no progress shown for a multi-download. A single photo was saved byte for byte and listed as `image/jpeg`; the multi-download saved every selected asset including the video byte for byte (`video/mp4`); a repeat download created `name (1)` copies without overwriting. No errors log lines.

### Database

#### create-and-open-database

- Android: passed on the emulator pool. A typed name and path created and opened `manual-test`, and an imported photo persisted through navigation and an app restart; Database Info showed 1 photo, matching the gallery. Tapping the already-open database in the Open Database dialog did not visibly reopen it, so the reopen was confirmed by the app restart in step 4. No errors log lines.

#### load-large-database

- Android: passed on the emulator pool. Steps 1 to 3 passed: the gallery of 50 opened with thumbnails, every thumbnail loaded scrolling from the top to the bottom and back, and photos from partway down and the very last photo opened full screen. Step 4 showed the documented reload from the top on return from the background. Step 5: **Database Info** showed 50 photos and videos, 151 files, 4.1 MiB and the full hash, matching `psi summary --db test/dbs/50-assets` (50 files imported, 151 total files, the same full root hash). No new errors log lines.

#### view-database-details

- Android: passed on the emulator pool. Step 1: **Database Info** showed 50 photos and videos, 151 files, 4.1 MiB and the full hash, matching the gallery's 50. Step 2: importing `test.png` from the device took it to 51 assets and 4.12 MiB. Step 3: a copy of the database taken off the device with `adb run-as` reports 51 files imported and 154 total files in `psi summary`, matching the mobile. No new errors log lines.

#### remove-recent-database

- Android: passed on the emulator pool. Step 1: `test-1-asset` was removed through Manage Databases and its row menu's Remove (the sidebar trash icon removes only the entry from the recent list); the list went from 2 databases to 1 and the open `manual-test-2` was unaffected. Step 2: it stayed gone after a force-stop and relaunch. Step 3: added back with **Add database** at its old path, it reopened showing its photo. Step 4: a `does-not-exist` entry showed "Database not found: does-not-exist" with no crash or stuck loading screen, and `manual-test-2` opened normally afterwards. No new errors log lines.

#### open-encrypted-database

- Android: passed on the emulator pool. The database and its key arrived, the thumbnail and full photo both loaded, deleting the key and reopening gave `Could not reach the database: s3:.../mobile-test-encrypted` with the expected `Encryption key ... not found in vault` log line, with no empty gallery or crash, and receiving the key again restored the photo. No new errors log lines.

#### edit-database-origin

- Android: passed on the emulator pool, with step 4 skipped as the documented known on-screen issue: with an unreachable origin, the periodic passes logged only `[INFO] Sync skipped ... origin not accessible`, with nothing on screen and no errors log lines. Steps 1 to 3 passed: the origin was set to `mobile-test-remote` through **Choose…** and shown in View details, survived a full restart, and a photo added to the remote reached the mobile (`psi summary` showed 51 files imported).

### Sync

#### sync-with-another-database

- Android: passed on the emulator pool, all steps, with the device lock held so flight mode could be used. `test.png` imported on the mobile reached the remote; `test.jpg` added on the remote appeared on the mobile (52 photos); a description edited on the mobile appeared in the remote record; a photo deleted on the mobile was marked `"deleted": true` in the remote; and with flight mode on, `test-1.jpeg` imported on the mobile and `test-2.png` added on the remote both ended up in both copies (53 photos on the mobile, both names listed remotely). No errors log lines.

### Move

#### move-file-between-databases

- Android: passed on the emulator pool, with the documented known on-screen issue at step 1: the move completed (the log line `Move to database completed: 1 asset moved`) and the first gallery emptied, but no completion message appeared on screen. Steps 2 to 4 passed: `manual-test-2` holds 1 photo and it opens full screen, `test-1-asset` reopened shows "No photos yet", and copies of both databases taken off the device pass `psi verify` (0 and 1 files imported, 0 failures, 0 record mismatches). No new errors log lines.

### Replication

#### replicate-to-another-database

- Android: passed on the emulator pool. The first `psi secrets send` attempts were rejected with `a device was found but it is using a different code`, because each retry drew a new code while the receiver waited on the older one; rerunning with `--code 5555` delivered it. Step 1: the replication showed progress (`Copied 34`, then `Copied 150 files, 50 records`) and completed at `s3:photosphere-smoke-test/replica`. Step 2: `psi verify` passed with 0 failures and `psi compare` found no differences. Step 3: the second replication copied nothing. Step 4: after importing `test.png`, the next replication took the replica to 51 files imported and 154 total. Step 5: flight mode partway through gave `Failed to copy file display/... socket connect failure, no route to host`, the failure the step deliberately causes; with the network back the retry completed and `psi verify` on the replica passed with 51 files and 0 failures. No other errors log lines.

#### partial-replica-and-prefetch

- Android: passed on the emulator pool, with step 4 skipped as the documented known on-screen issue: with the network off, opening a photo the mobile does not hold showed only its blurred thumbnail with nothing on screen, and the log had two `[WARN] ... Retrying after: Request failed with status code 500` lines then `[ERROR] [Frontend] Failed to load asset: display:...` / `Request failed with status code 500`. Steps 1, 2, 3 and 5 passed: the partial replica's 50 photos all showed with thumbnails while holding no originals, a photo was fetched on demand and appeared full size, it opened immediately the second time, and after the network returned `psi summary` on the remote was unchanged (`Files imported: 50`, `Total files: 151`). No other errors.

### S3

#### s3-database

- Android: passed on the emulator pool, with step 4 skipped as the documented known issue: in flight mode, opening a photo showed only its blurred thumbnail with nothing on screen saying the storage could not be reached, and the errors log had `[ERROR] [Frontend] Failed to load asset: display:...` / `Request failed with status code 500`. Steps 1 to 3 passed: the S3 database opened with its thumbnail, `test.png` imported and is listed in the bucket, and `test.jpg` opened full size. Step 5: with the network back the photo opened without a restart. Step 6: with a wrong secret key, reopening showed "Could not reach the database: s3:photosphere-smoke-test/manual-test" on screen and the log said `The S3 server refused the request (HTTP 403): the credentials are wrong or do not allow it`; the on-screen message not naming authentication is the documented on-screen issue. No other errors log lines.

### Secrets

#### add-and-view-secret

- Android: passed on the emulator pool, with step 4 skipped as the documented known on-screen issue: saving a second secret with an existing name is refused, but the error only reaches the log (`A secret named 'manual-test-key-renamed' already exists.`) and the dialog stays open with nothing on screen. Steps 1 to 3, 5 and 6 passed: the secret was listed and **Reveal** showed its value, the rename left one entry, the delete survived a restart, and `restart-key` with `persisted987` survived a force-stop. No other errors.

#### add-encryption-key

- Android: passed on the emulator pool, with step 4 skipped as the documented known issue: `badkey` with **Private Key PEM** `notapemkey` saved without complaint and is listed as an encryption key instead of being refused with a reason. Step 1 was done by receiving `manual-test-key.pem` from the CLI with `psi secrets send`, because the 52-line PEM cannot be typed over adb. Steps 1 to 3 passed: the key is listed and **Reveal** shows the full PEM matching `tmp/manual-test-key.pem`, attaching it to `mobile-test-encrypted` opens the database, and its photo renders and opens full screen. No new errors log lines.

#### add-s3-credentials

- Android: passed on the emulator pool, with step 4 skipped as the documented known on-screen issue: with a wrong secret key, reopening logged only `Could not reach the database ... The S3 server refused the request (HTTP 403): the credentials are wrong or do not allow it`, with nothing on screen. Steps 1 to 3 and 5 passed: the secret is listed, View and **Reveal** showed the entered fields, the gallery loaded from the bucket using the secret, and with the key corrected the database reopened with its photo without restarting the app. The endpoint has to be lowercase `http://` and the access key entered in full. No other errors.

### LAN Share

#### mobile-to-mobile

- Android: passed on the emulator pool, using two emulators for A and B with both device locks held. Prep: A held `m2m-secret`, B received `mobile-test-m2m` with its S3 credentials. Step 1: A shared `m2m-secret` and B received it, **Reveal** showing `m2mvalue`; both finished with no spinner. Step 2: B shared `mobile-test-m2m` and A received it; opening it on A showed the same single photo from the bucket. Step 3: with Wi-Fi off on both, both timed out and neither claimed success. Step 4: B shared code 7364 and A entered 7365; both reported a device found using a different pairing code and nothing was transferred. Step 5: cancelling on the sender and on the receiver ended cleanly, and a further share completed without either app restarting. The `Receive gave up after ~60s` logs are the timeouts the test deliberately creates; no other errors.

#### desktop-to-mobile

- Android and Linux: passed on the emulator pool with the Linux desktop app driven through the test-hooks build. `desktop-share-s3` arrived and its View/Reveal matched the desktop's endpoint, region and keys; `desktop-share` arrived (reusing the already-received credentials) and its photo loaded; `desktop-share-key` arrived and `desktop-share-enc` arrived with **Import encryption key** unticked, and after attaching the key through **Configure secrets…** it opened with the photo full screen. Cancelling on the mobile made the desktop report "No receiver found within 60 seconds", and the mobile's unanswered receive gave up with `Receive gave up after 60119ms`, the timeout path the test creates. The desktop app exited with no DebugAllocator leak; no other errors.

#### cli-to-mobile

- Android: passed on the emulator pool. `manual-test-secret` arrived as `hello123`, matching `psi secrets view`; `mobile-test-db` arrived and its `1-asset` photo loaded; with airplane mode on the CLI printed "No receiver found within 60 seconds." and the mobile "No sender connected within 60 seconds."; with codes 1111 and 2222 the CLI printed "Pairing code rejected: a device was found but it is using a different code." and the mobile that a device was found using a different code. No new errors log lines.

### News

#### news-notifications

- Android: fails at step 1. With the emulator online (it resolves and reaches `raw.githubusercontent.com`), the app's news check logs `[INFO] [Worker 2] News check skipped: NameServerFailure` and no news is indicated. Android has no `/etc/resolv.conf`, which fits the app's own name lookup failing where the system's succeeds; that is inferred, not checked in the code. Steps 2 and 3 could not be run. Step 4 passed: in flight mode the app opened and the gallery of 50 loaded. No errors log lines.
- Android: fails at step 1. No news is shown at start-up. The app logs `News check skipped: NameServerFailure`, though the device itself resolves `raw.githubusercontent.com` and the feed has an item. Steps 2 to 4 were not run.
- Android rerun: fails at step 1 again. After a reset the app started on the welcome screen with no news indicated, and logged `[INFO] [Worker 2] News check skipped: NameServerFailure`. The emulator itself resolves and reaches `github.com` (`ping` from `adb shell`), and it has no `/etc/resolv.conf`. Steps 2 to 4 were not run.
