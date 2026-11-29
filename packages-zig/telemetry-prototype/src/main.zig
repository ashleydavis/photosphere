//
// Demonstrates the telemetry module: one worker thread emits the signals and
// the module's sender thread sends them. Every tenth log is an error and one
// span in each trace has an error status.
//

const std = @import("std");
const telemetry = @import("lib/telemetry.zig");

// The attributes every log carries.
const log_attributes = [_]telemetry.KeyValue{
    .{
        .key = "environment",
        .value = .{
            .stringValue = "prototype",
        },
    },
};

// The attributes every metric point carries.
const metric_attributes = [_]telemetry.KeyValue{
    .{
        .key = "route",
        .value = .{
            .stringValue = "/hello",
        },
    },
};

// The attributes every span carries.
const span_attributes = [_]telemetry.KeyValue{
    .{
        .key = "telemetry.sdk.language",
        .value = .{
            .stringValue = "zig",
        },
    },
};

//
// Starts the worker, waits for it, and lets the sender flush.
//
pub fn main(init: std.process.Init) !void {
    const io = init.io;

    telemetry.initTelemetry(io, std.heap.page_allocator, reportError);
    defer telemetry.deinitTelemetry(io);

    telemetry.setGlobalAttribute(io, "e2e-global", "e2e-global-value");

    const test_id = telemetry.newId(8, io);
    std.debug.print("test id: {s}\n", .{test_id});
    telemetry.setGlobalAttribute(io, "test-id", &test_id);

    const thread_ids = [_][]const u8{ "1", "2", "3" };
    var threads: [thread_ids.len]std.Thread = undefined;
    for (thread_ids, 0..) |thread_id, index| {
        threads[index] = try std.Thread.spawn(.{}, emitTelemetry, .{ io, thread_id });
    }
    for (&threads) |*thread| {
        thread.join();
    }
}

//
// Emits 100 logs, 100 sum points, 100 gauge points and 10 traces of 10 spans.
//
fn emitTelemetry(io: std.Io, thread_id: []const u8) void {
    telemetry.setThreadAttribute(io, "thread-id", thread_id);

    var log_index: usize = 0;
    while (log_index < 100) : (log_index += 1) {
        const is_error = log_index % 10 == 0;
        const level: []const u8 = if (is_error) "error" else "info";
        const message: []const u8 = if (is_error) "error log from the Zig telemetry prototype" else "log from the Zig telemetry prototype";
        telemetry.emitLog(io, .{
            .level = level,
            .message = message,
            .attributes = &log_attributes,
        });
    }
    std.debug.print("logs: 100 emitted\n", .{});

    var metric_index: usize = 0;
    while (metric_index < 100) : (metric_index += 1) {
        telemetry.emitMetric(io, .{
            .name = "telemetry_prototype.requests",
            .description = "Requests handled by the prototype",
            .unit = "1",
            .kind = .sum,
            .value = @intCast(metric_index + 1),
            .attributes = &metric_attributes,
        });
        telemetry.emitMetric(io, .{
            .name = "telemetry_prototype.queue_depth",
            .description = "Items waiting in the prototype's queue",
            .unit = "1",
            .kind = .gauge,
            .value = @intCast((metric_index * 7) % 50),
            .attributes = &metric_attributes,
        });
    }
    std.debug.print("sum metrics: 100 emitted\n", .{});
    std.debug.print("gauge metrics: 100 emitted\n", .{});

    var trace_index: usize = 0;
    while (trace_index < 10) : (trace_index += 1) {
        const now = std.Io.Clock.real.now(io).nanoseconds;
        _ = telemetry.startSpan(io, .{
            .name = "telemetry-prototype-trace",
            .kind = 1,
            .start_time_unix_nano = now,
            .end_time_unix_nano = now + 5_000_000,
            .attributes = &span_attributes,
            .status_code = 1,
        });

        var child_index: usize = 1;
        while (child_index < 10) : (child_index += 1) {
            const is_error = child_index == 9;
            _ = telemetry.startSpan(io, .{
                .name = if (is_error) "telemetry-prototype-error-span" else "telemetry-prototype-span",
                .kind = 1,
                .start_time_unix_nano = now,
                .end_time_unix_nano = now + 1_000_000,
                .attributes = &span_attributes,
                .status_code = if (is_error) 2 else 1,
            });
            telemetry.endSpan(io);
        }
        telemetry.endSpan(io);
    }
    std.debug.print("traces: 10 traces of 10 spans emitted\n", .{});

    telemetry.flushThread(io);
}

//
// Reports an error to stderr.
//
fn reportError(io: std.Io, err: anyerror) void {
    var message_buffer: [128]u8 = undefined;
    const message = std.fmt.bufPrint(&message_buffer, "error: {s}\n", .{@errorName(err)}) catch "error\n";
    std.Io.File.stderr().writeStreamingAll(io, message) catch {};
}
