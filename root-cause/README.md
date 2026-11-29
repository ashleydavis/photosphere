# Root cause: the iOS app build fails compiling zig-curl's zlib

## The failure

- Workflow: Test iOS, run https://github.com/ashleydavis/photosphere/actions/runs/46215358635, commit `3d0cb4c30` on branch `zig-2`.
- Failing job: `app-build`, "Build the app for the iOS simulator". Failing step: `bun run --filter=ziggy build:ios -- --sdk simulator --configuration Release ...`.
- Failing line: `compile lib z ReleaseSafe aarch64-ios.14.0-simulator 10 errors`, ten errors of the form

  ```
  gzlib.c:242:9: error: implicit declaration of function 'lseek'
  gzread.c:22:15: error: implicit declaration of function 'read'
  gzread.c:599:11: error: implicit declaration of function 'close'
  gzwrite.c:78:20: error: implicit declaration of function 'write'
  ```

  in `gzlib.c`, `gzread.c` and `gzwrite.c` of zlib 1.3.1, compiled with `zig build-lib -cflags -std=c89 -- <the 15 zlib sources> -OReleaseSafe -target aarch64-ios.14.0-simulator -mcpu baseline -lc --libc .zig-cache/iphonesimulator-libc.txt -static`.
- The same job passed on the commit before, `fa66b995f` (Test iOS run 46064911846), which had no libcurl. The zlib that fails is the one zig-curl builds for libcurl, added by `3d0cb4c30`.

## The root cause

zig-curl compiles zlib 1.3.1 for the iOS simulator with `-std=c89` and without defining `HAVE_UNISTD_H`. zlib's `zconf.h` includes `<unistd.h>` only when `Z_HAVE_UNISTD_H` is defined (lines 436 to 437 define it from `HAVE_UNISTD_H`; line 483 includes `<unistd.h>` under it), and `gzguts.h` includes only `<fcntl.h>`. With neither defined, `gzlib.c`, `gzread.c` and `gzwrite.c` call `lseek`, `read`, `write` and `close` with no declaration in scope, and the compiler stops on each.

What the experiment shows is the second half: defining `HAVE_UNISTD_H` and changing nothing else makes the same compile succeed. That `<unistd.h>` is where the iOS SDK declares those four functions is inference from the errors and from zlib's own comment, not something the experiment observed.

## The experiment that shows it

Workflow `.github/workflows/root-cause-ios-zlib.yml`, on a `macos-latest` runner (the runner the app build uses): image `macos-26-arm64` version `20261123.0526.1`, macOS 26.7.2, Xcode 26.6, `iPhoneSimulator26.5.sdk`, Zig 0.16.0 (as the logs show). It downloads the zlib 1.3.1 release tarball, writes a libc file for the iPhone simulator SDK exactly as `packages-zig/apple-sdk.zig` does, and compiles the 15 sources zig-curl builds for `aarch64-ios.14.0-simulator` twice:

- **A, the cause present:** `-cflags -std=c89` per file, as zig-curl does.
- **B, only the cause removed:** the same command with `-DHAVE_UNISTD_H` added to each file's flags. Nothing else differs.

| Run | A (as zig-curl builds it) | B (plus `-DHAVE_UNISTD_H`) |
|---|---|---|
| https://github.com/ashleydavis/photosphere/actions/runs/46219336948 | `RESULT A: exit code 1`, 10 `implicit declaration of function` errors | `RESULT B: exit code 0` |
| https://github.com/ashleydavis/photosphere/actions/runs/46219411431 | `RESULT A: exit code 1`, 10 `implicit declaration of function` errors | `RESULT B: exit code 0` |

The failure is constant (every run since `3d0cb4c30` of the iOS app build), so one run on each side is enough, and a second run repeated both.

The experiment commits on this branch, oldest first, record the experiments before they ran. Experiments 1 to 4 failed because of mistakes in the experiment workflow itself and say nothing about the cause (each commit message gives the failing line): the zlib sources were looked for in a cache directory that did not hold them, and then `cd` into a directory where mise's `zig` shim has no version. Experiment 5 is the first that compiled anything. The experiment commits were made with the pre-commit hook skipped, as the experiment worktree allows, because the worktree has none of the third-party libraries the hook's tests need.

## Files

- `README.md`: this file.
- `original-failure-run-46215358635.log`: the failed job's log, the failing lines of the iOS app build (`gh run view 46215358635 --log-failed`).
- `experiment-run-46219336948.log`: the full log of the first successful experiment run. Step A's errors and `RESULT A: exit code 1`, then `RESULT B: exit code 0`. It also has the runner image and the Xcode, SDK and Zig versions at the top.
- `experiment-run-46219411431.log`: the full log of the second run, with the same results.
- `../.github/workflows/root-cause-ios-zlib.yml`: the experiment, which can be run again with `gh workflow run root-cause-ios-zlib.yml --ref tmp-root-cause-ios-zlib`.

## Not checked

- The real app build with a fix applied. The experiment compiles the same sources with the same compiler, target, SDK libc file and flags, but not through `bun run --filter=ziggy build:ios`.
- The macOS arm64 and macOS x64 builds, which use zig-curl's zlib too. Their runs of `3d0cb4c30` were still in progress when this investigation began.
- Why the same compile succeeds for Linux and Android. Both passed in CI at `3d0cb4c30`, but the reason is not shown here.
