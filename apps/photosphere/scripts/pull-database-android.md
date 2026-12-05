# pull-database-android.sh

Pulls a local Photosphere database off a connected Android mobile or emulator into a local directory so the `psi` CLI can inspect, verify and compare it.

Invoke from the repository root:

```bash
bash apps/photosphere/scripts/pull-database-android.sh [--target <adb serial>] [--out <directory>] <database | serial/database>
```

List all connected Android devices and the local databases on each of them:

```bash
bash apps/photosphere/scripts/pull-database-android.sh [--target <adb serial>] --list
```

## Arguments

- `<database | serial/database>`: the local database name under `files/dbs` (such as `my-photos-local`), or a `<serial>/<database>` pair (such as `DEVICE123456/my-photos-local`) to select a specific device when multiple devices hold a database with the same name. When only `<database>` is given and `--target` is omitted, the script searches all connected devices and stops with a list of matching `<serial>/<database>` pairs if more than one device holds that database.
- `--list`: prints every connected Android device (serial and model or AVD name) and every `<serial>/<database>` pair under `files/dbs`, or only the device named by `--target`.
- `--target <adb serial>`: restricts `--list` or the pull to one Android device serial from `adb devices` (or set `PHOTOSPHERE_ANDROID_TARGET`).
- `--out <directory>`: parent directory where `<database>` is unpacked. Defaults to `tmp/android-db-pull/<database>-<YYYYMMDD-HHMMSS>` under the repository root so each pull gets a fresh snapshot folder.

## Requirements

- A debug build of the Photosphere App installed on the mobile (the build `bun run android` installs), which allows `adb exec-out run-as` to read the app's `files/dbs` directory.
- The `psi` binary built at `./zig-out/bin/psi` (build with `bun run build:cli` if needed).
- Wait until automatic import and syncing have finished (or stop the app) before pulling so the copied database is a consistent snapshot.

## Pull, verify and compare workflow

1. List the databases on the mobile to confirm the database name:

```bash
bash apps/photosphere/scripts/pull-database-android.sh --list
```

2. Pull the database to a fresh local snapshot folder:

```bash
bash apps/photosphere/scripts/pull-database-android.sh my-photos-local
```

The script streams `files/dbs/<database>` through `tar` over `adb`, checks that the copied `thumb` and `asset` file counts match the mobile's counts and prints the exact pulled path `<pulled-db>`.

3. Verify the pulled mobile database:

```bash
./zig-out/bin/psi verify --db "<pulled-db>" --full --yes
```

4. Verify the remote database:

```bash
./zig-out/bin/psi verify --db s3:my-photos-bucket --full --yes
```

Omit `--full` to check the merkle trees quickly without downloading every asset file from S3.

5. Compare the pulled mobile database against the remote database:

```bash
./zig-out/bin/psi compare --db "<pulled-db>" --dest s3:my-photos-bucket --yes
```

Omit `--full` on `psi compare` to see totals and the first ten entries of each difference kind; add `--full` to list every differing file.

6. Inspect a summary or a single metadata record on either copy:

```bash
./zig-out/bin/psi summary --db "<pulled-db>" --yes
./zig-out/bin/psi summary --db s3:my-photos-bucket --yes
./zig-out/bin/psi debug record <asset-id> --db "<pulled-db>" --yes --all
```

## Example

List all connected devices and their databases, then pull by database name or by `<serial>/<database>` pair:

```bash
bash apps/photosphere/scripts/pull-database-android.sh --list
bash apps/photosphere/scripts/pull-database-android.sh --out tmp/mobile-verify DEVICE123456/my-photos-local
./zig-out/bin/psi verify --db tmp/mobile-verify/my-photos-local --full --yes
./zig-out/bin/psi verify --db s3:my-photos-bucket --full --yes
./zig-out/bin/psi compare --db tmp/mobile-verify/my-photos-local --dest s3:my-photos-bucket --yes
```
