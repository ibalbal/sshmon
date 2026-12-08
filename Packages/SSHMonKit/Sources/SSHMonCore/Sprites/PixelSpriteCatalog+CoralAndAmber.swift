import Foundation

extension PixelSpriteCatalog {
    // MARK: - 3. coral (alias: bot) — 珊瑚机仔 / Bot (#F43F5E)
    // Silhouette: retro-cute boxy mini robot with tall bobbing antenna, wide dark visor & big cyan eyes.
    // Idle palette (4 colors): k (ink + dark visor), b (#F43F5E), h (#FB7185), a (#22D3EE cyan eyes/orb).

    public static let coral = PixelSpriteDefinition(
        id: .coral,
        displayName: PixelSpriteLocalizedText(en: "Bot", zhHans: "珊瑚机仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Mini robot", zhHans: "珊瑚机仔"),
        gridSize: .standard,
        accentHex: "#F43F5E",
        palette: merge(sharedBasePalette, [
            "b": "#F43F5E",
            "h": "#FB7185",
            "a": "#22D3EE"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#22D3EE"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#06B6D4"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    ".....aa.....",
                    ".....kk.....",
                    "..kkkkkkkk..",
                    "..khhhhhhk..",
                    "..kkkkkkkk..",
                    "..kaakkaak..", // symmetric bold 2px glowing cyan eyes
                    "..kkkkkkkk..",
                    "..kbbbbbbk..",
                    "..kbbhhbbk..",
                    "..kkk..kkk..",
                    "..kkk..kkk..",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: boxy crouch left, antenna tilted left
                PixelSpriteFrame([
                    "............",
                    "...aa.......",
                    "....kk......",
                    ".kkkkkkkk...",
                    ".khhhhhhk...",
                    ".kkkkkkkk...",
                    "kkaakkaakk..",
                    ".kkkkkkkk...",
                    "kbbbbbbbbk..",
                    ".kk....kk...",
                    "a.kk..kk....",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): BIG HOP UP +2 ROWS! cyan jet thrusters + spark right
                PixelSpriteFrame([
                    "....aa...a..",
                    "....kk..aWa.",
                    ".kkkkkkkk.a.",
                    "kkhhhhhhkk..",
                    "k.kkkkkk.k..",
                    ".kaakkaak...",
                    ".kkkkkkkk...",
                    ".kbbbbbbk...",
                    "..kk..kk....",
                    "..a....a....",
                    "............",
                    "............"
                ]),
                // Frame 2: boxy crouch right, antenna tilted right
                PixelSpriteFrame([
                    "............",
                    ".......aa...",
                    "......kk....",
                    "...kkkkkkkk.",
                    "...khhhhhhk.",
                    "...kkkkkkkk.",
                    "..kkaakkaakk",
                    "...kkkkkkkk.",
                    "..kbbbbbbbbk",
                    "...kk....kk.",
                    "....kk..kk.a",
                    "............"
                ]),
                // Frame 3: BIG HOP UP +2 ROWS! cyan jet thrusters + spark top-left
                PixelSpriteFrame([
                    "..a...aa....",
                    ".aWa..kk....",
                    "..a.kkkkkkkk",
                    "..kkhhhhhhkk",
                    "..k.kkkkkk.k",
                    "...kaakkaak.",
                    "...kkkkkkkk.",
                    "...kbbbbbbk.",
                    "....kk..kk..",
                    "....a....a..",
                    "............",
                    "............"
                ])
            ],
            .pausedQuota: [
                withBadge([
                    "............",
                    "............",
                    "...aa.......",
                    "...kk.......",
                    ".kkkkkkkk...",
                    ".khhhhhhk...",
                    ".kkkkkkkk...",
                    ".kkakkakk...", // calm 1px resting visor eyes
                    ".kkkkkkkk...",
                    ".kbbbbbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "...aa.......",
                    "...kk.......",
                    ".kkkkkkk....",
                    "kkhhhhhk....",
                    "k.kkkkkk....",
                    ".kaakkaak...",
                    ".kkkkkkkk...",
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kkk..kkk...",
                    ".kkk..kkk...",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "...aa.......",
                    "...kk.......",
                    ".kkkkkk.....",
                    ".khhhhhk....",
                    ".kkkkkkk....",
                    ".kaakkaak...",
                    ".kkkWWkkk...", // happy visor smile
                    "kbbbbbbbbk..",
                    ".kbbhhbbk...",
                    ".kkk..kkk...",
                    ".kkk..kkk...",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "....33......",
                    "....00......",
                    "..00000000..",
                    "..02222220..",
                    "..00000000..",
                    "..00100100..",
                    "..00000000..",
                    "..01111110..",
                    "..000..000..",
                    "..000..000..",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 4. amber (alias: cat) — 橘猫仔 / Cat (#F59E0B)
    // Silhouette: chunky tangerine cat with BIG pointed triangular ears, cream belly & swishing tail!
    // Idle palette (4 colors): k (ink/eyes), b (#F59E0B), h (#FCD34D), c (#FEF3C7 cream).

    public static let amber = PixelSpriteDefinition(
        id: .amber,
        displayName: PixelSpriteLocalizedText(en: "Cat", zhHans: "橘猫仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Tabby cat", zhHans: "橘猫仔"),
        gridSize: .standard,
        accentHex: "#F59E0B",
        palette: merge(sharedBasePalette, [
            "b": "#F59E0B",
            "h": "#FCD34D",
            "c": "#FEF3C7",
            "a": "#FCD34D"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#FCD34D"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "c": "#FFFBEB",
            "a": "#EA580C" // high-contrast warm orange jump sparks on light #EEF0F4
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "............",
                    ".kk....kk...",
                    ".kbk..kbk...",
                    ".kbbkkbbk...",
                    ".khhhhhhk...",
                    ".kbkbbkbk...",
                    ".kbbccbbk.kk",
                    ".kbccccbk.bk",
                    ".kbbccbbkkbk",
                    "..kbbbbbbkk.",
                    "..kkk..kkk..",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: crouch pounce left, tail swishing high right!
                PixelSpriteFrame([
                    "............",
                    "............",
                    ".kk....kk...",
                    ".kbk..kbk.kk",
                    ".kbbkkbbk.bk",
                    ".khhhhhhk.bk",
                    "kbbkbbkbbkbk",
                    ".kbccccbbkk.",
                    ".kbbccbbbk..",
                    ".kbbkkkbbk..",
                    "a.kk...kk...",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): BIG CAT LEAP UP +2 ROWS! star spark top-right!
                PixelSpriteFrame([
                    ".kk....kk.a.",
                    ".kbk..kbkaWa",
                    ".kbbkkbbk.a.",
                    ".khhhhhhk...",
                    "kbbkbbkbbk..",
                    ".kbbccbbk...",
                    ".kbccccbkk..",
                    "..kbbbbkk...",
                    "..kk..kk....",
                    "............",
                    "............",
                    "............"
                ]),
                // Frame 2: land pounce right, tail whipped LEFT!
                PixelSpriteFrame([
                    "............",
                    "............",
                    "...kk....kk.",
                    "kk.kbk..kbk.",
                    "kb.kbbkkbbk.",
                    "kb.khhhhhhk.",
                    "kbkbbkbbkbbk",
                    ".kkbbccccbk.",
                    "..kbbbccbbk.",
                    "..kbbkkkbbk.",
                    "...kk...kk.a",
                    "............"
                ]),
                // Frame 3: BIG CAT LEAP UP +2 ROWS! opposite side + spark top-left!
                PixelSpriteFrame([
                    ".a.kk....kk.",
                    "aWakbk..kbk.",
                    ".a.kbbkkbbk.",
                    "...khhhhhhk.",
                    "..kbbkbbkbbk",
                    "...kbbccbbk.",
                    "..kkbccccbk.",
                    "...kkbbbbk..",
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
                    ".kk...kk....",
                    ".kbk.kbk....",
                    ".kbbkbbk....",
                    "khhhhhhhhk..",
                    "kbkkbbkkbk..", // symmetric flat sleepy `- -` cat eyes
                    ".kbccccbk.kk",
                    ".kbbbbbbbkbk",
                    ".kkkkkkkkkk.",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "............",
                    ".kk...kk....",
                    ".kbk.kbk....",
                    ".kbbkbbk....",
                    "khhhhhhk....",
                    "kbkbbkbk....",
                    ".kbbccbbk.kk",
                    ".kbccccbkkbk",
                    ".kbbbbbbbkk.",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "............",
                    ".kk..kk.....",
                    ".kbkkbk.....",
                    ".kbbbbk.....",
                    ".khhhhhhk...",
                    ".kbkbbkbk...",
                    ".kbbWWbbk.kk",
                    ".kbccccbkkbk",
                    ".kbbbbbbbkk.",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "............",
                    ".00...00....",
                    ".010.010....",
                    ".0110110....",
                    ".0222220....",
                    ".01001000...",
                    ".01333310.00",
                    ".01133110010",
                    "..011111100.",
                    "..000..000..",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
