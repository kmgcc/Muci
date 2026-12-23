//
//  LibraryNormalizationRegressionTests.swift
//  myPlayer2
//
//  Standalone regression checks for splitting artists and recognizing
//  placeholder names. Album grouping is tested in MuciLibraryStore.
//  Run with:
//    Tests/run_library_normalization_regression.sh
//

import Foundation

// Logging shim so LibraryNormalization.swift compiles outside the app target.
enum LogCategory {
    case library
}

enum Log {
    static func error(_ message: @autoclosure () -> String, category: LogCategory) {}
}

@main
struct LibraryNormalizationRegressionTests {
    static func main() {
        expectComponents("福梦, Marz23", ["福梦", "Marz23"])
        expectComponents("吴青峰, AURORA", ["吴青峰", "AURORA"])

        expectComponents("福梦, 福梦", ["福梦"])
        expectComponents("AC/DC", ["AC/DC"])
        expectComponents(nil, [LibraryNormalization.unknownArtist])

        for name in ["", "Unknown Artist", LibraryNormalization.unknownArtist] {
            expect(LibraryNormalization.isUnknownArtist(name), "Expected \"\(name)\" to count as no artist")
        }
        for name in ["", "Unknown Album", LibraryNormalization.unknownAlbum] {
            expect(LibraryNormalization.isUnknownAlbum(name), "Expected \"\(name)\" to count as no album")
            expect(LibraryNormalization.displayAlbum(name).isEmpty, "Expected \"\(name)\" to show no album")
        }
        expect(!LibraryNormalization.isUnknownArtist("Marz23"), "Expected a real artist to stay known")
        expect(!LibraryNormalization.isUnknownAlbum("Greatest Hits"), "Expected a real album to stay known")
        expect(
            LibraryNormalization.normalizedAlbumKey(album: " Greatest  Hits ") == LibraryNormalization.normalizedAlbumKey(album: "greatest hits"),
            "Expected case and spacing to leave the album key unchanged"
        )
        print("LibraryNormalizationRegressionTests passed")
    }

    private static func expectComponents(_ value: String?, _ expected: [String]) {
        let actual = LibraryNormalization.artistComponents(value).map { $0.displayName }
        expect(actual == expected, "Expected \(value ?? "nil") to split as \(expected), got \(actual)")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        guard !condition else { return }
        fputs("FAIL: \(message)\n", stderr)
        Foundation.exit(1)
    }
}
