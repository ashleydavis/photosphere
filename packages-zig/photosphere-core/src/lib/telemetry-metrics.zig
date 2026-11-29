//
// The system metrics the native apps sample and submit to telemetry: the table of metrics and the functions the native apps call
// to submit them. The native apps hold the ids as plain numbers, so a metric's id is its position here and a new metric goes last.
//

const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("telemetry-prototype").telemetry;

//
// The metrics a native app submits, numbered as the native apps number them.
//
pub const Metric = enum(u32) {
    // Thousandths of a percent of one CPU.
    cpu_usage = 0,

    // Bytes of memory the process holds.
    memory_resident = 1,

    // Threads in the process.
    threads = 2,

    // Open file descriptors (handles on Windows).
    file_descriptors = 3,

    // Open sockets.
    sockets = 4,

    // The battery's charge in percent.
    battery_level = 5,

    // 1 while the battery charges and 0 otherwise.
    battery_charging = 6,
};

//
// The details of a metric, with its value to be set. The name, description and unit are literals, which telemetry keeps by
// reference until the batch is sent.
//
pub fn metricDetails(metric: Metric, value: u64) telemetry.MetricDetails {
    var details: telemetry.MetricDetails = .{
        .name = "",
        .description = "",
        .unit = "",
        .kind = .gauge,
        .value = value,
        .attributes = &.{},
    };
    switch (metric) {
        .cpu_usage => {
            details.name = "photosphere.cpu.usage";
            details.description = "CPU time the process used, in thousandths of a percent of one CPU";
            details.unit = "m%";
        },
        .memory_resident => {
            details.name = "photosphere.memory.resident";
            details.description = "Memory the process holds";
            details.unit = "By";
        },
        .threads => {
            details.name = "photosphere.threads";
            details.description = "Threads in the process";
            details.unit = "{thread}";
        },
        .file_descriptors => {
            details.name = "photosphere.file_descriptors";
            details.description = "Open file descriptors, or handles on Windows";
            details.unit = "{descriptor}";
        },
        .sockets => {
            details.name = "photosphere.sockets";
            details.description = "Open sockets";
            details.unit = "{socket}";
        },
        .battery_level => {
            details.name = "photosphere.battery.level";
            details.description = "Battery charge";
            details.unit = "%";
        },
        .battery_charging => {
            details.name = "photosphere.battery.charging";
            details.description = "1 while the battery charges and 0 otherwise";
            details.unit = "1";
        },
    }
    return details;
}

//
// The platform every telemetry point is tagged with. Android's operating system is Linux to Zig, so it is told by its ABI.
//
pub fn platformName() []const u8 {
    if (builtin.abi.isAndroid()) {
        return "android";
    }
    return @tagName(builtin.os.tag);
}

//
// Emits a metric's value to telemetry from the calling thread. A number that is not a metric is reported on standard error and
// not emitted. Does nothing while telemetry is off.
//
pub fn emitSystemMetric(io: std.Io, metric_id: u32, value: u64) void {
    const metric = std.enums.fromInt(Metric, metric_id) orelse {
        std.debug.print("Telemetry: unknown metric id {d}\n", .{metric_id});
        return;
    };
    telemetry.emitMetric(io, metricDetails(metric, value));
}

//
// Whether telemetry is on. Called by the native apps' samplers, which take a sample only while it is.
//
pub fn photosphereTelemetryEnabled() callconv(.c) bool {
    return telemetry.isEnabled();
}

//
// Emits one metric from the calling thread. Called by the native apps' samplers on their own threads. The process-wide Io is the
// one the app's log function uses, because a thread of the native app has none of its own.
//
pub fn photosphereTelemetryEmit(metric_id: u32, value: u64) callconv(.c) void {
    emitSystemMetric(std.Io.Threaded.global_single_threaded.io(), metric_id, value);
}

//
// Sends the calling thread's metrics now. Called by the native apps' samplers after each sample.
//
pub fn photosphereTelemetryFlush() callconv(.c) void {
    telemetry.flushThread(std.Io.Threaded.global_single_threaded.io());
}

//
// The JNI form of photosphereTelemetryEnabled, for the Java class Telemetry of the Android app.
//
pub fn javaTelemetryEnabled(env: ?*anyopaque, class: ?*anyopaque) callconv(.c) u8 {
    _ = env;
    _ = class;
    if (photosphereTelemetryEnabled()) {
        return 1;
    }
    return 0;
}

//
// The JNI form of photosphereTelemetryEmit. A Java long is signed, and no metric value is negative.
//
pub fn javaTelemetryEmit(env: ?*anyopaque, class: ?*anyopaque, metric_id: i32, value: i64) callconv(.c) void {
    _ = env;
    _ = class;
    std.debug.assert(metric_id >= 0);
    std.debug.assert(value >= 0);
    photosphereTelemetryEmit(@intCast(metric_id), @intCast(value));
}

//
// The JNI form of photosphereTelemetryFlush.
//
pub fn javaTelemetryFlush(env: ?*anyopaque, class: ?*anyopaque) callconv(.c) void {
    _ = env;
    _ = class;
    photosphereTelemetryFlush();
}

//
// Exports the functions the native apps call, under the names their C header and JNI declarations use. The Java ones are exported on
// Android alone, where the Java class that declares them exists.
//
pub fn exportFunctions() void {
    @export(&photosphereTelemetryEnabled, .{
        .name = "photosphere_telemetry_enabled",
    });
    @export(&photosphereTelemetryEmit, .{
        .name = "photosphere_telemetry_emit",
    });
    @export(&photosphereTelemetryFlush, .{
        .name = "photosphere_telemetry_flush",
    });
    if (builtin.abi.isAndroid()) {
        @export(&javaTelemetryEnabled, .{
            .name = "Java_au_com_codecapers_photosphere_ziggy_Telemetry_enabled",
        });
        @export(&javaTelemetryEmit, .{
            .name = "Java_au_com_codecapers_photosphere_ziggy_Telemetry_emit",
        });
        @export(&javaTelemetryFlush, .{
            .name = "Java_au_com_codecapers_photosphere_ziggy_Telemetry_flush",
        });
    }
}
