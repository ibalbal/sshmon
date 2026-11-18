import Foundation

public enum PanelModuleGrouping {
    /// Only adjacent CPU/memory modules share a row. Explicit ordering and
    /// hidden modules remain authoritative when a user customizes the panel.
    public static func groups(order: [PanelModule], hidden: Set<PanelModule>) -> [[PanelModule]] {
        let visible = order.filter { !hidden.contains($0) }
        var result: [[PanelModule]] = []
        var index = 0
        while index < visible.count {
            let first = visible[index]
            if index + 1 < visible.count {
                let second = visible[index + 1]
                if Set([first, second]) == Set([PanelModule.cpu, .memory]) {
                    result.append([first, second]); index += 2; continue
                }
            }
            result.append([first]); index += 1
        }
        return result
    }
}
