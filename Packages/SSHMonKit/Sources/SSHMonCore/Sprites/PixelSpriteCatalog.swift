import Foundation

/// Built-in catalog of 8 bold, chunky, joyful `12×12` colorful session pixel characters.
///
/// Design craft notes (v3 — exact `2×` integer scale at `24×24pt` sidebar size):
/// - Strict 4–5 pure color restraint per character in `.idle` (zero 1px noisy props or dithering).
/// - Every character has BOTH a distinct vibrant rainbow hue AND an unmistakable silhouette
///   (sprout cube, yellow hard-hat buddy, boxy antenna robot, pointy-eared cat, tall wizard hat,
///   ear-pod radio astronaut, spiky flame spark, wavy floating cloud) for colorblind clarity.
/// - `.working` uses 4 high-displacement frames (`260ms` / ~3.85 Hz) hopping up 2 full logical rows
///   (`4pt` / `8px` Retina jump!) with wide swinging arms and bold sparks. Frame 1 is the peak-action
///   static frame when macOS Reduce Motion is enabled.
/// - Uniform, colorblind-safe, WCAG AA status badges on strictly static poses (`0% CPU`):
///   - `.pausedQuota`: sleepy `- -` eyes + `5×5` amber hourglass (`x=7..11, y=0..4`) with pinched waist.
///   - `.waiting`: raised alert arms + `5×6` rounded amber `!` pill (`x=7..11, y=0..5`).
///   - `.completed`: happy `^ ^` eyes + `6×5` rounded emerald `✓` pill (`x=6..11, y=0..4`).
///   - `.offline`: desaturated cool-slate resting pose + `4×4` diagonal `Z` (`x=8..11, y=0..3`).
public enum PixelSpriteCatalog {
    public static let builtInPackID = "ai.airtty.builtin.workers"

    public static let builtInPack = PixelSpritePack(
        schemaVersion: PixelSpritePack.currentSchemaVersion,
        packID: builtInPackID,
        displayName: PixelSpriteLocalizedText(en: "AirTTY Session Buddies", zhHans: "AirTTY 会话像素小人"),
        author: "AirTTY",
        sprites: [
            mint,
            cobalt,
            coral,
            amber,
            violet,
            cyan,
            gold,
            rose
        ]
    )

    // MARK: - Legacy Wave-1 Static Aliases (compat for Wave-0 callers)

    public static var coder: PixelSpriteDefinition { mint }
    public static var mechanic: PixelSpriteDefinition { cobalt }
    public static var bot: PixelSpriteDefinition { coral }
    public static var cat: PixelSpriteDefinition { amber }
    public static var archivist: PixelSpriteDefinition { violet }
    public static var courier: PixelSpriteDefinition { cyan }
    public static var smith: PixelSpriteDefinition { gold }
    public static var captain: PixelSpriteDefinition { rose }

    // MARK: - Shared Ink, Status Badge & Offline Palettes

    static let sharedBasePalette: [String: String] = [
        "k": "#121722", // Crisp deep ink outline & eyes
        "W": "#FFFFFF", // Pure white checkmark stroke & specular spark
        // .completed emerald ✓ pill (dark 3.33:1 vs W / 5.03:1 vs #1B1E22; light 5.02:1 vs W / 4.40:1 vs #EEF0F4)
        "G": "#16A249",
        // .waiting amber ! pill (dark 11.60:1 vs #1B1E22; light 4.40:1 vs #EEF0F4 with white !)
        "Y": "#FCD34D",
        "I": "#181004",
        // .pausedQuota amber hourglass (caps Q + golden sand S + dark ink k frame)
        "Q": "#F59E0B",
        "S": "#FDE68A",
        // .offline desaturated cool-slate ramp (4 clean tones)
        "0": "#4E5B6E", // Dimmed outline & closed eyes
        "1": "#64748B", // Resting body midtone
        "2": "#94A3B8", // Resting light highlight
        "3": "#CBD5E1", // Soft accent
        "z": "#A6B8CF"  // Crisp diagonal sleeping 'Z'
    ]

    static let sharedDarkOverrides: [String: String] = [
        "k": "#0E121B",
        "G": "#16A249",
        "Y": "#FCD34D",
        "I": "#181004",
        "Q": "#F59E0B",
        "S": "#FDE68A",
        "0": "#5B697E",
        "1": "#66768C",
        "2": "#94A4BA",
        "3": "#C2CFDF",
        "z": "#B0C2D8"
    ]

    static let sharedLightOverrides: [String: String] = [
        "k": "#182030",
        "G": "#15803D",
        "Y": "#B45309",
        "I": "#FFFFFF",
        "Q": "#B45309",
        "S": "#FBBF24",
        "0": "#5A6778",
        "1": "#8492A4",
        "2": "#B4C0CE",
        "3": "#D4DCE6",
        "z": "#475569"
    ]

    static func merge(_ base: [String: String], _ extra: [String: String]) -> [String: String] {
        base.merging(extra) { _, new in new }
    }

    // MARK: - Uniform 12×12 Status Badge Overlays (`_` clears to transparent for crisp corners/waist)

    static let pausedQuotaBadge: [String] = [
        ".......QQQQQ",
        ".......kSSSk",
        "......._kQk_",
        ".......kSSSk",
        ".......QQQQQ",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............"
    ]

    static let waitingBadge: [String] = [
        "......._YYY_",
        ".......YYIYY",
        ".......YYIYY",
        ".......YYYYY",
        ".......YYIYY",
        "......._YYY_",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............"
    ]

    static let completedBadge: [String] = [
        "......_GGGG_",
        "......GGGGWG",
        "......GWGWGG",
        "......GGWGGG",
        "......_GGGG_",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............"
    ]

    static let offlineBadge: [String] = [
        "........zzzz",
        "........__z_",
        "........_z__",
        "........zzzz",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............",
        "............"
    ]

    /// Composites a uniform status badge overlay onto a `12×12` character base frame.
    static func withBadge(_ base: [String], _ badge: [String]) -> PixelSpriteFrame {
        let rows = zip(base, badge).map { baseRow, badgeRow in
            String(zip(baseRow, badgeRow).map { bCh, mCh in
                if mCh == "." { return bCh }
                if mCh == "_" { return "." }
                return mCh
            })
        }
        return PixelSpriteFrame(rows)
    }
}
