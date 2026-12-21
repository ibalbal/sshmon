import Foundation

extension TerminalStore {
    public func bindTerminalAppearance(to session: MobileTerminalSessionController) {
        session.onFontSizePersisted = { [weak self, weak session] newSize in
            guard let self else { return }
            for item in self.sessions where item !== session {
                item.applySharedFontSize(newSize)
            }
        }
    }
}
