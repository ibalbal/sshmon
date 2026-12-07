import Foundation

extension PixelSpriteCatalog {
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
