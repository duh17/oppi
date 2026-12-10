import Foundation

enum AppDiagnosticsService {
    /// The process's physical memory footprint now and its lifetime peak, in MB.
    struct Footprint: Sendable, Equatable {
        var currentMB: Int
        var lifetimePeakMB: Int
    }

    /// Current physical memory footprint in MB, or nil on failure.
    /// Uses task_vm_info.phys_footprint — the same metric jetsam uses.
    static func currentFootprintMB() -> Int? {
        footprint()?.currentMB
    }

    /// `task_vm_info` phys_footprint and ledger_phys_footprint_peak (one `task_info` call), or nil on failure.
    @Sendable static func footprint() -> Footprint? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Footprint(
            currentMB: Int(info.phys_footprint / 1_048_576),
            lifetimePeakMB: Int(info.ledger_phys_footprint_peak / 1_048_576)
        )
    }
}
