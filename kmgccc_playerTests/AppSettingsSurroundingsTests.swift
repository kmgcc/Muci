import SwiftUI
import XCTest
@testable import kmgccc_player
@testable import MuciModels
@testable import MuciSkins
@testable import MuciTheme

/// A setting tells the App of its change inside the setter, once the value is
/// stored. Views that read other settings in response rely on that order.
@MainActor
final class AppSettingsSurroundingsTests: XCTestCase {
    private let settings = AppSettings.shared
    private var original: AppSettingsSurroundings!
    private var stored: [String: Any?] = [:]
    private static let keys = [
        "nowPlayingSkin", "followSystemAppearance", "manualAppearance",
        "lyricsShowTranslation", "lyricsShowRomanization",
    ]

    override func setUp() async throws {
        original = AppSettings.surroundings
        stored = [:]
        for key in Self.keys { stored[key] = UserDefaults.standard.object(forKey: key) }
    }

    override func tearDown() async throws {
        AppSettings.surroundings = original
        for (key, value) in stored {
            if let value { UserDefaults.standard.set(value, forKey: key) }
            else { UserDefaults.standard.removeObject(forKey: key) }
        }
        settings.applyAppearanceToAppAndWindows()
    }

    func testLyricLineChangeIsToldAtOnceAndOnlyWhenItChanges() {
        let translation = settings.lyricsShowTranslation
        let romanization = settings.lyricsShowRomanization
        var seen: [[Bool]] = []
        AppSettings.surroundings.lyricLineVisibilityChanged = { [settings] in
            seen.append([settings.lyricsShowTranslation, settings.lyricsShowRomanization])
        }
        settings.lyricsShowTranslation = !translation
        XCTAssertEqual(seen, [[!translation, romanization]])
        settings.lyricsShowRomanization = !romanization
        XCTAssertEqual(seen.last, [!translation, !romanization])
        settings.lyricsShowRomanization = !romanization
        XCTAssertEqual(seen.count, 2)
        settings.lyricsShowTranslation = translation
        settings.lyricsShowRomanization = romanization
        XCTAssertEqual(seen.count, 4)
    }

    func testSkinIsStoredWithItsEntryDefaultBeforeTheAppIsTold() {
        let previous = settings.selectedNowPlayingSkinID
        let entryKey = "tests.skinEntryDefault"
        defer { UserDefaults.standard.removeObject(forKey: entryKey) }
        AppSettings.surroundings.skinDefaults = { id in
            id == "tests.skin" ? .init(artworkScale: 1, maximumArtworkScale: 1, entryBooleanKey: entryKey) : nil
        }
        var seen: [String] = []
        AppSettings.surroundings.nowPlayingSkinChanged = { [settings] in
            XCTAssertTrue(UserDefaults.standard.bool(forKey: entryKey))
            seen.append(settings.selectedNowPlayingSkinID)
        }
        settings.selectedNowPlayingSkinID = "tests.skin"
        XCTAssertEqual(seen, ["tests.skin"])
        AppSettings.surroundings.nowPlayingSkinChanged = {}
        settings.selectedNowPlayingSkinID = previous
    }

    func testAppearanceReachesTheThemeBeforeApplyingReturns() {
        for mode in [AppSettings.ManualAppearance.dark, .light, .dark] {
            settings.followSystemAppearance = false
            settings.manualAppearance = mode
            settings.applyAppearanceToAppAndWindows()
            XCTAssertEqual(ThemeStore.shared.colorScheme, mode == .dark ? .dark : .light)
        }
    }

    func testWindowsAreDressedBeforeTheThemeIsTold() {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 10, height: 10), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderBack(nil)
        defer { window.close() }
        settings.followSystemAppearance = false
        settings.manualAppearance = .dark
        var seen: [NSAppearance.Name?] = []
        AppSettings.surroundings.appearanceApplied = { _ in seen.append(window.appearance?.name) }
        settings.applyAppearanceToAppAndWindows()
        XCTAssertEqual(seen, [.darkAqua])
    }

    func testSkinsAnswerWithTheirOwnValues() {
        XCTAssertEqual(AppSettings.surroundings.fullscreenSkinIDs(), SkinRegistry.fullscreenSkins.map(\.id))
        XCTAssertEqual(AppSettings.surroundings.fullscreenSkinID(), settings.fullscreen.skinID)
        XCTAssertNil(AppSettings.surroundings.skinDefaults("tests.missing"))
        let ids = Set((SkinRegistry.fullscreenSkins + SkinRegistry.nowPlayingSkins).map(\.id))
        XCTAssertFalse(ids.isEmpty)
        for id in ids {
            let descriptor = SkinRegistry.registeredDescriptor(for: id)
            XCTAssertEqual(FullscreenLyricsTypography.defaultValue(forFullscreenSkinID: id), descriptor?.fullscreenTypography ?? .defaultValue)
            XCTAssertEqual(AppSettings.defaultFullscreenDimmingIntensity(for: id), descriptor?.fullscreenDimming ?? 0.15)
            XCTAssertEqual(AppSettings.defaultArtworkScale(for: id), descriptor?.artwork.scale ?? 1.1)
            XCTAssertEqual(AppSettings.maxArtworkScale(for: id), descriptor?.artwork.maximumScale ?? 1.6)
            XCTAssertEqual(AppSettings.surroundings.skinDefaults(id)?.entryBooleanKey, descriptor?.legacy?.entryBooleanKey)
        }
    }
}
