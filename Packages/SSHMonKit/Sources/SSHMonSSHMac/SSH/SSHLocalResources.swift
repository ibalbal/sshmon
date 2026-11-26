#if os(macOS)
import SSHMonCore
import Foundation
import Darwin

extension SSHError {
    /// Classify local setup errors before applying any network retry policy.
    public static func localPreparationFailure(_ error: any Error) -> SSHError {
        if let known = error as? SSHError { return known }
        var pending = [error as NSError]
        for _ in 0..<16 {
            guard let current = pending.popLast() else { break }
            if (current.domain == NSCocoaErrorDomain && current.code == CocoaError.fileWriteOutOfSpace.rawValue)
                || (current.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains(current.code)) {
                return .localStorageFull
            }
            if let underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError { pending.append(underlying) }
        }
        return .localPreparationFailed(String(SSHOutputSanitizer.clean(error.localizedDescription).prefix(1_024)))
    }
}

enum SSHLocalResources {
    /// Injectable write operation permits an ENOSPC regression without filling a disk.
    static func createAuthenticationDirectory(at url: URL, create: (URL) throws -> Void = {
        try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }) throws {
        do { try create(url) }
        catch { throw SSHError.localPreparationFailure(error) }
    }
}
#endif
