// RecipeFeed.swift — bounded RSS 2.0 / Atom parsing for the Recipe Feeds inbox (pure; Foundation only).
//
// Feed text is untrusted. Parsing never resolves external entities and refuses any document that
// declares a DOCTYPE/ENTITY (so no XXE and no entity-expansion bombs). Sizes and entry counts are
// capped, every entry link must be a public HTTPS URL, and only plain text is kept: markup in
// titles/summaries is stripped. A feed entry is a preview, never a saved recipe.
import Foundation

nonisolated struct FeedEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String            // stable: guid/id when present, else the link
    var title: String
    var link: String          // https URL
    var summary: String
    var published: Date?
}

nonisolated enum RecipeFeedError: Error, Equatable {
    case tooLarge, notXML, unsafeDocument, notAFeed, badURL, badContentType, offline, http(Int), tooManyRedirects, other
}

nonisolated enum RecipeFeedParser {
    static let maxBytes = 1_000_000
    static let maxEntries = 50
    static let maxTitle = 200, maxSummary = 400, maxLink = 2048

    static let acceptedContentTypes = ["application/rss+xml", "application/atom+xml", "application/xml", "text/xml", "application/rdf+xml"]

    /// `contentType` may be nil (some feeds omit it); html/json/etc. are refused when present.
    static func contentTypeAllowed(_ mime: String?) -> Bool {
        guard let m = mime?.lowercased().split(separator: ";").first.map(String.init) else { return true }
        return acceptedContentTypes.contains(m) || m == "binary/octet-stream" || m == "application/octet-stream"
    }

    static func parse(_ data: Data) throws -> (title: String, entries: [FeedEntry]) {
        guard data.count <= maxBytes else { throw RecipeFeedError.tooLarge }
        guard !data.isEmpty else { throw RecipeFeedError.notXML }
        // Case-insensitive scan on bytes; reject DTDs entirely.
        let lowered = String(decoding: data.prefix(maxBytes), as: UTF8.self).lowercased()
        if lowered.contains("<!doctype") || lowered.contains("<!entity") { throw RecipeFeedError.unsafeDocument }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse() || delegate.reachedLimit else { throw RecipeFeedError.notXML }
        guard delegate.kind != .none else { throw RecipeFeedError.notAFeed }
        let entries = delegate.entries
        return (clean(delegate.feedTitle, max: maxTitle), entries)
    }

    static func publicHTTPSLink(_ raw: String, base: URL? = nil) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= maxLink else { return nil }
        var candidate = text
        if let base, !text.contains("://"), let resolved = URL(string: text, relativeTo: base)?.absoluteString { candidate = resolved }
        guard let parts = URLComponents(string: candidate), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443,
              let host = parts.host?.lowercased(), host.contains("."), host.contains(where: \.isLetter),
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }),
              !host.hasSuffix("."), !host.contains(".."),
              ![".local", ".localhost", ".internal", ".lan", ".home", ".test"].contains(where: host.hasSuffix),
              !host.split(separator: ".").allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        return parts.url?.absoluteString
    }

    static func clean(_ text: String, max: Int) -> String {
        var s = text
        // Strip tags (feeds often carry HTML in summaries) and collapse whitespace.
        while let open = s.range(of: "<"), let close = s[open.upperBound...].range(of: ">") { s.removeSubrange(open.lowerBound..<close.upperBound) }
        s = s.replacingOccurrences(of: "<", with: "")
        // HTML entities that survive inside CDATA summaries. &amp; last so "&amp;lt;" stays literal text.
        for (entity, char) in [("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            s = s.replacingOccurrences(of: entity, with: char)
        }
        s = s.unicodeScalars.filter { !CharacterSet.controlCharacters.subtracting(.whitespacesAndNewlines).contains($0) }.map(String.init).joined()
        s = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(s.prefix(max))
    }

    static func date(_ text: String) -> Date? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.count <= 64 else { return nil }
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: t) { return d }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: t) { return d }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, dd MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss Z", "dd MMM yyyy HH:mm:ss Z"] {
            f.dateFormat = format; if let d = f.date(from: t) { return d }
        }
        return nil
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        enum Kind { case none, rss, atom }
        var kind = Kind.none
        var feedTitle = ""
        var entries: [FeedEntry] = []
        var reachedLimit = false
        private var path: [String] = []
        private var text = ""
        private var current: (title: String, link: String, id: String, summary: String, date: String)?
        private var atomLink: String?
        private var atomAlternate: String?

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName qName: String?, attributes attrs: [String: String]) {
            let n = name.lowercased()
            if path.isEmpty { kind = n == "rss" || n == "rdf:rdf" ? .rss : (n == "feed" ? .atom : .none) }
            if path.count > 12 { parser.abortParsing(); return }          // pathological nesting
            path.append(n); text = ""
            if (kind == .rss && n == "item") || (kind == .atom && n == "entry") { current = ("", "", "", "", ""); atomLink = nil; atomAlternate = nil }
            if kind == .atom, n == "link", current != nil {
                let rel = (attrs["rel"] ?? "alternate").lowercased()
                if rel == "alternate", let h = attrs["href"] { atomAlternate = h } else if attrs["rel"] == nil, let h = attrs["href"] { atomLink = h }
            }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) { if text.utf8.count < 20_000 { text += string } }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { if text.utf8.count < 20_000 { text += String(decoding: CDATABlock, as: UTF8.self) } }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName qName: String?) {
            let n = name.lowercased()
            defer { _ = path.popLast(); text = "" }
            if current == nil {
                if n == "title", path.count <= 3, feedTitle.isEmpty { feedTitle = text }
                return
            }
            switch n {
            case "title": if path.count >= 2 { current?.title = text }
            case "link": if kind == .rss { current?.link = text }
            case "guid", "id": current?.id = text
            case "description", "summary", "content:encoded": if current?.summary.isEmpty ?? false { current?.summary = text } else if n != "content:encoded" { current?.summary = text }
            case "pubdate", "published", "updated", "dc:date": if current?.date.isEmpty ?? false { current?.date = text }
            case "item", "entry":
                if let c = current {
                    let link = kind == .atom ? (atomAlternate ?? atomLink ?? "") : c.link
                    if let safe = RecipeFeedParser.publicHTTPSLink(link) {
                        let title = RecipeFeedParser.clean(c.title, max: RecipeFeedParser.maxTitle)
                        if !title.isEmpty {
                            entries.append(FeedEntry(id: String((c.id.isEmpty ? safe : c.id).prefix(300)), title: title, link: safe,
                                                     summary: RecipeFeedParser.clean(c.summary, max: RecipeFeedParser.maxSummary),
                                                     published: RecipeFeedParser.date(c.date)))
                        }
                    }
                }
                current = nil
                if entries.count >= RecipeFeedParser.maxEntries { reachedLimit = true; parser.abortParsing() }
            default: break
            }
        }
    }
}
