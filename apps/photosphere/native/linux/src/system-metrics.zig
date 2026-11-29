//
// The Linux native app's sampler: a thread of its own that wakes once a minute and, while telemetry is on, reads the process's CPU
// time, resident memory, threads, file descriptors, sockets and the battery, submits each to the core's telemetry and flushes. It
// reads /proc/self and /sys/class/power_supply into fixed buffers and parses them in place.
//

const std = @import("std");
const builtin = @import("builtin");

// The functions the core library exports (packages-zig/photosphere-core/src/lib/telemetry-metrics.zig).
extern fn photosphere_telemetry_enabled() bool;
extern fn photosphere_telemetry_emit(metric_id: u32, value: u64) void;
extern fn photosphere_telemetry_flush() void;

// C's sysconf, which Zig's standard library does not name the clock tick setting of.
extern "c" fn sysconf(name: c_int) c_long;

// The sysconf name of the clock ticks per second (_SC_CLK_TCK), which is 2 in glibc, musl and bionic.
const sysconf_clock_ticks: c_int = 2;

// The metric ids, as the core numbers them (the Metric enum of telemetry-metrics.zig).
const cpu_usage_metric: u32 = 0;
const memory_resident_metric: u32 = 1;
const threads_metric: u32 = 2;
const file_descriptors_metric: u32 = 3;
const sockets_metric: u32 = 4;
const battery_level_metric: u32 = 5;
const battery_charging_metric: u32 = 6;

// Seconds between samples, and between flushes.
const sample_interval_seconds: i64 = 60;

// The most descriptors counted. A process with more is reported at this number, so the count is bounded.
const descriptors_max: u32 = 1 << 20;

// The size of the buffer a file is read into. /proc/self/status is about 1.5 KiB, so a file that fills the buffer is an error.
const file_buffer_size = 8192;

//
// A point in the process's life: the CPU time it has used and the time on the clock, both in nanoseconds.
//
pub const CpuReading = struct {
    // CPU time the process has used, in nanoseconds.
    cpu_nanoseconds: u64,

    // A monotonic clock, in nanoseconds.
    wall_nanoseconds: u64,
};

//
// The descriptors and sockets a process holds.
//
pub const DescriptorCounts = struct {
    // Open file descriptors, sockets included.
    descriptors: u64,

    // Open file descriptors that are sockets.
    sockets: u64,
};

//
// A battery's charge and whether it is charging.
//
pub const BatteryReading = struct {
    // The charge, in percent.
    level: u64,

    // Whether the battery is charging.
    charging: bool,
};

//
// Where the sampler reads from, so a test can point it at files of its own.
//
pub const Sources = struct {
    // The file of the process's CPU time (/proc/self/stat).
    stat_path: []const u8,

    // The file of the process's memory and threads (/proc/self/status).
    status_path: []const u8,

    // The directory with an entry for each open descriptor (/proc/self/fd).
    descriptors_path: []const u8,

    // How many entries of that directory are not the process's own descriptors: the descriptor that holds the directory open is one.
    listing_descriptors: u64,

    // The directory of the power supplies (/sys/class/power_supply).
    power_supply_path: []const u8,
};

// What the app reads.
pub const system_sources: Sources = .{
    .stat_path = "/proc/self/stat",
    .status_path = "/proc/self/status",
    .descriptors_path = "/proc/self/fd",
    .listing_descriptors = 1,
    .power_supply_path = "/sys/class/power_supply",
};

//
// CPU usage between two readings, in thousandths of a percent of one CPU: a process that used one CPU fully is 100000. A second
// reading no later than the first is 0.
//
pub fn cpuUsage(previous: CpuReading, current: CpuReading) u64 {
    if (current.wall_nanoseconds <= previous.wall_nanoseconds) {
        return 0;
    }
    if (current.cpu_nanoseconds <= previous.cpu_nanoseconds) {
        return 0;
    }
    const cpu_delta = current.cpu_nanoseconds - previous.cpu_nanoseconds;
    const wall_delta = current.wall_nanoseconds - previous.wall_nanoseconds;
    return @divFloor(cpu_delta * 100_000, wall_delta);
}

//
// The user and system CPU time in the text of /proc/self/stat, in clock ticks, or null when it does not parse. The second field is the
// command name in brackets, which may hold spaces and brackets, so the fields are counted from the last closing bracket.
//
pub fn parseCpuTicks(stat_text: []const u8) ?u64 {
    const name_end = std.mem.lastIndexOfScalar(u8, stat_text, ')') orelse return null;
    // After the bracket: state (field 3), then fields 4 and on. utime and stime are fields 14 and 15, which are the 12th and 13th
    // after the state.
    var fields = std.mem.tokenizeScalar(u8, stat_text[name_end + 1 ..], ' ');
    var index: u32 = 0;
    var user_ticks: ?u64 = null;
    while (fields.next()) |field| {
        if (index == 11) {
            user_ticks = std.fmt.parseInt(u64, field, 10) catch return null;
        }
        if (index == 12) {
            const system_ticks = std.fmt.parseInt(u64, std.mem.trimEnd(u8, field, "\n"), 10) catch return null;
            return user_ticks.? + system_ticks;
        }
        index += 1;
    }
    return null;
}

//
// The number after a key in the text of /proc/self/status, such as `VmRSS:` or `Threads:`, or null when the key is not there or what
// follows it is not a number. The unit after the number, kB, is not read.
//
pub fn parseStatusNumber(status_text: []const u8, key: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, status_text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, key)) {
            var fields = std.mem.tokenizeAny(u8, line[key.len..], " \t");
            const number = fields.next() orelse return null;
            return std.fmt.parseInt(u64, number, 10) catch return null;
        }
    }
    return null;
}

//
// A whole number in the text of a file, which ends in a newline, or null when it is not one.
//
pub fn parseNumber(text: []const u8) ?u64 {
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \t\r\n"), 10) catch return null;
}

//
// Whether the text of a battery's `status` file says it is charging. The other values it takes are Discharging, Full,
// Not charging and Unknown.
//
pub fn parseBatteryCharging(status_text: []const u8) bool {
    return std.mem.eql(u8, std.mem.trim(u8, status_text, " \t\r\n"), "Charging");
}

//
// Whether a link target is a socket: /proc/self/fd entries of sockets link to `socket:[inode]`.
//
pub fn isSocketLink(link_target: []const u8) bool {
    return std.mem.startsWith(u8, link_target, "socket:");
}

//
// Clock ticks per second, which /proc/self/stat counts CPU time in.
//
fn clockTicksPerSecond() u64 {
    const ticks = sysconf(sysconf_clock_ticks);
    std.debug.assert(ticks > 0);
    return @intCast(ticks);
}

//
// Reads a file into the buffer and returns the text, which is the start of the buffer. A file that fills the buffer is an error,
// because it may hold more.
//
pub fn readFile(io: std.Io, path: []const u8, buffer: []u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    // A /proc or /sys file reports a size of 0, so it is read with a streaming read, which returns the whole file in one read.
    var buffers = [_][]u8{buffer};
    const length = try file.readStreaming(io, &buffers);
    if (length == buffer.len) {
        return error.FileTooLarge;
    }
    return buffer[0..length];
}

//
// The process's CPU time and the clock, read now.
//
pub fn readCpuReading(io: std.Io, stat_path: []const u8) !CpuReading {
    var buffer: [file_buffer_size]u8 = undefined;
    const stat_text = try readFile(io, stat_path, &buffer);
    const ticks = parseCpuTicks(stat_text) orelse return error.UnexpectedStat;
    return .{
        .cpu_nanoseconds = @divFloor(ticks * 1_000_000_000, clockTicksPerSecond()),
        .wall_nanoseconds = @intCast(std.Io.Clock.awake.now(io).nanoseconds),
    };
}

//
// The process's resident memory in bytes and its thread count.
//
pub fn readMemoryAndThreads(io: std.Io, status_path: []const u8) !struct {
    resident_bytes: u64,
    threads: u64,
} {
    var buffer: [file_buffer_size]u8 = undefined;
    const status_text = try readFile(io, status_path, &buffer);
    const resident_kilobytes = parseStatusNumber(status_text, "VmRSS:") orelse return error.UnexpectedStatus;
    const threads = parseStatusNumber(status_text, "Threads:") orelse return error.UnexpectedStatus;
    return .{
        .resident_bytes = resident_kilobytes * 1024,
        .threads = threads,
    };
}

//
// The descriptors the process holds and how many of them are sockets, from the entries of /proc/self/fd. The descriptor that holds
// that directory open while it is read is not counted.
//
pub fn readDescriptorCounts(io: std.Io, descriptors_path: []const u8) !DescriptorCounts {
    var directory = try std.Io.Dir.cwd().openDir(io, descriptors_path, .{
        .iterate = true,
    });
    defer directory.close(io);
    var counts: DescriptorCounts = .{
        .descriptors = 0,
        .sockets = 0,
    };
    var entries = directory.iterate();
    var visited: u32 = 0;
    while (visited < descriptors_max) {
        const entry = try entries.next(io) orelse break;
        visited += 1;
        var link_buffer: [64]u8 = undefined;
        // A descriptor that another thread closes between the listing and this read has no link left, and is not counted. A
        // /proc/self/fd entry is always a link, so an entry that is not one is skipped in the same way.
        const link_length = directory.readLink(io, entry.name, &link_buffer) catch |err| switch (err) {
            error.FileNotFound, error.NotLink => continue,
            else => return err,
        };
        counts.descriptors += 1;
        if (isSocketLink(link_buffer[0..link_length])) {
            counts.sockets += 1;
        }
    }
    return counts;
}

//
// The first battery under the power supply directory (/sys/class/power_supply), or null on a machine with none.
//
pub fn readBattery(io: std.Io, power_supply_path: []const u8) !?BatteryReading {
    var directory = std.Io.Dir.cwd().openDir(io, power_supply_path, .{
        .iterate = true,
    }) catch |err| {
        if (err == error.FileNotFound) {
            return null;
        }
        return err;
    };
    defer directory.close(io);
    var entries = directory.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "BAT")) {
            var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
            var text_buffer: [64]u8 = undefined;
            const capacity_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}/capacity", .{ power_supply_path, entry.name });
            const level = parseNumber(try readFile(io, capacity_path, &text_buffer)) orelse return error.UnexpectedCapacity;
            const status_path = try std.fmt.bufPrint(&path_buffer, "{s}/{s}/status", .{ power_supply_path, entry.name });
            return .{
                .level = level,
                .charging = parseBatteryCharging(try readFile(io, status_path, &text_buffer)),
            };
        }
    }
    return null;
}

//
// Reads every metric and submits each to the emitter, which has `emit(metric_id, value)`. CPU usage needs the reading before, which it
// takes and replaces with the one it reads. A metric that cannot be read is reported on standard error and skipped, and the others are
// still submitted.
//
pub fn sampleAll(io: std.Io, sources: Sources, previous: *CpuReading, emitter: anytype) void {
    if (readCpuReading(io, sources.stat_path)) |current| {
        emitter.emit(cpu_usage_metric, cpuUsage(previous.*, current));
        previous.* = current;
    }
    else |err| {
        std.debug.print("Telemetry: CPU time could not be read: {s}\n", .{@errorName(err)});
    }
    if (readMemoryAndThreads(io, sources.status_path)) |reading| {
        emitter.emit(memory_resident_metric, reading.resident_bytes);
        emitter.emit(threads_metric, reading.threads);
    }
    else |err| {
        std.debug.print("Telemetry: memory and threads could not be read: {s}\n", .{@errorName(err)});
    }
    if (readDescriptorCounts(io, sources.descriptors_path)) |counts| {
        // The directory's own descriptor, which holds it open while it is read, is in the listing.
        emitter.emit(file_descriptors_metric, counts.descriptors - sources.listing_descriptors);
        emitter.emit(sockets_metric, counts.sockets);
    }
    else |err| {
        std.debug.print("Telemetry: descriptors could not be read: {s}\n", .{@errorName(err)});
    }
    if (readBattery(io, sources.power_supply_path)) |maybe_battery| {
        if (maybe_battery) |battery| {
            emitter.emit(battery_level_metric, battery.level);
            if (battery.charging) {
                emitter.emit(battery_charging_metric, 1);
            }
            else {
                emitter.emit(battery_charging_metric, 0);
            }
        }
    }
    else |err| {
        std.debug.print("Telemetry: the battery could not be read: {s}\n", .{@errorName(err)});
    }
}

//
// The core's telemetry, as the sampler's core argument has it: `enabled()`, `emit(metric_id, value)` and `flush()`.
//
pub const CoreTelemetry = struct {
    pub fn enabled(_: CoreTelemetry) bool {
        return photosphere_telemetry_enabled();
    }

    pub fn emit(_: CoreTelemetry, metric_id: u32, value: u64) void {
        photosphere_telemetry_emit(metric_id, value);
    }

    pub fn flush(_: CoreTelemetry) void {
        photosphere_telemetry_flush();
    }
};

//
// One wake of the sampler: when the core says telemetry is on, samples every metric and flushes. Returns whether it sampled.
//
pub fn sampleWhenEnabled(io: std.Io, sources: Sources, previous: *CpuReading, core: anytype) bool {
    if (!core.enabled()) {
        return false;
    }
    sampleAll(io, sources, previous, core);
    core.flush();
    return true;
}

//
// The sampler: takes the first CPU reading, then wakes after each interval, up to wakes_max times, and on each asks the core whether
// telemetry is on and, while it is, samples and flushes. Returns how many wakes it made. The app gives it a number of wakes that it
// never reaches.
//
pub fn runSampler(io: std.Io, sources: Sources, interval: std.Io.Duration, wakes_max: u64, core: anytype) u64 {
    var previous = readCpuReading(io, sources.stat_path) catch |err| {
        std.debug.print("Telemetry: the sampler could not start: {s}\n", .{@errorName(err)});
        return 0;
    };
    var wakes: u64 = 0;
    while (wakes < wakes_max) {
        // A sleep ends early only when its task is cancelled, and nothing cancels the sampler's own Io.
        io.sleep(interval, .awake) catch unreachable;
        wakes += 1;
        _ = sampleWhenEnabled(io, sources, &previous, core);
    }
    return wakes;
}

//
// Starts a thread that runs the sampler with the given sources, interval and number of wakes, against the given core, and returns it.
// The app's sampler is this with the system's sources and a number of wakes it never reaches.
//
pub fn spawnSampler(sources: Sources, interval: std.Io.Duration, wakes_max: u64, core: anytype) !std.Thread {
    const Thread = struct {
        fn run(thread_sources: Sources, thread_interval: std.Io.Duration, thread_wakes_max: u64, thread_core: @TypeOf(core)) void {
            var threaded: std.Io.Threaded = .init_single_threaded;
            _ = runSampler(threaded.io(), thread_sources, thread_interval, thread_wakes_max, thread_core);
        }
    };
    return try std.Thread.spawn(.{}, Thread.run, .{ sources, interval, wakes_max, core });
}

//
// Starts the sampler thread, which runs for the life of the app.
//
pub fn startSampler() !void {
    std.debug.assert(builtin.os.tag == .linux);
    const thread = try spawnSampler(system_sources, .fromSeconds(sample_interval_seconds), std.math.maxInt(u64), CoreTelemetry{});
    thread.detach();
}
