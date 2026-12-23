import Darwin
import Foundation

/// Cheap machine-level context for the menu bar. No subprocess: `getloadavg` and
/// `host_statistics64` are direct syscalls, so polling this costs effectively nothing.
struct SystemStats {
    var loadPerCore: Double
    var cores: Int
    var memUsedPercent: Double?   // the three memory readings are nil when macOS refuses them
    var swapUsedMB: Int?
    /// Compressor occupancy matters more than "RAM used" on macOS: a Mac runs at 90%+
    /// used routinely and is fine, while a growing compressor is what actually precedes
    /// a thrash. Reported separately rather than folded into one number.
    var compressedMB: Int?

    static func read() -> SystemStats {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)

        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var usedPct: Double?, compressedMB: Int?
        if rc == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            let total = Double(ProcessInfo.processInfo.physicalMemory)
            let free = Double(stats.free_count) * page
            let speculative = Double(stats.speculative_count) * page
            usedPct = total > 0 ? max(0, min(100, (total - free - speculative) / total * 100)) : 0
            compressedMB = Int(Double(stats.compressor_page_count) * page / 1_048_576)
        }

        var swapMB: Int?
        var xsw = xsw_usage()
        var sz = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &xsw, &sz, nil, 0) == 0 {
            swapMB = Int(xsw.xsu_used / 1_048_576)
        }

        return SystemStats(loadPerCore: loads[0] / Double(cores), cores: cores,
                           memUsedPercent: usedPct, swapUsedMB: swapMB, compressedMB: compressedMB)
    }

    /// Four runnable threads per core is where this calls the machine overloaded.
    var loadIsHigh: Bool { loadPerCore >= 4.0 }
}
