import Foundation

extension PixelSpriteCatalog {
    // MARK: - 5. violet (alias: archivist) — 紫罗兰星仔 / Wiz (#8B5CF6)
    // Silhouette: iconic tall pointed curved wizard hat + dark face cavity with glowing golden eyes!
    // Idle palette (4 colors): k (ink/face shadow), b (#8B5CF6), h (#C4B5FD), e (#FDE047 glowing gold eyes).

    public static let violet = PixelSpriteDefinition(
        id: .violet,
        displayName: PixelSpriteLocalizedText(en: "Wiz", zhHans: "紫罗兰星仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Star sprite", zhHans: "紫罗兰星仔"),
        gridSize: .standard,
        accentHex: "#8B5CF6",
        palette: merge(sharedBasePalette, [
            "b": "#8B5CF6",
            "h": "#C4B5FD",
            "e": "#FDE047",
            "a": "#FDE047"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#FDE047"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#CA8A04"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    ".....kkk....",
                    "....kbbhk...",
                    "...kbbbk....",
                    "..kbbbbbk...",
                    ".khhhhhhhk..",
                    "kkkkkkkkkkk.",
                    "..kkkkkkk...",
                    "..kkekekk...",
                    "..kbbbbbk...",
                    "..kbbhbbk...",
                    "..kkkkkkk...",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: crouch cast left, hat tip bent left, low star spark
                PixelSpriteFrame([
                    "............",
                    "...kkk......",
                    "..kbbhk.....",
                    "..kbbbk.....",
                    ".kbbbbbbk...",
                    "khhhhhhhhk..",
                    ".kkkkkkkk...",
                    ".kkekekkk...",
                    "kbbbbbbbbk..",
                    ".kbbhhbbk...",
                    "a.kkkkkk....",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): LEVITATE UP +2 ROWS! casting giant gold star top-right!
                PixelSpriteFrame([
                    "....kkk..a..",
                    "...kbbhkaWa.",
                    "..kbbbk..a..",
                    ".kbbbbbk....",
                    "kkkkkkkkk...",
                    ".kkekekk....",
                    "kbbbbbbbk...",
                    ".kbbhbbk....",
                    "..kk.kk.....",
                    "............",
                    "............",
                    "............"
                ]),
                // Frame 2: crouch cast right, hat tip bent right, low star spark
                PixelSpriteFrame([
                    "............",
                    "......kkk...",
                    ".....khbbk..",
                    ".....kbbbk..",
                    "...kbbbbbbk.",
                    "..khhhhhhhhk",
                    "...kkkkkkkk.",
                    "...kkkekekk.",
                    "..kbbbbbbbbk",
                    "...kbbhhbbk.",
                    "....kkkkkk.a",
                    "............"
                ]),
                // Frame 3: LEVITATE UP +2 ROWS! casting giant gold star top-left!
                PixelSpriteFrame([
                    "..a..kkk....",
                    ".aWakhbbk...",
                    "..a..kbbbk..",
                    "....kbbbbbk.",
                    "...kkkkkkkkk",
                    "....kkekekk.",
                    "...kbbbbbbbk",
                    "....kbbhbbk.",
                    ".....kk.kk..",
                    "............",
                    "............",
                    "............"
                ])
            ],
            .pausedQuota: [
                withBadge([
                    "............",
                    "............",
                    "...kk.......",
                    "..kbbk......",
                    ".kbbbbk.....",
                    "khhhhhhhk...",
                    "kkkkkkkkkk..",
                    ".kkhkkhkk...", // calm resting lavender closed eyes in dark hood
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "...kk.......",
                    "..kbbk......",
                    ".kbbbbk.....",
                    "khhhhhhk....",
                    "kkkkkkkk....",
                    ".kkkkkkk....",
                    "kkkekekk....", // crisp centered pair of 2 glowing gold eyes + left raised arm
                    "k.kbbbbk....",
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "..kk........",
                    ".kbbk.......",
                    ".kbbbk......",
                    "khhhhhk.....",
                    "kkkkkkkk....",
                    ".kkkkkkk....",
                    ".kkeWekk....", // bright glowing happy gold eyes + sparkle
                    "kbbbbbbbbk..",
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "....000.....",
                    "...01120....",
                    "..01110.....",
                    ".0111110....",
                    "022222220...",
                    ".0000000....",
                    ".0020200....",
                    ".0111110....",
                    ".0112110....",
                    ".0000000....",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 6. cyan (alias: courier) — 青色电波仔 / Pulse (#06B6D4)
    // Silhouette: round astronaut/radio buddy with side ear-pods & pulsing signal wave bar on top!
    // Idle palette (5 colors): k (ink/eyes), b (#06B6D4), h (#67E8F9), d (#0E7490 pods), a (signal wave).

    public static let cyan = PixelSpriteDefinition(
        id: .cyan,
        displayName: PixelSpriteLocalizedText(en: "Pulse", zhHans: "青色电波仔"),
        roleSummary: PixelSpriteLocalizedText(en: "Radio buddy", zhHans: "青色电波仔"),
        gridSize: .standard,
        accentHex: "#06B6D4",
        palette: merge(sharedBasePalette, [
            "b": "#06B6D4",
            "h": "#67E8F9",
            "d": "#0E7490",
            "a": "#A5F3FC"
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "a": "#A5F3FC"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "a": "#0284C7"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "....aaaa....",
                    ".....aa.....",
                    "...kkkkkk...",
                    "..kbbbbbbk..",
                    ".dkhhhhhhkd.",
                    ".dkhkhhkhkd.",
                    ".dkhkhhkhkd.",
                    "..kbbbbbbk..",
                    "..kbbhhbbk..",
                    "..kbbkkbbk..",
                    "...kk..kk...",
                    "............"
                ])
            ],
            .working: [
                // Frame 0: grounded left + low pulse bar
                PixelSpriteFrame([
                    "............",
                    "............",
                    "...aaaa.....",
                    "..kkkkkk....",
                    ".kbbbbbbk...",
                    "dkhhhhhhkd..",
                    "dkhkhhkhkd..",
                    "dkbbbbbbkd..",
                    ".kbbhhbbk...",
                    ".kbbkkbbk...",
                    "a.kk..kk....",
                    "............"
                ]),
                // Frame 1 (peak / Reduce Motion): HOP UP +2 ROWS! separated signal arc + cross spark top-right!
                PixelSpriteFrame([
                    "..aaaaaa..a.",
                    "...aa.aa.aWa",
                    "..kkkkkk..a.",
                    ".kbbbbbbk...",
                    "dkhhhhhhkd..",
                    "dkhkhhkhkd..",
                    ".kbbbbbbk...",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............",
                    "............",
                    "............"
                ]),
                // Frame 2: grounded right + pulse bar right
                PixelSpriteFrame([
                    "............",
                    "............",
                    ".....aaaa...",
                    "....kkkkkk..",
                    "...kbbbbbbk.",
                    "..dkhhhhhhkd",
                    "..dkhkhhkhkd",
                    "..dkbbbbbbkd",
                    "...kbbhhbbk.",
                    "...kbbkkbbk.",
                    "....kk..kk.a",
                    "............"
                ]),
                // Frame 3: HOP UP +2 ROWS! separated signal arc + cross spark top-left!
                PixelSpriteFrame([
                    ".a..aaaaaa..",
                    "aWa.aa.aa...",
                    ".a..kkkkkk..",
                    "...kbbbbbbk.",
                    "..dkhhhhhhkd",
                    "..dkhkhhkhkd",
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
                    "...aaaa.....",
                    "..kkkkkk....",
                    ".kbbbbbbk...",
                    "dkhhhhhhkd..",
                    "dkkkhhkkkd..", // flat sleepy `- -` eyes
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kkkkkkkk...",
                    "............"
                ], pausedQuotaBadge)
            ],
            .waiting: [
                withBadge([
                    "............",
                    "..aaaa......",
                    "..kkkkkk....",
                    ".kbbbbbk....",
                    "k.khhhhk....",
                    "dkhkhhkhkd..",
                    "dkhkhhkhkd..",
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], waitingBadge)
            ],
            .completed: [
                withBadge([
                    "............",
                    "..aaa.......",
                    ".kkkkkk.....",
                    ".kbbbbbk....",
                    "dkhhhhhhk...",
                    "dkhkhhkhkd..",
                    "dkhhWWhhkd..", // happy smile inside aqua visor
                    ".kbbbbbbk...",
                    ".kbbhhbbk...",
                    ".kbbkkbbk...",
                    "..kk..kk....",
                    "............"
                ], completedBadge)
            ],
            .offline: [
                withBadge([
                    "............",
                    "............",
                    "....333.....",
                    "..000000....",
                    ".01111110...",
                    "0022222200..",
                    "0000220000..",
                    ".01111110...",
                    ".01122110...",
                    ".01100110...",
                    "..00..00....",
                    "............"
                ], offlineBadge)
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
