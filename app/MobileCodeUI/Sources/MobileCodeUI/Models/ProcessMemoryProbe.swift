import Foundation
import os
import Darwin

/// Reads this process's Jetsam headroom so the effect of
/// `com.apple.developer.kernel.increased-memory-limit` is visible on device.
public struct ProcessMemorySnapshot: Equatable, Sendable {
    /// Bytes the process can still allocate before hitting its Jetsam limit (`os_proc_available_memory`).
    public let availableMB: Int
    /// Current physical footprint (`task_vm_info.phys_footprint`).
    public let footprintMB: Int
    /// Approximate per-process limit = footprint + available.
    public var limitMB: Int { availableMB + footprintMB }
    /// Physical RAM of the device.
    public let deviceMB: Int

    public static func current() -> ProcessMemorySnapshot {
        let available = Int(os_proc_available_memory() / 1_048_576)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        let footprint = kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
        return ProcessMemorySnapshot(availableMB: available, footprintMB: footprint,
                                     deviceMB: Int(ProcessInfo.processInfo.physicalMemory / 1_048_576))
    }

    public var logLine: String {
        "[mobilecode] jetsam limit≈\(limitMB) MB (available \(availableMB) MB + footprint \(footprintMB) MB), device RAM \(deviceMB) MB"
    }
}
