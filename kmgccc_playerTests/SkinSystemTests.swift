import MelismaKit
import MelismaModel
import Foundation
import SwiftUI
import XCTest
@testable import kmgccc_player
@testable import MuciColor
@testable import MuciInterface
@testable import MuciLyrics
@testable import MuciModels
@testable import MuciPlayer
@testable import MuciSkins

final class SkinSystemTests: XCTestCase {
    @MainActor
    func testZIPInstallCopyReplaceReloadRestartAndRemoval() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let root = sandbox.appendingPathComponent("installed")
        let catalog = SkinCatalog(skins: [])
        NativeSkinComponents.register(in: catalog.components)
        let store = SkinPackageStore(catalog: catalog, root: root)
        let manifest = try manifestJSON(id: "test.reading", name: "Reading")
        let archive = try zip(manifest: manifest, in: sandbox)
        let installedID = try await store.importPackage(archive)
        XCTAssertEqual(installedID, "test.reading")
        let installed = try XCTUnwrap(catalog.registeredSkin(for: installedID) as? PackagedSkin)
        guard case .installed(let directory) = installed.origin else { return XCTFail("Missing installation") }
        try FileManager.default.removeItem(at: archive)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("asset.txt"), encoding: .utf8), "resource")
        let copyArchive = try zip(manifest: manifest, in: sandbox)
        let copyID = try await store.importPackage(copyArchive, disposition: .copy)
        XCTAssertNotEqual(copyID, installedID)
        XCTAssertNotNil(catalog.registeredSkin(for: installedID))

        let upgraded = try zip(manifest: manifestJSON(id: installedID, name: "Updated"), in: sandbox)
        let replacedID = try await store.importPackage(upgraded, disposition: .replace)
        XCTAssertEqual(replacedID, installedID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        let replaced = try XCTUnwrap(catalog.registeredSkin(for: installedID) as? PackagedSkin)
        guard case .installed(let currentDirectory) = replaced.origin else { return XCTFail("Missing replacement") }
        let revision = catalog.revision(for: installedID)
        try Data("{broken".utf8).write(to: currentDirectory.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try store.reloadPackage(installedID))
        XCTAssertEqual(catalog.revision(for: installedID), revision)
        XCTAssertEqual(catalog.registeredSkin(for: installedID)?.name, "Updated")
        try manifestJSON(id: installedID, name: "Reloaded").write(to: currentDirectory.appendingPathComponent("manifest.json"))
        try store.reloadPackage(installedID)
        XCTAssertGreaterThan(catalog.revision(for: installedID), revision)
        XCTAssertEqual(catalog.registeredSkin(for: installedID)?.name, "Reloaded")

        let exported = sandbox.appendingPathComponent("export.zip")
        try await store.exportPackage(try XCTUnwrap(catalog.registeredSkin(for: installedID)), to: exported)
        let exportedManifest = try await store.inspect(exported)
        XCTAssertEqual(exportedManifest.descriptor.name, "Reloaded")
        let restarted = SkinCatalog(skins: [])
        NativeSkinComponents.register(in: restarted.components)
        SkinPackageStore(catalog: restarted, root: root).loadInstalled()
        XCTAssertEqual(restarted.registeredSkin(for: installedID)?.name, "Reloaded")
        XCTAssertNotNil(restarted.registeredSkin(for: copyID))
        try store.removePackage(installedID)
        XCTAssertNil(catalog.registeredSkin(for: installedID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: currentDirectory.path))
    }

    @MainActor
    func testInvalidReplacementPreservesInstalledDefinitionAndResources() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let catalog = SkinCatalog(skins: [])
        NativeSkinComponents.register(in: catalog.components)
        let store = SkinPackageStore(catalog: catalog, root: sandbox.appendingPathComponent("installed"))
        let archive = try zip(manifest: manifestJSON(id: "test.replacement", name: "Original"), in: sandbox)
        let id = try await store.importPackage(archive)
        let original = try XCTUnwrap(catalog.registeredSkin(for: id) as? PackagedSkin)
        let revision = catalog.revision(for: id)
        let invalid = try zip(manifest: Data("{\"descriptor\":{\"id\":\"test.replacement\",\"name\":\"Invalid\"}}".utf8), in: sandbox)
        do {
            _ = try await store.importPackage(invalid, disposition: .replace)
            XCTFail("Blank scenes must not replace a usable installation")
        } catch {}
        XCTAssertEqual(catalog.revision(for: id), revision)
        XCTAssertEqual(catalog.registeredSkin(for: id)?.name, "Original")
        if case .installed(let directory) = original.origin {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("asset.txt").path))
        }
    }

    @MainActor
    func testBundledCollisionAlwaysCopiesAndBundledRemovalIsRejected() async throws {
        let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        let catalog = SkinCatalog(skins: [])
        NativeSkinComponents.register(in: catalog.components)
        catalog.registerBundled(ClassicLEDSkin())
        let store = SkinPackageStore(catalog: catalog, root: sandbox.appendingPathComponent("installed"))
        let archive = try zip(manifest: manifestJSON(id: ClassicLEDSkin.id, name: "Copy"), in: sandbox)
        let id = try await store.importPackage(archive, disposition: .replace)
        XCTAssertNotEqual(id, ClassicLEDSkin.id)
        XCTAssertThrowsError(try store.removePackage(ClassicLEDSkin.id))
        XCTAssertNotNil(catalog.registeredSkin(for: ClassicLEDSkin.id))
    }

    @MainActor
    func testAuthorParameterUpgradeAndMalformedRange() throws {
        let range = SkinParameterDefinition(id: "amount", title: "Amount", defaultValue: .number(0.5), control: .range(min: 0, max: 1, step: 0.1))
        XCTAssertEqual(range.resolvedValue(.number(10)), .number(1))
        XCTAssertEqual(range.resolvedValue(.text("old type")), .number(0.5))
        let choice = SkinParameterDefinition(id: "style", title: "Style", defaultValue: .text("new"), control: .choice([.init(id: "new", title: "New")]))
        XCTAssertEqual(choice.resolvedValue(.text("removed")), .text("new"))
        let invalid = SkinParameterDefinition(id: "invalid", title: "Invalid", defaultValue: .number(0), control: .range(min: 2, max: 1, step: 0))
        XCTAssertThrowsError(try invalid.validateDefinition())
    }

    @MainActor
    func testPartialDescriptorOverridesAndAdaptiveLyricsCount() throws {
        let data = Data("""
        {"formatVersion":2,"hostAPIVersion":2,"descriptor":{"id":"test.adaptive","name":"Adaptive","audio":{"fullscreen":"off"},"presentation":{"lyricsBackdrop":"mesh"}},
         "scene":{"root":{"id":"root","type":"switch","cases":[
          {"id":"wide","type":"lyrics","when":"=viewport.width >= 720"}],
          "default":{"id":"compact","type":"lyrics"}}}}
        """.utf8)
        let manifest = try JSONDecoder().decode(SkinPackageManifest.self, from: data)
        try manifest.validateDefinition()
        let program = try SkinSceneCompiler.compile(XCTUnwrap(manifest.sceneV2))
        XCTAssertEqual(program.nodeCount, 3)
        XCTAssertEqual(manifest.descriptor.presentation.lyricsBackdrop, .mesh)
        XCTAssertTrue(manifest.descriptor.audio.supportsMiniPlayerVisualization)
        let roundTrip = try JSONDecoder().decode(SkinPackageManifest.self, from: JSONEncoder().encode(manifest))
        XCTAssertEqual(roundTrip.hostAPIVersion, 2)
    }

    @MainActor
    func testV2ExpressionsSeparateStaticAndFrameDependencies() throws {
        let environment = SkinCompileEnvironment()
        let constant = try SkinExpressionCompiler.compile(.text("=2 + 3 * 4"), expected: .number, environment: environment)
        XCTAssertEqual(constant.tier, .constant)
        XCTAssertEqual(constant.constantValue, .number(14))
        let stable = try SkinExpressionCompiler.compile(.text("=track.title"), expected: .text, environment: environment)
        XCTAssertEqual(stable.tier, .change)
        XCTAssertEqual(stable.domains, [.track])
        let frame = try SkinExpressionCompiler.compile(.text("=clock.progress + audio.bass"), expected: .number, environment: environment)
        XCTAssertEqual(frame.tier, .frame)
        XCTAssertEqual(frame.domains, [.clock, .audio])
        XCTAssertThrowsError(try SkinExpressionCompiler.compile(.text("=track.titel"), expected: .text, environment: environment))
    }

    @MainActor
    func testV2TemplateAndCompilerErrorsHaveSourcePaths() throws {
        func document(_ json: String) throws -> SkinSceneV2Document { try JSONDecoder().decode(SkinSceneV2Document.self, from: Data(json.utf8)) }
        let valid = try document("""
        {"components":{"label":{"type":"text","text":"=props.title"}},"root":{"type":"use","name":"label","props":{"title":"=track.title"}}}
        """)
        let program = try SkinSceneCompiler.compile(valid)
        XCTAssertTrue(program.domains.contains(.track))
        let invalid = try document("""
        {"root":{"type":"text","text":"=track.titel"}}
        """)
        XCTAssertThrowsError(try SkinSceneCompiler.compile(invalid, file: "reading.json")) { error in
            XCTAssertTrue(error.localizedDescription.contains("reading.json $.scene.root.text"))
        }
        XCTAssertThrowsError(try SkinSceneCompiler.compile(valid, requires: ["unknown@1"]))
        let cyclic = try document("""
        {"components":{"a":{"type":"use","name":"a"}},"root":{"type":"use","name":"a"}}
        """)
        XCTAssertThrowsError(try SkinSceneCompiler.compile(cyclic))
    }

    @MainActor
    func testV2NativeLyricsCannotRepeatOrAppearTwice() throws {
        for root in [
            #"{"type":"layer","children":[{"type":"lyrics"},{"type":"lyrics"}]}"#,
            #"{"type":"repeat","items":[1,2],"template":{"type":"lyrics"}}"#
        ] {
            let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8))
            XCTAssertThrowsError(try SkinSceneCompiler.compile(document))
        }
    }

    @MainActor
    func testV2LyricClockAndSeekOffsetHaveDifferentSemantics() throws {
        let data = SkinSceneData()
        data.clock.lyricsOffset = 0.15
        data.clock.update(position: 10, isPlaying: true, duration: 100, now: 20)
        data.clock.updateLyrics(position: 9.85, isPlaying: false, now: 20)
        XCTAssertEqual(data.clock.position(at: 21), 11, accuracy: 0.0001)
        XCTAssertEqual(data.clock.lyricsTime(at: 21), 9.85, accuracy: 0.0001)
        let doc = LyricsDocument(groups: [.init(main: .init(range: .init(4, 6), text: "原始起点"))])
        let expression = try SkinExpressionCompiler.compile(
            source: "lyricTime(0)", expected: .number, environment: SkinCompileEnvironment()
        )
        for offset in [0.4, -0.2] {
            var config = LyricsConfiguration()
            config.behavior.timing = .init(trackOffset: 0.15, seekOffset: offset)
            let input = SkinLyricsCueInput(ttml: "fixture", configuration: config, mediaDuration: nil)
            let cues = LyricsCueSheet(document: doc, configuration: config)
            data.lyricsTimeline.load(cues, document: doc, input: input)
            data.set(.lyrics, ["lyrics.lines": .list(data.lyricsTimeline.lines)])
            let target = expression.evaluate(SkinEvaluationContext(data: data)).number()
            XCTAssertEqual(target, 4 + offset, accuracy: 0.0001)
            XCTAssertEqual(data.lyricsTimeline.seekTime(index: 0), target)
        }
    }

    @MainActor
    func testV2ConstantSeekActionsRequestLyricsWithoutMountingARenderer() throws {
        for json in [
            #"{"root":{"type":"layer","on":{"tap":{"do":"seekToLyric","value":1}}}}"#,
            #"{"root":{"type":"layer"},"events":{"playbackStart":{"do":"seekToLyric","value":1}}}"#
        ] {
            let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data(json.utf8))
            let program = try SkinSceneCompiler.compile(document)
            XCTAssertTrue(program.domains.contains(.lyricsTimeline))
            XCTAssertTrue(program.domains.contains(.lyrics))
        }
    }

    @MainActor
    func testV2ContractFactoriesAndResourceBoundaries() throws {
        let catalog = SkinComponentCatalog()
        NativeSkinComponents.register(in: catalog)
        XCTAssertTrue(SkinComponentContract.ids.allSatisfy { catalog.contains($0) })
        let root = URL(fileURLWithPath: "/tmp/skin-package-tests")
        XCTAssertThrowsError(try SkinResourceResolver.resolve("../secret", root: root))
        XCTAssertThrowsError(try SkinResourceResolver.resolve("/absolute", root: root))
        XCTAssertEqual(try SkinResourceResolver.resolve("images/cover.png", root: root).lastPathComponent, "cover.png")
        let parameter = SkinParameterDefinition(id: "color", title: "Color", defaultValue: .text("#123456"), control: .color)
        try parameter.validateDefinition()
        XCTAssertEqual(parameter.resolvedValue(.text("invalid")), .text("#123456"))
        for name in SkinBuiltinSceneTemplates.names {
            _ = try SkinSceneCompiler.compile(XCTUnwrap(SkinBuiltinSceneTemplates.document(name)))
        }
    }

    @MainActor
    func testV2CompilerBudgetsSuggestionsAndAuthorInputs() throws {
        func compile(_ root: String) throws -> SkinSceneProgram {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8)))
        }
        // A dynamic repeat counts as 1024 cells unless the author bounds it.
        let pair = #"{"type":"row","children":[{"type":"text","text":"=item.text"},{"type":"text","text":"=index"}]}"#
        XCTAssertThrowsError(try compile(#"{"type":"repeat","items":"=lyrics.lines","template":\#(pair)}"#))
        XCTAssertNoThrow(try compile(#"{"type":"repeat","items":"=lyrics.lines","limit":300,"template":\#(pair)}"#))
        XCTAssertThrowsError(try compile(#"{"type":"repeat","items":"=lyrics.lines","limit":"=1","template":\#(pair)}"#))

        XCTAssertThrowsError(try compile(#"{"type":"text","txet":"a"}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("是否指 text"))
        }
        XCTAssertThrowsError(try compile(#"{"type":"component","component":"artwork.clasicFrame"}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("artwork.classicFrame"))
        }
        XCTAssertThrowsError(try compile(#"{"type":"lyrics","props":{"fontSise":30}}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("fontSize"))
        }
        XCTAssertNoThrow(try compile(##"{"type":"lyrics","props":{"fontSize":30,"textColor":"#FFFFFF"}}"##))
        XCTAssertThrowsError(try compile(#"{"type":"shader","path":"a.metal","function":"=track.title"}"#))
        XCTAssertNoThrow(try compile(#"{"type":"component","component":"builtin.coverLed.artwork"}"#))
        XCTAssertThrowsError(try compile(#"{"type":"component","component":"builtin.unknown.artwork"}"#))
    }

    @MainActor
    func testV2NodesPauseWithPlaybackOnlyForPlaybackDrivenInputs() throws {
        func node(_ root: String) throws -> SkinCompiledSceneNode {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8))).root
        }
        let disc = try node(#"{"type":"shape","rotation":"=clock.position * 18"}"#)
        XCTAssertEqual(disc.tier, .frame)
        XCTAssertTrue(disc.pausesWithPlayback)
        XCTAssertFalse(disc.tracksPointer)
        XCTAssertFalse(try node(#"{"type":"shape","rotation":"=spin(10)"}"#).pausesWithPlayback)
        XCTAssertFalse(try node(#"{"type":"shader","path":"a.metal"}"#).pausesWithPlayback)
        XCTAssertTrue(try node(#"{"type":"spectrum"}"#).pausesWithPlayback)
        XCTAssertTrue(try node(#"{"type":"shape","scale":1,"variants":[{"when":"=self.hovered","scale":1.1}]}"#).tracksPointer)
        XCTAssertTrue(try node(#"{"type":"text","text":"a"}"#).domains.contains(.theme))
    }

    @MainActor
    func testV2HiddenNodesAndUnsetStyleStayOffTheFrame() throws {
        func node(_ root: String) throws -> SkinCompiledSceneNode {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8))).root
        }
        // `visible` alone decides the draw, so a hidden node evaluates nothing else.
        XCTAssertTrue(try node(#"{"type":"shape","visible":"=clock.position > 1","opacity":"=clock.progress"}"#).hidesWithoutTransition)
        // A transition keeps the node mounted, and a variant may show it again.
        XCTAssertFalse(try node(#"{"type":"shape","visible":false,"transition":"fade"}"#).hidesWithoutTransition)
        XCTAssertFalse(try node(#"{"type":"shape","visible":false,"variants":[{"when":"=self.hovered","visible":true}]}"#).hidesWithoutTransition)
        XCTAssertFalse(try node(#"{"type":"shape"}"#).hidesWithoutTransition)
        // Only the style a node can set is applied; effects and keyframes may set any of it.
        let plain = try node(#"{"type":"shape","opacity":0.5,"variants":[{"when":"=self.hovered","scale":1.1}]}"#)
        XCTAssertEqual(plain.styleKeys?.contains("opacity"), true)
        XCTAssertEqual(plain.styleKeys?.contains("scale"), true)
        XCTAssertEqual(plain.styleKeys?.contains("blur"), false)
        XCTAssertNil(try node(#"{"type":"shape","effects":[{"type":"blur","value":4}]}"#).styleKeys)
        // A white glyph tint multiplies to no change and is left off.
        XCTAssertNil(SkinGlyphTransform(.record(["tint": .color(OKLCHColor(lightness: 1, chroma: 0, hue: nil))])).tint)
        XCTAssertNotNil(SkinGlyphTransform(.record(["tint": .color(OKLCHColor(lightness: 0.6, chroma: 0.1, hue: 0.1))])).tint)
    }

    @MainActor
    func testV2GlyphMotionFiltersAndCamera() throws {
        func node(_ root: String) throws -> SkinCompiledSceneNode {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8))).root
        }
        // `glyph` is a local of glyphMotion only, and glyphMotion is not a node value.
        let wave = try node(#"{"type":"text","text":"a","glyphMotion":{"y":"=sin(time - glyph.index) * easeOut(glyph.age / 0.4)"}}"#)
        XCTAssertFalse(wave.pausesWithPlayback)
        XCTAssertNil(wave.values(SkinEvaluationContext(data: SkinSceneData()))["glyphMotion"])
        XCTAssertTrue(try node(#"{"type":"lyricLine","glyphMotion":{"opacity":"=glyph.progress"}}"#).pausesWithPlayback)
        // A plain text keeps running only when its glyph motion reads the glyph clock.
        XCTAssertFalse(try node(#"{"type":"text","text":"a","glyphMotion":{"y":"=easeOut(glyph.age / 0.4)"}}"#).pausesWithPlayback)
        XCTAssertTrue(try node(#"{"type":"text","text":"a","glyphMotion":{"y":"=glyph.index * glyph.fontSize * 0.1"}}"#).pausesWithPlayback)
        XCTAssertNil(SkinGlyphOutline(.number(0), fallback: nil))
        // Unchanged writes leave the revision alone, so cached node values survive pointer moves.
        let facts = SkinSceneData()
        facts.set(.theme, ["theme.accent": .number(1)])
        let revision = facts.revision
        facts.set(.theme, ["theme.accent": .number(1)])
        facts.updateHostFacts(["host.pointerIdle": .boolean(false)])
        XCTAssertEqual(facts.revision, revision)
        XCTAssertThrowsError(try node(#"{"type":"text","text":"=glyph.char"}"#))
        XCTAssertThrowsError(try node(#"{"type":"shape","glyphMotion":{"y":1}}"#))

        XCTAssertNoThrow(try node(#"{"type":"text","text":"a","filter":[{"type":"chromatic","amount":2},{"type":"glitch"}],"bloom":12,"outline":{"width":2,"hollow":true}}"#))
        XCTAssertNoThrow(try node(#"{"type":"text","text":"a","filter":[{"type":"fov","distortion":0.25,"chromatic":1.5,"blur":4,"start":0.55}]}"#))
        // `bokeh` belongs to GPU layers; its focus hunt is seeded, bounded and ends sharp.
        XCTAssertNoThrow(try node(#"{"type":"layer","render":"gpu","filter":[{"type":"grain"},{"type":"bokeh","at":12.5,"seed":3,"radius":20}],"children":[{"type":"shape"}]}"#))
        XCTAssertThrowsError(try node(#"{"type":"text","text":"a","filter":{"type":"bokeh","at":1}}"#))
        // `heat` belongs to GPU layers too, and at no strength it asks for nothing.
        XCTAssertNoThrow(try node(#"{"type":"layer","render":"gpu","filter":[{"type":"heat","amount":0.5,"blur":12},{"type":"grain"}],"children":[{"type":"shape"}]}"#))
        XCTAssertThrowsError(try node(#"{"type":"text","text":"a","filter":{"type":"heat"}}"#))
        // A package shader can draw inside a GPU layer, so the layer's filters reach it.
        XCTAssertNoThrow(try node(#"{"type":"layer","render":"gpu","filter":[{"type":"lut","file":"a.cube"},{"type":"grain"}],"children":[{"type":"shader","path":"s.metal","function":"f","feedback":true,"resolution":0.5,"args":[1],"depth":3,"blendMode":"plusLighter"}]}"#))
        XCTAssertThrowsError(try node(#"{"type":"layer","render":"gpu","children":[{"type":"shader","path":"s.metal","blur":4}]}"#))
        XCTAssertNil(SkinGPUHeat(.record(["amount": .number(0)])))
        XCTAssertNil(SkinGPUHeat(.record(["distortion": .number(0), "blur": .number(0)])))
        XCTAssertNotNil(SkinGPUHeat(.record(["amount": .number(0.5)])))
        for wave in -1...3 {
            for seed in [0.0, 17, 523] {
                let duration = SkinFocusHunt.duration(seed: seed, wave: wave)
                XCTAssertGreaterThan(duration, 0.4)
                XCTAssertLessThan(duration, 4.5)
                XCTAssertEqual(SkinFocusHunt.value(age: 0, seed: seed, wave: wave), 0)
                XCTAssertEqual(SkinFocusHunt.value(age: duration + 0.01, seed: seed, wave: wave), 0)
                let peak = stride(from: 0.0, through: duration, by: 0.005).map { SkinFocusHunt.value(age: $0, seed: seed, wave: wave) }.max() ?? 0
                XCTAssertGreaterThan(peak, 0.6)
                XCTAssertLessThanOrEqual(peak, 1)
                // Between the first throw and the final landing the lens comes back nearly sharp,
                // never all the way.
                let keys = SkinFocusHunt.keys(seed: seed, wave: SkinFocusHunt.resolved(wave, seed: seed))
                let middle = stride(from: keys[1].time, through: keys[keys.count - 2].time, by: 0.005)
                    .map { SkinFocusHunt.value(age: $0, seed: seed, wave: wave) }.min() ?? 0
                XCTAssertGreaterThanOrEqual(middle, 0.03)
                XCTAssertLessThan(middle, 0.2)
                // One to three pulses past the middle, never a long run of them.
                let peaks = (1..<keys.count - 1).filter { keys[$0].value > keys[$0 - 1].value && keys[$0].value > keys[$0 + 1].value }
                XCTAssertTrue((1...3).contains(peaks.count), "wave \(wave) seed \(seed): \(peaks.count) peaks")
                XCTAssertEqual(SkinFocusHunt.value(age: 0.2, seed: seed, wave: wave), SkinFocusHunt.value(age: 0.2, seed: seed, wave: wave))
            }
        }
        XCTAssertEqual(SkinFocusHunt.waveIndex(.nan), -1)
        XCTAssertEqual(SkinFocusHunt.waveIndex(9), -1)
        XCTAssertThrowsError(try node(#"{"type":"text","text":"a","filter":{"type":"chromatc"}}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("chromatic"))
        }
        XCTAssertNoThrow(try node(#"{"type":"layer","camera":{"x":"=sin(time) * 20","zoom":1.1},"children":[{"type":"shape","depth":2,"stroke":{"width":1},"trimEnd":0.5}]}"#))
        XCTAssertThrowsError(try node(#"{"type":"row","camera":{"zoom":1.1}}"#))
        XCTAssertFalse(try node(#"{"type":"fog","colors":["=theme.artBackgroundPrimary","=theme.accent"]}"#).pausesWithPlayback)
        XCTAssertNoThrow(try node(#"{"type":"lyricLine","glyphMotion":{"opacity":"=easeOut(glyph.age / motion.emphasis)"}}"#))

        // A per-frame camera keeps its layer off the display timeline; its children follow on their own.
        let stage = try node(#"{"type":"layer","camera":{"x":"=sin(time) * 20"},"children":[{"type":"repeat","layout":"free","items":[1,2],"template":{"type":"text","text":"=str(item)","depth":"=index"}}]}"#)
        XCTAssertNotEqual(stage.tier, .frame)
        XCTAssertTrue(stage.cameraInputs.time)
        XCTAssertFalse(stage.cameraInputs.always)
        // Per-frame nodes keep their steady values between frames unless they read live clocks.
        XCTAssertTrue(try node(#"{"type":"text","text":"=track.title","opacity":"=oscillate(2)"}"#).cachesSteadyValues)
        XCTAssertFalse(try node(#"{"type":"text","text":"=track.title"}"#).cachesSteadyValues)
        XCTAssertTrue(try node(#"{"type":"text","text":"a","watch":[{"value":"=track.id","initial":true,"do":"skin.reload"}]}"#).watches.first?.initial == true)
        XCTAssertThrowsError(try node(#"{"type":"text","text":"a","watch":[{"value":"=track.id","initial":"=1","do":"skin.reload"}]}"#))
        XCTAssertNoThrow(try node(#"{"type":"text","text":"a","filter":{"type":"custom","library":"fx.metallib","function":"ripple","args":[2,[1,0]]}}"#))
        XCTAssertThrowsError(try node(#"{"type":"text","text":"a","filter":{"type":"custom","library":"fx.metal","function":"ripple"}}"#))
        XCTAssertTrue(try node(#"{"type":"text","text":"a","filter":{"type":"custom","library":"fx.metallib","function":"ripple"}}"#).referencedAssets.contains("fx.metallib"))
        XCTAssertNoThrow(try node(#"{"type":"text","text":"=str(offsets(measureEach(split(\"a b c\", \" \"), 20, \"heavy\"), 4)[1])","extrude":{"depth":6,"angle":30},"shadow":[{"radius":2},{"radius":8}]}"#))
        XCTAssertNoThrow(try node(#"{"type":"particles","lifetime":2,"angle":-30,"spread":10,"trail":0.3,"count":6,"turbulence":40,"wander":0.6,"curve":0.1}"#))
        let comet = try node(##"{"type":"comet","frame":{"x":120,"y":80,"width":600,"height":400},"orbit":[140,90],"progress":"=fract(time)","angle":90,"sweep":-240,"trail":0.16,"size":3,"width":3,"color":"#FFFFFF"}"##)
        XCTAssertEqual(comet.type, "comet")
    }

    @MainActor
    func testV2SceneClockNeverStepsBackWhilePlaying() {
        var clock = SkinPlaybackClock()
        clock.update(position: 10, isPlaying: true, duration: 100, now: 0)
        var last = clock.position(at: 0)
        // Samples arrive late and uneven, as from a 10 Hz timer behind a busy main thread.
        var now = 0.0
        for step in 1...60 {
            now += step % 7 == 0 ? 0.35 : 0.1
            let stale = step % 5 == 0 ? 0.18 : 0.02
            clock.update(position: 10 + now - stale, isPlaying: true, duration: 100, now: now)
            for frame in 0..<12 {
                let value = clock.position(at: now + Double(frame) / 120)
                XCTAssertGreaterThanOrEqual(value, last - 0.0001)
                last = value
            }
        }
        XCTAssertEqual(clock.position(at: now), 10 + now, accuracy: 0.2)
        // A seek lands at once, backwards included.
        clock.update(position: 3, isPlaying: true, duration: 100, now: now, jump: true)
        XCTAssertEqual(clock.position(at: now), 3, accuracy: 0.0001)
    }

    @MainActor
    func testV2MotionSpringsFollowAndPlaybackFlow() throws {
        func program(_ json: String) throws -> SkinSceneProgram {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data(json.utf8)))
        }
        func node(_ root: String) throws -> SkinCompiledSceneNode { try program("{\"root\":\(root)}").root }
        let data = SkinSceneData()
        func evaluate(_ source: String, _ context: SkinEvaluationContext? = nil) throws -> Double {
            let expression = try SkinExpressionCompiler.compile(source: source, expected: .number, environment: SkinCompileEnvironment())
            return expression.evaluate(context ?? SkinEvaluationContext(data: data)).number()
        }
        // Token springs start at 0, overshoot with bounce, and land at 1; numbers keep the oscillation.
        XCTAssertEqual(try evaluate(#"spring("emphasis", 0)"#), 0)
        XCTAssertGreaterThan(try evaluate(#"spring("emphasis", 0.35)"#), 1)
        XCTAssertEqual(try evaluate(#"spring("emphasis", 3)"#), 1, accuracy: 0.001)
        XCTAssertGreaterThan(try evaluate(#"springVelocity("layout", 0.05)"#), 0)
        XCTAssertEqual(try evaluate("spring(0, 2)"), 1, accuracy: 0.0001)
        var still = SkinEvaluationContext(data: data)
        still.moves = false
        XCTAssertEqual(try evaluate(#"spring("emphasis", 0.1)"#, still), 1)
        // springTo: a spring of a given length and bounce; no bounce never overshoots.
        XCTAssertEqual(try evaluate("springTo(-0.2, 0.8, 0.3)"), 0)
        XCTAssertEqual(try evaluate("springTo(3, 0.8, 0.3)"), 1, accuracy: 0.001)
        XCTAssertGreaterThan(try evaluate("springTo(0.45, 0.8, 0.5)"), 1)
        XCTAssertLessThanOrEqual(try evaluate("springTo(0.45, 0.8, 0)"), 1.0001)
        XCTAssertEqual(try evaluate("springTo(0.05, 0.8, 0.3)", still), 1)
        // textHeight: one line unbroken, more lines when wrapped, line spacing added between lines.
        let oneLine = try evaluate(#"textHeight("一二三四五六七八", 20)"#)
        XCTAssertGreaterThan(oneLine, 0)
        let wrapped = try evaluate(#"textHeight("一二三四五六七八", 20, 50)"#)
        XCTAssertGreaterThan(wrapped, oneLine * 2)
        let spaced = try evaluate(#"textHeight("一二三四五六七八", 20, 50, "regular", "", 10)"#) - wrapped
        XCTAssertEqual(spaced.truncatingRemainder(dividingBy: 10), 0, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(spaced, 10)
        XCTAssertEqual(try evaluate(#"textHeight("一二三四五六七八", 20, 50, "regular", "", 0, 1)"#), oneLine, accuracy: 0.01)
        XCTAssertEqual(try evaluate(#"textHeight("", 20)"#), 0)

        // A follow spring starts on its target, chases a new one and lands.
        let followers = SkinFollowers()
        var context = SkinEvaluationContext(data: data)
        context.followers = followers
        let site = try SkinExpressionCompiler.compile(source: #"follow(state.x, "control")"#, expected: .number,
                                                      environment: SkinCompileEnvironment(state: ["x": .number]))
        data.setState("x", .number(0))
        context.now = Date.timeIntervalSinceReferenceDate
        XCTAssertEqual(site.evaluate(context).number(), 0)
        data.setState("x", .number(100))
        XCTAssertEqual(site.evaluate(context).number(), 0, accuracy: 0.5)
        context.now += 0.1
        let midway = site.evaluate(context).number()
        XCTAssertTrue(midway > 1 && midway < 100)
        // A long gap must not teleport the spring; it integrates a capped step
        // and keeps moving smoothly.
        context.now += 3
        let afterGap = site.evaluate(context).number()
        XCTAssertLessThan(afterGap, 100)
        for _ in 0..<24 {
            context.now += 0.25
            _ = site.evaluate(context)
        }
        XCTAssertEqual(site.evaluate(context).number(), 100, accuracy: 0.001)
        XCTAssertEqual(site.tier, .frame)
        XCTAssertTrue(site.domains.contains(.follow))

        // Inputs: follow springs and scene time rest once settled; free time never does.
        let follower = try node(#"{"type":"shape","scale":"=follow(self.hovered ? 1.1 : 1, \"emphasis\")"}"#)
        XCTAssertTrue(follower.frameInputs.follow)
        XCTAssertTrue(follower.frameInputs.isStill(playing: true, timeMoves: true, following: false))
        XCTAssertFalse(follower.frameInputs.isStill(playing: false, timeMoves: false, following: true))
        let spinner = try node(#"{"type":"shape","rotation":"=spin(10)"}"#)
        XCTAssertFalse(spinner.frameInputs.isStill(playing: false, timeMoves: true, following: false))
        XCTAssertTrue(spinner.frameInputs.isStill(playing: false, timeMoves: false, following: false))
        XCTAssertTrue(try node(#"{"type":"shape","rotation":"=time.free * 10"}"#).frameInputs.always)

        // Scene time rides the playback flow: it coasts a little after a pause, then stands still.
        let flow = SkinSceneData()
        let start = 1000.0
        flow.updateFlow(playing: true, now: start)
        let atPause = flow.time(at: start + 1)
        XCTAssertEqual(atPause, 1, accuracy: 0.001)
        flow.updateFlow(playing: false, now: start + 1)
        XCTAssertTrue(flow.flowMoving)
        XCTAssertTrue(flow.timeMoves(playing: false))
        let later = flow.time(at: start + 6)
        XCTAssertGreaterThan(later - atPause, 0.03)
        XCTAssertLessThan(later - atPause, 0.6)
        XCTAssertEqual(flow.time(at: start + 10), later, accuracy: 0.001)
        XCTAssertEqual(flow.value(forKey: "playback.flow", domain: .time, now: start + 10).number(), 0, accuracy: 0.001)

        // Scene motion: own tokens retune built-in ones; pause modes and names are checked.
        let tuned = try program(#"{"root":{"type":"layer"},"motion":{"pause":"continue","flow":"slam","tokens":{"slam":{"token":"emphasis","duration":0.3,"bounce":0.4}}}}"#)
        XCTAssertEqual(tuned.motion.pause, .continue)
        let slam = SkinMotion.spec(.text("slam"), tokens: .standard, custom: tuned.motion.tokens)
        XCTAssertEqual(slam.duration, 0.3, accuracy: 0.0001)
        XCTAssertEqual(slam.bounce, 0.4, accuracy: 0.0001)
        XCTAssertThrowsError(try program(#"{"root":{"type":"layer"},"motion":{"pause":"hold"}}"#))
        XCTAssertThrowsError(try program(#"{"root":{"type":"layer"},"motion":{"tokens":{"emphasis":{"duration":1}}}}"#))
        XCTAssertThrowsError(try program(#"{"root":{"type":"layer"},"motion":{"flow":"slow"}}"#))
        XCTAssertThrowsError(try program(#"{"root":{"type":"layer"},"motion":{"tokens":{"slam":{"durration":1}}}}"#))
    }

    @MainActor
    func testV2TemplatesFollowHostLayoutAndMiniPlayerSections() throws {
        // The fullscreen host's bar is 1150 pt on its 1470 × 923 canvas.
        let size = CGSize(width: 1470 * 2, height: 923 * 2)
        let frames = SkinHostLayout.frames(size: size, surface: .fullscreen, lyricsVisible: true, presentation: .init())
        XCTAssertEqual(frames.scale, 2, accuracy: 0.001)
        XCTAssertEqual(frames.miniPlayer.width, 1150 * 2, accuracy: 0.5)
        XCTAssertEqual(frames.miniPlayer.maxY, size.height - 72 * 2, accuracy: 0.5)
        XCTAssertGreaterThan(frames.lyrics.minX, frames.artwork.minX)
        let hidden = SkinHostLayout.frames(size: size, surface: .fullscreen, lyricsVisible: false, presentation: .init())
        XCTAssertGreaterThan(hidden.artwork.width, frames.artwork.width)
        XCTAssertEqual(frames.window, CGRect(origin: .zero, size: size))

        // A window scene's viewport is the area above the App's mini player: artwork fills it,
        // the mini player sits just below, and `window` reaches the bottom edge.
        let content = CGSize(width: 900, height: 600)
        let window = SkinHostLayout.frames(size: content, surface: .window, lyricsVisible: false, presentation: .init())
        XCTAssertEqual(window.artwork, CGRect(origin: .zero, size: content))
        XCTAssertEqual(window.miniPlayer.minY, content.height, accuracy: 0.001)
        XCTAssertEqual(window.window.height, content.height + SkinHostLayout.windowMiniPlayerReserve, accuracy: 0.001)
        XCTAssertLessThanOrEqual(window.miniPlayer.maxY, window.window.maxY)

        // The reserve follows the measured capsule and falls back to the design
        // height before the first measurement. The optical bias scales with the
        // content height, so every window size keeps the same relative nudge.
        XCTAssertEqual(SkinHostLayout.windowMiniPlayerReserve(measuredHeight: nil), 62, accuracy: 0.001)
        XCTAssertEqual(SkinHostLayout.windowMiniPlayerReserve(measuredHeight: 50), 62, accuracy: 0.001)
        XCTAssertEqual(SkinHostLayout.windowMiniPlayerReserve(measuredHeight: 60), 72, accuracy: 0.001)
        XCTAssertEqual(SkinHostLayout.windowMiniPlayerReserve(measuredHeight: 140), 152, accuracy: 0.001)
        let cassette = SkinRegistry.descriptor(for: "kmgccc.cassette")
        XCTAssertEqual(
            SkinHostLayout.windowContentBias(for: cassette, contentHeight: 800),
            cassette.windowContentBias * 0.8,
            accuracy: 0.001
        )

        // Every built-in window skin lands slightly below the middle of the area from the
        // window's top edge to the mini player, wherever the toolbar pushed its host down to.
        let windowHeight: CGFloat = 800, reserve: CGFloat = 62
        for skin in SkinRegistry.nowPlayingSkins.map(\.descriptor) where skin.windowContentBias == 0 {
            for topInset: CGFloat in [0, 52] {
                let contentHeight = windowHeight - topInset - reserve
                let centre = topInset + contentHeight / 2
                    + SkinHostLayout.windowContentOffset(for: skin, contentHeight: contentHeight, topInset: topInset)
                XCTAssertEqual(centre, (windowHeight - reserve) / 2 + 0.012 * contentHeight, accuracy: 0.001, skin.id)
            }
        }

        let metrics = FullscreenMiniPlayerLayoutMetrics(scale: 1)
        XCTAssertEqual(metrics.containerWidth(for: .all), metrics.minimumExpandedContainerWidth, accuracy: 0.001)
        XCTAssertLessThan(metrics.containerWidth(for: [.trackInfo, .transport]), metrics.containerWidth(for: .all))

        for name in SkinBuiltinSceneTemplates.names {
            let components = try XCTUnwrap(SkinBuiltinSceneTemplates.program(name)).root.componentNames
            XCTAssertTrue(components.isSuperset(of: ["background.host", "lyrics.native", "behavior.autoHide", "control.miniPlayer"]), name)
            XCTAssertEqual(components.contains { $0.hasSuffix(".artwork") }, name != "coverGradientBlur", name)
        }
    }

    @MainActor
    func testV2LyricsShorthandsAndAdaptiveNodes() throws {
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","children":[
          {"type":"component","component":"lyrics.native","props":{"highlight":"discrete","hierarchy":"brightness","userSettings":["font"]}},
          {"type":"lyricLine","highlightColor":"#FFFFFF","adaptive":true}
        ]}}
        """.utf8))
        let program = try SkinSceneCompiler.compile(document)
        XCTAssertEqual(program.root.lyricsUserSettings, ["font"])
        XCTAssertTrue(program.root.readsBackdrop)
        // Player controls follow the backdrop unless told otherwise.
        XCTAssertTrue(try XCTUnwrap(SkinBuiltinSceneTemplates.program("classicLED")).root.readsBackdrop)
        let plain = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data(#"{"root":{"type":"layer","children":[{"type":"text","text":"a"}]}}"#.utf8))
        XCTAssertFalse(try SkinSceneCompiler.compile(plain).root.readsBackdrop)
        XCTAssertTrue(try XCTUnwrap(SkinBuiltinSceneTemplates.program("coverGradientBlur")).root.readsBackdrop)

        var configuration = NativeLyricsConfigurationMapper.base(role: .fullscreen)
        configuration.typography.fontSize = 50
        configuration.effects.highlightMode = .discrete
        NativeLyricsConfigurationMapper.apply(
            ["userSettings": "none", "activeColor": "#FFFFFF", "hierarchy": "opacity", "inactiveLevel": 0.4],
            to: &configuration, role: .fullscreen
        )
        XCTAssertEqual(configuration.typography.fontSize, 32)
        XCTAssertEqual(configuration.effects.highlightMode, .smooth)
        let opacity = try XCTUnwrap(configuration.appearance.palette)
        XCTAssertEqual(opacity.mainInactive.alpha, 0.4, accuracy: 0.001)
        XCTAssertEqual(opacity.mainInactive.red, 1, accuracy: 0.001)
        XCTAssertLessThan(opacity.backgroundKaraokeOpacity, 0.65)
        XCTAssertEqual(opacity.backgroundKaraoke.red, 1, accuracy: 0.001)

        NativeLyricsConfigurationMapper.apply(["activeColor": "#FFFFFF", "hierarchy": "brightness", "inactiveLevel": 0.4],
                                              to: &configuration, role: .fullscreen)
        let brightness = try XCTUnwrap(configuration.appearance.palette)
        XCTAssertEqual(brightness.mainInactive.alpha, 1, accuracy: 0.001)
        XCTAssertEqual(brightness.mainInactive.red, 0.4, accuracy: 0.001)
        XCTAssertEqual(brightness.backgroundKaraokeOpacity, 1, accuracy: 0.001)
        XCTAssertLessThan(brightness.backgroundKaraoke.red, 0.85)
        XCTAssertGreaterThan(brightness.backgroundKaraoke.red, brightness.mainInactive.red)
    }

    @MainActor
    func testV2AuthoringPrimitivesCompileAndEvaluate() throws {
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","children":[
          {"type":"gradient","mode":"radial","radius":0.6,"stops":[{"color":"#000000","at":0},{"color":"#FFFFFF","at":1}]},
          {"type":"text","text":"a","design":"serif","italic":true,"tracking":2,"lineSpacing":4,"minScale":0.5,"measure":true,
           "visible":"=playback.isPlaying","transition":"fade+fromBottom"},
          {"type":"lyricLine","highlightColor":"#FFFFFF","highlightStyle":"word","mode":"translation"},
          {"type":"shape","color":"=readable(hex('#202020'))"}
        ]}}
        """.utf8))
        XCTAssertNoThrow(try SkinSceneCompiler.compile(document))
        XCTAssertGreaterThan(SkinFunctions.contrastRatio(.white, .black), 20)

        let definition = try JSONDecoder().decode(SkinParameterDefinition.self, from: Data("""
        {"id":"a","title":"A","defaultValue":true,"control":{"type":"toggle"},"section":"歌词"}
        """.utf8))
        XCTAssertEqual(definition.section, "歌词")

        let choiceDefinition = try JSONDecoder().decode(SkinParameterDefinition.self, from: Data("""
        {"id":"style","title":"风格","defaultValue":"classic","control":{"type":"choice","choices":[{"id":"none","title":"无"},{"id":"classic","title":"经典","detail":"24 FPS 经典电影风格"}]}}
        """.utf8))
        if case .choice(let choices) = choiceDefinition.control {
            XCTAssertEqual(choices.map(\.detail), [nil, "24 FPS 经典电影风格"])
        } else {
            XCTFail("Expected choice control")
        }
    }

    @MainActor
    func testV2PlayerMenuLikeStateAndOutputAreOpenToAuthors() throws {
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","children":[
          {"type":"component","component":"menu.player","props":{"trigger":"click","include":["track","order","output"]},
           "children":[{"type":"symbol","name":"ellipsis"}]},
          {"type":"component","component":"control.dislike","props":{"symbol":"hand.thumbsdown"}},
          {"type":"component","component":"control.outputDevice","props":{"showsName":false}},
          {"type":"lyricLine","key":"=lyrics.currentIndex","transition":"fade+fromBottom"},
          {"type":"text","text":"=track.audio.isHiRes ? 'Hi-Res' : output.name",
           "visible":"=like.isDisliked || like.state == 'none' || library.canEditTrack || track.hasMusicInfo",
           "on":{"tap":[
             {"do":"setLike","value":"liked"},{"do":"toggleDislike"},{"do":"playlist.new"},{"do":"musicInfo.open"},
             {"do":"artist.show"},{"do":"album.show"},{"do":"output.select","value":""},
             {"do":"queue.show"},{"do":"queue.hide"},{"do":"lyrics.show"},{"do":"lyrics.hide"}]}}
        ]}}
        """.utf8))
        XCTAssertNoThrow(try SkinSceneCompiler.compile(document, requires: ["like.state@1", "output@1", "track.audio@1", "library.playlists@1"]))
        XCTAssertThrowsError(try SkinSceneCompiler.compile(document, requires: ["output@2"]))
    }

    @MainActor
    func testV2SceneDrawnQueueCompilesWithinNodeBudget() throws {
        let row = """
        {"type":"layer","on":{"tap":{"do":"queue.play","value":"=item.index"}},"children":[
          {"type":"artwork","track":"=item.id"},{"type":"text","text":"=item.title"},{"type":"text","text":"=item.artist"},
          {"type":"text","text":"=formatTime(item.duration)"},{"type":"symbol","name":"speaker.wave.2.fill","visible":"=item.isCurrent"}]}
        """
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","controls":["queue"],"children":[
          {"type":"gradient","mode":"elliptical","radius":0.5},
          {"type":"text","text":"=concat('-', formatTime(max(0, playback.duration - (state.scrubbing ? 1 : clock.position))))"},
          {"type":"scroll","scrollTo":"=queue.currentIndex","visible":"=host.queueVisible && queue.available",
           "children":[{"type":"repeat","items":"=queue.items","limit":1024,"template":\(row)}]}
        ]},"state":{"scrubbing":false}}
        """.utf8))
        XCTAssertNoThrow(try SkinSceneCompiler.compile(document, requires: ["host@1", "clock.playback@1", "queue.items@1"]))
        // Outside a scroll every cell is built, so the same rows exceed the budget.
        let eager = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","children":[{"type":"repeat","items":"=queue.items","limit":1024,"template":\(row)}]}}
        """.utf8))
        XCTAssertThrowsError(try SkinSceneCompiler.compile(eager, requires: ["queue.items@1"]))
    }

    @MainActor
    func testV2SceneMotionEnterAndGroupCompile() throws {
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","controls":["playPause","previous","next"],
          "enter":{"type":"fade+scale","scale":0.98,"token":"backgroundTransition","delay":0.1},
          "children":[
            {"type":"layer","group":true,"motion":{"speed":1.5,"emphasis":{"bounce":0.3},"control":{"stiffness":320,"damping":24}},
             "children":[
               {"type":"component","component":"control.previous","props":{"size":40,"symbolSize":36}},
               {"type":"component","component":"control.playPause","props":{"size":40,"color":"#FFFFFF","blendMode":"plusLighter"}},
               {"type":"component","component":"control.next","props":{"size":40}},
               {"type":"gradient","mode":"elliptical","blendMode":"plusLighter",
                "animation":{"token":"layout","stiffness":200,"mass":1.2,"damping":18}}
             ]}
          ]}}
        """.utf8))
        XCTAssertNoThrow(try SkinSceneCompiler.compile(document, requires: []))
    }

    @MainActor
    func testPointerIdleLayerStaysOffTheFrameTimeline() throws {
        // A layer of controls hidden by pointer idleness would otherwise rebuild every frame.
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"root":{"type":"layer","visible":"=!host.pointerIdle","transition":"fade","children":[
          {"type":"component","component":"control.playPause"},
          {"type":"text","text":"=concat('', host.pointerIdleTime)"}]}}
        """.utf8))
        let program = try SkinSceneCompiler.compile(document, requires: ["host@1", "host.pointer@1"])
        let rootTierIsBeforeFrame = program.root.tier < .frame
        let lastChildIsFrameTier = program.root.children.last?.tier == .frame
        XCTAssertTrue(rootTierIsBeforeFrame)
        XCTAssertTrue(lastChildIsFrameTier)
    }

    @MainActor
    func testFullscreenPlaybackControlsDetectNativeAndAuthoredAutoHide() throws {
        func compile(_ json: String, lets: [String: String] = [:]) throws -> SkinCompiledSceneNode {
            let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data(json.utf8))
            return try SkinSceneCompiler.compile(document, lets: lets).root
        }

        let native = try compile(#"{"root":{"type":"component","component":"control.miniPlayer"}}"#)
        XCTAssertTrue(native.hasUnmanagedMiniPlayer)

        let managed = try compile("""
        {"root":{"type":"component","component":"behavior.autoHide",
          "props":{"delay":3},"children":[{"type":"component","component":"control.miniPlayer"}]}}
        """)
        XCTAssertFalse(managed.hasUnmanagedMiniPlayer)
        XCTAssertFalse(managed.readsPlaybackControlsAutoHide)

        let legacy = try compile("""
        {"root":{"type":"component","component":"behavior.autoHide",
          "props":{"delay":"=prefs.miniPlayerAutoHide"},"children":[{"type":"component","component":"control.miniPlayer"}]}}
        """)
        XCTAssertTrue(legacy.readsPlaybackControlsAutoHide)

        let authored = try compile(
            #"{"root":{"type":"layer","visible":"=let.showControls"}}"#,
            lets: ["showControls": "=!host.playbackControlsIdle"]
        )
        XCTAssertTrue(authored.readsPlaybackControlsAutoHide)
        XCTAssertEqual(authored.tier, .change)
    }

    @MainActor
    func testUnsupportedVisualizationKeepsAuthorsSelectedSkin() {
        let id = "test.skin." + UUID().uuidString
        var descriptor = SkinDescriptor(id: id, name: "Custom", detail: "", systemImage: "paintpalette")
        descriptor.audio.supportsMiniPlayerVisualization = false
        descriptor.audio.supportsEmbeddedVisualizer = false
        let catalog = SkinRegistry.catalog
        catalog.install(PackagedSkin(
            manifest: .init(descriptor: descriptor, scene: .init(root: .component("title", "native.trackInfo"))),
            origin: .installed(FileManager.default.temporaryDirectory.appendingPathComponent(id)), renderer: nil
        ))
        defer { catalog.removeInstalled(id) }
        let configuration = FullscreenPresentationConfiguration(skinID: id, visualizerMode: .miniPlayerSpectrum)
        XCTAssertEqual(configuration.skinID, id)
        XCTAssertEqual(configuration.visualizerMode, .off)
    }

    @MainActor
    func testSameIDRevisionInvalidatesHostWork() async {
        let session = SkinSession()
        session.activate("test", revision: 1)
        let generation = session.generation
        session.activate("test", revision: 1)
        XCTAssertEqual(session.generation, generation)
        session.activate("test", revision: 2)
        XCTAssertGreaterThan(session.generation, generation)
        let refreshed = session.generation
        session.deactivate()
        XCTAssertGreaterThan(session.generation, refreshed)
    }

    @MainActor
    func testSceneResourcesReleaseExactlyOnceOnReloadAndExit() {
        let session = SkinSession()
        session.activate("test", revision: 1)
        var releases = 0
        session.registerCleanup { releases += 1 }
        session.activate("test", revision: 2)
        XCTAssertEqual(releases, 1)
        let removed = session.registerCleanup { releases += 100 }
        session.removeCleanup(removed)
        session.registerCleanup { releases += 1 }
        session.deactivate()
        session.deactivate()
        XCTAssertEqual(releases, 2)
    }

    @MainActor
    func testRetiringLyricsSceneCannotClearSuccessorConfiguration() {
        let manager = NativeLyricsSurfaceManager.shared
        let role = LyricsSurfaceRole.batchPreview
        let old = UUID(), current = UUID()
        let baseline = manager.configurationForConsumers(role: role)
        defer {
            manager.clearSceneConfigurationOverride(for: role, owner: current)
            manager.applyConfiguration(baseline, for: role)
        }
        manager.setSceneConfigurationOverride("{\"fontSize\":44}", for: role, owner: old)
        manager.setSceneConfigurationOverride("{\"fontSize\":70}", for: role, owner: current)
        manager.clearSceneConfigurationOverride(for: role, owner: old)
        XCTAssertEqual(manager.configurationForConsumers(role: role).typography.fontSize, 70)
        manager.clearSceneConfigurationOverride(for: role, owner: current)
        XCTAssertEqual(manager.configurationForConsumers(role: role).typography.fontSize, baseline.typography.fontSize)
    }

    func testCoverVideoControlsDefaultToHostAndCanBeHidden() throws {
        let decoder = JSONDecoder()
        let omitted = try decoder.decode(SkinPresentationPolicy.self, from: Data(#"{"scrollVolume":true}"#.utf8))
        XCTAssertEqual(omitted.motionArtworkControls, .host)
        let hidden = try decoder.decode(
            SkinPresentationPolicy.self, from: Data(#"{"motionArtworkControls":"hidden"}"#.utf8)
        )
        XCTAssertEqual(hidden.motionArtworkControls, .hidden)
        let roundTrip = try decoder.decode(SkinPresentationPolicy.self, from: JSONEncoder().encode(hidden))
        XCTAssertEqual(roundTrip.motionArtworkControls, .hidden)
    }

    @MainActor
    func testV2SchemaMatchesCompilerAndComponentContract() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let schemaURL = repoRoot.appendingPathComponent("docs/skin-package-v2.schema.json")
        guard FileManager.default.fileExists(atPath: schemaURL.path) else {
            throw XCTSkip("docs/skin-package-v2.schema.json not accessible from test bundle")
        }
        let data = try Data(contentsOf: schemaURL)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let topProperties = try XCTUnwrap(root["properties"] as? [String: Any])
        XCTAssertNotNil(topProperties["styles"])

        let defs = try XCTUnwrap(root["$defs"] as? [String: Any])
        let sceneDef = try XCTUnwrap(defs["scene"] as? [String: Any])
        let sceneProperties = try XCTUnwrap(sceneDef["properties"] as? [String: Any])
        XCTAssertNotNil(sceneProperties["styles"])

        let nodeDef = try XCTUnwrap(defs["node"] as? [String: Any])
        let nodeProperties = try XCTUnwrap(nodeDef["properties"] as? [String: Any])
        let schemaPropertyKeys = Set(nodeProperties.keys)
        let compilerPropertyKeys = SkinSceneCompiler.propertyNames.union(SkinSceneCompiler.structuralKeys)
        XCTAssertEqual(
            schemaPropertyKeys,
            compilerPropertyKeys,
            "missing: \(compilerPropertyKeys.subtracting(schemaPropertyKeys).sorted()), extra: \(schemaPropertyKeys.subtracting(compilerPropertyKeys).sorted())"
        )

        let typeDef = try XCTUnwrap(nodeProperties["type"] as? [String: Any])
        let schemaNodeTypes = Set(try XCTUnwrap(typeDef["enum"] as? [String]))
        XCTAssertEqual(
            schemaNodeTypes,
            SkinSceneCompiler.nodeTypes,
            "missing: \(SkinSceneCompiler.nodeTypes.subtracting(schemaNodeTypes).sorted()), extra: \(schemaNodeTypes.subtracting(SkinSceneCompiler.nodeTypes).sorted())"
        )

        let componentDef = try XCTUnwrap(nodeProperties["component"] as? [String: Any])
        let schemaComponents = Set(try XCTUnwrap(componentDef["enum"] as? [String]))
        let contractComponents = SkinComponentContract.ids.union(SkinComponentContract.presetParts)
        XCTAssertEqual(
            schemaComponents,
            contractComponents,
            "missing: \(contractComponents.subtracting(schemaComponents).sorted()), extra: \(schemaComponents.subtracting(contractComponents).sorted())"
        )
    }

    @MainActor
    func testV2Phase1LayoutPrimitivesCompileAndTypeCheck() throws {
        func compile(_ root: String) throws -> SkinSceneProgram {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8)))
        }
        let valid = """
        {"type":"row","align":"stretch","justify":"between","wrap":true,"spacing":8,
         "frame":{"margin":{"horizontal":16,"bottom":8},"inset":12,"flex":1,"fillWidth":true,"fillHeight":false},
         "children":[{"type":"text","text":"a","frame":{"margin":4,"flex":2}}]}
        """
        XCTAssertNoThrow(try compile(valid))
        XCTAssertNoThrow(try compile(#"{"type":"row","wrap":"=viewport.width < 900","children":[]}"#))
        XCTAssertThrowsError(try compile(#"{"type":"row","wrap":"yes","children":[]}"#))
    }

    @MainActor
    func testV2Phase2ResponsiveGridScrollAndSafeInsets() throws {
        func compile(_ root: String) throws -> SkinSceneProgram {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":\(root)}".utf8)))
        }
        let valid = """
        {"type":"scroll","axis":"horizontal","showsIndicators":false,
         "children":[{"type":"grid","minColumnWidth":220,"maxColumnWidth":360,"columnSpacing":12,"rowSpacing":16,
          "frame":{"padding":{"trailing":"=max(24, host.safeInsets.topTrailingControlsWidth + 16)"}},
          "children":[{"type":"text","text":"a"}]}]}
        """
        let program = try compile(valid)
        XCTAssertTrue(program.domains.contains(.host))
        XCTAssertNoThrow(try compile(#"{"type":"scroll","edgeFade":{"top":20,"bottom":36},"children":[]}"#))
        XCTAssertNoThrow(try compile(#"{"type":"scroll","edgeFade":24,"children":[]}"#))
        XCTAssertNoThrow(try compile(#"{"type":"scroll","edgeFade":true,"children":[]}"#))
        XCTAssertThrowsError(try compile(#"{"type":"grid","minColumnWidth":"wide","children":[]}"#))
        XCTAssertThrowsError(try compile(#"{"type":"scroll","showsIndicators":"no","children":[]}"#))

        let lookup = try XCTUnwrap(SkinDataSchema.field(for: ["host", "safeInsets", "topTrailingControlsWidth"]))
        XCTAssertEqual(lookup.field.domain, .host)
        XCTAssertEqual(lookup.field.tier, .change)
        XCTAssertEqual(lookup.field.capability, "host@1")
        XCTAssertEqual(lookup.remainder, ["topTrailingControlsWidth"])

        XCTAssertEqual(SkinSceneTopTrailingControls.width(surface: .window, providedControls: []), 0)
        XCTAssertEqual(SkinSceneTopTrailingControls.width(surface: .fullscreen, providedControls: []), 132)
        XCTAssertEqual(SkinSceneTopTrailingControls.width(surface: .fullscreen, providedControls: [.fullscreen]), 88)
        XCTAssertEqual(
            SkinSceneTopTrailingControls.width(surface: .fullscreen, providedControls: [.fullscreen, .lyricsToggle, .quickPanel]),
            0
        )
    }

    @MainActor
    func testV2Phase3StylesMergeInheritanceErrorsAndBackdropSurface() throws {
        XCTAssertTrue(SkinHostCapabilities.all.contains("styles@1"))

        let manifestStyles = try JSONDecoder().decode([String: SkinParameterValue].self, from: Data("""
        {
          "base": {"cornerRadius": 12, "frame": {"padding": 12, "margin": 4}, "props": {"a": 1, "b": 2},
                   "variants": [{"when": "=self.hovered", "opacity": 0.9}]},
          "card": {"extends": "base", "cornerRadius": 16, "frame": {"padding": 16}, "props": {"b": 20},
                   "variants": [{"when": "=playback.isPlaying", "scale": 1.02}]},
          "accent": {"opacity": 0.8}
        }
        """.utf8))
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {
          "styles": {"accent": {"opacity": 0.65, "zIndex": 2}},
          "root": {"type": "layer", "style": ["card", "accent"], "cornerRadius": 20, "frame": {"margin": 8}, "props": {"c": 3}}
        }
        """.utf8))
        let program = try SkinSceneCompiler.compile(document, requires: ["styles@1"], styles: manifestStyles)
        let root = program.root
        let context = SkinEvaluationContext(data: SkinSceneData())
        XCTAssertEqual(root.properties["cornerRadius"]?.evaluate(context).number(), 20)
        XCTAssertEqual(root.properties["opacity"]?.evaluate(context).number(), 0.65)
        XCTAssertEqual(root.properties["zIndex"]?.evaluate(context).number(), 2)
        XCTAssertEqual(root.properties["frame"]?.evaluate(context)[member: "padding"].number(), 16)
        XCTAssertEqual(root.properties["frame"]?.evaluate(context)[member: "margin"].number(), 8)
        XCTAssertEqual(root.properties["props"]?.evaluate(context)[member: "a"].number(), 1)
        XCTAssertEqual(root.properties["props"]?.evaluate(context)[member: "b"].number(), 20)
        XCTAssertEqual(root.properties["props"]?.evaluate(context)[member: "c"].number(), 3)
        XCTAssertEqual(root.variants.count, 2)

        let unknownStyleDoc = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"styles": {"card": {"cornerRadius": 16}}, "root": {"type": "layer", "style": "crad"}}
        """.utf8))
        XCTAssertThrowsError(try SkinSceneCompiler.compile(unknownStyleDoc)) { error in
            XCTAssertTrue(error.localizedDescription.contains("未知样式 crad"))
            XCTAssertTrue(error.localizedDescription.contains("card"))
        }

        let cyclicDoc = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("""
        {"styles": {"a": {"extends": "b"}, "b": {"extends": "a"}}, "root": {"type": "layer", "style": "a"}}
        """.utf8))
        XCTAssertThrowsError(try SkinSceneCompiler.compile(cyclicDoc)) { error in
            XCTAssertTrue(error.localizedDescription.contains("循环引用"))
        }

        let reading = SkinBackdropReading(
            usesDarkForeground: false,
            primaryColor: OKLCHColor.white.nsColor,
            secondaryColor: OKLCHColor.black.nsColor
        )
        let readingValue = reading.value
        guard case .color(let surface) = readingValue[member: "surface"],
              case .color(let surfaceHover) = readingValue[member: "surfaceHover"] else {
            return XCTFail("Expected surface and surfaceHover color entries")
        }
        XCTAssertEqual(surface.alpha, 0.07, accuracy: 0.01)
        XCTAssertEqual(surfaceHover.alpha, 0.14, accuracy: 0.01)
    }

    @MainActor
    func testV2Phase4FrontendHabitCompilerHints() throws {
        func compile(_ json: String) throws -> SkinSceneProgram {
            try SkinSceneCompiler.compile(JSONDecoder().decode(SkinSceneV2Document.self, from: Data(json.utf8)))
        }

        let aliasCases: [(String, String)] = [
            ("gap", "spacing"),
            ("rowGap", "rowSpacing"),
            ("columnGap", "columnSpacing"),
            ("alignItems", "align"),
            ("justifyContent", "justify"),
            ("flexWrap", "wrap"),
            ("borderRadius", "cornerRadius"),
            ("className", "style"),
            ("class", "style"),
        ]
        for (wrong, expected) in aliasCases {
            XCTAssertThrowsError(try compile("{\"root\":{\"type\":\"row\",\"\(wrong)\":1}}")) { error in
                XCTAssertTrue(error.localizedDescription.contains("是否指 \(expected)"), "Expected \(expected) hint for \(wrong), got: \(error.localizedDescription)")
            }
        }

        for frameKey in ["padding", "margin", "height", "flex"] {
            XCTAssertThrowsError(try compile("{\"root\":{\"type\":\"row\",\"\(frameKey)\":8}}")) { error in
                XCTAssertTrue(error.localizedDescription.contains("请写在 frame 中"), "Expected frame hint for \(frameKey), got: \(error.localizedDescription)")
            }
        }

        XCTAssertThrowsError(try compile(#"{"styles":{"base":{"opacity":1},"child":{"style":"base"}},"root":{"type":"layer"}}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("是否指 extends"))
        }
        XCTAssertThrowsError(try compile(#"{"styles":{"base":{"opacity":1},"child":{"className":"base"}},"root":{"type":"layer"}}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("是否指 extends"))
        }
        XCTAssertThrowsError(try compile(#"{"root":{"type":"row","variants":[{"when":true,"gap":8}]}}"#)) { error in
            XCTAssertTrue(error.localizedDescription.contains("是否指 spacing"))
        }

        for expr in ["={'foo' + track.title}", "={track.title}"] {
            XCTAssertThrowsError(try compile("{\"root\":{\"type\":\"text\",\"text\":\"\(expr)\"}}")) { error in
                XCTAssertTrue(error.localizedDescription.contains("字符串表达式无需外层花括号"), "Unexpected error for \(expr): \(error.localizedDescription)")
            }
        }
        XCTAssertNoThrow(try SkinExpressionCompiler.compile(source: "{a: 1}", expected: .record, environment: SkinCompileEnvironment()))
        XCTAssertNoThrow(try SkinExpressionCompiler.compile(source: "{}", expected: .record, environment: SkinCompileEnvironment()))
    }

    @MainActor
    private func manifestJSON(id: String, name: String) throws -> Data {
        let manifest = SkinPackageManifest(
            descriptor: .init(id: id, name: name, detail: "", systemImage: "text.alignleft"),
            scene: .init(root: .component("title", "native.trackInfo"))
        )
        return try JSONEncoder().encode(manifest)
    }

    private func zip(manifest: Data, in sandbox: URL) throws -> URL {
        let source = sandbox.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try manifest.write(to: source.appendingPathComponent("manifest.json"))
        try Data("resource".utf8).write(to: source.appendingPathComponent("asset.txt"))
        let archive = sandbox.appendingPathComponent(UUID().uuidString + ".zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-c", "-k", source.path, archive.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        return archive
    }

    /// Expanding a let at every use doubled the closures at each step of a chain like this one.
    @MainActor
    func testLetsCompileOncePerScene() throws {
        var environment = SkinCompileEnvironment(state: ["x": .number])
        environment.lets["l0"] = try SkinExpressionParser.parse("state.x + 1")
        for level in 1...12 {
            environment.lets["l\(level)"] = try SkinExpressionParser.parse("let.l\(level - 1) + let.l\(level - 1)")
        }
        let first = try SkinExpressionCompiler.compile(source: "let.l12", expected: .number, environment: environment)
        let second = try SkinExpressionCompiler.compile(source: "let.l12 * 2", expected: .number, environment: environment)
        XCTAssertEqual(environment.compiledLets.count, 13)

        let data = SkinSceneData()
        data.setState("x", .number(2))
        XCTAssertEqual(first.evaluate(SkinEvaluationContext(data: data)).number(), 3 * 4096)
        var memoized = SkinEvaluationContext(data: data)
        memoized.memo = SkinLetMemo()
        XCTAssertEqual(second.evaluate(memoized).number(), 3 * 8192)
    }

    @MainActor
    func testSharedLetsKeepTheirOwnSpringsPropsAndLocals() throws {
        // Each use of a let with `follow()` has its own spring: the one first drawn after the
        // change starts on the new target while the other is still on its way.
        var environment = SkinCompileEnvironment(state: ["x": .number])
        environment.lets["spring"] = try SkinExpressionParser.parse(#"follow(state.x, "control")"#)
        environment.lets["wrapped"] = try SkinExpressionParser.parse("let.spring + 0")
        let early = try SkinExpressionCompiler.compile(source: "let.wrapped", expected: .number, environment: environment)
        let late = try SkinExpressionCompiler.compile(source: "let.wrapped", expected: .number, environment: environment)
        let data = SkinSceneData()
        let followers = SkinFollowers()
        var context = SkinEvaluationContext(data: data)
        context.followers = followers
        context.memo = SkinLetMemo()
        context.now = Date.timeIntervalSinceReferenceDate
        data.setState("x", .number(0))
        XCTAssertEqual(early.evaluate(context).number(), 0)
        data.setState("x", .number(100))
        XCTAssertLessThan(early.evaluate(context).number(), 50)
        XCTAssertEqual(late.evaluate(context).number(), 100)

        // A let reads the props of the place that uses it, through other lets too.
        environment.lets["base"] = try SkinExpressionParser.parse("props.size + state.x")
        environment.lets["doubled"] = try SkinExpressionParser.parse("let.base * 2")
        func use(_ scope: String, size: Double) throws -> SkinCompiledExpression {
            var place = environment
            place.scope = scope
            place.props = ["size": .constant(.number(size))]
            return try SkinExpressionCompiler.compile(source: "let.doubled", expected: .number, environment: place)
        }
        let small = try use("a", size: 1), large = try use("b", size: 10)
        XCTAssertEqual(small.evaluate(context).number(), 202)
        XCTAssertEqual(large.evaluate(context).number(), 220)

        // Compiled inside a `repeat`, a let that reads `item` still fails outside one.
        environment.lets["cell"] = try SkinExpressionParser.parse("item.title")
        var inside = environment
        inside.locals.formUnion(["item", "index", "count"])
        XCTAssertNoThrow(try SkinExpressionCompiler.compile(source: "let.cell", expected: .any, environment: inside))
        XCTAssertThrowsError(try SkinExpressionCompiler.compile(source: "let.cell", expected: .any, environment: environment))

        environment.lets["ping"] = try SkinExpressionParser.parse("let.pong")
        environment.lets["pong"] = try SkinExpressionParser.parse("let.ping")
        XCTAssertThrowsError(try SkinExpressionCompiler.compile(source: "let.ping", expected: .any, environment: environment))
    }

    /// A per-frame camera once kept its own view, and with it the whole scene, alive for good.
    @MainActor
    func testSceneWithAPerFrameCameraIsReleased() async throws {
        weak var released: SkinSceneData?
        try autoreleasepool {
            let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data(#"""
            {"root":{"type":"layer","camera":{"x":"=sin(time) * 20"},"children":[{"type":"shape","depth":1}]}}
            """#.utf8))
            let root = try SkinSceneCompiler.compile(document).root
            XCTAssertEqual(root.camera?.tier, .frame)
            let size = CGSize(width: 200, height: 100)
            let snapshot = SkinSceneSnapshot(context: SkinContext(
                track: nil, playback: .init(isPlaying: false),
                theme: .init(accentColor: .red, colorScheme: .light, artworkAccentColor: nil, artworkPalette: [],
                             artworkAverageColor: nil, artBackgroundIsUltraDark: false, spectrumArtworkColors: [], spectrumUsesDarkForeground: false),
                motionTokens: .standard, motionPolicy: .full, windowSize: size, contentBounds: CGRect(origin: .zero, size: size),
                fullscreenScale: 1, lyricsVisible: false, presentationMode: .nowPlaying, fullscreenHostMode: .none
            ))
            let data = SkinSceneData()
            released = data
            let host = NSHostingView(rootView: SkinSceneNodeV2View(
                node: root, data: data, components: SkinComponents(catalog: SkinComponentCatalog(), snapshot: snapshot), size: size))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
        }
        for _ in 0..<40 where released != nil { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNil(released)
    }
}

final class SkinColorLUTTests: XCTestCase {
    private func write(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".cube")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testCubeIdentityParsesAndSamples() throws {
        var lines = ["# identity", "TITLE \"id\"", "LUT_3D_SIZE 2", "DOMAIN_MIN 0 0 0", "DOMAIN_MAX 1 1 1"]
        for b in 0..<2 { for g in 0..<2 { for r in 0..<2 { lines.append("\(r).0 \(g).000000 \(b)") } } }
        let url = try write(lines.joined(separator: "\r\n") + "\n")
        defer { try? FileManager.default.removeItem(at: url) }
        let lut = try SkinCubeLUT(contentsOf: url)
        XCTAssertEqual(lut.size, 2)
        XCTAssertTrue(lut.is3D)
        let sampled = lut.sample(SIMD3(0.25, 0.5, 0.75))
        XCTAssertEqual(sampled.x, 0.25, accuracy: 1e-5)
        XCTAssertEqual(sampled.y, 0.5, accuracy: 1e-5)
        XCTAssertEqual(sampled.z, 0.75, accuracy: 1e-5)
        let baked = try lut.baked(device: nil)
        XCTAssertEqual(baked.size, 17)
        XCTAssertEqual(baked.strip.width, 17 * 17)
        XCTAssertEqual(baked.strip.height, 17)
    }

    func testCubeOneDimensionalAndWrongCount() throws {
        let oneD = try write("LUT_1D_SIZE 2\n0 0 0\n0.5 1 1\n")
        defer { try? FileManager.default.removeItem(at: oneD) }
        let lut = try SkinCubeLUT(contentsOf: oneD)
        XCTAssertFalse(lut.is3D)
        XCTAssertEqual(lut.sample(SIMD3(1, 1, 1)).x, 0.5, accuracy: 1e-5)

        let short = try write("LUT_3D_SIZE 2\n0 0 0\n")
        defer { try? FileManager.default.removeItem(at: short) }
        XCTAssertThrowsError(try SkinCubeLUT(contentsOf: short))
    }
}

@MainActor
final class SkinFullscreenCapabilityTests: XCTestCase {
    func testBuiltInFollowsPreferenceAndKeepsPicker() {
        for preference in [AppSettings.FullscreenMiniPlayerGlassMaterial.clear, .normal] {
            let resolved = FullscreenGlassResolver.resolve(
                isBuiltIn: true,
                usesNativeMiniPlayer: true,
                capabilities: nil,
                preference: preference
            )
            XCTAssertEqual(resolved.controls, preference == .normal ? .normal : .clear)
            XCTAssertEqual(resolved.overlays, resolved.controls)
            XCTAssertTrue(resolved.showsMaterialPicker)
            XCTAssertTrue(resolved.usesNativeMiniPlayer)
        }
    }

    func testSceneWithoutMiniPlayerIgnoresGlobalPreference() {
        for preference in [AppSettings.FullscreenMiniPlayerGlassMaterial.clear, .normal] {
            let resolved = FullscreenGlassResolver.resolve(
                isBuiltIn: false,
                usesNativeMiniPlayer: false,
                capabilities: nil,
                preference: preference
            )
            XCTAssertEqual(resolved.controls, .regular)
            XCTAssertEqual(resolved.overlays, .regular)
            XCTAssertFalse(resolved.showsMaterialPicker)
            XCTAssertFalse(resolved.usesNativeMiniPlayer)
        }
    }

    func testDeclaredNoneOverridesAWindowOnlyMiniPlayer() throws {
        let resolved = FullscreenGlassResolver.resolve(
            isBuiltIn: false,
            usesNativeMiniPlayer: true,
            capabilities: try decode(#"{"miniPlayer":"none"}"#),
            preference: .normal
        )
        XCTAssertEqual(resolved.controls, .regular)
        XCTAssertEqual(resolved.overlays, .regular)
        XCTAssertFalse(resolved.showsMaterialPicker)
    }

    func testUndeclaredSceneWithMiniPlayerGetsFixedRegular() {
        let resolved = FullscreenGlassResolver.resolve(
            isBuiltIn: false,
            usesNativeMiniPlayer: true,
            capabilities: nil,
            preference: .normal
        )
        XCTAssertEqual(resolved.controls, .regular)
        XCTAssertEqual(resolved.overlays, .regular)
        XCTAssertFalse(resolved.showsMaterialPicker)
        XCTAssertTrue(resolved.usesNativeMiniPlayer)
    }

    func testDeclaredUserSelectableFollowsPreference() throws {
        let capabilities = try decode(#"{"miniPlayer":"native","miniPlayerGlass":"userSelectable"}"#)
        let resolved = FullscreenGlassResolver.resolve(
            isBuiltIn: false,
            usesNativeMiniPlayer: true,
            capabilities: capabilities,
            preference: .normal
        )
        XCTAssertEqual(resolved.controls, .normal)
        XCTAssertEqual(resolved.overlays, .normal)
        XCTAssertTrue(resolved.showsMaterialPicker)
    }

    func testDeclaredFixedPinsMaterialAndHidesPicker() throws {
        let capabilities = try decode(#"{"miniPlayer":"native","miniPlayerGlass":"fixed","pinnedGlass":"clear"}"#)
        let resolved = FullscreenGlassResolver.resolve(
            isBuiltIn: false,
            usesNativeMiniPlayer: true,
            capabilities: capabilities,
            preference: .normal
        )
        XCTAssertEqual(resolved.controls, .clear)
        XCTAssertEqual(resolved.overlays, .clear)
        XCTAssertFalse(resolved.showsMaterialPicker)
    }

    func testDeclaredMiniPlayerIsAuthoritativeWhenSceneDoesNotMountIt() throws {
        let capabilities = try decode(#"{"miniPlayer":"native","miniPlayerGlass":"userSelectable"}"#)
        let resolved = FullscreenGlassResolver.resolve(
            isBuiltIn: false,
            usesNativeMiniPlayer: false,
            capabilities: capabilities,
            preference: .clear
        )
        XCTAssertTrue(resolved.usesNativeMiniPlayer)
        XCTAssertTrue(resolved.showsMaterialPicker)
        XCTAssertEqual(resolved.controls, .clear)
    }

    func testPartialDeclarationDecodesWithoutLosingDefaults() throws {
        let capabilities = try decode(#"{"miniPlayerGlass":"fixed"}"#)
        XCTAssertNil(capabilities.miniPlayer)
        XCTAssertEqual(capabilities.miniPlayerGlass, .fixed)
        XCTAssertNil(capabilities.pinnedGlass)
        XCTAssertTrue(capabilities.isDeclared)
    }

    func testDescriptorWithoutCapabilitiesStillDecodes() throws {
        let json = """
        {"id":"test.scene","name":"Test","detail":"","systemImage":"paintpalette","surfaces":["fullscreen"]}
        """
        let descriptor = try JSONDecoder().decode(SkinDescriptor.self, from: Data(json.utf8))
        XCTAssertNil(descriptor.capabilities)
    }

    func testNowPlayingMenuCapabilitiesFollowSourceAndData() {
        func menu(_ base: NowPlayingPresentation, key: String?, isEnriched: Bool = false) -> NowPlayingMenuCapabilities {
            var presentation = base
            presentation.externalStableKey = key
            if isEnriched {
                let query = MusicEnrichmentQuery(key: "k", title: "Song", artist: "", album: "", duration: 1)
                presentation.musicEnrichment = MusicEnrichmentSnapshot(record: MusicEnrichmentRecord(query: query))
            }
            return NowPlayingMenuCapabilities(presentation)
        }
        XCTAssertFalse(menu(.emptyLocal, key: "external-key").showsExternalOverride)
        XCTAssertTrue(menu(.emptyAppleMusic, key: "external-key").showsExternalOverride)
        XCTAssertFalse(menu(.emptyAppleMusic, key: nil).showsExternalOverride)
        XCTAssertFalse(menu(.emptyLocal, key: nil).showsMusicEnrichment)
        XCTAssertTrue(menu(.emptyLocal, key: nil, isEnriched: true).showsMusicEnrichment)
    }

    @MainActor
    func testSceneIdleTimerRearmsWithAnUnchangedDelay() async throws {
        let data = SkinSceneData()
        data.setPlaybackControlsIdleDelay(0.05)
        XCTAssertEqual(data.host["host.playbackControlsIdle"]?.isTruthy, false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(data.host["host.playbackControlsIdle"]?.isTruthy, true)

        // The first-entry bug: a rebuilt scene reported the same persisted delay
        // again and the old change-only guard refused to arm a new timer.
        data.setPlaybackControlsIdleDelay(0.05)
        XCTAssertEqual(data.host["host.playbackControlsIdle"]?.isTruthy, false)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(data.host["host.playbackControlsIdle"]?.isTruthy, true)
    }

    @MainActor
    func testParameterMigrationKeepsNonExperimentalZichaoSettings() throws {
        let suiteName = "SkinParameterMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let oldKey = "skin.authorParameters.user.zichao.fullscreen"
        let old: [String: SkinParameterValue] = [
            "font": .text("songti"),
            "tempo": .number(0.8),
            "dynPace": .boolean(false),
            "dynCamFastDur": .number(2.2),
        ]
        defaults.set(try JSONEncoder().encode(old), forKey: oldKey)

        let store = SkinParameterStore(defaults: defaults)
        let definitions = [
            SkinParameterDefinition(
                id: "font", title: "字体", defaultValue: .text("yisong"),
                control: .choice([.init(id: "songti", title: "宋体"), .init(id: "yisong", title: "意宋")])
            ),
            SkinParameterDefinition(id: "tempo", title: "节奏", defaultValue: .number(0.5), control: .range(min: 0, max: 1, step: 0.05)),
            SkinParameterDefinition(id: "dynPace", title: "动态换行时长", defaultValue: .boolean(true), control: .toggle),
            SkinParameterDefinition(id: "dynCamFastDur", title: "快行镜头时长", defaultValue: .number(1.1), control: .range(min: 0.4, max: 2, step: 0.05)),
        ]
        let values = store.values(skinID: "user.zichao", surface: .fullscreen, definitions: definitions)
        XCTAssertEqual(values["font"], .text("songti"))
        XCTAssertEqual(values["tempo"], .number(0.8))
        XCTAssertEqual(values["dynPace"], .boolean(false))
        XCTAssertEqual(values["dynCamFastDur"], .number(1.1), "experimental values retire with the migration")
        XCTAssertNil(defaults.data(forKey: oldKey))
    }

    private func decode(_ json: String) throws -> SkinFullscreenCapabilities {
        try JSONDecoder().decode(SkinFullscreenCapabilities.self, from: Data(json.utf8))
    }
}

final class SkinGPUCanvasTests: XCTestCase {
    @MainActor
    private func compile(_ children: String) throws -> SkinCompiledSceneNode {
        let document = try JSONDecoder().decode(SkinSceneV2Document.self, from: Data("{\"root\":{\"type\":\"layer\",\"children\":[\(children)]}}".utf8))
        return try SkinSceneCompiler.compile(document).root
    }

    private static let gpu = ##""type":"layer","render":"gpu","children":[{"type":"shape","color":"#FFFFFF"}]"##

    @MainActor
    private static var context: SkinContext {
        SkinContext(
            track: nil, playback: .init(isPlaying: false),
            theme: .init(accentColor: .red, colorScheme: .light, artworkAccentColor: nil, artworkPalette: [],
                         artworkAverageColor: nil, artBackgroundIsUltraDark: false, spectrumArtworkColors: [], spectrumUsesDarkForeground: false),
            motionTokens: .standard, motionPolicy: .full, windowSize: .zero, contentBounds: .zero,
            fullscreenScale: 1, lyricsVisible: false, presentationMode: .nowPlaying, fullscreenHostMode: .none)
    }

    /// 字潮's backdrop, vignette, accents and lyrics are one group, past the watcher between them.
    @MainActor
    func testShippedLyricSkinSharesOneCanvas() throws {
        let catalog = SkinCatalog(skins: [])
        NativeSkinComponents.register(in: catalog.components)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        SkinPackageStore(catalog: catalog, root: root).loadShipped()
        let skin = try XCTUnwrap(catalog.registeredSkin(for: "user.zichao") as? PackagedSkin)
        for scene in skin.programs.values {
            let entries = scene.root.canvasPlan.entries.sorted { $0.key < $1.key }.map(\.value)
            XCTAssertEqual(entries.compactMap { $0.node.id.split(separator: ":").last.map(String.init) }, ["backdrop", "vignette", "accents", "lyrics"])
            XCTAssertEqual(entries.map(\.wrapsShape), [false, true, false, false])
            XCTAssertEqual(entries.map(\.order), [0, 1, 2, 3])
            XCTAssertEqual(Set(entries.map(\.group)), [0])
        }
    }

    @MainActor
    func testOnlyLayersTheCanvasCanDrawAreShared() throws {
        let a = "{\"id\":\"a\",\(Self.gpu)}", b = "{\"id\":\"b\",\(Self.gpu)}"
        func shared(_ children: String) throws -> Int { try compile(children).canvasPlan.entries.count }
        XCTAssertEqual(try shared("\(a),\(b)"), 2)
        XCTAssertEqual(try shared(a), 0)
        // Something SwiftUI draws between them keeps its place in the order.
        XCTAssertEqual(try shared("\(a),{\"type\":\"text\",\"text\":\"x\"},\(b)"), 0)
        // What SwiftUI does to a layer's view would miss a canvas elsewhere.
        XCTAssertEqual(try shared("\(a),{\"id\":\"b\",\"blendMode\":\"screen\",\(Self.gpu)}"), 0)
        XCTAssertEqual(try shared("\(a),{\"id\":\"b\",\"zIndex\":2,\(Self.gpu)}"), 0)
        XCTAssertEqual(try shared("\(a),{\"id\":\"b\",\"enter\":{\"type\":\"fade+scale\"},\(Self.gpu)}"), 0)
        // A gradient with nothing above it stays SwiftUI's.
        XCTAssertEqual(try shared("\(a),\(b),{\"type\":\"gradient\",\"hitTesting\":false,\"colors\":[\"#000000\",\"#FFFFFF\"]}"), 2)
    }

    /// Drawing the layers into one target gives what the window server made of separate ones.
    @MainActor
    func testSharedPassMatchesSeparateLayers() throws {
        let renderer = try XCTUnwrap(SkinGPURenderer.shared), presenter = renderer.makePresenter()
        let width = 96, height = 64
        func surface(_ seed: UInt64, opaque: Bool, scale: Int) throws -> MTLTexture {
            let w = width / scale, h = height / scale
            let texture = try target(renderer.device, width: w, height: h)
            var state = seed
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            for pixel in 0..<(w * h) {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                let alpha = opaque ? 255 : Int(state >> 56)
                for c in 0..<3 { bytes[pixel * 4 + c] = UInt8(Int((state >> (20 + 9 * UInt64(c))) & 255) * alpha / 255) }
                bytes[pixel * 4 + 3] = UInt8(alpha)
            }
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: bytes, bytesPerRow: w * 4)
            return texture
        }
        let part = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        var frames = [
            SkinGPUPresentation(surface: try surface(1, opaque: true, scale: 2), grain: 0.08, time: 3),
            SkinGPUPresentation(surface: try surface(2, opaque: false, scale: 2), viewport: part),
            SkinGPUPresentation(surface: try surface(3, opaque: false, scale: 1), grain: 0.05, time: 3),
        ]
        var expected = [Double](repeating: 0, count: width * height * 4)
        for frame in frames {
            let single = try pixels([frame], shared: false, presenter: presenter, device: renderer.device, width: width, height: height)
            for pixel in 0..<(width * height) {
                let alpha = Double(single[pixel * 4 + 3]) / 255
                for c in 0..<4 { expected[pixel * 4 + c] = Double(single[pixel * 4 + c]) + expected[pixel * 4 + c] * (1 - alpha) }
            }
        }
        let shared = try pixels(frames, shared: true, presenter: presenter, device: renderer.device, width: width, height: height)
        let worst = zip(shared, expected).map { abs(Double($0) - $1) }.max() ?? 255
        // The shared pass composites all layers in float and dithers once at the end, while the
        // separate-layer reference writes, quantizes and dithers each layer before the next one.
        // With three layers that difference can exceed two 8-bit steps (2.10 here).
        XCTAssertLessThanOrEqual(worst, 3)

        // A layer still fading in counts for its share.
        frames = [SkinGPUPresentation(surface: try surface(1, opaque: true, scale: 1), opacity: 0.5)]
        let faded = try pixels(frames, shared: true, presenter: presenter, device: renderer.device, width: width, height: height)
        XCTAssertEqual(Double(faded[3]), 127.5, accuracy: 1)
    }

    /// The vignette drawn as a GPU layer looks like the SwiftUI gradient it stands in for, at the
    /// size its frame was written for.
    @MainActor
    func testWrappedGradientMatchesSwiftUI() throws {
        let root = try compile("""
        {"id":"a","frame":{"x":0,"y":0,"anchor":"topLeading","width":"100%","height":"100%"},\(Self.gpu)},
        {"id":"v","type":"gradient","mode":"elliptical","hitTesting":false,"radius":0.71,"opacity":0.8,
         "frame":{"x":"50%","y":"50%","width":"100%","height":"100%"},
         "stops":[{"color":"#00000000","at":0},{"color":"=alpha(#000000, 0.23)","at":0.48},{"color":"=alpha(#000000, 0.86)","at":1}]},
        {"id":"b",\(Self.gpu)}
        """)
        let entry = try XCTUnwrap(root.canvasPlan.entries[1])
        XCTAssertTrue(entry.wrapsShape)
        let renderer = try XCTUnwrap(SkinGPURenderer.shared)
        let content = CGSize(width: 320, height: 180), size = CGSize(width: 320, height: 200)
        let data = SkinSceneData()
        let snapshot = SkinSceneSnapshot(context: Self.context)
        let model = SkinGPULayerModel()
        model.inputs = SkinGPULayerInputs(
            node: entry.node, data: data, size: size, locals: [:], live: nil, motionTokens: .standard, moves: true, playing: false, active: true,
            renderScale: 1, resolution: 0.5, frameRate: 0, grain: 0, grainRate: 24, cameraStill: { _, _ in true }, contentSize: content,
            metricsID: "test", snapshot: snapshot)
        let frame = try XCTUnwrap(model.frame(at: 1, size: size, pointScale: 1, camera: nil))
        let scene = model.scene(at: 1, size: size, camera: nil, pixelsPerPoint: 0.5)
        XCTAssertEqual(scene.items.count, 1)
        let drawn = try XCTUnwrap(renderer.draw(scene, frame: frame, lens: nil,
                                                targets: .init(surface: try target(renderer.device, width: 160, height: 100), scratch: [])))
        let pixels = try pixels([SkinGPUPresentation(surface: drawn)], shared: true, presenter: renderer.makePresenter(), device: renderer.device,
                                width: 320, height: 200)
        let view = EllipticalGradient(stops: [.init(color: .black.opacity(0), location: 0), .init(color: .black.opacity(0.23), location: 0.48),
                                              .init(color: .black.opacity(0.86), location: 1)],
                                      center: .center, startRadiusFraction: 0, endRadiusFraction: 0.71)
            .opacity(0.8).frame(width: content.width, height: content.height)
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(ImageRenderer(content: view).cgImage))
        for (x, y) in [(160, 90), (20, 90), (160, 8), (300, 170), (80, 40), (4, 4)] {
            let gpu = Double(pixels[(y * 320 + x) * 4 + 3]) / 255
            let swiftUI = Double(try XCTUnwrap(image.colorAt(x: x, y: y)).alphaComponent)
            XCTAssertEqual(gpu, swiftUI, accuracy: 0.012, "at \(x), \(y)")
        }
        XCTAssertEqual(pixels[(195 * 320 + 160) * 4 + 3], 0, "Nothing below the gradient's own frame")
    }

    private func target(_ device: MTLDevice, width: Int, height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        return try XCTUnwrap(device.makeTexture(descriptor: descriptor))
    }

    @MainActor
    private func pixels(_ frames: [SkinGPUPresentation], shared: Bool, presenter: SkinGPUPresenter, device: MTLDevice, width: Int, height: Int) throws -> [UInt8] {
        let output = try target(device, width: width, height: height)
        let buffer = try XCTUnwrap(presenter.makeCommandBuffer())
        presenter.encode(frames, shared: shared, into: output, buffer: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        output.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }
}
