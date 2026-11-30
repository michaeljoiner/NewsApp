import XCTest
@testable import NewsApp

@MainActor
final class SettingsStoreTests: XCTestCase {
    private let sizeKeys = [
        "readerFontSize",
        "typeScale",
        "feedTitleSize",
        "feedSubtitleSize",
        "articleTitleSize",
        "articleSummarySize",
        "articleMetaSize",
    ]

    func testApplyingEveryLookPreservesUserTextSizes() {
        let defaults = UserDefaults.standard
        let previousValues = Dictionary(uniqueKeysWithValues: sizeKeys.map { ($0, defaults.object(forKey: $0)) })
        defer {
            for (key, value) in previousValues {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }

        let settings = SettingsStore()
        settings.readerFontSize = 23
        settings.typeScale = 1.25
        settings.feedTitleSize = 15
        settings.feedSubtitleSize = 12.5
        settings.articleTitleSize = 18
        settings.articleSummarySize = 14.5
        settings.articleMetaSize = 12

        for look in StyleLook.allCases {
            settings.applyLook(look)

            XCTAssertEqual(settings.readerFontSize, 23, "\(look.label) changed reader size")
            XCTAssertEqual(settings.typeScale, 1.25, "\(look.label) changed global text scale")
            XCTAssertEqual(settings.feedTitleSize, 15, "\(look.label) changed feed title size")
            XCTAssertEqual(settings.feedSubtitleSize, 12.5, "\(look.label) changed feed subtitle size")
            XCTAssertEqual(settings.articleTitleSize, 18, "\(look.label) changed article title size")
            XCTAssertEqual(settings.articleSummarySize, 14.5, "\(look.label) changed summary size")
            XCTAssertEqual(settings.articleMetaSize, 12, "\(look.label) changed metadata size")
        }
    }

    func testApplyingEveryTypographyPresetPreservesUserTextSizes() {
        let defaults = UserDefaults.standard
        let previousValues = Dictionary(uniqueKeysWithValues: sizeKeys.map { ($0, defaults.object(forKey: $0)) })
        defer {
            for (key, value) in previousValues {
                if let value {
                    defaults.set(value, forKey: key)
                } else {
                    defaults.removeObject(forKey: key)
                }
            }
        }

        let settings = SettingsStore()
        settings.readerFontSize = 22
        settings.typeScale = 1.3
        settings.feedTitleSize = 14.5
        settings.feedSubtitleSize = 12
        settings.articleTitleSize = 18.5
        settings.articleSummarySize = 14
        settings.articleMetaSize = 11.5

        for preset in TypographyPreset.allCases {
            settings.applyPreset(preset)

            XCTAssertEqual(settings.readerFontSize, 22, "\(preset.label) changed reader size")
            XCTAssertEqual(settings.typeScale, 1.3, "\(preset.label) changed global text scale")
            XCTAssertEqual(settings.feedTitleSize, 14.5, "\(preset.label) changed feed title size")
            XCTAssertEqual(settings.feedSubtitleSize, 12, "\(preset.label) changed feed subtitle size")
            XCTAssertEqual(settings.articleTitleSize, 18.5, "\(preset.label) changed article title size")
            XCTAssertEqual(settings.articleSummarySize, 14, "\(preset.label) changed summary size")
            XCTAssertEqual(settings.articleMetaSize, 11.5, "\(preset.label) changed metadata size")
        }
    }
}
