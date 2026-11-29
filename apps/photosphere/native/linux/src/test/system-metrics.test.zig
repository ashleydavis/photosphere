const std = @import("std");
const builtin = @import("builtin");
const system_metrics = @import("../system-metrics.zig");
const photosphere_core = @import("photosphere-core");
const telemetry = @import("telemetry-prototype").telemetry;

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
// The absolute path of a temporary directory.
//
fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const current_path = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(current_path);
    return try std.fs.path.join(allocator, &.{ current_path, ".zig-cache", "tmp", &tmp.sub_path });
}

test "cpuUsage is thousandths of a percent of one CPU" {
    const previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 1_000_000_000,
        .wall_nanoseconds = 10_000_000_000,
    };
    // Half a CPU for 60 seconds.
    const half: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 31_000_000_000,
        .wall_nanoseconds = 70_000_000_000,
    };
    try std.testing.expectEqual(@as(u64, 50_000), system_metrics.cpuUsage(previous, half));
    // Two CPUs fully used.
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

test "parseCpuTicks adds the user and system ticks" {
    const stat = "2847220 (cat) R 2847215 2847215 2847215 0 -1 4194304 125 0 0 0 17 5 0 0 20 0 1 0 1757970 8646656 430 18446744073709551615 1 2 3\n";
    try std.testing.expectEqual(@as(?u64, 22), system_metrics.parseCpuTicks(stat));
}

test "parseCpuTicks counts from the last bracket, so a command name with brackets and spaces is read" {
    const stat = "12 (a) b (c) S 1 1 1 0 -1 4194304 1 0 0 0 100 200 0 0 20 0 1 0 5 6 7\n";
    try std.testing.expectEqual(@as(?u64, 300), system_metrics.parseCpuTicks(stat));
}

test "parseCpuTicks is null for text that is not stat" {
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseCpuTicks(""));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseCpuTicks("no brackets here"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseCpuTicks("1 (cat) R 1 2 3"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseCpuTicks("1 (cat) R 1 1 1 0 -1 4 1 0 0 0 x 5 0"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseCpuTicks("1 (cat) R 1 1 1 0 -1 4 1 0 0 0 5 y 0"));
}

test "parseStatusNumber reads the number after the key" {
    const status = "Name:\tcat\nVmRSS:\t    1720 kB\nThreads:\t4\nVmHWM:\t 99 kB\n";
    try std.testing.expectEqual(@as(?u64, 1720), system_metrics.parseStatusNumber(status, "VmRSS:"));
    try std.testing.expectEqual(@as(?u64, 4), system_metrics.parseStatusNumber(status, "Threads:"));
}

test "parseStatusNumber is null when the key is missing or its value is not a number" {
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseStatusNumber("Name:\tcat\n", "VmRSS:"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseStatusNumber("VmRSS:\tmany kB\n", "VmRSS:"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseStatusNumber("VmRSS:\n", "VmRSS:"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseStatusNumber("", "VmRSS:"));
}

test "parseNumber trims the newline and refuses what is not a number" {
    try std.testing.expectEqual(@as(?u64, 87), system_metrics.parseNumber("87\n"));
    try std.testing.expectEqual(@as(?u64, 100), system_metrics.parseNumber(" 100 "));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseNumber("full\n"));
    try std.testing.expectEqual(@as(?u64, null), system_metrics.parseNumber(""));
}

test "parseBatteryCharging is true only for Charging" {
    try std.testing.expect(system_metrics.parseBatteryCharging("Charging\n"));
    try std.testing.expect(!system_metrics.parseBatteryCharging("Discharging\n"));
    try std.testing.expect(!system_metrics.parseBatteryCharging("Full\n"));
    try std.testing.expect(!system_metrics.parseBatteryCharging("Not charging\n"));
    try std.testing.expect(!system_metrics.parseBatteryCharging(""));
}

test "isSocketLink is true for socket links alone" {
    try std.testing.expect(system_metrics.isSocketLink("socket:[12345]"));
    try std.testing.expect(!system_metrics.isSocketLink("pipe:[12345]"));
    try std.testing.expect(!system_metrics.isSocketLink("/dev/null"));
    try std.testing.expect(!system_metrics.isSocketLink("anon_inode:[eventfd]"));
}

test "readFile reads a file and refuses one that fills the buffer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "small.txt",
        .data = "hello\n",
    });
    const root = try tmpPath(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(root);
    const small_path = try std.fs.path.join(std.testing.allocator, &.{ root, "small.txt" });
    defer std.testing.allocator.free(small_path);

    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hello\n", try system_metrics.readFile(std.testing.io, small_path, &buffer));
    var tiny: [6]u8 = undefined;
    try std.testing.expectError(error.FileTooLarge, system_metrics.readFile(std.testing.io, small_path, &tiny));
    try std.testing.expectError(error.FileNotFound, system_metrics.readFile(std.testing.io, "/this/is/not/a/file", &buffer));
}

test "readBattery reads the level and the charging state of the first battery, and is null with none" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const root = try tmpPath(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(root);

    // No battery: a mains adapter alone.
    try tmp.dir.createDirPath(io, "AC");
    try tmp.dir.writeFile(io, .{
        .sub_path = "AC/online",
        .data = "1\n",
    });
    try std.testing.expectEqual(@as(?system_metrics.BatteryReading, null), try system_metrics.readBattery(io, root));

    try tmp.dir.createDirPath(io, "BAT0");
    try tmp.dir.writeFile(io, .{
        .sub_path = "BAT0/capacity",
        .data = "87\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "BAT0/status",
        .data = "Charging\n",
    });
    const charging = (try system_metrics.readBattery(io, root)).?;
    try std.testing.expectEqual(@as(u64, 87), charging.level);
    try std.testing.expect(charging.charging);

    try tmp.dir.writeFile(io, .{
        .sub_path = "BAT0/status",
        .data = "Discharging\n",
    });
    const discharging = (try system_metrics.readBattery(io, root)).?;
    try std.testing.expectEqual(@as(u64, 87), discharging.level);
    try std.testing.expect(!discharging.charging);

    try tmp.dir.writeFile(io, .{
        .sub_path = "BAT0/capacity",
        .data = "full\n",
    });
    try std.testing.expectError(error.UnexpectedCapacity, system_metrics.readBattery(io, root));
}

test "readBattery is null when the machine has no power supply directory" {
    try std.testing.expectEqual(@as(?system_metrics.BatteryReading, null), try system_metrics.readBattery(std.testing.io, "/this/is/not/a/directory"));
}

test "the readers read the running process" {
    if (builtin.os.tag != .linux) {
        return;
    }
    const io = std.testing.io;
    const first = try system_metrics.readCpuReading(io, "/proc/self/stat");
    var sum: u64 = 0;
    for (0..50_000_000) |number| {
        sum +%= number * number;
    }
    std.mem.doNotOptimizeAway(sum);
    const second = try system_metrics.readCpuReading(io, "/proc/self/stat");
    try std.testing.expect(second.wall_nanoseconds > first.wall_nanoseconds);
    try std.testing.expect(second.cpu_nanoseconds >= first.cpu_nanoseconds);

    const memory = try system_metrics.readMemoryAndThreads(io, "/proc/self/status");
    try std.testing.expect(memory.resident_bytes > 1024 * 1024);
    try std.testing.expect(memory.threads >= 1);

    const counts = try system_metrics.readDescriptorCounts(io, "/proc/self/fd");
    try std.testing.expect(counts.descriptors >= 3);
    try std.testing.expect(counts.sockets <= counts.descriptors);
}

test "readDescriptorCounts counts a socket that is opened" {
    if (builtin.os.tag != .linux) {
        return;
    }
    const io = std.testing.io;
    const before = try system_metrics.readDescriptorCounts(io, "/proc/self/fd");
    const socket_descriptor = std.os.linux.socket(std.os.linux.AF.UNIX, std.os.linux.SOCK.STREAM, 0);
    try std.testing.expect(std.os.linux.errno(socket_descriptor) == .SUCCESS);
    const after = try system_metrics.readDescriptorCounts(io, "/proc/self/fd");
    _ = std.os.linux.close(@intCast(socket_descriptor));
    try std.testing.expectEqual(before.descriptors + 1, after.descriptors);
    try std.testing.expectEqual(before.sockets + 1, after.sockets);
}

test "sampleAll submits every metric of the machine" {
    if (builtin.os.tag != .linux) {
        return;
    }
    const io = std.testing.io;
    var previous = try system_metrics.readCpuReading(io, "/proc/self/stat");
    var recorder: Recorder = .{};
    system_metrics.sampleAll(io, system_metrics.system_sources, &previous, RecorderEmitter{
        .recorder = &recorder,
    });
    // CPU, memory, threads, descriptors and sockets, then the battery's two when the machine has one.
    try std.testing.expect(recorder.count == 5 or recorder.count == 7);
    try std.testing.expect(recorder.valueOf(0) != null);
    try std.testing.expect(recorder.valueOf(1).? > 1024 * 1024);
    try std.testing.expect(recorder.valueOf(2).? >= 1);
    try std.testing.expect(recorder.valueOf(3).? >= 3);
    try std.testing.expect(recorder.valueOf(4) != null);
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

test "sampleWhenEnabled reads nothing while telemetry is off" {
    if (builtin.os.tag != .linux) {
        return;
    }
    const io = std.testing.io;
    var previous = try system_metrics.readCpuReading(io, "/proc/self/stat");
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const sampled = system_metrics.sampleWhenEnabled(io, system_metrics.system_sources, &previous, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = false,
        .flushes = &flushes,
    });
    try std.testing.expect(!sampled);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    try std.testing.expectEqual(@as(u32, 0), flushes);
}

test "sampleWhenEnabled samples and flushes once while telemetry is on" {
    if (builtin.os.tag != .linux) {
        return;
    }
    const io = std.testing.io;
    var previous = try system_metrics.readCpuReading(io, "/proc/self/stat");
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const sampled = system_metrics.sampleWhenEnabled(io, system_metrics.system_sources, &previous, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = true,
        .flushes = &flushes,
    });
    try std.testing.expect(sampled);
    try std.testing.expect(recorder.count == 5 or recorder.count == 7);
    try std.testing.expectEqual(@as(u32, 1), flushes);
}

//
// Makes the files and directories of a pretend machine under a temporary directory and returns the sources that read them: a process
// that has used 10 + 20 ticks, holds 2048 kB and 3 threads, and has two descriptors, one of them a socket, and a battery at 55 percent
// that is charging. The caller frees the paths.
//
fn makeMachine(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !system_metrics.Sources {
    const io = std.testing.io;
    const root = try tmpPath(allocator, tmp);
    defer allocator.free(root);
    try tmp.dir.writeFile(io, .{
        .sub_path = "stat",
        .data = "1 (fake) S 1 1 1 0 -1 4194304 1 0 0 0 10 20 0 0 20 0 1 0 5 6 7\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "status",
        .data = "Name:\tfake\nVmRSS:\t2048 kB\nThreads:\t3\n",
    });
    try tmp.dir.createDirPath(io, "fd");
    try tmp.dir.symLink(io, "socket:[1]", "fd/3", .{});
    try tmp.dir.symLink(io, "/dev/null", "fd/4", .{});
    try tmp.dir.createDirPath(io, "power/BAT0");
    try tmp.dir.writeFile(io, .{
        .sub_path = "power/BAT0/capacity",
        .data = "55\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "power/BAT0/status",
        .data = "Charging\n",
    });
    return .{
        .stat_path = try std.fs.path.join(allocator, &.{ root, "stat" }),
        .status_path = try std.fs.path.join(allocator, &.{ root, "status" }),
        .descriptors_path = try std.fs.path.join(allocator, &.{ root, "fd" }),
        .listing_descriptors = 0,
        .power_supply_path = try std.fs.path.join(allocator, &.{ root, "power" }),
    };
}

//
// Frees the paths makeMachine made.
//
fn freeMachine(allocator: std.mem.Allocator, sources: system_metrics.Sources) void {
    allocator.free(sources.stat_path);
    allocator.free(sources.status_path);
    allocator.free(sources.descriptors_path);
    allocator.free(sources.power_supply_path);
}

test "sampleAll submits the exact values of a pretend machine, battery included" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sources = try makeMachine(std.testing.allocator, &tmp);
    defer freeMachine(std.testing.allocator, sources);

    var previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 0,
        .wall_nanoseconds = 0,
    };
    var recorder: Recorder = .{};
    system_metrics.sampleAll(std.testing.io, sources, &previous, RecorderEmitter{
        .recorder = &recorder,
    });
    try std.testing.expectEqual(@as(usize, 7), recorder.count);
    try std.testing.expect(recorder.valueOf(0) != null);
    try std.testing.expectEqual(@as(?u64, 2048 * 1024), recorder.valueOf(1));
    try std.testing.expectEqual(@as(?u64, 3), recorder.valueOf(2));
    try std.testing.expectEqual(@as(?u64, 2), recorder.valueOf(3));
    try std.testing.expectEqual(@as(?u64, 1), recorder.valueOf(4));
    try std.testing.expectEqual(@as(?u64, 55), recorder.valueOf(5));
    try std.testing.expectEqual(@as(?u64, 1), recorder.valueOf(6));
    // The CPU reading was replaced with the one read.
    try std.testing.expect(previous.cpu_nanoseconds > 0);
    try std.testing.expect(previous.wall_nanoseconds > 0);
}

test "sampleAll reports 0 for a battery that is not charging" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sources = try makeMachine(std.testing.allocator, &tmp);
    defer freeMachine(std.testing.allocator, sources);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "power/BAT0/status",
        .data = "Discharging\n",
    });

    var previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 0,
        .wall_nanoseconds = 0,
    };
    var recorder: Recorder = .{};
    system_metrics.sampleAll(std.testing.io, sources, &previous, RecorderEmitter{
        .recorder = &recorder,
    });
    try std.testing.expectEqual(@as(?u64, 55), recorder.valueOf(5));
    try std.testing.expectEqual(@as(?u64, 0), recorder.valueOf(6));
}

test "sampleAll skips what cannot be read and still submits the rest" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var sources = try makeMachine(std.testing.allocator, &tmp);
    defer freeMachine(std.testing.allocator, sources);
    const good_stat = sources.stat_path;
    const good_status = sources.status_path;
    const good_descriptors = sources.descriptors_path;
    sources.stat_path = "/this/is/not/a/file";
    sources.status_path = "/this/is/not/a/file";
    sources.descriptors_path = "/this/is/not/a/directory";
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "power/BAT0/capacity",
        .data = "full\n",
    });

    var previous: system_metrics.CpuReading = .{
        .cpu_nanoseconds = 7,
        .wall_nanoseconds = 9,
    };
    var recorder: Recorder = .{};
    system_metrics.sampleAll(std.testing.io, sources, &previous, RecorderEmitter{
        .recorder = &recorder,
    });
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    try std.testing.expectEqual(@as(u64, 7), previous.cpu_nanoseconds);
    try std.testing.expectEqual(@as(u64, 9), previous.wall_nanoseconds);

    // With the files back, the call submits the five metrics of the process, and the battery's unreadable capacity is still skipped.
    sources.stat_path = good_stat;
    sources.status_path = good_status;
    sources.descriptors_path = good_descriptors;
    system_metrics.sampleAll(std.testing.io, sources, &previous, RecorderEmitter{
        .recorder = &recorder,
    });
    try std.testing.expectEqual(@as(usize, 5), recorder.count);
    try std.testing.expectEqual(@as(?u64, null), recorder.valueOf(5));
}

test "readDescriptorCounts counts the links of a directory and the sockets among them" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sources = try makeMachine(std.testing.allocator, &tmp);
    defer freeMachine(std.testing.allocator, sources);
    const counts = try system_metrics.readDescriptorCounts(std.testing.io, sources.descriptors_path);
    try std.testing.expectEqual(@as(u64, 2), counts.descriptors);
    try std.testing.expectEqual(@as(u64, 1), counts.sockets);
    try std.testing.expectError(error.FileNotFound, system_metrics.readDescriptorCounts(std.testing.io, "/this/is/not/a/directory"));
}

test "readCpuReading and readMemoryAndThreads refuse files that are not in the form they read" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sources = try makeMachine(std.testing.allocator, &tmp);
    defer freeMachine(std.testing.allocator, sources);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "stat",
        .data = "garbage\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "status",
        .data = "Name:\tfake\n",
    });
    try std.testing.expectError(error.UnexpectedStat, system_metrics.readCpuReading(std.testing.io, sources.stat_path));
    try std.testing.expectError(error.UnexpectedStatus, system_metrics.readMemoryAndThreads(std.testing.io, sources.status_path));
}

test "runSampler wakes the given number of times and samples on each wake while telemetry is on" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const wakes = system_metrics.runSampler(std.testing.io, system_metrics.system_sources, .fromMilliseconds(1), 2, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = true,
        .flushes = &flushes,
    });
    try std.testing.expectEqual(@as(u64, 2), wakes);
    try std.testing.expectEqual(@as(u32, 2), flushes);
}

test "runSampler samples nothing while telemetry is off" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const wakes = system_metrics.runSampler(std.testing.io, system_metrics.system_sources, .fromMilliseconds(1), 3, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = false,
        .flushes = &flushes,
    });
    try std.testing.expectEqual(@as(u64, 3), wakes);
    try std.testing.expectEqual(@as(usize, 0), recorder.count);
    try std.testing.expectEqual(@as(u32, 0), flushes);
}

test "runSampler does not start when the process's CPU time cannot be read" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    var sources = system_metrics.system_sources;
    sources.stat_path = "/this/is/not/a/file";
    const wakes = system_metrics.runSampler(std.testing.io, sources, .fromMilliseconds(1), 3, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = true,
        .flushes = &flushes,
    });
    try std.testing.expectEqual(@as(u64, 0), wakes);
    try std.testing.expectEqual(@as(u32, 0), flushes);
}

test "spawnSampler runs the sampler on a thread of its own" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var recorder: Recorder = .{};
    var flushes: u32 = 0;
    const thread = try system_metrics.spawnSampler(system_metrics.system_sources, .fromMilliseconds(1), 2, FakeTelemetry{
        .recorder = &recorder,
        .is_enabled = true,
        .flushes = &flushes,
    });
    thread.join();
    try std.testing.expectEqual(@as(u32, 2), flushes);
    try std.testing.expect(recorder.count > 0);
}

// Whether the test's sender has received a payload with the metric the test emitted through CoreTelemetry.
var core_metric_sent = false;

//
// The test's sender: notes when a payload holds the metric the test emitted.
//
fn recordCoreSend(io: std.Io, allocator: std.mem.Allocator, url: [:0]const u8, payload: []const u8) void {
    _ = io;
    _ = allocator;
    _ = url;
    if (std.mem.indexOf(u8, payload, "photosphere.threads") != null) {
        core_metric_sent = true;
    }
}

// The functions the native app links from the core's library, which this test binary holds because the core exports them here. The
// export is the core's own, so this tests CoreTelemetry against the real functions.
comptime {
    photosphere_core.telemetry_metrics.exportFunctions();
}

test "CoreTelemetry calls the core's exported functions, which send a metric once telemetry is on" {
    if (builtin.os.tag != .linux) {
        return;
    }
    const io = std.testing.io;
    const core: system_metrics.CoreTelemetry = .{};
    telemetry.sender = recordCoreSend;
    defer telemetry.sender = telemetry.sendOverHttp;
    core_metric_sent = false;

    try std.testing.expect(!core.enabled());
    core.emit(@intFromEnum(photosphere_core.telemetry_metrics.Metric.threads), 4);
    core.flush();

    photosphere_core.logging.setTelemetryEnabled(io, true);
    try std.testing.expect(core.enabled());
    core.emit(@intFromEnum(photosphere_core.telemetry_metrics.Metric.threads), 4);
    core.flush();
    photosphere_core.logging.setTelemetryEnabled(io, false);
    try std.testing.expect(!core.enabled());
    try std.testing.expect(core_metric_sent);
}

test "startSampler starts the app's sampler, which sleeps until its first wake" {
    if (builtin.os.tag != .linux) {
        return;
    }
    try system_metrics.startSampler();
}

test "readDescriptorCounts does not count an entry that is not a link" {
    if (builtin.os.tag != .linux) {
        return;
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sources = try makeMachine(std.testing.allocator, &tmp);
    defer freeMachine(std.testing.allocator, sources);
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "fd/5",
        .data = "not a link",
    });
    const counts = try system_metrics.readDescriptorCounts(std.testing.io, sources.descriptors_path);
    try std.testing.expectEqual(@as(u64, 2), counts.descriptors);
    try std.testing.expectEqual(@as(u64, 1), counts.sockets);
}
