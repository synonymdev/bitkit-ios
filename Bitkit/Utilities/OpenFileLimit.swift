import Foundation

/// How many files and connections the app can have open at once. iOS starts it with 256.
enum OpenFileLimit {
    /// Raises it to `wanted`, or as far as iOS lets the app, and never lowers it. Paykit can keep one idle connection for each
    /// contact it asked lately, next to those of the node.
    static func raise(to wanted: rlim_t = 4096) {
        var limits = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limits) == 0 else {
            Logger.warn("The limit for open files not read: \(errno)", context: "OpenFileLimit")
            return
        }
        // iOS can refuse more than `OPEN_MAX`, also where it names no limit.
        let reachable = min(wanted, limits.rlim_max, rlim_t(OPEN_MAX))
        if limits.rlim_cur < reachable {
            let before = limits.rlim_cur
            limits.rlim_cur = reachable
            guard setrlimit(RLIMIT_NOFILE, &limits) == 0 else {
                Logger.warn("The limit for open files stays at \(before): \(errno)", context: "OpenFileLimit")
                return
            }
        }
        Logger.info("The app can have \(limits.rlim_cur) files open", context: "OpenFileLimit")
    }
}
