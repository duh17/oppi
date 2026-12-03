extension SpinnerStyle {
    var orbStyle: OrbStyle? {
        switch self {
        case .working: return .working
        case .searching: return .searching
        case .solving: return .solving
        case .brailleDots, .gameOfLife, .livingPi: return nil
        }
    }
}

extension DictationIndicatorStyle {
    var orbStyle: OrbStyle? {
        switch self {
        case .composing: return .composing
        case .breathing: return .breathing
        case .ring: return nil
        }
    }
}
