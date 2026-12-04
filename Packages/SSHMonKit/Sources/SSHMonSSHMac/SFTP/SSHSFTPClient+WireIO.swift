#if os(macOS)
import Foundation
import SSHMonCore

extension SSHSFTPClient {
    // Wire framing & multiplexed request I/O now live in `SSHMonCore.SFTPStreamClient`
    // so macOS and iOS share one battle-tested binary SFTP implementation.
    static func makeFromSocketFD(_ fd: Int32) throws -> SSHSFTPClient {
        guard fd >= 0 else {
            throw SSHError.localPreparationFailed("内建 SSH 引擎返回了无效的 SFTP 通道描述符。")
        }
        do {
            let core = try SFTPStreamClient(socketFD: fd)
            return SSHSFTPClient(coreClient: core)
        } catch {
            throw SSHError.localPreparationFailed("无法初始化 SFTP 通道描述符：\(error.localizedDescription)")
        }
    }
}
#endif
