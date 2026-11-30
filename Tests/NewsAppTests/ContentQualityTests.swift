import XCTest
#if os(iOS)
@testable import NewsApp_iOS
#else
@testable import NewsApp
#endif

final class ContentQualityTests: XCTestCase {
    private let base = URL(string: "https://example.com/feeds/main.xml")!

    func testAtomXHTMLRetainsStructureAndInheritedBases() throws {
        let xml = """
        <a:feed xmlns:a="http://www.w3.org/2005/Atom" xml:base="https://example.com/news/">
        <a:title>Feed</a:title><a:entry><a:id>tag:story</a:id><a:title>Story</a:title>
        <a:content type="xhtml" xml:base="assets/">
        <div xmlns="http://www.w3.org/1999/xhtml"><p>A <strong>bold</strong> start.<br/>Next line.</p>
        <ul><li>First</li><li><em>Second</em></li></ul><pre><code>if (a &lt; b) { run(); }</code></pre>
        <table><tr><td colspan="2">Cell</td></tr></table>
        <p xml:base="../"><a href="story">Link</a><img src="photo.jpg"/></p></div>
        </a:content></a:entry></a:feed>
        """
        let entry = try XCTUnwrap(FeedParser().parse(data: Data(xml.utf8), url: base).entries.first)
        let html = try XCTUnwrap(entry.contentHTML)
        for expected in ["<strong>bold</strong>", "<ul>", "<em>Second</em>", "<pre>", "colspan=\"2\"", "https://example.com/news/story", "https://example.com/news/photo.jpg"] {
            XCTAssertTrue(html.contains(expected), "Missing \(expected): \(html)")
        }
        XCTAssertFalse(html.contains("<br><br>"))
    }

    func testAtomTextIsLiteralAndRSSDescriptionIsRichFallback() throws {
        let atom = "<feed xmlns='http://www.w3.org/2005/Atom'><entry><id>1</id><content type='text'>Use &lt;widget&gt; &amp; enjoy.\n\nNext paragraph.</content></entry></feed>"
        let entry = try XCTUnwrap(FeedParser().parse(data: Data(atom.utf8), url: base).entries.first)
        XCTAssertTrue(entry.contentHTML?.contains("&lt;widget&gt;") == true)
        XCTAssertTrue(entry.contentHTML?.contains("<p>Next paragraph.</p>") == true)
        let rss = "<rss><channel><item><guid>https://example.com/story</guid><description><![CDATA[<p>A <em>rich</em> story.</p>]]></description></item></channel></rss>"
        let story = try XCTUnwrap(FeedParser().parse(data: Data(rss.utf8), url: base).entries.first)
        XCTAssertEqual(story.link, "https://example.com/story")
        XCTAssertTrue(story.contentHTML?.contains("<em>rich</em>") == true)
    }

    func testOpaqueRSSGUIDDoesNotInventAnArticleURL() throws {
        let rss = "<rss><channel><item><guid>internal-story-123</guid><title>A story</title></item></channel></rss>"
        let entry = try XCTUnwrap(FeedParser().parse(data: Data(rss.utf8), url: base).entries.first)
        XCTAssertEqual(entry.externalID, "internal-story-123")
        XCTAssertNil(entry.link)
    }

    func testJSONPlainTextAndStableFallbackIDs() throws {
        let json = #"{"version":"https://jsonfeed.org/version/1.1","items":[{"id":123,"title":"Numeric","content_text":"Use <tag> & text\n\nNext"},{"title":"Missing ID","content_text":"Stable story"}]}"#
        let first = try FeedParser().parse(data: Data(json.utf8), url: base).entries
        let next = try FeedParser().parse(data: Data(json.utf8), url: base).entries
        XCTAssertEqual(first[0].externalID, "123")
        XCTAssertEqual(first[1].externalID, next[1].externalID)
        XCTAssertTrue(first[0].contentHTML?.contains("&lt;tag&gt; &amp; text") == true)
        XCTAssertTrue(first[0].contentHTML?.contains("<p>Next</p>") == true)
    }

    func testEmptyFeedIsValidButHTMLPageIsNot() throws {
        XCTAssertTrue(try FeedParser().parse(data: Data("<rss><channel><title>Empty</title></channel></rss>".utf8), url: base).entries.isEmpty)
        XCTAssertThrowsError(try FeedParser().parse(data: Data("<html><body>Not a feed</body></html>".utf8), url: base))
    }

    func testReaderRetainsCaptionAndDistinctQueryImages() {
        // The hero's repeat goes with its caption (the header already shows
        // the picture); a distinct photo keeps its caption minus the credit.
        let html = "<figure><img src='/image?id=one&amp;w=400'><figcaption>Crowds at the rally. Photo: Reuters</figcaption></figure><figure><img src='/image?id=two&amp;w=400'><figcaption>Protesters march downtown. Photo: Reuters</figcaption></figure>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: URL(string: "https://example.com/image?id=one&w=1200"))
        XCTAssertFalse(result.contains("id=one"), result)
        XCTAssertFalse(result.contains("Crowds at the rally"), result)
        XCTAssertTrue(result.contains("id=two"), result)
        XCTAssertTrue(result.contains("Protesters march downtown."), result)
        XCTAssertFalse(result.contains("Photo: Reuters"), result)
    }

    func testReaderDeduplicatesEngadgetYahooProxyHero() {
        let original = URL(string: "https://s.yimg.com/os/creatr-uploaded-images/2026-09/story-photo.jpg")!
        let proxy = "https://s.yimg.com/ny/api/res/1.2/token--/YXBwaWQ9aGlnaGxhbmRlcjt3PTEyMDA-/https%3A//s.yimg.com/os/creatr-uploaded-images/2026-09/story-photo.jpg"
        let html = "<figure><img src='\(proxy)'><figcaption>Product shown at launch.</figcaption></figure><p>The product ships next month.</p>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: original)
        XCTAssertFalse(result.contains("<img"), result)
        // The hero repeat leaves with its caption; the story stays.
        XCTAssertFalse(result.contains("Product shown at launch."), result)
        XCTAssertTrue(result.contains("ships next month"), result)
    }

    func testReaderDeduplicatesRepeatedBodyImageWithoutHero() {
        let html = "<img src='/photo.jpg?w=400'><p>Captioned report.</p><img src='/photo.jpg?w=1200'><p>Story continues.</p>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: nil)
        XCTAssertEqual(result.components(separatedBy: "<img").count - 1, 1, result)
        XCTAssertTrue(result.contains("Story continues."), result)
    }

    func testExtractorDropsLeadingPublicationMetadata() throws {
        let html = """
        <html><head><meta property="og:title" content="Startup raises a new round"></head><body><article>
        <p>In Brief</p><p>Posted:</p><p>September 8, 2026</p>
        <p>The startup raised a new round to expand its infrastructure business across several international markets.</p>
        <p>Customers will gain access to the service later this year.</p>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://independent.example/story"))
        XCTAssertFalse(result.text.contains("In Brief"), result.text)
        XCTAssertFalse(result.text.contains("Posted:"), result.text)
        XCTAssertFalse(result.text.contains("September 8, 2026"), result.text)
        XCTAssertTrue(result.text.contains("startup raised a new round"), result.text)
    }

    func testSanitizedBodyDropsMetadataPairButKeepsRealHeading() {
        let html = "<p>In Brief</p><p>Posted:</p><p>September 8, 2026</p><p>The startup raised new funding.</p><h2>In Brief</h2><p>This heading introduces a legitimate recap.</p>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://independent.example/story"), heroURL: nil)
        XCTAssertFalse(result.contains("Posted:"), result)
        XCTAssertFalse(result.contains("September 8, 2026"), result)
        XCTAssertEqual(result.components(separatedBy: "In Brief").count - 1, 1, result)
        XCTAssertTrue(result.contains("legitimate recap"), result)
    }

    func testSanitizedBodyKeepsUnpairedInBriefAndPostedProse() {
        let html = "<h2>In Brief</h2><p>Posted: a detailed account of the hearing follows.</p><p>Witnesses described the negotiations.</p>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://independent.example/story"), heroURL: nil)
        XCTAssertTrue(result.contains("In Brief"), result)
        XCTAssertTrue(result.contains("Posted: a detailed account"), result)
    }

    func testExtractorDropsLeadingListMatchingKnownAuthor() throws {
        let html = """
        <html><head><meta property="og:title" content="Training camp report"><meta name="author" content="ESPN News Services"></head><body><article>
        <ul><li>ESPN News Services</li></ul>
        <p>Teams opened training camp with several important roster decisions still unresolved across the league.</p>
        <p>Coaches identified pass protection and ball security as the two priorities for the opening week.</p>
        <p>The first preseason games begin next week.</p>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://sports.example/story"))
        XCTAssertFalse(result.text.contains("ESPN News Services"), result.text)
        XCTAssertTrue(result.text.contains("pass protection and ball security"), result.text)
    }

    func testSanitizedBodyDropsKnownAuthorButKeepsNameOnlyList() {
        let html = "<ul><li>ESPN News Services</li></ul><p>Three finalists were announced.</p><ul><li>Alice Walker</li><li>Bob Stone</li><li>Carol Jones</li></ul>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://sports.example/story"), heroURL: nil, byline: "ESPN News Services")
        XCTAssertFalse(result.contains("ESPN News Services"), result)
        for name in ["Alice Walker", "Bob Stone", "Carol Jones"] { XCTAssertTrue(result.contains(name), result) }
    }

    func testUnmarkedContributorIsPreservedWithoutAuthorEvidenceOnEveryHost() {
        let html = "<ul><li>ESPN News Services</li></ul><p>The opening report explains what happened.</p>"
        for host in ["espn.com", "local-news.example", "independent.example"] {
            let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://\(host)/story"), heroURL: nil)
            XCTAssertTrue(result.contains("ESPN News Services"), result)
        }
    }

    func testKnownAuthorInsideParticipantListIsStillArticleContent() {
        let html = "<ul><li>Morgan Reporter</li><li>Alice Walker</li></ul><p>The participants described their research.</p>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: nil, byline: "Morgan Reporter")
        XCTAssertTrue(result.contains("Morgan Reporter"), result)
        XCTAssertTrue(result.contains("Alice Walker"), result)
    }

    func testShortOpeningHeadingSurvivesExtractionAndRendering() throws {
        let html = "<html><body><article><h2>Results</h2><p>Researchers repeated the experiment in independent laboratories and published their measurements alongside a detailed explanation of the study's limitations.</p><p>The findings offer a useful starting point for further investigation.</p></article></body></html>"
        let extracted = try ReaderExtractor().extract(from: html, baseURL: base)
        let rendered = ReaderDocument.sanitizedBody(from: extracted.contentHTML ?? "", baseURL: base, heroURL: nil)
        XCTAssertTrue(rendered.contains("<h2>Results</h2>"), rendered)
    }

    func testResponsivePicturesAndDecimalDensity() {
        let html = "<picture><source srcset='/small.jpg 1x, /large.jpg 1.5x'></picture><img src='/thumb.jpg' srcset='/medium.jpg 400w, /full.jpg 1200w'>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: nil)
        XCTAssertTrue(result.contains("https://example.com/large.jpg"), result)
        XCTAssertTrue(result.contains("https://example.com/full.jpg"), result)
        XCTAssertFalse(result.contains("thumb.jpg"), result)
    }

    func testFootnotesAndSemanticFormattingSurviveSanitizing() {
        let html = """
        <p id="body">Claim<a href="#note">1</a></p><ol start="3" reversed><li id="note" value="7">Reference <a href="#body">Back</a></li></ol>
        <pre><code>line one\n  line two &lt;x&gt;</code></pre><details open><summary>Details</summary><p>Explanation</p></details>
        <script>alert(1)</script><img src="javascript:bad" onerror="bad()"><a href="javascript:bad">unsafe</a>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: base, heroURL: nil)
        for expected in ["href=\"#reader-anchor-1\"", "id=\"reader-anchor-1\"", "value=\"7\"", "start=\"3\"", "<pre>", "  line two", "<details open"] { XCTAssertTrue(result.contains(expected), "Missing \(expected): \(result)") }
        for removed in ["<script", "javascript:", "onerror", "id=\"body\""] { XCTAssertFalse(result.contains(removed), result) }
    }

    func testIntroThatStartsWithHeadlineIsNotRemoved() {
        let title = "A remarkable new discovery"
        let result = ReaderDocument.sanitizedBody(from: "<h1>\(title)</h1><p>\(title) changed science.</p>", baseURL: base, heroURL: nil, title: title)
        XCTAssertTrue(result.contains("changed science."), result)
    }

    func testExtractorKeepsArticleHeaderBylineCaptionAndReferences() throws {
        let html = """
        <html><body><header><h1>Site Name</h1></header><article><header><h1>A scientific discovery</h1><p class="byline">Jane Reporter</p></header>
        <p>Researchers have published an important finding, explaining how their experiment changes our understanding of the world. The discovery builds on many years of careful work and independent verification.</p>
        <figure><picture><source srcset="/photo.jpg 2x"></picture><figcaption>Researchers at work in the lab. Photo: Reuters</figcaption></figure>
        <ol class="footnotes"><li><a href="/paper">The complete research paper and supporting evidence</a></li></ol>
        </article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: base)
        XCTAssertEqual(result.title, "A scientific discovery")
        XCTAssertEqual(result.byline, "Jane Reporter")
        XCTAssertTrue(result.contentHTML?.contains("Researchers at work in the lab.") == true, result.contentHTML ?? "nil")
        XCTAssertFalse(result.contentHTML?.contains("Photo: Reuters") == true, result.contentHTML ?? "nil")
        XCTAssertTrue(result.contentHTML?.contains("supporting evidence") == true, result.contentHTML ?? "nil")
        XCTAssertTrue(result.contentHTML?.contains("photo.jpg") == true)
    }

    func testLiteralAtomAndJSONTitlesKeepAngleBrackets() throws {
        let atom = "<feed xmlns='http://www.w3.org/2005/Atom'><entry><id>1</id><title type='text'>The &lt;widget&gt; guide</title></entry></feed>"
        XCTAssertEqual(try FeedParser().parse(data: Data(atom.utf8), url: base).entries.first?.title, "The <widget> guide")
        let json = #"{"version":"https://jsonfeed.org/version/1.1","items":[{"id":"1","title":"The <widget> guide"}]}"#
        XCTAssertEqual(try FeedParser().parse(data: Data(json.utf8), url: base).entries.first?.title, "The <widget> guide")
    }

    func testAgencyMentionInProseIsNotAPhotoCredit() {
        XCTAssertFalse(ReaderExtractor.isCredit("Reuters reported that the talks had ended."))
        XCTAssertTrue(ReaderExtractor.isCredit("Photo: Reuters"))
        let result = ReaderDocument.sanitizedBody(from: "<p>Reuters reported that the talks had ended.</p>", baseURL: base, heroURL: nil)
        XCTAssertTrue(result.contains("talks had ended"))
    }

    func testPublisherEncodingIsRespected() throws {
        let text = "<meta charset='windows-1252'><p>Café — crème</p>"
        let data = try XCTUnwrap(text.data(using: .windowsCP1252))
        XCTAssertEqual(HTMLDocumentDecoder.decode(data, declaredEncoding: nil), text)
        XCTAssertEqual(HTMLDocumentDecoder.decode(data, declaredEncoding: "windows-1252"), text)
        XCTAssertEqual(HTMLDocumentDecoder.decode(Data("中文".utf8), declaredEncoding: nil), "中文")
    }
}

@MainActor
final class NotificationQualityTests: XCTestCase {
    private func ledger() -> (NotificationLedger, UserDefaults) {
        let suite = "NotificationTests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return (NotificationLedger(defaults: defaults), defaults)
    }

    func testReservationRollbackAndDurableCrossMatcherDeduplication() {
        let (journal, defaults) = ledger()
        XCTAssertTrue(journal.reserve(["canonical", "feed-a"]))
        XCTAssertFalse(journal.reserve(["canonical", "feed-b"]))
        journal.release(["canonical", "feed-a"])
        XCTAssertTrue(journal.reserve(["canonical", "feed-b"]))
        journal.commit(["canonical", "feed-b"], owner: UUID())
        let relaunched = NotificationLedger(defaults: defaults)
        XCTAssertFalse(relaunched.reserve(["canonical", "feed-a"]))
    }

    func testExpiredHistoryDoesNotNeedAnotherWriteToExpire() {
        let (_, defaults) = ledger()
        let date = Date(timeIntervalSince1970: 1000000)
        defaults.set([UUID().uuidString: ["old": date]], forKey: "topicAnnouncedRefs")
        let journal = NotificationLedger(defaults: defaults, now: { date.addingTimeInterval(NotificationLedger.retention + 1) })
        XCTAssertFalse(journal.contains("old"))
        XCTAssertTrue(journal.reserve(["old"]))
    }

    func testCanonicalIdentityPreservesArticleQueriesAndIgnoresTracking() {
        func ref(_ value: String) -> String? { NotificationStoryIdentity.canonicalRef(URL(string: value)!) }
        XCTAssertEqual(ref("http://EXAMPLE.com/story?id=1&utm_source=rss#comments"), ref("https://example.com/story?id=1"))
        XCTAssertNotEqual(ref("https://example.com/story?id=1"), ref("https://example.com/story?id=2"))
        XCTAssertNil(ref("file:///private/story"))
        XCTAssertEqual(NotificationStoryIdentity.requestID(refs: ["a", "b"]), NotificationStoryIdentity.requestID(refs: ["b", "a"]))
    }

    func testFailedDeliveryCanRetryAndOverlappingMatchersPostOnce() async {
        let (journal, _) = ledger()
        var fail = true
        var attempts = 0
        var accepted = 0
        let manager = TopicNotificationManager(ledger: journal, authorization: { true }, enqueue: { _ in
            attempts += 1
            if fail { throw URLError(.cannotConnectToHost) }
        })
        let feedID = UUID()
        let article = Article(feedID: feedID, externalID: "1", title: "Story", link: URL(string: "https://example.com/story"))
        let feeds = [feedID: URL(string: "https://example.com/rss")!]
        func post() { manager.post(name: "Topic", ownerID: UUID(), articles: [article], feedURLs: feeds, onAccepted: { _, _ in accepted += 1 }) }
        post(); post()
        await manager.drainPendingPosts()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(accepted, 0)
        fail = false
        post(); post()
        await manager.drainPendingPosts()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(accepted, 1)
        post()
        await manager.drainPendingPosts()
        XCTAssertEqual(attempts, 2)
    }

    func testDeniedPermissionDoesNotConsumeStoryAndFeedBatchDedupes() async {
        let (journal, _) = ledger()
        var authorized = false
        var posts = 0
        let manager = TopicNotificationManager(ledger: journal, authorization: { authorized }, enqueue: { request in
            posts += 1
            XCTAssertEqual(request.content.body, "Story")
        })
        let id = UUID()
        let url = URL(string: "https://example.com/story")!
        let a = Article(feedID: id, externalID: "a", title: "Story", link: url)
        let b = Article(feedID: id, externalID: "b", title: "Story", link: url)
        let feeds = [id: URL(string: "https://example.com/rss")!]
        manager.post(name: "Feed", ownerID: id, isFeed: true, articles: [a, b], feedURLs: feeds)
        await manager.drainPendingPosts()
        XCTAssertEqual(posts, 0)
        authorized = true
        manager.post(name: "Feed", ownerID: id, isFeed: true, articles: [a, b], feedURLs: feeds)
        await manager.drainPendingPosts()
        XCTAssertEqual(posts, 1)
    }

    func testBodyMuteRulesFinishBeforeFeedAndTopicAlerts() async throws {
        let (journal, _) = ledger()
        var posts = 0
        let manager = TopicNotificationManager(ledger: journal, authorization: { true }, enqueue: { _ in posts += 1 })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(baseURL: root)
        let content = ArticleContentStore(directory: root.appendingPathComponent("content"))
        let store = FeedStore(persistence: persistence, contentStore: content, notificationManager: manager)
        let feed = Feed(name: "Science", feedURL: URL(string: "https://example.com/rss")!)
        store.feeds = [feed]
        let articles = (0..<60).map { Article(feedID: feed.id, externalID: "\($0)", title: "Science \($0)", hasContentText: true, addedAt: Date().addingTimeInterval(1)) }
        for article in articles { _ = await content.save(ArticleContent(contentText: "This is sponsored research."), for: article.id) }
        store.articlesByFeed = [feed.id: articles]
        var options = FeedStore.FeedOptions()
        options.notifyNewStories = true
        store.setFeedOptions(options, for: feed)
        store.addFilterRule(FilterRule(name: "Hide sponsored", keywords: ["sponsored"], matchScope: .headlineAndBody, action: .mute))
        store.addTopic(Topic(name: "Science", keywords: ["science"], notificationsEnabled: true))
        store.checkTopicNotifications()
        XCTAssertEqual(posts, 0)
        let deadline = Date().addingTimeInterval(5)
        while store.mutedArticleIDs.count < articles.count && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.mutedArticleIDs.count, articles.count)
        await manager.drainPendingPosts()
        XCTAssertEqual(posts, 0)
        _ = await store.flushPendingPersistenceAsync()
    }

    func testRuleActionLedgerIsIncludedInImmediateCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(baseURL: root)
        let store = FeedStore(persistence: persistence, contentStore: ArticleContentStore(directory: root.appendingPathComponent("content")))
        let feed = Feed(name: "News", feedURL: URL(string: "https://example.com/rss")!)
        store.feeds = [feed]
        let rule = FilterRule(name: "Bookmark", keywords: ["science"], action: .star, createdAt: .distantPast)
        let article = Article(feedID: feed.id, externalID: "1", title: "Science")
        store.articlesByFeed = [feed.id: [article]]
        store.addFilterRule(rule)
        XCTAssertEqual(store.article(for: article.id)?.isStarred, true)
        _ = await store.flushPendingPersistenceAsync()
        XCTAssertTrue(persistence.loadRuleActionLedger()?[rule.id]?.contains(article.id) == true)
    }

    func testCompletedShortReaderDoesNotReopenPublisher() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let content = ArticleContentStore(directory: root.appendingPathComponent("content"))
        let store = FeedStore(persistence: PersistenceStore(baseURL: root), contentStore: content)
        let feed = Feed(name: "Briefs", feedURL: URL(string: "https://example.com/rss")!)
        let article = Article(feedID: feed.id, externalID: "brief", title: "Short but complete", hasContentText: true, forceWebView: false, fullExtractionExhausted: true)
        store.feeds = [feed]
        store.articlesByFeed = [feed.id: [article]]
        _ = await content.save(ArticleContent(contentText: String(repeating: "A complete brief. ", count: 10)), for: article.id)
        await store.ensureFullContent(for: article.id)
        XCTAssertEqual(store.article(for: article.id)?.forceWebView, false)
    }

    func testPhraseMatchingHandlesPublisherWhitespace() {
        XCTAssertTrue(Topic.containsWholeWord("climate change", in: "CLIMATE\u{00A0}\nchange is real"))
        XCTAssertFalse(Topic.containsWholeWord("AI", in: "said again"))
    }

    func testUnknownRuleScopeDoesNotBecomeEverywhere() {
        XCTAssertThrowsError(try JSONDecoder().decode(FilterRule.Scope.self, from: Data(#"{"kind":"futureScope","value":"x"}"#.utf8)))
        let rule = FilterRule(name: "  ", keywords: ["science"], action: .notify)
        XCTAssertEqual(rule.matcherTopic.name, "Notify: science")
    }
}

/// Regression fixtures for the reader junk rules, one per rule class, each
/// cut down from a real page in the extraction corpus (see
/// `ReaderCorpusHarnessTests`). Every junk assertion is paired with the
/// story text that must survive.
final class ReaderJunkRegressionTests: XCTestCase {
    /// Footnote links and their targets are document structure: a short
    /// "Reference" link opening the story and a short note closing it must
    /// survive the kicker and dangling-label rules.
    func testFootnoteLinkAndTargetSurvive() {
        let filler = String(repeating: "<p>A paragraph of evidence supporting the article's central claim.</p>", count: 35)
        let body = ReaderDocument.sanitizedBody(
            from: "<p><a href='#note'>Reference</a></p>\(filler)<p id='note'>Footnote evidence</p>",
            baseURL: nil, heroURL: nil
        )
        XCTAssertTrue(body.contains("href=\"#reader-anchor-0\""), body)
        XCTAssertTrue(body.contains("Reference"))
        XCTAssertTrue(body.contains("Footnote evidence"))
    }

    /// A short, clean summary must come through nearly whole: only the
    /// chrome lines go.
    func testShortDocumentKeepsItsStory() {
        let html = """
        <div><p>In Brief</p><p>Posted:</p><time datetime="2026-09-09">September 9, 2026</time></div>
        <p itemprop="author">Morgan Reporter</p>
        <h2>What the evidence shows</h2><p>Researchers describe their findings and explain the limits of the evidence.</p>
        <ul><li>Alice Walker</li><li>Bob Stone</li></ul>
        """
        let body = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://local-news.example/story"),
                                                heroURL: nil, byline: "Morgan Reporter")
        for kept in ["What the evidence shows", "Researchers describe their findings", "Alice Walker", "Bob Stone"] {
            XCTAssertTrue(body.contains(kept), body)
        }
        for removed in ["Posted:", "In Brief", "Morgan Reporter"] {
            XCTAssertFalse(body.contains(removed), body)
        }
    }

    private let bbc = URL(string: "https://www.bbc.co.uk/news/articles/cy4zd4dn9n9o")!

    private func render(_ html: String, base: URL? = nil, hero: String? = nil, title: String? = nil, byline: String? = nil) -> String {
        ReaderDocument.sanitizedBody(from: html, baseURL: base ?? bbc, heroURL: hero.flatMap(URL.init(string:)), title: title, byline: byline)
    }

    private func text(_ html: String) -> String { HTMLText.paragraphText(fromHTML: html) }

    // BBC live case: video-figure caption, screen-reader prefixes, the
    // byline block, and spans that carried the only space between words.
    func testBBCVideoCaptionBylineAndGluedWords() {
        let html = """
        <div data-block="media"><figure><figcaption><span class="visually-hidden ssrcss-i2z2ig-VisuallyHidden">Figure caption, </span><p>Watch: What we know about the fatal Philippines ferry fire</p></figcaption></figure></div>
        <div data-block="byline"><p><span class="ssrcss-VisuallyHidden visually-hidden">By</span><span><span>Virma Simonette Rivera</span><span><span class="visually-hidden">Reporting from</span>Manila</span></span></p></div>
        <p>At least five people have died and 86 are missing after a fire broke out on a ferry.</p>
        <p><a href="/sport/football/teams/liverpool">Liverpool</a><b class="ssrcss-BoldText"> </b>and <a href="/sport/football/teams/chelsea">Chelsea</a><b> </b>are interested.</p>
        """
        let result = text(render(html))
        XCTAssertFalse(result.contains("Watch:"), result)
        XCTAssertFalse(result.contains("Figure caption"), result)
        XCTAssertFalse(result.contains("Virma"), result)
        XCTAssertTrue(result.contains("At least five people have died"), result)
        XCTAssertTrue(result.contains("Liverpool and Chelsea are interested."), result)
    }

    // NPR live case: the hero repeated with a caption, a duplicated credit
    // and "hide caption" toggle; a distinct photo keeps its words only.
    func testNPRHeroCaptionToggleAndDuplicateCredit() {
        let hero = "https://npr.brightspotcdn.com/dims3/default/strip/false/crop/4272x2403+0+223/resize/1400/?url=http%3A%2F%2Fnpr-brightspot.s3.amazonaws.com%2Fgettyimages-456627065.jpg"
        let body = "https://npr.brightspotcdn.com/dims3/default/strip/false/crop/4272x2848+0+0/resize/1100/?url=http%3A%2F%2Fnpr-brightspot.s3.amazonaws.com%2Fgettyimages-456627065.jpg"
        let html = """
        <div class="imagewrap"><div data-crop-type=""><img src="\(body)"></div><div class="credit-caption"><div class="caption" aria-label="Image caption"><p>Julian Wachner conducting the Choir of Trinity Wall Street in 2013. <b class="credit" aria-label="Image credit">Hiroyuki Ito/Getty Images/Hulton Archive</b> <b class="hide-caption"><b>hide caption</b></b></p></div><b class="toggle-caption"><b>toggle caption</b></b></div><span class="credit" aria-label="Image credit">Hiroyuki Ito/Getty Images/Hulton Archive</span></div>
        <p>The formerly prominent conductor has been sentenced to nearly six years of probation.</p>
        <figure><img src="https://media.npr.org/other-photo.jpg"><figcaption>The courthouse in Indianapolis. <b class="credit">Jane Doe/AP</b> <b class="hide-caption">hide caption</b></figcaption></figure>
        """
        let result = render(html, base: URL(string: "https://www.npr.org/2026/09/09/story")!, hero: hero)
        let plain = text(result)
        XCTAssertFalse(plain.contains("Julian Wachner conducting"), plain)
        XCTAssertFalse(plain.contains("Hiroyuki Ito"), plain)
        XCTAssertFalse(plain.contains("hide caption"), plain)
        XCTAssertFalse(plain.contains("toggle caption"), plain)
        XCTAssertTrue(plain.contains("sentenced to nearly six years"), plain)
        XCTAssertTrue(plain.contains("The courthouse in Indianapolis."), plain)
        XCTAssertFalse(plain.contains("Jane Doe/AP"), plain)
        XCTAssertTrue(result.contains("other-photo.jpg"), result)
    }

    // Hero repeats whose CDN encodes the size in the path, not the query.
    func testHeroRenditionWithSizeInPathIsDeduplicated() {
        let hero = "https://ichef.bbci.co.uk/ace/standard/240/cpsprodpb/93b5/live/80c03d40-ad05-11f1-bc1f-3f186ca4140c.jpg"
        let html = "<figure><img src='https://ichef.bbci.co.uk/news/1024/cpsprodpb/93b5/live/80c03d40-ad05-11f1-bc1f-3f186ca4140c.jpg.webp'><figcaption>The vessel</figcaption></figure><p>The story begins here with the ferry.</p>"
        let result = render(html, hero: hero)
        XCTAssertFalse(result.contains("<img"), result)
        XCTAssertTrue(result.contains("The story begins here"), result)
    }

    func testCaptionCreditsAreStrippedButCaptionTextStays() {
        let cases: [(String, String, String)] = [
            ("A protest in New York City on 14 September. Photograph: Melissa Bender/NurPhoto/Shutterstock", "A protest in New York City on 14 September.", "Melissa Bender"),
            ("Andy Burnham delivers his inaugural speech in London. (Photo by Dan Kitwood/Getty Images)", "Andy Burnham delivers his inaugural speech in London.", "Kitwood"),
            ("Get Microsoft Visio for $50 (reg. $579.99) Credit: Microsoft", "Get Microsoft Visio for $50", "Credit:"),
            ("Carrie-Anne Moss in ‘Yaga.’ Christopher Lawrence/Crave", "Carrie-Anne Moss in ‘Yaga.’", "Christopher Lawrence"),
            ("Ed Sheeran Paras Griffin/Getty Images for iHeartRadio", "Ed Sheeran", "Paras Griffin")
        ]
        for (caption, kept, gone) in cases {
            let result = text(render("<figure><img src='https://example.com/p.jpg'><figcaption>\(caption)</figcaption></figure><p>Body text of the story continues here.</p>"))
            XCTAssertTrue(result.contains(kept), result)
            XCTAssertFalse(result.contains(gone), result)
        }
        // A deep credit after an emphasized caption, and a source link that
        // belongs to the caption's sentence.
        let nested = text(render("<figure><img src='https://example.com/a.jpg'><figcaption><div><em>Caradine at the Sapporo Snow Festival<br></em>Credit: Jaden Caradine</div></figcaption></figure><figure><img src='https://example.com/b.jpg'><figcaption><em>The readout subsystem, from the contractor report. From <a href='https://images.nasa.gov/x'>NASA</a>.</em></figcaption></figure>"))
        XCTAssertTrue(nested.contains("Caradine at the Sapporo Snow Festival"), nested)
        XCTAssertFalse(nested.contains("Credit:"), nested)
        XCTAssertTrue(nested.contains("From NASA."), nested)
        // A credit that is a whole line, and a paragraph that merely names an agency.
        let lines = text(render("<p>Hiroyuki Ito/Getty Images/Hulton Archive</p><p>Reuters reported the deal on Tuesday, citing two sources.</p><p>2. NASA-CR-123777</p>"))
        XCTAssertFalse(lines.contains("Hiroyuki"), lines)
        XCTAssertTrue(lines.contains("Reuters reported the deal"), lines)
        XCTAssertTrue(lines.contains("NASA-CR-123777"), lines)
    }

    func testMedialessFiguresGoUnlessTheirCaptionStandsAlone() {
        let html = """
        <figure class="video"><figcaption>Before and after the Model Hardware Standard (MHS).</figcaption></figure>
        <figure><figcaption>Figure 1. Sessions in my VM grouped by model, with a single outlier on September 21.</figcaption></figure>
        <figure><img src="https://example.com/poster.jpg"><figcaption>Why Wyshynski expects the Panthers to win (1:27)</figcaption></figure>
        <p>The main text of the article explains the standard in detail.</p>
        """
        let result = text(render(html))
        XCTAssertFalse(result.contains("Before and after"), result)
        XCTAssertTrue(result.contains("Figure 1. Sessions"), result)
        XCTAssertFalse(result.contains("Wyshynski"), result)
        XCTAssertTrue(result.contains("explains the standard"), result)
    }

    func testSameSiteRecirculationGoesButReferencesStay() {
        let base = URL(string: "https://www.skysports.com/boxing/news/1/2/story")!
        let html = """
        <p>Dana White has reaffirmed his involvement in staging the mega-fight in Cardiff this December.</p>
        <ul><li><strong><a href="https://www.skysports.com/boxing/news/1/3/other">Finally! Fury vs AJ venue and date confirmed</a></strong></li><li><strong><a href="https://www.skysports.com/boxing">Latest boxing headlines, reports, highlights and interviews</a></strong></li></ul>
        <p><strong>More news:</strong> <a href="/boxing/news/9">Lions star has blunt reaction to hefty celebration fines</a></p>
        <div class="bucketblock"><h3 class="slug"><a href="https://www.skysports.com/sections/politics/">Politics </a></h3></div>
        <p>The fight is expected to take place in the early hours of the morning, UK time, on December 12.</p>
        <ul><li><a href="https://www.boxrec.com/a">BoxRec record for both fighters over their careers</a></li><li><a href="https://en.wikipedia.org/wiki/B">Wikipedia history of the heavyweight rivalry</a></li></ul>
        <ol class="footnotes"><li><a href="/paper">The complete research paper and supporting evidence</a></li></ol>
        <ul><li><a href="/docs/install">Install</a></li><li><a href="/docs/config">Configuration</a></li><li><a href="/docs/faq">FAQ</a></li></ul>
        """
        let result = text(render(html, base: base))
        XCTAssertFalse(result.contains("Finally! Fury"), result)
        XCTAssertFalse(result.contains("More news"), result)
        XCTAssertFalse(result.contains("Politics"), result)
        XCTAssertTrue(result.contains("BoxRec record"), result)
        XCTAssertTrue(result.contains("supporting evidence"), result)
        XCTAssertTrue(result.contains("Configuration"), result)
        XCTAssertTrue(result.contains("early hours of the morning"), result)
    }

    func testClassHintsRemoveFurnitureButNeverProse() {
        let html = """
        <div class="share-rail"><a href="#">Share</a><a href="#">Copy link</a></div>
        <div class="newsletter-signup"><p>Get the best stories in your inbox.</p></div>
        <div class="ssrcss-sevsa1-ContributorContainer"><span>Andy Gray</span></div>
        <p class="paywall">With “To Catch a Predator,” Chris Hansen and his producer have transformed a popular segment into a phenomenon, and the film follows them closely.</p>
        <h2 id="h-trump-love-me-ad-when-was-it-released">Trump 'Love Me' Ad: When Was It Released?</h2>
        <p>The ad was first spotted on a Fox News show on Wednesday evening.</p>
        <div class="author-mini-bio"><p>Robert Pearlman is a space historian, journalist and the founder and editor of collectSPACE, a daily news publication.</p></div>
        """
        let result = text(render(html))
        XCTAssertFalse(result.contains("Copy link"), result)
        XCTAssertFalse(result.contains("in your inbox"), result)
        XCTAssertFalse(result.contains("Andy Gray"), result)
        XCTAssertFalse(result.contains("space historian"), result)
        XCTAssertTrue(result.contains("To Catch a Predator"), result)
        XCTAssertTrue(result.contains("When Was It Released?"), result)
    }

    func testTimestampsBylinesAndRolesButNotTimelinesOrPrices() {
        let html = """
        <p>Fri 25 Sep 2026 15.34 EDT</p><p>First published on Fri 25 Sep 2026 09.00 EDT</p><p>Friday 25 September 2026 23:04, UK</p>
        <div><strong>By <a href="/author/x">Rob Stott</a> - News</strong></div>
        <p>Robert Pearlman – Sep 24, 2026 5:40 pm |</p>
        <p>Staff Writer</p>
        <p>The Trump administration is removing 760,000 people enrolled in the marketplace.</p>
        <p>Lego Pokémon SMART Play: Mewtwo's Lab Break — $69.96</p>
        <p>By registering this alternative, the resulting grammar is effectively simpler.</p>
        """
        let result = text(render(html))
        for gone in ["15.34 EDT", "First published", "23:04", "Rob Stott", "Pearlman", "Staff Writer"] {
            XCTAssertFalse(result.contains(gone), "\(gone): \(result)")
        }
        XCTAssertTrue(result.contains("760,000 people"), result)
        XCTAssertTrue(result.contains("$69.96"), result)
        XCTAssertTrue(result.contains("By registering this alternative"), result)
        // A dated timeline keeps its dates.
        let timeline = text(render("<p>The case moved quickly through the courts this spring.</p><p>March 3, 2026</p><p>The first filing arrived.</p><p>April 9, 2026</p><p>The judge ruled.</p><p>May 1, 2026</p><p>The appeal began.</p>"))
        XCTAssertTrue(timeline.contains("April 9, 2026"), timeline)
    }

    func testPromoConsentAndBoilerplateLinesButNotProse() {
        let junk = [
            "Please use Chrome browser for a more accessible video player",
            "Prefer the Guardian on Google",
            "skip past newsletter promotion",
            "Contact Newsweek editors on this story: Jason Lemon and Dave Siminoff.",
            "For more about the Green Bay Packers and the NFL, head over to Newsweek Sports.",
            "A free press is a cornerstone of a healthy democracy.",
            "If you purchase an independently reviewed product or service through a link on our website, Variety may receive an affiliate commission.",
            "This is today’s edition of The Download, our weekday newsletter that provides a daily dose of what’s going on in the world of technology.",
            "Your browser does not support the audio element.",
            "© 2026 The Financial Times Ltd. All rights reserved Not to be redistributed, copied, or modified in any way.",
            "This Tweet is currently unavailable. It might be loading or has been removed.",
            "Joshua Finch / Jimi Russell Headquarters, Washington 202-358-1100 press.officer@example.gov"
        ]
        let prose = [
            "Get ready for rival app stores inside of Google Play.",
            "The newsletter industry has grown quickly as publishers court paying readers.",
            "Critics say the cookie banner rules confuse users more than they protect them."
        ]
        let html = (junk + prose).map { "<p>\($0)</p>" }.joined()
        let result = text(render(html))
        for line in junk { XCTAssertFalse(result.contains(String(line.prefix(30))), "\(line): \(result)") }
        for line in prose { XCTAssertTrue(result.contains(line), "\(line): \(result)") }
        let consent = "These cookies are strictly necessary cookies for the site to work. You may opt out of the sale or sharing of your personal information."
        XCTAssertFalse(text(render("<p>\(consent)</p><p>Story text stays in place here.</p>")).contains("strictly necessary"))
    }

    func testBlockPagesNeverBecomeStoryText() {
        let wall = "Our site’s security protections triggered a block. If you think this was in error, email us.\n\nCloudflare Ray ID: a40d6aeb8fd2eb34"
        XCTAssertEqual(ReaderCleaner.clean(wall), "")
        XCTAssertEqual(ReaderCleaner.clean("404\n\nThe requested URL does not exist on this server.\n\nSorry about that."), "")
        let story = "The requested URL does not exist, the lawyer argued, so the subpoena for the site's server logs was void from the start.\n\nThe judge disagreed and ordered the records produced within ten days of the ruling, noting that the company had kept backups of every page it ever served."
        XCTAssertFalse(ReaderCleaner.clean(story).isEmpty)
    }

    func testStrayCharactersAreCleanedButCodeAndEmojiSurvive() {
        let html = "<p>Zero\u{200B}width and\u{FEFF} BOM, a double-escaped &amp;nbsp; space.</p><p>Family 👨\u{200D}👩\u{200D}👧 emoji.</p><pre><code>let s = \"&amp;nbsp;\u{200B}\"</code></pre>"
        let result = render(html)
        let prose = result.components(separatedBy: "<pre>")[0]
        XCTAssertFalse(prose.contains("\u{200B}"), result)
        XCTAssertFalse(prose.contains("\u{FEFF}"), result)
        XCTAssertFalse(prose.contains("&amp;nbsp;"), result)
        XCTAssertTrue(prose.contains("👨\u{200D}👩\u{200D}👧"), result)
        // Code is shown verbatim.
        XCTAssertTrue(result.contains("&amp;nbsp;\u{200B}"), result)
    }

    func testTrailingRailsChopOnlyWhenTheyLinkBackIntoTheSite() {
        let base = URL(string: "https://www.latimes.com/california/story/x")!
        let story = (1...6).map { "<p>Paragraph \($0) of the story carries real reporting about the standoff and its aftermath.</p>" }.joined()
        let rail = "<h3>More to Read</h3><ul><li><a href='/california/story/a'>Quixote Studios is selling its supply businesses</a></li><li><a href='/california/story/b'>Supreme Court upholds data checks for voters</a></li></ul>"
        let chopped = text(render(story + rail, base: base))
        XCTAssertFalse(chopped.contains("More to Read"), chopped)
        XCTAssertFalse(chopped.contains("Quixote"), chopped)
        XCTAssertTrue(chopped.contains("Paragraph 6"), chopped)
        let sources = "<h3>Further reading</h3><ul><li><a href='https://arxiv.org/abs/1'>Attention is all you need, the original paper</a></li><li><a href='https://example.org/b'>A survey of efficient transformer variants</a></li></ul>"
        let kept = text(render(story + sources, base: base))
        XCTAssertTrue(kept.contains("Further reading"), kept)
        XCTAssertTrue(kept.contains("Attention is all you need"), kept)
    }

    func testLeadingKickerHeadlineAndBioEdges() {
        let title = "O'Neill left 'baffled' by refereeing in late NI win in Georgia"
        let html = "<h2>O'Neill left 'baffled' by refereeing in late win</h2><p>BOOK REVIEW</p><p>Michael O'Neill has said he was baffled by some of the refereeing decisions.</p><p>Shea Charles scored a 99th-minute winner in Tbilisi for a first away win.</p><p>Virginia Glaze</p><p>Virginia (she/her) is IGN’s News Editor. With ten years of experience reporting on games, she covers everything.</p>"
        let result = text(render(html, title: title))
        XCTAssertFalse(result.contains("late win\n"), result)
        XCTAssertFalse(result.contains("BOOK REVIEW"), result)
        XCTAssertFalse(result.contains("News Editor"), result)
        XCTAssertFalse(result.contains("Virginia Glaze"), result)
        XCTAssertTrue(result.hasPrefix("Michael O'Neill"), result)
        // A story that opens on a journalist is not a bio.
        let lede = text(render("<p>Evan Morgan is a reporter who was detained in Moscow for more than a year before his release.</p><p>His family spoke to reporters on Tuesday about the ordeal and the negotiations.</p>"))
        XCTAssertTrue(lede.contains("Evan Morgan is a reporter"), lede)
    }

    // MIT Technology Review's digest: items cite their sources in
    // parentheses; that is attribution, not a photo credit.
    func testDigestItemsCitingSourcesAreNotCaptions() {
        let html = "<p><strong>4 Europe’s biggest carriers are in talks to build a Starlink rival</strong><br>The consortium would create a satellite-to-mobile venture. (<a href='https://www.bloomberg.com/x'>Bloomberg</a> $)<br><em>+ It includes Deutsche Telekom, Orange, Vodafone, and Telefonica. </em>(<a href='https://www.reuters.com/y'>Reuters</a> $)</p><p>The rest of today’s newsletter follows below.</p>"
        let result = text(render(html, base: URL(string: "https://www.technologyreview.com/2026/09/08/the-download")!))
        XCTAssertTrue(result.contains("Europe’s biggest carriers"), result)
        XCTAssertTrue(result.contains("(Reuters $)"), result)
    }

    // iOS ReadabilityIntegrationTests: an in-page reference and its
    // footnote target survive, with the link rewritten to the reader anchor.
    func testFootnoteReferenceAndTargetSurvive() {
        let filler = String(repeating: "<p>A paragraph of evidence supporting the article's central claim.</p>", count: 35)
        let html = "<p><a href='#note'>Reference</a></p>" + filler + "<p id='note'>Footnote evidence</p>"
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: nil, heroURL: nil)
        XCTAssertTrue(result.contains("Reference"), result)
        XCTAssertTrue(result.contains("Footnote evidence"), result)
        XCTAssertTrue(result.contains("href=\"#reader-anchor-0\""), result)
    }

    // A short document must never be wiped: metadata goes, the story stays.
    func testShortDocumentKeepsStoryWhileDroppingMetadata() {
        let html = """
        <div><p>In Brief</p><p>Posted:</p><time datetime="2026-09-09">September 9, 2026</time></div>
        <p itemprop="author">Morgan Reporter</p>
        <h2>What the evidence shows</h2><p>Researchers describe their findings and explain the limits of the evidence.</p>
        <figure><img src="https://image-proxy.example/resize?url=https%3A%2F%2Fassets.example%2Fphoto.jpg%3Fid%3Done&amp;w=800"><figcaption>A caption worth preserving.</figcaption></figure>
        <ul><li>Alice Walker</li><li>Bob Stone</li></ul>
        """
        let result = ReaderDocument.sanitizedBody(from: html, baseURL: URL(string: "https://local-news.example/story"),
                                                  heroURL: URL(string: "https://assets.example/photo.jpg?id=one"), byline: "Morgan Reporter")
        print("SHORTDOC>>>", result)
        for kept in ["What the evidence shows", "Researchers describe their findings", "Alice Walker", "Bob Stone"] {
            XCTAssertTrue(result.contains(kept), "\(kept): \(result)")
        }
        for gone in ["In Brief", "Posted:", "September 9, 2026", "Morgan Reporter"] {
            XCTAssertFalse(result.contains(gone), "\(gone): \(result)")
        }
    }

    func testInlineRunsInMixedContainersAreJudged() {
        let html = "<div><b>By</b> Zed A. Shaw<p>It's my belief that authoritarianism is ingrained in the fabric of software development.</p></div>"
        let result = text(render(html))
        XCTAssertFalse(result.contains("Zed A. Shaw"), result)
        XCTAssertTrue(result.contains("authoritarianism is ingrained"), result)
    }

    func testExtractorKeepsCaptionWhoseOnlyChildRepeatsItsText() throws {
        let html = """
        <html><body><article><p>In 1980, it was renamed the National Museum of American History, but the tension lingered for decades after.</p>
        <figure><img src="https://example.com/p.jpg"><figcaption class="attribution"><span class="attribution__caption">A 1974 exhibit depicted the evolution of American fashion.</span> <span class="attribution__credit">Alfred Harrell/Smithsonian Institution Archives</span></figcaption></figure>
        <p>Another paragraph of the story continues here, long enough to be counted as content by the scorer.</p></article></body></html>
        """
        let result = try ReaderExtractor().extract(from: html, baseURL: URL(string: "https://www.propublica.org/article/x"))
        XCTAssertTrue(result.contentHTML?.contains("A 1974 exhibit depicted") == true, result.contentHTML ?? "")
        XCTAssertFalse(result.contentHTML?.contains("Alfred Harrell") == true, result.contentHTML ?? "")
    }
}
