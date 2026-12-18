import Foundation
import XCTest
@testable import SSHMonCore

func archiveCheckpointStderr(_ source: URL, destination: String?) throws -> String {
    let bytes = try Data(contentsOf: source)
    if let destination, !destination.isEmpty {
        try bytes.write(to: URL(fileURLWithPath: destination), options: .atomic)
    }
    let text = String(decoding: bytes, as: UTF8.self)
    XCTAssertFalse(text.contains("ThreadSanitizer"), text)
    return text
}

final class TerminalCheckpointEvidenceTests: XCTestCase {
    func testF01F02F03ReadAndAtomicArchivePropagateErrors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("stderr")
        XCTAssertThrowsError(try archiveCheckpointStderr(source, destination: nil))
        try Data("evidence".utf8).write(to: source)
        XCTAssertThrowsError(try archiveCheckpointStderr(source, destination: directory.path))
        let destination = directory.appendingPathComponent("copy")
        XCTAssertEqual(try archiveCheckpointStderr(source, destination: destination.path), "evidence")
        XCTAssertEqual(try Data(contentsOf: destination), Data("evidence".utf8))
    }
}
