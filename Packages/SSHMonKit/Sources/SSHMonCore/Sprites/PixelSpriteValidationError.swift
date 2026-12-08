import Foundation

/// Structured validation failures thrown by `PixelSpriteRegistry.loadPack(fromJSON:)`.
public enum PixelSpriteValidationError: Error, LocalizedError, Equatable, Sendable {
    case payloadTooLarge(bytes: Int, maxBytes: Int)
    case invalidJSON(String)
    case unsupportedSchemaVersion(Int)
    case invalidPackID(String)
    case emptyPack
    case tooManySprites(count: Int, maxCount: Int)
    case duplicateSpriteID(String)
    case cannotReplaceBuiltInPack(String)
    case cannotOverrideBuiltInSprite(String)
    case invalidSpriteID(String)
    case unsupportedGridSize(spriteID: String, width: Int, height: Int)
    case invalidAccentHex(spriteID: String, value: String)
    case tooManyPaletteColors(spriteID: String, count: Int, maxCount: Int)
    case invalidPaletteKey(spriteID: String, key: String)
    case invalidPaletteHex(spriteID: String, key: String, value: String)
    case missingRequiredPose(spriteID: String, pose: PixelSpritePose)
    case invalidFrameCount(spriteID: String, pose: PixelSpritePose, count: Int, allowed: ClosedRange<Int>)
    case invalidFrameHeight(spriteID: String, pose: PixelSpritePose, frameIndex: Int, actual: Int, expected: Int)
    case invalidFrameWidth(spriteID: String, pose: PixelSpritePose, frameIndex: Int, rowIndex: Int, actual: Int, expected: Int)
    case unknownPaletteKey(spriteID: String, pose: PixelSpritePose, frameIndex: Int, rowIndex: Int, columnIndex: Int, key: String)

    public var errorDescription: String? {
        switch self {
        case let .payloadTooLarge(bytes, maxBytes):
            return "Sprite pack payload (\(bytes) bytes) exceeds limit of \(maxBytes) bytes."
        case let .invalidJSON(detail):
            return "Invalid sprite pack JSON: \(detail)"
        case let .unsupportedSchemaVersion(version):
            return "Unsupported sprite pack schema version \(version)."
        case let .invalidPackID(id):
            return "Invalid sprite pack identifier '\(id)'."
        case .emptyPack:
            return "Sprite pack contains no sprites."
        case let .tooManySprites(count, maxCount):
            return "Sprite pack contains \(count) sprites (limit \(maxCount))."
        case let .duplicateSpriteID(id):
            return "Duplicate sprite identifier '\(id)' in pack."
        case let .cannotReplaceBuiltInPack(id):
            return "Sprite pack cannot replace built-in pack '\(id)'."
        case let .cannotOverrideBuiltInSprite(id):
            return "Sprite pack cannot override built-in sprite '\(id)'."
        case let .invalidSpriteID(id):
            return "Invalid sprite identifier '\(id)'."
        case let .unsupportedGridSize(spriteID, width, height):
            return "Sprite '\(spriteID)' uses unsupported grid size \(width)×\(height) (expected square 8×8...16×16, standard 12×12)."
        case let .invalidAccentHex(spriteID, value):
            return "Sprite '\(spriteID)' has invalid accent hex '\(value)'."
        case let .tooManyPaletteColors(spriteID, count, maxCount):
            return "Sprite '\(spriteID)' defines \(count) palette colors (limit \(maxCount))."
        case let .invalidPaletteKey(spriteID, key):
            return "Sprite '\(spriteID)' has invalid palette key '\(key)'."
        case let .invalidPaletteHex(spriteID, key, value):
            return "Sprite '\(spriteID)' has invalid hex color '\(value)' for key '\(key)'."
        case let .missingRequiredPose(spriteID, pose):
            return "Sprite '\(spriteID)' is missing required pose '\(pose.rawValue)'."
        case let .invalidFrameCount(spriteID, pose, count, allowed):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' has \(count) frames (expected \(allowed.lowerBound)...\(allowed.upperBound))."
        case let .invalidFrameHeight(spriteID, pose, frameIndex, actual, expected):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' frame \(frameIndex) has \(actual) rows (expected \(expected))."
        case let .invalidFrameWidth(spriteID, pose, frameIndex, rowIndex, actual, expected):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' frame \(frameIndex) row \(rowIndex) has width \(actual) (expected \(expected))."
        case let .unknownPaletteKey(spriteID, pose, frameIndex, rowIndex, columnIndex, key):
            return "Sprite '\(spriteID)' pose '\(pose.rawValue)' frame \(frameIndex) (\(columnIndex),\(rowIndex)) references unknown palette key '\(key)'."
        }
    }
}
