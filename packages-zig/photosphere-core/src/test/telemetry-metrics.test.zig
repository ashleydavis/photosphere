const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("telemetry-prototype").telemetry;
const logging = @import("photosphere-core").logging;
const telemetry_metrics = @import("photosphere-core").telemetry_metrics;

const Metric = telemetry_metrics.Metric;

// How many metrics there are, which is every number from 0 up to the last metric's.
const metric_count = @typeInfo(Metric).@"enum".fields.len;

// Whether the test's sender has received a payload holding the metric of the same number.
var metrics_sent = [_]bool{false} ** metric_count;

// Whether the test's sender has received a payload with the platform attribute.
var platform_sent = false;

//
// The test's sender: notes which metrics a payload holds.
//
fn recordMetricSend(io: std.Io, allocator: std.mem.Allocator, url: [:0]const u8, payload: []const u8) void {
    _ = io;
    _ = allocator;
    _ = url;
    for (0..metric_count) |number| {
        const metric: Metric = @enumFromInt(number);
        if (std.mem.indexOf(u8, payload, telemetry_metrics.metricDetails(metric, 0).name) != null) {
            metrics_sent[number] = true;
        }
    }
    if (std.mem.indexOf(u8, payload, "\"platform\"") != null) {
        platform_sent = true;
    }
}

//
// Forgets what the sender received.
//
fn resetSent() void {
    metrics_sent = [_]bool{false} ** metric_count;
    platform_sent = false;
}

test "metricDetails names every metric once, as a gauge, with a unit" {
    for (0..metric_count) |number| {
        const metric: Metric = @enumFromInt(number);
        const details = telemetry_metrics.metricDetails(metric, 7);
        try std.testing.expect(std.mem.startsWith(u8, details.name, "photosphere."));
        try std.testing.expect(details.description.len > 0);
        try std.testing.expect(details.unit.len > 0);
        try std.testing.expectEqual(telemetry.MetricKind.gauge, details.kind);
        try std.testing.expectEqual(@as(u64, 7), details.value);
        try std.testing.expectEqual(@as(usize, 0), details.attributes.len);
        for (0..number) |earlier| {
            const other = telemetry_metrics.metricDetails(@enumFromInt(earlier), 0);
            try std.testing.expect(!std.mem.eql(u8, details.name, other.name));
        }
    }
}

test "metricDetails gives each metric the name and unit of the plan" {
    const cpu = telemetry_metrics.metricDetails(.cpu_usage, 0);
    try std.testing.expectEqualStrings("photosphere.cpu.usage", cpu.name);
    try std.testing.expectEqualStrings("m%", cpu.unit);
    const memory = telemetry_metrics.metricDetails(.memory_resident, 0);
    try std.testing.expectEqualStrings("photosphere.memory.resident", memory.name);
    try std.testing.expectEqualStrings("By", memory.unit);
    try std.testing.expectEqualStrings("photosphere.threads", telemetry_metrics.metricDetails(.threads, 0).name);
    try std.testing.expectEqualStrings("photosphere.file_descriptors", telemetry_metrics.metricDetails(.file_descriptors, 0).name);
    try std.testing.expectEqualStrings("photosphere.sockets", telemetry_metrics.metricDetails(.sockets, 0).name);
    const level = telemetry_metrics.metricDetails(.battery_level, 0);
    try std.testing.expectEqualStrings("photosphere.battery.level", level.name);
    try std.testing.expectEqualStrings("%", level.unit);
    try std.testing.expectEqualStrings("photosphere.battery.charging", telemetry_metrics.metricDetails(.battery_charging, 0).name);
}

test "the metric numbers are the ones the native apps use" {
    try std.testing.expectEqual(@as(u32, 0), @intFromEnum(Metric.cpu_usage));
    try std.testing.expectEqual(@as(u32, 1), @intFromEnum(Metric.memory_resident));
    try std.testing.expectEqual(@as(u32, 2), @intFromEnum(Metric.threads));
    try std.testing.expectEqual(@as(u32, 3), @intFromEnum(Metric.file_descriptors));
    try std.testing.expectEqual(@as(u32, 4), @intFromEnum(Metric.sockets));
    try std.testing.expectEqual(@as(u32, 5), @intFromEnum(Metric.battery_level));
    try std.testing.expectEqual(@as(u32, 6), @intFromEnum(Metric.battery_charging));
}

test "the C functions report telemetry off, emit nothing while it is off, and send every metric once it is on" {
    const io = std.testing.io;
    telemetry.sender = recordMetricSend;
    defer telemetry.sender = telemetry.sendOverHttp;
    resetSent();

    try std.testing.expect(!telemetry_metrics.photosphereTelemetryEnabled());
    telemetry_metrics.photosphereTelemetryEmit(@intFromEnum(Metric.threads), 5);
    telemetry_metrics.photosphereTelemetryFlush();

    logging.setTelemetryEnabled(io, true);
    try std.testing.expect(telemetry_metrics.photosphereTelemetryEnabled());
    for (0..metric_count) |number| {
        telemetry_metrics.photosphereTelemetryEmit(@intCast(number), 10 + number);
    }
    telemetry_metrics.photosphereTelemetryFlush();
    logging.setTelemetryEnabled(io, false);
    try std.testing.expect(!telemetry_metrics.photosphereTelemetryEnabled());

    for (metrics_sent) |sent| {
        try std.testing.expect(sent);
    }
    try std.testing.expect(platform_sent);
}

test "a metric number that is not a metric is not sent" {
    const io = std.testing.io;
    telemetry.sender = recordMetricSend;
    defer telemetry.sender = telemetry.sendOverHttp;
    resetSent();

    logging.setTelemetryEnabled(io, true);
    telemetry_metrics.emitSystemMetric(io, metric_count, 1);
    telemetry_metrics.photosphereTelemetryEmit(0xffffffff, 1);
    telemetry_metrics.photosphereTelemetryFlush();
    logging.setTelemetryEnabled(io, false);

    for (metrics_sent) |sent| {
        try std.testing.expect(!sent);
    }
}

test "the Java functions forward to the C functions" {
    const io = std.testing.io;
    telemetry.sender = recordMetricSend;
    defer telemetry.sender = telemetry.sendOverHttp;
    resetSent();

    try std.testing.expectEqual(@as(u8, 0), telemetry_metrics.javaTelemetryEnabled(null, null));
    logging.setTelemetryEnabled(io, true);
    try std.testing.expectEqual(@as(u8, 1), telemetry_metrics.javaTelemetryEnabled(null, null));
    telemetry_metrics.javaTelemetryEmit(null, null, @intFromEnum(Metric.battery_level), 80);
    telemetry_metrics.javaTelemetryFlush(null, null);
    logging.setTelemetryEnabled(io, false);

    try std.testing.expect(metrics_sent[@intFromEnum(Metric.battery_level)]);
    try std.testing.expect(!metrics_sent[@intFromEnum(Metric.cpu_usage)]);
}

test "platformName names the platform the test runs on, and Android by its ABI" {
    const name = telemetry_metrics.platformName();
    try std.testing.expect(name.len > 0);
    if (builtin.abi.isAndroid()) {
        try std.testing.expectEqualStrings("android", name);
    }
    else {
        try std.testing.expectEqualStrings(@tagName(builtin.os.tag), name);
    }
}
