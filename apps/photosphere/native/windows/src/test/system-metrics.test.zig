const std = @import("std");
const builtin = @import("builtin");
const system_metrics = @import("../system-metrics.zig");

// What a test emitter records: the metric ids and values it was given, in order.
const Recorder = struct {
    // The metric ids given.
    ids: [16]u32 = undefined,

    // The values given.
    values: [16]u64 = undefined,

    // How many were given.
    count: usize = 0,

    fn valueOf(self: *const Recorder, metric_id: u32) ?u64 {
        for (0..self.count) |index| {
            if (self.ids[index] == metric_id) {
                return self.values[index];
            }
        }
        return null;
    }
};

// Gives a recorder to sampleAll, whose emitter is passed by value.
const RecorderEmitter = struct {
    recorder: *Recorder,

    pub fn emit(self: RecorderEmitter, metric_id: u32, value: u64) void {
        self.recorder.ids[self.recorder.count] = metric_id;
        self.recorder.values[self.recorder.count] = value;
        self.recorder.count += 1;
    }
};

//
// A connection table of the given rows, each the size of the layout, with the owner written at its offset. The table is the row count
// and the rows.
//
fn makeTable(buffer: []u8, layout: system_metrics.ConnectionTable, owners: []const u32) []const u8 {
    @memset(buffer, 0);
    std.mem.writeInt(u32, buffer[0..4], @intCast(owners.len), .little);
    for (owners, 0..) |owner, row| {
        std.mem.writeInt(u32, buffer[4 + row * layout.row_size + layout.owner_offset ..][0..4], owner, .little);
    }
    return buffer[0 .. 4 + owners.len * layout.row_size];
}

test "cpuUsage is thousandths of a percent of one CPU" {
    const previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 1_000_000_000,
        .wall_nanoseconds = 10_000_000_000,
    };
    const half: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 31_000_000_000,
        .wall_nanoseconds = 70_000_000_000,
    };
    try std.testing.expectEqual(@as(u64, 50_000), system_metrics.cpuUsage(previous, half));
    const two: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 121_000_000_000,
        .wall_nanoseconds = 70_000_000_000,
    };
    try std.testing.expectEqual(@as(u64, 200_000), system_metrics.cpuUsage(previous, two));
}

test "cpuUsage is 0 when no time passed, the clock went back or no CPU was used" {
    const previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 5,
        .wall_nanoseconds = 100,
    };
    try std.testing.expectEqual(@as(u64, 0), system_metrics.cpuUsage(previous, previous));
    try std.testing.expectEqual(@as(u64, 0), system_metrics.cpuUsage(previous, .{
        .cpu_nanoseconds = 9,
        .wall_nanoseconds = 50,
    }));
    try std.testing.expectEqual(@as(u64, 0), system_metrics.cpuUsage(previous, .{
        .cpu_nanoseconds = 5,
        .wall_nanoseconds = 200,
    }));
    try std.testing.expectEqual(@as(u64, 0), system_metrics.cpuUsage(previous, .{
        .cpu_nanoseconds = 3,
        .wall_nanoseconds = 200,
    }));
}

test "fileTimeNanoseconds turns 100 nanosecond units into nanoseconds" {
    try std.testing.expectEqual(@as(u64, 0), system_metrics.fileTimeNanoseconds(0, 0));
    try std.testing.expectEqual(@as(u64, 100), system_metrics.fileTimeNanoseconds(1, 0));
    try std.testing.expectEqual(@as(u64, 100 * (1 << 32)), system_metrics.fileTimeNanoseconds(0, 1));
    try std.testing.expectEqual(@as(u64, 100 * ((1 << 32) + 7)), system_metrics.fileTimeNanoseconds(7, 1));
}

test "countOwnedRows counts the rows of the process in each table layout" {
    var buffer: [1024]u8 = undefined;
    const layouts = [_]system_metrics.ConnectionTable{
        system_metrics.tcp4_table,
        system_metrics.tcp6_table,
        system_metrics.udp4_table,
        system_metrics.udp6_table,
    };
    for (layouts) |layout| {
        const table = makeTable(&buffer, layout, &.{ 7, 9, 7, 7, 0 });
        try std.testing.expectEqual(@as(?u64, 3), system_metrics.countOwnedRows(table, layout, 7));
        try std.testing.expectEqual(@as(?u64, 1), system_metrics.countOwnedRows(table, layout, 9));
        try std.testing.expectEqual(@as(?u64, 0), system_metrics.countOwnedRows(table, layout, 8));
    }
}

test "countOwnedRows counts an empty table as 0 and refuses a table that cannot be one" {
    var buffer: [1024]u8 = undefined;
    const empty = makeTable(&buffer, system_metrics.tcp4_table, &.{});
    try std.testing.expectEqual(@as(?u64, 0), system_metrics.countOwnedRows(empty, system_metrics.tcp4_table, 7));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.countOwnedRows(&.{}, system_metrics.tcp4_table, 7));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.countOwnedRows(&.{ 1, 0, 0 }, system_metrics.tcp4_table, 7));
    // A count of two rows, with the bytes of one.
    var short = makeTable(&buffer, system_metrics.tcp4_table, &.{7});
    std.mem.writeInt(u32, buffer[0..4], 2, .little);
    short = buffer[0..short.len];
    try std.testing.expectEqual(@as(?u64, null), system_metrics.countOwnedRows(short, system_metrics.tcp4_table, 7));
}

test "parseBattery reads the level and the charging flag, and is null with no battery or no known charge" {
    const charging = system_metrics.parseBattery(8, 64).?;
    try std.testing.expectEqual(@as(u64, 64), charging.level);
    try std.testing.expect(charging.charging);
    const discharging = system_metrics.parseBattery(1, 100).?;
    try std.testing.expectEqual(@as(u64, 100), discharging.level);
    try std.testing.expect(!discharging.charging);
    try std.testing.expectEqual(@as(?system_metrics.BatteryReading, null), system_metrics.parseBattery(128, 0));
    try std.testing.expectEqual(@as(?system_metrics.BatteryReading, null), system_metrics.parseBattery(255, 255));
    try std.testing.expectEqual(@as(?system_metrics.BatteryReading, null), system_metrics.parseBattery(1, 255));
}

test "sampleAll submits the metrics of the running process on Windows" {
    if (builtin.os.tag != .windows) {
        return;
    }
    const io = std.testing.io;
    var table_buffer: [256 * 1024]u8 align(4) = undefined;
    var previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 0,
        .wall_nanoseconds = 0,
    };
    var recorder: Recorder = .{};
    system_metrics.sampleAll(io, &previous, &table_buffer, RecorderEmitter{
        .recorder = &recorder,
    });
    try std.testing.expect(recorder.count == 5 or recorder.count == 7);
    try std.testing.expect(recorder.valueOf(0) != null);
    try std.testing.expect(recorder.valueOf(1).? > 1024 * 1024);
    try std.testing.expect(recorder.valueOf(2).? >= 1);
    try std.testing.expect(recorder.valueOf(3).? >= 1);
    try std.testing.expect(recorder.valueOf(4) != null);
    try std.testing.expect(previous.wall_nanoseconds > 0);
    if (recorder.count == 7) {
        try std.testing.expect(recorder.valueOf(5).? <= 100);
        try std.testing.expect(recorder.valueOf(6).? <= 1);
    }
}

// A stand-in for the core's telemetry: on or off, recording what is emitted and how often it is flushed.
const FakeTelemetry = struct {
    recorder: *Recorder,
    is_enabled: bool,
    flushes: *u32,

    pub fn enabled(self: FakeTelemetry) bool {
        return self.is_enabled;
    }

    pub fn emit(self: FakeTelemetry, metric_id: u32, value: u64) void {
        self.recorder.ids[self.recorder.count] = metric_id;
        self.recorder.values[self.recorder.count] = value;
        self.recorder.count += 1;
    }

    pub fn flush(self: FakeTelemetry) void {
        self.flushes.* += 1;
    }
};

test "sampleWhenEnabled reads nothing while telemetry is off, on Windows" {
    if (builtin.os.tag != .windows) {
        return;
    }
    var table_buffer: [16]u8 align(4) = undefined;
    var previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 0,
        .wall_nanoseconds = 0,
    };
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const sampled = system_metrics.sampleWhenEnabled(std.testing.io, &previous, &table_buffer, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = false,
        .flushes = &flushes,
    });
    try std.testing.expect(!sampled);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    try std.testing.expectEqual(@as(u32, 0), flushes);
}

test "sampleWhenEnabled samples and flushes once while telemetry is on, on Windows" {
    if (builtin.os.tag != .windows) {
        return;
    }
    var table_buffer: [256 * 1024]u8 align(4) = undefined;
    var previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 0,
        .wall_nanoseconds = 0,
    };
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const sampled = system_metrics.sampleWhenEnabled(std.testing.io, &previous, &table_buffer, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = true,
        .flushes = &flushes,
    });
    try std.testing.expect(sampled);
    try std.testing.expect(recorder.count == 5 or recorder.count == 7);
    try std.testing.expectEqual(@as(u32, 1), flushes);
}

test "runSampler wakes the given number of times and samples on each wake while telemetry is on, on Windows" {
    if (builtin.os.tag != .windows) {
        return;
    }
    var table_buffer: [256 * 1024]u8 align(4) = undefined;
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const wakes = system_metrics.runSampler(std.testing.io, &table_buffer, .fromMilliseconds(1), 2, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = true,
        .flushes = &flushes,
    });
    try std.testing.expectEqual(@as(u64, 2), wakes);
    try std.testing.expectEqual(@as(u32, 2), flushes);
}

test "runSampler samples nothing while telemetry is off, on Windows" {
    if (builtin.os.tag != .windows) {
        return;
    }
    var table_buffer: [256 * 1024]u8 align(4) = undefined;
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const wakes = system_metrics.runSampler(std.testing.io, &table_buffer, .fromMilliseconds(1), 3, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = false,
        .flushes = &flushes,
    });
    try std.testing.expectEqual(@as(u64, 3), wakes);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    try std.testing.expectEqual(@as(u32, 0), flushes);
}
