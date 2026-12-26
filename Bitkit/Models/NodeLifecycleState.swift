import LDKNode

enum NodeLifecycleState: Equatable {
    case stopped
    case starting
    case running
    case stopping
    case errorStarting(cause: Error)
    case initializing

    static func == (lhs: NodeLifecycleState, rhs: NodeLifecycleState) -> Bool {
        switch (lhs, rhs) {
        case (.stopped, .stopped),
             (.starting, .starting),
             (.running, .running),
             (.stopping, .stopping),
             (.initializing, .initializing):
            return true
        case let (.errorStarting(lhsCause), .errorStarting(rhsCause)):
            return lhsCause.localizedDescription == rhsCause.localizedDescription
        default:
            return false
        }
    }
}
