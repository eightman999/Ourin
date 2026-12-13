import Foundation

struct RSSFeedItem: Equatable {
    let title: String
    let url: String
    let publishedAt: Date?
    let author: String
    let summary: String

    /// RSS/Atom の Reference に入れる標準形式。
    var wireValue: String {
        let date = publishedAt.map(Self.referenceDateFormatter.string) ?? ""
        return [title, url, date, author, summary].joined(separator: "\u{1}")
    }

    private static let referenceDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy,MM,dd,HH,mm,ss"
        return formatter
    }()
}

enum RSSFeedParserError: Error, CustomStringConvertible {
    case invalidXML(String)
    case noFeedItems

    var description: String {
        switch self {
        case .invalidXML(let message): return message
        case .noFeedItems: return "RSS/Atom の項目を解析できません"
        }
    }
}

/// 外部依存のない RSS 2.x / Atom 1.0 の最小共通パーサー。
final class RSSFeedParser: NSObject, XMLParserDelegate {
    private var items: [RSSFeedItem] = []
    private var currentItem: Item?
    private var currentField: Field?
    private var currentText = ""
    private var linkHref = ""
    private var sawFeedRoot = false

    private enum Field {
        case title
        case link
        case published
        case author
        case summary
    }

    private struct Item {
        var title = ""
        var url = ""
        var publishedAt: Date?
        var updatedAt: Date?
        var author = ""
        var summary = ""
    }

    func parse(_ data: Data) throws -> [RSSFeedItem] {
        reset()
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = true
        guard parser.parse() else {
            throw RSSFeedParserError.invalidXML(parser.parserError?.localizedDescription ?? "XML解析に失敗しました")
        }
        guard sawFeedRoot else {
            throw RSSFeedParserError.invalidXML("RSS/Atom のルート要素がありません")
        }
        return items
    }

    /// UKADOC RSS 2.8.92. Unlike iCal, a limit never implies a date range.
    /// Keep parse(_:) available in document order for non-EXECUTE callers.
    func parse(_ data: Data, arguments: [String]) throws -> [RSSFeedItem] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        func day(_ value: Substring) -> DateInterval? {
            guard value.utf8.count == 8, value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let y = Int(value.prefix(4)), y > 0, let m = Int(value.dropFirst(4).prefix(2)),
                  let d = Int(value.suffix(2)),
                  let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
            // Calendar normalizes e.g. 20260229 to March. An impossible date
            // must behave exactly like an omitted option, including undated items.
            let actual = calendar.dateComponents([.year, .month, .day], from: date)
            guard actual.year == y, actual.month == m, actual.day == d else { return nil }
            return calendar.dateInterval(of: .day, for: date)
        }
        var from: Date?
        var until: Date?
        var limit = 0
        for argument in arguments {
            let pair = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            switch pair[0].lowercased() {
            case "--from": from = day(pair[1])?.start
            case "--to": until = day(pair[1])?.end
            case "--limit": limit = max(0, Int(pair[1]) ?? 0)
            default: continue
            }
        }
        var result = try parse(data)
        if from != nil || until != nil {
            result.removeAll { item in
                guard let date = item.publishedAt else { return true }
                return (from.map { date < $0 } ?? false) || (until.map { date >= $0 } ?? false)
            }
        }
        // Swift's stable sort preserves the feed order for ties and undated rows.
        result.sort { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        if limit > 0 && limit < result.count { result.removeSubrange(limit...) }
        return result
    }

    private func reset() {
        items.removeAll(keepingCapacity: true)
        currentItem = nil
        currentField = nil
        currentText = ""
        linkHref = ""
        sawFeedRoot = false
    }

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName, qualifiedName: qName)
        switch name {
        case "rss", "rdf", "feed":
            sawFeedRoot = true
        case "item", "entry":
            if currentItem != nil {
                finishItem()
            }
            currentItem = Item()
        case "title" where currentItem != nil:
            begin(.title)
        case "link" where currentItem != nil:
            linkHref = attributeDict["href"] ?? attributeDict["url"] ?? ""
            begin(.link)
        case "pubdate", "published", "updated", "date":
            guard currentItem != nil else { break }
            begin(.published)
        case "author", "creator", "name":
            guard currentItem != nil else { break }
            begin(.author)
        case "description", "summary", "content", "encoded":
            guard currentItem != nil else { break }
            begin(.summary)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard currentField != nil else { return }
        currentText.append(string)
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let name = localName(elementName, qualifiedName: qName)
        switch name {
        case "title" where currentField == .title:
            assignCurrentText { $0.title = normalizedText($1) }
        case "link" where currentField == .link:
            assignCurrentText { item, text in
                let value = linkHref.isEmpty ? text : linkHref
                item.url = normalizedText(value)
            }
            linkHref = ""
        case "pubdate", "published", "updated", "date":
            guard currentField == .published else { break }
            assignCurrentText { item, text in
                let date = parseDate(normalizedText(text))
                if name == "updated" { item.updatedAt = date }
                else { item.publishedAt = date }
            }
        case "author", "creator", "name":
            guard currentField == .author else { break }
            assignCurrentText { $0.author = normalizedText($1) }
        case "description", "summary", "content", "encoded":
            guard currentField == .summary else { break }
            assignCurrentText { $0.summary = normalizedText($1) }
        case "item", "entry":
            finishItem()
        default:
            break
        }
    }

    private func begin(_ field: Field) {
        currentField = field
        currentText = ""
    }

    private func assignCurrentText(_ assign: (inout Item, String) -> Void) {
        guard currentItem != nil else { return }
        var item = currentItem!
        assign(&item, currentText)
        currentItem = item
        currentField = nil
        currentText = ""
    }

    private func finishItem() {
        guard let item = currentItem else { return }
        let title = normalizedText(item.title)
        let summary = item.summary.isEmpty ? title : item.summary
        guard !title.isEmpty || !item.url.isEmpty else {
            currentItem = nil
            currentField = nil
            currentText = ""
            return
        }
        items.append(RSSFeedItem(
            title: title,
            url: normalizedText(item.url),
            publishedAt: item.updatedAt ?? item.publishedAt,
            author: normalizedText(item.author),
            summary: summary
        ))
        currentItem = nil
        currentField = nil
        currentText = ""
    }

    private func localName(_ elementName: String, qualifiedName: String?) -> String {
        let raw = qualifiedName ?? elementName
        return raw.split(separator: ":").last.map(String.init)?.lowercased() ?? raw.lowercased()
    }

    private func normalizedText(_ value: String) -> String {
        let withoutTags = value.replacingOccurrences(
            of: #"<[^>]+>"#,
            with: "",
            options: .regularExpression
        )
        return withoutTags
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // ISO8601DateFormatter silently rolls invalid days forward and accepts
    // trailing junk. Use strict per-parser formatters for all supported dates.
    private lazy var dateFormats: [DateFormatter] = {
        [
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
            "yyyy-MM-dd'T'HH:mm:ssXXXXX",
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "d MMM yyyy HH:mm:ss Z",
            "yyyy-MM-dd HH:mm:ss Z",
            "yyyy-MM-dd HH:mm:ss",
            "yyyy/MM/dd HH:mm:ss"
        ].map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.isLenient = false
            formatter.dateFormat = format
            return formatter
        }
    }()

    private func parseDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        for formatter in dateFormats {
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }
}
