# Setting the build config

`set-build-config.sh` writes `packages/config/src/index.ts`, the file the app reads its version and build metadata from. The version is compiled into every frontend, so it runs before a build, never after one.

It stamps the version, commit hash, build date and display version into the Zig config files, `packages-zig/config-zig/src/index.zig` and `apps/cli-zig/src/lib/config.zig`, and into the TypeScript config, so a Zig build and the app report the same values. Only the lines holding those values are rewritten, and the script fails if one of them is missing afterwards. It also refuses a version or commit with characters other than letters, digits and `. _ + -`, because they are written into Zig string literals.

It writes the version into the `.version` of the root `app.zon` as well, which Ziggy writes in the app's log files. The checked-in value is `dev`.

The checked-in files say `dev`, which is what a build made on your machine reports. A build handed to anyone else replaces it: a tagged release reports the version from its tag (the release workflows strip the platform prefix, so `linux-v1.2.3` reports `1.2.3`), and anything else reports `dev-nightly.<UTC timestamp>`, which is how the release workflow versions its nightly builds. The display version shown to people is `v` followed by the tag version for a tagged release, `nightly` for a nightly build and `dev` for a local build. A local build takes its commit hash and build date from git through `build.zig`, keeping the checked-in version and display version.

## Using it

```
bash ./scripts/set-build-config.sh
bash ./scripts/set-build-config.sh --tag v0.0.9
```

The version goes to stdout and nothing else does, so a caller can capture it and label a build with it. What was written goes to stderr.

## Arguments

- `--tag <tag>` is the release tag being built, with or without its leading `v`. Without it, or with an empty one, the build is a nightly.
- `--commit <sha>` is the commit being built (default: the current HEAD).

The release workflow calls it in every job that builds the app, with the release tag for a release and without one for a nightly.

## Putting the files back

This script only writes. The caller restores the checked-in files (the TypeScript one, both Zig ones and `app.zon`) afterwards, because leaving them rewritten would put a stamped version into every later local build and show up as an uncommitted change to tracked files.
