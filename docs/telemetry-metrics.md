# Process metrics

How CPU, memory, battery, thread count, open file descriptors and open network connections reach Better Stack.

## Where sampling runs

The native app samples. It runs one sampler thread of its own on every platform and submits each sample to Zig through three exported functions. There is no sampler thread in Zig.

| Platform | Native app language | Sampler written in |
|---|---|---|
| Linux and Windows | Zig | Zig, one module with a branch per platform |
| macOS and iOS | Swift | Swift |
| Android | Java | Java |

- The sampler thread starts with the native app and wakes once every 60 seconds. It asks Zig whether telemetry is enabled and takes a sample only while it is, so a build with telemetry off reads nothing beyond that one check. The native app learns of the Developer page switch by asking, because Zig can call the native app only on Android, iOS and Linux, and the switch has to work on every platform.
- The thread keeps its own previous CPU reading, which it needs to work out a percentage. No state is shared with another thread.
- Each sample submits every metric and then asks Zig to flush, so the library sends one request a minute.

## The exported functions

The native apps call Zig directly. There is no message, no JSON and no copy of the value through a queue: each call is a function call into the Photosphere core library, which runs on the native sampler thread.

| Function | What it does |
|---|---|
| `photosphere_telemetry_enabled` | Returns whether telemetry is on. |
| `photosphere_telemetry_emit(metric, value)` | Calls `telemetry.emitMetric` for the metric the id names, with the value. |
| `photosphere_telemetry_flush` | Calls `telemetry.flushThread` for the calling thread. |

- The functions use the C calling convention and C types only: a `uint32_t` metric id and a `uint64_t` value, so they take no Zig `std.Io` and no slice. Each calls the telemetry library's existing function with the process-wide `Io`, as the app's `onLog` does.
- Linux and Windows, whose native apps are Zig, call the same functions as ordinary Zig functions.
- macOS and iOS call them from Swift through a C header in the Xcode project.
- Android calls them through JNI functions that take the JNI environment and class first and forward to the same functions.
- The core library exports them with `@export` in a `comptime` block of the app's backend source file, which is the way Ziggy exports its own C interface.
- Their code, the metric table and their tests go in whichever files keep each to one job, and a new file is added where that needs one.
- The native app passes a metric id and not a name. The Zig side holds the table of names, descriptions, units and kinds, so each is written once and each is a string literal, which the library keeps by reference until a batch is sent.
- The value is an unsigned integer. CPU is sent in thousandths of a percent.
- `emitMetric` returns at once while telemetry is off.
- The `platform` attribute is set once as a global attribute when telemetry is enabled, so every point carries it.

## Allocation

- `initTelemetry` is given the page allocator. The library uses it from every thread that emits and from its sender thread, so the allocator must be safe to use from several threads. The page allocator is, and it reports no leaks for the attribute strings the library keeps for the life of the program.
- Each sampler reads a file into a fixed buffer and parses it in place.
- The only allocation a sample causes in Zig is the library's batch, once a minute.

## Library

A metric point carries a name, a description, a unit and a kind. The kind is `gauge` for a reading that goes up and down and `sum` for a total that only grows. Each point is its own metric entry in the request.

## Metrics

| Metric | Kind | Unit |
|---|---|---|
| `photosphere.cpu.usage` | gauge | thousandths of a percent of one CPU |
| `photosphere.memory.resident` | gauge | bytes |
| `photosphere.threads` | gauge | count |
| `photosphere.file_descriptors` | gauge | count (handles on Windows) |
| `photosphere.sockets` | gauge | count |
| `photosphere.battery.level` | gauge | percent |
| `photosphere.battery.charging` | gauge | 1 while charging, 0 otherwise |

A device with no battery sends no battery points.

## Where each value comes from

| Metric | Linux and Android | macOS and iOS | Windows |
|---|---|---|---|
| CPU | utime and stime in `/proc/self/stat`, in clock ticks. | `task_info` with `MACH_TASK_BASIC_INFO`, user and system time. | `GetProcessTimes`. |
| Memory | `VmRSS` in `/proc/self/status`. | `task_info`, `phys_footprint` from `TASK_VM_INFO` (what iOS uses to end an app). | `GetProcessMemoryInfo`, `WorkingSetSize`. |
| Threads | `Threads:` in `/proc/self/status`. | `task_threads`. | Toolhelp32 thread snapshot filtered to the process id. |
| Descriptors | Entries in `/proc/self/fd`. | Descriptors from `0` to `getdtablesize()` that answer `fcntl`. | `GetProcessHandleCount`. |
| Sockets | Entries of `/proc/self/fd` whose link target starts with `socket:`. | Descriptors whose `fstat` mode is a socket. | `GetExtendedTcpTable` and `GetExtendedUdpTable` entries owned by the process id, read into a fixed buffer. |
| Battery | Linux: `/sys/class/power_supply/BAT*`. Android: `BatteryManager`, from the sticky `ACTION_BATTERY_CHANGED` broadcast. | macOS: IOKit power sources. iOS: `UIDevice` with battery monitoring on. | `GetSystemPowerStatus`. |

- CPU usage is the change in CPU time divided by the change in wall time between two samples.
- Sockets are a subset of the descriptors, so a rise in sockets with flat descriptors points at a connection leak.

## Tests

- Each platform's sampler is written with its parsers as plain functions that take the text of a file and return numbers, and each has unit tests in that platform's own language.
- The percentage function is unit tested with two samples.
- The Zig exports have unit tests that check each metric id emits the name, unit and kind in the table.
- A smoke test beside `72-telemetry` checks that every metric arrives with a plausible value on each platform the smoke tests run on.

## Verified

Checks made on Linux on 2026-11-29 at 11:17 AEST, in a scratch build outside the app.

- A library whose root imports an `app-backend` file, as Ziggy's `app-root.zig` does, exports C functions that the imported file declares with `@export` in a `comptime` block. `nm` lists them as exported symbols.
- Eight threads created by libc's `pthread_create`, each emitting 500 metric points through the process-wide `Io` and then flushing, sent every point with no error. This held in six runs of each of Debug, ReleaseSafe and ReleaseFast.

Still to check: the exports in the real Photosphere library and the native apps, and an emit from a Java thread on Android and a Swift thread on iOS.
