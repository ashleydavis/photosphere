//
// The tests of the macOS and iOS native apps' sampler. They run on a Mac, so the iOS-only battery code is not run by them.
//

import CTelemetry
import Foundation
import XCTest
@testable import PhotosphereSystemMetrics

final class SystemMetricsTests: XCTestCase {
    func testCpuUsageIsThousandthsOfAPercentOfOneCpu() {
        let previous = SystemMetrics.CpuReading(cpuNanoseconds: 1_000_000_000, wallNanoseconds: 10_000_000_000)
        // Half a CPU for 60 seconds.
        let half = SystemMetrics.CpuReading(cpuNanoseconds: 31_000_000_000, wallNanoseconds: 70_000_000_000)
        XCTAssertEqual(SystemMetrics.cpuUsage(previous: previous, current: half), 50_000)
        // Two CPUs fully used.
        let two = SystemMetrics.CpuReading(cpuNanoseconds: 121_000_000_000, wallNanoseconds: 70_000_000_000)
        XCTAssertEqual(SystemMetrics.cpuUsage(previous: previous, current: two), 200_000)
    }

    func testCpuUsageIsZeroWhenNoTimePassedTheClockWentBackOrNoCpuWasUsed() {
        let previous = SystemMetrics.CpuReading(cpuNanoseconds: 5, wallNanoseconds: 100)
        XCTAssertEqual(SystemMetrics.cpuUsage(previous: previous, current: previous), 0)
        XCTAssertEqual(SystemMetrics.cpuUsage(previous: previous, current: SystemMetrics.CpuReading(cpuNanoseconds: 9, wallNanoseconds: 50)), 0)
        XCTAssertEqual(SystemMetrics.cpuUsage(previous: previous, current: SystemMetrics.CpuReading(cpuNanoseconds: 5, wallNanoseconds: 200)), 0)
        XCTAssertEqual(SystemMetrics.cpuUsage(previous: previous, current: SystemMetrics.CpuReading(cpuNanoseconds: 3, wallNanoseconds: 200)), 0)
    }

    func testBatteryPercentScalesTheCapacityAndIsNilWhenItIsNotGiven() {
        XCTAssertEqual(SystemMetrics.batteryPercent(current: 87, maximum: 100), 87)
        XCTAssertEqual(SystemMetrics.batteryPercent(current: 3000, maximum: 6000), 50)
        XCTAssertNil(SystemMetrics.batteryPercent(current: nil, maximum: 100))
        XCTAssertNil(SystemMetrics.batteryPercent(current: 50, maximum: nil))
        XCTAssertNil(SystemMetrics.batteryPercent(current: -1, maximum: 100))
        XCTAssertNil(SystemMetrics.batteryPercent(current: 50, maximum: 0))
    }

    func testBatteryFromDeviceScalesTheLevelAndIsNilWhenTheDeviceReportsNone() {
        let charging = SystemMetrics.batteryFromDevice(level: 0.87, charging: true)
        XCTAssertEqual(charging?.level, 87)
        XCTAssertEqual(charging?.charging, true)
        let discharging = SystemMetrics.batteryFromDevice(level: 1.0, charging: false)
        XCTAssertEqual(discharging?.level, 100)
        XCTAssertEqual(discharging?.charging, false)
        XCTAssertEqual(SystemMetrics.batteryFromDevice(level: 0, charging: false)?.level, 0)
        XCTAssertNil(SystemMetrics.batteryFromDevice(level: -1, charging: true))
    }

    func testTheReadersReadTheRunningProcess() {
        let first = SystemMetrics.readCpuReading()
        XCTAssertNotNil(first)
        var sum: UInt64 = 0
        for number in 0..<20_000_000 {
            sum = sum &+ UInt64(number) &* UInt64(number)
        }
        XCTAssertNotEqual(sum, 1)
        let second = SystemMetrics.readCpuReading()
        XCTAssertNotNil(second)
        XCTAssertGreaterThan(second!.wallNanoseconds, first!.wallNanoseconds)
        XCTAssertGreaterThanOrEqual(second!.cpuNanoseconds, first!.cpuNanoseconds)

        XCTAssertGreaterThan(SystemMetrics.readMemoryFootprint() ?? 0, 1024 * 1024)
        XCTAssertGreaterThanOrEqual(SystemMetrics.readThreadCount() ?? 0, 1)
        let counts = SystemMetrics.readDescriptorCounts()
        XCTAssertGreaterThanOrEqual(counts.descriptors, 3)
        XCTAssertLessThanOrEqual(counts.sockets, counts.descriptors)
    }

    func testReadDescriptorCountsCountsASocketThatIsOpened() {
        let before = SystemMetrics.readDescriptorCounts()
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        let after = SystemMetrics.readDescriptorCounts()
        close(descriptor)
        XCTAssertEqual(after.descriptors, before.descriptors + 1)
        XCTAssertEqual(after.sockets, before.sockets + 1)
    }

    func testReadBatteryIsNilOrAPercentage() {
        if let battery = SystemMetrics.readBattery() {
            XCTAssertLessThanOrEqual(battery.level, 100)
        }
    }

    func testSampleAllSubmitsEveryMetricOfTheProcess() {
        guard var previous = SystemMetrics.readCpuReading() else {
            XCTFail("the process's CPU time could not be read")
            return
        }
        var metrics: [UInt32] = []
        SystemMetrics.sampleAll(previous: &previous) { metric, _ in
            metrics.append(metric)
        }
        // CPU, memory, threads, descriptors and sockets, then the battery's two when the Mac has one.
        XCTAssertTrue(metrics.count == 5 || metrics.count == 7)
        XCTAssertEqual(Array(metrics.prefix(5)), [0, 1, 2, 3, 4])
    }

    func testRunWakesTheGivenNumberOfTimesAndSamplesOnEachWakeWhileTelemetryIsOn() {
        var emitted = 0
        var flushed = 0
        let wakes = SystemMetrics.run(interval: 0.001, wakesMax: 2, enabled: { true }, emit: { _, _ in emitted += 1 }, flush: { flushed += 1 })
        XCTAssertEqual(wakes, 2)
        XCTAssertEqual(flushed, 2)
        XCTAssertGreaterThanOrEqual(emitted, 10)
    }

    func testRunSamplesNothingWhileTelemetryIsOff() {
        var emitted = 0
        var flushed = 0
        let wakes = SystemMetrics.run(interval: 0.001, wakesMax: 3, enabled: { false }, emit: { _, _ in emitted += 1 }, flush: { flushed += 1 })
        XCTAssertEqual(wakes, 3)
        XCTAssertEqual(emitted, 0)
        XCTAssertEqual(flushed, 0)
    }

    func testSpawnRunsTheSamplerAgainstTheCoresFunctionsOnAThreadOfItsOwn() {
        photosphere_stub_reset()
        photosphere_stub_set_enabled(true)
        let thread = SystemMetrics.spawn(interval: 0.01)
        XCTAssertEqual(thread.name, "telemetry-sampler")
        let deadline = Date().addingTimeInterval(10)
        while photosphere_stub_flushes() == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        photosphere_stub_set_enabled(false)
        thread.cancel()
        XCTAssertGreaterThanOrEqual(photosphere_stub_flushes(), 1)
        XCTAssertGreaterThanOrEqual(photosphere_stub_emits(), 5)
    }

    func testStartStartsTheAppsSamplerWhichSleepsUntilItsFirstWake() {
        SystemMetrics.start()
    }
}
