import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

final class ReaderMediaIdentityTests: XCTestCase {
    func testDeduplicatesClearRenditionQueryVariants() throws {
        let small = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?id=one&w=320&q=70"))
        let large = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?q=95&id=one&width=1600&format=webp"))

        XCTAssertEqual(ReaderMediaRepair.identityKey(for: small), ReaderMediaRepair.identityKey(for: large))
    }

    func testUnwrapsExplicitSourceURLFromKnownQueryParametersAcrossDomains() throws {
        let source = try XCTUnwrap(URL(string: "https://media.publisher.test/photos/lead.jpg?id=story-42&edition=annotated"))
        let wrappers = [
            "https://images.proxy-one.test/resize?url=https%3A%2F%2Fmedia.publisher.test%2Fphotos%2Flead.jpg%3Fid%3Dstory-42%26edition%3Dannotated&w=1200",
            "https://cdn.proxy-two.test/fetch?image_url=https%253A%252F%252Fmedia.publisher.test%252Fphotos%252Flead.jpg%253Fid%253Dstory-42%2526edition%253Dannotated"
        ]

        for wrapper in wrappers {
            XCTAssertEqual(ReaderMediaRepair.identityKey(for: try XCTUnwrap(URL(string: wrapper))),
                           ReaderMediaRepair.identityKey(for: source))
        }
    }

    func testUnwrapsEncodedSourceURLFromProxyPathAcrossDomains() throws {
        let source = try XCTUnwrap(URL(string: "https://assets.publisher.test/a/b/photo.webp?asset=abc-123&caption=launch"))
        let encoded = source.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        let twiceEncoded = encoded.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!

        for wrapper in [
            "https://proxy.example/width/900/\(encoded)",
            "https://another-proxy.example/render/\(twiceEncoded)"
        ] {
            XCTAssertEqual(ReaderMediaRepair.identityKey(for: try XCTUnwrap(URL(string: wrapper))),
                           ReaderMediaRepair.identityKey(for: source))
        }
    }

    func testPreservesSourceIdentityQueriesAndAnnotatedVariants() throws {
        let base = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?id=one&caption=original"))
        let differentID = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?id=two&caption=original"))
        let differentCaption = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?id=one&caption=annotated"))
        let differentCrop = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?id=one&caption=original&crop=faces"))
        let keys = [base, differentID, differentCaption, differentCrop].map(ReaderMediaRepair.identityKey)

        XCTAssertEqual(Set(keys).count, keys.count)
    }

    func testDeduplicatesBooleanCropOnlyWhenDimensionsMakeItARendition() throws {
        let original = try XCTUnwrap(URL(string: "https://media.example/article/photo.jpg"))
        let widthHeightCrop = try XCTUnwrap(URL(string: "https://media.example/article/photo.jpg?w=1409&h=793&crop=1"))
        let resizeCrop = try XCTUnwrap(URL(string: "https://other.example/photo.jpg?resize=150,84&crop=true"))
        let otherOriginal = try XCTUnwrap(URL(string: "https://other.example/photo.jpg"))

        XCTAssertEqual(ReaderMediaRepair.identityKey(for: widthHeightCrop), ReaderMediaRepair.identityKey(for: original))
        XCTAssertEqual(ReaderMediaRepair.identityKey(for: resizeCrop), ReaderMediaRepair.identityKey(for: otherOriginal))
    }

    func testPreservesCropWithoutDimensionsAndExplicitCropInstructions() throws {
        let original = try XCTUnwrap(URL(string: "https://media.example/photo.jpg"))
        let variants = [
            "https://media.example/photo.jpg?crop=1",
            "https://media.example/photo.jpg?w=800&h=600&crop=faces",
            "https://media.example/photo.jpg?w=800&h=600&crop=focalpoint&fp-x=.25",
            "https://media.example/photo.jpg?w=800&h=600&crop=10,20,300,200"
        ].compactMap(URL.init(string:))

        for transformed in variants {
            XCTAssertNotEqual(ReaderMediaRepair.identityKey(for: transformed), ReaderMediaRepair.identityKey(for: original))
        }
    }

    func testLargestCandidateAllowsCommaInResizeQueryValue() {
        let srcset = "https://img.example/photo.jpg?resize=150,84 150w, https://img.example/photo.jpg?resize=1200,675 1200w"

        XCTAssertEqual(ReaderMediaRepair.largestCandidate(srcset),
                       "https://img.example/photo.jpg?resize=1200,675")
    }

    func testLargestCandidateHandlesEmptyDescriptorlessAndMalformedSets() {
        XCTAssertNil(ReaderMediaRepair.largestCandidate(""))
        XCTAssertEqual(ReaderMediaRepair.largestCandidate("https://img.example/photo.jpg"),
                       "https://img.example/photo.jpg")
        XCTAssertNil(ReaderMediaRepair.largestCandidate("first.jpg nonsense, second.jpg also-bad"))
    }

    func testRejectsMalformedAndNonFiniteResizePairs() throws {
        let original = try XCTUnwrap(URL(string: "https://media.example/photo.jpg"))
        for value in ["1,,2", "inf,200", "NaN,200", "0,200", "200,-1"] {
            let encoded = value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
            let variant = try XCTUnwrap(URL(string: "https://media.example/photo.jpg?resize=\(encoded)"))
            XCTAssertNotEqual(ReaderMediaRepair.identityKey(for: variant),
                              ReaderMediaRepair.identityKey(for: original), value)
        }
    }

    func testSanitizedBodyPreservesOrdinaryImageWithoutSrcset() throws {
        let base = try XCTUnwrap(URL(string: "https://media.example/story/"))
        let body = ReaderDocument.sanitizedBody(
            from: #"<figure><img src="ordinary.jpg"><figcaption>Ordinary caption</figcaption></figure>"#,
            baseURL: base,
            heroURL: nil
        )

        XCTAssertTrue(body.contains("https://media.example/story/ordinary.jpg"))
        XCTAssertTrue(body.contains("Ordinary caption"))
    }

    func testSanitizedBodyDropsRenditionOfHeroButKeepsDistinctCaptionedPhoto() throws {
        let hero = try XCTUnwrap(URL(string: "https://media.example/story/hero.jpg"))
        let html = """
        <figure><img src="https://media.example/story/hero.jpg?w=1409&amp;h=793&amp;crop=1"><figcaption>Repeated hero</figcaption></figure>
        <figure><img src="https://media.example/story/second.jpg?w=900&amp;h=600&amp;crop=1"><figcaption>Distinct photo caption</figcaption></figure>
        """

        let body = ReaderDocument.sanitizedBody(from: html, baseURL: hero, heroURL: hero)

        XCTAssertFalse(body.contains("hero.jpg"))
        // The hero's repeat leaves with its caption.
        XCTAssertFalse(body.contains("Repeated hero"))
        XCTAssertTrue(body.contains("second.jpg"))
        XCTAssertTrue(body.contains("Distinct photo caption"))
    }

    func testDoesNotUnwrapProxyWithMeaningfulOuterTransform() throws {
        let source = try XCTUnwrap(URL(string: "https://images.example/photo.jpg?id=one"))
        let plainWrapper = try XCTUnwrap(URL(string: "https://proxy.example/render?url=https%3A%2F%2Fimages.example%2Fphoto.jpg%3Fid%3Done&w=900"))
        let croppedWrapper = try XCTUnwrap(URL(string: "https://proxy.example/render?url=https%3A%2F%2Fimages.example%2Fphoto.jpg%3Fid%3Done&w=900&crop=faces"))
        let overlaidWrapper = try XCTUnwrap(URL(string: "https://proxy.example/render?url=https%3A%2F%2Fimages.example%2Fphoto.jpg%3Fid%3Done&text=Breaking"))

        XCTAssertEqual(ReaderMediaRepair.identityKey(for: plainWrapper), ReaderMediaRepair.identityKey(for: source))
        XCTAssertNotEqual(ReaderMediaRepair.identityKey(for: croppedWrapper), ReaderMediaRepair.identityKey(for: source))
        XCTAssertNotEqual(ReaderMediaRepair.identityKey(for: overlaidWrapper), ReaderMediaRepair.identityKey(for: source))
    }

    func testDoesNotDeduplicateDifferentHostsPathsOrBasenames() throws {
        let urls = [
            "https://one.example/news/shared.jpg",
            "https://two.example/news/shared.jpg",
            "https://one.example/archive/shared.jpg",
            "https://one.example/news/other.jpg"
        ].compactMap(URL.init(string:))

        XCTAssertEqual(Set(urls.map(ReaderMediaRepair.identityKey)).count, urls.count)
    }

    func testDoesNotUnwrapUnknownQueryParameter() throws {
        let wrapped = try XCTUnwrap(URL(string: "https://proxy.example/image?redirect=https%3A%2F%2Fpublisher.example%2Fphoto.jpg"))
        let source = try XCTUnwrap(URL(string: "https://publisher.example/photo.jpg"))

        XCTAssertNotEqual(ReaderMediaRepair.identityKey(for: wrapped), ReaderMediaRepair.identityKey(for: source))
    }
}
