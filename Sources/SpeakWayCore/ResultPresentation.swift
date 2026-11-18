/// Completion choices share the existing automatic-insertion preference.
public enum DictationCompletion: String, CaseIterable, Identifiable {
    case popover, directPaste
    public var id: Self { self }
    public var title: String { self == .popover ? "Show full popover" : "Paste directly" }
}

/// User actions take precedence over an in-flight delivery's presentation update.
public enum ResultPresentation: Equatable {
    case expanded, delivering, compact, dismissed

    public init(mode: VoiceMode, completion: DictationCompletion) {
        self = mode == .dictate && completion == .directPaste ? .delivering : .expanded
    }

    public var isCompact: Bool { self == .delivering || self == .compact }

    public mutating func completeDelivery(succeeded: Bool) {
        guard self == .delivering else { return }
        self = succeeded ? .compact : .expanded
    }
}
