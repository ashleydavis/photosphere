# e2e.sh

Runs the telemetry prototype end to end and checks that the data read back from Better Stack is exactly the data that run sent.

## Invocation

```shell
scripts/e2e.sh run
```

The script loads the variables below from the git-ignored `.env.local`, looking in the repository root and then in each directory above it, nearest first. Otherwise set them in the environment.

Run with no arguments to print usage.

## How it proves the data is from this run

- The app prints a random `test id` at startup and attaches it as the `test-id` attribute to every log, metric point and span.
- The app sets one global attribute (`e2e-global`) and one thread attribute (`e2e-thread`), and the script requires both on every item it counts.
- The script reads that id from the app's output.
- It queries Better Stack for items carrying that id only.
- It requires the counts to equal the counts the app printed, not to exceed them.

## What it checks

- The number of log rows carrying the id equals the logs emitted.
- The sum of metric points named `telemetry_prototype.requests` that carry the id equals the sum points emitted.
- The sum of metric points named `telemetry_prototype.queue_depth` that carry the id equals the gauge points emitted.
- The sum of all metric points that carry the id equals the sum and gauge points together, so a point under any other name fails the run.
- The number of spans carrying the id equals traces times spans per trace.
- The number of root spans carrying the id equals the number of traces.

The counts are polled for up to 30 seconds to allow for ingestion delay. Any query error stops the script with the response printed.

## Environment

- `BETTERSTACK_TEAM_TOKEN`: the Better Stack query API token, which reads the data back. Required.
- `BETTERSTACK_SOURCE_TOKEN`: the Better Stack source's ingestion token, which is built into the program the script runs. Required, because a program built without it sends nothing.
- `BETTERSTACK_SOURCE_URL`: the Better Stack source's ingestion URL, which is built into the program the script runs. Required, because a program built without it sends nothing.
- `BETTERSTACK_SOURCE_ID`: the id of the Better Stack source the data is read back from. Required.

The script uses `curl` and `jq`.
