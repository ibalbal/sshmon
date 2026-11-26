import CoreGraphics

struct DockTableColumns: Sendable {
    let network: CGFloat = 94
    let resources: CGFloat = 58
    let gap: CGFloat = 6
    static let expanded = Self()
}
