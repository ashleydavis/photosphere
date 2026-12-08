# check-coverage.sh

Checks the line coverage of the Zig unit tests and fails when it is below 91%. Why the floor is 91% is in [Zig test coverage](../docs/zig-test-coverage.md).

The coverage must have been measured first, with kcov, by `zig build test test-integration -Dcoverage=<dir>` (see [Zig test coverage](../docs/zig-test-coverage.md)). The script reads every `cobertura.xml` under the report directory, adds their covered and valid line counts up, and compares the total to the threshold.

## Usage

```bash
bash scripts/check-coverage.sh <report-directory>
```

- `report-directory` is the directory the coverage build wrote.

Run with no arguments, it prints the usage and exits 2.

The script prints the percentage and the totals. It exits 0 when the coverage is at or above 91%, 1 when it is below, and 2 when there is no report to read.

The unit test jobs of the Linux test workflows run it after their coverage build, so a change that lowers the coverage below 91% fails those jobs.
