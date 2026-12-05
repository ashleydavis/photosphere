//
// Sends telemetry to Better Stack: logs, metrics and traces.
//
// One OpenTelemetry source receives all three signals. Logs are plain JSON on
// the source's root, which is what Better Stack's HTTP log ingestion takes.
// Metrics and traces are OTLP JSON on /v1/metrics and /v1/traces, because
// metrics and traces are only accepted over OTLP. The source's ingestion host
// and token are below.
//
// Callers emit events into a batch and flush that batch as one request. A batch
// is dropped when it cannot be sent, and the client's error handler is told why.
//

const std = @import("std");
const curl = @import("curl");
const telemetry_options = @import("telemetry_options");

// Reports an error. The client supplies one at init, so it chooses how errors are reported.
pub const ErrorHandler = *const fn (std.Io, anyerror) void;

// Sends one payload to an endpoint, and reports a failure through the error handler. Whatever the sender allocates comes from the allocator it is
// given, which is the batch's arena, so it is freed when the batch is.
pub const SendPayload = *const fn (std.Io, std.mem.Allocator, [:0]const u8, []const u8) void;

// The most attributes one set holds.
pub const attribute_max = 64;

//
// A set of attributes, keyed by name. Its strings are allocated permanently.
//
pub const AttributeState = struct {
    // The attributes in the set.
    attributes: [attribute_max]KeyValue = undefined,

    // How many attributes are set.
    count: usize = 0,
};

//
// A batch of telemetry waiting to be sent. Its arena supplies the batch's
// formatted strings and payload, and is freed when the batch is sent.
//
pub fn Batch(comptime T: type) type {
    return struct {
        // The arena the batch's formatted strings and payload come from. Telemetry calls fill the batch from anywhere on the
        // thread and never record what they allocated, so the batch frees all of it in one reset when it is sent.
        arena: std.heap.ArenaAllocator,

        // The items waiting to be sent, in a buffer sized for a whole batch.
        items: [1000]T = undefined,

        // How many items have been added to the buffer.
        count: usize = 0,
    };
}

//
// The details of one log event to emit.
//
pub const LogDetails = struct {
    // The severity of the event.
    level: []const u8,

    // The log message. It is copied into the batch, so it only has to stay valid during the call.
    message: []const u8,

    // The attributes to add as fields of the log line.
    attributes: []const KeyValue,
};

//
// How a metric's points are reported. A gauge is a reading that goes up and down, such as
// memory in use. A sum only grows, such as requests handled.
//
pub const MetricKind = enum {
    // A reading that goes up and down.
    gauge,

    // A cumulative total that only grows.
    sum,
};

//
// The details of one metric data point to emit. Points with the same name and kind in one
// batch are sent as one metric.
//
pub const MetricDetails = struct {
    // The metric's name. It must stay valid until the batch is sent, so use a literal.
    name: []const u8,

    // What the metric measures. It must stay valid until the batch is sent, so use a literal.
    description: []const u8,

    // The unit of the value, in UCUM. It must stay valid until the batch is sent, so use a
    // literal.
    unit: []const u8,

    // Whether the metric is a gauge or a sum.
    kind: MetricKind,

    // The value of this data point.
    value: u64,

    // The dimensions the point is recorded against.
    attributes: []const KeyValue,
};

//
// A log line as Better Stack's HTTP log ingestion takes it.
//
pub const Log = struct {
    // The event time in nanoseconds since the UNIX epoch.
    dt: i64,

    // The severity of the event.
    level: []const u8,

    // The log message.
    message: []const u8,

    // The service the event came from.
    service: []const u8,

    // The attributes to add as fields of the log line.
    attributes: []const KeyValue,

    // The thread attributes this log was emitted under.
    thread_attributes: ?*AttributeState,
};

//
// One metric data point waiting to be sent, before its times are formatted.
//
pub const MetricPoint = struct {
    // The metric's name.
    name: []const u8,

    // What the metric measures.
    description: []const u8,

    // The unit of the value.
    unit: []const u8,

    // Whether the metric is a gauge or a sum.
    kind: MetricKind,

    // When the measurement was taken, in nanoseconds since the UNIX epoch.
    time_unix_nano: i96,

    // The value of this data point.
    value: u64,

    // The dimensions the point is recorded against.
    attributes: []const KeyValue,

    // The thread attributes this point was emitted under.
    thread_attributes: ?*AttributeState,
};

//
// The details of one span to emit. Its trace, its own id and its parent come
// from the thread's tracking, and its start and end times from the clock when
// `startSpan` and `endSpan` are called, not from the caller. Its status is passed
// to `endSpan`, because it is only known once the span's work has run.
//
pub const SpanDetails = struct {
    // The span's name. It must stay valid until the batch is sent, so use a literal.
    name: []const u8,

    // The span's kind. 1 means internal.
    kind: u8,

    // The span's attributes. They are copied into the batch by `endSpan`, so they must stay
    // valid until the span ends.
    attributes: []const KeyValue,
};

//
// How a span's work turned out, passed to `endSpan`. Each value is the OTLP status code it is
// sent as.
//
pub const SpanStatus = enum(u8) {
    // The work succeeded. OTLP's ok.
    success = 1,

    // The work failed. OTLP's error.
    failure = 2,
};

//
// One span waiting to be sent, with its own generated id.
//
pub const SpanItem = struct {
    // The trace the span belongs to, as 16 bytes in hex.
    trace_id: [32]u8,

    // The span's own id, as 8 bytes in hex.
    span_id: [16]u8,

    // The span's parent, as 8 bytes in hex, or null for a root span.
    parent_span_id: ?[16]u8,

    // The span's name.
    name: []const u8,

    // The span's kind. 1 means internal.
    kind: u8,

    // When the span started, in nanoseconds since the UNIX epoch.
    start_time_unix_nano: i96,

    // When the span ended, in nanoseconds since the UNIX epoch.
    end_time_unix_nano: i96,

    // The span's attributes.
    attributes: []const KeyValue,

    // The thread attributes this span was emitted under.
    thread_attributes: ?*AttributeState,

    // The span's status code. 1 means ok and 2 means error.
    status_code: u8,
};

// The OTLP JSON request holding metrics.
const MetricRequest = struct {
    // The resources and their metrics.
    resourceMetrics: []const ResourceMetrics,
};

// One resource's metrics in a metric request.
const ResourceMetrics = struct {
    // The resource the metrics belong to.
    resource: Resource,

    // The meters that produced the metrics.
    scopeMetrics: []const ScopeMetrics,
};

// The metrics one meter produced.
const ScopeMetrics = struct {
    // The meter that produced the metrics.
    scope: Scope,

    // The metrics the meter produced.
    metrics: []const Metric,
};

// The sum a metric reports.
const FunctionSum = struct {
    // How the sum was computed: 1 for delta, 2 for cumulative.
    aggregationTemporality: u8,

    // Whether the sum only increases.
    isMonotonic: bool,

    // The sum's data points.
    dataPoints: []const DataPoint,
};

// One data point of a metric.
const DataPoint = struct {
    // The dimensions the point is recorded against.
    attributes: []const KeyValue,

    // When the measurement period started, in nanoseconds since the UNIX epoch.
    startTimeUnixNano: []const u8,

    // When the measurement was taken, in nanoseconds since the UNIX epoch.
    timeUnixNano: []const u8,

    // The point's value. OTLP JSON requires an int64 value to be a string.
    asInt: []const u8,
};

// The gauge a metric reports.
const Gauge = struct {
    // The gauge's data points.
    dataPoints: []const DataPoint,
};

// One metric. Exactly one of `gauge` and `sum` is set, and the other is left out of the JSON.
pub const Metric = struct {
    // The metric's name.
    name: []const u8,

    // What the metric measures.
    description: []const u8,

    // The unit of the measured value.
    unit: []const u8,

    // The gauge the metric reports, or null for a sum.
    gauge: ?Gauge = null,

    // The sum aggregation the metric reports, or null for a gauge.
    sum: ?FunctionSum = null,
};

// The OTLP JSON request holding spans.
const TraceRequest = struct {
    // The resources and their spans.
    resourceSpans: []const ResourceSpans,
};

// One resource's spans in a trace request.
const ResourceSpans = struct {
    // The resource the spans belong to.
    resource: Resource,

    // The spans, grouped by the tracer that produced them.
    scopeSpans: []const ScopeSpans,
};

// The spans one tracer produced.
const ScopeSpans = struct {
    // The tracer that produced the spans.
    scope: Scope,

    // The spans the tracer produced.
    spans: []const Span,
};

// One span.
const Span = struct {
    // The trace the span belongs to, as 16 bytes in hex.
    traceId: []const u8,

    // The span's own id, as 8 bytes in hex.
    spanId: []const u8,

    // The span's parent, as 8 bytes in hex, omitted for a root span.
    parentSpanId: ?[]const u8 = null,

    // The span's name.
    name: []const u8,

    // The span's kind. 1 means internal.
    kind: u8,

    // When the span started, in nanoseconds since the UNIX epoch.
    startTimeUnixNano: []const u8,

    // When the span ended, in nanoseconds since the UNIX epoch.
    endTimeUnixNano: []const u8,

    // The span's attributes.
    attributes: []const KeyValue,

    // The span's status.
    status: Status,
};

// A span's status.
const Status = struct {
    // The status code. 1 means ok and 2 means error.
    code: u8,
};

// A resource: the service a signal came from.
const Resource = struct {
    // The resource's attributes.
    attributes: []const KeyValue,
};

// One attribute, as a named value.
pub const KeyValue = struct {
    // The attribute's name.
    key: []const u8,

    // The attribute's value.
    value: AnyValue,
};

// An attribute's value. Only string values are used here.
pub const AnyValue = struct {
    // The value as a string.
    stringValue: []const u8,
};

// The instrumenting scope that produced the signals.
const Scope = struct {
    // The scope's name.
    name: []const u8,

    // The scope's version.
    version: []const u8,
};

// The Better Stack source's ingestion URL, built in from BETTERSTACK_SOURCE_URL when the program was built (see build.zig), or null when
// the build was not given one. A program with no URL sends nothing.
const source_url: ?[]const u8 = telemetry_options.source_url;

// The Better Stack source token, built in from BETTERSTACK_SOURCE_TOKEN when the program was built (see build.zig), or null when the build
// was not given one. A program with no token sends nothing.
const source_token: ?[]const u8 = telemetry_options.source_token;

// The service name reported with every signal.
const service_name = "telemetry";

// Whether telemetry is enabled, set by `initTelemetry`. While it is false every
// function returns at once: nothing is allocated, no id is generated, the clock
// is not read and no thread is started.
var telemetry_enabled = false;

// The handler that reports errors, set by `initTelemetry`.
var error_handler: ErrorHandler = undefined;

// The function that sends each payload; tests replace it with a mock.
pub var sender: SendPayload = sendOverHttp;

// The allocator `initTelemetry` was given, for the queues, batches, attribute sets and HTTP
// client. It is a global because batches are allocated on the threads that emit and freed on
// the sender thread, and each of them needs the same allocator. Passing it to every emit call
// was tried and rejected because it would put an allocator argument on every call site.
var telemetry_allocator: std.mem.Allocator = undefined;

// The log batch this thread is filling, or null before its first log.
threadlocal var thread_log_batch: ?*Batch(Log) = null;

// The metric batch this thread is filling, or null before its first metric.
threadlocal var thread_metric_batch: ?*Batch(MetricPoint) = null;

// The span batch this thread is filling, or null before its first span.
threadlocal var thread_span_batch: ?*Batch(SpanItem) = null;

// The most batches one signal may have waiting for the sender.
pub const submitted_max = 32;

// The log batches waiting for the sender, allocated by `initTelemetry`.
var submitted_log_batches: []*Batch(Log) = &.{};

// The log batches being sent, allocated by `initTelemetry`.
var sending_log_batches: []*Batch(Log) = &.{};

// How many log batches are waiting.
var submitted_log_count: usize = 0;

// The metric batches waiting for the sender, allocated by `initTelemetry`.
var submitted_metric_batches: []*Batch(MetricPoint) = &.{};

// The metric batches that are being sent, allocated by `initTelemetry`.
var sending_metric_batches: []*Batch(MetricPoint) = &.{};

// How many metric batches are waiting.
var submitted_metric_count: usize = 0;

// The span batches waiting for the sender, allocated by `initTelemetry`.
var submitted_span_batches: []*Batch(SpanItem) = &.{};

// The span batches being sent, allocated by `initTelemetry`.
var sending_span_batches: []*Batch(SpanItem) = &.{};

// How many span batches are waiting.
var submitted_span_count: usize = 0;

// Guards the batches.
var batch_mutex: std.Io.Mutex = .init;

// Wakes the sender when a batch fills, and wakes waiting emitters after a send.
var batch_condition: std.Io.Condition = .init;

// Set when the module stops, so the sender flushes the batches and exits.
var sender_stop = false;

// The thread that sends the batches.
var sender_thread: ?std.Thread = null;

// The attributes every signal carries.
var global_attributes: AttributeState = .{};

// Guards the global attributes, which any thread may set.
var global_attributes_mutex: std.Io.Mutex = .init;

// The attributes this thread's signals carry, allocated permanently.
threadlocal var thread_attributes: ?*AttributeState = null;

// The maximum number of spans one thread can have open at once.
pub const span_depth_max = 128;

// The trace this thread is emitting spans for, set by `startTrace` or by the
// first span emitted on the thread.
threadlocal var thread_current_trace_id: ?[32]u8 = null;

//
// One span this thread has started and not yet ended. `endSpan` queues it, because only then
// is its end time known.
//
const OpenSpan = struct {
    // The span's own id, as 8 bytes in hex.
    span_id: [16]u8,

    // When `startSpan` was called, in nanoseconds since the UNIX epoch.
    start_time_unix_nano: i96,

    // What the caller passed to `startSpan`.
    details: SpanDetails,
};

// The spans this thread has open, innermost last.
threadlocal var thread_open_spans: [span_depth_max]OpenSpan = undefined;

// How many spans this thread has open.
threadlocal var thread_open_span_count: usize = 0;

// The service these signals are reported under.
const service_resource = Resource{
    .attributes = &.{
        .{
            .key = "service.name",
            .value = .{
                .stringValue = service_name,
            },
        },
    },
};

// The scope these signals are reported under.
const telemetry_scope = Scope{
    .name = service_name,
    .version = "0.1.0",
};

//
// Whether telemetry is enabled. Nothing is enabled until `initTelemetry` is
// called, so while it is false every function returns at once: nothing is
// allocated, no id is generated, the clock is not read and no thread is started.
//
pub fn isEnabled() bool {
    return telemetry_enabled;
}

//
// Enables telemetry and starts the sender thread. A program that wants no
// telemetry does not call this.
//
// `allocator` supplies everything the library allocates. It is used from every thread that
// emits and from the sender thread, so it must be safe to use from several threads. The
// attribute sets and the strings of attributes set with `setGlobalAttribute` and
// `setThreadAttribute` are kept for the life of the program, so an allocator that reports
// unfreed memory reports them.
//
pub fn initTelemetry(io: std.Io, allocator: std.mem.Allocator, onError: ErrorHandler) void {
    telemetry_allocator = allocator;
    error_handler = onError;
    if (!allocateQueues(io)) {
        freeQueues();
        return;
    }
    telemetry_enabled = true;
    sender_stop = false;
    sender_thread = std.Thread.spawn(.{}, senderLoop, .{io}) catch |err| {
        error_handler(io, err);
        telemetry_enabled = false;
        freeQueues();
        return;
    };
}

//
// Allocates the submit and send queues, so that nothing is set aside for them
// before telemetry is enabled.
//
pub fn allocateQueues(io: std.Io) bool {
    return allocateSignalQueues(Log, io) and allocateSignalQueues(MetricPoint, io) and allocateSignalQueues(SpanItem, io);
}

//
// Allocates one signal's submit and send queues, reporting the failure when
// memory runs out.
//
pub fn allocateSignalQueues(comptime T: type, io: std.Io) bool {
    const submitted = telemetry_allocator.alloc(*Batch(T), submitted_max) catch |err| {
        error_handler(io, err);
        return false;
    };
    const sending = telemetry_allocator.alloc(*Batch(T), submitted_max) catch |err| {
        telemetry_allocator.free(submitted);
        error_handler(io, err);
        return false;
    };
    switch (T) {
        Log => {
            submitted_log_batches = submitted;
            sending_log_batches = sending;
        },
        MetricPoint => {
            submitted_metric_batches = submitted;
            sending_metric_batches = sending;
        },
        SpanItem => {
            submitted_span_batches = submitted;
            sending_span_batches = sending;
        },
        else => @compileError("no queues for this type"),
    }
    return true;
}

//
// Frees the queues, putting the module back to the state it had before
// `initTelemetry`.
//
pub fn freeQueues() void {
    freeSignalQueues(Log);
    freeSignalQueues(MetricPoint);
    freeSignalQueues(SpanItem);
}

//
// Frees one signal's queues when they were allocated.
//
pub fn freeSignalQueues(comptime T: type) void {
    const submitted = submittedBatches(T);
    const sending = sendingBatches(T);
    if (submitted.len > 0) {
        telemetry_allocator.free(submitted);
    }
    if (sending.len > 0) {
        telemetry_allocator.free(sending);
    }
    switch (T) {
        Log => {
            submitted_log_batches = &.{};
            sending_log_batches = &.{};
        },
        MetricPoint => {
            submitted_metric_batches = &.{};
            sending_metric_batches = &.{};
        },
        SpanItem => {
            submitted_span_batches = &.{};
            sending_span_batches = &.{};
        },
        else => @compileError("no queues for this type"),
    }
}

//
// Stops the sender and waits for it to flush the batches. Emitters must have
// stopped before this is called.
//
pub fn deinitTelemetry(io: std.Io) void {
    if (!telemetry_enabled) {
        return;
    }
    flushThread(io);
    batch_mutex.lockUncancelable(io);
    sender_stop = true;
    batch_mutex.unlock(io);
    batch_condition.broadcast(io);
    if (sender_thread) |thread| {
        thread.join();
        sender_thread = null;
    }
    telemetry_enabled = false;
    freeQueues();
}

//
// Returns this thread's batch, creating it when the thread has none yet.
//
pub fn acquireBatch(comptime T: type, io: std.Io) ?*Batch(T) {
    const slot: *?*Batch(T) = switch (T) {
        Log => &thread_log_batch,
        MetricPoint => &thread_metric_batch,
        SpanItem => &thread_span_batch,
        else => @compileError("no batch for this type"),
    };
    if (slot.*) |batch| {
        return batch;
    }
    const batch = telemetry_allocator.create(Batch(T)) catch |err| {
        error_handler(io, err);
        return null;
    };
    batch.* = initBatch(T, telemetry_allocator);
    slot.* = batch;
    return batch;
}

//
// Submits this thread's batch to the sender, dropping it when the submit queue
// is full.
//
pub fn submitBatch(comptime T: type, io: std.Io) void {
    const slot: *?*Batch(T) = switch (T) {
        Log => &thread_log_batch,
        MetricPoint => &thread_metric_batch,
        SpanItem => &thread_span_batch,
        else => @compileError("no batch for this type"),
    };
    const batch = slot.* orelse return;
    const submitted = submittedBatches(T);
    const submitted_count = submittedCount(T);
    batch_mutex.lockUncancelable(io);
    if (submitted_count.* == submitted.len) {
        batch_mutex.unlock(io);
        slot.* = null;
        destroyBatch(T, batch);
        error_handler(io, error.SubmitQueueFull);
        return;
    }
    submitted[submitted_count.*] = batch;
    submitted_count.* += 1;
    slot.* = null;
    batch_condition.broadcast(io);
    batch_mutex.unlock(io);
}

//
// The batches waiting for the sender for one signal.
//
pub fn submittedBatches(comptime T: type) []*Batch(T) {
    return switch (T) {
        Log => submitted_log_batches,
        MetricPoint => submitted_metric_batches,
        SpanItem => submitted_span_batches,
        else => @compileError("no submitted batches for this type"),
    };
}

//
// The batches being sent for one signal.
//
pub fn sendingBatches(comptime T: type) []*Batch(T) {
    return switch (T) {
        Log => sending_log_batches,
        MetricPoint => sending_metric_batches,
        SpanItem => sending_span_batches,
        else => @compileError("no sending batches for this type"),
    };
}

//
// How many batches are waiting for the sender for one signal.
//
pub fn submittedCount(comptime T: type) *usize {
    return switch (T) {
        Log => &submitted_log_count,
        MetricPoint => &submitted_metric_count,
        SpanItem => &submitted_span_count,
        else => @compileError("no submitted count for this type"),
    };
}

//
// Submits this thread's batches to the sender.
//
pub fn flushThread(io: std.Io) void {
    if (!telemetry_enabled) {
        return;
    }
    submitBatch(Log, io);
    submitBatch(MetricPoint, io);
    submitBatch(SpanItem, io);
}

//
// Frees a batch the sender has sent.
//
pub fn destroyBatch(comptime T: type, batch: *Batch(T)) void {
    batch.arena.deinit();
    telemetry_allocator.destroy(batch);
}

//
// The sender thread: takes the batches threads submit and sends them.
//
pub fn senderLoop(io: std.Io) void {
    while (true) {
        batch_mutex.lockUncancelable(io);

        // Sleep until a thread submits a batch, or the module stops.
        while (submitted_log_count == 0 and submitted_metric_count == 0 and submitted_span_count == 0 and !sender_stop) {
            batch_condition.waitUncancelable(io, &batch_mutex);
        }

        // Nothing is left and the module is stopping, so the sender is done.
        if (sender_stop and submitted_log_count == 0 and submitted_metric_count == 0 and submitted_span_count == 0) {
            batch_mutex.unlock(io);
            break;
        }

        // Swap each submitted queue with its sending queue.
        const log_count = submitted_log_count;
        submitted_log_count = 0;
        const tmp_log_batches = sending_log_batches;
        sending_log_batches = submitted_log_batches;
        submitted_log_batches = tmp_log_batches;

        const metric_count = submitted_metric_count;
        submitted_metric_count = 0;
        const tmp_metric_batches = sending_metric_batches;
        sending_metric_batches = submitted_metric_batches;
        submitted_metric_batches = tmp_metric_batches;

        const span_count = submitted_span_count;
        submitted_span_count = 0;
        const tmp_span_batches = sending_span_batches;
        sending_span_batches = submitted_span_batches;
        submitted_span_batches = tmp_span_batches;
        batch_mutex.unlock(io);

        // Send the swapped-out queues without the lock, then free each batch.
        for (sending_log_batches[0..log_count]) |batch| {
            flushBuffer(Log, batch, io);
            destroyBatch(Log, batch);
        }

        for (sending_metric_batches[0..metric_count]) |batch| {
            flushBuffer(MetricPoint, batch, io);
            destroyBatch(MetricPoint, batch);
        }

        for (sending_span_batches[0..span_count]) |batch| {
            flushBuffer(SpanItem, batch, io);
            destroyBatch(SpanItem, batch);
        }
    }
}


//
// Creates an empty batch whose arena takes memory from `allocator`.
//
pub fn initBatch(comptime T: type, allocator: std.mem.Allocator) Batch(T) {
    return .{
        // The batch outlives the calls that fill it and is emptied in one reset when sent, so an arena is what gives its
        // formatted strings and payload back without tracking them.
        .arena = std.heap.ArenaAllocator.init(allocator),
    };
}

//
// Frees the batch's arena and empties the batch, ready for the next one.
//
pub fn resetBatch(comptime T: type, batch: *Batch(T)) void {
    _ = batch.arena.reset(.free_all);
    batch.count = 0;
}

//
// Reserves a slot for one more item in this thread's batch.
//
pub fn reserveBatch(comptime T: type, io: std.Io) ?*Batch(T) {
    var batch = acquireBatch(T, io) orelse return null;
    if (batch.count == batch.items.len) {
        submitBatch(T, io);
        batch = acquireBatch(T, io) orelse return null;
    }
    return batch;
}

//
// Adds an item to a batch that has a reserved slot.
//
pub fn appendItem(comptime T: type, batch: *Batch(T), item: T) void {
    batch.items[batch.count] = item;
    batch.count += 1;
}

//
// Allocates the item's attributes from the batch's allocator, so the batch
// owns them and frees them when it is sent.
//
pub fn allocateAttributes(allocator: std.mem.Allocator, attributes: []const KeyValue) ![]const KeyValue {
    const allocated = try allocator.alloc(KeyValue, attributes.len);
    errdefer allocator.free(allocated);
    var filled: usize = 0;
    errdefer {
        for (allocated[0..filled]) |attribute| {
            allocator.free(attribute.key);
            allocator.free(attribute.value.stringValue);
        }
    }
    for (attributes, 0..) |attribute, index| {
        const key = try allocator.dupe(u8, attribute.key);
        errdefer allocator.free(key);
        allocated[index] = .{
            .key = key,
            .value = .{
                .stringValue = try allocator.dupe(u8, attribute.value.stringValue),
            },
        };
        filled += 1;
    }
    return allocated;
}

//
// Adds one log event to the batch.
//
pub fn emitLog(io: std.Io, details: LogDetails) void {
    if (!telemetry_enabled) {
        return;
    }
    const batch = reserveBatch(Log, io) orelse return;
    const attributes = allocateAttributes(batch.arena.allocator(), details.attributes) catch |err| {
        error_handler(io, err);
        return;
    };
    // The message is copied into the batch, which is an exception to passing pointers: the batch is sent later, by the sender thread,
    // and a caller's message does not live that long. A log line an application is writing, for one, is valid only during the call that
    // writes it. Unlike a metric's name, a message cannot be required to be a literal, so a pointer to it would be read after it was freed
    // or overwritten. The batch's arena owns the copy and frees it when the batch is reset, as it does the attributes.
    const message = batch.arena.allocator().dupe(u8, details.message) catch |err| {
        error_handler(io, err);
        return;
    };
    appendItem(Log, batch, .{
        .dt = @intCast(std.Io.Clock.real.now(io).nanoseconds),
        .level = details.level,
        .message = message,
        .service = service_name,
        .attributes = attributes,
        .thread_attributes = acquireThreadAttributes(io),
    });
}

//
// Adds one metric data point to the batch.
//
pub fn emitMetric(io: std.Io, details: MetricDetails) void {
    if (!telemetry_enabled) {
        return;
    }
    const batch = reserveBatch(MetricPoint, io) orelse return;
    const attributes = allocateAttributes(batch.arena.allocator(), details.attributes) catch |err| {
        error_handler(io, err);
        return;
    };
    appendItem(MetricPoint, batch, .{
        .name = details.name,
        .description = details.description,
        .unit = details.unit,
        .kind = details.kind,
        .time_unix_nano = std.Io.Clock.real.now(io).nanoseconds,
        .value = details.value,
        .attributes = attributes,
        .thread_attributes = acquireThreadAttributes(io),
    });
}

//
// Returns this thread's trace id, starting a trace if none is open.
//
pub fn traceId(io: std.Io) [32]u8 {
    if (thread_current_trace_id == null) {
        thread_current_trace_id = newId(16, io);
    }
    return thread_current_trace_id.?;
}

//
// Starts a span under this thread's current span, makes it the current span,
// and returns its id. The start time is read from the clock now. Nothing is
// queued until `endSpan`, which knows the end time. A span started while 128
// are open is not recorded and is reported as `error.SpanStackOverflow`.
//
pub fn startSpan(io: std.Io, details: SpanDetails) [16]u8 {
    if (!telemetry_enabled) {
        return std.mem.zeroes([16]u8);
    }
    std.debug.assert(thread_open_span_count <= span_depth_max);
    const span_id = newId(8, io);
    if (thread_open_span_count == span_depth_max) {
        error_handler(io, error.SpanStackOverflow);
        return span_id;
    }
    thread_open_spans[thread_open_span_count] = .{
        .span_id = span_id,
        .start_time_unix_nano = std.Io.Clock.real.now(io).nanoseconds,
        .details = details,
    };
    thread_open_span_count += 1;
    return span_id;
}

//
// Ends this thread's current span with `status`: reads the end time from the clock,
// queues the span in this thread's batch and makes its parent the current span.
//
pub fn endSpan(io: std.Io, status: SpanStatus) void {
    if (!telemetry_enabled) {
        // A span started while telemetry was on and ended after it was turned off is dropped, so
        // the thread's next span after telemetry is turned on again does not name it as a parent.
        if (thread_open_span_count > 0) {
            thread_open_span_count -= 1;
            if (thread_open_span_count == 0) {
                thread_current_trace_id = null;
            }
        }
        return;
    }
    if (thread_open_span_count == 0) {
        error_handler(io, error.SpanStackUnderflow);
        return;
    }
    std.debug.assert(thread_open_span_count <= span_depth_max);
    const end_time_unix_nano = std.Io.Clock.real.now(io).nanoseconds;
    const open_span = &thread_open_spans[thread_open_span_count - 1];
    var parent_span_id: ?[16]u8 = null;
    if (thread_open_span_count > 1) {
        parent_span_id = thread_open_spans[thread_open_span_count - 2].span_id;
    }
    // The trace id is read before the pop, because popping the root span clears it.
    const trace_id = traceId(io);
    thread_open_span_count -= 1;
    if (thread_open_span_count == 0) {
        thread_current_trace_id = null;
    }
    const batch = reserveBatch(SpanItem, io) orelse return;
    const attributes = allocateAttributes(batch.arena.allocator(), open_span.details.attributes) catch |err| {
        error_handler(io, err);
        return;
    };
    appendItem(SpanItem, batch, .{
        .trace_id = trace_id,
        .span_id = open_span.span_id,
        .parent_span_id = parent_span_id,
        .name = open_span.details.name,
        .kind = open_span.details.kind,
        .start_time_unix_nano = open_span.start_time_unix_nano,
        .end_time_unix_nano = end_time_unix_nano,
        .attributes = attributes,
        .thread_attributes = acquireThreadAttributes(io),
        .status_code = @intFromEnum(status),
    });
}

//
// Sets an attribute that every signal carries, for the whole program.
//
pub fn setGlobalAttribute(io: std.Io, key: []const u8, value: []const u8) void {
    if (!telemetry_enabled) {
        return;
    }
    const key_copy = telemetry_allocator.dupe(u8, key) catch |err| {
        error_handler(io, err);
        return;
    };
    const value_copy = telemetry_allocator.dupe(u8, value) catch |err| {
        error_handler(io, err);
        return;
    };
    global_attributes_mutex.lockUncancelable(io);
    defer global_attributes_mutex.unlock(io);
    setAttribute(io, &global_attributes, key_copy, value_copy);
}

//
// Sets an attribute that every signal this thread emits carries.
//
pub fn setThreadAttribute(io: std.Io, key: []const u8, value: []const u8) void {
    if (!telemetry_enabled) {
        return;
    }
    const state = acquireThreadAttributes(io) orelse return;
    const key_copy = telemetry_allocator.dupe(u8, key) catch |err| {
        error_handler(io, err);
        return;
    };
    const value_copy = telemetry_allocator.dupe(u8, value) catch |err| {
        error_handler(io, err);
        return;
    };
    setAttribute(io, state, key_copy, value_copy);
}

//
// Sets one attribute in a set, replacing the value of an existing key.
//
pub fn setAttribute(io: std.Io, state: *AttributeState, key: []const u8, value: []const u8) void {
    var index: usize = 0;
    while (index < state.count) : (index += 1) {
        if (std.mem.eql(u8, state.attributes[index].key, key)) {
            state.attributes[index].value.stringValue = value;
            return;
        }
    }
    if (state.count == state.attributes.len) {
        error_handler(io, error.AttributesFull);
        return;
    }
    state.attributes[state.count] = .{
        .key = key,
        .value = .{
            .stringValue = value,
        },
    };
    state.count += 1;
}

//
// Returns this thread's attribute set, creating it on first use.
//
pub fn acquireThreadAttributes(io: std.Io) ?*AttributeState {
    if (thread_attributes) |state| {
        return state;
    }
    const state = telemetry_allocator.create(AttributeState) catch |err| {
        error_handler(io, err);
        return null;
    };
    state.* = .{};
    thread_attributes = state;
    return state;
}

//
// Sends a batch as one request, dropping it when anything fails, then resets
// it for reuse.
//
pub fn flushBuffer(comptime T: type, batch: *Batch(T), io: std.Io) void {
    // A build with no URL sends nothing, which sendOverHttp checks, so the empty base here is never posted to.
    const base_url = comptime source_url orelse "";
    const url: [:0]const u8 = switch (T) {
        Log => base_url ++ "/",
        MetricPoint => base_url ++ "/v1/metrics",
        SpanItem => base_url ++ "/v1/traces",
        else => @compileError("no endpoint for this batch type"),
    };

    defer resetBatch(T, batch);
    if (batch.count == 0) {
        return;
    }
    const arena = batch.arena.allocator();
    const global = global_attributes.attributes[0..global_attributes.count];

    const payload = switch (T) {
        Log => buildLogPayload(arena, batch.items[0..batch.count], global) catch |err| {
            error_handler(io, err);
            return;
        },
        MetricPoint => buildMetricPayload(arena, batch.items[0..batch.count], global) catch |err| {
            error_handler(io, err);
            return;
        },
        SpanItem => buildTracePayload(arena, batch.items[0..batch.count], global) catch |err| {
            error_handler(io, err);
            return;
        },
        else => @compileError("no payload builder for this batch type"),
    };

    sender(io, arena, url, payload);
}

//
// Sends one payload to the telemetry endpoint over HTTP.
//
pub fn sendOverHttp(io: std.Io, allocator: std.mem.Allocator, url: [:0]const u8, payload: []const u8) void {
    // A build with no token or no URL sends nothing.
    if (source_token == null or source_url == null) {
        return;
    }
    const authorization = comptime std.fmt.comptimePrint("authorization: Bearer {s}", .{source_token.?});
    // The certificates are freed at the end of this call. An arena allocator's free does nothing, so a batch's arena still owns
    // them there and frees them when it is reset.
    var ca_bundle = curl.allocCABundle(allocator, io) catch |err| {
        error_handler(io, err);
        return;
    };
    defer ca_bundle.deinit(allocator);
    var easy = curl.Easy.init(.{
        .ca_bundle = ca_bundle,
    }) catch |err| {
        error_handler(io, err);
        return;
    };
    defer easy.deinit();
    // The response is not wanted, and libcurl writes it to stdout unless it is given somewhere else to put it.
    var discarded: std.Io.Writer.Discarding = .init(&.{});
    const response = easy.fetch(url, .{
        .method = .POST,
        .writer = &discarded.writer,
        .body = payload,
        .headers = &.{
            authorization,
            "content-type: application/json",
        },
    }) catch |err| {
        error_handler(io, err);
        return;
    };
    if (response.status_code < 200 or response.status_code > 299) {
        error_handler(io, error.TelemetryRejected);
    }
}

//
// Merges the global, thread and item attributes, in that order.
//
pub fn mergeAttributes(arena: std.mem.Allocator, global: []const KeyValue, thread: ?*AttributeState, item: []const KeyValue) ![]const KeyValue {
    var total = global.len + item.len;
    if (thread) |state| {
        total += state.count;
    }
    const merged = try arena.alloc(KeyValue, total);
    var index: usize = 0;
    for (global) |attribute| {
        merged[index] = attribute;
        index += 1;
    }
    if (thread) |state| {
        for (state.attributes[0..state.count]) |attribute| {
            merged[index] = attribute;
            index += 1;
        }
    }
    for (item) |attribute| {
        merged[index] = attribute;
        index += 1;
    }
    return merged;
}

//
// Builds the JSON payload for a batch of log lines, with the global, thread and
// per-item attributes added as fields of each log object.
//
pub fn buildLogPayload(arena: std.mem.Allocator, logs: []const Log, global: []const KeyValue) ![]const u8 {
    const log_values = try arena.alloc(std.json.Value, logs.len);
    var built: usize = 0;
    defer {
        for (log_values[0..built]) |*value| {
            value.object.deinit(arena);
        }
        arena.free(log_values);
    }
    for (logs, 0..) |log, index| {
        var object: std.json.ObjectMap = .empty;
        errdefer object.deinit(arena);
        try object.put(arena, "dt", .{ .integer = log.dt });
        try object.put(arena, "level", .{ .string = log.level });
        try object.put(arena, "message", .{ .string = log.message });
        try object.put(arena, "service", .{ .string = log.service });
        for (global) |attribute| {
            try object.put(arena, attribute.key, .{ .string = attribute.value.stringValue });
        }
        if (log.thread_attributes) |state| {
            for (state.attributes[0..state.count]) |attribute| {
                try object.put(arena, attribute.key, .{ .string = attribute.value.stringValue });
            }
        }
        for (log.attributes) |attribute| {
            try object.put(arena, attribute.key, .{ .string = attribute.value.stringValue });
        }
        log_values[index] = .{ .object = object };
        built += 1;
    }
    return std.json.Stringify.valueAlloc(arena, log_values, .{});
}

//
// Builds the OTLP metric for one point: the point's name, description, unit and kind, with the
// point as its only data point. Each point is its own metric entry, which the receiver adds to
// the series with the same name and attributes.
//
pub fn buildMetric(arena: std.mem.Allocator, metricPoint: MetricPoint, global: []const KeyValue) !Metric {
    const now_text = try std.fmt.allocPrint(arena, "{d}", .{metricPoint.time_unix_nano});
    errdefer arena.free(now_text);
    const start_text = try std.fmt.allocPrint(arena, "{d}", .{metricPoint.time_unix_nano - 5_000_000});
    errdefer arena.free(start_text);
    const value_text = try std.fmt.allocPrint(arena, "{d}", .{metricPoint.value});
    errdefer arena.free(value_text);
    const dataPoints = try arena.alloc(DataPoint, 1);
    errdefer arena.free(dataPoints);
    const attributes = try mergeAttributes(arena, global, metricPoint.thread_attributes, metricPoint.attributes);
    errdefer arena.free(attributes);
    dataPoints[0] = .{
        .attributes = attributes,
        .startTimeUnixNano = start_text,
        .timeUnixNano = now_text,
        .asInt = value_text,
    };
    switch (metricPoint.kind) {
        .gauge => return .{
            .name = metricPoint.name,
            .description = metricPoint.description,
            .unit = metricPoint.unit,
            .gauge = .{
                .dataPoints = dataPoints,
            },
        },
        .sum => return .{
            .name = metricPoint.name,
            .description = metricPoint.description,
            .unit = metricPoint.unit,
            .sum = .{
                .aggregationTemporality = 2,
                .isMonotonic = true,
                .dataPoints = dataPoints,
            },
        },
    }
}

//
// Frees a metric that buildMetric made: its data points and the strings and attributes of each. A
// caller with an arena need not call this, because the arena frees it all when it is reset.
//
pub fn freeMetric(allocator: std.mem.Allocator, metric: Metric) void {
    var data_points: []const DataPoint = undefined;
    if (metric.gauge) |gauge| {
        data_points = gauge.dataPoints;
    } else {
        data_points = metric.sum.?.dataPoints;
    }
    for (data_points) |point| {
        allocator.free(point.attributes);
        allocator.free(point.startTimeUnixNano);
        allocator.free(point.timeUnixNano);
        allocator.free(point.asInt);
    }
    allocator.free(data_points);
}

//
// Builds the OTLP JSON payload for a batch of metric points, one metric entry per point and in
// the order the points were emitted.
//
pub fn buildMetricPayload(arena: std.mem.Allocator, metricPoints: []const MetricPoint, global: []const KeyValue) ![]const u8 {
    const metrics = try arena.alloc(Metric, metricPoints.len);
    var built: usize = 0;
    defer {
        for (metrics[0..built]) |metric| {
            freeMetric(arena, metric);
        }
        arena.free(metrics);
    }
    for (metricPoints, 0..) |metricPoint, index| {
        metrics[index] = try buildMetric(arena, metricPoint, global);
        built += 1;
    }
    const request = MetricRequest{
        .resourceMetrics = &.{
            .{
                .resource = service_resource,
                .scopeMetrics = &.{
                    .{
                        .scope = telemetry_scope,
                        .metrics = metrics,
                    },
                },
            },
        },
    };
    return std.json.Stringify.valueAlloc(arena, request, .{ .emit_null_optional_fields = false });
}

//
// Builds the OTLP JSON payload for a batch of spans.
//
pub fn buildTracePayload(arena: std.mem.Allocator, spanItems: []const SpanItem, global: []const KeyValue) ![]const u8 {
    const spans = try arena.alloc(Span, spanItems.len);
    var built: usize = 0;
    defer {
        for (spans[0..built]) |span| {
            arena.free(span.startTimeUnixNano);
            arena.free(span.endTimeUnixNano);
            arena.free(span.attributes);
        }
        arena.free(spans);
    }
    for (spanItems, 0..) |*spanItem, index| {
        const start_text = try std.fmt.allocPrint(arena, "{d}", .{spanItem.start_time_unix_nano});
        errdefer arena.free(start_text);
        const end_text = try std.fmt.allocPrint(arena, "{d}", .{spanItem.end_time_unix_nano});
        errdefer arena.free(end_text);
        const attributes = try mergeAttributes(arena, global, spanItem.thread_attributes, spanItem.attributes);
        errdefer arena.free(attributes);
        const parent_span_id: ?[]const u8 = if (spanItem.parent_span_id) |*parent| parent else null;
        spans[index] = .{
            .traceId = &spanItem.trace_id,
            .spanId = &spanItem.span_id,
            .parentSpanId = parent_span_id,
            .name = spanItem.name,
            .kind = spanItem.kind,
            .startTimeUnixNano = start_text,
            .endTimeUnixNano = end_text,
            .attributes = attributes,
            .status = .{
                .code = spanItem.status_code,
            },
        };
        built += 1;
    }
    const request = TraceRequest{
        .resourceSpans = &.{
            .{
                .resource = service_resource,
                .scopeSpans = &.{
                    .{
                        .scope = telemetry_scope,
                        .spans = spans,
                    },
                },
            },
        },
    };
    return std.json.Stringify.valueAlloc(arena, request, .{ .emit_null_optional_fields = false });
}

//
// Generates a new random id of `size` bytes, as hex.
//
pub fn newId(comptime size: usize, io: std.Io) [size * 2]u8 {
    var bytes: [size]u8 = undefined;
    io.random(&bytes);
    return std.fmt.bytesToHex(bytes, .lower);
}

test {
    _ = @import("telemetry.test.zig");
}
