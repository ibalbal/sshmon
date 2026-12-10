import SSHMonCore

extension AirTTYProbeReport {
    var failedStageKind: SSHProbeStageKind? {
        failedStage.isEmpty ? nil : SSHProbeStageKind(stageName: failedStage)
    }
}

extension AirTTYProbeStage {
    var kind: SSHProbeStageKind { SSHProbeStageKind(stageName: name) }
}
