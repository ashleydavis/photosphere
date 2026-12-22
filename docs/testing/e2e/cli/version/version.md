# CLI Manual Test: Version

**Do not skip steps.** Run every step in this test, in the order it is written. An agent taking someone through this test is not authorized to skip, reorder, defer, or merge steps, or to decide a step is not worth running. Only the human can ask for that.

Test that `version` prints the CLI's version and the versions of what it depends on.

## Prep

From the repo root, build the CLI and put it on the PATH:

```bash
zig build
export PATH="$PWD/zig-out/bin:$PATH"
```

Expected: no output.

## Test

### 1. Print the version

```bash
psi version
```

Expected:
- The `Photosphere:` line shows the display version: `v0.0.9` for a tagged release, `nightly` for a nightly build or `dev` for a local build.
- The `Commit:` line shows the full commit hash, and the `Date:` line shows the build date in a human-readable form.
- The `Photosphere:`, `Commit:` and `Date:` values start in the same column.
- The versions of the media tools are printed.
- The command exits successfully.

### 2. Print the short version

```bash
psi --version
```

Expected:
- The output is the display version alone, such as `v0.0.9`, `nightly` or `dev`.

## Check

The version output in steps 1 and 2 is the check.
