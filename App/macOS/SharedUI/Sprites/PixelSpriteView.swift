import SSHMonCore
import SSHMonShared
import SwiftUI

/// Renders a crisp, nearest-neighbor scaled `12×12` session pixel character sprite
/// (exact `2×` integer scale at `24×24pt` sidebar size).
///
/// Performance & accessibility guarantees:
/// - Subscribes to `PixelSpriteClock` **ONLY** when `pose == .working && !reduceMotion`.
/// - Static poses (`.idle`, `.pausedQuota`, `.waiting`, `.completed`, `.offline`) never read
///   `clock.tick`, so active siblings never trigger needless SwiftUI body re-evaluations.
/// - Under macOS Reduce Motion, `.working` renders the sprite's peak-action static frame
///   (`reducedMotionWorkingFrameIndex`), keeping working vs. idle visually distinct without motion.
struct PixelSpriteView: View {
    let rawSpriteID: String?
    let pose: PixelSpritePose
    let size: CGFloat
    let isLocal: Bool
    let isPeerDirect: Bool
    let isJump: Bool
    let nameHint: String
    let sessionFallbackIndex: Int?
    let adaptiveRim: Bool
    let isDecorative: Bool
    let clock: PixelSpriteClock
    let registry: PixelSpriteRegistry
    let renderer: PixelSpriteRenderer

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        spriteID: PixelSpriteID?,
        pose: PixelSpritePose,
        size: CGFloat = 24,
        isLocal: Bool = false,
        isPeerDirect: Bool = false,
        isJump: Bool = false,
        nameHint: String = "",
        adaptiveRim: Bool = true,
        isDecorative: Bool = false,
        clock: PixelSpriteClock = .shared,
        registry: PixelSpriteRegistry = .shared,
        renderer: PixelSpriteRenderer = .shared
    ) {
        self.rawSpriteID = spriteID?.rawValue
        self.pose = pose
        self.size = size
        self.isLocal = isLocal
        self.isPeerDirect = isPeerDirect
        self.isJump = isJump
        self.nameHint = nameHint
        self.sessionFallbackIndex = nil
        self.adaptiveRim = adaptiveRim
        self.isDecorative = isDecorative
        self.clock = clock
        self.registry = registry
        self.renderer = renderer
    }

    init(
        rawSpriteID: String?,
        pose: PixelSpritePose,
        size: CGFloat = 24,
        isLocal: Bool = false,
        isPeerDirect: Bool = false,
        isJump: Bool = false,
        nameHint: String = "",
        adaptiveRim: Bool = true,
        isDecorative: Bool = false,
        clock: PixelSpriteClock = .shared,
        registry: PixelSpriteRegistry = .shared,
        renderer: PixelSpriteRenderer = .shared
    ) {
        self.rawSpriteID = rawSpriteID
        self.pose = pose
        self.size = size
        self.isLocal = isLocal
        self.isPeerDirect = isPeerDirect
        self.isJump = isJump
        self.nameHint = nameHint
        self.sessionFallbackIndex = nil
        self.adaptiveRim = adaptiveRim
        self.isDecorative = isDecorative
        self.clock = clock
        self.registry = registry
        self.renderer = renderer
    }

    init(
        server: ServerDefinition,
        pose: PixelSpritePose,
        size: CGFloat = 24,
        adaptiveRim: Bool = true,
        isDecorative: Bool = false,
        clock: PixelSpriteClock = .shared,
        registry: PixelSpriteRegistry = .shared,
        renderer: PixelSpriteRenderer = .shared
    ) {
        self.rawSpriteID = server.spriteID
        self.pose = pose
        self.size = size
        self.isLocal = false
        self.isPeerDirect = server.isPeerDirect
        self.isJump = server.jumpChannelID != nil
        self.nameHint = "\(server.name) \(server.host)"
        self.sessionFallbackIndex = nil
        self.adaptiveRim = adaptiveRim
        self.isDecorative = isDecorative
        self.clock = clock
        self.registry = registry
        self.renderer = renderer
    }

    /// Session-first initializer resolving optional `sessionSpriteID` with round-robin fallback.
    init(
        sessionSpriteID: String?,
        fallbackIndex: Int = 0,
        pose: PixelSpritePose,
        size: CGFloat = 24,
        adaptiveRim: Bool = true,
        isDecorative: Bool = false,
        clock: PixelSpriteClock = .shared,
        registry: PixelSpriteRegistry = .shared,
        renderer: PixelSpriteRenderer = .shared
    ) {
        self.rawSpriteID = sessionSpriteID
        self.pose = pose
        self.size = size
        self.isLocal = false
        self.isPeerDirect = false
        self.isJump = false
        self.nameHint = ""
        self.sessionFallbackIndex = fallbackIndex
        self.adaptiveRim = adaptiveRim
        self.isDecorative = isDecorative
        self.clock = clock
        self.registry = registry
        self.renderer = renderer
    }

    private var appearance: PixelSpriteAppearance {
        colorScheme == .dark ? .dark : .light
    }

    private var increasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    private var shouldAnimate: Bool {
        pose == .working && !reduceMotion
    }

    var body: some View {
        let definition: PixelSpriteDefinition = {
            if let fallbackIndex = sessionFallbackIndex {
                return registry.resolveSessionSprite(id: rawSpriteID, fallbackIndex: fallbackIndex)
            }
            return registry.resolveSprite(
                id: rawSpriteID,
                isLocal: isLocal,
                isPeerDirect: isPeerDirect,
                isJump: isJump,
                nameHint: nameHint
            )
        }()
        let revision = registry.revision

        Group {
            if shouldAnimate {
                AnimatedPixelSpriteFrameView(
                    definition: definition,
                    size: size,
                    appearance: appearance,
                    increasedContrast: increasedContrast,
                    adaptiveRim: adaptiveRim,
                    registryRevision: revision,
                    clock: clock,
                    renderer: renderer
                )
            } else {
                let staticFrameIndex = definition.frameIndex(
                    for: pose,
                    tick: 0,
                    reduceMotion: reduceMotion
                )
                StaticPixelSpriteFrameView(
                    definition: definition,
                    pose: pose,
                    frameIndex: staticFrameIndex,
                    size: size,
                    appearance: appearance,
                    increasedContrast: increasedContrast,
                    adaptiveRim: adaptiveRim,
                    registryRevision: revision,
                    renderer: renderer
                )
            }
        }
        .frame(width: size, height: size)
        .modifier(PixelSpriteAccessibilityModifier(
            isDecorative: isDecorative,
            definition: definition,
            pose: pose
        ))
    }
}

/// Isolated observer subview: mounted ONLY while `pose == .working && !reduceMotion`.
/// Releases its clock token immediately on `onDisappear` so idle views consume 0% CPU.
private struct AnimatedPixelSpriteFrameView: View {
    let definition: PixelSpriteDefinition
    let size: CGFloat
    let appearance: PixelSpriteAppearance
    let increasedContrast: Bool
    let adaptiveRim: Bool
    let registryRevision: UInt64
    let clock: PixelSpriteClock
    let renderer: PixelSpriteRenderer

    @State private var clockToken: UUID?

    var body: some View {
        let frameIndex = definition.frameIndex(for: .working, tick: clock.tick, reduceMotion: false)
        StaticPixelSpriteFrameView(
            definition: definition,
            pose: .working,
            frameIndex: frameIndex,
            size: size,
            appearance: appearance,
            increasedContrast: increasedContrast,
            adaptiveRim: adaptiveRim,
            registryRevision: registryRevision,
            renderer: renderer
        )
        .onAppear {
            guard clockToken == nil else { return }
            clockToken = clock.acquireWorkingToken()
        }
        .onDisappear {
            clock.releaseWorkingToken(clockToken)
            clockToken = nil
        }
    }
}

private struct StaticPixelSpriteFrameView: View {
    let definition: PixelSpriteDefinition
    let pose: PixelSpritePose
    let frameIndex: Int
    let size: CGFloat
    let appearance: PixelSpriteAppearance
    let increasedContrast: Bool
    let adaptiveRim: Bool
    let registryRevision: UInt64
    let renderer: PixelSpriteRenderer

    var body: some View {
        if let cgImage = renderer.cgImage(
            for: definition,
            pose: pose,
            frameIndex: frameIndex,
            appearance: appearance,
            increasedContrast: increasedContrast,
            adaptiveRim: adaptiveRim,
            registryRevision: registryRevision
        ) {
            Image(decorative: cgImage, scale: 1)
                .interpolation(.none)
                .antialiased(false)
                .resizable()
                .aspectRatio(1, contentMode: .fit)
                .frame(width: size, height: size)
        } else {
            Color.clear
                .frame(width: size, height: size)
        }
    }
}

private struct PixelSpriteAccessibilityModifier: ViewModifier {
    let isDecorative: Bool
    let definition: PixelSpriteDefinition
    let pose: PixelSpritePose

    func body(content: Content) -> some View {
        if isDecorative {
            content.accessibilityHidden(true)
        } else {
            let isChinese = L10n.resolvedLanguageCode.lowercased().hasPrefix("zh")
            let name = definition.displayName.localized()
            let status = pose.localizedStatusLabel()
            let label = isChinese ? "\(name)，\(status)" : "\(name), \(status)"
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(label)
                .accessibilityAddTraits(.isImage)
        }
    }
}
