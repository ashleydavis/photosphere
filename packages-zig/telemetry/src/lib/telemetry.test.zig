//
// Tests for telemetry.zig. The network is replaced by a mock sender.
//

const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("telemetry.zig");

// The error the test handler last received.
var test_error: ?anyerror = null;

// How many payloads the mock sender received.
var send_count: usize = 0;


// The URL the mock sender last received.
var last_url: []const u8 = "";

// A copy of the last payload, because the batch's arena is reset after sending.
var payload_buffer: [4096]u8 = undefined;

// How many bytes of the last payload were copied.
var payload_len: usize = 0;

// Guards the send gate.
var gate_mutex: std.Io.Mutex = .init;

// Wakes a sender blocked on the gate.
var gate_condition: std.Io.Condition = .init;

// Whether sends may proceed.
var gate_open = true;

// Reports errors into `test_error`.
fn test_error_handler(io: std.Io, err: anyerror) void {
    _ = io;
    test_error = err;
}

// Copies the payload and counts the send, without using the network.
fn mock_send(io: std.Io, allocator: std.mem.Allocator, url: [:0]const u8, payload: []const u8) void {
    _ = allocator;
    _ = io;
    last_url = url;
    payload_len = @min(payload.len, payload_buffer.len);
    @memcpy(payload_buffer[0..payload_len], payload[0..payload_len]);
    send_count += 1;
}

// Blocks while the gate is closed, then copies the payload.
fn gated_mock_send(io: std.Io, allocator: std.mem.Allocator, url: [:0]const u8, payload: []const u8) void {
    gate_mutex.lockUncancelable(io);
    while (!gate_open) {
        gate_condition.waitUncancelable(io, &gate_mutex);
    }
    gate_mutex.unlock(io);
    mock_send(io, allocator, url, payload);
}

// Opens the send gate and wakes the sender.
fn open_gate(io: std.Io) void {
    gate_mutex.lockUncancelable(io);
    gate_open = true;
    gate_condition.broadcast(io);
    gate_mutex.unlock(io);
}

// The payload the mock sender last copied.
fn copied_payload() []const u8 {
    return payload_buffer[0..payload_len];
}

// The attributes the tests use.
const test_attributes = [_]telemetry.KeyValue{
    .{
        .key = "environment",
        .value = .{
            .stringValue = "test",
        },
    },
};

// Span details for the tests.
fn test_span_details() telemetry.SpanDetails {
    return .{
        .name = "span",
        .kind = 1,
        .attributes = &test_attributes,
    };
}

// Clears the recorder and the gate, and points the module at the mock sender.
fn reset_test_state() void {
    telemetry.sender = mock_send;
    test_error = null;
    send_count = 0;
    last_url = "";
    payload_len = 0;
    gate_open = true;
}

test "newId returns hex ids of the requested size" {
    // Method: generate ids of two sizes and check their length and characters.
    const io = std.testing.io;
    const short_id = telemetry.newId(8, io);
    const long_id = telemetry.newId(16, io);
    try std.testing.expectEqual(@as(usize, 16), short_id.len);
    try std.testing.expectEqual(@as(usize, 32), long_id.len);
    for (short_id) |character| {
        try std.testing.expect(std.ascii.isHex(character));
    }
}

test "a global attribute is on every signal" {
    // Method: set a global attribute, send a log, and check it is in the payload.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.setGlobalAttribute(io, "global-key", "global-value");
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"global-key\":\"global-value\"") != null);
}

test "a thread attribute is on this thread's signals" {
    // Method: set a thread attribute, send a log, and check it is in the payload.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.setThreadAttribute(io, "thread-key", "thread-value");
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"thread-key\":\"thread-value\"") != null);
}

test "startSpan without startTrace starts a trace" {
    // Method: start a span before any trace exists and check the payload has a trace id.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"traceId\":\"") != null);
}

test "a log payload carries the message and the attributes" {
    // Method: send one log through the mock sender and inspect the payload.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &test_attributes,
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"message\":\"hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"environment\":\"test\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, last_url, "/"));
}

test "a log message is copied, so the caller may change its memory before the batch is sent" {
    // Method: emit a log from a buffer, overwrite the buffer, send the batch and check the payload holds the original message.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var message_buffer = "original message".*;
    telemetry.emitLog(io, .{
        .level = "info",
        .message = &message_buffer,
        .attributes = &.{},
    });
    @memset(&message_buffer, 'x');
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"message\":\"original message\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "xxxx") == null);
}

test "a metric payload carries the value and the attributes" {
    // Method: send one metric point through the mock sender and inspect the payload.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitMetric(io, .{
        .name = "test.requests",
        .description = "Requests in a test",
        .unit = "1",
        .kind = .sum,
        .value = 7,
        .attributes = &test_attributes,
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"asInt\":\"7\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"key\":\"environment\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"stringValue\":\"test\"") != null);
    try std.testing.expect(std.mem.endsWith(u8, last_url, "/v1/metrics"));
}

test "a root span payload has no parent" {
    // Method: send one root span and check its fields and missing parent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"name\":\"span\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"key\":\"environment\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"parentSpanId\"") == null);
    try std.testing.expect(std.mem.endsWith(u8, last_url, "/v1/traces"));
}

test "a child span payload names its parent" {
    // Method: send a root and a child and check the child's parent is set.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    _ = telemetry.startSpan(io, test_span_details());
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"parentSpanId\"") != null);
}

test "a span ended after telemetry is turned off is dropped and is not the parent of the next span" {
    // Method: open a span, turn telemetry off and end it, turn telemetry on and send one span, and check it has no parent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.deinitTelemetry(io);
    telemetry.endSpan(io, .success);
    try std.testing.expectEqual(@as(usize, 0), send_count);
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(?anyerror, null), test_error);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"parentSpanId\"") == null);
}

test "endSpan without an open span reports underflow" {
    // Method: close a span when none is open and check the reported error.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.endSpan(io, .success);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(?anyerror, error.SpanStackUnderflow), test_error);
}

test "startSpan past the maximum depth reports overflow" {
    // Method: open the maximum number of spans, open one more, and check the error.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var index: usize = 0;
    while (index < 128) : (index += 1) {
        _ = telemetry.startSpan(io, test_span_details());
    }
    _ = telemetry.startSpan(io, test_span_details());
    try std.testing.expectEqual(@as(?anyerror, error.SpanStackOverflow), test_error);
    var closed: usize = 0;
    while (closed < 128) : (closed += 1) {
        telemetry.endSpan(io, .success);
    }
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
}

test "a full submit queue drops a batch and reports it" {
    // Method: hold the sender on the gate, fill the submit queues, and check the drop.
    const io = std.testing.io;
    reset_test_state();
    gate_mutex.lockUncancelable(io);
    gate_open = false;
    gate_mutex.unlock(io);
    telemetry.sender = gated_mock_send;
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var emitted: usize = 0;
    while (test_error == null and emitted < 200_000) : (emitted += 1) {
        telemetry.emitLog(io, .{
            .level = "info",
            .message = "hello",
            .attributes = &test_attributes,
        });
    }
    open_gate(io);
    try std.testing.expectEqual(@as(?anyerror, error.SubmitQueueFull), test_error);
    telemetry.deinitTelemetry(io);
}

test "sendOverHttp reports an error for an unparsable URL" {
    // Method: send to a string that is not a URL and check the reported error.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    telemetry.sendOverHttp(io, arena_state.allocator(), "not a url", "payload");
    telemetry.deinitTelemetry(io);
    try std.testing.expect(test_error != null);
}

test "a module that was never initialised sends nothing and reports nothing" {
    // Method: leave telemetry uninitialised, use every entry point, and check nothing is sent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.deinitTelemetry(io);
    try std.testing.expect(!telemetry.isEnabled());
    telemetry.setGlobalAttribute(io, "global-key", "global-value");
    telemetry.setThreadAttribute(io, "thread-key", "thread-value");
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &test_attributes,
    });
    telemetry.emitMetric(io, .{
        .name = "test.requests",
        .description = "Requests in a test",
        .unit = "1",
        .kind = .sum,
        .value = 7,
        .attributes = &test_attributes,
    });
    const span_id = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 0), send_count);
    try std.testing.expectEqual(@as(?anyerror, null), test_error);
    try std.testing.expectEqual(std.mem.zeroes([16]u8), span_id);
}

// Counts how many times needle occurs in haystack.
fn count_occurrences(haystack: []const u8, needle: []const u8) usize {
    return std.mem.count(u8, haystack, needle);
}

// Sends one gauge point, one sum point and one more gauge point of the first gauge's name.
fn emit_mixed_metrics(io: std.Io) void {
    telemetry.emitMetric(io, .{
        .name = "test.depth",
        .description = "Depth in a test",
        .unit = "1",
        .kind = .gauge,
        .value = 3,
        .attributes = &.{},
    });
    telemetry.emitMetric(io, .{
        .name = "test.requests",
        .description = "Requests in a test",
        .unit = "1",
        .kind = .sum,
        .value = 4,
        .attributes = &.{},
    });
    telemetry.emitMetric(io, .{
        .name = "test.depth",
        .description = "Depth in a test",
        .unit = "1",
        .kind = .gauge,
        .value = 2,
        .attributes = &.{},
    });
}

test "a gauge metric payload holds a gauge and no sum" {
    // Method: send one gauge point and check it is reported as a gauge with its metadata.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitMetric(io, .{
        .name = "test.depth",
        .description = "Depth in a test",
        .unit = "By",
        .kind = .gauge,
        .value = 12,
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"name\":\"test.depth\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"description\":\"Depth in a test\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"unit\":\"By\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"gauge\":{\"dataPoints\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"asInt\":\"12\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"sum\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"isMonotonic\"") == null);
}

test "a sum metric payload is cumulative and monotonic" {
    // Method: send one sum point and check it is reported as a cumulative monotonic sum.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitMetric(io, .{
        .name = "test.requests",
        .description = "Requests in a test",
        .unit = "1",
        .kind = .sum,
        .value = 5,
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"name\":\"test.requests\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"aggregationTemporality\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"isMonotonic\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"gauge\"") == null);
}

test "every point is sent as its own metric in one request" {
    // Method: interleave two metrics and check each point is a metric entry in emit order.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    emit_mixed_metrics(io);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expectEqual(@as(usize, 2), count_occurrences(copied_payload(), "\"name\":\"test.depth\""));
    try std.testing.expectEqual(@as(usize, 1), count_occurrences(copied_payload(), "\"name\":\"test.requests\""));
    try std.testing.expectEqual(@as(usize, 3), count_occurrences(copied_payload(), "\"asInt\""));
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"asInt\":\"3\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"asInt\":\"2\"") != null);
}

test "one name with two kinds is sent as two metrics" {
    // Method: send a gauge and a sum with the same name and check both metrics are listed.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitMetric(io, .{
        .name = "test.both",
        .description = "Both kinds",
        .unit = "1",
        .kind = .gauge,
        .value = 1,
        .attributes = &.{},
    });
    telemetry.emitMetric(io, .{
        .name = "test.both",
        .description = "Both kinds",
        .unit = "1",
        .kind = .sum,
        .value = 2,
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 2), count_occurrences(copied_payload(), "\"name\":\"test.both\""));
    try std.testing.expectEqual(@as(usize, 1), count_occurrences(copied_payload(), "\"gauge\""));
    try std.testing.expectEqual(@as(usize, 1), count_occurrences(copied_payload(), "\"sum\""));
}

test "setting a global attribute twice keeps the latest value" {
    // Method: set one key twice, send a log, and check only the second value is sent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.setGlobalAttribute(io, "replaced-key", "first-value");
    telemetry.setGlobalAttribute(io, "replaced-key", "second-value");
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"replaced-key\":\"second-value\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "first-value") == null);
}

// Sets one more thread attribute than a set holds, on a thread of its own so the attributes
// go away with the thread.
fn fill_thread_attributes(io: std.Io) void {
    var index: usize = 0;
    var key_buffer: [16]u8 = undefined;
    while (index < 65) : (index += 1) {
        const key = std.fmt.bufPrint(&key_buffer, "key-{d}", .{index}) catch unreachable;
        telemetry.setThreadAttribute(io, key, "value");
    }
}

test "a full attribute set reports that it is full" {
    // Method: set 65 distinct attributes on a new thread and check the last one is refused.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    const thread = try std.Thread.spawn(.{}, fill_thread_attributes, .{io});
    thread.join();
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(?anyerror, error.AttributesFull), test_error);
}

// How many errors the out of memory tests reported.
var reported_errors: usize = 0;

// The allocator the out of memory tests give to the module. It sits on the page allocator
// because the module keeps some allocations for the life of the program, which the testing
// allocator would report as leaks.
var failing_allocator: std.testing.FailingAllocator = undefined;

// Counts every reported error.
fn counting_error_handler(io: std.Io, err: anyerror) void {
    _ = io;
    std.debug.assert(@errorName(err).len > 0);
    reported_errors += 1;
}

// Returns an allocator that fails from the allocation numbered fail_index onwards.
fn fail_allocations_from(fail_index: usize) std.mem.Allocator {
    failing_allocator = std.testing.FailingAllocator.init(std.heap.page_allocator, .{
        .fail_index = fail_index,
    });
    return failing_allocator.allocator();
}

test "initTelemetry reports every queue it cannot allocate" {
    // Method: fail each of the six queue allocations in turn, then let all succeed.
    const io = std.testing.io;
    var fail_index: usize = 0;
    while (fail_index < 6) : (fail_index += 1) {
        reset_test_state();
        reported_errors = 0;
        const failing = fail_allocations_from(fail_index);
        telemetry.initTelemetry(io, failing, counting_error_handler);
        try std.testing.expect(!telemetry.isEnabled());
        try std.testing.expectEqual(@as(usize, 1), reported_errors);
    }
    reset_test_state();
    const failing = fail_allocations_from(6);
    telemetry.initTelemetry(io, failing, counting_error_handler);
    try std.testing.expect(telemetry.isEnabled());
    telemetry.deinitTelemetry(io);
    reset_test_state();
}

// Uses every signal, and every attribute layer, on a new thread so the thread's own state is
// allocated under the failing allocator.
fn use_every_signal(io: std.Io) void {
    telemetry.setGlobalAttribute(io, "oom-global", "value");
    telemetry.setThreadAttribute(io, "oom-thread", "value");
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &test_attributes,
    });
    telemetry.emitMetric(io, .{
        .name = "test.requests",
        .description = "Requests in a test",
        .unit = "1",
        .kind = .sum,
        .value = 1,
        .attributes = &test_attributes,
    });
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
}

test "every allocation failure is reported and none is fatal" {
    // Method: fail from each allocation number in turn while a new thread uses every signal.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.setGlobalAttribute(io, "oom-global", "value");
    telemetry.deinitTelemetry(io);
    var reported_total: usize = 0;
    var fail_index: usize = 0;
    while (fail_index < 40) : (fail_index += 1) {
        reset_test_state();
        reported_errors = 0;
        const failing = fail_allocations_from(fail_index);
        telemetry.initTelemetry(io, failing, counting_error_handler);
        if (telemetry.isEnabled()) {
            const thread = try std.Thread.spawn(.{}, use_every_signal, .{io});
            thread.join();
            telemetry.deinitTelemetry(io);
        }
        try std.testing.expect(!telemetry.isEnabled());
        reported_total += reported_errors;
    }
    reset_test_state();
    try std.testing.expect(reported_total > 0);
}

test "initTelemetry reports a sender thread that cannot start" {
    // Method: lower the process limit to zero threads, start telemetry and check the error.
    if (comptime builtin.os.tag != .linux) {
        return error.SkipZigTest;
    }
    const io = std.testing.io;
    reset_test_state();
    const original = try std.posix.getrlimit(.NPROC);
    try std.posix.setrlimit(.NPROC, .{
        .cur = 0,
        .max = original.max,
    });
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    try std.posix.setrlimit(.NPROC, original);
    // The C library is linked, so a thread is started with pthread_create, whose EAGAIN is SystemResources.
    try std.testing.expectEqual(@as(?anyerror, error.SystemResources), test_error);
    try std.testing.expect(!telemetry.isEnabled());
}

// What the test server saw of the one request it served.
var served_method: std.http.Method = .GET;

// Whether the target the test server saw is the one the test sent to.
var served_target_matches = false;

// Whether the test server saw an authorization header.
var served_has_authorization = false;

// Serves one HTTP request with an empty 200 response and records what it saw.
fn serve_one_request(io: std.Io, server: *std.Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var read_buffer: [4096]u8 = undefined;
    var write_buffer: [1024]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buffer);
    var stream_writer = stream.writer(io, &write_buffer);
    var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    var request = try http_server.receiveHead();
    served_method = request.head.method;
    served_target_matches = std.mem.eql(u8, request.head.target, "/v1/metrics");
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
            served_has_authorization = true;
        }
    }
    try request.respond("", .{
        .status = .ok,
    });
}

test "sendOverHttp posts the payload with the token" {
    // Method: serve one request on a free local port and send a payload to it.
    const io = std.testing.io;
    reset_test_state();
    served_has_authorization = false;
    served_target_matches = false;
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const thread = try std.Thread.spawn(.{}, serve_one_request, .{ io, &server });
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrintZ(&url_buffer, "http://127.0.0.1:{d}/v1/metrics", .{server.socket.address.getPort()});
    telemetry.sendOverHttp(io, arena_state.allocator(), url, "payload");
    thread.join();
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(std.http.Method.POST, served_method);
    try std.testing.expect(served_target_matches);
    try std.testing.expect(served_has_authorization);
    try std.testing.expectEqual(@as(?anyerror, null), test_error);
}

// Direct tests of each function below this line.

// An arena over the testing allocator, so a function that leaks fails its test.
fn test_arena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(std.testing.allocator);
}

// Returns the member of a JSON object, or an error naming the member that is missing.
fn json_field(value: std.json.Value, name: []const u8) !std.json.Value {
    return value.object.get(name) orelse error.MissingJsonMember;
}

// Parses payload text into JSON values owned by the arena.
fn parse_json(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
}

// Returns the metric entries of an OTLP metric payload.
fn metric_entries(root: std.json.Value) ![]std.json.Value {
    const resource = (try json_field(root, "resourceMetrics")).array.items[0];
    const scope = (try json_field(resource, "scopeMetrics")).array.items[0];
    return (try json_field(scope, "metrics")).array.items;
}

// Returns the span entries of an OTLP trace payload.
fn span_entries(root: std.json.Value) ![]std.json.Value {
    const resource = (try json_field(root, "resourceSpans")).array.items[0];
    const scope = (try json_field(resource, "scopeSpans")).array.items[0];
    return (try json_field(scope, "spans")).array.items;
}

// Makes one string attribute.
fn make_attribute(key: []const u8, value: []const u8) telemetry.KeyValue {
    return .{
        .key = key,
        .value = .{
            .stringValue = value,
        },
    };
}

// A metric point for the direct tests.
fn test_metric_point(kind: telemetry.MetricKind, thread_attributes: ?*telemetry.AttributeState) telemetry.MetricPoint {
    return .{
        .name = "direct.metric",
        .description = "A direct test metric",
        .unit = "By",
        .kind = kind,
        .time_unix_nano = 1_700_000_000_000_000_000,
        .value = 9,
        .attributes = &test_attributes,
        .thread_attributes = thread_attributes,
    };
}

test "isEnabled follows initTelemetry and deinitTelemetry" {
    // Method: read the flag before init, after init, after deinit and after a second deinit.
    const io = std.testing.io;
    reset_test_state();
    try std.testing.expect(!telemetry.isEnabled());
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    try std.testing.expect(telemetry.isEnabled());
    telemetry.deinitTelemetry(io);
    try std.testing.expect(!telemetry.isEnabled());
    telemetry.deinitTelemetry(io);
    try std.testing.expect(!telemetry.isEnabled());
}

test "newId returns different lowercase hex ids" {
    // Method: generate two ids and check they differ and use only lowercase hex digits.
    const io = std.testing.io;
    const first = telemetry.newId(16, io);
    const second = telemetry.newId(16, io);
    try std.testing.expect(!std.mem.eql(u8, &first, &second));
    for (first) |character| {
        try std.testing.expect(std.ascii.isDigit(character) or (character >= 'a' and character <= 'f'));
    }
}

test "allocateAttributes copies the keys and the values" {
    // Method: copy one attribute and check the copy holds equal text at other addresses.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const copied = try telemetry.allocateAttributes(arena_state.allocator(), &test_attributes);
    try std.testing.expectEqual(@as(usize, 1), copied.len);
    try std.testing.expectEqualStrings("environment", copied[0].key);
    try std.testing.expectEqualStrings("test", copied[0].value.stringValue);
    try std.testing.expect(copied[0].key.ptr != test_attributes[0].key.ptr);
    try std.testing.expect(copied[0].value.stringValue.ptr != test_attributes[0].value.stringValue.ptr);
}

test "allocateAttributes of no attributes is empty" {
    // Method: copy an empty list and check the result is empty.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const copied = try telemetry.allocateAttributes(arena_state.allocator(), &.{});
    try std.testing.expectEqual(@as(usize, 0), copied.len);
}

// Copies the test attributes into an arena over the given allocator.
fn allocate_attributes_with(allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try telemetry.allocateAttributes(arena_state.allocator(), &test_attributes);
}

test "allocateAttributes returns the allocation failure" {
    // Method: fail each allocation in turn and check the error is returned and nothing leaks.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocate_attributes_with, .{});
}

test "mergeAttributes puts global first, then thread, then item" {
    // Method: merge one attribute from each layer and check the order.
    var arena_state = test_arena();
    defer arena_state.deinit();
    var thread_state: telemetry.AttributeState = .{};
    thread_state.attributes[0] = make_attribute("thread-key", "thread-value");
    thread_state.count = 1;
    const global = [_]telemetry.KeyValue{make_attribute("global-key", "global-value")};
    const item = [_]telemetry.KeyValue{make_attribute("item-key", "item-value")};
    const merged = try telemetry.mergeAttributes(arena_state.allocator(), &global, &thread_state, &item);
    try std.testing.expectEqual(@as(usize, 3), merged.len);
    try std.testing.expectEqualStrings("global-key", merged[0].key);
    try std.testing.expectEqualStrings("thread-key", merged[1].key);
    try std.testing.expectEqualStrings("item-key", merged[2].key);
}

test "mergeAttributes without a thread set merges global and item" {
    // Method: merge with a null thread set and check only global and item attributes remain.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const global = [_]telemetry.KeyValue{make_attribute("global-key", "global-value")};
    const merged = try telemetry.mergeAttributes(arena_state.allocator(), &global, null, &test_attributes);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expectEqualStrings("global-key", merged[0].key);
    try std.testing.expectEqualStrings("environment", merged[1].key);
}

test "mergeAttributes of nothing is empty" {
    // Method: merge three empty layers and check the result is empty.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const merged = try telemetry.mergeAttributes(arena_state.allocator(), &.{}, null, &.{});
    try std.testing.expectEqual(@as(usize, 0), merged.len);
}

// Merges one attribute from each layer into an arena over the given allocator.
fn merge_attributes_with(allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try telemetry.mergeAttributes(arena_state.allocator(), &test_attributes, null, &test_attributes);
}

test "mergeAttributes returns the allocation failure" {
    // Method: fail each allocation in turn and check the error is returned and nothing leaks.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, merge_attributes_with, .{});
}

test "setAttribute adds an attribute" {
    // Method: add two keys to an empty set and check both are stored in order.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var state: telemetry.AttributeState = .{};
    telemetry.setAttribute(io, &state, "first", "one");
    telemetry.setAttribute(io, &state, "second", "two");
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 2), state.count);
    try std.testing.expectEqualStrings("first", state.attributes[0].key);
    try std.testing.expectEqualStrings("two", state.attributes[1].value.stringValue);
    try std.testing.expectEqual(@as(?anyerror, null), test_error);
}

test "setAttribute replaces the value of an existing key" {
    // Method: set one key twice and check the set holds one attribute with the second value.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var state: telemetry.AttributeState = .{};
    telemetry.setAttribute(io, &state, "key", "old");
    telemetry.setAttribute(io, &state, "key", "new");
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), state.count);
    try std.testing.expectEqualStrings("new", state.attributes[0].value.stringValue);
}

test "setAttribute reports a full set and keeps the set unchanged" {
    // Method: fill a set, add one more distinct key and check the error and the count.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var state: telemetry.AttributeState = .{};
    var key_buffers: [telemetry.attribute_max + 1][8]u8 = undefined;
    for (&key_buffers, 0..) |*key_buffer, index| {
        const key = try std.fmt.bufPrint(key_buffer, "k{d}", .{index});
        telemetry.setAttribute(io, &state, key, "value");
    }
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(telemetry.attribute_max, state.count);
    try std.testing.expectEqual(@as(?anyerror, error.AttributesFull), test_error);
}

test "buildLogPayload writes each log with its fields and attribute layers" {
    // Method: build two logs and check the fields, the layer order and an item overriding a global.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var thread_state: telemetry.AttributeState = .{};
    thread_state.attributes[0] = make_attribute("thread-key", "thread-value");
    thread_state.count = 1;
    const item_attributes = [_]telemetry.KeyValue{make_attribute("shared", "from-item")};
    const logs = [_]telemetry.Log{
        .{
            .dt = 1_700_000_000_000_000_000,
            .level = "error",
            .message = "first",
            .service = "svc",
            .attributes = &item_attributes,
            .thread_attributes = &thread_state,
        },
        .{
            .dt = 1_700_000_000_000_000_001,
            .level = "info",
            .message = "second",
            .service = "svc",
            .attributes = &.{},
            .thread_attributes = null,
        },
    };
    const global = [_]telemetry.KeyValue{
        make_attribute("global-key", "global-value"),
        make_attribute("shared", "from-global"),
    };
    const payload = try telemetry.buildLogPayload(arena, &logs, &global);
    const root = try parse_json(arena, payload);
    try std.testing.expectEqual(@as(usize, 2), root.array.items.len);
    const first = root.array.items[0];
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000_000_000), (try json_field(first, "dt")).integer);
    try std.testing.expectEqualStrings("error", (try json_field(first, "level")).string);
    try std.testing.expectEqualStrings("first", (try json_field(first, "message")).string);
    try std.testing.expectEqualStrings("svc", (try json_field(first, "service")).string);
    try std.testing.expectEqualStrings("global-value", (try json_field(first, "global-key")).string);
    try std.testing.expectEqualStrings("thread-value", (try json_field(first, "thread-key")).string);
    try std.testing.expectEqualStrings("from-item", (try json_field(first, "shared")).string);
    const second = root.array.items[1];
    try std.testing.expectEqualStrings("second", (try json_field(second, "message")).string);
    try std.testing.expectEqualStrings("from-global", (try json_field(second, "shared")).string);
    try std.testing.expect(second.object.get("thread-key") == null);
}

test "buildLogPayload of no logs is an empty array" {
    // Method: build no logs and check the payload is an empty JSON array.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const payload = try telemetry.buildLogPayload(arena_state.allocator(), &.{}, &.{});
    try std.testing.expectEqualStrings("[]", payload);
}

// Builds a log payload into an arena over the given allocator.
fn build_log_payload_with(allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const logs = [_]telemetry.Log{
        .{
            .dt = 1,
            .level = "info",
            .message = "hello",
            .service = "svc",
            .attributes = &test_attributes,
            .thread_attributes = null,
        },
    };
    _ = try telemetry.buildLogPayload(arena_state.allocator(), &logs, &test_attributes);
}

test "buildLogPayload returns the allocation failure" {
    // Method: fail each allocation in turn and check the error is returned and nothing leaks.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, build_log_payload_with, .{});
}

test "buildMetric builds a gauge with its single data point" {
    // Method: build one gauge point and check the metadata, the kind and the data point.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const metric = try telemetry.buildMetric(arena_state.allocator(), test_metric_point(.gauge, null), &.{});
    try std.testing.expectEqualStrings("direct.metric", metric.name);
    try std.testing.expectEqualStrings("A direct test metric", metric.description);
    try std.testing.expectEqualStrings("By", metric.unit);
    try std.testing.expect(metric.sum == null);
    const data_points = metric.gauge.?.dataPoints;
    try std.testing.expectEqual(@as(usize, 1), data_points.len);
    try std.testing.expectEqualStrings("9", data_points[0].asInt);
    try std.testing.expectEqualStrings("1700000000000000000", data_points[0].timeUnixNano);
    try std.testing.expectEqualStrings("1699999999995000000", data_points[0].startTimeUnixNano);
    try std.testing.expectEqual(@as(usize, 1), data_points[0].attributes.len);
}

test "buildMetric builds a cumulative monotonic sum" {
    // Method: build one sum point and check the sum's fields and that no gauge is set.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const metric = try telemetry.buildMetric(arena_state.allocator(), test_metric_point(.sum, null), &.{});
    try std.testing.expect(metric.gauge == null);
    const sum = metric.sum.?;
    try std.testing.expectEqual(@as(u8, 2), sum.aggregationTemporality);
    try std.testing.expect(sum.isMonotonic);
    try std.testing.expectEqual(@as(usize, 1), sum.dataPoints.len);
    try std.testing.expectEqualStrings("9", sum.dataPoints[0].asInt);
}

test "buildMetric merges global, thread and point attributes in that order" {
    // Method: build a point with an attribute from each layer and check the order.
    var arena_state = test_arena();
    defer arena_state.deinit();
    var thread_state: telemetry.AttributeState = .{};
    thread_state.attributes[0] = make_attribute("thread-key", "thread-value");
    thread_state.count = 1;
    const global = [_]telemetry.KeyValue{make_attribute("global-key", "global-value")};
    const metric = try telemetry.buildMetric(arena_state.allocator(), test_metric_point(.gauge, &thread_state), &global);
    const attributes = metric.gauge.?.dataPoints[0].attributes;
    try std.testing.expectEqual(@as(usize, 3), attributes.len);
    try std.testing.expectEqualStrings("global-key", attributes[0].key);
    try std.testing.expectEqualStrings("thread-key", attributes[1].key);
    try std.testing.expectEqualStrings("environment", attributes[2].key);
}

// Builds one metric into an arena over the given allocator.
fn build_metric_with(allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    _ = try telemetry.buildMetric(arena_state.allocator(), test_metric_point(.sum, null), &test_attributes);
}

test "buildMetric returns the allocation failure" {
    // Method: fail each allocation in turn and check the error is returned and nothing leaks.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, build_metric_with, .{});
}

test "buildMetricPayload lists one metric entry per point in emit order" {
    // Method: build three points and check the entries, their order and the resource.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var first = test_metric_point(.gauge, null);
    first.name = "first.metric";
    var second = test_metric_point(.sum, null);
    second.name = "second.metric";
    var third = test_metric_point(.gauge, null);
    third.name = "first.metric";
    const points = [_]telemetry.MetricPoint{ first, second, third };
    const payload = try telemetry.buildMetricPayload(arena, &points, &.{});
    const root = try parse_json(arena, payload);
    const entries = try metric_entries(root);
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("first.metric", (try json_field(entries[0], "name")).string);
    try std.testing.expectEqualStrings("second.metric", (try json_field(entries[1], "name")).string);
    try std.testing.expectEqualStrings("first.metric", (try json_field(entries[2], "name")).string);
    try std.testing.expect(entries[0].object.get("gauge") != null);
    try std.testing.expect(entries[0].object.get("sum") == null);
    try std.testing.expect(entries[1].object.get("sum") != null);
    try std.testing.expect(entries[1].object.get("gauge") == null);
    const resource = (try json_field(root, "resourceMetrics")).array.items[0];
    const resource_attributes = (try json_field(try json_field(resource, "resource"), "attributes")).array.items;
    try std.testing.expectEqualStrings("service.name", (try json_field(resource_attributes[0], "key")).string);
}

test "buildMetricPayload of no points has no metric entries" {
    // Method: build no points and check the metric list is empty.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const payload = try telemetry.buildMetricPayload(arena, &.{}, &.{});
    const entries = try metric_entries(try parse_json(arena, payload));
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

// Builds a metric payload into an arena over the given allocator.
fn build_metric_payload_with(allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const points = [_]telemetry.MetricPoint{test_metric_point(.gauge, null)};
    _ = try telemetry.buildMetricPayload(arena_state.allocator(), &points, &test_attributes);
}

test "buildMetricPayload returns the allocation failure" {
    // Method: fail each allocation in turn and check the error is returned and nothing leaks.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, build_metric_payload_with, .{});
}

// A span item for the direct tests.
fn test_span_item(span_id: [16]u8, parent_span_id: ?[16]u8) telemetry.SpanItem {
    return .{
        .trace_id = "0123456789abcdef0123456789abcdef".*,
        .span_id = span_id,
        .parent_span_id = parent_span_id,
        .name = "direct-span",
        .kind = 1,
        .start_time_unix_nano = 1_700_000_000_000_000_000,
        .end_time_unix_nano = 1_700_000_000_001_000_000,
        .attributes = &test_attributes,
        .thread_attributes = null,
        .status_code = 2,
    };
}

test "buildTracePayload writes spans with ids, times, status and attributes" {
    // Method: build a root and a child and check the ids, the parent, the times and the status.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root_id = "aaaaaaaaaaaaaaaa".*;
    const child_id = "bbbbbbbbbbbbbbbb".*;
    const items = [_]telemetry.SpanItem{
        test_span_item(root_id, null),
        test_span_item(child_id, root_id),
    };
    const global = [_]telemetry.KeyValue{make_attribute("global-key", "global-value")};
    const payload = try telemetry.buildTracePayload(arena, &items, &global);
    const entries = try span_entries(try parse_json(arena, payload));
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("0123456789abcdef0123456789abcdef", (try json_field(entries[0], "traceId")).string);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaa", (try json_field(entries[0], "spanId")).string);
    try std.testing.expect(entries[0].object.get("parentSpanId") == null);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaa", (try json_field(entries[1], "parentSpanId")).string);
    try std.testing.expectEqualStrings("direct-span", (try json_field(entries[1], "name")).string);
    try std.testing.expectEqual(@as(i64, 1), (try json_field(entries[1], "kind")).integer);
    try std.testing.expectEqualStrings("1700000000000000000", (try json_field(entries[1], "startTimeUnixNano")).string);
    try std.testing.expectEqualStrings("1700000000001000000", (try json_field(entries[1], "endTimeUnixNano")).string);
    try std.testing.expectEqual(@as(i64, 2), (try json_field(try json_field(entries[1], "status"), "code")).integer);
    const attributes = (try json_field(entries[1], "attributes")).array.items;
    try std.testing.expectEqualStrings("global-key", (try json_field(attributes[0], "key")).string);
    try std.testing.expectEqualStrings("environment", (try json_field(attributes[1], "key")).string);
}

test "buildTracePayload of no spans has no span entries" {
    // Method: build no spans and check the span list is empty.
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const payload = try telemetry.buildTracePayload(arena, &.{}, &.{});
    const entries = try span_entries(try parse_json(arena, payload));
    try std.testing.expectEqual(@as(usize, 0), entries.len);
}

// Builds a trace payload into an arena over the given allocator.
fn build_trace_payload_with(allocator: std.mem.Allocator) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const items = [_]telemetry.SpanItem{test_span_item("aaaaaaaaaaaaaaaa".*, null)};
    _ = try telemetry.buildTracePayload(arena_state.allocator(), &items, &test_attributes);
}

test "buildTracePayload returns the allocation failure" {
    // Method: fail each allocation in turn and check the error is returned and nothing leaks.
    try std.testing.checkAllAllocationFailures(std.testing.allocator, build_trace_payload_with, .{});
}

test "initBatch, appendItem and resetBatch manage a batch" {
    // Method: start a batch, append a log, reset it and check the count and the arena.
    var batch = telemetry.initBatch(telemetry.Log, std.testing.allocator);
    defer batch.arena.deinit();
    try std.testing.expectEqual(@as(usize, 0), batch.count);
    const message = try batch.arena.allocator().dupe(u8, "hello");
    telemetry.appendItem(telemetry.Log, &batch, .{
        .dt = 1,
        .level = "info",
        .message = message,
        .service = "svc",
        .attributes = &.{},
        .thread_attributes = null,
    });
    try std.testing.expectEqual(@as(usize, 1), batch.count);
    try std.testing.expectEqualStrings("hello", batch.items[0].message);
    telemetry.resetBatch(telemetry.Log, &batch);
    try std.testing.expectEqual(@as(usize, 0), batch.count);
}

test "destroyBatch frees the batch and its arena" {
    // Method: create a batch with the testing allocator and destroy it; a leak fails the test.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.testing.allocator, test_error_handler);
    const batch = try std.testing.allocator.create(telemetry.Batch(telemetry.Log));
    batch.* = telemetry.initBatch(telemetry.Log, std.testing.allocator);
    _ = try batch.arena.allocator().alloc(u8, 16);
    telemetry.destroyBatch(telemetry.Log, batch);
    telemetry.deinitTelemetry(io);
}

// What a probe thread saw of its own batches and attributes.
const ThreadProbe = struct {
    // Whether acquiring twice returned the same batch.
    same_batch: bool = false,

    // Whether reserving with room left returned the same batch.
    reserve_kept_batch: bool = false,

    // Whether reserving a full batch returned a different, empty batch.
    reserve_replaced_batch: bool = false,

    // Whether acquiring the thread attributes twice returned the same set.
    same_attributes: bool = false,

    // The address of the thread's attribute set.
    attributes_address: usize = 0,

    // Whether the trace id stayed the same while a span was open.
    trace_kept: bool = false,

    // Whether the trace id changed once the span closed.
    trace_renewed: bool = false,
};

// Appends one log to the batch.
fn append_test_log(batch: *telemetry.Batch(telemetry.Log)) void {
    telemetry.appendItem(telemetry.Log, batch, .{
        .dt = 1,
        .level = "info",
        .message = "hello",
        .service = "svc",
        .attributes = &.{},
        .thread_attributes = null,
    });
}

// Uses the thread's batches, which only a thread of its own starts empty.
fn probe_batches(io: std.Io, probe: *ThreadProbe) void {
    const first = telemetry.acquireBatch(telemetry.Log, io).?;
    const second = telemetry.acquireBatch(telemetry.Log, io).?;
    probe.same_batch = first == second;
    append_test_log(first);
    probe.reserve_kept_batch = telemetry.reserveBatch(telemetry.Log, io).? == first;
    while (first.count < first.items.len) {
        append_test_log(first);
    }
    const replacement = telemetry.reserveBatch(telemetry.Log, io).?;
    probe.reserve_replaced_batch = replacement != first and replacement.count == 0;
    telemetry.submitBatch(telemetry.Log, io);
}

test "acquireBatch, reserveBatch and submitBatch manage the thread's batch" {
    // Method: use a new thread's batch until it is full, then check it was replaced and sent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var probe: ThreadProbe = .{};
    const thread = try std.Thread.spawn(.{}, probe_batches, .{ io, &probe });
    thread.join();
    telemetry.deinitTelemetry(io);
    try std.testing.expect(probe.same_batch);
    try std.testing.expect(probe.reserve_kept_batch);
    try std.testing.expect(probe.reserve_replaced_batch);
    try std.testing.expectEqual(@as(usize, 1), send_count);
}

// Submits a batch on a thread that has none.
fn submit_without_batch(io: std.Io) void {
    telemetry.submitBatch(telemetry.Log, io);
}

test "submitBatch with no batch sends nothing" {
    // Method: submit on a thread that has no batch and check nothing is sent or reported.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    const thread = try std.Thread.spawn(.{}, submit_without_batch, .{io});
    thread.join();
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 0), send_count);
    try std.testing.expectEqual(@as(?anyerror, null), test_error);
}

// Reads the thread's attribute set twice.
fn probe_attributes(io: std.Io, probe: *ThreadProbe) void {
    const first = telemetry.acquireThreadAttributes(io).?;
    const second = telemetry.acquireThreadAttributes(io).?;
    probe.same_attributes = first == second;
    probe.attributes_address = @intFromPtr(first);
}

test "acquireThreadAttributes gives each thread one set of its own" {
    // Method: read the set twice on two threads and check each keeps one and they differ.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var first_probe: ThreadProbe = .{};
    var second_probe: ThreadProbe = .{};
    const first_thread = try std.Thread.spawn(.{}, probe_attributes, .{ io, &first_probe });
    first_thread.join();
    const second_thread = try std.Thread.spawn(.{}, probe_attributes, .{ io, &second_probe });
    second_thread.join();
    telemetry.deinitTelemetry(io);
    try std.testing.expect(first_probe.same_attributes);
    try std.testing.expect(second_probe.same_attributes);
    try std.testing.expect(first_probe.attributes_address != second_probe.attributes_address);
}

// Reads the thread's trace id around one span.
fn probe_trace(io: std.Io, probe: *ThreadProbe) void {
    const first = telemetry.traceId(io);
    _ = telemetry.startSpan(io, test_span_details());
    probe.trace_kept = std.mem.eql(u8, &first, &telemetry.traceId(io));
    telemetry.endSpan(io, .success);
    probe.trace_renewed = !std.mem.eql(u8, &first, &telemetry.traceId(io));
    telemetry.flushThread(io);
}

test "traceId is kept while a span is open and renewed after the last closes" {
    // Method: read the id, open a span, close it, and compare the ids.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var probe: ThreadProbe = .{};
    const thread = try std.Thread.spawn(.{}, probe_trace, .{ io, &probe });
    thread.join();
    telemetry.deinitTelemetry(io);
    try std.testing.expect(probe.trace_kept);
    try std.testing.expect(probe.trace_renewed);
}

test "the queues are allocated by init and freed by deinit" {
    // Method: check each queue's length and count while enabled and after deinit.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    try std.testing.expectEqual(telemetry.submitted_max, telemetry.submittedBatches(telemetry.Log).len);
    try std.testing.expectEqual(telemetry.submitted_max, telemetry.sendingBatches(telemetry.Log).len);
    try std.testing.expectEqual(telemetry.submitted_max, telemetry.submittedBatches(telemetry.MetricPoint).len);
    try std.testing.expectEqual(telemetry.submitted_max, telemetry.sendingBatches(telemetry.SpanItem).len);
    try std.testing.expectEqual(@as(usize, 0), telemetry.submittedCount(telemetry.SpanItem).*);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 0), telemetry.submittedBatches(telemetry.Log).len);
    try std.testing.expectEqual(@as(usize, 0), telemetry.sendingBatches(telemetry.MetricPoint).len);
}

test "allocateQueues and freeQueues allocate and free every signal's queues" {
    // Method: allocate and free the queues directly, with the testing allocator to catch leaks.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.testing.allocator, test_error_handler);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(telemetry.allocateQueues(io));
    try std.testing.expectEqual(telemetry.submitted_max, telemetry.submittedBatches(telemetry.MetricPoint).len);
    telemetry.freeQueues();
    try std.testing.expectEqual(@as(usize, 0), telemetry.submittedBatches(telemetry.MetricPoint).len);
}

test "allocateSignalQueues and freeSignalQueues handle one signal" {
    // Method: allocate and free one signal's queues and check the others are untouched.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.testing.allocator, test_error_handler);
    telemetry.deinitTelemetry(io);
    try std.testing.expect(telemetry.allocateSignalQueues(telemetry.SpanItem, io));
    try std.testing.expectEqual(telemetry.submitted_max, telemetry.submittedBatches(telemetry.SpanItem).len);
    try std.testing.expectEqual(@as(usize, 0), telemetry.submittedBatches(telemetry.Log).len);
    telemetry.freeSignalQueues(telemetry.SpanItem);
    try std.testing.expectEqual(@as(usize, 0), telemetry.submittedBatches(telemetry.SpanItem).len);
}

test "flushBuffer sends a batch as one request and resets it" {
    // Method: flush a one-log batch, then the emptied batch, and check one request was sent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    var batch = telemetry.initBatch(telemetry.Log, std.testing.allocator);
    defer batch.arena.deinit();
    append_test_log(&batch);
    telemetry.flushBuffer(telemetry.Log, &batch, io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
    try std.testing.expect(std.mem.endsWith(u8, last_url, "/"));
    try std.testing.expect(std.mem.indexOf(u8, copied_payload(), "\"message\":\"hello\"") != null);
    try std.testing.expectEqual(@as(usize, 0), batch.count);
    telemetry.flushBuffer(telemetry.Log, &batch, io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 1), send_count);
}

test "emitLog sends the level, the message, the service and a time" {
    // Method: send one log and parse the payload.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitLog(io, .{
        .level = "warn",
        .message = "careful",
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    var arena_state = test_arena();
    defer arena_state.deinit();
    const root = try parse_json(arena_state.allocator(), copied_payload());
    const log = root.array.items[0];
    try std.testing.expectEqualStrings("warn", (try json_field(log, "level")).string);
    try std.testing.expectEqualStrings("careful", (try json_field(log, "message")).string);
    try std.testing.expectEqualStrings("telemetry", (try json_field(log, "service")).string);
    try std.testing.expect((try json_field(log, "dt")).integer > 0);
}

test "emitMetric sends the point in emit order with a time" {
    // Method: send three mixed points and check the entries are in emit order.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    emit_mixed_metrics(io);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    var arena_state = test_arena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = try metric_entries(try parse_json(arena, copied_payload()));
    try std.testing.expectEqual(@as(usize, 3), entries.len);
    try std.testing.expectEqualStrings("test.depth", (try json_field(entries[0], "name")).string);
    try std.testing.expectEqualStrings("test.requests", (try json_field(entries[1], "name")).string);
    try std.testing.expectEqualStrings("test.depth", (try json_field(entries[2], "name")).string);
    const first_point = (try json_field(try json_field(entries[0], "gauge"), "dataPoints")).array.items[0];
    try std.testing.expectEqualStrings("3", (try json_field(first_point, "asInt")).string);
    try std.testing.expect((try json_field(first_point, "timeUnixNano")).string.len > 0);
}

test "startSpan and endSpan nest spans in one trace under their own ids" {
    // Method: open a root and a child, close both, and check the returned ids in the payload. A
    // span is queued when it ends, so the child comes first.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    const root_id = telemetry.startSpan(io, test_span_details());
    const child_id = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    var arena_state = test_arena();
    defer arena_state.deinit();
    const entries = try span_entries(try parse_json(arena_state.allocator(), copied_payload()));
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings(&child_id, (try json_field(entries[0], "spanId")).string);
    try std.testing.expectEqualStrings(&root_id, (try json_field(entries[1], "spanId")).string);
    try std.testing.expectEqualStrings(&root_id, (try json_field(entries[0], "parentSpanId")).string);
    try std.testing.expectEqualStrings(
        (try json_field(entries[0], "traceId")).string,
        (try json_field(entries[1], "traceId")).string,
    );
}

test "startSpan reads the start time and endSpan reads the end time" {
    // Method: read the clock around each call, wait between them, and check the payload's times
    // fall inside the readings.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    const before_start = std.Io.Clock.real.now(io).nanoseconds;
    _ = telemetry.startSpan(io, test_span_details());
    const after_start = std.Io.Clock.real.now(io).nanoseconds;
    try io.sleep(.fromMilliseconds(5), .real);
    const before_end = std.Io.Clock.real.now(io).nanoseconds;
    telemetry.endSpan(io, .success);
    const after_end = std.Io.Clock.real.now(io).nanoseconds;
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    var arena_state = test_arena();
    defer arena_state.deinit();
    const entries = try span_entries(try parse_json(arena_state.allocator(), copied_payload()));
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const start = try std.fmt.parseInt(i96, (try json_field(entries[0], "startTimeUnixNano")).string, 10);
    const end = try std.fmt.parseInt(i96, (try json_field(entries[0], "endTimeUnixNano")).string, 10);
    try std.testing.expect(before_start <= start);
    try std.testing.expect(start <= after_start);
    try std.testing.expect(before_end <= end);
    try std.testing.expect(end <= after_end);
}

test "endSpan sends the status it is given" {
    // Method: end a child with failure and its root with success, and check each status in the
    // payload.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    _ = telemetry.startSpan(io, test_span_details());
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .failure);
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    var arena_state = test_arena();
    defer arena_state.deinit();
    const entries = try span_entries(try parse_json(arena_state.allocator(), copied_payload()));
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    const child_status = try json_field(entries[0], "status");
    const root_status = try json_field(entries[1], "status");
    try std.testing.expectEqual(@as(i64, 2), (try json_field(child_status, "code")).integer);
    try std.testing.expectEqual(@as(i64, 1), (try json_field(root_status, "code")).integer);
}

test "setThreadAttribute and setGlobalAttribute keep their layers apart" {
    // Method: set a global and a thread attribute and check both reach the payload under their keys.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.setGlobalAttribute(io, "layer-global", "g");
    telemetry.setThreadAttribute(io, "layer-thread", "t");
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &.{},
    });
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    var arena_state = test_arena();
    defer arena_state.deinit();
    const log = (try parse_json(arena_state.allocator(), copied_payload())).array.items[0];
    try std.testing.expectEqualStrings("g", (try json_field(log, "layer-global")).string);
    try std.testing.expectEqualStrings("t", (try json_field(log, "layer-thread")).string);
}

test "the sender sends every batch submitted before deinitTelemetry returns" {
    // Method: submit three signals, deinit, and check one request per signal was sent.
    const io = std.testing.io;
    reset_test_state();
    telemetry.initTelemetry(io, std.heap.page_allocator, test_error_handler);
    telemetry.emitLog(io, .{
        .level = "info",
        .message = "hello",
        .attributes = &.{},
    });
    emit_mixed_metrics(io);
    _ = telemetry.startSpan(io, test_span_details());
    telemetry.endSpan(io, .success);
    telemetry.flushThread(io);
    telemetry.deinitTelemetry(io);
    try std.testing.expectEqual(@as(usize, 3), send_count);
}
