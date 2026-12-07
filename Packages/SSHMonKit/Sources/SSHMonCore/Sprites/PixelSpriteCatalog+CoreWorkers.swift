import Foundation

extension PixelSpriteCatalog {
    // MARK: - 1. Studio Coder (`This Mac` default)

    public static let coder = PixelSpriteDefinition(
        id: .coder,
        displayName: PixelSpriteLocalizedText(en: "Studio Coder", zhHans: "程序员"),
        roleSummary: PixelSpriteLocalizedText(en: "Local Mac default", zhHans: "本机默认"),
        accentHex: "#2EC486",
        palette: merge(sharedBasePalette, [
            "h": "#6EE7B7", // Mint hoodie highlight
            "g": "#2EC486", // Emerald hoodie midtone
            "d": "#1B8A5E", // Deep pine hoodie shadow
            "P": "#A78BFA", // Violet headphone highlight
            "p": "#7C6BF2", // Violet headphone midtone
            "v": "#4C3FA8", // Indigo headphone shadow
            "B": "#78523E", // Warm chestnut hair highlight
            "b": "#4A3228", // Espresso hair midtone
            "s": "#FFD6B8", // Warm peach skin
            "S": "#E3A67F", // Skin shadow / warm smile
            "r": "#F99AA5", // Rosy cheek blush
            "e": "#1B1E33", // Expressive dark eyes
            "i": "#3B4063", // Subtle top-eye sheen
            "c": "#5CE1FF", // Sky-cyan laptop screen glow
            "C": "#E0FAFF", // Bright code pixels
            "a": "#34D399", // Mint code accent
            "m": "#94A3B8", // Laptop aluminum shell
            "M": "#475569", // Laptop dark base
            "j": "#334155", // Slate jeans
            "u": "#E2E8F0", // Crisp sneakers
            "t": "#F07A48", // Warm terracotta coffee mug
            "T": "#B2481F", // Mug shadow
            "w": "#E2E8F0"  // Coffee steam / hoodie cord
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "w": "#E2EBF5"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "c": "#0EA5E9",
            "C": "#E0F2FE",
            "w": "#8FA0B5",
            "u": "#CBD5E1"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "...kkkkkkk......",
                    "..kPPpppvvpk....",
                    "..kPkbBBbbkpk...",
                    ".kPpkbbbbbkpk...",
                    ".kPvksissiskvk..",
                    ".kPpksesseskvk..",
                    "..kksrsssrSkk...",
                    "..khhggggddk....",
                    ".khhgwgkmmmmkk..",
                    ".khggdgkcCCcak..",
                    ".ksggdgkcaCcck..",
                    "..kdddkMMMMMMk..",
                    "...kjjk..kjjk...",
                    "...kuuk..kuuk...",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: left hand up typing, right hand down, cyan code scrolling
                PixelSpriteFrame([
                    "................",
                    "...kkkkkkk......",
                    "..kPPpppvvpk....",
                    "..kPkbBBbbkpk...",
                    ".kPpkbbbbbkpk...",
                    ".kPvkssissikvk..",
                    ".kPpkssessekvk..",
                    "..kksrsssscSk...",
                    "..khhggggddkC...",
                    ".khsgwgkmmmmmk..",
                    ".khggdgkCCcaCk..",
                    "..kggskkccCack..",
                    "..kdddkMMMMMMk..",
                    "...kjjk..kjjk...",
                    "...kuuk..kuuk...",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): bobbed down 1px, brisk typing + bright code sparks!
                PixelSpriteFrame([
                    "................",
                    "................",
                    "...kkkkkkk..a...",
                    "..kPPpppvvpkC.c.",
                    "..kPkbBBbbkpk...",
                    ".kPpkbbbbbkpk...",
                    ".kPvkssissikvk..",
                    ".kPpkssessekvk..",
                    "..kksrsssscSk...",
                    ".khhggggkmmmmmk.",
                    ".khggsgkCacCCck.",
                    "..kggsskCCcaCck.",
                    "..kdddkMMMMMMMk.",
                    "...kjjk..kjjk...",
                    "...kuuk..kuuk...",
                    "................"
                ]),
                // Frame 2: up beat, right hand tapping Enter, cyan line sweep
                PixelSpriteFrame([
                    "................",
                    "...kkkkkkk...c..",
                    "..kPPpppvvpk..a.",
                    "..kPkbBBbbkpk...",
                    ".kPpkbbbbbkpk...",
                    ".kPvkssissikvk..",
                    ".kPpkssessekvk..",
                    "..kksrsssscSk...",
                    "..khhggggdsk....",
                    ".khhgwgkmmmmmk..",
                    ".khgsdgkcaCCCk..",
                    "..kggdgkCCCCak..",
                    "..kdddkMMMMMMk..",
                    "...kjjk..kjjk...",
                    "...kuuk..kuuk...",
                    "................"
                ]),
                // Frame 3: bobbed down 1px, alternating chord + green spark
                PixelSpriteFrame([
                    "................",
                    "................",
                    "...kkkkkkk......",
                    "..kPPpppvvpk.a..",
                    "..kPkbBBbbkpk...",
                    ".kPpkbbbbbkpk...",
                    ".kPvkssissikvk..",
                    ".kPpkssessekvk..",
                    "..kksrsssscSk...",
                    ".khsgwggkmmmmmk.",
                    ".khggdgkccCCack.",
                    "..kggsskacCCCck.",
                    "..kdddkMMMMMMMk.",
                    "...kjjk..kjjk...",
                    "...kuuk..kuuk...",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    "..kkkkkkk..kYYYk",
                    ".kPPpppvvp.kYIYk",
                    ".kPkbBBbbkkkYIYk",
                    ".kPkbbbbbkpkYYYk",
                    "kskksissiskkYIYk",
                    "kskksesseskkYYYk",
                    ".khksrsssrSkkkk.",
                    ".khhggggddk.....",
                    "..kggwgdddk.....",
                    "..khgggggsk.....",
                    "..kdddddkk......",
                    "...kjjkkjjk.....",
                    "...kjjk.kjjk....",
                    "...kuuk.kuuk....",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "...........kkkk.",
                    "..kkkkkkk.kGGGWk",
                    ".kPPpppvpkkWGWGk",
                    ".kPkbBBbbkkGWGGk",
                    ".kPkbbbbbk.kkkk.",
                    ".kPksssssskvk...",
                    ".kPksesseskvw...",
                    "..kksrSSrSk..w..",
                    "..khhggggddk.w..",
                    ".khhgwgdddkkkkk.",
                    ".khggdgddskWtttk",
                    ".ksggdgddsktTTtk",
                    "..kddddddkkttTkk",
                    "...kjjk..kjjkk..",
                    "...kuuk..kuuk...",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    "..0000000.....z.",
                    ".033222110...z..",
                    ".03012211020zzzz",
                    "032011111020....",
                    "0310333333010...",
                    "0320300300010...",
                    ".00333333200....",
                    ".0332222110.....",
                    "0332321022220...",
                    "0322121011110...",
                    ".011111000000...",
                    "..0110..0110....",
                    "..0220..0220....",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 2. Ops Mechanic (Linux SSH default)

    public static let mechanic = PixelSpriteDefinition(
        id: .mechanic,
        displayName: PixelSpriteLocalizedText(en: "Ops Mechanic", zhHans: "运维技师"),
        roleSummary: PixelSpriteLocalizedText(en: "Linux SSH default", zhHans: "Linux 主机默认"),
        accentHex: "#3B82F6",
        palette: merge(sharedBasePalette, [
            "T": "#F69D72", // Terracotta cap highlight
            "t": "#E06D3B", // Terracotta cap midtone
            "r": "#A9441E", // Terracotta cap shadow
            "h": "#4A3426", // Dark brown hair
            "s": "#FFD5B4", // Warm skin
            "S": "#E0A27A", // Skin shadow / smile
            "c": "#F99AA2", // Cheek blush
            "e": "#1A1E2E", // Dark eyes
            "i": "#38415C", // Subtle top-eye sheen
            "w": "#F1F5F9", // Crisp tee highlight
            "b": "#60A5FA", // Cobalt denim highlight
            "o": "#3B82F6", // Cobalt denim midtone
            "n": "#1E4E9E", // Deep denim shadow
            "y": "#FBBF24", // Brass overall buttons
            "M": "#F8FAFC", // Wrench highlight
            "m": "#CBD5E1", // Wrench metallic silver
            "u": "#64748B", // Wrench steel shadow
            "d": "#6B4226", // Leather work boots
            "D": "#422714", // Boot shadow
            "X": "#FEF08A", // Bright spark core
            "x": "#F97316"  // Warm spark tail
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "b": "#72B2FF",
            "o": "#478DF7"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "M": "#E2E8F0",
            "m": "#94A3B8",
            "X": "#F59E0B",
            "x": "#EA580C"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "...kkkkkkk......",
                    "..kTTttttrk.....",
                    "..kTttttttrrkk..",
                    "..khhkkkkrrrrk..",
                    "..khksississk...",
                    "..khksessesskMk.",
                    "...kcsssssckm.mk",
                    "..kwwkbbbkwwkmmk",
                    ".kwwkbyoybkwkmk.",
                    ".kswkbooonksmk..",
                    "..kkkoooonksuk..",
                    "...koooknookk...",
                    "...knnk.knnk....",
                    "...kddk.kDDk....",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: wrench angled high turning bolt
                PixelSpriteFrame([
                    "................",
                    "...kkkkkkk......",
                    "..kTTttttrk.....",
                    "..kTttttttrrkk..",
                    "..khhkkkkrrrrkMk",
                    "..khkssissiskm.m",
                    "..khkssesseskmmk",
                    "...kcsssssSkmuk.",
                    "..kwwkbbbkwsmk..",
                    ".kwwkbyoybksk...",
                    ".kswkbooonkk....",
                    "..kkkoooonk.....",
                    "...koooknook....",
                    "...knnk.knnk....",
                    "...kddk.kDDk....",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): cranked down + bright gold spark burst!
                PixelSpriteFrame([
                    "................",
                    "................",
                    "...kkkkkkk...x..",
                    "..kTTttttrk.xXx.",
                    "..kTttttttrkkXk.",
                    "..khhkkkkrrrrkx.",
                    "..khkssissisk...",
                    "..khkssessesk...",
                    "..kkcsssssSkkkk.",
                    ".kwwkbyoybksmmMk",
                    ".kswkbooonksk.uk",
                    "..kkkoooonk..kk.",
                    "...koooknook....",
                    "...knnk.knnk....",
                    "...kddk.kDDk....",
                    "................"
                ]),
                // Frame 2: back-crank up with flying embers
                PixelSpriteFrame([
                    "................",
                    "...kkkkkkk...X..",
                    "..kTTttttrk.x...",
                    "..kTttttttrrkk..",
                    "..khhkkkkrrrrkMk",
                    "..khkssissiskM.k",
                    "..khkssesseskmmk",
                    "...kcsssssSkmuk.",
                    "..kwwkbbbksskk..",
                    ".kwwkbyoybkk....",
                    ".kswkbooonk.....",
                    "..kkkoooonk.....",
                    "...koooknook....",
                    "...knnk.knnk....",
                    "...kddk.kDDk....",
                    "................"
                ]),
                // Frame 3: twisting mid-stroke with small orange spark
                PixelSpriteFrame([
                    "................",
                    "................",
                    "...kkkkkkk......",
                    "..kTTttttrk.....",
                    "..kTttttttrrkk..",
                    "..khhkkkkrrrrk..",
                    "..khkssissisk.X.",
                    "..khkssesseskx..",
                    "..kkcsssssSkkk..",
                    ".kwwkbyoybksmMk.",
                    ".kswkbooonksmuk.",
                    "..kkkoooonk.kk..",
                    "...koooknook....",
                    "...knnk.knnk....",
                    "...kddk.kDDk....",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    "..kkkkkkk..kYYYk",
                    ".kTTttttrk.kYIYk",
                    ".kTttttttrkkYIYk",
                    "kskhkkkkrrkkYYYk",
                    "kskksissiskkYIYk",
                    ".kwksesseskkYYYk",
                    ".kwwkssssSk.kkk.",
                    "..kwwkbbbkwwk...",
                    "...kkbyoybksk...",
                    "...kboooonkMk...",
                    "...kkooooonmk...",
                    "...koooknookuk..",
                    "...knnk.knnk....",
                    "...kddk.kDDk....",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "...........kkkk.",
                    "..kkkkkkk.kGGGWk",
                    ".kTTttttrkkWGWGk",
                    ".kTttttttkkGWGGk",
                    ".khhkkkkkk.kkkk.",
                    ".khkssssssk.....",
                    ".khksessesk.....",
                    "..kkcsSSsck.....",
                    "..kwwkbbbkwwk...",
                    ".kwwkbyoybkwk...",
                    ".kswkbooonkswk..",
                    "..kkkoooonksmk..",
                    "...koooknookMmk.",
                    "...knnk.knnkuk..",
                    "...kddk.kDDk....",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    "..0000000.....z.",
                    ".033222110...z..",
                    ".03222221100zzzz",
                    ".01100001110....",
                    ".01033333330....",
                    ".01030033000....",
                    "..033333320.....",
                    ".04403330440....",
                    "034032223030....",
                    ".000222210320...",
                    "..02220122020...",
                    "..0110.01100....",
                    "..0110.0110.....",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
