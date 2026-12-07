import Darwin
import Foundation

/// CPU time, physical footprint and thread count of a process (this one or the app).
struct ProcessSample: Codable, Equatable {
    var time: Double
    var cpuSeconds: Double
    var footprintBytes: UInt64
    var threads: Int
}

enum ProcessMetrics {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// Samples `pid` with `proc_pid_rusage` and `proc_pidinfo`; nil if the process is gone.
    static func sample(pid: pid_t = getpid()) -> ProcessSample? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0 else { return nil }
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size)
        guard read == size else { return nil }
        // rusage CPU times are in Mach absolute-time units on Apple Silicon.
        let ticks = usage.ri_user_time + usage.ri_system_time
        let cpu = Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
        return ProcessSample(time: HostClock.nowSeconds(), cpuSeconds: cpu, footprintBytes: usage.ri_phys_footprint,
                             threads: Int(task.pti_threadnum))
    }

    /// Average CPU over the interval between two samples, in percent of one core.
    static func cpuPercent(from start: ProcessSample, to end: ProcessSample) -> Double? {
        let wall = end.time - start.time
        guard wall > 0 else { return nil }
        return (end.cpuSeconds - start.cpuSeconds) / wall * 100
    }
}

/// Measures how long the main thread fails to service its run loop: a 5 ms repeating timer
/// records the lateness of each fire (the "main-thread stall").
final class MainThreadStallMonitor {
    private let interval: TimeInterval = 0.005
    private var timer: Timer?
    private var lastFire: Double = 0
    private(set) var gaps: [(time: Double, stallMs: Double)] = []

    func start() {
        lastFire = HostClock.nowSeconds()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in self?.fire() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func fire() {
        let now = HostClock.nowSeconds()
        let stall = max(0, (now - lastFire - interval) * 1000)
        lastFire = now
        gaps.append((now, stall))
        if gaps.count > 200_000 { gaps.removeFirst(100_000) }
    }

    /// The longest stall that ended inside the window.
    func maxStallMs(from start: Double, to end: Double) -> Double {
        gaps.lazy.filter { $0.time >= start && $0.time <= end }.map(\.stallMs).max() ?? 0
    }
}
