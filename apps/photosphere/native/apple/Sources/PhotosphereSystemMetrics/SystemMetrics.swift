//
// The macOS and iOS native apps' sampler: a thread of its own that wakes once a minute and, while telemetry is on, reads the
// process's CPU time, memory footprint, threads, file descriptors, sockets and the battery, submits each to the core's telemetry and
// flushes. Both apps compile this one file. The core's functions come through photosphere-telemetry.h, the projects' bridging header.
//

import Foundation
// The Swift package of the tests gives the core's functions as a module. The Xcode projects give them through the bridging header.
#if canImport(CTelemetry)
import CTelemetry
#endif
#if os(iOS)
import UIKit
#else
import IOKit.ps
#endif

// Reads the process's metrics and submits them to the core.
enum SystemMetrics {
    // The metric numbers, as the core numbers them (the Metric enum of packages-zig/photosphere-core/src/lib/telemetry-metrics.zig).
    static let cpuUsageMetric: UInt32 = 0
    static let memoryResidentMetric: UInt32 = 1
    static let threadsMetric: UInt32 = 2
    static let fileDescriptorsMetric: UInt32 = 3
    static let socketsMetric: UInt32 = 4
    static let batteryLevelMetric: UInt32 = 5
    static let batteryChargingMetric: UInt32 = 6

    // Seconds between samples, and between flushes.
    static let sampleIntervalSeconds: TimeInterval = 60

    // The most descriptors looked at. A process whose limit is higher is read up to this number, so the count is bounded.
    static let descriptorsMax: Int32 = 1 << 20

    // A point in the process's life: the CPU time it has used and the time on the clock, both in nanoseconds.
    struct CpuReading {
        // CPU time the process has used, in nanoseconds.
        var cpuNanoseconds: UInt64

        // A monotonic clock, in nanoseconds.
        var wallNanoseconds: UInt64
    }

    // CPU usage between two readings, in thousandths of a percent of one CPU: a process that used one CPU fully is 100000. A second
    // reading no later than the first is 0.
    static func cpuUsage(previous: CpuReading, current: CpuReading) -> UInt64 {
        if current.wallNanoseconds <= previous.wallNanoseconds {
            return 0
        }
        if current.cpuNanoseconds <= previous.cpuNanoseconds {
            return 0
        }
        return (current.cpuNanoseconds - previous.cpuNanoseconds) * 100_000 / (current.wallNanoseconds - previous.wallNanoseconds)
    }

    // The process's CPU time and the clock, read now. The CPU time is the user and system time of every thread the process has had,
    // which getrusage totals.
    static func readCpuReading() -> CpuReading? {
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) != 0 {
            return nil
        }
        let microseconds = UInt64(usage.ru_utime.tv_sec) * 1_000_000 + UInt64(usage.ru_utime.tv_usec)
            + UInt64(usage.ru_stime.tv_sec) * 1_000_000 + UInt64(usage.ru_stime.tv_usec)
        return CpuReading(cpuNanoseconds: microseconds * 1000, wallNanoseconds: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
    }

    // The memory the process counts against its limit in bytes: phys_footprint, which iOS uses to end an app that holds too much.
    static func readMemoryFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integers in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integers, &count)
            }
        }
        if result != KERN_SUCCESS {
            return nil
        }
        return info.phys_footprint
    }

    // The threads of the process. The list task_threads returns and the send right to each thread are given back.
    static func readThreadCount() -> UInt64? {
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        if task_threads(mach_task_self_, &threads, &count) != KERN_SUCCESS {
            return nil
        }
        guard let list = threads else {
            return nil
        }
        for index in 0..<Int(count) {
            mach_port_deallocate(mach_task_self_, list[index])
        }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_t>.size))
        return UInt64(count)
    }

    // The descriptors the process has open and how many of them are sockets, found by asking each number up to the process's limit.
    static func readDescriptorCounts() -> (descriptors: UInt64, sockets: UInt64) {
        var descriptors: UInt64 = 0
        var sockets: UInt64 = 0
        let limit = min(getdtablesize(), descriptorsMax)
        for descriptor in 0..<limit {
            if fcntl(descriptor, F_GETFD) == -1 {
                continue
            }
            descriptors += 1
            var status = stat()
            if fstat(descriptor, &status) == 0 && (status.st_mode & S_IFMT) == S_IFSOCK {
                sockets += 1
            }
        }
        return (descriptors, sockets)
    }

    // The battery's charge in percent from the capacity and the capacity at full, or nil when either is not given.
    static func batteryPercent(current: Int?, maximum: Int?) -> UInt64? {
        guard let current = current, let maximum = maximum else {
            return nil
        }
        if current < 0 || maximum <= 0 {
            return nil
        }
        return UInt64(current * 100 / maximum)
    }

    // The battery from UIDevice's level, which is 0 to 1 or -1 when the device does not report one (the simulator), or nil for none.
    static func batteryFromDevice(level: Float, charging: Bool) -> (level: UInt64, charging: Bool)? {
        if level < 0 {
            return nil
        }
        return (UInt64((level * 100).rounded()), charging)
    }

    #if os(iOS)
    // The battery, or nil on a device that does not report one. UIKit is read on the main thread.
    static func readBattery() -> (level: UInt64, charging: Bool)? {
        var level: Float = -1
        var charging = false
        DispatchQueue.main.sync {
            UIDevice.current.isBatteryMonitoringEnabled = true
            level = UIDevice.current.batteryLevel
            charging = UIDevice.current.batteryState == .charging
        }
        return batteryFromDevice(level: level, charging: charging)
    }
    #else
    // The first internal battery among the power sources, or nil on a Mac with none.
    static func readBattery() -> (level: UInt64, charging: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return nil
        }
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            if description[kIOPSTypeKey] as? String != kIOPSInternalBatteryType {
                continue
            }
            guard let level = batteryPercent(current: description[kIOPSCurrentCapacityKey] as? Int, maximum: description[kIOPSMaxCapacityKey] as? Int) else {
                continue
            }
            return (level, description[kIOPSIsChargingKey] as? Bool ?? false)
        }
        return nil
    }
    #endif

    // Reads every metric and submits each through emit. CPU usage needs the reading before, which previous holds and is replaced with
    // the one read. A metric that cannot be read is logged and skipped, and the others are still submitted.
    static func sampleAll(previous: inout CpuReading, emit: (UInt32, UInt64) -> Void) {
        if let current = readCpuReading() {
            emit(cpuUsageMetric, cpuUsage(previous: previous, current: current))
            previous = current
        }
        else {
            NSLog("Telemetry: CPU time could not be read")
        }
        if let footprint = readMemoryFootprint() {
            emit(memoryResidentMetric, footprint)
        }
        else {
            NSLog("Telemetry: memory could not be read")
        }
        if let threads = readThreadCount() {
            emit(threadsMetric, threads)
        }
        else {
            NSLog("Telemetry: threads could not be read")
        }
        let counts = readDescriptorCounts()
        emit(fileDescriptorsMetric, counts.descriptors)
        emit(socketsMetric, counts.sockets)
        if let battery = readBattery() {
            emit(batteryLevelMetric, battery.level)
            if battery.charging {
                emit(batteryChargingMetric, 1)
            }
            else {
                emit(batteryChargingMetric, 0)
            }
        }
    }

    // The sampler: takes the first CPU reading, then sleeps the interval, up to wakesMax times, and on each wake samples and flushes
    // when the core says telemetry is on. Returns how many wakes it made. The app gives it a number of wakes that it never reaches.
    static func run(interval: TimeInterval, wakesMax: UInt64, enabled: () -> Bool, emit: (UInt32, UInt64) -> Void, flush: () -> Void) -> UInt64 {
        guard var previous = readCpuReading() else {
            NSLog("Telemetry: the sampler could not start")
            return 0
        }
        var wakes: UInt64 = 0
        while wakes < wakesMax && !Thread.current.isCancelled {
            Thread.sleep(forTimeInterval: interval)
            wakes += 1
            if enabled() {
                sampleAll(previous: &previous, emit: emit)
                flush()
            }
        }
        return wakes
    }

    // Starts a thread that runs the sampler against the core's functions every interval, for the life of the process, and returns it.
    static func spawn(interval: TimeInterval) -> Thread {
        let thread = Thread {
            _ = run(
                interval: interval,
                wakesMax: UInt64.max,
                enabled: { photosphere_telemetry_enabled() },
                emit: { metric, value in photosphere_telemetry_emit(metric, value) },
                flush: { photosphere_telemetry_flush() })
        }
        thread.name = "telemetry-sampler"
        thread.start()
        return thread
    }

    // Starts the app's sampler thread, which wakes every minute.
    static func start() {
        _ = spawn(interval: sampleIntervalSeconds)
    }
}
