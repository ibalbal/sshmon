import Foundation

/// Built-in catalog of 8 hand-crafted, multi-tone hue-shifted `16×16` pixel worker characters.
///
/// Design craft notes:
/// - Top-left directional lighting across all 8 characters for cohesive sidebar alignment.
/// - Consistent grounded feet/base at row 14 (row 15 clear for adaptive dark/light contrast rim).
/// - Clean `1×2` chibi eyes framed by warm skin and subtle cheek blush (no harsh sideways sclera glare).
/// - Distinct 4-frame `.working` animations with frame 1 selected as the peak-action static frame
///   when Reduce Motion is active.
/// - Colorblind-safe non-color shape cues:
///   - `.waiting`: raised arm + uniform `5×8` amber alert pill with padded centered dark `!` (`x=11..15, y=0..7`).
///   - `.completed`: strictly static celebratory pose + uniform `6×5` emerald pill with white `✓` (`x=10..15, y=0..4`).
///   - `.offline`: desaturated cool-slate sleepy pose with flat closed eyes + diagonal `4×4` `Z` (`x=12..15, y=1..4`).
public enum PixelSpriteCatalog {
    public static let builtInPackID = "ai.airtty.builtin.workers"

    public static let builtInPack = PixelSpritePack(
        schemaVersion: PixelSpritePack.currentSchemaVersion,
        packID: builtInPackID,
        displayName: PixelSpriteLocalizedText(en: "AirTTY Studio Workers", zhHans: "AirTTY 像素小人"),
        author: "AirTTY",
        sprites: [
            coder,
            mechanic,
            courier,
            smith,
            archivist,
            bot,
            captain,
            cat
        ]
    )

    // MARK: - Shared Badge & Offline Palette Helpers

    static let sharedBasePalette: [String: String] = [
        "k": "#171C28", // Deep indigo-plum ink outline
        "W": "#FFFFFF", // Pure specular white / checkmark stroke
        "G": "#16A34A", // Completed badge emerald (3.30:1 vs #FFFFFF, 5.08:1 vs #1B1E22)
        "Y": "#FBBF24", // Waiting badge vivid amber
        "I": "#181004", // Waiting badge centered exclamation ink
        // Offline desaturated cool-slate ramp
        "0": "#455060", // Offline dimmed outline
        "1": "#4B5565", // Offline deep shadow
        "2": "#6B788C", // Offline midtone
        "3": "#9AA6B8", // Offline light fill
        "4": "#C4CEDC", // Offline soft highlight
        "z": "#94A3B8"  // Offline diagonal sleeping 'Z'
    ]

    static let sharedDarkOverrides: [String: String] = [
        "k": "#0B0E16",
        "G": "#16A34A",
        "Y": "#FCD34D",
        "0": "#5A687D",
        "1": "#404C5E",
        "2": "#63738A",
        "3": "#8F9FB5",
        "4": "#BAC7DA",
        "z": "#A6B8CF"
    ]

    static let sharedLightOverrides: [String: String] = [
        "k": "#1B2232",
        "G": "#15803D",
        "Y": "#F59E0B",
        "0": "#5D697A",
        "1": "#687587",
        "2": "#8693A5",
        "3": "#AEB9C7",
        "4": "#CFD7E2",
        "z": "#4E5D70"
    ]

    static func merge(_ base: [String: String], _ extra: [String: String]) -> [String: String] {
        base.merging(extra) { _, new in new }
    }
}
