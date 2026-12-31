import SwiftUI

public struct SkinPackageManifest: Codable {
    var formatVersion = 2
    var hostAPIVersion = 2
    var version = "1.0.0"
    public var descriptor: SkinDescriptor
    /// The optional native preset supplies the existing artwork/background and settings adapters.
    var nativePreset: String?
    public var scene: SkinSceneDocument?
    var parameters: [SkinParameterDefinition] = []
    var sceneV2: SkinSceneV2Document?
    var scenePath: String?
    var scenes: [String: SkinSceneV2Document] = [:]
    var requires: [String] = []
    var uses: [String] = []
    public var fonts: [String] = []
    /// Named expressions shared by every scene, used as `let.name`.
    var lets: [String: String] = [:]
    /// Named style definitions shared by every scene and applied via node `style`.
    var styles: [String: SkinParameterValue] = [:]
    /// The author's display name; shown only when `sidebar.showsAuthor` asks for it.
    public var author: String?
    /// The side strip on this skin's selection card; absent means no strip.
    var sidebar: SkinCardSidebar?
    /// The author's square card picture; without one the card draws the scene's silhouette.
    public var preview: SkinPackagePreview?

    public nonisolated init(
        formatVersion: Int = 2,
        hostAPIVersion: Int = 2,
        version: String = "1.0.0",
        descriptor: SkinDescriptor,
        nativePreset: String? = nil,
        scene: SkinSceneDocument? = nil,
        parameters: [SkinParameterDefinition] = [],
        sceneV2: SkinSceneV2Document? = nil,
        scenePath: String? = nil,
        scenes: [String: SkinSceneV2Document] = [:],
        requires: [String] = [],
        uses: [String] = [],
        fonts: [String] = [],
        lets: [String: String] = [:],
        styles: [String: SkinParameterValue] = [:],
        author: String? = nil,
        sidebar: SkinCardSidebar? = nil,
        preview: SkinPackagePreview? = nil
    ) {
        self.formatVersion = formatVersion
        self.hostAPIVersion = hostAPIVersion
        self.version = version
        self.descriptor = descriptor
        self.nativePreset = nativePreset
        self.scene = scene
        self.parameters = parameters
        self.sceneV2 = sceneV2
        self.scenePath = scenePath
        self.scenes = scenes
        self.requires = requires
        self.uses = uses
        self.fonts = fonts
        self.lets = lets
        self.styles = styles
        self.author = author
        self.sidebar = sidebar
        self.preview = preview
    }
}

/// A square picture for the selection card, with an optional dark-appearance version.
/// Written as a path, or as `{"image": path, "dark": path, "themed": true}`.
///
/// A themed picture is a three-colour template: pure red, green and blue stand for the theme's
/// accent, foreground and a quiet neutral, and the card repaints them in the current theme. Opacity and
/// overlaps blend between the roles.
public struct SkinPackagePreview: Codable, Equatable {
    static let fileExtensions: Set<String> = ["png", "jpg", "jpeg", "heic"]

    public var image: String
    public var dark: String?
    public var themed = false

    private enum CodingKeys: String, CodingKey { case image, dark, themed }

    init(image: String, dark: String? = nil, themed: Bool = false) {
        self.image = image
        self.dark = dark
        self.themed = themed
    }

    public init(from decoder: any Decoder) throws {
        if let path = try? decoder.singleValueContainer().decode(String.self) {
            image = path
            return
        }
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        image = try keys.decode(String.self, forKey: .image)
        dark = try keys.decodeIfPresent(String.self, forKey: .dark)
        themed = try keys.decodeIfPresent(Bool.self, forKey: .themed) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        if dark == nil, !themed {
            var single = encoder.singleValueContainer()
            try single.encode(image)
            return
        }
        var keys = encoder.container(keyedBy: CodingKeys.self)
        try keys.encode(image, forKey: .image)
        try keys.encodeIfPresent(dark, forKey: .dark)
        if themed { try keys.encode(true, forKey: .themed) }
    }

    var paths: [String] { [image] + (dark.map { [$0] } ?? []) }
}

/// Author-controlled side strip on a skin's selection card: a short label such as "beta"
/// at the top and, if the author opts in, their name at the bottom, written "-by name" by default.
public struct SkinCardSidebar: Codable, Equatable {
    static let authorPrefix = "-by "

    var visible = true
    var label: String?
    var showsAuthor = false
    var showsAuthorPrefix = true

    private enum CodingKeys: String, CodingKey { case visible, label, showsAuthor, showsAuthorPrefix }

    init(visible: Bool = true, label: String? = nil, showsAuthor: Bool = false, showsAuthorPrefix: Bool = true) {
        self.visible = visible
        self.label = label
        self.showsAuthor = showsAuthor
        self.showsAuthorPrefix = showsAuthorPrefix
    }

    public init(from decoder: any Decoder) throws {
        let keys = try decoder.container(keyedBy: CodingKeys.self)
        visible = try keys.decodeIfPresent(Bool.self, forKey: .visible) ?? true
        label = try keys.decodeIfPresent(String.self, forKey: .label)
        showsAuthor = try keys.decodeIfPresent(Bool.self, forKey: .showsAuthor) ?? false
        showsAuthorPrefix = try keys.decodeIfPresent(Bool.self, forKey: .showsAuthorPrefix) ?? true
    }
}

public enum SkinPackageOrigin {
    /// Shipped with the App. A package directory inside the App bundle, or nil for a native preset.
    case bundled(URL?)
    case installed(URL)
    case development(URL)

    /// Where the package's relative paths resolve.
    public var resourceRoot: URL? {
        switch self {
        case .bundled(let directory): directory ?? Bundle.main.resourceURL
        case .installed(let url), .development(let url): url
        }
    }

    /// The package folder on disk; nil for a native preset.
    public var packageDirectory: URL? {
        switch self {
        case .bundled(let directory): directory
        case .installed(let url), .development(let url): url
        }
    }

    /// A package directory shipped inside the App.
    var isShippedPackage: Bool {
        if case .bundled(let directory) = self { return directory != nil }
        return false
    }

    /// Precedence among packages sharing one skin ID: shipped, then imported, then a linked
    /// development folder. Native presets have none and are never replaced.
    var precedence: Int? {
        switch self {
        case .bundled(let directory): directory == nil ? nil : 0
        case .installed: 1
        case .development: 2
        }
    }
}

/// A skin's compiled scenes, keyed by surface or `default`. Shipped packages compile a
/// scene when it is first needed; every other origin compiles while it is validated.
@MainActor
public final class SkinPrograms {
    let keys: Set<String>
    private var compiled: [String: SkinSceneProgram]
    private let compile: (String) -> SkinSceneProgram?

    init(_ programs: [String: SkinSceneProgram]) {
        keys = Set(programs.keys)
        compiled = programs
        compile = { _ in nil }
    }

    init(keys: Set<String>, compile: @escaping (String) -> SkinSceneProgram?) {
        self.keys = keys
        compiled = [:]
        self.compile = compile
    }

    var isCompiled: Bool { !compiled.isEmpty }
    var all: [String: SkinSceneProgram] {
        keys.reduce(into: [:]) { $0[$1] = program(key: $1) }
    }

    public func program(for surface: SkinSurface) -> SkinSceneProgram? {
        program(key: keys.contains(surface.rawValue) ? surface.rawValue : "default")
    }

    private func program(key: String) -> SkinSceneProgram? {
        if let program = compiled[key] { return program }
        guard keys.contains(key), let program = compile(key) else { return nil }
        compiled[key] = program
        return program
    }
}

/// Built-in and imported definitions use the same adapter; origin only controls management.
public struct PackagedSkin: NowPlayingSkin {
    public let manifest: SkinPackageManifest
    public let origin: SkinPackageOrigin
    let renderer: (any NowPlayingSkin)?
    public let scenes: SkinPrograms

    init(manifest: SkinPackageManifest, origin: SkinPackageOrigin, renderer: (any NowPlayingSkin)?, scenes: SkinPrograms) {
        self.manifest = manifest
        self.origin = origin
        self.renderer = renderer
        self.scenes = scenes
    }

    init(manifest: SkinPackageManifest, origin: SkinPackageOrigin, renderer: (any NowPlayingSkin)?,
         programs: [String: SkinSceneProgram] = [:]) {
        self.init(manifest: manifest, origin: origin, renderer: renderer, scenes: SkinPrograms(programs))
    }

    /// Every scene, compiling the ones not used yet.
    public var programs: [String: SkinSceneProgram] { scenes.all }

    /// Package folders (shipped, imported or linked) can be exported, reloaded and revealed.
    public var isExportable: Bool { origin.packageDirectory != nil }

    public var descriptor: SkinDescriptor { manifest.descriptor }
    /// Components the compiled scenes mount; settings show the host options these rely on.
    var sceneComponents: Set<String> {
        programs.values.reduce(into: Set<String>()) { $0.formUnion($1.root.componentNames) }
    }
    /// Components of the fullscreen program only. `sceneComponents` unions
    /// every surface, so a window-only Mini Player must not enable fullscreen
    /// material or auto-hide options.
    var fullscreenSceneComponents: Set<String> {
        guard let program = scenes.program(for: .fullscreen) else { return [] }
        return program.root.componentNames
    }
    var lyricsUserSettings: Set<String>? {
        programs.values.lazy.compactMap(\.root.lyricsUserSettings).first
    }
    /// Whether this surface's compiled scene mounts the native lyric surface; nil without one.
    public func sceneMountsNativeLyrics(on surface: SkinSurface) -> Bool? {
        guard let program = scenes.program(for: surface) else { return nil }
        return !program.root.componentNames.isDisjoint(with: ["lyrics.native", "lyrics.panel"])
    }
    /// Whether this surface's compiled scene reads the lyric document or timeline; nil without one.
    func sceneReadsLyrics(on surface: SkinSurface) -> Bool? {
        guard let program = scenes.program(for: surface) else { return nil }
        return !program.domains.isDisjoint(with: [.lyrics, .lyricsTimeline])
    }
    public var scene: SkinScene? {
        guard !scenes.keys.isEmpty else { return manifest.scene?.scene ?? renderer?.scene }
        return SkinScene { snapshot, viewport, components in
            if let program = scenes.program(for: viewport.surface) {
                SkinSceneV2View(program: program, snapshot: snapshot, viewport: viewport, components: components)
            }
        }
    }
    public var parameterDefinitions: [SkinParameterDefinition] { manifest.parameters }

    public func makeBackground(context: SkinContext) -> AnyView {
        renderer?.makeBackground(context: context) ?? AnyView(UnifiedNowPlayingBackground(context: context))
    }

    public func makeArtwork(context: SkinContext) -> AnyView {
        renderer?.makeArtwork(context: context) ?? AnyView(SkinArtworkComponent(snapshot: .init(context: context)))
    }

    public func makeOverlay(context: SkinContext) -> AnyView? { renderer?.makeOverlay(context: context) }
    public var settingsView: AnyView? { renderer?.settingsView }
    public var fullscreenSettingsView: AnyView? { renderer?.fullscreenSettingsView }
    public func releaseCachedResources() async { await renderer?.releaseCachedResources() }
}
