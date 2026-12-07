import Foundation

/// Realistic demo-mode unified diff matching the `run-demo-sftp` Autopilot summary
/// (rendered whenever demo mode is on and the server did not attach a real patch).
enum MobileDiffSampleData {
    static let workspaceID = "demo-workspace-sftp-resume"

    static let sftpResumePatch = """
    diff --git a/Sources/SFTP/SFTPStreamClient+Upload.swift b/Sources/SFTP/SFTPStreamClient+Upload.swift
    index 3f1c2aa..9b7e410 100644
    --- a/Sources/SFTP/SFTPStreamClient+Upload.swift
    +++ b/Sources/SFTP/SFTPStreamClient+Upload.swift
    @@ -41,12 +41,24 @@ extension SFTPStreamClient {
         func upload(_ local: URL, to remotePath: String, progress: @escaping (Int64) -> Void) async throws {
    -        let handle = try await open(remotePath, flags: [.write, .create, .truncate])
    -        var offset: Int64 = 0
    +        let stagingPath = Self.stagingPath(for: remotePath, sourceDigest: try digestPrefix(of: local))
    +        let resumeOffset = try await verifiedResumeOffset(stagingPath: stagingPath, local: local)
    +        let flags: SFTPOpenFlags = resumeOffset > 0 ? [.write] : [.write, .create, .truncate]
    +        let handle = try await open(stagingPath, flags: flags)
    +        var offset: Int64 = resumeOffset
             defer { Task { try? await close(handle) } }
             let reader = try FileHandle(forReadingFrom: local)
    +        try reader.seek(toOffset: UInt64(offset))
             while let chunk = try reader.read(upToCount: Self.chunkSize), !chunk.isEmpty {
                 try await write(handle, offset: offset, data: chunk)
                 offset += Int64(chunk.count)
                 progress(offset)
             }
    +        try await posixRename(from: stagingPath, to: remotePath)
    +    }
    +
    +    /// Re-reads the trailing 4 KiB of the staging file and only resumes when it matches the local bytes.
    +    private func verifiedResumeOffset(stagingPath: String, local: URL) async throws -> Int64 {
    +        guard let size = try? await stat(stagingPath).size, size > Self.tailProbeBytes else { return 0 }
    +        let tail = try await read(stagingPath, offset: size - Self.tailProbeBytes, length: Self.tailProbeBytes)
    +        return try localTail(of: local, endingAt: size) == tail ? size : 0
         }
     }
    diff --git a/Tests/SFTPResumeTests.swift b/Tests/SFTPResumeTests.swift
    index 51a0d3e..c2f88b1 100644
    --- a/Tests/SFTPResumeTests.swift
    +++ b/Tests/SFTPResumeTests.swift
    @@ -12,6 +12,17 @@ final class SFTPResumeTests: XCTestCase {
         func testFreshUploadCreatesStagingFile() async throws {
             let server = try await MockSFTPServer.start()
             try await server.client.upload(fixtureURL, to: "/srv/app/build.tar.gz") { _ in }
             XCTAssertEqual(server.renames.count, 1)
         }
    +
    +    func testResumeAfterDisconnectAtFortyPercent() async throws {
    +        let server = try await MockSFTPServer.start(dropAfterBytes: fixtureSize * 4 / 10)
    +        await XCTAssertThrowsErrorAsync(try await server.client.upload(fixtureURL, to: "/srv/app/build.tar.gz") { _ in })
    +        server.reconnect()
    +        var resumedFrom: Int64 = -1
    +        try await server.client.upload(fixtureURL, to: "/srv/app/build.tar.gz") { offset in
    +            if resumedFrom < 0 { resumedFrom = offset }
    +        }
    +        XCTAssertGreaterThan(resumedFrom, fixtureSize / 3, "upload should resume from the verified offset")
    +    }
     }
    diff --git a/Docs/sftp-resume.png b/Docs/sftp-resume.png
    new file mode 100644
    index 0000000..e69de29
    Binary files /dev/null and b/Docs/sftp-resume.png differ

    """
}
