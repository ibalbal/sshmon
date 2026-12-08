import Foundation

extension PixelSpriteCatalog {
    // MARK: - 1. mint (alias: coder) — 薄荷芽 / Sprout (#22C55E)
    // Silhouette: rounded chunky emerald cube with twin lime sprout leaves on top.
    // Idle palette (4 colors): k (ink/eyes), b (#22C55E), h (#4ADE80), a (#BEF264 / #65A30D light).

    public static let mint = PixelSpriteDefinition(
        id: .mint,
        displayName: PixelSpriteLocalizedText(en: "Sprout", zhHans: "薄荷芽"),
        roleSummary: PixelSpriteLocalizedText(en: "Mint buddy", zhHans: "薄荷小方块"),
        gridSize: .standard,
        accentHex: "#22C55E",
        palette: merge(sharedBasePalette, [
            "b": "#22C55E",
            "h": "#4ADE80",
            "a": "#BEF264"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#BEF264"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#65A30D"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "............",
                    "...aa..aa...",
                    "....kaak....",
                    "..kkkkkkkk..",
                    ".khhhhhhhhk.",
                    ".khbbbbbbhk.",
                    ".kbkbbbbkbk.",
                    ".kbkbbbbkbk.",
                    ".kbbbbbbbbk.",
                    ".kbbkkkkbbk.",
                    "..kk....kk..",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: grounded squash leaned left, left arm pumping, lime spark low-left
                PixelSpriteFrame([
                    "............",
                    "............",
                    "..aa.aa.....",
                    "...kaak.....",
                    ".kkkkkkkk...",
                    "khhhhhhhhk..",
                    "kbkbbbbkbk..",
                    "kbbbbbbbbkk.",
                    ".kbbbbbbbk..",
                    ".kbbkkkbbk..",
                    "a.kk...kk...",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): WHOLE BODY HOPPED UP 2 ROWS! arms up + cross spark right
                PixelSpriteFrame([
                    "..aa.aa..a..",
                    "...kaak.aWa.",
                    ".kkkkkkkk.a.",
                    "khhhhhhhhk..",
                    "kbkbbbbkbk..",
                    "kbhbbbbhbk..",
                    ".kbbbbbbk...",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............",
                    "............",
                    "............"
                ]),
                // Frame 2: grounded squash leaned right, right arm pumping, lime spark low-right
                PixelSpriteFrame([
                    "............",
                    "............",
                    ".....aa.aa..",
                    ".....kaak...",
                    "...kkkkkkkk.",
                    "..khhhhhhhhk",
                    "..kbkbbbbkbk",
                    ".kkbbbbbbbbk",
                    "..kbbbbbbbk.",
                    "..kbbkkkbbk.",
                    "...kk...kk.a",
                    "............"
                ]),
                // Frame 3: WHOLE BODY HOPPED UP 2 ROWS! opposite side + cross spark top-left
                PixelSpriteFrame([
                    "..a..aa.aa..",
                    ".aWa.kaak...",
                    "..a.kkkkkkk.",
                    "...khhhhhhk.",
                    "..kbkbbbbkbk",
                    "..kbhbbbbhbk",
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
                    "..aa.aa.....",
                    "...kaak.....",
                    ".kkkkkkkk...",
                    "khhhhhhhhk..",
                    "kbkkbbkkbk..", // flat 2x1 sleepy `- -` eyes
                    "kbbbbbbbbk..",
                    ".kbbkkbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "............",
                    "..aa.aa.....",
                    "...kaak.....",
                    "k.kkkkk.....",
                    "kbhhhhhk....",
                    ".kbbbbbbk...",
                    ".kbkbbkbk...",
                    ".kbkbbkbk...",
                    ".kbbbbbbk...",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "............",
                    "..aa.aa.....",
                    "...kaak.....",
                    ".kkkkkkk....",
                    "khhhhhhhk...",
                    "khbbbbbbhk..",
                    "kbkbbbbkbk..",
                    "kbbbWWbbbk..", // cheerful bright open smile
                    "kbbbbbbbbk..",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "............",
                    "...33.33....",
                    "....0330....",
                    "..0000000...",
                    ".022222220..",
                    ".011111110..",
                    ".010010010..", // calm flat closed eyes
                    ".011111110..",
                    ".011000110..",
                    "..00...00...",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 2. cobalt (alias: mechanic) — 钴蓝工仔 / Buddy (#3B82F6)
    // Silhouette: chunky round cobalt buddy wearing a sunny yellow hard-hat with raised top bump.
    // Idle palette (5 colors): k (ink/eyes), b (#3B82F6), h (#93C5FD), a (#FACC15), W (helmet glint).

    public static let cobalt = PixelSpriteDefinition(
        id: .cobalt,
        displayName: PixelSpriteLocalizedText(en: "Buddy", zhHans: "钴蓝工仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Cobalt builder", zhHans: "钴蓝工仔"),
        gridSize: .standard,
        accentHex: "#3B82F6",
        palette: merge(sharedBasePalette, [
            "b": "#3B82F6",
            "h": "#93C5FD",
            "a": "#FACC15"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#FACC15"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#EAB308"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "............",
                    "....kkkk....",
                    "...kaWWak...",
                    "..kaaaaaak..",
                    ".kkkkkkkkkk.",
                    "..khhhhhhk..",
                    "..khkhhkhk..",
                    "..khhhhhhk..",
                    "..kbbbbbbk..",
                    "..kbbkkbbk..",
                    "..kkk..kkk..",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: grounded wide squat left + gold spark low-left
                PixelSpriteFrame([
                    "............",
                    "............",
                    "...kkkk.....",
                    "..kaWWak....",
                    ".kaaaaaak...",
                    "kkkkkkkkkk..",
                    ".khhhhhhhk..",
                    "kbhkhhkhbk..",
                    ".kbbbbbbbk..",
                    ".kbbkkkbbk..",
                    "a.kk...kk...",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): BIG HOP UP +2 ROWS! arms raised wide + spark right
                PixelSpriteFrame([
                    "...kkkk..a..",
                    "..kaWWakaWa.",
                    ".kaaaaaak.a.",
                    "kkkkkkkkkk..",
                    "kbkhhhhkbk..",
                    ".kkhkhhkhkk.",
                    "..kbbbbbbk..",
                    "..kbbkkbbk..",
                    "..kk....kk..",
                    "............",
                    "............",
                    "............"
                ]),
                // Frame 2: grounded wide squat right + spark low-right
                PixelSpriteFrame([
                    "............",
                    "............",
                    ".....kkkk...",
                    "....kaWWak..",
                    "...kaaaaaak.",
                    "..kkkkkkkkkk",
                    "..khhhhhhhk.",
                    "..kbhkhhkhbk",
                    "..kbbbbbbbk.",
                    "..kbbkkkbbk.",
                    "...kk...kk.a",
                    "............"
                ]),
                // Frame 3: BIG HOP UP +2 ROWS! right-tilted + spark top-left
                PixelSpriteFrame([
                    "..a..kkkk...",
                    ".aWakaWWak..",
                    "..a.kaaaaak.",
                    "..kkkkkkkkkk",
                    "..kbkhhhhkbk",
                    ".kkhkhhkhkk.",
                    "..kbbbbbbk..",
                    "..kbbkkbbk..",
                    "..kk....kk..",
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
                    "..kkkkk.....",
                    ".kaWWWak....",
                    "kaaaaaaak...",
                    "kkkkkkkkkk..",
                    "khhhhhhhhk..",
                    "khkkhhkkhk..", // symmetric flat 2x1 sleepy `- -` eyes
                    ".kbbbbbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "............",
                    "..kkkk......",
                    ".kaWWak.....",
                    "kaaaaaak....",
                    "kkkkkkkk....",
                    "kbkhhhhk....",
                    "k.khkhhkk...",
                    "..khhhhhhk..",
                    "..kbbbbbbk..",
                    "..kbbkkbbk..",
                    "..kk....kk..",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "............",
                    "..kkkk......",
                    ".kaWWak.....",
                    "kaaaaaak....",
                    "kkkkkkkkk...",
                    ".khhhhhhk...",
                    ".khkhhkhk...",
                    ".khhWWWhk...", // happy grin
                    "kbbbbbbbbk..",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "............",
                    "...0000.....",
                    "..033330....",
                    ".00000000...",
                    "..0222220...",
                    "..0002000...", // flat closed eyes
                    "..0222220...",
                    "..0111110...",
                    "..01100110..",
                    "..000..000..",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
