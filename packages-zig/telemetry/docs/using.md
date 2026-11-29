# Using the telemetry library

The library is `src/lib/telemetry.zig`. It sends logs, metrics and traces to one Better Stack OpenTelemetry source, configured at the top of the file.

## Start and stop

```zig
const telemetry = @import("lib/telemetry.zig");

// io is a std.Io, allocator is a std.mem.Allocator.
// onError is called for every failure the library cannot return.
telemetry.initTelemetry(io, allocator, onError);
defer telemetry.deinitTelemetry(io);
```

`initTelemetry` enables telemetry and starts the sender thread. `deinitTelemetry` flushes the calling thread's batches, stops the sender and waits for it, then disables telemetry again.

## Disabled

A program that wants no telemetry does not call `initTelemetry`. Until it is called, every function in the library returns immediately:

- No sender thread is started and no memory is allocated, including the submit queues, which `initTelemetry` allocates.
- No ids are generated and the clock is not read.
- Attributes are not stored and spans are not tracked.

`startSpan` returns 16 zero bytes. Nothing is reported to the error handler, so an uninitialised library is silent.

```zig
if (telemetry.isEnabled()) {
    // Work the caller would only do to build a signal.
}
```

Use `isEnabled` to skip work the caller would do only for a signal.

## Emit a log

```zig
telemetry.emitLog(io, .{
    .level = "info",
    .message = "import finished",
    .attributes = &.{
        .{
            .key = "library",
            .value = .{
                .stringValue = "photos",
            },
        },
    },
});
```

Attributes become extra fields on the log line.

## Attribute layers

Attributes come from three places, and later layers override earlier ones for the same key:

- Global, with `setGlobalAttribute(io, key, value)`: carried by every signal in the program, set from any thread, guarded by a lock.
- Thread, with `setThreadAttribute(io, key, value)`: carried by every signal this thread emits, for the lifetime of the thread.
- Per item: the `attributes` passed to an emit call. They are copied into the batch's arena, so the caller may free its data as soon as emit returns.

```zig
telemetry.setGlobalAttribute(io, "deployment", "production");
telemetry.setThreadAttribute(io, "worker", "importer");
```

## Emit a metric

A metric is a name, a description, a unit and a kind. The kind is `.gauge` for a reading that goes up and down, such as memory in use, and `.sum` for a total that only grows, such as requests handled. Each point is sent as its own metric entry, and the receiver adds points with the same name and attributes to one series.

```zig
telemetry.emitMetric(io, .{
    .name = "app.queue_depth",
    .description = "Items waiting in the queue",
    .unit = "1",
    .kind = .gauge,
    .value = 42,
    .attributes = &.{
        .{
            .key = "route",
            .value = .{
                .stringValue = "/assets",
            },
        },
    },
});
```

- `name`, `description` and `unit` are kept by reference until the batch is sent, so pass string literals.
- `unit` is a UCUM code such as `1`, `By` or `s`.
- A `.sum` is reported as cumulative and monotonic.
- `value` is an unsigned integer. Scale fractional readings to an integer unit, for example thousandths of a percent.

## Emit spans

Spans on a thread nest automatically. The first span started while no other span is open begins a new trace; spans started while it is open belong to that trace and name their parent through the stack. When the last span closes, the trace ends, and the next span starts another trace.

```zig
_ = telemetry.startSpan(io, .{
    .name = "import",
    .kind = 1,
    .attributes = &.{},
});
// child spans here
telemetry.endSpan(io, .success);
```

- `startSpan` returns the span's own id.
- `endSpan` takes how the span's work turned out, `.success` or `.failure`, because that is only known when the work has run. They are sent as the OTLP status codes ok and error.
- `startSpan` reads the start time from the clock and `endSpan` reads the end time. The caller passes no times.
- The span is queued by `endSpan`, so its attributes must stay valid until then.
- A leaf is `startSpan` followed by `endSpan` with nothing between.
- `endSpan` with no open span reports `error.SpanStackUnderflow`.
- More than 128 open spans reports `error.SpanStackOverflow`.

## Flush a thread

```zig
telemetry.flushThread(io);
```

Call this before a thread exits. A thread's batches are thread-local, so no other thread can send them; anything still in them when the thread exits is lost. `deinitTelemetry` flushes the calling thread only.

## Errors

Telemetry functions return no errors. Every failure goes to the handler passed to `initTelemetry`:

```zig
fn onError(io: std.Io, err: anyerror) void {
    // Report it however you like.
}
```

The handler receives upload failures, allocation failures and submission failures such as `error.SubmitQueueFull`. A batch that cannot be sent or submitted is dropped.

## Replace the sender

`sender` is the function that uploads one payload. It defaults to `sendOverHttp` and can be replaced, which is how the tests avoid the network:

```zig
telemetry.sender = mySend;
```

Its type is `SendPayload`: `fn (std.Io, std.mem.Allocator, [:0]const u8, []const u8) void`, taking the allocator, the URL and the payload, and reporting a failure through the error handler.

## Limits

- A batch holds 1,000 items.
- Each signal has two submit queues of 32 batches, so at most 64 batches wait for the sender per signal.
- A batch is dropped, and `error.SubmitQueueFull` reported, when both submit queues for its signal are full.
- The source URL and token are built in from the environment variables `BETTERSTACK_SOURCE_URL` and `BETTERSTACK_SOURCE_TOKEN`, or from `.env.local`, when the program is built, and a program built without either sends nothing.
