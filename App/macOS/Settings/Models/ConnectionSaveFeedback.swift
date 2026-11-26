import Foundation

enum ConnectionSaveFeedback: Equatable {
    case idle, saving(UUID), saved(UUID)
}
