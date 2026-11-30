---
description: Reset the Android auto import and sync test and start a new run. Asks whether to run it automatically or manually, asks twice before deleting anything, then sets up automatic import into a partial replica on the mobile that syncs to a new encrypted folder in the S3 test bucket.
---

# Start the auto import and sync test

Tests automatic import and syncing on a real Android mobile: an encrypted database in an S3 bucket, a partial replica of it on the mobile as the default database, automatic import into the replica and background syncing to the bucket. Check on a run with `/test:auto-import-sync:check`, and verify it with `/test:auto-import-sync:verify` once it has finished.

- The bucket is `photosphere-test-bucket-1`.
- Each run's database is a folder in it named `psi-test-<number>`. The current run's folder is the only `psi-test-` folder in the bucket: list the bucket's top level to find it. The new run's folder is the next number, or `psi-test-1` when there is none.
- The database entry on this machine and on the mobile is named `do-test`, its encryption key in the vault is named `do-test-key` and the replica on the mobile is named `my-photos`.

## Rules

- Touch only `photosphere-test-bucket-1`. Never list, write or delete anything in another bucket.
- Never write credentials to a file and never print them. A command that needs them takes them from the vault (`psi secrets view --name default:s3 --yes --raw`) into that one command's environment.
- Never copy files off the mobile. Read file names, config files and logs with `adb shell run-as`.
- Report times in local time, never UTC.
- Do not use **Consolidate into remote**. Do not change anything on the mobile that these steps do not name.
- Use `zig-out/bin/psi` from the repository root. If it is missing, build it with `bun run build:cli`.

## Ask how to run it

Before anything else, ask with the question tool (`AskUserQuestion`), offering two options: **Automatic** and **Manual**, each with a one-line description of what it does. Wait for the answer.

- **Automatic**: you do every step below, driving the app through Ziggy remote control and `data-id` selectors.
- **Manual**: you do every step on this machine and the bucket: finding what the reset deletes, asking before the reset, the reset, creating the new database and installing the app. The steps on the mobile in **Set up the new run** step 3 are the human's, so they experience the test. Walk them through those steps one at a time, as described under **Walking the human through the mobile steps**.

## Find out what the reset would delete

Delete nothing yet.

1. Run `adb devices -l`. If no mobile is listed, run `adb kill-server` and `adb start-server` and look again. Use its serial with `-s` in every adb command.
2. Count the device's media, so the count can be compared after the reset: `content query --uri content://media/external/images/media --projection _id` and the same for `video`, counting the rows.
3. List what the app holds on the mobile: the databases in `files/databases.toml`, read with `adb shell run-as au.com.codecapers.photosphere.ziggy`.
4. List the bucket's top level to find the current `psi-test-` folder.

## Ask twice before the reset

The reset deletes data from a real device, so it needs two separate confirmations. Ask each question with the question tool (`AskUserQuestion`), one call per question, offering **Yes** and **No**, and wait for the answer. Anything other than **Yes** to either question stops the command, with nothing deleted.

1. Ask: "The reset uninstalls Photosphere from the mobile, which deletes these databases from it: <the databases listed>. It also deletes `<current folder>` from `photosphere-test-bucket-1`. The mobile's own photos are not touched. Do you want to reset?"
2. After a yes, ask: "This cannot be undone. Are you sure you want to delete those databases from the mobile and `<current folder>` from the bucket?"

## Reset

1. Stop and uninstall the app: `adb shell am force-stop au.com.codecapers.photosphere.ziggy`, then `adb uninstall au.com.codecapers.photosphere.ziggy`.
2. Count the device's media again and check the count has not changed.
3. Delete the current folder, when there is one, with `aws s3 rm s3://photosphere-test-bucket-1/<current folder>/ --recursive` and the endpoint from the vault secret. List the bucket's top level and check it is gone.
4. Remove the old entry from this machine's database list: `psi dbs remove --name do-test --yes`.

## Set up the new run

1. Create the new encrypted database in the bucket and put one photo in it:
    - `psi init --db s3:photosphere-test-bucket-1/<new folder> --key do-test-key --generate-key --yes`
    - `psi dbs add --yes --name do-test --path s3:photosphere-test-bucket-1/<new folder> --s3-cred default:s3 --encryption-key do-test-key`
    - `psi add --db s3:photosphere-test-bucket-1/<new folder> --key do-test-key <one distinctive photo> --yes`
2. Install and start the app: `bun run android -- --target <serial>`. Check `adb -s <serial> shell run-as au.com.codecapers.photosphere.ziggy ls files` lists no `databases.toml`, so the app starts with an empty database list.
3. Set up the app on the mobile. In manual mode, walk the human through these steps using the control names in bold. In automatic mode, attach Ziggy remote control and drive the app by `data-id` selectors:
    - **Attach remote control (automatic mode).** Grant the Android media and notification permissions with `adb -s <serial> shell pm grant au.com.codecapers.photosphere.ziggy <permission>` (`READ_MEDIA_IMAGES`, `READ_MEDIA_VIDEO`, `READ_MEDIA_VISUAL_USER_SELECTED` on SDK 34+, `ACCESS_MEDIA_LOCATION`, `POST_NOTIFICATIONS` on SDK 33+, or `READ_EXTERNAL_STORAGE` below SDK 33) and verify each is `granted=true` in `dumpsys package au.com.codecapers.photosphere.ziggy`. Start `bun run ziggy-remote-control-server --app-port 0 --script-port 0` in the background with stdout logged under `tmp/`, read `<app_port>` and `<script_port>` from its listening line (`The remote control server is listening: the app on 127.0.0.1:<app_port>, the script on 127.0.0.1:<script_port>.`), run `device_port=$(adb -s <serial> reverse tcp:0 tcp:<app_port>)`, force-stop the app and start it with `adb -s <serial> shell am start -W -n au.com.codecapers.photosphere.ziggy/.MainActivity --es ziggy.remoteControl "127.0.0.1:$device_port"`. Send one JSON command line per TCP connection to `127.0.0.1:<script_port>` and read the one-line JSON reply (as `control_command` in `apps/photosphere-smoke-tests/lib/common.sh` does). Poll `{"command":"ready"}` until `.ok` is `true`.
    - **Receive the database.** Open the menu, **Manage Databases**, the page's **⋮**, **Receive database**, enter a four-digit code and press **Start**, then straight away run `psi dbs send --name do-test --code <code> --yes`; check the review screen shows the new path, **Import S3 credentials (default:s3)** is ticked and the encryption key (`do-test-key`) is ticked, then press **Save** and **Close**. In automatic mode: send `{"command":"navigate","page":"databases"}`, click `page-actions-menu`, click `receive-database-button`, type the four-digit code into `receive-database-code-input`, click `receive-database-start-button` and run `psi dbs send --name do-test --code <code> --yes`; wait for `get-value` on `receive-database-path-input` to return `s3:photosphere-test-bucket-1/<new folder>`, verify `get-attribute` for `class` on `receive-database-import-s3-checkbox` and `receive-database-import-encryption-checkbox` both include `Mui-checked`, click `receive-database-save-button`, wait for `get-value` on `receive-database-close-button` to return `Close` and click `receive-database-close-button`.
    - **Replicate.** Press **⋮** on `do-test` and **Replicate**, leave **File system** and **Partial**, type `my-photos` as the destination path and press **Start replication**, then wait for "Replication completed" and press **Close**. In automatic mode: click `entity-actions-menu` (`nth: 0`), click `replicate-database-button` (`nth: 0`), click `replicate-mode-partial`, type `my-photos` into `replicate-dest-path-input` and click `replicate-start-button`; wait for `get-value` on `replicate-close-button` to return `Close` and confirm `files/databases.toml` contains `my-photos`, then click `replicate-close-button`.
    - **Set the default.** Press **⋮** on `my-photos` and **Set as default**. In automatic mode: click `entity-actions-menu` (`nth: 1`) and click `set-default-database-button` (`nth: 0`). Check the mobile's `files/config.toml` has `default_database_path = "my-photos"` under `[auto_import]`.
    - **Start automatic import and syncing.** Open the menu, **Configuration**, turn on **Automatic import**, press **Allow all** for photos and **Allow** for notifications, then turn on **Enable syncing**. In automatic mode: click `sidebar-toggle-button`, click `sidebar-configuration`, click `auto-import-toggle` and click `sync-enabled-toggle`. Check `files/config.toml` has the `[auto_import]` and `[sync]` tables, each with `enabled = true`, then in automatic mode click `configuration-dialog-close`.
    - **Open the database.** Open the menu, **Open database**, **my-photos**, so the gallery shows the photos as automatic import adds them. Import and syncing run whether it is open or not. In automatic mode: click `sidebar-toggle-button`, click `sidebar-open-database`, confirm `get-value` on `database-list-item-1` contains `my-photos` and click `database-list-item-1`. Check `files/config.toml` has `database_path = "my-photos"` under `[sync]`.
    - **Detach remote control (automatic mode).** Force-stop the app, remove the reverse (`adb -s <serial> reverse --remove tcp:<device_port>`), stop the `ziggy-remote-control-server` process, delete its log file from `tmp/` and launch the app normally (`adb -s <serial> shell am start -W -n au.com.codecapers.photosphere.ziggy/.MainActivity`).
4. Tell the human the run is underway: what was set up, the new folder's name, that sync passes run every five minutes and that the mobile must stay on Wi-Fi. Tell them to run `/test:auto-import-sync:check` to see how far it has got, and `/test:auto-import-sync:verify` once the check says it has finished.

## Walking the human through the mobile steps

In manual mode, give one step per message: what to tap or type on the mobile and what they should see afterwards. Then stop and wait for them to say it is done. Never list later steps or preview them.

- A step is one action or a short run of taps on one screen, such as "Open the menu and tap **Manage Databases**".
- Number the steps, starting at 1, and open each message with the step's number in bold, such as "**Step 3:**".
- After each step, check it took effect before giving the next one: read `files/config.toml` or `files/databases.toml` with `adb shell run-as`, or read the on-screen UI hierarchy with `adb shell uiautomator dump` when those files cannot show the step's result. When the check fails, report what you see and give the step again.
- Give every step in **Set up the new run** step 3, in order, even when a check shows its result is already there. Never skip one. Say what the check shows and still give the step, so the human confirms it on the mobile.
- **Receive the database** needs both sides at once. Pick the four-digit code yourself and give it to the human. Ask them to type it in and press **Start**, then say done. When they do, run `psi dbs send --name do-test --code <code> --yes` straight away. Then give them the next step: check the review screen and press **Save** and **Close**.
- Use the control names exactly as the app shows them, in bold.
- End every step with the short replies the human can give: `d` (done: give the next step) and `s` (show: give the current step again, unchanged).
