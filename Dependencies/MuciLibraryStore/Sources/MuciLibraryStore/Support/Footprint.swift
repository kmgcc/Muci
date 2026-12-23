import Darwin

/// `phys_footprint` of this process in bytes — the number Activity Monitor
/// shows as Memory, including compressed and swapped pages (not RSS).
public enum Footprint {
    public static func current() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    public static func megabytes(_ bytes: UInt64) -> Double { Double(bytes) / 1_048_576 }
}
