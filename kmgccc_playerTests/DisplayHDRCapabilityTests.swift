import XCTest
@testable import kmgccc_player
@testable import MuciColor

@MainActor
final class DisplayHDRCapabilityTests: XCTestCase {
    func testCTA861PQMetadataIsRecognized() {
        XCTAssertNotNil(DisplayHDRCapability.hdrDeclaration(inEDID: makeEDID(eotfFlags: 0x04)))
        XCTAssertNotNil(DisplayHDRCapability.hdrDeclaration(inEDID: makeEDID(eotfFlags: 0x08)))
    }

    func testSDRMetadataAndInvalidChecksumAreRejected() {
        XCTAssertNil(DisplayHDRCapability.hdrDeclaration(inEDID: makeEDID(eotfFlags: 0x01)))

        var invalid = makeEDID(eotfFlags: 0x04)
        invalid[255] ^= 0x01
        XCTAssertNil(DisplayHDRCapability.hdrDeclaration(inEDID: invalid))
    }

    func testExternalDisplayNeedsXDRClassPeakLuminance() {
        func qualifies(peakCode: UInt8, isBuiltIn: Bool = false) -> Bool {
            DisplayHDRCapability.isXDRClass(
                DisplayHDRCapability.hdrDeclaration(
                    inEDID: makeEDID(eotfFlags: 0x04, peakCode: peakCode)
                ),
                isBuiltIn: isBuiltIn
            )
        }

        XCTAssertFalse(qualifies(peakCode: 0)) // Peak left out.
        XCTAssertFalse(qualifies(peakCode: 96)) // 400 nits.
        XCTAssertTrue(qualifies(peakCode: 138)) // 993 nits, how EDID stores 1000.
        XCTAssertTrue(qualifies(peakCode: 0, isBuiltIn: true))
        XCTAssertFalse(DisplayHDRCapability.isXDRClass(nil, isBuiltIn: true))
    }

    func testRegistryAttributesReadFixedPointLuminance() {
        let monitor: [String: Any] = [
            "SupportsPQEOTF": true,
            "Luminance": ["Max": 400 * 65536]
        ]
        XCTAssertEqual(
            DisplayHDRCapability.hdrDeclaration(inAttributes: monitor),
            HDRDisplayDeclaration(peakLuminance: 400)
        )
        XCTAssertNil(DisplayHDRCapability.hdrDeclaration(inAttributes: ["SupportsPQEOTF": false]))
    }

    func testHDRAndEDRAllowHighlightWhileSDRDisablesIt() {
        XCTAssertFalse(HDRDisplayInfo.unsupported.allowsHDRHighlight)

        let sdr = DisplayHDRCapability.evaluate(
            potentialEDR: 1,
            currentEDR: 1,
            referenceEDR: 0
        )
        XCTAssertEqual(sdr.capability, .sdr)
        XCTAssertFalse(sdr.allowsHDRHighlight)

        let edrOnly = DisplayHDRCapability.evaluate(
            potentialEDR: 2,
            currentEDR: 1,
            referenceEDR: 0
        )
        XCTAssertEqual(edrOnly.capability, .edrOnly)
        XCTAssertTrue(edrOnly.allowsHDRHighlight)

        let activeCurrentEDR = DisplayHDRCapability.evaluate(
            potentialEDR: 1,
            currentEDR: 1.5,
            referenceEDR: 0
        )
        XCTAssertEqual(activeCurrentEDR.capability, .edrOnly)
        XCTAssertTrue(activeCurrentEDR.allowsHDRHighlight)

        let referenceHDR = DisplayHDRCapability.evaluate(
            potentialEDR: 6,
            currentEDR: 1,
            referenceEDR: 2
        )
        XCTAssertEqual(referenceHDR.capability, .trueHDR)
        XCTAssertTrue(referenceHDR.allowsHDRHighlight)

        let trueHDR = HDRDisplayInfo(
            capability: .trueHDR,
            maximumPotentialEDR: 4,
            maximumCurrentEDR: 1,
            maximumReferenceEDR: 0,
            reason: "test"
        )
        XCTAssertTrue(trueHDR.allowsHDRHighlight)
    }

    private func makeEDID(eotfFlags: UInt8, peakCode: UInt8 = 0) -> [UInt8] {
        var base = [UInt8](repeating: 0, count: 128)
        base[126] = 1
        applyChecksum(to: &base)

        var extensionBlock = [UInt8](repeating: 0, count: 128)
        extensionBlock[0] = 0x02 // CTA-861 extension
        extensionBlock[1] = 0x03
        // Data block collection runs from byte 4 to byte 126.
        extensionBlock[2] = 0
        // Extended data block, length 4, HDR Static Metadata Data Block.
        extensionBlock[4] = 0xE4
        extensionBlock[5] = 0x06
        extensionBlock[6] = eotfFlags
        extensionBlock[7] = 0
        extensionBlock[8] = peakCode
        applyChecksum(to: &extensionBlock)
        return base + extensionBlock
    }

    private func applyChecksum(to block: inout [UInt8]) {
        let sum = block[0..<127].reduce(0) { partial, byte in
            (partial + Int(byte)) & 0xFF
        }
        block[127] = UInt8((256 - sum) & 0xFF)
    }
}
