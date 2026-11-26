struct PanelSampleResource: Identifiable {
    let name: String
    let cpu: Double
    let memory: UInt64
    var running = true
    var id: String { name }
}
