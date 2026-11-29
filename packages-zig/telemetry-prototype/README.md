# Better Stack telemetry prototype

A minimal Zig CLI that sends the three kinds of telemetry to Better Stack: logs, metrics and traces. Each run emits 100 of each signal into a batch and sends each batch as one request. Every tenth log is an error and every tenth span has an error status.

## The source

Everything goes to one Better Stack OpenTelemetry source.

| Item | Value |
| --- | --- |
| Source name | `photosphere-app-local-testing` |
| Source id | `2856118` |
| Ingestion host | `https://s2856118.us-west-2a.betterstackdata.com` |
| Ingesting region | `us-west-2a` |

One source is enough: an OpenTelemetry source accepts metrics and traces over OTLP, and it also accepts plain JSON logs on its root. A plain HTTP source cannot accept metrics or traces at all.

The source's details are not in the code. The build reads the ingestion URL and the source token from the environment variables `BETTERSTACK_SOURCE_URL` and `BETTERSTACK_SOURCE_TOKEN` and builds them in. A program built without either sends nothing. The unit tests build with a fixed test URL and token and need no variable.

The build and `scripts/e2e.sh` both read the variables from a git-ignored `.env.local` file, one `NAME=value` line each. The build looks for it in this directory and then in each directory above it. A variable already set in the environment wins over the file.

| Variable | What it is for |
| --- | --- |
| `BETTERSTACK_SOURCE_URL` | The source's ingestion URL, built into the program so it can send. Needed at build time. |
| `BETTERSTACK_SOURCE_TOKEN` | The source's ingestion token, built into the program so it can send. Needed at build time. |
| `BETTERSTACK_SOURCE_ID` | The source's id, which `scripts/e2e.sh` reads the data back from. Needed only by it. |
| `BETTERSTACK_TEAM_TOKEN` | The Better Stack query API token, which `scripts/e2e.sh` and the smoke test use to read the data back. Needed only by them. |


## Build and run

```shell
zig build
zig build run
```

The program takes no arguments. Each run sends all three signals, one request per batch.

The process exits non-zero if any batch was refused. A successful run prints one line per signal:

```
logs: 100 sent
sum metrics: 100 sent
gauge metrics: 100 sent
traces: 100 sent
```

## What each signal sends

| Signal | Endpoint | Encoding |
| --- | --- | --- |
| Log | `POST /` | Plain JSON array of 100 events |
| Metric | `POST /v1/metrics` | OTLP JSON with one metric entry per data point |
| Trace | `POST /v1/traces` | OTLP JSON with 100 spans |

Each log carries `message`, `level`, `service` and a `dt` UNIX timestamp in nanoseconds. Nine in every ten have level `info`; the tenth has level `error` with an error message. Each thread emits two metrics with a `route=/hello` attribute, a point of each per step: `telemetry_prototype.requests`, a cumulative monotonic sum whose value counts from 1 to 100, and `telemetry_prototype.queue_depth`, a gauge whose value rises and falls between 0 and 49. The 100 spans are 10 traces of 10 spans. Each trace has a root span and nine child spans that name the root as their parent through `parentSpanId`. `startSpan` and `endSpan` read each span's start and end times from the clock. The caller passes no ids: `startTrace` begins a trace, `startSpan` opens a nested span and `endSpan` closes it, and the trace and open spans are tracked per thread. Every span has its own span id and a `telemetry.sdk.language=zig` attribute, and one child in each trace has status `error`; the other 90 have status `ok`.

## Verify data arrived

Better Stack's Query API reads the data back. Set the team API token in your shell, then run:

```shell
curl -sS -X POST https://telemetry.betterstack.com/api/v2/query \
    -H "Authorization: Bearer $BETTERSTACK_TEAM_TOKEN" \
    -H "Content-Type: application/json" \
    -d '{"source_id":2854727,"source_type":"logs","start_time":"now-1h","limit":10,
         "query":"SELECT dt, raw FROM {{source}} WHERE dt >= {{start_time}} AND dt < {{end_time}} ORDER BY dt DESC"}'
```

Use `"source_type":"spans"` with `SELECT dt, raw FROM {{source}} ...` to see the trace, and `"source_type":"metrics"` with `SELECT * FROM {{source}} ...` to see the metric rows.

## Verified end to end

On 2026-11-28 at 06:51 AEST, `zig build run -- all` against source `2854727`, read back through the Query API. Better Stack reports these times in UTC, so the rows are stamped `2026-11-27 20:51` in the API responses.

- Log, `source_type: logs`, row at `06:51:27`:
  `{"dt":1795812687210971026,"level":"info","message":"log from the Zig telemetry prototype","service":"telemetry-prototype"}`
- Span, `source_type: spans`, row at `06:51:29`:
  `trace_id=37aecde6b132d20dc861c23993002c1c span_id=2fab062d57e0ad8b name=telemetry-prototype-span kind=internal status=ok duration=5 ms attribute telemetry.sdk.language=zig`
- Metric, `source_type: metrics`, row in the `06:51:15` one minute bucket:
  `_row_type=metric name=telemetry_prototype.requests tags={route:/hello, service.name:telemetry-prototype} metrics_count=1`

## Notes

- `src/lib/telemetry.zig` owns the HTTP client, the batches, the endpoints and the emitters. `src/main.zig` only demonstrates them and supplies the error handler.
- The error handler is passed once to `initTelemetry`; every failure reports through it.
- The current trace and open spans are `threadlocal`, so threads tracking different traces do not interfere. The batches and HTTP client are module globals, so concurrent emitters would share them.
- `emitLog` and `emitMetric` only append to their batch. `flushBuffer` builds the request, sends it and frees the batch's arena.
- Each batch owns an arena allocator, so everything a batch allocates is freed in one go when that batch is sent.
- Payloads are serialized from typed structs with `std.json.Stringify.valueAlloc`, using one `std.http.Client` for the whole run.
- The struct field names are the OTLP JSON names (`resourceSpans`, `startTimeUnixNano` and so on), because the writer emits field names verbatim.
- Better Stack's HTTP log ingestion docs: <https://betterstack.com/docs/logs/ingesting-data/http/logs/>
- Better Stack's OpenTelemetry docs: <https://betterstack.com/docs/logs/open-telemetry/>
