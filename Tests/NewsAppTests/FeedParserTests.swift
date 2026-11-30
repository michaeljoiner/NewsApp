import XCTest
@testable import NewsApp

final class FeedParserTests: XCTestCase {
    func testParsesRSSDateWithNamedTimezoneAndImageEnclosure() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Example Feed</title>
            <item>
              <title>Example Story</title>
              <link>https://example.com/story</link>
              <guid>story-1</guid>
              <description><![CDATA[<p>Summary</p>]]></description>
              <pubDate>Mon, 11 May 2026 15:45:12 GMT</pubDate>
              <enclosure url="https://example.com/image.jpg" type="image/jpeg" />
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)

        XCTAssertEqual(result.title, "Example Feed")
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries.first?.externalID, "story-1")
        XCTAssertEqual(result.entries.first?.imageURL, "https://example.com/image.jpg")
        XCTAssertNotNil(result.entries.first?.publishedAt)
    }

    func testRSSNestedMetadataDoesNotOverwriteArticleTitle() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <title>The Keyword</title>
            <item>
              <title>Do more and have more fun with the next generation of Android in the car</title>
              <link>https://blog.google/products-and-platforms/platforms/android/android-in-cars-updates/</link>
              <media:content url="https://example.com/car.webp" medium="image" />
              <description><![CDATA[<img src="https://example.com/car.webp">Android Auto summary.]]></description>
              <pubDate>Tue, 12 May 2026 17:00:00 +0000</pubDate>
              <guid>https://blog.google/products-and-platforms/platforms/android/android-in-cars-updates/</guid>
              <og xmlns:og="http://ogp.me/ns#">
                <type>article</type>
                <title>Nested Open Graph title should not win</title>
              </og>
              <author xmlns:author="http://www.w3.org/2005/Atom">
                <name>Guemmy Kim</name>
                <title>Senior Director of Product &amp; User Experience</title>
                <department>Android for Cars</department>
              </author>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://blog.google/rss/")!)
        let entry = try XCTUnwrap(result.entries.first)

        XCTAssertEqual(result.title, "The Keyword")
        XCTAssertEqual(entry.title, "Do more and have more fun with the next generation of Android in the car")
        XCTAssertEqual(entry.author, "Guemmy Kim")
        XCTAssertEqual(entry.imageURL, "https://example.com/car.webp")
    }

    func testParsesJSONFeedAuthorsAndFractionalDates() throws {
        let json = """
        {
          "version": "https://jsonfeed.org/version/1.1",
          "title": "JSON Example",
          "items": [
            {
              "id": "json-1",
              "url": "https://example.com/json-1",
              "title": "JSON Story",
              "content_text": "Body",
              "authors": [{ "name": "Reporter" }],
              "date_published": "2026-05-11T15:45:12.123Z",
              "banner_image": "https://example.com/banner.jpg"
            }
          ]
        }
        """

        let result = try FeedParser().parse(data: Data(json.utf8), url: URL(string: "https://example.com/feed.json")!)

        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries.first?.author, "Reporter")
        XCTAssertEqual(result.entries.first?.imageURL, "https://example.com/banner.jpg")
        XCTAssertNotNil(result.entries.first?.publishedAt)
    }

    /// The JSON attempt is gated on the first meaningful byte being `{`; a
    /// UTF-8 BOM and leading whitespace must not defeat the detection.
    func testParsesJSONFeedWithLeadingBOMAndWhitespace() throws {
        let json = """
          {
          "version": "https://jsonfeed.org/version/1.1",
          "title": "JSON Example",
          "items": [
            { "id": "json-1", "url": "https://example.com/json-1", "title": "JSON Story" }
          ]
        }
        """
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("\n \t".utf8))
        data.append(Data(json.utf8))

        let result = try FeedParser().parse(data: data, url: URL(string: "https://example.com/feed.json")!)

        XCTAssertEqual(result.title, "JSON Example")
        XCTAssertEqual(result.entries.count, 1)
        XCTAssertEqual(result.entries.first?.externalID, "json-1")
    }

    /// XML payloads (with or without leading whitespace) must skip the JSON
    /// attempt and parse exactly as before.
    func testParsesXMLFeedWithLeadingWhitespace() throws {
        let xml = """


        <rss version="2.0">
          <channel>
            <title>Example Feed</title>
            <item>
              <title>Example Story</title>
              <guid>story-1</guid>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)

        XCTAssertEqual(result.title, "Example Feed")
        XCTAssertEqual(result.entries.first?.externalID, "story-1")
    }

    func testCleansEncodedEntitiesAndMarkupInTitles() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Wire &amp;amp; Cable News</title>
            <item>
              <title>Senate passes bill &amp;#8212; markets &lt;b&gt;rally&lt;/b&gt; on the news&amp;#8230;</title>
              <link>https://example.com/a</link>
              <guid>a</guid>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(result.title, "Wire & Cable News")
        XCTAssertEqual(result.entries.first?.title, "Senate passes bill — markets rally on the news…")
    }

    func testAtomEnclosureLinkDoesNotReplaceAlternateLink() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Atom Example</title>
          <entry>
            <title>Podcast Episode</title>
            <id>episode-1</id>
            <link rel="alternate" href="https://example.com/episode" />
            <link rel="enclosure" href="https://example.com/audio.mp3" />
            <published>2026-05-11T15:45:12Z</published>
          </entry>
        </feed>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/atom.xml")!)
        XCTAssertEqual(result.title, "Atom Example")
        XCTAssertEqual(result.entries.first?.link, "https://example.com/episode")
    }

    func testAtomUpdatedUsedOnlyWhenPublishedMissing() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Atom Example</title>
          <entry>
            <title>Story</title>
            <id>s-1</id>
            <link href="https://example.com/s1" />
            <updated>2026-05-12T10:00:00Z</updated>
          </entry>
        </feed>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/atom.xml")!)
        XCTAssertNotNil(result.entries.first?.publishedAt)
    }

    func testParsesAdditionalDateFormats() {
        let parser = FeedDateParser()
        XCTAssertNotNil(parser.parse("Mon, 11 May 2026 15:45 GMT"))
        XCTAssertNotNil(parser.parse("2026-05-11"))
        XCTAssertNotNil(parser.parse("2026-05-11 15:45:12"))
        XCTAssertNotNil(parser.parse("  Mon, 11 May 2026 15:45:12 +0000  "))
        XCTAssertNotNil(parser.parse("Mon, 11 May 2026 15:45:12"))
    }

    func testEnclosureWithoutTypeUsesImageExtension() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Feed</title>
            <item>
              <title>Story</title>
              <guid>g</guid>
              <enclosure url="https://example.com/photo.png?w=900" />
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(result.entries.first?.imageURL, "https://example.com/photo.png?w=900")
    }

    func testFirstMediaImageWinsButContentUpgradesThumbnail() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/">
          <channel>
            <title>Feed</title>
            <item>
              <title>Gallery Story</title>
              <guid>g1</guid>
              <media:content medium="image" url="https://example.com/hero.jpg" />
              <media:content medium="image" url="https://example.com/gallery-2.jpg" />
            </item>
            <item>
              <title>Thumbnail Story</title>
              <guid>g2</guid>
              <media:thumbnail url="https://example.com/thumb-120.jpg" />
              <media:content medium="image" url="https://example.com/full.jpg" />
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(result.entries[0].imageURL, "https://example.com/hero.jpg")
        XCTAssertEqual(result.entries[1].imageURL, "https://example.com/full.jpg")
    }

    func testParsesRSSChannelMetadata() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Example Feed</title>
            <description>All the example news that fits.</description>
            <language>en-us</language>
            <lastBuildDate>Mon, 11 May 2026 15:45:12 GMT</lastBuildDate>
            <ttl>60</ttl>
            <image>
              <url>https://example.com/logo.png</url>
              <title>Example Feed Logo</title>
              <link>https://example.com</link>
            </image>
            <item>
              <title>Story</title>
              <link>https://example.com/story</link>
              <guid>s-1</guid>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)

        XCTAssertEqual(result.title, "Example Feed")
        XCTAssertEqual(result.iconURL, "https://example.com/logo.png")
        XCTAssertEqual(result.description, "All the example news that fits.")
        XCTAssertEqual(result.language, "en-us")
        XCTAssertEqual(result.ttlMinutes, 60)
        XCTAssertNotNil(result.lastBuildDate)
    }

    func testRSSImageBlockTitleDoesNotOverwriteFeedTitle() throws {
        // <image> declares the feed title before <title> in some feeds; the
        // nested title/link must not leak into channel metadata.
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <image>
              <title>Logo Title Should Not Win</title>
              <url>https://example.com/logo.png</url>
            </image>
            <title>Real Feed Title</title>
            <item>
              <title>Story</title>
              <guid>s-1</guid>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(result.title, "Real Feed Title")
        XCTAssertEqual(result.iconURL, "https://example.com/logo.png")
    }

    func testParsesAtomFeedMetadataAndPrefersIconOverLogo() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom" xml:lang="de">
          <title>Atom Example</title>
          <subtitle>An atom feed about examples</subtitle>
          <updated>2026-05-12T10:00:00Z</updated>
          <logo>https://example.com/wide-logo.png</logo>
          <icon>https://example.com/icon.png</icon>
          <entry>
            <title>Story</title>
            <id>s-1</id>
            <link href="https://example.com/s1" />
            <published>2026-05-11T09:00:00Z</published>
          </entry>
        </feed>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/atom.xml")!)

        XCTAssertEqual(result.iconURL, "https://example.com/icon.png")
        XCTAssertEqual(result.description, "An atom feed about examples")
        XCTAssertEqual(result.language, "de")
        XCTAssertNotNil(result.lastBuildDate)
        // The feed-level <updated> must not bleed into the entry's date.
        let published = try XCTUnwrap(result.entries.first?.publishedAt)
        XCTAssertEqual(published, FeedDateParser().parse("2026-05-11T09:00:00Z"))
    }

    func testAtomLogoUsedWhenNoIconPresent() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Atom Example</title>
          <logo>https://example.com/wide-logo.png</logo>
          <entry>
            <title>Story</title>
            <id>s-1</id>
          </entry>
        </feed>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/atom.xml")!)
        XCTAssertEqual(result.iconURL, "https://example.com/wide-logo.png")
    }

    func testChannelITunesImageUsedAsIcon() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
          <channel>
            <title>Podcast</title>
            <itunes:image href="https://example.com/artwork.jpg" />
            <item>
              <title>Episode 1</title>
              <guid>e-1</guid>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertEqual(result.iconURL, "https://example.com/artwork.jpg")
    }

    func testParsesJSONFeedIconAndMetadata() throws {
        let json = """
        {
          "version": "https://jsonfeed.org/version/1.1",
          "title": "JSON Example",
          "description": "Example stories",
          "language": "en",
          "favicon": "https://example.com/favicon.png",
          "icon": "https://example.com/icon-512.png",
          "items": [
            { "id": "j-1", "url": "https://example.com/j1", "title": "Story" }
          ]
        }
        """

        let result = try FeedParser().parse(data: Data(json.utf8), url: URL(string: "https://example.com/feed.json")!)

        XCTAssertEqual(result.iconURL, "https://example.com/icon-512.png")
        XCTAssertEqual(result.description, "Example stories")
        XCTAssertEqual(result.language, "en")
    }

    func testItemLevelElementsDoNotBecomeChannelMetadata() throws {
        // Entries carrying description/language-like children must not
        // populate the channel fields when the channel omits them.
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0">
          <channel>
            <title>Feed</title>
            <item>
              <title>Story</title>
              <guid>s-1</guid>
              <description>Item summary, not the feed's.</description>
            </item>
          </channel>
        </rss>
        """

        let result = try FeedParser().parse(data: Data(xml.utf8), url: URL(string: "https://example.com/feed.xml")!)
        XCTAssertNil(result.description)
        XCTAssertEqual(result.entries.first?.summary, "Item summary, not the feed's.")
    }

    func testJSONFeedImageAttachmentFallback() throws {
        let json = """
        {
          "version": "https://jsonfeed.org/version/1.1",
          "title": "JSON Example",
          "items": [
            {
              "id": "j-2",
              "url": "https://example.com/j2",
              "title": "Photo &#8216;Story&#8217;",
              "content_text": "Body",
              "attachments": [
                { "url": "https://example.com/a.mp3", "mime_type": "audio/mpeg" },
                { "url": "https://example.com/a.jpg", "mime_type": "image/jpeg" }
              ]
            }
          ]
        }
        """

        let result = try FeedParser().parse(data: Data(json.utf8), url: URL(string: "https://example.com/feed.json")!)
        XCTAssertEqual(result.entries.first?.imageURL, "https://example.com/a.jpg")
        XCTAssertEqual(result.entries.first?.title, "Photo \u{2018}Story\u{2019}")
    }
}
