import Foundation
import Testing
@testable import Ourin

struct RSSFeedFilterTests {
    private let parser = RSSFeedParser()

    private func feed(_ rows: [(String, String)]) -> Data {
        let xml = rows.map { "<item><title>\($0.0)</title><pubDate>\($0.1)</pubDate></item>" }.joined()
        return Data("<rss version=\"2.0\"><channel>\(xml)</channel></rss>".utf8)
    }

    @Test func localDayIncludesBothEdgesAndEachSideCanBeOpen() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        let interval = try #require(calendar.dateInterval(of: .day, for: date))
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let data = feed([
            ("before", iso.string(from: interval.start.addingTimeInterval(-1))),
            ("start", iso.string(from: interval.start)),
            ("last", iso.string(from: interval.end.addingTimeInterval(-0.1))),
            ("after", iso.string(from: interval.end)),
            ("bad", "2026-02-30T00:00:00Z"),
            ("undated", "")
        ])
        let from = "--from=20260308", to = "--to=20260308"
        let one = try parser.parse(data, arguments: [from, to])
        let lower = try parser.parse(data, arguments: [from])
        let upper = try parser.parse(data, arguments: [to])
        let reversed = try parser.parse(data, arguments: [from, "--to=20260307"])
        #expect(one.map(\.title) == ["last", "start"])
        #expect(lower.map(\.title) == ["after", "last", "start"])
        #expect(upper.map(\.title) == ["last", "start", "before"])
        #expect(reversed.isEmpty)
    }

    @Test func latestFirstStableTiesAndNoImplicitDateWindow() throws {
        let data = feed([("old", "Tue, 11 Aug 2026 12:34:56 +0000"), ("undated", ""),
                         ("one", "2026-09-01T12:00:00+09:00"), ("two", "2026-09-01T03:00:00Z"),
                         ("bad", "not a date")])
        let raw = try parser.parse(data)
        #expect(raw.map(\.title) == ["old", "undated", "one", "two", "bad"])
        let latest = try parser.parse(data, arguments: ["--limit=2"])
        #expect(latest.map(\.title) == ["one", "two"])
        for args in [[], ["--expand", "--limit=0"], ["--expand=1", "--async=OnFeed"],
                     ["--from=20260229", "--to=20261131"], ["--from=123", "--to=n/a"]] {
            let items = try parser.parse(data, arguments: args)
            #expect(items.map(\.title) == ["one", "two", "old", "undated", "bad"])
        }
        let bounded = try parser.parse(data, arguments: ["--limit=1", "--to=20260820"])
        #expect(bounded.map(\.title) == ["old"])
    }

    @Test func undatedFeedsKeepDocumentOrderWithoutDefaultCap() throws {
        let data = feed((0..<221).map { ("item-\($0)", "") })
        let result = try parser.parse(data, arguments: [])
        #expect(result.count == 221)
        let limited = try parser.parse(data, arguments: ["--limit=2"])
        #expect(limited.map(\.title) == ["item-0", "item-1"])
        let dated = try parser.parse(data, arguments: ["--to=20261231"])
        #expect(dated.isEmpty)
    }

    @Test func atomUpdatedWinsOverPublishedAndMalformedXMLStillThrows() throws {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom">
          <entry><title>revised</title>
            <updated>2026-12-01T02:00:00Z</updated><published>2025-11-30T01:00:00Z</published>
          </entry>
          <entry><title>new</title><updated>2026-11-29T02:00:00Z</updated></entry>
        </feed>
        """
        let result = try parser.parse(Data(xml.utf8), arguments: ["--limit=1"])
        #expect(result.map(\.title) == ["revised"])
        #expect(result[0].wireValue.components(separatedBy: "\u{1}").count == 5)
        #expect(throws: (any Error).self) { try parser.parse(Data("<rss><item></rss>".utf8), arguments: ["--limit=1"]) }
    }
}
