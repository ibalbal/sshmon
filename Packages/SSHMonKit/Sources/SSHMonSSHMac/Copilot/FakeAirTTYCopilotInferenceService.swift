#if os(macOS)
import Foundation
import SSHMonCore
import SSHMonShared

/// Deterministic in-memory fake inference service for unit/UI tests and demo previews.
public actor FakeAirTTYCopilotInferenceService: AirTTYCopilotInferencing {
    public var handler: @Sendable (AirTTYCopilotInferenceRequest) throws -> String
    private var recordedRequests: [AirTTYCopilotInferenceRequest] = []
    private let stubInventory: AirTTYCopilotRuntimeInventory

    public init(
        availability: AirTTYCopilotRuntimeAvailability = .ready,
        handler: @escaping @Sendable (AirTTYCopilotInferenceRequest) throws -> String = { _ in AirTTYCopilotPacket.noneToken }
    ) {
        self.handler = handler
        let dummyURL = URL(fileURLWithPath: "/tmp/airtty-copilot-fake.gguf")
        let fast = AirTTYCopilotDiscoveredModel(
            tier: .fast, url: dummyURL, fileName: "fake-fast-v3-Q4_K_M.gguf", quantization: "Q4_K_M", sizeBytes: 534_707_168
        )
        let smart = AirTTYCopilotDiscoveredModel(
            tier: .smart, url: dummyURL, fileName: "fake-smart-v3-Q8_0.gguf", quantization: "Q8_0", sizeBytes: 2_012_015_584
        )
        self.stubInventory = AirTTYCopilotRuntimeInventory(
            availability: availability,
            serverBinaryURL: URL(fileURLWithPath: "/usr/bin/true"),
            fastModel: availability == .ready ? fast : nil,
            smartModel: availability == .ready ? smart : nil,
            searchedDirectories: ["/tmp"]
        )
    }

    public func requests() -> [AirTTYCopilotInferenceRequest] { recordedRequests }
    public func updateConfiguration(customModelDirectory: String, customServerPath: String) async {}
    public func inventory() async -> AirTTYCopilotRuntimeInventory { stubInventory }

    public func tierStates() async -> [AirTTYCopilotModelTier: AirTTYCopilotTierState] {
        guard stubInventory.availability == .ready else {
            return [.fast: .unconfigured, .smart: .unconfigured]
        }
        return [
            .fast: .ready(modelName: "fake-fast-v3-Q4_K_M.gguf", port: 18095, lastLatencyMs: 12),
            .smart: .ready(modelName: "fake-smart-v3-Q8_0.gguf", port: 18096, lastLatencyMs: 28),
        ]
    }

    public func complete(_ request: AirTTYCopilotInferenceRequest) async throws -> AirTTYCopilotInferenceResult {
        recordedRequests.append(request)
        let output = try handler(request)
        let tier = request.task.preferredTier
        return AirTTYCopilotInferenceResult(
            content: output,
            tierUsed: tier,
            modelFileName: tier == .fast ? "fake-fast-v3-Q4_K_M.gguf" : "fake-smart-v3-Q8_0.gguf",
            firstTokenProbability: 0.96,
            latencyMilliseconds: 8.0
        )
    }

    public func shutdownAll() async {}
}
#endif
