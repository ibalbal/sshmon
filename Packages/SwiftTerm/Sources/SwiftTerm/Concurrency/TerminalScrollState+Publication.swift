extension TerminalScrollState {
    /// Nil on the live edge or alternate screen. Zero is a quiet return affordance.
    public var historyOutputCount: Int? { isUserScrolling ? unseenLinesBelow : nil }

    /// Preserve live viewport geometry while publishing counts at a slower cadence.
    public func replacingUnseenLines(_ count: Int) -> Self {
        Self(topLine: topLine, bottomLine: bottomLine, isUserScrolling: isUserScrolling,
             unseenLinesBelow: count, scrollbackLimit: scrollbackLimit)
    }
}
