import Foundation

extension PixelSpriteCatalog {
    // MARK: - 7. gold (alias: smith) — 金黄火花仔 / Spark (#EAB308)
    // Silhouette: spiky teardrop flame/star worker with fiery orange crown tips & energetic sparks!
    // Idle palette (4 colors): k (ink/eyes), b (#EAB308), h (#FEF08A core), a (#F97316 flame tips).

    public static let gold = PixelSpriteDefinition(
        id: .gold,
        displayName: PixelSpriteLocalizedText(en: "Spark", zhHans: "金黄火花仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Flame spark", zhHans: "金黄火花仔"),
        gridSize: .standard,
        accentHex: "#EAB308",
        palette: merge(sharedBasePalette, [
            "b": "#EAB308",
            "h": "#FEF08A",
            "a": "#F97316"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#FB923C"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#EA580C"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    ".....kk.....",
                    "....kaak....",
                    "...kabbak...",
                    "..kbbbbbbk..",
                    ".kbbhhhhbbk.",
                    ".kbhkhhkhbk.",
                    ".kbhkhhkhbk.",
                    ".kbbhhhhbbk.",
                    "..kbbabbbk..",
                    "..kaakkaak..",
                    "...kk..kk...",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: flame flickers left, crouched wide + flying orange sparks
                PixelSpriteFrame([
                    "............",
                    "...kk.......",
                    "..kaak......",
                    "..kabbak....",
                    ".kbbbbbbk...",
                    "kbbhhhhbbk..",
                    "kbhkhhkhbka.",
                    "kbbhhhhbbk..",
                    ".kbbbabbbk..",
                    ".kaakkkaak..",
                    "a.kk...kk...",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): BIG FLAME JUMP UP +2 ROWS! blazing sparks top-right!
                PixelSpriteFrame([
                    "....kk...a..",
                    "...kaak.aWa.",
                    "..kabbak.a..",
                    ".kbbbbbbk...",
                    "kbbhhhhbbk..",
                    "kbhkhhkhbk..",
                    ".kbbhhbbk...",
                    "..kaaaak....",
                    "...k..k.....",
                    "..a....a....",
                    "............",
                    "............"
                ]),
                // Frame 2: flame flickers right, crouched wide + flying orange sparks
                PixelSpriteFrame([
                    "............",
                    ".......kk...",
                    "......kaak..",
                    "....kabbak..",
                    "...kbbbbbbk.",
                    "..kbbhhhhbbk",
                    ".akbhkhhkhbk",
                    "..kbbhhhhbbk",
                    "..kbbbabbbk.",
                    "..kaakkkaak.",
                    "...kk...kk.a",
                    "............"
                ]),
                // Frame 3: BIG FLAME JUMP UP +2 ROWS! blazing sparks top-left!
                PixelSpriteFrame([
                    "..a...kk....",
                    ".aWa.kaak...",
                    "..a.kabbak..",
                    "...kbbbbbbk.",
                    "..kbbhhhhbbk",
                    "..kbhkhhkhbk",
                    "...kbbhhbbk.",
                    "....kaaaak..",
                    ".....k..k...",
                    "....a....a..",
                    "............",
                    "............"
                ])
            ],
            .pausedQuota: [
                withBadge([
                    "............",
                    "............",
                    "............",
                    "...kk.......",
                    "..kaak......",
                    ".kbbbbk.....",
                    "kbbhhhbbk...",
                    "kbkkhkkbk...", // sleepy flat `- -` eyes
                    "kbbhhhbbk...",
                    ".kaaaaak....",
                    ".kkkkkkk....",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "...kk.......",
                    "..kaak......",
                    ".kabbak.....",
                    ".kbbbbbk....",
                    "kbbhhhbbk...",
                    "kbhkhhkhk...",
                    "kbhkhhkhbk..",
                    "kbbhhhhbbk..",
                    ".kbbaabbk...",
                    ".kaakkaak...",
                    "..kk..kk....",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "...kk.......",
                    "..kaak......",
                    ".kabbak.....",
                    ".kbbbbk.....",
                    "kbbhhhbbk...",
                    "kbhkhhkhbk..",
                    "kbhhWWhhbk..", // plump proud happy flame!
                    "kbbhhhhbbk..",
                    ".kbbaabbk...",
                    ".kaakkaak...",
                    "..kk..kk....",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "....00......",
                    "...0330.....",
                    "..031130....",
                    ".01111110...",
                    "0112222110..",
                    "0100220010..",
                    ".01222210...",
                    ".01133110...",
                    "..00..00....",
                    "..00..00....",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 8. rose (alias: captain) — 樱粉云仔 / Cloud (#EC4899)
    // Silhouette: floating fluffy pink cloud/ghost with wavy 3-bump scalloped bottom (no legs!).
    // Idle palette (4 colors): k (ink/eyes), b (#EC4899), h (#F9A8D4 fluffy puff), W (specular glint).

    public static let rose = PixelSpriteDefinition(
        id: .rose,
        displayName: PixelSpriteLocalizedText(en: "Cloud", zhHans: "樱粉云仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Floating cloud", zhHans: "樱粉云仔"),
        gridSize: .standard,
        accentHex: "#EC4899",
        palette: merge(sharedBasePalette, [
            "b": "#EC4899",
            "h": "#F9A8D4",
            "a": "#FDE047"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#FDE047"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#DB2777"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "............",
                    "............",
                    "...kk..kk...",
                    "..khhkkhhk..",
                    ".khWhhhhhhk.",
                    ".khhhhhhhhk.",
                    ".khkhhhhkhk.",
                    ".kbkbbbbkbk.",
                    ".kbbbbbbbbk.",
                    ".kbbkbbkbbk.", // symmetric 3-bump scalloped cloud skirt!
                    "..kk.kk.kk..",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: low swoop left, wavy skirt fluttering
                PixelSpriteFrame([
                    "............",
                    "............",
                    "............",
                    "..kk..kk....",
                    ".khhkkhhk...",
                    "khWhhhhhhk..",
                    "khhhhhhhhk..",
                    "khkhhhhkhk..",
                    "kbbbbbbbbk..",
                    "kbbkbbkbbk..",
                    "a.k..k..k...",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): SOAR UP +2 ROWS! fluffy wide + gold star spark right!
                PixelSpriteFrame([
                    "..kk..kk.a..",
                    ".khhkkhhkaWa",
                    "khWhhhhhk.a.",
                    "khhhhhhhhk..",
                    "khkhhhhkhk..",
                    "kbbbbbbbbk..",
                    ".kbbbbbbk...",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............",
                    "............",
                    "............"
                ]),
                // Frame 2: low swoop right, wavy skirt fluttering
                PixelSpriteFrame([
                    "............",
                    "............",
                    "............",
                    "....kk..kk..",
                    "...khhkkhhk.",
                    "..khWhhhhhhk",
                    "..khhhhhhhhk",
                    "..khkhhhhkhk",
                    "..kbbbbbbbbk",
                    "..kbbkbbkbbk",
                    "...k..k..k.a",
                    "............"
                ]),
                // Frame 3: SOAR UP +2 ROWS! fluffy wide + gold star spark top-left!
                PixelSpriteFrame([
                    ".a..kk..kk..",
                    "aWakhhkkhhk.",
                    ".a.khWhhhhhk",
                    "..khhhhhhhhk",
                    "..khkhhhhkhk",
                    "..kbbbbbbbbk",
                    "...kbbbbbbk.",
                    "...kbbkkbbk.",
                    "....kk..kk..",
                    "............",
                    "............",
                    "............"
                ])
            ],
            .pausedQuota: [
                withBadge([
                    "............",
                    "............",
                    "............",
                    "............",
                    "..kk..kk....",
                    ".khhkkhhk...",
                    "khWhhhhhhk..",
                    "khkkhhkkhk..", // sleepy flat `- -` eyes
                    "kbbbbbbbbk..",
                    "kbbkbbkbbk..",
                    ".kk.kk.kk...",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "............",
                    "............",
                    "..kk.kk.....",
                    ".khhkhhk....",
                    "khWhhhhk....",
                    "khkhhkhk....",
                    "kbbbbbbbbk..",
                    "kbbbbbbbbk..",
                    "kbbbbbbbbk..",
                    "kbbkbbkbbk..",
                    ".kk.kk.kk...",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "............",
                    "............",
                    "..kk.kk.....",
                    ".khhkhhk....",
                    "khWhhhhhk...",
                    "khkhhhhkhk..", // symmetric eyes matching width-10 cloud body
                    "kbbbWWbbbk..", // cheerful happy cloud smile!
                    "kbbbbbbbbk..",
                    "kbbbbbbbbk..",
                    "kbbkbbkbbk..",
                    ".kk.kk.kk...",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "............",
                    "............",
                    "..00..00....",
                    ".02200220...",
                    "0232222220..",
                    "0222222220..",
                    "0200220020..",
                    "0111111110..",
                    "0110110110..",
                    ".00.00.00...",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
