import Foundation
import SSHMonCore

extension SSHSFTPSession {
    enum Status: Equatable {
        case idle
        case preview
        case connecting
        case connected
        case failed
        case unsupported
    }

    enum SortField: String, CaseIterable {
        case name = "名称"
        case modified = "修改时间"
        case size = "大小"
    }

    enum UploadConflictResolution: Equatable {
        case overwrite
        case keepBoth
        case skipExisting
    }

    struct PendingUploadConflict: Equatable {
        let urls: [URL]
        let destinationDirectory: String
        let conflictingNames: [String]
    }

    struct EditingDocument: Equatable {
        let entry: SFTPDirectoryEntry
        var originalText: String
        var draftText: String
        let permissions: UInt32?
        var isSaving: Bool = false

        var isModified: Bool { draftText != originalText }
    }

    struct TransferItem: Identifiable, Equatable {
        enum Direction: String, Equatable {
            case upload
            case download
        }

        enum State: Equatable {
            case queued
            case running
            case completed(localURL: URL?)
            case failed(String)
            case cancelled
        }

        let id: UUID
        let name: String
        let direction: Direction
        let remotePath: String
        var localURL: URL?
        var transferredBytes: UInt64
        var totalBytes: UInt64?
        var speedBytesPerSecond: Double
        var state: State
        let startedAt: Date

        var isRunning: Bool {
            if case .running = state { return true }
            return false
        }

        var isActive: Bool {
            switch state {
            case .queued, .running: return true
            default: return false
            }
        }

        var progressFraction: Double? {
            guard let totalBytes, totalBytes > 0 else { return nil }
            return min(1.0, max(0.0, Double(transferredBytes) / Double(totalBytes)))
        }
    }

    struct QueuedTransferJob {
        let id: UUID
        let execute: @MainActor () -> Task<Void, Never>
        var onFinish: ((Result<Void, Error>) -> Void)?
    }
}
