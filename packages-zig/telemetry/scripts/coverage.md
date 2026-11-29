# coverage.sh

Measures the line coverage of the telemetry library's unit tests and fails when `src/lib/telemetry.zig` is not fully covered.

## Invocation

```shell
scripts/coverage.sh run
```

Run with no arguments to print usage.

## What it does

- Builds the library's tests with Zig's LLVM backend (`-fllvm`), because kcov reads that backend's line table.
- Runs the test binary under kcov, limited to the files in `src`.
- Prints the coverage of each source file.
- Lists the uncovered lines of `telemetry.zig` and exits non-zero when there are any.

The kcov report, including an HTML view, is written to `tmp/coverage-run`.

## Requirements

`zig`, `kcov` and `jq` on the `PATH`.
