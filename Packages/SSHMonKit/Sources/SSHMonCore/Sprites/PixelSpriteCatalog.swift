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

    private static let sharedBasePalette: [String: String] = [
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

    private static let sharedDarkOverrides: [String: String] = [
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

    private static let sharedLightOverrides: [String: String] = [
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

    private static func merge(_ base: [String: String], _ extra: [String: String]) -> [String: String] {
        base.merging(extra) { _, new in new }
    }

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

    // MARK: - 5. Data Archivist (DB / Storage default)

    public static let archivist = PixelSpriteDefinition(
        id: .archivist,
        displayName: PixelSpriteLocalizedText(en: "Data Archivist", zhHans: "数据馆员"),
        roleSummary: PixelSpriteLocalizedText(en: "DB / Storage default", zhHans: "数据库 / 存储默认"),
        accentHex: "#65A30D",
        palette: merge(sharedBasePalette, [
            "B": "#855A42", // Scholar hair highlight
            "b": "#5A3A28", // Scholar hair midtone
            "s": "#FFE0C4", // Warm fair skin
            "S": "#E3B08A", // Skin shadow / smile
            "y": "#FDE047", // Brass glasses highlight
            "o": "#D97706", // Golden amber trim / tie
            "u": "#92400E", // Deep amber shadow
            "f": "#E0F2FE", // Soft glass lens tint
            "e": "#1E293B", // Dark scholar eyes
            "w": "#FFFBEB", // Cream collared shirt
            "l": "#A3E635", // Sage-olive vest highlight
            "g": "#65A30D", // Sage-olive vest midtone
            "d": "#3F6212", // Deep olive shadow
            "t": "#14B8A6", // Teal data cartridge
            "p": "#F43F5E", // Coral data cartridge
            "c": "#3B82F6", // Cobalt data cartridge
            "q": "#67E8F9", // Aqua page glimmer
            "Q": "#ECFEFF", // Bright page shine
            "j": "#475569", // Tweed trousers
            "n": "#5C3A21"  // Oxford shoes
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "g": "#76BA1B",
            "l": "#B4F04D"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "q": "#0284C7",
            "Q": "#E0F2FE",
            "y": "#D97706"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkk.......",
                    ".kBBbbbbbk......",
                    ".kbbBBbbbbk.....",
                    ".kyyyoyyyk......",
                    ".kyfeyefyk......",
                    ".koooSoook......",
                    "..ksssssSk......",
                    "..kllwowddk.....",
                    ".kwwlgogddkpppk.",
                    ".kswlgggdsktttk.",
                    "..kklgggddkoook.",
                    "...kdddddkkccck.",
                    "...kjjkjjk.kkk..",
                    "...knnk.nk......",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: lifting luminous teal cartridge with aqua glimmer
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkk.......",
                    ".kBBbbbbbk......",
                    ".kbbBBbbbbk.....",
                    ".kyyyoyyyk......",
                    ".kyfeyefyk...q..",
                    ".koooSoook.tttk.",
                    "..ksssssSk.kkk..",
                    "..kllwowddksk...",
                    ".kwwlgogddkpppk.",
                    ".kswlgggddkoook.",
                    "..kklgggddkccck.",
                    "...kdddddk.kkk..",
                    "...kjjkjjk......",
                    "...knnk.nk......",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): flipping glowing aqua page + shimmering sparkles!
                PixelSpriteFrame([
                    "................",
                    "................",
                    "..kkkkkkk...Q...",
                    ".kBBbbbbbk..q.Q.",
                    ".kbbBBbbbbk.....",
                    ".kyyyoyyyk.kqQk.",
                    ".kyWeyWeyk.kQQk.",
                    ".koooSoook.qqkk.",
                    "..ksssssSkksk...",
                    ".kwwlgogddktttk.",
                    ".kswlgggddkpppk.",
                    "..kklgggddkoook.",
                    "...kdddddkkccck.",
                    "...kjjkjjk.kkk..",
                    "...knnk.nk......",
                    "................"
                ]),
                // Frame 2: slotting coral cartridge into stack, aqua gleam
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkk.......",
                    ".kBBbbbbbk...Q..",
                    ".kbbBBbbbbk.....",
                    ".kyyyoyyyk......",
                    ".kyfeyefyk......",
                    ".koooSoook......",
                    "..ksssssSk.pppk.",
                    "..kllwowddskkkq.",
                    ".kwwlgogddktttk.",
                    ".kswlgggddkoook.",
                    "..kklgggddkccck.",
                    "...kdddddk.kkk..",
                    "...kjjkjjk......",
                    "...knnk.nk......",
                    "................"
                ]),
                // Frame 3: bobbed 1px, pushing brass glasses up with bright specular glint
                PixelSpriteFrame([
                    "................",
                    "................",
                    "..kkkkkkk.......",
                    ".kBBbbbbbk......",
                    ".kbbBBbbbbk..q..",
                    ".kyyyoyyyk......",
                    "kskyWeyWeyk.....",
                    ".kkoooSoook.....",
                    "..ksssssSk.tttk.",
                    ".kwwlgogddkpppk.",
                    "..kklgggddkoook.",
                    "..kklgggddkccck.",
                    "...kdddddk.kkk..",
                    "...kjjkjjk......",
                    "...knnk.nk......",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    "..kkkkkkk..kYYYk",
                    ".kBBbbbbbk.kYIYk",
                    ".kbbBBbbbbkkYIYk",
                    ".kyyyoyyyk.kYYYk",
                    "kskyfeyefykkYIYk",
                    "kskoooSoookkYYYk",
                    ".kwkssssSk..kkk.",
                    "..kllwowddk.....",
                    "...klgogddktttk.",
                    "...klgggddkpppk.",
                    "...klgggddkoook.",
                    "...kdddddk.kkk..",
                    "...kjjkjjk......",
                    "...knnk.nk......",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "...........kkkk.",
                    "..kkkkkkk.kGGGWk",
                    ".kBBbbbbbkkWGWGk",
                    ".kbbBBbbbkkGWGGk",
                    ".kyyyoyyyk.kkkk.",
                    ".kyefyfeyk......",
                    ".koooSoook...q..",
                    "..kssSSssk.tttk.",
                    "..kllwowddkpppk.",
                    ".kwwlgogddkoook.",
                    ".kswlgggdskccck.",
                    "..kklgggddkqqqk.",
                    "...kdddddk.kkk..",
                    "...kjjkjjk......",
                    "...knnk.nk......",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    "..0000000.....z.",
                    ".022111110...z..",
                    ".0112211110.zzzz",
                    ".033323330......",
                    ".030030030......",
                    ".022232220......",
                    "..03333320......",
                    "..033424110.....",
                    ".03432221102220.",
                    "..0032221103330.",
                    "...011111001110.",
                    "...0110110.000..",
                    "...0110.10......",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 6. Agent Bot (AI / CLI default)

    public static let bot = PixelSpriteDefinition(
        id: .bot,
        displayName: PixelSpriteLocalizedText(en: "Agent Bot", zhHans: "智能体"),
        roleSummary: PixelSpriteLocalizedText(en: "AI / Agent default", zhHans: "AI / Agent 默认"),
        accentHex: "#34D399",
        palette: merge(sharedBasePalette, [
            "H": "#FAF6EE", // Retro Macintosh-cream highlight
            "c": "#E8E1D3", // Cream shell midtone
            "C": "#BFB5A2", // Warm putty shadow
            "m": "#94A3B8", // Slate limb highlight
            "s": "#64748B", // Slate chassis midtone
            "d": "#334155", // Deep slate shadow
            "v": "#0F172A", // Dark CRT visor glass
            "e": "#34D399", // Expressive glowing mint eyes
            "q": "#67E8F9", // Glowing cyan scan/prompt
            "y": "#FDE047", // Brass antenna bulb highlight
            "o": "#F59E0B", // Brass coil / waiting alert eyes
            "r": "#FB7185"  // Tiny power LED
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "e": "#4ADE80",
            "q": "#7CEEFF"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "q": "#0284C7",
            "H": "#F5F0E6",
            "c": "#DDD4C4",
            "C": "#AFA490"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    ".....kkk........",
                    "....kyyok.......",
                    ".....kok........",
                    "..kkkkkkkkkk....",
                    ".kHHHHHHHHcCk...",
                    ".kHvvvvvvvvCk...",
                    ".kHveqvveqvCk...",
                    ".kHveevveevCk...",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "..kmkHccrskmk...",
                    ".kmkssddssskmk..",
                    "..kkssddssskk...",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: scanning visor bar LEFT, left arm up, cyan '>' prompt
                PixelSpriteFrame([
                    ".....kkk........",
                    "....kWWyk.......",
                    ".....kok........",
                    "..kkkkkkkkkk....",
                    ".kHHHHHHHHcCk...",
                    ".kHvvvvvvvvCk.q.",
                    ".kHqeevvvvvCk..q",
                    ".kHvvqeevvvCk.q.",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "kmkkHccqeskmk...",
                    ".kkkssddssskmk..",
                    "...kssddssskk...",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): glowing bright cyan center scan + crisp floating '>' spark!
                PixelSpriteFrame([
                    ".....kkk........",
                    "....kWWyk.......",
                    ".....kok.....q..",
                    "..kkkkkkkkkk..W.",
                    ".kHHHHHHHHcCkq..",
                    ".kHvvvvvvvvCk...",
                    ".kHvvqWeqvvCk...",
                    ".kHvvveqvvvCk...",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "kmkkHccqeskkkmk.",
                    ".kkkssddssskkk..",
                    "...kssddsssk....",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................"
                ]),
                // Frame 2: scanning visor bar RIGHT, right arm up, prompt lifted
                PixelSpriteFrame([
                    ".....kkk.....q..",
                    "....kyyok.....q.",
                    ".....kok.....q..",
                    "..kkkkkkkkkk....",
                    ".kHHHHHHHHcCk...",
                    ".kHvvvvvvvvCk...",
                    ".kHvvvvveeqCk...",
                    ".kHvvveeqvvCk...",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "..kmkHccrskkkmk.",
                    ".kmkssddssskkk..",
                    "..kkssddsssk....",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................"
                ]),
                // Frame 3: happy hover-bob up 1px + glowing mint prompt (closed top bulb outline)
                PixelSpriteFrame([
                    ".....kkk........",
                    "....kWWyk.......",
                    "..kkkkokkkkk....",
                    ".kHHHHHHHHcCk...",
                    ".kHvvvvvvvvCk.e.",
                    ".kHveqvvqevCk..e",
                    ".kHvvqeevvvCk.e.",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "kmkkHccerskmk...",
                    ".kkkssddssskmk..",
                    "...kssddssskk...",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "....kkk.....kkk.",
                    "...koook...kYYYk",
                    "....kok....kYIYk",
                    ".kkkkkkkkkkkYIYk",
                    ".kHHHHHHHcckYYYk",
                    ".kHvvvvvvvvkYIYk",
                    "kmHvoovvoovkYYYk",
                    "kmHvoovvoovkkkk.",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "..kkHccrrskmk...",
                    "...kssddssskmk..",
                    "...kssddssskk...",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "....kkk....kkkk.",
                    "...kyyok..kGGGWk",
                    "....kok...kWGWGk",
                    ".kkkkkkkkkkGWGGk",
                    ".kHHHHHHHk.kkkk.",
                    ".kHvvvvvvvvCk...",
                    ".kHvvevvvevCk...",
                    ".kHveveveveCk...",
                    ".kHvvvvvvvvCk...",
                    ".kccccccccCCk...",
                    "..kmkHcceeskmk..",
                    ".kmkssddssskmk..",
                    "..kkssddssskk...",
                    "...kssk.kssk....",
                    "...kddk.kddk....",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "....000.....zzzz",
                    "...03220......z.",
                    "....020......z..",
                    ".0000000000.zzzz",
                    "044444444320....",
                    "041111111120....",
                    "041221122120....",
                    "041111111120....",
                    "033333333220....",
                    ".02033322020....",
                    "0202211222020...",
                    ".00221122200....",
                    "..0220.0220.....",
                    "..0110.0110.....",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 7. Edge Pilot (Gateway / Jump / Bastion default)

    public static let captain = PixelSpriteDefinition(
        id: .captain,
        displayName: PixelSpriteLocalizedText(en: "Edge Pilot", zhHans: "领航员"),
        roleSummary: PixelSpriteLocalizedText(en: "Gateway / Jump default", zhHans: "网关 / 跳板默认"),
        accentHex: "#F43F5E",
        palette: merge(sharedBasePalette, [
            "b": "#3B82F6", // Royal-blue flight coat highlight
            "n": "#1E3A8A", // Navy flight coat midtone
            "d": "#172554", // Deep navy shadow
            "p": "#FB7185", // Coral aviator scarf highlight
            "r": "#F43F5E", // Crimson-coral scarf midtone
            "R": "#BE123C", // Deep crimson scarf shadow
            "y": "#FDE047", // Brass compass & star highlight
            "o": "#F59E0B", // Brass emblem / epaulets
            "u": "#B45309", // Deep brass shadow
            "s": "#FFD5B4", // Warm skin
            "S": "#DFA07A", // Skin shadow / grin
            "c": "#F99AA2", // Rosy cheek
            "e": "#161B2E", // Eyes
            "i": "#33416B", // Subtle top-eye sheen
            "w": "#F8FAFC", // White pilot gloves / glint
            "j": "#1E293B"  // Flight boots
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "b": "#60A5FA",
            "n": "#2B50B0",
            "d": "#1D357A"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "y": "#F59E0B"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkkk......",
                    ".kbbnnoynnk.....",
                    ".kbnkoooookk....",
                    ".kkksuuuuuk.....",
                    "..ksississk.....",
                    "..ksessessk.....",
                    "..kppprrrRkk....",
                    ".koobnrrRrrpk...",
                    ".kbbnnynykrRrk..",
                    ".kwnnnndnk.kRk..",
                    "..kbnnyndnk.....",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: scarf billowing up-right, gold compass glint
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkkk......",
                    ".kbbnnoynnk.....",
                    ".kbnkoooookk.y..",
                    ".kkksuuuuuk.....",
                    "..kssissisk..kk.",
                    "..kssessesk.prpk",
                    "..kppprrrRprrrk.",
                    ".koobnnndnkkkk..",
                    ".kbbnnynynk.....",
                    ".kwnnnndnwk.....",
                    "..kbnnyndnk.....",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): dramatic S-curve scarf + pulsing golden compass star!
                PixelSpriteFrame([
                    ".............y..",
                    "..kkkkkkkk..yWy.",
                    ".kbbnnoynnk..y..",
                    ".kbnkoooookk....",
                    ".kkksuuuuuk.....",
                    "..kssissisk.....",
                    "..ksseseskkpppkk",
                    "..kppprrrRprrrpk",
                    ".koobnnndnkRrrRk",
                    ".kbbnnynynkkRkk.",
                    ".kwnnnndnwk.....",
                    "..kbnnyndnk.....",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ]),
                // Frame 2: scarf dipping down-right + diamond compass pulse
                PixelSpriteFrame([
                    "................",
                    "..kkkkkkkk..y.y.",
                    ".kbbnnoynnk..o..",
                    ".kbnkoooookky.y.",
                    ".kkksuuuuuk.....",
                    "..kssissisk.....",
                    "..kssessesk.....",
                    "..kppprrrRkk....",
                    ".koobnnndnrpk...",
                    ".kbbnnynykrRppk.",
                    ".kwnnnndnwkrrRrk",
                    "..kbnnyndnk.kkk.",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ]),
                // Frame 3: scarf whipping flat mid-air + compass flash
                PixelSpriteFrame([
                    "................",
                    "................",
                    "..kkkkkkkk...W..",
                    ".kbbnnoynnk.yoy.",
                    ".kbnkoooookk....",
                    ".kkksuuuuuk.....",
                    "..kssissisk.....",
                    "..kssessesk.kkk.",
                    "..kppprrrRkprrpk",
                    ".koobnnndnprRrk.",
                    ".kbbnnynynkkkk..",
                    ".kwnnnndnwk.....",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    ".kkkkkkkk..kYYYk",
                    ".kbbnoynnk.kYIYk",
                    ".kbnkooookkkYIYk",
                    "kwkksuuuukkkYYYk",
                    "kwksississkkYIYk",
                    ".kbsessesskkYYYk",
                    ".kbbpprrrRk.kkk.",
                    "..kobnnndnrk....",
                    "...knnynynRrk...",
                    "...knnnndnwk....",
                    "...knnyndnk.....",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ])
            ],
            .completed: [
                PixelSpriteFrame([
                    "...........kkkk.",
                    "..kkkkkkk.kGGGWk",
                    ".kbbnoynnkkWGWGk",
                    "kwwkooookkkGWGGk",
                    "kwkksuuuuk.kkkk.",
                    ".kbksssssk......",
                    ".kbcsesecsk.....",
                    "..kppprrrRkk....",
                    "..kobnnndnrpk...",
                    "...knnynykrRk...",
                    "...knnnndnwRk...",
                    "...knnyndnk.....",
                    "...kndnndnk.....",
                    "...knnkknnk.....",
                    "...kjjk.kjjk....",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    ".00000000.....z.",
                    "0332232220...z..",
                    "03202222200.zzzz",
                    "0003111110......",
                    ".033333330......",
                    ".030033000......",
                    ".033322210......",
                    "02232221120.....",
                    "03222222210.....",
                    "0322221210......",
                    "..02122120......",
                    "..01100110......",
                    "..0110.0110.....",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )

    // MARK: - 8. Terminal Cat (Delightful optional persona!)

    public static let cat = PixelSpriteDefinition(
        id: .cat,
        displayName: PixelSpriteLocalizedText(en: "Terminal Cat", zhHans: "终端橘猫"),
        roleSummary: PixelSpriteLocalizedText(en: "Optional companion", zhHans: "可选萌宠角色"),
        accentHex: "#F59E0B",
        palette: merge(sharedBasePalette, [
            "O": "#FCD34D", // Warm ginger highlight
            "o": "#F59E0B", // Ginger tabby midtone
            "d": "#C2590A", // Deep marmalade tiger stripe
            "w": "#FFFDF8", // Fluffy cream-white calico patch
            "c": "#FFEDD5", // Soft cream shadow
            "p": "#FB7185", // Tiny pink nose & inner ears
            "t": "#14B8A6", // Tiny teal glasses frame
            "T": "#99F6E4", // Teal glasses glint
            "e": "#1E1B2E", // Expressive dark cat eyes
            "m": "#CBD5E1", // Keyboard keycaps highlight
            "s": "#64748B", // Slate keyboard body
            "M": "#334155", // Keyboard dark rim
            "q": "#67E8F9"  // Glowing typed keycap / spark
        ]),
        darkPaletteOverrides: merge(sharedDarkOverrides, [
            "O": "#FDE068"
        ]),
        lightPaletteOverrides: merge(sharedLightOverrides, [
            "w": "#FFF7ED",
            "c": "#FED7AA",
            "q": "#0284C7",
            "t": "#0D9488"
        ]),
        poses: [
            .idle: [
                PixelSpriteFrame([
                    "................",
                    "..kk.....kk.....",
                    ".kOpk...kpok....",
                    ".kOookkkoook....",
                    ".kOOdOdOdOok....",
                    ".ktttOtttttk....",
                    ".ktTetktetTk....",
                    ".kOttpptttok....",
                    ".kkwwwwwwwk.....",
                    "kOk.kOwwwok.....",
                    "kdk.kOwwwook....",
                    ".kokkwwkwwk.....",
                    "..kkwmmmmmwkk...",
                    "...ksmsmsmsMk...",
                    "...kMMMMMMMMk...",
                    "................"
                ])
            ],
            .working: [
                // Frame 0: left paw raised tapping glowing keycap, tail swished high-left
                PixelSpriteFrame([
                    "................",
                    "..kk.....kk.....",
                    ".kOpk...kpok....",
                    ".kOookkkoook....",
                    ".kOOdOdOdOok....",
                    "kktttOtttttk....",
                    "kOtTetktetTk....",
                    "kdkttpptttok....",
                    ".kokwwwwwwk.....",
                    ".kOkOwwwook..q..",
                    "..kkwkwwwok.....",
                    "...kkOwkwwkk....",
                    "...kkqmwmmwkk...",
                    "...ksmsmsmsMk...",
                    "...kMMMMMMMMk...",
                    "................"
                ]),
                // Frame 1 (Reduce Motion peak): bobbed happily, right paw tapping + cyan typing sparks!
                PixelSpriteFrame([
                    "................",
                    "................",
                    "..kk.....kk.....",
                    ".kOpk...kpok....",
                    ".kOookkkoook....",
                    ".kOOdOdOdOok....",
                    ".ktttOtttttk....",
                    "kktWetktWeTk.q..",
                    "kdkttpptttok..q.",
                    "kOkkwwwwwwk..T..",
                    ".kokOwwwowk.....",
                    "..kkwwkwwkk.....",
                    "...kwmmmqmwkk...",
                    "...ksmsmsmsMk...",
                    "...kMMMMMMMMk...",
                    "................"
                ]),
                // Frame 2: right ear perked, center key burst, tail flicked high
                PixelSpriteFrame([
                    ".........kk.....",
                    "..kk....kpok....",
                    ".kOpk...koook...",
                    ".kOookkkoook....",
                    "kkOOdOdOdOok....",
                    "kOkttOtttttk....",
                    "kdktetktetTk....",
                    ".kkttpptttok.T..",
                    "..kOwwwwwwk.....",
                    "..kkOwwwook.....",
                    "...kwkwwowk.....",
                    "...kkwwwkkk.....",
                    "...kwmqmmmwkk...",
                    "...ksmsmsmsMk...",
                    "...kMMMMMMMMk...",
                    "................"
                ]),
                // Frame 3: smashing Enter on right, glasses glint, tail curled low
                PixelSpriteFrame([
                    "................",
                    "................",
                    "..kk.....kk.....",
                    ".kOpk...kpok....",
                    ".kOookkkoook....",
                    ".kOOdOdOdOok....",
                    ".ktttOtttttk....",
                    ".ktTetktetTk....",
                    ".kOttpptttok....",
                    "..kkwwwwwwk.....",
                    "kk.kOwwwwok..q..",
                    "kOk.kwwk.kwk....",
                    ".kdkwmmmmmqmk...",
                    "..kksmsmsmsMk...",
                    "...kMMMMMMMMk...",
                    "................"
                ])
            ],
            .waiting: [
                PixelSpriteFrame([
                    "............kkk.",
                    "..kk....kk.kYYYk",
                    ".kOpk..kpokkYIYk",
                    ".kOookkoookkYIYk",
                    ".kOOdOdOOokkYYYk",
                    "kwkttOttttkkYIYk",
                    "kwktetktetkkYYYk",
                    ".kOttpptttokkkk.",
                    ".kOkwwwwwwk.....",
                    "..kkOwwwook.....",
                    "...kOwwwook.....",
                    "...kkwwkwwk.....",
                    "...kwmmmmmwkk...",
                    "...ksmsmsmsMk...",
                    "...kMMMMMMMMk...",
                    "................"
                ])
            ],
            .completed: [
                // Cozy sitting calico loaf with happy smiling eyes + emerald checkmark badge!
                PixelSpriteFrame([
                    "...........kkkk.",
                    "..kk....kkkGGGWk",
                    ".kOpk..kpkkWGWGk",
                    ".kOookkookkGWGGk",
                    ".kOOdOdOOk.kkkk.",
                    ".kOOtOtttOk.....",
                    ".kOeetkeetk.....",
                    ".kOwppptwok.....",
                    ".kOwwwwwwwok....",
                    ".kOOwwwwwwdook..",
                    "kOkOwwwwwwdOook.",
                    "kdkOOwwwwwOOodk.",
                    ".kokOwwcwwOook..",
                    "..kkkwwkwwkkkk..",
                    "...kkkkkkkkkk...",
                    "................"
                ])
            ],
            .offline: [
                PixelSpriteFrame([
                    "................",
                    "............zzzz",
                    "..............z.",
                    "..00....00...z..",
                    ".0330..0320.zzzz",
                    ".0322002220.....",
                    ".0321213220.....",
                    ".0333333320.....",
                    ".0300330020.....",
                    ".03344444420....",
                    "0303444444120...",
                    "01033444443210..",
                    ".020344344320...",
                    "..00044044000...",
                    "...000000000....",
                    "................"
                ])
            ]
        ],
        reducedMotionWorkingFrameIndex: 1
    )
}
