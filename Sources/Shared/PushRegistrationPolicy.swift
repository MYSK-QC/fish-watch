enum PushPermission {
    case undecided, allowed, blocked
}

enum PushRegistrationAction: Equatable {
    case deferUntilReady, requestPermission, register, blocked
}

enum PushRegistrationPolicy {
    static func action(permission: PushPermission, active: Bool, hasRoute: Bool) -> PushRegistrationAction {
        guard active && hasRoute else { return .deferUntilReady }
        switch permission {
        case .undecided: return .requestPermission
        case .allowed: return .register
        case .blocked: return .blocked
        }
    }
}
