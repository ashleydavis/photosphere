# How the telemetry library works

`src/lib/telemetry.zig` has three moving parts: thread-local batches, a submit queue and one sender thread.

## Disabled

`telemetry_enabled` starts false and `initTelemetry` is the only thing that sets it true; `deinitTelemetry` sets it false again. Every public function checks it first and returns at once while it is false, so a library nobody initialised costs one branch per call and nothing else:

- No sender thread is started, so no thread is waiting on the condition.
- No queue is allocated, and no batch, arena or attribute set is created.
- No id is generated and `std.Io.Clock.real.now` is not called.
- No span stack is touched, so an `endSpan` with no open span never reports underflow.
- Nothing reaches the error handler.

`isEnabled` exposes the flag, so a caller can skip the work it would do to build a signal.

## Thread-local batches

Each thread has one batch per signal:

- `thread_log_batch`, `thread_metric_batch`, `thread_span_batch`.
- Each is a pointer, allocated on first use from `std.heap.page_allocator`.
- A batch holds an arena and an inline array of 1,000 items.

`emitLog`, `emitMetric` and `endSpan` append to the calling thread's batch. Because a batch belongs to one thread, no lock is needed to fill it.

The batch's arena is used only when the batch is sent, to build the request payload; the items themselves live in the batch's inline array.

## Submission

When a batch fills, `submitBatch` moves its pointer into a shared queue for that signal:

- Each signal has two queues of 32 batch pointers, a submitted queue and a sending queue.
- The six queues are allocated by `initTelemetry` and freed by `deinitTelemetry`, so nothing is set aside for them before telemetry is enabled.
- The mutex `batch_mutex` guards the queues and their counts.
- Submitting appends the pointer and wakes the sender through `batch_condition`.
- When the submitted queue is full, the batch is freed and the failure is reported.

## The sender thread

`initTelemetry` starts `senderLoop`:

1. Lock the mutex and wait until a submitted queue is non-empty or the module stops.
2. Under the lock, take each signal's submitted count, reset it to zero, and swap the submitted and sending arrays.
3. Unlock, then send every batch in the sending arrays and free it.

The lock is never held across a network request. The sender owns the sending arrays, so nothing else touches them while they are being sent.

`deinitTelemetry` flushes the calling thread, sets the stop flag, wakes the sender and joins it. The sender drains the queues and sends what is left before it exits.

## Attribute layers

There are three attribute sources, merged in this order when a payload is built:

- Global: an `AttributeState` guarded by `global_attributes_mutex`. `setGlobalAttribute` copies the key and value with the allocator given to `initTelemetry`, which never frees them, then sets them under the lock.
- Thread: an `AttributeState` allocated with the page allocator and pointed to by a thread-local pointer. `setThreadAttribute` fills it without a lock, because only its thread can reach it. Each item stores a pointer to the state of the thread that emitted it, so the sender can still read it after that thread exits.
- Per item: the `attributes` passed to the emit call. `allocateAttributes` copies them into the batch's arena, so the batch owns them and frees them when it is sent.

At send time the payload builders read the global attributes in place without the lock, and merge global, then thread, then per-item attributes. A global attribute set while a payload is being built may or may not appear in that payload.

## Payloads

- Logs are one JSON array of log objects. Attributes are flattened into each log object as extra fields.
- Metrics are OTLP JSON. Each point is its own metric entry, in emit order, holding a `gauge` or a cumulative monotonic `sum` as its kind says. The receiver adds points with the same name and attributes to one series.
- Traces are OTLP JSON with one trace request holding every span; a root span omits `parentSpanId`.

The payload is allocated from the batch's arena and is freed when the batch is reset after sending.

## Trace and span tracking

Each thread keeps its own trace id and span stack:

- `thread_current_trace_id` is null until the first span on the thread.
- `thread_open_spans` is a stack of up to 128 open spans: each one's id, start time and details.
- `startSpan` gives a new span id, reads the start time from the clock and pushes the span. It queues nothing.
- `endSpan` reads the end time from the clock, queues the span with the span below it on the stack as its parent, then pops it. When the stack empties, the trace id is cleared, so the next span starts a new trace.
- A span is queued when it ends, so a child is queued before its parent.

Because the state is thread-local, threads never share traces.

## Sending over HTTP

`sendOverHttp` is the default `sender`. It posts the payload with libcurl and the source token and reports the error when the request fails. A program built without a source URL or token sends nothing.

## Failure handling

No function returns an error. Allocation failures, spawn failure, upload failures and queue overflows are reported through the `ErrorHandler` given to `initTelemetry`. A batch that cannot be sent or submitted is dropped.

## Tests

`src/lib/telemetry.test.zig` tests the library through its public API only. The tests replace `sender` with a mock that records the URL and payload, so no test uses the network. The build's test step runs them:

```shell
zig build test
```

Line coverage of `telemetry.zig` is measured with kcov and must be complete:

```shell
scripts/coverage.sh run
```
