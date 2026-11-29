# Telemetry

Photosphere sends its log lines and a set of process metrics to Better Stack. Telemetry is off at every start and is turned on from the Developer page, so nothing is sent unless someone asks for it.

## Turning it on

1. Turn on developer mode by clicking the version on the About page four times.
2. On the Developer page, switch on **Telemetry enabled**.

The switch sends the `set-telemetry-enabled` main command to the core, which calls `setTelemetryEnabled` in `packages-zig/photosphere-core/src/lib/logging.zig`. That starts the telemetry library and sets the `platform` attribute (`linux`, `windows`, `macos`, `ios` or `android`) that every log line and metric point carries. Switching it off stops the library, which sends what it holds first.

An app is only able to send when it was built with `BETTERSTACK_SOURCE_TOKEN` and `BETTERSTACK_SOURCE_URL` set. `build.zig` builds the token and the URL into the core, and a build without either sends nothing. See [Testing](testing/README.md) for how the tokens are kept locally in `.env.local`.

## The library

The telemetry library is the `telemetry-prototype` package (`packages-zig/telemetry-prototype`). Its own docs cover it in full: [how it works](../packages-zig/telemetry-prototype/docs/how-it-works.md) and [how to use it](../packages-zig/telemetry-prototype/docs/using.md). In short:

- Each thread fills batches of its own, with no lock, and hands a full or flushed batch to one sender thread.
- The sender posts logs to Better Stack's log endpoint and metrics and traces as OTLP JSON, with libcurl.
- Every function returns at once while telemetry is off.
- Failures are reported through the error handler, which the app writes to standard error as `Telemetry error: ...`.

## Log lines

`onLog` in `logging.zig` is the app's `on_log`. It sends every line the core's log writes, with its level, and flushes at once so a line is not held until a batch fills.

## Process metrics

Each native app runs a sampler thread of its own. It wakes every 60 seconds and asks the core whether telemetry is on. While it is, it reads the process's metrics, submits each to the core and flushes, so the library sends one metrics request a minute.

| Metric | Unit | What it is |
|---|---|---|
| `photosphere.cpu.usage` | thousandths of a percent of one CPU | CPU time used between two wakes, divided by the time between them |
| `photosphere.memory.resident` | bytes | Resident memory (the working set on Windows, the memory footprint on macOS and iOS) |
| `photosphere.threads` | count | Threads in the process |
| `photosphere.file_descriptors` | count | Open file descriptors (handles on Windows) |
| `photosphere.sockets` | count | Open sockets, which are also counted as descriptors |
| `photosphere.battery.level` | percent | The battery's charge. Not sent by a machine with no battery |
| `photosphere.battery.charging` | 1 or 0 | 1 while the battery charges |

All of them are gauges. A rise in sockets with flat descriptors points at a connection leak.

### Where each platform reads them

| Platform | Sampler | Reads |
|---|---|---|
| Linux | `apps/photosphere/native/linux/src/system-metrics.zig` | `/proc/self/stat`, `/proc/self/status`, `/proc/self/fd` and `/sys/class/power_supply` |
| Android | `SystemMetrics.java` and `AndroidSampler.java` in the Android app | The same `/proc/self` files, and the sticky battery broadcast |
| Windows | `apps/photosphere/native/windows/src/system-metrics.zig` | `GetProcessTimes`, `K32GetProcessMemoryInfo`, a Toolhelp32 thread snapshot, `GetProcessHandleCount`, the TCP and UDP tables of IP Helper, and `GetSystemPowerStatus` |
| macOS and iOS | `apps/photosphere/native/apple/Sources/PhotosphereSystemMetrics/SystemMetrics.swift`, which both Xcode projects compile | `getrusage`, `task_info` with `TASK_VM_INFO`, `task_threads`, `fcntl` and `fstat` up to the descriptor limit, and IOKit's power sources (macOS) or `UIDevice` (iOS) |

A descriptor closed by another thread between the listing and its read is not counted, rather than failing the sample. A metric that cannot be read is written to standard error as `Telemetry: ...` and skipped, and the others are still sent.

### How a sampler reaches the core

The native apps call the core directly, with no message and no JSON. `packages-zig/photosphere-core/src/lib/telemetry-metrics.zig` holds the table of metrics and the functions the core library exports for them, which `apps/photosphere/core/src/app.zig` exports from a `comptime` block:

| Function | What it does |
|---|---|
| `photosphere_telemetry_enabled()` | Whether telemetry is on |
| `photosphere_telemetry_emit(metric, value)` | Emits the metric the number names, with the value, from the calling thread |
| `photosphere_telemetry_flush()` | Sends the calling thread's metrics now |

- A sampler passes a metric's number, not its name. The numbers are the order of the `Metric` enum in `telemetry-metrics.zig`, and each sampler writes them as constants, so a new metric goes last.
- Linux and Windows declare the functions as `extern` in Zig.
- macOS and iOS call them through `apps/photosphere/native/apple/Sources/CTelemetry/include/photosphere-telemetry.h`, which both Xcode projects name as their bridging header.
- Android calls them through the JNI functions `Java_au_com_codecapers_photosphere_ziggy_Telemetry_*`, exported on Android alone, which the `Telemetry` Java class declares as `native` methods.
- Each function uses the process-wide `Io`, as `onLog` does, because a native thread has none of its own.

## Adding a metric

1. Add it at the end of the `Metric` enum in `telemetry-metrics.zig`, with its name, description and unit in `metricDetails`.
2. Add its number to each sampler and read it there.
3. Add it to the tests of `telemetry-metrics.zig` and of each sampler, and to `METRIC_NAMES` in smoke test 73 when every platform reports it.

## Tests

| What | Tests | Run by |
|---|---|---|
| Core exports and metric table | `packages-zig/photosphere-core/src/test/telemetry-metrics.test.zig` | `bun run test:zig` |
| Linux sampler | `apps/photosphere/native/linux/src/test/system-metrics.test.zig` | `bun run test:zig` |
| Windows sampler | `apps/photosphere/native/windows/src/test/system-metrics.test.zig`. The readers' tests run on Windows only | `bun run test:zig` on Windows |
| Android sampler | `SystemMetricsTest.java` | the Android build (`build-android.sh`), so `bun run test:ziggy:and` |
| macOS and iOS sampler | `apps/photosphere/native/apple/Tests`, a Swift package with stand-ins for the core's functions | `bun run test:swift` on a Mac |
| Log lines reach Better Stack | smoke test `72-telemetry` | the Photosphere App smoke tests on each platform |
| Metrics reach Better Stack | smoke test `73-telemetry-metrics` | the Photosphere App smoke tests on each platform |

Smoke test 73 turns telemetry on, waits for the sampler's first wake, and reads each of the five metrics every platform reports back from Better Stack's query API: each must have a point from the platform under test that is newer than the start of the test. Both smoke tests need `BETTERSTACK_TEAM_TOKEN` as well as the source token.
