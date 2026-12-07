import Foundation

extension PixelSpriteCatalog {
    // MARK: - 3. Mesh Operator (`Peer Direct T3` default)

    public static let courier = PixelSpriteDefinition(
        id: .courier,
        displayName: PixelSpriteLocalizedText(en: "Mesh Operator", zhHans: "组网信使"),
        roleSummary: PixelSpriteLocalizedText(en: "Peer Direct default", zhHans: "组网直连默认"),
        accentHex: "#14B8A6",
        palette: merge(sharedBasePalette, [
            "c": "#5EEAD4", // Ocean-teal parka highlight
            "t": "#14B8A6", // Ocean-teal parka midtone
            "d": "#0D7A6E", // Deep teal parka shadow
            "a": "#FDE047", // Brass goggles bright glass
            "o": "#F59E0B", // Amber goggles & satchel
            "u": "#B45309", // Deep brass shadow
            "s": "#FFD5B4", // Warm skin
            "S": "#DFA07A", // Skin shadow / smile
            "r": "#F99AA2", // Cheek blush
            "e": "#14202C", // Eyes
            "i": "#2E4358", // Subtle top-eye sheen
            "m": "#94A3B8", // Radio antenna metal
            "M": "#475569", // Backpack radio body
            "v": "#67E8F9", // Cyan radio wave glow
            "q": "#34D399", // Mint radio wave / beacon
            "j": "#334155", // Dark cargo pants
            "b": "#1E293B"  // Trail boots
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "c": "#76F3E0",
            "v": "#7CEEFF"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "v": "#0284C7",
            "q": "#059669",
            "a": "#FACC15"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "..........kvk...",
                    "..kkkkkkk..m....",
                    ".kcccttttk.m....",
                    ".koWakooak.m....",
                    ".kcsissiskkmk...",
                    ".kcsessesskMk...",
                    ".kcsrsrcsSkMk...",
                    ".kccotttddkMk...",
                    ".kcttotdddkk....",
                    ".ksttottddsk....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: inner cyan wave pulse
                PixelSpriteFrame([
                    "..........v.v...",
                    ".........kvWvk..",
                    "..kkkkkkk..m.v..",
                    ".kcccttttk.m....",
                    ".koWakooak.m....",
                    ".kcsissiskkmk...",
                    ".kcsessesskMk...",
                    ".kcsrsrcsSkMk...",
                    ".kccotttddkMk...",
                    ".kcttotddskk....",
                    ".ksttottddk.....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): expanding double cyan/mint radio arcs!
                PixelSpriteFrame([
                    "............q...",
                    "..........v..q..",
                    "..kkkkkkk.kWkvq.",
                    ".kcccttttk.m.vq.",
                    ".koWakooak.m.q..",
                    ".kcsissiskkmk...",
                    ".kcsessesskMk...",
                    ".kcsrsrcsSkMk...",
                    ".kccotttdskMk...",
                    ".kcttotdddkk....",
                    ".ksttotqddk.....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ]),
                // Frame 2: wide outer wave + fresh inner ping + flashing relay LED
                PixelSpriteFrame([
                    ".............q..",
                    "..........kqk.q.",
                    "..kkkkkkk..m.v.q",
                    ".kcccttttk.m..vq",
                    ".koWakooak.m..q.",
                    ".kcsissiskkmk...",
                    ".kcsessesskMk...",
                    ".kcsrsrcsSkMk...",
                    ".kccotttddkMk...",
                    ".kcttotaddsk....",
                    ".ksttottddkk....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ]),
                // Frame 3: bobbed down 1px, bright antenna burst
                PixelSpriteFrame([
                    "................",
                    "..........vWv...",
                    "..........kWk...",
                    "..kkkkkkk..m.v..",
                    ".kcccttttk.m....",
                    ".koWakooakkmk...",
                    ".kcsissiskMk....",
                    ".kcsessesskMk...",
                    ".kcsrsrcsSkMk...",
                    ".kccotttdskk....",
                    ".ksttottddk.....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    ".........k.kYYYk",
                    ".kkkkkkk.m.kYIYk",
                    ".kccttttkm.kYIYk",
                    ".koWakooakmkYYYk",
                    "ksksissiskmkYIYk",
                    "ksksessesskkYYYk",
                    ".kccsrsssSk.kkk.",
                    ".kccotttddkMk...",
                    "..kttotdddkk....",
                    "..kttottddsk....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "........q..kkkk.",
                    ".......kWkkGGGWk",
                    ".kkkkkk.mkkWGWGk",
                    ".kccctttmkkGWGGk",
                    ".koWakoomk.kkkk.",
                    ".kcssssssskMk...",
                    ".kcsessesskMk...",
                    ".kcsrSSsrSkMk...",
                    ".kccotttddkMk...",
                    ".kcttotdddkk....",
                    ".ksttottddsk....",
                    ".kooutttttdk....",
                    "..kouttdtdk.....",
                    "...kjjk.kjjk....",
                    "...kbbk.kbbk....",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    ".........2....z.",
                    ".0000000.2...z..",
                    "0333222202..zzzz",
                    "030430430010....",
                    "033333333010....",
                    "033003300010....",
                    "033333332010....",
                    "03322221100.....",
                    "03222211120.....",
                    "02212222210.....",
                    ".021221210......",
                    "..0110.0110.....",
                    "..0110.0110.....",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 4. Build Smith (GPU / Build / CI default)

    public static let smith = PixelSpriteDefinition(
        id: .smith,
        displayName: PixelSpriteLocalizedText(en: "Build Smith", zhHans: "构建铁匠"),
        roleSummary: PixelSpriteLocalizedText(en: "GPU / Build default", zhHans: "GPU / 构建默认"),
        accentHex: "#EA8C55",
        palette: merge(sharedBasePalette, [
            "h": "#3B2820", // Dark forge bandana/hair
            "H": "#634538", // Hair/bandana highlight
            "b": "#991B1B", // Crimson forge headband knot
            "y": "#FDE047", // Welding goggles glow lens
            "o": "#F59E0B", // Brass goggles frame
            "s": "#FCC9A5", // Warm tanned skin
            "S": "#D6936B", // Skin shadow / grin
            "e": "#1B1618", // Focused dark eyes
            "i": "#3E3235", // Subtle eye sheen
            "r": "#FB923C", // Rust-orange sleeve highlight
            "R": "#C2410C", // Deep rust undershirt
            "A": "#64748B", // Charcoal leather apron highlight
            "a": "#475569", // Charcoal leather apron midtone
            "d": "#334155", // Deep apron shadow
            "C": "#FDBA74", // Rosy copper hammer highlight
            "c": "#EA8C55", // Copper hammer head
            "u": "#9A3412", // Copper shadow
            "w": "#A16207", // Oak hammer shaft
            "M": "#CBD5E1", // Anvil top highlight
            "m": "#64748B", // Anvil iron body
            "D": "#334155", // Anvil base shadow
            "X": "#FEF08A", // White-hot ember spark
            "x": "#F97316", // Orange ember spark
            "f": "#EF4444"  // Red cooling spark
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "A": "#7B8CA3",
            "a": "#526278",
            "d": "#3B4759"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "X": "#F59E0B",
            "y": "#FACC15",
            "A": "#4B5563",
            "a": "#374151",
            "d": "#1F2937"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkk.......",
                    ".kHHhhhhhk......",
                    "kboWykooybk.....",
                    ".kkooooookk.....",
                    "..ksississkCCCk.",
                    "..ksessesskccuk.",
                    "...kssssSk.kwk..",
                    ".krRkAAaRk.kwk..",
                    ".kRRkAaaRkkswk..",
                    ".ksskAaaadkwk...",
                    "..kkkaaaadkMMMMk",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: wind-up! copper hammer lifted HIGH overhead
                PixelSpriteFrame([
                    "......kCCCk.....",
                    "..kkkkkccuk.....",
                    ".kHHhhhkwk......",
                    "kboWykoowk......",
                    ".kkooooowkk.....",
                    "..kssississk....",
                    "..kssessessk....",
                    "...kssssSk......",
                    ".krRkAAaRk......",
                    ".kRRkAaaRkk.....",
                    ".ksskAaaadk.....",
                    "..kkkaaaadkMMMMk",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): STRIKE! hammer slams anvil with blazing sparks!
                PixelSpriteFrame([
                    "................",
                    "................",
                    "..kkkkkkk....x..",
                    ".kHHhhhhhk..f.X.",
                    "kboWykooybk..X.x",
                    ".kkooooookk.xXx.",
                    "..kssissisk..X..",
                    "..kssessesk.....",
                    ".krRkAAaRkk.....",
                    ".kRRkAaaRkskCCk.",
                    ".ksskAaaadkwcuk.",
                    "..kkkaaaadkXMMMk",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ]),
                // Frame 2: rebound mid-swing, sparks drifting higher
                PixelSpriteFrame([
                    ".............f..",
                    "..kkkkkkk...x.X.",
                    ".kHHhhhhhk...x..",
                    "kboWykooybk.....",
                    ".kkooooookkkCCk.",
                    "..kssissiskkcuk.",
                    "..kssessesk.wk..",
                    "...kssssSk.kwk..",
                    ".krRkAAaRkksk...",
                    ".kRRkAaaRkkk....",
                    ".ksskAaaadk.x...",
                    "..kkkaaaadkMMMMk",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ]),
                // Frame 3: high-right swing with heated glowing billet on anvil
                PixelSpriteFrame([
                    ".........kCCCk..",
                    "..kkkkkk.kccuk..",
                    ".kHHhhhhk.kwk...",
                    "kboWykooykkwk...",
                    ".kkooooookswk...",
                    "..kssissiskk....",
                    "..kssessesk.....",
                    "...kssssSk......",
                    ".krRkAAaRk......",
                    ".kRRkAaaRk......",
                    ".ksskAaaadk.xXx.",
                    "..kkkaaaadkMMMMk",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    "..kkkkkkk..kYYYk",
                    ".kHHhhhhhk.kYIYk",
                    ".koWykooybkkYIYk",
                    "kskooooookkkYYYk",
                    "ksksississkkYIYk",
                    ".krsessesskkYYYk",
                    ".kRRksssSk..kkk.",
                    "..kRkAAaRk......",
                    "...kkAaaRksk....",
                    "...kkAaaadkwk...",
                    "...kkaaaadkCCMk.",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "...........kkkk.",
                    "..kkkkkkk.kGGGWk",
                    ".kHHhhhhhkkWGWGk",
                    "kCCWykooykkGWGGk",
                    "kcckoooook.kkkk.",
                    "kuukssssssk.....",
                    ".kwksessesk.....",
                    ".kwkssSSssk.....",
                    ".ksRkAAaRk......",
                    ".kRRkAaaRkk.....",
                    "..kkkAaaadkXyy..",
                    "...kkaaaadkMMMMk",
                    "...kaddddk.kmmk.",
                    "...kddkddk.kDDk.",
                    "...khhkhhkkDDDDk",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    "..0000000.....z.",
                    ".022111110...z..",
                    "0103303330..zzzz",
                    ".0022222200.....",
                    "..033333330.....",
                    "..030033000.....",
                    "...0333320......",
                    ".021033210......",
                    ".0110322100.....",
                    ".033022211033330",
                    "..000222110.0220",
                    "...0110110..0110",
                    "...0110110011110",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
