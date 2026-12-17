import Foundation

public extension ConnectionService {
    func exec(
        _ target: AirTTYConnectionTarget,
        command: String,
        timeoutSeconds: Int,
        interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> SSHCommandResult {
        let handle = try await openExec(
            target,
            command: command,
            timeoutSeconds: timeoutSeconds,
            interactive: interactive,
            credentialSource: credentialSource,
            requestContext: requestContext
        )
        return try await withTaskCancellationHandler {
            do {
                async let stdout = Self.readExecOutput(handle.stdout)
                async let stderr = Self.readExecOutput(handle.stderr)
                let (standardOutput, standardError) = await (stdout, stderr)
                try Task.checkCancellation()
                let exitCode = try await handle.waitExit()
                await handle.close()
                return SSHCommandResult(standardOutput: standardOutput, standardError: standardError, exitCode: exitCode)
            } catch {
                await handle.close()
                throw error
            }
        } onCancel: {
            Task { await handle.close() }
        }
    }

    private static func readExecOutput(_ chunks: AsyncStream<Data>) async -> String {
        var output = Data()
        for await chunk in chunks { output.append(chunk) }
        return SSHOutputSanitizer.clean(String(decoding: output, as: UTF8.self))
    }
}
