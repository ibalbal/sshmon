import AppKit
import SwiftUI

/// An icon-only borderless `Menu` becomes an `NSPopUpButton` that VoiceOver names
/// by its image's description ("chevron.down" reads as "向下移动"), ignoring
/// `.accessibilityLabel`. The image therefore carries the menu's name itself.
struct WorkbenchMenuSymbol: View {
    let systemName: String
    let label: String
    var pointSize: CGFloat = 12
    var weight: NSFont.Weight = .regular

    var body: some View {
        let name = AppLanguageStore.shared.tr(label)
        if let image = NSImage(systemSymbolName: systemName, accessibilityDescription: name)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight)) {
            Image(nsImage: image).renderingMode(.template)
        } else {
            // Only a misspelled symbol name lands here; keep the control visible and named.
            Image(systemName: systemName).accessibilityLabel(name)
        }
    }
}
