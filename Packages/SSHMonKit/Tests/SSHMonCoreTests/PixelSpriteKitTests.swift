import XCTest
@testable import SSHMonCore

final class PixelSpriteKitTests: XCTestCase {
    // MARK: - Built-in Catalog, 12×12 Grid & Validation

    func testBuiltInCatalogContainsAll8SessionSpritesInOrderAt12x12() {
        let registry = PixelSpriteRegistry()
        let sprites = registry.allSprites
        XCTAssertEqual(sprites.map(\.id), [.mint, .cobalt, .coral, .amber, .violet, .cyan, .gold, .rose])
        XCTAssertEqual(sprites.count, 8)
        XCTAssertEqual(PixelSpriteGridSize.standard, PixelSpriteGridSize(width: 12, height: 12))
        for sprite in sprites {
            XCTAssertEqual(sprite.gridSize, .standard, "\(sprite.id) must use 12×12 logical grid")
        }
    }

    func testLegacyWave1AliasesResolveSeamlesslyWhilePreservingRawValues() {
        let registry = PixelSpriteRegistry()
        let expected: [(legacy: PixelSpriteID, raw: String, canonical: PixelSpriteID)] = [
            (.coder, "coder", .mint),
            (.mechanic, "mechanic", .cobalt),
            (.bot, "bot", .coral),
            (.cat, "cat", .amber),
            (.archivist, "archivist", .violet),
            (.courier, "courier", .cyan),
            (.smith, "smith", .gold),
            (.captain, "captain", .rose)
        ]
        for pair in expected {
            XCTAssertEqual(pair.legacy.rawValue, pair.raw)
            XCTAssertEqual(pair.legacy.canonicalBuiltInID(), pair.canonical)
            XCTAssertEqual(registry.sprite(for: pair.legacy)?.id, pair.canonical)
            XCTAssertEqual(registry.definition(for: pair.legacy)?.id, pair.canonical)
            XCTAssertEqual(registry.definition(forRawID: " \(pair.raw) ")?.id, pair.canonical)
        }
    }

    func testBuiltInPackPassesStrictValidation() {
        XCTAssertNoThrow(try PixelSpriteRegistry.validate(pack: PixelSpriteCatalog.builtInPack))
    }

    func testEveryBuiltInSpriteHasAll6PosesAndBoldWorkingMotion() throws {
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let idle = try XCTUnwrap(sprite.poses[.idle], "Missing idle for \(sprite.id)")
            let working = try XCTUnwrap(sprite.poses[.working], "Missing working for \(sprite.id)")
            let pausedQuota = try XCTUnwrap(sprite.poses[.pausedQuota], "Missing pausedQuota for \(sprite.id)")
            let waiting = try XCTUnwrap(sprite.poses[.waiting], "Missing waiting for \(sprite.id)")
            let completed = try XCTUnwrap(sprite.poses[.completed], "Missing completed for \(sprite.id)")
            let offline = try XCTUnwrap(sprite.poses[.offline], "Missing offline for \(sprite.id)")

            XCTAssertEqual(idle.count, 1, "\(sprite.id) idle must be 1 static frame")
            XCTAssertEqual(working.count, 4, "\(sprite.id) working must have 4 animation frames")
            XCTAssertEqual(pausedQuota.count, 1, "\(sprite.id) pausedQuota must be 1 static frame")
            XCTAssertEqual(waiting.count, 1, "\(sprite.id) waiting must be 1 static frame")
            XCTAssertEqual(completed.count, 1, "\(sprite.id) completed must be 1 static frame")
            XCTAssertEqual(offline.count, 1, "\(sprite.id) offline must be 1 static frame")

            // All 4 working frames must be distinct with BIG unmistakable silhouette shift at 24pt.
            XCTAssertEqual(Set(working).count, 4, "\(sprite.id) working frames must all be distinct")
            for idx in 0..<working.count {
                let next = working[(idx + 1) % working.count]
                let diff = pixelDifferenceCount(working[idx], next)
                XCTAssertGreaterThanOrEqual(diff, 24, "\(sprite.id) work[\(idx)]->work[\((idx + 1) % 4)] diff=\(diff)")
            }

            // Every static status pose must be pairwise distinct from idle and every other status pose.
            let staticFrames = [idle[0], pausedQuota[0], waiting[0], completed[0], offline[0]]
            XCTAssertEqual(Set(staticFrames).count, 5, "\(sprite.id) static poses must all be visually distinct")
        }
    }

    func testStaticPosesNeverAdvanceWithTickAndOnlyWorkingAnimates() {
        let staticPoses: [PixelSpritePose] = [.idle, .pausedQuota, .waiting, .completed, .offline]
        for pose in staticPoses {
            XCTAssertFalse(pose.isAnimated, "\(pose) must not animate")
        }
        XCTAssertTrue(PixelSpritePose.working.isAnimated)

        let ticks = [-7, -1, 0, 1, 2, 3, 4, 17, 1024]
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            for pose in staticPoses {
                for tick in ticks {
                    XCTAssertEqual(sprite.frameIndex(for: pose, tick: tick, reduceMotion: false), 0, "\(sprite.id) \(pose) moved at \(tick)")
                }
            }
            for tick in ticks {
                let idx = sprite.frameIndex(for: .working, tick: tick, reduceMotion: false)
                XCTAssertTrue((0..<4).contains(idx))
            }
        }
    }

    func testReduceMotionWorkingReturnsDistinctStaticPeakFrame() throws {
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let expected = sprite.reducedMotionWorkingFrameIndex
            for tick in [0, 1, 2, 3, 42] {
                XCTAssertEqual(sprite.frameIndex(for: .working, tick: tick, reduceMotion: true), expected, "\(sprite.id) RM frame")
            }
            let idleFrame = try XCTUnwrap(sprite.frame(for: .idle, tick: 0, reduceMotion: true))
            let reducedWorkFrame = try XCTUnwrap(sprite.frame(for: .working, tick: 0, reduceMotion: true))
            XCTAssertNotEqual(reducedWorkFrame, idleFrame, "\(sprite.id) Reduce Motion working frame must differ from idle")
        }
    }

    func testBuiltInSpritesEnforceSimple4To5ColorRestraintInIdle() {
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let idleFrame = sprite.poses[.idle]![0]
            let usedKeys = Set(idleFrame.rows.joined().filter { $0 != "." && $0 != " " })
            let lut = sprite.resolvedPalette(for: .dark)
            let distinctColors = Set(usedKeys.compactMap { lut[$0] })
            XCTAssertTrue((4...5).contains(distinctColors.count), "\(sprite.id) idle colors=\(distinctColors.count), expected 4...5")
        }
    }

    func testRasterizationByteSizeOverridesAndAdaptiveRim() {
        let mint = PixelSpriteCatalog.mint
        let darkNoRim = mint.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .dark, adaptiveRim: false)
        let darkWithRim = mint.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .dark, adaptiveRim: true)
        let lightNoRim = mint.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .light, adaptiveRim: false)
        let darkHighContrast = mint.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .dark, increasedContrast: true, adaptiveRim: true)

        XCTAssertEqual(darkNoRim.count, 12 * 12 * 4)
        XCTAssertEqual(darkWithRim.count, 12 * 12 * 4)
        XCTAssertNotEqual(darkNoRim, lightNoRim)
        XCTAssertNotEqual(darkNoRim, darkWithRim)
        XCTAssertNotEqual(darkWithRim, darkHighContrast)
    }

    // MARK: - Session-First Assignment Helpers

    func testSessionSpriteIDRoundRobinAndNegativeWrapping() {
        let registry = PixelSpriteRegistry()
        XCTAssertEqual(PixelSpriteRegistry.sessionSpriteID(for: 0), .mint)
        XCTAssertEqual(PixelSpriteRegistry.sessionSpriteID(for: 1), .cobalt)
        XCTAssertEqual(PixelSpriteRegistry.sessionSpriteID(for: 7), .rose)
        XCTAssertEqual(PixelSpriteRegistry.sessionSpriteID(for: 8), .mint)
        XCTAssertEqual(PixelSpriteRegistry.sessionSpriteID(for: -1), .rose)
        XCTAssertEqual(registry.sessionSpriteID(for: 3), .amber)

        XCTAssertEqual(registry.resolveSessionSprite(id: nil, fallbackIndex: 2).id, .coral)
        XCTAssertEqual(registry.resolveSessionSprite(id: "missing-id", fallbackIndex: 4).id, .violet)
        XCTAssertEqual(registry.resolveSessionSprite(id: "cat", fallbackIndex: 0).id, .amber)
        XCTAssertEqual(registry.resolveSessionSprite(id: "gold", fallbackIndex: 0).id, .gold)
    }

    func testNextSessionSpriteIDPicksLeastUsedAndAvoidsAdjacentDuplicate() {
        let registry = PixelSpriteRegistry()
        XCTAssertEqual(PixelSpriteRegistry.nextSessionSpriteID(avoiding: []), .mint)
        XCTAssertEqual(PixelSpriteRegistry.nextSessionSpriteID(avoiding: [.mint]), .cobalt)
        // Legacy alias `.coder` counts toward `.mint`.
        XCTAssertEqual(registry.nextSessionSpriteID(avoiding: [.coder]), .cobalt)
        XCTAssertEqual(PixelSpriteRegistry.nextSessionSpriteID(avoiding: [.mint, .cobalt, .coral]), .amber)

        // All 8 used once with `.rose` last -> wraps to `.mint`.
        XCTAssertEqual(PixelSpriteRegistry.nextSessionSpriteID(avoiding: PixelSpriteID.builtInOrder), .mint)

        // All 8 used once with `.mint` last -> skips `.mint` to avoid duplicate adjacent row.
        let rotated: [PixelSpriteID] = [.cobalt, .coral, .amber, .violet, .cyan, .gold, .rose, .mint]
        XCTAssertEqual(PixelSpriteRegistry.nextSessionSpriteID(avoiding: rotated), .cobalt)

        // Convenience raw-string helper ignores nil/blank and resolves aliases.
        XCTAssertEqual(PixelSpriteRegistry.nextSessionSpriteID(avoidingRawIDs: [nil, "  ", "coder", "mechanic"]), .coral)
    }

    // MARK: - Legacy Smart Role Defaults Compatibility

    func testLegacyDefaultSpriteIDAssignment() {
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "prod-gpu-01"), .gold)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "ci-runner-3"), .gold)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "prodGPU1"), .gold)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "pg15-replica"), .violet)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "redis02"), .violet)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "claude-agent"), .coral)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "llm01.lan"), .coral)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "bastion-us"), .rose)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isJump: true, nameHint: "app-01"), .rose)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isLocal: true, nameHint: "This Mac"), .mint)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isPeerDirect: true, nameHint: "studio-mini"), .cyan)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "web-prod-01"), .cobalt)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "official-web"), .cobalt)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "mail-relay-01"), .rose)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isJump: true, nameHint: "prod-db-01"), .violet)
    }

    // MARK: - Extensible JSON Pack Loading & Security Validation

    func testJSONPackLoadingRoundTripCustomGridBoundsAndUnload() throws {
        let registry = PixelSpriteRegistry()
        let initialRevision = registry.revision

        // Standard 12×12 pack
        let json12 = makeValidCustomPackJSON(packID: "community.wizards", spriteID: "wizard", size: 12)
        let loaded = try registry.loadPack(fromJSON: Data(json12.utf8))
        XCTAssertEqual(loaded.packID, "community.wizards")
        XCTAssertEqual(registry.allSprites.count, 9)
        XCTAssertGreaterThan(registry.revision, initialRevision)
        XCTAssertEqual(registry.resolveSprite(id: "wizard").displayName.localized(languageCode: "zh-Hans"), "终端法师")

        // Bounded custom square grid (16×16) also accepted
        let json16 = makeValidCustomPackJSON(packID: "community.retro16", spriteID: "knight", size: 16)
        try registry.loadPack(fromJSON: Data(json16.utf8))
        XCTAssertEqual(registry.sprite(forRawID: "knight")?.gridSize, PixelSpriteGridSize(width: 16, height: 16))
        XCTAssertEqual(registry.allSprites.count, 10)

        // Built-in pack cannot be unloaded.
        XCTAssertFalse(registry.unloadPack(packID: PixelSpriteCatalog.builtInPackID))
        XCTAssertTrue(registry.unloadPack(packID: "community.wizards"))
        XCTAssertTrue(registry.unloadPack(packID: "community.retro16"))
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertNil(registry.sprite(forRawID: "wizard"))
        XCTAssertEqual(registry.resolveSprite(id: "missing-pack-id", isLocal: true).id, .mint)
    }

    func testJSONPackRejectsOversizedMalformedBadDimensionsAndStaticPoseAnimation() {
        let registry = PixelSpriteRegistry()
        let rev = registry.revision

        let oversized = Data(repeating: 0x20, count: PixelSpriteRegistry.maxPackByteSize + 1)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: oversized)) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .payloadTooLarge(bytes: oversized.count, maxBytes: PixelSpriteRegistry.maxPackByteSize))
        }

        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data("{not json".utf8))) { error in
            guard case .invalidJSON = error as? PixelSpriteValidationError else {
                return XCTFail("Expected invalidJSON, got \(error)")
            }
        }

        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(makeValidCustomPackJSON(schemaVersion: 99).utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .unsupportedSchemaVersion(99))
        }

        // Unsupported grid sizes (< 8, > 16, non-square)
        for (w, h) in [(6, 6), (24, 24), (12, 16)] {
            let badGrid = makeValidCustomPackJSON(gridWidth: w, gridHeight: h)
            XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(badGrid.utf8))) { error in
                XCTAssertEqual(error as? PixelSpriteValidationError, .unsupportedGridSize(spriteID: "wizard", width: w, height: h))
            }
        }

        // Wrong row width / frame height / unknown palette key / invalid accent
        let shortRow = makeValidCustomPackJSON(idleFirstRow: String(repeating: ".", count: 11))
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(shortRow.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidFrameWidth(spriteID: "wizard", pose: .idle, frameIndex: 0, rowIndex: 0, actual: 11, expected: 12))
        }

        let shortFrame = makeValidCustomPackJSON(idleRowCount: 11)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(shortFrame.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidFrameHeight(spriteID: "wizard", pose: .idle, frameIndex: 0, actual: 11, expected: 12))
        }

        let unknownKey = makeValidCustomPackJSON(idleFirstRow: "Z" + String(repeating: ".", count: 11))
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(unknownKey.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .unknownPaletteKey(spriteID: "wizard", pose: .idle, frameIndex: 0, rowIndex: 0, columnIndex: 0, key: "Z"))
        }

        let badHex = makeValidCustomPackJSON(accentHex: "#GGGGGG")
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(badHex.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidAccentHex(spriteID: "wizard", value: "#GGGGGG"))
        }

        // Static poses cannot have > 1 frame (.completed, .pausedQuota, .waiting)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(makeValidCustomPackJSON(completedFrameCount: 2).utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidFrameCount(spriteID: "wizard", pose: .completed, count: 2, allowed: 1...1))
        }
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(makeValidCustomPackJSON(pausedQuotaFrameCount: 2).utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidFrameCount(spriteID: "wizard", pose: .pausedQuota, count: 2, allowed: 1...1))
        }
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(makeValidCustomPackJSON(waitingFrameCount: 2).utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidFrameCount(spriteID: "wizard", pose: .waiting, count: 2, allowed: 1...1))
        }

        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.revision, rev)
    }

    func testBuiltInPackIDAndAliasOverrideProtection() {
        let registry = PixelSpriteRegistry()
        let rev = registry.revision

        // Direct canonical override & legacy alias override blocked by default.
        for blockedID in ["mint", "coder", "cat"] {
            let attempt = makeValidCustomPackJSON(spriteID: blockedID)
            XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(attempt.utf8))) { error in
                XCTAssertEqual(error as? PixelSpriteValidationError, .cannotOverrideBuiltInSprite(blockedID))
            }
        }

        // Spoofing builtInPackID MUST fail even with allowOverridingBuiltIn == true.
        for targetID in ["mint", "wizard"] {
            let spoofed = makeValidCustomPackJSON(packID: PixelSpriteCatalog.builtInPackID, spriteID: targetID)
            for allowOverride in [false, true] {
                XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(spoofed.utf8), allowOverridingBuiltIn: allowOverride)) { error in
                    XCTAssertEqual(error as? PixelSpriteValidationError, .cannotReplaceBuiltInPack(PixelSpriteCatalog.builtInPackID))
                }
            }
        }
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.sprite(for: .mint)?.displayName.en, "Sprout")
        XCTAssertEqual(registry.revision, rev)

        // Opt-in override via distinct packID succeeds and restores on unload.
        let overrideMint = makeValidCustomPackJSON(spriteID: "mint")
        XCTAssertNoThrow(try registry.loadPack(fromJSON: Data(overrideMint.utf8), allowOverridingBuiltIn: true))
        XCTAssertEqual(registry.sprite(for: .mint)?.displayName.en, "Terminal Wizard")
        XCTAssertTrue(registry.unloadPack(packID: "community.test"))
        XCTAssertEqual(registry.sprite(for: .mint)?.displayName.en, "Sprout")
    }

    // MARK: - WCAG Contrast & Codable

    func testAllStatusBadgesAndPickerAccentsMeetWCAGContrast() throws {
        let white = try XCTUnwrap(PixelRGBA(hex: "#FFFFFF"))
        let darkBg = PixelSpriteAppearance.dark.referenceBackdrop
        let lightBg = PixelSpriteAppearance.light.referenceBackdrop

        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let darkLut = sprite.resolvedPalette(for: .dark)
            let lightLut = sprite.resolvedPalette(for: .light)

            // .completed emerald ✓ pill
            let darkG = try XCTUnwrap(darkLut["G"])
            let lightG = try XCTUnwrap(lightLut["G"])
            XCTAssertGreaterThanOrEqual(darkG.contrastRatio(against: white), 3.3, "\(sprite.id) dark G vs white")
            XCTAssertGreaterThanOrEqual(darkG.contrastRatio(against: darkBg), 5.0, "\(sprite.id) dark G vs #1B1E22")
            XCTAssertGreaterThanOrEqual(lightG.contrastRatio(against: white), 5.0, "\(sprite.id) light G vs white")
            XCTAssertGreaterThanOrEqual(lightG.contrastRatio(against: lightBg), 4.3, "\(sprite.id) light G vs #EEF0F4")

            // .waiting amber ! pill
            let darkY = try XCTUnwrap(darkLut["Y"])
            let darkI = try XCTUnwrap(darkLut["I"])
            let lightY = try XCTUnwrap(lightLut["Y"])
            let lightI = try XCTUnwrap(lightLut["I"])
            XCTAssertGreaterThanOrEqual(darkY.contrastRatio(against: darkBg), 4.5, "\(sprite.id) dark Y vs #1B1E22")
            XCTAssertGreaterThanOrEqual(darkI.contrastRatio(against: darkY), 4.5, "\(sprite.id) dark ! vs pill")
            XCTAssertGreaterThanOrEqual(lightY.contrastRatio(against: lightBg), 4.3, "\(sprite.id) light Y vs #EEF0F4")
            XCTAssertGreaterThanOrEqual(lightI.contrastRatio(against: lightY), 4.5, "\(sprite.id) light ! vs pill")

            // .pausedQuota amber hourglass cap
            let darkQ = try XCTUnwrap(darkLut["Q"])
            let lightQ = try XCTUnwrap(lightLut["Q"])
            XCTAssertGreaterThanOrEqual(darkQ.contrastRatio(against: darkBg), 4.5, "\(sprite.id) dark Q vs #1B1E22")
            XCTAssertGreaterThanOrEqual(lightQ.contrastRatio(against: lightBg), 4.3, "\(sprite.id) light Q vs #EEF0F4")

            // Picker accent contrast on dark & scaled 0.70 light
            let accent = try XCTUnwrap(PixelRGBA(hex: sprite.accentHex))
            XCTAssertGreaterThanOrEqual(accent.contrastRatio(against: darkBg), 3.5, "\(sprite.id) dark accent")
            let scaledLight = PixelRGBA(r: UInt8((Double(accent.r) * 0.70).rounded()), g: UInt8((Double(accent.g) * 0.70).rounded()), b: UInt8((Double(accent.b) * 0.70).rounded()))
            XCTAssertGreaterThanOrEqual(scaledLight.contrastRatio(against: lightBg), 3.0, "\(sprite.id) light picker accent")
        }
    }

    func testBuiltInPackCodableRoundTripAndPoseLabels() throws {
        let data = try JSONEncoder().encode(PixelSpriteCatalog.builtInPack)
        let decoded = try JSONDecoder().decode(PixelSpritePack.self, from: data)
        XCTAssertEqual(decoded, PixelSpriteCatalog.builtInPack)
        XCTAssertNoThrow(try PixelSpriteRegistry.validate(pack: decoded))

        XCTAssertEqual(PixelSpritePose.pausedQuota.localizedStatusLabel(languageCode: "zh-Hans"), "等待额度重置")
        XCTAssertEqual(PixelSpritePose.pausedQuota.localizedStatusLabel(languageCode: "en"), "Paused waiting for quota")
    }

    func testServerDefinitionBackwardCompatibilityIgnoresLegacySpriteID() throws {
        let id = UUID()
        let legacyJSON = """
        {"id":"\(id.uuidString)","name":"prod-web-01","host":"10.0.0.12","port":22,"username":"deploy","spriteID":"cat"}
        """
        let decodedLegacy = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.id, id)
        XCTAssertEqual(decodedLegacy.name, "prod-web-01")
        XCTAssertEqual(decodedLegacy.host, "10.0.0.12")
        let reEncoded = try XCTUnwrap(String(data: JSONEncoder().encode(decodedLegacy), encoding: .utf8))
        XCTAssertFalse(reEncoded.contains("spriteID"), "Re-encoded ServerDefinition must omit retired spriteID key")
        XCTAssertEqual(PixelSpriteID.cat.canonicalBuiltInID(), .amber)
    }

    func testPixelRGBAHexParsingAndWCAGContrast() {
        XCTAssertEqual(PixelRGBA(hex: "#FFF"), PixelRGBA(r: 255, g: 255, b: 255, a: 255))
        XCTAssertEqual(PixelRGBA(hex: "#22C55E"), PixelRGBA(r: 0x22, g: 0xC5, b: 0x5E, a: 255))
        XCTAssertEqual(PixelRGBA(hex: "1B1E2280"), PixelRGBA(r: 0x1B, g: 0x1E, b: 0x22, a: 0x80))
        XCTAssertNil(PixelRGBA(hex: "#12"))
        XCTAssertNil(PixelRGBA(hex: "#ZZZZZZ"))
        XCTAssertEqual(PixelRGBA(hex: "#FFFFFF")!.contrastRatio(against: PixelRGBA(hex: "#000000")!), 21.0, accuracy: 0.01)
    }

    // MARK: - Helpers

    private func pixelDifferenceCount(_ a: PixelSpriteFrame, _ b: PixelSpriteFrame) -> Int {
        zip(a.rows, b.rows).reduce(0) { sum, pair in
            sum + zip(pair.0, pair.1).filter { $0 != $1 }.count
        }
    }

    private func makeValidCustomPackJSON(
        schemaVersion: Int = 1,
        packID: String = "community.test",
        spriteID: String = "wizard",
        size: Int = 12,
        gridWidth: Int? = nil,
        gridHeight: Int? = nil,
        accentHex: String = "#8B5CF6",
        idleFirstRow: String? = nil,
        idleRowCount: Int? = nil,
        pausedQuotaFrameCount: Int = 1,
        waitingFrameCount: Int = 1,
        completedFrameCount: Int = 1
    ) -> String {
        let w = gridWidth ?? size
        let h = gridHeight ?? size
        let blank = String(repeating: ".", count: size)
        let first = idleFirstRow ?? String(repeating: "k", count: size)
        let rowCount = idleRowCount ?? size
        let idleRows = rowCount == 0 ? [] : [first] + Array(repeating: blank, count: max(0, rowCount - 1))
        let bodyRows = Array(repeating: "k" + String(repeating: "p", count: max(0, size - 2)) + "k", count: size)
        func enc(_ rows: [String]) -> String {
            "[" + rows.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        }
        let body = enc(bodyRows)
        let pausedFrames = Array(repeating: body, count: pausedQuotaFrameCount).joined(separator: ",")
        let waitingFrames = Array(repeating: body, count: waitingFrameCount).joined(separator: ",")
        let completedFrames = Array(repeating: body, count: completedFrameCount).joined(separator: ",")
        return """
        {"schemaVersion":\(schemaVersion),"packID":"\(packID)","displayName":{"en":"Test Pack","zh-Hans":"测试包"},"author":"Tester","sprites":[{"id":"\(spriteID)","displayName":{"en":"Terminal Wizard","zh-Hans":"终端法师"},"roleSummary":"Custom role","gridSize":{"width":\(w),"height":\(h)},"accentHex":"\(accentHex)","palette":{"k":"#121722","p":"#8B5CF6","y":"#FDE047"},"poses":{"idle":[\(enc(idleRows))],"working":[\(body),\(body)],"pausedQuota":[\(pausedFrames)],"waiting":[\(waitingFrames)],"completed":[\(completedFrames)],"offline":[\(body)]}}]}
        """
    }
}
