---
description: Verify a finished Android auto import and sync test. Lists every asset imported on the mobile in a CSV, confirms each one in the remote database, verifies the local database in full and the remote database, compares them, checks the remote database for duplicate assets and verifies encryption on a sample of new assets.
---

# Verify the auto import and sync test

Checks the result of a run started with `/test:auto-import-sync:start`, once import and sync have finished.

- The bucket is `photosphere-test-bucket-1`. The run's folder is the only `psi-test-` folder in it: list the bucket's top level to find it. In the commands below, `<run>` is that folder's name, such as `psi-test-7`.
- The remote database is `s3:photosphere-test-bucket-1/<run>`.
- The local database is the replica named `my-photos` on the mobile. Its copy on this machine is `tmp/auto-import-sync-verify/<run>-<time>/my-photos`, where `<time>` is the local time the copy is made, as `YYYYMMDD-HHMMSS`. Every run of this command makes a new folder: the mobile drops originals once the remote holds them, so a copy written over an older one would keep originals the mobile no longer has.
- The CSV is `tmp/auto-import-sync-verify/<run>-<time>/assets.csv`, beside the copy. It is never written into the repository: it lists the human's assets.

## Rules

- Touch only `photosphere-test-bucket-1`. Never list, read or write anything in another bucket.
- Never write credentials to a file and never print them. A command that needs them takes them from the vault (`psi secrets view --name default:s3 --yes --raw`) into that one command's environment.
- Change nothing on the mobile and nothing in the bucket. Everything here only reads from them.
- The one thing copied off the mobile is the `my-photos` replica, in step 2, because the local verify and the CSV need the database on this machine. It is copied with `adb exec-out run-as` and written under the project's `tmp/` only.
- Report times in local time, never UTC.
- Use `zig-out/bin/psi` from the repository root. If it is missing, build it with `bun run build:cli`.
- Start every long command (the copy, the record reads, both verifies and the compare) as a background command and read its result when it finishes. A foreground command is killed after ten minutes.
- Run the steps in parallel, never one after another. Once the run is found finished, create `tmp/auto-import-sync-verify/<run>-<time>` and start the copy (step 2), the remote record reads (step 4, over the asset IDs step 1 read), the remote verify (step 6), the remote duplicate-asset check (step 8) and the remote encryption sample check (step 9) together. Once the copy is checked, start the CSV rows (step 3), the local verify (step 5) and the compare (step 7) together. Write the CSV with `remote_check` and `remote_hash` empty as soon as its rows are built, without waiting for step 4, and fill those columns in when step 4 finishes.

## Check the run has finished

1. Run `adb devices -l`. If no mobile is listed, run `adb kill-server` and `adb start-server` and look again. Use its serial with `-s` in every adb command.
2. Decide whether import and sync have finished, the way `/test:auto-import-sync:check` does.
    - Import has finished when the last import pass imported nothing new and its "already there" and "failed" add up to the device's media count.
    - Sync has finished when the last `Push completed` copied no files and every asset ID in the mobile's `thumb` folder (see step 1) is in the bucket's `asset/` folder.
3. When either is still going, say how far each has got in two lines and end the command. A copy taken while they run is not a consistent database, so nothing below would mean anything.

## 1. Count what is on the mobile

Read the names in `files/dbs/my-photos/thumb` and in `files/dbs/my-photos/asset` with `adb shell run-as au.com.codecapers.photosphere.ziggy ls` and count each.

- Every asset in the local database has a thumbnail on the mobile, so the names in `thumb` are the IDs of every asset in it.
- The names in `asset` are the originals still on the mobile. There are usually fewer: once the remote holds an original, the retention policy may drop the local copy, so an asset can have no original on the mobile and still be in the database.

Keep both counts: step 2 checks the copy against them.

## 2. Copy the local database

From the repository root:

```bash
mkdir -p tmp/auto-import-sync-verify/<run>-<time>
adb -s <serial> exec-out run-as au.com.codecapers.photosphere.ziggy tar -c -C files/dbs my-photos | tar -x --warning=no-timestamp -C tmp/auto-import-sync-verify/<run>-<time>
```

Check both halves of the pipe exited 0, and that the copy's `thumb` and `asset` folders hold the same number of files as step 1 counted. When they do not, say so and end the command.

Use the same `<time>` in every command below. The copy stays where it is when the command ends.

## 3. Write the CSV

Write `tmp/auto-import-sync-verify/<run>-<time>/assets.csv`, beside the copy. It has one row per asset ID in `tmp/auto-import-sync-verify/<run>-<time>/my-photos/thumb`, sorted by asset ID, and a header row naming these columns in this order:

`asset_id, hash, original_file_name, original_path, content_type, width, height, original_on_mobile, size_bytes, file_date, photo_date, upload_date, remote_check, remote_hash`

- Each row is read from the local database with `psi debug record <asset id> --db tmp/auto-import-sync-verify/<run>-<time>/my-photos --yes --all`. Its output starts with a few lines of text and then the record as JSON: take everything from the first line that starts with `{`, and read the fields with `jq`.
- `asset_id` is `_id`, `hash` is `hash`, `original_file_name` is `origFileName`, `original_path` is `origPath`, `content_type` is `contentType`, and `width`, `height`, `file_date`, `photo_date` and `upload_date` are `width`, `height`, `fileDate`, `photoDate` and `uploadDate`.
- `original_on_mobile` is `yes` when the copy has `asset/<asset id>` and `no` when it does not. `size_bytes` is that file's size, `stat -c %s tmp/auto-import-sync-verify/<run>-<time>/my-photos/asset/<asset id>`, and is empty when the original is not on the mobile.
- `remote_check` and `remote_hash` are left empty until step 4.
- The CSV must not hold a path with a user name: in `original_path`, replace a leading `/home/<user>` or `/Users/<user>` with `~` (in `jq`, `sub("^/(home|Users)/[^/]+"; "~")`). The photo the run starts with was added from this machine and has such a path.
- Leave out the coordinates, the EXIF properties and the labels: they are personal and make the file large.
- Build each row with `jq -r '[...] | @csv'` so every value is quoted and a comma or quote in a file name cannot break a row. Run the records eight at a time (`xargs -P 8`), since one record takes under half a second and there are thousands.

## 4. Check every row against the remote database

For every row, read the asset's record from the remote database with `psi debug record <asset id> --db s3:photosphere-test-bucket-1/<run> --yes --all`, run eight at a time, and take the `hash` field the same way as in step 3.

- A missing record prints `Record not found.` and still exits 0, so decide from the output: the remote has the record only when the output has a line that starts with `{`.
- Set `remote_hash` to the hash the remote database holds for the asset. Leave it empty when the remote has no record of that ID.
- Set `remote_check` to `✓` only when the remote has the record and its hash equals the row's `hash`. Leave it empty otherwise, which covers a missing record and a different hash.

Rewrite the CSV with both columns filled in. Count the rows with a `✓` and the rows without.

## 5. Verify the local database

`psi verify --db tmp/auto-import-sync-verify/<run>-<time>/my-photos --full --yes`

The local database is a partial replica: its metadata is complete but originals it did not import, such as the one photo the run started with, are not on the mobile. Report exactly what verify says, including any such files, and do not explain a failure away.

## 6. Verify the remote database

`psi verify --db s3:photosphere-test-bucket-1/<run> --yes`

Leave out `--full`: it downloads every file in the remote database to check its content, which takes hours on a large database. Without it, verify checks the database files and the file tree.

## 7. Compare the two databases

`psi compare --db tmp/auto-import-sync-verify/<run>-<time>/my-photos --dest s3:photosphere-test-bucket-1/<run> --yes`

Leave out `--full`: it lists every difference, which can be thousands of lines. Without it compare prints the totals first, such as `Found differences: 2046 files only in source`, and lists only the first ten of each kind.

## 8. Check the remote database for duplicate assets

```bash
psi debug find-collisions --db s3:photosphere-test-bucket-1/<run> --output "$PWD/tmp/auto-import-sync-verify/<run>-<time>/remote-collisions.json" --yes
```

This walks every `asset/` entry in the remote database's files merkle tree (`.db/files.dat`) and groups asset IDs by content hash, writing any hash shared by multiple asset IDs to the JSON file. Pass an absolute path to `--output` so the command writes the JSON file locally rather than resolving a relative path against the S3 `--db` path.

When collisions are found, read `tmp/auto-import-sync-verify/<run>-<time>/remote-collisions.json` and include the duplicate hashes and their asset IDs in the report.

## 9. Check encryption on a random sample of ten new assets

Check whether the remote database has `.db/encryption.pub` in the bucket with `aws s3 ls` and the vault credentials. When `.db/encryption.pub` is present, the remote database is encrypted.

1. Pick ten random new asset IDs (`shuf -n 10`) from the assets imported during this run. When an earlier baseline CSV such as `docs/testing/auto-import-sync/existing-assets.csv` exists for the same bucket, exclude every asset ID already in that baseline so the sample is drawn from newly uploaded assets.
2. For each sampled asset ID, fetch the first 44 bytes of its raw S3 object `asset/<asset id>` (plus `thumb/<asset id>` and, when present, `display/<asset id>`) directly from S3 with `aws s3api get-object --range bytes=0-43` into `tmp/auto-import-sync-verify/<run>-<time>/encryption-check/`. Inspect the header with `od` and confirm:
    - Bytes 0 to 3 are ASCII `PSEN` (`50 53 45 4e`).
    - Bytes 4 to 7 are little-endian uint32 `1` (`01 00 00 00`).
    - Bytes 8 to 11 are ASCII `A2CB` (`41 32 43 42`).
    - Bytes 12 to 43 are a 32-byte key hash matching the other encrypted objects in the database.
3. Export each sampled asset from the remote database with `psi export <asset id> tmp/auto-import-sync-verify/<run>-<time>/encryption-check/<asset id> --db s3:photosphere-test-bucket-1/<run> --yes`, hash the exported file with `psi hash` and confirm it matches the asset's `hash` in the CSV.

An unencrypted upload still reads back through `psi verify` because decryption returns files without the `PSEN` header unchanged, so both the raw S3 header check and the decrypted hash check are required.

## Report

A short summary, with only these items:

- The CSV's path.
- How many assets are confirmed in the remote and how many are missing or differ.
- Whether the verify of the local database passed or failed, and the same for the remote, with the failure when there is one.
- Whether the compare found the two databases identical or different, and what differs when they are different.
- How many duplicate hashes and duplicate asset IDs `find-collisions` found in the remote database, listing the hashes and asset IDs when any are found.
- When the remote database is encrypted, how many of the ten sampled new assets passed both the raw `PSEN`/`A2CB` S3 header check and decrypted hash verification, naming any that failed.
