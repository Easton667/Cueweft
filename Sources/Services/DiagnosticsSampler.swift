#if CUEWEFT_DIAGNOSTICS
import Darwin
import Foundation
import UIKit

struct DiagnosticsSample {
    let time: ContinuousClock.Instant
    let cpuUsage: Double?
    let memoryBytes: Int64?
    let batteryLevel: Double?
    let batteryState: UIDevice.BatteryState
    let thermalState: ProcessInfo.ThermalState
    let isLowPowerMode: Bool
}

/// 仅由前台诊断页采样。CPU 和内存取主 App 进程，电池和温度取整台设备。
@MainActor
struct DiagnosticsSampler {
    private var previousCPU: (time: ContinuousClock.Instant, totalSeconds: Double)?

    mutating func sample() -> DiagnosticsSample {
        let device = UIDevice.current
        let process = ProcessInfo.processInfo
        let level = device.batteryLevel
        let time = ContinuousClock().now
        return DiagnosticsSample(
            time: time,
            cpuUsage: sampleCPUUsage(at: time),
            memoryBytes: Self.sampleMemoryFootprint(),
            batteryLevel: level >= 0 ? Double(level) : nil,
            batteryState: device.batteryState,
            thermalState: process.thermalState,
            isLowPowerMode: process.isLowPowerModeEnabled
        )
    }

    private mutating func sampleCPUUsage(at time: ContinuousClock.Instant) -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else {
            previousCPU = nil
            return nil
        }

        let totalSeconds = Self.seconds(in: usage.ru_utime) + Self.seconds(in: usage.ru_stime)
        let previous = previousCPU
        previousCPU = (time, totalSeconds)
        guard let previous else { return nil }
        let elapsed = previous.time.duration(to: time).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        guard seconds > 0, totalSeconds >= previous.totalSeconds else { return nil }
        return (totalSeconds - previous.totalSeconds) / seconds
    }

    private static func seconds(in time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1e6
    }

    private static func sampleMemoryFootprint() -> Int64? {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        var count = mach_msg_type_number_t(capacity)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int64(exactly: info.phys_footprint)
    }
}

/// 只在诊断构建记时，不持有音频、识别内容或译文。
@MainActor
enum CaptionTimings {
    private static var started: ContinuousClock.Instant?
    private(set) static var preparation: Int?
    private(set) static var firstText: Int?
    private(set) static var translations: [Int] = []

    static func beginAnalysis() {
        started = ContinuousClock().now
        preparation = nil
        firstText = nil
    }

    static func analyzerReady() {
        if let started { preparation = elapsed(since: started) }
    }

    static func receivedText() {
        guard let started else { return }
        firstText = elapsed(since: started)
        self.started = nil
    }

    static func translated(since start: ContinuousClock.Instant) {
        if translations.count == 30 { translations.removeFirst() }
        translations.append(elapsed(since: start))
    }

    private static func elapsed(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: ContinuousClock().now).components
        return Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
    }
}
#endif
