import Foundation

extension PixelSpriteCatalog {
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
}
