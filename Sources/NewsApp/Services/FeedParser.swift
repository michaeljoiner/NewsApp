import Foundation
import CryptoKit

struct FeedEntry: Sendable {
    var externalID: String
    var title: String
    var link: String?
    var summary: String?
    var contentHTML: String?
    var author: String?
    var publishedAt: Date?
    var imageURL: String?
    /// Compact structured payload for special sources (prediction-market
    /// gauges). Kept apart from `contentHTML` so it stays resident on the
    /// article instead of being offloaded to the content store.
    var sourceData: String? = nil
    /// The sync service's entry id, set only when this entry came from a
    /// service account's engine (`ServiceEntry.feedEntry`). Riding on
    /// FeedEntry keeps one merge path: service entries flow through
    /// `FeedStore.mergeEntries` exactly like RSS entries, so dedupe, topic
    /// evaluation, and notifications fire identically.
    var serviceEntryID: String? = nil
}

struct FeedParseResult: Sendable {
    var title: String?
    var entries: [FeedEntry]
    /// Channel-level icon: RSS <image><url>, Atom <icon>/<logo>, JSON Feed
    /// icon/favicon. May be relative; callers resolve against the feed URL.
    var iconURL: String?
    var description: String?
    var language: String?
    /// RSS <lastBuildDate> or Atom feed-level <updated>.
    var lastBuildDate: Date?
    /// RSS <ttl>, the publisher's suggested refresh interval.
    var ttlMinutes: Int?
}

enum FeedParserError: Error {
    case unsupportedFormat
    case invalidData
}

final class FeedParser {
    private let dateParser = FeedDateParser()

    /// Parsing stops after this many entries when the feed is ordered
    /// newest-first. Matches `FeedStore.mergeEntries`' per-feed cap: entries
    /// past it would be evicted by the merge anyway, and multi-thousand-item
    /// podcast archives spent seconds building them.
    static let maxEntries = 500

    /// - Parameter textEncodingName: The HTTP response's charset, used only
    ///   when the payload fails to parse as declared and carries no XML
    ///   encoding declaration of its own.
    func parse(data: Data, url: URL, textEncodingName: String? = nil) throws -> FeedParseResult {
        // Only attempt JSON Feed decoding when the payload can actually be a
        // JSON object. JSONSerialization fails via a thrown NSError whose
        // construction is expensive, and nearly every feed is XML — paying
        // that exception-driven failure once per feed per refresh adds up.
        if Self.firstMeaningfulByte(of: data) == UInt8(ascii: "{"),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           json["version"] != nil {
            return parseJSONFeed(json: json, url: url)
        }

        let first = parseXML(data, url: url)
        if first.succeeded {
            guard first.delegate.recognizedFeed else { throw FeedParserError.invalidData }
            return first.result
        }

        // Malformed feed recovery. Real-world feeds ship bare ampersands,
        // HTML named entities, junk before the prolog, control characters,
        // truncated bodies, and undeclared Latin-1. Each step below only runs
        // after a failed parse, so well-formed feeds pay nothing.
        var best = first
        if let repaired = FeedXMLRepair.repaired(data) {
            let attempt = parseXML(repaired, url: url)
            if attempt.succeeded, attempt.delegate.recognizedFeed { return attempt.result }
            if attempt.partialCount > best.partialCount { best = attempt }
        }
        if let transcoded = FeedXMLRepair.transcodedToUTF8(data, textEncodingName: textEncodingName) {
            let source = FeedXMLRepair.repaired(transcoded) ?? transcoded
            let attempt = parseXML(source, url: url)
            if attempt.succeeded, attempt.delegate.recognizedFeed { return attempt.result }
            if attempt.partialCount > best.partialCount { best = attempt }
        }
        // A truncated or broken tail still yields every entry that closed
        // before the error.
        if best.partialCount > 0 { return best.result }

        throw FeedParserError.unsupportedFormat
    }

    private struct XMLAttempt {
        let delegate: FeedXMLParserDelegate
        let succeeded: Bool
        var partialCount: Int { delegate.recognizedFeed ? delegate.entries.count : 0 }
        var result: FeedParseResult {
            FeedParseResult(
                title: delegate.feedTitle,
                entries: delegate.entries,
                iconURL: delegate.feedIconURL,
                description: delegate.feedDescription,
                language: delegate.feedLanguage,
                lastBuildDate: delegate.feedLastBuildDate,
                ttlMinutes: delegate.feedTTLMinutes
            )
        }
    }

    private func parseXML(_ data: Data, url: URL) -> XMLAttempt {
        let parser = XMLParser(data: data)
        let delegate = FeedXMLParserDelegate(dateParser: dateParser, baseURL: url, maxEntries: Self.maxEntries)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let ok = parser.parse()
        // abortParsing() at the entry cap reports failure; it is a success.
        return XMLAttempt(delegate: delegate, succeeded: ok || delegate.stoppedAtEntryLimit)
    }

    /// First byte that could start actual content: skips a UTF-8 BOM and ASCII
    /// whitespace. Enough to distinguish a JSON Feed (`{`) from XML (`<`)
    /// without decoding the payload.
    private static func firstMeaningfulByte(of data: Data) -> UInt8? {
        var index = data.startIndex
        // UTF-8 BOM (EF BB BF) — JSONSerialization tolerates it, so keep
        // tolerating it here.
        if data.count >= 3, data[index] == 0xEF, data[data.index(index, offsetBy: 1)] == 0xBB,
           data[data.index(index, offsetBy: 2)] == 0xBF {
            index = data.index(index, offsetBy: 3)
        }
        while index < data.endIndex {
            switch data[index] {
            case 0x20, 0x09, 0x0A, 0x0D:
                index = data.index(after: index)
            default:
                return data[index]
            }
        }
        return nil
    }

    private func parseJSONFeed(json: [String: Any], url: URL) -> FeedParseResult {
        let title = json["title"] as? String
        let items = json["items"] as? [[String: Any]] ?? []
        let entries = items.compactMap { item -> FeedEntry? in
            let id = (item["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (item["id"] as? NSNumber)?.stringValue
                ?? item["url"] as? String
                ?? "missing-id-" + HexEncoding.string(SHA256.hash(data: Data([
                    item["title"] as? String ?? "", item["date_published"] as? String ?? "",
                    item["content_html"] as? String ?? item["content_text"] as? String ?? ""
                ].joined(separator: "\u{1}").utf8)))
            let rawTitle = item["title"] as? String ?? "Untitled"
            let cleanedTitle = FeedXMLParserDelegate.cleanLiteralText(rawTitle.decodingHTMLEntities())
            let title = cleanedTitle.isEmpty ? "Untitled" : cleanedTitle
            let link = item["url"] as? String ?? item["external_url"] as? String
            let summary = item["summary"] as? String
            let contentHTML = (item["content_html"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (item["content_text"] as? String).map(ReaderDocument.body(fromPlainText:))
            let rawAuthor = (item["author"] as? [String: Any])?["name"] as? String
                ?? (item["authors"] as? [[String: Any]])?.first?["name"] as? String
            let author = FeedBoilerplate.cleanAuthor(rawAuthor.map(FeedXMLParserDelegate.cleanInlineText))
            let dateString = item["date_published"] as? String ?? item["date_modified"] as? String
            let publishedAt = dateString.flatMap { dateParser.parse($0) }
            // Fall back to the first image attachment when no explicit image is set.
            let attachmentImage = (item["attachments"] as? [[String: Any]])?.first {
                (($0["mime_type"] as? String) ?? "").hasPrefix("image")
            }?["url"] as? String
            let rawImage = item["image"] as? String ?? item["banner_image"] as? String ?? attachmentImage
            let imageURL = rawImage.map { raw in
                URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: url)?.absoluteURL.absoluteString ?? raw
            }
            return FeedEntry(
                externalID: id,
                title: title,
                link: link.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL.absoluteString },
                summary: summary,
                contentHTML: contentHTML,
                author: author,
                publishedAt: publishedAt,
                imageURL: imageURL
            )
        }
        // JSON Feed distinguishes a large `icon` from a small `favicon`;
        // prefer the large one since the sidebar renders at 2x.
        let iconURL = json["icon"] as? String ?? json["favicon"] as? String
        return FeedParseResult(
            title: title,
            entries: entries,
            iconURL: iconURL,
            description: json["description"] as? String,
            language: json["language"] as? String
        )
    }
}

final class FeedXMLParserDelegate: NSObject, XMLParserDelegate {
    private let dateParser: FeedDateParser
    private(set) var entries: [FeedEntry] = []
    private(set) var feedTitle: String?
    private(set) var feedDescription: String?
    private(set) var feedLanguage: String?
    private(set) var feedLastBuildDate: Date?
    private(set) var feedTTLMinutes: Int?
    /// Channel icons by source, kept separate so preference is decided once at
    /// the end: Atom <icon> is square favicon-sized, RSS <image><url> is the
    /// site logo, Atom <logo> is usually 2:1 and only used when nothing else
    /// exists.
    private var atomIcon: String?
    private var channelImageURL: String?
    private var atomLogo: String?

    var feedIconURL: String? {
        atomIcon ?? channelImageURL ?? atomLogo
    }

    private(set) var recognizedFeed = false
    private let documentURL: URL?
    private var baseStack: [URL?] = []
    private var attributesStack: [[String: String]] = []
    private var markupStack: [String] = []
    private var titleIsLiteral = false
    private var elementStack: [String] = []
    private var textStack: [String] = []
    private var elementHasChildStack: [Bool] = []
    private var currentEntry: FeedEntry?
    private var isInItem = false
    private var isInEntry = false
    private var itemRootDepth: Int?
    private var entryRootDepth: Int?
    private var authorDepth: Int?
    /// True once the entry's link came from an Atom rel="alternate" (or
    /// unqualified) link, so rel="enclosure"/"replies" links can't replace it.
    private var linkIsCanonical = false
    /// True while the entry's image came from a media:thumbnail, which a
    /// full-size media:content image is allowed to upgrade.
    private var imageCameFromThumbnail = false

    /// Entry body awaiting URL resolution. RSS items commonly carry both a
    /// `description` and a `content:encoded`; resolving (a SwiftSoup parse)
    /// happens once at finalize for whichever wins, not once per element.
    private var pendingBody: (markup: String, base: URL?)?
    private let maxEntries: Int?
    /// Set when parsing was aborted at `maxEntries`; the caller treats the
    /// resulting parse "failure" as success.
    private(set) var stoppedAtEntryLimit = false

    init(dateParser: FeedDateParser, baseURL: URL? = nil, maxEntries: Int? = nil) {
        self.dateParser = dateParser
        self.documentURL = baseURL
        self.maxEntries = maxEntries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let currentElement = normalizedName(elementName, namespaceURI: namespaceURI, qualifiedName: qName)
        if !elementHasChildStack.isEmpty {
            elementHasChildStack[elementHasChildStack.count - 1] = true
        }
        let inheritedBase = baseStack.last ?? documentURL
        let effectiveBase = attributeDict["xml:base"].flatMap { URL(string: $0, relativeTo: inheritedBase)?.absoluteURL } ?? inheritedBase
        baseStack.append(effectiveBase)
        attributesStack.append(attributeDict)
        markupStack.append("")
        elementStack.append(currentElement)
        if elementStack.count == 1 { recognizedFeed = ["rss", "feed", "rdf:rdf"].contains(currentElement) }
        textStack.append("")
        elementHasChildStack.append(false)

        if currentEntry == nil, currentElement == "item" {
            isInItem = true
            itemRootDepth = elementStack.count
            authorDepth = nil
            titleIsLiteral = false
            linkIsCanonical = false
            currentEntry = FeedEntry(externalID: "", title: "Untitled", link: nil, summary: nil, contentHTML: nil, author: nil, publishedAt: nil, imageURL: nil)
            pendingBody = nil
        } else if currentEntry == nil, currentElement == "entry" {
            isInEntry = true
            entryRootDepth = elementStack.count
            authorDepth = nil
            titleIsLiteral = false
            linkIsCanonical = false
            currentEntry = FeedEntry(externalID: "", title: "Untitled", link: nil, summary: nil, contentHTML: nil, author: nil, publishedAt: nil, imageURL: nil)
            pendingBody = nil
        }

        if (isInItem || isInEntry), currentElement == "author", isDirectEntryChild {
            authorDepth = elementStack.count
        }

        if !(isInItem || isInEntry) {
            // Atom carries the feed language as an attribute, not an element.
            if currentElement == "feed", let lang = attributeDict["xml:lang"], !lang.isEmpty {
                feedLanguage = lang
            }
            // Podcast feeds commonly declare their artwork only via itunes:image.
            if currentElement == "itunes:image", parentName == "channel" || parentName == "feed",
               let href = attributeDict["href"], !href.isEmpty, channelImageURL == nil {
                channelImageURL = href
            }
        }

        if isInItem || isInEntry, isDirectEntryChild || isMediaElement(currentElement) {
            if currentElement == "link" {
                let rel = attributeDict["rel"]
                if let href = attributeDict["href"], !href.isEmpty {
                    let isCanonical = rel == nil || rel == "alternate"
                    if isCanonical {
                        currentEntry?.link = resolved(href)
                        linkIsCanonical = true
                    } else if rel != "self", currentEntry?.link == nil {
                        currentEntry?.link = resolved(href)
                    }
                }
            }
            if currentElement == "enclosure" {
                if let url = attributeDict["url"], currentEntry?.imageURL == nil {
                    let type = attributeDict["type"] ?? ""
                    if type.starts(with: "image") || (type.isEmpty && Self.looksLikeImageURL(url)) {
                        currentEntry?.imageURL = resolved(url)
                    }
                }
            }
            if currentElement == "media:content" || currentElement == "media:thumbnail" {
                if let url = attributeDict["url"] {
                    let medium = attributeDict["medium"]
                    let type = attributeDict["type"] ?? ""
                    let isImage = medium == "image" || type.starts(with: "image")
                        || (medium == nil && type.isEmpty)
                        || currentElement == "media:thumbnail"
                    // First image wins, with one exception: a full-size
                    // media:content image may upgrade an earlier low-res
                    // media:thumbnail. It must never replace another full
                    // image — galleries list secondary photos after the hero.
                    let isFullImage = currentElement == "media:content" && (medium == "image" || type.starts(with: "image"))
                    if isImage, currentEntry?.imageURL == nil || (isFullImage && imageCameFromThumbnail) {
                        currentEntry?.imageURL = resolved(url)
                        imageCameFromThumbnail = currentElement == "media:thumbnail"
                    }
                }
            }
            if currentElement == "itunes:image" {
                if let href = attributeDict["href"], currentEntry?.imageURL == nil {
                    currentEntry?.imageURL = resolved(href)
                }
            }

        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !textStack.isEmpty else { return }
        textStack[textStack.count - 1] += string
        markupStack[markupStack.count - 1] += Self.xmlEscaped(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let text = String(data: CDATABlock, encoding: .utf8), !textStack.isEmpty else { return }
        textStack[textStack.count - 1] += text
        markupStack[markupStack.count - 1] += Self.xmlEscaped(text)
    }

    /// Elements whose accumulated text is never read. Their children's text
    /// is not bubbled into them, so a channel doesn't end up holding (and
    /// trimming) a copy of the whole feed's text.
    private static let containerElements: Set<String> = ["rss", "channel", "feed", "item", "entry", "rdf:rdf"]

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = normalizedName(elementName, namespaceURI: namespaceURI, qualifiedName: qName)
        let depth = elementStack.count
        let text = Self.containerElements.contains(name)
            ? ""
            : (textStack.last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let hadChildren = elementHasChildStack.last ?? false

        if isInItem || isInEntry {
            if isDirectEntryChild(atDepth: depth) {
                switch name {
                case "title":
                    titleIsLiteral = isInEntry && (attributesStack.last?["type"] ?? "text") == "text"
                    if !text.isEmpty { currentEntry?.title = text }
                case "link":
                    if !linkIsCanonical, !text.isEmpty {
                        currentEntry?.link = resolved(text)
                        linkIsCanonical = true
                    }
                case "guid", "id":
                    if !text.isEmpty { currentEntry?.externalID = text }
                    if name == "guid", currentEntry?.link == nil,
                       attributesStack.last?["isPermaLink"]?.lowercased() != "false",
                       let url = URL(string: text),
                       ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil {
                        currentEntry?.link = url.absoluteString
                    }
                case "description", "summary":
                    if !text.isEmpty, !FeedBoilerplate.isPlaceholder(text) {
                        currentEntry?.summary = hadChildren ? markupStack.last : text
                        // RSS descriptions frequently contain the full formatted body.
                        if pendingBody == nil {
                            pendingBody = bodyMarkup(text: text, hadChildren: hadChildren)
                        }
                    }
                case "content", "content:encoded":
                    if !text.isEmpty || hadChildren {
                        pendingBody = bodyMarkup(text: text, hadChildren: hadChildren)
                    }
                case "author":
                    if !hadChildren, !text.isEmpty { currentEntry?.author = text }
                case "dc:creator":
                    if !text.isEmpty { currentEntry?.author = text }
                case "pubdate", "published", "dc:date":
                    if let date = dateParser.parse(text) { currentEntry?.publishedAt = date }
                case "updated":
                    // Atom's <updated> is a fallback — don't clobber <published>.
                    if currentEntry?.publishedAt == nil, let date = dateParser.parse(text) {
                        currentEntry?.publishedAt = date
                    }
                default:
                    break
                }
            } else if let authorDepth, depth == authorDepth + 1, localName(name) == "name" {
                if !text.isEmpty { currentEntry?.author = text }
            }
        } else if parentName == "channel" || parentName == "feed" {
            handleChannelElement(name: name, text: text)
        } else if name == "url", parentName == "image", grandparentName == "channel" {
            if channelImageURL == nil, !text.isEmpty { channelImageURL = text }
        }

        if name == "item", depth == itemRootDepth {
            finalizeCurrentEntry(parser)
            isInItem = false
            itemRootDepth = nil
        }

        if name == "entry", depth == entryRootDepth {
            finalizeCurrentEntry(parser)
            isInEntry = false
            entryRootDepth = nil
        }

        if let authorDepth, depth == authorDepth, name == "author" {
            self.authorDepth = nil
        }

        popElement()
    }

    /// Feed-level (channel) metadata. Element names arrive lowercased. First
    /// value wins throughout so nested structures (e.g. an <image><title>)
    /// can't overwrite what the channel already declared.
    private func handleChannelElement(name: String, text: String) {
        switch name {
        case "title":
            if feedTitle == nil, !text.isEmpty { feedTitle = Self.cleanInlineText(text) }
        case "description", "subtitle":
            if feedDescription == nil, !text.isEmpty { feedDescription = Self.cleanInlineText(text) }
        case "language", "dc:language":
            if feedLanguage == nil, !text.isEmpty { feedLanguage = text }
        case "icon":
            if atomIcon == nil, !text.isEmpty { atomIcon = text }
        case "logo":
            if atomLogo == nil, !text.isEmpty { atomLogo = text }
        case "lastbuilddate", "updated":
            if feedLastBuildDate == nil, let date = dateParser.parse(text) { feedLastBuildDate = date }
        case "ttl":
            if feedTTLMinutes == nil, let minutes = Int(text), minutes > 0 { feedTTLMinutes = minutes }
        default:
            break
        }
    }

    /// Clean and store the entry under construction. Titles and authors arrive
    /// from many feeds with embedded markup, double-encoded entities, and stray
    /// control characters; normalize them once here so every downstream view
    /// gets plain readable text.
    private func finalizeCurrentEntry(_ parser: XMLParser) {
        defer {
            currentEntry = nil
            pendingBody = nil
            authorDepth = nil
            titleIsLiteral = false
            linkIsCanonical = false
            imageCameFromThumbnail = false
        }
        guard var entry = currentEntry else { return }
        if let pendingBody {
            entry.contentHTML = FeedMarkup.resolvingURLs(in: pendingBody.markup, baseURL: pendingBody.base)
        }
        entry.title = titleIsLiteral ? Self.cleanLiteralText(entry.title) : Self.cleanInlineText(entry.title)
        if entry.title.isEmpty { entry.title = "Untitled" }
        if let author = entry.author {
            entry.author = FeedBoilerplate.cleanAuthor(Self.cleanInlineText(author))
        }
        entry.link = entry.link?.trimmingCharacters(in: .whitespacesAndNewlines)
        entry.imageURL = entry.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        if entry.externalID.isEmpty {
            entry.externalID = entry.link ?? Self.fallbackExternalID(for: entry)
        }
        entries.append(entry)
        // Stop at the cap, but only while the feed reads newest-first (or is
        // undated): an oldest-first archive keeps parsing so its newest
        // entries, at the end, aren't the ones dropped.
        if let maxEntries, entries.count >= maxEntries, !stoppedAtEntryLimit {
            let firstDate = entries.first?.publishedAt ?? .distantFuture
            let lastDate = entries.last?.publishedAt ?? .distantPast
            if firstDate >= lastDate {
                stoppedAtEntryLimit = true
                parser.abortParsing()
            }
        }
    }

    /// Identity for an entry with neither guid nor link. The title alone
    /// collided for recurring headlines ("Daily Briefing"), merging distinct
    /// stories into one article; date and summary prefix separate them while
    /// staying stable across refreshes.
    static func fallbackExternalID(for entry: FeedEntry) -> String {
        let date = entry.publishedAt.map { String(Int($0.timeIntervalSince1970)) } ?? ""
        let summary = String((entry.summary ?? "").prefix(200))
        let seed = [entry.title, date, summary].joined(separator: "\u{1}")
        return "missing-id-" + HexEncoding.string(SHA256.hash(data: Data(seed.utf8)))
    }

    /// Single-line text cleanup: strip tags, decode entities (twice, for the
    /// common `&amp;#8217;` double-encoding), drop junk characters, and
    /// collapse runs of whitespace.
    static func cleanLiteralText(_ raw: String) -> String {
        raw.sanitizingProblematicCharacters().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func cleanInlineText(_ raw: String) -> String {
        var text = raw.strippingHTML()
        if text.contains("&") {
            text = text.decodingHTMLEntities()
        }
        // Collapse every whitespace run (newlines, NBSP, doubled spaces).
        return text.sanitizingProblematicCharacters()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func looksLikeImageURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        let path = lower.components(separatedBy: "?").first ?? lower
        return [".jpg", ".jpeg", ".png", ".gif", ".webp", ".avif"].contains { path.hasSuffix($0) }
    }

    private func normalizedName(_ elementName: String, namespaceURI: String?, qualifiedName qName: String?) -> String {
        switch namespaceURI {
        case "http://www.w3.org/2005/Atom", "http://purl.org/rss/1.0/": return elementName.lowercased()
        case "http://purl.org/rss/1.0/modules/content/": return "content:" + elementName.lowercased()
        case "http://search.yahoo.com/mrss/": return "media:" + elementName.lowercased()
        case "http://purl.org/dc/elements/1.1/": return "dc:" + elementName.lowercased()
        default: break
        }
        let name = qName?.isEmpty == false ? qName! : elementName
        return name.lowercased()
    }

    private var currentRootDepth: Int? {
        itemRootDepth ?? entryRootDepth
    }

    private var isDirectEntryChild: Bool {
        isDirectEntryChild(atDepth: elementStack.count)
    }

    private func isDirectEntryChild(atDepth depth: Int) -> Bool {
        guard let rootDepth = currentRootDepth else { return false }
        return depth == rootDepth + 1
    }

    private func isMediaElement(_ name: String) -> Bool {
        name == "media:content" || name == "media:thumbnail"
    }

    private var parentName: String? {
        guard elementStack.count >= 2 else { return nil }
        return elementStack[elementStack.count - 2]
    }

    private var grandparentName: String? {
        guard elementStack.count >= 3 else { return nil }
        return elementStack[elementStack.count - 3]
    }

    private func localName(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init) ?? name
    }

    private func resolved(_ value: String) -> String? {
        URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: baseStack.last ?? documentURL)?.absoluteURL.absoluteString
    }

    private static func xmlEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// The element's body markup plus the base it resolves against; resolution
    /// itself is deferred to `finalizeCurrentEntry`.
    private func bodyMarkup(text: String, hadChildren: Bool) -> (markup: String, base: URL?) {
        let type = attributesStack.last?["type"]?.lowercased() ?? (isInEntry ? "text" : "html")
        let markup: String
        if hadChildren {
            markup = markupStack.last ?? ""
        } else if type == "text" || type == "text/plain" {
            markup = ReaderDocument.body(fromPlainText: text)
        } else {
            markup = text
        }
        return (markup, baseStack.last ?? documentURL)
    }

    private func popElement() {
        guard let name = elementStack.last else { return }
        let attributes = attributesStack.last ?? [:]
        let markup = markupStack.popLast() ?? ""
        let rawText = textStack.popLast() ?? ""
        let tag = localName(name)
        let serializedAttributes = attributes.sorted { $0.key < $1.key }.compactMap { key, value -> String? in
            guard !key.hasPrefix("xmlns"), key != "xml:base" else { return nil }
            let value = ["srcset", "data-srcset"].contains(key)
                ? FeedMarkup.resolvedSrcset(value, baseURL: baseStack.last ?? documentURL)
                : (["src", "href", "data-src", "data-original"].contains(key) && !value.hasPrefix("#") ? (resolved(value) ?? value) : value)
            return " \(key == "xml:lang" ? "lang" : key)=\"\(Self.xmlEscaped(value))\""
        }.joined()
        _ = elementStack.popLast()
        _ = attributesStack.popLast()
        _ = baseStack.popLast()
        _ = elementHasChildStack.popLast()
        if !textStack.isEmpty, let parent = elementStack.last, !Self.containerElements.contains(parent) {
            textStack[textStack.count - 1] += rawText
        }
        if !markupStack.isEmpty {
            let closing = ["img", "br", "hr", "source", "wbr", "input", "meta", "link"].contains(tag) ? "" : "</\(tag)>"
            markupStack[markupStack.count - 1] += "<\(tag)\(serializedAttributes)>\(markup)\(closing)"
        }
    }

}

final class FeedDateParser {
    /// One FeedParser (and so one FeedDateParser) serves every concurrent
    /// refresh task; DateFormatter use and the lazy regional table below
    /// are serialized here.
    private let lock = NSLock()

    private static func formatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    /// RFC 822 shapes that lead with a weekday name.
    private let weekdayFormatters: [DateFormatter] = [
        formatter("EEE, dd MMM yyyy HH:mm:ss Z"),
        formatter("EEE, dd MMM yyyy HH:mm:ss zzz"),
        formatter("EEE, dd MMM yyyy HH:mm Z"),
        formatter("EEE, dd MMM yyyy HH:mm zzz"),
        formatter("EEE, dd MMM yy HH:mm:ss Z"),
        // RFC 822 dates that omit the timezone entirely (assume GMT).
        formatter("EEE, dd MMM yyyy HH:mm:ss")
    ]

    /// RFC 822 shapes with the weekday omitted ("10 Jun 2025 04:00 +0000").
    private let dayFirstFormatters: [DateFormatter] = [
        formatter("dd MMM yyyy HH:mm:ss Z"),
        formatter("dd MMM yyyy HH:mm:ss zzz"),
        formatter("dd MMM yyyy HH:mm Z"),
        formatter("dd MMM yyyy HH:mm zzz")
    ]

    /// ISO 8601 variants the ISO8601DateFormatter pair rejects.
    private let isoLikeFormatters: [DateFormatter] = [
        formatter("yyyy-MM-dd'T'HH:mm:ssZ"),
        formatter("yyyy-MM-dd'T'HH:mm:ss.SSSZ"),
        // Minute precision with offset: "2025-06-10T04:00+00:00".
        formatter("yyyy-MM-dd'T'HH:mmZZZZZ"),
        formatter("yyyy-MM-dd'T'HH:mm:ss"),
        formatter("yyyy-MM-dd HH:mm:ss Z"),
        formatter("yyyy-MM-dd HH:mm:ss"),
        formatter("yyyy-MM-dd")
    ]

    private let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private let isoFormatterWithoutFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// Standard-time US abbreviations some publishers stamp on Eastern/Central/
    /// Mountain/Pacific *local* wall-clock times year round (ESPN writes
    /// "EST" in October, when the zone is actually on daylight time). Read
    /// literally, "EST" lands an hour ahead of reality and the story shows
    /// as future-dated. These are interpreted as the region's wall clock, DST
    /// aware, which equals the literal reading in winter and corrects it in
    /// summer. Explicit daylight abbreviations (EDT...) keep their offsets.
    private static let regionalZones: [String: TimeZone] = [
        "EST": TimeZone(identifier: "America/New_York")!,
        "CST": TimeZone(identifier: "America/Chicago")!,
        "MST": TimeZone(identifier: "America/Denver")!,
        "PST": TimeZone(identifier: "America/Los_Angeles")!,
        // Abbreviations DateFormatter's "zzz" does not recognise, which left
        // every item undated (Sky Sports stamps "BST"). Fixed literal offsets.
        "BST": TimeZone(secondsFromGMT: 3600)!,
        "CET": TimeZone(secondsFromGMT: 3600)!,
        "CEST": TimeZone(secondsFromGMT: 7200)!,
        "EET": TimeZone(secondsFromGMT: 7200)!,
        "EEST": TimeZone(secondsFromGMT: 10800)!,
        "JST": TimeZone(secondsFromGMT: 32400)!,
        "KST": TimeZone(secondsFromGMT: 32400)!,
        "AEST": TimeZone(secondsFromGMT: 36000)!,
        "AEDT": TimeZone(secondsFromGMT: 39600)!
    ]

    private lazy var regionalFormatters: [String: [DateFormatter]] = {
        var result: [String: [DateFormatter]] = [:]
        for (abbr, zone) in Self.regionalZones {
            result[abbr] = ["EEE, dd MMM yyyy HH:mm:ss", "EEE, dd MMM yyyy HH:mm",
                            "dd MMM yyyy HH:mm:ss", "dd MMM yyyy HH:mm"].map {
                let f = Self.formatter($0)
                f.timeZone = zone
                return f
            }
        }
        return result
    }()

    private func parseRegionalAbbreviation(_ trimmed: String) -> Date? {
        guard trimmed.utf8.count > 4, let space = trimmed.lastIndex(of: " ") else { return nil }
        let abbr = trimmed[trimmed.index(after: space)...].uppercased()
        guard (3...4).contains(abbr.utf8.count), let formatters = regionalFormatters[abbr] else { return nil }
        return firstMatch(String(trimmed[..<space]), in: formatters)
    }

    func parse(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let date = parseRegionalAbbreviation(trimmed) { return date }
        guard let first = trimmed.utf8.first else { return nil }
        // Dispatch on shape so the common case hits its formatter first:
        // RSS dates lead with a weekday letter, ISO dates with a 4-digit
        // year. Each failed DateFormatter attempt costs a few microseconds,
        // and RSS dates used to try both ISO formatters before their own.
        // Shapes that can't match a group skip it entirely: a weekday
        // pattern never matches a digit-led string and vice versa.
        let isDigit = first >= UInt8(ascii: "0") && first <= UInt8(ascii: "9")
        let isLetter = (first | 0x20) >= UInt8(ascii: "a") && (first | 0x20) <= UInt8(ascii: "z")
        if isDigit {
            let bytes = Array(trimmed.utf8.prefix(5))
            if bytes.count == 5, bytes[4] == UInt8(ascii: "-") {
                return parseISO(trimmed) ?? firstMatch(trimmed, in: dayFirstFormatters)
            }
            return firstMatch(trimmed, in: dayFirstFormatters) ?? parseISO(trimmed)
        }
        if isLetter {
            return firstMatch(trimmed, in: weekdayFormatters)
        }
        return parseISO(trimmed) ?? firstMatch(trimmed, in: weekdayFormatters) ?? firstMatch(trimmed, in: dayFirstFormatters)
    }

    private func parseISO(_ value: String) -> Date? {
        if let date = isoFormatterWithoutFractionalSeconds.date(from: value) { return date }
        if let date = isoFormatter.date(from: value) { return date }
        return firstMatch(value, in: isoLikeFormatters)
    }

    private func firstMatch(_ value: String, in formatters: [DateFormatter]) -> Date? {
        for formatter in formatters {
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}

/// Byte-level repairs for feeds XMLParser rejects. Only invoked after a
/// failed parse, so well-formed feeds never pay for the extra pass.
enum FeedXMLRepair {
    /// Returns repaired bytes, or nil when nothing needed changing:
    /// - drops anything before the first `<` (whitespace/junk ahead of the prolog)
    /// - escapes `&` that doesn't start a valid reference
    /// - rewrites HTML named entities (`&nbsp;`, `&mdash;`...) as numeric refs
    /// - drops C0 control characters (except tab/LF/CR), which XML 1.0 forbids
    ///   even inside CDATA, along with numeric references to them
    /// CDATA sections and comments are copied through apart from control removal.
    static func repaired(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty, !isUTF16(bytes) else { return nil }
        guard let start = bytes.firstIndex(of: UInt8(ascii: "<")) else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 64)
        var i = start
        let n = bytes.count

        func hasPrefix(_ p: [UInt8], at index: Int) -> Bool {
            guard index + p.count <= n else { return false }
            for k in 0..<p.count where bytes[index + k] != p[k] { return false }
            return true
        }
        func copyVerbatim(until terminator: [UInt8]) {
            while i < n {
                if hasPrefix(terminator, at: i) {
                    out.append(contentsOf: terminator)
                    i += terminator.count
                    return
                }
                let b = bytes[i]
                if !isForbiddenControl(b) { out.append(b) }
                i += 1
            }
        }

        while i < n {
            let b = bytes[i]
            if b == UInt8(ascii: "<") {
                if hasPrefix(cdataOpen, at: i) {
                    out.append(contentsOf: cdataOpen)
                    i += cdataOpen.count
                    copyVerbatim(until: cdataClose)
                    continue
                }
                if hasPrefix(commentOpen, at: i) {
                    out.append(contentsOf: commentOpen)
                    i += commentOpen.count
                    copyVerbatim(until: commentClose)
                    continue
                }
                out.append(b)
                i += 1
            } else if b == UInt8(ascii: "&") {
                i = repairReference(bytes, at: i, into: &out)
            } else if isForbiddenControl(b) {
                i += 1
            } else {
                out.append(b)
                i += 1
            }
        }
        guard out != bytes else { return nil }
        return Data(out)
    }

    /// Re-encodes a payload whose bytes aren't the UTF-8 XML assumes, or nil
    /// when that isn't the problem. Payloads that declare a non-UTF-8
    /// encoding are left to XMLParser, which honors the declaration.
    /// - Declared (or HTTP-declared) UTF-8 with stray invalid bytes, or
    ///   undeclared bytes that are otherwise UTF-8: decode lossily so one
    ///   bad byte doesn't turn every accented character into mojibake.
    /// - Undeclared and not UTF-8: the HTTP charset, else Windows-1252 (a
    ///   superset of Latin-1 in practice).
    static func transcodedToUTF8(_ data: Data, textEncodingName: String?) -> Data? {
        let bytes = [UInt8](data)
        guard !bytes.isEmpty, !isUTF16(bytes) else { return nil }
        let declared = declaredEncoding(bytes)
        if let declared, !isUTF8Name(declared) { return nil }
        let scan = utf8Scan(bytes)
        guard !scan.valid else { return nil }

        let httpEncoding = textEncodingName.flatMap(stringEncoding(ianaName:))
        let text: String?
        if declared != nil || scan.multibyteSequences > 0 || httpEncoding == .utf8 {
            text = String(decoding: bytes, as: UTF8.self)
        } else {
            text = String(data: data, encoding: httpEncoding ?? .windowsCP1252)
                ?? String(data: data, encoding: .isoLatin1)
        }
        guard let text else { return nil }
        return Data(text.utf8)
    }

    // MARK: - Helpers

    private static let cdataOpen = Array("<![CDATA[".utf8)
    private static let cdataClose = Array("]]>".utf8)
    private static let commentOpen = Array("<!--".utf8)
    private static let commentClose = Array("-->".utf8)
    private static let ampEscape = Array("&amp;".utf8)

    private static func isForbiddenControl(_ b: UInt8) -> Bool {
        b < 0x20 && b != 0x09 && b != 0x0A && b != 0x0D
    }

    private static func isUTF16(_ bytes: [UInt8]) -> Bool {
        guard bytes.count >= 2 else { return false }
        return (bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF)
            || (bytes[0] == 0x00 && bytes[1] == 0x3C) || (bytes[0] == 0x3C && bytes[1] == 0x00)
    }

    /// Handles the `&` at `start`; returns the index to continue from.
    private static func repairReference(_ bytes: [UInt8], at start: Int, into out: inout [UInt8]) -> Int {
        let n = bytes.count
        var j = start + 1
        let limit = min(n, start + 34)
        if j < n, bytes[j] == UInt8(ascii: "#") {
            j += 1
            var hex = false
            if j < n, bytes[j] == UInt8(ascii: "x") || bytes[j] == UInt8(ascii: "X") { hex = true; j += 1 }
            let digitsStart = j
            var value: UInt32 = 0
            var overflow = false
            while j < limit, let d = digitValue(bytes[j], hex: hex) {
                let (m, o1) = value.multipliedReportingOverflow(by: hex ? 16 : 10)
                let (s, o2) = m.addingReportingOverflow(d)
                overflow = overflow || o1 || o2
                value = s
                j += 1
            }
            if j > digitsStart, j < n, bytes[j] == UInt8(ascii: ";"), !overflow {
                if isAllowedXMLChar(value) {
                    out.append(contentsOf: bytes[start...j])
                }
                // A reference to a forbidden character is dropped outright.
                return j + 1
            }
            out.append(contentsOf: ampEscape)
            return start + 1
        }
        let nameStart = j
        while j < limit, isNameByte(bytes[j], first: j == nameStart) { j += 1 }
        if j > nameStart, j < n, bytes[j] == UInt8(ascii: ";") {
            let name = String(decoding: bytes[nameStart..<j], as: UTF8.self)
            if ["amp", "lt", "gt", "quot", "apos"].contains(name) {
                out.append(contentsOf: bytes[start...j])
                return j + 1
            }
            if let codePoint = htmlEntities[name] {
                out.append(contentsOf: Array("&#\(codePoint);".utf8))
                return j + 1
            }
        }
        out.append(contentsOf: ampEscape)
        return start + 1
    }

    private static func digitValue(_ b: UInt8, hex: Bool) -> UInt32? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return UInt32(b - UInt8(ascii: "0"))
        case UInt8(ascii: "a")...UInt8(ascii: "f") where hex: return UInt32(b - UInt8(ascii: "a") + 10)
        case UInt8(ascii: "A")...UInt8(ascii: "F") where hex: return UInt32(b - UInt8(ascii: "A") + 10)
        default: return nil
        }
    }

    private static func isNameByte(_ b: UInt8, first: Bool) -> Bool {
        let lower = b | 0x20
        if lower >= UInt8(ascii: "a") && lower <= UInt8(ascii: "z") { return true }
        return !first && b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9")
    }

    private static func isAllowedXMLChar(_ v: UInt32) -> Bool {
        v == 0x9 || v == 0xA || v == 0xD || (0x20...0xD7FF).contains(v)
            || (0xE000...0xFFFD).contains(v) || (0x10000...0x10FFFF).contains(v)
    }

    /// The `encoding` pseudo-attribute of a leading XML declaration.
    private static func declaredEncoding(_ bytes: [UInt8]) -> String? {
        let head = String(decoding: bytes.prefix(256), as: UTF8.self)
        guard let declStart = head.range(of: "<?xml"),
              let declEnd = head.range(of: "?>", range: declStart.upperBound..<head.endIndex) else { return nil }
        let decl = head[declStart.upperBound..<declEnd.lowerBound]
        guard let key = decl.range(of: "encoding") else { return nil }
        let rest = decl[key.upperBound...].drop { $0 == " " || $0 == "=" }
        guard let quote = rest.first, quote == "\"" || quote == "'" else { return nil }
        return String(rest.dropFirst().prefix { $0 != quote }).lowercased()
    }

    private static func isUTF8Name(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "utf-8" || lower == "utf8"
    }

    private static func stringEncoding(ianaName: String) -> String.Encoding? {
        let cf = CFStringConvertIANACharSetNameToEncoding(ianaName as CFString)
        guard cf != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    /// One pass: whether the bytes are valid UTF-8, and how many well-formed
    /// multi-byte sequences they contain (evidence the payload is UTF-8 with
    /// a glitch rather than a legacy single-byte encoding).
    private static func utf8Scan(_ bytes: [UInt8]) -> (valid: Bool, multibyteSequences: Int) {
        var valid = true
        var multibyte = 0
        var i = 0
        let n = bytes.count
        while i < n {
            let b = bytes[i]
            if b < 0x80 { i += 1; continue }
            let length: Int
            switch b {
            case 0xC2...0xDF: length = 2
            case 0xE0...0xEF: length = 3
            case 0xF0...0xF4: length = 4
            default: length = 0
            }
            guard length > 0, i + length <= n,
                  bytes[(i + 1)..<(i + length)].allSatisfy({ $0 & 0xC0 == 0x80 }) else {
                valid = false
                i += 1
                continue
            }
            multibyte += 1
            i += length
        }
        return (valid, multibyte)
    }

    /// HTML named entities feeds commonly leak into XML, as code points.
    private static let htmlEntities: [String: UInt32] = [
        "nbsp": 160, "iexcl": 161, "cent": 162, "pound": 163, "curren": 164, "yen": 165,
        "brvbar": 166, "sect": 167, "uml": 168, "copy": 169, "ordf": 170, "laquo": 171,
        "not": 172, "shy": 173, "reg": 174, "macr": 175, "deg": 176, "plusmn": 177,
        "sup2": 178, "sup3": 179, "acute": 180, "micro": 181, "para": 182, "middot": 183,
        "cedil": 184, "sup1": 185, "ordm": 186, "raquo": 187, "frac14": 188, "frac12": 189,
        "frac34": 190, "iquest": 191, "Agrave": 192, "Aacute": 193, "Acirc": 194, "Atilde": 195,
        "Auml": 196, "Aring": 197, "AElig": 198, "Ccedil": 199, "Egrave": 200, "Eacute": 201,
        "Ecirc": 202, "Euml": 203, "Igrave": 204, "Iacute": 205, "Icirc": 206, "Iuml": 207,
        "ETH": 208, "Ntilde": 209, "Ograve": 210, "Oacute": 211, "Ocirc": 212, "Otilde": 213,
        "Ouml": 214, "times": 215, "Oslash": 216, "Ugrave": 217, "Uacute": 218, "Ucirc": 219,
        "Uuml": 220, "Yacute": 221, "THORN": 222, "szlig": 223, "agrave": 224, "aacute": 225,
        "acirc": 226, "atilde": 227, "auml": 228, "aring": 229, "aelig": 230, "ccedil": 231,
        "egrave": 232, "eacute": 233, "ecirc": 234, "euml": 235, "igrave": 236, "iacute": 237,
        "icirc": 238, "iuml": 239, "eth": 240, "ntilde": 241, "ograve": 242, "oacute": 243,
        "ocirc": 244, "otilde": 245, "ouml": 246, "divide": 247, "oslash": 248, "ugrave": 249,
        "uacute": 250, "ucirc": 251, "uuml": 252, "yacute": 253, "thorn": 254, "yuml": 255,
        "OElig": 338, "oelig": 339, "Scaron": 352, "scaron": 353, "Yuml": 376, "fnof": 402,
        "circ": 710, "tilde": 732, "Alpha": 913, "Beta": 914, "Gamma": 915, "Delta": 916,
        "Omega": 937, "alpha": 945, "beta": 946, "gamma": 947, "delta": 948, "pi": 960,
        "sigma": 963, "omega": 969, "mu": 956, "lambda": 955, "theta": 952,
        "ensp": 8194, "emsp": 8195, "thinsp": 8201, "zwnj": 8204, "zwj": 8205, "lrm": 8206,
        "rlm": 8207, "ndash": 8211, "mdash": 8212, "lsquo": 8216, "rsquo": 8217, "sbquo": 8218,
        "ldquo": 8220, "rdquo": 8221, "bdquo": 8222, "dagger": 8224, "Dagger": 8225,
        "bull": 8226, "hellip": 8230, "permil": 8240, "prime": 8242, "Prime": 8243,
        "lsaquo": 8249, "rsaquo": 8250, "oline": 8254, "frasl": 8260, "euro": 8364,
        "trade": 8482, "larr": 8592, "uarr": 8593, "rarr": 8594, "darr": 8595, "harr": 8596,
        "minus": 8722, "infin": 8734, "ne": 8800, "le": 8804, "ge": 8805, "asymp": 8776,
        "sum": 8721, "prod": 8719, "radic": 8730, "part": 8706, "int": 8747, "loz": 9674,
        "spades": 9824, "clubs": 9827, "hearts": 9829, "diams": 9830
    ]
}
