import Darwin

public protocol ProcessLister: Sendable {
    func isRunning(named name: String) -> Bool
}

/// Read-only look at the process table. Sees root-owned processes; signals nothing.
public struct SystemProcessLister: ProcessLister {
    public init() {}

    public func isRunning(named name: String) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0 else { return false }
            let stride = MemoryLayout<kinfo_proc>.stride
            var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
            size = procs.count * stride
            guard sysctl(&mib, 3, &procs, &size, nil, 0) == 0 else { continue }
            return procs.prefix(size / stride).contains { proc in
                // Zombies are not running.
                guard proc.kp_proc.p_stat != SZOMB else { return false }
                var comm = proc.kp_proc.p_comm
                let procName = withUnsafeBytes(of: &comm) { raw in
                    String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
                }
                return procName == name
            }
        }
        return false
    }
}
