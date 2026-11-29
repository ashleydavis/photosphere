//
// The Windows native app's sampler: a thread of its own that wakes once a minute and, while telemetry is on, reads the process's CPU
// time, working set, threads, handles, sockets and the battery, submits each to the core's telemetry and flushes. The readers are
// compiled on Windows alone. The parsers and the arithmetic are plain functions that run, and are tested, on every platform.
//

const std = @import("std");
const builtin = @import("builtin");

// The functions the core library exports (packages-zig/photosphere-core/src/lib/telemetry-metrics.zig). They are declared only
// on Windows, the one platform whose sampler calls them.
const core = if (builtin.os.tag == .windows) struct {
    extern fn photosphere_telemetry_enabled() bool;
    extern fn photosphere_telemetry_emit(metric_id: u32, value: u64) void;
    extern fn photosphere_telemetry_flush() void;
} else struct {};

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

// The size of the buffer a connection table is read into: 256 KiB holds about 10,000 IPv4 TCP rows, far more than the machine has
// connections for this process. A table that does not fit is an error.
const table_buffer_size = 256 * 1024;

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
// A battery's charge and whether it is charging.
//
pub const BatteryReading = struct {
    // The charge, in percent.
    level: u64,

    // Whether the battery is charging.
    charging: bool,
};

//
// What the four connection tables look like in memory: a count of rows (a u32) and then the rows, which each end in the process id that
// owns them (a u32) at a fixed offset.
//
pub const ConnectionTable = struct {
    // The size of one row, in bytes.
    row_size: usize,

    // Where the owning process id is in a row.
    owner_offset: usize,
};

// The rows of GetExtendedTcpTable with TCP_TABLE_OWNER_PID_ALL for IPv4: MIB_TCPROW_OWNER_PID, six DWORDs.
pub const tcp4_table: ConnectionTable = .{
    .row_size = 24,
    .owner_offset = 20,
};

// The same for IPv6: MIB_TCP6ROW_OWNER_PID, 16 + 4 + 4 + 16 + 4 + 4 + 4 + 4 bytes.
pub const tcp6_table: ConnectionTable = .{
    .row_size = 56,
    .owner_offset = 52,
};

// GetExtendedUdpTable with UDP_TABLE_OWNER_PID for IPv4: MIB_UDPROW_OWNER_PID, three DWORDs.
pub const udp4_table: ConnectionTable = .{
    .row_size = 12,
    .owner_offset = 8,
};

// The same for IPv6: MIB_UDP6ROW_OWNER_PID, 16 + 4 + 4 + 4 bytes.
pub const udp6_table: ConnectionTable = .{
    .row_size = 28,
    .owner_offset = 24,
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
// A Windows FILETIME's duration, in units of 100 nanoseconds, as nanoseconds.
//
pub fn fileTimeNanoseconds(low: u32, high: u32) u64 {
    const hundreds: u64 = (@as(u64, high) << 32) | low;
    return hundreds * 100;
}

//
// How many rows of a connection table the process owns. The table is a count of rows and then the rows. A table whose count says more
// rows than its bytes hold is not one, and gives null.
//
pub fn countOwnedRows(table: []const u8, layout: ConnectionTable, process_id: u32) ?u64 {
    if (table.len < 4) {
        return null;
    }
    const row_count = std.mem.readInt(u32, table[0..4], .little);
    // The row count is checked against the bytes before any row is read, so a wrong count cannot read past the table.
    if (row_count > @divFloor(table.len - 4, layout.row_size)) {
        return null;
    }
    var owned: u64 = 0;
    for (0..row_count) |row| {
        const owner_start = 4 + row * layout.row_size + layout.owner_offset;
        const owner = std.mem.readInt(u32, table[owner_start..][0..4], .little);
        if (owner == process_id) {
            owned += 1;
        }
    }
    return owned;
}

//
// The battery reading of Windows' SYSTEM_POWER_STATUS: BatteryFlag has 128 set when the machine has no battery, 8 when it charges,
// and BatteryLifePercent is 255 when the charge is not known. Null when there is no battery or no known charge.
//
pub fn parseBattery(battery_flag: u8, battery_life_percent: u8) ?BatteryReading {
    if (battery_flag & 128 != 0) {
        return null;
    }
    if (battery_life_percent > 100) {
        return null;
    }
    return .{
        .level = battery_life_percent,
        .charging = battery_flag & 8 != 0,
    };
}

//
// The Windows functions and types the readers use, declared here as the Windows native calls file declares its own, and compiled on
// Windows alone.
//
const win = if (builtin.os.tag == .windows) struct {
    const DWORD = u32;
    const BOOL = i32;
    const HANDLE = *anyopaque;

    const FILETIME = extern struct {
        low: DWORD,
        high: DWORD,
    };

    // PROCESS_MEMORY_COUNTERS, whose WorkingSetSize is the process's resident memory.
    const ProcessMemoryCounters = extern struct {
        size: DWORD,
        page_fault_count: DWORD,
        peak_working_set_size: usize,
        working_set_size: usize,
        quota_peak_paged_pool_usage: usize,
        quota_paged_pool_usage: usize,
        quota_peak_non_paged_pool_usage: usize,
        quota_non_paged_pool_usage: usize,
        pagefile_usage: usize,
        peak_pagefile_usage: usize,
    };

    // THREADENTRY32, of which the owning process is read.
    const ThreadEntry32 = extern struct {
        size: DWORD,
        usage: DWORD,
        thread_id: DWORD,
        owner_process_id: DWORD,
        base_priority: i32,
        delta_priority: i32,
        flags: DWORD,
    };

    // SYSTEM_POWER_STATUS.
    const SystemPowerStatus = extern struct {
        ac_line_status: u8,
        battery_flag: u8,
        battery_life_percent: u8,
        system_status_flag: u8,
        battery_life_time: DWORD,
        battery_full_life_time: DWORD,
    };

    const th32cs_snapshot_thread: DWORD = 4;
    const no_error: DWORD = 0;
    const error_insufficient_buffer: DWORD = 122;
    const af_inet: DWORD = 2;
    const af_inet6: DWORD = 23;
    const tcp_table_owner_pid_all: DWORD = 5;
    const udp_table_owner_pid: DWORD = 1;

    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) HANDLE;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
    extern "kernel32" fn GetProcessTimes(process: HANDLE, creation: *FILETIME, exit: *FILETIME, kernel: *FILETIME, user: *FILETIME) callconv(.winapi) BOOL;
    extern "kernel32" fn K32GetProcessMemoryInfo(process: HANDLE, counters: *ProcessMemoryCounters, size: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn GetProcessHandleCount(process: HANDLE, count: *DWORD) callconv(.winapi) BOOL;
    // Returns INVALID_HANDLE_VALUE, which is all bits set, when it fails.
    extern "kernel32" fn CreateToolhelp32Snapshot(flags: DWORD, process_id: DWORD) callconv(.winapi) HANDLE;
    extern "kernel32" fn Thread32First(snapshot: HANDLE, entry: *ThreadEntry32) callconv(.winapi) BOOL;
    extern "kernel32" fn Thread32Next(snapshot: HANDLE, entry: *ThreadEntry32) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetSystemPowerStatus(status: *SystemPowerStatus) callconv(.winapi) BOOL;
    extern "iphlpapi" fn GetExtendedTcpTable(table: ?*anyopaque, size: *DWORD, order: BOOL, family: DWORD, table_class: DWORD, reserved: DWORD) callconv(.winapi) DWORD;
    extern "iphlpapi" fn GetExtendedUdpTable(table: ?*anyopaque, size: *DWORD, order: BOOL, family: DWORD, table_class: DWORD, reserved: DWORD) callconv(.winapi) DWORD;
} else struct {};

//
// The process's CPU time (kernel and user) and the clock, read now.
//
fn readCpuReading(io: std.Io) !CpuReading {
    var creation: win.FILETIME = undefined;
    var exit: win.FILETIME = undefined;
    var kernel: win.FILETIME = undefined;
    var user: win.FILETIME = undefined;
    if (win.GetProcessTimes(win.GetCurrentProcess(), &creation, &exit, &kernel, &user) == 0) {
        return error.ProcessTimesUnavailable;
    }
    return .{
        .cpu_nanoseconds = fileTimeNanoseconds(kernel.low, kernel.high) + fileTimeNanoseconds(user.low, user.high),
        .wall_nanoseconds = @intCast(std.Io.Clock.awake.now(io).nanoseconds),
    };
}

//
// The process's working set, in bytes.
//
fn readWorkingSet() !u64 {
    var counters: win.ProcessMemoryCounters = undefined;
    counters.size = @sizeOf(win.ProcessMemoryCounters);
    if (win.K32GetProcessMemoryInfo(win.GetCurrentProcess(), &counters, @sizeOf(win.ProcessMemoryCounters)) == 0) {
        return error.MemoryInfoUnavailable;
    }
    return counters.working_set_size;
}

//
// The process's handle count, which is Windows' file descriptors.
//
fn readHandleCount() !u64 {
    var count: win.DWORD = 0;
    if (win.GetProcessHandleCount(win.GetCurrentProcess(), &count) == 0) {
        return error.HandleCountUnavailable;
    }
    return count;
}

//
// The threads of this process, counted in a snapshot of every thread on the machine.
//
fn readThreadCount() !u64 {
    const snapshot = win.CreateToolhelp32Snapshot(win.th32cs_snapshot_thread, 0);
    if (@intFromPtr(snapshot) == std.math.maxInt(usize)) {
        return error.ThreadSnapshotUnavailable;
    }
    defer _ = win.CloseHandle(snapshot);
    var entry: win.ThreadEntry32 = undefined;
    entry.size = @sizeOf(win.ThreadEntry32);
    if (win.Thread32First(snapshot, &entry) == 0) {
        return error.ThreadSnapshotUnavailable;
    }
    const process_id = win.GetCurrentProcessId();
    var count: u64 = 0;
    // A machine has far fewer than a million threads, so the walk is bounded.
    var visited: u32 = 0;
    while (visited < 1 << 20) {
        visited += 1;
        if (entry.owner_process_id == process_id) {
            count += 1;
        }
        if (win.Thread32Next(snapshot, &entry) == 0) {
            break;
        }
    }
    return count;
}

//
// The sockets this process holds: its TCP and UDP rows, over IPv4 and IPv6, each table read into the buffer.
//
pub fn readSocketCount(buffer: []align(4) u8) !u64 {
    const process_id = win.GetCurrentProcessId();
    var total: u64 = 0;
    inline for ([_]struct {
        layout: ConnectionTable,
        family: win.DWORD,
        tcp: bool,
    }{
        .{
            .layout = tcp4_table,
            .family = win.af_inet,
            .tcp = true,
        },
        .{
            .layout = tcp6_table,
            .family = win.af_inet6,
            .tcp = true,
        },
        .{
            .layout = udp4_table,
            .family = win.af_inet,
            .tcp = false,
        },
        .{
            .layout = udp6_table,
            .family = win.af_inet6,
            .tcp = false,
        },
    }) |kind| {
        var size: win.DWORD = @intCast(buffer.len);
        var result: win.DWORD = undefined;
        if (kind.tcp) {
            result = win.GetExtendedTcpTable(buffer.ptr, &size, 0, kind.family, win.tcp_table_owner_pid_all, 0);
        }
        else {
            result = win.GetExtendedUdpTable(buffer.ptr, &size, 0, kind.family, win.udp_table_owner_pid, 0);
        }
        if (result == win.error_insufficient_buffer) {
            return error.ConnectionTableTooLarge;
        }
        if (result != win.no_error) {
            return error.ConnectionTableUnavailable;
        }
        total += countOwnedRows(buffer[0..size], kind.layout, process_id) orelse return error.UnexpectedConnectionTable;
    }
    return total;
}

//
// The battery, or null on a machine with none.
//
fn readBattery() !?BatteryReading {
    var status: win.SystemPowerStatus = undefined;
    if (win.GetSystemPowerStatus(&status) == 0) {
        return error.PowerStatusUnavailable;
    }
    return parseBattery(status.battery_flag, status.battery_life_percent);
}

//
// Reads every metric and submits each to the emitter, which has `emit(metric_id, value)`. CPU usage needs the reading before, which it
// takes and replaces with the one it reads. A metric that cannot be read is reported on standard error and skipped, and the others are
// still submitted.
//
pub fn sampleAll(io: std.Io, previous: *CpuReading, table_buffer: []align(4) u8, emitter: anytype) void {
    if (readCpuReading(io)) |current| {
        emitter.emit(cpu_usage_metric, cpuUsage(previous.*, current));
        previous.* = current;
    }
    else |err| {
        std.debug.print("Telemetry: CPU time could not be read: {s}\n", .{@errorName(err)});
    }
    if (readWorkingSet()) |bytes| {
        emitter.emit(memory_resident_metric, bytes);
    }
    else |err| {
        std.debug.print("Telemetry: memory could not be read: {s}\n", .{@errorName(err)});
    }
    if (readThreadCount()) |count| {
        emitter.emit(threads_metric, count);
    }
    else |err| {
        std.debug.print("Telemetry: threads could not be read: {s}\n", .{@errorName(err)});
    }
    if (readHandleCount()) |count| {
        emitter.emit(file_descriptors_metric, count);
    }
    else |err| {
        std.debug.print("Telemetry: handles could not be read: {s}\n", .{@errorName(err)});
    }
    if (readSocketCount(table_buffer)) |count| {
        emitter.emit(sockets_metric, count);
    }
    else |err| {
        std.debug.print("Telemetry: sockets could not be read: {s}\n", .{@errorName(err)});
    }
    if (readBattery()) |maybe_battery| {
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
// The core's telemetry, as the sampler's telemetry argument has it: `enabled()`, `emit(metric_id, value)` and `flush()`.
//
const CoreTelemetry = struct {
    pub fn enabled(_: CoreTelemetry) bool {
        return core.photosphere_telemetry_enabled();
    }

    pub fn emit(_: CoreTelemetry, metric_id: u32, value: u64) void {
        core.photosphere_telemetry_emit(metric_id, value);
    }

    pub fn flush(_: CoreTelemetry) void {
        core.photosphere_telemetry_flush();
    }
};

//
// One wake of the sampler: when the core says telemetry is on, samples every metric and flushes. Returns whether it sampled.
//
pub fn sampleWhenEnabled(io: std.Io, previous: *CpuReading, table_buffer: []align(4) u8, telemetry: anytype) bool {
    if (!telemetry.enabled()) {
        return false;
    }
    sampleAll(io, previous, table_buffer, telemetry);
    telemetry.flush();
    return true;
}

//
// The sampler: takes the first CPU reading, then wakes after each interval, up to wakes_max times, and on each asks the core whether
// telemetry is on and, while it is, samples and flushes. Returns how many wakes it made. The app gives it a number of wakes that it
// never reaches.
//
pub fn runSampler(io: std.Io, table_buffer: []align(4) u8, interval: std.Io.Duration, wakes_max: u64, telemetry: anytype) u64 {
    var previous = readCpuReading(io) catch |err| {
        std.debug.print("Telemetry: the sampler could not start: {s}\n", .{@errorName(err)});
        return 0;
    };
    var wakes: u64 = 0;
    while (wakes < wakes_max) {
        // A sleep ends early only when its task is cancelled, and nothing cancels the sampler's own Io.
        io.sleep(interval, .awake) catch unreachable;
        wakes += 1;
        _ = sampleWhenEnabled(io, &previous, table_buffer, telemetry);
    }
    return wakes;
}

//
// The sampler thread, which runs for the life of the app. Its buffer for the connection tables is the thread's own.
//
fn samplerLoop() void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    var table_buffer: [table_buffer_size]u8 align(4) = undefined;
    _ = runSampler(threaded.io(), &table_buffer, .fromSeconds(sample_interval_seconds), std.math.maxInt(u64), CoreTelemetry{});
}

//
// Starts the sampler thread, which runs for the life of the app.
//
pub fn startSampler() !void {
    std.debug.assert(builtin.os.tag == .windows);
    const thread = try std.Thread.spawn(.{}, samplerLoop, .{});
    thread.detach();
}
