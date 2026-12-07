import XCTest
@testable import SSHMonCore

final class PixelSpriteKitTests: XCTestCase {
    // MARK: - Built-in Catalog & Validation

    func testBuiltInCatalogContainsAll8ExpectedSpritesInOrder() {
        let registry = PixelSpriteRegistry()
        let ids = registry.allSprites.map(\.id)
        XCTAssertEqual(ids, [.coder, .mechanic, .courier, .smith, .archivist, .bot, .captain, .cat])
        XCTAssertEqual(ids.count, 8)
    }

    func testBuiltInPackPassesStrictValidation() throws {
        XCTAssertNoThrow(try PixelSpriteRegistry.validate(pack: PixelSpriteCatalog.builtInPack))
    }

    func testEveryBuiltInSpriteHasExpectedPoseCountsAndLivelyWorkingFrames() throws {
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let idle = try XCTUnwrap(sprite.poses[.idle], "Missing idle for \(sprite.id)")
            let working = try XCTUnwrap(sprite.poses[.working], "Missing working for \(sprite.id)")
            let waiting = try XCTUnwrap(sprite.poses[.waiting], "Missing waiting for \(sprite.id)")
            let completed = try XCTUnwrap(sprite.poses[.completed], "Missing completed for \(sprite.id)")
            let offline = try XCTUnwrap(sprite.poses[.offline], "Missing offline for \(sprite.id)")

            XCTAssertEqual(idle.count, 1, "\(sprite.id) idle must be 1 static frame")
            XCTAssertEqual(working.count, 4, "\(sprite.id) working must have 4 animation frames")
            XCTAssertTrue((1...2).contains(waiting.count), "\(sprite.id) waiting must have 1-2 frames")
            XCTAssertEqual(completed.count, 1, "\(sprite.id) completed must be 1 static frame")
            XCTAssertEqual(offline.count, 1, "\(sprite.id) offline must be 1 static frame")

            // All 4 working frames must be pairwise distinct and visually lively.
            XCTAssertEqual(Set(working).count, 4, "\(sprite.id) working frames must all be distinct")
            for idx in 0..<working.count {
                let next = working[(idx + 1) % working.count]
                let diff = pixelDifferenceCount(working[idx], next)
                XCTAssertGreaterThanOrEqual(
                    diff,
                    6,
                    "\(sprite.id) working[\(idx)] -> working[\((idx + 1) % working.count)] only changed \(diff) pixels"
                )
            }

            // Key poses must be distinctly shaped from idle.
            XCTAssertNotEqual(waiting[0], idle[0], "\(sprite.id) waiting must differ from idle")
            XCTAssertNotEqual(completed[0], idle[0], "\(sprite.id) completed must differ from idle")
            XCTAssertNotEqual(completed[0], waiting[0], "\(sprite.id) completed must differ from waiting")
            XCTAssertNotEqual(offline[0], idle[0], "\(sprite.id) offline must differ from idle")
        }
    }

    func testStaticPosesNeverAdvanceWithTick() {
        let ticks = [-7, -1, 0, 1, 2, 3, 4, 17, 1024]
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            for pose in [PixelSpritePose.idle, .waiting, .completed, .offline] {
                for tick in ticks {
                    XCTAssertEqual(
                        sprite.frameIndex(for: pose, tick: tick, reduceMotion: false),
                        0,
                        "\(sprite.id) \(pose) unexpectedly moved at tick \(tick)"
                    )
                }
            }
            // Negative ticks still wrap safely into 0..<4 for .working.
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
                XCTAssertEqual(
                    sprite.frameIndex(for: .working, tick: tick, reduceMotion: true),
                    expected,
                    "\(sprite.id) should hold static frame under Reduce Motion"
                )
            }
            let idleFrame = try XCTUnwrap(sprite.frame(for: .idle, tick: 0, reduceMotion: true))
            let reducedWorkFrame = try XCTUnwrap(sprite.frame(for: .working, tick: 0, reduceMotion: true))
            XCTAssertNotEqual(reducedWorkFrame, idleFrame, "\(sprite.id) Reduce Motion working frame must differ from idle")
        }
    }

    func testBuiltInSpritesUseRichMultiToneColorPalettes() {
        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let idleFrame = sprite.poses[.idle]![0]
            let usedKeys = Set(idleFrame.rows.joined().filter { $0 != "." && $0 != " " })
            let lut = sprite.resolvedPalette(for: .dark)
            let distinctColors = Set(usedKeys.compactMap { lut[$0] })
            XCTAssertGreaterThanOrEqual(
                distinctColors.count,
                9,
                "\(sprite.id) idle pose should have rich multi-tone shading (got \(distinctColors.count) colors)"
            )
        }
    }

    func testRasterizationByteSizeOverridesAndAdaptiveRim() {
        let coder = PixelSpriteCatalog.coder
        let darkNoRim = coder.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .dark, adaptiveRim: false)
        let darkWithRim = coder.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .dark, adaptiveRim: true)
        let lightNoRim = coder.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .light, adaptiveRim: false)
        let darkHighContrast = coder.rasterizeRGBA(pose: .idle, frameIndex: 0, appearance: .dark, increasedContrast: true, adaptiveRim: true)

        XCTAssertEqual(darkNoRim.count, 16 * 16 * 4)
        XCTAssertEqual(darkWithRim.count, 16 * 16 * 4)
        XCTAssertNotEqual(darkNoRim, lightNoRim, "Dark and light palette overrides should produce distinct buffers")
        XCTAssertNotEqual(darkNoRim, darkWithRim, "Adaptive rim should add translucent edge pixels on dark outlines")
        XCTAssertNotEqual(darkWithRim, darkHighContrast, "Increased contrast should alter rasterized output")
    }

    // MARK: - Smart Role Defaults

    func testSmartDefaultSpriteAssignment() {
        // Smith: gpu / build / ci
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "prod-gpu-01"), .smith)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "gpu02.internal"), .smith)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "macos-build-box"), .smith)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "ci-runner-3"), .smith)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "prodGPU1"), .smith)

        // Archivist: db / pg / mysql / redis / s3
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "main-db-01"), .archivist)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "pg15-replica"), .archivist)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "mysql-eu"), .archivist)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "redis02"), .archivist)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "s3-archive"), .archivist)

        // Bot: bot / ai / agent / llm
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "slack-bot"), .bot)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "ai-worker-1"), .bot)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "claude-agent"), .bot)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "llm01.lan"), .bot)

        // Captain: gw / jump / bastion / edge / isJump
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "gw-hk-01"), .captain)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "corp-jump"), .captain)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "bastion-us"), .captain)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "edge-tokyo"), .captain)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isJump: true, nameHint: "app-01"), .captain)

        // Role fallbacks
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isLocal: true, nameHint: "This Mac"), .coder)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isPeerDirect: true, nameHint: "studio-mini"), .courier)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "web-prod-01"), .mechanic)

        // False-positive substring guards for short keywords
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "official-web"), .mechanic)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "mail-relay-01"), .captain) // 'relay', not 'ai'
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "mail-server"), .mechanic)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "main-app"), .mechanic)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "debug-box"), .mechanic)
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(nameHint: "upgrade-host"), .mechanic)

        // Explicit database keyword still wins over jump route
        XCTAssertEqual(PixelSpriteRegistry.defaultSpriteID(isJump: true, nameHint: "prod-db-01"), .archivist)
    }

    // MARK: - Extensible JSON Pack Loading & Validation

    func testJSONPackLoadingRoundTripAndUnload() throws {
        let registry = PixelSpriteRegistry()
        let initialRevision = registry.revision

        let json = makeValidCustomPackJSON(packID: "community.wizards", spriteID: "wizard")
        let loaded = try registry.loadPack(fromJSON: Data(json.utf8))

        XCTAssertEqual(loaded.packID, "community.wizards")
        XCTAssertEqual(registry.allSprites.count, 9)
        XCTAssertGreaterThan(registry.revision, initialRevision)

        let resolved = registry.resolveSprite(id: "wizard")
        XCTAssertEqual(resolved.id, PixelSpriteID("wizard"))
        XCTAssertEqual(resolved.displayName.localized(languageCode: "en"), "Terminal Wizard")
        XCTAssertEqual(resolved.displayName.localized(languageCode: "zh-Hans"), "终端法师")
        XCTAssertEqual(resolved.roleSummary.localized(languageCode: "en"), "Custom role")

        // Built-in pack cannot be unloaded.
        XCTAssertFalse(registry.unloadPack(packID: PixelSpriteCatalog.builtInPackID))

        // Custom pack unloads cleanly and bumps revision.
        let beforeUnloadRev = registry.revision
        XCTAssertTrue(registry.unloadPack(packID: "community.wizards"))
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertNil(registry.sprite(forRawID: "wizard"))
        XCTAssertGreaterThan(registry.revision, beforeUnloadRev)

        // Unknown sprite IDs fall back gracefully to smart role default.
        XCTAssertEqual(registry.resolveSprite(id: "missing-pack-id", isLocal: true).id, .coder)
        XCTAssertEqual(registry.resolveSprite(id: "missing-pack-id", nameHint: "redis-01").id, .archivist)
    }

    func testJSONPackRejectsOversizedPayload() {
        let registry = PixelSpriteRegistry()
        let rev = registry.revision
        let oversized = Data(repeating: 0x20, count: PixelSpriteRegistry.maxPackByteSize + 1)

        XCTAssertThrowsError(try registry.loadPack(fromJSON: oversized)) { error in
            XCTAssertEqual(
                error as? PixelSpriteValidationError,
                .payloadTooLarge(bytes: oversized.count, maxBytes: PixelSpriteRegistry.maxPackByteSize)
            )
        }
        XCTAssertEqual(registry.revision, rev)
    }

    func testJSONPackRejectsMalformedJSONAndWrongSchema() {
        let registry = PixelSpriteRegistry()
        let rev = registry.revision

        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data("{not json".utf8))) { error in
            guard case .invalidJSON = error as? PixelSpriteValidationError else {
                return XCTFail("Expected invalidJSON, got \(error)")
            }
        }

        let badSchema = makeValidCustomPackJSON(schemaVersion: 99)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(badSchema.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .unsupportedSchemaVersion(99))
        }
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.revision, rev)
    }

    func testJSONPackRejectsWrongDimensionsUnknownPaletteKeyAndAnimatedCompleted() {
        let registry = PixelSpriteRegistry()
        let rev = registry.revision

        // Wrong grid size
        let badGrid = makeValidCustomPackJSON(gridWidth: 12, gridHeight: 12)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(badGrid.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .unsupportedGridSize(spriteID: "wizard", width: 12, height: 12))
        }

        // Wrong row width (15 chars)
        let shortRow = makeValidCustomPackJSON(idleFirstRow: String(repeating: ".", count: 15))
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(shortRow.utf8))) { error in
            XCTAssertEqual(
                error as? PixelSpriteValidationError,
                .invalidFrameWidth(spriteID: "wizard", pose: .idle, frameIndex: 0, rowIndex: 0, actual: 15, expected: 16)
            )
        }

        // Wrong frame height (15 rows)
        let shortFrame = makeValidCustomPackJSON(idleRowCount: 15)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(shortFrame.utf8))) { error in
            XCTAssertEqual(
                error as? PixelSpriteValidationError,
                .invalidFrameHeight(spriteID: "wizard", pose: .idle, frameIndex: 0, actual: 15, expected: 16)
            )
        }

        // Unknown palette key 'Z'
        let unknownKey = makeValidCustomPackJSON(idleFirstRow: "Z" + String(repeating: ".", count: 15))
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(unknownKey.utf8))) { error in
            XCTAssertEqual(
                error as? PixelSpriteValidationError,
                .unknownPaletteKey(spriteID: "wizard", pose: .idle, frameIndex: 0, rowIndex: 0, columnIndex: 0, key: "Z")
            )
        }

        // Invalid hex color
        let badHex = makeValidCustomPackJSON(accentHex: "#GGGGGG")
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(badHex.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .invalidAccentHex(spriteID: "wizard", value: "#GGGGGG"))
        }

        // Animated completed pose (2 frames) rejected to guarantee completed stays static
        let multiCompleted = makeValidCustomPackJSON(completedFrameCount: 2)
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(multiCompleted.utf8))) { error in
            XCTAssertEqual(
                error as? PixelSpriteValidationError,
                .invalidFrameCount(spriteID: "wizard", pose: .completed, count: 2, allowed: 1...1)
            )
        }

        // Overriding built-in blocked unless explicitly allowed
        let overrideAttempt = makeValidCustomPackJSON(spriteID: "coder")
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(overrideAttempt.utf8))) { error in
            XCTAssertEqual(error as? PixelSpriteValidationError, .cannotOverrideBuiltInSprite("coder"))
        }
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.revision, rev)

        // Spoofing the built-in packID must NEVER bypass override checks or wipe built-in sprites.
        let spoofedBuiltInPack = makeValidCustomPackJSON(
            packID: PixelSpriteCatalog.builtInPackID,
            spriteID: "coder"
        )
        for allowOverride in [false, true] {
            XCTAssertThrowsError(
                try registry.loadPack(fromJSON: Data(spoofedBuiltInPack.utf8), allowOverridingBuiltIn: allowOverride)
            ) { error in
                XCTAssertEqual(
                    error as? PixelSpriteValidationError,
                    .cannotReplaceBuiltInPack(PixelSpriteCatalog.builtInPackID)
                )
            }
            XCTAssertEqual(registry.allSprites.count, 8)
            XCTAssertEqual(registry.sprite(for: .coder)?.displayName.en, "Studio Coder")
            XCTAssertEqual(registry.revision, rev)
        }

        // Spoofing built-in packID with a fresh sprite ID must also be rejected (cannot wipe built-in catalog).
        let wipeBuiltInAttempt = makeValidCustomPackJSON(
            packID: PixelSpriteCatalog.builtInPackID,
            spriteID: "wizard"
        )
        XCTAssertThrowsError(try registry.loadPack(fromJSON: Data(wipeBuiltInAttempt.utf8))) { error in
            XCTAssertEqual(
                error as? PixelSpriteValidationError,
                .cannotReplaceBuiltInPack(PixelSpriteCatalog.builtInPackID)
            )
        }
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.revision, rev)

        // Opt-in built-in override via a distinct packID works cleanly, keeps order/count,
        // and unloading restores the original built-in sprite.
        XCTAssertNoThrow(try registry.loadPack(fromJSON: Data(overrideAttempt.utf8), allowOverridingBuiltIn: true))
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.sprite(for: .coder)?.displayName.en, "Terminal Wizard")
        XCTAssertTrue(registry.unloadPack(packID: "community.test"))
        XCTAssertEqual(registry.allSprites.count, 8)
        XCTAssertEqual(registry.sprite(for: .coder)?.displayName.en, "Studio Coder")
    }

    func testCompletedBadgeAndPickerAccentContrastThresholds() throws {
        let white = try XCTUnwrap(PixelRGBA(hex: "#FFFFFF"))
        let darkBg = PixelSpriteAppearance.dark.referenceBackdrop
        let lightBg = PixelSpriteAppearance.light.referenceBackdrop

        for sprite in PixelSpriteCatalog.builtInPack.sprites {
            let darkG = try XCTUnwrap(sprite.resolvedPalette(for: .dark)["G"])
            let lightG = try XCTUnwrap(sprite.resolvedPalette(for: .light)["G"])
            XCTAssertGreaterThanOrEqual(darkG.contrastRatio(against: white), 3.0, "\(sprite.id) dark G vs white check")
            XCTAssertGreaterThanOrEqual(darkG.contrastRatio(against: darkBg), 3.0, "\(sprite.id) dark G vs #1B1E22")
            XCTAssertGreaterThanOrEqual(lightG.contrastRatio(against: white), 4.5, "\(sprite.id) light G vs white check")

            // Verify picker light-mode 0.70 accent scale meets >= 3:1 UI contrast on #EEF0F4.
            let accent = try XCTUnwrap(PixelRGBA(hex: sprite.accentHex))
            let scaledLightAccent = PixelRGBA(
                r: UInt8((Double(accent.r) * 0.70).rounded()),
                g: UInt8((Double(accent.g) * 0.70).rounded()),
                b: UInt8((Double(accent.b) * 0.70).rounded())
            )
            XCTAssertGreaterThanOrEqual(
                scaledLightAccent.contrastRatio(against: lightBg),
                3.0,
                "\(sprite.id) light picker accent contrast below 3:1 on #EEF0F4"
            )
        }
    }

    func testBuiltInPackCodableRoundTrip() throws {
        let data = try JSONEncoder().encode(PixelSpriteCatalog.builtInPack)
        let decoded = try JSONDecoder().decode(PixelSpritePack.self, from: data)
        XCTAssertEqual(decoded, PixelSpriteCatalog.builtInPack)
        XCTAssertNoThrow(try PixelSpriteRegistry.validate(pack: decoded))
    }

    // MARK: - ServerDefinition Backward Compatibility

    func testServerDefinitionSpriteIDBackwardCompatibilityAndHashing() throws {
        let id = UUID()
        // Legacy persisted payload without spriteID field at all.
        let legacyJSON = """
        {
            "id": "\(id.uuidString)",
            "name": "prod-web-01",
            "host": "10.0.0.12",
            "port": 22,
            "username": "deploy"
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ServerDefinition.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.spriteID)
        XCTAssertEqual(decodedLegacy.effectiveSpriteID(), .mechanic)

        // Blank/whitespace spriteID normalizes to nil.
        let blankJSON = """
        {
            "id": "\(id.uuidString)",
            "name": "pg-main",
            "host": "10.0.0.20",
            "spriteID": "   "
        }
        """
        let decodedBlank = try JSONDecoder().decode(ServerDefinition.self, from: Data(blankJSON.utf8))
        XCTAssertNil(decodedBlank.spriteID)
        XCTAssertEqual(decodedBlank.effectiveSpriteID(), .archivist)

        // Explicit spriteID persists cleanly and never affects authentication target identity.
        var withSprite = decodedLegacy
        withSprite.spriteID = "cat"
        let roundTripped = try JSONDecoder().decode(ServerDefinition.self, from: try JSONEncoder().encode(withSprite))
        XCTAssertEqual(roundTripped.spriteID, "cat")
        XCTAssertEqual(roundTripped.effectiveSpriteID(), .cat)
        XCTAssertTrue(decodedLegacy.hasSameAuthenticationTarget(as: roundTripped))
        XCTAssertNotEqual(decodedLegacy, roundTripped)

        // Hashable conformance works in Sets / Dictionaries.
        let set: Set<ServerDefinition> = [decodedLegacy, roundTripped]
        XCTAssertEqual(set.count, 2)
    }

    func testPixelRGBAHexParsingAndWCAGContrast() {
        XCTAssertEqual(PixelRGBA(hex: "#FFF"), PixelRGBA(r: 255, g: 255, b: 255, a: 255))
        XCTAssertEqual(PixelRGBA(hex: "#2EC486"), PixelRGBA(r: 0x2E, g: 0xC4, b: 0x86, a: 255))
        XCTAssertEqual(PixelRGBA(hex: "1B1E2280"), PixelRGBA(r: 0x1B, g: 0x1E, b: 0x22, a: 0x80))
        XCTAssertNil(PixelRGBA(hex: "#12"))
        XCTAssertNil(PixelRGBA(hex: "#ZZZZZZ"))

        let white = PixelRGBA(hex: "#FFFFFF")!
        let black = PixelRGBA(hex: "#000000")!
        XCTAssertEqual(white.contrastRatio(against: black), 21.0, accuracy: 0.01)
    }

    // MARK: - Helpers

    private func pixelDifferenceCount(_ a: PixelSpriteFrame, _ b: PixelSpriteFrame) -> Int {
        var diff = 0
        for (rowA, rowB) in zip(a.rows, b.rows) {
            for (chA, chB) in zip(rowA, rowB) where chA != chB {
                diff += 1
            }
        }
        return diff
    }

    private func makeValidCustomPackJSON(
        schemaVersion: Int = 1,
        packID: String = "community.test",
        spriteID: String = "wizard",
        gridWidth: Int = 16,
        gridHeight: Int = 16,
        accentHex: String = "#8B5CF6",
        idleFirstRow: String = "......kkkk......",
        idleRowCount: Int = 16,
        completedFrameCount: Int = 1
    ) -> String {
        let blank = String(repeating: ".", count: 16)
        var idleRows = [idleFirstRow] + Array(repeating: blank, count: max(0, idleRowCount - 1))
        if idleRowCount == 0 { idleRows = [] }
        let bodyFrame = [
            "......kkkk......",
            ".....kppppk.....",
            "....kppppppk....",
            "...kkkkkkkkkk...",
            "....kssssssk....",
            "....kskssks.....".padding(toLength: 16, withPad: ".", startingAt: 0),
            "....kssssssk....",
            "...kppppppppk...",
            "...kppyyyyppk...",
            "...kppppppppk...",
            "....kppppppk....",
            "....kppppppk....",
            "....kppkkppk....",
            "....kppkkppk....",
            "....kkkk.kkk....",
            "................"
        ]
        func encodeFrame(_ rows: [String]) -> String {
            "[" + rows.map { "\"\($0)\"" }.joined(separator: ",") + "]"
        }
        let completedFrames = Array(repeating: encodeFrame(bodyFrame), count: completedFrameCount).joined(separator: ",")
        return """
        {
          "schemaVersion": \(schemaVersion),
          "packID": "\(packID)",
          "displayName": {"en": "Test Pack", "zh-Hans": "测试包"},
          "author": "Tester",
          "sprites": [
            {
              "id": "\(spriteID)",
              "displayName": {"en": "Terminal Wizard", "zh-Hans": "终端法师"},
              "roleSummary": "Custom role",
              "gridSize": {"width": \(gridWidth), "height": \(gridHeight)},
              "accentHex": "\(accentHex)",
              "palette": {
                "k": "#171C28",
                "p": "#8B5CF6",
                "s": "#FFD6B8",
                "y": "#FBBF24"
              },
              "poses": {
                "idle": [\(encodeFrame(idleRows))],
                "working": [\(encodeFrame(bodyFrame)), \(encodeFrame(bodyFrame))],
                "waiting": [\(encodeFrame(bodyFrame))],
                "completed": [\(completedFrames)],
                "offline": [\(encodeFrame(bodyFrame))]
              }
            }
          ]
        }
        """
    }
}
