import Foundation

/// Immutable 16-bit theme default palette applied atomically by engine configuration.
/// `Terminal` owns the theme defaults and explicit OSC overrides; `TerminalGuardPalette`
/// only publishes immutable render snapshots.
public struct TerminalGuardThemePalette: Sendable, Equatable {
    public let ansi16: [TerminalFrameColor]
    public let foreground: TerminalFrameColor
    public let background: TerminalFrameColor
    public let cursor: TerminalFrameColor?

    public init(
        ansi16: [TerminalFrameColor],
        foreground: TerminalFrameColor,
        background: TerminalFrameColor,
        cursor: TerminalFrameColor? = nil
    ) {
        self.ansi16 = ansi16
        self.foreground = foreground
        self.background = background
        self.cursor = cursor
    }
}

/// Guard-owned palette snapshot publisher.
///
/// Tracks `Terminal.paletteDirty` set by all engine color mutation paths (`ansiColors`,
/// `foregroundColor`, `backgroundColor`, `cursorColor`, `installPalette`, OSC 4/10/11/12/104/110/111/112,
/// soft/hard reset, and checkpoint restore) and publishes at most ONE immutable 16-bit
/// `TerminalFramePalette` snapshot per `TerminalStateGuard.withLock` transaction.
/// Mutable `Color` objects never escape the guard lock.
struct TerminalGuardPalette {
    private(set) var snapshot: TerminalFramePalette

    init(terminal: Terminal) {
        snapshot = Self.makeSnapshot(from: terminal, revision: 1)
        terminal.paletteDirty = false
    }

    @discardableResult
    mutating func publishIfDirty(from terminal: Terminal, forceRevisionBump: Bool = false) -> Bool {
        guard terminal.paletteDirty || forceRevisionBump else {
            return false
        }
        terminal.paletteDirty = false
        let candidate = Self.makeSnapshot(from: terminal, revision: snapshot.revision)
        if !forceRevisionBump && candidate == snapshot {
            return false
        }
        var next = candidate
        next.revision = snapshot.revision &+ 1
        snapshot = next
        return true
    }

    private static func makeSnapshot(from terminal: Terminal, revision: UInt64) -> TerminalFramePalette {
        var ansi: [TerminalFrameColor] = []
        ansi.reserveCapacity(256)
        let sourceColors = terminal.ansiColors
        let count = min(256, sourceColors.count)
        for index in 0..<count {
            ansi.append(TerminalFrameColor(sourceColors[index]))
        }
        if count < 256 {
            let fallback = TerminalFramePalette.default.ansi
            for index in count..<256 {
                ansi.append(fallback[index])
            }
        }
        return TerminalFramePalette(
            revision: revision,
            ansi: ansi,
            foreground: TerminalFrameColor(terminal.foregroundColor),
            background: TerminalFrameColor(terminal.backgroundColor),
            cursor: terminal.cursorColor.map(TerminalFrameColor.init),
            foregroundSource: terminal.foregroundColorSource,
            backgroundSource: terminal.backgroundColorSource,
            cursorSource: terminal.cursorColorSource,
            explicitAnsiMask: terminal.explicitAnsiColorMask
        )
    }
}
